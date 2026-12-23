//! The Claude host's stdio server stays connected here while its sandbox sleeps.
use crate::state::Daemon;
use anyhow::{ensure, Context, Result};
use protocol::ws::ToolHelper::ClaudeTools;
use serde_json::{json, Value};
use std::{collections::HashSet, path::Path, sync::Arc, time::Duration};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, DuplexStream};
use tokio::net::{UnixListener, UnixStream};
use tokio::time::timeout;

async fn read(stream: &mut DuplexStream, path: &str) -> Result<String> {
    let call = json!({"jsonrpc":"2.0","id":0,"method":"tools/call",
        "params":{"name":"Read","arguments":{"file_path":path,"limit":100000}}});
    stream.write_all(format!("{call}\n").as_bytes()).await?;
    let mut line = String::new();
    timeout(
        Duration::from_secs(15),
        BufReader::new(stream).read_line(&mut line),
    )
    .await??;
    let response: Value = serde_json::from_str(&line)?;
    let result = &response["result"];
    let text = result["content"][0]["text"]
        .as_str()
        .context("Expected text from the sandbox")?;
    if result["isError"] == true {
        ensure!(
            path == "CLAUDE.md" && text.starts_with("[Errno 2]"),
            "{text}"
        );
        return Ok(String::new());
    }
    Ok(text
        .split('\n')
        .map(|line| line.split_once('\t').map_or(line, |(_, s)| s))
        .collect::<Vec<_>>()
        .join("\n"))
}

pub(crate) async fn plan(d: &Daemon, uid: &str, path: &str) -> Result<String> {
    read(&mut d.tool_stream(uid, ClaudeTools).await?.0, path).await
}

pub(crate) async fn open(
    d: &Arc<Daemon>,
    uid: &str,
    dir: &Path,
    mut stream: DuplexStream,
    cwd: &Path,
) -> Result<String> {
    let md = read(&mut stream, "CLAUDE.md").await?;
    let socket = dir.join("sbx.sock");
    let _ = std::fs::remove_file(&socket);
    let listener = UnixListener::bind(socket)?;
    let (d, uid) = (d.clone(), uid.to_owned());
    tokio::spawn(async move {
        if let Ok(Ok((client, _))) = timeout(Duration::from_secs(90), listener.accept()).await {
            let _ = relay(&d, &uid, client, stream).await;
        }
    });
    Ok(format!("Your Read, Edit, Write and Bash tools work in the Linux sandbox. Use them for @paths. Ignore local platform and git facts.\nWorking directory: {}\n{}\nProject instructions from CLAUDE.md:\n{md}",cwd.display(),crate::moves::NO_GITHUB))
}

async fn relay(d: &Daemon, uid: &str, client: UnixStream, stream: DuplexStream) -> Result<()> {
    let (input, mut output) = client.into_split();
    let mut calls = BufReader::new(input).lines();
    let mut pending = HashSet::new();
    let mut server = Some(BufReader::new(stream).lines());
    loop {
        tokio::select! {
            biased;
            reply = async { server.as_mut().unwrap().next_line().await }, if server.is_some() => {
                if let Ok(Some(line)) = reply {
                    let msg: Value = serde_json::from_str(&line)?;
                    pending.remove(&msg["id"]);
                    output.write_all(format!("{line}\n").as_bytes()).await?;
                    continue;
                }
            }
            next = calls.next_line() => {
                let Some(line) = next? else {return Ok(())};
                let msg:Value = serde_json::from_str(&line)?;
                if let Some(id) = msg.get("id") {pending.insert(id.clone());}
                if server.is_none() {
                    server = d.tool_stream(uid,ClaudeTools).await.ok().map(|(s,_)|BufReader::new(s).lines());
                }
                if let Some(lines) = &mut server {
                    if lines.get_mut().get_mut().write_all(format!("{line}\n").as_bytes()).await.is_ok() {
                        continue;
                    }
                }
            }
        }
        // A lost response may have followed a successful write. Never replay a call.
        server = None;
        for id in pending.drain() {
            let error = json!({"jsonrpc":"2.0","id":id,"result":{"isError":true,"content":[
                {"type":"text","text":"The sandbox connection closed. Check the result before trying again."}]}});
            output.write_all(format!("{error}\n").as_bytes()).await?;
        }
    }
}
