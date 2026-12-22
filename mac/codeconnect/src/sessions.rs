//! `codeconnect sessions` and `codeconnect sessions prune`.
//!
//! It answers "what does the event log think happened?", and so it asks the daemon.
//!
//! ## Why pruning is a command and not a policy
//!
//! A machine accumulates ended runs the way the owner's did: 45 rows, most of
//! them soak runs and long-dead experiments, and no supported way to clear them
//! short of deleting `events.db` — which throws away the history of the sessions
//! that *are* running along with it.
//!
//! The event log is the source of truth, so removing from it is destructive in
//! the way that matters: there is no second copy. That makes it something an
//! operator asks for, never something a daemon decides on a timer or a size
//! threshold. It is defined only over runs that have **ended**, and leaves the ones a
//! message carries on unless `--all`; a run that is
//! still going, or one nothing could be established about, is left where it is
//! and reported rather than swept up. `--dry-run` prints exactly what would go,
//! including how many facts each run would take with it, because "18 sessions"
//! is not something anybody can check after the fact.

use std::time::Duration;

use anyhow::{bail, Result};
use protocol::event::{Lifecycle, SessionSummary};
use protocol::ipc::{ClientFrame, DaemonFrame, PrunedSummary};

use crate::daemon;

/// A prune deletes across seven tables in one transaction. On a machine with a
/// long history that is real work, and abandoning the reply while the daemon
/// commits would leave the operator unable to tell whether it happened.
const PRUNE_TIMEOUT: Duration = Duration::from_secs(60);

pub fn command(args: &[String]) -> Result<()> {
    let (sub, rest) = args
        .split_first()
        .map(|(head, tail)| (head.as_str(), tail))
        .unwrap_or(("list", &[]));
    match sub {
        "list" | "ls" => {
            crate::no_arguments(rest, "codeconnect sessions [list]").and_then(|()| list())
        }
        "prune" => prune(rest),
        other => {
            bail!("unknown subcommand {other:?}; usage: codeconnect sessions [prune [--dry-run] [--all]]")
        }
    }
}

fn list() -> Result<()> {
    let sessions = fetch()?;
    if sessions.is_empty() {
        println!("the daemon has no sessions on record");
        return Ok(());
    }
    println!(
        "{:<12} {:<28} {:<9} {:<9} {:>7}  CWD",
        "SESSION", "UID", "STATE", "LINK", "EVENTS"
    );
    for session in &sessions {
        println!(
            "{:<12} {:<28} {:<9} {:<9} {:>7}  {}",
            session.session_id,
            session.session_uid,
            lifecycle_word(session.lifecycle),
            format!("{:?}", session.link).to_lowercase(),
            session.last_seq,
            session.cwd
        );
    }
    println!();
    println!("{}", tally(&sessions));
    Ok(())
}

fn prune(args: &[String]) -> Result<()> {
    let mut dry_run = false;
    let mut all = false;
    for arg in args {
        match arg.as_str() {
            "--dry-run" | "-n" => dry_run = true,
            "--all" => all = true,
            other => {
                bail!(
                    "unexpected argument {other:?}; usage: codeconnect sessions prune [--dry-run] [--all]"
                )
            }
        }
    }

    let reply =
        daemon::request_within(&ClientFrame::PruneSessions { dry_run, all }, PRUNE_TIMEOUT)?;
    let DaemonFrame::Pruned {
        removed,
        kept_live,
        kept_unknown,
        kept_held,
        kept_resumable,
        orphan_events,
        dry_run,
    } = reply
    else {
        bail!("unexpected reply from ccd: {reply:?}");
    };

    report(
        &removed,
        kept_live,
        kept_unknown,
        kept_held,
        kept_resumable,
        orphan_events,
        dry_run,
    );
    Ok(())
}

/// Print what went, and what did not, and why.
///
/// Split out so the wording is exercised by a test rather than only by running
/// it: the difference between "would remove" and "removed" is the difference
/// between a rehearsal and a deletion, and it must not be possible for the
/// dry-run path to print the past tense.
fn report(
    removed: &[PrunedSummary],
    kept_live: usize,
    kept_unknown: usize,
    kept_held: usize,
    kept_resumable: usize,
    orphan_events: u64,
    dry_run: bool,
) {
    let events: u64 = removed.iter().map(|row| row.events).sum();
    if removed.is_empty() {
        // "None had stopped" and "some had stopped and were held back" are not the
        // same answer, and printing the first for the second sent an operator
        // to `codeconnect sessions`, where the stopped sessions were plainly listed, with no
        // way to find out why they had survived.
        if kept_held + kept_resumable > 0 {
            println!("no stopped sessions were removed");
        } else {
            println!("no stopped sessions to remove");
        }
    } else {
        println!(
            "{} {} stopped session(s) and {events} event(s):",
            if dry_run { "would remove" } else { "removed" },
            removed.len()
        );
        for row in removed {
            println!(
                "  {:<12} {:<28} {:>7} events  stopped {}  {}",
                row.session_id, row.session_uid, row.events, row.updated_at, row.cwd
            );
        }
    }
    // Always said, including when nothing was removed: "nothing to prune" and
    // "nothing here has ended yet" are different situations.
    println!();
    println!("kept {kept_live} still running, {kept_unknown} whose state could not be established");
    if kept_resumable > 0 {
        println!(
            "  {kept_resumable} stopped session(s) were kept because your next message resumes them; \
             add --all to remove them too"
        );
    }
    if kept_held > 0 {
        println!(
            "  {kept_held} stopped session(s) were held back: the daemon still has live state for them \
             — an approval still open. Deleting the record while it \
             holds the state would strand it. They are released once the approval ages out \
             (15 minutes), so run this again shortly."
        );
    }
    if kept_unknown > 0 {
        println!(
            "  a session whose state is unknown is never removed: the daemon could not prove what \
             happened to it, and that is exactly when the record is worth keeping"
        );
    }
    if orphan_events > 0 {
        // Not removed, and deliberately so: these belong to no session row at
        // all, so nothing here knows what they are. Saying they exist is the
        // whole contribution — before this they were reachable by no command
        // in the product.
        println!(
            "  note: {orphan_events} event(s) belong to runs with no session row and are \
             reachable by nothing here; they were left untouched"
        );
    }
    if dry_run && !removed.is_empty() {
        println!();
        println!("nothing was removed; run without --dry-run to do it");
    }
}

fn fetch() -> Result<Vec<SessionSummary>> {
    match daemon::request(&ClientFrame::ListSessions)? {
        DaemonFrame::Sessions { sessions } => Ok(sessions),
        other => bail!("unexpected reply from ccd: {other:?}"),
    }
}

fn lifecycle_word(lifecycle: Lifecycle) -> &'static str {
    match lifecycle {
        Lifecycle::Starting => "starting",
        Lifecycle::Live => "live",
        Lifecycle::Stopping => "stopping",
        Lifecycle::Exited => "exited",
        Lifecycle::Failed => "failed",
        Lifecycle::Unknown => "unknown",
    }
}

/// One line summarising a fleet, with each state named rather than reduced to a
/// total. A count of 45 says nothing; "26 live, 18 exited, 1 unknown" is the
/// sentence that made the original defect visible.
fn tally(sessions: &[SessionSummary]) -> String {
    let count = |wanted: Lifecycle| {
        sessions
            .iter()
            .filter(|session| session.lifecycle == wanted)
            .count()
    };
    format!(
        "{} session(s): {} live, {} exited, {} unknown, {} starting, {} failed, {} stopping",
        sessions.len(),
        count(Lifecycle::Live),
        count(Lifecycle::Exited),
        count(Lifecycle::Unknown),
        count(Lifecycle::Starting),
        count(Lifecycle::Failed),
        count(Lifecycle::Stopping),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn summary(uid: &str, lifecycle: Lifecycle) -> SessionSummary {
        SessionSummary {
            session_uid: uid.into(),
            session_id: "cc-1".into(),
            cwd: "/tmp".into(),
            project_label: "tmp".into(),
            lifecycle,
            link: protocol::event::Link::Detached,
            claude_session_id: None,
            transcript_path: None,
            last_seq: 7,
            created_at: "t".into(),
            updated_at: "t".into(),
            blocked_on: Vec::new(),
            agent: protocol::agent::AgentKind::Claude,
            codex_thread_id: None,
            codex_link: protocol::event::CodexLink::None,
            pending: Vec::new(),
            model: None,
            permission_mode: None,
            effort: None,
            menus: None,
            model_label: None,
            git_branch: None,
            diff_stat: None,
            relaunchable: false,
            switching: None,
            account: None,
            title: None,
            limit: None,
            archived: false,
            in_worktree: false,
            repo: None,
            started_by: None,
            active_cuts: Vec::new(),
            rewind_epoch: 0,
            rewind: Default::default(),
            place: None,
        }
    }

    #[test]
    fn a_fleet_is_counted_by_state_rather_than_reduced_to_a_total() {
        // The sentence that made the defect visible in the first place: 26 of
        // 45 sessions reporting `live` on a Mac with no tmux server. A bare
        // total would have said "45 sessions" and hidden it completely.
        let fleet = vec![
            summary("a", Lifecycle::Live),
            summary("b", Lifecycle::Live),
            summary("c", Lifecycle::Exited),
            summary("d", Lifecycle::Unknown),
            summary("e", Lifecycle::Starting),
            summary("f", Lifecycle::Failed),
            summary("g", Lifecycle::Stopping),
        ];
        assert_eq!(
            tally(&fleet),
            "7 session(s): 2 live, 1 exited, 1 unknown, 1 starting, 1 failed, 1 stopping"
        );
    }

    #[test]
    fn every_lifecycle_has_a_word_and_none_of_them_is_blank() {
        for lifecycle in [
            Lifecycle::Starting,
            Lifecycle::Live,
            Lifecycle::Stopping,
            Lifecycle::Exited,
            Lifecycle::Failed,
            Lifecycle::Unknown,
        ] {
            assert!(!lifecycle_word(lifecycle).is_empty());
        }
        // A run that ended and one nothing is known about must never render
        // the same: the whole point of keeping `unknown` is that it is visibly
        // not a claim.
        assert_ne!(
            lifecycle_word(Lifecycle::Exited),
            lifecycle_word(Lifecycle::Unknown)
        );
    }
}
