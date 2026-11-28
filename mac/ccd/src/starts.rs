//! **Sessions that start sessions** (Release 3): the ask a Claude Code or Codex run's `sessions_start` call raises
//! inside the call, its answer, and what Start does.
//!
//! The ask is a card on the asking run, filed and listed as its other cards are, which no agent holds: ccd answers
//! it. Start commits the asking run's work with the Changes panel's own Commit, branches every started session from
//! that commit in a worktree of its own, copies the files `.worktreeinclude` names, and starts each with its brief as
//! its first message. Keep in This Session, or the person's own words, start nothing. The ask closes when its call
//! does or the asking run's turn ends, and the call is told what became of it.

use std::sync::Arc;
use std::time::Duration;

use protocol::event::{EventKind, PendingEvent, SessionKey, Source};
use protocol::ipc::SessionToStart;
use protocol::ws::{AnswerDecision, AnswerResult, AnsweredOn, ApprovalCard, ResolvedBy, StartRow};
use serde_json::json;
use tokio::sync::oneshot;

use crate::state::Daemon;

/// The card's tool name, which the apps draw the ask by.
pub(crate) const TOOL: &str = "sessions_start";

/// What the call is told when its ask closes because the turn or the session that asked ended first.
pub(crate) const TURN_ENDED: &str =
    "The turn ended before the person answered; nothing was started.";

/// How long one git read for the ask may take.
const GIT_TIMEOUT: Duration = Duration::from_secs(10);

/// A branch name's longest, as Start's New worktree takes one.
const BRANCH_BYTES: usize = 64;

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
    let (mode, effort) = (fact(facts.permission_mode), fact(facts.effort));
    let title = title_of(daemon, from_uid, &row.session_id).await;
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
                    "{}\n\nCommit your work on {started} as you go; “{title}” merges it from there. Your last \
                     message is your report.",
                    session.brief.trim_end()
                ),
                title: session.title,
                agent: row.agent.clone(),
                model: model.clone(),
                effort: effort.clone(),
                mode: mode.clone(),
                branch: started,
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
                if sessions.len() != ask.rows.len()
                    || sessions
                        .iter()
                        .zip(&ask.rows)
                        .any(|(row, asked)| row.branch != asked.branch)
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
                let told = launch(&daemon, &uid, &request_id, &ask.branch, &oid, &sessions).await;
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

/// Each session in a worktree of its own, branched from `oid`, started on its agent: what the asking run's call is
/// told, and whether none started.
async fn launch(
    daemon: &Arc<Daemon>,
    uid: &str,
    request_id: &str,
    branch: &str,
    oid: &str,
    sessions: &[StartRow],
) -> (String, bool) {
    let git_bin = daemon.config.git_bin.as_deref();
    let Ok(Some(row)) = daemon.db.get_session(uid.to_string()).await else {
        return ("This session is gone; nothing was started.".into(), true);
    };
    let approved_at = protocol::time::now_rfc3339();
    let trust = asking_trust(daemon, &row.cwd).await;
    let environment = crate::start_session::phone_environment();
    let mut started = Vec::new();
    let mut lines = Vec::new();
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

/// The branch a started session gets: `<branch>-<its title's slug>`, the slug only letters, digits, dots,
/// underscores and dashes, cut so the name fits [`BRANCH_BYTES`]; `-2`, `-3`… while `taken` has it.
fn free_branch(branch: &str, title: &str, taken: &[String]) -> String {
    let mut slug: String = title
        .to_lowercase()
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || "._".contains(c) {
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
    let base = format!("{branch}-{}", slug.trim_end_matches(['-', '.']));
    let mut name = base.clone();
    let mut n = 2;
    while taken.contains(&name) {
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
}
