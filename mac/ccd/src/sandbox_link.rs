//! Home's daemon reaching a sandbox's (minor 94): at the provider's address, with the provider's headers that reach
//! it, saying hello with the sandbox's secret as any device does. The address, headers and secret a device handed
//! home are kept in memory for the move alone, as is the device token the first hello is given, which every later
//! connection of the move says hello with.

use std::collections::BTreeMap;
use std::time::Duration;

use crate::state::Daemon;
use anyhow::{bail, Context, Result};
use futures_util::{SinkExt, StreamExt};
use protocol::ws::{ClientMessage, ServerMessage, ToolHelper};
use std::{path::PathBuf, process::Stdio, sync::Arc};
use tokio::io::{self, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, DuplexStream};
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::WebSocketStream;

/// How long home waits for a sandbox's daemon to answer a connection and its hello.
const CONNECT_WAIT: Duration = Duration::from_secs(30);

/// A sandbox, as a device handed it to home for one move.
#[derive(Default)]
pub(crate) struct Target {
    /// `https://…`, or `http://…` on a test's loopback.
    pub address: String,
    pub headers: BTreeMap<String, String>,
    pub secret: String,
    pub session_uid: String,
    pub timer: Option<protocol::ws::SandboxTimer>,
    /// A move home stops the sandbox's working turn at once ([`protocol::ws::ClientMessage::RunMove`] `interrupt`).
    pub interrupt: bool,
    /// The device token the sandbox gave home's first hello of this move.
    pub token: tokio::sync::Mutex<Option<String>>,
}

impl std::fmt::Debug for Target {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Target")
            .field("address", &self.address)
            .finish_non_exhaustive()
    }
}

trait Io: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> Io for T {}

/// One connection to a sandbox's daemon, past its hello.
pub(crate) struct Link {
    socket: WebSocketStream<Box<dyn Io>>,
    /// The session the sandbox serves, as its hello's answer names it.
    pub sandbox: Option<protocol::ws::SandboxReadiness>,
    pub minor: u32,
}

impl Link {
    pub(crate) async fn workspace(target: &Target) -> Result<(Self, PathBuf)> {
        if !cfg!(test) && !target.address.starts_with("https://") {
            bail!("A remote workspace requires HTTPS.");
        }
        let link = Self::open(target).await?;
        let sandbox = link.sandbox.as_ref().context("Expected a sandbox")?;
        if link.minor < 101 || sandbox.session_uid != target.session_uid {
            bail!("This sandbox cannot serve this session.");
        }
        let cwd = sandbox.workspace_cwd.clone().context("No checkout")?;
        Ok((link, cwd.into()))
    }

    /// Connect to `target` and say hello as one of its devices.
    pub(crate) async fn open(target: &Target) -> Result<Link> {
        tokio::time::timeout(CONNECT_WAIT, Self::connect(target))
            .await
            .context("the sandbox did not answer in time")?
    }

    /// [`Self::open`] for a sandbox just made, whose service may still be starting: asked until it answers.
    pub(crate) async fn open_new(target: &Target) -> Result<Link> {
        let end = tokio::time::Instant::now() + CONNECT_WAIT;
        loop {
            match Self::open(target).await {
                Err(_) if tokio::time::Instant::now() < end => {
                    tokio::time::sleep(Duration::from_millis(250)).await
                }
                answer => return answer,
            }
        }
    }

    async fn connect(target: &Target) -> Result<Link> {
        let uri: http::Uri = target.address.parse().context("the sandbox's address")?;
        let tls = match uri.scheme_str() {
            Some("https") => true,
            Some("http") => false,
            _ => bail!("the sandbox's address is not http or https"),
        };
        let host = uri
            .host()
            .context("the sandbox's address names no host")?
            .to_string();
        let port = uri.port_u16().unwrap_or(if tls { 443 } else { 80 });
        let tcp = tokio::net::TcpStream::connect((host.as_str(), port)).await?;
        let stream: Box<dyn Io> = if tls {
            let connector = tokio::task::spawn_blocking(|| crate::tls::outbound_http1("sandbox"))
                .await
                .context("loading the trust store")??;
            let name = tokio_rustls::rustls::pki_types::ServerName::try_from(host.clone())?;
            Box::new(connector.connect(name, tcp).await?)
        } else {
            Box::new(tcp)
        };
        let scheme = if tls { "wss" } else { "ws" };
        let authority = uri.authority().context("the sandbox's address")?.as_str();
        let mut request = format!("{scheme}://{authority}/").into_client_request()?;
        for (name, value) in &target.headers {
            request.headers_mut().insert(
                http::HeaderName::from_bytes(name.as_bytes())?,
                http::HeaderValue::from_str(value)?,
            );
        }
        let (socket, _) = tokio_tungstenite::client_async(request, stream).await?;
        let mut link = Link {
            socket,
            sandbox: None,
            minor: 0,
        };
        let mut token = target.token.lock().await;
        let hello = ClientMessage::Hello {
            protocol_version: protocol::PROTOCOL_VERSION,
            session_title: false,
            token: Some(token.clone().unwrap_or_else(|| target.secret.clone())),
            pairing_code: None,
            client_id: None,
            client_name: Some("CodeConnect home".into()),
            device_name: Some("Home".into()),
            release: None,
        };
        link.send(&hello).await?;
        loop {
            match link.next().await? {
                ServerMessage::HelloAck {
                    device_token,
                    sandbox,
                    protocol_minor,
                    ..
                } => {
                    if let Some(timer) = target.timer.as_ref().filter(|_| {
                        sandbox
                            .as_ref()
                            .is_some_and(|s| s.session_uid == target.session_uid)
                    }) {
                        if protocol_minor < 95 {
                            bail!("Update the sandbox before moving this session.");
                        }
                        link.send(&ClientMessage::SandboxTimer(timer.clone()))
                            .await?;
                    }
                    if let Some(minted) = device_token {
                        *token = Some(minted);
                    }
                    link.minor = protocol_minor;
                    link.sandbox = sandbox;
                    return Ok(link);
                }
                ServerMessage::Error { message, .. } => {
                    bail!("the sandbox refused home: {message}")
                }
                _ => continue,
            }
        }
    }

    async fn send(&mut self, message: &ClientMessage) -> Result<()> {
        self.socket
            .send(Message::Text(serde_json::to_string(message)?))
            .await?;
        Ok(())
    }

    async fn next(&mut self) -> Result<ServerMessage> {
        loop {
            match self.socket.next().await {
                Some(Ok(Message::Text(text))) => {
                    if let Ok(message) = serde_json::from_str(&text) {
                        return Ok(message);
                    }
                }
                Some(Ok(Message::Close(_))) | None => bail!("the sandbox closed the connection"),
                Some(Ok(_)) => {}
                Some(Err(err)) => return Err(err.into()),
            }
        }
    }

    /// Send `message`, about `move_id`, and read until the sandbox answers about that move, within `wait`.
    pub(crate) async fn ask(
        &mut self,
        move_id: &str,
        message: &ClientMessage,
        wait: Duration,
    ) -> Result<ServerMessage> {
        self.send(message).await?;
        tokio::time::timeout(wait, async {
            loop {
                match self.next().await? {
                    reply @ (ServerMessage::MoveState { .. } | ServerMessage::MovePart { .. })
                        if answers(&reply, move_id) =>
                    {
                        return Ok(reply)
                    }
                    ServerMessage::Error { message, .. } => bail!("the sandbox refused: {message}"),
                    _ => continue,
                }
            }
        })
        .await
        .context("the sandbox did not answer in time")?
    }
}

fn answers(reply: &ServerMessage, move_id: &str) -> bool {
    match reply {
        ServerMessage::MoveState { move_id: id, .. }
        | ServerMessage::MovePart { move_id: id, .. } => id == move_id,
        _ => false,
    }
}

impl Daemon {
    pub(crate) async fn sandbox_target(&self, uid: &str) -> Result<Arc<Target>> {
        let target = self.moves.reach.lock().await.get(uid).cloned();
        target.context("Reconnect to the sandbox.")
    }

    pub(crate) async fn tool_stream(
        &self,
        uid: &str,
        helper: ToolHelper,
    ) -> Result<(DuplexStream, PathBuf)> {
        let target = self.sandbox_target(uid).await?;
        let (mut link, cwd) = Link::workspace(&target).await?;
        let uid = uid.to_owned();
        let (version, wait) = match &helper {
            ToolHelper::CodexExecServer { version } => {
                (Some(version.clone()), Duration::from_secs(70))
            }
            ToolHelper::ClaudeTools => (None, CONNECT_WAIT),
        };
        link.send(&ClientMessage::OpenToolStream { uid, helper })
            .await?;
        let reply = tokio::time::timeout(wait, link.next()).await??;
        let ServerMessage::ToolStreamOpened { codex_version } = reply else {
            bail!("The sandbox refused the tool stream.");
        };
        anyhow::ensure!(codex_version == version, crate::codex_remote::INSTALL);
        let (client, io) = io::duplex(65536);
        tokio::spawn(pump(link.socket, io, || {}));
        Ok((client, cwd))
    }
}

pub(crate) async fn pump<S>(
    ws: WebSocketStream<S>,
    io: DuplexStream,
    touch: impl Fn(),
) -> Result<()>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let (mut tx, mut rx) = ws.split();
    let (mut read, mut write) = io::split(io);
    let mut buf = [0; 32768];
    tokio::select! {
        r = async {
            let minute = Duration::from_secs(60);
            let mut by = tokio::time::Instant::now() + minute;
            while let Some(frame) = tokio::time::timeout_at(by,rx.next()).await? {
                match frame? {
                    Message::Binary(data) => { touch(); write.write_all(&data).await?; }
                    Message::Pong(_) => by = tokio::time::Instant::now() + minute,
                    Message::Ping(_) => (),
                    _ => break,
                }
            }
            Ok(())
        } => r,
        r = async {
            let mut ping = tokio::time::interval(Duration::from_secs(20));
            loop {
                let n = tokio::select! {
                    n = read.read(&mut buf) => n?,
                    _ = ping.tick() => { tx.send(Message::Ping(Vec::new())).await?; continue; }
                };
                if n == 0 { return Ok(()); }
                touch();
                tx.send(Message::Binary(buf[..n].into())).await?;
            }
        } => r,
    }
}

pub(crate) async fn serve(bin: PathBuf, cwd: &str, io: DuplexStream) -> Result<()> {
    let (mut input, mut output) = io::split(io);
    let mut cmd = tokio::process::Command::new(bin);
    cmd.current_dir(cwd).process_group(0);
    cmd.args(["exec-server", "--listen", "stdio"]);
    cmd.stdin(Stdio::piped()).stdout(Stdio::piped());
    let mut child = Exec(crate::spawn::spawn(&mut cmd)?);
    let mut stdin = child.0.stdin.take().unwrap();
    let mut stdout = child.0.stdout.take().unwrap();
    tokio::select! {
        r = io::copy(&mut input,&mut stdin) => r?,
        r = io::copy(&mut stdout,&mut output) => r?,
    };
    Ok(())
}

struct Exec(tokio::process::Child);
impl Drop for Exec {
    fn drop(&mut self) {
        if let Some(pid) = self.0.id() {
            // Find Codex's separate command groups while their parent still exists.
            let tools = protocol::proc_identity::tool_groups(pid as i32);
            // SAFETY: the unreaped child leads the process group we created for this stream.
            unsafe { libc::kill(-(pid as i32), libc::SIGKILL) };
            if !tools.is_empty() {
                let boot = protocol::proc_identity::boot_identity();
                crate::codex_host::end_tools("exec-server", &tools, boot);
            }
        }
    }
}
