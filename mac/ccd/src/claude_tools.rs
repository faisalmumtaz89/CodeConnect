use anyhow::{bail, ensure, Context, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use serde_json::{json, Value};
use std::fs::{self, File, Metadata, Permissions};
use std::io::{Read, Write};
use std::os::unix::prelude::*;
use std::path::{Path, PathBuf};
use std::process::{ExitStatus, Stdio};
use std::{collections::HashMap, time::Duration};
use tokio::io::{self, AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::process::Child;
use tokio::sync::{mpsc, oneshot};

#[cfg(test)]
mod tests;

fn list() -> Value {
    let ty = |t: &str| json!({"type":t});
    let (s, n, b) = (ty("string"), ty("number"), ty("boolean"));
    let tool = |name: &str, description: &str, properties: Value, required: &[&str]| {
        json!({
            "name":name, "description":description,
            "inputSchema":{"type":"object","properties":properties,"required":required},
            "annotations":{"readOnlyHint":name=="Read"},
            "_meta":{"anthropic/alwaysLoad":true,"anthropic/maxResultSizeChars":200000}
        })
    };
    json!({"tools":[
        tool("Read", "Reads a file. file_path must be an absolute path. Returns up to 2000 lines from the start of the file, each with its line number and a tab before it; use offset and limit for other parts of a long file. Images (PNG, JPG, GIF) are shown to you as pictures. To list a folder, use Bash.",
            json!({"file_path":s,"offset":n,"limit":n}), &["file_path"]),
        tool("Edit", "Replaces exact text in a file. Read the file first, so that you know its exact text. old_string must match the file exactly, indentation included, without the line numbers Read adds, and must occur once: give more surrounding text to make it unique, or set replace_all to change every occurrence.",
            json!({"file_path":s,"old_string":s,"new_string":s,"replace_all":b}), &["file_path", "old_string", "new_string"]),
        tool("Write", "Writes a whole file, replacing what is there. file_path must be an absolute path. Read an existing file before you replace it; the write is refused if the file changed since you read it. For a change to part of a file, prefer Edit.",
            json!({"file_path":s,"content":s}), &["file_path", "content"]),
        tool("Bash", "Runs a bash command and returns its output, stdout and stderr together. The working directory is kept between calls; other shell state is not. timeout is in milliseconds, 120000 unless given. Use it to search (grep, find), run tests, use git and so on; use Read, Edit and Write for file contents. With run_in_background the command keeps running and you get its ID and the file its output goes to; you are not told when it ends, so look at that file.",
            json!({"command":s,"description":s,"timeout":n,"run_in_background":b}), &["command"]),
        tool("BashStop", "Stops a command started with run_in_background, by its ID.",
            json!({"id":s}), &["id"]),
    ]})
}

fn text(body: impl AsRef<str>) -> Value {
    json!({"content":[{"type":"text","text":body.as_ref()}]})
}

fn patch(old: &str, new: &str) -> Value {
    if old.lines().chain(new.lines()).nth(600_000).is_some() {
        return json!([]);
    }
    let [a, b] = [old, new].map(|s| s.lines().collect::<Vec<_>>());
    let diff = similar::TextDiff::configure()
        .timeout(Duration::from_millis(200))
        .diff_slices(&a, &b);
    let (mut hunks, mut size) = (vec![], 0);
    for group in diff.grouped_ops(3) {
        let (i, k) = (group[0].old_range().start, group[0].new_range().start);
        let last = group.last().unwrap();
        let mut lines = vec![];
        for line in group.iter().flat_map(|op| diff.iter_changes(op)) {
            size += line.value().len() + 4;
            if size > 200_000 {
                return json!([]);
            }
            lines.push(format!("{}{}", line.tag(), line.value()));
        }
        hunks.push(json!({"oldStart":i+1,"oldLines":last.old_range().end-i,
            "newStart":k+1,"newLines":last.new_range().end-k,"lines":lines}));
    }
    json!(hunks)
}

const MAX: usize = 8 << 20;
const STALE: &str = "File has been modified since read, either by the user or by a linter. Read it again before attempting to write it.";

fn read(data: &[u8], args: &Value) -> Result<Value> {
    for (magic, mime) in [
        (b"\x89PNG".as_slice(), "image/png"),
        (b"\xff\xd8\xff", "image/jpeg"),
        (b"GIF8", "image/gif"),
    ] {
        if data.starts_with(magic) {
            ensure!(data.len() <= 4 << 20, "Image too large. Resize it first.");
            let data = STANDARD.encode(data);
            return Ok(json!({"content":[{"type":"image","mimeType":mime,"data":data}]}));
        }
    }
    let binary = data.iter().take(8000).any(|&b| b == 0);
    ensure!(!binary, "This tool cannot read binary files.");
    let offset = args["offset"].as_u64().unwrap_or(1).max(1);
    let limit = args["limit"].as_u64().unwrap_or(2000);
    let (mut total, mut count, mut body) = (0, 0, String::new());
    let (size, mut chars) = (data.len(), 0);
    for line in String::from_utf8_lossy(data).lines() {
        total += 1;
        if total >= offset && count < limit {
            let row = format!("{total}\t{line}\n");
            chars += row.chars().count();
            if chars > 100001 {
                bail!("File content ({size} bytes) exceeds the limit. Use offset and limit.");
            }
            body.push_str(&row);
            count += 1;
        }
    }
    body.pop();
    let file = json!({"numLines":count,"startLine":offset,"totalLines":total});
    let mut r = text(body);
    r["_meta"]["codeconnect/details"] = json!({"file":file});
    Ok(r)
}

type Stamp = (u64, i64, i64, [u8; 32]);
fn stamp(m: &Metadata, bytes: &[u8]) -> Stamp {
    let hash = protocol::hash::sha256_bytes(bytes);
    (m.ino(), m.mtime(), m.mtime_nsec(), hash)
}

fn regular_file(path: &Path) -> Result<(File, Metadata)> {
    let mut opts = File::options();
    let f = opts.read(true).custom_flags(libc::O_NONBLOCK).open(path)?;
    let m = f.metadata()?;
    let name = path.display();
    ensure!(!m.is_dir(), "[Errno 21] Is a directory: '{name}'");
    ensure!(m.is_file(), "Use a regular file.");
    Ok((f, m))
}

fn load(path: &Path) -> Result<(Vec<u8>, Metadata)> {
    let (f, m) = regular_file(path)?;
    let mut data = Vec::new();
    f.take(MAX as u64 + 1).read_to_end(&mut data)?;
    ensure!(data.len() <= MAX, "Too large. Read a slice with Bash.");
    Ok((data, m))
}

type Seen = HashMap<PathBuf, Stamp>;
const UNREAD: &str = "File has not been read yet. Read it first before writing to it.";
fn file(cwd: &Path, uid: &str, seen: &mut Seen, name: &str, a: &Value) -> Result<Value> {
    let p = a["file_path"].as_str().context("Missing file_path")?;
    // Claude names plans under its own account on the other computer.
    let path = if Path::new(p).parent() == Some(Path::new("~/.claude/plans")) {
        protocol::root_dir()
            .join("plans")
            .join(uid)
            .join(Path::new(p).file_name().context("Missing plan name")?)
    } else {
        cwd.join(p)
    };
    let exists = path.try_exists()?;
    let (data, mode, prior, target) = if exists {
        let target = path.canonicalize()?;
        let (bytes, m) = load(&target)?;
        let before = stamp(&m, &bytes);
        if name == "Read" {
            let r = read(&bytes, a)?;
            seen.insert(path, before);
            return Ok(r);
        }
        ensure!(name != "Write" || seen.contains_key(&path), "{UNREAD}");
        (bytes, m.mode() & 0o777, Some(before), target)
    } else {
        let missing = format!("[Errno 2] No such file or directory: '{p}'");
        ensure!(name == "Write", "{missing}");
        (vec![], 0o644, None, path.clone())
    };
    let changed = exists && seen.get(&path).is_some_and(|s| Some(s) != prior.as_ref());
    let old = std::str::from_utf8(&data)?;
    ensure!(!old.contains('\0'), "This tool cannot edit binary files.");
    let mut details = json!({"structuredPatch":[]});
    let (new, mut result) = if name == "Write" {
        ensure!(!changed, "{STALE}");
        let create = ("create", "File created successfully at: ");
        let update = ("update", "The file has been updated: ");
        let (kind, msg) = if exists { update } else { create };
        details["type"] = json!(kind);
        let content = a["content"].as_str().context("Missing content")?;
        (content.to_owned(), text(format!("{msg}{p}")))
    } else {
        let windows = old.matches("\r\n").count();
        let crlf = windows > 0 && windows == old.matches('\n').count();
        // Read shows Windows line endings as plain ones, so the edit names them so.
        let given = |key: &str| -> Result<String> {
            let text = a[key].as_str().with_context(|| format!("Missing {key}"))?;
            let plain = crlf && !text.contains('\r');
            Ok(if plain {
                text.replace('\n', "\r\n")
            } else {
                text.to_owned()
            })
        };
        let (from, to) = (&*given("old_string")?, &*given("new_string")?);
        let n = old.matches(from).count();
        const MISSING: &str = "String to replace not found in file.";
        if n == 0 && changed {
            bail!("{MISSING} The file has changed since you last read it.");
        }
        ensure!(n > 0, "{MISSING}");
        if n > 1 && a["replace_all"] != true {
            bail!("Found {n} matches of the string to replace, but replace_all is false.");
        }
        let len = old.len() - n * from.len() + n * to.len();
        ensure!(len <= MAX, "Replacement too large.");
        const NOTE: &str = " It also holds changes made since you last read it: read it again before an edit that depends on them.";
        let note = if changed { NOTE } else { "" };
        let msg = format!("The file {p} has been updated successfully.{note}");
        (old.replace(from, to), text(msg))
    };
    ensure!(new.len() <= MAX, "File too large.");
    let parent = target.parent().context("Missing folder")?;
    fs::create_dir_all(parent)?;
    let mut tmp = tempfile::NamedTempFile::new_in(parent)?;
    tmp.write_all(new.as_bytes())?;
    let f = tmp.as_file();
    f.set_permissions(Permissions::from_mode(mode))?;
    f.sync_all()?;
    let saved = stamp(&f.metadata()?, new.as_bytes());
    if let Some(before) = prior {
        let (now, m) = load(&path)?;
        let same = stamp(&m, &now) == before && path.canonicalize()? == target;
        ensure!(same, "{STALE}");
        tmp.persist(target)?;
        details["structuredPatch"] = patch(old, &new);
    } else {
        tmp.persist_noclobber(target)?;
    }
    seen.insert(path, saved);
    result["_meta"]["codeconnect/details"] = details;
    Ok(result)
}

struct Group(Child);

// With job control on, signal the jobs before they lose their parent.
fn signal(child: &Child, sig: i32) {
    let Some(pid) = child.id() else { return };
    let group = pid as i32;
    for job in protocol::proc_identity::tool_groups(group) {
        unsafe { libc::killpg(job.pid, libc::SIGKILL) };
    }
    unsafe { libc::killpg(group, sig) };
}

impl Drop for Group {
    fn drop(&mut self) {
        signal(&self.0, libc::SIGKILL);
    }
}

async fn bash(
    child: &mut Child,
    reply: oneshot::Receiver<String>,
    log: File,
    timeout: u64,
    cancel: oneshot::Receiver<()>,
) -> Result<Value> {
    let output = |code: i32, late: &str| {
        let mut bytes = vec![0; 120000];
        let n = log.read_at(&mut bytes, 0)?;
        let output = String::from_utf8_lossy(&bytes[..n]);
        let s: String = output.chars().take(30000).collect();
        ensure!(code == 0 && late.is_empty(), "Exit code {code}\n{s}{late}");
        Ok(text(s))
    };
    let exit = |s: ExitStatus| s.code().unwrap_or(-s.signal().unwrap_or(1));
    let late = tokio::select! {
        status = child.wait() => return output(exit(status?), ""),
        Ok(code) = reply => return output(code.parse()?, ""),
        _ = tokio::time::sleep(Duration::from_millis(timeout)) => "\nCommand timed out",
        _ = cancel => "\nCommand cancelled",
    };
    signal(child, libc::SIGTERM);
    tokio::time::sleep(Duration::from_millis(500)).await;
    signal(child, libc::SIGKILL);
    output(exit(child.wait().await?), late)
}

pub(crate) async fn serve(
    cwd: impl AsRef<Path>,
    uid: &str,
    input: impl io::AsyncRead + Unpin,
    mut output: impl io::AsyncWrite + Unpin,
) -> Result<()> {
    let root = cwd.as_ref().canonicalize()?;
    let (mut cwd, mut seen) = (root.clone(), Seen::new());
    let logs = tempfile::tempdir()?;
    let (mut jobs, mut next) = (tokio::task::JoinSet::new(), 0u64);
    let (mut running, mut stops) = (HashMap::new(), HashMap::new());
    let (finished, mut replies) =
        mpsc::channel::<(Value, Result<Value>, tempfile::NamedTempFile, PathBuf)>(8);
    let mut lines = BufReader::new(input).take(MAX as u64).lines();
    loop {
        let (id, result): (Value, Result<Value>) = tokio::select! {
            Some(done) = jobs.join_next() => { done?; continue; }
            Some((key, result, pwd, from)) = replies.recv() => {
                running.remove(&key);
                if key.is_array() {
                    let Some(id) = stops.remove(&key) else { continue };
                    (id, Ok(text("stopped")))
                } else {
                    let mut dir = String::new();
                    let _ = pwd.as_file().take(4096).read_to_string(&mut dir);
                    // Of calls side by side, one that stayed where it was moves nobody back.
                    if !dir.trim().is_empty() && Path::new(dir.trim()) != from {
                        cwd = dir.trim().into();
                    }
                    (key, result)
                }
            }
            line = lines.next_line() => {
                let Some(line) = line? else { break };
                ensure!(lines.get_mut().limit() > 0, "MCP request too large");
                lines.get_mut().set_limit(MAX as u64);
                let msg: Value = serde_json::from_str(&line)?;
                let p = &msg["params"];
                let method = msg["method"].as_str().unwrap_or("");
                if method == "notifications/cancelled" { running.remove(&p["requestId"]); }
                let Some(id) = msg.get("id") else { continue };
                let a = &p["arguments"];
                let name = p["name"].as_str().unwrap_or("");
                let result: Result<Option<Value>> = (|| Ok(Some(match method {
                    "initialize" => json!({"protocolVersion":p["protocolVersion"],"capabilities":{"tools":{}},
                        "serverInfo":{"name":"sbx","version":"1"}}),
                    "tools/list" => list(),
                    "codeconnect/instructions" => {
                        let path = root.join("CLAUDE.md");
                        let mut bytes = Vec::new();
                        if path.try_exists()? {
                            regular_file(&path)?.0.take(100_001).read_to_end(&mut bytes)?;
                        }
                        let mut md = String::from_utf8_lossy(&bytes).into_owned();
                        if bytes.len() > 100_000 {
                            md.pop();
                            md.push_str("\nUse Read on CLAUDE.md to read the rest.");
                        }
                        json!(md)
                    }
                    "codeconnect/plan" => {
                        let plan = fs::read_dir(protocol::root_dir().join("plans").join(uid))?
                            .flatten()
                            .filter(|f| f.path().extension().is_some_and(|ext| ext=="md")
                                && f.file_type().is_ok_and(|t| t.is_file()))
                            .max_by_key(|f| f.metadata().and_then(|m| m.modified()).ok())
                            .context("No saved plan")?;
                        json!(String::from_utf8(load(&plan.path())?.0)?)
                    }
                    "tools/call" => match name {
                        "Read" | "Edit" | "Write" => file(&cwd, uid, &mut seen, name, a)?,
                        "BashStop" => {
                            let label = a["id"].as_str().context("Missing id")?;
                            let n = label.strip_prefix("bash_").and_then(|s| s.parse::<u64>().ok());
                            ensure!(n.is_some_and(|i| (1..=next).contains(&i)), "'{label}'");
                            let key = json!([label]);
                            if running.remove(&key).is_some() {
                                stops.insert(key, id.clone());
                                return Ok(None);
                            }
                            text("stopped")
                        }
                        "Bash" => {
                            if !cwd.is_dir() { cwd = root.clone(); }
                            let pwd = tempfile::NamedTempFile::new_in(logs.path())?;
                            let command = a["command"].as_str().context("Missing command")?;
                            let mut cmd = tokio::process::Command::new("bash");
                            let bg = a["run_in_background"] == true;
                            let label = format!("bash_{}", next + 1);
                            let path = logs.path().join(format!("{label}.out"));
                            let log = if bg { File::create_new(&path)? } else { tempfile::tempfile()? };
                            // Bash pins the group number on fd 4 until its last server exits.
                            let report = if bg { "" } else { "__rc=$?; pwd -P 2>/dev/null > \"$CC_PWD\"; echo $__rc >&3;" };
                            let script = format!("exec 3>&1 >&2 4<&0 </dev/null\ntrap '{report} wait; exec 3>&-; read -r <&4' EXIT\n{command}");
                            cmd.args(["-c", &script]).current_dir(&cwd).env("CC_PWD", pwd.path()).env("GIT_EDITOR", "true").process_group(0)
                                .stdin(Stdio::piped()).stdout(Stdio::piped())
                                .stderr(log.try_clone()?);
                            let mut group = Group(crate::spawn::spawn(&mut cmd)?);
                            let key = if bg { json!([label]) } else { id.clone() };
                            let (tx, rx) = oneshot::channel();
                            running.insert(key.clone(), tx);
                            let ms = if bg { u64::MAX } else { a["timeout"].as_u64().unwrap_or(120000) };
                            let (finished, from) = (finished.clone(), cwd.clone());
                            let (report, reply) = oneshot::channel();
                            let (pid, hold) = (group.0.id().unwrap() as i32, group.0.stdin.take());
                            let mut status = BufReader::new(group.0.stdout.take().unwrap()).take(16).lines();
                            jobs.spawn(async move {
                                if let Ok(Some(code)) = status.next_line().await { let _ = report.send(code); }
                                let _ = status.next_line().await;
                                while protocol::proc_identity::group_has_others(pid) {
                                    tokio::time::sleep(Duration::from_secs(1)).await;
                                }
                                drop(hold);
                            });
                            jobs.spawn(async move {
                                let result = bash(&mut group.0, reply, log, ms, rx).await;
                                let _ = finished.send((key, result, pwd, from)).await;
                                let _ = group.0.wait().await;
                            });
                            if !bg { return Ok(None) }
                            next += 1;
                            text(format!("Command running in background with ID: {label}. Output is being written to: {}", path.display()))
                        }
                        _ => bail!("Unknown tool: {name}"),
                    },
                    _ => json!({}),
                })))();
                let Some(result) = result.transpose() else { continue };
                (id.clone(), result)
            }
        };
        let result = result.unwrap_or_else(
            |e| json!({"isError":true,"content":[{"type":"text","text":e.to_string()}]}),
        );
        let reply = json!({"jsonrpc":"2.0","id":id,"result":result});
        output.write_all(format!("{reply}\n").as_bytes()).await?;
        output.flush().await?;
    }
    jobs.shutdown().await;
    Ok(())
}
