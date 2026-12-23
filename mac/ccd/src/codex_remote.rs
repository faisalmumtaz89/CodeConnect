//! One authenticated loopback endpoint per app-server. Each connection gets a fresh
//! sandbox stream. Nothing from a broken connection is replayed.
use crate::start_session::{agent_output, codex_probe, phone_environment, ReadyCodex};
use crate::{codex_client::Client, state::Daemon};
use anyhow::{ensure, Result};
use futures_util::{SinkExt, StreamExt};
use protocol::ws::ToolHelper::CodexExecServer;
use serde_json::{json, Value};
use std::{sync::Arc, time::Duration};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader, DuplexStream};
use tokio::net::{TcpListener, TcpStream};
use tokio::task::JoinSet;
use tokio_tungstenite::tungstenite::{handshake::server::Request, Message};

pub(crate) const UPDATE: &str =
    "Update Codex on this computer to 0.179.0 or later to work in the sandbox.";
pub(crate) const INSTALL: &str =
    "The sandbox could not install the same version of Codex as this computer. Nothing was sent.";
pub(crate) const UNPROVEN: &str =
    "Codex could not confirm that it would work only in the sandbox. Nothing was sent.";

fn supported(version: &str) -> bool {
    crate::start_session::version_in(version)
        .is_some_and(|((a, b, c), _)| (a, b, c) >= (0, 179, 0) && version == format!("{a}.{b}.{c}"))
}

pub(crate) async fn executor(daemon: &Daemon, version: &str) -> Option<ReadyCodex> {
    use std::process::Stdio;
    if !supported(version) {
        return None;
    }
    let env = phone_environment();
    let configured = daemon.config.agent_bin(&protocol::agent::AgentKind::Codex);
    if let Ok(own) = codex_probe(&env, configured).await {
        if own.version == version {
            return Some(own);
        }
    }
    // One workspace per sandbox. A reconnect can arrive while npm is still unpacking.
    static INSTALLING: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
    let _guard = INSTALLING.lock().await;
    let root = protocol::root_dir().join("exec-server");
    let dir = root.join(version);
    let staging = if dir.exists() {
        None
    } else {
        protocol::fsperm::private_dir(&root).ok()?;
        let tmp = tempfile::tempdir_in(&root).ok()?;
        let mut npm = tokio::process::Command::new("npm");
        npm.current_dir(tmp.path())
            .args(["install", "--prefix"])
            .arg(tmp.path())
            .args(["--ignore-scripts", "--no-audit", "--no-fund"])
            .arg(format!("@openai/codex@{version}"))
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .process_group(0)
            .kill_on_drop(true);
        let installed = agent_output(npm, Duration::from_secs(60)).await?;
        if !installed.status.success() {
            return None;
        }
        Some(tmp)
    };
    let prefix = staging.as_ref().map_or(dir.as_path(), |tmp| tmp.path());
    let program = "node_modules/.bin/codex";
    let bin = prefix.join(program);
    let mut copy = codex_probe(&env, Some(bin.to_str()?)).await.ok()?;
    if copy.version != version || copy.path != bin {
        return None;
    }
    if let Some(tmp) = staging {
        std::fs::rename(tmp.path(), &dir).ok()?;
        copy.path = dir.join(program);
    }
    Some(copy)
}

pub(crate) struct Remote {
    add: Value,
    pub environments: Value,
    _listener: JoinSet<()>,
}

impl Remote {
    pub async fn open(daemon: &Arc<Daemon>, uid: &str, version: &str) -> Result<Self> {
        ensure!(supported(version), UPDATE);
        let helper = CodexExecServer {
            version: version.into(),
        };
        let (first, cwd) = daemon.tool_stream(uid, helper.clone()).await?;
        ensure!(cwd.is_absolute(), UNPROVEN);
        let listener = TcpListener::bind(("127.0.0.1", 0)).await?;
        let url = format!("ws://{}", listener.local_addr()?);
        let token = protocol::uid::uuid_v4()?;
        let add = json!({"environmentId":"sbx","execServerUrl":url,"authBearerToken":token});
        let environments = json!([{"environmentId":"sbx","cwd":cwd}]);
        let (daemon, uid) = (daemon.clone(), uid.to_owned());
        let mut tasks = JoinSet::new();
        tasks.spawn(async move {
            let mut first = Some(first);
            let mut streams = JoinSet::new();
            let bearer = format!("Bearer {token}");
            while let Ok((socket, _)) = listener.accept().await {
                while streams.try_join_next().is_some() {}
                #[expect(
                    clippy::result_large_err,
                    reason = "tungstenite requires an HTTP error response"
                )]
                let upgrade = tokio_tungstenite::accept_hdr_async_with_config(
                    socket,
                    |req: &Request, response| {
                        let headers = req.headers();
                        if !headers.contains_key("origin")
                            && headers
                                .get("authorization")
                                .is_some_and(|h| h == bearer.as_str())
                        {
                            Ok(response)
                        } else {
                            Err(http::Response::builder().status(403).body(None).unwrap())
                        }
                    },
                    Some(crate::codex_client::ws_config()),
                );
                let Ok(Ok(ws)) = tokio::time::timeout(Duration::from_secs(5), upgrade).await else {
                    continue;
                };
                let stream = match first.take() {
                    Some(io) => io,
                    None => match daemon.tool_stream(&uid, helper.clone()).await {
                        Ok((io, path)) if path == cwd => io,
                        _ => continue,
                    },
                };
                streams.spawn(forward(ws, stream));
            }
        });
        Ok(Self {
            add,
            environments,
            _listener: tasks,
        })
    }

    pub async fn register(&self, client: &Client) -> Result<(), String> {
        client
            .call("environment/add", self.add.clone())
            .await
            .map_err(|_| UNPROVEN)?;
        Ok(())
    }

    pub fn selected(&self, settings: &Value) -> bool {
        let list = &settings["environments"];
        list.as_array().is_some_and(|entries| entries.len() == 1)
            && list[0]["environmentId"] == "sbx"
            && list[0]["cwd"] == self.environments[0]["cwd"]
    }

    pub async fn restore(&self, client: &Client, thread: &str) -> Result<(), String> {
        client
            .call(
                "thread/settings/update",
                json!({"threadId":thread,"environments":self.environments}),
            )
            .await
            .map_err(|_| UNPROVEN)?;
        // The settings acknowledgement is empty, even for an unchanged selection.
        let read = client
            .call(
                "thread/read",
                json!({"threadId":thread,"includeTurns":false}),
            )
            .await
            .map_err(|_| UNPROVEN)?;
        if read["thread"]["id"] != thread || !self.selected(&read["thread"]) {
            return Err(UNPROVEN.into());
        }
        Ok(())
    }
}

async fn forward(
    ws: tokio_tungstenite::WebSocketStream<TcpStream>,
    stream: DuplexStream,
) -> Result<()> {
    let (mut sink, mut source) = ws.split();
    let (input, mut output) = tokio::io::split(stream);
    let mut reader = BufReader::new(input);
    tokio::select! {
        r = async {
            while let Some(frame)=source.next().await {
                match frame? {
                    Message::Text(line) => {
                        ensure!(!line.contains('\n'));
                        output.write_all(line.as_bytes()).await?;
                        output.write_all(b"\n").await?;
                    }
                    Message::Ping(_) | Message::Pong(_) => (),
                    _ => break,
                }
            }
            Ok(())
        } => r,
        r = async {
            loop {
                let mut line=String::new();
                (&mut reader).take(64 << 20).read_line(&mut line).await?;
                ensure!(line.pop()==Some('\n'));
                sink.send(Message::Text(line)).await?;
            }
        } => r,
    }
}
