//! **Sessions that start sessions** (Release 3): the ask a Claude Code or Codex run's `sessions_start` call raises
//! inside the call, its answer, and what Start does.
//!
//! The ask is a card on the asking run, filed and listed as its other cards are, which no agent holds: ccd answers
//! it. Start commits the asking run's work with the Changes panel's own Commit, branches every started session from
//! that commit in a worktree of its own, copies the files `.worktreeinclude` names, and starts each with its brief as
//! its first message. Keep in This Session, or the person's own words, start nothing. The ask closes when its call
//! does or the asking run's turn ends, and the call is told what became of it; one a stopped daemon left open closes
//! when the next one starts.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use protocol::event::{EventKind, PendingEvent, SessionKey, Source};
use protocol::ipc::SessionToStart;
use protocol::ws::{
    AnswerDecision, AnswerResult, AnsweredOn, ApprovalCard, MoveDirection, MoveStage, ResolvedBy,
    ServerMessage, StartRow, StartedChild,
};
use serde_json::json;
use tokio::sync::{mpsc::UnboundedSender, oneshot};

use crate::state::Daemon;

/// The card's tool name, which the apps draw the ask by.
pub(crate) const TOOL: &str = "sessions_start";

/// What the call is told when its ask closes because the turn or the session that asked ended first.
pub(crate) const TURN_ENDED: &str =
    "The turn ended before the person answered; nothing was started.";

/// What an ask says it closed with when the daemon that held it stopped first.
const RESTARTED: &str = "CodeConnect restarted before the person answered; nothing was started.";

/// How long one git read for the ask may take.
const GIT_TIMEOUT: Duration = Duration::from_secs(10);

/// A branch name's longest, as Start's New worktree takes one.
const BRANCH_BYTES: usize = 64;

/// The places a row may name, and how a move names each provider.
const PLACES: [(&str, &str); 3] = [("e2b", "E2B"), ("daytona", "Daytona"), ("vercel", "Vercel")];

/// What a call that cannot start a row in a sandbox says of its place.
const PLACE_REFUSED: &str =
    "A session's place is e2b, daytona or vercel, and its size an object of that provider's own terms; nothing was \
     started.";

/// What the call is told of a child whose sandbox the device that answered the ask did not make.
const OFFLINE: &str = "The device that started it went offline";

/// A sandbox row's answer: none when it is made, the provider's words when it was not.
type RowAnswer = oneshot::Sender<Option<String>>;

/// The device that answered a `sessions_start` ask, and the rows of its sandboxes it has yet to answer
/// ([`launch`]), by the ask's request id.
#[derive(Default)]
pub(crate) struct Devices {
    /// The connection each Start answer came on, until its ask is launched.
    answered_on: Mutex<HashMap<String, UnboundedSender<ServerMessage>>>,
    rows: Mutex<HashMap<(String, u32), RowAnswer>>,
}

impl Devices {
    /// The Start answer for `request_id` is coming on the connection `replies` belongs to.
    pub(crate) fn answering(&self, request_id: &str, replies: UnboundedSender<ServerMessage>) {
        self.answered_on
            .lock()
            .expect("device registry")
            .insert(request_id.to_string(), replies);
    }

    fn take(&self, request_id: &str) -> Option<UnboundedSender<ServerMessage>> {
        self.answered_on
            .lock()
            .expect("device registry")
            .remove(request_id)
    }

    /// Wait for the answer to the row `index` of `request_id`.
    fn expect(&self, request_id: &str, index: u32) -> oneshot::Receiver<Option<String>> {
        let (answer, waiting) = oneshot::channel();
        self.rows
            .lock()
            .expect("device registry")
            .insert((request_id.to_string(), index), answer);
        waiting
    }

    fn forget(&self, request_id: &str) {
        self.rows
            .lock()
            .expect("device registry")
            .retain(|(id, _), _| id != request_id);
    }

    /// A device's answer for a row: whether one waits for it.
    pub(crate) fn answer(&self, request_id: &str, index: u32, reason: Option<String>) -> bool {
        self.rows
            .lock()
            .expect("device registry")
            .remove(&(request_id.to_string(), index))
            .is_some_and(|waiting| waiting.send(reason).is_ok())
    }
}

/// The provider name a row's `place` stands for, when it names one.
fn provider_name(place: &str) -> Option<&'static str> {
    PLACES
        .iter()
        .find(|(id, _)| *id == place)
        .map(|(_, name)| *name)
}

/// Whether a row's place and size are ones a sandbox can be made from.
fn place_is_sound(place: Option<&str>, size: Option<&serde_json::Value>) -> bool {
    place.is_none_or(|place| provider_name(place).is_some())
        && size.is_none_or(serde_json::Value::is_object)
}

/// An open ask: the card's hash and rows, the branch the asking run is on, and where its call waits.
pub(crate) struct StartAsk {
    payload_hash: String,
    rows: Vec<StartRow>,
    branch: String,
    trail_commits: bool,
    reply: oneshot::Sender<(String, bool)>,
}

/// Ask the person to start `sessions` for the run `from_uid`, wait for their answer or for `closed` (the call's
/// connection), and say what became of it: the text the agent reads, and whether nothing started.
pub(crate) async fn start_sessions(
    daemon: &Arc<Daemon>,
    from_uid: &str,
    sessions: Vec<SessionToStart>,
    closed: impl std::future::Future<Output = ()>,
) -> (String, bool) {
    let refused = |text: &str| (text.to_string(), true);
    if !daemon.offers_starts(from_uid) {
        return refused("A session in a sandbox cannot start sessions; nothing was started.");
    }
    if !sessions
        .iter()
        .all(|session| place_is_sound(session.place.as_deref(), session.size.as_ref()))
    {
        return refused(PLACE_REFUSED);
    }
    let row = match daemon.db.get_session(from_uid.to_string()).await {
        Ok(Some(row)) => row,
        _ => return refused("This session is not one CodeConnect knows, so nothing was started."),
    };
    let git_bin = daemon.config.git_bin.as_deref();
    let Some(branch) = crate::git::branch(&row.cwd, git_bin, GIT_TIMEOUT).await else {
        return refused(
            "This session's folder has no branch checked out, so no session can branch from its work. Nothing \
             was started.",
        );
    };
    let facts = daemon
        .db
        .session_facts(from_uid.to_string())
        .await
        .unwrap_or_default();
    let fact = |fact: Option<protocol::event::Fact>| fact.map(|fact| fact.value);
    // A Claude run's model as its menu names it, never claude's receipt of it (`sonnet (claude-sonnet-5-5)`).
    let model = match row.agent {
        protocol::agent::AgentKind::Claude => daemon.selected_model(from_uid).await.ok().flatten(),
        _ => fact(facts.model),
    };
    // The mode the asking run goes on in where it is, never one a rewind left from a sandbox (minor 94).
    let mode = crate::moves::mode_from(daemon, from_uid, &row.agent)
        .await
        .and_then(|(mode, _)| crate::moves::menu_mode(&row.agent, &mode));
    let effort = fact(facts.effort);
    let short = short_title(&title_of(daemon, from_uid, &row.session_id).await);
    let mut taken = crate::git::local_branches(&row.cwd, git_bin, GIT_TIMEOUT)
        .await
        .unwrap_or_default();
    let rows: Vec<StartRow> = sessions
        .into_iter()
        .map(|session| {
            let started = free_branch(&branch, &session.title, &taken);
            taken.push(started.clone());
            StartRow {
                brief: format!(
                    "{}\n\nCommit your work on {started} as you go; “{short}” merges it from there. Your last \
                     message is your report.",
                    session.brief.trim_end()
                ),
                title: session.title,
                agent: row.agent.clone(),
                model: model.clone(),
                effort: effort.clone(),
                mode: mode.clone(),
                branch: started,
                place: session.place,
                size: session.size,
            }
        })
        .collect();
    let changed = match crate::git::run_git(&row.cwd, git_bin, None, GIT_TIMEOUT).await {
        Ok(git) => git.changed.files,
        Err(why) => {
            return refused(&format!(
                "This session's changes could not be read ({why}); nothing was started."
            ))
        }
    };
    let trail = if changed > 0 {
        json!({"commit": {"files": changed, "branch": branch}})
    } else {
        json!({"from": branch})
    };
    let input = json!({"sessions": rows, "trail": trail});
    let request_id = match protocol::uid::new() {
        Ok(uid) => format!("start-{uid}"),
        Err(err) => {
            return refused(&format!(
                "The ask could not be made ({err}); nothing was started."
            ))
        }
    };
    let card = ApprovalCard {
        request_id: request_id.clone(),
        payload_hash: protocol::hash::approval_payload_hash(TOOL, &input),
        display_text: protocol::hash::approval_payload_text(TOOL, &input),
        tool_name: TOOL.into(),
        tool_input: input,
        permission_suggestions: None,
        prompt_id: None,
        permission_mode: None,
        risk: None,
        generation: 0,
        identity_bound: true,
        question_hold: None,
        allow_for_session: false,
        mail: None,
    };
    let (reply, waiting) = oneshot::channel();
    let id = (from_uid.to_string(), request_id.clone());
    daemon.start_asks.lock().await.insert(
        id.clone(),
        StartAsk {
            payload_hash: card.payload_hash.clone(),
            rows,
            branch,
            trail_commits: changed > 0,
            reply,
        },
    );
    let session = SessionKey::new(from_uid, &row.session_id);
    if let Err(err) = daemon
        .hold_start_card(&session, row.agent.clone(), card)
        .await
    {
        daemon.start_asks.lock().await.remove(&id);
        return refused(&format!(
            "The ask could not be shown ({err:#}); nothing was started."
        ));
    }
    tokio::select! {
        told = waiting => told.unwrap_or_else(|_| refused("The ask closed before the person answered; nothing was started.")),
        () = closed => {
            let why = "The call ended before the person answered; nothing was started.";
            close_where(daemon, |asked| *asked == id, why).await;
            refused(why)
        }
    }
}

/// Close the run `uid`'s open ask, if it has one, its call told `why`: its turn ended, or the run did.
pub(crate) async fn close(daemon: &Daemon, uid: &str, why: &str) {
    close_where(daemon, |(owner, _)| owner == uid, why).await;
}

/// Close the asks a daemon that stopped left open (recovery): their calls ended with it, so no answer can reach them.
pub(crate) async fn close_abandoned(daemon: &Daemon) {
    let open = match daemon.db.open_start_asks().await {
        Ok(open) => open,
        Err(err) => {
            crate::log_error!("recovery: could not read open session-start asks: {err:#}");
            return;
        }
    };
    for (uid, request_id) in open {
        daemon
            .close_start_card(
                &SessionKey::new(&uid, &uid),
                &request_id,
                AnswerDecision::Deny,
                ResolvedBy::Timeout,
                None,
                Some(RESTARTED.into()),
            )
            .await;
    }
}

/// Close the open asks `which` picks, each one's call told `why`.
async fn close_where(daemon: &Daemon, which: impl Fn(&(String, String)) -> bool, why: &str) {
    let open: Vec<_> = {
        let mut asks = daemon.start_asks.lock().await;
        let ids: Vec<_> = asks.keys().filter(|id| which(id)).cloned().collect();
        ids.into_iter()
            .filter_map(|id| asks.remove(&id).map(|ask| (id, ask)))
            .collect()
    };
    for ((uid, request_id), ask) in open {
        let session = SessionKey::new(&uid, &uid);
        daemon
            .close_start_card(
                &session,
                &request_id,
                AnswerDecision::Deny,
                ResolvedBy::Timeout,
                None,
                Some(why.into()),
            )
            .await;
        let _ = ask.reply.send((why.to_string(), true));
    }
}

/// The answer to the card `request_id` of the run `uid`, when it is an open ask; `None` for every other card. The ask
/// is taken out of the open asks before anything slow, so no other card or turn waits on it; a commit git refuses
/// closes the card with git's line and tells the call. Start answers once its commit is made, and the sessions start
/// after, the call told then.
pub(crate) async fn answer(
    daemon: &Arc<Daemon>,
    uid: &str,
    request_id: &str,
    payload_hash: &str,
    decision: AnswerDecision,
    answered_on: AnsweredOn,
) -> Option<AnswerResult> {
    let id = (uid.to_string(), request_id.to_string());
    let device = daemon.start_devices.take(request_id);
    let rejected = |reason: &str| {
        Some(AnswerResult::Rejected {
            reason: reason.into(),
        })
    };
    let ask = {
        let mut asks = daemon.start_asks.lock().await;
        let ask = asks.get(&id)?;
        if ask.payload_hash != payload_hash {
            return rejected("stale payload_hash: the card you answered is out of date");
        }
        match &decision {
            AnswerDecision::Deny | AnswerDecision::Text { .. } => {}
            AnswerDecision::Start { sessions } => {
                // The branch, the place and the size are the asking agent's: the person edits the rest.
                if sessions.len() != ask.rows.len()
                    || sessions.iter().zip(&ask.rows).any(|(row, asked)| {
                        (&row.branch, &row.place, &row.size)
                            != (&asked.branch, &asked.place, &asked.size)
                    })
                {
                    return rejected(
                        "the sessions answered are not the ones this card asks to start",
                    );
                }
            }
            _ => {
                return rejected("this card is answered with Start, Keep in This Session, or words")
            }
        }
        asks.remove(&id).expect("held under the lock")
    };
    let session = SessionKey::new(uid, uid);
    let close = |decision: AnswerDecision| {
        daemon.close_start_card(
            &session,
            request_id,
            decision,
            ResolvedBy::Phone,
            Some(answered_on),
            None,
        )
    };
    match decision.clone() {
        AnswerDecision::Start { sessions } => {
            let oid = match commit(daemon, uid, request_id, &ask).await {
                Ok(oid) => oid,
                // git refused it: the card closes with git's line, and the call hears it. The agent may ask again,
                // with a fresh card and a fresh commit.
                Err(reason) => {
                    daemon
                        .close_start_card(
                            &session,
                            request_id,
                            decision,
                            ResolvedBy::Phone,
                            Some(answered_on),
                            Some(reason.clone()),
                        )
                        .await;
                    let _ = ask.reply.send((
                        format!("git refused the commit: {reason}; nothing was started."),
                        true,
                    ));
                    return Some(AnswerResult::Rejected { reason });
                }
            };
            let outcome = close(decision).await;
            let (daemon, uid, request_id) =
                (Arc::clone(daemon), uid.to_string(), request_id.to_string());
            tokio::spawn(async move {
                let told = launch(
                    &daemon,
                    &uid,
                    &request_id,
                    &ask.branch,
                    &oid,
                    &sessions,
                    device,
                )
                .await;
                let _ = ask.reply.send(told);
            });
            Some(AnswerResult::Applied { outcome })
        }
        AnswerDecision::Text { text } => {
            let outcome = close(decision).await;
            let _ = ask.reply.send((
                format!("The person answered with their own words instead of starting sessions; nothing was started:\n{text}"),
                true,
            ));
            Some(AnswerResult::Applied { outcome })
        }
        _ => {
            let outcome = close(decision).await;
            let _ = ask.reply.send((
                "The person chose Keep in This Session: do this work yourself, in this session. Nothing was started."
                    .into(),
                true,
            ));
            Some(AnswerResult::Applied { outcome })
        }
    }
}

/// Start's commit: the asking run's work committed with the Changes panel's Commit when the card said it would be, and
/// the commit the sessions branch from. `Err` is why nothing was started.
async fn commit(
    daemon: &Arc<Daemon>,
    uid: &str,
    request_id: &str,
    ask: &StartAsk,
) -> Result<String, String> {
    let row = daemon
        .db
        .get_session(uid.to_string())
        .await
        .ok()
        .flatten()
        .ok_or("this session is gone")?;
    if ask.trail_commits {
        let message = title_of(daemon, uid, &row.session_id).await;
        let commit = protocol::ws::GitAction::Commit { message };
        match daemon
            .git_action_as(uid, &format!("{request_id}:commit"), &commit, true)
            .await
        {
            protocol::ws::GitActionResult::Done { sha: Some(sha), .. } => return Ok(sha),
            protocol::ws::GitActionResult::Done { sha: None, .. } => {}
            // The person committed meanwhile: Start branches from that commit.
            protocol::ws::GitActionResult::Refused { code, .. }
                if code == protocol::ws::git_refusal::NOTHING_TO_COMMIT => {}
            protocol::ws::GitActionResult::Refused { code, detail } => {
                return Err(detail.unwrap_or(code))
            }
        }
    }
    crate::git::ref_oid(
        &row.cwd,
        daemon.config.git_bin.as_deref(),
        "HEAD",
        GIT_TIMEOUT,
    )
    .await
    .ok_or_else(|| "no commit is checked out".into())
}

/// The run `uid`'s title as the list shows it: its own, else its name.
async fn title_of(daemon: &Daemon, uid: &str, name: &str) -> String {
    daemon
        .db
        .run_titles()
        .await
        .ok()
        .and_then(|mut titles| titles.remove(uid))
        .unwrap_or_else(|| name.to_string())
}

/// The longest a run's title is in its short form ([`short_title`]), in characters.
const SHORT_TITLE_CHARS: usize = 16;

/// A run's title in its short form, as the header draws it: the whole title when it is 16 characters or fewer; else
/// its first words while they fit in 16; else its first word cut at 16. The apps follow the same
/// rule, and `fixtures/wire/short-titles.json` holds the examples all of them are tested against.
fn short_title(title: &str) -> String {
    let title = title.trim();
    if title.chars().count() <= SHORT_TITLE_CHARS {
        return title.to_string();
    }
    let mut short = String::new();
    for word in title.split_whitespace() {
        let longer = if short.is_empty() {
            word.to_string()
        } else {
            format!("{short} {word}")
        };
        if longer.chars().count() > SHORT_TITLE_CHARS {
            break;
        }
        short = longer;
    }
    if short.is_empty() {
        short = title.chars().take(SHORT_TITLE_CHARS).collect();
    }
    short
}

/// Each session in a worktree of its own, branched from `oid`, started on its agent or, where its row names a place,
/// begun in a sandbox the device that answered the ask makes: what the asking run's call is told, and whether none
/// started. `device` is the connection the Start answer came on.
async fn launch(
    daemon: &Arc<Daemon>,
    uid: &str,
    request_id: &str,
    branch: &str,
    oid: &str,
    sessions: &[StartRow],
    device: Option<UnboundedSender<ServerMessage>>,
) -> (String, bool) {
    // Held until it is told they started, so no started session's report comes before that. A sandbox's sign-in
    // never holds it: it is let go before the device is waited for.
    let starting = daemon.start_gate.lock().await;
    let git_bin = daemon.config.git_bin.as_deref();
    let Ok(Some(row)) = daemon.db.get_session(uid.to_string()).await else {
        return ("This session is gone; nothing was started.".into(), true);
    };
    let approved_at = protocol::time::now_rfc3339();
    let trust = asking_trust(daemon, &row.cwd).await;
    let environment = crate::start_session::phone_environment();
    let mut started = Vec::new();
    let mut lines = Vec::new();
    // The sandbox children begun, each with the line of its row, whose words wait for the device.
    let mut children = Vec::new();
    for (index, session) in sessions.iter().enumerate() {
        let made = crate::start_session::add_started_worktree(
            &environment,
            git_bin,
            &row.cwd,
            &session.branch,
            oid,
            trust == protocol::host::Trust::Trusted,
        )
        .await;
        let worktree = match made {
            Ok(worktree) => worktree,
            Err(why) => {
                lines.push(format!("“{}” did not start: {why}", session.title));
                continue;
            }
        };
        if let Some(top) = crate::git::toplevel(&row.cwd, git_bin, GIT_TIMEOUT).await {
            copy_included(git_bin, &top.to_string_lossy(), &worktree).await;
        }
        if let Some(place) = session.place.as_deref() {
            match begin_child(daemon, uid, request_id, index, session, place, &worktree).await {
                Ok(child) => {
                    children.push((lines.len(), child));
                    lines.push(String::new());
                }
                Err(why) => lines.push(format!("“{}” did not start: {why}", session.title)),
            }
            continue;
        }
        let result = crate::start_session::start_started(
            daemon,
            session.agent.clone(),
            &format!("{request_id}:{index}"),
            &worktree,
            &session.brief,
            session.model.as_deref(),
            Some(trust),
            crate::start_session::Started {
                mode: session.mode.as_deref(),
                effort: session.effort.as_deref(),
                starts: false,
            },
        )
        .await;
        match result {
            protocol::ws::StartSessionResult::Started { session_uid, .. } => {
                if let Err(err) = daemon
                    .db
                    .keep_started_session(
                        session_uid.clone(),
                        uid.to_string(),
                        session.branch.clone(),
                        session.title.clone(),
                    )
                    .await
                {
                    crate::log_error!(
                        "{session_uid}: could not keep that {uid} started it: {err:#}"
                    );
                }
                notice(
                    daemon,
                    &session_uid,
                    protocol::event::notice::STARTED_BY,
                    json!({"main_uid": uid, "approved_at": approved_at}),
                )
                .await;
                lines.push(format!(
                    "“{}” started as session {session_uid}, on branch {} in {worktree}.",
                    session.title, session.branch
                ));
                started.push(session_uid);
            }
            protocol::ws::StartSessionResult::Failed { detail, .. } => {
                lines.push(format!("“{}” did not start: {detail}", session.title))
            }
            protocol::ws::StartSessionResult::NeedsTrust { path } => lines.push(format!(
                "“{}” did not start: {path} needs the person's answer on trusting it",
                session.title
            )),
        }
    }
    drop(starting);
    if !children.is_empty() {
        let answers = sandboxes_made(daemon, request_id, device, &children).await;
        for ((line, child), answer) in children.into_iter().zip(answers) {
            let session = &sessions[child.index as usize];
            lines[line] = match answer {
                Ok(()) => {
                    started.push(child.session_uid.clone());
                    format!(
                        "“{}” started as session {}, on branch {} in {}, in a {} sandbox. It comes home when \
                         it finishes, and its report reaches you then.",
                        session.title, child.session_uid, session.branch, child.cwd, child.place
                    )
                }
                Err(why) => {
                    // The child never began: its row goes and the call says why, so its cancelled move files no
                    // report of it.
                    let _ = daemon
                        .db
                        .keep_started_report(child.session_uid.clone(), true, false, 0)
                        .await;
                    let _ = crate::moves::cancel(daemon, &child.move_id).await;
                    format!("“{}” did not start: {why}", session.title)
                }
            };
        }
    }
    if !started.is_empty() {
        notice(
            daemon,
            uid,
            protocol::event::notice::SESSIONS_STARTED,
            json!({"oid": oid, "approved_at": approved_at, "session_uids": started}),
        )
        .await;
    }
    let short = oid.get(..7).unwrap_or(oid);
    (
        format!(
            "The person approved. From {short} on {branch}:\n{}\nYou merge their branches.",
            lines.join("\n")
        ),
        started.is_empty(),
    )
}

/// The move that begins the child of the row `index` in a sandbox of `place`: claimed at home, with the child's
/// session recorded and kept as started by `parent`, before the device is asked for its sandbox.
async fn begin_child(
    daemon: &Arc<Daemon>,
    parent: &str,
    request_id: &str,
    index: usize,
    session: &StartRow,
    place: &str,
    worktree: &str,
) -> Result<StartedChild, String> {
    let provider =
        provider_name(place).ok_or("its place is not one CodeConnect makes sandboxes on")?;
    let move_id = format!("{request_id}-{index}");
    let start = protocol::ws::SandboxStart {
        cwd: worktree.to_string(),
        agent: session.agent.clone(),
        prompt: None,
        model: session.model.clone(),
    };
    let claimed = crate::moves::claim(
        daemon,
        &move_id,
        MoveDirection::Out,
        None,
        Some(&start),
        provider,
    )
    .await;
    let ServerMessage::MoveState {
        stage: MoveStage::Claimed,
        session_uid: Some(session_uid),
        ..
    } = claimed
    else {
        return Err(match claimed {
            ServerMessage::MoveState {
                reason: Some(reason),
                ..
            } => reason,
            _ => "its move was not claimed".into(),
        });
    };
    let kept = daemon
        .db
        .keep_started_session(
            session_uid.clone(),
            parent.to_string(),
            session.branch.clone(),
            session.title.clone(),
        )
        .await;
    if let Err(err) = kept {
        let _ = crate::moves::cancel(daemon, &move_id).await;
        return Err(format!(
            "it could not be kept as started by this session ({err:#})"
        ));
    }
    Ok(StartedChild {
        index: index as u32,
        move_id,
        session_uid,
        cwd: worktree.to_string(),
        agent: session.agent.clone(),
        place: provider.to_string(),
        size: session.size.clone(),
    })
}

/// What each of `children`'s sandboxes came to, in order: made, or the words of why not. The device that answered the
/// ask is handed them and answers row by row; one that is gone before it has answered every row leaves the rows
/// unanswered not made.
async fn sandboxes_made(
    daemon: &Daemon,
    request_id: &str,
    device: Option<UnboundedSender<ServerMessage>>,
    children: &[(usize, StartedChild)],
) -> Vec<Result<(), String>> {
    let none = |why: &str| vec![Err(why.to_string()); children.len()];
    let Some(device) = device else {
        return none("no device was there to make its sandbox");
    };
    let waiting: Vec<_> = children
        .iter()
        .map(|(_, child)| daemon.start_devices.expect(request_id, child.index))
        .collect();
    let handed = ServerMessage::StartedChildren {
        request_id: request_id.to_string(),
        children: children.iter().map(|(_, child)| child.clone()).collect(),
    };
    if device.send(handed).is_err() {
        daemon.start_devices.forget(request_id);
        return none(OFFLINE);
    }
    let gone = device.closed();
    tokio::pin!(gone);
    let mut offline = false;
    let mut made = Vec::new();
    for mut answer in waiting {
        let told = if offline {
            answer.try_recv().ok()
        } else {
            tokio::select! {
                biased;
                told = &mut answer => told.ok(),
                () = &mut gone => {
                    offline = true;
                    answer.try_recv().ok()
                }
            }
        };
        made.push(match told {
            Some(None) => Ok(()),
            Some(Some(why)) => Err(why),
            None => Err(OFFLINE.to_string()),
        });
    }
    daemon.start_devices.forget(request_id);
    made
}

/// A device saw the turn of the started session `reference` finish in its sandbox: it is coming home. One
/// `coming_home` notice goes on the session that started it, once, and stays its row's state until the report
/// follows; the first device online moves the session home. `Err` is why this is not one.
pub(crate) async fn coming_home(daemon: &Arc<Daemon>, reference: &str) -> Result<(), String> {
    let row = match daemon.resolve_optional(reference).await {
        Ok(Some(row)) => row,
        Ok(None) => return Err("There is no such session on this computer.".into()),
        Err(err) => {
            return Err(format!(
                "This computer could not read its sessions: {err:#}"
            ))
        }
    };
    let uid = row.session_uid;
    let started = match daemon.db.started_session(uid.clone()).await {
        Ok(Some(started)) => started,
        Ok(None) => return Err("No session started this one.".into()),
        Err(err) => {
            return Err(format!(
                "This computer could not read its sessions: {err:#}"
            ))
        }
    };
    if !matches!(daemon.store.place(&uid), Ok(Some(place)) if !place.here) {
        return Err("This session is not in a sandbox.".into());
    }
    match daemon.db.keep_coming_home(uid.clone()).await {
        Ok(true) => {
            notice(
                daemon,
                &started.main_uid,
                protocol::event::notice::COMING_HOME,
                json!({"from_uid": uid, "at": protocol::time::now_rfc3339()}),
            )
            .await
        }
        Ok(false) => {}
        Err(err) => return Err(format!("{err:#}")),
    }
    Ok(())
}

/// The started run `uid` came home from its sandbox: its report is filed now, from the log that came with it, as a turn
/// of it at home would, once (a report filed already stands). The sandbox's own daemon files none: it has no session
/// that started this one.
pub(crate) async fn landed(daemon: &Arc<Daemon>, uid: &str) {
    if !matches!(
        daemon.db.started_session(uid.to_string()).await,
        Ok(Some(_))
    ) {
        return;
    }
    let Ok(newest) = daemon.db.max_seq(uid.to_string()).await else {
        return;
    };
    let end = daemon
        .store
        .events_before(uid, newest + 1, 50)
        .unwrap_or_default()
        .into_iter()
        .rev()
        .find(|event| event.kind == EventKind::TurnComplete);
    if let Some(end) = end {
        // No agent runs at home to file the end of a session that came home stopped, so its stopped turn is reported as
        // that end.
        let ending = match ending_of(&end.payload) {
            Ending::Stopped => Ending::Ended,
            other => other,
        };
        report_later(daemon, uid, ending, end.seq);
    }
}

/// How the turn whose end filed `payload` ended, as each agent says it: Codex's `status`, Claude's `terminal_reason`
/// of a turn the person stopped and its `failed`.
pub(crate) fn ending_of(payload: &serde_json::Value) -> Ending {
    let stopped = payload["status"] == "interrupted"
        || payload["terminal_reason"]
            .as_str()
            .is_some_and(|reason| reason.starts_with("aborted"));
    let failed = payload["status"] == "failed"
        || !payload["failed"].is_null()
        || payload["is_error"] == true;
    if stopped {
        Ending::Stopped
    } else if failed {
        Ending::Failed
    } else {
        Ending::Finished
    }
}

/// The folder answer the asking run in `cwd` goes on: its folder's, else its repository's main checkout's (a run in a
/// worktree started from a project the person answered), else not trusted.
pub(crate) async fn asking_trust(daemon: &Daemon, cwd: &str) -> protocol::host::Trust {
    let answer = |folder: String| async move {
        let folder = std::fs::canonicalize(&folder)
            .map(|folder| folder.to_string_lossy().into_owned())
            .unwrap_or(folder);
        daemon.db.folder_trust(folder).await.ok().flatten()
    };
    if let Some(trust) = answer(cwd.to_string()).await {
        return trust;
    }
    let main = crate::git::worktrees(cwd, daemon.config.git_bin.as_deref(), GIT_TIMEOUT)
        .await
        .and_then(|entries| entries.first().map(|entry| entry.path.clone()));
    match main {
        Some(main) => answer(main)
            .await
            .unwrap_or(protocol::host::Trust::NotTrusted),
        None => protocol::host::Trust::NotTrusted,
    }
}

/// How a started run's turn, or the run, ended ([`report`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Ending {
    /// The turn finished.
    Finished,
    /// The person stopped the turn.
    Stopped,
    /// The turn, or the run, failed.
    Failed,
    /// The run was stopped on purpose: by an older app's `stop_run`, Archive or a handoff, or in a sandbox it came home
    /// from.
    Ended,
    /// The person removed the run.
    Removed,
    /// The run ended any other way: a failure, when no turn of it had finished.
    Died,
}

/// [`report`], off the path that filed the turn's end: a run's host or app-server is not held while git is read and
/// the mail is sent.
pub(crate) fn report_later(daemon: &Arc<Daemon>, uid: &str, ending: Ending, end: u64) {
    let (daemon, uid) = (Arc::clone(daemon), uid.to_string());
    tokio::spawn(async move { report(&daemon, &uid, ending, Some(end)).await });
}

/// [`report_end`], off the path that filed the run's end. `filing` is held until it is made: a removal waits for it.
pub(crate) fn report_end_later(
    daemon: &Arc<Daemon>,
    uid: &str,
    filing: tokio::sync::OwnedRwLockReadGuard<()>,
) {
    let (daemon, uid) = (Arc::clone(daemon), uid.to_string());
    tokio::spawn(async move {
        report_end(&daemon, &uid).await;
        drop(filing);
    });
}

/// A report's text, whole, is at most this: the mail a session reads.
const REPORT_BYTES: usize = protocol::ipc::MAIL_TEXT_BYTES;

/// File the report of the run `uid`, when another session started it: how its turn (or it) ended, its commits on its
/// branch and whether it left changes uncommitted, then its last reply, as mail to the session that started it, which
/// wakes it as any message does, and as a `report` notice on that session. Turns report until one finishes; after
/// that only a turn that read a message from that session does. A stop or a removal mails only a last message that
/// session does not have yet, and quotes it; with none, it files the notice alone, unmailed and with no words, so that
/// session's apps still see how the run ended. A turn that ends because the run is stopped files nothing: its
/// end does.
pub(crate) async fn report(daemon: &Arc<Daemon>, uid: &str, ending: Ending, end: Option<u64>) {
    // One at a time per run, so a turn's report and its run's end, or two turns, never both decide on the same flags.
    let gate = crate::state::git_gate_in(&daemon.report_gates, uid).await;
    let _one_at_a_time = gate.lock().await;
    // After any start under way has kept its sessions and told its session they started ([`launch`]), so a turn that
    // ended while its own start was still keeping it reports, and after that session's "started": never longer than
    // a start may take.
    let _ = tokio::time::timeout(
        crate::start_session::START_TIMEOUT,
        daemon.start_gate.lock(),
    )
    .await;
    let Ok(Some(started)) = daemon.db.started_session(uid.to_string()).await else {
        return;
    };
    let stopped = matches!(ending, Ending::Ended | Ending::Removed);
    if !stopped && started.finished && !started.owed || ending == Ending::Died && started.finished {
        return;
    }
    let Ok(Some(row)) = daemon.db.get_session(uid.to_string()).await else {
        return;
    };
    // A turn ended by its run's stop files nothing (its end does); a stopped turn of a run no longer live is that.
    if !stopped && row.lifecycle == protocol::event::Lifecycle::Stopping
        || ending == Ending::Stopped && row.lifecycle != protocol::event::Lifecycle::Live
    {
        return;
    }
    let reply = if stopped {
        last_message(daemon, uid, end).await
    } else {
        last_reply(daemon, uid, end).await
    };
    let quiet = stopped
        && reply
            .as_ref()
            .is_none_or(|(seq, _)| *seq <= started.reported);
    let limit = daemon
        .db
        .run_limits()
        .await
        .ok()
        .and_then(|limits| limits.into_iter().find(|(run, _)| run == uid))
        .map(|(_, limit)| limit.which);
    let outcome = match (ending, limit) {
        (Ending::Ended, _) => "stopped".to_string(),
        (Ending::Removed, _) => "removed".to_string(),
        (_, Some(which)) => match resets_at(daemon, uid, which).await {
            Some(at) => format!("at its {} limit, resets {}", limit_name(which), clock(at)),
            None => format!("at its {} limit", limit_name(which)),
        },
        (Ending::Finished, None) => "finished".into(),
        (Ending::Stopped, None) => "you stopped it".into(),
        (Ending::Failed | Ending::Died, None) => "failed".into(),
    };
    let base = daemon.started_base(&row.session_uid).await;
    let git = crate::git::run_git(
        &row.cwd,
        daemon.config.git_bin.as_deref(),
        base.as_ref(),
        GIT_TIMEOUT,
    )
    .await
    .ok();
    let commits = git.as_ref().and_then(|git| git.ahead).unwrap_or(0);
    let uncommitted = git.as_ref().is_some_and(|git| git.changed.files > 0);
    let mut header = format!(
        "“{}” · {outcome} · {commits} commit{} on {}",
        title_of(daemon, uid, &row.session_id).await,
        if commits == 1 { "" } else { "s" },
        started.branch
    );
    if uncommitted {
        header.push_str("; uncommitted changes stay in its worktree");
    }
    let (reported, reply) = match reply {
        Some(reply) if !quiet => reply,
        _ => (started.reported, String::new()),
    };
    let (text, words) = report_text(&header, &reply);
    let to = format!("{}@this.computer", started.main_uid);
    // The mail's id, once a mailbox took it: the apps join it to the message the main session reads.
    let mut message_id = None;
    if !quiet {
        let status = daemon.send_report(uid, &to, &text).await;
        if status.state == protocol::ipc::MailState::Waiting {
            message_id = Some(status.message_id.clone());
        }
        if matches!(status.state, protocol::ipc::MailState::Refused) {
            crate::log_error!(
                "{uid}: its report to {} was refused: {:?}",
                started.main_uid,
                status.reason
            );
            // An ended starter reads no mail, and its timeline still says how this run ended; any other refusal keeps
            // what is owed, for the next turn's report.
            let ended = matches!(
                daemon.db.get_session(started.main_uid.clone()).await,
                Ok(Some(main)) if matches!(main.lifecycle, protocol::event::Lifecycle::Exited | protocol::event::Lifecycle::Failed)
            );
            if !ended {
                return;
            }
        }
    }
    notice(
        daemon,
        &started.main_uid,
        protocol::event::notice::REPORT,
        report_payload(
            json!({
                "from_uid": uid,
                "outcome": outcome,
                "at": protocol::time::now_rfc3339(),
                "commits": commits,
                "branch": started.branch,
                "uncommitted": uncommitted,
                "mailed": !quiet,
                // Read with `get`: a header past the whole's bound (a title of thousands of characters) puts `words` past
                // its end or inside its cut line, never a reason to fail the report.
                "text": text.get(words..).unwrap_or_default(),
            }),
            message_id,
        ),
    )
    .await;
    let finished = started.finished || ending == Ending::Finished;
    if let Err(err) = daemon
        .db
        .keep_started_report(
            uid.to_string(),
            finished,
            false,
            reported.max(started.reported),
        )
        .await
    {
        crate::log_error!("{uid}: could not keep that it reported: {err:#}");
    }
}

/// The run `uid` ended: when another session started it, its report says it was stopped, or removed, or that it failed
/// when it ended any other way before a turn of it finished. A run an account switch moved has not ended, and files none.
pub(crate) async fn report_end(daemon: &Arc<Daemon>, uid: &str) {
    let Ok(newest) = daemon.db.max_seq(uid.to_string()).await else {
        return;
    };
    let end = daemon
        .store
        .events_before(uid, newest + 1, 50)
        .unwrap_or_default()
        .into_iter()
        .rev()
        .find(|event| event.kind == EventKind::SessionEnd);
    let Some(end) = end else {
        return;
    };
    if !end.payload[protocol::event::SWITCHED_TO].is_null() {
        return;
    }
    // Read back from this end, so a relaunch's turn done meanwhile is not quoted.
    let ending = if daemon.removing.lock().await.contains(uid) {
        Ending::Removed
    } else if end.payload[protocol::event::ENDED_BY] == protocol::event::ENDED_BY_PERSON {
        Ending::Ended
    } else {
        Ending::Died
    };
    report(daemon, uid, ending, Some(end.seq)).await;
}

/// The started run `uid` read a message from the session that started it: with the computer's mail switch on, its
/// turn owes a report, whose last message answers it.
pub(crate) async fn owe_report(daemon: &Daemon, uid: &str) {
    if !protocol::ipc::mail_acts(&protocol::root_dir()) {
        return;
    }
    // After a report under way, so that report does not clear what this read owes.
    let gate = crate::state::git_gate_in(&daemon.report_gates, uid).await;
    let _after_it = gate.lock().await;
    if let Ok(Some(started)) = daemon.db.started_session(uid.to_string()).await {
        if let Err(err) = daemon
            .db
            .keep_started_report(uid.to_string(), started.finished, true, started.reported)
            .await
        {
            crate::log_error!("{uid}: could not keep that it owes a report: {err:#}");
        }
    }
}

/// When the usage window of the limit `which` that the run `uid` stopped at resets (Unix seconds), as its account's
/// facts last said; none for a limit with no window, or a window not read.
async fn resets_at(daemon: &Daemon, uid: &str, which: protocol::event::LimitKind) -> Option<i64> {
    use protocol::event::LimitKind;
    let minutes = match which {
        LimitKind::FiveHour => 300,
        // The account's weekly window is the general one: Opus's and Sonnet's own are not read.
        LimitKind::Weekly => 10080,
        _ => return None,
    };
    let account = daemon
        .db
        .run_accounts()
        .await
        .ok()?
        .into_iter()
        .find(|(run, _)| run == uid)
        .and_then(|(_, account)| account);
    let (key, _) = account?;
    daemon
        .account_facts
        .windows(&key)
        .into_iter()
        .find(|window| {
            window.window_minutes == minutes
                && window.resets_at > protocol::time::now_unix_ms() / 1000
        })
        .map(|window| window.resets_at)
}

/// `at` (Unix seconds) as this computer's clock shows it, "6:00 PM".
fn clock(at: i64) -> String {
    let time = at as libc::time_t;
    // SAFETY: localtime_r reads `time` and writes only into `tm`, which it is given whole.
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    if unsafe { libc::localtime_r(&time, &mut tm) }.is_null() {
        return String::new();
    }
    let hour = match tm.tm_hour % 12 {
        0 => 12,
        hour => hour,
    };
    let half = if tm.tm_hour < 12 { "AM" } else { "PM" };
    format!("{hour}:{:02} {half}", tm.tm_min)
}

/// A usage limit as a report names it.
fn limit_name(which: protocol::event::LimitKind) -> &'static str {
    use protocol::event::LimitKind;
    match which {
        LimitKind::FiveHour => "5-hour",
        LimitKind::Weekly => "weekly",
        LimitKind::WeeklyOpus => "weekly Opus",
        LimitKind::WeeklySonnet => "weekly Sonnet",
        LimitKind::ExtraUsage => "extra usage",
        LimitKind::Credits => "credits",
        LimitKind::Workspace => "workspace",
        LimitKind::Unknown => "usage",
    }
}

/// The report's text: `header`, then `reply`, the whole no longer than [`REPORT_BYTES`] (the reply cut at a character
/// boundary, saying so), and no control character but newlines and tabs, as mail takes it; and where its words, the
/// reply and any cut line, start in it.
fn report_text(header: &str, reply: &str) -> (String, usize) {
    let clean = |text: &str| -> String {
        text.chars()
            .map(|c| {
                if c.is_control() && c != '\n' && c != '\t' {
                    ' '
                } else {
                    c
                }
            })
            .collect()
    };
    let header = clean(header);
    let words = header.len() + 2;
    let whole = format!("{header}\n\n{}", clean(reply));
    if whole.len() <= REPORT_BYTES {
        return (whole, words);
    }
    const CUT: &str = "\n\n(cut at 8 KB)";
    let mut end = REPORT_BYTES - CUT.len();
    while !whole.is_char_boundary(end) {
        end -= 1;
    }
    (format!("{}{CUT}", &whole[..end]), words)
}

/// The run `uid`'s events through `end` (its newest when none), newest first, at most 500; none when they cannot be
/// read.
async fn newest_events(
    daemon: &Daemon,
    uid: &str,
    end: Option<u64>,
) -> Vec<protocol::event::Event> {
    newest_events_read(daemon, uid, end)
        .await
        .unwrap_or_default()
}

/// [`newest_events`], or why they could not be read.
async fn newest_events_read(
    daemon: &Daemon,
    uid: &str,
    end: Option<u64>,
) -> anyhow::Result<Vec<protocol::event::Event>> {
    let through = match end {
        Some(end) => end,
        None => daemon.db.max_seq(uid.to_string()).await?,
    };
    let mut events = daemon.store.events_before(uid, through + 1, 500)?;
    events.reverse();
    Ok(events)
}

/// The first of `events` that is an agent message with words (a Codex plan included): its seq and its words.
fn first_reply<'a>(
    events: impl Iterator<Item = &'a protocol::event::Event>,
) -> Option<(u64, String)> {
    events
        .filter_map(|event| match &event.kind {
            EventKind::AgentMessage => Some((event.seq, reply_text(&event.payload))),
            EventKind::Other(kind) if kind == "codex_plan" => {
                Some((event.seq, reply_text(&event.payload)))
            }
            _ => None,
        })
        .find(|(_, text)| !text.trim().is_empty())
}

/// The last reply of the run `uid`'s latest turn through `end`: its newest agent message with words since the turn
/// before it ended; none when it gave none. A user message inside the turn (claude's own interrupt line) does not end
/// it.
async fn last_reply(daemon: &Daemon, uid: &str, end: Option<u64>) -> Option<(u64, String)> {
    let events = newest_events(daemon, uid, end).await;
    let mut newest_first = events
        .iter()
        .skip_while(|event| event.kind != EventKind::TurnComplete);
    // The turn's own end, then back to the end of the turn before it.
    newest_first.next();
    first_reply(newest_first.take_while(|event| event.kind != EventKind::TurnComplete))
}

/// The run `uid`'s last message through `end`, mid-turn included: its newest agent message with words.
async fn last_message(daemon: &Daemon, uid: &str, end: Option<u64>) -> Option<(u64, String)> {
    first_reply(newest_events(daemon, uid, end).await.iter())
}

/// Whether the started run `uid` has a last message the session that started it does not have yet, which its End
/// reports ([`report`]).
pub(crate) async fn report_pending(daemon: &Daemon, uid: &str) -> anyhow::Result<bool> {
    let Some(started) = daemon.db.started_session(uid.to_string()).await? else {
        return Ok(false);
    };
    let events = newest_events_read(daemon, uid, None).await?;
    Ok(first_reply(events.iter()).is_some_and(|(seq, _)| seq > started.reported))
}

/// The text of an agent message: Codex's `text`, or Claude's message's text parts.
fn reply_text(payload: &serde_json::Value) -> String {
    if let Some(text) = payload["text"].as_str() {
        return text.to_string();
    }
    payload["message"]["content"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|part| part["type"] == "text")
        .filter_map(|part| part["text"].as_str())
        .collect::<Vec<_>>()
        .join("\n\n")
}

/// A report notice's `payload`, naming the mail it rode when one was taken (`message_id`).
fn report_payload(mut payload: serde_json::Value, message_id: Option<String>) -> serde_json::Value {
    if let Some(message_id) = message_id {
        payload["message_id"] = message_id.into();
    }
    payload
}

/// File the notice `kind` with `payload` on the run `uid`.
async fn notice(daemon: &Daemon, uid: &str, kind: &str, mut payload: serde_json::Value) {
    payload["notification_type"] = kind.into();
    let event = PendingEvent::new(
        &SessionKey::new(uid, uid),
        EventKind::Notification,
        payload,
        Source::Daemon,
    );
    if let Err(err) = daemon.ingest(event).await {
        crate::log_error!("{uid}: could not file its {kind} notice: {err:#}");
    }
}

/// The branch a started session gets: `<branch>-<its title's slug>`, the slug only letters, digits, underscores
/// and dashes (a dot could make `..` or a `.lock` end, which git refuses), cut so the name fits [`BRANCH_BYTES`];
/// `-2`, `-3`… while `taken` has it.
fn free_branch(branch: &str, title: &str, taken: &[String]) -> String {
    let mut slug: String = title
        .to_lowercase()
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '_' {
                c
            } else {
                '-'
            }
        })
        .collect();
    slug = slug
        .split('-')
        .filter(|part| !part.is_empty())
        .collect::<Vec<_>>()
        .join("-");
    if slug.is_empty() {
        slug = "session".into();
    }
    let room = BRANCH_BYTES.saturating_sub(branch.len() + 1 + 3).max(1);
    slug.truncate(room);
    let base = format!("{branch}-{}", slug.trim_end_matches('-'));
    available_branch(base, taken)
}

/// Whether git cannot make the branch `name` beside `taken`: it is one of them, or one of them is under it (`fix`
/// beside `fix/x`).
pub(crate) fn branch_taken(name: &str, taken: &[String]) -> bool {
    taken
        .iter()
        .any(|branch| branch == name || branch.starts_with(&format!("{name}/")))
}

/// `base`, else `base-2`, `base-3`…: the first that git can make beside `taken` ([`branch_taken`]).
pub(crate) fn available_branch(base: String, taken: &[String]) -> String {
    let mut name = base.clone();
    let mut n = 2;
    while branch_taken(&name, taken) {
        name = format!("{base}-{n}");
        n += 1;
    }
    name
}

/// Copy into the started session's `worktree` the files of the main checkout `top` that are both ignored by git and
/// named by its `.worktreeinclude` (gitignore syntax), as Claude Code does for the worktrees it makes. git lists
/// them; nothing is copied without that file.
async fn copy_included(git_bin: Option<&str>, top: &str, worktree: &str) {
    let include = std::path::Path::new(top).join(".worktreeinclude");
    if !include.is_file() {
        return;
    }
    let Some(named) = crate::git::ignored_matching(top, git_bin, &include, GIT_TIMEOUT).await
    else {
        return;
    };
    for path in named {
        let (from, to) = (
            std::path::Path::new(top).join(&path),
            std::path::Path::new(worktree).join(&path),
        );
        if let Some(parent) = to.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        if let Err(err) = std::fs::copy(&from, &to) {
            crate::log_warn!("could not copy {path} into {worktree}: {err}");
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// **A started session's branch is its asker's, then its title's slug**: letters, digits, dots and underscores
    /// kept and the rest one dash, cut to fit 64 bytes, "session" for a title with none, `-2` when taken; a main
    /// branch Claude Code named `worktree-fix+login` keeps its own name.
    /// **A report fits the mail it rides**: whole at most 8 KB, the reply cut at a character boundary and saying so;
    /// no control character but newlines and tabs.
    #[test]
    fn a_report_fits_the_mail_it_rides() {
        let short = report_text("“A” · finished · 0 commits on b", "ok\r\u{7}done");
        assert_eq!(
            short,
            (
                "“A” · finished · 0 commits on b\n\nok  done".to_string(),
                39
            )
        );
        let long = report_text("head", &"é".repeat(9000));
        assert!(
            long.0.len() <= protocol::ipc::MAIL_TEXT_BYTES,
            "{}",
            long.0.len()
        );
        assert!(long.0.ends_with("\n\n(cut at 8 KB)"));
        // The words are what follows the header and its blank line, whichever way the cut falls, and a header
        // control character cleaned to one space moves where they start.
        for (header, reply) in [
            ("“A” · finished · 0 commits on b", "ok".to_string()),
            ("head", "é".repeat(9000)),
            ("head", format!("x{}", "é".repeat(9000))),
            ("“A\u{85}” · finished", "😀".repeat(3000)),
        ] {
            let (text, words) = report_text(header, &reply);
            let header: String = header
                .chars()
                .map(|c| if c.is_control() { ' ' } else { c })
                .collect();
            assert_eq!(text, format!("{header}\n\n{}", &text[words..]));
            assert!(reply.starts_with(text[words..].trim_end_matches("\n\n(cut at 8 KB)")));
        }
    }

    #[test]
    fn a_started_sessions_branch_is_its_askers_then_its_titles_slug() {
        assert_eq!(
            free_branch("cc/settings", "Devices pane", &[]),
            "cc/settings-devices-pane"
        );
        assert_eq!(
            free_branch("cc/settings", "Re-do: the API (v2)!", &[]),
            "cc/settings-re-do-the-api-v2"
        );
        assert_eq!(free_branch("main", "…", &[]), "main-session");
        assert_eq!(
            free_branch("main", "Devices", &["main-devices".to_string()]),
            "main-devices-2"
        );
        assert_eq!(
            free_branch("worktree-fix+login", "Tests", &[]),
            "worktree-fix+login-tests"
        );
        let long = free_branch("cc/settings", &"word ".repeat(30), &[]);
        assert!(long.len() <= BRANCH_BYTES - 3, "{long}");
        assert!(!long.ends_with('-'));
    }

    /// **A title's short form is the shared table's**, the examples the apps are tested against too.
    #[test]
    fn a_short_title_is_the_shared_tables() {
        let table: Vec<serde_json::Value> =
            serde_json::from_str(include_str!("../../../fixtures/wire/short-titles.json")).unwrap();
        assert!(!table.is_empty());
        for pair in table {
            let (title, short) = (
                pair["title"].as_str().unwrap(),
                pair["short"].as_str().unwrap(),
            );
            assert_eq!(short_title(title), short, "{title:?}");
        }
    }
}
