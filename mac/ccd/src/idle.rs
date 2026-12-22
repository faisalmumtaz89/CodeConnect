//! The idle stop: a run on this computer whose agent has had nothing to do for [`QUIET`] has its process ended, so
//! that its memory is free. The run reads as one whose process ended ([`crate::claude_host::PROCESS_ENDED`]): the
//! person's next message, or one from another session, relaunches it on the same conversation. A sandbox pauses itself
//! instead ([`crate::sandbox`]).

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use protocol::event::Lifecycle;

use crate::state::Daemon;

/// How long a run is quiet before its process is stopped.
pub(crate) const QUIET: Duration = Duration::from_secs(30 * 60);

/// How long a stopped process, and what its group still holds, has to end: past every step of
/// [`crate::switch::ended_for_move`].
const ENDS_WITHIN: Duration = Duration::from_secs(30);

/// The live runs' quiet, and the idle stops under way.
#[derive(Default)]
pub(crate) struct Idle {
    /// Each quiet run, since when, and what it stood at then.
    since: Mutex<HashMap<String, (Instant, Standing)>>,
    stopping: Mutex<HashSet<String>>,
}

/// What a run stands at: any activity changes it.
#[derive(Clone, PartialEq)]
pub(crate) struct Standing {
    /// Its process, as the agent host or app-server recorded for it.
    host: i32,
    /// Its newest event: a message, a turn, a card or its answer, a setting taken.
    seq: u64,
    /// How much its shell has printed, which echoes what is typed.
    printed: Option<u64>,
}

impl Idle {
    /// The idle stop is ending the run `uid`'s process now: the end it files is that stop's.
    pub(crate) fn stops(&self, uid: &str) -> bool {
        lock(&self.stopping).contains(uid)
    }
}

fn lock<T>(held: &Mutex<T>) -> MutexGuard<'_, T> {
    held.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

impl Daemon {
    /// Stop the process of every run that has been quiet for [`QUIET`] at `now`, the time of this pass, on the
    /// liveness tick. A run's quiet begins at the first pass that finds it idle, and again after any activity.
    pub(crate) async fn stop_idle_runs(self: &Arc<Self>, now: Instant) {
        if self.sandbox.get().is_some() {
            return;
        }
        let rows = match self.db.list_sessions().await {
            Ok(rows) => rows,
            Err(err) => {
                crate::log_error!("could not read the runs to stop the idle ones: {err:#}");
                return;
            }
        };
        let mut quiet = HashMap::new();
        let mut stops = tokio::task::JoinSet::new();
        for row in rows
            .into_iter()
            .filter(|row| row.lifecycle == Lifecycle::Live)
        {
            let Some(standing) = self.idle_at(&row, "").await else {
                continue;
            };
            let since = match lock(&self.idle.since).get(&row.session_uid) {
                Some((since, before)) if *before == standing => *since,
                _ => now,
            };
            if now.saturating_duration_since(since) >= QUIET {
                let (daemon, uid, standing) =
                    (Arc::clone(self), row.session_uid.clone(), standing.clone());
                stops.spawn(async move { daemon.stop_idle_run(&uid, standing).await });
            }
            quiet.insert(row.session_uid, (since, standing));
        }
        *lock(&self.idle.since) = quiet;
        while stops.join_next().await.is_some() {}
    }

    /// What the live run `row` stands at while it is idle: its link attached and its replay read, no turn, no open
    /// card, no shell in use, no move stopping it, nothing filed that holds it
    /// ([`crate::store::Store::idle_stoppable`]), and nothing a command left running: in the host's own
    /// group, which stopping the run ends, or in one a Codex command had. `sending`, the message being sent now, is no
    /// message waiting. `None` when it is not, or cannot be told.
    pub(crate) async fn idle_at(
        &self,
        row: &crate::store::SessionRow,
        sending: &str,
    ) -> Option<Standing> {
        let uid = &row.session_uid;
        // Read first, so anything filed while the rest is read changes the next standing.
        let standing = Standing {
            host: self.db.watched_host(uid.clone()).await.ok()??.host.pid,
            seq: self.db.max_seq(uid.clone()).await.ok()?,
            printed: self.terminals.printed(uid),
        };
        let idle = row.lifecycle == Lifecycle::Live
            && self.has_host_link(uid).await
            && !self.replaying(uid).await
            && !self.moves.stops(uid)
            && !self.terminals.in_use(uid)
            && self
                .db
                .idle_stoppable(uid.clone(), sending.to_string())
                .await
                .unwrap_or(false)
            && !self.may_be_working(row).await
            && !self.codex_left_running(uid).await
            && !protocol::proc_identity::group_left_running(standing.host);
        idle.then_some(standing)
    }

    /// End the process of the run `uid`, if it still stands idle at `standing` once nothing else can reach it: its
    /// control gate and its move gate are held until the process has ended, so a message that comes meanwhile waits and
    /// then relaunches the run. One of them held already is a message, a setting, a move, a rewind or a handoff under
    /// way, so the run is left for the next pass. The run reads `live` until its end is filed, as one whose process
    /// ended by itself.
    async fn stop_idle_run(self: &Arc<Self>, uid: &str, standing: Standing) {
        let Ok(_control) = self.session_control_gate(uid).await.try_write_owned() else {
            return;
        };
        let Ok(_moving) = self.move_gate(uid).await.try_lock_owned() else {
            return;
        };
        let Ok(Some(row)) = self.db.get_session(uid.to_string()).await else {
            return;
        };
        if self.idle_at(&row, "").await != Some(standing) {
            return;
        }
        let deadline = tokio::time::Instant::now() + ENDS_WITHIN;
        if self.stop_marked(uid, deadline).await == Some(true) {
            crate::log_info!("{uid}: idle for 30 minutes; its process was stopped");
        } else {
            crate::log_info!("{uid}: idle for 30 minutes; its process did not end when stopped");
        }
    }

    /// Stop the process of the run `uid`, whose move gate is held, marked so that its end is an ordinary ended
    /// process. `None` when it could not be told to stop, else whether it ended by `deadline`.
    pub(crate) async fn stop_marked(
        self: &Arc<Self>,
        uid: &str,
        deadline: tokio::time::Instant,
    ) -> Option<bool> {
        lock(&self.idle.stopping).insert(uid.to_string());
        let ended = match self.stop_through_link(uid).await {
            true => Some(crate::switch::ended_for_move(self, uid, deadline).await),
            false => None,
        };
        lock(&self.idle.stopping).remove(uid);
        ended
    }
}
