//! What may ring a phone, and what may not.
//!
//! Two independent gates, both answering the owner's rule — *push only when
//! there is a change while I am away*:
//!
//!   * **The seen-filter** is per device: a phone that received an event over
//!     its live socket has seen it, and ringing it later about the same fact
//!     is noise. Fed by the WebSocket layer after every successful send —
//!     never before, because "written to the socket" is the only delivery this
//!     side can attest — and consulted at push-dispatch time.
//!   * **The quiet-state ticket** is per session: a run is in one quiet state
//!     at a time, so a new one retires the run's older quiet-state push, held
//!     or in its grace, and the run demonstrably moving retires one still
//!     waiting — it never rings a state the run has left. Moving is a turn
//!     starting ([`PushGate::note_progress`]), and a decision or a turn end, whose
//!     admissions take the same step ([`PushGate::admit_decision`],
//!     [`PushGate::admit_turn_end`]).
//!
//! Permission requests are not quiet states: a second approval is a second
//! decision, always news, and each card rings once.
//!
//! In memory only, on purpose. A subscribe reseeds delivery from the client's
//! own `after_seq`, and the cost of a daemon restart is at most one repeated
//! ring for a state that predates it — not worth a table.

use std::collections::{HashMap, HashSet};
use std::sync::Mutex;
use std::time::Duration;

/// How long a push waits before it is dispatched, so a state the run leaves at once is never
/// rung: a turn that ends and another that starts inside it, or a card answered inside it.
pub const GRACE: Duration = Duration::from_millis(400);

/// What a scheduled push captures at gating time and re-checks at dispatch,
/// so the grace window cannot deliver a fact the world has moved past.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Ticket {
    session_epoch: u64,
    progress_epoch: u64,
}

struct EpochsState {
    /// Monotonic counter so a deleted-and-recreated `session_uid` can never
    /// collide with a pre-eviction ticket (even when `heed_progress` is false).
    next_session_epoch: u64,
    /// Active session_uid -> (session_epoch, progress_epoch).
    by_session: HashMap<String, (u64, u64)>,
}

impl Default for EpochsState {
    fn default() -> Self {
        Self {
            next_session_epoch: 1,
            by_session: HashMap::new(),
        }
    }
}

impl EpochsState {
    fn entry_or_allocate(&mut self, session_uid: &str) -> &mut (u64, u64) {
        if !self.by_session.contains_key(session_uid) {
            let epoch = self.next_session_epoch;
            self.next_session_epoch = self.next_session_epoch.wrapping_add(1);
            if self.next_session_epoch == 0 {
                self.next_session_epoch = 1;
            }
            self.by_session.insert(session_uid.to_string(), (epoch, 0));
        }
        self.by_session
            .get_mut(session_uid)
            .expect("inserted above")
    }
}

/// **Lock order: `epochs` → `permission` → `delivered`.** Every compound
/// operation acquires in that order and holds what it needs simultaneously,
/// which is what makes the gate's promises *constructive* rather than
/// probabilistic: admission reads its ticket under the same guard that bumps
/// the epoch, so progress cannot slip between them; the dispatch-time validity
/// check and exclusion snapshot share one guard pair with eviction, so a delete
/// can never be half-visible — either the push sees the old epoch with the
/// watermarks intact, or the new epoch and drops.
pub struct PushGate {
    /// device_id -> session_uid -> highest seq written to that device's socket.
    delivered: Mutex<HashMap<String, HashMap<String, u64>>>,
    /// session_uid -> the cards that already rang.
    permission: Mutex<HashMap<String, HashSet<String>>>,
    /// Active session epochs and monotonic counter; evicted sessions are removed
    /// rather than retained as tombstones.
    epochs: Mutex<EpochsState>,
    /// Generation bumped whenever a ticket, card, or session state changes so
    /// held push dispatch tasks wake immediately instead of polling at 1 Hz.
    changes: tokio::sync::watch::Sender<u64>,
    /// A test's hold on every push's grace ([`PushGate::hold_grace`]): each grace taken while
    /// it is held ends when the test ends it, not after [`GRACE`].
    #[cfg(test)]
    held: Mutex<Option<tokio::sync::watch::Receiver<u64>>>,
}

impl Default for PushGate {
    fn default() -> Self {
        let (changes, _) = tokio::sync::watch::channel(0);
        Self {
            delivered: Mutex::default(),
            permission: Mutex::default(),
            epochs: Mutex::default(),
            changes,
            #[cfg(test)]
            held: Mutex::default(),
        }
    }
}

/// A test's hold on the gate's grace: [`GraceHold::end`] ends every grace taken so far.
#[cfg(test)]
pub struct GraceHold(tokio::sync::watch::Sender<u64>);

#[cfg(test)]
impl GraceHold {
    pub fn end(&self) {
        self.0.send_modify(|ended| *ended += 1);
    }
}

/// A quiet state's ticket, past the run's older one: see the module notes.
fn quiet_ticket(epochs: &mut EpochsState, session_uid: &str) -> Ticket {
    let entry = epochs.entry_or_allocate(session_uid);
    entry.1 = entry.1.wrapping_add(1);
    Ticket {
        session_epoch: entry.0,
        progress_epoch: entry.1,
    }
}

impl PushGate {
    pub fn new() -> Self {
        Self::default()
    }

    /// Subscribe to ticket/card/session invalidation notifications so held push
    /// tasks wake on state transitions rather than polling periodically.
    pub fn subscribe_changes(&self) -> tokio::sync::watch::Receiver<u64> {
        self.changes.subscribe()
    }

    /// Wake held push dispatch tasks to re-check whether their ticket and card
    /// still stand.
    pub fn notify_change(&self) {
        self.changes.send_modify(|gen| *gen = gen.wrapping_add(1));
    }

    /// Test hook: current map sizes `(epochs, permission, delivered)`.
    #[cfg(test)]
    pub fn tracked_counts(&self) -> (usize, usize, usize) {
        let epochs = self.epochs.lock().unwrap().by_session.len();
        let permission = self.permission.lock().unwrap().len();
        let delivered = self.delivered.lock().unwrap().len();
        (epochs, permission, delivered)
    }

    /// The grace a push admitted now waits out before it is dispatched: [`GRACE`] from when its
    /// dispatch task starts, or, while a test holds the gate's grace, until the test next ends
    /// it. A test's hold is read at admission, so ending it cannot race the task's start.
    pub fn grace(&self) -> impl std::future::Future<Output = ()> + Send + 'static {
        #[cfg(test)]
        let held = self.held.lock().unwrap().clone().map(|mut ended| {
            let at = *ended.borrow_and_update();
            (ended, at)
        });
        async move {
            #[cfg(test)]
            if let Some((mut ended, at)) = held {
                let _ = ended.wait_for(|now| *now > at).await;
                return;
            }
            tokio::time::sleep(GRACE).await;
        }
    }

    /// Hold every push's grace until the test ends it ([`GraceHold::end`]), so a test orders
    /// what happens inside the grace itself rather than racing the clock.
    #[cfg(test)]
    pub fn hold_grace(&self) -> GraceHold {
        let (end, ended) = tokio::sync::watch::channel(0);
        *self.held.lock().unwrap() = Some(ended);
        GraceHold(end)
    }

    /// A frame reached this device. Monotonic: a second connection replaying
    /// from an older watermark must not un-see what the first delivered.
    pub fn note_delivered(&self, device_id: &str, session_uid: &str, seq: u64) {
        let mut delivered = self.delivered.lock().unwrap();
        if let Some(per_session) = delivered.get_mut(device_id) {
            if let Some(entry) = per_session.get_mut(session_uid) {
                if seq > *entry {
                    *entry = seq;
                }
                return;
            }
            per_session.insert(session_uid.to_string(), seq);
            return;
        }
        let mut per_session = HashMap::new();
        per_session.insert(session_uid.to_string(), seq);
        delivered.insert(device_id.to_string(), per_session);
    }

    /// The run demonstrably moved — a turn started. Any quiet-state push still
    /// waiting out its grace is stale and must not ring: the wait it announces is
    /// over.
    pub fn note_progress(&self, session_uid: &str) {
        let changed = {
            let mut epochs = self.epochs.lock().unwrap();
            if let Some(entry) = epochs.by_session.get_mut(session_uid) {
                entry.1 = entry.1.wrapping_add(1);
                true
            } else {
                false
            }
        };
        if changed {
            self.notify_change();
        }
    }

    /// The dispatch step, whole: either the ticket still stands and here are
    /// the devices that must not ring, or the world moved and the push dies.
    /// Check and snapshot share one guard pair with `evict_session`, so an
    /// eviction is never half-visible — the sequence "validity passes, then
    /// eviction empties the watermarks, then the snapshot reads them empty"
    /// cannot be scheduled.
    pub fn exclusions_if_valid(
        &self,
        session_uid: &str,
        ticket: Ticket,
        heed_progress: bool,
        seq: u64,
    ) -> Option<Vec<String>> {
        let epochs = self.epochs.lock().unwrap();
        let delivered = self.delivered.lock().unwrap();
        let &(session_epoch, progress_epoch) = epochs.by_session.get(session_uid)?;
        if session_epoch != ticket.session_epoch {
            return None;
        }
        if heed_progress && progress_epoch != ticket.progress_epoch {
            return None;
        }
        Some(
            delivered
                .iter()
                .filter(|(_, sessions)| sessions.get(session_uid).is_some_and(|&s| s >= seq))
                .map(|(device, _)| device.clone())
                .collect(),
        )
    }

    /// **A turn ended, and that is both the movement and the news — one
    /// transition.**
    ///
    /// It arrives exactly once per turn. A quiet-state push still sitting out
    /// its dispatch grace is describing a wait this turn's end has ended, and the
    /// moved epoch kills it; the next turn to finish is news again.
    ///
    /// Taken under one guard for the reason [`admit_decision`](Self::admit_decision)
    /// is: read apart, a `note_progress` from some other transition landing between
    /// the bump and the admission folds into this ticket, so the progress that
    /// exists to cancel this push arrives just too early to.
    ///
    /// What the ticket does *not* promise is that this push will ring: a later
    /// turn ending inside the dispatch grace bumps the epoch again and supersedes
    /// it, which is the same coalescing every quiet-state push on either agent's
    /// path is subject to — see [`crate::state::Daemon::push_turn_complete`].
    pub fn admit_turn_end(&self, session_uid: &str) -> Ticket {
        let ticket = {
            let mut epochs = self.epochs.lock().unwrap();
            quiet_ticket(&mut epochs, session_uid)
        };
        self.notify_change();
        ticket
    }

    /// **A decision arrived, and the run moved to meet it — one transition.**
    ///
    /// Recording progress and admitting the card are the same event and are
    /// taken under the same guard, so the progress that cancels an older
    /// quiet-state push cannot land between them. `None` means this card already
    /// rang: one decision deserves one ring.
    pub fn admit_decision(&self, session_uid: &str, card: &str) -> Option<Ticket> {
        let ticket = {
            let mut epochs = self.epochs.lock().unwrap();
            let mut permission = self.permission.lock().unwrap();
            let entry = epochs.entry_or_allocate(session_uid);
            entry.1 = entry.1.wrapping_add(1);
            let ticket = Ticket {
                session_epoch: entry.0,
                progress_epoch: entry.1,
            };
            permission
                .entry(session_uid.to_string())
                .or_default()
                .insert(card.to_string())
                .then_some(ticket)
        };
        self.notify_change();
        ticket
    }

    /// A deleted or pruned run has nothing left to ring about — including any
    /// push still waiting out its dispatch grace. The epoch guard is held
    /// across the whole teardown (see the lock-order note on the struct):
    /// `exclusions_if_valid` holding the same guard therefore sees either the
    /// world before this line or the world after it, never the middle.
    pub fn evict_session(&self, session_uid: &str) {
        {
            let mut epochs = self.epochs.lock().unwrap();
            epochs.by_session.remove(session_uid);
            self.permission.lock().unwrap().remove(session_uid);
            let mut delivered = self.delivered.lock().unwrap();
            for sessions in delivered.values_mut() {
                sessions.remove(session_uid);
            }
            delivered.retain(|_, sessions| !sessions.is_empty());
        }
        self.notify_change();
    }

    /// A revoked device is nobody's push target and holds no watermarks.
    pub fn evict_device(&self, device_id: &str) {
        self.delivered.lock().unwrap().remove(device_id);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The exclusion list a fresh (still-valid) ticket sees: a new card's, named for `seq`.
    fn saw(gate: &PushGate, run: &str, seq: u64) -> Vec<String> {
        let ticket = gate.admit_decision(run, &format!("card-{seq}")).unwrap();
        gate.exclusions_if_valid(run, ticket, false, seq).unwrap()
    }

    #[test]
    fn delivery_is_monotonic_and_per_session() {
        let gate = PushGate::new();
        gate.note_delivered("phone", "run-a", 10);
        gate.note_delivered("phone", "run-a", 4);
        assert_eq!(saw(&gate, "run-a", 10), vec!["phone".to_string()]);
        assert!(
            saw(&gate, "run-a", 11).is_empty(),
            "an older replay must not un-see seq 10"
        );
        assert!(
            saw(&gate, "run-b", 1).is_empty(),
            "sessions do not share watermarks"
        );
    }

    #[test]
    fn each_approval_rings_once() {
        let gate = PushGate::new();
        assert!(
            gate.admit_decision("run", "card-1").is_some(),
            "the request rings"
        );
        assert!(
            gate.admit_decision("run", "card-1").is_none(),
            "the same card again is the same news"
        );
        assert!(
            gate.admit_decision("run", "card-2").is_some(),
            "a second decision is second news"
        );
    }

    /// A decision retires its run's quiet-state push still in its grace: the run
    /// moved to meet it.
    #[test]
    fn a_decision_retires_its_runs_waiting_quiet_push() {
        let gate = PushGate::new();
        let quiet = gate.admit_turn_end("run");
        assert!(gate.exclusions_if_valid("run", quiet, true, 1).is_some());
        assert!(gate.admit_decision("run", "card").is_some());
        assert_eq!(gate.exclusions_if_valid("run", quiet, true, 1), None);
    }

    /// The admission ticket is *of the admission moment*: progress landing
    /// after it must invalidate the dispatch, and eviction between the check
    /// and the snapshot cannot be half-seen — `exclusions_if_valid` refuses
    /// outright once the epoch moved.
    #[test]
    fn dispatch_sees_eviction_and_late_progress_whole() {
        let gate = PushGate::new();
        gate.note_delivered("phone", "run", 10);

        let ticket = gate.admit_turn_end("run");
        gate.note_progress("run");
        assert_eq!(
            gate.exclusions_if_valid("run", ticket, true, 5),
            None,
            "progress after admission cancels a quiet-state push"
        );

        let ticket = gate.admit_turn_end("run");
        gate.evict_session("run");
        assert_eq!(
            gate.exclusions_if_valid("run", ticket, false, 5),
            None,
            "eviction cancels even an approval push — never an empty exclusion list"
        );

        let ticket = gate.admit_turn_end("run");
        gate.note_delivered("phone", "run", 10);
        assert_eq!(
            gate.exclusions_if_valid("run", ticket, true, 5),
            Some(vec!["phone".to_string()]),
            "a standing ticket yields the exclusions in the same breath"
        );
    }

    #[test]
    fn eviction_forgets_a_session_everywhere() {
        let gate = PushGate::new();
        gate.note_delivered("phone", "run", 9);
        assert!(gate.admit_decision("run", "c1").is_some());
        gate.evict_session("run");
        assert!(
            gate.admit_decision("run", "c1").is_some(),
            "a fresh run starts fresh"
        );
        assert!(saw(&gate, "run", 1).is_empty());
    }

    #[test]
    fn a_revoked_device_is_forgotten() {
        let gate = PushGate::new();
        gate.note_delivered("phone", "run", 9);
        gate.evict_device("phone");
        assert!(saw(&gate, "run", 1).is_empty());
    }

    #[test]
    fn eviction_releases_epoch_entries_and_monotonic_epoch_rejects_readmitted_stale_tickets() {
        let gate = PushGate::new();
        let before = gate.admit_decision("run", "c1").unwrap();
        gate.evict_session("run");
        assert_eq!(
            gate.exclusions_if_valid("run", before, false, 1),
            None,
            "eviction invalidates pre-eviction approval tickets"
        );
        assert_eq!(gate.tracked_counts(), (0, 0, 0));

        // Same session_uid re-admitted after eviction gets a strictly newer session_epoch.
        let after = gate.admit_decision("run", "c1").unwrap();
        assert_eq!(
            gate.exclusions_if_valid("run", before, false, 1),
            None,
            "pre-eviction approval ticket must stay invalid even after same-uid re-admission"
        );
        assert!(
            gate.exclusions_if_valid("run", after, false, 1).is_some(),
            "post-readmission ticket stands"
        );
        gate.evict_session("run");
        assert_eq!(gate.tracked_counts(), (0, 0, 0));

        // 1,000-session lifecycle soak leaves zero retained entries in epochs/permission/delivered.
        for i in 0..1_000usize {
            let uid = format!("run-{i}");
            gate.note_delivered("phone-1", &uid, 5);
            let _ = gate.admit_turn_end(&uid);
            let _ = gate.admit_decision(&uid, "card-1");
            gate.note_progress(&uid);
            gate.evict_session(&uid);
        }
        assert_eq!(
            gate.tracked_counts(),
            (0, 0, 0),
            "eviction must leave zero tombstones across epochs, permission, and delivered"
        );
    }
}
