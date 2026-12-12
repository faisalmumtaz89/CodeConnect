//! Core provider-agnostic [`AcpDriver`] state machine, prompt loop (including `-32003` busy
//! retry backoff), and child process lifecycle orchestration.

use std::cell::RefCell;
use std::collections::{HashMap, HashSet, VecDeque};
use std::rc::Rc;

use protocol::acp::spec::AcpSpec;
use protocol::host::{Decision, OutcomeStatus, PermissionRequest, StartOptions};
use serde_json::{json, Map, Value};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::{oneshot, Notify};

use crate::claude::SettingCommand;
use crate::link::Outgoing;
use crate::{one_line, signal_name, HostState};

use super::handshake::{build_spawn_command, open_acp_session};
use super::held::{answer_held, cancel_held, HeldInteraction};
use super::leftovers::end_leftovers;
use super::settings::{run_acp_settings, ConfigState};
use super::transport::{
    drop_and_refuse_queued_answers, read_acp_reader, refuse_pending_stdin_acks,
    run_acp_stdin_writer, StdinWrite,
};

/// Hard cap on tracked non-monotonic / string JSON-RPC IDs so long sessions stay O(1) memory;
/// beyond this bound every new non-monotonic ID gets a monotonic `#<seq>` suffix.
const MAX_SEEN_NON_MONOTONIC_IDS: usize = 4096;

/// JSON-RPC error code returned by ACP agents that temporarily reject prompts while busy.
const SESSION_BUSY_ERROR_CODE: i64 = -32003;

/// Maximum retry attempts when `spec.capabilities.retry_busy_prompts` is enabled.
const BUSY_RETRY_BACKOFF_MS: &[u64] = &[100, 200, 400, 800, 1600];

pub(super) struct QueuedPrompt {
    pub uuid: String,
    pub text: String,
}

pub(super) enum EarlyOp {
    Say {
        uuid: String,
        text: String,
    },
    Setting(SettingCommand),
    Interrupt {
        uuid: String,
        turn_id: String,
    },
    Answer {
        uuid: String,
        tool_use_id: String,
        decision: Decision,
    },
}

impl EarlyOp {
    pub fn refuse(self, link: &mut crate::link::Link) {
        match self {
            Self::Say { uuid, .. } => {
                link.send(Outgoing::outcome_refused(
                    uuid,
                    "the session is not taking messages",
                ));
            }
            Self::Setting(cmd) => {
                link.send(Outgoing::outcome_refused(
                    cmd.uuid().to_string(),
                    "the session is not taking settings",
                ));
            }
            Self::Interrupt { uuid, .. } => {
                link.send(Outgoing::outcome_refused(uuid, "that turn is not running"));
            }
            Self::Answer { uuid, .. } => {
                link.send(Outgoing::outcome_refused(
                    uuid,
                    "the request is no longer open",
                ));
            }
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum AcpPhase {
    PendingSpawn,
    Running,
    Ended,
}

pub struct AcpDriver {
    pub(super) spec: &'static AcpSpec,
    pub(super) start_uuid: String,
    pub(super) start_prompt: String,
    pub(super) options: StartOptions,
    pub(super) phase: AcpPhase,
    pub(super) stop_requested: bool,
    pub(super) stopped: bool,
    pub(super) stdin_closed: bool,
    pub(super) open_failed: bool,
    pub(super) exited_sent: bool,
    pub(super) replaying_load: bool,
    pub(super) load_call_id: Option<i64>,
    pub(super) session_id: Option<String>,
    pub(super) config_state: ConfigState,
    pub(super) early_ops: Vec<EarlyOp>,
    pub(super) early_acp: Option<Vec<Value>>,
    /// A `tool_call` the agent announced with no content, then the text, thought and usage lines that followed it, held
    /// until the call's own update, any other line, or [`transport::HELD_CALL_WAIT`] after `held_since`
    /// (`transport::release_held`).
    pub(super) held_call: Vec<Value>,
    pub(super) held_since: Option<tokio::time::Instant>,
    pub(super) queued_prompts: VecDeque<QueuedPrompt>,
    pub(super) queued_settings: VecDeque<SettingCommand>,
    /// The session is in [`protocol::acp::FULL_ACCESS`]: the host answers each permission request itself.
    pub(super) full_access: bool,
    /// The mode the agent last reported or was given, which the host reads to know whether it is in its plan mode.
    pub(super) agent_mode: Option<String>,
    /// A mode the agent could not take during a turn, given to it when the turn has ended; a newer one replaces it.
    pub(super) deferred_mode: Option<String>,
    pub(super) stdin_writes: VecDeque<StdinWrite>,
    /// Ack UUID currently being written by `run_acp_stdin_writer` (tracked on the driver so child
    /// exit / timeout can never drop an in-flight answer outcome).
    pub(super) in_flight_stdin_ack: Option<String>,
    pub(super) held_order: Vec<String>,
    pub(super) held: HashMap<String, HeldInteraction>,
    /// Active JSON-RPC ID keys currently held open so concurrent duplicate IDs are rejected before
    /// any auto-allow, settlement, or held-map write.
    pub(super) active_rpc_ids: HashSet<String>,
    /// High-water mark for strictly-increasing integer JSON-RPC IDs (O(1) memory for normal CLIs).
    pub(super) max_seen_num_id: Option<i64>,
    /// Bounded set of previously-seen non-monotonic / string JSON-RPC IDs.
    pub(super) seen_non_monotonic_ids: HashSet<String>,
    /// Monotonic counter appended as `#<n>` whenever a JSON-RPC ID is reused or past the cap.
    pub(super) disambig_seq: u64,
    pub(super) next_id: i64,
    pub(super) calls: HashMap<i64, oneshot::Sender<Value>>,
    pub(super) prompt_call_id: Option<i64>,
    pub(super) running_turn: Option<String>,
    pub(super) stopping_turn: Option<(String, Vec<String>)>,
    pub(super) stdin_notify: Rc<Notify>,
    pub(super) prompt_notify: Rc<Notify>,
    pub(super) settings_notify: Rc<Notify>,
    pub(super) cancel_retry_notify: Rc<Notify>,
    pub(super) stop_tx: Option<oneshot::Sender<()>>,
}

impl AcpDriver {
    pub fn new(
        spec: &'static AcpSpec,
        start_uuid: String,
        start_prompt: String,
        options: StartOptions,
    ) -> Self {
        Self {
            spec,
            start_uuid,
            start_prompt,
            options,
            phase: AcpPhase::PendingSpawn,
            stop_requested: false,
            stopped: false,
            stdin_closed: false,
            open_failed: false,
            exited_sent: false,
            replaying_load: false,
            load_call_id: None,
            session_id: None,
            config_state: ConfigState::from_spec(spec),
            early_ops: Vec::new(),
            early_acp: Some(Vec::new()),
            held_call: Vec::new(),
            held_since: None,
            queued_prompts: VecDeque::new(),
            queued_settings: VecDeque::new(),
            full_access: false,
            agent_mode: None,
            deferred_mode: None,
            stdin_writes: VecDeque::new(),
            in_flight_stdin_ack: None,
            held_order: Vec::new(),
            held: HashMap::new(),
            active_rpc_ids: HashSet::new(),
            max_seen_num_id: None,
            seen_non_monotonic_ids: HashSet::new(),
            disambig_seq: 1,
            next_id: 1,
            calls: HashMap::new(),
            prompt_call_id: None,
            running_turn: None,
            stopping_turn: None,
            stdin_notify: Rc::new(Notify::new()),
            prompt_notify: Rc::new(Notify::new()),
            settings_notify: Rc::new(Notify::new()),
            cancel_retry_notify: Rc::new(Notify::new()),
            stop_tx: None,
        }
    }

    pub fn pending(&self) -> Vec<PermissionRequest> {
        self.held_order
            .iter()
            .filter_map(|id| self.held.get(id).map(|h| h.request.clone()))
            .collect()
    }

    /// Allocate a globally unique `tool_use_id` for a held agent-to-client request, preserving
    /// plain `<start_uuid>/<id>` for strictly increasing integer IDs in O(1) memory and appending
    /// `#<disambig_seq>` on any reuse or non-monotonic ID.
    pub(super) fn allocate_tool_use_id(&mut self, id_val: &Value, rpc_key: &str) -> String {
        let is_fresh = match id_val.as_i64() {
            Some(n) => {
                if self.max_seen_num_id.is_none_or(|max| n > max) {
                    self.max_seen_num_id = Some(n);
                    true
                } else {
                    false
                }
            }
            None => {
                if self.seen_non_monotonic_ids.len() < MAX_SEEN_NON_MONOTONIC_IDS {
                    self.seen_non_monotonic_ids.insert(rpc_key.to_string())
                } else {
                    false
                }
            }
        };
        if is_fresh {
            format!("{}/{}", self.start_uuid, rpc_key)
        } else {
            self.disambig_seq += 1;
            format!("{}/{}#{}", self.start_uuid, rpc_key, self.disambig_seq)
        }
    }

    pub(super) fn write_jsonrpc(&mut self, obj: Map<String, Value>) {
        self.write_jsonrpc_with_ack(obj, None);
    }

    pub(super) fn write_jsonrpc_with_ack(
        &mut self,
        mut obj: Map<String, Value>,
        ack_uuid: Option<String>,
    ) {
        obj.insert("jsonrpc".into(), Value::String("2.0".into()));
        let mut s = serde_json::to_string(&Value::Object(obj))
            .expect("jsonrpc serialization is infallible");
        s.push('\n');
        self.stdin_writes
            .push_back(StdinWrite::Line { text: s, ack_uuid });
        self.stdin_notify.notify_one();
    }

    /// Issue a client-to-agent JSON-RPC request. Fails closed immediately (dropping the sender)
    /// when the driver has already ended or stdin is closed, preventing post-exit shutdown deadlocks.
    pub(super) fn rpc_call(&mut self, method: &str, params: Value) -> oneshot::Receiver<Value> {
        let (tx, rx) = oneshot::channel();
        if self.phase == AcpPhase::Ended || self.stdin_closed {
            return rx;
        }
        let id = self.next_id;
        self.next_id += 1;
        self.calls.insert(id, tx);
        if method == "session/prompt" {
            self.prompt_call_id = Some(id);
        } else if method == "session/load" {
            self.load_call_id = Some(id);
        }
        let mut obj = Map::new();
        obj.insert("id".into(), Value::Number(id.into()));
        obj.insert("method".into(), Value::String(method.to_string()));
        obj.insert("params".into(), params);
        self.write_jsonrpc(obj);
        rx
    }

    pub(super) fn forward_value(&mut self, link: &mut crate::link::Link, mut message: Value) {
        if let Some(mode) = reported_mode(&message) {
            self.agent_mode = Some(mode.to_string());
        }
        if self.full_access && !without_agent_mode(&mut message) {
            return;
        }
        if let Some(buf) = self.early_acp.as_mut() {
            buf.push(message);
        } else {
            link.send(Outgoing::Acp {
                turn: self.running_turn.clone(),
                message,
            });
        }
    }

    fn replay_early_ops(&mut self, link: &mut crate::link::Link) {
        let ops = std::mem::take(&mut self.early_ops);
        for op in ops {
            match op {
                EarlyOp::Say { uuid, text } => self.say(link, uuid, text),
                EarlyOp::Setting(cmd) => self.setting(link, cmd),
                EarlyOp::Interrupt { uuid, turn_id } => self.interrupt(link, uuid, turn_id),
                EarlyOp::Answer {
                    uuid,
                    tool_use_id,
                    decision,
                } => self.answer(link, uuid, tool_use_id, decision),
            }
        }
    }

    fn refuse_early_ops(&mut self, link: &mut crate::link::Link) {
        for op in std::mem::take(&mut self.early_ops) {
            op.refuse(link);
        }
    }

    pub fn say(&mut self, link: &mut crate::link::Link, uuid: String, text: String) {
        if self.stop_requested || self.stdin_closed || self.open_failed {
            link.send(Outgoing::outcome_refused(
                uuid,
                "the session is not taking messages",
            ));
            return;
        }
        match self.phase {
            AcpPhase::PendingSpawn => {
                self.early_ops.push(EarlyOp::Say { uuid, text });
            }
            AcpPhase::Running if self.early_acp.is_some() => {
                // Hold until `open_acp_session` emits the `start` outcome so `say` never emits
                // `Outcome::Done` ahead of `start` (or for a start that is subsequently refused).
                self.early_ops.push(EarlyOp::Say { uuid, text });
            }
            AcpPhase::Running => {
                self.queued_prompts.push_back(QueuedPrompt {
                    uuid: uuid.clone(),
                    text,
                });
                link.send(Outgoing::outcome_done(uuid));
                self.prompt_notify.notify_one();
            }
            AcpPhase::Ended => {
                link.send(Outgoing::outcome_refused(
                    uuid,
                    "the session is not taking messages",
                ));
            }
        }
    }

    pub fn setting(&mut self, link: &mut crate::link::Link, cmd: SettingCommand) {
        if self.stop_requested || self.stdin_closed || self.open_failed {
            link.send(Outgoing::outcome_refused(
                cmd.uuid().to_string(),
                "the session is not taking settings",
            ));
            return;
        }
        match self.phase {
            AcpPhase::PendingSpawn => {
                self.early_ops.push(EarlyOp::Setting(cmd));
            }
            AcpPhase::Running if self.early_acp.is_some() => {
                self.early_ops.push(EarlyOp::Setting(cmd));
            }
            AcpPhase::Running => {
                self.queued_settings.push_back(cmd);
                self.settings_notify.notify_one();
            }
            AcpPhase::Ended => {
                link.send(Outgoing::outcome_refused(
                    cmd.uuid().to_string(),
                    "the session is not taking settings",
                ));
            }
        }
    }

    pub fn interrupt(&mut self, link: &mut crate::link::Link, uuid: String, turn_id: String) {
        if self.stop_requested || self.stdin_closed || self.open_failed {
            link.send(Outgoing::outcome_refused(uuid, "that turn is not running"));
            return;
        }
        match self.phase {
            AcpPhase::PendingSpawn => {
                self.early_ops.push(EarlyOp::Interrupt { uuid, turn_id });
            }
            AcpPhase::Running if self.early_acp.is_some() => {
                self.early_ops.push(EarlyOp::Interrupt { uuid, turn_id });
            }
            AcpPhase::Running => {
                if self.running_turn.as_deref() != Some(turn_id.as_str())
                    || self.stopping_turn.is_some()
                {
                    link.send(Outgoing::outcome_refused(uuid, "that turn is not running"));
                    return;
                }
                let cancelled: Vec<String> =
                    self.queued_prompts.drain(..).map(|p| p.uuid).collect();
                self.stopping_turn = Some((uuid, cancelled));
                cancel_held(self, link);
                if let Some(sid) = self.session_id.clone() {
                    let mut obj = Map::new();
                    obj.insert("method".into(), Value::String("session/cancel".into()));
                    obj.insert("params".into(), json!({ "sessionId": sid }));
                    self.write_jsonrpc(obj);
                }
                self.cancel_retry_notify.notify_waiters();
            }
            AcpPhase::Ended => {
                link.send(Outgoing::outcome_refused(uuid, "that turn is not running"));
            }
        }
    }

    pub fn answer(
        &mut self,
        link: &mut crate::link::Link,
        uuid: String,
        tool_use_id: String,
        decision: Decision,
    ) {
        if self.stop_requested || self.stdin_closed || self.open_failed {
            link.send(Outgoing::outcome_refused(
                uuid,
                "the request is no longer open",
            ));
            return;
        }
        match self.phase {
            AcpPhase::PendingSpawn => {
                self.early_ops.push(EarlyOp::Answer {
                    uuid,
                    tool_use_id,
                    decision,
                });
            }
            AcpPhase::Running if self.early_acp.is_some() => {
                self.early_ops.push(EarlyOp::Answer {
                    uuid,
                    tool_use_id,
                    decision,
                });
            }
            AcpPhase::Running => {
                answer_held(self, link, uuid, tool_use_id, decision);
            }
            AcpPhase::Ended => {
                link.send(Outgoing::outcome_refused(
                    uuid,
                    "the request is no longer open",
                ));
            }
        }
    }

    pub fn stop(&mut self, link: &mut crate::link::Link) {
        if self.stop_requested || self.phase == AcpPhase::Ended {
            return;
        }
        self.stop_requested = true;
        self.stopped = true;
        if self.phase == AcpPhase::Running {
            // Only refuse early_ops immediately once `start` has already emitted its outcome;
            // while `early_acp.is_some()` (open handshake in progress), `open_acp_session`'s
            // exit path refuses `early_ops` strictly AFTER emitting `start_uuid`'s outcome.
            if self.early_acp.is_none() {
                self.refuse_early_ops(link);
            }
            drop_and_refuse_queued_answers(self, link);
            cancel_held(self, link);
            if let Some(sid) = self.session_id.clone() {
                let mut obj = Map::new();
                obj.insert("method".into(), Value::String("session/cancel".into()));
                obj.insert("params".into(), json!({ "sessionId": sid }));
                self.write_jsonrpc(obj);
            }
            self.stdin_writes.push_back(StdinWrite::Close);
            if let Some(tx) = self.stop_tx.take() {
                let _ = tx.send(());
            }
            self.stdin_notify.notify_one();
            self.settings_notify.notify_one();
            self.prompt_notify.notify_one();
            self.cancel_retry_notify.notify_waiters();
        }
    }
}

/// Spawn the configured ACP child process and drive its lifecycle until `Exited` is drained.
pub fn spawn_acp(state_rc: Rc<RefCell<HostState>>) {
    tokio::task::spawn_local(async move {
        // Yield once so same-chunk commands (`start\nstop\n` or `start\nsay\n`) queue first.
        tokio::task::yield_now().await;

        let (spec, start_uuid, options) = {
            let mut st = state_rc.borrow_mut();
            let HostState { link, driver, .. } = &mut *st;
            let crate::Driver::Acp(drv) = driver else {
                return;
            };
            if drv.stop_requested {
                drv.phase = AcpPhase::Ended;
                let start_uuid = drv.start_uuid.clone();
                link.send(Outgoing::outcome_refused(
                    start_uuid,
                    "the session was stopped",
                ));
                drv.refuse_early_ops(link);
                if link.finish() {
                    std::process::exit(0);
                }
                return;
            }
            (drv.spec, drv.start_uuid.clone(), drv.options.clone())
        };

        let mut cmd = match build_spawn_command(spec, &options) {
            Ok(cmd) => cmd,
            Err(detail) => {
                refuse_before_spawn(&state_rc, start_uuid, detail);
                return;
            }
        };

        let mut child = match cmd.spawn() {
            Ok(child) => child,
            Err(err) => {
                let detail = format!(
                    "Failed to spawn {}: {}",
                    options.claude_path,
                    one_line(&err.to_string())
                );
                refuse_before_spawn(&state_rc, start_uuid, detail);
                return;
            }
        };

        let child_stdin = child.stdin.take().expect("piped stdin");
        let child_stdout = child.stdout.take().expect("piped stdout");

        let (exit_tx, exit_rx) = oneshot::channel::<(Option<i32>, Option<String>)>();
        tokio::task::spawn_local(async move {
            let status = child.wait().await.ok();
            let (code, signal) = match status {
                Some(st) => {
                    #[cfg(unix)]
                    let sig = {
                        use std::os::unix::process::ExitStatusExt;
                        st.signal().map(signal_name)
                    };
                    #[cfg(not(unix))]
                    let sig: Option<String> = None;
                    (st.code(), sig)
                }
                None => (None, None),
            };
            let _ = exit_tx.send((code, signal));
        });

        let should_exit = drive_acp_io(state_rc, child_stdout, child_stdin, exit_rx, true).await;
        if should_exit {
            std::process::exit(0);
        }
    });
}

/// The mode a frame says the agent is in: a `current_mode_update`, the `mode` option of a `config_option_update` or of a reply's
/// `configOptions`, a reply's `modes.currentModeId`.
fn reported_mode(message: &Value) -> Option<&str> {
    fn in_options(options: &Value) -> Option<&str> {
        options
            .as_array()?
            .iter()
            .find(|o| o["category"] == "mode")?["currentValue"]
            .as_str()
    }
    message
        .pointer("/params/update/currentModeId")
        .and_then(Value::as_str)
        .or_else(|| in_options(&message["params"]["update"]["configOptions"]))
        .or_else(|| in_options(&message["result"]["configOptions"]))
        .or_else(|| {
            message
                .pointer("/result/modes/currentModeId")
                .and_then(Value::as_str)
        })
}

/// While the host holds full access the session is in full access, whatever mode the agent says it is in (it was never told
/// full access), and the daemon files an agent's report of its mode as the run's. So none goes on: not a `current_mode_update`
/// (the frame is dropped: `false`), not the `mode` option of a `config_option_update` or of a reply's `configOptions`, not a
/// reply's `modes.currentModeId`. The rest of the frame (the model, the effort) goes on, and so does the host's own report of
/// full access.
pub(super) fn without_agent_mode(message: &mut Value) -> bool {
    let without_mode_options = |options: Option<&mut Value>| {
        if let Some(options) = options.and_then(Value::as_array_mut) {
            options.retain(|option| option["category"] != "mode");
        }
    };
    if message["method"] == "session/update" {
        if let Some(update) = message.pointer_mut("/params/update") {
            match update["sessionUpdate"].as_str() {
                Some("current_mode_update") => {
                    return update["currentModeId"] == protocol::acp::FULL_ACCESS
                }
                Some("config_option_update") => {
                    without_mode_options(update.get_mut("configOptions"))
                }
                _ => {}
            }
        }
    }
    if let Some(result) = message.get_mut("result") {
        without_mode_options(result.get_mut("configOptions"));
        if let Some(modes) = result.get_mut("modes").and_then(Value::as_object_mut) {
            modes.remove("currentModeId");
        }
    }
    true
}

fn refuse_before_spawn(state_rc: &Rc<RefCell<HostState>>, start_uuid: String, detail: String) {
    let finish_now = {
        let mut st = state_rc.borrow_mut();
        let HostState { link, driver, .. } = &mut *st;
        if let crate::Driver::Acp(drv) = driver {
            drv.phase = AcpPhase::Ended;
            drv.exited_sent = true;
            link.send(Outgoing::outcome_refused(start_uuid, detail));
            drv.refuse_early_ops(link);
        }
        link.finish()
    };
    if finish_now {
        std::process::exit(0);
    }
}

/// Drive a connected ACP agent over arbitrary `AsyncRead`/`AsyncWrite` pipes (used identically by
/// production `spawn_acp` and the in-process `ScriptedAcpAgent` contract suite).
///
/// Returns `true` when `link.finish()` reports the link is already drained.
pub(super) async fn drive_acp_io<R, W>(
    state_rc: Rc<RefCell<HostState>>,
    stdout: R,
    stdin: W,
    exit_rx: oneshot::Receiver<(Option<i32>, Option<String>)>,
    reap_leftovers: bool,
) -> bool
where
    R: AsyncRead + Unpin + 'static,
    W: AsyncWrite + Unpin + 'static,
{
    let (
        spec,
        start_uuid,
        start_prompt,
        options,
        stdin_notify,
        prompt_notify,
        settings_notify,
        stop_rx,
    ) = {
        let (stop_tx, stop_rx) = oneshot::channel::<()>();
        let mut st = state_rc.borrow_mut();
        let crate::Driver::Acp(drv) = &mut st.driver else {
            return false;
        };
        drv.phase = AcpPhase::Running;
        drv.stop_tx = Some(stop_tx);
        (
            drv.spec,
            drv.start_uuid.clone(),
            drv.start_prompt.clone(),
            drv.options.clone(),
            Rc::clone(&drv.stdin_notify),
            Rc::clone(&drv.prompt_notify),
            Rc::clone(&drv.settings_notify),
            stop_rx,
        )
    };

    // Spawn stdin writer task.
    let stdin_state = Rc::clone(&state_rc);
    let stdin_notify_clone = Rc::clone(&stdin_notify);
    let (stdin_done_tx, stdin_done_rx) = oneshot::channel::<()>();
    tokio::task::spawn_local(async move {
        run_acp_stdin_writer(stdin_state, stdin, stdin_notify_clone, stop_rx).await;
        let _ = stdin_done_tx.send(());
    });

    // Spawn stdout reader task.
    let stdout_state = Rc::clone(&state_rc);
    let (stdout_done_tx, stdout_done_rx) = oneshot::channel::<()>();
    tokio::task::spawn_local(async move {
        read_acp_reader(&stdout_state, stdout).await;
        let _ = stdout_done_tx.send(());
    });

    // Spawn settings task (serialized).
    let settings_state = Rc::clone(&state_rc);
    let settings_notify_clone = Rc::clone(&settings_notify);
    let (settings_done_tx, settings_done_rx) = oneshot::channel::<()>();
    tokio::task::spawn_local(async move {
        run_acp_settings(settings_state, spec, settings_notify_clone).await;
        let _ = settings_done_tx.send(());
    });

    // Spawn prompt loop task (serialized).
    let prompt_state = Rc::clone(&state_rc);
    let prompt_notify_clone = Rc::clone(&prompt_notify);
    let (prompt_done_tx, prompt_done_rx) = oneshot::channel::<()>();
    tokio::task::spawn_local(async move {
        run_acp_prompts(prompt_state, spec, prompt_notify_clone).await;
        let _ = prompt_done_tx.send(());
    });

    // Run open handshake (`initialize` -> optional `authenticate` -> `session/new|resume|load` -> initial settings).
    let open_state = Rc::clone(&state_rc);
    let open_uuid = start_uuid.clone();
    let open_prompt = start_prompt.clone();
    let open_opts = options.clone();
    let (open_done_tx, open_done_rx) = oneshot::channel::<()>();
    tokio::task::spawn_local(async move {
        let res = open_acp_session(&open_state, spec, &open_opts).await;
        {
            let mut st = open_state.borrow_mut();
            let HostState { link, driver, .. } = &mut *st;
            if let crate::Driver::Acp(drv) = driver {
                match res {
                    Ok(initialize) if !drv.stop_requested => {
                        link.send(Outgoing::Outcome {
                            uuid: open_uuid.clone(),
                            status: OutcomeStatus::Done,
                            detail: None,
                            initialize: Some(initialize),
                            cancelled: None,
                            terminal_reason: None,
                        });
                        if let Some(buffered) = drv.early_acp.take() {
                            for message in buffered {
                                link.send(Outgoing::Acp {
                                    turn: None,
                                    message,
                                });
                            }
                        }
                        if !open_prompt.is_empty() {
                            // Start prompt goes ahead of any early `say` queued before open finished.
                            drv.queued_prompts.push_front(QueuedPrompt {
                                uuid: open_uuid,
                                text: open_prompt,
                            });
                        }
                        // Now that `start`'s outcome has been emitted, replay any ops queued during
                        // spawn or open so their outcomes strictly follow `start`.
                        drv.replay_early_ops(link);
                        drv.prompt_notify.notify_one();
                        drv.settings_notify.notify_one();
                    }
                    Ok(_) => {
                        drv.open_failed = true;
                        drv.stdin_closed = true;
                        link.send(Outgoing::outcome_refused(
                            open_uuid,
                            "the session was stopped",
                        ));
                        drv.refuse_early_ops(link);
                        drv.stdin_writes.push_back(StdinWrite::Close);
                        drv.stdin_notify.notify_one();
                        drv.settings_notify.notify_one();
                    }
                    Err(err_msg) => {
                        drv.open_failed = true;
                        drv.stdin_closed = true;
                        link.send(Outgoing::outcome_refused(open_uuid, err_msg));
                        drv.refuse_early_ops(link);
                        drv.stdin_writes.push_back(StdinWrite::Close);
                        drv.stdin_notify.notify_one();
                        drv.settings_notify.notify_one();
                    }
                }
            }
        }
        let _ = open_done_tx.send(());
    });

    // Wait for child exit.
    let (code, signal) = exit_rx.await.unwrap_or((None, None));

    {
        let mut st = state_rc.borrow_mut();
        if let crate::Driver::Acp(drv) = &mut st.driver {
            drv.phase = AcpPhase::Ended;
            drv.stdin_closed = true;
            if let Some(tx) = drv.stop_tx.take() {
                let _ = tx.send(());
            }
            drv.stdin_notify.notify_one();
            drv.cancel_retry_notify.notify_waiters();
        }
    }

    if reap_leftovers {
        end_leftovers().await;
    }

    // Wait briefly for stdout pipe to drain (up to 200 ms).
    let _ = tokio::time::timeout(std::time::Duration::from_millis(200), stdout_done_rx).await;

    // Resolve any unanswered JSON-RPC calls so open, prompt, and in-flight settings finish first.
    {
        let mut st = state_rc.borrow_mut();
        let HostState { link, driver, .. } = &mut *st;
        if let crate::Driver::Acp(drv) = driver {
            // A call still held belongs to the turn the prompt's reply is about to end: out before that reply.
            super::transport::release_held(drv, link, &Value::Null);
            let stopped = drv.stopped;
            let prompt_id = drv.prompt_call_id;
            let ended_msg = format!("{} ended", spec.binary_name);
            let pending_calls = std::mem::take(&mut drv.calls);
            for (id, tx) in pending_calls {
                let reply = if stopped && Some(id) == prompt_id {
                    json!({ "result": { "stopReason": "cancelled" } })
                } else {
                    json!({ "error": { "message": ended_msg } })
                };
                let _ = tx.send(reply);
            }
            drv.held.clear();
            drv.held_order.clear();
            drv.active_rpc_ids.clear();
            drv.stdin_notify.notify_one();
            drv.prompt_notify.notify_one();
            drv.settings_notify.notify_one();
            drv.cancel_retry_notify.notify_waiters();
        }
    }

    let _ = open_done_rx.await;
    let _ = prompt_done_rx.await;
    let _ = settings_done_rx.await;
    let _ = tokio::time::timeout(std::time::Duration::from_millis(200), stdin_done_rx).await;

    // Drain any remaining queued settings, early ops, and unflushed/in-flight stdin acks AFTER
    // worker tasks finish so FIFO order is preserved and no outcome is ever lost or sent after `exited`.
    let mut st = state_rc.borrow_mut();
    let HostState { link, driver, .. } = &mut *st;
    if let crate::Driver::Acp(drv) = driver {
        drv.refuse_early_ops(link);
        refuse_pending_stdin_acks(drv, link);
        while let Some(cmd) = drv.queued_settings.pop_front() {
            link.send(Outgoing::outcome_refused(
                cmd.uuid().to_string(),
                "the session is not taking settings",
            ));
        }
        drv.exited_sent = true;
    }
    link.send(Outgoing::Exited { code, signal });
    link.finish()
}

fn is_session_busy_reply(reply: &Value) -> bool {
    let Some(err) = reply.get("error") else {
        return false;
    };
    err.get("code").and_then(Value::as_i64) == Some(SESSION_BUSY_ERROR_CODE)
        && err
            .get("data")
            .and_then(|d| d.get("reason"))
            .and_then(Value::as_str)
            == Some("session_busy")
}

async fn run_acp_prompts(
    state_rc: Rc<RefCell<HostState>>,
    spec: &'static AcpSpec,
    notify: Rc<Notify>,
) {
    loop {
        let deferred = {
            let mut st = state_rc.borrow_mut();
            match &mut st.driver {
                crate::Driver::Acp(drv)
                    if drv.early_acp.is_none()
                        && drv.running_turn.is_none()
                        && drv.phase != AcpPhase::Ended
                        && !drv.stop_requested
                        && !drv.stdin_closed =>
                {
                    drv.deferred_mode.take().zip(drv.session_id.clone())
                }
                _ => None,
            }
        };
        if let Some((mode, sid)) = deferred {
            super::settings::apply_deferred_mode(&state_rc, spec, &sid, &mode).await;
        }
        let next = {
            let mut st = state_rc.borrow_mut();
            match &mut st.driver {
                crate::Driver::Acp(drv) if drv.phase == AcpPhase::Ended => return,
                crate::Driver::Acp(drv)
                    if drv.early_acp.is_none()
                        && drv.session_id.is_some()
                        && drv.running_turn.is_none()
                        && !drv.stop_requested
                        && !drv.stdin_closed =>
                {
                    if let Some(prompt) = drv.queued_prompts.pop_front() {
                        let sid = drv.session_id.clone().unwrap();
                        drv.running_turn = Some(prompt.uuid.clone());
                        let cancel_notify = Rc::clone(&drv.cancel_retry_notify);
                        Some((prompt, sid, cancel_notify))
                    } else {
                        None
                    }
                }
                _ => None,
            }
        };
        let Some((prompt, sid, cancel_notify)) = next else {
            notify.notified().await;
            continue;
        };

        let mut attempt = 0usize;
        let final_reply = loop {
            let rx = {
                let mut st = state_rc.borrow_mut();
                let crate::Driver::Acp(drv) = &mut st.driver else {
                    break None;
                };
                if drv.stop_requested || drv.stopping_turn.is_some() {
                    break Some(json!({ "result": { "stopReason": "cancelled" } }));
                }
                if drv.phase == AcpPhase::Ended || drv.stdin_closed {
                    break Some(json!({
                        "error": { "message": format!("{} ended", spec.binary_name) }
                    }));
                }
                drv.rpc_call(
                    "session/prompt",
                    json!({
                        "sessionId": sid,
                        "prompt": [{ "type": "text", "text": prompt.text }],
                    }),
                )
            };
            let Ok(reply) = rx.await else {
                break None;
            };
            if spec.capabilities.retry_busy_prompts
                && is_session_busy_reply(&reply)
                && attempt < BUSY_RETRY_BACKOFF_MS.len()
            {
                let delay = std::time::Duration::from_millis(BUSY_RETRY_BACKOFF_MS[attempt]);
                attempt += 1;
                let abort_reply = {
                    let st = state_rc.borrow();
                    match &st.driver {
                        crate::Driver::Acp(d) if d.stop_requested || d.stopping_turn.is_some() => {
                            Some(json!({ "result": { "stopReason": "cancelled" } }))
                        }
                        crate::Driver::Acp(d) if d.phase == AcpPhase::Ended || d.stdin_closed => {
                            Some(json!({
                                "error": { "message": format!("{} ended", spec.binary_name) }
                            }))
                        }
                        _ => None,
                    }
                };
                if let Some(early) = abort_reply {
                    break Some(early);
                }
                tokio::select! {
                    biased;
                    _ = cancel_notify.notified() => {
                        let st = state_rc.borrow();
                        let reply = match &st.driver {
                            crate::Driver::Acp(d) if d.stop_requested || d.stopping_turn.is_some() => {
                                json!({ "result": { "stopReason": "cancelled" } })
                            }
                            _ => json!({
                                "error": { "message": format!("{} ended", spec.binary_name) }
                            }),
                        };
                        break Some(reply);
                    }
                    _ = tokio::time::sleep(delay) => {}
                }
                continue;
            }
            break Some(reply);
        };

        let Some(reply) = final_reply else {
            let mut st = state_rc.borrow_mut();
            if let crate::Driver::Acp(drv) = &mut st.driver {
                drv.running_turn = None;
            }
            continue;
        };

        let mut st = state_rc.borrow_mut();
        let HostState { link, driver, .. } = &mut *st;
        if let crate::Driver::Acp(drv) = driver {
            let reason = reply
                .get("result")
                .and_then(|r| r.get("stopReason"))
                .and_then(Value::as_str)
                .map(str::to_string);
            let mut reply = reply;
            if drv.full_access {
                without_agent_mode(&mut reply);
            }
            link.send(Outgoing::Acp {
                turn: Some(prompt.uuid),
                message: reply,
            });
            drv.running_turn = None;
            if let Some((stop_uuid, cancelled)) = drv.stopping_turn.take() {
                link.send(Outgoing::Outcome {
                    uuid: stop_uuid,
                    status: OutcomeStatus::Done,
                    detail: None,
                    initialize: None,
                    cancelled: Some(cancelled),
                    terminal_reason: reason,
                });
            }
        }
    }
}
