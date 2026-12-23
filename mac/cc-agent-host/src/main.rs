//! Native single-threaded agent host (`cc-agent-host <run dir>` / `--usage <claude>`).
//!
//! Speaks `mac/protocol/src/host.rs` over `<run dir>/host.sock`, owns `<run dir>/host.json`
//! exclusively (0600; exit 3 if another host holds it), exits 4 if no `start` arrives within
//! 30 s, and drives either Claude Code CLI (`stream-json`) or Antigravity (`agy acp`).

mod acp;
mod claude;
mod link;
mod usage;

use std::cell::RefCell;
use std::fs::OpenOptions;
use std::io::{ErrorKind, Write};
use std::path::PathBuf;
use std::rc::Rc;

use protocol::agent::AgentKind;
use protocol::host::{HostFile, ToHost, HOST_PROTOCOL_VERSION};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::oneshot;

use crate::acp::{spawn_acp, AcpDriver};
use crate::claude::{spawn_claude, start_facts, ClaudeDriver, SettingCommand};
use crate::link::{parse_canonical_ack, ConnHandle, Facts, Link, Outgoing};

/// Active driver for this host process (singleton per process, held in `HostState`).
#[allow(clippy::large_enum_variant)]
pub enum Driver {
    None,
    Claude(ClaudeDriver),
    Acp(AcpDriver),
    Ended,
}

pub struct HostState {
    pub link: Link,
    pub facts: Facts,
    pub driver: Driver,
}

impl HostState {
    fn pending(&self) -> Vec<protocol::host::PermissionRequest> {
        match &self.driver {
            Driver::None | Driver::Ended => Vec::new(),
            Driver::Claude(drv) => drv.pending(),
            Driver::Acp(drv) => drv.pending(),
        }
    }
}

pub fn one_line(s: &str) -> String {
    s.lines().next().unwrap_or("").to_string()
}

#[cfg(unix)]
pub fn signal_name(sig: i32) -> String {
    match sig {
        libc::SIGHUP => "SIGHUP".into(),
        libc::SIGINT => "SIGINT".into(),
        libc::SIGQUIT => "SIGQUIT".into(),
        libc::SIGILL => "SIGILL".into(),
        libc::SIGTRAP => "SIGTRAP".into(),
        libc::SIGABRT => "SIGABRT".into(),
        libc::SIGBUS => "SIGBUS".into(),
        libc::SIGFPE => "SIGFPE".into(),
        libc::SIGKILL => "SIGKILL".into(),
        libc::SIGSEGV => "SIGSEGV".into(),
        libc::SIGPIPE => "SIGPIPE".into(),
        libc::SIGALRM => "SIGALRM".into(),
        libc::SIGTERM => "SIGTERM".into(),
        other => format!("SIG{other}"),
    }
}

/// This host's run folder (its first argument), where an ACP provider's `support_files` are written.
pub static RUN_DIR: std::sync::OnceLock<PathBuf> = std::sync::OnceLock::new();

/// When this host ends with ccd, as ccd starts it in a sandbox, the agent `command` starts ends with this host: it is
/// sent SIGTERM, so it ends what it started too, a background task included. Linux only, where ccd sets that.
pub fn ends_with_host(command: &mut tokio::process::Command) {
    #[cfg(target_os = "linux")]
    {
        let mut signal: libc::c_int = 0;
        // SAFETY: PR_GET_PDEATHSIG writes one int to the address it is given.
        let read = unsafe { libc::prctl(libc::PR_GET_PDEATHSIG, &mut signal as *mut libc::c_int) };
        if read != 0 || signal == 0 {
            return;
        }
        let host = std::process::id();
        // SAFETY: `prctl` and `getppid` are async-signal-safe and touch nothing of the parent's.
        unsafe {
            command.pre_exec(move || {
                if libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGTERM) == -1 {
                    return Err(std::io::Error::last_os_error());
                }
                // Ended already, before the signal was set: nothing would send it.
                if libc::getppid() as u32 != host {
                    return Err(std::io::Error::other(
                        "the agent host ended before its agent started",
                    ));
                }
                Ok(())
            });
        }
    }
    #[cfg(not(target_os = "linux"))]
    let _ = command;
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.get(1).map(String::as_str) == Some("--sandbox-tools") {
        use std::os::unix::net::UnixStream;
        let mut stream = UnixStream::connect(&args[2]).expect("sandbox tool socket");
        let mut input = stream.try_clone().unwrap();
        std::thread::spawn(move || {
            let _ = std::io::copy(&mut std::io::stdin().lock(), &mut input);
            let _ = input.shutdown(std::net::Shutdown::Write);
        });
        let _ = std::io::copy(&mut stream, &mut std::io::stdout().lock());
        return;
    }
    if args.get(1).map(String::as_str) == Some("--usage") {
        let Some(claude_path) = args.get(2) else {
            eprintln!("usage: cc-agent-host --usage <claude>");
            std::process::exit(2);
        };
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .expect("tokio current_thread runtime");
        if let Err(err) = rt.block_on(usage::print_usage(claude_path)) {
            eprintln!("{err}");
            std::process::exit(1);
        }
        std::process::exit(0);
    }

    let Some(run_dir) = args.get(1) else {
        eprintln!("usage: cc-agent-host <run dir>");
        std::process::exit(2);
    };
    let run_dir = PathBuf::from(run_dir);
    let _ = RUN_DIR.set(run_dir.clone());
    let record_path = run_dir.join("host.json");

    // Create host.json exclusively (0600) before binding host.sock; a second host exits 3.
    let mut open_opts = OpenOptions::new();
    open_opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        open_opts.mode(0o600);
    }
    match open_opts.open(&record_path) {
        Ok(mut file) => {
            let host_file = HostFile {
                protocol_version: HOST_PROTOCOL_VERSION,
                host_pid: std::process::id() as i32,
            };
            let json = serde_json::to_string(&host_file).expect("HostFile serialization");
            if let Err(err) = file.write_all(json.as_bytes()).and_then(|()| file.flush()) {
                eprintln!("could not write {}: {err}", record_path.display());
                std::process::exit(1);
            }
        }
        Err(err) if err.kind() == ErrorKind::AlreadyExists => {
            eprintln!(
                "{} exists: another host has this run",
                record_path.display()
            );
            std::process::exit(3);
        }
        Err(err) => {
            eprintln!("could not create {}: {err}", record_path.display());
            std::process::exit(1);
        }
    }

    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .expect("tokio current_thread runtime");
    let local = tokio::task::LocalSet::new();
    rt.block_on(local.run_until(run_host(run_dir)));
}

async fn run_host(run_dir: PathBuf) {
    let socket_path = run_dir.join("host.sock");
    let _ = std::fs::remove_file(&socket_path);
    let listener = match UnixListener::bind(&socket_path) {
        Ok(l) => l,
        Err(err) => {
            eprintln!("could not bind {}: {err}", socket_path.display());
            std::process::exit(1);
        }
    };

    let state = Rc::new(RefCell::new(HostState {
        link: Link::new(),
        facts: Facts::default(),
        driver: Driver::None,
    }));

    // Exit 4 if no `start` arrives within 30 s.
    let (cancel_no_start_tx, cancel_no_start_rx) = oneshot::channel::<()>();
    let cancel_no_start = Rc::new(RefCell::new(Some(cancel_no_start_tx)));
    tokio::task::spawn_local(async move {
        tokio::select! {
            _ = cancel_no_start_rx => {}
            _ = tokio::time::sleep(std::time::Duration::from_secs(30)) => {
                eprintln!("no start within 30 s");
                std::process::exit(4);
            }
        }
    });

    let mut next_conn_id: u64 = 1;
    loop {
        match listener.accept().await {
            Ok((stream, _addr)) => {
                let conn_id = next_conn_id;
                next_conn_id += 1;
                spawn_connection(
                    stream,
                    conn_id,
                    Rc::clone(&state),
                    Rc::clone(&cancel_no_start),
                );
            }
            Err(_) => {
                tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            }
        }
    }
}

fn spawn_connection(
    stream: UnixStream,
    conn_id: u64,
    state: Rc<RefCell<HostState>>,
    cancel_no_start: Rc<RefCell<Option<oneshot::Sender<()>>>>,
) {
    let (mut reader, mut writer) = stream.into_split();
    let (conn, mut close_rx_w, mut close_rx_r) = ConnHandle::new(conn_id);

    // Writer task: streams 64 KiB chunks of kept frames strictly in seq order.
    let conn_w = Rc::clone(&conn);
    let state_w = Rc::clone(&state);
    tokio::task::spawn_local(async move {
        loop {
            if conn_w.closed.get() {
                break;
            }
            let gen = conn_w.attach_gen.get();
            let written = conn_w.written_seq.get();
            let next = state_w.borrow().link.next_chunk(conn_id, written);
            if let Some((buf, end_seq)) = next {
                tokio::select! {
                    biased;
                    _ = &mut close_rx_w => break,
                    res = writer.write_all(&buf) => {
                        if res.is_err() {
                            conn_w.close();
                            state_w.borrow_mut().link.closed(conn_id);
                            break;
                        }
                        if conn_w.attach_gen.get() == gen {
                            conn_w.written_seq.set(end_seq);
                        }
                    }
                }
                continue;
            }
            tokio::select! {
                biased;
                _ = &mut close_rx_w => break,
                _ = conn_w.notify.notified() => {}
            }
        }
        let _ = writer.shutdown().await;
    });

    // Reader task: reads raw bytes, splits complete `\n`-terminated lines (preserving split
    // multibyte UTF-8 across chunks), and dispatches all lines in each read synchronously.
    let conn_r = Rc::clone(&conn);
    let state_r = Rc::clone(&state);
    tokio::task::spawn_local(async move {
        let mut buf = Vec::<u8>::with_capacity(8 * 1024);
        let mut chunk = [0u8; 8 * 1024];
        let mut scan_from = 0usize;
        loop {
            if conn_r.closed.get() {
                break;
            }
            let read_res = tokio::select! {
                biased;
                _ = &mut close_rx_r => break,
                res = reader.read(&mut chunk) => res,
            };
            match read_res {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    if conn_r.closed.get() {
                        break;
                    }
                    buf.extend_from_slice(&chunk[..n]);
                    let mut start = 0usize;
                    let mut search_from = scan_from;
                    while let Some(rel) = buf[search_from..].iter().position(|&b| b == b'\n') {
                        let end = search_from + rel;
                        let mut line_bytes = &buf[start..end];
                        if line_bytes.ends_with(b"\r") {
                            line_bytes = &line_bytes[..line_bytes.len() - 1];
                        }
                        if !line_bytes.is_empty() {
                            if let Ok(text) = std::str::from_utf8(line_bytes) {
                                apply_line(&state_r, &conn_r, &cancel_no_start, text);
                                if conn_r.closed.get() {
                                    break;
                                }
                            }
                        }
                        start = end + 1;
                        search_from = start;
                    }
                    if start > 0 {
                        buf.drain(..start);
                    }
                    scan_from = buf.len();
                }
            }
        }
        conn_r.close();
        state_r.borrow_mut().link.closed(conn_id);
    });
}

fn apply_line(
    state_rc: &Rc<RefCell<HostState>>,
    conn: &Rc<ConnHandle>,
    cancel_no_start: &Rc<RefCell<Option<oneshot::Sender<()>>>>,
    text: &str,
) {
    if conn.closed.get() {
        return;
    }
    if let Some(ack_seq) = parse_canonical_ack(text) {
        let drained = state_rc.borrow_mut().link.ack(ack_seq);
        if drained {
            std::process::exit(0);
        }
        return;
    }
    let Ok(msg) = serde_json::from_str::<ToHost>(text) else {
        return;
    };

    let instructions = match &msg {
        ToHost::SandboxStart {
            instructions,
            workspace,
            ..
        } => Some((instructions.clone(), workspace.clone())),
        _ => None,
    };
    match msg {
        ToHost::Attach { after } => {
            let drained = {
                let mut st = state_rc.borrow_mut();
                let pending = st.pending();
                let HostState { link, facts, .. } = &mut *st;
                link.attach(Rc::clone(conn), after, facts, pending)
            };
            if drained {
                std::process::exit(0);
            }
        }
        ToHost::Ack { seq } => {
            let drained = state_rc.borrow_mut().link.ack(seq);
            if drained {
                std::process::exit(0);
            }
        }
        ToHost::Start {
            uuid,
            options,
            prompt,
        }
        | ToHost::SandboxStart {
            uuid,
            options,
            prompt,
            ..
        } => {
            let mut finish_now = false;
            let should_spawn = {
                let mut st = state_rc.borrow_mut();
                if !matches!(st.driver, Driver::None) {
                    None
                } else {
                    if let Some(tx) = cancel_no_start.borrow_mut().take() {
                        let _ = tx.send(());
                    }
                    match options.agent {
                        AgentKind::Claude => {
                            st.facts = start_facts(&options);
                            st.driver = Driver::Claude(ClaudeDriver::new(
                                uuid,
                                prompt,
                                options,
                                instructions,
                            ));
                            Some(false)
                        }
                        AgentKind::Acp(provider) => {
                            st.facts = start_facts(&options);
                            st.driver =
                                Driver::Acp(AcpDriver::new(provider.spec(), uuid, prompt, options));
                            Some(true)
                        }
                        ref other => {
                            st.driver = Driver::Ended;
                            st.link.send(Outgoing::outcome_refused(
                                uuid,
                                format!("agent host cannot run {}", other.display_name()),
                            ));
                            st.link.send(Outgoing::Exited {
                                code: Some(1),
                                signal: None,
                            });
                            finish_now = st.link.finish();
                            None
                        }
                    }
                }
            };
            if finish_now {
                std::process::exit(0);
            }
            match should_spawn {
                Some(true) => spawn_acp(Rc::clone(state_rc)),
                Some(false) => spawn_claude(Rc::clone(state_rc)),
                None => {}
            }
        }
        ToHost::Say { uuid, text } => {
            let mut st = state_rc.borrow_mut();
            let HostState { link, driver, .. } = &mut *st;
            match driver {
                Driver::None | Driver::Ended => {
                    link.send(Outgoing::outcome_refused(
                        uuid,
                        "the session is not taking messages",
                    ));
                }
                Driver::Claude(drv) => drv.say(link, uuid, text, false),
                Driver::Acp(drv) => drv.say(link, uuid, text),
            }
        }
        ToHost::Wake { uuid, text } => {
            let mut st = state_rc.borrow_mut();
            let HostState { link, driver, .. } = &mut *st;
            match driver {
                Driver::None | Driver::Ended => {
                    link.send(Outgoing::outcome_refused(
                        uuid,
                        "the session is not taking messages",
                    ));
                }
                Driver::Claude(drv) => drv.say(link, uuid, text, true),
                Driver::Acp(drv) => drv.say(link, uuid, text),
            }
        }
        ToHost::Answer {
            uuid,
            tool_use_id,
            decision,
        } => {
            let mut st = state_rc.borrow_mut();
            let HostState { link, driver, .. } = &mut *st;
            match driver {
                Driver::None | Driver::Ended => {
                    link.send(Outgoing::outcome_refused(
                        uuid,
                        "the request is no longer open",
                    ));
                }
                Driver::Claude(drv) => drv.answer(link, uuid, tool_use_id, decision),
                Driver::Acp(drv) => drv.answer(link, uuid, tool_use_id, decision),
            }
        }
        ToHost::SetModel {
            uuid,
            model,
            effort,
        } => {
            let mut st = state_rc.borrow_mut();
            let HostState { link, driver, .. } = &mut *st;
            match driver {
                Driver::None | Driver::Ended => {
                    link.send(Outgoing::outcome_refused(
                        uuid,
                        "the session has not started",
                    ));
                }
                Driver::Claude(drv) => drv.setting(
                    link,
                    SettingCommand::SetModel {
                        uuid,
                        model,
                        effort,
                    },
                ),
                Driver::Acp(drv) => drv.setting(
                    link,
                    SettingCommand::SetModel {
                        uuid,
                        model,
                        effort,
                    },
                ),
            }
        }
        ToHost::SetMode { uuid, mode } => {
            let mut st = state_rc.borrow_mut();
            let HostState { link, driver, .. } = &mut *st;
            match driver {
                Driver::None | Driver::Ended => {
                    link.send(Outgoing::outcome_refused(
                        uuid,
                        "the session has not started",
                    ));
                }
                Driver::Claude(drv) => drv.setting(link, SettingCommand::SetMode { uuid, mode }),
                Driver::Acp(drv) => drv.setting(link, SettingCommand::SetMode { uuid, mode }),
            }
        }
        ToHost::RewindFiles {
            uuid,
            user_message_id,
            dry_run,
        } => {
            tokio::task::spawn_local(claude::rewind_files(
                Rc::clone(state_rc),
                uuid,
                user_message_id,
                dry_run,
            ));
        }
        ToHost::Interrupt { uuid, turn_id } => {
            let mut st = state_rc.borrow_mut();
            let HostState { link, driver, .. } = &mut *st;
            match driver {
                Driver::None | Driver::Ended => {
                    link.send(Outgoing::outcome_refused(uuid, "that turn is not running"));
                }
                Driver::Claude(drv) => drv.interrupt(link, uuid, turn_id),
                Driver::Acp(drv) => drv.interrupt(link, uuid, turn_id),
            }
        }
        ToHost::Stop { .. } => {
            let mut st = state_rc.borrow_mut();
            let HostState { link, driver, .. } = &mut *st;
            match driver {
                Driver::None | Driver::Ended => {}
                Driver::Claude(drv) => drv.stop(state_rc, link),
                Driver::Acp(drv) => drv.stop(link),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use protocol::host::{McpCommand, StartOptions, Trust};

    pub(crate) fn start_opts(agent: AgentKind) -> StartOptions {
        StartOptions {
            agent,
            cwd: "/tmp".into(),
            claude_path: "/usr/bin/true".into(),
            permission_mode: None,
            trust: Trust::Trusted,
            resume: None,
            resume_session_at: None,
            fork_session: false,
            enable_file_checkpointing: false,
            model: None,
            model_providers: Vec::new(),
            served_models: Vec::new(),
            effort: None,
            worktree: None,
            additional_directories: Vec::new(),
            mail: McpCommand {
                command: "/usr/bin/true".into(),
                args: Vec::new(),
            },
        }
    }

    #[test]
    fn unsupported_agent_start_finishes_link_and_blocks_subsequent_start() {
        let state = Rc::new(RefCell::new(HostState {
            link: Link::new(),
            facts: Facts::default(),
            driver: Driver::None,
        }));
        let (conn, _r1, _r2) = ConnHandle::new(1);
        let (tx, _rx) = oneshot::channel();
        let cancel_no_start = Rc::new(RefCell::new(Some(tx)));

        let start_codex = serde_json::to_string(&ToHost::Start {
            uuid: "u-codex".into(),
            options: start_opts(AgentKind::Codex),
            prompt: "hi".into(),
        })
        .unwrap();
        apply_line(&state, &conn, &cancel_no_start, &start_codex);

        assert!(matches!(state.borrow().driver, Driver::Ended));
        // Second Start after Exited must be ignored (cannot spawn Claude after Exited).
        let start_claude = serde_json::to_string(&ToHost::Start {
            uuid: "u-claude".into(),
            options: start_opts(AgentKind::Claude),
            prompt: "hi".into(),
        })
        .unwrap();
        apply_line(&state, &conn, &cancel_no_start, &start_claude);
        assert!(matches!(state.borrow().driver, Driver::Ended));

        // Verify exact frames emitted: outcome(refused) then exited(code=1).
        let frames = state.borrow().link.kept_frames();
        assert_eq!(frames.len(), 2);
        assert!(matches!(
            &frames[0],
            protocol::host::FromHost::Outcome {
                uuid,
                status: protocol::host::OutcomeStatus::Refused,
                ..
            } if uuid == "u-codex"
        ));
        assert!(matches!(
            &frames[1],
            protocol::host::FromHost::Exited {
                code: Some(1),
                signal: None,
                ..
            }
        ));

        // Link was marked finished so acknowledging both emitted frames drains cleanly.
        assert!(!state.borrow_mut().link.ack(1));
        assert!(state.borrow_mut().link.ack(2));
    }
}
