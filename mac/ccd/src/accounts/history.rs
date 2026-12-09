use super::*;
use std::io;

pub(crate) struct Transcript<'a> {
    pub agent: &'a AgentKind,
    pub id: &'a str,
    /// OpenCode exports and imports individual sessions from its shared SQLite database.
    pub program: &'a Path,
    /// The session's working directory: OpenCode 2 files a session it imports under a directory, and loads it in that
    /// directory alone.
    pub cwd: &'a Path,
}

/// The previous slot owns the latest turns. The old CLI home can fill a missing transcript once.
pub(crate) async fn carry_transcript(
    previous: Option<&AccountEnv>,
    next: Option<&AccountEnv>,
    transcript: Transcript<'_>,
    environment: &HashMap<OsString, OsString>,
) -> anyhow::Result<()> {
    let Some(next) = next else { return Ok(()) };
    let agent = transcript.agent;
    let (variable, directory) = match agent.as_str() {
        "claude" => ("CLAUDE_CONFIG_DIR", ".claude"),
        "codex" => ("CODEX_HOME", ".codex"),
        "grok" => ("GROK_HOME", ".grok"),
        "omp" => ("PI_CODING_AGENT_DIR", ".omp/agent"),
        "qwen-code" => ("QWEN_HOME", ".qwen"),
        "antigravity" => ("GEMINI_HOME", ".gemini"),
        "opencode" => ("XDG_DATA_HOME", ".local/share"),
        _ => return Ok(()),
    };
    let previous = previous.map(|slot| slot.folder.clone());
    let external = environment
        .get(std::ffi::OsStr::new(variable))
        .map(PathBuf::from)
        .or_else(|| {
            environment
                .get(std::ffi::OsStr::new("HOME"))
                .map(|home| Path::new(home).join(directory))
        });
    let to = next.folder.clone();
    let kind = agent.clone();
    let id = transcript.id.to_owned();
    let database = tokio::task::spawn_blocking(move || {
        let previous = previous.filter(|p| *p != to);
        for source in [previous, Some(to.clone()), external].into_iter().flatten() {
            let Some(path) = transcript_path(&source, &kind, &id)? else {
                continue;
            };
            if source == to {
                break;
            }
            if kind.as_str() == "opencode" {
                return Ok(Some(source.join(path)));
            }
            copy_transcript(&source, &to, &kind, &id, &path)?;
            break;
        }
        Ok::<_, io::Error>(None)
    })
    .await??;
    if let Some(database) = database {
        restore_opencode(&database, next, transcript, environment).await?;
    }
    Ok(())
}

async fn restore_opencode(
    database: &Path,
    next: &AccountEnv,
    transcript: Transcript<'_>,
    environment: &HashMap<OsString, OsString>,
) -> anyhow::Result<()> {
    use anyhow::{anyhow, ensure, Context};
    use protocol::acp::providers::opencode;
    use std::ffi::OsStr;
    use std::os::unix::fs::OpenOptionsExt;
    use std::process::Stdio;
    let program = transcript.program.as_os_str();
    let major = crate::acp_probe::version_check_cached(
        protocol::acp::AcpProvider::OpenCode.spec(),
        None,
        Some(next),
        environment,
        transcript.program,
    )
    .await
    .map_err(|(_, detail)| anyhow!(detail))?
    .context("OpenCode did not report its version")?
    .number
    .0;
    // OpenCode 2 moved `export` and `import` under `session`.
    let (export_words, import_words): (&[&str], &[&str]) = if major >= 2 {
        (&["session", "export"], &["session", "import"])
    } else {
        (&["export"], &["import"])
    };
    let path = next.folder.join(format!(".{}.json", protocol::uid::new()?));
    let output = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&path)?;
    let input = std::fs::File::open(&path)?;
    std::fs::remove_file(path)?;
    let mut db = OsString::from("OPENCODE_DB=");
    db.push(database);
    let mut export = vec![OsStr::new("/usr/bin/env"), &db, program];
    export.extend(
        opencode::standalone(major, export_words)
            .into_iter()
            .map(OsStr::new),
    );
    export.push(OsStr::new(transcript.id));
    let mut import = vec![program];
    import.extend(
        opencode::standalone(major, import_words)
            .into_iter()
            .map(OsStr::new),
    );
    // OpenCode 2 files a session it imports under the directory it is imported in, and loads it in that directory
    // alone: it is imported in the session's own.
    if major >= 2 {
        import.extend([OsStr::new("--directory"), transcript.cwd.as_os_str()]);
    }
    import.push(OsStr::new("/dev/stdin"));
    let finished = |mut cmd: tokio::process::Command| async move {
        cmd.current_dir(&next.folder).stderr(Stdio::null());
        let reply = crate::start_session::agent_output(cmd, std::time::Duration::from_secs(30))
            .await
            .context("OpenCode could not transfer this session")?;
        ensure!(
            reply.status.success(),
            "OpenCode could not transfer this session"
        );
        Ok::<(), anyhow::Error>(())
    };
    // OpenCode 2 keeps a copy of a session it already holds and imports nothing over it, though it says it succeeded:
    // the account's older copy is deleted first, so the one it holds after is the newest, the one moved.
    if major >= 2 && transcript_path(&next.folder, transcript.agent, transcript.id)?.is_some() {
        let mut delete = vec![program];
        delete.extend(
            opencode::standalone(major, &["session", "delete"])
                .into_iter()
                .map(OsStr::new),
        );
        delete.push(OsStr::new(transcript.id));
        let mut delete =
            crate::start_session::account_command(environment, Some(next), &delete).await;
        delete.stdin(Stdio::null()).stdout(Stdio::null());
        finished(delete).await?;
        ensure!(
            transcript_path(&next.folder, transcript.agent, transcript.id)?.is_none(),
            "OpenCode could not transfer this session"
        );
    }
    let mut export = crate::start_session::account_command(environment, Some(next), &export).await;
    export.stdin(Stdio::null()).stdout(output);
    finished(export).await?;
    let mut import = crate::start_session::account_command(environment, Some(next), &import).await;
    import.stdin(input).stdout(Stdio::null());
    finished(import).await?;
    ensure!(
        transcript_path(&next.folder, transcript.agent, transcript.id)?.is_some(),
        "OpenCode could not transfer this session"
    );
    Ok(())
}

/// Find a single session in the provider's transcript layout without walking unrelated directory trees.
fn transcript_path(home: &Path, agent: &AgentKind, id: &str) -> std::io::Result<Option<PathBuf>> {
    use std::io::ErrorKind;
    if id.is_empty()
        || id.len() > 128
        || !id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
    {
        return Err(ErrorKind::InvalidInput.into());
    }
    if *agent == AgentKind::ANTIGRAVITY {
        let folder = Path::new(AGY_CONVERSATIONS);
        let file = folder.join(format!("{id}.db"));
        if real_directory(&home.join("antigravity-cli"))?
            && real_directory(&home.join(folder))?
            && home
                .join(&file)
                .symlink_metadata()
                .is_ok_and(|m| m.is_file())
        {
            return Ok(Some(file));
        }
        return Ok(None);
    }
    if agent.as_str() == "opencode" {
        use rusqlite::{Connection, OpenFlags};
        let file = PathBuf::from("opencode/opencode.db");
        if !real_directory(&home.join("opencode"))? || missing_file(&home.join(&file)) {
            return Ok(None);
        }
        let db = Connection::open_with_flags(
            home.canonicalize()?.join(&file),
            OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NOFOLLOW,
        )
        .map_err(io::Error::other)?;
        // OpenCode 2 keeps its sessions in `session_v2`, 1.x in `session`.
        let v2: bool = db
            .query_row(
                "SELECT EXISTS (SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'session_v2')",
                [],
                |row| row.get(0),
            )
            .map_err(io::Error::other)?;
        let table = if v2 { "session_v2" } else { "session" };
        let exists: bool = db
            .query_row(
                &format!("SELECT EXISTS (SELECT 1 FROM {table} WHERE id=?1)"),
                [id],
                |row| row.get(0),
            )
            .map_err(io::Error::other)?;
        return Ok(exists.then_some(file));
    }
    if agent.as_str() == "grok" {
        // Grok Build 2 keeps a session in `agent-host/sessions/<id>/`, and reopens it from its conversation.
        let folder = Path::new("agent-host/sessions").join(id);
        if real_directory(&home.join("agent-host"))?
            && real_directory(&home.join("agent-host/sessions"))?
            && real_directory(&home.join(&folder))?
            && !missing_file(&home.join(&folder).join("session.sqlite"))
        {
            return Ok(Some(folder));
        }
    }
    let (root, levels): (&str, &[usize]) = match agent.as_str() {
        "codex" => ("sessions", &[4, 2, 2]),
        "claude" | "qwen-code" => ("projects", &[0]),
        "grok" | "omp" => ("sessions", &[0]),
        _ => return Ok(None),
    };
    let root = PathBuf::from(root);
    if !real_directory(&home.join(&root))? {
        return Ok(None);
    }
    let mut dirs = vec![root];
    for width in levels {
        let mut children = Vec::new();
        for dir in dirs {
            for entry in std::fs::read_dir(home.join(&dir))? {
                let entry = entry?;
                let name = entry.file_name();
                if entry.file_type()?.is_dir()
                    && (*width == 0
                        || name.to_str().is_some_and(|n| {
                            n.len() == *width && n.bytes().all(|b| b.is_ascii_digit())
                        }))
                {
                    children.push(dir.join(name));
                }
            }
        }
        dirs = children;
    }
    let name = format!("{id}.jsonl");
    let suffix = format!("{}{name}", if agent.as_str() == "omp" { "_" } else { "-" });
    for mut dir in dirs {
        if agent.as_str() == "qwen-code" {
            dir.push("chats");
            if !real_directory(&home.join(&dir))? {
                continue;
            }
        }
        if agent.as_str() == "grok" {
            let folder = dir.join(id);
            if real_directory(&home.join(&folder))?
                && !missing_file(&home.join(&folder).join("chat_history.jsonl"))
            {
                return Ok(Some(folder));
            }
            continue;
        }
        for entry in std::fs::read_dir(home.join(&dir))? {
            let entry = entry?;
            let filename = entry.file_name();
            let wanted = match agent.as_str() {
                "codex" => filename
                    .to_str()
                    .is_some_and(|n| n.starts_with("rollout-") && n.ends_with(&suffix)),
                "omp" => filename.to_str().is_some_and(|n| n.ends_with(&suffix)),
                _ => filename == name.as_str(),
            };
            if wanted {
                if !entry.file_type()?.is_file() {
                    return Err(ErrorKind::InvalidData.into());
                }
                return Ok(Some(dir.join(filename)));
            }
        }
    }
    Ok(None)
}

pub(super) fn real_directory(path: &Path) -> std::io::Result<bool> {
    match path.symlink_metadata() {
        Ok(meta) if meta.is_dir() => Ok(true),
        Ok(_) => Err(std::io::ErrorKind::InvalidData.into()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(e),
    }
}

fn copy_transcript(
    from: &Path,
    to: &Path,
    agent: &AgentKind,
    id: &str,
    path: &Path,
) -> io::Result<()> {
    if *agent == AgentKind::ANTIGRAVITY {
        return carry_agy_session(from, to, id);
    }
    if agent.as_str() == "grok" {
        // Grok keeps one directory per session. Only its recorded conversation files travel: Grok Build 2's are its
        // conversation and the record that names it.
        for name in [
            "events.jsonl",
            "summary.json",
            "prompt_context.json",
            "system_prompt.txt",
            "title_refresh_idx",
            "chat_history.jsonl",
            "session.sqlite",
            "meta.json",
        ] {
            let file = path.join(name);
            if !missing_file(&from.join(&file)) {
                copy_transcript_file(from, to, &file)?;
            }
        }
    } else {
        copy_transcript_file(from, to, path)?;
    }
    Ok(())
}

pub(super) fn copy_transcript_file(from: &Path, to: &Path, path: &Path) -> std::io::Result<()> {
    use std::io::ErrorKind;
    use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
    let mut input = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(from.join(path))?;
    let meta = input.metadata()?;
    if !meta.is_file() || meta.nlink() != 1 {
        return Err(ErrorKind::InvalidData.into());
    }
    let mut dir = to.to_owned();
    for part in path
        .parent()
        .expect("relative transcript path")
        .components()
    {
        dir.push(part);
        protocol::fsperm::private_dir(&dir)?;
    }
    let temp = dir.join(format!(
        ".{}.tmp",
        protocol::uid::new().map_err(io::Error::other)?
    ));
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&temp)?;
    let result =
        io::copy(&mut input, &mut file).and_then(|_| std::fs::rename(&temp, to.join(path)));
    if result.is_err() {
        let _ = std::fs::remove_file(&temp);
    }
    result
}
