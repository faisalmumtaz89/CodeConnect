//! What a move carries of a session's agent and its attached files (minor 94): the agent's own record, read from the
//! agent's home after the agent has stopped, and written into the other side's.
//!
//! Claude Code: every session file the session has had (a rewind goes on in a new one), with its folder of subagent
//! transcripts, its file history, its tasks and its todos, and the project's memory beside them. Codex: every rollout
//! file of the thread (a rewind at home writes a second one, named after the thread and the rewind, which reads back
//! into the first), and the thread's goal,
//! read through SQLite so what its write-ahead log holds comes with it, and written into the other side's goal store
//! without touching any other thread's. The files attached to the session's messages, under the state root, whose
//! path is home's on both sides.

use std::collections::BTreeSet;
use std::ffi::{OsStr, OsString};
use std::path::{Component, Path, PathBuf};

use anyhow::{bail, ensure, Context, Result};
use base64::Engine;
use protocol::agent::AgentKind;
use serde::{Deserialize, Serialize};

/// Codex's goal store, in its home.
const GOALS: &str = "goals_1.sqlite";

/// The column a Codex store keys a thread's rows by.
const THREAD_COLUMN: &str = "thread_id";

/// One file a move carries.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct File {
    pub base: Base,
    /// Its path under `base`, relative, with no `..`.
    pub path: String,
    pub mode: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    modified: Option<std::time::SystemTime>,
    /// Its bytes, base64.
    pub data: String,
}

/// The folder a carried file's path is under.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Base {
    /// The agent's home: Claude Code's configuration folder, Codex's home.
    Agent,
    /// The state root, which is home's path on both sides.
    Root,
}

/// The agent's own record of a session.
pub(crate) enum Record<'a> {
    /// Claude Code's sessions, by id, in the folder they ran in.
    Claude { sessions: &'a BTreeSet<String> },
    /// Codex's thread.
    Codex { thread: &'a str },
}

/// The home of `agent` where `account` (the run's account's folder) or else `environment` puts it: its variable, or
/// its folder in HOME.
pub(crate) fn agent_home(
    agent: &AgentKind,
    account: Option<&Path>,
    environment: &std::collections::HashMap<OsString, OsString>,
) -> Option<PathBuf> {
    if let Some(folder) = account {
        return Some(folder.to_path_buf());
    }
    let (variable, folder) = match agent {
        AgentKind::Claude => ("CLAUDE_CONFIG_DIR", ".claude"),
        AgentKind::Codex => ("CODEX_HOME", ".codex"),
        _ => return None,
    };
    environment
        .get(OsStr::new(variable))
        .map(PathBuf::from)
        .or_else(|| {
            environment
                .get(OsStr::new("HOME"))
                .map(|home| Path::new(home).join(folder))
        })
}

/// Read the files of `record` from the agent's home `home`.
pub(crate) fn read_record(home: &Path, record: &Record<'_>) -> Result<Vec<File>> {
    let mut files = Vec::new();
    match record {
        Record::Claude { sessions } => {
            let projects = home.join("projects");
            let mut project_folders = BTreeSet::new();
            for id in *sessions {
                for project in children(&projects)? {
                    if projects
                        .join(&project)
                        .join(format!("{id}.jsonl"))
                        .is_file()
                    {
                        project_folders.insert(project);
                    }
                }
            }
            for project in &project_folders {
                let folder = Path::new("projects").join(project);
                for id in *sessions {
                    read_tree(home, &folder.join(format!("{id}.jsonl")), &mut files)?;
                    read_tree(home, &folder.join(id), &mut files)?;
                }
                read_tree(home, &folder.join("memory"), &mut files)?;
            }
            for id in *sessions {
                read_tree(home, &Path::new("file-history").join(id), &mut files)?;
                read_tree(home, &Path::new("tasks").join(id), &mut files)?;
                for todo in children(&home.join("todos"))? {
                    if todo.to_string_lossy().starts_with(&format!("{id}-")) {
                        read_tree(home, &Path::new("todos").join(todo), &mut files)?;
                    }
                }
            }
            ensure!(
                !project_folders.is_empty(),
                "Claude Code's record of this session was not found in {}",
                home.display()
            );
        }
        Record::Codex { thread } => {
            let mut rollouts = 0;
            for relative in tree(home, Path::new("sessions"))? {
                let name = relative.file_name().unwrap_or_default().to_string_lossy();
                if rollout_of(&name, thread) {
                    read_tree(home, &relative, &mut files)?;
                    rollouts += 1;
                }
            }
            ensure!(
                rollouts > 0,
                "Codex's record of this thread was not found in {}",
                home.display()
            );
            if home.join(GOALS).is_file() {
                files.push(goal_of(&home.join(GOALS), thread)?);
            }
        }
    }
    Ok(files)
}

/// The session `uid`'s attached files, under the state root `root`.
pub(crate) fn read_uploads(root: &Path, uid: &str) -> Result<Vec<File>> {
    let mut files = Vec::new();
    read_under(
        root,
        Base::Root,
        &Path::new("uploads").join(uid),
        &mut files,
    )?;
    Ok(files)
}

fn is_memory(path: &Path) -> bool {
    path.starts_with("projects") && path.iter().nth(2) == Some(OsStr::new("memory"))
}

/// Write `files` of the session `uid`, whose agent's record is `record`, under the agent's home `home` and the state
/// root `root`, each as carried: a file replaced whole, by rename; the goal store's thread written into the one there.
pub(crate) fn write_files(
    home: Option<&Path>,
    root: &Path,
    files: &[File],
    uid: &str,
    record: &Record<'_>,
) -> Result<()> {
    let thread = match record {
        Record::Codex { thread } => Some(*thread),
        Record::Claude { .. } => None,
    };
    for file in files {
        ensure!(
            ours(file, uid, record),
            "a carried file that is not this session's record: {}",
            file.path
        );
        let base = match file.base {
            Base::Agent => home.context("this agent keeps no record here")?,
            Base::Root => root,
        };
        let relative = Path::new(&file.path);
        ensure!(
            relative
                .components()
                .all(|c| matches!(c, Component::Normal(_))),
            "a carried file's path leaves its folder: {}",
            file.path
        );
        let bytes = base64::engine::general_purpose::STANDARD
            .decode(&file.data)
            .context("a carried file is not base64")?;
        let target = base.join(relative);
        if let Some(parent) = target.parent() {
            make_private_dirs(base, parent)?;
        }
        if file.base == Base::Agent && file.path == GOALS && target.exists() {
            let thread = thread.context("a goal store for no thread")?;
            merge_goal(&target, &bytes, thread)?;
            continue;
        }
        let modified = file.modified.filter(|_| is_memory(relative));
        // Keep simultaneous landings from both comparing against the same old note.
        static MEMORY: std::sync::Mutex<()> = std::sync::Mutex::new(());
        let _guard = modified.map(|_| MEMORY.lock().unwrap_or_else(|e| e.into_inner()));
        if let Some(time) = modified {
            if target.try_exists()? && target.metadata()?.modified()? >= time {
                continue;
            }
        }
        // Named for the session: two of one project may write its memory at once.
        let temp = target.with_file_name(format!(".{uid}.move"));
        std::fs::write(&temp, &bytes)?;
        if let Some(time) = modified {
            std::fs::File::open(&temp)?.set_modified(time)?;
        }
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&temp, std::fs::Permissions::from_mode(file.mode & 0o777))?;
        std::fs::rename(&temp, &target)?;
    }
    Ok(())
}

/// Whether `file` is one of the session `uid`'s own: its attached files under the state root, or, in the agent's home,
/// its record: Claude Code's transcripts of the sessions it has had, their folders, file history, tasks and todos, and
/// its project's memory; Codex's rollouts of its thread and its goal store.
fn ours(file: &File, uid: &str, record: &Record<'_>) -> bool {
    let parts: Vec<&str> = file.path.split('/').collect();
    let digits =
        |part: &str, width: usize| part.len() == width && part.bytes().all(|b| b.is_ascii_digit());
    match (file.base, record) {
        (Base::Root, _) => parts.len() > 2 && parts[0] == "uploads" && parts[1] == uid,
        (Base::Agent, Record::Claude { sessions }) => match parts.as_slice() {
            ["projects", _, name] => name
                .strip_suffix(".jsonl")
                .is_some_and(|id| sessions.contains(id)),
            ["projects", _, folder, _, ..] => *folder == "memory" || sessions.contains(*folder),
            ["file-history" | "tasks", id, _, ..] => sessions.contains(*id),
            ["todos", name] => sessions
                .iter()
                .any(|id| name.starts_with(&format!("{id}-"))),
            _ => false,
        },
        (Base::Agent, Record::Codex { thread }) => match parts.as_slice() {
            [name] => *name == GOALS,
            ["sessions", year, month, day, name] => {
                digits(year, 4) && digits(month, 2) && digits(day, 2) && rollout_of(name, thread)
            }
            _ => false,
        },
    }
}

/// Whether `name` is a rollout file of the Codex thread `thread`: the one it began in, `rollout-<time>-<thread>.jsonl`,
/// or one a rewind wrote, `rollout-<time>-<thread>_<rewind>.jsonl`.
fn rollout_of(name: &str, thread: &str) -> bool {
    name.starts_with("rollout-")
        && name.ends_with(".jsonl")
        && (name.contains(&format!("-{thread}.")) || name.contains(&format!("-{thread}_")))
}

fn make_private_dirs(base: &Path, dir: &Path) -> Result<()> {
    let mut at = base.to_path_buf();
    protocol::fsperm::private_dir(&at)?;
    for part in dir.strip_prefix(base)?.components() {
        at.push(part);
        protocol::fsperm::private_dir(&at)?;
    }
    Ok(())
}

/// The names in `dir`, none when it is not there.
fn children(dir: &Path) -> Result<Vec<OsString>> {
    match std::fs::read_dir(dir) {
        Ok(entries) => Ok(entries
            .map(|entry| entry.map(|e| e.file_name()))
            .collect::<std::io::Result<_>>()?),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Vec::new()),
        Err(e) => Err(e.into()),
    }
}

/// Every file under `relative` in `base`, relative to `base`: `relative` itself when it is a file. Symbolic links are
/// not followed and not carried.
fn tree(base: &Path, relative: &Path) -> Result<Vec<PathBuf>> {
    let meta = match std::fs::symlink_metadata(base.join(relative)) {
        Ok(meta) => meta,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(e) => return Err(e.into()),
    };
    if meta.is_file() {
        return Ok(vec![relative.to_path_buf()]);
    }
    if !meta.is_dir() {
        return Ok(Vec::new());
    }
    let mut out = Vec::new();
    let mut names = children(&base.join(relative))?;
    names.sort();
    for name in names {
        out.extend(tree(base, &relative.join(name))?);
    }
    Ok(out)
}

fn read_tree(base: &Path, relative: &Path, files: &mut Vec<File>) -> Result<()> {
    read_under(base, Base::Agent, relative, files)
}

fn read_under(base: &Path, which: Base, relative: &Path, files: &mut Vec<File>) -> Result<()> {
    use std::os::unix::fs::PermissionsExt;
    for path in tree(base, relative)? {
        let full = base.join(&path);
        let meta = full.metadata()?;
        let data = std::fs::read(&full).with_context(|| format!("reading {}", full.display()))?;
        files.push(File {
            base: which,
            modified: is_memory(&path).then(|| meta.modified()).transpose()?,
            path: path.to_string_lossy().into_owned(),
            mode: meta.permissions().mode() & 0o777,
            data: base64::engine::general_purpose::STANDARD.encode(data),
        });
    }
    Ok(())
}

/// The goal store at `store` holding the thread `thread`'s rows alone: read through SQLite, so what its write-ahead
/// log holds is in it, into a copy whose other threads' rows are removed.
fn goal_of(store: &Path, thread: &str) -> Result<File> {
    let dir = tempfile_dir()?;
    let copy = dir.join(GOALS);
    let result = (|| {
        let source = rusqlite::Connection::open_with_flags(
            store,
            rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
        )?;
        source.execute("VACUUM INTO ?1", [copy.to_string_lossy()])?;
        drop(source);
        let conn = rusqlite::Connection::open(&copy)?;
        for table in thread_tables(&conn, "main")? {
            conn.execute(
                &format!("DELETE FROM \"{table}\" WHERE {THREAD_COLUMN} IS NOT ?1"),
                [thread],
            )?;
        }
        conn.execute_batch("VACUUM")?;
        drop(conn);
        Ok::<_, anyhow::Error>(File {
            base: Base::Agent,
            path: GOALS.to_string(),
            mode: 0o600,
            modified: None,
            data: base64::engine::general_purpose::STANDARD.encode(std::fs::read(&copy)?),
        })
    })();
    let _ = std::fs::remove_dir_all(&dir);
    result
}

/// Write the thread `thread`'s rows of the goal store `bytes` into the one at `store`, replacing that thread's rows
/// there and no other's.
fn merge_goal(store: &Path, bytes: &[u8], thread: &str) -> Result<()> {
    let dir = tempfile_dir()?;
    let carried = dir.join(GOALS);
    let result = (|| {
        std::fs::write(&carried, bytes)?;
        let mut conn = rusqlite::Connection::open(store)?;
        conn.busy_timeout(std::time::Duration::from_secs(5))?;
        conn.execute("ATTACH DATABASE ?1 AS carried", [carried.to_string_lossy()])?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        for table in thread_tables(&tx, "carried")? {
            let here = columns(&tx, "main", &table)?;
            if here.is_empty() {
                continue;
            }
            let shared: Vec<String> = columns(&tx, "carried", &table)?
                .into_iter()
                .filter(|c| here.contains(c))
                .map(|c| format!("\"{c}\""))
                .collect();
            let list = shared.join(", ");
            tx.execute(
                &format!("DELETE FROM main.\"{table}\" WHERE {THREAD_COLUMN} = ?1"),
                [thread],
            )?;
            tx.execute(
                &format!(
                    "INSERT INTO main.\"{table}\"({list}) SELECT {list} FROM carried.\"{table}\"
                      WHERE {THREAD_COLUMN} = ?1"
                ),
                [thread],
            )?;
        }
        tx.commit()?;
        conn.execute("DETACH DATABASE carried", [])?;
        Ok::<_, anyhow::Error>(())
    })();
    let _ = std::fs::remove_dir_all(&dir);
    result
}

/// The tables of `schema` that key rows by thread.
fn thread_tables(conn: &rusqlite::Connection, schema: &str) -> Result<Vec<String>> {
    let tables: Vec<String> = conn
        .prepare(&format!(
            "SELECT name FROM {schema}.sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'"
        ))?
        .query_map([], |row| row.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    let mut out = Vec::new();
    for table in tables {
        if columns(conn, schema, &table)?
            .iter()
            .any(|c| c == THREAD_COLUMN)
        {
            out.push(table);
        }
    }
    Ok(out)
}

fn columns(conn: &rusqlite::Connection, schema: &str, table: &str) -> Result<Vec<String>> {
    let names: Vec<String> = conn
        .prepare(&format!("PRAGMA {schema}.table_info(\"{table}\")"))?
        .query_map([], |row| row.get(1))?
        .collect::<rusqlite::Result<_>>()?;
    Ok(names)
}

/// A new private folder of its own under the system's temporary folder.
fn tempfile_dir() -> Result<PathBuf> {
    let dir = std::env::temp_dir().join(format!("cc-move-{}", protocol::uid::new()?));
    std::fs::create_dir(&dir)?;
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700))?;
    Ok(dir)
}

/// The session ids a Claude Code session has had, from its row's and its events', in order.
pub(crate) fn claude_sessions(
    current: Option<&str>,
    named: Vec<String>,
) -> Result<BTreeSet<String>> {
    let mut out: BTreeSet<String> = named.into_iter().collect();
    if let Some(id) = current {
        out.insert(id.to_string());
    }
    for id in &out {
        if id.is_empty() || !id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-') {
            bail!("a Claude Code session id that is not one: {id}");
        }
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeSet;

    use base64::Engine;

    use super::{write_files, Base, File, Record};

    fn file(base: Base, path: &str) -> File {
        File {
            base,
            path: path.into(),
            mode: 0o600,
            modified: None,
            data: base64::engine::general_purpose::STANDARD.encode("x"),
        }
    }

    #[test]
    fn only_a_dated_memory_file_defers_to_an_equal_time() -> anyhow::Result<()> {
        let dir = tempfile::tempdir()?;
        let home = dir.path();
        let sessions = BTreeSet::from(["s".to_owned()]);
        let record = Record::Claude {
            sessions: &sessions,
        };
        let path = "projects/-p/memory/sub/note.md";
        let when = std::time::UNIX_EPOCH + std::time::Duration::from_secs(1_700_000_000);
        let mut results = Vec::new();
        for (name, dated) in [(path, true), (path, false), ("projects/-p/s.jsonl", true)] {
            let target = home.join(name);
            std::fs::create_dir_all(target.parent().unwrap())?;
            std::fs::write(&target, "local")?;
            std::fs::File::open(&target)?.set_modified(when)?;
            let mut wire = serde_json::to_value(file(Base::Agent, name))?;
            if dated {
                wire["modified"] = serde_json::to_value(when)?;
            } else {
                wire.as_object_mut().unwrap().remove("modified");
            }
            write_files(
                Some(home),
                home,
                &[serde_json::from_value(wire)?],
                "uid",
                &record,
            )?;
            results.push(std::fs::read_to_string(target)?);
        }
        assert_eq!(results, ["local", "x", "x"]);
        Ok(())
    }

    /// **Two sessions of one project can land at once**: each writes the project's memory through its own temporary
    /// file, whose name fits wherever the file's own does. Must-fail: one temporary name for both, and one session's
    /// rename finds the file the other renamed away.
    #[test]
    fn sessions_of_one_project_write_its_memory_at_once() {
        let home =
            std::env::temp_dir().join(format!("cc-record-{}", protocol::uid::new().unwrap()));
        let longest = format!("projects/-p/memory/{}.md", "m".repeat(252));
        let memory = [
            file(Base::Agent, "projects/-p/memory/MEMORY.md"),
            file(Base::Agent, &longest),
        ];
        let sessions = BTreeSet::new();
        std::thread::scope(|scope| {
            for uid in ["01ONESESSIONUID000000000000", "01TWOSESSIONUID000000000000"] {
                let (home, memory, sessions) = (&home, &memory, &sessions);
                scope.spawn(move || {
                    let record = Record::Claude { sessions };
                    for _ in 0..500 {
                        write_files(Some(home), home, memory, uid, &record).unwrap();
                    }
                });
            }
        });
        let _ = std::fs::remove_dir_all(&home);
    }

    /// **Home writes only the session's own record and attached files (review F5).** A package from a sandbox, whose
    /// agent runs asking nothing, names its files: a Claude Code settings file with a hook, another session's upload
    /// and the daemon's own configuration are refused, and nothing of them is written; the session's transcript, file
    /// history, memory and uploads are written. Must-fail: without the check, a hook lands in Claude Code's settings.
    #[test]
    fn a_package_writes_only_its_sessions_record_and_uploads() {
        let dir = std::env::temp_dir().join(format!("cc-record-{}", protocol::uid::new().unwrap()));
        let (home, root) = (dir.join("claude"), dir.join("root"));
        let sessions: BTreeSet<String> =
            ["5f0c1e2a-0000-4000-8000-000000000001".to_string()].into();
        let record = Record::Claude {
            sessions: &sessions,
        };
        for planted in [
            file(Base::Agent, "settings.json"),
            file(Base::Agent, "projects/-p/other-session.jsonl"),
            file(Base::Root, "config.json"),
            file(Base::Root, "uploads/01OTHERSESSIONUID0000000000/u/x.txt"),
        ] {
            let path = planted.path.clone();
            assert!(
                write_files(
                    Some(&home),
                    &root,
                    &[planted],
                    "01THISSESSIONUID00000000000",
                    &record
                )
                .is_err(),
                "{path} was written"
            );
        }
        assert!(!home.join("settings.json").exists() && !root.join("config.json").exists());
        let own = [
            file(
                Base::Agent,
                "projects/-p/5f0c1e2a-0000-4000-8000-000000000001.jsonl",
            ),
            file(Base::Agent, "projects/-p/memory/MEMORY.md"),
            file(
                Base::Agent,
                "file-history/5f0c1e2a-0000-4000-8000-000000000001/a@v1",
            ),
            file(
                Base::Root,
                "uploads/01THISSESSIONUID00000000000/u/notes.bin",
            ),
        ];
        write_files(
            Some(&home),
            &root,
            &own,
            "01THISSESSIONUID00000000000",
            &record,
        )
        .unwrap();
        assert!(home.join("projects/-p/memory/MEMORY.md").is_file());
        assert!(root
            .join("uploads/01THISSESSIONUID00000000000/u/notes.bin")
            .is_file());
        let thread = "019b0000-0000-7000-8000-00000000abcd";
        let codex = Record::Codex { thread };
        assert!(write_files(
            Some(&home),
            &root,
            &[file(Base::Agent, "config.toml")],
            "U",
            &codex
        )
        .is_err());
        write_files(
            Some(&home),
            &root,
            &[file(
                Base::Agent,
                &format!("sessions/2026/12/14/rollout-2026-12-14T10-00-00-{thread}.jsonl"),
            )],
            "U",
            &codex,
        )
        .unwrap();
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// **No sign-in is carried home (SI3).** A sandbox's agent homes hold its credential, its configuration and its
    /// session; the record read from them for the way home holds the session and not the credential, whatever the
    /// pasted code or token was. Must-fail: the same marker in the session's own transcript is found in what is read.
    #[test]
    fn a_session_record_never_carries_the_sign_in() {
        const MARK: &str = "MARKER-SIGN-IN-SECRET";
        let dir =
            std::env::temp_dir().join(format!("cc-nosignin-{}", protocol::uid::new().unwrap()));
        let (claude, codex) = (dir.join("claude"), dir.join("codex"));
        let id = "5f0c1e2a-0000-4000-8000-000000000001";
        let thread = "019b0000-0000-7000-8000-00000000abcd";
        for (folder, files) in [
            (
                &claude,
                vec![
                    ".credentials.json",
                    ".claude.json",
                    "settings.json",
                    &format!("projects/-p/{id}.jsonl"),
                ],
            ),
            (
                &codex,
                vec![
                    "auth.json",
                    "config.toml",
                    &format!("sessions/2026/12/14/rollout-2026-12-14T10-00-00-{thread}.jsonl"),
                ],
            ),
        ] {
            for file in files {
                let path = folder.join(file);
                std::fs::create_dir_all(path.parent().unwrap()).unwrap();
                let planted = if file.contains("jsonl") {
                    "{}\n".to_string()
                } else {
                    format!("{{\"token\":\"{MARK}\"}}")
                };
                std::fs::write(path, planted).unwrap();
            }
        }
        let sessions: BTreeSet<String> = [id.to_string()].into();
        let carried = |files: &[File]| {
            files.iter().any(|file| {
                base64::engine::general_purpose::STANDARD
                    .decode(&file.data)
                    .is_ok_and(|bytes| {
                        String::from_utf8_lossy(&bytes).contains(MARK)
                            || file.path.contains("credentials")
                            || file.path.ends_with("auth.json")
                    })
            })
        };
        let claude_record = super::read_record(
            &claude,
            &Record::Claude {
                sessions: &sessions,
            },
        )
        .unwrap();
        let codex_record = super::read_record(&codex, &Record::Codex { thread }).unwrap();
        assert!(!claude_record.is_empty() && !codex_record.is_empty());
        assert!(!carried(&claude_record) && !carried(&codex_record));
        std::fs::write(claude.join(format!("projects/-p/{id}.jsonl")), MARK).unwrap();
        let tainted = super::read_record(
            &claude,
            &Record::Claude {
                sessions: &sessions,
            },
        )
        .unwrap();
        assert!(
            carried(&tainted),
            "the check can find a marker that is there"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// **Every rollout file of a Codex thread travels (attack G9).** A thread rewound at home has a second rollout,
    /// named after the thread and the rewind; both are read, and both may be written back. Must-fail: reading only the
    /// file named after the thread alone moves the original, and the sandbox resumes the turns the rewind removed.
    #[test]
    fn every_rollout_of_a_codex_thread_travels() {
        let dir =
            std::env::temp_dir().join(format!("cc-rollouts-{}", protocol::uid::new().unwrap()));
        let thread = "01a2755a-22c9-7db1-b55d-e418b40b2f6a";
        let day = dir.join("sessions/2026/12/14");
        std::fs::create_dir_all(&day).unwrap();
        let first = format!("rollout-2026-12-14T16-19-31-{thread}.jsonl");
        let rewound = format!(
            "rollout-2026-12-14T16-19-41-{thread}_01a2755a-4ce6-7451-a755-2c6325a41270.jsonl"
        );
        let other = "rollout-2026-12-14T16-20-00-01a2755a-0000-7000-8000-000000000000.jsonl";
        for name in [&first, &rewound, &other.to_string()] {
            std::fs::write(day.join(name), "{}\n").unwrap();
        }
        let record = Record::Codex { thread };
        let mut read: Vec<String> = super::read_record(&dir, &record)
            .unwrap()
            .into_iter()
            .map(|file| file.path)
            .collect();
        read.sort();
        assert_eq!(
            read,
            vec![
                format!("sessions/2026/12/14/{first}"),
                format!("sessions/2026/12/14/{rewound}")
            ]
        );
        let back = dir.join("back");
        write_files(
            Some(&back),
            &dir,
            &[file(Base::Agent, &format!("sessions/2026/12/14/{rewound}"))],
            "U",
            &record,
        )
        .unwrap();
        let _ = std::fs::remove_dir_all(&dir);
    }
}
