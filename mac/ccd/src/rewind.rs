//! Conversation rewind and its two-stage startup crash recovery (protocol minor 77).
//!
//! A rewind moves only the agent's conversation and the timeline back to a prompt, then sends the
//! request's edited prompt as the next turn; no file on disk changes. It is refused while a
//! turn runs or a card is open on the session.
//!
//! Provider strategies:
//! - **Claude** (hosted): native fork via `--resume <source_sid> --resume-session-at <parent_uuid>
//!   --fork-session` (with `<local-command-caveat>` skipping and cross-fork JSONL lookup), or a
//!   fresh launch when the target is the run's first prompt (`parentUuid == null`).
//! - **Codex** (live): in-place rollback via `thread/read` + `thread/turns/list` (desc) +
//!   `thread/revert` on the attached Codex link, with deterministic post-crash verification.
//!
//! Every other agent is refused.
//!
//! Lock-order invariant: `session_control_gate(uid).write_owned()` -> `move_gate` ->
//! `publish_gate` -> `inner`. The control gate is released before the edited prompt is sent.

mod files;

use std::collections::{HashMap, HashSet};
use std::fs::OpenOptions;
use std::io::{BufRead, BufReader, Read};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, SystemTime};

use protocol::agent::AgentKind;
use protocol::event::{notice, EventKind, Lifecycle, PendingEvent, SessionKey, Source};
use protocol::proc_identity::{boot_is_over, liveness, Liveness};
use protocol::rewind::{is_seq_cut, RewindCut, RewindFiles, RewindResult};
use protocol::ws::{ComposeResult, SendTextResult, SettingResult, StopRunResult};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use tokio::sync::oneshot;
use tokio::time::Instant;

use crate::claude_host::{self, RelaunchRewindError, RewindLaunchSpec};
use crate::codex_host::{
    CodexRecoverOutcome, CodexRewindCmd, CodexRewindError, CodexRewindPlan, LinkCommand,
};
use crate::state::Daemon;
use crate::store::SessionRow;
use crate::store_rewind::{PromptCheckpointRow, RewindOpClaim, RewindOpRow, RewindOpState};

/// Maximum size of a single Claude JSONL transcript file inspected for `parentUuid` (64 MiB).
const MAX_JSONL_FILE_BYTES: u64 = 64 * 1024 * 1024;
/// Maximum bytes read for a single JSONL line before skipping safely (8 MiB).
const MAX_JSONL_LINE_BYTES: usize = 8 * 1024 * 1024;
/// Maximum `<local-command-caveat>` rows tracked per transcript file to bound memory.
const MAX_SKIPPED_PARENTS: usize = 1024;
/// Maximum directory entries inspected inside a single Claude project directory.
const MAX_SIBLING_DIR_ENTRIES: usize = 1024;
/// Maximum sibling `.jsonl` files scanned in a Claude project directory during cross-fork lookup.
const MAX_JSONL_SIBLING_FILES: usize = 64;
/// Maximum project subdirectories inspected under one Claude config directory.
const MAX_JSONL_PROJECT_DIRS: usize = 256;
/// Prefix identifying Claude Code's synthetic local-command caveat meta rows.
const LOCAL_COMMAND_CAVEAT_OPEN: &str = "<local-command-caveat>";

const REWIND_PROVIDER_TIMEOUT: Duration = Duration::from_secs(20);
const REWIND_STOP_WAIT: Duration = Duration::from_secs(12);
const CODEX_RECOVER_ATTACH_WAIT: Duration = Duration::from_secs(5);
/// Why a Codex message is not edited in a sandbox: its rewind would not come home whole.
const CODEX_AT_HOME: &str = "A Codex message is edited at home. Move this session home to edit it.";
fn edit_refusal(daemon: &Daemon, uid: &str, agent: &AgentKind) -> Option<&'static str> {
    match agent {
        AgentKind::Codex if daemon.sandbox.get().is_some() || daemon.remote_run(uid) => {
            Some(CODEX_AT_HOME)
        }
        AgentKind::Claude if daemon.remote_run(uid) => {
            Some("A Claude message is edited at home. Move this session home to edit it.")
        }
        _ => None,
    }
}
const HOSTED_RECOVER_SETTLE_WAIT: Duration = Duration::from_secs(5);
const STOP_POLL: Duration = Duration::from_millis(50);

/// The refusal for a rewind of a Claude run whose process is neither up nor stopped.
const CHANGING: &str =
    "Wait for this Claude session to finish starting or stopping before rewinding.";

/// The refusal for a rewind while the session is working or waiting on the person.
const BUSY: &str =
    "Wait for the current turn to finish and every open card to be answered before rewinding.";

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
        #[serde(default)]
        restored_files: u64,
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
            } => launched_start_uuid.as_deref(),
            Self::Codex { .. } => None,
        }
    }

    fn prior_start_json(&self) -> Option<&str> {
        match self {
            Self::Claude {
                prior_start_json, ..
            } => prior_start_json.as_deref(),
            Self::Codex { .. } => None,
        }
    }
}

// ---------------------------------------------------------------------------
// Claude JSONL `parentUuid` resolver (with security bounds)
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
    let mut skipped_parents: HashMap<String, Option<String>> = HashMap::new();

    while let Ok(Some(maybe_line)) = read_bounded_line(&mut reader, &mut raw_buf) {
        let Some(line) = maybe_line else {
            continue;
        };
        let Ok(Value::Object(obj)) = serde_json::from_str::<Value>(&line) else {
            continue;
        };
        let kind = obj.get("type").and_then(Value::as_str);
        if kind == Some("assistant") {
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
        let parent = match parent {
            Some(id) => skipped_parents.get(&id).cloned().unwrap_or(Some(id)),
            None => None,
        };
        if kind == Some("user") && !is_local_command_caveat_row(&obj) {
            if uuid == prompt_uuid {
                return parent
                    .as_deref()
                    .is_none_or(is_safe_claude_id)
                    .then_some(parent);
            }
        } else {
            if skipped_parents.len() >= MAX_SKIPPED_PARENTS {
                return None;
            }
            skipped_parents.insert(uuid.to_string(), parent);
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
    let root = daemon
        .relaunch_from
        .get()
        .map(|(root, _)| root.clone())
        .unwrap_or_else(protocol::root_dir);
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
// Daemon rewind methods
// ---------------------------------------------------------------------------

impl Daemon {
    /// Send a rewind's edited message as the run's next turn, under the request id `rewind-prompt:<op_id>`: a second
    /// send of it, live or after a restart, is the same request and is answered as the first, never sent again.
    async fn send_edited_prompt(
        self: &Arc<Self>,
        agent: &AgentKind,
        uid: &str,
        op_id: &str,
        edited_prompt: String,
    ) -> bool {
        let prompt_req_id = format!("rewind-prompt:{op_id}");
        if *agent == AgentKind::Codex {
            if !self.codex_mode_set(uid).await {
                crate::log_error!(
                    "{uid}: Codex was not set to the session's mode, so the rewind's edited message was not sent"
                );
                return false;
            }
            let hash = protocol::hash::compose_hash(uid, &edited_prompt);
            let res = self
                .compose(uid, &prompt_req_id, edited_prompt, &hash, 0, &[])
                .await;
            matches!(
                res,
                ComposeResult::Started { .. } | ComposeResult::Steered { .. }
            )
        } else {
            let hash = protocol::hash::send_text_hash_with(uid, &edited_prompt, true, &[]);
            let res = self
                .send_text(
                    uid,
                    edited_prompt,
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
    }

    /// The live Codex run `uid`'s thread set to the mode the session goes on in ([`crate::moves::mode_from`]) before
    /// a rewind's edited turn: a revert leaves the thread's settings as they were, the mode the rewind's cut took away
    /// included. Whether Codex took it; a run with no mode filed has none to set.
    async fn codex_mode_set(&self, uid: &str) -> bool {
        let Some((mode, _)) = crate::moves::mode_from(self, uid, &AgentKind::Codex).await else {
            return true;
        };
        let Some(commands) = self.codex_commands(uid).await else {
            return false;
        };
        let (reply, told) = oneshot::channel();
        commands.send(LinkCommand::Mode { mode, reply }).is_ok()
            && matches!(told.await, Ok(SettingResult::Applied { .. }))
    }

    /// **Resume the stopped run `uid`, which only its own agent can rewind**, on its session with no prompt. Under the run's move gate, so a message that comes meanwhile waits and then goes to it, and a run a
    /// message resumed first is left as it is. The caller holds the run's control gate.
    async fn resume_for_rewind(self: &Arc<Self>, uid: &str) -> Result<(), String> {
        let gate = self.move_gate(uid).await;
        let _moving = gate.lock().await;
        let row = self.db.get_session(uid.to_string()).await;
        if !matches!(&row, Ok(Some(row)) if row.lifecycle == Lifecycle::Exited) {
            return Ok(());
        }
        if !matches!(self.db.mail_resumes(uid.to_string()).await, Ok(true)) {
            return Err(CHANGING.into());
        }
        if matches!(&row, Ok(Some(row)) if row.agent == AgentKind::Codex) {
            let deadline = Instant::now() + claude_host::RELAUNCH_WAIT;
            return if crate::codex_host::relaunch(self, uid, None, deadline)
                .await
                .is_ok()
                && self.wait_for_codex_link(uid, deadline).await.is_some()
            {
                Ok(())
            } else {
                Err(crate::codex_refusals::RELAUNCH_FAILED.into())
            };
        }
        let request_id = format!(
            "rewind-resume-{}",
            protocol::uid::new().map_err(|err| err.to_string())?
        );
        match claude_host::resume_without_prompt(self, uid, request_id).await {
            SendTextResult::Sent { .. } => Ok(()),
            SendTextResult::Refused { reason } => Err(reason),
            _ => Err(CHANGING.into()),
        }
    }

    pub async fn preview_rewind(
        self: &Arc<Self>,
        session_ref: &str,
        prompt_seq: u64,
        epoch: u64,
    ) -> RewindResult {
        match self.preview_prompt(session_ref, prompt_seq, epoch).await {
            Ok(files) => RewindResult::Preview { files },
            Err(reason) => RewindResult::Refused { reason },
        }
    }

    async fn preview_prompt(
        self: &Arc<Self>,
        session_ref: &str,
        seq: u64,
        epoch: u64,
    ) -> Result<RewindFiles, String> {
        let row = self.resolve(session_ref).await.map_err(|e| e.to_string())?;
        if let Some(why) = edit_refusal(self, &row.session_uid, &row.agent) {
            return Err(why.into());
        }
        let uid = row.session_uid;
        let _guard = self.session_control_gate(&uid).await.read_owned().await;
        let row = self.resolve(&uid).await.map_err(|e| e.to_string())?;
        if !self
            .rewind_available(
                &row,
                self.db
                    .archived_runs()
                    .await
                    .map_err(|e| e.to_string())?
                    .contains(&uid),
                self.db
                    .hosted_rewind_info(uid.clone())
                    .await
                    .map_err(|e| e.to_string())?
                    .is_some(),
            )
            .await
        {
            return Err("This session cannot be rewound now.".into());
        }
        if self
            .db
            .rewind_epoch(uid.clone())
            .await
            .map_err(|e| e.to_string())?
            != epoch
        {
            return Err("The session was rewound on another device.".into());
        }
        if !self
            .db
            .editable_prompts(Some(uid.clone()))
            .await
            .map_err(|e| e.to_string())?
            .get(&uid)
            .is_some_and(|seqs| seqs.contains(&seq))
        {
            return Err("This message cannot be edited.".into());
        }
        if row.agent == AgentKind::Codex {
            return Ok(RewindFiles::default());
        }
        let cp = self
            .db
            .get_prompt_checkpoint(uid.clone(), seq)
            .await
            .map_err(|e| e.to_string())?
            .ok_or("This message cannot be edited.")?;
        let info = self
            .db
            .hosted_rewind_info(uid.clone())
            .await
            .map_err(|e| e.to_string())?
            .ok_or("Claude is disconnected.")?;
        if !matches!(serde_json::from_str::<protocol::host::ToHost>(&info.start), Ok(protocol::host::ToHost::Start { options, .. }) if options.enable_file_checkpointing)
        {
            return Ok(RewindFiles::default());
        }
        let Some(anchor) = cp.claude_user_uuid.or(cp.request_uuid) else {
            return Ok(RewindFiles::default());
        };
        if row.lifecycle == Lifecycle::Exited {
            self.resume_for_rewind(&uid).await?;
            let row = self.resolve(&uid).await.map_err(|e| e.to_string())?;
            if self.is_busy_for_rewind(&row).await {
                return Err(BUSY.into());
            }
        }
        let mut files = self.checkpoint_preview(&uid, &anchor).await?;
        if !files.paths.is_empty() {
            files = tokio::task::spawn_blocking(move || {
                files.fingerprints = files::snapshot(Path::new(&row.cwd), &files.paths, None)?;
                Ok::<_, std::io::Error>(files)
            })
            .await
            .map_err(|e| e.to_string())?
            .map_err(|e| e.to_string())?;
        }
        Ok(files)
    }

    async fn checkpoint_preview(&self, uid: &str, prompt: &str) -> Result<RewindFiles, String> {
        let preview = self.claude_checkpoint(uid, prompt, true).await??;
        if !preview.can_rewind {
            return Ok(RewindFiles::default());
        }
        Ok(RewindFiles {
            paths: preview.files_changed.unwrap_or_default(),
            fingerprints: Vec::new(),
            insertions: preview.insertions.unwrap_or(0),
            deletions: preview.deletions.unwrap_or(0),
        })
    }

    fn rewind_backup(&self, uid: &str, op_id: &str) -> Option<PathBuf> {
        let (root, _) = self.relaunch_from.get()?;
        Some(claude_host::run_dir(root, uid).join(format!("rewind-{op_id}")))
    }

    async fn restore_checkpoint(
        &self,
        op: &RewindOpRow,
        prompt: &str,
        expected: &RewindFiles,
        cwd: &str,
    ) -> Result<u64, String> {
        let uid = &op.session_uid;
        let preview = self.checkpoint_preview(uid, prompt).await?;
        if preview.paths != expected.paths || preview.paths.is_empty() {
            let old: HashSet<_> = expected.paths.iter().collect();
            let new: HashSet<_> = preview.paths.iter().collect();
            if let Some(path) = old.symmetric_difference(&new).next() {
                return Err(format!("{path}: file list changed. Reopen the edit."));
            }
            return Err("The file list changed. Reopen the edit.".into());
        }
        let backup = self
            .rewind_backup(uid, &op.op_id)
            .ok_or("Could not locate this session’s folder.")?;
        let count = preview.paths.len() as u64;
        let answered = backup.join("answered");
        let root = PathBuf::from(cwd);
        let delta_changed =
            (preview.insertions, preview.deletions) != (expected.insertions, expected.deletions);
        let fingerprints = expected.fingerprints.clone();
        tokio::task::spawn_blocking(move || {
            if delta_changed {
                let current = files::snapshot(&root, &preview.paths, None)?;
                if let Some((i, _)) = current
                    .iter()
                    .enumerate()
                    .find(|(i, hash)| fingerprints.get(*i) != Some(hash))
                {
                    return Err(std::io::Error::other(format!(
                        "{}: file changed since preview. Reopen the edit.",
                        preview.paths[i]
                    )));
                }
                return Err(std::io::Error::other(
                    "Claude’s file checkpoint changed. Reopen the edit.",
                ));
            }
            files::snapshot(&root, &preview.paths, Some((&backup, &fingerprints)))
        })
        .await
        .map_err(|e| e.to_string())?
        .map_err(|e| format!("Could not keep the current files: {e}"))?;
        let restored = self.claude_checkpoint(uid, prompt, false).await?;
        // Only a reply from the host proves Claude has finished touching the files.
        std::fs::File::create(answered)
            .and_then(|file| file.sync_all())
            .map_err(|e| e.to_string())?;
        let restored = restored?;
        if !restored.can_rewind {
            return Err(restored
                .error
                .unwrap_or_else(|| "Claude could not restore these files.".into()));
        }
        self.refresh_tree(uid);
        Ok(count.saturating_sub(restored.skipped_links.unwrap_or(0)))
    }

    /// Rewind a session's conversation to `prompt_seq` under the exclusive per-session control
    /// lock, with durable WAL state transitions, then send `edited_prompt` as the next turn. An optional confirmed preview also restores the listed Claude files.
    pub async fn execute_rewind(
        self: &Arc<Self>,
        session_ref: &str,
        request_id: &str,
        prompt_seq: u64,
        expected_epoch: u64,
        edited_prompt: String,
        restore_files: Option<RewindFiles>,
    ) -> RewindResult {
        let refuse = |reason: String| RewindResult::Refused { reason };
        let fail = |reason: String| RewindResult::Failed { reason };

        if request_id.trim().is_empty() {
            return refuse("request_id must not be empty.".into());
        }
        if prompt_seq == 0 {
            return refuse("Invalid prompt sequence.".into());
        }
        if edited_prompt.trim().is_empty() {
            return refuse("Type the message to send after the rewind.".into());
        }
        if edited_prompt.len() > protocol::ws::MAX_SEND_TEXT_BYTES {
            return refuse(format!(
                "The message is {} bytes; the most one can carry is {}.",
                edited_prompt.len(),
                protocol::ws::MAX_SEND_TEXT_BYTES
            ));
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
        let control_guard = self.session_control_gate(&uid).await.write_owned().await;

        // 1. Idempotency check BEFORE any side effect (never stop a running host on a replay!).
        match self
            .db
            .get_rewind_op_by_request(uid.clone(), request_id.to_string())
            .await
        {
            Ok(Some(existing)) => {
                return replay_existing_rewind_op(&existing, prompt_seq);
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
        if !matches!(row.agent, AgentKind::Claude | AgentKind::Codex) {
            return refuse("Only Claude and Codex sessions can be rewound.".into());
        }
        if let Some(why) = edit_refusal(self, &row.session_uid, &row.agent) {
            return refuse(why.into());
        }
        if restore_files.is_some() && !row.agent.is_claude() {
            return refuse("Only Claude Code can restore files.".into());
        }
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
        let eligible = self.db.editable_prompts(Some(uid.clone())).await;
        if !eligible.is_ok_and(|prompts| {
            prompts
                .get(&uid)
                .is_some_and(|seqs| seqs.contains(&prompt_seq))
        }) {
            return refuse("This message cannot be edited.".into());
        }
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
        if expected_epoch != current_epoch {
            return refuse(
                "The session was rewound by another device; refresh and try again.".into(),
            );
        }

        // 4. Only while idle: no turn running and no card open.
        if self.is_busy_for_rewind(&row).await {
            return refuse(BUSY.into());
        }

        // 5. Provider preflight BEFORE mutating the DB.
        enum PreparedProvider {
            Claude {
                plan: ClaudeRewindPlan,
                prior_start: String,
            },
            Codex {
                plan: CodexRewindPlan,
            },
        }

        if row.lifecycle == Lifecycle::Exited {
            if let Err(reason) = self.resume_for_rewind(&uid).await {
                return refuse(reason);
            }
        }
        let prepared_provider = if row.agent == AgentKind::Claude {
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
            if info.lifecycle != Lifecycle::Live || !self.host_attached(&uid).await {
                return refuse(CHANGING.into());
            }
            if self.relaunch_from.get().is_none() {
                return refuse(
                    "This daemon is not configured to relaunch hosted Claude sessions.".into(),
                );
            }
            let plan = match self.resolve_claude_rewind_plan(&row, &checkpoint).await {
                Ok(plan) => plan,
                Err(reason) => return refuse(reason),
            };
            PreparedProvider::Claude {
                plan,
                prior_start: info.start,
            }
        } else {
            let Some(turn_id) = checkpoint.codex_turn_id.as_deref() else {
                return refuse(
                    "This prompt cannot be rewound because Codex did not record a turn id for it."
                        .into(),
                );
            };
            let deadline = Instant::now() + REWIND_PROVIDER_TIMEOUT;
            match self.codex_prepare_rewind(&uid, turn_id, deadline).await {
                Ok(plan) => PreparedProvider::Codex { plan },
                Err(err) => return refuse(err.user_message()),
            }
        };

        // 6. Atomically claim the durable `Prepared` rewind_ops row.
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
                initial_cut,
                expected_epoch,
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
                return replay_existing_rewind_op(&existing, prompt_seq);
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
                restored_files: 0,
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
        if let Err(err) = self
            .db
            .set_rewind_op_edited_prompt(op.op_id.clone(), edited_prompt.clone())
            .await
        {
            crate::log_error!("{uid}: could not keep the edited message: {err:#}");
            self.mark_rewind_failed(&op.op_id, "could not keep the edited message")
                .await;
            return fail("Could not persist rewind state.".into());
        }

        let restored_files = if let Some(expected) = restore_files {
            let anchor = checkpoint
                .claude_user_uuid
                .as_deref()
                .or(checkpoint.request_uuid.as_deref());
            let result = match anchor {
                Some(prompt) => {
                    self.restore_checkpoint(&op, prompt, &expected, &row.cwd)
                        .await
                }
                None => Err("Claude has no file checkpoint for this message.".into()),
            };
            match result {
                Ok(count) => count,
                Err(why) => {
                    return fail(self.mark_rewind_failed(&op.op_id, &why).await);
                }
            }
        } else {
            0
        };

        // 7. An idle live Claude host is stopped first so its `SessionEnd` lands inside the cut
        //    before the forked/fresh host starts.
        if let PreparedProvider::Claude { .. } = &prepared_provider {
            if let Err(why) = self
                .stop_hosted_for_rewind(&uid, Instant::now() + REWIND_STOP_WAIT, false)
                .await
            {
                return fail(self.mark_rewind_failed(&op.op_id, &why).await);
            }
            self.extend_cut_to_tail(&op).await;
        }

        // 8. Execute the provider-native rollback.
        let provider_outcome: Result<(), String> = match prepared_provider {
            PreparedProvider::Claude {
                plan, prior_start, ..
            } => {
                let start_uuid = format!("rewind:{}", op.op_id);
                let mark = PersistedProviderState::Claude {
                    launched_start_uuid: Some(start_uuid.clone()),
                    prior_start_json: Some(prior_start),
                    restored_files,
                };
                {
                    let json_str = serde_json::json!(mark).to_string();
                    if let Err(err) = self
                        .db
                        .set_rewind_op_provider_state(
                            op.op_id.clone(),
                            json_str,
                            protocol::time::now_rfc3339(),
                        )
                        .await
                    {
                        let reason = format!("Could not record the rewind launch: {err}");
                        return fail(self.mark_rewind_failed(&op.op_id, &reason).await);
                    }
                }
                let spec = match plan {
                    ClaudeRewindPlan::Fresh => RewindLaunchSpec {
                        start_uuid,
                        resume: None,
                        resume_session_at: None,
                        fork_session: false,
                    },
                    ClaudeRewindPlan::ForkAt {
                        source_session_id,
                        parent_uuid,
                    } => RewindLaunchSpec {
                        start_uuid,
                        resume: Some(source_session_id),
                        resume_session_at: Some(parent_uuid),
                        fork_session: true,
                    },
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
                let recorded = match serde_json::to_string(&dispatched) {
                    Ok(dispatched_json) => self
                        .db
                        .set_rewind_op_provider_state(
                            op.op_id.clone(),
                            dispatched_json,
                            protocol::time::now_rfc3339(),
                        )
                        .await
                        .map_err(|err| format!("could not record Codex dispatch state: {err:#}")),
                    Err(err) => Err(format!("could not encode Codex rewind state: {err}")),
                };
                let outcome = match recorded {
                    Err(why) => Err(why),
                    Ok(()) => {
                        let deadline = Instant::now() + REWIND_PROVIDER_TIMEOUT;
                        match self
                            .codex_execute_rewind(&uid, &plan.before_turn_id, deadline)
                            .await
                        {
                            Ok(()) => Ok(()),
                            Err(err) if err.is_definitive_non_application() => {
                                Err(err.user_message())
                            }
                            // Ambiguous response (`Timeout`, `InvalidResponse`, etc.): while the
                            // Codex link is still attached, probe thread history to learn whether
                            // `thread/revert` applied before deciding whether to commit the cut.
                            Err(err) => {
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
                                    Ok(CodexRecoverOutcome::Applied) => Ok(()),
                                    _ => Err(err.user_message()),
                                }
                            }
                        }
                    }
                };
                if outcome.is_ok() {
                    self.extend_cut_to_tail(&op).await;
                }
                outcome
            }
        };

        if let Err(why) = provider_outcome {
            return fail(self.mark_rewind_failed(&op.op_id, &why).await);
        }

        // 9. Advance WAL to `ProviderRewound`, retire stale approval cards, atomically commit
        //    the cut, rebuild cut-aware `session_facts`, and emit the notice.
        if let Err(err) = self
            .db
            .update_rewind_op_state(
                op.op_id.clone(),
                RewindOpState::ProviderRewound,
                None,
                protocol::time::now_rfc3339(),
            )
            .await
        {
            crate::log_error!("{uid}: failed to record ProviderRewound state: {err:#}");
            return fail("Provider rewound, but could not persist rewind state.".into());
        }

        let committed = match self.finalize_provider_rewound_op(&op.op_id).await {
            Ok(committed) => committed,
            Err(why) => return fail(why),
        };

        // 10. Release the control gate BEFORE sending the edited prompt: the send takes it
        //     shared, and the gate is not re-entrant.
        drop(control_guard);

        let edited_prompt_sent = self
            .send_edited_prompt(&row.agent, &uid, &committed.op_id, edited_prompt)
            .await;
        if let Err(err) = self
            .db
            .clear_rewind_op_edited_prompt(committed.op_id.clone())
            .await
        {
            crate::log_error!("{uid}: could not mark the rewind's edited message done: {err:#}");
        }

        RewindResult::Applied {
            op_id: committed.op_id,
            session_uid: uid,
            rewind_epoch: committed.rewind_epoch,
            cut: RewindCut {
                from_seq: committed.cut_from_seq,
                through_seq: committed.cut_through_seq,
            },
            edited_prompt_sent,
            restored_files,
        }
    }

    // -----------------------------------------------------------------------
    // Two-stage startup crash recovery (runs BEFORE IPC / WS listeners bind)
    // -----------------------------------------------------------------------

    /// Stage 1 startup recovery (before `recover_hosted_runs`):
    /// - `ProviderRewound` -> finish committing the cut, rebuild facts, emit notice.
    /// - Claude `Prepared` whose new host already reached `Live` under `launched_start_uuid` ->
    ///   advance to `ProviderRewound` and commit.
    /// - Claude `Prepared` whose new host is still `Starting` with an `Alive` OS process ->
    ///   deferred to [`Daemon::recover_rewinds_post_attach`].
    /// - Codex ops with `codex_revert_dispatched == true` -> deferred to
    ///   [`Daemon::recover_rewinds_post_attach`].
    /// - Every other `Prepared` -> `Failed`.
    pub async fn recover_rewinds_pre_attach(self: &Arc<Self>) {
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
                    match self.finalize_provider_rewound_op(&op.op_id).await {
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
                RewindOpState::Prepared => {
                    if let Some(reason) = &op.error {
                        // Rollback already started; never commit this operation on restart.
                        let cause = reason
                            .split("\nCould not put back all files:")
                            .next()
                            .unwrap_or(reason);
                        self.mark_rewind_failed(&op.op_id, cause).await;
                        continue;
                    }
                    if pstate.as_ref().is_some_and(|s| s.is_codex_dispatched()) {
                        // Deferred to Stage 2 once live Codex links reconnect.
                        continue;
                    }
                    // Check if a Claude rewind launch already reached Live or is still Starting
                    // with an alive host process.
                    if let Some(start_uuid) = pstate.as_ref().and_then(|s| s.launched_start_uuid())
                    {
                        if self
                            .hosted_start_already_live(&op.session_uid, start_uuid)
                            .await
                        {
                            self.commit_recovered_op(&op).await;
                            continue;
                        }
                        if self
                            .hosted_start_is_starting_alive(&op.session_uid, start_uuid)
                            .await
                        {
                            // Host is still starting & alive: defer to Stage 2 after
                            // `recover_hosted_runs` re-attaches it.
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
                    self.mark_rewind_failed(&op.op_id, "daemon restarted before rewind completed")
                        .await;
                }
                RewindOpState::Committed | RewindOpState::Failed => {}
            }
        }
    }

    /// Stage 2 startup recovery (after `recover_hosted_runs`, still before sockets bind):
    /// resolves both Codex ops interrupted while `thread/revert` was in flight AND Claude ops
    /// whose rewound host was still `Starting` and alive during Stage 1.
    pub async fn recover_rewinds_post_attach(self: &Arc<Self>) {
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
            if op.error.is_some() {
                continue;
            }
            match PersistedProviderState::parse(op.provider_state_json.as_deref()) {
                Some(PersistedProviderState::Codex {
                    thread_id,
                    before_turn_id,
                    kept_turn_id,
                    codex_revert_dispatched: true,
                }) => {
                    let attach_deadline = Instant::now() + CODEX_RECOVER_ATTACH_WAIT;
                    let commands = self
                        .wait_for_codex_link(&op.session_uid, attach_deadline)
                        .await;
                    let Some(commands) = commands else {
                        self.mark_rewind_failed(
                            &op.op_id,
                            "daemon restarted during Codex rewind and the Codex session could not be re-attached",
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
                            self.extend_cut_to_tail(&op).await;
                            self.commit_recovered_op(&op).await;
                        }
                        Ok(Ok(CodexRecoverOutcome::Unapplied)) => {
                            self.mark_rewind_failed(
                                &op.op_id,
                                "daemon restarted and confirmed Codex revert did not apply",
                            )
                            .await;
                        }
                        Ok(Ok(CodexRecoverOutcome::Unknown)) | Ok(Err(_)) | Err(_) => {
                            self.mark_rewind_failed(
                                &op.op_id,
                                "daemon restarted during Codex rewind and provider state was inconclusive",
                            )
                            .await;
                        }
                    }
                }
                Some(PersistedProviderState::Claude {
                    launched_start_uuid: Some(start_uuid),
                    prior_start_json,
                    ..
                }) => {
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
        self.send_pending_rewind_edits().await;
    }

    /// The edited messages of rewinds whose cut a restart committed before the message went: each goes as its run's
    /// next turn once the run's link is back, under the op's own request id, and is then done with.
    async fn send_pending_rewind_edits(self: &Arc<Self>) {
        let pending = match self.db.pending_rewind_edits().await {
            Ok(pending) => pending,
            Err(err) => {
                crate::log_error!(
                    "rewind recovery: could not read the edits still to send: {err:#}"
                );
                return;
            }
        };
        for (op_id, uid, edited_prompt) in pending {
            let Ok(Some(row)) = self.db.get_session(uid.clone()).await else {
                continue;
            };
            let deadline = Instant::now() + CODEX_RECOVER_ATTACH_WAIT;
            if row.agent == AgentKind::Codex {
                self.wait_for_codex_link(&uid, deadline).await;
            } else {
                while !self.has_host_link(&uid).await && Instant::now() < deadline {
                    tokio::time::sleep(STOP_POLL).await;
                }
            }
            let sent = self
                .send_edited_prompt(&row.agent, &uid, &op_id, edited_prompt)
                .await;
            crate::log_info!(
                "{uid}: the edited message of rewind {op_id}, after the restart: sent {sent}"
            );
            if let Err(err) = self.db.clear_rewind_op_edited_prompt(op_id).await {
                crate::log_error!("{uid}: could not mark a rewind's edited message done: {err:#}");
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
                self.commit_recovered_op(op).await;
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
                    self.restore_prior_start(op, start_uuid, prior_start_json)
                        .await;
                    self.mark_rewind_failed(
                        &op.op_id,
                        "daemon restarted and confirmed rewound host exited before starting",
                    )
                    .await;
                } else {
                    self.mark_rewind_failed(
                        &op.op_id,
                        "daemon restarted while rewound host state was uncertain",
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

        // Still `Starting` & `Alive` after the settle window: abort the hung `Starting` host via
        // `allow_starting = true`.
        if self
            .stop_hosted_for_rewind(&op.session_uid, Instant::now() + REWIND_STOP_WAIT, true)
            .await
            .is_ok()
        {
            self.restore_prior_start(op, start_uuid, prior_start_json)
                .await;
            self.mark_rewind_failed(
                &op.op_id,
                "daemon restarted while rewound host was still starting and stopped it cleanly",
            )
            .await;
        } else if self
            .hosted_start_already_live(&op.session_uid, start_uuid)
            .await
        {
            self.commit_recovered_op(op).await;
        } else {
            self.mark_rewind_failed(
                &op.op_id,
                "daemon restarted while rewound host was still starting and could not confirm it stopped",
            )
            .await;
        }
    }

    // -----------------------------------------------------------------------
    // Internal helpers
    // -----------------------------------------------------------------------

    /// Advance a recovered op whose provider rewind is confirmed to `ProviderRewound`, then commit.
    async fn commit_recovered_op(&self, op: &RewindOpRow) {
        if self
            .db
            .update_rewind_op_state(
                op.op_id.clone(),
                RewindOpState::ProviderRewound,
                None,
                protocol::time::now_rfc3339(),
            )
            .await
            .is_ok()
            && self.finalize_provider_rewound_op(&op.op_id).await.is_ok()
        {
            crate::log_info!(
                "{}: recovered rewind {} to Committed",
                op.session_uid,
                op.op_id
            );
        }
    }

    /// Put back the run's start line an aborted rewind launch replaced.
    async fn restore_prior_start(
        &self,
        op: &RewindOpRow,
        start_uuid: &str,
        prior_start_json: Option<&str>,
    ) {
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
    }

    /// Extend an in-flight op's cut over every event filed so far (a stopped host's `SessionEnd`,
    /// Codex's revert notifications), so none of them shows after the rewind.
    async fn extend_cut_to_tail(&self, op: &RewindOpRow) {
        if let Ok(seq) = self.db.max_seq(op.session_uid.clone()).await {
            let _ = self
                .db
                .extend_rewind_op_cut_through(op.op_id.clone(), seq, protocol::time::now_rfc3339())
                .await;
        }
    }

    async fn resolve_claude_rewind_plan(
        &self,
        row: &SessionRow,
        checkpoint: &PromptCheckpointRow,
    ) -> Result<ClaudeRewindPlan, String> {
        // Check Turn #1 FIRST: even when Claude wrote a preceding `SessionStart` hook or
        // informational system entry (making Turn #1's JSONL `parentUuid` non-null), rewinding to
        // the very first visible user prompt with no prior user messages must always launch fresh.
        {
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

    /// Launch a rewound hosted Claude host and reconcile any `Ambiguous` post-spawn outcome
    /// before reporting failure.
    async fn relaunch_hosted_for_rewind(
        self: &Arc<Self>,
        uid: &str,
        spec: RewindLaunchSpec,
    ) -> Result<(), String> {
        let start_uuid = spec.start_uuid.clone();
        let deadline = Instant::now() + REWIND_PROVIDER_TIMEOUT;
        match claude_host::relaunch_for_rewind(self, uid, spec, deadline).await {
            Ok(()) => Ok(()),
            Err(RelaunchRewindError::Definitive(why)) => Err(why),
            Err(RelaunchRewindError::Ambiguous {
                reason: why,
                prior_start,
            }) => {
                // If the newly spawned host already committed `Live` right as our wait ended, the
                // provider rewind SUCCEEDED.
                if self.hosted_start_already_live(uid, &start_uuid).await {
                    return Ok(());
                }
                // Otherwise abort the half-started/hung `Starting` host (`allow_starting = true`).
                match self
                    .stop_hosted_for_rewind(uid, Instant::now() + REWIND_STOP_WAIT, true)
                    .await
                {
                    Ok(()) => {
                        let _ = self
                            .db
                            .restore_run_host_start(uid.to_string(), start_uuid, prior_start)
                            .await;
                        Err(why)
                    }
                    Err(stop_why) => {
                        if self.hosted_start_already_live(uid, &start_uuid).await {
                            Ok(())
                        } else {
                            Err(format!(
                                "{why}; could not confirm host stopped ({stop_why})"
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
        let Some(commands) = self.codex_commands(uid).await else {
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
        let Some(commands) = self.codex_commands(uid).await else {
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
        let Some(commands) = self.codex_commands(uid).await else {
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
                let earlier_boot = watch.boot.is_some_and(boot_is_over);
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
                let earlier_boot = watch.boot.is_some_and(boot_is_over);
                !earlier_boot && liveness(&watch.host) == Liveness::Alive
            }
            _ => false,
        }
    }

    pub(crate) async fn wait_for_codex_link(
        &self,
        uid: &str,
        deadline: Instant,
    ) -> Option<tokio::sync::mpsc::UnboundedSender<LinkCommand>> {
        loop {
            if let Some(commands) = self.codex_commands(uid).await {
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

    /// Whether the run `row` is working or waiting on the person: a card open on it (an approval
    /// or a question), a turn running, or a lifecycle that cannot tell (starting, stopping,
    /// unknown). A rewind is refused while it is, and the fleet listing offers none
    /// ([`protocol::event::SessionSummary::rewind`]).
    pub(crate) async fn is_busy_for_rewind(&self, row: &SessionRow) -> bool {
        // A stopped run, or one resumed that has had no turn since.
        let resting = matches!(row.agent, AgentKind::Claude | AgentKind::Codex)
            && self
                .db
                .no_turn_begun(row.session_uid.clone())
                .await
                .unwrap_or(false);
        if self.has_pending_cards(&row.session_uid).await
            || self.replaying(&row.session_uid).await
            || !resting
                && !self
                    .db
                    .certainly_quiet(row.session_uid.clone(), String::new())
                    .await
                    .unwrap_or(false)
        {
            return true;
        }
        let Ok(children) = self.db.started_from(row.session_uid.clone()).await else {
            return true;
        };
        for uid in children {
            if !matches!(self.db.get_session(uid).await, Ok(Some(child)) if matches!(child.lifecycle, Lifecycle::Exited | Lifecycle::Failed))
            {
                return true;
            }
        }
        match row.lifecycle {
            Lifecycle::Starting | Lifecycle::Stopping | Lifecycle::Unknown => true,
            Lifecycle::Live => match row.agent {
                AgentKind::Codex => self
                    .db
                    .codex_turn_running(row.session_uid.clone())
                    .await
                    .unwrap_or(true),
                AgentKind::Claude => {
                    !resting
                        && self
                            .db
                            .turn_running(row.session_uid.clone())
                            .await
                            .unwrap_or(true)
                }
                AgentKind::Acp(_) | AgentKind::Unsupported(_) => true,
            },
            Lifecycle::Exited | Lifecycle::Failed => false,
        }
    }

    /// Whether the run `row` can be rewound now: a hosted Claude run, or a Codex run at home whose history is known to
    /// be paginated, that is live and linked, or stopped and resumed by its next message
    /// ([`Self::resume_for_rewind`]), with a visible prompt to return to, not archived, and not busy
    /// ([`Self::is_busy_for_rewind`]).
    pub(crate) async fn rewind_available(
        &self,
        row: &SessionRow,
        archived: bool,
        hosted: bool,
    ) -> bool {
        let uid = &row.session_uid;
        let offered = !archived
            && match row.agent {
                AgentKind::Claude => hosted,
                // A Codex rewind writes a rollout file that home's Codex would not resume from, so one in a
                // sandbox is never offered.
                AgentKind::Codex => {
                    self.sandbox.get().is_none() && self.codex_has_paginated_history(uid).await
                }
                AgentKind::Acp(_) | AgentKind::Unsupported(_) => false,
            }
            && match row.lifecycle {
                Lifecycle::Live if row.agent == AgentKind::Codex => {
                    self.codex_commands(uid).await.is_some()
                }
                Lifecycle::Live => self.host_attached(uid).await,
                Lifecycle::Exited => self.db.mail_resumes(uid.clone()).await.unwrap_or(false),
                _ => false,
            };
        offered && !self.is_busy_for_rewind(row).await
    }

    async fn finalize_provider_rewound_op(&self, op_id: &str) -> Result<RewindOpRow, String> {
        let op = self
            .db
            .get_rewind_op(op_id.to_string())
            .await
            .map_err(|err| format!("could not read rewind op {op_id}: {err:#}"))?
            .ok_or_else(|| format!("rewind op {op_id} not found"))?;
        let uid = op.session_uid.clone();

        let now = protocol::time::now_rfc3339();
        let committed = self
            .db
            .commit_rewind_op_with_cut(op_id.to_string(), now)
            .await
            .map_err(|err| format!("could not commit rewind cut for {op_id}: {err:#}"))?;

        self.rebuild_session_facts(&uid).await;

        let restored_files =
            match PersistedProviderState::parse(committed.provider_state_json.as_deref()) {
                Some(PersistedProviderState::Claude { restored_files, .. }) => restored_files,
                _ => 0,
            };
        if let Some(backup) = self.rewind_backup(&uid, op_id) {
            let _ = std::fs::remove_dir_all(backup);
        }
        let session_name = self
            .db
            .get_session(uid.clone())
            .await
            .ok()
            .flatten()
            .map(|r| r.session_id)
            .unwrap_or_else(|| uid.clone());
        let notice_ev = PendingEvent::new(
            &SessionKey::new(&uid, &session_name),
            EventKind::Notification,
            json!({
                "notification_type": notice::REWOUND,
                "restored_files": restored_files,
                "op_id": committed.op_id,
                "target_prompt_seq": committed.target_prompt_seq,
                "rewind_epoch": committed.rewind_epoch,
                "cut": {
                    "from_seq": committed.cut_from_seq,
                    "through_seq": committed.cut_through_seq,
                },
            }),
            Source::Daemon,
        )
        .with_source_event_id(format!("rewound:{}", committed.op_id));
        if let Err(err) = self.ingest(notice_ev).await {
            crate::log_error!("{uid}: could not file rewound notice: {err:#}");
        }
        Ok(committed)
    }

    async fn mark_rewind_failed(self: &Arc<Self>, op_id: &str, reason: &str) -> String {
        let mut state = RewindOpState::Failed;
        let mut detail = reason.to_owned();
        if let Err(why) = self.undo_checkpoint(op_id).await {
            state = RewindOpState::Prepared;
            detail = format!("{reason}\nCould not put back all files:\n{why}");
            crate::log_error!("{op_id}: {detail}");
        }
        if let Err(err) = self
            .db
            .update_rewind_op_state(
                op_id.to_string(),
                state,
                Some(detail.clone()),
                protocol::time::now_rfc3339(),
            )
            .await
        {
            crate::log_error!("rewind op {op_id}: could not record failure: {err:#}");
        }
        detail
    }

    async fn undo_checkpoint(self: &Arc<Self>, op_id: &str) -> Result<(), String> {
        let op = self
            .db
            .get_rewind_op(op_id.to_owned())
            .await
            .map_err(|e| e.to_string())?
            .ok_or("Missing rewind operation")?;
        let Some(dir) = self.rewind_backup(&op.session_uid, op_id) else {
            return Ok(());
        };
        let exists = |p: &Path| {
            p.try_exists()
                .map_err(|err| format!("{}: {err}", p.display()))
        };
        if !exists(&dir)? {
            return Ok(());
        }
        if exists(&dir.join("files"))? && !exists(&dir.join("answered"))? {
            // A lost reply can leave the host writing. Keep the backup until it has stopped.
            self.stop_hosted_for_rewind(&op.session_uid, Instant::now() + REWIND_STOP_WAIT, true)
                .await?;
        }
        let row = self
            .resolve(&op.session_uid)
            .await
            .map_err(|e| e.to_string())?;
        tokio::task::spawn_blocking(move || {
            files::undo(Path::new(&row.cwd), &dir)?;
            std::fs::remove_dir_all(dir)
        })
        .await
        .map_err(|e| e.to_string())?
        .map_err(|e| e.to_string())?;
        self.refresh_tree(&op.session_uid);
        Ok(())
    }
}

fn replay_existing_rewind_op(existing: &RewindOpRow, prompt_seq: u64) -> RewindResult {
    if existing.target_prompt_seq != prompt_seq {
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
        },
        RewindOpState::Failed => RewindResult::Failed {
            reason: existing
                .error
                .clone()
                .unwrap_or_else(|| "earlier rewind attempt failed".into()),
        },
        RewindOpState::Prepared if existing.error.is_some() => RewindResult::Failed {
            reason: existing.error.clone().unwrap_or_default(),
        },
        RewindOpState::Prepared | RewindOpState::ProviderRewound => RewindResult::Refused {
            reason: "A rewind operation is already in progress for this session.".into(),
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use protocol::proc_identity::boot_identity;
    use std::sync::Mutex as StdMutex;

    use futures_util::{SinkExt, StreamExt};
    use protocol::host::{McpCommand, StartOptions, ToHost, Trust};
    use tokio::net::UnixListener;
    use tokio_tungstenite::tungstenite::Message;

    /// A private folder for one test, short and under `/tmp` so a mock Codex socket in it fits
    /// `sun_path` whatever `TMPDIR` is.
    struct TestDir(PathBuf);

    impl TestDir {
        fn new(tag: &str) -> Self {
            let unique = protocol::uid::new().unwrap();
            let path = PathBuf::from(format!("/tmp/cc-rw-{tag}.{}", &unique[20..]));
            protocol::fsperm::private_dir(&path).unwrap();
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

    #[test]
    fn rewind_previews_accept_only_paths_beneath_the_session_folder() {
        let tmp = TestDir::new("scope");
        let root = tmp.path().join("project");
        let other = tmp.path().join("another-project");
        std::fs::create_dir(&root).unwrap();
        std::fs::create_dir(&other).unwrap();
        let sentinel = other.join("unchanged");
        std::fs::write(&sentinel, b"untouched").unwrap();
        for path in [sentinel.clone(), root.join("../another-project/unchanged")] {
            let message = files::snapshot(&root, &[path.display().to_string()], None)
                .unwrap_err()
                .to_string();
            assert!(message.contains("outside the session folder"), "{message}");
        }
        assert_eq!(std::fs::read(sentinel).unwrap(), b"untouched");
    }

    #[test]
    fn rewind_confirmation_and_recovery_require_the_original_parent_directory() {
        let tmp = TestDir::new("parent");
        let root = tmp.path().join("project");
        let parent = root.join("sources");
        std::fs::create_dir_all(&parent).unwrap();
        let path = parent.join("notes");
        let paths = vec![path.display().to_string()];
        std::fs::write(&path, b"original").unwrap();
        let expected = files::snapshot(&root, &paths, None).unwrap();
        let backup = tmp.path().join("backup");
        files::snapshot(&root, &paths, Some((&backup, &expected))).unwrap();

        let other = tmp.path().join("other");
        std::fs::create_dir(&other).unwrap();
        std::fs::write(other.join("notes"), b"untouched").unwrap();
        std::fs::rename(&parent, root.join("original")).unwrap();
        std::os::unix::fs::symlink(&other, &parent).unwrap();
        assert!(
            files::snapshot(&root, &paths, Some((&tmp.path().join("next"), &expected))).is_err()
        );
        let err = files::undo(&root, &backup).unwrap_err();
        assert!(err.to_string().contains(path.to_str().unwrap()));
        assert_eq!(std::fs::read(other.join("notes")).unwrap(), b"untouched");
        assert!(backup.join("files").is_file());
        std::fs::rename(&root, tmp.path().join("moved-project")).unwrap();
        std::os::unix::fs::symlink(tmp.path().join("moved-project"), &root).unwrap();
        assert!(files::undo(&root, &backup).is_err());
        assert_eq!(std::fs::read(other.join("notes")).unwrap(), b"untouched");
    }

    #[test]
    fn rewind_recovery_keeps_a_file_whose_older_backup_lacks_its_attributes() {
        use std::os::unix::fs::MetadataExt;
        let tmp = TestDir::new("older-backup");
        let path = tmp.path().join("draft");
        std::fs::write(&path, b"current data").unwrap();
        let backup = tmp.path().join("rollback");
        std::fs::create_dir(&backup).unwrap();
        std::fs::write(backup.join("0"), b"before send").unwrap();
        let parent = tmp.path().metadata().unwrap();
        let saved =
            json!([{"path":path,"parent_dev":parent.dev(),"parent_ino":parent.ino(),"mode":0o600}]);
        std::fs::write(backup.join("files"), serde_json::to_vec(&saved).unwrap()).unwrap();
        let err = files::undo(tmp.path(), &backup).unwrap_err().to_string();
        assert!(err.contains("draft") && err.contains("attributes"), "{err}");
        assert_eq!(std::fs::read(path).unwrap(), b"current data");
        assert_eq!(std::fs::read(backup.join("0")).unwrap(), b"before send");
    }

    fn test_daemon(label: &str) -> Arc<Daemon> {
        let store = Arc::new(crate::store::Store::open_temp(label));
        Daemon::new(
            protocol::config::Config::default(),
            store,
            Arc::new(crate::apns::LoggingPushSender::new()),
            crate::state::Endpoint {
                host: "127.0.0.1".into(),
                port: 0,
                tls: false,
            },
        )
    }

    fn codex_mock(thread_id: &str, turns_desc: &[&str]) -> Arc<StdMutex<MockCodexState>> {
        Arc::new(StdMutex::new(MockCodexState {
            thread_id: thread_id.into(),
            history_mode: "paginated".into(),
            status_type: "idle".into(),
            turns_desc: turns_desc.iter().map(|t| t.to_string()).collect(),
            revert_error: None,
            foreign_revert_thread: false,
            duplicate_cursor: false,
            reverted_before: Vec::new(),
            started_prompts: Vec::new(),
            asked: Vec::new(),
        }))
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
                enable_file_checkpointing: false,
                model: None,
                model_providers: Vec::new(),
                served_models: Vec::new(),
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
        /// Every request, by method with its params, as asked.
        asked: Vec<(String, Value)>,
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
                let mut report = None;
                let reply = {
                    let mut st = state.lock().unwrap();
                    st.asked.push((method.to_string(), params.clone()));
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
                                if let Some(pos) = st.turns_desc.iter().position(|t| t == &before) {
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
                        // Taken, and then reported as Codex reports a change of the thread's settings.
                        "thread/settings/update" => {
                            let collaboration = &params["collaborationMode"];
                            report = Some(json!({
                                "method": "thread/settings/updated",
                                "params": {
                                    "threadId": st.thread_id,
                                    "threadSettings": {
                                        "model": collaboration["settings"]["model"],
                                        "effort": collaboration["settings"]["reasoning_effort"],
                                        "approvalPolicy": params["approvalPolicy"],
                                        "sandboxPolicy": params["sandboxPolicy"],
                                        "collaborationMode": { "mode": collaboration["mode"] },
                                    }
                                }
                            }));
                            json!({ "id": id, "result": {} })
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
                if let Some(report) = report {
                    if ws.send(Message::Text(report.to_string())).await.is_err() {
                        break;
                    }
                }
            }
        })
    }

    #[test]
    fn claude_jsonl_parent_uuid_skips_local_command_caveat_resolves_cross_fork_and_rejects_symlinks(
    ) {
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
            json!({"type":"system","uuid":"sys","parentUuid":"cav3"}).to_string(),
            json!({"type":"result","uuid":"res","parentUuid":"sys"}).to_string(),
            huge_junk,
            json!({"type":"user","uuid":"u4","parentUuid":"res","message":{"role":"user","content":"fourth"}}).to_string(),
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
        assert_eq!(
            read_claude_prompt_parent_in_file(&older_path, "u1"),
            Some(None)
        );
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

    /// A live Codex run with two finished turns, its link attached to a mock app-server holding
    /// `turns_desc`: `(daemon, uid, turn 1's prompt seq, turn 2's prompt seq)`.
    async fn codex_run_with_two_turns(
        tmp: &TestDir,
        label: &str,
        uid: &'static str,
        mock: Arc<StdMutex<MockCodexState>>,
    ) -> (Arc<Daemon>, &'static str, u64, u64) {
        let daemon = test_daemon(label);
        let key = SessionKey::new(uid, uid);
        let thread = mock.lock().unwrap().thread_id.clone();
        let row = make_session_row(
            uid,
            tmp.path(),
            AgentKind::Codex,
            Lifecycle::Live,
            None,
            Some(&thread),
        );
        daemon.store.begin_run(&row, uid, None, None).unwrap();
        let mut prompts = Vec::new();
        for (text, turn) in [("turn 1", "turn-1"), ("turn 2", "turn-2")] {
            let prompt = daemon
                .ingest(
                    PendingEvent::new(
                        &key,
                        EventKind::UserMessage,
                        json!({"text": text}),
                        Source::Daemon,
                    )
                    .with_turn_id(Some(turn.into())),
                )
                .await
                .unwrap()
                .unwrap();
            prompts.push(prompt.seq);
            daemon
                .ingest(PendingEvent::new(
                    &key,
                    EventKind::AgentMessage,
                    json!({"text": format!("done {text}")}),
                    Source::Codex,
                ))
                .await
                .unwrap();
            daemon
                .ingest(
                    PendingEvent::new(&key, EventKind::TurnComplete, json!({}), Source::Codex)
                        .with_turn_id(Some(turn.into())),
                )
                .await
                .unwrap();
        }
        let sock = tmp.path().join(format!("{label}.sock"));
        let _srv = spawn_mock_codex_server(sock.clone(), mock).await;
        let _link = crate::codex_host::attach_test_link(
            Arc::clone(&daemon),
            uid.to_string(),
            thread,
            &sock,
            None,
        )
        .await;
        daemon
            .codex_history_mode(uid, &json!({"historyMode":"paginated"}))
            .await;
        (daemon, uid, prompts[0], prompts[1])
    }

    async fn rewind_offered(daemon: &Arc<Daemon>, uid: &str) -> bool {
        daemon
            .sessions()
            .await
            .unwrap()
            .into_iter()
            .find(|s| s.session_uid == uid)
            .unwrap()
            .rewind
            .available
    }

    /// **A Codex message is edited only at home (minor 92).** In a sandbox a Codex rewind would write a rollout file
    /// home's Codex never resumes from, so the run lists no prompt to edit and a preview or a rewind is refused in
    /// words, with nothing sent to Codex. Must-fail: without the sandbox rule both are offered and the rewind is
    /// applied.
    #[tokio::test]
    async fn a_codex_message_is_edited_only_at_home() {
        let tmp = TestDir::new("sbx");
        let mock = codex_mock("thr-1", &["turn-2", "turn-1"]);
        let (daemon, uid, _p1, p2) = codex_run_with_two_turns(
            &tmp,
            "rewind-codex-sandbox",
            "01CODEXSANDBX0000000000001",
            Arc::clone(&mock),
        )
        .await;
        assert!(rewind_offered(&daemon, uid).await, "offered at home");
        assert!(daemon
            .sandbox
            .set(crate::sandbox::Sandbox {
                session_uid: uid.into(),
                secret: "s3cret".into(),
            })
            .is_ok());
        let listed = daemon
            .sessions()
            .await
            .unwrap()
            .into_iter()
            .find(|s| s.session_uid == uid)
            .unwrap();
        assert!(
            !listed.rewind.available && listed.rewind.prompts.is_empty(),
            "{:?}",
            listed.rewind
        );
        let at_home = RewindResult::Refused {
            reason: CODEX_AT_HOME.into(),
        };
        assert_eq!(daemon.preview_rewind(uid, p2, 0).await, at_home);
        assert_eq!(
            daemon
                .execute_rewind(uid, "req-sandbox", p2, 0, "x".into(), None)
                .await,
            at_home
        );
        assert!(mock.lock().unwrap().reverted_before.is_empty());
        assert_eq!(daemon.store.rewind_epoch(uid).unwrap(), 0);
    }

    #[tokio::test]
    async fn codex_live_rewind_sends_the_edited_prompt_and_is_idempotent() {
        let tmp = TestDir::new("t");
        let mock = codex_mock("thr-1", &["turn-2", "turn-1"]);
        let (daemon, uid, p1, p2) = codex_run_with_two_turns(
            &tmp,
            "rewind-codex-e2e",
            "01CODEXREWIND0000000000001",
            Arc::clone(&mock),
        )
        .await;
        assert!(rewind_offered(&daemon, uid).await);

        // An empty edited prompt and a stale epoch are refused before anything changes.
        assert_eq!(
            daemon
                .execute_rewind(uid, "req-empty", p2, 0, "  \n".into(), None)
                .await,
            RewindResult::Refused {
                reason: "Type the message to send after the rewind.".into()
            }
        );
        assert!(matches!(
            daemon.execute_rewind(uid, "req-stale", p2, 7, "x".into(), None).await,
            RewindResult::Refused { ref reason } if reason.contains("another device")
        ));
        assert!(mock.lock().unwrap().reverted_before.is_empty());
        assert_eq!(daemon.store.rewind_epoch(uid).unwrap(), 0);

        let applied = daemon
            .execute_rewind(uid, "req-rewind-1", p2, 0, "better turn 2".into(), None)
            .await;
        match applied {
            RewindResult::Applied {
                rewind_epoch,
                cut,
                edited_prompt_sent,
                ..
            } => {
                assert_eq!(rewind_epoch, 1);
                assert_eq!(cut.from_seq, p2);
                assert!(edited_prompt_sent);
            }
            other => panic!("expected Applied, got {other:?}"),
        }
        assert_eq!(mock.lock().unwrap().reverted_before, vec!["turn-2"]);
        assert_eq!(mock.lock().unwrap().started_prompts, vec!["better turn 2"]);
        let notice = daemon
            .store
            .events_after(uid, 0, 100)
            .unwrap()
            .into_iter()
            .find(|e| e.payload["notification_type"] == json!(notice::REWOUND))
            .expect("the rewound notice is filed");
        assert_eq!(notice.payload["target_prompt_seq"], json!(p2));

        // Idempotent replay returns Duplicate; the same request_id for another prompt is refused.
        assert!(matches!(
            daemon
                .execute_rewind(uid, "req-rewind-1", p2, 0, "again".into(), None)
                .await,
            RewindResult::Duplicate {
                rewind_epoch: 1,
                ..
            }
        ));
        assert!(matches!(
            daemon
                .execute_rewind(uid, "req-rewind-1", p1, 1, "other".into(), None)
                .await,
            RewindResult::Refused { .. }
        ));
        assert_eq!(mock.lock().unwrap().started_prompts, vec!["better turn 2"]);
        let summary = daemon
            .sessions()
            .await
            .unwrap()
            .into_iter()
            .find(|s| s.session_uid == uid)
            .unwrap();
        assert_eq!(summary.rewind_epoch, 1);
    }

    /// **A live Codex rewind sets the thread to the mode the person chose at home before the edited turn (L15 class).**
    /// Codex in Full Access, a turn, then Default chosen at home and a second turn; a rewind to the first turn's prompt
    /// asks Codex, after its revert and before the edited turn, for Default's approval policy, sandbox and
    /// collaboration mode, and the run is then listed, and would resume, in Default. Must-fail: a rewind that leaves the
    /// live thread's settings as they are asks nothing, and its cut leaves Full Access the run's newest mode, listed and
    /// resumed.
    #[tokio::test]
    async fn a_live_codex_rewind_sets_the_thread_to_the_mode_chosen_at_home_before_the_edited_turn()
    {
        let tmp = TestDir::new("mode");
        let mock = codex_mock("thr-mode", &["turn-2", "turn-1"]);
        let daemon = test_daemon("rewind-codex-mode");
        let uid = "01CODEXREWINDMODE000000001";
        let key = SessionKey::new(uid, uid);
        let row = make_session_row(
            uid,
            tmp.path(),
            AgentKind::Codex,
            Lifecycle::Live,
            None,
            Some("thr-mode"),
        );
        daemon.store.begin_run(&row, uid, None, None).unwrap();
        let settings = |approval: &str, sandbox: &str| {
            PendingEvent::new(
                &key,
                EventKind::Other(protocol::facts::CODEX_SETTINGS.into()),
                json!({"model": "gpt-5.5", "effort": "medium", "approval_policy": approval,
                    "sandbox": sandbox, "collaboration_mode": "default", "model_provider": "openai"}),
                Source::Codex,
            )
        };
        let mut prompts = Vec::new();
        for (text, turn, (approval, sandbox)) in [
            ("turn 1", "turn-1", ("never", "dangerFullAccess")),
            ("turn 2", "turn-2", ("on-request", "workspaceWrite")),
        ] {
            daemon.ingest(settings(approval, sandbox)).await.unwrap();
            let prompt = daemon
                .ingest(
                    PendingEvent::new(
                        &key,
                        EventKind::UserMessage,
                        json!({"text": text}),
                        Source::Daemon,
                    )
                    .with_turn_id(Some(turn.into())),
                )
                .await
                .unwrap()
                .unwrap();
            prompts.push(prompt.seq);
            daemon
                .ingest(
                    PendingEvent::new(&key, EventKind::TurnComplete, json!({}), Source::Codex)
                        .with_turn_id(Some(turn.into())),
                )
                .await
                .unwrap();
        }
        let sock = tmp.path().join("mode.sock");
        let _srv = spawn_mock_codex_server(sock.clone(), Arc::clone(&mock)).await;
        let answered = json!({"model": "gpt-5.5", "reasoningEffort": "medium", "approvalPolicy": "on-request",
            "sandbox": {"type": "workspaceWrite"}, "collaborationMode": {"mode": "default"}});
        let _link = crate::codex_host::attach_test_link(
            Arc::clone(&daemon),
            uid.to_string(),
            "thr-mode".into(),
            &sock,
            Some(&answered),
        )
        .await;
        daemon
            .codex_history_mode(uid, &json!({"historyMode":"paginated"}))
            .await;

        let applied = daemon
            .execute_rewind(uid, "req-mode", prompts[0], 0, "better turn 1".into(), None)
            .await;
        assert!(
            matches!(
                applied,
                RewindResult::Applied {
                    edited_prompt_sent: true,
                    ..
                }
            ),
            "{applied:?}"
        );
        let asked = mock.lock().unwrap().asked.clone();
        let reverted = asked
            .iter()
            .position(|(method, _)| method == "thread/revert")
            .expect("the thread was reverted");
        let after: Vec<String> = asked[reverted + 1..]
            .iter()
            .map(|(method, params)| match method.as_str() {
                "thread/settings/update" => format!(
                    "{method} {}/{}/{}",
                    params["approvalPolicy"].as_str().unwrap_or("none"),
                    params["sandboxPolicy"]["type"].as_str().unwrap_or("none"),
                    params["collaborationMode"]["mode"]
                        .as_str()
                        .unwrap_or("none")
                ),
                _ => method.clone(),
            })
            .collect();
        let deadline = Instant::now() + Duration::from_secs(5);
        let listed = loop {
            let listed = daemon
                .sessions()
                .await
                .unwrap()
                .into_iter()
                .find(|s| s.session_uid == uid)
                .unwrap()
                .permission_mode
                .map(|fact| fact.value);
            if listed.as_deref() == Some("auto") || Instant::now() >= deadline {
                break listed;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        };
        let newest = daemon.store.newest_codex_settings(uid).unwrap();
        let resumed = crate::moves::codex_settings(&daemon, uid, newest)
            .await
            .map(|settings| format!("{}/{}", settings["approval_policy"], settings["sandbox"]));
        assert_eq!(
            (after, listed, resumed),
            (
                vec![
                    "thread/settings/update on-request/workspaceWrite/default".to_string(),
                    "turn/start".to_string()
                ],
                Some("auto".to_string()),
                Some(r#""on-request"/"workspaceWrite""#.to_string())
            ),
            "the edited turn, the list and the next resume all in the mode chosen at home"
        );
        assert_eq!(mock.lock().unwrap().started_prompts, vec!["better turn 1"]);
    }

    /// **A rewind a restart completes still sends the edited message, once.** ccd stopped after the provider
    /// rewound and before the cut was committed: startup commits it, and once the run's link is back the edited
    /// message the op kept goes as the next turn; a later startup sends nothing more.
    #[tokio::test]
    async fn a_rewind_recovered_after_a_restart_sends_its_edited_message_once() {
        let tmp = TestDir::new("t");
        let mock = codex_mock("thr-rec", &["turn-2", "turn-1"]);
        let (daemon, uid, _p1, p2) = codex_run_with_two_turns(
            &tmp,
            "rewind-codex-recover-edit",
            "01CODEXRECOVEREDIT00000001",
            Arc::clone(&mock),
        )
        .await;
        let last = daemon
            .store
            .events_after(uid, 0, 100)
            .unwrap()
            .last()
            .unwrap()
            .seq;
        let now = protocol::time::now_rfc3339();
        daemon
            .store
            .begin_rewind_op(
                "op-rec",
                uid,
                "req-rec",
                p2,
                RewindCut::new(p2, last).unwrap(),
                0,
                &now,
            )
            .unwrap();
        daemon
            .store
            .set_rewind_op_edited_prompt("op-rec", "better turn 2")
            .unwrap();
        daemon
            .store
            .update_rewind_op_state("op-rec", RewindOpState::ProviderRewound, None, &now)
            .unwrap();

        daemon.recover_rewinds_pre_attach().await;
        daemon.recover_rewinds_post_attach().await;
        assert_eq!(
            daemon.store.rewind_epoch(uid).unwrap(),
            1,
            "the cut is committed"
        );
        assert_eq!(mock.lock().unwrap().started_prompts, vec!["better turn 2"]);

        daemon.recover_rewinds_pre_attach().await;
        daemon.recover_rewinds_post_attach().await;
        assert_eq!(
            mock.lock().unwrap().started_prompts,
            vec!["better turn 2"],
            "sent once"
        );
    }

    #[tokio::test]
    async fn a_rewind_is_refused_while_a_turn_runs() {
        let tmp = TestDir::new("t");
        let mock = codex_mock("thr-busy", &["turn-3", "turn-2", "turn-1"]);
        let (daemon, uid, _p1, p2) = codex_run_with_two_turns(
            &tmp,
            "rewind-codex-busy",
            "01CODEXBUSY000000000000001",
            Arc::clone(&mock),
        )
        .await;
        let key = SessionKey::new(uid, uid);
        daemon
            .ingest(
                PendingEvent::new(
                    &key,
                    EventKind::UserMessage,
                    json!({"text": "turn 3"}),
                    Source::Daemon,
                )
                .with_turn_id(Some("turn-3".into())),
            )
            .await
            .unwrap();
        assert!(!rewind_offered(&daemon, uid).await);
        assert_eq!(
            daemon
                .execute_rewind(uid, "req-busy", p2, 0, "x".into(), None)
                .await,
            RewindResult::Refused {
                reason: BUSY.into()
            }
        );
        assert!(mock.lock().unwrap().reverted_before.is_empty());
        assert!(daemon
            .store
            .get_rewind_op_by_request(uid, "req-busy")
            .unwrap()
            .is_none());

        // A live Claude run is busy from its turn's start until the turn completes; an unknown
        // lifecycle is busy.
        let uid_c = "01CLAUDEBUSY00000000000001";
        let key_c = SessionKey::new(uid_c, uid_c);
        let mut row_c = make_session_row(
            uid_c,
            tmp.path(),
            AgentKind::Claude,
            Lifecycle::Live,
            Some("c-busy"),
            None,
        );
        daemon.store.begin_run(&row_c, uid_c, None, None).unwrap();
        daemon
            .ingest(PendingEvent::new(
                &key_c,
                EventKind::SessionStart,
                json!({}),
                Source::Sdk,
            ))
            .await
            .unwrap();
        assert!(daemon.is_busy_for_rewind(&row_c).await);
        daemon
            .ingest(PendingEvent::new(
                &key_c,
                EventKind::TurnComplete,
                json!({}),
                Source::Sdk,
            ))
            .await
            .unwrap();
        assert!(!daemon.is_busy_for_rewind(&row_c).await);
        row_c.lifecycle = Lifecycle::Unknown;
        assert!(daemon.is_busy_for_rewind(&row_c).await);
    }

    #[tokio::test]
    async fn codex_definitive_refusal_fails_cleanly_and_a_cursor_cycle_is_refused() {
        let tmp = TestDir::new("t");
        let mock = codex_mock("thr-rb", &["turn-2", "turn-1"]);
        mock.lock().unwrap().revert_error = Some((-32601, "Method not found".into()));
        let (daemon, uid, p1, _p2) = codex_run_with_two_turns(
            &tmp,
            "rewind-codex-refusal",
            "01CODEXREFUSAL000000000001",
            Arc::clone(&mock),
        )
        .await;

        let res = daemon
            .execute_rewind(uid, "req-rb-1", p1, 0, "x".into(), None)
            .await;
        assert!(matches!(res, RewindResult::Failed { .. }), "{res:?}");
        assert_eq!(daemon.store.rewind_epoch(uid).unwrap(), 0);
        assert_eq!(
            daemon
                .store
                .get_rewind_op_by_request(uid, "req-rb-1")
                .unwrap()
                .unwrap()
                .state,
            RewindOpState::Failed
        );

        // A duplicate pagination cursor is refused without looping.
        {
            let mut st = mock.lock().unwrap();
            st.revert_error = None;
            st.duplicate_cursor = true;
            st.turns_desc = vec!["turn-other-1".into(), "turn-other-2".into()];
        }
        let bad_cursor = daemon
            .execute_rewind(uid, "req-cursor", p1, 0, "x".into(), None)
            .await;
        assert!(
            matches!(
                bad_cursor,
                RewindResult::Refused { ref reason } if reason.contains("duplicate pagination cursor")
            ),
            "{bad_cursor:?}"
        );
        assert!(mock.lock().unwrap().reverted_before.is_empty());
    }

    #[tokio::test]
    async fn every_agent_but_claude_and_codex_is_refused() {
        let tmp = TestDir::new("t");
        let daemon = test_daemon("rewind-agy-refused");
        let uid = "01ACPREFUSED00000000000001";
        let key = SessionKey::new(uid, uid);
        let row = make_session_row(
            uid,
            tmp.path(),
            AgentKind::ANTIGRAVITY,
            Lifecycle::Exited,
            Some("acp-1"),
            None,
        );
        daemon
            .store
            .begin_run(
                &row,
                uid,
                Some(&dummy_start_json(AgentKind::ANTIGRAVITY, tmp.path())),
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
        assert!(!rewind_offered(&daemon, uid).await);
        assert_eq!(
            daemon
                .execute_rewind(uid, "req-acp", p1.seq, 0, "x".into(), None)
                .await,
            RewindResult::Refused {
                reason: "Only Claude and Codex sessions can be rewound.".into()
            }
        );
        assert!(daemon
            .store
            .get_prompt_checkpoint(uid, p1.seq)
            .unwrap()
            .is_none());
    }

    #[tokio::test]
    async fn two_stage_crash_recovery_handles_prepared_provider_rewound_and_codex_dispatched() {
        let tmp = TestDir::new("t");
        let daemon = test_daemon("rewind-recovery");
        let now = "2026-11-30T00:05:00Z";

        // Session A: `Prepared` -> `Failed`.
        let uid_a = "01RECOVERA0000000000000001";
        let key_a = SessionKey::new(uid_a, uid_a);
        daemon
            .store
            .begin_run(
                &make_session_row(
                    uid_a,
                    tmp.path(),
                    AgentKind::Claude,
                    Lifecycle::Exited,
                    Some("ca"),
                    None,
                ),
                uid_a,
                None,
                None,
            )
            .unwrap();
        daemon
            .store
            .append_event(&PendingEvent::new(
                &key_a,
                EventKind::UserMessage,
                json!({"text":"a"}),
                Source::Daemon,
            ))
            .unwrap();
        daemon
            .store
            .begin_rewind_op(
                "op-prep",
                uid_a,
                "req-prep",
                1,
                RewindCut::new(1, 1).unwrap(),
                0,
                now,
            )
            .unwrap();

        // Session B: `ProviderRewound` -> `Committed` + cut-aware `session_facts` rebuilt.
        let uid_b = "01RECOVERB0000000000000002";
        let key_b = SessionKey::new(uid_b, uid_b);
        daemon
            .store
            .begin_run(
                &make_session_row(
                    uid_b,
                    tmp.path(),
                    AgentKind::Claude,
                    Lifecycle::Exited,
                    Some("cb"),
                    None,
                ),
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
                RewindCut::new(p_b.seq, m_b.seq).unwrap(),
                0,
                now,
            )
            .unwrap();
        daemon
            .store
            .update_rewind_op_state("op-prov", RewindOpState::ProviderRewound, None, now)
            .unwrap();

        // Session D: Codex `Prepared` with `codex_revert_dispatched: true` -> skipped by
        // pre_attach, then confirmed `Applied` by post_attach.
        let uid_d = "01RECOVERD0000000000000004";
        let key_d = SessionKey::new(uid_d, uid_d);
        daemon
            .store
            .begin_run(
                &make_session_row(
                    uid_d,
                    tmp.path(),
                    AgentKind::Codex,
                    Lifecycle::Live,
                    None,
                    Some("thr-d"),
                ),
                uid_d,
                None,
                None,
            )
            .unwrap();
        daemon
            .store
            .append_event(&PendingEvent::new(
                &key_d,
                EventKind::UserMessage,
                json!({"text":"d1"}),
                Source::Daemon,
            ))
            .unwrap();
        daemon
            .store
            .append_event(&PendingEvent::new(
                &key_d,
                EventKind::UserMessage,
                json!({"text":"d2"}),
                Source::Daemon,
            ))
            .unwrap();
        daemon
            .store
            .begin_rewind_op(
                "op-codex-d",
                uid_d,
                "req-codex-d",
                2,
                RewindCut::new(2, 2).unwrap(),
                0,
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
            .set_rewind_op_provider_state("op-codex-d", &codex_state_json, now)
            .unwrap();

        daemon.recover_rewinds_pre_attach().await;

        assert_eq!(
            daemon
                .store
                .get_rewind_op("op-prep")
                .unwrap()
                .unwrap()
                .state,
            RewindOpState::Failed
        );
        assert_eq!(
            daemon
                .store
                .get_rewind_op("op-prov")
                .unwrap()
                .unwrap()
                .state,
            RewindOpState::Committed
        );
        let facts_b = daemon.store.session_facts(uid_b).unwrap();
        assert_eq!(
            facts_b.model.as_ref().map(|f| f.value.as_str()),
            Some("claude-sonnet-4-6"),
            "cut-aware session_facts must restore pre-cut model"
        );
        assert_eq!(
            daemon
                .store
                .get_rewind_op("op-codex-d")
                .unwrap()
                .unwrap()
                .state,
            RewindOpState::Prepared,
            "a dispatched Codex op waits for its link"
        );

        // A live mock Codex link where `turn-2` is gone and `turn-1` is the tip -> Applied.
        let sock_d = tmp.path().join("codex-d.sock");
        let _srv_d =
            spawn_mock_codex_server(sock_d.clone(), codex_mock("thr-d", &["turn-1"])).await;
        let _link_d = crate::codex_host::attach_test_link(
            Arc::clone(&daemon),
            uid_d.to_string(),
            "thr-d".into(),
            &sock_d,
            None,
        )
        .await;

        daemon.recover_rewinds_post_attach().await;

        assert_eq!(
            daemon
                .store
                .get_rewind_op("op-codex-d")
                .unwrap()
                .unwrap()
                .state,
            RewindOpState::Committed
        );
        assert_eq!(daemon.store.rewind_epoch(uid_d).unwrap(), 1);
    }

    #[tokio::test]
    async fn codex_post_attach_recovery_unapplied_fails_the_op() {
        let tmp = TestDir::new("codex-unapplied");
        let uid = "01CODEXUNAPPLIED0000000001";
        let key = SessionKey::new(uid, uid);
        let daemon = test_daemon("rewind-codex-unapplied");
        let now = "2026-11-30T00:06:00Z";
        daemon
            .store
            .begin_run(
                &make_session_row(
                    uid,
                    tmp.path(),
                    AgentKind::Codex,
                    Lifecycle::Live,
                    None,
                    Some("thr-u"),
                ),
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
                RewindCut::new(1, 1).unwrap(),
                0,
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
            .set_rewind_op_provider_state("op-unapplied", &pstate, now)
            .unwrap();

        // The live mock Codex still reports `turn-1` present -> Unapplied.
        let sock = tmp.path().join("codex-u.sock");
        let _srv = spawn_mock_codex_server(sock.clone(), codex_mock("thr-u", &["turn-1"])).await;
        let _link = crate::codex_host::attach_test_link(
            Arc::clone(&daemon),
            uid.to_string(),
            "thr-u".into(),
            &sock,
            None,
        )
        .await;

        daemon.recover_rewinds_post_attach().await;

        assert_eq!(
            daemon
                .store
                .get_rewind_op("op-unapplied")
                .unwrap()
                .unwrap()
                .state,
            RewindOpState::Failed
        );
        assert_eq!(daemon.store.rewind_epoch(uid).unwrap(), 0);
    }

    #[tokio::test]
    async fn begin_rewind_relaunch_admits_stopped_hosted_run() {
        let tmp = TestDir::new("rewind-relaunch-stopped");
        let daemon = test_daemon("rewind-stopped-relaunch");
        let uid = "01CLAUDESTOPPED00000000001";
        let key = SessionKey::new(uid, uid);
        let row = make_session_row(
            uid,
            tmp.path(),
            AgentKind::Claude,
            Lifecycle::Exited,
            None, // Even with claude_session_id == None, rewind relaunch must work.
            None,
        );
        let start_json = dummy_start_json(AgentKind::Claude, tmp.path());
        daemon
            .store
            .begin_run(&row, uid, Some(&start_json), None)
            .unwrap();
        // A `"Stopped"` SessionEnd: standard `begin_claude_relaunch` rejects this.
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
    }

    #[tokio::test]
    async fn round1_regressions_security_turn1_fresh_pre_cut_facts_and_the_rewound_notice() {
        let tmp = TestDir::new("round1-reg");
        let daemon = test_daemon("rewind-round1-reg");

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
        assert_eq!(
            read_claude_prompt_parent_in_file(&evil_jsonl, "u-flag"),
            None
        );
        assert_eq!(
            read_claude_prompt_parent_in_file(&evil_jsonl, "u-dot"),
            None
        );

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
            tmp.path(),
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
                .resolve_claude_rewind_plan(&row_h, &cp_h)
                .await
                .unwrap(),
            ClaudeRewindPlan::Fresh,
            "Turn #1 with preceding hook entry must resolve to Fresh"
        );

        // 3. `session_facts_before` excludes settings changed at or after the target prompt.
        let uid_f = "01FACTSBEFORE0000000000001";
        let key_f = SessionKey::new(uid_f, uid_f);
        daemon
            .store
            .begin_run(
                &make_session_row(
                    uid_f,
                    tmp.path(),
                    AgentKind::Claude,
                    Lifecycle::Exited,
                    Some("cf"),
                    None,
                ),
                uid_f,
                None,
                None,
            )
            .unwrap();
        daemon
            .store
            .append_event(&PendingEvent::new(
                &key_f,
                EventKind::SessionStart,
                json!({"model": "claude-sonnet-4-6"}),
                Source::Sdk,
            ))
            .unwrap();
        let target_p = daemon
            .store
            .append_event(&PendingEvent::new(
                &key_f,
                EventKind::UserMessage,
                json!({"text": "target prompt to cut"}),
                Source::Daemon,
            ))
            .unwrap()
            .unwrap();
        daemon
            .store
            .append_event(&PendingEvent::new(
                &key_f,
                EventKind::SessionStart,
                json!({"model": "post-cut-model"}),
                Source::Sdk,
            ))
            .unwrap();
        let pre_facts = daemon
            .db
            .session_facts_before(uid_f.to_string(), target_p.seq)
            .await
            .unwrap();
        assert_eq!(
            pre_facts.model.as_ref().map(|f| f.value.as_str()),
            Some("claude-sonnet-4-6")
        );

        // 4. finalize_provider_rewound_op files `"notification_type": notice::REWOUND`.
        let now = "2026-11-30T01:00:00Z";
        let uid_cx = "01CODEXCARD000000000000001";
        let key_cx = SessionKey::new(uid_cx, uid_cx);
        daemon
            .store
            .begin_run(
                &make_session_row(
                    uid_cx,
                    tmp.path(),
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
        let prompt_cx = daemon
            .ingest(PendingEvent::new(
                &key_cx,
                EventKind::UserMessage,
                json!({"text": "the turn rewound to"}),
                Source::Daemon,
            ))
            .await
            .unwrap()
            .unwrap();
        daemon
            .store
            .begin_rewind_op(
                "op-cx-notice",
                uid_cx,
                "req-cx-notice",
                prompt_cx.seq,
                RewindCut::new(prompt_cx.seq, prompt_cx.seq).unwrap(),
                0,
                now,
            )
            .unwrap();
        daemon
            .store
            .update_rewind_op_state("op-cx-notice", RewindOpState::ProviderRewound, None, now)
            .unwrap();
        daemon
            .finalize_provider_rewound_op("op-cx-notice")
            .await
            .unwrap();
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
    async fn round2_hung_starting_host_deferred_then_stopped_and_failed_on_recovery() {
        let tmp = TestDir::new("round2-hung-starting");
        let uid = "01HUNGSTART000000000000001";
        let key = SessionKey::new(uid, uid);
        let daemon = test_daemon("rewind-hung-starting");
        let prior_start = dummy_start_json(AgentKind::Claude, tmp.path());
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

        // `begin_rewind_relaunch` writes a new `rewind:<op_id>` start line and moves the session
        // to `Lifecycle::Starting`.
        let rewind_start_uuid = "rewind:op-hung-starting";
        let rewind_start = serde_json::to_string(&ToHost::Start {
            uuid: rewind_start_uuid.into(),
            options: StartOptions {
                agent: AgentKind::Claude,
                cwd: tmp.path().to_string_lossy().into_owned(),
                claude_path: "/usr/bin/true".into(),
                permission_mode: None,
                trust: Trust::Trusted,
                resume: Some("orig-sid".into()),
                resume_session_at: Some("u-prev".into()),
                fork_session: true,
                enable_file_checkpointing: false,
                model: None,
                model_providers: Vec::new(),
                served_models: Vec::new(),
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

        // A real detached sleeper process in its own session/process group so `stop_group` can
        // signal it without touching the test runner's process group.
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

        // The interrupted `Prepared` rewind op pointing at `rewind_start_uuid`.
        let now = "2026-11-30T02:00:00Z";
        daemon
            .store
            .begin_rewind_op(
                "op-hung-starting",
                uid,
                "req-hung-starting",
                1,
                RewindCut::new(1, 1).unwrap(),
                0,
                now,
            )
            .unwrap();
        let pstate = serde_json::to_string(&PersistedProviderState::Claude {
            restored_files: 0,
            launched_start_uuid: Some(rewind_start_uuid.into()),
            prior_start_json: Some(prior_start.clone()),
        })
        .unwrap();
        daemon
            .store
            .set_rewind_op_provider_state("op-hung-starting", &pstate, now)
            .unwrap();

        // Public `claude_host::stop_run` MUST still refuse `Lifecycle::Starting`.
        assert!(matches!(
            claude_host::stop_run(&daemon, uid).await,
            StopRunResult::Refused { .. }
        ));

        // Stage 1 recovery defers the op while its Starting host is alive.
        daemon.recover_rewinds_pre_attach().await;
        assert_eq!(
            daemon
                .store
                .get_rewind_op("op-hung-starting")
                .unwrap()
                .unwrap()
                .state,
            RewindOpState::Prepared,
            "Stage 1 must defer Starting+Alive host to Stage 2"
        );

        // Stage 2 waits out the settle window, aborts the hung Starting host via
        // `stop_hosted_for_rewind(..., allow_starting = true)`, restores `prior_start`, and fails
        // the op.
        daemon.recover_rewinds_post_attach().await;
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
            RewindOpState::Failed
        );
        assert_eq!(daemon.store.rewind_epoch(uid).unwrap(), 0);
        assert_eq!(
            daemon.store.hosted_rewind_info(uid).unwrap().unwrap().start,
            prior_start,
            "prior run_hosts.start must be restored after aborted rewind launch"
        );
    }

    #[tokio::test]
    async fn round2_post_rewind_claude_relaunch_survives_transient_failure_and_restores_prior_start(
    ) {
        let tmp = TestDir::new("round2-relaunch");
        let daemon = test_daemon("rewind-relaunch-resilience");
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
                enable_file_checkpointing: false,
                model: None,
                model_providers: Vec::new(),
                served_models: Vec::new(),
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
                RewindCut::new(p2.seq, p2.seq).unwrap(),
                0,
                now,
            )
            .unwrap();
        daemon
            .store
            .update_rewind_op_state("op-1", RewindOpState::ProviderRewound, None, now)
            .unwrap();
        daemon.store.commit_rewind_op_with_cut("op-1", now).unwrap();
        assert_eq!(
            daemon
                .store
                .get_session(uid)
                .unwrap()
                .unwrap()
                .claude_session_id,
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
                enable_file_checkpointing: false,
                model: None,
                model_providers: Vec::new(),
                served_models: Vec::new(),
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
        let still_ok =
            daemon.store.claude_relaunch(uid).unwrap().expect(
                "transient failure of first post-rewind relaunch must not brick the session",
            );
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
                enable_file_checkpointing: false,
                model: None,
                model_providers: Vec::new(),
                served_models: Vec::new(),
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
