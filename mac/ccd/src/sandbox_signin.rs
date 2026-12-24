//! A sandbox's agent runs on its session's account at home (minor 102): home keeps the login and gives the sandbox only
//! what its agent needs, as the session goes there ([`give`]) and again when a device that reaches both asks.
//!
//! Codex's is its login file with the token that renews it left blank: home alone renews the login, so no copy of it can
//! spend that token. It works for ten days. Claude Code's is the token for a year that the person allowed for sandboxes
//! ([`crate::accounts::sandboxes`]), which it reads from its environment as it starts.

use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use anyhow::{bail, Context, Result};
use protocol::agent::AgentKind;
use protocol::secret::Redacted;
use protocol::ws::{ClientMessage, MoveStage, SandboxSignInState, ServerMessage, SignInStep};
use serde_json::{json, Value};
use tokio::sync::watch;

use crate::accounts::AccountEnv;
use crate::sandbox_link::Link;
use crate::state::Daemon;

const DAY_MS: i64 = 24 * 60 * 60 * 1000;

/// How long the sandbox may take to answer.
const GIVE_WAIT: Duration = Duration::from_secs(30);

/// Where the sign-in of a sandbox's agent stands, as every device is told it.
pub(crate) type SignIn = watch::Sender<Option<SandboxSignInState>>;

/// Renewals of a login go one at a time: each spends the token the last one left.
static RENEWING: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

// ---------------------------------------------------------------------------------------------------------------------
// Home
// ---------------------------------------------------------------------------------------------------------------------

/// Why an account gives a sandbox nothing: the Claude account the person has yet to allow there, or the words.
#[derive(Debug)]
pub(crate) enum Denied {
    Allow(String),
    Signed(String),
}

impl std::error::Error for Denied {}

impl std::fmt::Display for Denied {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Denied::Allow(_) => f.write_str(
                "Claude Code isn’t allowed in sandboxes yet. Allow it in Settings › Accounts.",
            ),
            Denied::Signed(why) => f.write_str(why),
        }
    }
}

fn signed_out(agent: &AgentKind) -> Denied {
    Denied::Signed(format!(
        "{} isn’t signed in on {}.",
        agent.display_name(),
        crate::start_session::this_computer()
    ))
}

/// Write `secret` at `path` whole or not at all, for this user alone.
pub(crate) fn keep(path: &Path, secret: &str) -> std::io::Result<()> {
    let folder = path.parent().expect("a file's folder");
    protocol::fsperm::private_dir(folder)?;
    let mut file = tempfile::NamedTempFile::new_in(folder)?;
    file.write_all(secret.as_bytes())?;
    file.persist(path)?;
    Ok(())
}

/// The account the session `uid`'s agent signs in with: its own while that is still here, else the active one.
pub(crate) fn account_of(daemon: &Daemon, uid: &str, agent: &AgentKind) -> Result<AccountEnv> {
    let account = daemon
        .store
        .switch_destination(uid, agent.as_str())?
        .ok_or_else(|| signed_out(agent))?;
    AccountEnv::for_account(&protocol::root_dir(), &account)?
        .ok_or_else(|| signed_out(agent).into())
}

/// Whether `account` has something to give a sandbox, asked before one is made.
pub(crate) fn ready(agent: &AgentKind, account: &AccountEnv) -> Result<(), Denied> {
    match agent {
        AgentKind::Claude => crate::accounts::sandboxes::token(account.id())
            .map(|_| ())
            .ok_or_else(|| Denied::Allow(account.id().to_string())),
        _ => codex_login(account)
            .map(|_| ())
            .ok_or_else(|| signed_out(agent)),
    }
}

/// The login Codex keeps in `account`'s home, while it can still be renewed.
fn codex_login(account: &AccountEnv) -> Option<Value> {
    protocol::fsperm::private_json(&account.folder().join("auth.json"))
        .ok()
        .filter(|login| {
            login["tokens"]["refresh_token"]
                .as_str()
                .is_some_and(|token| !token.is_empty())
        })
}

/// Whether Codex's `login` is more than a day old, by its own date.
fn stale(login: &Value) -> bool {
    login["last_refresh"]
        .as_str()
        .and_then(protocol::time::unix_ms_from_rfc3339)
        .is_none_or(|at| protocol::time::now_unix_ms() - at > DAY_MS)
}

/// What `account` gives a sandbox. `refused`: the agent there was refused with the last it was given, so a login is
/// renewed whatever its age, and Claude Code's token goes.
async fn credential(
    daemon: &Arc<Daemon>,
    agent: &AgentKind,
    account: &AccountEnv,
    refused: bool,
) -> Result<Redacted> {
    if *agent == AgentKind::Claude {
        if refused {
            crate::accounts::sandboxes::forget(account.id());
            crate::start_session::push_accounts(daemon).await;
        }
        return Ok(crate::accounts::sandboxes::token(account.id())
            .ok_or_else(|| Denied::Allow(account.id().to_string()))?);
    }
    let _one = RENEWING.lock().await;
    let mut login = codex_login(account).ok_or_else(|| signed_out(agent))?;
    if refused || stale(&login) {
        let environment = crate::start_session::phone_environment();
        let configured = daemon.config.agent_bin(agent);
        let codex = crate::start_session::codex_probe(&environment, configured)
            .await
            .map_err(|(_, detail)| Denied::Signed(detail))?;
        crate::accounts::read_facts(&environment, account, &codex.path, None, true).await;
        login = codex_login(account).ok_or_else(|| signed_out(agent))?;
    }
    let tokens = &login["tokens"];
    Ok(json!({
        "auth_mode": login["auth_mode"],
        "OPENAI_API_KEY": null,
        "tokens": {
            "id_token": tokens["id_token"],
            "access_token": tokens["access_token"],
            "refresh_token": "",
            "account_id": tokens["account_id"],
        },
        "last_refresh": login["last_refresh"],
    })
    .to_string()
    .into())
}

/// Give the sandbox on `link` what the session `uid`'s agent signs in with. One it was refused with is replaced once.
pub(crate) async fn give(
    daemon: &Arc<Daemon>,
    link: &mut Link,
    uid: &str,
    move_id: &str,
    agent: &AgentKind,
) -> Result<()> {
    let account = account_of(daemon, uid, agent)?;
    for refused in [false, true] {
        let message = ClientMessage::SandboxCredential {
            move_id: move_id.into(),
            agent: agent.clone(),
            credential: credential(daemon, agent, &account, refused).await?,
        };
        match link.ask(move_id, &message, GIVE_WAIT).await? {
            ServerMessage::MoveState {
                stage: MoveStage::Active,
                ..
            } => {
                crate::log_info!("{uid}: gave its sandbox {}'s sign-in", agent.as_str());
                return Ok(());
            }
            ServerMessage::MoveState {
                stage: MoveStage::Refused,
                ..
            } => {}
            ServerMessage::MoveState {
                reason: Some(why), ..
            } => bail!("{why}"),
            other => bail!("the sandbox did not take the sign-in: {other:?}"),
        }
    }
    bail!(
        "{}’s sign-in could not be renewed on {}.",
        agent.display_name(),
        crate::start_session::this_computer()
    )
}

// ---------------------------------------------------------------------------------------------------------------------
// The sandbox
// ---------------------------------------------------------------------------------------------------------------------

/// Where the sandbox keeps what home gave it for `agent`: Codex's own login file, or Claude Code's token.
fn kept_at(agent: &AgentKind) -> Option<PathBuf> {
    match agent {
        AgentKind::Claude => Some(protocol::root_dir().join("claude-token")),
        AgentKind::Codex => {
            let environment = crate::start_session::phone_environment();
            crate::agent_record::agent_home(agent, None, &environment)
                .map(|home| home.join("auth.json"))
        }
        _ => None,
    }
}

/// Claude Code's token in a sandbox, for its environment. A computer has none.
pub(crate) fn claude_token() -> Option<String> {
    std::fs::read_to_string(protocol::root_dir().join("claude-token")).ok()
}

/// Whose `credential` is, and the token the provider reads from it. Claude Code's token names no account, and one that
/// runs takes no other, so each is its own.
fn account_and_token(agent: &AgentKind, credential: &str) -> (String, String) {
    if *agent == AgentKind::Claude {
        return (credential.into(), credential.into());
    }
    let login: Value = serde_json::from_str(credential).unwrap_or_default();
    let part = |name: &str| login["tokens"][name].as_str().unwrap_or_default().into();
    (part("account_id"), part("access_token"))
}

/// Keep what home gave this sandbox for `agent`. What it holds already changes nothing, and is refused once the agent
/// was refused with it. An agent running on another account, or refused with a sign-in of its own (a sandbox an older app
/// made), is stopped once its turn has ended; the next message starts it on this one.
pub(crate) async fn take(
    daemon: &Arc<Daemon>,
    agent: &AgentKind,
    credential: &Redacted,
) -> Result<MoveStage> {
    let uid = daemon
        .sandbox
        .get()
        .context("Only a sandbox takes a sign-in from home.")?
        .session_uid
        .clone();
    let path = kept_at(agent).context("This agent cannot sign in here.")?;
    let held = std::fs::read_to_string(&path)
        .ok()
        .map(|held| account_and_token(agent, &held));
    let (account, token) = account_and_token(agent, credential.expose());
    let expired = daemon
        .sign_in
        .borrow()
        .as_ref()
        .is_some_and(|state| state.step == SignInStep::Expired);
    if held.as_ref().is_some_and(|(_, last)| *last == token) {
        return Ok(if expired {
            MoveStage::Refused
        } else {
            MoveStage::Active
        });
    }
    keep(&path, credential.expose()).context("The sandbox could not keep the sign-in")?;
    daemon.sign_in.send_replace(Some(SandboxSignInState {
        agent: agent.clone(),
        step: SignInStep::SignedIn,
        due: false,
    }));
    if held.map_or(expired, |(last, _)| last != account) {
        let daemon = Arc::clone(daemon);
        tokio::spawn(async move {
            crate::moves::until_quiet(&daemon, &uid).await;
            daemon.stop_through_link(&uid).await;
        });
    }
    Ok(MoveStage::Active)
}

/// A receiver whose first `changed` is where the sign-in stands now, if anything is to be said, and then each change. A
/// Codex login more than a day old is due: home has a newer one.
pub(crate) fn subscribe(daemon: &Daemon) -> watch::Receiver<Option<SandboxSignInState>> {
    let old = kept_at(&AgentKind::Codex)
        .and_then(|path| protocol::fsperm::private_json(&path).ok())
        .is_some_and(|login| stale(&login));
    daemon.sign_in.send_if_modified(|state| {
        let due = old
            && state
                .as_ref()
                .is_none_or(|state| state.step == SignInStep::SignedIn && !state.due);
        if due {
            *state = Some(SandboxSignInState {
                agent: AgentKind::Codex,
                step: SignInStep::SignedIn,
                due: true,
            });
        }
        due
    });
    let mut seen = daemon.sign_in.subscribe();
    seen.mark_changed();
    seen
}

/// What Claude Code's `assistant` message says when the sign-in it holds was refused (`error: authentication_failed`,
/// read on 2.1.358 against a model server answering 401 and 403): its words. A request that the network or a proxy
/// blocked carries that error too, as `request_forbidden`: the sign-in is still good.
pub(crate) fn claude_refused(message: &Value) -> Option<String> {
    (message["type"] == "assistant"
        && message["error"] == "authentication_failed"
        && message["api_error"] != "request_forbidden")
        .then(|| {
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

/// The sandbox's agent was refused its sign-in (a 401, or its end date): every device is told, and the session says so
/// in its timeline. Said once until home gives a new one.
pub(crate) async fn refused(daemon: &Arc<Daemon>, agent: AgentKind, words: String) {
    let Some(sandbox) = daemon.sandbox.get() else {
        return;
    };
    let expired = Some(SandboxSignInState {
        agent: agent.clone(),
        step: SignInStep::Expired,
        due: false,
    });
    let told = daemon.sign_in.send_if_modified(|state| {
        let new = *state != expired;
        *state = expired.clone();
        new
    });
    if !told {
        return;
    }
    crate::log_info!("sandbox sign-in of {} was refused", agent.as_str());
    use protocol::event::{EventKind, PendingEvent, SessionKey, Source};
    let uid = &sandbox.session_uid;
    if let Ok(Some(row)) = daemon.db.get_session(uid.clone()).await {
        let event = PendingEvent::new(
            &SessionKey::new(uid, &row.session_id),
            EventKind::Notification,
            json!({"notification_type": "sandbox_sign_in", "message": words}),
            Source::Daemon,
        );
        if let Err(err) = daemon.ingest(event).await {
            crate::log_error!("could not record the sandbox sign-in notice: {err:#}");
        }
    }
}

/// Test: `agent`'s active account at the home whose store is `store`, signed in and allowed in sandboxes. Its folder.
#[cfg(test)]
pub(crate) fn signed_in(store: &crate::store::Store, agent: &AgentKind) -> PathBuf {
    let account = store.fixture_account(agent.as_str());
    let home = AccountEnv::for_account(&protocol::root_dir(), &account)
        .unwrap()
        .unwrap();
    if *agent == AgentKind::Claude {
        crate::accounts::sandboxes::keep(&account.id, "sk-ant-oat01-fixture").unwrap();
    } else {
        let login = json!({"auth_mode": "chatgpt", "last_refresh": protocol::time::now_rfc3339(), "tokens": {
            "id_token": "fixture-id", "access_token": "fixture-access", "refresh_token": "fixture-refresh",
            "account_id": "fixture-account"}});
        std::fs::write(home.folder().join("auth.json"), login.to_string()).unwrap();
    }
    home.folder().to_path_buf()
}

#[cfg(test)]
mod tests {
    use super::*;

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
        let with = |api_error: &str| {
            let mut message = claude.clone();
            message["api_error"] = json!(api_error);
            message
        };
        assert!(claude_refused(&with("token_revoked")).is_some());
        assert!(
            claude_refused(&with("request_forbidden")).is_none(),
            "a blocked request says nothing of the token"
        );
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
}
