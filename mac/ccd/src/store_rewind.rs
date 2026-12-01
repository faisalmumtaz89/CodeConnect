//! SQLite persistence for prompt checkpoints, append-only rewind cuts, and rewind operations
//! (schema version 8, protocol minor 75).
//!
//! Kept in its own focused module (`impl Store`) so `store.rs` stays readable while sharing the
//! exact same single-writer + reader-pool discipline and `SESSION_SCOPED_TABLES` sweep contract.

use std::collections::{HashMap, HashSet};

use anyhow::{bail, ensure, Context, Result};
use protocol::event::{Event, Lifecycle};
use protocol::rewind::{
    normalize_cuts, RewindCut, RewindFidelity, RewindMode, UndoCodeRevertState,
};
use rusqlite::{params, Connection, OptionalExtension, TransactionBehavior};

use crate::store::{event_from_row, lifecycle_str, parse_lifecycle, Store};

/// Convert a `u64` into SQLite's signed 64-bit integer space without silent wraparound.
fn to_sql_i64(value: u64, label: &str) -> Result<i64> {
    i64::try_from(value).with_context(|| format!("{label} ({value}) exceeds SQLite i64::MAX"))
}

/// Decode a non-negative SQLite integer column into `u64`, failing loudly on negative values.
fn from_sql_u64(col: usize, value: i64, label: &str) -> rusqlite::Result<u64> {
    u64::try_from(value).map_err(|_| {
        rusqlite::Error::FromSqlConversionFailure(
            col,
            rusqlite::types::Type::Integer,
            format!("negative {label}: {value}").into(),
        )
    })
}

/// Decode a non-negative SQLite integer column into `u32`, failing loudly on out-of-range values.
#[allow(dead_code)] // Used by checkpoint_from_row in Phases 2.2–2.3.
fn from_sql_u32(col: usize, value: i64, label: &str) -> rusqlite::Result<u32> {
    u32::try_from(value).map_err(|_| {
        rusqlite::Error::FromSqlConversionFailure(
            col,
            rusqlite::types::Type::Integer,
            format!("out-of-range {label}: {value}").into(),
        )
    })
}

/// One captured prompt checkpoint before a turn executes (`prompt_checkpoints`).
#[allow(dead_code)] // Wired into live execution in Phases 2.2–2.3.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PromptCheckpointRow {
    pub session_uid: String,
    pub prompt_seq: u64,
    pub turn_index: u32,
    pub prompt_text: String,
    pub request_uuid: Option<String>,
    pub claude_user_uuid: Option<String>,
    pub codex_turn_id: Option<String>,
    pub acp_session_id: Option<String>,
    pub worktree_root: Option<String>,
    pub head_oid: Option<String>,
    pub snapshot_tree_oid: Option<String>,
    pub created_at: String,
}

/// Durable lifecycle states for a row in `rewind_ops`.
#[allow(dead_code)] // Wired into live execution in Phase 2.3.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RewindOpState {
    Prepared,
    CodeReverted,
    ProviderRewound,
    Committed,
    Failed,
    RolledBack,
}

#[allow(dead_code)] // Wired into live execution in Phase 2.3.
impl RewindOpState {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Prepared => "prepared",
            Self::CodeReverted => "code_reverted",
            Self::ProviderRewound => "provider_rewound",
            Self::Committed => "committed",
            Self::Failed => "failed",
            Self::RolledBack => "rolled_back",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw {
            "prepared" => Some(Self::Prepared),
            "code_reverted" => Some(Self::CodeReverted),
            "provider_rewound" => Some(Self::ProviderRewound),
            "committed" => Some(Self::Committed),
            "failed" => Some(Self::Failed),
            "rolled_back" => Some(Self::RolledBack),
            _ => None,
        }
    }

    pub fn is_in_flight(self) -> bool {
        matches!(
            self,
            Self::Prepared | Self::CodeReverted | Self::ProviderRewound
        )
    }

    /// Valid transitions permitted through [`Store::update_rewind_op_state`].
    ///
    /// Transitions INTO `Committed` are intentionally forbidden here so an op can only reach
    /// `Committed` atomically alongside its `session_rewind_cuts` row via
    /// [`Store::commit_rewind_op_with_cut`]. Terminal states (`Committed`, `Failed`, `RolledBack`)
    /// never transition out.
    pub fn can_transition_via_update(self, next: Self) -> bool {
        matches!(
            (self, next),
            (
                Self::Prepared,
                Self::CodeReverted | Self::ProviderRewound | Self::Failed | Self::RolledBack
            ) | (
                Self::CodeReverted,
                Self::ProviderRewound | Self::Failed | Self::RolledBack
            ) | (Self::ProviderRewound, Self::Failed | Self::RolledBack)
        )
    }
}

/// One durable rewind operation (`rewind_ops`).
#[allow(dead_code)] // Wired into live execution in Phase 2.3.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RewindOpRow {
    pub op_id: String,
    pub session_uid: String,
    pub request_id: String,
    pub target_prompt_seq: u64,
    pub mode: RewindMode,
    pub fidelity: RewindFidelity,
    pub state: RewindOpState,
    pub rewind_epoch: u64,
    pub cut_from_seq: u64,
    pub cut_through_seq: u64,
    pub target_tree_oid: Option<String>,
    pub backup_tree_oid: Option<String>,
    pub worktree_root: Option<String>,
    pub provider_state_json: Option<String>,
    pub error: Option<String>,
    pub undo_state: Option<String>,
    pub created_at: String,
    pub updated_at: String,
}

/// Outcome of atomically claiming `(session_uid, request_id)` in `rewind_ops`.
#[allow(dead_code)] // Wired into live execution in Phase 2.3.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RewindOpClaim {
    /// Newly inserted in `Prepared` state; caller owns execution.
    Claimed(RewindOpRow),
    /// An operation with the exact same `(session_uid, request_id, target_prompt_seq, mode)`
    /// already exists (safe idempotent replay).
    Existing(RewindOpRow),
    /// An operation with the same `(session_uid, request_id)` already exists, but for a DIFFERENT
    /// `(target_prompt_seq, mode)` payload. Caller must refuse rather than silently replay.
    Conflict { existing: RewindOpRow },
    /// Another in-flight rewind op is currently active for this session.
    Busy,
    /// Client's `expected_epoch` did not match the session's current `rewind_epoch`.
    EpochMismatch { current_epoch: u64 },
}

#[allow(dead_code)] // Wired into live execution in Phases 2.2–2.3.
fn checkpoint_from_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<PromptCheckpointRow> {
    Ok(PromptCheckpointRow {
        session_uid: row.get(0)?,
        prompt_seq: from_sql_u64(1, row.get(1)?, "prompt_seq")?,
        turn_index: from_sql_u32(2, row.get(2)?, "turn_index")?,
        prompt_text: row.get(3)?,
        request_uuid: row.get(4)?,
        claude_user_uuid: row.get(5)?,
        codex_turn_id: row.get(6)?,
        acp_session_id: row.get(7)?,
        worktree_root: row.get(8)?,
        head_oid: row.get(9)?,
        snapshot_tree_oid: row.get(10)?,
        created_at: row.get(11)?,
    })
}

#[allow(dead_code)] // Wired into live execution in Phase 2.3.
fn rewind_op_from_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<RewindOpRow> {
    let mode_raw: String = row.get(4)?;
    let fidelity_raw: String = row.get(5)?;
    let state_raw: String = row.get(6)?;
    let mode = RewindMode::parse(&mode_raw).ok_or_else(|| {
        rusqlite::Error::FromSqlConversionFailure(
            4,
            rusqlite::types::Type::Text,
            format!("invalid rewind mode: {mode_raw}").into(),
        )
    })?;
    let fidelity = RewindFidelity::parse(&fidelity_raw).ok_or_else(|| {
        rusqlite::Error::FromSqlConversionFailure(
            5,
            rusqlite::types::Type::Text,
            format!("invalid rewind fidelity: {fidelity_raw}").into(),
        )
    })?;
    let state = RewindOpState::parse(&state_raw).ok_or_else(|| {
        rusqlite::Error::FromSqlConversionFailure(
            6,
            rusqlite::types::Type::Text,
            format!("invalid rewind op state: {state_raw}").into(),
        )
    })?;
    Ok(RewindOpRow {
        op_id: row.get(0)?,
        session_uid: row.get(1)?,
        request_id: row.get(2)?,
        target_prompt_seq: from_sql_u64(3, row.get(3)?, "target_prompt_seq")?,
        mode,
        fidelity,
        state,
        rewind_epoch: from_sql_u64(7, row.get(7)?, "rewind_epoch")?,
        cut_from_seq: from_sql_u64(8, row.get(8)?, "cut_from_seq")?,
        cut_through_seq: from_sql_u64(9, row.get(9)?, "cut_through_seq")?,
        target_tree_oid: row.get(10)?,
        backup_tree_oid: row.get(11)?,
        worktree_root: row.get(12)?,
        provider_state_json: row.get(13)?,
        error: row.get(14)?,
        undo_state: row.get(15)?,
        created_at: row.get(16)?,
        updated_at: row.get(17)?,
    })
}

#[allow(dead_code)] // Wired into live execution in Phase 2.3.
const REWIND_OP_COLUMNS: &str = "op_id, session_uid, request_id, target_prompt_seq, mode, \
    fidelity, state, rewind_epoch, cut_from_seq, cut_through_seq, target_tree_oid, \
    backup_tree_oid, worktree_root, provider_state_json, error, undo_state, created_at, updated_at";

#[allow(dead_code)] // Wired into live execution in Phases 2.2–2.3.
const CHECKPOINT_COLUMNS: &str = "session_uid, prompt_seq, turn_index, prompt_text, \
    request_uuid, claude_user_uuid, codex_turn_id, acp_session_id, worktree_root, head_oid, \
    snapshot_tree_oid, created_at";

/// Bind a Claude `Signal::Delivered { uuid }` inside an active write transaction onto its matching
/// `prompt_checkpoints` row in two `O(log N)` steps:
///
/// 1. Fast path using `prompt_checkpoints_req_idx(session_uid, request_uuid)`.
/// 2. Fallback only on miss: seek `events_dedup(session_uid, source, source_event_id)` for
///    `source = 'daemon'` and `kind = 'user_message'`, then update `prompt_checkpoints` by PK.
pub(crate) fn bind_delivered_claude_uuid_in_tx(
    tx: &Connection,
    session_uid: &str,
    uuid: &str,
) -> Result<bool> {
    let uuid = uuid.trim();
    if uuid.is_empty() {
        return Ok(false);
    }
    let updated = tx.prepare_cached(
        "UPDATE prompt_checkpoints
            SET claude_user_uuid = ?3
          WHERE session_uid = ?1
            AND request_uuid = ?2
            AND claude_user_uuid IS NULL",
    )?.execute(params![session_uid, uuid, uuid])?;
    if updated > 0 {
        return Ok(true);
    }
    // Fallback for checkpoints recorded without `request_uuid`: seek `events_dedup` strictly on
    // `(session_uid, source='daemon', source_event_id)` so SQLite never scans `events`.
    let say_id = format!("say:{uuid}");
    let start_id = format!("start:{uuid}");
    let seq: Option<i64> = tx
        .prepare_cached(
            "SELECT seq FROM events
              WHERE session_uid = ?1
                AND source = 'daemon'
                AND source_event_id IN (?2, ?3)
                AND kind = 'user_message'
              ORDER BY seq DESC
              LIMIT 1",
        )?
        .query_row(params![session_uid, say_id, start_id], |row| row.get(0))
        .optional()?;
    let Some(seq) = seq else {
        return Ok(false);
    };
    let updated = tx.prepare_cached(
        "UPDATE prompt_checkpoints
            SET claude_user_uuid = ?3
          WHERE session_uid = ?1
            AND prompt_seq = ?2
            AND claude_user_uuid IS NULL",
    )?.execute(params![session_uid, seq, uuid])?;
    Ok(updated > 0)
}

impl Store {
    /// Insert or update a prompt checkpoint row for `(session_uid, prompt_seq)`.
    ///
    /// Runs inside `BEGIN IMMEDIATE`, refuses sessions that no longer exist (preventing orphans
    /// racing with session deletion), and preserves already-bound anchors via `COALESCE`.
    #[allow(dead_code)] // Wired into live execution in Phases 2.2–2.3.
    pub fn record_prompt_checkpoint(&self, row: &PromptCheckpointRow) -> Result<()> {
        ensure!(row.prompt_seq >= 1, "prompt_seq must be >= 1");
        ensure!(row.turn_index >= 1, "turn_index must be >= 1");
        let prompt_seq = to_sql_i64(row.prompt_seq, "prompt_seq")?;
        let turn_index = i64::from(row.turn_index);
        let mut conn = self.write();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let known: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM all_sessions WHERE session_uid = ?1)",
            params![row.session_uid],
            |r| r.get(0),
        )?;
        ensure!(known, "cannot record checkpoint for unknown session {}", row.session_uid);
        tx.prepare_cached(
            "INSERT INTO prompt_checkpoints(
                 session_uid, prompt_seq, turn_index, prompt_text, request_uuid,
                 claude_user_uuid, codex_turn_id, acp_session_id, worktree_root,
                 head_oid, snapshot_tree_oid, created_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)
             ON CONFLICT(session_uid, prompt_seq) DO UPDATE SET
                 request_uuid      = COALESCE(prompt_checkpoints.request_uuid, excluded.request_uuid),
                 claude_user_uuid  = COALESCE(prompt_checkpoints.claude_user_uuid, excluded.claude_user_uuid),
                 codex_turn_id     = COALESCE(prompt_checkpoints.codex_turn_id, excluded.codex_turn_id),
                 acp_session_id    = COALESCE(prompt_checkpoints.acp_session_id, excluded.acp_session_id),
                 worktree_root     = COALESCE(prompt_checkpoints.worktree_root, excluded.worktree_root),
                 head_oid          = COALESCE(prompt_checkpoints.head_oid, excluded.head_oid),
                 snapshot_tree_oid = COALESCE(prompt_checkpoints.snapshot_tree_oid, excluded.snapshot_tree_oid)",
        )?
        .execute(params![
            row.session_uid,
            prompt_seq,
            turn_index,
            row.prompt_text,
            row.request_uuid
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty()),
            row.claude_user_uuid
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty()),
            row.codex_turn_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty()),
            row.acp_session_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty()),
            row.worktree_root,
            row.head_oid,
            row.snapshot_tree_oid,
            row.created_at,
        ])?;
        tx.commit()?;
        Ok(())
    }

    /// Number of currently visible (non-cut) prompt checkpoints for `session_uid`.
    #[allow(dead_code)] // Wired into live execution in Phases 2.2–2.3.
    pub fn visible_checkpoint_count(&self, session_uid: &str) -> Result<u32> {
        let conn = self.read();
        let count: i64 = conn
            .prepare_cached(
                "SELECT COUNT(*) FROM prompt_checkpoints p
                  WHERE p.session_uid = ?1
                    AND NOT EXISTS (
                        SELECT 1 FROM session_rewind_cuts c
                         WHERE c.session_uid = p.session_uid
                           AND p.prompt_seq BETWEEN c.from_seq AND c.through_seq
                    )",
            )?
            .query_row(params![session_uid], |row| row.get(0))?;
        Ok(u32::try_from(count.max(0)).unwrap_or(u32::MAX))
    }

    /// Bind Claude's delivered user message UUID onto its checkpoint outside a host-message tx.
    #[allow(dead_code)] // Wired into live execution in Phase 2.3.
    pub fn bind_checkpoint_claude_uuid(&self, session_uid: &str, uuid: &str) -> Result<bool> {
        let mut conn = self.write();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let bound = bind_delivered_claude_uuid_in_tx(&tx, session_uid, uuid)?;
        tx.commit()?;
        Ok(bound)
    }

    /// Bind Codex's authoritative `turn_id` onto an already-recorded prompt checkpoint (write-once).
    pub fn bind_checkpoint_codex_turn(
        &self,
        session_uid: &str,
        prompt_seq: u64,
        turn_id: &str,
    ) -> Result<bool> {
        let turn_id = turn_id.trim();
        if turn_id.is_empty() {
            return Ok(false);
        }
        let seq = to_sql_i64(prompt_seq, "prompt_seq")?;
        let conn = self.write();
        let updated = conn
            .prepare_cached(
                "UPDATE prompt_checkpoints
                    SET codex_turn_id = ?3
                  WHERE session_uid = ?1
                    AND prompt_seq = ?2
                    AND codex_turn_id IS NULL",
            )?
            .execute(params![session_uid, seq, turn_id])?;
        Ok(updated > 0)
    }

    /// Bind a shadow-repo snapshot tree OID onto an already-recorded prompt checkpoint (write-once).
    ///
    /// Once a pre-turn `snapshot_tree_oid` is recorded, subsequent calls will NEVER overwrite it
    /// with a post-edit tree.
    pub fn bind_checkpoint_snapshot(
        &self,
        session_uid: &str,
        prompt_seq: u64,
        worktree_root: &str,
        head_oid: Option<&str>,
        tree_oid: &str,
    ) -> Result<bool> {
        let tree_oid = tree_oid.trim();
        if tree_oid.is_empty() || worktree_root.trim().is_empty() {
            return Ok(false);
        }
        let seq = to_sql_i64(prompt_seq, "prompt_seq")?;
        let conn = self.write();
        let updated = conn
            .prepare_cached(
                "UPDATE prompt_checkpoints
                    SET worktree_root = COALESCE(worktree_root, ?3),
                        head_oid = COALESCE(head_oid, ?4),
                        snapshot_tree_oid = ?5
                  WHERE session_uid = ?1
                    AND prompt_seq = ?2
                    AND snapshot_tree_oid IS NULL",
            )?
            .execute(params![session_uid, seq, worktree_root, head_oid, tree_oid])?;
        Ok(updated > 0)
    }

    /// Fetch one prompt checkpoint by `(session_uid, prompt_seq)`.
    #[allow(dead_code)] // Wired into live execution in Phases 2.2–2.3.
    pub fn get_prompt_checkpoint(
        &self,
        session_uid: &str,
        prompt_seq: u64,
    ) -> Result<Option<PromptCheckpointRow>> {
        let Ok(seq) = i64::try_from(prompt_seq) else {
            return Ok(None);
        };
        let conn = self.read();
        let row = conn
            .prepare_cached(&format!(
                "SELECT {CHECKPOINT_COLUMNS} FROM prompt_checkpoints
                  WHERE session_uid = ?1 AND prompt_seq = ?2"
            ))?
            .query_row(params![session_uid, seq], checkpoint_from_row)
            .optional()?;
        Ok(row)
    }

    /// List every visible (non-cut) prompt checkpoint for `session_uid`, oldest first.
    #[allow(dead_code)] // Wired into live execution in Phases 2.2–2.3.
    pub fn list_visible_checkpoints(&self, session_uid: &str) -> Result<Vec<PromptCheckpointRow>> {
        let conn = self.read();
        let mut stmt = conn.prepare_cached(
            "SELECT p.session_uid, p.prompt_seq, p.turn_index, p.prompt_text,
                    p.request_uuid, p.claude_user_uuid, p.codex_turn_id, p.acp_session_id,
                    p.worktree_root, p.head_oid, p.snapshot_tree_oid, p.created_at
               FROM prompt_checkpoints p
              WHERE p.session_uid = ?1
                AND NOT EXISTS (
                    SELECT 1 FROM session_rewind_cuts c
                     WHERE c.session_uid = p.session_uid
                       AND p.prompt_seq BETWEEN c.from_seq AND c.through_seq
                )
              ORDER BY p.prompt_seq ASC",
        )?;
        let rows = stmt.query_map(params![session_uid], checkpoint_from_row)?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        Ok(out)
    }

    /// Normalized committed rewind cuts for `session_uid`.
    #[allow(dead_code)] // Wired into live execution in Phase 2.3.
    pub fn active_cuts(&self, session_uid: &str) -> Result<Vec<RewindCut>> {
        let conn = self.read();
        let mut stmt = conn.prepare_cached(
            "SELECT from_seq, through_seq FROM session_rewind_cuts
              WHERE session_uid = ?1
              ORDER BY from_seq ASC, through_seq ASC",
        )?;
        let raw = stmt
            .query_map(params![session_uid], |row| {
                Ok(RewindCut {
                    from_seq: from_sql_u64(0, row.get(0)?, "from_seq")?,
                    through_seq: from_sql_u64(1, row.get(1)?, "through_seq")?,
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(normalize_cuts(&raw))
    }

    /// Current committed `rewind_epoch` for `session_uid` (`0` if never rewound).
    #[allow(dead_code)] // Wired into live execution in Phase 2.3.
    pub fn rewind_epoch(&self, session_uid: &str) -> Result<u64> {
        let conn = self.read();
        let epoch: i64 = conn
            .prepare_cached(
                "SELECT COALESCE(MAX(rewind_epoch), 0) FROM session_rewind_cuts
                  WHERE session_uid = ?1",
            )?
            .query_row(params![session_uid], |row| row.get(0))?;
        Ok(from_sql_u64(0, epoch, "rewind_epoch")?)
    }

    /// Batch-load `(rewind_epoch, normalized_cuts)` for every session that has at least one cut.
    /// Called once per `Daemon::listing` (zero N+1 queries).
    pub fn all_active_cuts(&self) -> Result<HashMap<String, (u64, Vec<RewindCut>)>> {
        let conn = self.read();
        let mut stmt = conn.prepare_cached(
            "SELECT session_uid, from_seq, through_seq, rewind_epoch
               FROM session_rewind_cuts
              ORDER BY session_uid ASC, from_seq ASC, through_seq ASC",
        )?;
        let mut raw_map: HashMap<String, (u64, Vec<RewindCut>)> = HashMap::new();
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            let uid: String = row.get(0)?;
            let cut = RewindCut {
                from_seq: from_sql_u64(1, row.get(1)?, "from_seq")?,
                through_seq: from_sql_u64(2, row.get(2)?, "through_seq")?,
            };
            let epoch = from_sql_u64(3, row.get(3)?, "rewind_epoch")?;
            let entry = raw_map.entry(uid).or_insert_with(|| (0, Vec::new()));
            entry.0 = entry.0.max(epoch);
            entry.1.push(cut);
        }
        Ok(raw_map
            .into_iter()
            .map(|(uid, (epoch, cuts))| (uid, (epoch, normalize_cuts(&cuts))))
            .collect())
    }

    /// Batch-load the latest active (non-undone, non-superseded) undoable `CodeAndConversation`
    /// rewind per session, including any `failed` op whose pre-revert backup snapshot was
    /// preserved. Uses partial index `rewind_ops_undoable_idx` (zero full table scan).
    pub fn all_undoable_code_reverts(&self) -> Result<HashMap<String, UndoCodeRevertState>> {
        let conn = self.read();
        let mut stmt = conn.prepare_cached(
            "SELECT session_uid, op_id, target_prompt_seq, created_at
               FROM rewind_ops
              WHERE state IN ('committed', 'failed')
                AND mode = 'code_and_conversation'
                AND backup_tree_oid IS NOT NULL
                AND undo_state IS NULL
              ORDER BY session_uid ASC, rewind_epoch ASC, created_at ASC",
        )?;
        let mut out: HashMap<String, UndoCodeRevertState> = HashMap::new();
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            let uid: String = row.get(0)?;
            out.insert(
                uid,
                UndoCodeRevertState {
                    op_id: row.get(1)?,
                    target_prompt_seq: from_sql_u64(2, row.get(2)?, "target_prompt_seq")?,
                    created_at: row.get(3)?,
                    backup_available: true,
                },
            );
        }
        Ok(out)
    }

    /// Atomically claim a new rewind operation in `Prepared` state, checking idempotency by
    /// `(session_uid, request_id)` (with payload verification), session existence, cut bounds,
    /// single-flight exclusivity, and optional `expected_epoch`.
    #[allow(dead_code, clippy::too_many_arguments)] // Wired into live execution in Phase 2.3.
    pub fn begin_rewind_op(
        &self,
        op_id: &str,
        session_uid: &str,
        request_id: &str,
        target_prompt_seq: u64,
        mode: RewindMode,
        fidelity: RewindFidelity,
        cut: RewindCut,
        expected_epoch: Option<u64>,
        target_tree_oid: Option<&str>,
        worktree_root: Option<&str>,
        now: &str,
    ) -> Result<RewindOpClaim> {
        ensure!(!op_id.trim().is_empty(), "rewind op_id must not be empty");
        ensure!(
            !request_id.trim().is_empty(),
            "rewind request_id must not be empty"
        );
        ensure!(target_prompt_seq >= 1, "target_prompt_seq must be >= 1");
        let cut = RewindCut::new(cut.from_seq, cut.through_seq)
            .context("invalid rewind cut (requires 1 <= from_seq <= through_seq)")?;
        let target_prompt_sql = to_sql_i64(target_prompt_seq, "target_prompt_seq")?;
        let cut_from_sql = to_sql_i64(cut.from_seq, "cut.from_seq")?;
        let cut_through_sql = to_sql_i64(cut.through_seq, "cut.through_seq")?;

        let mut conn = self.write();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;

        // 1. Idempotent replay by `(session_uid, request_id)` takes precedence, WITH payload check.
        if let Some(existing) = tx
            .prepare_cached(&format!(
                "SELECT {REWIND_OP_COLUMNS} FROM rewind_ops
                  WHERE session_uid = ?1 AND request_id = ?2"
            ))?
            .query_row(params![session_uid, request_id], rewind_op_from_row)
            .optional()?
        {
            if existing.target_prompt_seq == target_prompt_seq && existing.mode == mode {
                return Ok(RewindOpClaim::Existing(existing));
            }
            return Ok(RewindOpClaim::Conflict { existing });
        }

        // 2. Verify session still exists inside the same write tx (no orphan rows).
        let known: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM all_sessions WHERE session_uid = ?1)",
            params![session_uid],
            |row| row.get(0),
        )?;
        ensure!(known, "cannot begin rewind for unknown session {session_uid}");

        // 3. Single-flight guard: only one in-flight rewind op per session (also enforced by DB unique index).
        let busy: bool = tx.query_row(
            "SELECT EXISTS(
                 SELECT 1 FROM rewind_ops
                  WHERE session_uid = ?1
                    AND state IN ('prepared', 'code_reverted', 'provider_rewound')
             )",
            params![session_uid],
            |row| row.get(0),
        )?;
        if busy {
            return Ok(RewindOpClaim::Busy);
        }

        // 4. Epoch fencing.
        let current_epoch_i64: i64 = tx.query_row(
            "SELECT COALESCE(MAX(rewind_epoch), 0) FROM session_rewind_cuts
              WHERE session_uid = ?1",
            params![session_uid],
            |row| row.get(0),
        )?;
        let current_epoch = from_sql_u64(0, current_epoch_i64, "rewind_epoch")?;
        if let Some(expected) = expected_epoch {
            if expected != current_epoch {
                return Ok(RewindOpClaim::EpochMismatch { current_epoch });
            }
        }

        // 5. Cut upper bound must not exceed the highest allocated seq for this session.
        let max_seq_i64: i64 = tx.query_row(
            "SELECT COALESCE(MAX(seq), 0) FROM events WHERE session_uid = ?1",
            params![session_uid],
            |row| row.get(0),
        )?;
        let max_seq = from_sql_u64(0, max_seq_i64, "events.seq")?;
        ensure!(
            cut.through_seq <= max_seq,
            "rewind cut through_seq ({}) exceeds session max seq ({max_seq})",
            cut.through_seq
        );

        let next_epoch = current_epoch
            .checked_add(1)
            .context("rewind_epoch overflow")?;
        let next_epoch_sql = to_sql_i64(next_epoch, "rewind_epoch")?;

        tx.prepare_cached(
            "INSERT INTO rewind_ops(
                 op_id, session_uid, request_id, target_prompt_seq, mode, fidelity, state,
                 rewind_epoch, cut_from_seq, cut_through_seq, target_tree_oid, backup_tree_oid,
                 worktree_root, provider_state_json, error, undo_state, created_at, updated_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, 'prepared', ?7, ?8, ?9, ?10, NULL, ?11, NULL, NULL, NULL, ?12, ?12)",
        )?
        .execute(params![
            op_id,
            session_uid,
            request_id,
            target_prompt_sql,
            mode.as_str(),
            fidelity.as_str(),
            next_epoch_sql,
            cut_from_sql,
            cut_through_sql,
            target_tree_oid,
            worktree_root,
            now,
        ])?;

        let row = RewindOpRow {
            op_id: op_id.to_string(),
            session_uid: session_uid.to_string(),
            request_id: request_id.to_string(),
            target_prompt_seq,
            mode,
            fidelity,
            state: RewindOpState::Prepared,
            rewind_epoch: next_epoch,
            cut_from_seq: cut.from_seq,
            cut_through_seq: cut.through_seq,
            target_tree_oid: target_tree_oid.map(str::to_string),
            backup_tree_oid: None,
            worktree_root: worktree_root.map(str::to_string),
            provider_state_json: None,
            error: None,
            undo_state: None,
            created_at: now.to_string(),
            updated_at: now.to_string(),
        };
        tx.commit()?;
        Ok(RewindOpClaim::Claimed(row))
    }

    /// Advance a `rewind_ops` row along a valid state-machine edge, preserving any already-recorded
    /// pre-revert `backup_tree_oid` (write-once) and refusing illegal/terminal transitions.
    #[allow(dead_code)] // Wired into live execution in Phase 2.3.
    pub fn update_rewind_op_state(
        &self,
        op_id: &str,
        state: RewindOpState,
        backup_tree_oid: Option<&str>,
        provider_state_json: Option<&str>,
        error: Option<&str>,
        now: &str,
    ) -> Result<()> {
        let mut conn = self.write();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let current_raw: Option<String> = tx
            .prepare_cached("SELECT state FROM rewind_ops WHERE op_id = ?1")?
            .query_row(params![op_id], |row| row.get(0))
            .optional()?;
        let Some(current_raw) = current_raw else {
            bail!("rewind op {op_id} not found");
        };
        let current = RewindOpState::parse(&current_raw)
            .with_context(|| format!("invalid stored state {current_raw:?} on rewind op {op_id}"))?;
        ensure!(
            current.can_transition_via_update(state),
            "illegal rewind_op transition for {op_id}: {} -> {}",
            current.as_str(),
            state.as_str()
        );
        let updated = tx
            .prepare_cached(
                "UPDATE rewind_ops
                    SET state = ?2,
                        backup_tree_oid = COALESCE(backup_tree_oid, ?3),
                        provider_state_json = COALESCE(?4, provider_state_json),
                        error = COALESCE(?5, error),
                        updated_at = ?6
                  WHERE op_id = ?1 AND state = ?7",
            )?
            .execute(params![
                op_id,
                state.as_str(),
                backup_tree_oid,
                provider_state_json,
                error,
                now,
                current.as_str(),
            ])?;
        ensure!(updated == 1, "rewind op {op_id} state changed concurrently");
        tx.commit()?;
        Ok(())
    }

    /// Atomically commit a `rewind_ops` row (`state = 'committed'`), supersede any prior undoable
    /// code-revert backups for that session so stale backups can never resurrect after undo, and
    /// insert its `session_rewind_cuts` interval inside ONE `BEGIN IMMEDIATE` transaction.
    #[allow(dead_code)] // Wired into live execution in Phase 2.3.
    pub fn commit_rewind_op_with_cut(&self, op_id: &str, now: &str) -> Result<RewindOpRow> {
        let mut conn = self.write();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut op = tx
            .prepare_cached(&format!(
                "SELECT {REWIND_OP_COLUMNS} FROM rewind_ops WHERE op_id = ?1"
            ))?
            .query_row(params![op_id], rewind_op_from_row)
            .with_context(|| format!("rewind op {op_id} not found"))?;
        ensure!(
            op.state.is_in_flight(),
            "cannot commit rewind op {op_id} from non-in-flight state {}",
            op.state.as_str()
        );
        ensure!(
            op.cut_from_seq >= 1 && op.cut_from_seq <= op.cut_through_seq,
            "rewind op {op_id} holds invalid cut [{}, {}]",
            op.cut_from_seq,
            op.cut_through_seq
        );
        let current_epoch_i64: i64 = tx.query_row(
            "SELECT COALESCE(MAX(rewind_epoch), 0) FROM session_rewind_cuts
              WHERE session_uid = ?1",
            params![op.session_uid],
            |row| row.get(0),
        )?;
        let current_epoch = from_sql_u64(0, current_epoch_i64, "rewind_epoch")?;
        ensure!(
            op.rewind_epoch == current_epoch.saturating_add(1),
            "rewind op {op_id} epoch {} is stale (current committed epoch is {current_epoch})",
            op.rewind_epoch
        );
        let max_seq_i64: i64 = tx.query_row(
            "SELECT COALESCE(MAX(seq), 0) FROM events WHERE session_uid = ?1",
            params![op.session_uid],
            |row| row.get(0),
        )?;
        let max_seq = from_sql_u64(0, max_seq_i64, "events.seq")?;
        ensure!(
            op.cut_through_seq <= max_seq,
            "rewind op {op_id} cut through_seq ({}) exceeds session max seq ({max_seq})",
            op.cut_through_seq
        );

        let updated = tx
            .prepare_cached(
                "UPDATE rewind_ops
                    SET state = 'committed', updated_at = ?2
                  WHERE op_id = ?1
                    AND state IN ('prepared', 'code_reverted', 'provider_rewound')",
            )?
            .execute(params![op_id, now])?;
        ensure!(updated == 1, "rewind op {op_id} could not transition to committed");

        // Supersede any earlier committed or failed ops whose undo_state is still active, so
        // undoing a later code revert never resurrects an obsolete earlier backup snapshot.
        tx.prepare_cached(
            "UPDATE rewind_ops
                SET undo_state = 'superseded', updated_at = ?3
              WHERE session_uid = ?1
                AND op_id != ?2
                AND state IN ('committed', 'failed')
                AND undo_state IS NULL",
        )?
        .execute(params![op.session_uid, op_id, now])?;

        tx.prepare_cached(
            "INSERT INTO session_rewind_cuts(
                 session_uid, op_id, from_seq, through_seq, rewind_epoch, created_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
        )?
        .execute(params![
            op.session_uid,
            op.op_id,
            to_sql_i64(op.cut_from_seq, "cut_from_seq")?,
            to_sql_i64(op.cut_through_seq, "cut_through_seq")?,
            to_sql_i64(op.rewind_epoch, "rewind_epoch")?,
            now,
        ])?;

        // For an empty-prompt Claude rewind, the new host does not emit `system/init` until the
        // first post-rewind user turn runs. Clear any stale pre-rewind `claude_session_id` if no
        // post-cut `session_start` has arrived yet so an idle host exit before the first prompt
        // never silently resumes the un-rewound session without `--resume-session-at --fork-session`.
        tx.prepare_cached(
            "UPDATE sessions
                SET claude_session_id = NULL, updated_at = ?3
              WHERE session_uid = ?1
                AND agent = 'claude'
                AND claude_session_id IS NOT NULL
                AND NOT EXISTS (
                    SELECT 1 FROM events
                     WHERE session_uid = ?1
                       AND kind = 'session_start'
                       AND seq > ?2
                )",
        )?
        .execute(params![
            op.session_uid,
            to_sql_i64(op.cut_through_seq, "cut_through_seq")?,
            now,
        ])?;

        tx.commit()?;
        op.state = RewindOpState::Committed;
        op.updated_at = now.to_string();
        Ok(op)
    }

    /// Fetch a rewind operation by `op_id`.
    #[allow(dead_code)] // Wired into live execution in Phase 2.3.
    pub fn get_rewind_op(&self, op_id: &str) -> Result<Option<RewindOpRow>> {
        let conn = self.read();
        let row = conn
            .prepare_cached(&format!(
                "SELECT {REWIND_OP_COLUMNS} FROM rewind_ops WHERE op_id = ?1"
            ))?
            .query_row(params![op_id], rewind_op_from_row)
            .optional()?;
        Ok(row)
    }

    /// List all in-flight rewind operations across the fleet for startup crash recovery
    /// (`Daemon::recover_rewinds`). Uses partial index `rewind_ops_inflight_idx`.
    #[allow(dead_code)] // Wired into startup crash recovery in Phase 2.3.
    pub fn list_inflight_rewind_ops(&self) -> Result<Vec<RewindOpRow>> {
        let conn = self.read();
        let mut stmt = conn.prepare_cached(&format!(
            "SELECT {REWIND_OP_COLUMNS} FROM rewind_ops
              WHERE state IN ('prepared', 'code_reverted', 'provider_rewound')
              ORDER BY created_at ASC"
        ))?;
        let rows = stmt.query_map([], rewind_op_from_row)?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        Ok(out)
    }

    /// Mark an active committed (or failed with preserved backup) `CodeAndConversation` rewind
    /// op's backup as undone, strictly scoped to `session_uid` and non-superseded active backups.
    pub fn mark_code_revert_undone(
        &self,
        session_uid: &str,
        op_id: &str,
        now: &str,
    ) -> Result<bool> {
        let conn = self.write();
        let updated = conn
            .prepare_cached(
                "UPDATE rewind_ops
                    SET undo_state = 'undone', updated_at = ?3
                  WHERE session_uid = ?1
                    AND op_id = ?2
                    AND state IN ('committed', 'failed')
                    AND mode = 'code_and_conversation'
                    AND backup_tree_oid IS NOT NULL
                    AND undo_state IS NULL",
            )?
            .execute(params![session_uid, op_id, now])?;
        Ok(updated > 0)
    }

    /// Fetch a rewind operation by its idempotency key `(session_uid, request_id)`.
    pub fn get_rewind_op_by_request(
        &self,
        session_uid: &str,
        request_id: &str,
    ) -> Result<Option<RewindOpRow>> {
        let conn = self.read();
        let row = conn
            .prepare_cached(&format!(
                "SELECT {REWIND_OP_COLUMNS} FROM rewind_ops
                  WHERE session_uid = ?1 AND request_id = ?2"
            ))?
            .query_row(params![session_uid, request_id], rewind_op_from_row)
            .optional()?;
        Ok(row)
    }

    /// Persist `provider_state_json` on an in-flight rewind op without changing its lifecycle state
    /// (used for write-ahead marks like `codex_revert_dispatched: true` or `launched_start_uuid`
    /// and for recording ACP `ReplaySeed` payloads prior to commit).
    pub fn set_rewind_op_provider_state(
        &self,
        op_id: &str,
        provider_state_json: &str,
        now: &str,
    ) -> Result<()> {
        let conn = self.write();
        let updated = conn
            .prepare_cached(
                "UPDATE rewind_ops
                    SET provider_state_json = ?2, updated_at = ?3
                  WHERE op_id = ?1
                    AND state IN ('prepared', 'code_reverted', 'provider_rewound')",
            )?
            .execute(params![op_id, provider_state_json, now])?;
        ensure!(
            updated == 1,
            "rewind op {op_id} is missing or no longer in flight"
        );
        Ok(())
    }

    /// Monotonically extend `cut_through_seq` on an in-flight rewind op so events emitted while
    /// stopping an old hosted process (such as its `SessionEnd`) are excised inside the cut before
    /// the new forked/fresh host starts.
    pub fn extend_rewind_op_cut_through(
        &self,
        op_id: &str,
        through_seq: u64,
        now: &str,
    ) -> Result<u64> {
        let mut conn = self.write();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let (session_uid, cur_through_i64): (String, i64) = tx
            .prepare_cached(
                "SELECT session_uid, cut_through_seq FROM rewind_ops
                  WHERE op_id = ?1
                    AND state IN ('prepared', 'code_reverted', 'provider_rewound')",
            )?
            .query_row(params![op_id], |row| Ok((row.get(0)?, row.get(1)?)))
            .with_context(|| format!("rewind op {op_id} is missing or not in flight"))?;
        let cur_through = from_sql_u64(1, cur_through_i64, "cut_through_seq")?;
        let max_seq_i64: i64 = tx.query_row(
            "SELECT COALESCE(MAX(seq), 0) FROM events WHERE session_uid = ?1",
            params![session_uid],
            |row| row.get(0),
        )?;
        let max_seq = from_sql_u64(0, max_seq_i64, "events.seq")?;
        let target = through_seq.min(max_seq).max(cur_through);
        if target > cur_through {
            let target_sql = to_sql_i64(target, "cut_through_seq")?;
            tx.prepare_cached(
                "UPDATE rewind_ops
                    SET cut_through_seq = ?2, updated_at = ?3
                  WHERE op_id = ?1
                    AND state IN ('prepared', 'code_reverted', 'provider_rewound')",
            )?
            .execute(params![op_id, target_sql, now])?;
        }
        tx.commit()?;
        Ok(target)
    }

    /// Count currently visible (non-cut) events for `session_uid` with `seq >= from_seq`.
    pub fn count_visible_events_from(&self, session_uid: &str, from_seq: u64) -> Result<u64> {
        let Ok(from_sql) = i64::try_from(from_seq) else {
            return Ok(0);
        };
        let conn = self.read();
        let count: i64 = conn
            .prepare_cached(
                "SELECT COUNT(*) FROM events e
                  WHERE e.session_uid = ?1
                    AND e.seq >= ?2
                    AND NOT EXISTS (
                        SELECT 1 FROM session_rewind_cuts c
                         WHERE c.session_uid = e.session_uid
                           AND e.seq BETWEEN c.from_seq AND c.through_seq
                    )",
            )?
            .query_row(params![session_uid, from_sql], |row| row.get(0))?;
        Ok(from_sql_u64(0, count.max(0), "visible_event_count")?)
    }

    /// Batch-load visible (non-cut) prompt checkpoint counts for every session (zero N+1 in
    /// `Daemon::list_sessions`).
    pub fn all_visible_checkpoint_counts(&self) -> Result<HashMap<String, u32>> {
        let conn = self.read();
        let mut stmt = conn.prepare_cached(
            "SELECT p.session_uid, COUNT(*)
               FROM prompt_checkpoints p
              WHERE NOT EXISTS (
                    SELECT 1 FROM session_rewind_cuts c
                     WHERE c.session_uid = p.session_uid
                       AND p.prompt_seq BETWEEN c.from_seq AND c.through_seq
                )
              GROUP BY p.session_uid",
        )?;
        let mut out = HashMap::new();
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            let uid: String = row.get(0)?;
            let count: i64 = row.get(1)?;
            out.insert(uid, u32::try_from(count.max(0)).unwrap_or(u32::MAX));
        }
        Ok(out)
    }

    /// Batch-load the set of hosted `session_uid`s that carry a persisted `run_hosts.start` line
    /// (Claude / Antigravity runs started by `ccd`), avoiding N+1 lookups during fleet assembly.
    pub fn all_hosted_rewindable_uids(&self) -> Result<HashSet<String>> {
        let conn = self.read();
        let mut stmt = conn.prepare_cached(
            "SELECT session_uid FROM run_hosts WHERE start IS NOT NULL",
        )?;
        let mut out = HashSet::new();
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            out.insert(row.get(0)?);
        }
        Ok(out)
    }

    /// Metadata for a hosted Claude/Antigravity run eligible for rewind relaunch.
    ///
    /// Unlike [`Store::claude_relaunch`], this admits any non-archived hosted run regardless of
    /// its last `SessionEnd` reason (including `"Stopped"` produced when rewind itself stops the
    /// live host) and regardless of whether `claude_session_id` is currently populated.
    pub fn hosted_rewind_info(&self, session_uid: &str) -> Result<Option<HostedRewindInfo>> {
        let conn = self.read();
        let row = conn
            .prepare_cached(
                "SELECT h.start, s.claude_session_id, s.cwd, s.lifecycle
                   FROM run_hosts AS h
                   JOIN sessions AS s USING(session_uid)
                  WHERE h.session_uid = ?1
                    AND h.start IS NOT NULL
                    AND NOT EXISTS (SELECT 1 FROM archived_runs WHERE session_uid = ?1)",
            )?
            .query_row(params![session_uid], |row| {
                let lifecycle_raw: String = row.get(3)?;
                Ok(HostedRewindInfo {
                    start: row.get(0)?,
                    claude_session_id: row.get(1)?,
                    cwd: row.get(2)?,
                    lifecycle: parse_lifecycle(&lifecycle_raw),
                })
            })
            .optional()?;
        Ok(row)
    }

    /// Transition an `Exited` hosted Claude/Antigravity run to `Starting` for a rewind relaunch,
    /// resetting `run_hosts` host identity + cursor and clearing any pending account switch while
    /// preserving `sessions.claude_session_id` until the new host reports its own init.
    pub fn begin_rewind_relaunch(
        &self,
        session_uid: &str,
        start: &str,
        account: Option<&str>,
    ) -> Result<bool> {
        let mut conn = self.write();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let eligible: bool = tx.query_row(
            "SELECT EXISTS(
                 SELECT 1
                   FROM run_hosts AS h
                   JOIN sessions AS s USING(session_uid)
                  WHERE h.session_uid = ?1
                    AND s.lifecycle = ?2
                    AND h.start IS NOT NULL
                    AND NOT EXISTS (SELECT 1 FROM archived_runs WHERE session_uid = ?1)
             )",
            params![session_uid, lifecycle_str(Lifecycle::Exited)],
            |row| row.get(0),
        )?;
        if !eligible {
            return Ok(false);
        }
        tx.execute(
            "UPDATE sessions SET lifecycle = ?2, updated_at = ?3
              WHERE session_uid = ?1 AND lifecycle = ?4",
            params![
                session_uid,
                lifecycle_str(Lifecycle::Starting),
                protocol::time::now_rfc3339(),
                lifecycle_str(Lifecycle::Exited),
            ],
        )?;
        tx.execute(
            "UPDATE run_hosts
                SET host_pid = NULL, host_start_sec = NULL, host_start_usec = NULL,
                    boot_sec = NULL, boot_usec = NULL, cursor = 0, start = ?2,
                    launch_account = ?3, switching = NULL
              WHERE session_uid = ?1",
            params![session_uid, start, serde_json::json!(account).to_string()],
        )?;
        tx.commit()?;
        Ok(true)
    }

    /// Conditionally restore `run_hosts.start` back to `prior_start` iff `run_hosts.start` still
    /// matches `expected_start_uuid`, so a definitively failed or aborted rewind launch never
    /// clobbers a previously committed rewind's launch options.
    pub fn restore_run_host_start(
        &self,
        session_uid: &str,
        expected_start_uuid: &str,
        prior_start: &str,
    ) -> Result<bool> {
        let conn = self.write();
        let updated = conn
            .prepare_cached(
                "UPDATE run_hosts
                    SET start = ?3
                  WHERE session_uid = ?1
                    AND json_extract(start, '$.uuid') = ?2",
            )?
            .execute(params![session_uid, expected_start_uuid, prior_start])?;
        Ok(updated == 1)
    }

    /// Clear every persisted open approval card and in-flight turn/answer mutation claim for
    /// `session_uid` inside one `BEGIN IMMEDIATE` transaction, returning
    /// `(claude_request_ids, codex_request_ids)`.
    pub fn clear_session_pending_approvals(
        &self,
        session_uid: &str,
        now: &str,
    ) -> Result<(Vec<String>, Vec<String>)> {
        let mut conn = self.write();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let claude_ids = tx
            .prepare_cached(
                "SELECT request_id FROM pending_approvals WHERE session_uid = ?1",
            )?
            .query_map(params![session_uid], |row| row.get(0))?
            .collect::<rusqlite::Result<Vec<String>>>()?;
        let codex_ids = tx
            .prepare_cached(
                "SELECT request_id FROM codex_pending_approvals WHERE session_uid = ?1",
            )?
            .query_map(params![session_uid], |row| row.get(0))?
            .collect::<rusqlite::Result<Vec<String>>>()?;
        tx.prepare_cached("DELETE FROM pending_approvals WHERE session_uid = ?1")?
            .execute(params![session_uid])?;
        tx.prepare_cached("DELETE FROM codex_pending_approvals WHERE session_uid = ?1")?
            .execute(params![session_uid])?;
        tx.prepare_cached("DELETE FROM answer_claims WHERE session_uid = ?1")?
            .execute(params![session_uid])?;
        tx.prepare_cached(
            "UPDATE text_mutations
                SET status = 'indeterminate', settled_at = ?2
              WHERE session_uid = ?1
                AND status = 'applying'",
        )?
        .execute(params![session_uid, now])?;
        tx.prepare_cached(
            "UPDATE mutation_ledger
                SET status = 'indeterminate', settled_at = ?2
              WHERE session_uid = ?1
                AND operation_kind IN ('answer', 'compose', 'interrupt')
                AND status = 'applying'",
        )?
        .execute(params![session_uid, now])?;
        tx.commit()?;
        Ok((claude_ids, codex_ids))
    }

    /// Return `(op_id, replay_seed)` if the session's **most recent committed** rewind carries an
    /// unconsumed ACP `ReplaySeed` preamble (`seed_consumed == false`).
    ///
    /// Checking only the latest committed epoch ensures a subsequent `Exact` rewind (e.g. back to
    /// Turn #1) or newer `ReplaySeed` automatically supersedes any older unconsumed seed.
    pub fn latest_pending_replay_seed(
        &self,
        session_uid: &str,
    ) -> Result<Option<(String, String)>> {
        let conn = self.read();
        let row: Option<(String, Option<String>)> = conn
            .prepare_cached(
                "SELECT op_id, provider_state_json
                   FROM rewind_ops
                  WHERE session_uid = ?1
                    AND state = 'committed'
                  ORDER BY rewind_epoch DESC
                  LIMIT 1",
            )?
            .query_row(params![session_uid], |r| Ok((r.get(0)?, r.get(1)?)))
            .optional()?;
        let Some((op_id, Some(raw))) = row else {
            return Ok(None);
        };
        let Ok(val) = serde_json::from_str::<serde_json::Value>(&raw) else {
            return Ok(None);
        };
        let consumed = val
            .get("seed_consumed")
            .and_then(serde_json::Value::as_bool)
            .unwrap_or(true);
        if consumed {
            return Ok(None);
        }
        let Some(seed) = val
            .get("pending_replay_seed")
            .and_then(serde_json::Value::as_str)
            .filter(|s| !s.is_empty())
        else {
            return Ok(None);
        };
        Ok(Some((op_id, seed.to_string())))
    }

    /// Mark an ACP `ReplaySeed` preamble as consumed (`seed_consumed = true`) so it is never
    /// injected twice. When `op_id` is `None`, targets the latest committed op for `session_uid`.
    pub fn consume_replay_seed(
        &self,
        session_uid: &str,
        op_id: Option<&str>,
        now: &str,
    ) -> Result<bool> {
        // Fast read-only check so normal Claude or unrewound ACP sends never contend on the
        // SQLite write lock.
        if self.latest_pending_replay_seed(session_uid)?.is_none() {
            return Ok(false);
        }
        let mut conn = self.write();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let target: Option<(String, Option<String>)> = match op_id {
            Some(id) => tx
                .prepare_cached(
                    "SELECT op_id, provider_state_json
                       FROM rewind_ops
                      WHERE session_uid = ?1 AND op_id = ?2 AND state = 'committed'",
                )?
                .query_row(params![session_uid, id], |r| Ok((r.get(0)?, r.get(1)?)))
                .optional()?,
            None => tx
                .prepare_cached(
                    "SELECT op_id, provider_state_json
                       FROM rewind_ops
                      WHERE session_uid = ?1 AND state = 'committed'
                      ORDER BY rewind_epoch DESC
                      LIMIT 1",
                )?
                .query_row(params![session_uid], |r| Ok((r.get(0)?, r.get(1)?)))
                .optional()?,
        };
        let Some((resolved_op_id, Some(raw))) = target else {
            return Ok(false);
        };
        let Ok(mut val) = serde_json::from_str::<serde_json::Value>(&raw) else {
            return Ok(false);
        };
        if val
            .get("seed_consumed")
            .and_then(serde_json::Value::as_bool)
            != Some(false)
        {
            return Ok(false);
        }
        if let Some(obj) = val.as_object_mut() {
            obj.insert("seed_consumed".to_string(), serde_json::Value::Bool(true));
        } else {
            return Ok(false);
        }
        let updated_json = serde_json::to_string(&val)?;
        let updated = tx
            .prepare_cached(
                "UPDATE rewind_ops
                    SET provider_state_json = ?2, updated_at = ?3
                  WHERE op_id = ?1",
            )?
            .execute(params![resolved_op_id, updated_json, now])?;
        tx.commit()?;
        Ok(updated > 0)
    }

    /// True if `session_uid` has any visible (non-cut) `UserMessage` event strictly before
    /// `before_seq` (used to distinguish true Turn #1 from inherited/pre-checkpoint prompts).
    pub fn has_visible_user_message_before(
        &self,
        session_uid: &str,
        before_seq: u64,
    ) -> Result<bool> {
        let Ok(before_sql) = i64::try_from(before_seq) else {
            return Ok(false);
        };
        let conn = self.read();
        let exists: bool = conn
            .prepare_cached(
                "SELECT EXISTS(
                     SELECT 1 FROM events e
                      WHERE e.session_uid = ?1
                        AND e.seq < ?2
                        AND e.kind = 'user_message'
                        AND NOT EXISTS (
                            SELECT 1 FROM session_rewind_cuts c
                             WHERE c.session_uid = e.session_uid
                               AND e.seq BETWEEN c.from_seq AND c.through_seq
                        )
                 )",
            )?
            .query_row(params![session_uid, before_sql], |r| r.get(0))?;
        Ok(exists)
    }

    /// Cut-aware idle/busy check for an Antigravity (ACP) run: ACP does not emit `SessionStart`,
    /// so a live ACP run is considered mid-turn when its newest visible lifecycle/prompt event is
    /// a `user_message` not yet followed by `turn_complete` or `session_end`.
    pub fn acp_turn_running(&self, session_uid: &str) -> Result<bool> {
        let conn = self.read();
        let newest: Option<String> = conn
            .prepare_cached(
                "SELECT e.kind FROM events e
                  WHERE e.session_uid = ?1
                    AND e.kind IN ('user_message', 'turn_complete', 'session_end')
                    AND NOT EXISTS (
                        SELECT 1 FROM session_rewind_cuts c
                         WHERE c.session_uid = e.session_uid
                           AND e.seq BETWEEN c.from_seq AND c.through_seq
                    )
                  ORDER BY e.seq DESC
                  LIMIT 1",
            )?
            .query_row(params![session_uid], |r| r.get(0))
            .optional()?;
        Ok(newest.as_deref() == Some("user_message"))
    }

    /// Return up to `limit` of the **newest** visible (non-cut) `user_message` / `agent_message`
    /// events strictly before `before_seq`, returned in chronological (ascending `seq`) order.
    ///
    /// Used for ACP Turn 2+ `ReplaySeed` construction so long tool-heavy sessions always keep the
    /// most recent dialogue turns right before the rewound prompt rather than truncating at the
    /// earliest events.
    pub fn visible_conversation_events_before(
        &self,
        session_uid: &str,
        before_seq: u64,
        limit: u32,
    ) -> Result<Vec<Event>> {
        if before_seq <= 1 || limit == 0 {
            return Ok(Vec::new());
        }
        let before_sql = i64::try_from(before_seq).unwrap_or(i64::MAX);
        let conn = self.read();
        let mut stmt = conn.prepare_cached(
            "SELECT e.seq, e.session_id, e.ts, e.kind, e.payload, e.source, e.source_event_id, e.turn_id, e.item_id
               FROM events e
              WHERE e.session_uid = ?1
                AND e.seq < ?2
                AND e.kind IN ('user_message', 'agent_message')
                AND NOT EXISTS (
                    SELECT 1 FROM session_rewind_cuts c
                     WHERE c.session_uid = e.session_uid
                       AND e.seq BETWEEN c.from_seq AND c.through_seq
                )
              ORDER BY e.seq DESC
              LIMIT ?3",
        )?;
        let mut out = stmt
            .query_map(params![session_uid, before_sql, i64::from(limit)], |row| {
                event_from_row(session_uid, row)
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        out.reverse();
        Ok(out)
    }

    /// Read-only list of well-formed Claude account IDs to search for JSONL transcripts in
    /// priority order: the run's recorded account -> active Claude account -> all registered
    /// Claude accounts. Performs zero filesystem mutations (`mkdir`/`chmod`).
    pub fn claude_account_candidate_ids(&self, session_uid: &str) -> Result<Vec<String>> {
        let mut ids: Vec<String> = Vec::new();
        let mut push_unique = |id: String| {
            if protocol::uid::is_well_formed(&id) && !ids.contains(&id) {
                ids.push(id);
            }
        };
        if let Some(run_id) = self.run_account_id(session_uid)? {
            push_unique(run_id);
        }
        if let Some(active) = self.active_account("claude")? {
            push_unique(active.id);
        }
        for account in self.accounts()? {
            if account.agent == "claude" {
                push_unique(account.id);
            }
        }
        Ok(ids)
    }
}

/// Hosted Claude/Antigravity session metadata needed to relaunch for rewind.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HostedRewindInfo {
    pub start: String,
    pub claude_session_id: Option<String>,
    pub cwd: String,
    pub lifecycle: Lifecycle,
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::{DeleteOutcome, RunNotes};
    use protocol::agent::AgentKind;
    use protocol::event::{EventKind, Lifecycle, PendingEvent, SessionKey, Source};
    use protocol::proc_identity::{BirthIdentity, ProcessIdentity};

    fn make_session(store: &Store, uid: &str) -> SessionKey {
        let key = SessionKey::new(uid, format!("cc-{uid}"));
        let row = crate::store::SessionRow {
            session_uid: key.uid.clone(),
            session_id: key.name.clone(),
            cwd: "/tmp/repo".into(),
            claude_session_id: Some("claude-sess-1".into()),
            transcript_path: None,
            lifecycle: Lifecycle::Live,
            created_at: "2026-11-30T00:00:00Z".into(),
            updated_at: "2026-11-30T00:00:00Z".into(),
            agent: AgentKind::Claude,
            codex_thread_id: None,
        };
        store.begin_run(&row, uid, None, None).unwrap();
        key
    }

    fn seed_events(store: &Store, key: &SessionKey, count: u64) {
        for i in 1..=count {
            let mut ev = PendingEvent::new(
                key,
                EventKind::UserMessage,
                serde_json::json!({ "text": format!("msg-{i}") }),
                Source::Daemon,
            );
            ev.source_event_id = Some(format!("e:{i}"));
            store.append_event(&ev).unwrap();
        }
    }

    #[test]
    fn cut_aware_queries_skip_excised_ranges_and_preserve_append_only_events() {
        let store = Store::open_temp("rewind-cuts");
        let key = make_session(&store, "01REWIND000000000000000001");

        // Append 10 events including a model change inside the soon-to-be-cut span.
        for i in 1..=10 {
            let mut ev = if i == 1 {
                PendingEvent::new(
                    &key,
                    EventKind::SessionStart,
                    serde_json::json!({ "model": "claude-sonnet-4-6" }),
                    Source::Sdk,
                )
            } else if i == 5 {
                PendingEvent::new(
                    &key,
                    EventKind::SessionStart,
                    serde_json::json!({ "model": "claude-opus-4-6" }),
                    Source::Sdk,
                )
            } else {
                PendingEvent::new(
                    &key,
                    EventKind::UserMessage,
                    serde_json::json!({ "text": format!("msg-{i}") }),
                    Source::Daemon,
                )
            };
            ev.source_event_id = Some(format!("e:{i}"));
            store.append_event(&ev).unwrap();
        }

        // Before rewind, session_facts sees the newer model from seq 5.
        let facts_before = store.session_facts(&key.uid).unwrap();
        assert_eq!(
            facts_before.model.as_ref().map(|f| f.value.as_str()),
            Some("claude-opus-4-6")
        );

        // Begin and commit a rewind cutting seq [4, 8].
        let claim = store
            .begin_rewind_op(
                "op-1",
                &key.uid,
                "req-1",
                4,
                RewindMode::ConversationOnly,
                RewindFidelity::Exact,
                RewindCut::new(4, 8).unwrap(),
                Some(0),
                None,
                None,
                "2026-11-30T00:01:00Z",
            )
            .unwrap();
        assert!(matches!(claim, RewindOpClaim::Claimed(ref op) if op.rewind_epoch == 1));
        store
            .commit_rewind_op_with_cut("op-1", "2026-11-30T00:01:01Z")
            .unwrap();

        // Append-only guarantee: raw table still holds all 10 events!
        assert_eq!(store.count_events(&key.uid).unwrap(), 10);

        // Forward visible replay skips [4, 8].
        let visible_fwd: Vec<u64> = store
            .events_after_visible(&key.uid, 0, 20)
            .unwrap()
            .into_iter()
            .map(|e| e.seq)
            .collect();
        assert_eq!(visible_fwd, vec![1, 2, 3, 9, 10]);

        // Huge after_seq (> i64::MAX) returns empty safely without wraparound.
        assert!(store
            .events_after_visible(&key.uid, u64::MAX, 20)
            .unwrap()
            .is_empty());
        assert_eq!(
            store
                .events_after_visible_with_watermark(&key.uid, u64::MAX, 20)
                .unwrap(),
            (Vec::new(), u64::MAX)
        );

        // Backward visible pagination starting right after the cut skips straight to [1, 2, 3].
        let visible_back: Vec<u64> = store
            .events_before_visible(&key.uid, 9, 5)
            .unwrap()
            .into_iter()
            .map(|e| e.seq)
            .collect();
        assert_eq!(visible_back, vec![1, 2, 3]);

        // Cut-aware session_facts ignores the cut seq 5 model change and restores seq 1 model.
        let facts_after = store.session_facts(&key.uid).unwrap();
        assert_eq!(
            facts_after.model.as_ref().map(|f| f.value.as_str()),
            Some("claude-sonnet-4-6")
        );
        assert_eq!(store.rewind_epoch(&key.uid).unwrap(), 1);
        assert_eq!(
            store.active_cuts(&key.uid).unwrap(),
            vec![RewindCut {
                from_seq: 4,
                through_seq: 8
            }]
        );
    }

    #[test]
    fn delivered_uuids_bind_onto_prompt_checkpoints_atomically_and_snapshots_are_write_once() {
        let store = Store::open_temp("rewind-delivered");
        let key = make_session(&store, "01REWIND000000000000000002");
        let host = ProcessIdentity {
            pid: 4242,
            birth: BirthIdentity {
                start_sec: 100,
                start_usec: 200,
            },
        };
        store.record_host(&key.uid, &host, None).unwrap();

        let mut prompt_ev = PendingEvent::new(
            &key,
            EventKind::UserMessage,
            serde_json::json!({ "text": "Fix tests" }),
            Source::Daemon,
        );
        prompt_ev.source_event_id = Some("say:u-prompt-1".into());
        let filed = store.append_event(&prompt_ev).unwrap().unwrap();

        let notes = RunNotes {
            delivered_uuids: vec!["u-prompt-1".into()],
            ..RunNotes::default()
        };
        store
            .append_host_message(&key.uid, &host, 1, &[], &notes)
            .unwrap();

        let cp = store
            .get_prompt_checkpoint(&key.uid, filed.seq)
            .unwrap()
            .unwrap();
        assert_eq!(cp.claude_user_uuid.as_deref(), Some("u-prompt-1"));

        // Write-once snapshot binding: second bind MUST NOT overwrite the original pre-turn tree.
        assert!(store
            .bind_checkpoint_snapshot(&key.uid, filed.seq, "/tmp/repo", Some("head-1"), "tree-1")
            .unwrap());
        assert!(!store
            .bind_checkpoint_snapshot(&key.uid, filed.seq, "/tmp/other", Some("head-2"), "tree-2")
            .unwrap());
        let cp = store
            .get_prompt_checkpoint(&key.uid, filed.seq)
            .unwrap()
            .unwrap();
        assert_eq!(cp.snapshot_tree_oid.as_deref(), Some("tree-1"));
        assert_eq!(cp.worktree_root.as_deref(), Some("/tmp/repo"));
        assert_eq!(cp.head_oid.as_deref(), Some("head-1"));
    }

    #[test]
    fn rewind_ops_enforce_state_machine_idempotency_conflict_fencing_and_backup_superseding() {
        let store = Store::open_temp("rewind-ops");
        let key = make_session(&store, "01REWIND000000000000000003");
        seed_events(&store, &key, 10);
        let cut = RewindCut::new(2, 5).unwrap();

        // Cut exceeding max seq is rejected.
        assert!(store
            .begin_rewind_op(
                "op-oob",
                &key.uid,
                "req-oob",
                2,
                RewindMode::ConversationOnly,
                RewindFidelity::Exact,
                RewindCut::new(2, 99).unwrap(),
                Some(0),
                None,
                None,
                "2026-11-30T00:00:00Z",
            )
            .is_err());

        // Stale expected_epoch refused.
        let mismatch = store
            .begin_rewind_op(
                "op-stale",
                &key.uid,
                "req-stale",
                2,
                RewindMode::ConversationOnly,
                RewindFidelity::Exact,
                cut,
                Some(9),
                None,
                None,
                "2026-11-30T00:00:00Z",
            )
            .unwrap();
        assert_eq!(mismatch, RewindOpClaim::EpochMismatch { current_epoch: 0 });

        // First claim succeeds.
        let claimed = store
            .begin_rewind_op(
                "op-1",
                &key.uid,
                "req-1",
                2,
                RewindMode::CodeAndConversation,
                RewindFidelity::Exact,
                cut,
                Some(0),
                Some("tree-before"),
                Some("/tmp/repo"),
                "2026-11-30T00:00:01Z",
            )
            .unwrap();
        assert!(matches!(claimed, RewindOpClaim::Claimed(ref op) if op.op_id == "op-1"));

        // While op-1 is in-flight, even an Exited session MUST NOT be deleted or pruned.
        store.set_lifecycle(&key.uid, Lifecycle::Exited).unwrap();
        assert!(matches!(
            store.delete_exited_session(&key.uid).unwrap(),
            DeleteOutcome::NotExited { .. }
        ));
        assert!(store.prune_exited_sessions(&[], true).unwrap().is_empty());
        store.set_lifecycle(&key.uid, Lifecycle::Live).unwrap();

        // Duplicate request_id with identical payload returns Existing.
        let replay = store
            .begin_rewind_op(
                "op-1-dup",
                &key.uid,
                "req-1",
                2,
                RewindMode::CodeAndConversation,
                RewindFidelity::Exact,
                cut,
                Some(0),
                None,
                None,
                "2026-11-30T00:00:02Z",
            )
            .unwrap();
        assert!(matches!(replay, RewindOpClaim::Existing(ref op) if op.op_id == "op-1"));

        // Duplicate request_id with DIFFERENT mode/prompt returns Conflict (never silently replays).
        let conflict = store
            .begin_rewind_op(
                "op-1-conflict",
                &key.uid,
                "req-1",
                3,
                RewindMode::ConversationOnly,
                RewindFidelity::Exact,
                cut,
                Some(0),
                None,
                None,
                "2026-11-30T00:00:02Z",
            )
            .unwrap();
        assert!(matches!(conflict, RewindOpClaim::Conflict { .. }));

        // Different request_id while in-flight gets Busy.
        let busy = store
            .begin_rewind_op(
                "op-2",
                &key.uid,
                "req-2",
                2,
                RewindMode::ConversationOnly,
                RewindFidelity::Exact,
                cut,
                Some(0),
                None,
                None,
                "2026-11-30T00:00:03Z",
            )
            .unwrap();
        assert_eq!(busy, RewindOpClaim::Busy);

        // Transitioning directly to Committed via update_rewind_op_state MUST fail.
        assert!(store
            .update_rewind_op_state(
                "op-1",
                RewindOpState::Committed,
                None,
                None,
                None,
                "2026-11-30T00:00:03Z",
            )
            .is_err());

        // Write-once backup_tree_oid: CodeReverted records backup-tree-1; ProviderRewound MUST NOT clobber it.
        store
            .update_rewind_op_state(
                "op-1",
                RewindOpState::CodeReverted,
                Some("backup-tree-1"),
                None,
                None,
                "2026-11-30T00:00:04Z",
            )
            .unwrap();
        store
            .update_rewind_op_state(
                "op-1",
                RewindOpState::ProviderRewound,
                Some("backup-tree-SHOULD-NOT-OVERWRITE"),
                None,
                None,
                "2026-11-30T00:00:04Z",
            )
            .unwrap();
        assert_eq!(
            store.get_rewind_op("op-1").unwrap().unwrap().backup_tree_oid.as_deref(),
            Some("backup-tree-1")
        );

        store
            .commit_rewind_op_with_cut("op-1", "2026-11-30T00:00:05Z")
            .unwrap();

        // Terminal Committed op cannot transition to Failed or commit again.
        assert!(store
            .update_rewind_op_state(
                "op-1",
                RewindOpState::Failed,
                None,
                None,
                Some("nope"),
                "2026-11-30T00:00:06Z",
            )
            .is_err());
        assert!(store
            .commit_rewind_op_with_cut("op-1", "2026-11-30T00:00:06Z")
            .is_err());

        // Undoable backup is visible for op-1.
        let undoables = store.all_undoable_code_reverts().unwrap();
        assert_eq!(undoables[&key.uid].op_id, "op-1");

        // Second CodeAndConversation commit (op-2) supersedes op-1's backup.
        let claimed2 = store
            .begin_rewind_op(
                "op-2",
                &key.uid,
                "req-2",
                6,
                RewindMode::CodeAndConversation,
                RewindFidelity::Exact,
                RewindCut::new(6, 8).unwrap(),
                Some(1),
                Some("tree-2"),
                Some("/tmp/repo"),
                "2026-11-30T00:00:07Z",
            )
            .unwrap();
        assert!(matches!(claimed2, RewindOpClaim::Claimed(ref op) if op.rewind_epoch == 2));
        store
            .update_rewind_op_state(
                "op-2",
                RewindOpState::CodeReverted,
                Some("backup-tree-2"),
                None,
                None,
                "2026-11-30T00:00:08Z",
            )
            .unwrap();
        store
            .commit_rewind_op_with_cut("op-2", "2026-11-30T00:00:09Z")
            .unwrap();
        assert_eq!(store.all_undoable_code_reverts().unwrap()[&key.uid].op_id, "op-2");

        // Wrong session_uid cannot undo op-2; superseded op-1 cannot be undone.
        assert!(!store
            .mark_code_revert_undone("wrong-session", "op-2", "2026-11-30T00:00:10Z")
            .unwrap());
        assert!(!store
            .mark_code_revert_undone(&key.uid, "op-1", "2026-11-30T00:00:10Z")
            .unwrap());

        // Undoing op-2 clears undo_code_revert completely (MUST NOT resurrect stale op-1!).
        assert!(store
            .mark_code_revert_undone(&key.uid, "op-2", "2026-11-30T00:00:11Z")
            .unwrap());
        assert!(!store
            .all_undoable_code_reverts()
            .unwrap()
            .contains_key(&key.uid));

        // A Failed/RolledBack op can NEVER be revived by commit_rewind_op_with_cut.
        store
            .begin_rewind_op(
                "op-fail",
                &key.uid,
                "req-fail",
                9,
                RewindMode::ConversationOnly,
                RewindFidelity::Exact,
                RewindCut::new(9, 10).unwrap(),
                Some(2),
                None,
                None,
                "2026-11-30T00:00:12Z",
            )
            .unwrap();
        store
            .update_rewind_op_state(
                "op-fail",
                RewindOpState::Failed,
                None,
                None,
                Some("boom"),
                "2026-11-30T00:00:13Z",
            )
            .unwrap();
        assert!(store
            .commit_rewind_op_with_cut("op-fail", "2026-11-30T00:00:14Z")
            .is_err());
        assert_eq!(store.rewind_epoch(&key.uid).unwrap(), 2);
    }
}
