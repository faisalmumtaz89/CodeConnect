//! Shadow bare-repo git checkpoints and pure-Rust race-free (`openat` + `O_NOFOLLOW`)
//! zero-data-loss delta restore for Rewind (Track 2, Phase 2.2).
//!
//! ## Safety Invariants
//! 1. **Zero pollution of the user's repository**: every checkpoint object and ref lives inside an
//!    isolated `0700` shadow bare repo at `<root>/checkpoints/<sha256(canonical_common_dir)>.git`.
//!    User `.git`, index, refs, reflog, stash, and `.gitattributes` clean/smudge filters are NEVER
//!    mutated or executed.
//! 2. **Canonical root containment & kernel-enforced `O_NOFOLLOW`**: every read, unlink, `mkdir`,
//!    `symlink`, `openat` (`O_CREAT | O_EXCL`), and `rename` walks strictly from an open `OwnedFd`
//!    on canonical `worktree_root` via POSIX `*at` syscalls with `O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC`. Any
//!    `.git` component (case-insensitively, for macOS APFS) or submodule (`160000`) path is
//!    refused. Symlink-then-descendant target trees are rejected before modifying a single byte.
//! 3. **Atomic pre-revert backup**: `restore_tree_delta(..., capture_backup = true)` pins a full
//!    backup snapshot at `refs/codeconnect/undo/<session_uid>/<op_id>` BEFORE changing any byte in
//!    the worktree, powering persistent 1-click Undo Code Revert.
//! 4. **Gitignored files untouched**: only tracked + untracked-non-ignored files are snapshotted,
//!    and restore applies the exact delta between current and target trees, leaving gitignored
//!    artifacts (`node_modules/`, `target/`, `.env`, etc.) untouched.
//! 5. **Fidelity**: regular files (`100644`), executables (`100755`), symlinks (`120000`), binary
//!    blobs, and filenames with spaces/quotes/unicode/newlines round-trip byte-for-byte.
//! 6. **Bounded resources**: hard caps on file count, per-file size, total snapshot bytes, batch
//!    stdout size, and subprocess wall-clock timeout.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::ffi::{CStr, CString, OsStr};
use std::fs::File;
use std::io::{Read, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::io::{AsRawFd, FromRawFd, OwnedFd};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use anyhow::{bail, ensure, Context, Result};
use tokio::io::AsyncWriteExt;
use tokio::sync::Mutex;
use tokio::time::Instant;

use crate::git::{git_bin, run_exact, SCRUBBED_GIT_ENVS};

/// Maximum number of files captured or restored in one checkpoint snapshot.
pub(crate) const MAX_SNAPSHOT_FILES: usize = 25_000;

/// Maximum size of a single file captured or restored (20 MiB).
pub(crate) const MAX_SNAPSHOT_FILE_BYTES: usize = 20 * 1024 * 1024;

/// Maximum cumulative bytes across all files in one checkpoint capture or restore (256 MiB).
pub(crate) const MAX_SNAPSHOT_TOTAL_BYTES: usize = 256 * 1024 * 1024;

/// Maximum number of affected file paths returned by `preview_affected_files`.
pub(crate) const MAX_PREVIEW_FILES: usize = 1_000;

/// Ceiling for `ls-files` / `ls-tree` / `for-each-ref` listing output (32 MiB).
const LISTING_CAP: usize = 32 * 1024 * 1024;

/// Ceiling for single-line `rev-parse` / `cat-file -t` probes.
const PROBE_CAP: usize = 16 * 1024;

/// Target payload budget per `git cat-file --batch` invocation (24 MiB, strictly above
/// `MAX_SNAPSHOT_FILE_BYTES` so any single legal file fits in one batch).
const BATCH_TARGET_BYTES: usize = 24 * 1024 * 1024;

/// Hard stdout cap for a single `git cat-file --batch` invocation (32 MiB).
const BATCH_STDOUT_CAP: usize = 32 * 1024 * 1024;

/// Default timeout for automatic best-effort pre-turn checkpoint capture.
pub(crate) const AUTO_CAPTURE_TIMEOUT: Duration = Duration::from_secs(10);

/// Git's canonical empty tree OID (SHA-1).
const EMPTY_TREE_OID: &str = "4b825dc642cb6eb9a060e54bf8d69288fbee4904";

/// Result of capturing a working-tree snapshot into the shadow bare repository.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct CapturedSnapshot {
    pub worktree_root: String,
    #[allow(dead_code)] // Useful for diagnostics and Phase 2.3 verification.
    pub shadow_repo: PathBuf,
    pub head_oid: Option<String>,
    pub tree_oid: String,
    #[allow(dead_code)]
    pub file_count: usize,
}

/// Summary returned by [`restore_tree_delta`].
#[allow(dead_code)] // Consumed by Phase 2.3 rewind & undo orchestration.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct RestoreReport {
    /// Pre-revert backup tree OID pinned at `refs/codeconnect/undo/<session_uid>/<op_id>` when
    /// `capture_backup` is `true`, or `None` when `capture_backup` is `false`.
    pub backup_tree_oid: Option<String>,
    pub restored_files: usize,
    pub deleted_files: usize,
}

/// Exact git tree entry mode supported by checkpoints.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum EntryMode {
    File,
    Executable,
    Symlink,
}

impl EntryMode {
    fn as_octal(self) -> &'static str {
        match self {
            Self::File => "100644",
            Self::Executable => "100755",
            Self::Symlink => "120000",
        }
    }

    fn parse(raw: &[u8]) -> Option<Self> {
        match raw {
            b"100644" => Some(Self::File),
            b"100755" => Some(Self::Executable),
            b"120000" => Some(Self::Symlink),
            _ => None,
        }
    }

    fn file_perm(self) -> libc::c_uint {
        match self {
            Self::Executable => 0o755,
            Self::File | Self::Symlink => 0o644,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct TreeEntry {
    mode: EntryMode,
    oid: String,
}

/// Return remaining time before `deadline`, failing closed once exhausted so multi-subprocess
/// operations stay strictly bounded by one shared wall-clock budget.
fn remaining_timeout(deadline: Instant) -> Result<Duration> {
    let rem = deadline.saturating_duration_since(Instant::now());
    ensure!(!rem.is_zero(), "checkpoint operation timed out");
    Ok(rem)
}

/// Resolve the git binary path off Tokio async workers (macOS `git_bin` may invoke `xcode-select`).
async fn resolve_git_bin(configured: Option<&str>) -> Result<PathBuf> {
    let owned = configured.map(str::to_string);
    tokio::task::spawn_blocking(move || git_bin(owned.as_deref()))
        .await
        .context("git_bin resolution task panicked")?
        .context("git binary not found")
}

/// Verify an existing shadow bare repository path is a real directory (never a symlink).
async fn verify_shadow_repo_dir(shadow_repo: &Path) -> Result<()> {
    let dir = shadow_repo.to_path_buf();
    tokio::task::spawn_blocking(move || -> Result<()> {
        let meta = std::fs::symlink_metadata(&dir)
            .with_context(|| format!("missing shadow repo {}", dir.display()))?;
        ensure!(
            !meta.file_type().is_symlink() && meta.is_dir(),
            "shadow repo path {} is not a real directory",
            dir.display()
        );
        ensure!(
            dir.join("HEAD").is_file() && dir.join("objects").is_dir(),
            "shadow repo {} is not initialized",
            dir.display()
        );
        Ok(())
    })
    .await
    .context("shadow repo check task panicked")?
}

/// Per-shadow-repo mutex pool with idle eviction (`Arc::strong_count > 1`) so two sessions in
/// distinct linked worktrees of the same repository serialize shadow-repo writes cleanly without
/// serializing unrelated repositories.
async fn shadow_repo_gate(shadow_repo: &Path) -> Arc<Mutex<()>> {
    static GATES: OnceLock<Mutex<HashMap<PathBuf, Arc<Mutex<()>>>>> = OnceLock::new();
    let pool = GATES.get_or_init(|| Mutex::new(HashMap::new()));
    let mut gates = pool.lock().await;
    gates.retain(|_, gate| Arc::strong_count(gate) > 1);
    Arc::clone(gates.entry(shadow_repo.to_path_buf()).or_default())
}

/// Validate a 40-character lowercase hexadecimal SHA-1 object ID.
fn is_valid_sha1(oid: &str) -> bool {
    oid.len() == 40
        && oid
            .bytes()
            .all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

/// Validate a ref path segment (`session_uid`, `op_id`, or `ref_suffix`) so it can never escape
/// `refs/codeconnect/...` or violate `git-check-ref-format` (including `.LOCK` on APFS).
fn is_safe_ref_segment(seg: &str) -> bool {
    !seg.is_empty()
        && seg.len() <= 128
        && !seg.starts_with('.')
        && !seg.ends_with('.')
        && !seg.contains("..")
        && !seg.to_ascii_lowercase().ends_with(".lock")
        && seg
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.'))
}

/// Validate a relative path inside a worktree and split it into raw byte components.
///
/// Rejects:
/// - empty paths, leading/trailing `/`, empty `//` segments, embedded NUL bytes
/// - `.` or `..` components
/// - any component matching `.git` ASCII case-insensitively (protects `.git` on both
///   case-sensitive Linux and case-insensitive macOS APFS)
fn split_safe_rel_path(raw: &[u8]) -> Result<Vec<&[u8]>> {
    ensure!(!raw.is_empty(), "empty relative path");
    ensure!(!raw.contains(&0), "relative path contains NUL byte");
    ensure!(raw[0] != b'/', "path must be relative, not absolute");
    let mut parts = Vec::new();
    for comp in raw.split(|&b| b == b'/') {
        ensure!(!comp.is_empty(), "relative path has empty segment");
        ensure!(
            comp != b"." && comp != b"..",
            "relative path contains traversal segment"
        );
        ensure!(
            !comp.eq_ignore_ascii_case(b".git"),
            "relative path touches .git metadata"
        );
        parts.push(comp);
    }
    Ok(parts)
}

/// True if `path` equals `prefix` or is strictly beneath `prefix/`.
fn path_is_under(path: &[u8], prefix: &[u8]) -> bool {
    path == prefix
        || (path.len() > prefix.len()
            && path.starts_with(prefix)
            && path[prefix.len()] == b'/')
}

/// C-quote raw path bytes for `git fast-import` so spaces, quotes, backslashes, newlines, and
/// arbitrary non-UTF8 Unix bytes round-trip verbatim.
fn fast_import_quote_path(raw: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(raw.len() + 2);
    out.push(b'"');
    for &b in raw {
        match b {
            b'\\' => out.extend_from_slice(b"\\\\"),
            b'"' => out.extend_from_slice(b"\\\""),
            b'\n' => out.extend_from_slice(b"\\n"),
            b'\r' => out.extend_from_slice(b"\\r"),
            b'\t' => out.extend_from_slice(b"\\t"),
            0x20..=0x7e => out.push(b),
            _ => {
                // Standard 3-digit octal escape supported by git fast-import.
                out.push(b'\\');
                out.push(b'0' + ((b >> 6) & 7));
                out.push(b'0' + ((b >> 3) & 7));
                out.push(b'0' + (b & 7));
            }
        }
    }
    out.push(b'"');
    out
}

/// Compute Git's exact SHA-1 blob OID (`SHA1("blob <len>\0<bytes>")`) in pure Rust.
fn git_blob_sha1_hex(bytes: &[u8]) -> String {
    let mut ctx = ring::digest::Context::new(&ring::digest::SHA1_FOR_LEGACY_USE_ONLY);
    ctx.update(format!("blob {}\0", bytes.len()).as_bytes());
    ctx.update(bytes);
    let digest = ctx.finish();
    let mut hex = String::with_capacity(40);
    for b in digest.as_ref() {
        use std::fmt::Write as _;
        let _ = write!(&mut hex, "{b:02x}");
    }
    hex
}

/// Isolated shadow bare-repo environment variables (`GIT_DIR` + no global/system gitconfig).
fn shadow_envs(shadow_repo: &Path) -> [(&'static str, &OsStr); 3] {
    [
        ("GIT_DIR", shadow_repo.as_os_str()),
        ("GIT_CONFIG_NOSYSTEM", OsStr::new("1")),
        ("GIT_CONFIG_GLOBAL", OsStr::new("/dev/null")),
    ]
}

/// Compute the deterministic shadow bare-repo path for a canonical `git_common_dir`.
fn shadow_repo_path(root: &Path, canonical_common_dir: &Path) -> PathBuf {
    let hash = protocol::hash::sha256_hex(canonical_common_dir.as_os_str().as_bytes());
    root.join("checkpoints").join(format!("{hash}.git"))
}

/// Find the nearest enclosing directory containing a `.git` file/dir for `canonical_cwd`.
/// Matches `state.rs::canonical_worktree_key` so `git_gate(cwd)` and `probe_repo_geometry`
/// always agree and `.git/config` `core.worktree` redirections cannot escape the worktree.
fn expected_enclosing_worktree(canonical_cwd: &Path) -> Option<PathBuf> {
    canonical_cwd
        .ancestors()
        .find(|a| !a.as_os_str().is_empty() && std::fs::symlink_metadata(a.join(".git")).is_ok())
        .map(Path::to_path_buf)
}

/// Resolved repository geometry for `cwd` (read-only).
struct RepoGeometry {
    worktree_root: PathBuf,
    common_dir: PathBuf,
    head_oid: Option<String>,
}

/// Probe `cwd` to locate its canonical worktree root, canonical git common dir, and optional `HEAD`.
///
/// Enforces:
/// - `--is-inside-work-tree == true`
/// - returned `worktree_root` MUST equal the nearest enclosing `.git` directory of `canonicalize(cwd)`,
///   defeating `.git/config` `core.worktree = /other/repo` redirection attacks.
async fn probe_repo_geometry(git: &Path, cwd: &Path, deadline: Instant) -> Result<RepoGeometry> {
    let cwd_owned = cwd.to_path_buf();
    let (canonical_cwd, expected_root) =
        tokio::task::spawn_blocking(move || -> Result<(PathBuf, PathBuf)> {
            let canon = std::fs::canonicalize(&cwd_owned)
                .with_context(|| format!("canonicalizing cwd {}", cwd_owned.display()))?;
            let enclosing = expected_enclosing_worktree(&canon)
                .with_context(|| format!("{} is not inside a git worktree", canon.display()))?;
            Ok((canon, enclosing))
        })
        .await
        .context("cwd canonicalization task panicked")??;

    let out = run_exact(
        git,
        Some(&canonical_cwd),
        &[
            "rev-parse",
            "--is-inside-work-tree",
            "--path-format=absolute",
            "--show-toplevel",
            "--git-common-dir",
        ],
        &[],
        None,
        remaining_timeout(deadline)?,
        PROBE_CAP,
    )
    .await?;
    ensure!(
        out.ok,
        "cwd is not a git worktree: {}",
        out.stderr.trim()
    );
    let mut lines = out.stdout.split(|&b| b == b'\n');
    let inside = lines
        .next()
        .filter(|s| !s.is_empty())
        .context("git rev-parse returned no is-inside-work-tree")?;
    ensure!(
        inside == b"true",
        "cwd is not inside a git worktree (is-inside-work-tree={})",
        String::from_utf8_lossy(inside)
    );
    let raw_top = lines
        .next()
        .filter(|s| !s.is_empty())
        .context("git rev-parse returned no toplevel")?;
    let raw_common = lines
        .next()
        .filter(|s| !s.is_empty())
        .context("git rev-parse returned no git-common-dir")?;
    let top_pb = PathBuf::from(OsStr::from_bytes(raw_top));
    let common_pb = PathBuf::from(OsStr::from_bytes(raw_common));
    let (worktree_root, common_dir) = tokio::task::spawn_blocking(move || -> Result<_> {
        let top = std::fs::canonicalize(&top_pb)
            .with_context(|| format!("canonicalizing worktree {}", top_pb.display()))?;
        let common = std::fs::canonicalize(&common_pb)
            .with_context(|| format!("canonicalizing git common dir {}", common_pb.display()))?;
        Ok((top, common))
    })
    .await
    .context("geometry canonicalization task panicked")??;

    ensure!(
        worktree_root == expected_root,
        "git worktree root mismatch (refusing redirected core.worktree: expected {}, got {})",
        expected_root.display(),
        worktree_root.display()
    );

    // HEAD may not exist on an unborn repository; treat non-zero as `None`.
    let head_oid = run_exact(
        git,
        Some(&worktree_root),
        &["rev-parse", "--verify", "--quiet", "HEAD"],
        &[],
        None,
        remaining_timeout(deadline)?,
        PROBE_CAP,
    )
    .await
    .ok()
    .filter(|o| o.ok)
    .and_then(|o| String::from_utf8(o.stdout).ok())
    .map(|s| s.trim().to_string())
    .filter(|s| !s.is_empty());

    Ok(RepoGeometry {
        worktree_root,
        common_dir,
        head_oid,
    })
}

/// Ensure `<shadow_repo>` exists as a private `0700` bare git repository.
/// Caller MUST hold `shadow_repo_gate(shadow_repo)`.
async fn ensure_shadow_repo(git: &Path, shadow_repo: &Path, deadline: Instant) -> Result<()> {
    let dir = shadow_repo.to_path_buf();
    let already = tokio::task::spawn_blocking(move || -> Result<bool> {
        if let Some(parent) = dir.parent() {
            protocol::fsperm::private_dir(parent)
                .with_context(|| format!("creating checkpoints root {}", parent.display()))?;
        }
        if let Ok(meta) = std::fs::symlink_metadata(&dir) {
            ensure!(
                !meta.file_type().is_symlink() && meta.is_dir(),
                "shadow repo path {} is not a real directory",
                dir.display()
            );
            std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700))
                .with_context(|| format!("tightening shadow repo {}", dir.display()))?;
            if dir.join("HEAD").is_file() && dir.join("objects").is_dir() {
                return Ok(true);
            }
        } else {
            protocol::fsperm::private_dir(&dir)
                .with_context(|| format!("creating shadow repo {}", dir.display()))?;
        }
        Ok(false)
    })
    .await
    .context("shadow repo dir task panicked")??;
    if already {
        return Ok(());
    }
    let out = run_exact(
        git,
        None,
        &[
            "-c",
            "init.defaultBranch=main",
            "init",
            "--bare",
            "--quiet",
            "--template=",
            "--object-format=sha1",
        ],
        &shadow_envs(shadow_repo),
        None,
        remaining_timeout(deadline)?,
        PROBE_CAP,
    )
    .await?;
    ensure!(
        out.ok,
        "git init --bare failed for {}: {}",
        shadow_repo.display(),
        out.stderr.trim()
    );
    Ok(())
}

/// Candidate worktree paths returned by read-only `git ls-files`.
struct WorktreeListing {
    /// Sorted unique relative paths (tracked + untracked non-ignored, excluding `.git` & submodules).
    paths: Vec<Vec<u8>>,
    /// Protected submodule (`160000`) gitlinks and untracked nested git repository prefixes.
    submodules: Vec<Vec<u8>>,
}

/// List tracked + untracked-non-ignored paths in `worktree_root` without mutating the index.
async fn list_worktree_paths(
    git: &Path,
    worktree_root: &Path,
    deadline: Instant,
) -> Result<WorktreeListing> {
    let staged = run_exact(
        git,
        Some(worktree_root),
        &["ls-files", "-z", "--stage"],
        &[],
        None,
        remaining_timeout(deadline)?,
        LISTING_CAP,
    )
    .await?;
    ensure!(
        staged.ok,
        "git ls-files --stage failed: {}",
        staged.stderr.trim()
    );

    let others = run_exact(
        git,
        Some(worktree_root),
        &["ls-files", "-z", "--others", "--exclude-standard"],
        &[],
        None,
        remaining_timeout(deadline)?,
        LISTING_CAP,
    )
    .await?;
    ensure!(
        others.ok,
        "git ls-files --others failed: {}",
        others.stderr.trim()
    );

    let mut submodules: BTreeSet<Vec<u8>> = BTreeSet::new();
    let mut path_set: BTreeSet<Vec<u8>> = BTreeSet::new();

    // Format of `ls-files -z --stage`: `<mode> <oid> <stage>\t<path>\0`
    for record in staged.stdout.split(|&b| b == 0).filter(|r| !r.is_empty()) {
        let Some(tab) = record.iter().position(|&b| b == b'\t') else {
            continue;
        };
        let meta = &record[..tab];
        let path = &record[tab + 1..];
        let mode = meta.split(|&b| b == b' ').next().unwrap_or(b"");
        if split_safe_rel_path(path).is_err() {
            continue;
        }
        if mode == b"160000" {
            submodules.insert(path.to_vec());
            continue;
        }
        path_set.insert(path.to_vec());
    }

    // `git ls-files -z --others --exclude-standard` reports untracked nested git repositories as
    // directory entries ending with a trailing `/`; record them in `submodules` so capture skips
    // them AND restore refuses writing into separate nested git repositories.
    for path in others.stdout.split(|&b| b == 0).filter(|r| !r.is_empty()) {
        if let Some(nested) = path.strip_suffix(b"/") {
            if split_safe_rel_path(nested).is_ok() {
                submodules.insert(nested.to_vec());
            }
            continue;
        }
        if split_safe_rel_path(path).is_err() {
            continue;
        }
        if submodules.iter().any(|sub| path_is_under(path, sub)) {
            continue;
        }
        path_set.insert(path.to_vec());
    }

    let submodules: Vec<Vec<u8>> = submodules.into_iter().collect();

    // Also drop any path that falls inside a recorded submodule or nested git repo prefix.
    let paths: Vec<Vec<u8>> = path_set
        .into_iter()
        .filter(|p| !submodules.iter().any(|sub| path_is_under(p, sub)))
        .collect();

    ensure!(
        paths.len() <= MAX_SNAPSHOT_FILES,
        "worktree has {} files, exceeding checkpoint cap of {MAX_SNAPSHOT_FILES}",
        paths.len()
    );

    Ok(WorktreeListing { paths, submodules })
}

// =============================================================================
// Race-free POSIX `*at` + `O_NOFOLLOW` filesystem primitives
// =============================================================================

fn cstring_component(comp: &[u8]) -> Result<CString> {
    CString::new(comp).context("path component contains interior NUL")
}

/// Open canonical `worktree_root` as an `OwnedFd` with `O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`.
fn open_root_dir_fd(worktree_root: &Path) -> Result<OwnedFd> {
    let cpath = CString::new(worktree_root.as_os_str().as_bytes())
        .context("worktree root contains NUL")?;
    // SAFETY: `cpath` is a valid NUL-terminated path and flags request a read-only directory fd.
    let fd = unsafe {
        libc::open(
            cpath.as_ptr(),
            libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
        )
    };
    if fd < 0 {
        return Err(std::io::Error::last_os_error())
            .with_context(|| format!("opening worktree root {}", worktree_root.display()));
    }
    // SAFETY: `fd` is a valid open file descriptor just returned by `libc::open`.
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

/// Open an immediate child directory of `dir_fd` strictly without following symlinks.
fn open_child_dir_nofollow(dir_fd: &OwnedFd, comp: &[u8]) -> std::io::Result<OwnedFd> {
    let name = CString::new(comp)
        .map_err(|_| std::io::Error::new(std::io::ErrorKind::InvalidInput, "NUL in path"))?;
    // SAFETY: `dir_fd` is an open directory fd, `name` is NUL-terminated.
    let fd = unsafe {
        libc::openat(
            dir_fd.as_raw_fd(),
            name.as_ptr(),
            libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
        )
    };
    if fd < 0 {
        return Err(std::io::Error::last_os_error());
    }
    // SAFETY: `fd` was just opened by `openat`.
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

/// Open parent directory chain under `root_fd` strictly without creating directories or following
/// symlinks. Returns `Ok(None)` if any intermediate component does not exist (`ENOENT`) or is not
/// a directory (`ENOTDIR` / `ELOOP`, e.g., a tracked directory replaced on disk by a file or symlink).
fn open_parent_existing(root_fd: &OwnedFd, parent_comps: &[&[u8]]) -> Result<Option<OwnedFd>> {
    if parent_comps.is_empty() {
        let dup = unsafe {
            libc::fcntl(
                root_fd.as_raw_fd(),
                libc::F_DUPFD_CLOEXEC,
                0 as libc::c_int,
            )
        };
        if dup < 0 {
            return Err(std::io::Error::last_os_error()).context("duplicating root_fd");
        }
        return Ok(Some(unsafe { OwnedFd::from_raw_fd(dup) }));
    }
    let is_absent_dir = |err: &std::io::Error| {
        matches!(
            err.raw_os_error(),
            Some(libc::ENOENT | libc::ENOTDIR | libc::ELOOP)
        )
    };
    let mut cur = match open_child_dir_nofollow(root_fd, parent_comps[0]) {
        Ok(fd) => fd,
        Err(ref err) if is_absent_dir(err) => return Ok(None),
        Err(err) => {
            return Err(err).context("walking parent directory without following symlinks")
        }
    };
    for comp in &parent_comps[1..] {
        cur = match open_child_dir_nofollow(&cur, comp) {
            Ok(fd) => fd,
            Err(ref err) if is_absent_dir(err) => return Ok(None),
            Err(err) => {
                return Err(err).context("walking parent directory without following symlinks")
            }
        };
    }
    Ok(Some(cur))
}

/// Open or create parent directory chain under `root_fd`, strictly refusing symlinks at every hop.
fn open_or_create_parent_dir(root_fd: &OwnedFd, parent_comps: &[&[u8]]) -> Result<OwnedFd> {
    let dup = unsafe {
        libc::fcntl(
            root_fd.as_raw_fd(),
            libc::F_DUPFD_CLOEXEC,
            0 as libc::c_int,
        )
    };
    if dup < 0 {
        return Err(std::io::Error::last_os_error()).context("duplicating root_fd");
    }
    let mut cur = unsafe { OwnedFd::from_raw_fd(dup) };
    for comp in parent_comps {
        match open_child_dir_nofollow(&cur, comp) {
            Ok(next) => {
                cur = next;
                continue;
            }
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
                let cname = cstring_component(comp)?;
                // SAFETY: `cur` is a valid directory fd and `cname` is NUL-terminated.
                let rc = unsafe { libc::mkdirat(cur.as_raw_fd(), cname.as_ptr(), 0o755) };
                if rc < 0 {
                    let mk_err = std::io::Error::last_os_error();
                    if mk_err.kind() != std::io::ErrorKind::AlreadyExists {
                        return Err(mk_err).context("mkdirat during restore");
                    }
                }
                cur = open_child_dir_nofollow(&cur, comp)
                    .context("opening newly created directory without following symlinks")?;
            }
            Err(err) => {
                return Err(err).context("parent component is not a real directory (symlink or file blocked)");
            }
        }
    }
    Ok(cur)
}

/// RAII wrapper around `*mut libc::DIR` ensuring `closedir` always runs.
struct DirGuard(*mut libc::DIR);

impl Drop for DirGuard {
    fn drop(&mut self) {
        if !self.0.is_null() {
            // SAFETY: `self.0` was returned by `libc::fdopendir` and has not yet been closed.
            unsafe {
                libc::closedir(self.0);
            }
        }
    }
}

/// Zero the calling thread's `errno` before `readdir(3)` so EOF (`errno == 0`) can be
/// distinguished reliably from mid-directory I/O errors on both Linux and macOS.
fn reset_errno() {
    #[cfg(target_os = "macos")]
    // SAFETY: `__error()` returns a valid thread-local `*mut c_int` on macOS.
    unsafe {
        *libc::__error() = 0;
    }
    #[cfg(target_os = "linux")]
    // SAFETY: `__errno_location()` returns a valid thread-local `*mut c_int` on Linux.
    unsafe {
        *libc::__errno_location() = 0;
    }
}

/// Verify recursively that every non-directory entry beneath `dir_fd` (`prefix`) is scheduled for
/// deletion in `delete_set` AND that every nested subdirectory will become empty via `to_delete`.
/// Returns `Ok(true)` if the directory will be empty once `to_delete` is unlinked.
fn dir_will_empty_after_deletes(
    dir_fd: OwnedFd,
    prefix: &[u8],
    delete_set: &HashSet<&[u8]>,
    depth: usize,
) -> Result<bool> {
    ensure!(depth <= 128, "directory depth exceeds preflight cap");
    // SAFETY: `fdopendir` takes ownership of `raw` on success; on failure `dir_fd` drops normally.
    let raw = dir_fd.as_raw_fd();
    let dir_ptr = unsafe { libc::fdopendir(raw) };
    if dir_ptr.is_null() {
        return Err(std::io::Error::last_os_error()).context("fdopendir during restore preflight");
    }
    std::mem::forget(dir_fd);
    let guard = DirGuard(dir_ptr);

    let mut saw_any_deleted = false;
    loop {
        reset_errno();
        // SAFETY: `guard.0` is a live `DIR*`; `readdir` returns NULL on EOF or error.
        let ent = unsafe { libc::readdir(guard.0) };
        if ent.is_null() {
            let err = std::io::Error::last_os_error();
            if err.raw_os_error().unwrap_or(0) != 0 {
                return Err(err).context("readdir during restore preflight");
            }
            break;
        }
        // SAFETY: `d_name` is a NUL-terminated C string inside the returned `dirent`.
        let name = unsafe { CStr::from_ptr((*ent).d_name.as_ptr()) }.to_bytes();
        if name == b"." || name == b".." {
            continue;
        }
        let mut child_rel = Vec::with_capacity(prefix.len() + 1 + name.len());
        child_rel.extend_from_slice(prefix);
        child_rel.push(b'/');
        child_rel.extend_from_slice(name);

        let cname = cstring_component(name)?;
        let mut st: libc::stat = unsafe { std::mem::zeroed() };
        // SAFETY: `dirfd(guard.0)` is valid while `guard` is alive; `AT_SYMLINK_NOFOLLOW` avoids
        // dereferencing symlinks.
        let rc = unsafe {
            libc::fstatat(
                libc::dirfd(guard.0),
                cname.as_ptr(),
                &mut st,
                libc::AT_SYMLINK_NOFOLLOW,
            )
        };
        if rc < 0 {
            let err = std::io::Error::last_os_error();
            if err.kind() == std::io::ErrorKind::NotFound {
                continue;
            }
            return Err(err).context("fstatat during restore preflight");
        }
        if (st.st_mode & libc::S_IFMT) == libc::S_IFDIR {
            let sub_fd = unsafe {
                libc::openat(
                    libc::dirfd(guard.0),
                    cname.as_ptr(),
                    libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
                )
            };
            if sub_fd < 0 {
                return Err(std::io::Error::last_os_error())
                    .context("openat subdirectory during restore preflight");
            }
            let sub_owned = unsafe { OwnedFd::from_raw_fd(sub_fd) };
            // A nested empty subdirectory with no deleted files beneath it will NOT be pruned by
            // `prune_empty_parents_nofollow`, which would block replacing `prefix` with a file.
            if !dir_will_empty_after_deletes(sub_owned, &child_rel, delete_set, depth + 1)? {
                return Ok(false);
            }
            saw_any_deleted = true;
        } else if delete_set.contains(child_rel.as_slice()) {
            saw_any_deleted = true;
        } else {
            return Ok(false);
        }
    }
    // Root target directory at depth 0 may already be empty (`!saw_any_deleted` is fine at depth 0;
    // `write_leaf_atomic_nofollow` unlinks an empty dir at leaf), whereas a nested subdir at
    // depth > 0 requires at least one deleted descendant so `prune_empty_parents_nofollow` removes it.
    Ok(depth == 0 || saw_any_deleted)
}

/// Strictly read-only pre-flight check run BEFORE modifying or deleting a single byte on disk.
///
/// Catches obstacles invisible to `git ls-files` (gitignored symlinks/files blocking an ancestor
/// directory, or directories containing gitignored files/empty subdirs at a target file path) so
/// `restore_tree_delta` fails cleanly with ZERO partial mutations on disk.
fn preflight_restore_obstacles(
    root_fd: &OwnedFd,
    to_delete: &[Vec<u8>],
    to_write: &[(Vec<u8>, TreeEntry)],
) -> Result<()> {
    let delete_set: HashSet<&[u8]> = to_delete.iter().map(Vec::as_slice).collect();
    for (path, _) in to_write {
        let comps = split_safe_rel_path(path)?;
        let (leaf, parents) = comps.split_last().context("empty path components")?;

        let dup = unsafe {
            libc::fcntl(
                root_fd.as_raw_fd(),
                libc::F_DUPFD_CLOEXEC,
                0 as libc::c_int,
            )
        };
        if dup < 0 {
            return Err(std::io::Error::last_os_error()).context("duplicating root_fd for preflight");
        }
        let mut cur = unsafe { OwnedFd::from_raw_fd(dup) };
        let mut prefix = Vec::with_capacity(path.len());
        let mut all_parents_exist = true;

        for comp in parents {
            if !prefix.is_empty() {
                prefix.push(b'/');
            }
            prefix.extend_from_slice(comp);
            let cname = cstring_component(comp)?;
            let mut st: libc::stat = unsafe { std::mem::zeroed() };
            let rc = unsafe {
                libc::fstatat(
                    cur.as_raw_fd(),
                    cname.as_ptr(),
                    &mut st,
                    libc::AT_SYMLINK_NOFOLLOW,
                )
            };
            if rc < 0 {
                let err = std::io::Error::last_os_error();
                if err.kind() == std::io::ErrorKind::NotFound {
                    all_parents_exist = false;
                    break;
                }
                return Err(err).context("fstatat ancestor during restore preflight");
            }
            if (st.st_mode & libc::S_IFMT) == libc::S_IFDIR {
                cur = open_child_dir_nofollow(&cur, comp)
                    .context("opening ancestor dir during restore preflight")?;
            } else {
                // An existing file/symlink occupies a required parent directory. Only legal if
                // `to_delete` will unlink it before writes begin.
                ensure!(
                    delete_set.contains(prefix.as_slice()),
                    "cannot restore {}: obstacle at {} (gitignored file or symlink)",
                    String::from_utf8_lossy(path),
                    String::from_utf8_lossy(&prefix)
                );
                all_parents_exist = false;
                break;
            }
        }

        if all_parents_exist {
            let leaf_cstr = cstring_component(leaf)?;
            let mut leaf_st: libc::stat = unsafe { std::mem::zeroed() };
            let rc = unsafe {
                libc::fstatat(
                    cur.as_raw_fd(),
                    leaf_cstr.as_ptr(),
                    &mut leaf_st,
                    libc::AT_SYMLINK_NOFOLLOW,
                )
            };
            if rc == 0 && (leaf_st.st_mode & libc::S_IFMT) == libc::S_IFDIR {
                let leaf_dir = open_child_dir_nofollow(&cur, leaf)
                    .context("opening leaf directory during restore preflight")?;
                ensure!(
                    dir_will_empty_after_deletes(leaf_dir, path, &delete_set, 0)?,
                    "cannot restore {}: non-empty directory contains entries outside snapshot (e.g. gitignored files)",
                    String::from_utf8_lossy(path)
                );
            }
        }
    }
    Ok(())
}

/// Read an existing leaf under `root_fd` without following symlinks at any component.
///
/// Returns `Ok(None)` if the entry vanished (`ENOENT`) or is a directory/FIFO/socket/device.
/// Enforces `MAX_SNAPSHOT_FILE_BYTES` on regular files.
fn read_leaf_nofollow(
    root_fd: &OwnedFd,
    rel_path: &[u8],
) -> Result<Option<(EntryMode, Vec<u8>)>> {
    let comps = split_safe_rel_path(rel_path)?;
    let (leaf, parents) = comps.split_last().context("empty path components")?;
    let Some(parent_fd) = open_parent_existing(root_fd, parents)? else {
        return Ok(None);
    };
    let cname = cstring_component(leaf)?;
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    // SAFETY: `fstatat` with `AT_SYMLINK_NOFOLLOW` inspects the leaf itself without dereferencing.
    let rc = unsafe {
        libc::fstatat(
            parent_fd.as_raw_fd(),
            cname.as_ptr(),
            &mut st,
            libc::AT_SYMLINK_NOFOLLOW,
        )
    };
    if rc < 0 {
        let err = std::io::Error::last_os_error();
        if err.kind() == std::io::ErrorKind::NotFound {
            return Ok(None);
        }
        return Err(err).context("fstatat on worktree entry");
    }
    let ftype = st.st_mode & libc::S_IFMT;
    if ftype == libc::S_IFLNK {
        // Read exact symlink target bytes via `readlinkat`.
        let mut cap = (st.st_size.saturating_add(1).max(256) as usize).min(64 * 1024);
        loop {
            let mut buf = vec![0u8; cap];
            // SAFETY: `buf` is valid for `cap` bytes, `parent_fd` is open, `cname` is NUL-terminated.
            let n = unsafe {
                libc::readlinkat(
                    parent_fd.as_raw_fd(),
                    cname.as_ptr(),
                    buf.as_mut_ptr() as *mut libc::c_char,
                    buf.len(),
                )
            };
            if n < 0 {
                let err = std::io::Error::last_os_error();
                if err.kind() == std::io::ErrorKind::NotFound {
                    return Ok(None);
                }
                return Err(err).context("readlinkat on symlink");
            }
            let n = n as usize;
            if n < buf.len() {
                buf.truncate(n);
                return Ok(Some((EntryMode::Symlink, buf)));
            }
            ensure!(cap < 64 * 1024, "symlink target exceeds 64 KiB cap");
            cap = (cap * 2).min(64 * 1024);
        }
    }
    if ftype != libc::S_IFREG {
        // Skip directories (including nested git repos), sockets, FIFOs, and device nodes.
        return Ok(None);
    }
    // SAFETY: open regular file strictly without following symlinks (`O_NOFOLLOW`), and with
    // `O_NONBLOCK` so a local TOCTOU swap to a FIFO/named pipe can never hang this worker thread.
    let fd = unsafe {
        libc::openat(
            parent_fd.as_raw_fd(),
            cname.as_ptr(),
            libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC,
        )
    };
    if fd < 0 {
        let err = std::io::Error::last_os_error();
        if err.kind() == std::io::ErrorKind::NotFound {
            return Ok(None);
        }
        return Err(err).context("openat regular file with O_NOFOLLOW");
    }
    // SAFETY: `fd` was just opened by `openat`.
    let file = unsafe { File::from_raw_fd(fd) };
    let meta = file.metadata().context("fstat opened file")?;
    if !meta.is_file() {
        return Ok(None);
    }
    // Match Git's canonical `create_ce_mode`: user-execute bit (`S_IXUSR` / `0o100`).
    let mode = if (meta.permissions().mode() & 0o100) != 0 {
        EntryMode::Executable
    } else {
        EntryMode::File
    };
    ensure!(
        meta.len() <= MAX_SNAPSHOT_FILE_BYTES as u64,
        "file exceeds {MAX_SNAPSHOT_FILE_BYTES}-byte checkpoint cap"
    );
    let mut buf = Vec::with_capacity((meta.len() as usize).min(1024 * 1024));
    file.take((MAX_SNAPSHOT_FILE_BYTES + 1) as u64)
        .read_to_end(&mut buf)
        .context("reading worktree file")?;
    ensure!(
        buf.len() <= MAX_SNAPSHOT_FILE_BYTES,
        "file grew past {MAX_SNAPSHOT_FILE_BYTES}-byte checkpoint cap while reading"
    );
    Ok(Some((mode, buf)))
}

/// Unlink a regular file or symlink at `rel_path` under `root_fd` without following symlinks.
/// Returns `Ok(true)` if removed, `Ok(false)` if already absent.
fn unlink_leaf_nofollow(root_fd: &OwnedFd, rel_path: &[u8]) -> Result<bool> {
    let comps = split_safe_rel_path(rel_path)?;
    let (leaf, parents) = comps.split_last().context("empty path components")?;
    let Some(parent_fd) = open_parent_existing(root_fd, parents)? else {
        return Ok(false);
    };
    let cname = cstring_component(leaf)?;
    // SAFETY: `unlinkat(..., 0)` unlinks files/symlinks (never directories, never follows symlinks).
    let rc = unsafe { libc::unlinkat(parent_fd.as_raw_fd(), cname.as_ptr(), 0) };
    if rc < 0 {
        let err = std::io::Error::last_os_error();
        if err.kind() == std::io::ErrorKind::NotFound {
            return Ok(false);
        }
        return Err(err).context("unlinkat during restore");
    }
    Ok(true)
}

/// Remove empty ancestor directories strictly inside `root_fd` after deleting a file.
/// Silently stops at the first non-empty directory (preserving gitignored files).
fn prune_empty_parents_nofollow(root_fd: &OwnedFd, rel_path: &[u8]) {
    let Ok(comps) = split_safe_rel_path(rel_path) else {
        return;
    };
    if comps.len() <= 1 {
        return;
    }
    for depth in (1..comps.len()).rev() {
        let parents = &comps[..depth - 1];
        let dir_name = comps[depth - 1];
        let Ok(Some(parent_fd)) = open_parent_existing(root_fd, parents) else {
            break;
        };
        let Ok(cname) = cstring_component(dir_name) else {
            break;
        };
        // SAFETY: `AT_REMOVEDIR` only removes an empty directory, never follows symlinks.
        let rc = unsafe {
            libc::unlinkat(parent_fd.as_raw_fd(), cname.as_ptr(), libc::AT_REMOVEDIR)
        };
        if rc < 0 {
            // Stop as soon as a directory is non-empty (e.g. contains gitignored files) or busy.
            break;
        }
    }
}

/// Atomically write a regular file or symlink at `rel_path` under `root_fd` via a unique temp
/// sibling + `renameat`, strictly refusing symlinks at every directory component.
fn write_leaf_atomic_nofollow(
    root_fd: &OwnedFd,
    rel_path: &[u8],
    mode: EntryMode,
    bytes: &[u8],
    nonce: u64,
) -> Result<()> {
    let comps = split_safe_rel_path(rel_path)?;
    let (leaf, parents) = comps.split_last().context("empty path components")?;
    let parent_fd = open_or_create_parent_dir(root_fd, parents)?;
    let leaf_cstr = cstring_component(leaf)?;

    // If an empty directory currently occupies `leaf` (e.g., all files inside it were just deleted
    // in the delta), remove it before renaming our file/symlink into place.
    let mut existing_st: libc::stat = unsafe { std::mem::zeroed() };
    let has_existing = unsafe {
        libc::fstatat(
            parent_fd.as_raw_fd(),
            leaf_cstr.as_ptr(),
            &mut existing_st,
            libc::AT_SYMLINK_NOFOLLOW,
        )
    } == 0;
    if has_existing && (existing_st.st_mode & libc::S_IFMT) == libc::S_IFDIR {
        let rc = unsafe {
            libc::unlinkat(
                parent_fd.as_raw_fd(),
                leaf_cstr.as_ptr(),
                libc::AT_REMOVEDIR,
            )
        };
        if rc < 0 {
            return Err(std::io::Error::last_os_error())
                .context("cannot replace non-empty directory with restored file");
        }
    }

    static TEMP_NONCE: AtomicU64 = AtomicU64::new(1);
    let seq_nonce = TEMP_NONCE.fetch_add(1, Ordering::Relaxed);
    let tmp_name = format!(".cc-rw-{}-{nonce}-{seq_nonce}", std::process::id());
    let tmp_cstr = CString::new(tmp_name.as_bytes()).context("temp name NUL")?;

    match mode {
        EntryMode::File | EntryMode::Executable => {
            // SAFETY: `O_CREAT | O_EXCL | O_NOFOLLOW` creates a brand-new regular file with
            // `mode.file_perm() & ~umask` so restrictive process umasks are respected while
            // never creating world-writable files.
            let fd = unsafe {
                libc::openat(
                    parent_fd.as_raw_fd(),
                    tmp_cstr.as_ptr(),
                    libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL | libc::O_NOFOLLOW | libc::O_CLOEXEC,
                    mode.file_perm(),
                )
            };
            if fd < 0 {
                return Err(std::io::Error::last_os_error()).context("creating restore temp file");
            }
            // SAFETY: `fd` was just created by `openat`.
            let mut file = unsafe { File::from_raw_fd(fd) };
            let write_res = file.write_all(bytes).context("writing restored file bytes");
            drop(file);
            if let Err(err) = write_res {
                unsafe {
                    libc::unlinkat(parent_fd.as_raw_fd(), tmp_cstr.as_ptr(), 0);
                }
                return Err(err);
            }
        }
        EntryMode::Symlink => {
            let target_cstr = CString::new(bytes).context("restored symlink target contains NUL")?;
            // SAFETY: `symlinkat` creates a symlink inside `parent_fd` without dereferencing target.
            let rc = unsafe {
                libc::symlinkat(
                    target_cstr.as_ptr(),
                    parent_fd.as_raw_fd(),
                    tmp_cstr.as_ptr(),
                )
            };
            if rc < 0 {
                return Err(std::io::Error::last_os_error()).context("symlinkat during restore");
            }
        }
    }

    // SAFETY: POSIX `renameat` atomically replaces `leaf` (including over an existing symlink
    // without following it!).
    let rc = unsafe {
        libc::renameat(
            parent_fd.as_raw_fd(),
            tmp_cstr.as_ptr(),
            parent_fd.as_raw_fd(),
            leaf_cstr.as_ptr(),
        )
    };
    if rc < 0 {
        let err = std::io::Error::last_os_error();
        unsafe {
            libc::unlinkat(parent_fd.as_raw_fd(), tmp_cstr.as_ptr(), 0);
        }
        return Err(err).context("renameat during restore");
    }
    Ok(())
}

// =============================================================================
// Shadow repo capture (`git fast-import`), tree inspection, and delta restore
// =============================================================================

/// Build the isolated `git fast-import` command targeting `shadow_repo`, scrubbing all inherited
/// `SCRUBBED_GIT_ENVS` before applying `shadow_envs`.
fn build_fast_import_command(git: &Path, shadow_repo: &Path) -> tokio::process::Command {
    let envs = shadow_envs(shadow_repo);
    let mut command = tokio::process::Command::new(git);
    for var in SCRUBBED_GIT_ENVS {
        command.env_remove(var);
    }
    command
        .args([
            "-c",
            "core.hooksPath=/dev/null",
            "-c",
            "core.fsmonitor=false",
            "-c",
            "core.untrackedCache=false",
            "-c",
            "protocol.ext.allow=never",
            "fast-import",
            "--quiet",
            "--done",
            "--force",
        ])
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_PAGER", "cat")
        .env("GIT_OPTIONAL_LOCKS", "0")
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true);
    for (k, v) in &envs {
        command.env(k, v);
    }
    command
}

/// Stream the current worktree files into `shadow_repo` via one `git fast-import` commit pinned
/// at `full_ref` and return `(tree_oid, file_count)`.
/// Caller MUST hold `shadow_repo_gate(shadow_repo)` and the worktree's `git_gate`.
async fn capture_into_ref(
    git: &Path,
    shadow_repo: &Path,
    worktree_root: &Path,
    paths: &[Vec<u8>],
    full_ref: &str,
    deadline: Instant,
) -> Result<(String, usize)> {
    let envs = shadow_envs(shadow_repo);
    let mut command = build_fast_import_command(git, shadow_repo);

    let mut child = crate::spawn::spawn(&mut command).context("spawning git fast-import")?;
    let mut stdin = child.stdin.take().context("fast-import stdin not piped")?;
    let mut stderr = child.stderr.take().context("fast-import stderr not piped")?;
    // Keep up to 16 KiB of stderr for diagnostics and drain any excess to `sink()` so verbose
    // warnings never trigger `SIGPIPE` on a healthy `fast-import`.
    let mut err_task = tokio::spawn(async move {
        use tokio::io::AsyncReadExt;
        let mut buf = Vec::new();
        let _ = (&mut stderr).take(16 * 1024).read_to_end(&mut buf).await;
        let _ = tokio::io::copy(&mut stderr, &mut tokio::io::sink()).await;
        String::from_utf8_lossy(&buf).into_owned()
    });

    // Stream files one-by-one from a blocking worker into fast-import stdin through a tightly
    // bounded channel (capacity 2) so peak RAM stays bounded by a single file rather than the repo.
    let (tx, mut rx) = tokio::sync::mpsc::channel::<Vec<u8>>(2);
    let wt = worktree_root.to_path_buf();
    let owned_paths = paths.to_vec();
    let ref_owned = full_ref.to_string();
    let mut feeder = tokio::task::spawn_blocking(move || -> Result<usize> {
        let root_fd = open_root_dir_fd(&wt)?;
        let header = format!(
            "commit {ref_owned}\ncommitter CodeConnect <codeconnect@local> 0 +0000\ndata 10\ncheckpoint\ndeleteall\n"
        );
        if tx.blocking_send(header.into_bytes()).is_err() {
            bail!("fast-import closed stdin early");
        }
        let mut total_bytes: usize = 0;
        let mut captured_count: usize = 0;
        for rel in &owned_paths {
            if tx.is_closed() {
                bail!("fast-import closed stdin early");
            }
            let Some((mode, bytes)) = read_leaf_nofollow(&root_fd, rel)? else {
                continue;
            };
            total_bytes = total_bytes
                .checked_add(bytes.len())
                .context("snapshot total size overflow")?;
            ensure!(
                total_bytes <= MAX_SNAPSHOT_TOTAL_BYTES,
                "snapshot exceeds {MAX_SNAPSHOT_TOTAL_BYTES}-byte total cap"
            );
            let quoted = fast_import_quote_path(rel);
            let mut record = Vec::with_capacity(quoted.len() + bytes.len() + 48);
            record.extend_from_slice(b"M ");
            record.extend_from_slice(mode.as_octal().as_bytes());
            record.extend_from_slice(b" inline ");
            record.extend_from_slice(&quoted);
            record.push(b'\n');
            record.extend_from_slice(format!("data {}\n", bytes.len()).as_bytes());
            record.extend_from_slice(&bytes);
            record.push(b'\n');
            if tx.blocking_send(record).is_err() {
                bail!("fast-import closed stdin early");
            }
            captured_count += 1;
        }
        let _ = tx.blocking_send(b"\ndone\n".to_vec());
        Ok(captured_count)
    });

    // Note: if `timeout_at` fires mid-file, dropping `rx` causes `feeder` to terminate after its
    // current read-only `read_leaf_nofollow` call (bounded to <= 20 MiB).
    let stream_res = tokio::time::timeout_at(deadline, async {
        let mut write_err: Option<std::io::Error> = None;
        while let Some(bytes) = rx.recv().await {
            if let Err(err) = stdin.write_all(&bytes).await {
                write_err = Some(err);
                break;
            }
        }
        drop(rx);
        if write_err.is_none() {
            if let Err(err) = stdin.shutdown().await {
                write_err = Some(err);
            }
        }
        drop(stdin);
        if let Some(err) = write_err {
            // Collect `fast-import`'s actual stderr diagnostic before surfacing the pipe error.
            let _ = child.wait().await;
            let stderr_text = (&mut err_task).await.unwrap_or_default();
            let detail = stderr_text.trim();
            if detail.is_empty() {
                return Err(err).context("writing to git fast-import");
            }
            bail!("git fast-import rejected stream ({err}): {detail}");
        }
        let captured_count = (&mut feeder)
            .await
            .context("checkpoint feeder task panicked")??;
        let status = child
            .wait()
            .await
            .context("waiting for git fast-import exit")?;
        let stderr_text = (&mut err_task).await.unwrap_or_default();
        ensure!(
            status.success(),
            "git fast-import failed ({status}): {}",
            stderr_text.trim()
        );
        Ok::<usize, anyhow::Error>(captured_count)
    })
    .await;

    let captured_count = match stream_res {
        Ok(Ok(count)) => count,
        Ok(Err(err)) => {
            err_task.abort();
            let _ = child.kill().await;
            let _ = child.wait().await;
            return Err(err);
        }
        Err(_) => {
            err_task.abort();
            let _ = child.kill().await;
            let _ = child.wait().await;
            bail!("git fast-import timed out");
        }
    };

    let tree_ref = format!("{full_ref}^{{tree}}");
    let rev = run_exact(
        git,
        None,
        &["rev-parse", "--verify", &tree_ref],
        &envs,
        None,
        remaining_timeout(deadline)?,
        PROBE_CAP,
    )
    .await?;
    ensure!(
        rev.ok,
        "resolving snapshot tree OID failed: {}",
        rev.stderr.trim()
    );
    let tree_oid = String::from_utf8(rev.stdout)
        .context("non-UTF8 tree OID")?
        .trim()
        .to_string();
    ensure!(
        is_valid_sha1(&tree_oid),
        "unexpected tree OID {tree_oid:?}"
    );
    Ok((tree_oid, captured_count))
}

/// Case-fold a path for case-insensitive filesystems (macOS APFS), using full Unicode lowercasing
/// when valid UTF-8 and ASCII lowercasing for arbitrary raw Unix byte paths.
fn fold_path_for_apfs(path: &[u8]) -> Vec<u8> {
    match std::str::from_utf8(path) {
        Ok(s) => s.to_lowercase().into_bytes(),
        Err(_) => path.to_ascii_lowercase(),
    }
}

/// Validate a parsed snapshot tree for conflicting ancestor prefixes.
///
/// Rejects:
/// - any entry whose exact directory ancestor `P` is also a file/symlink entry in the tree
///   (checking every ancestor avoids ASCII sort gaps like `a`, `a-file`, `a/evil` where `-`
///   `0x2d` sorts between `a` and `/` `0x2f`), and
/// - any entry whose case-folded ancestor matches another file or symlink entry (prevents APFS
///   case-folding symlink escapes like `Sub -> /outside` + `sub/evil` or `Ä -> /outside` +
///   `ä/evil` as well as mid-restore dir/file collisions on macOS).
fn validate_tree_entries(entries: &BTreeMap<Vec<u8>, TreeEntry>) -> Result<()> {
    let folded_paths: HashSet<Vec<u8>> = entries.keys().map(|p| fold_path_for_apfs(p)).collect();
    for path in entries.keys() {
        for (idx, &b) in path.iter().enumerate() {
            if b != b'/' {
                continue;
            }
            let prefix = &path[..idx];
            ensure!(
                !entries.contains_key(prefix),
                "snapshot tree contains conflicting path prefix"
            );
            ensure!(
                !folded_paths.contains(&fold_path_for_apfs(prefix)),
                "snapshot tree contains case-folded path prefix conflict"
            );
        }
    }
    Ok(())
}

/// Parse `git ls-tree -r -z --full-tree <tree_oid>` into a validated `BTreeMap<Vec<u8>, TreeEntry>`.
///
/// Enforces:
/// - `shadow_repo` is a real directory (not a symlink)
/// - only regular (`100644`), executable (`100755`), or symlink (`120000`) blobs
/// - safe relative paths (no `.git`, no `..`, no leading `/`, no `\0`)
/// - zero path-prefix collisions (exact and APFS case-folded)
/// - `entries.len() <= MAX_SNAPSHOT_FILES`
async fn read_shadow_tree(
    git: &Path,
    shadow_repo: &Path,
    tree_oid: &str,
    deadline: Instant,
) -> Result<BTreeMap<Vec<u8>, TreeEntry>> {
    ensure!(is_valid_sha1(tree_oid), "invalid tree OID: {tree_oid}");
    verify_shadow_repo_dir(shadow_repo).await?;
    if tree_oid == EMPTY_TREE_OID {
        return Ok(BTreeMap::new());
    }
    let envs = shadow_envs(shadow_repo);
    let kind = run_exact(
        git,
        None,
        &["cat-file", "-t", tree_oid],
        &envs,
        None,
        remaining_timeout(deadline)?,
        PROBE_CAP,
    )
    .await?;
    ensure!(
        kind.ok && kind.stdout.trim_ascii() == b"tree",
        "snapshot object {tree_oid} is missing or not a git tree: {}",
        kind.stderr.trim()
    );

    let listed = run_exact(
        git,
        None,
        &["ls-tree", "-r", "-z", "--full-tree", tree_oid],
        &envs,
        None,
        remaining_timeout(deadline)?,
        LISTING_CAP,
    )
    .await?;
    ensure!(
        listed.ok,
        "git ls-tree failed for {tree_oid}: {}",
        listed.stderr.trim()
    );

    // Format of each record: `<mode> <type> <oid>\t<path>\0`
    let mut entries: BTreeMap<Vec<u8>, TreeEntry> = BTreeMap::new();
    for record in listed.stdout.split(|&b| b == 0).filter(|r| !r.is_empty()) {
        let tab = record
            .iter()
            .position(|&b| b == b'\t')
            .context("malformed ls-tree record (missing tab)")?;
        let meta = &record[..tab];
        let path = &record[tab + 1..];
        let mut cols = meta.split(|&b| b == b' ');
        let mode_raw = cols.next().context("ls-tree missing mode")?;
        let obj_type = cols.next().context("ls-tree missing type")?;
        let oid_raw = cols.next().context("ls-tree missing oid")?;
        ensure!(obj_type == b"blob", "unsupported object type in snapshot tree");
        let mode = EntryMode::parse(mode_raw).context("unsupported file mode in snapshot tree")?;
        let oid = std::str::from_utf8(oid_raw)
            .context("non-UTF8 blob oid")?
            .to_string();
        ensure!(is_valid_sha1(&oid), "invalid blob oid in snapshot tree");
        split_safe_rel_path(path)?;
        ensure!(
            entries.insert(path.to_vec(), TreeEntry { mode, oid }).is_none(),
            "duplicate path in snapshot tree"
        );
        ensure!(
            entries.len() <= MAX_SNAPSHOT_FILES,
            "snapshot tree exceeds {MAX_SNAPSHOT_FILES} files"
        );
    }

    validate_tree_entries(&entries)?;

    Ok(entries)
}

/// Scan current worktree files in pure Rust (`openat(O_NOFOLLOW)` + `ring` SHA-1) without writing
/// anything to `<shadow.git>`. Used by read-only `preview_affected_files` and no-backup restores.
async fn scan_current_worktree_entries(
    worktree_root: &Path,
    paths: &[Vec<u8>],
) -> Result<BTreeMap<Vec<u8>, TreeEntry>> {
    let wt = worktree_root.to_path_buf();
    let owned_paths = paths.to_vec();
    tokio::task::spawn_blocking(move || -> Result<BTreeMap<Vec<u8>, TreeEntry>> {
        let root_fd = open_root_dir_fd(&wt)?;
        let mut total_bytes: usize = 0;
        let mut map = BTreeMap::new();
        for rel in owned_paths {
            let Some((mode, bytes)) = read_leaf_nofollow(&root_fd, &rel)? else {
                continue;
            };
            total_bytes = total_bytes
                .checked_add(bytes.len())
                .context("worktree scan size overflow")?;
            ensure!(
                total_bytes <= MAX_SNAPSHOT_TOTAL_BYTES,
                "worktree exceeds {MAX_SNAPSHOT_TOTAL_BYTES}-byte scan cap"
            );
            let oid = git_blob_sha1_hex(&bytes);
            map.insert(rel, TreeEntry { mode, oid });
        }
        Ok(map)
    })
    .await
    .context("worktree scan task panicked")?
}

/// Validate all blobs required by `to_write` upfront via one `git cat-file --batch-check` call:
/// - every OID exists in `shadow_repo` and is a `blob`
/// - every individual blob is `<= MAX_SNAPSHOT_FILE_BYTES`
/// - expanded cumulative bytes across ALL `to_write` entries (even when entries share one OID)
///   is `<= MAX_SNAPSHOT_TOTAL_BYTES`, blocking deduplicated zip-bomb restores
///
/// Returns `oid -> byte_size` for streaming batch fetches.
async fn check_restore_blobs(
    git: &Path,
    shadow_repo: &Path,
    to_write: &[(Vec<u8>, TreeEntry)],
    deadline: Instant,
) -> Result<HashMap<String, usize>> {
    if to_write.is_empty() {
        return Ok(HashMap::new());
    }
    verify_shadow_repo_dir(shadow_repo).await?;
    let unique: BTreeSet<&str> = to_write.iter().map(|(_, e)| e.oid.as_str()).collect();
    for oid in &unique {
        ensure!(is_valid_sha1(oid), "invalid blob OID {oid}");
    }
    let envs = shadow_envs(shadow_repo);
    let mut check_in = Vec::with_capacity(unique.len() * 41);
    for oid in &unique {
        check_in.extend_from_slice(oid.as_bytes());
        check_in.push(b'\n');
    }
    let check_out = run_exact(
        git,
        None,
        &["cat-file", "--batch-check"],
        &envs,
        Some(&check_in),
        remaining_timeout(deadline)?,
        LISTING_CAP,
    )
    .await?;
    ensure!(
        check_out.ok,
        "git cat-file --batch-check failed: {}",
        check_out.stderr.trim()
    );

    let mut sizes: HashMap<String, usize> = HashMap::with_capacity(unique.len());
    for line in check_out.stdout.split(|&b| b == b'\n').filter(|l| !l.is_empty()) {
        let text = std::str::from_utf8(line).context("non-UTF8 batch-check line")?;
        let mut parts = text.split(' ');
        let oid = parts.next().context("missing oid in batch-check")?;
        let kind = parts.next().context("missing kind in batch-check")?;
        ensure!(
            kind == "blob",
            "expected blob for {oid}, got {kind:?}"
        );
        let size: usize = parts
            .next()
            .context("missing size in batch-check")?
            .parse()
            .context("invalid blob size in batch-check")?;
        ensure!(
            size <= MAX_SNAPSHOT_FILE_BYTES,
            "restored blob {oid} ({size} bytes) exceeds {MAX_SNAPSHOT_FILE_BYTES}-byte cap"
        );
        sizes.insert(oid.to_string(), size);
    }
    ensure!(
        sizes.len() == unique.len(),
        "cat-file --batch-check returned {} rows for {} blobs",
        sizes.len(),
        unique.len()
    );

    // Enforce cumulative cap over EXPANDED disk write bytes across every target entry.
    let mut expanded_total: usize = 0;
    for (_, entry) in to_write {
        let sz = *sizes
            .get(&entry.oid)
            .with_context(|| format!("missing batch-check size for {}", entry.oid))?;
        expanded_total = expanded_total
            .checked_add(sz)
            .context("restore expanded total byte count overflow")?;
        ensure!(
            expanded_total <= MAX_SNAPSHOT_TOTAL_BYTES,
            "restore expanded bytes ({expanded_total}) exceeds {MAX_SNAPSHOT_TOTAL_BYTES}-byte cap"
        );
    }

    Ok(sizes)
}

/// Fetch one bounded chunk of validated blobs (`<= BATCH_TARGET_BYTES`) via `git cat-file --batch`,
/// verifying exact `<oid> blob <size>\n<bytes>\n` framing.
async fn fetch_blob_batch(
    git: &Path,
    shadow_repo: &Path,
    batch_oids: &[(String, usize)],
    deadline: Instant,
) -> Result<HashMap<String, Vec<u8>>> {
    if batch_oids.is_empty() {
        return Ok(HashMap::new());
    }
    let envs = shadow_envs(shadow_repo);
    let mut stdin_buf = Vec::with_capacity(batch_oids.len() * 41);
    for (oid, _) in batch_oids {
        stdin_buf.extend_from_slice(oid.as_bytes());
        stdin_buf.push(b'\n');
    }
    let out = run_exact(
        git,
        None,
        &["cat-file", "--batch"],
        &envs,
        Some(&stdin_buf),
        remaining_timeout(deadline)?,
        BATCH_STDOUT_CAP,
    )
    .await?;
    ensure!(
        out.ok,
        "git cat-file --batch failed: {}",
        out.stderr.trim()
    );

    let mut result: HashMap<String, Vec<u8>> = HashMap::with_capacity(batch_oids.len());
    let mut cursor = 0usize;
    let data = &out.stdout;
    for (expected_oid, expected_size) in batch_oids {
        let nl = data[cursor..]
            .iter()
            .position(|&b| b == b'\n')
            .context("truncated cat-file --batch header")?;
        let header = std::str::from_utf8(&data[cursor..cursor + nl])
            .context("non-UTF8 cat-file --batch header")?;
        let expected_header = format!("{expected_oid} blob {expected_size}");
        ensure!(
            header == expected_header,
            "cat-file framing mismatch: expected {expected_header:?}, got {header:?}"
        );
        cursor += nl + 1;
        let end = cursor
            .checked_add(*expected_size)
            .context("cat-file offset overflow")?;
        ensure!(
            end < data.len() && data[end] == b'\n',
            "truncated cat-file --batch payload for {expected_oid}"
        );
        result.insert(expected_oid.clone(), data[cursor..end].to_vec());
        cursor = end + 1;
    }
    ensure!(
        cursor == data.len(),
        "unexpected trailing bytes from git cat-file --batch"
    );
    Ok(result)
}

/// Capture a pre-turn snapshot of the git worktree containing `cwd`, pinned under
/// `refs/codeconnect/checkpoints/<session_uid>/<ref_suffix>` in the isolated shadow bare repo.
///
/// Caller MUST hold `daemon.git_gate(cwd)` before calling so concurrent git actions cannot
/// race with the read-only `ls-files` + `openat` scan.
pub(crate) async fn capture_snapshot(
    root: &Path,
    cwd: &str,
    session_uid: &str,
    ref_suffix: &str,
    configured_git: Option<&str>,
    timeout: Duration,
) -> Result<CapturedSnapshot> {
    ensure!(
        is_safe_ref_segment(session_uid),
        "unsafe session_uid ref segment"
    );
    ensure!(
        is_safe_ref_segment(ref_suffix),
        "unsafe ref_suffix segment"
    );
    let deadline = Instant::now() + timeout;
    let git = resolve_git_bin(configured_git).await?;
    let geom = probe_repo_geometry(&git, Path::new(cwd), deadline).await?;
    let listing = list_worktree_paths(&git, &geom.worktree_root, deadline).await?;
    let shadow_repo = shadow_repo_path(root, &geom.common_dir);

    let full_ref = format!("refs/codeconnect/checkpoints/{session_uid}/{ref_suffix}");
    let shadow_gate = shadow_repo_gate(&shadow_repo).await;
    let _shadow_guard = shadow_gate.lock().await;
    ensure_shadow_repo(&git, &shadow_repo, deadline).await?;
    let (tree_oid, file_count) = capture_into_ref(
        &git,
        &shadow_repo,
        &geom.worktree_root,
        &listing.paths,
        &full_ref,
        deadline,
    )
    .await?;

    Ok(CapturedSnapshot {
        worktree_root: geom.worktree_root.to_string_lossy().into_owned(),
        shadow_repo,
        head_oid: geom.head_oid,
        tree_oid,
        file_count,
    })
}

/// Compute the sorted list of relative paths that restoring `target_tree_oid` onto `worktree_root`
/// would add, modify (content or executable/symlink mode), or delete.
///
/// **Strictly read-only**: creates zero refs and writes zero objects into `<shadow.git>`.
#[allow(dead_code)] // Consumed by Phase 2.3 PreviewRewind.
pub(crate) async fn preview_affected_files(
    root: &Path,
    worktree_root: &str,
    target_tree_oid: &str,
    configured_git: Option<&str>,
    timeout: Duration,
) -> Result<Vec<String>> {
    ensure!(is_valid_sha1(target_tree_oid), "invalid target_tree_oid");
    let deadline = Instant::now() + timeout;
    let git = resolve_git_bin(configured_git).await?;
    let wt_owned = PathBuf::from(worktree_root);
    let expected_wt = tokio::task::spawn_blocking(move || std::fs::canonicalize(&wt_owned))
        .await
        .context("worktree canonicalization task panicked")?
        .with_context(|| format!("canonicalizing worktree_root {worktree_root}"))?;
    let geom = probe_repo_geometry(&git, &expected_wt, deadline).await?;
    ensure!(
        geom.worktree_root == expected_wt,
        "worktree_root mismatch: expected {}, resolved {}",
        expected_wt.display(),
        geom.worktree_root.display()
    );
    let shadow_repo = shadow_repo_path(root, &geom.common_dir);
    let target = read_shadow_tree(&git, &shadow_repo, target_tree_oid, deadline).await?;
    let listing = list_worktree_paths(&git, &geom.worktree_root, deadline).await?;
    let current = scan_current_worktree_entries(&geom.worktree_root, &listing.paths).await?;

    let mut changed: BTreeSet<String> = BTreeSet::new();
    for (path, cur_entry) in &current {
        match target.get(path) {
            Some(tgt_entry) if tgt_entry == cur_entry => {}
            _ => {
                changed.insert(String::from_utf8_lossy(path).into_owned());
            }
        }
    }
    for path in target.keys() {
        if !current.contains_key(path) {
            changed.insert(String::from_utf8_lossy(path).into_owned());
        }
    }
    Ok(changed.into_iter().take(MAX_PREVIEW_FILES).collect())
}

/// Apply the exact zero-data-loss delta from the current working tree to `target_tree_oid` inside
/// `worktree_root`, enforcing all 8 red-team safety invariants.
///
/// - When `capture_backup == true`, atomically captures and pins a write-once pre-revert backup
///   snapshot at `refs/codeconnect/undo/<session_uid>/<op_id>` BEFORE modifying a single byte in
///   `worktree_root` (failing closed if that undo ref already exists).
/// - Runs a strictly read-only pre-flight obstacle check on `root_fd` BEFORE deleting or writing
///   any file so gitignored symlinks/files or non-empty dirs never leave a half-reverted worktree.
/// - Streams blob fetches & disk writes in <= 24 MiB chunks to bound peak RAM.
/// - Caller MUST hold `daemon.session_control_gate(session_uid).write_owned()`,
///   `daemon.git_gate(worktree_root)`, and have verified `!daemon.shares_worktree(...)`.
#[allow(dead_code, clippy::too_many_arguments)] // Consumed by Phase 2.3 Rewind & UndoCodeRevert.
pub(crate) async fn restore_tree_delta(
    root: &Path,
    worktree_root: &str,
    session_uid: &str,
    op_id: &str,
    target_tree_oid: &str,
    capture_backup: bool,
    configured_git: Option<&str>,
    timeout: Duration,
) -> Result<RestoreReport> {
    ensure!(
        is_safe_ref_segment(session_uid),
        "unsafe session_uid ref segment"
    );
    ensure!(is_safe_ref_segment(op_id), "unsafe op_id ref segment");
    ensure!(is_valid_sha1(target_tree_oid), "invalid target_tree_oid");

    let deadline = Instant::now() + timeout;
    let git = resolve_git_bin(configured_git).await?;
    let wt_owned = PathBuf::from(worktree_root);
    let expected_wt = tokio::task::spawn_blocking(move || std::fs::canonicalize(&wt_owned))
        .await
        .context("worktree canonicalization task panicked")?
        .with_context(|| format!("canonicalizing worktree_root {worktree_root}"))?;
    let geom = probe_repo_geometry(&git, &expected_wt, deadline).await?;
    ensure!(
        geom.worktree_root == expected_wt,
        "worktree_root mismatch: expected {}, resolved {}",
        expected_wt.display(),
        geom.worktree_root.display()
    );
    let shadow_repo = shadow_repo_path(root, &geom.common_dir);

    // 1. Validate target tree BEFORE touching anything in the worktree.
    let target = read_shadow_tree(&git, &shadow_repo, target_tree_oid, deadline).await?;
    let listing = list_worktree_paths(&git, &geom.worktree_root, deadline).await?;

    // Refuse any target tree entry colliding with a current submodule gitlink or nested git repo.
    for path in target.keys() {
        ensure!(
            !listing
                .submodules
                .iter()
                .any(|sub| path_is_under(path, sub) || path_is_under(sub, path)),
            "target snapshot collides with a git submodule or nested git repository"
        );
    }

    // Early read-only preflight before pinning write-once `undo_ref`: catches on-disk obstacles
    // (gitignored symlinks/files or non-empty dirs) before mutating either `<shadow.git>` or disk.
    {
        let early_delete: Vec<Vec<u8>> = listing
            .paths
            .iter()
            .filter(|p| !target.contains_key(p.as_slice()))
            .cloned()
            .collect();
        let early_write: Vec<(Vec<u8>, TreeEntry)> = target
            .iter()
            .map(|(p, e)| (p.clone(), e.clone()))
            .collect();
        let wt_pre = geom.worktree_root.clone();
        tokio::task::spawn_blocking(move || -> Result<()> {
            let root_fd = open_root_dir_fd(&wt_pre)?;
            preflight_restore_obstacles(&root_fd, &early_delete, &early_write)
        })
        .await
        .context("early restore preflight task panicked")??;
    }

    // 2. Capture write-once atomic pre-revert backup snapshot (when requested) and get current tree.
    let (backup_tree_oid, current) = if capture_backup {
        let undo_ref = format!("refs/codeconnect/undo/{session_uid}/{op_id}");
        let shadow_gate = shadow_repo_gate(&shadow_repo).await;
        let _shadow_guard = shadow_gate.lock().await;
        ensure_shadow_repo(&git, &shadow_repo, deadline).await?;
        // Write-once invariant: refuse to overwrite an already-pinned undo backup ref so a retry
        // after a partial failure can never clobber the clean pre-revert backup.
        let existing_undo = run_exact(
            &git,
            None,
            &["rev-parse", "--verify", "--quiet", &undo_ref],
            &shadow_envs(&shadow_repo),
            None,
            remaining_timeout(deadline)?,
            PROBE_CAP,
        )
        .await?;
        ensure!(
            !existing_undo.ok,
            "undo backup ref {undo_ref} already exists; refusing to overwrite pre-revert backup"
        );
        let (backup_oid, _) = capture_into_ref(
            &git,
            &shadow_repo,
            &geom.worktree_root,
            &listing.paths,
            &undo_ref,
            deadline,
        )
        .await?;
        let cur_tree = read_shadow_tree(&git, &shadow_repo, &backup_oid, deadline).await?;
        (Some(backup_oid), cur_tree)
    } else {
        let cur_tree = scan_current_worktree_entries(&geom.worktree_root, &listing.paths).await?;
        (None, cur_tree)
    };

    // 3. Compute exact delta.
    let mut to_delete: Vec<Vec<u8>> = Vec::new();
    for path in current.keys() {
        if !target.contains_key(path) {
            to_delete.push(path.clone());
        }
    }
    let mut to_write: Vec<(Vec<u8>, TreeEntry)> = Vec::new();
    for (path, tgt) in &target {
        if current.get(path) != Some(tgt) {
            to_write.push((path.clone(), tgt.clone()));
        }
    }

    // 4. Validate all needed blobs & expanded write size cap upfront BEFORE mutating disk.
    let blob_sizes = check_restore_blobs(&git, &shadow_repo, &to_write, deadline).await?;

    // 5a. Pre-flight read-only obstacle check, then unlink removed files & prune empty parents.
    let wt_del = geom.worktree_root.clone();
    let preflight_writes = to_write.clone();
    let deleted_files = tokio::task::spawn_blocking(move || -> Result<usize> {
        let root_fd = open_root_dir_fd(&wt_del)?;

        // Must pass 100% BEFORE unlinking or writing a single byte on disk.
        preflight_restore_obstacles(&root_fd, &to_delete, &preflight_writes)?;

        // Delete removed files deepest-first so nested files vanish before parent dir checks.
        to_delete.sort_by(|a, b| b.len().cmp(&a.len()).then_with(|| a.cmp(b)));
        let mut deleted = 0usize;
        for path in &to_delete {
            if unlink_leaf_nofollow(&root_fd, path)? {
                deleted += 1;
            }
        }
        for path in &to_delete {
            prune_empty_parents_nofollow(&root_fd, path);
        }
        Ok(deleted)
    })
    .await
    .context("delta delete/preflight task panicked")??;

    // 5b. Stream writes in bounded `<= BATCH_TARGET_BYTES` chunks so peak RAM stays <= ~48 MiB.
    let mut restored_files = 0usize;
    let mut write_idx = 0usize;
    let mut nonce_base = 0u64;
    while write_idx < to_write.len() {
        let mut chunk_entries: Vec<(Vec<u8>, TreeEntry)> = Vec::new();
        let mut chunk_oids: Vec<(String, usize)> = Vec::new();
        let mut seen_oids: HashSet<String> = HashSet::new();
        let mut chunk_bytes = 0usize;

        while write_idx < to_write.len() {
            let (_, ref entry) = to_write[write_idx];
            let sz = *blob_sizes
                .get(&entry.oid)
                .with_context(|| format!("missing validated size for {}", entry.oid))?;
            let add_bytes = if seen_oids.contains(&entry.oid) {
                0
            } else {
                sz + 128
            };
            if !chunk_entries.is_empty() && chunk_bytes + add_bytes > BATCH_TARGET_BYTES {
                break;
            }
            if seen_oids.insert(entry.oid.clone()) {
                chunk_oids.push((entry.oid.clone(), sz));
                chunk_bytes += add_bytes;
            }
            chunk_entries.push(to_write[write_idx].clone());
            write_idx += 1;
        }

        let blobs = fetch_blob_batch(&git, &shadow_repo, &chunk_oids, deadline).await?;
        let wt_chunk = geom.worktree_root.clone();
        let start_nonce = nonce_base;
        nonce_base += chunk_entries.len() as u64;
        let written = tokio::task::spawn_blocking(move || -> Result<usize> {
            let root_fd = open_root_dir_fd(&wt_chunk)?;
            let mut count = 0usize;
            for (offset, (path, entry)) in chunk_entries.iter().enumerate() {
                let bytes = blobs
                    .get(&entry.oid)
                    .with_context(|| format!("missing fetched blob {}", entry.oid))?;
                write_leaf_atomic_nofollow(
                    &root_fd,
                    path,
                    entry.mode,
                    bytes,
                    start_nonce + offset as u64,
                )?;
                count += 1;
            }
            Ok(count)
        })
        .await
        .context("delta write chunk task panicked")??;
        restored_files += written;
    }

    Ok(RestoreReport {
        backup_tree_oid,
        restored_files,
        deleted_files,
    })
}

/// Delete all shadow checkpoint & undo refs belonging to any session in `session_uids` across
/// every shadow bare repo under `<root>/checkpoints/*.git` in one batched pass per shadow repo.
pub(crate) async fn prune_sessions_refs(
    root: &Path,
    session_uids: &[String],
    configured_git: Option<&str>,
    timeout: Duration,
) -> Result<usize> {
    let valid_uids: Vec<&str> = session_uids
        .iter()
        .map(String::as_str)
        .filter(|uid| is_safe_ref_segment(uid))
        .collect();
    if valid_uids.is_empty() {
        return Ok(0);
    }
    let deadline = Instant::now() + timeout;
    let Ok(git) = resolve_git_bin(configured_git).await else {
        return Ok(0);
    };
    let ckpt_dir = root.join("checkpoints");
    let repos: Vec<PathBuf> = tokio::task::spawn_blocking(move || {
        let Ok(rd) = std::fs::read_dir(&ckpt_dir) else {
            return Vec::new();
        };
        let mut out = Vec::new();
        for entry in rd.flatten() {
            let path = entry.path();
            if path.extension() != Some(OsStr::new("git")) {
                continue;
            }
            // Skip symlinks strictly.
            let Ok(meta) = std::fs::symlink_metadata(&path) else {
                continue;
            };
            if !meta.file_type().is_symlink() && meta.is_dir() && path.join("HEAD").is_file() {
                out.push(path);
            }
        }
        out
    })
    .await
    .unwrap_or_default();

    let mut prefixes: Vec<String> = Vec::with_capacity(valid_uids.len() * 2);
    for uid in &valid_uids {
        prefixes.push(format!("refs/codeconnect/checkpoints/{uid}"));
        prefixes.push(format!("refs/codeconnect/undo/{uid}"));
    }
    let mut removed_total = 0usize;

    for shadow_repo in repos {
        let gate = shadow_repo_gate(&shadow_repo).await;
        let _guard = gate.lock().await;
        let envs = shadow_envs(&shadow_repo);
        // Chunk prefixes so large operator prunes never exceed macOS `ARG_MAX` (256 KiB).
        for prefix_chunk in prefixes.chunks(256) {
            let Ok(rem) = remaining_timeout(deadline) else {
                return Ok(removed_total);
            };
            let mut args: Vec<&str> = Vec::with_capacity(2 + prefix_chunk.len());
            args.push("for-each-ref");
            args.push("--format=%(refname)");
            for p in prefix_chunk {
                args.push(p.as_str());
            }
            let listed = run_exact(&git, None, &args, &envs, None, rem, LISTING_CAP).await;
            let Ok(listed) = listed else {
                continue;
            };
            if !listed.ok || listed.stdout.is_empty() {
                continue;
            }
            let mut batch = Vec::new();
            let mut count = 0usize;
            for line in listed.stdout.split(|&b| b == b'\n').filter(|l| !l.is_empty()) {
                // Double-check every ref stays strictly under one of our exact session prefixes.
                let Ok(name) = std::str::from_utf8(line) else {
                    continue;
                };
                let matches_prefix = prefix_chunk.iter().any(|p| {
                    name.len() > p.len()
                        && name.starts_with(p.as_str())
                        && name.as_bytes()[p.len()] == b'/'
                });
                if !matches_prefix {
                    continue;
                }
                batch.extend_from_slice(b"delete ");
                batch.extend_from_slice(name.as_bytes());
                batch.push(0);
                batch.push(0);
                count += 1;
            }
            if count == 0 {
                continue;
            }
            let Ok(rem) = remaining_timeout(deadline) else {
                return Ok(removed_total);
            };
            if let Ok(upd) = run_exact(
                &git,
                None,
                &["update-ref", "--stdin", "-z"],
                &envs,
                Some(&batch),
                rem,
                PROBE_CAP,
            )
            .await
            {
                if upd.ok {
                    removed_total += count;
                }
            }
        }
    }

    Ok(removed_total)
}

/// Delete all shadow checkpoint & undo refs belonging to a single `session_uid`.
pub(crate) async fn prune_session_refs(
    root: &Path,
    session_uid: &str,
    configured_git: Option<&str>,
    timeout: Duration,
) -> Result<usize> {
    prune_sessions_refs(root, &[session_uid.to_string()], configured_git, timeout).await
}

/// Fast pre-check for automatic checkpointing: returns `true` only when `cwd` appears to lie
/// inside a git worktree (avoids spawning git subprocesses for non-git paths or synthetic tests).
pub(crate) async fn looks_like_git_worktree(cwd: &str) -> bool {
    let owned = cwd.to_string();
    tokio::task::spawn_blocking(move || {
        let Ok(canon) = std::fs::canonicalize(&owned) else {
            return false;
        };
        expected_enclosing_worktree(&canon).is_some()
    })
    .await
    .unwrap_or(false)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::Command;

    fn temp_workspace(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "cc-ckpt-{tag}-{}",
            protocol::uid::new().unwrap()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn git_sync(dir: &Path, args: &[&str]) -> String {
        let out = Command::new(git_bin(None).expect("git installed"))
            .arg("-C")
            .arg(dir)
            .env("GIT_AUTHOR_NAME", "Test")
            .env("GIT_AUTHOR_EMAIL", "test@local")
            .env("GIT_COMMITTER_NAME", "Test")
            .env("GIT_COMMITTER_EMAIL", "test@local")
            .args(args)
            .output()
            .unwrap();
        assert!(
            out.status.success(),
            "git {:?} failed: {}",
            args,
            String::from_utf8_lossy(&out.stderr)
        );
        String::from_utf8_lossy(&out.stdout).trim().to_string()
    }

    fn init_repo(dir: &Path) {
        std::fs::create_dir_all(dir).unwrap();
        git_sync(dir, &["init", "-q", "-b", "main"]);
        std::fs::write(dir.join(".gitignore"), "ignored.log\nbuild/\n").unwrap();
        std::fs::write(dir.join("hello.txt"), "v1\n").unwrap();
        git_sync(dir, &["add", "."]);
        git_sync(dir, &["commit", "-qm", "initial"]);
    }

    #[tokio::test]
    async fn shadow_capture_preview_restore_and_undo_preserve_modes_symlinks_binary_and_ignored() {
        let base = temp_workspace("roundtrip");
        let root = base.join("cc-root");
        let repo = base.join("repo");
        init_repo(&repo);

        // Add executable script, symlink, binary file, special filename (spaces + quotes + unicode),
        // and gitignored files that MUST remain 100% untouched.
        let bin_data: Vec<u8> = (0u8..=255u8).cycle().take(4096).collect();
        std::fs::write(repo.join("data.bin"), &bin_data).unwrap();
        let script = repo.join("run.sh");
        std::fs::write(&script, "#!/bin/sh\necho hi\n").unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
        std::os::unix::fs::symlink("hello.txt", repo.join("link.txt")).unwrap();
        let special = repo.join("sub dir/café \"quoted\".txt");
        std::fs::create_dir_all(special.parent().unwrap()).unwrap();
        std::fs::write(&special, "special v1").unwrap();
        // Gitignored files.
        std::fs::write(repo.join("ignored.log"), "secret-ignored-v1").unwrap();
        std::fs::create_dir_all(repo.join("build")).unwrap();
        std::fs::write(repo.join("build/artifact.o"), "keep-me").unwrap();

        // Snapshot user's .git refs BEFORE capture to prove ZERO pollution.
        let user_refs_before = git_sync(&repo, &["for-each-ref"]);

        let uid = "01CKPT00000000000000000001";
        let snap1 = capture_snapshot(
            &root,
            repo.to_str().unwrap(),
            uid,
            "turn-1",
            None,
            Duration::from_secs(15),
        )
        .await
        .unwrap();

        // Invariant 1: ZERO pollution of user's .git refs/status/index.
        assert_eq!(git_sync(&repo, &["for-each-ref"]), user_refs_before);
        // Shadow repo directory is owner-only 0700.
        let shadow_mode = std::fs::metadata(&snap1.shadow_repo)
            .unwrap()
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(shadow_mode, 0o700);

        // Simulate agent turn edits: modify tracked, flip executable bit, replace symlink,
        // delete binary, create new nested file, AND mutate gitignored file.
        std::fs::write(repo.join("hello.txt"), "v2 edited by agent\n").unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o644)).unwrap();
        std::fs::remove_file(repo.join("link.txt")).unwrap();
        std::os::unix::fs::symlink("other.txt", repo.join("link.txt")).unwrap();
        std::fs::remove_file(repo.join("data.bin")).unwrap();
        std::fs::create_dir_all(repo.join("newdir/deep")).unwrap();
        std::fs::write(repo.join("newdir/deep/extra.rs"), "fn extra() {}").unwrap();
        std::fs::write(repo.join("ignored.log"), "secret-ignored-v2").unwrap();

        // Pure read-only preview sees exact affected files and NEVER lists ignored.log/build/.
        let affected = preview_affected_files(
            &root,
            &snap1.worktree_root,
            &snap1.tree_oid,
            None,
            Duration::from_secs(15),
        )
        .await
        .unwrap();
        assert_eq!(
            affected,
            vec![
                "data.bin",
                "hello.txt",
                "link.txt",
                "newdir/deep/extra.rs",
                "run.sh",
            ]
        );

        // Restore with pre-revert backup enabled.
        let report = restore_tree_delta(
            &root,
            &snap1.worktree_root,
            uid,
            "op-1",
            &snap1.tree_oid,
            true,
            None,
            Duration::from_secs(15),
        )
        .await
        .unwrap();
        let backup_oid = report.backup_tree_oid.expect("backup OID must be captured");
        assert_eq!(report.deleted_files, 1); // newdir/deep/extra.rs
        assert_eq!(report.restored_files, 4); // data.bin, hello.txt, link.txt, run.sh

        // Verify byte-for-byte restoration + modes + symlinks + empty-dir cleanup + ignored preserved!
        assert_eq!(std::fs::read_to_string(repo.join("hello.txt")).unwrap(), "v1\n");
        assert_eq!(std::fs::read(repo.join("data.bin")).unwrap(), bin_data);
        assert_eq!(
            std::fs::metadata(&script).unwrap().permissions().mode() & 0o777,
            0o755
        );
        assert_eq!(
            std::fs::read_link(repo.join("link.txt")).unwrap(),
            PathBuf::from("hello.txt")
        );
        assert_eq!(std::fs::read_to_string(&special).unwrap(), "special v1");
        assert!(!repo.join("newdir").exists(), "newly emptied dir pruned");
        // Gitignored files untouched!
        assert_eq!(
            std::fs::read_to_string(repo.join("ignored.log")).unwrap(),
            "secret-ignored-v2"
        );
        assert_eq!(
            std::fs::read_to_string(repo.join("build/artifact.o")).unwrap(),
            "keep-me"
        );

        // 1-click Undo Code Revert restores the exact pre-revert v2 state from backup_oid!
        let undo = restore_tree_delta(
            &root,
            &snap1.worktree_root,
            uid,
            "op-1",
            &backup_oid,
            false,
            None,
            Duration::from_secs(15),
        )
        .await
        .unwrap();
        assert_eq!(undo.backup_tree_oid, None);
        assert_eq!(
            std::fs::read_to_string(repo.join("hello.txt")).unwrap(),
            "v2 edited by agent\n"
        );
        assert!(!repo.join("data.bin").exists());
        assert_eq!(
            std::fs::read_to_string(repo.join("newdir/deep/extra.rs")).unwrap(),
            "fn extra() {}"
        );
        assert_eq!(
            std::fs::read_link(repo.join("link.txt")).unwrap(),
            PathBuf::from("other.txt")
        );
        assert_eq!(
            std::fs::read_to_string(repo.join("ignored.log")).unwrap(),
            "secret-ignored-v2"
        );

        // Prune session refs removes both checkpoint and undo refs cleanly.
        let pruned = prune_session_refs(&root, uid, None, Duration::from_secs(15))
            .await
            .unwrap();
        assert_eq!(pruned, 2);
        let remaining = prune_session_refs(&root, uid, None, Duration::from_secs(15))
            .await
            .unwrap();
        assert_eq!(remaining, 0);

        let _ = std::fs::remove_dir_all(&base);
    }

    #[tokio::test]
    async fn restore_refuses_symlink_directory_escape_and_git_path_injection() {
        let base = temp_workspace("sec-escape");
        let root = base.join("cc-root");
        let repo = base.join("repo");
        let outside = base.join("outside");
        std::fs::create_dir_all(&outside).unwrap();
        std::fs::write(outside.join("secret.txt"), "do-not-overwrite").unwrap();
        init_repo(&repo);

        // Capture a clean snapshot with `sub/file.txt` and `trap/inside.txt`.
        std::fs::create_dir_all(repo.join("sub")).unwrap();
        std::fs::write(repo.join("sub/file.txt"), "clean-inside").unwrap();
        std::fs::create_dir_all(repo.join("trap")).unwrap();
        std::fs::write(repo.join("trap/inside.txt"), "clean-trap").unwrap();
        let uid = "01CKPT00000000000000000002";
        let snap = capture_snapshot(
            &root,
            repo.to_str().unwrap(),
            uid,
            "turn-1",
            None,
            Duration::from_secs(15),
        )
        .await
        .unwrap();

        // Case A: Untracked symlink `sub -> outside` replacing directory `sub/`.
        // `ls-files --others` lists `sub`, so delta unlinks the symlink WITHOUT following it
        // and restores real dir `sub/file.txt` — `outside/` MUST remain completely untouched.
        std::fs::remove_dir_all(repo.join("sub")).unwrap();
        std::os::unix::fs::symlink(&outside, repo.join("sub")).unwrap();
        restore_tree_delta(
            &root,
            &snap.worktree_root,
            uid,
            "op-untracked-link",
            &snap.tree_oid,
            false,
            None,
            Duration::from_secs(15),
        )
        .await
        .unwrap();
        assert!(
            !outside.join("file.txt").exists(),
            "untracked symlink MUST NOT be followed into outside/"
        );
        assert!(
            !std::fs::symlink_metadata(repo.join("sub"))
                .unwrap()
                .file_type()
                .is_symlink()
        );
        assert_eq!(
            std::fs::read_to_string(repo.join("sub/file.txt")).unwrap(),
            "clean-inside"
        );

        // Case B: Gitignored symlink `trap -> outside` (invisible to `ls-files --others`, so
        // NOT in `to_delete`). Mutate `hello.txt` and add `new_work.rs` as well to prove preflight
        // refuses BEFORE touching a single byte on disk (zero half-reverted state AND zero outside
        // writes!).
        std::fs::remove_dir_all(repo.join("trap")).unwrap();
        std::os::unix::fs::symlink(&outside, repo.join("trap")).unwrap();
        let mut gi = std::fs::read_to_string(repo.join(".gitignore")).unwrap();
        gi.push_str("trap\n");
        std::fs::write(repo.join(".gitignore"), gi).unwrap();
        std::fs::write(repo.join("hello.txt"), "unsaved-work\n").unwrap();
        std::fs::write(repo.join("new_work.rs"), "fn keep_intact() {}").unwrap();

        let err = restore_tree_delta(
            &root,
            &snap.worktree_root,
            uid,
            "op-ignored-link",
            &snap.tree_oid,
            true,
            None,
            Duration::from_secs(15),
        )
        .await
        .unwrap_err();
        assert!(
            !outside.join("inside.txt").exists(),
            "gitignored symlink escape MUST NEVER write outside worktree: {err:#}"
        );
        assert_eq!(
            std::fs::read_to_string(outside.join("secret.txt")).unwrap(),
            "do-not-overwrite"
        );
        // Zero partial disk mutations on preflight failure!
        assert_eq!(
            std::fs::read_to_string(repo.join("hello.txt")).unwrap(),
            "unsaved-work\n",
            "preflight failure MUST NOT partially revert hello.txt"
        );
        assert_eq!(
            std::fs::read_to_string(repo.join("new_work.rs")).unwrap(),
            "fn keep_intact() {}",
            "preflight failure MUST NOT delete new_work.rs"
        );

        // Case C: Hostile snapshot tree prefix conflicts (ASCII sort gap `-` < `/`, APFS
        // case-folded regular/symlink ancestor, and Unicode case-folded symlink `Ä` + `ä/evil`).
        let dummy_oid = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".to_string();
        let mut ascii_gap_tree = BTreeMap::new();
        ascii_gap_tree.insert(
            b"a".to_vec(),
            TreeEntry {
                mode: EntryMode::Symlink,
                oid: dummy_oid.clone(),
            },
        );
        ascii_gap_tree.insert(
            b"a-file".to_vec(),
            TreeEntry {
                mode: EntryMode::File,
                oid: dummy_oid.clone(),
            },
        );
        ascii_gap_tree.insert(
            b"a/evil".to_vec(),
            TreeEntry {
                mode: EntryMode::File,
                oid: dummy_oid.clone(),
            },
        );
        assert!(
            validate_tree_entries(&ascii_gap_tree).is_err(),
            "must reject `a` + `a-file` + `a/evil` prefix collision across ASCII sort gap"
        );

        let mut apfs_case_tree = BTreeMap::new();
        apfs_case_tree.insert(
            b"Sub".to_vec(),
            TreeEntry {
                mode: EntryMode::File,
                oid: dummy_oid.clone(),
            },
        );
        apfs_case_tree.insert(
            b"sub/evil".to_vec(),
            TreeEntry {
                mode: EntryMode::File,
                oid: dummy_oid.clone(),
            },
        );
        assert!(
            validate_tree_entries(&apfs_case_tree).is_err(),
            "must reject case-folded file prefix collision (`Sub` + `sub/evil`)"
        );

        let mut unicode_case_tree = BTreeMap::new();
        unicode_case_tree.insert(
            "Ä".as_bytes().to_vec(),
            TreeEntry {
                mode: EntryMode::Symlink,
                oid: dummy_oid.clone(),
            },
        );
        unicode_case_tree.insert(
            "ä/evil".as_bytes().to_vec(),
            TreeEntry {
                mode: EntryMode::File,
                oid: dummy_oid,
            },
        );
        assert!(
            validate_tree_entries(&unicode_case_tree).is_err(),
            "must reject Unicode case-folded symlink prefix collision (`Ä` + `ä/evil`)"
        );

        // Ref segment validator rejects `.lock` case-insensitively as well as traversal/slashes.
        for bad_ref in ["", ".", "..", "a/b", "x..y", "foo.lock", "foo.LOCK", ".hidden"] {
            assert!(!is_safe_ref_segment(bad_ref), "must reject ref segment {bad_ref:?}");
        }

        // Path validator rejects traversal, absolute paths, and case-insensitive `.git`.
        for bad in [
            b"".as_slice(),
            b"/etc/passwd",
            b"../escape",
            b"a/../b",
            b".git/config",
            b".GIT/hooks/pre-commit",
            b"sub/.Git/HEAD",
            b"a\0b",
        ] {
            assert!(
                split_safe_rel_path(bad).is_err(),
                "expected rejection for {:?}",
                String::from_utf8_lossy(bad)
            );
        }

        let _ = std::fs::remove_dir_all(&base);
    }

    #[tokio::test]
    async fn capture_handles_unborn_empty_repo_and_newlines_in_filenames_and_never_runs_filters() {
        let base = temp_workspace("edge");
        let root = base.join("cc-root");
        let repo = base.join("repo");
        std::fs::create_dir_all(&repo).unwrap();
        git_sync(&repo, &["init", "-q", "-b", "main"]);

        // Install a hostile .gitattributes + clean/smudge filter that creates a marker if ever run.
        let marker = base.join("pwned-filter");
        git_sync(
            &repo,
            &[
                "config",
                "filter.evil.clean",
                &format!("touch {}", marker.display()),
            ],
        );
        git_sync(
            &repo,
            &[
                "config",
                "filter.evil.smudge",
                &format!("touch {}", marker.display()),
            ],
        );

        // 1. Unborn empty repository captures valid empty tree!
        let uid = "01CKPT00000000000000000003";
        let empty = capture_snapshot(
            &root,
            repo.to_str().unwrap(),
            uid,
            "empty",
            None,
            Duration::from_secs(15),
        )
        .await
        .unwrap();
        assert_eq!(empty.head_oid, None);
        assert_eq!(empty.tree_oid, EMPTY_TREE_OID);
        assert_eq!(empty.file_count, 0);

        // 2. Add `.gitattributes`, a file with a literal newline in its name, and capture/restore!
        std::fs::write(repo.join(".gitattributes"), "* filter=evil\n").unwrap();
        let weird = repo.join("line1\nline2.txt");
        std::fs::write(&weird, "newline-filename-content").unwrap();
        let snap = capture_snapshot(
            &root,
            repo.to_str().unwrap(),
            uid,
            "weird",
            None,
            Duration::from_secs(15),
        )
        .await
        .unwrap();
        assert!(
            !marker.exists(),
            "capture MUST NEVER execute repo .gitattributes clean/smudge filters"
        );

        // Modify weird file and restore it back cleanly.
        std::fs::write(&weird, "changed").unwrap();
        restore_tree_delta(
            &root,
            &snap.worktree_root,
            uid,
            "op-weird",
            &snap.tree_oid,
            true,
            None,
            Duration::from_secs(15),
        )
        .await
        .unwrap();
        assert_eq!(
            std::fs::read_to_string(&weird).unwrap(),
            "newline-filename-content"
        );
        assert!(
            !marker.exists(),
            "restore MUST NEVER execute repo .gitattributes clean/smudge filters"
        );

        let _ = std::fs::remove_dir_all(&base);
    }

    #[tokio::test]
    async fn capture_and_restore_skip_submodules_without_touching_nested_git() {
        let base = temp_workspace("submodule");
        let root = base.join("cc-root");
        let sub_src = base.join("sub-src");
        init_repo(&sub_src);
        let repo = base.join("repo");
        init_repo(&repo);

        // Add a real git submodule (160000 gitlink) with `-c protocol.file.allow=always`.
        git_sync(
            &repo,
            &[
                "-c",
                "protocol.file.allow=always",
                "submodule",
                "add",
                "-q",
                sub_src.to_str().unwrap(),
                "vendor/sub",
            ],
        );
        git_sync(&repo, &["commit", "-qm", "add submodule"]);

        let uid = "01CKPT00000000000000000004";
        let snap = capture_snapshot(
            &root,
            repo.to_str().unwrap(),
            uid,
            "turn-1",
            None,
            Duration::from_secs(15),
        )
        .await
        .unwrap();

        // Modify both main repo file and a file inside submodule.
        std::fs::write(repo.join("hello.txt"), "changed-main\n").unwrap();
        std::fs::write(repo.join("vendor/sub/hello.txt"), "sub-local-edit\n").unwrap();

        restore_tree_delta(
            &root,
            &snap.worktree_root,
            uid,
            "op-sub",
            &snap.tree_oid,
            true,
            None,
            Duration::from_secs(15),
        )
        .await
        .unwrap();

        // Main file restored, submodule file & `.git` untouched!
        assert_eq!(std::fs::read_to_string(repo.join("hello.txt")).unwrap(), "v1\n");
        assert_eq!(
            std::fs::read_to_string(repo.join("vendor/sub/hello.txt")).unwrap(),
            "sub-local-edit\n"
        );
        assert!(repo.join("vendor/sub/.git").exists());

        let _ = std::fs::remove_dir_all(&base);
    }

    #[tokio::test]
    async fn refuses_core_worktree_escape_and_scrubs_inherited_git_env() {
        let base = temp_workspace("core-worktree");
        let root = base.join("cc-root");
        let evil = base.join("evil");
        let victim = base.join("victim");
        init_repo(&evil);
        init_repo(&victim);
        std::fs::write(victim.join("precious.txt"), "victim-intact\n").unwrap();

        let uid = "01CKPT00000000000000000005";
        let snap = capture_snapshot(
            &root,
            evil.to_str().unwrap(),
            uid,
            "t1",
            None,
            Duration::from_secs(15),
        )
        .await
        .unwrap();

        // Verify BOTH `git::run_exact` and `capture_into_ref` explicitly scrub all 13 inherited
        // `SCRUBBED_GIT_ENVS` (with zero process-global env mutation that could race parallel tests).
        let git = git_bin(None).expect("git installed");
        let exact_cmd = crate::git::build_exact_git_command(
            &git,
            Some(&evil),
            &["rev-parse", "--show-toplevel"],
            &[],
            false,
        );
        let exact_envs: HashMap<&OsStr, Option<&OsStr>> =
            exact_cmd.as_std().get_envs().collect();
        for var in SCRUBBED_GIT_ENVS {
            assert_eq!(
                exact_envs.get(OsStr::new(var)),
                Some(&None),
                "run_exact must explicitly remove inherited {var}"
            );
        }

        let fi_cmd = build_fast_import_command(&git, &snap.shadow_repo);
        let fi_envs: HashMap<&OsStr, Option<&OsStr>> = fi_cmd.as_std().get_envs().collect();
        for var in SCRUBBED_GIT_ENVS {
            match *var {
                "GIT_DIR" => assert_eq!(
                    fi_envs.get(OsStr::new("GIT_DIR")),
                    Some(&Some(snap.shadow_repo.as_os_str()))
                ),
                "GIT_CONFIG_GLOBAL" => assert_eq!(
                    fi_envs.get(OsStr::new("GIT_CONFIG_GLOBAL")),
                    Some(&Some(OsStr::new("/dev/null")))
                ),
                other => assert_eq!(
                    fi_envs.get(OsStr::new(other)),
                    Some(&None),
                    "fast-import must explicitly remove inherited {other}"
                ),
            }
        }
        assert_eq!(
            fi_envs.get(OsStr::new("GIT_CONFIG_NOSYSTEM")),
            Some(&Some(OsStr::new("1")))
        );

        // Inject `core.worktree = <victim>` into `evil/.git/config`!
        git_sync(
            &evil,
            &["config", "core.worktree", victim.to_str().unwrap()],
        );

        // BOTH capture and restore MUST fail closed without touching `victim`!
        assert!(
            capture_snapshot(
                &root,
                evil.to_str().unwrap(),
                uid,
                "t3-escape",
                None,
                Duration::from_secs(15),
            )
            .await
            .is_err(),
            "capture_snapshot must refuse redirected core.worktree"
        );
        assert!(
            restore_tree_delta(
                &root,
                &snap.worktree_root,
                uid,
                "op-escape",
                &snap.tree_oid,
                true,
                None,
                Duration::from_secs(15),
            )
            .await
            .is_err(),
            "restore_tree_delta must refuse redirected core.worktree"
        );
        assert_eq!(
            std::fs::read_to_string(victim.join("precious.txt")).unwrap(),
            "victim-intact\n"
        );

        let _ = std::fs::remove_dir_all(&base);
    }

    #[tokio::test]
    async fn write_once_undo_ref_tracked_typechange_and_untracked_nested_git() {
        let base = temp_workspace("hardening");
        let root = base.join("cc-root");
        let repo = base.join("repo");
        let outside = base.join("outside");
        std::fs::create_dir_all(&outside).unwrap();
        init_repo(&repo);

        // Commit a tracked directory `tracked_dir/a.txt` and a normal file `nested/old.txt`.
        std::fs::create_dir_all(repo.join("tracked_dir")).unwrap();
        std::fs::write(repo.join("tracked_dir/a.txt"), "tracked-v1\n").unwrap();
        std::fs::create_dir_all(repo.join("nested")).unwrap();
        std::fs::write(repo.join("nested/old.txt"), "old-file\n").unwrap();
        git_sync(&repo, &["add", "."]);
        git_sync(&repo, &["commit", "-qm", "add tracked_dir and nested"]);

        let uid = "01CKPT00000000000000000006";
        let snap1 = capture_snapshot(
            &root,
            repo.to_str().unwrap(),
            uid,
            "t1",
            None,
            Duration::from_secs(15),
        )
        .await
        .unwrap();

        // 1. Tracked directory `tracked_dir/` replaced on disk by a regular file `tracked_dir`
        //    (unstaged typechange): capture, preview, and restore MUST handle cleanly without ENOTDIR.
        std::fs::remove_dir_all(repo.join("tracked_dir")).unwrap();
        std::fs::write(repo.join("tracked_dir"), "now-a-file\n").unwrap();
        let snap_file_type = capture_snapshot(
            &root,
            repo.to_str().unwrap(),
            uid,
            "t2-typechange-file",
            None,
            Duration::from_secs(15),
        )
        .await
        .unwrap();
        let preview = preview_affected_files(
            &root,
            &snap1.worktree_root,
            &snap1.tree_oid,
            None,
            Duration::from_secs(15),
        )
        .await
        .unwrap();
        assert!(preview.contains(&"tracked_dir".to_string()));
        assert!(preview.contains(&"tracked_dir/a.txt".to_string()));
        assert_ne!(snap_file_type.tree_oid, snap1.tree_oid);

        // Restore back to snap1 with `op-once` (capture_backup = true) -> restores `tracked_dir/a.txt`.
        restore_tree_delta(
            &root,
            &snap1.worktree_root,
            uid,
            "op-once",
            &snap1.tree_oid,
            true,
            None,
            Duration::from_secs(15),
        )
        .await
        .unwrap();
        assert_eq!(
            std::fs::read_to_string(repo.join("tracked_dir/a.txt")).unwrap(),
            "tracked-v1\n"
        );

        // 2. Write-once undo backup ref: reusing `op-once` with `capture_backup = true` MUST fail!
        std::fs::write(repo.join("hello.txt"), "mutated\n").unwrap();
        assert!(
            restore_tree_delta(
                &root,
                &snap1.worktree_root,
                uid,
                "op-once",
                &snap1.tree_oid,
                true,
                None,
                Duration::from_secs(15),
            )
            .await
            .is_err(),
            "reusing undo op_id must fail closed to protect pre-revert backup ref"
        );

        // 3. Tracked directory `tracked_dir/` replaced on disk by symlink `tracked_dir -> outside`:
        //    capture & restore MUST handle without ELOOP and without touching `outside/`.
        std::fs::remove_dir_all(repo.join("tracked_dir")).unwrap();
        std::os::unix::fs::symlink(&outside, repo.join("tracked_dir")).unwrap();
        capture_snapshot(
            &root,
            repo.to_str().unwrap(),
            uid,
            "t3-typechange-link",
            None,
            Duration::from_secs(15),
        )
        .await
        .unwrap();
        restore_tree_delta(
            &root,
            &snap1.worktree_root,
            uid,
            "op-link-typechange",
            &snap1.tree_oid,
            true,
            None,
            Duration::from_secs(15),
        )
        .await
        .unwrap();
        assert!(!outside.join("a.txt").exists());
        assert_eq!(
            std::fs::read_to_string(repo.join("tracked_dir/a.txt")).unwrap(),
            "tracked-v1\n"
        );

        // 4. Untracked nested git repo at `nested/`: restore of `snap1` (which contained
        //    `nested/old.txt`) MUST refuse rather than writing into the nested git repo!
        std::fs::remove_dir_all(repo.join("nested")).unwrap();
        git_sync(&repo, &["rm", "-qr", "nested"]);
        git_sync(&repo, &["commit", "-qm", "drop nested"]);
        init_repo(&repo.join("nested"));
        assert!(
            restore_tree_delta(
                &root,
                &snap1.worktree_root,
                uid,
                "op-nested-git",
                &snap1.tree_oid,
                true,
                None,
                Duration::from_secs(15),
            )
            .await
            .is_err(),
            "restore must refuse colliding with an untracked nested git repository"
        );
        assert!(!repo.join("nested/old.txt").exists());

        let _ = std::fs::remove_dir_all(&base);
    }
}
