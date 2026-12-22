//! The async handle to the event log.
//!
//! [`crate::store::Store`] is synchronous and does real disk I/O. Calling it
//! from an `async fn` therefore blocks a Tokio worker for the whole of a
//! `fsync`, a `BEGIN IMMEDIATE` that has to wait, or a `SELECT` that misses the
//! page cache. With `rt-multi-thread` there are as many workers as cores, so a
//! handful of concurrent slow queries stops *everything* — the WebSocket
//! listener, the local socket, the timers — not just the caller. The store's own
//! `busy_timeout` is 5 seconds, which is the worst case: five seconds of a dead
//! runtime, from a database another process happened to be holding.
//!
//! This type is the boundary. Every method hands the work to `spawn_blocking`,
//! where waiting is what the thread is for, and awaits the result. The store
//! stays synchronous because that is what a blocking pool wants to call, and
//! because the tests and the sync `cc`-facing paths have no runtime to defer to.
//!
//! **What this does not change.** The store still allocates `seq` inside one
//! `BEGIN IMMEDIATE` against a single writer connection, and the caller still
//! holds its per-session publish gate across the await. Moving *where* the work
//! runs does not move *when* it is ordered: a `spawn_blocking` call is awaited
//! to completion before the caller proceeds, so append-then-publish is the same
//! sequence it was, one thread further out.
//!
//! **Cancellation.** A `spawn_blocking` task cannot be cancelled — dropping the
//! future lets the closure run to completion and discards the result. That is
//! the correct behaviour here and not a compromise: a commit that has begun must
//! finish, and a client disconnecting mid-request must not leave a half-written
//! transaction. The one consequence worth stating is that the *result* of such a
//! call is lost, which is why nothing here treats "the future was dropped" as
//! evidence that the write did not happen.

use std::sync::Arc;

use anyhow::{Context, Result};
use protocol::event::{Event, Lifecycle, PendingEvent, Source};
use protocol::pairing::DeviceSummary;
use protocol::ws::AnswerOutcome;

use crate::store::{
    AnswerClaim, CodexPendingApprovalRow, DeviceLookup, DeviceRow, LedgerWrite, PairingConsume,
    PendingApprovalRow, PrunedSession, SessionRow, Store, TextClaim, TokenAuth,
};

#[derive(Clone)]
pub struct Db {
    store: Arc<Store>,
}

impl Db {
    pub fn new(store: Arc<Store>) -> Db {
        Db { store }
    }

    /// The synchronous store underneath.
    ///
    /// For the paths that genuinely have no runtime — the startup integrity
    /// check before any task exists, and the tests. Deliberately named so that
    /// reaching for it from an `async fn` reads as the mistake it would be.
    #[cfg(test)]
    pub fn blocking(&self) -> &Arc<Store> {
        &self.store
    }

    /// Run one store operation on the blocking pool.
    ///
    /// The closure takes `&Store` rather than capturing it, so no call site can
    /// accidentally hold a `MutexGuard` past the end of the operation.
    pub(crate) async fn run<T, F>(&self, operation: F) -> Result<T>
    where
        F: FnOnce(&Store) -> Result<T> + Send + 'static,
        T: Send + 'static,
    {
        let store = Arc::clone(&self.store);
        tokio::task::spawn_blocking(move || operation(&store))
            .await
            // A panic inside a store operation is a bug, and the honest report
            // is an error the caller can act on rather than a poisoned lock
            // discovered somewhere unrelated later.
            .context("a database operation panicked")?
    }
}

/// Generate the async twins.
///
/// A macro rather than forty hand-written wrappers, because forty
/// hand-written wrappers is forty chances to await the wrong method. Arguments
/// are owned (`String`, not `&str`) because the closure outlives the call.
macro_rules! db_ops {
    ($(
        $(#[$meta:meta])*
        fn $name:ident ( $($arg:ident : $ty:ty),* $(,)? ) -> $ret:ty;
    )*) => {
        impl Db {
            $(
                $(#[$meta])*
                pub async fn $name(&self $(, $arg: $ty)*) -> Result<$ret> {
                    self.run(move |store| store.$name($(db_ops!(@pass $arg)),*)).await
                }
            )*
        }
    };
    // Owned values are passed by reference to the store, which takes `&str` and
    // `&T` throughout. One `&` here rather than a borrow at every call site.
    (@pass $arg:ident) => { &$arg };
}

db_ops! {
    fn has_slot_cleanup() -> bool;
    fn resume_home(root: std::path::PathBuf, agent: protocol::agent::AgentKind, uid: String) -> crate::accounts::spread::ResumeHome;
    /// Append one fact. `None` means it was a duplicate.
    fn append_event(pending: PendingEvent) -> Option<Event>;
    fn merge_receipt(session_uid: String, outcome: String) -> Option<String>;
    fn max_seq(session_uid: String) -> u64;
    /// A run's messages for a brief ([`Store::conversation`]).
    fn conversation(session_uid: String) -> (u64, Vec<(String, serde_json::Value)>);
    /// How a run's first turn ended ([`Store::first_turn_clean`]).
    fn first_turn_clean(session_uid: String) -> Option<bool>;
    fn untold_commits(session_uid: String) -> Vec<(u64, String, u64)>;
    fn commits_told(session_uid: String, request_id: String, through: u64) -> ();
    /// Each run's title ([`Store::run_titles`]).
    fn run_titles() -> std::collections::HashMap<String, String>;
    /// A run's title while it is its first message's own ([`Store::seed_title`]).
    fn seed_title(session_uid: String) -> Option<String>;
    /// Put an AI's title over a run's first-message title ([`Store::set_ai_title`]).
    fn set_ai_title(session_uid: String, title: String) -> bool;
    /// The archived runs ([`Store::archived_runs`]).
    fn archived_runs() -> std::collections::HashSet<String>;
    /// Record a run archived while it has ended ([`Store::begin_archive`]).
    fn begin_archive(session_uid: String) -> bool;
    /// Take that record back ([`Store::undo_archive`]).
    fn undo_archive(session_uid: String) -> ();
    /// Take back the records of unfinished archives ([`Store::undo_unfinished_archives`]).
    fn undo_unfinished_archives() -> usize;
    /// Whether a run's process has begun no turn ([`Store::no_turn_begun`]).
    fn no_turn_begun(session_uid: String) -> bool;
    /// Whether something a run's process started is at work beyond its turn ([`Store::at_work`]).
    fn at_work(session_uid: String) -> bool;
    /// Whether what is filed of a live run lets the idle stop end its process ([`Store::idle_stoppable`]).
    fn idle_stoppable(session_uid: String, sending: String) -> bool;
    /// Keep a run's repository ([`Store::keep_run_repo`]).
    fn keep_run_repo(session_uid: String, cwd: String, repo: protocol::event::RepoFact) -> ();
    /// Each run's repository ([`Store::run_repos`]).
    fn run_repos() -> std::collections::HashMap<String, (String, protocol::event::RepoFact)>;
    /// Keep the branch last read in a run's folder ([`Store::keep_run_branch`]).
    fn keep_run_branch(session_uid: String, cwd: String, branch: Option<String>) -> ();
    /// Each run's branch as last read ([`Store::run_branches`]).
    fn run_branches() -> std::collections::HashMap<String, (String, Option<String>)>;
    /// Keep a run as started by another session ([`Store::keep_started_session`]).
    fn keep_started_session(session_uid: String, main_uid: String, branch: String, title: String) -> ();
    /// Note that a started run is coming home from its sandbox ([`Store::keep_coming_home`]).
    fn keep_coming_home(session_uid: String) -> bool;
    /// The runs a session started ([`Store::started_from`]).
    fn started_from(main_uid: String) -> Vec<String>;
    /// A started run's start ([`Store::started_session`]).
    fn started_session(session_uid: String) -> Option<crate::store::StartedSession>;
    /// The session each started run was started by ([`Store::started_sessions`]).
    fn started_sessions() -> std::collections::HashMap<String, (String, String)>;
    fn filed_event(session_uid: String, source: Source, source_event_id: String) -> Option<(u64, Option<String>)>;
    /// Whether a run filed a stopped `send_not_sent` for a message ([`Store::stopped_send`]).
    fn stopped_send(session_uid: String, request_id: String) -> bool;
    fn session_facts(session_uid: String) -> protocol::facts::SessionFacts;
    /// The settings Codex last named for a Codex run's thread, as filed.
    fn newest_codex_settings(session_uid: String) -> Option<serde_json::Value>;
    fn get_session(session_uid: String) -> Option<SessionRow>;
    fn find_session(reference: String) -> Option<SessionRow>;
    fn list_sessions() -> Vec<SessionRow>;
    fn projects() -> Vec<crate::store::ProjectRow>;
    fn folder_trust(path: String) -> Option<protocol::host::Trust>;
    fn set_folder_trust(path: String, trust: protocol::host::Trust) -> ();
    fn forget_folder_trust(path: String) -> bool;
    fn folder_trusts() -> Vec<protocol::ws::FolderAnswer>;
    fn list_pending_approvals() -> Vec<PendingApprovalRow>;
    fn open_start_asks() -> Vec<(String, String)>;
    /// File one Codex approval card **and** the `ApprovalRequest` it stands
    /// behind, in one commit. Idempotent on the item, so a re-delivered request
    /// rebinds the card it already raised instead of minting a second.
    fn raise_codex_pending_approval(
        row: CodexPendingApprovalRow,
        pending: PendingEvent,
    ) -> crate::store::CodexCardRaise;
    /// Every open Codex card for one run, with the identity retirement queries.
    fn codex_pending_approvals(session_uid: String) -> Vec<CodexPendingApprovalRow>;
    fn claim_answer(claim: AnswerClaim) -> ();
    fn unresolved_answer_claims() -> Vec<AnswerClaim>;
    fn find_device(needle: String) -> DeviceLookup;
    fn device_by_token_hash(token_hash: String) -> TokenAuth;
    fn device_is_active(device_id: String) -> bool;
    /// Where this device's token is registered, or `None` when it has none.
    fn push_environment_for(device_id: String) -> Option<String>;
    /// One device's push registration, or `None` when it has nothing to offer.
    /// The per-device form of [`crate::store::Store::push_targets`], and the
    /// read behind the authorization re-check a push worker makes before each
    /// transport attempt — which is about one device id and must not pay for
    /// the whole fleet.
    fn push_target_for(device_id: String) -> Option<crate::store::PushRegistration>;
    fn mail_context(session_uid: String, message_id: String) -> Option<String>;
    fn read_mail(offer: String) -> usize;
    fn release_mail(offer: String) -> ();
    fn refuse_offered_mail(offer: String) -> usize;
    fn mail_state_changes() -> Vec<(String, String, String)>;
    fn recover_mail() -> usize;
    fn end_mail(session_uid: String) -> usize;
    fn sent_mail_computer(message_id: String) -> Option<String>;
    fn unsent_mail() -> Vec<crate::store::SentMail>;
    fn untold_mail() -> Vec<crate::store::UntoldMail>;
    fn release_mail_wake(session_uid: String) -> ();
    fn mail_runs() -> Vec<(SessionRow, u32)>;
    fn mail_resumes(session_uid: String) -> bool;
    fn orphan_event_count() -> u64;
}

// The operations whose signatures do not fit the macro's one shape: more than
// one reference kind, a non-`Result` return, or a borrow the store takes by
// value. Written out rather than bent into the macro, because a macro contorted
// to fit every case is harder to read than the six functions it saves.
impl Db {
    #[allow(dead_code)] // Used in tests; Backlog uses events_after_visible_with_watermark.
    pub async fn events_after(
        &self,
        session_uid: String,
        after_seq: u64,
        limit: u32,
    ) -> Result<Vec<Event>> {
        self.run(move |store| store.events_after(&session_uid, after_seq, limit))
            .await
    }

    pub async fn events_after_visible_with_watermark(
        &self,
        session_uid: String,
        after_seq: u64,
        limit: u32,
    ) -> Result<(Vec<Event>, u64)> {
        self.run(move |store| {
            store.events_after_visible_with_watermark(&session_uid, after_seq, limit)
        })
        .await
    }

    pub async fn events_before(
        &self,
        session_uid: String,
        before_seq: u64,
        limit: u32,
    ) -> Result<Vec<Event>> {
        self.run(move |store| store.events_before(&session_uid, before_seq, limit))
            .await
    }

    pub async fn events_before_visible(
        &self,
        session_uid: String,
        before_seq: u64,
        limit: u32,
    ) -> Result<Vec<Event>> {
        self.run(move |store| store.events_before_visible(&session_uid, before_seq, limit))
            .await
    }

    pub async fn all_active_cuts(
        &self,
    ) -> Result<std::collections::HashMap<String, (u64, Vec<protocol::rewind::RewindCut>)>> {
        self.run(|store| store.all_active_cuts()).await
    }

    pub async fn editable_prompts(
        &self,
        uid: Option<String>,
    ) -> Result<std::collections::HashMap<String, Vec<u64>>> {
        self.run(move |store| store.editable_prompts(uid.as_deref()))
            .await
    }

    pub async fn all_hosted_rewindable_uids(&self) -> Result<std::collections::HashSet<String>> {
        self.run(|store| store.all_hosted_rewindable_uids()).await
    }

    pub async fn get_prompt_checkpoint(
        &self,
        session_uid: String,
        prompt_seq: u64,
    ) -> Result<Option<crate::store_rewind::PromptCheckpointRow>> {
        self.run(move |store| store.get_prompt_checkpoint(&session_uid, prompt_seq))
            .await
    }

    pub async fn active_cuts(
        &self,
        session_uid: String,
    ) -> Result<Vec<protocol::rewind::RewindCut>> {
        self.run(move |store| store.active_cuts(&session_uid)).await
    }

    pub async fn rewind_epoch(&self, session_uid: String) -> Result<u64> {
        self.run(move |store| store.rewind_epoch(&session_uid))
            .await
    }

    pub async fn has_visible_user_message_before(
        &self,
        session_uid: String,
        before_seq: u64,
    ) -> Result<bool> {
        self.run(move |store| store.has_visible_user_message_before(&session_uid, before_seq))
            .await
    }

    pub async fn session_facts_before(
        &self,
        session_uid: String,
        before_seq: u64,
    ) -> Result<protocol::facts::SessionFacts> {
        self.run(move |store| store.session_facts_before(&session_uid, before_seq))
            .await
    }

    pub async fn claude_account_candidate_ids(&self, session_uid: String) -> Result<Vec<String>> {
        self.run(move |store| store.claude_account_candidate_ids(&session_uid))
            .await
    }

    pub async fn hosted_rewind_info(
        &self,
        session_uid: String,
    ) -> Result<Option<crate::store_rewind::HostedRewindInfo>> {
        self.run(move |store| store.hosted_rewind_info(&session_uid))
            .await
    }

    pub async fn begin_rewind_relaunch(
        &self,
        session_uid: String,
        start: String,
        account: Option<crate::accounts::AccountEnv>,
    ) -> Result<bool> {
        self.run(move |store| {
            store.begin_rewind_relaunch(
                &session_uid,
                &start,
                account.as_ref().map(|a| a.row_and_slot()),
            )
        })
        .await
    }

    pub async fn restore_run_host_start(
        &self,
        session_uid: String,
        expected_start_uuid: String,
        prior_start: String,
    ) -> Result<bool> {
        self.run(move |store| {
            store.restore_run_host_start(&session_uid, &expected_start_uuid, &prior_start)
        })
        .await
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn begin_rewind_op(
        &self,
        op_id: String,
        session_uid: String,
        request_id: String,
        target_prompt_seq: u64,
        cut: protocol::rewind::RewindCut,
        expected_epoch: u64,
        now: String,
    ) -> Result<crate::store_rewind::RewindOpClaim> {
        self.run(move |store| {
            store.begin_rewind_op(
                &op_id,
                &session_uid,
                &request_id,
                target_prompt_seq,
                cut,
                expected_epoch,
                &now,
            )
        })
        .await
    }

    pub async fn update_rewind_op_state(
        &self,
        op_id: String,
        state: crate::store_rewind::RewindOpState,
        error: Option<String>,
        now: String,
    ) -> Result<()> {
        self.run(move |store| store.update_rewind_op_state(&op_id, state, error.as_deref(), &now))
            .await
    }

    pub async fn set_rewind_op_edited_prompt(
        &self,
        op_id: String,
        edited_prompt: String,
    ) -> Result<()> {
        self.run(move |store| store.set_rewind_op_edited_prompt(&op_id, &edited_prompt))
            .await
    }

    pub async fn clear_rewind_op_edited_prompt(&self, op_id: String) -> Result<()> {
        self.run(move |store| store.clear_rewind_op_edited_prompt(&op_id))
            .await
    }

    pub async fn pending_rewind_edits(&self) -> Result<Vec<(String, String, String)>> {
        self.run(|store| store.pending_rewind_edits()).await
    }

    pub async fn set_rewind_op_provider_state(
        &self,
        op_id: String,
        provider_state_json: String,
        now: String,
    ) -> Result<()> {
        self.run(move |store| {
            store.set_rewind_op_provider_state(&op_id, &provider_state_json, &now)
        })
        .await
    }

    pub async fn extend_rewind_op_cut_through(
        &self,
        op_id: String,
        through_seq: u64,
        now: String,
    ) -> Result<u64> {
        self.run(move |store| store.extend_rewind_op_cut_through(&op_id, through_seq, &now))
            .await
    }

    pub async fn commit_rewind_op_with_cut(
        &self,
        op_id: String,
        now: String,
    ) -> Result<crate::store_rewind::RewindOpRow> {
        self.run(move |store| store.commit_rewind_op_with_cut(&op_id, &now))
            .await
    }

    pub async fn get_rewind_op(
        &self,
        op_id: String,
    ) -> Result<Option<crate::store_rewind::RewindOpRow>> {
        self.run(move |store| store.get_rewind_op(&op_id)).await
    }

    pub async fn get_rewind_op_by_request(
        &self,
        session_uid: String,
        request_id: String,
    ) -> Result<Option<crate::store_rewind::RewindOpRow>> {
        self.run(move |store| store.get_rewind_op_by_request(&session_uid, &request_id))
            .await
    }

    pub async fn list_inflight_rewind_ops(&self) -> Result<Vec<crate::store_rewind::RewindOpRow>> {
        self.run(|store| store.list_inflight_rewind_ops()).await
    }

    pub async fn set_lifecycle(&self, session_uid: String, lifecycle: Lifecycle) -> Result<()> {
        self.run(move |store| store.set_lifecycle(&session_uid, lifecycle))
            .await
    }

    pub async fn advance_lifecycle(
        &self,
        session_uid: String,
        from: Lifecycle,
        to: Lifecycle,
    ) -> Result<bool> {
        self.run(move |store| store.advance_lifecycle(&session_uid, from, to))
            .await
    }

    pub async fn record_hosted_thread(
        &self,
        session_uid: String,
        thread_id: String,
    ) -> Result<bool> {
        self.run(move |store| store.record_hosted_thread(&session_uid, &thread_id))
            .await
    }

    pub async fn replace_unsaid_thread(
        &self,
        session_uid: String,
        thread_id: String,
    ) -> Result<bool> {
        self.run(move |store| store.replace_unsaid_thread(&session_uid, &thread_id))
            .await
    }

    pub async fn hosted_run_for_request(
        &self,
        request_id: String,
    ) -> Result<Option<crate::store::HostedRun>> {
        self.run(move |store| store.hosted_run_for_request(&request_id))
            .await
    }

    pub async fn begin_run(
        &self,
        row: SessionRow,
        request_id: String,
        start: Option<String>,
        account: Option<crate::accounts::AccountEnv>,
    ) -> Result<Option<crate::store::HostedRun>> {
        self.run(move |store| {
            store.begin_run(
                &row,
                &request_id,
                start.as_deref(),
                account.as_ref().map(|a| a.row_and_slot()),
            )
        })
        .await
    }

    pub async fn record_host(
        &self,
        session_uid: String,
        host: protocol::proc_identity::ProcessIdentity,
        boot: Option<protocol::proc_identity::BootIdentity>,
    ) -> Result<()> {
        self.run(move |store| store.record_host(&session_uid, &host, boot))
            .await
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn end_hosted_run(
        &self,
        session_uid: String,
        host: protocol::proc_identity::ProcessIdentity,
        cursor: Option<u64>,
        from: Lifecycle,
        to: Lifecycle,
        cut: Option<crate::store::CutTurn>,
        end: PendingEvent,
    ) -> Result<Option<Vec<Event>>> {
        self.run(move |store| {
            store.end_hosted_run(&session_uid, &host, cursor, from, to, cut.as_ref(), &end)
        })
        .await
    }

    pub async fn watched_hosts(&self) -> Result<Vec<crate::store::WatchedHost>> {
        self.run(|store| store.watched_hosts()).await
    }

    pub async fn watched_host(
        &self,
        session_uid: String,
    ) -> Result<Option<crate::store::WatchedHost>> {
        self.run(move |store| store.watched_host(&session_uid))
            .await
    }

    pub async fn recorded_hosts(
        &self,
        agent: protocol::agent::AgentKind,
    ) -> Result<Vec<crate::store::WatchedHost>> {
        self.run(move |store| store.recorded_hosts(&agent)).await
    }

    pub async fn fail_unhosted_starts(&self) -> Result<usize> {
        self.run(|store| store.fail_unhosted_starts()).await
    }

    pub async fn any_starting(&self) -> Result<bool> {
        self.run(|store| store.any_starting()).await
    }

    pub async fn fail_codex_starts(&self) -> Result<(usize, Vec<crate::store::WatchedHost>)> {
        self.run(|store| store.fail_codex_starts()).await
    }

    pub async fn release_unsent(&self, session_uid: String, before: String) -> Result<()> {
        self.run(move |store| store.release_unsent(&session_uid, &before))
            .await
    }

    pub async fn recover_moves(&self) -> Result<()> {
        self.run(|store| store.recover_moves()).await
    }

    pub async fn codex_live_runs(&self) -> Result<Vec<crate::store::LiveCodexRun>> {
        self.run(|store| store.codex_live_runs()).await
    }

    pub async fn relaunchable(&self, session_uid: String) -> Result<bool> {
        self.run(move |store| store.relaunchable(&session_uid))
            .await
    }

    pub async fn begin_relaunch(
        &self,
        session_uid: String,
        account: Option<crate::accounts::AccountEnv>,
    ) -> Result<Option<crate::store::LiveCodexRun>> {
        self.run(move |store| {
            store.begin_relaunch(&session_uid, account.as_ref().map(|a| a.row_and_slot()))
        })
        .await
    }

    pub async fn undo_relaunch(
        &self,
        session_uid: String,
        old: Option<crate::store::WatchedHost>,
        launched: Option<protocol::proc_identity::ProcessIdentity>,
    ) -> Result<bool> {
        self.run(move |store| store.undo_relaunch(&session_uid, old.as_ref(), launched.as_ref()))
            .await
    }

    pub async fn claude_relaunch(
        &self,
        session_uid: String,
    ) -> Result<Option<crate::store::ClaudeRelaunch>> {
        self.run(move |store| store.claude_relaunch(&session_uid))
            .await
    }

    pub async fn begin_claude_relaunch(
        &self,
        session_uid: String,
        start: String,
        account: Option<crate::accounts::AccountEnv>,
    ) -> Result<bool> {
        self.run(move |store| {
            store.begin_claude_relaunch(
                &session_uid,
                &start,
                account.as_ref().map(|a| a.row_and_slot()),
            )
        })
        .await
    }

    pub async fn fail_hosted_start(
        &self,
        session_uid: String,
        host: protocol::proc_identity::ProcessIdentity,
        began: String,
    ) -> Result<bool> {
        self.run(move |store| store.fail_hosted_start(&session_uid, &host, &began))
            .await
    }

    pub async fn hosted_link(
        &self,
        session_uid: String,
    ) -> Result<Option<crate::store::HostedLink>> {
        self.run(move |store| store.hosted_link(&session_uid)).await
    }

    pub async fn commit_cursor(
        &self,
        session_uid: String,
        host: protocol::proc_identity::ProcessIdentity,
        seq: u64,
    ) -> Result<bool> {
        self.run(move |store| store.commit_cursor(&session_uid, &host, seq))
            .await
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn commit_outcome(
        &self,
        session_uid: String,
        host: protocol::proc_identity::ProcessIdentity,
        seq: u64,
        lifecycle: Lifecycle,
        initialize: Option<String>,
        events: Vec<PendingEvent>,
        send: Option<String>,
    ) -> Result<Option<Vec<Event>>> {
        self.run(move |store| {
            store.commit_outcome(
                &session_uid,
                &host,
                seq,
                lifecycle,
                initialize.as_deref(),
                &events,
                send.as_deref(),
            )
        })
        .await
    }

    pub async fn append_host_message(
        &self,
        session_uid: String,
        host: protocol::proc_identity::ProcessIdentity,
        seq: u64,
        events: Vec<PendingEvent>,
        notes: crate::store::RunNotes,
    ) -> Result<Option<Vec<Event>>> {
        self.run(move |store| store.append_host_message(&session_uid, &host, seq, &events, &notes))
            .await
    }

    pub async fn hosted_commands(
        &self,
        session_uid: String,
    ) -> Result<Option<crate::store::HostedCommands>> {
        self.run(move |store| store.hosted_commands(&session_uid))
            .await
    }

    pub async fn hosted_models(
        &self,
        session_uid: String,
    ) -> Result<Option<Vec<serde_json::Value>>> {
        self.run(move |store| store.hosted_models(&session_uid))
            .await
    }

    pub async fn hosted_modes(&self, session_uid: String) -> Result<Vec<serde_json::Value>> {
        self.run(move |store| store.hosted_modes(&session_uid))
            .await
    }

    pub async fn keep_agent_version(&self, session_uid: String, version: String) -> Result<()> {
        self.run(move |store| store.keep_agent_version(&session_uid, &version))
            .await
    }

    pub async fn keep_history_mode(&self, session_uid: String, mode: Option<String>) -> Result<()> {
        self.run(move |store| store.keep_history_mode(&session_uid, mode.as_deref()))
            .await
    }

    pub async fn history_mode(&self, session_uid: String) -> Result<Option<String>> {
        self.run(move |store| store.history_mode(&session_uid))
            .await
    }

    pub async fn running_agent_versions(&self) -> Result<std::collections::HashSet<String>> {
        self.run(|store| store.running_agent_versions()).await
    }

    pub async fn run_version(&self, session_uid: String) -> Result<Option<String>> {
        self.run(move |store| store.run_version(&session_uid)).await
    }

    pub(crate) async fn pick(&self, session_uid: String) -> Result<Option<crate::upgrade::Pick>> {
        self.run(move |store| store.pick(&session_uid)).await
    }

    pub(crate) async fn keep_pick(
        &self,
        session_uid: String,
        pick: Option<crate::upgrade::Pick>,
    ) -> Result<()> {
        self.run(move |store| store.keep_pick(&session_uid, pick.as_ref()))
            .await
    }

    pub(crate) async fn run_picks(&self) -> Result<Vec<crate::upgrade::RunPick>> {
        self.run(|store| store.run_picks(None)).await
    }

    pub async fn keep_hosted_models(
        &self,
        session_uid: String,
        models: serde_json::Value,
    ) -> Result<()> {
        self.run(move |store| store.keep_hosted_models(&session_uid, &models))
            .await
    }

    pub async fn turn_running(&self, session_uid: String) -> Result<bool> {
        self.run(move |store| store.turn_running(&session_uid))
            .await
    }

    pub async fn acp_turn_running(&self, session_uid: String) -> Result<bool> {
        self.run(move |store| store.acp_turn_running(&session_uid))
            .await
    }

    /// [`Store::acp_turn_running_except`].
    pub async fn acp_turn_running_except(
        &self,
        session_uid: String,
        except: String,
    ) -> Result<bool> {
        self.run(move |store| store.acp_turn_running_except(&session_uid, Some(&except)))
            .await
    }

    pub async fn wake_uuids_since_end(&self, session_uid: String) -> Result<Vec<String>> {
        self.run(move |store| store.wake_uuids_since_end(&session_uid))
            .await
    }

    pub async fn certainly_quiet(&self, session_uid: String, sending: String) -> Result<bool> {
        self.run(move |store| store.certainly_quiet(&session_uid, &sending))
            .await
    }

    pub async fn codex_turn_running(&self, session_uid: String) -> Result<bool> {
        self.run(move |store| store.codex_turn_running(&session_uid))
            .await
    }

    /// Remove one ended run. Small next to a prune, and off the runtime for the
    /// same reason: it is still a multi-table transaction on the write
    /// connection, and the phone is waiting on the answer.
    pub async fn delete_exited_session(
        &self,
        session_uid: String,
    ) -> Result<crate::store::DeleteOutcome> {
        self.run(move |store| store.delete_exited_session(&session_uid))
            .await
    }

    /// Remove ended runs. Potentially thousands of row deletions across seven
    /// tables in one transaction, which is precisely the shape of work that
    /// must not run on a runtime worker.
    pub async fn prune_exited_sessions(
        &self,
        protect: Vec<String>,
        dry_run: bool,
        all: bool,
    ) -> Result<Vec<PrunedSession>> {
        self.run(move |store| store.prune_exited_sessions(&protect, dry_run, all))
            .await
    }

    pub async fn record_answer(
        &self,
        session_uid: String,
        request_id: String,
        payload_hash: String,
        outcome: AnswerOutcome,
    ) -> Result<LedgerWrite> {
        self.run(move |store| {
            store.record_answer(&session_uid, &request_id, &payload_hash, &outcome)
        })
        .await
    }

    pub async fn get_answer(
        &self,
        session_uid: String,
        request_id: String,
    ) -> Result<Option<(String, AnswerOutcome)>> {
        self.run(move |store| store.get_answer(&session_uid, &request_id))
            .await
    }

    pub async fn find_answer_by_request(
        &self,
        request_id: String,
    ) -> Result<Option<(String, String, AnswerOutcome)>> {
        self.run(move |store| store.find_answer_by_request(&request_id))
            .await
    }

    pub async fn consume_pairing_code(
        &self,
        code_hash: String,
        now_ms: i64,
    ) -> Result<PairingConsume> {
        self.run(move |store| store.consume_pairing_code(&code_hash, now_ms))
            .await
    }

    pub async fn answer_claim(
        &self,
        session_uid: String,
        request_id: String,
    ) -> Result<Option<AnswerClaim>> {
        self.run(move |store| store.answer_claim(&session_uid, &request_id))
            .await
    }

    pub async fn release_answer_claim(
        &self,
        session_uid: String,
        request_id: String,
    ) -> Result<()> {
        self.run(move |store| store.release_answer_claim(&session_uid, &request_id))
            .await
    }

    pub async fn delete_pending_approval(
        &self,
        session_uid: String,
        request_id: String,
    ) -> Result<()> {
        self.run(move |store| store.delete_pending_approval(&session_uid, &request_id))
            .await
    }

    /// Delete one Codex card, file its resolution **and** close any phone answer
    /// claim on it, in one commit. The set is the terminal: a card whose row
    /// outlived its own resolution is restored by recovery, a resolution with no
    /// delete is a card that comes back, and a settled claim over a standing card
    /// is a question nobody can answer again.
    pub async fn retire_codex_pending_approval(
        &self,
        session_uid: String,
        request_id: String,
        pending: PendingEvent,
        answer: Option<crate::store::AnswerTerminal>,
    ) -> Result<Option<Event>> {
        self.run(move |store| {
            store.retire_codex_pending_approval(&session_uid, &request_id, &pending, answer)
        })
        .await
    }

    /// Take the one durable claim on answering a Codex card, in the generalized
    /// mutation ledger every Codex mutation shares.
    pub async fn claim_answer_mutation(
        &self,
        session_uid: String,
        request_id: String,
        claimed: crate::store::ClaimedMaterial,
        now: String,
    ) -> Result<crate::store::MutationClaim> {
        self.run(move |store| {
            store.claim_mutation(
                crate::store::OPERATION_ANSWER,
                &session_uid,
                &request_id,
                &claimed,
                &now,
            )
        })
        .await
    }

    /// Take durable ownership of one mutation of any kind, or find out who already
    /// has.
    ///
    /// The general form of [`Db::claim_answer_mutation`]. Kept beside it rather than
    /// replacing it: the answer path names its own kind in one place and this one
    /// takes it, which is what lets a second producer share the primitive without
    /// either being able to claim under the other's key by accident.
    pub async fn claim_mutation(
        &self,
        operation_kind: &'static str,
        session_uid: String,
        client_request_id: String,
        claimed: crate::store::ClaimedMaterial,
        now: String,
    ) -> Result<crate::store::MutationClaim> {
        self.run(move |store| {
            store.claim_mutation(
                operation_kind,
                &session_uid,
                &client_request_id,
                &claimed,
                &now,
            )
        })
        .await
    }

    /// Record a mutation's terminal outcome, so a retry replays it rather than
    /// actuating again. `false` when the claim was already terminal.
    pub async fn settle_mutation(
        &self,
        operation_kind: &'static str,
        session_uid: String,
        client_request_id: String,
        // **An owned string, not a `&'static str`.** The interrupt's outcomes are a fixed
        // vocabulary of three words; a compose's carries the turn that heard it, which is
        // known only at runtime.
        outcome: String,
        settled_at: String,
    ) -> Result<bool> {
        self.run(move |store| {
            store.settle_mutation(
                operation_kind,
                &session_uid,
                &client_request_id,
                &outcome,
                &settled_at,
            )
        })
        .await
    }

    // Hand-written because the store takes these scalars and a state by value, and
    // `db_ops!` passes every argument by reference.

    pub async fn take_mail(
        &self,
        mail: crate::store::MailIntake,
        now_ms: i64,
        limits: crate::store::MailLimits,
    ) -> Result<crate::store::MailTaken> {
        self.run(move |store| store.take_mail(&mail, now_ms, limits))
            .await
    }

    pub async fn offer_mail(
        &self,
        session_uid: String,
        offer: String,
        now_ms: i64,
    ) -> Result<crate::store::MailOffer> {
        self.run(move |store| store.offer_mail(&session_uid, &offer, now_ms))
            .await
    }

    pub async fn hand_over_mail(
        &self,
        session_uid: String,
        card: String,
        offer: String,
        now_ms: i64,
    ) -> Result<crate::store::MailOffer> {
        self.run(move |store| store.hand_over_mail(&session_uid, &card, &offer, now_ms))
            .await
    }

    pub async fn sweep_mail(&self, now_ms: i64, limits: crate::store::MailLimits) -> Result<()> {
        self.run(move |store| store.sweep_mail(now_ms, limits))
            .await
    }

    pub async fn file_sent_mail(&self, mail: crate::store::SentMail, now_ms: i64) -> Result<()> {
        self.run(move |store| store.file_sent_mail(&mail, now_ms))
            .await
    }

    pub async fn note_sent_mail(
        &self,
        message_id: String,
        state: protocol::ipc::MailState,
        reason: Option<String>,
        told: bool,
    ) -> Result<()> {
        self.run(move |store| store.note_sent_mail(&message_id, state, reason.as_deref(), told))
            .await
    }

    /// Keep whether a started run finished a turn, owes a report, and its last message reported
    /// ([`Store::keep_started_report`]).
    pub async fn keep_started_report(
        &self,
        session_uid: String,
        finished: bool,
        owed: bool,
        reported: u64,
    ) -> Result<()> {
        self.run(move |store| store.keep_started_report(&session_uid, finished, owed, reported))
            .await
    }

    pub async fn note_mail_minor(&self, session_uid: String, minor: u32) -> Result<()> {
        self.run(move |store| store.note_mail_minor(&session_uid, minor))
            .await
    }

    pub async fn claim_mail_wake(
        &self,
        session_uid: String,
        now_ms: i64,
        between_turns: bool,
    ) -> Result<bool> {
        self.run(move |store| store.claim_mail_wake(&session_uid, now_ms, between_turns))
            .await
    }

    pub async fn mail_turn_ended(
        &self,
        session_uid: String,
        now_ms: i64,
        misses_allowed: u32,
    ) -> Result<()> {
        self.run(move |store| store.mail_turn_ended(&session_uid, now_ms, misses_allowed))
            .await
    }

    pub async fn mail_prompt(&self, session_uid: String, now_ms: i64) -> Result<bool> {
        self.run(move |store| store.mail_prompt(&session_uid, now_ms))
            .await
    }

    pub async fn mail_turn_marks(
        &self,
        session_uid: String,
        started_ms: Option<i64>,
        ended_ms: Option<i64>,
    ) -> Result<()> {
        self.run(move |store| store.mail_turn_marks(&session_uid, started_ms, ended_ms))
            .await
    }

    pub async fn runs_with_unread_mail(&self, now_ms: i64) -> Result<Vec<String>> {
        self.run(move |store| store.runs_with_unread_mail(now_ms))
            .await
    }

    pub async fn told_mail(
        &self,
        message_id: String,
        state: protocol::ipc::MailState,
    ) -> Result<()> {
        self.run(move |store| store.told_mail(&message_id, state))
            .await
    }

    /// Give back a claim whose write was refused before it did anything. `false` when
    /// the claim was already terminal.
    pub async fn release_mutation(
        &self,
        operation_kind: &'static str,
        session_uid: String,
        client_request_id: String,
    ) -> Result<bool> {
        self.run(move |store| {
            store.release_mutation(operation_kind, &session_uid, &client_request_id)
        })
        .await
    }

    /// Make one claim terminal without being able to say what it did.
    pub async fn settle_mutation_indeterminate(
        &self,
        operation_kind: &'static str,
        session_uid: String,
        client_request_id: String,
        settled_at: String,
    ) -> Result<bool> {
        self.run(move |store| {
            store.settle_mutation_indeterminate(
                operation_kind,
                &session_uid,
                &client_request_id,
                &settled_at,
            )
        })
        .await
    }

    /// Record an answer's terminal outcome for a card that is not being retired —
    /// a loss, where something else answered and its own terminal retires the
    /// card. `false` when the claim was already terminal.
    pub async fn settle_answer_mutation(
        &self,
        session_uid: String,
        request_id: String,
        outcome: &'static str,
        now: String,
    ) -> Result<bool> {
        self.run(move |store| {
            store.settle_mutation(
                crate::store::OPERATION_ANSWER,
                &session_uid,
                &request_id,
                outcome,
                &now,
            )
        })
        .await
    }

    /// Where one phone answer's claim stands, durably.
    pub async fn answer_status(
        &self,
        session_uid: String,
        request_id: String,
    ) -> Result<Option<crate::store::AnswerStatus>> {
        self.run(move |store| store.answer_status(&session_uid, &request_id))
            .await
    }

    /// Every mutation of one kind this daemon left mid-flight, for recovery.
    pub async fn unsettled_claims(
        &self,
        operation_kind: &'static str,
    ) -> Result<Vec<crate::store::MutationClaimRow>> {
        self.run(move |store| store.unsettled_claims(operation_kind))
            .await
    }

    /// The applying claims of one kind belonging to one session, for settling its
    /// stranded claims at a handover rather than the whole store at a restart.
    pub async fn unsettled_claims_for(
        &self,
        operation_kind: &'static str,
        session_uid: String,
    ) -> Result<Vec<crate::store::MutationClaimRow>> {
        self.run(move |store| store.unsettled_claims_for(operation_kind, &session_uid))
            .await
    }

    /// Where one claim of any kind stands, durably.
    pub async fn mutation_status(
        &self,
        operation_kind: &'static str,
        session_uid: String,
        client_request_id: String,
    ) -> Result<Option<crate::store::MutationState>> {
        self.run(move |store| {
            store.mutation_status(operation_kind, &session_uid, &client_request_id)
        })
        .await
    }

    pub async fn claim_text_mutation(
        &self,
        session_uid: String,
        request_id: String,
        payload_hash: String,
        text: Option<String>,
        now: String,
    ) -> Result<TextClaim> {
        self.run(move |store| {
            store.claim_text_mutation(
                &session_uid,
                &request_id,
                &payload_hash,
                text.as_deref(),
                &now,
            )
        })
        .await
    }

    pub async fn send_request_ids(&self, session_uid: String) -> Result<Vec<String>> {
        self.run(move |store| store.send_request_ids(&session_uid))
            .await
    }

    pub async fn set_run_account(
        &self,
        session_uid: String,
        account: Option<String>,
    ) -> Result<()> {
        self.run(move |store| store.set_run_account(&session_uid, account.as_deref()))
            .await
    }

    pub async fn run_accounts(&self) -> Result<Vec<(String, crate::store::RecordedAccount)>> {
        self.run(move |store| store.run_accounts()).await
    }

    pub async fn switching_runs(&self) -> Result<Vec<(String, i64)>> {
        self.run(move |store| store.switching_runs()).await
    }

    pub async fn set_run_limit(
        &self,
        session_uid: String,
        limit: Option<protocol::event::RunLimit>,
    ) -> Result<()> {
        self.run(move |store| store.set_run_limit(&session_uid, limit.as_ref()))
            .await
    }

    pub async fn run_limits(&self) -> Result<Vec<(String, protocol::event::RunLimit)>> {
        self.run(move |store| store.run_limits()).await
    }

    pub async fn switch_state(&self, session_uid: String) -> Result<Option<i64>> {
        self.run(move |store| store.switch_state(&session_uid))
            .await
    }

    pub async fn set_switch_state(&self, session_uid: String, state: Option<i64>) -> Result<()> {
        self.run(move |store| store.set_switch_state(&session_uid, state))
            .await
    }

    pub async fn host_sends(&self, session_uid: String) -> Result<Vec<(String, String)>> {
        self.run(move |store| store.host_sends(&session_uid)).await
    }

    pub async fn commit_host_send(
        &self,
        session_uid: String,
        host: protocol::proc_identity::ProcessIdentity,
        seq: u64,
        request_id: String,
        row: Option<PendingEvent>,
    ) -> Result<Option<Vec<Event>>> {
        self.run(move |store| {
            store.commit_host_send(&session_uid, &host, seq, &request_id, row.as_ref())
        })
        .await
    }

    pub async fn settle_mutation_with_event(
        &self,
        operation_kind: &'static str,
        session_uid: String,
        client_request_id: String,
        outcome: String,
        settled_at: String,
        event: PendingEvent,
    ) -> Result<Vec<Event>> {
        self.run(move |store| {
            store.settle_mutation_with_event(
                operation_kind,
                &session_uid,
                &client_request_id,
                &outcome,
                &settled_at,
                &event,
            )
        })
        .await
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn commit_host_card(
        &self,
        session_uid: String,
        session_id: String,
        host: protocol::proc_identity::ProcessIdentity,
        seq: u64,
        request_id: String,
        card: Option<(String, i64)>,
        events: Vec<PendingEvent>,
    ) -> Result<Option<Vec<Event>>> {
        self.run(move |store| {
            store.commit_host_card(
                &session_uid,
                &session_id,
                &host,
                seq,
                &request_id,
                card.as_ref()
                    .map(|(card, created_ms)| (card.as_str(), *created_ms)),
                &events,
            )
        })
        .await
    }

    pub async fn commit_host_answer(
        &self,
        session_uid: String,
        host: protocol::proc_identity::ProcessIdentity,
        seq: u64,
        request_id: String,
        outcome: Option<(String, AnswerOutcome)>,
        events: Vec<PendingEvent>,
    ) -> Result<Option<Vec<Event>>> {
        self.run(move |store| {
            store.commit_host_answer(
                &session_uid,
                &host,
                seq,
                &request_id,
                outcome
                    .as_ref()
                    .map(|(hash, outcome)| (hash.as_str(), outcome)),
                &events,
            )
        })
        .await
    }

    pub async fn answer_claims_of(&self, session_uid: String) -> Result<Vec<AnswerClaim>> {
        self.run(move |store| store.answer_claims_of(&session_uid))
            .await
    }

    pub async fn release_text_mutation(
        &self,
        session_uid: String,
        request_id: String,
    ) -> Result<()> {
        self.run(move |store| store.release_text_mutation(&session_uid, &request_id))
            .await
    }

    pub async fn create_pairing_code(
        &self,
        code_hash: String,
        expires_at: String,
        expires_ms: i64,
        now_ms: i64,
    ) -> Result<()> {
        self.run(move |store| {
            store.create_pairing_code(&code_hash, &expires_at, expires_ms, now_ms)
        })
        .await
    }

    pub async fn insert_device(
        &self,
        device_id: String,
        name: String,
        token_hash: String,
        at: String,
        tailnet_node: Option<String>,
    ) -> Result<()> {
        self.run(move |store| {
            store.insert_device(&device_id, &name, &token_hash, &at, tailnet_node.as_deref())
        })
        .await
    }

    /// See [`crate::store::Store::admit_tailnet_device`].
    pub async fn admit_tailnet_device(
        &self,
        device_id: String,
        name: String,
        token_hash: String,
        at: String,
        tailnet_node: String,
    ) -> Result<crate::store::Admission> {
        self.run(move |store| {
            store.admit_tailnet_device(&device_id, &name, &token_hash, &at, &tailnet_node)
        })
        .await
    }

    /// See [`crate::store::Store::stamp_tailnet_node`].
    pub async fn stamp_tailnet_node(&self, token_hash: String, tailnet_node: String) -> Result<()> {
        self.run(move |store| store.stamp_tailnet_node(&token_hash, &tailnet_node))
            .await
    }

    /// See [`crate::store::Store::blocked_tailnet_nodes`].
    pub async fn blocked_tailnet_nodes(&self) -> Result<Vec<String>> {
        self.run(|store| store.blocked_tailnet_nodes()).await
    }

    /// See [`crate::store::Store::unblock_device`].
    pub async fn unblock_device(&self, device_id: String) -> Result<usize> {
        self.run(move |store| store.unblock_device(&device_id))
            .await
    }

    pub async fn unique_device_name(&self, requested: String) -> Result<String> {
        self.run(move |store| store.unique_device_name(&requested))
            .await
    }

    pub async fn rename_device(&self, device_id: String, requested: String) -> Result<String> {
        self.run(move |store| store.rename_device(&device_id, &requested))
            .await
    }

    pub async fn set_device_kind(
        &self,
        device_id: String,
        kind: protocol::ws::AnsweredOn,
    ) -> Result<()> {
        self.run(move |store| store.set_device_kind(&device_id, kind))
            .await
    }

    /// Returns the device rows the token was taken from — see the store.
    ///
    /// The credential is owned rather than borrowed, like every other argument
    /// here, and travels with the token in one call: there is no wrapper that
    /// registers a token now and a credential afterwards, because a window
    /// between the two is a window in which the row names one and not the other.
    pub async fn set_push_token(
        &self,
        device_id: String,
        token: String,
        environment: String,
        credential: Option<protocol::secret::Redacted>,
    ) -> Result<Vec<String>> {
        self.run(move |store| {
            // Exposed only here, at the store's SQL bind — the one boundary a
            // bearer must cross to be persisted. It arrived wrapped and is
            // wrapped again the instant it is read back.
            store.set_push_token(
                &device_id,
                &token,
                &environment,
                credential.as_ref().map(protocol::secret::Redacted::expose),
            )
        })
        .await
    }

    pub async fn touch_device(&self, device_id: String, at: String) -> Result<()> {
        self.run(move |store| store.touch_device(&device_id, &at))
            .await
    }

    /// See [`crate::store::Store::codex_turn_messages`].
    pub async fn codex_turn_messages(
        &self,
        session_uid: String,
        turn_id: String,
    ) -> Result<(bool, usize)> {
        self.run(move |store| store.codex_turn_messages(&session_uid, &turn_id))
            .await
    }

    pub async fn revoke_device(&self, device_id: String, at: String) -> Result<Vec<String>> {
        self.run(move |store| store.revoke_device(&device_id, &at))
            .await
    }

    pub async fn device_summaries(&self) -> Result<Vec<DeviceSummary>> {
        self.run(|store| {
            Ok(store
                .list_devices()?
                .iter()
                .map(DeviceRow::to_summary)
                .collect())
        })
        .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::RunNotes;
    use protocol::event::{EventKind, SessionKey, Source};
    use protocol::proc_identity::{BirthIdentity, ProcessIdentity};

    /// The host the seeded run records. Nothing here signals it.
    const HOST: ProcessIdentity = ProcessIdentity {
        pid: 4242,
        birth: BirthIdentity {
            start_sec: 1,
            start_usec: 0,
        },
    };

    fn temp_db() -> Db {
        Db::new(Arc::new(Store::open_temp("ccd-db")))
    }

    /// A run begun as the engine begins one, with its host recorded.
    fn seed(db: &Db) -> SessionKey {
        let key = SessionKey::new("01K1B3XQ8ZC0DE5FGH7JKMNPQR", "cc-1");
        let now = protocol::time::now_rfc3339();
        let row = SessionRow {
            session_uid: key.uid.clone(),
            session_id: key.name.clone(),
            cwd: "/tmp".into(),
            claude_session_id: None,
            transcript_path: None,
            lifecycle: Lifecycle::Live,
            created_at: now.clone(),
            updated_at: now,
            agent: protocol::agent::AgentKind::Claude,
            codex_thread_id: None,
        };
        let store = db.blocking();
        assert_eq!(store.begin_run(&row, &key.uid, None, None).unwrap(), None);
        store.record_host(&key.uid, &HOST, None).unwrap();
        key
    }

    #[tokio::test]
    async fn the_sequence_is_still_gap_free_under_concurrent_appends() {
        // The property the split must not cost. `seq` is allocated inside one
        // `BEGIN IMMEDIATE` against a single writer connection; moving the call
        // onto a blocking pool changes which thread waits, never the order in
        // which the transaction commits. If a reader connection could ever take
        // a write, this is the test that would find it.
        let db = temp_db();
        let key = seed(&db);

        let mut tasks = Vec::new();
        for i in 0..64u32 {
            let db = db.clone();
            let key = key.clone();
            tasks.push(tokio::spawn(async move {
                db.append_event(
                    PendingEvent::new(
                        &key,
                        EventKind::ToolCall,
                        serde_json::json!({ "i": i }),
                        Source::Hook,
                    )
                    .with_source_event_id(format!("e{i}")),
                )
                .await
            }));
        }
        for task in tasks {
            assert!(task.await.unwrap().unwrap().is_some());
        }

        let max = db.max_seq(key.uid.clone()).await.unwrap();
        let count = db.blocking().count_events(&key.uid).unwrap();
        assert_eq!(max, 64);
        assert_eq!(
            max, count,
            "max_seq must equal the event count, or the log has a hole or a burnt seq"
        );
        let events = db.events_after(key.uid.clone(), 0, 100).await.unwrap();
        let seqs: Vec<u64> = events.iter().map(|event| event.seq).collect();
        assert_eq!(seqs, (1..=64).collect::<Vec<u64>>());
    }

    #[tokio::test]
    async fn a_duplicate_still_consumes_no_sequence() {
        let db = temp_db();
        let key = seed(&db);
        let pending = PendingEvent::new(
            &key,
            EventKind::ToolCall,
            serde_json::json!({}),
            Source::Hook,
        )
        .with_source_event_id("same");

        assert!(db.append_event(pending.clone()).await.unwrap().is_some());
        assert!(
            db.append_event(pending).await.unwrap().is_none(),
            "a fact that arrives twice must consume one seq"
        );
        assert_eq!(db.max_seq(key.uid).await.unwrap(), 1);
    }

    #[tokio::test]
    async fn reads_are_served_while_a_write_is_in_flight() {
        // What the reader pool buys, stated as a test: a read must not be
        // serialised behind the writer's mutex. Before the split there was one
        // `Mutex<Connection>`, so a 4MB batch of events stopped every replay,
        // every session listing and every revocation check on the machine for
        // its whole duration.
        let db = temp_db();
        let key = seed(&db);
        // Enough rows that the batch is not instantaneous.
        let batch: Vec<PendingEvent> = (0..5_000)
            .map(|i| {
                PendingEvent::new(
                    &key,
                    EventKind::ToolCall,
                    serde_json::json!({ "i": i }),
                    Source::Hook,
                )
                .with_source_event_id(format!("b{i}"))
            })
            .collect();

        let writing = {
            let db = db.clone();
            let uid = key.uid.clone();
            tokio::spawn(async move {
                db.append_host_message(uid, HOST, 1, batch, RunNotes::default())
                    .await
            })
        };
        // Concurrent reads. The assertion is that they *complete* — with one
        // shared mutex they would simply queue behind the batch, and with a
        // reader that could not be obtained they would deadlock.
        for _ in 0..16 {
            db.list_sessions().await.unwrap();
            db.device_is_active("nobody".into()).await.unwrap();
        }
        let written = writing.await.unwrap().unwrap().expect("the cursor moved");
        assert_eq!(written.len(), 5_000);
        assert_eq!(db.max_seq(key.uid).await.unwrap(), 5_000);
    }

    #[tokio::test(flavor = "current_thread")]
    async fn a_long_write_does_not_stall_the_runtime() {
        // The defect, made deterministic. On a single-threaded runtime there is
        // exactly *one* worker, so a synchronous store call from an `async fn`
        // owns it for the whole commit: timers do not fire, sockets are not
        // polled, nothing else runs. On the real multi-threaded runtime the same
        // thing happens to one worker per concurrent call, and with a 5-second
        // `busy_timeout` the worst case is a five-second dead daemon.
        //
        // Routing through `spawn_blocking` moves the waiting to a pool thread.
        // The assertion is that a 5ms sleep scheduled *during* a much longer
        // commit still completes on time — which is only possible if the worker
        // was free the whole while.
        use std::time::{Duration, Instant};

        let db = temp_db();
        let key = seed(&db);
        let batch: Vec<PendingEvent> = (0..20_000)
            .map(|i| {
                PendingEvent::new(
                    &key,
                    EventKind::ToolCall,
                    serde_json::json!({ "i": i, "pad": "----------------------------------------" }),
                    Source::Hook,
                )
                .with_source_event_id(format!("slow{i}"))
            })
            .collect();

        // Ordering is the whole experiment, so it is spelled out. `tokio::spawn`
        // on a current-thread runtime only *queues* the task; it runs when this
        // one next yields. The `sleep` below is that yield, so the write and the
        // timer are handed to the scheduler together — and whether the timer
        // fires on time is exactly the question. Measuring after a
        // `yield_now()` would prove nothing, because the yield would not return
        // until the blocking write had already finished.
        let started = Instant::now();
        let writing = {
            let db = db.clone();
            let uid = key.uid.clone();
            tokio::spawn(async move {
                db.append_host_message(uid, HOST, 1, batch, RunNotes::default())
                    .await
            })
        };
        tokio::time::sleep(Duration::from_millis(5)).await;
        let tick_latency = started.elapsed();

        let written = writing.await.unwrap().unwrap().expect("the cursor moved");
        assert_eq!(written.len(), 20_000);
        let write_time = started.elapsed();

        // If the fixture is not slow enough the comparison proves nothing, so
        // say so rather than passing vacuously.
        assert!(
            write_time > Duration::from_millis(50),
            "the fixture commit finished in {write_time:?}; too fast to demonstrate anything"
        );
        assert!(
            tick_latency < write_time / 2,
            "a 5ms timer took {tick_latency:?} while a {write_time:?} commit ran; the runtime \
             was blocked by the database"
        );
    }

    #[tokio::test]
    async fn a_store_error_surfaces_as_an_error_rather_than_a_panic() {
        let db = temp_db();
        db.blocking().break_device_lookups_for_tests();
        assert!(db.device_is_active("abcd1234".into()).await.is_err());
    }
}
