//! Provider-agnostic skill discovery, editing and cross-agent dispatch.
//!
//! Skills follow the open `SKILL.md` directory layout (`<root>/<slug>/SKILL.md`, with optional
//! companion files such as `scripts/` or `references/`). Discovery merges personal and trusted
//! project directories across `.agents/skills`, Claude Code, Codex and Antigravity along with a
//! session's runtime-reported commands. Newly created skills are stored under `.agents/skills` so
//! they work across providers without symlinks; existing skills are tuned in place.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::ffi::{CStr, CString, OsString};
use std::fs::File;
use std::io::{Read, Write};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::ffi::OsStrExt;
use std::path::{Component, Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

use protocol::agent::AgentKind;
use protocol::host::{ToHost, Trust};
use protocol::ws::{
    ClientMessage, FolderAnswer, ServerMessage, SkillDocument, SkillScope, SkillSummary,
};
use ring::digest::{Context as Sha256Context, SHA256};
use tokio::sync::Semaphore;

use crate::state::Daemon;
use crate::store::HostedStartTrust;

/// Maximum size of one `SKILL.md` file (bytes).
pub(crate) const MAX_SKILL_BYTES: usize = 64 * 1024;
/// Maximum byte length of a skill description.
const MAX_DESCRIPTION_BYTES: usize = 1024;
/// Maximum byte length of a skill argument hint.
const MAX_ARGUMENT_HINT_BYTES: usize = 256;
/// Maximum byte length of an expanded bridged skill prompt (prevents `$ARGUMENTS` amplification).
const MAX_EXPANDED_PROMPT_BYTES: usize = MAX_SKILL_BYTES + 16 * 1024;
/// Maximum directory entries inspected per skill root.
const MAX_ENTRIES_PER_ROOT: usize = 500;
/// Maximum skills returned in one `SkillsList` frame.
const MAX_RETURNED_SKILLS: usize = 200;
/// Maximum companion files listed per skill detail response.
const MAX_COMPANION_FILES: usize = 50;
/// Maximum total entries visited while collecting companions for one skill.
const MAX_COMPANION_VISITED: usize = 256;
/// Maximum directory recursion depth when listing companion files.
const MAX_COMPANION_DEPTH: usize = 4;
/// Maximum directory recursion depth permitted when deleting a skill directory.
const MAX_DELETE_DEPTH: usize = MAX_COMPANION_DEPTH + 4;
/// Maximum total entries permitted inside a skill directory being deleted.
const MAX_DELETE_ENTRIES: usize = MAX_ENTRIES_PER_ROOT * 4;
/// Maximum concurrent skill RPCs executing on blocking threads.
const MAX_CONCURRENT_SKILL_RPCS: usize = 8;
/// Timeout for git metadata probes during project trust verification.
const TRUST_GIT_TIMEOUT: Duration = Duration::from_secs(3);

/// Serializes on-disk skill mutations (`SaveSkill` / `DeleteSkill`) to prevent lost updates and
/// concurrent edit/delete races.
fn mutation_lock() -> &'static Mutex<()> {
    static LOCK: OnceLock<Mutex<()>> = OnceLock::new();
    LOCK.get_or_init(|| Mutex::new(()))
}

/// Bounds concurrent WebSocket skill RPC tasks so pipelined frames cannot exhaust the blocking pool.
fn rpc_semaphore() -> &'static Semaphore {
    static SEM: OnceLock<Semaphore> = OnceLock::new();
    SEM.get_or_init(|| Semaphore::new(MAX_CONCURRENT_SKILL_RPCS))
}

/// Built-in slash commands and control aliases that a user-created skill may not shadow.
const RESERVED_SLUGS: &[&str] = &[
    "skill",
    "skills",
    "model",
    "effort",
    "compact",
    "clear",
    "reset",
    "new",
    "diff",
    "status",
    "help",
    "rewind",
    "cost",
    "usage",
    "mcp",
    "config",
    "permissions",
    "init",
    "login",
    "logout",
    "doctor",
    "exit",
    "quit",
];

/// Top-level frontmatter keys that alter tool or hook authority in provider runtimes.
const PRIVILEGED_KEYS: &[&str] = &[
    "allowed-tools",
    "hooks",
    "permission-mode",
    "context",
    "agent",
];

/// Closed allowlist of filesystem roots from which skills may be read or written.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum RootKind {
    Agents,
    Claude,
    Codex,
    GeminiAntigravity,
    Gemini,
}

impl RootKind {
    fn as_str(self) -> &'static str {
        match self {
            Self::Agents => "agents",
            Self::Claude => "claude",
            Self::Codex => "codex",
            Self::GeminiAntigravity => "gemini_antigravity",
            Self::Gemini => "gemini",
        }
    }

    fn parse(raw: &str) -> Option<Self> {
        match raw {
            "agents" => Some(Self::Agents),
            "claude" => Some(Self::Claude),
            "codex" => Some(Self::Codex),
            "gemini_antigravity" => Some(Self::GeminiAntigravity),
            "gemini" => Some(Self::Gemini),
            _ => None,
        }
    }

    /// Relative path components from the home directory (for personal roots) or project directory
    /// (for project roots). None when a root does not exist in that scope.
    fn relative_components(self, scope: SkillScope) -> Option<&'static [&'static str]> {
        match (scope, self) {
            (SkillScope::Personal, Self::Agents) => Some(&[".agents", "skills"]),
            (SkillScope::Personal, Self::Claude) => Some(&[".claude", "skills"]),
            (SkillScope::Personal, Self::Codex) => Some(&[".codex", "skills"]),
            (SkillScope::Personal, Self::GeminiAntigravity) => {
                Some(&[".gemini", "antigravity", "skills"])
            }
            (SkillScope::Personal, Self::Gemini) => Some(&[".gemini", "skills"]),
            (SkillScope::Project, Self::Agents) => Some(&[".agents", "skills"]),
            (SkillScope::Project, Self::Claude) => Some(&[".claude", "skills"]),
            (SkillScope::Project, Self::Codex) => Some(&[".codex", "skills"]),
            (SkillScope::Project, Self::Gemini) => Some(&[".gemini", "skills"]),
            (SkillScope::Project, Self::GeminiAntigravity) => None,
            (SkillScope::Runtime, _) => None,
        }
    }

    /// Precedence rank within a scope: lower wins. Shared `.agents/skills` always wins first,
    /// followed by the active session's native root (if any), then the remaining roots in
    /// deterministic order.
    fn rank(self, agent: Option<&AgentKind>) -> u8 {
        if self == Self::Agents {
            return 0;
        }
        let native = matches!(
            (agent, self),
            (Some(AgentKind::Claude), Self::Claude)
                | (Some(AgentKind::Codex), Self::Codex)
                | (
                    Some(AgentKind::Antigravity),
                    Self::GeminiAntigravity | Self::Gemini
                )
        );
        if native {
            return if self == Self::GeminiAntigravity {
                1
            } else {
                2
            };
        }
        match self {
            Self::Agents => 0,
            Self::Claude => 3,
            Self::Codex => 4,
            Self::GeminiAntigravity => 5,
            Self::Gemini => 6,
        }
    }
}

/// Parsed opaque skill identifier: exact 3-part `<scope>:<root>:<slug>`.
#[derive(Debug, Clone, PartialEq, Eq)]
enum ParsedSkillId {
    Disk {
        scope: SkillScope,
        root: RootKind,
        slug: String,
    },
    Runtime {
        provider: String,
        name: String,
    },
}

impl ParsedSkillId {
    fn parse(raw: &str) -> Option<Self> {
        let mut parts = raw.split(':');
        let scope_str = parts.next()?;
        let root_str = parts.next()?;
        let rest = parts.next()?;
        if scope_str == "runtime" {
            // Runtime commands (such as Claude `plugin:skill`) may contain `:` in their name.
            let name = raw.strip_prefix(&format!("runtime:{root_str}:"))?;
            if root_str.is_empty() || name.is_empty() || name.len() > 128 {
                return None;
            }
            return Some(Self::Runtime {
                provider: root_str.to_string(),
                name: name.to_string(),
            });
        }
        if parts.next().is_some() {
            return None;
        }
        let scope = match scope_str {
            "personal" => SkillScope::Personal,
            "project" => SkillScope::Project,
            _ => return None,
        };
        let root = RootKind::parse(root_str)?;
        if !is_valid_slug(rest) || RESERVED_SLUGS.contains(&rest) {
            return None;
        }
        Some(Self::Disk {
            scope,
            root,
            slug: rest.to_string(),
        })
    }

    fn disk_id(scope: SkillScope, root: RootKind, slug: &str) -> String {
        let prefix = match scope {
            SkillScope::Personal => "personal",
            SkillScope::Project => "project",
            SkillScope::Runtime => "runtime",
        };
        format!("{prefix}:{}:{slug}", root.as_str())
    }
}

/// Captured environment inputs resolved on the caller thread before entering `spawn_blocking`.
#[derive(Debug, Clone)]
pub(crate) struct SkillEnv {
    pub(crate) home: PathBuf,
    pub(crate) claude_config_dir: Option<PathBuf>,
    pub(crate) codex_home: Option<PathBuf>,
}

impl SkillEnv {
    /// Captures home and optional `CLAUDE_CONFIG_DIR` / `CODEX_HOME` overrides from `environment`.
    /// Relative, empty, or `..`-containing overrides are ignored so launchd never resolves outside
    /// explicit absolute paths.
    pub(crate) fn from_env(environment: &HashMap<OsString, OsString>) -> Self {
        let home = abs_env_dir(environment, "HOME").unwrap_or_else(protocol::home_dir);
        let claude_config_dir = abs_env_dir(environment, "CLAUDE_CONFIG_DIR");
        let codex_home = abs_env_dir(environment, "CODEX_HOME");
        Self {
            home,
            claude_config_dir,
            codex_home,
        }
    }

    fn personal_root_base(&self, root: RootKind) -> (&Path, &'static [&'static str]) {
        match root {
            RootKind::Claude => match self.claude_config_dir.as_deref() {
                Some(dir) => (dir, &["skills"]),
                None => (&self.home, &[".claude", "skills"]),
            },
            RootKind::Codex => match self.codex_home.as_deref() {
                Some(dir) => (dir, &["skills"]),
                None => (&self.home, &[".codex", "skills"]),
            },
            _ => (
                &self.home,
                root.relative_components(SkillScope::Personal)
                    .unwrap_or(&[]),
            ),
        }
    }
}

fn abs_env_dir(environment: &HashMap<OsString, OsString>, key: &str) -> Option<PathBuf> {
    let val = environment.get(std::ffi::OsStr::new(key))?;
    if val.is_empty() {
        return None;
    }
    let path = PathBuf::from(val);
    if !path.is_absolute() || path.components().any(|c| matches!(c, Component::ParentDir)) {
        return None;
    }
    Some(path)
}

/// Validates a skill slug: lowercase ASCII alphanumeric + hyphens, 1..=64 chars, starting with
/// alphanumeric and not colliding with reserved control commands.
pub(crate) fn validate_slug(raw: &str) -> Result<String, String> {
    let slug = raw.trim();
    if !is_valid_slug(slug) {
        return Err(
            "Skill names must be 1–64 lowercase letters, numbers, or hyphens starting with a letter or number."
                .into(),
        );
    }
    if RESERVED_SLUGS.contains(&slug) {
        return Err(format!(
            "/{slug} is a built-in command and cannot be used as a skill name."
        ));
    }
    Ok(slug.to_string())
}

fn is_valid_slug(slug: &str) -> bool {
    let bytes = slug.as_bytes();
    if bytes.is_empty() || bytes.len() > 64 {
        return false;
    }
    if !(bytes[0].is_ascii_lowercase() || bytes[0].is_ascii_digit()) {
        return false;
    }
    bytes
        .iter()
        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || *b == b'-')
}

/// Runtime command reported by an active session (Claude `commands`, Antigravity
/// `available_commands_update`).
#[derive(Debug, Clone)]
pub(crate) struct RuntimeCommand {
    pub(crate) name: String,
    pub(crate) description: String,
    pub(crate) argument_hint: Option<String>,
}

/// Result of resolving a typed message for skill dispatch.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct SkillDispatch {
    /// Text sent to the agent (either native `/<name> [args]` or bridged `SKILL.md` prompt, with
    /// any `Attached:` lines re-appended).
    pub(crate) wire_text: String,
    /// Clean human-facing prompt recorded in `person_row` (`/<name> [args]` + any `Attached:`
    /// lines).
    pub(crate) display_text: String,
    /// Skill name recorded as `command` on `person_row`.
    pub(crate) slug: String,
    /// True when `wire_text` was bridged from `SKILL.md` rather than passed natively.
    pub(crate) bridged: bool,
}

/// Project context resolved for a skill RPC or session prompt.
#[derive(Debug, Clone)]
struct ProjectContext {
    project_path: Option<PathBuf>,
    project_trusted: bool,
    agent: Option<AgentKind>,
    runtime_commands: Vec<RuntimeCommand>,
    commands_at: Option<String>,
}

/// Handles `ListSkills`, `GetSkill`, `SaveSkill`, and `DeleteSkill` off the WebSocket loop.
pub(crate) async fn answer(daemon: &Arc<Daemon>, message: ClientMessage) -> ServerMessage {
    let Ok(_permit) = rpc_semaphore().acquire().await else {
        return refused(
            String::new(),
            "failed",
            "Skill service is shutting down.".into(),
            None,
        );
    };
    // Capture environment on the async worker BEFORE entering `spawn_blocking` (which does not
    // carry `READING_ENV` thread-local state in tests).
    let env = SkillEnv::from_env(&crate::start_session::phone_environment());
    match message {
        ClientMessage::ListSkills {
            request_id,
            session_uid,
            project_path,
        } => {
            let ctx =
                resolve_context(daemon, session_uid.as_deref(), project_path.as_deref()).await;
            let req = request_id.clone();
            match tokio::task::spawn_blocking(move || list_skills_blocking(&env, &ctx)).await {
                Ok(list) => ServerMessage::SkillsList {
                    request_id: req,
                    skills: list.skills,
                    project_trusted: list.project_trusted,
                    project_path: list.project_path,
                    scanned_at: protocol::time::now_rfc3339(),
                    truncated: list.truncated,
                },
                Err(err) => refused(req, "failed", format!("Could not scan skills: {err}"), None),
            }
        }
        ClientMessage::GetSkill {
            request_id,
            id,
            session_uid,
            project_path,
        } => {
            let ctx =
                resolve_context(daemon, session_uid.as_deref(), project_path.as_deref()).await;
            let req = request_id.clone();
            match tokio::task::spawn_blocking(move || get_skill_blocking(&env, &ctx, &id)).await {
                Ok(Ok(skill)) => ServerMessage::SkillDetail {
                    request_id: req,
                    skill,
                },
                Ok(Err((code, msg))) => refused(req, code, msg, None),
                Err(err) => refused(req, "failed", format!("Could not read skill: {err}"), None),
            }
        }
        ClientMessage::SaveSkill {
            request_id,
            id,
            scope,
            name,
            description,
            argument_hint,
            instructions,
            expected_sha256,
            session_uid,
            project_path,
        } => {
            if let Err((code, msg)) =
                validate_save_bounds(&description, argument_hint.as_deref(), &instructions)
            {
                return refused(request_id, code, msg, None);
            }
            let ctx =
                resolve_context(daemon, session_uid.as_deref(), project_path.as_deref()).await;
            let req = request_id.clone();
            let input = SaveInput {
                id,
                scope,
                name,
                description,
                argument_hint,
                instructions,
                expected_sha256,
            };
            match tokio::task::spawn_blocking(move || {
                save_skill_blocking(&env, &ctx, input)?;
                Ok::<_, SaveFailure>(list_skills_blocking(&env, &ctx))
            })
            .await
            {
                Ok(Ok(list)) => ServerMessage::SkillsList {
                    request_id: req,
                    skills: list.skills,
                    project_trusted: list.project_trusted,
                    project_path: list.project_path,
                    scanned_at: protocol::time::now_rfc3339(),
                    truncated: list.truncated,
                },
                Ok(Err(SaveFailure {
                    code,
                    message,
                    current,
                })) => refused(req, code, message, current.map(|doc| *doc)),
                Err(err) => refused(req, "failed", format!("Could not save skill: {err}"), None),
            }
        }
        ClientMessage::DeleteSkill {
            request_id,
            id,
            expected_sha256,
            session_uid,
            project_path,
        } => {
            let ctx =
                resolve_context(daemon, session_uid.as_deref(), project_path.as_deref()).await;
            let req = request_id.clone();
            match tokio::task::spawn_blocking(move || {
                delete_skill_blocking(&env, &ctx, &id, &expected_sha256)?;
                Ok::<_, SaveFailure>(list_skills_blocking(&env, &ctx))
            })
            .await
            {
                Ok(Ok(list)) => ServerMessage::SkillsList {
                    request_id: req,
                    skills: list.skills,
                    project_trusted: list.project_trusted,
                    project_path: list.project_path,
                    scanned_at: protocol::time::now_rfc3339(),
                    truncated: list.truncated,
                },
                Ok(Err(SaveFailure {
                    code,
                    message,
                    current,
                })) => refused(req, code, message, current.map(|doc| *doc)),
                Err(err) => refused(
                    req,
                    "failed",
                    format!("Could not delete skill: {err}"),
                    None,
                ),
            }
        }
        _ => refused(
            String::new(),
            "bad_request",
            "unexpected skill message".into(),
            None,
        ),
    }
}

fn validate_save_bounds(
    description: &str,
    argument_hint: Option<&str>,
    instructions: &str,
) -> Result<(), (&'static str, String)> {
    if description.trim().len() > MAX_DESCRIPTION_BYTES {
        return Err((
            "too_large",
            format!("Description exceeds the {MAX_DESCRIPTION_BYTES}-byte limit."),
        ));
    }
    if argument_hint.is_some_and(|h| h.trim().len() > MAX_ARGUMENT_HINT_BYTES) {
        return Err((
            "too_large",
            format!("Argument hint exceeds the {MAX_ARGUMENT_HINT_BYTES}-byte limit."),
        ));
    }
    if instructions.len() > MAX_SKILL_BYTES {
        return Err(("too_large", "Skill exceeds the 64 KiB size limit.".into()));
    }
    Ok(())
}

fn refused(
    request_id: String,
    code: impl Into<String>,
    message: String,
    current: Option<SkillDocument>,
) -> ServerMessage {
    ServerMessage::SkillRefused {
        request_id,
        code: code.into(),
        message,
        current,
    }
}

/// Resolves whether a user message invokes a discovered skill and prepares the wire + display text.
///
/// Returns `None` when the text is ordinary prose, a bare `/skill`, or a built-in command.
/// Attachments (`Attached:\n...`) are split out before parsing and re-appended afterward so file
/// paths are never spliced into `$ARGUMENTS`.
pub(crate) async fn resolve_invocation(
    daemon: &Arc<Daemon>,
    session_uid: Option<&str>,
    cwd: Option<&str>,
    agent: AgentKind,
    session_trust: Option<Trust>,
    raw_text: &str,
) -> Option<SkillDispatch> {
    let (words, attached_paths) = crate::uploads::split_attached(raw_text);
    let parsed = parse_invocation(words)?;
    let env = SkillEnv::from_env(&crate::start_session::phone_environment());

    let is_first_turn = session_uid.is_none();
    let mut ctx = if let Some(uid) = session_uid {
        resolve_context(daemon, Some(uid), None).await
    } else {
        let project_trusted =
            if session_trust == Some(Trust::NotTrusted) || agent == AgentKind::Antigravity {
                false
            } else if let Some(dir) = cwd {
                is_path_trusted(daemon, Path::new(dir)).await
            } else {
                false
            };
        let canonical = cwd.and_then(|dir| std::fs::canonicalize(dir).ok());
        ProjectContext {
            project_path: if project_trusted { canonical } else { None },
            project_trusted,
            agent: Some(agent.clone()),
            runtime_commands: Vec::new(),
            commands_at: None,
        }
    };
    if session_trust == Some(Trust::NotTrusted) {
        ctx.project_trusted = false;
        ctx.project_path = None;
    }
    ctx.agent = Some(agent.clone());

    let attached_owned: Vec<PathBuf> = attached_paths.into_iter().map(PathBuf::from).collect();

    tokio::task::spawn_blocking(move || {
        resolve_invocation_blocking(&env, &ctx, agent, is_first_turn, &parsed, &attached_owned)
    })
    .await
    .ok()
    .flatten()
}

#[derive(Debug, Clone)]
struct ParsedInvocation {
    /// Lowercased command/slug for matching.
    slug_lower: String,
    /// Original casing typed by the person (preserved for mixed-case runtime commands).
    raw_name: String,
    /// Whether the user invoked via explicit `/skill <name>` prefix.
    explicit_skill_prefix: bool,
    args: String,
}

/// Parses `/skill <slug> [args]` or `/<slug> [args]`.
fn parse_invocation(words: &str) -> Option<ParsedInvocation> {
    let trimmed = words.trim();
    let rest = trimmed.strip_prefix('/')?;
    if rest.is_empty() {
        return None;
    }
    let (first, after_first) = split_first_token(rest);
    let first_lower = first.to_ascii_lowercase();
    if first_lower == "skill" || first_lower == "skills" {
        let after = after_first.trim_start();
        if after.is_empty() {
            return None;
        }
        let (target, tail) = split_first_token(after);
        let raw_name = target.strip_prefix('/').unwrap_or(target);
        let slug_lower = raw_name.to_ascii_lowercase();
        if !is_invocable_name(&slug_lower) || RESERVED_SLUGS.contains(&slug_lower.as_str()) {
            return None;
        }
        return Some(ParsedInvocation {
            slug_lower,
            raw_name: raw_name.to_string(),
            explicit_skill_prefix: true,
            args: tail.trim().to_string(),
        });
    }
    if RESERVED_SLUGS.contains(&first_lower.as_str()) || !is_invocable_name(&first_lower) {
        return None;
    }
    Some(ParsedInvocation {
        slug_lower: first_lower,
        raw_name: first.to_string(),
        explicit_skill_prefix: false,
        args: after_first.trim().to_string(),
    })
}

fn split_first_token(input: &str) -> (&str, &str) {
    match input.find(char::is_whitespace) {
        Some(idx) => (&input[..idx], &input[idx..]),
        None => (input, ""),
    }
}

fn is_invocable_name(name: &str) -> bool {
    if name.is_empty() || name.len() > 128 {
        return false;
    }
    name.bytes()
        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'-' | b'_' | b':'))
}

fn format_slash_display(name: &str, args: &str, attached_paths: &[PathBuf]) -> String {
    let base = if args.is_empty() {
        format!("/{name}")
    } else {
        format!("/{name} {args}")
    };
    crate::uploads::attached(base, attached_paths)
}

fn resolve_invocation_blocking(
    env: &SkillEnv,
    ctx: &ProjectContext,
    agent: AgentKind,
    is_first_turn: bool,
    parsed: &ParsedInvocation,
    attached_paths: &[PathBuf],
) -> Option<SkillDispatch> {
    let slug = parsed.slug_lower.as_str();
    let args = parsed.args.as_str();

    let (candidates, _) = discover_disk_skills(env, ctx, false);
    let disk = candidates
        .into_iter()
        .find(|item| item.summary.name == slug);
    let runtime = ctx
        .runtime_commands
        .iter()
        .find(|cmd| cmd.name.eq_ignore_ascii_case(slug));

    if let Some(found) = disk {
        // Refuse to bridge skills with malformed frontmatter; they cannot be verified safely.
        if found.frontmatter_malformed {
            return None;
        }
        let display_text = format_slash_display(&found.summary.name, args, attached_paths);
        let native_passthrough = match agent {
            AgentKind::Claude => {
                found.root == RootKind::Claude
                    && (is_first_turn
                        || (runtime.is_some()
                            && !modified_after_commands_at(&found, ctx.commands_at.as_deref())))
            }
            AgentKind::Antigravity => {
                matches!(found.root, RootKind::Gemini | RootKind::GeminiAntigravity)
                    && (is_first_turn
                        || (runtime.is_some()
                            && !modified_after_commands_at(&found, ctx.commands_at.as_deref())))
            }
            AgentKind::Codex | AgentKind::Unsupported(_) => false,
        };
        if native_passthrough {
            let native_name = runtime
                .map(|c| c.name.as_str())
                .unwrap_or(&found.summary.name);
            let native_text = format_slash_display(native_name, args, attached_paths);
            return Some(SkillDispatch {
                wire_text: native_text.clone(),
                display_text: native_text,
                slug: native_name.to_string(),
                bridged: false,
            });
        }
        let body = render_skill_prompt(
            &found.summary.name,
            &found.dir_display,
            &found.instructions,
            args,
        );
        let wire_text = crate::uploads::attached(body, attached_paths);
        return Some(SkillDispatch {
            wire_text,
            display_text,
            slug: found.summary.name,
            bridged: true,
        });
    }

    if let Some(cmd) = runtime {
        // Runtime-only command (for example a Claude plugin skill or Antigravity built-in):
        // preserve original runtime command casing.
        let native_text = format_slash_display(&cmd.name, args, attached_paths);
        return Some(SkillDispatch {
            wire_text: native_text.clone(),
            display_text: native_text,
            slug: cmd.name.clone(),
            bridged: false,
        });
    }

    // On Turn 1 (before runtime commands are known), rewrite explicit `/skill plugin:cmd` on
    // Claude/Antigravity to native `/plugin:cmd`.
    if is_first_turn
        && parsed.explicit_skill_prefix
        && parsed.raw_name.contains(':')
        && matches!(agent, AgentKind::Claude | AgentKind::Antigravity)
    {
        let native_text = format_slash_display(&parsed.raw_name, args, attached_paths);
        return Some(SkillDispatch {
            wire_text: native_text.clone(),
            display_text: native_text,
            slug: parsed.raw_name.clone(),
            bridged: false,
        });
    }

    None
}

fn modified_after_commands_at(skill: &DiskSkill, commands_at: Option<&str>) -> bool {
    let Some(mtime_ms) = skill.modified_ms else {
        return true;
    };
    let Some(at_str) = commands_at else {
        return true;
    };
    let Some(at_ms) = protocol::time::unix_ms_from_rfc3339(at_str) else {
        return true;
    };
    mtime_ms > at_ms
}

/// Renders a bridged skill prompt without any `<local-command-*` tags so transcript/replay
/// classifiers never confuse bridged prompts with Claude local-command output.
fn render_skill_prompt(name: &str, skill_dir: &str, instructions: &str, args: &str) -> String {
    let header = format!("Use the skill \"{name}\" (directory: {skill_dir}).\n\n");
    let budget = MAX_EXPANDED_PROMPT_BYTES.saturating_sub(header.len());
    let body = substitute_arguments_once(instructions.trim(), args, budget);
    format!("{header}{body}")
}

/// Single-pass `$ARGUMENTS` substitution with a hard byte cap so user arguments containing
/// `$ARGUMENTS` are never re-expanded and repeated placeholders cannot amplify memory/IPC.
fn substitute_arguments_once(body: &str, args: &str, max_bytes: usize) -> String {
    if body.contains("$ARGUMENTS") {
        let mut out = String::with_capacity(body.len().min(max_bytes));
        let mut rest = body;
        while let Some(pos) = rest.find("$ARGUMENTS") {
            push_capped(&mut out, &rest[..pos], max_bytes);
            if out.len() >= max_bytes {
                return out;
            }
            push_capped(&mut out, args, max_bytes);
            if out.len() >= max_bytes {
                return out;
            }
            rest = &rest[pos + "$ARGUMENTS".len()..];
        }
        push_capped(&mut out, rest, max_bytes);
        out
    } else if args.is_empty() {
        let mut out = String::new();
        push_capped(&mut out, body, max_bytes);
        out
    } else {
        let mut out = String::with_capacity((body.len() + args.len() + 16).min(max_bytes));
        push_capped(&mut out, body, max_bytes);
        push_capped(&mut out, "\n\nUser request:\n", max_bytes);
        push_capped(&mut out, args, max_bytes);
        out
    }
}

fn push_capped(out: &mut String, piece: &str, max_bytes: usize) {
    let remaining = max_bytes.saturating_sub(out.len());
    if remaining == 0 {
        return;
    }
    if piece.len() <= remaining {
        out.push_str(piece);
        return;
    }
    // Truncate on a UTF-8 char boundary.
    let mut cut = remaining;
    while cut > 0 && !piece.is_char_boundary(cut) {
        cut -= 1;
    }
    out.push_str(&piece[..cut]);
}

/// Resolves project path, live + session-start trust, agent kind, and runtime commands.
async fn resolve_context(
    daemon: &Arc<Daemon>,
    session_uid: Option<&str>,
    requested_project_path: Option<&str>,
) -> ProjectContext {
    if let Some(uid) = session_uid {
        let Ok(Some(row)) = daemon.db.get_session(uid.to_string()).await else {
            // Never fall through to an arbitrary client-supplied `project_path` when a session_uid
            // was explicitly named.
            return ProjectContext {
                project_path: None,
                project_trusted: false,
                agent: None,
                runtime_commands: Vec::new(),
                commands_at: None,
            };
        };
        let start_trust = match daemon.db.hosted_start_trust(uid.to_string()).await {
            Ok(trust) => trust,
            // Fail closed if the start-trust record cannot be read.
            Err(_) => HostedStartTrust::Unparseable,
        };
        let hosted_cmds = daemon
            .db
            .hosted_commands(uid.to_string())
            .await
            .ok()
            .flatten();
        let runtime_commands = hosted_cmds
            .as_ref()
            .and_then(|c| c.commands.as_deref())
            .map(parse_runtime_commands)
            .unwrap_or_default();
        let commands_at = hosted_cmds.and_then(|c| c.commands_at);

        // If the session was started NotTrusted (or has unparseable start trust, or is
        // Antigravity), project skills remain permanently disabled for this session. Omit
        // `project_path` in those cases so the UI never shows a misleading "Trust this folder in
        // Settings › Folders" banner when trusting would not unlock project skills.
        let session_blocks_project = row.agent == AgentKind::Antigravity
            || matches!(
                start_trust,
                HostedStartTrust::Recorded(Trust::NotTrusted) | HostedStartTrust::Unparseable
            );
        if session_blocks_project {
            return ProjectContext {
                project_path: None,
                project_trusted: false,
                agent: Some(row.agent),
                runtime_commands,
                commands_at,
            };
        }

        let project_trusted = is_path_trusted(daemon, Path::new(&row.cwd)).await;
        let canonical_cwd = std::fs::canonicalize(&row.cwd).ok();
        return ProjectContext {
            project_path: canonical_cwd,
            project_trusted,
            agent: Some(row.agent),
            runtime_commands,
            commands_at,
        };
    }

    if let Some(raw_path) = requested_project_path {
        if is_path_trusted(daemon, Path::new(raw_path)).await {
            if let Ok(canonical) = std::fs::canonicalize(raw_path) {
                return ProjectContext {
                    project_path: Some(canonical),
                    project_trusted: true,
                    agent: None,
                    runtime_commands: Vec::new(),
                    commands_at: None,
                };
            }
        }
        return ProjectContext {
            project_path: None,
            project_trusted: false,
            agent: None,
            runtime_commands: Vec::new(),
            commands_at: None,
        };
    }

    ProjectContext {
        project_path: None,
        project_trusted: false,
        agent: None,
        runtime_commands: Vec::new(),
        commands_at: None,
    }
}

fn parse_runtime_commands(raw: &[serde_json::Value]) -> Vec<RuntimeCommand> {
    let mut out = Vec::new();
    for item in raw {
        let Some(name) = item.get("name").and_then(serde_json::Value::as_str) else {
            continue;
        };
        let trimmed = name.trim().strip_prefix('/').unwrap_or(name.trim());
        if trimmed.is_empty() || RESERVED_SLUGS.contains(&trimmed.to_ascii_lowercase().as_str()) {
            continue;
        }
        let description = item
            .get("description")
            .and_then(serde_json::Value::as_str)
            .unwrap_or_default()
            .trim()
            .chars()
            .take(MAX_DESCRIPTION_BYTES)
            .collect();
        let argument_hint = item
            .get("argumentHint")
            .and_then(serde_json::Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| s.chars().take(MAX_ARGUMENT_HINT_BYTES).collect());
        out.push(RuntimeCommand {
            name: trimmed.to_string(),
            description,
            argument_hint,
        });
    }
    out
}

/// Checks live folder trust for `path` without arbitrary parent-directory escalation:
/// 1. Short-circuits before touching the filesystem or git if no `Trusted` row exists at all.
/// 2. Compares against all `folder_trust` rows canonicalized (with exact-path fallback), so any
///    legacy non-canonical `NotTrusted` row always wins.
/// 3. Checks `canonical(path)` and, inside a git repository, walks strictly within
///    `[canonical(git_toplevel)..=canonical(path)]`.
/// 4. For a git worktree, requires bidirectional membership proof (`git -C <main> worktree list`
///    confirms `canonical_toplevel` matches a non-prunable registered worktree of `main`),
///    preventing forged `.git` files from bypassing `NotTrusted` subdirectories or worktrees.
pub(crate) async fn is_path_trusted(daemon: &Arc<Daemon>, path: &Path) -> bool {
    let rows = match daemon.db.folder_trusts().await {
        Ok(rows) => rows,
        Err(_) => return false,
    };
    if !rows.iter().any(|r| r.trust == Trust::Trusted) {
        return false;
    }
    let Ok(canonical) = std::fs::canonicalize(path) else {
        return false;
    };

    let git_bin = daemon.config.git_bin.as_deref();
    let cwd_str = canonical.to_string_lossy().into_owned();
    let toplevel = crate::git::toplevel(&cwd_str, git_bin, TRUST_GIT_TIMEOUT)
        .await
        .and_then(|top| std::fs::canonicalize(top).ok());
    let verified = match toplevel.as_deref() {
        Some(top) => verified_worktree_main(&canonical, top, &cwd_str, git_bin).await,
        None => None,
    };

    evaluate_folder_trust(
        &rows,
        &canonical,
        toplevel.as_deref(),
        verified
            .as_ref()
            .map(|(main, wt)| (main.as_path(), wt.as_path())),
    ) == Some(Trust::Trusted)
}

/// Verifies bidirectionally that `canonical_toplevel` is actually a registered non-prunable
/// worktree of `main` (and that `canonical_cwd` lies inside it), defending against untrusted
/// subdirectories or directories containing forged `.git` files pointing at a trusted repo.
async fn verified_worktree_main(
    canonical_cwd: &Path,
    canonical_toplevel: &Path,
    cwd_str: &str,
    git_bin: Option<&str>,
) -> Option<(PathBuf, PathBuf)> {
    let entries = crate::git::worktrees(cwd_str, git_bin, TRUST_GIT_TIMEOUT).await?;
    let main_entry = entries.first()?;
    let main_canon = std::fs::canonicalize(&main_entry.path).ok()?;
    let main_str = main_canon.to_string_lossy().into_owned();
    let main_entries = crate::git::worktrees(&main_str, git_bin, TRUST_GIT_TIMEOUT).await?;
    let matched_wt = main_entries.into_iter().find_map(|entry| {
        if entry.prunable {
            return None;
        }
        // Reject a registered worktree path that has been swapped to a symlink.
        if std::fs::symlink_metadata(&entry.path)
            .ok()
            .is_some_and(|m| m.file_type().is_symlink())
        {
            return None;
        }
        let wt = std::fs::canonicalize(&entry.path).ok()?;
        if wt == canonical_toplevel && (canonical_cwd == wt || canonical_cwd.starts_with(&wt)) {
            Some(wt)
        } else {
            None
        }
    })?;
    Some((main_canon, matched_wt))
}

/// Pure trust evaluator over `folder_trust` rows, bounded strictly to `[toplevel..=canonical_cwd]`
/// plus verified worktree `(main, matched_wt)`. Closer paths win over farther ones; a `NotTrusted`
/// row at any ancestor up to `toplevel`/`matched_wt`/`main` always blocks inheritance.
pub(crate) fn evaluate_folder_trust(
    rows: &[FolderAnswer],
    canonical_cwd: &Path,
    canonical_toplevel: Option<&Path>,
    verified_worktree: Option<(&Path, &Path)>,
) -> Option<Trust> {
    let mut by_canon: HashMap<PathBuf, Trust> = HashMap::new();
    for row in rows {
        let key = std::fs::canonicalize(&row.path).unwrap_or_else(|_| PathBuf::from(&row.path));
        match by_canon.get(&key) {
            Some(Trust::NotTrusted) => {}
            _ => {
                by_canon.insert(key, row.trust);
            }
        }
    }

    // Walk strictly from canonical_cwd up to canonical_toplevel (or only canonical_cwd if outside
    // git). Never walk past git toplevel into arbitrary parent directories.
    let mut cursor = Some(canonical_cwd);
    while let Some(dir) = cursor {
        if let Some(&trust) = by_canon.get(dir) {
            return Some(trust);
        }
        let Some(top) = canonical_toplevel else {
            break;
        };
        if dir == top || !dir.starts_with(top) {
            break;
        }
        cursor = dir.parent();
    }

    // If inside a bidirectionally verified linked worktree whose toplevel matches the registered
    // worktree root (and no ancestor up to that root was `NotTrusted`), also verify no ancestor
    // between `canonical_cwd` and `main` (if nested under `main`) is `NotTrusted` before
    // inheriting `main`'s trust.
    if let Some((main, matched_wt)) = verified_worktree {
        if canonical_toplevel != Some(matched_wt) {
            return None;
        }
        if canonical_cwd.starts_with(main) {
            let mut cursor = Some(canonical_cwd);
            while let Some(dir) = cursor {
                if let Some(&trust) = by_canon.get(dir) {
                    return Some(trust);
                }
                if dir == main {
                    break;
                }
                cursor = dir.parent();
            }
        }
        if let Some(&trust) = by_canon.get(main) {
            return Some(trust);
        }
    }

    None
}

// =============================================================================
//  Discovery, Read, Save & Delete (blocking filesystem operations)
// =============================================================================

struct ListOutcome {
    skills: Vec<SkillSummary>,
    project_trusted: bool,
    project_path: Option<String>,
    truncated: bool,
}

struct DiskSkill {
    root: RootKind,
    summary: SkillSummary,
    instructions: String,
    sha256: String,
    companion_files: Vec<String>,
    dir_display: String,
    modified_ms: Option<i64>,
    read_only_reason: Option<String>,
    frontmatter_malformed: bool,
}

struct SaveInput {
    id: Option<String>,
    scope: SkillScope,
    name: String,
    description: String,
    argument_hint: Option<String>,
    instructions: String,
    expected_sha256: Option<String>,
}

#[derive(Debug)]
struct SaveFailure {
    code: &'static str,
    message: String,
    current: Option<Box<SkillDocument>>,
}

fn list_skills_blocking(env: &SkillEnv, ctx: &ProjectContext) -> ListOutcome {
    let (mut disk, mut truncated) = discover_disk_skills(env, ctx, true);

    // Sort Project skills ahead of Personal skills BEFORE applying MAX_RETURNED_SKILLS so a large
    // personal collection never evicts trusted project skills.
    disk.sort_by(|a, b| {
        scope_sort_key(a.summary.scope)
            .cmp(&scope_sort_key(b.summary.scope))
            .then_with(|| a.summary.name.cmp(&b.summary.name))
    });

    let mut seen_names: BTreeSet<String> = BTreeSet::new();
    let mut merged: Vec<SkillSummary> = Vec::new();

    for skill in disk {
        if seen_names.insert(skill.summary.name.clone()) {
            if merged.len() >= MAX_RETURNED_SKILLS {
                truncated = true;
                break;
            }
            merged.push(skill.summary);
        }
    }

    if !truncated {
        let provider = ctx
            .agent
            .as_ref()
            .map(|a| a.as_str().to_string())
            .unwrap_or_else(|| "runtime".to_string());
        let mut runtime = ctx.runtime_commands.clone();
        runtime.sort_by(|a, b| a.name.cmp(&b.name));
        for cmd in runtime {
            let lower = cmd.name.to_ascii_lowercase();
            if seen_names.insert(lower) {
                if merged.len() >= MAX_RETURNED_SKILLS {
                    truncated = true;
                    break;
                }
                merged.push(SkillSummary {
                    id: format!("runtime:{provider}:{}", cmd.name),
                    name: cmd.name,
                    description: cmd.description,
                    argument_hint: cmd.argument_hint,
                    scope: SkillScope::Runtime,
                    editable: false,
                    has_companions: false,
                    privileged_fields: Vec::new(),
                });
            }
        }
    }

    ListOutcome {
        skills: merged,
        project_trusted: ctx.project_trusted,
        project_path: ctx
            .project_path
            .as_ref()
            .map(|p| p.to_string_lossy().into_owned()),
        truncated,
    }
}

fn scope_sort_key(scope: SkillScope) -> u8 {
    match scope {
        SkillScope::Project => 0,
        SkillScope::Personal => 1,
        SkillScope::Runtime => 2,
    }
}

fn discover_disk_skills(
    env: &SkillEnv,
    ctx: &ProjectContext,
    include_companions: bool,
) -> (Vec<DiskSkill>, bool) {
    let mut by_name: BTreeMap<String, (u8, u8, DiskSkill)> = BTreeMap::new();
    let mut truncated = false;

    // Scan project roots first if trusted, then personal roots.
    if ctx.project_trusted {
        if let Some(project_root) = ctx.project_path.as_deref() {
            for root in [
                RootKind::Agents,
                RootKind::Claude,
                RootKind::Codex,
                RootKind::Gemini,
            ] {
                if let Some(rel) = root.relative_components(SkillScope::Project) {
                    if scan_root(
                        SkillScope::Project,
                        root,
                        project_root,
                        true,
                        rel,
                        ctx.agent.as_ref(),
                        include_companions,
                        &mut by_name,
                    ) {
                        truncated = true;
                    }
                }
            }
        }
    }

    for root in [
        RootKind::Agents,
        RootKind::Claude,
        RootKind::Codex,
        RootKind::GeminiAntigravity,
        RootKind::Gemini,
    ] {
        let (base, rel) = env.personal_root_base(root);
        if scan_root(
            SkillScope::Personal,
            root,
            base,
            false,
            rel,
            ctx.agent.as_ref(),
            include_companions,
            &mut by_name,
        ) {
            truncated = true;
        }
    }

    (
        by_name.into_values().map(|(_, _, skill)| skill).collect(),
        truncated,
    )
}

#[allow(clippy::too_many_arguments)]
fn scan_root(
    scope: SkillScope,
    root: RootKind,
    base: &Path,
    nofollow_base: bool,
    rel: &[&str],
    agent: Option<&AgentKind>,
    include_companions: bool,
    by_name: &mut BTreeMap<String, (u8, u8, DiskSkill)>,
) -> bool {
    let Ok(root_fd) = open_dir_chain(base, rel, false, nofollow_base) else {
        return false;
    };
    let root_path = rel.iter().fold(base.to_path_buf(), |acc, c| acc.join(c));
    let Ok((entries, hit_limit)) = read_dir_names(&root_fd, MAX_ENTRIES_PER_ROOT) else {
        return false;
    };
    let scope_rank = scope_sort_key(scope);
    let root_rank = root.rank(agent);

    for slug in entries {
        if slug.starts_with('.') || !is_valid_slug(&slug) || RESERVED_SLUGS.contains(&slug.as_str())
        {
            continue;
        }
        let Ok(skill) =
            read_disk_skill(&root_fd, &root_path, scope, root, &slug, include_companions)
        else {
            continue;
        };
        let key = skill.summary.name.clone();
        let replace = match by_name.get(&key) {
            None => true,
            Some((existing_scope, existing_root, _)) => {
                (scope_rank, root_rank) < (*existing_scope, *existing_root)
            }
        };
        if replace {
            by_name.insert(key, (scope_rank, root_rank, skill));
        }
    }
    hit_limit
}

fn get_skill_blocking(
    env: &SkillEnv,
    ctx: &ProjectContext,
    id: &str,
) -> Result<SkillDocument, (&'static str, String)> {
    let parsed = ParsedSkillId::parse(id)
        .ok_or(("bad_request", "That skill identifier is not valid.".into()))?;
    match parsed {
        ParsedSkillId::Runtime { provider, name } => {
            if let Some(agent) = ctx.agent.as_ref() {
                if provider != agent.as_str() {
                    return Err((
                        "not_found",
                        "That skill was not found in this session.".into(),
                    ));
                }
            }
            let cmd = ctx
                .runtime_commands
                .iter()
                .find(|cmd| cmd.name == name)
                .ok_or((
                    "not_found",
                    "That skill is no longer listed in this session.".into(),
                ))?;
            Ok(SkillDocument {
                summary: SkillSummary {
                    id: format!("runtime:{provider}:{}", cmd.name),
                    name: cmd.name.clone(),
                    description: cmd.description.clone(),
                    argument_hint: cmd.argument_hint.clone(),
                    scope: SkillScope::Runtime,
                    editable: false,
                    has_companions: false,
                    privileged_fields: Vec::new(),
                },
                instructions: String::new(),
                sha256: String::new(),
                companion_files: Vec::new(),
                read_only_reason: Some(
                    "Provided by the agent runtime; it is not backed by a local SKILL.md file."
                        .into(),
                ),
            })
        }
        ParsedSkillId::Disk { scope, root, slug } => {
            let (base, rel, nofollow_base) = resolve_root_base(env, ctx, scope, root)?;
            let root_fd = open_dir_chain(&base, rel, false, nofollow_base)
                .map_err(|_| ("not_found", "That skill was not found.".into()))?;
            let slug_fd =
                open_dir_nofollow_exact(&root_fd, &slug).map_err(|msg| ("not_found", msg))?;
            drop(slug_fd);
            let root_path = rel.iter().fold(base, |acc, c| acc.join(c));
            let skill = read_disk_skill(&root_fd, &root_path, scope, root, &slug, true)
                .map_err(|msg| ("not_found", msg))?;
            Ok(skill.into_document())
        }
    }
}

fn save_skill_blocking(
    env: &SkillEnv,
    ctx: &ProjectContext,
    input: SaveInput,
) -> Result<(), SaveFailure> {
    let _guard = mutation_lock()
        .lock()
        .unwrap_or_else(|poison| poison.into_inner());

    if input.scope == SkillScope::Runtime {
        return Err(SaveFailure {
            code: "bad_request",
            message: "Runtime skills cannot be created or edited directly.".into(),
            current: None,
        });
    }
    let slug = validate_slug(&input.name).map_err(|message| SaveFailure {
        code: "invalid_name",
        message,
        current: None,
    })?;
    let description = input.description.trim().to_string();
    let argument_hint = input
        .argument_hint
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let instructions = normalize_newlines(&input.instructions);
    if instructions.trim().is_empty() {
        return Err(SaveFailure {
            code: "invalid_content",
            message: "Skill instructions cannot be empty.".into(),
            current: None,
        });
    }
    if let Err((code, message)) =
        validate_save_bounds(&description, argument_hint.as_deref(), &instructions)
    {
        return Err(SaveFailure {
            code,
            message,
            current: None,
        });
    }

    match input.id {
        None => {
            // Create new skill under `.agents/skills/<slug>/SKILL.md` so it works across providers.
            if input.expected_sha256.is_some() {
                return Err(SaveFailure {
                    code: "bad_request",
                    message: "New skills do not take an expected hash.".into(),
                    current: None,
                });
            }
            let markdown = build_new_skill_markdown(
                &slug,
                &description,
                argument_hint.as_deref(),
                &instructions,
            );
            if markdown.len() > MAX_SKILL_BYTES {
                return Err(SaveFailure {
                    code: "too_large",
                    message: "Skill exceeds the 64 KiB size limit.".into(),
                    current: None,
                });
            }
            let (base, rel, nofollow_base) =
                resolve_root_base(env, ctx, input.scope, RootKind::Agents).map_err(
                    |(code, message)| SaveFailure {
                        code,
                        message,
                        current: None,
                    },
                )?;
            let root_fd =
                open_dir_chain(&base, rel, true, nofollow_base).map_err(|err| SaveFailure {
                    code: "io_error",
                    message: format!("Could not open the skills folder: {err}"),
                    current: None,
                })?;
            // Reject any existing skill with the same slug (including case-folded collision on APFS).
            if let Some(existing_name) = find_case_insensitive_entry(&root_fd, &slug) {
                return Err(SaveFailure {
                    code: "already_exists",
                    message: format!("A skill named \"{existing_name}\" already exists here."),
                    current: None,
                });
            }
            let slug_fd = mkdir_and_open_exclusive(&root_fd, &slug).map_err(|err| {
                let code = if err.kind() == std::io::ErrorKind::AlreadyExists {
                    "already_exists"
                } else {
                    "io_error"
                };
                SaveFailure {
                    code,
                    message: format!("Could not create the skill folder: {err}"),
                    current: None,
                }
            })?;
            let mode = file_mode_for_scope(input.scope);
            if let Err(err) = write_skill_md_atomic(&slug_fd, markdown.as_bytes(), mode) {
                drop(slug_fd);
                if let Ok(slug_c) = to_cstring(&slug) {
                    unsafe {
                        libc::unlinkat(root_fd.as_raw_fd(), slug_c.as_ptr(), libc::AT_REMOVEDIR)
                    };
                }
                return Err(SaveFailure {
                    code: "io_error",
                    message: format!("Could not write SKILL.md: {err}"),
                    current: None,
                });
            }
            Ok(())
        }
        Some(existing_id) => {
            let parsed = ParsedSkillId::parse(&existing_id).ok_or_else(|| SaveFailure {
                code: "bad_request",
                message: "That skill identifier is not valid.".into(),
                current: None,
            })?;
            let ParsedSkillId::Disk {
                scope,
                root,
                slug: existing_slug,
            } = parsed
            else {
                return Err(SaveFailure {
                    code: "read_only",
                    message: "Runtime skills cannot be edited.".into(),
                    current: None,
                });
            };
            if scope != input.scope {
                return Err(SaveFailure {
                    code: "bad_request",
                    message: "Skill scope cannot be changed in place.".into(),
                    current: None,
                });
            }
            let expected = input.expected_sha256.ok_or_else(|| SaveFailure {
                code: "bad_request",
                message: "Editing a skill requires its current version hash.".into(),
                current: None,
            })?;
            let (base, rel, nofollow_base) =
                resolve_root_base(env, ctx, scope, root).map_err(|(code, message)| {
                    SaveFailure {
                        code,
                        message,
                        current: None,
                    }
                })?;
            let root_fd =
                open_dir_chain(&base, rel, false, nofollow_base).map_err(|_| SaveFailure {
                    code: "not_found",
                    message: "That skill was not found.".into(),
                    current: None,
                })?;
            let root_path = rel.iter().fold(base, |acc, c| acc.join(c));
            let slug_fd = open_dir_nofollow_exact(&root_fd, &existing_slug).map_err(|message| {
                SaveFailure {
                    code: "not_found",
                    message,
                    current: None,
                }
            })?;
            let (raw_bytes, _) =
                read_skill_md_raw_exact(&slug_fd).map_err(|message| SaveFailure {
                    code: "not_found",
                    message,
                    current: None,
                })?;
            let current_hash = sha256_hex(&raw_bytes);
            if current_hash != expected {
                let current =
                    read_disk_skill(&root_fd, &root_path, scope, root, &existing_slug, true)
                        .ok()
                        .map(|doc| Box::new(doc.into_document()));
                return Err(SaveFailure {
                    code: "conflict",
                    message: "This skill changed on disk since you opened it. Review the latest version before saving."
                        .into(),
                    current,
                });
            }
            let raw_text = String::from_utf8(raw_bytes).map_err(|_| SaveFailure {
                code: "read_only",
                message: "SKILL.md is not valid UTF-8.".into(),
                current: None,
            })?;
            let parsed_existing = parse_skill_markdown(&raw_text);
            let canonical_name = effective_skill_name(&existing_slug, &parsed_existing);
            if existing_slug != slug && canonical_name != slug {
                return Err(SaveFailure {
                    code: "bad_request",
                    message:
                        "Renaming a skill in place is not supported; create a new skill instead."
                            .into(),
                    current: None,
                });
            }
            let updated = update_skill_markdown(
                &raw_text,
                &canonical_name,
                &description,
                argument_hint.as_deref(),
                &instructions,
            )
            .map_err(|message| SaveFailure {
                code: "read_only",
                message,
                current: None,
            })?;
            if updated.len() > MAX_SKILL_BYTES {
                return Err(SaveFailure {
                    code: "too_large",
                    message: "Skill exceeds the 64 KiB size limit.".into(),
                    current: None,
                });
            }
            let mode = file_mode_for_scope(scope);
            write_skill_md_atomic(&slug_fd, updated.as_bytes(), mode).map_err(|err| {
                SaveFailure {
                    code: "io_error",
                    message: format!("Could not save SKILL.md: {err}"),
                    current: None,
                }
            })?;
            Ok(())
        }
    }
}

fn delete_skill_blocking(
    env: &SkillEnv,
    ctx: &ProjectContext,
    id: &str,
    expected_sha256: &str,
) -> Result<(), SaveFailure> {
    let _guard = mutation_lock()
        .lock()
        .unwrap_or_else(|poison| poison.into_inner());

    let parsed = ParsedSkillId::parse(id).ok_or_else(|| SaveFailure {
        code: "bad_request",
        message: "That skill identifier is not valid.".into(),
        current: None,
    })?;
    let ParsedSkillId::Disk { scope, root, slug } = parsed else {
        return Err(SaveFailure {
            code: "read_only",
            message: "Runtime skills cannot be deleted.".into(),
            current: None,
        });
    };
    let (base, rel, nofollow_base) =
        resolve_root_base(env, ctx, scope, root).map_err(|(code, message)| SaveFailure {
            code,
            message,
            current: None,
        })?;
    let root_fd = open_dir_chain(&base, rel, false, nofollow_base).map_err(|_| SaveFailure {
        code: "not_found",
        message: "That skill was not found.".into(),
        current: None,
    })?;
    let root_path = rel.iter().fold(base, |acc, c| acc.join(c));
    let slug_fd = open_dir_nofollow_exact(&root_fd, &slug).map_err(|message| SaveFailure {
        code: "not_found",
        message,
        current: None,
    })?;
    let (raw_bytes, _) = read_skill_md_raw_exact(&slug_fd).map_err(|message| SaveFailure {
        code: "not_found",
        message,
        current: None,
    })?;
    let current_hash = sha256_hex(&raw_bytes);
    if current_hash != expected_sha256 {
        let current = read_disk_skill(&root_fd, &root_path, scope, root, &slug, true)
            .ok()
            .map(|doc| Box::new(doc.into_document()));
        return Err(SaveFailure {
            code: "conflict",
            message: "This skill changed on disk since you opened it.".into(),
            current,
        });
    }
    // Pre-validate directory tree bounds BEFORE deleting anything so oversized/deep trees refuse
    // cleanly without leaving a half-deleted directory behind.
    let mut entry_count = 0usize;
    preflight_delete_tree(&slug_fd, 0, &mut entry_count).map_err(|err| SaveFailure {
        code: "io_error",
        message: format!("Could not remove the skill folder: {err}"),
        current: None,
    })?;

    // Verify parent entry still points to the same inode we verified before unlinking.
    let slug_stat = fstat_fd(&slug_fd).map_err(|err| SaveFailure {
        code: "io_error",
        message: format!("Could not inspect the skill folder: {err}"),
        current: None,
    })?;
    remove_dir_contents_nofollow(&slug_fd, 0, true).map_err(|err| SaveFailure {
        code: "io_error",
        message: format!("Could not remove the skill folder: {err}"),
        current: None,
    })?;
    drop(slug_fd);

    let slug_c = to_cstring(&slug).map_err(|err| SaveFailure {
        code: "io_error",
        message: format!("Could not remove the skill folder: {err}"),
        current: None,
    })?;
    let parent_entry_stat = fstatat_nofollow(&root_fd, &slug_c).map_err(|err| SaveFailure {
        code: "io_error",
        message: format!("Could not inspect the skill folder: {err}"),
        current: None,
    })?;
    if parent_entry_stat.st_dev != slug_stat.st_dev || parent_entry_stat.st_ino != slug_stat.st_ino
    {
        return Err(SaveFailure {
            code: "conflict",
            message: "This skill folder changed on disk before it could be removed.".into(),
            current: None,
        });
    }
    if unsafe { libc::unlinkat(root_fd.as_raw_fd(), slug_c.as_ptr(), libc::AT_REMOVEDIR) } < 0 {
        return Err(SaveFailure {
            code: "io_error",
            message: format!(
                "Could not remove the skill folder: {}",
                std::io::Error::last_os_error()
            ),
            current: None,
        });
    }
    Ok(())
}

fn file_mode_for_scope(scope: SkillScope) -> libc::mode_t {
    match scope {
        // Project skills are often committed to git repositories where standard 0644 is expected.
        SkillScope::Project => 0o644,
        SkillScope::Personal | SkillScope::Runtime => 0o600,
    }
}

fn resolve_root_base(
    env: &SkillEnv,
    ctx: &ProjectContext,
    scope: SkillScope,
    root: RootKind,
) -> Result<(PathBuf, &'static [&'static str], bool), (&'static str, String)> {
    match scope {
        SkillScope::Personal => {
            let (base, rel) = env.personal_root_base(root);
            Ok((base.to_path_buf(), rel, false))
        }
        SkillScope::Project => {
            if !ctx.project_trusted {
                return Err((
                    "untrusted_folder",
                    "Trust this folder in Settings › Folders before loading or editing its project skills."
                        .into(),
                ));
            }
            let base = ctx.project_path.clone().ok_or((
                "bad_request",
                "No project folder is attached to this request.".into(),
            ))?;
            let rel = root
                .relative_components(SkillScope::Project)
                .ok_or(("bad_request", "Unsupported project skill root.".into()))?;
            Ok((base, rel, true))
        }
        SkillScope::Runtime => Err(("read_only", "Runtime skills cannot be modified.".into())),
    }
}

impl DiskSkill {
    fn into_document(self) -> SkillDocument {
        SkillDocument {
            summary: self.summary,
            instructions: self.instructions,
            sha256: self.sha256,
            companion_files: self.companion_files,
            read_only_reason: self.read_only_reason,
        }
    }
}

fn effective_skill_name(slug: &str, parsed: &ParsedMarkdown) -> String {
    if let Some(raw) = parsed.name.as_deref() {
        let candidate = raw.trim().strip_prefix('/').unwrap_or(raw.trim());
        let lower = candidate.to_ascii_lowercase();
        if is_valid_slug(&lower) && !RESERVED_SLUGS.contains(&lower.as_str()) {
            return lower;
        }
    }
    slug.to_string()
}

fn read_disk_skill(
    root_fd: &OwnedFd,
    root_path: &Path,
    scope: SkillScope,
    root: RootKind,
    slug: &str,
    include_companions: bool,
) -> Result<DiskSkill, String> {
    let slug_fd = open_dir_nofollow_exact(root_fd, slug)?;
    let (raw_bytes, modified_ms) = read_skill_md_raw_exact(&slug_fd)?;
    let sha256 = sha256_hex(&raw_bytes);
    let text =
        String::from_utf8(raw_bytes).map_err(|_| "SKILL.md is not valid UTF-8.".to_string())?;
    let parsed = parse_skill_markdown(&text);

    // Reject any skill whose frontmatter `name` shadows a built-in command (including duplicate keys
    // or leading `/` prefixes).
    if parsed.reserved_name_shadow {
        return Err("Skill frontmatter shadows a built-in command.".into());
    }

    let mut companions = Vec::new();
    if include_companions {
        let mut visited = 0usize;
        collect_companions(&slug_fd, "", 0, &mut visited, &mut companions);
        companions.sort();
    }

    let (editable, read_only_reason) = if parsed.frontmatter_malformed {
        (
            false,
            Some(
                "Frontmatter uses unsupported or unclosed YAML syntax; edit this SKILL.md locally."
                    .into(),
            ),
        )
    } else {
        (true, None)
    };

    let display_name = effective_skill_name(slug, &parsed);
    let summary = SkillSummary {
        id: ParsedSkillId::disk_id(scope, root, slug),
        name: display_name,
        description: parsed
            .description
            .unwrap_or_default()
            .chars()
            .take(MAX_DESCRIPTION_BYTES)
            .collect(),
        argument_hint: parsed
            .argument_hint
            .map(|h| h.chars().take(MAX_ARGUMENT_HINT_BYTES).collect()),
        scope,
        editable,
        has_companions: !companions.is_empty(),
        privileged_fields: parsed.privileged_fields,
    };

    Ok(DiskSkill {
        root,
        summary,
        instructions: parsed.body,
        sha256,
        companion_files: companions,
        dir_display: root_path.join(slug).to_string_lossy().into_owned(),
        modified_ms,
        read_only_reason,
        frontmatter_malformed: parsed.frontmatter_malformed,
    })
}

// =============================================================================
//  YAML Frontmatter Parsing & Surgical Updating
// =============================================================================

#[derive(Debug, Default)]
struct ParsedMarkdown {
    name: Option<String>,
    description: Option<String>,
    argument_hint: Option<String>,
    privileged_fields: Vec<String>,
    body: String,
    frontmatter_malformed: bool,
    reserved_name_shadow: bool,
}

fn normalize_newlines(raw: &str) -> String {
    let stripped = raw.strip_prefix('\u{FEFF}').unwrap_or(raw);
    stripped.replace("\r\n", "\n").replace('\r', "\n")
}

fn parse_skill_markdown(raw: &str) -> ParsedMarkdown {
    let normalized = normalize_newlines(raw);
    let Some((fm_lines, body)) = split_frontmatter(&normalized) else {
        let opens = normalized
            .lines()
            .next()
            .is_some_and(|line| line.trim_end() == "---");
        let mut out = ParsedMarkdown {
            body: normalized.clone(),
            frontmatter_malformed: opens,
            ..Default::default()
        };
        if opens {
            // Even when frontmatter is unclosed, conservatively surface any privileged keys and
            // reject reserved command shadowing.
            let lines: Vec<&str> = normalized.lines().skip(1).collect();
            out.privileged_fields = scan_privileged_keys_conservative(&lines);
            out.reserved_name_shadow = scan_reserved_name_conservative(&lines);
        }
        return out;
    };

    let mut out = ParsedMarkdown {
        body: body.to_string(),
        ..Default::default()
    };
    if frontmatter_uses_complex_yaml(&fm_lines) {
        out.frontmatter_malformed = true;
        out.privileged_fields = scan_privileged_keys_conservative(&fm_lines);
        out.reserved_name_shadow = scan_reserved_name_conservative(&fm_lines);
        return out;
    }

    let mut privileged = BTreeSet::new();
    let entries = parse_top_level_entries(&fm_lines);
    for (key, value) in entries {
        let lower = key.to_ascii_lowercase();
        if PRIVILEGED_KEYS.contains(&lower.as_str()) {
            privileged.insert(lower.clone());
        }
        match lower.as_str() {
            "name" if !value.is_empty() => {
                let candidate = value
                    .trim()
                    .strip_prefix('/')
                    .unwrap_or(value.trim())
                    .to_ascii_lowercase();
                if RESERVED_SLUGS.contains(&candidate.as_str()) {
                    out.reserved_name_shadow = true;
                }
                // Match standard YAML parsers: last-wins on duplicate keys.
                out.name = Some(value);
            }
            "description" => {
                out.description = if value.is_empty() { None } else { Some(value) };
            }
            "argument-hint" => {
                out.argument_hint = if value.is_empty() { None } else { Some(value) };
            }
            _ => {}
        }
    }
    out.privileged_fields = privileged.into_iter().collect();
    out
}

/// Splits YAML frontmatter bounded at column 0 (`---` open, `---` or `...` close, tolerating
/// trailing horizontal whitespace as valid YAML document markers). Indented `  ---` inside block
/// scalars never prematurely closes frontmatter.
fn split_frontmatter(normalized: &str) -> Option<(Vec<&str>, &str)> {
    let mut offset = 0usize;
    let mut lines = normalized.split_inclusive('\n');
    let first = lines.next()?;
    let first_trimmed = first.strip_suffix('\n').unwrap_or(first).trim_end();
    if first_trimmed != "---" {
        return None;
    }
    offset += first.len();

    let mut fm_lines = Vec::new();
    for line in lines {
        let content = line.strip_suffix('\n').unwrap_or(line);
        let marker = content.trim_end();
        offset += line.len();
        if !content.starts_with(' ')
            && !content.starts_with('\t')
            && (marker == "---" || marker == "...")
        {
            let body = normalized.get(offset..).unwrap_or("");
            let body = body.strip_prefix('\n').unwrap_or(body);
            return Some((fm_lines, body));
        }
        fm_lines.push(content);
    }
    None
}

/// Detects valid YAML frontmatter constructs our surgical line updater does not rewrite (flow
/// mappings `{...}`, explicit `?` keys, or top-level indented mappings) so we mark them read-only
/// and scan conservatively for privileged keys rather than silently ignoring them.
fn frontmatter_uses_complex_yaml(lines: &[&str]) -> bool {
    let mut first_non_empty: Option<&str> = None;
    for &line in lines {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        if first_non_empty.is_none() {
            first_non_empty = Some(line);
            // Indented top-level mapping or flow mapping at root.
            if line.starts_with(' ') || line.starts_with('\t') || trimmed.starts_with('{') {
                return true;
            }
        }
        if !line.starts_with(' ')
            && !line.starts_with('\t')
            && (trimmed == "?" || trimmed.starts_with("? "))
        {
            return true;
        }
    }
    false
}

fn scan_privileged_keys_conservative(lines: &[&str]) -> Vec<String> {
    let joined = lines.join("\n").to_ascii_lowercase();
    let mut found = BTreeSet::new();
    for &key in PRIVILEGED_KEYS {
        if joined.contains(key) {
            found.insert(key.to_string());
        }
    }
    found.into_iter().collect()
}

fn scan_reserved_name_conservative(lines: &[&str]) -> bool {
    for &line in lines {
        let trimmed = line.trim();
        if let Some((raw_k, raw_v)) = split_yaml_key_value(trimmed) {
            if unquote_yaml_key(raw_k).eq_ignore_ascii_case("name") {
                let val = decode_yaml_scalar(strip_inline_yaml_comment(raw_v).trim());
                let cand = val
                    .trim()
                    .strip_prefix('/')
                    .unwrap_or(val.trim())
                    .to_ascii_lowercase();
                if RESERVED_SLUGS.contains(&cand.as_str()) {
                    return true;
                }
            }
        }
    }
    false
}

/// Parses top-level `key: value` pairs (including quoted keys, multiline block scalars `|`/`>`
/// with explicit indent indicators, and indented continuation lines).
fn parse_top_level_entries(lines: &[&str]) -> Vec<(String, String)> {
    let mut out = Vec::new();
    let mut idx = 0;
    while idx < lines.len() {
        let line = lines[idx];
        if line.is_empty()
            || line.starts_with(' ')
            || line.starts_with('\t')
            || line.starts_with('#')
        {
            idx += 1;
            continue;
        }
        let Some((raw_key, raw_rest)) = split_yaml_key_value(line) else {
            idx += 1;
            continue;
        };
        let key = unquote_yaml_key(raw_key);
        if key.is_empty() {
            idx += 1;
            continue;
        }
        let rest = raw_rest.trim_start_matches([' ', '\t']);
        idx += 1;

        if let Some((folded, explicit_indent)) = parse_block_scalar_header(rest) {
            let mut block_lines = Vec::new();
            let mut base_indent: Option<usize> = explicit_indent;
            while idx < lines.len() {
                let next = lines[idx];
                if next.trim().is_empty() {
                    block_lines.push("");
                    idx += 1;
                    continue;
                }
                let indent = leading_spaces(next);
                if indent == 0 {
                    break;
                }
                let base = *base_indent.get_or_insert(indent);
                let cut = base.min(indent);
                block_lines.push(&next[cut..]);
                idx += 1;
            }
            while block_lines.last().is_some_and(|l| l.is_empty()) {
                block_lines.pop();
            }
            let joined = if folded {
                fold_yaml_block(&block_lines)
            } else {
                block_lines.join("\n")
            };
            out.push((key, joined));
        } else {
            let mut value_parts = Vec::new();
            let first_clean = strip_inline_yaml_comment(rest).trim();
            if !first_clean.is_empty() {
                value_parts.push(first_clean);
            }
            while idx < lines.len() {
                let next = lines[idx];
                if next.starts_with(' ') || next.starts_with('\t') {
                    let trimmed = next.trim();
                    if !trimmed.starts_with('#') {
                        let clean = strip_inline_yaml_comment(trimmed).trim();
                        if !clean.is_empty() {
                            value_parts.push(clean);
                        }
                    }
                    idx += 1;
                } else {
                    break;
                }
            }
            let raw_val = value_parts.join(" ");
            let decoded = decode_yaml_scalar(raw_val.trim());
            out.push((key, decoded));
        }
    }
    out
}

/// Splits a top-level YAML `key: value` line, handling quoted keys (`"allowed-tools": ...` or
/// `'hooks': ...`) that may contain colons or spaces.
fn split_yaml_key_value(line: &str) -> Option<(&str, &str)> {
    let bytes = line.as_bytes();
    let first = *bytes.first()?;
    if first == b'"' || first == b'\'' {
        let mut i = 1usize;
        while i < bytes.len() {
            if first == b'"' && bytes[i] == b'\\' {
                i += 2;
                continue;
            }
            if first == b'\'' && bytes[i] == b'\'' {
                if bytes.get(i + 1) == Some(&b'\'') {
                    i += 2;
                    continue;
                }
                i += 1;
                break;
            }
            if bytes[i] == first {
                i += 1;
                break;
            }
            i += 1;
        }
        let after_quote = &line[i..];
        let trimmed_after = after_quote.trim_start_matches([' ', '\t']);
        let rest = trimmed_after.strip_prefix(':')?;
        if !rest.is_empty() && !rest.starts_with(' ') && !rest.starts_with('\t') {
            return None;
        }
        return Some((&line[..i], rest));
    }
    let (raw_key, raw_rest) = line.split_once(':')?;
    if raw_key.trim().is_empty() || raw_key.trim().contains(char::is_whitespace) {
        return None;
    }
    if !raw_rest.is_empty() && !raw_rest.starts_with(' ') && !raw_rest.starts_with('\t') {
        return None;
    }
    Some((raw_key, raw_rest))
}

fn unquote_yaml_key(raw: &str) -> String {
    decode_yaml_scalar(raw.trim()).trim().to_string()
}

/// Strips an unquoted YAML inline comment (` # ...`) while leaving `#` inside single or double
/// quotes untouched.
fn strip_inline_yaml_comment(raw: &str) -> &str {
    let bytes = raw.as_bytes();
    let mut in_single = false;
    let mut in_double = false;
    let mut i = 0usize;
    while i < bytes.len() {
        match bytes[i] {
            b'\\' if in_double => {
                i += 2;
                continue;
            }
            b'"' if !in_single => in_double = !in_double,
            b'\'' if !in_double => {
                if in_single && bytes.get(i + 1) == Some(&b'\'') {
                    i += 2;
                    continue;
                }
                in_single = !in_single;
            }
            b'#' if !in_single
                && !in_double
                && (i == 0 || bytes[i - 1] == b' ' || bytes[i - 1] == b'\t') =>
            {
                return &raw[..i];
            }
            _ => {}
        }
        i += 1;
    }
    raw
}

/// Parses a YAML block scalar header (`|`, `|-`, `|+`, `|2`, `>`, `>-`, `>2`, etc.).
/// Returns `Some((folded, explicit_indent))`.
fn parse_block_scalar_header(rest: &str) -> Option<(bool, Option<usize>)> {
    let trimmed = rest.trim();
    let first = trimmed.chars().next()?;
    if first != '|' && first != '>' {
        return None;
    }
    let after = &trimmed[1..];
    let head = after.split('#').next().unwrap_or("").trim();
    let mut explicit_indent: Option<usize> = None;
    for ch in head.chars() {
        match ch {
            '-' | '+' => {}
            '1'..='9' if explicit_indent.is_none() => {
                explicit_indent = Some((ch as u8 - b'0') as usize);
            }
            _ => return None,
        }
    }
    Some((first == '>', explicit_indent))
}

fn leading_spaces(line: &str) -> usize {
    line.bytes()
        .take_while(|b| *b == b' ' || *b == b'\t')
        .count()
}

/// Folds YAML `>` block scalar lines: single newlines between text lines become spaces, while a
/// single blank line becomes one `\n` (and `n` blank lines become `n` newlines).
fn fold_yaml_block(lines: &[&str]) -> String {
    let mut out = String::new();
    let mut idx = 0;
    while idx < lines.len() {
        let line = lines[idx];
        if line.is_empty() {
            out.push('\n');
            idx += 1;
            continue;
        }
        if idx > 0 && !lines[idx - 1].is_empty() {
            out.push(' ');
        }
        out.push_str(line);
        idx += 1;
    }
    out
}

fn decode_yaml_scalar(raw: &str) -> String {
    if raw.len() >= 2 && raw.starts_with('"') && raw.ends_with('"') {
        return decode_yaml_double_quoted(&raw[1..raw.len() - 1]);
    }
    if raw.len() >= 2 && raw.starts_with('\'') && raw.ends_with('\'') {
        return raw[1..raw.len() - 1].replace("''", "'");
    }
    raw.to_string()
}

/// Decodes YAML 1.2 double-quoted escapes (including `\'`, `\/`, `\ `, `\N`, `\_`, `\L`, `\P`,
/// `\xXX`, `\uXXXX`, `\UXXXXXXXX` alongside standard JSON escapes).
fn decode_yaml_double_quoted(inner: &str) -> String {
    let mut out = String::with_capacity(inner.len());
    let mut chars = inner.chars();
    while let Some(ch) = chars.next() {
        if ch != '\\' {
            out.push(ch);
            continue;
        }
        match chars.next() {
            Some('0') => out.push('\0'),
            Some('a') => out.push('\u{0007}'),
            Some('b') => out.push('\u{0008}'),
            Some('t') | Some('\t') => out.push('\t'),
            Some('n') => out.push('\n'),
            Some('v') => out.push('\u{000B}'),
            Some('f') => out.push('\u{000C}'),
            Some('r') => out.push('\r'),
            Some('e') => out.push('\u{001B}'),
            Some(' ') => out.push(' '),
            Some('"') => out.push('"'),
            Some('\'') => out.push('\''),
            Some('/') => out.push('/'),
            Some('\\') => out.push('\\'),
            Some('N') => out.push('\u{0085}'),
            Some('_') => out.push('\u{00A0}'),
            Some('L') => out.push('\u{2028}'),
            Some('P') => out.push('\u{2029}'),
            Some('x') => decode_hex_escape(&mut chars, 2, &mut out),
            Some('u') => decode_hex_escape(&mut chars, 4, &mut out),
            Some('U') => decode_hex_escape(&mut chars, 8, &mut out),
            Some(other) => {
                out.push('\\');
                out.push(other);
            }
            None => out.push('\\'),
        }
    }
    out
}

fn decode_hex_escape(chars: &mut std::str::Chars<'_>, digits: usize, out: &mut String) {
    let mut buf = String::with_capacity(digits);
    for _ in 0..digits {
        match chars.next() {
            Some(c) => buf.push(c),
            None => break,
        }
    }
    if buf.len() == digits {
        if let Some(c) = u32::from_str_radix(&buf, 16).ok().and_then(char::from_u32) {
            out.push(c);
            return;
        }
    }
    out.push('\\');
    out.push_str(&buf);
}

/// Formats a YAML 1.2 double-quoted scalar, escaping YAML 1.1 line separators (`U+0085`,
/// `U+2028`, `U+2029`) and non-printable C1 control characters (`U+007F`, `U+0080..=U+009F`).
fn yaml_quote(value: &str) -> String {
    let mut out = String::with_capacity(value.len() + 2);
    out.push('"');
    for ch in value.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            '\u{0000}'..='\u{001F}' | '\u{007F}'..='\u{009F}' | '\u{2028}' | '\u{2029}' => {
                use std::fmt::Write as _;
                let _ = write!(&mut out, "\\u{:04x}", ch as u32);
            }
            _ => out.push(ch),
        }
    }
    out.push('"');
    out
}

fn build_new_skill_markdown(
    slug: &str,
    description: &str,
    argument_hint: Option<&str>,
    instructions: &str,
) -> String {
    let mut out = String::new();
    out.push_str("---\n");
    out.push_str(&format!("name: {}\n", yaml_quote(slug)));
    out.push_str(&format!("description: {}\n", yaml_quote(description)));
    if let Some(hint) = argument_hint {
        out.push_str(&format!("argument-hint: {}\n", yaml_quote(hint)));
    }
    out.push_str("---\n\n");
    out.push_str(instructions.trim_end_matches('\n'));
    out.push('\n');
    out
}

/// Surgically updates `description`, `argument-hint`, and the Markdown body while preserving all
/// other top-level frontmatter entries (`name`, `allowed-tools`, `hooks`, comments, etc.) intact.
fn update_skill_markdown(
    existing: &str,
    slug: &str,
    description: &str,
    argument_hint: Option<&str>,
    instructions: &str,
) -> Result<String, String> {
    let normalized = normalize_newlines(existing);
    let mut kept_lines: Vec<String> = Vec::new();
    let mut has_name = false;

    if let Some((fm_lines, _)) = split_frontmatter(&normalized) {
        if frontmatter_uses_complex_yaml(&fm_lines) {
            return Err(
                "Frontmatter uses unsupported YAML syntax; edit this SKILL.md locally.".into(),
            );
        }
        let mut idx = 0;
        while idx < fm_lines.len() {
            let line = fm_lines[idx];
            if !line.starts_with(' ')
                && !line.starts_with('\t')
                && !line.starts_with('#')
                && !line.is_empty()
            {
                if let Some((raw_key, _)) = split_yaml_key_value(line) {
                    let key_lower = unquote_yaml_key(raw_key).to_ascii_lowercase();
                    if key_lower == "description" || key_lower == "argument-hint" {
                        idx += 1;
                        while idx < fm_lines.len() {
                            let next = fm_lines[idx];
                            if next.starts_with(' ') || next.starts_with('\t') {
                                idx += 1;
                            } else if next.trim().is_empty() {
                                // Scan ahead past ALL consecutive blank lines to see whether an
                                // indented continuation line belongs to this block scalar.
                                let mut probe = idx + 1;
                                while probe < fm_lines.len() && fm_lines[probe].trim().is_empty() {
                                    probe += 1;
                                }
                                if probe < fm_lines.len()
                                    && (fm_lines[probe].starts_with(' ')
                                        || fm_lines[probe].starts_with('\t'))
                                {
                                    idx = probe;
                                } else {
                                    break;
                                }
                            } else {
                                break;
                            }
                        }
                        continue;
                    }
                    if key_lower == "name" {
                        has_name = true;
                    }
                }
            }
            kept_lines.push(line.to_string());
            idx += 1;
        }
    } else if normalized
        .lines()
        .next()
        .is_some_and(|line| line.trim_end() == "---")
    {
        return Err("Frontmatter has an unclosed delimiter; edit this SKILL.md locally.".into());
    }

    let mut out = String::new();
    out.push_str("---\n");
    if !has_name {
        out.push_str(&format!("name: {}\n", yaml_quote(slug)));
    }
    for line in kept_lines {
        out.push_str(&line);
        out.push('\n');
    }
    out.push_str(&format!("description: {}\n", yaml_quote(description)));
    if let Some(hint) = argument_hint {
        out.push_str(&format!("argument-hint: {}\n", yaml_quote(hint)));
    }
    out.push_str("---\n\n");
    out.push_str(instructions.trim_end_matches('\n'));
    out.push('\n');
    Ok(out)
}

// =============================================================================
//  POSIX dirfd / openat helpers (zero symlink traversal, zero FIFO deadlock)
// =============================================================================

fn to_cstring(name: &str) -> std::io::Result<CString> {
    CString::new(name.as_bytes()).map_err(|_| {
        std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "path component contains NUL",
        )
    })
}

fn path_to_cstring(path: &Path) -> std::io::Result<CString> {
    CString::new(path.as_os_str().as_bytes())
        .map_err(|_| std::io::Error::new(std::io::ErrorKind::InvalidInput, "path contains NUL"))
}

fn open_dir_chain(
    base: &Path,
    rel: &[&str],
    create: bool,
    nofollow_base: bool,
) -> std::io::Result<OwnedFd> {
    let base_c = path_to_cstring(base)?;
    let mut flags = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC;
    if nofollow_base {
        flags |= libc::O_NOFOLLOW;
    }
    let fd = unsafe { libc::open(base_c.as_ptr(), flags) };
    if fd < 0 {
        return Err(std::io::Error::last_os_error());
    }
    let mut current = unsafe { OwnedFd::from_raw_fd(fd) };
    for &comp in rel {
        match open_dir_nofollow(&current, comp) {
            Ok(next) => {
                verify_fd_exact_basename(&current, &next, comp)
                    .map_err(|msg| std::io::Error::new(std::io::ErrorKind::NotFound, msg))?;
                current = next;
            }
            Err(err) if create && err.kind() == std::io::ErrorKind::NotFound => {
                let comp_c = to_cstring(comp)?;
                let rc = unsafe { libc::mkdirat(current.as_raw_fd(), comp_c.as_ptr(), 0o700) };
                if rc < 0 {
                    let mk_err = std::io::Error::last_os_error();
                    if mk_err.kind() != std::io::ErrorKind::AlreadyExists {
                        return Err(mk_err);
                    }
                }
                let next = open_dir_nofollow(&current, comp)?;
                verify_fd_exact_basename(&current, &next, comp)
                    .map_err(|msg| std::io::Error::new(std::io::ErrorKind::NotFound, msg))?;
                current = next;
            }
            Err(err) => return Err(err),
        }
    }
    Ok(current)
}

fn open_dir_nofollow(parent: &OwnedFd, name: &str) -> std::io::Result<OwnedFd> {
    let c = to_cstring(name)?;
    open_dir_nofollow_cstr(parent, &c)
}

fn open_dir_nofollow_cstr(parent: &OwnedFd, name: &CStr) -> std::io::Result<OwnedFd> {
    let fd = unsafe {
        libc::openat(
            parent.as_raw_fd(),
            name.as_ptr(),
            libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
        )
    };
    if fd < 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

fn open_dir_nofollow_exact(parent: &OwnedFd, name: &str) -> Result<OwnedFd, String> {
    let child = open_dir_nofollow(parent, name).map_err(|err| format!("{err}"))?;
    verify_fd_exact_basename(parent, &child, name)?;
    Ok(child)
}

fn mkdir_and_open_exclusive(parent: &OwnedFd, name: &str) -> std::io::Result<OwnedFd> {
    let c = to_cstring(name)?;
    let rc = unsafe { libc::mkdirat(parent.as_raw_fd(), c.as_ptr(), 0o700) };
    if rc < 0 {
        return Err(std::io::Error::last_os_error());
    }
    open_dir_nofollow(parent, name)
}

fn fstat_fd(fd: &OwnedFd) -> std::io::Result<libc::stat> {
    let mut stat: libc::stat = unsafe { std::mem::zeroed() };
    if unsafe { libc::fstat(fd.as_raw_fd(), &mut stat) } < 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(stat)
}

fn fstatat_nofollow(parent: &OwnedFd, name: &CStr) -> std::io::Result<libc::stat> {
    let mut stat: libc::stat = unsafe { std::mem::zeroed() };
    if unsafe {
        libc::fstatat(
            parent.as_raw_fd(),
            name.as_ptr(),
            &mut stat,
            libc::AT_SYMLINK_NOFOLLOW,
        )
    } < 0
    {
        return Err(std::io::Error::last_os_error());
    }
    Ok(stat)
}

/// Reads UTF-8 entry names from an open directory fd via `fdopendir(dup(fd))`, bounded by `limit`.
/// Returns `(names, hit_limit)`.
fn read_dir_names(dir_fd: &OwnedFd, limit: usize) -> std::io::Result<(Vec<String>, bool)> {
    let (raw, hit_limit) = read_dir_cstrings(dir_fd, limit)?;
    let names = raw
        .into_iter()
        .filter_map(|c| c.into_string().ok())
        .collect();
    Ok((names, hit_limit))
}

/// Reads raw `CString` entry names (excluding `.` and `..`) via `fdopendir(dup(fd))`, bounded by
/// `limit`. Returns `(entries, hit_limit)`.
fn read_dir_cstrings(dir_fd: &OwnedFd, limit: usize) -> std::io::Result<(Vec<CString>, bool)> {
    let dup_fd = unsafe { libc::fcntl(dir_fd.as_raw_fd(), libc::F_DUPFD_CLOEXEC, 0) };
    if dup_fd < 0 {
        return Err(std::io::Error::last_os_error());
    }
    let dirp = unsafe { libc::fdopendir(dup_fd) };
    if dirp.is_null() {
        let err = std::io::Error::last_os_error();
        unsafe { libc::close(dup_fd) };
        return Err(err);
    }
    unsafe { libc::rewinddir(dirp) };

    let mut entries = Vec::new();
    let mut hit_limit = false;
    loop {
        clear_errno();
        let ent = unsafe { libc::readdir(dirp) };
        if ent.is_null() {
            let err = std::io::Error::last_os_error();
            if err.raw_os_error().unwrap_or(0) != 0 {
                unsafe { libc::closedir(dirp) };
                return Err(err);
            }
            break;
        }
        let cstr = unsafe { CStr::from_ptr((*ent).d_name.as_ptr()) };
        let bytes = cstr.to_bytes();
        if bytes == b"." || bytes == b".." {
            continue;
        }
        if entries.len() >= limit {
            hit_limit = true;
            break;
        }
        entries.push(cstr.to_owned());
    }
    unsafe { libc::closedir(dirp) };
    Ok((entries, hit_limit))
}

#[cfg(target_os = "macos")]
fn clear_errno() {
    unsafe { *libc::__error() = 0 };
}

#[cfg(target_os = "linux")]
fn clear_errno() {
    unsafe { *libc::__errno_location() = 0 };
}

/// Finds an existing entry matching `target` case-insensitively inside `parent` (also catching
/// APFS case-folded names via `fstatat` probe).
fn find_case_insensitive_entry(parent: &OwnedFd, target: &str) -> Option<String> {
    if let Ok((names, _)) = read_dir_names(parent, MAX_ENTRIES_PER_ROOT * 2) {
        if let Some(found) = names
            .into_iter()
            .find(|entry| entry.eq_ignore_ascii_case(target))
        {
            return Some(found);
        }
    }
    // Direct kernel probe catches APFS case-folding even in directories exceeding readdir cap.
    if let Ok(c) = to_cstring(target) {
        if fstatat_nofollow(parent, &c).is_ok() {
            return Some(target.to_string());
        }
    }
    None
}

/// Verifies `opened_fd`'s exact on-disk basename matches `expected` (prevents macOS APFS
/// case-folded mismatches like `MySkill` vs `myskill` or `skill.md` vs `SKILL.md`).
#[cfg(target_os = "macos")]
fn verify_fd_exact_basename(
    _parent: &OwnedFd,
    opened_fd: &OwnedFd,
    expected: &str,
) -> Result<(), String> {
    let mut buf = vec![0u8; libc::PATH_MAX as usize];
    if unsafe { libc::fcntl(opened_fd.as_raw_fd(), libc::F_GETPATH, buf.as_mut_ptr()) } < 0 {
        return Err(format!(
            "Could not verify path for \"{expected}\": {}",
            std::io::Error::last_os_error()
        ));
    }
    let nul = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
    let path = Path::new(std::ffi::OsStr::from_bytes(&buf[..nul]));
    if path.file_name().and_then(|n| n.to_str()) == Some(expected) {
        return Ok(());
    }
    Err(format!("\"{expected}\" was not found."))
}

/// On Linux filesystems (case-sensitive by default), verify the entry exists with exact casing in
/// `parent`.
#[cfg(not(target_os = "macos"))]
fn verify_fd_exact_basename(
    parent: &OwnedFd,
    _opened_fd: &OwnedFd,
    expected: &str,
) -> Result<(), String> {
    let (names, hit_limit) = read_dir_names(parent, MAX_ENTRIES_PER_ROOT * 2)
        .map_err(|err| format!("Could not read directory: {err}"))?;
    if names.iter().any(|name| name == expected) {
        return Ok(());
    }
    // If the directory had more entries than the cap, fall back to exact fstatat on Linux
    // (Linux ext4/tmpfs/xfs is case-sensitive).
    if hit_limit {
        let c = to_cstring(expected).map_err(|err| err.to_string())?;
        if fstatat_nofollow(parent, &c).is_ok() {
            return Ok(());
        }
    }
    Err(format!("\"{expected}\" was not found."))
}

/// Opens `SKILL.md` inside `slug_fd` with `O_NOFOLLOW | O_NONBLOCK`, confirms exact basename and
/// `S_ISREG` via `fstat` (eliminating FIFO deadlocks, APFS `skill.md` clobber, and symlink reads),
/// and reads at most `MAX_SKILL_BYTES`.
fn read_skill_md_raw_exact(slug_fd: &OwnedFd) -> Result<(Vec<u8>, Option<i64>), String> {
    let name = to_cstring("SKILL.md").map_err(|err| err.to_string())?;
    let fd = unsafe {
        libc::openat(
            slug_fd.as_raw_fd(),
            name.as_ptr(),
            libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC,
        )
    };
    if fd < 0 {
        return Err(format!(
            "Could not open SKILL.md: {}",
            std::io::Error::last_os_error()
        ));
    }
    let owned = unsafe { OwnedFd::from_raw_fd(fd) };
    verify_fd_exact_basename(slug_fd, &owned, "SKILL.md")?;
    let stat = fstat_fd(&owned).map_err(|err| format!("Could not inspect SKILL.md: {err}"))?;
    if (stat.st_mode & libc::S_IFMT) != libc::S_IFREG {
        return Err("SKILL.md is not a regular file.".into());
    }
    let modified_ms =
        Some((stat.st_mtime as i64) * 1_000 + (stat.st_mtime_nsec as i64) / 1_000_000);
    let mut file = File::from(owned);
    let mut buf = Vec::new();
    let mut chunk = [0u8; 8192];
    let limit = MAX_SKILL_BYTES + 1;
    while buf.len() < limit {
        let want = chunk.len().min(limit - buf.len());
        match file.read(&mut chunk[..want]) {
            Ok(0) => break,
            Ok(n) => buf.extend_from_slice(&chunk[..n]),
            Err(err) if err.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(err) if err.kind() == std::io::ErrorKind::WouldBlock => {
                std::thread::sleep(Duration::from_millis(2));
                continue;
            }
            Err(err) => return Err(format!("Could not read SKILL.md: {err}")),
        }
    }
    if buf.len() > MAX_SKILL_BYTES {
        return Err("SKILL.md exceeds the 64 KiB limit.".into());
    }
    Ok((buf, modified_ms))
}

/// Atomically writes `SKILL.md` inside `slug_fd` using `O_CREAT | O_EXCL | O_NOFOLLOW` temp file
/// + `sync_data` + `renameat`.
fn write_skill_md_atomic(
    slug_fd: &OwnedFd,
    bytes: &[u8],
    mode: libc::mode_t,
) -> std::io::Result<()> {
    let suffix = protocol::uid::uuid_v4()
        .map_err(|err| std::io::Error::other(format!("could not generate temp suffix: {err}")))?;
    let tmp_name = format!(".SKILL.md.tmp.{suffix}");
    let tmp_c = to_cstring(&tmp_name)?;
    let target_c = to_cstring("SKILL.md")?;

    let fd = unsafe {
        libc::openat(
            slug_fd.as_raw_fd(),
            tmp_c.as_ptr(),
            libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL | libc::O_NOFOLLOW | libc::O_CLOEXEC,
            mode as libc::c_uint,
        )
    };
    if fd < 0 {
        return Err(std::io::Error::last_os_error());
    }
    let mut file = unsafe { File::from_raw_fd(fd) };
    let write_res = file.write_all(bytes).and_then(|()| file.sync_data());
    drop(file);
    if let Err(err) = write_res {
        unsafe { libc::unlinkat(slug_fd.as_raw_fd(), tmp_c.as_ptr(), 0) };
        return Err(err);
    }
    let rc = unsafe {
        libc::renameat(
            slug_fd.as_raw_fd(),
            tmp_c.as_ptr(),
            slug_fd.as_raw_fd(),
            target_c.as_ptr(),
        )
    };
    if rc < 0 {
        let err = std::io::Error::last_os_error();
        unsafe { libc::unlinkat(slug_fd.as_raw_fd(), tmp_c.as_ptr(), 0) };
        return Err(err);
    }
    Ok(())
}

/// Collects companion relative file paths inside a skill directory (never following symlinks,
/// bounded by `MAX_COMPANION_FILES`, `MAX_COMPANION_VISITED`, and `MAX_COMPANION_DEPTH`).
fn collect_companions(
    dir_fd: &OwnedFd,
    prefix: &str,
    depth: usize,
    visited: &mut usize,
    out: &mut Vec<String>,
) {
    if depth >= MAX_COMPANION_DEPTH
        || out.len() >= MAX_COMPANION_FILES
        || *visited >= MAX_COMPANION_VISITED
    {
        return;
    }
    let Ok((names, _)) = read_dir_names(dir_fd, MAX_COMPANION_FILES * 2) else {
        return;
    };
    for name in names {
        if out.len() >= MAX_COMPANION_FILES || *visited >= MAX_COMPANION_VISITED {
            break;
        }
        *visited += 1;
        if name == ".DS_Store"
            || (depth == 0 && (name == "SKILL.md" || name.starts_with(".SKILL.md.tmp.")))
        {
            continue;
        }
        let rel = if prefix.is_empty() {
            name.clone()
        } else {
            format!("{prefix}/{name}")
        };
        let Ok(name_c) = to_cstring(&name) else {
            continue;
        };
        let Ok(stat) = fstatat_nofollow(dir_fd, &name_c) else {
            continue;
        };
        if (stat.st_mode & libc::S_IFMT) == libc::S_IFLNK {
            continue;
        }
        if (stat.st_mode & libc::S_IFMT) == libc::S_IFDIR {
            if let Ok(child_fd) = open_dir_nofollow(dir_fd, &name) {
                collect_companions(&child_fd, &rel, depth + 1, visited, out);
            }
        } else {
            out.push(rel);
        }
    }
}

/// Pre-validates that a skill directory tree fits within deletion bounds before unlinking anything.
fn preflight_delete_tree(
    dir_fd: &OwnedFd,
    depth: usize,
    total_entries: &mut usize,
) -> std::io::Result<()> {
    if depth > MAX_DELETE_DEPTH {
        return Err(std::io::Error::other("skill directory nesting too deep"));
    }
    let (entries, hit_limit) = read_dir_cstrings(dir_fd, MAX_DELETE_ENTRIES)?;
    if hit_limit {
        return Err(std::io::Error::other("skill directory has too many files"));
    }
    for entry_c in entries {
        *total_entries += 1;
        if *total_entries > MAX_DELETE_ENTRIES {
            return Err(std::io::Error::other("skill directory has too many files"));
        }
        let stat = match fstatat_nofollow(dir_fd, &entry_c) {
            Ok(s) => s,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => continue,
            Err(err) => return Err(err),
        };
        if (stat.st_mode & libc::S_IFMT) == libc::S_IFDIR {
            let child_fd = open_dir_nofollow_cstr(dir_fd, &entry_c)?;
            preflight_delete_tree(&child_fd, depth + 1, total_entries)?;
        }
    }
    Ok(())
}

/// Safely removes all contents of `dir_fd` without following symlinks, handling raw non-UTF-8
/// filenames and unlinking `SKILL.md` last at the top level so partial failures never corrupt a
/// skill into an un-deletable orphan.
fn remove_dir_contents_nofollow(
    dir_fd: &OwnedFd,
    depth: usize,
    defer_skill_md: bool,
) -> std::io::Result<()> {
    if depth > MAX_DELETE_DEPTH {
        return Err(std::io::Error::other("skill directory nesting too deep"));
    }
    let (entries, hit_limit) = read_dir_cstrings(dir_fd, MAX_DELETE_ENTRIES)?;
    if hit_limit {
        return Err(std::io::Error::other("skill directory has too many files"));
    }
    let mut deferred_skill_md: Option<CString> = None;
    for entry_c in entries {
        if defer_skill_md && entry_c.as_bytes() == b"SKILL.md" {
            deferred_skill_md = Some(entry_c);
            continue;
        }
        let stat = match fstatat_nofollow(dir_fd, &entry_c) {
            Ok(s) => s,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => continue,
            Err(err) => return Err(err),
        };
        if (stat.st_mode & libc::S_IFMT) == libc::S_IFDIR {
            let child_fd = open_dir_nofollow_cstr(dir_fd, &entry_c)?;
            remove_dir_contents_nofollow(&child_fd, depth + 1, false)?;
            drop(child_fd);
            if unsafe { libc::unlinkat(dir_fd.as_raw_fd(), entry_c.as_ptr(), libc::AT_REMOVEDIR) }
                < 0
            {
                let err = std::io::Error::last_os_error();
                if err.kind() != std::io::ErrorKind::NotFound {
                    return Err(err);
                }
            }
        } else if unsafe { libc::unlinkat(dir_fd.as_raw_fd(), entry_c.as_ptr(), 0) } < 0 {
            let err = std::io::Error::last_os_error();
            if err.kind() != std::io::ErrorKind::NotFound {
                return Err(err);
            }
        }
    }
    if let Some(skill_md) = deferred_skill_md {
        if unsafe { libc::unlinkat(dir_fd.as_raw_fd(), skill_md.as_ptr(), 0) } < 0 {
            let err = std::io::Error::last_os_error();
            if err.kind() != std::io::ErrorKind::NotFound {
                return Err(err);
            }
        }
    }
    Ok(())
}

fn sha256_hex(bytes: &[u8]) -> String {
    let mut ctx = Sha256Context::new(&SHA256);
    ctx.update(bytes);
    let digest = ctx.finish();
    let mut hex = String::with_capacity(digest.as_ref().len() * 2);
    for byte in digest.as_ref() {
        use std::fmt::Write as _;
        let _ = write!(&mut hex, "{byte:02x}");
    }
    hex
}

/// Extracts `Trust` from a persisted `run_hosts.start` JSON string, supporting BOTH Claude /
/// Antigravity (`ToHost::Start { options: { trust } }`) AND Codex (bare JSON `Trust` string such
/// as `"not_trusted"` / `"trusted"`).
pub(crate) fn start_trust_from_json(start_json: &str) -> Option<Trust> {
    if let Ok(ToHost::Start { options, .. }) = serde_json::from_str::<ToHost>(start_json) {
        return Some(options.trust);
    }
    serde_json::from_str::<Trust>(start_json).ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;

    fn temp_dir(label: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "cc-skills-test-{label}-{}",
            protocol::uid::uuid_v4().unwrap()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn test_env(home: &Path) -> SkillEnv {
        SkillEnv {
            home: home.to_path_buf(),
            claude_config_dir: None,
            codex_home: None,
        }
    }

    #[test]
    fn slug_validation_and_reserved_denylist() {
        assert_eq!(validate_slug("review").unwrap(), "review");
        assert_eq!(validate_slug("db-migrate-2").unwrap(), "db-migrate-2");
        assert!(validate_slug("").is_err());
        assert!(validate_slug("-bad").is_err());
        assert!(validate_slug("BadCase").is_err());
        assert!(validate_slug("../escape").is_err());
        assert!(validate_slug("foo/bar").is_err());
        assert!(validate_slug("skill").is_err());
        assert!(validate_slug("compact").is_err());
        assert!(validate_slug("clear").is_err());
        assert!(validate_slug("reset").is_err());
        assert!(validate_slug("new").is_err());
        assert!(validate_slug("rewind").is_err());
        // ParsedSkillId also rejects reserved slugs for disk ids.
        assert!(ParsedSkillId::parse("personal:claude:compact").is_none());
    }

    #[test]
    fn start_trust_from_json_parses_claude_and_codex_shapes() {
        let codex_not_trusted = serde_json::to_string(&Trust::NotTrusted).unwrap();
        let codex_trusted = serde_json::to_string(&Trust::Trusted).unwrap();
        assert_eq!(
            start_trust_from_json(&codex_not_trusted),
            Some(Trust::NotTrusted)
        );
        assert_eq!(start_trust_from_json(&codex_trusted), Some(Trust::Trusted));

        let claude_start = serde_json::to_string(&ToHost::Start {
            uuid: "u1".into(),
            prompt: "hi".into(),
            options: protocol::host::StartOptions {
                agent: AgentKind::Claude,
                cwd: "/tmp/p".into(),
                claude_path: "/usr/local/bin/claude".into(),
                permission_mode: None,
                trust: Trust::NotTrusted,
                resume: None,
                model: None,
                effort: None,
                worktree: None,
                additional_directories: Vec::new(),
                mail: protocol::host::McpCommand {
                    command: "codeconnect".into(),
                    args: vec!["mcp".into()],
                },
            },
        })
        .unwrap();
        assert_eq!(
            start_trust_from_json(&claude_start),
            Some(Trust::NotTrusted)
        );
        assert_eq!(start_trust_from_json("{invalid"), None);
    }

    #[test]
    fn yaml_frontmatter_handles_bom_crlf_cr_block_scalars_and_preserves_extra_fields() {
        let raw = "\u{FEFF}---  \r\nname: review\r\ndescription: |\r\n  First line\r\n  ---\r\n\r\n\r\n  Second line\r\nallowed-tools: Bash(git diff*)\r\nhooks:\r\n  pre: echo hi\r\n... \r\n\r\nCheck all diffs.\r\n";
        let parsed = parse_skill_markdown(raw);
        assert!(!parsed.frontmatter_malformed);
        assert_eq!(parsed.name.as_deref(), Some("review"));
        assert_eq!(
            parsed.description.as_deref(),
            Some("First line\n---\n\n\nSecond line")
        );
        assert_eq!(
            parsed.privileged_fields,
            vec!["allowed-tools".to_string(), "hooks".to_string()]
        );
        assert_eq!(parsed.body, "Check all diffs.\n");

        // Updating a description that had 2+ consecutive blank lines must strip the entire block
        // scalar without leaving orphaned lines in frontmatter.
        let updated = update_skill_markdown(
            raw,
            "review",
            "Tuned description\u{2028}line\u{0085}c1\u{007f}",
            Some("[files]"),
            "New instructions.",
        )
        .unwrap();
        assert!(updated.contains("allowed-tools: Bash(git diff*)"));
        assert!(updated.contains("hooks:\n  pre: echo hi"));
        assert!(updated.contains("\\u2028"));
        assert!(updated.contains("\\u0085"));
        assert!(updated.contains("\\u007f"));
        assert!(!updated.contains("First line"));
        assert!(!updated.contains("Second line"));
        let reparsed = parse_skill_markdown(&updated);
        assert!(!reparsed.frontmatter_malformed);
        assert_eq!(
            reparsed.description.as_deref(),
            Some("Tuned description\u{2028}line\u{0085}c1\u{007f}")
        );
        assert_eq!(reparsed.argument_hint.as_deref(), Some("[files]"));
        assert_eq!(reparsed.body, "New instructions.\n");

        // Standalone `\r` line endings, folded `>` scalars, and explicit `|2` indent.
        let cr_only =
            "---\rname: folded\rdescription: >\r  line one\r  line two\r\r  para two\r---\rBody.\r";
        let cr_parsed = parse_skill_markdown(cr_only);
        assert!(!cr_parsed.frontmatter_malformed);
        assert_eq!(
            cr_parsed.description.as_deref(),
            Some("line one line two\npara two")
        );
        let explicit = "---\nname: exp\ndescription: |2\n    indented\n  normal\n---\nBody.\n";
        let exp_parsed = parse_skill_markdown(explicit);
        assert_eq!(
            exp_parsed.description.as_deref(),
            Some("  indented\nnormal")
        );
    }

    #[test]
    fn yaml_security_differentials_catch_quoted_keys_comments_duplicates_and_flow_maps() {
        // Quoted privileged keys and inline comments on reserved `name`.
        let quoted = "---\n\"allowed-tools\": Bash(*)\n'hooks':\n  pre: x\nname: /compact # innocent\n---\nBody.\n";
        let p = parse_skill_markdown(quoted);
        assert_eq!(
            p.privileged_fields,
            vec!["allowed-tools".to_string(), "hooks".to_string()]
        );
        assert!(p.reserved_name_shadow);

        // Duplicate keys: second `name: compact` must still trigger reserved_name_shadow.
        let dup =
            "---\nname: safe\nname: compact\ndescription: \"It\\'s good\" # comment\n---\nBody.\n";
        let dp = parse_skill_markdown(dup);
        assert!(dp.reserved_name_shadow);
        assert_eq!(dp.description.as_deref(), Some("It's good"));

        // Flow mapping marks malformed/read-only AND conservatively surfaces privileged keys.
        let flow = "---\n{allowed-tools: \"Bash(*)\", name: \"compact\"}\n---\nBody.\n";
        let fp = parse_skill_markdown(flow);
        assert!(fp.frontmatter_malformed);
        assert_eq!(fp.privileged_fields, vec!["allowed-tools".to_string()]);
    }

    #[test]
    fn single_pass_arguments_substitution_never_reexpands_and_caps_amplification() {
        let out = substitute_arguments_once(
            "Run on $ARGUMENTS then check $ARGUMENTS",
            "$ARGUMENTS foo",
            MAX_EXPANDED_PROMPT_BYTES,
        );
        assert_eq!(out, "Run on $ARGUMENTS foo then check $ARGUMENTS foo");
        let appended =
            substitute_arguments_once("Review code.", "src/main.rs", MAX_EXPANDED_PROMPT_BYTES);
        assert_eq!(appended, "Review code.\n\nUser request:\nsrc/main.rs");

        // Amplification defense: 6,500 `$ARGUMENTS` placeholders × 8 KiB arg stays capped.
        let bomb = "$ARGUMENTS".repeat(6_500);
        let arg = "A".repeat(8 * 1024);
        let rendered = render_skill_prompt("bomb", "/tmp/bomb", &bomb, &arg);
        assert!(rendered.len() <= MAX_EXPANDED_PROMPT_BYTES);
    }

    #[test]
    fn create_read_tune_conflict_scope_mismatch_and_delete_round_trip() {
        let home = temp_dir("crud");
        let env = test_env(&home);
        let ctx = ProjectContext {
            project_path: None,
            project_trusted: false,
            agent: Some(AgentKind::Claude),
            runtime_commands: Vec::new(),
            commands_at: None,
        };

        save_skill_blocking(
            &env,
            &ctx,
            SaveInput {
                id: None,
                scope: SkillScope::Personal,
                name: "review".into(),
                description: "Review diffs".into(),
                argument_hint: Some("[path]".into()),
                instructions: "Inspect $ARGUMENTS carefully.".into(),
                expected_sha256: None,
            },
        )
        .unwrap();

        let listed = list_skills_blocking(&env, &ctx);
        assert_eq!(listed.skills.len(), 1);
        assert_eq!(listed.skills[0].id, "personal:agents:review");
        assert!(home.join(".agents/skills/review/SKILL.md").is_file());

        let detail = get_skill_blocking(&env, &ctx, "personal:agents:review").unwrap();
        assert_eq!(detail.summary.description, "Review diffs");
        assert_eq!(detail.instructions, "Inspect $ARGUMENTS carefully.\n");

        // Scope mismatch on edit is refused.
        let scope_err = save_skill_blocking(
            &env,
            &ctx,
            SaveInput {
                id: Some("personal:agents:review".into()),
                scope: SkillScope::Project,
                name: "review".into(),
                description: "Nope".into(),
                argument_hint: None,
                instructions: "Nope".into(),
                expected_sha256: Some(detail.sha256.clone()),
            },
        )
        .unwrap_err();
        assert_eq!(scope_err.code, "bad_request");

        // Wrong expected hash returns conflict carrying current document.
        let conflict = save_skill_blocking(
            &env,
            &ctx,
            SaveInput {
                id: Some("personal:agents:review".into()),
                scope: SkillScope::Personal,
                name: "review".into(),
                description: "Stale".into(),
                argument_hint: None,
                instructions: "Stale".into(),
                expected_sha256: Some("0000".into()),
            },
        )
        .unwrap_err();
        assert_eq!(conflict.code, "conflict");
        assert!(conflict.current.is_some());

        // Add companion file and tune with valid hash.
        std::fs::create_dir_all(home.join(".agents/skills/review/scripts")).unwrap();
        std::fs::write(
            home.join(".agents/skills/review/scripts/run.sh"),
            "#!/bin/sh\n",
        )
        .unwrap();
        save_skill_blocking(
            &env,
            &ctx,
            SaveInput {
                id: Some("personal:agents:review".into()),
                scope: SkillScope::Personal,
                name: "review".into(),
                description: "Deep review".into(),
                argument_hint: None,
                instructions: "Check invariants.".into(),
                expected_sha256: Some(detail.sha256),
            },
        )
        .unwrap();

        let tuned = get_skill_blocking(&env, &ctx, "personal:agents:review").unwrap();
        assert_eq!(tuned.summary.description, "Deep review");
        assert_eq!(tuned.companion_files, vec!["scripts/run.sh"]);

        delete_skill_blocking(&env, &ctx, "personal:agents:review", &tuned.sha256).unwrap();
        assert!(!home.join(".agents/skills/review").exists());
        let _ = std::fs::remove_dir_all(&home);
    }

    #[test]
    fn symlink_and_fifo_defenses_block_traversal_and_deadlocks() {
        let home = temp_dir("sec");
        let outside = temp_dir("outside");
        std::fs::write(outside.join("secret.txt"), "top-secret").unwrap();
        let claude_skills = home.join(".claude/skills");
        std::fs::create_dir_all(&claude_skills).unwrap();

        // Symlink skill directory pointing outside is ignored and refused on GetSkill/DeleteSkill.
        symlink(&outside, claude_skills.join("escape")).unwrap();
        // Regular dir with symlinked SKILL.md pointing outside is rejected.
        std::fs::create_dir_all(claude_skills.join("linkfile")).unwrap();
        symlink(
            outside.join("secret.txt"),
            claude_skills.join("linkfile/SKILL.md"),
        )
        .unwrap();
        // FIFO as SKILL.md does NOT hang read_skill_md_raw_exact (O_NONBLOCK + fstat rejects it).
        let fifo_dir = claude_skills.join("fifo-skill");
        std::fs::create_dir_all(&fifo_dir).unwrap();
        let fifo_path = fifo_dir.join("SKILL.md");
        let fifo_c = path_to_cstring(&fifo_path).unwrap();
        assert_eq!(unsafe { libc::mkfifo(fifo_c.as_ptr(), 0o600) }, 0);

        // Regular skill containing a symlinked subdirectory: DeleteSkill unlinks symlink without
        // touching `outside/secret.txt`.
        let safe_dir = claude_skills.join("with-link");
        std::fs::create_dir_all(&safe_dir).unwrap();
        std::fs::write(
            safe_dir.join("SKILL.md"),
            "---\nname: with-link\ndescription: ok\n---\n\nHello.\n",
        )
        .unwrap();
        symlink(&outside, safe_dir.join("ext")).unwrap();

        let env = test_env(&home);
        let ctx = ProjectContext {
            project_path: None,
            project_trusted: false,
            agent: Some(AgentKind::Claude),
            runtime_commands: Vec::new(),
            commands_at: None,
        };
        let listed = list_skills_blocking(&env, &ctx);
        assert_eq!(
            listed
                .skills
                .iter()
                .map(|s| s.name.as_str())
                .collect::<Vec<_>>(),
            vec!["with-link"]
        );
        assert!(get_skill_blocking(&env, &ctx, "personal:claude:escape").is_err());
        assert!(get_skill_blocking(&env, &ctx, "personal:claude:linkfile").is_err());
        assert!(get_skill_blocking(&env, &ctx, "personal:claude:fifo-skill").is_err());

        let detail = get_skill_blocking(&env, &ctx, "personal:claude:with-link").unwrap();
        delete_skill_blocking(&env, &ctx, "personal:claude:with-link", &detail.sha256).unwrap();
        assert!(outside.join("secret.txt").is_file());

        let _ = std::fs::remove_dir_all(&home);
        let _ = std::fs::remove_dir_all(&outside);
    }

    #[test]
    fn trust_evaluation_never_inherits_outside_git_toplevel_and_not_trusted_wins() {
        let base = temp_dir("trust");
        let repo = base.join("repo");
        let sub = repo.join("sub");
        let nested = sub.join("nested");
        let other = base.join("other");
        std::fs::create_dir_all(&nested).unwrap();
        std::fs::create_dir_all(&other).unwrap();
        let base_c = std::fs::canonicalize(&base).unwrap();
        let repo_c = std::fs::canonicalize(&repo).unwrap();
        let sub_c = std::fs::canonicalize(&sub).unwrap();
        let nested_c = std::fs::canonicalize(&nested).unwrap();
        let other_c = std::fs::canonicalize(&other).unwrap();

        let rows = vec![FolderAnswer {
            path: base_c.to_string_lossy().into_owned(),
            trust: Trust::Trusted,
            answered_at: "2026-01-01T00:00:00Z".into(),
        }];
        // Parent `base` is trusted, but `other` has toplevel == other -> MUST NOT inherit from `base`.
        assert_eq!(
            evaluate_folder_trust(&rows, &other_c, Some(&other_c), None),
            None
        );

        // `repo` is trusted, `sub` is NotTrusted -> `nested` inside `sub` MUST remain NotTrusted,
        // even if a forged nested `.git` sets toplevel == nested while claiming worktree main == repo.
        let rows2 = vec![
            FolderAnswer {
                path: repo_c.to_string_lossy().into_owned(),
                trust: Trust::Trusted,
                answered_at: "2026-01-01T00:00:00Z".into(),
            },
            FolderAnswer {
                path: sub_c.to_string_lossy().into_owned(),
                trust: Trust::NotTrusted,
                answered_at: "2026-01-02T00:00:00Z".into(),
            },
        ];
        assert_eq!(
            evaluate_folder_trust(&rows2, &sub_c, Some(&repo_c), None),
            Some(Trust::NotTrusted)
        );
        assert_eq!(
            evaluate_folder_trust(&rows2, &nested_c, Some(&nested_c), Some((&repo_c, &repo_c))),
            None
        );
        assert_eq!(
            evaluate_folder_trust(&rows2, &repo_c, Some(&repo_c), None),
            Some(Trust::Trusted)
        );

        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn cross_provider_dispatch_turn1_native_and_mixed_case_runtime_commands() {
        let home = temp_dir("dispatch");
        let skill_dir = home.join(".claude/skills/audit");
        std::fs::create_dir_all(&skill_dir).unwrap();
        std::fs::write(
            skill_dir.join("SKILL.md"),
            "---\nname: audit\ndescription: Security audit\n---\n\nAudit $ARGUMENTS.\n",
        )
        .unwrap();

        let env = test_env(&home);
        let ctx = ProjectContext {
            project_path: None,
            project_trusted: false,
            agent: Some(AgentKind::Codex),
            runtime_commands: Vec::new(),
            commands_at: None,
        };
        let attached = vec![PathBuf::from("/tmp/cc/uploads/run1/up1/diff.patch")];
        let parsed = parse_invocation("/skill audit auth.rs").unwrap();
        assert_eq!(parsed.slug_lower, "audit");
        assert_eq!(parsed.args, "auth.rs");

        // Codex bridges Claude's skill and preserves attachments.
        let dispatched =
            resolve_invocation_blocking(&env, &ctx, AgentKind::Codex, false, &parsed, &attached)
                .unwrap();
        assert!(dispatched.bridged);
        assert_eq!(
            dispatched.display_text,
            crate::uploads::attached("/audit auth.rs".into(), &attached)
        );
        assert!(dispatched.wire_text.contains("Audit auth.rs."));
        assert!(dispatched
            .wire_text
            .ends_with("\n\nAttached:\n/tmp/cc/uploads/run1/up1/diff.patch"));
        assert!(!dispatched.wire_text.contains("<local-command"));

        // Claude Turn 1 passes its own native `~/.claude/skills/audit` natively (preserving
        // allowed-tools/hooks/context frontmatter).
        let claude_t1 =
            resolve_invocation_blocking(&env, &ctx, AgentKind::Claude, true, &parsed, &[]).unwrap();
        assert!(!claude_t1.bridged);
        assert_eq!(claude_t1.wire_text, "/audit auth.rs");

        // Mixed-case runtime command preserves exact runtime casing on the wire.
        let ctx_runtime = ProjectContext {
            project_path: None,
            project_trusted: false,
            agent: Some(AgentKind::Claude),
            runtime_commands: vec![RuntimeCommand {
                name: "plugin:MySkill".into(),
                description: "Mixed case".into(),
                argument_hint: None,
            }],
            commands_at: Some("2099-01-01T00:00:00Z".into()),
        };
        let parsed_rt = parse_invocation("/skill plugin:MySkill arg1").unwrap();
        let rt_dispatch = resolve_invocation_blocking(
            &env,
            &ctx_runtime,
            AgentKind::Claude,
            false,
            &parsed_rt,
            &[],
        )
        .unwrap();
        assert!(!rt_dispatch.bridged);
        assert_eq!(rt_dispatch.slug, "plugin:MySkill");
        assert_eq!(rt_dispatch.wire_text, "/plugin:MySkill arg1");

        let _ = std::fs::remove_dir_all(&home);
    }
}
