//! `get_diff` — what has this agent actually changed?
//!
//! The event log knows every edit that was *attempted*, including the ones the
//! agent later undid. Only the working tree knows the net result, so this asks
//! git rather than replaying the log. It is a read-only observation of a
//! directory the daemon already tracks: the client names a session, never a
//! path, so no request can point this at somewhere else on the filesystem.
//!
//! Everything degrades to a `note` rather than an error. "This is not a git
//! repository" and "nothing has changed" produce the same empty diff and must
//! not look the same on the phone — an empty screen with no explanation is the
//! failure mode this exists to avoid.

use std::path::{Path, PathBuf};
use std::time::Duration;

use anyhow::{Context, Result};

/// launchd gives the daemon no PATH, so git is looked for where it lives.
const GIT_CANDIDATES: &[&str] = &[SHIM_GIT, "/opt/homebrew/bin/git", "/usr/local/bin/git"];

/// On every Mac, but on one without Apple's developer tools it is their
/// installer's stub: running it opens the dialog offering to install them. It
/// counts only when the tools are there with a git for it to run.
const SHIM_GIT: &str = "/usr/bin/git";

/// Ceiling for a `rev-parse` probe. Its answer is one word.
const PROBE_CAP: usize = 4 * 1024;

/// Ceiling for the untracked-file listing. Names, not contents.
const UNTRACKED_CAP: usize = 64 * 1024;

pub struct Diff {
    pub unified: String,
    pub truncated: bool,
    pub note: Option<String>,
    /// Every changed file, whole even when `unified` is cut; `None` when git could not list them.
    pub files: Option<Vec<protocol::ws::DiffFile>>,
    /// `files` was cut at [`protocol::ws::MAX_DIFF_FILES`].
    pub files_truncated: bool,
}

pub fn git_bin(configured: Option<&str>) -> Option<PathBuf> {
    if let Some(path) = configured.map(PathBuf::from) {
        if path.is_file() {
            return Some(path);
        }
    }
    GIT_CANDIDATES
        .iter()
        .map(PathBuf::from)
        .find(|path| path.is_file() && (path != Path::new(SHIM_GIT) || shim_has_git()))
}

/// Apple's active developer tools folder (`xcode-select -p`), queried once per daemon.
#[cfg(target_os = "macos")]
fn xcode_dev_dir() -> Option<&'static Path> {
    static DEV_DIR: std::sync::OnceLock<Option<PathBuf>> = std::sync::OnceLock::new();
    DEV_DIR
        .get_or_init(|| {
            let out = crate::spawn::output_std(
                std::process::Command::new("/usr/bin/xcode-select")
                    .arg("-p")
                    .stdin(std::process::Stdio::null())
                    .stderr(std::process::Stdio::null()),
            )
            .ok()
            .filter(|out| out.status.success())?;
            let text = String::from_utf8(out.stdout).ok()?;
            let trimmed = text.trim();
            (!trimmed.is_empty()).then(|| PathBuf::from(trimmed))
        })
        .as_deref()
}

/// Whether Apple's developer tools are installed with a git for `/usr/bin/git`
/// to run. Asked once per daemon: `xcode-select -p` names their folder, and
/// without them it fails and opens nothing.
#[cfg(target_os = "macos")]
fn shim_has_git() -> bool {
    xcode_dev_dir().is_some_and(|dir| dir.join("usr/bin/git").is_file())
}

/// Elsewhere `/usr/bin/git` is git itself.
#[cfg(not(target_os = "macos"))]
fn shim_has_git() -> bool {
    true
}

/// Collect `git diff HEAD`, or with `from_base` the diff against the merge-base of `HEAD` and
/// the run's base ([`protocol::ws::RunGit::from_base`]), plus the untracked files, capped at
/// `max_bytes`.
pub async fn collect(
    cwd: &str,
    configured_bin: Option<&str>,
    from_base: bool,
    max_bytes: usize,
    timeout: Duration,
) -> Diff {
    match collect_inner(cwd, configured_bin, from_base, max_bytes, timeout).await {
        Ok(diff) => diff,
        // A diff that cannot be produced is a note, not a protocol error: the
        // phone should say why and carry on, not show a failed request.
        Err(err) => note_only(format!("could not read the diff: {err:#}")),
    }
}

/// Outcome of an in-process `.git/HEAD` branch lookup.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum FastBranch {
    /// Resolved unambiguously without spawning `git`.
    Resolved(Option<String>),
    /// Unusual layout, custom `git_bin`, `GIT_*` override, non-owner directory,
    /// permission error, or potentially ambiguous ref name — fall back to `git symbolic-ref`.
    Fallback,
}

enum Probe {
    Present(std::fs::Metadata),
    Missing,
    Error,
}

fn probe_lstat(path: &Path) -> Probe {
    match std::fs::symlink_metadata(path) {
        Ok(meta) => Probe::Present(meta),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Probe::Missing,
        // ENOTDIR when probing e.g. `refs/tags/foo/bar` while `refs/tags/foo` is a file.
        #[cfg(unix)]
        Err(err) if err.raw_os_error() == Some(libc::ENOTDIR) => Probe::Missing,
        Err(_) => Probe::Error,
    }
}

fn is_dot_git_component(component: &std::ffi::OsStr) -> bool {
    #[cfg(target_os = "macos")]
    {
        component
            .to_str()
            .is_some_and(|s| s.eq_ignore_ascii_case(".git"))
    }
    #[cfg(not(target_os = "macos"))]
    {
        component == ".git"
    }
}

/// Read a small git metadata file (`HEAD`, `.git`, `commondir`, `config`) capped
/// at `cap` bytes without following a symlink on the target file itself.
fn read_small_regular_file(path: &Path, cap: usize) -> Option<String> {
    let meta = std::fs::symlink_metadata(path).ok()?;
    if !meta.file_type().is_file() || meta.len() > cap as u64 {
        return None;
    }
    let bytes = std::fs::read(path).ok()?;
    if bytes.len() > cap {
        return None;
    }
    String::from_utf8(bytes).ok()
}

/// Whether any `GIT_*` environment override that alters repository discovery or
/// ref/config resolution is present in the daemon process environment.
pub(crate) fn has_git_discovery_env_override() -> bool {
    const VARS: &[&str] = &[
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_COMMON_DIR",
        "GIT_OBJECT_DIRECTORY",
        "GIT_CEILING_DIRECTORIES",
        "GIT_DISCOVERY_ACROSS_FILESYSTEM",
        "GIT_NAMESPACE",
        "GIT_CONFIG_GLOBAL",
        "GIT_CONFIG_SYSTEM",
        "GIT_CONFIG_NOSYSTEM",
        "GIT_CONFIG_PARAMETERS",
        "GIT_CONFIG_COUNT",
    ];
    VARS.iter().any(|k| std::env::var_os(k).is_some())
}

#[cfg(unix)]
fn owned_by_current_euid(meta: &std::fs::Metadata) -> bool {
    use std::os::unix::fs::MetadataExt;
    let euid = unsafe { libc::geteuid() };
    // Under `sudo`, git's `ensure_valid_ownership` compares against `SUDO_UID` rather than 0.
    if euid == 0 && std::env::var_os("SUDO_UID").is_some() {
        return false;
    }
    meta.uid() == euid
}

#[cfg(not(unix))]
fn owned_by_current_euid(_meta: &std::fs::Metadata) -> bool {
    true
}

/// Strict subset of git's `check_refname_format` for a branch name under `refs/heads/`.
/// Returns `false` for any illegal or unusual pattern so git decides.
fn is_simple_valid_branch_name(branch: &str) -> bool {
    if branch.is_empty()
        || branch == "@"
        || branch.starts_with('/')
        || branch.ends_with('/')
        || branch.ends_with('.')
        || branch.contains("..")
        || branch.contains("//")
        || branch.contains("@{")
    {
        return false;
    }
    for ch in branch.chars() {
        if ch.is_control()
            || ch.is_whitespace()
            || matches!(ch, '~' | '^' | ':' | '?' | '*' | '[' | '\\')
        {
            return false;
        }
    }
    for component in branch.split('/') {
        if component.is_empty() || component.starts_with('.') || component.ends_with(".lock") {
            return false;
        }
    }
    true
}

fn is_valid_git_config_key(key: &str) -> bool {
    let mut bytes = key.bytes();
    let Some(first) = bytes.next() else {
        return false;
    };
    first.is_ascii_alphabetic() && bytes.all(|b| b.is_ascii_alphanumeric() || b == b'-')
}

fn trim_ascii_hspace(s: &str) -> &str {
    s.trim_matches(|c| matches!(c, ' ' | '\t'))
}

/// Strip an unquoted trailing `#` or `;` comment from a config value and reject
/// unclosed quotes, invalid escape sequences, or backslash line continuations so
/// git handles complex or malformed files.
fn parse_simple_config_value(raw: &str) -> Option<&str> {
    if raw.ends_with('\\') {
        return None;
    }
    let mut in_quotes = false;
    let mut escaped = false;
    let mut comment_at = None;
    for (idx, ch) in raw.char_indices() {
        if escaped {
            // Git only recognizes `\\`, `\"`, `\n`, `\t`, `\b`; any other escape is a syntax error.
            if !matches!(ch, '\\' | '"' | 'n' | 't' | 'b') {
                return None;
            }
            escaped = false;
            continue;
        }
        match ch {
            '\\' => escaped = true,
            '"' => in_quotes = !in_quotes,
            '#' | ';' if !in_quotes => {
                comment_at = Some(idx);
                break;
            }
            _ => {}
        }
    }
    if in_quotes || escaped {
        return None;
    }
    let body = match comment_at {
        Some(idx) => &raw[..idx],
        None => raw,
    };
    Some(trim_ascii_hspace(body))
}

#[derive(Debug, Clone, Copy, Default)]
struct ParsedGitConfig {
    exists: bool,
    has_remote_section: bool,
    has_branch_section: bool,
    has_core_bare_non_false: bool,
    has_core_worktree: bool,
}

impl ParsedGitConfig {
    fn merge(&mut self, other: Self) {
        self.exists |= other.exists;
        self.has_remote_section |= other.has_remote_section;
        self.has_branch_section |= other.has_branch_section;
        self.has_core_bare_non_false |= other.has_core_bare_non_false;
        self.has_core_worktree |= other.has_core_worktree;
    }
}

/// Parse a strict git section header inside `[...]` returning `(section, has_subsection)`.
/// Accepts only `[section]`, `[section.sub]`, and `[section "sub"]` (ASCII space/tab only).
fn parse_strict_section_header(header: &str) -> Option<(&str, bool)> {
    let sec_len = header
        .bytes()
        .take_while(|b| b.is_ascii_alphanumeric() || *b == b'-')
        .count();
    let section = &header[..sec_len];
    if !is_valid_git_config_key(section) {
        return None;
    }
    let rest = &header[sec_len..];
    if rest.is_empty() {
        return Some((section, false));
    }
    if let Some(dot_sub) = rest.strip_prefix('.') {
        if dot_sub.is_empty()
            || !dot_sub
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'.')
        {
            return None;
        }
        return Some((section, true));
    }
    let ws_len = rest
        .bytes()
        .take_while(|b| matches!(*b, b' ' | b'\t'))
        .count();
    if ws_len == 0 {
        return None;
    }
    let quoted = &rest[ws_len..];
    let inner = quoted.strip_prefix('"')?.strip_suffix('"')?;
    let mut escaped = false;
    for ch in inner.chars() {
        if escaped {
            if matches!(ch, '\n' | '\r' | '\0') {
                return None;
            }
            escaped = false;
            continue;
        }
        match ch {
            '\\' => escaped = true,
            '"' | '\n' | '\r' | '\0' => return None,
            _ => {}
        }
    }
    if escaped {
        return None;
    }
    Some((section, true))
}

/// Conservative parser for a git config file: returns `None` (fall back to `git`)
/// on symlinks, oversized files, ownership mismatch (when `require_owner`),
/// `[extensions]`, `[include]`, `[includeIf]`, non-0 `repositoryformatversion`,
/// or any structural/syntax anomaly.
fn parse_safe_git_config(config_path: &Path, require_owner: bool) -> Option<ParsedGitConfig> {
    const MAX_CONFIG_BYTES: usize = 64 * 1024;
    match probe_lstat(config_path) {
        Probe::Missing => return Some(ParsedGitConfig::default()),
        Probe::Error => return None,
        Probe::Present(meta) => {
            if !meta.file_type().is_file()
                || meta.len() > MAX_CONFIG_BYTES as u64
                || (require_owner && !owned_by_current_euid(&meta))
            {
                return None;
            }
        }
    }
    let content = read_small_regular_file(config_path, MAX_CONFIG_BYTES)?;
    let mut parsed = ParsedGitConfig {
        exists: true,
        ..ParsedGitConfig::default()
    };
    let mut seen_section = false;
    let mut in_core = false;
    for raw_line in content.split('\n') {
        let raw_line = raw_line.strip_suffix('\r').unwrap_or(raw_line);
        if raw_line.contains('\r') {
            return None;
        }
        let line = trim_ascii_hspace(raw_line);
        if line.is_empty() || line.starts_with('#') || line.starts_with(';') {
            continue;
        }
        if line.starts_with('[') {
            if !line.ends_with(']') {
                return None;
            }
            let header = &line[1..line.len() - 1];
            let (section, has_subsection) = parse_strict_section_header(header)?;
            if section.eq_ignore_ascii_case("extensions")
                || section.eq_ignore_ascii_case("include")
                || section.eq_ignore_ascii_case("includeif")
            {
                return None;
            }
            if section.eq_ignore_ascii_case("remote") {
                parsed.has_remote_section = true;
            } else if section.eq_ignore_ascii_case("branch") {
                parsed.has_branch_section = true;
            }
            in_core = section.eq_ignore_ascii_case("core") && !has_subsection;
            seen_section = true;
            continue;
        }
        if !seen_section {
            return None;
        }
        if let Some((key, val)) = line.split_once('=') {
            let key = trim_ascii_hspace(key);
            if !is_valid_git_config_key(key) {
                return None;
            }
            let val = parse_simple_config_value(val)?;
            if key.eq_ignore_ascii_case("repositoryformatversion") && val != "0" {
                return None;
            }
            if in_core {
                if key.eq_ignore_ascii_case("bare") && !val.eq_ignore_ascii_case("false") {
                    parsed.has_core_bare_non_false = true;
                } else if key.eq_ignore_ascii_case("worktree") {
                    parsed.has_core_worktree = true;
                }
            }
        } else {
            // Valueless boolean key (e.g. `bare` or `bare # comment`).
            let key = parse_simple_config_value(line)?;
            if !is_valid_git_config_key(key) || key.eq_ignore_ascii_case("repositoryformatversion")
            {
                return None;
            }
            if in_core {
                if key.eq_ignore_ascii_case("bare") {
                    parsed.has_core_bare_non_false = true;
                } else if key.eq_ignore_ascii_case("worktree") {
                    parsed.has_core_worktree = true;
                }
            }
        }
    }
    Some(parsed)
}

/// Conservative check on `<common_dir>/config`: only proceed in-process when
/// `config` is a normal format-version-0 file without `[extensions]`, `[include]`,
/// `[includeIf]`, or structural/syntax anomalies. Returns `None` to fall back to git.
fn config_allows_fast_path(common_dir: &Path) -> Option<bool> {
    parse_safe_git_config(&common_dir.join("config"), true).map(|cfg| cfg.exists)
}

/// Parse system and user-global gitconfig files (`/etc/gitconfig`, prefix `etc/gitconfig`,
/// Xcode/CLT gitconfig on macOS, XDG `git/config`, and `$HOME/.gitconfig`), returning `None`
/// if any file uses `[include]`/`[includeIf]`/`[extensions]`, is unreadable/symlinked, or
/// `HOME` / `XDG_CONFIG_HOME` is missing or relative.
fn parse_global_git_configs() -> Option<ParsedGitConfig> {
    let home = std::env::var_os("HOME").filter(|h| !h.is_empty())?;
    let home_path = PathBuf::from(home);
    if !home_path.is_absolute() {
        return None;
    }
    let xdg_path = match std::env::var_os("XDG_CONFIG_HOME").filter(|v| !v.is_empty()) {
        Some(xdg) => {
            let p = PathBuf::from(xdg);
            if !p.is_absolute() {
                return None;
            }
            p.join("git/config")
        }
        None => home_path.join(".config/git/config"),
    };
    let mut combined = ParsedGitConfig::default();
    let system_paths: &[&str] = &[
        "/etc/gitconfig",
        "/usr/local/etc/gitconfig",
        "/opt/homebrew/etc/gitconfig",
    ];
    for p in system_paths {
        combined.merge(parse_safe_git_config(Path::new(p), false)?);
    }
    #[cfg(target_os = "macos")]
    if let Some(dev_dir) = xcode_dev_dir() {
        combined.merge(parse_safe_git_config(
            &dev_dir.join("usr/share/git-core/gitconfig"),
            false,
        )?);
        combined.merge(parse_safe_git_config(
            &dev_dir.join("usr/etc/gitconfig"),
            false,
        )?);
    }
    combined.merge(parse_safe_git_config(&xdg_path, false)?);
    combined.merge(parse_safe_git_config(&home_path.join(".gitconfig"), false)?);
    Some(combined)
}

fn dir_missing_or_empty(path: &Path) -> bool {
    match probe_lstat(path) {
        Probe::Missing => true,
        Probe::Error => false,
        Probe::Present(meta) => {
            if !meta.file_type().is_dir() {
                return false;
            }
            match std::fs::read_dir(path) {
                Ok(mut entries) => entries.next().is_none(),
                Err(_) => false,
            }
        }
    }
}

const MAX_PACKED_REFS_BYTES: usize = 256 * 1024;

fn packed_refs_has_no_remotes(common_dir: &Path) -> bool {
    let packed = common_dir.join("packed-refs");
    match probe_lstat(&packed) {
        Probe::Missing => true,
        Probe::Error => false,
        Probe::Present(_) => {
            let Some(content) = read_small_regular_file(&packed, MAX_PACKED_REFS_BYTES) else {
                return false;
            };
            for line in content.split('\n') {
                if line.is_empty() {
                    continue;
                }
                if line.contains('\r') {
                    return false;
                }
                if line.starts_with('#') || line.starts_with('^') {
                    continue;
                }
                let Some((_, refname)) = line.split_once(' ') else {
                    return false;
                };
                if refname.starts_with("refs/remotes/") {
                    return false;
                }
            }
            true
        }
    }
}

/// Strictly validates a non-null 40-char SHA-1 hex OID (git's `files-backend`
/// treats the all-zero null OID as `REF_ISBROKEN`).
fn is_hex_oid_40(s: &str) -> bool {
    s.len() == 40 && s.bytes().all(|b| b.is_ascii_hexdigit()) && s.bytes().any(|b| b != b'0')
}

/// Lexically normalize an absolute path without resolving symlinks.
fn normalize_lexical_abs(path: &Path) -> Option<PathBuf> {
    if !path.is_absolute() {
        return None;
    }
    let mut out = PathBuf::new();
    for comp in path.components() {
        match comp {
            std::path::Component::RootDir => out.push(comp.as_os_str()),
            std::path::Component::CurDir => {}
            std::path::Component::ParentDir => {
                if !out.pop() {
                    return None;
                }
            }
            std::path::Component::Normal(seg) => out.push(seg),
            std::path::Component::Prefix(_) => return None,
        }
    }
    Some(out)
}

#[derive(Debug, Clone)]
enum FastHead {
    Branch(String),
    Detached,
}

#[derive(Debug, Clone)]
struct FastWorktree {
    top: PathBuf,
    prefix: String,
    common_dir: PathBuf,
    head: FastHead,
    remotes_empty: bool,
}

/// Discover worktree root, prefix, git dir, common dir, and whether remotes are
/// guaranteed empty purely in-process. Returns `None` on any non-standard layout,
/// `GIT_*` override, bare repo, `core.worktree`, non-owner repo, missing/corrupt
/// `HEAD`, global `[include]`, or non-repo directory so callers fall back to `git rev-parse`.
fn discover_worktree_fast(cwd: &str) -> Option<FastWorktree> {
    if cwd.is_empty() || has_git_discovery_env_override() {
        return None;
    }
    let global_cfg = parse_global_git_configs()?;
    discover_worktree_fast_with_global_cfg(cwd, global_cfg)
}

fn discover_worktree_fast_with_global_cfg(
    cwd: &str,
    global_cfg: ParsedGitConfig,
) -> Option<FastWorktree> {
    if cwd.is_empty() || global_cfg.has_core_bare_non_false || global_cfg.has_core_worktree {
        return None;
    }
    let start = Path::new(cwd);
    if start
        .components()
        .any(|c| is_dot_git_component(c.as_os_str()))
    {
        return None;
    }
    let canon = std::fs::canonicalize(start).ok()?;
    // On macOS with `core.precomposeUnicode = true`, git normalizes non-ASCII paths to NFC.
    #[cfg(target_os = "macos")]
    if !canon.as_os_str().as_encoded_bytes().is_ascii() {
        return None;
    }
    if canon
        .components()
        .any(|c| is_dot_git_component(c.as_os_str()))
    {
        return None;
    }
    let canon_meta = std::fs::metadata(&canon).ok()?;
    if !canon_meta.is_dir() {
        return None;
    }
    #[cfg(unix)]
    let start_dev = {
        use std::os::unix::fs::MetadataExt;
        canon_meta.dev()
    };

    let mut found = None;
    let mut cur = canon.as_path();
    loop {
        let cur_meta = std::fs::metadata(cur).ok()?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            if cur_meta.dev() != start_dev {
                break;
            }
        }
        // Any directory with `HEAD` directly might be a bare repository: let git decide.
        if !matches!(probe_lstat(&cur.join("HEAD")), Probe::Missing) {
            return None;
        }
        let dot_git = cur.join(".git");
        match probe_lstat(&dot_git) {
            Probe::Present(dot_meta) => {
                found = Some((cur.to_path_buf(), dot_git, cur_meta, dot_meta));
                break;
            }
            Probe::Error => return None,
            Probe::Missing => {}
        }
        let Some(parent) = cur.parent() else {
            break;
        };
        if parent == cur {
            break;
        }
        cur = parent;
    }
    let (worktree_top, dot_git, top_meta, dot_meta) = found?;
    if !owned_by_current_euid(&top_meta) || !owned_by_current_euid(&dot_meta) {
        return None;
    }

    let git_dir = if dot_meta.file_type().is_dir() {
        dot_git
    } else if dot_meta.file_type().is_file() {
        let content = read_small_regular_file(&dot_git, PROBE_CAP)?;
        let rest = content.strip_prefix("gitdir: ")?;
        let raw_target = rest.trim_end_matches(['\r', '\n']);
        if raw_target.is_empty() || raw_target.starts_with([' ', '\t']) || raw_target.ends_with('/')
        {
            return None;
        }
        let target_path = Path::new(raw_target);
        let gd = if target_path.is_absolute() {
            target_path.to_path_buf()
        } else {
            worktree_top.join(target_path)
        };
        let Probe::Present(gd_meta) = probe_lstat(&gd) else {
            return None;
        };
        if !gd_meta.file_type().is_dir() || !owned_by_current_euid(&gd_meta) {
            return None;
        }
        // Ensure lexical normalization matches real path (no symlink components),
        // preserving exact parity with `git rev-parse --path-format=absolute`.
        let canon_gd = std::fs::canonicalize(&gd).ok()?;
        if normalize_lexical_abs(&gd).as_ref() != Some(&canon_gd) {
            return None;
        }
        canon_gd
    } else {
        return None;
    };

    let commondir_file = git_dir.join("commondir");
    let common_dir = match probe_lstat(&commondir_file) {
        Probe::Missing => git_dir.clone(),
        Probe::Error => return None,
        Probe::Present(_) => {
            let rel = read_small_regular_file(&commondir_file, PROBE_CAP)?;
            let rel = rel.trim_end_matches(['\r', '\n']);
            if rel.is_empty() || rel.ends_with('/') {
                return None;
            }
            let rel_path = Path::new(rel);
            let cd = if rel_path.is_absolute() {
                rel_path.to_path_buf()
            } else {
                git_dir.join(rel_path)
            };
            let Probe::Present(cd_meta) = probe_lstat(&cd) else {
                return None;
            };
            if !cd_meta.file_type().is_dir() || !owned_by_current_euid(&cd_meta) {
                return None;
            }
            let canon_cd = std::fs::canonicalize(&cd).ok()?;
            if normalize_lexical_abs(&cd).as_ref() != Some(&canon_cd) {
                return None;
            }
            canon_cd
        }
    };

    // Match git's `is_git_directory()`: require valid `objects/`, `refs/`, AND `<git_dir>/HEAD`.
    if !verify_files_git_directory(&common_dir) {
        return None;
    }
    let head_raw = read_small_regular_file(&git_dir.join("HEAD"), PROBE_CAP)?;
    let head_trimmed = head_raw.trim_end_matches(['\r', '\n']);
    let head = if let Some(rest) = head_trimmed.strip_prefix("ref:") {
        let target = rest.trim_start_matches([' ', '\t']);
        let branch = target.strip_prefix("refs/heads/")?;
        if !is_simple_valid_branch_name(branch) {
            return None;
        }
        FastHead::Branch(target.to_string())
    } else if is_hex_oid_40(head_trimmed) {
        FastHead::Detached
    } else {
        return None;
    };

    if git_dir != common_dir
        && !matches!(
            probe_lstat(&git_dir.join("config.worktree")),
            Probe::Missing
        )
    {
        return None;
    }
    let repo_cfg = parse_safe_git_config(&common_dir.join("config"), true)?;
    if !repo_cfg.exists || repo_cfg.has_core_bare_non_false || repo_cfg.has_core_worktree {
        return None;
    }

    // Match `rev-parse` UTF-8 & PROBE_CAP constraints.
    let top_str = worktree_top.to_str()?;
    let common_str = common_dir.to_str()?;
    let rel = canon.strip_prefix(&worktree_top).ok()?;
    let prefix = if rel.as_os_str().is_empty() {
        String::new()
    } else {
        let mut buf = String::new();
        for comp in rel.components() {
            match comp {
                std::path::Component::Normal(seg) => {
                    buf.push_str(seg.to_str()?);
                    buf.push('/');
                }
                _ => return None,
            }
        }
        buf
    };
    if top_str
        .len()
        .saturating_add(common_str.len())
        .saturating_add(prefix.len())
        .saturating_add(64)
        >= PROBE_CAP
    {
        return None;
    }

    let remotes_empty = !repo_cfg.has_remote_section
        && !repo_cfg.has_branch_section
        && !global_cfg.has_remote_section
        && !global_cfg.has_branch_section
        && matches!(probe_lstat(&common_dir.join("remotes")), Probe::Missing)
        && dir_missing_or_empty(&common_dir.join("branches"))
        && dir_missing_or_empty(&common_dir.join("refs/remotes"))
        && (git_dir == common_dir
            || matches!(probe_lstat(&git_dir.join("refs/remotes")), Probe::Missing))
        && packed_refs_has_no_remotes(&common_dir);

    Some(FastWorktree {
        top: worktree_top,
        prefix,
        common_dir,
        head,
        remotes_empty,
    })
}

/// Resolve whether `HEAD` points to a valid non-null 40-char SHA-1 OID in a
/// format-version-0 repo discovered by [`discover_worktree_fast`]. Returns `None`
/// on any unusual or corrupt ref so callers fall back to `git rev-parse`.
fn fast_has_head(wt: &FastWorktree) -> Option<bool> {
    match &wt.head {
        FastHead::Detached => Some(true),
        FastHead::Branch(target) => match probe_lstat(&wt.common_dir.join(target)) {
            Probe::Present(_) => {
                let raw = read_small_regular_file(&wt.common_dir.join(target), PROBE_CAP)?;
                let oid = raw.trim_end_matches(['\r', '\n']);
                is_hex_oid_40(oid).then_some(true)
            }
            Probe::Error => None,
            Probe::Missing => {
                let packed = wt.common_dir.join("packed-refs");
                match probe_lstat(&packed) {
                    Probe::Missing => Some(false),
                    Probe::Error => None,
                    Probe::Present(_) => {
                        let content = read_small_regular_file(&packed, MAX_PACKED_REFS_BYTES)?;
                        let mut found_oid: Option<&str> = None;
                        for line in content.split('\n') {
                            if line.is_empty() {
                                continue;
                            }
                            if line.contains('\r') {
                                return None;
                            }
                            if line.starts_with('#') || line.starts_with('^') {
                                continue;
                            }
                            let (oid, refname) = line.split_once(' ')?;
                            if refname == target {
                                if !is_hex_oid_40(oid) {
                                    return None;
                                }
                                found_oid = Some(oid);
                            }
                        }
                        Some(found_oid.is_some())
                    }
                }
            }
        },
    }
}

/// Check whether `refs/heads/<branch>` could be shortened ambiguously by
/// `git symbolic-ref --short HEAD` (e.g. when a matching `refs/tags/<branch>`,
/// `refs/remotes/<branch>`, or per-worktree `git_dir/refs/<branch>` exists).
fn branch_name_may_be_ambiguous(git_dir: &Path, common_dir: &Path, branch: &str) -> bool {
    if !is_simple_valid_branch_name(branch) {
        return true;
    }
    let refs_dir = common_dir.join("refs");
    let mut candidates = vec![
        git_dir.join(branch),
        refs_dir.join(branch),
        refs_dir.join("tags").join(branch),
        refs_dir.join("remotes").join(branch),
        refs_dir.join("remotes").join(branch).join("HEAD"),
    ];
    if git_dir != common_dir {
        candidates.push(common_dir.join(branch));
        candidates.push(git_dir.join("refs").join(branch));
    }
    for path in &candidates {
        match probe_lstat(path) {
            Probe::Missing => {}
            Probe::Present(_) | Probe::Error => return true,
        }
    }
    let packed = common_dir.join("packed-refs");
    match probe_lstat(&packed) {
        Probe::Missing => {}
        Probe::Error => return true,
        Probe::Present(meta) => {
            const MAX_PACKED_REFS_BYTES: u64 = 256 * 1024;
            if !meta.file_type().is_file() || meta.len() > MAX_PACKED_REFS_BYTES {
                return true;
            }
            let Ok(content) = std::fs::read_to_string(&packed) else {
                return true;
            };
            let ref_plain = format!("refs/{branch}");
            let ref_tag = format!("refs/tags/{branch}");
            let ref_remote = format!("refs/remotes/{branch}");
            let ref_remote_head = format!("refs/remotes/{branch}/HEAD");
            for line in content.lines() {
                if line.is_empty() || line.starts_with('#') || line.starts_with('^') {
                    continue;
                }
                if let Some((_, refname)) = line.split_once(' ') {
                    if refname == branch
                        || refname == ref_plain
                        || refname == ref_tag
                        || refname == ref_remote
                        || refname == ref_remote_head
                    {
                        return true;
                    }
                }
            }
        }
    }
    false
}

/// Verify `<common_dir>` satisfies git's `is_git_directory()` check (`objects/` is
/// a searchable directory, `refs/` is a directory, and not a reftable store).
fn verify_files_git_directory(common_dir: &Path) -> bool {
    let objects = common_dir.join("objects");
    let Probe::Present(obj_meta) = probe_lstat(&objects) else {
        return false;
    };
    if !obj_meta.file_type().is_dir() {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::ffi::OsStrExt;
        let Ok(cstr) = std::ffi::CString::new(objects.as_os_str().as_bytes()) else {
            return false;
        };
        if unsafe { libc::access(cstr.as_ptr(), libc::X_OK) } != 0 {
            return false;
        }
    }
    let Probe::Present(refs_meta) = probe_lstat(&common_dir.join("refs")) else {
        return false;
    };
    if !refs_meta.file_type().is_dir() {
        return false;
    }
    if !matches!(probe_lstat(&common_dir.join("reftable")), Probe::Missing) {
        return false;
    }
    match probe_lstat(&common_dir.join("refs/heads")) {
        Probe::Present(m) if m.file_type().is_file() => return false,
        Probe::Error => return false,
        _ => {}
    }
    true
}

#[cfg(unix)]
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) struct FileStamp {
    dev: u64,
    ino: u64,
    mode: u32,
    uid: u32,
    size: i64,
    mtime_sec: i64,
    mtime_nsec: i64,
    ctime_sec: i64,
    ctime_nsec: i64,
}

#[cfg(unix)]
impl FileStamp {
    #[allow(clippy::unnecessary_cast)]
    fn from_stat(st: &libc::stat) -> Self {
        FileStamp {
            dev: st.st_dev as u64,
            ino: st.st_ino as u64,
            mode: st.st_mode as u32,
            uid: st.st_uid,
            size: st.st_size as i64,
            mtime_sec: st.st_mtime as i64,
            mtime_nsec: st.st_mtime_nsec as i64,
            ctime_sec: st.st_ctime as i64,
            ctime_nsec: st.st_ctime_nsec as i64,
        }
    }

    pub(crate) fn from_cstr(path: &std::ffi::CStr) -> Option<Self> {
        let mut st: libc::stat = unsafe { std::mem::zeroed() };
        if unsafe { libc::lstat(path.as_ptr(), &mut st) } != 0 {
            return None;
        }
        Some(Self::from_stat(&st))
    }

    #[cfg(target_os = "linux")]
    fn from_fd(fd: libc::c_int) -> Option<Self> {
        let mut st: libc::stat = unsafe { std::mem::zeroed() };
        if unsafe { libc::fstat(fd, &mut st) } != 0 {
            return None;
        }
        Some(Self::from_stat(&st))
    }

    #[cfg(target_os = "linux")]
    fn from_fstatat(dirfd: libc::c_int, rel: &std::ffi::CStr) -> Option<Self> {
        let mut st: libc::stat = unsafe { std::mem::zeroed() };
        if unsafe { libc::fstatat(dirfd, rel.as_ptr(), &mut st, libc::AT_SYMLINK_NOFOLLOW) } != 0 {
            return None;
        }
        Some(Self::from_stat(&st))
    }

    pub(crate) fn from_path_lstat(path: &Path) -> std::io::Result<Self> {
        use std::os::unix::ffi::OsStrExt;
        let cstr = std::ffi::CString::new(path.as_os_str().as_bytes())
            .map_err(|_| std::io::Error::new(std::io::ErrorKind::InvalidInput, "nul in path"))?;
        let mut st: libc::stat = unsafe { std::mem::zeroed() };
        if unsafe { libc::lstat(cstr.as_ptr(), &mut st) } != 0 {
            return Err(std::io::Error::last_os_error());
        }
        Ok(Self::from_stat(&st))
    }

    pub(crate) fn from_path_stat(path: &Path) -> std::io::Result<Self> {
        use std::os::unix::ffi::OsStrExt;
        let cstr = std::ffi::CString::new(path.as_os_str().as_bytes())
            .map_err(|_| std::io::Error::new(std::io::ErrorKind::InvalidInput, "nul in path"))?;
        let mut st: libc::stat = unsafe { std::mem::zeroed() };
        if unsafe { libc::stat(cstr.as_ptr(), &mut st) } != 0 {
            return Err(std::io::Error::last_os_error());
        }
        Ok(Self::from_stat(&st))
    }

    #[allow(clippy::unnecessary_cast)]
    pub(crate) fn is_symlink(&self) -> bool {
        (self.mode & (libc::S_IFMT as u32)) == (libc::S_IFLNK as u32)
    }

    /// True only when both mtime and ctime are at least 2 full seconds in the
    /// past, eliminating kernel coarse-tick (racy-git) same-jiffy false hits.
    pub(crate) fn is_settled(&self, now_sec: i64) -> bool {
        self.mtime_sec < now_sec - 1 && self.ctime_sec < now_sec - 1
    }
}

#[cfg(target_os = "linux")]
struct FdGuard(libc::c_int);

#[cfg(target_os = "linux")]
impl Drop for FdGuard {
    fn drop(&mut self) {
        // SAFETY: `self.0` is an owned file descriptor returned by `open(2)`.
        unsafe {
            libc::close(self.0);
        }
    }
}

#[cfg(unix)]
struct CachedBranchEntry {
    /// Index of `.git/HEAD` inside `checks` (always validated via `lstat`, even
    /// when Linux `inotify` watches the surrounding directories, so ancestor
    /// renames / `chmod 000` / `HEAD` replacements are always caught).
    head_idx: usize,
    /// Pre-encoded NUL-terminated paths + expected kernel stat stamps
    /// (`cwd`, `.git`, `.git/HEAD`, `.git/config`, `.git/objects`, `.git/refs`,
    /// `.git/refs/tags`, plus optional `packed-refs` and `refs/remotes`).
    checks: Vec<(std::ffi::CString, FileStamp)>,
    /// True on Linux when `checks[1]` (`git_dir`) is `<cwd>/.git`, allowing
    /// `is_valid_full` to open `git_dir` once with `O_PATH | O_DIRECTORY |
    /// O_NOFOLLOW | O_CLOEXEC` and validate all interior paths via relative
    /// `fstatat(..., AT_SYMLINK_NOFOLLOW)` before verifying `lstat(cwd)`.
    #[cfg(target_os = "linux")]
    git_dir_direct_child: bool,
    #[cfg(target_os = "linux")]
    git_rel_checks: Vec<(std::ffi::CString, FileStamp)>,
    /// True only on Linux local kernel filesystems when all `checks` paths have
    /// active `inotify` watches registered *before* a final `is_valid_full` check.
    inotify_watched: bool,
    #[cfg(target_os = "linux")]
    wds: Vec<i32>,
    branch: Option<String>,
}

#[cfg(unix)]
impl CachedBranchEntry {
    fn is_valid_head(&self, euid: u32) -> bool {
        let (path, expected) = &self.checks[self.head_idx];
        let Some(cur) = FileStamp::from_cstr(path) else {
            return false;
        };
        cur == *expected && cur.uid == euid
    }

    fn is_valid_full(&self, euid: u32) -> bool {
        #[cfg(target_os = "linux")]
        if self.git_dir_direct_child && self.checks.len() >= 2 {
            // SAFETY: `checks[1].0` is a NUL-terminated path; `O_PATH | O_DIRECTORY |
            // O_NOFOLLOW | O_CLOEXEC` traverses full ancestor permissions, rejects
            // symlinks and non-directories (`ENOTDIR`/`ELOOP`), and requires no
            // read permission on `.git` itself (matching `lstat`).
            let raw_fd = unsafe {
                libc::open(
                    self.checks[1].0.as_ptr(),
                    libc::O_PATH | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
                )
            };
            if raw_fd < 0 {
                return false;
            }
            {
                let fd = FdGuard(raw_fd);
                let Some(git_cur) = FileStamp::from_fd(fd.0) else {
                    return false;
                };
                if git_cur != self.checks[1].1 || git_cur.uid != euid {
                    return false;
                }
                for (rel, expected) in &self.git_rel_checks {
                    let Some(cur) = FileStamp::from_fstatat(fd.0, rel) else {
                        return false;
                    };
                    if cur != *expected || cur.uid != euid {
                        return false;
                    }
                }
            }
            // Validate `cwd` strictly AFTER `open(git_dir)` so any concurrent rename
            // of `.git` inside `cwd` or any ancestor directory replacement/chmod is caught.
            let Some(cwd_cur) = FileStamp::from_cstr(&self.checks[0].0) else {
                return false;
            };
            return cwd_cur == self.checks[0].1 && cwd_cur.uid == euid;
        }
        for (path, expected) in &self.checks {
            let Some(cur) = FileStamp::from_cstr(path) else {
                return false;
            };
            if cur != *expected || cur.uid != euid {
                return false;
            }
        }
        true
    }

    fn is_valid(&self, euid: u32) -> bool {
        if self.inotify_watched {
            self.is_valid_head(euid)
        } else {
            self.is_valid_full(euid)
        }
    }
}

#[cfg(unix)]
struct BranchCacheInner {
    entries: std::collections::HashMap<String, std::sync::Arc<CachedBranchEntry>>,
    #[cfg(target_os = "linux")]
    wd_to_cwd: std::collections::HashMap<i32, String>,
}

#[cfg(unix)]
struct BranchCache {
    #[cfg(target_os = "linux")]
    inotify_fd: i32,
    /// Serializes `read(inotify_fd)` + eviction so a concurrent reader can
    /// never observe `EAGAIN` while another thread still holds drained events
    /// that have not yet evicted `inner.entries`. Lock order: `drain_lock` -> `inner`.
    #[cfg(target_os = "linux")]
    drain_lock: std::sync::Mutex<()>,
    /// Monotonic counter bumped under `inner.write()` on every insert or eviction
    /// so downstream frame caches can detect any cache mutation with zero staleness.
    generation: std::sync::atomic::AtomicU64,
    inner: std::sync::RwLock<BranchCacheInner>,
}

#[cfg(target_os = "linux")]
const BRANCH_INOTIFY_MASK: u32 = libc::IN_MODIFY
    | libc::IN_ATTRIB
    | libc::IN_MOVED_FROM
    | libc::IN_MOVED_TO
    | libc::IN_CREATE
    | libc::IN_DELETE
    | libc::IN_DELETE_SELF
    | libc::IN_MOVE_SELF;

#[cfg(target_os = "linux")]
fn is_local_inotify_fs(path: &std::ffi::CStr) -> bool {
    let mut sfs: libc::statfs = unsafe { std::mem::zeroed() };
    if unsafe { libc::statfs(path.as_ptr(), &mut sfs) } != 0 {
        return false;
    }
    // Exclude overlayfs (lower-layer copy-up can miss inotify watches), NFS,
    // CIFS, and FUSE so they always use full multi-lstat validation.
    matches!(
        sfs.f_type as u64,
        0xEF53       // EXT4 / EXT2 / EXT3
        | 0x01021994 // TMPFS
        | 0x58465342 // XFS
        | 0x9123683E // BTRFS
    )
}

#[cfg(unix)]
impl BranchCache {
    fn new() -> Self {
        #[cfg(target_os = "linux")]
        let inotify_fd = unsafe { libc::inotify_init1(libc::IN_NONBLOCK | libc::IN_CLOEXEC) };
        BranchCache {
            #[cfg(target_os = "linux")]
            inotify_fd,
            #[cfg(target_os = "linux")]
            drain_lock: std::sync::Mutex::new(()),
            generation: std::sync::atomic::AtomicU64::new(0),
            inner: std::sync::RwLock::new(BranchCacheInner {
                entries: std::collections::HashMap::new(),
                #[cfg(target_os = "linux")]
                wd_to_cwd: std::collections::HashMap::new(),
            }),
        }
    }

    fn bump_generation(&self) {
        self.generation
            .fetch_add(1, std::sync::atomic::Ordering::AcqRel);
    }

    #[cfg(target_os = "linux")]
    fn remove_wds(&self, inner: &mut BranchCacheInner, wds: &[i32]) {
        if self.inotify_fd < 0 {
            return;
        }
        for &wd in wds {
            inner.wd_to_cwd.remove(&wd);
            unsafe {
                libc::inotify_rm_watch(self.inotify_fd, wd);
            }
        }
    }

    /// Non-blocking serialized drain of the single Linux `inotify` fd (no-op
    /// `EAGAIN` in ~0.3 us when nothing changed; evicts affected entries before
    /// releasing `drain_lock` so no concurrent caller can serve stale state).
    fn drain_watches(&self) {
        #[cfg(target_os = "linux")]
        {
            if self.inotify_fd < 0 {
                return;
            }
            let _drain_guard = self
                .drain_lock
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            let mut buf = [0u8; 4096];
            let mut overflow = false;
            let mut dirty_wds: Vec<i32> = Vec::new();
            loop {
                let n = unsafe {
                    libc::read(
                        self.inotify_fd,
                        buf.as_mut_ptr() as *mut libc::c_void,
                        buf.len(),
                    )
                };
                if n < 0 {
                    let err = std::io::Error::last_os_error();
                    match err.kind() {
                        std::io::ErrorKind::Interrupted => continue,
                        std::io::ErrorKind::WouldBlock => break,
                        _ => {
                            // Fail closed on unexpected read errors.
                            overflow = true;
                            break;
                        }
                    }
                }
                if n == 0 {
                    break;
                }
                let n = n as usize;
                let mut offset = 0usize;
                let hdr_size = std::mem::size_of::<libc::inotify_event>();
                while offset + hdr_size <= n {
                    let ev = unsafe {
                        std::ptr::read_unaligned(
                            buf.as_ptr().add(offset) as *const libc::inotify_event
                        )
                    };
                    if (ev.mask & libc::IN_Q_OVERFLOW) != 0 {
                        overflow = true;
                    } else if ev.wd >= 0 {
                        // Including `IN_IGNORED`: `remove_wds` already removed `wd`
                        // from `wd_to_cwd`, so an `IN_IGNORED` for a tracked `wd`
                        // means the kernel dropped the watch and we must evict.
                        dirty_wds.push(ev.wd);
                    }
                    let step = hdr_size.saturating_add(ev.len as usize);
                    if step == 0 {
                        break;
                    }
                    offset = offset.saturating_add(step);
                }
            }
            if !overflow && dirty_wds.is_empty() {
                return;
            }
            if let Ok(mut inner) = self.inner.write() {
                let mut mutated = false;
                if overflow {
                    if !inner.entries.is_empty() || !inner.wd_to_cwd.is_empty() {
                        mutated = true;
                    }
                    let all_wds: Vec<i32> = inner.wd_to_cwd.keys().copied().collect();
                    self.remove_wds(&mut inner, &all_wds);
                    inner.entries.clear();
                } else {
                    for wd in dirty_wds {
                        if let Some(cwd) = inner.wd_to_cwd.get(&wd).cloned() {
                            if let Some(removed) = inner.entries.remove(&cwd) {
                                mutated = true;
                                self.remove_wds(&mut inner, &removed.wds);
                            }
                        }
                    }
                }
                if mutated {
                    self.bump_generation();
                }
            }
        }
    }

    /// Look up `cwd` and validate outside the `RwLock` (never holding the global
    /// cache lock across filesystem syscalls). Evicts stale entries if invalid.
    fn get_validated(&self, cwd: &str, euid: u32) -> Option<Option<String>> {
        let entry = {
            let inner = self.inner.read().ok()?;
            inner.entries.get(cwd).cloned()?
        };
        if entry.is_valid(euid) {
            return Some(entry.branch.clone());
        }
        self.evict_if_same(cwd, &entry);
        None
    }

    /// Snapshot `Arc<CachedBranchEntry>` handles for a batch of paths under one
    /// short `RwLock::read` so callers validate outside the lock with a single
    /// lock acquisition.
    fn snapshot_entries(&self, paths: &[&str]) -> Vec<Option<std::sync::Arc<CachedBranchEntry>>> {
        let Ok(inner) = self.inner.read() else {
            return vec![None; paths.len()];
        };
        paths
            .iter()
            .map(|cwd| inner.entries.get(*cwd).cloned())
            .collect()
    }

    /// Evict `cwd` only if it is still the exact `Arc` that failed validation.
    fn evict_if_same(&self, cwd: &str, entry: &std::sync::Arc<CachedBranchEntry>) {
        if let Ok(mut inner) = self.inner.write() {
            if inner
                .entries
                .get(cwd)
                .is_some_and(|cur| std::sync::Arc::ptr_eq(cur, entry))
            {
                if let Some(removed) = inner.entries.remove(cwd) {
                    #[cfg(target_os = "linux")]
                    self.remove_wds(&mut inner, &removed.wds);
                    #[cfg(not(target_os = "linux"))]
                    let _ = removed;
                    self.bump_generation();
                }
            }
        }
    }

    #[cfg_attr(not(target_os = "linux"), allow(unused_mut, unused_variables))]
    fn insert(&self, cwd: String, mut entry: CachedBranchEntry, euid: u32) {
        const MAX_BRANCH_CACHE_ENTRIES: usize = 256;
        let Ok(mut inner) = self.inner.write() else {
            return;
        };
        let mut mutated = false;
        if let Some(old) = inner.entries.remove(&cwd) {
            mutated = true;
            #[cfg(target_os = "linux")]
            self.remove_wds(&mut inner, &old.wds);
            #[cfg(not(target_os = "linux"))]
            let _ = old;
        }
        if inner.entries.len() >= MAX_BRANCH_CACHE_ENTRIES {
            mutated = true;
            #[cfg(target_os = "linux")]
            {
                let all_wds: Vec<i32> = inner.wd_to_cwd.keys().copied().collect();
                self.remove_wds(&mut inner, &all_wds);
            }
            inner.entries.clear();
        }
        #[cfg(target_os = "linux")]
        if self.inotify_fd >= 0
            && entry
                .checks
                .iter()
                .all(|(_, s)| s.dev == entry.checks[0].1.dev)
            && is_local_inotify_fs(&entry.checks[0].0)
        {
            let mut added = Vec::with_capacity(entry.checks.len());
            let mut ok = true;
            for (cstr, _) in &entry.checks {
                let wd = unsafe {
                    libc::inotify_add_watch(self.inotify_fd, cstr.as_ptr(), BRANCH_INOTIFY_MASK)
                };
                // Reject watch errors and alias collisions (e.g. bind-mounted shared inodes).
                if wd < 0 || inner.wd_to_cwd.contains_key(&wd) || added.contains(&wd) {
                    ok = false;
                    break;
                }
                added.push(wd);
            }
            if ok {
                // Re-verify all stamps strictly AFTER watch registration to close TOCTOU.
                // If anything changed in the window, drop the watches and do NOT insert stale data.
                if entry.is_valid_full(euid) {
                    for &wd in &added {
                        inner.wd_to_cwd.insert(wd, cwd.clone());
                    }
                    entry.wds = added;
                    entry.inotify_watched = true;
                } else {
                    for wd in added {
                        unsafe {
                            libc::inotify_rm_watch(self.inotify_fd, wd);
                        }
                    }
                    if mutated {
                        self.bump_generation();
                    }
                    return;
                }
            } else {
                for wd in added {
                    unsafe {
                        libc::inotify_rm_watch(self.inotify_fd, wd);
                    }
                }
            }
        }
        inner.entries.insert(cwd, std::sync::Arc::new(entry));
        self.bump_generation();
    }
}

#[cfg(unix)]
fn branch_cache() -> &'static BranchCache {
    static CACHE: std::sync::OnceLock<BranchCache> = std::sync::OnceLock::new();
    CACHE.get_or_init(BranchCache::new)
}

/// Drain any pending kernel `inotify` events on the branch cache once before a
/// batch of [`probe_projects_fast_batch`] calls.
pub(crate) fn drain_branch_cache_watches() {
    #[cfg(unix)]
    branch_cache().drain_watches();
}

/// Current monotonic generation of the in-process branch cache.
pub(crate) fn branch_cache_generation() -> u64 {
    #[cfg(unix)]
    {
        branch_cache()
            .generation
            .load(std::sync::atomic::Ordering::Acquire)
    }
    #[cfg(not(unix))]
    {
        0
    }
}

/// Opaque handle holding the exact `Arc<CachedBranchEntry>` snapshots validated
/// at a `BranchCache::generation`, enabling fast-path `Projects` validation
/// without re-locking `BranchCache::inner` or hashing project paths.
#[derive(Clone)]
pub(crate) struct ValidatedProjectsSnapshot {
    #[cfg(unix)]
    entries: std::sync::Arc<Vec<(String, std::sync::Arc<CachedBranchEntry>)>>,
    #[cfg(unix)]
    all_inotify_watched: bool,
}

/// Live zero-staleness validation for a pre-serialized `Projects` frame:
/// confirms default `git` is still present, drains kernel `inotify` watches,
/// verifies `BranchCache::generation` still equals `expected_gen`, validates
/// every retained `CachedBranchEntry` live (inline on local `inotify`-watched
/// filesystems; offloaded to parallel `spawn_blocking` workers on non-inotify
/// filesystems such as Linux `overlayfs`/NFS/FUSE and macOS APFS), and
/// re-verifies `expected_gen` afterward. Returns `false` on any change, miss,
/// or eviction so the caller falls back to a full live scan.
pub(crate) async fn validate_projects_snapshot_at_gen(
    snapshot: &ValidatedProjectsSnapshot,
    expected_gen: u64,
) -> bool {
    #[cfg(unix)]
    {
        let euid = unsafe { libc::geteuid() };
        if euid == 0 && std::env::var_os("SUDO_UID").is_some() {
            return false;
        }
        let cache = branch_cache();
        if snapshot.all_inotify_watched {
            if git_bin(None).is_none() {
                return false;
            }
            cache.drain_watches();
            if cache.generation.load(std::sync::atomic::Ordering::Acquire) != expected_gen {
                return false;
            }
            for (cwd, entry) in snapshot.entries.iter() {
                if !entry.is_valid(euid) {
                    cache.evict_if_same(cwd, entry);
                    return false;
                }
            }
            return cache.generation.load(std::sync::atomic::Ordering::Acquire) == expected_gen;
        }

        let entries = std::sync::Arc::clone(&snapshot.entries);
        let len = entries.len();
        if len < 16 {
            return tokio::task::spawn_blocking(move || {
                if git_bin(None).is_none() {
                    return false;
                }
                let cache = branch_cache();
                cache.drain_watches();
                if cache.generation.load(std::sync::atomic::Ordering::Acquire) != expected_gen {
                    return false;
                }
                for (cwd, entry) in entries.iter() {
                    if !entry.is_valid(euid) {
                        cache.evict_if_same(cwd, entry);
                        return false;
                    }
                }
                cache.generation.load(std::sync::atomic::Ordering::Acquire) == expected_gen
            })
            .await
            .unwrap_or(false);
        }

        if cache.generation.load(std::sync::atomic::Ordering::Acquire) != expected_gen {
            return false;
        }

        // Parallelize multi-stat validation across 2..=4 pooled blocking workers
        // on non-inotify filesystems (Linux overlayfs/NFS/FUSE, macOS APFS).
        struct CancelGuard(Option<std::sync::Arc<std::sync::atomic::AtomicBool>>);
        impl Drop for CancelGuard {
            fn drop(&mut self) {
                if let Some(flag) = self.0.take() {
                    flag.store(false, std::sync::atomic::Ordering::Release);
                }
            }
        }
        let workers = std::thread::available_parallelism()
            .map_or(2, |n| n.get().clamp(2, 4))
            .min(len);
        let chunk_size = len.div_ceil(workers);
        let all_ok = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(true));
        let mut cancel_guard = CancelGuard(Some(std::sync::Arc::clone(&all_ok)));
        let mut handles = Vec::with_capacity(workers);
        for w in 0..workers {
            let start = w * chunk_size;
            if start >= len {
                break;
            }
            let end = (start + chunk_size).min(len);
            let entries = std::sync::Arc::clone(&entries);
            let all_ok = std::sync::Arc::clone(&all_ok);
            handles.push(tokio::task::spawn_blocking(move || {
                let cache = branch_cache();
                if w == 0 {
                    if git_bin(None).is_none() {
                        all_ok.store(false, std::sync::atomic::Ordering::Release);
                        return false;
                    }
                    cache.drain_watches();
                    if cache.generation.load(std::sync::atomic::Ordering::Acquire) != expected_gen {
                        all_ok.store(false, std::sync::atomic::Ordering::Release);
                        return false;
                    }
                }
                for (cwd, entry) in &entries[start..end] {
                    if !all_ok.load(std::sync::atomic::Ordering::Acquire) {
                        return false;
                    }
                    if !entry.is_valid(euid) {
                        all_ok.store(false, std::sync::atomic::Ordering::Release);
                        cache.evict_if_same(cwd, entry);
                        return false;
                    }
                }
                true
            }));
        }
        let mut ok = true;
        for handle in handles {
            if !handle.await.unwrap_or(false) {
                ok = false;
            }
        }
        cancel_guard.0 = None;
        ok && all_ok.load(std::sync::atomic::Ordering::Acquire)
            && branch_cache()
                .generation
                .load(std::sync::atomic::Ordering::Acquire)
                == expected_gen
    }
    #[cfg(not(unix))]
    {
        let _ = (snapshot, expected_gen);
        false
    }
}

/// Verifies under `BranchCache::inner.read()` at `expected_gen` that every
/// project in `projects` has `exists == true` and its `git_branch` equals the
/// exact `BranchCache` entry at `expected_gen`, validates every entry live
/// outside the lock, and returns a retained [`ValidatedProjectsSnapshot`].
/// Closes the race where a concurrent branch/access change populates
/// `BranchCache` after `resolve_project_rows` read an earlier state.
pub(crate) fn validate_projects_match_at_gen(
    projects: &[(String, bool, Option<String>)],
    expected_gen: u64,
) -> Option<ValidatedProjectsSnapshot> {
    #[cfg(unix)]
    {
        let euid = unsafe { libc::geteuid() };
        if euid == 0 && std::env::var_os("SUDO_UID").is_some() {
            return None;
        }
        let cache = branch_cache();
        cache.drain_watches();
        let entries: Vec<(String, std::sync::Arc<CachedBranchEntry>)> = {
            let Ok(inner) = cache.inner.read() else {
                return None;
            };
            if cache.generation.load(std::sync::atomic::Ordering::Acquire) != expected_gen {
                return None;
            }
            let mut out = Vec::with_capacity(projects.len());
            for (cwd, exists, branch) in projects {
                if !*exists {
                    return None;
                }
                let entry = inner.entries.get(cwd)?;
                if entry.branch != *branch {
                    return None;
                }
                out.push((cwd.clone(), std::sync::Arc::clone(entry)));
            }
            out
        };
        let mut all_inotify_watched = true;
        for (cwd, entry) in &entries {
            if !entry.inotify_watched {
                all_inotify_watched = false;
            }
            if !entry.is_valid(euid) {
                cache.evict_if_same(cwd, entry);
                return None;
            }
        }
        if cache.generation.load(std::sync::atomic::Ordering::Acquire) != expected_gen {
            return None;
        }
        Some(ValidatedProjectsSnapshot {
            entries: std::sync::Arc::new(entries),
            all_inotify_watched,
        })
    }
    #[cfg(not(unix))]
    {
        let _ = (projects, expected_gen);
        None
    }
}

#[cfg(unix)]
fn build_cached_branch_entry(
    cwd: &Path,
    git_dir: &Path,
    branch: Option<&str>,
    has_config: bool,
) -> Option<CachedBranchEntry> {
    use std::os::unix::ffi::OsStrExt;
    if !has_config {
        return None;
    }
    let euid = unsafe { libc::geteuid() };
    if euid == 0 && std::env::var_os("SUDO_UID").is_some() {
        return None;
    }
    // For multi-component branch names (e.g. `feature/x`), only cache when the
    // first component does not already exist under `.git/`, `refs/`, `refs/tags/`,
    // or `refs/remotes/`, so creating an ambiguous nested ref must modify one of
    // those stamped directories directly.
    if let Some(b) = branch {
        if let Some((first, _)) = b.split_once('/') {
            let refs = git_dir.join("refs");
            if !matches!(probe_lstat(&git_dir.join(first)), Probe::Missing)
                || !matches!(probe_lstat(&refs.join(first)), Probe::Missing)
                || !matches!(probe_lstat(&refs.join("tags").join(first)), Probe::Missing)
                || !matches!(
                    probe_lstat(&refs.join("remotes").join(first)),
                    Probe::Missing
                )
            {
                return None;
            }
        }
    }
    let now_sec = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .ok()?
        .as_secs() as i64;
    let mut rel_names: Vec<&'static str> = vec!["HEAD", "config", "objects", "refs", "refs/tags"];
    let packed = git_dir.join("packed-refs");
    if matches!(probe_lstat(&packed), Probe::Present(_)) {
        rel_names.push("packed-refs");
    }
    let remotes = git_dir.join("refs/remotes");
    if matches!(probe_lstat(&remotes), Probe::Present(_)) {
        rel_names.push("refs/remotes");
    }
    let mut paths = Vec::with_capacity(2 + rel_names.len());
    paths.push(cwd.to_path_buf());
    paths.push(git_dir.to_path_buf());
    for rel in &rel_names {
        paths.push(git_dir.join(rel));
    }
    let head_idx = 2;
    let mut checks = Vec::with_capacity(paths.len());
    for p in paths {
        let cstr = std::ffi::CString::new(p.as_os_str().as_bytes()).ok()?;
        let stamp = FileStamp::from_cstr(&cstr)?;
        // Never cache symlinks or recently modified inodes (racy-stat protection).
        // `libc::mode_t` is `u16` on macOS and `u32` on Linux.
        #[allow(clippy::unnecessary_cast)]
        let is_symlink = (stamp.mode & (libc::S_IFMT as u32)) == (libc::S_IFLNK as u32);
        if is_symlink || stamp.uid != euid || !stamp.is_settled(now_sec) {
            return None;
        }
        checks.push((cstr, stamp));
    }
    #[cfg(target_os = "linux")]
    let (git_dir_direct_child, git_rel_checks) = {
        #[allow(clippy::unnecessary_cast)]
        let git_is_dir = (checks[1].1.mode & (libc::S_IFMT as u32)) == (libc::S_IFDIR as u32);
        let direct = git_is_dir && git_dir == cwd.join(".git");
        let rel_checks = if direct {
            let mut out = Vec::with_capacity(rel_names.len());
            for (rel, (_, stamp)) in rel_names.iter().zip(&checks[2..]) {
                out.push((std::ffi::CString::new(*rel).ok()?, *stamp));
            }
            out
        } else {
            Vec::new()
        };
        (direct, rel_checks)
    };
    Some(CachedBranchEntry {
        head_idx,
        checks,
        #[cfg(target_os = "linux")]
        git_dir_direct_child,
        #[cfg(target_os = "linux")]
        git_rel_checks,
        inotify_watched: false,
        #[cfg(target_os = "linux")]
        wds: Vec::new(),
        branch: branch.map(str::to_string),
    })
}

/// Resolve the checked-out branch in `cwd` purely in-process by reading `.git/HEAD`
/// (supporting normal repos, subdirectories, and worktree/submodule `.git` files),
/// falling back to `git symbolic-ref` whenever anything is non-standard or ambiguous.
pub(crate) fn branch_fast_sync(
    cwd: &str,
    configured_bin: Option<&str>,
    git_available: bool,
) -> FastBranch {
    if !git_available {
        return FastBranch::Resolved(None);
    }
    if configured_bin.is_some() || has_git_discovery_env_override() {
        return FastBranch::Fallback;
    }
    drain_branch_cache_watches();
    #[cfg(unix)]
    {
        let euid = unsafe { libc::geteuid() };
        if !(euid == 0 && std::env::var_os("SUDO_UID").is_some()) {
            if let Some(found) = branch_cache().get_validated(cwd, euid) {
                return FastBranch::Resolved(found);
            }
        }
    }
    branch_fast_sync_no_env_uncached(cwd)
}

/// Uncached core of [`branch_fast_sync`] when the caller has already verified
/// `git_available && configured_bin.is_none() && !has_git_discovery_env_override()`
/// and checked `branch_cache()`.
fn branch_fast_sync_no_env_uncached(cwd: &str) -> FastBranch {
    let start = Path::new(cwd);
    let start_meta = match std::fs::metadata(start) {
        Ok(meta) => meta,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            return FastBranch::Resolved(None);
        }
        Err(_) => return FastBranch::Fallback,
    };
    if !start_meta.is_dir() {
        return FastBranch::Resolved(None);
    }
    // Inside a `.git` directory or bare repo: let git decide.
    if start
        .components()
        .any(|c| is_dot_git_component(c.as_os_str()))
        || !matches!(probe_lstat(&start.join("HEAD")), Probe::Missing)
    {
        return FastBranch::Fallback;
    }

    // Fast probe at `cwd/.git` first (the 99.9% case: project root is repo root).
    // Only canonicalize and walk physical ancestors when `cwd/.git` is absent so
    // symlinks in intermediate directories match `getcwd()` inside a child `git`.
    let mut is_direct_root = false;
    let (worktree_top, dot_git, top_meta, dot_meta) = match probe_lstat(&start.join(".git")) {
        Probe::Present(dot_meta) => {
            is_direct_root = true;
            (
                start.to_path_buf(),
                start.join(".git"),
                start_meta,
                dot_meta,
            )
        }
        Probe::Error => return FastBranch::Fallback,
        Probe::Missing => {
            let Ok(canon) = std::fs::canonicalize(start) else {
                return FastBranch::Fallback;
            };
            if canon
                .components()
                .any(|c| is_dot_git_component(c.as_os_str()))
            {
                return FastBranch::Fallback;
            }
            #[cfg(unix)]
            let start_dev = {
                use std::os::unix::fs::MetadataExt;
                let Ok(meta) = std::fs::metadata(&canon) else {
                    return FastBranch::Fallback;
                };
                meta.dev()
            };
            let mut found = None;
            let mut cur = canon.as_path();
            loop {
                let Ok(cur_meta) = std::fs::metadata(cur) else {
                    return FastBranch::Fallback;
                };
                #[cfg(unix)]
                {
                    use std::os::unix::fs::MetadataExt;
                    if cur_meta.dev() != start_dev {
                        break;
                    }
                }
                // Bare repo ancestor (e.g. `repo.git/hooks`) has `HEAD` directly.
                if !matches!(probe_lstat(&cur.join("HEAD")), Probe::Missing) {
                    return FastBranch::Fallback;
                }
                let dot_git = cur.join(".git");
                match probe_lstat(&dot_git) {
                    Probe::Present(dot_meta) => {
                        found = Some((cur.to_path_buf(), dot_git, cur_meta, dot_meta));
                        break;
                    }
                    Probe::Error => return FastBranch::Fallback,
                    Probe::Missing => {}
                }
                let Some(parent) = cur.parent() else {
                    break;
                };
                if parent == cur {
                    break;
                }
                cur = parent;
            }
            match found {
                Some(hit) => hit,
                None => return FastBranch::Resolved(None),
            }
        }
    };

    // Match git's `safe.directory` ownership check.
    if !owned_by_current_euid(&top_meta) || !owned_by_current_euid(&dot_meta) {
        return FastBranch::Fallback;
    }

    let is_dir_dot_git = dot_meta.file_type().is_dir();
    let git_dir = if is_dir_dot_git {
        dot_git
    } else if dot_meta.file_type().is_file() {
        let Some(content) = read_small_regular_file(&dot_git, PROBE_CAP) else {
            return FastBranch::Fallback;
        };
        // Git's `read_gitfile_gently` requires exact `"gitdir: "` (single space).
        let Some(rest) = content.strip_prefix("gitdir: ") else {
            return FastBranch::Fallback;
        };
        let raw_target = rest.trim_end_matches(['\r', '\n']);
        if raw_target.is_empty() || raw_target.starts_with([' ', '\t']) {
            return FastBranch::Fallback;
        }
        let target_path = Path::new(raw_target);
        let git_dir = if target_path.is_absolute() {
            target_path.to_path_buf()
        } else {
            worktree_top.join(target_path)
        };
        let Probe::Present(gd_meta) = probe_lstat(&git_dir) else {
            return FastBranch::Fallback;
        };
        if !gd_meta.file_type().is_dir() || !owned_by_current_euid(&gd_meta) {
            return FastBranch::Fallback;
        }
        git_dir
    } else {
        return FastBranch::Fallback;
    };

    // Resolve `<git_dir>/commondir` unconditionally (applies to both `.git` files and dirs).
    let commondir_file = git_dir.join("commondir");
    let has_commondir;
    let common_dir = match probe_lstat(&commondir_file) {
        Probe::Missing => {
            has_commondir = false;
            git_dir.clone()
        }
        Probe::Error => return FastBranch::Fallback,
        Probe::Present(_) => {
            has_commondir = true;
            let Some(rel) = read_small_regular_file(&commondir_file, PROBE_CAP) else {
                return FastBranch::Fallback;
            };
            let rel = rel.trim_end_matches(['\r', '\n']);
            if rel.is_empty() {
                return FastBranch::Fallback;
            }
            let rel_path = Path::new(rel);
            let cd = if rel_path.is_absolute() {
                rel_path.to_path_buf()
            } else {
                git_dir.join(rel_path)
            };
            let Probe::Present(cd_meta) = probe_lstat(&cd) else {
                return FastBranch::Fallback;
            };
            if !cd_meta.file_type().is_dir() || !owned_by_current_euid(&cd_meta) {
                return FastBranch::Fallback;
            }
            cd
        }
    };

    if !verify_files_git_directory(&common_dir) {
        return FastBranch::Fallback;
    }
    let Some(has_config) = config_allows_fast_path(&common_dir) else {
        return FastBranch::Fallback;
    };

    let Some(head_raw) = read_small_regular_file(&git_dir.join("HEAD"), PROBE_CAP) else {
        return FastBranch::Fallback;
    };
    let head = head_raw.trim_end_matches(['\r', '\n']);
    let resolved = if let Some(rest) = head.strip_prefix("ref:") {
        let target = rest.trim_start_matches([' ', '\t']);
        let Some(branch) = target.strip_prefix("refs/heads/") else {
            return FastBranch::Fallback;
        };
        if branch_name_may_be_ambiguous(&git_dir, &common_dir, branch) {
            return FastBranch::Fallback;
        }
        Some(branch.to_string())
    } else if (head.len() == 40 || head.len() == 64) && head.bytes().all(|b| b.is_ascii_hexdigit())
    {
        // Detached HEAD: 40-char SHA-1 or 64-char SHA-256 hex OID.
        None
    } else {
        return FastBranch::Fallback;
    };

    // Populate zero-staleness cache for settled normal directory repo roots.
    #[cfg(unix)]
    if is_direct_root && is_dir_dot_git && !has_commondir {
        if let Some(entry) =
            build_cached_branch_entry(start, &git_dir, resolved.as_deref(), has_config)
        {
            let euid = unsafe { libc::geteuid() };
            branch_cache().insert(cwd.to_string(), entry, euid);
        }
    }

    FastBranch::Resolved(resolved)
}

/// Combined `exists` (`is_dir`) + in-process branch check for a batch of project
/// rows, hoisting `geteuid()`, `SUDO_UID`, and a single short `BranchCache` read
/// lock across the batch while still validating every entry outside the lock.
/// Callers should call [`drain_branch_cache_watches`] once beforehand.
pub(crate) fn probe_projects_fast_batch(
    paths: &[&str],
    configured_bin: Option<&str>,
    git_available: bool,
    env_override: bool,
) -> Vec<(bool, FastBranch)> {
    let can_fast = git_available && configured_bin.is_none() && !env_override;
    #[cfg(unix)]
    let (cache, euid, cached_entries) = if can_fast {
        let euid = unsafe { libc::geteuid() };
        if !(euid == 0 && std::env::var_os("SUDO_UID").is_some()) {
            let cache = branch_cache();
            let entries = cache.snapshot_entries(paths);
            (Some(cache), euid, entries)
        } else {
            (None, euid, Vec::new())
        }
    } else {
        (None, 0, Vec::new())
    };

    let mut out = Vec::with_capacity(paths.len());
    for (idx, &cwd) in paths.iter().enumerate() {
        #[cfg(not(unix))]
        let _ = idx;
        #[cfg(unix)]
        if let Some(cache) = cache {
            if let Some(entry) = cached_entries[idx].as_ref() {
                if entry.is_valid(euid) {
                    out.push((true, FastBranch::Resolved(entry.branch.clone())));
                    continue;
                }
                cache.evict_if_same(cwd, entry);
            }
        }
        if !Path::new(cwd).is_dir() {
            out.push((false, FastBranch::Resolved(None)));
            continue;
        }
        if !git_available {
            out.push((true, FastBranch::Resolved(None)));
            continue;
        }
        if !can_fast {
            out.push((true, FastBranch::Fallback));
            continue;
        }
        out.push((true, branch_fast_sync_no_env_uncached(cwd)));
    }
    out
}

/// Fallback `git symbolic-ref --quiet --short HEAD` subprocess call.
pub(crate) async fn branch_via_git(
    cwd: &str,
    configured_bin: Option<&str>,
    timeout: Duration,
) -> Option<String> {
    let git = git_bin(configured_bin)?;
    let out = run(
        &git,
        cwd,
        &["symbolic-ref", "--quiet", "--short", "HEAD"],
        timeout,
        PROBE_CAP,
    )
    .await
    .ok()?;
    let name = out.stdout.trim();
    (out.ok && !name.is_empty()).then(|| name.to_string())
}

/// The branch checked out in `cwd`; `None` outside a repository, on a detached
/// head, or when git cannot answer within `timeout`.
pub async fn branch(cwd: &str, configured_bin: Option<&str>, timeout: Duration) -> Option<String> {
    if configured_bin.is_none() {
        let cwd_owned = cwd.to_string();
        if let Ok(FastBranch::Resolved(found)) = tokio::task::spawn_blocking(move || {
            let has_git = git_bin(None).is_some();
            branch_fast_sync(&cwd_owned, None, has_git)
        })
        .await
        {
            return found;
        }
    }
    branch_via_git(cwd, configured_bin, timeout).await
}

/// The top folder of the work tree `cwd` is in, as git names it; `None` outside a
/// repository, or when git cannot answer within `timeout`.
pub async fn toplevel(
    cwd: &str,
    configured_bin: Option<&str>,
    timeout: Duration,
) -> Option<PathBuf> {
    let git = git_bin(configured_bin)?;
    if configured_bin.is_none() {
        let cwd_owned = cwd.to_string();
        if let Ok(Some(wt)) =
            tokio::task::spawn_blocking(move || discover_worktree_fast(&cwd_owned)).await
        {
            return Some(wt.top);
        }
    }
    let out = run(
        &git,
        cwd,
        &["rev-parse", "--show-toplevel"],
        timeout,
        PROBE_CAP,
    )
    .await
    .ok()?;
    let top = out.stdout.trim_end_matches('\n');
    (out.ok && !out.stdout_truncated && !top.is_empty()).then(|| PathBuf::from(top))
}

/// A working tree as the session list shows it.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TreeFacts {
    pub branch: Option<String>,
    pub diff_stat: Option<protocol::event::DiffStat>,
    pub repo: Option<protocol::event::RepoFact>,
}

/// The branch, line counts and repository of the working tree at `cwd`, each `None` when git
/// cannot say. Children run strictly sequentially to preserve repository serialization under
/// the daemon's per-folder gate.
pub async fn tree_facts(cwd: &str, configured_bin: Option<&str>, timeout: Duration) -> TreeFacts {
    let Some(git) = git_bin(configured_bin) else {
        return TreeFacts::default();
    };
    let fast_wt = if configured_bin.is_none() {
        let cwd_owned = cwd.to_string();
        tokio::task::spawn_blocking(move || discover_worktree_fast(&cwd_owned))
            .await
            .ok()
            .flatten()
    } else {
        None
    };
    let (common_path, top_path, remotes_empty) = if let Some(wt) = fast_wt {
        (wt.common_dir, wt.top, wt.remotes_empty)
    } else {
        let Some(dirs) = run(
            &git,
            cwd,
            &[
                "rev-parse",
                "--path-format=absolute",
                "--git-common-dir",
                "--show-toplevel",
            ],
            timeout,
            PROBE_CAP,
        )
        .await
        .ok()
        .filter(|out| out.ok && !out.stdout_truncated) else {
            return TreeFacts::default();
        };
        let mut lines = dirs.stdout.lines();
        let (Some(common_str), Some(top_str)) = (lines.next(), lines.next()) else {
            return TreeFacts::default();
        };
        (PathBuf::from(common_str), PathBuf::from(top_str), false)
    };
    let main_path = match common_path.parent() {
        Some(main) if common_path.file_name() == Some(".git".as_ref()) => {
            main.to_str().map(str::to_string)
        }
        _ => top_path.to_str().map(str::to_string),
    };

    let (branch, tracked_stat, untracked_task) =
        match run(&git, cwd, STATUS_ALL_ARGS, timeout, LISTING_CAP).await {
            Ok(status) if status.ok => {
                let parsed = parse_status_full(&status.stdout, status.stdout_truncated);
                let branch = parsed.head.branch;
                let untracked_info = if status.stdout_truncated {
                    untracked_from_ls_files(&git, cwd, timeout)
                        .await
                        .filter(|(_, truncated, _)| !truncated)
                        .map(|(names, _, _)| names)
                } else {
                    Some(parsed.untracked)
                };
                match untracked_info {
                    Some(names) => {
                        // Pure file I/O (no git child): overlap with sequential git diff + origin read.
                        let untracked_task = (!names.is_empty()).then(|| {
                            tokio::task::spawn_blocking(move || {
                                count_untracked_totals(&top_path, &names).1
                            })
                        });
                        let tracked = if parsed.head.oid.is_some()
                            && !parsed.has_tracked
                            && !status.stdout_truncated
                        {
                            Some((0, 0))
                        } else {
                            tracked_diff_totals(
                                &git,
                                cwd,
                                parsed.head.oid.as_ref().map(|_| "HEAD"),
                                timeout,
                            )
                            .await
                            .map(|(_, added, removed)| (added, removed))
                        };
                        (branch, tracked, untracked_task)
                    }
                    None => (branch, None, None),
                }
            }
            _ => (branch(cwd, configured_bin, timeout).await, None, None),
        };

    let repo = match main_path {
        Some(main_path) => match Path::new(&main_path).file_name().and_then(|n| n.to_str()) {
            Some(name) => {
                let name = name.to_string();
                if remotes_empty {
                    Some(protocol::event::RepoFact {
                        name,
                        remote: None,
                        main_path,
                    })
                } else {
                    let origin = run(
                        &git,
                        cwd,
                        &["remote", "get-url", "origin"],
                        timeout,
                        PROBE_CAP,
                    )
                    .await
                    .ok();
                    origin.map(|origin| protocol::event::RepoFact {
                        name,
                        remote: origin.ok.then(|| remote_key(&origin.stdout)).flatten(),
                        main_path,
                    })
                }
            }
            None => None,
        },
        None => None,
    };

    let diff_stat = match tracked_stat {
        Some((tracked_added, tracked_removed)) => {
            let untracked_added = match untracked_task {
                Some(task) => task.await.ok(),
                None => Some(0),
            };
            untracked_added.map(|added| protocol::event::DiffStat {
                added: tracked_added + added,
                removed: tracked_removed,
            })
        }
        None => None,
    };

    TreeFacts {
        branch,
        diff_stat,
        repo,
    }
}

/// The repository `cwd` is in: its main checkout, the folder holding the `.git` its worktrees
/// share, else (a submodule) the top of `cwd`'s own work tree; and its `origin` ([`remote_key`]).
/// `None` outside a repository, or when git cannot answer.
#[cfg(test)]
pub async fn repo_fact(
    cwd: &str,
    configured_bin: Option<&str>,
    timeout: Duration,
) -> Option<protocol::event::RepoFact> {
    let git = git_bin(configured_bin)?;
    let fast_wt = if configured_bin.is_none() {
        let cwd_owned = cwd.to_string();
        tokio::task::spawn_blocking(move || discover_worktree_fast(&cwd_owned))
            .await
            .ok()
            .flatten()
    } else {
        None
    };
    let (common_path, top_path, remotes_empty) = if let Some(wt) = fast_wt {
        (wt.common_dir, wt.top, wt.remotes_empty)
    } else {
        let dirs = run(
            &git,
            cwd,
            &[
                "rev-parse",
                "--path-format=absolute",
                "--git-common-dir",
                "--show-toplevel",
            ],
            timeout,
            PROBE_CAP,
        )
        .await
        .ok()?;
        if !dirs.ok || dirs.stdout_truncated {
            return None;
        }
        let mut lines = dirs.stdout.lines();
        (
            PathBuf::from(lines.next()?),
            PathBuf::from(lines.next()?),
            false,
        )
    };
    let main_path = match common_path.parent() {
        Some(main) if common_path.file_name() == Some(".git".as_ref()) => {
            main.to_str()?.to_string()
        }
        _ => top_path.to_str()?.to_string(),
    };
    let remote = if remotes_empty {
        None
    } else {
        let origin = run(
            &git,
            cwd,
            &["remote", "get-url", "origin"],
            timeout,
            PROBE_CAP,
        )
        .await
        .ok()?;
        origin.ok.then(|| remote_key(&origin.stdout)).flatten()
    };
    Some(protocol::event::RepoFact {
        name: Path::new(&main_path).file_name()?.to_str()?.to_string(),
        remote,
        main_path,
    })
}

/// A remote's URL as one key for its repository: `github.com/<owner>/<name>` in lower case, as
/// [`crate::github::parse_remote`] reads it; `None` for any other host.
pub fn remote_key(url: &str) -> Option<String> {
    let repo = crate::github::parse_remote(url)?;
    Some(format!("{}/{}/{}", repo.host, repo.owner, repo.name).to_ascii_lowercase())
}

/// The sum of the working tree's counted lines: what the open diff's files add up to. A file
/// with no count (binary, not a regular file, past the reading budget) adds nothing, as a
/// binary change always has. `None` outside a repository, when git cannot list the tracked
/// files, and when the listing passed [`LISTING_CAP`]: files left out would be lines left out.
#[cfg(test)]
pub async fn diff_stat(
    cwd: &str,
    configured_bin: Option<&str>,
    timeout: Duration,
) -> Option<protocol::event::DiffStat> {
    let git = git_bin(configured_bin)?;
    let top = run(
        &git,
        cwd,
        &["rev-parse", "--show-toplevel"],
        timeout,
        PROBE_CAP,
    )
    .await
    .ok()?;
    if !top.ok || top.stdout_truncated {
        return None;
    }
    let top_path = PathBuf::from(top.stdout.trim_end_matches('\n'));
    let status = run(&git, cwd, STATUS_ALL_ARGS, timeout, LISTING_CAP)
        .await
        .ok()?;
    if !status.ok {
        return None;
    }
    let parsed = parse_status_full(&status.stdout, status.stdout_truncated);
    let untracked_names = if status.stdout_truncated {
        let (names, truncated, _) = untracked_from_ls_files(&git, cwd, timeout).await?;
        if truncated {
            return None;
        }
        names
    } else {
        parsed.untracked
    };
    let untracked_task = (!untracked_names.is_empty()).then(|| {
        tokio::task::spawn_blocking(move || count_untracked_totals(&top_path, &untracked_names).1)
    });
    let (tracked_added, tracked_removed) =
        if parsed.head.oid.is_some() && !parsed.has_tracked && !status.stdout_truncated {
            (0, 0)
        } else {
            let (_, added, removed) =
                tracked_diff_totals(&git, cwd, parsed.head.oid.as_ref().map(|_| "HEAD"), timeout)
                    .await?;
            (added, removed)
        };
    let untracked_added = match untracked_task {
        Some(task) => task.await.ok()?,
        None => 0,
    };
    Some(protocol::event::DiffStat {
        added: tracked_added + untracked_added,
        removed: tracked_removed,
    })
}

/// The longest one [`run_git`] read takes, its git children together.
const RUN_GIT_DEADLINE: Duration = Duration::from_secs(20);

/// A run's repository for its Changes panel; `Err` is the note saying why there is none.
/// Git's children run one after another, each within `timeout`, all within
/// [`RUN_GIT_DEADLINE`], with the diff's switches: no fsmonitor, external diff or textconv
/// program runs. A filter the repository's attributes name (Git LFS) still runs, and the
/// diff listing may refresh the index, as any `git status` or `git diff` does. `changed`
/// counts every file listed, before the row and frame limits of a `diff` reply.
pub async fn run_git(
    cwd: &str,
    configured_bin: Option<&str>,
    timeout: Duration,
) -> Result<protocol::ws::RunGit, String> {
    tokio::time::timeout(
        RUN_GIT_DEADLINE,
        run_git_inner(cwd, configured_bin, timeout),
    )
    .await
    .unwrap_or_else(|_| {
        Err(format!(
            "git did not answer within {} s",
            RUN_GIT_DEADLINE.as_secs()
        ))
    })
    .map(|(read, _, _)| read)
}

/// Like [`run_git`], and when on a branch also resolves [`PrRemotes`] sequentially by
/// reusing the push remote name already read from `for-each-ref` (outside [`RUN_GIT_DEADLINE`]
/// so a slow remote URL lookup never discards a completed `RunGit`).
pub(crate) async fn run_git_with_pr_remotes(
    cwd: &str,
    configured_bin: Option<&str>,
    timeout: Duration,
) -> (Result<protocol::ws::RunGit, String>, Option<PrRemotes>) {
    let read = tokio::time::timeout(
        RUN_GIT_DEADLINE,
        run_git_inner(cwd, configured_bin, timeout),
    )
    .await
    .unwrap_or_else(|_| {
        Err(format!(
            "git did not answer within {} s",
            RUN_GIT_DEADLINE.as_secs()
        ))
    });
    match read {
        Ok((run_git, push_remote, remotes_empty)) => {
            let urls = if remotes_empty {
                None
            } else {
                match (&run_git.branch, git_bin(configured_bin)) {
                    (Some(branch), Some(git)) => {
                        let push = match push_remote {
                            Some(push) => Some(push),
                            None => push_remote_name(&git, cwd, branch, timeout).await,
                        };
                        match push {
                            Some(push) => resolve_pr_remotes(&git, cwd, push, timeout).await,
                            None => None,
                        }
                    }
                    _ => None,
                }
            };
            (Ok(run_git), urls)
        }
        Err(note) => (Err(note), None),
    }
}

async fn run_git_inner(
    cwd: &str,
    configured_bin: Option<&str>,
    timeout: Duration,
) -> Result<(protocol::ws::RunGit, Option<String>, bool), String> {
    if cwd.is_empty() || !Path::new(cwd).is_dir() {
        return Err(format!("session directory {cwd:?} is not readable"));
    }
    let git = git_bin(configured_bin).ok_or("git is not installed at a known location")?;
    let failed = |err: anyhow::Error| format!("could not read git: {err:#}");
    let fast_wt = if configured_bin.is_none() {
        let cwd_owned = cwd.to_string();
        tokio::task::spawn_blocking(move || discover_worktree_fast(&cwd_owned))
            .await
            .ok()
            .flatten()
    } else {
        None
    };
    let (top, remotes_empty) = if let Some(wt) = fast_wt {
        (wt.top, wt.remotes_empty)
    } else {
        let inside = run(
            &git,
            cwd,
            &["rev-parse", "--is-inside-work-tree", "--show-toplevel"],
            timeout,
            PROBE_CAP,
        )
        .await
        .map_err(failed)?;
        let mut inside_lines = inside.stdout.lines();
        let is_inside = inside.ok
            && !inside.stdout_truncated
            && inside_lines.next().map(str::trim) == Some("true");
        let Some(top_str) = inside_lines.next().filter(|top| !top.is_empty()) else {
            return Err("not a git repository".into());
        };
        if !is_inside {
            return Err("not a git repository".into());
        }
        (PathBuf::from(top_str), false)
    };

    let status = run(&git, cwd, STATUS_ALL_ARGS, timeout, LISTING_CAP)
        .await
        .map_err(failed)?;
    if !status.ok {
        return Err(format!(
            "git status failed: {}",
            status.stderr.lines().next().unwrap_or_default()
        ));
    }
    let status_full = parse_status_full(&status.stdout, status.stdout_truncated);
    let head = status_full.head;
    let (untracked_names, untracked_truncated, untracked_stderr_warn) =
        if status.stdout_truncated || !status.stderr.trim().is_empty() {
            // Tracked entries may have crowded out `? ` entries at 1 MiB, or git status may
            // have logged a non-untracked stderr warning: confirm untracked via `ls-files`.
            untracked_from_ls_files(&git, cwd, timeout)
                .await
                .ok_or("git could not list the changed files")?
        } else {
            (status_full.untracked, false, false)
        };
    // Pure file I/O (no git child): overlap untracked line counting with sequential git diff.
    let untracked_task = (!untracked_names.is_empty()).then(|| {
        tokio::task::spawn_blocking(move || count_untracked_totals(&top, &untracked_names))
    });

    let (tracked_files, tracked_added, tracked_removed) =
        if head.oid.is_some() && !status_full.has_tracked && !status.stdout_truncated {
            (0, 0, 0)
        } else {
            tracked_diff_totals(&git, cwd, head.oid.as_ref().map(|_| "HEAD"), timeout)
                .await
                .ok_or("git could not list the changed files")?
        };
    let (untracked_count, untracked_added, untracked_uncounted) = match untracked_task {
        Some(task) => task
            .await
            .map_err(|_| "git could not list the changed files".to_string())?,
        None => (0, 0, false),
    };
    let complete = !untracked_truncated && !untracked_uncounted && !untracked_stderr_warn;
    let changed = protocol::ws::ChangedFiles {
        files: tracked_files + untracked_count,
        added: tracked_added + untracked_added,
        removed: tracked_removed,
        complete,
    };

    let Remotes {
        base,
        pushed,
        push_remote,
    } = if remotes_empty {
        Remotes {
            base: None,
            pushed: false,
            push_remote: Some("origin".to_string()),
        }
    } else {
        remotes(
            &git,
            cwd,
            head.branch.as_deref(),
            head.oid.as_deref(),
            timeout,
        )
        .await
    };
    // Counted from the commit status read, so a commit made during the read cannot make
    // `ahead` disagree with `head_oid`.
    let ahead = match (&head.oid, &base) {
        (Some(oid), Some(base)) => {
            let range = format!("{}..{oid}", base.reference);
            run(
                &git,
                cwd,
                &["rev-list", "--count", &range],
                timeout,
                PROBE_CAP,
            )
            .await
            .ok()
            .filter(|out| out.ok)
            .and_then(|out| out.stdout.trim().parse().ok())
        }
        _ => None,
    };
    let from_base = match (&head.oid, &base) {
        (Some(oid), Some(base)) => {
            if ahead == Some(0) {
                // `base..oid` is empty, so `oid` is reachable from `base` and `merge-base(oid, base) == oid`.
                Some(Box::new(protocol::ws::FromBase {
                    merge_base: oid.clone(),
                    changed,
                }))
            } else {
                match merge_base(&git, cwd, oid, &base.reference, timeout).await {
                    Some(merge_base) if merge_base == *oid => {
                        Some(Box::new(protocol::ws::FromBase {
                            merge_base,
                            changed,
                        }))
                    }
                    Some(merge_base) => tracked_diff_totals(&git, cwd, Some(&merge_base), timeout)
                        .await
                        .map(|(files, added, removed)| {
                            Box::new(protocol::ws::FromBase {
                                merge_base,
                                changed: protocol::ws::ChangedFiles {
                                    files: files + untracked_count,
                                    added: added + untracked_added,
                                    removed,
                                    complete,
                                },
                            })
                        }),
                    None => None,
                }
            }
        }
        _ => None,
    };

    Ok((
        protocol::ws::RunGit {
            branch: head.branch,
            head_oid: head.oid,
            base,
            changed,
            ahead,
            pushed,
            unmerged: head.unmerged,
            read_at: protocol::time::now_rfc3339(),
            gh: None,
            gh_host: None,
            pr: None,
            gh_read_at: None,
            gh_repo: None,
            from_base,
        },
        push_remote,
        remotes_empty,
    ))
}

/// The merge-base of `head` and `base`; `None` when they share no commit or git cannot say.
async fn merge_base(
    git: &Path,
    cwd: &str,
    head: &str,
    base: &str,
    timeout: Duration,
) -> Option<String> {
    let out = run(git, cwd, &["merge-base", head, base], timeout, PROBE_CAP)
        .await
        .ok()?;
    let oid = out.stdout.trim();
    (out.ok && !oid.is_empty()).then(|| oid.to_string())
}

async fn push_remote_name(
    git: &Path,
    cwd: &str,
    branch: &str,
    timeout: Duration,
) -> Option<String> {
    let local = format!("refs/heads/{branch}");
    let named = run(
        git,
        cwd,
        &["for-each-ref", "--format=%(push:remotename)", &local],
        timeout,
        PROBE_CAP,
    )
    .await
    .ok()
    .filter(|out| out.ok)?;
    Some(
        Some(named.stdout.trim().to_string())
            .filter(|remote| !remote.is_empty())
            .unwrap_or_else(|| "origin".to_string()),
    )
}

/// Resolve head and target remote URLs for `push` using one `git remote -v` call,
/// falling back to per-remote `remote get-url` on truncation, error, or path-like remotes.
async fn resolve_pr_remotes(
    git: &Path,
    cwd: &str,
    push: String,
    timeout: Duration,
) -> Option<PrRemotes> {
    if let Ok(out) = run(git, cwd, &["remote", "-v"], timeout, LISTING_CAP).await {
        if out.ok && !out.stdout_truncated {
            let mut fetch_urls: std::collections::HashMap<&str, &str> =
                std::collections::HashMap::new();
            let mut push_urls: std::collections::HashMap<&str, &str> =
                std::collections::HashMap::new();
            for line in out.stdout.lines() {
                let Some((name, rest)) = line.split_once('\t') else {
                    continue;
                };
                if let Some(url) = rest.strip_suffix(" (fetch)") {
                    fetch_urls.entry(name).or_insert(url.trim());
                } else if let Some(url) = rest.strip_suffix(" (push)") {
                    push_urls.entry(name).or_insert(url.trim());
                }
            }
            let path_like_push = !push.contains(':')
                && !push_urls.contains_key(push.as_str())
                && (push.contains('/') || push.starts_with('.'));
            if !path_like_push {
                let head = if push.contains(':') {
                    push.clone()
                } else {
                    push_urls.get(push.as_str())?.to_string()
                };
                let mut target = None;
                for remote in ["upstream", "origin", push.as_str()] {
                    if remote.contains(':') {
                        target = Some(remote.to_string());
                        break;
                    }
                    if let Some(url) = fetch_urls.get(remote) {
                        target = Some((*url).to_string());
                        break;
                    }
                }
                let target = target?;
                return Some(PrRemotes { push, head, target });
            }
        }
    }

    let head = remote_url(git, cwd, &push, true, timeout).await?;
    let mut target = None;
    for remote in ["upstream", "origin", push.as_str()] {
        target = remote_url(git, cwd, remote, false, timeout).await;
        if target.is_some() {
            break;
        }
    }
    let target = target?;
    Some(PrRemotes { push, head, target })
}

/// The remote `branch` pushes to (`%(push:remotename)`: its `pushRemote`,
/// `remote.pushDefault`, or the upstream's), else `origin`: the URL it pushes to; and the URL
/// the remote named `upstream` (a fork's parent) fetches from, else `origin`'s, else the push
/// remote's: what [`crate::github`] names the head and target repositories by. Never the
/// branch's own upstream remote, which a push (`-u`) changes.
pub(crate) async fn push_remote_urls(
    cwd: &str,
    configured_bin: Option<&str>,
    branch: &str,
    timeout: Duration,
) -> Option<PrRemotes> {
    let git = git_bin(configured_bin)?;
    let push = push_remote_name(&git, cwd, branch, timeout).await?;
    resolve_pr_remotes(&git, cwd, push, timeout).await
}

/// Where a branch's pull request comes from and goes: [`push_remote_urls`].
pub(crate) struct PrRemotes {
    /// The remote the branch pushes to: its name, or the URL a branch names as its remote.
    pub push: String,
    /// The URL it pushes to.
    pub head: String,
    /// The URL of the repository a pull request goes into.
    pub target: String,
}

/// The longest a push may take: a repository's `pre-push` hook (a test run) works inside it.
const PUSH_TIMEOUT: Duration = Duration::from_secs(120);

/// Why [`push`] did not push.
#[derive(Debug, PartialEq, Eq)]
pub enum PushFailure {
    /// Git refused (a hook, the remote, credentials): its first line.
    Refused(String),
    /// No answer within [`PUSH_TIMEOUT`]; it may have pushed.
    Timeout,
}

/// Push `branch` to `remote` (a remote's name or a URL) as the branch of the same name there,
/// and make that the branch's upstream: no force, no tags, the repository's `pre-push` hook
/// running as it does for the person's own `git push`, through their login shell's `PATH`.
pub async fn push(
    cwd: &str,
    configured_bin: Option<&str>,
    remote: &str,
    branch: &str,
    environment: &std::collections::HashMap<std::ffi::OsString, std::ffi::OsString>,
) -> std::result::Result<(), PushFailure> {
    let Some(git) = git_bin(configured_bin) else {
        return Err(PushFailure::Refused("git is not installed".into()));
    };
    let refspec = format!("refs/heads/{branch}:refs/heads/{branch}");
    let args = [
        "push",
        "--no-follow-tags",
        "-u",
        "--",
        remote,
        refspec.as_str(),
    ];
    match run_write(&git, cwd, &args, PUSH_TIMEOUT, environment).await {
        Ok(out) if out.ok => Ok(()),
        // Git's first line names the remote ("To <url>"); the reason follows it.
        Ok(out) => Err(PushFailure::Refused(
            out.stderr
                .lines()
                .map(str::trim)
                .find(|line| !line.is_empty() && !line.starts_with("To "))
                .map(|line| line.chars().take(300).collect())
                .unwrap_or_default(),
        )),
        Err(err) if format!("{err:#}").contains("timed out") => Err(PushFailure::Timeout),
        Err(err) => Err(PushFailure::Refused(format!("{err:#}"))),
    }
}

/// The two ends a run's conflicts are read between: the commit checked out and [`RunGit`]'s
/// base, with the repository's common git folder (the same for all its worktrees).
///
/// [`RunGit`]: protocol::ws::RunGit
pub struct ConflictEnds {
    pub head_oid: String,
    pub base: protocol::ws::RunGitBase,
    pub common_dir: String,
}

/// [`ConflictEnds`] at `cwd`, read before anything is fetched so a commit made meanwhile is not
/// what is compared. `Err` is the note saying why there are none.
pub async fn conflict_ends(
    cwd: &str,
    configured_bin: Option<&str>,
    timeout: Duration,
) -> std::result::Result<ConflictEnds, String> {
    let git = git_bin(configured_bin).ok_or("git is not installed at a known location")?;
    let common_dir = run(
        &git,
        cwd,
        &["rev-parse", "--path-format=absolute", "--git-common-dir"],
        timeout,
        PROBE_CAP,
    )
    .await
    .ok()
    .filter(|out| out.ok)
    .map(|out| out.stdout.trim().to_string())
    .ok_or("not a git repository")?;
    let head_oid = commit_oid(&git, cwd, "HEAD", timeout)
        .await
        .ok_or("no commit is checked out")?;
    let branch = branch(cwd, configured_bin, timeout).await;
    let base = remotes(&git, cwd, branch.as_deref(), Some(&head_oid), timeout)
        .await
        .base
        .ok_or("no base branch is known: no remote names its default branch")?;
    Ok(ConflictEnds {
        head_oid,
        base,
        common_dir,
    })
}

/// The commit `name` resolves to at `cwd` now.
pub async fn ref_oid(
    cwd: &str,
    configured_bin: Option<&str>,
    name: &str,
    timeout: Duration,
) -> Option<String> {
    commit_oid(&git_bin(configured_bin)?, cwd, name, timeout).await
}

async fn commit_oid(git: &Path, cwd: &str, name: &str, timeout: Duration) -> Option<String> {
    let rev = format!("{name}^{{commit}}");
    let out = run(
        git,
        cwd,
        &["rev-parse", "--verify", "--quiet", &rev],
        timeout,
        PROBE_CAP,
    )
    .await
    .ok()?;
    let oid = out.stdout.trim();
    (out.ok && !oid.is_empty()).then(|| oid.to_string())
}

/// How long a fetch of a base may take.
const FETCH_TIMEOUT: Duration = Duration::from_secs(30);

/// `base` fetched from its remote into its own ref, through the login shell as [`push`] is (the
/// person's credentials), with nothing that could ask: no askpass program (`GIT_ASKPASS` set
/// empty), no ssh askpass, no credential manager window. `Err` is git's line.
pub async fn fetch_base(
    cwd: &str,
    configured_bin: Option<&str>,
    base: &protocol::ws::RunGitBase,
    environment: &std::collections::HashMap<std::ffi::OsString, std::ffi::OsString>,
) -> std::result::Result<(), String> {
    let git = git_bin(configured_bin).ok_or("git is not installed")?;
    let mut environment = environment.clone();
    environment.insert("GIT_ASKPASS".into(), "".into());
    environment.insert("SSH_ASKPASS_REQUIRE".into(), "never".into());
    let refspec = format!("+refs/heads/{}:{}", base.name, base.reference);
    let args = [
        "-c",
        "credential.interactive=false",
        "fetch",
        "--no-tags",
        "--no-write-fetch-head",
        "--recurse-submodules=no",
        "--",
        base.remote.as_str(),
        refspec.as_str(),
    ];
    match run_write(&git, cwd, &args, FETCH_TIMEOUT, &environment).await {
        Ok(out) if out.ok => Ok(()),
        Ok(out) => Err(out
            .stderr
            .lines()
            .map(str::trim)
            .find(|line| !line.is_empty())
            .map(|line| line.chars().take(300).collect())
            .unwrap_or_else(|| "git fetch failed".into())),
        Err(err) => Err(format!("{err:#}")),
    }
}

/// How long a merge of the two ends may take.
const MERGE_TREE_TIMEOUT: Duration = Duration::from_secs(15);

/// The most conflicted paths a reply names.
const MAX_CONFLICT_FILES: usize = 100;

/// `head_oid` merged with `base_oid` by git, in its object store only, from the repository's top
/// (git names the paths from where it runs): that top, the tree it wrote, whether it merged
/// cleanly (its exit status alone), and the conflicted paths. `Err` is the note.
async fn merge_tree(
    git: &Path,
    cwd: &str,
    head_oid: &str,
    base_oid: &str,
) -> std::result::Result<(String, String, bool, Vec<String>), String> {
    let top = run(
        git,
        cwd,
        &["rev-parse", "--show-toplevel"],
        MERGE_TREE_TIMEOUT,
        PROBE_CAP,
    )
    .await
    .ok()
    .filter(|out| out.ok)
    .map(|out| out.stdout.trim().to_string())
    .filter(|top| !top.is_empty())
    .ok_or("not a git work tree")?;
    let out = run(
        git,
        &top,
        &[
            "-c",
            "merge.conflictStyle=merge",
            "merge-tree",
            "--write-tree",
            "-z",
            "--name-only",
            head_oid,
            base_oid,
        ],
        MERGE_TREE_TIMEOUT,
        LISTING_CAP,
    )
    .await
    .map_err(|err| format!("{err:#}"))?;
    let clean = match out.code {
        Some(0) => true,
        Some(1) => false,
        // 129 is git's usage error: a git before 2.38 has no `--write-tree`.
        Some(129) => return Err("comparing with the base needs git 2.38 or later".into()),
        _ => {
            return Err(out
                .stderr
                .lines()
                .map(str::trim)
                .find(|line| !line.is_empty())
                .map(|line| line.chars().take(300).collect())
                .unwrap_or_else(|| "git merge-tree did not finish".into()))
        }
    };
    // The tree, then the conflicted paths up to an empty field; git's messages after it are
    // not read (their layout differs between git versions).
    let mut fields = out.stdout.split('\0');
    let tree = fields.next().unwrap_or_default().trim().to_string();
    let files = fields
        .take_while(|field| !field.is_empty())
        .map(str::to_string)
        .collect();
    Ok((top, tree, clean, files))
}

/// `head_oid` and `base_oid` at `cwd` compared: whether they merge cleanly, and the first
/// [`MAX_CONFLICT_FILES`] conflicted paths with whether that is all of them.
pub async fn conflicted_files(
    cwd: &str,
    configured_bin: Option<&str>,
    head_oid: &str,
    base_oid: &str,
) -> std::result::Result<(bool, Vec<String>, bool), String> {
    let git = git_bin(configured_bin).ok_or("git is not installed at a known location")?;
    let (_, _, clean, mut files) = merge_tree(&git, cwd, head_oid, base_oid).await?;
    let complete = files.len() <= MAX_CONFLICT_FILES;
    files.truncate(MAX_CONFLICT_FILES);
    Ok((clean, files, complete))
}

/// The largest conflicted file whose hunks are read.
const MAX_CONFLICT_FILE_BYTES: usize = 1024 * 1024;

/// `path`'s hunks in the merge of `head_oid` with `base_oid`. `Err` is the note: the file has no
/// conflict in that merge, is over [`MAX_CONFLICT_FILE_BYTES`], or has marker-like lines of its own
/// that cannot be told apart from git's (a quoted marker, a title underlined as wide as the separator).
pub async fn conflict_hunks(
    cwd: &str,
    configured_bin: Option<&str>,
    head_oid: &str,
    base_oid: &str,
    path: &str,
    timeout: Duration,
) -> std::result::Result<Vec<protocol::ws::ConflictHunk>, String> {
    let git = git_bin(configured_bin).ok_or("git is not installed at a known location")?;
    let (top, tree, _, files) = merge_tree(&git, cwd, head_oid, base_oid).await?;
    if !files.iter().any(|file| file == path) {
        return Err("the file has no conflict in that comparison".into());
    }
    let object = format!("{tree}:{path}");
    let size = run(&git, &top, &["cat-file", "-s", &object], timeout, PROBE_CAP)
        .await
        .ok()
        .filter(|out| out.ok)
        .and_then(|out| out.stdout.trim().parse::<usize>().ok());
    let Some(size) = size else {
        // Deleted on one side, or a submodule: git kept no file to show.
        return Ok(Vec::new());
    };
    if size > MAX_CONFLICT_FILE_BYTES {
        return Err("the file is over 1 MB".into());
    }
    let blob = run(
        &git,
        &top,
        &["cat-file", "blob", &object],
        timeout,
        MAX_CONFLICT_FILE_BYTES,
    )
    .await
    .map_err(|err| format!("{err:#}"))?;
    if !blob.ok || blob.stdout_truncated {
        return Err("git could not read the file".into());
    }
    if blob.stdout.contains('\0') {
        return Ok(Vec::new());
    }
    conflict_blocks(&blob.stdout, head_oid, base_oid)
        .ok_or_else(|| "the file's conflict markers cannot be told apart from its own lines".into())
}

/// The conflict blocks of a file git merged `head_oid` and `base_oid` into, as `merge` style
/// writes them: a line of 7 or more `<` and `head_oid` (a `:path` after it when git renamed the
/// file), this branch's lines, a line of as many `=`, the base's lines, a line of as many `>`
/// and `base_oid`. `None` when any other marker-like line does not fit that: a block written by
/// someone else (a file that quotes markers, a merge driver's own format). An `=` line other than
/// a block's one separator is the file's own (a heading's underline), inside a block or out.
fn conflict_blocks(
    text: &str,
    head_oid: &str,
    base_oid: &str,
) -> Option<Vec<protocol::ws::ConflictHunk>> {
    let opening = |line: &str| -> Option<usize> {
        let width = line.bytes().take_while(|byte| *byte == b'<').count();
        let label = line[width..].strip_prefix(' ')?;
        (width >= 7 && (label == head_oid || label.strip_prefix(head_oid)?.starts_with(':')))
            .then_some(width)
    };
    let looks_like_marker = |line: &str| {
        ["<<<<<<<", "=======", ">>>>>>>", "|||||||"]
            .iter()
            .any(|marker| line.starts_with(marker))
    };
    let mut hunks = Vec::new();
    let mut lines = text.split_inclusive('\n');
    while let Some(line) = lines.next() {
        let line_text = line.trim_end_matches(['\n', '\r']);
        let Some(width) = opening(line_text) else {
            // An `=` line opens nothing: outside a block it is a heading's underline.
            if !line_text.starts_with('=') && looks_like_marker(line_text) {
                return None;
            }
            continue;
        };
        let separator = "=".repeat(width);
        let closing = ">".repeat(width);
        let (mut ours, mut theirs) = (String::new(), String::new());
        let mut in_theirs = false;
        let mut closed = false;
        for line in lines.by_ref() {
            let line_text = line.trim_end_matches(['\n', '\r']);
            if !in_theirs && line_text == separator {
                in_theirs = true;
            } else if in_theirs
                && line_text
                    .strip_prefix(closing.as_str())
                    .and_then(|rest| rest.strip_prefix(' '))
                    .is_some_and(|label| {
                        label == base_oid
                            || label
                                .strip_prefix(base_oid)
                                .is_some_and(|rest| rest.starts_with(':'))
                    })
            {
                closed = true;
                break;
            } else if line_text == separator
                || (!line_text.starts_with('=') && looks_like_marker(line_text))
            {
                // A second separator, or another marker: not a block git wrote. Any other `=`
                // line is the file's own (a heading's underline).
                return None;
            } else if in_theirs {
                theirs.push_str(line);
            } else {
                ours.push_str(line);
            }
        }
        if !closed {
            return None;
        }
        hunks.push(protocol::ws::ConflictHunk { ours, theirs });
    }
    Some(hunks)
}

/// The URL `remote` pushes to (`push`) or fetches from. A name holding a `:` is itself the URL:
/// git refuses one in a remote's name, and `gh pr checkout` of a fork's PR sets the fork's URL
/// as the branch's remote.
async fn remote_url(
    git: &Path,
    cwd: &str,
    remote: &str,
    push: bool,
    timeout: Duration,
) -> Option<String> {
    if remote.contains(':') {
        return Some(remote.to_string());
    }
    let mut args = vec!["remote", "get-url"];
    if push {
        args.push("--push");
    }
    args.extend(["--", remote]);
    run(git, cwd, &args, timeout, PROBE_CAP)
        .await
        .ok()
        .filter(|out| out.ok && !out.stdout_truncated)
        .map(|out| out.stdout.trim().to_string())
}

/// The longest a commit's staging or the commit itself may take: a repository's hooks
/// (a formatter, a test run) work inside it.
const COMMIT_TIMEOUT: Duration = Duration::from_secs(120);

/// What [`commit`] did.
#[derive(Debug, PartialEq, Eq)]
pub enum CommitOutcome {
    /// Committed as `sha`, changing `files` files, with `message` as the commit has it (a
    /// `commit-msg` hook may have rewritten the one asked for).
    Committed {
        sha: String,
        files: u64,
        message: String,
    },
    /// Nothing committed: a [`protocol::ws::git_refusal`] code and, for some, git's words.
    Refused {
        code: &'static str,
        detail: Option<String>,
    },
    /// It may have committed, and git could not say: never tried again.
    Unknown(String),
}

fn refused(code: &'static str, detail: Option<String>) -> CommitOutcome {
    CommitOutcome::Refused { code, detail }
}

/// The first line git, or a hook, said: its error, else what it printed.
pub(crate) fn first_words(out: &Output) -> Option<String> {
    [&out.stderr, &out.stdout]
        .into_iter()
        .flat_map(|text| text.lines())
        .map(str::trim)
        .find(|line| !line.is_empty())
        .map(|line| line.chars().take(300).collect())
}

/// Commit every change at `cwd`, tracked and untracked, with `message`, on the branch
/// checked out. Refused without staging anything on a detached head or while a merge has
/// unresolved files (`git add` would mark them resolved), and when nothing changed. The
/// repository's hooks and signing run as for the person's own `git commit`; staging and
/// the commit each have [`COMMIT_TIMEOUT`], the probes `timeout`.
pub async fn commit(
    cwd: &str,
    configured_bin: Option<&str>,
    message: &str,
    timeout: Duration,
    environment: &std::collections::HashMap<std::ffi::OsString, std::ffi::OsString>,
) -> CommitOutcome {
    use protocol::ws::git_refusal as code;
    if cwd.is_empty() || !Path::new(cwd).is_dir() {
        return refused(
            code::NOT_A_REPOSITORY,
            Some(format!("{cwd:?} is not readable")),
        );
    }
    let Some(git) = git_bin(configured_bin) else {
        return refused(
            code::GIT_FAILED,
            Some("git is not installed at a known location".into()),
        );
    };
    let failed = |err: anyhow::Error| refused(code::GIT_FAILED, Some(format!("{err:#}")));
    let inside = match run(
        &git,
        cwd,
        &["rev-parse", "--is-inside-work-tree"],
        timeout,
        PROBE_CAP,
    )
    .await
    {
        Ok(out) => out,
        Err(err) => return failed(err),
    };
    if !inside.ok || inside.stdout.trim() != "true" {
        return refused(code::NOT_A_REPOSITORY, None);
    }
    if branch(cwd, configured_bin, timeout).await.is_none() {
        return refused(code::DETACHED, None);
    }
    // One byte of output is the proof; nothing more is read.
    match run(
        &git,
        cwd,
        &["ls-files", "--unmerged", "-z", "--", ":/"],
        timeout,
        0,
    )
    .await
    {
        Ok(out) if out.stdout_truncated => return refused(code::UNMERGED, None),
        Ok(out) if out.ok => {}
        Ok(out) => return refused(code::GIT_FAILED, first_words(&out)),
        Err(err) => return failed(err),
    }
    match run_write(
        &git,
        cwd,
        &[
            "-c",
            "core.fsmonitor=false",
            "add",
            "-A",
            "--",
            ":/",
            CLAUDE_WORKTREES,
        ],
        COMMIT_TIMEOUT,
        environment,
    )
    .await
    {
        Ok(out) if out.ok => {}
        Ok(out) => return refused(code::GIT_FAILED, first_words(&out)),
        Err(_) => return refused(code::TIMEOUT, Some("add".into())),
    }
    match run(
        &git,
        cwd,
        &[
            "diff",
            "--cached",
            "--no-relative",
            "--ignore-submodules=none",
            "--name-only",
            "-z",
        ],
        timeout,
        0,
    )
    .await
    {
        Ok(out) if out.stdout_truncated => {}
        Ok(out) if out.ok => return refused(code::NOTHING_TO_COMMIT, None),
        Ok(out) => return refused(code::GIT_FAILED, first_words(&out)),
        Err(err) => return failed(err),
    }
    match run_write(
        &git,
        cwd,
        &["commit", "-q", "-m", message],
        COMMIT_TIMEOUT,
        environment,
    )
    .await
    {
        Ok(out) if out.ok => {}
        Ok(out) => return refused(code::GIT_FAILED, first_words(&out)),
        // Killed at the deadline, a commit may have written its ref already.
        Err(err) => return CommitOutcome::Unknown(format!("{err:#}")),
    }
    let unnamed = || CommitOutcome::Unknown("committed, but git did not name the commit".into());
    let named = match run(
        &git,
        cwd,
        // A person's `log.showSignature` would print the signature's check before the sha.
        &[
            "log",
            "-1",
            "--no-show-signature",
            "--format=%H%x00%B",
            "HEAD",
        ],
        timeout,
        LISTING_CAP,
    )
    .await
    {
        Ok(out) if out.ok && !out.stdout_truncated => out.stdout,
        _ => return unnamed(),
    };
    let Some((sha, message)) = named.split_once('\0') else {
        return unnamed();
    };
    let (sha, message) = (sha.to_string(), message.trim_end().to_string());
    // A count, not a listing: a commit of many thousand files is one line.
    let counted = run(
        &git,
        cwd,
        &[
            "diff-tree",
            "--root",
            "--diff-merges=first-parent",
            "--no-commit-id",
            "-r",
            "--shortstat",
            &sha,
        ],
        timeout,
        PROBE_CAP,
    )
    .await;
    match counted {
        Ok(out) if out.ok => CommitOutcome::Committed {
            files: out
                .stdout
                .split_whitespace()
                .next()
                .and_then(|count| count.parse().ok())
                .unwrap_or(0),
            sha,
            message,
        },
        _ => CommitOutcome::Unknown(format!("committed {sha}, but git did not count its files")),
    }
}

/// The branch header, tracked changes, unresolved entries, and untracked files from the
/// repository root (excluding Claude Code's worktrees), with no fsmonitor or rename detection.
const STATUS_ALL_ARGS: &[&str] = &[
    "-c",
    "core.fsmonitor=false",
    "status",
    "--porcelain=v2",
    "--branch",
    "--no-ahead-behind",
    "--no-renames",
    "-z",
    "--untracked-files=all",
    "--",
    ":/",
    CLAUDE_WORKTREES,
];

/// Fallback untracked listing when `STATUS_ALL_ARGS` exceeded `LISTING_CAP` or emitted
/// stderr warnings: returns `(names, truncated, stderr_non_empty)`.
async fn untracked_from_ls_files(
    git: &Path,
    cwd: &str,
    timeout: Duration,
) -> Option<(Vec<String>, bool, bool)> {
    let out = run(git, cwd, UNTRACKED_ARGS, timeout, LISTING_CAP)
        .await
        .ok()?;
    if !out.ok {
        return None;
    }
    let mut names: Vec<String> = out.stdout.split('\0').map(String::from).collect();
    // The last name is whole only when the listing ended with its NUL: a cut one is dropped.
    names.pop();
    Some((names, out.stdout_truncated, !out.stderr.trim().is_empty()))
}

/// What `git status --porcelain=v2 --branch` says of `HEAD`.
#[derive(Debug, Default, PartialEq, Eq)]
struct StatusHead {
    /// Absent before the first commit.
    oid: Option<String>,
    /// Absent on a detached head.
    branch: Option<String>,
    unmerged: bool,
}

/// Full parsed output of `git status --porcelain=v2 --branch -z --untracked-files=all`.
#[derive(Debug, Default)]
struct StatusFull {
    head: StatusHead,
    /// At least one tracked entry (`1 `, `2 `, or `u `) was emitted.
    has_tracked: bool,
    /// Complete NUL-terminated untracked file paths (`? <path>`).
    untracked: Vec<String>,
}

/// `# branch.*` headers, then one entry per changed file; an unresolved one starts `u `,
/// and a rename's (`2 `) is followed by its original path. Read from as much as fit in
/// [`LISTING_CAP`]: an unresolved entry past it is not seen.
#[cfg(test)]
fn parse_status(listing: &str) -> StatusHead {
    parse_status_full(listing, false).head
}

/// Parse `git status --porcelain=v2 --branch -z --untracked-files=all`. When `truncated`,
/// any trailing entry lacking its terminating NUL is dropped so a cut path is never returned.
fn parse_status_full(listing: &str, truncated: bool) -> StatusFull {
    let mut head = StatusHead::default();
    let mut has_tracked = false;
    let mut untracked = Vec::new();
    let complete = if truncated {
        listing.rsplit_once('\0').map_or("", |(prefix, _)| prefix)
    } else {
        listing
    };
    let mut entries = complete.split('\0');
    while let Some(entry) = entries.next() {
        if let Some(oid) = entry.strip_prefix("# branch.oid ") {
            head.oid = (oid != "(initial)").then(|| oid.to_string());
        } else if let Some(branch) = entry.strip_prefix("# branch.head ") {
            head.branch = (branch != "(detached)").then(|| branch.to_string());
        } else if entry.starts_with("u ") {
            head.unmerged = true;
            has_tracked = true;
        } else if entry.starts_with("2 ") {
            has_tracked = true;
            // Skip the original path token so a path starting with `? ` or `u ` is not misread.
            entries.next();
        } else if entry.starts_with("1 ") {
            has_tracked = true;
        } else if let Some(path) = entry.strip_prefix("? ") {
            if !path.is_empty() {
                untracked.push(path.to_string());
            }
        }
    }
    StatusFull {
        head,
        has_tracked,
        untracked,
    }
}

/// What the remotes say of `HEAD`.
#[derive(Debug, Default)]
struct Remotes {
    /// The default branch, as `refs/remotes/<remote>/HEAD` names it, of the remote named
    /// `upstream` (a fork's parent, as `gh repo fork` names it), else of the upstream's
    /// remote, else of `origin`, else of the only remote that has one.
    base: Option<protocol::ws::RunGitBase>,
    /// `HEAD` is the branch of the same name on the push remote git names for it
    /// (`%(push:remotename)`: its `pushRemote`, `remote.pushDefault`, or the upstream's),
    /// else on `origin`.
    pushed: bool,
    /// Resolved push remote name (`%(push:remotename)` else `"origin"`); `None` when
    /// `for-each-ref` failed or was truncated.
    push_remote: Option<String>,
}

/// Read only `refs/remotes/*/HEAD` symrefs so `collect` with `from_base` can resolve the
/// base branch without reading the local branch whenever there are 0, 1, or `upstream` remotes.
async fn remote_heads_only(
    git: &Path,
    cwd: &str,
    timeout: Duration,
) -> Option<Vec<protocol::ws::RunGitBase>> {
    let out = run(
        git,
        cwd,
        &[
            "for-each-ref",
            "--format=%(refname)%00%(symref)",
            "refs/remotes/*/HEAD",
        ],
        timeout,
        LISTING_CAP,
    )
    .await
    .ok()
    .filter(|out| out.ok && !out.stdout_truncated)?;
    let mut heads = Vec::new();
    for line in out.stdout.lines() {
        let Some((refname, target)) = line.split_once('\0') else {
            continue;
        };
        let Some((remote, name)) = refname
            .strip_prefix("refs/remotes/")
            .and_then(|rest| rest.split_once('/'))
        else {
            continue;
        };
        if name == "HEAD" {
            if let Some(default) = target
                .strip_prefix("refs/remotes/")
                .and_then(|rest| rest.strip_prefix(remote))
                .and_then(|rest| rest.strip_prefix('/'))
            {
                heads.push(protocol::ws::RunGitBase {
                    name: default.to_string(),
                    remote: remote.to_string(),
                    reference: target.to_string(),
                });
            }
        }
    }
    Some(heads)
}

/// [`Remotes`] from one `for-each-ref`. A remote whose name holds a `/` is not seen.
async fn remotes(
    git: &Path,
    cwd: &str,
    branch: Option<&str>,
    head_oid: Option<&str>,
    timeout: Duration,
) -> Remotes {
    let local = branch.map(|name| format!("refs/heads/{name}"));
    let tracking = branch.map(|name| format!("refs/remotes/*/{name}"));
    let mut args = vec![
        "for-each-ref",
        "--format=%(refname)%00%(symref)%00%(upstream:remotename)%00%(objectname)%00%(push:remotename)",
        "refs/remotes/*/HEAD",
    ];
    args.extend(local.as_deref());
    args.extend(tracking.as_deref());
    let Some(out) = run(git, cwd, &args, timeout, LISTING_CAP)
        .await
        .ok()
        .filter(|out| out.ok && !out.stdout_truncated)
    else {
        return Remotes::default();
    };
    let mut upstream_remote = None;
    let mut push_remote = None;
    let mut heads = Vec::new();
    let mut pushed_to = Vec::new();
    for line in out.stdout.lines() {
        let mut fields = line.split('\0');
        let (Some(refname), Some(target), Some(remote), Some(oid), Some(push)) = (
            fields.next(),
            fields.next(),
            fields.next(),
            fields.next(),
            fields.next(),
        ) else {
            continue;
        };
        if Some(refname) == local.as_deref() {
            upstream_remote = Some(remote.to_string()).filter(|remote| !remote.is_empty());
            push_remote = Some(push.to_string()).filter(|remote| !remote.is_empty());
            continue;
        }
        let Some((remote, name)) = refname
            .strip_prefix("refs/remotes/")
            .and_then(|rest| rest.split_once('/'))
        else {
            continue;
        };
        if name == "HEAD" {
            if let Some(default) = target
                .strip_prefix("refs/remotes/")
                .and_then(|rest| rest.strip_prefix(remote))
                .and_then(|rest| rest.strip_prefix('/'))
            {
                heads.push(protocol::ws::RunGitBase {
                    name: default.to_string(),
                    remote: remote.to_string(),
                    reference: target.to_string(),
                });
            }
        } else if Some(name) == branch {
            pushed_to.push((remote.to_string(), oid.to_string()));
        }
    }
    let push_remote = push_remote.unwrap_or_else(|| "origin".to_string());
    let pushed = pushed_to
        .iter()
        .any(|(remote, oid)| remote == &push_remote && Some(oid.as_str()) == head_oid);
    let named = |remote: &str| heads.iter().position(|head| head.remote == remote);
    let base = named("upstream")
        .or_else(|| upstream_remote.as_deref().and_then(named))
        .or_else(|| named("origin"))
        .or_else(|| (heads.len() == 1).then_some(0))
        .map(|at| heads.swap_remove(at));
    Remotes {
        base,
        pushed,
        push_remote: Some(push_remote),
    }
}

/// Bytes read from untracked files, all of them together, to count their lines.
const UNTRACKED_READ_BUDGET: u64 = 4 * 1024 * 1024;

/// Git's own test for a binary file: a NUL in its first 8000 bytes.
const BINARY_PROBE: u64 = 8000;

/// Claude Code's own worktrees (`claude --worktree`), which it makes in `.claude/worktrees/<name>` inside the
/// repository and ignores nowhere: never the main checkout's changes, so never listed (in its changes or its diff)
/// or committed there.
const CLAUDE_WORKTREES: &str = ":(exclude,top).claude/worktrees/";

/// The untracked files, from the repository's top, with no configured program run.
const UNTRACKED_ARGS: &[&str] = &[
    "-c",
    "core.fsmonitor=false",
    "ls-files",
    "-z",
    "--others",
    "--exclude-standard",
    "--full-name",
    "--",
    ":/",
    CLAUDE_WORKTREES,
];

/// The tracked files at `cwd` against `against` (`HEAD`, a merge-base, or `None` before
/// the first commit), from the repository's top, via `--raw --numstat`.
async fn tracked_files_numstat(
    git: &Path,
    cwd: &str,
    against: Option<&str>,
    timeout: Duration,
) -> Option<Vec<protocol::ws::DiffFile>> {
    let mut args = diff_args(None);
    args.extend(["--no-relative", "-z", "--raw", "--numstat"]);
    args.extend(against);
    let tracked = run(git, cwd, &args, timeout, LISTING_CAP).await.ok()?;
    if !tracked.ok || tracked.stdout_truncated {
        return None;
    }
    Some(parse_raw_numstat(&tracked.stdout))
}

/// The count of tracked changed files and their total `(added, removed)` lines at `cwd`
/// against `against`, without materializing a `DiffFile` per path.
async fn tracked_diff_totals(
    git: &Path,
    cwd: &str,
    against: Option<&str>,
    timeout: Duration,
) -> Option<(u64, u64, u64)> {
    let mut args = diff_args(None);
    args.extend(["--no-relative", "-z", "--raw", "--numstat"]);
    args.extend(against);
    let tracked = run(git, cwd, &args, timeout, LISTING_CAP).await.ok()?;
    if !tracked.ok || tracked.stdout_truncated {
        return None;
    }
    Some(parse_raw_numstat_totals(&tracked.stdout))
}

/// `git diff -z --raw --numstat`: every file's raw entry (`:modes shas status`, then its
/// path, or a rename's or copy's two), then every file's counts (`added\tremoved\tpath`, or
/// for two paths an empty third column followed by both). A binary file counts `-`.
fn parse_raw_numstat(listing: &str) -> Vec<protocol::ws::DiffFile> {
    use protocol::ws::{DiffFile, DiffFileStatus};
    let tokens: Vec<&str> = listing.split('\0').collect();
    let mut entries = Vec::new();
    let mut at = 0;
    while let Some(header) = tokens.get(at).filter(|token| token.starts_with(':')) {
        let letter = header
            .rsplit(' ')
            .next()
            .and_then(|code| code.chars().next());
        let status = match letter {
            Some('A') => DiffFileStatus::Added,
            Some('D') => DiffFileStatus::Deleted,
            Some('R') => DiffFileStatus::Renamed,
            Some('C') => DiffFileStatus::Copied,
            Some('T') => DiffFileStatus::TypeChanged,
            _ => DiffFileStatus::Modified,
        };
        let paths = if matches!(letter, Some('R' | 'C')) {
            2
        } else {
            1
        };
        let named: Vec<&str> = tokens.iter().skip(at + 1).take(paths).copied().collect();
        if named.len() < paths {
            break;
        }
        at += 1 + paths;
        let (old_path, path) = match named.as_slice() {
            [old, new] => (Some(old.to_string()), new.to_string()),
            [path] => (None, path.to_string()),
            _ => break,
        };
        entries.push((path, old_path, status));
    }
    let mut counts = std::collections::HashMap::new();
    while let Some(token) = tokens.get(at) {
        let mut columns = token.splitn(3, '\t');
        let (Some(added), Some(removed), Some(path)) =
            (columns.next(), columns.next(), columns.next())
        else {
            at += 1;
            continue;
        };
        let path = if path.is_empty() {
            at += 2;
            tokens.get(at).copied().unwrap_or_default()
        } else {
            path
        };
        at += 1;
        counts.insert(
            path,
            (
                added.parse::<u64>().ok(),
                removed.parse::<u64>().ok(),
                added == "-",
            ),
        );
    }
    entries
        .into_iter()
        .map(|(path, old_path, status)| {
            let (added, removed, binary) = counts
                .get(path.as_str())
                .copied()
                .unwrap_or((None, None, false));
            DiffFile {
                path,
                old_path,
                status,
                added,
                removed,
                binary,
            }
        })
        .collect()
}

/// Aggregate `(files, added, removed)` from `git diff -z --raw --numstat` without
/// allocating per-file strings. Matches [`parse_raw_numstat`] identically.
fn parse_raw_numstat_totals(listing: &str) -> (u64, u64, u64) {
    let tokens: Vec<&str> = listing.split('\0').collect();
    let mut paths_list: Vec<&str> = Vec::new();
    let mut at = 0;
    while let Some(header) = tokens.get(at).filter(|token| token.starts_with(':')) {
        let letter = header
            .rsplit(' ')
            .next()
            .and_then(|code| code.chars().next());
        let paths = if matches!(letter, Some('R' | 'C')) {
            2
        } else {
            1
        };
        if at + paths >= tokens.len() {
            break;
        }
        let path = tokens[at + paths];
        at += 1 + paths;
        paths_list.push(path);
    }
    let mut counts: std::collections::HashMap<&str, (u64, u64)> =
        std::collections::HashMap::with_capacity(paths_list.len());
    while let Some(token) = tokens.get(at) {
        let mut columns = token.splitn(3, '\t');
        let (Some(added), Some(removed), Some(path)) =
            (columns.next(), columns.next(), columns.next())
        else {
            at += 1;
            continue;
        };
        let path = if path.is_empty() {
            at += 2;
            tokens.get(at).copied().unwrap_or_default()
        } else {
            path
        };
        at += 1;
        counts.insert(
            path,
            (
                added.parse::<u64>().unwrap_or(0),
                removed.parse::<u64>().unwrap_or(0),
            ),
        );
    }
    let mut total_added = 0u64;
    let mut total_removed = 0u64;
    for path in &paths_list {
        if let Some((added, removed)) = counts.get(path) {
            total_added += added;
            total_removed += removed;
        }
    }
    (paths_list.len() as u64, total_added, total_removed)
}

/// Derive `Vec<DiffFile>` directly from a single `git diff -z --raw -p` output (split at
/// `\0\0`), avoiding a second diff pass.
///
/// Returns `None` on any edge case where patch lines alone cannot unambiguously match
/// `--raw --numstat` (typechanges, submodules, unmerged/combined diffs, mode-only changes,
/// empty files, 100% renames/copies without hunks, or mismatched sections), causing the
/// caller to fall back cleanly to `--raw --numstat`.
fn parse_raw_and_patch(raw: &str, patch: &str) -> Option<Vec<protocol::ws::DiffFile>> {
    use protocol::ws::{DiffFile, DiffFileStatus};
    let tokens: Vec<&str> = raw.split('\0').collect();
    let mut entries = Vec::new();
    let mut at = 0;
    while let Some(header) = tokens.get(at).filter(|token| token.starts_with(':')) {
        if header.starts_with("::") {
            return None;
        }
        let mut parts = header[1..].split(' ');
        let (Some(old_mode), Some(new_mode), Some(_old_sha), Some(_new_sha), Some(code), None) = (
            parts.next(),
            parts.next(),
            parts.next(),
            parts.next(),
            parts.next(),
            parts.next(),
        ) else {
            return None;
        };
        if old_mode == "160000" || new_mode == "160000" {
            return None;
        }
        let letter = code.chars().next()?;
        let (status, paths) = match letter {
            'A' => (DiffFileStatus::Added, 1),
            'D' => (DiffFileStatus::Deleted, 1),
            'M' => (DiffFileStatus::Modified, 1),
            'R' => (DiffFileStatus::Renamed, 2),
            'C' => (DiffFileStatus::Copied, 2),
            _ => return None,
        };
        if at + paths >= tokens.len() {
            return None;
        }
        let (old_path, path) = if paths == 2 {
            (Some(tokens[at + 1].to_string()), tokens[at + 2].to_string())
        } else {
            (None, tokens[at + 1].to_string())
        };
        at += 1 + paths;
        entries.push((path, old_path, status));
    }
    if at != tokens.len() || entries.is_empty() {
        return None;
    }

    let mut counts: Vec<(u64, u64, bool)> = Vec::with_capacity(entries.len());
    let mut in_section = false;
    let mut in_hunk = false;
    let mut saw_hunk = false;
    let mut saw_binary = false;
    let mut added = 0u64;
    let mut removed = 0u64;

    for line in patch.lines() {
        if line.starts_with("diff --git ") {
            if in_section {
                if !saw_hunk && !saw_binary {
                    return None;
                }
                counts.push((added, removed, saw_binary));
            }
            in_section = true;
            in_hunk = false;
            saw_hunk = false;
            saw_binary = false;
            added = 0;
            removed = 0;
            continue;
        }
        if !in_section {
            return None;
        }
        if !in_hunk {
            if line.starts_with("@@ ") {
                if saw_binary {
                    return None;
                }
                in_hunk = true;
                saw_hunk = true;
            } else if line.starts_with("Binary files ") || line == "GIT binary patch" {
                saw_binary = true;
            } else if line.starts_with("diff --") {
                return None;
            }
        } else if line.starts_with("@@ ") {
            // Next hunk in the same file.
        } else if line.starts_with('+') {
            added += 1;
        } else if line.starts_with('-') {
            removed += 1;
        } else if line.starts_with(' ') || line.starts_with('\\') || line.is_empty() {
            // Context line, no-newline marker, or blank context under diff.suppressBlankEmpty.
        } else {
            return None;
        }
    }
    if in_section {
        if !saw_hunk && !saw_binary {
            return None;
        }
        counts.push((added, removed, saw_binary));
    }
    if counts.len() != entries.len() {
        return None;
    }

    Some(
        entries
            .into_iter()
            .zip(counts)
            .map(|((path, old_path, status), (added, removed, binary))| {
                if binary {
                    DiffFile {
                        path,
                        old_path,
                        status,
                        added: None,
                        removed: None,
                        binary: true,
                    }
                } else {
                    DiffFile {
                        path,
                        old_path,
                        status,
                        added: Some(added),
                        removed: Some(removed),
                        binary: false,
                    }
                }
            })
            .collect(),
    )
}

/// Stream one untracked file through a fixed stack buffer to preserve exact [`BINARY_PROBE`]
/// and [`UNTRACKED_READ_BUDGET`] semantics without buffering whole files on the heap.
///
/// Returns `None` for a regular file left uncounted, else `(lines, binary)`.
fn count_untracked_file(
    path: &Path,
    buf: &mut [u8; 8192],
    budget: &mut u64,
) -> Option<(Option<u64>, bool)> {
    use std::io::Read;
    if *budget == 0 {
        return None;
    }
    let meta = std::fs::symlink_metadata(path).ok()?;
    if !meta.is_file() {
        return Some((None, false));
    }
    if meta.len() > *budget {
        return None;
    }
    let mut file = std::fs::File::open(path).ok()?;
    let probe_limit = BINARY_PROBE.min(*budget) as usize;
    let mut probed = 0usize;
    while probed < probe_limit {
        match file.read(&mut buf[probed..probe_limit]) {
            Ok(0) => break,
            Ok(n) => probed += n,
            Err(err) if err.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => return None,
        }
    }
    *budget -= probed as u64;
    if buf[..probed].contains(&0) {
        return Some((None, true));
    }
    let mut breaks = buf[..probed].iter().filter(|byte| **byte == b'\n').count() as u64;
    let mut last_byte = buf[..probed].last().copied();
    if probed == probe_limit {
        let mut rest_limit = *budget + 1;
        let mut rest = 0u64;
        while rest_limit > 0 {
            let chunk = (rest_limit as usize).min(buf.len());
            let n = match file.read(&mut buf[..chunk]) {
                Ok(0) => break,
                Ok(n) => n,
                Err(err) if err.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(_) => return None,
            };
            rest += n as u64;
            rest_limit -= n as u64;
            if rest > *budget {
                *budget = 0;
                return None;
            }
            breaks += buf[..n].iter().filter(|byte| **byte == b'\n').count() as u64;
            last_byte = Some(buf[n - 1]);
        }
        *budget -= rest;
    }
    let unended = u64::from(last_byte.is_some_and(|byte| byte != b'\n'));
    Some((Some(breaks + unended), false))
}

/// The untracked files under `top`, each with its lines: every line is added, and whether a
/// regular file was left uncounted. Only a regular file is read, never followed through a
/// symlink; a symlink, socket or pipe has no lines. A file with a NUL in its first
/// [`BINARY_PROBE`] bytes is binary, git's own content test; a `.gitattributes` `-diff` or
/// `binary` is not read for an untracked file.
/// Every byte read counts against [`UNTRACKED_READ_BUDGET`]: a file larger than what is left
/// of it is not opened, and it and a file that cannot be read have no count; later files
/// still may.
fn count_untracked_slice(top: &Path, names: &[String]) -> (Vec<protocol::ws::DiffFile>, bool) {
    let mut budget = UNTRACKED_READ_BUDGET;
    let mut buf = [0u8; 8192];
    let mut full = PathBuf::new();
    let mut uncounted = false;
    let mut files = Vec::with_capacity(names.len());
    for path in names {
        full.clear();
        full.push(top);
        full.push(path);
        let (added, binary) =
            count_untracked_file(&full, &mut buf, &mut budget).unwrap_or_else(|| {
                uncounted = true;
                (None, false)
            });
        files.push(protocol::ws::DiffFile {
            path: path.clone(),
            old_path: None,
            status: protocol::ws::DiffFileStatus::Untracked,
            added,
            removed: added.map(|_| 0),
            binary,
        });
    }
    (files, uncounted)
}

/// Count `(file_count, added_lines, uncounted)` across untracked files without allocating
/// a [`protocol::ws::DiffFile`] per path.
fn count_untracked_totals(top: &Path, names: &[String]) -> (u64, u64, bool) {
    let mut budget = UNTRACKED_READ_BUDGET;
    let mut buf = [0u8; 8192];
    let mut full = PathBuf::new();
    let mut added_total = 0u64;
    let mut uncounted = false;
    for path in names {
        full.clear();
        full.push(top);
        full.push(path);
        match count_untracked_file(&full, &mut buf, &mut budget) {
            Some((Some(lines), _)) => added_total += lines,
            Some((None, _)) => {}
            None => uncounted = true,
        }
    }
    (names.len() as u64, added_total, uncounted)
}

/// Ceiling for a listing of worktrees or branch names.
const LISTING_CAP: usize = 1024 * 1024;

/// One worktree, as `git worktree list --porcelain` names it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WorktreeEntry {
    pub path: String,
    /// Absent on a detached head.
    pub branch: Option<String>,
    /// git still lists it, but its folder is gone.
    pub prunable: bool,
    /// git has it locked (`git worktree lock`), with the lock's reason, empty when none was given.
    pub locked: Option<String>,
}

/// The worktrees of the repository `cwd` is in, the main checkout first; `None`
/// outside a repository or when git cannot answer.
pub async fn worktrees(
    cwd: &str,
    configured_bin: Option<&str>,
    timeout: Duration,
) -> Option<Vec<WorktreeEntry>> {
    let git = git_bin(configured_bin)?;
    let out = run(
        &git,
        cwd,
        &["worktree", "list", "--porcelain", "-z"],
        timeout,
        LISTING_CAP,
    )
    .await
    .ok()?;
    (out.ok && !out.stdout_truncated).then(|| parse_worktrees(&out.stdout))
}

/// `git worktree list --porcelain -z`: one NUL per attribute, an empty one
/// between worktrees.
fn parse_worktrees(listing: &str) -> Vec<WorktreeEntry> {
    let mut entries: Vec<WorktreeEntry> = Vec::new();
    for field in listing.split('\0') {
        if let Some(path) = field.strip_prefix("worktree ") {
            entries.push(WorktreeEntry {
                path: path.to_string(),
                branch: None,
                prunable: false,
                locked: None,
            });
        } else if let Some(entry) = entries.last_mut() {
            if let Some(branch) = field.strip_prefix("branch refs/heads/") {
                entry.branch = Some(branch.to_string());
            } else if field == "prunable" || field.starts_with("prunable ") {
                entry.prunable = true;
            } else if field == "locked" {
                entry.locked = Some(String::new());
            } else if let Some(reason) = field.strip_prefix("locked ") {
                entry.locked = Some(reason.to_string());
            }
        }
    }
    entries
}

/// The local branches of the repository `cwd` is in, newest commit first.
pub async fn local_branches(
    cwd: &str,
    configured_bin: Option<&str>,
    timeout: Duration,
) -> Option<Vec<String>> {
    let git = git_bin(configured_bin)?;
    let out = run(
        &git,
        cwd,
        &[
            "for-each-ref",
            "--sort=-committerdate",
            "--format=%(refname)",
            "refs/heads/",
        ],
        timeout,
        LISTING_CAP,
    )
    .await
    .ok()?;
    (out.ok && !out.stdout_truncated).then(|| {
        out.stdout
            .lines()
            .filter_map(|line| line.strip_prefix("refs/heads/"))
            .map(str::to_string)
            .collect()
    })
}

/// The switches Archive reads a worktree's changes with, and removes it with: untracked files
/// counted whatever `status.showUntrackedFiles` says (a person's `no` would otherwise let git
/// remove them unseen), and no fsmonitor program run.
const ARCHIVE_STATUS: [&str; 4] = [
    "-c",
    "status.showUntrackedFiles=normal",
    "-c",
    "core.fsmonitor=false",
];

/// Whether the worktree at `top` has uncommitted or untracked changes, for Archive: `Err` when
/// git cannot say (it fails, or warns, as for a folder it cannot open), which Archive takes as a
/// refusal, never as clean. A tracked file git is told to
/// assume unchanged or to skip (`update-index`) counts as one: status does not look at it, and an
/// edit there would go with the worktree.
pub async fn archive_dirty(
    top: &str,
    configured_bin: Option<&str>,
    timeout: Duration,
) -> std::result::Result<bool, String> {
    let git = git_bin(configured_bin).ok_or("git is not installed at a known location")?;
    let mut args = ARCHIVE_STATUS.to_vec();
    args.extend(["status", "--porcelain"]);
    let out = run(&git, top, &args, timeout, 1)
        .await
        .map_err(|err| format!("{err:#}"))?;
    match out.code {
        Some(0) if !out.stdout.is_empty() => return Ok(true),
        // A warning (a folder git could not open) means files it could not count.
        Some(0) if !out.stderr.trim().is_empty() => {
            return Err(out
                .stderr
                .lines()
                .next()
                .unwrap_or_default()
                .trim()
                .to_string())
        }
        Some(0) => {}
        // Stopped at the one byte the answer needs: there are changes.
        None if out.stdout_truncated => return Ok(true),
        _ => {
            return Err(out
                .stderr
                .lines()
                .next()
                .unwrap_or("git status failed")
                .to_string())
        }
    }
    // `ls-files -v` tags an assume-unchanged entry in lower case and a skip-worktree one `S`.
    let mut args = ARCHIVE_STATUS.to_vec();
    args.extend(["ls-files", "-v"]);
    let tagged = run(&git, top, &args, timeout, ARCHIVE_LISTING_CAP)
        .await
        .map_err(|err| format!("{err:#}"))?;
    if !tagged.ok || tagged.stdout_truncated {
        return Err("git could not list the worktree's files".into());
    }
    Ok(tagged
        .stdout
        .lines()
        .any(|line| line.starts_with(|tag: char| tag.is_ascii_lowercase() || tag == 'S')))
}

/// The most of a worktree's `ls-files -v` Archive reads (about 700,000 files); past it, it refuses.
const ARCHIVE_LISTING_CAP: usize = 64 * 1024 * 1024;

/// How long removing a worktree may take: its files are deleted.
const WORKTREE_REMOVE_TIMEOUT: Duration = Duration::from_secs(60);

/// The linked worktree `worktree` removed, from the main checkout `main`, never forced: git
/// itself refuses one with uncommitted or untracked changes ([`ARCHIVE_STATUS`]); files it
/// ignores go with it. `Err` is git's line.
pub async fn remove_worktree(
    main: &str,
    configured_bin: Option<&str>,
    worktree: &str,
) -> std::result::Result<(), String> {
    let git = git_bin(configured_bin).ok_or("git is not installed at a known location")?;
    let mut args = ARCHIVE_STATUS.to_vec();
    args.extend(["worktree", "remove", worktree]);
    git_line(&git, main, &args, WORKTREE_REMOVE_TIMEOUT).await
}

/// The pid of the claude whose own lock `reason` is on the worktree `worktree`: Claude Code locks a
/// `--worktree` it makes with "claude session <name> (pid N)", or "(pid N start <time>)" where `ps`
/// gave its start, `<name>` the worktree's folder name with a `/` in it written `+`, and leaves the
/// lock when its claude is stopped. `None` for any other lock.
pub fn claude_lock_pid(reason: &str, worktree: &str) -> Option<i32> {
    let folder = Path::new(worktree).file_name()?.to_str()?;
    let (name, rest) = reason
        .strip_prefix("claude session ")?
        .split_once(" (pid ")?;
    if name.replace('/', "+") != folder {
        return None;
    }
    let inner = rest.strip_suffix(')')?;
    let pid = match inner.split_once(' ') {
        Some((pid, start))
            if start
                .strip_prefix("start ")
                .is_some_and(|time| !time.is_empty()) =>
        {
            pid
        }
        Some(_) => return None,
        None => inner,
    };
    if pid.is_empty() || !pid.bytes().all(|byte| byte.is_ascii_digit()) {
        return None;
    }
    pid.parse().ok().filter(|pid| *pid > 0)
}

/// Whether the process `pid` is alive: there, whether or not it is ours to signal.
pub fn pid_alive(pid: i32) -> bool {
    let signalled = unsafe { libc::kill(pid, 0) };
    signalled == 0 || std::io::Error::last_os_error().raw_os_error() == Some(libc::EPERM)
}

/// The linked worktree `worktree` unlocked, from the main checkout `main`. `Err` is git's line.
pub async fn unlock_worktree(
    main: &str,
    configured_bin: Option<&str>,
    worktree: &str,
) -> std::result::Result<(), String> {
    let git = git_bin(configured_bin).ok_or("git is not installed at a known location")?;
    git_line(
        &git,
        main,
        &["worktree", "unlock", worktree],
        WORKTREE_REMOVE_TIMEOUT,
    )
    .await
}

/// The local `branch` deleted from `main`, only while its tip is `head_oid`. `Err` is the
/// reason it was kept.
pub async fn delete_branch(
    main: &str,
    configured_bin: Option<&str>,
    branch: &str,
    head_oid: &str,
    timeout: Duration,
) -> std::result::Result<(), String> {
    let git = git_bin(configured_bin).ok_or("git is not installed at a known location")?;
    let tip = commit_oid(&git, main, &format!("refs/heads/{branch}"), timeout).await;
    if tip.as_deref() != Some(head_oid) {
        return Err(format!("{branch} moved"));
    }
    git_line(&git, main, &["branch", "-D", branch], timeout).await
}

/// Whether `oid` is already on `reference` (`merge-base --is-ancestor`); `None` when git
/// cannot say.
pub async fn on_reference(
    cwd: &str,
    configured_bin: Option<&str>,
    oid: &str,
    reference: &str,
    timeout: Duration,
) -> Option<bool> {
    let git = git_bin(configured_bin)?;
    let out = run(
        &git,
        cwd,
        &["merge-base", "--is-ancestor", oid, reference],
        timeout,
        PROBE_CAP,
    )
    .await
    .ok()?;
    match out.code {
        Some(0) => Some(true),
        Some(1) => Some(false),
        _ => None,
    }
}

/// `args` run in `cwd`: `Err` is git's first line when it refuses.
async fn git_line(
    git: &Path,
    cwd: &str,
    args: &[&str],
    timeout: Duration,
) -> std::result::Result<(), String> {
    let out = run(git, cwd, args, timeout, PROBE_CAP)
        .await
        .map_err(|err| format!("{err:#}"))?;
    if out.ok {
        Ok(())
    } else {
        Err(out
            .stderr
            .lines()
            .map(str::trim)
            .find(|line| !line.is_empty())
            .map(|line| line.chars().take(300).collect())
            .unwrap_or_else(|| format!("git {} failed", args.join(" "))))
    }
}

/// Whether the worktree at `cwd` has uncommitted changes, untracked files
/// included. Reading the status never writes the index (`GIT_OPTIONAL_LOCKS=0`)
/// and runs no fsmonitor hook; a status git cannot give reads as clean.
pub async fn dirty(cwd: &str, configured_bin: Option<&str>, timeout: Duration) -> bool {
    let Some(git) = git_bin(configured_bin) else {
        return false;
    };
    // One byte is all the answer needs.
    run(
        &git,
        cwd,
        &[
            "-c",
            "core.fsmonitor=false",
            "status",
            "--porcelain",
            "--no-renames",
        ],
        timeout,
        1,
    )
    .await
    .is_ok_and(|out| out.ok && !out.stdout.is_empty())
}

/// Extra read headroom for `--raw` metadata emitted before `-p` in a combined diff.
const RAW_DIFF_HEADROOM: usize = 128 * 1024;

/// Whether `names` from `UNTRACKED_ARGS` can be formatted directly into the unified diff
/// without running a second `ls-files -- .` (no git C-quoting characters, no leading/trailing
/// whitespace trimmed by `.trim()`, and total newline-delimited bytes within `UNTRACKED_CAP`).
fn untracked_fits_unified_cap(names: &[String]) -> bool {
    let mut bytes = 0usize;
    for name in names {
        if name.is_empty()
            || name.trim() != name
            || !name
                .bytes()
                .all(|byte| (0x20..0x7f).contains(&byte) && byte != b'"' && byte != b'\\')
        {
            return false;
        }
        bytes = bytes.saturating_add(name.len()).saturating_add(1);
        if bytes > UNTRACKED_CAP {
            return false;
        }
    }
    true
}

/// Probe work-tree membership, repo top, cwd prefix, and whether `HEAD` exists in one
/// `rev-parse` call for committed repos, falling back once for unborn or non-git folders.
async fn probe_repo(
    git: &Path,
    cwd: &str,
    timeout: Duration,
) -> Result<Option<(PathBuf, String, bool)>> {
    let probe = run(
        git,
        cwd,
        &[
            "rev-parse",
            "--is-inside-work-tree",
            "--show-toplevel",
            "--show-prefix",
            "HEAD",
        ],
        timeout,
        PROBE_CAP,
    )
    .await?;
    if probe.ok && !probe.stdout_truncated {
        // Do not `.trim()` stdout: at the repository root `--show-prefix` is an empty third line.
        let mut lines = probe
            .stdout
            .split('\n')
            .map(|line| line.trim_end_matches('\r'));
        if lines.next() == Some("true") {
            if let Some(top_str) = lines.next().filter(|top| !top.is_empty()) {
                let prefix = lines.next().unwrap_or_default().to_string();
                let has_head = lines.next().is_some_and(|oid| !oid.is_empty());
                return Ok(Some((PathBuf::from(top_str), prefix, has_head)));
            }
        }
        return Ok(None);
    }

    // Either not a git repository or an unborn repository with no HEAD yet.
    let fallback = run(
        git,
        cwd,
        &[
            "rev-parse",
            "--is-inside-work-tree",
            "--show-toplevel",
            "--show-prefix",
        ],
        timeout,
        PROBE_CAP,
    )
    .await?;
    let mut lines = fallback
        .stdout
        .split('\n')
        .map(|line| line.trim_end_matches('\r'));
    let inside = fallback.ok && !fallback.stdout_truncated && lines.next() == Some("true");
    if !inside {
        return Ok(None);
    }
    let Some(top_str) = lines.next().filter(|top| !top.is_empty()) else {
        return Ok(None);
    };
    let prefix = lines.next().unwrap_or_default().to_string();
    Ok(Some((PathBuf::from(top_str), prefix, false)))
}

async fn collect_inner(
    cwd: &str,
    configured_bin: Option<&str>,
    from_base: bool,
    max_bytes: usize,
    timeout: Duration,
) -> Result<Diff> {
    if cwd.is_empty() || !Path::new(cwd).is_dir() {
        return Ok(note_only(format!(
            "session directory {cwd:?} is not readable"
        )));
    }
    let Some(git) = git_bin(configured_bin) else {
        return Ok(note_only("git is not installed at a known location".into()));
    };

    // Headroom for the untracked-file list and the truncation marker appended
    // below, so the assembled string still lands inside `max_bytes`.
    let diff_cap = max_bytes.saturating_add(1024);
    let combined_cap = diff_cap.saturating_add(RAW_DIFF_HEADROOM);

    let fast_probe = if configured_bin.is_none() {
        let cwd_owned = cwd.to_string();
        tokio::task::spawn_blocking(move || {
            let wt = discover_worktree_fast(&cwd_owned)?;
            let has_head = fast_has_head(&wt);
            Some((wt, has_head))
        })
        .await
        .ok()
        .flatten()
    } else {
        None
    };
    let launch_speculative = !from_base
        && match &fast_probe {
            Some((wt, Some(has_head))) => wt.prefix.is_empty() && *has_head,
            Some((wt, None)) => wt.prefix.is_empty(),
            None => true,
        };
    let (fast_repo, fast_remotes_empty) = match fast_probe {
        Some((wt, Some(has_head))) => (Some((wt.top, wt.prefix, has_head)), wt.remotes_empty),
        _ => (None, false),
    };

    // `--is-inside-work-tree` rather than looking for a `.git` entry: it is
    // correct for worktrees, submodules and a cwd well below the root.
    //
    // The probes are capped tightly: their answers are one word and one line,
    // and an unbounded read of a `rev-parse` would be the same defect in a
    // place nobody would think to look for it. Run independent read-only children
    // in parallel (`GIT_OPTIONAL_LOCKS=0` is set on every child); when `!from_base`,
    // launch the root `HEAD` diff in Wave 1 alongside the probes.
    let mut speculative_args = diff_args(None);
    speculative_args.extend(["--no-relative", "-z", "--raw", "-p", "HEAD"]);
    let (probe, untracked_full, remote_heads, speculative_diff) = tokio::join!(
        async {
            if let Some(resolved) = fast_repo {
                Ok(Some(resolved))
            } else {
                probe_repo(&git, cwd, timeout).await
            }
        },
        run(&git, cwd, UNTRACKED_ARGS, timeout, LISTING_CAP),
        async {
            if from_base {
                if fast_remotes_empty {
                    Some(Some(Vec::new()))
                } else {
                    Some(remote_heads_only(&git, cwd, timeout).await)
                }
            } else {
                None
            }
        },
        async {
            if launch_speculative {
                Some(run(&git, cwd, &speculative_args, timeout, combined_cap).await)
            } else {
                None
            }
        }
    );

    let Some((top, prefix, has_head)) = probe? else {
        return Ok(note_only("not a git repository".into()));
    };

    let untracked_full = untracked_full.ok();
    let (untracked_ok, untracked_truncated, untracked_names, can_reuse_for_unified) =
        match &untracked_full {
            Some(out) if out.ok => {
                let mut names: Vec<String> = out.stdout.split('\0').map(String::from).collect();
                // The last name is whole only when the listing ended with its NUL: a cut one is dropped.
                names.pop();
                let reuse = prefix.is_empty()
                    && !out.stdout_truncated
                    && untracked_fits_unified_cap(&names);
                (true, out.stdout_truncated, names, reuse)
            }
            _ => (false, false, Vec::new(), false),
        };
    let untracked_total_len = untracked_names.len();
    let untracked_names = std::sync::Arc::new(untracked_names);
    let count_task = (untracked_ok && !untracked_names.is_empty()).then(|| {
        let top = top.clone();
        let names = std::sync::Arc::clone(&untracked_names);
        tokio::task::spawn_blocking(move || {
            let limit = names.len().min(protocol::ws::MAX_DIFF_FILES);
            count_untracked_slice(&top, &names[..limit])
        })
    });

    let mut note = None;
    let mut against = has_head.then(|| "HEAD".to_string());
    if from_base && has_head {
        let base = match remote_heads.flatten() {
            Some(mut heads) => {
                if let Some(at) = heads.iter().position(|head| head.remote == "upstream") {
                    Some(heads.swap_remove(at))
                } else if heads.len() == 1 {
                    heads.pop()
                } else if heads.is_empty() {
                    None
                } else {
                    // Multiple non-upstream remotes: the checked-out branch's upstream remote decides.
                    let branch_name = branch(cwd, configured_bin, timeout).await;
                    remotes(&git, cwd, branch_name.as_deref(), None, timeout)
                        .await
                        .base
                }
            }
            None => None,
        };
        let merged = match &base {
            Some(base) => merge_base(&git, cwd, "HEAD", &base.reference, timeout).await,
            None => None,
        };
        match merged {
            Some(merge_base) => against = Some(merge_base),
            None => note = Some("no base is known; showing changes against HEAD".into()),
        }
    }
    if !has_head {
        note = Some("repository has no commits yet; showing unstaged changes".into());
    }

    let untracked_unified_fut = async {
        if can_reuse_for_unified {
            Ok(None)
        } else {
            run(
                &git,
                cwd,
                &[
                    "-c",
                    "core.fsmonitor=false",
                    "ls-files",
                    "--others",
                    "--exclude-standard",
                    "--",
                    ".",
                    CLAUDE_WORKTREES,
                ],
                timeout,
                // A name list, not file contents. Capped well below the diff so a
                // directory of a million generated files cannot dominate the reply.
                UNTRACKED_CAP,
            )
            .await
            .map(Some)
        }
    };

    let (unified, tracked_truncated, tracked_files, untracked_unified) = if prefix.is_empty() {
        let (combined, untracked_unified) =
            if let Some(combined) = speculative_diff.filter(|_| !from_base && has_head) {
                let untracked_unified = untracked_unified_fut.await;
                (combined, untracked_unified)
            } else {
                let mut combined_args = diff_args(None);
                combined_args.extend(["--no-relative", "-z", "--raw", "-p"]);
                combined_args.extend(against.as_deref());
                tokio::join!(
                    run(&git, cwd, &combined_args, timeout, combined_cap),
                    untracked_unified_fut,
                )
            };
        let combined = combined?;
        let untracked_unified = untracked_unified?;
        if !combined.ok {
            return Ok(note_only(format!(
                "git diff failed: {}",
                combined.stderr.trim()
            )));
        }
        if !combined.stdout_truncated && combined.stdout.is_empty() {
            (String::new(), false, Some(Vec::new()), untracked_unified)
        } else if !combined.stdout_truncated {
            if let Some((raw, patch)) = combined.stdout.split_once("\0\0") {
                let parsed = parse_raw_and_patch(raw, patch);
                let patch_offset = raw.len() + 2;
                let mut unified = combined.stdout;
                unified.drain(..patch_offset);
                let tracked_files = match parsed {
                    Some(files) => Some(files),
                    None => tracked_files_numstat(&git, cwd, against.as_deref(), timeout).await,
                };
                (unified, false, tracked_files, untracked_unified)
            } else {
                let plain_args = diff_args(against.as_deref());
                let (plain, tracked_files) = tokio::join!(
                    run(&git, cwd, &plain_args, timeout, diff_cap),
                    tracked_files_numstat(&git, cwd, against.as_deref(), timeout),
                );
                let plain = plain?;
                if !plain.ok {
                    return Ok(note_only(format!(
                        "git diff failed: {}",
                        plain.stderr.trim()
                    )));
                }
                (
                    plain.stdout,
                    plain.stdout_truncated,
                    tracked_files,
                    untracked_unified,
                )
            }
        } else if let Some((raw, _patch)) = combined
            .stdout
            .split_once("\0\0")
            // Guard against a cut trailing multi-byte UTF-8 sequence expanding by up to
            // 2 bytes via `\u{FFFD}` so an exact-`max_bytes` diff is never misclassified.
            .filter(|(_, patch)| patch.len() > max_bytes.saturating_add(3))
        {
            let patch_offset = raw.len() + 2;
            let mut unified = combined.stdout;
            unified.drain(..patch_offset);
            let tracked_files = tracked_files_numstat(&git, cwd, against.as_deref(), timeout).await;
            (unified, true, tracked_files, untracked_unified)
        } else {
            let plain_args = diff_args(against.as_deref());
            let (plain, tracked_files) = tokio::join!(
                run(&git, cwd, &plain_args, timeout, diff_cap),
                tracked_files_numstat(&git, cwd, against.as_deref(), timeout),
            );
            let plain = plain?;
            if !plain.ok {
                return Ok(note_only(format!(
                    "git diff failed: {}",
                    plain.stderr.trim()
                )));
            }
            (
                plain.stdout,
                plain.stdout_truncated,
                tracked_files,
                untracked_unified,
            )
        }
    } else {
        // Inside a subdirectory, keep `diff.relative` intact for `unified` while listing
        // repo-root `files` in parallel.
        let plain_args = diff_args(against.as_deref());
        let (tracked, tracked_files, untracked_unified) = tokio::join!(
            run(&git, cwd, &plain_args, timeout, diff_cap),
            tracked_files_numstat(&git, cwd, against.as_deref(), timeout),
            untracked_unified_fut,
        );
        let tracked = tracked?;
        let untracked_unified = untracked_unified?;
        if !tracked.ok {
            return Ok(note_only(format!(
                "git diff failed: {}",
                tracked.stderr.trim()
            )));
        }
        (
            tracked.stdout,
            tracked.stdout_truncated,
            tracked_files,
            untracked_unified,
        )
    };

    let mut unified = unified;
    let mut untracked_unified_truncated = false;
    if can_reuse_for_unified {
        if !untracked_names.is_empty() {
            if !unified.is_empty() && !unified.ends_with('\n') {
                unified.push('\n');
            }
            unified.push_str(&format!(
                "\n# {} untracked file(s), not shown as a diff:\n",
                untracked_names.len()
            ));
            for name in untracked_names.iter() {
                unified.push_str("#   ");
                unified.push_str(name);
                unified.push('\n');
            }
        }
    } else if let Some(untracked) = untracked_unified {
        untracked_unified_truncated = untracked.stdout_truncated;
        if untracked.ok {
            // Names only. Their contents are not diff output, and a phone rendering
            // a unified diff would have nowhere sensible to put a whole new file.
            let names: Vec<&str> = untracked
                .stdout
                .lines()
                .map(str::trim)
                .filter(|line| !line.is_empty())
                .collect();
            if !names.is_empty() {
                if !unified.is_empty() && !unified.ends_with('\n') {
                    unified.push('\n');
                }
                unified.push_str(&format!(
                    "\n# {} untracked file(s), not shown as a diff:\n",
                    names.len()
                ));
                for name in names {
                    unified.push_str("#   ");
                    unified.push_str(name);
                    unified.push('\n');
                }
            }
        }
    }

    // Either the child produced more than we were willing to read, or the
    // assembled text is over `max_bytes`. Both are the same fact to a client:
    // what it is looking at is incomplete.
    let truncated = tracked_truncated || untracked_unified_truncated || unified.len() > max_bytes;
    if unified.len() > max_bytes {
        truncate_on_char_boundary(&mut unified, max_bytes);
    }
    if truncated {
        unified.push_str("\n… diff truncated by CodeConnect\n");
    }

    let (files, files_truncated) = match (tracked_files, untracked_ok) {
        (Some(mut tracked), true) => {
            let new_files = match count_task {
                Some(task) => match task.await {
                    Ok((files, _)) => Some(files),
                    Err(_) => None,
                },
                None => Some(Vec::new()),
            };
            match new_files {
                Some(new_files) => {
                    let total_files = tracked.len().saturating_add(untracked_total_len);
                    let files_truncated =
                        untracked_truncated || total_files > protocol::ws::MAX_DIFF_FILES;
                    tracked.extend(new_files);
                    tracked.truncate(protocol::ws::MAX_DIFF_FILES);
                    (Some(tracked), files_truncated)
                }
                None => (None, false),
            }
        }
        _ => (None, false),
    };

    Ok(Diff {
        unified,
        truncated,
        note,
        files,
        files_truncated,
    })
}

/// The diff invocation, with every hook that could run somebody else's code
/// turned off.
///
/// `--no-ext-diff` and `--no-textconv` are not tidiness. `diff.external` and a
/// `textconv` filter are ordinary repository/user configuration that name a
/// **program git will execute** to render a diff, and this path is reachable
/// from the phone: `get_diff` on a session whose working directory is a
/// repository somebody else prepared would run that program as the daemon's
/// user. The daemon's job here is to *observe* a working tree, and observing
/// must not be a way to execute anything.
///
/// `-c core.fsmonitor=false` for the same reason: fsmonitor is a configured
/// hook program too. `--no-color` because a phone renders the text itself, and
/// colour would arrive as escape sequences inside the payload.
fn diff_args(against: Option<&str>) -> Vec<&str> {
    let mut args = vec![
        "-c",
        "core.fsmonitor=false",
        "diff",
        "--no-ext-diff",
        "--no-textconv",
        "--no-color",
    ];
    args.extend(against);
    args
}

fn note_only(note: String) -> Diff {
    Diff {
        unified: String::new(),
        truncated: false,
        note: Some(note),
        files: None,
        files_truncated: false,
    }
}

/// Cut to at most `max` bytes without splitting a UTF-8 sequence.
fn truncate_on_char_boundary(text: &mut String, max: usize) {
    if text.len() <= max {
        return;
    }
    let mut end = max;
    while end > 0 && !text.is_char_boundary(end) {
        end -= 1;
    }
    text.truncate(end);
}

/// Stderr ceiling. A git error message is one or two lines; anything past this
/// is not diagnostics, and it only ever reaches a log or a `note`.
const MAX_STDERR_BYTES: usize = 8 * 1024;

/// Keep at most `cap` bytes from a pipe, then **close it**, or, `drain`ing, read the
/// rest to its end and drop it.
///
/// The close is the mechanism, not a side effect: the reader owns the pipe, so
/// dropping it right after the capped read closes the descriptor immediately,
/// the child takes `EPIPE` on its next write, and the sibling pipe finishes
/// without anybody having to hold a kill handle. A write (a commit, whose hooks
/// may print at length) drains instead: a hook killed by `EPIPE` would fail the
/// commit, or leave it half done.
async fn read_capped<R>(mut pipe: R, cap: usize, drain: bool) -> std::io::Result<Vec<u8>>
where
    R: tokio::io::AsyncRead + Unpin,
{
    use tokio::io::AsyncReadExt;
    let mut buffer = Vec::new();
    (&mut pipe)
        .take(cap as u64)
        .read_to_end(&mut buffer)
        .await?;
    if drain {
        tokio::io::copy(&mut pipe, &mut tokio::io::sink()).await?;
    }
    drop(pipe);
    Ok(buffer)
}

/// Convert raw child output to a `String` without copying when it is valid UTF-8.
fn bytes_to_string_lossy(bytes: Vec<u8>) -> String {
    match String::from_utf8(bytes) {
        Ok(text) => text,
        Err(err) => String::from_utf8_lossy(err.as_bytes()).into_owned(),
    }
}

/// Abort a spawned pipe-drain task if the parent future is cancelled.
struct AbortOnDrop<T>(tokio::task::JoinHandle<T>);

impl<T> Drop for AbortOnDrop<T> {
    fn drop(&mut self) {
        self.0.abort();
    }
}

#[derive(Debug)]
pub(crate) struct Output {
    pub(crate) ok: bool,
    pub(crate) stdout: String,
    pub(crate) stderr: String,
    /// The child produced more than the cap and was stopped.
    pub(crate) stdout_truncated: bool,
    /// Its exit code; `None` when it was stopped (at the cap, or by a signal).
    pub(crate) code: Option<i32>,
}

/// Run `command`, any short read-only child of ccd's (`gh`), as [`run`] runs git's: bounded
/// in time and bytes, stdin closed, killed on drop; `label` names it in errors.
pub(crate) async fn run_program(
    command: tokio::process::Command,
    label: &[&str],
    timeout: Duration,
    stdout_cap: usize,
) -> Result<Output> {
    run_child(command, label, timeout, stdout_cap, false).await
}

/// Run one git subcommand against `cwd`, bounded in time **and in bytes**.
///
/// `-C` rather than `current_dir`: it is what git itself documents for
/// operating on another repository, and it keeps the daemon's own working
/// directory out of the picture entirely.
///
/// This used to be `Command::output()`, which reads the child to EOF into
/// memory and only *then* lets the caller apply its cap. The cap was therefore
/// a cap on what was sent, not on what was allocated: a single generated file —
/// a lockfile, a minified bundle, a database dump committed by accident —
/// produces a diff of arbitrary size, and the daemon buffered every byte of it
/// before deciding to show 512KB. `output()` also has no ceiling on stderr at
/// all, so a repository that prints a warning per file could exhaust memory
/// without producing a single byte of diff.
///
/// So: read at most `stdout_cap + 1` bytes and a bounded stderr, then **kill the
/// child** rather than politely draining it. `cap + 1` and not `cap` because one
/// extra byte is exactly what distinguishes "this is the whole output" from
/// "there is more", and a truncated diff that does not know it is truncated is
/// the one result that must not be produced.
async fn run(
    git: &Path,
    cwd: &str,
    args: &[&str],
    timeout: Duration,
    stdout_cap: usize,
) -> Result<Output> {
    let mut command = tokio::process::Command::new(git);
    command.arg("-C").arg(cwd).args(args);
    run_child(command, args, timeout, stdout_cap, false).await
}

/// Output kept from a git child that writes (a commit): its hooks' words for a refusal.
const WRITE_OUTPUT_CAP: usize = 64 * 1024;

/// How long a write's output is still read once git has exited.
const WRITE_OUTPUT_GRACE: Duration = Duration::from_secs(1);

/// What a pipe's reader has within [`WRITE_OUTPUT_GRACE`]; past it the reader is stopped,
/// dropping the pipe, and what it had is lost.
async fn read_within_grace(
    task: &mut tokio::task::JoinHandle<std::io::Result<Vec<u8>>>,
) -> Vec<u8> {
    match tokio::time::timeout(WRITE_OUTPUT_GRACE, &mut *task).await {
        Ok(Ok(Ok(bytes))) => bytes,
        _ => {
            task.abort();
            Vec::new()
        }
    }
}

/// [`run`] for a git child that changes the repository, run through the person's login
/// shell with `environment` ([`crate::start_session::login_shell_command`]), so its hooks
/// find the tools a terminal finds (a `cargo fmt` or `npm` hook), as `git worktree add`
/// does. Every byte it prints is read (past [`WRITE_OUTPUT_CAP`], read and dropped), so it
/// is never cut off part way, and its exit status alone is the answer.
async fn run_write(
    git: &Path,
    cwd: &str,
    args: &[&str],
    timeout: Duration,
    environment: &std::collections::HashMap<std::ffi::OsString, std::ffi::OsString>,
) -> Result<Output> {
    use std::ffi::OsStr;
    let mut argv: Vec<&OsStr> = vec![git.as_os_str(), OsStr::new("-C"), OsStr::new(cwd)];
    argv.extend(args.iter().map(OsStr::new));
    let command = crate::start_session::login_shell_write_command(environment, &argv);
    run_child(command, args, timeout, WRITE_OUTPUT_CAP, true).await
}

/// Run `command`, a git child (`args` names it in errors), as [`run`] describes.
async fn run_child(
    mut command: tokio::process::Command,
    args: &[&str],
    timeout: Duration,
    stdout_cap: usize,
    drain: bool,
) -> Result<Output> {
    // Git will happily block on a credential prompt or a pager. Neither has a
    // terminal here, and either would hang the request until the timeout.
    command
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_PAGER", "cat")
        .env("GIT_OPTIONAL_LOCKS", "0")
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        // Kill the child if this future is dropped — a cancelled request must
        // not leave a git process reading the disk on the operator's behalf.
        .kill_on_drop(true);

    let mut child = crate::spawn::spawn(&mut command)
        .with_context(|| format!("running git {}", args.join(" ")))?;
    // Each pipe is *moved* into its own reader, and this is load-bearing rather
    // than stylistic. Reading them in sequence deadlocks the moment git fills
    // the pipe nobody is reading — which is exactly what a repository that
    // prints a warning per file does. Reading them concurrently but waiting for
    // both deadlocks too if a pipe stays open at its cap: the stream that hits
    // its cap stops reading while the child blocks writing to it, so the *other*
    // stream never reaches EOF either. Dropping each pipe inside `read_capped`
    // immediately closes the fd at the cap so the child takes EPIPE on its next
    // write and the sibling reader finishes — no coordination, no shared kill handle.
    let stdout = child.stdout.take().context("git stdout was not piped")?;
    let stderr = child.stderr.take().context("git stderr was not piped")?;

    if drain {
        // `cap + 1` is the whole trick: one byte past the cap proves there was
        // more, and it is the only extra byte ever allocated.
        let mut out_task = AbortOnDrop(tokio::spawn(read_capped(
            stdout,
            stdout_cap.saturating_add(1),
            true,
        )));
        let mut err_task = AbortOnDrop(tokio::spawn(read_capped(stderr, MAX_STDERR_BYTES, true)));
        // A write is over when git exits, not when its pipes close: a hook may leave a
        // background job holding them. What was printed by then is read for a moment more.
        let status = match tokio::time::timeout(timeout, child.wait()).await {
            Ok(status) => status.ok(),
            Err(_) => {
                let _ = child.kill().await;
                let _ = child.wait().await;
                anyhow::bail!("git {} timed out", args.join(" "));
            }
        };
        let mut out_bytes = read_within_grace(&mut out_task.0).await;
        let err_bytes = read_within_grace(&mut err_task.0).await;
        let stdout_truncated = out_bytes.len() > stdout_cap;
        out_bytes.truncate(stdout_cap);
        return Ok(Output {
            ok: status.is_some_and(|status| status.success()),
            stdout: bytes_to_string_lossy(out_bytes),
            stderr: bytes_to_string_lossy(err_bytes),
            stdout_truncated,
            code: status.and_then(|status| status.code()),
        });
    }

    // `cap + 1` is the whole trick: one byte past the cap proves there was
    // more, and it is the only extra byte ever allocated. A truncated diff that
    // does not know it is truncated is the one result that must not be produced.
    let collected = tokio::time::timeout(timeout, async {
        tokio::join!(
            read_capped(stdout, stdout_cap.saturating_add(1), false),
            read_capped(stderr, MAX_STDERR_BYTES, false),
        )
    })
    .await;

    let Ok((out, err)) = collected else {
        // The deadline is the deadline. A child left running would keep holding
        // the repository's locks and the daemon's descriptors; `kill_on_drop`
        // covers the abandoned-future case, and this covers this one.
        let _ = child.kill().await;
        let _ = child.wait().await;
        anyhow::bail!("git {} timed out", args.join(" "));
    };
    let mut out_bytes = out.with_context(|| format!("reading git {}", args.join(" ")))?;
    // A failed stderr read is not worth failing the request over: it is
    // diagnostics, and losing it costs a less specific message.
    let err_bytes = err.unwrap_or_default();

    let stdout_truncated = out_bytes.len() > stdout_cap;
    // Killed rather than drained. Draining would reintroduce the unbounded read
    // this function exists to remove — the bytes would not be *kept*, but the
    // daemon would still sit reading a multi-gigabyte diff it has already
    // decided to discard.
    let status = if stdout_truncated {
        let _ = child.kill().await;
        child.wait().await.ok()
    } else {
        // Both pipes are at EOF, so the child has finished writing. Its exit is
        // still bounded by the same deadline.
        match tokio::time::timeout(timeout, child.wait()).await {
            Ok(status) => status.ok(),
            Err(_) => {
                let _ = child.kill().await;
                let _ = child.wait().await;
                anyhow::bail!("git {} timed out", args.join(" "));
            }
        }
    };

    if stdout_truncated {
        out_bytes.truncate(stdout_cap);
    }
    Ok(Output {
        // A child we killed at the cap has no meaningful exit status, and it
        // did produce the output we asked for — so it counts as success.
        ok: stdout_truncated || status.is_some_and(|status| status.success()),
        // Paths and diffs are not guaranteed UTF-8; lossy keeps a mangled
        // filename from failing the whole request.
        stdout: bytes_to_string_lossy(out_bytes),
        stderr: bytes_to_string_lossy(err_bytes),
        stdout_truncated,
        code: if stdout_truncated {
            None
        } else {
            status.and_then(|status| status.code())
        },
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// **`git worktree list --porcelain -z`, read as git writes it**: the main
    /// checkout first, a detached head with no branch, a folder git calls
    /// prunable, and a path with a space and a newline kept whole.
    #[test]
    fn a_worktree_listing_reads_as_git_writes_it() {
        let listing = "worktree /r/app\0HEAD 1111\0branch refs/heads/main\0\0\
            worktree /r/app/.claude/worktrees/fix+login\0HEAD 2222\0branch refs/heads/worktree-fix+login\0locked\0\0\
            worktree /r/old\0HEAD 3333\0detached\0prunable gitdir file points to non-existent location\0\0\
            worktree /r/a b\nc\0HEAD 4444\0branch refs/heads/feature/x\0\0";
        assert_eq!(
            parse_worktrees(listing),
            [
                ("/r/app", Some("main"), false, None),
                (
                    "/r/app/.claude/worktrees/fix+login",
                    Some("worktree-fix+login"),
                    false,
                    Some("")
                ),
                ("/r/old", None, true, None),
                ("/r/a b\nc", Some("feature/x"), false, None),
            ]
            .map(|(path, branch, prunable, locked)| WorktreeEntry {
                path: path.into(),
                branch: branch.map(str::to_string),
                prunable,
                locked: locked.map(str::to_string),
            })
        );
    }
    use std::sync::atomic::{AtomicU32, Ordering};

    static COUNTER: AtomicU32 = AtomicU32::new(0);

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "ccd-git-{}-{}-{}-{}",
            tag,
            std::process::id(),
            COUNTER.fetch_add(1, Ordering::Relaxed),
            protocol::time::now_unix_ms()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn git_sync(dir: &Path, args: &[&str]) {
        let git = git_bin(None).expect("git must be installed");
        let status = std::process::Command::new(git)
            .arg("-C")
            .arg(dir)
            .args(args)
            .env("GIT_AUTHOR_NAME", "t")
            .env("GIT_AUTHOR_EMAIL", "t@example.com")
            .env("GIT_COMMITTER_NAME", "t")
            .env("GIT_COMMITTER_EMAIL", "t@example.com")
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
            .unwrap();
        assert!(status.success(), "git {args:?} failed");
    }

    async fn diff_of(dir: &Path, max: usize) -> Diff {
        collect(
            dir.to_str().unwrap(),
            None,
            false,
            max,
            Duration::from_secs(30),
        )
        .await
    }

    #[tokio::test]
    async fn a_non_git_directory_says_so_instead_of_looking_clean() {
        let dir = temp_dir("plain");
        let diff = diff_of(&dir, 512 * 1024).await;
        assert!(diff.unified.is_empty());
        assert!(!diff.truncated);
        assert_eq!(diff.note.as_deref(), Some("not a git repository"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_missing_directory_is_a_note_not_a_failure() {
        let diff = collect(
            "/nonexistent/codeconnect/test",
            None,
            false,
            1024,
            Duration::from_secs(5),
        )
        .await;
        assert!(diff.note.unwrap().contains("not readable"));
    }

    #[tokio::test]
    async fn tracked_edits_and_untracked_files_both_appear() {
        let dir = temp_dir("repo");
        git_sync(&dir, &["init", "-q"]);
        std::fs::write(dir.join("tracked.txt"), "one\n").unwrap();
        git_sync(&dir, &["add", "."]);
        git_sync(&dir, &["commit", "-qm", "first"]);

        std::fs::write(dir.join("tracked.txt"), "two\n").unwrap();
        std::fs::write(dir.join("brand-new.txt"), "hello\n").unwrap();

        let diff = diff_of(&dir, 512 * 1024).await;
        assert!(diff.note.is_none(), "{:?}", diff.note);
        assert!(diff.unified.contains("diff --git"), "{}", diff.unified);
        assert!(diff.unified.contains("-one"), "{}", diff.unified);
        assert!(diff.unified.contains("+two"), "{}", diff.unified);
        assert!(
            diff.unified.contains("brand-new.txt"),
            "untracked files must be listed: {}",
            diff.unified
        );
        assert!(!diff.truncated);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_clean_repository_is_empty_with_no_note() {
        // The pairing with the not-a-repository case: same empty diff, and the
        // absence of a note is what tells the phone it really is clean.
        let dir = temp_dir("clean");
        git_sync(&dir, &["init", "-q"]);
        std::fs::write(dir.join("a.txt"), "a\n").unwrap();
        git_sync(&dir, &["add", "."]);
        git_sync(&dir, &["commit", "-qm", "first"]);

        let diff = diff_of(&dir, 512 * 1024).await;
        assert_eq!(diff.unified, "");
        assert_eq!(diff.note, None);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_repository_with_no_commits_still_reports_work() {
        let dir = temp_dir("nohead");
        git_sync(&dir, &["init", "-q"]);
        std::fs::write(dir.join("staged.txt"), "x\n").unwrap();
        git_sync(&dir, &["add", "staged.txt"]);
        std::fs::write(dir.join("loose.txt"), "y\n").unwrap();

        let diff = diff_of(&dir, 512 * 1024).await;
        assert!(
            diff.note.as_deref().unwrap().contains("no commits"),
            "{:?}",
            diff.note
        );
        assert!(diff.unified.contains("loose.txt"), "{}", diff.unified);
        let _ = std::fs::remove_dir_all(&dir);
    }

    async fn tree_of(dir: &Path) -> TreeFacts {
        tree_facts(dir.to_str().unwrap(), None, Duration::from_secs(30)).await
    }

    /// **The session list's branch and line counts**: tracked edits counted
    /// against `HEAD`, a binary change counted as nothing, an untracked file's
    /// every line added, and nothing at all outside a repository.
    #[tokio::test]
    async fn tree_facts_count_tracked_lines_on_the_checked_out_branch() {
        let dir = temp_dir("tree");
        git_sync(&dir, &["init", "-q", "-b", "feature/x"]);
        std::fs::write(dir.join("a.txt"), "1\n2\n3\n").unwrap();
        std::fs::write(dir.join("b.bin"), b"\0\x01\x02").unwrap();
        git_sync(&dir, &["add", "."]);
        git_sync(&dir, &["commit", "-qm", "first"]);
        assert_eq!(
            tree_of(&dir).await,
            TreeFacts {
                branch: Some("feature/x".into()),
                diff_stat: Some(protocol::event::DiffStat {
                    added: 0,
                    removed: 0
                }),
                repo: Some(local_repo(&dir)),
            },
            "a clean tree is zero lines, not unknown"
        );

        std::fs::write(dir.join("a.txt"), "1\ntwo\n3\n4\n").unwrap();
        std::fs::write(dir.join("b.bin"), b"\0\x09").unwrap();
        std::fs::write(dir.join("new.txt"), "untracked\n").unwrap();
        git_sync(&dir, &["add", "a.txt"]);
        std::fs::write(dir.join("c.txt"), "never committed\n").unwrap();
        assert_eq!(
            tree_of(&dir).await.diff_stat,
            Some(protocol::event::DiffStat {
                added: 4,
                removed: 1
            }),
            "staged and unstaged tracked edits against HEAD, and each untracked file's line; binary adds nothing"
        );

        git_sync(&dir, &["checkout", "-q", "--detach"]);
        assert_eq!(
            tree_of(&dir).await.branch,
            None,
            "a detached head has no branch"
        );
        let _ = std::fs::remove_dir_all(&dir);

        let plain = temp_dir("tree-plain");
        assert_eq!(tree_of(&plain).await, TreeFacts::default());
        let _ = std::fs::remove_dir_all(&plain);
    }

    #[tokio::test]
    async fn tree_facts_without_commits_count_unstaged_lines() {
        let dir = temp_dir("tree-nohead");
        git_sync(&dir, &["init", "-q", "-b", "main"]);
        std::fs::write(dir.join("a.txt"), "x\n").unwrap();
        git_sync(&dir, &["add", "a.txt"]);
        std::fs::write(dir.join("a.txt"), "x\ny\nz\n").unwrap();
        assert_eq!(
            tree_of(&dir).await,
            TreeFacts {
                branch: Some("main".into()),
                diff_stat: Some(protocol::event::DiffStat {
                    added: 2,
                    removed: 0
                }),
                repo: Some(local_repo(&dir)),
            }
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    fn file(
        path: &str,
        old_path: Option<&str>,
        status: protocol::ws::DiffFileStatus,
        counts: Option<(u64, u64)>,
        binary: bool,
    ) -> protocol::ws::DiffFile {
        protocol::ws::DiffFile {
            path: path.into(),
            old_path: old_path.map(String::from),
            status,
            added: counts.map(|(added, _)| added),
            removed: counts.map(|(_, removed)| removed),
            binary,
        }
    }

    /// **`git diff -z --raw --numstat`, read as git 2.54 wrote it** for a binary
    /// change, a deletion, a mode change with edits and a rename: raw entries first,
    /// then counts, a rename's counts with an empty path column before its two paths.
    #[test]
    fn raw_and_numstat_read_as_git_writes_them() {
        use protocol::ws::DiffFileStatus::*;
        let listing = ":100644 100644 badc806 0000000 M\0bin.dat\0\
            :100644 000000 587be6b 0000000 D\0gone.txt\0\
            :100644 100755 422c2b7 0000000 M\0keep.txt\0\
            :100644 100644 28ce6a8 28ce6a8 R100\0mv-src.txt\0mv-dst.txt\0\
            -\t-\tbin.dat\x000\t1\tgone.txt\x002\t1\tkeep.txt\x000\t0\t\0mv-src.txt\0mv-dst.txt\0";
        assert_eq!(
            parse_raw_numstat(listing),
            [
                file("bin.dat", None, Modified, None, true),
                file("gone.txt", None, Deleted, Some((0, 1)), false),
                file("keep.txt", None, Modified, Some((2, 1)), false),
                file(
                    "mv-dst.txt",
                    Some("mv-src.txt"),
                    Renamed,
                    Some((0, 0)),
                    false
                ),
            ]
        );
        assert_eq!(parse_raw_numstat(""), []);
    }

    /// **Every changed file, from the repository's top, with its lines**, read from a
    /// folder below the top: an edit, a deletion, a rename, a binary change, untracked
    /// text (a last line with no newline counts), untracked binary, an untracked
    /// symlink with no lines and never followed, and an ignored file left out. The
    /// session list's count is their sum.
    #[tokio::test]
    async fn a_diff_lists_every_changed_file_with_its_lines() {
        use protocol::ws::DiffFileStatus::*;
        let dir = temp_dir("files");
        git_sync(&dir, &["init", "-q", "-b", "main"]);
        std::fs::create_dir(dir.join("sub")).unwrap();
        std::fs::write(dir.join("keep.txt"), "a\nb\n").unwrap();
        std::fs::write(dir.join("gone.txt"), "x\n").unwrap();
        std::fs::write(dir.join("mv-src.txt"), "m\n").unwrap();
        std::fs::write(dir.join("bin.dat"), b"\0one").unwrap();
        std::fs::write(dir.join(".gitignore"), "*.log\n").unwrap();
        git_sync(&dir, &["add", "."]);
        git_sync(&dir, &["commit", "-qm", "base"]);
        std::fs::write(dir.join("keep.txt"), "a\nB\nc\n").unwrap();
        std::fs::remove_file(dir.join("gone.txt")).unwrap();
        git_sync(&dir, &["mv", "mv-src.txt", "mv-dst.txt"]);
        std::fs::write(dir.join("bin.dat"), b"\0two").unwrap();
        std::fs::write(dir.join("sub/new.txt"), "one\ntwo").unwrap();
        std::fs::write(dir.join("sub/new.bin"), b"\0\x01").unwrap();
        std::fs::write(dir.join("noise.log"), "ignored\n").unwrap();
        #[cfg(unix)]
        std::os::unix::fs::symlink("/etc/hosts", dir.join("link")).unwrap();

        let diff = diff_of(&dir.join("sub"), 512 * 1024).await;
        let mut expected = vec![
            file("bin.dat", None, Modified, None, true),
            file("gone.txt", None, Deleted, Some((0, 1)), false),
            file("keep.txt", None, Modified, Some((2, 1)), false),
            file(
                "mv-dst.txt",
                Some("mv-src.txt"),
                Renamed,
                Some((0, 0)),
                false,
            ),
            file("link", None, Untracked, None, false),
            file("sub/new.bin", None, Untracked, None, true),
            file("sub/new.txt", None, Untracked, Some((2, 0)), false),
        ];
        let mut listed = diff.files.clone().expect("a repository's files are listed");
        listed.sort_by(|a, b| {
            (a.status == Untracked, &a.path).cmp(&(b.status == Untracked, &b.path))
        });
        expected.sort_by(|a, b| {
            (a.status == Untracked, &a.path).cmp(&(b.status == Untracked, &b.path))
        });
        assert_eq!(listed, expected);
        assert!(!diff.files_truncated);
        assert_eq!(
            tree_of(&dir.join("sub")).await.diff_stat,
            Some(protocol::event::DiffStat {
                added: 4,
                removed: 2
            }),
            "the session list's count is the files' sum"
        );

        let plain = temp_dir("files-plain");
        assert_eq!(diff_of(&plain, 512 * 1024).await.files, None);
        let _ = std::fs::remove_dir_all(&plain);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// **Untracked text past the reading budget is uncounted, never guessed, and costs
    /// nothing**: the big file is listed with no lines, a smaller one after it still counts,
    /// and the session list's count is the counted lines, as a binary change's none.
    #[tokio::test]
    async fn untracked_text_past_the_budget_is_uncounted_and_later_files_still_count() {
        let dir = temp_dir("files-budget");
        git_sync(&dir, &["init", "-q", "-b", "main"]);
        git_sync(&dir, &["commit", "-q", "--allow-empty", "-m", "base"]);
        let line = "x".repeat(1023) + "\n";
        std::fs::write(
            dir.join("big.txt"),
            line.repeat((UNTRACKED_READ_BUDGET / 1024) as usize + 1),
        )
        .unwrap();
        std::fs::write(dir.join("small.txt"), "one\n").unwrap();
        let diff = diff_of(&dir, 512 * 1024).await;
        let files = diff.files.expect("listed");
        let counted: Vec<_> = files
            .iter()
            .map(|file| (file.path.as_str(), file.added))
            .collect();
        assert_eq!(counted, [("big.txt", None), ("small.txt", Some(1))]);
        assert_eq!(
            tree_of(&dir).await.diff_stat,
            Some(protocol::event::DiffStat {
                added: 1,
                removed: 0
            })
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// **Every byte read counts against the budget, a binary probe's too**: once probes
    /// of binary files have used it up, a text file after them is left uncounted.
    #[tokio::test]
    async fn binary_probes_count_against_the_reading_budget() {
        let dir = temp_dir("files-probes");
        git_sync(&dir, &["init", "-q", "-b", "main"]);
        git_sync(&dir, &["commit", "-q", "--allow-empty", "-m", "base"]);
        let mut blob = vec![b'b'; BINARY_PROBE as usize];
        blob[0] = 0;
        for n in 0..(UNTRACKED_READ_BUDGET / BINARY_PROBE + 1) {
            std::fs::write(dir.join(format!("a{n:04}.bin")), &blob).unwrap();
        }
        // Larger than what the probes leave (4194304 - 524 * 8000 = 2304 bytes), smaller
        // than a whole budget: counted only if the probes cost nothing.
        std::fs::write(dir.join("z.txt"), "z\n".repeat(1500)).unwrap();
        let files = diff_of(&dir, 512 * 1024).await.files.expect("listed");
        let last = files.last().expect("z.txt is listed last");
        assert_eq!((last.path.as_str(), last.added), ("z.txt", None));
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// **A file larger than what is left of the budget costs none of it**: it is not read,
    /// so a smaller file after it is still counted.
    #[tokio::test]
    async fn a_file_past_what_is_left_of_the_budget_leaves_it_for_later_files() {
        let dir = temp_dir("files-left");
        git_sync(&dir, &["init", "-q", "-b", "main"]);
        git_sync(&dir, &["commit", "-q", "--allow-empty", "-m", "base"]);
        let line = "x".repeat(99) + "\n";
        std::fs::write(
            dir.join("a.txt"),
            line.repeat((UNTRACKED_READ_BUDGET / 100) as usize - 10),
        )
        .unwrap();
        std::fs::write(dir.join("b.txt"), "y".repeat(10_000)).unwrap();
        std::fs::write(dir.join("c.txt"), "c\n".repeat(10)).unwrap();
        let files = diff_of(&dir, 512 * 1024).await.files.expect("listed");
        let counted: Vec<_> = files
            .iter()
            .map(|file| (file.path.as_str(), file.added))
            .collect();
        assert_eq!(
            counted,
            [
                ("a.txt", Some(UNTRACKED_READ_BUDGET / 100 - 10)),
                ("b.txt", None),
                ("c.txt", Some(10))
            ]
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// **The diff keeps the repository's own `diff.relative`, the list does not**: read
    /// from a folder below the top, the diff's paths are that folder's, as they were, so a
    /// hunk comment names a path the run can open; the list's are from the top.
    #[tokio::test]
    async fn a_relative_diff_stays_relative_and_the_list_is_from_the_top() {
        let dir = temp_dir("files-relative");
        git_sync(&dir, &["init", "-q", "-b", "main"]);
        git_sync(&dir, &["config", "diff.relative", "true"]);
        std::fs::create_dir(dir.join("sub")).unwrap();
        std::fs::write(dir.join("sub/x.txt"), "1\n").unwrap();
        std::fs::write(dir.join("top.txt"), "1\n").unwrap();
        git_sync(&dir, &["add", "."]);
        git_sync(&dir, &["commit", "-qm", "base"]);
        std::fs::write(dir.join("sub/x.txt"), "2\n").unwrap();
        std::fs::write(dir.join("top.txt"), "2\n").unwrap();
        let diff = diff_of(&dir.join("sub"), 512 * 1024).await;
        assert!(diff.unified.contains("+++ b/x.txt"), "{}", diff.unified);
        assert!(!diff.unified.contains("top.txt"), "{}", diff.unified);
        let paths: Vec<_> = diff
            .files
            .expect("listed")
            .into_iter()
            .map(|file| file.path)
            .collect();
        assert_eq!(paths, ["sub/x.txt", "top.txt"]);
        let _ = std::fs::remove_dir_all(&dir);
    }

    async fn run_git_of(dir: &Path) -> Result<protocol::ws::RunGit, String> {
        run_git(dir.to_str().unwrap(), None, Duration::from_secs(30)).await
    }

    /// A repository on `main` with one commit, pushed to a bare `origin` whose `HEAD` is
    /// `main`, so `refs/remotes/origin/HEAD` names it.
    fn repo_with_origin(tag: &str) -> (PathBuf, PathBuf) {
        let remote = temp_dir(&format!("{tag}-origin"));
        git_sync(&remote, &["init", "-q", "--bare", "-b", "main"]);
        let dir = temp_dir(tag);
        git_sync(&dir, &["init", "-q", "-b", "main"]);
        std::fs::write(dir.join("a.txt"), "1\n2\n").unwrap();
        git_sync(&dir, &["add", "."]);
        git_sync(&dir, &["commit", "-qm", "first"]);
        git_sync(&dir, &["remote", "add", "origin", remote.to_str().unwrap()]);
        git_sync(&dir, &["push", "-q", "-u", "origin", "main"]);
        git_sync(&dir, &["remote", "set-head", "origin", "main"]);
        (dir, remote)
    }

    fn head_of(dir: &Path) -> String {
        let out = std::process::Command::new(git_bin(None).unwrap())
            .arg("-C")
            .arg(dir)
            .args(["rev-parse", "HEAD"])
            .output()
            .unwrap();
        String::from_utf8(out.stdout).unwrap().trim().to_string()
    }

    /// **A run's repository as its Changes panel reads it**: a branch pushed and level with
    /// its upstream, then a commit past it with a modified and an untracked file: ahead of
    /// the base, not pushed, and the changed lines the diff's files count.
    #[tokio::test]
    async fn a_runs_repository_reads_branch_base_lines_and_push_state() {
        let (dir, remote) = repo_with_origin("rungit");
        git_sync(&dir, &["switch", "-q", "-c", "feat/x"]);
        git_sync(&dir, &["push", "-q", "-u", "origin", "feat/x"]);
        let base = protocol::ws::RunGitBase {
            name: "main".into(),
            remote: "origin".into(),
            reference: "refs/remotes/origin/main".into(),
        };
        let level = run_git_of(&dir).await.unwrap();
        assert_eq!(level.branch.as_deref(), Some("feat/x"));
        assert_eq!(level.head_oid, Some(head_of(&dir)));
        assert_eq!(level.base.as_ref(), Some(&base));
        assert_eq!(level.ahead, Some(0));
        assert!(level.pushed, "level with its upstream is pushed");
        assert!(!level.unmerged);
        assert_eq!(
            level.changed,
            protocol::ws::ChangedFiles {
                files: 0,
                added: 0,
                removed: 0,
                complete: true
            }
        );

        std::fs::write(dir.join("b.txt"), "b\n").unwrap();
        git_sync(&dir, &["add", "b.txt"]);
        git_sync(&dir, &["commit", "-qm", "second"]);
        std::fs::write(dir.join("a.txt"), "1\ntwo\n3\n").unwrap();
        std::fs::write(dir.join("new.txt"), "x\ny\n").unwrap();
        let ahead = run_git_of(&dir).await.unwrap();
        assert_eq!(ahead.ahead, Some(1));
        assert!(
            !ahead.pushed,
            "a commit past the remote branch is not pushed"
        );
        let stat = diff_stat(dir.to_str().unwrap(), None, Duration::from_secs(30))
            .await
            .unwrap();
        assert_eq!(
            ahead.changed,
            protocol::ws::ChangedFiles {
                files: 2,
                added: stat.added,
                removed: stat.removed,
                complete: true
            }
        );
        assert_eq!((stat.added, stat.removed), (4, 1));

        std::fs::write(
            dir.join("big.txt"),
            vec![b'x'; UNTRACKED_READ_BUDGET as usize + 1],
        )
        .unwrap();
        let past = run_git_of(&dir).await.unwrap();
        assert_eq!(past.changed.files, 3);
        assert!(!past.changed.complete, "a file left uncounted");
        let _ = std::fs::remove_dir_all(&dir);
        let _ = std::fs::remove_dir_all(&remote);
    }

    /// **Pushed means the remote has this branch at `HEAD`**: a branch made from
    /// `origin/main` tracks it and is not pushed; pushed without `-u` it is, with a commit
    /// past it it is not, and a remote branch of the same name on another remote is not the
    /// one it pushes to.
    #[tokio::test]
    async fn pushed_is_the_same_branch_on_its_remote_at_head() {
        let (dir, origin) = repo_with_origin("rungit-pushed");
        git_sync(
            &dir,
            &["switch", "-q", "-c", "from-main", "--track", "origin/main"],
        );
        let tracking_main = run_git_of(&dir).await.unwrap();
        assert!(
            !tracking_main.pushed,
            "level with origin/main, but origin has no from-main"
        );
        git_sync(&dir, &["push", "-q", "origin", "from-main"]);
        assert!(
            run_git_of(&dir).await.unwrap().pushed,
            "on origin at HEAD, though its upstream is still origin/main"
        );
        git_sync(&dir, &["commit", "-q", "--allow-empty", "-m", "more"]);
        assert!(!run_git_of(&dir).await.unwrap().pushed);

        let fork = temp_dir("rungit-pushed-fork");
        git_sync(&fork, &["init", "-q", "--bare", "-b", "main"]);
        git_sync(&dir, &["remote", "add", "fork", fork.to_str().unwrap()]);
        git_sync(&dir, &["push", "-q", "fork", "from-main"]);
        assert!(
            !run_git_of(&dir).await.unwrap().pushed,
            "on fork at HEAD, but it pushes to origin"
        );
        git_sync(&dir, &["push", "-q", "-u", "fork", "from-main"]);
        assert!(
            run_git_of(&dir).await.unwrap().pushed,
            "its upstream is fork's now"
        );

        git_sync(&dir, &["switch", "-q", "-c", "fork-only"]);
        git_sync(&dir, &["push", "-q", "origin", "fork-only"]);
        git_sync(&dir, &["config", "branch.fork-only.pushRemote", "fork"]);
        assert!(
            !run_git_of(&dir).await.unwrap().pushed,
            "on origin at HEAD, but it pushes to fork, which has no fork-only"
        );
        git_sync(&dir, &["push", "-q", "fork", "fork-only"]);
        assert!(
            run_git_of(&dir).await.unwrap().pushed,
            "now on fork at HEAD"
        );
        for path in [&dir, &origin, &fork] {
            let _ = std::fs::remove_dir_all(path);
        }
    }

    /// **Before the first commit, on a detached head, and outside a repository.**
    #[tokio::test]
    async fn a_runs_repository_without_a_head_branch_or_repository() {
        let dir = temp_dir("rungit-unborn");
        git_sync(&dir, &["init", "-q", "-b", "main"]);
        std::fs::write(dir.join("a.txt"), "1\n").unwrap();
        let unborn = run_git_of(&dir).await.unwrap();
        assert_eq!(unborn.branch.as_deref(), Some("main"));
        assert_eq!(
            (unborn.head_oid, unborn.base, unborn.ahead),
            (None, None, None)
        );
        assert!(!unborn.pushed);
        assert_eq!((unborn.changed.files, unborn.changed.added), (1, 1));

        git_sync(&dir, &["add", "."]);
        git_sync(&dir, &["commit", "-qm", "first"]);
        git_sync(&dir, &["checkout", "-q", "--detach"]);
        let detached = run_git_of(&dir).await.unwrap();
        assert_eq!(detached.branch, None);
        assert_eq!(detached.head_oid, Some(head_of(&dir)));
        assert_eq!(detached.base, None, "no remote, no base");
        assert_eq!(detached.ahead, None);
        let _ = std::fs::remove_dir_all(&dir);

        let plain = temp_dir("rungit-plain");
        assert_eq!(
            run_git_of(&plain).await,
            Err("not a git repository".to_string())
        );
        let _ = std::fs::remove_dir_all(&plain);
    }

    /// **An unresolved merge reads `unmerged`.**
    #[tokio::test]
    async fn a_runs_repository_with_an_unresolved_merge() {
        let dir = temp_dir("rungit-conflict");
        git_sync(&dir, &["init", "-q", "-b", "main"]);
        std::fs::write(dir.join("a.txt"), "base\n").unwrap();
        git_sync(&dir, &["add", "."]);
        git_sync(&dir, &["commit", "-qm", "base"]);
        git_sync(&dir, &["switch", "-q", "-c", "other"]);
        std::fs::write(dir.join("a.txt"), "other\n").unwrap();
        git_sync(&dir, &["commit", "-qam", "other"]);
        git_sync(&dir, &["switch", "-q", "main"]);
        std::fs::write(dir.join("a.txt"), "main\n").unwrap();
        git_sync(&dir, &["commit", "-qam", "main"]);
        assert!(!run_git_of(&dir).await.unwrap().unmerged);
        let git = git_bin(None).unwrap();
        let merged = std::process::Command::new(git)
            .arg("-C")
            .arg(&dir)
            .args([
                "-c",
                "user.name=t",
                "-c",
                "user.email=t@e",
                "merge",
                "-q",
                "other",
            ])
            .output()
            .unwrap();
        assert!(!merged.status.success(), "the merge must conflict");
        assert!(run_git_of(&dir).await.unwrap().unmerged);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// **The base is a fork's parent's default branch, else the upstream's remote's, else
    /// origin's, else the only remote's**; with no remote `HEAD` there is none.
    #[tokio::test]
    async fn a_runs_base_follows_the_upstreams_remote() {
        let (dir, origin) = repo_with_origin("rungit-base");
        let fork = temp_dir("rungit-base-fork");
        git_sync(&fork, &["init", "-q", "--bare", "-b", "trunk"]);
        git_sync(&dir, &["remote", "add", "fork", fork.to_str().unwrap()]);
        git_sync(&dir, &["push", "-q", "fork", "main:trunk"]);
        git_sync(&dir, &["remote", "set-head", "fork", "trunk"]);
        git_sync(&dir, &["switch", "-q", "-c", "feat"]);
        assert_eq!(
            run_git_of(&dir).await.unwrap().base.map(|base| base.remote),
            Some("origin".into()),
            "no upstream: origin"
        );
        git_sync(&dir, &["push", "-q", "-u", "fork", "feat"]);
        let base = run_git_of(&dir).await.unwrap().base.unwrap();
        assert_eq!(
            (
                base.name.as_str(),
                base.remote.as_str(),
                base.reference.as_str()
            ),
            ("trunk", "fork", "refs/remotes/fork/trunk"),
            "the upstream's remote"
        );
        let parent = temp_dir("rungit-base-parent");
        git_sync(&parent, &["init", "-q", "--bare", "-b", "main"]);
        git_sync(
            &dir,
            &["remote", "add", "upstream", parent.to_str().unwrap()],
        );
        git_sync(&dir, &["push", "-q", "upstream", "main"]);
        git_sync(&dir, &["remote", "set-head", "upstream", "main"]);
        assert_eq!(
            run_git_of(&dir)
                .await
                .unwrap()
                .base
                .map(|base| base.reference),
            Some("refs/remotes/upstream/main".into()),
            "a fork's parent, whatever the branch is pushed to"
        );
        git_sync(&dir, &["remote", "remove", "upstream"]);
        let _ = std::fs::remove_dir_all(&parent);
        git_sync(&dir, &["remote", "remove", "origin"]);
        git_sync(&dir, &["branch", "-q", "--unset-upstream"]);
        assert_eq!(
            run_git_of(&dir).await.unwrap().base.map(|base| base.remote),
            Some("fork".into()),
            "the only remote with a HEAD"
        );
        git_sync(&dir, &["remote", "set-head", "fork", "-d"]);
        let none = run_git_of(&dir).await.unwrap();
        assert_eq!((none.base, none.ahead), (None, None));
        for path in [&dir, &origin, &fork] {
            let _ = std::fs::remove_dir_all(path);
        }
    }

    /// **A folder git cannot open leaves the count incomplete**: git lists what it can and
    /// warns, and a tree that only looks clean is not called complete.
    #[cfg(unix)]
    #[tokio::test]
    async fn an_untracked_folder_git_cannot_open_leaves_the_count_incomplete() {
        use std::os::unix::fs::PermissionsExt;
        let (dir, remote) = repo_with_origin("rungit-unreadable");
        let data = dir.join("data");
        std::fs::create_dir(&data).unwrap();
        std::fs::write(data.join("x.txt"), "x\n").unwrap();
        std::fs::set_permissions(&data, std::fs::Permissions::from_mode(0o000)).unwrap();
        let still_readable = std::fs::read_dir(&data).is_ok();
        let read = run_git_of(&dir).await.unwrap();
        std::fs::set_permissions(&data, std::fs::Permissions::from_mode(0o755)).unwrap();
        if !still_readable {
            assert_eq!(read.changed.files, 0, "git listed nothing inside it");
            assert!(!read.changed.complete, "{:?}", read.changed);
        }
        assert!(
            run_git_of(&dir).await.unwrap().changed.complete,
            "readable again"
        );
        let _ = std::fs::remove_dir_all(&dir);
        let _ = std::fs::remove_dir_all(&remote);
    }

    /// **`ahead` counts from the commit the read reports**: a commit made while the read is
    /// under way (here by a git that commits just before `rev-list`) changes neither.
    #[cfg(unix)]
    #[tokio::test]
    async fn ahead_is_counted_from_the_head_the_read_reports() {
        use std::os::unix::fs::PermissionsExt;
        let (dir, remote) = repo_with_origin("rungit-race");
        let before = head_of(&dir);
        let real = git_bin(None).unwrap();
        let racing = dir.join("..").join(format!(
            "{}-racing-git",
            dir.file_name().unwrap().to_str().unwrap()
        ));
        std::fs::write(
            &racing,
            format!(
                "#!/bin/sh\ncase \" $* \" in *\" rev-list \"*) '{git}' -C '{dir}' -c user.name=t -c user.email=t@e commit -q --allow-empty -m race ;; esac\nexec '{git}' \"$@\"\n",
                git = real.display(),
                dir = dir.display()
            ),
        )
        .unwrap();
        std::fs::set_permissions(&racing, std::fs::Permissions::from_mode(0o755)).unwrap();
        let read = run_git(
            dir.to_str().unwrap(),
            Some(racing.to_str().unwrap()),
            Duration::from_secs(30),
        )
        .await
        .unwrap();
        assert_ne!(head_of(&dir), before, "the racing commit landed");
        assert_eq!(read.head_oid, Some(before));
        assert_eq!(read.ahead, Some(0), "counted from the head it reports");
        let _ = std::fs::remove_file(&racing);
        let _ = std::fs::remove_dir_all(&dir);
        let _ = std::fs::remove_dir_all(&remote);
    }

    async fn commit_in(dir: &Path, message: &str) -> CommitOutcome {
        commit(
            dir.to_str().unwrap(),
            None,
            message,
            Duration::from_secs(30),
            &login_environment(dir, "/usr/bin:/bin"),
        )
        .await
    }

    /// A login shell's environment for a test: a temporary home inside `dir`, `/bin/sh`,
    /// and `path`.
    fn login_environment(
        dir: &Path,
        path: &str,
    ) -> std::collections::HashMap<std::ffi::OsString, std::ffi::OsString> {
        let home = dir.join(".git").join("test-home");
        std::fs::create_dir_all(&home).unwrap();
        [
            ("HOME", home.into_os_string()),
            ("SHELL", "/bin/sh".into()),
            ("PATH", path.into()),
        ]
        .into_iter()
        .map(|(name, value)| (name.into(), value))
        .collect()
    }

    fn git_out(dir: &Path, args: &[&str]) -> String {
        let out = std::process::Command::new(git_bin(None).unwrap())
            .arg("-C")
            .arg(dir)
            .args(args)
            .output()
            .unwrap();
        String::from_utf8(out.stdout).unwrap()
    }

    /// **A conflict block is the merge's own**: blocks labelled with the two commits compared
    /// (a renamed file's `:path` after them, a person's wider markers) are read; a file quoting
    /// markers of its own, or a block left open, gives none rather than a wrong hunk.
    #[test]
    fn a_conflict_block_is_the_merges_own() {
        let (head, base) = ("a".repeat(40), "b".repeat(40));
        let hunk = |ours: &str, theirs: &str| protocol::ws::ConflictHunk {
            ours: ours.into(),
            theirs: theirs.into(),
        };
        let merged = format!(
            "one\n<<<<<<< {head}\nFEAT\n=======\nMAIN\n>>>>>>> {base}\ntwo\n\
             <<<<<<<<<< {head}:new.txt\nx\r\n==========\n>>>>>>>>>> {base}:old.txt\n"
        );
        assert_eq!(
            conflict_blocks(&merged, &head, &base),
            Some(vec![hunk("FEAT\n", "MAIN\n"), hunk("x\r\n", "")])
        );
        assert_eq!(conflict_blocks("no markers\n", &head, &base), Some(vec![]));
        let quoted = format!(
            "<<<<<<< HEAD\nexample\n=======\nother\n>>>>>>> topic\n\
             <<<<<<< {head}\nFEAT\n=======\nMAIN\n>>>>>>> {base}\n"
        );
        assert_eq!(conflict_blocks(&quoted, &head, &base), None);
        let open = format!("<<<<<<< {head}\nFEAT\n=======\nMAIN\n");
        assert_eq!(conflict_blocks(&open, &head, &base), None);
        let underlined =
            format!("Title\n=======\n\n<<<<<<< {head}\nFEAT\n=======\nMAIN\n>>>>>>> {base}\n");
        assert_eq!(
            conflict_blocks(&underlined, &head, &base),
            Some(vec![hunk("FEAT\n", "MAIN\n")]),
            "a heading's underline is not a marker"
        );
        let entries = format!(
            "Changes\n=======\n\n<<<<<<< {head}\n1.1.0\n=====\n\n- feat\n=======\n\
             1.0.1\n==================\n\n- fix\n>>>>>>> {base}\n"
        );
        assert_eq!(
            conflict_blocks(&entries, &head, &base),
            Some(vec![hunk(
                "1.1.0\n=====\n\n- feat\n",
                "1.0.1\n==================\n\n- fix\n"
            )]),
            "underlines inside a block are its lines"
        );
        let twice = format!("<<<<<<< {head}\nA\n=======\nB\n=======\nC\n>>>>>>> {base}\n");
        assert_eq!(
            conflict_blocks(&twice, &head, &base),
            None,
            "a second separator is not git's"
        );
        let other_commit = format!(
            "<<<<<<< {}\nFEAT\n=======\nMAIN\n>>>>>>> {base}\n",
            "c".repeat(40)
        );
        assert_eq!(conflict_blocks(&other_commit, &head, &base), None);
    }

    /// **A branch is compared with its base as git merges them**: the base fetched from its
    /// remote where it moved on, the conflicted files named by git, a text file's hunks, a file
    /// deleted on one side with none to show, a path with no conflict refused; and the base
    /// compared with itself merges cleanly.
    #[tokio::test]
    async fn a_branch_is_compared_with_its_base_as_git_merges_them() {
        let (dir, remote) = repo_with_origin("conflicts");
        let cwd = dir.to_str().unwrap();
        let timeout = Duration::from_secs(10);
        std::fs::write(dir.join("gone.txt"), "x\n").unwrap();
        git_sync(&dir, &["add", "."]);
        git_sync(&dir, &["commit", "-qm", "gone"]);
        git_sync(&dir, &["push", "-q", "origin", "main"]);
        // The base moves on at its remote, and this clone has not fetched it.
        let other = temp_dir("conflicts-other");
        git_sync(&other, &["clone", "-q", remote.to_str().unwrap(), "."]);
        std::fs::write(other.join("a.txt"), "1\nMAIN\n").unwrap();
        git_sync(&other, &["rm", "-q", "gone.txt"]);
        git_sync(&other, &["commit", "-qam", "main"]);
        git_sync(&other, &["push", "-q", "origin", "main"]);
        git_sync(&dir, &["switch", "-q", "-c", "feat"]);
        std::fs::write(dir.join("a.txt"), "1\nFEAT\n").unwrap();
        std::fs::write(dir.join("gone.txt"), "x\nmine\n").unwrap();
        git_sync(&dir, &["commit", "-qam", "feat"]);

        let ends = conflict_ends(cwd, None, timeout).await.unwrap();
        assert_eq!(ends.head_oid, head_of(&dir));
        assert_eq!(ends.base.reference, "refs/remotes/origin/main");
        assert!(ends.common_dir.ends_with(".git"), "{}", ends.common_dir);
        let stale = ref_oid(cwd, None, &ends.base.reference, timeout)
            .await
            .unwrap();
        let environment = login_environment(&dir, "/usr/bin:/bin");
        fetch_base(cwd, None, &ends.base, &environment)
            .await
            .unwrap();
        let base_oid = ref_oid(cwd, None, &ends.base.reference, timeout)
            .await
            .unwrap();
        assert_eq!(base_oid, head_of(&other), "the base as its remote has it");
        assert_ne!(base_oid, stale);

        let (clean, files, complete) = conflicted_files(cwd, None, &ends.head_oid, &base_oid)
            .await
            .unwrap();
        assert!(!clean);
        assert_eq!(files, ["a.txt", "gone.txt"]);
        assert!(complete);
        let hunks = conflict_hunks(cwd, None, &ends.head_oid, &base_oid, "a.txt", timeout)
            .await
            .unwrap();
        assert_eq!(
            hunks,
            [protocol::ws::ConflictHunk {
                ours: "FEAT\n".into(),
                theirs: "MAIN\n".into()
            }]
        );
        assert_eq!(
            conflict_hunks(cwd, None, &ends.head_oid, &base_oid, "gone.txt", timeout).await,
            Ok(vec![]),
            "deleted on one side: no lines to show"
        );
        assert!(
            conflict_hunks(cwd, None, &ends.head_oid, &base_oid, "b.txt", timeout)
                .await
                .is_err()
        );
        assert_eq!(
            conflicted_files(cwd, None, &base_oid, &base_oid).await,
            Ok((true, vec![], true))
        );
        for path in [dir, remote, other] {
            let _ = std::fs::remove_dir_all(path);
        }
    }

    /// **A run in a subfolder reads its conflicts from the repository's top**: the path is named
    /// from the top and its hunks are that file's, not a root file of the same name; a valid
    /// UTF-8 file holding a replacement character is still read; a file whose markers git did
    /// not write answers why.
    #[tokio::test]
    async fn a_run_in_a_subfolder_reads_its_conflicts_from_the_top() {
        let dir = committable("subfolder");
        std::fs::create_dir(dir.join("sub")).unwrap();
        std::fs::write(dir.join("sub/a.txt"), "1\n2\n").unwrap();
        std::fs::write(dir.join("a.txt"), "root\n").unwrap();
        std::fs::write(dir.join("q.md"), "quoted\n<<<<<<< HEAD\n1\n").unwrap();
        git_sync(&dir, &["add", "."]);
        git_sync(&dir, &["commit", "-qm", "base"]);
        git_sync(&dir, &["switch", "-q", "-c", "feat"]);
        std::fs::write(dir.join("sub/a.txt"), "\u{FFFD} kept\nFEAT\n").unwrap();
        std::fs::write(dir.join("q.md"), "quoted\n<<<<<<< HEAD\nFEAT\n").unwrap();
        git_sync(&dir, &["commit", "-qam", "feat"]);
        let head = head_of(&dir);
        git_sync(&dir, &["switch", "-q", "main"]);
        std::fs::write(dir.join("sub/a.txt"), "\u{FFFD} kept\nMAIN\n").unwrap();
        std::fs::write(dir.join("q.md"), "quoted\n<<<<<<< HEAD\nMAIN\n").unwrap();
        git_sync(&dir, &["commit", "-qam", "main"]);
        let base = head_of(&dir);
        let sub = dir.join("sub");
        let cwd = sub.to_str().unwrap();
        let timeout = Duration::from_secs(10);
        assert_eq!(
            conflicted_files(cwd, None, &head, &base).await,
            Ok((
                false,
                vec!["q.md".to_string(), "sub/a.txt".to_string()],
                true
            ))
        );
        assert_eq!(
            conflict_hunks(cwd, None, &head, &base, "sub/a.txt", timeout).await,
            Ok(vec![protocol::ws::ConflictHunk {
                ours: "FEAT\n".into(),
                theirs: "MAIN\n".into()
            }])
        );
        assert!(
            conflict_hunks(cwd, None, &head, &base, "q.md", timeout)
                .await
                .is_err(),
            "marker-like lines of its own: a note, not an empty list"
        );
        let _ = std::fs::remove_dir_all(dir);
    }

    /// **A conflict git names no file for is not clean**: one side splits a folder between two
    /// new ones and the other adds a file to it; git says it conflicts and lists no path.
    #[tokio::test]
    async fn a_conflict_git_names_no_file_for_is_not_clean() {
        let dir = committable("split");
        std::fs::create_dir(dir.join("dir")).unwrap();
        std::fs::write(dir.join("dir/a"), "a\n").unwrap();
        std::fs::write(dir.join("dir/b"), "b\n").unwrap();
        git_sync(&dir, &["add", "."]);
        git_sync(&dir, &["commit", "-qm", "base"]);
        git_sync(&dir, &["switch", "-q", "-c", "split"]);
        std::fs::create_dir(dir.join("x")).unwrap();
        std::fs::create_dir(dir.join("y")).unwrap();
        git_sync(&dir, &["mv", "dir/a", "x/a"]);
        git_sync(&dir, &["mv", "dir/b", "y/b"]);
        git_sync(&dir, &["commit", "-qm", "split"]);
        let split = head_of(&dir);
        git_sync(&dir, &["switch", "-q", "main"]);
        std::fs::write(dir.join("dir/c"), "c\n").unwrap();
        git_sync(&dir, &["add", "."]);
        git_sync(&dir, &["commit", "-qm", "add"]);
        let main = head_of(&dir);
        assert_eq!(
            conflicted_files(dir.to_str().unwrap(), None, &split, &main).await,
            Ok((false, vec![], true))
        );
        let _ = std::fs::remove_dir_all(dir);
    }

    /// **A base is fetched with nothing that can ask**: the fetch's ssh is given no askpass
    /// program and told never to ask, and a fetch that fails answers git's line.
    #[cfg(unix)]
    #[tokio::test]
    async fn a_base_is_fetched_with_nothing_that_can_ask() {
        use std::os::unix::fs::PermissionsExt;
        let dir = committable("fetch-asks");
        let ssh = dir.join(".git").join("ssh");
        let seen = dir.join(".git").join("ssh.env");
        std::fs::write(
            &ssh,
            format!(
                "#!/bin/sh\necho \"askpass=${{GIT_ASKPASS-unset}} ssh=${{SSH_ASKPASS_REQUIRE-unset}}\" > '{}'\n\
                 echo 'Permission denied (publickey).' >&2\nexit 255\n",
                seen.display()
            ),
        )
        .unwrap();
        std::fs::set_permissions(&ssh, std::fs::Permissions::from_mode(0o755)).unwrap();
        git_sync(
            &dir,
            &["remote", "add", "origin", "ssh://git@example.invalid/x.git"],
        );
        git_sync(&dir, &["config", "core.sshCommand", ssh.to_str().unwrap()]);
        let base = protocol::ws::RunGitBase {
            name: "main".into(),
            remote: "origin".into(),
            reference: "refs/remotes/origin/main".into(),
        };
        let environment = login_environment(&dir, "/usr/bin:/bin");
        let refused = fetch_base(dir.to_str().unwrap(), None, &base, &environment).await;
        assert_eq!(
            std::fs::read_to_string(&seen).unwrap().trim(),
            "askpass= ssh=never"
        );
        assert_eq!(refused, Err("Permission denied (publickey).".into()));
        let _ = std::fs::remove_dir_all(dir);
    }

    /// **Claude Code's own worktree lock is read as Claude writes it**: "claude session <name>
    /// (pid N)", with its start time after N where `ps` gave one, and a `/` in the name written `+` in
    /// the folder; any other reason, or another worktree's name, is no Claude lock.
    #[test]
    fn claude_code_s_own_worktree_lock_is_read_as_claude_writes_it() {
        let at = "/r/app/.claude/worktrees/x";
        assert_eq!(
            claude_lock_pid("claude session x (pid 12345)", at),
            Some(12345)
        );
        assert_eq!(
            claude_lock_pid(
                "claude session x (pid 12345 start Fri Nov 27 10:11:12 2026)",
                at
            ),
            Some(12345)
        );
        assert_eq!(
            claude_lock_pid(
                "claude session fix/login (pid 7)",
                "/r/app/.claude/worktrees/fix+login"
            ),
            Some(7)
        );
        for other in [
            "claude session y (pid 12345)",
            "claude session x (pid )",
            "claude session x (pid 0)",
            "claude session x (pid 12a45)",
            "claude session x (pid 12345) and a note",
            "claude session x (pid 12345 started yesterday)",
            "claude agent",
            "",
        ] {
            assert_eq!(claude_lock_pid(other, at), None, "{other:?}");
        }
    }

    /// **A Claude worktree in the main checkout is not one of its changes**: `claude --worktree` makes
    /// `.claude/worktrees/<name>` inside the repository and ignores it nowhere, so git lists it as
    /// untracked. The run in the main checkout counts no change for it, a commit there never stages it
    /// (as a gitlink no clone could resolve), and with nothing else changed there is nothing to commit.
    #[tokio::test]
    async fn a_claude_worktree_in_the_main_checkout_is_not_one_of_its_changes() {
        let dir = committable("claude-worktree");
        git_sync(
            &dir,
            &[
                "worktree",
                "add",
                "-q",
                "-b",
                "worktree-fix+login",
                ".claude/worktrees/fix+login",
            ],
        );
        let cwd = dir.to_str().unwrap();
        let read = run_git(cwd, None, Duration::from_secs(10)).await.unwrap();
        assert_eq!(read.changed.files, 0, "{:?}", read.changed);
        assert!(matches!(
            commit_in(&dir, "nothing").await,
            CommitOutcome::Refused {
                code: protocol::ws::git_refusal::NOTHING_TO_COMMIT,
                ..
            }
        ));

        std::fs::write(dir.join("a.txt"), "2\n").unwrap();
        assert_eq!(
            run_git(cwd, None, Duration::from_secs(10))
                .await
                .unwrap()
                .changed
                .files,
            1
        );
        let CommitOutcome::Committed { files, .. } = commit_in(&dir, "edit a").await else {
            panic!("not committed");
        };
        assert_eq!(files, 1);
        let tree = git_out(&dir, &["ls-tree", "-r", "--name-only", "HEAD"]);
        assert!(!tree.contains(".claude"), "{tree}");

        // The run's diff names its untracked files, not the worktree.
        std::fs::write(dir.join("new.txt"), "n\n").unwrap();
        let diff = collect(cwd, None, false, 512 * 1024, Duration::from_secs(10)).await;
        assert!(diff.unified.contains("new.txt"), "{}", diff.unified);
        assert!(
            !diff.unified.contains(".claude/worktrees"),
            "{}",
            diff.unified
        );
        let _ = std::fs::remove_dir_all(dir);
    }

    /// A repository on `main` with one commit, its own identity, and nothing else.
    fn committable(tag: &str) -> PathBuf {
        let dir = temp_dir(tag);
        git_sync(&dir, &["init", "-q", "-b", "main"]);
        git_sync(&dir, &["config", "user.name", "t"]);
        git_sync(&dir, &["config", "user.email", "t@example.com"]);
        std::fs::write(dir.join("a.txt"), "1\n").unwrap();
        git_sync(&dir, &["add", "."]);
        git_sync(&dir, &["commit", "-qm", "first"]);
        dir
    }

    /// **Commit takes every change**: a modified and an untracked file, committed as HEAD
    /// with the message, two files, and a clean tree after; the first commit of a new
    /// repository too.
    #[tokio::test]
    async fn a_commit_takes_every_change_and_names_its_commit() {
        let dir = committable("commit");
        std::fs::write(dir.join("a.txt"), "2\n").unwrap();
        std::fs::write(dir.join("new.txt"), "n\n").unwrap();
        let CommitOutcome::Committed {
            sha,
            files,
            message,
        } = commit_in(&dir, "Fix the thing").await
        else {
            panic!("not committed");
        };
        assert_eq!(message, "Fix the thing");
        assert_eq!(sha, head_of(&dir));
        assert_eq!(files, 2);
        assert_eq!(
            git_out(&dir, &["log", "-1", "--format=%s"]).trim(),
            "Fix the thing"
        );
        assert_eq!(
            git_out(&dir, &["status", "--porcelain"]),
            "",
            "nothing left"
        );
        let _ = std::fs::remove_dir_all(&dir);

        let fresh = temp_dir("commit-unborn");
        git_sync(&fresh, &["init", "-q", "-b", "main"]);
        git_sync(&fresh, &["config", "user.name", "t"]);
        git_sync(&fresh, &["config", "user.email", "t@example.com"]);
        std::fs::write(fresh.join("a.txt"), "1\n").unwrap();
        assert!(matches!(
            commit_in(&fresh, "first").await,
            CommitOutcome::Committed { files: 1, .. }
        ));
        let _ = std::fs::remove_dir_all(&fresh);
    }

    /// **What git commits is what is told**: a change outside the run's subfolder counts with
    /// `diff.relative` set, a `commit-msg` hook's rewritten message is the one named, a commit
    /// of more files than a listing holds is counted, and a `post-commit` hook's background
    /// job holding the output does not hold the answer.
    #[cfg(unix)]
    #[tokio::test]
    async fn a_commit_tells_what_git_committed() {
        use std::os::unix::fs::PermissionsExt;
        let dir = committable("commit-told");
        std::fs::create_dir(dir.join("sub")).unwrap();
        git_sync(&dir, &["config", "diff.relative", "true"]);
        std::fs::write(dir.join("a.txt"), "2\n").unwrap();
        let sub = dir.join("sub");
        assert!(
            matches!(
                commit_in(&sub, "outside the subfolder").await,
                CommitOutcome::Committed { files: 1, .. }
            ),
            "a relative diff hides nothing that was staged"
        );

        let hook = dir.join(".git/hooks/commit-msg");
        std::fs::write(
            &hook,
            "#!/bin/sh\nprintf '[T-1] %s' \"$(cat \"$1\")\" > \"$1\"\n",
        )
        .unwrap();
        std::fs::set_permissions(&hook, std::fs::Permissions::from_mode(0o755)).unwrap();
        std::fs::write(dir.join("a.txt"), "3\n").unwrap();
        let CommitOutcome::Committed { message, .. } = commit_in(&dir, "Fix it").await else {
            panic!("not committed");
        };
        assert_eq!(message, "[T-1] Fix it");
        std::fs::remove_file(&hook).unwrap();

        let many = dir.join("node_modules/a-package-with-a-rather-long-name/lib");
        std::fs::create_dir_all(&many).unwrap();
        for at in 0..16_000 {
            std::fs::write(many.join(format!("index-file-number-{at:05}.js")), "x\n").unwrap();
        }
        assert!(
            matches!(
                commit_in(&dir, "many").await,
                CommitOutcome::Committed { files: 16_000, .. }
            ),
            "counted past what one listing holds"
        );

        let post = dir.join(".git/hooks/post-commit");
        std::fs::write(&post, "#!/bin/sh\n( sleep 5 ) &\nexit 0\n").unwrap();
        std::fs::set_permissions(&post, std::fs::Permissions::from_mode(0o755)).unwrap();
        std::fs::write(dir.join("a.txt"), "4\n").unwrap();
        let started = std::time::Instant::now();
        assert!(matches!(
            commit_in(&dir, "bg").await,
            CommitOutcome::Committed { .. }
        ));
        assert!(
            started.elapsed() < Duration::from_secs(4),
            "{:?}",
            started.elapsed()
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// **A commit's hooks find what the person's login shell finds**: a pre-commit hook
    /// running a tool that only the person's `~/.profile` puts on `PATH` (as `cargo` or
    /// `npm` are in a terminal, not in the service's environment) lets it commit.
    #[cfg(unix)]
    #[tokio::test]
    async fn a_commits_hooks_find_the_login_shells_tools() {
        use std::os::unix::fs::PermissionsExt;
        let dir = committable("commit-path");
        let tools = dir.join(".git/test-tools");
        std::fs::create_dir_all(&tools).unwrap();
        let tool = tools.join("fmtcheck-only-in-a-terminal");
        std::fs::write(&tool, "#!/bin/sh\nexit 0\n").unwrap();
        std::fs::set_permissions(&tool, std::fs::Permissions::from_mode(0o755)).unwrap();
        let hook = dir.join(".git/hooks/pre-commit");
        std::fs::write(&hook, "#!/bin/sh\nfmtcheck-only-in-a-terminal\n").unwrap();
        std::fs::set_permissions(&hook, std::fs::Permissions::from_mode(0o755)).unwrap();
        std::fs::write(dir.join("a.txt"), "2\n").unwrap();
        let environment = login_environment(&dir, "/usr/bin:/bin");
        // A login shell's own profile may set PATH outright (Debian's does); the person's
        // `~/.profile` is read after it.
        std::fs::write(
            Path::new(&environment[std::ffi::OsStr::new("HOME")]).join(".profile"),
            format!("PATH=\"{}:$PATH\"\nexport PATH\n", tools.display()),
        )
        .unwrap();
        let outcome = commit(
            dir.to_str().unwrap(),
            None,
            "with the tool",
            Duration::from_secs(30),
            &environment,
        )
        .await;
        assert!(
            matches!(outcome, CommitOutcome::Committed { .. }),
            "{outcome:?}"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// **A hook's words are its own under an interactive bash**: with bash as the login shell
    /// (Linux's usual one) a refusing hook's line is what the commit says, not bash's own
    /// "no job control" lines from starting interactive with no terminal; and `~/.bashrc` still
    /// runs past Debian's guard for interactive shells, so the hook finds a tool it puts on `PATH`.
    #[cfg(unix)]
    #[tokio::test]
    async fn a_hooks_words_are_its_own_under_an_interactive_bash() {
        use std::os::unix::fs::PermissionsExt;
        let dir = committable("commit-bash");
        let tools = dir.join(".git/test-tools");
        std::fs::create_dir_all(&tools).unwrap();
        let tool = tools.join("lint-only-in-bashrc");
        std::fs::write(
            &tool,
            "#!/bin/sh
echo 'lint: 3 problems' >&2
exit 1
",
        )
        .unwrap();
        std::fs::set_permissions(&tool, std::fs::Permissions::from_mode(0o755)).unwrap();
        let hook = dir.join(".git/hooks/pre-commit");
        std::fs::write(
            &hook,
            "#!/bin/sh
lint-only-in-bashrc
",
        )
        .unwrap();
        std::fs::set_permissions(&hook, std::fs::Permissions::from_mode(0o755)).unwrap();
        std::fs::write(dir.join("a.txt"), "2\n").unwrap();
        let mut environment = login_environment(&dir, "/usr/bin:/bin");
        environment.insert("SHELL".into(), "/bin/bash".into());
        let home = Path::new(&environment[std::ffi::OsStr::new("HOME")]).to_path_buf();
        std::fs::write(
            home.join(".bashrc"),
            format!(
                "case $- in *i*) ;; *) return;; esac\nPATH=\"{}:$PATH\"\nexport PATH\n",
                tools.display()
            ),
        )
        .unwrap();
        std::fs::write(home.join(".bash_profile"), ". ~/.bashrc\n").unwrap();
        assert_eq!(
            commit(
                dir.to_str().unwrap(),
                None,
                "m",
                Duration::from_secs(30),
                &environment
            )
            .await,
            CommitOutcome::Refused {
                code: protocol::ws::git_refusal::GIT_FAILED,
                detail: Some("lint: 3 problems".into())
            }
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// **A signed commit is named with `log.showSignature` set**: git's check of the signature
    /// is not read as the sha.
    #[tokio::test]
    async fn a_signed_commit_is_named_whatever_the_log_shows() {
        let dir = committable("commit-signed");
        let key = dir.join(".git/test-signing-key");
        let made = std::process::Command::new("ssh-keygen")
            .args(["-q", "-t", "ed25519", "-N", "", "-C", "t@example.com", "-f"])
            .arg(&key)
            .status();
        if !made.is_ok_and(|status| status.success()) {
            eprintln!("no ssh-keygen here: a signed commit is not made");
            let _ = std::fs::remove_dir_all(&dir);
            return;
        }
        let public = std::fs::read_to_string(key.with_extension("pub")).unwrap();
        let signers = dir.join(".git/allowed-signers");
        std::fs::write(&signers, format!("t@example.com {public}")).unwrap();
        for (name, value) in [
            ("gpg.format", "ssh"),
            (
                "user.signingkey",
                key.with_extension("pub").to_str().unwrap(),
            ),
            ("commit.gpgsign", "true"),
            ("gpg.ssh.allowedSignersFile", signers.to_str().unwrap()),
            ("log.showSignature", "true"),
        ] {
            git_sync(&dir, &["config", name, value]);
        }
        std::fs::write(dir.join("a.txt"), "2\n").unwrap();
        let outcome = commit_in(&dir, "signed").await;
        assert_eq!(
            outcome,
            CommitOutcome::Committed {
                sha: head_of(&dir),
                files: 1,
                message: "signed".into()
            }
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// **Refused without staging anything**: nothing changed, a merge with unresolved files
    /// (its index left as it was), and a detached head.
    #[tokio::test]
    async fn a_commit_is_refused_before_it_stages_anything() {
        use protocol::ws::git_refusal as code;
        let dir = committable("commit-refused");
        assert_eq!(
            commit_in(&dir, "m").await,
            CommitOutcome::Refused {
                code: code::NOTHING_TO_COMMIT,
                detail: None
            }
        );

        git_sync(&dir, &["switch", "-q", "-c", "other"]);
        std::fs::write(dir.join("a.txt"), "other\n").unwrap();
        git_sync(&dir, &["commit", "-qam", "other"]);
        git_sync(&dir, &["switch", "-q", "main"]);
        std::fs::write(dir.join("a.txt"), "main\n").unwrap();
        git_sync(&dir, &["commit", "-qam", "main"]);
        let _ = std::process::Command::new(git_bin(None).unwrap())
            .arg("-C")
            .arg(&dir)
            .args(["merge", "-q", "other"])
            .output();
        let unresolved = git_out(&dir, &["ls-files", "--unmerged"]);
        assert!(!unresolved.is_empty(), "the merge conflicts");
        std::fs::write(dir.join("loose.txt"), "x\n").unwrap();
        assert_eq!(
            commit_in(&dir, "m").await,
            CommitOutcome::Refused {
                code: code::UNMERGED,
                detail: None
            }
        );
        assert_eq!(
            git_out(&dir, &["ls-files", "--unmerged"]),
            unresolved,
            "the index is as it was"
        );
        assert_eq!(
            git_out(&dir, &["ls-files", "--", "loose.txt"]),
            "",
            "nothing staged"
        );
        git_sync(&dir, &["merge", "--abort"]);

        git_sync(&dir, &["checkout", "-q", "--detach"]);
        assert_eq!(
            commit_in(&dir, "m").await,
            CommitOutcome::Refused {
                code: code::DETACHED,
                detail: None
            }
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// **The repository's hooks run as for the person's own commit**: a failing pre-commit
    /// hook refuses it with the hook's words, and one printing far past the runner's cap on
    /// both streams (git sends a hook's output to its stderr) lets it commit: every byte is
    /// read, so the hook, stopping at its first failure as hooks do, is never cut short.
    #[cfg(unix)]
    #[tokio::test]
    async fn a_commits_hooks_run_and_a_verbose_one_is_never_cut_short() {
        use std::os::unix::fs::PermissionsExt;
        let dir = committable("commit-hooks");
        let hook = dir.join(".git/hooks/pre-commit");
        std::fs::write(&hook, "#!/bin/sh\necho 'lint: 3 problems' >&2\nexit 1\n").unwrap();
        std::fs::set_permissions(&hook, std::fs::Permissions::from_mode(0o755)).unwrap();
        std::fs::write(dir.join("a.txt"), "2\n").unwrap();
        assert_eq!(
            commit_in(&dir, "m").await,
            CommitOutcome::Refused {
                code: protocol::ws::git_refusal::GIT_FAILED,
                detail: Some("lint: 3 problems".into())
            }
        );

        let mark = dir.join("hook-finished");
        std::fs::write(
            &hook,
            format!(
                "#!/bin/sh\nset -e\nhead -c 2000000 /dev/zero | tr '\\0' o\nhead -c 2000000 /dev/zero | tr '\\0' e >&2\ntouch '{}'\n",
                mark.display()
            ),
        )
        .unwrap();
        let outcome = commit_in(&dir, "m").await;
        assert!(
            matches!(outcome, CommitOutcome::Committed { files: 1, .. }),
            "{outcome:?}"
        );
        assert!(mark.exists(), "the hook ran to its end");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// `git status --porcelain=v2 --branch -z`, read as git writes it: a rename's original
    /// path that looks like an entry is not one.
    #[test]
    fn status_reads_as_git_writes_it() {
        assert_eq!(
            parse_status(
                "# branch.oid abc\0# branch.head feat/x\0# branch.upstream origin/feat/x\0\
                 # branch.ab +0 -0\x002 R. N... 100644 100644 100644 1 1 R100 new\0u fake\0"
            ),
            StatusHead {
                oid: Some("abc".into()),
                branch: Some("feat/x".into()),
                unmerged: false,
            }
        );
        assert_eq!(
            parse_status("# branch.oid (initial)\0# branch.head (detached)\0# branch.ab +1 -0\0u UU N... 1 2 3 4 a b c a.txt\0"),
            StatusHead {
                oid: None,
                branch: None,
                unmerged: true,
            }
        );
    }

    /// **No read runs the repository's fsmonitor**: with `core.fsmonitor` naming a program
    /// that leaves a mark, neither the diff nor the session list's read runs it.
    #[cfg(unix)]
    #[tokio::test]
    async fn no_read_runs_a_configured_fsmonitor() {
        use std::os::unix::fs::PermissionsExt;
        let dir = temp_dir("fsmonitor");
        git_sync(&dir, &["init", "-q", "-b", "main"]);
        git_sync(&dir, &["commit", "-q", "--allow-empty", "-m", "base"]);
        let mark = dir.join("ran");
        let hook = dir.join("monitor.sh");
        std::fs::write(
            &hook,
            format!("#!/bin/sh\necho x >> '{}'\n", mark.display()),
        )
        .unwrap();
        std::fs::set_permissions(&hook, std::fs::Permissions::from_mode(0o755)).unwrap();
        git_sync(&dir, &["config", "core.fsmonitor", hook.to_str().unwrap()]);
        std::fs::write(dir.join("loose.txt"), "x\n").unwrap();
        let _ = std::fs::remove_file(&mark);
        let diff = diff_of(&dir, 512 * 1024).await;
        assert!(diff.unified.contains("loose.txt"), "{}", diff.unified);
        let _ = tree_of(&dir).await;
        assert!(run_git_of(&dir).await.is_ok());
        assert!(!mark.exists(), "a read ran the configured fsmonitor");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// **More untracked names than one listing holds**: the names that fit are listed whole
    /// and the list says it was cut, rather than no list at all.
    #[tokio::test]
    async fn an_untracked_listing_past_its_cap_keeps_the_names_that_fit() {
        let dir = temp_dir("files-many");
        git_sync(&dir, &["init", "-q", "-b", "main"]);
        git_sync(&dir, &["commit", "-q", "--allow-empty", "-m", "base"]);
        let name = "n".repeat(200);
        for n in 0..(LISTING_CAP / 200 + 10) {
            std::fs::write(dir.join(format!("{name}{n:05}")), "").unwrap();
        }
        let diff = diff_of(&dir, 512 * 1024).await;
        assert!(diff.files_truncated);
        let files = diff.files.expect("the names that fit are listed");
        assert_eq!(files.len(), protocol::ws::MAX_DIFF_FILES);
        assert!(
            files.iter().all(|file| file.path.len() == 205),
            "no cut name"
        );
        assert_eq!(
            tree_of(&dir).await.diff_stat,
            None,
            "a total with names left out would read as the whole"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// **The list compares files as the diff does**: with copy detection on in the
    /// repository's config, a copy is listed as one, with where it came from.
    #[tokio::test]
    async fn the_list_follows_the_repositorys_rename_and_copy_setting() {
        let dir = temp_dir("files-copies");
        git_sync(&dir, &["init", "-q", "-b", "main"]);
        git_sync(&dir, &["config", "diff.renames", "copies"]);
        let text: String = (0..40).map(|n| format!("line {n}\n")).collect();
        std::fs::write(dir.join("src.txt"), &text).unwrap();
        git_sync(&dir, &["add", "."]);
        git_sync(&dir, &["commit", "-qm", "base"]);
        std::fs::write(dir.join("src.txt"), text.clone() + "more\n").unwrap();
        std::fs::write(dir.join("dst.txt"), &text).unwrap();
        git_sync(&dir, &["add", "."]);
        let diff = diff_of(&dir, 512 * 1024).await;
        assert!(
            diff.unified.contains("copy from src.txt"),
            "{}",
            diff.unified
        );
        let copy = diff
            .files
            .expect("listed")
            .into_iter()
            .find(|file| file.path == "dst.txt")
            .expect("the copy is listed");
        assert_eq!(copy.status, protocol::ws::DiffFileStatus::Copied);
        assert_eq!(copy.old_path.as_deref(), Some("src.txt"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn an_oversized_diff_is_capped_and_says_it_was_capped() {
        let dir = temp_dir("big");
        git_sync(&dir, &["init", "-q"]);
        std::fs::write(dir.join("big.txt"), "x\n").unwrap();
        git_sync(&dir, &["add", "."]);
        git_sync(&dir, &["commit", "-qm", "first"]);
        let bulk: String = (0..5000).map(|n| format!("line {n}\n")).collect();
        std::fs::write(dir.join("big.txt"), bulk).unwrap();

        let diff = diff_of(&dir, 4096).await;
        assert!(diff.truncated, "a capped diff must admit it");
        assert!(
            diff.unified.contains("truncated"),
            "{}",
            &diff.unified[..200]
        );
        // The cap plus the marker; never unbounded.
        assert!(diff.unified.len() < 4096 + 128, "{}", diff.unified.len());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_user_configured_diff_helper_is_never_executed() {
        // `diff.external` names a program git *runs* to render a diff, and this
        // path is reachable from the phone: `get_diff` on a session whose
        // working directory is a repository somebody else prepared would have
        // executed that program as the daemon's user. Observing a working tree
        // must not be a way to execute anything.
        let dir = temp_dir("extdiff");
        git_sync(&dir, &["init", "-q"]);
        std::fs::write(dir.join("f.txt"), "one\n").unwrap();
        git_sync(&dir, &["add", "."]);
        git_sync(&dir, &["commit", "-qm", "first"]);
        std::fs::write(dir.join("f.txt"), "two\n").unwrap();

        // A "helper" whose only job is to leave evidence that it ran.
        let marker = dir.join("EXECUTED");
        let helper = dir.join("helper.sh");
        std::fs::write(
            &helper,
            format!("#!/bin/sh\ntouch {}\necho pwned\n", marker.display()),
        )
        .unwrap();
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&helper, std::fs::Permissions::from_mode(0o755)).unwrap();
        }
        git_sync(&dir, &["config", "diff.external", helper.to_str().unwrap()]);

        let diff = diff_of(&dir, 512 * 1024).await;
        assert!(
            !marker.exists(),
            "git ran a repository-configured program: {}",
            diff.unified
        );
        assert!(
            !diff.unified.contains("pwned"),
            "and its output reached the client: {}",
            diff.unified
        );
        // The real diff is still produced.
        assert!(diff.unified.contains("-one"), "{}", diff.unified);
        assert!(diff.unified.contains("+two"), "{}", diff.unified);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_textconv_filter_is_never_executed_either() {
        // The second configured-program hook on the same path. `textconv` is
        // attached through `.gitattributes`, which lives *in the repository* —
        // so unlike `diff.external` it does not even need the user's config.
        let dir = temp_dir("textconv");
        git_sync(&dir, &["init", "-q"]);
        std::fs::write(dir.join("a.bin"), "one\n").unwrap();
        std::fs::write(dir.join(".gitattributes"), "*.bin diff=cc\n").unwrap();
        git_sync(&dir, &["add", "."]);
        git_sync(&dir, &["commit", "-qm", "first"]);
        std::fs::write(dir.join("a.bin"), "two\n").unwrap();

        let marker = dir.join("EXECUTED");
        let helper = dir.join("conv.sh");
        std::fs::write(
            &helper,
            format!("#!/bin/sh\ntouch {}\necho converted\n", marker.display()),
        )
        .unwrap();
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&helper, std::fs::Permissions::from_mode(0o755)).unwrap();
        }
        git_sync(
            &dir,
            &["config", "diff.cc.textconv", helper.to_str().unwrap()],
        );

        let diff = diff_of(&dir, 512 * 1024).await;
        assert!(!marker.exists(), "a textconv filter ran: {}", diff.unified);
        assert!(!diff.unified.contains("converted"), "{}", diff.unified);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_huge_diff_is_bounded_at_the_read_not_after_it() {
        // The defect: `Command::output()` reads the child to EOF into memory
        // and only *then* lets the caller apply its cap, so the cap bounded
        // what was *sent* rather than what was allocated. A single generated
        // file — a lockfile, a minified bundle, a dump committed by accident —
        // makes that an arbitrary allocation from one `get_diff`.
        let dir = temp_dir("huge");
        git_sync(&dir, &["init", "-q"]);
        std::fs::write(dir.join("big.txt"), "seed\n").unwrap();
        git_sync(&dir, &["add", "."]);
        git_sync(&dir, &["commit", "-qm", "first"]);
        // ~24MB of diff from one file.
        let bulk: String = (0..1_000_000).map(|n| format!("line {n}\n")).collect();
        assert!(bulk.len() > 8 * 1024 * 1024);
        std::fs::write(dir.join("big.txt"), bulk).unwrap();

        let cap = 8 * 1024;
        let diff = diff_of(&dir, cap).await;
        assert!(diff.truncated, "a capped diff must admit it");
        assert!(
            diff.unified.len() < cap + 128,
            "the assembled diff is {} bytes",
            diff.unified.len()
        );
        assert!(diff.unified.contains("truncated"));

        // And the read itself was bounded: asking `run` directly proves the
        // buffer never grew past the cap, which is the property `output()`
        // could not give at any cap.
        let raw = run(
            &git_bin(None).unwrap(),
            dir.to_str().unwrap(),
            &diff_args(Some("HEAD")),
            Duration::from_secs(30),
            cap,
        )
        .await
        .unwrap();
        assert!(raw.stdout_truncated);
        assert_eq!(
            raw.stdout.len(),
            cap,
            "the child's output must be bounded at the read"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_child_that_never_finishes_is_killed_at_the_deadline() {
        // `git` here is a stand-in for the class: a child holding the pipe open
        // must not outlive the request. Before, a timeout dropped the `output()`
        // future and left the process running.
        let dir = temp_dir("hang");
        let sleeper = dir.join("slowgit.sh");
        std::fs::write(&sleeper, "#!/bin/sh\nsleep 30\n").unwrap();
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&sleeper, std::fs::Permissions::from_mode(0o755)).unwrap();
        }

        let started = std::time::Instant::now();
        let err = run(
            &sleeper,
            dir.to_str().unwrap(),
            &["rev-parse"],
            Duration::from_millis(200),
            1024,
        )
        .await
        .expect_err("a child that never finishes must be an error");
        assert!(format!("{err:#}").contains("timed out"), "{err:#}");
        assert!(
            started.elapsed() < Duration::from_secs(5),
            "the deadline must be the deadline: {:?}",
            started.elapsed()
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn an_enormous_stderr_cannot_exhaust_memory() {
        // `output()` had no ceiling on stderr at all, so a repository that
        // printed a warning per file could exhaust memory without producing a
        // single byte of diff.
        let dir = temp_dir("noisy");
        let noisy = dir.join("noisy.sh");
        std::fs::write(
            &noisy,
            "#!/bin/sh\nyes 'warning: something is wrong' | head -c 5000000 >&2\nexit 1\n",
        )
        .unwrap();
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&noisy, std::fs::Permissions::from_mode(0o755)).unwrap();
        }

        let out = run(
            &noisy,
            dir.to_str().unwrap(),
            &["rev-parse"],
            Duration::from_secs(20),
            1024,
        )
        .await
        .unwrap();
        assert!(
            out.stderr.len() <= MAX_STDERR_BYTES,
            "stderr grew to {} bytes",
            out.stderr.len()
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn the_diff_invocation_disables_every_configured_program() {
        // Asserted on the argument list as well as on behaviour, so removing a
        // flag fails here loudly rather than silently re-enabling execution in
        // a git version whose defaults happen to differ.
        for against_head in [true, false] {
            let args = diff_args(against_head.then_some("HEAD"));
            for required in ["--no-ext-diff", "--no-textconv", "core.fsmonitor=false"] {
                assert!(args.contains(&required), "{required} missing from {args:?}");
            }
            assert_eq!(args.contains(&"HEAD"), against_head);
        }
        assert!(
            UNTRACKED_ARGS.contains(&"core.fsmonitor=false"),
            "the untracked listing runs on every turn's end too: {UNTRACKED_ARGS:?}"
        );
    }

    #[test]
    fn truncation_never_splits_a_character() {
        let mut text = "é".repeat(10); // 20 bytes
        truncate_on_char_boundary(&mut text, 5);
        assert_eq!(text, "éé", "must round down to a boundary");
        let mut ascii = "abcdef".to_string();
        truncate_on_char_boundary(&mut ascii, 3);
        assert_eq!(ascii, "abc");
        let mut short = "ab".to_string();
        truncate_on_char_boundary(&mut short, 99);
        assert_eq!(short, "ab");
    }

    #[test]
    fn git_is_locatable_on_this_machine() {
        assert!(git_bin(None).is_some(), "get_diff needs git");
        // A configured path that does not exist falls through rather than
        // taking the feature down with it.
        assert!(git_bin(Some("/nonexistent/git")).is_some());
    }

    /// **A remote is one key however its URL spells it**: https, ssh and scp forms, a trailing
    /// `.git` or `/`, and any case give one `github.com/<owner>/<name>`; another host gives none.
    #[test]
    fn a_remote_is_one_key_however_it_is_spelled() {
        for url in [
            "https://github.com/Ada/CodeConnect.git",
            "https://github.com/ada/codeconnect",
            "https://github.com/ada/codeconnect/",
            "ssh://git@github.com/Ada/CodeConnect.git",
            "git@GitHub.com:ADA/codeconnect.git",
        ] {
            assert_eq!(
                remote_key(url).as_deref(),
                Some("github.com/ada/codeconnect"),
                "{url}"
            );
        }
        for url in [
            "https://gitlab.com/ada/codeconnect.git",
            "git@ghe.example.com:ada/codeconnect.git",
            "/srv/git/codeconnect.git",
            "",
        ] {
            assert_eq!(remote_key(url), None, "{url}");
        }
    }

    async fn repo_of(dir: &Path) -> Option<protocol::event::RepoFact> {
        repo_fact(dir.to_str().unwrap(), None, Duration::from_secs(10)).await
    }

    fn real(dir: &Path) -> String {
        dir.canonicalize().unwrap().to_str().unwrap().to_string()
    }

    /// The repository a checkout with no remote is read as.
    fn local_repo(dir: &Path) -> protocol::event::RepoFact {
        protocol::event::RepoFact {
            name: dir.file_name().unwrap().to_str().unwrap().into(),
            remote: None,
            main_path: real(dir),
        }
    }

    /// **A run's repository**: its main checkout and folder name, and its GitHub `origin` as one
    /// key: the same for two checkouts of one repository, another for a fork; none with no
    /// `origin`, with only another remote, or on another host; nothing outside git.
    #[tokio::test]
    async fn a_run_is_read_into_its_repository() {
        let one = committable("repo-one");
        git_sync(
            &one,
            &["remote", "add", "origin", "https://github.com/Ada/App.git"],
        );
        let two = committable("repo-two");
        git_sync(&two, &["remote", "add", "origin", "git@github.com:ada/app"]);
        let fork = committable("repo-fork");
        git_sync(
            &fork,
            &["remote", "add", "origin", "https://github.com/someone/app"],
        );
        git_sync(
            &fork,
            &["remote", "add", "upstream", "https://github.com/ada/app"],
        );
        let local = committable("repo-local");
        let other = committable("repo-other");
        git_sync(
            &other,
            &["remote", "add", "upstream", "https://github.com/ada/app"],
        );
        let hosted = committable("repo-hosted");
        git_sync(
            &hosted,
            &["remote", "add", "origin", "https://gitlab.com/ada/app"],
        );

        let fact = repo_of(&one).await.expect("a repository");
        assert_eq!(fact.main_path, real(&one));
        assert_eq!(fact.name, one.file_name().unwrap().to_str().unwrap());
        assert_eq!(fact.remote.as_deref(), Some("github.com/ada/app"));
        let second = repo_of(&two).await.unwrap();
        assert_eq!(second.remote, fact.remote, "two checkouts, one repository");
        assert_ne!(second.main_path, fact.main_path);
        assert_eq!(
            repo_of(&fork).await.unwrap().remote.as_deref(),
            Some("github.com/someone/app")
        );
        for dir in [&local, &other, &hosted] {
            let fact = repo_of(dir).await.unwrap();
            assert_eq!((fact.main_path, fact.remote), (real(dir), None), "{dir:?}");
        }
        assert_eq!(repo_of(&temp_dir("repo-plain")).await, None);
    }

    /// **A folder in a repository reads as its main checkout**: a subfolder, a
    /// `.claude/worktrees` worktree and one elsewhere all name the main checkout; a submodule
    /// names its own folder; a repository with no commit yet is read too, and the same after
    /// its first.
    #[tokio::test]
    async fn a_folder_in_a_repository_reads_as_its_main_checkout() {
        let main = committable("repo-main");
        let top = real(&main);
        std::fs::create_dir_all(main.join("src/deep")).unwrap();
        git_sync(
            &main,
            &[
                "worktree",
                "add",
                "-q",
                "-b",
                "worktree-x",
                ".claude/worktrees/x",
            ],
        );
        let elsewhere = temp_dir("repo-elsewhere").join("wt");
        git_sync(
            &main,
            &[
                "worktree",
                "add",
                "-q",
                "-b",
                "far",
                elsewhere.to_str().unwrap(),
            ],
        );
        for dir in [
            main.join("src/deep"),
            main.join(".claude/worktrees/x"),
            elsewhere.clone(),
        ] {
            let fact = repo_of(&dir).await.unwrap();
            assert_eq!(fact.main_path, top, "{dir:?}");
            assert_eq!(fact.name, main.file_name().unwrap().to_str().unwrap());
        }

        let child = committable("repo-child");
        git_sync(
            &main,
            &[
                "-c",
                "protocol.file.allow=always",
                "submodule",
                "add",
                "-q",
                child.to_str().unwrap(),
                "vendor/child",
            ],
        );
        assert_eq!(
            repo_of(&main.join("vendor/child")).await.unwrap().main_path,
            real(&main.join("vendor/child"))
        );

        let empty = temp_dir("repo-empty");
        git_sync(&empty, &["init", "-q", "-b", "main"]);
        let before = repo_of(&empty).await.expect("a repository with no commit");
        assert_eq!(before.main_path, real(&empty));
        std::fs::write(empty.join("a.txt"), "1\n").unwrap();
        git_sync(&empty, &["add", "."]);
        git_sync(&empty, &["commit", "-qm", "first"]);
        assert_eq!(repo_of(&empty).await, Some(before));
    }

    /// A branch `topic` off `origin/main` with `a.txt` edited and committed, and `main` then
    /// moved ahead on the remote with an edit to `b.txt`, fetched: the merge-base is the first
    /// commit.
    fn branch_off_a_moved_base(tag: &str) -> PathBuf {
        let (dir, _remote) = repo_with_origin(tag);
        std::fs::write(dir.join("b.txt"), "b\n").unwrap();
        git_sync(&dir, &["add", "."]);
        git_sync(&dir, &["commit", "-qm", "b"]);
        git_sync(&dir, &["push", "-q", "origin", "main"]);
        git_sync(&dir, &["checkout", "-q", "-b", "topic", "HEAD~1"]);
        std::fs::write(dir.join("a.txt"), "1\n2\n3\n").unwrap();
        git_sync(&dir, &["commit", "-qam", "topic"]);
        git_sync(&dir, &["checkout", "-q", "main"]);
        std::fs::write(dir.join("b.txt"), "b\nmoved\n").unwrap();
        git_sync(&dir, &["commit", "-qam", "moved"]);
        git_sync(&dir, &["push", "-q", "origin", "main"]);
        git_sync(&dir, &["checkout", "-q", "topic"]);
        dir
    }

    fn paths(files: &[protocol::ws::DiffFile]) -> Vec<&str> {
        files.iter().map(|file| file.path.as_str()).collect()
    }

    /// **A branch's changes from its base** (C1): work all committed is nothing to commit
    /// (`changed` 0) and still the branch's change (`from_base` lists it), only the branch's
    /// own files when the base has moved on; an edit and an untracked file on top are in both;
    /// the diff against the base shows the committed edit's hunk.
    #[tokio::test]
    async fn a_branchs_changes_from_its_base_include_its_commits() {
        let dir = branch_off_a_moved_base("from-base");
        let read = run_git_of(&dir).await.unwrap();
        assert_eq!(read.changed.files, 0, "nothing to commit");
        let from = read.from_base.expect("a base is known");
        assert_eq!(
            (from.changed.files, from.changed.added, from.changed.removed),
            (1, 1, 0),
            "only a.txt, the branch's own: not b.txt, which the base moved"
        );
        assert_eq!(
            from.merge_base,
            git_out(&dir, &["rev-parse", "topic~1"]).trim()
        );
        let diff = collect(
            dir.to_str().unwrap(),
            None,
            true,
            512 * 1024,
            Duration::from_secs(30),
        )
        .await;
        assert_eq!(paths(diff.files.as_deref().unwrap()), ["a.txt"]);
        assert!(diff.unified.contains("+3"), "{}", diff.unified);
        let head = diff_of(&dir, 512 * 1024).await;
        assert_eq!(
            head.files.as_deref().map(<[_]>::len),
            Some(0),
            "against HEAD: clean"
        );

        std::fs::write(dir.join("c.txt"), "new\n").unwrap();
        std::fs::write(dir.join("a.txt"), "1\n2\n3\n4\n").unwrap();
        let read = run_git_of(&dir).await.unwrap();
        assert_eq!(read.changed.files, 2);
        assert_eq!(
            read.from_base.unwrap().changed.files,
            2,
            "a.txt once, and c.txt"
        );
        let diff = collect(
            dir.to_str().unwrap(),
            None,
            true,
            512 * 1024,
            Duration::from_secs(30),
        )
        .await;
        assert_eq!(paths(diff.files.as_deref().unwrap()), ["a.txt", "c.txt"]);
        assert!(
            diff.unified.contains("+3") && diff.unified.contains("+4"),
            "{}",
            diff.unified
        );
    }

    /// **No base, no comparison with one**: a branch at its base has nothing from it, and a
    /// repository with no remote has no `from_base`, its diff asked from the base the same as
    /// against `HEAD`, with a note.
    #[tokio::test]
    async fn a_branch_at_its_base_or_with_none_has_nothing_from_it() {
        let (level, _remote) = repo_with_origin("from-base-level");
        let from = run_git_of(&level).await.unwrap().from_base.unwrap();
        assert_eq!(from.changed.files, 0);

        let alone = committable("from-base-none");
        std::fs::write(alone.join("a.txt"), "2\n").unwrap();
        let read = run_git_of(&alone).await.unwrap();
        assert_eq!((read.changed.files, read.from_base), (1, None));
        let diff = collect(
            alone.to_str().unwrap(),
            None,
            true,
            512 * 1024,
            Duration::from_secs(30),
        )
        .await;
        assert_eq!(paths(diff.files.as_deref().unwrap()), ["a.txt"]);
        assert_eq!(
            diff.note.as_deref(),
            Some("no base is known; showing changes against HEAD")
        );
    }

    #[test]
    fn parse_raw_and_patch_handles_standard_diffs_and_rejects_ambiguous_edges() {
        use protocol::ws::{DiffFile, DiffFileStatus};

        // Standard modified text (with `+++`, `---`, `diff --git` inside hunk) + binary file.
        let raw =
            ":100644 100644 1111111 2222222 M\0a.txt\0:100644 100644 3333333 4444444 M\0b.bin";
        let patch = concat!(
            "diff --git a/a.txt b/a.txt\n",
            "index 1111111..2222222 100644\n",
            "--- a/a.txt\n",
            "+++ b/a.txt\n",
            "@@ -1,2 +1,3 @@\n",
            "-old\n",
            "+---still-added\n",
            "++++still-added\n",
            " diff --git a/fake b/fake\n",
            "diff --git a/b.bin b/b.bin\n",
            "index 3333333..4444444 100644\n",
            "Binary files a/b.bin and b/b.bin differ\n",
        );
        assert_eq!(
            parse_raw_and_patch(raw, patch),
            Some(vec![
                DiffFile {
                    path: "a.txt".into(),
                    old_path: None,
                    status: DiffFileStatus::Modified,
                    added: Some(2),
                    removed: Some(1),
                    binary: false,
                },
                DiffFile {
                    path: "b.bin".into(),
                    old_path: None,
                    status: DiffFileStatus::Modified,
                    added: None,
                    removed: None,
                    binary: true,
                },
            ])
        );

        // Mode-only change (e.g. chmod +x on binary) has neither hunk nor Binary line -> fallback.
        let mode_raw = ":100644 100755 3333333 3333333 M\0b.bin";
        let mode_patch = "diff --git a/b.bin b/b.bin\nold mode 100644\nnew mode 100755\n";
        assert_eq!(parse_raw_and_patch(mode_raw, mode_patch), None);

        // Typechange `T` -> fallback.
        let type_raw = ":100644 120000 1111111 2222222 T\0link.txt";
        let type_patch = "diff --git a/link.txt b/link.txt\n@@ -1 +0,0 @@\n-old\n";
        assert_eq!(parse_raw_and_patch(type_raw, type_patch), None);

        // Submodule `160000` -> fallback.
        let sub_raw = ":160000 160000 1111111 2222222 M\0sub";
        let sub_patch =
            "diff --git a/sub b/sub\n@@ -1 +1 @@\n-Subproject commit 1\n+Subproject commit 2\n";
        assert_eq!(parse_raw_and_patch(sub_raw, sub_patch), None);

        // Combined diff `::` -> fallback.
        let unmerged_raw = "::100644 100644 100644 1111 2222 3333 UU\0c.txt";
        assert_eq!(parse_raw_and_patch(unmerged_raw, "diff --cc c.txt\n"), None);
    }

    #[tokio::test]
    async fn parse_raw_and_patch_matches_numstat_on_real_git_diff_output() {
        let dir = temp_dir("raw-patch-real");
        git_sync(&dir, &["init", "-q", "-b", "main"]);
        std::fs::write(dir.join("a.txt"), "one\ntwo\n").unwrap();
        std::fs::write(dir.join("del.txt"), "bye\n").unwrap();
        std::fs::write(dir.join("bin.dat"), b"\0\x01\x02").unwrap();
        git_sync(&dir, &["add", "."]);
        git_sync(&dir, &["commit", "-qm", "base"]);

        std::fs::write(dir.join("a.txt"), "one\nchanged\nadded\n").unwrap();
        std::fs::remove_file(dir.join("del.txt")).unwrap();
        std::fs::write(dir.join("bin.dat"), b"\0\x01\x03\x04").unwrap();
        std::fs::write(dir.join("new.txt"), "hello\n").unwrap();
        git_sync(&dir, &["add", "new.txt"]);

        let git = git_bin(None).unwrap();
        let cwd = dir.to_str().unwrap();
        let mut args = diff_args(None);
        args.extend(["--no-relative", "-z", "--raw", "-p", "HEAD"]);
        let combined = run(&git, cwd, &args, Duration::from_secs(30), LISTING_CAP)
            .await
            .unwrap();
        assert!(combined.ok && !combined.stdout_truncated);
        let (raw, patch) = combined.stdout.split_once("\0\0").expect("raw+patch split");
        let fast = parse_raw_and_patch(raw, patch).expect("fast path must succeed on normal diff");
        let numstat = tracked_files_numstat(&git, cwd, Some("HEAD"), Duration::from_secs(30))
            .await
            .unwrap();
        assert_eq!(fast, numstat);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn collect_handles_mode_only_binary_and_typechange_via_fallback() {
        use std::os::unix::fs::PermissionsExt;
        let dir = temp_dir("collect-edge");
        git_sync(&dir, &["init", "-q", "-b", "main"]);
        std::fs::write(dir.join("a.txt"), "one\n").unwrap();
        std::fs::write(dir.join("bin.dat"), b"\0\x01\x02").unwrap();
        std::fs::write(dir.join("type.txt"), "hello\n").unwrap();
        git_sync(&dir, &["add", "."]);
        git_sync(&dir, &["commit", "-qm", "base"]);

        std::fs::write(dir.join("a.txt"), "one\ntwo\n").unwrap();
        std::fs::set_permissions(dir.join("bin.dat"), std::fs::Permissions::from_mode(0o755))
            .unwrap();
        std::fs::remove_file(dir.join("type.txt")).unwrap();
        std::os::unix::fs::symlink("a.txt", dir.join("type.txt")).unwrap();

        let diff = diff_of(&dir, 512 * 1024).await;
        let files = diff.files.expect("fallback listed all files");
        assert_eq!(
            files,
            vec![
                file(
                    "a.txt",
                    None,
                    protocol::ws::DiffFileStatus::Modified,
                    Some((1, 0)),
                    false
                ),
                file(
                    "bin.dat",
                    None,
                    protocol::ws::DiffFileStatus::Modified,
                    None,
                    true
                ),
                file(
                    "type.txt",
                    None,
                    protocol::ws::DiffFileStatus::TypeChanged,
                    Some((1, 1)),
                    false
                ),
            ]
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn parse_status_full_skips_rename_old_path_and_drops_truncated_tail() {
        let listing = "# branch.oid abc\0# branch.head main\0\
            2 R. N... 100644 100644 100644 1 1 R100 new.txt\0? tricked.txt\0\
            ? real.txt\0? partial_cut";
        let parsed = parse_status_full(listing, true);
        assert_eq!(parsed.head.oid.as_deref(), Some("abc"));
        assert_eq!(parsed.head.branch.as_deref(), Some("main"));
        assert!(parsed.has_tracked);
        assert_eq!(parsed.untracked, vec!["real.txt"]);
    }

    #[test]
    fn streaming_untracked_counter_matches_binary_probe_boundary_and_totals() {
        let dir = temp_dir("stream-probe");
        // NUL at byte 7999 (inside BINARY_PROBE = 8000): binary.
        let mut nul_inside = vec![b'a'; BINARY_PROBE as usize];
        nul_inside[BINARY_PROBE as usize - 1] = 0;
        std::fs::write(dir.join("inside.bin"), &nul_inside).unwrap();

        // NUL at byte 8000 (past BINARY_PROBE = 8000): text with 2 lines (one \n + unended tail).
        let mut nul_past = vec![b'a'; BINARY_PROBE as usize + 5];
        nul_past[10] = b'\n';
        nul_past[BINARY_PROBE as usize] = 0;
        std::fs::write(dir.join("past.txt"), &nul_past).unwrap();

        // Empty file: 0 lines.
        std::fs::write(dir.join("empty.txt"), "").unwrap();

        let names = vec![
            "inside.bin".to_string(),
            "past.txt".to_string(),
            "empty.txt".to_string(),
        ];
        let (files, uncounted_files) = count_untracked_slice(&dir, &names);
        let (count, added, uncounted_totals) = count_untracked_totals(&dir, &names);
        assert!(!uncounted_files);
        assert!(!uncounted_totals);
        assert!(files[0].binary);
        assert_eq!(files[0].added, None);
        assert!(!files[1].binary);
        assert_eq!(files[1].added, Some(2));
        assert!(!files[2].binary);
        assert_eq!(files[2].added, Some(0));
        assert_eq!(count, 3);
        assert_eq!(added, 2);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn run_git_with_pr_remotes_resolves_pushurl_insteadof_and_upstream_priority() {
        let dir = temp_dir("pr-remotes");
        git_sync(&dir, &["init", "-q", "-b", "main"]);
        std::fs::write(dir.join("a.txt"), "1\n").unwrap();
        git_sync(&dir, &["add", "."]);
        git_sync(&dir, &["commit", "-qm", "init"]);
        git_sync(
            &dir,
            &[
                "config",
                "url.git@github.com:.pushInsteadOf",
                "https://github.com/",
            ],
        );
        git_sync(
            &dir,
            &[
                "remote",
                "add",
                "origin",
                "https://github.com/fork/repo.git",
            ],
        );
        git_sync(
            &dir,
            &[
                "remote",
                "add",
                "upstream",
                "https://github.com/owner/repo.git",
            ],
        );

        let (read, remotes) =
            run_git_with_pr_remotes(dir.to_str().unwrap(), None, Duration::from_secs(30)).await;
        assert!(read.is_ok(), "{read:?}");
        let remotes = remotes.expect("resolved remotes");
        assert_eq!(remotes.push, "origin");
        assert_eq!(remotes.head, "git@github.com:fork/repo.git");
        assert_eq!(remotes.target, "https://github.com/owner/repo.git");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn branch_fast_sync_matches_git_symbolic_ref_across_layouts() {
        let base = std::env::temp_dir().join(format!(
            "ccd-fast-branch-{}-{}",
            std::process::id(),
            protocol::time::now_unix_ms()
        ));
        std::fs::create_dir_all(&base).unwrap();
        let timeout = Duration::from_secs(10);

        // 1. Non-git directory.
        let non_git = base.join("plain");
        std::fs::create_dir_all(&non_git).unwrap();
        assert_eq!(
            branch_fast_sync(non_git.to_str().unwrap(), None, true),
            FastBranch::Resolved(None)
        );
        assert_eq!(branch(non_git.to_str().unwrap(), None, timeout).await, None);

        // 2. Unborn branch.
        let repo = base.join("repo");
        std::fs::create_dir_all(&repo).unwrap();
        git_sync(&repo, &["init", "-q", "-b", "feature/unborn"]);
        assert_eq!(
            branch_fast_sync(repo.to_str().unwrap(), None, true),
            FastBranch::Resolved(Some("feature/unborn".into()))
        );
        assert_eq!(
            branch(repo.to_str().unwrap(), None, timeout).await,
            branch_via_git(repo.to_str().unwrap(), None, timeout).await
        );

        // 3. Normal committed branch + nested subdirectory.
        git_sync(&repo, &["config", "user.email", "test@example.com"]);
        git_sync(&repo, &["config", "user.name", "Test"]);
        let sub = repo.join("a/b");
        std::fs::create_dir_all(&sub).unwrap();
        std::fs::write(sub.join("file.txt"), "hello\n").unwrap();
        git_sync(&repo, &["add", "."]);
        git_sync(&repo, &["commit", "-q", "-m", "init"]);
        assert_eq!(
            branch_fast_sync(sub.to_str().unwrap(), None, true),
            FastBranch::Resolved(Some("feature/unborn".into()))
        );
        assert_eq!(
            branch(sub.to_str().unwrap(), None, timeout).await,
            Some("feature/unborn".into())
        );

        // 4. Linked worktree (`.git` file + `commondir`).
        let wt = base.join("wt");
        git_sync(
            &repo,
            &[
                "worktree",
                "add",
                "-q",
                "-b",
                "wt/topic",
                wt.to_str().unwrap(),
            ],
        );
        assert_eq!(
            branch_fast_sync(wt.to_str().unwrap(), None, true),
            FastBranch::Resolved(Some("wt/topic".into()))
        );
        assert_eq!(
            branch(wt.to_str().unwrap(), None, timeout).await,
            branch_via_git(wt.to_str().unwrap(), None, timeout).await
        );

        // 5. Detached HEAD in worktree.
        git_sync(&wt, &["checkout", "-q", "--detach", "HEAD"]);
        assert_eq!(
            branch_fast_sync(wt.to_str().unwrap(), None, true),
            FastBranch::Resolved(None)
        );
        assert_eq!(branch(wt.to_str().unwrap(), None, timeout).await, None);

        // 6. Ambiguous branch + tag with the same name falls back to git (`heads/main`).
        git_sync(&repo, &["checkout", "-q", "-b", "main"]);
        git_sync(&repo, &["tag", "main"]);
        assert_eq!(
            branch_fast_sync(repo.to_str().unwrap(), None, true),
            FastBranch::Fallback
        );
        assert_eq!(
            branch(repo.to_str().unwrap(), None, timeout).await,
            Some("heads/main".into())
        );

        // 7. Ambiguous tag packed into `packed-refs` also falls back cleanly.
        git_sync(&repo, &["pack-refs", "--all"]);
        assert_eq!(
            branch_fast_sync(repo.to_str().unwrap(), None, true),
            FastBranch::Fallback
        );
        assert_eq!(
            branch(repo.to_str().unwrap(), None, timeout).await,
            Some("heads/main".into())
        );

        // 8. Custom configured_bin forces fallback.
        assert_eq!(
            branch_fast_sync(repo.to_str().unwrap(), Some("/usr/bin/git"), true),
            FastBranch::Fallback
        );

        // 9. No git installed resolves None.
        assert_eq!(
            branch_fast_sync(repo.to_str().unwrap(), None, false),
            FastBranch::Resolved(None)
        );

        // 10. Subdirectory of a bare repo (e.g. `bare.git/hooks`) falls back and matches git.
        let bare = base.join("bare.git");
        std::fs::create_dir_all(&bare).unwrap();
        git_sync(&bare, &["init", "--bare", "-q", "-b", "bare-main"]);
        let bare_hooks = bare.join("hooks");
        std::fs::create_dir_all(&bare_hooks).unwrap();
        assert_eq!(
            branch_fast_sync(bare_hooks.to_str().unwrap(), None, true),
            FastBranch::Fallback
        );
        assert_eq!(
            branch(bare_hooks.to_str().unwrap(), None, timeout).await,
            branch_via_git(bare_hooks.to_str().unwrap(), None, timeout).await
        );

        // 11. Incomplete/fake `.git` directory without `objects/` and `refs/` inside a real repo
        // falls back so git walks up to the enclosing real repository.
        let fake_sub = repo.join("fake-sub");
        std::fs::create_dir_all(fake_sub.join(".git")).unwrap();
        std::fs::write(fake_sub.join(".git/HEAD"), "ref: refs/heads/bogus\n").unwrap();
        assert_eq!(
            branch_fast_sync(fake_sub.to_str().unwrap(), None, true),
            FastBranch::Fallback
        );
        assert_eq!(
            branch(fake_sub.to_str().unwrap(), None, timeout).await,
            branch_via_git(fake_sub.to_str().unwrap(), None, timeout).await
        );

        // 12. Strict `gitdir: ` whitespace check (no space or double space falls back).
        for bad_gitfile in ["gitdir:/tmp/nope\n", "gitdir:  /tmp/nope\n"] {
            let bad_dir = base.join("bad-gitfile");
            let _ = std::fs::remove_dir_all(&bad_dir);
            std::fs::create_dir_all(&bad_dir).unwrap();
            std::fs::write(bad_dir.join(".git"), bad_gitfile).unwrap();
            assert_eq!(
                branch_fast_sync(bad_dir.to_str().unwrap(), None, true),
                FastBranch::Fallback
            );
            assert_eq!(
                branch(bad_dir.to_str().unwrap(), None, timeout).await,
                branch_via_git(bad_dir.to_str().unwrap(), None, timeout).await
            );
        }

        // 13. Per-worktree ref ambiguity in linked worktree (`git_dir/refs/bisect/bad`).
        let wt2 = base.join("wt2");
        git_sync(
            &repo,
            &[
                "worktree",
                "add",
                "-q",
                "-b",
                "bisect/bad",
                wt2.to_str().unwrap(),
            ],
        );
        let wt2_gitfile = std::fs::read_to_string(wt2.join(".git")).unwrap();
        let wt2_gitdir = PathBuf::from(wt2_gitfile.strip_prefix("gitdir: ").unwrap().trim());
        std::fs::create_dir_all(wt2_gitdir.join("refs/bisect")).unwrap();
        let head_out = std::process::Command::new(git_bin(None).unwrap())
            .args(["rev-parse", "HEAD"])
            .current_dir(&repo)
            .output()
            .unwrap();
        let head_sha = String::from_utf8(head_out.stdout).unwrap();
        std::fs::write(wt2_gitdir.join("refs/bisect/bad"), head_sha).unwrap();
        assert_eq!(
            branch_fast_sync(wt2.to_str().unwrap(), None, true),
            FastBranch::Fallback
        );
        assert_eq!(
            branch(wt2.to_str().unwrap(), None, timeout).await,
            branch_via_git(wt2.to_str().unwrap(), None, timeout).await
        );

        // 14. Permission-denied subdirectory (`EACCES`) inside real repo falls back cleanly.
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let no_exec = repo.join("no-exec-sub");
            std::fs::create_dir_all(&no_exec).unwrap();
            std::fs::set_permissions(&no_exec, std::fs::Permissions::from_mode(0o000)).unwrap();
            assert_eq!(
                branch_fast_sync(no_exec.to_str().unwrap(), None, true),
                FastBranch::Fallback
            );
            assert_eq!(
                branch(no_exec.to_str().unwrap(), None, timeout).await,
                branch_via_git(no_exec.to_str().unwrap(), None, timeout).await
            );
            std::fs::set_permissions(&no_exec, std::fs::Permissions::from_mode(0o755)).unwrap();
        }

        // 15. Illegal refname sequences rejected by `is_simple_valid_branch_name`.
        for bad in [
            "",
            "@",
            "a//b",
            "a..b",
            "a~1",
            "a^2",
            "a:b",
            "a?b",
            "a*b",
            "a[0]",
            "a@{0}",
            ".hidden",
            "a/.hidden",
            "a.lock",
            "a/b.lock",
            "a.",
            "/a",
            "a/",
            "a b",
            "a\u{00A0}b",
        ] {
            assert!(!is_simple_valid_branch_name(bad), "should reject {bad:?}");
        }
        for ok in ["main", "feature/sub/dir", "release-1.2.3", "v2_rc+1"] {
            assert!(is_simple_valid_branch_name(ok), "should accept {ok:?}");
        }

        // 16. Strict `.git/config` validation rejects includes, dot-extensions, valueless
        // `repositoryformatversion`, pre-section lines, and unclosed quotes.
        for bad_cfg in [
            "[include]\n\tpath = /tmp/other\n",
            "[includeIf \"gitdir:/tmp/\"]\n\tpath = /tmp/other\n",
            "[extensions.foo]\n\tbar = 1\n",
            "[core]\n\trepositoryformatversion\n",
            "[core]\n\trepositoryformatversion = 1\n",
            "orphan = 1\n[core]\n\trepositoryformatversion = 0\n",
            "[core]\n\tname = \"unclosed\n",
            "[core \"unclosed]\n\ta = 1\n",
        ] {
            let cfg_dir = base.join("bad-cfg");
            let _ = std::fs::remove_dir_all(&cfg_dir);
            std::fs::create_dir_all(&cfg_dir).unwrap();
            std::fs::write(cfg_dir.join("config"), bad_cfg).unwrap();
            assert_eq!(
                config_allows_fast_path(&cfg_dir),
                None,
                "config should fall back to git:\n{bad_cfg}"
            );
        }

        // 17. Branch starting with an existing `.git/<dir>` (`info/foo`) is NOT cached
        // because creating `.git/info/foo` would not modify `.git` itself.
        #[cfg(unix)]
        {
            let info_repo = base.join("info-repo");
            std::fs::create_dir_all(&info_repo).unwrap();
            git_sync(&info_repo, &["init", "-q", "-b", "info/foo"]);
            assert!(
                build_cached_branch_entry(
                    &info_repo,
                    &info_repo.join(".git"),
                    Some("info/foo"),
                    true
                )
                .is_none(),
                "must not cache branch whose first component exists under .git/"
            );
        }

        let _ = std::fs::remove_dir_all(&base);
    }

    #[tokio::test]
    async fn discover_worktree_fast_and_empty_remotes_match_git_parity() {
        let base = std::env::temp_dir().join(format!(
            "cc-fast-wt-test-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&base).unwrap();
        let timeout = Duration::from_secs(10);
        let git_path = git_bin(None).expect("git installed");
        let git_path_str = git_path.to_str().unwrap();

        let git_sync = |dir: &Path, args: &[&str]| {
            let out = std::process::Command::new(&git_path)
                .arg("-C")
                .arg(dir)
                .args(args)
                .env("GIT_AUTHOR_NAME", "t")
                .env("GIT_AUTHOR_EMAIL", "t@example.com")
                .env("GIT_COMMITTER_NAME", "t")
                .env("GIT_COMMITTER_EMAIL", "t@example.com")
                .output()
                .unwrap();
            assert!(
                out.status.success(),
                "git {:?} failed: {}",
                args,
                String::from_utf8_lossy(&out.stderr)
            );
        };
        let fast_hermetic = |p: &Path| {
            discover_worktree_fast_with_global_cfg(p.to_str().unwrap(), ParsedGitConfig::default())
        };

        // 1. Fresh unborn repo with no remotes: hermetic fast-path + live git parity.
        let repo = base.join("local-repo");
        std::fs::create_dir_all(&repo).unwrap();
        git_sync(&repo, &["init", "-q", "-b", "main"]);
        let wt = fast_hermetic(&repo).expect("normal repo fast-path");
        assert_eq!(wt.top, std::fs::canonicalize(&repo).unwrap());
        assert_eq!(wt.prefix, "");
        assert!(wt.remotes_empty, "fresh local repo has no remotes");
        assert_eq!(fast_has_head(&wt), Some(false), "unborn repo has no HEAD");
        let (rg_fast, pr_fast) =
            run_git_with_pr_remotes(repo.to_str().unwrap(), None, timeout).await;
        let (rg_slow, pr_slow) =
            run_git_with_pr_remotes(repo.to_str().unwrap(), Some(git_path_str), timeout).await;
        let (rg_fast, rg_slow) = (rg_fast.unwrap(), rg_slow.unwrap());
        assert_eq!(rg_fast.branch, rg_slow.branch);
        assert_eq!(rg_fast.head_oid, rg_slow.head_oid);
        assert_eq!(rg_fast.base, rg_slow.base);
        assert_eq!(rg_fast.pushed, rg_slow.pushed);
        assert!(pr_fast.is_none() && pr_slow.is_none());
        let d_unborn_fast = collect(repo.to_str().unwrap(), None, false, 64 * 1024, timeout).await;
        let d_unborn_slow = collect(
            repo.to_str().unwrap(),
            Some(git_path_str),
            false,
            64 * 1024,
            timeout,
        )
        .await;
        assert_eq!(d_unborn_fast.note, d_unborn_slow.note);
        assert_eq!(d_unborn_fast.unified, d_unborn_slow.unified);

        // 2. Committed repo: root speculative diff, nested subdir, symlink, and from_base=true.
        std::fs::write(repo.join("a.txt"), "hello\n").unwrap();
        git_sync(&repo, &["add", "a.txt"]);
        git_sync(&repo, &["commit", "-q", "-m", "init"]);
        std::fs::write(repo.join("a.txt"), "hello\nworld\n").unwrap();
        let sub = repo.join("dir1/dir2");
        std::fs::create_dir_all(&sub).unwrap();
        std::fs::write(sub.join("new.txt"), "one\ntwo\n").unwrap();

        for from_base in [false, true] {
            let d_root_fast =
                collect(repo.to_str().unwrap(), None, from_base, 64 * 1024, timeout).await;
            let d_root_slow = collect(
                repo.to_str().unwrap(),
                Some(git_path_str),
                from_base,
                64 * 1024,
                timeout,
            )
            .await;
            assert_eq!(d_root_fast.unified, d_root_slow.unified);
            assert_eq!(d_root_fast.files, d_root_slow.files);
            assert_eq!(d_root_fast.note, d_root_slow.note);
        }

        let wt_sub = fast_hermetic(&sub).expect("subdir fast-path");
        assert_eq!(wt_sub.top, std::fs::canonicalize(&repo).unwrap());
        assert_eq!(wt_sub.prefix, "dir1/dir2/");
        assert!(wt_sub.remotes_empty);
        assert_eq!(fast_has_head(&wt_sub), Some(true));
        assert_eq!(
            toplevel(sub.to_str().unwrap(), None, timeout).await,
            toplevel(sub.to_str().unwrap(), Some(git_path_str), timeout).await
        );
        let d_fast = collect(sub.to_str().unwrap(), None, false, 64 * 1024, timeout).await;
        let d_slow = collect(
            sub.to_str().unwrap(),
            Some(git_path_str),
            false,
            64 * 1024,
            timeout,
        )
        .await;
        assert_eq!(d_fast.unified, d_slow.unified);
        assert_eq!(d_fast.files, d_slow.files);
        assert_eq!(d_fast.note, d_slow.note);

        #[cfg(unix)]
        {
            let link = base.join("symlink-to-repo");
            std::os::unix::fs::symlink(&repo, &link).unwrap();
            let wt_link = fast_hermetic(&link).expect("symlinked worktree fast-path");
            assert_eq!(wt_link.top, std::fs::canonicalize(&repo).unwrap());
            assert_eq!(wt_link.prefix, "");
            assert_eq!(
                toplevel(link.to_str().unwrap(), None, timeout).await,
                toplevel(link.to_str().unwrap(), Some(git_path_str), timeout).await
            );
        }

        // 3. Packed refs (`git pack-refs --all`) still detects HEAD = true.
        git_sync(&repo, &["pack-refs", "--all", "--prune"]);
        let wt_packed = fast_hermetic(&repo).unwrap();
        assert_eq!(fast_has_head(&wt_packed), Some(true));
        assert!(wt_packed.remotes_empty);

        // 4. Linked worktree resolves shared common_dir and own top.
        let linked = base.join("linked-wt");
        git_sync(
            &repo,
            &[
                "worktree",
                "add",
                "-q",
                "-b",
                "feat",
                linked.to_str().unwrap(),
            ],
        );
        let wt_linked = fast_hermetic(&linked).expect("linked worktree");
        assert_eq!(wt_linked.top, std::fs::canonicalize(&linked).unwrap());
        assert_eq!(
            wt_linked.common_dir,
            std::fs::canonicalize(repo.join(".git")).unwrap()
        );
        assert!(wt_linked.remotes_empty);
        assert_eq!(fast_has_head(&wt_linked), Some(true));
        assert_eq!(
            tree_facts(linked.to_str().unwrap(), None, timeout).await,
            tree_facts(linked.to_str().unwrap(), Some(git_path_str), timeout).await
        );

        // 5. Detached HEAD resolves `has_head == Some(true)`, while all-zero null OID falls back.
        git_sync(&linked, &["checkout", "-q", "--detach", "HEAD"]);
        let wt_det = fast_hermetic(&linked).unwrap();
        assert_eq!(fast_has_head(&wt_det), Some(true));
        let null_oid_repo = base.join("null-oid");
        std::fs::create_dir_all(&null_oid_repo).unwrap();
        git_sync(&null_oid_repo, &["init", "-q", "-b", "main"]);
        let zeros = "0".repeat(40);
        std::fs::write(
            null_oid_repo.join(".git/refs/heads/main"),
            format!("{zeros}\n"),
        )
        .unwrap();
        let wt_null_branch = fast_hermetic(&null_oid_repo).unwrap();
        assert_eq!(
            fast_has_head(&wt_null_branch),
            None,
            "all-zero loose ref must fall back to git"
        );
        std::fs::write(null_oid_repo.join(".git/HEAD"), format!("{zeros}\n")).unwrap();
        assert!(
            fast_hermetic(&null_oid_repo).is_none(),
            "all-zero detached HEAD must fall back to git"
        );
        // Symbolic branch ref (`refs/heads/main -> ref: refs/heads/other`) must fall back.
        std::fs::write(null_oid_repo.join(".git/HEAD"), "ref: refs/heads/main\n").unwrap();
        std::fs::write(
            null_oid_repo.join(".git/refs/heads/main"),
            "ref: refs/heads/other\n",
        )
        .unwrap();
        let wt_sym = fast_hermetic(&null_oid_repo).unwrap();
        assert_eq!(
            fast_has_head(&wt_sym),
            None,
            "symbolic branch ref must fall back to git"
        );

        // 6. Legacy `.git/remotes/` or `.git/branches/` files disable `remotes_empty`.
        let legacy_remotes = repo.join(".git/remotes");
        std::fs::create_dir_all(&legacy_remotes).unwrap();
        std::fs::write(
            legacy_remotes.join("origin"),
            "URL: https://example.com/a/b.git\n",
        )
        .unwrap();
        assert!(!fast_hermetic(&repo).unwrap().remotes_empty);
        std::fs::remove_dir_all(&legacy_remotes).unwrap();

        let legacy_branches = repo.join(".git/branches");
        std::fs::create_dir_all(&legacy_branches).unwrap();
        std::fs::write(
            legacy_branches.join("origin"),
            "https://example.com/a/b.git\n",
        )
        .unwrap();
        assert!(!fast_hermetic(&repo).unwrap().remotes_empty);
        std::fs::remove_file(legacy_branches.join("origin")).unwrap();
        assert!(fast_hermetic(&repo).unwrap().remotes_empty);

        // 7. Packed `refs/remotes/...` without `[remote]` section disables `remotes_empty`.
        let head_oid = std::process::Command::new(&git_path)
            .arg("-C")
            .arg(&repo)
            .args(["rev-parse", "HEAD"])
            .output()
            .unwrap();
        let oid = String::from_utf8(head_oid.stdout)
            .unwrap()
            .trim()
            .to_string();
        std::fs::write(
            repo.join(".git/packed-refs"),
            format!("# pack-refs with: peeled fully-peeled sorted \n{oid} refs/heads/main\n{oid} refs/remotes/origin/main\n"),
        )
        .unwrap();
        assert!(!fast_hermetic(&repo).unwrap().remotes_empty);
        std::fs::write(
            repo.join(".git/packed-refs"),
            format!("# pack-refs with: peeled fully-peeled sorted \n{oid} refs/heads/main\n"),
        )
        .unwrap();
        assert!(fast_hermetic(&repo).unwrap().remotes_empty);

        // 8. Adding `[remote]` disables `remotes_empty`, and remote base branch matches `from_base=true`.
        git_sync(
            &repo,
            &[
                "remote",
                "add",
                "origin",
                "https://github.com/acme/demo.git",
            ],
        );
        let wt_rem = fast_hermetic(&repo).unwrap();
        assert!(!wt_rem.remotes_empty);
        let (_, pr_fast) = run_git_with_pr_remotes(repo.to_str().unwrap(), None, timeout).await;
        let (_, pr_slow) =
            run_git_with_pr_remotes(repo.to_str().unwrap(), Some(git_path_str), timeout).await;
        assert_eq!(
            pr_fast.as_ref().map(|p| (&p.push, &p.head, &p.target)),
            pr_slow.as_ref().map(|p| (&p.push, &p.head, &p.target))
        );
        assert_eq!(
            repo_fact(repo.to_str().unwrap(), None, timeout).await,
            repo_fact(repo.to_str().unwrap(), Some(git_path_str), timeout).await
        );

        // 9. Broken `.git` missing `HEAD` (both standalone and nested inside a real repo with remotes).
        let broken_standalone = base.join("broken-standalone");
        std::fs::create_dir_all(broken_standalone.join(".git/objects")).unwrap();
        std::fs::create_dir_all(broken_standalone.join(".git/refs")).unwrap();
        std::fs::write(
            broken_standalone.join(".git/config"),
            "[core]\n\trepositoryformatversion = 0\n\tbare = false\n",
        )
        .unwrap();
        assert!(
            fast_hermetic(&broken_standalone).is_none(),
            "incomplete .git without HEAD must fall back"
        );
        assert_eq!(
            toplevel(broken_standalone.to_str().unwrap(), None, timeout).await,
            None
        );
        assert_eq!(
            repo_fact(broken_standalone.to_str().unwrap(), None, timeout).await,
            None
        );
        assert_eq!(
            tree_facts(broken_standalone.to_str().unwrap(), None, timeout).await,
            TreeFacts::default()
        );
        assert_eq!(
            run_git(broken_standalone.to_str().unwrap(), None, timeout).await,
            Err("not a git repository".into())
        );

        // Nested broken `.git` inside a parent repo with a real remote base branch.
        let parent_remote = base.join("parent-origin.git");
        std::fs::create_dir_all(&parent_remote).unwrap();
        git_sync(&parent_remote, &["init", "-q", "--bare", "-b", "main"]);
        let parent_repo = base.join("parent-repo");
        std::fs::create_dir_all(&parent_repo).unwrap();
        git_sync(&parent_repo, &["init", "-q", "-b", "main"]);
        git_sync(
            &parent_repo,
            &["remote", "add", "origin", parent_remote.to_str().unwrap()],
        );
        std::fs::write(parent_repo.join("base.txt"), "base\n").unwrap();
        git_sync(&parent_repo, &["add", "base.txt"]);
        git_sync(&parent_repo, &["commit", "-q", "-m", "base"]);
        git_sync(&parent_repo, &["push", "-q", "-u", "origin", "main"]);
        git_sync(&parent_repo, &["remote", "set-head", "origin", "main"]);
        git_sync(&parent_repo, &["checkout", "-q", "-b", "feature"]);
        std::fs::write(parent_repo.join("base.txt"), "base\nfeature\n").unwrap();
        git_sync(&parent_repo, &["add", "base.txt"]);
        git_sync(&parent_repo, &["commit", "-q", "-m", "feat"]);
        let nested_broken = parent_repo.join("nested-broken");
        std::fs::create_dir_all(nested_broken.join(".git/objects")).unwrap();
        std::fs::create_dir_all(nested_broken.join(".git/refs")).unwrap();
        std::fs::write(
            nested_broken.join(".git/config"),
            "[core]\n\trepositoryformatversion = 0\n\tbare = false\n",
        )
        .unwrap();
        assert!(fast_hermetic(&nested_broken).is_none());
        assert_eq!(
            toplevel(nested_broken.to_str().unwrap(), None, timeout).await,
            toplevel(nested_broken.to_str().unwrap(), Some(git_path_str), timeout).await
        );
        let d_nested_fast = collect(
            nested_broken.to_str().unwrap(),
            None,
            true,
            64 * 1024,
            timeout,
        )
        .await;
        let d_nested_slow = collect(
            nested_broken.to_str().unwrap(),
            Some(git_path_str),
            true,
            64 * 1024,
            timeout,
        )
        .await;
        assert_eq!(d_nested_fast.unified, d_nested_slow.unified);
        assert_eq!(d_nested_fast.files, d_nested_slow.files);
        assert_eq!(d_nested_fast.note, d_nested_slow.note);

        // 10. Bare repo, linked worktree of bare repo, `.git/` dir, and `core.worktree` fall back cleanly.
        assert!(fast_hermetic(&repo.join(".git")).is_none());
        let bare = base.join("bare.git");
        std::fs::create_dir_all(&bare).unwrap();
        git_sync(&bare, &["init", "-q", "--bare"]);
        assert!(fast_hermetic(&bare).is_none());
        let bare_wt = base.join("bare-linked-wt");
        git_sync(
            &parent_remote,
            &["worktree", "add", "-q", bare_wt.to_str().unwrap(), "main"],
        );
        assert!(
            fast_hermetic(&bare_wt).is_none(),
            "linked worktree of bare repo must fall back to git"
        );
        assert_eq!(
            toplevel(bare_wt.to_str().unwrap(), None, timeout).await,
            toplevel(bare_wt.to_str().unwrap(), Some(git_path_str), timeout).await
        );

        let wt_cfg_repo = base.join("worktree-cfg");
        std::fs::create_dir_all(&wt_cfg_repo).unwrap();
        git_sync(&wt_cfg_repo, &["init", "-q"]);
        let mut cfg = std::fs::read_to_string(wt_cfg_repo.join(".git/config")).unwrap();
        cfg.push_str("\tworktree = /tmp\n");
        std::fs::write(wt_cfg_repo.join(".git/config"), cfg).unwrap();
        assert!(
            fast_hermetic(&wt_cfg_repo).is_none(),
            "core.worktree must fall back to git"
        );

        // 11. Strict config parser accepts valid syntax and rejects malformed syntax that git exits 128 on.
        let cfg_file = base.join("test-gitconfig");
        std::fs::write(&cfg_file, "[core]\n\tbare\n").unwrap();
        assert!(
            parse_safe_git_config(&cfg_file, false)
                .unwrap()
                .has_core_bare_non_false
        );
        std::fs::write(&cfg_file, "[remote]\n\tpushDefault = upstream\n").unwrap();
        assert!(
            parse_safe_git_config(&cfg_file, false)
                .unwrap()
                .has_remote_section
        );
        std::fs::write(&cfg_file, "[branch \"main\"]\n\tremote = origin\n").unwrap();
        assert!(
            parse_safe_git_config(&cfg_file, false)
                .unwrap()
                .has_branch_section
        );
        for invalid in [
            "[core ]\n\tbare = false\n",
            "[foo bar]\n\tx = 1\n",
            "[foo \"a\" bar]\n\tx = 1\n",
            "[foo \"a\" \"b\"]\n\tx = 1\n",
            "[core\x0c\"foo\"]\n\tx = 1\n",
            "[core]\n\tfoo = a\\xb\n",
            "[core]\u{00A0}\n\tbare = false\n",
            "[core]\n\tbare\u{00A0}= false\n",
        ] {
            std::fs::write(&cfg_file, invalid).unwrap();
            assert!(
                parse_safe_git_config(&cfg_file, false).is_none(),
                "must reject invalid git config syntax: {invalid:?}"
            );
        }

        let _ = std::fs::remove_dir_all(&base);
    }
}
