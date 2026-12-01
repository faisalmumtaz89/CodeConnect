//! Prompt rewind execution, dry-run preview, 1-click Undo Code Revert, and two-stage startup
//! crash recovery (protocol minor 75).
//!
//! Provider strategies:
//! - **Claude**: exact native fork via `--resume <source_sid> --resume-session-at <parent_uuid>
//!   --fork-session` (with `<local-command-caveat>` skipping and cross-fork JSONL lookup), or
//!   fresh launch for Turn #1 (`parentUuid == null`).
//! - **Codex**: exact live in-place rollback via `thread/read` + `thread/turns/list` (desc) +
//!   `thread/revert` on the attached Codex link, with deterministic post-crash verification.
//! - **Antigravity (ACP)**: exact fresh `session/new` for Turn #1; explicitly labeled honest
//!   [`RewindFidelity::ReplaySeed`] for Turn 2+ (*"Starts a new session with prior context."*),
//!   injecting a bounded visible-history context preamble invisibly onto the next outgoing user
//!   prompt (`ToHost::Say`) without polluting the filed `UserMessage` timeline.
//!
//! Lock-order invariant (strict DAG):
//! `session_control_gate(uid).write_owned()` -> `git_gate(worktree_root)` ->
//! `shadow_repo_gate` / `move_gate` -> `publish_gate` -> `inner` -> leaf `staged_snapshots`.
//! Both `git_gate` and `session_control_gate` are ALWAYS released before dispatching optional
//! `edited_prompt`.

use std::collections::{HashMap, HashSet};
use std::fs::OpenOptions;
use std::io::{BufRead, BufReader, Read};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, SystemTime};

use protocol::agent::AgentKind;
use protocol::event::{notice, Event, EventKind, Lifecycle, PendingEvent, SessionKey, Source};
use protocol::proc_identity::{boot_identity, liveness, Liveness};
use protocol::rewind::{
    is_seq_cut, CodeRevertCapability, PreviewRewindResult, RewindCut, RewindFidelity, RewindMode,
    RewindPreview, RewindResult, UndoCodeRevertResult,
};
use protocol::ws::{ComposeResult, SendTextResult, StopRunResult};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use tokio::sync::oneshot;
use tokio::time::Instant;

use crate::checkpoints;
use crate::claude_host::{self, RelaunchRewindError, RewindLaunchSpec};
use crate::codex_host::{
    CodexRecoverOutcome, CodexRewindCmd, CodexRewindError, CodexRewindPlan, LinkCommand,
};
use crate::state::Daemon;
use crate::store::SessionRow;
use crate::store_rewind::{PromptCheckpointRow, RewindOpClaim, RewindOpRow, RewindOpState};

/// Maximum Unicode scalar characters included in an ACP `ReplaySeed` context preamble.
const MAX_REPLAY_SEED_CHARS: usize = 16_000;
/// Maximum visible events scanned when building an ACP `ReplaySeed`.
const MAX_REPLAY_SEED_EVENTS: u32 = 400;
/// Maximum size of a single Claude JSONL transcript file inspected for `parentUuid` (64 MiB).
const MAX_JSONL_FILE_BYTES: u64 = 64 * 1024 * 1024;
/// Maximum bytes read for a single JSONL line before skipping safely (8 MiB).
const MAX_JSONL_LINE_BYTES: usize = 8 * 1024 * 1024;
/// Maximum `<local-command-caveat>` rows tracked per transcript file to bound memory.
const MAX_CAVEAT_PARENTS: usize = 1024;
/// Maximum directory entries inspected inside a single Claude project directory.
const MAX_SIBLING_DIR_ENTRIES: usize = 1024;
/// Maximum sibling `.jsonl` files scanned in a Claude project directory during cross-fork lookup.
const MAX_JSONL_SIBLING_FILES: usize = 64;
/// Maximum project subdirectories inspected under one Claude config directory.
const MAX_JSONL_PROJECT_DIRS: usize = 256;
/// Prefix identifying Claude Code's synthetic local-command caveat meta rows (matches Orca).
const LOCAL_COMMAND_CAVEAT_OPEN: &str = "<local-command-caveat>";

const REWIND_GIT_TIMEOUT: Duration = Duration::from_secs(30);
const REWIND_PREVIEW_TIMEOUT: Duration = Duration::from_secs(15);
const REWIND_PROVIDER_TIMEOUT: Duration = Duration::from_secs(20);
const REWIND_STOP_WAIT: Duration = Duration::from_secs(12);
const CODEX_RECOVER_ATTACH_WAIT: Duration = Duration::from_secs(5);
const HOSTED_RECOVER_SETTLE_WAIT: Duration = Duration::from_secs(5);
const STOP_POLL: Duration = Duration::from_millis(50);

// ---------------------------------------------------------------------------
// Persisted provider_state_json schemas (stored on `rewind_ops`)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum PersistedProviderState {
    Codex {
        thread_id: String,
        before_turn_id: String,
        kept_turn_id: Option<String>,
        codex_revert_dispatched: bool,
    },
    Claude {
        launched_start_uuid: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        prior_start_json: Option<String>,
    },
    AcpExact {
        launched_start_uuid: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        prior_start_json: Option<String>,
    },
    AcpReplaySeed {
        launched_start_uuid: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        prior_start_json: Option<String>,
        pending_replay_seed: String,
        seed_consumed: bool,
    },
}

impl PersistedProviderState {
    fn parse(raw: Option<&str>) -> Option<Self> {
        serde_json::from_str(raw?).ok()
    }

    fn is_codex_dispatched(&self) -> bool {
        matches!(
            self,
            Self::Codex {
                codex_revert_dispatched: true,
                ..
            }
        )
    }

    fn launched_start_uuid(&self) -> Option<&str> {
        match self {
            Self::Claude {
                launched_start_uuid,
                ..
            }
            | Self::AcpExact {
                launched_start_uuid,
                ..
            }
            | Self::AcpReplaySeed {
                launched_start_uuid,
                ..
            } => launched_start_uuid.as_deref(),
            Self::Codex { .. } => None,
        }
    }

    fn prior_start_json(&self) -> Option<&str> {
        match self {
            Self::Claude {
                prior_start_json, ..
            }
            | Self::AcpExact {
                prior_start_json, ..
            }
            | Self::AcpReplaySeed {
                prior_start_json, ..
            } => prior_start_json.as_deref(),
            Self::Codex { .. } => None,
        }
    }
}

// ---------------------------------------------------------------------------
// Claude JSONL `parentUuid` resolver (Orca-parity + security bounds)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct ClaudeParentMatch {
    pub(crate) source_session_id: String,
    pub(crate) parent_uuid: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum ClaudeRewindPlan {
    Fresh,
    ForkAt {
        source_session_id: String,
        parent_uuid: String,
    },
}

/// Validate a Claude session id or message UUID before interpolating it into a `<sid>.jsonl`
/// filename or passing it as a CLI argument (`--resume`, `--resume-session-at`). Rejects leading
/// `-` (CLI flag injection) and leading `.` / `..` (hidden or relative path components).
fn is_safe_claude_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 128
        && !id.starts_with('-')
        && !id.starts_with('.')
        && !id.contains("..")
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_' || b == b'.')
}

/// Read one newline-terminated line with a hard byte cap (`MAX_JSONL_LINE_BYTES`).
///
/// Returns `Ok(Some(Some(line)))` for a normal UTF-8 line within budget, `Ok(Some(None))` when a
/// line exceeded the cap (safely drained to the next `\n`), and `Ok(None)` at EOF.
fn read_bounded_line<R: BufRead>(
    reader: &mut R,
    buf: &mut Vec<u8>,
) -> std::io::Result<Option<Option<String>>> {
    buf.clear();
    let mut oversized = false;
    loop {
        let available = reader.fill_buf()?;
        if available.is_empty() {
            if buf.is_empty() && !oversized {
                return Ok(None);
            }
            break;
        }
        if let Some(nl) = available.iter().position(|&b| b == b'\n') {
            if !oversized {
                if buf.len() + nl <= MAX_JSONL_LINE_BYTES {
                    buf.extend_from_slice(&available[..nl]);
                } else {
                    oversized = true;
                    buf.clear();
                }
            }
            reader.consume(nl + 1);
            break;
        } else {
            let chunk_len = available.len();
            if !oversized {
                if buf.len() + chunk_len <= MAX_JSONL_LINE_BYTES {
                    buf.extend_from_slice(available);
                } else {
                    oversized = true;
                    buf.clear();
                }
            }
            reader.consume(chunk_len);
        }
    }
    if oversized {
        return Ok(Some(None));
    }
    if buf.ends_with(b"\r") {
        buf.pop();
    }
    Ok(Some(std::str::from_utf8(buf).ok().map(str::to_string)))
}

fn is_local_command_caveat_row(row: &serde_json::Map<String, Value>) -> bool {
    row.get("isMeta") == Some(&Value::Bool(true))
        && row
            .get("message")
            .and_then(Value::as_object)
            .and_then(|msg| msg.get("content"))
            .and_then(Value::as_str)
            .is_some_and(|content| content.starts_with(LOCAL_COMMAND_CAVEAT_OPEN))
}

/// Scan one regular, non-symlink Claude JSONL transcript file for `prompt_uuid`, returning
/// `Some(parent_uuid)` when found (skipping `<local-command-caveat>` meta rows and validating any
/// extracted `parentUuid` with [`is_safe_claude_id`]) or `None` when absent / unreadable / unsafe.
pub(crate) fn read_claude_prompt_parent_in_file(
    path: &Path,
    prompt_uuid: &str,
) -> Option<Option<String>> {
    let meta = std::fs::symlink_metadata(path).ok()?;
    if meta.file_type().is_symlink() || !meta.is_file() || meta.len() > MAX_JSONL_FILE_BYTES {
        return None;
    }
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .ok()?;
    // Re-check fstat after open to guard against TOCTOU swaps onto a FIFO/device or oversized file.
    let fmeta = file.metadata().ok()?;
    if !fmeta.is_file() || fmeta.len() > MAX_JSONL_FILE_BYTES {
        return None;
    }
    let mut reader = BufReader::with_capacity(64 * 1024, file.take(MAX_JSONL_FILE_BYTES));
    let mut raw_buf = Vec::with_capacity(4096);
    let mut caveat_parents: HashMap<String, Option<String>> = HashMap::new();

    while let Ok(Some(maybe_line)) = read_bounded_line(&mut reader, &mut raw_buf) {
        let Some(line) = maybe_line else {
            continue;
        };
        let may_be_caveat = line.contains(LOCAL_COMMAND_CAVEAT_OPEN);
        if !may_be_caveat && !line.contains(prompt_uuid) {
            continue;
        }
        let Ok(Value::Object(obj)) = serde_json::from_str::<Value>(&line) else {
            continue;
        };
        if obj.get("type").and_then(Value::as_str) != Some("user") {
            continue;
        }
        let Some(uuid) = obj
            .get("uuid")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
        else {
            continue;
        };
        let parent = obj
            .get("parentUuid")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        if uuid == prompt_uuid {
            let mut resolved = parent;
            for _ in 0..8 {
                let Some(ref cur) = resolved else {
                    break;
                };
                if let Some(skipped) = caveat_parents.get(cur) {
                    resolved = skipped.clone();
                } else {
                    break;
                }
            }
            if let Some(ref p) = resolved {
                if !is_safe_claude_id(p) {
                    return None;
                }
            }
            return Some(resolved);
        }
        if may_be_caveat
            && caveat_parents.len() < MAX_CAVEAT_PARENTS
            && is_local_command_caveat_row(&obj)
        {
            caveat_parents.insert(uuid.to_string(), parent);
        }
    }
    None
}

fn jsonl_session_stem(path: &Path) -> Option<String> {
    if path.extension().and_then(|e| e.to_str()) != Some("jsonl") {
        return None;
    }
    let stem = path.file_stem()?.to_str()?;
    is_safe_claude_id(stem).then(|| stem.to_string())
}

/// Verify `tp` is strictly `<cfg_dir>/projects/<proj_dir>/<sid>.jsonl` inside one of the trusted
/// Claude `config_dirs`, with no symlinks on `cfg_dir`, `projects`, `proj_dir`, or `tp`.
fn is_contained_claude_transcript(tp: &Path, config_dirs: &[PathBuf]) -> bool {
    let Ok(file_meta) = std::fs::symlink_metadata(tp) else {
        return false;
    };
    if file_meta.file_type().is_symlink() || !file_meta.is_file() {
        return false;
    }
    let Some(proj_dir) = tp.parent() else {
        return false;
    };
    let Ok(proj_meta) = std::fs::symlink_metadata(proj_dir) else {
        return false;
    };
    if proj_meta.file_type().is_symlink() || !proj_meta.is_dir() {
        return false;
    }
    let Some(projects_dir) = proj_dir.parent() else {
        return false;
    };
    if projects_dir.file_name().and_then(|n| n.to_str()) != Some("projects") {
        return false;
    }
    let Ok(projects_meta) = std::fs::symlink_metadata(projects_dir) else {
        return false;
    };
    if projects_meta.file_type().is_symlink() || !projects_meta.is_dir() {
        return false;
    }
    let Ok(canon_tp) = std::fs::canonicalize(tp) else {
        return false;
    };
    for cfg_dir in config_dirs {
        let Ok(cfg_meta) = std::fs::symlink_metadata(cfg_dir) else {
            continue;
        };
        if cfg_meta.file_type().is_symlink() || !cfg_meta.is_dir() {
            continue;
        }
        let candidate_projects = cfg_dir.join("projects");
        let Ok(cp_meta) = std::fs::symlink_metadata(&candidate_projects) else {
            continue;
        };
        if cp_meta.file_type().is_symlink() || !cp_meta.is_dir() {
            continue;
        }
        let Ok(canon_projects) = std::fs::canonicalize(&candidate_projects) else {
            continue;
        };
        if canon_tp.starts_with(&canon_projects)
            && canon_tp.parent().and_then(Path::parent) == Some(canon_projects.as_path())
        {
            return true;
        }
    }
    false
}

fn scan_sibling_jsonl_files(
    project_dir: &Path,
    prompt_uuid: &str,
    visited: &mut HashSet<PathBuf>,
    remaining_budget: &mut usize,
) -> Option<ClaudeParentMatch> {
    if *remaining_budget == 0 {
        return None;
    }
    let dir_meta = std::fs::symlink_metadata(project_dir).ok()?;
    if dir_meta.file_type().is_symlink() || !dir_meta.is_dir() {
        return None;
    }
    let entries = std::fs::read_dir(project_dir).ok()?;
    let mut candidates: Vec<(SystemTime, PathBuf, String)> = Vec::new();
    for entry in entries.flatten().take(MAX_SIBLING_DIR_ENTRIES) {
        let path = entry.path();
        if visited.contains(&path) {
            continue;
        }
        let Some(stem) = jsonl_session_stem(&path) else {
            continue;
        };
        let Ok(meta) = std::fs::symlink_metadata(&path) else {
            continue;
        };
        if meta.file_type().is_symlink() || !meta.is_file() || meta.len() > MAX_JSONL_FILE_BYTES {
            continue;
        }
        let modified = meta.modified().unwrap_or(SystemTime::UNIX_EPOCH);
        candidates.push((modified, path, stem));
    }
    // Newest transcripts first so repeated rewinds hit the most recent fork immediately.
    candidates.sort_by_key(|a| std::cmp::Reverse(a.0));
    for (_, path, stem) in candidates {
        if *remaining_budget == 0 {
            break;
        }
        if !visited.insert(path.clone()) {
            continue;
        }
        *remaining_budget -= 1;
        if let Some(parent_uuid) = read_claude_prompt_parent_in_file(&path, prompt_uuid) {
            return Some(ClaudeParentMatch {
                source_session_id: stem,
                parent_uuid,
            });
        }
    }
    None
}

/// Resolve `(source_session_id, parent_uuid)` across `transcript_path` (strictly contained under
/// `config_dirs`) and all candidate Claude config homes, including sibling fork `.jsonl` files in
/// the matched project directory.
pub(crate) fn resolve_claude_prompt_parent_in_homes(
    transcript_path: Option<&Path>,
    current_session_id: Option<&str>,
    prompt_uuid: &str,
    config_dirs: &[PathBuf],
) -> Option<ClaudeParentMatch> {
    let mut visited: HashSet<PathBuf> = HashSet::new();
    let mut matched_project_dirs: Vec<PathBuf> = Vec::new();

    // 1. Direct `transcript_path` when recorded on the session row AND strictly contained inside
    //    one of the trusted Claude config directories' `projects/` trees.
    if let Some(tp) = transcript_path.filter(|tp| is_contained_claude_transcript(tp, config_dirs)) {
        if let Some(stem) = jsonl_session_stem(tp) {
            visited.insert(tp.to_path_buf());
            if let Some(parent_uuid) = read_claude_prompt_parent_in_file(tp, prompt_uuid) {
                return Some(ClaudeParentMatch {
                    source_session_id: stem,
                    parent_uuid,
                });
            }
            if let Some(parent_dir) = tp.parent() {
                matched_project_dirs.push(parent_dir.to_path_buf());
            }
        }
    }

    // 2. `<config_dir>/projects/*/<current_session_id>.jsonl` across all candidate Claude homes.
    let valid_current_sid = current_session_id.filter(|sid| is_safe_claude_id(sid));
    if let Some(sid) = valid_current_sid {
        let filename = format!("{sid}.jsonl");
        for cfg_dir in config_dirs {
            let Ok(cmeta) = std::fs::symlink_metadata(cfg_dir) else {
                continue;
            };
            if cmeta.file_type().is_symlink() || !cmeta.is_dir() {
                continue;
            }
            let projects_dir = cfg_dir.join("projects");
            let Ok(pmeta) = std::fs::symlink_metadata(&projects_dir) else {
                continue;
            };
            if pmeta.file_type().is_symlink() || !pmeta.is_dir() {
                continue;
            }
            let Ok(entries) = std::fs::read_dir(&projects_dir) else {
                continue;
            };
            for entry in entries.flatten().take(MAX_JSONL_PROJECT_DIRS) {
                let proj_dir = entry.path();
                let Ok(meta) = std::fs::symlink_metadata(&proj_dir) else {
                    continue;
                };
                if meta.file_type().is_symlink() || !meta.is_dir() {
                    continue;
                }
                let candidate = proj_dir.join(&filename);
                if visited.contains(&candidate) {
                    continue;
                }
                if std::fs::symlink_metadata(&candidate).is_ok() {
                    visited.insert(candidate.clone());
                    if let Some(parent_uuid) =
                        read_claude_prompt_parent_in_file(&candidate, prompt_uuid)
                    {
                        return Some(ClaudeParentMatch {
                            source_session_id: sid.to_string(),
                            parent_uuid,
                        });
                    }
                    matched_project_dirs.push(proj_dir);
                }
            }
        }
    }

    // 3. Cross-fork scan: search sibling `*.jsonl` files in every matched project directory.
    let mut sibling_budget = MAX_JSONL_SIBLING_FILES;
    for proj_dir in &matched_project_dirs {
        if let Some(found) =
            scan_sibling_jsonl_files(proj_dir, prompt_uuid, &mut visited, &mut sibling_budget)
        {
            return Some(found);
        }
    }

    // 4. Broad fallback across all project directories in candidate Claude homes (bounded).
    if sibling_budget > 0 {
        for cfg_dir in config_dirs {
            let Ok(cmeta) = std::fs::symlink_metadata(cfg_dir) else {
                continue;
            };
            if cmeta.file_type().is_symlink() || !cmeta.is_dir() {
                continue;
            }
            let projects_dir = cfg_dir.join("projects");
            let Ok(pmeta) = std::fs::symlink_metadata(&projects_dir) else {
                continue;
            };
            if pmeta.file_type().is_symlink() || !pmeta.is_dir() {
                continue;
            }
            let Ok(entries) = std::fs::read_dir(&projects_dir) else {
                continue;
            };
            for entry in entries.flatten().take(MAX_JSONL_PROJECT_DIRS) {
                if sibling_budget == 0 {
                    break;
                }
                let proj_dir = entry.path();
                if matched_project_dirs.contains(&proj_dir) {
                    continue;
                }
                if let Some(found) = scan_sibling_jsonl_files(
                    &proj_dir,
                    prompt_uuid,
                    &mut visited,
                    &mut sibling_budget,
                ) {
                    return Some(found);
                }
            }
        }
    }
    None
}

/// Strictly read-only, async lookup of candidate Claude config homes (zero `mkdir`/`chmod`, zero
/// synchronous SQLite on Tokio worker threads).
async fn candidate_claude_config_dirs(daemon: &Daemon, uid: &str) -> Vec<PathBuf> {
    let mut dirs: Vec<PathBuf> = Vec::new();
    let mut push_unique = |path: PathBuf| {
        if !dirs.contains(&path) {
            dirs.push(path);
        }
    };
    let root = daemon.checkpoints_root();
    if let Ok(account_ids) = daemon
        .db
        .claude_account_candidate_ids(uid.to_string())
        .await
    {
        for id in account_ids {
            if protocol::uid::is_well_formed(&id) {
                push_unique(root.join("accounts").join("claude").join(id));
            }
        }
    }
    if let Some(env_dir) = std::env::var_os("CLAUDE_CONFIG_DIR") {
        let path = PathBuf::from(env_dir);
        if path.is_absolute() {
            push_unique(path);
        }
    }
    let default_claude = protocol::home_dir().join(".claude");
    if default_claude.is_absolute() {
        push_unique(default_claude);
    }
    dirs
}

// ---------------------------------------------------------------------------
// ACP Turn 2+ bounded ReplaySeed builder
// ---------------------------------------------------------------------------

/// Build a bounded, UTF-8-safe prior-conversation context preamble from visible timeline events
/// strictly before `target_prompt_seq`.
pub(crate) fn build_acp_replay_seed(events: &[Event], target_prompt_seq: u64) -> String {
    let mut entries: Vec<String> = Vec::new();
    for ev in events {
        if ev.seq >= target_prompt_seq {
            break;
        }
        let role = match ev.kind {
            EventKind::UserMessage => "User",
            EventKind::AgentMessage => "Assistant",
            _ => continue,
        };
        let Some(text) = ev
            .payload
            .get("text")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        else {
            continue;
        };
        entries.push(format!("{role}: {text}"));
    }
    if entries.is_empty() {
        return String::new();
    }

    const HEADER: &str =
        "[Context restored after rewind — prior conversation before the rewound prompt]\n";
    const FOOTER: &str =
        "\n[End of restored prior context. Respond only to the user's new message below.]";
    let overhead = HEADER.chars().count() + FOOTER.chars().count();
    let body_budget = MAX_REPLAY_SEED_CHARS.saturating_sub(overhead);

    // Keep the newest prior turns that fit inside `body_budget`, preserving chronological order.
    let mut kept_rev: Vec<String> = Vec::new();
    let mut used = 0usize;
    for entry in entries.into_iter().rev() {
        let sep = usize::from(!kept_rev.is_empty()) * 2; // "\n\n"
        let len = entry.chars().count();
        if used + sep + len <= body_budget {
            used += sep + len;
            kept_rev.push(entry);
        } else if kept_rev.is_empty() && body_budget > 0 {
            // Even a single huge turn must stay strictly inside `body_budget` (UTF-8 safe).
            let truncated: String = entry.chars().take(body_budget.saturating_sub(1)).collect();
            kept_rev.push(format!("{truncated}…"));
            break;
        } else {
            break;
        }
    }
    kept_rev.reverse();
    format!("{HEADER}{}{FOOTER}", kept_rev.join("\n\n"))
}

// ---------------------------------------------------------------------------
// Daemon rewind methods
// ---------------------------------------------------------------------------

impl Daemon {
    /// Prepend any durable unconsumed ACP `ReplaySeed` preamble to `text` for the outgoing
    /// `ToHost::Say`, returning `(text_to_send, Some(op_id))` when a seed was attached.
    pub(crate) async fn with_replay_seed(
        &self,
        session_uid: &str,
        text: &str,
    ) -> (String, Option<String>) {
        match self
            .db
            .latest_pending_replay_seed(session_uid.to_string())
            .await
        {
            Ok(Some((op_id, seed))) => (format!("{seed}\n\n{text}"), Some(op_id)),
            Ok(None) => (text.to_string(), None),
            Err(err) => {
                crate::log_error!(
                    "{session_uid}: could not read pending ACP replay seed: {err:#}"
                );
                (text.to_string(), None)
            }
        }
    }

    /// Mark an ACP `ReplaySeed` preamble consumed once the host accepts the follow-up message.
    pub(crate) async fn consume_replay_seed(&self, session_uid: &str, op_id: Option<&str>) {
        let now = protocol::time::now_rfc3339();
        if let Err(err) = self
            .db
            .consume_replay_seed(
                session_uid.to_string(),
                op_id.map(str::to_string),
                now,
            )
            .await
        {
            crate::log_error!("{session_uid}: could not mark ACP replay seed consumed: {err:#}");
        }
    }

    /// Dry-run preview for rewinding `session_ref` to `prompt_seq` (read-only).
    pub async fn preview_rewind(
        self: &Arc<Self>,
        session_ref: &str,
        prompt_seq: u64,
    ) -> PreviewRewindResult {
        let refuse = |reason: String| PreviewRewindResult::Refused { reason };
        if prompt_seq == 0 {
            return refuse("Invalid prompt sequence.".into());
        }
        let row = match self.resolve_optional(session_ref).await {
            Ok(Some(row)) => row,
            Ok(None) => return refuse("There is no such session on this computer.".into()),
            Err(err) => {
                crate::log_error!("preview_rewind: session lookup failed: {err:#}");
                return refuse("This computer could not read its sessions.".into());
            }
        };
        let uid = row.session_uid.clone();
        match self.db.archived_runs().await {
            Ok(archived) if archived.contains(&uid) => {
                return refuse("Archived sessions cannot be rewound.".into());
            }
            Err(err) => {
                crate::log_error!("{uid}: could not check archived state: {err:#}");
                return refuse("Could not verify whether this session is archived.".into());
            }
            Ok(_) => {}
        }
        let checkpoint = match self.db.get_prompt_checkpoint(uid.clone(), prompt_seq).await {
            Ok(Some(cp)) => cp,
            Ok(None) => return refuse("No rewind checkpoint exists for that prompt.".into()),
            Err(err) => {
                crate::log_error!("{uid}: checkpoint lookup failed: {err:#}");
                return refuse("Could not read prompt checkpoint.".into());
            }
        };
        let cuts = match self.db.active_cuts(uid.clone()).await {
            Ok(cuts) => cuts,
            Err(err) => {
                crate::log_error!("{uid}: active_cuts lookup failed: {err:#}");
                return refuse("Could not read rewind history for this session.".into());
            }
        };
        if is_seq_cut(&cuts, prompt_seq) {
            return refuse("That prompt was already rewound.".into());
        }
        let visible_checkpoints = match self.db.list_visible_checkpoints(uid.clone()).await {
            Ok(list) => list,
            Err(err) => {
                crate::log_error!("{uid}: visible checkpoints lookup failed: {err:#}");
                return refuse("Could not inspect session checkpoints.".into());
            }
        };
        let is_first_visible_checkpoint = visible_checkpoints
            .first()
            .is_some_and(|c| c.prompt_seq == prompt_seq);

        // Provider-specific read-only preflight & honest fidelity classification.
        let (fidelity, fidelity_note) = match row.agent {
            AgentKind::Claude => {
                let info = match self.db.hosted_rewind_info(uid.clone()).await {
                    Ok(Some(info)) => info,
                    Ok(None) => {
                        return refuse(
                            "Only Claude sessions started by CodeConnect can be rewound.".into(),
                        );
                    }
                    Err(err) => {
                        crate::log_error!("{uid}: hosted_rewind_info failed: {err:#}");
                        return refuse("Could not inspect Claude session metadata.".into());
                    }
                };
                if !matches!(info.lifecycle, Lifecycle::Live | Lifecycle::Exited) {
                    return refuse(
                        "Wait for this Claude session to finish starting or stopping before rewinding."
                            .into(),
                    );
                }
                if let Err(reason) = self
                    .resolve_claude_rewind_plan(&row, &checkpoint, is_first_visible_checkpoint)
                    .await
                {
                    return refuse(reason);
                }
                (RewindFidelity::Exact, None)
            }
            AgentKind::Codex => {
                if row.lifecycle != Lifecycle::Live {
                    return refuse(
                        "Codex sessions can only be rewound while live and connected.".into(),
                    );
                }
                let Some(turn_id) = checkpoint.codex_turn_id.as_deref() else {
                    return refuse(
                        "This prompt cannot be rewound because Codex did not record a turn id for it."
                            .into(),
                    );
                };
                let deadline = Instant::now() + REWIND_PREVIEW_TIMEOUT;
                if let Err(err) = self.codex_prepare_rewind(&uid, turn_id, deadline).await {
                    return refuse(err.user_message());
                }
                (RewindFidelity::Exact, None)
            }
            AgentKind::Antigravity => {
                let info = match self.db.hosted_rewind_info(uid.clone()).await {
                    Ok(Some(info)) => info,
                    Ok(None) => {
                        return refuse(
                            "Only Antigravity sessions started by CodeConnect can be rewound."
                                .into(),
                        );
                    }
                    Err(err) => {
                        crate::log_error!("{uid}: hosted_rewind_info failed: {err:#}");
                        return refuse("Could not inspect Antigravity session metadata.".into());
                    }
                };
                if !matches!(info.lifecycle, Lifecycle::Live | Lifecycle::Exited) {
                    return refuse(
                        "Wait for this Antigravity session to finish starting or stopping before rewinding."
                            .into(),
                    );
                }
                if is_first_visible_checkpoint {
                    (RewindFidelity::Exact, None)
                } else {
                    (
                        RewindFidelity::ReplaySeed,
                        Some(RewindFidelity::REPLAY_SEED_NOTE.to_string()),
                    )
                }
            }
            AgentKind::Unsupported(ref name) => {
                return refuse(format!("Rewind is not supported for {name} sessions."));
            }
        };

        let affected_events = self
            .db
            .count_visible_events_from(uid.clone(), prompt_seq)
            .await
            .unwrap_or(0);

        // Strictly read-only code-revert preview.
        let (code_revert, affected_files) =
            match (&checkpoint.worktree_root, &checkpoint.snapshot_tree_oid) {
                (Some(wt), Some(tree_oid)) => {
                    if self.shares_worktree(&uid, wt).await {
                        (
                            CodeRevertCapability::Unavailable {
                                reason: "Another active session shares this git worktree.".into(),
                            },
                            Vec::new(),
                        )
                    } else {
                        let gate = self.git_gate(wt).await;
                        let _git_guard = gate.lock().await;
                        match checkpoints::preview_affected_files(
                            &self.checkpoints_root(),
                            wt,
                            tree_oid,
                            self.config.git_bin.as_deref(),
                            REWIND_PREVIEW_TIMEOUT,
                        )
                        .await
                        {
                            Ok(files) => (CodeRevertCapability::Available, files),
                            Err(err) => (
                                CodeRevertCapability::Unavailable {
                                    reason: format!(
                                        "Pre-turn code snapshot is not restorable: {err}"
                                    ),
                                },
                                Vec::new(),
                            ),
                        }
                    }
                }
                _ => (
                    CodeRevertCapability::Unavailable {
                        reason: "No pre-turn git snapshot was captured for this prompt.".into(),
                    },
                    Vec::new(),
                ),
            };

        PreviewRewindResult::Ok {
            preview: RewindPreview {
                session_uid: uid,
                prompt_seq,
                prompt_text: checkpoint.prompt_text,
                fidelity,
                fidelity_note,
                code_revert,
                affected_files,
                affected_events,
                requires_confirm: true,
            },
        }
    }

    /// Execute a prompt rewind (conversation-only or zero-data-loss code + conversation) under
    /// exclusive per-session control lock, with durable WAL state transitions and automatic code
    /// rollback if the provider rollback fails definitively after code revert.
    #[allow(clippy::too_many_arguments)]
    pub async fn execute_rewind(
        self: &Arc<Self>,
        session_ref: &str,
        request_id: &str,
        prompt_seq: u64,
        mode: RewindMode,
        edited_prompt: Option<String>,
        expected_epoch: Option<u64>,
    ) -> RewindResult {
        let refuse = |reason: String| RewindResult::Refused { reason };
        let fail = |reason: String| RewindResult::Failed { reason };

        if request_id.trim().is_empty() {
            return refuse("request_id must not be empty.".into());
        }
        if prompt_seq == 0 {
            return refuse("Invalid prompt sequence.".into());
        }
        if let Some(ref text) = edited_prompt {
            if text.len() > protocol::ws::MAX_SEND_TEXT_BYTES {
                return refuse(format!(
                    "edited_prompt is {} bytes; the ceiling is {}",
                    text.len(),
                    protocol::ws::MAX_SEND_TEXT_BYTES
                ));
            }
            if text.trim().is_empty() {
                return refuse("edited_prompt cannot be empty or whitespace.".into());
            }
        }

        let initial_row = match self.resolve_optional(session_ref).await {
            Ok(Some(row)) => row,
            Ok(None) => return refuse("There is no such session on this computer.".into()),
            Err(err) => {
                crate::log_error!("execute_rewind: session lookup failed: {err:#}");
                return refuse("This computer could not read its sessions.".into());
            }
        };
        let uid = initial_row.session_uid.clone();

        // Exclusive per-session write guard (outermost lock in the DAG).
        let control_guard = self
            .session_control_gate(&uid)
            .await
            .write_owned()
            .await;

        // 1. Idempotency check BEFORE any side effect (never stop a running host on a replay!).
        match self
            .db
            .get_rewind_op_by_request(uid.clone(), request_id.to_string())
            .await
        {
            Ok(Some(existing)) => {
                return replay_existing_rewind_op(&existing, prompt_seq, mode);
            }
            Ok(None) => {}
            Err(err) => {
                crate::log_error!("{uid}: rewind idempotency lookup failed: {err:#}");
                return fail("Could not check rewind operation history.".into());
            }
        }

        // 2. Re-read fresh session state under the exclusive control lock.
        let row = match self.db.get_session(uid.clone()).await {
            Ok(Some(row)) => row,
            Ok(None) => return refuse("This session no longer exists.".into()),
            Err(err) => {
                crate::log_error!("{uid}: session re-read failed: {err:#}");
                return fail("Could not read session state.".into());
            }
        };
        match self.db.archived_runs().await {
            Ok(archived) if archived.contains(&uid) => {
                return refuse("Archived sessions cannot be rewound.".into());
            }
            Err(err) => {
                crate::log_error!("{uid}: archived check failed: {err:#}");
                return fail("Could not verify archived state.".into());
            }
            Ok(_) => {}
        }

        // 3. Validate checkpoint, visibility, and epoch fencing.
        let checkpoint = match self.db.get_prompt_checkpoint(uid.clone(), prompt_seq).await {
            Ok(Some(cp)) => cp,
            Ok(None) => return refuse("No rewind checkpoint exists for that prompt.".into()),
            Err(err) => {
                crate::log_error!("{uid}: checkpoint lookup failed: {err:#}");
                return fail("Could not read prompt checkpoint.".into());
            }
        };
        let cuts = match self.db.active_cuts(uid.clone()).await {
            Ok(cuts) => cuts,
            Err(err) => {
                crate::log_error!("{uid}: active_cuts lookup failed: {err:#}");
                return fail("Could not read rewind cuts.".into());
            }
        };
        if is_seq_cut(&cuts, prompt_seq) {
            return refuse("That prompt was already rewound.".into());
        }
        let current_epoch = match self.db.rewind_epoch(uid.clone()).await {
            Ok(ep) => ep,
            Err(err) => {
                crate::log_error!("{uid}: rewind_epoch lookup failed: {err:#}");
                return fail("Could not read rewind epoch.".into());
            }
        };
        if let Some(expected) = expected_epoch {
            if expected != current_epoch {
                return refuse(
                    "The session was rewound by another device; refresh and try again.".into(),
                );
            }
        }
        let visible_checkpoints = match self.db.list_visible_checkpoints(uid.clone()).await {
            Ok(list) => list,
            Err(err) => {
                crate::log_error!("{uid}: visible checkpoints lookup failed: {err:#}");
                return fail("Could not read visible checkpoints.".into());
            }
        };
        let is_first_visible_checkpoint = visible_checkpoints
            .first()
            .is_some_and(|c| c.prompt_seq == prompt_seq);

        // 4. Validate code-revert snapshot presence upfront when CodeAndConversation is requested.
        let code_target: Option<(String, String)> = match mode {
            RewindMode::ConversationOnly => None,
            RewindMode::CodeAndConversation => {
                let (Some(wt), Some(tree_oid)) = (
                    checkpoint.worktree_root.clone(),
                    checkpoint.snapshot_tree_oid.clone(),
                ) else {
                    return refuse(
                        "No pre-turn git snapshot was captured for this prompt; choose Conversation Only instead."
                            .into(),
                    );
                };
                if self.shares_worktree(&uid, &wt).await {
                    return refuse(
                        "Another active session shares this git worktree; code revert is disabled to avoid clobbering its changes."
                            .into(),
                    );
                }
                Some((wt, tree_oid))
            }
        };

        // 5. Provider preflight BEFORE mutating code or DB.
        enum PreparedProvider {
            Claude {
                plan: ClaudeRewindPlan,
                was_live: bool,
                prior_start: String,
            },
            Codex {
                plan: CodexRewindPlan,
            },
            Antigravity {
                replay_seed: Option<String>,
                was_live: bool,
                prior_start: String,
            },
        }

        let (fidelity, prepared_provider) = match row.agent {
            AgentKind::Claude => {
                let info = match self.db.hosted_rewind_info(uid.clone()).await {
                    Ok(Some(info)) => info,
                    Ok(None) => {
                        return refuse(
                            "Only Claude sessions started by CodeConnect can be rewound.".into(),
                        );
                    }
                    Err(err) => {
                        crate::log_error!("{uid}: hosted_rewind_info failed: {err:#}");
                        return fail("Could not read Claude session metadata.".into());
                    }
                };
                if !matches!(info.lifecycle, Lifecycle::Live | Lifecycle::Exited) {
                    return refuse(
                        "Wait for this Claude session to finish starting or stopping before rewinding."
                            .into(),
                    );
                }
                if self.relaunch_from.get().is_none() {
                    return refuse(
                        "This daemon is not configured to relaunch hosted Claude sessions.".into(),
                    );
                }
                let plan = match self
                    .resolve_claude_rewind_plan(&row, &checkpoint, is_first_visible_checkpoint)
                    .await
                {
                    Ok(plan) => plan,
                    Err(reason) => return refuse(reason),
                };
                (
                    RewindFidelity::Exact,
                    PreparedProvider::Claude {
                        plan,
                        was_live: info.lifecycle == Lifecycle::Live,
                        prior_start: info.start,
                    },
                )
            }
            AgentKind::Codex => {
                if row.lifecycle != Lifecycle::Live {
                    return refuse(
                        "Codex sessions can only be rewound while live and connected.".into(),
                    );
                }
                let Some(turn_id) = checkpoint.codex_turn_id.as_deref() else {
                    return refuse(
                        "This prompt cannot be rewound because Codex did not record a turn id for it."
                            .into(),
                    );
                };
                let deadline = Instant::now() + REWIND_PROVIDER_TIMEOUT;
                let plan = match self.codex_prepare_rewind(&uid, turn_id, deadline).await {
                    Ok(plan) => plan,
                    Err(err) => return refuse(err.user_message()),
                };
                (RewindFidelity::Exact, PreparedProvider::Codex { plan })
            }
            AgentKind::Antigravity => {
                let info = match self.db.hosted_rewind_info(uid.clone()).await {
                    Ok(Some(info)) => info,
                    Ok(None) => {
                        return refuse(
                            "Only Antigravity sessions started by CodeConnect can be rewound."
                                .into(),
                        );
                    }
                    Err(err) => {
                        crate::log_error!("{uid}: hosted_rewind_info failed: {err:#}");
                        return fail("Could not read Antigravity session metadata.".into());
                    }
                };
                if !matches!(info.lifecycle, Lifecycle::Live | Lifecycle::Exited) {
                    return refuse(
                        "Wait for this Antigravity session to finish starting or stopping before rewinding."
                            .into(),
                    );
                }
                if self.relaunch_from.get().is_none() {
                    return refuse(
                        "This daemon is not configured to relaunch hosted Antigravity sessions."
                            .into(),
                    );
                }
                if is_first_visible_checkpoint {
                    (
                        RewindFidelity::Exact,
                        PreparedProvider::Antigravity {
                            replay_seed: None,
                            was_live: info.lifecycle == Lifecycle::Live,
                            prior_start: info.start,
                        },
                    )
                } else {
                    let prior_events = match self
                        .db
                        .visible_conversation_events_before(
                            uid.clone(),
                            prompt_seq,
                            MAX_REPLAY_SEED_EVENTS,
                        )
                        .await
                    {
                        Ok(events) => events,
                        Err(err) => {
                            crate::log_error!("{uid}: could not read visible history for replay seed: {err:#}");
                            return fail("Could not build prior conversation context.".into());
                        }
                    };
                    let seed = build_acp_replay_seed(&prior_events, prompt_seq);
                    (
                        RewindFidelity::ReplaySeed,
                        PreparedProvider::Antigravity {
                            replay_seed: (!seed.is_empty()).then_some(seed),
                            was_live: info.lifecycle == Lifecycle::Live,
                            prior_start: info.start,
                        },
                    )
                }
            }
            AgentKind::Unsupported(ref name) => {
                return refuse(format!("Rewind is not supported for {name} sessions."));
            }
        };

        // 6. Acquire git_gate (strictly inside session_control_gate, outside move_gate/inner) and
        //    re-verify !shares_worktree to close any TOCTOU window.
        let git_guard = if let Some((ref wt, _)) = code_target {
            let guard = self.git_gate(wt).await.lock_owned().await;
            if self.shares_worktree(&uid, wt).await {
                return refuse(
                    "Another active session shares this git worktree; code revert refused.".into(),
                );
            }
            Some(guard)
        } else {
            None
        };

        // 7. Atomically claim the durable `Prepared` rewind_ops row.
        let initial_max_seq = match self.db.max_seq(uid.clone()).await {
            Ok(seq) => seq,
            Err(err) => {
                crate::log_error!("{uid}: max_seq lookup failed: {err:#}");
                return fail("Could not read session event watermark.".into());
            }
        };
        let Some(initial_cut) = RewindCut::new(prompt_seq, initial_max_seq) else {
            return refuse("Target prompt sequence is out of range for this session.".into());
        };
        let op_id = match protocol::uid::new() {
            Ok(id) => id,
            Err(err) => {
                crate::log_error!("{uid}: could not mint rewind op_id: {err}");
                return fail("Could not generate a rewind operation identifier.".into());
            }
        };
        let now = protocol::time::now_rfc3339();
        let claim = match self
            .db
            .begin_rewind_op(
                op_id.clone(),
                uid.clone(),
                request_id.to_string(),
                prompt_seq,
                mode,
                fidelity,
                initial_cut,
                expected_epoch,
                code_target.as_ref().map(|(_, oid)| oid.clone()),
                code_target.as_ref().map(|(wt, _)| wt.clone()),
                now.clone(),
            )
            .await
        {
            Ok(claim) => claim,
            Err(err) => {
                crate::log_error!("{uid}: begin_rewind_op failed: {err:#}");
                return fail("Could not record rewind operation.".into());
            }
        };
        let op = match claim {
            RewindOpClaim::Claimed(op) => op,
            RewindOpClaim::Existing(existing) => {
                return replay_existing_rewind_op(&existing, prompt_seq, mode);
            }
            RewindOpClaim::Conflict { .. } => {
                return refuse(
                    "request_id was already used for a different rewind request.".into(),
                );
            }
            RewindOpClaim::Busy => {
                return refuse("Another rewind operation is already in progress.".into());
            }
            RewindOpClaim::EpochMismatch { .. } => {
                return refuse(
                    "The session was rewound by another device; refresh and try again.".into(),
                );
            }
        };

        // Persist initial provider_state_json while still in `Prepared` state.
        let initial_provider_state = match &prepared_provider {
            PreparedProvider::Codex { plan } => PersistedProviderState::Codex {
                thread_id: plan.thread_id.clone(),
                before_turn_id: plan.before_turn_id.clone(),
                kept_turn_id: plan.kept_turn_id.clone(),
                codex_revert_dispatched: false,
            },
            PreparedProvider::Claude { prior_start, .. } => PersistedProviderState::Claude {
                launched_start_uuid: None,
                prior_start_json: Some(prior_start.clone()),
            },
            PreparedProvider::Antigravity {
                replay_seed: Some(seed),
                prior_start,
                ..
            } => PersistedProviderState::AcpReplaySeed {
                launched_start_uuid: None,
                prior_start_json: Some(prior_start.clone()),
                pending_replay_seed: seed.clone(),
                seed_consumed: false,
            },
            PreparedProvider::Antigravity {
                replay_seed: None,
                prior_start,
                ..
            } => PersistedProviderState::AcpExact {
                launched_start_uuid: None,
                prior_start_json: Some(prior_start.clone()),
            },
        };
        if let Ok(state_json) = serde_json::to_string(&initial_provider_state) {
            if let Err(err) = self
                .db
                .set_rewind_op_provider_state(op.op_id.clone(), state_json, now)
                .await
            {
                crate::log_error!("{uid}: could not persist initial provider state: {err:#}");
                self.mark_rewind_failed(&op.op_id, "could not persist rewind state")
                    .await;
                return fail("Could not persist rewind state.".into());
            }
        }

        // Snapshot open pre-cut approval cards before stopping a live host so any withdrawal
        // swallowed inside the rewind cut still emits a visible post-cut ApprovalResolved event.
        let pre_cut_cards = self.open_pre_cut_cards(&uid, prompt_seq).await;

        // 8. For Claude/Antigravity, stop any live old host FIRST so (a) it cannot write files
        //    during `restore_tree_delta` and (b) its `SessionEnd` lands cleanly inside the cut
        //    before the new forked/fresh host starts.
        match &prepared_provider {
            PreparedProvider::Claude { was_live: true, .. }
            | PreparedProvider::Antigravity { was_live: true, .. } => {
                if let Err(why) = self
                    .stop_hosted_for_rewind(&uid, Instant::now() + REWIND_STOP_WAIT, false)
                    .await
                {
                    self.mark_rewind_failed(&op.op_id, &why).await;
                    return fail(why);
                }
                if let Ok(after_stop_seq) = self.db.max_seq(uid.clone()).await {
                    let _ = self
                        .db
                        .extend_rewind_op_cut_through(
                            op.op_id.clone(),
                            after_stop_seq,
                            protocol::time::now_rfc3339(),
                        )
                        .await;
                }
            }
            _ => {}
        }

        // 9. Apply zero-data-loss code revert (capturing write-once pre-revert undo backup first)
        //    when `CodeAndConversation` was requested.
        let mut backup_tree_oid: Option<String> = None;
        if let Some((ref wt, ref tree_oid)) = code_target {
            match checkpoints::restore_tree_delta(
                &self.checkpoints_root(),
                wt,
                &uid,
                &op.op_id,
                tree_oid,
                true,
                self.config.git_bin.as_deref(),
                REWIND_GIT_TIMEOUT,
            )
            .await
            {
                Ok(report) => {
                    let Some(backup_oid) = report.backup_tree_oid else {
                        self.mark_rewind_failed(
                            &op.op_id,
                            "code revert completed without backup_tree_oid",
                        )
                        .await;
                        return fail("Internal error: pre-revert backup snapshot was missing.".into());
                    };
                    if let Err(err) = self
                        .db
                        .update_rewind_op_state(
                            op.op_id.clone(),
                            RewindOpState::CodeReverted,
                            Some(backup_oid.clone()),
                            None,
                            None,
                            protocol::time::now_rfc3339(),
                        )
                        .await
                    {
                        crate::log_error!("{uid}: failed to record CodeReverted state: {err:#}");
                        // Roll back working tree immediately since DB did not advance.
                        let _ = checkpoints::restore_tree_delta(
                            &self.checkpoints_root(),
                            wt,
                            &uid,
                            &op.op_id,
                            &backup_oid,
                            false,
                            self.config.git_bin.as_deref(),
                            REWIND_GIT_TIMEOUT,
                        )
                        .await;
                        self.mark_rewind_failed(&op.op_id, "could not persist code_reverted state")
                            .await;
                        return fail("Could not record code revert state; code changes were restored.".into());
                    }
                    backup_tree_oid = Some(backup_oid);
                }
                Err(err) => {
                    let msg = format!("Could not revert working tree: {err}");
                    self.mark_rewind_failed(&op.op_id, &msg).await;
                    return fail(msg);
                }
            }
        }

        // 10. Execute the provider-native rollback (or ACP fresh launch).
        let provider_outcome: Result<(), (String, bool)> = match prepared_provider {
            PreparedProvider::Claude {
                plan, prior_start, ..
            } => {
                let start_uuid = format!("rewind:{}", op.op_id);
                let mark = PersistedProviderState::Claude {
                    launched_start_uuid: Some(start_uuid.clone()),
                    prior_start_json: Some(prior_start),
                };
                if let Ok(json_str) = serde_json::to_string(&mark) {
                    let _ = self
                        .db
                        .set_rewind_op_provider_state(
                            op.op_id.clone(),
                            json_str,
                            protocol::time::now_rfc3339(),
                        )
                        .await;
                }
                let spec = match plan {
                    ClaudeRewindPlan::Fresh => RewindLaunchSpec {
                        start_uuid,
                        target_prompt_seq: prompt_seq,
                        resume: None,
                        resume_session_at: None,
                        fork_session: false,
                    },
                    ClaudeRewindPlan::ForkAt {
                        source_session_id,
                        parent_uuid,
                    } => RewindLaunchSpec {
                        start_uuid,
                        target_prompt_seq: prompt_seq,
                        resume: Some(source_session_id),
                        resume_session_at: Some(parent_uuid),
                        fork_session: true,
                    },
                };
                self.relaunch_hosted_for_rewind(&uid, spec).await
            }
            PreparedProvider::Antigravity {
                replay_seed,
                prior_start,
                ..
            } => {
                let start_uuid = format!("rewind:{}", op.op_id);
                let mark = match replay_seed {
                    Some(seed) => PersistedProviderState::AcpReplaySeed {
                        launched_start_uuid: Some(start_uuid.clone()),
                        prior_start_json: Some(prior_start),
                        pending_replay_seed: seed,
                        seed_consumed: false,
                    },
                    None => PersistedProviderState::AcpExact {
                        launched_start_uuid: Some(start_uuid.clone()),
                        prior_start_json: Some(prior_start),
                    },
                };
                if let Ok(json_str) = serde_json::to_string(&mark) {
                    let _ = self
                        .db
                        .set_rewind_op_provider_state(
                            op.op_id.clone(),
                            json_str,
                            protocol::time::now_rfc3339(),
                        )
                        .await;
                }
                let spec = RewindLaunchSpec {
                    start_uuid,
                    target_prompt_seq: prompt_seq,
                    resume: None,
                    resume_session_at: None,
                    fork_session: false,
                };
                self.relaunch_hosted_for_rewind(&uid, spec).await
            }
            PreparedProvider::Codex { plan } => {
                // Write-ahead durability mark BEFORE sending `thread/revert` over WebSocket.
                let dispatched = PersistedProviderState::Codex {
                    thread_id: plan.thread_id.clone(),
                    before_turn_id: plan.before_turn_id.clone(),
                    kept_turn_id: plan.kept_turn_id.clone(),
                    codex_revert_dispatched: true,
                };
                let dispatched_json = match serde_json::to_string(&dispatched) {
                    Ok(s) => s,
                    Err(err) => {
                        let msg = format!("could not encode Codex rewind state: {err}");
                        return self
                            .fail_or_rollback_after_code_revert(
                                &uid,
                                &op.op_id,
                                code_target.as_ref().map(|(wt, _)| wt.as_str()),
                                backup_tree_oid.as_deref(),
                                msg,
                                true,
                            )
                            .await;
                    }
                };
                if let Err(err) = self
                    .db
                    .set_rewind_op_provider_state(
                        op.op_id.clone(),
                        dispatched_json,
                        protocol::time::now_rfc3339(),
                    )
                    .await
                {
                    let msg = format!("could not record Codex dispatch state: {err:#}");
                    return self
                        .fail_or_rollback_after_code_revert(
                            &uid,
                            &op.op_id,
                            code_target.as_ref().map(|(wt, _)| wt.as_str()),
                            backup_tree_oid.as_deref(),
                            msg,
                            true,
                        )
                        .await;
                }

                let deadline = Instant::now() + REWIND_PROVIDER_TIMEOUT;
                match self
                    .codex_execute_rewind(&uid, &plan.before_turn_id, deadline)
                    .await
                {
                    Ok(()) => {
                        if let Ok(after_codex_seq) = self.db.max_seq(uid.clone()).await {
                            let _ = self
                                .db
                                .extend_rewind_op_cut_through(
                                    op.op_id.clone(),
                                    after_codex_seq,
                                    protocol::time::now_rfc3339(),
                                )
                                .await;
                        }
                        Ok(())
                    }
                    Err(err) if err.is_definitive_non_application() => {
                        Err((err.user_message(), true))
                    }
                    Err(err) => {
                        // Ambiguous response (`Timeout`, `InvalidResponse`, etc.): if the Codex
                        // link is still attached, immediately probe thread history to resolve
                        // whether `thread/revert` applied before deciding whether to commit or
                        // roll back the working tree.
                        let probe_deadline = Instant::now() + CODEX_RECOVER_ATTACH_WAIT;
                        match self
                            .codex_recover_rewind(
                                &uid,
                                &plan.thread_id,
                                &plan.before_turn_id,
                                plan.kept_turn_id.as_deref(),
                                probe_deadline,
                            )
                            .await
                        {
                            Ok(CodexRecoverOutcome::Applied) => {
                                if let Ok(after_codex_seq) = self.db.max_seq(uid.clone()).await {
                                    let _ = self
                                        .db
                                        .extend_rewind_op_cut_through(
                                            op.op_id.clone(),
                                            after_codex_seq,
                                            protocol::time::now_rfc3339(),
                                        )
                                        .await;
                                }
                                Ok(())
                            }
                            Ok(CodexRecoverOutcome::Unapplied) => {
                                Err((err.user_message(), true))
                            }
                            Ok(CodexRecoverOutcome::Unknown) | Err(_) => {
                                Err((err.user_message(), false))
                            }
                        }
                    }
                }
            }
        };

        if let Err((why, can_rollback_code)) = provider_outcome {
            return self
                .fail_or_rollback_after_code_revert(
                    &uid,
                    &op.op_id,
                    code_target.as_ref().map(|(wt, _)| wt.as_str()),
                    backup_tree_oid.as_deref(),
                    why,
                    can_rollback_code,
                )
                .await;
        }

        // 11. Advance WAL to `ProviderRewound`, retire stale approval cards, atomically commit
        //     cut + supersede older backups, rebuild cut-aware `session_facts`, and emit notice.
        if let Err(err) = self
            .db
            .update_rewind_op_state(
                op.op_id.clone(),
                RewindOpState::ProviderRewound,
                None,
                None,
                None,
                protocol::time::now_rfc3339(),
            )
            .await
        {
            crate::log_error!("{uid}: failed to record ProviderRewound state: {err:#}");
            return fail("Provider rewound, but could not persist rewind state.".into());
        }

        let committed = match self
            .finalize_provider_rewound_op(&op.op_id, &pre_cut_cards)
            .await
        {
            Ok(committed) => committed,
            Err(why) => return fail(why),
        };

        let code_reverted = committed.mode == RewindMode::CodeAndConversation;
        let undo_available =
            code_reverted && committed.backup_tree_oid.is_some() && committed.undo_state.is_none();
        let cut = RewindCut {
            from_seq: committed.cut_from_seq,
            through_seq: committed.cut_through_seq,
        };
        let committed_epoch = committed.rewind_epoch;
        let committed_op_id = committed.op_id.clone();

        if code_reverted {
            self.refresh_tree(&uid);
        }

        // 12. RELEASE BOTH `git_gate` AND `session_control_gate.write_owned()` BEFORE dispatching
        //     optional `edited_prompt` (strict lock-order invariant!).
        drop(git_guard);
        drop(control_guard);

        let edited_prompt_sent = if let Some(prompt) = edited_prompt {
            let prompt_req_id = format!("rewind-prompt:{committed_op_id}");
            match row.agent {
                AgentKind::Codex => {
                    let hash = protocol::hash::compose_hash(&uid, &prompt);
                    let res = self
                        .compose(&uid, &prompt_req_id, prompt, &hash, 0, &[])
                        .await;
                    matches!(
                        res,
                        ComposeResult::Started { .. } | ComposeResult::Steered { .. }
                    )
                }
                AgentKind::Claude | AgentKind::Antigravity => {
                    let hash = protocol::hash::send_text_hash_with(&uid, &prompt, true, &[]);
                    let res = self
                        .send_text(
                            &uid,
                            prompt,
                            Some(&prompt_req_id),
                            Some(&hash),
                            true,
                            0,
                            &[],
                        )
                        .await;
                    matches!(
                        res,
                        SendTextResult::Sent { .. } | SendTextResult::Duplicate { .. }
                    )
                }
                AgentKind::Unsupported(_) => false,
            }
        } else {
            false
        };

        RewindResult::Applied {
            op_id: committed_op_id,
            session_uid: uid,
            rewind_epoch: committed_epoch,
            cut,
            fidelity,
            code_reverted,
            undo_available,
            edited_prompt_sent,
        }
    }

    /// 1-click Undo Code Revert: restores the pre-revert backup snapshot captured during a prior
    /// `CodeAndConversation` rewind without touching the rewound conversation.
    pub async fn undo_code_revert(
        self: &Arc<Self>,
        session_ref: &str,
        request_id: &str,
        op_id: &str,
    ) -> UndoCodeRevertResult {
        let refuse = |reason: String| UndoCodeRevertResult::Refused { reason };
        let fail = |reason: String| UndoCodeRevertResult::Failed { reason };

        if request_id.trim().is_empty() {
            return refuse("request_id must not be empty.".into());
        }
        if op_id.trim().is_empty() {
            return refuse("op_id must not be empty.".into());
        }

        let initial_row = match self.resolve_optional(session_ref).await {
            Ok(Some(row)) => row,
            Ok(None) => return refuse("There is no such session on this computer.".into()),
            Err(err) => {
                crate::log_error!("undo_code_revert: session lookup failed: {err:#}");
                return refuse("This computer could not read its sessions.".into());
            }
        };
        let uid = initial_row.session_uid.clone();

        let _control_guard = self
            .session_control_gate(&uid)
            .await
            .write_owned()
            .await;

        let row = match self.db.get_session(uid.clone()).await {
            Ok(Some(row)) => row,
            Ok(None) => return refuse("This session no longer exists.".into()),
            Err(err) => {
                crate::log_error!("{uid}: session lookup failed during undo: {err:#}");
                return fail("Could not read session state.".into());
            }
        };
        match self.db.archived_runs().await {
            Ok(archived) if archived.contains(&uid) => {
                return refuse("Archived sessions cannot undo code reverts.".into());
            }
            Err(err) => {
                crate::log_error!("{uid}: archived check failed: {err:#}");
                return fail("Could not verify archived state.".into());
            }
            Ok(_) => {}
        }

        let op = match self.db.get_rewind_op(op_id.to_string()).await {
            Ok(Some(op)) if op.session_uid == uid => op,
            Ok(_) => {
                return refuse("No matching code revert operation exists for this session.".into());
            }
            Err(err) => {
                crate::log_error!("{uid}: rewind op lookup failed: {err:#}");
                return fail("Could not read rewind operation.".into());
            }
        };
        if !matches!(op.state, RewindOpState::Committed | RewindOpState::Failed)
            || op.mode != RewindMode::CodeAndConversation
        {
            return refuse("That operation does not have an active code revert backup.".into());
        }
        match op.undo_state.as_deref() {
            Some("undone") => {
                return UndoCodeRevertResult::Duplicate {
                    op_id: op.op_id,
                };
            }
            Some("superseded") => {
                return refuse(
                    "A newer rewind has superseded this backup snapshot.".into(),
                );
            }
            Some(other) => {
                return refuse(format!("Backup snapshot is no longer active ({other})."));
            }
            None => {}
        }
        let (Some(wt), Some(backup_oid)) = (op.worktree_root.as_deref(), op.backup_tree_oid.as_deref())
        else {
            return refuse("No pre-revert backup snapshot was recorded for that rewind.".into());
        };

        if self.is_session_busy_for_code_undo(&row).await {
            return refuse(
                "Wait for the current turn to finish before undoing the code revert.".into(),
            );
        }

        let git_gate = self.git_gate(wt).await;
        let _git_guard = git_gate.lock().await;
        if self.shares_worktree(&uid, wt).await {
            return refuse(
                "Another active session shares this git worktree; undo code revert refused.".into(),
            );
        }

        let report = match checkpoints::restore_tree_delta(
            &self.checkpoints_root(),
            wt,
            &uid,
            &op.op_id,
            backup_oid,
            false,
            self.config.git_bin.as_deref(),
            REWIND_GIT_TIMEOUT,
        )
        .await
        {
            Ok(report) => report,
            Err(err) => {
                return fail(format!(
                    "Could not restore pre-revert backup snapshot: {err}"
                ));
            }
        };

        let now = protocol::time::now_rfc3339();
        match self
            .db
            .mark_code_revert_undone(uid.clone(), op.op_id.clone(), now)
            .await
        {
            Ok(true) => {}
            Ok(false) => {
                return UndoCodeRevertResult::Duplicate { op_id: op.op_id };
            }
            Err(err) => {
                crate::log_error!("{uid}: failed to mark code revert undone: {err:#}");
                return fail(format!(
                    "Code files were restored, but could not update undo state: {err:#}"
                ));
            }
        }

        let session = SessionKey::new(&row.session_uid, &row.session_id);
        let notice_ev = PendingEvent::new(
            &session,
            EventKind::Notification,
            json!({
                "notification_type": notice::CODE_REVERT_UNDONE,
                "op_id": op.op_id,
                "restored_files": report.restored_files,
            }),
            Source::Daemon,
        )
        .with_source_event_id(format!("undo-code-revert:{}", op.op_id));
        if let Err(err) = self.ingest(notice_ev).await {
            crate::log_error!("{uid}: could not file code_revert_undone notice: {err:#}");
        }
        self.refresh_tree(&uid);

        UndoCodeRevertResult::Applied {
            op_id: op.op_id,
            restored_files: report.restored_files,
        }
    }

    // -----------------------------------------------------------------------
    // Two-stage startup crash recovery (runs BEFORE IPC / WS listeners bind)
    // -----------------------------------------------------------------------

    /// Stage 1 startup recovery (before `recover_hosted_runs`):
    /// - `ProviderRewound` -> finish committing cut, rebuild facts, emit notice.
    /// - Claude/ACP `Prepared` or `CodeReverted` whose new host already reached `Live` under
    ///   `launched_start_uuid` -> advance to `ProviderRewound` and commit.
    /// - Claude/ACP `Prepared` or `CodeReverted` whose new host is still `Starting` with an
    ///   `Alive` OS process -> deferred to [`Daemon::recover_rewinds_post_attach`] so we never
    ///   roll back code underneath a live host!
    /// - Codex ops with `codex_revert_dispatched == true` -> deferred to
    ///   [`Daemon::recover_rewinds_post_attach`].
    /// - All other `Prepared` -> mark `Failed`; all other `CodeReverted` -> roll back working tree
    ///   to `backup_tree_oid` -> `RolledBack` (or `Failed` preserving backup on error).
    pub async fn recover_rewinds_pre_attach(self: &Arc<Self>, _root: &Path) {
        let inflight = match self.db.list_inflight_rewind_ops().await {
            Ok(ops) => ops,
            Err(err) => {
                crate::log_error!(
                    "rewind recovery (pre-attach): could not list in-flight ops: {err:#}"
                );
                return;
            }
        };
        for op in inflight {
            let pstate = PersistedProviderState::parse(op.provider_state_json.as_deref());
            match op.state {
                RewindOpState::ProviderRewound => {
                    match self.finalize_provider_rewound_op(&op.op_id, &[]).await {
                        Ok(_) => crate::log_info!(
                            "{}: recovered ProviderRewound op {} to Committed",
                            op.session_uid,
                            op.op_id
                        ),
                        Err(why) => crate::log_error!(
                            "{}: could not finalize ProviderRewound op {}: {why}",
                            op.session_uid,
                            op.op_id
                        ),
                    }
                }
                RewindOpState::Prepared | RewindOpState::CodeReverted => {
                    if pstate.as_ref().is_some_and(|s| s.is_codex_dispatched()) {
                        // Deferred to Stage 2 once live Codex links reconnect.
                        continue;
                    }
                    // Check if a Claude/ACP rewind launch already reached Live or is still
                    // Starting with an alive host process.
                    if let Some(start_uuid) = pstate.as_ref().and_then(|s| s.launched_start_uuid())
                    {
                        if self.hosted_start_already_live(&op.session_uid, start_uuid).await {
                            if self
                                .db
                                .update_rewind_op_state(
                                    op.op_id.clone(),
                                    RewindOpState::ProviderRewound,
                                    None,
                                    None,
                                    None,
                                    protocol::time::now_rfc3339(),
                                )
                                .await
                                .is_ok()
                            {
                                let _ = self.finalize_provider_rewound_op(&op.op_id, &[]).await;
                                crate::log_info!(
                                    "{}: recovered live rewind launch {} to Committed",
                                    op.session_uid,
                                    op.op_id
                                );
                            }
                            continue;
                        }
                        if self
                            .hosted_start_is_starting_alive(&op.session_uid, start_uuid)
                            .await
                        {
                            // Host is still starting & alive: defer to Stage 2 after
                            // `recover_hosted_runs` re-attaches so we never roll back code under
                            // an active agent host.
                            continue;
                        }
                    }
                    if let (Some(start_uuid), Some(prior_start)) = (
                        pstate.as_ref().and_then(|s| s.launched_start_uuid()),
                        pstate.as_ref().and_then(|s| s.prior_start_json()),
                    ) {
                        let _ = self
                            .db
                            .restore_run_host_start(
                                op.session_uid.clone(),
                                start_uuid.to_string(),
                                prior_start.to_string(),
                            )
                            .await;
                    }
                    if op.state == RewindOpState::Prepared {
                        self.mark_rewind_failed(
                            &op.op_id,
                            "daemon restarted before rewind completed",
                        )
                        .await;
                    } else {
                        self.rollback_interrupted_code_revert(
                            &op,
                            "daemon restarted before provider rewind completed",
                        )
                        .await;
                    }
                }
                RewindOpState::Committed | RewindOpState::Failed | RewindOpState::RolledBack => {}
            }
        }
    }

    /// Stage 2 startup recovery (after `recover_hosted_runs`, still before sockets bind):
    /// resolves both Codex ops interrupted while `thread/revert` was in flight AND Claude/ACP ops
    /// whose rewound host was still `Starting` and alive during Stage 1.
    pub async fn recover_rewinds_post_attach(self: &Arc<Self>, _root: &Path) {
        let inflight = match self.db.list_inflight_rewind_ops().await {
            Ok(ops) => ops,
            Err(err) => {
                crate::log_error!(
                    "rewind recovery (post-attach): could not list in-flight ops: {err:#}"
                );
                return;
            }
        };
        for op in inflight {
            match PersistedProviderState::parse(op.provider_state_json.as_deref()) {
                Some(PersistedProviderState::Codex {
                    thread_id,
                    before_turn_id,
                    kept_turn_id,
                    codex_revert_dispatched: true,
                }) => {
                    let attach_deadline = Instant::now() + CODEX_RECOVER_ATTACH_WAIT;
                    let commands = self
                        .wait_for_codex_link_on_recovery(&op.session_uid, attach_deadline)
                        .await;
                    let Some(commands) = commands else {
                        self.mark_rewind_failed(
                            &op.op_id,
                            "daemon restarted during Codex rewind and the Codex session could not be re-attached; backup preserved if code was reverted",
                        )
                        .await;
                        continue;
                    };
                    let (tx, rx) = oneshot::channel();
                    let sent = commands.send(LinkCommand::Rewind(CodexRewindCmd::Recover {
                        expected_thread_id: thread_id,
                        before_turn_id,
                        kept_turn_id,
                        deadline: Instant::now() + REWIND_PROVIDER_TIMEOUT,
                        reply: tx,
                    }));
                    if sent.is_err() {
                        self.mark_rewind_failed(
                            &op.op_id,
                            "Codex link disconnected during post-crash rewind verification",
                        )
                        .await;
                        continue;
                    }
                    match rx.await {
                        Ok(Ok(CodexRecoverOutcome::Applied)) => {
                            if let Ok(seq) = self.db.max_seq(op.session_uid.clone()).await {
                                let _ = self
                                    .db
                                    .extend_rewind_op_cut_through(
                                        op.op_id.clone(),
                                        seq,
                                        protocol::time::now_rfc3339(),
                                    )
                                    .await;
                            }
                            if self
                                .db
                                .update_rewind_op_state(
                                    op.op_id.clone(),
                                    RewindOpState::ProviderRewound,
                                    None,
                                    None,
                                    None,
                                    protocol::time::now_rfc3339(),
                                )
                                .await
                                .is_ok()
                            {
                                let _ = self.finalize_provider_rewound_op(&op.op_id, &[]).await;
                                crate::log_info!(
                                    "{}: post-attach recovery confirmed Codex rewind {} applied",
                                    op.session_uid,
                                    op.op_id
                                );
                            }
                        }
                        Ok(Ok(CodexRecoverOutcome::Unapplied)) => {
                            if op.state == RewindOpState::CodeReverted {
                                self.rollback_interrupted_code_revert(
                                    &op,
                                    "daemon restarted and confirmed Codex revert did not apply",
                                )
                                .await;
                            } else {
                                self.mark_rewind_failed(
                                    &op.op_id,
                                    "daemon restarted and confirmed Codex revert did not apply",
                                )
                                .await;
                            }
                        }
                        Ok(Ok(CodexRecoverOutcome::Unknown)) | Ok(Err(_)) | Err(_) => {
                            self.mark_rewind_failed(
                                &op.op_id,
                                "daemon restarted during Codex rewind and provider state was inconclusive; backup preserved if code was reverted",
                            )
                            .await;
                        }
                    }
                }
                Some(
                    PersistedProviderState::Claude {
                        launched_start_uuid: Some(start_uuid),
                        prior_start_json,
                    }
                    | PersistedProviderState::AcpExact {
                        launched_start_uuid: Some(start_uuid),
                        prior_start_json,
                    }
                    | PersistedProviderState::AcpReplaySeed {
                        launched_start_uuid: Some(start_uuid),
                        prior_start_json,
                        ..
                    },
                ) => {
                    self.recover_deferred_hosted_rewind(
                        &op,
                        &start_uuid,
                        prior_start_json.as_deref(),
                    )
                    .await;
                }
                _ => continue,
            }
        }
    }

    async fn recover_deferred_hosted_rewind(
        self: &Arc<Self>,
        op: &RewindOpRow,
        start_uuid: &str,
        prior_start_json: Option<&str>,
    ) {
        let settle_deadline = Instant::now() + HOSTED_RECOVER_SETTLE_WAIT;
        loop {
            if self
                .hosted_start_already_live(&op.session_uid, start_uuid)
                .await
            {
                if self
                    .db
                    .update_rewind_op_state(
                        op.op_id.clone(),
                        RewindOpState::ProviderRewound,
                        None,
                        None,
                        None,
                        protocol::time::now_rfc3339(),
                    )
                    .await
                    .is_ok()
                {
                    let _ = self.finalize_provider_rewound_op(&op.op_id, &[]).await;
                    crate::log_info!(
                        "{}: post-attach recovery confirmed hosted rewind {} live and committed",
                        op.session_uid,
                        op.op_id
                    );
                }
                return;
            }
            if !self
                .hosted_start_is_starting_alive(&op.session_uid, start_uuid)
                .await
            {
                // Re-check once in case lifecycle transitioned `Starting -> Live` between polls.
                if self
                    .hosted_start_already_live(&op.session_uid, start_uuid)
                    .await
                {
                    continue;
                }
                if self.watched_host_is_gone(&op.session_uid).await {
                    if let Some(prior_start) = prior_start_json {
                        let _ = self
                            .db
                            .restore_run_host_start(
                                op.session_uid.clone(),
                                start_uuid.to_string(),
                                prior_start.to_string(),
                            )
                            .await;
                    }
                    if op.state == RewindOpState::CodeReverted {
                        self.rollback_interrupted_code_revert(
                            op,
                            "daemon restarted and confirmed rewound host exited before starting",
                        )
                        .await;
                    } else {
                        self.mark_rewind_failed(
                            &op.op_id,
                            "daemon restarted and confirmed rewound host exited before starting",
                        )
                        .await;
                    }
                } else {
                    self.mark_rewind_failed(
                        &op.op_id,
                        "daemon restarted while rewound host state was uncertain; backup preserved if code was reverted",
                    )
                    .await;
                }
                return;
            }
            if Instant::now() >= settle_deadline {
                break;
            }
            tokio::time::sleep(STOP_POLL).await;
        }

        // Still `Starting` & `Alive` after settle window: abort the hung `Starting` host cleanly
        // via `allow_starting = true` before rolling back code; never roll back underneath a host
        // we cannot confirm stopped.
        if self
            .stop_hosted_for_rewind(&op.session_uid, Instant::now() + REWIND_STOP_WAIT, true)
            .await
            .is_ok()
        {
            if let Some(prior_start) = prior_start_json {
                let _ = self
                    .db
                    .restore_run_host_start(
                        op.session_uid.clone(),
                        start_uuid.to_string(),
                        prior_start.to_string(),
                    )
                    .await;
            }
            if op.state == RewindOpState::CodeReverted {
                self.rollback_interrupted_code_revert(
                    op,
                    "daemon restarted while rewound host was still starting and stopped it cleanly",
                )
                .await;
            } else {
                self.mark_rewind_failed(
                    &op.op_id,
                    "daemon restarted while rewound host was still starting and stopped it cleanly",
                )
                .await;
            }
        } else if self
            .hosted_start_already_live(&op.session_uid, start_uuid)
            .await
        {
            if self
                .db
                .update_rewind_op_state(
                    op.op_id.clone(),
                    RewindOpState::ProviderRewound,
                    None,
                    None,
                    None,
                    protocol::time::now_rfc3339(),
                )
                .await
                .is_ok()
            {
                let _ = self.finalize_provider_rewound_op(&op.op_id, &[]).await;
            }
        } else {
            self.mark_rewind_failed(
                &op.op_id,
                "daemon restarted while rewound host was still starting and could not confirm it stopped; backup preserved if code was reverted",
            )
            .await;
        }
    }

    // -----------------------------------------------------------------------
    // Internal helpers
    // -----------------------------------------------------------------------

    async fn resolve_claude_rewind_plan(
        &self,
        row: &SessionRow,
        checkpoint: &PromptCheckpointRow,
        is_first_visible_checkpoint: bool,
    ) -> Result<ClaudeRewindPlan, String> {
        // Check Turn #1 FIRST: even when Claude wrote a preceding `SessionStart` hook or
        // informational system entry (making Turn #1's JSONL `parentUuid` non-null), rewinding to
        // the very first visible user prompt with no prior user messages must always launch fresh.
        if is_first_visible_checkpoint {
            let has_prior_user = self
                .db
                .has_visible_user_message_before(row.session_uid.clone(), checkpoint.prompt_seq)
                .await
                .unwrap_or(true);
            if !has_prior_user {
                return Ok(ClaudeRewindPlan::Fresh);
            }
        }

        let prompt_uuid = checkpoint
            .claude_user_uuid
            .clone()
            .or_else(|| checkpoint.request_uuid.clone());
        let transcript_path = row.transcript_path.as_deref().map(PathBuf::from);
        let current_sid = row.claude_session_id.clone();
        let config_dirs = candidate_claude_config_dirs(self, &row.session_uid).await;

        if let Some(uuid) = prompt_uuid {
            let found = tokio::task::spawn_blocking(move || {
                resolve_claude_prompt_parent_in_homes(
                    transcript_path.as_deref(),
                    current_sid.as_deref(),
                    &uuid,
                    &config_dirs,
                )
            })
            .await
            .map_err(|err| format!("Claude transcript lookup failed: {err}"))?;

            if let Some(matched) = found {
                return Ok(match matched.parent_uuid {
                    Some(parent_uuid) => ClaudeRewindPlan::ForkAt {
                        source_session_id: matched.source_session_id,
                        parent_uuid,
                    },
                    None => ClaudeRewindPlan::Fresh,
                });
            }
        }

        Err(
            "Could not locate that prompt in Claude's transcript to fork cleanly; rewind refused."
                .into(),
        )
    }

    /// Launch a rewound hosted Claude/Antigravity host and reconcile any `Ambiguous` post-spawn
    /// outcome strictly before deciding whether a reverted working tree may be rolled back.
    async fn relaunch_hosted_for_rewind(
        self: &Arc<Self>,
        uid: &str,
        spec: RewindLaunchSpec,
    ) -> Result<(), (String, bool)> {
        let start_uuid = spec.start_uuid.clone();
        let deadline = Instant::now() + REWIND_PROVIDER_TIMEOUT;
        match claude_host::relaunch_for_rewind(self, uid, spec, deadline).await {
            Ok(()) => Ok(()),
            Err(RelaunchRewindError::Definitive(why)) => Err((why, true)),
            Err(RelaunchRewindError::Ambiguous {
                reason: why,
                prior_start,
            }) => {
                // If the newly spawned host already committed `Live` right as our wait ended, the
                // provider rewind SUCCEEDED; commit the cut instead of rolling back code!
                if self.hosted_start_already_live(uid, &start_uuid).await {
                    return Ok(());
                }
                // Otherwise abort the half-started/hung `Starting` host cleanly before touching
                // disk (`allow_starting = true`).
                match self
                    .stop_hosted_for_rewind(uid, Instant::now() + REWIND_STOP_WAIT, true)
                    .await
                {
                    Ok(()) => {
                        let _ = self
                            .db
                            .restore_run_host_start(uid.to_string(), start_uuid, prior_start)
                            .await;
                        Err((why, true))
                    }
                    Err(stop_why) => {
                        if self.hosted_start_already_live(uid, &start_uuid).await {
                            Ok(())
                        } else {
                            Err((
                                format!("{why}; could not confirm host stopped ({stop_why})"),
                                false,
                            ))
                        }
                    }
                }
            }
        }
    }

    async fn codex_prepare_rewind(
        &self,
        uid: &str,
        before_turn_id: &str,
        deadline: Instant,
    ) -> Result<CodexRewindPlan, CodexRewindError> {
        let Some(commands) = self.codex_link_commands(uid).await else {
            return Err(CodexRewindError::Disconnected);
        };
        let (tx, rx) = oneshot::channel();
        commands
            .send(LinkCommand::Rewind(CodexRewindCmd::Prepare {
                before_turn_id: before_turn_id.to_string(),
                deadline,
                reply: tx,
            }))
            .map_err(|_| CodexRewindError::Disconnected)?;
        rx.await.map_err(|_| CodexRewindError::Disconnected)?
    }

    async fn codex_execute_rewind(
        &self,
        uid: &str,
        before_turn_id: &str,
        deadline: Instant,
    ) -> Result<(), CodexRewindError> {
        let Some(commands) = self.codex_link_commands(uid).await else {
            return Err(CodexRewindError::Disconnected);
        };
        let (tx, rx) = oneshot::channel();
        commands
            .send(LinkCommand::Rewind(CodexRewindCmd::Execute {
                before_turn_id: before_turn_id.to_string(),
                deadline,
                reply: tx,
            }))
            .map_err(|_| CodexRewindError::Disconnected)?;
        rx.await.map_err(|_| CodexRewindError::Disconnected)?
    }

    async fn codex_recover_rewind(
        &self,
        uid: &str,
        expected_thread_id: &str,
        before_turn_id: &str,
        kept_turn_id: Option<&str>,
        deadline: Instant,
    ) -> Result<CodexRecoverOutcome, CodexRewindError> {
        let Some(commands) = self.codex_link_commands(uid).await else {
            return Err(CodexRewindError::Disconnected);
        };
        let (tx, rx) = oneshot::channel();
        commands
            .send(LinkCommand::Rewind(CodexRewindCmd::Recover {
                expected_thread_id: expected_thread_id.to_string(),
                before_turn_id: before_turn_id.to_string(),
                kept_turn_id: kept_turn_id.map(str::to_string),
                deadline,
                reply: tx,
            }))
            .map_err(|_| CodexRewindError::Disconnected)?;
        rx.await.map_err(|_| CodexRewindError::Disconnected)?
    }

    async fn stop_hosted_for_rewind(
        self: &Arc<Self>,
        uid: &str,
        deadline: Instant,
        allow_starting: bool,
    ) -> Result<(), String> {
        match self
            .stop_run_for_rewind_under_control(uid, allow_starting)
            .await
        {
            StopRunResult::Stopping | StopRunResult::AlreadyEnded => {}
            StopRunResult::Refused { reason } => {
                return Err(format!(
                    "Could not stop the running session before rewinding: {reason}"
                ));
            }
        }
        loop {
            let lifecycle = self
                .db
                .get_session(uid.to_string())
                .await
                .map_err(|err| format!("could not poll session lifecycle while stopping: {err:#}"))?
                .map(|r| r.lifecycle);
            let link_open = self.has_host_link(uid).await;
            let host_gone = self.watched_host_is_gone(uid).await;
            if matches!(lifecycle, Some(Lifecycle::Exited | Lifecycle::Failed))
                && !link_open
                && host_gone
            {
                return Ok(());
            }
            if lifecycle == Some(Lifecycle::Stopping) && !link_open && host_gone {
                // Host process is already gone; drive `Stopping -> Exited` immediately instead of
                // waiting for the background watcher sweep.
                claude_host::end_if_host_gone(self, uid).await;
                if self
                    .db
                    .get_session(uid.to_string())
                    .await
                    .ok()
                    .flatten()
                    .is_some_and(|r| matches!(r.lifecycle, Lifecycle::Exited | Lifecycle::Failed))
                {
                    return Ok(());
                }
            }
            if Instant::now() >= deadline {
                return Err(
                    "Timed out waiting for the running session process to stop before rewinding."
                        .into(),
                );
            }
            tokio::time::sleep(STOP_POLL).await;
        }
    }

    async fn watched_host_is_gone(&self, uid: &str) -> bool {
        match self.db.watched_host(uid.to_string()).await {
            Ok(Some(watch)) => {
                let earlier_boot = matches!(
                    (watch.boot, boot_identity()),
                    (Some(then), Some(now)) if then != now
                );
                earlier_boot || liveness(&watch.host) == Liveness::Gone
            }
            Ok(None) => true,
            Err(_) => false,
        }
    }

    async fn hosted_start_already_live(&self, uid: &str, start_uuid: &str) -> bool {
        let Ok(Some(linked)) = self.db.hosted_link(uid.to_string()).await else {
            return false;
        };
        if linked.lifecycle != Lifecycle::Live {
            return false;
        }
        let Some(raw_start) = linked.start.as_deref() else {
            return false;
        };
        matches!(
            serde_json::from_str::<protocol::host::ToHost>(raw_start),
            Ok(protocol::host::ToHost::Start { uuid, .. }) if uuid == start_uuid
        )
    }

    async fn hosted_start_is_starting_alive(&self, uid: &str, start_uuid: &str) -> bool {
        let Ok(Some(linked)) = self.db.hosted_link(uid.to_string()).await else {
            return false;
        };
        if linked.lifecycle != Lifecycle::Starting {
            return false;
        }
        let Some(raw_start) = linked.start.as_deref() else {
            return false;
        };
        let matches_start = matches!(
            serde_json::from_str::<protocol::host::ToHost>(raw_start),
            Ok(protocol::host::ToHost::Start { uuid, .. }) if uuid == start_uuid
        );
        if !matches_start {
            return false;
        }
        match self.db.watched_host(uid.to_string()).await {
            Ok(Some(watch)) => {
                let earlier_boot = matches!(
                    (watch.boot, boot_identity()),
                    (Some(then), Some(now)) if then != now
                );
                !earlier_boot && liveness(&watch.host) == Liveness::Alive
            }
            _ => false,
        }
    }

    async fn wait_for_codex_link_on_recovery(
        &self,
        uid: &str,
        deadline: Instant,
    ) -> Option<tokio::sync::mpsc::UnboundedSender<LinkCommand>> {
        loop {
            if let Some(commands) = self.codex_link_commands(uid).await {
                return Some(commands);
            }
            let alive = match self.db.watched_host(uid.to_string()).await {
                Ok(Some(watch)) => liveness(&watch.host) == Liveness::Alive,
                _ => false,
            };
            if !alive || Instant::now() >= deadline {
                return None;
            }
            tokio::time::sleep(STOP_POLL).await;
        }
    }

    async fn is_session_busy_for_code_undo(&self, row: &SessionRow) -> bool {
        if self.has_pending_cards(&row.session_uid).await {
            return true;
        }
        match row.lifecycle {
            Lifecycle::Starting | Lifecycle::Stopping | Lifecycle::Unknown => true,
            Lifecycle::Live => match row.agent {
                AgentKind::Codex => {
                    let Some(commands) = self.codex_link_commands(&row.session_uid).await else {
                        return true;
                    };
                    let (reply, told) = oneshot::channel();
                    commands
                        .send(LinkCommand::TurnRunning(reply))
                        .is_err()
                        || told.await.unwrap_or(true)
                }
                AgentKind::Claude => self
                    .db
                    .turn_running(row.session_uid.clone())
                    .await
                    .unwrap_or(true),
                AgentKind::Antigravity => self
                    .db
                    .acp_turn_running(row.session_uid.clone())
                    .await
                    .unwrap_or(true),
                AgentKind::Unsupported(_) => true,
            },
            Lifecycle::Exited | Lifecycle::Failed => false,
        }
    }

    async fn finalize_provider_rewound_op(
        &self,
        op_id: &str,
        extra_pre_cut: &[(String, bool)],
    ) -> Result<RewindOpRow, String> {
        let op = self
            .db
            .get_rewind_op(op_id.to_string())
            .await
            .map_err(|err| format!("could not read rewind op {op_id}: {err:#}"))?
            .ok_or_else(|| format!("rewind op {op_id} not found"))?;
        let uid = op.session_uid.clone();

        // Retire all remaining pending approval surfaces before committing the cut.
        self.retire_pending_for_rewind(&uid, op.target_prompt_seq, &op.op_id, extra_pre_cut)
            .await;

        let now = protocol::time::now_rfc3339();
        let committed = self
            .db
            .commit_rewind_op_with_cut(op_id.to_string(), now)
            .await
            .map_err(|err| format!("could not commit rewind cut for {op_id}: {err:#}"))?;

        self.rebuild_session_facts(&uid).await;

        let session_name = self
            .db
            .get_session(uid.clone())
            .await
            .ok()
            .flatten()
            .map(|r| r.session_id)
            .unwrap_or_else(|| uid.clone());
        let code_reverted = committed.mode == RewindMode::CodeAndConversation;
        let undo_available =
            code_reverted && committed.backup_tree_oid.is_some() && committed.undo_state.is_none();
        let notice_ev = PendingEvent::new(
            &SessionKey::new(&uid, &session_name),
            EventKind::Notification,
            json!({
                "notification_type": notice::REWOUND,
                "op_id": committed.op_id,
                "target_prompt_seq": committed.target_prompt_seq,
                "rewind_epoch": committed.rewind_epoch,
                "cut": {
                    "from_seq": committed.cut_from_seq,
                    "through_seq": committed.cut_through_seq,
                },
                "mode": committed.mode,
                "fidelity": committed.fidelity,
                "code_reverted": code_reverted,
                "undo_available": undo_available,
            }),
            Source::Daemon,
        )
        .with_source_event_id(format!("rewound:{}", committed.op_id));
        if let Err(err) = self.ingest(notice_ev).await {
            crate::log_error!("{uid}: could not file rewound notice: {err:#}");
        }
        Ok(committed)
    }

    async fn mark_rewind_failed(&self, op_id: &str, reason: &str) {
        if let Err(err) = self
            .db
            .update_rewind_op_state(
                op_id.to_string(),
                RewindOpState::Failed,
                None,
                None,
                Some(reason.to_string()),
                protocol::time::now_rfc3339(),
            )
            .await
        {
            crate::log_error!("rewind op {op_id}: could not mark failed: {err:#}");
        }
    }

    async fn fail_or_rollback_after_code_revert(
        &self,
        uid: &str,
        op_id: &str,
        worktree_root: Option<&str>,
        backup_tree_oid: Option<&str>,
        reason: String,
        can_rollback_code: bool,
    ) -> RewindResult {
        if can_rollback_code {
            if let (Some(wt), Some(backup_oid)) = (worktree_root, backup_tree_oid) {
                match checkpoints::restore_tree_delta(
                    &self.checkpoints_root(),
                    wt,
                    uid,
                    op_id,
                    backup_oid,
                    false,
                    self.config.git_bin.as_deref(),
                    REWIND_GIT_TIMEOUT,
                )
                .await
                {
                    Ok(_) => {
                        let msg = format!("{reason} (working tree changes were restored)");
                        let _ = self
                            .db
                            .update_rewind_op_state(
                                op_id.to_string(),
                                RewindOpState::RolledBack,
                                None,
                                None,
                                Some(msg.clone()),
                                protocol::time::now_rfc3339(),
                            )
                            .await;
                        self.refresh_tree(uid);
                        return RewindResult::Failed { reason: msg };
                    }
                    Err(rb_err) => {
                        let msg = format!(
                            "{reason}; automatic code rollback also failed ({rb_err}); backup snapshot {backup_oid} is preserved"
                        );
                        self.mark_rewind_failed(op_id, &msg).await;
                        return RewindResult::Failed { reason: msg };
                    }
                }
            }
        }
        let msg = if backup_tree_oid.is_some() {
            format!("{reason} (pre-revert backup snapshot preserved)")
        } else {
            reason
        };
        self.mark_rewind_failed(op_id, &msg).await;
        RewindResult::Failed { reason: msg }
    }

    async fn rollback_interrupted_code_revert(&self, op: &RewindOpRow, reason: &str) {
        let (Some(wt), Some(backup_oid)) =
            (op.worktree_root.as_deref(), op.backup_tree_oid.as_deref())
        else {
            self.mark_rewind_failed(&op.op_id, reason).await;
            return;
        };
        let gate = self.git_gate(wt).await;
        let _git_guard = gate.lock().await;
        if self.shares_worktree(&op.session_uid, wt).await {
            let msg = format!(
                "{reason}; worktree is shared so automatic rollback was skipped (backup preserved)"
            );
            self.mark_rewind_failed(&op.op_id, &msg).await;
            return;
        }
        match checkpoints::restore_tree_delta(
            &self.checkpoints_root(),
            wt,
            &op.session_uid,
            &op.op_id,
            backup_oid,
            false,
            self.config.git_bin.as_deref(),
            REWIND_GIT_TIMEOUT,
        )
        .await
        {
            Ok(_) => {
                let msg = format!("{reason}; working tree restored from pre-revert backup");
                if let Err(err) = self
                    .db
                    .update_rewind_op_state(
                        op.op_id.clone(),
                        RewindOpState::RolledBack,
                        None,
                        None,
                        Some(msg),
                        protocol::time::now_rfc3339(),
                    )
                    .await
                {
                    crate::log_error!(
                        "{}: could not mark op {} rolled_back: {err:#}",
                        op.session_uid,
                        op.op_id
                    );
                }
            }
            Err(err) => {
                let msg = format!("{reason}; automatic rollback failed ({err}); backup preserved");
                self.mark_rewind_failed(&op.op_id, &msg).await;
            }
        }
    }
}

fn replay_existing_rewind_op(
    existing: &RewindOpRow,
    prompt_seq: u64,
    mode: RewindMode,
) -> RewindResult {
    if existing.target_prompt_seq != prompt_seq || existing.mode != mode {
        return RewindResult::Refused {
            reason: "request_id was already used for a different rewind request.".into(),
        };
    }
    match existing.state {
        RewindOpState::Committed => RewindResult::Duplicate {
            op_id: existing.op_id.clone(),
            rewind_epoch: existing.rewind_epoch,
            cut: RewindCut {
                from_seq: existing.cut_from_seq,
                through_seq: existing.cut_through_seq,
            },
            code_reverted: existing.mode == RewindMode::CodeAndConversation,
            undo_available: existing.mode == RewindMode::CodeAndConversation
                && existing.backup_tree_oid.is_some()
                && existing.undo_state.is_none(),
        },
        RewindOpState::Failed | RewindOpState::RolledBack => RewindResult::Failed {
            reason: existing
                .error
                .clone()
                .unwrap_or_else(|| "earlier rewind attempt failed".into()),
        },
        RewindOpState::Prepared
        | RewindOpState::CodeReverted
        | RewindOpState::ProviderRewound => RewindResult::Refused {
            reason: "A rewind operation is already in progress for this session.".into(),
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::Command;
    use std::sync::Mutex as StdMutex;

    use futures_util::{SinkExt, StreamExt};
    use protocol::host::{McpCommand, StartOptions, ToHost, Trust};
    use tokio::net::UnixListener;
    use tokio_tungstenite::tungstenite::Message;

    struct TestDir(PathBuf);

    impl TestDir {
        fn new(tag: &str) -> Self {
            let unique = protocol::uid::new().unwrap();
            let path = std::env::temp_dir().join(format!("cc-rw-{tag}-{unique}"));
            std::fs::create_dir_all(&path).unwrap();
            Self(path)
        }

        fn path(&self) -> &Path {
            &self.0
        }
    }

    impl Drop for TestDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn test_daemon(label: &str, checkpoints_root: &Path) -> Arc<Daemon> {
        let store = Arc::new(crate::store::Store::open_temp(label));
        let daemon = Daemon::new(
            protocol::config::Config::default(),
            store,
            Arc::new(crate::apns::LoggingPushSender::new()),
            crate::state::Endpoint {
                host: "127.0.0.1".into(),
                port: 0,
                tls: false,
            },
        );
        let _ = daemon
            .checkpoints_root_override
            .set(checkpoints_root.to_path_buf());
        daemon
    }

    fn init_git_repo(dir: &Path) {
        let run = |args: &[&str]| {
            let status = Command::new("git")
                .current_dir(dir)
                .env_remove("GIT_DIR")
                .env_remove("GIT_WORK_TREE")
                .args(args)
                .status()
                .expect("spawn git");
            assert!(status.success(), "git {args:?} failed");
        };
        run(&["init", "-q"]);
        run(&["config", "user.email", "test@codeconnect.dev"]);
        run(&["config", "user.name", "Test"]);
        std::fs::write(dir.join("app.txt"), "v1\n").unwrap();
        run(&["add", "app.txt"]);
        run(&["commit", "-q", "-m", "initial"]);
    }

    fn make_session_row(
        uid: &str,
        cwd: &Path,
        agent: AgentKind,
        lifecycle: Lifecycle,
        claude_session_id: Option<&str>,
        codex_thread_id: Option<&str>,
    ) -> SessionRow {
        SessionRow {
            session_uid: uid.to_string(),
            session_id: uid.to_string(),
            cwd: cwd.to_string_lossy().into_owned(),
            claude_session_id: claude_session_id.map(str::to_string),
            transcript_path: None,
            lifecycle,
            created_at: "2026-11-30T00:00:00Z".into(),
            updated_at: "2026-11-30T00:00:00Z".into(),
            agent,
            codex_thread_id: codex_thread_id.map(str::to_string),
        }
    }

    fn dummy_start_json(agent: AgentKind, cwd: &Path) -> String {
        serde_json::to_string(&ToHost::Start {
            uuid: "start-1".into(),
            options: StartOptions {
                agent,
                cwd: cwd.to_string_lossy().into_owned(),
                claude_path: "/usr/bin/true".into(),
                permission_mode: None,
                trust: Trust::Trusted,
                resume: None,
                resume_session_at: None,
                fork_session: false,
                model: None,
                effort: None,
                worktree: None,
                additional_directories: Vec::new(),
                mail: McpCommand {
                    command: "/usr/bin/true".into(),
                    args: Vec::new(),
                },
            },
            prompt: "initial".into(),
        })
        .unwrap()
    }

    #[derive(Clone)]
    struct MockCodexState {
        thread_id: String,
        history_mode: String,
        status_type: String,
        /// Turns newest-first (`desc`).
        turns_desc: Vec<String>,
        revert_error: Option<(i64, String)>,
        foreign_revert_thread: bool,
        duplicate_cursor: bool,
        reverted_before: Vec<String>,
        started_prompts: Vec<String>,
    }

    async fn spawn_mock_codex_server(
        sock_path: PathBuf,
        state: Arc<StdMutex<MockCodexState>>,
    ) -> tokio::task::JoinHandle<()> {
        let listener = UnixListener::bind(&sock_path).expect("bind mock codex sock");
        tokio::spawn(async move {
            let Ok((stream, _)) = listener.accept().await else {
                return;
            };
            let Ok(mut ws) = tokio_tungstenite::accept_async(stream).await else {
                return;
            };
            while let Some(Ok(msg)) = ws.next().await {
                let Message::Text(text) = msg else {
                    if matches!(msg, Message::Close(_)) {
                        break;
                    }
                    continue;
                };
                let Ok(frame) = serde_json::from_str::<Value>(&text) else {
                    continue;
                };
                let Some(id) = frame.get("id").cloned() else {
                    continue;
                };
                let method = frame["method"].as_str().unwrap_or_default();
                let params = &frame["params"];
                let reply = {
                    let mut st = state.lock().unwrap();
                    match method {
                        "thread/read" => json!({
                            "id": id,
                            "result": {
                                "thread": {
                                    "id": st.thread_id,
                                    "historyMode": st.history_mode,
                                    "status": { "type": st.status_type },
                                }
                            }
                        }),
                        "thread/turns/list" => {
                            let cursor = params["cursor"].as_str();
                            let page_size = 2usize;
                            let offset = match cursor {
                                None => 0,
                                Some(c) => c.parse::<usize>().unwrap_or(0),
                            };
                            let end = (offset + page_size).min(st.turns_desc.len());
                            let data: Vec<Value> = st.turns_desc[offset..end]
                                .iter()
                                .map(|tid| json!({ "id": tid }))
                                .collect();
                            let next_cursor = if st.duplicate_cursor {
                                Value::String("stuck-cursor".into())
                            } else if end < st.turns_desc.len() {
                                Value::String(end.to_string())
                            } else {
                                Value::Null
                            };
                            json!({
                                "id": id,
                                "result": {
                                    "data": data,
                                    "nextCursor": next_cursor,
                                }
                            })
                        }
                        "thread/revert" => {
                            if let Some((code, ref message)) = st.revert_error {
                                json!({
                                    "id": id,
                                    "error": { "code": code, "message": message }
                                })
                            } else {
                                let before = params["beforeTurnId"]
                                    .as_str()
                                    .unwrap_or_default()
                                    .to_string();
                                st.reverted_before.push(before.clone());
                                if let Some(pos) =
                                    st.turns_desc.iter().position(|t| t == &before)
                                {
                                    st.turns_desc = st.turns_desc[(pos + 1)..].to_vec();
                                }
                                let ret_thread = if st.foreign_revert_thread {
                                    "thr-FOREIGN".to_string()
                                } else {
                                    st.thread_id.clone()
                                };
                                json!({
                                    "id": id,
                                    "result": { "thread": { "id": ret_thread } }
                                })
                            }
                        }
                        "turn/start" => {
                            if let Some(t) = params["input"][0]["text"].as_str() {
                                st.started_prompts.push(t.to_string());
                            }
                            let new_turn = format!("turn-new-{}", st.started_prompts.len());
                            st.turns_desc.insert(0, new_turn.clone());
                            json!({
                                "id": id,
                                "result": { "turn": { "id": new_turn } }
                            })
                        }
                        _ => json!({
                            "id": id,
                            "error": { "code": -32601, "message": format!("unknown method {method}") }
                        }),
                    }
                };
                if ws.send(Message::Text(reply.to_string())).await.is_err() {
                    break;
                }
            }
        })
    }

    #[test]
    fn claude_jsonl_parent_uuid_skips_local_command_caveat_resolves_cross_fork_and_rejects_symlinks()
    {
        let tmp = TestDir::new("t");
        let claude_home = tmp.path().join("claude_home");
        let project_dir = claude_home.join("projects").join("-tmp-repo");
        std::fs::create_dir_all(&project_dir).unwrap();

        // Older fork transcript containing Turn 1 (null parent), Turn 2 (assistant parent),
        // single caveat + Turn 3, and chained two caveats + Turn 4, plus an oversized junk line.
        let older_path = project_dir.join("sess-old.jsonl");
        let huge_junk = "x".repeat(MAX_JSONL_LINE_BYTES + 128);
        let lines = [
            json!({"type":"user","uuid":"u1","parentUuid":null,"message":{"role":"user","content":"first"}}).to_string(),
            json!({"type":"assistant","uuid":"a1","parentUuid":"u1"}).to_string(),
            json!({"type":"user","uuid":"u2","parentUuid":"a1","message":{"role":"user","content":"second"}}).to_string(),
            json!({"type":"assistant","uuid":"a2","parentUuid":"u2"}).to_string(),
            json!({"type":"user","uuid":"cav1","parentUuid":"a2","isMeta":true,"message":{"role":"user","content":"<local-command-caveat>ignore"}}).to_string(),
            json!({"type":"user","uuid":"u3","parentUuid":"cav1","message":{"role":"user","content":"third"}}).to_string(),
            json!({"type":"user","uuid":"cav2","parentUuid":"u3","isMeta":true,"message":{"role":"user","content":"<local-command-caveat>c1"}}).to_string(),
            json!({"type":"user","uuid":"cav3","parentUuid":"cav2","isMeta":true,"message":{"role":"user","content":"<local-command-caveat>c2"}}).to_string(),
            huge_junk,
            json!({"type":"user","uuid":"u4","parentUuid":"cav3","message":{"role":"user","content":"fourth"}}).to_string(),
        ];
        std::fs::write(&older_path, format!("{}\n", lines.join("\n"))).unwrap();

        // Newer forked session file that only has u5.
        let newer_path = project_dir.join("sess-new.jsonl");
        std::fs::write(
            &newer_path,
            format!(
                "{}\n",
                json!({"type":"user","uuid":"u5","parentUuid":"a1","message":{"role":"user","content":"forked"}})
            ),
        )
        .unwrap();

        // Direct file assertions.
        assert_eq!(read_claude_prompt_parent_in_file(&older_path, "u1"), Some(None));
        assert_eq!(
            read_claude_prompt_parent_in_file(&older_path, "u2"),
            Some(Some("a1".into()))
        );
        assert_eq!(
            read_claude_prompt_parent_in_file(&older_path, "u3"),
            Some(Some("a2".into())),
            "must skip single <local-command-caveat> meta row"
        );
        assert_eq!(
            read_claude_prompt_parent_in_file(&older_path, "u4"),
            Some(Some("u3".into())),
            "must skip chained caveats and survive oversized preceding line"
        );

        // Cross-fork lookup: current_session_id is sess-new, target u3 lives in sibling sess-old.
        let found = resolve_claude_prompt_parent_in_homes(
            None,
            Some("sess-new"),
            "u3",
            std::slice::from_ref(&claude_home),
        )
        .expect("cross-fork lookup must find u3 in sibling sess-old.jsonl");
        assert_eq!(found.source_session_id, "sess-old");
        assert_eq!(found.parent_uuid.as_deref(), Some("a2"));

        // Symlinked transcript MUST be refused.
        let link_path = project_dir.join("sess-sym.jsonl");
        std::os::unix::fs::symlink(&older_path, &link_path).unwrap();
        assert_eq!(read_claude_prompt_parent_in_file(&link_path, "u2"), None);
    }

    #[tokio::test]
    async fn acp_replay_seed_respects_utf8_cap_and_consumes_once_and_supersedes_on_exact_rewind() {
        let tmp = TestDir::new("t");
        let daemon = test_daemon("rewind-acp-seed", tmp.path());
        let uid = "01ACPREWIND000000000000001";
        let key = SessionKey::new(uid, uid);
        let row = make_session_row(
            uid,
            tmp.path(),
            AgentKind::Antigravity,
            Lifecycle::Live,
            Some("acp-1"),
            None,
        );
        daemon
            .store
            .begin_run(&row, uid, Some(&dummy_start_json(AgentKind::Antigravity, tmp.path())), None)
            .unwrap();

        // Seed multi-byte UTF-8 events + a huge assistant message to prove UTF-8 safe truncation.
        let big_emoji = "🦀日本語".repeat(5_000);
        let e1 = PendingEvent::new(
            &key,
            EventKind::UserMessage,
            json!({"text": "Hello 🚀"}),
            Source::Daemon,
        );
        let e2 = PendingEvent::new(
            &key,
            EventKind::AgentMessage,
            json!({"text": big_emoji}),
            Source::Acp,
        );
        let e3 = PendingEvent::new(
            &key,
            EventKind::UserMessage,
            json!({"text": "Turn 2 target"}),
            Source::Daemon,
        );
        let f1 = daemon.store.append_event(&e1).unwrap().unwrap();
        let f2 = daemon.store.append_event(&e2).unwrap().unwrap();
        let f3 = daemon.store.append_event(&e3).unwrap().unwrap();

        let seed = build_acp_replay_seed(&[f1, f2, f3.clone()], f3.seq);
        assert!(seed.chars().count() <= MAX_REPLAY_SEED_CHARS);
        assert!(seed.contains("Context restored after rewind"));
        assert!(!seed.contains("Turn 2 target"));

        // Persist a committed ReplaySeed rewind op and verify single-consumption semantics.
        let now = "2026-11-30T00:01:00Z";
        daemon
            .store
            .begin_rewind_op(
                "op-seed-1",
                uid,
                "req-seed-1",
                f3.seq,
                RewindMode::ConversationOnly,
                RewindFidelity::ReplaySeed,
                RewindCut::new(f3.seq, f3.seq).unwrap(),
                Some(0),
                None,
                None,
                now,
            )
            .unwrap();
        let state_json = serde_json::to_string(&PersistedProviderState::AcpReplaySeed {
            launched_start_uuid: Some("rewind:op-seed-1".into()),
            prior_start_json: None,
            pending_replay_seed: seed.clone(),
            seed_consumed: false,
        })
        .unwrap();
        daemon
            .store
            .set_rewind_op_provider_state("op-seed-1", &state_json, now)
            .unwrap();
        daemon.store.commit_rewind_op_with_cut("op-seed-1", now).unwrap();

        let (wired, op) = daemon.with_replay_seed(uid, "My edited prompt").await;
        assert_eq!(op.as_deref(), Some("op-seed-1"));
        assert!(wired.starts_with("[Context restored after rewind"));
        assert!(wired.ends_with("My edited prompt"));

        daemon.consume_replay_seed(uid, Some("op-seed-1")).await;
        let (second, op2) = daemon.with_replay_seed(uid, "Next turn").await;
        assert_eq!(op2, None);
        assert_eq!(second, "Next turn");

        // Second unconsumed ReplaySeed superseded by a later Exact Turn #1 rewind.
        daemon
            .store
            .begin_rewind_op(
                "op-seed-2",
                uid,
                "req-seed-2",
                f3.seq,
                RewindMode::ConversationOnly,
                RewindFidelity::ReplaySeed,
                RewindCut::new(f3.seq, f3.seq).unwrap(),
                Some(1),
                None,
                None,
                now,
            )
            .unwrap();
        daemon
            .store
            .set_rewind_op_provider_state("op-seed-2", &state_json, now)
            .unwrap();
        daemon.store.commit_rewind_op_with_cut("op-seed-2", now).unwrap();
        assert!(daemon.with_replay_seed(uid, "x").await.1.is_some());

        daemon
            .store
            .begin_rewind_op(
                "op-exact-3",
                uid,
                "req-exact-3",
                1,
                RewindMode::ConversationOnly,
                RewindFidelity::Exact,
                RewindCut::new(1, f3.seq).unwrap(),
                Some(2),
                None,
                None,
                now,
            )
            .unwrap();
        daemon.store.commit_rewind_op_with_cut("op-exact-3", now).unwrap();
        assert_eq!(
            daemon.with_replay_seed(uid, "fresh").await,
            ("fresh".to_string(), None),
            "newer Exact rewind must supersede older unconsumed ReplaySeed"
        );
    }

    #[tokio::test]
    async fn codex_live_rewind_code_and_conversation_undo_idempotency_conflict_and_edited_prompt() {
        let tmp = TestDir::new("t");
        let repo = tmp.path().join("repo");
        let root = tmp.path().join("state");
        std::fs::create_dir_all(&repo).unwrap();
        std::fs::create_dir_all(&root).unwrap();
        init_git_repo(&repo);

        let daemon = test_daemon("rewind-codex-e2e", &root);
        let uid = "01CODEXREWIND0000000000001";
        let key = SessionKey::new(uid, uid);
        let row = make_session_row(
            uid,
            &repo,
            AgentKind::Codex,
            Lifecycle::Live,
            None,
            Some("thr-1"),
        );
        daemon.store.begin_run(&row, uid, None, None).unwrap();

        // Turn 1 (v1 -> v2).
        let snap1 = checkpoints::capture_snapshot(&root, repo.to_str().unwrap(), uid, "t1", None, REWIND_GIT_TIMEOUT)
            .await
            .unwrap();
        let p1 = daemon
            .ingest(
                PendingEvent::new(&key, EventKind::UserMessage, json!({"text": "turn 1"}), Source::Daemon)
                    .with_turn_id(Some("turn-1".into())),
            )
            .await
            .unwrap()
            .unwrap();
        daemon
            .store
            .bind_checkpoint_snapshot(uid, p1.seq, &snap1.worktree_root, snap1.head_oid.as_deref(), &snap1.tree_oid)
            .unwrap();
        std::fs::write(repo.join("app.txt"), "v2\n").unwrap();

        // Turn 2 (v2 -> v3 + extra.txt).
        let snap2 = checkpoints::capture_snapshot(&root, repo.to_str().unwrap(), uid, "t2", None, REWIND_GIT_TIMEOUT)
            .await
            .unwrap();
        let p2 = daemon
            .ingest(
                PendingEvent::new(&key, EventKind::UserMessage, json!({"text": "turn 2"}), Source::Daemon)
                    .with_turn_id(Some("turn-2".into())),
            )
            .await
            .unwrap()
            .unwrap();
        daemon
            .store
            .bind_checkpoint_snapshot(uid, p2.seq, &snap2.worktree_root, snap2.head_oid.as_deref(), &snap2.tree_oid)
            .unwrap();
        std::fs::write(repo.join("app.txt"), "v3\n").unwrap();
        std::fs::write(repo.join("extra.txt"), "created in turn 2\n").unwrap();
        let _r2 = daemon
            .ingest(PendingEvent::new(
                &key,
                EventKind::AgentMessage,
                json!({"text": "done turn 2"}),
                Source::Codex,
            ))
            .await
            .unwrap()
            .unwrap();

        // Mock Codex app-server with 3 turns spanning 2 pagination pages.
        let mock_state = Arc::new(StdMutex::new(MockCodexState {
            thread_id: "thr-1".into(),
            history_mode: "paginated".into(),
            status_type: "idle".into(),
            turns_desc: vec!["turn-3".into(), "turn-2".into(), "turn-1".into()],
            revert_error: None,
            foreign_revert_thread: false,
            duplicate_cursor: false,
            reverted_before: Vec::new(),
            started_prompts: Vec::new(),
        }));
        let sock = tmp.path().join("codex.sock");
        let _srv = spawn_mock_codex_server(sock.clone(), Arc::clone(&mock_state)).await;
        let _link = crate::codex_host::attach_test_link(
            Arc::clone(&daemon),
            uid.to_string(),
            "thr-1".into(),
            &sock,
        )
        .await;

        // 1. PreviewRewind is strictly read-only and reports exact affected files & events.
        let preview = daemon.preview_rewind(uid, p2.seq).await;
        match preview {
            PreviewRewindResult::Ok { preview } => {
                assert_eq!(preview.fidelity, RewindFidelity::Exact);
                assert_eq!(preview.fidelity_note, None);
                assert_eq!(preview.code_revert, CodeRevertCapability::Available);
                assert_eq!(preview.affected_files, vec!["app.txt", "extra.txt"]);
                assert_eq!(preview.affected_events, 3); // p2 + r2 + LinkState
            }
            other => panic!("expected PreviewRewindResult::Ok, got {other:?}"),
        }

        // 2. Stale expected_epoch refused cleanly.
        let stale = daemon
            .execute_rewind(uid, "req-stale", p2.seq, RewindMode::CodeAndConversation, None, Some(7))
            .await;
        assert!(matches!(stale, RewindResult::Refused { .. }));

        // 3. Execute CodeAndConversation rewind with edited_prompt!
        let applied = daemon
            .execute_rewind(
                uid,
                "req-rewind-1",
                p2.seq,
                RewindMode::CodeAndConversation,
                Some("better turn 2".into()),
                Some(0),
            )
            .await;
        let op_id = match applied {
            RewindResult::Applied {
                op_id,
                rewind_epoch,
                cut,
                fidelity,
                code_reverted,
                undo_available,
                edited_prompt_sent,
                ..
            } => {
                assert_eq!(rewind_epoch, 1);
                assert_eq!(cut.from_seq, p2.seq);
                assert_eq!(fidelity, RewindFidelity::Exact);
                assert!(code_reverted);
                assert!(undo_available);
                assert!(edited_prompt_sent);
                op_id
            }
            other => panic!("expected Applied, got {other:?}"),
        };

        // Working tree reverted cleanly to pre-turn-2 state (v2, extra.txt deleted).
        assert_eq!(std::fs::read_to_string(repo.join("app.txt")).unwrap(), "v2\n");
        assert!(!repo.join("extra.txt").exists());
        assert_eq!(mock_state.lock().unwrap().reverted_before, vec!["turn-2"]);
        assert_eq!(mock_state.lock().unwrap().started_prompts, vec!["better turn 2"]);

        // 4. Idempotent replay returns Duplicate; same request_id with different payload returns Refused.
        let dup = daemon
            .execute_rewind(
                uid,
                "req-rewind-1",
                p2.seq,
                RewindMode::CodeAndConversation,
                None,
                Some(0),
            )
            .await;
        assert!(matches!(dup, RewindResult::Duplicate { rewind_epoch: 1, .. }));

        let conflict = daemon
            .execute_rewind(
                uid,
                "req-rewind-1",
                p1.seq,
                RewindMode::ConversationOnly,
                None,
                Some(1),
            )
            .await;
        assert!(matches!(conflict, RewindResult::Refused { .. }));

        // 5. SessionSummary advertises active undo_code_revert.
        let summaries = daemon.sessions().await.unwrap();
        let summary = summaries.iter().find(|s| s.session_uid == uid).unwrap();
        assert_eq!(summary.rewind_epoch, 1);
        assert!(summary.rewind.as_ref().unwrap().available);
        assert_eq!(
            summary
                .rewind
                .as_ref()
                .unwrap()
                .undo_code_revert
                .as_ref()
                .unwrap()
                .op_id,
            op_id
        );

        // 6. 1-click Undo Code Revert restores v3 + extra.txt cleanly, and second undo is Duplicate.
        let undone = daemon.undo_code_revert(uid, "req-undo-1", &op_id).await;
        assert!(matches!(
            undone,
            UndoCodeRevertResult::Applied {
                restored_files: 2,
                ..
            }
        ));
        assert_eq!(std::fs::read_to_string(repo.join("app.txt")).unwrap(), "v3\n");
        assert_eq!(
            std::fs::read_to_string(repo.join("extra.txt")).unwrap(),
            "created in turn 2\n"
        );
        let undone_dup = daemon.undo_code_revert(uid, "req-undo-2", &op_id).await;
        assert!(matches!(undone_dup, UndoCodeRevertResult::Duplicate { .. }));

        // Undo banner is now cleared on SessionSummary.
        let summaries_after = daemon.sessions().await.unwrap();
        let summary_after = summaries_after
            .iter()
            .find(|s| s.session_uid == uid)
            .unwrap();
        assert!(summary_after.rewind.as_ref().unwrap().undo_code_revert.is_none());
    }

    #[tokio::test]
    async fn codex_definitive_refusal_auto_rolls_back_code_and_refuses_cursor_cycle_and_shared_worktree()
    {
        let tmp = TestDir::new("t");
        let repo = tmp.path().join("repo");
        let root = tmp.path().join("state");
        std::fs::create_dir_all(&repo).unwrap();
        std::fs::create_dir_all(&root).unwrap();
        init_git_repo(&repo);

        let daemon = test_daemon("rewind-codex-rollback", &root);
        let uid = "01CODEXROLLBACK00000000001";
        let key = SessionKey::new(uid, uid);
        let row = make_session_row(
            uid,
            &repo,
            AgentKind::Codex,
            Lifecycle::Live,
            None,
            Some("thr-rb"),
        );
        daemon.store.begin_run(&row, uid, None, None).unwrap();

        let snap = checkpoints::capture_snapshot(&root, repo.to_str().unwrap(), uid, "t1", None, REWIND_GIT_TIMEOUT)
            .await
            .unwrap();
        let p1 = daemon
            .ingest(
                PendingEvent::new(&key, EventKind::UserMessage, json!({"text": "turn 1"}), Source::Daemon)
                    .with_turn_id(Some("turn-1".into())),
            )
            .await
            .unwrap()
            .unwrap();
        daemon
            .store
            .bind_checkpoint_snapshot(uid, p1.seq, &snap.worktree_root, snap.head_oid.as_deref(), &snap.tree_oid)
            .unwrap();
        std::fs::write(repo.join("app.txt"), "edited-after-turn-1\n").unwrap();

        let mock_state = Arc::new(StdMutex::new(MockCodexState {
            thread_id: "thr-rb".into(),
            history_mode: "paginated".into(),
            status_type: "idle".into(),
            turns_desc: vec!["turn-1".into()],
            revert_error: Some((-32601, "Method not found".into())),
            foreign_revert_thread: false,
            duplicate_cursor: false,
            reverted_before: Vec::new(),
            started_prompts: Vec::new(),
        }));
        let sock = tmp.path().join("codex-rb.sock");
        let _srv = spawn_mock_codex_server(sock.clone(), Arc::clone(&mock_state)).await;
        let _link = crate::codex_host::attach_test_link(
            Arc::clone(&daemon),
            uid.to_string(),
            "thr-rb".into(),
            &sock,
        )
        .await;

        // 1. Definitive `-32601` refusal during `thread/revert` MUST auto-restore working tree!
        let res = daemon
            .execute_rewind(uid, "req-rb-1", p1.seq, RewindMode::CodeAndConversation, None, Some(0))
            .await;
        assert!(matches!(res, RewindResult::Failed { ref reason } if reason.contains("restored")));
        assert_eq!(
            std::fs::read_to_string(repo.join("app.txt")).unwrap(),
            "edited-after-turn-1\n",
            "working tree must be automatically rolled back to pre-revert state"
        );
        assert_eq!(daemon.store.rewind_epoch(uid).unwrap(), 0);
        assert_eq!(
            daemon
                .store
                .get_rewind_op_by_request(uid, "req-rb-1")
                .unwrap()
                .unwrap()
                .state,
            RewindOpState::RolledBack
        );

        // 2. Duplicate pagination cursor is rejected cleanly without infinite looping.
        {
            let mut st = mock_state.lock().unwrap();
            st.duplicate_cursor = true;
            st.turns_desc = vec!["turn-other-1".into(), "turn-other-2".into()];
        }
        let bad_cursor = daemon.preview_rewind(uid, p1.seq).await;
        assert!(matches!(
            bad_cursor,
            PreviewRewindResult::Refused { ref reason } if reason.contains("duplicate pagination cursor")
        ));
        {
            let mut st = mock_state.lock().unwrap();
            st.duplicate_cursor = false;
            st.turns_desc = vec!["turn-1".into()];
        }

        // 3. Second live session sharing the same git worktree disables code revert.
        let peer_uid = "01CODEXPEER000000000000002";
        let peer_row = make_session_row(
            peer_uid,
            &repo,
            AgentKind::Claude,
            Lifecycle::Live,
            Some("c-peer"),
            None,
        );
        daemon.store.begin_run(&peer_row, peer_uid, None, None).unwrap();
        let shared_preview = daemon.preview_rewind(uid, p1.seq).await;
        assert!(matches!(
            shared_preview,
            PreviewRewindResult::Ok { ref preview }
                if matches!(preview.code_revert, CodeRevertCapability::Unavailable { .. })
        ));
        let shared_exec = daemon
            .execute_rewind(uid, "req-shared", p1.seq, RewindMode::CodeAndConversation, None, Some(0))
            .await;
        assert!(matches!(
            shared_exec,
            RewindResult::Refused { ref reason } if reason.contains("shares this git worktree")
        ));
    }

    #[tokio::test]
    async fn two_stage_crash_recovery_handles_prepared_code_reverted_provider_rewound_and_codex_dispatched()
    {
        let tmp = TestDir::new("t");
        let repo = tmp.path().join("repo");
        let root = tmp.path().join("state");
        std::fs::create_dir_all(&repo).unwrap();
        std::fs::create_dir_all(&root).unwrap();
        init_git_repo(&repo);

        let daemon = test_daemon("rewind-recovery", &root);
        let now = "2026-11-30T00:05:00Z";

        // Session A: `Prepared` -> `Failed`.
        let uid_a = "01RECOVERA0000000000000001";
        let key_a = SessionKey::new(uid_a, uid_a);
        daemon
            .store
            .begin_run(
                &make_session_row(uid_a, &repo, AgentKind::Claude, Lifecycle::Exited, Some("ca"), None),
                uid_a,
                None,
                None,
            )
            .unwrap();
        daemon
            .store
            .append_event(&PendingEvent::new(&key_a, EventKind::UserMessage, json!({"text":"a"}), Source::Daemon))
            .unwrap();
        daemon
            .store
            .begin_rewind_op(
                "op-prep",
                uid_a,
                "req-prep",
                1,
                RewindMode::ConversationOnly,
                RewindFidelity::Exact,
                RewindCut::new(1, 1).unwrap(),
                Some(0),
                None,
                None,
                now,
            )
            .unwrap();

        // Session B: `ProviderRewound` -> `Committed` + cut-aware `session_facts` rebuilt!
        let uid_b = "01RECOVERB0000000000000002";
        let key_b = SessionKey::new(uid_b, uid_b);
        daemon
            .store
            .begin_run(
                &make_session_row(uid_b, &repo, AgentKind::Claude, Lifecycle::Exited, Some("cb"), None),
                uid_b,
                None,
                None,
            )
            .unwrap();
        daemon
            .ingest(PendingEvent::new(
                &key_b,
                EventKind::SessionStart,
                json!({"model": "claude-sonnet-4-6"}),
                Source::Sdk,
            ))
            .await
            .unwrap();
        let p_b = daemon
            .ingest(PendingEvent::new(
                &key_b,
                EventKind::UserMessage,
                json!({"text": "cut me"}),
                Source::Daemon,
            ))
            .await
            .unwrap()
            .unwrap();
        let m_b = daemon
            .ingest(PendingEvent::new(
                &key_b,
                EventKind::SessionStart,
                json!({"model": "claude-opus-4-6"}),
                Source::Sdk,
            ))
            .await
            .unwrap()
            .unwrap();
        daemon
            .store
            .begin_rewind_op(
                "op-prov",
                uid_b,
                "req-prov",
                p_b.seq,
                RewindMode::ConversationOnly,
                RewindFidelity::Exact,
                RewindCut::new(p_b.seq, m_b.seq).unwrap(),
                Some(0),
                None,
                None,
                now,
            )
            .unwrap();
        daemon
            .store
            .update_rewind_op_state("op-prov", RewindOpState::ProviderRewound, None, None, None, now)
            .unwrap();

        // Session C: `CodeReverted` (Claude, non-dispatched) -> auto rollback working tree + `RolledBack`.
        let repo_c = tmp.path().join("repo-c");
        std::fs::create_dir_all(&repo_c).unwrap();
        init_git_repo(&repo_c);
        std::fs::write(repo_c.join("app.txt"), "pre-revert-c\n").unwrap();
        let backup_c =
            checkpoints::capture_snapshot(&root, repo_c.to_str().unwrap(), "01RECOVERC0000000000000003", "bk", None, REWIND_GIT_TIMEOUT)
                .await
                .unwrap();
        // Simulate disk mutated to v1 before crash.
        std::fs::write(repo_c.join("app.txt"), "v1\n").unwrap();
        let uid_c = "01RECOVERC0000000000000003";
        let key_c = SessionKey::new(uid_c, uid_c);
        daemon
            .store
            .begin_run(
                &make_session_row(uid_c, &repo_c, AgentKind::Claude, Lifecycle::Exited, Some("cc"), None),
                uid_c,
                None,
                None,
            )
            .unwrap();
        daemon
            .store
            .append_event(&PendingEvent::new(&key_c, EventKind::UserMessage, json!({"text":"c"}), Source::Daemon))
            .unwrap();
        daemon
            .store
            .begin_rewind_op(
                "op-code-c",
                uid_c,
                "req-code-c",
                1,
                RewindMode::CodeAndConversation,
                RewindFidelity::Exact,
                RewindCut::new(1, 1).unwrap(),
                Some(0),
                Some(&backup_c.tree_oid),
                Some(&backup_c.worktree_root),
                now,
            )
            .unwrap();
        daemon
            .store
            .update_rewind_op_state(
                "op-code-c",
                RewindOpState::CodeReverted,
                Some(&backup_c.tree_oid),
                None,
                None,
                now,
            )
            .unwrap();

        // Session D: Codex `CodeReverted` with `codex_revert_dispatched: true` -> skipped by
        // pre_attach, then confirmed `Applied` by post_attach!
        let repo_d = tmp.path().join("repo-d");
        std::fs::create_dir_all(&repo_d).unwrap();
        init_git_repo(&repo_d);
        let uid_d = "01RECOVERD0000000000000004";
        let key_d = SessionKey::new(uid_d, uid_d);
        daemon
            .store
            .begin_run(
                &make_session_row(uid_d, &repo_d, AgentKind::Codex, Lifecycle::Live, None, Some("thr-d")),
                uid_d,
                None,
                None,
            )
            .unwrap();
        daemon
            .store
            .append_event(&PendingEvent::new(&key_d, EventKind::UserMessage, json!({"text":"d1"}), Source::Daemon))
            .unwrap();
        daemon
            .store
            .append_event(&PendingEvent::new(&key_d, EventKind::UserMessage, json!({"text":"d2"}), Source::Daemon))
            .unwrap();
        daemon
            .store
            .begin_rewind_op(
                "op-codex-d",
                uid_d,
                "req-codex-d",
                2,
                RewindMode::CodeAndConversation,
                RewindFidelity::Exact,
                RewindCut::new(2, 2).unwrap(),
                Some(0),
                Some(&backup_c.tree_oid),
                Some(&repo_d.to_string_lossy()),
                now,
            )
            .unwrap();
        let codex_state_json = serde_json::to_string(&PersistedProviderState::Codex {
            thread_id: "thr-d".into(),
            before_turn_id: "turn-2".into(),
            kept_turn_id: Some("turn-1".into()),
            codex_revert_dispatched: true,
        })
        .unwrap();
        daemon
            .store
            .update_rewind_op_state(
                "op-codex-d",
                RewindOpState::CodeReverted,
                Some(&backup_c.tree_oid),
                Some(&codex_state_json),
                None,
                now,
            )
            .unwrap();

        // Run Stage 1 pre-attach recovery.
        daemon.recover_rewinds_pre_attach(&root).await;

        assert_eq!(
            daemon.store.get_rewind_op("op-prep").unwrap().unwrap().state,
            RewindOpState::Failed
        );
        assert_eq!(
            daemon.store.get_rewind_op("op-prov").unwrap().unwrap().state,
            RewindOpState::Committed
        );
        let facts_b = daemon.store.session_facts(uid_b).unwrap();
        assert_eq!(
            facts_b.model.as_ref().map(|f| f.value.as_str()),
            Some("claude-sonnet-4-6"),
            "cut-aware session_facts must restore pre-cut model"
        );
        assert_eq!(
            daemon.store.get_rewind_op("op-code-c").unwrap().unwrap().state,
            RewindOpState::RolledBack
        );
        assert_eq!(
            std::fs::read_to_string(repo_c.join("app.txt")).unwrap(),
            "pre-revert-c\n",
            "pre-attach recovery must restore backup_tree_oid for interrupted CodeReverted"
        );
        // Codex dispatched op MUST still be CodeReverted after Stage 1.
        assert_eq!(
            daemon.store.get_rewind_op("op-codex-d").unwrap().unwrap().state,
            RewindOpState::CodeReverted
        );

        // Attach live mock Codex link where `turn-2` is gone and `turn-1` is at index 0 -> Applied!
        let mock_d = Arc::new(StdMutex::new(MockCodexState {
            thread_id: "thr-d".into(),
            history_mode: "paginated".into(),
            status_type: "idle".into(),
            turns_desc: vec!["turn-1".into()],
            revert_error: None,
            foreign_revert_thread: false,
            duplicate_cursor: false,
            reverted_before: Vec::new(),
            started_prompts: Vec::new(),
        }));
        let sock_d = tmp.path().join("codex-d.sock");
        let _srv_d = spawn_mock_codex_server(sock_d.clone(), mock_d).await;
        let _link_d = crate::codex_host::attach_test_link(
            Arc::clone(&daemon),
            uid_d.to_string(),
            "thr-d".into(),
            &sock_d,
        )
        .await;

        // Run Stage 2 post-attach recovery.
        daemon.recover_rewinds_post_attach(&root).await;

        assert_eq!(
            daemon.store.get_rewind_op("op-codex-d").unwrap().unwrap().state,
            RewindOpState::Committed
        );
        assert_eq!(daemon.store.rewind_epoch(uid_d).unwrap(), 1);
    }

    #[tokio::test]
    async fn acp_preview_and_session_summary_distinguish_turn1_exact_vs_turn2_replay_seed() {
        let tmp = TestDir::new("t");
        let daemon = test_daemon("rewind-acp-summary", tmp.path());
        let uid = "01ACPSUMMARY00000000000001";
        let key = SessionKey::new(uid, uid);
        let row = make_session_row(
            uid,
            tmp.path(),
            AgentKind::Antigravity,
            Lifecycle::Live,
            Some("acp-s1"),
            None,
        );
        daemon
            .store
            .begin_run(
                &row,
                uid,
                Some(&dummy_start_json(AgentKind::Antigravity, tmp.path())),
                None,
            )
            .unwrap();

        let p1 = daemon
            .ingest(PendingEvent::new(
                &key,
                EventKind::UserMessage,
                json!({"text": "first prompt"}),
                Source::Daemon,
            ))
            .await
            .unwrap()
            .unwrap();

        // With 1 visible checkpoint: SessionSummary reports Exact, no note.
        let list1 = daemon.sessions().await.unwrap();
        let rw1 = list1
            .iter()
            .find(|s| s.session_uid == uid)
            .unwrap()
            .rewind
            .as_ref()
            .unwrap();
        assert!(rw1.available);
        assert_eq!(rw1.fidelity, RewindFidelity::Exact);
        assert_eq!(rw1.fidelity_note, None);

        // Add Turn 2: SessionSummary reports ReplaySeed + honest REPLAY_SEED_NOTE.
        let p2 = daemon
            .ingest(PendingEvent::new(
                &key,
                EventKind::UserMessage,
                json!({"text": "second prompt"}),
                Source::Daemon,
            ))
            .await
            .unwrap()
            .unwrap();
        let list2 = daemon.sessions().await.unwrap();
        let rw2 = list2
            .iter()
            .find(|s| s.session_uid == uid)
            .unwrap()
            .rewind
            .as_ref()
            .unwrap();
        assert!(rw2.available);
        assert_eq!(rw2.fidelity, RewindFidelity::ReplaySeed);
        assert_eq!(
            rw2.fidelity_note.as_deref(),
            Some(RewindFidelity::REPLAY_SEED_NOTE)
        );

        // Per-prompt PreviewRewind: Turn 1 is Exact, Turn 2 is ReplaySeed with honest note.
        match daemon.preview_rewind(uid, p1.seq).await {
            PreviewRewindResult::Ok { preview } => {
                assert_eq!(preview.fidelity, RewindFidelity::Exact);
                assert_eq!(preview.fidelity_note, None);
            }
            other => panic!("expected Ok for Turn 1, got {other:?}"),
        }
        match daemon.preview_rewind(uid, p2.seq).await {
            PreviewRewindResult::Ok { preview } => {
                assert_eq!(preview.fidelity, RewindFidelity::ReplaySeed);
                assert_eq!(
                    preview.fidelity_note.as_deref(),
                    Some(RewindFidelity::REPLAY_SEED_NOTE)
                );
            }
            other => panic!("expected Ok for Turn 2, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn codex_post_attach_recovery_unapplied_auto_rolls_back_working_tree() {
        let tmp = TestDir::new("codex-unapplied");
        let repo = tmp.path().join("repo");
        let root = tmp.path().join("state");
        std::fs::create_dir_all(&repo).unwrap();
        std::fs::create_dir_all(&root).unwrap();
        init_git_repo(&repo);

        let uid = "01CODEXUNAPPLIED0000000001";
        let key = SessionKey::new(uid, uid);
        std::fs::write(repo.join("app.txt"), "before-crash-edit\n").unwrap();
        let backup =
            checkpoints::capture_snapshot(&root, repo.to_str().unwrap(), uid, "bk", None, REWIND_GIT_TIMEOUT)
                .await
                .unwrap();
        // Simulate working tree reverted to v1 before crash.
        std::fs::write(repo.join("app.txt"), "v1\n").unwrap();

        let daemon = test_daemon("rewind-codex-unapplied", &root);
        let now = "2026-11-30T00:06:00Z";
        daemon
            .store
            .begin_run(
                &make_session_row(uid, &repo, AgentKind::Codex, Lifecycle::Live, None, Some("thr-u")),
                uid,
                None,
                None,
            )
            .unwrap();
        daemon
            .store
            .append_event(&PendingEvent::new(
                &key,
                EventKind::UserMessage,
                json!({"text": "t1"}),
                Source::Daemon,
            ))
            .unwrap();
        daemon
            .store
            .begin_rewind_op(
                "op-unapplied",
                uid,
                "req-unapplied",
                1,
                RewindMode::CodeAndConversation,
                RewindFidelity::Exact,
                RewindCut::new(1, 1).unwrap(),
                Some(0),
                Some(&backup.tree_oid),
                Some(&backup.worktree_root),
                now,
            )
            .unwrap();
        let pstate = serde_json::to_string(&PersistedProviderState::Codex {
            thread_id: "thr-u".into(),
            before_turn_id: "turn-1".into(),
            kept_turn_id: None,
            codex_revert_dispatched: true,
        })
        .unwrap();
        daemon
            .store
            .update_rewind_op_state(
                "op-unapplied",
                RewindOpState::CodeReverted,
                Some(&backup.tree_oid),
                Some(&pstate),
                None,
                now,
            )
            .unwrap();

        // Live mock Codex still reports `turn-1` present -> Unapplied!
        let mock = Arc::new(StdMutex::new(MockCodexState {
            thread_id: "thr-u".into(),
            history_mode: "paginated".into(),
            status_type: "idle".into(),
            turns_desc: vec!["turn-1".into()],
            revert_error: None,
            foreign_revert_thread: false,
            duplicate_cursor: false,
            reverted_before: Vec::new(),
            started_prompts: Vec::new(),
        }));
        let sock = tmp.path().join("codex-u.sock");
        let _srv = spawn_mock_codex_server(sock.clone(), mock).await;
        let _link = crate::codex_host::attach_test_link(
            Arc::clone(&daemon),
            uid.to_string(),
            "thr-u".into(),
            &sock,
        )
        .await;

        daemon.recover_rewinds_post_attach(&root).await;

        assert_eq!(
            daemon.store.get_rewind_op("op-unapplied").unwrap().unwrap().state,
            RewindOpState::RolledBack
        );
        assert_eq!(
            std::fs::read_to_string(repo.join("app.txt")).unwrap(),
            "before-crash-edit\n",
            "Unapplied Codex revert must auto-restore the pre-revert backup"
        );
        assert_eq!(daemon.store.rewind_epoch(uid).unwrap(), 0);
    }

    #[tokio::test]
    async fn begin_rewind_relaunch_admits_stopped_hosted_run_and_retire_pending_closes_pre_cut_cards()
    {
        let tmp = TestDir::new("rewind-relaunch-stopped");
        let daemon = test_daemon("rewind-stopped-relaunch", tmp.path());
        let uid = "01CLAUDESTOPPED00000000001";
        let key = SessionKey::new(uid, uid);
        let row = make_session_row(
            uid,
            tmp.path(),
            AgentKind::Claude,
            Lifecycle::Exited,
            None, // Even with claude_session_id == None, rewind relaunch must work!
            None,
        );
        let start_json = dummy_start_json(AgentKind::Claude, tmp.path());
        daemon
            .store
            .begin_run(&row, uid, Some(&start_json), None)
            .unwrap();
        // Record a `"Stopped"` SessionEnd — standard `begin_claude_relaunch` rejects this!
        daemon
            .store
            .append_event(&PendingEvent::new(
                &key,
                EventKind::SessionEnd,
                json!({"reason": "Stopped"}),
                Source::Daemon,
            ))
            .unwrap();
        assert!(
            !daemon
                .store
                .begin_claude_relaunch(uid, &start_json, None)
                .unwrap(),
            "legacy begin_claude_relaunch refuses Stopped runs without claude_session_id"
        );
        assert!(
            daemon
                .store
                .begin_rewind_relaunch(uid, &start_json, None)
                .unwrap(),
            "begin_rewind_relaunch MUST admit Stopped hosted runs for rewind"
        );
        assert_eq!(
            daemon.store.get_session(uid).unwrap().unwrap().lifecycle,
            Lifecycle::Starting
        );

        // Verify retire_pending_for_rewind clears persisted pending approvals and files closure
        // ONLY for cards whose ApprovalRequest predates target prompt_seq.
        let req_pre = daemon
            .ingest(
                PendingEvent::new(
                    &key,
                    EventKind::ApprovalRequest,
                    json!({"request_id": "card-pre"}),
                    Source::Daemon,
                )
                .with_source_event_id("perm:card-pre"),
            )
            .await
            .unwrap()
            .unwrap();
        let prompt = daemon
            .ingest(PendingEvent::new(
                &key,
                EventKind::UserMessage,
                json!({"text": "target prompt"}),
                Source::Daemon,
            ))
            .await
            .unwrap()
            .unwrap();
        let _req_in_cut = daemon
            .ingest(
                PendingEvent::new(
                    &key,
                    EventKind::ApprovalRequest,
                    json!({"request_id": "card-cut"}),
                    Source::Daemon,
                )
                .with_source_event_id("perm:card-cut"),
            )
            .await
            .unwrap()
            .unwrap();
        assert!(req_pre.seq < prompt.seq);
        daemon
            .store
            .write()
            .execute(
                "INSERT INTO pending_approvals(session_uid, session_id, request_id, card, generation, created_ms)
                 VALUES (?1, ?1, 'card-pre', '{}', 1, 1000),
                        (?1, ?1, 'card-cut', '{}', 1, 2000)",
                rusqlite::params![uid],
            )
            .unwrap();

        daemon
            .retire_pending_for_rewind(uid, prompt.seq, "op-retire-1", &[])
            .await;

        assert!(daemon.store.list_pending_approvals().unwrap().is_empty());
        assert!(
            daemon
                .store
                .filed_event(uid, &Source::Daemon, "resolved:card-pre")
                .unwrap()
                .is_some(),
            "pre-cut open card must receive a closing ApprovalResolved event"
        );
        assert!(
            daemon
                .store
                .filed_event(uid, &Source::Daemon, "resolved:card-cut")
                .unwrap()
                .is_none(),
            "in-cut open card must be dropped silently without filing a stray post-cut ApprovalResolved"
        );
    }

    #[tokio::test]
    async fn round1_regressions_notices_failed_undo_tail_seed_facts_security_and_codex_closure() {
        let tmp = TestDir::new("round1-reg");
        let repo = tmp.path().join("repo");
        let root = tmp.path().join("state");
        std::fs::create_dir_all(&repo).unwrap();
        std::fs::create_dir_all(&root).unwrap();
        init_git_repo(&repo);
        let daemon = test_daemon("rewind-round1-reg", &root);

        // 1. JSONL containment rejects outside transcript_path, and parentUuid starting with `-`
        //    or `.` is refused (blocks CLI flag injection into `--resume-session-at`).
        let claude_home = tmp.path().join("claude_home");
        let proj_dir = claude_home.join("projects").join("-tmp-repo");
        std::fs::create_dir_all(&proj_dir).unwrap();
        let outside = tmp.path().join("outside.jsonl");
        std::fs::write(
            &outside,
            format!(
                "{}\n",
                json!({"type":"user","uuid":"u-out","parentUuid":"a0","message":{"role":"user","content":"x"}})
            ),
        )
        .unwrap();
        assert_eq!(
            resolve_claude_prompt_parent_in_homes(
                Some(&outside),
                None,
                "u-out",
                std::slice::from_ref(&claude_home),
            ),
            None,
            "transcript_path outside trusted config_dirs/projects must be refused"
        );
        let evil_jsonl = proj_dir.join("sess-evil.jsonl");
        std::fs::write(
            &evil_jsonl,
            format!(
                "{}\n{}\n",
                json!({"type":"user","uuid":"u-flag","parentUuid":"--dangerously-skip-permissions","message":{"role":"user","content":"x"}}),
                json!({"type":"user","uuid":"u-dot","parentUuid":".hidden","message":{"role":"user","content":"y"}}),
            ),
        )
        .unwrap();
        assert_eq!(read_claude_prompt_parent_in_file(&evil_jsonl, "u-flag"), None);
        assert_eq!(read_claude_prompt_parent_in_file(&evil_jsonl, "u-dot"), None);

        // 2. Claude Turn #1 with a preceding SessionStart hook (non-null parentUuid in JSONL)
        //    must ALWAYS resolve to ClaudeRewindPlan::Fresh when it is the first visible prompt.
        let hook_jsonl = proj_dir.join("sess-hook.jsonl");
        std::fs::write(
            &hook_jsonl,
            format!(
                "{}\n{}\n",
                json!({"type":"system","uuid":"sys-hook-1","parentUuid":null}),
                json!({"type":"user","uuid":"u-turn1","parentUuid":"sys-hook-1","message":{"role":"user","content":"first"}}),
            ),
        )
        .unwrap();
        let uid_h = "01CLAUDEHOOK00000000000001";
        let key_h = SessionKey::new(uid_h, uid_h);
        let mut row_h = make_session_row(
            uid_h,
            &repo,
            AgentKind::Claude,
            Lifecycle::Live,
            Some("sess-hook"),
            None,
        );
        row_h.transcript_path = Some(hook_jsonl.to_string_lossy().into_owned());
        daemon.store.begin_run(&row_h, uid_h, None, None).unwrap();
        let p_h = daemon
            .ingest(PendingEvent::new(
                &key_h,
                EventKind::UserMessage,
                json!({"text": "first"}),
                Source::Daemon,
            ))
            .await
            .unwrap()
            .unwrap();
        let cp_h = daemon
            .store
            .get_prompt_checkpoint(uid_h, p_h.seq)
            .unwrap()
            .unwrap();
        assert_eq!(
            daemon
                .resolve_claude_rewind_plan(&row_h, &cp_h, true)
                .await
                .unwrap(),
            ClaudeRewindPlan::Fresh,
            "Turn #1 with preceding hook entry must resolve to Fresh"
        );

        // 3. `visible_conversation_events_before` returns the NEWEST turns on a >400-event session
        //    and `session_facts_before` excludes post-cut model/effort changes.
        let uid_long = "01LONGSESS0000000000000001";
        let key_long = SessionKey::new(uid_long, uid_long);
        let row_long = make_session_row(
            uid_long,
            &repo,
            AgentKind::Antigravity,
            Lifecycle::Live,
            Some("acp-long"),
            None,
        );
        daemon
            .store
            .begin_run(&row_long, uid_long, None, None)
            .unwrap();
        daemon
            .ingest(PendingEvent::new(
                &key_long,
                EventKind::SessionStart,
                json!({"model": "gemini-2.5-pro"}),
                Source::Acp,
            ))
            .await
            .unwrap();
        for i in 0..450 {
            daemon
                .store
                .append_event(&PendingEvent::new(
                    &key_long,
                    EventKind::ToolResult,
                    json!({"i": i}),
                    Source::Acp,
                ))
                .unwrap();
        }
        daemon
            .store
            .append_event(&PendingEvent::new(
                &key_long,
                EventKind::UserMessage,
                json!({"text": "recent pre-cut user turn"}),
                Source::Daemon,
            ))
            .unwrap();
        daemon
            .store
            .append_event(&PendingEvent::new(
                &key_long,
                EventKind::AgentMessage,
                json!({"text": "recent pre-cut assistant turn"}),
                Source::Acp,
            ))
            .unwrap();
        let target_p = daemon
            .store
            .append_event(&PendingEvent::new(
                &key_long,
                EventKind::UserMessage,
                json!({"text": "target prompt to cut"}),
                Source::Daemon,
            ))
            .unwrap()
            .unwrap();
        daemon
            .store
            .append_event(&PendingEvent::new(
                &key_long,
                EventKind::SessionStart,
                json!({"model": "post-cut-model"}),
                Source::Acp,
            ))
            .unwrap();

        let tail = daemon
            .db
            .visible_conversation_events_before(uid_long.to_string(), target_p.seq, MAX_REPLAY_SEED_EVENTS)
            .await
            .unwrap();
        let seed = build_acp_replay_seed(&tail, target_p.seq);
        assert!(seed.contains("recent pre-cut user turn"));
        assert!(seed.contains("recent pre-cut assistant turn"));
        assert!(!seed.contains("target prompt to cut"));

        let pre_facts = daemon
            .db
            .session_facts_before(uid_long.to_string(), target_p.seq)
            .await
            .unwrap();
        assert_eq!(
            pre_facts.model.as_ref().map(|f| f.value.as_str()),
            Some("gemini-2.5-pro")
        );

        // 4. UndoCodeRevert succeeds on a `Failed` op with preserved backup_tree_oid, emits
        //    `"notification_type": notice::CODE_REVERT_UNDONE`, and `Lifecycle::Unknown` is busy.
        let repo_u = tmp.path().join("repo-u");
        std::fs::create_dir_all(&repo_u).unwrap();
        init_git_repo(&repo_u);
        std::fs::write(repo_u.join("app.txt"), "precious-uncommitted\n").unwrap();
        let uid_u = "01FAILEDUNDO00000000000001";
        let key_u = SessionKey::new(uid_u, uid_u);
        let backup_u = checkpoints::capture_snapshot(
            &root,
            repo_u.to_str().unwrap(),
            uid_u,
            "bk-fail",
            None,
            REWIND_GIT_TIMEOUT,
        )
        .await
        .unwrap();
        std::fs::write(repo_u.join("app.txt"), "reverted-v1\n").unwrap();
        let mut row_u = make_session_row(
            uid_u,
            &repo_u,
            AgentKind::Codex,
            Lifecycle::Unknown,
            None,
            Some("thr-u-fail"),
        );
        daemon.store.begin_run(&row_u, uid_u, None, None).unwrap();
        assert!(
            daemon.is_session_busy_for_code_undo(&row_u).await,
            "Lifecycle::Unknown must be treated as busy for UndoCodeRevert"
        );
        row_u.lifecycle = Lifecycle::Exited;
        daemon
            .store
            .set_lifecycle(uid_u, Lifecycle::Exited)
            .unwrap();
        daemon
            .store
            .append_event(&PendingEvent::new(
                &key_u,
                EventKind::UserMessage,
                json!({"text": "p1"}),
                Source::Daemon,
            ))
            .unwrap();
        let now = "2026-11-30T01:00:00Z";
        daemon
            .store
            .begin_rewind_op(
                "op-failed-bk",
                uid_u,
                "req-failed-bk",
                1,
                RewindMode::CodeAndConversation,
                RewindFidelity::Exact,
                RewindCut::new(1, 1).unwrap(),
                Some(0),
                Some(&backup_u.tree_oid),
                Some(&backup_u.worktree_root),
                now,
            )
            .unwrap();
        daemon
            .store
            .update_rewind_op_state(
                "op-failed-bk",
                RewindOpState::CodeReverted,
                Some(&backup_u.tree_oid),
                None,
                None,
                now,
            )
            .unwrap();
        daemon
            .store
            .update_rewind_op_state(
                "op-failed-bk",
                RewindOpState::Failed,
                None,
                None,
                Some("provider ambiguous"),
                now,
            )
            .unwrap();
        // Summary must advertise the Failed op's preserved backup for 1-click recovery!
        let summaries = daemon.sessions().await.unwrap();
        let sum_u = summaries.iter().find(|s| s.session_uid == uid_u).unwrap();
        assert_eq!(
            sum_u
                .rewind
                .as_ref()
                .and_then(|r| r.undo_code_revert.as_ref())
                .map(|u| u.op_id.as_str()),
            Some("op-failed-bk")
        );
        let undone = daemon
            .undo_code_revert(uid_u, "req-undo-failed", "op-failed-bk")
            .await;
        assert!(matches!(
            undone,
            UndoCodeRevertResult::Applied {
                restored_files: 1,
                ..
            }
        ));
        assert_eq!(
            std::fs::read_to_string(repo_u.join("app.txt")).unwrap(),
            "precious-uncommitted\n"
        );
        let (undo_seq, _) = daemon
            .store
            .filed_event(uid_u, &Source::Daemon, "undo-code-revert:op-failed-bk")
            .unwrap()
            .expect("undo notice must be filed");
        let undo_ev = daemon
            .store
            .events_after(uid_u, undo_seq - 1, 1)
            .unwrap()
            .into_iter()
            .next()
            .unwrap();
        assert_eq!(
            undo_ev.payload["notification_type"],
            json!(notice::CODE_REVERT_UNDONE),
            "Notification payload must use canonical `notification_type` key"
        );

        // 5. Codex pre-cut pending card closure uses canonical CodexResolutionPayload, AND
        //    finalize_provider_rewound_op emits `"notification_type": notice::REWOUND`.
        let uid_cx = "01CODEXCARD000000000000001";
        let key_cx = SessionKey::new(uid_cx, uid_cx);
        daemon
            .store
            .begin_run(
                &make_session_row(
                    uid_cx,
                    &repo,
                    AgentKind::Codex,
                    Lifecycle::Exited,
                    None,
                    Some("thr-cx"),
                ),
                uid_cx,
                None,
                None,
            )
            .unwrap();
        let _card_ev = daemon
            .ingest(
                PendingEvent::new(
                    &key_cx,
                    EventKind::ApprovalRequest,
                    json!({"request_id": "cx-card-1"}),
                    Source::Daemon,
                )
                .with_source_event_id("perm:cx-card-1"),
            )
            .await
            .unwrap()
            .unwrap();
        let prompt_cx = daemon
            .ingest(PendingEvent::new(
                &key_cx,
                EventKind::UserMessage,
                json!({"text": "turn after card"}),
                Source::Daemon,
            ))
            .await
            .unwrap()
            .unwrap();
        daemon
            .store
            .write()
            .execute(
                "INSERT INTO codex_pending_approvals(
                     session_uid, session_id, request_id, card, generation, created_ms,
                     thread_id, turn_id, item_id, family
                 ) VALUES (?1, ?1, 'cx-card-1', '{}', 1, 1000, 'thr-cx', 'turn-0', 'item-1', 'commandExecution')",
                rusqlite::params![uid_cx],
            )
            .unwrap();
        daemon
            .store
            .begin_rewind_op(
                "op-cx-notice",
                uid_cx,
                "req-cx-notice",
                prompt_cx.seq,
                RewindMode::ConversationOnly,
                RewindFidelity::Exact,
                RewindCut::new(prompt_cx.seq, prompt_cx.seq).unwrap(),
                Some(0),
                None,
                None,
                now,
            )
            .unwrap();
        daemon
            .store
            .update_rewind_op_state(
                "op-cx-notice",
                RewindOpState::ProviderRewound,
                None,
                None,
                None,
                now,
            )
            .unwrap();
        daemon
            .finalize_provider_rewound_op("op-cx-notice", &[("swallowed-1".into(), false)])
            .await
            .unwrap();
        let (cx_seq, _) = daemon
            .store
            .filed_event(uid_cx, &Source::Daemon, "resolved:cx-card-1")
            .unwrap()
            .expect("Codex pre-cut card must be closed");
        let cx_ev = daemon
            .store
            .events_after(uid_cx, cx_seq - 1, 1)
            .unwrap()
            .into_iter()
            .next()
            .unwrap();
        let parsed_cx: protocol::ws::CodexResolutionPayload =
            serde_json::from_value(cx_ev.payload.clone())
                .expect("Codex rewind closure must parse as CodexResolutionPayload");
        assert_eq!(parsed_cx.request_id, "cx-card-1");
        assert_eq!(
            parsed_cx.resolution,
            protocol::ws::CodexResolution::Cleared {
                cause: protocol::ws::ClearCause::TurnAborted,
            }
        );
        assert!(
            daemon
                .store
                .filed_event(
                    uid_cx,
                    &Source::Daemon,
                    "rewind-resolved:op-cx-notice:swallowed-1",
                )
                .unwrap()
                .is_some(),
            "extra_pre_cut card must receive a visible post-cut closure"
        );
        let (rw_seq, _) = daemon
            .store
            .filed_event(uid_cx, &Source::Daemon, "rewound:op-cx-notice")
            .unwrap()
            .expect("rewound notice must be filed");
        let rw_ev = daemon
            .store
            .events_after(uid_cx, rw_seq - 1, 1)
            .unwrap()
            .into_iter()
            .next()
            .unwrap();
        assert_eq!(
            rw_ev.payload["notification_type"],
            json!(notice::REWOUND),
            "Rewound Notification payload must use canonical `notification_type` key"
        );
    }

    #[tokio::test]
    async fn round2_hung_starting_host_deferred_then_stopped_and_rolled_back_on_recovery() {
        let tmp = TestDir::new("round2-hung-starting");
        let repo = tmp.path().join("repo");
        let root = tmp.path().join("state");
        std::fs::create_dir_all(&repo).unwrap();
        std::fs::create_dir_all(&root).unwrap();
        init_git_repo(&repo);

        // Capture a pre-revert backup of modified working tree, then simulate reverted disk state.
        std::fs::write(repo.join("app.txt"), "precious-before-hung-rewind\n").unwrap();
        let uid = "01HUNGSTART000000000000001";
        let key = SessionKey::new(uid, uid);
        let backup = checkpoints::capture_snapshot(
            &root,
            repo.to_str().unwrap(),
            uid,
            "bk-hung",
            None,
            REWIND_GIT_TIMEOUT,
        )
        .await
        .unwrap();
        std::fs::write(repo.join("app.txt"), "v1\n").unwrap();

        let daemon = test_daemon("rewind-hung-starting", &root);
        let prior_start = dummy_start_json(AgentKind::Claude, &repo);
        let row = make_session_row(
            uid,
            &repo,
            AgentKind::Claude,
            Lifecycle::Exited,
            Some("orig-sid"),
            None,
        );
        daemon
            .store
            .begin_run(&row, uid, Some(&prior_start), None)
            .unwrap();
        daemon
            .store
            .append_event(&PendingEvent::new(
                &key,
                EventKind::UserMessage,
                json!({"text": "p1"}),
                Source::Daemon,
            ))
            .unwrap();

        // Simulate `begin_rewind_relaunch` writing a new `rewind:<op_id>` start line and
        // transitioning the session to `Lifecycle::Starting`.
        let rewind_start_uuid = "rewind:op-hung-starting";
        let rewind_start = serde_json::to_string(&ToHost::Start {
            uuid: rewind_start_uuid.into(),
            options: StartOptions {
                agent: AgentKind::Claude,
                cwd: repo.to_string_lossy().into_owned(),
                claude_path: "/usr/bin/true".into(),
                permission_mode: None,
                trust: Trust::Trusted,
                resume: Some("orig-sid".into()),
                resume_session_at: Some("u-prev".into()),
                fork_session: true,
                model: None,
                effort: None,
                worktree: None,
                additional_directories: Vec::new(),
                mail: McpCommand {
                    command: "/usr/bin/true".into(),
                    args: Vec::new(),
                },
            },
            prompt: String::new(),
        })
        .unwrap();
        assert!(daemon
            .store
            .begin_rewind_relaunch(uid, &rewind_start, None)
            .unwrap());

        // Spawn a real detached sleeper process in its own session/process group so `stop_group`
        // can legitimately signal it without touching the test runner's process group!
        let mut cmd = tokio::process::Command::new("sleep");
        cmd.arg("30");
        // SAFETY: `setsid()` is async-signal-safe and isolates the child in its own process group.
        unsafe {
            cmd.pre_exec(|| {
                if libc::setsid() == -1 {
                    return Err(std::io::Error::last_os_error());
                }
                Ok(())
            });
        }
        let mut child = cmd.spawn().expect("spawn hung sleeper");
        let pid = child.id().expect("child pid") as i32;
        let host_id = protocol::proc_identity::ProcessIdentity {
            pid,
            birth: protocol::proc_identity::read_birth_identity(pid)
                .expect("read sleeper birth identity"),
        };
        // Reap the child in the background just like `start_session::reap` does in production.
        let reaper = tokio::spawn(async move {
            let _ = child.wait().await;
        });

        daemon
            .db
            .record_host(uid.to_string(), host_id, boot_identity())
            .await
            .unwrap();

        // Record the interrupted `CodeReverted` rewind op pointing at `rewind_start_uuid`.
        let now = "2026-11-30T02:00:00Z";
        daemon
            .store
            .begin_rewind_op(
                "op-hung-starting",
                uid,
                "req-hung-starting",
                1,
                RewindMode::CodeAndConversation,
                RewindFidelity::Exact,
                RewindCut::new(1, 1).unwrap(),
                Some(0),
                Some(&backup.tree_oid),
                Some(&backup.worktree_root),
                now,
            )
            .unwrap();
        let pstate = serde_json::to_string(&PersistedProviderState::Claude {
            launched_start_uuid: Some(rewind_start_uuid.into()),
            prior_start_json: Some(prior_start.clone()),
        })
        .unwrap();
        daemon
            .store
            .update_rewind_op_state(
                "op-hung-starting",
                RewindOpState::CodeReverted,
                Some(&backup.tree_oid),
                Some(&pstate),
                None,
                now,
            )
            .unwrap();

        // Public `claude_host::stop_run` MUST still refuse `Lifecycle::Starting`.
        assert!(matches!(
            claude_host::stop_run(&daemon, uid).await,
            StopRunResult::Refused { .. }
        ));

        // Stage 1 recovery MUST defer the op (never roll back code while Starting host is Alive!).
        daemon.recover_rewinds_pre_attach(&root).await;
        assert_eq!(
            daemon
                .store
                .get_rewind_op("op-hung-starting")
                .unwrap()
                .unwrap()
                .state,
            RewindOpState::CodeReverted,
            "Stage 1 must defer Starting+Alive host to Stage 2"
        );
        assert_eq!(
            std::fs::read_to_string(repo.join("app.txt")).unwrap(),
            "v1\n",
            "working tree must not be rolled back while Starting host is alive"
        );

        // Stage 2 recovery waits out the settle window, aborts the hung Starting host cleanly via
        // `stop_hosted_for_rewind(..., allow_starting = true)`, restores `prior_start`, and rolls
        // back the working tree!
        daemon.recover_rewinds_post_attach(&root).await;
        let _ = reaper.await;

        assert_eq!(liveness(&host_id), Liveness::Gone);
        assert_eq!(
            daemon.store.get_session(uid).unwrap().unwrap().lifecycle,
            Lifecycle::Exited,
            "hung Starting host must transition cleanly to Exited"
        );
        assert_eq!(
            daemon
                .store
                .get_rewind_op("op-hung-starting")
                .unwrap()
                .unwrap()
                .state,
            RewindOpState::RolledBack
        );
        assert_eq!(
            std::fs::read_to_string(repo.join("app.txt")).unwrap(),
            "precious-before-hung-rewind\n",
            "working tree must roll back cleanly after hung Starting host terminates"
        );
        assert_eq!(
            daemon.store.hosted_rewind_info(uid).unwrap().unwrap().start,
            prior_start,
            "prior run_hosts.start must be restored after aborted rewind launch"
        );
    }

    #[tokio::test]
    async fn round2_post_rewind_claude_relaunch_survives_transient_failure_and_restores_prior_start()
    {
        let tmp = TestDir::new("round2-relaunch");
        let daemon = test_daemon("rewind-relaunch-resilience", tmp.path());
        let uid = "01CLAUDERELAUNCH0000000001";
        let key = SessionKey::new(uid, uid);

        let initial_start = dummy_start_json(AgentKind::Claude, tmp.path());
        let row = make_session_row(
            uid,
            tmp.path(),
            AgentKind::Claude,
            Lifecycle::Exited,
            Some("orig-sid"),
            None,
        );
        daemon
            .store
            .begin_run(&row, uid, Some(&initial_start), None)
            .unwrap();
        let p1 = daemon
            .store
            .append_event(&PendingEvent::new(
                &key,
                EventKind::UserMessage,
                json!({"text": "turn 1"}),
                Source::Daemon,
            ))
            .unwrap()
            .unwrap();
        let p2 = daemon
            .store
            .append_event(&PendingEvent::new(
                &key,
                EventKind::UserMessage,
                json!({"text": "turn 2"}),
                Source::Daemon,
            ))
            .unwrap()
            .unwrap();

        // 1. Commit an empty-prompt Claude rewind: sets `run_hosts.start` to `rewind:op-1` (with
        //    fork options) and clears `sessions.claude_session_id = NULL`.
        let rewind1_start = serde_json::to_string(&ToHost::Start {
            uuid: "rewind:op-1".into(),
            options: StartOptions {
                agent: AgentKind::Claude,
                cwd: tmp.path().to_string_lossy().into_owned(),
                claude_path: "/usr/bin/true".into(),
                permission_mode: None,
                trust: Trust::Trusted,
                resume: Some("orig-sid".into()),
                resume_session_at: Some("u1-parent".into()),
                fork_session: true,
                model: None,
                effort: None,
                worktree: None,
                additional_directories: Vec::new(),
                mail: McpCommand {
                    command: "/usr/bin/true".into(),
                    args: Vec::new(),
                },
            },
            prompt: String::new(),
        })
        .unwrap();
        assert!(daemon
            .store
            .begin_rewind_relaunch(uid, &rewind1_start, None)
            .unwrap());
        let now = "2026-11-30T02:10:00Z";
        daemon
            .store
            .begin_rewind_op(
                "op-1",
                uid,
                "req-op-1",
                p2.seq,
                RewindMode::ConversationOnly,
                RewindFidelity::Exact,
                RewindCut::new(p2.seq, p2.seq).unwrap(),
                Some(0),
                None,
                None,
                now,
            )
            .unwrap();
        daemon
            .store
            .update_rewind_op_state("op-1", RewindOpState::ProviderRewound, None, None, None, now)
            .unwrap();
        daemon.store.commit_rewind_op_with_cut("op-1", now).unwrap();
        assert_eq!(
            daemon.store.get_session(uid).unwrap().unwrap().claude_session_id,
            None,
            "commit_rewind_op_with_cut must clear stale pre-rewind claude_session_id"
        );

        // Simulate idle rewound host exiting naturally (`PROCESS_ENDED`).
        daemon.store.set_lifecycle(uid, Lifecycle::Exited).unwrap();
        daemon
            .store
            .append_event(&PendingEvent::new(
                &key,
                EventKind::SessionEnd,
                json!({"reason": claude_host::PROCESS_ENDED}),
                Source::Daemon,
            ))
            .unwrap();
        assert!(daemon.store.claude_relaunch(uid).unwrap().is_some());

        // 2. Simulate first post-rewind user message calling `begin_claude_relaunch` (writing a
        //    non-`rewind:*` UUID while preserving the fork options), followed by a transient
        //    failure calling `undo_relaunch` before `system/init` arrives.
        let retry_send_start = serde_json::to_string(&ToHost::Start {
            uuid: "550e8400-e29b-41d4-a716-446655440000".into(),
            options: StartOptions {
                agent: AgentKind::Claude,
                cwd: tmp.path().to_string_lossy().into_owned(),
                claude_path: "/usr/bin/true".into(),
                permission_mode: None,
                trust: Trust::Trusted,
                resume: Some("orig-sid".into()),
                resume_session_at: Some("u1-parent".into()),
                fork_session: true,
                model: None,
                effort: None,
                worktree: None,
                additional_directories: Vec::new(),
                mail: McpCommand {
                    command: "/usr/bin/true".into(),
                    args: Vec::new(),
                },
            },
            prompt: "hello after rewind".into(),
        })
        .unwrap();
        assert!(daemon
            .store
            .begin_claude_relaunch(uid, &retry_send_start, None)
            .unwrap());
        assert!(daemon.store.undo_relaunch(uid, None, None).unwrap());

        // MUST still be relaunchable despite `claude_session_id == None` AND non-`rewind:*` UUID!
        let still_ok = daemon
            .store
            .claude_relaunch(uid)
            .unwrap()
            .expect("transient failure of first post-rewind relaunch must not brick the session");
        assert_eq!(still_ok.claude_session_id, None);
        assert_eq!(still_ok.start, retry_send_start);

        // 3. Simulate a failed second rewind launch (`begin_rewind_relaunch` with different fork
        //    options) rolling back via `undo_relaunch` + `restore_run_host_start`: prior
        //    committed rewind options MUST be preserved intact!
        let failed_second_start = serde_json::to_string(&ToHost::Start {
            uuid: "rewind:op-2-failed".into(),
            options: StartOptions {
                agent: AgentKind::Claude,
                cwd: tmp.path().to_string_lossy().into_owned(),
                claude_path: "/usr/bin/true".into(),
                permission_mode: None,
                trust: Trust::Trusted,
                resume: None,
                resume_session_at: None,
                fork_session: false,
                model: None,
                effort: None,
                worktree: None,
                additional_directories: Vec::new(),
                mail: McpCommand {
                    command: "/usr/bin/true".into(),
                    args: Vec::new(),
                },
            },
            prompt: String::new(),
        })
        .unwrap();
        assert!(daemon
            .store
            .begin_rewind_relaunch(uid, &failed_second_start, None)
            .unwrap());
        assert!(daemon.store.undo_relaunch(uid, None, None).unwrap());
        assert!(daemon
            .store
            .restore_run_host_start(uid, "rewind:op-2-failed", &retry_send_start)
            .unwrap());
        // Conditional CAS refuses to clobber when expected UUID no longer matches.
        assert!(!daemon
            .store
            .restore_run_host_start(uid, "rewind:op-2-failed", &initial_start)
            .unwrap());
        let preserved = daemon.store.claude_relaunch(uid).unwrap().unwrap();
        assert_eq!(
            preserved.start, retry_send_start,
            "failed second rewind must restore prior committed rewind's launch options"
        );
        let _ = p1;
    }
}

