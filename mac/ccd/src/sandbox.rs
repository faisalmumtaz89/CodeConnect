//! A ccd in a sandbox (minor 92): it serves one session to the person's devices at the provider's address.
//!
//! The device that starts it names the session and the sandbox's secret in [`SESSION_VAR`] and [`SECRET_VAR`], never
//! in a file. ccd takes both out of its environment before anything starts, so no agent, shell or git it starts
//! inherits the secret, and sets git's prompts off for all of them: nobody in a sandbox can answer one, and no GitHub
//! sign-in goes there. It listens on 127.0.0.1, where every provider's proxy delivers. A hello carrying the secret is
//! admitted as a new device, which reconnects with its own token; pairing codes, Tailscale, Peers and updating itself
//! are off. The agent hosts it starts end with it, and their agents with them.

use std::ffi::OsString;
use std::sync::Arc;

use anyhow::{bail, Result};
use protocol::agent::AgentKind;

use crate::state::Daemon;

/// The session the sandbox runs, by its uid.
pub(crate) const SESSION_VAR: &str = "CODECONNECT_SANDBOX_SESSION";
/// The sandbox's secret, which a device's hello carries.
pub(crate) const SECRET_VAR: &str = "CODECONNECT_SANDBOX_SECRET";

/// Git in a sandbox never waits on a prompt: a push to an https origin fails at once, and one to an ssh origin within
/// ten seconds, where a provider's network drops port 22 without a word.
const GIT_WITHOUT_PROMPTS: [(&str, &str); 2] = [
    ("GIT_TERMINAL_PROMPT", "0"),
    (
        "GIT_SSH_COMMAND",
        "ssh -o BatchMode=yes -o ConnectTimeout=10",
    ),
];

pub(crate) struct Sandbox {
    /// The one session this ccd serves.
    pub session_uid: String,
    /// What a device's hello carries to be let in.
    pub secret: String,
}

impl Sandbox {
    /// The sandbox this ccd runs in, read from its environment, or `None` on a computer. Both variables leave the
    /// environment either way, and in a sandbox git's prompts are set off in it. It changes the process's
    /// environment, so it runs before any other thread exists.
    pub(crate) fn take_from_environment() -> Result<Option<Sandbox>> {
        let session = std::env::var_os(SESSION_VAR);
        let secret = std::env::var_os(SECRET_VAR);
        std::env::remove_var(SESSION_VAR);
        std::env::remove_var(SECRET_VAR);
        let sandbox = Sandbox::from_values(session, secret)?;
        if sandbox.is_some() {
            for (name, value) in GIT_WITHOUT_PROMPTS {
                std::env::set_var(name, value);
            }
        }
        Ok(sandbox)
    }

    fn from_values(session: Option<OsString>, secret: Option<OsString>) -> Result<Option<Sandbox>> {
        let (session, secret) = match (session, secret) {
            (None, None) => return Ok(None),
            (Some(session), Some(secret)) => (session, secret),
            _ => bail!("a sandbox's ccd needs both {SESSION_VAR} and {SECRET_VAR}"),
        };
        let session_uid = session
            .into_string()
            .ok()
            .filter(|uid| protocol::uid::is_well_formed(uid))
            .map(|uid| uid.to_ascii_uppercase());
        let Some(session_uid) = session_uid else {
            bail!("{SESSION_VAR} is not a session uid");
        };
        let Some(secret) = secret
            .into_string()
            .ok()
            .filter(|secret| !secret.is_empty())
        else {
            bail!("{SECRET_VAR} is empty or not text");
        };
        Ok(Some(Sandbox {
            session_uid,
            secret,
        }))
    }
}

impl Daemon {
    /// The uid a new session starts under: a fresh one on a computer; in a sandbox, its own session's, and only
    /// while that session has not started.
    pub(crate) async fn new_session_uid(&self) -> std::io::Result<String> {
        let Some(sandbox) = self.sandbox.get() else {
            return protocol::uid::new();
        };
        // The sandbox writes its session only once home's record names it (minor 94).
        match self.store.place(&sandbox.session_uid) {
            Ok(Some(place)) if place.here => {}
            Ok(_) => {
                return Err(std::io::Error::other(
                    "this sandbox has not been handed its session by its home",
                ))
            }
            Err(err) => return Err(std::io::Error::other(format!("{err:#}"))),
        }
        match self.db.get_session(sandbox.session_uid.clone()).await {
            Ok(None) => Ok(sandbox.session_uid.clone()),
            Ok(Some(_)) => Err(std::io::Error::other(
                "this sandbox already runs its session",
            )),
            Err(err) => Err(std::io::Error::other(format!("{err:#}"))),
        }
    }
}

/// What this sandbox has ready for its session, as a device is told when it says hello.
pub(crate) async fn readiness(
    daemon: &Arc<Daemon>,
    session_uid: &str,
) -> protocol::ws::SandboxReadiness {
    use crate::start_session::{claude_path_in, codex_path_in};
    let environment = crate::start_session::phone_environment();
    let login_path = crate::start_session::login_shell_path(&environment).await;
    let configured = |agent| daemon.config.agent_bin(&agent);
    protocol::ws::SandboxReadiness {
        session_uid: session_uid.to_string(),
        workspace_cwd: daemon.store.workspace_cwd(session_uid).ok().flatten(),
        agent_host: crate::claude_host::host_binary(&daemon.config)
            .is_ok_and(|host| protocol::claude_bin::is_executable_file(&host)),
        claude: claude_path_in(
            &environment,
            configured(AgentKind::Claude),
            login_path.as_deref(),
        )
        .is_some(),
        codex: codex_path_in(
            &environment,
            configured(AgentKind::Codex),
            login_path.as_deref(),
        )
        .is_some(),
        git: crate::git::git_bin(daemon.config.git_bin.as_deref()).is_some(),
        login_shell: login_path.is_some(),
        pty: crate::terminal::open_terminal(80, 24).is_ok(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn values(session: Option<&str>, secret: Option<&str>) -> Result<Option<Sandbox>> {
        Sandbox::from_values(session.map(OsString::from), secret.map(OsString::from))
    }

    /// A computer's ccd names neither variable; a sandbox's names both, and either alone, a session that is not a
    /// uid or an empty secret stops it before it serves anybody.
    #[test]
    fn a_sandbox_is_both_variables_or_neither() {
        assert!(values(None, None).unwrap().is_none());
        let uid = protocol::uid::new().unwrap();
        let sandbox = values(Some(&uid.to_ascii_lowercase()), Some("s3cret"))
            .unwrap()
            .unwrap();
        assert_eq!(sandbox.session_uid, uid, "kept as uids are written");
        assert_eq!(sandbox.secret, "s3cret");
        assert!(values(Some(&uid), None).is_err());
        assert!(values(None, Some("s3cret")).is_err());
        assert!(values(Some("not-a-uid"), Some("s3cret")).is_err());
        assert!(values(Some(&uid), Some("")).is_err());
    }

    /// **A sandbox's one start is its own session (minor 92), once its home has named it (minor 94).** A computer
    /// names every start afresh; a sandbox refuses a start until home's record names it, then starts its session under
    /// the uid it was given, and refuses a second start once that session exists. Must-fail: with a fresh uid for
    /// every start, the sandbox's start is another session; without the place's check, it starts before home's write.
    #[tokio::test]
    async fn a_sandbox_starts_its_own_session_and_no_other() {
        let daemon = Daemon::new(
            protocol::config::Config::default(),
            Arc::new(crate::store::Store::open_temp("ccd-sandbox")),
            Arc::new(crate::apns::LoggingPushSender::new()),
            crate::state::Endpoint {
                host: "127.0.0.1".into(),
                port: 8787,
                tls: false,
            },
        );
        let computer = daemon.new_session_uid().await.unwrap();
        assert!(protocol::uid::is_well_formed(&computer));
        assert_ne!(computer, daemon.new_session_uid().await.unwrap());

        let uid = protocol::uid::new().unwrap();
        assert!(daemon
            .sandbox
            .set(Sandbox {
                session_uid: uid.clone(),
                secret: "s3cret".into(),
            })
            .is_ok());
        let refused = daemon.new_session_uid().await.unwrap_err().to_string();
        assert!(
            refused.contains("not been handed its session"),
            "the sandbox writes once home names it: {refused}"
        );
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
        daemon.store.activate("m-begin", 1, &begun).unwrap();
        assert_eq!(daemon.new_session_uid().await.unwrap(), uid);
        let now = protocol::time::now_rfc3339();
        let row = crate::store::SessionRow {
            session_uid: uid.clone(),
            session_id: uid.clone(),
            cwd: "/tmp".into(),
            claude_session_id: None,
            transcript_path: None,
            lifecycle: protocol::event::Lifecycle::Live,
            created_at: now.clone(),
            updated_at: now,
            agent: AgentKind::Claude,
            codex_thread_id: None,
        };
        assert_eq!(
            daemon.store.begin_run(&row, &uid, None, None).unwrap(),
            None
        );
        let refused = daemon.new_session_uid().await.unwrap_err().to_string();
        assert_eq!(refused, "this sandbox already runs its session");
    }

    /// **A sandbox's agent starts, and starts again, on the sign-in on the sandbox's disk (minor 94, SI6).** A sandbox
    /// keeps no accounts: a session that came from home with an account resumes there on the agent's own home, and one
    /// that begins there starts on it, neither refused for want of an account. Must-fail: without the sandbox's
    /// answer, its relaunch is refused "Add an account before resuming this session." and its start "Add an account
    /// before starting a session."
    #[tokio::test]
    async fn a_sandbox_resumes_its_agent_on_its_own_sign_in() {
        let daemon = Daemon::new(
            protocol::config::Config::default(),
            Arc::new(crate::store::Store::open_temp("ccd-sandbox-resume")),
            Arc::new(crate::apns::LoggingPushSender::new()),
            crate::state::Endpoint {
                host: "127.0.0.1".into(),
                port: 8787,
                tls: false,
            },
        );
        let uid = protocol::uid::new().unwrap();
        let resumed = |daemon: Arc<Daemon>, uid: String| async move {
            crate::accounts::spread::spread_home(
                &daemon,
                &std::env::temp_dir(),
                &AgentKind::Claude,
                &uid,
                async { Ok(None) },
            )
            .await
        };
        let at_home = resumed(Arc::clone(&daemon), uid.clone()).await;
        assert!(
            at_home
                .as_ref()
                .is_err_and(|err| err.to_string().contains("Add an account")),
            "the premise: a computer resumes a run on an account: {at_home:?}"
        );
        assert!(daemon
            .sandbox
            .set(Sandbox {
                session_uid: uid.clone(),
                secret: "s3cret".into(),
            })
            .is_ok());
        assert!(matches!(resumed(Arc::clone(&daemon), uid).await, Ok(None)));
        let environment = std::collections::HashMap::new();
        let started = crate::accounts::spread::choose(
            &daemon,
            &std::env::temp_dir(),
            &AgentKind::Claude,
            None,
            &environment,
            None,
        )
        .await;
        assert!(
            matches!(started, Ok(None)),
            "a start in a sandbox: {started:?}"
        );
    }
}

use protocol::ws::{ClientMessage, ServerMessage};
use std::time::{Duration, Instant};

pub(crate) fn meaningful(message: &ClientMessage) -> bool {
    use ClientMessage::*;
    !matches!(
        message,
        Hello { .. }
            | Ping
            | Sessions
            | Subscribe { .. }
            | Unsubscribe { .. }
            | History { .. }
            | RegisterPush { .. }
            | GetMachineStats
            | ListProjects
            | ListAccounts { .. }
            | GetRunGit { .. }
            | GetProjectGit { .. }
            | GetGithubAccount { .. }
            | TerminalCredit { .. }
            | TerminalResize { .. }
            | TerminalDetach { .. }
            | GetMove { .. }
            | SandboxCredential { .. }
            | SandboxTimer(protocol::ws::SandboxTimer {
                starts_turn: false,
                ..
            })
    )
}

#[derive(Default)]
pub(crate) struct Timer {
    last: Option<Instant>,
    waiting: Option<Instant>,
    job: Option<(i32, Instant)>,
    month: String,
    previous: u64,
    start: Option<Instant>,
    allowance: Duration,
    cpus: u32,
    deadline: i64,
    warning: String,
    capped: bool,
}

impl Timer {
    pub(crate) fn capped(&self) -> bool {
        self.capped
    }

    pub(crate) fn touch(&mut self) {
        self.last = Some(Instant::now());
    }

    #[cfg(test)]
    pub(crate) fn idle_for_six_minutes(&mut self) {
        self.last = Some(Instant::now() - Duration::from_secs(360));
    }

    #[cfg(test)]
    pub(crate) fn cap(&mut self) {
        self.capped = true;
    }

    fn quiet(&mut self, now: Instant, working: bool, waiting: bool, job: Option<i32>) -> bool {
        const HOUR: Duration = Duration::from_secs(3600);
        if (working && !waiting) || (self.job.is_some() && job.is_none()) {
            self.last = Some(now);
        }
        if waiting {
            self.waiting.get_or_insert(now);
        } else {
            self.waiting = None;
        }
        if self.job.map(|(id, _)| id) != job {
            self.job = job.map(|id| (id, now));
        }
        if [self.waiting, self.job.map(|(_, since)| since)]
            .into_iter()
            .flatten()
            .any(|since| now.duration_since(since) < HOUR)
        {
            return false;
        }
        now.duration_since(*self.last.get_or_insert(now)) >= Duration::from_secs(300)
    }

    /// The synced total may predate work done with every device asleep. Deduct only that difference.
    fn begin(
        &mut self,
        store: &crate::store::Store,
        month: &str,
        now: Instant,
        cpus: u32,
        seconds: u64,
        observed: u64,
    ) -> Result<()> {
        self.previous = store.read().query_row(
            "SELECT coalesce(max(vcpu_ms),0) FROM sandbox_usage WHERE month=?1",
            [month],
            |row| row.get(0),
        )?;
        self.month = month.to_string();
        self.start = Some(now);
        self.cpus = cpus;
        self.last = Some(now);
        let unseen = self
            .previous
            .saturating_sub(observed)
            .div_ceil(u64::from(cpus));
        self.allowance = Duration::from_secs(seconds).saturating_sub(Duration::from_millis(unseen));
        self.capped = self.allowance.is_zero();
        Ok(())
    }

    fn total(&self, now: Instant) -> u64 {
        self.previous.saturating_add(self.usage(now))
    }

    fn save(&self, store: &crate::store::Store, now: Instant) -> Result<()> {
        if self.start.is_some() {
            store.write().execute(
                "INSERT INTO sandbox_usage(month, vcpu_ms) VALUES(?1, ?2)
                ON CONFLICT(month) DO UPDATE SET vcpu_ms=max(vcpu_ms,excluded.vcpu_ms)",
                rusqlite::params![self.month, self.total(now)],
            )?;
        }
        Ok(())
    }

    /// Stop counting at release. A restarted daemon still has the last saved reading.
    pub(crate) fn finish(
        &mut self,
        store: &crate::store::Store,
    ) -> Result<protocol::ws::SandboxUsage> {
        use rusqlite::OptionalExtension;
        self.save(store, Instant::now())?;
        self.start = None;
        let (month, vcpu_ms) = store
            .read()
            .query_row(
                "SELECT month, vcpu_ms FROM sandbox_usage ORDER BY month DESC LIMIT 1",
                [],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()?
            .unwrap_or_else(|| (protocol::time::now_rfc3339()[..7].to_string(), 0));
        self.previous = vcpu_ms;
        Ok(protocol::ws::SandboxUsage { month, vcpu_ms })
    }

    fn usage(&self, now: Instant) -> u64 {
        self.start.map_or(0, |start| {
            (now.duration_since(start).min(self.allowance).as_millis() as u64)
                .saturating_mul(self.cpus.into())
        })
    }
}

pub(crate) async fn refresh(daemon: &Daemon, update: protocol::ws::SandboxTimer) -> ServerMessage {
    let protocol::ws::SandboxTimer {
        deadline_ms: deadline,
        allowance_seconds: seconds,
        cpus,
        warning,
        resumed,
        observed_ms,
        ..
    } = update;
    let uid = &daemon.sandbox.get().unwrap().session_uid;
    let (working, waiting) = match daemon.db.get_session(uid.clone()).await {
        Ok(Some(row)) => (
            daemon.may_be_working(&row).await,
            daemon.has_pending_card(uid).await,
        ),
        Ok(None) => (update.starts_turn, update.waiting),
        Err(_) => (true, false),
    };
    let job = daemon.terminals.foreground_job(uid);
    let moving = daemon.move_gate(uid).await.try_lock().is_err();
    let mut timer = daemon.timer.lock().unwrap();
    let now = Instant::now();
    if let Some(seconds) = seconds {
        let month = protocol::time::now_rfc3339();
        if timer.start.is_none()
            || timer.month != month[..7]
            || resumed
            || timer.deadline <= protocol::time::now_unix_ms()
        {
            if let Err(err) =
                timer.begin(&daemon.store, &month[..7], now, cpus, seconds, observed_ms)
            {
                crate::log_error!("could not read sandbox use: {err:#}");
                timer.capped = true;
            }
        }
    }
    if timer.deadline != deadline {
        timer.deadline = deadline;
        timer.warning = warning;
    }
    if let Err(err) = timer.save(&daemon.store, now) {
        crate::log_error!("could not record sandbox use: {err:#}");
    }
    if timer.capped {
        daemon.moves.tools.send_replace(());
    }
    ServerMessage::SandboxTime {
        month: timer.month.clone(),
        quiet: !moving && timer.quiet(now, working, waiting, job),
        capped: timer.capped,
        vcpu_ms: timer.total(now),
    }
}

/// The cap must still fire when the last socket has gone away.
pub(crate) async fn watch(daemon: Arc<Daemon>) {
    let uid = &daemon.sandbox.get().unwrap().session_uid;
    let mut saved = Instant::now();
    loop {
        tokio::time::sleep(Duration::from_secs(1)).await;
        let (stop, notice) = {
            let mut timer = daemon.timer.lock().unwrap();
            let now = Instant::now();
            let left = timer.deadline.saturating_sub(protocol::time::now_unix_ms());
            // A limit already past came during a pause: the sandbox did not stop at it.
            let notice = if !timer.warning.is_empty() && (0..=60_000).contains(&left) {
                let message = std::mem::take(&mut timer.warning);
                crate::log_info!("{uid}: {message}");
                Some(("sandbox_deadline", message))
            } else {
                None
            };
            if !timer.capped && saved.elapsed() >= Duration::from_secs(60) {
                if let Err(err) = timer.save(&daemon.store, now) {
                    crate::log_error!("could not record sandbox use: {err:#}");
                }
                saved = now;
            }
            if !timer.capped
                && timer
                    .start
                    .is_some_and(|start| now.duration_since(start) >= timer.allowance)
            {
                timer.capped = true;
                if let Err(err) = timer.save(&daemon.store, now) {
                    crate::log_error!("could not record sandbox use: {err:#}");
                }
                crate::log_info!(
                    "{uid}: monthly cap reached at {:.6} vCPU-hours",
                    timer.usage(now) as f64 / 3_600_000.0
                );
                (
                    true,
                    Some(("sandbox_cap", "The monthly cap has been reached.".into())),
                )
            } else {
                (false, notice)
            }
        };
        if stop {
            daemon.moves.tools.send_replace(());
            daemon.stop_run(uid).await;
        }
        if let Some((kind, message)) = notice {
            use protocol::event::{EventKind, PendingEvent, SessionKey, Source};
            if let Ok(Some(row)) = daemon.db.get_session(uid.clone()).await {
                if crate::moves::refusal(&daemon, uid).is_none() {
                    let event = PendingEvent::new(
                        &SessionKey::new(uid, &row.session_id),
                        EventKind::Notification,
                        serde_json::json!({"notification_type":kind,"message":message}),
                        Source::Daemon,
                    );
                    if let Err(err) = daemon.ingest(event).await {
                        crate::log_error!("could not record the sandbox notice: {err:#}");
                    }
                }
            }
        }
    }
}

#[cfg(test)]
mod clock_tests {
    use super::*;
    use protocol::ws::ClientMessage;

    #[tokio::test]
    async fn workspace_turn_is_not_quiet_after_six_minutes() {
        let daemon = Daemon::new(
            Default::default(),
            Arc::new(crate::store::Store::open_temp("remote-time")),
            Arc::new(crate::apns::LoggingPushSender::new()),
            crate::state::Endpoint {
                host: "localhost".into(),
                port: 1,
                tls: false,
            },
        );
        let uid = protocol::uid::new().unwrap();
        assert!(daemon
            .sandbox
            .set(Sandbox {
                session_uid: uid.clone(),
                secret: "s".into()
            })
            .is_ok());
        daemon
            .store
            .write()
            .execute(
                "INSERT INTO sandbox_workspaces VALUES (?1,'/project')",
                [uid],
            )
            .unwrap();
        daemon.timer.lock().unwrap().last = Some(Instant::now() - Duration::from_secs(360));
        let timer = serde_json::from_value(
            serde_json::json!({"starts_turn":true,"deadline_ms":i64::MAX,"warning":"","cpus":2}),
        )
        .unwrap();
        assert!(matches!(
            refresh(&daemon, timer).await,
            ServerMessage::SandboxTime { quiet: false, .. }
        ));
        daemon.timer.lock().unwrap().idle_for_six_minutes();
        let timer = serde_json::from_value(
            serde_json::json!({"waiting":true,"deadline_ms":i64::MAX,"warning":"","cpus":2}),
        )
        .unwrap();
        assert!(
            matches!(
                refresh(&daemon, timer).await,
                ServerMessage::SandboxTime { quiet: false, .. }
            ),
            "a card has an hour"
        );
        // Tools that are connected and idle cost as much as a sandbox nobody uses.
        let _tools = daemon.moves.tools.subscribe();
        daemon.timer.lock().unwrap().last = Some(Instant::now() - Duration::from_secs(360));
        let timer = serde_json::from_value(
            serde_json::json!({"deadline_ms":i64::MAX,"warning":"","cpus":2}),
        )
        .unwrap();
        assert!(matches!(
            refresh(&daemon, timer).await,
            ServerMessage::SandboxTime { quiet: true, .. }
        ));
    }

    /// **Only a limit still ahead is told.** A sandbox paused for being quiet and woken after its old limit would have
    /// come keeps that limit until the app sends the new one, and was never paused at it.
    #[tokio::test]
    async fn a_limit_that_passed_during_a_pause_is_not_told() {
        for (left, told) in [(30_000, 1), (-10_800_000, 0)] {
            let daemon = Daemon::new(
                Default::default(),
                Arc::new(crate::store::Store::open_temp("sandbox-limit")),
                Arc::new(crate::apns::LoggingPushSender::new()),
                crate::state::Endpoint {
                    host: "localhost".into(),
                    port: 1,
                    tls: false,
                },
            );
            let uid = protocol::uid::new().unwrap();
            assert!(daemon
                .sandbox
                .set(Sandbox {
                    session_uid: uid.clone(),
                    secret: "s".into()
                })
                .is_ok());
            let now = protocol::time::now_rfc3339();
            let row = crate::store::SessionRow {
                session_uid: uid.clone(),
                session_id: uid.clone(),
                cwd: "/tmp".into(),
                claude_session_id: None,
                transcript_path: None,
                lifecycle: protocol::event::Lifecycle::Live,
                created_at: now.clone(),
                updated_at: now,
                agent: AgentKind::Claude,
                codex_thread_id: None,
            };
            daemon.store.begin_run(&row, &uid, None, None).unwrap();
            {
                let mut timer = daemon.timer.lock().unwrap();
                timer.deadline = protocol::time::now_unix_ms() + left;
                timer.warning = "Paused at E2B's 1-hour limit".into();
            }
            let watching = tokio::spawn(watch(Arc::clone(&daemon)));
            tokio::time::sleep(Duration::from_millis(1500)).await;
            watching.abort();
            let kept: i64 = daemon
                .store
                .read()
                .query_row(
                    "SELECT count(*) FROM events WHERE session_uid=?1 AND payload LIKE '%sandbox_deadline%'",
                    [&uid],
                    |row| row.get(0),
                )
                .unwrap();
            assert_eq!(kept, told, "{left} ms left");
        }
    }

    #[test]
    fn a_finished_command_starts_five_minutes_of_activity() {
        let t = Instant::now();
        let at = |s| t + Duration::from_secs(s);
        let mut timer = Timer {
            last: Some(t),
            ..Default::default()
        };
        assert!(!timer.quiet(t, false, false, Some(42)));
        assert!(!timer.quiet(at(1200), false, false, Some(42)));
        assert!(!timer.quiet(at(1230), false, false, None));
        assert!(!timer.quiet(at(1529), false, false, None));
        assert!(timer.quiet(at(1530), false, false, None));
    }

    #[test]
    fn activity_windows_do_not_extend_each_other() {
        let t = Instant::now();
        let at = |s| t + Duration::from_secs(s);
        let mut timer = Timer {
            last: Some(t),
            ..Default::default()
        };
        assert!(!timer.quiet(at(299), false, false, None));
        assert!(timer.quiet(at(300), false, false, None));
        assert!(!timer.quiet(at(300), false, false, Some(42)));
        assert!(!timer.quiet(at(3899), false, false, Some(42)));
        assert!(timer.quiet(at(3900), false, false, Some(42)));
        assert!(!timer.quiet(at(3901), false, false, Some(43)));
        assert!(!timer.quiet(at(3902), true, true, None));
        assert!(timer.quiet(at(7502), true, true, None));
        assert!(!timer.quiet(at(7503), true, false, None));
        assert!(!timer.quiet(at(7802), false, false, None));
        assert!(timer.quiet(at(7803), false, false, None));
    }

    #[test]
    fn two_cpus_consume_five_hundredths_in_ninety_seconds() {
        let t = Instant::now();
        let timer = Timer {
            start: Some(t),
            cpus: 2,
            allowance: Duration::from_secs(90),
            ..Default::default()
        };
        assert_eq!(timer.usage(t + Duration::from_secs(89)), 178_000);
        assert_eq!(timer.usage(t + Duration::from_secs(90)), 180_000);
        assert_eq!(timer.usage(t + Duration::from_secs(95)), 180_000);
    }

    #[test]
    fn a_wake_keeps_the_months_usage_across_daemon_restarts() {
        let store = crate::store::Store::open_temp("sandbox-month");
        let mut timer = Timer::default();
        let now = Instant::now();
        timer.begin(&store, "2026-12", now, 2, 90, 0).unwrap();
        timer.save(&store, now + Duration::from_secs(30)).unwrap();
        let mut wake = Timer::default();
        wake.begin(&store, "2026-12", now, 2, 90, 0).unwrap();
        assert_eq!(wake.allowance, Duration::from_secs(60));
        assert_eq!(wake.total(now), 60000);
        wake.begin(&store, "2026-12", now, 2, 60, 60000).unwrap();
        assert_eq!(wake.allowance, Duration::from_secs(60));
        wake.begin(&store, "2027-01", now, 2, 90, 0).unwrap();
        assert_eq!(wake.total(now), 0);
    }

    #[test]
    fn background_traffic_cannot_keep_a_sandbox_running() {
        for request in [
            ClientMessage::Ping,
            ClientMessage::Sessions,
            ClientMessage::GetMachineStats,
        ] {
            assert!(!meaningful(&request));
        }
    }
}
