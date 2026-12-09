//! Reusable in-process [`ScriptedAcpAgent`] test harness running the real [`drive_acp_io`] loop
//! over `tokio::io::duplex` pipes in milliseconds with zero subprocess overhead.

use std::cell::RefCell;
use std::future::Future;
use std::rc::Rc;

use protocol::acp::spec::AcpSpec;
use protocol::agent::AgentKind;
use protocol::host::{Decision, FromHost, McpCommand, StartOptions, Trust};
use serde_json::Value;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, DuplexStream};
use tokio::sync::oneshot;

use crate::claude::SettingCommand;
use crate::link::{Facts, Link};
use crate::{Driver, HostState};

use super::super::driver::{drive_acp_io, AcpDriver, AcpPhase};

/// Default [`StartOptions`] fixture for synthetic ACP host tests.
pub fn base_options(trust: Trust) -> StartOptions {
    StartOptions {
        agent: AgentKind::ANTIGRAVITY,
        claude_path: "/usr/bin/true".into(),
        cwd: "/tmp/work".into(),
        mail: McpCommand {
            command: "/usr/local/bin/codeconnect".into(),
            args: vec!["mcp".into(), "--session-uid".into(), "uid-1".into()],
        },
        trust,
        resume: None,
        resume_session_at: None,
        fork_session: false,
        enable_file_checkpointing: false,
        model: None,
        model_providers: Vec::new(),
        served_models: Vec::new(),
        effort: None,
        permission_mode: None,
        additional_directories: Vec::new(),
        worktree: None,
    }
}

/// Construct a post-open live in-memory [`HostState`] backed by an [`AcpDriver`] for synchronous
/// unit tests (session `"s-1"` open and `early_acp` flushed).
pub fn running_state(spec: &'static AcpSpec, trust: Trust) -> Rc<RefCell<HostState>> {
    let mut drv = AcpDriver::new(spec, "start-1".into(), "hi".into(), base_options(trust));
    drv.phase = AcpPhase::Running;
    drv.session_id = Some("s-1".into());
    drv.early_acp = None;
    Rc::new(RefCell::new(HostState {
        link: Link::new(),
        facts: Facts::default(),
        driver: Driver::Acp(drv),
    }))
}

/// Construct a pre-open in-memory [`HostState`] (`session_id = None`, `early_acp = Some(...)`)
/// for testing pre-session fail-closed guards.
pub fn pre_open_state(spec: &'static AcpSpec, trust: Trust) -> Rc<RefCell<HostState>> {
    let mut drv = AcpDriver::new(spec, "start-1".into(), "hi".into(), base_options(trust));
    drv.phase = AcpPhase::Running;
    Rc::new(RefCell::new(HostState {
        link: Link::new(),
        facts: Facts::default(),
        driver: Driver::Acp(drv),
    }))
}

/// Agent-side view of the stdio pipes connected to [`drive_acp_io`].
pub struct AgentPipe {
    reader: BufReader<tokio::io::ReadHalf<DuplexStream>>,
    writer: tokio::io::WriteHalf<DuplexStream>,
    exit_tx: Option<oneshot::Sender<(Option<i32>, Option<String>)>>,
}

impl AgentPipe {
    /// Read the next JSON-RPC line written by the host to the agent's stdin.
    pub async fn read_json(&mut self) -> Option<Value> {
        let mut line = String::new();
        match self.reader.read_line(&mut line).await {
            Ok(0) | Err(_) => None,
            Ok(_) => serde_json::from_str(line.trim()).ok(),
        }
    }

    /// Write a JSON-RPC value line from the agent to the host's stdout reader.
    pub async fn write_json(&mut self, value: &Value) {
        let mut s = serde_json::to_string(value).expect("serialize agent message");
        s.push('\n');
        self.write_raw(&s).await;
    }

    /// Write raw bytes (e.g. malformed lines, `\r\n`, or multi-line bursts) to the host.
    pub async fn write_raw(&mut self, raw: &str) {
        let _ = self.writer.write_all(raw.as_bytes()).await;
        let _ = self.writer.flush().await;
    }

    /// Close stdout and signal process exit to `drive_acp_io`.
    pub async fn exit(mut self, code: Option<i32>, signal: Option<String>) {
        let _ = self.writer.shutdown().await;
        if let Some(tx) = self.exit_tx.take() {
            let _ = tx.send((code, signal));
        }
    }
}

/// Host-side control handle used by contract tests to issue `ToHost` operations and inspect frames.
#[derive(Clone)]
pub struct HostHandle {
    state: Rc<RefCell<HostState>>,
}

impl HostHandle {
    pub fn say(&self, uuid: &str, text: &str) {
        let mut st = self.state.borrow_mut();
        let HostState { link, driver, .. } = &mut *st;
        if let Driver::Acp(drv) = driver {
            drv.say(link, uuid.to_string(), text.to_string());
        }
    }

    pub fn setting(&self, cmd: SettingCommand) {
        let mut st = self.state.borrow_mut();
        let HostState { link, driver, .. } = &mut *st;
        if let Driver::Acp(drv) = driver {
            drv.setting(link, cmd);
        }
    }

    pub fn answer(&self, uuid: &str, tool_use_id: &str, decision: Decision) {
        let mut st = self.state.borrow_mut();
        let HostState { link, driver, .. } = &mut *st;
        if let Driver::Acp(drv) = driver {
            drv.answer(link, uuid.to_string(), tool_use_id.to_string(), decision);
        }
    }

    pub fn interrupt(&self, uuid: &str, turn_id: &str) {
        let mut st = self.state.borrow_mut();
        let HostState { link, driver, .. } = &mut *st;
        if let Driver::Acp(drv) = driver {
            drv.interrupt(link, uuid.to_string(), turn_id.to_string());
        }
    }

    pub fn stop(&self) {
        let mut st = self.state.borrow_mut();
        let HostState { link, driver, .. } = &mut *st;
        if let Driver::Acp(drv) = driver {
            drv.stop(link);
        }
    }

    pub fn frames(&self) -> Vec<FromHost> {
        self.state.borrow().link.kept_frames()
    }

    /// Poll until a matching [`FromHost`] frame appears (bounded to 5 seconds so broken tests fail
    /// fast rather than hanging).
    pub async fn wait_for<F>(&self, mut pred: F) -> FromHost
    where
        F: FnMut(&FromHost) -> bool,
    {
        let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        loop {
            for frame in self.frames() {
                if pred(&frame) {
                    return frame;
                }
            }
            assert!(
                tokio::time::Instant::now() < deadline,
                "timed out waiting for frame; frames so far: {:?}",
                self.frames()
            );
            tokio::time::sleep(std::time::Duration::from_millis(5)).await;
        }
    }
}

/// Run an end-to-end in-process ACP session connecting a scripted agent future and a client test
/// future through the production [`drive_acp_io`] loop, asserting that neither task times out or
/// panics.
pub async fn run_scripted<AFut, CFut>(
    spec: &'static AcpSpec,
    options: StartOptions,
    start_prompt: &str,
    agent_fn: impl FnOnce(AgentPipe) -> AFut + 'static,
    client_fn: impl FnOnce(HostHandle) -> CFut + 'static,
) -> Vec<FromHost>
where
    AFut: Future<Output = ()> + 'static,
    CFut: Future<Output = ()> + 'static,
{
    let local = tokio::task::LocalSet::new();
    local
        .run_until(async move {
            let (host_to_agent, agent_from_host) = tokio::io::duplex(64 * 1024);
            let (agent_to_host, host_from_agent) = tokio::io::duplex(64 * 1024);
            let (exit_tx, exit_rx) = oneshot::channel();

            let drv = AcpDriver::new(spec, "start-1".into(), start_prompt.into(), options);
            let state = Rc::new(RefCell::new(HostState {
                link: Link::new(),
                facts: Facts::default(),
                driver: Driver::Acp(drv),
            }));

            let driver_state = Rc::clone(&state);
            let driver_task = tokio::task::spawn_local(async move {
                drive_acp_io(driver_state, host_from_agent, host_to_agent, exit_rx, false).await;
            });

            let pipe = AgentPipe {
                reader: BufReader::new(tokio::io::split(agent_from_host).0),
                writer: tokio::io::split(agent_to_host).1,
                exit_tx: Some(exit_tx),
            };
            let agent_task = tokio::task::spawn_local(agent_fn(pipe));

            let handle = HostHandle {
                state: Rc::clone(&state),
            };
            client_fn(handle).await;

            tokio::time::timeout(std::time::Duration::from_secs(5), agent_task)
                .await
                .expect("agent_task timed out")
                .expect("agent_task panicked");
            tokio::time::timeout(std::time::Duration::from_secs(5), driver_task)
                .await
                .expect("driver_task timed out")
                .expect("driver_task panicked");

            let frames = state.borrow().link.kept_frames();
            frames
        })
        .await
}
