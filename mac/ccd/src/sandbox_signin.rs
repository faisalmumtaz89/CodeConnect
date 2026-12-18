//! A sandbox's agent signs in with its own flow (minor 96), approved by the person in their own browser.
//!
//! The sign-in belongs to the daemon, not to a connection: its process and its stdin outlive every reconnect, every
//! device is told where it stands ([`SignIn::subscribe`]), and one at a time goes. Claude's `auth login` runs over
//! pipes; the one `code#state` line the person brings back is written to its waiting prompt and is never kept, logged
//! or filed. Codex's device code runs over its app-server (`account/login/start`), which needs nothing brought back.
//! The credential lands only on the sandbox's disk, where the agent keeps it, and goes with the sandbox. A sign-in
//! going counts as a turn waiting on the person ([`crate::sandbox::Timer::signing_in`]).

use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::{Context, Result};
use protocol::agent::AgentKind;
use protocol::secret::Redacted;
use protocol::ws::{SandboxSignInState, ServerMessage, SignInStep};
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::unix::pipe;
use tokio::sync::{mpsc, oneshot, watch};

use crate::state::Daemon;

/// How long the agent's own sign-in status may take to answer.
const STATUS_WAIT: Duration = Duration::from_secs(10);

/// Codex's device code lives fifteen minutes.
const CODEX_CODE_LIFE: Duration = Duration::from_secs(15 * 60);

#[derive(Default)]
pub(crate) struct SignIn {
    shown: watch::Sender<Option<Shown>>,
    running: Mutex<Option<Running>>,
}

/// What every device is shown, and when its code runs out.
#[derive(Clone)]
pub(crate) struct Shown {
    state: SandboxSignInState,
    ends: Option<Instant>,
}

/// The sign-in going: where a code is delivered and how it is ended.
struct Running {
    code: mpsc::Sender<Redacted>,
    cancel: oneshot::Sender<()>,
}

impl Shown {
    pub(crate) fn message(&self) -> ServerMessage {
        let mut state = self.state.clone();
        state.seconds_left = self
            .ends
            .map(|ends| ends.saturating_duration_since(Instant::now()).as_secs());
        ServerMessage::SandboxSignIn(state)
    }
}

fn state(agent: &AgentKind, step: SignInStep) -> SandboxSignInState {
    SandboxSignInState {
        agent: agent.clone(),
        step,
        link: None,
        user_code: None,
        needs_code: false,
        seconds_left: None,
        email: None,
        message: None,
    }
}

impl SignIn {
    /// A receiver whose first `changed` is the state now, if there is one, and then each change.
    pub(crate) fn subscribe(&self) -> watch::Receiver<Option<Shown>> {
        let mut seen = self.shown.subscribe();
        seen.mark_changed();
        seen
    }

    fn publish(&self, shown: SandboxSignInState, ends: Option<Instant>) {
        self.shown.send_replace(Some(Shown { state: shown, ends }));
    }

    /// The code the person brought back, delivered only while a prompt waits for one.
    pub(crate) fn submit(&self, code: Redacted) {
        let running = self.running.lock().unwrap();
        let waiting =
            self.shown.borrow().as_ref().is_some_and(|shown| {
                shown.state.step == SignInStep::Waiting && shown.state.needs_code
            });
        if let (true, Some(running)) = (waiting, running.as_ref()) {
            let _ = running.code.try_send(code);
        }
    }

    pub(crate) fn cancel(&self) {
        if let Some(running) = self.running.lock().unwrap().take() {
            let _ = running.cancel.send(());
        }
    }
}

/// The sign-in counts as a turn waiting on the person while it lives, on every way out.
struct Signing<'a>(&'a Daemon);

impl<'a> Signing<'a> {
    fn begin(daemon: &'a Daemon) -> Self {
        daemon.timer.lock().unwrap().signing_in(true);
        Self(daemon)
    }
}

impl Drop for Signing<'_> {
    fn drop(&mut self) {
        self.0.timer.lock().unwrap().signing_in(false);
    }
}

enum Outcome {
    SignedIn(Option<String>),
    Failed(String),
    Cancelled,
}

/// Start `agent`'s sign-in, or tell what it is signed in as when it already is and `again` does not ask for another.
/// One sign-in goes at a time, and every device sees it.
pub(crate) fn start(daemon: &Arc<Daemon>, agent: AgentKind, again: bool) {
    let (code_tx, code_rx) = mpsc::channel(1);
    let (cancel_tx, cancel_rx) = oneshot::channel();
    {
        let mut running = daemon.sign_in.running.lock().unwrap();
        if running.is_some() {
            return;
        }
        *running = Some(Running {
            code: code_tx,
            cancel: cancel_tx,
        });
    }
    let daemon = Arc::clone(daemon);
    tokio::spawn(async move {
        go(&daemon, agent, again, code_rx, cancel_rx).await;
        daemon.sign_in.running.lock().unwrap().take();
    });
}

async fn go(
    daemon: &Arc<Daemon>,
    agent: AgentKind,
    again: bool,
    code: mpsc::Receiver<Redacted>,
    cancel: oneshot::Receiver<()>,
) {
    let before = email_of(daemon, &agent).await;
    let outcome = match (again, before.clone()) {
        (false, Some(email)) => Outcome::SignedIn(Some(email)),
        _ => {
            let _signing = Signing::begin(daemon);
            match agent {
                AgentKind::Claude => claude_flow(daemon, code, cancel).await,
                AgentKind::Codex => codex_flow(daemon, cancel).await,
                _ => Outcome::Failed("This agent cannot sign in here.".into()),
            }
        }
    };
    let mut shown = state(&agent, SignInStep::Failed);
    match outcome {
        Outcome::SignedIn(email) => {
            shown.step = SignInStep::SignedIn;
            shown.email = email.clone();
            // Claude re-reads its file and Codex reloads it on a 401, but Codex holds on to an account it was
            // signed in to: an agent running on another account than the one approved is restarted (gate G6).
            if again && email != before {
                if let Some(sandbox) = daemon.sandbox.get() {
                    daemon.stop_through_link(&sandbox.session_uid).await;
                }
            }
        }
        Outcome::Failed(message) => shown.message = Some(message),
        Outcome::Cancelled => shown.step = SignInStep::Cancelled,
    }
    crate::log_info!("sandbox sign-in of {}: {:?}", agent.as_str(), shown.step);
    daemon.sign_in.publish(shown, None);
}

/// What Claude Code's `assistant` message says when the sign-in it holds was refused (`error: authentication_failed`,
/// read on 2.1.337 against a model server answering 401): its words.
pub(crate) fn claude_refused(message: &Value) -> Option<String> {
    (message["type"] == "assistant" && message["error"] == "authentication_failed").then(|| {
        message["message"]["content"][0]["text"]
            .as_str()
            .unwrap_or("Claude Code was refused its sign-in.")
            .to_string()
    })
}

/// What a failed Codex turn's `error` says when its sign-in was refused: `unauthorized`, or the HTTP failure that
/// carries a 401 (read on 0.174.0 against a model server answering 401): its words.
pub(crate) fn codex_refused(error: &Value) -> Option<String> {
    let info = &error["codexErrorInfo"];
    let refused = info == "unauthorized"
        || info
            .as_object()
            .is_some_and(|kinds| kinds.values().any(|kind| kind["httpStatusCode"] == 401));
    refused.then(|| {
        error["message"]
            .as_str()
            .unwrap_or("Codex was refused its sign-in.")
            .to_string()
    })
}

/// The sandbox's agent was refused its sign-in (a 401, or the sign-in's end date): the sign-in step comes back with
/// the agent's words, and the session says so in its timeline. Said once for each refusal: a sign-in going, or the
/// refusal already told, says it no more (C14).
pub(crate) async fn refused(daemon: &Arc<Daemon>, agent: AgentKind, words: String) {
    let Some(sandbox) = daemon.sandbox.get() else {
        return;
    };
    if daemon.sign_in.running.lock().unwrap().is_some()
        || daemon
            .sign_in
            .shown
            .borrow()
            .as_ref()
            .is_some_and(|shown| shown.state.step == SignInStep::Expired)
    {
        return;
    }
    crate::log_info!("sandbox sign-in of {} was refused", agent.as_str());
    let mut expired = state(&agent, SignInStep::Expired);
    expired.message = Some(words.clone());
    daemon.sign_in.publish(expired, None);
    use protocol::event::{EventKind, PendingEvent, SessionKey, Source};
    let uid = &sandbox.session_uid;
    if let Ok(Some(row)) = daemon.db.get_session(uid.clone()).await {
        let event = PendingEvent::new(
            &SessionKey::new(uid, &row.session_id),
            EventKind::Notification,
            json!({"notification_type": "sandbox_sign_in", "message": format!("Sign in again to continue. {words}")}),
            Source::Daemon,
        );
        if let Err(err) = daemon.ingest(event).await {
            crate::log_error!("could not record the sandbox sign-in notice: {err:#}");
        }
    }
}

/// The account `agent` is signed in as, from its own word; `None` when signed out or it did not answer.
async fn email_of(daemon: &Daemon, agent: &AgentKind) -> Option<String> {
    let asked = async {
        match agent {
            AgentKind::Claude => {
                let environment = crate::start_session::phone_environment();
                let claude = claude_in(daemon, &environment).await?;
                let args = [claude.as_os_str(), "auth".as_ref(), "status".as_ref()];
                let mut command =
                    crate::start_session::account_command(&environment, None, &args).await;
                command.current_dir(protocol::home_dir());
                let output = crate::spawn::output(&mut command).await.ok()?;
                let said: Value = serde_json::from_slice(&output.stdout).ok()?;
                (said["loggedIn"] == true).then(|| said["email"].as_str().map(str::to_string))?
            }
            AgentKind::Codex => {
                let mut server = CodexServer::start(daemon).await.ok()?;
                let read = server
                    .ask("account/read", json!({"refreshToken": false}))
                    .await;
                server.end().await;
                read.ok()?["account"]["email"].as_str().map(str::to_string)
            }
            _ => None,
        }
    };
    tokio::time::timeout(STATUS_WAIT, asked)
        .await
        .ok()
        .flatten()
}

async fn claude_in(
    daemon: &Daemon,
    environment: &std::collections::HashMap<std::ffi::OsString, std::ffi::OsString>,
) -> Option<std::path::PathBuf> {
    let login_path = crate::start_session::login_shell_path(environment).await;
    crate::start_session::claude_path_in(
        environment,
        daemon.config.agent_bin(&AgentKind::Claude),
        login_path.as_deref(),
    )
}

/// `claude auth login` over pipes, its stdin held open until the person's code comes or the sign-in ends.
async fn claude_flow(
    daemon: &Arc<Daemon>,
    mut code: mpsc::Receiver<Redacted>,
    mut cancel: oneshot::Receiver<()>,
) -> Outcome {
    let environment = crate::start_session::phone_environment();
    let Some(claude) = claude_in(daemon, &environment).await else {
        return Outcome::Failed("Claude Code is not installed here.".into());
    };
    let args = [
        claude.as_os_str(),
        "auth".as_ref(),
        "login".as_ref(),
        "--claudeai".as_ref(),
    ];
    let mut command = crate::start_session::login_shell_command(&environment, None, &args);
    command.current_dir(protocol::home_dir()).kill_on_drop(true);
    let started = crate::spawn::spawn_login(command)
        .map_err(anyhow::Error::from)
        .and_then(|(out, input, child)| {
            Ok((
                pipe::Receiver::from_owned_fd(out)?,
                pipe::Sender::from_owned_fd(input)?,
                child,
            ))
        });
    let (mut output, mut input, mut child) = match started {
        Ok(started) => started,
        Err(err) => return Outcome::Failed(format!("Claude Code did not start: {err:#}")),
    };
    let mut said = Vec::new();
    let mut link: Option<String> = None;
    let mut buf = [0u8; 4096];
    let mut eof = false;
    let mut status = None;
    let outcome = loop {
        tokio::select! {
            _ = &mut cancel => break Outcome::Cancelled,
            read = output.read(&mut buf), if !eof => {
                match read {
                    Ok(n) if n > 0 => said.extend_from_slice(&buf[..n]),
                    _ => eof = true,
                }
                said.drain(..said.len().saturating_sub(32768));
                if link.is_none() {
                    let text = crate::accounts::plain(&said);
                    if let Some((url, _, _)) = crate::accounts::handoff("claude", &text) {
                        let mut waiting = state(&AgentKind::Claude, SignInStep::Waiting);
                        waiting.link = Some(Redacted::from(url.clone()));
                        waiting.needs_code = true;
                        daemon.sign_in.publish(waiting, None);
                        link = Some(url);
                    }
                }
            }
            ended = child.wait(), if status.is_none() => status = ended.ok(),
            brought = code.recv(), if link.is_some() && status.is_none() => {
                let Some(brought) = brought else { break Outcome::Cancelled };
                let link = link.as_deref().unwrap_or_default();
                let problem = if brought.expose().contains('#') {
                    crate::accounts::validate_response("claude", link, brought.expose()).err().map(|err| err.to_string())
                } else {
                    Some("That doesn't look like the full code. Copy all of it, including the # in the middle.".to_string())
                };
                if let Some(problem) = problem {
                    let mut waiting = state(&AgentKind::Claude, SignInStep::Waiting);
                    waiting.link = Some(Redacted::from(link.to_string()));
                    waiting.needs_code = true;
                    waiting.message = Some(problem);
                    daemon.sign_in.publish(waiting, None);
                    continue;
                }
                let mut line = brought.expose().as_bytes().to_vec();
                line.push(b'\n');
                said.clear();
                if input.write_all(&line).await.is_err() {
                    break Outcome::Failed("Claude Code stopped before it took the code.".into());
                }
                daemon.sign_in.publish(state(&AgentKind::Claude, SignInStep::Checking), None);
            }
        }
        if status.is_some() && (eof || link.is_none()) {
            break match status {
                Some(status) if status.success() => {
                    Outcome::SignedIn(email_of(daemon, &AgentKind::Claude).await)
                }
                _ => Outcome::Failed(words(&said)),
            };
        }
    };
    crate::start_session::end_agent(&mut child).await;
    outcome
}

/// The agent's own words for why its sign-in did not finish.
fn words(said: &[u8]) -> String {
    crate::accounts::plain(said)
        .lines()
        .rev()
        .map(str::trim)
        .find(|line| line.starts_with("Couldn't log in") || line.starts_with("Error"))
        .map_or_else(
            || "Sign-in ended before it finished. Try again.".to_string(),
            str::to_string,
        )
}

/// `codex app-server`, spoken to in JSON lines.
struct CodexServer {
    child: tokio::process::Child,
    input: tokio::process::ChildStdin,
    lines: tokio::io::Lines<BufReader<tokio::process::ChildStdout>>,
    next: u64,
}

impl CodexServer {
    async fn start(daemon: &Daemon) -> Result<Self> {
        let environment = crate::start_session::phone_environment();
        let login_path = crate::start_session::login_shell_path(&environment).await;
        let codex = crate::start_session::codex_path_in(
            &environment,
            daemon.config.agent_bin(&AgentKind::Codex),
            login_path.as_deref(),
        )
        .context("Codex is not installed here.")?;
        let args = [
            codex.as_os_str(),
            "app-server".as_ref(),
            "-c".as_ref(),
            r#"cli_auth_credentials_store="file""#.as_ref(),
        ];
        let mut command = crate::start_session::account_command(&environment, None, &args).await;
        command
            .current_dir(protocol::home_dir())
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null());
        let mut child = crate::spawn::spawn(&mut command)?;
        let input = child.stdin.take().context("no pipe")?;
        let lines = BufReader::new(child.stdout.take().context("no pipe")?).lines();
        let mut server = Self {
            child,
            input,
            lines,
            next: 1,
        };
        server
            .ask(
                "initialize",
                json!({"clientInfo": {"name": "codeconnect-ccd", "title": "CodeConnect daemon", "version": "0"}}),
            )
            .await?;
        server.write(&json!({"method": "initialized"})).await?;
        Ok(server)
    }

    async fn write(&mut self, frame: &Value) -> Result<()> {
        self.input
            .write_all(format!("{frame}\n").as_bytes())
            .await
            .context("Codex stopped.")
    }

    /// The next frame it sends; what its shell printed as it started is not one.
    async fn frame(&mut self) -> Result<Value> {
        loop {
            let line = self.lines.next_line().await?.context("Codex stopped.")?;
            if let Ok(frame) = serde_json::from_str::<Value>(&line) {
                return Ok(frame);
            }
        }
    }

    /// `method`'s result, other frames passed over.
    async fn ask(&mut self, method: &str, params: Value) -> Result<Value> {
        let id = self.next;
        self.next += 1;
        self.write(&json!({"id": id, "method": method, "params": params}))
            .await?;
        loop {
            let frame = self.frame().await?;
            if frame["id"] == id {
                anyhow::ensure!(frame["result"].is_object(), "Codex refused {method}.");
                return Ok(frame["result"].clone());
            }
        }
    }

    async fn end(mut self) {
        drop(self.input);
        crate::start_session::end_agent(&mut self.child).await;
    }
}

/// `account/login/start` of a device code: its link and code are shown, and the person approves on OpenAI's page.
async fn codex_flow(daemon: &Arc<Daemon>, mut cancel: oneshot::Receiver<()>) -> Outcome {
    let mut server = match CodexServer::start(daemon).await {
        Ok(server) => server,
        Err(err) => return Outcome::Failed(format!("{err:#}")),
    };
    let outcome = async {
        let started = server
            .ask("account/login/start", json!({"type": "chatgptDeviceCode"}))
            .await?;
        let login_id = started["loginId"].as_str().context("no login id")?.to_string();
        let mut waiting = state(&AgentKind::Codex, SignInStep::Waiting);
        waiting.link = started["verificationUrl"].as_str().map(|url| Redacted::from(url.to_string()));
        waiting.user_code = started["userCode"].as_str().map(|code| Redacted::from(code.to_string()));
        daemon
            .sign_in
            .publish(waiting, Some(Instant::now() + CODEX_CODE_LIFE));
        loop {
            tokio::select! {
                _ = &mut cancel => {
                    let _ = server.ask("account/login/cancel", json!({"loginId": login_id})).await;
                    return Ok(Outcome::Cancelled);
                }
                frame = server.frame() => {
                    let frame = frame?;
                    if frame["method"] == "account/login/completed" && frame["params"]["loginId"] == login_id.as_str() {
                        if frame["params"]["success"] == true {
                            let account = server.ask("account/read", json!({"refreshToken": false})).await?;
                            return Ok(Outcome::SignedIn(account["account"]["email"].as_str().map(str::to_string)));
                        }
                        let why = frame["params"]["error"].as_str().unwrap_or("Sign-in did not finish.");
                        return Ok(Outcome::Failed(why.to_string()));
                    }
                }
            }
        }
    }
    .await
    .unwrap_or_else(|err: anyhow::Error| Outcome::Failed(format!("{err:#}")));
    server.end().await;
    outcome
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::{Path, PathBuf};

    /// A stand-in `claude` shaped from the real one (a-signin-run, 2.1.332): `auth login` prints its link, holds stdin
    /// open for one line and, given `good#<state>`, stores the account; any other line is "wasn't accepted" and exit 1.
    const CLAUDE: &str = "#!/bin/sh\nhere=$(dirname \"$0\")\necho \"$1 $2\" >> \"$here/runs\"\n\
        if [ \"$1 $2\" = \"auth status\" ]; then\n\
          if [ -f \"$here/credential\" ]; then printf '{\"loggedIn\": true, \"authMethod\": \"claude.ai\", \"email\": \"%s\"}\\n' \"$(cat \"$here/credential\")\"; exit 0; fi\n\
          printf '{\"loggedIn\": false, \"authMethod\": \"none\"}\\n'; exit 1\n\
        fi\n\
        if [ \"$1 $2\" = \"auth login\" ]; then\n\
          echo $$ > \"$here/pid\"\n\
          echo 'Opening browser to sign in…'; echo \"If the browser didn't open, visit:\"\n\
          echo 'https://claude.ai/oauth/authorize?fixture'; printf 'Paste code here if prompted > '\n\
          read -r line\n\
          case \"$line\" in\n\
            good#*) timeout 1 cat >> \"$here/more\"; echo approved@example.test > \"$here/credential\"; echo 'Login successful.'; exit 0;;\n\
            *) echo 'Signing in…'; echo \"Couldn't log in: That code wasn't accepted. It may be incomplete, expired, already used, or from an earlier sign-in attempt. Sign in again to get a new code.\"; exit 1;;\n\
          esac\n\
        fi\nexit 2\n";

    /// A stand-in `codex app-server` shaped from the real one (a-signin-run, 0.177.4): `account/login/start` answers
    /// the link and code, and `account/login/completed` follows when `approve` or `expire` appears next to it, or at a
    /// cancel.
    const CODEX: &str = "#!/bin/sh\nhere=$(dirname \"$0\")\necho \"$1\" >> \"$here/runs\"\n[ \"$1\" = app-server ] || exit 2\n\
        while IFS= read -r line; do\n\
          id=$(printf '%s' \"$line\" | sed -n 's/.*\"id\":\\([0-9]*\\).*/\\1/p')\n\
          case \"$line\" in\n\
            *'\"initialize\"'*) printf '{\"id\":%s,\"result\":{\"userAgent\":\"stand-in\"}}\\n' \"$id\";;\n\
            *account/login/start*)\n\
              printf '{\"id\":%s,\"result\":{\"type\":\"chatgptDeviceCode\",\"loginId\":\"L1\",\"verificationUrl\":\"https://auth.openai.com/codex/device\",\"userCode\":\"ABCD-EFGH\"}}\\n' \"$id\"\n\
              ( while :; do\n\
                  if [ -f \"$here/approve\" ]; then echo approved@example.test > \"$here/credential\"; printf '{\"method\":\"account/login/completed\",\"params\":{\"loginId\":\"L1\",\"success\":true,\"error\":null}}\\n'; exit; fi\n\
                  if [ -f \"$here/expire\" ]; then printf '{\"method\":\"account/login/completed\",\"params\":{\"loginId\":\"L1\",\"success\":false,\"error\":\"device auth timed out after 15 minutes\"}}\\n'; exit; fi\n\
                  sleep 0.05; done ) &;;\n\
            *account/login/cancel*) echo cancelled > \"$here/cancelled\"; printf '{\"id\":%s,\"result\":{\"status\":\"canceled\"}}\\n' \"$id\";;\n\
            *account/read*) if [ -f \"$here/credential\" ]; then printf '{\"id\":%s,\"result\":{\"account\":{\"email\":\"%s\",\"planType\":\"plus\",\"type\":\"chatgpt\"},\"requiresOpenaiAuth\":true}}\\n' \"$id\" \"$(cat \"$here/credential\")\"; else printf '{\"id\":%s,\"result\":{\"account\":null,\"requiresOpenaiAuth\":true}}\\n' \"$id\"; fi;;\n\
          esac\n\
        done\n";

    struct Rig {
        daemon: Arc<Daemon>,
        dir: PathBuf,
        _env: crate::ProcessEnvRead,
    }

    fn rig(name: &str) -> Rig {
        let env = crate::ProcessEnvRead::take();
        let dir = std::env::temp_dir().join(format!(
            "ccd-signin-{name}-{}",
            protocol::uid::new().unwrap()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let stand_in = |file: &str, body: &str| {
            let path = dir.join(file);
            std::fs::write(&path, body).unwrap();
            std::fs::set_permissions(&path, std::os::unix::fs::PermissionsExt::from_mode(0o755))
                .unwrap();
            path.display().to_string()
        };
        let config = protocol::config::Config {
            claude_bin: Some(stand_in("claude", CLAUDE)),
            codex_bin: Some(stand_in("codex", CODEX)),
            ..Default::default()
        };
        let daemon = Daemon::new(
            config,
            Arc::new(crate::store::Store::open_temp("ccd-signin")),
            Arc::new(crate::apns::LoggingPushSender::new()),
            crate::state::Endpoint {
                host: "127.0.0.1".into(),
                port: 8787,
                tls: false,
            },
        );
        assert!(daemon
            .sandbox
            .set(crate::sandbox::Sandbox {
                session_uid: protocol::uid::new().unwrap(),
                secret: "s3cret".into()
            })
            .is_ok());
        Rig {
            daemon,
            dir,
            _env: env,
        }
    }

    /// The state once it is `step`, waited for.
    async fn until(daemon: &Daemon, step: SignInStep) -> SandboxSignInState {
        let mut seen = daemon.sign_in.subscribe();
        tokio::time::timeout(Duration::from_secs(20), async {
            loop {
                if let Some(shown) = seen
                    .borrow_and_update()
                    .as_ref()
                    .filter(|s| s.state.step == step)
                {
                    let ServerMessage::SandboxSignIn(told) = shown.message() else {
                        unreachable!()
                    };
                    return told;
                }
                seen.changed().await.unwrap();
            }
        })
        .await
        .unwrap_or_else(|_| {
            panic!(
                "never reached {step:?}: {:?}",
                daemon
                    .sign_in
                    .shown
                    .borrow()
                    .as_ref()
                    .map(|s| s.state.clone())
            )
        })
    }

    fn runs(dir: &Path) -> String {
        std::fs::read_to_string(dir.join("runs")).unwrap_or_default()
    }

    const MARKER: &str = "MARKER-SECRET-CODE#MARKER-STATE";

    /// **A refused sign-in is recognised from what each agent really says (C14).** The shapes are the ones read in a
    /// sandbox on Claude Code 2.1.337 and Codex 0.174.0 against a model server answering 401, and Codex's own
    /// `unauthorized`; a refusal for any other reason is not one. Must-fail: a detector for `unauthorized` alone misses
    /// Codex's 401.
    #[test]
    fn a_refusal_is_read_from_the_shapes_the_agents_really_send() {
        let claude = json!({"type": "assistant", "error": "authentication_failed", "message": {"content": [
            {"type": "text", "text": "Failed to authenticate: OAuth session expired and could not be refreshed"}]}});
        assert_eq!(
            claude_refused(&claude).unwrap(),
            "Failed to authenticate: OAuth session expired and could not be refreshed"
        );
        let overloaded = json!({"type": "assistant", "error": "rate_limit", "message": {"content": [{"type": "text", "text": "x"}]}});
        assert!(claude_refused(&overloaded).is_none());
        assert!(
            claude_refused(&json!({"type": "user", "error": "authentication_failed"})).is_none()
        );
        let codex = json!({"message": "unexpected status 401 Unauthorized: Your access token could not be refreshed", "codexErrorInfo": {"httpConnectionFailed": {"httpStatusCode": 401}}});
        assert!(codex_refused(&codex)
            .unwrap()
            .starts_with("unexpected status 401"));
        assert!(
            codex_refused(&json!({"message": "m", "codexErrorInfo": "unauthorized"})).is_some()
        );
        assert!(codex_refused(&json!({"message": "m", "codexErrorInfo": {"httpConnectionFailed": {"httpStatusCode": 500}}})).is_none());
        assert!(
            codex_refused(&json!({"message": "m", "codexErrorInfo": "usageLimitExceeded"}))
                .is_none()
        );
    }

    /// **A refusal pauses the session and asks, once (C14).** Every device is told `expired` with the agent's words;
    /// a second refusal says nothing more; a sign-in going is not interrupted by one; Sign In Again then carries on
    /// as any sign-in. Must-fail: without the once-check each refused turn files another notice.
    #[tokio::test]
    async fn a_refused_agent_asks_to_sign_in_again_once_and_a_new_sign_in_replaces_it() {
        let rig = rig("refused");
        let uid = rig.daemon.sandbox.get().unwrap().session_uid.clone();
        let package = crate::store_move::Package {
            registrations: Vec::new(),
            session_uid: uid.clone(),
            at: "E2B".into(),
            session: None,
            rows: Default::default(),
            after_seq: 0,
            events: Vec::new(),
            files: Vec::new(),
        };
        rig.daemon.store.activate("m-refused", 1, &package).unwrap();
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
        rig.daemon.store.begin_run(&row, &uid, None, None).unwrap();
        refused(
            &rig.daemon,
            AgentKind::Claude,
            "Failed to authenticate".into(),
        )
        .await;
        let told = until(&rig.daemon, SignInStep::Expired).await;
        assert_eq!(told.message.as_deref(), Some("Failed to authenticate"));
        refused(&rig.daemon, AgentKind::Claude, "again".into()).await;
        let told = until(&rig.daemon, SignInStep::Expired).await;
        assert_eq!(
            told.message.as_deref(),
            Some("Failed to authenticate"),
            "the second refusal says nothing new"
        );
        let notices = |daemon: &Daemon| {
            daemon.store.read().query_row(
            "SELECT count(*) FROM events WHERE session_uid=?1 AND payload LIKE '%sandbox_sign_in%'", [&uid], |row| row.get::<_, i64>(0)).unwrap()
        };
        assert_eq!(notices(&rig.daemon), 1, "the notice is filed once");
        start(&rig.daemon, AgentKind::Claude, true);
        until(&rig.daemon, SignInStep::Waiting).await;
        refused(&rig.daemon, AgentKind::Claude, "during".into()).await;
        assert_eq!(
            until(&rig.daemon, SignInStep::Waiting).await.step,
            SignInStep::Waiting
        );
    }

    /// **Claude's sign-in is carried and finished (SI1, SI3, Q8).** The link and the wait for a code reach every
    /// subscriber, a late one included; a line that is no code is told so and the prompt keeps waiting; the code goes to the
    /// waiting prompt only, and the account it signed in comes back. A code sent while nothing waits is never delivered.
    /// Must-fail: a refused code (`MARKER`) is the agent's "wasn't accepted" with the marker nowhere in it.
    #[tokio::test]
    async fn a_claude_sign_in_goes_from_its_link_to_the_account_and_never_keeps_the_code() {
        let rig = rig("claude");
        let sign_in = &rig.daemon.sign_in;
        sign_in.submit(Redacted::from("good#early"));
        start(&rig.daemon, AgentKind::Claude, false);
        let waiting = until(&rig.daemon, SignInStep::Waiting).await;
        assert_eq!(
            waiting.link.as_ref().unwrap().expose(),
            "https://claude.ai/oauth/authorize?fixture"
        );
        assert!(waiting.needs_code && waiting.seconds_left.is_none());
        assert!(
            rig.daemon.timer.lock().unwrap().signing(),
            "a sign-in going is a turn waiting on the person"
        );
        assert!(
            !rig.dir.join("credential").exists(),
            "the code sent too early went nowhere"
        );

        sign_in.submit(Redacted::from("nohash"));
        let told = loop {
            let shown = until(&rig.daemon, SignInStep::Waiting).await;
            if shown.message.is_some() {
                break shown;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        };
        assert!(told.message.unwrap().contains("including the #"));

        sign_in.submit(Redacted::from(MARKER));
        let failed = until(&rig.daemon, SignInStep::Failed).await;
        let said = failed.message.unwrap();
        assert!(
            said.contains("wasn't accepted") && !said.contains("MARKER"),
            "{said}"
        );
        assert!(!rig.dir.join("credential").exists());
        assert!(
            !rig.daemon.timer.lock().unwrap().signing(),
            "a finished sign-in waits on no one"
        );

        start(&rig.daemon, AgentKind::Claude, true);
        until(&rig.daemon, SignInStep::Waiting).await;
        sign_in.submit(Redacted::from("good#state"));
        until(&rig.daemon, SignInStep::Checking).await;
        sign_in.submit(Redacted::from("good#second-paste"));
        let done = until(&rig.daemon, SignInStep::SignedIn).await;
        assert_eq!(done.email.as_deref(), Some("approved@example.test"));
        assert!(
            !rig.dir.join("more").exists()
                || std::fs::read_to_string(rig.dir.join("more"))
                    .unwrap()
                    .is_empty(),
            "a code sent while the agent checks one reaches no prompt"
        );
        assert!(done.link.is_none() && done.message.is_none());
    }

    /// **Two devices answering the one sign-in at once give its prompt one code** (PB-9: every device sees the pending
    /// sign-in and any can answer it). Both codes arrive while Claude waits for one: the first goes to its prompt and the
    /// sign-in finishes on it; the other reaches no prompt.
    #[tokio::test]
    async fn two_devices_answering_at_once_give_the_prompt_one_code() {
        let rig = rig("claude");
        start(&rig.daemon, AgentKind::Claude, false);
        until(&rig.daemon, SignInStep::Waiting).await;
        rig.daemon
            .sign_in
            .submit(Redacted::from("good#from-the-mac"));
        rig.daemon
            .sign_in
            .submit(Redacted::from("good#from-the-iphone"));
        let done = until(&rig.daemon, SignInStep::SignedIn).await;
        assert_eq!(done.email.as_deref(), Some("approved@example.test"));
        assert!(
            !rig.dir.join("more").exists()
                || std::fs::read_to_string(rig.dir.join("more"))
                    .unwrap()
                    .is_empty(),
            "the second code reaches no prompt"
        );
    }

    /// **Sign In Again restarts the agent only when the account approved is another (G6, SI4).** A Claude run is
    /// live in the sandbox, signed in as `old@`; a sign-in that ends as `approved@` stops it, one that ends as the
    /// account it was signed in as does not. Must-fail: a restart on every sign-in stops the run of the same account;
    /// one that never restarts leaves Codex on the account it held.
    #[tokio::test]
    async fn a_new_sign_in_restarts_the_running_agent_only_for_another_account() {
        for (before, restarted) in [("old@example.test", true), ("approved@example.test", false)] {
            let rig = rig("restart");
            let uid = rig.daemon.sandbox.get().unwrap().session_uid.clone();
            let (link, mut stops) = tokio::sync::mpsc::unbounded_channel();
            rig.daemon
                .host_link_attached(&uid, crate::state::HostLink::Claude(link))
                .await;
            std::fs::write(rig.dir.join("credential"), format!("{before}\n")).unwrap();
            start(&rig.daemon, AgentKind::Claude, true);
            until(&rig.daemon, SignInStep::Waiting).await;
            rig.daemon.sign_in.submit(Redacted::from("good#state"));
            until(&rig.daemon, SignInStep::SignedIn).await;
            assert_eq!(stops.try_recv().is_ok(), restarted, "signed in as {before}");
        }
    }

    /// **Cancel ends the sign-in and leaves no credential (SI2).** Its process ends and nothing is stored. Must-fail:
    /// a cancel that only changes what is shown leaves `claude auth login` waiting on stdin.
    #[tokio::test]
    async fn cancelling_a_sign_in_ends_its_process_and_leaves_no_credential() {
        let rig = rig("cancel");
        start(&rig.daemon, AgentKind::Claude, true);
        until(&rig.daemon, SignInStep::Waiting).await;
        let pid: i32 = std::fs::read_to_string(rig.dir.join("pid"))
            .unwrap()
            .trim()
            .parse()
            .unwrap();
        rig.daemon.sign_in.cancel();
        until(&rig.daemon, SignInStep::Cancelled).await;
        let gone = tokio::time::timeout(Duration::from_secs(10), async {
            // SAFETY: signal 0 only asks whether the process exists.
            while unsafe { libc::kill(pid, 0) } == 0 {
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
        })
        .await;
        assert!(gone.is_ok(), "the sign-in's process is still running");
        assert!(!rig.dir.join("credential").exists());
        assert!(!rig.daemon.timer.lock().unwrap().signing());
    }

    /// **An agent already signed in says as whom, with no sign-in run (Q8), unless asked again (SI4).** Must-fail: a start
    /// that always logs in runs `auth login` for an agent that is signed in.
    #[tokio::test]
    async fn a_signed_in_agent_reads_back_its_account_without_a_new_sign_in() {
        let rig = rig("readback");
        std::fs::write(rig.dir.join("credential"), "kept@example.test\n").unwrap();
        start(&rig.daemon, AgentKind::Claude, false);
        let done = until(&rig.daemon, SignInStep::SignedIn).await;
        assert_eq!(done.email.as_deref(), Some("kept@example.test"));
        assert!(!runs(&rig.dir).contains("auth login"), "{}", runs(&rig.dir));
    }

    /// **Codex's device code is shown with its time left and finishes by itself (SI1).** Nothing is brought back; the
    /// approval is the person's, on OpenAI's page. Must-fail: a code that expires is the agent's own words, and Try
    /// Again starts a new one.
    #[tokio::test]
    async fn a_codex_device_code_is_shown_with_its_time_and_ends_as_the_agent_says() {
        let rig = rig("codex");
        start(&rig.daemon, AgentKind::Codex, false);
        let waiting = until(&rig.daemon, SignInStep::Waiting).await;
        assert_eq!(
            waiting.link.as_ref().unwrap().expose(),
            "https://auth.openai.com/codex/device"
        );
        assert_eq!(waiting.user_code.as_ref().unwrap().expose(), "ABCD-EFGH");
        assert!(!waiting.needs_code);
        let left = waiting.seconds_left.unwrap();
        assert!((890..=900).contains(&left), "{left}");
        std::fs::write(rig.dir.join("expire"), "").unwrap();
        let failed = until(&rig.daemon, SignInStep::Failed).await;
        assert_eq!(
            failed.message.as_deref(),
            Some("device auth timed out after 15 minutes")
        );
        std::fs::remove_file(rig.dir.join("expire")).unwrap();

        start(&rig.daemon, AgentKind::Codex, true);
        until(&rig.daemon, SignInStep::Waiting).await;
        std::fs::write(rig.dir.join("approve"), "").unwrap();
        let done = until(&rig.daemon, SignInStep::SignedIn).await;
        assert_eq!(done.email.as_deref(), Some("approved@example.test"));
    }

    /// **Cancel on a Codex sign-in asks Codex to cancel it (SI2).** Must-fail: without `account/login/cancel` its
    /// device code stays live.
    #[tokio::test]
    async fn cancelling_a_codex_sign_in_cancels_its_login() {
        let rig = rig("codex-cancel");
        start(&rig.daemon, AgentKind::Codex, true);
        until(&rig.daemon, SignInStep::Waiting).await;
        rig.daemon.sign_in.cancel();
        until(&rig.daemon, SignInStep::Cancelled).await;
        assert!(rig.dir.join("cancelled").exists());
        assert!(!rig.dir.join("credential").exists());
    }
}
