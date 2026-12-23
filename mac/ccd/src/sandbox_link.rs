//! Home's daemon reaching a sandbox's (minor 94): at the provider's address, with the provider's headers that reach
//! it, saying hello with the sandbox's secret as any device does. The address, headers and secret a device handed
//! home are kept in memory for the move alone, as is the device token the first hello is given, which every later
//! connection of the move says hello with.

use std::collections::BTreeMap;
use std::time::Duration;

use anyhow::{bail, Context, Result};
use futures_util::{SinkExt, StreamExt};
use protocol::ws::{ClientMessage, ServerMessage};
use tokio::io::{AsyncRead, AsyncWrite};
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
    /// Connect to `target` and say hello as one of its devices.
    pub(crate) async fn open(target: &Target) -> Result<Link> {
        tokio::time::timeout(CONNECT_WAIT, Self::connect(target))
            .await
            .context("the sandbox did not answer in time")?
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
