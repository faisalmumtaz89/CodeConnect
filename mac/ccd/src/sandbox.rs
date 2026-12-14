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
