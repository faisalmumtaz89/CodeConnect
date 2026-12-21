//! SQLite persistence for prompt checkpoints, append-only rewind cuts, and rewind operations
//! (schema version 8, protocol minor 77).
//!
//! Kept in its own focused module (`impl Store`) so `store.rs` stays readable while sharing the
//! exact same single-writer + reader-pool discipline and `SESSION_SCOPED_TABLES` sweep contract.

use std::collections::{HashMap, HashSet};

use anyhow::{bail, ensure, Context, Result};
use protocol::event::Lifecycle;
use protocol::rewind::{normalize_cuts, RewindCut};
use rusqlite::{params, Connection, OptionalExtension, TransactionBehavior};

use crate::store::{lifecycle_str, parse_lifecycle, Store};

// The newest clear in the caller's session and sequence range, or zero before any clear.
macro_rules! last_clear {
    ($scope:literal) => {
        concat!(
            "COALESCE((SELECT MAX(seq) FROM events WHERE ",
            $scope,
            " AND kind = 'notification' AND json_extract(payload,'$.notification_type') = 'conversation_cleared'), 0)"
        )
    };
}
pub(crate) use last_clear;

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

/// One visible prompt a rewind can return to (`prompt_checkpoints`), with the provider anchor it
/// is rewound by: Claude's user-message uuid, or Codex's turn id.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PromptCheckpointRow {
    pub prompt_seq: u64,
    pub request_uuid: Option<String>,
    pub claude_user_uuid: Option<String>,
    pub codex_turn_id: Option<String>,
}

/// Durable lifecycle states for a row in `rewind_ops`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RewindOpState {
    Prepared,
    ProviderRewound,
    Committed,
    Failed,
}

impl RewindOpState {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Prepared => "prepared",
            Self::ProviderRewound => "provider_rewound",
            Self::Committed => "committed",
            Self::Failed => "failed",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw {
            "prepared" => Some(Self::Prepared),
            "provider_rewound" => Some(Self::ProviderRewound),
            "committed" => Some(Self::Committed),
            "failed" => Some(Self::Failed),
            _ => None,
        }
    }

    pub fn is_in_flight(self) -> bool {
        matches!(self, Self::Prepared | Self::ProviderRewound)
    }

    /// Valid transitions permitted through [`Store::update_rewind_op_state`].
    ///
    /// Transitions INTO `Committed` are intentionally forbidden here so an op can only reach
    /// `Committed` atomically alongside its `session_rewind_cuts` row via
    /// [`Store::commit_rewind_op_with_cut`]. Terminal states (`Committed`, `Failed`) never
    /// transition out.
    pub fn can_transition_via_update(self, next: Self) -> bool {
        matches!(
            (self, next),
            (Self::Prepared, Self::ProviderRewound | Self::Failed)
                | (Self::ProviderRewound, Self::Failed)
        )
    }
}

/// One durable rewind operation (`rewind_ops`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RewindOpRow {
    pub op_id: String,
    pub session_uid: String,
    pub request_id: String,
    pub target_prompt_seq: u64,
    pub state: RewindOpState,
    pub rewind_epoch: u64,
    pub cut_from_seq: u64,
    pub cut_through_seq: u64,
    pub provider_state_json: Option<String>,
    pub error: Option<String>,
    pub created_at: String,
    pub updated_at: String,
}

/// Outcome of atomically claiming `(session_uid, request_id)` in `rewind_ops`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RewindOpClaim {
    /// Newly inserted in `Prepared` state; caller owns execution.
    Claimed(RewindOpRow),
    /// An operation with the exact same `(session_uid, request_id, target_prompt_seq)` already
    /// exists (safe idempotent replay).
    Existing(RewindOpRow),
    /// An operation with the same `(session_uid, request_id)` already exists, but for a DIFFERENT
    /// `target_prompt_seq`. Caller must refuse rather than silently replay.
    Conflict { existing: RewindOpRow },
    /// Another in-flight rewind op is currently active for this session.
    Busy,
    /// Client's `expected_epoch` did not match the session's current `rewind_epoch`.
    EpochMismatch { current_epoch: u64 },
}

fn checkpoint_from_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<PromptCheckpointRow> {
    Ok(PromptCheckpointRow {
        prompt_seq: from_sql_u64(0, row.get(0)?, "prompt_seq")?,
        request_uuid: row.get(1)?,
        claude_user_uuid: row.get(2)?,
        codex_turn_id: row.get(3)?,
    })
}

fn rewind_op_from_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<RewindOpRow> {
    let state_raw: String = row.get(4)?;
    let state = RewindOpState::parse(&state_raw).ok_or_else(|| {
        rusqlite::Error::FromSqlConversionFailure(
            4,
            rusqlite::types::Type::Text,
            format!("invalid rewind op state: {state_raw}").into(),
        )
    })?;
    Ok(RewindOpRow {
        op_id: row.get(0)?,
        session_uid: row.get(1)?,
        request_id: row.get(2)?,
        target_prompt_seq: from_sql_u64(3, row.get(3)?, "target_prompt_seq")?,
        state,
        rewind_epoch: from_sql_u64(5, row.get(5)?, "rewind_epoch")?,
        cut_from_seq: from_sql_u64(6, row.get(6)?, "cut_from_seq")?,
        cut_through_seq: from_sql_u64(7, row.get(7)?, "cut_through_seq")?,
        provider_state_json: row.get(8)?,
        error: row.get(9)?,
        created_at: row.get(10)?,
        updated_at: row.get(11)?,
    })
}

const REWIND_OP_COLUMNS: &str = "op_id, session_uid, request_id, target_prompt_seq, state, \
    rewind_epoch, cut_from_seq, cut_through_seq, provider_state_json, error, created_at, updated_at";

const CHECKPOINT_COLUMNS: &str = "prompt_seq, request_uuid, claude_user_uuid, codex_turn_id";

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
    let updated = tx
        .prepare_cached(
            "UPDATE prompt_checkpoints
            SET claude_user_uuid = ?3
          WHERE session_uid = ?1
            AND request_uuid = ?2
            AND claude_user_uuid IS NULL",
        )?
        .execute(params![session_uid, uuid, uuid])?;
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
    let updated = tx
        .prepare_cached(
            "UPDATE prompt_checkpoints
            SET claude_user_uuid = ?3
          WHERE session_uid = ?1
            AND prompt_seq = ?2
            AND claude_user_uuid IS NULL",
        )?
        .execute(params![session_uid, seq, uuid])?;
    Ok(updated > 0)
}

impl Store {
    /// Fetch one prompt checkpoint by `(session_uid, prompt_seq)`.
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
    #[cfg(test)]
    pub fn list_visible_checkpoints(&self, session_uid: &str) -> Result<Vec<PromptCheckpointRow>> {
        let conn = self.read();
        let mut stmt = conn.prepare_cached(
            "SELECT p.prompt_seq, p.request_uuid, p.claude_user_uuid, p.codex_turn_id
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

    /// Atomically claim a new rewind operation in `Prepared` state, checking idempotency by
    /// `(session_uid, request_id)` (with payload verification), session existence, cut bounds,
    /// single-flight exclusivity, and `expected_epoch`.
    #[allow(clippy::too_many_arguments)]
    pub fn begin_rewind_op(
        &self,
        op_id: &str,
        session_uid: &str,
        request_id: &str,
        target_prompt_seq: u64,
        cut: RewindCut,
        expected_epoch: u64,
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
            if existing.target_prompt_seq == target_prompt_seq {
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
        ensure!(
            known,
            "cannot begin rewind for unknown session {session_uid}"
        );

        // 3. Single-flight guard: only one in-flight rewind op per session (also enforced by DB unique index).
        let busy: bool = tx.query_row(
            "SELECT EXISTS(
                 SELECT 1 FROM rewind_ops
                  WHERE session_uid = ?1
                    AND state IN ('prepared', 'provider_rewound')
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
        if expected_epoch != current_epoch {
            return Ok(RewindOpClaim::EpochMismatch { current_epoch });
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
                 op_id, session_uid, request_id, target_prompt_seq, state, rewind_epoch,
                 cut_from_seq, cut_through_seq, provider_state_json, error, created_at, updated_at
             ) VALUES (?1, ?2, ?3, ?4, 'prepared', ?5, ?6, ?7, NULL, NULL, ?8, ?8)",
        )?
        .execute(params![
            op_id,
            session_uid,
            request_id,
            target_prompt_sql,
            next_epoch_sql,
            cut_from_sql,
            cut_through_sql,
            now,
        ])?;

        let row = RewindOpRow {
            op_id: op_id.to_string(),
            session_uid: session_uid.to_string(),
            request_id: request_id.to_string(),
            target_prompt_seq,
            state: RewindOpState::Prepared,
            rewind_epoch: next_epoch,
            cut_from_seq: cut.from_seq,
            cut_through_seq: cut.through_seq,
            provider_state_json: None,
            error: None,
            created_at: now.to_string(),
            updated_at: now.to_string(),
        };
        tx.commit()?;
        Ok(RewindOpClaim::Claimed(row))
    }

    /// Advance a `rewind_ops` row along a valid state-machine edge, refusing illegal/terminal
    /// transitions.
    pub fn update_rewind_op_state(
        &self,
        op_id: &str,
        state: RewindOpState,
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
        let current = RewindOpState::parse(&current_raw).with_context(|| {
            format!("invalid stored state {current_raw:?} on rewind op {op_id}")
        })?;
        ensure!(
            current.can_transition_via_update(state)
                || (current == RewindOpState::Prepared && state == current && error.is_some()),
            "illegal rewind_op transition for {op_id}: {} -> {}",
            current.as_str(),
            state.as_str()
        );
        let updated = tx
            .prepare_cached(
                "UPDATE rewind_ops
                    SET state = ?2,
                        error = COALESCE(?3, error),
                        updated_at = ?4
                  WHERE op_id = ?1 AND state = ?5",
            )?
            .execute(params![op_id, state.as_str(), error, now, current.as_str()])?;
        ensure!(updated == 1, "rewind op {op_id} state changed concurrently");
        tx.commit()?;
        Ok(())
    }

    /// Atomically commit a `rewind_ops` row (`state = 'committed'`) and insert its
    /// `session_rewind_cuts` interval inside ONE `BEGIN IMMEDIATE` transaction.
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
                    AND state IN ('prepared', 'provider_rewound')",
            )?
            .execute(params![op_id, now])?;
        ensure!(
            updated == 1,
            "rewind op {op_id} could not transition to committed"
        );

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
    pub fn list_inflight_rewind_ops(&self) -> Result<Vec<RewindOpRow>> {
        let conn = self.read();
        let mut stmt = conn.prepare_cached(&format!(
            "SELECT {REWIND_OP_COLUMNS} FROM rewind_ops
              WHERE state IN ('prepared', 'provider_rewound')
              ORDER BY created_at ASC"
        ))?;
        let rows = stmt.query_map([], rewind_op_from_row)?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        Ok(out)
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
    /// (used for write-ahead marks like `codex_revert_dispatched: true` or `launched_start_uuid`).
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
                    AND state IN ('prepared', 'provider_rewound')",
            )?
            .execute(params![op_id, provider_state_json, now])?;
        ensure!(
            updated == 1,
            "rewind op {op_id} is missing or no longer in flight"
        );
        Ok(())
    }

    /// The person's edited message an op sends as the next turn once its cut is committed, kept with the op until it
    /// has been sent ([`Self::clear_rewind_op_edited_prompt`]), so a rewind a restart completes still sends it.
    pub fn set_rewind_op_edited_prompt(&self, op_id: &str, edited_prompt: &str) -> Result<()> {
        let conn = self.write();
        let updated = conn
            .prepare_cached("UPDATE rewind_ops SET edited_prompt = ?2 WHERE op_id = ?1")?
            .execute(params![op_id, edited_prompt])?;
        ensure!(updated == 1, "rewind op {op_id} is missing");
        Ok(())
    }

    /// The op's edited message has been sent, or its send answered: nothing is left to send.
    pub fn clear_rewind_op_edited_prompt(&self, op_id: &str) -> Result<()> {
        let conn = self.write();
        conn.prepare_cached("UPDATE rewind_ops SET edited_prompt = NULL WHERE op_id = ?1")?
            .execute(params![op_id])?;
        Ok(())
    }

    /// Committed ops whose edited message is still to be sent, as `(op_id, session_uid, edited_prompt)`: a restart
    /// came between the cut's commit and the send.
    pub fn pending_rewind_edits(&self) -> Result<Vec<(String, String, String)>> {
        let conn = self.read();
        let mut stmt = conn.prepare_cached(
            "SELECT op_id, session_uid, edited_prompt FROM rewind_ops
              WHERE state = 'committed' AND edited_prompt IS NOT NULL
              ORDER BY created_at",
        )?;
        let rows = stmt
            .query_map([], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(rows)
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
                    AND state IN ('prepared', 'provider_rewound')",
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
                    AND state IN ('prepared', 'provider_rewound')",
            )?
            .execute(params![op_id, target_sql, now])?;
        }
        tx.commit()?;
        Ok(target)
    }

    /// Eligible prompt sequences, in timeline order, for one session or the whole fleet.
    pub fn editable_prompts(&self, uid: Option<&str>) -> Result<HashMap<String, Vec<u64>>> {
        let conn = self.read();
        let mut stmt = conn.prepare_cached(concat!(
            "SELECT p.session_uid, p.prompt_seq FROM prompt_checkpoints p
             JOIN all_sessions s ON s.session_uid = p.session_uid
             WHERE (?1 IS NULL OR p.session_uid = ?1)
               AND NOT EXISTS (SELECT 1 FROM session_rewind_cuts c WHERE c.session_uid = p.session_uid
                   AND p.prompt_seq BETWEEN c.from_seq AND c.through_seq)
               AND p.prompt_seq > ",
            last_clear!("session_uid = p.session_uid"),
            " AND ((p.codex_turn_id IS NOT NULL AND NOT EXISTS (
                   SELECT 1 FROM prompt_checkpoints earlier WHERE earlier.session_uid = p.session_uid
                    AND earlier.codex_turn_id = p.codex_turn_id AND earlier.prompt_seq < p.prompt_seq))
                   OR (s.agent = 'claude' AND NOT EXISTS (
                   SELECT 1 FROM prompt_checkpoints earlier WHERE earlier.session_uid = p.session_uid
                    AND earlier.prompt_seq < p.prompt_seq
                    AND earlier.prompt_seq > COALESCE((SELECT MAX(seq) FROM events e WHERE e.session_uid = p.session_uid
                        AND e.seq < p.prompt_seq AND (kind IN ('turn_complete','session_end') OR
                            (kind = 'notification' AND json_extract(payload,'$.notification_type') IN ('conversation_cleared','rewound')))), 0)
                    AND NOT EXISTS (SELECT 1 FROM session_rewind_cuts c WHERE c.session_uid = p.session_uid
                        AND earlier.prompt_seq BETWEEN c.from_seq AND c.through_seq)
               )))
             ORDER BY p.session_uid, p.prompt_seq"
        ))?;
        let mut out = HashMap::<_, Vec<_>>::new();
        let mut rows = stmt.query([uid])?;
        while let Some(row) = rows.next()? {
            out.entry(row.get(0)?).or_default().push(row.get(1)?);
        }
        Ok(out)
    }

    /// Batch-load the set of hosted `session_uid`s that carry a persisted `run_hosts.start` line
    /// (hosted runs started by `ccd`), avoiding N+1 lookups during fleet assembly.
    pub fn all_hosted_rewindable_uids(&self) -> Result<HashSet<String>> {
        let conn = self.read();
        let mut stmt =
            conn.prepare_cached("SELECT session_uid FROM run_hosts WHERE start IS NOT NULL")?;
        let mut out = HashSet::new();
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            out.insert(row.get(0)?);
        }
        Ok(out)
    }

    /// Metadata for a hosted Claude run eligible for rewind relaunch.
    ///
    /// Unlike [`Store::claude_relaunch`], this admits any non-archived hosted run regardless of
    /// its last `SessionEnd` reason (including `"Stopped"` produced when rewind itself stops the
    /// live host) and regardless of whether `claude_session_id` is currently populated.
    pub fn hosted_rewind_info(&self, session_uid: &str) -> Result<Option<HostedRewindInfo>> {
        let conn = self.read();
        let row = conn
            .prepare_cached(
                "SELECT h.start, s.cwd, s.lifecycle
                   FROM run_hosts AS h
                   JOIN sessions AS s USING(session_uid)
                  WHERE h.session_uid = ?1
                    AND h.start IS NOT NULL
                    AND NOT EXISTS (SELECT 1 FROM archived_runs WHERE session_uid = ?1)",
            )?
            .query_row(params![session_uid], |row| {
                let lifecycle_raw: String = row.get(2)?;
                Ok(HostedRewindInfo {
                    start: row.get(0)?,
                    cwd: row.get(1)?,
                    lifecycle: parse_lifecycle(&lifecycle_raw),
                })
            })
            .optional()?;
        Ok(row)
    }

    /// Transition an `Exited` hosted Claude run to `Starting` for a rewind relaunch,
    /// resetting `run_hosts` host identity + cursor and clearing any pending account switch while
    /// preserving `sessions.claude_session_id` until the new host reports its own init.
    pub fn begin_rewind_relaunch(
        &self,
        session_uid: &str,
        start: &str,
        account: Option<(&str, &str)>,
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
                    switching = NULL, switch_to = NULL
              WHERE session_uid = ?1",
            params![session_uid, start,],
        )?;
        crate::store::reserve_launch_home(&tx, session_uid, account)?;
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
            .prepare_cached(concat!(
                "SELECT EXISTS(
                     SELECT 1 FROM events e
                      WHERE e.session_uid = ?1
                        AND e.seq < ?2
                        AND e.kind = 'user_message'
                        AND e.seq > ",
                last_clear!("session_uid = ?1 AND seq < ?2"),
                " AND NOT EXISTS (
                            SELECT 1 FROM session_rewind_cuts c
                             WHERE c.session_uid = e.session_uid
                               AND e.seq BETWEEN c.from_seq AND c.through_seq
                        )
                 )"
            ))?
            .query_row(params![session_uid, before_sql], |r| r.get(0))?;
        Ok(exists)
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

/// Hosted Claude session metadata needed to relaunch for rewind.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HostedRewindInfo {
    pub start: String,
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
                RewindCut::new(4, 8).unwrap(),
                0,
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
    fn delivered_uuids_bind_onto_prompt_checkpoints_atomically() {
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
        assert_eq!(cp.request_uuid.as_deref(), Some("u-prompt-1"));
    }

    #[test]
    fn rewind_ops_enforce_state_machine_idempotency_conflict_and_fencing() {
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
                RewindCut::new(2, 99).unwrap(),
                0,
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
                cut,
                9,
                "2026-11-30T00:00:00Z",
            )
            .unwrap();
        assert_eq!(mismatch, RewindOpClaim::EpochMismatch { current_epoch: 0 });

        // First claim succeeds.
        let claimed = store
            .begin_rewind_op("op-1", &key.uid, "req-1", 2, cut, 0, "2026-11-30T00:00:01Z")
            .unwrap();
        assert!(matches!(claimed, RewindOpClaim::Claimed(ref op) if op.op_id == "op-1"));

        // While op-1 is in-flight, even an Exited session MUST NOT be deleted or pruned.
        store.set_lifecycle(&key.uid, Lifecycle::Exited).unwrap();
        assert!(matches!(
            store.delete_exited_session(&key.uid).unwrap(),
            DeleteOutcome::NotExited { .. }
        ));
        assert!(store
            .prune_exited_sessions(&[], true, false)
            .unwrap()
            .is_empty());
        store.set_lifecycle(&key.uid, Lifecycle::Live).unwrap();

        // Duplicate request_id with identical payload returns Existing.
        let replay = store
            .begin_rewind_op(
                "op-1-dup",
                &key.uid,
                "req-1",
                2,
                cut,
                0,
                "2026-11-30T00:00:02Z",
            )
            .unwrap();
        assert!(matches!(replay, RewindOpClaim::Existing(ref op) if op.op_id == "op-1"));

        // Duplicate request_id with a DIFFERENT prompt returns Conflict (never silently replays).
        let conflict = store
            .begin_rewind_op(
                "op-1-conflict",
                &key.uid,
                "req-1",
                3,
                cut,
                0,
                "2026-11-30T00:00:02Z",
            )
            .unwrap();
        assert!(matches!(conflict, RewindOpClaim::Conflict { .. }));

        // Different request_id while in-flight gets Busy.
        let busy = store
            .begin_rewind_op("op-2", &key.uid, "req-2", 2, cut, 0, "2026-11-30T00:00:03Z")
            .unwrap();
        assert_eq!(busy, RewindOpClaim::Busy);

        // Transitioning directly to Committed via update_rewind_op_state MUST fail.
        assert!(store
            .update_rewind_op_state(
                "op-1",
                RewindOpState::Committed,
                None,
                "2026-11-30T00:00:03Z"
            )
            .is_err());
        store
            .update_rewind_op_state(
                "op-1",
                RewindOpState::ProviderRewound,
                None,
                "2026-11-30T00:00:04Z",
            )
            .unwrap();
        store
            .commit_rewind_op_with_cut("op-1", "2026-11-30T00:00:05Z")
            .unwrap();

        // Terminal Committed op cannot transition to Failed or commit again.
        assert!(store
            .update_rewind_op_state(
                "op-1",
                RewindOpState::Failed,
                Some("nope"),
                "2026-11-30T00:00:06Z"
            )
            .is_err());
        assert!(store
            .commit_rewind_op_with_cut("op-1", "2026-11-30T00:00:06Z")
            .is_err());

        // A second rewind fences on the new epoch.
        let claimed2 = store
            .begin_rewind_op(
                "op-2",
                &key.uid,
                "req-2",
                6,
                RewindCut::new(6, 8).unwrap(),
                1,
                "2026-11-30T00:00:07Z",
            )
            .unwrap();
        assert!(matches!(claimed2, RewindOpClaim::Claimed(ref op) if op.rewind_epoch == 2));
        store
            .commit_rewind_op_with_cut("op-2", "2026-11-30T00:00:09Z")
            .unwrap();

        // A Failed op can NEVER be revived by commit_rewind_op_with_cut.
        store
            .begin_rewind_op(
                "op-fail",
                &key.uid,
                "req-fail",
                9,
                RewindCut::new(9, 10).unwrap(),
                2,
                "2026-11-30T00:00:12Z",
            )
            .unwrap();
        store
            .update_rewind_op_state(
                "op-fail",
                RewindOpState::Failed,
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
