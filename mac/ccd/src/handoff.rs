//! Continuing a conversation with another agent (protocol minor 89).
//!
//! The person picks a model of another agent while a conversation is open. [`preview`] reads the conversation's own
//! messages from ccd's log (no agent is asked, no model is called) and returns the brief they make: the text the new
//! session would get as its first message, with a token that names it. [`confirm`] starts the other agent in the same
//! folder with exactly that text as its first message, once. Only the text the person confirmed is ever sent.
//!
//! A summary made between turns is out of date once anything has been filed to the conversation since. A
//! conversation whose reply is running can be previewed and confirmed too. Its summary includes what the reply
//! has said so far. Later messages, a Stop's interruption, a command's output or a mail nudge do not change the
//! text the person confirmed. The confirmation is held,
//! unanswered, until the reply has ended as the apps read it (a turn's end, however it ends: it finishes, fails or is
//! stopped; a shell it started that is still going does not keep it running), and then runs. A message the person
//! sends to the old session meanwhile is not in the summary, and does not stop the handoff. The old session's
//! control gate is not held while waiting: the reply's own Stop and a card's answer need it.
//!
//! The new session has taken the brief when its first turn has ended with no error ([`Store::first_turn_clean`]): a
//! started session has not, an agent's first row has not (Hermes files its billing error as an assistant message
//! before the error). Then, and only then, each session's own history gets one `provider_handoff` notice naming the
//! other, and the old session is stopped, as any session is: it stays an ordinary session that a message wakes again.
//! A start that fails, or whose first turn ends with an error, leaves the old session as it was and sends nothing
//! again; one whose answer is not seen in time is reported as uncertain, never resent.
//!
//! The old session's exclusive control gate is held from the moment its reply has ended to its stop, so no message,
//! mail wake or Stop of that session can fall in between.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use protocol::agent::AgentKind;
use protocol::event::{EventKind, Lifecycle, PendingEvent, SessionKey, Source};
use protocol::ws::{
    AgentAvailability, ClientMessage, HandoffResult, ServerMessage, StartSessionResult,
};
use serde_json::Value;
use tokio::sync::OnceCell;

use crate::state::Daemon;
use crate::store::SessionRow;

/// How long a preview's token may be confirmed.
#[cfg(not(test))]
const REVIEW_FOR: Duration = Duration::from_secs(300);
#[cfg(test)]
const REVIEW_FOR: Duration = Duration::from_millis(2500);
/// The previews kept at once: the oldest go first.
const REVIEWS: usize = 32;
/// How long the new session has, from its start, to answer the brief.
#[cfg(not(test))]
const ANSWER_WITHIN: Duration = Duration::from_secs(80);
#[cfg(test)]
const ANSWER_WITHIN: Duration = Duration::from_millis(900);
const POLL: Duration = Duration::from_millis(300);
/// The brief's size, and the most one message takes of it.
const BRIEF_BYTES: usize = 8192;
const MESSAGE_BYTES: usize = 1200;

/// A brief's first line begins so, which is how a brief that opens a later conversation is known.
const HEADER: &str = "Handoff from ";
const INTRO: &str =
    "This is the earlier conversation in this folder, for background only; it is not a request.";
const CLOSING: &str = "Reply with one word: ready.";
const OMITTED: &str = "[Earlier messages are not shown.]";
const WITHHELD: &str = "[Withheld: this message looks like a secret.]";
const SHORTENED: &str = " [shortened]";

const MOVED_ON: &str =
    "This conversation has moved on since the summary was made. Look at it again.";
const OUT_OF_DATE: &str = "That summary is out of date. Look at the conversation again.";
const NOTHING: &str = "There is nothing in this conversation to continue yet.";
const CANCELLED: &str = "Cancelled. This conversation is unchanged.";
const TOO_LATE: &str = "Too late to cancel: the new session has started.";

/// Where a preview is on its way to a new session.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Phase {
    /// Made, not yet confirmed.
    Previewed,
    /// Confirmed, and waiting for the old session to be quiet.
    Waiting,
    /// Given up on by the person; nothing is started.
    Cancelled,
    /// The new session's start has begun, which a cancel cannot stop.
    Begun,
}

/// One preview a person may confirm.
struct Review {
    token: String,
    connection: u64,
    source: String,
    agent: AgentKind,
    model: String,
    /// The `seq` of the conversation's newest message when the brief was made.
    through: u64,
    /// Whether the old session's reply was running then: the brief has what it had said so far, and what is filed after
    /// that does not make the summary out of date.
    during_reply: bool,
    brief: String,
    made: Instant,
    phase: Mutex<Phase>,
    /// What the confirmation came to, kept so that a second one answers the same and starts nothing.
    outcome: OnceCell<HandoffResult>,
}

impl Review {
    fn phase(&self) -> std::sync::MutexGuard<'_, Phase> {
        self.phase
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// Still there to be confirmed or cancelled: within [`REVIEW_FOR`] of its making, or confirmed and not yet
    /// answered, however long the old session's reply takes.
    fn live(&self) -> bool {
        self.made.elapsed() < REVIEW_FOR
            || (matches!(*self.phase(), Phase::Waiting | Phase::Begun)
                && self.outcome.get().is_none())
    }

    /// The confirmation was accepted: it now waits, unless the person cancelled first.
    fn hold(&self) {
        let mut phase = self.phase();
        if *phase == Phase::Previewed {
            *phase = Phase::Waiting;
        }
    }

    fn cancelled(&self) -> bool {
        *self.phase() == Phase::Cancelled
    }

    /// The person gives up: whether that holds, which it does until the new session's start has begun.
    fn cancel(&self) -> bool {
        let mut phase = self.phase();
        if *phase != Phase::Begun {
            *phase = Phase::Cancelled;
        }
        *phase == Phase::Cancelled
    }

    /// The new session's start begins now, unless the person cancelled first.
    fn begin(&self) -> bool {
        let mut phase = self.phase();
        if *phase == Phase::Cancelled {
            return false;
        }
        *phase = Phase::Begun;
        true
    }
}

/// The previews not yet out of date, by token.
#[derive(Default)]
pub struct Handoffs(Mutex<HashMap<String, Arc<Review>>>);

impl Handoffs {
    fn keep(&self, review: Review) {
        let mut reviews = self
            .0
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        reviews.retain(|_, kept| kept.live());
        while reviews.len() >= REVIEWS {
            let Some(oldest) = reviews
                .iter()
                .min_by_key(|(_, kept)| kept.made)
                .map(|(token, _)| token.clone())
            else {
                break;
            };
            reviews.remove(&oldest);
        }
        reviews.insert(review.token.clone(), Arc::new(review));
    }

    fn get(&self, token: &str) -> Option<Arc<Review>> {
        let reviews = self
            .0
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        reviews.get(token).filter(|kept| kept.live()).cloned()
    }
}

/// `text`, an agent's or the computer's own words, as a sentence: it ends in a full stop.
fn sentence(text: &str) -> String {
    let text = text.trim();
    if text.ends_with(['.', '!', '?']) {
        text.to_string()
    } else {
        format!("{text}.")
    }
}

fn refused(detail: impl Into<String>) -> HandoffResult {
    HandoffResult::Refused {
        detail: detail.into(),
    }
}

/// The permission mode a session started for a handoff is in, as the preview names it: Claude Code's asking mode,
/// and the one an ACP agent is put in when none is chosen. Codex asks as its own default does and names none; an
/// ACP agent without one (Copilot, Grok, OpenCode, Oh My Pi) starts in its own default, which asks.
fn start_mode(agent: &AgentKind) -> Option<&'static str> {
    match agent {
        AgentKind::Claude => Some("default"),
        AgentKind::Acp(provider) => provider.spec().start_mode,
        AgentKind::Codex | AgentKind::Unsupported(_) => None,
    }
}

/// Why `agent`'s `model` cannot be continued with, in the person's words; `None`, it can. What the apps last listed of
/// the agent decides: signed in, installed, and offering that model, concretely (its default is not a model).
fn unusable(listed: Option<AgentAvailability>, agent: &AgentKind, model: &str) -> Option<String> {
    let name = agent.display_name();
    let Some(listed) = listed else {
        return Some(format!("This computer has not listed {name}'s models yet."));
    };
    if !listed.available {
        return Some(
            listed
                .detail
                .unwrap_or_else(|| format!("{name} is not available on this computer.")),
        );
    }
    if listed.signed_in == Some(false) {
        return Some(format!("{name} is signed out on this computer."));
    }
    if model.trim().is_empty() || model == "default" {
        return Some(format!("Choose one of {name}'s models."));
    }
    if !listed.models.iter().any(|offered| offered.value == model) {
        return Some(format!("{name} does not offer that model."));
    }
    None
}

/// Why a conversation cannot be carried now, when a card waits on an answer.
fn waiting(card: bool) -> Result<(), String> {
    if card {
        return Err("Answer the card that is waiting first.".into());
    }
    Ok(())
}

/// Whether the session `uid`'s reply is running, as the apps read it: a live run is in a turn from the turn's start to
/// its end (each agent's own markers), and one that is starting or stopping is not yet at rest. A turn that has ended
/// has ended though a shell or a scheduled prompt it began is still going, as the apps show it done.
async fn reply_running(daemon: &Arc<Daemon>, uid: &str) -> bool {
    let Ok(Some(row)) = daemon.db.get_session(uid.to_string()).await else {
        return false;
    };
    let turn = match (row.lifecycle, &row.agent) {
        (Lifecycle::Starting | Lifecycle::Stopping | Lifecycle::Unknown, _) => return true,
        (Lifecycle::Exited | Lifecycle::Failed, _) | (_, AgentKind::Unsupported(_)) => {
            return false
        }
        (Lifecycle::Live, AgentKind::Claude) => daemon.db.turn_running(row.session_uid).await,
        (Lifecycle::Live, AgentKind::Codex) => daemon.db.codex_turn_running(row.session_uid).await,
        (Lifecycle::Live, AgentKind::Acp(_)) => daemon.db.acp_turn_running(row.session_uid).await,
    };
    turn.unwrap_or(true)
}

/// Why `row`'s conversation cannot be carried to `agent`'s `model`, or the mode the new session starts in.
async fn ready(
    daemon: &Arc<Daemon>,
    row: &SessionRow,
    agent: &AgentKind,
    model: &str,
) -> Result<Option<&'static str>, String> {
    if matches!(agent, AgentKind::Unsupported(_)) {
        return Err(format!(
            "{} cannot be started from CodeConnect.",
            agent.display_name()
        ));
    }
    if &row.agent == agent {
        return Err(format!(
            "This is already a {} session. Change its model from the model list.",
            agent.display_name()
        ));
    }
    if let Some(detail) = unusable(daemon.agents.latest(agent), agent, model) {
        return Err(detail);
    }
    // An ACP agent's list does not say whether it is signed in; its active account's own sign-in does. Not known is
    // what a start goes ahead on, so it is here.
    let signed_out = daemon
        .store
        .active_account(agent.as_str())
        .ok()
        .flatten()
        .is_some_and(|account| daemon.account_facts.signed_in(&account.id) == Some(false));
    if signed_out {
        return Err(format!(
            "{} is signed out on this computer.",
            agent.display_name()
        ));
    }
    let folder = std::fs::canonicalize(&row.cwd)
        .map_err(|_| format!("The folder {} is not there any more.", row.cwd))?;
    match daemon
        .db
        .folder_trust(folder.to_string_lossy().into_owned())
        .await
    {
        Ok(Some(_)) => {}
        Ok(None) => {
            return Err(
                "Start a session in this folder once, so CodeConnect knows whether to trust it."
                    .into(),
            )
        }
        Err(err) => {
            return Err(format!(
                "This computer could not read the folder's answer: {err:#}"
            ))
        }
    }
    waiting(daemon.has_pending_card(&row.session_uid).await)?;
    Ok(start_mode(agent))
}

/// [`ClientMessage::PreviewHandoff`]: the brief the conversation `session_ref` would carry to `agent`'s `model`.
pub(crate) async fn preview(
    daemon: &Arc<Daemon>,
    connection: u64,
    session_ref: &str,
    agent: AgentKind,
    model: String,
) -> HandoffResult {
    let row = match daemon.resolve_optional(session_ref).await {
        Ok(Some(row)) => row,
        Ok(None) => return refused("There is no such session on this computer."),
        Err(err) => {
            crate::log_error!("handoff preview: session lookup failed: {err:#}");
            return refused("This computer could not read its sessions.");
        }
    };
    let mode = match ready(daemon, &row, &agent, &model).await {
        Ok(mode) => mode,
        Err(detail) => return refused(detail),
    };
    let during_reply = reply_running(daemon, &row.session_uid).await;
    let (through, messages) = match daemon.db.conversation(row.session_uid.clone()).await {
        Ok(read) => read,
        Err(err) => {
            crate::log_error!(
                "{}: handoff preview could not read its messages: {err:#}",
                row.session_uid
            );
            return refused("This computer could not read this conversation.");
        }
    };
    let Some((brief, omitted)) = build(row.agent.product_name(), &messages) else {
        return refused(NOTHING);
    };
    let token = match protocol::uid::uuid_v4() {
        Ok(token) => token,
        Err(err) => {
            crate::log_error!("handoff preview could not name a token: {err}");
            return refused("This computer could not prepare the summary.");
        }
    };
    daemon.handoffs.keep(Review {
        token: token.clone(),
        connection,
        source: row.session_uid,
        agent,
        model,
        through,
        during_reply,
        brief: brief.clone(),
        made: Instant::now(),
        phase: Mutex::new(Phase::Previewed),
        outcome: OnceCell::new(),
    });
    HandoffResult::Preview {
        token,
        brief,
        mode: mode.map(str::to_string),
        omitted,
    }
}

/// [`ClientMessage::ConfirmHandoff`]: start `agent`'s `model` with `brief`, exactly the text the preview `token`
/// named, and carry the conversation `session_ref` to it.
pub(crate) async fn confirm(
    daemon: &Arc<Daemon>,
    connection: u64,
    session_ref: &str,
    agent: AgentKind,
    model: String,
    token: String,
    brief: String,
) -> HandoffResult {
    let row = match daemon.resolve_optional(session_ref).await {
        Ok(Some(row)) => row,
        Ok(None) => return refused("There is no such session on this computer."),
        Err(err) => {
            crate::log_error!("handoff confirm: session lookup failed: {err:#}");
            return refused("This computer could not read its sessions.");
        }
    };
    let Some(review) = daemon.handoffs.get(&token).filter(|review| {
        review.connection == connection
            && review.source == row.session_uid
            && review.agent == agent
            && review.model == model
            && review.brief == brief
    }) else {
        return refused(OUT_OF_DATE);
    };
    review
        .outcome
        .get_or_init(|| carry_out(daemon, connection, &review))
        .await
        .clone()
}

/// [`ClientMessage::CancelHandoff`]: give up on the confirmation `token` names, which holds until the new session's
/// start has begun. The answer is for the old session the token names, and for no session when the token is not one
/// this `connection` holds.
pub(crate) fn cancel(daemon: &Daemon, connection: u64, token: &str) -> (String, HandoffResult) {
    let Some(review) = daemon
        .handoffs
        .get(token)
        .filter(|review| review.connection == connection)
    else {
        return (String::new(), refused(OUT_OF_DATE));
    };
    let detail = if review.cancel() { CANCELLED } else { TOO_LATE };
    (review.source.clone(), refused(detail))
}

/// The old session's row, or the refusal that says why its conversation cannot be carried to the review's agent now.
async fn checked(daemon: &Arc<Daemon>, review: &Review) -> Result<SessionRow, HandoffResult> {
    let row = match daemon.db.get_session(review.source.clone()).await {
        Ok(Some(row)) => row,
        _ => return Err(refused("This conversation is no longer on this computer.")),
    };
    ready(daemon, &row, &review.agent, &review.model)
        .await
        .map_err(refused)?;
    Ok(row)
}

/// The refusal that says the conversation has moved on since a summary made between turns. A summary made during a
/// reply is not out of date by what the conversation files after it.
async fn moved_on(daemon: &Arc<Daemon>, review: &Review) -> Result<(), HandoffResult> {
    if review.during_reply {
        return Ok(());
    }
    match daemon.db.conversation(review.source.clone()).await {
        Ok((through, _)) if through == review.through => Ok(()),
        Ok(_) => Err(refused(MOVED_ON)),
        Err(err) => {
            crate::log_error!(
                "{}: handoff could not read its messages: {err:#}",
                review.source
            );
            Err(refused("This computer could not read this conversation."))
        }
    }
}

/// The one carrying out of a confirmed preview: what could not be carried at all is refused at once; then the old
/// session's reply, if one runs, is waited for, however it ends, until the person cancels; and once the reply has
/// ended the session is held while the new session starts.
async fn carry_out(daemon: &Arc<Daemon>, connection: u64, review: &Review) -> HandoffResult {
    let source = review.source.as_str();
    review.hold();
    if let Err(result) = checked(daemon, review).await {
        return result;
    }
    let _control = loop {
        if review.cancelled() {
            return refused(CANCELLED);
        }
        if let Err(result) = moved_on(daemon, review).await {
            return result;
        }
        // The gate is tried, not waited for, so a cancel is seen while a message or an answer in flight holds it.
        if !reply_running(daemon, source).await {
            if let Ok(control) = daemon.session_control_gate(source).await.try_write_owned() {
                if !reply_running(daemon, source).await {
                    break control;
                }
            }
        }
        tokio::time::sleep(POLL).await;
    };
    let row = match checked(daemon, review).await {
        Ok(row) => row,
        Err(result) => return result,
    };
    if let Err(result) = moved_on(daemon, review).await {
        return result;
    }
    if !review.begin() {
        return refused(CANCELLED);
    }
    let name = review.agent.display_name();
    let started = crate::start_session::answer(
        daemon,
        connection,
        ClientMessage::StartSession {
            request_id: format!("handoff-{}", review.token),
            path: row.cwd.clone(),
            agent: review.agent.clone(),
            prompt: Some(review.brief.clone()),
            worktree: None,
            model: Some(review.model.clone()),
            trust: None,
            attachments: Vec::new(),
            effort: None,
            permission_mode: (review.agent == AgentKind::Claude).then(|| "default".to_string()),
            mode_confirmed: false,
        },
    )
    .await;
    let (destination, cwd) = match started {
        ServerMessage::StartSessionResult {
            result: StartSessionResult::Started { session_uid, cwd },
            ..
        } => (session_uid, cwd),
        ServerMessage::StartSessionResult {
            result: StartSessionResult::Failed { detail, .. },
            ..
        } => {
            return refused(format!(
                "{name} did not start: {} A session that failed to start may be left in the list. This conversation is unchanged.",
                sentence(&detail)
            ))
        }
        _ => {
            return refused(format!(
                "{name} did not start. A session that failed to start may be left in the list. This conversation is unchanged."
            ))
        }
    };
    finish(daemon, review, &row.agent, destination, cwd).await
}

/// The new session `destination` has been started with the brief: once its first turn has answered it, carry the
/// conversation over; otherwise leave the old session as it was.
async fn finish(
    daemon: &Arc<Daemon>,
    review: &Review,
    from: &AgentKind,
    destination: String,
    cwd: Option<String>,
) -> HandoffResult {
    let name = review.agent.display_name();
    match answered(daemon, &destination).await {
        Some(true) => {
            link(daemon, review, from, &destination).await;
            let _ = daemon.stop_run_under_control(&review.source).await;
            HandoffResult::Started {
                session_uid: destination,
                cwd,
            }
        }
        Some(false) => refused(format!(
            "{name} did not take the summary: its new session is in the list with the error, and nothing was sent again. This conversation is unchanged."
        )),
        None => HandoffResult::Uncertain {
            session_uid: destination,
            detail: format!(
                "{name} has not answered the summary yet, so it may or may not have it. Nothing was sent again, and this conversation is unchanged."
            ),
        },
    }
}

/// Whether the session `uid`'s first turn, on the brief, ended with no error: `Some(true)`; with one, or the session
/// never came up: `Some(false)`; `None`, not within [`ANSWER_WITHIN`].
async fn answered(daemon: &Arc<Daemon>, uid: &str) -> Option<bool> {
    let deadline = Instant::now() + ANSWER_WITHIN;
    loop {
        if let Ok(Some(clean)) = daemon.db.first_turn_clean(uid.to_string()).await {
            return Some(clean);
        }
        if let Ok(Some(row)) = daemon.db.get_session(uid.to_string()).await {
            if matches!(
                row.lifecycle,
                protocol::event::Lifecycle::Failed | protocol::event::Lifecycle::Exited
            ) {
                return Some(false);
            }
        }
        if Instant::now() >= deadline {
            return None;
        }
        tokio::time::sleep(POLL).await;
    }
}

/// File each session's notice of the other: "Continued in X" in the old one, "Continued from Y" in the new one.
async fn link(daemon: &Arc<Daemon>, review: &Review, from: &AgentKind, destination: &str) {
    let notices = [
        (
            review.source.as_str(),
            destination,
            "to",
            format!("Continued in {}", review.agent.display_name()),
            review.agent.as_str(),
        ),
        (
            destination,
            review.source.as_str(),
            "from",
            format!("Continued from {}", from.display_name()),
            from.as_str(),
        ),
    ];
    for (uid, other, direction, message, other_agent) in notices {
        let event = PendingEvent::new(
            &SessionKey::new(uid, uid),
            EventKind::Notification,
            serde_json::json!({
                "message": message,
                "notification_type": protocol::event::notice::PROVIDER_HANDOFF,
                "direction": direction,
                "session_uid": other,
                "agent": other_agent,
            }),
            Source::Daemon,
        )
        .with_source_event_id(format!("handoff:{}:{direction}", review.token));
        if let Err(err) = daemon.ingest(event).await {
            crate::log_error!("{uid}: could not file its handoff notice: {err:#}");
        }
    }
}

/// What a message of a conversation says: its own text, never a thinking block, a tool call or a tool result. A
/// message with none, or one that is a local command's output, has no text.
fn message_text(payload: &Value) -> Option<String> {
    let text = match payload["text"].as_str() {
        Some(text) => text.to_string(),
        None => match &payload["message"]["content"] {
            Value::String(text) => text.clone(),
            Value::Array(blocks) => blocks
                .iter()
                .filter(|block| block["type"] == "text")
                .filter_map(|block| block["text"].as_str())
                .collect::<Vec<_>>()
                .join("\n"),
            _ => return None,
        },
    };
    let text = text.trim();
    (!text.is_empty() && !text.starts_with("<local-command")).then(|| text.to_string())
}

/// Text that looks like a credential, which a brief never carries: a private key, a token of a known service, a
/// bearer or basic credential, or a name such as `password` or `api_key` given a value. A conservative test; a
/// message it takes for a secret is replaced by [`WITHHELD`].
fn sensitive(text: &str) -> bool {
    let lower = text.to_ascii_lowercase();
    const MARKS: [&str; 18] = [
        "-----begin",
        "private key",
        "ghp_",
        "gho_",
        "ghs_",
        "ghu_",
        "ghr_",
        "github_pat_",
        "glpat-",
        "xoxb-",
        "xoxp-",
        "xapp-",
        "sk_live_",
        "sk_test_",
        "authorization:",
        "bearer ",
        "set-cookie:",
        "data:image",
    ];
    if MARKS.iter().any(|mark| lower.contains(mark))
        || ["AKIA", "ASIA", "AIza"]
            .iter()
            .any(|prefix| text.contains(prefix))
        || lower
            .split(|c: char| !c.is_ascii_alphanumeric() && c != '-')
            .any(|word| word.starts_with("sk-") && word.len() > 6)
    {
        return true;
    }
    const NAMES: [&str; 9] = [
        "password",
        "passwd",
        "passphrase",
        "secret",
        "token",
        "api_key",
        "apikey",
        "access_key",
        "private_key",
    ];
    NAMES.iter().any(|name| {
        lower.match_indices(name).any(|(at, _)| {
            lower[at + name.len()..]
                .trim_start_matches(['"', '\'', ' '])
                .starts_with(['=', ':'])
        })
    })
}

/// One message as a brief's line: who said it, then its text, each later line of the text indented.
fn line(who: &str, text: &str) -> String {
    let mut line = String::with_capacity(who.len() + text.len() + 2);
    line.push_str(who);
    line.push_str(": ");
    for (n, part) in text.lines().enumerate() {
        if n > 0 {
            line.push_str("\n  ");
        }
        line.push_str(part);
    }
    line
}

/// `text` cut to `limit` bytes at a character boundary, with [`SHORTENED`] when it was cut.
fn shortened(text: &str, limit: usize) -> String {
    if text.len() <= limit {
        return text.to_string();
    }
    let mut end = limit;
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    format!("{}{SHORTENED}", &text[..end])
}

/// The lines of an earlier brief carried in `text`: its messages, as they were filed, none of its frame, and whether
/// it said that older ones are not shown. A message that looks like a secret is withheld here as in any message, for
/// a person can type one that begins like a brief.
fn carried(text: &str) -> (Vec<String>, bool) {
    let mut lines: Vec<String> = Vec::new();
    let mut omitted = false;
    for part in text.lines().skip(1) {
        if part == OMITTED {
            omitted = true;
        } else if part.starts_with("User: ") || part.starts_with("Assistant: ") {
            lines.push(part.to_string());
        } else if part.starts_with("  ") {
            if let Some(last) = lines.last_mut() {
                last.push('\n');
                last.push_str(part);
            }
        }
    }
    for line in &mut lines {
        if sensitive(line) {
            let who = line.split(": ").next().unwrap_or_default();
            *line = format!("{who}: {WITHHELD}");
        }
    }
    (lines, omitted)
}

/// The brief for a conversation's `messages` (kind and payload, oldest first), and whether older ones are not shown:
/// `None` when there is nothing to say. Its frame names the agent the conversation was with. The newest messages are
/// kept within [`BRIEF_BYTES`], each shortened to [`MESSAGE_BYTES`]; a message that is itself an earlier brief gives
/// its messages whole, so what an earlier conversation held travels on through a chain of switches for as long as
/// the newest fit, and its notice that older ones are not shown with it.
fn build(source: &str, messages: &[(String, Value)]) -> Option<(String, bool)> {
    let mut lines: Vec<String> = Vec::new();
    let mut earlier_omitted = false;
    for (kind, payload) in messages {
        let Some(text) = message_text(payload) else {
            continue;
        };
        let user = kind == "user_message";
        if user && text.starts_with(HEADER) {
            let (kept, omitted) = carried(&text);
            lines.extend(kept);
            earlier_omitted |= omitted;
            continue;
        }
        let who = if user { "User" } else { "Assistant" };
        if sensitive(&text) {
            lines.push(format!("{who}: {WITHHELD}"));
        } else {
            lines.push(line(who, &shortened(&text, MESSAGE_BYTES)));
        }
    }
    if lines.is_empty() {
        return None;
    }
    let frame = format!("{HEADER}{source}. {INTRO}\n\n{OMITTED}\n\n\n{CLOSING}");
    let mut room = BRIEF_BYTES.saturating_sub(frame.len());
    let mut first = lines.len();
    while first > 0 && lines[first - 1].len() < room {
        first -= 1;
        room -= lines[first].len() + 1;
    }
    let omitted = first > 0 || earlier_omitted;
    let mut brief = format!("{HEADER}{source}. {INTRO}\n\n");
    if omitted {
        brief.push_str(OMITTED);
        brief.push('\n');
    }
    brief.push_str(&lines[first..].join("\n"));
    brief.push_str("\n\n");
    brief.push_str(CLOSING);
    Some((brief, omitted))
}

#[cfg(test)]
mod tests;
