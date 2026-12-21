//! A Claude run's agent host, from ccd's side (P0 §2.1 H1-H3). An Antigravity run is hosted
//! the same way, its host speaking the Agent Client Protocol to `agy acp`.
//!
//! ccd writes the run's row first, with the app's start request id, so a repeated
//! request finds the run instead of starting another. Then it makes the run's folder
//! `<root>/runs/<uid>/` (0700) and spawns `cc-agent-host <run dir>` through the login
//! shell, in a session of its own so it outlives ccd. The host writes `host.json`; ccd
//! admits the pid in it only if it is the child ccd spawned, and records it with the
//! birth time the kernel gives it. ccd then attaches over `host.sock`, commits the
//! host's first `state` before acknowledging it, and sends `start`. The connection
//! stays with a link task that commits and acknowledges each message in sequence
//! order and stops at the first one it does not apply, which the host keeps, so
//! nothing is acknowledged that was not stored. The start's outcome, committed by the
//! link, makes the run `live` or `failed`, and the app's answer waits for it. A restarted
//! ccd attaches each host still running again from its run's cursor ([`attach_run`]). An
//! app's message to a live run goes to its host as `say` ([`send_text`]), and the
//! person's words are filed once the host has taken them; its command menu is what its
//! claude last reported ([`catalog`]), and an app changes its model, effort and mode
//! ([`set_setting`]). An
//! app ends a live run ([`stop_run`]), a Codex run on the engine as well: it is `stopping`,
//! its link takes the graceful step if it is attached (a Claude host is sent `stop`), and a
//! host that has not exited 10 s later is stopped by its group ([`escalate_stop`]).
//!
//! The lines are [`protocol::host`]'s; the host is mac/agent-host.

use std::collections::HashMap;
use std::ffi::OsString;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use protocol::agent::AgentKind;
use protocol::config::Config;
use protocol::event::{Event, EventKind, Lifecycle, PendingEvent, SessionKey, Source};
use protocol::event::{MenuMode, MenuModel, RunMenus};
use protocol::host::{
    FromHost, HostFile, McpCommand, OutcomeStatus, StartOptions, ToHost, Trust,
    HOST_PROTOCOL_VERSION,
};
use protocol::proc_identity::{
    group_has_members, group_warrant, is_zombie, liveness, read_birth_identity, BootIdentity,
    GroupWarrant, Liveness, ProcessIdentity,
};
use protocol::sdk_map::Signal;
use protocol::ws::{
    AnswerDecision, AnswerOutcome, AnswerPath, AnswerResult, AnsweredOn, Applies,
    CommandCatalogResult, CommandEntry, ResolvedBy, SendTextResult, SettingResult, StartFailure,
    StartSessionResult, StopRunResult,
};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines};
use tokio::net::unix::{OwnedReadHalf, OwnedWriteHalf};
use tokio::net::UnixStream;
use tokio::sync::oneshot;
use tokio::time::Instant;

use crate::codex_host::InterruptReport;
use crate::state::Daemon;
use crate::store::{
    AcpUsage, AnswerClaim, HostedCommands, HostedRun, MutationClaimRow, RunNotes, SessionRow,
    TextClaim,
};

/// The agent host's file name, beside ccd's own executable.
const HOST_BIN: &str = "cc-agent-host";

/// How often ccd looks again while it waits on a host, but for a new host's `host.json` and
/// socket ([`FRESH_POLL`]).
const POLL: Duration = Duration::from_millis(50);

/// How often a start looks for the `host.json` and the socket of the host it has just spawned,
/// which come up within a few hundred ms: each look reads `host.json` or tries the socket, and
/// asks whether the host has ended; a host ready between two is noticed within this.
const FRESH_POLL: Duration = Duration::from_millis(5);

/// How long a dead host may stay an unreaped zombie while ccd waits to signal its group. On
/// macOS a zombie's birth cannot be read, so its group is warranted only once its pid is free;
/// Linux reads a zombie's birth, and the warrant passes at once.
const ZOMBIE_WAIT: Duration = Duration::from_secs(5);

/// How long a dead host's group has after SIGTERM before SIGKILL (decision 179).
const TERM_GRACE: Duration = Duration::from_secs(5);

/// How long a run sent `stop` has to exit before its host's group is stopped (H5).
const STOP_GRACE: Duration = Duration::from_secs(10);

/// The end of a run the person ended (End Session), however it ended. It carries no exit code: the
/// person asked for the stop, so claude's code (1 when it was mid-turn) says nothing; it says who
/// ended it ([`protocol::event::ENDED_BY`]).
pub(crate) fn stopped_end() -> serde_json::Value {
    serde_json::json!({
        "exit_code": null,
        "reason": "Stopped",
        protocol::event::ENDED_BY: protocol::event::ENDED_BY_PERSON,
    })
}

/// The end's reason for a `live` run whose agent ended without ccd stopping it: its host
/// found gone ([`end_if_host_gone`]), or a Claude run's claude exiting on its own. An end the
/// person's next message relaunches a run from ([`relaunch`], [`crate::codex_host::relaunch`]),
/// as End run's is ([`stopped_end`]).
pub(crate) const PROCESS_ENDED: &str = "Stopped: its process ended";

/// How the agent host begins its refusal of a start whose claude exited before its initialize
/// (`cc-agent-host/src/claude.rs`).
const CLAUDE_EXITED: &str = "Claude Code process exited with code";

/// One Claude start, as the app asked for it and the checks before the row resolved it.
pub(crate) struct Run<'a> {
    /// The agent the host runs: Claude, or Antigravity through `agy acp`.
    pub agent: AgentKind,
    /// This daemon's state folder, which holds `runs/`.
    pub root: &'a Path,
    pub request_id: &'a str,
    /// The folder the run starts in.
    pub cwd: &'a str,
    pub prompt: &'a str,
    /// The app's model. Claude Code's own `default` is sent as none, so the run starts
    /// with the model its settings name.
    pub model: Option<&'a str>,
    /// A new worktree for claude to make and start in, when the app asked for one.
    pub worktree: Option<&'a str>,
    /// The answer to "trust this folder?" the run starts with: the one the start resolved
    /// for the folder it names, lowered to not trusted when the folder the run runs in has
    /// its own `not_trusted` answer. Trusted, claude loads the project it runs in; not
    /// trusted, only the person's own settings and CodeConnect's MCP server (decision
    /// 157, the host's `queryOptions`).
    pub trust: Trust,
    /// The agent's binary the start's check found: claude, or Antigravity's agy.
    pub claude_path: &'a str,
    /// The agent host to spawn.
    pub host_bin: &'a Path,
    /// The `codeconnect` binary, which runs the run's mail server.
    pub codeconnect: &'a Path,
    /// The start's environment, the one its claude check read: the host and claude
    /// get it as it is, with only `CODECONNECT_SESSION_UID` added.
    pub environment: &'a HashMap<OsString, OsString>,
    /// The account recorded when the run starts.
    pub account: Option<&'a crate::accounts::AccountEnv>,
    /// Uploads sent for the start, moved into the run's folder once it is named, before its
    /// first message: their paths are that message's last lines.
    pub attachments: crate::uploads::Pending<'a>,
    /// The run may start sessions ([`protocol::ipc::mail_server_args`]): a Claude run that was not itself started.
    /// Antigravity never does.
    pub starts: bool,
    /// The mode and effort the run starts in: a started run's approved ones; None, the agent's own.
    pub permission_mode: Option<&'a str>,
    pub effort: Option<&'a str>,
}

/// The run's folder: `<root>/runs/<uid>/`.
pub(crate) fn run_dir(root: &Path, uid: &str) -> PathBuf {
    root.join("runs").join(uid)
}

/// The agent host ccd spawns: `agent_host_bin` when the config names one, else the one
/// beside ccd's own executable, where the Mac app installs it.
pub(crate) fn host_binary(config: &Config) -> Result<PathBuf, String> {
    if let Some(bin) = &config.agent_host_bin {
        return Ok(PathBuf::from(bin));
    }
    std::env::current_exe()
        .map(|exe| exe.with_file_name(HOST_BIN))
        .map_err(|err| format!("could not find this daemon's own executable: {err}"))
}

/// The answer for a start whose request id already has a run (H1): that run.
pub(crate) fn answer_for(run: HostedRun) -> StartSessionResult {
    match run.lifecycle {
        Lifecycle::Failed => failed("did not start".into()),
        _ => StartSessionResult::Started {
            session_uid: run.session_uid,
            cwd: Some(run.cwd),
        },
    }
}

/// What became of a run's `start`, as its link committed it: `Ok` once the start is
/// done, or why it is not ([`NotBegun`]).
type Begun = Result<(), NotBegun>;

/// Why a run's `start` is not done: the host refused it, which its link committed, or the link ended before any
/// outcome, when claude may have taken the start all the same.
#[derive(Debug)]
enum NotBegun {
    Refused(String),
    Ended(String),
}

/// Start `run`: its row, its folder, its host, the first attach and `start`, then the
/// answer from the start's outcome.
pub(crate) async fn start(daemon: &Arc<Daemon>, run: Run<'_>) -> StartSessionResult {
    start_within(daemon, run, crate::start_session::START_TIMEOUT).await
}

/// [`start`], with `timeout` for all of it, from the row to the outcome: the tests'
/// way to a deadline shorter than START_TIMEOUT.
async fn start_within(daemon: &Arc<Daemon>, run: Run<'_>, timeout: Duration) -> StartSessionResult {
    // The run and its first message are named together, before the row: the start's
    // uuid is the one claude stamps on that message.
    let (uid, start_uuid) = match daemon
        .new_session_uid()
        .await
        .and_then(|uid| Ok((uid, protocol::uid::uuid_v4()?)))
    {
        Ok(names) => names,
        Err(err) => return failed(format!("could not name the session: {err}")),
    };
    // The start's uploads become the run's before anything of it is recorded or sent: a start
    // that cannot take them records nothing, and leaves them where they were.
    let prompt = match daemon
        .uploads
        .adopt(&crate::uploads::root(), run.attachments, &uid)
    {
        Ok(paths) => crate::uploads::attached(run.prompt.to_string(), &paths),
        Err(why) => return failed(why),
    };
    let run = Run {
        prompt: &prompt,
        ..run
    };
    let start = ToHost::Start {
        uuid: start_uuid.clone(),
        options: start_options(&uid, &run).await,
        prompt: run.prompt.to_string(),
    };
    let line = match serde_json::to_string(&start) {
        Ok(line) => line,
        Err(err) => return failed(format!("could not write the session's start: {err}")),
    };
    let now = protocol::time::now_rfc3339();
    let row = SessionRow {
        session_uid: uid.clone(),
        session_id: uid.clone(),
        cwd: run.cwd.to_string(),
        claude_session_id: None,
        transcript_path: None,
        lifecycle: Lifecycle::Starting,
        created_at: now.clone(),
        updated_at: now,
        agent: run.agent.clone(),
        codex_thread_id: None,
    };
    match daemon
        .db
        .begin_run(
            row,
            run.request_id.to_string(),
            Some(line),
            run.account.cloned(),
        )
        .await
    {
        Ok(Some(existing)) => return answer_for(existing),
        // Its branch and repository, read on a task of its own while it comes up.
        Ok(None) => daemon.refresh_tree(&uid),
        Err(err) => return failed(format!("could not record the session: {err:#}")),
    }
    let deadline = Instant::now() + timeout;
    let begun = match bring_up(daemon, &uid, &start_uuid, &start, &run, deadline, false).await {
        Ok(begun) => begun,
        // Before `start` no claude can exist (the host exits by itself at 30 s), so the
        // run has failed.
        Err(detail) => {
            if let Err(err) = daemon
                .db
                .set_lifecycle(uid.clone(), Lifecycle::Failed)
                .await
            {
                crate::log_error!("could not mark {uid} failed: {err:#}");
            }
            return failed(detail);
        }
    };
    // From `start` on, claude may be running, so only the outcome the link commits, or the
    // host's end, ends the run: a link that ends first, its host still running, leaves it
    // `starting`, protected from deletion.
    let started = StartSessionResult::Started {
        session_uid: uid,
        // A start in a new worktree does not know its folder until claude reports it.
        cwd: run.worktree.is_none().then(|| run.cwd.to_string()),
    };
    match tokio::time::timeout_at(deadline, begun).await {
        Ok(Ok(Ok(()))) => started,
        Ok(Ok(Err(NotBegun::Refused(detail) | NotBegun::Ended(detail)))) => failed(detail),
        Ok(Err(_)) => failed("the agent host's link ended".into()),
        // No outcome yet. The run exists and is starting, and its link keeps applying
        // what comes, so a late outcome still makes it `live` or `failed`.
        Err(_) => started,
    }
}

fn failed(detail: String) -> StartSessionResult {
    StartSessionResult::Failed {
        reason: StartFailure::LaunchFailed,
        detail,
    }
}

/// The run's folder, its host spawned and admitted, attached, and `start` sent, by
/// `deadline`: then what the link will commit of the start's outcome. A relaunch launches
/// into the run's existing folder: the dead host's `host.json` removed, since a host makes
/// its own exclusively (it removes a stale `host.sock` itself), and `host.log` appended to.
async fn bring_up(
    daemon: &Arc<Daemon>,
    uid: &str,
    start_uuid: &str,
    start: &ToHost,
    run: &Run<'_>,
    deadline: Instant,
    relaunch: bool,
) -> Result<oneshot::Receiver<Begun>, String> {
    let dir = run_dir(run.root, uid);
    let log = if relaunch {
        match std::fs::remove_file(dir.join("host.json")) {
            Err(err) if err.kind() != io::ErrorKind::NotFound => {
                return Err(format!(
                    "could not remove the session's old host.json: {err}"
                ))
            }
            _ => {}
        }
        std::fs::OpenOptions::new()
            .append(true)
            .open(dir.join("host.log"))
            .map_err(|err| format!("could not open the session's host.log: {err}"))?
    } else {
        crate::start_session::make_run_dir(run.root, &dir).map_err(|err| {
            format!(
                "could not make the session's folder {}: {err}",
                dir.display()
            )
        })?
    };
    // What the log held before this launch, so a failure reads only this launch's words.
    let since = log.metadata().map(|meta| meta.len()).unwrap_or(0);
    if let Some(account) = run.account {
        account
            .prepare_claude(run.environment)
            .await
            .map_err(|err| format!("could not prepare the Claude account: {err}"))?;
    }
    let mut child = crate::start_session::spawn_detached(
        run.environment,
        run.account,
        &[run.host_bin.as_os_str(), dir.as_os_str()],
        Path::new(run.cwd),
        uid,
        log,
        daemon.sandbox.get().is_some(),
    )
    .map_err(|err| format!("could not run the login shell: {err}"))?;
    let spawned = child.id();
    let attached = attach(
        daemon,
        uid,
        start_uuid,
        run.prompt,
        start,
        &dir,
        since,
        spawned,
        &mut child,
        deadline,
        Some(run.account.map(|account| account.id().to_string())),
    )
    .await;
    crate::start_session::reap(child);
    attached
}

#[allow(clippy::too_many_arguments)]
async fn attach(
    daemon: &Arc<Daemon>,
    uid: &str,
    start_uuid: &str,
    start_prompt: &str,
    start: &ToHost,
    dir: &Path,
    since: u64,
    spawned: Option<u32>,
    child: &mut tokio::process::Child,
    deadline: Instant,
    account: Option<Option<String>>,
) -> Result<oneshot::Receiver<Begun>, String> {
    let record = host_record(dir, since, child, deadline).await?;
    if record.protocol_version != HOST_PROTOCOL_VERSION {
        return Err(format!(
            "the agent host speaks version {} of its protocol, and this CodeConnect speaks {}",
            record.protocol_version, HOST_PROTOCOL_VERSION
        ));
    }
    if u32::try_from(record.host_pid).ok() != spawned {
        return Err("host.json names a process this daemon did not start".into());
    }
    let host = ProcessIdentity {
        pid: record.host_pid,
        birth: read_birth_identity(record.host_pid)
            .ok_or("could not read the agent host's start time")?,
    };
    daemon
        .db
        .record_host(
            uid.to_string(),
            host,
            protocol::proc_identity::boot_identity(),
        )
        .await
        .map_err(|err| format!("could not record the agent host: {err:#}"))?;

    let stream = host_socket(dir, since, child, deadline).await?;
    let (read, mut write) = stream.into_split();
    let mut lines = BufReader::new(read).lines();
    send(&mut write, &ToHost::Attach { after: 0 }).await?;
    // A new host keeps nothing yet, so the first line it sends is its state.
    let first = tokio::time::timeout_at(deadline, lines.next_line())
        .await
        .map_err(|_| "the agent host sent nothing after the attach".to_string())?
        .map_err(|err| format!("could not read the agent host: {err}"))?
        .ok_or("the agent host closed the connection")?;
    match serde_json::from_str::<FromHost>(&first) {
        Ok(FromHost::State { seq, .. }) => commit_and_ack(daemon, uid, host, seq, &mut write)
            .await
            .map_err(|why| format!("could not commit the agent host's state: {why}"))?,
        _ => return Err("the agent host's first message was not its state".into()),
    }
    send(&mut write, start).await?;
    // The link is a task of its own, so the start's answer timing out never ends it.
    let (begun, outcome) = oneshot::channel();
    tokio::spawn(link(
        Arc::clone(daemon),
        uid.to_string(),
        host,
        Linked {
            start_uuid: start_uuid.to_string(),
            start_prompt: start_prompt.to_string(),
            lifecycle: Lifecycle::Starting,
            acp_usage: AcpUsage::default(),
            turn: None,
            resend: None,
            replayed: true,
            resumed: resumes(Some(start)),
            effort: start_effort(Some(start)),
            account,
            launch_log: Some((dir.to_path_buf(), since)),
        },
        Some(begun),
        lines,
        write,
    ));
    Ok(outcome)
}

/// A restarted ccd's link to the run `uid`'s recorded host `host`, alive when recovery
/// found it (H8): its socket, waited for while the host is alive and not yet listening,
/// as a new host's is; then `attach` from the run's cursor and the link, which reads from
/// the store what the connection that started the run knew. A run still starting gets
/// its stored `start` at the first `state`, once the replay is over, and a run stopping, or one its switch was
/// ending, gets `stop` again there (H8). When it cannot connect, the run's host is checked as at
/// the link's end ([`end_if_host_gone`]).
pub(crate) async fn attach_run(
    daemon: Arc<Daemon>,
    root: PathBuf,
    uid: String,
    host: ProcessIdentity,
) {
    let linked = match daemon.db.hosted_link(uid.clone()).await {
        Ok(Some(linked)) => linked,
        Ok(None) => return,
        Err(err) => {
            crate::log_error!("{uid}: could not read its run to attach its host: {err:#}");
            return;
        }
    };
    let deadline = Instant::now() + crate::start_session::START_TIMEOUT;
    let connected = connect(&run_dir(&root, &uid).join("host.sock"), POLL, || {
        if liveness(&host) != Liveness::Alive {
            return Err("the agent host is no longer running".into());
        }
        if Instant::now() >= deadline {
            return Err(format!(
                "the agent host did not listen within {} s",
                crate::start_session::START_TIMEOUT.as_secs()
            ));
        }
        Ok(())
    })
    .await;
    let attached = match connected {
        Ok(stream) => {
            let (read, mut write) = stream.into_split();
            send(
                &mut write,
                &ToHost::Attach {
                    after: linked.cursor,
                },
            )
            .await
            .map(|()| (read, write))
        }
        Err(why) => Err(why),
    };
    let (read, write) = match attached {
        Ok(halves) => halves,
        Err(why) => {
            crate::log_info!("{uid}: its agent host was not attached again: {why}");
            end_if_host_gone(&daemon, &uid).await;
            return;
        }
    };
    let start = linked
        .start
        .as_deref()
        .and_then(|line| serde_json::from_str::<ToHost>(line).ok());
    let (start_uuid, start_prompt) = match &start {
        Some(ToHost::Start { uuid, prompt, .. }) => (uuid.clone(), prompt.clone()),
        _ => (String::new(), String::new()),
    };
    let effort = start_effort(start.as_ref());
    // A live run its switch was ending is stopped again, as a stopping run is: a host that had the stop ignores it.
    let moving = linked.lifecycle == Lifecycle::Live
        && matches!(
            daemon.db.switch_state(uid.clone()).await,
            Ok(Some(crate::store::Store::SWITCH_MOVED))
        );
    let resend = match linked.lifecycle {
        Lifecycle::Starting => start,
        _ if linked.lifecycle == Lifecycle::Stopping || moving => match protocol::uid::uuid_v4() {
            Ok(uuid) => Some(ToHost::Stop { uuid }),
            Err(err) => {
                crate::log_error!("{uid}: could not name its stop: {err}");
                None
            }
        },
        _ => None,
    };
    link(
        daemon,
        uid,
        host,
        Linked {
            start_uuid,
            start_prompt,
            lifecycle: linked.lifecycle,
            acp_usage: linked.acp_usage,
            turn: linked.turn,
            resend,
            replayed: false,
            // The run's last turn is carried, so no start is stamped here: a ccd restart in
            // the seconds of a relaunch files its resumed start with no source (a written miss).
            resumed: false,
            effort,
            // A relaunch's start goes on the account it was launched on, which its begin recorded.
            account: linked.launched,
            launch_log: None,
        },
        None,
        BufReader::new(read).lines(),
        write,
    )
    .await;
}

/// The `host.json` a host just spawned in `dir` writes, waited for until the host ends or
/// `deadline` passes.
async fn host_record(
    dir: &Path,
    since: u64,
    child: &mut tokio::process::Child,
    deadline: Instant,
) -> Result<HostFile, String> {
    loop {
        if let Some(record) = read_host_file(&dir.join("host.json")) {
            return Ok(record);
        }
        crate::start_session::give_up_if_ended(
            dir,
            since,
            child,
            deadline,
            "the agent host did not write host.json",
        )?;
        tokio::time::sleep(FRESH_POLL).await;
    }
}

/// The socket of a host just spawned in `dir`, connected once it listens, tried every [`FRESH_POLL`] until the host
/// ends or `deadline` passes.
async fn host_socket(
    dir: &Path,
    since: u64,
    child: &mut tokio::process::Child,
    deadline: Instant,
) -> Result<UnixStream, String> {
    connect(&dir.join("host.sock"), FRESH_POLL, || {
        crate::start_session::give_up_if_ended(
            dir,
            since,
            child,
            deadline,
            "the agent host did not listen",
        )
    })
    .await
}

/// Connect to a host's socket, waiting `pause` between tries while it is not yet there or
/// not yet listening, until `give_up` says why not to wait any longer.
async fn connect(
    socket: &Path,
    pause: Duration,
    mut give_up: impl FnMut() -> Result<(), String>,
) -> Result<UnixStream, String> {
    loop {
        match UnixStream::connect(socket).await {
            Ok(stream) => return Ok(stream),
            Err(err)
                if matches!(
                    err.kind(),
                    io::ErrorKind::NotFound | io::ErrorKind::ConnectionRefused
                ) =>
            {
                give_up()?;
                tokio::time::sleep(pause).await;
            }
            Err(err) => return Err(format!("could not reach the agent host: {err}")),
        }
    }
}

/// The run's `query()` options.
async fn start_options(uid: &str, run: &Run<'_>) -> StartOptions {
    let model = run
        .model
        .filter(|model| *model != "default")
        .map(str::to_string);
    // Asked only for a run on no model, the one place the host uses them.
    let served_models = match model {
        None => crate::accounts::served_models(&run.agent, run.account).await,
        Some(_) => Vec::new(),
    };
    StartOptions {
        agent: run.agent.clone(),
        cwd: run.cwd.to_string(),
        claude_path: run.claude_path.to_string(),
        // A start that names no mode leaves claude to pick its own: the person's `defaultMode`, else its default.
        // A start that names one, or a run another session started, starts in it.
        permission_mode: run.permission_mode.map(str::to_string),
        trust: run.trust,
        resume: None,
        resume_session_at: None,
        fork_session: false,
        enable_file_checkpointing: run.agent.is_claude(),
        model,
        model_providers: crate::accounts::model_providers(&run.agent, run.account),
        served_models,
        effort: run.effort.map(str::to_string),
        worktree: run.worktree.map(str::to_string),
        // Its own uploads folder and no other, so a file sent with a message is read without a
        // card ([`crate::uploads`]). Made now, so it is there for the run's whole life.
        additional_directories: match crate::uploads::session_folder(&crate::uploads::root(), uid) {
            Ok(folder) => vec![folder.to_string_lossy().into_owned()],
            Err(err) => {
                crate::log_error!("{uid}: could not make its uploads folder: {err}");
                Vec::new()
            }
        },
        mail: McpCommand {
            command: run.codeconnect.to_string_lossy().into_owned(),
            args: protocol::ipc::mail_server_args(
                uid,
                &protocol::socket_path(),
                run.starts && run.agent == AgentKind::Claude,
            ),
        },
    }
}

/// `host.json` once it is whole: the host creates it before it writes it.
fn read_host_file(path: &Path) -> Option<HostFile> {
    serde_json::from_slice(&std::fs::read(path).ok()?).ok()
}

async fn send(write: &mut OwnedWriteHalf, message: &ToHost) -> Result<(), String> {
    let mut line = serde_json::to_string(message).map_err(|err| err.to_string())?;
    line.push('\n');
    write
        .write_all(line.as_bytes())
        .await
        .map_err(|err| format!("could not write to the agent host: {err}"))
}

/// Commit `seq` as the run's cursor, then acknowledge it: never the other way round,
/// so the host drops only what is stored (H3).
async fn commit_and_ack(
    daemon: &Daemon,
    uid: &str,
    host: ProcessIdentity,
    seq: u64,
    write: &mut OwnedWriteHalf,
) -> Result<(), String> {
    match daemon.db.commit_cursor(uid.to_string(), host, seq).await {
        Ok(true) => send(write, &ToHost::Ack { seq }).await,
        Ok(false) => Err(format!(
            "message {seq} is not past the session's cursor for this host"
        )),
        Err(err) => Err(format!("{err:#}")),
    }
}

/// What a link carries from one of its run's SDK messages to the next.
struct Turns {
    /// The uuid of the run's latest `system/init`, which its turn's later events carry.
    init: Option<String>,
    /// Whether a `/clear` reset the conversation since that init, so the next init begins
    /// the cleared one.
    cleared: bool,
    /// The link's latest mark of a turn for the mail wake rule ([`next_mark`]).
    marked: i64,
    /// Whether the host has replayed what it kept ([`Linked::replayed`]).
    replayed: bool,
    /// Why the launch's first init starts a session: `startup`, or `resume` for a relaunch; none for a switch's
    /// relaunch, which is the switch itself, so no page of the conversation draws its start.
    launched: Option<&'static str>,
    /// The context the turn's latest top-level call left (its input, cache creation, cache read and output) and that
    /// call's model, for the turn's `usage` (minor 49); none until a call of the turn's own, and again at its result.
    context: Option<(u64, String)>,
    /// An ACP run's turn of its latest `acp` line: a line of another turn starts one.
    acp: Option<String>,
    /// An ACP run's context not yet filed, as committed with the cursor.
    acp_usage: AcpUsage,
    /// The note of the effort the start gave claude, held for a start with first words until claude's own init files
    /// the session's start, which it follows.
    start_effort: Option<PendingEvent>,
}

/// The mark of a turn's start or end at `now`, strictly after the link's latest one,
/// `last`: a turn's end and the next turn's start in one millisecond stay in that order,
/// so the rule never reads the second turn as ended.
fn next_mark(last: i64, now: i64) -> i64 {
    now.max(last + 1)
}

/// The usage limit Claude Code's `rate_limit_info` says a request was refused at, if it says one was: its
/// `errorCode`, else its `rateLimitType`. A window refused while extra usage is allowed refused nothing: the request
/// goes on extra usage.
fn claude_limit(info: &serde_json::Value) -> Option<protocol::event::LimitKind> {
    use protocol::event::LimitKind;
    if info["status"] != "rejected"
        || matches!(
            info["overageStatus"].as_str(),
            Some("allowed" | "allowed_warning")
        )
    {
        return None;
    }
    if info["errorCode"] == "credits_required" {
        return Some(LimitKind::Credits);
    }
    Some(match info["rateLimitType"].as_str() {
        Some("five_hour") => LimitKind::FiveHour,
        Some("seven_day" | "seven_day_overage_included") => LimitKind::Weekly,
        Some("seven_day_opus") => LimitKind::WeeklyOpus,
        Some("seven_day_sonnet") => LimitKind::WeeklySonnet,
        Some("overage") => LimitKind::ExtraUsage,
        _ => LimitKind::Unknown,
    })
}

/// The run `uid` stopped at the usage limit `which`, now ([`protocol::event::SessionSummary::limit`]).
pub(crate) async fn set_limit(
    daemon: &Arc<Daemon>,
    uid: &str,
    which: protocol::event::LimitKind,
    reset: Option<i64>,
) {
    let current = daemon.store.run_account_id(uid);
    let limit = protocol::event::RunLimit {
        next_account: None,
        which,
        at: protocol::time::now_rfc3339(),
    };
    if let Err(err) = daemon
        .db
        .set_run_limit(uid.to_string(), Some(limit.clone()))
        .await
    {
        crate::log_error!("{uid}: could not keep its usage limit: {err:#}");
    } else {
        let daemon = Arc::clone(daemon);
        let uid = uid.to_owned();
        tokio::spawn(async move {
            if let Ok(current) = current {
                let _ = crate::accounts::spread::limit(&daemon, &uid, &limit, reset, current).await;
            }
        });
    }
}

/// The run `uid`'s turn started, so it is at no usage limit now.
pub(crate) async fn clear_limit(daemon: &Daemon, uid: &str) {
    if let Err(err) = daemon.db.set_run_limit(uid.to_string(), None).await {
        crate::log_error!("{uid}: could not clear its usage limit: {err:#}");
    }
}

/// Map one SDK message of a live run and file it with its cursor, then acknowledge it.
/// `turns.init` is the uuid of the run's latest `system/init`: an init sets it before it is
/// mapped, so the init's own events carry their turn. The run's turns are marked for the
/// mail wake rule: a start at the main thread's
/// init, an end at its `result`, which is also the end the rule hears of
/// ([`crate::mail::turn_ended`]); ccd's clock, each mark after the last. A turn the person
/// stopped (its `result` aborted) is not ended for the rule: it stays open until their next
/// turn ends, so its mail waits for that prompt. Until the
/// host's replay ends the marks are set but nothing is decided: the replay's `state`
/// decides, once the run's replayed turns are all marked. A turn's init is the run moving
/// again ([`Daemon::note_turn_running`]), and a turn's end read after the replay is an
/// occasion to ring the phone about the decisions still open, or in a sandbox that the turn
/// is done ([`Daemon::push_turn_complete`]), as a Codex turn's is; a stopped turn's is not.
async fn apply_sdk(
    daemon: &Arc<Daemon>,
    uid: &str,
    host: ProcessIdentity,
    seq: u64,
    message: &serde_json::Value,
    turns: &mut Turns,
    write: &mut OwnedWriteHalf,
) -> Result<(), String> {
    let text = |key: &str| message.get(key).and_then(serde_json::Value::as_str);
    // claude says its plan's limits changed (306 Slice F), on every turn: the accounts are refreshed, so the run's
    // account's are read again, through the host, once what is held is old (at most once a FACTS_FRESH per account,
    // however many runs and turns), and pushed. The event's own figures are not read: their units are not part of
    // the SDK's word.
    if let Some(words) = crate::sandbox_signin::claude_refused(message) {
        crate::sandbox_signin::refused(daemon, AgentKind::Claude, words).await;
    }
    if text("type") == Some("rate_limit_event") {
        if let Some(which) = claude_limit(&message["rate_limit_info"]) {
            set_limit(
                daemon,
                uid,
                which,
                message["rate_limit_info"]["resetsAt"].as_i64(),
            )
            .await;
        }
        let daemon = Arc::clone(daemon);
        tokio::spawn(async move { crate::start_session::refresh_facts(&daemon).await });
    }
    // Why a session starts, where ccd knows it, on the init's `session_start` as Claude
    // Code's own SessionStart hook names it: the launch's first init starts the session, or resumes
    // it after a relaunch, and the first after a `/clear` begins the cleared conversation. A
    // turn's later init starts none.
    let mut source = None;
    if text("type") == Some("system") && text("subtype") == Some("init") {
        source = if turns.cleared {
            Some("clear")
        } else if turns.init.is_none() {
            turns.launched
        } else {
            None
        };
        turns.cleared = false;
        if let Some(uuid) = text("uuid") {
            turns.init = Some(uuid.to_string());
        }
    }
    if text("type") == Some("conversation_reset") && text("trigger") == Some("clear") {
        turns.cleared = true;
    }
    // A top-level call's context (a subagent's, under a `parent_tool_use_id`, and a command's output aside).
    if text("type") == Some("assistant")
        && message["parent_tool_use_id"].is_null()
        && text("local_command_source").is_none()
    {
        let inner = &message["message"];
        if let (Some(model), Some(usage)) = (inner["model"].as_str(), inner["usage"].as_object()) {
            let tokens = [
                "input_tokens",
                "cache_creation_input_tokens",
                "cache_read_input_tokens",
                "output_tokens",
            ]
            .iter()
            .filter_map(|key| usage.get(*key).and_then(serde_json::Value::as_u64))
            .sum();
            turns.context = Some((tokens, model.to_string()));
        }
    }
    let mut mapped =
        protocol::sdk_map::map(&SessionKey::new(uid, uid), turns.init.as_deref(), message);
    // A result's usage names the context the turn ended with, by the keys a Codex turn's has (minor 49).
    if text("type") == Some("result") {
        if let Some((tokens, model)) = turns.context.take() {
            let window = message["modelUsage"][model.as_str()]["contextWindow"].as_u64();
            if let (Some(window), Some(usage)) = (
                window,
                mapped
                    .events
                    .iter_mut()
                    .find(|event| event.kind == EventKind::Usage),
            ) {
                usage.payload["last"] = serde_json::json!({ "totalTokens": tokens });
                usage.payload["modelContextWindow"] = window.into();
            }
        }
    }
    if let Some(source) = source {
        for event in &mut mapped.events {
            if event.kind == EventKind::SessionStart {
                event.payload["source"] = source.into();
            }
        }
    }
    // The effort the start gave claude is noted once the session it started has begun.
    if mapped
        .events
        .iter()
        .any(|event| event.kind == EventKind::SessionStart)
    {
        mapped.events.extend(turns.start_effort.take());
    }
    let mut notes = RunNotes::default();
    for signal in mapped.signals {
        match signal {
            Signal::SessionId { id } => notes.session_id = Some(id),
            Signal::Cwd { path } => notes.cwd = Some(path),
            Signal::ScreenOnly { names } => notes.screen_only = Some(names),
            Signal::Commands { commands } => notes.commands = Some(commands),
            // A send is settled by its host's outcome ([`apply_send_outcome`]), not by
            // claude's deliveries or command lifecycles; a `/clear`'s reset is read above, and
            // its new session id is the one the next init names. Each delivered user message's
            // uuid is kept so a rewind can locate its exact JSONL transcript entry.
            Signal::Delivered { uuid } => notes.delivered_uuids.push(uuid),
            Signal::Lifecycle { .. } | Signal::Reset { .. } => {}
        }
    }
    let filed = |kind: EventKind| mapped.events.iter().any(|event| event.kind == kind);
    let stopped = text("terminal_reason").is_some_and(|reason| reason.starts_with("aborted"));
    let (started, ended, turned) = (
        filed(EventKind::SessionStart),
        filed(EventKind::TurnComplete) && !stopped,
        filed(EventKind::TurnComplete),
    );
    // A turn that failed says so on its end ([`protocol::sdk_map`]'s `failed`), or ends in an error with no reason.
    let mapped_failed = mapped.events.iter().any(|event| {
        event.kind == EventKind::TurnComplete
            && (!event.payload["failed"].is_null() || event.payload["is_error"] == true)
    });
    let events = match daemon
        .ingest_host_message(uid, host, seq, mapped.events, notes)
        .await
    {
        Ok(Some(events)) => events,
        Ok(None) => {
            return Err(format!(
                "message {seq} is not past the session's cursor for this host"
            ))
        }
        Err(err) => return Err(format!("{err:#}")),
    };
    mark_turn(daemon, uid, turns, &events, started, ended).await;
    // An open sessions_start ask closes with the turn that asked, stopped or not.
    if turned {
        crate::starts::close(daemon, uid, crate::starts::TURN_ENDED).await;
        let failed = mapped_failed;
        let ending = if stopped {
            crate::starts::Ending::Stopped
        } else if failed {
            crate::starts::Ending::Failed
        } else {
            crate::starts::Ending::Finished
        };
        if let Some(end) = events
            .iter()
            .find(|event| event.kind == EventKind::TurnComplete)
        {
            crate::starts::report_later(daemon, uid, ending, end.seq);
        }
    }
    send(write, &ToHost::Ack { seq }).await
}

/// A turn of the run started, ended, or both, its events `events` filed: the run moving
/// again ([`Daemon::note_turn_running`]); an end read after the replay rings the phone about
/// the decisions still open ([`Daemon::push_turn_complete`]); and both are marked for the
/// mail wake rule on ccd's clock, each mark after the last, an end read after the replay
/// being the end the rule hears of ([`crate::mail::turn_ended`]).
async fn mark_turn(
    daemon: &Arc<Daemon>,
    uid: &str,
    turns: &mut Turns,
    events: &[Event],
    started: bool,
    ended: bool,
) {
    if started {
        daemon.note_turn_running(uid);
        clear_limit(daemon, uid).await;
    }
    if ended && turns.replayed {
        if let Some(end) = events
            .iter()
            .find(|event| event.kind == EventKind::TurnComplete)
        {
            daemon
                .push_turn_complete(&SessionKey::new(uid, uid), end)
                .await;
        }
    }
    if started || ended {
        let now = next_mark(turns.marked, protocol::time::now_unix_ms());
        turns.marked = now;
        if let Err(err) = daemon
            .db
            .mail_turn_marks(
                uid.to_string(),
                started.then_some(now),
                ended.then_some(now),
            )
            .await
        {
            crate::log_error!("mail for {uid}: could not mark its turn: {err:#}");
        }
        if ended && turns.replayed {
            crate::mail::turn_ended(daemon, uid);
        }
    }
}

/// What a link knows of its run when it begins: from the start that spawned the host, or,
/// after a restart, from the store.
struct Linked {
    /// The uuid of the run's `start`, whose outcome makes the run `live` or `failed`.
    start_uuid: String,
    /// The start's prompt, the person's first words, filed when the run goes live.
    start_prompt: String,
    lifecycle: Lifecycle,
    /// An ACP run's context not yet filed: none for a new host, the store's after a restart.
    acp_usage: AcpUsage,
    /// The uuid of the run's last SDK init, which its turn's later events carry.
    turn: Option<String>,
    /// Sent at the link's first `state`: the run's `start` if no outcome has come by then,
    /// or `stop` for a run stopping.
    resend: Option<ToHost>,
    /// Whether the host has replayed what it kept: a new host keeps nothing, and its state
    /// is read before the link begins; a re-attached host's replay ends at the link's first
    /// `state`.
    replayed: bool,
    /// Whether the run's start resumes claude's session: a relaunch's.
    resumed: bool,
    /// The effort the start gives claude (a relaunch's), filed as the run's once claude has taken the start.
    effort: Option<String>,
    /// The account recorded for this host launch, applied to the run once its
    /// start goes live, whenever that is; `None` for a host attached again, whose account is recorded already.
    account: Option<Option<String>>,
    /// The run's folder and its `host.log`'s length when this ccd launched the host, so a refused start reads only
    /// what this launch wrote; `None` for a host attached again.
    launch_log: Option<(PathBuf, u64)>,
}

/// The effort `start` gives claude, if it names one.
fn start_effort(start: Option<&ToHost>) -> Option<String> {
    match start {
        Some(ToHost::Start { options, .. }) => options.effort.clone(),
        _ => None,
    }
}

/// Whether `start` resumes claude's session, as a relaunch's does.
fn resumes(start: Option<&ToHost>) -> bool {
    matches!(start, Some(ToHost::Start { options, .. }) if options.resume.is_some())
}

/// The person's message whose relaunch the run's start `start_uuid` is: the run's claimed send
/// whose uuid it is ([`send_uuid`]). A first start's uuid names no send.
async fn relaunched_send(
    daemon: &Daemon,
    uid: &str,
    start_uuid: &str,
) -> Result<Option<String>, String> {
    let sends = daemon
        .db
        .host_sends(uid.to_string())
        .await
        .map_err(|err| format!("{err:#}"))?;
    Ok(sends
        .into_iter()
        .map(|(request_id, _)| request_id)
        .find(|request_id| send_uuid(uid, request_id) == start_uuid))
}

/// The run's connection to its host: each message committed, then acknowledged, in
/// order. It applies the run's `state` and the outcome of the run's start, which makes
/// the run `live` or `failed` and is told to `begun` once committed; `begun` hears instead
/// why the link ended if it ends first. A `live` run's SDK messages are its events
/// ([`apply_sdk`]), and an ACP run's `acp` lines are ([`protocol::acp::map`]), a run of
/// its chunks joined and acknowledged at the next other line ([`file_joined`]); the host sends
/// none before the outcome. A `live` run's `exited` ends the
/// run (H6, `Daemon::end_hosted_run`). After a refusal claude's `exited` changes nothing
/// in the `failed` run and is applied so its host can end. After a re-attach, the host
/// replays what it kept and then sends its `state`, so the first `state` ends the replay
/// (decision 1): a run still starting then gets its start again, which a host that
/// already has one ignores (decision 2), and a run stopping gets `stop` again (H8).
///
/// While it runs, the daemon sends the host commands through it
/// ([`Daemon::send_to_host`]). A `stopping` run is still going, so its messages are
/// filed as a live run's, and its `exited` ends it "Stopped" ([`stopped_end`]). It ends at
/// the first message this daemon does not apply, which stays in the host with everything
/// after it, or when the connection or a commit fails, and then checks the run's host
/// ([`end_if_host_gone`]).
async fn link(
    daemon: Arc<Daemon>,
    uid: String,
    host: ProcessIdentity,
    linked: Linked,
    mut begun: Option<oneshot::Sender<Begun>>,
    mut lines: Lines<BufReader<OwnedReadHalf>>,
    mut write: OwnedWriteHalf,
) {
    let (to_link, mut commands) = tokio::sync::mpsc::unbounded_channel();
    if !linked.replayed {
        daemon.set_replaying(&uid, true).await;
    }
    daemon
        .host_link_attached(&uid, crate::state::HostLink::Claude(to_link))
        .await;
    let Linked {
        start_uuid,
        start_prompt,
        lifecycle,
        acp_usage,
        turn,
        mut resend,
        replayed,
        resumed,
        effort: start_effort_named,
        account: mut launched_on,
        launch_log,
    } = linked;
    let mut turns = Turns {
        init: turn,
        cleared: false,
        marked: 0,
        replayed,
        launched: Some(if resumed { "resume" } else { "startup" }),
        context: None,
        acp: None,
        acp_usage,
        start_effort: None,
    };
    let (mut live, mut refused) = (
        matches!(lifecycle, Lifecycle::Live | Lifecycle::Stopping),
        lifecycle == Lifecycle::Failed,
    );
    let mut stopping = lifecycle == Lifecycle::Stopping;
    // An ACP run's words or thoughts so far: its chunk lines, unacknowledged, so
    // the host keeps them until the joined text is committed.
    let mut joining: Option<Joining> = None;
    let mut acp_provider = match daemon.db.get_session(uid.clone()).await {
        Ok(Some(row)) => row.agent.as_acp(),
        _ => None,
    };
    let key = SessionKey::new(&uid, &uid);
    let ended = loop {
        let line = tokio::select! {
            line = lines.next_line() => match line {
                Ok(Some(line)) => line,
                Ok(None) => break "the agent host closed the connection".to_string(),
                Err(err) => break format!("could not read the agent host: {err}"),
            },
            Some(command) = commands.recv() => {
                stopping |= matches!(command, ToHost::Stop { .. });
                if let Err(why) = send(&mut write, &command).await {
                    break why;
                }
                continue;
            }
        };
        let mut read = serde_json::from_str::<FromHost>(&line);
        let acp_events = match &mut read {
            Ok(FromHost::Acp { seq, turn, message }) if live => {
                if acp_provider.is_none() {
                    acp_provider = match daemon.db.get_session(uid.clone()).await {
                        Ok(Some(row)) => row.agent.as_acp(),
                        _ => None,
                    };
                }
                let Some(provider) = acp_provider else {
                    break "received an ACP message for a non-ACP session".to_string();
                };
                let will_open_join = match (
                    &joining,
                    message
                        .get("params")
                        .and_then(|p| p.get("update"))
                        .and_then(|u| u.get("sessionUpdate"))
                        .and_then(serde_json::Value::as_str),
                ) {
                    (None, Some("agent_message_chunk" | "agent_thought_chunk")) => true,
                    (Some(open), Some("agent_message_chunk")) => open.thought,
                    (Some(open), Some("agent_thought_chunk")) => !open.thought,
                    _ => false,
                };
                let pending_session = will_open_join.then(|| acp_session(message)).flatten();
                match protocol::acp::map::read(
                    provider,
                    &key,
                    &start_uuid,
                    *seq,
                    turn.as_deref(),
                    message,
                ) {
                    protocol::acp::map::Read::Chunk { thought, text } => {
                        if let Some(open) = joining.take_if(|open| open.thought != thought) {
                            if let Err(why) =
                                file_joined(&daemon, &uid, &key, host, open, &mut turns, &mut write)
                                    .await
                            {
                                break why;
                            }
                        }
                        let open = joining.get_or_insert_with(|| Joining {
                            thought,
                            text: String::new(),
                            first: *seq,
                            last: *seq,
                            turn: turn.clone(),
                            session: pending_session,
                            run: start_uuid.clone(),
                        });
                        open.text.push_str(text);
                        open.last = *seq;
                        continue;
                    }
                    protocol::acp::map::Read::Events(events) => Some((provider, events)),
                }
            }
            _ => None,
        };
        if let Some(open) = joining.take() {
            if let Err(why) =
                file_joined(&daemon, &uid, &key, host, open, &mut turns, &mut write).await
            {
                break why;
            }
        }
        match read {
            Ok(FromHost::FileCheckpoint { seq, uuid, result }) if live => {
                if let Err(why) = commit_and_ack(&daemon, &uid, host, seq, &mut write).await {
                    break why;
                }
                daemon.checkpoint_answer(&uid, uuid, result).await;
            }
            Ok(FromHost::State { seq, pending, .. }) => {
                match daemon.db.commit_cursor(uid.clone(), host, seq).await {
                    Ok(true) => {}
                    Ok(false) => {
                        break format!(
                            "message {seq} is not past the session's cursor for this host"
                        )
                    }
                    Err(err) => break format!("{err:#}"),
                }
                // The end of a replay: the run's cards are put right against the
                // requests the host still holds before the state is acknowledged, so an
                // answer that follows the ack finds its card answerable; a live run can
                // be woken for its mail again, its replayed turns marked.
                daemon.host_cards_reconcile(&uid, &pending).await;
                // Attached again to a live run: a message an earlier ccd claimed that the replay settled nothing of
                // never reached the host, so it holds no move back, and its retry is sent afresh.
                if !turns.replayed && live {
                    if let Err(err) = daemon
                        .db
                        .release_unsent(uid.clone(), daemon.started_at.clone())
                        .await
                    {
                        crate::log_error!("{uid}: could not release its unsent messages: {err:#}");
                    }
                }
                if let Err(why) = send(&mut write, &ToHost::Ack { seq }).await {
                    break why;
                }
                turns.replayed = true;
                daemon.set_replaying(&uid, false).await;
                if live {
                    crate::mail::waiter_registered(&daemon, &uid);
                }
                if let Some(command) = resend.take() {
                    // A start goes again only while no outcome has come.
                    let due = !matches!(command, ToHost::Start { .. }) || (!live && !refused);
                    if due {
                        if let Err(why) = send(&mut write, &command).await {
                            break why;
                        }
                    }
                }
            }
            Ok(FromHost::Outcome {
                seq,
                uuid,
                status,
                detail,
                initialize,
                ..
            }) if uuid == start_uuid => {
                // A relaunch's start is the person's message, which its claim names; a rewind
                // relaunch carries a `rewind:<op_id>` start uuid.
                let relaunched = match relaunched_send(&daemon, &uid, &start_uuid).await {
                    Ok(relaunched) => relaunched,
                    Err(why) => break why,
                };
                let rewind_relaunch = start_uuid.starts_with("rewind:");
                let switching = crate::switch::switched(&daemon, &uid).await;
                if switching || rewind_relaunch {
                    turns.launched = None;
                }
                let (lifecycle, said) = match status {
                    OutcomeStatus::Done => (Lifecycle::Live, Ok(())),
                    // claude never took a refused relaunch's message, so the run stays
                    // relaunchable rather than failing.
                    OutcomeStatus::Refused => (
                        if relaunched.is_some() || rewind_relaunch {
                            Lifecycle::Exited
                        } else {
                            Lifecycle::Failed
                        },
                        Err(detail.unwrap_or_else(|| "the agent host refused the start".into())),
                    ),
                };
                // A Claude start refused because claude exited before its initialize says what claude itself last
                // wrote, after the host's words (a conversation it could not find, a flag it refused): its output goes
                // to this launch's `host.log`, as Codex's does. Any other refusal (a stop, a spawn that failed) is the
                // host's words alone, as the log's last line is then the login shell's.
                let said = match (said, &launch_log) {
                    (Err(why), Some((dir, since)))
                        if why.starts_with(CLAUDE_EXITED)
                            && agent_named(&daemon, &uid).await == "Claude" =>
                    {
                        Err(match crate::start_session::launch_last_line(dir, *since) {
                            Some(line) => format!("{why}: {line}"),
                            None => why,
                        })
                    }
                    (said, _) => said,
                };
                // A relaunch's message names the command it is to claude, as any message does.
                let command = relaunched.as_ref().and_then(|_| {
                    let answer = initialize.as_ref()?;
                    sent_command(&start_prompt, &answer.commands).map(str::to_string)
                });
                // agy refusing a start as signed out (signed out outside CodeConnect, or Google ended it): what is kept
                // of the sign-in it was launched on is old, and is read again, the
                // accounts listing then pushed.
                if said
                    .as_ref()
                    .is_err_and(|why| why == "Authentication required")
                {
                    if let Some(provider) =
                        acp_provider.filter(|p| p.spec().capabilities.has_account_facts)
                    {
                        let agent_kind = AgentKind::Acp(provider);
                        let account = launched_on.clone().flatten();
                        daemon.agents.forget(&agent_kind, account.as_deref());
                        if let Some(id) = account {
                            daemon.account_facts.forget(&id);
                        }
                        let daemon = Arc::clone(&daemon);
                        tokio::spawn(
                            async move { crate::start_session::refresh_facts(&daemon).await },
                        );
                    }
                }
                let has_email = acp_provider == Some(protocol::acp::AcpProvider::Grok)
                    && initialize
                        .as_ref()
                        .is_some_and(|init| init.account.authenticated_email.is_some());
                let initialize = match initialize.as_ref().map(serde_json::to_string).transpose() {
                    Ok(initialize) => initialize,
                    Err(err) => {
                        break format!("could not keep the start's initialize answer: {err}")
                    }
                };
                // The person's first words, filed as the run goes live: none for a run
                // that starts waiting for them.
                let mut words = Vec::new();
                // The effort the start gave claude is the run's once claude has taken the start, as an app's is.
                // The relaunch after a switch or rewind keeps the effort it had, with no notice of it (306 S8).
                // Claude Code's init follows the first words, and its "Session started" the notice, so a first start
                // with words holds the notice for it; a relaunch, which keeps the run's effort at once, one without
                // words, or an ACP run, which has no such init, files it now.
                let mut held = None;
                if let Some(effort) = start_effort_named
                    .as_deref()
                    .filter(|_| status == OutcomeStatus::Done && !switching && !rewind_relaunch)
                {
                    let notice = effort_notice(&uid, effort, &format!("start:{start_uuid}"));
                    if start_prompt.is_empty() || acp_provider.is_some() || relaunched.is_some() {
                        words.push(notice);
                    } else {
                        held = Some(notice);
                    }
                }
                if !start_prompt.is_empty() {
                    let row = person_row(
                        &uid,
                        &start_uuid,
                        &crate::moves::persons_words(&daemon, &start_prompt),
                        relaunched.as_deref(),
                        command.as_deref(),
                    );
                    // An ACP run's first turn is the start's own (`start_uuid`), as a later message's is its own.
                    words.push(match acp_provider {
                        Some(_) => row.with_turn_id(Some(start_uuid.clone())),
                        None => row,
                    });
                }
                match daemon
                    .commit_start_outcome(&uid, host, seq, lifecycle, initialize, words, relaunched)
                    .await
                {
                    Ok(true) => {
                        turns.start_effort = held;
                        live = lifecycle == Lifecycle::Live;
                        // Live on the account it was launched on, whether or not anyone still waits for the answer;
                        // then due to move when a choice named another for it ([`crate::switch::settle`]). One whose
                        // launch account is not known (attached again after a restart) is due when it was moving.
                        if live {
                            if has_email {
                                crate::start_session::push_accounts(&daemon).await;
                            }
                            let known = launched_on.take();
                            if let Some(account) = &known {
                                if let Err(err) = daemon
                                    .db
                                    .set_run_account(uid.clone(), account.clone())
                                    .await
                                {
                                    crate::log_error!(
                                        "{uid}: could not record its account: {err:#}"
                                    );
                                }
                            }
                            crate::switch::settle(&daemon, &uid, known.is_none() && switching)
                                .await;
                        }
                        if let (true, Err(why)) = (switching, &said) {
                            crate::switch::relaunch_failed(&daemon, &uid, why.clone()).await;
                        }
                        // From the outcome, not the lifecycle committed: a refused relaunch is
                        // `exited`, and its host's `exited` is still acknowledged so it ends.
                        refused = status == OutcomeStatus::Refused;
                        if live {
                            daemon.mail_run_live(&uid).await;
                        }
                    }
                    Ok(false) => {
                        break format!(
                            "message {seq} is not past the session's cursor for this host"
                        )
                    }
                    Err(err) => break format!("{err:#}"),
                }
                if let Err(detail) = &said {
                    crate::log_info!("{uid}: the agent host refused the start: {detail}");
                }
                // Told once committed, before the ack: a failed ack keeps what is stored.
                if let Some(begun) = begun.take() {
                    let _ = begun.send(said.map_err(NotBegun::Refused));
                }
                if let Err(why) = send(&mut write, &ToHost::Ack { seq }).await {
                    break why;
                }
            }
            Ok(FromHost::Outcome {
                seq,
                uuid,
                status,
                detail,
                cancelled,
                terminal_reason,
                ..
            }) if live => {
                let told = StopOutcome {
                    seq,
                    uuid: &uuid,
                    status,
                    cancelled: cancelled.as_deref(),
                    terminal_reason: terminal_reason.as_deref(),
                };
                let applied = match apply_interrupt_outcome(&daemon, &uid, host, &told, &mut write)
                    .await
                {
                    Ok(true) => Ok(()),
                    Ok(false) => match apply_setting_outcome(
                        &daemon, &uid, host, seq, &uuid, status, detail, &mut write,
                    )
                    .await
                    {
                        Ok(true) => Ok(()),
                        Ok(false) => {
                            apply_send_outcome(&daemon, &uid, host, seq, &uuid, status, &mut write)
                                .await
                        }
                        Err(why) => Err(why),
                    },
                    Err(why) => Err(why),
                };
                if let Err(why) = applied {
                    break why;
                }
            }
            Ok(FromHost::Sdk { seq, message }) if live => {
                if let Err(why) =
                    apply_sdk(&daemon, &uid, host, seq, &message, &mut turns, &mut write).await
                {
                    break why;
                }
            }
            Ok(FromHost::Acp { seq, turn, message }) if live => {
                let Some((provider, mut events)) = acp_events else {
                    unreachable!("a live run's acp line is read above")
                };
                if provider == protocol::acp::AcpProvider::Antigravity {
                    if let Some(reset) =
                        crate::accounts::spread::gemini_reset(&daemon, &uid, &message).await
                    {
                        set_limit(
                            &daemon,
                            &uid,
                            protocol::event::LimitKind::Weekly,
                            Some(reset),
                        )
                        .await;
                    }
                }
                // Context usage, several times a turn: the newest is filed once, as the turn ends.
                let before = turns.acp_usage;
                if let Some(sample) = protocol::acp::map::usage_of(provider, &message) {
                    if let Some(size) = sample.size.filter(|&s| s > 0) {
                        turns.acp_usage.window = Some(size);
                        if let Some((prev_used, _)) = turns.acp_usage.pending {
                            turns.acp_usage.pending = Some((prev_used, size));
                        }
                    }
                    if let Some(used) = sample.used {
                        let size = sample
                            .size
                            .filter(|&s| s > 0)
                            .or(turns.acp_usage.window)
                            .unwrap_or(0);
                        turns.acp_usage.pending = Some((used, size));
                    }
                }
                if let Some(end) = events
                    .iter()
                    .position(|event| event.kind == EventKind::TurnComplete)
                {
                    if let Some((used, size)) = turns.acp_usage.pending.take() {
                        let usage = protocol::acp::map::usage(
                            &key,
                            &start_uuid,
                            seq,
                            turn.as_deref(),
                            used,
                            size,
                        );
                        events.insert(end, usage);
                    }
                    // A turn spends from the plan's limits, as claude's rate_limit_event says of Claude's:
                    // only providers with account/usage polling (Antigravity) trigger refresh_facts.
                    if provider.spec().capabilities.has_account_facts {
                        let daemon = Arc::clone(&daemon);
                        tokio::spawn(
                            async move { crate::start_session::refresh_facts(&daemon).await },
                        );
                    }
                }
                let notes = RunNotes {
                    session_id: acp_session(&message),
                    acp_usage: (turns.acp_usage != before).then_some(turns.acp_usage),
                    ..RunNotes::default()
                };
                if let Err(why) = apply_acp(
                    &daemon, &uid, host, seq, turn, notes, events, &mut turns, &mut write,
                )
                .await
                {
                    break why;
                }
            }
            Ok(FromHost::Exited { seq, code, signal }) if live => {
                // Ended by its switch: the end names the account it goes on; its next message starts it there. Any
                // other end of a run waiting to move is what it is, and the move is off.
                let state = daemon.db.switch_state(uid.clone()).await.ok().flatten();
                let switched = state == Some(crate::store::Store::SWITCH_MOVED);
                if state == Some(crate::store::Store::SWITCH_WAITING) {
                    crate::switch::set(&daemon, &uid, None).await;
                }
                // Claude ended without ccd stopping it, so the person's next message
                // relaunches it, as when the watch finds its host gone.
                let (from, payload) = if switched {
                    let agent = match daemon.db.get_session(uid.clone()).await {
                        Ok(Some(row)) => row.agent,
                        _ => AgentKind::Claude,
                    };
                    (
                        Lifecycle::Live,
                        crate::switch::switched_end(&daemon, &agent, &uid),
                    )
                } else if stopping {
                    (Lifecycle::Stopping, stopped_end())
                } else {
                    let mut payload =
                        serde_json::json!({ "exit_code": code, "reason": PROCESS_ENDED });
                    if let Some(signal) = signal {
                        payload["signal"] = signal.into();
                    }
                    (Lifecycle::Live, payload)
                };
                match daemon
                    .end_hosted_run(&uid, host, Some(seq), from, Lifecycle::Exited, payload)
                    .await
                {
                    Ok(true) => {
                        if let Err(why) = send(&mut write, &ToHost::Ack { seq }).await {
                            break why;
                        }
                    }
                    Ok(false) => {
                        break format!(
                            "message {seq} is not past the session's cursor for this host"
                        )
                    }
                    Err(err) => break format!("{err:#}"),
                }
            }
            Ok(FromHost::Exited { seq, .. }) if refused => {
                if let Err(why) = commit_and_ack(&daemon, &uid, host, seq, &mut write).await {
                    break why;
                }
            }
            Ok(FromHost::Permission { seq, request }) if live => {
                match daemon.host_card_asked(&uid, host, seq, request).await {
                    Ok(true) => {
                        if let Err(why) = send(&mut write, &ToHost::Ack { seq }).await {
                            break why;
                        }
                    }
                    Ok(false) => {
                        break format!(
                            "message {seq} is not past the session's cursor for this host"
                        )
                    }
                    Err(err) => break format!("{err:#}"),
                }
            }
            Ok(FromHost::Withdrawn { seq, tool_use_id }) if live => {
                match daemon
                    .host_card_withdrawn(&uid, host, seq, &tool_use_id)
                    .await
                {
                    Ok(true) => {
                        if let Err(why) = send(&mut write, &ToHost::Ack { seq }).await {
                            break why;
                        }
                    }
                    Ok(false) => {
                        break format!(
                            "message {seq} is not past the session's cursor for this host"
                        )
                    }
                    Err(err) => break format!("{err:#}"),
                }
            }
            Ok(_) => break "a message this daemon does not apply yet; the host keeps it".into(),
            Err(err) => break format!("a line that is not a host message: {err}"),
        }
    };
    crate::log_info!("{uid}: the agent host link ended: {ended}");
    if let Some(begun) = begun.take() {
        let _ = begun.send(Err(NotBegun::Ended(ended)));
    }
    daemon.host_link_detached(&uid).await;
    end_if_host_gone(&daemon, &uid).await;
}

/// A run of an Antigravity run's chunks: its words, or its thoughts, from the host's line
/// `first` to `last`.
struct Joining {
    thought: bool,
    text: String,
    first: u64,
    last: u64,
    /// The turn of its first chunk.
    turn: Option<String>,
    /// The ACP session its first chunk names.
    session: Option<String>,
    /// The uuid of the start its host was started with, which its event's id begins with.
    run: String,
}

/// The ACP session an `acp` line names: `params.sessionId` on updates, or `result.sessionId`
/// on the opening `session/new` / `session/resume` / `session/load` reply.
fn acp_session(message: &serde_json::Value) -> Option<String> {
    message["params"]["sessionId"]
        .as_str()
        .or_else(|| message["result"]["sessionId"].as_str())
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

/// The joined chunks as one event, committed with the cursor at their last line, then
/// acknowledged: the host drops them only then.
async fn file_joined(
    daemon: &Arc<Daemon>,
    uid: &str,
    key: &SessionKey,
    host: ProcessIdentity,
    open: Joining,
    turns: &mut Turns,
    write: &mut OwnedWriteHalf,
) -> Result<(), String> {
    let event = protocol::acp::map::joined(
        key,
        &open.run,
        open.thought,
        &open.text,
        open.first,
        open.turn.as_deref(),
    );
    apply_acp(
        daemon,
        uid,
        host,
        open.last,
        open.turn,
        RunNotes {
            session_id: open.session,
            ..RunNotes::default()
        },
        vec![event],
        turns,
        write,
    )
    .await
}

/// An Antigravity run's events from its line `seq` of the turn `turn`, committed with the
/// cursor and what the line tells the run (`notes`): the ACP session it names, which a
/// relaunch resumes, and the run's context when the line changed it; then acknowledged. Its
/// turns are marked as a Claude run's are ([`mark_turn`]): a line of a turn not seen before starts one, and the prompt's reply ends it, unless it ended
/// `cancelled`: a turn the person stopped stays open for the mail rule until their next turn
/// ends, as a Claude turn whose `result` is aborted does.
#[allow(clippy::too_many_arguments)]
async fn apply_acp(
    daemon: &Arc<Daemon>,
    uid: &str,
    host: ProcessIdentity,
    seq: u64,
    turn: Option<String>,
    notes: RunNotes,
    events: Vec<PendingEvent>,
    turns: &mut Turns,
    write: &mut OwnedWriteHalf,
) -> Result<(), String> {
    let ended = events.iter().any(|event| {
        event.kind == EventKind::TurnComplete && event.payload["stop_reason"] != "cancelled"
    });
    let filed = match daemon
        .ingest_host_message(uid, host, seq, events, notes)
        .await
    {
        Ok(Some(filed)) => filed,
        Ok(None) => {
            return Err(format!(
                "message {seq} is not past the session's cursor for this host"
            ))
        }
        Err(err) => return Err(format!("{err:#}")),
    };
    let started = turn.is_some() && turn != turns.acp;
    if started {
        turns.acp = turn;
    }
    mark_turn(daemon, uid, turns, &filed, started, ended).await;
    // An Antigravity run another session started reports its turn as any started run does.
    if let Some(end) = filed
        .iter()
        .find(|event| event.kind == EventKind::TurnComplete)
    {
        let ending = if end.payload["stop_reason"] == "cancelled" {
            crate::starts::Ending::Stopped
        } else if !end.payload["failed"].is_null() {
            crate::starts::Ending::Failed
        } else {
            crate::starts::Ending::Finished
        };
        crate::starts::report_later(daemon, uid, ending, end.seq);
    }
    send(write, &ToHost::Ack { seq }).await
}

/// The name a sentence gives the hosted run `uid`'s agent.
async fn agent_named(daemon: &Daemon, uid: &str) -> &'static str {
    match daemon.db.get_session(uid.to_string()).await {
        Ok(Some(row)) => match row.agent {
            AgentKind::Acp(p) => p.spec().display_name,
            _ => "Claude",
        },
        _ => "Claude",
    }
}

/// What became of a dead host's group.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Ladder {
    /// Signalled as the ladder says, or no member was left to signal.
    Done,
    /// The warrant was refused, so nothing was signalled.
    Refused(String),
    /// The host was still an unreaped zombie after [`ZOMBIE_WAIT`]: nothing was signalled yet.
    Deferred,
}

/// The ladder (decision 179) on a dead host's process group, whose id is the host's pid,
/// under the warrant (`group_warrant`): SIGTERM, then SIGKILL after [`TERM_GRACE`] only
/// while members remain and the warrant still holds. Never SIGKILL first: claude ends its
/// Bash tool's own session on SIGTERM. A host that is a zombie whose birth cannot be read (on
/// macOS) is waited out first: its group is warranted only once it is reaped and its pid free.
/// A Codex start that fails runs it on its app-server's group, whose leader may still be alive.
pub(crate) async fn stop_group(host: ProcessIdentity, boot: BootIdentity) -> Ladder {
    let waited = Instant::now() + ZOMBIE_WAIT;
    loop {
        match group_warrant(&host, boot) {
            GroupWarrant::Warranted => break,
            GroupWarrant::Refused(_) if is_zombie(host.pid) == Some(true) => {
                if Instant::now() >= waited {
                    return Ladder::Deferred;
                }
                tokio::time::sleep(POLL).await;
            }
            GroupWarrant::Refused(why) => return Ladder::Refused(why),
        }
    }
    let group = host.pid;
    if !group_has_members(group) {
        return Ladder::Done;
    }
    // SAFETY: kill(2) of the host's process group, which the warrant ties to the host.
    unsafe { libc::kill(-group, libc::SIGTERM) };
    let grace = Instant::now() + TERM_GRACE;
    while Instant::now() < grace {
        if !group_has_members(group) {
            return Ladder::Done;
        }
        tokio::time::sleep(POLL).await;
    }
    if group_has_members(group) && group_warrant(&host, boot) == GroupWarrant::Warranted {
        // SAFETY: as above, the warrant asked again just before.
        unsafe { libc::kill(-group, libc::SIGKILL) };
    }
    Ladder::Done
}

/// One SIGTERM to the process group `host` leads, under the warrant, if it has members:
/// the graceful first step of ending a Codex run, whose app-server drains and exits.
/// Whether it was sent.
pub(crate) fn term_group(host: &ProcessIdentity, boot: BootIdentity) -> bool {
    if group_warrant(host, boot) != GroupWarrant::Warranted || !group_has_members(host.pid) {
        return false;
    }
    // SAFETY: kill(2) of the run's process group, which the warrant ties to its leader.
    unsafe { libc::kill(-host.pid, libc::SIGTERM) == 0 }
}

/// H7: when the run `uid` has not ended and its recorded host is gone, the ladder on the
/// host's group, then the run ends. `starting` → `failed`, as a refused start, with no end
/// in its timeline, which the apps would read as a session that ran and finished; `live` →
/// `exited` ("Stopped: its process ended"); `stopping` → `exited` ("Stopped"). Each write holds
/// only while the run is still in the lifecycle read and its recorded host is still the one
/// found gone, so a sweep that read the run before something else moved it (a relaunch's own
/// put-back, or its new launch) changes nothing. A host alive, or one the kernel cannot be
/// asked about, leaves the run as it is; so does one still a zombie after [`ZOMBIE_WAIT`],
/// for the next sweep.
pub(crate) async fn end_if_host_gone(daemon: &Arc<Daemon>, uid: &str) {
    let watch = match daemon.db.watched_host(uid.to_string()).await {
        Ok(Some(watch)) => watch,
        Ok(None) => return,
        Err(err) => {
            crate::log_error!("{uid}: could not read its host: {err:#}");
            return;
        }
    };
    if !matches!(
        watch.lifecycle,
        Lifecycle::Starting | Lifecycle::Live | Lifecycle::Stopping
    ) {
        return;
    }
    if liveness(&watch.host) != Liveness::Gone {
        return;
    }
    match watch.boot {
        Some(boot) => match stop_group(watch.host, boot).await {
            Ladder::Done => {}
            Ladder::Refused(why) => {
                crate::log_info!("{uid}: its host is gone; its group was not signalled: {why}")
            }
            Ladder::Deferred => {
                crate::log_info!(
                    "{uid}: its host is gone and not yet reaped; the next sweep tries again"
                );
                return;
            }
        },
        None => crate::log_info!(
            "{uid}: its host is gone; no boot was recorded with it, so its group was not signalled"
        ),
    }
    if watch.lifecycle == Lifecycle::Starting {
        match daemon
            .db
            .fail_hosted_start(uid.to_string(), watch.host)
            .await
        {
            // A start that failed ends the run; a run a switch moved kept its shell until now.
            Ok(true) => daemon
                .terminals
                .end(uid, protocol::ws::terminal_closed::RUN_ENDED),
            Ok(false) => {}
            Err(err) => crate::log_error!("{uid}: could not mark the run failed: {err:#}"),
        }
        return;
    }
    // A live run its switch ended: its end names the account. Any other end of a run waiting to move is what it is,
    // and the move is off.
    let state = daemon.db.switch_state(uid.to_string()).await.ok().flatten();
    if state == Some(crate::store::Store::SWITCH_WAITING) {
        crate::switch::set(daemon, uid, None).await;
    }
    let switched = match (watch.lifecycle == Lifecycle::Live, state) {
        (true, Some(crate::store::Store::SWITCH_MOVED)) => daemon
            .db
            .get_session(uid.to_string())
            .await
            .ok()
            .flatten()
            .map(|row| row.agent),
        _ => None,
    };
    let payload = if let Some(agent) = &switched {
        crate::switch::switched_end(daemon, agent, uid)
    } else if watch.lifecycle == Lifecycle::Stopping {
        stopped_end()
    } else {
        serde_json::json!({ "exit_code": null, "reason": PROCESS_ENDED })
    };
    match daemon
        .end_hosted_run(
            uid,
            watch.host,
            None,
            watch.lifecycle,
            Lifecycle::Exited,
            payload,
        )
        .await
    {
        Ok(_) => {}
        Err(err) => crate::log_error!("{uid}: could not end the run: {err:#}"),
    }
}

/// End the hosted run `uid` ([`protocol::ws::ClientMessage::StopRun`], H5), Claude's or
/// Codex's: a `live` run becomes `stopping`, its link takes the graceful step
/// ([`Daemon::stop_through_link`]), and [`escalate_stop`] follows. One that is stopping is
/// told so again and nothing more is sent; one that has ended is left as it is. A run still
/// starting is refused: its start's own outcome decides it. A run CodeConnect did not start
/// (no hosted row) is refused, whatever its agent.
pub(crate) async fn stop_run(daemon: &Arc<Daemon>, uid: &str) -> StopRunResult {
    let refuse = |reason: &str| StopRunResult::Refused {
        reason: reason.to_string(),
    };
    let lifecycle = match daemon.db.hosted_link(uid.to_string()).await {
        Ok(Some(linked)) => linked.lifecycle,
        Ok(None) => return refuse("CodeConnect did not start this session, so it cannot end it."),
        Err(err) => {
            crate::log_error!("{uid}: could not read its run to stop it: {err:#}");
            return refuse("This computer could not read the session.");
        }
    };
    match lifecycle {
        Lifecycle::Live => {}
        Lifecycle::Stopping => return StopRunResult::Stopping,
        // A run a switch or a move ended reads live until its next message: End run ends it as it ends any run, filed.
        Lifecycle::Exited | Lifecycle::Failed => {
            let u = uid.to_string();
            if crate::switch::switched(daemon, uid).await
                || daemon
                    .db
                    .run(move |store| store.ended_by_move(&u))
                    .await
                    .unwrap_or(false)
            {
                crate::switch::ended(daemon, uid).await;
            }
            return StopRunResult::AlreadyEnded;
        }
        Lifecycle::Starting => return refuse("It is still starting; end it once it has started."),
        Lifecycle::Unknown => return refuse("This computer does not know whether it is running."),
    }
    match daemon
        .db
        .advance_lifecycle(uid.to_string(), Lifecycle::Live, Lifecycle::Stopping)
        .await
    {
        Ok(true) => {}
        // It moved meanwhile: another stop, or its end.
        Ok(false) => return Box::pin(stop_run(daemon, uid)).await,
        Err(err) => {
            crate::log_error!("{uid}: could not mark the run stopping: {err:#}");
            return refuse("This computer could not record the stop.");
        }
    }
    // The person's stop is an end, not a switch.
    crate::switch::set(daemon, uid, None).await;
    // A run whose link is not attached is stopped by the escalation.
    daemon.stop_through_link(uid).await;
    tokio::spawn(escalate_stop(Arc::clone(daemon), uid.to_string()));
    StopRunResult::Stopping
}

/// Rewind-internal stop helper: unlike public [`stop_run`], when `allow_starting` is `true` this
/// also aborts a hung `Lifecycle::Starting` rewind host (advancing `Starting -> Stopping`, sending
/// `ToHost::Stop` if linked, and escalating `stop_group` after a short grace so SIGTERM/SIGKILL
/// completes inside `REWIND_STOP_WAIT`). Also re-spawns escalation when already `Stopping`.
pub(crate) async fn stop_run_for_rewind(
    daemon: &Arc<Daemon>,
    uid: &str,
    allow_starting: bool,
) -> StopRunResult {
    let refuse = |reason: &str| StopRunResult::Refused {
        reason: reason.to_string(),
    };
    let lifecycle = match daemon.db.hosted_link(uid.to_string()).await {
        Ok(Some(linked)) => linked.lifecycle,
        Ok(None) => return refuse("CodeConnect did not start this session, so it cannot end it."),
        Err(err) => {
            crate::log_error!("{uid}: could not read its run to stop it for rewind: {err:#}");
            return refuse("This computer could not read the session.");
        }
    };
    let (from_lifecycle, grace) = match lifecycle {
        Lifecycle::Live => (Lifecycle::Live, Duration::from_secs(3)),
        Lifecycle::Starting if allow_starting => (Lifecycle::Starting, Duration::from_millis(500)),
        Lifecycle::Starting => {
            return refuse("It is still starting; end it once it has started.");
        }
        Lifecycle::Stopping => {
            // Re-send graceful stop and ensure an escalation task runs with bounded grace (e.g.
            // after a restart or hung Starting transition).
            daemon.stop_through_link(uid).await;
            tokio::spawn(escalate_stop_after(
                Arc::clone(daemon),
                uid.to_string(),
                Duration::from_millis(500),
            ));
            return StopRunResult::Stopping;
        }
        Lifecycle::Exited | Lifecycle::Failed => {
            if crate::switch::switched(daemon, uid).await {
                crate::switch::ended(daemon, uid).await;
            }
            return StopRunResult::AlreadyEnded;
        }
        Lifecycle::Unknown => return refuse("This computer does not know whether it is running."),
    };
    match daemon
        .db
        .advance_lifecycle(uid.to_string(), from_lifecycle, Lifecycle::Stopping)
        .await
    {
        Ok(true) => {}
        Ok(false) => return Box::pin(stop_run_for_rewind(daemon, uid, allow_starting)).await,
        Err(err) => {
            crate::log_error!("{uid}: could not mark the run stopping for rewind: {err:#}");
            return refuse("This computer could not record the stop.");
        }
    }
    crate::switch::set(daemon, uid, None).await;
    daemon.stop_through_link(uid).await;
    tokio::spawn(escalate_stop_after(
        Arc::clone(daemon),
        uid.to_string(),
        grace,
    ));
    StopRunResult::Stopping
}

/// How long a send waits for the run's host to take the message into claude's input.
const SEND_WAIT: Duration = Duration::from_secs(10);

/// How long a settings change waits for claude to take each of its parts.
const SETTING_WAIT: Duration = Duration::from_secs(10);

/// Why a run other than a Claude run CodeConnect started takes no settings from an app.
pub(crate) const NOT_FROM_THE_APP: &str = "This session’s settings can’t be changed from the app.";

/// The permission modes an app may choose for such a run, with the names it shows, and
/// whether the mode asks nothing and so needs the person's confirmation in the app
/// (decisions 214 and 215): `bypassPermissions`, which every hosted claude can take, since
/// its host starts it with the SDK's guard for it set. Not claude's other modes. The mode that asks
/// nothing is named "Full Access", as it is on every agent; `bypassPermissions` is only the value claude takes.
const MODES: [(&str, &str, bool); 4] = [
    ("default", "Ask before edits", false),
    ("acceptEdits", "Accept edits", false),
    ("plan", "Plan", false),
    ("bypassPermissions", "Full Access", true),
];

/// The name an app shows for Claude's mode `mode`: its menu's label.
pub(crate) fn claude_mode_label(mode: &str) -> Option<&'static str> {
    MODES
        .iter()
        .find(|(value, _, _)| *value == mode)
        .map(|(_, label, _)| *label)
}

/// Whether the agent's mode `mode` works without asking and so needs the person's confirmation: none when the agent
/// offers no such mode. Claude's and Codex's modes are their fixed menus; an ACP agent's are its own, which a start
/// cannot list before the agent runs, so any mode is taken as offered (the host fails the start when the agent
/// refuses it) and every one outside the provider's `safe_modes` needs the confirmation.
pub(crate) fn mode_confirm(agent: &AgentKind, mode: &str) -> Option<bool> {
    match agent {
        AgentKind::Claude => MODES
            .iter()
            .find(|(offered, _, _)| *offered == mode)
            .map(|(_, _, confirm)| *confirm),
        AgentKind::Codex => crate::codex_host::mode_confirm(mode),
        AgentKind::Acp(provider) => {
            Some(mode != protocol::acp::ASK && !provider.spec().safe_modes.contains(&mode))
        }
        AgentKind::Unsupported(_) => None,
    }
}

/// The mode a relaunch names, from the mode the run was in (`kept`, its `permission_mode`
/// fact): that mode when it is one of [`MODES`], whether or not it asks nothing, since the person chose it for
/// this session and a new claude given none starts in their own `defaultMode`, which can be wider; none for a
/// mode the apps do not offer.
fn relaunch_mode(kept: Option<String>) -> Option<String> {
    kept.filter(|kept| MODES.iter().any(|(mode, _, _)| mode == kept))
}

/// Keep the current mode across a rewind, as a relaunch does.
fn rewind_mode(current: Option<String>, started: Option<String>) -> Option<String> {
    relaunch_mode(current.or(started))
}

/// An app's change of a hosted run's settings.
#[derive(Clone)]
pub(crate) enum Setting {
    /// A model, an effort, or both.
    Model {
        model: Option<String>,
        effort: Option<String>,
    },
    /// A permission mode, and whether the person confirmed it in the app.
    Mode { mode: String, confirmed: bool },
}

/// A hosted run's menus, from its start's answer `models` (each as claude gives it): each
/// model's `value`, name, description and efforts, and [`MODES`].
pub(crate) fn menus(models: &[serde_json::Value]) -> RunMenus {
    let text = |model: &serde_json::Value, key: &str| {
        model
            .get(key)
            .and_then(serde_json::Value::as_str)
            .filter(|text| !text.is_empty())
            .map(str::to_string)
    };
    RunMenus {
        models: models
            .iter()
            .filter_map(|model| {
                let value = text(model, "value")?;
                Some(MenuModel {
                    label: text(model, "displayName").unwrap_or_else(|| value.clone()),
                    detail: text(model, "description"),
                    default_effort: None,
                    resolved_model: text(model, "resolvedModel"),
                    efforts: model
                        .get("supportedEffortLevels")
                        .and_then(serde_json::Value::as_array)
                        .into_iter()
                        .flatten()
                        .filter_map(serde_json::Value::as_str)
                        .map(str::to_string)
                        .collect(),
                    value,
                })
            })
            .collect(),
        modes: MODES
            .iter()
            .map(|(value, label, confirm)| MenuMode {
                value: value.to_string(),
                label: label.to_string(),
                confirm: *confirm,
            })
            .collect(),
        selected_model: None,
    }
}

/// An ACP run's menus, from its start's outcome: its model families (`models`, in Claude's shape, read as
/// [`menus`] reads Claude's) and the provider's own `modes` (`{value, label}`), failing closed to
/// `confirm: true` (decision 214) for any mode not in `provider.spec().safe_modes`. Every ACP agent's menu ends with
/// [`protocol::acp::FULL_ACCESS`], which always needs the confirmation, and an agent that lists no mode begins with
/// [`protocol::acp::ASK`], so that a run in full access has a mode to go back to.
pub(crate) fn acp_menus(
    provider: protocol::acp::AcpProvider,
    models: &[serde_json::Value],
    modes: &[serde_json::Value],
) -> RunMenus {
    let safe_modes = provider.spec().safe_modes;
    let asking = modes.is_empty().then(|| MenuMode {
        value: protocol::acp::ASK.to_string(),
        label: protocol::acp::ASK_LABEL.to_string(),
        confirm: false,
    });
    let full_access = MenuMode {
        value: protocol::acp::FULL_ACCESS.to_string(),
        label: protocol::acp::FULL_ACCESS_LABEL.to_string(),
        confirm: true,
    };
    RunMenus {
        modes: asking
            .into_iter()
            .chain(modes.iter().filter_map(|mode| {
                let value = mode["value"].as_str()?.to_string();
                let confirm = !safe_modes.contains(&value.as_str());
                let mut label = mode["label"].as_str().unwrap_or(&value).to_string();
                if !label.is_empty() && label.bytes().all(|b| b.is_ascii_lowercase()) {
                    label[..1].make_ascii_uppercase();
                }
                Some(MenuMode {
                    label,
                    value,
                    confirm,
                })
            }))
            .chain([full_access])
            .collect(),
        ..menus(models)
    }
}

/// Whether the host alone puts a run in `mode`, telling its agent nothing: full access, and the asking mode of an agent
/// that lists no mode of its own. Such a switch takes effect at once, in a turn as between turns.
fn host_puts_in(mode: &str) -> bool {
    mode == protocol::acp::FULL_ACCESS || mode == protocol::acp::ASK
}

/// Whether a change of an ACP run to `mode` takes effect at once, in a turn as between turns, because the host alone makes
/// it: the host puts the run in `mode` ([`host_puts_in`]), or the run is in full access and the host stops answering the
/// agent's requests before the agent is told. An agent that takes a mode only between turns is the exception: its host
/// keeps answering until the turn ends, so its way out of full access is the agent's. A change from one of the agent's own
/// modes to another is the agent's to take, whenever it does.
fn host_takes_at_once(
    provider: protocol::acp::AcpProvider,
    in_full_access: bool,
    mode: &str,
) -> bool {
    host_puts_in(mode) || (in_full_access && provider.spec().hooks.is_mode_change_busy.is_none())
}

/// The model id the entry `value` of `models` (the start's answer) runs: its `resolvedModel`, or
/// the value itself when claude gives none. None when no entry has that value.
pub(crate) fn entry_model_id(models: &[serde_json::Value], value: &str) -> Option<String> {
    let entry = models.iter().find(|model| model["value"] == value)?;
    Some(
        entry["resolvedModel"]
            .as_str()
            .filter(|id| !id.is_empty())
            .unwrap_or(value)
            .to_string(),
    )
}

/// The name the apps give the model `id` on a run whose start answered `models`, by the rule
/// they name a live run's model by: the name ([`model_name`]) of the entry whose value `id` is,
/// else of the entry, the default one aside, whose `resolvedModel` it is; the default entry's
/// own is "Default", as the apps show it. None when no entry names it.
pub(crate) fn entry_label(models: &[serde_json::Value], id: &str) -> Option<String> {
    let models = menus(models).models;
    let entry = models.iter().find(|model| model.value == id).or_else(|| {
        models
            .iter()
            .find(|model| model.value != "default" && model.resolved_model.as_deref() == Some(id))
    })?;
    Some(if entry.value == "default" {
        "Default".to_string()
    } else {
        model_name(&entry.label, entry.detail.as_deref())
    })
}

/// A model's name, as the apps name it (the Kit's `RunSettings.modelName`, the same words): the part of its entry's
/// description before the first " · ", when the description has one and that part begins with the entry's label;
/// otherwise the entry's label. "Sonnet" / "Sonnet 5.5 · Efficient for routine tasks" is "Sonnet 5.5".
pub(crate) fn model_name(label: &str, description: Option<&str>) -> String {
    match description.and_then(|description| description.split_once(" · ")) {
        Some((first, _)) if first.starts_with(label) => first.to_string(),
        _ => label.to_string(),
    }
}

/// Which `value` of `models` (the start's answer, as [`menus`] reads it) claude's model fact
/// `fact` names, `receipt` being the run's newest receipt of a model change: the fact is a
/// value; else its text before " (" is one (claude's receipt, `sonnet (claude-sonnet-5-5)`); else
/// the one model whose `resolvedModel` is the fact (each init's full id). Two models resolving
/// to it (`default` and `opus` to `claude-opus-5-5`): the receipt's alias when it is one of
/// them, else `default`. None otherwise.
pub(crate) fn selected_model(
    models: &[serde_json::Value],
    fact: &str,
    receipt: Option<&str>,
) -> Option<String> {
    let entries: Vec<(&str, Option<&str>)> = models
        .iter()
        .filter_map(|model| {
            let value = model
                .get("value")?
                .as_str()
                .filter(|value| !value.is_empty())?;
            Some((
                value,
                model
                    .get("resolvedModel")
                    .and_then(serde_json::Value::as_str),
            ))
        })
        .collect();
    let is_value = |text: &str| entries.iter().any(|(value, _)| *value == text);
    let alias_of = |text: &str| text.split(" (").next().unwrap_or(text).to_string();
    if is_value(fact) {
        return Some(fact.to_string());
    }
    let receipt_alias = alias_of(fact);
    if is_value(&receipt_alias) {
        return Some(receipt_alias);
    }
    let named: Vec<&str> = entries
        .iter()
        .filter(|(_, resolved)| *resolved == Some(fact))
        .map(|(value, _)| *value)
        .collect();
    match named.as_slice() {
        [] => None,
        [one] => Some(one.to_string()),
        several => receipt
            .map(alias_of)
            .filter(|chosen| several.contains(&chosen.as_str()))
            .or_else(|| several.contains(&"default").then(|| "default".to_string())),
    }
}

/// What became of one settings line sent to the host.
enum Told {
    Done,
    Refused(String),
    /// Nothing was sent: the run's link was down.
    NotSent,
    /// Sent, and no outcome came.
    NoAnswer,
}

/// An app's change of the hosted Claude run `uid`'s settings. Checked first, with nothing
/// sent when it fails: a change naming nothing, a mode not in [`MODES`], a mode that asks
/// nothing without the person's confirmation (so a bare `set_mode` from any client never
/// switches it on), a run not hosted here or not live, a model
/// not in the run's menus, an effort none of its models takes. Then each part goes to the
/// host as its own line, the model before the effort, and waits for claude to take it: a
/// part refused ends the change with claude's reason, saying so when the model was changed
/// and the effort was not. `applied` reads `now` for a model or, on a Claude Code run, a mode:
/// claude takes either from its next request, the running turn's next step included (measured on
/// Claude Code, 3 of 3). A change holding an effort reads `next_turn` while a turn runs, since nothing
/// shows that claude applies an effort to the running turn; so does a mode of an ACP agent unless the host
/// alone takes it ([`host_takes_at_once`]: into full access, or out of it), since Antigravity measurably
/// keeps the turn's old mode when its own modes change, as Codex does; a change of a model and an
/// effort together, which no app sends, is answered by its effort.
/// An effort taken is filed as the run's ([`apply_setting_outcome`]). Nothing is kept per
/// request: a retry applies the change again.
pub(crate) async fn set_setting(daemon: &Daemon, uid: &str, setting: Setting) -> SettingResult {
    let refused = |reason: &str| SettingResult::Refused {
        reason: reason.to_string(),
    };
    let acp_provider = match daemon.db.get_session(uid.to_string()).await {
        Ok(Some(row)) => row.agent.as_acp(),
        Ok(None) => None,
        Err(err) => {
            crate::log_error!("{uid}: could not read its session: {err:#}");
            return refused("This computer could not read the session.");
        }
    };
    let agent = acp_provider
        .map(|p| p.spec().display_name)
        .unwrap_or("Claude");
    let mode_confirmed = matches!(
        &setting,
        Setting::Mode {
            confirmed: true,
            ..
        }
    );
    let parts: Vec<(Option<String>, Option<String>, Option<String>)> =
        match setting {
            Setting::Model {
                model: None,
                effort: None,
            } => return refused("Choose a model or an effort; nothing was changed."),
            Setting::Model { model, effort } => model
                .map(|model| (Some(model), None, None))
                .into_iter()
                .chain(effort.map(|effort| (None, Some(effort), None)))
                .collect(),
            // An ACP run's modes are the provider's own, checked against its menus and safe_modes below.
            Setting::Mode { mode, .. } if acp_provider.is_some() => vec![(None, None, Some(mode))],
            Setting::Mode { mode, confirmed } => {
                match MODES.iter().find(|(value, _, _)| *value == mode) {
                    None => return refused(
                        "That permission mode isn’t offered in this session; nothing was changed.",
                    ),
                    Some((_, label, true)) if !confirmed => {
                        return refused(&format!(
                            "Turning on {label} needs your confirmation in the app; nothing was \
                         changed."
                        ))
                    }
                    Some(_) => {}
                }
                vec![(None, None, Some(mode))]
            }
        };
    match daemon.db.hosted_link(uid.to_string()).await {
        Ok(Some(linked)) if linked.lifecycle == Lifecycle::Live => {}
        Ok(Some(_)) => return refused("This session isn’t running, so nothing was changed."),
        Ok(None) => return refused(NOT_FROM_THE_APP),
        Err(err) => {
            crate::log_error!("{uid}: could not read its host: {err:#}");
            return refused("This computer could not read the session.");
        }
    }
    let menus = match daemon.db.hosted_models(uid.to_string()).await {
        Ok(Some(models)) if acp_provider.is_some() => {
            match daemon.db.hosted_modes(uid.to_string()).await {
                Ok(modes) => acp_menus(acp_provider.unwrap(), &models, &modes),
                Err(err) => {
                    crate::log_error!("{uid}: could not read its modes: {err:#}");
                    return refused("This computer could not read the session.");
                }
            }
        }
        Ok(Some(models)) => menus(&models),
        Ok(None) => return refused("This session isn’t running, so nothing was changed."),
        Err(err) => {
            crate::log_error!("{uid}: could not read its models: {err:#}");
            return refused("This computer could not read the session.");
        }
    };
    for (model, effort, mode) in &parts {
        if model
            .as_ref()
            .is_some_and(|model| !menus.models.iter().any(|offered| &offered.value == model))
        {
            return refused(&format!(
                "{agent} doesn’t offer that model in this session; nothing was changed."
            ));
        }
        // `default` is no level of a model's menu: a Claude Code run takes it as its way back to its own default.
        if effort.as_ref().is_some_and(|effort| {
            !(effort == protocol::DEFAULT_EFFORT && acp_provider.is_none())
                && !menus
                    .models
                    .iter()
                    .any(|offered| offered.efforts.contains(effort))
        }) {
            return refused(&format!(
                "{agent} doesn’t offer that effort in this session; nothing was changed."
            ));
        }
        if let Some(mode) = mode.as_ref() {
            match menus.modes.iter().find(|offered| &offered.value == mode) {
                None => {
                    return refused(
                        "That permission mode isn’t offered in this session; nothing was changed.",
                    );
                }
                Some(offered) if offered.confirm && !mode_confirmed => {
                    return refused(&format!(
                        "Turning on {} needs your confirmation in the app; nothing was changed.",
                        offered.label
                    ));
                }
                Some(_) => {}
            }
        }
    }
    let in_full_access = acp_provider.is_some()
        && match daemon.db.session_facts(uid.to_string()).await {
            Ok(facts) => facts
                .permission_mode
                .is_some_and(|fact| fact.value == protocol::acp::FULL_ACCESS),
            Err(err) => {
                crate::log_error!("{uid}: could not read its facts: {err:#}");
                return refused("This computer could not read the session.");
            }
        };
    let from_next_turn = parts.iter().any(|(model, effort, mode)| {
        effort.is_some()
            || (model.is_some() && acp_provider.is_some())
            || mode.as_deref().is_some_and(|mode| {
                acp_provider
                    .is_some_and(|provider| !host_takes_at_once(provider, in_full_access, mode))
            })
    });
    let mut model_changed = false;
    for (model, effort, mode) in parts {
        let is_model = model.is_some();
        let told = apply_setting(daemon, uid, agent, model, effort, mode).await;
        let before = |reason: &str| {
            if model_changed {
                format!("The model was changed; the effort was not: {reason}")
            } else {
                reason.to_string()
            }
        };
        match told {
            Told::Done => model_changed |= is_model,
            Told::Refused(reason) => return refused(&before(&reason)),
            Told::NotSent => {
                return refused(&before(
                    "The computer lost its connection to this session, so nothing was changed.",
                ))
            }
            Told::NoAnswer => {
                return SettingResult::Indeterminate {
                    reason: before(&format!(
                        "{agent} didn’t answer, so the change may or may not have been made."
                    )),
                }
            }
        }
    }
    if !from_next_turn {
        return SettingResult::Applied {
            applies: Applies::Now,
        };
    }
    let running = if acp_provider.is_some() {
        daemon.db.acp_turn_running(uid.to_string()).await
    } else {
        daemon.db.turn_running(uid.to_string()).await
    };
    let applies = match running {
        Ok(false) => Applies::Now,
        Ok(true) => Applies::NextTurn,
        Err(err) => {
            crate::log_error!("{uid}: could not read whether a turn runs: {err:#}");
            Applies::NextTurn
        }
    };
    SettingResult::Applied { applies }
}

/// One settings line to the run `uid`'s host, with a uuid of its own, and its outcome.
async fn apply_setting(
    daemon: &Daemon,
    uid: &str,
    agent: &str,
    model: Option<String>,
    effort: Option<String>,
    mode: Option<String>,
) -> Told {
    let uuid = match protocol::uid::new() {
        Ok(uuid) => uuid,
        Err(err) => {
            crate::log_error!("{uid}: could not name a settings line: {err:#}");
            return Told::NotSent;
        }
    };
    let told = daemon.await_host_setting(uid, &uuid, effort.clone()).await;
    let line = match mode {
        Some(mode) => ToHost::SetMode {
            uuid: uuid.clone(),
            mode,
        },
        None => ToHost::SetModel {
            uuid: uuid.clone(),
            model,
            effort,
        },
    };
    if !daemon.send_to_host(uid, line).await {
        daemon.take_host_setting(&uuid).await;
        return Told::NotSent;
    }
    match tokio::time::timeout(SETTING_WAIT, told).await {
        Ok(Ok((true, _))) => Told::Done,
        Ok(Ok((false, detail))) => {
            Told::Refused(detail.unwrap_or_else(|| format!("{agent} didn’t take the change.")))
        }
        Ok(Err(_)) | Err(_) => Told::NoAnswer,
    }
}

/// The host's outcome for a settings line this daemon sent ([`apply_setting`]): committed
/// with its cursor, with a `model_set {effort}` notice when it set an effort and claude took
/// it, then acknowledged, and whoever waits is told. It files even when nobody waits any
/// more, so an effort taken late is still the run's. `false` for an outcome that names no
/// settings line.
#[allow(clippy::too_many_arguments)]
async fn apply_setting_outcome(
    daemon: &Daemon,
    uid: &str,
    host: ProcessIdentity,
    seq: u64,
    uuid: &str,
    status: OutcomeStatus,
    detail: Option<String>,
    write: &mut OwnedWriteHalf,
) -> Result<bool, String> {
    let Some(pending) = daemon.take_host_setting(uuid).await else {
        return Ok(false);
    };
    let taken = matches!(status, OutcomeStatus::Done);
    let notices = match pending.effort.as_deref().filter(|_| taken) {
        Some(effort) => vec![effort_notice(uid, effort, &format!("setting:{uuid}"))],
        None => Vec::new(),
    };
    match daemon
        .ingest_host_message(uid, host, seq, notices, RunNotes::default())
        .await
    {
        Ok(Some(_)) => send(write, &ToHost::Ack { seq }).await?,
        Ok(None) => {
            return Err(format!(
                "message {seq} is not past the session's cursor for this host"
            ))
        }
        Err(err) => return Err(format!("{err:#}")),
    }
    let _ = pending.tell.send((taken, detail));
    Ok(true)
}

/// The run's effort, filed once claude has taken it (`id`: the command that set it, never filed twice).
pub(crate) fn effort_notice(uid: &str, effort: &str, id: &str) -> PendingEvent {
    PendingEvent::new(
        &SessionKey::new(uid, uid),
        EventKind::Notification,
        serde_json::json!({
            "notification_type": protocol::event::notice::MODEL_SET,
            "effort": effort,
            "message": format!("Effort set to {effort}"),
        }),
        Source::Daemon,
    )
    .with_source_event_id(id.to_string())
}

/// The commands an app opens a screen of its own for that this ccd refuses on a hosted
/// run, each with the reason the app shows. One list, read twice: [`send_text`] refuses
/// each from its screen, and the run's command menu ([`catalog`]) leaves out exactly
/// these, because the daemon is the one that knows what it refuses, so an app offers
/// nothing it would be refused and keeps no list of its own in step with this one.
const REFUSED_SCREENS: [(&str, &str); 2] = [
    (
        "model",
        "/model’s screen isn’t available in this session; nothing was changed.",
    ),
    (
        "effort",
        "/effort’s screen isn’t available in this session; nothing was changed.",
    ),
];

/// Why ccd refuses `text`, sent from an app, as the screen of a command in
/// [`REFUSED_SCREENS`]: typed alone (`/model`), each opens that screen at claude's
/// keyboard. Typed with an argument (`/effort low`), such a command is a message, as at
/// claude's keyboard.
fn refused_screen(text: &str) -> Option<&'static str> {
    let mut words = text.split_whitespace();
    let command = words.next()?.strip_prefix('/')?;
    let (_, reason) = REFUSED_SCREENS.iter().find(|(name, _)| *name == command)?;
    words.next().is_none().then_some(*reason)
}

/// A hosted run's command menu, from what the store keeps of it: `unavailable` until
/// the run's first init has named the commands claude keeps to its own screen, then
/// claude's list as it last reported it, without those and without
/// [`REFUSED_SCREENS`], each with what claude says of it.
pub(crate) fn catalog(kept: HostedCommands) -> CommandCatalogResult {
    let (Some(commands), Some(screen_only)) = (kept.commands, kept.screen_only) else {
        return CommandCatalogResult::Unavailable {
            reason: "Claude hasn’t listed its commands for this session yet.".into(),
        };
    };
    let text = |command: &serde_json::Value, key: &str| {
        command
            .get(key)
            .and_then(serde_json::Value::as_str)
            .map(str::to_string)
    };
    let entries: Vec<CommandEntry> = commands
        .iter()
        .filter_map(|command| {
            let name = text(command, "name")?;
            let offered = !screen_only.contains(&name)
                && !REFUSED_SCREENS.iter().any(|(refused, _)| *refused == name);
            offered.then(|| CommandEntry {
                description: text(command, "description").unwrap_or_default(),
                argument_hint: text(command, "argumentHint").filter(|hint| !hint.is_empty()),
                name,
            })
        })
        .collect();
    CommandCatalogResult::Available {
        commands: entries.iter().map(|entry| entry.name.clone()).collect(),
        entries,
        claude_version: kept.claude_version,
        probed_at: kept.commands_at.unwrap_or_default(),
    }
}

/// One `send_text` for a run started in an agent host, as the app sent it and ccd
/// checked it.
pub(crate) struct Message {
    pub text: String,
    /// The app's request id with the hash it was checked against, when it gave them.
    pub identity: Option<(String, String)>,
    pub submit: bool,
    /// When the request reached ccd, from which a relaunch's deadline runs.
    pub arrived: Instant,
}

/// `send_text` to the hosted Claude run `uid`, whose lifecycle was last read as
/// `lifecycle`: the message goes into claude's input through the run's host (`say`),
/// and the person's words are filed once the host has taken it ([`apply_send_outcome`]).
/// The send's claim keeps its text, so a restarted ccd still files them from the host's
/// replay. A retry is answered from that claim first, as a typed send's is; only a new
/// message meets the run's state. The screens of [`REFUSED_SCREENS`] (a bare `/model` or
/// `/effort`) are refused, as are `/status`, which claude does not offer such a run,
/// and a message staged without being sent. `/usage`, `/cost` and `/clear` are messages,
/// whose output the run's events carry (a clear's "Conversation cleared" notice among it).
pub(crate) async fn send_text(
    daemon: &Arc<Daemon>,
    uid: &str,
    lifecycle: Lifecycle,
    message: Message,
) -> SendTextResult {
    let refuse = |reason: &str| SendTextResult::Refused {
        reason: reason.to_string(),
    };
    let Message {
        text,
        identity,
        submit,
        arrived,
    } = message;
    if let Some(reason) = refused_screen(&text) {
        return refuse(reason);
    }
    if text.split_whitespace().next() == Some("/status") {
        return refuse("Claude doesn’t offer /status in this session.");
    }
    if !submit {
        return refuse("A message to this session is sent whole; nothing was sent.");
    }
    if text.trim().is_empty() {
        return refuse("There is nothing to send.");
    }
    let Some((request_id, hash)) = identity else {
        return refuse("A message to this session needs its request id; nothing was sent.");
    };
    match daemon
        .db
        .claim_text_mutation(
            uid.to_string(),
            request_id.clone(),
            hash,
            Some(text.clone()),
            protocol::time::now_rfc3339(),
        )
        .await
    {
        Ok(TextClaim::Claimed) => {}
        Ok(TextClaim::Applied {
            matched,
            settled_at,
        }) => {
            return SendTextResult::Duplicate {
                matched,
                applied_at: settled_at,
            }
        }
        Ok(TextClaim::Indeterminate { started_at }) => {
            return SendTextResult::Indeterminate {
                reason: format!(
                    "this message (first sent {started_at}) was never confirmed; it may or may not \
                     have reached {}, and it will not be sent again",
                    agent_named(daemon, uid).await
                ),
            }
        }
        Ok(TextClaim::Conflict) => {
            return refuse(
                "this request_id was already used for different text in this session; use a new \
                 one",
            )
        }
        Err(err) => {
            crate::log_error!("{uid}: could not claim send {request_id}: {err:#}");
            return refuse("could not record that this message is being sent; nothing was sent");
        }
    }
    if let Err(err) = daemon.store.check_delivery(uid, &request_id) {
        release_send(daemon, uid, &request_id).await;
        return refuse(&err.to_string());
    }
    let deadline = arrived + RELAUNCH_WAIT;
    if lifecycle == Lifecycle::Exited {
        // Ended by its move, whose wait for its old group to empty a restart may have cut short: that wait first.
        if matches!(
            daemon.db.switch_state(uid.to_string()).await,
            Ok(Some(crate::store::Store::SWITCH_MOVED))
        ) && !crate::switch::ended_for_move(daemon, uid, deadline).await
        {
            return refuse_relaunch(daemon, uid, &request_id, STILL_ENDING).await;
        }
        return relaunch(daemon, uid, &request_id, &text, deadline).await;
    }
    // A run due to move to another account and certainly quiet: ended by its switch, then relaunched by this message.
    if lifecycle == Lifecycle::Live && crate::switch::moves(daemon, uid, &request_id, false).await {
        if !crate::switch::ended_for_move(daemon, uid, deadline).await {
            return refuse_relaunch(daemon, uid, &request_id, STILL_ENDING).await;
        }
        return relaunch(daemon, uid, &request_id, &text, deadline).await;
    }
    if request_id.starts_with(crate::accounts::spread::CONTINUE_PREFIX) {
        release_send(daemon, uid, &request_id).await;
        return refuse("The session could not move to that account.");
    }
    if lifecycle != Lifecycle::Live {
        release_send(daemon, uid, &request_id).await;
        return refuse("This session isn’t running, so nothing was sent.");
    }
    let uuid = send_uuid(uid, &request_id);
    // Claude's own commands (`/compact`, `/clear`, a custom one) go as typed; any other message
    // tells the agent of the commits made from the panel since it was last told. The person's
    // row keeps their words.
    let (said, told) = if text.trim_start().starts_with('/') {
        (text.clone(), None)
    } else {
        daemon.with_commit_note(uid, &text).await
    };
    let taken = daemon.await_host_send(uid, &uuid).await;
    let say = ToHost::Say {
        uuid: uuid.clone(),
        text: said,
    };
    if !daemon.send_to_host(uid, say).await {
        daemon.host_send_taken(&uuid, false).await;
        release_send(daemon, uid, &request_id).await;
        return refuse(
            "The computer is reconnecting to this session; nothing was sent. Try again in a \
             moment.",
        );
    }
    match tokio::time::timeout(SEND_WAIT, taken).await {
        Ok(Ok(true)) => {
            daemon.commits_told(uid, &request_id, told).await;
            SendTextResult::Sent { matched: text }
        }
        Ok(Ok(false)) => refuse("This session stopped taking messages; nothing was sent."),
        Ok(Err(_)) => SendTextResult::Indeterminate {
            reason: format!(
                "The computer lost the session before the message was confirmed; it may or \
                 may not have reached {}.",
                agent_named(daemon, uid).await
            ),
        },
        // Settled nothing: the host's outcome, whenever it comes, still files the words.
        Err(_) => {
            daemon.host_send_taken(&uuid, false).await;
            SendTextResult::Indeterminate {
                reason: format!(
                    "The session did not confirm the message in time; it may or may not \
                     have reached {}.",
                    agent_named(daemon, uid).await
                ),
            }
        }
    }
}

/// How long a message's relaunch has, from its send to the host's outcome, a switch's end of the run's process
/// included: inside the apps' 20 s wait for an answer.
pub(crate) const RELAUNCH_WAIT: Duration = Duration::from_secs(15);

/// A message to a run whose process has not ended yet, which it would relaunch.
pub(crate) const STILL_ENDING: &str =
    "This session is still ending; nothing was sent. Try again in a moment.";

/// **The person's message `text`, claimed as `request_id`, to the ended hosted Claude run
/// `uid`, which relaunches it** (decision 210) when its claude ended without ccd stopping it,
/// or the person ended it ([`crate::store::Store::claude_relaunch`]); every other ended run
/// refuses it, as before.
/// Never at ccd start. Before anything is launched, the warrant: the run's old host is gone,
/// and for a run moving to another account its group has no member too (what claude left
/// running in it, a server or a background job, runs on beside a run that is not moving),
/// unless it was recorded in an earlier boot, whose numbers mean nothing now; then a start's
/// own checks. The start line resumes claude's session in the folder claude ran in, with the
/// run's model as its menu marks it chosen ([`Daemon::selected_model`]), else the start's; the
/// kept folder answer, lowered when the folder has since been answered not trusted; the mode
/// its place decides ([`crate::moves::claude_mode`]), else the mode the run was in when it is one the apps offer,
/// Full Access included, and none for one they do not ([`relaunch_mode`]); and the message as its prompt under the
/// send's uuid. One write moves the
/// run `exited` → `starting`, its host cleared, its cursor zeroed and that start line kept
/// ([`crate::store::Store::begin_claude_relaunch`]), so a second message meets `starting`.
/// The host is spawned into the run's folder and sent the start ([`bring_up`]); a failure
/// before that puts the run back `exited` ([`crate::store::Store::undo_relaunch`]) with
/// nothing sent. The outcome the link commits answers the send: done, the run is `live` and
/// the words filed once under the request id; refused, it is back `exited` with the host's
/// detail. No outcome by `deadline`, or the link ending first, is
/// `Indeterminate`, left to the link and the watch as a start's is.
async fn relaunch(
    daemon: &Arc<Daemon>,
    uid: &str,
    request_id: &str,
    text: &str,
    deadline: Instant,
) -> SendTextResult {
    let not_running = "This session isn’t running, so nothing was sent.";
    let ended = match daemon.db.claude_relaunch(uid.to_string()).await {
        Ok(Some(ended)) => ended,
        Ok(None) => return refuse_relaunch(daemon, uid, request_id, not_running).await,
        Err(err) => {
            crate::log_error!("{uid}: could not read its run to relaunch it: {err:#}");
            return refuse_relaunch(daemon, uid, request_id, not_running).await;
        }
    };
    // A daemon that was never told where runs live (a test's) relaunches nothing.
    let Some((root, launcher)) = daemon.relaunch_from.get() else {
        return refuse_relaunch(daemon, uid, request_id, not_running).await;
    };
    let old = match daemon.db.watched_host(uid.to_string()).await {
        Ok(old) => old,
        Err(err) => {
            crate::log_error!("{uid}: could not read its host to relaunch it: {err:#}");
            return refuse_relaunch(daemon, uid, request_id, not_running).await;
        }
    };
    // A run moved by a switch of account keeps its mode, and a start that cannot go through says so (306 S9).
    let switching = crate::switch::switched(daemon, uid).await;
    let Ok(ToHost::Start { options: kept, .. }) = serde_json::from_str::<ToHost>(&ended.start)
    else {
        let why = "its start could not be read".to_string();
        if switching {
            crate::switch::relaunch_failed(daemon, uid, why.clone()).await;
        }
        let reason = format!("This session could not start again ({why}); nothing was sent.");
        return refuse_relaunch(daemon, uid, request_id, &reason).await;
    };
    let environment = crate::start_session::phone_environment();
    // The account its agent's starts use now (306 Slice E): a run relaunched, by a message or by a switch, goes on the
    // active one, and records it.
    let account =
        match crate::accounts::spread::spread_home(daemon, root, &kept.agent, uid, async {
            Ok(
                crate::accounts::spread::session_model(daemon, uid, &kept.agent)
                    .await
                    .or_else(|| kept.model.clone()),
            )
        })
        .await
        {
            Ok(account) => account,
            Err(err) => {
                crate::log_error!("{uid}: could not read its account to relaunch it: {err:#}");
                return refuse_relaunch(daemon, uid, request_id, not_running).await;
            }
        };
    let previous =
        match crate::accounts::AccountEnv::for_session(&daemon.store, root, &kept.agent, uid) {
            Ok(home) => home,
            Err(e) => {
                let why = format!("its account's folder could not be read: {e}");
                if switching {
                    crate::switch::relaunch_failed(daemon, uid, why.clone()).await;
                }
                return refuse_relaunch(daemon, uid, request_id, &why).await;
            }
        };
    let moving = account.as_ref().is_some_and(|next| {
        previous
            .as_ref()
            .is_none_or(|old| old.folder() != next.folder())
    });
    // A move waits for what the old process left in its group, which may still write what the move carries; a run going
    // on where it was starts beside it.
    if let Some(old) = &old {
        let earlier_boot = matches!(
            (old.boot, protocol::proc_identity::boot_identity()),
            (Some(then), Some(now)) if then != now
        );
        if !earlier_boot
            && (liveness(&old.host) != Liveness::Gone
                || (switching || moving) && group_has_members(old.host.pid))
        {
            return refuse_relaunch(daemon, uid, request_id, STILL_ENDING).await;
        }
    }
    let checked = async {
        let configured_bin = match (
            daemon.config.has_explicit_agent_bin(&kept.agent),
            daemon.config.agent_bin(&kept.agent),
        ) {
            (true, None) => {
                return Err(format!(
                    "the configured agent_bins path for {} is not a valid absolute file path",
                    kept.agent.product_name()
                ));
            }
            (_, bin) => bin,
        };
        let binary = match &kept.agent {
            AgentKind::Acp(provider) => crate::acp_probe::preflight_binary_and_version(
                *provider,
                &daemon.agents,
                account.as_ref(),
                &environment,
                configured_bin,
            )
            .await
            .map_err(|(_, detail)| detail)?,
            AgentKind::Claude => {
                crate::start_session::claude_preflight(
                    &environment,
                    account.as_ref(),
                    configured_bin,
                )
                .await
                .map_err(|refusal| match refusal {
                    StartSessionResult::Failed { detail, .. } => detail,
                    _ => "Claude Code cannot start here".to_string(),
                })?
                .path
            }
            other => {
                return Err(format!(
                    "{} runs cannot relaunch on this host",
                    other.product_name()
                ));
            }
        };
        let host_bin = host_binary(&daemon.config)?;
        let codeconnect = launcher.clone()?;
        Ok::<_, String>((binary, host_bin, codeconnect))
    };
    // A switch's start is ready by its message's deadline, its checks included, or it is refused with nothing sent.
    let checked = if switching {
        tokio::time::timeout_at(deadline, checked)
            .await
            .unwrap_or_else(|_| Err("it was not ready in time".to_string()))
    } else {
        checked.await
    };
    let (claude, host_bin, codeconnect) = match checked {
        Ok(checked) => checked,
        Err(why) => {
            if switching {
                crate::switch::relaunch_failed(daemon, uid, why.clone()).await;
            }
            let reason = format!("This session could not start again ({why}); nothing was sent.");
            return refuse_relaunch(daemon, uid, request_id, &reason).await;
        }
    };
    let Some(claude_path) = claude.to_str() else {
        let reason = "This session could not start again (its agent's path is not text); nothing \
                      was sent.";
        return refuse_relaunch(daemon, uid, request_id, reason).await;
    };
    let trust = if kept.trust == Trust::Trusted
        && crate::start_session::declined(&daemon.db, Path::new(&ended.cwd)).await
    {
        Trust::NotTrusted
    } else {
        kept.trust
    };
    if let AgentKind::Acp(provider) = &kept.agent {
        if let Err((_, detail)) = crate::acp_probe::check_trust(provider.spec(), trust) {
            if switching {
                crate::switch::relaunch_failed(daemon, uid, detail.clone()).await;
            }
            let reason =
                format!("This session could not start again ({detail}); nothing was sent.");
            return refuse_relaunch(daemon, uid, request_id, &reason).await;
        }
    }
    let model = if kept.agent == AgentKind::Claude
        && daemon.store.destination(uid).ok().flatten().is_some()
    {
        let Some(id) = crate::accounts::spread::session_model(daemon, uid, &kept.agent).await
        else {
            return refuse_relaunch(
                daemon,
                uid,
                request_id,
                "The session’s model could not be verified. Nothing was sent.",
            )
            .await;
        };
        Some(id)
    } else {
        match daemon.selected_model(uid).await {
            Ok(Some(selected)) => Some(selected),
            Ok(None) => kept.model.clone(),
            Err(err) => {
                crate::log_error!("{uid}: could not read its model to relaunch it: {err:#}");
                kept.model.clone()
            }
        }
    };
    // The run goes on with the settings it ended with: its model, its mode (an ACP agent's own,
    // whatever it is; Claude's when the apps offer it) and its effort.
    let (mode, effort) = match daemon.db.session_facts(uid.to_string()).await {
        Ok(facts) => {
            // Where the session is decides it first: a sandbox's asks nothing until the person chooses a mode there,
            // and one back from a sandbox goes on in home's mode, never the sandbox's (minor 94).
            let placed = crate::moves::claude_mode(daemon, uid).await;
            let mode = facts.permission_mode.map(|fact| fact.value);
            (
                match &kept.agent {
                    AgentKind::Acp(_) => mode,
                    _ => relaunch_mode(placed),
                },
                facts.ended_with.map(|fact| fact.value),
            )
        }
        Err(err) => {
            crate::log_error!("{uid}: could not read its mode to relaunch it: {err:#}");
            let reason = "This session could not start again (its mode could not be read); \
                          nothing was sent.";
            return refuse_relaunch(daemon, uid, request_id, reason).await;
        }
    };
    // A run started by another session starts none, relaunched too, and neither does one in a sandbox.
    let starts = match daemon.db.started_sessions().await {
        Ok(started) => !started.contains_key(uid) && daemon.sandbox.get().is_none(),
        Err(err) => {
            crate::log_error!("{uid}: could not read whether it was started: {err:#}");
            let reason = "This session could not start again (whether another session started it could not be \
                          read); nothing was sent.";
            return refuse_relaunch(daemon, uid, request_id, reason).await;
        }
    };
    let run = Run {
        agent: kept.agent.clone(),
        root,
        request_id,
        cwd: &ended.cwd,
        prompt: text,
        model: model.as_deref(),
        worktree: None,
        trust,
        claude_path,
        host_bin: &host_bin,
        codeconnect: &codeconnect,
        environment: &environment,
        account: account.as_ref(),
        attachments: crate::uploads::Pending::default(),
        starts,
        // Set below, as the run was.
        permission_mode: None,
        effort: None,
    };
    let uuid = send_uuid(uid, request_id);
    let mut options = start_options(uid, &run).await;
    if let Some(sid) = ended.claude_session_id.as_ref() {
        options.resume = Some(sid.clone());
    } else {
        // Post-rewind idle exit before the new host emitted `system/init`: carry the rewound
        // fork/fresh launch options so the next user message still lands at the rewound point.
        options.resume = kept.resume.clone();
        options.resume_session_at = kept.resume_session_at.clone();
        options.fork_session = kept.fork_session;
    }
    options.permission_mode = mode;
    options.effort = effort;
    let start = ToHost::Start {
        uuid: uuid.clone(),
        options,
        prompt: text.to_string(),
    };
    let swapped = match serde_json::to_string(&start) {
        Ok(line) => {
            let launched = account.clone();
            daemon
                .db
                .begin_claude_relaunch(uid.to_string(), line, launched)
                .await
        }
        Err(err) => Err(err.into()),
    };
    match swapped {
        Ok(true) => {}
        Ok(false) => {
            let again = "This session is already starting again; nothing was sent.";
            return refuse_relaunch(daemon, uid, request_id, again).await;
        }
        Err(err) => {
            crate::log_error!("{uid}: could not begin its relaunch: {err:#}");
            return refuse_relaunch(daemon, uid, request_id, not_running).await;
        }
    }
    // The relaunch claim holds while the run's transcript moves to its destination.
    if let Some(sid) = ended
        .claude_session_id
        .as_deref()
        .or(kept.resume.as_deref())
    {
        let moved = crate::accounts::carry_transcript(
            previous.as_ref(),
            account.as_ref(),
            crate::accounts::Transcript {
                agent: &kept.agent,
                id: sid,
                program: &claude,
                cwd: Path::new(&ended.cwd),
            },
            &environment,
        )
        .await;
        if let Err(err) = moved {
            let why = format!("its conversation could not be moved: {err}");
            if let Err(err) = daemon.db.undo_relaunch(uid.to_string(), old, None).await {
                crate::log_error!("{uid}: could not put the run back to exited: {err:#}");
            }
            if switching {
                crate::switch::relaunch_failed(daemon, uid, why.clone()).await;
            }
            let reason = format!("This session could not start again ({why}); nothing was sent.");
            return refuse_relaunch(daemon, uid, request_id, &reason).await;
        }
    }
    let begun = match bring_up(daemon, uid, &uuid, &start, &run, deadline, true).await {
        Ok(begun) => begun,
        Err(why) => {
            // Nothing was sent. Any host now recorded is this launch's own.
            let launched = daemon
                .db
                .watched_host(uid.to_string())
                .await
                .ok()
                .flatten()
                .map(|watch| watch.host);
            if let Err(err) = daemon
                .db
                .undo_relaunch(uid.to_string(), old, launched)
                .await
            {
                crate::log_error!("{uid}: could not put the run back to exited: {err:#}");
            }
            if switching {
                crate::switch::relaunch_failed(daemon, uid, why.clone()).await;
            }
            let reason = format!("This session could not start again ({why}); nothing was sent.");
            return refuse_relaunch(daemon, uid, request_id, &reason).await;
        }
    };
    let agent = agent_named(daemon, uid).await;
    let lost =
        format!("The session is starting again; the message may or may not have reached {agent}.");
    match tokio::time::timeout_at(deadline, begun).await {
        Ok(Ok(Ok(()))) => SendTextResult::Sent {
            matched: text.to_string(),
        },
        // A refusal the link committed puts the run back `exited` and releases the claim. A link that ended first
        // leaves it to the watch, whatever the watch has made of it since: the start was sent, so the message may
        // have reached claude.
        Ok(Ok(Err(NotBegun::Refused(detail)))) => SendTextResult::Refused {
            reason: format!("{agent} did not start again ({detail}); nothing was sent."),
        },
        Ok(Ok(Err(NotBegun::Ended(_)))) | Ok(Err(_)) | Err(_) => {
            SendTextResult::Indeterminate { reason: lost }
        }
    }
}

/// Launch parameters for bringing a hosted Claude run back up at a rewound point.
#[derive(Debug, Clone)]
pub(crate) struct RewindLaunchSpec {
    /// Unique start uuid (`rewind:<op_id>`), used to correlate `FromHost::Outcome` and crash
    /// recovery without colliding with normal `send_uuid` claims.
    pub(crate) start_uuid: String,
    /// Claude source session id to fork from (`None` for a Turn #1 fresh launch).
    pub(crate) resume: Option<String>,
    /// Inclusive parent user-message UUID passed to `--resume-session-at`.
    pub(crate) resume_session_at: Option<String>,
    /// Whether to pass `--fork-session` alongside `--resume` + `--resume-session-at`.
    pub(crate) fork_session: bool,
}

/// Failure classification for [`relaunch_for_rewind`], so the caller never reports a failed
/// rewind while a host process might still be starting or already live.
#[derive(Debug, Clone)]
pub(crate) enum RelaunchRewindError {
    /// Confirmed pre-spawn failure or explicit host refusal where no live rewound host runs.
    Definitive(String),
    /// Post-spawn timeout, link drop, or live host whose outcome is not yet confirmed dead.
    Ambiguous { reason: String, prior_start: String },
}

/// Relaunch an `Exited` hosted Claude run into a rewound session state with an empty start prompt
/// (so the new host completes its handshake and sits idle, ready for the next user message).
///
/// Unlike [`relaunch`], this uses [`crate::store::Store::hosted_rewind_info`] and
/// [`crate::store::Store::begin_rewind_relaunch`] so sessions stopped explicitly by rewind (`SessionEnd` reason
/// `"Stopped"`) or freshly rewound without a prior `claude_session_id` are admitted cleanly. Preserves the run's
/// existing `claude_session_id` until the new host emits its own init (or the cut commits), inherits the latest model
/// and effort via `session_facts_before` and the mode the session goes on in ([`crate::moves::claude_mode`]),
/// restores `run_hosts.start` on definitive post-swap failures, and calls `undo_relaunch` only if `bring_up` fails with
/// no live spawned host process.
pub(crate) async fn relaunch_for_rewind(
    daemon: &Arc<Daemon>,
    uid: &str,
    spec: RewindLaunchSpec,
    deadline: Instant,
) -> Result<(), RelaunchRewindError> {
    let info = daemon
        .db
        .hosted_rewind_info(uid.to_string())
        .await
        .map_err(|err| {
            RelaunchRewindError::Definitive(format!(
                "could not read hosted session metadata: {err:#}"
            ))
        })?
        .ok_or_else(|| {
            RelaunchRewindError::Definitive(
                "this session is not a hosted rewindable run".to_string(),
            )
        })?;
    if info.lifecycle != Lifecycle::Exited {
        return Err(RelaunchRewindError::Definitive(format!(
            "hosted session is not exited (lifecycle={:?})",
            info.lifecycle
        )));
    }
    let Some((root, launcher)) = daemon.relaunch_from.get() else {
        return Err(RelaunchRewindError::Definitive(
            "this daemon has no configured relaunch root".into(),
        ));
    };
    let old = daemon
        .db
        .watched_host(uid.to_string())
        .await
        .map_err(|err| {
            RelaunchRewindError::Definitive(format!(
                "could not read recorded host identity: {err:#}"
            ))
        })?;
    let prior_start = info.start.clone();
    let Ok(ToHost::Start { options: kept, .. }) = serde_json::from_str::<ToHost>(&prior_start)
    else {
        return Err(RelaunchRewindError::Definitive(
            "the session's stored start options could not be read".into(),
        ));
    };
    let environment = crate::start_session::phone_environment();
    // Wait briefly up to `deadline` for the old host process to finish exiting after stop.
    if let Some(old_watch) = &old {
        let earlier_boot = matches!(
            (old_watch.boot, protocol::proc_identity::boot_identity()),
            (Some(then), Some(now)) if then != now
        );
        if !earlier_boot {
            loop {
                if liveness(&old_watch.host) == Liveness::Gone {
                    break;
                }
                if Instant::now() >= deadline {
                    return Err(RelaunchRewindError::Definitive(STILL_ENDING.into()));
                }
                tokio::time::sleep(FRESH_POLL).await;
            }
        }
    }

    let facts = daemon
        .db
        .session_facts_before(uid.to_string(), u64::MAX)
        .await
        .map_err(|err| {
            RelaunchRewindError::Definitive(format!(
                "could not read session settings for rewind launch: {err:#}"
            ))
        })?;
    let model = match daemon.db.hosted_models(uid.to_string()).await {
        Ok(Some(models)) => {
            let receipt = facts.model_receipt.as_ref().map(|fact| fact.value.as_str());
            facts
                .model
                .as_ref()
                .and_then(|fact| selected_model(&models, &fact.value, receipt))
                .or_else(|| kept.model.clone())
        }
        Ok(None) => kept.model.clone(),
        Err(err) => {
            crate::log_error!("{uid}: could not read hosted models for rewind launch: {err:#}");
            kept.model.clone()
        }
    };
    let checked = async {
        let account = crate::accounts::spread::spread_home(daemon, root, &kept.agent, uid, async {
            Ok(model.clone())
        })
        .await
        .map_err(|err| format!("could not select an account for rewind launch: {err:#}"))?;
        let binary = crate::start_session::claude_preflight(
            &environment,
            account.as_ref(),
            daemon.config.claude_bin.as_deref(),
        )
        .await
        .map_err(|refusal| match refusal {
            StartSessionResult::Failed { detail, .. } => detail,
            _ => "Claude Code cannot start here".to_string(),
        })?
        .path;
        let host_bin = host_binary(&daemon.config)?;
        let codeconnect = launcher.clone()?;
        Ok::<_, String>((binary, host_bin, codeconnect, account))
    };
    let (agent_bin, host_bin, codeconnect, account) = tokio::time::timeout_at(deadline, checked)
        .await
        .unwrap_or_else(|_| Err("agent preflight timed out during rewind".into()))
        .map_err(RelaunchRewindError::Definitive)?;
    let Some(claude_path) = agent_bin.to_str() else {
        return Err(RelaunchRewindError::Definitive(
            "the agent binary path is not valid UTF-8".into(),
        ));
    };
    let trust = if kept.trust == Trust::Trusted
        && crate::start_session::declined(&daemon.db, Path::new(&info.cwd)).await
    {
        Trust::NotTrusted
    } else {
        kept.trust
    };
    // The mode the session goes on in, as for a relaunch: the one the person chose last, never one from before the
    // rewind's prompt (minor 94).
    let mode = rewind_mode(
        crate::moves::claude_mode(daemon, uid).await,
        kept.permission_mode.clone(),
    );
    let effort = facts.effort.or(facts.ended_with).map(|fact| fact.value);
    let starts = match daemon.db.started_sessions().await {
        Ok(started) => !started.contains_key(uid) && daemon.sandbox.get().is_none(),
        Err(err) => {
            return Err(RelaunchRewindError::Definitive(format!(
                "could not check started_sessions for rewind launch: {err:#}"
            )));
        }
    };
    let run = Run {
        agent: kept.agent.clone(),
        root,
        request_id: &spec.start_uuid,
        cwd: &info.cwd,
        prompt: "",
        model: model.as_deref(),
        worktree: None,
        trust,
        claude_path,
        host_bin: &host_bin,
        codeconnect: &codeconnect,
        environment: &environment,
        account: account.as_ref(),
        attachments: crate::uploads::Pending::default(),
        starts,
        permission_mode: None,
        effort: None,
    };
    let mut options = start_options(uid, &run).await;
    options.resume = spec.resume;
    options.resume_session_at = spec.resume_session_at;
    options.fork_session = spec.fork_session;
    options.permission_mode = mode;
    options.effort = effort;
    let start = ToHost::Start {
        uuid: spec.start_uuid.clone(),
        options,
        prompt: String::new(),
    };
    let line = serde_json::to_string(&start).map_err(|err| {
        RelaunchRewindError::Definitive(format!("could not serialize rewind start message: {err}"))
    })?;
    let launched = account.clone();
    let swapped = daemon
        .db
        .begin_rewind_relaunch(uid.to_string(), line, launched)
        .await
        .map_err(|err| {
            RelaunchRewindError::Definitive(format!("could not begin rewind relaunch: {err:#}"))
        })?;
    if !swapped {
        return Err(RelaunchRewindError::Definitive(
            "the session state changed before rewind relaunch could begin".into(),
        ));
    }
    let begun = match bring_up(daemon, uid, &spec.start_uuid, &start, &run, deadline, true).await {
        Ok(begun) => begun,
        Err(why) => {
            let launched_host = daemon
                .db
                .watched_host(uid.to_string())
                .await
                .ok()
                .flatten()
                .map(|watch| watch.host);
            let still_alive = launched_host
                .as_ref()
                .is_some_and(|h| liveness(h) != Liveness::Gone);
            if still_alive {
                // Do NOT call `undo_relaunch` while the newly spawned host is still alive; keep
                // its recorded ProcessIdentity intact so the caller can stop/verify it safely.
                return Err(RelaunchRewindError::Ambiguous {
                    reason: format!(
                        "agent host launch did not finish cleanly while process is still alive: {why}"
                    ),
                    prior_start,
                });
            }
            if let Err(err) = daemon
                .db
                .undo_relaunch(uid.to_string(), old, launched_host)
                .await
            {
                crate::log_error!("{uid}: could not undo rewind relaunch back to exited: {err:#}");
            }
            let _ = daemon
                .db
                .restore_run_host_start(uid.to_string(), spec.start_uuid.clone(), prior_start)
                .await;
            return Err(RelaunchRewindError::Definitive(format!(
                "could not start agent host after rewind: {why}"
            )));
        }
    };
    match tokio::time::timeout_at(deadline, begun).await {
        Ok(Ok(Ok(()))) => Ok(()),
        Ok(Ok(Err(NotBegun::Refused(detail)))) => {
            let _ = daemon
                .db
                .restore_run_host_start(uid.to_string(), spec.start_uuid.clone(), prior_start)
                .await;
            Err(RelaunchRewindError::Definitive(format!(
                "agent host refused rewind start: {detail}"
            )))
        }
        Ok(Ok(Err(NotBegun::Ended(why)))) => Err(RelaunchRewindError::Ambiguous {
            reason: format!("agent host ended during rewind start: {why}"),
            prior_start,
        }),
        Ok(Err(_)) => Err(RelaunchRewindError::Ambiguous {
            reason: "agent host link ended before rewind start completed".into(),
            prior_start,
        }),
        Err(_) => Err(RelaunchRewindError::Ambiguous {
            reason: "agent host did not finish starting before the rewind deadline".into(),
            prior_start,
        }),
    }
}

/// A relaunch refused before anything was sent: its claim dropped, so a retry is a fresh
/// attempt.
async fn refuse_relaunch(
    daemon: &Daemon,
    uid: &str,
    request_id: &str,
    reason: &str,
) -> SendTextResult {
    release_send(daemon, uid, request_id).await;
    SendTextResult::Refused {
        reason: reason.to_string(),
    }
}

/// Drop a send's claim when nothing was sent, so a retry is a fresh attempt.
async fn release_send(daemon: &Daemon, uid: &str, request_id: &str) {
    if let Err(err) = daemon
        .db
        .release_text_mutation(uid.to_string(), request_id.to_string())
        .await
    {
        crate::log_error!("{uid}: could not release send {request_id}: {err:#}");
    }
}

/// The uuid of the message ccd sends a run's host for the app's request `request_id`:
/// the same for a retry, and found again by a restarted ccd. A Codex run's message is named
/// the same way ([`crate::codex_host`]).
pub(crate) fn send_uuid(uid: &str, request_id: &str) -> String {
    protocol::uid::uuid_named(&format!("{uid}\0{request_id}"))
}

/// The uuid of the answer ccd sends a run's host for its card `request_id`: the same
/// for a retry, and found again by a restarted ccd.
pub(crate) fn answer_uuid(uid: &str, request_id: &str) -> String {
    protocol::uid::uuid_named(&format!("{uid}\0answer\0{request_id}"))
}

/// The uuid of the interrupt ccd sends a run's host for the app's Stop `request_id`: the
/// same for a retry, and found again among the run's claims when its outcome comes.
fn interrupt_uuid(uid: &str, request_id: &str) -> String {
    protocol::uid::uuid_named(&format!("{uid}\0interrupt\0{request_id}"))
}

/// How long an app's Stop waits for its host's outcome, the stopped turn's end, as a Codex
/// Stop waits for its own. A test's stand-in host answers when its test runs, which on a loaded machine can be
/// later than any person would wait, and no test waits this out.
const STOP_WAIT: Duration = if cfg!(test) {
    Duration::from_secs(120)
} else {
    Duration::from_secs(15)
};

/// An app's Stop of the turn `turn_id` of the hosted run `uid`, whose lifecycle is
/// `lifecycle`, once the ledger holds no settled record of it ([`Daemon::interrupt`]). Only
/// a live run's turn is stopped. A Stop of that turn already waiting (its claim `applying`)
/// answers so at once, and a run whose link is not attached is refused, nothing sent, or
/// unknown if this very ask was sent before its link went. Otherwise the ask is claimed and
/// sent as `interrupt`, and the host's outcome answers it ([`apply_interrupt_outcome`]):
/// aborted, ended on its own, or not the turn the host runs. With no outcome within
/// [`STOP_WAIT`] it is unknown, and the outcome settles it when it comes.
pub(crate) async fn interrupt(
    daemon: &Daemon,
    uid: &str,
    request_id: &str,
    turn_id: &str,
    lifecycle: Lifecycle,
) -> InterruptReport {
    use crate::codex_refusals as says;
    use crate::store::{ClaimedMaterial, MutationClaim, INTERRUPT_ROUTE, OPERATION_INTERRUPT};
    match lifecycle {
        Lifecycle::Live => {}
        Lifecycle::Stopping => {
            return InterruptReport::NotApplied(says::INTERRUPT_ALREADY_WAITING.into())
        }
        Lifecycle::Starting => {
            return InterruptReport::NotApplied(says::hosted_turn_not_running(
                agent_named(daemon, uid).await,
            ))
        }
        _ => return InterruptReport::NotApplied(says::INTERRUPT_RUN_IS_GONE.into()),
    }
    let waiting: Vec<MutationClaimRow> = match daemon
        .db
        .unsettled_claims_for(OPERATION_INTERRUPT, uid.to_string())
        .await
    {
        Ok(claims) => claims
            .into_iter()
            .filter(|claim| claim.claimed.target_turn_id.as_deref() == Some(turn_id))
            .collect(),
        Err(err) => {
            crate::log_error!("{uid}: could not read its Stops: {err:#}");
            return InterruptReport::NotApplied(says::INTERRUPT_LEDGER_UNREADABLE.into());
        }
    };
    if !daemon.host_attached(uid).await {
        return if waiting
            .iter()
            .any(|claim| claim.client_request_id == request_id)
        {
            InterruptReport::Unknown(says::INTERRUPT_ALREADY_SENT_UNKNOWN.into())
        } else {
            InterruptReport::NotApplied(says::ENGINE_NO_CONNECTION.into())
        };
    }
    if !waiting.is_empty() {
        return InterruptReport::NotApplied(says::INTERRUPT_ALREADY_WAITING.into());
    }
    let claimed = ClaimedMaterial {
        thread_id: uid.to_string(),
        generation: 0,
        route: INTERRUPT_ROUTE.to_string(),
        target_turn_id: Some(turn_id.to_string()),
        claimed_hash: protocol::hash::interrupt_hash(uid, turn_id),
        question_decision: None,
    };
    let claim = daemon
        .db
        .claim_mutation(
            OPERATION_INTERRUPT,
            uid.to_string(),
            request_id.to_string(),
            claimed,
            protocol::time::now_rfc3339(),
        )
        .await;
    match claim {
        Ok(MutationClaim::Claimed) => {}
        Ok(MutationClaim::Applied { outcome, .. }) => {
            return crate::codex_host::replayed_interrupt_report(&outcome, turn_id)
        }
        Ok(MutationClaim::Indeterminate { .. }) => {
            return InterruptReport::Unknown(says::INTERRUPT_ALREADY_SENT_UNKNOWN.into())
        }
        Ok(MutationClaim::Conflict) => {
            return InterruptReport::NotApplied(says::INTERRUPT_ID_REUSED_ON_LINK.into())
        }
        Ok(MutationClaim::NoSession) => {
            return InterruptReport::NotApplied(says::INTERRUPT_RUN_IS_GONE.into())
        }
        Err(err) => {
            crate::log_error!("{uid}: could not claim the stop of turn {turn_id}: {err:#}");
            return InterruptReport::NotApplied(says::INTERRUPT_CLAIM_UNRECORDED.into());
        }
    }
    let uuid = interrupt_uuid(uid, request_id);
    let told = daemon.await_host_stop(uid, &uuid).await;
    let command = ToHost::Interrupt {
        uuid: uuid.clone(),
        turn_id: turn_id.to_string(),
    };
    if !daemon.send_to_host(uid, command).await {
        daemon.host_stop_told(&uuid, None).await;
        if let Err(err) = daemon
            .db
            .release_mutation(OPERATION_INTERRUPT, uid.to_string(), request_id.to_string())
            .await
        {
            crate::log_error!("{uid}: could not give back the stop that was not sent: {err:#}");
        }
        return InterruptReport::NotApplied(says::ENGINE_NO_CONNECTION.into());
    }
    match tokio::time::timeout(STOP_WAIT, told).await {
        Ok(Ok(report)) => report,
        Ok(Err(_)) => InterruptReport::Unknown(says::interrupt_settled_unknown(
            says::CLAUDE_CONNECTION_ENDED,
        )),
        Err(_) => {
            daemon.host_stop_told(&uuid, None).await;
            InterruptReport::Unknown(says::INTERRUPT_ALREADY_SENT_UNKNOWN.into())
        }
    }
}

/// An app's answer to the hosted run `uid`'s card `request_id`, after the ledger found
/// none recorded: it goes to the run's host (`answer`), and is `Applied` once the host
/// says it reached claude ([`apply_answer_outcome`] records it). Its claim is settled
/// only by the host: an answer whose outcome has not come is never sent again, and is
/// left for the host's replay or its `state` to settle.
pub(crate) async fn answer(
    daemon: &Daemon,
    uid: &str,
    request_id: &str,
    payload_hash: &str,
    decision: AnswerDecision,
    answered_on: AnsweredOn,
) -> AnswerResult {
    let rejected = |reason: &str| AnswerResult::Rejected {
        reason: reason.to_string(),
    };
    match daemon
        .db
        .answer_claim(uid.to_string(), request_id.to_string())
        .await
    {
        Ok(None) => {}
        Ok(Some(_)) => {
            return rejected(
                "an answer to this card is still on its way to Claude; it will not be sent again",
            )
        }
        Err(err) => {
            crate::log_error!("{uid}: claim read failed: {err:#}");
            return rejected("ledger unavailable");
        }
    }
    let (session, host_decision) = match daemon
        .claim_host_card(uid, request_id, payload_hash, &decision, answered_on)
        .await
    {
        Ok(claimed) => claimed,
        Err(reason) => return AnswerResult::Rejected { reason },
    };
    let claim = AnswerClaim {
        session_uid: uid.to_string(),
        session_id: session.name.clone(),
        request_id: request_id.to_string(),
        payload_hash: payload_hash.to_string(),
        decision: serde_json::to_string(&decision).unwrap_or_default(),
        started_at: protocol::time::now_rfc3339(),
    };
    if let Err(err) = daemon.db.claim_answer(claim).await {
        crate::log_error!("{uid}: could not claim the answer to {request_id}: {err:#}");
        daemon.unclaim_host_card(uid, request_id).await;
        return rejected("could not record that this answer is being applied; nothing was sent");
    }
    let uuid = answer_uuid(uid, request_id);
    let allows = crate::mail::allows(&decision);
    let outcome = AnswerOutcome {
        request_id: request_id.to_string(),
        session_id: session.name.clone(),
        decision,
        resolved_by: ResolvedBy::Phone,
        answered_on: Some(answered_on),
        applied_via: AnswerPath::HookReturn,
        resolved_at: protocol::time::now_rfc3339(),
        detail: None,
        indeterminate: false,
    };
    daemon.hold_host_answer(&uuid, outcome).await;
    let taken = daemon.await_host_send(uid, &uuid).await;
    let command = ToHost::Answer {
        uuid: uuid.clone(),
        tool_use_id: request_id.to_string(),
        decision: host_decision,
    };
    // A read card's messages are its run's next read's before the answer leaves, as the agent may read at once; only
    // an answer certainly not used takes them back.
    let queued = allows && daemon.allow_read_card(uid, request_id).await;
    if !daemon.send_to_host(uid, command).await {
        if queued {
            daemon.disallow_read_card(uid, request_id).await;
        }
        daemon.host_send_taken(&uuid, false).await;
        daemon.take_host_answer(&uuid).await;
        if let Err(err) = daemon
            .db
            .release_answer_claim(uid.to_string(), request_id.to_string())
            .await
        {
            crate::log_error!("{uid}: could not release the answer to {request_id}: {err:#}");
        }
        daemon.unclaim_host_card(uid, request_id).await;
        return rejected(
            "The computer is reconnecting to this session; nothing was sent. Try again in a \
             moment.",
        );
    }
    match tokio::time::timeout(SEND_WAIT, taken).await {
        Ok(Ok(true)) => match daemon
            .db
            .get_answer(uid.to_string(), request_id.to_string())
            .await
        {
            Ok(Some((_, outcome))) => AnswerResult::Applied { outcome },
            _ => rejected("Claude has the answer, but this computer could not read its record"),
        },
        Ok(Ok(false)) => {
            if queued {
                daemon.disallow_read_card(uid, request_id).await;
            }
            rejected("Claude was no longer asking, so the answer was not used.")
        }
        Ok(Err(_)) => rejected(&format!(
            "The computer lost the session before the answer was confirmed; it may or may not \
             have reached {}, and it will not be sent again.",
            agent_named(daemon, uid).await
        )),
        Err(_) => {
            daemon.host_send_taken(&uuid, false).await;
            rejected(&format!(
                "The session did not confirm the answer in time; it may or may not have reached \
                 {}, and it will not be sent again.",
                agent_named(daemon, uid).await
            ))
        }
    }
}

/// **Wake the hosted run `uid` for its mail** with `text`, the fixed nudge: the line goes to
/// its host through its attached link, and ccd files a `mail_nudge` notice for it, since a
/// replayed user line files nothing ([`protocol::sdk_map`]). Whether a link took it; a run
/// with no link attached (a host not reached) is not woken here.
pub(crate) async fn wake(daemon: &Daemon, uid: &str, text: &str) -> bool {
    let uuid = match protocol::uid::uuid_v4() {
        Ok(uuid) => uuid,
        Err(err) => {
            crate::log_error!("{uid}: could not name a mail wake: {err}");
            return false;
        }
    };
    let line = ToHost::Wake {
        uuid: uuid.clone(),
        text: text.to_string(),
    };
    if !daemon.send_to_host(uid, line).await {
        return false;
    }
    let notice = PendingEvent::new(
        &SessionKey::new(uid, uid),
        EventKind::Notification,
        serde_json::json!({
            "notification_type": protocol::event::notice::MAIL_NUDGE,
            "message": text,
        }),
        Source::Daemon,
    )
    .with_source_event_id(format!("wake:{uuid}"));
    if let Err(err) = daemon.ingest(notice).await {
        crate::log_error!("{uid}: could not record its mail wake: {err:#}");
    }
    true
}

/// The person's words `text`, sent as the message `uuid` (the start's or a later
/// send's), as the run's event, naming the `command` claude reads them as, if any
/// ([`sent_command`]). A Codex run's later sends file the same row.
pub(crate) fn person_row(
    uid: &str,
    uuid: &str,
    text: &str,
    request_id: Option<&str>,
    command: Option<&str>,
) -> PendingEvent {
    let mut payload = serde_json::json!({ "text": text });
    if let Some(request_id) = request_id {
        payload["request_id"] = request_id.into();
    }
    if let Some(command) = command {
        payload["command"] = command.into();
    }
    PendingEvent::new(
        &SessionKey::new(uid, uid),
        EventKind::UserMessage,
        payload,
        Source::Daemon,
    )
    .with_source_event_id(format!("say:{uuid}"))
}

/// The command `text` is to claude: its first word `/<name>` when `<name>` is one of the
/// run's commands as claude last reported them (`commands`, kept from the start's
/// initialize answer and each `commands_changed`), by its name or one of its `aliases`,
/// with or without an argument. It is named as typed, as claude's end of it names it:
/// `/cost`, an alias of `usage`, is `cost`. Any other text, one that merely starts with a
/// slash among it, is a message.
fn sent_command<'a>(text: &'a str, commands: &[serde_json::Value]) -> Option<&'a str> {
    let name = text.split_whitespace().next()?.strip_prefix('/')?;
    let is_name = |value: &serde_json::Value| value.as_str() == Some(name);
    commands
        .iter()
        .any(|command| {
            command.get("name").is_some_and(is_name)
                || command
                    .get("aliases")
                    .and_then(serde_json::Value::as_array)
                    .is_some_and(|aliases| aliases.iter().any(is_name))
        })
        .then_some(name)
}

/// The host's outcome for a message ccd sent it (`say`): the send it names, found by its
/// uuid among the run's claimed sends, is settled with the person's words filed when the
/// host took the message, or released when it refused it, in one transaction with the
/// cursor; then acknowledged, and whoever waits for it is told. A message taken is the
/// person's prompt to the mail wake rule: with no
/// turn running and unread mail waiting, the nudge follows it as a wake line ([`wake`]). An
/// outcome naming no claimed send is an answer's ([`apply_answer_outcome`]); a wake's own
/// outcome is one of those.
async fn apply_send_outcome(
    daemon: &Arc<Daemon>,
    uid: &str,
    host: ProcessIdentity,
    seq: u64,
    uuid: &str,
    status: OutcomeStatus,
    write: &mut OwnedWriteHalf,
) -> Result<(), String> {
    let taken = matches!(status, OutcomeStatus::Done);
    let sends = daemon
        .db
        .host_sends(uid.to_string())
        .await
        .map_err(|err| format!("{err:#}"))?;
    match sends
        .into_iter()
        .find(|(request_id, _)| send_uuid(uid, request_id) == uuid)
    {
        Some((request_id, text)) => {
            let row = if taken {
                let commands = daemon
                    .db
                    .hosted_commands(uid.to_string())
                    .await
                    .map_err(|err| format!("{err:#}"))?
                    .and_then(|kept| kept.commands)
                    .unwrap_or_default();
                let command = sent_command(&text, &commands);
                // An ACP run's turn is the message that starts it (the host runs it as `uuid`): with no other turn
                // running, the message starts its turn now, and its row names that turn from the moment it is filed,
                // so Stop has a turn before the agent's first line of it. A message that waits behind a running turn
                // names none: a Stop may drop it, and a turn it named would never end.
                let row = person_row(uid, uuid, &text, Some(&request_id), command);
                let acp = matches!(
                    daemon.db.get_session(uid.to_string()).await,
                    Ok(Some(ref session)) if session.agent.as_acp().is_some()
                );
                let starts_now = acp
                    && !daemon
                        .db
                        .acp_turn_running_except(uid.to_string(), uuid.to_string())
                        .await
                        .unwrap_or(true);
                Some(if starts_now {
                    row.with_turn_id(Some(uuid.to_string()))
                } else {
                    row
                })
            } else {
                None
            };
            match daemon
                .commit_host_send(uid, host, seq, &request_id, row)
                .await
            {
                Ok(true) => send(write, &ToHost::Ack { seq }).await?,
                Ok(false) => {
                    return Err(format!(
                        "message {seq} is not past the session's cursor for this host"
                    ))
                }
                Err(err) => return Err(format!("{err:#}")),
            }
            if taken {
                if let Some(nudge) = crate::mail::prompt_submitted(daemon, uid).await {
                    wake(daemon, uid, nudge).await;
                }
            }
        }
        None => apply_answer_outcome(daemon, uid, host, seq, uuid, taken, write).await?,
    }
    daemon.host_send_taken(uuid, taken).await;
    Ok(())
}

/// The host's outcome for a command, as an app's Stop reads it.
struct StopOutcome<'a> {
    seq: u64,
    uuid: &'a str,
    status: OutcomeStatus,
    /// The interrupt's receipt: the uuids of the person's messages claude cancelled.
    cancelled: Option<&'a [String]>,
    /// The stopped turn's `result.terminal_reason`.
    terminal_reason: Option<&'a str>,
}

/// The host's outcome for an app's Stop ccd sent it (`interrupt`), found by its uuid among
/// the run's `applying` interrupt claims: settled from the stopped turn's end ([`settle_stop`]),
/// and whoever waits for it is told. Each of the person's messages the receipt lists as
/// cancelled is marked not sent ([`not_sent`]), with the cursor, then the outcome is
/// acknowledged. A restart's replay finds its claim settled already by the startup sweep,
/// and marks the messages alone. `false` when the outcome is not a Stop's.
async fn apply_interrupt_outcome(
    daemon: &Daemon,
    uid: &str,
    host: ProcessIdentity,
    told: &StopOutcome<'_>,
    write: &mut OwnedWriteHalf,
) -> Result<bool, String> {
    let claims = daemon
        .db
        .unsettled_claims_for(crate::store::OPERATION_INTERRUPT, uid.to_string())
        .await
        .map_err(|err| format!("{err:#}"))?;
    let claim = claims
        .into_iter()
        .find(|claim| interrupt_uuid(uid, &claim.client_request_id) == told.uuid);
    if claim.is_none() && told.cancelled.is_none() && told.terminal_reason.is_none() {
        return Ok(false);
    }
    let report = match &claim {
        Some(claim) => Some(settle_stop(daemon, uid, claim, told).await),
        None => None,
    };
    let notices = not_sent(daemon, uid, told.cancelled.unwrap_or_default()).await?;
    match daemon
        .ingest_host_message(uid, host, told.seq, notices, RunNotes::default())
        .await
    {
        Ok(Some(_)) => {}
        Ok(None) => {
            return Err(format!(
                "message {} is not past the session's cursor for this host",
                told.seq
            ))
        }
        Err(err) => return Err(format!("{err:#}")),
    }
    send(write, &ToHost::Ack { seq: told.seq }).await?;
    daemon.host_stop_told(told.uuid, report).await;
    Ok(true)
}

/// What the host's outcome `told` makes of the app's Stop `claim`, as Codex's settle reads
/// its turn's end: a turn that ended aborted was stopped by it, any other end was the turn's
/// own; both are settled in the ledger. A refusal (the host was not running that turn) gives
/// the claim back, so the same ask is a first attempt again.
async fn settle_stop(
    daemon: &Daemon,
    uid: &str,
    claim: &MutationClaimRow,
    told: &StopOutcome<'_>,
) -> InterruptReport {
    use crate::codex_refusals as says;
    use crate::store::OPERATION_INTERRUPT;
    let request_id = claim.client_request_id.clone();
    if told.status == OutcomeStatus::Refused {
        if let Err(err) = daemon
            .db
            .release_mutation(OPERATION_INTERRUPT, uid.to_string(), request_id)
            .await
        {
            crate::log_error!("{uid}: could not give back the refused stop: {err:#}");
        }
        return InterruptReport::NotApplied(says::hosted_turn_not_running(
            agent_named(daemon, uid).await,
        ));
    }
    let reason = told.terminal_reason.unwrap_or("completed");
    // Claude's stopped turn ends `aborted_*`; an Antigravity prompt's, `cancelled` (ACP's word).
    let (outcome, report) = if reason.starts_with("aborted") || reason == "cancelled" {
        (
            crate::store::INTERRUPT_ABORTED,
            InterruptReport::Aborted {
                turn_id: claim.claimed.target_turn_id.clone().unwrap_or_default(),
            },
        )
    } else {
        (
            crate::store::INTERRUPT_TURN_ENDED,
            InterruptReport::NotApplied(says::interrupt_turn_ended_itself(reason)),
        )
    };
    let settled = daemon
        .db
        .settle_mutation(
            OPERATION_INTERRUPT,
            uid.to_string(),
            request_id,
            outcome.to_string(),
            protocol::time::now_rfc3339(),
        )
        .await;
    match settled {
        Ok(true) => report,
        Ok(false) => InterruptReport::Unknown(says::INTERRUPT_SETTLED_ELSEWHERE.into()),
        Err(err) => {
            crate::log_error!("{uid}: could not record what became of a stop: {err:#}");
            InterruptReport::Unknown(says::INTERRUPT_OUTCOME_UNRECORDED.into())
        }
    }
}

/// A `send_not_sent` notice for each of the run's messages whose uuid the interrupt's receipt
/// lists as `cancelled`, plus an internal `wake_not_sent` marker (`not_sent:<uuid>`) for any
/// queued mail wake dropped by Stop so `acp_turn_running` and `acp_quiet` never wedge on it.
/// Each notice's source event id is its uuid, so a replay files it once.
async fn not_sent(
    daemon: &Daemon,
    uid: &str,
    cancelled: &[String],
) -> Result<Vec<PendingEvent>, String> {
    if cancelled.is_empty() {
        return Ok(Vec::new());
    }
    let sends = daemon
        .db
        .send_request_ids(uid.to_string())
        .await
        .map_err(|err| format!("{err:#}"))?;
    let mut matched_sends = std::collections::HashSet::new();
    let mut events: Vec<PendingEvent> = sends
        .into_iter()
        .filter_map(|request_id| {
            let uuid = send_uuid(uid, &request_id);
            if cancelled.contains(&uuid) {
                matched_sends.insert(uuid.clone());
                Some(not_sent_notice(uid, &uuid, &request_id))
            } else {
                None
            }
        })
        .collect();
    if matched_sends.len() < cancelled.len() {
        let wakes = daemon
            .db
            .wake_uuids_since_end(uid.to_string())
            .await
            .map_err(|err| format!("{err:#}"))?;
        let mut seen_wakes = std::collections::HashSet::new();
        for wake_uuid in wakes {
            if !matched_sends.contains(&wake_uuid)
                && cancelled.contains(&wake_uuid)
                && seen_wakes.insert(wake_uuid.clone())
            {
                events.push(
                    PendingEvent::new(
                        &SessionKey::new(uid, uid),
                        EventKind::Other("wake_not_sent".into()),
                        serde_json::json!({ "reason": "stopped" }),
                        Source::Daemon,
                    )
                    .with_source_event_id(format!("not_sent:{wake_uuid}")),
                );
            }
        }
    }
    Ok(events)
}

/// The `send_not_sent` notice for the app's send `request_id`, the message `uuid`, which the
/// run's agent dropped when its turn was stopped. A Codex run's dropped message gets the same.
pub(crate) fn not_sent_notice(uid: &str, uuid: &str, request_id: &str) -> PendingEvent {
    PendingEvent::new(
        &SessionKey::new(uid, uid),
        EventKind::Notification,
        serde_json::json!({
            "notification_type": protocol::event::notice::SEND_NOT_SENT,
            "message": "Not sent: stopped",
            "request_id": request_id,
            "reason": "stopped",
        }),
        Source::Daemon,
    )
    .with_source_event_id(format!("not_sent:{uuid}"))
}

/// The host's outcome for an answer ccd sent it: the answer it names, found by its uuid
/// among the run's claimed answers, is recorded with its card closed when the host says
/// it reached claude (`taken`), or released, its card answerable again, when the host
/// refused it; in one transaction with the cursor, then acknowledged. The outcome this
/// daemon held for it is recorded; a restarted daemon records one from the claim, which
/// keeps no device. An outcome naming no claimed answer moves only the cursor.
async fn apply_answer_outcome(
    daemon: &Daemon,
    uid: &str,
    host: ProcessIdentity,
    seq: u64,
    uuid: &str,
    taken: bool,
    write: &mut OwnedWriteHalf,
) -> Result<(), String> {
    let claims = daemon
        .db
        .answer_claims_of(uid.to_string())
        .await
        .map_err(|err| format!("{err:#}"))?;
    let Some(claim) = claims
        .into_iter()
        .find(|claim| answer_uuid(uid, &claim.request_id) == uuid)
    else {
        return commit_and_ack(daemon, uid, host, seq, write).await;
    };
    let held = daemon.take_host_answer(uuid).await;
    let outcome = taken.then(|| {
        let outcome = held.unwrap_or_else(|| AnswerOutcome {
            request_id: claim.request_id.clone(),
            session_id: claim.session_id.clone(),
            decision: serde_json::from_str(&claim.decision).unwrap_or(AnswerDecision::Deny),
            resolved_by: ResolvedBy::Phone,
            answered_on: None,
            applied_via: AnswerPath::HookReturn,
            resolved_at: protocol::time::now_rfc3339(),
            detail: None,
            indeterminate: false,
        });
        (claim.payload_hash.clone(), outcome)
    });
    match daemon
        .commit_host_answer(uid, host, seq, &claim.request_id, outcome)
        .await
    {
        Ok(true) => {}
        Ok(false) => {
            return Err(format!(
                "message {seq} is not past the session's cursor for this host"
            ))
        }
        Err(err) => return Err(format!("{err:#}")),
    }
    if taken {
        daemon.answered_host_card(uid, &claim.request_id).await;
    } else {
        daemon.unclaim_host_card(uid, &claim.request_id).await;
    }
    send(write, &ToHost::Ack { seq }).await
}

/// H5's escalation for the run `uid`, sent `stop`: [`STOP_GRACE`] later, while it is still
/// `stopping`, its host's group is stopped by the ladder if the host still runs, and the
/// run then ends as a run whose host is gone ([`end_if_host_gone`]).
pub(crate) async fn escalate_stop(daemon: Arc<Daemon>, uid: String) {
    escalate_stop_after(daemon, uid, STOP_GRACE).await;
}

pub(crate) async fn escalate_stop_after(daemon: Arc<Daemon>, uid: String, grace: Duration) {
    tokio::time::sleep(grace).await;
    let watch = match daemon.db.watched_host(uid.clone()).await {
        Ok(Some(watch)) if watch.lifecycle == Lifecycle::Stopping => watch,
        Ok(_) => return,
        Err(err) => {
            crate::log_error!("{uid}: could not read its host to stop it: {err:#}");
            return;
        }
    };
    if liveness(&watch.host) == Liveness::Alive {
        match watch.boot {
            Some(boot) => {
                if let Ladder::Refused(why) = stop_group(watch.host, boot).await {
                    crate::log_info!("{uid}: its host did not stop; its group was not signalled: {why}");
                }
            }
            None => crate::log_info!(
                "{uid}: its host did not stop; no boot was recorded with it, so its group was not signalled"
            ),
        }
        // Give the kernel a short window to tear down a SIGKILL'd process so `end_if_host_gone`
        // observes `Liveness::Gone` immediately instead of waiting for the background watch sweep.
        let settle = Instant::now() + Duration::from_secs(1);
        while liveness(&watch.host) != Liveness::Gone && Instant::now() < settle {
            tokio::time::sleep(POLL).await;
        }
    }
    end_if_host_gone(&daemon, &uid).await;
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Started in Plan, the plan approved (Accept edits) and a later message edited: the run's kept start now says
    /// Accept edits, and an edit of the first message still goes back to Plan.
    #[tokio::test]
    async fn a_rewind_to_the_first_message_keeps_the_current_mode() {
        let rig = rig();
        let uid = protocol::uid::new().unwrap();
        let row = crate::store::SessionRow {
            session_uid: uid.clone(),
            session_id: uid.clone(),
            cwd: rig.root.display().to_string(),
            claude_session_id: Some("cs".into()),
            transcript_path: None,
            lifecycle: Lifecycle::Exited,
            created_at: "2026-12-02T00:00:00Z".into(),
            updated_at: "2026-12-02T00:00:00Z".into(),
            agent: AgentKind::Claude,
            codex_thread_id: None,
        };
        rig.daemon.store.begin_run(&row, &uid, None, None).unwrap();
        let key = SessionKey::new(&uid, &uid);
        let append = |kind: EventKind, payload: serde_json::Value, source: Source| {
            rig.daemon
                .store
                .append_event(&PendingEvent::new(&key, kind, payload, source))
                .unwrap()
                .unwrap()
                .seq
        };
        append(
            EventKind::UserMessage,
            serde_json::json!({"text": "plan it"}),
            Source::Daemon,
        );
        append(
            EventKind::SessionStart,
            serde_json::json!({"permissionMode": "plan", "model": "claude-opus-5-5"}),
            Source::Sdk,
        );
        append(
            EventKind::Other(protocol::facts::TRANSCRIPT_PERMISSION_MODE.into()),
            serde_json::json!({"permissionMode": "acceptEdits"}),
            Source::Transcript,
        );
        append(
            EventKind::UserMessage,
            serde_json::json!({"text": "build it"}),
            Source::Daemon,
        );
        let facts = rig
            .daemon
            .db
            .session_facts_before(uid.clone(), u64::MAX)
            .await
            .unwrap();
        assert_eq!(
            rewind_mode(
                facts.permission_mode.map(|fact| fact.value),
                Some("acceptEdits".into())
            )
            .as_deref(),
            Some("acceptEdits")
        );
    }

    #[test]
    fn a_rewind_keeps_a_confirmed_mode_including_bypass() {
        assert_eq!(
            rewind_mode(Some("bypassPermissions".into()), None).as_deref(),
            Some("bypassPermissions")
        );
        assert_eq!(
            rewind_mode(None, Some("plan".into())).as_deref(),
            Some("plan")
        );
        assert_eq!(
            rewind_mode(Some("acceptEdits".into()), Some("plan".into())).as_deref(),
            Some("acceptEdits")
        );
        assert_eq!(rewind_mode(None, None), None);
    }
    use crate::state::Endpoint;
    use crate::store::Store;
    use std::os::unix::fs::PermissionsExt;
    use tokio::net::UnixListener;

    /// A state folder of its own, short and under `/tmp` so `runs/<uid>/host.sock` fits
    /// `sun_path`, with a daemon on a store in it. Removed when dropped.
    struct Rig {
        root: PathBuf,
        daemon: Arc<Daemon>,
        /// What a start gives its host: a home of the rig's own and the system shell.
        environment: HashMap<OsString, OsString>,
        /// The account for a test start.
        account: Option<crate::accounts::AccountEnv>,
    }

    impl Drop for Rig {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.root);
        }
    }

    fn rig() -> Rig {
        rig_sending(Arc::new(crate::apns::LoggingPushSender::new()))
    }

    /// A rig whose daemon's pushes go to `push`.
    fn rig_sending(push: Arc<dyn crate::apns::PushSender>) -> Rig {
        let uid = protocol::uid::new().unwrap();
        let root = PathBuf::from(format!("/tmp/cch2.{}", &uid[16..]));
        std::fs::create_dir(&root).unwrap();
        std::fs::create_dir(root.join("home")).unwrap();
        let daemon = daemon_sending(&root, Config::default(), push);
        let row = daemon.store.fixture_account("claude");
        let account = crate::accounts::AccountEnv::for_account(&root, &row).unwrap();
        daemon.store.fixture_account("antigravity");
        let environment = HashMap::from([
            (OsString::from("HOME"), root.join("home").into_os_string()),
            (OsString::from("SHELL"), OsString::from("/bin/sh")),
            (OsString::from("PATH"), OsString::from("/usr/bin:/bin")),
        ]);
        Rig {
            root,
            daemon,
            environment,
            account,
        }
    }

    /// A daemon on the store in `root`, as a restarted ccd opens it again.
    fn daemon_on(root: &Path) -> Arc<Daemon> {
        daemon_with(root, Config::default())
    }

    /// A daemon that relaunches, as a ccd's does: its claude `claude`, which a start's checks
    /// ask, its agent host `host`, and its runs in `root`, whose `codeconnect` the mail server
    /// is named by.
    fn relauncher(root: &Path, claude: &Path, host: &Path) -> Arc<Daemon> {
        let daemon = daemon_with(
            root,
            Config {
                claude_bin: Some(claude.display().to_string()),
                agent_host_bin: Some(host.display().to_string()),
                ..Default::default()
            },
        );
        daemon
            .relaunch_from
            .set((root.to_path_buf(), Ok(root.join("codeconnect"))))
            .unwrap();
        daemon
    }

    fn daemon_with(root: &Path, config: Config) -> Arc<Daemon> {
        daemon_sending(
            root,
            config,
            Arc::new(crate::apns::LoggingPushSender::new()),
        )
    }

    fn daemon_sending(
        root: &Path,
        config: Config,
        push: Arc<dyn crate::apns::PushSender>,
    ) -> Arc<Daemon> {
        let store = Store::open(&root.join("events.db")).unwrap();
        Daemon::new(
            config,
            Arc::new(store),
            push,
            Endpoint {
                host: "test.ts.net".into(),
                port: 8787,
                tls: false,
            },
        )
    }

    /// A stand-in host: it writes `host.json` with `version` and `pid` (its own when
    /// `None`) into the run's folder, then waits, so the test can play the host's side
    /// of the socket.
    fn stub_host(rig: &Rig, version: u32, pid: Option<i32>) -> PathBuf {
        let path = rig.root.join("stub-host");
        let pid = pid.map_or("$$".to_string(), |pid| pid.to_string());
        std::fs::write(
            &path,
            format!(
                "#!/bin/sh\necho $$ > \"$1/stub.pid\"\nprintf '{{\"protocol_version\":{version},\"host_pid\":%s}}' \
                 \"{pid}\" > \"$1/host.json\"\nexec sleep 20\n"
            ),
        )
        .unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        path
    }

    /// [`stub_host`] whose process group also holds a child it started, its pid in
    /// `child.pid` in the run's folder, as claude is held in the real host's group. The child
    /// ignores SIGTERM, so only the ladder's SIGKILL ends it.
    fn stub_host_with_child(rig: &Rig) -> PathBuf {
        let path = rig.root.join("stub-host-with-child");
        std::fs::write(
            &path,
            format!(
                "#!/bin/sh\necho $$ > \"$1/stub.pid\"\n(trap '' TERM; exec sleep 60) &\necho $! > \"$1/child.pid\"\n\
                 printf '{{\"protocol_version\":{HOST_PROTOCOL_VERSION},\"host_pid\":%s}}' \"$$\" > \
                 \"$1/host.json\"\nexec sleep 20\n"
            ),
        )
        .unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        path
    }

    /// The pid a stand-in wrote into `dir/name`.
    fn pid_in(dir: &Path, name: &str) -> i32 {
        std::fs::read_to_string(dir.join(name))
            .unwrap()
            .trim()
            .parse()
            .unwrap()
    }

    /// Whether `pid` is a running process: neither gone nor a zombie.
    fn running(pid: i32) -> bool {
        // SAFETY: kill(2) with signal 0 only asks whether the process exists.
        let exists = unsafe { libc::kill(pid, 0) } == 0;
        exists && protocol::proc_identity::is_zombie(pid) != Some(true)
    }

    fn run<'a>(rig: &'a Rig, request_id: &'a str, cwd: &'a str, host_bin: &'a Path) -> Run<'a> {
        Run {
            agent: AgentKind::Claude,
            root: &rig.root,
            request_id,
            cwd,
            prompt: "fix the tests",
            model: Some("default"),
            worktree: None,
            trust: Trust::NotTrusted,
            claude_path: "/nonexistent/claude",
            host_bin,
            codeconnect: Path::new("/nonexistent/codeconnect"),
            environment: &rig.environment,
            account: rig.account.as_ref(),
            attachments: crate::uploads::Pending::default(),
            starts: true,
            permission_mode: None,
            effort: None,
        }
    }

    fn runs(rig: &Rig) -> Vec<PathBuf> {
        match std::fs::read_dir(rig.root.join("runs")) {
            Ok(entries) => entries.map(|entry| entry.unwrap().path()).collect(),
            Err(_) => Vec::new(),
        }
    }

    fn mode(path: &Path) -> u32 {
        std::fs::metadata(path).unwrap().permissions().mode() & 0o777
    }

    /// How long a test waits for ccd to connect to the host it plays: a bound on a test that would otherwise hang,
    /// not a time the test measures, so long enough for a loaded machine.
    const HOST_WAIT: Duration = Duration::from_secs(60);

    /// The test's side of the run's socket: it waits for the start to write host.json,
    /// listens where the host would, and takes ccd's connection.
    async fn play_host(dir: &Path) -> (Lines<BufReader<OwnedReadHalf>>, OwnedWriteHalf, HostFile) {
        let record = loop {
            if let Some(record) = read_host_file(&dir.join("host.json")) {
                break record;
            }
            tokio::time::sleep(POLL).await;
        };
        let listener = UnixListener::bind(dir.join("host.sock")).unwrap();
        let (stream, _) = tokio::time::timeout(HOST_WAIT, listener.accept())
            .await
            .expect("ccd connected")
            .unwrap();
        let (read, write) = stream.into_split();
        (BufReader::new(read).lines(), write, record)
    }

    async fn next(lines: &mut Lines<BufReader<OwnedReadHalf>>) -> Option<ToHost> {
        tokio::time::timeout(Duration::from_secs(5), lines.next_line())
            .await
            .ok()?
            .ok()?
            .map(|line| serde_json::from_str(&line).unwrap())
    }

    async fn say(write: &mut OwnedWriteHalf, message: serde_json::Value) {
        write
            .write_all(format!("{message}\n").as_bytes())
            .await
            .unwrap();
    }

    /// Stop the stand-in host in `dir` by the pid it recorded for itself.
    fn stop(dir: &Path) {
        let pid: i32 = std::fs::read_to_string(dir.join("stub.pid"))
            .unwrap()
            .trim()
            .parse()
            .unwrap();
        // SAFETY: a plain kill(2) of the stand-in host this test started, by its pid.
        unsafe { libc::kill(pid, libc::SIGTERM) };
    }

    fn cursor(rig: &Rig, uid: &str) -> i64 {
        rusqlite::Connection::open(rig.root.join("events.db"))
            .unwrap()
            .query_row(
                "SELECT cursor FROM run_hosts WHERE session_uid = ?1",
                [uid],
                |row| row.get(0),
            )
            .unwrap()
    }

    /// The run's folder once the start has spawned its stand-in host, which has written
    /// host.json there: the one no test plays yet (no host.sock), so a second run in the rig
    /// finds its own.
    async fn spawned_dir(rig: &Rig) -> PathBuf {
        loop {
            if let Some(dir) = runs(rig)
                .into_iter()
                .find(|dir| dir.join("host.json").exists() && !dir.join("host.sock").exists())
            {
                return dir;
            }
            tokio::time::sleep(POLL).await;
        }
    }

    /// The host's side of a start, up to and including `start`: ccd's attach, the first
    /// state and its ack, then the `start` line.
    struct Played {
        dir: PathBuf,
        uid: String,
        lines: Lines<BufReader<OwnedReadHalf>>,
        write: OwnedWriteHalf,
        record: HostFile,
        start: ToHost,
    }

    impl Played {
        fn start_uuid(&self) -> String {
            match &self.start {
                ToHost::Start { uuid, .. } => uuid.clone(),
                other => panic!("not a start: {other:?}"),
            }
        }
    }

    async fn play_to_start(rig: &Rig) -> Played {
        let dir = spawned_dir(rig).await;
        let uid = dir.file_name().unwrap().to_str().unwrap().to_string();
        let (mut lines, mut write, record) = play_host(&dir).await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 0 }));
        say(
            &mut write,
            serde_json::json!({"type": "state", "seq": 1, "pending": []}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 1 }));
        let start = next(&mut lines).await.expect("ccd sent start");
        Played {
            dir,
            uid,
            lines,
            write,
            record,
            start,
        }
    }

    /// An initialize answer as the host sends it in a done outcome.
    fn initialize_answer() -> serde_json::Value {
        serde_json::json!({
            "commands": [{"name": "compact"}],
            "models": [
                {"value": "default", "resolvedModel": "claude-opus-5-5", "displayName": "Default (recommended)",
                 "description": "Use the default model (currently Opus 5.5) · $4/$20 per Mtok", "supportsEffort": true,
                 "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"]},
                {"value": "sonnet", "resolvedModel": "claude-sonnet-5-5", "displayName": "Sonnet",
                 "description": "Sonnet 5.5 · Efficient for routine tasks · $2/$10 per Mtok", "supportsEffort": true,
                 "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"]}
            ],
            "account": {"api_provider": "firstParty"},
            "claude_code_version": "2.1.322"
        })
    }

    /// What the store holds for run `uid`: its lifecycle and the initialize answer kept.
    fn kept(rig: &Rig, uid: &str) -> (String, Option<serde_json::Value>) {
        rusqlite::Connection::open(rig.root.join("events.db"))
            .unwrap()
            .query_row(
                "SELECT s.lifecycle, h.initialize
                   FROM run_hosts AS h JOIN all_sessions AS s USING(session_uid)
                  WHERE session_uid = ?1",
                [uid],
                |row| {
                    let initialize: Option<String> = row.get(1)?;
                    Ok((
                        row.get(0)?,
                        initialize.map(|json| serde_json::from_str(&json).unwrap()),
                    ))
                },
            )
            .unwrap()
    }

    fn started_uid(result: &StartSessionResult) -> String {
        match result {
            StartSessionResult::Started { session_uid, .. } => session_uid.clone(),
            other => panic!("not started: {other:?}"),
        }
    }

    /// H1: the row is written before the host is spawned, so a ccd that died while its
    /// host starts finds the run when it starts again (H8) instead of a host nobody
    /// knows about. A write lock held from a second connection makes the row's insert
    /// wait (the store's busy timeout): while it is held, the host must not start.
    #[tokio::test]
    async fn the_row_is_there_while_the_host_starts() {
        let rig = rig();
        // A host that says it is up, then ends without writing host.json.
        let host = rig.root.join("slow-host");
        std::fs::write(&host, "#!/bin/sh\ntouch \"$1/started\"\nexec sleep 1\n").unwrap();
        std::fs::set_permissions(&host, std::fs::Permissions::from_mode(0o755)).unwrap();
        let cwd = rig.root.to_str().unwrap().to_string();
        let lock = rusqlite::Connection::open(rig.root.join("events.db")).unwrap();
        lock.execute_batch("BEGIN IMMEDIATE").unwrap();
        let started = || runs(&rig).iter().any(|dir| dir.join("started").exists());
        let (result, (started_under_lock, seen)) =
            tokio::join!(start(&rig.daemon, run(&rig, "req-1", &cwd, &host)), async {
                tokio::time::sleep(Duration::from_millis(1500)).await;
                let started_under_lock = started();
                lock.execute_batch("ROLLBACK").unwrap();
                while !started() {
                    tokio::time::sleep(POLL).await;
                }
                let seen = rig
                    .daemon
                    .db
                    .hosted_run_for_request("req-1".into())
                    .await
                    .unwrap()
                    .map(|run| run.lifecycle);
                (started_under_lock, seen)
            });
        assert!(
            !started_under_lock,
            "the host started before its row could be written"
        );
        assert_eq!(seen, Some(Lifecycle::Starting));
        assert!(
            matches!(result, StartSessionResult::Failed { .. }),
            "{result:?}"
        );
    }

    /// A start whose spawn cannot even begin (its folder is gone) leaves its row, failed,
    /// with its request id, and its folder private: 0700, with a 0600 log.
    #[tokio::test]
    async fn a_start_whose_spawn_fails_leaves_its_row_failed_and_its_folder_private() {
        let rig = rig();
        let missing = rig.root.join("gone");
        let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
        let result = start(
            &rig.daemon,
            run(&rig, "req-1", missing.to_str().unwrap(), &host),
        )
        .await;
        assert!(
            matches!(&result, StartSessionResult::Failed { detail, .. } if detail.contains("login shell")),
            "{result:?}"
        );
        let found = rig
            .daemon
            .db
            .hosted_run_for_request("req-1".into())
            .await
            .unwrap()
            .expect("the row is there");
        assert_eq!(found.lifecycle, Lifecycle::Failed);
        let dirs = runs(&rig);
        assert_eq!(dirs.len(), 1, "{dirs:?}");
        assert_eq!(dirs[0].file_name().unwrap(), found.session_uid.as_str());
        assert_eq!(mode(&rig.root.join("runs")), 0o700);
        assert_eq!(mode(&dirs[0]), 0o700);
        assert_eq!(mode(&dirs[0].join("host.log")), 0o600);
    }

    /// H1: a repeated request id, after the first finished and after a restart, gets
    /// the first run and starts nothing; so does one that overlaps the first.
    #[tokio::test]
    async fn a_repeated_start_gets_the_first_run_and_starts_nothing() {
        let rig = rig();
        let missing = rig.root.join("gone");
        let missing = missing.to_str().unwrap();
        let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
        let first = start(&rig.daemon, run(&rig, "req-1", missing, &host)).await;
        let again = start(&rig.daemon, run(&rig, "req-1", missing, &host)).await;
        let restarted = daemon_on(&rig.root);
        let after_restart = start(&restarted, run(&rig, "req-1", missing, &host)).await;
        let did_not_start = failed("did not start".into());
        assert!(
            matches!(first, StartSessionResult::Failed { .. }),
            "{first:?}"
        );
        assert_eq!(again, did_not_start);
        assert_eq!(after_restart, did_not_start);
        assert_eq!(runs(&rig).len(), 1);

        // Overlapping: the second asks while the first is still bringing its host up, and
        // gets the first start's own answer when it comes, here a refusal, rather than
        // "started" for a run that is about to fail.
        let cwd = rig.root.to_str().unwrap();
        let refused = stub_host(&rig, 999, None);
        let (one, two) = tokio::join!(
            rig.daemon.starts.once(
                "req-2",
                start(&rig.daemon, run(&rig, "req-2", cwd, &refused))
            ),
            rig.daemon.starts.once(
                "req-2",
                start(&rig.daemon, run(&rig, "req-2", cwd, &refused))
            ),
        );
        assert!(
            matches!(&one, StartSessionResult::Failed { detail, .. } if detail.contains("version 999")),
            "{one:?}"
        );
        assert_eq!(
            one, two,
            "the repeat waited for the first start's own answer"
        );
        let dirs = runs(&rig);
        assert_eq!(dirs.len(), 2);
        for dir in dirs.iter().filter(|dir| dir.join("stub.pid").exists()) {
            stop(dir);
        }
    }

    /// The handshake against a stand-in host: the pid ccd spawned, its kernel birth,
    /// the first state committed before its ack, `start` with the run's options, its
    /// done outcome committed (the run `live`, its initialize answer kept) before its
    /// ack and before the answer, and the run's link attached until the connection ends.
    #[tokio::test]
    async fn a_new_host_is_admitted_attached_and_started() {
        let rig = rig();
        let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
        let cwd = rig.root.to_str().unwrap().to_string();
        let daemon = Arc::clone(&rig.daemon);
        let (result, played) = tokio::join!(
            start(
                &daemon,
                Run {
                    agent: AgentKind::Claude,
                    worktree: Some("feature-x"),
                    trust: Trust::Trusted,
                    ..run(&rig, "req-1", &cwd, &host)
                }
            ),
            async {
                let mut played = play_to_start(&rig).await;
                let uuid = played.start_uuid();
                say(
                    &mut played.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                                       "status": "done", "initialize": initialize_answer()}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
                // By the ack, the run is live with its answer kept. (That nothing is
                // acknowledged before its commit is a_start_with_no_committed_outcome's.)
                assert_eq!(
                    kept(&rig, &played.uid),
                    ("live".to_string(), Some(initialize_answer()))
                );
                played
            }
        );
        let Played {
            dir,
            uid,
            mut lines,
            mut write,
            record,
            start,
        } = played;
        assert_eq!(started_uid(&result), uid);
        // A start in a new worktree does not know its folder until claude reports it.
        assert!(
            matches!(&result, StartSessionResult::Started { cwd: None, .. }),
            "{result:?}"
        );
        assert_eq!(cursor(&rig, &uid), 2);
        match start {
            ToHost::Start {
                uuid,
                options,
                prompt,
            } => {
                assert_eq!(uuid.len(), 36);
                assert_eq!(prompt, "fix the tests");
                assert_eq!(options.cwd, cwd);
                assert_eq!(options.claude_path, "/nonexistent/claude");
                assert_eq!(options.permission_mode, None, "the app chose no mode");
                assert_eq!(options.worktree.as_deref(), Some("feature-x"));
                assert_eq!(options.trust, Trust::Trusted, "the start's answer");
                assert_eq!(options.model, None, "Claude Code's own default is no model");
                assert_eq!(
                    options.mail.args[..3],
                    ["mcp", "--session-uid", uid.as_str()]
                );
            }
            other => panic!("no start: {other:?}"),
        }
        // The host is a session leader of its own, so it outlives this ccd.
        // SAFETY: getsid(2) reads one process's session id.
        assert_eq!(unsafe { libc::getsid(record.host_pid) }, record.host_pid);
        let link = || async {
            daemon
                .sessions()
                .await
                .unwrap()
                .into_iter()
                .find(|session| session.session_uid == uid)
                .map(|session| session.link)
        };
        assert_eq!(link().await, Some(protocol::event::Link::Attached));

        // The host sends a line this daemon cannot read, then a state: neither is
        // acknowledged and the cursor stays, so the host keeps both.
        say(
            &mut write,
            serde_json::json!({"type": "unknown_to_this_daemon", "seq": 3}),
        )
        .await;
        say(
            &mut write,
            serde_json::json!({"type": "state", "seq": 4, "pending": []}),
        )
        .await;
        assert_eq!(next(&mut lines).await, None);
        assert_eq!(cursor(&rig, &uid), 2);
        let detached = async {
            while link().await != Some(protocol::event::Link::Detached) {
                tokio::time::sleep(POLL).await;
            }
        };
        tokio::time::timeout(Duration::from_secs(5), detached)
            .await
            .expect("the link reads detached once its connection ends");
        stop(&dir);
    }

    /// What an Antigravity host's start outcome carries (acp.ts `menus`): agy's model families, each with its efforts,
    /// and its modes.
    fn agy_menus() -> serde_json::Value {
        serde_json::json!({"commands": [], "account": {},
            "models": [
                {"value": "gemini-4-neon", "displayName": "Gemini 4 Neon",
                 "supportedEffortLevels": ["high", "xhigh", "medium", "low"]},
                {"value": "gemini-3.8-flash", "displayName": "Gemini 3.8 Flash",
                 "supportedEffortLevels": ["high", "medium", "low"]}
            ],
            "modes": [{"value": "default", "label": "Default"}, {"value": "accept-edits", "label": "Accept edits"},
                      {"value": "auto", "label": "Auto"}, {"value": "plan", "label": "Plan"}]})
    }

    /// agy's settings line (`acp`, message `seq`): its session's opening reply, naming the current values.
    fn agy_settings(seq: u64, model: &str, effort: &str, mode: &str) -> serde_json::Value {
        let option = |id: &str, value: &str| serde_json::json!({"id": id, "category": id, "currentValue": value});
        serde_json::json!({"type": "acp", "seq": seq, "message": {"jsonrpc": "2.0", "id": 2, "result": {
            "sessionId": "sess-7", "configOptions": [option("model", model), option("thought_level", effort),
                                                      option("mode", mode)]}}})
    }

    /// A live Antigravity run on a stand-in host: its uid, and the host's side, its start's
    /// outcome `done` (message 2, with agy's menus) acknowledged.
    async fn antigravity_run(rig: &Rig) -> (String, Played) {
        acp_run(rig, AgentKind::ANTIGRAVITY).await
    }

    /// As [`antigravity_run`], for any ACP agent: the stand-in host answers with agy's menus.
    async fn acp_run(rig: &Rig, agent: AgentKind) -> (String, Played) {
        acp_run_with_menus(rig, agent, agy_menus()).await
    }

    /// As [`acp_run`], the stand-in host answering with `menus` (its start's `initialize`).
    async fn acp_run_with_menus(
        rig: &Rig,
        agent: AgentKind,
        menus: serde_json::Value,
    ) -> (String, Played) {
        let host = stub_host(rig, HOST_PROTOCOL_VERSION, None);
        let cwd = rig.root.to_str().unwrap().to_string();
        let daemon = Arc::clone(&rig.daemon);
        let account =
            crate::accounts::AccountEnv::active(&rig.daemon.store, &rig.root, &agent).unwrap();
        let (result, played) = tokio::join!(
            start(
                &daemon,
                Run {
                    agent,
                    account: account.as_ref(),
                    claude_path: "/nonexistent/agy",
                    ..run(rig, "req-agy", &cwd, &host)
                }
            ),
            async {
                let mut played = play_to_start(rig).await;
                let uuid = played.start_uuid();
                say(
                    &mut played.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid, "status": "done",
                                       "initialize": menus}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
                played
            }
        );
        (started_uid(&result), played)
    }

    /// **A run started on an Antigravity account runs agy in that account's folder, and records the account** (306
    /// G2): the account's folder is ccd's (`accounts/antigravity/<id>`), given to the host as
    /// `GEMINI_HOME`, which the host gives agy as its `--gemini-dir`.
    #[tokio::test]
    async fn a_run_on_an_antigravity_account_runs_in_its_folder_and_records_it() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = rig();
        let host = rig.root.join("stub-host");
        std::fs::write(
            &host,
            format!(
                "#!/bin/sh\nprintf '%s\\n' \"${{GEMINI_HOME-unset}}\" > \"$1/folder\"\n\
                 echo $$ > \"$1/stub.pid\"\nprintf '{{\"protocol_version\":{HOST_PROTOCOL_VERSION},\"host_pid\":%s}}' \
                 \"$$\" > \"$1/host.json\"\nexec sleep 20\n"
            ),
        )
        .unwrap();
        std::fs::set_permissions(&host, std::fs::Permissions::from_mode(0o755)).unwrap();
        let b = rig.daemon.store.add_account("antigravity", "B").unwrap();
        rig.account = crate::accounts::AccountEnv::for_account(&rig.root, &b).unwrap();
        assert!(rig.account.is_some(), "an Antigravity account has a folder");
        let cwd = rig.root.to_str().unwrap().to_string();
        let daemon = Arc::clone(&rig.daemon);
        let (result, played) = tokio::join!(
            start(
                &daemon,
                Run {
                    agent: AgentKind::ANTIGRAVITY,
                    claude_path: "/nonexistent/agy",
                    ..run(&rig, "req-agy", &cwd, &host)
                }
            ),
            async {
                let mut played = play_to_start(&rig).await;
                let uuid = played.start_uuid();
                say(
                    &mut played.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid, "status": "done",
                                       "initialize": agy_menus()}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
                played
            }
        );
        let uid = started_uid(&result);
        let folder = rig.root.join("accounts").join("antigravity").join(&b.id);
        assert_eq!(
            std::fs::read_to_string(played.dir.join("folder"))
                .unwrap()
                .trim_end(),
            folder.to_str().unwrap()
        );
        assert_eq!(rig.daemon.store.run_account(&uid).unwrap(), Some(b));
        stop(&played.dir);
    }

    #[tokio::test]
    async fn an_antigravity_runs_switched_end_names_its_own_agents_account() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = rig();
        on_a_with_b(&mut rig);
        let (uid, mut played) = antigravity_run(&rig).await;
        rig.daemon
            .store
            .set_switch_state(&uid, Some(Store::SWITCH_MOVED))
            .unwrap();
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 3, "code": 0}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        let ends: Vec<_> = stored(&rig, &uid)
            .into_iter()
            .filter(|event| event["kind"] == "session_end")
            .map(|event| event["payload"].clone())
            .collect();
        assert_eq!(ends.len(), 1, "{ends:?}");
        assert_eq!(
            ends[0]["switched_to"],
            serde_json::json!({"account_id": "fixture-antigravity", "label": "Personal"}),
            "{ends:?}"
        );
        stop(&played.dir);
    }

    /// **An Antigravity run's settings are agy's own** (S1): a live run's menus are its model families with their
    /// efforts and its four modes and Full Access, Auto and Full Access asking for a confirmation; its model, effort and mode are what agy's settings
    /// lines name, the model marked chosen. A change is checked against those menus: a mode of agy's reaches the
    /// host and applies; Claude's Full Access and a model agy does not offer are refused, naming Antigravity.
    /// Once the run has ended its model is named by its family's name.
    #[tokio::test]
    async fn an_antigravity_runs_settings_are_agys_own() {
        let rig = rig();
        let (uid, mut played) = antigravity_run(&rig).await;
        say(
            &mut played.write,
            agy_settings(3, "gemini-4-neon", "high", "default"),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        let now = summary(&rig.daemon, &uid).await;
        let model = |value: &str, label: &str, efforts: &[&str]| MenuModel {
            value: value.into(),
            label: label.into(),
            detail: None,
            resolved_model: None,
            default_effort: None,
            efforts: efforts.iter().map(|effort| effort.to_string()).collect(),
        };
        assert_eq!(
            now.menus,
            Some(RunMenus {
                models: vec![
                    model(
                        "gemini-4-neon",
                        "Gemini 4 Neon",
                        &["high", "xhigh", "medium", "low"]
                    ),
                    model(
                        "gemini-3.8-flash",
                        "Gemini 3.8 Flash",
                        &["high", "medium", "low"]
                    ),
                ],
                modes: [
                    ("default", "Default"),
                    ("accept-edits", "Accept edits"),
                    ("auto", "Auto"),
                    ("plan", "Plan"),
                    ("full-access", "Full Access")
                ]
                .map(|(value, label)| MenuMode {
                    value: value.into(),
                    label: label.into(),
                    // `auto` approves on its own what its review clears, and Full Access answers every request itself:
                    // choosing either is confirmed.
                    confirm: value == "auto" || value == "full-access",
                })
                .to_vec(),
                selected_model: Some("gemini-4-neon".into()),
            })
        );
        let value = |fact: Option<protocol::event::Fact>| fact.map(|fact| fact.value);
        assert_eq!(
            (
                value(now.model),
                value(now.effort),
                value(now.permission_mode)
            ),
            (
                Some("gemini-4-neon".into()),
                Some("high".into()),
                Some("default".into())
            )
        );
        let (applied, line) = tokio::join!(
            rig.daemon.set_setting(
                &uid,
                Setting::Mode {
                    mode: "accept-edits".into(),
                    confirmed: false
                }
            ),
            host_answers_setting(&mut played, 4, "done", None)
        );
        assert_eq!(
            line,
            ToHost::SetMode {
                uuid: String::new(),
                mode: "accept-edits".into()
            }
        );
        assert!(
            matches!(applied, SettingResult::Applied { .. }),
            "{applied:?}"
        );
        for (setting, reason) in [
            (
                Setting::Mode {
                    mode: "bypassPermissions".into(),
                    confirmed: true,
                },
                "That permission mode isn’t offered in this session; nothing was changed.",
            ),
            (
                set_model(Some("sonnet"), None),
                "Antigravity doesn’t offer that model in this session; nothing was changed.",
            ),
            (
                set_model(None, Some("max")),
                "Antigravity doesn’t offer that effort in this session; nothing was changed.",
            ),
        ] {
            assert_eq!(refusal(rig.daemon.set_setting(&uid, setting).await), reason);
        }
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 5, "code": 0}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
        let ended = async {
            loop {
                let ended = summary(&rig.daemon, &uid).await;
                if ended.menus.is_none() {
                    break ended;
                }
                tokio::time::sleep(POLL).await;
            }
        };
        let ended = tokio::time::timeout(Duration::from_secs(5), ended)
            .await
            .expect("the run ends");
        assert_eq!(ended.model_label.as_deref(), Some("Gemini 4 Neon"));
        stop(&played.dir);
    }

    /// **A mode change to an Antigravity run is answered `next_turn` while its turn runs and `now` between turns**:
    /// agy keeps the running turn's old mode (measured: the commands left in that turn still asked after agy
    /// took `set_mode`), so the answer says "no later than your next message", as Codex's does.
    #[tokio::test]
    async fn a_mode_change_to_an_antigravity_run_applies_from_its_next_turn_while_one_runs() {
        let rig = rig();
        let (uid, mut played) = antigravity_run(&rig).await;
        let turn = played.start_uuid();
        say(
            &mut played.write,
            agy_settings(3, "gemini-4-neon", "high", "default"),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        let mode = |mode: &str| Setting::Mode {
            mode: mode.into(),
            confirmed: false,
        };
        let (during, _) = tokio::join!(
            rig.daemon.set_setting(&uid, mode("accept-edits")),
            host_answers_setting(&mut played, 4, "done", None)
        );
        assert_eq!(
            during,
            SettingResult::Applied {
                applies: Applies::NextTurn
            }
        );
        say(
            &mut played.write,
            serde_json::json!({"type": "acp", "seq": 5, "turn": turn, "message": {
                "jsonrpc": "2.0", "id": 3, "result": {"stopReason": "end_turn"}}}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
        let (between, _) = tokio::join!(
            rig.daemon.set_setting(&uid, mode("plan")),
            host_answers_setting(&mut played, 6, "done", None)
        );
        assert_eq!(
            between,
            SettingResult::Applied {
                applies: Applies::Now
            }
        );
        stop(&played.dir);
    }

    /// **Full access is the host's, so a switch into it or out of it while a turn runs is answered `now`, unless the agent takes
    /// modes only between turns** (measured on the daemon on ccvm: Copilot, Oh My Pi, Antigravity, OpenCode and Qwen Code
    /// asked again for both actions of the turn after a switch out of full access answered `next_turn`). Hermes refuses a mode
    /// change mid-turn, so its host keeps answering until the turn ends: its way out is `next_turn`, as it was measured.
    /// An agent's own mode to another of its own is still `next_turn`.
    #[tokio::test]
    async fn a_switch_into_or_out_of_full_access_applies_now_but_where_the_agent_holds_it_to_the_turns_end(
    ) {
        let mode = |mode: &str| Setting::Mode {
            mode: mode.into(),
            confirmed: true,
        };
        for (agent, leaving) in [
            (AgentKind::ANTIGRAVITY, Applies::Now),
            (
                AgentKind::Acp(protocol::acp::AcpProvider::Hermes),
                Applies::NextTurn,
            ),
        ] {
            let rig = rig();
            let (uid, mut played) = acp_run(&rig, agent.clone()).await;
            say(
                &mut played.write,
                agy_settings(3, "gemini-4-neon", "high", "default"),
            )
            .await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
            let mut seq = 4;
            for (to, applies) in [
                ("full-access", Applies::Now),
                ("default", leaving),
                ("accept-edits", Applies::NextTurn),
            ] {
                let (result, _) = tokio::join!(
                    rig.daemon.set_setting(&uid, mode(to)),
                    host_answers_setting(&mut played, seq, "done", None)
                );
                assert_eq!(
                    result,
                    SettingResult::Applied { applies },
                    "{agent:?} to {to} while a turn runs"
                );
                // The host reports the mode the run is in, as `switched_to` does; an agent that holds the change to
                // the turn's end reports it then, so for it the run stays in full access.
                let held = agent != AgentKind::ANTIGRAVITY && to == "default";
                if !held {
                    say(
                        &mut played.write,
                        serde_json::json!({"type": "acp", "seq": seq + 1, "message": {"jsonrpc": "2.0",
                            "method": "session/update", "params": {"sessionId": "sess-7",
                            "update": {"sessionUpdate": "current_mode_update", "currentModeId": to}}}}),
                    )
                    .await;
                    assert_eq!(
                        next(&mut played.lines).await,
                        Some(ToHost::Ack { seq: seq + 1 })
                    );
                }
                seq += 2;
            }
            stop(&played.dir);
        }
    }

    /// **A model change to an Antigravity run is answered `next_turn` while its turn runs and `now` between turns**:
    /// the new model holds no later than the person's next message (some agents take it inside the running turn, a
    /// Hermes run says it applies from the next one), so the answer says "no later than your next message", as a mode
    /// change's does.
    #[tokio::test]
    async fn a_model_change_to_an_antigravity_run_applies_from_its_next_turn_while_one_runs() {
        let rig = rig();
        let (uid, mut played) = antigravity_run(&rig).await;
        let turn = played.start_uuid();
        say(
            &mut played.write,
            agy_settings(3, "gemini-4-neon", "high", "default"),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        let (during, _) = tokio::join!(
            rig.daemon
                .set_setting(&uid, set_model(Some("gemini-3.8-flash"), None)),
            host_answers_setting(&mut played, 4, "done", None)
        );
        assert_eq!(
            during,
            SettingResult::Applied {
                applies: Applies::NextTurn
            }
        );
        say(
            &mut played.write,
            serde_json::json!({"type": "acp", "seq": 5, "turn": turn, "message": {
                "jsonrpc": "2.0", "id": 3, "result": {"stopReason": "end_turn"}}}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
        let (between, _) = tokio::join!(
            rig.daemon
                .set_setting(&uid, set_model(Some("gemini-4-neon"), None)),
            host_answers_setting(&mut played, 6, "done", None)
        );
        assert_eq!(
            between,
            SettingResult::Applied {
                applies: Applies::Now
            }
        );
        stop(&played.dir);
    }

    /// An Antigravity run is a hosted run: its start names its agent and its agy, its row is
    /// Antigravity's, and its `acp` lines are its events. A run of the agent's chunks is
    /// joined into one reply and acknowledged only with it, at its last line, when the next
    /// line comes; the host keeps the chunks until then.
    #[tokio::test]
    async fn an_antigravity_runs_acp_lines_are_its_events_and_its_words_are_joined() {
        let rig = rig();
        let (uid, mut played) = antigravity_run(&rig).await;
        match &played.start {
            ToHost::Start { options, .. } => {
                assert_eq!(options.agent, AgentKind::ANTIGRAVITY);
                assert_eq!(options.claude_path, "/nonexistent/agy");
            }
            other => panic!("no start: {other:?}"),
        }
        let update = |seq: u64, update: serde_json::Value| {
            serde_json::json!({"type": "acp", "seq": seq, "message": {"jsonrpc": "2.0",
                "method": "session/update", "params": {"sessionId": "sess-1", "update": update}}})
        };
        let chunk = |seq: u64, text: &str| {
            update(
                seq,
                serde_json::json!({"sessionUpdate": "agent_message_chunk",
                                   "content": {"type": "text", "text": text}}),
            )
        };
        say(&mut played.write, chunk(3, "Hel")).await;
        say(&mut played.write, chunk(4, "lo.")).await;
        say(
            &mut played.write,
            update(
                5,
                serde_json::json!({"sessionUpdate": "tool_call", "toolCallId": "call_1",
                                   "title": "cat NOTE.txt", "kind": "read", "status": "pending",
                                   "rawInput": {"command": "cat NOTE.txt"}}),
            ),
        )
        .await;
        // The chunks are acknowledged together, with the reply they make, only now.
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 4 }));
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
        say(
            &mut played.write,
            serde_json::json!({"type": "acp", "seq": 6, "message": {"jsonrpc": "2.0", "id": 3,
                               "result": {"stopReason": "end_turn"}}}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 6 }));
        assert_eq!(cursor(&rig, &uid), 6);
        let conn = rusqlite::Connection::open(rig.root.join("events.db")).unwrap();
        let agent: String = conn
            .query_row(
                "SELECT agent FROM sessions WHERE session_uid = ?1",
                [&uid],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(agent, "antigravity");
        let filed: Vec<(String, String, String)> = conn
            .prepare(
                "SELECT kind, source, payload FROM events WHERE session_uid = ?1 AND source = 'acp'
                  ORDER BY seq",
            )
            .unwrap()
            .query_map([&uid], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))
            .unwrap()
            .map(Result::unwrap)
            .collect();
        let kinds: Vec<&str> = filed.iter().map(|(kind, _, _)| kind.as_str()).collect();
        assert_eq!(kinds, ["agent_message", "tool_call", "turn_complete"]);
        let reply: serde_json::Value = serde_json::from_str(&filed[0].2).unwrap();
        assert_eq!(reply, serde_json::json!({"text": "Hello."}));
        stop(&played.dir);
    }

    /// **An Antigravity turn's context is filed once, at its end** (row 11): agy reports its context in use and its
    /// window several times a turn (`usage_update`); the turn's end files one `usage` event with the newest, in the keys
    /// the apps read a Claude or Codex turn's by (`last.totalTokens`, `modelContextWindow`).
    #[tokio::test]
    async fn an_antigravity_turns_context_is_filed_once_at_its_end() {
        let rig = rig();
        let (uid, mut played) = antigravity_run(&rig).await;
        let turn = played.start_uuid();
        let usage = |seq: u64, used: u64| {
            serde_json::json!({"type": "acp", "seq": seq, "turn": turn, "message": {"jsonrpc": "2.0",
                "method": "session/update", "params": {"sessionId": "sess-7", "update": {
                "sessionUpdate": "usage_update", "used": used, "size": 1048576}}}})
        };
        say(&mut played.write, usage(3, 9801)).await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        say(&mut played.write, usage(4, 9942)).await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 4 }));
        say(
            &mut played.write,
            serde_json::json!({"type": "acp", "seq": 5, "turn": turn, "message": {
                "jsonrpc": "2.0", "id": 3, "result": {"stopReason": "end_turn"}}}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
        let conn = rusqlite::Connection::open(rig.root.join("events.db")).unwrap();
        let filed: Vec<(String, String)> = conn
            .prepare(
                "SELECT kind, payload FROM events WHERE session_uid = ?1 AND source = 'acp' ORDER BY seq",
            )
            .unwrap()
            .query_map([&uid], |row| Ok((row.get(0)?, row.get(1)?)))
            .unwrap()
            .map(Result::unwrap)
            .collect();
        let kinds: Vec<&str> = filed.iter().map(|(kind, _)| kind.as_str()).collect();
        assert_eq!(
            kinds,
            ["usage", "turn_complete"],
            "one usage event, at the turn's end"
        );
        let payload: serde_json::Value = serde_json::from_str(&filed[0].1).unwrap();
        assert_eq!(
            payload,
            serde_json::json!({"last": {"totalTokens": 9942}, "modelContextWindow": 1048576})
        );
        stop(&played.dir);
    }

    /// **An Antigravity turn's acknowledged context survives a re-attach**: ccd acknowledged the turn's
    /// `usage_update`, so the host dropped it, and then ccd restarted before the turn ended. The restarted ccd files the
    /// turn's one `usage` at its end all the same, and once that is filed, a later turn with no sample of its own files
    /// none, after another re-attach too.
    #[tokio::test]
    async fn an_antigravity_turns_acknowledged_context_survives_a_reattach() {
        let _env = crate::ProcessEnvRead::take();
        let rig = rig();
        let (uid, mut played) = antigravity_run(&rig).await;
        let turn = played.start_uuid();
        let dir = played.dir.clone();
        say(
            &mut played.write,
            serde_json::json!({"type": "acp", "seq": 3, "turn": turn, "message": {"jsonrpc": "2.0",
                "method": "session/update", "params": {"sessionId": "sess-7", "update": {
                "sessionUpdate": "usage_update", "used": 9942, "size": 1048576}}}}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        drop(played);
        let (_restarted, mut lines, mut write) = restarted(&rig, &dir).await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 3 }));
        say(
            &mut write,
            serde_json::json!({"type": "state", "seq": 4, "pending": []}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 4 }));
        let end = |seq: u64, turn: &str| {
            serde_json::json!({"type": "acp", "seq": seq, "turn": turn, "message": {
                "jsonrpc": "2.0", "id": seq, "result": {"stopReason": "end_turn"}}})
        };
        say(&mut write, end(5, &turn)).await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 5 }));
        drop((lines, write));
        let (_restarted, mut lines, mut write) = restarted(&rig, &dir).await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 5 }));
        say(
            &mut write,
            serde_json::json!({"type": "state", "seq": 6, "pending": []}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 6 }));
        say(&mut write, end(7, "next-turn")).await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 7 }));
        let filed: Vec<_> = stored(&rig, &uid)
            .into_iter()
            .filter(|event| event["source"] == "acp")
            .map(|event| {
                (
                    event["kind"].as_str().unwrap().to_string(),
                    event["payload"].clone(),
                )
            })
            .collect();
        let kinds: Vec<&str> = filed.iter().map(|(kind, _)| kind.as_str()).collect();
        assert_eq!(kinds, ["usage", "turn_complete", "turn_complete"]);
        assert_eq!(
            filed[0].1,
            serde_json::json!({"last": {"totalTokens": 9942}, "modelContextWindow": 1048576})
        );
        stop(&dir);
    }

    #[tokio::test]
    async fn an_antigravity_accounts_start_refused_as_signed_out_forgets_that_account() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = rig();
        let b = rig.daemon.store.add_account("antigravity", "B").unwrap();
        rig.daemon.account_facts.read(
            &b.id,
            Some(protocol::ws::AccountFacts {
                provider_id: None,
                email: None,
                plan: Some("Google AI Pro".into()),
                windows: Vec::new(),
                limits_available: None,
                read_at: "2026-11-26T12:00:00.000Z".into(),
            }),
        );
        rig.account = crate::accounts::AccountEnv::for_account(&rig.root, &b).unwrap();
        let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
        let cwd = rig.root.to_str().unwrap().to_string();
        let (result, played) = tokio::join!(
            start(
                &rig.daemon,
                Run {
                    agent: AgentKind::ANTIGRAVITY,
                    claude_path: "/nonexistent/agy",
                    ..run(&rig, "req-agy-b-out", &cwd, &host)
                }
            ),
            async {
                let mut played = play_to_start(&rig).await;
                let uuid = played.start_uuid();
                say(
                    &mut played.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                                       "status": "refused", "detail": "Authentication required"}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
                played
            }
        );
        assert_eq!(result, failed("Authentication required".into()));
        let listing = serde_json::to_value(
            rig.daemon
                .account_facts
                .told(crate::accounts::listing(&rig.daemon.store, None)),
        )
        .unwrap();
        assert!(listing["accounts"][0].get("facts").is_none());
        stop(&played.dir);
    }

    /// A start the host refuses: its outcome makes the run `failed`, and the app is
    /// answered with the host's reason. Claude's end after it is acknowledged, so the host
    /// can end.
    #[tokio::test]
    async fn a_refused_start_fails_with_the_hosts_reason() {
        let rig = rig();
        let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
        let cwd = rig.root.to_str().unwrap().to_string();
        let (result, played) =
            tokio::join!(start(&rig.daemon, run(&rig, "req-1", &cwd, &host)), async {
                let mut played = play_to_start(&rig).await;
                let uuid = played.start_uuid();
                say(
                    &mut played.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                                       "status": "refused", "detail": "claude would not start"}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
                say(
                    &mut played.write,
                    serde_json::json!({"type": "exited", "seq": 3, "code": 1}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
                played
            });
        assert_eq!(result, failed("claude would not start".into()));
        assert_eq!(kept(&rig, &played.uid), ("failed".to_string(), None));
        assert_eq!(cursor(&rig, &played.uid), 3);
        stop(&played.dir);
    }

    /// A start refused because claude ended before its initialize says why in claude's own words: the last line
    /// claude wrote, which reaches the run's `host.log`, after the host's. The words are the ones
    /// claude writes for a `--resume` of a conversation it does not have.
    #[tokio::test]
    async fn a_start_claude_ended_says_claudes_last_line() {
        use std::io::Write as _;
        let rig = rig();
        let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
        let cwd = rig.root.to_str().unwrap().to_string();
        let said = "No conversation found with session ID: 0b6c5a3e-6a2f-4d0e-9a51-2f1f0c1d7e44";
        let (result, played) = tokio::join!(
            start(&rig.daemon, run(&rig, "req-1", &cwd, &host)),
            async {
                let mut played = play_to_start(&rig).await;
                let uuid = played.start_uuid();
                std::fs::OpenOptions::new()
                    .append(true)
                    .open(played.dir.join("host.log"))
                    .unwrap()
                    .write_all(format!("{said}\n").as_bytes())
                    .unwrap();
                say(
                    &mut played.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid, "status": "refused",
                                       "detail": "Claude Code process exited with code 1"}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
                played
            }
        );
        assert_eq!(
            result,
            failed(format!("Claude Code process exited with code 1: {said}"))
        );
        stop(&played.dir);
    }

    /// A host just spawned is checked for every 5 ms: its `host.json`, written 1 ms in, is
    /// read by 5 ms; with none, the wait ends at the deadline with today's words. On a paused
    /// clock, so the times are exact.
    #[tokio::test(start_paused = true)]
    async fn a_new_hosts_record_is_read_within_5_ms() {
        let rig = rig();
        let dir = rig.root.join("run");
        std::fs::create_dir(&dir).unwrap();
        let mut child = tokio::process::Command::new("/bin/sleep")
            .arg("30")
            .kill_on_drop(true)
            .spawn()
            .unwrap();
        let path = dir.join("host.json");
        let begun = Instant::now();
        let writer = tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(1)).await;
            let record = format!(r#"{{"protocol_version":{HOST_PROTOCOL_VERSION},"host_pid":1}}"#);
            std::fs::write(path, record).unwrap();
        });
        let found = host_record(&dir, 0, &mut child, begun + Duration::from_secs(80)).await;
        writer.await.unwrap();
        assert_eq!(found.map(|record| record.host_pid), Ok(1));
        assert!(
            begun.elapsed() <= Duration::from_millis(5),
            "read after {:?}",
            begun.elapsed()
        );

        std::fs::remove_file(dir.join("host.json")).unwrap();
        let begun = Instant::now();
        let deadline = begun + Duration::from_millis(300);
        let found = host_record(&dir, 0, &mut child, deadline).await;
        assert_eq!(
            found.map(|record| record.host_pid),
            Err("the agent host did not write host.json within 80 s".to_string())
        );
        let waited = begun.elapsed();
        assert!(
            waited >= Duration::from_millis(300) && waited <= Duration::from_millis(305),
            "gave up after {waited:?}"
        );
    }

    /// A host just spawned is connected within 5 ms of listening: its socket, bound 15 ms in, is connected by 20 ms;
    /// with none, the wait ends at the deadline with today's words. On a paused clock, so the times are exact.
    #[tokio::test(start_paused = true)]
    async fn a_new_hosts_socket_is_connected_within_5_ms_of_listening() {
        let rig = rig();
        let dir = rig.root.join("run");
        std::fs::create_dir(&dir).unwrap();
        let mut child = tokio::process::Command::new("/bin/sleep")
            .arg("30")
            .kill_on_drop(true)
            .spawn()
            .unwrap();
        let socket = dir.join("host.sock");
        let begun = Instant::now();
        let listening = tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(15)).await;
            let listener = UnixListener::bind(socket).unwrap();
            let bound = Instant::now();
            let (stream, _) = listener.accept().await.unwrap();
            (bound, stream)
        });
        let connected = host_socket(&dir, 0, &mut child, begun + Duration::from_secs(80)).await;
        let at = Instant::now();
        let (bound, _accepted) = listening.await.unwrap();
        assert!(connected.is_ok());
        assert!(
            at - bound <= Duration::from_millis(5),
            "connected {:?} after it listened",
            at - bound
        );

        std::fs::remove_file(dir.join("host.sock")).unwrap();
        let begun = Instant::now();
        let deadline = begun + Duration::from_millis(300);
        let gave_up = host_socket(&dir, 0, &mut child, deadline).await;
        assert_eq!(
            gave_up.err(),
            Some("the agent host did not listen within 80 s".to_string())
        );
        let waited = begun.elapsed();
        assert!(
            waited >= Duration::from_millis(300) && waited <= Duration::from_millis(305),
            "gave up after {waited:?}"
        );
    }

    /// Once `start` is sent, claude may be running, so a run whose outcome is not
    /// committed stays `starting` while its host runs, and a delete is refused: the app is
    /// answered with the reason, but the run is not marked failed. Three ways: the outcome is
    /// for another command, the connection ends first, and the outcome's commit changes
    /// nothing because the run's recorded host is another. None is acknowledged, and nothing
    /// of the outcome is kept. In the last, the recorded host is gone by its own identity, so
    /// once the link ends the run is `failed` (H7), with no end in its timeline.
    #[tokio::test]
    async fn a_start_with_no_committed_outcome_leaves_its_run_starting() {
        for (case, why, after) in [
            ("another host", "not past the session's cursor", "failed"),
            ("another command", "does not apply", "starting"),
            ("closed", "closed the connection", "starting"),
        ] {
            let rig = rig();
            let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
            let cwd = rig.root.to_str().unwrap().to_string();
            let (result, (dir, uid)) =
                tokio::join!(start(&rig.daemon, run(&rig, "req-1", &cwd, &host)), async {
                    let Played {
                        dir,
                        uid,
                        mut lines,
                        mut write,
                        start,
                        ..
                    } = play_to_start(&rig).await;
                    let uuid = match &start {
                        ToHost::Start { uuid, .. } => uuid.clone(),
                        other => panic!("{other:?}"),
                    };
                    let outcome = |uuid: &str| {
                        serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                                           "status": "done", "initialize": initialize_answer()})
                    };
                    match case {
                        "another host" => {
                            rusqlite::Connection::open(rig.root.join("events.db"))
                                .unwrap()
                                .execute(
                                    "UPDATE run_hosts SET host_start_usec = host_start_usec + 1
                                      WHERE session_uid = ?1",
                                    [&uid],
                                )
                                .unwrap();
                            say(&mut write, outcome(&uuid)).await;
                        }
                        "another command" => say(&mut write, outcome("not-the-start")).await,
                        _ => drop(write),
                    }
                    assert_eq!(next(&mut lines).await, None, "{case}: acknowledged");
                    (dir, uid)
                });
            assert!(
                matches!(&result, StartSessionResult::Failed { detail, .. } if detail.contains(why)),
                "{case}: {result:?}"
            );
            until_ended(&rig, &uid, after, None).await;
            assert_eq!(kept(&rig, &uid), (after.to_string(), None), "{case}");
            assert_eq!(cursor(&rig, &uid), 1, "{case}");
            assert_eq!(
                end_reason(&rig, &uid),
                None,
                "{case}: an end in a run that never started"
            );
            if after == "starting" {
                let deleted = rig.daemon.db.delete_exited_session(uid).await.unwrap();
                assert!(
                    matches!(deleted, crate::store::DeleteOutcome::NotExited { .. }),
                    "{case}: {deleted:?}"
                );
            }
            stop(&dir);
        }
    }

    /// 97's condition on the start's deadline: the app is answered `Started` once it
    /// passes with no outcome, and the run's link keeps applying what comes, so a late
    /// outcome still makes the run `live` (with its answer kept) or `failed`.
    #[tokio::test]
    async fn a_late_outcome_still_ends_the_run() {
        for (status, lifecycle) in [("done", "live"), ("refused", "failed")] {
            let rig = rig();
            let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
            let cwd = rig.root.to_str().unwrap().to_string();
            let (result, played) = tokio::join!(
                start_within(
                    &rig.daemon,
                    run(&rig, "req-1", &cwd, &host),
                    Duration::from_secs(3)
                ),
                async {
                    let mut played = play_to_start(&rig).await;
                    let uuid = played.start_uuid();
                    // Past the start's deadline: the answer has gone.
                    tokio::time::sleep(Duration::from_secs(4)).await;
                    assert_eq!(kept(&rig, &played.uid).0, "starting");
                    say(
                        &mut played.write,
                        serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                                           "status": status, "detail": "late",
                                           "initialize": (status == "done").then(initialize_answer)}),
                    )
                    .await;
                    assert_eq!(
                        next(&mut played.lines).await,
                        Some(ToHost::Ack { seq: 2 }),
                        "{status}"
                    );
                    played
                }
            );
            assert_eq!(started_uid(&result), played.uid, "{status}");
            assert_eq!(
                kept(&rig, &played.uid),
                (
                    lifecycle.to_string(),
                    (status == "done").then(initialize_answer)
                ),
                "{status}"
            );
            stop(&played.dir);
        }
    }

    /// The host gets the run's environment as it was given, with only the run's uid
    /// added: a sign-in variable arrives unchanged, and nothing sets a Claude config
    /// folder. (That the claude check read this same map is the arm's test,
    /// `start_session::tests::the_check_and_the_host_see_one_environment`.)
    #[tokio::test]
    async fn the_host_gets_its_runs_environment_as_given() {
        let mut rig = rig();
        rig.environment.insert(
            OsString::from("ANTHROPIC_API_KEY"),
            OsString::from("sk-test-marker"),
        );
        let host = rig.root.join("env-host");
        std::fs::write(&host, "#!/bin/sh\nenv > \"$1/env.txt\"\n").unwrap();
        std::fs::set_permissions(&host, std::fs::Permissions::from_mode(0o755)).unwrap();
        let cwd = rig.root.to_str().unwrap().to_string();
        let result = start(&rig.daemon, run(&rig, "req-1", &cwd, &host)).await;
        assert!(
            matches!(result, StartSessionResult::Failed { .. }),
            "{result:?}"
        );
        let dir = runs(&rig).pop().unwrap();
        let uid = dir.file_name().unwrap().to_str().unwrap().to_string();
        let seen = std::fs::read_to_string(dir.join("env.txt")).unwrap();
        let lines: Vec<&str> = seen.lines().collect();
        assert!(
            !lines.contains(&"ANTHROPIC_API_KEY=sk-test-marker"),
            "{seen}"
        );
        assert!(
            lines.contains(&format!("CODECONNECT_SESSION_UID={uid}").as_str()),
            "{seen}"
        );
        assert!(
            lines.contains(
                &format!(
                    "CLAUDE_CONFIG_DIR={}",
                    rig.account.as_ref().unwrap().folder().display()
                )
                .as_str()
            ),
            "{seen}"
        );
        let home = format!("HOME={}", rig.root.join("home").display());
        assert!(lines.contains(&home.as_str()), "{seen}");
    }

    /// A state whose commit changes nothing (the run's recorded host is another) is
    /// not acknowledged.
    #[tokio::test]
    async fn a_message_whose_commit_changes_nothing_is_not_acknowledged() {
        let rig = rig();
        let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
        let cwd = rig.root.to_str().unwrap().to_string();
        let (result, ()) = tokio::join!(
            start(&rig.daemon, run(&rig, "req-1", &cwd, &host)),
            async {
                let dir = loop {
                    if let Some(dir) = runs(&rig)
                        .into_iter()
                        .find(|dir| dir.join("host.json").exists())
                    {
                        break dir;
                    }
                    tokio::time::sleep(POLL).await;
                };
                let (mut lines, mut write, _) = play_host(&dir).await;
                assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 0 }));
                let uid = dir.file_name().unwrap().to_str().unwrap().to_string();
                rusqlite::Connection::open(rig.root.join("events.db"))
                .unwrap()
                .execute(
                    "UPDATE run_hosts SET host_start_usec = host_start_usec + 1 WHERE session_uid = ?1",
                    [&uid],
                )
                .unwrap();
                say(
                    &mut write,
                    serde_json::json!({"type": "state", "seq": 1, "pending": []}),
                )
                .await;
                assert_eq!(
                    next(&mut lines).await,
                    None,
                    "nothing after an uncommitted state"
                );
                stop(&dir);
            }
        );
        assert!(
            matches!(&result, StartSessionResult::Failed { detail, .. } if detail.contains("commit")),
            "{result:?}"
        );
    }

    /// A host.json naming a process ccd did not spawn, or a protocol version it does
    /// not speak, is refused before ccd attaches: nothing is sent and the run fails.
    #[tokio::test]
    async fn a_host_file_ccd_cannot_admit_gets_no_start() {
        for (version, pid, why) in [
            (
                HOST_PROTOCOL_VERSION,
                Some(std::process::id() as i32),
                "did not start",
            ),
            (999, None, "version 999"),
        ] {
            let rig = rig();
            let host = stub_host(&rig, version, pid);
            let cwd = rig.root.to_str().unwrap().to_string();
            let (result, connected) =
                tokio::join!(start(&rig.daemon, run(&rig, "req-1", &cwd, &host)), async {
                    let dir = loop {
                        if let Some(dir) = runs(&rig)
                            .into_iter()
                            .find(|dir| dir.join("host.json").exists())
                        {
                            break dir;
                        }
                        tokio::time::sleep(POLL).await;
                    };
                    tokio::time::sleep(POLL).await;
                    let listener = UnixListener::bind(dir.join("host.sock")).unwrap();
                    let connected = tokio::time::timeout(Duration::from_secs(2), listener.accept())
                        .await
                        .is_ok();
                    stop(&dir);
                    connected
                });
            assert!(
                matches!(&result, StartSessionResult::Failed { detail, .. } if detail.contains(why)),
                "{result:?}"
            );
            assert!(!connected, "ccd attached to a host it should have refused");
        }
    }

    /// One real session's SDK messages (SDK 0.3.322, claude 2.1.322), as a host relays
    /// them, and the events the mapper makes of them.
    const CAPTURE: &str = include_str!("../../../fixtures/claude/sdk-session-0.3.322.jsonl");
    const WIRE: &str = include_str!("../../../fixtures/claude/sdk-session-wire.json");

    fn capture() -> Vec<serde_json::Value> {
        CAPTURE
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect()
    }

    /// A run a stand-in host has made `live` (its done outcome is seq 2), with the
    /// host's side of the socket open.
    async fn live_run(rig: &Rig) -> Played {
        live_run_on(rig, &stub_host(rig, HOST_PROTOCOL_VERSION, None)).await
    }

    /// [`live_run`] with the stand-in host `host`.
    async fn live_run_on(rig: &Rig, host: &Path) -> Played {
        live_run_as(rig, host, "req-live").await
    }

    /// [`live_run_on`] started by the request `request_id`, so a rig can hold a second run.
    async fn live_run_as(rig: &Rig, host: &Path, request_id: &str) -> Played {
        let host = host.to_path_buf();
        let cwd = rig.root.to_str().unwrap().to_string();
        let daemon = Arc::clone(&rig.daemon);
        let (result, played) =
            tokio::join!(start(&daemon, run(rig, request_id, &cwd, &host)), async {
                let mut played = play_to_start(rig).await;
                let uuid = played.start_uuid();
                say(
                    &mut played.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                                   "status": "done", "initialize": initialize_answer()}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
                played
            });
        assert_eq!(started_uid(&result), played.uid);
        played
    }

    async fn sdk(write: &mut OwnedWriteHalf, seq: u64, message: serde_json::Value) {
        say(
            write,
            serde_json::json!({"type": "sdk", "seq": seq, "message": message}),
        )
        .await;
    }

    /// The run's stored events, oldest first, as an app reads each (the mapper's
    /// fixture's shape).
    fn stored(rig: &Rig, uid: &str) -> Vec<serde_json::Value> {
        let conn = rusqlite::Connection::open(rig.root.join("events.db")).unwrap();
        let mut statement = conn
            .prepare(
                "SELECT kind, payload, source, source_event_id, turn_id, item_id FROM events
                  WHERE session_uid = ?1 ORDER BY seq",
            )
            .unwrap();
        let rows = statement
            .query_map([uid], |row| {
                let payload: String = row.get(1)?;
                Ok(serde_json::json!({
                    "kind": row.get::<_, String>(0)?,
                    "payload": serde_json::from_str::<serde_json::Value>(&payload).unwrap(),
                    "source": row.get::<_, String>(2)?,
                    "source_event_id": row.get::<_, Option<String>>(3)?,
                    "turn_id": row.get::<_, Option<String>>(4)?,
                    "item_id": row.get::<_, Option<String>>(5)?,
                }))
            })
            .unwrap();
        rows.map(Result::unwrap).collect()
    }

    /// The `link` of each of the run's [`stored`] `link_state` facts, oldest first.
    fn link_facts(rig: &Rig, uid: &str) -> Vec<String> {
        stored(rig, uid)
            .iter()
            .filter(|event| event["kind"] == "link_state")
            .map(|event| event["payload"]["link"].as_str().unwrap().to_string())
            .collect()
    }

    /// A live run's [`stored`] events after the person's first words, which the start's
    /// outcome filed first.
    fn after_words(rig: &Rig, uid: &str) -> Vec<serde_json::Value> {
        let mut stored = stored(rig, uid);
        // The link's own facts (`link_state`) are not the run's messages.
        stored.retain(|event| event["kind"] != "link_state");
        assert_eq!(
            stored[0]["kind"], "user_message",
            "the person's words first"
        );
        assert_eq!(
            stored[0]["payload"],
            serde_json::json!({"text": "fix the tests"})
        );
        stored.split_off(1)
    }

    /// The run row's Claude session id and folder.
    fn row_of(rig: &Rig, uid: &str) -> (Option<String>, String) {
        rusqlite::Connection::open(rig.root.join("events.db"))
            .unwrap()
            .query_row(
                "SELECT claude_session_id, cwd FROM sessions WHERE session_uid = ?1",
                [uid],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .unwrap()
    }

    /// A test-only trigger on the run's store, so a write fails where a test needs it.
    fn trigger(rig: &Rig, sql: &str) {
        rusqlite::Connection::open(rig.root.join("events.db"))
            .unwrap()
            .execute_batch(sql)
            .unwrap();
    }

    async fn summary(daemon: &Daemon, uid: &str) -> protocol::event::SessionSummary {
        daemon
            .sessions()
            .await
            .unwrap()
            .into_iter()
            .find(|session| session.session_uid == uid)
            .unwrap()
    }

    /// **A live run's SDK messages are its events (G1, G2, G3).** The recorded session's
    /// 150 messages, each filed with the run's cursor in one transaction, then
    /// acknowledged: by each ack the cursor is that message's seq. The first, a
    /// command's `queued`, files nothing. After the link's attach and the person's first
    /// words, the run's events are the mapper's, each turn's carrying its init's uuid, the
    /// first init's start and the first after the `/clear` saying why (212b), each broadcast
    /// once and in order. The session id stays
    /// through the `/clear` (line 133) and is the next init's from line 135. A message
    /// sent again with its seq files nothing and is not acknowledged: the link ends.
    #[tokio::test]
    async fn a_live_run_files_its_sdk_messages_with_their_cursor_then_acknowledges_them() {
        let rig = rig();
        let mut broadcast = rig.daemon.events_tx.subscribe();
        let mut played = live_run(&rig).await;
        let messages = capture();
        let mut ids = Vec::new();
        for (index, message) in messages.iter().enumerate() {
            let seq = index as u64 + 3;
            sdk(&mut played.write, seq, message.clone()).await;
            assert_eq!(
                next(&mut played.lines).await,
                Some(ToHost::Ack { seq }),
                "line {}",
                index + 1
            );
            assert_eq!(cursor(&rig, &played.uid), seq as i64, "line {}", index + 1);
            if index == 0 {
                assert!(after_words(&rig, &played.uid).is_empty(), "the queued line");
            }
            ids.push(row_of(&rig, &played.uid).0);
        }
        let first_id = messages[2]["session_id"].as_str().map(str::to_string);
        assert_eq!(ids[2], first_id, "after the first init");
        assert_eq!(ids[132], first_id, "after the /clear");
        assert_eq!(
            ids[134],
            messages[134]["session_id"].as_str().map(str::to_string),
            "after the next init"
        );
        assert_ne!(ids[134], first_id);
        // The mapper's events, with the two starts whose cause ccd knows stamped as it
        // stamps them (212b): the launch's first init, and the first after the `/clear`.
        let mut committed: serde_json::Value = serde_json::from_str(WIRE).unwrap();
        let events = committed.as_array_mut().unwrap();
        let first = events
            .iter()
            .position(|event| event["kind"] == "session_start")
            .unwrap();
        events[first]["payload"]["source"] = "startup".into();
        let reset = events
            .iter()
            .position(|event| event["payload"]["notification_type"] == "conversation_cleared")
            .unwrap();
        let cleared = reset
            + events[reset..]
                .iter()
                .position(|event| event["kind"] == "session_start")
                .unwrap();
        events[cleared]["payload"]["source"] = "clear".into();
        // And each turn's context as ccd stamps it on the turn's usage (minor 49), which
        // `fixtures/claude/sdk-session-events.json` pins: taken off here, it is the mapper's.
        let mut filed = after_words(&rig, &played.uid);
        for event in &mut filed {
            if let Some(payload) = event["payload"].as_object_mut() {
                payload.remove("last");
                payload.remove("modelContextWindow");
            }
        }
        assert_eq!(serde_json::Value::Array(filed), committed);
        let mut seqs = Vec::new();
        while let Ok(event) = broadcast.try_recv() {
            if event.session_uid == played.uid {
                seqs.push(event.seq);
            }
        }
        assert_eq!(seqs, (1..=119).collect::<Vec<u64>>(), "each once, in order");

        let last = messages.len() as u64 + 2;
        sdk(&mut played.write, last, messages.last().unwrap().clone()).await;
        assert_eq!(next(&mut played.lines).await, None);
        assert_eq!(after_words(&rig, &played.uid).len(), 117);
        assert_eq!(cursor(&rig, &played.uid), last as i64);
        stop(&played.dir);
    }

    /// **G1's injected failure:** a result's second event cannot be stored (a test
    /// trigger aborts its insert). Its first event, already inserted, goes too; the
    /// cursor stays, none of its events is broadcast, and the message is not acknowledged:
    /// the link ends there while the run is live, so its detach is all that is broadcast.
    #[tokio::test]
    async fn a_message_whose_events_cannot_all_be_stored_files_none() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        trigger(
            &rig,
            "CREATE TRIGGER no_usage BEFORE INSERT ON events WHEN NEW.kind = 'usage'
             BEGIN SELECT RAISE(ABORT, 'injected'); END;",
        );
        let mut broadcast = rig.daemon.events_tx.subscribe();
        sdk(
            &mut played.write,
            3,
            serde_json::json!({"type": "result", "subtype": "success", "uuid": "r1",
                               "is_error": false, "num_turns": 1, "usage": {}}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, None);
        assert!(after_words(&rig, &played.uid).is_empty());
        assert_eq!(cursor(&rig, &played.uid), 2);
        let event = broadcast.try_recv().unwrap();
        assert_eq!(
            (event.kind, event.payload["link"].as_str()),
            (EventKind::LinkState, Some("detached"))
        );
        assert!(broadcast.try_recv().is_err());
        stop(&played.dir);
    }

    /// **G3's injected failure:** an init whose session id cannot be kept (a test
    /// trigger aborts that update) is kept back whole: no event, the cursor and the
    /// row's id as they were, and no acknowledgement.
    #[tokio::test]
    async fn an_init_whose_session_id_cannot_be_kept_is_kept_back_whole() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        trigger(
            &rig,
            "CREATE TRIGGER no_id BEFORE UPDATE OF claude_session_id ON sessions
             BEGIN SELECT RAISE(ABORT, 'injected'); END;",
        );
        sdk(&mut played.write, 3, capture()[2].clone()).await;
        assert_eq!(next(&mut played.lines).await, None);
        assert!(after_words(&rig, &played.uid).is_empty());
        assert_eq!(cursor(&rig, &played.uid), 2);
        assert_eq!(row_of(&rig, &played.uid).0, None);
        stop(&played.dir);
    }

    /// **G2b:** an SDK message is applied only in a live run. Before the start's outcome,
    /// and after a refusal, the host sends none (the outcome first; nothing but claude's
    /// end after a refusal), and one that came would file nothing and not be
    /// acknowledged: the link ends there (G5b), so the host keeps it.
    #[tokio::test]
    async fn an_sdk_message_outside_a_live_run_is_not_applied() {
        let rig = rig();
        let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
        let cwd = rig.root.to_str().unwrap().to_string();
        let daemon = Arc::clone(&rig.daemon);
        let (_, uid) = tokio::join!(start(&daemon, run(&rig, "req-early", &cwd, &host)), async {
            let mut played = play_to_start(&rig).await;
            sdk(&mut played.write, 2, capture()[2].clone()).await;
            assert_eq!(next(&mut played.lines).await, None);
            let mut ended = false;
            for _ in 0..100 {
                if summary(&rig.daemon, &played.uid).await.link != protocol::event::Link::Attached {
                    ended = true;
                    break;
                }
                tokio::time::sleep(POLL).await;
            }
            assert!(ended, "the link stayed up past a message it does not apply");
            stop(&played.dir);
            played.uid
        });
        // Nothing but the link's attach: no message was applied.
        let filed: Vec<(serde_json::Value, serde_json::Value)> = stored(&rig, &uid)
            .iter()
            .map(|event| (event["kind"].clone(), event["payload"]["link"].clone()))
            .collect();
        assert_eq!(
            filed,
            [(
                serde_json::json!("link_state"),
                serde_json::json!("attached")
            )]
        );
        assert_eq!(cursor(&rig, &uid), 1);

        let rig = self::rig();
        let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
        let cwd = rig.root.to_str().unwrap().to_string();
        let daemon = Arc::clone(&rig.daemon);
        let (_, uid) = tokio::join!(
            start(&daemon, run(&rig, "req-refused", &cwd, &host)),
            async {
                let mut played = play_to_start(&rig).await;
                let uuid = played.start_uuid();
                say(
                    &mut played.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                                   "status": "refused", "detail": "claude refused it"}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
                sdk(&mut played.write, 3, capture()[2].clone()).await;
                assert_eq!(next(&mut played.lines).await, None);
                stop(&played.dir);
                played.uid
            }
        );
        // Only the link's attach again: a failed run's link ends with no detach.
        assert_eq!(link_facts(&rig, &uid), ["attached"]);
        assert_eq!(stored(&rig, &uid).len(), 1);
        assert_eq!(cursor(&rig, &uid), 2);
    }

    /// **G3b:** a run is in the folder its init names: a new worktree's, which claude
    /// made, rather than the folder it was started from. Once that message is
    /// acknowledged the row and the fleet say so; a later init naming it again changes
    /// nothing.
    #[tokio::test]
    async fn a_run_is_in_the_folder_its_init_names() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let started = rig.root.to_str().unwrap().to_string();
        assert_eq!(row_of(&rig, &played.uid).1, started);
        let worktree = rig.root.join(".claude/worktrees/feature-x");
        let mut init = capture()[2].clone();
        init["cwd"] = serde_json::json!(worktree.to_str().unwrap());
        sdk(&mut played.write, 3, init.clone()).await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        assert_eq!(row_of(&rig, &played.uid).1, worktree.to_str().unwrap());
        assert_eq!(
            summary(&rig.daemon, &played.uid).await.cwd,
            worktree.to_str().unwrap()
        );
        init["uuid"] = serde_json::json!("a-later-init");
        sdk(&mut played.write, 4, init).await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 4 }));
        assert_eq!(row_of(&rig, &played.uid).1, worktree.to_str().unwrap());
        stop(&played.dir);
    }

    /// **G4:** the init's permission mode is the run's, with that init's event's seq,
    /// live and as a restarted daemon rebuilds it from the store.
    #[tokio::test]
    async fn the_inits_permission_mode_is_the_runs_live_and_after_a_restart() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        for (index, message) in capture().into_iter().take(3).enumerate() {
            let seq = index as u64 + 3;
            sdk(&mut played.write, seq, message).await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq }));
        }
        // The link's attach is the run's first fact, and the person's words its second.
        let mode = protocol::event::Fact {
            value: capture()[2]["permissionMode"].as_str().unwrap().to_string(),
            seq: 3,
        };
        assert_eq!(
            summary(&rig.daemon, &played.uid).await.permission_mode,
            Some(mode.clone())
        );
        stop(&played.dir);
        let restarted = daemon_on(&rig.root);
        restarted.recover().await;
        assert_eq!(
            summary(&restarted, &played.uid).await.permission_mode,
            Some(mode)
        );
    }

    /// A restarted ccd on the rig's store: the connection that started the run is gone,
    /// its host (the test) listens again at the run's socket, and a new daemon starts as
    /// ccd's start does: `recover`, then the hosted runs. The host's side of the connection
    /// the new daemon attached with.
    async fn restart(rig: &Rig, dir: &Path) -> (Lines<BufReader<OwnedReadHalf>>, OwnedWriteHalf) {
        let (_, lines, write) = restarted(rig, dir).await;
        (lines, write)
    }

    /// [`restart`], with the restarted daemon.
    async fn restarted(
        rig: &Rig,
        dir: &Path,
    ) -> (Arc<Daemon>, Lines<BufReader<OwnedReadHalf>>, OwnedWriteHalf) {
        restarted_as(rig, dir, daemon_on(&rig.root)).await
    }

    /// [`restarted`], the new daemon being `restarted`.
    async fn restarted_as(
        rig: &Rig,
        dir: &Path,
        restarted: Arc<Daemon>,
    ) -> (Arc<Daemon>, Lines<BufReader<OwnedReadHalf>>, OwnedWriteHalf) {
        let _ = std::fs::remove_file(dir.join("host.sock"));
        let listener = UnixListener::bind(dir.join("host.sock")).unwrap();
        restarted.recover().await;
        restarted.recover_hosted_runs(&rig.root).await;
        let (stream, _) = tokio::time::timeout(HOST_WAIT, listener.accept())
            .await
            .expect("the restarted daemon attached the run's host")
            .unwrap();
        let (read, write) = stream.into_split();
        (restarted, BufReader::new(read).lines(), write)
    }

    /// **Only a Claude run that was not itself started is offered sessions_start** (Release 3): its mail server gets
    /// `--starts`; a run another session started does not, and starts in the mode and effort the person approved;
    /// an Antigravity run never does.
    /// Antigravity's `auto` mode approves edits and safe commands on its own and asks about what its review leaves
    /// open, so choosing it asks the person to confirm; its other modes do not.
    #[test]
    fn choosing_antigravity_auto_is_confirmed() {
        let menus = acp_menus(
            protocol::acp::AcpProvider::Antigravity,
            &[],
            &[
                serde_json::json!({"value": "default", "label": "Default"}),
                serde_json::json!({"value": "auto", "label": "Auto"}),
            ],
        );
        let confirm = |v: &str| menus.modes.iter().find(|m| m.value == v).unwrap().confirm;
        assert!(confirm("auto"));
        assert!(!confirm("default"));
    }

    #[test]
    fn acp_mode_labels_capitalize_lowercase_words_and_keep_provider_casing() {
        let menu = acp_menus(
            protocol::acp::AcpProvider::OpenCode,
            &[],
            &[
                serde_json::json!({"value": "build", "label": "build"}),
                serde_json::json!({"value": "plan", "label": "plan"}),
                serde_json::json!({"value": "default", "label": "default"}),
                serde_json::json!({"value": "auto-edit", "label": "Auto Edit"}),
                serde_json::json!({"value": "yolo", "label": "YOLO"}),
            ],
        );
        assert_eq!(
            menu.modes
                .iter()
                .map(|m| (m.value.as_str(), m.label.as_str()))
                .collect::<Vec<_>>(),
            [
                ("build", "Build"),
                ("plan", "Plan"),
                ("default", "Default"),
                ("auto-edit", "Auto Edit"),
                ("yolo", "YOLO"),
                ("full-access", "Full Access"),
            ]
        );
    }

    /// Every ACP agent's menu ends with Full Access, confirmed; an agent that lists no mode of its own begins with Ask,
    /// and the host alone puts a run in either.
    #[test]
    fn every_acp_menu_ends_with_full_access_and_an_agent_with_no_modes_begins_with_ask() {
        use protocol::acp::AcpProvider;
        let own = |values: &[&str]| -> Vec<serde_json::Value> {
            values
                .iter()
                .map(|value| serde_json::json!({"value": value, "label": value}))
                .collect()
        };
        let offered = |provider, modes: &[&str]| {
            acp_menus(provider, &[], &own(modes))
                .modes
                .into_iter()
                .map(|mode| (mode.value, mode.label, mode.confirm))
                .collect::<Vec<_>>()
        };
        for provider in AcpProvider::ALL {
            let menu = offered(*provider, &["default", "plan"]);
            assert_eq!(
                menu.last(),
                Some(&("full-access".into(), "Full Access".into(), true)),
                "{provider:?}"
            );
            assert_eq!(
                menu.len(),
                3,
                "{provider:?}: its own modes, then Full Access"
            );
        }
        assert_eq!(
            offered(AcpProvider::Grok, &[]),
            [
                ("ask-first".into(), "Ask".into(), false),
                ("full-access".into(), "Full Access".into(), true),
            ]
        );
        assert!(host_puts_in("ask-first") && host_puts_in("full-access"));
        assert!(
            !host_puts_in("build"),
            "an agent's own mode is the agent's to take"
        );
    }

    #[tokio::test]
    async fn only_a_claude_run_not_itself_started_starts_sessions() {
        let rig = rig();
        let host = rig.root.join("host");
        let starts = |options: &StartOptions| options.mail.args.iter().any(|arg| arg == "--starts");
        let main = start_options("u", &run(&rig, "r", "/tmp", &host)).await;
        assert!(starts(&main));
        assert_eq!((main.permission_mode, main.effort), (None, None));
        let started = start_options(
            "u",
            &Run {
                starts: false,
                permission_mode: Some("plan"),
                effort: Some("high"),
                ..run(&rig, "r", "/tmp", &host)
            },
        )
        .await;
        assert!(!starts(&started));
        assert_eq!(
            (
                started.permission_mode.as_deref(),
                started.effort.as_deref()
            ),
            (Some("plan"), Some("high"))
        );
        let agy = start_options(
            "u",
            &Run {
                agent: AgentKind::ANTIGRAVITY,
                ..run(&rig, "r", "/tmp", &host)
            },
        )
        .await;
        assert!(!starts(&agy));
    }

    /// A run's row and its stored start, as a start answered `trust` writes them before
    /// anything is spawned: what a ccd that died then leaves.
    async fn begun(rig: &Rig, cwd: &str, host: &Path, trust: Trust) -> (String, ToHost) {
        let uid = protocol::uid::new().unwrap();
        let start = ToHost::Start {
            uuid: protocol::uid::uuid_v4().unwrap(),
            options: start_options(
                &uid,
                &Run {
                    agent: AgentKind::Claude,
                    trust,
                    ..run(rig, "req-1", cwd, host)
                },
            )
            .await,
            prompt: "fix the tests".into(),
        };
        let now = protocol::time::now_rfc3339();
        let row = SessionRow {
            session_uid: uid.clone(),
            session_id: uid.clone(),
            cwd: cwd.to_string(),
            claude_session_id: None,
            transcript_path: None,
            lifecycle: Lifecycle::Starting,
            created_at: now.clone(),
            updated_at: now,
            agent: AgentKind::Claude,
            codex_thread_id: None,
        };
        let line = serde_json::to_string(&start).unwrap();
        assert_eq!(
            rig.daemon
                .db
                .begin_run(row, "req-1".into(), Some(line), None)
                .await
                .unwrap(),
            None
        );
        (uid, start)
    }

    /// **G1: a live run across a restart.** Its host outlives ccd. The restarted ccd
    /// attaches it again from the run's cursor and files what the host replays, each
    /// message once and in order, then claude's end, acknowledging through the attach's
    /// new `state`. It sends no start.
    #[tokio::test]
    async fn a_restarted_daemon_attaches_a_live_runs_host_again() {
        let rig = rig();
        let played = live_run(&rig).await;
        let (uid, dir) = (played.uid.clone(), played.dir.clone());
        drop(played);
        // The first daemon stays up in this test, so it sees its connection drop while the
        // run is live and files a detach; a ccd that restarts is gone and files none. Let
        // that detach land before the restarted daemon attaches.
        for _ in 0..100 {
            if link_facts(&rig, &uid).len() == 2 {
                break;
            }
            tokio::time::sleep(POLL).await;
        }
        let (mut lines, mut write) = restart(&rig, &dir).await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 2 }));
        for (index, message) in capture().into_iter().take(3).enumerate() {
            let seq = index as u64 + 3;
            sdk(&mut write, seq, message).await;
            assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq }));
        }
        say(
            &mut write,
            serde_json::json!({"type": "exited", "seq": 6, "code": 0}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 6 }));
        say(
            &mut write,
            serde_json::json!({"type": "state", "seq": 7, "pending": []}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 7 }));
        drop(write);
        assert_eq!(next(&mut lines).await, None, "no start for a live run");
        stop(&dir);
        assert_eq!(kept(&rig, &uid).0, "exited");
        assert_eq!(cursor(&rig, &uid), 7);
        let key = SessionKey::new(&uid, &uid);
        let mut expected = vec!["user_message".to_string()];
        expected.extend(
            capture()
                .iter()
                .take(3)
                .flat_map(|message| protocol::sdk_map::map(&key, None, message).events)
                .map(|event| event.kind.as_str().to_string()),
        );
        expected.push("session_end".into());
        let filed: Vec<String> = stored(&rig, &uid)
            .iter()
            .filter(|event| event["kind"] != "link_state")
            .map(|event| event["kind"].as_str().unwrap().to_string())
            .collect();
        assert_eq!(filed, expected);
        // The run's link facts: attached by the first daemon, detached when this test drops
        // that daemon's connection while the run is live, and attached again by the restarted
        // daemon. The run's end, after its host said it exited, adds none.
        assert_eq!(link_facts(&rig, &uid), ["attached", "detached", "attached"]);
    }

    /// **G1, a run still starting across a restart:** its start was sent and its outcome
    /// not committed. The host replays the outcome before its new `state`, so by the end of
    /// the replay the run is `live`, and it is not sent its start again.
    #[tokio::test]
    async fn a_starting_runs_replayed_outcome_is_applied_and_no_start_is_sent() {
        let rig = rig();
        let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
        let cwd = rig.root.to_str().unwrap().to_string();
        let (result, played) = tokio::join!(
            start_within(
                &rig.daemon,
                run(&rig, "req-1", &cwd, &host),
                Duration::from_secs(2)
            ),
            play_to_start(&rig)
        );
        let uid = started_uid(&result);
        let (dir, uuid) = (played.dir.clone(), played.start_uuid());
        drop(played);
        assert_eq!(kept(&rig, &uid).0, "starting");
        let (mut lines, mut write) = restart(&rig, &dir).await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 1 }));
        say(
            &mut write,
            serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                               "status": "done", "initialize": initialize_answer()}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 2 }));
        say(
            &mut write,
            serde_json::json!({"type": "state", "seq": 3, "pending": []}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 3 }));
        drop(write);
        assert_eq!(
            next(&mut lines).await,
            None,
            "no start once the outcome is in"
        );
        stop(&dir);
        assert_eq!(kept(&rig, &uid).0, "live");
    }

    /// **G2: a start its host never had.** A ccd died after it recorded the run's host and
    /// before it sent `start`, while the host was not yet listening. The restarted ccd waits
    /// for the socket, attaches, and at the host's first `state` sends the stored start. It
    /// carries the answer the run started with: the folder's answer changed since (B10's
    /// G2) is the next start's, not this run's.
    #[tokio::test]
    async fn a_restarted_daemon_sends_a_start_its_host_never_had() {
        let rig = rig();
        let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
        let cwd = rig.root.to_str().unwrap().to_string();
        let (uid, start) = begun(&rig, &cwd, &host, Trust::Trusted).await;
        let folder = std::fs::canonicalize(&cwd).unwrap();
        rig.daemon
            .db
            .set_folder_trust(folder.to_string_lossy().into_owned(), Trust::NotTrusted)
            .await
            .unwrap();
        let dir = run_dir(&rig.root, &uid);
        std::fs::create_dir_all(&dir).unwrap();
        let mut stub = std::process::Command::new(&host).arg(&dir).spawn().unwrap();
        let pid = loop {
            if let Some(record) = read_host_file(&dir.join("host.json")) {
                break record.host_pid;
            }
            tokio::time::sleep(POLL).await;
        };
        rig.daemon
            .db
            .record_host(
                uid.clone(),
                ProcessIdentity {
                    pid,
                    birth: read_birth_identity(pid).unwrap(),
                },
                protocol::proc_identity::boot_identity(),
            )
            .await
            .unwrap();
        let restarted = daemon_on(&rig.root);
        restarted.recover().await;
        restarted.recover_hosted_runs(&rig.root).await;
        // The host listens only now, after the restarted ccd first tried its socket.
        tokio::time::sleep(Duration::from_millis(300)).await;
        let listener = UnixListener::bind(dir.join("host.sock")).unwrap();
        let accepted = tokio::time::timeout(HOST_WAIT, listener.accept()).await;
        stop(&dir);
        let _ = stub.wait();
        let (stream, _) = accepted
            .expect("the restarted daemon attached the run's host")
            .unwrap();
        let (read, mut write) = stream.into_split();
        let mut lines = BufReader::new(read).lines();
        assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 0 }));
        say(
            &mut write,
            serde_json::json!({"type": "state", "seq": 1, "pending": []}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 1 }));
        let sent = next(&mut lines).await;
        assert!(
            matches!(&sent, Some(ToHost::Start { options, .. }) if options.trust == Trust::Trusted),
            "the run's own answer, not the folder's answer now: {sent:?}"
        );
        assert_eq!(sent, Some(start));
    }

    /// **G3: a run with no host.** A ccd died after the run's row and before it recorded the
    /// run's host, so no start was sent: the restarted ccd fails the run.
    #[tokio::test]
    async fn a_starting_run_with_no_recorded_host_fails_at_a_restart() {
        let rig = rig();
        let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
        let cwd = rig.root.to_str().unwrap().to_string();
        let (uid, _) = begun(&rig, &cwd, &host, Trust::NotTrusted).await;
        let restarted = daemon_on(&rig.root);
        restarted.recover().await;
        restarted.recover_hosted_runs(&rig.root).await;
        assert_eq!(kept(&rig, &uid).0, "failed");
    }

    /// **G9: an end not acknowledged.** Claude's end is committed; the ack is lost with ccd.
    /// The restarted ccd attaches the host again from the end's cursor, which the host takes
    /// as the end's acknowledgement, so it can exit.
    #[tokio::test]
    async fn an_ended_runs_host_is_attached_again_to_drain_it() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 3, "code": 0}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        let (uid, dir) = (played.uid.clone(), played.dir.clone());
        drop(played);
        let (mut lines, write) = restart(&rig, &dir).await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 3 }));
        // The host, drained, exits with nothing more to say.
        drop(write);
        assert_eq!(next(&mut lines).await, None);
        stop(&dir);
        assert_eq!(kept(&rig, &uid).0, "exited");
        assert_eq!(
            end_reason(&rig, &uid),
            Some(serde_json::json!(PROCESS_ENDED))
        );
    }

    /// **G9, a refused start's end still to come:** the refusal is committed and claude's
    /// `exited` is not. The restarted ccd's link knows from the store that the run failed,
    /// so it applies the replayed `exited` and the new `state`, and the host can exit.
    #[tokio::test]
    async fn a_refused_runs_later_end_is_applied_after_a_restart() {
        let rig = rig();
        let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
        let cwd = rig.root.to_str().unwrap().to_string();
        let (result, played) =
            tokio::join!(start(&rig.daemon, run(&rig, "req-1", &cwd, &host)), async {
                let mut played = play_to_start(&rig).await;
                let uuid = played.start_uuid();
                say(
                    &mut played.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                                       "status": "refused", "detail": "claude would not start"}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
                played
            });
        assert_eq!(result, failed("claude would not start".into()));
        let (uid, dir) = (played.uid.clone(), played.dir.clone());
        drop(played);
        let (mut lines, mut write) = restart(&rig, &dir).await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 2 }));
        say(
            &mut write,
            serde_json::json!({"type": "exited", "seq": 3, "code": 1}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 3 }));
        say(
            &mut write,
            serde_json::json!({"type": "state", "seq": 4, "pending": []}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 4 }));
        drop(write);
        assert_eq!(next(&mut lines).await, None, "no start for a refused run");
        stop(&dir);
        assert_eq!(kept(&rig, &uid).0, "failed");
        assert_eq!(cursor(&rig, &uid), 4);
        assert_eq!(
            end_reason(&rig, &uid),
            None,
            "a run that never started has no end"
        );
    }

    /// **G12: the turn across a restart.** A live run's first turn and the start of its
    /// second, with the second's init, are filed, then ccd restarts. The rest of the second
    /// turn, with no init of its own, is filed with the second init's uuid as its turn.
    #[tokio::test]
    async fn a_turn_begun_before_a_restart_keeps_its_id_after_it() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let capture = capture();
        assert_eq!(capture[2]["subtype"], "init");
        assert_eq!(capture[12]["subtype"], "init");
        for (index, message) in capture.iter().take(17).enumerate() {
            let seq = index as u64 + 3;
            sdk(&mut played.write, seq, message.clone()).await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq }));
        }
        let (uid, dir) = (played.uid.clone(), played.dir.clone());
        let before = stored(&rig, &uid).len();
        drop(played);
        let (mut lines, mut write) = restart(&rig, &dir).await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 19 }));
        for (index, message) in capture.iter().enumerate().take(22).skip(17) {
            assert_ne!(message["subtype"], "init");
            let seq = index as u64 + 3;
            sdk(&mut write, seq, message.clone()).await;
            assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq }));
        }
        stop(&dir);
        let continued: Vec<serde_json::Value> = stored(&rig, &uid)
            .split_off(before)
            .into_iter()
            .filter(|event| event["kind"] != "link_state")
            .collect();
        assert!(!continued.is_empty(), "the rest of the turn is filed");
        for event in continued {
            assert_eq!(event["turn_id"], capture[12]["uuid"], "{event}");
        }
    }

    /// A run started at the effort `max` with `prompt`, as a stand-in host makes it live (its done outcome is seq 2).
    async fn live_run_at_max(rig: &Rig, prompt: &str) -> Played {
        let host = stub_host(rig, HOST_PROTOCOL_VERSION, None);
        let cwd = rig.root.to_str().unwrap().to_string();
        let daemon = Arc::clone(&rig.daemon);
        let started = Run {
            prompt,
            effort: Some("max"),
            ..run(rig, "req-max", &cwd, &host)
        };
        let (result, played) = tokio::join!(start(&daemon, started), async {
            let mut played = play_to_start(rig).await;
            let uuid = played.start_uuid();
            say(
                &mut played.write,
                serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                               "status": "done", "initialize": initialize_answer()}),
            )
            .await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
            played
        });
        assert_eq!(started_uid(&result), played.uid);
        played
    }

    /// **The effort a start gives claude is noted once claude has begun the session**: after the person's first words
    /// and claude's own "Session started", not before them, so the timeline reads in the order things happened. A run
    /// that starts waiting for its first words has no start to come after, so its notice is filed with the run.
    #[tokio::test]
    async fn a_starts_effort_is_noted_after_the_person_s_words_and_the_session_start() {
        let rig = rig();
        let mut played = live_run_at_max(&rig, "fix the tests").await;
        let kinds = |rig: &Rig, uid: &str| -> Vec<String> {
            stored(rig, uid)
                .iter()
                .filter(|event| event["kind"] != "link_state")
                .map(|event| event["kind"].as_str().unwrap().to_string())
                .collect()
        };
        assert_eq!(kinds(&rig, &played.uid), ["user_message"]);
        assert_eq!(summary(&rig.daemon, &played.uid).await.effort, None);
        sdk(
            &mut played.write,
            3,
            serde_json::json!({"type": "system", "subtype": "init", "uuid": "i1",
                "session_id": "s1", "cwd": "/tmp", "model": "claude-opus-5-5",
                "permissionMode": "default"}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        assert_eq!(
            kinds(&rig, &played.uid),
            ["user_message", "session_start", "notification"]
        );
        let notice = stored(&rig, &played.uid).pop().unwrap();
        assert_eq!(notice["payload"]["effort"], "max");
        assert_eq!(
            summary(&rig.daemon, &played.uid)
                .await
                .effort
                .map(|fact| fact.value),
            Some("max".to_string())
        );
        stop(&played.dir);

        let waiting = self::rig();
        let played = live_run_at_max(&waiting, "").await;
        assert_eq!(kinds(&waiting, &played.uid), ["notification"]);
        assert_eq!(
            summary(&waiting.daemon, &played.uid)
                .await
                .effort
                .map(|fact| fact.value),
            Some("max".to_string())
        );
        stop(&played.dir);
    }

    /// **G5:** nothing tied to the person's account reaches the store through the link:
    /// an init carrying claude.ai connectors, a result with its login's expiry, and a
    /// rate-limit message, each acknowledged, the last filing nothing at all.
    #[tokio::test]
    async fn nothing_tied_to_the_account_reaches_the_store() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let account = [
            serde_json::json!({"type": "system", "subtype": "init", "uuid": "i1",
                "session_id": "s1", "cwd": "/tmp", "model": "claude-opus-5-5",
                "permissionMode": "default", "apiKeySource": "none",
                "mcp_servers": [{"name": "claude.ai Example", "source": "claudeai",
                                 "status": "connected"}],
                "tools": ["Bash", "mcp__claude_ai_Example__search"],
                "slash_commands": ["compact", "mcp__claude_ai_Example__prompt"]}),
            serde_json::json!({"type": "result", "subtype": "success", "uuid": "r1",
                "is_error": false, "usage": {"input_tokens": 1}, "total_cost_usd": 0.01,
                "credential_expires_at": 1_800_000_000_000_u64}),
            serde_json::json!({"type": "rate_limit_event", "uuid": "l1",
                "rate_limit_info": {"status": "allowed"}}),
        ];
        let mut filed = Vec::new();
        for (index, message) in account.into_iter().enumerate() {
            let seq = index as u64 + 3;
            sdk(&mut played.write, seq, message).await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq }));
            filed.push(after_words(&rig, &played.uid).len());
        }
        assert_eq!(filed, [1, 3, 3], "the rate-limit message files nothing");
        let text = serde_json::to_string(&stored(&rig, &played.uid)).unwrap();
        for field in [
            "mcp_servers",
            "\"tools\"",
            "slash_commands",
            "apiKeySource",
            "rate_limit_info",
            "credential_expires_at",
            "claude.ai Example",
            "mcp__claude_ai_Example",
        ] {
            assert!(!text.contains(field), "{field} reached the store");
        }
        stop(&played.dir);
    }

    /// **G13: claude's own end (H6).** A live run's `exited` is filed with the run's cursor
    /// in one transaction: the row `exited` and one `SessionEnd`, which a receiver already
    /// subscribed gets once. Then it is acknowledged, so the host can end.
    #[tokio::test]
    async fn a_live_runs_own_end_is_filed_with_its_cursor_then_acknowledged() {
        let rig = rig();
        let mut broadcast = rig.daemon.events_tx.subscribe();
        let mut played = live_run(&rig).await;
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 3, "code": 0}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        assert_eq!(kept(&rig, &played.uid).0, "exited");
        assert_eq!(cursor(&rig, &played.uid), 3);
        let ends: Vec<serde_json::Value> = stored(&rig, &played.uid)
            .into_iter()
            .filter(|event| event["kind"] == "session_end")
            .collect();
        assert_eq!(ends.len(), 1, "{ends:?}");
        assert_eq!(
            ends[0]["payload"],
            serde_json::json!({"exit_code": 0, "reason": PROCESS_ENDED})
        );
        let mut seen = 0;
        while let Ok(event) = broadcast.try_recv() {
            if event.session_uid == played.uid
                && event.kind == protocol::event::EventKind::SessionEnd
            {
                seen += 1;
            }
        }
        assert_eq!(seen, 1, "the subscribed receiver gets the end once");
        stop(&played.dir);
    }

    /// **G13's injected failure:** an end that cannot be stored (a test trigger aborts its
    /// event's insert) changes nothing: the row stays `live`, the cursor where it was, and
    /// the end is not acknowledged, so the host keeps it.
    #[tokio::test]
    async fn an_end_that_cannot_be_stored_changes_nothing() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        trigger(
            &rig,
            "CREATE TRIGGER no_end BEFORE INSERT ON events WHEN NEW.kind = 'session_end'
             BEGIN SELECT RAISE(ABORT, 'injected'); END;",
        );
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 3, "code": 0}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, None);
        assert_eq!(kept(&rig, &played.uid).0, "live");
        assert_eq!(cursor(&rig, &played.uid), 2);
        stop(&played.dir);
    }

    /// **G4: the host dies (H7).** The host is SIGKILLed while its group holds a child, a
    /// decoy runs outside the group, and the run's connection ends. ccd finds the host
    /// gone: the group is signalled, its child, which ignores SIGTERM, is gone by the
    /// ladder's SIGKILL, the decoy lives, and the run is `exited` with H7's reason.
    #[tokio::test]
    async fn a_dead_hosts_group_is_stopped_and_its_run_ends() {
        let rig = rig();
        let host = stub_host_with_child(&rig);
        // A decoy that outlives any run of this test, so only a signal can end it.
        let mut decoy = std::process::Command::new("/bin/sleep")
            .arg("3600")
            .spawn()
            .unwrap();
        let Played {
            dir,
            uid,
            lines,
            write,
            ..
        } = live_run_on(&rig, &host).await;
        let child = pid_in(&dir, "child.pid");
        // SAFETY: kill(2) of the stand-in host this test started, by its recorded pid.
        unsafe { libc::kill(pid_in(&dir, "stub.pid"), libc::SIGKILL) };
        drop((lines, write));
        for _ in 0..150 {
            if kept(&rig, &uid).0 == "exited" && !running(child) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        let child_ran = running(child);
        // How the decoy ended, if it has: reaped here, so a signal shows as one.
        let decoy_ended = decoy.try_wait().unwrap();
        let _ = decoy.kill();
        let _ = decoy.wait();
        if child_ran {
            // SAFETY: kill(2) of the child this test's stand-in started, by its pid.
            unsafe { libc::kill(child, libc::SIGKILL) };
        }
        assert!(!child_ran, "the host's group outlived it");
        assert_eq!(
            decoy_ended, None,
            "a process outside the group was signalled"
        );
        assert_eq!(kept(&rig, &uid).0, "exited");
        let ends: Vec<serde_json::Value> = stored(&rig, &uid)
            .into_iter()
            .filter(|event| event["kind"] == "session_end")
            .collect();
        assert_eq!(ends.len(), 1, "{ends:?}");
        assert_eq!(
            ends[0]["payload"]["reason"],
            serde_json::json!("Stopped: its process ended")
        );
    }

    /// A live run whose link has ended with its host still running: the host sent a
    /// line this daemon cannot read. Its folder and uid.
    async fn detached_run(rig: &Rig, host: &Path) -> (PathBuf, String) {
        let Played {
            dir,
            uid,
            mut lines,
            mut write,
            ..
        } = live_run_on(rig, host).await;
        say(
            &mut write,
            serde_json::json!({"type": "unknown_to_this_daemon", "seq": 3}),
        )
        .await;
        assert_eq!(next(&mut lines).await, None);
        for _ in 0..100 {
            let session = summary(&rig.daemon, &uid).await;
            if session.link == protocol::event::Link::Detached {
                return (dir, uid);
            }
            tokio::time::sleep(POLL).await;
        }
        panic!("the run's link never read detached");
    }

    /// A process leading a group of its own (`setsid`) with a child in it: a host this
    /// test controls, which it reaps itself. The child's pid is written to `child`.
    fn leader(child: &Path) -> (std::process::Child, i32) {
        use std::os::unix::process::CommandExt;
        let mut command = std::process::Command::new("/bin/sh");
        command
            .arg("-c")
            .arg("sleep 60 & echo $! > \"$0\"; exec sleep 60")
            .arg(child);
        // SAFETY: setsid(2) is async-signal-safe and touches nothing of the parent's.
        unsafe {
            command.pre_exec(|| {
                if libc::setsid() == -1 {
                    return Err(std::io::Error::last_os_error());
                }
                Ok(())
            });
        }
        let mut leader = command.spawn().unwrap();
        for _ in 0..100 {
            if let Ok(pid) = std::fs::read_to_string(child) {
                if let Ok(pid) = pid.trim().parse() {
                    return (leader, pid);
                }
            }
            std::thread::sleep(POLL);
        }
        let _ = leader.kill();
        let _ = leader.wait();
        panic!("the leader's child never wrote its pid");
    }

    /// Record `host`, in `boot`, as the run's host, in place of the one ccd recorded.
    fn record_as_host(rig: &Rig, uid: &str, host: ProcessIdentity, boot: BootIdentity) {
        rusqlite::Connection::open(rig.root.join("events.db"))
            .unwrap()
            .execute(
                "UPDATE run_hosts SET host_pid = ?2, host_start_sec = ?3, host_start_usec = ?4,
                                      boot_sec = ?5, boot_usec = ?6
                  WHERE session_uid = ?1",
                rusqlite::params![
                    uid,
                    host.pid,
                    host.birth.start_sec,
                    host.birth.start_usec,
                    boot.boot_sec,
                    boot.boot_usec
                ],
            )
            .unwrap();
    }

    /// Wait, with a bound, until the run's row reads `lifecycle` and `pid`, if any, is not
    /// running.
    async fn until_ended(rig: &Rig, uid: &str, lifecycle: &str, pid: Option<i32>) {
        for _ in 0..150 {
            if kept(rig, uid).0 == lifecycle && !pid.is_some_and(running) {
                return;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    }

    /// The reason the run's one `SessionEnd` gives, if it has one.
    fn end_reason(rig: &Rig, uid: &str) -> Option<serde_json::Value> {
        let ends: Vec<serde_json::Value> = stored(rig, uid)
            .into_iter()
            .filter(|event| event["kind"] == "session_end")
            .collect();
        assert!(ends.len() <= 1, "{ends:?}");
        ends.first().map(|end| end["payload"]["reason"].clone())
    }

    /// **G6: a detached host's death (H7).** The run's link has ended with its host alive;
    /// then the host is killed while ccd runs. Once its pid is free, one pass of the
    /// hosted-run watch, which the liveness tick runs, finds it gone:
    /// its group is signalled and the run ends.
    #[tokio::test]
    async fn a_detached_hosts_death_ends_its_run_on_the_next_watch() {
        let rig = rig();
        let host = stub_host_with_child(&rig);
        let (dir, uid) = detached_run(&rig, &host).await;
        let (stub, child) = (pid_in(&dir, "stub.pid"), pid_in(&dir, "child.pid"));
        assert_eq!(kept(&rig, &uid).0, "live");
        // SAFETY: kill(2) of the stand-in host this test started, by its recorded pid.
        unsafe { libc::kill(stub, libc::SIGKILL) };
        for _ in 0..100 {
            // SAFETY: kill(2) with signal 0 only asks whether the pid is in use.
            if unsafe { libc::kill(stub, 0) } != 0 {
                break;
            }
            tokio::time::sleep(POLL).await;
        }
        rig.daemon.watch_hosted_runs().await;
        until_ended(&rig, &uid, "exited", Some(child)).await;
        let child_ran = running(child);
        if child_ran {
            // SAFETY: kill(2) of the child this test's stand-in started, by its pid.
            unsafe { libc::kill(child, libc::SIGKILL) };
        }
        assert!(!child_ran, "the host's group outlived it");
        assert_eq!(kept(&rig, &uid).0, "exited");
        assert_eq!(
            end_reason(&rig, &uid),
            Some(serde_json::json!("Stopped: its process ended"))
        );
    }

    /// **G1d (X7a): a linked Claude run is skipped by the hosted-run watch.** Its link is the
    /// host's own connection, so its end is the link's to act on, not the sweep's: with the
    /// link attached and the host gone, a pass of the watch leaves the run `live`.
    #[tokio::test]
    async fn a_linked_claude_run_is_skipped_by_the_watch() {
        let rig = rig();
        let host = stub_host_with_child(&rig);
        let (dir, uid) = detached_run(&rig, &host).await;
        let (stub, child) = (pid_in(&dir, "stub.pid"), pid_in(&dir, "child.pid"));
        let (to_link, _commands) = tokio::sync::mpsc::unbounded_channel();
        rig.daemon
            .host_link_attached(&uid, crate::state::HostLink::Claude(to_link))
            .await;
        // SAFETY: kill(2) of the stand-in host this test started, by its recorded pid.
        unsafe { libc::kill(stub, libc::SIGKILL) };
        for _ in 0..100 {
            // SAFETY: kill(2) with signal 0 only asks whether the pid is in use.
            if unsafe { libc::kill(stub, 0) } != 0 {
                break;
            }
            tokio::time::sleep(POLL).await;
        }
        rig.daemon.watch_hosted_runs().await;
        // The watch ends a run by signalling its group and waiting it out, so a run it acted
        // on leaves `live` within the ladder's 5 s; this one stays, its host's child running.
        let mut lifecycle = kept(&rig, &uid).0;
        for _ in 0..120 {
            if lifecycle != "live" {
                break;
            }
            tokio::time::sleep(POLL).await;
            lifecycle = kept(&rig, &uid).0;
        }
        let child_ran = running(child);
        if child_ran {
            // SAFETY: kill(2) of the child this test's stand-in started, by its pid.
            unsafe { libc::kill(child, libc::SIGKILL) };
        }
        assert_eq!(lifecycle, "live", "the watch acted on a run its link holds");
        assert!(
            child_ran,
            "the watch signalled the group of a run its link holds"
        );
    }

    /// The one `SessionEnd` the run has, whole.
    fn the_end(rig: &Rig, uid: &str) -> serde_json::Value {
        let ends: Vec<serde_json::Value> = stored(rig, uid)
            .into_iter()
            .filter(|event| event["kind"] == "session_end")
            .collect();
        assert_eq!(ends.len(), 1, "{ends:?}");
        ends[0]["payload"].clone()
    }

    /// Put the run in `lifecycle` as only the store knows it: no stop sent, no escalation.
    fn force_lifecycle(rig: &Rig, uid: &str, lifecycle: &str) {
        rusqlite::Connection::open(rig.root.join("events.db"))
            .unwrap()
            .execute(
                "UPDATE sessions SET lifecycle = ?2 WHERE session_uid = ?1",
                rusqlite::params![uid, lifecycle],
            )
            .unwrap();
    }

    /// `git args` in `dir`, as a test's identity; its output.
    fn git_at(dir: &Path, args: &[&str]) -> String {
        let out = std::process::Command::new(crate::git::git_bin(None).unwrap())
            .arg("-C")
            .arg(dir)
            .args(["-c", "user.name=t", "-c", "user.email=t@example.com"])
            .args(args)
            .output()
            .unwrap();
        assert!(out.status.success(), "git {args:?}: {out:?}");
        String::from_utf8(out.stdout).unwrap().trim().to_string()
    }

    /// The run `uid` moved into a linked worktree on `worktree-x`, level with its repository's
    /// `origin/main`; the main checkout, the worktree and its commit.
    fn in_an_archivable_worktree(rig: &Rig, uid: &str) -> (PathBuf, PathBuf, String) {
        let main = rig.root.join("repo");
        std::fs::create_dir(&main).unwrap();
        for args in [
            &["init", "-q", "-b", "main"][..],
            &["commit", "-q", "--allow-empty", "-m", "first"],
            &["update-ref", "refs/remotes/origin/main", "HEAD"],
            &[
                "symbolic-ref",
                "refs/remotes/origin/HEAD",
                "refs/remotes/origin/main",
            ],
            &[
                "worktree",
                "add",
                "-q",
                "-b",
                "worktree-x",
                ".claude/worktrees/x",
            ],
        ] {
            git_at(&main, args);
        }
        let worktree = main.canonicalize().unwrap().join(".claude/worktrees/x");
        let head = git_at(&worktree, &["rev-parse", "HEAD"]);
        rusqlite::Connection::open(rig.root.join("events.db"))
            .unwrap()
            .execute(
                "UPDATE sessions SET cwd = ?2 WHERE session_uid = ?1",
                rusqlite::params![uid, worktree.to_str().unwrap()],
            )
            .unwrap();
        (main, worktree, head)
    }

    fn archive_worktree_x(head: String) -> protocol::ws::GitAction {
        protocol::ws::GitAction::Archive {
            branch: "worktree-x".into(),
            head_oid: head,
        }
    }

    /// **Archive ends a live run before it removes anything**: its host is sent `stop`, the
    /// worktree is still there until the run has exited, and then the worktree and its branch go.
    #[tokio::test]
    async fn archive_ends_a_live_run_before_removing_its_worktree() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let (main, worktree, head) = in_an_archivable_worktree(&rig, &played.uid);
        let daemon = Arc::clone(&rig.daemon);
        let uid = played.uid.clone();
        let archiving = tokio::spawn(async move {
            daemon
                .git_action(&uid, "a-1", &archive_worktree_x(head))
                .await
        });
        assert!(matches!(
            next(&mut played.lines).await,
            Some(ToHost::Stop { .. })
        ));
        assert!(worktree.exists(), "nothing goes before the run has ended");
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 3, "code": 1}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        assert_eq!(
            archiving.await.unwrap(),
            protocol::ws::GitActionResult::Done {
                sha: None,
                pr: None
            }
        );
        assert!(!worktree.exists());
        assert!(git_at(&main, &["branch", "--list", "worktree-x"]).is_empty());
        stop(&played.dir);
    }

    /// **An archived run is never relaunched**: a run whose claude ended on its own is one a
    /// message relaunches, until it is archived.
    #[tokio::test]
    async fn an_archived_run_is_never_relaunched() {
        let _env = crate::ProcessEnvRead::take();
        let rig = relaunch_rig();
        let ended = ended_on_its_own(&rig).await;
        assert!(summary(&rig.daemon, &ended.uid).await.relaunchable);
        let (_, worktree, head) = in_an_archivable_worktree(&rig, &ended.uid);
        assert_eq!(
            rig.daemon
                .git_action(&ended.uid, "a-1", &archive_worktree_x(head))
                .await,
            protocol::ws::GitActionResult::Done {
                sha: None,
                pr: None
            }
        );
        assert!(!worktree.exists());
        assert_eq!(rig.daemon.store.claude_relaunch(&ended.uid).unwrap(), None);
        let after = summary(&rig.daemon, &ended.uid).await;
        assert!(after.archived && !after.relaunchable);
        stop(&ended.dir);
    }

    /// A run Archive has stopped, on a daemon whose git runs `script` first (`$*` git's arguments, `$0.d` a folder of
    /// its own): Archive still going, the run's worktree, its folder and its old host's pid.
    struct Archiving {
        rig: Rig,
        uid: String,
        archive: tokio::task::JoinHandle<protocol::ws::GitActionResult>,
        worktree: PathBuf,
        dir: PathBuf,
        old: i32,
        git_dir: PathBuf,
    }

    async fn archiving_with_git(script: &str) -> Archiving {
        let mut rig = rig();
        let (claude, _) = crate::start_session::test_claude(&rig.root);
        let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
        let git = rig.root.join("git");
        let git_dir = rig.root.join("git.d");
        std::fs::create_dir(&git_dir).unwrap();
        std::fs::write(
            &git,
            format!(
                "#!/bin/sh\n{script}\nexec '{}' \"$@\"\n",
                crate::git::git_bin(None).unwrap().display()
            ),
        )
        .unwrap();
        std::fs::set_permissions(&git, std::fs::Permissions::from_mode(0o755)).unwrap();
        rig.daemon = daemon_with(
            &rig.root,
            Config {
                claude_bin: Some(claude.display().to_string()),
                agent_host_bin: Some(host.display().to_string()),
                git_bin: Some(git.display().to_string()),
                ..Default::default()
            },
        );
        rig.daemon
            .relaunch_from
            .set((rig.root.clone(), Ok(rig.root.join("codeconnect"))))
            .unwrap();
        let mut played = live_run_on(&rig, &rig.root.join("stub-host")).await;
        let uid = played.uid.clone();
        let (_, worktree, head) = in_an_archivable_worktree(&rig, &uid);
        // Its claude's session, which a relaunch resumes, named with no turn going on.
        rusqlite::Connection::open(rig.root.join("events.db"))
            .unwrap()
            .execute(
                "UPDATE sessions SET claude_session_id = ?2 WHERE session_uid = ?1",
                [uid.as_str(), "5f0c1e2a-0000-4000-8000-000000000001"],
            )
            .unwrap();
        let (daemon, run) = (Arc::clone(&rig.daemon), uid.clone());
        let archive = tokio::spawn(async move {
            daemon
                .git_action(&run, "a-1", &archive_worktree_x(head))
                .await
        });
        assert!(matches!(
            next(&mut played.lines).await,
            Some(ToHost::Stop { .. })
        ));
        std::fs::write(git_dir.join("ending"), "").unwrap();
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 3, "code": 1}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        let old = pid_in(&played.dir, "stub.pid");
        stop(&played.dir);
        gone(old).await;
        let Played {
            dir, lines, write, ..
        } = played;
        drop((lines, write));
        until_detached(&rig.daemon, &uid).await;
        Archiving {
            rig,
            uid,
            archive,
            worktree,
            dir,
            old,
            git_dir,
        }
    }

    async fn until_exists(path: &Path) {
        let waited = Instant::now() + Duration::from_secs(20);
        while !path.exists() {
            assert!(Instant::now() < waited, "{} never came", path.display());
            tokio::time::sleep(POLL).await;
        }
    }

    /// **A message sent while Archive removes the run's worktree is refused**, and starts no agent there: the run stays
    /// ended, archived, its folder gone.
    #[tokio::test]
    async fn a_message_while_archive_removes_the_worktree_relaunches_nothing() {
        let _env = crate::ProcessEnvRead::take();
        let archiving = archiving_with_git(
            "case \" $* \" in *\" worktree remove \"*) touch \"$0.d/removing\"; sleep 3;; esac",
        )
        .await;
        let (rig, uid) = (&archiving.rig, &archiving.uid);
        until_exists(&archiving.git_dir.join("removing")).await;
        let sent = send_as_app(&rig.daemon, uid, "r-other-device", "one more thing").await;
        let archived = archiving.archive.await.unwrap();
        let after = summary(&rig.daemon, uid).await;
        assert_eq!(
            (
                kept(rig, uid).0.as_str(),
                pid_in(&archiving.dir, "stub.pid"),
                after.archived,
                archiving.worktree.exists()
            ),
            ("exited", archiving.old, true, false),
            "sent {sent:?}, archive {archived:?}"
        );
        assert_eq!(
            sent,
            SendTextResult::Refused {
                reason: "This session isn’t running, so nothing was sent.".into()
            }
        );
        assert_eq!(
            archived,
            protocol::ws::GitActionResult::Done {
                sha: None,
                pr: None
            }
        );
    }

    /// **A message that relaunches the run before Archive records it keeps its folder**: Archive, past its last read of
    /// the run, is refused `still_running`, and the run goes on, not archived.
    #[tokio::test]
    async fn a_run_relaunched_before_archive_records_it_keeps_its_worktree() {
        let _env = crate::ProcessEnvRead::take();
        let archiving = archiving_with_git(
            "case \" $* \" in *\" worktree list \"*) \
             if [ -e \"$0.d/ending\" ]; then touch \"$0.d/checking\"; sleep 3; fi;; esac",
        )
        .await;
        let (rig, uid) = (&archiving.rig, &archiving.uid);
        until_exists(&archiving.git_dir.join("checking")).await;
        let (sent, relaunched) = tokio::join!(
            send_as_app(&rig.daemon, uid, "r-other-device", "one more thing"),
            async {
                let mut relaunched = play_relaunched(&archiving.dir, archiving.old).await;
                let ToHost::Start { uuid, .. } = relaunched.start.clone() else {
                    panic!("not a start: {:?}", relaunched.start);
                };
                say(
                    &mut relaunched.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                                       "status": "done", "initialize": initialize_answer()}),
                )
                .await;
                assert_eq!(
                    next(&mut relaunched.lines).await,
                    Some(ToHost::Ack { seq: 2 })
                );
                relaunched
            }
        );
        let archived = archiving.archive.await.unwrap();
        stop(&relaunched.dir);
        assert!(
            archiving.worktree.exists(),
            "sent {sent:?}, archive {archived:?}"
        );
        assert_eq!(
            archived,
            protocol::ws::GitActionResult::Refused {
                code: protocol::ws::git_refusal::STILL_RUNNING.into(),
                detail: None
            }
        );
        assert_eq!(
            sent,
            SendTextResult::Sent {
                matched: "one more thing".into()
            }
        );
        assert!(!summary(&rig.daemon, uid).await.archived);
    }

    /// **An Archive that cannot remove the worktree leaves the run as it ended**: not archived, its folder there, and
    /// the next message relaunches it.
    #[tokio::test]
    async fn an_archive_that_cannot_remove_the_worktree_leaves_the_run_relaunchable() {
        let _env = crate::ProcessEnvRead::take();
        let archiving = archiving_with_git(
            "case \" $* \" in *\" worktree remove \"*) echo 'fatal: no' >&2; exit 1;; esac",
        )
        .await;
        assert_eq!(
            archiving.archive.await.unwrap(),
            protocol::ws::GitActionResult::Refused {
                code: protocol::ws::git_refusal::GIT_FAILED.into(),
                detail: Some("ended; fatal: no".into())
            }
        );
        assert!(archiving.worktree.exists());
        let after = summary(&archiving.rig.daemon, &archiving.uid).await;
        assert!(!after.archived && after.relaunchable);
    }

    /// **B7 G1: End run.** A live run asked to end is `stopping` and its host is sent
    /// `stop`; claude's end, mid-turn code 1, ends it "Stopped", with no exit code for an app
    /// to read as a failure. Asked again, it has already ended, and nothing more is sent.
    #[tokio::test]
    async fn a_run_asked_to_end_is_sent_stop_and_ends_stopped() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        assert_eq!(
            rig.daemon.stop_run(&played.uid).await,
            StopRunResult::Stopping
        );
        assert_eq!(kept(&rig, &played.uid).0, "stopping");
        assert!(matches!(
            next(&mut played.lines).await,
            Some(ToHost::Stop { .. })
        ));
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 3, "code": 1}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        assert_eq!(kept(&rig, &played.uid).0, "exited");
        assert_eq!(the_end(&rig, &played.uid), stopped_end());
        assert_eq!(
            rig.daemon.stop_run(&played.uid).await,
            StopRunResult::AlreadyEnded
        );
        assert_eq!(next(&mut played.lines).await, None, "nothing more is sent");
        stop(&played.dir);
    }

    /// **B7 G4, the other answers.** Two asks at once send one `stop`, and a third reads
    /// `stopping`; a run still starting and a session there is not are refused, and the
    /// starting run stays as it was.
    #[tokio::test]
    async fn a_run_is_sent_one_stop_however_often_it_is_asked() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let (first, second) = tokio::join!(
            rig.daemon.stop_run(&played.uid),
            rig.daemon.stop_run(&played.uid)
        );
        assert_eq!(
            (first, second),
            (StopRunResult::Stopping, StopRunResult::Stopping)
        );
        assert_eq!(
            rig.daemon.stop_run(&played.uid).await,
            StopRunResult::Stopping
        );
        assert!(matches!(
            next(&mut played.lines).await,
            Some(ToHost::Stop { .. })
        ));
        assert_eq!(next(&mut played.lines).await, None, "one stop only");
        stop(&played.dir);

        let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
        let cwd = rig.root.to_str().unwrap().to_string();
        let (starting, _) = begun(&rig, &cwd, &host, Trust::NotTrusted).await;
        assert!(matches!(
            rig.daemon.stop_run(&starting).await,
            StopRunResult::Refused { .. }
        ));
        assert_eq!(kept(&rig, &starting).0, "starting");
        assert!(matches!(
            rig.daemon.stop_run("no-such-session").await,
            StopRunResult::Refused { .. }
        ));
    }

    /// **B7 G5: the watch alone ends a stopping run whose host is gone.** The run is
    /// `stopping` in the store only, so no escalation runs; its host dies, and one pass of
    /// the watch ends it "Stopped".
    #[tokio::test]
    async fn a_stopping_runs_dead_host_is_ended_by_the_watch() {
        let rig = rig();
        let host = stub_host_with_child(&rig);
        let (dir, uid) = detached_run(&rig, &host).await;
        let (stub, child) = (pid_in(&dir, "stub.pid"), pid_in(&dir, "child.pid"));
        force_lifecycle(&rig, &uid, "stopping");
        // SAFETY: kill(2) of the stand-in host this test started, by its recorded pid.
        unsafe { libc::kill(stub, libc::SIGKILL) };
        for _ in 0..100 {
            // SAFETY: kill(2) with signal 0 only asks whether the pid is in use.
            if unsafe { libc::kill(stub, 0) } != 0 {
                break;
            }
            tokio::time::sleep(POLL).await;
        }
        rig.daemon.watch_hosted_runs().await;
        until_ended(&rig, &uid, "exited", Some(child)).await;
        let child_ran = running(child);
        if child_ran {
            // SAFETY: kill(2) of the child this test's stand-in started, by its pid.
            unsafe { libc::kill(child, libc::SIGKILL) };
        }
        assert!(!child_ran, "the host's group outlived it");
        assert_eq!(kept(&rig, &uid).0, "exited");
        assert_eq!(the_end(&rig, &uid), stopped_end());
    }

    /// **B7 G5b: claude's own end racing the stop.** The run turns `stopping` before its
    /// link has the stop, and claude's `exited` comes: the link's end from `live` changes
    /// nothing and is acknowledged; the host gone, the watch ends the run once, "Stopped".
    #[tokio::test]
    async fn claudes_own_end_racing_the_stop_ends_the_run_once() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        force_lifecycle(&rig, &played.uid, "stopping");
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 3, "code": 0}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        assert_eq!(kept(&rig, &played.uid).0, "stopping");
        let (uid, dir) = (played.uid.clone(), played.dir.clone());
        let host = pid_in(&dir, "stub.pid");
        drop(played);
        stop(&dir);
        for _ in 0..100 {
            // SAFETY: kill(2) with signal 0 only asks whether the pid is in use.
            if unsafe { libc::kill(host, 0) } != 0 {
                break;
            }
            tokio::time::sleep(POLL).await;
        }
        rig.daemon.watch_hosted_runs().await;
        until_ended(&rig, &uid, "exited", None).await;
        assert_eq!(the_end(&rig, &uid), stopped_end());
    }

    /// **B7 G6: a restart while stopping.** ccd stopped a working run and died before
    /// filing the host's last messages. The restarted ccd files each replayed message once,
    /// at its cursor, sends `stop` again after the first `state`, and claude's end ends the
    /// run "Stopped".
    #[tokio::test]
    async fn a_run_stopping_across_a_restart_is_sent_stop_again_and_ends() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        assert_eq!(
            rig.daemon.stop_run(&played.uid).await,
            StopRunResult::Stopping
        );
        assert!(matches!(
            next(&mut played.lines).await,
            Some(ToHost::Stop { .. })
        ));
        let (uid, dir) = (played.uid.clone(), played.dir.clone());
        let before = stored(&rig, &uid).len();
        drop(played);
        let (mut lines, mut write) = restart(&rig, &dir).await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 2 }));
        let capture = capture();
        for (index, message) in capture.iter().enumerate().take(5) {
            let seq = index as u64 + 3;
            sdk(&mut write, seq, message.clone()).await;
            assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq }));
        }
        say(
            &mut write,
            serde_json::json!({"type": "state", "seq": 8, "pending": []}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 8 }));
        assert!(matches!(next(&mut lines).await, Some(ToHost::Stop { .. })));
        say(
            &mut write,
            serde_json::json!({"type": "exited", "seq": 9, "code": 1}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 9 }));
        stop(&dir);
        assert_eq!(kept(&rig, &uid).0, "exited");
        assert_eq!(cursor(&rig, &uid), 9);
        let filed: Vec<serde_json::Value> = stored(&rig, &uid)
            .split_off(before)
            .into_iter()
            .filter(|event| event["kind"] != "session_end" && event["kind"] != "link_state")
            .collect();
        let key = SessionKey::new(&uid, &uid);
        let expected: usize = capture
            .iter()
            .take(5)
            .map(|message| protocol::sdk_map::map(&key, None, message).events.len())
            .sum();
        assert_eq!(filed.len(), expected, "each replayed message filed once");
        assert_eq!(the_end(&rig, &uid), stopped_end());
    }

    /// **B7 G6, a host that cannot answer across a restart.** A run is `stopping` and its
    /// host SIGSTOPped when ccd restarts, with no escalation of the old ccd's running. The
    /// recovered ccd's own escalation stops the host's group 10 s later, and the run ends
    /// "Stopped".
    #[tokio::test]
    async fn a_stopping_runs_frozen_host_is_stopped_by_the_recovered_daemon() {
        let rig = rig();
        let host = stub_host_with_child(&rig);
        let played = live_run_on(&rig, &host).await;
        let (uid, dir) = (played.uid.clone(), played.dir.clone());
        let (stub, child) = (pid_in(&dir, "stub.pid"), pid_in(&dir, "child.pid"));
        force_lifecycle(&rig, &uid, "stopping");
        drop(played);
        // SAFETY: kill(2) of the stand-in host this test started, by its recorded pid.
        unsafe { libc::kill(stub, libc::SIGSTOP) };
        // The test plays the host's side of the run's socket, which the kernel closes when the
        // host dies: closed here once the stand-in no longer runs, so the link's end reaches
        // the run as a dead host's does, not only the escalation's one check right after its
        // SIGKILL, which can come before the frozen host has died.
        let mut socket = Some(restart(&rig, &dir).await);
        let mut ended = false;
        for _ in 0..300 {
            if kept(&rig, &uid).0 == "exited" {
                ended = true;
                break;
            }
            if socket.is_some() && !running(stub) {
                socket = None;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        let child_ran = running(child);
        if !ended || child_ran {
            // SAFETY: kill(2) of the group of the stand-in host this test started.
            unsafe { libc::kill(-stub, libc::SIGKILL) };
        }
        assert!(ended, "the recovered daemon never ended the run");
        assert!(!child_ran, "the host's group outlived it");
        assert_eq!(the_end(&rig, &uid), stopped_end());
    }

    /// The app's `send_text` of `text` to the run `uid` as request `request_id`, as the
    /// Kit sends it.
    async fn send_as_app(
        daemon: &Arc<Daemon>,
        uid: &str,
        request_id: &str,
        text: &str,
    ) -> SendTextResult {
        let hash = protocol::hash::send_text_hash(uid, text, true);
        daemon
            .send_text(
                uid,
                text.to_string(),
                Some(request_id),
                Some(&hash),
                true,
                0,
                &[],
            )
            .await
    }

    /// The person's words the run has filed, in order.
    fn words(rig: &Rig, uid: &str) -> Vec<String> {
        stored(rig, uid)
            .into_iter()
            .filter(|event| event["kind"] == "user_message" && event["source"] == "daemon")
            .map(|event| event["payload"]["text"].as_str().unwrap().to_string())
            .collect()
    }

    /// The host's side of one `say`: it reads it, then answers `status` as message `seq`
    /// and reads ccd's ack. The say's uuid and text.
    async fn host_takes(played: &mut Played, seq: u64, status: &str) -> (String, String) {
        let Some(ToHost::Say { uuid, text }) = next(&mut played.lines).await else {
            panic!("no say reached the host");
        };
        say(
            &mut played.write,
            serde_json::json!({"type": "outcome", "seq": seq, "uuid": uuid, "status": status}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq }));
        (uuid, text)
    }

    /// A start in a sandbox: its agent is sent the person's words with GT8's line after them, as the start handler
    /// makes them, and the person's row keeps their words alone.
    #[tokio::test]
    async fn a_sandbox_starts_row_keeps_the_persons_words_and_its_agent_gets_the_line() {
        let rig = rig();
        let uid = protocol::uid::new().unwrap();
        let sandbox = crate::sandbox::Sandbox {
            session_uid: uid.clone(),
            secret: "s3cret".into(),
        };
        assert!(rig.daemon.sandbox.set(sandbox).is_ok());
        let begun = crate::store_move::Package {
            registrations: Vec::new(),
            session_uid: uid.clone(),
            at: "E2B".into(),
            session: None,
            rows: Default::default(),
            after_seq: 0,
            events: Vec::new(),
            files: Vec::new(),
        };
        rig.daemon.store.activate("m-begin", 1, &begun).unwrap();
        let sent = format!("fix the tests\n\n{}", crate::moves::NO_GITHUB);
        let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
        let cwd = rig.root.to_str().unwrap().to_string();
        let daemon = Arc::clone(&rig.daemon);
        let started = Run {
            prompt: &sent,
            ..run(&rig, "req-sandbox", &cwd, &host)
        };
        let (result, played) = tokio::join!(start(&daemon, started), async {
            let mut played = play_to_start(&rig).await;
            let uuid = played.start_uuid();
            say(
                &mut played.write,
                serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                               "status": "done", "initialize": initialize_answer()}),
            )
            .await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
            played
        });
        assert_eq!(started_uid(&result), uid);
        assert!(
            matches!(&played.start, ToHost::Start { prompt, .. } if *prompt == sent),
            "its agent is sent the line: {:?}",
            played.start
        );
        assert_eq!(words(&rig, &uid), ["fix the tests"]);
    }

    /// **B5 G1 and G9: a second message, and the first.** The start's prompt is filed as
    /// the person's words when the run goes live. A message to the live run goes to its
    /// host as `say`; once the host has taken it, the words are filed with the outcome's
    /// cursor, reach a subscribed connection, and the app is told `sent`.
    #[tokio::test]
    async fn a_message_to_a_live_run_reaches_its_host_and_the_persons_words_are_filed() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        assert_eq!(words(&rig, &played.uid), ["fix the tests"]);
        let uid = played.uid.clone();
        let mut broadcast = rig.daemon.events_tx.subscribe();
        let (result, (_, text)) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-1", "and the docs"),
            host_takes(&mut played, 3, "done")
        );
        assert_eq!(text, "and the docs");
        assert_eq!(
            result,
            SendTextResult::Sent {
                matched: "and the docs".into()
            }
        );
        assert_eq!(words(&rig, &uid), ["fix the tests", "and the docs"]);
        assert_eq!(cursor(&rig, &uid), 3);
        let listed = rig.daemon.sessions().await.unwrap();
        assert_eq!(
            listed
                .iter()
                .find(|run| run.session_uid == uid)
                .and_then(|run| run.title.as_deref()),
            Some("fix the tests"),
            "the fleet names the run by its start's prompt"
        );
        let mut live = Vec::new();
        while let Ok(event) = broadcast.try_recv() {
            if event.session_uid == uid && event.kind == EventKind::UserMessage {
                live.push(event.payload["text"].clone());
            }
        }
        assert_eq!(live, [serde_json::json!("and the docs")], "broadcast live");
        stop(&played.dir);
    }

    /// **A message tells the agent of the commits made from its Changes panel, once**: the
    /// newest five of seven, oldest first, above the words, while the person's row keeps their
    /// words; the next message carries nothing; a `/compact` goes as typed and leaves a later
    /// commit to the next message.
    #[tokio::test]
    async fn a_message_tells_the_agent_of_the_panels_commits_once() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let commit = |oid: String, files: u64| {
            PendingEvent::new(
                &SessionKey::new(&uid, &uid),
                EventKind::Notification,
                serde_json::json!({"notification_type": "committed", "oid": oid,
                                   "files": files, "message": "m"}),
                Source::Daemon,
            )
        };
        for at in 1..=7u64 {
            rig.daemon
                .ingest(commit(format!("{at}{at}{at}{at}{at}{at}{at}0ff"), at))
                .await
                .unwrap();
        }
        let (_, (_, text)) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-1", "and the docs"),
            host_takes(&mut played, 3, "done")
        );
        assert_eq!(
            text,
            "You committed 3 files · 3333333\nYou committed 4 files · 4444444\n\
             You committed 5 files · 5555555\nYou committed 6 files · 6666666\n\
             You committed 7 files · 7777777\n\nand the docs"
        );
        assert_eq!(words(&rig, &uid), ["fix the tests", "and the docs"]);

        let (_, (_, text)) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-2", "again"),
            host_takes(&mut played, 4, "done")
        );
        assert_eq!(text, "again", "told once");

        rig.daemon
            .ingest(commit("8888888fff".into(), 1))
            .await
            .unwrap();
        let (_, (_, text)) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-3", "/compact"),
            host_takes(&mut played, 5, "done")
        );
        assert_eq!(text, "/compact", "a command goes as typed");
        let (_, (_, text)) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-4", "go on"),
            host_takes(&mut played, 6, "done")
        );
        assert_eq!(text, "You committed 1 file · 8888888\n\ngo on");
        stop(&played.dir);
    }

    /// **A message a Stop drops told the agent nothing**: queued behind a running turn, it
    /// carried the commit's line, the Stop cancelled it, and the message sent after carries
    /// the line again.
    #[tokio::test]
    async fn a_dropped_message_leaves_its_commit_lines_for_the_next() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        rig.daemon
            .ingest(PendingEvent::new(
                &SessionKey::new(&uid, &uid),
                EventKind::Notification,
                serde_json::json!({"notification_type": "committed", "oid": "ccccccc111",
                                   "files": 2, "message": "m"}),
                Source::Daemon,
            ))
            .await
            .unwrap();
        turn_begins(&mut played, 3, "turn-1").await;
        let (_, (_, text)) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-1", "queued"),
            host_takes(&mut played, 4, "done")
        );
        assert_eq!(text, "You committed 2 files · ccccccc\n\nqueued");
        let cancelled = [send_uuid(&uid, "r-1")];
        let (stopped, _) =
            tokio::join!(stop_as_app(&rig.daemon, &uid, "stop-1", "turn-1"), async {
                let (uuid, _) = host_reads_stop(&mut played).await;
                host_ends_turn(&mut played, 5, &uuid, "aborted_tools", &cancelled).await;
            });
        assert!(
            matches!(stopped, protocol::ws::InterruptResult::Aborted { .. }),
            "{stopped:?}"
        );
        let (_, (_, text)) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-2", "after the stop"),
            host_takes(&mut played, 7, "done")
        );
        assert_eq!(text, "You committed 2 files · ccccccc\n\nafter the stop");
        stop(&played.dir);
    }

    /// **A file sent with a message reaches claude as its path, from the one folder claude was
    /// given to read** (minor 50). The run starts with its own uploads folder as its additional
    /// directory and no other; a message attaching a file its connection sent reaches the host
    /// as the words, then the file's path on a line after "Attached:"; one naming a file this
    /// computer does not hold is refused, and nothing reaches the host.
    #[tokio::test]
    async fn a_file_sent_with_a_message_reaches_claude_as_its_path_in_the_runs_folder() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let root = crate::uploads::root();
        let ToHost::Start { options, .. } = &played.start else {
            panic!("not a start");
        };
        assert_eq!(
            options.additional_directories,
            [root.join(&uid).to_string_lossy().into_owned()]
        );

        let ids = ["u-unknown".to_string()];
        let hash = protocol::hash::send_text_hash_with(&uid, "look", true, &ids);
        let refused = rig
            .daemon
            .send_text(&uid, "look".into(), Some("r-0"), Some(&hash), true, 7, &ids)
            .await;
        assert!(
            matches!(refused, SendTextResult::Refused { .. }),
            "{refused:?}"
        );

        assert_eq!(
            rig.daemon
                .uploads
                .put(&root, 7, &uid, "u-1", "a.png", 3, 0, b"png"),
            Ok(3)
        );
        let ids = ["u-1".to_string()];
        let hash = protocol::hash::send_text_hash_with(&uid, "look", true, &ids);
        let (result, (_, text)) = tokio::join!(
            rig.daemon
                .send_text(&uid, "look".into(), Some("r-1"), Some(&hash), true, 7, &ids),
            host_takes(&mut played, 3, "done")
        );
        let path = root.join(&uid).join("u-1").join("a.png");
        assert_eq!(text, format!("look\n\nAttached:\n{}", path.display()));
        assert!(matches!(result, SendTextResult::Sent { .. }), "{result:?}");
        assert_eq!(std::fs::read(&path).unwrap(), b"png");

        // Asked again once this computer's uploads hold nothing of it, as after a restart: the
        // record answers, and nothing reaches the host a second time.
        rig.daemon.uploads.remove_session(&root, &uid);
        let again = rig
            .daemon
            .send_text(&uid, "look".into(), Some("r-1"), Some(&hash), true, 8, &ids)
            .await;
        assert!(
            matches!(again, SendTextResult::Duplicate { .. }),
            "{again:?}"
        );
        stop(&played.dir);
    }

    /// **A file sent in the start box becomes the run's before its first message** (minor 50).
    /// A start attaching a file this connection did not finish starts nothing, records no run
    /// and leaves the finished one pending; the next start takes it: it is moved by rename into
    /// the new run's folder, and the first message carries its new path after the words.
    #[tokio::test]
    async fn a_file_sent_with_a_start_moves_into_the_new_run_before_its_first_message() {
        let rig = rig();
        let root = crate::uploads::root();
        let pending = crate::uploads::PENDING;
        assert_eq!(
            rig.daemon
                .uploads
                .put(&root, 9, pending, "s-1", "a.png", 3, 0, b"png"),
            Ok(3)
        );
        let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
        let cwd = rig.root.to_str().unwrap().to_string();

        let unknown = ["s-1".to_string(), "s-none".to_string()];
        let refused = start(
            &rig.daemon,
            Run {
                attachments: crate::uploads::Pending {
                    connection: 9,
                    ids: &unknown,
                },
                ..run(&rig, "req-refused", &cwd, &host)
            },
        )
        .await;
        assert!(
            matches!(refused, StartSessionResult::Failed { .. }),
            "{refused:?}"
        );
        assert!(root.join(pending).join("s-1").join("a.png").exists());
        assert!(rig
            .daemon
            .db
            .hosted_run_for_request("req-refused".into())
            .await
            .unwrap()
            .is_none());

        let ids = ["s-1".to_string()];
        let daemon = Arc::clone(&rig.daemon);
        let (result, played) = tokio::join!(
            start(
                &daemon,
                Run {
                    attachments: crate::uploads::Pending {
                        connection: 9,
                        ids: &ids,
                    },
                    ..run(&rig, "req-files", &cwd, &host)
                }
            ),
            async {
                let mut played = play_to_start(&rig).await;
                let uuid = played.start_uuid();
                say(
                    &mut played.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                                   "status": "done", "initialize": initialize_answer()}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
                played
            }
        );
        let uid = started_uid(&result);
        let moved = root.join(&uid).join("s-1").join("a.png");
        let ToHost::Start { prompt, .. } = &played.start else {
            panic!("not a start");
        };
        assert_eq!(
            prompt,
            &format!("fix the tests\n\nAttached:\n{}", moved.display())
        );
        assert_eq!(std::fs::read(&moved).unwrap(), b"png");
        assert!(!root.join(pending).join("s-1").exists());
        rig.daemon.uploads.close_connection(&root, 9);
        assert!(
            moved.exists(),
            "the run's file outlives the start's connection"
        );
        rig.daemon.uploads.remove_session(&root, &uid);
        stop(&played.dir);
    }

    /// **B5 G9: a refused start files no words.**
    #[tokio::test]
    async fn a_refused_start_files_no_words() {
        let rig = rig();
        let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
        let cwd = rig.root.to_str().unwrap().to_string();
        let (_, played) =
            tokio::join!(start(&rig.daemon, run(&rig, "req-1", &cwd, &host)), async {
                let mut played = play_to_start(&rig).await;
                let uuid = played.start_uuid();
                say(
                    &mut played.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                                   "status": "refused", "detail": "no"}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
                played
            });
        assert!(words(&rig, &played.uid).is_empty());
        stop(&played.dir);
    }

    /// A message `text` to the run `uid` from another run on this computer, taken into its mailbox: the sender's uid.
    async fn mail_from(daemon: &Arc<Daemon>, uid: &str, text: &str) -> String {
        let sender = protocol::uid::new().unwrap();
        let row = crate::store::SessionRow {
            session_uid: sender.clone(),
            session_id: sender.clone(),
            claude_session_id: None,
            codex_thread_id: None,
            ..daemon
                .db
                .get_session(uid.to_string())
                .await
                .unwrap()
                .unwrap()
        };
        assert_eq!(
            daemon.store.begin_run(&row, &sender, None, None).unwrap(),
            None
        );
        let status = daemon
            .send_agent_message_on(None, &sender, &format!("{uid}@this.computer"), text, None)
            .await;
        assert_eq!(
            status.state,
            protocol::ipc::MailState::Waiting,
            "{status:?}"
        );
        sender
    }

    /// The stand-in host relays a `msg_read` call `tool_use_id` as message `seq`, and reads the ack.
    async fn host_asks_to_read(played: &mut Played, seq: u64, tool_use_id: &str) {
        say(
            &mut played.write,
            serde_json::json!({"type": "permission", "seq": seq, "request": {
                "tool_use_id": tool_use_id, "tool_name": "mcp__codeconnect__msg_read",
                "input": {}, "options": {}}}),
        )
        .await;
        assert_eq!(
            past_wakes(&mut played.lines).await,
            Some(ToHost::Ack { seq })
        );
    }

    /// The host's next line past any wake: mail to an idle run wakes it whenever the wake's task runs.
    async fn past_wakes(lines: &mut Lines<BufReader<OwnedReadHalf>>) -> Option<ToHost> {
        loop {
            match next(lines).await {
                Some(ToHost::Wake { .. }) => continue,
                other => return other,
            }
        }
    }

    /// [`host_settles`] past any wake.
    async fn host_settles_past_wakes(
        lines: &mut Lines<BufReader<OwnedReadHalf>>,
        write: &mut OwnedWriteHalf,
        seq: u64,
    ) {
        let Some(ToHost::Answer { uuid, .. }) = past_wakes(lines).await else {
            panic!("no answer reached the host");
        };
        say(
            write,
            serde_json::json!({"type": "outcome", "seq": seq, "uuid": uuid, "status": "done"}),
        )
        .await;
        assert_eq!(past_wakes(lines).await, Some(ToHost::Ack { seq }));
    }

    /// The app's answer to the read card `request_id` of the run `uid`.
    async fn app_answers_read(
        daemon: &Arc<Daemon>,
        uid: &str,
        request_id: &str,
        decision: AnswerDecision,
    ) -> AnswerResult {
        let hash = protocol::hash::approval_payload_hash(
            "mcp__codeconnect__msg_read",
            &serde_json::json!({}),
        );
        daemon
            .answer(request_id, &hash, decision, Some(uid), AnsweredOn::Iphone)
            .await
    }

    /// The texts the run `uid`'s next read hands over, confirmed as read.
    async fn reads(daemon: &Arc<Daemon>, uid: &str) -> Vec<String> {
        let (offer, batch) = daemon.offer_agent_messages(uid).await.unwrap();
        daemon.read_offered_mail(&offer).await;
        batch
            .messages
            .into_iter()
            .map(|message| message.text)
            .collect()
    }

    /// The `mail` the read card `request_id` of the run in `rig` was filed with: each message's text.
    fn card_mail(rig: &Rig, uid: &str, request_id: &str) -> Option<Vec<String>> {
        let card = stored(rig, uid)
            .into_iter()
            .find(|event| {
                event["kind"] == "approval_request"
                    && event["payload"]["card"]["request_id"] == request_id
            })
            .expect("the card's event");
        card["payload"]["card"]["mail"].as_array().map(|mail| {
            mail.iter()
                .map(|message| message["text"].as_str().unwrap().to_string())
                .collect()
        })
    }

    /// **A read card shown with nothing waiting lets nothing in** (Release 4, gate 1): a message that arrives while
    /// the card is up is not what the person allowed, so the read Allow lets run hands over nothing, and the next read
    /// hands it over.
    #[tokio::test]
    async fn a_read_card_with_nothing_waiting_delivers_nothing() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        host_asks_to_read(&mut played, 3, "toolu_read").await;
        mail_from(&rig.daemon, &uid, "Arrived after the card.").await;
        let Played {
            lines, write, dir, ..
        } = &mut played;
        let (result, _) = tokio::join!(
            app_answers_read(&rig.daemon, &uid, "toolu_read", AnswerDecision::Allow),
            host_settles_past_wakes(lines, write, 4)
        );
        assert!(matches!(result, AnswerResult::Applied { .. }), "{result:?}");
        assert_eq!(reads(&rig.daemon, &uid).await, Vec::<String>::new());
        assert_eq!(reads(&rig.daemon, &uid).await, ["Arrived after the card."]);
        stop(dir);
    }

    /// **A read card shows exactly what its Allow delivers**: the messages waiting when it is raised are on it, and
    /// its read hands over those and no later one, even when the read comes before the host says the answer reached
    /// claude.
    #[tokio::test]
    async fn a_read_card_shows_and_delivers_the_same_batch() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        mail_from(&rig.daemon, &uid, "First.").await;
        mail_from(&rig.daemon, &uid, "Second.").await;
        host_asks_to_read(&mut played, 3, "toolu_read").await;
        assert_eq!(
            card_mail(&rig, &uid, "toolu_read"),
            Some(vec!["First.".to_string(), "Second.".to_string()])
        );
        mail_from(&rig.daemon, &uid, "Third, after the card.").await;
        let daemon = Arc::clone(&rig.daemon);
        let Played {
            lines, write, dir, ..
        } = &mut played;
        let (result, read) = tokio::join!(
            app_answers_read(&daemon, &uid, "toolu_read", AnswerDecision::Allow),
            async {
                // claude runs the tool as soon as it has the answer: the read reaches ccd before the host's done.
                let Some(ToHost::Answer { uuid, .. }) = past_wakes(lines).await else {
                    panic!("no answer reached the host");
                };
                let read = reads(&daemon, &uid).await;
                say(
                    write,
                    serde_json::json!({"type": "outcome", "seq": 4, "uuid": uuid, "status": "done"}),
                )
                .await;
                assert_eq!(past_wakes(lines).await, Some(ToHost::Ack { seq: 4 }));
                read
            }
        );
        assert!(matches!(result, AnswerResult::Applied { .. }), "{result:?}");
        assert_eq!(read, ["First.", "Second."]);
        assert_eq!(reads(&daemon, &uid).await, ["Third, after the card."]);
        stop(dir);
    }

    /// **A read card answered any other way leaves its messages not delivered**: denied, or withdrawn when a Stop
    /// ends its turn, the messages it showed are expired, never read and never waking the run again, and their
    /// sender is told; mail that came after it is the next read's.
    #[tokio::test]
    async fn a_read_card_denied_or_withdrawn_leaves_its_messages_not_delivered() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let sender = mail_from(&rig.daemon, &uid, "Denied.").await;
        host_asks_to_read(&mut played, 3, "toolu_deny").await;
        let Played { lines, write, .. } = &mut played;
        let (result, _) = tokio::join!(
            app_answers_read(&rig.daemon, &uid, "toolu_deny", AnswerDecision::Deny),
            host_settles_past_wakes(lines, write, 4)
        );
        assert!(matches!(result, AnswerResult::Applied { .. }), "{result:?}");
        let withdrawn = mail_from(&rig.daemon, &uid, "Withdrawn.").await;
        host_asks_to_read(&mut played, 5, "toolu_stop").await;
        assert_eq!(
            card_mail(&rig, &uid, "toolu_stop"),
            Some(vec!["Withdrawn.".to_string()])
        );
        say(
            &mut played.write,
            serde_json::json!({"type": "withdrawn", "seq": 6, "tool_use_id": "toolu_stop"}),
        )
        .await;
        assert_eq!(
            past_wakes(&mut played.lines).await,
            Some(ToHost::Ack { seq: 6 })
        );
        mail_from(&rig.daemon, &uid, "After both.").await;
        assert_eq!(reads(&rig.daemon, &uid).await, ["After both."]);
        assert!(rig
            .daemon
            .db
            .runs_with_unread_mail(protocol::time::now_unix_ms())
            .await
            .unwrap()
            .is_empty());
        for sender in [sender, withdrawn] {
            let told = rig.daemon.offer_agent_messages(&sender).await.unwrap().1;
            assert_eq!(
                told.updates
                    .iter()
                    .map(|update| update.state)
                    .collect::<Vec<_>>(),
                [protocol::ipc::MailState::Expired],
                "its sender reads that it expired unread"
            );
        }
        stop(&played.dir);
    }

    /// **A read allowed in a turn that ended without reading is no later card's**: the next card's read hands over
    /// what that card showed.
    #[tokio::test]
    async fn a_read_allowed_in_an_ended_turn_is_not_the_next_cards() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        mail_from(&rig.daemon, &uid, "One.").await;
        host_asks_to_read(&mut played, 3, "toolu_one").await;
        let Played { lines, write, .. } = &mut played;
        let (result, _) = tokio::join!(
            app_answers_read(&rig.daemon, &uid, "toolu_one", AnswerDecision::Allow),
            host_settles_past_wakes(lines, write, 4)
        );
        assert!(matches!(result, AnswerResult::Applied { .. }), "{result:?}");
        // The person stops the turn before claude reads: its turn ends.
        rig.daemon
            .ingest(PendingEvent::new(
                &SessionKey::new(&uid, &uid),
                EventKind::TurnComplete,
                serde_json::json!({}),
                Source::Daemon,
            ))
            .await
            .unwrap();
        mail_from(&rig.daemon, &uid, "Two.").await;
        host_asks_to_read(&mut played, 5, "toolu_two").await;
        assert_eq!(
            card_mail(&rig, &uid, "toolu_two"),
            Some(vec!["Two.".to_string()])
        );
        let Played {
            lines, write, dir, ..
        } = &mut played;
        let (result, _) = tokio::join!(
            app_answers_read(&rig.daemon, &uid, "toolu_two", AnswerDecision::Allow),
            host_settles_past_wakes(lines, write, 6)
        );
        assert!(matches!(result, AnswerResult::Applied { .. }), "{result:?}");
        assert_eq!(reads(&rig.daemon, &uid).await, ["Two."]);
        stop(dir);
    }

    /// **An allow sent but not confirmed still delivers its card's messages**: the host link is lost after the
    /// answer left, so it may have reached claude, and claude's read gets what the card showed.
    #[tokio::test]
    async fn an_allow_sent_but_not_confirmed_still_delivers_its_cards_messages() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        mail_from(&rig.daemon, &uid, "Shown.").await;
        host_asks_to_read(&mut played, 3, "toolu_read").await;
        mail_from(&rig.daemon, &uid, "After the card.").await;
        let Played {
            lines, write, dir, ..
        } = &mut played;
        let (result, _) = tokio::join!(
            app_answers_read(&rig.daemon, &uid, "toolu_read", AnswerDecision::Allow),
            async {
                let Some(ToHost::Answer { .. }) = past_wakes(lines).await else {
                    panic!("no answer reached the host");
                };
                write.shutdown().await.unwrap();
            }
        );
        assert!(
            matches!(result, AnswerResult::Rejected { .. }),
            "{result:?}"
        );
        assert_eq!(reads(&rig.daemon, &uid).await, ["Shown."]);
        stop(dir);
    }

    /// **A read card's messages, handed to a read that never confirmed, are unread again after a restart**, as any
    /// read's are: they are the read's own offer's, not the card's.
    #[tokio::test]
    async fn a_read_card_s_messages_handed_over_are_unread_again_after_a_restart() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        mail_from(&rig.daemon, &uid, "Handed over.").await;
        host_asks_to_read(&mut played, 3, "toolu_read").await;
        let Played {
            lines, write, dir, ..
        } = &mut played;
        let (result, _) = tokio::join!(
            app_answers_read(&rig.daemon, &uid, "toolu_read", AnswerDecision::Allow),
            host_settles_past_wakes(lines, write, 4)
        );
        assert!(matches!(result, AnswerResult::Applied { .. }), "{result:?}");
        let (_, handed) = rig.daemon.offer_agent_messages(&uid).await.unwrap();
        assert_eq!(handed.messages.len(), 1);
        // ccd stops before the read is confirmed; at its start every read's offer is unread again.
        rig.daemon.db.recover_mail().await.unwrap();
        assert_eq!(reads(&rig.daemon, &uid).await, ["Handed over."]);
        stop(dir);
    }

    /// **A read card held again shows every message its offer holds**: a card raised again after a restart, whose
    /// messages its offer kept, shows them, and its Allow delivers what it shows.
    #[tokio::test]
    async fn a_read_card_raised_again_shows_what_its_offer_holds() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        mail_from(&rig.daemon, &uid, "Kept across the restart.").await;
        // Its offer holds the message from before ccd's restart, the card itself not yet filed.
        rig.daemon
            .db
            .offer_mail(
                uid.clone(),
                crate::store::card_offer(&uid, "toolu_read"),
                protocol::time::now_unix_ms(),
            )
            .await
            .unwrap();
        host_asks_to_read(&mut played, 3, "toolu_read").await;
        assert_eq!(
            card_mail(&rig, &uid, "toolu_read"),
            Some(vec!["Kept across the restart.".to_string()])
        );
        let Played {
            lines, write, dir, ..
        } = &mut played;
        let (result, _) = tokio::join!(
            app_answers_read(&rig.daemon, &uid, "toolu_read", AnswerDecision::Allow),
            host_settles_past_wakes(lines, write, 4)
        );
        assert!(matches!(result, AnswerResult::Applied { .. }), "{result:?}");
        assert_eq!(reads(&rig.daemon, &uid).await, ["Kept across the restart."]);
        stop(dir);
    }

    /// **A send card answered any other way says its message was not sent**: the run's log has `mail_sent` for it,
    /// named by the card, with its address and words, standing at not sent.
    #[tokio::test]
    async fn a_send_card_denied_says_its_message_was_not_sent() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let input = serde_json::json!({"to": "01K1B3XQ8ZC0DE5FGH7JKMR4B0@this.computer", "text": "Hi there."});
        say(
            &mut played.write,
            serde_json::json!({"type": "permission", "seq": 3, "request": {
                "tool_use_id": "toolu_send", "tool_name": "mcp__codeconnect__msg_send",
                "input": input, "options": {}}}),
        )
        .await;
        assert_eq!(
            past_wakes(&mut played.lines).await,
            Some(ToHost::Ack { seq: 3 })
        );
        let hash = protocol::hash::approval_payload_hash("mcp__codeconnect__msg_send", &input);
        let Played {
            lines, write, dir, ..
        } = &mut played;
        let (result, _) = tokio::join!(
            rig.daemon.answer(
                "toolu_send",
                &hash,
                AnswerDecision::Deny,
                Some(&uid),
                AnsweredOn::Iphone
            ),
            host_settles_past_wakes(lines, write, 4)
        );
        assert!(matches!(result, AnswerResult::Applied { .. }), "{result:?}");
        let sent: Vec<_> = stored(&rig, &uid)
            .into_iter()
            .filter(|event| {
                event["payload"]["notification_type"] == protocol::event::notice::MAIL_SENT
            })
            .map(|event| event["payload"].clone())
            .collect();
        assert_eq!(sent.len(), 1, "{sent:?}");
        assert_eq!(
            (
                &sent[0]["message_id"],
                &sent[0]["to_uid"],
                &sent[0]["text"],
                &sent[0]["state"]
            ),
            (
                &serde_json::json!("card:toolu_send"),
                &serde_json::json!("01K1B3XQ8ZC0DE5FGH7JKMR4B0"),
                &serde_json::json!("Hi there."),
                &serde_json::json!("not_sent")
            )
        );
        stop(dir);
    }

    /// What an agent's message to the run `uid`, from another run on this computer (`studio`,
    /// as the recorded tailnet names it), is told.
    async fn mail_from_another_run(daemon: &Arc<Daemon>, uid: &str) -> protocol::ipc::MailState {
        let tailnet = protocol::tailnet::Tailnet::parse(include_str!(
            "../../../fixtures/tailscale/status-six-nodes.json"
        ))
        .unwrap();
        let sender = protocol::uid::new().unwrap();
        let row = crate::store::SessionRow {
            session_uid: sender.clone(),
            session_id: sender.clone(),
            claude_session_id: None,
            codex_thread_id: None,
            ..daemon
                .db
                .get_session(uid.to_string())
                .await
                .unwrap()
                .unwrap()
        };
        assert_eq!(
            daemon.store.begin_run(&row, &sender, None, None).unwrap(),
            None
        );
        daemon
            .send_agent_message_on(
                Some(&tailnet),
                &sender,
                &format!("{uid}@studio"),
                "hi",
                None,
            )
            .await
            .state
    }

    /// **The mail item's D1 and D2 on Claude: a hosted run takes mail from the moment its start
    /// is answered `done`.** It is kept with this build's minor, so it is listed and mail from
    /// another run on this computer waits for it. A start the host refuses is never kept, and
    /// mail for it is refused.
    #[tokio::test]
    async fn a_hosted_claude_run_takes_mail_once_live_and_a_refused_start_never_does() {
        for (status, kept, told) in [
            (
                "done",
                Some(protocol::PROTOCOL_MINOR),
                protocol::ipc::MailState::Waiting,
            ),
            ("refused", None, protocol::ipc::MailState::Refused),
        ] {
            let rig = rig();
            let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
            let cwd = rig.root.to_str().unwrap().to_string();
            let (_, played) = tokio::join!(
                start(&rig.daemon, run(&rig, "req-mail", &cwd, &host)),
                async {
                    let mut played = play_to_start(&rig).await;
                    let uuid = played.start_uuid();
                    say(
                        &mut played.write,
                        serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                                           "status": status,
                                           "initialize": (status == "done").then(initialize_answer)}),
                    )
                    .await;
                    assert_eq!(
                        next(&mut played.lines).await,
                        Some(ToHost::Ack { seq: 2 }),
                        "{status}"
                    );
                    played
                }
            );
            let minors: Vec<(String, u32)> = rig
                .daemon
                .db
                .mail_runs()
                .await
                .unwrap()
                .into_iter()
                .map(|(row, minor)| (row.session_uid, minor))
                .collect();
            assert_eq!(
                minors,
                kept.map(|minor| (played.uid.clone(), minor))
                    .into_iter()
                    .collect::<Vec<_>>(),
                "{status}"
            );
            assert_eq!(
                mail_from_another_run(&rig.daemon, &played.uid).await,
                told,
                "{status}"
            );
            stop(&played.dir);
        }
    }

    /// The stand-in host ends the running turn with claude's `result`, as message `seq`.
    async fn turn_ends(played: &mut Played, seq: u64) {
        sdk(
            &mut played.write,
            seq,
            serde_json::json!({"type": "result", "subtype": "success", "is_error": false,
                "num_turns": 1, "uuid": format!("9d1f0000-0000-4000-8000-0000000003{seq:02}"),
                "session_id": "5f0c1e2a-0000-4000-8000-000000000001"}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq }));
    }

    // ------------------------------- a hosted turn's end as a doorbell

    /// How many doorbells `capture` holds once the grace `hold` keeps is ended and `n` have
    /// rung, or 10 s have passed, and 300 ms more for any ring beyond them.
    async fn rung(
        capture: &crate::apns::CaptureSender,
        hold: &crate::push_gate::GraceHold,
        n: usize,
    ) -> usize {
        hold.end();
        let deadline = Instant::now() + Duration::from_secs(10);
        while capture.0.lock().unwrap().len() < n && Instant::now() < deadline {
            tokio::time::sleep(POLL).await;
        }
        tokio::time::sleep(Duration::from_millis(300)).await;
        capture.0.lock().unwrap().len()
    }

    /// A rig whose doorbells land in a capture, and a hosted run on it holding one approval
    /// the phone can answer, its own doorbell already rung: the decision open elsewhere a
    /// turn's end rings about.
    async fn a_decision_open_elsewhere() -> (
        Rig,
        Arc<crate::apns::CaptureSender>,
        crate::push_gate::GraceHold,
        Played,
    ) {
        let capture = Arc::new(crate::apns::CaptureSender::new());
        let rig = rig_sending(Arc::clone(&capture) as Arc<dyn crate::apns::PushSender>);
        let hold = rig.daemon.push_gate.hold_grace();
        let mut asking = live_run(&rig).await;
        host_asks(&mut asking, 3, "toolu_open", serde_json::json!({})).await;
        assert_eq!(rung(&capture, &hold, 1).await, 1, "the card's own doorbell");
        (rig, capture, hold, asking)
    }

    /// A second run in `rig`, beside the one [`live_run`] started.
    async fn another_live_run(rig: &Rig) -> Played {
        live_run_as(
            rig,
            &stub_host(rig, HOST_PROTOCOL_VERSION, None),
            "req-live-2",
        )
        .await
    }

    /// The stand-in host ends the running turn with claude's `result` naming its command
    /// `command`, as a local command's own end does, as message `seq`.
    async fn command_ends(played: &mut Played, seq: u64, command: &str) {
        sdk(
            &mut played.write,
            seq,
            serde_json::json!({"type": "result", "subtype": "success", "is_error": false,
                "num_turns": 0, "local_command": command,
                "uuid": format!("9d1f0000-0000-4000-8000-0000000005{seq:02}"),
                "session_id": "5f0c1e2a-0000-4000-8000-000000000001"}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq }));
    }

    /// **A hosted turn's end rings again about a decision still open, and about nothing
    /// else.** With nothing the phone can answer open, a Claude run's turn ending rings
    /// nothing; with an approval open on another run, it rings once more, about that
    /// approval, as a Codex turn's end does. Without it, on a Mac running only Claude, a
    /// card whose own doorbell skipped a phone that was watching when it was raised had no
    /// later occasion to ring at all.
    ///
    /// **Mutation:** take the push out of `apply_sdk` and the second leg rings nothing.
    #[tokio::test]
    async fn a_hosted_turns_end_rings_only_about_a_decision_open_elsewhere() {
        let capture = Arc::new(crate::apns::CaptureSender::new());
        let quiet = rig_sending(Arc::clone(&capture) as Arc<dyn crate::apns::PushSender>);
        let hold = quiet.daemon.push_gate.hold_grace();
        let mut played = live_run(&quiet).await;
        turn_begins(&mut played, 3, "9d1f0000-0000-4000-8000-000000000501").await;
        turn_ends(&mut played, 4).await;
        assert_eq!(rung(&capture, &hold, 0).await, 0, "with nothing open");
        stop(&played.dir);

        let (rig, capture, hold, asking) = a_decision_open_elsewhere().await;
        let mut played = another_live_run(&rig).await;
        turn_begins(&mut played, 3, "9d1f0000-0000-4000-8000-000000000502").await;
        turn_ends(&mut played, 4).await;
        assert_eq!(
            rung(&capture, &hold, 2).await,
            2,
            "the card's, then the turn's end about it"
        );
        {
            let rings = capture.0.lock().unwrap();
            let (hint, _) = rings.last().unwrap();
            assert_eq!(
                (hint.kind, hint.decisions),
                (crate::apns::PushKind::Approval, 1)
            );
            assert_eq!(
                hint.session_uid, played.uid,
                "rung by the run that finished"
            );
        }
        stop(&played.dir);
        stop(&asking.dir);
    }

    /// **Two hosted turns ending inside one dispatch grace ring once**, as two Codex turns'
    /// do: the next turn's start and end supersede the first end's doorbell, and the later,
    /// truer one rings.
    ///
    /// **Mutation:** dispatch a turn end's push without heeding progress and both ring.
    #[tokio::test]
    async fn two_hosted_turns_ending_inside_one_grace_ring_once() {
        let (rig, capture, hold, asking) = a_decision_open_elsewhere().await;
        let mut played = another_live_run(&rig).await;
        turn_begins(&mut played, 3, "9d1f0000-0000-4000-8000-000000000511").await;
        turn_ends(&mut played, 4).await;
        turn_begins(&mut played, 5, "9d1f0000-0000-4000-8000-000000000512").await;
        turn_ends(&mut played, 6).await;
        assert_eq!(
            rung(&capture, &hold, 2).await,
            2,
            "the card's, then one for both turns"
        );
        stop(&played.dir);
        stop(&asking.dir);
    }

    /// **A hosted turn that starts inside the grace silences the last one's doorbell**: the
    /// run is working again, so there is no end left to announce. That turn's own end then
    /// rings.
    ///
    /// **Mutation:** take `note_turn_running` out of `apply_sdk` and the first end rings.
    #[tokio::test]
    async fn a_hosted_turn_starting_inside_the_grace_silences_the_last_ones_doorbell() {
        let (rig, capture, hold, asking) = a_decision_open_elsewhere().await;
        let mut played = another_live_run(&rig).await;
        turn_begins(&mut played, 3, "9d1f0000-0000-4000-8000-000000000521").await;
        turn_ends(&mut played, 4).await;
        turn_begins(&mut played, 5, "9d1f0000-0000-4000-8000-000000000522").await;
        assert_eq!(
            rung(&capture, &hold, 1).await,
            1,
            "only the card's: the run went back to work"
        );
        turn_ends(&mut played, 6).await;
        assert_eq!(
            rung(&capture, &hold, 2).await,
            2,
            "the turn that started ends, and rings"
        );
        stop(&played.dir);
        stop(&asking.dir);
    }

    /// **A stopped hosted turn's end rings nothing**: the person who stopped it is the one
    /// the doorbell would reach, as a Codex turn's `interrupted` end rings nothing.
    ///
    /// **Mutation:** count a stopped turn's end as ended and it rings.
    #[tokio::test]
    async fn a_stopped_hosted_turns_end_rings_nothing() {
        let (rig, capture, hold, asking) = a_decision_open_elsewhere().await;
        let mut played = another_live_run(&rig).await;
        turn_begins(&mut played, 3, "9d1f0000-0000-4000-8000-000000000531").await;
        sdk(
            &mut played.write,
            4,
            serde_json::json!({"type": "result", "subtype": "error_during_execution",
                "is_error": true, "terminal_reason": "aborted_streaming", "num_turns": 1,
                "uuid": "9d1f0000-0000-4000-8000-000000000532",
                "session_id": "5f0c1e2a-0000-4000-8000-000000000001"}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 4 }));
        assert_eq!(rung(&capture, &hold, 1).await, 1, "only the card's");
        stop(&played.dir);
        stop(&asking.dir);
    }

    /// **A command's own end rings as any turn's end does**: `/cost`'s `result` names its
    /// command (`local_command`) and is an occasion to ring about the approval still open.
    ///
    /// **Mutation:** take the push out of `apply_sdk` and it rings nothing.
    #[tokio::test]
    async fn a_commands_own_end_rings_as_any_turns_end_does() {
        let (rig, capture, hold, asking) = a_decision_open_elsewhere().await;
        let mut played = another_live_run(&rig).await;
        turn_begins(&mut played, 3, "9d1f0000-0000-4000-8000-000000000541").await;
        command_ends(&mut played, 4, "cost").await;
        assert!(
            stored(&rig, &played.uid)
                .iter()
                .any(|event| event["kind"] == "turn_complete"
                    && event["payload"]["local_command"] == "cost"),
            "the end names its command"
        );
        assert_eq!(
            rung(&capture, &hold, 2).await,
            2,
            "the card's, then the command's end about it"
        );
        stop(&played.dir);
        stop(&asking.dir);
    }

    /// **Only a turn's end read after the host's replay rings.** A ccd that restarts is
    /// replayed the turn that ended while it was down, a turn nobody is waiting to hear of
    /// now, and it rings nothing; the run's next turn, ending once the replay's `state` has
    /// come, rings about the approval still open, as any live turn's end does.
    ///
    /// **Mutation:** ring a replayed turn's end too (`turns.replayed` dropped from
    /// `apply_sdk`'s push) and the replay rings.
    #[tokio::test]
    async fn a_turns_end_replayed_to_a_restarted_ccd_rings_nothing() {
        let (rig, _, _, asking) = a_decision_open_elsewhere().await;
        let Played {
            dir,
            uid,
            record,
            start,
            ..
        } = asking;
        let capture = Arc::new(crate::apns::CaptureSender::new());
        let daemon = daemon_sending(
            &rig.root,
            Config::default(),
            Arc::clone(&capture) as Arc<dyn crate::apns::PushSender>,
        );
        let hold = daemon.push_gate.hold_grace();
        let (_restarted, mut lines, write) = restarted_as(&rig, &dir, daemon).await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 3 }));
        let mut played = Played {
            dir,
            uid,
            record,
            start,
            lines,
            write,
        };
        turn_begins(&mut played, 4, "9d1f0000-0000-4000-8000-000000000551").await;
        turn_ends(&mut played, 5).await;
        assert_eq!(rung(&capture, &hold, 0).await, 0, "the replayed end");
        say(
            &mut played.write,
            serde_json::json!({"type": "state", "seq": 6, "pending": [
                bash_request("toolu_open", serde_json::json!({}))]}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 6 }));
        turn_begins(&mut played, 7, "9d1f0000-0000-4000-8000-000000000552").await;
        turn_ends(&mut played, 8).await;
        assert_eq!(
            rung(&capture, &hold, 1).await,
            1,
            "the live end, about the approval still open"
        );
        stop(&played.dir);
    }

    /// The text of the mail wake ccd sends the host next.
    async fn woken(lines: &mut Lines<BufReader<OwnedReadHalf>>) -> String {
        match next(lines).await {
            Some(ToHost::Wake { text, .. }) => text,
            other => panic!("no mail wake reached the host: {other:?}"),
        }
    }

    /// The line ccd sends the host within a second, if any.
    async fn sent_soon(lines: &mut Lines<BufReader<OwnedReadHalf>>) -> Option<String> {
        tokio::time::timeout(Duration::from_secs(1), lines.next_line())
            .await
            .ok()
            .and_then(Result::ok)
            .flatten()
    }

    /// How many `mail_nudge` notices the run has filed, once it has `n` or 5 s have passed:
    /// ccd files each just after it hands the wake line over.
    async fn nudges(rig: &Rig, uid: &str, n: usize) -> usize {
        let filed = || {
            stored(rig, uid)
                .iter()
                .filter(|event| {
                    event["kind"] == "notification"
                        && event["payload"]["notification_type"]
                            == protocol::event::notice::MAIL_NUDGE
                })
                .count()
        };
        for _ in 0..100 {
            if filed() >= n {
                break;
            }
            tokio::time::sleep(POLL).await;
        }
        filed()
    }

    /// The run's turn marks for the mail wake rule: its newest start and its newest end.
    fn marks(rig: &Rig, uid: &str) -> (i64, i64) {
        rusqlite::Connection::open(rig.root.join("events.db"))
            .unwrap()
            .query_row(
                "SELECT started_ms, ended_ms FROM mail_wake WHERE session_uid = ?1",
                [uid],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .unwrap()
    }

    /// **B11 T1: mail that reaches a hosted run while its turn runs wakes it once that turn
    /// has ended, never during it.** The turn starts at claude's init and ends at its
    /// `result`.
    #[tokio::test]
    async fn mail_to_a_hosted_run_mid_turn_wakes_it_once_the_turn_ends() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        turn_begins(&mut played, 3, "9d1f0000-0000-4000-8000-000000000311").await;
        assert_eq!(
            mail_from_another_run(&rig.daemon, &uid).await,
            protocol::ipc::MailState::Waiting
        );
        assert_eq!(
            sent_soon(&mut played.lines).await,
            None,
            "a wake while the turn runs"
        );
        turn_ends(&mut played, 4).await;
        assert_eq!(woken(&mut played.lines).await, crate::mail::nudge());
        stop(&played.dir);
    }

    /// **Mail to an Antigravity run mid-turn wakes it once that turn has ended.** Its turn
    /// starts with the first `acp` line of a turn not seen before and ends with the prompt's
    /// reply, so the rule reads it as a Claude run's init and `result`.
    #[tokio::test]
    async fn mail_to_an_antigravity_run_mid_turn_wakes_it_once_the_turn_ends() {
        let rig = rig();
        let (uid, mut played) = antigravity_run(&rig).await;
        let turn = played.start_uuid();
        say(
            &mut played.write,
            serde_json::json!({"type": "acp", "seq": 3, "turn": turn, "message": {"jsonrpc": "2.0",
                "method": "session/update", "params": {"sessionId": "sess-1", "update": {
                "sessionUpdate": "tool_call", "toolCallId": "call_1", "title": "cat NOTE.txt",
                "kind": "read", "status": "in_progress"}}}}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        assert_eq!(
            mail_from_another_run(&rig.daemon, &uid).await,
            protocol::ipc::MailState::Waiting
        );
        assert_eq!(
            sent_soon(&mut played.lines).await,
            None,
            "a wake while the turn runs"
        );
        say(
            &mut played.write,
            serde_json::json!({"type": "acp", "seq": 4, "turn": turn, "message": {
                "jsonrpc": "2.0", "id": 3, "result": {"stopReason": "end_turn"}}}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 4 }));
        assert_eq!(woken(&mut played.lines).await, crate::mail::nudge());
        assert_eq!(nudges(&rig, &uid, 1).await, 1);
        stop(&played.dir);
    }

    /// **B11 T2: after a person's turn, mail wakes the idle hosted run once, until the woken
    /// turn ends.** The wake is the fixed nudge, with ccd's own `mail_nudge` notice beside
    /// it; a second message while the woken turn runs sends nothing more; that turn's end,
    /// its mail still unread, lets the rule wake it again.
    #[tokio::test]
    async fn mail_wakes_an_idle_hosted_run_once_until_its_woken_turn_ends() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        turn_begins(&mut played, 3, "9d1f0000-0000-4000-8000-000000000321").await;
        turn_ends(&mut played, 4).await;
        tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-1", "and the docs"),
            host_takes(&mut played, 5, "done")
        );
        turn_begins(&mut played, 6, "9d1f0000-0000-4000-8000-000000000322").await;
        turn_ends(&mut played, 7).await;
        assert_eq!(
            mail_from_another_run(&rig.daemon, &uid).await,
            protocol::ipc::MailState::Waiting
        );
        assert_eq!(woken(&mut played.lines).await, crate::mail::nudge());
        assert_eq!(nudges(&rig, &uid, 1).await, 1);
        turn_begins(&mut played, 8, "9d1f0000-0000-4000-8000-000000000323").await;
        assert_eq!(
            mail_from_another_run(&rig.daemon, &uid).await,
            protocol::ipc::MailState::Waiting
        );
        assert_eq!(
            sent_soon(&mut played.lines).await,
            None,
            "a second wake before the woken turn ended"
        );
        turn_ends(&mut played, 9).await;
        assert_eq!(woken(&mut played.lines).await, crate::mail::nudge());
        assert_eq!(nudges(&rig, &uid, 2).await, 2);
        stop(&played.dir);
    }

    /// **B11 T3: a person's message to an idle hosted run while unread mail waits is followed
    /// by the nudge**, which claude reads in that turn. With no mail waiting, nothing follows. Mail waits unwoken once three woken
    /// turns have left it unread.
    #[tokio::test]
    async fn a_message_to_an_idle_hosted_run_with_mail_waiting_is_followed_by_the_nudge() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        turn_begins(&mut played, 3, "9d1f0000-0000-4000-8000-000000000331").await;
        turn_ends(&mut played, 4).await;
        tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-1", "and the docs"),
            host_takes(&mut played, 5, "done")
        );
        assert_eq!(
            sent_soon(&mut played.lines).await,
            None,
            "a nudge with no mail"
        );
        turn_begins(&mut played, 6, "9d1f0000-0000-4000-8000-000000000332").await;
        turn_ends(&mut played, 7).await;
        assert_eq!(
            mail_from_another_run(&rig.daemon, &uid).await,
            protocol::ipc::MailState::Waiting
        );
        for (n, seq) in [8, 10, 12].into_iter().enumerate() {
            assert_eq!(
                woken(&mut played.lines).await,
                crate::mail::nudge(),
                "wake {n}"
            );
            turn_begins(
                &mut played,
                seq,
                &format!("9d1f0000-0000-4000-8000-0000000003{seq:02}"),
            )
            .await;
            turn_ends(&mut played, seq + 1).await;
        }
        assert_eq!(sent_soon(&mut played.lines).await, None, "a fourth wake");
        tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-2", "and the tests"),
            host_takes(&mut played, 14, "done")
        );
        assert_eq!(woken(&mut played.lines).await, crate::mail::nudge());
        stop(&played.dir);
    }

    /// **B11 T4: a hosted run whose link is gone is not woken, and is woken once its host is
    /// attached again.** The wake that found no link is released; the restarted daemon's
    /// attach decides again at the end of the host's replay.
    #[tokio::test]
    async fn a_hosted_run_is_woken_for_mail_that_came_while_its_link_was_gone_once_attached_again()
    {
        let rig = rig();
        let played = live_run(&rig).await;
        let (uid, dir) = (played.uid.clone(), played.dir.clone());
        drop(played);
        for _ in 0..100 {
            if link_facts(&rig, &uid).len() == 2 {
                break;
            }
            tokio::time::sleep(POLL).await;
        }
        assert_eq!(
            mail_from_another_run(&rig.daemon, &uid).await,
            protocol::ipc::MailState::Waiting
        );
        let outstanding = || {
            rusqlite::Connection::open(rig.root.join("events.db"))
                .unwrap()
                .query_row(
                    "SELECT outstanding FROM mail_wake WHERE session_uid = ?1",
                    [&uid],
                    |row| row.get::<_, bool>(0),
                )
                .ok()
        };
        // The claim makes the row; its release, once no link took the wake, clears it.
        for _ in 0..100 {
            if outstanding() == Some(false) {
                break;
            }
            tokio::time::sleep(POLL).await;
        }
        assert_eq!(outstanding(), Some(false), "the wake that found no link");
        let (mut lines, mut write) = restart(&rig, &dir).await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 2 }));
        say(
            &mut write,
            serde_json::json!({"type": "state", "seq": 3, "pending": []}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 3 }));
        assert_eq!(woken(&mut lines).await, crate::mail::nudge());
        stop(&dir);
    }

    /// **B11 T7: a turn's end and the next turn's start in one millisecond stay in that
    /// order**, so the rule never reads the second turn as ended; a later clock is the mark.
    #[test]
    fn a_turns_end_and_the_next_start_in_one_millisecond_stay_in_order() {
        let end = next_mark(0, 1_000);
        let start = next_mark(end, 1_000);
        assert!(start > end, "the start {start} is not after the end {end}");
        assert_eq!(next_mark(start, 5_000), 5_000);
    }

    /// **B11 T7, on the link: a `result` and the next turn's init read back to back leave the
    /// next turn running for the rule**, as claude writes a queued message's turn right after
    /// the last one's end, and mail that comes while it runs wakes nothing until it ends.
    #[tokio::test]
    async fn a_result_and_the_next_init_read_back_to_back_leave_the_next_turn_running() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        turn_begins(&mut played, 3, "9d1f0000-0000-4000-8000-000000000371").await;
        let result = serde_json::json!({"type": "sdk", "seq": 4, "message": {"type": "result",
            "subtype": "success", "is_error": false, "num_turns": 1,
            "uuid": "9d1f0000-0000-4000-8000-000000000372",
            "session_id": "5f0c1e2a-0000-4000-8000-000000000001"}});
        let init = serde_json::json!({"type": "sdk", "seq": 5, "message": {"type": "system",
            "subtype": "init", "uuid": "9d1f0000-0000-4000-8000-000000000373",
            "session_id": "5f0c1e2a-0000-4000-8000-000000000001"}});
        played
            .write
            .write_all(format!("{result}\n{init}\n").as_bytes())
            .await
            .unwrap();
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 4 }));
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
        let (started, ended) = marks(&rig, &uid);
        assert!(
            started > ended,
            "the next turn reads ended: {started} <= {ended}"
        );
        assert_eq!(
            mail_from_another_run(&rig.daemon, &uid).await,
            protocol::ipc::MailState::Waiting
        );
        assert_eq!(
            sent_soon(&mut played.lines).await,
            None,
            "a wake while the next turn runs"
        );
        turn_ends(&mut played, 6).await;
        assert_eq!(woken(&mut played.lines).await, crate::mail::nudge());
        stop(&played.dir);
    }

    /// **B11 T8: a restart's replay wakes nothing before it has replayed the run's next
    /// turn.** While ccd was away the host kept turn 1's `result` and turn 2's init, and mail
    /// waits. The replayed result is marked but decides nothing, though the link reads the
    /// init a moment later; the replay's `state` finds turn 2 running; its end wakes the run.
    #[tokio::test]
    async fn a_replay_wakes_nothing_before_it_has_replayed_the_next_turn() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let (uid, dir) = (played.uid.clone(), played.dir.clone());
        turn_begins(&mut played, 3, "9d1f0000-0000-4000-8000-000000000381").await;
        assert_eq!(
            mail_from_another_run(&rig.daemon, &uid).await,
            protocol::ipc::MailState::Waiting
        );
        drop(played);
        for _ in 0..100 {
            if link_facts(&rig, &uid).len() == 2 {
                break;
            }
            tokio::time::sleep(POLL).await;
        }
        let (mut lines, mut write) = restart(&rig, &dir).await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 3 }));
        let session = "5f0c1e2a-0000-4000-8000-000000000001";
        sdk(
            &mut write,
            4,
            serde_json::json!({"type": "result", "subtype": "success", "is_error": false,
                "num_turns": 1, "uuid": "9d1f0000-0000-4000-8000-000000000382", "session_id": session}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 4 }));
        assert_eq!(sent_soon(&mut lines).await, None, "a wake in the replay");
        sdk(
            &mut write,
            5,
            serde_json::json!({"type": "system", "subtype": "init",
                "uuid": "9d1f0000-0000-4000-8000-000000000383", "session_id": session}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 5 }));
        say(
            &mut write,
            serde_json::json!({"type": "state", "seq": 6, "pending": []}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 6 }));
        assert_eq!(
            sent_soon(&mut lines).await,
            None,
            "a wake while the replayed turn runs"
        );
        sdk(
            &mut write,
            7,
            serde_json::json!({"type": "result", "subtype": "success", "is_error": false,
                "num_turns": 1, "uuid": "9d1f0000-0000-4000-8000-000000000384", "session_id": session}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 7 }));
        assert_eq!(woken(&mut lines).await, crate::mail::nudge());
        stop(&dir);
    }

    /// **B11 T9: an app's Stop of a turn while mail waits wakes nothing until the person's
    /// next turn has ended**: no wake after the Stop, no nudge
    /// with the person's next message, and one wake once that turn ends, the mail unread.
    #[tokio::test]
    async fn a_stop_while_mail_waits_wakes_nothing_until_the_persons_next_turn_ends() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        turn_begins(&mut played, 3, "turn-1").await;
        assert_eq!(
            mail_from_another_run(&rig.daemon, &uid).await,
            protocol::ipc::MailState::Waiting
        );
        let (stopped, _) =
            tokio::join!(stop_as_app(&rig.daemon, &uid, "stop-1", "turn-1"), async {
                let (uuid, _) = host_reads_stop(&mut played).await;
                host_ends_turn(&mut played, 4, &uuid, "aborted_tools", &[]).await;
            });
        assert!(
            matches!(stopped, protocol::ws::InterruptResult::Aborted { .. }),
            "{stopped:?}"
        );
        assert_eq!(
            sent_soon(&mut played.lines).await,
            None,
            "a wake after the Stop"
        );
        tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-1", "and the docs"),
            host_takes(&mut played, 6, "done")
        );
        assert_eq!(
            sent_soon(&mut played.lines).await,
            None,
            "a nudge with the person's next message"
        );
        turn_begins(&mut played, 7, "turn-2").await;
        turn_ends(&mut played, 8).await;
        assert_eq!(woken(&mut played.lines).await, crate::mail::nudge());
        stop(&played.dir);
    }

    // ------------------------------- a mail wake, as the apps are sent it

    /// The run the mail-wake fixture is emitted for, written in place of the run's own uid.
    const MAIL_WAKE_UID: &str = "01K1B3XQ8ZC0DE5FGH7CWAKE00";
    /// The one clock read in the file, replaced with a fixed stamp.
    const MAIL_WAKE_AT: &str = "2026-11-16T00:00:00.000Z";
    /// The start's uuid and the wake line's, each written in place of the one ccd minted.
    const MAIL_WAKE_START: &str = "6f1c2a5e-8b3d-4e7f-9a10-2c4d6e8f0a1b";
    const MAIL_WAKE_LINE: &str = "7a1e0c2b-3d4f-4a5b-8c6d-9e0f1a2b3c4d";
    const MAIL_WAKE: &str = include_str!("../../../fixtures/claude/mail-wake-wire.json");
    const REGENERATE_MAIL_WAKE: &str =
        "cargo test -p ccd --bin ccd -- --ignored regenerate_the_hosted_mail_wake_fixture";

    /// The events this build files for a hosted run woken for its mail, as the wire delivers
    /// them to an app, in seq order: the run's first turn, mail from another run, the wake
    /// line ccd hands its host and its `mail_nudge` notice, then the turn the wake starts as a
    /// stand-in claude plays it: its echo of the line (a replayed user message), its init, its
    /// reply, its read of the messages (as `msg_read` reads them) and its end. The run's uid is written [`MAIL_WAKE_UID`], each clock read
    /// [`MAIL_WAKE_AT`], the start's and the wake's uuids [`MAIL_WAKE_START`] and
    /// [`MAIL_WAKE_LINE`], and the line itself as the mail switch's `show` line, whichever the
    /// switch picked.
    async fn hosted_mail_wake() -> serde_json::Value {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let session = "5f0c1e2a-0000-4000-8000-000000000001";
        turn_begins(&mut played, 3, "9d1f0000-0000-4000-8000-000000000391").await;
        turn_ends(&mut played, 4).await;
        assert_eq!(
            mail_from_another_run(&rig.daemon, &uid).await,
            protocol::ipc::MailState::Waiting
        );
        let Some(ToHost::Wake { uuid, text }) = next(&mut played.lines).await else {
            panic!("no mail wake reached the host");
        };
        assert_eq!(nudges(&rig, &uid, 1).await, 1);
        for (seq, message) in [
            (
                5,
                serde_json::json!({"type": "user", "isReplay": true, "uuid": uuid, "session_id": session,
                    "message": {"role": "user", "content": text}}),
            ),
            (
                6,
                serde_json::json!({"type": "system", "subtype": "init", "session_id": session,
                    "uuid": "9d1f0000-0000-4000-8000-000000000392"}),
            ),
            (
                7,
                serde_json::json!({"type": "assistant", "uuid": "9d1f0000-0000-4000-8000-000000000393",
                    "session_id": session, "parent_tool_use_id": null,
                    "message": {"role": "assistant", "model": "claude-opus-5-5",
                        "content": [{"type": "text", "text": "I read my mail."}]}}),
            ),
        ] {
            sdk(&mut played.write, seq, message).await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq }));
        }
        // The woken turn reads its messages, as claude's `msg_read` does, so its end wakes
        // nothing more.
        let (offer, _) = rig.daemon.offer_agent_messages(&uid).await.unwrap();
        rig.daemon.read_offered_mail(&offer).await;
        turn_ends(&mut played, 8).await;
        let events = rig
            .daemon
            .db
            .events_after(uid.clone(), 0, 10_000)
            .await
            .unwrap();
        let live = pinned_summary(
            &summary(&rig.daemon, &uid).await,
            &uid,
            MAIL_WAKE_UID,
            &rig.root,
        );
        let start = played.start_uuid();
        stop(&played.dir);
        let rendered = serde_json::to_string(&events)
            .unwrap()
            .replace(&uid, MAIL_WAKE_UID)
            .replace(&start, MAIL_WAKE_START)
            .replace(&uuid, MAIL_WAKE_LINE)
            .replace(&text, protocol::ipc::MAIL_NUDGE_SHOW);
        let mut events: serde_json::Value = serde_json::from_str(&rendered).unwrap();
        for event in events.as_array_mut().unwrap() {
            let ts = &mut event["ts"];
            assert!(
                ts.as_str()
                    .and_then(protocol::time::unix_ms_from_rfc3339)
                    .is_some(),
                "ts was expected to be a clock read, and is {ts}"
            );
            *ts = MAIL_WAKE_AT.into();
        }
        serde_json::json!({ "session_hosted_live": live, "session_hosted_live_events": events })
    }

    /// **B11: a hosted run's mail wake reaches the apps as ccd's own `mail_nudge` notice, and
    /// the wake line itself as nothing; this file is what this build sends for it.**
    ///
    /// `fixtures/claude/mail-wake-wire.json` is the apps' pin for drawing a hosted Claude run's
    /// wake: the notice carries the line ccd handed the host, claude's echo of the line files
    /// no event (no row reads as the person's words), and the turn it starts follows. Gate one
    /// reads the committed bytes; gate two re-derives the file from this build and requires the
    /// same bytes.
    #[tokio::test]
    async fn the_hosted_mail_wake_fixture_is_what_this_build_emits() {
        let committed: serde_json::Value =
            serde_json::from_str(MAIL_WAKE).expect("the fixture must be JSON");
        let _: protocol::event::SessionSummary =
            serde_json::from_value(committed["session_hosted_live"].clone())
                .expect("a summary the apps decode");
        let events: Vec<protocol::event::Event> =
            serde_json::from_value(committed["session_hosted_live_events"].clone())
                .expect("Events the apps decode");
        assert_eq!(
            events.iter().map(|event| event.seq).collect::<Vec<_>>(),
            (1..=events.len() as u64).collect::<Vec<_>>(),
            "the daemon's own numbering, in order, with no holes"
        );
        let notices: Vec<_> = events
            .iter()
            .filter(|event| {
                event.kind == EventKind::Notification
                    && event.payload["notification_type"] == protocol::event::notice::MAIL_NUDGE
            })
            .collect();
        assert_eq!(notices.len(), 1, "the wake's one notice");
        assert_eq!(
            notices[0].payload["message"],
            protocol::ipc::MAIL_NUDGE_SHOW,
            "the notice carries the line"
        );
        assert!(
            !events
                .iter()
                .any(|event| event.kind == EventKind::UserMessage
                    && serde_json::to_string(&event.payload)
                        .unwrap()
                        .contains(protocol::ipc::MAIL_NUDGE_SHOW)),
            "no user_message carries the wake line"
        );
        assert!(
            events
                .iter()
                .any(|event| event.kind == EventKind::TurnComplete && event.seq > notices[0].seq),
            "the woken turn's end follows the notice"
        );
        let derived = hosted_mail_wake().await;
        assert_eq!(
            derived, committed,
            "the committed hosted mail wake no longer matches what this build emits. \
             Regenerate it: {REGENERATE_MAIL_WAKE}"
        );
        assert_eq!(
            MAIL_WAKE,
            format!("{}\n", serde_json::to_string_pretty(&derived).unwrap()),
            "the committed bytes are not this build's rendering of them (a reformat, or an edit \
             by hand). Regenerate it: {REGENERATE_MAIL_WAKE}"
        );
    }

    /// Rewrite `fixtures/claude/mail-wake-wire.json` with what this build sends.
    #[tokio::test]
    #[ignore = "generator, not a gate"]
    async fn regenerate_the_hosted_mail_wake_fixture() {
        let wire = serde_json::to_string_pretty(&hosted_mail_wake().await).unwrap();
        std::fs::write(
            concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../../fixtures/claude/mail-wake-wire.json"
            ),
            wire + "\n",
        )
        .unwrap();
    }

    /// **Decision 212 G1: the app's Clear reaches claude.** `/clear` alone, as the Clear
    /// dialog sends it and as typed, is a message: the host reads it as a `say`, and the app
    /// is told `sent`.
    #[tokio::test]
    async fn a_clear_from_the_app_reaches_the_host() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let (result, (_, text)) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-clear", "/clear"),
            host_takes(&mut played, 3, "done")
        );
        assert!(matches!(result, SendTextResult::Sent { .. }), "{result:?}");
        assert_eq!(text, "/clear");
        stop(&played.dir);
    }

    /// **212b G1: a session's start says why.** A
    /// launch's first init files its `session_start` with `source: "startup"`; a turn's later
    /// init files one with no `source`, since it starts no session.
    #[tokio::test]
    async fn a_launchs_first_init_starts_the_session_and_a_later_turns_starts_none() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        for (seq, uuid) in [
            (3u64, "9d1f0000-0000-4000-8000-0000000000a1"),
            (4, "9d1f0000-0000-4000-8000-0000000000a2"),
        ] {
            sdk(
                &mut played.write,
                seq,
                serde_json::json!({"type": "system", "subtype": "init", "uuid": uuid,
                    "session_id": "5f0c1e2a-0000-4000-8000-000000000001",
                    "model": "claude-sonnet-5-5", "permissionMode": "default"}),
            )
            .await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq }));
        }
        let sources: Vec<serde_json::Value> = stored(&rig, &played.uid)
            .into_iter()
            .filter(|event| event["kind"] == "session_start")
            .map(|event| event["payload"]["source"].clone())
            .collect();
        assert_eq!(
            sources,
            [serde_json::json!("startup"), serde_json::Value::Null]
        );
        stop(&played.dir);
    }

    // ------------------------------- a /clear, as the apps are sent it

    /// The run the clear fixture is emitted for, written in place of the run's own uid.
    const CLEAR_UID: &str = "01K1B3XQ8ZC0DE5FGH7C1EAR00";
    /// The one clock read in the file, replaced with a fixed stamp.
    const CLEAR_AT: &str = "2026-11-16T00:00:00.000Z";
    /// The start's uuid, written in place of the one ccd minted.
    const CLEAR_START: &str = "6f1c2a5e-8b3d-4e7f-9a10-2c4d6e8f0a1b";
    /// The `/clear` message's uuid, written in place of the one ccd minted.
    const CLEAR_SAY: &str = "9d3e5b7a-1c2f-4a6e-8b0d-3f5a7c9e1b2d";
    /// The session claude names after the recorded `/clear` (its line 135).
    const AFTER_CLEAR: &str = "23412b6b-2af7-41d0-bbc4-0679c536ae99";
    const HOSTED_CLEAR: &str = include_str!("../../../fixtures/claude/hosted-clear-wire.json");
    const REGENERATE_HOSTED_CLEAR: &str =
        "cargo test -p ccd --bin ccd -- --ignored regenerate_the_hosted_clear_fixture";

    /// The three commands the cleared run then takes, each the app's words, the uuid its
    /// message is written as in place of the one ccd minted, the fields claude's line for it
    /// carries besides its output, its output, and the command its end names. What claude
    /// 2.1.325 did with each in machine's fenced probes (2026-11-16): the fields and the
    /// text the probes kept, set on the recorded `/effort` line (line 131) and the clear's own
    /// end (line 136), as the probes kept no whole line. `/help`, which claude declines in an
    /// SDK session (its sentence, `unavailable_headless`, an end naming no command); `/cost`,
    /// which runs as `usage` and whose end names `cost`, its text a stand-in, as no fixture
    /// keeps a usage output; and `/config key=value`, which changes a setting and whose end
    /// names `config`.
    fn commands_after_clear() -> [(
        &'static str,
        &'static str,
        serde_json::Value,
        &'static str,
        Option<&'static str>,
    ); 3] {
        [
            (
                "/help",
                "4b7e1d2a-6c3f-4e8a-9b51-0d2f4a6c8e1b",
                serde_json::json!({"local_command_outcome": {"kind": "unavailable_headless"}}),
                "/help isn't available in this environment.",
                None,
            ),
            (
                "/cost",
                "5c8f2e3b-7d4a-4f9b-8c62-1e3a5b7d9f2c",
                serde_json::json!({"local_command_run": {"command": "usage"}}),
                "Total cost: $0.0000\nTotal duration (API): 0s",
                Some("cost"),
            ),
            (
                "/config autoCompact=false",
                "6d9a3f4c-8e5b-4a1c-9d73-2f4b6c8e0a3d",
                serde_json::json!(
                    {"local_command_run": {"command": "config", "args": "autoCompact=false"}}
                ),
                "Set Auto-compact to false",
                Some("config"),
            ),
        ]
    }

    /// **Decision 212 G2**: claude's command list as the recorded session's claude last
    /// reported it before its clear (its line 125), `/clear` sent from the app as its Clear
    /// dialog sends it, then what that claude emitted for it (its lines 133-136: the reset, the
    /// new session's init and the clear's own end) played on a live run as its host relays them.
    /// Then the [`commands_after_clear`], each sent as the app sends a message and taken by the
    /// host, claude's init for its turn (line 135's), its line and its end. Checked after: the
    /// last end leaves the run idle for the mail rule, the run's session is claude's new one,
    /// and its model and mode facts read on. Returned: the run's fleet summary and its events,
    /// as the wire delivers them to an app, the run's uid written [`CLEAR_UID`], the start's
    /// uuid [`CLEAR_START`], the messages' [`CLEAR_SAY`] and the commands' own, and each clock
    /// read [`CLEAR_AT`].
    async fn hosted_clear() -> serde_json::Value {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        sdk(&mut played.write, 3, capture()[124].clone()).await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        let (result, (say, text)) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-clear", "/clear"),
            host_takes(&mut played, 4, "done")
        );
        assert!(matches!(result, SendTextResult::Sent { .. }), "{result:?}");
        assert_eq!(text, "/clear");
        for (seq, message) in (5u64..).zip(capture().into_iter().skip(132).take(4)) {
            sdk(&mut played.write, seq, message).await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq }));
        }
        let mut says = Vec::new();
        for (n, (words, pinned, fields, output, command)) in
            commands_after_clear().into_iter().enumerate()
        {
            let seq = 9 + 4 * n as u64;
            let request = format!("r-command-{n}");
            let (result, (say, text)) = tokio::join!(
                send_as_app(&rig.daemon, &uid, &request, words),
                host_takes(&mut played, seq, "done")
            );
            assert!(matches!(result, SendTextResult::Sent { .. }), "{result:?}");
            assert_eq!(text, words);
            says.push((say, pinned));
            let mut init = capture()[134].clone();
            init["uuid"] = format!("7e0b4c5d-9f6c-4b2d-8e84-3a5c7d9f1b{n:02}").into();
            let mut line = capture()[130].clone();
            let object = line.as_object_mut().unwrap();
            object.remove("local_command_run");
            object.extend(fields.as_object().unwrap().clone());
            object.insert(
                "local_command_source".into(),
                format!("<local-command-stdout>{output}</local-command-stdout>").into(),
            );
            object.insert("session_id".into(), AFTER_CLEAR.into());
            object.insert(
                "uuid".into(),
                format!("8f1c5d6e-0a7d-4c3e-9f95-4b6d8e0a2c{n:02}").into(),
            );
            line["message"]["id"] = format!("9a2d6e7f-1b8e-4d4f-8a06-5c7e9f1b3d{n:02}").into();
            line["message"]["content"][0]["text"] = output.into();
            let mut end = capture()[135].clone();
            end["uuid"] = format!("ab3e7f80-2c9f-4e5a-9b17-6d8f0a2c4e{n:02}").into();
            end["result"] = output.into();
            match command {
                Some(command) => end["local_command"] = command.into(),
                None => {
                    end.as_object_mut().unwrap().remove("local_command");
                }
            }
            for (seq, message) in (seq + 1..).zip([init, line, end]) {
                sdk(&mut played.write, seq, message).await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq }));
            }
        }
        let (started, ended) = marks(&rig, &uid);
        assert!(
            started <= ended,
            "a turn reads running after the last command's own end: {started} > {ended}"
        );
        let session = summary(&rig.daemon, &uid).await;
        assert_eq!(session.claude_session_id.as_deref(), Some(AFTER_CLEAR));
        assert_eq!(
            session.model.as_ref().map(|fact| fact.value.as_str()),
            Some("claude-sonnet-5-5")
        );
        assert_eq!(
            session
                .permission_mode
                .as_ref()
                .map(|fact| fact.value.as_str()),
            Some("default")
        );
        let events = rig
            .daemon
            .db
            .events_after(uid.clone(), 0, 10_000)
            .await
            .unwrap();
        let live = pinned_summary(&session, &uid, CLEAR_UID, &rig.root);
        let start = played.start_uuid();
        stop(&played.dir);
        let rendered = says.iter().fold(
            serde_json::to_string(&events)
                .unwrap()
                .replace(&uid, CLEAR_UID)
                .replace(&start, CLEAR_START)
                .replace(&say, CLEAR_SAY),
            |rendered, (minted, pinned)| rendered.replace(minted.as_str(), pinned),
        );
        let mut events: serde_json::Value = serde_json::from_str(&rendered).unwrap();
        for event in events.as_array_mut().unwrap() {
            let ts = &mut event["ts"];
            assert!(
                ts.as_str()
                    .and_then(protocol::time::unix_ms_from_rfc3339)
                    .is_some(),
                "ts was expected to be a clock read, and is {ts}"
            );
            *ts = CLEAR_AT.into();
        }
        serde_json::json!({ "session_hosted_live": live, "session_hosted_live_events": events })
    }

    /// **Decision 212: a hosted run's `/clear` reaches the apps as claude makes it, and this
    /// file is what this build sends for it.** `fixtures/claude/hosted-clear-wire.json` is the
    /// apps' pin for drawing a clear on such a run: the person's words, their `/clear` last,
    /// naming the command, one "Conversation cleared" notice, then the cleared conversation's
    /// start (`source: "clear"`) and the clear's own end, naming it too, and the run's session
    /// claude's new one; then each of the [`commands_after_clear`]: the person's words, its
    /// output as an output row, and its end naming the command claude names. Gate one reads
    /// the committed bytes; gate two re-derives the file and requires the same bytes.
    #[tokio::test]
    async fn the_hosted_clear_fixture_is_what_this_build_emits() {
        let committed: serde_json::Value =
            serde_json::from_str(HOSTED_CLEAR).expect("the fixture must be JSON");
        let session: protocol::event::SessionSummary =
            serde_json::from_value(committed["session_hosted_live"].clone())
                .expect("a summary the apps decode");
        assert_eq!(session.claude_session_id.as_deref(), Some(AFTER_CLEAR));
        let events: Vec<protocol::event::Event> =
            serde_json::from_value(committed["session_hosted_live_events"].clone())
                .expect("Events the apps decode");
        assert_eq!(
            events.iter().map(|event| event.seq).collect::<Vec<_>>(),
            (1..=events.len() as u64).collect::<Vec<_>>(),
            "the daemon's own numbering, in order, with no holes"
        );
        let cleared: Vec<_> = events
            .iter()
            .filter(|event| {
                event.kind == EventKind::Notification
                    && event.payload["notification_type"]
                        == protocol::event::notice::CONVERSATION_CLEARED
            })
            .collect();
        assert_eq!(cleared.len(), 1, "one clear");
        assert_eq!(cleared[0].payload["message"], "Conversation cleared");
        assert_eq!(
            events
                .iter()
                .filter(|event| event.kind == EventKind::UserMessage && event.seq < cleared[0].seq)
                .map(|event| event.payload["text"].as_str().unwrap_or_default())
                .collect::<Vec<_>>(),
            ["fix the tests", "/clear"],
            "the person's words before the clear, their /clear last, are kept above it"
        );
        assert_eq!(
            events
                .iter()
                .filter(|event| event.kind == EventKind::UserMessage && event.seq < cleared[0].seq)
                .map(|event| event.payload.get("command").cloned())
                .collect::<Vec<_>>(),
            [None, Some(serde_json::json!("clear"))],
            "the person's /clear names the command claude reads it as; their prompt names none"
        );
        assert_eq!(
            events
                .iter()
                .filter(|event| event.kind == EventKind::TurnComplete)
                .map(|event| event.payload["local_command"].clone())
                .collect::<Vec<_>>(),
            [
                serde_json::json!("clear"),
                serde_json::Value::Null,
                serde_json::json!("cost"),
                serde_json::json!("config"),
            ],
            "the clear's own end names its command, as do /cost's and /config's; the declined \
             /help's names none"
        );
        assert_eq!(
            events
                .iter()
                .filter(|event| event.kind == EventKind::UserMessage && event.seq > cleared[0].seq)
                .filter_map(|event| {
                    event.payload["text"]
                        .as_str()
                        .map(|text| (text, event.payload.get("command").cloned()))
                })
                .collect::<Vec<_>>(),
            [
                ("/help", None),
                ("/cost", Some(serde_json::json!("cost"))),
                (
                    "/config autoCompact=false",
                    Some(serde_json::json!("config"))
                ),
            ],
            "the person's commands after the clear: one claude does not list (/help) names \
             none; one claude lists as another's alias (/cost) names the alias"
        );
        assert_eq!(
            events
                .iter()
                .filter_map(|event| event.payload.pointer("/message/content")?.as_str())
                .filter(|content| content.starts_with("<local-command-stdout>"))
                .collect::<Vec<_>>(),
            commands_after_clear()
                .iter()
                .map(|(.., output, _)| format!(
                    "<local-command-stdout>{output}</local-command-stdout>"
                ))
                .collect::<Vec<_>>(),
            "each command's output is a terminal run's output row, the declined /help's \
             sentence among them"
        );
        assert_eq!(
            events
                .iter()
                .find(|event| event.kind == EventKind::SessionStart && event.seq > cleared[0].seq)
                .map(|event| event.payload["source"].clone()),
            Some(serde_json::json!("clear")),
            "212b G2: the cleared conversation's start says so, so the apps draw no second start"
        );
        assert!(
            events
                .iter()
                .any(|event| event.kind == EventKind::TurnComplete && event.seq > cleared[0].seq),
            "the clear's own end follows it"
        );
        let derived = hosted_clear().await;
        assert_eq!(
            derived, committed,
            "the committed hosted clear no longer matches what this build emits. \
             Regenerate it: {REGENERATE_HOSTED_CLEAR}"
        );
        assert_eq!(
            HOSTED_CLEAR,
            format!("{}\n", serde_json::to_string_pretty(&derived).unwrap()),
            "the committed bytes are not this build's rendering of them (a reformat, or an edit \
             by hand). Regenerate it: {REGENERATE_HOSTED_CLEAR}"
        );
    }

    /// Rewrite `fixtures/claude/hosted-clear-wire.json` with what this build sends.
    #[tokio::test]
    #[ignore = "generator, not a gate"]
    async fn regenerate_the_hosted_clear_fixture() {
        let wire = serde_json::to_string_pretty(&hosted_clear().await).unwrap();
        std::fs::write(
            concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../../fixtures/claude/hosted-clear-wire.json"
            ),
            wire + "\n",
        )
        .unwrap();
    }

    /// The run's uid in `fixtures/claude/hosted-run-ends-wire.json`, written in place of the
    /// one ccd minted.
    const ENDS_UID: &str = "01K1B3XQ8ZC0DE5FGH7E0DS000";
    /// The host's pid an end's id names, written in place of the stand-in's.
    const ENDS_PID: &str = "4242";
    const HOSTED_RUN_ENDS: &str =
        include_str!("../../../fixtures/claude/hosted-run-ends-wire.json");
    const REGENERATE_HOSTED_RUN_ENDS: &str =
        "cargo test -p ccd --bin ccd -- --ignored regenerate_the_hosted_run_ends_fixture";

    /// **How a Claude run CodeConnect started ends, as the apps are sent it, and this file is
    /// what this build sends.** `fixtures/claude/hosted-run-ends-wire.json` is the apps' pin
    /// for each end a live run's host reports: End run's ("Stopped", with no exit code for an
    /// app to read as a failure), claude's own exit with its code, and claude killed by a
    /// signal, which has no code. Gate one reads the committed bytes; gate two re-derives the
    /// file and requires the same bytes.
    #[tokio::test]
    async fn the_hosted_run_ends_fixture_is_what_this_build_emits() {
        let committed: serde_json::Value =
            serde_json::from_str(HOSTED_RUN_ENDS).expect("the fixture must be JSON");
        let end = |key: &str| -> protocol::event::Event {
            serde_json::from_value(committed[key].clone()).expect("an Event the apps decode")
        };
        for (key, payload) in [
            ("session_end_stopped", stopped_end()),
            (
                "session_end_exited",
                serde_json::json!({"exit_code": 1, "reason": PROCESS_ENDED}),
            ),
            (
                "session_end_signalled",
                serde_json::json!({"exit_code": null, "signal": "SIGKILL", "reason": PROCESS_ENDED}),
            ),
        ] {
            assert_eq!(end(key).kind, EventKind::SessionEnd, "{key}");
            assert_eq!(end(key).payload, payload, "{key}");
        }
        let derived = hosted_run_ends().await;
        assert_eq!(
            derived, committed,
            "the committed hosted run ends no longer match what this build emits. \
             Regenerate them: {REGENERATE_HOSTED_RUN_ENDS}"
        );
        assert_eq!(
            HOSTED_RUN_ENDS,
            format!("{}\n", serde_json::to_string_pretty(&derived).unwrap()),
            "the committed bytes are not this build's rendering of them (a reformat, or an edit \
             by hand). Regenerate them: {REGENERATE_HOSTED_RUN_ENDS}"
        );
    }

    /// Rewrite `fixtures/claude/hosted-run-ends-wire.json` with what this build sends.
    #[tokio::test]
    #[ignore = "generator, not a gate"]
    async fn regenerate_the_hosted_run_ends_fixture() {
        let wire = serde_json::to_string_pretty(&hosted_run_ends().await).unwrap();
        std::fs::write(
            concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../../fixtures/claude/hosted-run-ends-wire.json"
            ),
            wire + "\n",
        )
        .unwrap();
    }

    /// Each end of a live run on a stand-in host, its one `SessionEnd` as the wire delivers it
    /// to an app: asked to end, then claude's exit (code 1, as claude stopped mid-turn ends);
    /// claude's own exit, code 1; and claude killed by SIGKILL. The run's uid is written
    /// [`ENDS_UID`], the host's pid in the end's id [`ENDS_PID`], and the clock read
    /// [`CLEAR_AT`].
    async fn hosted_run_ends() -> serde_json::Value {
        let mut ends = serde_json::Map::new();
        for (key, asked_to_end, exited) in [
            (
                "session_end_stopped",
                true,
                serde_json::json!({"type": "exited", "seq": 3, "code": 1}),
            ),
            (
                "session_end_exited",
                false,
                serde_json::json!({"type": "exited", "seq": 3, "code": 1}),
            ),
            (
                "session_end_signalled",
                false,
                serde_json::json!({"type": "exited", "seq": 3, "signal": "SIGKILL"}),
            ),
        ] {
            let rig = rig();
            let mut played = live_run(&rig).await;
            let uid = played.uid.clone();
            if asked_to_end {
                assert_eq!(rig.daemon.stop_run(&uid).await, StopRunResult::Stopping);
                assert!(matches!(
                    next(&mut played.lines).await,
                    Some(ToHost::Stop { .. })
                ));
            }
            say(&mut played.write, exited).await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
            assert_eq!(kept(&rig, &uid).0, "exited", "{key}");
            let events = rig
                .daemon
                .db
                .events_after(uid.clone(), 0, 10_000)
                .await
                .unwrap();
            stop(&played.dir);
            let ended: Vec<_> = events
                .iter()
                .filter(|event| event.kind == EventKind::SessionEnd)
                .collect();
            assert_eq!(ended.len(), 1, "{key}: one end");
            let rendered = serde_json::to_string(ended[0])
                .unwrap()
                .replace(&uid, ENDS_UID);
            let mut end: serde_json::Value = serde_json::from_str(&rendered).unwrap();
            let id = end["source_event_id"].as_str().unwrap_or_default();
            assert!(
                id.strip_prefix(&format!("exit:{ENDS_UID}:"))
                    .is_some_and(|pid| !pid.is_empty() && pid.bytes().all(|b| b.is_ascii_digit())),
                "{key}: the end's id names the launch's pid, and is {id}"
            );
            end["source_event_id"] = format!("exit:{ENDS_UID}:{ENDS_PID}").into();
            let ts = &mut end["ts"];
            assert!(
                ts.as_str()
                    .and_then(protocol::time::unix_ms_from_rfc3339)
                    .is_some(),
                "ts was expected to be a clock read, and is {ts}"
            );
            *ts = CLEAR_AT.into();
            ends.insert(key.into(), end);
        }
        serde_json::Value::Object(ends)
    }

    /// **B5 G2: retries.** The same request asked again while its first send waits for
    /// the host is not sent twice; once the host has taken it, it is answered `duplicate`,
    /// with nothing sent and no second row; the same id with other words is refused;
    /// another id with the same words is a second message.
    #[tokio::test]
    async fn a_retried_message_is_answered_from_its_first_send() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let (first, ()) = tokio::join!(send_as_app(&rig.daemon, &uid, "r-1", "again"), async {
            let Some(ToHost::Say { uuid, .. }) = next(&mut played.lines).await else {
                panic!("no say reached the host");
            };
            assert!(
                matches!(
                    send_as_app(&rig.daemon, &uid, "r-1", "again").await,
                    SendTextResult::Indeterminate { .. }
                ),
                "asked again at once"
            );
            say(
                &mut played.write,
                serde_json::json!({"type": "outcome", "seq": 3, "uuid": uuid, "status": "done"}),
            )
            .await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        });
        assert!(matches!(first, SendTextResult::Sent { .. }));
        assert!(matches!(
            send_as_app(&rig.daemon, &uid, "r-1", "again").await,
            SendTextResult::Duplicate { .. }
        ));
        assert!(matches!(
            send_as_app(&rig.daemon, &uid, "r-1", "other words").await,
            SendTextResult::Refused { .. }
        ));
        assert_eq!(next(&mut played.lines).await, None, "nothing sent again");
        let (second, _) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-2", "again"),
            host_takes(&mut played, 4, "done")
        );
        assert!(matches!(second, SendTextResult::Sent { .. }));
        assert_eq!(words(&rig, &uid), ["fix the tests", "again", "again"]);
        stop(&played.dir);
    }

    /// **B5 G3, B8 G4: what a run started in a host does not take.** A bare `/model` or
    /// `/effort` and `/status` are refused, and nothing is sent, claimed or filed; a
    /// message that only mentions a command, `/usage`, `/cost` and `/model opus` are
    /// messages.
    #[tokio::test]
    async fn what_a_hosted_run_does_not_take_is_refused_and_nothing_is_sent() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let refused = |result: SendTextResult| match result {
            SendTextResult::Refused { reason } => reason,
            other => panic!("not refused: {other:?}"),
        };
        assert_eq!(
            refused(send_as_app(&rig.daemon, &uid, "m", "/model").await),
            "/model’s screen isn’t available in this session; nothing was changed."
        );
        assert_eq!(
            refused(send_as_app(&rig.daemon, &uid, "f", "/effort").await),
            "/effort’s screen isn’t available in this session; nothing was changed."
        );
        assert_eq!(
            refused(send_as_app(&rig.daemon, &uid, "st", "/status").await),
            "Claude doesn’t offer /status in this session."
        );
        let staged = protocol::hash::send_text_hash(&uid, "half", false);
        refused(
            rig.daemon
                .send_text(&uid, "half".into(), Some("s"), Some(&staged), false, 0, &[])
                .await,
        );
        refused(send_as_app(&rig.daemon, &uid, "e", "  ").await);
        refused(
            rig.daemon
                .send_text(&uid, "no id".into(), None, None, true, 0, &[])
                .await,
        );
        assert_eq!(next(&mut played.lines).await, None, "nothing sent");
        let (result, (_, text)) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-1", "why did /clear not run?"),
            host_takes(&mut played, 3, "done")
        );
        assert!(matches!(result, SendTextResult::Sent { .. }));
        assert_eq!(text, "why did /clear not run?");
        for (seq, command) in [(4, "/usage"), (5, "/cost"), (6, "/model opus")] {
            let (result, (_, text)) = tokio::join!(
                send_as_app(&rig.daemon, &uid, command, command),
                host_takes(&mut played, seq, "done")
            );
            assert!(matches!(result, SendTextResult::Sent { .. }), "{result:?}");
            assert_eq!(text, command);
        }
        for (lifecycle, request_id) in [("stopping", "r-2"), ("exited", "r-3")] {
            force_lifecycle(&rig, &uid, lifecycle);
            assert_eq!(
                refused(send_as_app(&rig.daemon, &uid, request_id, "late").await),
                "This session isn’t running, so nothing was sent."
            );
            assert!(
                matches!(
                    send_as_app(&rig.daemon, &uid, "r-1", "why did /clear not run?").await,
                    SendTextResult::Duplicate { .. }
                ),
                "a retry once {lifecycle} is answered from its send"
            );
        }
        assert_eq!(next(&mut played.lines).await, None, "nothing sent");
        assert_eq!(
            words(&rig, &uid),
            [
                "fix the tests",
                "why did /clear not run?",
                "/usage",
                "/cost",
                "/model opus"
            ]
        );
        assert!(
            rig.daemon
                .db
                .host_sends(uid.clone())
                .await
                .unwrap()
                .is_empty(),
            "nothing left claimed"
        );
        stop(&played.dir);
    }

    /// **B5 G3: a run whose link is down** refuses a message, and keeps no claim of it.
    #[tokio::test]
    async fn a_message_to_a_run_whose_link_is_down_is_refused() {
        let rig = rig();
        let (dir, uid) = detached_run(&rig, &stub_host(&rig, HOST_PROTOCOL_VERSION, None)).await;
        assert!(matches!(
            send_as_app(&rig.daemon, &uid, "r-1", "hello").await,
            SendTextResult::Refused { .. }
        ));
        assert!(rig
            .daemon
            .db
            .host_sends(uid.clone())
            .await
            .unwrap()
            .is_empty());
        stop(&dir);
    }

    /// **B5 G4: the link ends before the host's outcome:** the app is told the message is
    /// not confirmed, and no words are filed. A retry is answered the same, from its send,
    /// though the link is down.
    #[tokio::test]
    async fn a_message_whose_link_ends_before_its_outcome_is_not_confirmed() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let dir = played.dir.clone();
        let (result, ()) = tokio::join!(send_as_app(&rig.daemon, &uid, "r-1", "lost"), async {
            assert!(matches!(
                next(&mut played.lines).await,
                Some(ToHost::Say { .. })
            ));
            drop(played);
        });
        assert_eq!(
            result,
            SendTextResult::Indeterminate {
                reason: "The computer lost the session before the message was confirmed; it \
                         may or may not have reached Claude."
                    .into()
            }
        );
        assert!(matches!(
            send_as_app(&rig.daemon, &uid, "r-1", "lost").await,
            SendTextResult::Indeterminate { .. }
        ));
        assert_eq!(words(&rig, &uid), ["fix the tests"]);
        stop(&dir);
    }

    /// **B5 G3 and G7: a message that crosses End run.** The host no longer takes it once
    /// its run is stopping, and refuses it: the app is told nothing was sent, no words are
    /// filed, the claim is let go, and the run stays `stopping`.
    #[tokio::test]
    async fn a_message_crossing_a_stop_is_refused_and_files_nothing() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let (result, ()) = tokio::join!(send_as_app(&rig.daemon, &uid, "r-1", "late"), async {
            let Some(ToHost::Say { uuid, .. }) = next(&mut played.lines).await else {
                panic!("no say reached the host");
            };
            assert_eq!(rig.daemon.stop_run(&uid).await, StopRunResult::Stopping);
            assert!(matches!(
                next(&mut played.lines).await,
                Some(ToHost::Stop { .. })
            ));
            say(
                &mut played.write,
                serde_json::json!({"type": "outcome", "seq": 3, "uuid": uuid,
                                   "status": "refused"}),
            )
            .await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        });
        assert_eq!(
            result,
            SendTextResult::Refused {
                reason: "This session stopped taking messages; nothing was sent.".into()
            }
        );
        assert_eq!(words(&rig, &uid), ["fix the tests"]);
        assert!(rig
            .daemon
            .db
            .host_sends(uid.clone())
            .await
            .unwrap()
            .is_empty());
        assert_eq!(kept(&rig, &uid).0, "stopping");
        assert_eq!(cursor(&rig, &uid), 3);
        stop(&played.dir);
    }

    /// **B5 G4: an outcome later than the wait.** The app is told the message is not
    /// confirmed; the host's outcome, when it comes, still files the words once, and the
    /// retry is then answered `duplicate`.
    #[tokio::test]
    async fn a_late_outcome_still_files_the_words_once() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let (result, uuid) = tokio::join!(send_as_app(&rig.daemon, &uid, "r-1", "slow"), async {
            let Some(ToHost::Say { uuid, .. }) = next(&mut played.lines).await else {
                panic!("no say");
            };
            uuid
        });
        assert!(matches!(result, SendTextResult::Indeterminate { .. }));
        say(
            &mut played.write,
            serde_json::json!({"type": "outcome", "seq": 3, "uuid": uuid, "status": "done"}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        assert_eq!(words(&rig, &uid), ["fix the tests", "slow"]);
        assert!(matches!(
            send_as_app(&rig.daemon, &uid, "r-1", "slow").await,
            SendTextResult::Duplicate { .. }
        ));
        stop(&played.dir);
    }

    /// **B5 G5: a restart.** ccd died after the host took a message and before its outcome
    /// was committed: the restarted ccd, holding nothing of it in memory, files the words
    /// from the replayed outcome, and the retry is answered `duplicate`. A message sent
    /// while the host replays goes to it as any other. A message claimed and never sent is
    /// not confirmed, and is not sent again.
    #[tokio::test]
    async fn a_message_taken_before_a_restart_is_filed_from_the_replay() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let dir = played.dir.clone();
        let (lost, uuid) = tokio::join!(send_as_app(&rig.daemon, &uid, "r-1", "kept"), async {
            let Some(ToHost::Say { uuid, .. }) = next(&mut played.lines).await else {
                panic!("no say");
            };
            drop(played);
            uuid
        });
        assert!(matches!(lost, SendTextResult::Indeterminate { .. }));
        let (restarted, mut lines, mut write) = restarted(&rig, &dir).await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 2 }));
        let (meanwhile, ()) =
            tokio::join!(send_as_app(&restarted, &uid, "r-3", "meanwhile"), async {
                let Some(ToHost::Say { uuid: new, .. }) = next(&mut lines).await else {
                    panic!("no say during the replay");
                };
                for (seq, uuid) in [(3, &uuid), (4, &new)] {
                    say(
                        &mut write,
                        serde_json::json!({"type": "outcome", "seq": seq, "uuid": uuid,
                                           "status": "done"}),
                    )
                    .await;
                    assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq }));
                }
            });
        assert_eq!(
            meanwhile,
            SendTextResult::Sent {
                matched: "meanwhile".into()
            }
        );
        assert!(matches!(
            send_as_app(&restarted, &uid, "r-1", "kept").await,
            SendTextResult::Duplicate { .. }
        ));
        assert_eq!(words(&rig, &uid), ["fix the tests", "kept", "meanwhile"]);
        let hash = protocol::hash::send_text_hash(&uid, "never sent", true);
        rig.daemon
            .db
            .claim_text_mutation(
                uid.clone(),
                "r-2".into(),
                hash,
                Some("never sent".into()),
                protocol::time::now_rfc3339(),
            )
            .await
            .unwrap();
        assert!(matches!(
            send_as_app(&restarted, &uid, "r-2", "never sent").await,
            SendTextResult::Indeterminate { .. }
        ));
        stop(&dir);
    }

    /// claude's permission request for one Bash call, as its host relays it.
    fn bash_request(tool_use_id: &str, options: serde_json::Value) -> serde_json::Value {
        serde_json::json!({"tool_use_id": tool_use_id, "tool_name": "Bash",
                           "input": {"command": "ls"}, "options": options})
    }

    /// The hash a card for that call carries.
    fn bash_hash() -> String {
        protocol::hash::approval_payload_hash("Bash", &serde_json::json!({"command": "ls"}))
    }

    /// The stand-in host relays the request `tool_use_id` as message `seq` and reads the ack.
    async fn host_asks(
        played: &mut Played,
        seq: u64,
        tool_use_id: &str,
        options: serde_json::Value,
    ) {
        say(
            &mut played.write,
            serde_json::json!({"type": "permission", "seq": seq,
                               "request": bash_request(tool_use_id, options)}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq }));
    }

    /// The app's answer to the card `request_id` of the run `uid`, from an iPhone.
    async fn app_answers(
        daemon: &Arc<Daemon>,
        uid: &str,
        request_id: &str,
        decision: AnswerDecision,
    ) -> AnswerResult {
        daemon
            .answer(
                request_id,
                &bash_hash(),
                decision,
                Some(uid),
                AnsweredOn::Iphone,
            )
            .await
    }

    /// The host's side of one answer, on `lines` and `write`: it reads the answer, answers
    /// `status` as message `seq` and reads the ack. The answer's uuid and decision.
    async fn host_settles(
        lines: &mut Lines<BufReader<OwnedReadHalf>>,
        write: &mut OwnedWriteHalf,
        seq: u64,
        status: &str,
    ) -> (String, protocol::host::Decision) {
        let Some(ToHost::Answer { uuid, decision, .. }) = next(lines).await else {
            panic!("no answer reached the host");
        };
        say(
            write,
            serde_json::json!({"type": "outcome", "seq": seq, "uuid": uuid, "status": status}),
        )
        .await;
        assert_eq!(next(lines).await, Some(ToHost::Ack { seq }));
        (uuid, decision)
    }

    /// The run's open cards, as the fleet lists them.
    async fn cards(daemon: &Daemon, uid: &str) -> (Vec<String>, Vec<String>) {
        let listed = summary(daemon, uid).await;
        let pending = listed
            .pending
            .into_iter()
            .map(|card| card.request_id)
            .collect();
        (listed.blocked_on, pending)
    }

    /// How many cards of the run `uid` are kept for a restart.
    fn kept_cards(rig: &Rig, uid: &str) -> i64 {
        rusqlite::Connection::open(rig.root.join("events.db"))
            .unwrap()
            .query_row(
                "SELECT COUNT(*) FROM pending_approvals WHERE session_uid = ?1",
                [uid],
                |row| row.get(0),
            )
            .unwrap()
    }

    /// **B6 G1: a host's permission request is a card.** It is filed by the daemon with
    /// the host's cursor before its ack, listed as pending and as what the run is blocked
    /// on, with the hash a hook card of the same call carries, held for the apps, and kept
    /// for a restart; and the link stays up for the next request.
    #[tokio::test]
    async fn a_hosts_permission_request_is_a_card_the_apps_can_answer() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        host_asks(&mut played, 3, "toolu_1", serde_json::json!({})).await;
        assert_eq!(cursor(&rig, &uid), 3);
        assert_eq!(
            cards(&rig.daemon, &uid).await,
            (vec!["toolu_1".to_string()], vec!["toolu_1".to_string()])
        );
        let filed = stored(&rig, &uid);
        let card = filed
            .iter()
            .find(|event| event["kind"] == "approval_request")
            .expect("the card's event");
        assert_eq!(card["source"], "daemon");
        assert_eq!(card["source_event_id"], "perm:toolu_1");
        assert_eq!(card["payload"]["card"]["payload_hash"], bash_hash());
        assert_eq!(card["payload"]["card"]["question_hold"], "held");
        assert_eq!(kept_cards(&rig, &uid), 1);
        host_asks(&mut played, 4, "toolu_2", serde_json::json!({})).await;
        assert_eq!(kept_cards(&rig, &uid), 2);
        stop(&played.dir);
    }

    /// **B6 G2 and G6: allow.** The app's Allow goes to the host as `answer`; once the host
    /// says it reached claude, the answer is recorded and its card closes in one
    /// transaction with the cursor, and the app is told it applied, confirmed rather than
    /// only sent. The same answer again is a duplicate.
    #[tokio::test]
    async fn an_allow_applies_once_the_host_says_it_reached_claude() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        host_asks(&mut played, 3, "toolu_1", serde_json::json!({})).await;
        let Played {
            lines, write, dir, ..
        } = &mut played;
        let (result, (_, decision)) = tokio::join!(
            app_answers(&rig.daemon, &uid, "toolu_1", AnswerDecision::Allow),
            host_settles(lines, write, 4, "done")
        );
        assert_eq!(
            decision,
            protocol::host::Decision::Allow {
                updated_input: None,
                updated_permissions: None,
                structured_answers: None,
            }
        );
        let AnswerResult::Applied { outcome } = result else {
            panic!("not applied: {result:?}");
        };
        assert!(!outcome.indeterminate);
        assert_eq!(outcome.applied_via, AnswerPath::HookReturn);
        assert_eq!(outcome.answered_on, Some(AnsweredOn::Iphone));
        assert_eq!(cards(&rig.daemon, &uid).await, (vec![], vec![]));
        assert_eq!(kept_cards(&rig, &uid), 0);
        assert_eq!(cursor(&rig, &uid), 4);
        let resolved = stored(&rig, &uid)
            .into_iter()
            .find(|event| event["kind"] == "approval_resolved")
            .expect("the card's resolution");
        assert_eq!(resolved["source_event_id"], "resolved:toolu_1");
        assert!(matches!(
            app_answers(&rig.daemon, &uid, "toolu_1", AnswerDecision::Allow).await,
            AnswerResult::Duplicate { .. }
        ));
        assert_eq!(next(lines).await, None, "nothing sent again");
        stop(dir);
    }

    /// **B6 G3: deny.** A deny of the main conversation's call also ends its turn; a
    /// subagent's (`agentID`) does not; a deny with a reason carries it to claude and does
    /// not end the turn.
    #[tokio::test]
    async fn a_deny_ends_the_main_turn_but_not_a_subagents_and_a_reason_reaches_claude() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let cases = [
            (
                "toolu_main",
                serde_json::json!({}),
                AnswerDecision::Deny,
                true,
                None,
            ),
            (
                "toolu_sub",
                serde_json::json!({"agentID": "agent-1"}),
                AnswerDecision::Deny,
                false,
                None,
            ),
            (
                "toolu_why",
                serde_json::json!({}),
                AnswerDecision::Text {
                    text: "not that file".into(),
                },
                false,
                Some("not that file"),
            ),
        ];
        let mut seq = 3;
        for (request_id, options, answer, interrupts, reason) in cases {
            host_asks(&mut played, seq, request_id, options).await;
            let Played { lines, write, .. } = &mut played;
            let (result, (_, decision)) = tokio::join!(
                app_answers(&rig.daemon, &uid, request_id, answer),
                host_settles(lines, write, seq + 1, "done")
            );
            assert!(
                matches!(result, AnswerResult::Applied { .. }),
                "{request_id}"
            );
            let protocol::host::Decision::Deny { message, interrupt } = decision else {
                panic!("{request_id}: not a deny");
            };
            assert_eq!(interrupt, interrupts, "{request_id}");
            if let Some(reason) = reason {
                assert!(message.ends_with(reason), "{request_id}: {message}");
            }
            seq += 2;
        }
        stop(&played.dir);
    }

    /// **A run claude says a request of was refused at a usage limit says which (minor 65), until its next turn**: a
    /// `rate_limit_event` `rejected` names it by its `rateLimitType` (`seven_day_opus`: the weekly Opus), or credits by
    /// its `errorCode`; an `allowed` one names none, nor a `rejected` one whose extra usage is allowed; the next turn's
    /// init clears it.
    #[tokio::test]
    async fn a_refused_rate_limit_event_marks_the_run_at_its_limit_until_its_next_turn() {
        use protocol::event::LimitKind;
        async fn limit_is(
            daemon: &Daemon,
            uid: &str,
            want: Option<protocol::event::LimitKind>,
            why: &str,
        ) {
            let deadline = Instant::now() + Duration::from_secs(10);
            loop {
                let sessions = daemon.sessions().await.unwrap();
                let run = sessions.iter().find(|run| run.session_uid == uid).unwrap();
                let which = run.limit.as_ref().map(|limit| limit.which);
                if which == want {
                    return;
                }
                assert!(Instant::now() < deadline, "{why}: {which:?}");
                tokio::time::sleep(POLL).await;
            }
        }
        let _env = crate::ProcessEnvRead::take();
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        async fn say_sdk(played: &mut Played, seq: &mut u64, message: serde_json::Value) {
            sdk(&mut played.write, *seq, message).await;
            assert_eq!(
                next(&mut played.lines).await,
                Some(ToHost::Ack { seq: *seq })
            );
            *seq += 1;
        }
        let mut seq = 3;
        let event = |info: serde_json::Value| {
            serde_json::json!({"type": "rate_limit_event", "uuid": "9d1f0000-0000-4000-8000-0000000003a1",
                "session_id": "5f0c1e2a-0000-4000-8000-000000000001", "rate_limit_info": info})
        };
        let init = |uuid: &str| {
            let mut init = init_in(&rig.root);
            init["uuid"] = uuid.into();
            init
        };
        say_sdk(
            &mut played,
            &mut seq,
            init("9d1f0000-0000-4000-8000-0000000003b1"),
        )
        .await;
        say_sdk(
            &mut played,
            &mut seq,
            event(serde_json::json!({"status": "allowed", "rateLimitType": "five_hour"})),
        )
        .await;
        limit_is(&rig.daemon, &uid, None, "an allowed request names no limit").await;
        say_sdk(
            &mut played,
            &mut seq,
            event(
                serde_json::json!({"status": "rejected", "rateLimitType": "five_hour",
                "overageStatus": "allowed", "isUsingOverage": true}),
            ),
        )
        .await;
        limit_is(
            &rig.daemon,
            &uid,
            None,
            "a window refused but extra usage allowed: the run goes on",
        )
        .await;
        say_sdk(
            &mut played,
            &mut seq,
            event(
                serde_json::json!({"status": "rejected", "rateLimitType": "five_hour",
            "resetsAt": 1795928400}),
            ),
        )
        .await;
        limit_is(
            &rig.daemon,
            &uid,
            Some(LimitKind::FiveHour),
            "refused at the 5-hour",
        )
        .await;
        say_sdk(
            &mut played,
            &mut seq,
            init("9d1f0000-0000-4000-8000-0000000003b2"),
        )
        .await;
        limit_is(&rig.daemon, &uid, None, "the next turn clears it").await;
        say_sdk(
            &mut played,
            &mut seq,
            event(
                serde_json::json!({"status": "rejected", "rateLimitType": "seven_day",
            "errorCode": "credits_required"}),
            ),
        )
        .await;
        limit_is(
            &rig.daemon,
            &uid,
            Some(LimitKind::Credits),
            "credits, by its errorCode",
        )
        .await;
        say_sdk(
            &mut played,
            &mut seq,
            event(serde_json::json!({"status": "rejected", "rateLimitType": "seven_day_opus"})),
        )
        .await;
        limit_is(
            &rig.daemon,
            &uid,
            Some(LimitKind::WeeklyOpus),
            "the weekly Opus",
        )
        .await;
        stop(&played.dir);
    }

    /// **A hosted Claude run at its 5-hour limit, as an app is sent it** (minor 65). `fixtures/claude/run-limit-wire.json`
    /// is emitted by this build; a copy of it under `ios/` is kept byte-identical by
    /// `fixtures/check-duplicated-fixtures.sh`.
    #[tokio::test]
    async fn the_run_limit_wire_fixture_is_what_this_build_emits() {
        const FIXTURE: &str = include_str!("../../../fixtures/claude/run-limit-wire.json");
        let committed: serde_json::Value = serde_json::from_str(FIXTURE).unwrap();
        assert_eq!(
            derived_run_limit_wire().await,
            committed,
            "the committed run-limit wire no longer matches what this build emits. Regenerate it with cargo test -p \
             ccd --bin ccd -- --ignored regenerate_the_run_limit_wire_fixture, and copy it to \
             ios/CodeConnectTests/Resources/"
        );
    }

    /// Rewrite `fixtures/claude/run-limit-wire.json` with what this build emits.
    #[tokio::test]
    #[ignore = "generator, not a gate"]
    async fn regenerate_the_run_limit_wire_fixture() {
        let wire = serde_json::to_string_pretty(&derived_run_limit_wire().await).unwrap();
        std::fs::write(
            concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../../fixtures/claude/run-limit-wire.json"
            ),
            wire + "\n",
        )
        .unwrap();
    }

    /// A live hosted run whose claude said a request was refused at the 5-hour window: the `sessions` frame an app is
    /// sent for it, with the run's names, folder and clock reads pinned.
    async fn derived_run_limit_wire() -> serde_json::Value {
        let _env = crate::ProcessEnvRead::take();
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        sdk(&mut played.write, 3, init_in(&rig.root)).await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        sdk(
            &mut played.write,
            4,
            serde_json::json!({"type": "rate_limit_event", "uuid": "9d1f0000-0000-4000-8000-0000000003a1",
                "session_id": "5f0c1e2a-0000-4000-8000-000000000001",
                "rate_limit_info": {"status": "rejected", "rateLimitType": "five_hour"}}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 4 }));
        let mut summary = serde_json::to_value(summary(&rig.daemon, &uid).await).unwrap();
        stop(&played.dir);
        let pinned = "01K1B3XQ8ZC0DE5FGH7L1M1T00";
        for (key, value) in [
            ("session_uid", pinned),
            ("session_id", pinned),
            ("cwd", "/Users/person/project"),
            ("project_label", "project"),
            ("created_at", "2026-11-26T10:00:00.000Z"),
            ("updated_at", "2026-11-26T10:05:00.000Z"),
        ] {
            summary[key] = value.into();
        }
        if summary["transcript_path"].is_string() {
            summary["transcript_path"] =
                "/Users/person/.claude/projects/project/session.jsonl".into();
        }
        summary["limit"]["at"] = "2026-11-26T10:05:00.000Z".into();
        serde_json::to_value(protocol::ws::ServerMessage::Sessions {
            sessions: vec![serde_json::from_value(summary).unwrap()],
        })
        .unwrap()
    }

    /// **claude's word that its plan's limits changed reads the run's account at most once a [`FACTS_FRESH`]**
    /// (306 Slice F): claude sends a `rate_limit_event` on every turn, so two runs on one account sending six
    /// between them start one read of the account (one `auth status`, one usage launch through the host), each event
    /// acknowledged; once what that read found is [`FACTS_FRESH`] old, the next event starts one more.
    ///
    /// [`FACTS_FRESH`]: crate::accounts::FACTS_FRESH
    #[tokio::test]
    async fn rate_limit_events_read_the_runs_account_at_most_once_a_hold() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = rig();
        let claude = rig.root.join("claude");
        std::fs::write(
            &claude,
            "#!/bin/sh\necho \"$*\" >> \"$(dirname \"$0\")/calls\"\n\
             if [ \"$1\" = auth ] && [ \"$2\" = status ]; then echo '{\"oauthAccount\":{\"accountUuid\":\"fixture\",\"emailAddress\":\"default@example.test\"}}' > \"$CLAUDE_CONFIG_DIR/.claude.json\"; printf '{\\n  \"loggedIn\": true,\\n  \"email\": \"default@example.test\",\\n  \"subscriptionType\": \"max\"\\n}\\n'; fi\n",
        )
        .unwrap();
        let usage = rig.root.join("usage-host");
        std::fs::write(
            &usage,
            "#!/bin/sh\necho \"host $1\" >> \"$(dirname \"$0\")/calls\"\n\
             echo '{\"available\":true,\"plan\":\"max\",\"windows\":[]}'\n",
        )
        .unwrap();
        for path in [&claude, &usage] {
            std::process::Command::new("chmod")
                .arg("755")
                .arg(path)
                .status()
                .unwrap();
        }
        rig.daemon = daemon_with(
            &rig.root,
            Config {
                claude_bin: Some(claude.display().to_string()),
                agent_host_bin: Some(usage.display().to_string()),
                ..Default::default()
            },
        );
        let named = rig.daemon.store.fixture_account("claude");
        rig.daemon.account_facts.keep_signed(
            &crate::accounts::listing(&rig.daemon.store, None),
            rig.daemon.account_facts.signed_stale().unwrap(),
        );
        rig.account = crate::accounts::AccountEnv::for_account(&rig.root, &named).unwrap();
        let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
        let mut one = live_run_as(&rig, &host, "req-one").await;
        let mut two = live_run_as(&rig, &host, "req-two").await;
        let reads = |rig: &Rig| {
            let calls = std::fs::read_to_string(rig.root.join("calls")).unwrap_or_default();
            (
                calls.lines().filter(|line| *line == "auth status").count(),
                calls.lines().filter(|line| *line == "host --usage").count(),
            )
        };
        async fn event(played: &mut Played, seq: u64) {
            sdk(
                &mut played.write,
                seq,
                serde_json::json!({"type": "rate_limit_event", "uuid": format!("l{seq}"), "session_id": "s1",
                    "rate_limit_info": {"status": "allowed", "rateLimitType": "seven_day", "utilization": 0.4}}),
            )
            .await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq }));
        }
        // The read is done once what it found is held: the listing names its email.
        let held = |rig: &Rig| {
            let listing = crate::accounts::listing(&rig.daemon.store, None);
            serde_json::to_string(&rig.daemon.account_facts.told(listing))
                .unwrap()
                .contains("default@example.test")
        };
        let mut seq = 3;
        for _ in 0..3 {
            event(&mut one, seq).await;
            event(&mut two, seq).await;
            seq += 1;
            tokio::time::sleep(Duration::from_millis(300)).await;
        }
        let deadline = Instant::now() + Duration::from_secs(10);
        while !held(&rig) && Instant::now() < deadline {
            tokio::time::sleep(POLL).await;
        }
        tokio::time::sleep(Duration::from_millis(300)).await;
        assert_eq!(reads(&rig), (1, 1), "six events inside the hold");
        rig.daemon.account_facts.age(&named.id);
        event(&mut one, seq).await;
        for _ in 0..200 {
            if reads(&rig) == (2, 2) {
                break;
            }
            tokio::time::sleep(POLL).await;
        }
        assert_eq!(reads(&rig), (2, 2), "an event once the hold is over");
        stop(&one.dir);
        stop(&two.dir);
    }

    /// **A Claude turn's usage names the context it ended with** (minor 49), as a Codex turn's does: the `usage`
    /// filed at its result carries `last.totalTokens`, its last top-level call's input, cache creation, cache read
    /// and output (a subagent's call, under a `parent_tool_use_id`, left out), and `modelContextWindow`, the result's
    /// `modelUsage` window of that call's model. A turn with no top-level call of its own (`/compact`'s) carries
    /// neither. `fixtures/claude/minor-49-wire.json` is the two payloads as this build files them.
    #[tokio::test]
    async fn a_claude_turns_usage_names_the_context_it_ended_with() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let call = |parent: Option<&str>, input: u64, created: u64, read: u64, output: u64| {
            serde_json::json!({"type": "assistant", "uuid": format!("a{input}"), "session_id": "s1",
                "parent_tool_use_id": parent,
                "message": {"model": "claude-opus-5-5", "content": [],
                    "usage": {"input_tokens": input, "cache_creation_input_tokens": created,
                        "cache_read_input_tokens": read, "output_tokens": output}}})
        };
        let result = |uuid: &str, command: Option<&str>| {
            serde_json::json!({"type": "result", "subtype": "success", "uuid": uuid, "session_id": "s1",
                "is_error": false, "num_turns": 1, "local_command": command, "total_cost_usd": 0.01,
                "usage": {"input_tokens": 9, "cache_creation_input_tokens": 9, "cache_read_input_tokens": 9,
                    "output_tokens": 9},
                "modelUsage": {"claude-haiku-5-5": {"contextWindow": 200000},
                    "claude-opus-5-5": {"contextWindow": 1000000}}})
        };
        for (seq, message) in [
            (3, call(None, 2, 170, 38390, 90)),
            (4, call(None, 2, 170, 38390, 98)),
            (5, call(Some("toolu_1"), 2, 19600, 0, 16)),
            (6, result("r1", None)),
            (7, result("r2", Some("compact"))),
        ] {
            sdk(&mut played.write, seq, message).await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq }));
        }
        let usages: Vec<serde_json::Value> = stored(&rig, &uid)
            .into_iter()
            .filter(|event| event["kind"] == "usage")
            .map(|event| event["payload"].clone())
            .collect();
        assert_eq!(usages.len(), 2, "{usages:?}");
        assert_eq!(usages[0]["last"], serde_json::json!({"totalTokens": 38660}));
        assert_eq!(usages[0]["modelContextWindow"], 1_000_000);
        assert_eq!(
            usages[0]["usage"]["input_tokens"], 9,
            "the turn's own sum kept"
        );
        assert_eq!(usages[1].get("last"), None, "{:?}", usages[1]);
        assert_eq!(usages[1].get("modelContextWindow"), None);
        assert_eq!(
            serde_json::from_str::<serde_json::Value>(include_str!(
                "../../../fixtures/claude/minor-49-wire.json"
            ))
            .unwrap(),
            serde_json::json!({"usage_turn": usages[0], "usage_compact": usages[1]}),
            "the committed minor 49 wire fixture no longer matches what this build emits"
        );
        stop(&played.dir);
    }

    /// **B6 G4: withdrawn.** claude stops waiting on a request (End run, or its own end):
    /// its card closes, nobody having answered, with no answer recorded, so a late answer
    /// finds no card.
    #[tokio::test]
    async fn a_withdrawn_request_closes_its_card_with_nobody_answering() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        host_asks(&mut played, 3, "toolu_1", serde_json::json!({})).await;
        say(
            &mut played.write,
            serde_json::json!({"type": "withdrawn", "seq": 4, "tool_use_id": "toolu_1"}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 4 }));
        assert_eq!(cards(&rig.daemon, &uid).await, (vec![], vec![]));
        assert_eq!(kept_cards(&rig, &uid), 0);
        let resolved = stored(&rig, &uid)
            .into_iter()
            .find(|event| event["kind"] == "approval_resolved")
            .expect("the card's closing");
        assert_eq!(resolved["payload"]["resolved_by"], "timeout");
        assert_eq!(
            resolved["payload"]["detail"],
            "the session ended before anyone answered"
        );
        assert_eq!(
            rig.daemon
                .db
                .get_answer(uid.clone(), "toolu_1".into())
                .await
                .unwrap(),
            None
        );
        assert_eq!(
            app_answers(&rig.daemon, &uid, "toolu_1", AnswerDecision::Allow).await,
            AnswerResult::Rejected {
                reason: "unknown or already-resolved request".into()
            }
        );
        assert_eq!(next(&mut played.lines).await, None, "nothing sent");
        stop(&played.dir);
    }

    /// **B6 G4: the run ends with a card open.** claude's end closes its cards the same
    /// way, nobody having answered, with no answer recorded and nothing labelled typed.
    #[tokio::test]
    async fn a_hosted_runs_end_closes_its_cards_with_nobody_answering() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        host_asks(&mut played, 3, "toolu_1", serde_json::json!({})).await;
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 4, "code": 0}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 4 }));
        let mut closed = false;
        for _ in 0..100 {
            if cards(&rig.daemon, &uid).await == (vec![], vec![]) {
                closed = true;
                break;
            }
            tokio::time::sleep(POLL).await;
        }
        assert!(closed, "the card outlived its run");
        let resolved = stored(&rig, &uid)
            .into_iter()
            .find(|event| event["kind"] == "approval_resolved")
            .expect("the card's closing");
        assert_eq!(resolved["payload"]["resolved_by"], "timeout");
        assert_eq!(
            rig.daemon
                .db
                .get_answer(uid.clone(), "toolu_1".into())
                .await
                .unwrap(),
            None
        );
        stop(&played.dir);
    }

    /// **B6: an answer the host refuses** (claude stopped asking first) is not recorded,
    /// its claim is let go, and the app is told why.
    #[tokio::test]
    async fn an_answer_the_host_refuses_is_not_recorded() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        host_asks(&mut played, 3, "toolu_1", serde_json::json!({})).await;
        let Played {
            lines, write, dir, ..
        } = &mut played;
        let (result, _) = tokio::join!(
            app_answers(&rig.daemon, &uid, "toolu_1", AnswerDecision::Allow),
            host_settles(lines, write, 4, "refused")
        );
        assert_eq!(
            result,
            AnswerResult::Rejected {
                reason: "Claude was no longer asking, so the answer was not used.".into()
            }
        );
        assert!(rig
            .daemon
            .db
            .answer_claim(uid.clone(), "toolu_1".into())
            .await
            .unwrap()
            .is_none());
        assert_eq!(
            rig.daemon
                .db
                .get_answer(uid.clone(), "toolu_1".into())
                .await
                .unwrap(),
            None
        );
        stop(dir);
    }

    /// A question claude asks a hosted run: one single choice whose text holds a tab and a
    /// variation selector (⚠️), as does its first option's label, and whose preview is
    /// indented with a tab, text the terminal's dialog would rewrite.
    fn question_input() -> serde_json::Value {
        serde_json::json!({"questions": [{"question": "Which\tstart ⚠️?", "header": "Start",
            "multiSelect": false, "options": [
                {"label": "⚠️ Now", "description": "", "preview": "if ready {\n\tstart()\n}"},
                {"label": "Later", "description": "", "preview": "wait()"}]}]})
    }

    /// The stand-in host relays the question `tool_use_id` as message `seq` and reads the
    /// ack.
    async fn host_asks_question(
        played: &mut Played,
        seq: u64,
        tool_use_id: &str,
        options: serde_json::Value,
    ) {
        say(
            &mut played.write,
            serde_json::json!({"type": "permission", "seq": seq, "request": {
                "tool_use_id": tool_use_id, "tool_name": "AskUserQuestion",
                "input": question_input(), "options": options}}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq }));
    }

    /// An app's `decision` on the question `request_id` of the run `uid`, from `on`.
    async fn app_answers_question(
        daemon: &Arc<Daemon>,
        uid: &str,
        request_id: &str,
        decision: AnswerDecision,
        on: AnsweredOn,
    ) -> AnswerResult {
        let hash = protocol::hash::approval_payload_hash("AskUserQuestion", &question_input());
        daemon
            .answer(request_id, &hash, decision, Some(uid), on)
            .await
    }

    /// **B6 part 2a, G8a: a hosted run's question.** It is a question card at birth, held
    /// and never bound to an allow; born as anything else, its answers would be refused.
    /// The app's answers reach the host as the call's input: the chosen label and the
    /// preview with the notes as its annotation, though the terminal would rewrite that
    /// text and the question's own. The answer is then `Applied` and the card closes. An
    /// incomplete answer is refused and reaches nothing: the first answer the host reads
    /// is the whole one.
    #[tokio::test]
    async fn a_hosted_question_is_answered_with_its_answers_as_its_input() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        host_asks_question(&mut played, 3, "toolu_q", serde_json::json!({})).await;
        let asked = stored(&rig, &uid)
            .into_iter()
            .find(|event| event["kind"] == "approval_request")
            .unwrap();
        assert_ne!(asked["payload"]["card"]["identity_bound"], true);
        assert_eq!(asked["payload"]["card"]["question_hold"], "held");
        let incomplete = app_answers_question(
            &rig.daemon,
            &uid,
            "toolu_q",
            AnswerDecision::Answers { answers: vec![] },
            AnsweredOn::Iphone,
        )
        .await;
        assert!(
            matches!(&incomplete, AnswerResult::Rejected { reason }
                if reason.contains("every question needs exactly one answer")),
            "{incomplete:?}"
        );
        let answers = vec![protocol::ws::QuestionAnswer {
            selected: vec![0],
            other: None,
            notes: Some("go".into()),
        }];
        let (result, (_, decision)) = tokio::join!(
            app_answers_question(
                &rig.daemon,
                &uid,
                "toolu_q",
                AnswerDecision::Answers {
                    answers: answers.clone()
                },
                AnsweredOn::Iphone
            ),
            host_settles(&mut played.lines, &mut played.write, 4, "done")
        );
        let protocol::host::Decision::Allow {
            updated_input: Some(input),
            updated_permissions: None,
            structured_answers: None,
        } = decision
        else {
            panic!("{decision:?}");
        };
        assert_eq!(
            input["answers"],
            serde_json::json!({"Which\tstart ⚠️?": "⚠️ Now"})
        );
        assert_eq!(
            input["annotations"],
            serde_json::json!({"Which\tstart ⚠️?": {"preview": "if ready {\n\tstart()\n}", "notes": "go"}})
        );
        assert_eq!(input["questions"], question_input()["questions"]);
        let AnswerResult::Applied { outcome } = result else {
            panic!("{result:?}");
        };
        assert_eq!(outcome.decision, AnswerDecision::Answers { answers });
        assert!(!outcome.indeterminate);
        assert_eq!(cards(&rig.daemon, &uid).await, (vec![], vec![]));
        stop(&played.dir);
    }

    /// **B6 part 2a, G8b: a hosted question declined.** The main conversation's question,
    /// declined from the iPhone, is a deny that ends its turn, saying who declined it. A
    /// subagent's, answered Deny from the Mac, is a decline without the interrupt. Both
    /// are `Applied`, so the card reads declined.
    #[tokio::test]
    async fn a_hosted_questions_decline_ends_the_main_turn_but_not_a_subagents() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        host_asks_question(&mut played, 3, "toolu_main", serde_json::json!({})).await;
        host_asks_question(
            &mut played,
            4,
            "toolu_sub",
            serde_json::json!({"agentID": "agent-1"}),
        )
        .await;
        let (result, (_, decision)) = tokio::join!(
            app_answers_question(
                &rig.daemon,
                &uid,
                "toolu_main",
                AnswerDecision::Decline,
                AnsweredOn::Iphone
            ),
            host_settles(&mut played.lines, &mut played.write, 5, "done")
        );
        assert_eq!(
            decision,
            protocol::host::Decision::Deny {
                message: "Declined from iPhone".into(),
                interrupt: true,
            }
        );
        assert!(matches!(result, AnswerResult::Applied { .. }), "{result:?}");
        let (result, (_, decision)) = tokio::join!(
            app_answers_question(
                &rig.daemon,
                &uid,
                "toolu_sub",
                AnswerDecision::Deny,
                AnsweredOn::Mac
            ),
            host_settles(&mut played.lines, &mut played.write, 6, "done")
        );
        assert_eq!(
            decision,
            protocol::host::Decision::Deny {
                message: "Declined from Mac".into(),
                interrupt: false,
            }
        );
        assert!(matches!(result, AnswerResult::Applied { .. }), "{result:?}");
        stop(&played.dir);
    }

    /// The run `uid`'s one `kind` event, with what differs between runs pinned, each
    /// checked first: the run's uid, which is also its name (an answer's payload names it
    /// too), and the clock reads (its `ts`, and an answer's `resolved_at`, to `at`).
    async fn pinned_card_event(
        rig: &Rig,
        uid: &str,
        kind: protocol::event::EventKind,
        at: &str,
    ) -> serde_json::Value {
        let mut events: Vec<_> = rig
            .daemon
            .db
            .events_after(uid.to_string(), 0, 100)
            .await
            .unwrap()
            .into_iter()
            .filter(|event| event.kind == kind)
            .collect();
        assert_eq!(events.len(), 1, "one {kind:?}");
        let mut event = serde_json::to_value(events.remove(0)).unwrap();
        assert_eq!(event["session_uid"], uid);
        assert_eq!(event["session_id"], uid);
        event["session_uid"] = "01K1B3XQ8ZC0DE5FGH7JKMNPQR".into();
        event["session_id"] = "01K1B3XQ8ZC0DE5FGH7JKMNPQR".into();
        if let Some(name) = event["payload"].get_mut("session_id") {
            assert_eq!(*name, uid);
            *name = "01K1B3XQ8ZC0DE5FGH7JKMNPQR".into();
        }
        let pin = |slot: &mut serde_json::Value| {
            assert!(
                protocol::time::unix_ms_from_rfc3339(slot.as_str().unwrap()).is_some(),
                "a clock read: {slot}"
            );
            *slot = at.into();
        };
        pin(&mut event["ts"]);
        if let Some(resolved_at) = event["payload"].get_mut("resolved_at") {
            pin(resolved_at);
        }
        assert!(!event.to_string().contains(uid), "{event}");
        event
    }

    /// **Questions whose text would draw as something else, as this build emits them.**
    /// `fixtures/claude/askuq-rlo-inputs.json` holds two `AskUserQuestion` inputs.
    /// `unchecked` carries U+202E only in its headers, descriptions and long preview, over
    /// two questions: a hosted run's agent host asks it, its card is held, and it is
    /// answered from the phone with each question's first option. `everywhere` carries it in
    /// its question, header, label, description and a 2,101-unit preview; its card in the
    /// file is the one an earlier build sent to be answered at the Mac, a stage no build
    /// files any more, kept as recorded. Only the run's uid and clock reads are pinned. The
    /// phone's display tests read the copy under `ios/` (byte-identical, by
    /// `fixtures/check-duplicated-fixtures.sh`).
    #[tokio::test]
    async fn the_rlo_question_cards_fixture_is_what_this_build_emits() {
        const FIXTURE: &str = include_str!("../../../fixtures/claude/question-cards-rlo-wire.json");
        let committed: serde_json::Value = serde_json::from_str(FIXTURE).unwrap();
        for (stage, emitted) in derived_rlo_question_cards().await.as_object().unwrap() {
            assert_eq!(
                &committed[stage], emitted,
                "the committed RLO question card `{stage}` no longer matches what this build \
                 emits. Regenerate it with cargo test -p ccd --bin ccd -- --ignored \
                 regenerate_the_rlo_question_cards_fixture, then copy it over its copy under \
                 ios/ (fixtures/check-duplicated-fixtures.sh names it)"
            );
        }
    }

    /// Rewrite the stages of `fixtures/claude/question-cards-rlo-wire.json` this build
    /// emits, keeping the at-Mac stage as recorded.
    #[tokio::test]
    #[ignore = "generator, not a gate"]
    async fn regenerate_the_rlo_question_cards_fixture() {
        const FIXTURE: &str = include_str!("../../../fixtures/claude/question-cards-rlo-wire.json");
        let mut wire: serde_json::Value = serde_json::from_str(FIXTURE).unwrap();
        for (stage, emitted) in derived_rlo_question_cards().await.as_object().unwrap() {
            wire[stage] = emitted.clone();
        }
        std::fs::write(
            concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../../fixtures/claude/question-cards-rlo-wire.json"
            ),
            serde_json::to_string_pretty(&wire).unwrap() + "\n",
        )
        .unwrap();
    }

    /// The `unchecked` question's card, asked by a hosted run's agent host, and its
    /// answer from the phone.
    async fn derived_rlo_question_cards() -> serde_json::Value {
        const INPUTS: &str = include_str!("../../../fixtures/claude/askuq-rlo-inputs.json");
        let input = serde_json::from_str::<serde_json::Value>(INPUTS).unwrap()["unchecked"].clone();
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        say(
            &mut played.write,
            serde_json::json!({"type": "permission", "seq": 3, "request": {
                "tool_use_id": "toolu_fake_7440824", "tool_name": "AskUserQuestion",
                "input": input, "options": {}}}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        let hash = protocol::hash::approval_payload_hash("AskUserQuestion", &input);
        let first_options = AnswerDecision::Answers {
            answers: vec![
                protocol::ws::QuestionAnswer {
                    selected: vec![0],
                    ..Default::default()
                };
                2
            ],
        };
        let (result, _) = tokio::join!(
            rig.daemon.answer(
                "toolu_fake_7440824",
                &hash,
                first_options,
                Some(&uid),
                AnsweredOn::Iphone
            ),
            host_settles(&mut played.lines, &mut played.write, 4, "done")
        );
        assert!(matches!(result, AnswerResult::Applied { .. }), "{result:?}");
        let at = "2026-10-03T00:00:00.000Z";
        let wire = serde_json::json!({
            "unchecked": pinned_card_event(
                &rig, &uid, protocol::event::EventKind::ApprovalRequest, at).await,
            "unchecked_answered": pinned_card_event(
                &rig, &uid, protocol::event::EventKind::ApprovalResolved, at).await,
        });
        stop(&played.dir);
        wire
    }

    /// **An answer from each kind of device, as a minor-34 daemon records it, emitted by
    /// this build.** The apps' own tests read the copy under `ios/`.
    #[tokio::test]
    async fn the_minor_34_wire_fixture_is_what_this_build_emits() {
        const FIXTURE: &str = include_str!("../../../fixtures/claude/minor-34-wire.json");
        let committed: serde_json::Value = serde_json::from_str(FIXTURE).unwrap();
        assert_eq!(
            derived_minor_34_wire().await,
            committed,
            "the committed minor-34 wire contract no longer matches what this build emits. \
             Regenerate it with cargo test -p ccd --bin ccd -- --ignored \
             regenerate_the_minor_34_wire_fixture, then copy it over its copy under ios/"
        );
    }

    /// Rewrite `fixtures/claude/minor-34-wire.json` with what this build emits.
    #[tokio::test]
    #[ignore = "generator, not a gate"]
    async fn regenerate_the_minor_34_wire_fixture() {
        let wire = serde_json::to_string_pretty(&derived_minor_34_wire().await).unwrap();
        std::fs::write(
            concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../../fixtures/claude/minor-34-wire.json"
            ),
            wire + "\n",
        )
        .unwrap();
    }

    /// A hosted run's approval answered from each kind of device: its `approval_resolved`
    /// event.
    async fn derived_minor_34_wire() -> serde_json::Value {
        let mut wire = serde_json::Map::new();
        for (key, answered_on) in [
            ("answered_on_iphone", AnsweredOn::Iphone),
            ("answered_on_mac", AnsweredOn::Mac),
        ] {
            let rig = rig();
            let mut played = live_run(&rig).await;
            let uid = played.uid.clone();
            host_asks(&mut played, 3, "toolu_answered", serde_json::json!({})).await;
            let hash = bash_hash();
            let (result, _) = tokio::join!(
                rig.daemon.answer(
                    "toolu_answered",
                    &hash,
                    AnswerDecision::Allow,
                    Some(&uid),
                    answered_on
                ),
                host_settles(&mut played.lines, &mut played.write, 4, "done")
            );
            assert!(
                matches!(result, AnswerResult::Applied { .. }),
                "{key}: {result:?}"
            );
            let event = pinned_card_event(
                &rig,
                &uid,
                protocol::event::EventKind::ApprovalResolved,
                "2026-11-10T00:00:00.000Z",
            )
            .await;
            wire.insert(key.into(), event);
            stop(&played.dir);
        }
        serde_json::Value::Object(wire)
    }

    /// **B6 part 2a, G8c: a hosted question takes only its answers or a decline.** Allow,
    /// any option, a reason and an option id are refused on it; answers or a decline on an
    /// ordinary card are refused too. None reaches the host: the first answer it reads is
    /// the question's own decline.
    #[tokio::test]
    async fn only_answers_or_a_decline_answer_a_hosted_question() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        host_asks_question(&mut played, 3, "toolu_q", serde_json::json!({})).await;
        host_asks(&mut played, 4, "toolu_bash", serde_json::json!({})).await;
        for decision in [
            AnswerDecision::Allow,
            AnswerDecision::Option { index: 1 },
            AnswerDecision::Option { index: 2 },
            AnswerDecision::Text { text: "no".into() },
            AnswerDecision::OptionId {
                option_id: "acceptForSession".into(),
            },
        ] {
            let result = app_answers_question(
                &rig.daemon,
                &uid,
                "toolu_q",
                decision.clone(),
                AnsweredOn::Iphone,
            )
            .await;
            assert!(
                matches!(result, AnswerResult::Rejected { .. }),
                "{decision:?}: {result:?}"
            );
        }
        for decision in [
            AnswerDecision::Answers {
                answers: vec![protocol::ws::QuestionAnswer {
                    selected: vec![0],
                    ..Default::default()
                }],
            },
            AnswerDecision::Decline,
        ] {
            let result = app_answers(&rig.daemon, &uid, "toolu_bash", decision.clone()).await;
            assert!(
                matches!(&result, AnswerResult::Rejected { reason }
                    if reason.contains("this card is not one")),
                "{decision:?}: {result:?}"
            );
        }
        let (result, (_, decision)) = tokio::join!(
            app_answers_question(
                &rig.daemon,
                &uid,
                "toolu_q",
                AnswerDecision::Decline,
                AnsweredOn::Iphone
            ),
            host_settles(&mut played.lines, &mut played.write, 5, "done")
        );
        assert!(
            matches!(decision, protocol::host::Decision::Deny { .. }),
            "{decision:?}"
        );
        assert!(matches!(result, AnswerResult::Applied { .. }), "{result:?}");
        stop(&played.dir);
    }

    /// Claude's allow rule for the `ls` call, as it suggests one: for the folder's own
    /// settings file.
    fn allow_rule() -> serde_json::Value {
        serde_json::json!({"type": "addRules", "rules": [{"toolName": "Bash", "ruleContent": "ls"}],
                           "behavior": "allow", "destination": "localSettings"})
    }

    /// `update` with the session as its destination.
    fn for_the_session_only(mut update: serde_json::Value) -> serde_json::Value {
        update["destination"] = "session".into();
        update
    }

    /// The answer an app sends for "Allow for this session".
    fn allow_for_this_session() -> AnswerDecision {
        AnswerDecision::OptionId {
            option_id: "acceptForSession".into(),
        }
    }

    /// The run `uid`'s card `request_id` as the apps read it.
    fn filed_card(rig: &Rig, uid: &str, request_id: &str) -> serde_json::Value {
        stored(rig, uid)
            .into_iter()
            .find(|event| {
                event["kind"] == "approval_request"
                    && event["payload"]["card"]["request_id"] == request_id
            })
            .expect("the card's event")["payload"]["card"]
            .clone()
    }

    /// **B6 part 2b, G15: who is offered "Allow for this session".** A card whose request
    /// carries claude's own allow rule offers it; one whose request has no allow rule, only
    /// a deny rule or other suggestions, or says `suppressAlwaysAllowRule`, does not, and
    /// the field is left out; nor does a question, whatever its suggestions.
    #[tokio::test]
    async fn only_a_card_with_claudes_allow_rule_offers_allow_for_this_session() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let mut deny = allow_rule();
        deny["behavior"] = "deny".into();
        let cases = [
            (
                "toolu_rule",
                serde_json::json!({"suggestions": [allow_rule()]}),
                true,
            ),
            (
                "toolu_suppressed",
                serde_json::json!({"suggestions": [allow_rule()], "suppressAlwaysAllowRule": true}),
                false,
            ),
            (
                "toolu_others",
                serde_json::json!({"suggestions": [
                    {"type": "addDirectories", "directories": ["/tmp/x"], "destination": "session"},
                    {"type": "setMode", "mode": "acceptEdits", "destination": "session"}]}),
                false,
            ),
            (
                "toolu_deny",
                serde_json::json!({"suggestions": [deny]}),
                false,
            ),
            ("toolu_none", serde_json::json!({}), false),
        ];
        let mut seq = 3;
        for (request_id, options, offered) in cases {
            host_asks(&mut played, seq, request_id, options).await;
            seq += 1;
            let expected = offered.then_some(serde_json::Value::Bool(true));
            assert_eq!(
                filed_card(&rig, &uid, request_id).get("allow_for_session"),
                expected.as_ref(),
                "{request_id}"
            );
        }
        host_asks_question(
            &mut played,
            seq,
            "toolu_q",
            serde_json::json!({"suggestions": [allow_rule()]}),
        )
        .await;
        assert_eq!(
            filed_card(&rig, &uid, "toolu_q").get("allow_for_session"),
            None
        );
        stop(&played.dir);
    }

    /// **B6 part 2b, G16: what claude is sent for "Allow for this session".** Every allow
    /// rule claude suggested, its rules as claude gave them and the session as its
    /// destination, and nothing else: no deny rule, no rule replacement, no folder and no
    /// mode. The answer is recorded as the app chose it, and a retry is a duplicate that
    /// sends nothing.
    #[tokio::test]
    async fn allow_for_this_session_sends_claudes_allow_rules_for_the_session_only() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let project = serde_json::json!({"type": "addRules",
            "rules": [{"toolName": "Bash", "ruleContent": "ls"}, {"toolName": "Read"}],
            "behavior": "allow", "destination": "projectSettings"});
        let mut deny = allow_rule();
        deny["behavior"] = "deny".into();
        let options = serde_json::json!({"suggestions": [
            allow_rule(),
            {"type": "addDirectories", "directories": ["/tmp/x"], "destination": "session"},
            deny,
            project.clone(),
            {"type": "replaceRules", "rules": [{"toolName": "Bash"}], "behavior": "allow",
             "destination": "localSettings"},
            {"type": "setMode", "mode": "acceptEdits", "destination": "session"}]});
        host_asks(&mut played, 3, "toolu_1", options).await;
        let Played {
            lines, write, dir, ..
        } = &mut played;
        let (result, (_, decision)) = tokio::join!(
            app_answers(&rig.daemon, &uid, "toolu_1", allow_for_this_session()),
            host_settles(lines, write, 4, "done")
        );
        assert_eq!(
            decision,
            protocol::host::Decision::Allow {
                updated_input: None,
                updated_permissions: Some(serde_json::json!([
                    for_the_session_only(allow_rule()),
                    for_the_session_only(project)
                ])),
                structured_answers: None,
            }
        );
        let AnswerResult::Applied { outcome } = result else {
            panic!("not applied: {result:?}");
        };
        assert_eq!(outcome.decision, allow_for_this_session());
        let Some((_, recorded)) = rig
            .daemon
            .db
            .get_answer(uid.clone(), "toolu_1".into())
            .await
            .unwrap()
        else {
            panic!("no answer recorded");
        };
        assert_eq!(recorded.decision, allow_for_this_session());
        assert!(matches!(
            app_answers(&rig.daemon, &uid, "toolu_1", allow_for_this_session()).await,
            AnswerResult::Duplicate { .. }
        ));
        assert_eq!(next(lines).await, None, "nothing sent again");
        stop(dir);
    }

    /// **B6 part 2b: "Allow for this session" only where the card offers it.** On a card
    /// that does not offer it, and any other option id on one that does, the answer is
    /// refused before any claim: no claim is recorded, nothing reaches the host (the first
    /// answer it reads is the Allow that follows), and the cards stay open.
    #[tokio::test]
    async fn allow_for_this_session_is_refused_where_the_card_does_not_offer_it() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        host_asks(
            &mut played,
            3,
            "toolu_plain",
            serde_json::json!({"suggestions": [
                {"type": "setMode", "mode": "acceptEdits", "destination": "session"}]}),
        )
        .await;
        host_asks(
            &mut played,
            4,
            "toolu_rule",
            serde_json::json!({"suggestions": [allow_rule()]}),
        )
        .await;
        let accept = AnswerDecision::OptionId {
            option_id: "accept".into(),
        };
        for (request_id, decision) in [
            ("toolu_plain", allow_for_this_session()),
            ("toolu_rule", accept),
        ] {
            let result = app_answers(&rig.daemon, &uid, request_id, decision).await;
            assert!(
                matches!(&result, AnswerResult::Rejected { reason }
                    if reason.contains("Nothing was sent")),
                "{request_id}: {result:?}"
            );
            assert!(
                rig.daemon
                    .db
                    .answer_claim(uid.clone(), request_id.into())
                    .await
                    .unwrap()
                    .is_none(),
                "{request_id}: claimed"
            );
        }
        let (_, mut pending) = cards(&rig.daemon, &uid).await;
        pending.sort();
        assert_eq!(pending, ["toolu_plain", "toolu_rule"]);
        let Played { lines, write, .. } = &mut played;
        let (result, (_, decision)) = tokio::join!(
            app_answers(&rig.daemon, &uid, "toolu_plain", AnswerDecision::Allow),
            host_settles(lines, write, 5, "done")
        );
        assert!(matches!(result, AnswerResult::Applied { .. }), "{result:?}");
        assert_eq!(
            decision,
            protocol::host::Decision::Allow {
                updated_input: None,
                updated_permissions: None,
                structured_answers: None,
            }
        );
        stop(&played.dir);
    }

    /// **"Allow for this session", as a minor-36 daemon sends it, emitted by this build.**
    /// A copy of it under `ios/` is kept byte-identical by
    /// `fixtures/check-duplicated-fixtures.sh`.
    #[tokio::test]
    async fn the_minor_36_wire_fixture_is_what_this_build_emits() {
        const FIXTURE: &str = include_str!("../../../fixtures/claude/minor-36-wire.json");
        let committed: serde_json::Value = serde_json::from_str(FIXTURE).unwrap();
        assert_eq!(
            derived_minor_36_wire().await,
            committed,
            "the committed minor-36 wire contract no longer matches what this build emits. \
             Regenerate it with cargo test -p ccd --bin ccd -- --ignored \
             regenerate_the_minor_36_wire_fixture, then copy it over any copy under ios/ \
             (fixtures/check-duplicated-fixtures.sh names them)"
        );
    }

    /// Rewrite `fixtures/claude/minor-36-wire.json` with what this build emits.
    #[tokio::test]
    #[ignore = "generator, not a gate"]
    async fn regenerate_the_minor_36_wire_fixture() {
        let wire = serde_json::to_string_pretty(&derived_minor_36_wire().await).unwrap();
        std::fs::write(
            concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../../fixtures/claude/minor-36-wire.json"
            ),
            wire + "\n",
        )
        .unwrap();
    }

    /// claude 2.1.322's request for `touch m1.txt` (probe M1) with its three suggestions,
    /// and the same call with no allow rule among them: the card each is filed as; the
    /// answer an app sends for "Allow for this session"; and the daemon's refusal of that
    /// answer on the card that does not offer it.
    async fn derived_minor_36_wire() -> serde_json::Value {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let input = serde_json::json!({"command": "touch m1.txt"});
        let rule = serde_json::json!({"type": "addRules",
            "rules": [{"toolName": "Bash", "ruleContent": "touch m1.txt"}],
            "behavior": "allow", "destination": "localSettings"});
        let others = [
            serde_json::json!({"type": "addDirectories", "directories": ["/tmp/ccd-minor-36/app"],
                               "destination": "session"}),
            serde_json::json!({"type": "setMode", "mode": "acceptEdits", "destination": "session"}),
        ];
        let offered = [vec![rule], others.to_vec()].concat();
        for (seq, tool_use_id, suggestions) in [
            (3, "toolu_offered", offered),
            (4, "toolu_not_offered", others.to_vec()),
        ] {
            say(
                &mut played.write,
                serde_json::json!({"type": "permission", "seq": seq, "request": {
                    "tool_use_id": tool_use_id, "tool_name": "Bash", "input": input,
                    "options": {"suggestions": suggestions}}}),
            )
            .await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq }));
        }
        let hash = protocol::hash::approval_payload_hash("Bash", &input);
        let refused = rig
            .daemon
            .answer(
                "toolu_not_offered",
                &hash,
                allow_for_this_session(),
                Some(&uid),
                AnsweredOn::Iphone,
            )
            .await;
        let wire = serde_json::json!({
            "card_offering": filed_card(&rig, &uid, "toolu_offered"),
            "card_not_offering": filed_card(&rig, &uid, "toolu_not_offered"),
            "answer": serde_json::to_value(protocol::ws::ClientMessage::Answer {
                request_id: "toolu_offered".into(),
                payload_hash: hash,
                decision: allow_for_this_session(),
                session_id: Some("01K1B3XQ8ZC0DE5FGH7JKMNPQR".into()),
            })
            .unwrap(),
            "refused": serde_json::to_value(protocol::ws::ServerMessage::AnswerResult {
                request_id: "toolu_not_offered".into(),
                result: refused,
            })
            .unwrap(),
        });
        stop(&played.dir);
        wire
    }

    /// The app's Stop of the turn `turn` of the run `uid`, as request `request_id`, as the Kit
    /// sends it: its hash is over the run's uid.
    async fn stop_as_app(
        daemon: &Daemon,
        uid: &str,
        request_id: &str,
        turn: &str,
    ) -> protocol::ws::InterruptResult {
        let hash = protocol::hash::interrupt_hash(uid, turn);
        daemon.interrupt(uid, request_id, turn, &hash).await
    }

    /// The stand-in host begins the turn `turn` with claude's `system/init`, as message `seq`.
    async fn turn_begins(played: &mut Played, seq: u64, turn: &str) {
        sdk(
            &mut played.write,
            seq,
            serde_json::json!({"type": "system", "subtype": "init", "uuid": turn,
                               "session_id": "5f0c1e2a-0000-4000-8000-000000000001"}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq }));
    }

    /// The interrupt the stand-in host reads next: its uuid, and the turn it names.
    async fn host_reads_stop(played: &mut Played) -> (String, String) {
        let Some(ToHost::Interrupt { uuid, turn_id }) = next(&mut played.lines).await else {
            panic!("no interrupt reached the host");
        };
        (uuid, turn_id)
    }

    /// The stand-in host ends the stopped turn: claude's `result` ending `reason` as message
    /// `seq`, then the interrupt `uuid`'s outcome `done` as `seq + 1`, with the receipt's
    /// `cancelled`.
    async fn host_ends_turn(
        played: &mut Played,
        seq: u64,
        uuid: &str,
        reason: &str,
        cancelled: &[String],
    ) {
        let aborted = reason.starts_with("aborted");
        sdk(
            &mut played.write,
            seq,
            serde_json::json!({"type": "result",
                "subtype": if aborted { "error_during_execution" } else { "success" },
                "is_error": aborted, "terminal_reason": reason, "num_turns": 1,
                "uuid": format!("9d1f0000-0000-4000-8000-0000000001{seq:02}"),
                "session_id": "5f0c1e2a-0000-4000-8000-000000000001"}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq }));
        say(
            &mut played.write,
            serde_json::json!({"type": "outcome", "seq": seq + 1, "uuid": uuid, "status": "done",
                               "terminal_reason": reason, "cancelled": cancelled}),
        )
        .await;
        assert_eq!(
            next(&mut played.lines).await,
            Some(ToHost::Ack { seq: seq + 1 })
        );
    }

    /// The stand-in host refuses the interrupt `uuid` as message `seq`: it is not running
    /// that turn.
    async fn host_refuses_stop(played: &mut Played, seq: u64, uuid: &str) {
        say(
            &mut played.write,
            serde_json::json!({"type": "outcome", "seq": seq, "uuid": uuid, "status": "refused",
                               "detail": "that turn is not running"}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq }));
    }

    /// Where the run `uid`'s Stop `request_id` stands in the interrupt ledger: its status
    /// word, or `None` when there is no claim.
    async fn stop_record(daemon: &Daemon, uid: &str, request_id: &str) -> Option<String> {
        let state = daemon
            .db
            .mutation_status(
                crate::store::OPERATION_INTERRUPT,
                uid.to_string(),
                request_id.to_string(),
            )
            .await
            .unwrap()?;
        Some(match state.status {
            crate::store::AnswerStatus::Settled(outcome) => outcome,
            crate::store::AnswerStatus::Applying => "applying".into(),
            crate::store::AnswerStatus::Indeterminate => "indeterminate".into(),
        })
    }

    /// The `send_not_sent` notices the run has filed, by request id.
    fn not_sent_notices(rig: &Rig, uid: &str) -> Vec<serde_json::Value> {
        stored(rig, uid)
            .into_iter()
            .filter(|event| event["payload"]["notification_type"] == "send_not_sent")
            .map(|event| event["payload"].clone())
            .collect()
    }

    /// Until the run `uid`'s link has ended, 5 s at most.
    async fn until_detached(daemon: &Daemon, uid: &str) {
        for _ in 0..100 {
            if !daemon.host_attached(uid).await {
                return;
            }
            tokio::time::sleep(POLL).await;
        }
        panic!("the link to {uid}'s host did not end");
    }

    /// **An Antigravity run's Stop.** The app names the turn its events carry (the uuid of the
    /// prompt's command); it reaches the host as `interrupt`, and the prompt's reply ending
    /// `cancelled` (ACP's word for a stopped prompt) makes it `aborted`, as Claude's
    /// `aborted_*` does.
    /// An ACP run's turn is the message that starts it: the person's row names that turn from the moment it is filed,
    /// so Stop is offered while the agent only thinks, before any line of the turn arrives (Grok, 12-02: 396 thought
    /// lines and no Stop).
    #[tokio::test]
    async fn an_acp_runs_message_names_the_turn_it_starts() {
        let _env = crate::ProcessEnvRead::take();
        let rig = rig();
        let (uid, mut played) = antigravity_run(&rig).await;
        let row_of = |text: &str| {
            stored(&rig, &uid)
                .into_iter()
                .find(|event| event["kind"] == "user_message" && event["payload"]["text"] == text)
                .expect("the person's row")
        };
        // A message sent while the start's turn runs waits behind it: a Stop may drop it, so it names no turn.
        let (queued, (waiting, _)) =
            tokio::join!(send_as_app(&rig.daemon, &uid, "r-0", "and then"), async {
                host_takes(&mut played, 3, "done").await
            });
        assert!(matches!(queued, SendTextResult::Sent { .. }), "{queued:?}");
        assert!(row_of("and then")["turn_id"].is_null());
        // The start's turn ends, then the waiting message's turn, as the host runs them.
        for (seq, turn, id) in [(4, played.start_uuid(), 3), (5, waiting, 4)] {
            say(
                &mut played.write,
                serde_json::json!({"type": "acp", "seq": seq, "turn": turn, "message": {
                    "jsonrpc": "2.0", "id": id, "result": {"stopReason": "end_turn"}}}),
            )
            .await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq }));
        }
        // With no turn running, a message starts its turn at once, and its row names that turn.
        let (sent, taken) =
            tokio::join!(send_as_app(&rig.daemon, &uid, "r-1", "think hard"), async {
                host_takes(&mut played, 6, "done").await
            });
        assert!(matches!(sent, SendTextResult::Sent { .. }), "{sent:?}");
        let (uuid, _) = taken;
        let row = stored(&rig, &uid)
            .into_iter()
            .find(|event| {
                event["kind"] == "user_message" && event["payload"]["text"] == "think hard"
            })
            .expect("the person's row");
        assert_eq!(row["turn_id"], uuid.as_str(), "{row}");
        stop(&played.dir);
    }

    #[tokio::test]
    async fn an_antigravity_stop_is_aborted_by_its_prompts_cancelled_reply() {
        let rig = rig();
        let (uid, mut played) = antigravity_run(&rig).await;
        let turn = played.start_uuid();
        say(
            &mut played.write,
            serde_json::json!({"type": "acp", "seq": 3, "turn": turn, "message": {"jsonrpc": "2.0",
                "method": "session/update", "params": {"sessionId": "sess-1", "update": {
                "sessionUpdate": "tool_call", "toolCallId": "call_1", "title": "sleep 60",
                "kind": "execute", "status": "in_progress"}}}}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        // A Stop of a turn the host is not running is refused in Antigravity's name.
        let (refused, _) = tokio::join!(
            stop_as_app(&rig.daemon, &uid, "stop-0", "not-the-turn"),
            async {
                let (uuid, _) = host_reads_stop(&mut played).await;
                host_refuses_stop(&mut played, 4, &uuid).await;
            }
        );
        assert_eq!(
            refused,
            protocol::ws::InterruptResult::Rejected {
                reason: crate::codex_refusals::hosted_turn_not_running("Antigravity")
            }
        );
        let (stopped, _) = tokio::join!(stop_as_app(&rig.daemon, &uid, "stop-1", &turn), async {
            let (uuid, named) = host_reads_stop(&mut played).await;
            assert_eq!(named, turn);
            say(
                &mut played.write,
                serde_json::json!({"type": "acp", "seq": 5, "turn": turn, "message": {
                    "jsonrpc": "2.0", "id": 3, "result": {"stopReason": "cancelled"}}}),
            )
            .await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
            say(
                &mut played.write,
                serde_json::json!({"type": "outcome", "seq": 6, "uuid": uuid, "status": "done",
                                   "terminal_reason": "cancelled", "cancelled": []}),
            )
            .await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 6 }));
        });
        assert_eq!(
            stopped,
            protocol::ws::InterruptResult::Aborted {
                turn_id: turn.clone()
            }
        );
        assert_eq!(
            stop_record(&rig.daemon, &uid, "stop-1").await.as_deref(),
            Some("aborted")
        );
        assert!(stored(&rig, &uid)
            .iter()
            .any(|event| event["kind"] == "turn_complete" && event["turn_id"] == turn.as_str()));
        stop(&played.dir);
    }

    /// **B7 part 2 S1, S4 and S7: a Stop aborts the running turn, a second one waits, and
    /// the message it cancelled is marked.** The app's Stop reaches the host as
    /// `interrupt` naming the turn. A second Stop of the turn while the first waits is
    /// refused at once, and nothing more reaches the host. The host files the turn's end
    /// and then its outcome: the Stop is `aborted`, after the turn's `turn_complete`, and
    /// recorded so; a retry is a `duplicate` and sends nothing. Of the person's two
    /// messages, both sent and filed before the Stop, the one the receipt lists gets one
    /// `send_not_sent` with its request id, as its own row carries, and the other none; a
    /// uuid that names no message files nothing.
    #[tokio::test]
    async fn a_stop_aborts_the_running_turn_and_marks_the_message_it_cancelled() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        turn_begins(&mut played, 3, "turn-1").await;
        let (sent, _) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-1", "and the docs"),
            host_takes(&mut played, 4, "done")
        );
        assert!(matches!(sent, SendTextResult::Sent { .. }), "{sent:?}");
        let (ran, _) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-2", "and the tests"),
            host_takes(&mut played, 5, "done")
        );
        assert!(matches!(ran, SendTextResult::Sent { .. }), "{ran:?}");
        let cancelled = [send_uuid(&uid, "r-1"), "a-uuid-of-no-send".to_string()];
        let (first, second) =
            tokio::join!(stop_as_app(&rig.daemon, &uid, "stop-1", "turn-1"), async {
                let (uuid, turn) = host_reads_stop(&mut played).await;
                assert_eq!(turn, "turn-1");
                let second = stop_as_app(&rig.daemon, &uid, "stop-2", "turn-1").await;
                host_ends_turn(&mut played, 6, &uuid, "aborted_tools", &cancelled).await;
                second
            });
        assert_eq!(
            first,
            protocol::ws::InterruptResult::Aborted {
                turn_id: "turn-1".into()
            }
        );
        assert_eq!(
            second,
            protocol::ws::InterruptResult::Rejected {
                reason: crate::codex_refusals::INTERRUPT_ALREADY_WAITING.into()
            }
        );
        assert!(stored(&rig, &uid)
            .iter()
            .any(|event| event["kind"] == "turn_complete" && event["turn_id"] == "turn-1"));
        assert_eq!(
            stop_record(&rig.daemon, &uid, "stop-1").await.as_deref(),
            Some("aborted")
        );
        assert_eq!(stop_record(&rig.daemon, &uid, "stop-2").await, None);
        assert_eq!(
            not_sent_notices(&rig, &uid),
            [serde_json::json!({"notification_type": "send_not_sent",
                "message": "Not sent: stopped", "request_id": "r-1", "reason": "stopped"})]
        );
        let row = stored(&rig, &uid)
            .into_iter()
            .find(|event| {
                event["kind"] == "user_message" && event["payload"]["text"] == "and the docs"
            })
            .expect("the person's row");
        assert_eq!(row["payload"]["request_id"], "r-1");
        assert_eq!(
            stop_as_app(&rig.daemon, &uid, "stop-1", "turn-1").await,
            protocol::ws::InterruptResult::Duplicate {
                turn_id: "turn-1".into()
            }
        );
        assert_eq!(next(&mut played.lines).await, None, "nothing sent again");
        stop(&played.dir);
    }

    /// **The messages a Stop cancelled are marked in the order they were sent.** Two
    /// messages queued behind the running turn, sent as `r-b` then `r-a` (the reverse of their
    /// request ids' order, which is the table's key), are both cancelled by the Stop, and the
    /// receipt lists them in yet another order; their `send_not_sent` notices are filed `r-b`
    /// then `r-a`, as the person sent them, which is the order the apps restore them in.
    #[tokio::test]
    async fn the_messages_a_stop_cancelled_are_marked_in_the_order_they_were_sent() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        turn_begins(&mut played, 3, "turn-1").await;
        let (first, _) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-b", "first queued"),
            host_takes(&mut played, 4, "done")
        );
        assert!(matches!(first, SendTextResult::Sent { .. }), "{first:?}");
        let (second, _) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-a", "second queued"),
            host_takes(&mut played, 5, "done")
        );
        assert!(matches!(second, SendTextResult::Sent { .. }), "{second:?}");
        let cancelled = [send_uuid(&uid, "r-a"), send_uuid(&uid, "r-b")];
        let (stopped, _) =
            tokio::join!(stop_as_app(&rig.daemon, &uid, "stop-1", "turn-1"), async {
                let (uuid, _) = host_reads_stop(&mut played).await;
                host_ends_turn(&mut played, 6, &uuid, "aborted_tools", &cancelled).await;
            });
        assert_eq!(
            stopped,
            protocol::ws::InterruptResult::Aborted {
                turn_id: "turn-1".into()
            }
        );
        let order: Vec<_> = not_sent_notices(&rig, &uid)
            .into_iter()
            .map(|notice| notice["request_id"].clone())
            .collect();
        assert_eq!(order, ["r-b", "r-a"]);
        stop(&played.dir);
    }

    /// **The messages an Antigravity Stop cancelled are marked in the order they were sent**, as Claude's are: two
    /// messages its host holds behind the running prompt, sent `r-b` then `r-a`, are both listed in the Stop's receipt
    /// (in the other order), and their `send_not_sent` notices are filed `r-b` then `r-a`, each joined by its request
    /// id to the person's row that holds its words.
    #[tokio::test]
    async fn the_messages_an_antigravity_stop_cancelled_are_marked_in_the_order_they_were_sent() {
        let rig = rig();
        let (uid, mut played) = antigravity_run(&rig).await;
        let turn = played.start_uuid();
        let (first, _) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-b", "first queued"),
            host_takes(&mut played, 3, "done")
        );
        assert!(matches!(first, SendTextResult::Sent { .. }), "{first:?}");
        let (second, _) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-a", "second queued"),
            host_takes(&mut played, 4, "done")
        );
        assert!(matches!(second, SendTextResult::Sent { .. }), "{second:?}");
        let cancelled = vec![send_uuid(&uid, "r-a"), send_uuid(&uid, "r-b")];
        let (stopped, _) = tokio::join!(stop_as_app(&rig.daemon, &uid, "stop-1", &turn), async {
            let (uuid, _) = host_reads_stop(&mut played).await;
            say(
                &mut played.write,
                serde_json::json!({"type": "acp", "seq": 5, "turn": turn, "message": {
                    "jsonrpc": "2.0", "id": 3, "result": {"stopReason": "cancelled"}}}),
            )
            .await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
            say(
                &mut played.write,
                serde_json::json!({"type": "outcome", "seq": 6, "uuid": uuid, "status": "done",
                                   "terminal_reason": "cancelled", "cancelled": cancelled}),
            )
            .await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 6 }));
        });
        assert_eq!(
            stopped,
            protocol::ws::InterruptResult::Aborted {
                turn_id: turn.clone()
            }
        );
        let notices = not_sent_notices(&rig, &uid);
        let order: Vec<_> = notices
            .iter()
            .map(|notice| notice["request_id"].clone())
            .collect();
        assert_eq!(order, ["r-b", "r-a"]);
        assert!(notices.iter().all(|notice| notice["reason"] == "stopped"));
        let rows: Vec<_> = stored(&rig, &uid)
            .into_iter()
            .filter(|event| {
                event["kind"] == "user_message" && event["payload"]["request_id"].is_string()
            })
            .map(|event| {
                (
                    event["payload"]["request_id"].as_str().unwrap().to_string(),
                    event["payload"]["text"]
                        .as_str()
                        .unwrap_or_default()
                        .to_string(),
                )
            })
            .collect();
        assert_eq!(
            rows,
            [
                ("r-b".to_string(), "first queued".to_string()),
                ("r-a".to_string(), "second queued".to_string())
            ]
        );
        stop(&played.dir);
    }

    /// **B7 part 2 S2 and S3: a turn that ended on its own, and one the host is not
    /// running.** A Stop whose turn ended `completed` before the interrupt took is refused
    /// with that fact and recorded so. One the host refuses (not the turn it runs) is
    /// refused as such and its claim given back: the same request id is a first attempt
    /// again, and reaches the host.
    #[tokio::test]
    async fn a_stop_of_a_turn_that_ended_or_is_not_running_says_so() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        turn_begins(&mut played, 3, "turn-2").await;
        let (ended, _) = tokio::join!(stop_as_app(&rig.daemon, &uid, "stop-3", "turn-2"), async {
            let (uuid, _) = host_reads_stop(&mut played).await;
            host_ends_turn(&mut played, 4, &uuid, "completed", &[]).await;
        });
        assert_eq!(
            ended,
            protocol::ws::InterruptResult::Rejected {
                reason: crate::codex_refusals::interrupt_turn_ended_itself("completed")
            }
        );
        assert_eq!(
            stop_record(&rig.daemon, &uid, "stop-3").await.as_deref(),
            Some("turn_ended")
        );
        turn_begins(&mut played, 6, "turn-3").await;
        let (refused, _) =
            tokio::join!(stop_as_app(&rig.daemon, &uid, "stop-4", "turn-3"), async {
                let (uuid, _) = host_reads_stop(&mut played).await;
                host_refuses_stop(&mut played, 7, &uuid).await;
            });
        assert_eq!(
            refused,
            protocol::ws::InterruptResult::Rejected {
                reason: crate::codex_refusals::hosted_turn_not_running("Claude")
            }
        );
        assert_eq!(stop_record(&rig.daemon, &uid, "stop-4").await, None);
        let (again, _) = tokio::join!(stop_as_app(&rig.daemon, &uid, "stop-4", "turn-3"), async {
            let (uuid, _) = host_reads_stop(&mut played).await;
            host_ends_turn(&mut played, 8, &uuid, "aborted_streaming", &[]).await;
        });
        assert_eq!(
            again,
            protocol::ws::InterruptResult::Aborted {
                turn_id: "turn-3".into()
            }
        );
        stop(&played.dir);
    }

    /// **B7 part 2 S5: a Stop that cannot reach a running turn is refused, with no
    /// claim.** A stale hash and an empty turn; a run ending (`stopping`); a run whose
    /// link is not attached; one that has ended; one still starting. None claims anything
    /// or reaches a host.
    #[tokio::test]
    async fn a_stop_that_cannot_reach_a_running_turn_is_refused_with_no_claim() {
        let says = |reason: &str| protocol::ws::InterruptResult::Rejected {
            reason: reason.to_string(),
        };
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        turn_begins(&mut played, 3, "turn-1").await;
        assert_eq!(
            rig.daemon
                .interrupt(&uid, "stop-1", "turn-1", "not-the-hash")
                .await,
            says(crate::codex_refusals::INTERRUPT_STALE_HASH)
        );
        assert_eq!(
            stop_as_app(&rig.daemon, &uid, "stop-1", "").await,
            says(crate::codex_refusals::INTERRUPT_NAMES_NO_TURN)
        );
        assert_eq!(rig.daemon.stop_run(&uid).await, StopRunResult::Stopping);
        assert!(matches!(
            next(&mut played.lines).await,
            Some(ToHost::Stop { .. })
        ));
        assert_eq!(
            stop_as_app(&rig.daemon, &uid, "stop-1", "turn-1").await,
            says(crate::codex_refusals::INTERRUPT_ALREADY_WAITING)
        );
        assert_eq!(
            next(&mut played.lines).await,
            None,
            "nothing reached the host"
        );
        assert_eq!(stop_record(&rig.daemon, &uid, "stop-1").await, None);
        stop(&played.dir);

        let rig = self::rig();
        let played = live_run(&rig).await;
        let uid = played.uid.clone();
        let dir = played.dir.clone();
        drop(played);
        until_detached(&rig.daemon, &uid).await;
        assert_eq!(
            stop_as_app(&rig.daemon, &uid, "stop-1", "turn-1").await,
            says(crate::codex_refusals::ENGINE_NO_CONNECTION)
        );
        assert_eq!(stop_record(&rig.daemon, &uid, "stop-1").await, None);
        stop(&dir);

        let rig = self::rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 3, "code": 0}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        assert_eq!(
            stop_as_app(&rig.daemon, &uid, "stop-1", "turn-1").await,
            says(crate::codex_refusals::INTERRUPT_RUN_IS_GONE)
        );
        assert_eq!(stop_record(&rig.daemon, &uid, "stop-1").await, None);
        stop(&played.dir);

        let rig = self::rig();
        let cwd = rig.root.to_str().unwrap().to_string();
        let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
        let (starting, _) = begun(&rig, &cwd, &host, Trust::Trusted).await;
        assert_eq!(
            stop_as_app(&rig.daemon, &starting, "stop-1", "turn-1").await,
            says(&crate::codex_refusals::hosted_turn_not_running("Claude"))
        );
        assert_eq!(stop_record(&rig.daemon, &starting, "stop-1").await, None);
    }

    /// **B7 part 2 S6: a Stop whose link ends before its outcome.** It is unknown, never
    /// "nothing was sent", and its claim stays: a retry before any restart is unknown too.
    /// A restarted ccd's sweep settles it unknown; the host's replayed outcome then marks
    /// the message it cancelled, once across a second replay, and a retry stays unknown.
    #[tokio::test]
    async fn a_stop_whose_link_ends_before_its_outcome_stays_unknown() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let dir = played.dir.clone();
        turn_begins(&mut played, 3, "turn-1").await;
        let (sent, _) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-1", "and the docs"),
            host_takes(&mut played, 4, "done")
        );
        assert!(matches!(sent, SendTextResult::Sent { .. }), "{sent:?}");
        let (lost, uuid) =
            tokio::join!(stop_as_app(&rig.daemon, &uid, "stop-1", "turn-1"), async {
                let (uuid, _) = host_reads_stop(&mut played).await;
                drop(played);
                uuid
            });
        assert_eq!(
            lost,
            protocol::ws::InterruptResult::Indeterminate {
                reason: crate::codex_refusals::interrupt_settled_unknown(
                    crate::codex_refusals::CLAUDE_CONNECTION_ENDED
                )
            }
        );
        assert_eq!(
            stop_record(&rig.daemon, &uid, "stop-1").await.as_deref(),
            Some("applying")
        );
        until_detached(&rig.daemon, &uid).await;
        let unknown = protocol::ws::InterruptResult::Indeterminate {
            reason: crate::codex_refusals::INTERRUPT_ALREADY_SENT_UNKNOWN.into(),
        };
        assert_eq!(
            stop_as_app(&rig.daemon, &uid, "stop-1", "turn-1").await,
            unknown
        );
        let (restarted, mut lines, mut write) = restarted(&rig, &dir).await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 4 }));
        let outcome = |seq: u64| {
            serde_json::json!({"type": "outcome", "seq": seq, "uuid": uuid, "status": "done",
                "terminal_reason": "aborted_tools", "cancelled": [send_uuid(&uid, "r-1")]})
        };
        say(&mut write, outcome(5)).await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 5 }));
        say(&mut write, outcome(6)).await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 6 }));
        assert_eq!(
            not_sent_notices(&rig, &uid)
                .iter()
                .map(|notice| notice["request_id"].clone())
                .collect::<Vec<_>>(),
            [serde_json::json!("r-1")]
        );
        assert_eq!(
            stop_record(&restarted, &uid, "stop-1").await.as_deref(),
            Some("indeterminate")
        );
        assert_eq!(
            stop_as_app(&restarted, &uid, "stop-1", "turn-1").await,
            unknown
        );
        stop(&dir);
    }

    /// **B7 part 2 S8: a card open at a Stop reads stopped.** The host withdraws the open
    /// request while the Stop waits, and its card closes saying the turn was stopped; a
    /// card withdrawn with no Stop waiting keeps saying the session ended.
    #[tokio::test]
    async fn a_card_open_at_a_stop_reads_stopped() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        turn_begins(&mut played, 3, "turn-1").await;
        host_asks(&mut played, 4, "toolu_1", serde_json::json!({})).await;
        let withdrawn = |seq: u64, tool_use_id: &str| serde_json::json!({"type": "withdrawn", "seq": seq, "tool_use_id": tool_use_id});
        let (stopped, _) =
            tokio::join!(stop_as_app(&rig.daemon, &uid, "stop-1", "turn-1"), async {
                let (uuid, _) = host_reads_stop(&mut played).await;
                say(&mut played.write, withdrawn(5, "toolu_1")).await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
                host_ends_turn(&mut played, 6, &uuid, "aborted_tools", &[]).await;
            });
        assert!(
            matches!(stopped, protocol::ws::InterruptResult::Aborted { .. }),
            "{stopped:?}"
        );
        turn_begins(&mut played, 8, "turn-2").await;
        host_asks(&mut played, 9, "toolu_2", serde_json::json!({})).await;
        say(&mut played.write, withdrawn(10, "toolu_2")).await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 10 }));
        let detail = |request_id: &str| {
            stored(&rig, &uid)
                .into_iter()
                .find(|event| event["source_event_id"] == format!("resolved:{request_id}"))
                .map(|event| event["payload"]["detail"].clone())
        };
        assert_eq!(
            detail("toolu_1"),
            Some(serde_json::json!(
                "The turn was stopped before anyone answered."
            ))
        );
        assert_eq!(
            detail("toolu_2"),
            Some(serde_json::json!(
                "the session ended before anyone answered"
            ))
        );
        assert_eq!(cards(&rig.daemon, &uid).await, (vec![], vec![]));
        stop(&played.dir);
    }

    /// **A hosted run's card nobody answered, closed by its run's end and by a Stop, as an
    /// app is sent it.** `fixtures/claude/card-closed-unanswered-wire.json` is emitted by this
    /// build; a copy of it under `ios/` is kept byte-identical by
    /// `fixtures/check-duplicated-fixtures.sh`.
    #[tokio::test]
    async fn the_card_closed_unanswered_wire_fixture_is_what_this_build_emits() {
        const FIXTURE: &str =
            include_str!("../../../fixtures/claude/card-closed-unanswered-wire.json");
        let committed: serde_json::Value = serde_json::from_str(FIXTURE).unwrap();
        assert_eq!(
            derived_card_closed_unanswered_wire().await,
            committed,
            "the committed card-closed-unanswered wire no longer matches what this build emits. \
             Regenerate it with cargo test -p ccd --bin ccd -- --ignored \
             regenerate_the_card_closed_unanswered_wire_fixture, then copy it over its copy \
             under ios/"
        );
    }

    /// Rewrite `fixtures/claude/card-closed-unanswered-wire.json` with what this build emits.
    #[tokio::test]
    #[ignore = "generator, not a gate"]
    async fn regenerate_the_card_closed_unanswered_wire_fixture() {
        let wire =
            serde_json::to_string_pretty(&derived_card_closed_unanswered_wire().await).unwrap();
        std::fs::write(
            concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../../fixtures/claude/card-closed-unanswered-wire.json"
            ),
            wire + "\n",
        )
        .unwrap();
    }

    /// Two hosted runs, each with a card open in a turn: one whose run ends (End run ends
    /// its host), one whose turn an app's Stop ends. Each card's `approval_request` and
    /// `approval_resolved` as the `event` frames an app is sent, with the run's uid, the clock
    /// reads and the request's own times pinned.
    async fn derived_card_closed_unanswered_wire() -> serde_json::Value {
        // The run ends with the card open: its host exits, as End run ends it.
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        turn_begins(&mut played, 3, "turn-1").await;
        host_asks(&mut played, 4, "toolu_1", serde_json::json!({})).await;
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 5, "code": 0}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
        let deadline = std::time::Instant::now() + Duration::from_secs(10);
        while cards(&rig.daemon, &uid).await != (vec![], vec![]) {
            assert!(
                std::time::Instant::now() < deadline,
                "the card outlived its run"
            );
            tokio::time::sleep(POLL).await;
        }
        let run_ended = card_frames(&rig, &uid).await;
        stop(&played.dir);

        // An app's Stop ends the turn: the host withdraws the request while the Stop waits.
        let rig = self::rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        turn_begins(&mut played, 3, "turn-1").await;
        host_asks(&mut played, 4, "toolu_1", serde_json::json!({})).await;
        let (stopped, _) =
            tokio::join!(stop_as_app(&rig.daemon, &uid, "stop-1", "turn-1"), async {
                let (uuid, _) = host_reads_stop(&mut played).await;
                say(
                    &mut played.write,
                    serde_json::json!({"type": "withdrawn", "seq": 5, "tool_use_id": "toolu_1"}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
                host_ends_turn(&mut played, 6, &uuid, "aborted_tools", &[]).await;
            });
        assert!(
            matches!(stopped, protocol::ws::InterruptResult::Aborted { .. }),
            "{stopped:?}"
        );
        let turn_stopped = card_frames(&rig, &uid).await;
        stop(&played.dir);

        serde_json::json!({
            "closed_by_run_end": run_ended,
            "closed_by_stop": turn_stopped,
        })
    }

    /// The run `uid`'s card events (`approval_request`, `approval_resolved`) as the `event`
    /// frames an app is sent, with its uid (a resolution's payload names it too), the clock reads
    /// and the card's own times pinned.
    async fn card_frames(rig: &Rig, uid: &str) -> Vec<serde_json::Value> {
        let pinned = "01K1B3XQ8ZC0DE5FGH7CL05ED0";
        rig.daemon
            .db
            .events_after(uid.to_string(), 0, 100)
            .await
            .unwrap()
            .into_iter()
            .filter(|event| {
                matches!(
                    event.kind,
                    EventKind::ApprovalRequest | EventKind::ApprovalResolved
                )
            })
            .map(|event| {
                let mut frame =
                    serde_json::to_value(protocol::ws::ServerMessage::Event { event }).unwrap();
                let event = &mut frame["event"];
                assert_eq!(event["session_uid"], uid);
                event["session_uid"] = pinned.into();
                event["session_id"] = pinned.into();
                event["ts"] = "2026-11-18T01:00:00.000Z".into();
                if event["payload"].get("session_id").is_some() {
                    assert_eq!(event["payload"]["session_id"], uid);
                    event["payload"]["session_id"] = pinned.into();
                }
                for clock in ["resolved_at", "requested_at", "expires_at"] {
                    if event["payload"].get(clock).is_some() {
                        event["payload"][clock] = "2026-11-18T01:00:00Z".into();
                    }
                }
                frame
            })
            .collect()
    }

    /// **Stop on a Claude run, as a minor-37 daemon sends it, emitted by this build.** A copy
    /// of it under `ios/` is kept byte-identical by `fixtures/check-duplicated-fixtures.sh`.
    #[tokio::test]
    async fn the_minor_37_wire_fixture_is_what_this_build_emits() {
        const FIXTURE: &str = include_str!("../../../fixtures/claude/minor-37-wire.json");
        let committed: serde_json::Value = serde_json::from_str(FIXTURE).unwrap();
        assert_eq!(
            derived_minor_37_wire().await,
            committed,
            "the committed minor-37 wire contract no longer matches what this build emits. \
             Regenerate it with cargo test -p ccd --bin ccd -- --ignored \
             regenerate_the_minor_37_wire_fixture, then copy it over any copy under ios/ \
             (fixtures/check-duplicated-fixtures.sh names them)"
        );
    }

    /// Rewrite `fixtures/claude/minor-37-wire.json` with what this build emits.
    #[tokio::test]
    #[ignore = "generator, not a gate"]
    async fn regenerate_the_minor_37_wire_fixture() {
        let wire = serde_json::to_string_pretty(&derived_minor_37_wire().await).unwrap();
        std::fs::write(
            concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../../fixtures/claude/minor-37-wire.json"
            ),
            wire + "\n",
        )
        .unwrap();
    }

    /// The run `uid`'s `events`, as the wire delivers them, with what differs between runs
    /// pinned, each checked first: the run's uid, which is also its name (to `pinned`), each
    /// event's clock read (to `ts`), and the start's uuid, which names the person's first
    /// words in the daemon's own source id (`say:<start_uuid>`).
    fn pinned_events(
        events: &[protocol::event::Event],
        uid: &str,
        pinned: &str,
        ts: &str,
        start_uuid: &str,
    ) -> serde_json::Value {
        let first_words = format!("say:{start_uuid}");
        let mut wire = serde_json::to_value(events).unwrap();
        for event in wire.as_array_mut().unwrap() {
            assert_eq!(event["session_uid"], uid);
            assert_eq!(event["session_id"], uid);
            assert!(
                protocol::time::unix_ms_from_rfc3339(event["ts"].as_str().unwrap()).is_some(),
                "ts is a clock read: {event}"
            );
            event["session_uid"] = pinned.into();
            event["session_id"] = pinned.into();
            event["ts"] = ts.into();
            if event["source"] == "daemon" && event["kind"] != "link_state" {
                assert_eq!(event["source_event_id"], first_words.as_str(), "{event}");
                event["source_event_id"] = "say:6f1c2a5e-8b3d-4e7f-9a10-2c4d6e8f0a1b".into();
            }
        }
        wire
    }

    /// `summary` as an app reads it in the fleet, with what differs between runs pinned,
    /// each checked first: the run's uid (`uid` to `pinned`), and its name when that is the
    /// uid; the rig's folder (`root`) in `cwd`, and the label made from it; and the clock reads
    /// (the two times). Nothing else of the rig or the run's uid is left in it.
    fn pinned_summary(
        summary: &protocol::event::SessionSummary,
        uid: &str,
        pinned: &str,
        root: &Path,
    ) -> serde_json::Value {
        let mut wire = serde_json::to_value(summary).unwrap();
        assert_eq!(wire["session_uid"], uid);
        wire["session_uid"] = pinned.into();
        if wire["session_id"] == uid {
            wire["session_id"] = pinned.into();
        }
        let root = root.to_str().unwrap();
        if wire["cwd"] == root {
            let label = Path::new(root).file_name().unwrap().to_str().unwrap();
            assert_eq!(wire["project_label"], label);
            wire["cwd"] = "/tmp/cc-rig".into();
            wire["project_label"] = "cc-rig".into();
        }
        for key in ["created_at", "updated_at"] {
            assert!(
                protocol::time::unix_ms_from_rfc3339(wire[key].as_str().unwrap()).is_some(),
                "{key} is a clock read: {wire}"
            );
            wire[key] = "2026-11-15T09:00:00.000Z".into();
        }
        let text = wire.to_string();
        assert!(!text.contains(root) && !text.contains(uid), "{text}");
        wire
    }

    /// The capabilities a paired phone is offered, with `claude_interrupt`; the Interrupt an
    /// app sends for a Claude run's turn; each answer ccd gives a hosted run's Stop, from a
    /// run on a stand-in host (aborted, a second Stop while one waits, ended on its own, not
    /// the turn the host runs, no connection); the person's row of a message, with its
    /// request id; and the notice for that message, which the Stop cancelled. And the
    /// fleet's session summaries an app decides from: the hosted run live, with the turn the
    /// Interrupt names running, and its events then; and the hosted run once its host is
    /// gone and the run has ended.
    async fn derived_minor_37_wire() -> serde_json::Value {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let fixed = "01K1B3XQ8ZC0DE5FGH7JKMNPQR";
        let answer = |request_id: &str, result: protocol::ws::InterruptResult| {
            serde_json::to_value(protocol::ws::ServerMessage::InterruptResult {
                session_id: fixed.into(),
                request_id: request_id.into(),
                result,
            })
            .unwrap()
        };
        let turns = [
            "9d1f0000-0000-4000-8000-000000000011",
            "9d1f0000-0000-4000-8000-000000000012",
            "9d1f0000-0000-4000-8000-000000000013",
        ];
        turn_begins(&mut played, 3, turns[0]).await;
        let hosted_live = pinned_summary(&summary(&rig.daemon, &uid).await, &uid, fixed, &rig.root);
        let hosted_live_events = pinned_events(
            &rig.daemon
                .db
                .events_after(uid.clone(), 0, 100)
                .await
                .unwrap(),
            &uid,
            fixed,
            "2026-11-15T09:00:00.000Z",
            &played.start_uuid(),
        );
        let (_, _) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "send-1", "and the docs"),
            host_takes(&mut played, 4, "done")
        );
        let cancelled = [send_uuid(&uid, "send-1")];
        let (aborted, waiting) =
            tokio::join!(stop_as_app(&rig.daemon, &uid, "stop-1", turns[0]), async {
                let (uuid, _) = host_reads_stop(&mut played).await;
                let waiting = stop_as_app(&rig.daemon, &uid, "stop-2", turns[0]).await;
                host_ends_turn(&mut played, 5, &uuid, "aborted_tools", &cancelled).await;
                waiting
            });
        turn_begins(&mut played, 7, turns[1]).await;
        let (ended, _) = tokio::join!(stop_as_app(&rig.daemon, &uid, "stop-3", turns[1]), async {
            let (uuid, _) = host_reads_stop(&mut played).await;
            host_ends_turn(&mut played, 8, &uuid, "completed", &[]).await;
        });
        turn_begins(&mut played, 10, turns[2]).await;
        let (not_running, _) =
            tokio::join!(stop_as_app(&rig.daemon, &uid, "stop-4", turns[2]), async {
                let (uuid, _) = host_reads_stop(&mut played).await;
                host_refuses_stop(&mut played, 11, &uuid).await;
            });
        let dir = played.dir.clone();
        let events = stored(&rig, &uid);
        drop(played);
        until_detached(&rig.daemon, &uid).await;
        let no_connection = stop_as_app(&rig.daemon, &uid, "stop-5", turns[2]).await;
        let host = pid_in(&dir, "stub.pid");
        stop(&dir);
        for _ in 0..100 {
            // SAFETY: kill(2) with signal 0 only asks whether the pid is in use.
            if unsafe { libc::kill(host, 0) } != 0 {
                break;
            }
            tokio::time::sleep(POLL).await;
        }
        rig.daemon.watch_hosted_runs().await;
        until_ended(&rig, &uid, "exited", None).await;
        let hosted_ended =
            pinned_summary(&summary(&rig.daemon, &uid).await, &uid, fixed, &rig.root);
        let payload = |find: &dyn Fn(&serde_json::Value) -> bool| {
            events
                .iter()
                .find(|event| find(event))
                .map(|event| event["payload"].clone())
                .expect("the event")
        };
        serde_json::json!({
            "hello_ack_capabilities": crate::ws_server::capabilities(&rig.daemon, false, false, true),
            "interrupt_request": serde_json::to_value(protocol::ws::ClientMessage::Interrupt {
                session_id: fixed.into(),
                request_id: "stop-1".into(),
                turn_id: turns[0].into(),
                payload_hash: protocol::hash::interrupt_hash(fixed, turns[0]),
            })
            .unwrap(),
            "interrupt_aborted": answer("stop-1", aborted),
            "interrupt_already_waiting": answer("stop-2", waiting),
            "interrupt_ended_on_its_own": answer("stop-3", ended),
            "interrupt_not_running": answer("stop-4", not_running),
            "interrupt_no_connection": answer("stop-5", no_connection),
            "person_row": payload(&|event| event["kind"] == "user_message"
                && event["payload"]["text"] == "and the docs"),
            "send_not_sent": payload(&|event| event["payload"]["notification_type"] == "send_not_sent"),
            "session_hosted_live": hosted_live,
            "session_hosted_live_events": hosted_live_events,
            "session_hosted_ended": hosted_ended,
        })
    }

    /// The commands of a `commands_changed` as claude gives them: the refused screens'
    /// (`model`, `effort`), a screen-only one (`doctor`), and three it offers (`clear` and
    /// `usage` with no argument hint, `compact` with one).
    fn commands_changed() -> serde_json::Value {
        serde_json::json!({"type": "system", "subtype": "commands_changed",
        "uuid": "9d1f0000-0000-4000-8000-000000000021", "session_id": "5f0c1e2a-0000-4000-8000-000000000001",
        "commands": [
            {"name": "clear", "description": "Clear conversation history and free up context", "argumentHint": "", "builtin": true, "aliases": ["reset", "new"]},
            {"name": "model", "description": "Set the AI model for Claude Code", "argumentHint": "[model]", "builtin": true},
            {"name": "effort", "description": "Set effort level for model usage", "argumentHint": "<low|medium|high|xhigh|max>", "builtin": true},
            {"name": "doctor", "description": "Diagnose and verify your Claude Code installation and settings", "argumentHint": "", "builtin": true},
            {"name": "usage", "description": "Show plan usage limits", "argumentHint": "", "builtin": true, "aliases": ["cost", "stats"]},
            {"name": "compact", "description": "Clear conversation history but keep a summary in context", "argumentHint": "<optional custom summarization instructions>", "builtin": true}
        ]})
    }

    /// A turn's init, as claude's carries the commands it keeps to its own screen.
    async fn init_with_screen_only(played: &mut Played, seq: u64, turn: &str) {
        sdk(
            &mut played.write,
            seq,
            serde_json::json!({"type": "system", "subtype": "init", "uuid": turn,
                               "session_id": "5f0c1e2a-0000-4000-8000-000000000001",
                               "terminal_slash_commands": ["doctor", "send-to-project"]}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq }));
    }

    /// The catalog's names, with each entry, when it is available.
    fn offered(result: &CommandCatalogResult) -> Vec<CommandEntry> {
        match result {
            CommandCatalogResult::Available {
                commands, entries, ..
            } => {
                assert_eq!(
                    commands,
                    &entries
                        .iter()
                        .map(|entry| entry.name.clone())
                        .collect::<Vec<_>>()
                );
                entries.clone()
            }
            other => panic!("not available: {other:?}"),
        }
    }

    /// **B8 G2: a hosted run's menu is what its claude last reported.** `unavailable`
    /// until the first init; then the answer's list, then each `commands_changed`'s,
    /// without the init's screen-only commands and without [`REFUSED_SCREENS`], each
    /// with claude's description and argument hint, the answer's claude version and when
    /// the list was taken; a restarted ccd answers the same. And the other way: every
    /// command claude lists is either offered or one ccd refuses from its app screen (or
    /// claude's screen-only), never both, from the one list.
    #[tokio::test]
    async fn a_hosted_runs_menu_is_what_its_claude_last_reported() {
        let rig = rig();
        let before = protocol::time::now_rfc3339();
        let mut played = live_run(&rig).await;
        let after = protocol::time::now_rfc3339();
        let uid = played.uid.clone();
        assert_eq!(
            rig.daemon.command_catalog(&uid).await,
            CommandCatalogResult::Unavailable {
                reason: "Claude hasn’t listed its commands for this session yet.".into()
            }
        );
        init_with_screen_only(&mut played, 3, "9d1f0000-0000-4000-8000-000000000020").await;
        let first = rig.daemon.command_catalog(&uid).await;
        assert_eq!(
            offered(&first),
            [CommandEntry {
                name: "compact".into(),
                description: String::new(),
                argument_hint: None
            }]
        );
        let CommandCatalogResult::Available {
            claude_version,
            probed_at,
            ..
        } = &first
        else {
            unreachable!()
        };
        assert_eq!(claude_version.as_deref(), Some("2.1.322"));
        assert!(
            before <= *probed_at && *probed_at <= after,
            "{before} {probed_at} {after}"
        );
        sdk(&mut played.write, 4, commands_changed()).await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 4 }));
        let changed = rig.daemon.command_catalog(&uid).await;
        let expected = [
            CommandEntry {
                name: "clear".into(),
                description: "Clear conversation history and free up context".into(),
                argument_hint: None,
            },
            CommandEntry {
                name: "usage".into(),
                description: "Show plan usage limits".into(),
                argument_hint: None,
            },
            CommandEntry {
                name: "compact".into(),
                description: "Clear conversation history but keep a summary in context".into(),
                argument_hint: Some("<optional custom summarization instructions>".into()),
            },
        ];
        assert_eq!(offered(&changed), expected);
        let names: Vec<String> = offered(&changed)
            .into_iter()
            .map(|entry| entry.name)
            .collect();
        for command in commands_changed()["commands"].as_array().unwrap() {
            let name = command["name"].as_str().unwrap();
            let refused = refused_screen(&format!("/{name}")).is_some();
            let screen_only = name == "doctor";
            assert_eq!(
                names.iter().any(|offered| offered == name),
                !refused && !screen_only,
                "{name}"
            );
        }
        for (name, reason) in REFUSED_SCREENS {
            assert_eq!(refused_screen(&format!("/{name}")), Some(reason));
            assert_eq!(refused_screen(&format!("/{name} x")), None, "typed");
        }
        stop(&played.dir);
        let restarted = daemon_on(&rig.root);
        restarted.recover().await;
        assert_eq!(restarted.command_catalog(&uid).await, changed);
    }

    /// A message is a command when its first word names one of claude's commands, an
    /// argument after it or not, a refused screen's (`effort`) among them; a path, a word
    /// claude has no command for, and a name without its slash are messages.
    #[test]
    fn a_message_is_a_command_only_when_claude_has_that_command() {
        let changed = commands_changed();
        let commands = changed["commands"].as_array().unwrap();
        for (text, command) in [
            ("/clear", Some("clear")),
            ("/effort low", Some("effort")),
            ("/compact keep the plan", Some("compact")),
            ("/tmp/x is broken", None),
            ("/nosuch", None),
            ("clear", None),
            ("", None),
        ] {
            assert_eq!(sent_command(text, commands), command, "{text:?}");
        }
        assert_eq!(sent_command("/clear", &[]), None, "no list, no command");
    }

    /// A command typed by one of its aliases is that command, named as typed: claude's
    /// recorded list (sdk-session-0.3.322.jsonl:125) holds `cost` as an alias of `usage`,
    /// and claude's end of `/cost` names `cost`; `help` is in that list under no name.
    #[test]
    fn a_command_typed_by_its_alias_is_that_command() {
        let capture = capture();
        assert_eq!(capture[124]["subtype"], "commands_changed");
        let commands = capture[124]["commands"].as_array().unwrap();
        for (text, command) in [
            ("/cost", Some("cost")),
            ("/usage", Some("usage")),
            ("/help", None),
        ] {
            assert_eq!(sent_command(text, commands), command, "{text:?}");
        }
    }

    #[tokio::test]
    async fn the_minor_38_wire_fixture_is_what_this_build_emits() {
        const FIXTURE: &str = include_str!("../../../fixtures/claude/minor-38-wire.json");
        assert_eq!(
            serde_json::from_str::<serde_json::Value>(FIXTURE).unwrap(),
            derived_minor_38_wire().await,
            "the committed minor 38 wire fixture no longer matches what this build emits. \
             Regenerate it with cargo test -p ccd --bin ccd -- --ignored \
             regenerate_the_minor_38_wire_fixture, then copy it over any copy under ios/ \
             or the Kit"
        );
    }

    /// Rewrite `fixtures/claude/minor-38-wire.json` with what this build emits.
    #[tokio::test]
    #[ignore = "generator, not a gate"]
    async fn regenerate_the_minor_38_wire_fixture() {
        let wire = serde_json::to_string_pretty(&derived_minor_38_wire().await).unwrap();
        std::fs::write(
            concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../../fixtures/claude/minor-38-wire.json"
            ),
            wire + "\n",
        )
        .unwrap();
    }

    /// The capabilities a paired phone is offered; the catalog request an app sends for a
    /// hosted run; the answers before the run's first init and after a `commands_changed`,
    /// from a run on a stand-in host (`probed_at` is when the list was taken, so it is fixed
    /// here); the run's session summary as the fleet gives it once its menu is there, and
    /// again with ccd's connection to its host down, the host still running, with the run's
    /// events as the wire delivers them, its turn still running (claude's init, no result);
    /// a command's
    /// output from each of the SDK's three ways, as the run's events file it; and the
    /// `/status` refusal.
    async fn derived_minor_38_wire() -> serde_json::Value {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let fixed = "01K1B3XQ8ZC0DE5FGH7JKMNPQR";
        let answer = |result: CommandCatalogResult| {
            let mut frame = serde_json::to_value(protocol::ws::ServerMessage::CommandCatalog {
                session_id: fixed.into(),
                result,
            })
            .unwrap();
            if frame["result"]["status"] == "available" {
                frame["result"]["probed_at"] = "2026-11-15T09:00:00Z".into();
            }
            frame
        };
        let before_init = rig.daemon.command_catalog(&uid).await;
        init_with_screen_only(&mut played, 3, "9d1f0000-0000-4000-8000-000000000020").await;
        sdk(&mut played.write, 4, commands_changed()).await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 4 }));
        let available = rig.daemon.command_catalog(&uid).await;
        let hosted_live = pinned_summary(&summary(&rig.daemon, &uid).await, &uid, fixed, &rig.root);
        let outputs = [
            serde_json::json!({"type": "user", "uuid": "9d1f0000-0000-4000-8000-000000000031", "isReplay": true,
                "session_id": "5f0c1e2a-0000-4000-8000-000000000001",
                "message": {"role": "user", "content": "<local-command-stdout>Compacted </local-command-stdout>"}}),
            serde_json::json!({"type": "assistant", "uuid": "9d1f0000-0000-4000-8000-000000000032",
                "session_id": "5f0c1e2a-0000-4000-8000-000000000001",
                "message": {"model": "<synthetic>", "role": "assistant", "content": [{"type": "text", "text": "Set effort level to low (this session only): Quick, straightforward implementation with minimal overhead"}]},
                "local_command_run": {"command": "effort", "args": "low"},
                "local_command_source": "<local-command-stdout>Set effort level to low (this session only): Quick, straightforward implementation with minimal overhead</local-command-stdout>"}),
            serde_json::json!({"type": "system", "subtype": "local_command_output", "uuid": "9d1f0000-0000-4000-8000-000000000033",
                "session_id": "5f0c1e2a-0000-4000-8000-000000000001",
                "content": "Current session: 3% used"}),
        ];
        for (seq, message) in (5..).zip(outputs) {
            sdk(&mut played.write, seq, message).await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq }));
        }
        let status = send_as_app(&rig.daemon, &uid, "status-1", "/status").await;
        let events = stored(&rig, &uid);
        let dir = played.dir.clone();
        let start_uuid = played.start_uuid();
        drop(played);
        until_detached(&rig.daemon, &uid).await;
        let hosted_detached =
            pinned_summary(&summary(&rig.daemon, &uid).await, &uid, fixed, &rig.root);
        assert!(rig.daemon.db.turn_running(uid.clone()).await.unwrap());
        let hosted_detached_events = pinned_events(
            &rig.daemon
                .db
                .events_after(uid.clone(), 0, 100)
                .await
                .unwrap(),
            &uid,
            fixed,
            "2026-11-15T09:00:00.000Z",
            &start_uuid,
        );
        stop(&dir);
        let row = |item: &str| {
            events
                .iter()
                .find(|event| event["item_id"] == item)
                .map(
                    |event| serde_json::json!({"kind": event["kind"], "payload": event["payload"]}),
                )
                .expect("the event")
        };
        serde_json::json!({
            "hello_ack_capabilities": crate::ws_server::capabilities(&rig.daemon, false, false, true),
            "session_hosted_live": hosted_live,
            "session_hosted_detached": hosted_detached,
            "session_hosted_detached_events": hosted_detached_events,
            "catalog_request": serde_json::to_value(protocol::ws::ClientMessage::GetCommandCatalog {
                session_id: fixed.into(),
            })
            .unwrap(),
            "catalog_before_first_init": answer(before_init),
            "catalog": answer(available),
            "output_replayed": row("9d1f0000-0000-4000-8000-000000000031"),
            "output_effort": row("9d1f0000-0000-4000-8000-000000000032"),
            "output_local_command": row("9d1f0000-0000-4000-8000-000000000033"),
            "status_refused": serde_json::to_value(protocol::ws::ServerMessage::SendTextResult {
                session_id: fixed.into(),
                result: status,
            })
            .unwrap(),
        })
    }

    /// The host's side of one settings line: it reads it, then answers `status` (with
    /// `detail`) as message `seq` and reads ccd's ack. The line, its uuid cleared.
    async fn host_answers_setting(
        played: &mut Played,
        seq: u64,
        status: &str,
        detail: Option<&str>,
    ) -> ToHost {
        let line = next(&mut played.lines)
            .await
            .expect("a settings line reached the host");
        let (uuid, cleared) = match line {
            ToHost::SetModel {
                uuid,
                model,
                effort,
            } => (
                uuid,
                ToHost::SetModel {
                    uuid: String::new(),
                    model,
                    effort,
                },
            ),
            ToHost::SetMode { uuid, mode } => (
                uuid,
                ToHost::SetMode {
                    uuid: String::new(),
                    mode,
                },
            ),
            other => panic!("not a settings line: {other:?}"),
        };
        let mut outcome =
            serde_json::json!({"type": "outcome", "seq": seq, "uuid": uuid, "status": status});
        if let Some(detail) = detail {
            outcome["detail"] = detail.into();
        }
        say(&mut played.write, outcome).await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq }));
        cleared
    }

    fn set_model(model: Option<&str>, effort: Option<&str>) -> Setting {
        Setting::Model {
            model: model.map(str::to_string),
            effort: effort.map(str::to_string),
        }
    }

    fn model_line(model: Option<&str>, effort: Option<&str>) -> ToHost {
        ToHost::SetModel {
            uuid: String::new(),
            model: model.map(str::to_string),
            effort: effort.map(str::to_string),
        }
    }

    fn refusal(result: SettingResult) -> String {
        match result {
            SettingResult::Refused { reason } => reason,
            other => panic!("not refused: {other:?}"),
        }
    }

    /// **B8 part 2 S2, and 215 G1: a setting is checked before anything reaches the host.** A
    /// change naming nothing, a model or an effort the run's menus do not list, a mode not
    /// among the four, and `bypassPermissions` without the person's confirmation are refused
    /// with nothing sent; so is any change to a run not running.
    #[tokio::test]
    async fn a_setting_is_checked_before_anything_reaches_the_host() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        for (setting, reason) in [
            (
                set_model(None, None),
                "Choose a model or an effort; nothing was changed.",
            ),
            (
                set_model(Some("gpt-9"), None),
                "Claude doesn’t offer that model in this session; nothing was changed.",
            ),
            (
                set_model(Some("sonnet"), Some("turbo")),
                "Claude doesn’t offer that effort in this session; nothing was changed.",
            ),
            (
                Setting::Mode {
                    mode: "bypassPermissions".into(),
                    confirmed: false,
                },
                "Turning on Full Access needs your confirmation in the app; nothing was changed.",
            ),
            (
                Setting::Mode {
                    mode: "dontAsk".into(),
                    confirmed: false,
                },
                "That permission mode isn’t offered in this session; nothing was changed.",
            ),
        ] {
            assert_eq!(refusal(rig.daemon.set_setting(&uid, setting).await), reason);
        }
        assert_eq!(next(&mut played.lines).await, None, "nothing sent");
        force_lifecycle(&rig, &uid, "stopping");
        assert_eq!(
            refusal(
                rig.daemon
                    .set_setting(
                        &uid,
                        Setting::Mode {
                            mode: "plan".into(),
                            confirmed: false
                        }
                    )
                    .await
            ),
            "This session isn’t running, so nothing was changed."
        );
        stop(&played.dir);
    }

    /// **A Claude Code run goes back to its own default effort.** `default`, no level of any model's menu, is taken
    /// as the run's way back: the host is told `default` (it applies claude's reset), the run's effort is then
    /// `default`, and the notice reads "Effort set to default". Any other effort the menus do not list is still
    /// refused (`a_setting_is_checked_before_anything_reaches_the_host`).
    #[tokio::test]
    async fn a_claude_run_goes_back_to_its_default_effort() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let (high, _) = tokio::join!(
            rig.daemon.set_setting(&uid, set_model(None, Some("high"))),
            host_answers_setting(&mut played, 3, "done", None)
        );
        assert!(matches!(high, SettingResult::Applied { .. }), "{high:?}");
        let (reset, line) = tokio::join!(
            rig.daemon
                .set_setting(&uid, set_model(None, Some("default"))),
            host_answers_setting(&mut played, 4, "done", None)
        );
        assert_eq!(line, model_line(None, Some("default")));
        assert!(matches!(reset, SettingResult::Applied { .. }), "{reset:?}");
        let fact = summary(&rig.daemon, &uid)
            .await
            .effort
            .expect("the run's effort");
        assert_eq!(fact.value, "default");
        let notices: Vec<serde_json::Value> = stored(&rig, &uid)
            .into_iter()
            .filter(|event| event["payload"]["notification_type"] == "model_set")
            .map(|event| event["payload"].clone())
            .collect();
        assert_eq!(
            notices.last(),
            Some(
                &serde_json::json!({"notification_type": "model_set", "effort": "default",
                                     "message": "Effort set to default"})
            )
        );
        stop(&played.dir);
    }

    /// **215 G2: Full Access, confirmed in the app, reaches the host.** With the
    /// person's confirmation the host reads `set_mode bypassPermissions`, and the app is told
    /// what claude answered: applied.
    #[tokio::test]
    async fn bypass_permissions_confirmed_in_the_app_reaches_the_host() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let (result, line) = tokio::join!(
            rig.daemon.set_setting(
                &uid,
                Setting::Mode {
                    mode: "bypassPermissions".into(),
                    confirmed: true
                }
            ),
            host_answers_setting(&mut played, 3, "done", None)
        );
        assert_eq!(
            line,
            ToHost::SetMode {
                uuid: String::new(),
                mode: "bypassPermissions".into()
            }
        );
        assert_eq!(
            result,
            SettingResult::Applied {
                applies: Applies::Now
            }
        );
        stop(&played.dir);
    }

    /// **215 G6: a confirmed Full Access lasts as long as its process, and no start
    /// names a mode.** Across a ccd restart the host and its claude carry on as the same
    /// process: the restarted daemon reads the run's mode from the store, as claude reported
    /// it, and sends the host no `set_mode`. A start, the line ccd keeps to send again, names
    /// no mode, so a claude ccd starts or sends a kept start to begins in the person's own
    /// default, never in a mode confirmed for another process; a relaunch names Bypass
    /// permissions neither ([`relaunch_mode`]).
    #[tokio::test]
    async fn a_confirmed_bypass_lasts_across_a_restart_and_no_start_names_a_mode() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let (result, _) = tokio::join!(
            rig.daemon.set_setting(
                &uid,
                Setting::Mode {
                    mode: "bypassPermissions".into(),
                    confirmed: true
                }
            ),
            host_answers_setting(&mut played, 3, "done", None)
        );
        assert!(
            matches!(result, SettingResult::Applied { .. }),
            "{result:?}"
        );
        // claude's own report of the mode, as it writes one after `setPermissionMode`.
        sdk(
            &mut played.write,
            4,
            serde_json::json!({"type": "system", "subtype": "status", "status": null,
                "permissionMode": "bypassPermissions",
                "uuid": "9d1f0000-0000-4000-8000-000000000071",
                "session_id": "5f0c1e2a-0000-4000-8000-000000000001"}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 4 }));
        let (restarted, mut lines, _write) = restarted(&rig, &played.dir).await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 4 }));
        assert_eq!(
            next(&mut lines).await,
            None,
            "the restarted daemon names no mode"
        );
        assert_eq!(
            summary(&restarted, &uid)
                .await
                .permission_mode
                .map(|fact| fact.value),
            Some("bypassPermissions".to_string())
        );
        let kept = rig
            .daemon
            .db
            .hosted_link(uid.clone())
            .await
            .unwrap()
            .and_then(|linked| linked.start)
            .expect("the run's kept start");
        match serde_json::from_str::<ToHost>(&kept).unwrap() {
            ToHost::Start { options, .. } => {
                assert_eq!(options.permission_mode, None, "the kept start names a mode")
            }
            other => panic!("the kept start is {other:?}"),
        }
        stop(&played.dir);
    }

    /// **B8 part 2 S3, S4: a setting reaches the host one part per line, and is answered as
    /// claude answered.** A model while idle applies now, and a mode while a turn runs too (measured on
    /// Claude Code: the rest of the turn ran under it); an effort while a turn runs, from the next turn. A model taken and an effort refused reads
    /// refused, saying so, and files nothing. An effort taken is the run's effort, filed as a
    /// `model_set` notice. Then the
    /// person types `/effort low`: claude's recorded receipt for it is the run's effort, and
    /// still after a restart.
    #[tokio::test]
    async fn a_setting_reaches_the_host_part_by_part_and_is_answered_as_claude_answered() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let (idle, line) = tokio::join!(
            rig.daemon
                .set_setting(&uid, set_model(Some("sonnet"), None)),
            host_answers_setting(&mut played, 3, "done", None)
        );
        assert_eq!(line, model_line(Some("sonnet"), None));
        assert_eq!(
            idle,
            SettingResult::Applied {
                applies: Applies::Now
            }
        );
        turn_begins(&mut played, 4, "9d1f0000-0000-4000-8000-000000000041").await;
        let (running, line) = tokio::join!(
            rig.daemon.set_setting(
                &uid,
                Setting::Mode {
                    mode: "plan".into(),
                    confirmed: false
                }
            ),
            host_answers_setting(&mut played, 5, "done", None)
        );
        assert_eq!(
            line,
            ToHost::SetMode {
                uuid: String::new(),
                mode: "plan".into()
            }
        );
        assert_eq!(
            running,
            SettingResult::Applied {
                applies: Applies::Now
            }
        );
        let (partial, lines) = tokio::join!(
            rig.daemon
                .set_setting(&uid, set_model(Some("default"), Some("low"))),
            async {
                let first = host_answers_setting(&mut played, 6, "done", None).await;
                let second =
                    host_answers_setting(&mut played, 7, "refused", Some("Invalid effort level"))
                        .await;
                (first, second)
            }
        );
        assert_eq!(
            lines,
            (
                model_line(Some("default"), None),
                model_line(None, Some("low"))
            )
        );
        assert_eq!(
            refusal(partial),
            "The model was changed; the effort was not: Invalid effort level"
        );
        assert_eq!(summary(&rig.daemon, &uid).await.effort, None);
        let (effort, line) = tokio::join!(
            rig.daemon.set_setting(&uid, set_model(None, Some("high"))),
            host_answers_setting(&mut played, 8, "done", None)
        );
        assert_eq!(line, model_line(None, Some("high")));
        assert_eq!(
            effort,
            SettingResult::Applied {
                applies: Applies::NextTurn
            }
        );
        let fact = summary(&rig.daemon, &uid)
            .await
            .effort
            .expect("the run's effort");
        assert_eq!(fact.value, "high");
        let notices: Vec<serde_json::Value> = stored(&rig, &uid)
            .into_iter()
            .filter(|event| event["payload"]["notification_type"] == "model_set")
            .map(|event| event["payload"].clone())
            .collect();
        assert_eq!(
            notices,
            [
                serde_json::json!({"notification_type": "model_set", "effort": "high", "message": "Effort set to high"})
            ]
        );
        sdk(&mut played.write, 9, capture()[130].clone()).await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 9 }));
        let typed = summary(&rig.daemon, &uid)
            .await
            .effort
            .expect("the run's effort");
        assert_eq!(typed.value, "low");
        assert!(typed.seq > fact.seq);
        stop(&played.dir);
        let restarted = daemon_on(&rig.root);
        restarted.recover().await;
        assert_eq!(summary(&restarted, &uid).await.effort, Some(typed));
    }

    /// **B8 part 2 S3: an answer that does not come in time, and a link that is down.** No
    /// outcome within the wait reads indeterminate, and the outcome that then comes still
    /// files the effort it set. A run whose link is down sends nothing and reads refused.
    #[tokio::test]
    async fn a_late_answer_reads_indeterminate_and_still_files_and_a_down_link_refuses() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let (late, uuid) = tokio::join!(
            rig.daemon.set_setting(&uid, set_model(None, Some("low"))),
            async {
                let Some(ToHost::SetModel { uuid, .. }) = next(&mut played.lines).await else {
                    panic!("no settings line reached the host");
                };
                uuid
            }
        );
        assert!(
            matches!(late, SettingResult::Indeterminate { .. }),
            "{late:?}"
        );
        assert_eq!(summary(&rig.daemon, &uid).await.effort, None);
        say(
            &mut played.write,
            serde_json::json!({"type": "outcome", "seq": 3, "uuid": uuid, "status": "done"}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        assert_eq!(
            summary(&rig.daemon, &uid)
                .await
                .effort
                .map(|fact| fact.value),
            Some("low".to_string())
        );
        stop(&played.dir);
        let down = self::rig();
        let (dir, detached) =
            detached_run(&down, &stub_host(&down, HOST_PROTOCOL_VERSION, None)).await;
        assert_eq!(
            refusal(
                down.daemon
                    .set_setting(
                        &detached,
                        Setting::Mode {
                            mode: "plan".into(),
                            confirmed: false
                        }
                    )
                    .await
            ),
            "The computer lost its connection to this session, so nothing was changed."
        );
        stop(&dir);
    }

    /// **B8 part 2 S5: a hosted run's menus are its start's answer's.** Each model's value,
    /// name, description and efforts, and the four modes with their names, the one that asks
    /// nothing (`bypassPermissions`) marked `confirm`.
    #[tokio::test]
    async fn a_hosted_runs_menus_are_its_starts_answers() {
        let rig = rig();
        let played = live_run(&rig).await;
        let efforts = ["low", "medium", "high", "xhigh", "max"]
            .map(str::to_string)
            .to_vec();
        assert_eq!(
            summary(&rig.daemon, &played.uid).await.menus,
            Some(RunMenus {
                models: vec![
                    MenuModel {
                        value: "default".into(),
                        label: "Default (recommended)".into(),
                        detail: Some(
                            "Use the default model (currently Opus 5.5) · $4/$20 per Mtok".into()
                        ),
                        resolved_model: Some("claude-opus-5-5".into()),
                        default_effort: None,
                        efforts: efforts.clone(),
                    },
                    MenuModel {
                        value: "sonnet".into(),
                        label: "Sonnet".into(),
                        detail: Some(
                            "Sonnet 5.5 · Efficient for routine tasks · $2/$10 per Mtok".into()
                        ),
                        resolved_model: Some("claude-sonnet-5-5".into()),
                        default_effort: None,
                        efforts,
                    },
                ],
                modes: [
                    ("default", "Ask before edits", false),
                    ("acceptEdits", "Accept edits", false),
                    ("plan", "Plan", false),
                    ("bypassPermissions", "Full Access", true),
                ]
                .map(|(value, label, confirm)| MenuMode {
                    value: value.into(),
                    label: label.into(),
                    confirm,
                })
                .to_vec(),
                selected_model: None,
            })
        );
        stop(&played.dir);
    }

    /// claude's recorded start answer (claude 2.1.319), whose models carry `resolvedModel`.
    fn recorded_start_answer() -> serde_json::Value {
        let line = include_str!("../../../fixtures/claude/initialize-api-key-2.1.319.jsonl")
            .lines()
            .find(|line| line.contains("\"models\""))
            .expect("the answer's line");
        serde_json::from_str::<serde_json::Value>(line).unwrap()["response"]["response"].clone()
    }

    /// A run's menu starts with the mode claude starts a run in when no setting names another,
    /// the one that asks before acting, as claude's recorded start answer reports it
    /// (`current_permission_mode`): the Mac's settings button reads the first mode as the
    /// run's default.
    #[test]
    fn a_runs_modes_start_with_the_mode_claude_starts_in() {
        assert_eq!(
            menus(&[]).modes.first().map(|mode| mode.value.as_str()),
            recorded_start_answer()["current_permission_mode"].as_str()
        );
    }

    /// **The menu value a hosted run's model fact names** (`selected_model`), for each shape
    /// the fact takes, against claude's recorded start answer: an init's full id (and a receipt
    /// naming the bare id, sdk-session-0.3.322.jsonl:108), claude's receipt of an app's change
    /// (S7's), a menu value, a typed `/model`'s display name (transcript-local-commands-wire.json),
    /// and `claude-opus-5-5`, which `default` and `opus` both resolve to.
    #[test]
    fn the_menu_value_a_model_fact_names() {
        let answer = recorded_start_answer();
        let models = answer["models"].as_array().unwrap();
        for (fact, receipt, chosen) in [
            ("claude-sonnet-5-5", None, Some("sonnet")),
            ("claude-fable-5-1", None, Some("fable")),
            ("claude-haiku-5-5", None, Some("haiku")),
            ("sonnet (claude-sonnet-5-5)", None, Some("sonnet")),
            ("opus", None, Some("opus")),
            ("Sonnet 5.5", None, None),
            ("claude-opus-5-5", None, Some("default")),
            (
                "claude-opus-5-5",
                Some("opus (claude-opus-5-5)"),
                Some("opus"),
            ),
            ("claude-opus-5-5", Some("claude-opus-5-5"), Some("default")),
            (
                "claude-opus-5-5",
                Some("sonnet (claude-sonnet-5-5)"),
                Some("default"),
            ),
        ] {
            assert_eq!(
                selected_model(models, fact, receipt).as_deref(),
                chosen,
                "{fact} after the receipt {receipt:?}"
            );
        }
    }

    /// **The model id an entry runs**, against claude's recorded start answer: its
    /// `resolvedModel`; an entry claude gives none keeps its value (a third-party model's); no
    /// entry, none.
    #[test]
    fn the_model_id_an_entry_runs() {
        let answer = recorded_start_answer();
        let mut models = answer["models"].as_array().unwrap().clone();
        assert_eq!(
            entry_model_id(&models, "opus").as_deref(),
            Some("claude-opus-5-5")
        );
        assert_eq!(
            entry_model_id(&models, "default").as_deref(),
            Some("claude-opus-5-5")
        );
        assert_eq!(
            entry_model_id(&models, "sonnet").as_deref(),
            Some("claude-sonnet-5-5")
        );
        models.push(serde_json::json!({"value": "acme-coder-7b", "displayName": "Acme Coder 7B"}));
        assert_eq!(
            entry_model_id(&models, "acme-coder-7b").as_deref(),
            Some("acme-coder-7b")
        );
        assert_eq!(entry_model_id(&models, "not-listed"), None);
    }

    /// **A hosted run's summary names the menu value of its model fact**, its newest receipt
    /// read from the store: with claude's recorded start answer, an init's `claude-opus-5-5`
    /// reads `default`, claude's receipt of an app's `opus` reads `opus`, and the next init's
    /// `claude-opus-5-5` still reads `opus`. **And its model fact is the chosen entry's id** at
    /// every step, the receipt's included: `claude-opus-5-5`, never `opus (claude-opus-5-5)`.
    #[tokio::test]
    async fn a_hosted_runs_menus_name_its_model() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        rusqlite::Connection::open(rig.root.join("events.db"))
            .unwrap()
            .execute(
                "UPDATE run_hosts SET initialize = ?1 WHERE session_uid = ?2",
                (recorded_start_answer().to_string(), &uid),
            )
            .unwrap();
        let init = |uuid: &str| {
            serde_json::json!({"type": "system", "subtype": "init", "uuid": uuid,
                "session_id": "5f0c1e2a-0000-4000-8000-000000000001", "model": "claude-opus-5-5"})
        };
        let mut chosen = Vec::new();
        let mut facts = Vec::new();
        for (seq, line) in [
            (3, init("9d1f0000-0000-4000-8000-000000000071")),
            (
                4,
                serde_json::json!({"type": "user", "isReplay": true,
                    "uuid": "9d1f0000-0000-4000-8000-000000000072",
                    "session_id": "5f0c1e2a-0000-4000-8000-000000000001",
                    "message": {"role": "user",
                        "content": "<local-command-stdout>Set model to `opus (claude-opus-5-5)`</local-command-stdout>"}}),
            ),
            (5, init("9d1f0000-0000-4000-8000-000000000073")),
        ] {
            sdk(&mut played.write, seq, line).await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq }));
            let now = summary(&rig.daemon, &uid).await;
            facts.push(now.model.map(|fact| fact.value));
            chosen.push(now.menus.and_then(|menus| menus.selected_model));
        }
        assert_eq!(
            chosen,
            [Some("default"), Some("opus"), Some("opus")].map(|value| value.map(str::to_string))
        );
        assert_eq!(facts, vec![Some("claude-opus-5-5".to_string()); 3]);
        stop(&played.dir);
    }

    #[tokio::test]
    async fn the_minor_39_wire_fixture_is_what_this_build_emits() {
        const FIXTURE: &str = include_str!("../../../fixtures/claude/minor-39-wire.json");
        assert_eq!(
            serde_json::from_str::<serde_json::Value>(FIXTURE).unwrap(),
            derived_minor_39_wire().await,
            "the committed minor 39 wire fixture no longer matches what this build emits. \
             Regenerate it with cargo test -p ccd --bin ccd -- --ignored \
             regenerate_the_minor_39_wire_fixture, then copy it over any copy under ios/ \
             or the Kit"
        );
    }

    /// Rewrite `fixtures/claude/minor-39-wire.json` with what this build emits.
    #[tokio::test]
    #[ignore = "generator, not a gate"]
    async fn regenerate_the_minor_39_wire_fixture() {
        let wire = serde_json::to_string_pretty(&derived_minor_39_wire().await).unwrap();
        std::fs::write(
            concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../../fixtures/claude/minor-39-wire.json"
            ),
            wire + "\n",
        )
        .unwrap();
    }

    /// **The name the apps give a model**, against claude's recorded start answer: the entry
    /// whose value it is, else the entry, the default one aside, that runs it (`default` and
    /// `opus` both run `claude-opus-5-5`: "Opus"); no entry, none.
    #[test]
    fn the_name_the_apps_give_a_model() {
        let answer = recorded_start_answer();
        let models = answer["models"].as_array().unwrap();
        assert_eq!(
            entry_label(models, "claude-opus-5-5").as_deref(),
            Some("Opus 5.5")
        );
        assert_eq!(
            entry_label(models, "claude-sonnet-5-5").as_deref(),
            Some("Sonnet 5.5")
        );
        assert_eq!(entry_label(models, "opus").as_deref(), Some("Opus 5.5"));
        assert_eq!(entry_label(models, "default").as_deref(), Some("Default"));
        assert_eq!(entry_label(models, "claude-opus-6"), None);
    }

    /// **A model's name** (the same rule as the Kit's `RunSettings.modelName`): the part of its entry's description
    /// before the first " · ", when the description has one and that part begins with the entry's label; otherwise the
    /// entry's label.
    #[test]
    fn a_models_name_is_its_descriptions_first_part_when_it_begins_with_the_label() {
        for (label, description, name) in [
            (
                "Sonnet",
                Some("Sonnet 5.5 · Efficient for routine tasks"),
                "Sonnet 5.5",
            ),
            (
                "Opus",
                Some("Opus 5.5 · Best for everyday, complex tasks"),
                "Opus 5.5",
            ),
            ("Fable", Some("Fable 5.2 · Most capable"), "Fable 5.2"),
            (
                "Haiku",
                Some("Haiku 5.5 · Fastest for quick answers"),
                "Haiku 5.5",
            ),
            (
                "Default",
                Some("Opus 5.5 · Use the default model"),
                "Default",
            ),
            ("Qwen3.8-27B", Some("Local model on the box"), "Qwen3.8-27B"),
            (
                "GLM-5.3 · Command Code",
                Some("Command Code API, 1M context"),
                "GLM-5.3 · Command Code",
            ),
            ("Sonnet", Some("Sonnet 5.5"), "Sonnet"),
            (
                "Sonnet",
                Some("Sonnet is efficient for routine tasks"),
                "Sonnet",
            ),
            ("sonnet", Some("Sonnet 5.5 · Efficient"), "sonnet"),
            ("Sonnet", None, "Sonnet"),
            ("Sonnet", Some(""), "Sonnet"),
        ] {
            assert_eq!(
                model_name(label, description),
                name,
                "{label} / {description:?}"
            );
        }
    }

    /// **An ended run names its model as its menu did (minor 46).** While the run is live its
    /// summary carries `menus` and no `model_label`; once it has ended it carries no `menus`,
    /// and `model_label` names its model by the entry the apps named it by while it was live.
    #[tokio::test]
    async fn the_minor_46_wire_fixture_is_what_this_build_emits() {
        const FIXTURE: &str = include_str!("../../../fixtures/claude/minor-46-wire.json");
        let derived = derived_minor_46_wire().await;
        assert_eq!(derived["session_hosted_live"].get("model_label"), None);
        assert!(derived["session_hosted_live"].get("menus").is_some());
        assert_eq!(derived["session_hosted_ended"].get("menus"), None);
        assert_eq!(derived["session_hosted_ended"]["model_label"], "Opus 5.5");
        assert_eq!(
            derived["session_hosted_ended"]["model"]["value"],
            "claude-opus-5-5"
        );
        assert_eq!(
            serde_json::from_str::<serde_json::Value>(FIXTURE).unwrap(),
            derived,
            "the committed minor 46 wire fixture no longer matches what this build emits. \
             Regenerate it with cargo test -p ccd --bin ccd -- --ignored \
             regenerate_the_minor_46_wire_fixture, then copy it over the copy under ios/"
        );
    }

    /// Rewrite `fixtures/claude/minor-46-wire.json` with what this build emits.
    #[tokio::test]
    #[ignore = "generator, not a gate"]
    async fn regenerate_the_minor_46_wire_fixture() {
        let wire = serde_json::to_string_pretty(&derived_minor_46_wire().await).unwrap();
        std::fs::write(
            concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../../fixtures/claude/minor-46-wire.json"
            ),
            wire + "\n",
        )
        .unwrap();
    }

    /// A run on a stand-in host whose start answered claude's recorded list, on the default
    /// model (its init's `claude-opus-5-5`): its summary live, then once its host is gone and
    /// it has ended.
    async fn derived_minor_46_wire() -> serde_json::Value {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let fixed = "01K1B3XQ8ZC0DE5FGH7JKMNPQR";
        rusqlite::Connection::open(rig.root.join("events.db"))
            .unwrap()
            .execute(
                "UPDATE run_hosts SET initialize = ?1 WHERE session_uid = ?2",
                (recorded_start_answer().to_string(), &uid),
            )
            .unwrap();
        sdk(
            &mut played.write,
            3,
            serde_json::json!({"type": "system", "subtype": "init",
                "uuid": "9d1f0000-0000-4000-8000-000000000461",
                "session_id": "5f0c1e2a-0000-4000-8000-000000000001", "model": "claude-opus-5-5"}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        let live = pinned_summary(&summary(&rig.daemon, &uid).await, &uid, fixed, &rig.root);
        let dir = played.dir.clone();
        drop(played);
        until_detached(&rig.daemon, &uid).await;
        let host = pid_in(&dir, "stub.pid");
        stop(&dir);
        for _ in 0..100 {
            // SAFETY: kill(2) with signal 0 only asks whether the pid is in use.
            if unsafe { libc::kill(host, 0) } != 0 {
                break;
            }
            tokio::time::sleep(POLL).await;
        }
        rig.daemon.watch_hosted_runs().await;
        until_ended(&rig, &uid, "exited", None).await;
        let ended = pinned_summary(&summary(&rig.daemon, &uid).await, &uid, fixed, &rig.root);
        serde_json::json!({
            "session_hosted_live": live,
            "session_hosted_ended": ended,
        })
    }

    /// **Decisions 215 and 214: the mode that asks nothing, as the apps are sent it (minor
    /// 40).** `fixtures/claude/minor-40-wire.json` is the apps' pin: the run's menu modes with
    /// `bypassPermissions` alone marked `confirm`, its `set_mode` sent bare (no `confirmed` on
    /// the wire) and refused, and sent `confirmed` and applied; and a run that starts in the
    /// person's own Full Access, its mode fact saying so from its first turn, so the
    /// apps explain it. Gate one reads the committed file; gate two re-derives it and requires
    /// the same JSON.
    #[tokio::test]
    async fn the_minor_40_wire_fixture_is_what_this_build_emits() {
        const FIXTURE: &str = include_str!("../../../fixtures/claude/minor-40-wire.json");
        let committed: serde_json::Value =
            serde_json::from_str(FIXTURE).expect("the fixture must be JSON");
        let modes: Vec<MenuMode> = serde_json::from_value(committed["menus_modes"].clone())
            .expect("menu modes the apps decode");
        assert_eq!(
            modes
                .iter()
                .filter(|mode| mode.confirm)
                .map(|mode| mode.value.as_str())
                .collect::<Vec<_>>(),
            ["bypassPermissions"],
            "only the mode that asks nothing needs the confirmation"
        );
        assert_eq!(
            committed["set_mode_bare_request"].get("confirmed"),
            None,
            "left out when false"
        );
        assert_eq!(committed["set_mode_confirmed_request"]["confirmed"], true);
        assert_eq!(
            committed["session_hosted_started_in_bypass"]["permission_mode"]["value"],
            "bypassPermissions",
            "a run that starts in the person's own Full Access says so from its first turn"
        );
        assert_eq!(
            derived_minor_40_wire().await,
            committed,
            "the committed minor 40 wire fixture no longer matches what this build emits. \
             Regenerate it with cargo test -p ccd --bin ccd -- --ignored \
             regenerate_the_minor_40_wire_fixture, then copy it over any copy under ios/ \
             or the Kit"
        );
    }

    /// Rewrite `fixtures/claude/minor-40-wire.json` with what this build emits.
    #[tokio::test]
    #[ignore = "generator, not a gate"]
    async fn regenerate_the_minor_40_wire_fixture() {
        let wire = serde_json::to_string_pretty(&derived_minor_40_wire().await).unwrap();
        std::fs::write(
            concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../../fixtures/claude/minor-40-wire.json"
            ),
            wire + "\n",
        )
        .unwrap();
    }

    /// The frames of the mode that asks nothing, from a run on a stand-in host: the run's menu
    /// modes; `set_mode bypassPermissions` sent bare and its refusal, with nothing reaching the
    /// host; then sent `confirmed`, the host's `set_mode`, and the answer.
    async fn derived_minor_40_wire() -> serde_json::Value {
        let rig = rig();
        let fixed = "01K1B3XQ8ZC0DE5FGH7JKMNPQR";
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let modes = summary(&rig.daemon, &uid)
            .await
            .menus
            .expect("the run's menus")
            .modes;
        let bypass = |confirmed| Setting::Mode {
            mode: "bypassPermissions".into(),
            confirmed,
        };
        let bare = rig.daemon.set_setting(&uid, bypass(false)).await;
        let (confirmed, line) = tokio::join!(
            rig.daemon.set_setting(&uid, bypass(true)),
            host_answers_setting(&mut played, 3, "done", None)
        );
        assert_eq!(
            line,
            ToHost::SetMode {
                uuid: String::new(),
                mode: "bypassPermissions".into()
            },
            "the bare one sent nothing, so the host's first line is the confirmed one"
        );
        stop(&played.dir);
        let answer = |request_id: &str, result: SettingResult| {
            serde_json::to_value(protocol::ws::ServerMessage::SettingResult {
                session_id: fixed.into(),
                request_id: request_id.into(),
                result,
            })
            .unwrap()
        };
        let request = |request_id: &str, confirmed: bool| {
            serde_json::to_value(protocol::ws::ClientMessage::SetMode {
                session_id: fixed.into(),
                request_id: request_id.into(),
                mode: "bypassPermissions".into(),
                confirmed,
            })
            .unwrap()
        };
        // A start whose claude reports Full Access at its first init, as claude does
        // for a person whose own settings default to it: the run's mode says so from then on.
        let in_bypass = self::rig();
        let mut begun = live_run(&in_bypass).await;
        sdk(
            &mut begun.write,
            3,
            serde_json::json!({"type": "system", "subtype": "init",
                "uuid": "9d1f0000-0000-4000-8000-000000000081",
                "session_id": "5f0c1e2a-0000-4000-8000-000000000001",
                "model": "claude-sonnet-5-5", "permissionMode": "bypassPermissions"}),
        )
        .await;
        assert_eq!(next(&mut begun.lines).await, Some(ToHost::Ack { seq: 3 }));
        let started_in_bypass = pinned_summary(
            &summary(&in_bypass.daemon, &begun.uid).await,
            &begun.uid,
            fixed,
            &in_bypass.root,
        );
        stop(&begun.dir);
        serde_json::json!({
            "menus_modes": modes,
            "set_mode_bare_request": request("mode-1", false),
            "refused_unconfirmed": answer("mode-1", bare),
            "set_mode_confirmed_request": request("mode-2", true),
            "applied_confirmed": answer("mode-2", confirmed),
            "session_hosted_started_in_bypass": started_in_bypass,
        })
    }

    /// The frames of a hosted run's settings and each answer ccd gives, from a run on a
    /// stand-in host: a model applied while idle, a mode while a turn runs, an effort, a mode
    /// refused (`bypassPermissions` without the person's confirmation), a model taken with its
    /// effort refused, and a change
    /// whose link ended before its answer; the effort's `model_set` notice; the capabilities
    /// a paired phone is offered; and the fleet's summaries an app decides from, pinned as
    /// minor 37's are: the run still starting (no menus yet), the run with its menus, the
    /// effort set and claude's echoes of the model and the mode filed, then after claude's
    /// next init (the model by its full id, the menu's choice found by its `resolvedModel`),
    /// and that run as an older daemon sends it (minor 38's summary has neither `effort` nor
    /// `menus`).
    async fn derived_minor_39_wire() -> serde_json::Value {
        let rig = rig();
        let fixed = "01K1B3XQ8ZC0DE5FGH7JKMNPQR";
        let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
        let cwd = rig.root.to_str().unwrap().to_string();
        let daemon = Arc::clone(&rig.daemon);
        let (started, (mut played, starting)) =
            tokio::join!(start(&daemon, run(&rig, "req-live", &cwd, &host)), async {
                let mut played = play_to_start(&rig).await;
                let starting = summary(&rig.daemon, &played.uid).await;
                let uuid = played.start_uuid();
                say(
                    &mut played.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                                       "status": "done", "initialize": initialize_answer()}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
                (played, starting)
            });
        let uid = played.uid.clone();
        assert_eq!(started_uid(&started), uid);
        let starting = pinned_summary(&starting, &uid, fixed, &rig.root);
        let (now, _) = tokio::join!(
            rig.daemon
                .set_setting(&uid, set_model(Some("sonnet"), None)),
            host_answers_setting(&mut played, 3, "done", None)
        );
        // claude's own echoes of a change: its receipt of the app's `sonnet`, as claude's
        // transcript of a real run kept it (B8 part 2's S7, claude 2.1.322), replayed as the
        // recorded session's line 108 replays a receipt; and its status of a mode (line 29).
        sdk(
            &mut played.write,
            4,
            serde_json::json!({"type": "user", "isReplay": true, "uuid": "9d1f0000-0000-4000-8000-000000000061",
                "session_id": "5f0c1e2a-0000-4000-8000-000000000001",
                "message": {"role": "user", "content": "<local-command-stdout>Set model to `sonnet (claude-sonnet-5-5)`</local-command-stdout>"}}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 4 }));
        turn_begins(&mut played, 5, "9d1f0000-0000-4000-8000-000000000051").await;
        let (during_a_turn, _) = tokio::join!(
            rig.daemon.set_setting(
                &uid,
                Setting::Mode {
                    mode: "plan".into(),
                    confirmed: false
                }
            ),
            host_answers_setting(&mut played, 6, "done", None)
        );
        sdk(
            &mut played.write,
            7,
            serde_json::json!({"type": "system", "subtype": "status", "permissionMode": "plan",
                "uuid": "9d1f0000-0000-4000-8000-000000000062",
                "session_id": "5f0c1e2a-0000-4000-8000-000000000001"}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 7 }));
        let (effort, _) = tokio::join!(
            rig.daemon.set_setting(&uid, set_model(None, Some("high"))),
            host_answers_setting(&mut played, 8, "done", None)
        );
        let bypass = rig
            .daemon
            .set_setting(
                &uid,
                Setting::Mode {
                    mode: "bypassPermissions".into(),
                    confirmed: false,
                },
            )
            .await;
        let (partial, _) = tokio::join!(
            rig.daemon
                .set_setting(&uid, set_model(Some("default"), Some("low"))),
            async {
                host_answers_setting(&mut played, 9, "done", None).await;
                host_answers_setting(&mut played, 10, "refused", Some("Invalid effort level"))
                    .await;
            }
        );
        let hosted = pinned_summary(&summary(&rig.daemon, &uid).await, &uid, fixed, &rig.root);
        // claude's next init names the model by its full id, as each init does (the recorded
        // session's line 109, after line 108's change to sonnet).
        sdk(
            &mut played.write,
            11,
            serde_json::json!({"type": "system", "subtype": "init", "uuid": "9d1f0000-0000-4000-8000-000000000052",
                "session_id": "5f0c1e2a-0000-4000-8000-000000000001",
                "model": "claude-sonnet-5-5", "permissionMode": "plan"}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 11 }));
        let hosted_init = pinned_summary(&summary(&rig.daemon, &uid).await, &uid, fixed, &rig.root);
        let mut older = hosted.clone();
        for field in ["effort", "menus"] {
            assert!(
                older.as_object_mut().unwrap().remove(field).is_some(),
                "{field}"
            );
        }
        let notice = stored(&rig, &uid)
            .into_iter()
            .find(|event| event["payload"]["notification_type"] == "model_set")
            .map(|event| event["payload"].clone())
            .expect("the effort's notice");
        let dir = played.dir.clone();
        let (lost, _) = tokio::join!(
            rig.daemon.set_setting(
                &uid,
                Setting::Mode {
                    mode: "acceptEdits".into(),
                    confirmed: false
                }
            ),
            async move {
                let mut played = played;
                assert!(matches!(
                    next(&mut played.lines).await,
                    Some(ToHost::SetMode { .. })
                ));
                drop(played);
            }
        );
        stop(&dir);
        let answer = |request_id: &str, result: SettingResult| {
            serde_json::to_value(protocol::ws::ServerMessage::SettingResult {
                session_id: fixed.into(),
                request_id: request_id.into(),
                result,
            })
            .unwrap()
        };
        let request = |message: protocol::ws::ClientMessage| serde_json::to_value(message).unwrap();
        serde_json::json!({
            "hello_ack_capabilities": crate::ws_server::capabilities(&rig.daemon, false, false, true),
            "set_model_request": request(protocol::ws::ClientMessage::SetModel {
                session_id: fixed.into(),
                request_id: "model-1".into(),
                model: Some("sonnet".into()),
                effort: None,
            }),
            "set_effort_request": request(protocol::ws::ClientMessage::SetModel {
                session_id: fixed.into(),
                request_id: "effort-1".into(),
                model: None,
                effort: Some("high".into()),
            }),
            "set_mode_request": request(protocol::ws::ClientMessage::SetMode {
                session_id: fixed.into(),
                request_id: "mode-1".into(),
                mode: "plan".into(),
                confirmed: false,
            }),
            "applied_now": answer("model-1", now),
            "applied_mode_during_a_turn": answer("mode-1", during_a_turn),
            "applied_effort": answer("effort-1", effort),
            "refused_bypass": answer("mode-2", bypass),
            "refused_partial": answer("model-2", partial),
            "indeterminate": answer("mode-3", lost),
            "effort_notice": notice,
            "session_hosted_starting": starting,
            "session_hosted_live": hosted,
            "session_hosted_live_init": hosted_init,
            "session_hosted_live_minor_38": older,
        })
    }

    /// The menus of an OpenCode run, as its host's start answer lists them: the agent's own two modes.
    fn opencode_menus() -> serde_json::Value {
        let mut menus = agy_menus();
        menus["modes"] = serde_json::json!([
            {"value": "build", "label": "build"}, {"value": "plan", "label": "plan"}]);
        menus
    }

    /// **What an app reads when an ACP run, mid-turn, is put in Full Access and taken out of it again, as the daemon emits it**:
    /// an OpenCode run on a stand-in host; the app's `set_mode` and the daemon's `setting_result` for each switch, the
    /// `acp_settings` event the daemon files when the host reports the mode (the frame a subscribed app is sent), and the
    /// run's summary before and after each switch, whose `permission_mode` fact is what the apps draw their mode chip from.
    async fn derived_acp_mode_switch_wire() -> serde_json::Value {
        let rig = rig();
        let fixed = "01K1B3XQ8ZC0DE5FGH7JKMNPQR";
        let (uid, mut played) = acp_run_with_menus(
            &rig,
            AgentKind::Acp(protocol::acp::AcpProvider::OpenCode),
            opencode_menus(),
        )
        .await;
        say(
            &mut played.write,
            agy_settings(3, "gemini-4-neon", "high", "build"),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        let before = pinned_summary(&summary(&rig.daemon, &uid).await, &uid, fixed, &rig.root);
        let mut shown = Vec::new();
        let mut answers = Vec::new();
        for (seq, to, confirmed) in [(4, "full-access", true), (6, "build", false)] {
            let (result, _) = tokio::join!(
                rig.daemon.set_setting(
                    &uid,
                    Setting::Mode {
                        mode: to.into(),
                        confirmed
                    }
                ),
                host_answers_setting(&mut played, seq, "done", None)
            );
            // The host reports the mode the session is in, as it does after each switch.
            say(
                &mut played.write,
                serde_json::json!({"type": "acp", "seq": seq + 1, "message": {"jsonrpc": "2.0",
                    "method": "session/update", "params": {"sessionId": "sess-7",
                    "update": {"sessionUpdate": "current_mode_update", "currentModeId": to}}}}),
            )
            .await;
            assert_eq!(
                next(&mut played.lines).await,
                Some(ToHost::Ack { seq: seq + 1 })
            );
            let after = pinned_summary(&summary(&rig.daemon, &uid).await, &uid, fixed, &rig.root);
            let row = stored(&rig, &uid)
                .into_iter()
                .rev()
                .find(|row| row["kind"] == "acp_settings")
                .expect("the host's report is filed");
            // The id starts with a random word naming the host's session; the event is the report's own `<session>/settings/<line>`.
            let source_event_id = row["source_event_id"]
                .as_str()
                .and_then(|id| id.split_once('/'))
                .map(|(_, rest)| format!("host/{rest}"));
            let mut event = serde_json::json!({
                "seq": after["permission_mode"]["seq"], "session_uid": fixed, "session_id": fixed,
                "ts": "2026-11-15T09:00:00.000Z", "kind": row["kind"], "payload": row["payload"],
                "source": row["source"], "source_event_id": source_event_id});
            for key in ["turn_id", "item_id"] {
                if !row[key].is_null() {
                    event[key] = row[key].clone();
                }
            }
            shown.push((serde_json::json!({"type": "event", "event": event}), after));
            answers.push(result);
        }
        stop(&played.dir);
        let [(event_in, in_full_access), (event_back, back)] = <[_; 2]>::try_from(shown).unwrap();
        let [into, out] = <[_; 2]>::try_from(answers).unwrap();
        let answer = |request_id: &str, result: SettingResult| {
            serde_json::to_value(protocol::ws::ServerMessage::SettingResult {
                session_id: fixed.into(),
                request_id: request_id.into(),
                result,
            })
            .unwrap()
        };
        let request = |message: protocol::ws::ClientMessage| serde_json::to_value(message).unwrap();
        serde_json::json!({
            "set_mode_into_full_access_request": request(protocol::ws::ClientMessage::SetMode {
                session_id: fixed.into(), request_id: "mode-1".into(), mode: "full-access".into(), confirmed: true}),
            "set_mode_back_request": request(protocol::ws::ClientMessage::SetMode {
                session_id: fixed.into(), request_id: "mode-2".into(), mode: "build".into(), confirmed: false}),
            "applied_into_full_access": answer("mode-1", into),
            "applied_back": answer("mode-2", out),
            "session_asking": before,
            "event_full_access": event_in,
            "session_full_access": in_full_access,
            "event_asking_again": event_back,
            "session_asking_again": back,
        })
    }

    #[tokio::test]
    async fn the_acp_mode_switch_wire_fixture_is_what_this_build_emits() {
        const FIXTURE: &str = include_str!("../../../fixtures/wire/acp-mode-switch-wire.json");
        assert_eq!(
            serde_json::from_str::<serde_json::Value>(FIXTURE).unwrap(),
            derived_acp_mode_switch_wire().await,
            "the committed ACP mode switch wire fixture no longer matches what this build emits. \
             Regenerate it with cargo test -p ccd --bin ccd -- --ignored \
             regenerate_the_acp_mode_switch_wire_fixture, then copy it over any copy under ios/"
        );
    }

    /// Rewrite `fixtures/wire/acp-mode-switch-wire.json` with what this build emits.
    #[tokio::test]
    #[ignore = "generator, not a gate"]
    async fn regenerate_the_acp_mode_switch_wire_fixture() {
        let wire = serde_json::to_string_pretty(&derived_acp_mode_switch_wire().await).unwrap();
        std::fs::write(
            concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../../fixtures/wire/acp-mode-switch-wire.json"
            ),
            wire + "\n",
        )
        .unwrap();
    }

    /// **B6 G11: a request too large to show** is refused at once: the host is answered
    /// deny with the reason claude reads, no card is raised, and the run goes on.
    #[tokio::test]
    async fn a_request_too_large_to_show_is_refused_and_raises_no_card() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let huge = "x".repeat(600_000);
        say(
            &mut played.write,
            serde_json::json!({"type": "permission", "seq": 3, "request": {
                "tool_use_id": "toolu_big", "tool_name": "Write",
                "input": {"file_path": "/tmp/big", "content": huge}, "options": {}}}),
        )
        .await;
        let mut acked = false;
        let mut refusal = None;
        for _ in 0..2 {
            match next(&mut played.lines).await {
                Some(ToHost::Ack { seq: 3 }) => acked = true,
                Some(ToHost::Answer {
                    tool_use_id,
                    decision,
                    ..
                }) if tool_use_id == "toolu_big" => refusal = Some(decision),
                other => panic!("{other:?}"),
            }
        }
        assert!(acked);
        assert_eq!(
            refusal,
            Some(protocol::host::Decision::Deny {
                message: "This request is too large to show in the app, so it was refused.".into(),
                interrupt: false,
            })
        );
        assert_eq!(cards(&rig.daemon, &uid).await, (vec![], vec![]));
        assert!(!stored(&rig, &uid)
            .iter()
            .any(|event| event["kind"] == "approval_request"));
        host_asks(&mut played, 4, "toolu_next", serde_json::json!({})).await;
        stop(&played.dir);
    }

    /// **B6 G5: cards across a restart.** A card open when ccd stopped is still held for
    /// the apps, and answerable again once its host re-attaches; its "Allow for this
    /// session" sends the rules its own request suggested, read from the stored card, not
    /// from the host's `state`. One whose request came from a subagent still does not end
    /// the main turn when denied. An answer claimed and never sent is released by the
    /// host's `state`, which still holds its request, so the card is answerable.
    #[tokio::test]
    async fn a_card_open_across_a_restart_is_answered_once_after_it() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let dir = played.dir.clone();
        host_asks(
            &mut played,
            3,
            "toolu_open",
            serde_json::json!({"suggestions": [allow_rule()]}),
        )
        .await;
        host_asks(
            &mut played,
            4,
            "toolu_sub",
            serde_json::json!({"agentID": "agent-1"}),
        )
        .await;
        // An answer claimed whose `answer` never reached the host.
        rig.daemon
            .db
            .claim_answer(crate::store::AnswerClaim {
                session_uid: uid.clone(),
                session_id: uid.clone(),
                request_id: "toolu_open".into(),
                payload_hash: bash_hash(),
                decision: serde_json::to_string(&AnswerDecision::Allow).unwrap(),
                started_at: protocol::time::now_rfc3339(),
            })
            .await
            .unwrap();
        drop(played);
        let (restarted, mut lines, mut write) = restarted(&rig, &dir).await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 4 }));
        say(
            &mut write,
            serde_json::json!({"type": "state", "seq": 5, "pending": [
                bash_request("toolu_open", serde_json::json!({})),
                bash_request("toolu_sub", serde_json::json!({"agentID": "agent-1"}))]}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 5 }));
        // Still held for the apps, which offer an answer only on a held card
        // (DecisionCard.swift): no hold was ended across the restart.
        let mut holds: Vec<_> = summary(&restarted, &uid)
            .await
            .pending
            .into_iter()
            .map(|card| (card.request_id, card.hold))
            .collect();
        holds.sort_by(|a, b| a.0.cmp(&b.0));
        let held = Some(protocol::ws::QuestionHold::Held);
        assert_eq!(
            holds,
            [
                ("toolu_open".to_string(), held),
                ("toolu_sub".to_string(), held)
            ]
        );
        assert!(!stored(&rig, &uid)
            .iter()
            .any(|event| event["kind"] == "question_hold"));
        let (result, (_, decision)) = tokio::join!(
            app_answers(&restarted, &uid, "toolu_open", allow_for_this_session()),
            host_settles(&mut lines, &mut write, 6, "done")
        );
        assert!(matches!(result, AnswerResult::Applied { .. }), "{result:?}");
        assert_eq!(
            decision,
            protocol::host::Decision::Allow {
                updated_input: None,
                updated_permissions: Some(serde_json::json!([for_the_session_only(allow_rule())])),
                structured_answers: None,
            }
        );
        let (result, (_, decision)) = tokio::join!(
            app_answers(&restarted, &uid, "toolu_sub", AnswerDecision::Deny),
            host_settles(&mut lines, &mut write, 7, "done")
        );
        assert!(matches!(result, AnswerResult::Applied { .. }), "{result:?}");
        assert!(matches!(
            decision,
            protocol::host::Decision::Deny {
                interrupt: false,
                ..
            }
        ));
        stop(&dir);
    }

    /// **An Antigravity card open across a restart is answered after it**, as a Claude card is: an Antigravity run
    /// is hosted the same way, so once its host is back its card is held for the apps, an answer claimed and never
    /// sent is released by the host's `state`, and the app's answer reaches the host.
    #[tokio::test]
    async fn an_antigravity_card_open_across_a_restart_is_answered_after_it() {
        let rig = rig();
        let (uid, mut played) = antigravity_run(&rig).await;
        let dir = played.dir.clone();
        host_asks(&mut played, 3, "toolu_open", serde_json::json!({})).await;
        // An answer claimed whose `answer` never reached the host.
        rig.daemon
            .db
            .claim_answer(crate::store::AnswerClaim {
                session_uid: uid.clone(),
                session_id: uid.clone(),
                request_id: "toolu_open".into(),
                payload_hash: bash_hash(),
                decision: serde_json::to_string(&AnswerDecision::Allow).unwrap(),
                started_at: protocol::time::now_rfc3339(),
            })
            .await
            .unwrap();
        drop(played);
        let (restarted, mut lines, mut write) = restarted(&rig, &dir).await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 3 }));
        say(
            &mut write,
            serde_json::json!({"type": "state", "seq": 4, "pending": [
                bash_request("toolu_open", serde_json::json!({}))]}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 4 }));
        let held: Vec<_> = summary(&restarted, &uid)
            .await
            .pending
            .into_iter()
            .map(|card| (card.request_id, card.hold))
            .collect();
        assert_eq!(
            held,
            [(
                "toolu_open".to_string(),
                Some(protocol::ws::QuestionHold::Held)
            )]
        );
        let (result, (_, decision)) = tokio::join!(
            app_answers(&restarted, &uid, "toolu_open", AnswerDecision::Deny),
            host_settles(&mut lines, &mut write, 5, "done")
        );
        assert!(matches!(result, AnswerResult::Applied { .. }), "{result:?}");
        assert!(matches!(decision, protocol::host::Decision::Deny { .. }));
        stop(&dir);
    }

    /// **An Antigravity card of a run that ended while ccd was down closes as its host's**: recovery finds nobody left
    /// to answer it and closes it as a Claude card closes, with the run's end, and it no longer waits.
    #[tokio::test]
    async fn an_antigravity_card_of_a_run_ended_across_a_restart_closes_as_its_hosts() {
        let rig = rig();
        let (uid, mut played) = antigravity_run(&rig).await;
        let dir = played.dir.clone();
        host_asks(&mut played, 3, "toolu_open", serde_json::json!({})).await;
        drop(played);
        rig.daemon
            .store
            .set_lifecycle(&uid, protocol::event::Lifecycle::Exited)
            .unwrap();
        let restarted = daemon_on(&rig.root);
        restarted.recover().await;
        let mut closed = None;
        for _ in 0..200 {
            closed = stored(&rig, &uid).into_iter().find(|event| {
                event["kind"] == "approval_resolved"
                    && event["payload"]["request_id"] == "toolu_open"
            });
            if closed.is_some() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        let closed = closed.expect("the card closed");
        assert_eq!(
            closed["payload"]["detail"], "the session ended before anyone answered",
            "{closed}"
        );
        assert!(summary(&restarted, &uid).await.blocked_on.is_empty());
        stop(&dir);
    }

    /// **B6 G5: an answer the host took before a restart.** ccd died after sending it and
    /// before the host's outcome came: the app was told it is not confirmed, and the
    /// restarted ccd, holding nothing of it in memory, records it from the host's replayed
    /// outcome and the answer's claim, closes the card, and answers a retry as a duplicate.
    /// The answer is "Allow for this session", and it is recorded as that choice.
    #[tokio::test]
    async fn an_answer_taken_before_a_restart_is_recorded_from_the_replay() {
        let rig = rig();
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let dir = played.dir.clone();
        host_asks(
            &mut played,
            3,
            "toolu_1",
            serde_json::json!({"suggestions": [allow_rule()]}),
        )
        .await;
        let (lost, uuid) = tokio::join!(
            app_answers(&rig.daemon, &uid, "toolu_1", allow_for_this_session()),
            async {
                let Some(ToHost::Answer { uuid, .. }) = next(&mut played.lines).await else {
                    panic!("no answer");
                };
                drop(played);
                uuid
            }
        );
        assert!(matches!(lost, AnswerResult::Rejected { .. }), "{lost:?}");
        let (restarted, mut lines, mut write) = restarted(&rig, &dir).await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 3 }));
        say(
            &mut write,
            serde_json::json!({"type": "outcome", "seq": 4, "uuid": uuid, "status": "done"}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 4 }));
        say(
            &mut write,
            serde_json::json!({"type": "state", "seq": 5, "pending": []}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 5 }));
        assert_eq!(cards(&restarted, &uid).await, (vec![], vec![]));
        let Some((_, recorded)) = restarted
            .db
            .get_answer(uid.clone(), "toolu_1".into())
            .await
            .unwrap()
        else {
            panic!("no answer recorded");
        };
        assert_eq!(recorded.decision, allow_for_this_session());
        assert!(!recorded.indeterminate);
        assert!(matches!(
            app_answers(&restarted, &uid, "toolu_1", allow_for_this_session()).await,
            AnswerResult::Duplicate { .. }
        ));
        stop(&dir);
    }

    /// **G4, the warrant.** A host gone is signalled only under the warrant, and its run
    /// ends either way:
    /// - a pid reused: the recorded host's pid is now a live process of another birth,
    ///   leading a group of its own, so nothing is signalled and it and its child live;
    /// - another boot: the recorded group still has a member, its leader gone, but the
    ///   host was recorded in a boot that is not this one, so the member lives.
    #[tokio::test]
    async fn a_dead_hosts_group_is_signalled_only_under_the_warrant() {
        let rig = rig();
        let (dir, uid) = detached_run(&rig, &stub_host(&rig, HOST_PROTOCOL_VERSION, None)).await;
        let boot = protocol::proc_identity::boot_identity().unwrap();
        let (mut reused, reused_child) = leader(&rig.root.join("reused.child"));
        let pid = reused.id() as i32;
        let mut birth = read_birth_identity(pid).unwrap();
        birth.start_usec += 1;
        record_as_host(&rig, &uid, ProcessIdentity { pid, birth }, boot);
        rig.daemon.watch_hosted_runs().await;
        until_ended(&rig, &uid, "exited", None).await;
        let (leader_ran, child_ran) = (running(pid), running(reused_child));
        let _ = reused.kill();
        let _ = reused.wait();
        // SAFETY: kill(2) of the child this test's leader started, by its pid.
        unsafe { libc::kill(reused_child, libc::SIGKILL) };
        assert!(
            leader_ran && child_ran,
            "a group the warrant refused was signalled"
        );
        assert_eq!(kept(&rig, &uid).0, "exited");
        stop(&dir);

        let rig = self::rig();
        let (dir, uid) = detached_run(&rig, &stub_host(&rig, HOST_PROTOCOL_VERSION, None)).await;
        let (mut gone, member) = leader(&rig.root.join("gone.child"));
        let host = ProcessIdentity {
            pid: gone.id() as i32,
            birth: read_birth_identity(gone.id() as i32).unwrap(),
        };
        let _ = gone.kill();
        let _ = gone.wait();
        let elsewhere = BootIdentity {
            boot_sec: boot.boot_sec + 1,
            boot_usec: boot.boot_usec,
        };
        record_as_host(&rig, &uid, host, elsewhere);
        rig.daemon.watch_hosted_runs().await;
        until_ended(&rig, &uid, "exited", None).await;
        let member_ran = running(member);
        // SAFETY: kill(2) of the child this test's leader started, by its pid.
        unsafe { libc::kill(member, libc::SIGKILL) };
        assert!(member_ran, "a group from another boot was signalled");
        assert_eq!(kept(&rig, &uid).0, "exited");
        stop(&dir);
    }

    /// **G4, a dead host not yet reaped.** The recorded host dies while its parent holds
    /// off reaping it: a zombie, whose birth cannot be read, so the warrant refuses it.
    /// The ladder waits; once the host is reaped and its pid free, its group gets SIGTERM
    /// and the member it held is gone, and only then does the run end. macOS only: Linux
    /// reads a zombie's birth, so its warrant passes at once and there is nothing to wait out.
    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn a_dead_host_is_waited_out_until_it_is_reaped() {
        let rig = rig();
        let (dir, uid) = detached_run(&rig, &stub_host(&rig, HOST_PROTOCOL_VERSION, None)).await;
        let (mut zombie, member) = leader(&rig.root.join("zombie.child"));
        let host = ProcessIdentity {
            pid: zombie.id() as i32,
            birth: read_birth_identity(zombie.id() as i32).unwrap(),
        };
        record_as_host(
            &rig,
            &uid,
            host,
            protocol::proc_identity::boot_identity().unwrap(),
        );
        let _ = zombie.kill();
        for _ in 0..100 {
            if is_zombie(host.pid) == Some(true) {
                break;
            }
            std::thread::sleep(POLL);
        }
        assert_eq!(is_zombie(host.pid), Some(true), "the host is not a zombie");
        rig.daemon.watch_hosted_runs().await;
        tokio::time::sleep(Duration::from_millis(500)).await;
        let waited = kept(&rig, &uid).0 == "live" && running(member);
        let _ = zombie.wait();
        until_ended(&rig, &uid, "exited", Some(member)).await;
        let member_ran = running(member);
        if member_ran {
            // SAFETY: kill(2) of the child this test's leader started, by its pid.
            unsafe { libc::kill(member, libc::SIGKILL) };
        }
        assert!(
            waited,
            "the run ended, or its group was signalled, before the host was reaped"
        );
        assert!(!member_ran, "the group outlived its reaped host");
        assert_eq!(kept(&rig, &uid).0, "exited");
        stop(&dir);
    }

    const SESSION_EVENTS: &str = include_str!("../../../fixtures/claude/sdk-session-events.json");

    /// The recorded session through a live run's link, as the wire delivers its events:
    /// the store's own `Event`s, serialized. Only what differs between runs is pinned,
    /// each checked first: the run's uid, which is also its name, each event's clock read
    /// (`ts`), and the start's uuid, which names the person's first words. The link's
    /// `link_state` fact, the daemon's too, carries no id and is kept as filed.
    async fn the_capture_as_the_wire_delivers_it() -> serde_json::Value {
        let rig = rig();
        let mut played = live_run(&rig).await;
        for (index, message) in capture().into_iter().enumerate() {
            let seq = index as u64 + 3;
            sdk(&mut played.write, seq, message).await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq }));
        }
        let events = rig
            .daemon
            .db
            .events_after(played.uid.clone(), 0, 1000)
            .await
            .unwrap();
        stop(&played.dir);
        pinned_events(
            &events,
            &played.uid,
            "01K1B3XQ8ZC0DE5FGH7JKMNPQR",
            "2026-11-13T12:00:00.000Z",
            &played.start_uuid(),
        )
    }

    /// **G6: the events of the recorded session as this build files and sends them**,
    /// the fixture the apps' readers of a host run's events test against.
    #[tokio::test]
    async fn the_sdk_session_events_fixture_is_what_this_build_emits() {
        let committed: serde_json::Value = serde_json::from_str(SESSION_EVENTS).unwrap();
        assert_eq!(
            the_capture_as_the_wire_delivers_it().await,
            committed,
            "the committed sdk session events no longer match what this build files. \
             Regenerate them with cargo test -p ccd -- --ignored \
             regenerate_the_sdk_session_events_fixture"
        );
    }

    /// Rewrite `fixtures/claude/sdk-session-events.json` with what this build files.
    #[tokio::test]
    #[ignore = "generator, not a gate"]
    async fn regenerate_the_sdk_session_events_fixture() {
        let text =
            serde_json::to_string_pretty(&the_capture_as_the_wire_delivers_it().await).unwrap();
        std::fs::write(
            concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../../fixtures/claude/sdk-session-events.json"
            ),
            text + "\n",
        )
        .unwrap();
    }

    /// The agent host's one stand-in claude (mac/agent-host/test/stub-claude.ts), as its
    /// own tests write it (rig.ts `writeStub`): a sh wrapper running it on the built
    /// host as Bun. It answers initialize with a recorded claude's answer and, after the
    /// first message, writes the recorded session's `system/init`; `also` adds the
    /// stand-in's other options (`die_on_init`, ...). `name` keeps each one's files apart.
    fn stand_in_claude(
        rig: &Rig,
        host: &Path,
        name: &str,
        also: serde_json::Value,
    ) -> (PathBuf, serde_json::Value) {
        let repo = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
        let init =
            std::fs::read_to_string(repo.join("fixtures/claude/initialize-api-key-2.1.319.jsonl"))
                .unwrap();
        let init = init.lines().next().unwrap().to_string();
        let session =
            std::fs::read_to_string(repo.join("fixtures/claude/sdk-session-0.3.322.jsonl"))
                .unwrap();
        let session_init = session
            .lines()
            .find(|line| {
                line.contains(r#""type":"system""#) && line.contains(r#""subtype":"init""#)
            })
            .unwrap();
        let mut options = serde_json::json!({"init": init, "after_user": [session_init],
                                             "log": rig.root.join(format!("stub-{name}.log"))});
        options
            .as_object_mut()
            .unwrap()
            .extend(also.as_object().unwrap().clone());
        let script = rig.root.join(format!("stub-{name}.json"));
        std::fs::write(&script, options.to_string()).unwrap();
        let claude = rig.root.join(format!("claude-{name}"));
        std::fs::write(
            &claude,
            format!(
                "#!/bin/sh\nBUN_BE_BUN=1 exec '{}' '{}' '{}' \"$@\"\n",
                host.display(),
                repo.join("mac/agent-host/test/stub-claude.ts").display(),
                script.display()
            ),
        )
        .unwrap();
        std::fs::set_permissions(&claude, std::fs::Permissions::from_mode(0o755)).unwrap();
        let answer: serde_json::Value = serde_json::from_str(&init).unwrap();
        (claude, answer["response"]["response"]["models"].clone())
    }

    /// The built agent host `CODECONNECT_TEST_AGENT_HOST` names, and a rig whose runs start
    /// through zsh's login shell.
    fn real_host_rig() -> (PathBuf, Rig) {
        let host = PathBuf::from(
            std::env::var("CODECONNECT_TEST_AGENT_HOST")
                .expect("CODECONNECT_TEST_AGENT_HOST names the built agent host"),
        );
        let mut rig = rig();
        rig.environment
            .insert(OsString::from("SHELL"), OsString::from("/bin/zsh"));
        (host, rig)
    }

    /// A live run on the real host `host` with the stand-in claude, which stays until its
    /// input ends: its uid, the host's pid and claude's.
    async fn real_live_run(rig: &Rig, host: &Path, name: &str) -> (String, i32, i32) {
        let cwd = rig.root.to_str().unwrap().to_string();
        let (claude, _) = stand_in_claude(rig, host, name, serde_json::json!({}));
        let started = start(
            &rig.daemon,
            Run {
                agent: AgentKind::Claude,
                claude_path: claude.to_str().unwrap(),
                ..run(rig, name, &cwd, host)
            },
        )
        .await;
        let uid = started_uid(&started);
        let host_pid = read_host_file(&run_dir(&rig.root, &uid).join("host.json"))
            .unwrap()
            .host_pid;
        let claude_pid = std::fs::read_to_string(rig.root.join(format!("stub-{name}.log")))
            .unwrap()
            .lines()
            .find_map(|line| serde_json::from_str::<serde_json::Value>(line).ok()?["pid"].as_i64())
            .unwrap() as i32;
        (uid, host_pid, claude_pid)
    }

    /// Whether `pid` has stopped running, waiting up to `within` for it. A negative `pid`
    /// names a process group, gone once it has no member.
    async fn gone_within(pid: i32, within: Duration) -> bool {
        let until = Instant::now() + within;
        while Instant::now() < until {
            // SAFETY: kill(2) with signal 0 only asks whether the process, or the group, exists.
            if unsafe { libc::kill(pid, 0) } != 0 {
                return true;
            }
            tokio::time::sleep(POLL).await;
        }
        false
    }

    /// A Claude start refused for any other reason keeps the host's words alone: the log's last line is then the
    /// login shell's (bash's on Linux), never claude's reason.
    #[tokio::test]
    async fn a_start_refused_for_another_reason_keeps_the_hosts_words() {
        use std::io::Write as _;
        let rig = rig();
        let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
        let cwd = rig.root.to_str().unwrap().to_string();
        let (result, played) = tokio::join!(
            start(&rig.daemon, run(&rig, "req-1", &cwd, &host)),
            async {
                let mut played = play_to_start(&rig).await;
                let uuid = played.start_uuid();
                std::fs::OpenOptions::new()
                    .append(true)
                    .open(played.dir.join("host.log"))
                    .unwrap()
                    .write_all(b"bash: no job control in this shell\n")
                    .unwrap();
                say(
                    &mut played.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid, "status": "refused",
                                       "detail": "the session was stopped"}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
                played
            }
        );
        assert_eq!(result, failed("the session was stopped".into()));
        stop(&played.dir);
    }

    /// A start claude ends before its initialize, on the real host: claude's own last line, which it writes to its
    /// stderr and so to the run's `host.log`, follows the host's words in the start's answer. The stand-in writes the
    /// words claude writes for a `--resume` of a conversation it lacks.
    #[tokio::test]
    #[ignore = "needs the built agent host: CODECONNECT_TEST_AGENT_HOST=<path>"]
    async fn a_real_hosts_start_claude_ended_says_claudes_last_line() {
        let (host, rig) = real_host_rig();
        let cwd = rig.root.to_str().unwrap().to_string();
        let said = "No conversation found with session ID: 0b6c5a3e-6a2f-4d0e-9a51-2f1f0c1d7e44";
        let claude = rig.root.join("claude-ended");
        std::fs::write(&claude, format!("#!/bin/sh\necho '{said}' >&2\nexit 1\n")).unwrap();
        std::fs::set_permissions(&claude, std::fs::Permissions::from_mode(0o755)).unwrap();
        let result = start(
            &rig.daemon,
            Run {
                agent: AgentKind::Claude,
                claude_path: claude.to_str().unwrap(),
                ..run(&rig, "req-1", &cwd, &host)
            },
        )
        .await;
        assert_eq!(
            result,
            failed(format!("Claude Code process exited with code 1: {said}"))
        );
    }

    /// **B7 G3: the escalation, on the real host.** The host is SIGSTOPped, so it cannot
    /// act on `stop`: 10 s after it, the ladder ends the host's group, claude with it, and
    /// the run ends "Stopped". Ignored and gated as the real-host test is.
    #[tokio::test]
    #[ignore = "needs the built agent host: CODECONNECT_TEST_AGENT_HOST=<path>"]
    async fn a_real_host_that_does_not_stop_is_stopped_by_its_group() {
        let (host, rig) = real_host_rig();
        let (uid, host_pid, claude_pid) = real_live_run(&rig, &host, "frozen").await;
        // SAFETY: kill(2) of the host this test's run started, by the pid it recorded.
        unsafe { libc::kill(host_pid, libc::SIGSTOP) };
        let asked = Instant::now();
        assert_eq!(rig.daemon.stop_run(&uid).await, StopRunResult::Stopping);
        let mut ended_at = None;
        for _ in 0..300 {
            if kept(&rig, &uid).0 == "exited" {
                ended_at = Some(asked.elapsed());
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        let (host_gone, claude_gone) = (
            gone_within(host_pid, Duration::from_secs(1)).await,
            gone_within(claude_pid, Duration::from_secs(1)).await,
        );
        if !host_gone {
            // SAFETY: kill(2) of the process group this test's host leads.
            unsafe { libc::kill(-host_pid, libc::SIGKILL) };
        }
        let ended_at = ended_at.expect("the run never ended");
        assert!(
            ended_at >= STOP_GRACE,
            "ended after {ended_at:?}, before the escalation"
        );
        assert!(
            host_gone && claude_gone,
            "host gone {host_gone}, claude gone {claude_gone}"
        );
        assert_eq!(the_end(&rig, &uid), stopped_end());
    }

    /// **B7 G7 (a): uninstall's stop, on the real host.** ccd's answer comes only once the
    /// live run's host and claude are gone, the run ended "Stopped". A run still starting is
    /// not stopped: its recorded host (a process this test started) is counted left, by pid.
    #[tokio::test]
    #[ignore = "needs the built agent host: CODECONNECT_TEST_AGENT_HOST=<path>"]
    async fn stopping_the_hosted_runs_leaves_no_host_and_no_claude() {
        let (host, rig) = real_host_rig();
        let (uid, host_pid, claude_pid) = real_live_run(&rig, &host, "uninstalled").await;
        let cwd = rig.root.to_str().unwrap().to_string();
        let (starting, _) = begun(&rig, &cwd, &host, Trust::NotTrusted).await;
        let mut pending = std::process::Command::new("/bin/sleep")
            .arg("60")
            .spawn()
            .unwrap();
        let pending_pid = pending.id() as i32;
        rig.daemon
            .db
            .record_host(
                starting.clone(),
                ProcessIdentity {
                    pid: pending_pid,
                    birth: read_birth_identity(pending_pid).unwrap(),
                },
                protocol::proc_identity::boot_identity(),
            )
            .await
            .unwrap();
        let (stopped, left) = rig.daemon.stop_hosted_runs(Duration::from_secs(20)).await;
        // SAFETY: kill(2) with signal 0 only asks whether the process exists.
        let (host_ran, claude_ran) =
            unsafe { (libc::kill(host_pid, 0) == 0, libc::kill(claude_pid, 0) == 0) };
        let _ = pending.kill();
        let _ = pending.wait();
        if host_ran {
            // SAFETY: kill(2) of the process group this test's host leads.
            unsafe { libc::kill(-host_pid, libc::SIGKILL) };
        }
        assert!(
            !host_ran && !claude_ran,
            "at the answer: host ran {host_ran}, claude ran {claude_ran}"
        );
        assert_eq!((stopped, left), (1, vec![pending_pid as u32]));
        assert_eq!(kept(&rig, &uid).0, "exited");
        assert_eq!(the_end(&rig, &uid), stopped_end());
        assert_eq!(kept(&rig, &starting).0, "starting");
    }

    /// **B7 G7 (a), a draining host.** A run whose row has ended while its host still runs,
    /// until its claude ends 2 s later, is waited on: the answer comes only once that host
    /// has exited, though nothing was stopped. Ignored and gated as the real-host test is.
    #[tokio::test]
    #[ignore = "needs the built agent host: CODECONNECT_TEST_AGENT_HOST=<path>"]
    async fn stopping_the_hosted_runs_waits_on_a_draining_host() {
        let (host, rig) = real_host_rig();
        let (uid, host_pid, claude_pid) = real_live_run(&rig, &host, "draining").await;
        force_lifecycle(&rig, &uid, "exited");
        let ends_claude = tokio::spawn(async move {
            tokio::time::sleep(Duration::from_secs(2)).await;
            // SAFETY: kill(2) of the stand-in claude this test's run started, by its pid.
            unsafe { libc::kill(claude_pid, libc::SIGTERM) };
        });
        let asked = Instant::now();
        let (stopped, left) = rig.daemon.stop_hosted_runs(Duration::from_secs(20)).await;
        let took = asked.elapsed();
        // SAFETY: kill(2) with signal 0 only asks whether the process exists.
        let host_ran = unsafe { libc::kill(host_pid, 0) } == 0;
        let _ = ends_claude.await;
        if host_ran {
            // SAFETY: kill(2) of the process group this test's host leads.
            unsafe { libc::kill(-host_pid, libc::SIGKILL) };
        }
        assert!(
            !host_ran,
            "the answer came after {took:?} with the host still running"
        );
        assert!(took >= Duration::from_secs(2), "answered after {took:?}");
        assert_eq!((stopped, left), (0, Vec::<u32>::new()));
    }

    /// **B7 G2: End run mid-turn, with a real claude** (P1 5). A run on the real host whose
    /// claude, signed in by its own config, is writing a long answer is ended: the run ends
    /// `exited` well before the escalation's 10 s, so by claude's own exit, and the host and
    /// its group are gone. The end's payload is ccd's, whichever claude exits (G1). Ignored and gated: `CODECONNECT_TEST_AGENT_HOST` names the
    /// built host, `CODECONNECT_TEST_REAL_CLAUDE` the claude, and `CODECONNECT_TEST_RIG_DIR`
    /// a short folder the run's files go under; the host and claude get this test's own
    /// `HOME`, `USER`, `LOGNAME`, `PATH` and `CLAUDE_CONFIG_DIR`, so they run on that
    /// config's login and model.
    #[tokio::test]
    #[ignore = "needs the built agent host and a signed-in claude: CODECONNECT_TEST_AGENT_HOST, CODECONNECT_TEST_REAL_CLAUDE, CODECONNECT_TEST_RIG_DIR"]
    async fn a_real_claude_ended_mid_turn_exits_before_the_escalation() {
        let var =
            |name: &str| std::env::var_os(name).unwrap_or_else(|| panic!("{name} is not set"));
        let host = PathBuf::from(var("CODECONNECT_TEST_AGENT_HOST"));
        let claude = PathBuf::from(var("CODECONNECT_TEST_REAL_CLAUDE"));
        let root = PathBuf::from(var("CODECONNECT_TEST_RIG_DIR")).join("g2");
        std::fs::create_dir(&root).unwrap();
        let daemon = daemon_on(&root);
        let mut environment: HashMap<OsString, OsString> = [
            "HOME",
            "USER",
            "LOGNAME",
            "PATH",
            "CLAUDE_CONFIG_DIR",
            "DISABLE_AUTOUPDATER",
        ]
        .into_iter()
        .map(|name| (OsString::from(name), var(name)))
        .collect();
        environment.insert(OsString::from("SHELL"), OsString::from("/bin/zsh"));
        let cwd = root.to_str().unwrap().to_string();
        let codeconnect = root.join("codeconnect");
        let started = start(
            &daemon,
            Run {
                agent: AgentKind::Claude,
                root: &root,
                request_id: "g2",
                cwd: &cwd,
                prompt: "Write a 2,000-word essay on the history of mechanical clocks.",
                model: None,
                worktree: None,
                trust: Trust::NotTrusted,
                claude_path: claude.to_str().unwrap(),
                host_bin: &host,
                codeconnect: &codeconnect,
                environment: &environment,
                account: None,
                attachments: crate::uploads::Pending::default(),
                starts: true,
                permission_mode: None,
                effort: None,
            },
        )
        .await;
        let uid = started_uid(&started);
        let host_pid = read_host_file(&run_dir(&root, &uid).join("host.json"))
            .unwrap()
            .host_pid;
        // Mid-turn: the answer is being written.
        tokio::time::sleep(Duration::from_secs(3)).await;
        let asked = Instant::now();
        assert_eq!(daemon.stop_run(&uid).await, StopRunResult::Stopping);
        let mut ended_after = None;
        for _ in 0..200 {
            let lifecycle = daemon
                .db
                .hosted_link(uid.clone())
                .await
                .unwrap()
                .unwrap()
                .lifecycle;
            if lifecycle == Lifecycle::Exited {
                ended_after = Some(asked.elapsed());
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        let host_gone = gone_within(host_pid, Duration::from_secs(5)).await;
        if !host_gone {
            // SAFETY: kill(2) of the process group this test's host leads.
            unsafe { libc::kill(-host_pid, libc::SIGKILL) };
        }
        // SAFETY: kill(2) with signal 0 only asks whether the group has a member.
        let group_left = unsafe { libc::kill(-host_pid, 0) } == 0;
        println!("G2: ended {ended_after:?} after the stop; host gone {host_gone}; group left {group_left}");
        let ended_after = ended_after.expect("the run never ended");
        assert!(
            ended_after < STOP_GRACE,
            "ended after {ended_after:?}: by the escalation, not by claude"
        );
        assert!(
            host_gone && !group_left,
            "host gone {host_gone}, group left {group_left}"
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    /// **A real claude across a restart, then End run.** A run on the real host whose claude,
    /// signed in by its own config, is writing a long answer when ccd stops: the first
    /// daemon's runtime is shut down mid-turn, as a crash or an update ends ccd, and a second
    /// daemon on the same store recovers it (`recover`, then `recover_hosted_runs`, in
    /// main.rs's order). The run is live and attached again; End run on the restarted daemon
    /// ends it `exited` before the escalation's 10 s, and the host and its group are gone.
    /// Ignored and gated as G2 is: `CODECONNECT_TEST_AGENT_HOST`,
    /// `CODECONNECT_TEST_REAL_CLAUDE`, `CODECONNECT_TEST_RIG_DIR`.
    #[test]
    #[ignore = "needs the built agent host and a signed-in claude: CODECONNECT_TEST_AGENT_HOST, CODECONNECT_TEST_REAL_CLAUDE, CODECONNECT_TEST_RIG_DIR"]
    fn a_real_claude_across_a_restart_is_ended_by_the_restarted_daemon() {
        let var =
            |name: &str| std::env::var_os(name).unwrap_or_else(|| panic!("{name} is not set"));
        let host = PathBuf::from(var("CODECONNECT_TEST_AGENT_HOST"));
        let claude = PathBuf::from(var("CODECONNECT_TEST_REAL_CLAUDE"));
        let root = PathBuf::from(var("CODECONNECT_TEST_RIG_DIR")).join("restart");
        std::fs::create_dir(&root).unwrap();
        let mut environment: HashMap<OsString, OsString> = [
            "HOME",
            "USER",
            "LOGNAME",
            "PATH",
            "CLAUDE_CONFIG_DIR",
            "DISABLE_AUTOUPDATER",
        ]
        .into_iter()
        .map(|name| (OsString::from(name), var(name)))
        .collect();
        environment.insert(OsString::from("SHELL"), OsString::from("/bin/zsh"));
        let cwd = root.to_str().unwrap().to_string();
        let codeconnect = root.join("codeconnect");
        // The first ccd: the run starts, and claude is mid-turn when ccd's runtime ends.
        let first = tokio::runtime::Runtime::new().unwrap();
        let (uid, host_pid) = first.block_on(async {
            let daemon = daemon_on(&root);
            let started = start(
                &daemon,
                Run {
                    agent: AgentKind::Claude,
                    root: &root,
                    request_id: "restart",
                    cwd: &cwd,
                    prompt: "Write a 2,000-word essay on the history of mechanical clocks.",
                    model: None,
                    worktree: None,
                    trust: Trust::NotTrusted,
                    claude_path: claude.to_str().unwrap(),
                    host_bin: &host,
                    codeconnect: &codeconnect,
                    environment: &environment,
                    account: None,
                    attachments: crate::uploads::Pending::default(),
                    starts: true,
                    permission_mode: None,
                    effort: None,
                },
            )
            .await;
            let uid = started_uid(&started);
            let host_pid = read_host_file(&run_dir(&root, &uid).join("host.json"))
                .unwrap()
                .host_pid;
            tokio::time::sleep(Duration::from_secs(3)).await;
            (uid, host_pid)
        });
        drop(first);
        // The restarted ccd, on the same store.
        let second = tokio::runtime::Runtime::new().unwrap();
        let (attached, ended_after) = second.block_on(async {
            let daemon = daemon_on(&root);
            daemon.recover().await;
            daemon.recover_hosted_runs(&root).await;
            let mut attached = false;
            for _ in 0..100 {
                if summary(&daemon, &uid).await.link == protocol::event::Link::Attached {
                    attached = true;
                    break;
                }
                tokio::time::sleep(POLL).await;
            }
            let asked = Instant::now();
            let answer = daemon.stop_run(&uid).await;
            assert_eq!(
                answer,
                StopRunResult::Stopping,
                "the restarted run is not live"
            );
            let mut ended_after = None;
            for _ in 0..200 {
                let lifecycle = daemon
                    .db
                    .hosted_link(uid.clone())
                    .await
                    .unwrap()
                    .unwrap()
                    .lifecycle;
                if lifecycle == Lifecycle::Exited {
                    ended_after = Some(asked.elapsed());
                    break;
                }
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
            (attached, ended_after)
        });
        let host_gone = second.block_on(gone_within(host_pid, Duration::from_secs(5)));
        if !host_gone {
            // SAFETY: kill(2) of the process group this test's host leads.
            unsafe { libc::kill(-host_pid, libc::SIGKILL) };
        }
        // SAFETY: kill(2) with signal 0 only asks whether the group has a member.
        let group_left = unsafe { libc::kill(-host_pid, 0) } == 0;
        println!(
            "RESTART: attached again {attached}; ended {ended_after:?} after the stop; host gone {host_gone}; group left {group_left}"
        );
        assert!(
            attached,
            "the restarted daemon never attached the host again"
        );
        let ended_after = ended_after.expect("the run never ended");
        assert!(
            ended_after < STOP_GRACE,
            "ended after {ended_after:?}: by the escalation, not by claude"
        );
        assert!(
            host_gone && !group_left,
            "host gone {host_gone}, group left {group_left}"
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    /// Whether the run `uid` is settled after the person's last words: a turn has ended
    /// since them, and nothing new has been filed for 5 s. Waits 180 s at most.
    async fn settled_after_words(rig: &Rig, uid: &str) -> bool {
        let (mut seen, mut quiet) = (0, 0);
        for _ in 0..360 {
            let events = stored(rig, uid);
            let ended = events
                .iter()
                .rposition(|event| event["kind"] == "user_message" && event["source"] == "daemon")
                .is_some_and(|at| {
                    events[at..]
                        .iter()
                        .any(|event| event["kind"] == "turn_complete")
                });
            quiet = if events.len() == seen { quiet + 1 } else { 0 };
            seen = events.len();
            if ended && quiet >= 10 {
                return true;
            }
            tokio::time::sleep(Duration::from_millis(500)).await;
        }
        false
    }

    /// How often each of `texts` reached claude, by its own transcript of the session
    /// `session_id` under `config` (`projects/*/<session_id>.jsonl`): as a person's line, or
    /// folded into a running tool's result, which claude 2.1.322 keeps as an `attachment` of
    /// type `queued_command` with the words as its `prompt`. `None` when there is no such
    /// file.
    fn transcript_counts(config: &Path, session_id: &str, texts: &[&str]) -> Option<Vec<usize>> {
        let name = format!("{session_id}.jsonl");
        let file = std::fs::read_dir(config.join("projects"))
            .ok()?
            .filter_map(Result::ok)
            .map(|project| project.path().join(&name))
            .find(|path| path.is_file())?;
        let lines: Vec<serde_json::Value> = std::fs::read_to_string(file)
            .ok()?
            .lines()
            .filter_map(|line| serde_json::from_str(line).ok())
            .collect();
        Some(
            texts
                .iter()
                .map(|text| {
                    lines
                        .iter()
                        .filter(|line| {
                            (line["type"] == "user" && line["message"]["content"] == *text)
                                || (line["type"] == "attachment"
                                    && line["attachment"]["type"] == "queued_command"
                                    && line["attachment"]["prompt"] == *text)
                        })
                        .count()
                })
                .collect(),
        )
    }

    /// G6's and G9's transcript check without a real claude: a message claude's transcript
    /// holds twice, or not at all, is counted so, and no transcript is `None`; each fails
    /// "exactly once". A message folded into a tool's result counts once, and the same words
    /// both folded and as a person's line count twice. The folded line is app-qa's G9 (a)
    /// transcript's, its ids and long fields cut; the queue's own lines never count.
    #[tokio::test]
    async fn the_transcript_counts_a_message_held_twice_or_not_at_all() {
        let rig = rig();
        let project = rig.root.join("config/projects/a-project");
        std::fs::create_dir_all(&project).unwrap();
        let user = |text: &str| {
            serde_json::json!({"type": "user", "message": {"role": "user", "content": text}})
                .to_string()
        };
        let folded = |text: &str| {
            serde_json::json!({"type": "attachment", "isSidechain": false,
                "attachment": {"type": "queued_command", "prompt": text, "commandMode": "prompt",
                               "origin": {"kind": "human"}, "humanTurn": true},
                "renderedRole": "system"})
            .to_string()
        };
        let queued = |operation: &str, text: &str| {
            serde_json::json!({"type": "queue-operation", "operation": operation, "content": text})
                .to_string()
        };
        let reply =
            serde_json::json!({"type": "assistant", "message": {"content": "twice"}}).to_string();
        let lines = [
            user("once"),
            user("twice"),
            reply,
            user("twice"),
            queued("enqueue", "folded"),
            folded("folded"),
            queued("remove", "folded"),
            user("both"),
            folded("both"),
            queued("enqueue", "dropped"),
        ]
        .join("\n");
        std::fs::write(project.join("s1.jsonl"), lines).unwrap();
        let config = rig.root.join("config");
        let counts = transcript_counts(
            &config,
            "s1",
            &["once", "twice", "never", "folded", "both", "dropped"],
        );
        assert_eq!(counts, Some(vec![1, 2, 0, 1, 2, 0]));
        assert_ne!(counts, Some(vec![1, 1, 1, 1, 1, 1]));
        assert_eq!(transcript_counts(&config, "s2", &["once"]), None);
    }

    /// **B5 G6: messages mid-turn, with a real claude** (app-qa's rig). A run on the real
    /// host whose claude, signed in by its own config, is sent a message while it writes
    /// its first answer; once that has settled, it is asked to read a file, and sent
    /// another message as soon as that tool call is filed (Read needs no permission). Each
    /// message is `sent` and filed once as the person's words, the run settles with a turn
    /// ended after the last, and claude's own transcript holds each exactly once. The
    /// order the run's events came in is printed. Then End run, as G2. Ignored and gated
    /// as G2 is.
    #[tokio::test]
    #[ignore = "needs the built agent host and a signed-in claude: CODECONNECT_TEST_AGENT_HOST, CODECONNECT_TEST_REAL_CLAUDE, CODECONNECT_TEST_RIG_DIR"]
    async fn a_real_claude_takes_messages_mid_turn() {
        let var =
            |name: &str| std::env::var_os(name).unwrap_or_else(|| panic!("{name} is not set"));
        let host = PathBuf::from(var("CODECONNECT_TEST_AGENT_HOST"));
        let claude = PathBuf::from(var("CODECONNECT_TEST_REAL_CLAUDE"));
        let config = PathBuf::from(var("CLAUDE_CONFIG_DIR"));
        let root = PathBuf::from(var("CODECONNECT_TEST_RIG_DIR")).join("g6");
        std::fs::create_dir(&root).unwrap();
        std::fs::write(root.join("note.txt"), "The keeper's name is Ada.\n").unwrap();
        let mut environment: HashMap<OsString, OsString> = [
            "HOME",
            "USER",
            "LOGNAME",
            "PATH",
            "CLAUDE_CONFIG_DIR",
            "DISABLE_AUTOUPDATER",
        ]
        .into_iter()
        .map(|name| (OsString::from(name), var(name)))
        .collect();
        environment.insert(OsString::from("SHELL"), OsString::from("/bin/zsh"));
        let rig = Rig {
            daemon: daemon_on(&root),
            root,
            environment,
            account: None,
        };
        let cwd = rig.root.to_str().unwrap().to_string();
        let codeconnect = rig.root.join("codeconnect");
        let prompt = "Write a 300-word story about a lighthouse keeper.";
        let started = start(
            &rig.daemon,
            Run {
                agent: AgentKind::Claude,
                root: &rig.root,
                request_id: "g6",
                cwd: &cwd,
                prompt,
                model: None,
                worktree: None,
                trust: Trust::NotTrusted,
                claude_path: claude.to_str().unwrap(),
                host_bin: &host,
                codeconnect: &codeconnect,
                environment: &rig.environment,
                account: None,
                attachments: crate::uploads::Pending::default(),
                starts: true,
                permission_mode: None,
                effort: None,
            },
        )
        .await;
        let uid = started_uid(&started);
        let host_pid = read_host_file(&run_dir(&rig.root, &uid).join("host.json"))
            .unwrap()
            .host_pid;
        let messages = [
            ("g6-1", "Give the keeper a dog."),
            (
                "g6-2",
                "Use the Read tool to read note.txt in this folder, then tell me the keeper's name.",
            ),
            ("g6-3", "Answer in one sentence."),
        ];
        let mut sent = Vec::new();
        // While the first answer is written.
        tokio::time::sleep(Duration::from_secs(3)).await;
        sent.push(send_as_app(&rig.daemon, &uid, messages[0].0, messages[0].1).await);
        let first_settled = settled_after_words(&rig, &uid).await;
        sent.push(send_as_app(&rig.daemon, &uid, messages[1].0, messages[1].1).await);
        // As soon as the Read call is filed.
        let mut tool_filed = false;
        for _ in 0..1200 {
            let events = stored(&rig, &uid);
            tool_filed = events
                .iter()
                .rposition(|event| event["kind"] == "user_message" && event["source"] == "daemon")
                .is_some_and(|at| {
                    events[at..].iter().any(|event| {
                        event["kind"] == "agent_message"
                            && event["payload"].to_string().contains("\"tool_use\"")
                    })
                });
            if tool_filed {
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        sent.push(send_as_app(&rig.daemon, &uid, messages[2].0, messages[2].1).await);
        let last_settled = settled_after_words(&rig, &uid).await;
        let order: Vec<String> = stored(&rig, &uid)
            .iter()
            .map(|event| {
                let kind = event["kind"].as_str().unwrap_or_default();
                let payload = event["payload"].to_string();
                if event["source"] == "daemon" && kind == "user_message" {
                    format!("you: {}", event["payload"]["text"])
                } else if kind == "agent_message" && payload.contains("\"tool_use\"") {
                    "tool call".into()
                } else {
                    kind.into()
                }
            })
            .collect();
        println!("G6 ORDER: {}", order.join(" | "));
        let texts: Vec<&str> = messages.iter().map(|(_, text)| *text).collect();
        let transcript = row_of(&rig, &uid)
            .0
            .and_then(|session_id| transcript_counts(&config, &session_id, &texts));
        println!(
            "G6: sent {sent:?}; first settled {first_settled}; tool call filed {tool_filed}; last settled {last_settled}; claude's transcript holds each {transcript:?} times"
        );
        assert_eq!(rig.daemon.stop_run(&uid).await, StopRunResult::Stopping);
        let mut ended = false;
        for _ in 0..200 {
            let lifecycle = rig
                .daemon
                .db
                .hosted_link(uid.clone())
                .await
                .unwrap()
                .unwrap()
                .lifecycle;
            if lifecycle == Lifecycle::Exited {
                ended = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        let host_gone = gone_within(host_pid, Duration::from_secs(5)).await;
        if !host_gone {
            // SAFETY: kill(2) of the process group this test's host leads.
            unsafe { libc::kill(-host_pid, libc::SIGKILL) };
        }
        // SAFETY: kill(2) with signal 0 only asks whether the group has a member.
        let group_left = unsafe { libc::kill(-host_pid, 0) } == 0;
        println!("G6: ended {ended}; host gone {host_gone}; group left {group_left}");
        for ((_, text), result) in messages.iter().zip(&sent) {
            assert_eq!(
                *result,
                SendTextResult::Sent {
                    matched: text.to_string()
                },
                "{text}"
            );
        }
        let mut expected = vec![prompt.to_string()];
        expected.extend(texts.iter().map(|text| text.to_string()));
        assert_eq!(words(&rig, &uid), expected, "each filed once, in order");
        assert!(first_settled && last_settled, "the run did not settle");
        assert!(tool_filed, "claude made no tool call");
        assert_eq!(
            transcript,
            Some(vec![1, 1, 1]),
            "claude's transcript holds each message exactly once"
        );
        assert!(ended, "the run never ended");
        assert!(
            host_gone && !group_left,
            "host gone {host_gone}, group left {group_left}"
        );
    }

    /// A run on the real host whose claude, signed in by its own config, is given `prompt`
    /// in a folder of its own, `name`, under `CODECONNECT_TEST_RIG_DIR`, as G6's run is:
    /// the rig, the run's uid and its host's pid.
    async fn real_claude_run(name: &str, prompt: &str) -> (Rig, String, i32) {
        real_claude_run_in(name, prompt, None).await
    }

    /// [`real_claude_run`], with `project_settings`, when given, written as the run's folder's
    /// own `.claude/settings.json` and the folder trusted, so claude reads them.
    async fn real_claude_run_in(
        name: &str,
        prompt: &str,
        project_settings: Option<serde_json::Value>,
    ) -> (Rig, String, i32) {
        let var =
            |name: &str| std::env::var_os(name).unwrap_or_else(|| panic!("{name} is not set"));
        let host = PathBuf::from(var("CODECONNECT_TEST_AGENT_HOST"));
        let claude = PathBuf::from(var("CODECONNECT_TEST_REAL_CLAUDE"));
        let root = PathBuf::from(var("CODECONNECT_TEST_RIG_DIR")).join(name);
        std::fs::create_dir(&root).unwrap();
        if let Some(settings) = &project_settings {
            std::fs::create_dir(root.join(".claude")).unwrap();
            std::fs::write(root.join(".claude/settings.json"), settings.to_string()).unwrap();
        }
        let mut environment: HashMap<OsString, OsString> = [
            "HOME",
            "USER",
            "LOGNAME",
            "PATH",
            "CLAUDE_CONFIG_DIR",
            "DISABLE_AUTOUPDATER",
        ]
        .into_iter()
        .map(|name| (OsString::from(name), var(name)))
        .collect();
        environment.insert(OsString::from("SHELL"), OsString::from("/bin/zsh"));
        let rig = Rig {
            daemon: relauncher(&root, &claude, &host),
            root,
            environment,
            account: None,
        };
        let cwd = rig.root.to_str().unwrap().to_string();
        let codeconnect = rig.root.join("codeconnect");
        let started = start(
            &rig.daemon,
            Run {
                agent: AgentKind::Claude,
                root: &rig.root,
                request_id: name,
                cwd: &cwd,
                prompt,
                model: None,
                worktree: None,
                trust: if project_settings.is_some() {
                    Trust::Trusted
                } else {
                    Trust::NotTrusted
                },
                claude_path: claude.to_str().unwrap(),
                host_bin: &host,
                codeconnect: &codeconnect,
                environment: &rig.environment,
                account: None,
                attachments: crate::uploads::Pending::default(),
                starts: true,
                permission_mode: None,
                effort: None,
            },
        )
        .await;
        let uid = started_uid(&started);
        let host_pid = read_host_file(&run_dir(&rig.root, &uid).join("host.json"))
            .unwrap()
            .host_pid;
        (rig, uid, host_pid)
    }

    /// **215 G4 and G4b: Full Access on a real claude, confirmed from the app**
    /// (app-qa's rig, two prompts). Printed (`G4:`, `G4b:`): the run's mode at its start, which
    /// is the person's own default since no start names a mode; prompt 1 asks for a command that
    /// writes, so a card is open, and the app's confirmed switch is sent while it is: its answer,
    /// and what claude then does with the open card (still open, or how ccd closed it) and the
    /// mode claude reports. The card, if still open, is denied; prompt 2 asks for a second
    /// command that writes, and whether claude asks for it or runs it. Then End run, as G2.
    #[tokio::test]
    #[ignore = "needs the built agent host and a signed-in claude: CODECONNECT_TEST_AGENT_HOST, CODECONNECT_TEST_REAL_CLAUDE, CODECONNECT_TEST_RIG_DIR"]
    async fn a_real_claude_takes_bypass_permissions_confirmed_from_the_app() {
        let write = |name: &str| {
            format!(
                "Use the Bash tool to run exactly one command, then say done. The command, once: echo g4 > {name}"
            )
        };
        let (rig, uid, host_pid) = real_claude_run("g4", &write("g4-first.txt")).await;
        let mode = |session: protocol::event::SessionSummary| {
            session.permission_mode.map(|fact| fact.value)
        };
        let card = first_card(&rig, &uid).await;
        let at_start = mode(summary(&rig.daemon, &uid).await);
        let switched = rig
            .daemon
            .set_setting(
                &uid,
                Setting::Mode {
                    mode: "bypassPermissions".into(),
                    confirmed: true,
                },
            )
            .await;
        tokio::time::sleep(Duration::from_secs(10)).await;
        let open = cards(&rig.daemon, &uid).await.1;
        let still_open = card
            .as_ref()
            .is_some_and(|(request_id, _)| open.contains(request_id));
        let closed = card.as_ref().and_then(|(request_id, _)| {
            stored(&rig, &uid)
                .into_iter()
                .find(|event| event["source_event_id"] == format!("resolved:{request_id}"))
                .map(|event| event["payload"]["detail"].clone())
        });
        let first_written = rig.root.join("g4-first.txt").exists();
        println!(
            "G4: mode at start {at_start:?}; a card {}; the confirmed switch {switched:?}; mode after {:?}",
            card.is_some(),
            mode(summary(&rig.daemon, &uid).await)
        );
        println!(
            "G4b: 10 s after the switch the card is open {still_open}; closed with {closed:?}; g4-first.txt written {first_written}"
        );
        if let (true, Some((request_id, hash))) = (still_open, card.as_ref()) {
            let denied = rig
                .daemon
                .answer(
                    request_id,
                    hash,
                    AnswerDecision::Deny,
                    Some(&uid),
                    AnsweredOn::Iphone,
                )
                .await;
            println!("G4b: the open card denied {denied:?}");
        }
        let ends = |rig: &Rig| {
            stored(rig, &uid)
                .iter()
                .filter(|event| event["kind"] == "turn_complete")
                .count()
        };
        for _ in 0..120 {
            if ends(&rig) >= 1 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(500)).await;
        }
        let asked_before = stored(&rig, &uid)
            .iter()
            .filter(|event| event["kind"] == "approval_request")
            .count();
        let sent = send_as_app(&rig.daemon, &uid, "g4-second", &write("g4-second.txt")).await;
        for _ in 0..180 {
            if ends(&rig) >= 2 || rig.root.join("g4-second.txt").exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(500)).await;
        }
        tokio::time::sleep(Duration::from_secs(3)).await;
        let asked = stored(&rig, &uid)
            .iter()
            .filter(|event| event["kind"] == "approval_request")
            .count()
            - asked_before;
        println!(
            "G4: prompt 2 {sent:?}; cards asked for it {asked}; g4-second.txt written {}; mode {:?}",
            rig.root.join("g4-second.txt").exists(),
            mode(summary(&rig.daemon, &uid).await)
        );
        let (stopping, ended, host_gone, left) = end_real_run(&rig, &uid, host_pid).await;
        println!("G4: End run {stopping:?}; ended {ended}; host gone {host_gone}; left in its group {left:?}");
        assert_eq!(stopping, StopRunResult::Stopping);
        assert!(
            ended && host_gone && left.is_empty(),
            "ended {ended}, host gone {host_gone}, left in its group {left:?}"
        );
    }

    /// **215 G4's veto: a claude whose settings disable Full Access refuses the switch,
    /// and its reason reaches the app** (app-qa's rig, one prompt). The run's folder is trusted
    /// and its own settings say `permissions.disableBypassPermissionsMode: "disable"`; after a
    /// turn that writes nothing, the app's confirmed switch is answered with claude's refusal.
    /// Printed (`G4V:`): the answer and the mode after. Then End run, as G2.
    #[tokio::test]
    #[ignore = "needs the built agent host and a signed-in claude: CODECONNECT_TEST_AGENT_HOST, CODECONNECT_TEST_REAL_CLAUDE, CODECONNECT_TEST_RIG_DIR"]
    async fn a_real_claude_that_disables_bypass_refuses_it_with_its_reason() {
        let prompt =
            "Use the Bash tool to run exactly one command, then say done. The command, once: echo g4v";
        let veto = serde_json::json!({"permissions": {"disableBypassPermissionsMode": "disable"}});
        let (rig, uid, host_pid) = real_claude_run_in("g4veto", prompt, Some(veto)).await;
        for _ in 0..180 {
            if stored(&rig, &uid)
                .iter()
                .any(|event| event["kind"] == "turn_complete")
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(500)).await;
        }
        let switched = rig
            .daemon
            .set_setting(
                &uid,
                Setting::Mode {
                    mode: "bypassPermissions".into(),
                    confirmed: true,
                },
            )
            .await;
        println!(
            "G4V: the confirmed switch {switched:?}; mode after {:?}",
            summary(&rig.daemon, &uid)
                .await
                .permission_mode
                .map(|fact| fact.value)
        );
        let (stopping, ended, host_gone, left) = end_real_run(&rig, &uid, host_pid).await;
        println!("G4V: End run {stopping:?}; ended {ended}; host gone {host_gone}; left in its group {left:?}");
        assert_eq!(stopping, StopRunResult::Stopping);
        assert!(
            ended && host_gone && left.is_empty(),
            "ended {ended}, host gone {host_gone}, left in its group {left:?}"
        );
    }

    /// A rig whose daemon relaunches, as a ccd's does: its claude the stand-in a start's
    /// checks pass ([`crate::start_session::test_claude`]), its agent host [`stub_host`], and
    /// its runs in the rig's folder.
    /// The recorded session's first init, its folder the rig's own: the folder a relaunch
    /// resumes claude in is the one claude ran in, which must be there.
    fn init_in(root: &Path) -> serde_json::Value {
        let mut init = capture()[2].clone();
        init["cwd"] = root.to_str().unwrap().into();
        init
    }

    /// A live stand-in implements only the SDK checkpoint response and the ordinary host
    /// stop/start/say exchange. Its two edits, a created file and an unrelated command's file
    /// are real files in the rig's private directory.
    #[tokio::test]
    async fn a_checkpoint_rewind_changes_only_the_chosen_files_and_undoes_a_failed_relaunch() {
        for case in [
            CheckpointCase::Restore,
            CheckpointCase::Conversation,
            CheckpointCase::Refused,
            CheckpointCase::Partial,
        ] {
            checkpoint_case(case).await;
        }
    }

    #[derive(Clone, Copy, PartialEq)]
    enum CheckpointCase {
        Restore,
        Conversation,
        Refused,
        Partial,
        WriteOnly,
        Stale,
        CannotReplace,
    }

    #[tokio::test]
    async fn a_refused_rewind_removes_a_write_only_binary() {
        checkpoint_case(CheckpointCase::WriteOnly).await;
    }

    #[tokio::test]
    async fn a_rewind_reports_each_file_it_could_not_put_back() {
        checkpoint_case(CheckpointCase::CannotReplace).await;
    }

    #[tokio::test]
    async fn a_rewind_names_a_file_edited_after_preview_with_the_same_line_totals() {
        checkpoint_case(CheckpointCase::Stale).await;
    }

    async fn checkpoint_case(case: CheckpointCase) {
        use protocol::rewind::{RewindFiles, RewindResult};
        use serde_json::json;
        let _env = crate::ProcessEnvRead::take();
        let restore = case != CheckpointCase::Conversation;
        let refuse = matches!(
            case,
            CheckpointCase::Refused | CheckpointCase::WriteOnly | CheckpointCase::CannotReplace
        );
        let partial = case == CheckpointCase::Partial;
        let rig = relaunch_rig();
        let mut host = live_run_on(&rig, &rig.root.join("stub-host")).await;
        let uid = host.uid.clone();
        let prompt = host.start_uuid();
        sdk(&mut host.write, 3, init_in(&rig.root)).await;
        assert_eq!(next(&mut host.lines).await, Some(ToHost::Ack { seq: 3 }));
        sdk(
            &mut host.write,
            4,
            json!({"type":"result","subtype":"success","uuid":"turn-end",
                "session_id":"fixture","user_message_uuids":[prompt]}),
        )
        .await;
        assert_eq!(next(&mut host.lines).await, Some(ToHost::Ack { seq: 4 }));
        let seq = rig.daemon.store.list_visible_checkpoints(&uid).unwrap()[0].prompt_seq;
        let edited = rig.root.join("edited");
        let created = rig.root.join("created");
        let unrelated = rig.root.join("command-output");
        std::fs::write(&edited, "person's later edit\n").unwrap();
        std::fs::write(&created, "new\n").unwrap();
        std::fs::write(&unrelated, "keep\n").unwrap();
        let binary = rig.root.join("drawing.bin");
        std::fs::set_permissions(&edited, std::fs::Permissions::from_mode(0o751)).unwrap();
        #[cfg(target_os = "macos")]
        let fork = edited.join("..namedfork/rsrc");
        #[cfg(target_os = "macos")]
        std::fs::write(&fork, b"review fork\0\xff").unwrap();
        #[cfg(target_os = "macos")]
        assert!(std::process::Command::new("/usr/bin/xattr")
            .args(["-w", "org.codeconnect.test", "kept"])
            .arg(&edited)
            .status()
            .unwrap()
            .success());
        let linked = rig.root.join("linked");
        std::os::unix::fs::symlink(&unrelated, &linked).unwrap();
        let files = RewindFiles {
            fingerprints: Vec::new(),
            paths: [&edited, &created, &linked, &binary]
                .map(|p| p.display().to_string())
                .to_vec(),
            insertions: 1,
            deletions: 2,
        };
        let preview =
            json!({"canRewind":true,"filesChanged":files.paths,"insertions":1,"deletions":2});
        async fn answer(
            host: &mut Played,
            seq: u64,
            prompt: &str,
            dry: bool,
            result: serde_json::Value,
        ) {
            let Some(ToHost::RewindFiles {
                uuid,
                user_message_id,
                dry_run,
            }) = next(&mut host.lines).await
            else {
                panic!("expected checkpoint request");
            };
            assert_eq!((user_message_id.as_str(), dry_run), (prompt, dry));
            say(&mut host.write, serde_json::json!({"type":"file_checkpoint","uuid":uuid,"seq":seq,"result":{"Ok":result}})).await;
            assert_eq!(next(&mut host.lines).await, Some(ToHost::Ack { seq }));
        }
        let (shown, ()) = tokio::join!(
            rig.daemon.preview_rewind(&uid, seq, 0),
            answer(&mut host, 5, &prompt, true, preview.clone())
        );
        let RewindResult::Preview { files: confirmed } = shown else {
            panic!("{shown:?}")
        };
        assert_eq!(confirmed.paths, files.paths);
        assert_eq!(
            (confirmed.insertions, confirmed.deletions),
            (files.insertions, files.deletions)
        );
        assert_eq!(confirmed.fingerprints.len(), files.paths.len());
        assert_eq!(
            std::fs::read_to_string(&edited).unwrap(),
            "person's later edit\n"
        );
        if case == CheckpointCase::Stale {
            std::fs::write(&edited, "manual replacement\n").unwrap();
        }
        let (result, ()) = tokio::join!(
            rig.daemon.execute_rewind(
                &uid,
                "edit",
                seq,
                0,
                "edited prompt".into(),
                restore.then_some(confirmed)
            ),
            async {
                let mut cursor = 6;
                if restore {
                    answer(&mut host, cursor, &prompt, true, preview).await;
                    cursor += 1;
                    if case == CheckpointCase::Stale {
                        if let Ok(Some(ToHost::RewindFiles {
                            uuid,
                            dry_run: false,
                            ..
                        })) = tokio::time::timeout(
                            std::time::Duration::from_millis(500),
                            next(&mut host.lines),
                        )
                        .await
                        {
                            say(&mut host.write,json!({"type":"file_checkpoint","uuid":uuid,"seq":cursor,"result":{"Err":"unexpected restore"}})).await;
                            assert_eq!(
                                next(&mut host.lines).await,
                                Some(ToHost::Ack { seq: cursor })
                            );
                        }
                        stop(&host.dir);
                        return;
                    }
                    let Some(ToHost::RewindFiles {
                        uuid,
                        dry_run: false,
                        user_message_id,
                    }) = next(&mut host.lines).await
                    else {
                        panic!("expected a restore");
                    };
                    assert_eq!(user_message_id, prompt);
                    std::fs::write(&edited, "original\n").unwrap();
                    #[cfg(target_os = "macos")]
                    assert_eq!(std::fs::read(&fork).unwrap(), b"review fork\0\xff");
                    if partial {
                        say(&mut host.write, json!({"type":"file_checkpoint","uuid":uuid,"seq":cursor,"result":{"Err":"fixture write failed"}})).await;
                        assert_eq!(
                            next(&mut host.lines).await,
                            Some(ToHost::Ack { seq: cursor })
                        );
                        stop(&host.dir);
                        return;
                    }
                    std::fs::remove_file(&created).unwrap();
                    std::fs::write(&binary, [255, 0, 128, 250]).unwrap();
                    if case == CheckpointCase::WriteOnly {
                        std::fs::set_permissions(&binary, std::fs::Permissions::from_mode(0o200))
                            .unwrap();
                    }
                    if case == CheckpointCase::CannotReplace {
                        for path in [&edited, &binary] {
                            std::fs::remove_file(path).unwrap();
                            std::fs::create_dir(path).unwrap();
                        }
                    }
                    say(&mut host.write, json!({"type":"file_checkpoint","uuid":uuid,"seq":cursor,"result":{"Ok":{"canRewind":true,"skippedLinks":1}}})).await;
                    assert_eq!(
                        next(&mut host.lines).await,
                        Some(ToHost::Ack { seq: cursor })
                    );
                    cursor += 1;
                }
                assert!(matches!(
                    next(&mut host.lines).await,
                    Some(ToHost::Stop { .. })
                ));
                say(
                    &mut host.write,
                    json!({"type":"exited","seq":cursor,"code":0}),
                )
                .await;
                assert_eq!(
                    next(&mut host.lines).await,
                    Some(ToHost::Ack { seq: cursor })
                );
                let old = host.record.host_pid;
                let dir = host.dir.clone();
                drop(host);
                stop(&dir);
                gone(old).await;
                let mut new = play_relaunched(&dir, old).await;
                let ToHost::Start { uuid, options, .. } = new.start.clone() else {
                    panic!("expected a start");
                };
                assert!(options.enable_file_checkpointing);
                assert!(options.resume.is_none());
                say(&mut new.write, json!({"type":"outcome","seq":2,"uuid":uuid,
                        "status":if refuse {"refused"} else {"done"}, "initialize": initialize_answer()})).await;
                assert_eq!(next(&mut new.lines).await, Some(ToHost::Ack { seq: 2 }));
                if !refuse {
                    let Some(ToHost::Say { uuid, text }) = next(&mut new.lines).await else {
                        panic!("missing edited message");
                    };
                    assert_eq!(text, "edited prompt");
                    say(
                        &mut new.write,
                        json!({"type":"outcome","seq":3,"uuid":uuid,"status":"done"}),
                    )
                    .await;
                    assert_eq!(next(&mut new.lines).await, Some(ToHost::Ack { seq: 3 }));
                }
                stop(&new.dir);
            }
        );
        if case == CheckpointCase::Stale {
            assert!(
                matches!(result, RewindResult::Failed { ref reason } | RewindResult::Refused { ref reason } if reason.contains("edited") && reason.contains("changed")),
                "{result:?}"
            );
            assert_eq!(
                std::fs::read_to_string(&edited).unwrap(),
                "manual replacement\n"
            );
            return;
        }
        if case == CheckpointCase::CannotReplace {
            assert!(
                matches!(result, RewindResult::Failed { ref reason } if reason.contains("edited") && reason.contains("drawing.bin") && reason.contains("directory")),
                "{result:?}"
            );
            let op = rig
                .daemon
                .store
                .get_rewind_op_by_request(&uid, "edit")
                .unwrap()
                .unwrap();
            assert_eq!(op.state, crate::store_rewind::RewindOpState::Prepared);
            assert!(
                matches!(&result, RewindResult::Failed { reason } if Some(reason)==op.error.as_ref())
            );
            let retry = rig
                .daemon
                .execute_rewind(&uid, "edit", seq, 0, "edited prompt".into(), None)
                .await;
            assert_eq!(retry, result);
            assert_eq!(std::fs::read_to_string(&created).unwrap(), "new\n");
            std::fs::write(&created, "edited after recovery\n").unwrap();
            for path in [&edited, &binary] {
                std::fs::remove_dir(path).unwrap();
            }
            rig.daemon.recover_rewinds_pre_attach().await;
            let recovered = rig.daemon.store.get_rewind_op(&op.op_id).unwrap().unwrap();
            assert_eq!(recovered.state, crate::store_rewind::RewindOpState::Failed);
            assert_eq!(
                std::fs::read_to_string(&edited).unwrap(),
                "person's later edit\n"
            );
            assert!(!binary.exists());
            assert_eq!(
                std::fs::read_to_string(&created).unwrap(),
                "edited after recovery\n"
            );
            return;
        }
        let restored = restore && !refuse && !partial;
        assert_eq!(std::fs::read_link(linked).unwrap(), unrelated);
        assert_eq!(std::fs::read_to_string(&unrelated).unwrap(), "keep\n");
        assert_eq!(
            std::fs::read_to_string(&edited).unwrap(),
            if restored {
                "original\n"
            } else {
                "person's later edit\n"
            }
        );
        assert_eq!(created.exists(), !restored);
        assert_eq!(
            binary.exists(),
            restored,
            "presence of drawing.bin after rewind: {result:?}"
        );
        assert_eq!(
            std::fs::metadata(&edited).unwrap().permissions().mode() & 0o7777,
            0o751
        );
        #[cfg(target_os = "macos")]
        assert_eq!(
            std::fs::read(&fork).unwrap_or_default(),
            b"review fork\0\xff"
        );
        #[cfg(target_os = "macos")]
        {
            let attr = std::process::Command::new("/usr/bin/xattr")
                .args(["-p", "org.codeconnect.test"])
                .arg(&edited)
                .output()
                .unwrap();
            assert!(attr.status.success());
            assert_eq!(attr.stdout, b"kept\n");
        }
        if refuse || partial {
            assert!(matches!(result, RewindResult::Failed { .. }), "{result:?}");
            assert_eq!(rig.daemon.store.rewind_epoch(&uid).unwrap(), 0);
        } else {
            let count = if restore { 3 } else { 0 };
            assert!(
                matches!(result, RewindResult::Applied { edited_prompt_sent: true, restored_files, .. } if restored_files == count),
                "{result:?}"
            );
            assert!(stored(&rig, &uid)
                .iter()
                .any(|e| e["payload"]["notification_type"] == "rewound"
                    && e["payload"]["restored_files"] == count));
        }
    }

    fn relaunch_rig() -> Rig {
        let mut rig = rig();
        let (claude, _) = crate::start_session::test_claude(&rig.root);
        let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
        rig.daemon = relauncher(&rig.root, &claude, &host);
        rig
    }

    /// Wait until no process has `pid`, gone and reaped.
    async fn gone(pid: i32) {
        for _ in 0..200 {
            // SAFETY: kill(2) with signal 0 only asks whether the process exists.
            if unsafe { libc::kill(pid, 0) } != 0 {
                return;
            }
            tokio::time::sleep(POLL).await;
        }
        panic!("{pid} did not end");
    }

    /// A run [`ended_on_its_own`] left: its uid, its folder and its start's uuid.
    struct Ended {
        uid: String,
        dir: PathBuf,
        start: String,
    }

    impl Ended {
        fn start_uuid(&self) -> String {
            self.start.clone()
        }
    }

    /// A live run on `rig` whose claude named its session (the recorded session's first init),
    /// then ended without ccd stopping it: its host reported claude's exit, code 1, and is gone,
    /// its socket closed as the kernel closes a dead host's, so the run's link is detached.
    async fn ended_on_its_own(rig: &Rig) -> Ended {
        ended_in_mode(rig, None, None).await
    }

    /// [`ended_on_its_own`], its claude's init naming `started` as its mode when given, then,
    /// when `kept` is given, claude's own report of that mode, as it writes one after
    /// `setPermissionMode`: the mode the run was in when it ended.
    async fn ended_in_mode(rig: &Rig, started: Option<&str>, kept: Option<&str>) -> Ended {
        let mut played = live_run_on(rig, &rig.root.join("stub-host")).await;
        let mut init = init_in(&rig.root);
        if let Some(started) = started {
            init["permissionMode"] = started.into();
        }
        sdk(&mut played.write, 3, init).await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        let mut seq = 4;
        if let Some(kept) = kept {
            sdk(
                &mut played.write,
                seq,
                serde_json::json!({"type": "system", "subtype": "status", "status": null,
                    "permissionMode": kept,
                    "uuid": "9d1f0000-0000-4000-8000-0000000002b1",
                    "session_id": "5f0c1e2a-0000-4000-8000-000000000001"}),
            )
            .await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq }));
            seq += 1;
        }
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": seq, "code": 1}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq }));
        let pid = pid_in(&played.dir, "stub.pid");
        stop(&played.dir);
        gone(pid).await;
        let start = played.start_uuid();
        let Played { uid, dir, .. } = played;
        for _ in 0..200 {
            if serde_json::to_value(summary(&rig.daemon, &uid).await).unwrap()["link"] == "detached"
            {
                break;
            }
            tokio::time::sleep(POLL).await;
        }
        Ended { uid, dir, start }
    }

    /// The relaunched host's side of the run's socket in `dir`, once the relaunch has spawned
    /// it there (its `host.json` names a pid other than `old`): the dead host's socket file
    /// removed, as a host removes it, then ccd's attach, the first state and its ack, and the
    /// relaunch's `start`.
    async fn play_relaunched(dir: &Path, old: i32) -> Played {
        let waited = Instant::now() + Duration::from_secs(20);
        let record = loop {
            match read_host_file(&dir.join("host.json")) {
                Some(record) if record.host_pid != old => break record,
                _ if Instant::now() >= waited => panic!("the relaunch spawned no host"),
                _ => tokio::time::sleep(POLL).await,
            }
        };
        let _ = std::fs::remove_file(dir.join("host.sock"));
        let listener = UnixListener::bind(dir.join("host.sock")).unwrap();
        let (stream, _) = tokio::time::timeout(HOST_WAIT, listener.accept())
            .await
            .expect("ccd connected")
            .unwrap();
        let (read, mut write) = stream.into_split();
        let mut lines = BufReader::new(read).lines();
        assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 0 }));
        say(
            &mut write,
            serde_json::json!({"type": "state", "seq": 1, "pending": []}),
        )
        .await;
        assert_eq!(
            next(&mut lines).await,
            Some(ToHost::Ack { seq: 1 }),
            "the relaunched host's first message is committed: the run's cursor went back to 0"
        );
        let start = next(&mut lines)
            .await
            .expect("ccd sent the relaunch's start");
        Played {
            uid: dir.file_name().unwrap().to_str().unwrap().to_string(),
            dir: dir.to_path_buf(),
            lines,
            write,
            record,
            start,
        }
    }

    /// The run's stored `session_end` payloads, oldest first.
    fn ends(rig: &Rig, uid: &str) -> Vec<serde_json::Value> {
        stored(rig, uid)
            .into_iter()
            .filter(|event| event["kind"] == "session_end")
            .map(|event| event["payload"].clone())
            .collect()
    }

    /// **Decision 210 G1 (i), G2, G4, G5: a run whose claude ended on its own is relaunched by
    /// the person's next message.** Its host's `exited` ends it with the reason, so the fleet
    /// says `relaunchable`. A message then spawns a new host in the run's folder that reads
    /// `start` resuming claude's session, under the send's uuid, with the message as its
    /// prompt and the mode the run was in; its first message is committed (the cursor went back
    /// to 0). Done,
    /// the run is `live`, the send `Sent`, the words filed once with the request id, a retry
    /// `Duplicate`, and the new init says `resume`. Its next end is filed as a second end.
    #[tokio::test]
    async fn a_message_relaunches_a_run_whose_claude_ended_on_its_own() {
        let _env = crate::ProcessEnvRead::take();
        let rig = relaunch_rig();
        let ended = ended_on_its_own(&rig).await;
        let uid = ended.uid.clone();
        let session_id = capture()[2]["session_id"].as_str().unwrap().to_string();
        assert_eq!(
            ends(&rig, &uid),
            [serde_json::json!({"exit_code": 1, "reason": PROCESS_ENDED})]
        );
        let summary_before = summary(&rig.daemon, &uid).await;
        assert!(summary_before.relaunchable);
        let mode_before = summary_before.permission_mode.map(|fact| fact.value);
        let old = pid_in(&ended.dir, "stub.pid");
        let (sent, mut played) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-again", "carry on"),
            async {
                let mut played = play_relaunched(&ended.dir, old).await;
                let ToHost::Start {
                    uuid,
                    options,
                    prompt,
                } = played.start.clone()
                else {
                    panic!("not a start: {:?}", played.start);
                };
                assert_eq!(uuid, send_uuid(&uid, "r-again"));
                assert_eq!(prompt, "carry on");
                assert_eq!(options.resume.as_deref(), Some(session_id.as_str()));
                assert_eq!(
                    options.permission_mode, mode_before,
                    "a new claude starts in the mode the run was in"
                );
                say(
                    &mut played.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                                       "status": "done", "initialize": initialize_answer()}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
                played
            }
        );
        assert_eq!(
            sent,
            SendTextResult::Sent {
                matched: "carry on".into()
            }
        );
        assert_eq!(kept(&rig, &uid).0, "live");
        assert!(!summary(&rig.daemon, &uid).await.relaunchable);
        assert_eq!(words(&rig, &uid), ["fix the tests", "carry on"]);
        assert!(matches!(
            send_as_app(&rig.daemon, &uid, "r-again", "carry on").await,
            SendTextResult::Duplicate { .. }
        ));
        // The resumed claude's own init, which names its session afresh.
        let mut resumed = init_in(&rig.root);
        resumed["uuid"] = "9d1f0000-0000-4000-8000-0000000002a1".into();
        sdk(&mut played.write, 3, resumed).await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        let starts: Vec<serde_json::Value> = stored(&rig, &uid)
            .into_iter()
            .filter(|event| event["kind"] == "session_start")
            .map(|event| event["payload"]["source"].clone())
            .collect();
        assert_eq!(starts, ["startup", "resume"]);
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 4, "signal": "SIGKILL"}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 4 }));
        assert_eq!(
            ends(&rig, &uid).len(),
            2,
            "the relaunched run's end is filed beside the first"
        );
        stop(&played.dir);
    }

    /// **A run End run ended is relaunched by the person's next message, in its session and its mode.** End stops
    /// its claude and files End run's end, and the run reads `relaunchable`. A message then spawns a new host in the
    /// run's folder whose `start` resumes claude's session in the mode the run was in; done, the run is `live`, the
    /// send `Sent` and the words filed.
    #[tokio::test]
    async fn a_message_relaunches_a_run_end_run_ended() {
        let _env = crate::ProcessEnvRead::take();
        let rig = relaunch_rig();
        let mut played = live_run_on(&rig, &rig.root.join("stub-host")).await;
        let uid = played.uid.clone();
        sdk(&mut played.write, 3, init_in(&rig.root)).await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        sdk(
            &mut played.write,
            4,
            serde_json::json!({"type": "system", "subtype": "status", "status": null,
                "permissionMode": "acceptEdits",
                "uuid": "9d1f0000-0000-4000-8000-0000000002b1",
                "session_id": "5f0c1e2a-0000-4000-8000-000000000001"}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 4 }));
        assert_eq!(rig.daemon.stop_run(&uid).await, StopRunResult::Stopping);
        assert!(matches!(
            next(&mut played.lines).await,
            Some(ToHost::Stop { .. })
        ));
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 5, "code": 1}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
        let old = pid_in(&played.dir, "stub.pid");
        stop(&played.dir);
        gone(old).await;
        let Played {
            dir, lines, write, ..
        } = played;
        drop((lines, write));
        until_detached(&rig.daemon, &uid).await;
        assert_eq!(ends(&rig, &uid), [stopped_end()]);
        assert!(summary(&rig.daemon, &uid).await.relaunchable);
        let session_id = capture()[2]["session_id"].as_str().unwrap().to_string();
        let (sent, played) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-after-end", "carry on"),
            async {
                let mut played = play_relaunched(&dir, old).await;
                let ToHost::Start { uuid, options, .. } = played.start.clone() else {
                    panic!("not a start: {:?}", played.start);
                };
                assert_eq!(options.resume.as_deref(), Some(session_id.as_str()));
                assert_eq!(options.permission_mode.as_deref(), Some("acceptEdits"));
                say(
                    &mut played.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                                       "status": "done", "initialize": initialize_answer()}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
                played
            }
        );
        assert_eq!(
            sent,
            SendTextResult::Sent {
                matched: "carry on".into()
            }
        );
        assert_eq!(kept(&rig, &uid).0, "live");
        assert_eq!(words(&rig, &uid), ["fix the tests", "carry on"]);
        stop(&played.dir);
    }

    /// **A relaunching message leaves the commit's lines for the next**: its prompt is the
    /// person's words alone, as its row is, and the message after it, to the live run, carries
    /// the line.
    #[tokio::test]
    async fn a_relaunch_leaves_its_commit_lines_for_the_next_message() {
        let _env = crate::ProcessEnvRead::take();
        let rig = relaunch_rig();
        let ended = ended_on_its_own(&rig).await;
        let uid = ended.uid.clone();
        rig.daemon
            .ingest(PendingEvent::new(
                &SessionKey::new(&uid, &uid),
                EventKind::Notification,
                serde_json::json!({"notification_type": "committed", "oid": "fffffff111",
                                   "files": 3, "message": "m"}),
                Source::Daemon,
            ))
            .await
            .unwrap();
        let old = pid_in(&ended.dir, "stub.pid");
        let (sent, mut played) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-again", "carry on"),
            async {
                let mut played = play_relaunched(&ended.dir, old).await;
                let ToHost::Start { uuid, prompt, .. } = played.start.clone() else {
                    panic!("not a start: {:?}", played.start);
                };
                assert_eq!(prompt, "carry on", "a relaunch's prompt is the words alone");
                say(
                    &mut played.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                                       "status": "done", "initialize": initialize_answer()}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
                played
            }
        );
        assert!(matches!(sent, SendTextResult::Sent { .. }), "{sent:?}");
        let (_, (_, text)) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-next", "and then"),
            host_takes(&mut played, 3, "done")
        );
        assert_eq!(text, "You committed 3 files · fffffff\n\nand then");
        stop(&played.dir);
    }

    /// **An Antigravity run relaunched while a Claude Code account is active records no account** (306): its message
    /// relaunches it, and ccd restarts before agy has taken the start; attached again and live, the run records no
    /// account of Claude Code's and is not due to move.
    #[tokio::test]
    async fn an_antigravity_relaunch_across_a_restart_records_no_claude_account() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = rig();
        let (claude, _) = crate::start_session::test_claude(&rig.root);
        let agy = rig.root.join("bin/agy");
        std::fs::write(&agy, "#!/bin/sh\nexit 0\n").unwrap();
        std::fs::set_permissions(&agy, std::fs::Permissions::from_mode(0o755)).unwrap();
        let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
        rig.daemon = daemon_with(
            &rig.root,
            Config {
                claude_bin: Some(claude.display().to_string()),
                agy_bin: Some(agy.display().to_string()),
                agent_host_bin: Some(host.display().to_string()),
                ..Default::default()
            },
        );
        rig.daemon
            .relaunch_from
            .set((rig.root.clone(), Ok(rig.root.join("codeconnect"))))
            .unwrap();
        let (uid, mut played) = antigravity_run(&rig).await;
        let turn = played.start_uuid();
        say(
            &mut played.write,
            serde_json::json!({"type": "acp", "seq": 3, "turn": turn, "message": {"jsonrpc": "2.0",
                "method": "session/update", "params": {"sessionId": "sess-7", "update": {
                "sessionUpdate": "tool_call", "toolCallId": "call_1", "title": "ls",
                "kind": "execute", "status": "in_progress"}}}}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 4, "code": 1}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 4 }));
        let old = pid_in(&played.dir, "stub.pid");
        stop(&played.dir);
        gone(old).await;
        let dir = played.dir.clone();
        drop(played);
        until_detached(&rig.daemon, &uid).await;
        let a = rig.daemon.store.add_account("claude", "A").unwrap();
        assert!(rig.daemon.store.activate_account("claude", &a.id).unwrap());
        let sending = {
            let (daemon, uid) = (Arc::clone(&rig.daemon), uid.clone());
            tokio::spawn(async move { send_as_app(&daemon, &uid, "r-1", "carry on").await })
        };
        let Played {
            lines,
            write,
            start,
            ..
        } = play_relaunched(&dir, old).await;
        drop((lines, write));
        let (restarted, mut lines, mut write) =
            restarted_as(&rig, &dir, relauncher(&rig.root, &claude, &host)).await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 1 }));
        say(
            &mut write,
            serde_json::json!({"type": "state", "seq": 2, "pending": []}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 2 }));
        assert_eq!(
            next(&mut lines).await,
            Some(start.clone()),
            "its start, again"
        );
        let ToHost::Start { uuid, .. } = start else {
            panic!("not a start: {start:?}");
        };
        say(
            &mut write,
            serde_json::json!({"type": "outcome", "seq": 3, "uuid": uuid, "status": "done"}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 3 }));
        sending.abort();
        stop(&dir);
        assert_eq!(
            restarted.store.run_account(&uid).unwrap(),
            restarted.store.active_account("antigravity").unwrap()
        );
        let live = serde_json::to_value(summary(&restarted, &uid).await).unwrap();
        assert_eq!(live.get("switching"), None, "not due to move: {live}");
    }

    /// **A relaunched Antigravity run starts with no context of its old host's**: the old host's turn had an
    /// acknowledged `usage_update` when agy exited; the relaunch, then a ccd restart before the new host sends any
    /// sample, leaves the new host's first turn with no `usage` of its own and files none.
    #[tokio::test]
    async fn a_relaunched_antigravity_run_files_none_of_its_old_hosts_context() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = rig();
        let (claude, _) = crate::start_session::test_claude(&rig.root);
        let agy = rig.root.join("bin/agy");
        std::fs::write(&agy, "#!/bin/sh\nexit 0\n").unwrap();
        std::fs::set_permissions(&agy, std::fs::Permissions::from_mode(0o755)).unwrap();
        let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
        rig.daemon = daemon_with(
            &rig.root,
            Config {
                claude_bin: Some(claude.display().to_string()),
                agy_bin: Some(agy.display().to_string()),
                agent_host_bin: Some(host.display().to_string()),
                ..Default::default()
            },
        );
        rig.daemon
            .relaunch_from
            .set((rig.root.clone(), Ok(rig.root.join("codeconnect"))))
            .unwrap();
        let (uid, mut played) = antigravity_run(&rig).await;
        let turn = played.start_uuid();
        say(
            &mut played.write,
            serde_json::json!({"type": "acp", "seq": 3, "turn": turn, "message": {"jsonrpc": "2.0",
                "method": "session/update", "params": {"sessionId": "sess-7", "update": {
                "sessionUpdate": "usage_update", "used": 9942, "size": 1048576}}}}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 4, "code": 1}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 4 }));
        let old = pid_in(&played.dir, "stub.pid");
        stop(&played.dir);
        gone(old).await;
        let dir = played.dir.clone();
        drop(played);
        until_detached(&rig.daemon, &uid).await;
        let sending = {
            let (daemon, uid) = (Arc::clone(&rig.daemon), uid.clone());
            tokio::spawn(async move { send_as_app(&daemon, &uid, "r-1", "carry on").await })
        };
        let Played {
            lines,
            write,
            start,
            ..
        } = play_relaunched(&dir, old).await;
        drop((lines, write));
        let (_restarted, mut lines, mut write) =
            restarted_as(&rig, &dir, relauncher(&rig.root, &claude, &host)).await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 1 }));
        say(
            &mut write,
            serde_json::json!({"type": "state", "seq": 2, "pending": []}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 2 }));
        assert_eq!(next(&mut lines).await, Some(start.clone()));
        let ToHost::Start { uuid, .. } = start else {
            panic!("not a start: {start:?}");
        };
        say(
            &mut write,
            serde_json::json!({"type": "outcome", "seq": 3, "uuid": uuid, "status": "done"}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 3 }));
        say(
            &mut write,
            serde_json::json!({"type": "acp", "seq": 4, "turn": uuid, "message": {
                "jsonrpc": "2.0", "id": 3, "result": {"stopReason": "end_turn"}}}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 4 }));
        sending.abort();
        stop(&dir);
        let kinds: Vec<_> = stored(&rig, &uid)
            .into_iter()
            .filter(|event| event["source"] == "acp")
            .map(|event| event["kind"].clone())
            .collect();
        assert_eq!(kinds, ["turn_complete"]);
    }

    #[tokio::test]
    async fn a_run_on_a_removed_account_is_still_due_to_move() {
        let _env = crate::ProcessEnvRead::take();
        let rig = rig();
        let a = rig.daemon.store.add_account("antigravity", "A").unwrap();
        let uid = protocol::uid::new().unwrap();
        let now = protocol::time::now_rfc3339();
        let row = crate::store::SessionRow {
            session_uid: uid.clone(),
            session_id: "ag-1".into(),
            cwd: "/tmp".into(),
            claude_session_id: None,
            transcript_path: None,
            lifecycle: Lifecycle::Live,
            created_at: now.clone(),
            updated_at: now,
            agent: AgentKind::ANTIGRAVITY,
            codex_thread_id: None,
        };
        assert_eq!(
            rig.daemon
                .store
                .begin_run(&row, &uid, None, Some((&a.id, &a.slot_id)))
                .unwrap(),
            None
        );
        rig.daemon.store.remove_account(&a.id).unwrap();
        crate::switch::settle(&rig.daemon, &uid, false).await;
        assert_eq!(
            rig.daemon.store.switch_state(&uid).unwrap(),
            Some(Store::SWITCH_WAITING),
            "a run on removed A is due to move"
        );
    }

    /// A run of `agent` on `account`, filed `lifecycle`.
    fn run_on(
        rig: &Rig,
        agent: AgentKind,
        account: &crate::store::Account,
        lifecycle: Lifecycle,
    ) -> String {
        let uid = protocol::uid::new().unwrap();
        let now = protocol::time::now_rfc3339();
        let row = crate::store::SessionRow {
            session_uid: uid.clone(),
            session_id: "run-1".into(),
            cwd: "/tmp".into(),
            claude_session_id: None,
            transcript_path: None,
            lifecycle,
            created_at: now.clone(),
            updated_at: now,
            agent,
            codex_thread_id: None,
        };
        assert_eq!(
            rig.daemon
                .store
                .begin_run(&row, &uid, None, Some((&account.id, &account.slot_id)))
                .unwrap(),
            None
        );
        uid
    }

    /// **A choice for new sessions only leaves a live run where it is** (306, minor 91): a Claude run on A, B chosen for
    /// new sessions only: settled live, as after a restart, the run is not due to move.
    #[tokio::test]
    async fn a_choice_for_new_sessions_only_leaves_a_live_run_where_it_is() {
        let _env = crate::ProcessEnvRead::take();
        let rig = rig();
        let a = rig.daemon.store.add_account("claude", "A").unwrap();
        let b = rig.daemon.store.add_account("claude", "B").unwrap();
        assert!(rig.daemon.store.activate_account("claude", &a.id).unwrap());
        let uid = run_on(&rig, AgentKind::Claude, &a, Lifecycle::Live);
        assert!(rig.daemon.store.select_account("claude", &b.id).unwrap());
        crate::switch::settle(&rig.daemon, &uid, false).await;
        assert_eq!(
            rig.daemon.store.switch_state(&uid).unwrap(),
            None,
            "the run stays on A"
        );
    }

    /// **A click while a run starts leaves it due to move once live** (306): a Claude run starting on A, B clicked:
    /// settled live on A, the run is due to move to B.
    #[tokio::test]
    async fn a_click_while_a_run_starts_leaves_it_due_once_live() {
        let _env = crate::ProcessEnvRead::take();
        let rig = rig();
        let a = rig.daemon.store.add_account("claude", "A").unwrap();
        let b = rig.daemon.store.add_account("claude", "B").unwrap();
        assert!(rig.daemon.store.activate_account("claude", &a.id).unwrap());
        let uid = run_on(&rig, AgentKind::Claude, &a, Lifecycle::Starting);
        assert!(rig.daemon.store.activate_account("claude", &b.id).unwrap());
        assert_eq!(
            rig.daemon.store.switch_state(&uid).unwrap(),
            None,
            "a starting run is not marked"
        );
        rig.daemon
            .store
            .set_lifecycle(&uid, Lifecycle::Live)
            .unwrap();
        crate::switch::settle(&rig.daemon, &uid, false).await;
        assert_eq!(
            rig.daemon.store.switch_state(&uid).unwrap(),
            Some(Store::SWITCH_WAITING),
            "due to move to B"
        );
    }

    /// **A quiet Antigravity run moves with the person's next message** (306, decision 311 v4 for Antigravity; G3): a run
    /// on account A, its turn over, is due once B is chosen; the next message stops it, its end filed typed as a switch
    /// to B, carries its session's files to B's folder, and is the prompt of its relaunch there, resuming agy's same
    /// session; live, it is no longer switching and records B. The frames a device is sent across it are kept as
    /// `switch-antigravity-wire.json`.
    #[tokio::test]
    async fn a_quiet_antigravity_run_moves_with_the_next_message() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = rig();
        let (claude, _) = crate::start_session::test_claude(&rig.root);
        let agy = rig.root.join("bin/agy");
        std::fs::write(&agy, "#!/bin/sh\nexit 0\n").unwrap();
        std::fs::set_permissions(&agy, std::fs::Permissions::from_mode(0o755)).unwrap();
        let host = rig.root.join("stub-host-account");
        std::fs::write(
            &host,
            format!(
                "#!/bin/sh\nprintf '%s\\n' \"${{GEMINI_HOME-unset}}\" >> \"$1/account\"\n\
                 echo $$ > \"$1/stub.pid\"\nprintf '{{\"protocol_version\":{HOST_PROTOCOL_VERSION},\"host_pid\":%s}}' \
                 \"$$\" > \"$1/host.json\"\nexec sleep 20\n"
            ),
        )
        .unwrap();
        std::fs::set_permissions(&host, std::fs::Permissions::from_mode(0o755)).unwrap();
        rig.daemon = daemon_with(
            &rig.root,
            Config {
                claude_bin: Some(claude.display().to_string()),
                agy_bin: Some(agy.display().to_string()),
                agent_host_bin: Some(host.display().to_string()),
                ..Default::default()
            },
        );
        rig.daemon
            .relaunch_from
            .set((rig.root.clone(), Ok(rig.root.join("codeconnect"))))
            .unwrap();
        let a = rig.daemon.store.add_account("antigravity", "A").unwrap();
        let b = rig.daemon.store.add_account("antigravity", "B").unwrap();
        assert!(rig
            .daemon
            .store
            .activate_account("antigravity", &a.id)
            .unwrap());
        rig.account = crate::accounts::AccountEnv::for_account(&rig.root, &a).unwrap();
        let cwd = rig.root.to_str().unwrap().to_string();
        let daemon = Arc::clone(&rig.daemon);
        let (result, mut played) = tokio::join!(
            start(
                &daemon,
                Run {
                    agent: AgentKind::ANTIGRAVITY,
                    claude_path: "/nonexistent/agy",
                    ..run(&rig, "req-agy", &cwd, &host)
                }
            ),
            async {
                let mut played = play_to_start(&rig).await;
                let uuid = played.start_uuid();
                say(
                    &mut played.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid, "status": "done",
                                       "initialize": agy_menus()}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
                played
            }
        );
        let uid = started_uid(&result);
        let turn = played.start_uuid();
        say(
            &mut played.write,
            serde_json::json!({"type": "acp", "seq": 3, "turn": turn, "message": {"jsonrpc": "2.0",
                "method": "session/update", "params": {"sessionId": "sess-7", "update": {
                "sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "Reading."}}}}}),
        )
        .await;
        say(
            &mut played.write,
            serde_json::json!({"type": "acp", "seq": 4, "turn": turn, "message": {
                "jsonrpc": "2.0", "id": 3, "result": {"stopReason": "end_turn"}}}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 4 }));
        let folder = |account: &crate::store::Account| {
            rig.root
                .join("accounts")
                .join("antigravity")
                .join(&account.id)
        };
        let conversation = |account: &crate::store::Account| {
            folder(account).join("antigravity-cli/conversations/sess-7.db")
        };
        std::fs::create_dir_all(conversation(&a).parent().unwrap()).unwrap();
        std::fs::write(conversation(&a), "the conversation").unwrap();

        let (window_over, window) = crate::switch::window::record(&rig.daemon, &uid);
        let told = crate::start_session::answer(
            &rig.daemon,
            0,
            protocol::ws::ClientMessage::ActivateAccount {
                request_id: "choose".into(),
                agent: AgentKind::ANTIGRAVITY,
                account_id: b.id.clone(),
                new_sessions_only: false,
            },
        )
        .await;
        assert!(
            matches!(told, protocol::ws::ServerMessage::Accounts { .. }),
            "{told:?}"
        );
        let due = serde_json::to_value(summary(&rig.daemon, &uid).await).unwrap();
        assert_eq!(
            (due["lifecycle"].as_str(), due["switching"].as_str()),
            (Some("live"), Some("waiting")),
            "{due}"
        );
        let dir = played.dir.clone();
        let (sent, relaunched) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-on-b", "on B now?"),
            async {
                let read = next(&mut played.lines).await;
                assert!(matches!(read, Some(ToHost::Stop { .. })), "{read:?}");
                say(
                    &mut played.write,
                    serde_json::json!({"type": "exited", "seq": 5, "code": 0}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
                let old = pid_in(&dir, "stub.pid");
                stop(&dir);
                gone(old).await;
                drop(played);
                let mut relaunched = play_relaunched(&dir, old).await;
                let ToHost::Start {
                    uuid,
                    options,
                    prompt,
                } = relaunched.start.clone()
                else {
                    panic!("not a start: {:?}", relaunched.start);
                };
                assert_eq!(
                    (options.resume.as_deref(), prompt.as_str()),
                    (Some("sess-7"), "on B now?")
                );
                say(
                    &mut relaunched.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid, "status": "done",
                                       "initialize": agy_menus()}),
                )
                .await;
                assert_eq!(
                    next(&mut relaunched.lines).await,
                    Some(ToHost::Ack { seq: 2 })
                );
                relaunched
            }
        );
        assert!(matches!(sent, SendTextResult::Sent { .. }), "{sent:?}");
        assert_eq!(
            std::fs::read_to_string(conversation(&b)).ok().as_deref(),
            Some("the conversation"),
            "its conversation is on B"
        );
        let after = serde_json::to_value(summary(&rig.daemon, &uid).await).unwrap();
        assert_eq!(
            (after["lifecycle"].as_str(), after.get("switching")),
            (Some("live"), None),
            "{after}"
        );
        assert_eq!(rig.daemon.store.run_account(&uid).unwrap(), Some(b.clone()));
        let folders = std::fs::read_to_string(dir.join("account")).unwrap();
        assert_eq!(
            folders.lines().collect::<Vec<_>>(),
            [folder(&a).to_str().unwrap(), folder(&b).to_str().unwrap()],
            "{folders}"
        );
        let ends: Vec<_> = stored(&rig, &uid)
            .into_iter()
            .filter(|event| event["kind"] == "session_end")
            .map(|event| event["payload"].clone())
            .collect();
        assert_eq!(
            ends.iter()
                .map(|end| end["switched_to"].clone())
                .collect::<Vec<_>>(),
            [serde_json::json!({"account_id": b.id, "label": "B"})],
            "typed"
        );
        tokio::time::sleep(Duration::from_millis(200)).await;
        window_over.send(()).unwrap();
        let frames = window.await.unwrap();
        crate::switch::window::check(&frames, "B", "switch-antigravity-wire.json");
        stop(&relaunched.dir);
    }

    /// **A message moves an Antigravity run onto the active account with its session's own files** (306 #3): a run on
    /// account A whose agy ended, B made active and A then removed (its folder kept, as a run records it), and the
    /// person's next message: the session's files (named by its id in agy's conversations, brain and annotations) are
    /// copied from A's folder into B's, any of them B had cleared first, nothing else in either folder touched and A
    /// keeping its copy; the host is launched with B's folder, resumes the session, and the run records B.
    #[tokio::test]
    async fn a_message_moves_an_antigravity_run_with_its_sessions_files() {
        antigravity_after_removal(false).await;
    }

    #[tokio::test]
    async fn spread_removed_account_antigravity() {
        antigravity_after_removal(true).await;
    }

    async fn antigravity_after_removal(spread: bool) {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = rig();
        let (claude, _) = crate::start_session::test_claude(&rig.root);
        let agy = rig.root.join("bin/agy");
        std::fs::write(&agy, "#!/bin/sh\nexit 0\n").unwrap();
        std::fs::set_permissions(&agy, std::fs::Permissions::from_mode(0o755)).unwrap();
        let host = rig.root.join("stub-host-account");
        std::fs::write(
            &host,
            format!(
                "#!/bin/sh\nprintf '%s\\n' \"${{GEMINI_HOME-unset}}\" >> \"$1/account\"\n\
                 echo $$ > \"$1/stub.pid\"\nprintf '{{\"protocol_version\":{HOST_PROTOCOL_VERSION},\"host_pid\":%s}}' \
                 \"$$\" > \"$1/host.json\"\nexec sleep 20\n"
            ),
        )
        .unwrap();
        std::fs::set_permissions(&host, std::fs::Permissions::from_mode(0o755)).unwrap();
        rig.daemon = daemon_with(
            &rig.root,
            Config {
                claude_bin: Some(claude.display().to_string()),
                agy_bin: Some(agy.display().to_string()),
                agent_host_bin: Some(host.display().to_string()),
                ..Default::default()
            },
        );
        rig.daemon
            .relaunch_from
            .set((rig.root.clone(), Ok(rig.root.join("codeconnect"))))
            .unwrap();
        let a = rig.daemon.store.add_account("antigravity", "A").unwrap();
        let b = rig.daemon.store.add_account("antigravity", "B").unwrap();
        assert!(rig
            .daemon
            .store
            .activate_account("antigravity", &a.id)
            .unwrap());
        let meta = std::fs::metadata(&agy).unwrap();
        let version = format!("{} {:?}", meta.len(), meta.modified().ok());
        crate::start_session::test_account_offer(
            &rig.daemon,
            &rig.root,
            &AgentKind::ANTIGRAVITY,
            &b,
            &version,
            "gemini-4-neon",
        );
        rig.daemon.agents.keep(
            &AgentKind::ANTIGRAVITY,
            None,
            &version,
            crate::start_session::Offer {
                signed_in: Some(false),
                ..Default::default()
            },
        );
        rig.daemon.account_facts.read(&a.id, None);
        rig.account = crate::accounts::AccountEnv::for_account(&rig.root, &a).unwrap();
        let cwd = rig.root.to_str().unwrap().to_string();
        let daemon = Arc::clone(&rig.daemon);
        let (result, mut played) = tokio::join!(
            start(
                &daemon,
                Run {
                    agent: AgentKind::ANTIGRAVITY,
                    claude_path: "/nonexistent/agy",
                    ..run(&rig, "req-agy", &cwd, &host)
                }
            ),
            async {
                let mut played = play_to_start(&rig).await;
                let uuid = played.start_uuid();
                say(
                    &mut played.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid, "status": "done",
                                       "initialize": agy_menus()}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
                played
            }
        );
        let uid = started_uid(&result);
        let turn = played.start_uuid();
        say(
            &mut played.write,
            serde_json::json!({"type": "acp", "seq": 3, "turn": turn, "message": {"jsonrpc": "2.0",
                "method": "session/update", "params": {"sessionId": "sess-7", "update": {
                "sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "Reading."}}}}}),
        )
        .await;
        say(
            &mut played.write,
            serde_json::json!({"type": "acp", "seq": 4, "turn": turn, "message": {
                "jsonrpc": "2.0", "id": 3, "result": {"stopReason": "end_turn"}}}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 4 }));
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 5, "code": 1}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
        let old = pid_in(&played.dir, "stub.pid");
        stop(&played.dir);
        gone(old).await;
        let dir = played.dir.clone();
        drop(played);
        until_detached(&rig.daemon, &uid).await;
        assert_eq!(rig.daemon.store.run_account(&uid).unwrap(), Some(a.clone()));

        let folder = |account: &crate::store::Account| {
            rig.root
                .join("accounts")
                .join("antigravity")
                .join(&account.id)
        };
        let put = |path: PathBuf, text: &str| {
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, text).unwrap();
        };
        let (on_a, on_b) = (
            folder(&a).join("antigravity-cli"),
            folder(&b).join("antigravity-cli"),
        );
        put(on_a.join("conversations/sess-7.db"), "the conversation");
        put(on_a.join("brain/sess-7/plan.md"), "the plan");
        put(on_a.join("annotations/sess-7.pbtxt"), "the notes");
        put(on_a.join("conversations/other.db"), "another session on A");
        put(on_b.join("conversations/sess-7.db-wal"), "stale");
        put(on_b.join("conversations/other.db"), "B's own session");
        assert!(rig
            .daemon
            .store
            .activate_account("antigravity", &b.id)
            .unwrap());
        // A removed as Remove… removes it: its row gone, its folder kept for the run that records it.
        rig.daemon.store.remove_account(&a.id).unwrap();
        if spread {
            rig.daemon
                .store
                .update_placement(&AgentKind::ANTIGRAVITY, None, None, None, Some(true))
                .unwrap();
        }

        let ((), relaunched) = tokio::join!(
            async {
                let sent = send_as_app(&rig.daemon, &uid, "r-on-b", "carry on").await;
                assert!(matches!(sent, SendTextResult::Sent { .. }), "{sent:?}");
            },
            async {
                let mut relaunched = play_relaunched(&dir, old).await;
                let ToHost::Start { uuid, options, .. } = relaunched.start.clone() else {
                    panic!("not a start: {:?}", relaunched.start);
                };
                assert_eq!(options.resume.as_deref(), Some("sess-7"));
                say(
                    &mut relaunched.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid, "status": "done"}),
                )
                .await;
                assert_eq!(
                    next(&mut relaunched.lines).await,
                    Some(ToHost::Ack { seq: 2 })
                );
                relaunched
            }
        );
        let read = |path: PathBuf| std::fs::read_to_string(path).ok();
        assert_eq!(
            [
                read(on_b.join("conversations/sess-7.db")),
                read(on_b.join("brain/sess-7/plan.md")),
                read(on_b.join("annotations/sess-7.pbtxt")),
                read(on_b.join("conversations/sess-7.db-wal")),
                read(on_b.join("conversations/other.db")),
            ],
            [
                Some("the conversation".to_string()),
                Some("the plan".to_string()),
                Some("the notes".to_string()),
                None,
                Some("B's own session".to_string()),
            ],
            "the session's files on B, B's stale one cleared, B's other session untouched"
        );
        assert_eq!(
            read(on_a.join("conversations/sess-7.db")).as_deref(),
            Some("the conversation"),
            "A keeps its copy"
        );
        let folders = std::fs::read_to_string(dir.join("account")).unwrap();
        assert_eq!(
            folders.lines().collect::<Vec<_>>(),
            [folder(&a).to_str().unwrap(), folder(&b).to_str().unwrap()],
            "{folders}"
        );
        assert_eq!(rig.daemon.store.run_account(&uid).unwrap(), Some(b));
        stop(&relaunched.dir);
    }

    /// An Antigravity run on `on` whose agy ended on its own, its host gone but a child the
    /// host started still in its group (ignoring TERM): the run's uid, its folder and that child's pid. Each host the
    /// test's ccd launches records its pid in the folder's `hosts`, for [`end_hosts`].
    async fn antigravity_ended_beside_a_child(
        rig: &mut Rig,
        on: Option<&crate::store::Account>,
    ) -> (String, PathBuf, i32) {
        let (claude, _) = crate::start_session::test_claude(&rig.root);
        let agy = rig.root.join("bin/agy");
        std::fs::write(&agy, "#!/bin/sh\nexit 0\n").unwrap();
        std::fs::set_permissions(&agy, std::fs::Permissions::from_mode(0o755)).unwrap();
        let host = rig.root.join("stub-host-recorded");
        std::fs::write(
            &host,
            format!(
                "#!/bin/sh\necho $$ > \"$1/stub.pid\"\necho $$ >> \"$1/hosts\"\n(trap '' TERM; exec sleep 60) &\n\
                 echo $! > \"$1/child.pid\"\nprintf '{{\"protocol_version\":{HOST_PROTOCOL_VERSION},\"host_pid\":%s}}' \
                 \"$$\" > \"$1/host.json\"\nexec sleep 20\n"
            ),
        )
        .unwrap();
        std::fs::set_permissions(&host, std::fs::Permissions::from_mode(0o755)).unwrap();
        rig.daemon = daemon_with(
            &rig.root,
            Config {
                claude_bin: Some(claude.display().to_string()),
                agy_bin: Some(agy.display().to_string()),
                agent_host_bin: Some(host.display().to_string()),
                ..Default::default()
            },
        );
        rig.daemon
            .relaunch_from
            .set((rig.root.clone(), Ok(rig.root.join("codeconnect"))))
            .unwrap();
        let row = on
            .cloned()
            .unwrap_or_else(|| rig.daemon.store.fixture_account("antigravity"));
        rig.account = crate::accounts::AccountEnv::for_account(&rig.root, &row).unwrap();
        let cwd = rig.root.to_str().unwrap().to_string();
        let daemon = Arc::clone(&rig.daemon);
        let (result, mut played) = tokio::join!(
            start(
                &daemon,
                Run {
                    agent: AgentKind::ANTIGRAVITY,
                    claude_path: "/nonexistent/agy",
                    ..run(rig, "req-agy", &cwd, &host)
                }
            ),
            async {
                let mut played = play_to_start(rig).await;
                let uuid = played.start_uuid();
                say(
                    &mut played.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid, "status": "done",
                                       "initialize": agy_menus()}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
                played
            }
        );
        let uid = started_uid(&result);
        let turn = played.start_uuid();
        say(
            &mut played.write,
            serde_json::json!({"type": "acp", "seq": 3, "turn": turn, "message": {"jsonrpc": "2.0",
                "method": "session/update", "params": {"sessionId": "sess-7", "update": {
                "sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "Reading."}}}}}),
        )
        .await;
        say(
            &mut played.write,
            serde_json::json!({"type": "acp", "seq": 4, "turn": turn, "message": {
                "jsonrpc": "2.0", "id": 3, "result": {"stopReason": "end_turn"}}}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 4 }));
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 5, "code": 1}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
        let child = pid_in(&played.dir, "child.pid");
        let old = pid_in(&played.dir, "stub.pid");
        let dir = played.dir.clone();
        stop(&dir);
        gone(old).await;
        drop(played);
        until_detached(&rig.daemon, &uid).await;
        (uid, dir, child)
    }

    /// Ends everything in the process group of each host [`antigravity_ended_beside_a_child`]'s ccd launched in `dir`,
    /// whose children ignore TERM.
    async fn end_hosts(dir: &Path) {
        let hosts = std::fs::read_to_string(dir.join("hosts")).unwrap();
        for host in hosts.lines().map(|pid| pid.parse::<i32>().unwrap()) {
            // SAFETY: killpg(2) of the group a stand-in host leads, by the pid it recorded.
            unsafe { libc::killpg(host, libc::SIGKILL) };
        }
    }

    /// **A message relaunches an Antigravity run beside what its agy left running** (306 #3, as 80334c93 for Claude):
    /// its agy ended on its own, a child of its host still in the old group, and the run going on in the same home;
    /// the message relaunches it, and the child keeps running.
    #[tokio::test]
    async fn a_message_relaunches_an_antigravity_run_beside_what_it_left_running() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = rig();
        let (uid, dir, child) = antigravity_ended_beside_a_child(&mut rig, None).await;
        let old = pid_in(&dir, "stub.pid");
        let (sent, relaunched) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-on", "carry on"),
            async {
                let mut relaunched = play_relaunched(&dir, old).await;
                let uuid = relaunched.start_uuid();
                say(
                    &mut relaunched.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid, "status": "done"}),
                )
                .await;
                assert_eq!(
                    next(&mut relaunched.lines).await,
                    Some(ToHost::Ack { seq: 2 })
                );
                relaunched
            }
        );
        let running = unsafe { libc::kill(child, 0) } == 0;
        let second = pid_in(&relaunched.dir, "child.pid");
        end_hosts(&dir).await;
        gone(child).await;
        gone(second).await;
        assert!(matches!(sent, SendTextResult::Sent { .. }), "{sent:?}");
        assert!(running, "what the old agy left keeps running");
    }

    /// **A move is refused while what its agy left still runs** (306 #3): the run is on A and B is active, so its
    /// session's files are copied to B's home; with a child of its old host still in the group, which may still write
    /// them, the message is refused as still ending and the run stays ended, nothing started.
    #[tokio::test]
    async fn a_move_of_an_antigravity_run_waits_for_what_it_left_running() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = rig();
        let a = rig.daemon.store.add_account("antigravity", "A").unwrap();
        let (uid, dir, child) = antigravity_ended_beside_a_child(&mut rig, Some(&a)).await;
        let b = rig.daemon.store.add_account("antigravity", "B").unwrap();
        assert!(rig
            .daemon
            .store
            .activate_account("antigravity", &b.id)
            .unwrap());
        let sent = send_as_app(&rig.daemon, &uid, "r-move", "carry on").await;
        end_hosts(&dir).await;
        gone(child).await;
        assert_eq!(
            sent,
            SendTextResult::Refused {
                reason: STILL_ENDING.to_string()
            }
        );
        assert_eq!(kept(&rig, &uid).0, "exited", "nothing started");
    }

    /// **An Antigravity run whose agy ended on its own is relaunched by the person's next
    /// message**, as a Claude run is: the ACP session its lines named is kept as the run's
    /// session, and the new host's `start` names the agent, the agy a start finds (config
    /// `agy_bin`) and that session to resume, with the message as its prompt. The session is
    /// never offered to the apps as Claude Code's (no `claude_session_id`, which they resume
    /// with `claude --resume`). It goes on with the model, effort and mode it ended with, agy's own mode
    /// included. The relaunched host numbers its lines from 1 again, and its
    /// reply and its turn's end are filed beside the first host's, not taken for them.
    #[tokio::test]
    async fn a_message_relaunches_an_antigravity_run_resuming_its_session() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = rig();
        let (claude, _) = crate::start_session::test_claude(&rig.root);
        let agy = rig.root.join("bin/agy");
        std::fs::write(&agy, "#!/bin/sh\nexit 0\n").unwrap();
        std::fs::set_permissions(&agy, std::fs::Permissions::from_mode(0o755)).unwrap();
        let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
        rig.daemon = daemon_with(
            &rig.root,
            Config {
                claude_bin: Some(claude.display().to_string()),
                agy_bin: Some(agy.display().to_string()),
                agent_host_bin: Some(host.display().to_string()),
                ..Default::default()
            },
        );
        rig.daemon
            .relaunch_from
            .set((rig.root.clone(), Ok(rig.root.join("codeconnect"))))
            .unwrap();
        let (uid, mut played) = antigravity_run(&rig).await;
        let turn = played.start_uuid();
        say(
            &mut played.write,
            serde_json::json!({"type": "acp", "seq": 3, "turn": turn, "message": {"jsonrpc": "2.0",
                "method": "session/update", "params": {"sessionId": "sess-7", "update": {
                "sessionUpdate": "tool_call", "toolCallId": "call_1", "title": "ls",
                "kind": "execute", "status": "in_progress"}}}}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        // The settings the run ends with, agy's mode one Claude has none of: Auto, which asks only about what its review
        // leaves open, and which the relaunch keeps.
        let mut settings = agy_settings(4, "gemini-3.8-flash", "low", "auto");
        settings["turn"] = turn.clone().into();
        say(&mut played.write, settings).await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 4 }));
        say(
            &mut played.write,
            serde_json::json!({"type": "acp", "seq": 5, "turn": turn, "message": {
                "jsonrpc": "2.0", "id": 3, "result": {"stopReason": "end_turn"}}}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 6, "code": 1}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 6 }));
        let old = pid_in(&played.dir, "stub.pid");
        stop(&played.dir);
        gone(old).await;
        // The dead host's socket closes, as the kernel closes it.
        let dir = played.dir.clone();
        drop(played);
        until_detached(&rig.daemon, &uid).await;
        let ended = summary(&rig.daemon, &uid).await;
        assert!(ended.relaunchable);
        assert_eq!(
            ended.claude_session_id, None,
            "an ACP session is not Claude Code's"
        );
        let (sent, mut relaunched) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-again", "carry on"),
            async {
                let mut relaunched = play_relaunched(&dir, old).await;
                let ToHost::Start {
                    uuid,
                    options,
                    prompt,
                } = relaunched.start.clone()
                else {
                    panic!("not a start: {:?}", relaunched.start);
                };
                assert_eq!(options.agent, AgentKind::ANTIGRAVITY);
                assert_eq!(options.claude_path, agy.display().to_string());
                assert_eq!(options.resume.as_deref(), Some("sess-7"));
                assert_eq!(
                    (
                        options.model.as_deref(),
                        options.effort.as_deref(),
                        options.permission_mode.as_deref()
                    ),
                    (Some("gemini-3.8-flash"), Some("low"), Some("auto")),
                    "the run goes on with the settings it ended with"
                );
                assert_eq!(prompt, "carry on");
                say(
                    &mut relaunched.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid, "status": "done"}),
                )
                .await;
                assert_eq!(
                    next(&mut relaunched.lines).await,
                    Some(ToHost::Ack { seq: 2 })
                );
                relaunched
            }
        );
        assert_eq!(
            sent,
            SendTextResult::Sent {
                matched: "carry on".into()
            }
        );
        assert_eq!(kept(&rig, &uid).0, "live");
        let again = send_uuid(&uid, "r-again");
        say(
            &mut relaunched.write,
            serde_json::json!({"type": "acp", "seq": 3, "turn": again, "message": {"jsonrpc": "2.0",
                "method": "session/update", "params": {"sessionId": "sess-7", "update": {
                "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Back."}}}}}),
        )
        .await;
        say(
            &mut relaunched.write,
            serde_json::json!({"type": "acp", "seq": 4, "turn": again, "message": {
                "jsonrpc": "2.0", "id": 3, "result": {"stopReason": "end_turn"}}}),
        )
        .await;
        assert_eq!(
            next(&mut relaunched.lines).await,
            Some(ToHost::Ack { seq: 3 })
        );
        assert_eq!(
            next(&mut relaunched.lines).await,
            Some(ToHost::Ack { seq: 4 })
        );
        let events = stored(&rig, &uid);
        assert!(
            events.iter().any(
                |event| event["kind"] == "agent_message" && event["payload"]["text"] == "Back."
            ),
            "the relaunched run's reply is filed"
        );
        assert_eq!(
            events
                .iter()
                .filter(|event| event["kind"] == "turn_complete")
                .count(),
            2,
            "both hosts' turn ends are filed"
        );
        stop(&relaunched.dir);
    }

    /// **An Antigravity run End run ended is relaunched by the person's next message**, as a Claude run is: its new
    /// host's `start` resumes the ACP session its lines named, in the mode the run was in.
    #[tokio::test]
    async fn a_message_relaunches_an_antigravity_run_end_run_ended() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = rig();
        let (claude, _) = crate::start_session::test_claude(&rig.root);
        let agy = rig.root.join("bin/agy");
        std::fs::write(&agy, "#!/bin/sh\nexit 0\n").unwrap();
        std::fs::set_permissions(&agy, std::fs::Permissions::from_mode(0o755)).unwrap();
        let host = stub_host(&rig, HOST_PROTOCOL_VERSION, None);
        rig.daemon = daemon_with(
            &rig.root,
            Config {
                claude_bin: Some(claude.display().to_string()),
                agy_bin: Some(agy.display().to_string()),
                agent_host_bin: Some(host.display().to_string()),
                ..Default::default()
            },
        );
        rig.daemon
            .relaunch_from
            .set((rig.root.clone(), Ok(rig.root.join("codeconnect"))))
            .unwrap();
        let (uid, mut played) = antigravity_run(&rig).await;
        let turn = played.start_uuid();
        say(
            &mut played.write,
            serde_json::json!({"type": "acp", "seq": 3, "turn": turn, "message": {"jsonrpc": "2.0",
                "method": "session/update", "params": {"sessionId": "sess-7", "update": {
                "sessionUpdate": "tool_call", "toolCallId": "call_1", "title": "ls",
                "kind": "execute", "status": "in_progress"}}}}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        let mut settings = agy_settings(4, "gemini-3.8-flash", "low", "auto");
        settings["turn"] = turn.clone().into();
        say(&mut played.write, settings).await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 4 }));
        let mode = summary(&rig.daemon, &uid)
            .await
            .permission_mode
            .map(|fact| fact.value);
        assert_eq!(mode.as_deref(), Some("auto"));
        assert_eq!(rig.daemon.stop_run(&uid).await, StopRunResult::Stopping);
        assert!(matches!(
            next(&mut played.lines).await,
            Some(ToHost::Stop { .. })
        ));
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 5, "code": 1}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
        let old = pid_in(&played.dir, "stub.pid");
        stop(&played.dir);
        gone(old).await;
        let dir = played.dir.clone();
        drop(played);
        until_detached(&rig.daemon, &uid).await;
        assert_eq!(ends(&rig, &uid), [stopped_end()]);
        assert!(summary(&rig.daemon, &uid).await.relaunchable);
        let (sent, relaunched) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-after-end", "carry on"),
            async {
                let mut relaunched = play_relaunched(&dir, old).await;
                let ToHost::Start { uuid, options, .. } = relaunched.start.clone() else {
                    panic!("not a start: {:?}", relaunched.start);
                };
                assert_eq!(options.agent, AgentKind::ANTIGRAVITY);
                assert_eq!(options.resume.as_deref(), Some("sess-7"));
                assert_eq!(options.permission_mode, mode);
                say(
                    &mut relaunched.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid, "status": "done"}),
                )
                .await;
                assert_eq!(
                    next(&mut relaunched.lines).await,
                    Some(ToHost::Ack { seq: 2 })
                );
                relaunched
            }
        );
        assert_eq!(
            sent,
            SendTextResult::Sent {
                matched: "carry on".into()
            }
        );
        assert_eq!(kept(&rig, &uid).0, "live");
        stop(&relaunched.dir);
    }

    /// **A relaunch goes on at the effort the run ended with.** A run ends at High: ended, its summary says High; a
    /// message relaunches it with `effort: high` in the start, and once claude has taken the start the live run says
    /// High; when that process ends it is still High, after a restart too. A run that ended naming no effort is
    /// relaunched with none (claude's default), and says none.
    #[tokio::test]
    async fn a_relaunch_goes_on_at_the_effort_the_run_ended_with() {
        let _env = crate::ProcessEnvRead::take();
        let effort =
            |summary: protocol::event::SessionSummary| summary.effort.map(|fact| fact.value);
        let ended = |rig: &Rig, uid: String| {
            let daemon = Arc::clone(&rig.daemon);
            async move {
                for _ in 0..200 {
                    let now = summary(&daemon, &uid).await;
                    if now.lifecycle != Lifecycle::Live {
                        return now;
                    }
                    tokio::time::sleep(POLL).await;
                }
                panic!("the run did not end");
            }
        };
        // Ends the live run `played` on its host's `exited` at `seq`; the host's pid.
        async fn exit(played: &mut Played, seq: u64) -> i32 {
            say(
                &mut played.write,
                serde_json::json!({"type": "exited", "seq": seq, "code": 1}),
            )
            .await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq }));
            let pid = pid_in(&played.dir, "stub.pid");
            stop(&played.dir);
            gone(pid).await;
            pid
        }
        // Relaunches the run by a message; the start's effort, and the new host's side once claude has taken it.
        async fn relaunch(
            rig: &Rig,
            uid: &str,
            request: &str,
            dir: &Path,
            old: i32,
        ) -> (Option<String>, Played) {
            let (_, relaunched) =
                tokio::join!(send_as_app(&rig.daemon, uid, request, "carry on"), async {
                    let mut played = play_relaunched(dir, old).await;
                    let ToHost::Start { uuid, options, .. } = played.start.clone() else {
                        panic!("not a start: {:?}", played.start);
                    };
                    say(
                        &mut played.write,
                        serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                                       "status": "done", "initialize": initialize_answer()}),
                    )
                    .await;
                    assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
                    (options.effort, played)
                });
            relaunched
        }

        let rig = relaunch_rig();
        let mut played = live_run_on(&rig, &rig.root.join("stub-host")).await;
        let uid = played.uid.clone();
        sdk(&mut played.write, 3, init_in(&rig.root)).await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        tokio::join!(
            rig.daemon.set_setting(&uid, set_model(None, Some("high"))),
            host_answers_setting(&mut played, 4, "done", None)
        );
        let old = exit(&mut played, 5).await;
        assert_eq!(
            effort(ended(&rig, uid.clone()).await).as_deref(),
            Some("high"),
            "ended at High"
        );
        let (started_at, mut played) =
            relaunch(&rig, &uid, "r-again", &played.dir.clone(), old).await;
        assert_eq!(
            started_at.as_deref(),
            Some("high"),
            "the relaunch's start gives claude High"
        );
        assert_eq!(summary(&rig.daemon, &uid).await.lifecycle, Lifecycle::Live);
        assert_eq!(
            effort(summary(&rig.daemon, &uid).await).as_deref(),
            Some("high"),
            "live again at High"
        );
        exit(&mut played, 3).await;
        assert_eq!(
            effort(ended(&rig, uid.clone()).await).as_deref(),
            Some("high"),
            "and ended at High"
        );
        let restarted = daemon_on(&rig.root);
        restarted.recover().await;
        assert_eq!(
            effort(summary(&restarted, &uid).await).as_deref(),
            Some("high"),
            "read back after a restart"
        );

        let rig = relaunch_rig();
        let gone_by = ended_on_its_own(&rig).await;
        assert_eq!(
            effort(ended(&rig, gone_by.uid.clone()).await),
            None,
            "it named no effort"
        );
        let old = pid_in(&gone_by.dir, "stub.pid");
        let (started_at, played) = relaunch(&rig, &gone_by.uid, "r-plain", &gone_by.dir, old).await;
        assert_eq!(
            started_at, None,
            "an end that named none relaunches at claude's default"
        );
        assert_eq!(effort(summary(&rig.daemon, &gone_by.uid).await), None);
        stop(&played.dir);
    }

    /// **A relaunched run goes on the active account** (306 Slice E): a run starts on account A, B is made active, ccd
    /// is opened again, and a message relaunches the run: its host is launched with B's sign-in folder, resumes
    /// claude's same session, and the run records B.
    #[tokio::test]
    async fn a_relaunched_run_goes_on_the_active_account() {
        claude_account_relaunch(AccountRelaunch::Active).await;
    }

    #[tokio::test]
    async fn spread_removed_account_claude_resume() {
        claude_account_relaunch(AccountRelaunch::Resume).await;
    }

    #[tokio::test]
    async fn spread_removed_account_rewind() {
        claude_account_relaunch(AccountRelaunch::Rewind).await;
    }

    #[derive(PartialEq)]
    enum AccountRelaunch {
        Active,
        Resume,
        Rewind,
    }

    async fn claude_account_relaunch(path: AccountRelaunch) {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let host = rig.root.join("stub-host");
        std::fs::write(
            &host,
            format!(
                "#!/bin/sh\nprintf '%s\\n' \"${{CLAUDE_SECURESTORAGE_CONFIG_DIR-unset}}\" >> \"$1/account\"\n\
                 echo $$ > \"$1/stub.pid\"\nprintf '{{\"protocol_version\":{HOST_PROTOCOL_VERSION},\"host_pid\":%s}}' \
                 \"$$\" > \"$1/host.json\"\nexec sleep 20\n"
            ),
        )
        .unwrap();
        let a = rig.daemon.store.add_account("claude", "A").unwrap();
        let b = rig.daemon.store.add_account("claude", "B").unwrap();
        assert!(rig.daemon.store.activate_account("claude", &a.id).unwrap());
        let on_a = crate::accounts::AccountEnv::for_account(&rig.root, &a)
            .unwrap()
            .unwrap();
        let folder_of_a = on_a
            .argv()
            .last()
            .unwrap()
            .to_str()
            .unwrap()
            .split_once('=')
            .unwrap()
            .1
            .to_string();
        rig.account = Some(on_a);
        let folder_of_b = crate::accounts::AccountEnv::for_account(&rig.root, &b)
            .unwrap()
            .unwrap()
            .argv()
            .last()
            .unwrap()
            .to_str()
            .unwrap()
            .split_once('=')
            .unwrap()
            .1
            .to_string();

        let ended = ended_on_its_own(&rig).await;
        let uid = ended.uid.clone();
        assert_eq!(
            rig.daemon.store.run_account(&uid).unwrap(),
            Some(a.clone()),
            "the run records A"
        );
        let session_id = capture()[2]["session_id"].as_str().unwrap().to_string();

        assert!(rig.daemon.store.activate_account("claude", &b.id).unwrap());
        let claude = rig.root.join("bin").join("claude");
        rig.daemon = relauncher(&rig.root, &claude, &host);
        if path != AccountRelaunch::Active {
            rig.daemon.store.remove_account(&a.id).unwrap();

            crate::start_session::test_account_offer(
                &rig.daemon,
                &rig.root,
                &AgentKind::Claude,
                &b,
                "2.1.268",
                "claude-opus-5-5",
            );

            rig.daemon
                .store
                .update_placement(&AgentKind::Claude, None, None, None, Some(true))
                .unwrap();
        }
        let old = pid_in(&ended.dir, "stub.pid");
        let ((), played) = tokio::join!(
            async {
                if path == AccountRelaunch::Rewind {
                    relaunch_for_rewind(
                        &rig.daemon,
                        &uid,
                        RewindLaunchSpec {
                            start_uuid: "rewind:removed".into(),
                            resume: Some(session_id.clone()),
                            resume_session_at: Some("before-cut".into()),
                            fork_session: true,
                        },
                        Instant::now() + Duration::from_secs(10),
                    )
                    .await
                    .unwrap();
                } else {
                    let sent = send_as_app(&rig.daemon, &uid, "r-on-b", "on B now?").await;
                    assert!(matches!(sent, SendTextResult::Sent { .. }), "{sent:?}");
                }
            },
            async {
                let mut played = play_relaunched(&ended.dir, old).await;
                let ToHost::Start { uuid, options, .. } = played.start.clone() else {
                    panic!("not a start: {:?}", played.start);
                };
                assert_eq!(
                    options.resume.as_deref(),
                    Some(session_id.as_str()),
                    "the same session, resumed"
                );
                if path == AccountRelaunch::Rewind {
                    assert_eq!(options.resume_session_at.as_deref(), Some("before-cut"));
                    assert!(options.fork_session);
                }
                say(
                    &mut played.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                                   "status": "done", "initialize": initialize_answer()}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
                played
            }
        );
        let folders = std::fs::read_to_string(ended.dir.join("account")).unwrap();
        assert_eq!(
            folders.lines().collect::<Vec<_>>(),
            [folder_of_a.as_str(), folder_of_b.as_str()],
            "{folders}"
        );
        assert_eq!(
            rig.daemon.store.run_account(&uid).unwrap(),
            Some(b),
            "the run records B"
        );
        stop(&played.dir);
    }

    /// The person chooses another Claude account.
    async fn choose(daemon: &Arc<Daemon>, account: &crate::store::Account) {
        let told = crate::start_session::answer(
            daemon,
            0,
            protocol::ws::ClientMessage::ActivateAccount {
                request_id: "choose".into(),
                agent: AgentKind::Claude,
                account_id: account.id.clone(),
                new_sessions_only: false,
            },
        )
        .await;
        assert!(
            matches!(told, protocol::ws::ServerMessage::Accounts { .. }),
            "{told:?}"
        );
    }

    /// A rig with accounts A and B, A active and the rig's runs started on it; B.
    fn on_a_with_b(rig: &mut Rig) -> crate::store::Account {
        let a = rig.daemon.store.add_account("claude", "A").unwrap();
        let b = rig.daemon.store.add_account("claude", "B").unwrap();
        assert!(rig.daemon.store.activate_account("claude", &a.id).unwrap());
        rig.account = crate::accounts::AccountEnv::for_account(&rig.root, &a).unwrap();
        b
    }

    /// A run on A whose one turn has completed (its init, message 3; its result, 4), B kept: certainly quiet.
    async fn quiet_on_a(rig: &mut Rig) -> (Played, crate::store::Account) {
        let b = on_a_with_b(rig);
        let mut played = live_run(rig).await;
        sdk(&mut played.write, 3, init_in(&rig.root)).await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        turn_ends(&mut played, 4).await;
        (played, b)
    }

    /// The run's old host is stopped by the move of the person's message: it reads the stop, reports claude's exit as
    /// message `seq` and is gone, its socket closed; then the relaunched host's start is answered with `answer` (its
    /// status and what goes with it). What the start gave claude, its prompt, and the new host's side.
    async fn moved_then_started(
        mut played: Played,
        seq: u64,
        answer: serde_json::Value,
    ) -> (protocol::host::StartOptions, String, Played) {
        let read = next(&mut played.lines).await;
        assert!(
            matches!(read, Some(ToHost::Stop { .. })),
            "the message moves the run: {read:?}"
        );
        ended_then_started(played, seq, answer).await
    }

    /// [`moved_then_started`] from the old host's stop on: its exit as message `seq`, then the relaunched host.
    async fn ended_then_started(
        mut played: Played,
        seq: u64,
        answer: serde_json::Value,
    ) -> (protocol::host::StartOptions, String, Played) {
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": seq, "code": 0}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq }));
        let old = pid_in(&played.dir, "stub.pid");
        stop(&played.dir);
        gone(old).await;
        let Played {
            dir, lines, write, ..
        } = played;
        drop((lines, write));
        let mut relaunched = play_relaunched(&dir, old).await;
        let ToHost::Start {
            uuid,
            options,
            prompt,
        } = relaunched.start.clone()
        else {
            panic!("not a start: {:?}", relaunched.start);
        };
        let mut outcome = serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid});
        outcome
            .as_object_mut()
            .unwrap()
            .extend(answer.as_object().unwrap().clone());
        say(&mut relaunched.write, outcome).await;
        assert_eq!(
            next(&mut relaunched.lines).await,
            Some(ToHost::Ack { seq: 2 })
        );
        (options, prompt, relaunched)
    }

    /// A start's outcome `done`, with the initialize answer `initialize`.
    fn done_with(initialize: serde_json::Value) -> serde_json::Value {
        serde_json::json!({"status": "done", "initialize": initialize})
    }

    /// A start's outcome `done`, with the usual initialize answer.
    fn done() -> serde_json::Value {
        done_with(initialize_answer())
    }

    /// The person's message `text` as request `request`, which moves the run: its old host's side as
    /// [`moved_then_started`] plays it. The send's answer, what the start gave claude, its prompt, the new host's side.
    async fn moved_by(
        rig: &Rig,
        played: Played,
        request: &str,
        text: &str,
        seq: u64,
    ) -> (SendTextResult, protocol::host::StartOptions, String, Played) {
        let uid = played.uid.clone();
        let (sent, (options, prompt, relaunched)) = tokio::join!(
            send_as_app(&rig.daemon, &uid, request, text),
            moved_then_started(played, seq, done())
        );
        (sent, options, prompt, relaunched)
    }

    /// **Choosing an account stops nothing** (306, decision 311 v4; gate 1): a run idle on A when B is chosen is sent
    /// nothing, and its summary reads as before, but for its switch, now due.
    #[tokio::test]
    async fn choosing_an_account_stops_nothing() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let (mut played, b) = quiet_on_a(&mut rig).await;
        let uid = played.uid.clone();
        let before = serde_json::to_value(summary(&rig.daemon, &uid).await).unwrap();
        choose(&rig.daemon, &b).await;
        assert!(
            tokio::time::timeout(Duration::from_secs(1), next(&mut played.lines))
                .await
                .is_err(),
            "nothing reaches the host when an account is chosen"
        );
        let mut after = serde_json::to_value(summary(&rig.daemon, &uid).await).unwrap();
        assert_eq!(
            after.as_object_mut().unwrap().remove("switching"),
            Some("waiting".into()),
            "{after}"
        );
        assert_eq!(after, before);
        stop(&played.dir);
    }

    /// **A quiet run moves with the person's next message, reading live and offering its settings throughout** (306,
    /// decision 311 v4; gates 2 and 7): a run on A at High effort in Full Access, its turn over, is due once B
    /// is chosen; the next message stops it, its end filed typed as a switch to B, and is the prompt of its relaunch
    /// on B, filed once, resuming claude's same session at High in Full Access; live, it is no longer
    /// switching and records B. Every listing across it reads live, linked and with its menus.
    #[tokio::test]
    async fn a_quiet_run_moves_with_the_next_message() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let host = rig.root.join("stub-host");
        std::fs::write(
            &host,
            format!(
                "#!/bin/sh\nprintf '%s\\n' \"${{CLAUDE_SECURESTORAGE_CONFIG_DIR-unset}}\" >> \"$1/account\"\n\
                 echo $$ > \"$1/stub.pid\"\nprintf '{{\"protocol_version\":{HOST_PROTOCOL_VERSION},\"host_pid\":%s}}' \
                 \"$$\" > \"$1/host.json\"\nexec sleep 20\n"
            ),
        )
        .unwrap();
        let b = on_a_with_b(&mut rig);
        let a = rig.daemon.store.active_account("claude").unwrap().unwrap();
        let folder = |account: &crate::store::Account| {
            crate::accounts::AccountEnv::for_account(&rig.root, account)
                .unwrap()
                .unwrap()
                .argv()
                .last()
                .unwrap()
                .to_str()
                .unwrap()
                .split_once('=')
                .unwrap()
                .1
                .to_string()
        };
        let mut played = live_run_on(&rig, &host).await;
        let uid = played.uid.clone();
        sdk(&mut played.write, 3, init_in(&rig.root)).await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        let session_id = capture()[2]["session_id"].as_str().unwrap().to_string();
        tokio::join!(
            rig.daemon.set_setting(&uid, set_model(None, Some("high"))),
            host_answers_setting(&mut played, 4, "done", None)
        );
        // The person had put the session in Full Access (decision 308: a switch keeps it).
        sdk(
            &mut played.write,
            5,
            serde_json::json!({"type": "system", "subtype": "status", "status": null,
                "permissionMode": "bypassPermissions",
                "uuid": "9d1f0000-0000-4000-8000-0000000002b1",
                "session_id": "5f0c1e2a-0000-4000-8000-000000000001"}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
        turn_ends(&mut played, 6).await;
        let shown = |summary: protocol::event::SessionSummary| {
            (
                summary.effort.map(|fact| fact.value),
                summary.permission_mode.map(|fact| fact.value),
            )
        };
        let before = shown(summary(&rig.daemon, &uid).await);
        assert_eq!(
            before,
            (
                Some("high".to_string()),
                Some("bypassPermissions".to_string())
            )
        );

        let (window_over, window) = crate::switch::window::record(&rig.daemon, &uid);
        choose(&rig.daemon, &b).await;
        let due = serde_json::to_value(summary(&rig.daemon, &uid).await).unwrap();
        assert_eq!(
            (due["lifecycle"].as_str(), due["switching"].as_str()),
            (Some("live"), Some("waiting")),
            "{due}"
        );
        assert!(due.get("menus").is_some(), "its settings offered: {due}");
        let (sent, options, prompt, relaunched) =
            moved_by(&rig, played, "r-on-b", "on B now?", 7).await;
        assert!(matches!(sent, SendTextResult::Sent { .. }), "{sent:?}");
        assert_eq!(prompt, "on B now?", "the message is the relaunch's prompt");
        assert_eq!(
            (
                options.effort.as_deref(),
                options.permission_mode.as_deref(),
                options.resume.as_deref()
            ),
            (
                Some("high"),
                Some("bypassPermissions"),
                Some(session_id.as_str())
            ),
            "its effort and mode kept, its session resumed"
        );
        assert_eq!(
            words(&rig, &uid)
                .iter()
                .filter(|text| *text == "on B now?")
                .count(),
            1,
            "filed once"
        );
        let after = serde_json::to_value(summary(&rig.daemon, &uid).await).unwrap();
        assert_eq!(
            after["account"],
            serde_json::json!({"id": b.id, "label": "B"}),
            "on B once started there"
        );
        assert_eq!(
            (after["lifecycle"].as_str(), after.get("switching")),
            (Some("live"), None),
            "{after}"
        );
        assert_eq!(shown(summary(&rig.daemon, &uid).await), before);
        assert_eq!(rig.daemon.store.run_account(&uid).unwrap(), Some(b.clone()));
        let folders = std::fs::read_to_string(relaunched.dir.join("account")).unwrap();
        assert_eq!(
            folders.lines().collect::<Vec<_>>(),
            [folder(&a), folder(&b)],
            "{folders}"
        );
        let ends: Vec<_> = stored(&rig, &uid)
            .into_iter()
            .filter(|event| event["kind"] == "session_end")
            .map(|event| event["payload"].clone())
            .collect();
        assert_eq!(ends.len(), 1, "{ends:?}");
        assert_eq!(
            ends[0]["switched_to"],
            serde_json::json!({"account_id": b.id, "label": "B"}),
            "typed"
        );
        tokio::time::sleep(Duration::from_millis(200)).await;
        window_over.send(()).unwrap();
        let mut frames = window.await.unwrap();
        crate::switch::window::check(&frames, "B", "switch-claude-wire.json");
        // The same switch with the accounts listing a device holds after it: the ids the end names, each with an
        // address (made up, held in memory as a read would leave it).
        for account in [&a, &b] {
            rig.daemon.account_facts.read(
                &account.id,
                Some(protocol::ws::AccountFacts {
                    provider_id: None,
                    limits_available: None,
                    email: Some(format!("{}@example.test", account.label.to_lowercase())),
                    plan: Some("max".into()),
                    windows: Vec::new(),
                    read_at: "2026-11-23T03:00:00.000Z".into(),
                }),
            );
        }
        let listing = rig
            .daemon
            .account_facts
            .told(crate::accounts::listing(&rig.daemon.store, None));
        let listing = serde_json::to_value(listing).unwrap();
        assert!(
            listing["accounts"]
                .as_array()
                .unwrap()
                .iter()
                .any(|row| row["id"] == b.id),
            "{listing}"
        );
        frames.push(listing);
        crate::switch::window::keep(&frames, "switch-with-listing-claude-wire.json");
        stop(&relaunched.dir);
    }

    /// **A message to a run not certainly quiet goes on the account it is on, and the run stays due** (306, decision
    /// 311 v4; gate 3, and G2's empty run): its first prompt not yet answered; a turn running; a message sent in its
    /// last turn; a command, subagent or task in its last turn; a prompt scheduled since its process started; a mail
    /// wake outstanding; a card waiting. Each message reaches the A host
    /// as a `say`. The first case then moves at its next message, once its turn is over.
    #[tokio::test]
    async fn a_message_to_a_run_not_certainly_quiet_goes_on_its_account() {
        let _env = crate::ProcessEnvRead::take();
        let tool = |name: &str, input: serde_json::Value| {
            serde_json::json!({"type": "assistant", "message": {"model": "claude-opus-5-5", "content": [
                {"type": "tool_use", "id": format!("toolu_{name}"), "name": name, "input": input}]},
                "session_id": "5f0c1e2a-0000-4000-8000-000000000001", "parent_tool_use_id": null,
                "uuid": format!("9d1f0000-0000-4000-8000-00000000{:04}", name.len())})
        };
        for case in [
            "bash",
            "task",
            "agent",
            "cron",
            "mid-turn send",
            "wake",
            "turn running",
            "card",
            "first prompt",
        ] {
            let mut rig = relaunch_rig();
            let b = on_a_with_b(&mut rig);
            let mut played = live_run(&rig).await;
            let uid = played.uid.clone();
            let mut seq = 3;
            let mut step = || {
                seq += 1;
                seq - 1
            };
            if case != "first prompt" {
                turn_begins(&mut played, step(), "turn-1").await;
            }
            match case {
                "bash" | "task" | "agent" | "cron" => {
                    let name = match case {
                        "bash" => "Bash",
                        "task" => "Task",
                        "agent" => "Agent",
                        _ => "CronCreate",
                    };
                    let at = step();
                    sdk(&mut played.write, at, tool(name, serde_json::json!({}))).await;
                    assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: at }));
                }
                "mid-turn send" => {
                    let at = step();
                    let (sent, _) = tokio::join!(
                        send_as_app(&rig.daemon, &uid, "r-0", "also the docs"),
                        host_takes(&mut played, at, "done")
                    );
                    assert!(matches!(sent, SendTextResult::Sent { .. }), "{sent:?}");
                }
                "card" => {
                    let at = step();
                    host_asks(&mut played, at, "toolu_card", serde_json::json!({})).await;
                }
                _ => {}
            }
            if !matches!(case, "turn running" | "first prompt") {
                let at = step();
                turn_ends(&mut played, at).await;
            }
            if case == "wake" {
                assert_eq!(
                    mail_from_another_run(&rig.daemon, &uid).await,
                    protocol::ipc::MailState::Waiting
                );
                assert_eq!(woken(&mut played.lines).await, crate::mail::nudge());
            }
            choose(&rig.daemon, &b).await;
            let at = step();
            let (sent, (_, text)) = tokio::join!(
                send_as_app(&rig.daemon, &uid, "r-1", "go on"),
                host_takes(&mut played, at, "done")
            );
            assert!(
                matches!(sent, SendTextResult::Sent { .. }),
                "{case}: {sent:?}"
            );
            assert_eq!(text, "go on", "{case}");
            let due = serde_json::to_value(summary(&rig.daemon, &uid).await).unwrap();
            assert_eq!(
                (due["lifecycle"].as_str(), due["switching"].as_str()),
                (Some("live"), Some("waiting")),
                "{case}: still due: {due}"
            );
            if case == "first prompt" {
                // G2: its first turn over, its next message moves it, its session named.
                let at = step();
                sdk(&mut played.write, at, init_in(&rig.root)).await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: at }));
                let at = step();
                turn_ends(&mut played, at).await;
                let at = step();
                let (sent, _, prompt, relaunched) =
                    moved_by(&rig, played, "r-2", "and now?", at).await;
                assert!(matches!(sent, SendTextResult::Sent { .. }), "{sent:?}");
                assert_eq!(prompt, "and now?");
                assert_eq!(rig.daemon.store.run_account(&uid).unwrap(), Some(b));
                stop(&relaunched.dir);
                continue;
            }
            stop(&played.dir);
        }
    }

    /// **A message to a run already on the active account moves nothing, and a command keeps its name when it moves a
    /// run** (306, decision 311 v4; gate 6): B chosen, then A again: the next message reaches the A host as a `say`
    /// and the run is no longer due. A run moved by `/clear` files it as the command it is to claude.
    #[tokio::test]
    async fn the_runs_own_account_moves_nothing_and_a_command_keeps_its_name() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let (mut played, b) = quiet_on_a(&mut rig).await;
        let a = rig.daemon.store.active_account("claude").unwrap().unwrap();
        let uid = played.uid.clone();
        choose(&rig.daemon, &b).await;
        choose(&rig.daemon, &a).await;
        let (sent, (_, text)) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-1", "still on A?"),
            host_takes(&mut played, 5, "done")
        );
        assert!(matches!(sent, SendTextResult::Sent { .. }), "{sent:?}");
        assert_eq!(text, "still on A?");
        let after = serde_json::to_value(summary(&rig.daemon, &uid).await).unwrap();
        assert_eq!(after.get("switching"), None, "{after}");
        assert_eq!(rig.daemon.store.run_account(&uid).unwrap(), Some(a));
        stop(&played.dir);

        let mut rig = relaunch_rig();
        let (played, b) = quiet_on_a(&mut rig).await;
        let uid = played.uid.clone();
        choose(&rig.daemon, &b).await;
        let mut initialize = initialize_answer();
        initialize["commands"] = serde_json::json!([{"name": "compact"}, {"name": "clear"}]);
        let (sent, (_, prompt, relaunched)) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-clear", "/clear"),
            moved_then_started(played, 5, done_with(initialize))
        );
        assert!(matches!(sent, SendTextResult::Sent { .. }), "{sent:?}");
        assert_eq!(prompt, "/clear");
        let rows: Vec<_> = stored(&rig, &uid)
            .into_iter()
            .filter(|event| event["kind"] == "user_message" && event["payload"]["text"] == "/clear")
            .map(|event| event["payload"]["command"].clone())
            .collect();
        assert_eq!(rows, [serde_json::json!("clear")], "its command named");
        stop(&relaunched.dir);
    }

    /// **Two messages at once move a due run once** (306, decision 311 v4; gate 4): a Mac's and an iPhone's message to
    /// a quiet run due to move: the first relaunches it on B, the second reaches the new host as a `say`, each filed
    /// once and in order; mail that arrives while it moves wakes the new host.
    #[tokio::test]
    async fn two_messages_at_once_move_a_due_run_once() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let (played, b) = quiet_on_a(&mut rig).await;
        let uid = played.uid.clone();
        choose(&rig.daemon, &b).await;
        let daemon = Arc::clone(&rig.daemon);
        let (first, second, relaunched) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-mac", "first"),
            async {
                tokio::time::sleep(Duration::from_millis(100)).await;
                send_as_app(&rig.daemon, &uid, "r-iphone", "second").await
            },
            async {
                let mut played = played;
                let read = next(&mut played.lines).await;
                assert!(matches!(read, Some(ToHost::Stop { .. })), "{read:?}");
                assert_eq!(
                    mail_from_another_run(&daemon, &uid).await,
                    protocol::ipc::MailState::Waiting
                );
                let (_, prompt, mut relaunched) = ended_then_started(played, 5, done()).await;
                assert_eq!(prompt, "first", "one relaunch, by the first message");
                let (mut said, mut woke) = (None, false);
                while said.is_none() || !woke {
                    match next(&mut relaunched.lines).await {
                        Some(ToHost::Say { uuid, text }) => {
                            say(
                                &mut relaunched.write,
                                serde_json::json!({"type": "outcome", "seq": 3, "uuid": uuid,
                                                   "status": "done"}),
                            )
                            .await;
                            assert_eq!(
                                next(&mut relaunched.lines).await,
                                Some(ToHost::Ack { seq: 3 })
                            );
                            said = Some(text);
                        }
                        Some(ToHost::Wake { .. }) => woke = true,
                        other => panic!("{other:?}"),
                    }
                }
                assert_eq!(said.as_deref(), Some("second"));
                relaunched
            }
        );
        assert!(matches!(first, SendTextResult::Sent { .. }), "{first:?}");
        assert!(matches!(second, SendTextResult::Sent { .. }), "{second:?}");
        let said: Vec<_> = words(&rig, &uid)
            .into_iter()
            .filter(|text| text == "first" || text == "second")
            .collect();
        assert_eq!(said, ["first", "second"], "each once, in order");
        let ends = stored(&rig, &uid)
            .iter()
            .filter(|event| event["kind"] == "session_end")
            .count();
        assert_eq!(ends, 1, "one move");
        stop(&relaunched.dir);
    }

    /// The states of the run `uid`'s mail.
    fn mail_states(rig: &Rig, uid: &str) -> Vec<String> {
        let conn = rusqlite::Connection::open(rig.root.join("events.db")).unwrap();
        let mut statement = conn
            .prepare("SELECT state FROM mail WHERE session_uid = ?1")
            .unwrap();
        let states = statement
            .query_map([uid], |row| row.get(0))
            .unwrap()
            .map(Result::unwrap)
            .collect();
        states
    }

    /// The mail wake the host reads next, at once or once a turn of messages `seq` and `seq + 1` has ended.
    async fn woken_soon(played: &mut Played, seq: u64) -> String {
        match sent_soon(&mut played.lines).await {
            Some(line) => match serde_json::from_str::<ToHost>(&line) {
                Ok(ToHost::Wake { text, .. }) => text,
                _ => panic!("not a mail wake: {line}"),
            },
            None => {
                turn_begins(played, seq, "turn-2").await;
                turn_ends(played, seq + 1).await;
                woken(&mut played.lines).await
            }
        }
    }

    /// A run on A, B kept, whose turn the person stopped with mail for it waiting: it waits idle with its mail unread
    /// (B11 T9), certainly quiet. Its host's next message is 6.
    async fn stopped_with_mail_on_a(rig: &mut Rig) -> (Played, crate::store::Account) {
        let b = on_a_with_b(rig);
        let mut played = live_run(rig).await;
        let uid = played.uid.clone();
        turn_begins(&mut played, 3, "turn-1").await;
        assert_eq!(
            mail_from_another_run(&rig.daemon, &uid).await,
            protocol::ipc::MailState::Waiting
        );
        let (stopped, _) =
            tokio::join!(stop_as_app(&rig.daemon, &uid, "stop-1", "turn-1"), async {
                let (uuid, _) = host_reads_stop(&mut played).await;
                host_ends_turn(&mut played, 4, &uuid, "aborted_tools", &[]).await;
            });
        assert!(
            matches!(stopped, protocol::ws::InterruptResult::Aborted { .. }),
            "{stopped:?}"
        );
        (played, b)
    }

    /// **A move keeps the run's mail** (306; gate 9): mail waiting for a run when the person's message moves it is
    /// still the run's, and its relaunched process is woken for it.
    #[tokio::test]
    async fn a_move_keeps_the_mail_waiting_for_the_run() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let (played, b) = stopped_with_mail_on_a(&mut rig).await;
        let uid = played.uid.clone();
        choose(&rig.daemon, &b).await;
        assert_eq!(mail_states(&rig, &uid), ["waiting"]);
        let (sent, _, _, mut relaunched) = moved_by(&rig, played, "r-on-b", "go on", 6).await;
        assert!(matches!(sent, SendTextResult::Sent { .. }), "{sent:?}");
        assert_eq!(
            woken_soon(&mut relaunched, 3).await,
            crate::mail::nudge(),
            "the relaunched run is woken for its mail"
        );
        stop(&relaunched.dir);
    }

    /// **A move whose relaunch is refused says why, keeps the run's mail, and its retry moves it** (306 S9): the
    /// person's message moves a quiet run on A to B, whose claude refuses the start: the message is refused, the run
    /// stays ended and relaunchable, reads `failed`, and has a line of its own saying why; the sweep leaves its mail
    /// waiting; the next message's relaunch goes live, the switch over, and is woken for the mail.
    #[tokio::test]
    async fn a_move_whose_relaunch_is_refused_says_why() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let (played, b) = stopped_with_mail_on_a(&mut rig).await;
        let uid = played.uid.clone();
        let (window_over, window) = crate::switch::window::record(&rig.daemon, &uid);
        choose(&rig.daemon, &b).await;
        let (sent, (_, _, refused)) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-on-b", "on B?"),
            moved_then_started(
                played,
                6,
                serde_json::json!({"status": "refused", "detail": "B is signed out"})
            )
        );
        assert!(matches!(sent, SendTextResult::Refused { .. }), "{sent:?}");
        let failed = serde_json::to_value(summary(&rig.daemon, &uid).await).unwrap();
        assert_eq!(
            failed["account"]["label"], "A",
            "it never started on B: {failed}"
        );
        assert_eq!(
            (
                failed["lifecycle"].as_str(),
                failed["switching"].as_str(),
                failed["relaunchable"].as_bool()
            ),
            (Some("exited"), Some("failed"), Some(true)),
            "{failed}"
        );
        let why: Vec<_> = stored(&rig, &uid)
            .into_iter()
            .filter(|event| event["payload"]["notification_type"] == "switch_failed")
            .map(|event| {
                (
                    event["payload"]["message"].clone(),
                    event["payload"]["switched_to"]["label"].clone(),
                )
            })
            .collect();
        assert_eq!(
            why,
            [(
                serde_json::json!(
                    "The session could not be started on the new account. Try again, or choose the account it ran on."
                ),
                serde_json::json!("B")
            )],
            "said, and the account typed"
        );
        let refused_host = pid_in(&refused.dir, "stub.pid");
        stop(&refused.dir);
        gone(refused_host).await;
        let Played {
            dir, lines, write, ..
        } = refused;
        drop((lines, write));
        rig.daemon.sweep_mail_on(None).await;
        let (sent, mut again) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-again", "on B now?"),
            async {
                let mut again = play_relaunched(&dir, refused_host).await;
                let ToHost::Start { uuid, .. } = again.start.clone() else {
                    panic!("not a start: {:?}", again.start);
                };
                say(
                    &mut again.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                               "status": "done", "initialize": initialize_answer()}),
                )
                .await;
                assert_eq!(next(&mut again.lines).await, Some(ToHost::Ack { seq: 2 }));
                again
            }
        );
        assert!(matches!(sent, SendTextResult::Sent { .. }), "{sent:?}");
        let live = serde_json::to_value(summary(&rig.daemon, &uid).await).unwrap();
        assert_eq!(
            (live["lifecycle"].as_str(), live.get("switching")),
            (Some("live"), None),
            "{live}"
        );
        assert_eq!(
            woken_soon(&mut again, 3).await,
            crate::mail::nudge(),
            "the retry is woken for its mail"
        );
        tokio::time::sleep(Duration::from_millis(200)).await;
        window_over.send(()).unwrap();
        let frames = window.await.unwrap();
        let states: Vec<_> = frames
            .iter()
            .filter(|frame| frame["type"] == "sessions")
            .map(|frame| frame["sessions"][0]["switching"].clone())
            .collect();
        assert!(states.contains(&serde_json::json!("failed")), "{states:?}");
        crate::switch::window::keep(&frames, "switch-failed-then-recovered-claude-wire.json");
        stop(&again.dir);
    }

    /// **End run on a run due to move ends it, as End run ends any run** (306): its end is End run's ("Stopped"), it
    /// reads ended with no switch, and it is relaunchable, as any run End run ended.
    #[tokio::test]
    async fn end_run_on_a_due_run_ends_it() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let (mut played, b) = quiet_on_a(&mut rig).await;
        let uid = played.uid.clone();
        let (window_over, window) = crate::switch::window::record(&rig.daemon, &uid);
        choose(&rig.daemon, &b).await;
        assert_eq!(stop_run(&rig.daemon, &uid).await, StopRunResult::Stopping);
        assert!(
            matches!(next(&mut played.lines).await, Some(ToHost::Stop { .. })),
            "End run's stop"
        );
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 5, "code": 0}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
        let ended = serde_json::to_value(summary(&rig.daemon, &uid).await).unwrap();
        assert_eq!(
            (
                ended["lifecycle"].as_str(),
                ended.get("switching"),
                ended["relaunchable"].as_bool().unwrap_or(false)
            ),
            (Some("exited"), None, true),
            "{ended}"
        );
        stop(&played.dir);
        tokio::time::sleep(Duration::from_millis(200)).await;
        window_over.send(()).unwrap();
        let frames = window.await.unwrap();
        let ends: Vec<_> = frames
            .iter()
            .filter(|frame| frame["type"] == "event" && frame["event"]["kind"] == "session_end")
            .map(|frame| frame["event"]["payload"].clone())
            .collect();
        assert_eq!(ends, [stopped_end()], "End files the end End run files");
        assert_eq!(
            ends[0][protocol::event::ENDED_BY],
            protocol::event::ENDED_BY_PERSON,
            "an end the person asked for says so: {ends:?}"
        );
        crate::switch::window::keep(&frames, "switch-then-end-claude-wire.json");
    }

    /// **A run due to move offers its settings, and a change applies to it at once** (306, decision 311 v4): its
    /// summary carries its menus, as any live run's does, and a change goes to its process as to any run's.
    #[tokio::test]
    async fn a_due_run_offers_its_settings_and_takes_a_change() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let (mut played, b) = quiet_on_a(&mut rig).await;
        let uid = played.uid.clone();
        choose(&rig.daemon, &b).await;
        let due = serde_json::to_value(summary(&rig.daemon, &uid).await).unwrap();
        assert_eq!(due["switching"], "waiting", "{due}");
        assert!(due.get("menus").is_some(), "{due}");
        let (changed, _) = tokio::join!(
            rig.daemon.set_setting(&uid, set_model(None, Some("high"))),
            host_answers_setting(&mut played, 5, "done", None)
        );
        assert!(
            matches!(changed, SettingResult::Applied { .. }),
            "{changed:?}"
        );
        stop(&played.dir);
    }

    /// **A run due to move whose claude ends by itself is an ordinary end** (306 Slice E): a run in Bypass
    /// permissions due to move, mid-turn, whose claude exits on its own: its end is "its process ended", it no longer
    /// reads due, and its next message relaunches it in the Full Access the person chose for it.
    #[tokio::test]
    async fn a_due_run_whose_claude_dies_is_an_ordinary_end() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let b = on_a_with_b(&mut rig);
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        sdk(&mut played.write, 3, init_in(&rig.root)).await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        sdk(
            &mut played.write,
            4,
            serde_json::json!({"type": "system", "subtype": "status", "status": null,
                "permissionMode": "bypassPermissions",
                "uuid": "9d1f0000-0000-4000-8000-0000000002b1",
                "session_id": "5f0c1e2a-0000-4000-8000-000000000001"}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 4 }));
        choose(&rig.daemon, &b).await;
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 5, "code": 1}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
        let old = pid_in(&played.dir, "stub.pid");
        stop(&played.dir);
        gone(old).await;
        let Played {
            dir, lines, write, ..
        } = played;
        drop((lines, write));
        let ends: Vec<_> = stored(&rig, &uid)
            .into_iter()
            .filter(|event| event["kind"] == "session_end")
            .map(|event| event["payload"].clone())
            .collect();
        assert_eq!(
            ends,
            [serde_json::json!({"exit_code": 1, "reason": PROCESS_ENDED})],
            "an ordinary end"
        );
        let ended = serde_json::to_value(summary(&rig.daemon, &uid).await).unwrap();
        assert_eq!(
            (ended["lifecycle"].as_str(), ended.get("switching")),
            (Some("exited"), None),
            "{ended}"
        );
        let (_, relaunched) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-after", "still there?"),
            async {
                let mut relaunched = play_relaunched(&dir, old).await;
                let ToHost::Start { uuid, options, .. } = relaunched.start.clone() else {
                    panic!("not a start: {:?}", relaunched.start);
                };
                assert_eq!(
                    options.permission_mode.as_deref(),
                    Some("bypassPermissions"),
                    "Bypass is kept by a crash"
                );
                say(
                    &mut relaunched.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                               "status": "done", "initialize": initialize_answer()}),
                )
                .await;
                assert_eq!(
                    next(&mut relaunched.lines).await,
                    Some(ToHost::Ack { seq: 2 })
                );
                relaunched
            }
        );
        stop(&relaunched.dir);
    }

    /// **A move whose relaunch answers late still names the account it is live on** (306): the person's message moves
    /// a quiet run to B, but claude takes the start only after the message stopped waiting (Indeterminate); once
    /// live, the run names B.
    #[tokio::test]
    async fn a_late_relaunch_still_names_the_account_it_is_live_on() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let (mut played, b) = quiet_on_a(&mut rig).await;
        let uid = played.uid.clone();
        choose(&rig.daemon, &b).await;
        let (sent, relaunched) =
            tokio::join!(send_as_app(&rig.daemon, &uid, "r-late", "on B?"), async {
                let read = next(&mut played.lines).await;
                assert!(matches!(read, Some(ToHost::Stop { .. })), "{read:?}");
                say(
                    &mut played.write,
                    serde_json::json!({"type": "exited", "seq": 5, "code": 0}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
                let old = pid_in(&played.dir, "stub.pid");
                stop(&played.dir);
                gone(old).await;
                let Played {
                    dir, lines, write, ..
                } = played;
                drop((lines, write));
                let mut relaunched = play_relaunched(&dir, old).await;
                let ToHost::Start { uuid, .. } = relaunched.start.clone() else {
                    panic!("not a start: {:?}", relaunched.start);
                };
                tokio::time::sleep(RELAUNCH_WAIT + Duration::from_secs(1)).await;
                say(
                    &mut relaunched.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                               "status": "done", "initialize": initialize_answer()}),
                )
                .await;
                assert_eq!(
                    next(&mut relaunched.lines).await,
                    Some(ToHost::Ack { seq: 2 })
                );
                relaunched
            });
        assert!(
            matches!(sent, SendTextResult::Indeterminate { .. }),
            "{sent:?}"
        );
        let live = serde_json::to_value(summary(&rig.daemon, &uid).await).unwrap();
        assert_eq!(live["lifecycle"], "live", "{live}");
        assert_eq!(
            live["account"],
            serde_json::json!({"id": b.id, "label": "B"}),
            "{live}"
        );
        stop(&relaunched.dir);
    }

    /// **A ccd restarted in a move's window leaves the run to move with nothing lost** (306, decision 311 v4; gate 8):
    /// ccd stopped as the person's message was moving a quiet run to B, its message claimed: while its process was
    /// being ended, still running; once it had ended, before its relaunch; and once its relaunch had begun, before a
    /// host was recorded. Opened again (`recover`, then the hosted runs'), the run reads live, the message's claim is
    /// released, and that message sent again moves it to B, filed once.
    #[tokio::test]
    async fn a_restart_in_a_moves_window_loses_nothing() {
        let _env = crate::ProcessEnvRead::take();
        for window in ["ending", "ended", "relaunching"] {
            let mut rig = relaunch_rig();
            let (mut played, b) = quiet_on_a(&mut rig).await;
            let uid = played.uid.clone();
            choose(&rig.daemon, &b).await;
            // What the moving message had written: its claim, and the run's switch under way.
            let hash = protocol::hash::send_text_hash(&uid, "go on", true);
            assert_eq!(
                rig.daemon
                    .store
                    .claim_text_mutation(
                        &uid,
                        "r-crash",
                        &hash,
                        Some("go on"),
                        &protocol::time::now_rfc3339()
                    )
                    .unwrap(),
                TextClaim::Claimed
            );
            rig.daemon
                .store
                .set_switch_state(&uid, Some(Store::SWITCH_MOVED))
                .unwrap();
            let claude = rig.root.join("bin").join("claude");
            let host = rig.root.join("stub-host");
            let restarted = relauncher(&rig.root, &claude, &host);
            let (sent, relaunched) = if window == "ending" {
                let Played {
                    dir, record, start, ..
                } = played;
                let (restarted, mut lines, mut write) = restarted_as(&rig, &dir, restarted).await;
                assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 4 }));
                say(
                    &mut write,
                    serde_json::json!({"type": "state", "seq": 5, "pending": []}),
                )
                .await;
                assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 5 }));
                let again = Played {
                    uid: uid.clone(),
                    dir,
                    lines,
                    write,
                    record,
                    start,
                };
                rig.daemon = restarted;
                let (sent, _, _, relaunched) = moved_by(&rig, again, "r-crash", "go on", 6).await;
                (sent, relaunched)
            } else {
                assert!(rig.daemon.stop_through_link(&uid).await);
                let read = next(&mut played.lines).await;
                assert!(matches!(read, Some(ToHost::Stop { .. })), "{read:?}");
                say(
                    &mut played.write,
                    serde_json::json!({"type": "exited", "seq": 5, "code": 0}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
                let old = pid_in(&played.dir, "stub.pid");
                stop(&played.dir);
                gone(old).await;
                let Played {
                    dir, lines, write, ..
                } = played;
                drop((lines, write));
                if window == "relaunching" {
                    let kept = rig.daemon.store.claude_relaunch(&uid).unwrap().unwrap();
                    assert!(rig
                        .daemon
                        .store
                        .begin_claude_relaunch(&uid, &kept.start, Some((&b.id, &b.slot_id)))
                        .unwrap());
                }
                restarted.recover().await;
                restarted.recover_hosted_runs(&rig.root).await;
                rig.daemon = restarted;
                let shown = serde_json::to_value(summary(&rig.daemon, &uid).await).unwrap();
                assert_eq!(shown["lifecycle"], "live", "{window}: {shown}");
                tokio::join!(send_as_app(&rig.daemon, &uid, "r-crash", "go on"), async {
                    let mut relaunched = play_relaunched(&dir, old).await;
                    let ToHost::Start { uuid, prompt, .. } = relaunched.start.clone() else {
                        panic!("not a start: {:?}", relaunched.start);
                    };
                    assert_eq!(prompt, "go on", "{window}");
                    say(
                        &mut relaunched.write,
                        serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                                   "status": "done", "initialize": initialize_answer()}),
                    )
                    .await;
                    assert_eq!(
                        next(&mut relaunched.lines).await,
                        Some(ToHost::Ack { seq: 2 })
                    );
                    relaunched
                })
            };
            assert!(
                matches!(sent, SendTextResult::Sent { .. }),
                "{window}: {sent:?}"
            );
            assert_eq!(
                words(&rig, &uid)
                    .iter()
                    .filter(|text| *text == "go on")
                    .count(),
                1,
                "{window}: filed once"
            );
            assert_eq!(
                rig.daemon.store.run_account(&uid).unwrap(),
                Some(b),
                "{window}"
            );
            let live = serde_json::to_value(summary(&rig.daemon, &uid).await).unwrap();
            assert_eq!(
                (live["lifecycle"].as_str(), live.get("switching")),
                (Some("live"), None),
                "{window}: {live}"
            );
            stop(&relaunched.dir);
        }
    }

    /// **Choosing back while a move starts the run leaves it due** (306, decision 311 v4): A to B, the person's message
    /// moving the run, and A chosen again before B's start has answered: live on B, the run is due to move back.
    #[tokio::test]
    async fn choosing_back_while_a_move_starts_leaves_the_run_due() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let (mut played, b) = quiet_on_a(&mut rig).await;
        let a = rig.daemon.store.active_account("claude").unwrap().unwrap();
        let uid = played.uid.clone();
        choose(&rig.daemon, &b).await;
        let daemon = Arc::clone(&rig.daemon);
        let (sent, relaunched) =
            tokio::join!(send_as_app(&rig.daemon, &uid, "r-1", "go on"), async {
                let read = next(&mut played.lines).await;
                assert!(matches!(read, Some(ToHost::Stop { .. })), "{read:?}");
                say(
                    &mut played.write,
                    serde_json::json!({"type": "exited", "seq": 5, "code": 0}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
                let old = pid_in(&played.dir, "stub.pid");
                stop(&played.dir);
                gone(old).await;
                let Played {
                    dir, lines, write, ..
                } = played;
                drop((lines, write));
                let mut relaunched = play_relaunched(&dir, old).await;
                choose(&daemon, &a).await;
                let uuid = relaunched.start_uuid();
                say(
                    &mut relaunched.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                               "status": "done", "initialize": initialize_answer()}),
                )
                .await;
                assert_eq!(
                    next(&mut relaunched.lines).await,
                    Some(ToHost::Ack { seq: 2 })
                );
                relaunched
            });
        assert!(matches!(sent, SendTextResult::Sent { .. }), "{sent:?}");
        assert_eq!(rig.daemon.store.run_account(&uid).unwrap(), Some(b));
        let due = serde_json::to_value(summary(&rig.daemon, &uid).await).unwrap();
        assert_eq!(due["switching"], "waiting", "due to move back to A: {due}");
        stop(&relaunched.dir);
    }

    /// **A ccd restarted while a move's start was answering records the account it started on** (306, decision 311
    /// v4): the person's message moved the run to B and B's host has its start when ccd stops; opened again, ccd
    /// attaches to it and, its start done, the run records B.
    #[tokio::test]
    async fn a_restart_while_a_move_starts_records_the_account_it_starts_on() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let (mut played, b) = quiet_on_a(&mut rig).await;
        let uid = played.uid.clone();
        choose(&rig.daemon, &b).await;
        let sending = {
            let (daemon, uid) = (Arc::clone(&rig.daemon), uid.clone());
            tokio::spawn(async move { send_as_app(&daemon, &uid, "r-1", "go on").await })
        };
        let read = next(&mut played.lines).await;
        assert!(matches!(read, Some(ToHost::Stop { .. })), "{read:?}");
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 5, "code": 0}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
        let old = pid_in(&played.dir, "stub.pid");
        stop(&played.dir);
        gone(old).await;
        let Played {
            dir, lines, write, ..
        } = played;
        drop((lines, write));
        let relaunched = play_relaunched(&dir, old).await;
        let Played {
            lines,
            write,
            start,
            ..
        } = relaunched;
        drop((lines, write));
        let claude = rig.root.join("bin").join("claude");
        let host = rig.root.join("stub-host");
        let (restarted, mut lines, mut write) =
            restarted_as(&rig, &dir, relauncher(&rig.root, &claude, &host)).await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 1 }));
        say(
            &mut write,
            serde_json::json!({"type": "state", "seq": 2, "pending": []}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 2 }));
        assert_eq!(
            next(&mut lines).await,
            Some(start.clone()),
            "its start, again"
        );
        let ToHost::Start { uuid, .. } = start else {
            panic!("not a start: {start:?}");
        };
        say(
            &mut write,
            serde_json::json!({"type": "outcome", "seq": 3, "uuid": uuid,
                       "status": "done", "initialize": initialize_answer()}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 3 }));
        assert_eq!(
            restarted.store.run_account(&uid).unwrap(),
            Some(b),
            "it records B, the account it runs on"
        );
        let live = serde_json::to_value(summary(&restarted, &uid).await).unwrap();
        assert_eq!(live.get("switching"), None, "{live}");
        // The message its start carried is settled by it, found by that start's uuid: its retry is answered as
        // sent, filed once, and nothing of it is left claimed to hold a later move.
        let retried = send_as_app(&restarted, &uid, "r-1", "go on").await;
        assert!(
            matches!(retried, SendTextResult::Duplicate { .. }),
            "{retried:?}"
        );
        assert_eq!(
            words(&rig, &uid)
                .iter()
                .filter(|text| *text == "go on")
                .count(),
            1
        );
        let claims: i64 = rusqlite::Connection::open(rig.root.join("events.db"))
            .unwrap()
            .query_row(
                "SELECT COUNT(*) FROM text_mutations WHERE session_uid = ?1 AND status = 'applying'",
                [&uid],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(claims, 0);
        sending.abort();
        stop(&dir);
    }

    /// **A move whose old process does not end is ended as End run ends one** (306): the person's message moves a quiet
    /// run, but its host takes the stop and never ends; past End run's grace its group is stopped and its end filed as
    /// the switch's, and the message relaunches it on B.
    #[tokio::test]
    async fn a_move_whose_process_does_not_end_is_ended_as_end_run_ends_one() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let (played, b) = quiet_on_a(&mut rig).await;
        let uid = played.uid.clone();
        choose(&rig.daemon, &b).await;
        let (sent, relaunched) =
            tokio::join!(send_as_app(&rig.daemon, &uid, "r-1", "go on"), async {
                let Played {
                    dir,
                    mut lines,
                    write,
                    ..
                } = played;
                let read = next(&mut lines).await;
                assert!(matches!(read, Some(ToHost::Stop { .. })), "{read:?}");
                // The host takes the stop and does nothing more.
                drop((lines, write));
                let old = pid_in(&dir, "stub.pid");
                let mut relaunched = play_relaunched(&dir, old).await;
                let uuid = relaunched.start_uuid();
                say(
                    &mut relaunched.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                               "status": "done", "initialize": initialize_answer()}),
                )
                .await;
                assert_eq!(
                    next(&mut relaunched.lines).await,
                    Some(ToHost::Ack { seq: 2 })
                );
                relaunched
            });
        stop(&relaunched.dir);
        assert!(matches!(sent, SendTextResult::Sent { .. }), "{sent:?}");
        assert_eq!(rig.daemon.store.run_account(&uid).unwrap(), Some(b));
        let ends: Vec<_> = stored(&rig, &uid)
            .into_iter()
            .filter(|event| event["kind"] == "session_end")
            .map(|event| event["payload"]["switched_to"]["label"].clone())
            .collect();
        assert_eq!(ends, ["B"], "one end, the switch's");
    }

    /// **A move whose old process ignores SIGTERM still goes through with its message** (306): its host takes the stop,
    /// never ends and ignores SIGTERM; it is stopped as End run stops one, and in time for the message to relaunch the
    /// run on B.
    #[tokio::test]
    async fn a_move_whose_process_ignores_sigterm_still_goes_through() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let deaf = rig.root.join("stub-host-deaf");
        std::fs::write(
            &deaf,
            format!(
                "#!/bin/sh\necho $$ > \"$1/stub.pid\"\nprintf '{{\"protocol_version\":{HOST_PROTOCOL_VERSION},\"host_pid\":%s}}' \
                 \"$$\" > \"$1/host.json\"\ntrap '' TERM\nexec sleep 30\n"
            ),
        )
        .unwrap();
        std::fs::set_permissions(&deaf, std::fs::Permissions::from_mode(0o755)).unwrap();
        let b = on_a_with_b(&mut rig);
        let mut played = live_run_on(&rig, &deaf).await;
        let uid = played.uid.clone();
        sdk(&mut played.write, 3, init_in(&rig.root)).await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        turn_ends(&mut played, 4).await;
        choose(&rig.daemon, &b).await;
        let (sent, relaunched) =
            tokio::join!(send_as_app(&rig.daemon, &uid, "r-1", "go on"), async {
                let Played {
                    dir,
                    mut lines,
                    write,
                    ..
                } = played;
                let read = next(&mut lines).await;
                assert!(matches!(read, Some(ToHost::Stop { .. })), "{read:?}");
                drop((lines, write));
                let old = pid_in(&dir, "stub.pid");
                let mut relaunched = play_relaunched(&dir, old).await;
                let uuid = relaunched.start_uuid();
                say(
                    &mut relaunched.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                               "status": "done", "initialize": initialize_answer()}),
                )
                .await;
                assert_eq!(
                    next(&mut relaunched.lines).await,
                    Some(ToHost::Ack { seq: 2 })
                );
                relaunched
            });
        stop(&relaunched.dir);
        assert!(matches!(sent, SendTextResult::Sent { .. }), "{sent:?}");
        assert_eq!(rig.daemon.store.run_account(&uid).unwrap(), Some(b));
    }

    /// **A move whose checks take its time is refused within its deadline** (306): the person's message moves a quiet
    /// run, and Claude Code's version and sign-in checks on B each answer, but only after 9 s: the message is refused,
    /// nothing launched, within the move's 15 s from its arrival.
    #[tokio::test]
    async fn a_move_whose_checks_take_its_time_is_refused_within_its_deadline() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let (played, b) = quiet_on_a(&mut rig).await;
        let uid = played.uid.clone();
        choose(&rig.daemon, &b).await;
        // Claude Code on B answers its version and its sign-in, each 9 s on.
        let claude = rig.root.join("bin").join("claude");
        let real = rig.root.join("bin").join("claude-real");
        std::fs::rename(&claude, &real).unwrap();
        std::fs::write(
            &claude,
            format!("#!/bin/sh\nsleep 9\nexec '{}' \"$@\"\n", real.display()),
        )
        .unwrap();
        std::fs::set_permissions(&claude, std::fs::Permissions::from_mode(0o755)).unwrap();
        let asked_at = Instant::now();
        let (sent, old) = tokio::join!(send_as_app(&rig.daemon, &uid, "r-1", "go on"), async {
            let Played {
                dir,
                mut lines,
                mut write,
                ..
            } = played;
            let read = next(&mut lines).await;
            assert!(matches!(read, Some(ToHost::Stop { .. })), "{read:?}");
            say(
                &mut write,
                serde_json::json!({"type": "exited", "seq": 5, "code": 0}),
            )
            .await;
            assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 5 }));
            let old = pid_in(&dir, "stub.pid");
            stop(&dir);
            gone(old).await;
            drop((lines, write));
            (dir, old)
        });
        let waited = asked_at.elapsed();
        let (dir, old) = old;
        assert!(matches!(&sent, SendTextResult::Refused { .. }), "{sent:?}");
        assert!(
            waited < Duration::from_secs(16),
            "answered after {waited:?}"
        );
        assert_eq!(
            read_host_file(&dir.join("host.json")).map(|record| record.host_pid),
            Some(old),
            "nothing launched"
        );
    }

    /// **A move's message after a reboot does not wait on the old group's number** (306): the run's move ended it, and
    /// the Mac has started again since its host was recorded; a group now has that number. The message relaunches
    /// the run on B and signals nothing of that group.
    #[tokio::test]
    async fn a_moves_message_after_a_reboot_does_not_wait_on_the_old_groups_number() {
        use std::os::unix::process::CommandExt;
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let (mut played, b) = quiet_on_a(&mut rig).await;
        let uid = played.uid.clone();
        choose(&rig.daemon, &b).await;
        rig.daemon
            .store
            .set_switch_state(&uid, Some(Store::SWITCH_MOVED))
            .unwrap();
        assert!(rig.daemon.stop_through_link(&uid).await);
        let read = next(&mut played.lines).await;
        assert!(matches!(read, Some(ToHost::Stop { .. })), "{read:?}");
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 5, "code": 0}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
        let old = pid_in(&played.dir, "stub.pid");
        stop(&played.dir);
        gone(old).await;
        let Played {
            dir, lines, write, ..
        } = played;
        drop((lines, write));
        // Recorded before this boot, as far as ccd can tell; a group of this boot has the number now.
        let mut other = std::process::Command::new("sleep")
            .arg("30")
            .process_group(0)
            .spawn()
            .unwrap();
        rusqlite::Connection::open(rig.root.join("events.db"))
            .unwrap()
            .execute(
                "UPDATE run_hosts SET host_pid = ?2, boot_sec = 1, boot_usec = 1 WHERE session_uid = ?1",
                rusqlite::params![uid, other.id() as i64],
            )
            .unwrap();
        let (sent, relaunched) =
            tokio::join!(send_as_app(&rig.daemon, &uid, "r-1", "go on"), async {
                let mut relaunched = play_relaunched(&dir, old).await;
                let uuid = relaunched.start_uuid();
                say(
                    &mut relaunched.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                               "status": "done", "initialize": initialize_answer()}),
                )
                .await;
                assert_eq!(
                    next(&mut relaunched.lines).await,
                    Some(ToHost::Ack { seq: 2 })
                );
                relaunched
            });
        let untouched = other.try_wait().unwrap().is_none();
        let _ = other.kill();
        let _ = other.wait();
        stop(&relaunched.dir);
        assert!(matches!(sent, SendTextResult::Sent { .. }), "{sent:?}");
        assert!(untouched, "the other group is not signalled");
    }

    /// **A message read before a restart's replay has ended moves nothing** (306): ccd restarted and attached again to a
    /// due run's host, which has not yet sent the end of what it kept, so what ccd has filed of the run may be behind
    /// it: the person's message goes to that host as any message does, and the run stays due.
    #[tokio::test]
    async fn a_message_before_a_restarts_replay_ends_moves_nothing() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let (played, b) = quiet_on_a(&mut rig).await;
        choose(&rig.daemon, &b).await;
        let claude = rig.root.join("bin").join("claude");
        let host = rig.root.join("stub-host");
        let Played { uid, dir, .. } = played;
        let (restarted, mut lines, _write) =
            restarted_as(&rig, &dir, relauncher(&rig.root, &claude, &host)).await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 4 }));
        rig.daemon = restarted;
        let sending = {
            let (daemon, uid) = (Arc::clone(&rig.daemon), uid.clone());
            tokio::spawn(async move { send_as_app(&daemon, &uid, "r-1", "go on").await })
        };
        let read = next(&mut lines).await;
        sending.abort();
        stop(&dir);
        assert!(
            matches!(read, Some(ToHost::Say { .. })),
            "the message goes to its host: {read:?}"
        );
        let due = serde_json::to_value(summary(&rig.daemon, &uid).await).unwrap();
        assert_eq!(due["switching"], "waiting", "still due: {due}");
    }

    /// **A restart after a move's end, before its old group was emptied, loses nothing** (306): a quiet run whose host's
    /// group also holds a child started outside claude's tracking, its move's end filed, and ccd stopped before the
    /// message stopped that child. Opened again, the message stops it as the move would have, then relaunches the run
    /// on B.
    #[tokio::test]
    async fn a_restart_after_a_moves_end_with_its_group_not_empty_loses_nothing() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let b = on_a_with_b(&mut rig);
        let host = stub_host_with_child(&rig);
        let mut played = live_run_on(&rig, &host).await;
        let uid = played.uid.clone();
        sdk(&mut played.write, 3, init_in(&rig.root)).await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        turn_ends(&mut played, 4).await;
        choose(&rig.daemon, &b).await;
        let pid = pid_in(&played.dir, "child.pid");
        let child = ProcessIdentity {
            pid,
            birth: read_birth_identity(pid).unwrap(),
        };
        // What the moving message had done when ccd stopped: its claim, its switch under way, its old claude ended.
        let hash = protocol::hash::send_text_hash(&uid, "go on", true);
        assert_eq!(
            rig.daemon
                .store
                .claim_text_mutation(
                    &uid,
                    "r-crash",
                    &hash,
                    Some("go on"),
                    &protocol::time::now_rfc3339()
                )
                .unwrap(),
            TextClaim::Claimed
        );
        rig.daemon
            .store
            .set_switch_state(&uid, Some(Store::SWITCH_MOVED))
            .unwrap();
        assert!(rig.daemon.stop_through_link(&uid).await);
        let read = next(&mut played.lines).await;
        assert!(matches!(read, Some(ToHost::Stop { .. })), "{read:?}");
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 5, "code": 0}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
        let old = pid_in(&played.dir, "stub.pid");
        stop(&played.dir);
        gone(old).await;
        let Played {
            dir, lines, write, ..
        } = played;
        drop((lines, write));
        let claude = rig.root.join("bin").join("claude");
        let restarted = relauncher(&rig.root, &claude, &rig.root.join("stub-host"));
        restarted.recover().await;
        restarted.recover_hosted_runs(&rig.root).await;
        rig.daemon = restarted;
        let (sent, relaunched) =
            tokio::join!(send_as_app(&rig.daemon, &uid, "r-crash", "go on"), async {
                let mut relaunched = play_relaunched(&dir, old).await;
                let uuid = relaunched.start_uuid();
                say(
                    &mut relaunched.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                               "status": "done", "initialize": initialize_answer()}),
                )
                .await;
                assert_eq!(
                    next(&mut relaunched.lines).await,
                    Some(ToHost::Ack { seq: 2 })
                );
                relaunched
            });
        let ended = liveness(&child) == Liveness::Gone;
        if !ended {
            // SAFETY: kill(2) of the stand-in's own child, by the pid it recorded, while it is still that child.
            unsafe { libc::kill(child.pid, libc::SIGKILL) };
        }
        stop(&relaunched.dir);
        assert!(matches!(sent, SendTextResult::Sent { .. }), "{sent:?}");
        assert_eq!(rig.daemon.store.run_account(&uid).unwrap(), Some(b));
        assert!(ended, "the child ended with the move");
    }

    /// **A run whose host was running before an upgrade keeps its account until that host ends** (306, G1): ccd
    /// restarted from a build that filed no background tasks (its store last written at version 6) and attached again
    /// to a quiet run's host, whose claude may run a task that build acknowledged unfiled: the person's message goes on
    /// A, and the run stays due.
    #[tokio::test]
    async fn a_host_from_before_an_upgrade_keeps_its_account() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let (played, b) = quiet_on_a(&mut rig).await;
        choose(&rig.daemon, &b).await;
        rusqlite::Connection::open(rig.root.join("events.db"))
            .unwrap()
            .pragma_update(None, "user_version", 6i64)
            .unwrap();
        let claude = rig.root.join("bin").join("claude");
        let host = rig.root.join("stub-host");
        let Played {
            uid,
            dir,
            record,
            start,
            ..
        } = played;
        let (restarted, mut lines, mut write) =
            restarted_as(&rig, &dir, relauncher(&rig.root, &claude, &host)).await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 4 }));
        say(
            &mut write,
            serde_json::json!({"type": "state", "seq": 5, "pending": []}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 5 }));
        rig.daemon = restarted;
        let mut again = Played {
            uid: uid.clone(),
            dir,
            lines,
            write,
            record,
            start,
        };
        let (read, sent) = first_line_of_a_message(&rig, &mut again, 6).await;
        stop(&again.dir);
        assert!(
            matches!(read, Some(ToHost::Say { .. })),
            "the message goes on A: {read:?}"
        );
        assert!(
            matches!(sent, Some(SendTextResult::Sent { .. })),
            "{sent:?}"
        );
        let due = serde_json::to_value(summary(&rig.daemon, &uid).await).unwrap();
        assert_eq!(due["switching"], "waiting", "still due: {due}");
    }

    /// **A ccd restarted with a run's message claimed and never sent lets the run move** (306, decision 311 v4): opened
    /// again and attached to the run's host, whose replay holds nothing of it, the next message moves the run, whether
    /// the account was chosen before the restart or after it.
    #[tokio::test]
    async fn a_restart_with_a_due_runs_message_unsent_lets_it_move() {
        let _env = crate::ProcessEnvRead::take();
        for chosen_before in [true, false] {
            restart_with_a_message_unsent(chosen_before).await;
        }
    }

    async fn restart_with_a_message_unsent(chosen_before: bool) {
        let mut rig = relaunch_rig();
        let (played, b) = quiet_on_a(&mut rig).await;
        let uid = played.uid.clone();
        if chosen_before {
            choose(&rig.daemon, &b).await;
        }
        let hash = protocol::hash::send_text_hash(&uid, "lost", true);
        assert_eq!(
            rig.daemon
                .store
                .claim_text_mutation(
                    &uid,
                    "r-lost",
                    &hash,
                    Some("lost"),
                    &protocol::time::now_rfc3339()
                )
                .unwrap(),
            TextClaim::Claimed
        );
        let claude = rig.root.join("bin").join("claude");
        let host = rig.root.join("stub-host");
        let Played {
            dir, record, start, ..
        } = played;
        tokio::time::sleep(Duration::from_millis(20)).await;
        let (restarted, mut lines, mut write) =
            restarted_as(&rig, &dir, relauncher(&rig.root, &claude, &host)).await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 4 }));
        say(
            &mut write,
            serde_json::json!({"type": "state", "seq": 5, "pending": []}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 5 }));
        rig.daemon = restarted;
        if !chosen_before {
            choose(&rig.daemon, &b).await;
        }
        let again = Played {
            uid: uid.clone(),
            dir,
            lines,
            write,
            record,
            start,
        };
        let (sent, _, prompt, relaunched) = moved_by(&rig, again, "r-2", "go on", 6).await;
        assert!(
            matches!(sent, SendTextResult::Sent { .. }),
            "chosen before: {chosen_before}: {sent:?}"
        );
        assert_eq!(prompt, "go on");
        assert_eq!(rig.daemon.store.run_account(&uid).unwrap(), Some(b));
        stop(&relaunched.dir);
    }

    /// **A ccd restarted after a move's stop reached the run's host, and before its end was filed, files that end as the
    /// switch's** (306): opened again, the host's replay of claude's exit is the switch's end, never an ordinary one,
    /// the run reads live throughout, and the moving message sent again moves it to B.
    #[tokio::test]
    async fn a_restart_before_a_moves_end_is_filed_files_it_as_the_switch() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let (mut played, b) = quiet_on_a(&mut rig).await;
        let uid = played.uid.clone();
        choose(&rig.daemon, &b).await;
        let hash = protocol::hash::send_text_hash(&uid, "go on", true);
        assert_eq!(
            rig.daemon
                .store
                .claim_text_mutation(
                    &uid,
                    "r-crash",
                    &hash,
                    Some("go on"),
                    &protocol::time::now_rfc3339()
                )
                .unwrap(),
            TextClaim::Claimed
        );
        rig.daemon
            .store
            .set_switch_state(&uid, Some(Store::SWITCH_MOVED))
            .unwrap();
        assert!(rig.daemon.stop_through_link(&uid).await);
        let read = next(&mut played.lines).await;
        assert!(matches!(read, Some(ToHost::Stop { .. })), "{read:?}");
        let claude = rig.root.join("bin").join("claude");
        let host = rig.root.join("stub-host");
        let Played { dir, .. } = played;
        let (restarted, mut lines, mut write) =
            restarted_as(&rig, &dir, relauncher(&rig.root, &claude, &host)).await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 4 }));
        say(
            &mut write,
            serde_json::json!({"type": "exited", "seq": 5, "code": 0}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 5 }));
        say(
            &mut write,
            serde_json::json!({"type": "state", "seq": 6, "pending": []}),
        )
        .await;
        assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 6 }));
        rig.daemon = restarted;
        let ends: Vec<_> = stored(&rig, &uid)
            .into_iter()
            .filter(|event| event["kind"] == "session_end")
            .map(|event| event["payload"]["switched_to"]["label"].clone())
            .collect();
        assert_eq!(ends, [serde_json::json!("B")], "the switch's end, only");
        let shown = serde_json::to_value(summary(&rig.daemon, &uid).await).unwrap();
        assert_eq!(shown["lifecycle"], "live", "{shown}");
        let old = pid_in(&dir, "stub.pid");
        stop(&dir);
        gone(old).await;
        drop((lines, write));
        let (sent, relaunched) =
            tokio::join!(send_as_app(&rig.daemon, &uid, "r-crash", "go on"), async {
                let mut relaunched = play_relaunched(&dir, old).await;
                let uuid = relaunched.start_uuid();
                say(
                    &mut relaunched.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                               "status": "done", "initialize": initialize_answer()}),
                )
                .await;
                assert_eq!(
                    next(&mut relaunched.lines).await,
                    Some(ToHost::Ack { seq: 2 })
                );
                relaunched
            });
        assert!(matches!(sent, SendTextResult::Sent { .. }), "{sent:?}");
        assert_eq!(rig.daemon.store.run_account(&uid).unwrap(), Some(b));
        stop(&relaunched.dir);
    }

    /// The person's message `r-1` moves the quiet run `played` on A: its host stops and ends, and the relaunched host
    /// is spawned and sent its start. The relaunched host's side and its pid, the send still waiting.
    async fn moved_to_a_new_host(played: Played) -> (Played, i32) {
        let mut played = played;
        let read = next(&mut played.lines).await;
        assert!(matches!(read, Some(ToHost::Stop { .. })), "{read:?}");
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 5, "code": 0}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
        let old = pid_in(&played.dir, "stub.pid");
        stop(&played.dir);
        gone(old).await;
        let Played {
            dir, lines, write, ..
        } = played;
        drop((lines, write));
        let relaunched = play_relaunched(&dir, old).await;
        let new = pid_in(&dir, "stub.pid");
        (relaunched, new)
    }

    /// Wait until the run `uid` reads `exited` in the store.
    async fn exited(daemon: &Daemon, uid: &str) {
        for _ in 0..200 {
            if let Ok(Some(linked)) = daemon.db.hosted_link(uid.to_string()).await {
                if linked.lifecycle == Lifecycle::Exited {
                    return;
                }
            }
            tokio::time::sleep(POLL).await;
        }
        panic!("{uid} did not end");
    }

    /// **A move whose new host is gone before its start is answered leaves no message waiting** (306): the person's
    /// message moved a quiet run to B, and B's host was gone before its start's outcome, with ccd running, or while
    /// it was stopped: the run is left to its next message, and nothing of that message is left claimed to hold a
    /// later move back.
    #[tokio::test]
    async fn a_moves_host_gone_before_its_start_is_answered_leaves_nothing_claimed() {
        let _env = crate::ProcessEnvRead::take();
        for restart in [false, true] {
            let mut rig = relaunch_rig();
            let (played, b) = quiet_on_a(&mut rig).await;
            let uid = played.uid.clone();
            choose(&rig.daemon, &b).await;
            let sending = {
                let (daemon, uid) = (Arc::clone(&rig.daemon), uid.clone());
                tokio::spawn(async move { send_as_app(&daemon, &uid, "r-1", "go on").await })
            };
            let (relaunched, new) = moved_to_a_new_host(played).await;
            stop(&relaunched.dir);
            gone(new).await;
            if restart {
                let claude = rig.root.join("bin").join("claude");
                let host = rig.root.join("stub-host");
                let restarted = relauncher(&rig.root, &claude, &host);
                restarted.recover().await;
                restarted.recover_hosted_runs(&rig.root).await;
                restarted.watch_hosted_runs().await;
                exited(&restarted, &uid).await;
                sending.abort();
                rig.daemon = restarted;
            } else {
                drop(relaunched);
                let sent = sending.await.unwrap();
                assert!(
                    matches!(sent, SendTextResult::Indeterminate { .. }),
                    "{sent:?}"
                );
                exited(&rig.daemon, &uid).await;
            }
            assert_eq!(
                rig.daemon.store.host_sends(&uid).unwrap(),
                Vec::<(String, String)>::new(),
                "restart: {restart}: nothing left claimed"
            );
        }
    }

    /// **A settings change to a run due to move reaches it before a message moves it** (306): the effort changed on
    /// the Mac as a message comes from the phone to a quiet run due to move: the change is delivered and answered on A
    /// first, and only then does the message move the run, which keeps that effort on B.
    #[tokio::test]
    async fn a_setting_to_a_due_run_lands_before_a_message_moves_it() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let (mut played, b) = quiet_on_a(&mut rig).await;
        let uid = played.uid.clone();
        choose(&rig.daemon, &b).await;
        let setting = {
            let (daemon, uid) = (Arc::clone(&rig.daemon), uid.clone());
            tokio::spawn(async move {
                daemon
                    .set_setting(&uid, set_model(None, Some("high")))
                    .await
            })
        };
        let Some(ToHost::SetModel { uuid, .. }) = next(&mut played.lines).await else {
            panic!("no settings line");
        };
        let sending = {
            let (daemon, uid) = (Arc::clone(&rig.daemon), uid.clone());
            tokio::spawn(async move { send_as_app(&daemon, &uid, "r-1", "go on").await })
        };
        let early = tokio::time::timeout(Duration::from_secs(1), next(&mut played.lines)).await;
        assert!(
            early.is_err(),
            "the message waits for the change: {early:?}"
        );
        say(
            &mut played.write,
            serde_json::json!({"type": "outcome", "seq": 5, "uuid": uuid, "status": "done"}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
        let set = setting.await.unwrap();
        assert!(
            matches!(set, protocol::ws::SettingResult::Applied { .. }),
            "{set:?}"
        );
        let (options, prompt, relaunched) = moved_then_started(played, 6, done()).await;
        assert!(
            matches!(sending.await.unwrap(), SendTextResult::Sent { .. }),
            "the message moved the run"
        );
        assert_eq!(prompt, "go on");
        assert_eq!(options.effort.as_deref(), Some("high"));
        assert_eq!(rig.daemon.store.run_account(&uid).unwrap(), Some(b));
        stop(&relaunched.dir);
    }

    /// **Choosing back the account a run is on leaves it as it was** (306): a run on A, B chosen and then A again, is no
    /// longer due to move.
    #[tokio::test]
    async fn choosing_back_the_account_a_run_is_on_leaves_it_as_it_was() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let (played, b) = quiet_on_a(&mut rig).await;
        let a = rig.daemon.store.active_account("claude").unwrap().unwrap();
        let uid = played.uid.clone();
        let before = serde_json::to_value(summary(&rig.daemon, &uid).await).unwrap();
        choose(&rig.daemon, &b).await;
        choose(&rig.daemon, &a).await;
        let after = serde_json::to_value(summary(&rig.daemon, &uid).await).unwrap();
        assert_eq!(after, before);
        stop(&played.dir);
    }

    /// **What a run's old group still holds that claude does not track ends with its move** (306, G1): a quiet run on
    /// A whose host's group also holds a child started outside claude's tracking (a `cmd &`) moves to B with the
    /// person's message: once its host is gone the group is stopped as a dead host's is, and the relaunch waits for it
    /// to be empty.
    #[tokio::test]
    async fn an_untracked_process_in_the_old_group_ends_with_the_move() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let b = on_a_with_b(&mut rig);
        let host = stub_host_with_child(&rig);
        let mut played = live_run_on(&rig, &host).await;
        let uid = played.uid.clone();
        sdk(&mut played.write, 3, init_in(&rig.root)).await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        turn_ends(&mut played, 4).await;
        choose(&rig.daemon, &b).await;
        let pid = pid_in(&played.dir, "child.pid");
        let child = ProcessIdentity {
            pid,
            birth: read_birth_identity(pid).unwrap(),
        };
        let (sent, (_, _, relaunched)) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-1", "go on"),
            moved_then_started(played, 5, done())
        );
        let ended = liveness(&child) == Liveness::Gone;
        if !ended {
            // SAFETY: kill(2) of the stand-in's own child, by the pid it recorded, while it is still that child.
            unsafe { libc::kill(child.pid, libc::SIGKILL) };
        }
        stop(&relaunched.dir);
        assert!(matches!(sent, SendTextResult::Sent { .. }), "{sent:?}");
        assert_eq!(rig.daemon.store.run_account(&uid).unwrap(), Some(b));
        assert!(ended, "the child ended with the move");
    }

    /// A run on A whose first turn ran a command claude tracks as a background task (`npm run dev`, through Bash run in
    /// the background when `flagged`, else moved there while it ran): its start filed, then its end when `ended`; then
    /// a second turn. Its host's next message is message 10.
    async fn with_a_background_task(played: &mut Played, flagged: bool, ended: bool) {
        let session = "5f0c1e2a-0000-4000-8000-000000000001";
        turn_begins(played, 3, "turn-1").await;
        sdk(
            &mut played.write,
            4,
            serde_json::json!({"type": "assistant", "message": {"model": "claude-opus-5-5", "content": [
                {"type": "tool_use", "id": "toolu_bg", "name": "Bash",
                 "input": {"command": "npm run dev", "run_in_background": flagged}}]},
                "session_id": session, "parent_tool_use_id": null,
                "uuid": "9d1f0000-0000-4000-8000-000000000b01"}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 4 }));
        sdk(
            &mut played.write,
            5,
            serde_json::json!({"type": "system", "subtype": "task_started", "task_id": "bdev1",
                "tool_use_id": "toolu_bg", "description": "npm run dev", "task_type": "local_bash",
                "uuid": "9d1f0000-0000-4000-8000-000000000b02", "session_id": session}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
        turn_ends(played, 6).await;
        if ended {
            sdk(
                &mut played.write,
                7,
                serde_json::json!({"type": "system", "subtype": "task_notification", "task_id": "bdev1",
                    "tool_use_id": "toolu_bg", "status": "completed", "output_file": "", "summary": "npm run dev",
                    "uuid": "9d1f0000-0000-4000-8000-000000000b03", "session_id": session}),
            )
            .await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 7 }));
        }
        turn_begins(played, 8, "turn-2").await;
        turn_ends(played, 9).await;
    }

    /// The person's message `go on` to the due run `played` as message `seq` of its host: what reached the host first,
    /// and the send's answer once a `say` is taken; a stop is left unanswered.
    async fn first_line_of_a_message(
        rig: &Rig,
        played: &mut Played,
        seq: u64,
    ) -> (Option<ToHost>, Option<SendTextResult>) {
        let uid = played.uid.clone();
        let sending = {
            let (daemon, uid) = (Arc::clone(&rig.daemon), uid.clone());
            tokio::spawn(async move { send_as_app(&daemon, &uid, "r-1", "go on").await })
        };
        let read = next(&mut played.lines).await;
        let Some(ToHost::Say { uuid, .. }) = &read else {
            sending.abort();
            return (read, None);
        };
        say(
            &mut played.write,
            serde_json::json!({"type": "outcome", "seq": seq, "uuid": uuid, "status": "done"}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq }));
        (read, Some(sending.await.unwrap()))
    }

    /// **A finished background job lets the run move** (306, G1): a job claude ran in the background in an earlier
    /// turn, its end filed, keeps nothing on A: the next message moves the run. Its start and end are filed as quiet
    /// facts, which change no listing's time.
    #[tokio::test]
    async fn a_finished_background_job_lets_the_run_move() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let b = on_a_with_b(&mut rig);
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        let before = serde_json::to_value(summary(&rig.daemon, &uid).await).unwrap();
        with_a_background_task(&mut played, true, true).await;
        let after = serde_json::to_value(summary(&rig.daemon, &uid).await).unwrap();
        let kinds: Vec<_> = stored(&rig, &uid)
            .into_iter()
            .filter(|event| event["payload"]["task_id"] == "bdev1")
            .map(|event| event["kind"].clone())
            .collect();
        choose(&rig.daemon, &b).await;
        let (read, _) = first_line_of_a_message(&rig, &mut played, 10).await;
        stop(&played.dir);
        assert!(
            matches!(read, Some(ToHost::Stop { .. })),
            "the message moves the run: {read:?}"
        );
        assert_eq!(after["updated_at"], before["updated_at"], "{after}");
        assert_eq!(
            kinds,
            [
                serde_json::json!("background_task"),
                serde_json::json!("background_task")
            ]
        );
    }

    /// **A background job still running holds the move** (306, G1): a job claude tracks as a background task, started
    /// in an earlier turn and not ended, may still be running: the next message goes on A, and the run stays due.
    #[tokio::test]
    async fn a_running_background_job_holds_the_move() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let b = on_a_with_b(&mut rig);
        let mut played = live_run(&rig).await;
        let uid = played.uid.clone();
        with_a_background_task(&mut played, false, false).await;
        choose(&rig.daemon, &b).await;
        let (read, sent) = first_line_of_a_message(&rig, &mut played, 10).await;
        stop(&played.dir);
        assert!(
            matches!(read, Some(ToHost::Say { .. })),
            "the message goes on A: {read:?}"
        );
        assert!(
            matches!(sent, Some(SendTextResult::Sent { .. })),
            "{sent:?}"
        );
        let due = serde_json::to_value(summary(&rig.daemon, &uid).await).unwrap();
        assert_eq!(due["switching"], "waiting", "still due: {due}");
    }

    /// **A restart keeps a run's background jobs as they were** (306, G1): opened again (`recover`, then the hosted
    /// runs'), a job still running holds the move, and a finished one lets it.
    #[tokio::test]
    async fn a_restart_keeps_a_runs_background_jobs_as_they_were() {
        let _env = crate::ProcessEnvRead::take();
        for ended in [false, true] {
            let mut rig = relaunch_rig();
            let b = on_a_with_b(&mut rig);
            let mut played = live_run(&rig).await;
            with_a_background_task(&mut played, ended, ended).await;
            let claude = rig.root.join("bin").join("claude");
            let host = rig.root.join("stub-host");
            let Played {
                uid,
                dir,
                record,
                start,
                ..
            } = played;
            let (restarted, mut lines, mut write) =
                restarted_as(&rig, &dir, relauncher(&rig.root, &claude, &host)).await;
            assert_eq!(next(&mut lines).await, Some(ToHost::Attach { after: 9 }));
            say(
                &mut write,
                serde_json::json!({"type": "state", "seq": 10, "pending": []}),
            )
            .await;
            assert_eq!(next(&mut lines).await, Some(ToHost::Ack { seq: 10 }));
            rig.daemon = restarted;
            let mut again = Played {
                uid,
                dir,
                lines,
                write,
                record,
                start,
            };
            choose(&rig.daemon, &b).await;
            let (read, _) = first_line_of_a_message(&rig, &mut again, 11).await;
            stop(&again.dir);
            if ended {
                assert!(
                    matches!(read, Some(ToHost::Stop { .. })),
                    "finished: it moves: {read:?}"
                );
            } else {
                assert!(
                    matches!(read, Some(ToHost::Say { .. })),
                    "running: it stays on A: {read:?}"
                );
            }
        }
    }

    /// **A ccd restarted while a failed move's retry was starting leaves its message unclaimed** (306): a move whose
    /// start B refused, then the retry's message claimed and its relaunch begun with no host yet when ccd stops: opened
    /// again, nothing of that message is left claimed, so its retry is sent afresh and no later move waits for it.
    #[tokio::test]
    async fn a_restart_while_a_failed_moves_retry_starts_leaves_nothing_claimed() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let (played, b) = quiet_on_a(&mut rig).await;
        let uid = played.uid.clone();
        choose(&rig.daemon, &b).await;
        let (sent, (_, _, refused)) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-on-b", "on B?"),
            moved_then_started(
                played,
                5,
                serde_json::json!({"status": "refused", "detail": "B is signed out"})
            )
        );
        assert!(matches!(sent, SendTextResult::Refused { .. }), "{sent:?}");
        let refused_host = pid_in(&refused.dir, "stub.pid");
        stop(&refused.dir);
        gone(refused_host).await;
        drop(refused);
        let hash = protocol::hash::send_text_hash(&uid, "again", true);
        assert_eq!(
            rig.daemon
                .store
                .claim_text_mutation(
                    &uid,
                    "r-again",
                    &hash,
                    Some("again"),
                    &protocol::time::now_rfc3339()
                )
                .unwrap(),
            TextClaim::Claimed
        );
        let kept = rig.daemon.store.claude_relaunch(&uid).unwrap().unwrap();
        assert!(rig
            .daemon
            .store
            .begin_claude_relaunch(&uid, &kept.start, Some((&b.id, &b.slot_id)))
            .unwrap());
        let claude = rig.root.join("bin").join("claude");
        let host = rig.root.join("stub-host");
        let restarted = relauncher(&rig.root, &claude, &host);
        restarted.recover().await;
        restarted.recover_hosted_runs(&rig.root).await;
        assert_eq!(
            restarted.store.host_sends(&uid).unwrap(),
            Vec::<(String, String)>::new(),
            "nothing left claimed"
        );
    }

    /// **A settings change sent before an account is chosen lands before a message moves the run** (306): the effort
    /// changed on the Mac while the run is not yet due, then B chosen and a message sent from the phone: the change is
    /// answered on A first, and only then does the message move the run.
    #[tokio::test]
    async fn a_setting_sent_before_a_choice_lands_before_the_move() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let (mut played, b) = quiet_on_a(&mut rig).await;
        let uid = played.uid.clone();
        let setting = {
            let (daemon, uid) = (Arc::clone(&rig.daemon), uid.clone());
            tokio::spawn(async move {
                daemon
                    .set_setting(&uid, set_model(None, Some("high")))
                    .await
            })
        };
        let Some(ToHost::SetModel { uuid, .. }) = next(&mut played.lines).await else {
            panic!("no settings line");
        };
        choose(&rig.daemon, &b).await;
        let sending = {
            let (daemon, uid) = (Arc::clone(&rig.daemon), uid.clone());
            tokio::spawn(async move { send_as_app(&daemon, &uid, "r-1", "go on").await })
        };
        let early = tokio::time::timeout(Duration::from_secs(1), next(&mut played.lines)).await;
        assert!(
            early.is_err(),
            "the message waits for the change: {early:?}"
        );
        say(
            &mut played.write,
            serde_json::json!({"type": "outcome", "seq": 5, "uuid": uuid, "status": "done"}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
        let set = setting.await.unwrap();
        assert!(
            matches!(set, protocol::ws::SettingResult::Applied { .. }),
            "{set:?}"
        );
        let (_, prompt, relaunched) = moved_then_started(played, 6, done()).await;
        assert!(matches!(
            sending.await.unwrap(),
            SendTextResult::Sent { .. }
        ));
        assert_eq!(prompt, "go on");
        stop(&relaunched.dir);
    }

    /// **A run its switch ended offers no settings while nothing moves it** (306): its process ended by its switch and
    /// no message starting it again, it lists no menus, and a change is refused in words.
    #[tokio::test]
    async fn a_run_its_switch_ended_offers_no_settings_while_nothing_moves_it() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let (mut played, b) = quiet_on_a(&mut rig).await;
        let uid = played.uid.clone();
        choose(&rig.daemon, &b).await;
        rig.daemon
            .store
            .set_switch_state(&uid, Some(Store::SWITCH_MOVED))
            .unwrap();
        assert!(rig.daemon.stop_through_link(&uid).await);
        let read = next(&mut played.lines).await;
        assert!(matches!(read, Some(ToHost::Stop { .. })), "{read:?}");
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 5, "code": 0}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
        let listed = serde_json::to_value(summary(&rig.daemon, &uid).await).unwrap();
        let set = rig
            .daemon
            .set_setting(&uid, set_model(None, Some("high")))
            .await;
        stop(&played.dir);
        assert_eq!(listed.get("menus"), None, "{listed}");
        assert!(
            matches!(set, protocol::ws::SettingResult::Refused { .. }),
            "{set:?}"
        );
    }

    /// **Mail reaches a run its move has ended and not yet started again** (306, G11): it reads live, so mail sent it
    /// then waits for it.
    #[tokio::test]
    async fn mail_reaches_a_run_between_its_moves_end_and_its_start() {
        let _env = crate::ProcessEnvRead::take();
        let mut rig = relaunch_rig();
        let (mut played, b) = quiet_on_a(&mut rig).await;
        let uid = played.uid.clone();
        choose(&rig.daemon, &b).await;
        rig.daemon
            .store
            .set_switch_state(&uid, Some(Store::SWITCH_MOVED))
            .unwrap();
        assert!(rig.daemon.stop_through_link(&uid).await);
        let read = next(&mut played.lines).await;
        assert!(matches!(read, Some(ToHost::Stop { .. })), "{read:?}");
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 5, "code": 0}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 5 }));
        let old = pid_in(&played.dir, "stub.pid");
        stop(&played.dir);
        gone(old).await;
        assert_eq!(
            mail_from_another_run(&rig.daemon, &uid).await,
            protocol::ipc::MailState::Waiting
        );
    }

    /// **A Claude menu entry names no default effort** (decision 345): Claude Code reports none, and the level a run
    /// takes when none is chosen comes from the person's own settings or the model's, which the daemon does not know.
    /// So an app says "Default" and marks no level, for every model, the ones Claude Code's documentation names too.
    #[test]
    fn a_claude_entry_names_no_default_effort() {
        for resolved in [
            "claude-opus-5-5",
            "claude-sonnet-5-5",
            "claude-haiku-5-5",
            "claude-fable-5-2",
            "claude-opus-4-7",
            "claude-fable-5-1",
        ] {
            let entry = &menus(&[serde_json::json!({"value": "m", "displayName": "M",
                "resolvedModel": resolved, "supportedEffortLevels": ["low", "medium", "high"]})])
            .models[0];
            assert_eq!(entry.default_effort, None, "{resolved}");
        }
    }

    /// **A relaunch names the mode the run was in**, Full Access included: a run whose claude ended on
    /// its own starts again in that mode, so a new claude does not start in the person's own default, which can be
    /// wider or narrower, also when that default is Full Access and the person had turned the run down from
    /// it. A mode the apps do not offer is named to no claude. The apps then read the mode the new claude reports.
    #[tokio::test]
    async fn a_relaunch_names_the_mode_the_run_was_in() {
        let _env = crate::ProcessEnvRead::take();
        for (started, kept, named) in [
            (None, "plan", Some("plan")),
            (None, "default", Some("default")),
            (None, "acceptEdits", Some("acceptEdits")),
            (None, "bypassPermissions", Some("bypassPermissions")),
            (None, "dontAsk", None),
            (Some("bypassPermissions"), "default", Some("default")),
        ] {
            let rig = relaunch_rig();
            let ended = ended_in_mode(&rig, started, Some(kept)).await;
            let uid = ended.uid.clone();
            assert_eq!(
                summary(&rig.daemon, &uid)
                    .await
                    .permission_mode
                    .map(|fact| fact.value),
                Some(kept.to_string())
            );
            let old = pid_in(&ended.dir, "stub.pid");
            let (sent, mut played) = tokio::join!(
                send_as_app(&rig.daemon, &uid, "r-mode", "carry on"),
                async {
                    let mut played = play_relaunched(&ended.dir, old).await;
                    let ToHost::Start { uuid, options, .. } = played.start.clone() else {
                        panic!("not a start: {:?}", played.start);
                    };
                    assert_eq!(
                        options.permission_mode.as_deref(),
                        named,
                        "kept {kept}, started {started:?}"
                    );
                    say(
                        &mut played.write,
                        serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                                           "status": "done", "initialize": initialize_answer()}),
                    )
                    .await;
                    assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
                    played
                }
            );
            assert!(matches!(sent, SendTextResult::Sent { .. }), "{sent:?}");
            let reported = named.unwrap_or("default");
            let mut resumed = init_in(&rig.root);
            resumed["uuid"] = "9d1f0000-0000-4000-8000-0000000002a2".into();
            resumed["permissionMode"] = reported.into();
            sdk(&mut played.write, 3, resumed).await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
            assert_eq!(
                summary(&rig.daemon, &uid)
                    .await
                    .permission_mode
                    .map(|fact| fact.value),
                Some(reported.to_string()),
                "kept {kept}: the apps read the mode the new claude reports"
            );
            say(
                &mut played.write,
                serde_json::json!({"type": "exited", "seq": 4, "signal": "SIGKILL"}),
            )
            .await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 4 }));
            stop(&played.dir);
        }
    }

    /// **Decision 210: a host recorded before this boot is not consulted.** A run whose host was
    /// recorded in an earlier boot, whose numbers mean nothing now, ends on its own while that
    /// host's pid still runs here; the next message relaunches it all the same.
    #[tokio::test]
    async fn a_host_recorded_before_this_boot_is_not_consulted() {
        let _env = crate::ProcessEnvRead::take();
        let rig = relaunch_rig();
        let mut played = live_run_on(&rig, &rig.root.join("stub-host")).await;
        let uid = played.uid.clone();
        sdk(&mut played.write, 3, init_in(&rig.root)).await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        rusqlite::Connection::open(rig.root.join("events.db"))
            .unwrap()
            .execute(
                "UPDATE run_hosts SET boot_sec = 1, boot_usec = 0 WHERE session_uid = ?1",
                [&uid],
            )
            .unwrap();
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 4, "code": 1}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 4 }));
        let old = pid_in(&played.dir, "stub.pid");
        assert!(running(old), "the old host's pid still runs");
        let dir = played.dir.clone();
        drop(played);
        let (sent, relaunched) =
            tokio::join!(send_as_app(&rig.daemon, &uid, "r-boot", "hello"), async {
                let mut played = play_relaunched(&dir, old).await;
                let uuid = played.start_uuid();
                say(
                    &mut played.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                                       "status": "done", "initialize": initialize_answer()}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
                played
            });
        // SAFETY: kill(2) of the old stand-in host this test started, by its recorded pid.
        unsafe { libc::kill(old, libc::SIGTERM) };
        stop(&relaunched.dir);
        assert!(matches!(sent, SendTextResult::Sent { .. }), "{sent:?}");
    }

    /// **Decision 210: two messages at once relaunch the run once.** Both read the run as one
    /// to relaunch; one write lets only one of them move it to `starting`, so exactly one is
    /// sent, the other refused with nothing sent, and only the sent one's words are filed.
    #[tokio::test]
    async fn two_messages_at_once_relaunch_the_run_once() {
        let _env = crate::ProcessEnvRead::take();
        let rig = relaunch_rig();
        let ended = ended_on_its_own(&rig).await;
        let uid = ended.uid.clone();
        let old = pid_in(&ended.dir, "stub.pid");
        let (a, b, played) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-a", "one"),
            send_as_app(&rig.daemon, &uid, "r-b", "two"),
            async {
                let mut played = play_relaunched(&ended.dir, old).await;
                let uuid = played.start_uuid();
                say(
                    &mut played.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                                       "status": "done", "initialize": initialize_answer()}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
                played
            }
        );
        stop(&played.dir);
        let sent: Vec<&str> = [(&a, "one"), (&b, "two")]
            .into_iter()
            .filter(|(answer, _)| matches!(answer, SendTextResult::Sent { .. }))
            .map(|(_, text)| text)
            .collect();
        assert_eq!(sent.len(), 1, "{a:?}; {b:?}");
        assert_eq!(words(&rig, &uid), ["fix the tests", sent[0]]);
    }

    /// The run's uid in `fixtures/claude/hosted-relaunch-wire.json`, written in place of the
    /// one ccd minted.
    const RELAUNCH_UID: &str = "01K1B3XQ8ZC0DE5FGH7RE1A0CH";
    const HOSTED_RELAUNCH: &str =
        include_str!("../../../fixtures/claude/hosted-relaunch-wire.json");
    const REGENERATE_HOSTED_RELAUNCH: &str =
        "cargo test -p ccd --bin ccd -- --ignored regenerate_the_hosted_relaunch_fixture";

    /// **Decision 210 G2: a run a message relaunched, as the apps are sent it, and this file is
    /// what this build sends.** `fixtures/claude/hosted-relaunch-wire.json` is the apps' pin:
    /// the run once its claude ended on its own (`session_hosted_relaunchable`, `relaunchable`
    /// true), the run live again after the person's message (`session_hosted_relaunched`, the
    /// field left out), and its events across both launches (`session_hosted_relaunched_events`:
    /// the end with its reason, the message with its request id, the resumed start). Gate one
    /// reads the committed bytes; gate two re-derives the file and requires the same bytes.
    #[tokio::test]
    async fn the_hosted_relaunch_fixture_is_what_this_build_emits() {
        let _env = crate::ProcessEnvRead::take();
        let committed: serde_json::Value =
            serde_json::from_str(HOSTED_RELAUNCH).expect("the fixture must be JSON");
        let summary = |key: &str| -> protocol::event::SessionSummary {
            serde_json::from_value(committed[key].clone()).expect("a summary the apps decode")
        };
        assert!(summary("session_hosted_relaunchable").relaunchable);
        assert_eq!(
            committed["session_hosted_relaunched"].get("relaunchable"),
            None,
            "left out when false"
        );
        let events: Vec<protocol::event::Event> =
            serde_json::from_value(committed["session_hosted_relaunched_events"].clone())
                .expect("Events the apps decode");
        let payloads = |kind: EventKind, key: &str| -> Vec<serde_json::Value> {
            events
                .iter()
                .filter(|event| event.kind == kind)
                .map(|event| event.payload[key].clone())
                .collect()
        };
        assert_eq!(
            payloads(EventKind::SessionEnd, "reason"),
            [serde_json::json!(PROCESS_ENDED)]
        );
        assert_eq!(
            payloads(EventKind::SessionStart, "source"),
            [serde_json::json!("startup"), serde_json::json!("resume")]
        );
        assert!(events
            .iter()
            .any(|event| event.kind == EventKind::UserMessage
                && event.payload["text"] == "carry on"
                && event.payload["request_id"] == "r-again"));
        let derived = hosted_relaunch().await;
        assert_eq!(
            derived, committed,
            "the committed hosted relaunch no longer matches what this build emits. \
             Regenerate it: {REGENERATE_HOSTED_RELAUNCH}"
        );
        assert_eq!(
            HOSTED_RELAUNCH,
            format!("{}\n", serde_json::to_string_pretty(&derived).unwrap()),
            "the committed bytes are not this build's rendering of them (a reformat, or an edit \
             by hand). Regenerate it: {REGENERATE_HOSTED_RELAUNCH}"
        );
    }

    /// Rewrite `fixtures/claude/hosted-relaunch-wire.json` with what this build sends.
    #[tokio::test]
    #[ignore = "generator, not a gate"]
    async fn regenerate_the_hosted_relaunch_fixture() {
        let _env = crate::ProcessEnvRead::take();
        let wire = serde_json::to_string_pretty(&hosted_relaunch().await).unwrap();
        std::fs::write(
            concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../../fixtures/claude/hosted-relaunch-wire.json"
            ),
            wire + "\n",
        )
        .unwrap();
    }

    /// A run on a stand-in host whose claude ended on its own ([`ended_on_its_own`]), then
    /// relaunched by the person's message "carry on" (`r-again`), its resumed claude's init
    /// played: the fleet's summary at each, and the run's events as the wire delivers them.
    /// Pinned: the run's uid [`RELAUNCH_UID`], the start's uuid [`CLEAR_START`], the message's
    /// [`CLEAR_SAY`], the dead host's pid in its end's id, and each clock read [`CLEAR_AT`].
    async fn hosted_relaunch() -> serde_json::Value {
        let rig = relaunch_rig();
        let ended = ended_on_its_own(&rig).await;
        let uid = ended.uid.clone();
        let start = ended.start_uuid();
        let relaunchable = pinned_summary(
            &summary(&rig.daemon, &uid).await,
            &uid,
            RELAUNCH_UID,
            &rig.root,
        );
        let old = pid_in(&ended.dir, "stub.pid");
        let (sent, mut played) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-again", "carry on"),
            async {
                let mut played = play_relaunched(&ended.dir, old).await;
                let uuid = played.start_uuid();
                say(
                    &mut played.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                                       "status": "done", "initialize": initialize_answer()}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
                played
            }
        );
        assert!(matches!(sent, SendTextResult::Sent { .. }), "{sent:?}");
        let mut resumed = init_in(&rig.root);
        resumed["uuid"] = "9d1f0000-0000-4000-8000-0000000002a1".into();
        sdk(&mut played.write, 3, resumed).await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        let relaunched = pinned_summary(
            &summary(&rig.daemon, &uid).await,
            &uid,
            RELAUNCH_UID,
            &rig.root,
        );
        let events = rig
            .daemon
            .db
            .events_after(uid.clone(), 0, 10_000)
            .await
            .unwrap();
        stop(&played.dir);
        let message = send_uuid(&uid, "r-again");
        let rendered = serde_json::to_string(&events)
            .unwrap()
            .replace(&uid, RELAUNCH_UID)
            .replace(&start, CLEAR_START)
            .replace(&message, CLEAR_SAY);
        let mut events: serde_json::Value = serde_json::from_str(&rendered).unwrap();
        let ended_as = format!("exit:{RELAUNCH_UID}:");
        for event in events.as_array_mut().unwrap() {
            let ts = &mut event["ts"];
            assert!(
                ts.as_str()
                    .and_then(protocol::time::unix_ms_from_rfc3339)
                    .is_some(),
                "ts was expected to be a clock read, and is {ts}"
            );
            *ts = CLEAR_AT.into();
            let id = event["source_event_id"].as_str().unwrap_or_default();
            if let Some(pid) = id.strip_prefix(&ended_as) {
                assert!(
                    !pid.is_empty() && pid.bytes().all(|b| b.is_ascii_digit()),
                    "{id}"
                );
                event["source_event_id"] = format!("{ended_as}4242").into();
            }
        }
        serde_json::json!({
            "session_hosted_relaunchable": relaunchable,
            "session_hosted_relaunched": relaunched,
            "session_hosted_relaunched_events": events,
        })
    }

    /// **Decision 210 G1 (ii): a run that was live when the Mac restarted is relaunched.** Its
    /// host, recorded in a boot before this one, is gone; the watch ends the run with the
    /// reason, and the next message relaunches it without consulting the old group, whose
    /// number means nothing now.
    #[tokio::test]
    async fn a_run_live_before_a_restart_is_relaunched_by_a_message() {
        let _env = crate::ProcessEnvRead::take();
        let rig = relaunch_rig();
        let mut played = live_run_on(&rig, &rig.root.join("stub-host")).await;
        let uid = played.uid.clone();
        sdk(&mut played.write, 3, init_in(&rig.root)).await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        rusqlite::Connection::open(rig.root.join("events.db"))
            .unwrap()
            .execute(
                "UPDATE run_hosts SET boot_sec = 1, boot_usec = 0 WHERE session_uid = ?1",
                [&uid],
            )
            .unwrap();
        let old = pid_in(&played.dir, "stub.pid");
        stop(&played.dir);
        gone(old).await;
        drop(played.lines);
        end_if_host_gone(&rig.daemon, &uid).await;
        assert_eq!(
            ends(&rig, &uid),
            [serde_json::json!({"exit_code": null, "reason": PROCESS_ENDED})]
        );
        let (sent, played) = tokio::join!(
            send_as_app(&rig.daemon, &uid, "r-after", "where were we"),
            async {
                let mut played = play_relaunched(&played.dir, old).await;
                let uuid = played.start_uuid();
                say(
                    &mut played.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                                       "status": "done", "initialize": initialize_answer()}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
                played
            }
        );
        assert!(matches!(sent, SendTextResult::Sent { .. }), "{sent:?}");
        stop(&played.dir);
    }

    /// **A turn the end of a sandbox's run cut is ended with it, as interrupted.** A sandbox that kept only its files
    /// across a pause finds its host gone mid-turn: its end alone leaves the turn running for ever, and a move waits
    /// for it. At home a run's end is left as it is.
    #[tokio::test]
    async fn a_turn_cut_by_a_sandbox_runs_end_is_filed_interrupted() {
        let _env = crate::ProcessEnvRead::take();
        for sandboxed in [true, false] {
            let rig = relaunch_rig();
            let mut played = live_run_on(&rig, &rig.root.join("stub-host")).await;
            let uid = played.uid.clone();
            if sandboxed {
                let sandbox = crate::sandbox::Sandbox {
                    session_uid: uid.clone(),
                    secret: "secret".into(),
                };
                assert!(rig.daemon.sandbox.set(sandbox).is_ok());
            }
            sdk(&mut played.write, 3, init_in(&rig.root)).await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
            rig.daemon
                .ingest(PendingEvent::new(
                    &SessionKey::new(&uid, &uid),
                    EventKind::SessionStart,
                    serde_json::json!({}),
                    Source::Daemon,
                ))
                .await
                .unwrap();
            assert!(rig.daemon.db.turn_running(uid.clone()).await.unwrap());
            rusqlite::Connection::open(rig.root.join("events.db"))
                .unwrap()
                .execute(
                    "UPDATE run_hosts SET boot_sec = 1, boot_usec = 0 WHERE session_uid = ?1",
                    [&uid],
                )
                .unwrap();
            let old = pid_in(&played.dir, "stub.pid");
            stop(&played.dir);
            gone(old).await;
            drop(played.lines);
            end_if_host_gone(&rig.daemon, &uid).await;
            let tail: Vec<(String, serde_json::Value)> = stored(&rig, &uid)
                .into_iter()
                .rev()
                .take(2)
                .map(|event| {
                    (
                        event["kind"].as_str().unwrap().to_string(),
                        event["payload"].clone(),
                    )
                })
                .collect();
            assert_eq!(tail[0].0, "session_end", "sandboxed {sandboxed}: {tail:?}");
            if sandboxed {
                assert_eq!(tail[1].0, "turn_complete", "{tail:?}");
                assert_eq!(tail[1].1["terminal_reason"], "aborted_streaming");
                assert!(!rig.daemon.db.turn_running(uid.clone()).await.unwrap());
            } else {
                assert_ne!(tail[1].0, "turn_complete", "{tail:?}");
                assert!(rig.daemon.db.turn_running(uid.clone()).await.unwrap());
            }
        }
    }

    /// **A sandbox's run whose agent ended by itself carries on, as one a move stopped.** A sandbox that kept only its
    /// files across a pause (Daytona, Vercel), or whose agent exited, finds its host gone. The session lives in its
    /// sandbox until the person ends it, so it reads live until its next message, with End and Move, not Remove. End
    /// ends it, relaunchable as any run End run ended. At home such a run reads ended, as before.
    #[tokio::test]
    async fn a_sandbox_run_whose_agent_ended_by_itself_carries_on() {
        let _env = crate::ProcessEnvRead::take();
        for sandboxed in [true, false] {
            let rig = relaunch_rig();
            let mut played = live_run_on(&rig, &rig.root.join("stub-host")).await;
            let uid = played.uid.clone();
            if sandboxed {
                let sandbox = crate::sandbox::Sandbox {
                    session_uid: uid.clone(),
                    secret: "secret".into(),
                };
                assert!(rig.daemon.sandbox.set(sandbox).is_ok());
            }
            sdk(&mut played.write, 3, init_in(&rig.root)).await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
            let db = rusqlite::Connection::open(rig.root.join("events.db")).unwrap();
            db.execute(
                "UPDATE run_hosts SET boot_sec = 1, boot_usec = 0 WHERE session_uid = ?1",
                [&uid],
            )
            .unwrap();
            // Where a move left it: the place its activation, or its move home, records.
            db.execute(
                "INSERT INTO session_place(session_uid, here, at, epoch, arrived_seq, frozen_seq, last_move, last_stage)
                 VALUES (?1, 1, ?2, 1, 0, 0, 'm-moved', 'active')",
                rusqlite::params![uid, if sandboxed { "E2B" } else { "home" }],
            )
            .unwrap();
            let old = pid_in(&played.dir, "stub.pid");
            stop(&played.dir);
            gone(old).await;
            drop(played.lines);
            end_if_host_gone(&rig.daemon, &uid).await;
            let read = || async {
                let listed = rig.daemon.sessions().await.unwrap();
                let session = listed
                    .into_iter()
                    .find(|session| session.session_uid == uid)
                    .expect("the run is listed");
                (session.lifecycle, session.relaunchable)
            };
            let expected = if sandboxed {
                (Lifecycle::Live, false)
            } else {
                (Lifecycle::Exited, true)
            };
            assert_eq!(read().await, expected, "sandboxed {sandboxed}");
            if sandboxed {
                assert_eq!(
                    rig.daemon.stop_run(&uid).await,
                    protocol::ws::StopRunResult::AlreadyEnded
                );
                assert_eq!(read().await, (Lifecycle::Exited, true), "ended by End");
            }
        }
    }

    /// **Decision 210 G3: the runs a message does not relaunch, each with nothing spawned.**
    /// A run End run ended is not among them: it reads `relaunchable`. A run whose old host still
    /// has its group refuses it as still ending and stays `exited`; a relaunch whose host cannot be spawned
    /// is put back `exited`, nothing sent.
    #[tokio::test]
    async fn a_message_relaunches_no_other_ended_run() {
        let _env = crate::ProcessEnvRead::take();
        let rig = relaunch_rig();
        let mut stopped = live_run_on(&rig, &rig.root.join("stub-host")).await;
        sdk(&mut stopped.write, 3, init_in(&rig.root)).await;
        assert_eq!(next(&mut stopped.lines).await, Some(ToHost::Ack { seq: 3 }));
        assert_eq!(
            rig.daemon.stop_run(&stopped.uid).await,
            StopRunResult::Stopping
        );
        assert!(matches!(
            next(&mut stopped.lines).await,
            Some(ToHost::Stop { .. })
        ));
        say(
            &mut stopped.write,
            serde_json::json!({"type": "exited", "seq": 4, "code": 1}),
        )
        .await;
        assert_eq!(next(&mut stopped.lines).await, Some(ToHost::Ack { seq: 4 }));
        assert!(summary(&rig.daemon, &stopped.uid).await.relaunchable);
        stop(&stopped.dir);

        let rig = relaunch_rig();
        let mut alive = live_run_on(&rig, &rig.root.join("stub-host")).await;
        sdk(&mut alive.write, 3, init_in(&rig.root)).await;
        assert_eq!(next(&mut alive.lines).await, Some(ToHost::Ack { seq: 3 }));
        say(
            &mut alive.write,
            serde_json::json!({"type": "exited", "seq": 4, "code": 1}),
        )
        .await;
        assert_eq!(next(&mut alive.lines).await, Some(ToHost::Ack { seq: 4 }));
        assert_eq!(
            send_as_app(&rig.daemon, &alive.uid, "r-2", "hello").await,
            SendTextResult::Refused {
                reason: "This session is still ending; nothing was sent. Try again in a moment."
                    .into()
            },
            "its host still runs"
        );
        assert_eq!(kept(&rig, &alive.uid).0, "exited");
        let old = pid_in(&alive.dir, "stub.pid");
        stop(&alive.dir);
        gone(old).await;
        std::fs::remove_file(rig.root.join("stub-host")).unwrap();
        let refused = send_as_app(&rig.daemon, &alive.uid, "r-3", "hello").await;
        assert!(
            matches!(&refused, SendTextResult::Refused { reason }
                if reason.starts_with("This session could not start again")),
            "{refused:?}"
        );
        assert_eq!(kept(&rig, &alive.uid).0, "exited", "put back as it was");
        assert!(summary(&rig.daemon, &alive.uid).await.relaunchable);
    }

    /// **A run whose claude ended on its own while a process it started lives on is relaunched by the next
    /// message, beside that process.** Its host is gone but its group still has that member: the message is sent,
    /// the run is `live` on a new host, and the process runs on.
    #[tokio::test]
    async fn a_message_relaunches_a_run_beside_a_process_its_claude_left_running() {
        let _env = crate::ProcessEnvRead::take();
        let rig = relaunch_rig();
        let host = stub_host_with_child(&rig);
        let mut played = live_run_on(&rig, &host).await;
        let uid = played.uid.clone();
        sdk(&mut played.write, 3, init_in(&rig.root)).await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 3 }));
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 4, "code": 0}),
        )
        .await;
        assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 4 }));
        let child = pid_in(&played.dir, "child.pid");
        let old = pid_in(&played.dir, "stub.pid");
        stop(&played.dir);
        gone(old).await;
        let Played {
            dir, lines, write, ..
        } = played;
        drop((lines, write));
        assert!(
            running(child),
            "the process claude started outlives its host"
        );
        let (sent, played) = tokio::join!(send_as_app(&rig.daemon, &uid, "r-1", "go on"), async {
            let mut played = play_relaunched(&dir, old).await;
            let ToHost::Start { uuid, .. } = played.start.clone() else {
                panic!("not a start: {:?}", played.start);
            };
            say(
                &mut played.write,
                serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                                   "status": "done", "initialize": initialize_answer()}),
            )
            .await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
            played
        });
        let alive = running(child);
        if alive {
            // SAFETY: kill(2) of the test's own stand-in child.
            unsafe { libc::kill(child, libc::SIGKILL) };
        }
        assert_eq!(
            sent,
            SendTextResult::Sent {
                matched: "go on".into()
            }
        );
        assert!(alive, "the process claude left running runs on");
        assert_eq!(kept(&rig, &uid).0, "live");
        stop(&played.dir);
    }

    /// **Decision 210 G3: a relaunch claude refuses leaves the run relaunchable.** The host's
    /// refusal puts the run back `exited` with the host's detail in the answer, and the host's
    /// own `exited` is acknowledged so it ends; the next message relaunches again.
    #[tokio::test]
    async fn a_refused_relaunch_leaves_the_run_relaunchable() {
        let _env = crate::ProcessEnvRead::take();
        let rig = relaunch_rig();
        let ended = ended_on_its_own(&rig).await;
        let uid = ended.uid.clone();
        let old = pid_in(&ended.dir, "stub.pid");
        let (refused, mut played) =
            tokio::join!(send_as_app(&rig.daemon, &uid, "r-no", "carry on"), async {
                let mut played = play_relaunched(&ended.dir, old).await;
                let uuid = played.start_uuid();
                say(
                    &mut played.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                                       "status": "refused", "detail": "no such session"}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
                played
            });
        assert_eq!(
            refused,
            SendTextResult::Refused {
                reason: "Claude did not start again (no such session); nothing was sent.".into()
            }
        );
        assert_eq!(kept(&rig, &uid).0, "exited");
        say(
            &mut played.write,
            serde_json::json!({"type": "exited", "seq": 3, "code": 1}),
        )
        .await;
        assert_eq!(
            next(&mut played.lines).await,
            Some(ToHost::Ack { seq: 3 }),
            "the refused relaunch's host is let end"
        );
        let again = pid_in(&played.dir, "stub.pid");
        stop(&played.dir);
        gone(again).await;
        assert!(summary(&rig.daemon, &uid).await.relaunchable);
        let (sent, played) =
            tokio::join!(send_as_app(&rig.daemon, &uid, "r-yes", "carry on"), async {
                let mut played = play_relaunched(&played.dir, again).await;
                let uuid = played.start_uuid();
                say(
                    &mut played.write,
                    serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                                       "status": "done", "initialize": initialize_answer()}),
                )
                .await;
                assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
                played
            });
        assert!(matches!(sent, SendTextResult::Sent { .. }), "{sent:?}");
        stop(&played.dir);
    }

    /// **Decision 210: a second message while a relaunch runs is refused**, so a run is
    /// relaunched exactly once.
    #[tokio::test]
    async fn a_second_message_meets_the_relaunch_starting() {
        let _env = crate::ProcessEnvRead::take();
        let rig = relaunch_rig();
        let ended = ended_on_its_own(&rig).await;
        let uid = ended.uid.clone();
        let old = pid_in(&ended.dir, "stub.pid");
        let (first, second) = tokio::join!(send_as_app(&rig.daemon, &uid, "r-a", "one"), async {
            let mut played = play_relaunched(&ended.dir, old).await;
            let second = send_as_app(&rig.daemon, &uid, "r-b", "two").await;
            let uuid = played.start_uuid();
            say(
                &mut played.write,
                serde_json::json!({"type": "outcome", "seq": 2, "uuid": uuid,
                                   "status": "done", "initialize": initialize_answer()}),
            )
            .await;
            assert_eq!(next(&mut played.lines).await, Some(ToHost::Ack { seq: 2 }));
            stop(&played.dir);
            second
        });
        assert!(matches!(first, SendTextResult::Sent { .. }), "{first:?}");
        assert_eq!(
            second,
            SendTextResult::Refused {
                reason: "This session isn’t running, so nothing was sent.".into()
            }
        );
    }

    /// **Decision 210 G6: a real claude killed with a card open is relaunched by the person's
    /// next message** (app-qa's rig, two prompts). Prompt 1 asks claude to remember a word and
    /// to write a file, so a card is open; claude's own process, its host's child, is then
    /// killed with the card open, its host still connected. Prompt 2, sent as the app sends it,
    /// relaunches the run; the card the relaunched claude asks is filed and allowed from the
    /// app, so its file is written if the answer reaches claude. Printed (`G6R:`): the end, the
    /// send's answer and how long it took, the relaunched card and its file, whether claude's
    /// reply names the word, the session ids and the mode after. Then End run, as G2.
    #[tokio::test]
    #[ignore = "needs the built agent host and a signed-in claude: CODECONNECT_TEST_AGENT_HOST, CODECONNECT_TEST_REAL_CLAUDE, CODECONNECT_TEST_RIG_DIR"]
    async fn a_real_claude_killed_with_a_card_open_is_relaunched_by_the_next_message() {
        let word = "heliotrope";
        let first = format!(
            "Remember the word {word}. Then use the Bash tool to run exactly one command, then say \
             done. The command, once: echo one > g6r-first.txt"
        );
        let (rig, uid, host_pid) = real_claude_run("g6r", &first).await;
        let card = first_card(&rig, &uid).await;
        let before = summary(&rig.daemon, &uid).await.claude_session_id;
        let claude = std::process::Command::new("/usr/bin/pgrep")
            .args(["-P", &host_pid.to_string()])
            .output()
            .ok()
            .and_then(|listed| {
                String::from_utf8_lossy(&listed.stdout)
                    .lines()
                    .next()?
                    .trim()
                    .parse::<i32>()
                    .ok()
            });
        if let Some(claude) = claude {
            // SAFETY: kill(2) of the claude this test's run started, its host's child.
            unsafe { libc::kill(claude, libc::SIGKILL) };
        }
        for _ in 0..200 {
            if kept(&rig, &uid).0 == "exited" {
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        let host_gone = gone_within(host_pid, Duration::from_secs(10)).await;
        println!(
            "G6R: a card {}; claude {claude:?} killed; the end {:?}; relaunchable {}; host gone {host_gone}",
            card.is_some(),
            ends(&rig, &uid).last(),
            summary(&rig.daemon, &uid).await.relaunchable
        );
        let second = "What was the word I asked you to remember? Reply with it, then use the Bash \
                      tool to run exactly one command, then say done. The command, once: echo two \
                      > g6r-second.txt";
        let asked = Instant::now();
        let sent = send_as_app(&rig.daemon, &uid, "g6r-2", second).await;
        println!(
            "G6R: prompt 2 {sent:?} in {:.1} s",
            asked.elapsed().as_secs_f64()
        );
        let mut relaunched_card = None;
        for _ in 0..1200 {
            let open = cards(&rig.daemon, &uid).await.1;
            relaunched_card = stored(&rig, &uid).into_iter().rev().find_map(|event| {
                let card = &event["payload"]["card"];
                let id = card["request_id"].as_str()?;
                let hash = card["payload_hash"].as_str()?;
                (event["kind"] == "approval_request" && open.iter().any(|open| open == id))
                    .then(|| (id.to_string(), hash.to_string()))
            });
            if relaunched_card.is_some() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        let allowed = allow_from_app(&rig, &uid, &relaunched_card).await;
        let mut written = false;
        for _ in 0..600 {
            written = rig.root.join("g6r-second.txt").exists();
            if written {
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        let replied = stored(&rig, &uid).iter().any(|event| {
            event["kind"] == "agent_message"
                && event["payload"].to_string().to_lowercase().contains(word)
        });
        let after = summary(&rig.daemon, &uid).await;
        println!(
            "G6R: the relaunched card {:?} (the first {:?}); allowed {allowed:?}; g6r-second.txt written {written}",
            relaunched_card.as_ref().map(|card| &card.0),
            card.as_ref().map(|card| &card.0)
        );
        println!(
            "G6R: the reply names the word {replied}; session {before:?} → {:?}; mode after {:?}",
            after.claude_session_id,
            after.permission_mode.map(|fact| fact.value)
        );
        let new_host = read_host_file(&run_dir(&rig.root, &uid).join("host.json"))
            .map_or(host_pid, |record| record.host_pid);
        let (stopping, ended, host_gone, left) = end_real_run(&rig, &uid, new_host).await;
        println!("G6R: End run {stopping:?}; ended {ended}; host gone {host_gone}; left in its group {left:?}");
        assert!(matches!(sent, SendTextResult::Sent { .. }), "{sent:?}");
        assert_eq!(stopping, StopRunResult::Stopping);
        assert!(
            ended && host_gone && left.is_empty(),
            "ended {ended}, host gone {host_gone}, left in its group {left:?}"
        );
    }

    /// The run `uid`'s first card, once claude has asked: its request id and the hash an
    /// app answers it with, as its `approval_request` carries them. Waits 120 s at most.
    async fn first_card(rig: &Rig, uid: &str) -> Option<(String, String)> {
        for _ in 0..1200 {
            let asked = stored(rig, uid)
                .into_iter()
                .find(|event| event["kind"] == "approval_request");
            if let Some(event) = asked {
                let card = &event["payload"]["card"];
                return Some((
                    card["request_id"].as_str()?.to_string(),
                    card["payload_hash"].as_str()?.to_string(),
                ));
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        None
    }

    /// The app's Allow of the card `card` of the run `uid`, from an iPhone.
    async fn allow_from_app(
        rig: &Rig,
        uid: &str,
        card: &Option<(String, String)>,
    ) -> Option<AnswerResult> {
        let (request_id, hash) = card.as_ref()?;
        Some(
            rig.daemon
                .answer(
                    request_id,
                    hash,
                    AnswerDecision::Allow,
                    Some(uid),
                    AnsweredOn::Iphone,
                )
                .await,
        )
    }

    /// What G9's command wrote into the run's folder, `rang.txt`, if it ran. A command that
    /// writes asks for permission; one that only reads runs without a card.
    fn rang(rig: &Rig) -> Option<String> {
        std::fs::read_to_string(rig.root.join("rang.txt")).ok()
    }

    /// The members of the process group `group`, each its pid and command, as pgrep
    /// lists them.
    fn group_members(group: i32) -> Vec<String> {
        std::process::Command::new("/usr/bin/pgrep")
            .args(["-a", "-l", "-f", "-g", &group.to_string()])
            .output()
            .map(|listed| {
                String::from_utf8_lossy(&listed.stdout)
                    .lines()
                    .map(str::to_string)
                    .collect()
            })
            .unwrap_or_default()
    }

    /// Wait up to 10 s for the process group `group` to have no member: none left, or
    /// each one still there, named before the group is ended.
    async fn left_in_group(group: i32) -> Vec<String> {
        if gone_within(-group, Duration::from_secs(10)).await {
            return Vec::new();
        }
        let left = group_members(group);
        // SAFETY: kill(2) of a process group this test's run started.
        unsafe { libc::kill(-group, libc::SIGKILL) };
        left
    }

    /// End run on the run `uid`, as G2 sends it: the answer, whether the run then ended
    /// `exited` within 20 s, whether its host `host_pid` is gone, and what is left in its
    /// group ([`left_in_group`]).
    async fn end_real_run(
        rig: &Rig,
        uid: &str,
        host_pid: i32,
    ) -> (StopRunResult, bool, bool, Vec<String>) {
        let answer = rig.daemon.stop_run(uid).await;
        let mut ended = false;
        for _ in 0..200 {
            let lifecycle = rig
                .daemon
                .db
                .hosted_link(uid.to_string())
                .await
                .unwrap()
                .unwrap()
                .lifecycle;
            if lifecycle == Lifecycle::Exited {
                ended = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        let host_gone = gone_within(host_pid, Duration::from_secs(5)).await;
        (answer, ended, host_gone, left_in_group(host_pid).await)
    }

    /// **B6 G9 (a): an allowed command, and a message while it runs, with a real claude**
    /// (app-qa's rig). claude asks to run a Bash command that sleeps 8 s, then writes a
    /// file in the run's folder (a command that only reads runs without a card); the
    /// iPhone's Allow is `Applied`; a message sent 2 s later, before the file is written, is
    /// `sent` and filed once; the command writes what it was asked to; the run settles with
    /// no card open, and claude got the message once ([`transcript_counts`]: sent while the
    /// command runs, it reaches claude with the command's result). Then End run, as G2.
    /// Ignored and gated as G2 is.
    #[tokio::test]
    #[ignore = "needs the built agent host and a signed-in claude: CODECONNECT_TEST_AGENT_HOST, CODECONNECT_TEST_REAL_CLAUDE, CODECONNECT_TEST_RIG_DIR"]
    async fn a_real_claude_runs_an_allowed_command_while_a_message_waits() {
        let prompt = "Use the Bash tool to run exactly this command, once: sleep 8 && echo $((6*7))-rang > rang.txt";
        let message = "Then say goodbye in one word.";
        let (rig, uid, host_pid) = real_claude_run("g9a", prompt).await;
        let card = first_card(&rig, &uid).await;
        let answer = allow_from_app(&rig, &uid, &card).await;
        // While the command sleeps.
        tokio::time::sleep(Duration::from_secs(2)).await;
        let written_before = rang(&rig);
        let sent = send_as_app(&rig.daemon, &uid, "g9a-1", message).await;
        let settled = settled_after_words(&rig, &uid).await;
        let written = rang(&rig);
        let open = cards(&rig.daemon, &uid).await;
        let config = PathBuf::from(std::env::var_os("CLAUDE_CONFIG_DIR").unwrap());
        let transcript = row_of(&rig, &uid)
            .0
            .and_then(|session_id| transcript_counts(&config, &session_id, &[message]));
        println!(
            "G9: allow: card {card:?}; answer {answer:?}; written before the message {written_before:?}; sent {sent:?}; settled {settled}; written {written:?}; open {open:?}; claude's transcript holds the message {transcript:?} times"
        );
        let (stopping, ended, host_gone, left) = end_real_run(&rig, &uid, host_pid).await;
        println!(
            "G9: allow: End run {stopping:?}; ended {ended}; host gone {host_gone}; left in its group {left:?}"
        );
        assert!(card.is_some(), "claude asked nothing");
        assert!(
            matches!(answer, Some(AnswerResult::Applied { .. })),
            "{answer:?}"
        );
        assert_eq!(
            written_before, None,
            "the command had written before the message was sent"
        );
        assert_eq!(
            sent,
            SendTextResult::Sent {
                matched: message.to_string()
            }
        );
        assert_eq!(
            words(&rig, &uid),
            vec![prompt.to_string(), message.to_string()],
            "each filed once, in order"
        );
        assert_eq!(
            written.as_deref(),
            Some("42-rang\n"),
            "the allowed command never wrote"
        );
        assert!(settled, "the run did not settle");
        assert_eq!(
            open,
            (Vec::<String>::new(), Vec::<String>::new()),
            "a card left open"
        );
        assert_eq!(transcript, Some(vec![1]), "claude got the message once");
        assert_eq!(stopping, StopRunResult::Stopping);
        assert!(
            ended && host_gone && left.is_empty(),
            "ended {ended}, host gone {host_gone}, left in its group {left:?}"
        );
    }

    /// **B6 G9 (b): End run with a card open, with a real claude.** claude asks to run a
    /// command, and the run is ended before anyone answers: it ends `exited`, the host and
    /// its group are gone, the card closes once with nobody having answered, nothing is
    /// left open, the command never ran, and an app's late Allow is refused. Ignored and
    /// gated as G2 is.
    #[tokio::test]
    #[ignore = "needs the built agent host and a signed-in claude: CODECONNECT_TEST_AGENT_HOST, CODECONNECT_TEST_REAL_CLAUDE, CODECONNECT_TEST_RIG_DIR"]
    async fn a_real_claude_ended_with_a_card_open_leaves_it_unanswered() {
        let prompt =
            "Use the Bash tool to run exactly this command, once: echo $((6*7))-rang > rang.txt";
        let (rig, uid, host_pid) = real_claude_run("g9b", prompt).await;
        let card = first_card(&rig, &uid).await;
        let (stopping, ended, host_gone, left) = end_real_run(&rig, &uid, host_pid).await;
        let closed: Vec<serde_json::Value> = stored(&rig, &uid)
            .into_iter()
            .filter(|event| event["kind"] == "approval_resolved")
            .map(|event| event["payload"].clone())
            .collect();
        let open = cards(&rig.daemon, &uid).await;
        let late = allow_from_app(&rig, &uid, &card).await;
        let written = rang(&rig);
        println!(
            "G9: end: card {card:?}; End run {stopping:?}; ended {ended}; host gone {host_gone}; left in its group {left:?}; closed {closed:?}; open {open:?}; late answer {late:?}; written {written:?}"
        );
        assert!(card.is_some(), "claude asked nothing");
        assert_eq!(stopping, StopRunResult::Stopping);
        assert!(
            ended && host_gone && left.is_empty(),
            "ended {ended}, host gone {host_gone}, left in its group {left:?}"
        );
        assert_eq!(closed.len(), 1, "closed once: {closed:?}");
        assert_eq!(closed[0]["resolved_by"], "timeout", "nobody answered");
        assert_eq!(closed[0]["answered_on"], serde_json::Value::Null);
        assert_eq!(
            open,
            (Vec::<String>::new(), Vec::<String>::new()),
            "a card left open"
        );
        assert!(
            matches!(late, Some(AnswerResult::Rejected { .. })),
            "{late:?}"
        );
        assert_eq!(written, None, "the command ran with nobody answering");
    }

    /// **B6 G9 (c): SIGTERM mid-command, with a real claude.** claude's allowed command,
    /// a shell that writes its pid and sleeps 60 s, is running when the host's group is
    /// sent SIGTERM: the host and the command's shell are gone within 10 s, and neither
    /// the host's group nor the shell's has a member left 10 s later. What is left is
    /// named, then ended by the pids and groups this run started. Ignored and gated as G2
    /// is.
    #[tokio::test]
    #[ignore = "needs the built agent host and a signed-in claude: CODECONNECT_TEST_AGENT_HOST, CODECONNECT_TEST_REAL_CLAUDE, CODECONNECT_TEST_RIG_DIR"]
    async fn a_real_claude_sent_sigterm_mid_command_leaves_nothing() {
        let prompt =
            "Use the Bash tool to run exactly this command, once: echo $$ > tool.pid && sleep 60";
        let (rig, uid, host_pid) = real_claude_run("g9c", prompt).await;
        let card = first_card(&rig, &uid).await;
        let answer = allow_from_app(&rig, &uid, &card).await;
        // The command's shell, once it has written its pid.
        let mut shell = None;
        for _ in 0..300 {
            shell = std::fs::read_to_string(rig.root.join("tool.pid"))
                .ok()
                .and_then(|text| text.trim().parse::<i32>().ok());
            if shell.is_some() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        // SAFETY: getpgid(2) only reads the group of the command's shell; getpgrp(2) this
        // test's own.
        let (shell_group, own_group) = unsafe {
            (
                shell
                    .map(|pid| libc::getpgid(pid))
                    .filter(|group| *group > 0),
                libc::getpgrp(),
            )
        };
        // SAFETY: kill(2) of the process group this test's host leads.
        unsafe { libc::kill(-host_pid, libc::SIGTERM) };
        let host_gone = gone_within(host_pid, Duration::from_secs(10)).await;
        let shell_gone = match shell {
            Some(pid) => gone_within(pid, Duration::from_secs(10)).await,
            None => false,
        };
        let host_group_left = left_in_group(host_pid).await;
        let shell_group_left = match shell_group {
            Some(group) if group != own_group && group != host_pid => left_in_group(group).await,
            _ => Vec::new(),
        };
        if let (false, Some(pid)) = (shell_gone, shell) {
            // SAFETY: kill(2) of the shell this test's claude started, by its pid.
            unsafe { libc::kill(pid, libc::SIGKILL) };
        }
        println!(
            "G9: sigterm: card {card:?}; answer {answer:?}; shell {shell:?} in group {shell_group:?}; host gone {host_gone}; shell gone {shell_gone}; left in the host's group {host_group_left:?}; left in the shell's group {shell_group_left:?}"
        );
        assert!(card.is_some(), "claude asked nothing");
        assert!(
            matches!(answer, Some(AnswerResult::Applied { .. })),
            "{answer:?}"
        );
        assert!(shell.is_some(), "the command never started");
        assert!(
            host_gone && shell_gone && host_group_left.is_empty() && shell_group_left.is_empty(),
            "host gone {host_gone}, shell gone {shell_gone}, left in the host's group {host_group_left:?}, left in the shell's group {shell_group_left:?}"
        );
    }

    /// **B6 part 2a G8e: a real claude's question answered from the app** (app-qa's rig).
    /// claude is asked to put one question with two options through AskUserQuestion. Its
    /// card is a question; the iPhone picks "Coffee" and the answer is `Applied`, not
    /// unconfirmed; claude's tool result holds that answer; the run settles with no card
    /// open. Then End run, as G2. Ignored and gated as G2 is.
    #[tokio::test]
    #[ignore = "needs the built agent host and a signed-in claude: CODECONNECT_TEST_AGENT_HOST, CODECONNECT_TEST_REAL_CLAUDE, CODECONNECT_TEST_RIG_DIR"]
    async fn a_real_claude_question_is_answered_from_the_app() {
        let prompt = "Use the AskUserQuestion tool once to ask me exactly this question, with exactly these two options and nothing else: question \"Tea or coffee?\", header \"Drink\", options \"Tea\" and \"Coffee\". Then tell me which one I picked.";
        let (rig, uid, host_pid) = real_claude_run("g8e", prompt).await;
        let card = first_card(&rig, &uid).await;
        let asked = stored(&rig, &uid)
            .into_iter()
            .find(|event| event["kind"] == "approval_request")
            .map(|event| event["payload"]["card"].clone());
        let coffee = asked.as_ref().and_then(|card| {
            card["tool_input"]["questions"][0]["options"]
                .as_array()?
                .iter()
                .position(|option| option["label"] == "Coffee")
        });
        let answer = match (&card, coffee) {
            (Some((request_id, hash)), Some(index)) => Some(
                rig.daemon
                    .answer(
                        request_id,
                        hash,
                        AnswerDecision::Answers {
                            answers: vec![protocol::ws::QuestionAnswer {
                                selected: vec![index as u32],
                                ..Default::default()
                            }],
                        },
                        Some(&uid),
                        AnsweredOn::Iphone,
                    )
                    .await,
            ),
            _ => None,
        };
        let settled = settled_after_words(&rig, &uid).await;
        let tool_result = stored(&rig, &uid)
            .into_iter()
            .filter(|event| event["kind"] == "tool_result")
            .map(|event| event["payload"].to_string())
            .find(|payload| payload.contains("Tea or coffee?"));
        let open = cards(&rig.daemon, &uid).await;
        println!(
            "G8e: card {card:?}; tool {:?}; Coffee at {coffee:?}; answer {answer:?}; settled {settled}; tool result {tool_result:?}; open {open:?}",
            asked.as_ref().map(|card| card["tool_name"].clone())
        );
        let (stopping, ended, host_gone, left) = end_real_run(&rig, &uid, host_pid).await;
        println!(
            "G8e: End run {stopping:?}; ended {ended}; host gone {host_gone}; left in its group {left:?}"
        );
        assert!(card.is_some(), "claude asked nothing");
        assert_eq!(
            asked.as_ref().map(|card| card["tool_name"].clone()),
            Some(serde_json::json!("AskUserQuestion"))
        );
        assert!(coffee.is_some(), "the question has no Coffee option");
        let Some(AnswerResult::Applied { outcome }) = &answer else {
            panic!("not applied: {answer:?}");
        };
        assert!(!outcome.indeterminate);
        assert!(
            tool_result
                .as_deref()
                .is_some_and(|text| text.contains("Coffee")),
            "claude's tool result does not hold the answer: {tool_result:?}"
        );
        assert!(settled, "the run did not settle");
        assert_eq!(
            open,
            (Vec::<String>::new(), Vec::<String>::new()),
            "a card left open"
        );
        assert_eq!(stopping, StopRunResult::Stopping);
        assert!(
            ended && host_gone && left.is_empty(),
            "ended {ended}, host gone {host_gone}, left in its group {left:?}"
        );
    }

    /// **B6 part 2b G17: "Allow for this session" on a real claude** (app-qa's rig; probe
    /// M1's shape, now through ccd and an app answer). claude is asked to run `touch m1.txt`
    /// twice, one call after the other. Its first card offers "Allow for this session", the
    /// iPhone answers with it, and the answer is `Applied`; the second call is not asked, so
    /// the run had one card, and both calls ran; no settings file changed, byte for byte:
    /// the config's own, and the folder's, which has none. Then End run, as G2. Ignored and
    /// gated as G2 is.
    #[tokio::test]
    #[ignore = "needs the built agent host and a signed-in claude: CODECONNECT_TEST_AGENT_HOST, CODECONNECT_TEST_REAL_CLAUDE, CODECONNECT_TEST_RIG_DIR"]
    async fn a_real_claude_allowed_for_the_session_is_not_asked_again() {
        let prompt = "Use the Bash tool to run exactly this command: touch m1.txt. Once it has finished, run exactly the same command again, touch m1.txt, as a second Bash call. Then say done.";
        let config = PathBuf::from(
            std::env::var_os("CLAUDE_CONFIG_DIR").expect("CLAUDE_CONFIG_DIR is not set"),
        );
        let read = |dir: &Path| -> Vec<(String, Option<Vec<u8>>)> {
            ["settings.json", "settings.local.json"]
                .into_iter()
                .map(|name| (name.to_string(), std::fs::read(dir.join(name)).ok()))
                .collect()
        };
        let config_before = read(&config);
        let (rig, uid, host_pid) = real_claude_run("g17", prompt).await;
        let card = first_card(&rig, &uid).await;
        let offered = card.as_ref().map(|(request_id, _)| {
            filed_card(&rig, &uid, request_id)
                .get("allow_for_session")
                .cloned()
        });
        let answer = match &card {
            Some((request_id, hash)) => Some(
                rig.daemon
                    .answer(
                        request_id,
                        hash,
                        allow_for_this_session(),
                        Some(&uid),
                        AnsweredOn::Iphone,
                    )
                    .await,
            ),
            None => None,
        };
        let settled = settled_after_words(&rig, &uid).await;
        let events = stored(&rig, &uid);
        let asked = events
            .iter()
            .filter(|event| event["kind"] == "approval_request")
            .count();
        let results: Vec<serde_json::Value> = events
            .iter()
            .filter(|event| event["kind"] == "tool_result")
            .map(|event| event["payload"]["message"]["content"][0].clone())
            .collect();
        let ran = results
            .iter()
            .filter(|result| result["is_error"] != true)
            .count();
        let open = cards(&rig.daemon, &uid).await;
        let (config_after, folder_after) = (read(&config), read(&rig.root.join(".claude")));
        println!(
            "G17: card {card:?}; offered {offered:?}; answer {answer:?}; settled {settled}; asked {asked}; results {results:?}; open {open:?}; config unchanged {}; folder settings {folder_after:?}",
            config_after == config_before
        );
        let (stopping, ended, host_gone, left) = end_real_run(&rig, &uid, host_pid).await;
        println!("G17: End run {stopping:?}; ended {ended}; host gone {host_gone}; left in its group {left:?}");
        assert!(card.is_some(), "claude asked nothing");
        assert_eq!(
            offered,
            Some(Some(serde_json::Value::Bool(true))),
            "the card did not offer it"
        );
        let Some(AnswerResult::Applied { outcome }) = &answer else {
            panic!("not applied: {answer:?}");
        };
        assert!(!outcome.indeterminate);
        assert_eq!(asked, 1, "the second call was asked again");
        assert!(settled, "the run did not settle");
        assert_eq!((results.len(), ran), (2, 2), "both calls ran: {results:?}");
        assert_eq!(
            open,
            (Vec::<String>::new(), Vec::<String>::new()),
            "a card left open"
        );
        assert!(
            config_after == config_before,
            "the config's settings changed"
        );
        assert!(
            folder_after.iter().all(|(_, bytes)| bytes.is_none()),
            "the folder has settings: {folder_after:?}"
        );
        assert_eq!(stopping, StopRunResult::Stopping);
        assert!(
            ended && host_gone && left.is_empty(),
            "ended {ended}, host gone {host_gone}, left in its group {left:?}"
        );
    }

    /// The run `uid`'s turn running now: its last `session_start`'s `turn_id`, once a turn has
    /// begun since `after` (that many such starts). Waits 120 s at most.
    async fn turn_after(rig: &Rig, uid: &str, after: usize) -> Option<String> {
        for _ in 0..1200 {
            let starts: Vec<String> = stored(rig, uid)
                .into_iter()
                .filter(|event| event["kind"] == "session_start")
                .filter_map(|event| event["turn_id"].as_str().map(str::to_string))
                .collect();
            if starts.len() > after {
                return starts.last().cloned();
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        None
    }

    /// Whether the run `uid` filed a tool call in its turn `turn`, waiting 120 s at most.
    async fn tool_called(rig: &Rig, uid: &str, turn: &str) -> bool {
        for _ in 0..1200 {
            let called = stored(rig, uid).iter().any(|event| {
                event["kind"] == "agent_message"
                    && event["turn_id"] == turn
                    && event["payload"]["message"]["content"]
                        .as_array()
                        .is_some_and(|blocks| {
                            blocks.iter().any(|block| block["type"] == "tool_use")
                        })
            });
            if called {
                return true;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        false
    }

    /// Whether the run `uid` filed the end of its turn `turn`, waiting 30 s at most.
    async fn turn_ended(rig: &Rig, uid: &str, turn: &str) -> bool {
        for _ in 0..300 {
            if stored(rig, uid)
                .iter()
                .any(|event| event["kind"] == "turn_complete" && event["turn_id"] == turn)
            {
                return true;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        false
    }

    /// **B8 G6: what the daemon serves of a real claude's command menu, and how it files a
    /// command's output** (app-qa's rig; the test binary drives the daemon, no app). After a
    /// first turn, the run's catalog is what claude reported: none
    /// of a claude.ai connector's commands, of its screen-only ones or of
    /// [`REFUSED_SCREENS`], and `usage` among them. Then `/effort low` and `/usage`, each
    /// sent as a message, file their output as a `user_message` with
    /// claude's `<local-command-stdout>` string. `/effort`'s is printed; of `/usage`'s only
    /// its shape (the wrapper and a length), as it holds the signed-in account's own usage.
    /// Then End run, as G2. Ignored and gated as G2 is.
    #[tokio::test]
    #[ignore = "needs the built agent host and a signed-in claude: CODECONNECT_TEST_AGENT_HOST, CODECONNECT_TEST_REAL_CLAUDE, CODECONNECT_TEST_RIG_DIR"]
    async fn a_real_claude_lists_its_commands_and_files_their_output() {
        let (rig, uid, host_pid) = real_claude_run("g6b8", "Reply with the single word ok.").await;
        let first = settled_after_words(&rig, &uid).await;
        let catalog = rig.daemon.command_catalog(&uid).await;
        let screen_only = rig
            .daemon
            .db
            .hosted_commands(uid.clone())
            .await
            .unwrap()
            .and_then(|kept| kept.screen_only)
            .unwrap_or_default();
        let outputs = |rig: &Rig| -> Vec<String> {
            stored(rig, &uid)
                .iter()
                .filter(|event| event["kind"] == "user_message")
                .filter_map(|event| event["payload"]["message"]["content"].as_str())
                .filter(|content| content.starts_with("<local-command-std"))
                .map(str::to_string)
                .collect()
        };
        let mut said = Vec::new();
        for command in ["/effort low", "/usage"] {
            let before = outputs(&rig).len();
            let sent = send_as_app(&rig.daemon, &uid, command, command).await;
            let settled = settled_after_words(&rig, &uid).await;
            said.push((command, sent, settled, outputs(&rig)[before..].to_vec()));
        }
        println!(
            "B8 G6: first turn settled {first}; screen-only {screen_only:?}; catalog {catalog:?}"
        );
        for (command, sent, settled, output) in &said {
            let shown: Vec<String> = if *command == "/usage" {
                output
                    .iter()
                    .map(|row| {
                        let wrapper = row.split('>').next().unwrap_or_default();
                        format!("user_message {wrapper}> {} bytes", row.len())
                    })
                    .collect()
            } else {
                output.clone()
            };
            println!("B8 G6: {command}: {sent:?}; settled {settled}; output {shown:?}");
        }
        let (stopping, ended, host_gone, left) = end_real_run(&rig, &uid, host_pid).await;
        println!("B8 G6: End run {stopping:?}; ended {ended}; host gone {host_gone}; left in its group {left:?}");
        assert!(first, "the first turn did not settle");
        let CommandCatalogResult::Available { commands, .. } = &catalog else {
            panic!("no menu: {catalog:?}");
        };
        for name in commands {
            assert!(
                !name.starts_with("claude.ai "),
                "a connector's command: {name}"
            );
            assert!(!screen_only.contains(name), "a screen-only command: {name}");
            assert!(
                REFUSED_SCREENS.iter().all(|(refused, _)| refused != name),
                "a refused screen's command: {name}"
            );
        }
        assert!(commands.iter().any(|name| name == "usage"), "no usage");
        for (command, sent, settled, output) in &said {
            assert!(
                matches!(sent, SendTextResult::Sent { .. }),
                "{command}: {sent:?}"
            );
            assert!(*settled, "{command} did not settle");
            assert!(!output.is_empty(), "{command} filed no output");
        }
        assert!(said[0].3[0].contains("effort"), "{:?}", said[0].3);
        assert_eq!(stopping, StopRunResult::Stopping);
        assert!(ended && host_gone, "the run did not end");
        assert_eq!(left, Vec::<String>::new());
    }

    /// **B8 part 2 S7: a real claude takes its settings from the app** (app-qa's rig, one
    /// prompt). The start asks claude to run `echo s7 > s7.txt && sleep 8` with Bash (a command
    /// that writes, so claude asks), and its card is allowed from the app. While that turn
    /// runs the model is set, which applies now, from claude's next request; once the turn
    /// has settled, the effort and then the mode, which apply now too. Printed: each
    /// answer, the run's model, mode and effort after them, and claude's own echoes filed
    /// after the changes (its `<local-command-stdout>` rows and its mode statuses), each cut
    /// to 60 characters. Then End run, as G2. Ignored and gated as G2 is.
    #[tokio::test]
    #[ignore = "needs the built agent host and a signed-in claude: CODECONNECT_TEST_AGENT_HOST, CODECONNECT_TEST_REAL_CLAUDE, CODECONNECT_TEST_RIG_DIR"]
    async fn a_real_claude_takes_its_settings_from_the_app() {
        let prompt = "Use the Bash tool to run exactly one command, then say done. The command, once: echo s7 > s7.txt && sleep 8";
        let (rig, uid, host_pid) = real_claude_run("s7b8", prompt).await;
        let card = first_card(&rig, &uid).await;
        let allowed = allow_from_app(&rig, &uid, &card).await;
        tokio::time::sleep(Duration::from_secs(2)).await;
        let before = stored(&rig, &uid).len();
        let model = rig
            .daemon
            .set_setting(&uid, set_model(Some("sonnet"), None))
            .await;
        let settled = settled_after_words(&rig, &uid).await;
        let effort = rig
            .daemon
            .set_setting(&uid, set_model(None, Some("low")))
            .await;
        let mode = rig
            .daemon
            .set_setting(
                &uid,
                Setting::Mode {
                    mode: "plan".into(),
                    confirmed: false,
                },
            )
            .await;
        tokio::time::sleep(Duration::from_secs(3)).await;
        let session = summary(&rig.daemon, &uid).await;
        let echoes: Vec<String> = stored(&rig, &uid)[before..]
            .iter()
            .filter_map(|event| {
                let content = event["payload"]["message"]["content"].as_str();
                match event["kind"].as_str() {
                    Some("user_message") => content
                        .filter(|content| content.starts_with("<local-command-std"))
                        .map(|content| content.chars().take(60).collect()),
                    Some("transcript_permission-mode") => Some(format!(
                        "status permissionMode={}",
                        event["payload"]["permissionMode"]
                    )),
                    _ => None,
                }
            })
            .collect();
        println!("B8P2 S7: card {card:?}; allowed {allowed:?}; turn settled {settled}");
        println!("B8P2 S7: model during the turn {model:?}; effort {effort:?}; mode {mode:?}");
        println!(
            "B8P2 S7: after: model {:?}; mode {:?}; effort {:?}",
            session.model.as_ref().map(|fact| &fact.value),
            session.permission_mode.as_ref().map(|fact| &fact.value),
            session.effort.as_ref().map(|fact| &fact.value)
        );
        println!("B8P2 S7: claude's echoes {echoes:?}");
        let (stopping, ended, host_gone, left) = end_real_run(&rig, &uid, host_pid).await;
        println!("B8P2 S7: End run {stopping:?}; ended {ended}; host gone {host_gone}; left in its group {left:?}");
        assert!(card.is_some(), "claude asked nothing");
        assert!(settled, "the turn did not settle");
        assert_eq!(
            model,
            SettingResult::Applied {
                applies: Applies::Now
            }
        );
        for (name, result) in [("effort", &effort), ("mode", &mode)] {
            assert_eq!(
                result,
                &SettingResult::Applied {
                    applies: Applies::Now
                },
                "{name}"
            );
        }
        assert_eq!(
            session.effort.map(|fact| fact.value).as_deref(),
            Some("low")
        );
        assert_eq!(
            session.permission_mode.map(|fact| fact.value).as_deref(),
            Some("plan")
        );
        assert!(
            session
                .model
                .is_some_and(|fact| fact.value.contains("sonnet")),
            "the model claude reports"
        );
        assert_eq!(stopping, StopRunResult::Stopping);
        assert!(
            ended && host_gone && left.is_empty(),
            "ended {ended}, host gone {host_gone}, left in its group {left:?}"
        );
    }

    /// **B7 part 2 S11: a real claude's turn stopped from the app** (app-qa's rig). Turn 1:
    /// claude runs `sleep 20` (a command that only reads, so no card); 3 s after its call the
    /// person sends a message, and 3 s later the app's Stop. The Stop is `aborted`, the message
    /// reads not sent, and claude runs no further turn. Turn 2: the person asks for a command
    /// that writes; its card is left open, and the app's Stop closes it saying the turn was
    /// stopped, and is `aborted`. Then End run, as G2. Ignored and gated as G2 is.
    #[tokio::test]
    #[ignore = "needs the built agent host and a signed-in claude: CODECONNECT_TEST_AGENT_HOST, CODECONNECT_TEST_REAL_CLAUDE, CODECONNECT_TEST_RIG_DIR"]
    async fn a_real_claude_turn_is_stopped_from_the_app() {
        let prompt =
            "Use the Bash tool to run exactly this command, once: sleep 20. Then say done.";
        let (rig, uid, host_pid) = real_claude_run("s11", prompt).await;
        let first = turn_after(&rig, &uid, 0).await;
        let called = match &first {
            Some(turn) => tool_called(&rig, &uid, turn).await,
            None => false,
        };
        tokio::time::sleep(Duration::from_secs(3)).await;
        let sent = send_as_app(&rig.daemon, &uid, "s11-message", "Also say hello.").await;
        tokio::time::sleep(Duration::from_secs(3)).await;
        let stopped = match &first {
            Some(turn) => Some(stop_as_app(&rig.daemon, &uid, "s11-stop-1", turn).await),
            None => None,
        };
        let ended = match &first {
            Some(turn) => turn_ended(&rig, &uid, turn).await,
            None => false,
        };
        // Long enough for a queued message to start a turn of its own, as it does without
        // `cancel_queued`.
        tokio::time::sleep(Duration::from_secs(10)).await;
        let starts = stored(&rig, &uid)
            .iter()
            .filter(|event| event["kind"] == "session_start")
            .count();
        let not_sent = not_sent_notices(&rig, &uid);
        println!(
            "S11: turn 1 {first:?}; tool called {called}; message {sent:?}; Stop {stopped:?}; turn ended {ended}; turns {starts}; not sent {not_sent:?}"
        );
        let asked = send_as_app(
            &rig.daemon,
            &uid,
            "s11-ask",
            "Use the Bash tool to run exactly this command, once: touch s11.txt",
        )
        .await;
        let second = turn_after(&rig, &uid, starts).await;
        let mut card = None;
        for _ in 0..1200 {
            card = cards(&rig.daemon, &uid).await.1.into_iter().next();
            if card.is_some() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        let stopped_again = match &second {
            Some(turn) => Some(stop_as_app(&rig.daemon, &uid, "s11-stop-2", turn).await),
            None => None,
        };
        tokio::time::sleep(Duration::from_secs(5)).await;
        let detail = card.as_ref().and_then(|request_id| {
            stored(&rig, &uid)
                .into_iter()
                .find(|event| event["source_event_id"] == format!("resolved:{request_id}"))
                .map(|event| event["payload"]["detail"].clone())
        });
        let open = cards(&rig.daemon, &uid).await;
        println!(
            "S11: turn 2 {second:?}; message {asked:?}; card {card:?}; Stop {stopped_again:?}; card closed with {detail:?}; open {open:?}"
        );
        let (stopping, run_ended, host_gone, left) = end_real_run(&rig, &uid, host_pid).await;
        println!(
            "S11: End run {stopping:?}; ended {run_ended}; host gone {host_gone}; left in its group {left:?}"
        );
        let turn = first.expect("claude began no turn");
        assert!(called, "claude made no tool call");
        assert!(matches!(sent, SendTextResult::Sent { .. }), "{sent:?}");
        assert_eq!(
            stopped,
            Some(protocol::ws::InterruptResult::Aborted { turn_id: turn })
        );
        assert!(ended, "the stopped turn never ended");
        assert_eq!(starts, 1, "claude ran a further turn after the Stop");
        assert_eq!(
            not_sent
                .iter()
                .map(|notice| notice["request_id"].clone())
                .collect::<Vec<_>>(),
            [serde_json::json!("s11-message")],
            "the message the Stop cancelled is not marked"
        );
        assert!(matches!(asked, SendTextResult::Sent { .. }), "{asked:?}");
        let turn = second.expect("the second message began no turn");
        assert!(card.is_some(), "claude asked nothing in the second turn");
        assert_eq!(
            stopped_again,
            Some(protocol::ws::InterruptResult::Aborted { turn_id: turn })
        );
        assert_eq!(
            detail,
            Some(serde_json::json!(
                "The turn was stopped before anyone answered."
            )),
            "the card the Stop ended"
        );
        assert_eq!(
            open,
            (Vec::<String>::new(), Vec::<String>::new()),
            "a card left open"
        );
        assert_eq!(stopping, StopRunResult::Stopping);
        assert!(
            run_ended && host_gone && left.is_empty(),
            "ended {run_ended}, host gone {host_gone}, left in its group {left:?}"
        );
    }

    /// claude's `can_use_tool` request for the Bash call `toolu_rh`, as claude writes it.
    fn claude_asks() -> String {
        serde_json::json!({"type": "control_request", "request_id": "req-toolu_rh",
            "request": {"subtype": "can_use_tool", "tool_name": "Bash",
                        "input": {"command": "ls"}, "tool_use_id": "toolu_rh"}})
        .to_string()
    }

    /// The control responses the stand-in `name` read for claude's request `toolu_rh`,
    /// waiting up to 5 s for the first.
    async fn answers_claude_read(rig: &Rig, name: &str) -> Vec<serde_json::Value> {
        let read = || -> Vec<serde_json::Value> {
            std::fs::read_to_string(rig.root.join(format!("stub-{name}.log")))
                .unwrap_or_default()
                .lines()
                .filter_map(|line| serde_json::from_str::<serde_json::Value>(line).ok())
                .filter_map(|entry| entry.get("stdin").cloned())
                .filter(|message| {
                    message["type"] == "control_response"
                        && message["response"]["request_id"] == "req-toolu_rh"
                })
                .collect()
        };
        for _ in 0..100 {
            let answers = read();
            if !answers.is_empty() {
                return answers;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        read()
    }

    /// Whether the run `uid` lists the card `toolu_rh`, waiting up to 5 s.
    async fn carded(daemon: &Daemon, uid: &str) -> bool {
        for _ in 0..100 {
            if cards(daemon, uid).await.1 == ["toolu_rh"] {
                return true;
            }
            tokio::time::sleep(POLL).await;
        }
        false
    }

    /// **B6 G2 on the real host.** The stand-in claude asks permission after the first
    /// message; the real host holds the request and its card reaches the apps; the app's
    /// Allow reaches claude's input once, as the SDK's own allow with the call's input, and
    /// is confirmed. Ignored and gated: `CODECONNECT_TEST_AGENT_HOST` names the built host.
    #[tokio::test]
    #[ignore = "needs the built agent host: CODECONNECT_TEST_AGENT_HOST=<path>"]
    async fn a_real_hosts_permission_request_is_answered_from_the_app() {
        let (host, rig) = real_host_rig();
        let cwd = rig.root.to_str().unwrap().to_string();
        let (claude, _) = stand_in_claude(
            &rig,
            &host,
            "perm",
            serde_json::json!({"after_user": [claude_asks()]}),
        );
        let started = start(
            &rig.daemon,
            Run {
                agent: AgentKind::Claude,
                claude_path: claude.to_str().unwrap(),
                ..run(&rig, "perm", &cwd, &host)
            },
        )
        .await;
        let uid = started_uid(&started);
        let host_pid = read_host_file(&run_dir(&rig.root, &uid).join("host.json"))
            .unwrap()
            .host_pid;
        let carded = carded(&rig.daemon, &uid).await;
        let result = rig
            .daemon
            .answer(
                "toolu_rh",
                &bash_hash(),
                AnswerDecision::Allow,
                Some(&uid),
                AnsweredOn::Mac,
            )
            .await;
        let read = answers_claude_read(&rig, "perm").await;
        // SAFETY: kill(2) of the process group this test's host leads.
        unsafe { libc::kill(-host_pid, libc::SIGTERM) };
        assert!(carded, "no card");
        let AnswerResult::Applied { outcome } = result else {
            panic!("not applied: {result:?}");
        };
        assert!(!outcome.indeterminate);
        assert_eq!(read.len(), 1, "claude read the answer once: {read:?}");
        assert_eq!(read[0]["response"]["response"]["behavior"], "allow");
        assert_eq!(
            read[0]["response"]["response"]["updatedInput"],
            serde_json::json!({"command": "ls"})
        );
    }

    /// **B6 G5 on the real host: a card across a ccd restart.** The run's first ccd stops
    /// with the card open and an answer claimed that never reached the host. The restarted
    /// ccd, on the same store, attaches the real host again; the host's `state` still holds
    /// the request, so the claim is released and the card answerable; the app's Allow then
    /// reaches claude's input once. Ignored and gated as G2 on the real host is.
    #[test]
    #[ignore = "needs the built agent host: CODECONNECT_TEST_AGENT_HOST=<path>"]
    fn a_card_open_across_a_real_restart_is_answered_once_after_it() {
        let (host, rig) = real_host_rig();
        let cwd = rig.root.to_str().unwrap().to_string();
        let (claude, _) = stand_in_claude(
            &rig,
            &host,
            "restart",
            serde_json::json!({"after_user": [claude_asks()]}),
        );
        let first = tokio::runtime::Runtime::new().unwrap();
        let (uid, host_pid, carded) = first.block_on(async {
            let daemon = daemon_on(&rig.root);
            let started = start(
                &daemon,
                Run {
                    agent: AgentKind::Claude,
                    claude_path: claude.to_str().unwrap(),
                    ..run(&rig, "restart", &cwd, &host)
                },
            )
            .await;
            let uid = started_uid(&started);
            let host_pid = read_host_file(&run_dir(&rig.root, &uid).join("host.json"))
                .unwrap()
                .host_pid;
            let carded = carded(&daemon, &uid).await;
            daemon
                .db
                .claim_answer(crate::store::AnswerClaim {
                    session_uid: uid.clone(),
                    session_id: uid.clone(),
                    request_id: "toolu_rh".into(),
                    payload_hash: bash_hash(),
                    decision: serde_json::to_string(&AnswerDecision::Allow).unwrap(),
                    started_at: protocol::time::now_rfc3339(),
                })
                .await
                .unwrap();
            (uid, host_pid, carded)
        });
        drop(first);
        let second = tokio::runtime::Runtime::new().unwrap();
        let (attached, result, read) = second.block_on(async {
            let daemon = daemon_on(&rig.root);
            daemon.recover().await;
            daemon.recover_hosted_runs(&rig.root).await;
            let mut attached = false;
            for _ in 0..100 {
                if summary(&daemon, &uid).await.link == protocol::event::Link::Attached {
                    attached = true;
                    break;
                }
                tokio::time::sleep(POLL).await;
            }
            // The host's `state` ends the replay and releases the claim.
            let mut result = None;
            for _ in 0..100 {
                let answer = daemon
                    .answer(
                        "toolu_rh",
                        &bash_hash(),
                        AnswerDecision::Allow,
                        Some(&uid),
                        AnsweredOn::Mac,
                    )
                    .await;
                if matches!(answer, AnswerResult::Applied { .. }) {
                    result = Some(answer);
                    break;
                }
                tokio::time::sleep(POLL).await;
            }
            (attached, result, answers_claude_read(&rig, "restart").await)
        });
        // SAFETY: kill(2) of the process group this test's host leads.
        unsafe { libc::kill(-host_pid, libc::SIGTERM) };
        assert!(carded, "no card before the restart");
        assert!(
            attached,
            "the restarted daemon never attached the host again"
        );
        let Some(AnswerResult::Applied { outcome }) = result else {
            panic!("never applied after the restart");
        };
        assert!(!outcome.indeterminate);
        assert_eq!(read.len(), 1, "claude read the answer once: {read:?}");
        assert_eq!(read[0]["response"]["response"]["behavior"], "allow");
    }

    /// Against the real agent host (mac/agent-host/build.sh's `cc-agent-host`), through
    /// zsh's login shell (`-lic`), as a zsh user's start runs it, with the host's
    /// stand-in claude: the recorded pid and birth are the host's own, it leads a session
    /// of its own, the start's outcome makes the run `live` with the initialize answer's
    /// models kept and none of the claude.ai connectors' commands (G5, the initialize
    /// column: the answer carries one, which the host leaves out), claude's init is filed after the person's first words (G8), and the host is
    /// still running after its 30 s no-start exit would have ended it (claude keeps
    /// running, so the host does). A start
    /// whose claude is missing is refused, naming it, and its run is `failed`. So is one
    /// whose claude starts and dies at initialize, or writes a line and then refuses it,
    /// and its host then ends, its claude's end acknowledged. A claude that writes a line
    /// before its initialize answer still
    /// gives a started, live run: the host sends the outcome first. Ignored and gated:
    /// `CODECONNECT_TEST_AGENT_HOST` names the built host.
    #[tokio::test]
    #[ignore = "needs the built agent host: CODECONNECT_TEST_AGENT_HOST=<path>"]
    async fn the_real_host_is_admitted_attached_and_kept_by_start() {
        let host = PathBuf::from(
            std::env::var("CODECONNECT_TEST_AGENT_HOST")
                .expect("CODECONNECT_TEST_AGENT_HOST names the built agent host"),
        );
        let mut rig = rig();
        rig.environment
            .insert(OsString::from("SHELL"), OsString::from("/bin/zsh"));
        let cwd = rig.root.to_str().unwrap().to_string();
        // The recorded initialize answer, with one made-up row of a claude.ai connector's
        // command, as an account with connectors lists it.
        let mut connected: serde_json::Value = serde_json::from_str(
            std::fs::read_to_string(
                Path::new(env!("CARGO_MANIFEST_DIR"))
                    .join("../../fixtures/claude/initialize-api-key-2.1.319.jsonl"),
            )
            .unwrap()
            .lines()
            .next()
            .unwrap(),
        )
        .unwrap();
        let recorded = connected["response"]["response"]["commands"].clone();
        connected["response"]["response"]["commands"]
            .as_array_mut()
            .unwrap()
            .push(serde_json::json!({"name": "claude.ai Example:prompt (MCP)",
                                     "description": "a connected service", "argumentHint": ""}));
        let (claude, models) = stand_in_claude(
            &rig,
            &host,
            "ready",
            serde_json::json!({"init": connected.to_string()}),
        );
        let session = std::fs::read_to_string(
            Path::new(env!("CARGO_MANIFEST_DIR"))
                .join("../../fixtures/claude/sdk-session-0.3.322.jsonl"),
        )
        .unwrap();
        let queued = session.lines().next().unwrap().to_string();
        // A claude that starts and refuses its initialize: one that dies at it, and one
        // that first writes the first message's own line, then answers with an error.
        // Each start is refused, its run `failed`, and its host ends once claude's end is
        // acknowledged.
        for (name, refusal, request) in [
            ("dying", serde_json::json!({"die_on_init": true}), "req-2"),
            (
                "refusing-early",
                serde_json::json!({"before_init": [queued.clone()], "init_error": true}),
                "req-4",
            ),
        ] {
            let (refusing, _) = stand_in_claude(&rig, &host, name, refusal);
            let refused = start(
                &rig.daemon,
                Run {
                    agent: AgentKind::Claude,
                    claude_path: refusing.to_str().unwrap(),
                    ..run(&rig, request, &cwd, &host)
                },
            )
            .await;
            let row = rig
                .daemon
                .db
                .hosted_run_for_request(request.into())
                .await
                .unwrap()
                .unwrap();
            let refused_host =
                read_host_file(&run_dir(&rig.root, &row.session_uid).join("host.json"))
                    .unwrap()
                    .host_pid;
            let mut ended = false;
            for _ in 0..100 {
                // SAFETY: kill(2) with signal 0 only asks whether the process exists.
                if unsafe { libc::kill(refused_host, 0) } != 0 {
                    ended = true;
                    break;
                }
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
            if !ended {
                // SAFETY: kill(2) of the process group this test's host leads.
                unsafe { libc::kill(-refused_host, libc::SIGTERM) };
            }
            assert!(
                matches!(&refused, StartSessionResult::Failed { .. }),
                "{name}: {refused:?}"
            );
            assert_eq!(row.lifecycle, Lifecycle::Failed, "{name}");
            assert!(
                ended,
                "{name}: a refused start's host did not end within 10 s"
            );
        }
        let missing = start(&rig.daemon, run(&rig, "req-0", &cwd, &host)).await;
        assert!(
            matches!(&missing, StartSessionResult::Failed { detail, .. } if detail.contains("/nonexistent/claude")),
            "{missing:?}"
        );
        let refused = rig
            .daemon
            .db
            .hosted_run_for_request("req-0".into())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(refused.lifecycle, Lifecycle::Failed);
        let result = start(
            &rig.daemon,
            Run {
                agent: AgentKind::Claude,
                claude_path: claude.to_str().unwrap(),
                ..run(&rig, "req-1", &cwd, &host)
            },
        )
        .await;
        let uid = started_uid(&result);
        assert!(
            matches!(&result, StartSessionResult::Started { cwd: Some(folder), .. } if *folder == cwd),
            "{result:?}"
        );
        let (lifecycle, initialize) = kept(&rig, &uid);
        assert_eq!(lifecycle, "live");
        let initialize = initialize.unwrap();
        assert_eq!(initialize["models"], models);
        let stored_commands = initialize["commands"].clone();
        let record = read_host_file(&run_dir(&rig.root, &uid).join("host.json")).unwrap();
        let pid = record.host_pid;
        let stored: (i32, i64, i64) = rusqlite::Connection::open(rig.root.join("events.db"))
            .unwrap()
            .query_row(
                "SELECT host_pid, host_start_sec, host_start_usec FROM run_hosts
                  WHERE session_uid = ?1",
                [&uid],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
            )
            .unwrap();
        let birth = read_birth_identity(pid).unwrap();
        assert_eq!(stored, (pid, birth.start_sec, birth.start_usec));
        // The stand-in writes the recorded session's init after the first message: the
        // host relays it once the outcome is committed, and it is filed, then acked.
        let session_init: serde_json::Value = capture()
            .into_iter()
            .find(|message| message["subtype"] == "init")
            .unwrap();
        let mut filed = Vec::new();
        for _ in 0..100 {
            filed = after_words(&rig, &uid);
            if !filed.is_empty() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        let committed = cursor(&rig, &uid);
        // SAFETY: getsid(2) and kill(2) with signal 0 only read one process's state.
        assert_eq!(unsafe { libc::getsid(pid) }, pid);
        tokio::time::sleep(Duration::from_secs(31)).await;
        let alive = unsafe { libc::kill(pid, 0) } == 0;
        // SAFETY: kill(2) of the process group this test's host leads (its recorded pid),
        // which holds the host and its stand-in claude.
        unsafe { libc::kill(-pid, libc::SIGTERM) };
        // Checked once the host is stopped, so a failing check leaves no host behind.
        assert_eq!(
            stored_commands, recorded,
            "the stored commands are the recorded ones, the connector's left out"
        );
        assert_eq!(
            filed.len(),
            1,
            "after the person's words, claude's init is the run's one event"
        );
        assert_eq!(filed[0]["kind"], "session_start");
        assert_eq!(filed[0]["source"], "sdk");
        assert_eq!(filed[0]["payload"]["model"], session_init["model"]);
        assert_eq!(filed[0]["turn_id"], session_init["uuid"]);
        assert_eq!(filed[0]["item_id"], session_init["uuid"]);
        assert_eq!(
            committed, 3,
            "the state, the outcome and the init are committed"
        );

        // Claude's own lines before its initialize answer, as a slow answer lets the
        // first message's lines come first: the host sends the start's outcome before
        // any of them, so the start is answered started and the run is live.
        let (early, _) = stand_in_claude(
            &rig,
            &host,
            "early",
            serde_json::json!({"before_init": [queued]}),
        );
        let early_start = start(
            &rig.daemon,
            Run {
                agent: AgentKind::Claude,
                claude_path: early.to_str().unwrap(),
                ..run(&rig, "req-3", &cwd, &host)
            },
        )
        .await;
        let early_run = rig
            .daemon
            .db
            .hosted_run_for_request("req-3".into())
            .await
            .unwrap()
            .unwrap();
        let early_kept = kept(&rig, &early_run.session_uid).0;
        let early_host =
            read_host_file(&run_dir(&rig.root, &early_run.session_uid).join("host.json"))
                .unwrap()
                .host_pid;
        // SAFETY: kill(2) of the process group this test's early host leads.
        unsafe { libc::kill(-early_host, libc::SIGTERM) };
        assert!(alive, "the host ended within 31 s: start never reached it");
        assert!(
            matches!(&early_start, StartSessionResult::Started { .. }),
            "a line before the outcome: {early_start:?}"
        );
        assert_eq!(early_kept, "live", "a line before the outcome");
    }

    #[test]
    fn acp_session_reads_both_params_and_opening_result_session_id() {
        assert_eq!(
            acp_session(&serde_json::json!({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": { "sessionId": "sess-from-update" }
            }))
            .as_deref(),
            Some("sess-from-update")
        );
        assert_eq!(
            acp_session(&serde_json::json!({
                "jsonrpc": "2.0",
                "id": 2,
                "result": { "sessionId": "sess-from-new", "configOptions": [] }
            }))
            .as_deref(),
            Some("sess-from-new")
        );
        assert_eq!(
            acp_session(&serde_json::json!({
                "jsonrpc": "2.0",
                "id": 2,
                "result": { "sessionId": "" }
            })),
            None
        );
    }
    #[tokio::test]
    async fn a_released_daemons_account_switch_keeps_the_latest_conversation() {
        let root = std::env::temp_dir().join(protocol::uid::new().unwrap());
        std::fs::create_dir_all(&root).unwrap();
        let path_to_db = root.join("events.db");
        let open = || {
            let store = Arc::new(crate::store::Store::open(&path_to_db).unwrap());
            let daemon = Daemon::new(
                protocol::config::Config::default(),
                store.clone(),
                Arc::new(crate::apns::LoggingPushSender::new()),
                crate::state::Endpoint {
                    host: "127.0.0.1".into(),
                    port: 0,
                    tls: false,
                },
            );
            (store, daemon)
        };
        let (store, daemon) = open();
        let uid = "01K1B3XQ8ZC0DE5FGH7JKMNPQR";
        let agent = AgentKind::ANTIGRAVITY;
        let file = "antigravity-cli/conversations/transcript.db";

        let a = store.add_account(agent.as_str(), "A").unwrap();
        store.add_account(agent.as_str(), "B").unwrap();
        store.activate_account(agent.as_str(), &a.id).unwrap();
        let now = protocol::time::now_rfc3339();
        store
            .begin_run(
                &crate::store::SessionRow {
                    session_uid: uid.into(),
                    session_id: "cc-1".into(),
                    cwd: root.display().to_string(),
                    claude_session_id: None,
                    transcript_path: None,
                    lifecycle: Lifecycle::Live,
                    created_at: now.clone(),
                    updated_at: now,
                    agent: agent.clone(),
                    codex_thread_id: None,
                },
                uid,
                None,
                Some((&a.id, &a.slot_id)),
            )
            .unwrap();
        let home = crate::accounts::AccountEnv::for_account(&root, &a)
            .unwrap()
            .unwrap();
        let path = home.folder().join(file);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, "turn 1").unwrap();
        let b = store
            .accounts()
            .unwrap()
            .into_iter()
            .find(|a| a.label == "B")
            .unwrap();
        let home = crate::accounts::AccountEnv::for_account(&root, &b)
            .unwrap()
            .unwrap();
        store.activate_account(agent.as_str(), &b.id).unwrap();
        let path = home.folder().join(file);
        let previous =
            crate::accounts::AccountEnv::for_session(&store, &root, &agent, uid).unwrap();
        crate::accounts::carry_transcript(
            previous.as_ref(),
            Some(&home),
            crate::accounts::Transcript {
                agent: &agent,
                id: "transcript",
                program: Path::new("agy"),
                cwd: Path::new("/tmp"),
            },
            &HashMap::new(),
        )
        .await
        .unwrap();
        // The released daemon knows the row id alone. This is its set_run_account statement.
        store
            .write()
            .execute(
                "UPDATE run_hosts SET account_id = ?2 WHERE session_uid = ?1",
                (uid, &b.id),
            )
            .unwrap();
        std::fs::write(&path, "turn 1 + turn 2").unwrap();
        drop(daemon);
        drop(store);
        let (store, daemon) = open();
        let previous =
            crate::accounts::AccountEnv::for_session(&store, &root, &agent, uid).unwrap();
        crate::accounts::carry_transcript(
            previous.as_ref(),
            Some(&home),
            crate::accounts::Transcript {
                agent: &agent,
                id: "transcript",
                program: Path::new("agy"),
                cwd: Path::new("/tmp"),
            },
            &HashMap::new(),
        )
        .await
        .unwrap();
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "turn 1 + turn 2");
        store
            .write()
            .execute(
                "UPDATE run_hosts SET account_id = NULL WHERE session_uid = ?1",
                [uid],
            )
            .unwrap();
        assert_eq!(store.run_slot(uid).unwrap(), None);
        drop(daemon);
        drop(store);
        std::fs::remove_dir_all(root).unwrap();
    }
}
