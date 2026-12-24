//! Tailnet WebSocket server.
//!
//! **Gap-free replay is the load-bearing property.** The broadcast receiver is
//! created when the connection opens, *before* any backlog read. So for any
//! event E appended during a replay: either E was already in the store when we
//! read it (sent from the backlog), or it arrives on the broadcast afterwards.
//! A per-session watermark drops anything at or below what we already sent, so
//! the client sees every seq exactly once, in order, with no gap.
//!
//! When a client falls off the broadcast ring entirely we do not skip: we emit
//! an explicit `Resync` marker and re-read from the store. A gap the client
//! cannot detect is the one failure that makes an event log worthless.
//!
//! Transport is `wss://` when `tailscale cert` gave us a certificate and
//! `ws://` otherwise, **on the same port**. The first byte of a connection
//! decides which (see [`is_tls_hello`]): a TLS record always starts `0x16`, and
//! an HTTP request never does. That avoids a flag day between a daemon and a
//! phone app that ship independently, and `tls_required` is the switch for
//! turning plaintext off once every client has moved.
//!
//! Tailnet membership is not authentication, so the bearer token is checked on
//! every connection regardless of scheme.

use std::collections::{HashMap, VecDeque};
use std::net::{IpAddr, SocketAddr};
use std::sync::Arc;
use std::time::Duration;

use anyhow::{Context, Result};
use futures_util::{SinkExt, StreamExt};
use protocol::event::{Event, EventKind, Source};
use protocol::peer::PeerRequest;
use protocol::secret::Redacted;
use protocol::ws::{
    AnswerDecision, AnsweredOn, Capabilities, ClientMessage, GhState, ServerMessage,
    MAX_CLIENT_MESSAGE_BYTES,
};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::broadcast;
use tokio_rustls::TlsAcceptor;
use tokio_tungstenite::tungstenite::protocol::{Message, WebSocketConfig};

use crate::state::{AuthOutcome, Daemon};

/// Backlog page size. Bounds memory when a phone reconnects after a long trip.
const REPLAY_PAGE: u32 = 500;
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(10);
const KEEPALIVE: Duration = Duration::from_secs(30);
/// How often a paired device's `peers` frame is read again; it is sent only when
/// it changed.
const PEERS_REFRESH: Duration = if cfg!(test) {
    Duration::from_millis(200)
} else {
    Duration::from_secs(60)
};
/// The longest a single frame may take to reach the peer before the connection
/// is judged dead. Without it a peer that stops reading its socket wedges the
/// very `send` that a revocation, a teardown, or a keepalive would ride, and
/// the connection can never be closed. A healthy peer drains in milliseconds;
/// this bounds the pathological case to a fixed, generous window.
const WRITE_DEADLINE: Duration = Duration::from_secs(20);

/// The write deadline in force, so a test can drive the give-up path without
/// waiting the production twenty seconds. Zero (the default) means "use the
/// constant".
#[cfg(test)]
static TEST_WRITE_DEADLINE_MS: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

fn write_deadline() -> Duration {
    #[cfg(test)]
    {
        let ms = TEST_WRITE_DEADLINE_MS.load(std::sync::atomic::Ordering::Relaxed);
        if ms > 0 {
            return Duration::from_millis(ms);
        }
    }
    WRITE_DEADLINE
}

/// Whether plaintext (`ws://`) is admissible on a listener, and whether it is
/// *private*. Decided once at bind time from what the listener's address **is**
/// — never guessed per connection from where a peer claims to be.
///
/// The daemon's credential is a bearer token and a connection carries the
/// event log and the approval path, so the wire must be unreadable in
/// transit. That holds three ways: TLS, loopback (the bytes
/// never leave the machine), or this node's own Tailscale address (WireGuard
/// encrypts the path before it touches a network). Any other address —
/// an explicit `ws_bind` onto a LAN, say — gets TLS or nothing.
///
/// **Admissible and private are two questions, and they came apart when
/// `ws_allow_plaintext` was added.** That key lets an operator serve plaintext
/// on a LAN they vouch for, which is a decision about their network and *not* a
/// claim that the bytes are unreadable on it. Collapsing the two — the opt-in
/// used to answer [`Self::TrustedPath`] — meant every answer about privacy
/// silently included the one configuration where there is none.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum PlaintextTrust {
    /// Loopback or this node's own tailnet address: plaintext is already
    /// private in transit.
    TrustedPath,
    /// A LAN the operator vouched for with `ws_allow_plaintext`: plaintext is
    /// admitted, on their instruction, and is exactly as private as that
    /// network.
    OperatorAllowed,
    /// Anything else: plaintext would cross an unknown network in the clear,
    /// credential and all.
    RequireTls,
}

impl PlaintextTrust {
    /// Is a *plaintext* connection on this listener unreadable in transit?
    ///
    /// What the `private_transport` capability says of a connection without TLS.
    pub fn is_private(self) -> bool {
        matches!(self, PlaintextTrust::TrustedPath)
    }
}

/// Classify one listener address against this node's tailnet addresses.
pub fn plaintext_trust(bind: IpAddr, tailnet: &[IpAddr]) -> PlaintextTrust {
    if bind.is_loopback() || tailnet.contains(&bind) {
        PlaintextTrust::TrustedPath
    } else {
        PlaintextTrust::RequireTls
    }
}

pub async fn serve(
    daemon: Arc<Daemon>,
    addr: SocketAddr,
    token: Arc<String>,
    tls: Option<TlsAcceptor>,
    trust: PlaintextTrust,
) -> Result<()> {
    let listener = TcpListener::bind(addr)
        .await
        .with_context(|| format!("binding {addr}"))?;
    let plaintext_refused = daemon.config.tls_required || trust == PlaintextTrust::RequireTls;
    match (&tls, plaintext_refused) {
        (Some(_), true) => crate::log_info!("ws listening on wss://{addr} (plaintext refused)"),
        (Some(_), false) => crate::log_info!("ws listening on wss://{addr} (ws:// also accepted)"),
        (None, false) => crate::log_info!("ws listening on ws://{addr}"),
        // Said once, loudly, at startup. Otherwise the only evidence is a
        // per-connection debug line, and the operator sees a phone that cannot
        // connect with nothing in the log at the level they are running.
        (None, true) => crate::log_error!(
            "ws listening on {addr} but REFUSING EVERY CONNECTION: plaintext is not private \
             on this address and no certificate is available. Provide a certificate, or bind \
             loopback or this node's tailnet address."
        ),
    }

    accept_loop(daemon, listener, token, tls, trust).await
}

/// The accept loop, separated from the bind so a test can hand it a listener on
/// an ephemeral port and speak the real protocol to it.
async fn accept_loop(
    daemon: Arc<Daemon>,
    listener: TcpListener,
    token: Arc<String>,
    tls: Option<TlsAcceptor>,
    trust: PlaintextTrust,
) -> Result<()> {
    let limiter = Arc::new(ConnectionLimiter::new(
        daemon.config.ws_max_connections,
        daemon.config.ws_max_per_peer,
    ));

    loop {
        match listener.accept().await {
            Ok((stream, peer)) => {
                // Admission happens *before* the spawn, not inside it. A task
                // that spawns and then waits for a permit has already cost the
                // file descriptor and the task, which is the whole resource the
                // cap exists to protect.
                let Some(permit) = limiter.admit(peer.ip()) else {
                    crate::log_warn!(
                        "ws: refusing {peer}; at the connection limit ({} global, {} per peer)",
                        daemon.config.ws_max_connections,
                        daemon.config.ws_max_per_peer,
                    );
                    // Dropped, which sends RST/FIN immediately. A refused peer
                    // learns nothing it did not already know, and holding the
                    // socket open to say so would defeat the cap.
                    drop(stream);
                    continue;
                };
                let daemon = Arc::clone(&daemon);
                let token = Arc::clone(&token);
                let tls = tls.clone();
                tokio::spawn(async move {
                    // Released when this task ends, whatever ended it.
                    let _permit = permit;
                    if let Err(err) = accept(daemon, stream, peer.ip(), token, tls, trust).await {
                        crate::log_debug!("ws {peer} ended: {err:#}");
                    }
                });
            }
            Err(err) => {
                crate::log_error!("ws accept failed: {err}");
                tokio::time::sleep(Duration::from_millis(200)).await;
            }
        }
    }
}

/// A global connection cap with a per-peer share.
///
/// Both halves are needed and neither is sufficient. Without the global cap,
/// anything that can reach the tailnet port holds the daemon's entire
/// file-descriptor budget open — and the *local* IPC socket, which carries the
/// CLI, lives on the same budget. Without the
/// per-peer share, one misbehaving client reaches the global cap by itself and
/// every other device is refused.
///
/// A plain `Semaphore` would give the global half only, so this is a counter
/// map behind one short synchronous lock: admission is a few integer
/// comparisons on a map with as many entries as there are live peers.
struct ConnectionLimiter {
    global: usize,
    per_peer: usize,
    live: std::sync::Mutex<LiveConnections>,
}

#[derive(Default)]
struct LiveConnections {
    total: usize,
    by_peer: HashMap<std::net::IpAddr, usize>,
}

/// Holds one slot. Releasing on `Drop` is what makes the accounting correct
/// under every exit path — a returned error, a panic in the connection task, a
/// cancelled future — rather than only the one the author remembered.
struct ConnectionPermit {
    limiter: Arc<ConnectionLimiter>,
    peer: std::net::IpAddr,
}

impl ConnectionLimiter {
    fn new(global: usize, per_peer: usize) -> ConnectionLimiter {
        ConnectionLimiter {
            global,
            per_peer,
            live: std::sync::Mutex::new(LiveConnections::default()),
        }
    }

    fn admit(self: &Arc<Self>, peer: std::net::IpAddr) -> Option<ConnectionPermit> {
        let mut live = self.live.lock().unwrap_or_else(|p| p.into_inner());
        if live.total >= self.global {
            return None;
        }
        let count = live.by_peer.entry(peer).or_insert(0);
        if *count >= self.per_peer {
            // Leaves a zero entry behind when this was the peer's first
            // attempt; `release` prunes it, and a zero costs one map slot until
            // then.
            return None;
        }
        *count += 1;
        live.total += 1;
        Some(ConnectionPermit {
            limiter: Arc::clone(self),
            peer,
        })
    }

    fn release(&self, peer: std::net::IpAddr) {
        let mut live = self.live.lock().unwrap_or_else(|p| p.into_inner());
        live.total = live.total.saturating_sub(1);
        if let Some(count) = live.by_peer.get_mut(&peer) {
            *count = count.saturating_sub(1);
            // Pruned rather than left at zero: the map is keyed by remote
            // address, and a long-running daemon would otherwise accumulate one
            // entry per address that ever connected.
            if *count == 0 {
                live.by_peer.remove(&peer);
            }
        }
    }

    #[cfg(test)]
    fn live_total(&self) -> usize {
        self.live.lock().unwrap_or_else(|p| p.into_inner()).total
    }
}

impl Drop for ConnectionPermit {
    fn drop(&mut self) {
        self.limiter.release(self.peer);
    }
}

/// Decide the scheme from the first byte, then hand off to the same client loop.
async fn accept(
    daemon: Arc<Daemon>,
    stream: TcpStream,
    peer: IpAddr,
    token: Arc<String>,
    tls: Option<TlsAcceptor>,
    trust: PlaintextTrust,
) -> Result<()> {
    // Nagle costs latency on the small JSON frames this protocol is made of.
    let _ = stream.set_nodelay(true);

    // One rule for every plaintext path below: the operator's `tls_required`,
    // or a listener address on which plaintext would cross a network in the
    // clear. Enforced before the WebSocket handshake, so a refused connection
    // never reaches the credential exchange at all.
    let plaintext_refused = daemon.config.tls_required || trust == PlaintextTrust::RequireTls;

    let Some(acceptor) = tls else {
        if plaintext_refused {
            // Refusing is the honest outcome: silently serving plaintext would
            // contradict what the operator asked for, what the listener's
            // address can keep private, and what `capabilities.tls` reports.
            anyhow::bail!("plaintext is refused on this listener and no certificate is available");
        }
        if daemon.sandbox.get().is_some() {
            let mut first = [0];
            tokio::time::timeout(HANDSHAKE_TIMEOUT, stream.peek(&mut first)).await??;
            if first[0] == b'P' {
                return crate::transfer::serve(stream, token, Some(daemon)).await;
            }
        }
        return handle_client(daemon, stream, peer, token, false, trust).await;
    };

    // `peek` reads without consuming, so the byte is still there for the TLS
    // handshake. A stream that closes before its first byte is just a probe.
    let mut first = [0u8; 1];
    let peeked = tokio::time::timeout(HANDSHAKE_TIMEOUT, stream.peek(&mut first))
        .await
        .context("timed out waiting for the first byte")?
        .context("peeking the first byte")?;
    if peeked == 0 {
        return Ok(());
    }

    if is_tls_hello(first[0]) {
        let stream = tokio::time::timeout(HANDSHAKE_TIMEOUT, acceptor.accept(stream))
            .await
            .context("tls handshake timed out")?
            .context("tls handshake failed")?;
        return handle_client(daemon, stream, peer, token, true, trust).await;
    }

    if plaintext_refused {
        crate::log_warn!("ws: refused a plaintext connection (wss is required on this listener)");
        return Ok(());
    }
    handle_client(daemon, stream, peer, token, false, trust).await
}

/// `0x16` is the TLS `handshake` content type. No HTTP request method begins
/// with that byte, so one byte separates the two protocols unambiguously.
fn is_tls_hello(first: u8) -> bool {
    first == 0x16
}

async fn handle_client<S>(
    daemon: Arc<Daemon>,
    stream: S,
    // Where the connection came from: the one thing another computer's daemon is
    // known by (`protocol::peer`).
    peer: IpAddr,
    token: Arc<String>,
    tls_active: bool,
    trust: PlaintextTrust,
) -> Result<()>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    // Whether *this* connection's bytes are unreadable in transit: TLS, or a
    // listener address on which plaintext already is. Not the
    // `ws_allow_plaintext` LAN, where the operator vouched for their network
    // and not for the bytes on it. The ack reports it as `private_transport`.
    let private_transport = tls_active || trust.is_private();
    let config = WebSocketConfig {
        max_message_size: Some(MAX_CLIENT_MESSAGE_BYTES),
        max_frame_size: Some(MAX_CLIENT_MESSAGE_BYTES),
        ..Default::default()
    };
    let ws = tokio::time::timeout(
        HANDSHAKE_TIMEOUT,
        tokio_tungstenite::accept_async_with_config(stream, Some(config)),
    )
    .await
    .context("websocket handshake timed out")?
    .context("websocket handshake failed")?;

    let (mut sink, mut source) = ws.split();
    // Subscribed before any backlog read — see the module comment.
    let mut events = daemon.events_tx.subscribe();
    // Subscribed *before* the hello that learns this connection's device id, so
    // a revocation racing the handshake cannot slip between the two: the
    // message is already queued on this receiver when the id arrives, and the
    // authentication path re-checks `revoked` itself.
    let mut revocations = daemon.revocations_tx.subscribe();
    // The accounts listing, pushed whenever it changes (minor 48), once this connection has itself sent an accounts
    // request: an app too old to read the frame never asks, and an iPhone's warns of every frame it can't read.
    // Subscribed at that first request, so nothing older than its answer follows it.
    let mut login_input: Option<crate::accounts::LoginInput> = None;
    let mut last_login: Option<tokio::task::JoinHandle<()>> = None;
    let mut accounts_pushed: Option<broadcast::Receiver<ServerMessage>> = None;
    let mut reads_titles = false;
    let mut titles_pushed: Option<broadcast::Receiver<ServerMessage>> = None;
    // The sign-in of a sandbox's agent, told to each of its devices as it stands and as it changes (minor 102).
    let mut sign_in_seen = daemon
        .sandbox
        .get()
        .map(|_| crate::sandbox_signin::subscribe(&daemon));
    let mut watermarks: HashMap<String, u64> = HashMap::new();
    let mut authed = false;
    // Which device this connection belongs to, if any.
    //
    // Load-bearing for revocation: `hello` happens once and a phone then holds
    // the socket open for hours. Without re-checking, `codeconnect revoke` would take
    // effect only on the *next* connection — leaving a revoked device able to
    // keep answering approvals and typing into the session's TTY, which is the
    // opposite of what the operator just asked for.
    let mut device_id: Option<String> = None;
    // The owner of the uploads sent on this connection: what no message attached goes when it
    // closes, however it closes.
    let connection = UploadOwner::new(&daemon);
    // The Tailscale device this connection's peer is, when it is known: Tailscale's word for the address it came
    // from, else the node its device was last seen from. It is left out of the `peers` frame this connection gets.
    let mut viewer_node: Option<String> = None;
    // Which kind of device it is, as its hello named it: what its answers are
    // recorded as coming from.
    let mut answered_on = AnsweredOn::Iphone;
    // The backlog this connection is part-way through paging out. A replay is
    // however many events the store holds, and awaiting it inside the arm that
    // asked for it is the loop standing still for all of them. Its own local so
    // no other arm's borrow ever meets it.
    let mut backlog = Backlog::default();
    // Earlier pages the phone asked for, stepped the same way and for the same
    // reason. Its own queue rather than the backlog's: a page moves no
    // watermark and is not a delivery the push gate may count.
    let mut history = History::default();
    // Answers worked out off this loop (`list_projects`, `start_session`): they
    // take seconds of shells and git, which the loop must not stand still for.
    let (replies_tx, mut replies) = tokio::sync::mpsc::unbounded_channel::<ServerMessage>();
    // Bound concurrent off-loop rewind tasks per connection so a noisy client cannot spawn
    // unbounded provider RPC tasks on the daemon.
    let rewind_permits = Arc::new(tokio::sync::Semaphore::new(8));
    // A confirmed summary holds its permit while the new session answers: one at a time per connection.
    let handoff_permits = Arc::new(tokio::sync::Semaphore::new(1));
    let mut keepalive = tokio::time::interval(KEEPALIVE);
    keepalive.tick().await; // the first tick completes immediately
                            // The `peers` frame this connection last sent, and the re-reads that keep it
                            // current: each one runs off this loop, because `tailscale status` can take
                            // seconds to give up, and comes back on `peers_read`.
    let mut peers_sent: Option<String> = None;
    let mut peers_refresh = tokio::time::interval(PEERS_REFRESH);
    peers_refresh.tick().await;
    let (peers_reader, mut peers_read) = tokio::sync::mpsc::unbounded_channel::<ServerMessage>();
    // This connection's view of a run's shell (`crate::terminal`), one at a time, and the open in flight, by its
    // attachment id: an open waits on the run's gate and starts a shell, so it finishes off this loop and comes back
    // on `terminal_opened`. One finishing for an id no longer asked for is dropped, letting its shell go.
    let mut terminal: Option<crate::terminal::Attachment> = None;
    let mut terminal_opening: Option<String> = None;
    let (terminal_open_done, mut terminal_opened) = tokio::sync::mpsc::unbounded_channel::<(
        String,
        std::result::Result<crate::terminal::Opened, &'static str>,
    )>();

    let auth_deadline = tokio::time::sleep(HANDSHAKE_TIMEOUT);
    tokio::pin!(auth_deadline);

    loop {
        tokio::select! {
            incoming = source.next() => {
                let Some(message) = incoming else { return Ok(()) };
                let message = message.context("websocket read failed")?;
                let text = match message {
                    Message::Text(text) => text,
                    Message::Binary(bytes) => String::from_utf8_lossy(&bytes).into_owned(),
                    Message::Close(_) => return Ok(()),
                    // tungstenite answers Ping frames itself.
                    Message::Ping(_) | Message::Pong(_) | Message::Frame(_) => continue,
                };

                let parsed: ClientMessage = match serde_json::from_str(&text) {
                    Ok(parsed) => parsed,
                    Err(err) => {
                        // Not a phone message: before a phone's hello it may be
                        // another computer's daemon asking one thing, answered once. A
                        // sandbox has no other computers.
                        if !authed && daemon.sandbox.get().is_none() {
                            if let Ok(request) = serde_json::from_str::<PeerRequest>(&text) {
                                let reply = daemon.serve_peer(peer, request).await;
                                sink.send(Message::Text(serde_json::to_string(&reply)?)).await?;
                                let _ = sink.close().await;
                                return Ok(());
                            }
                        }
                        send(&mut sink, &ServerMessage::Error {
                            code: "bad_request".into(),
                            message: format!("undecodable message: {err}"),
                        }).await?;
                        continue;
                    }
                };

                if !authed {
                    match &parsed {
                        ClientMessage::Hello {
                            protocol_version,
                            session_title,
                            token: given,
                            pairing_code,
                            client_name,
                            device_name,
                            release,
                            ..
                        } => {
                            // Checked *before* the credential, and refused
                            // rather than warned about. The major version is
                            // the "can we talk at all" question: a client on a
                            // different major has, by the definition of the
                            // number, a different idea of what these messages
                            // mean — and the previous behaviour was to log a
                            // warning and then grant full access to the event
                            // log and the approval path anyway. Doing it first
                            // also means an incompatible peer never reaches the
                            // token comparison, so it cannot be used to probe
                            // credentials.
                            if *protocol_version != protocol::PROTOCOL_VERSION {
                                // A newer client: this computer checks for its own update at once.
                                if *protocol_version > protocol::PROTOCOL_VERSION {
                                    if let Some(update) = daemon.self_update.get() {
                                        update.heard_newer_major();
                                    }
                                }
                                crate::log_warn!(
                                    "ws: refusing a client speaking protocol {protocol_version}; \
                                     we speak {}",
                                    protocol::PROTOCOL_VERSION
                                );
                                send(&mut sink, &ServerMessage::Error {
                                    code: "protocol_mismatch".into(),
                                    message: protocol::PROTOCOL_MISMATCH.into(),
                                }).await?;
                                return Ok(());
                            }
                            // Read once for both: whether Tailscale vouches for
                            // this address, and the `peers` frame a paired device
                            // is sent after its ack.
                            let tailnet = daemon.read_tailnet().await;
                            let vouched = match &tailnet {
                                Some(tailnet) => tailnet.sender(peer).map(|node| node.id.clone()),
                                None => Err(protocol::tailnet::Refusal::Unknown),
                            };
                            let outcome = daemon
                                .authenticate(
                                    &token,
                                    given.as_deref(),
                                    pairing_code.as_deref(),
                                    // The name a new device is listed under: what it calls itself, else
                                    // the app's name, as before minor 44.
                                    device_name.as_deref().or(client_name.as_deref()),
                                    vouched.as_deref().map_err(|refusal| *refusal),
                                )
                                .await;
                            let ack = match outcome {
                                AuthOutcome::Revoked => {
                                    crate::log_info!(
                                        "ws: a revoked device's token tried to connect"
                                    );
                                    // Only a holder of that pairing's token reaches this. It
                                    // is told "revoked", not "unauthorized", so it waits and
                                    // reconnects when the computer allows it again instead of
                                    // being sent to pair with a new code. A stranger, lacking
                                    // the token, still learns nothing.
                                    send(&mut sink, &ServerMessage::Error {
                                        code: "revoked".into(),
                                        message: "this device has been revoked".into(),
                                    }).await?;
                                    return Ok(());
                                }
                                AuthOutcome::Rejected(reason) => {
                                    crate::log_warn!("ws: rejected a client ({reason})");
                                    // One opaque message for every failure: a
                                    // peer that cannot authenticate learns
                                    // nothing about *which* credential was wrong.
                                    send(&mut sink, &ServerMessage::Error {
                                        code: "unauthorized".into(),
                                        message: "invalid credentials".into(),
                                    }).await?;
                                    return Ok(());
                                }
                                outcome => outcome,
                            };
                            // A paired device that now names itself differently is listed under its
                            // new name; one that names nothing keeps the name it has.
                            if let (AuthOutcome::Device(device), Some(name)) =
                                (&ack, device_name.as_deref())
                            {
                                if let Err(err) = daemon
                                    .db
                                    .rename_device(device.device_id.clone(), name.to_string())
                                    .await
                                {
                                    crate::log_error!(
                                        "could not rename device {}: {err:#}",
                                        device.device_id
                                    );
                                }
                            }
                            authed = true;
                            reads_titles = *session_title;
                            if let (Some(release), Some(update)) =
                                (release.as_deref(), daemon.self_update.get())
                            {
                                update.heard_release(release);
                            }
                            viewer_node = vouched.as_ref().ok().cloned().or_else(|| match &ack {
                                AuthOutcome::Device(device) => device.tailnet_node.clone(),
                                _ => None,
                            });
                            device_id = match &ack {
                                AuthOutcome::Device(device) => Some(device.device_id.clone()),
                                AuthOutcome::Paired { device_id, .. } => Some(device_id.clone()),
                                _ => None,
                            };
                            answered_on = AnsweredOn::from_client_name(client_name.as_deref());
                            // A device is listed as the kind its app says it is; a hello naming no app keeps the mark.
                            if let (Some(device), Some(_)) = (&device_id, &client_name) {
                                if let Err(err) =
                                    daemon.db.set_device_kind(device.clone(), answered_on).await
                                {
                                    crate::log_error!("could not mark device {device}'s kind: {err:#}");
                                }
                            }
                            crate::log_info!(
                                "ws: client {:?} connected over {} as {}",
                                client_name.as_deref().unwrap_or("unnamed"),
                                if tls_active { "wss" } else { "ws" },
                                describe(&ack),
                            );
                            match hello_ack(&daemon, ack, tls_active, private_transport).await {
                                Ok(ack) => send(&mut sink, &ack).await?,
                                // The ack could not be built truthfully — the
                                // one read it makes failed, and a `None` in its
                                // place would tell the phone something false
                                // about its own registration. Close honestly
                                // rather than hand it that; the phone reconnects
                                // and a transient fault is gone by the retry.
                                Err(err) => {
                                    crate::log_error!("ws: could not build hello_ack: {err:#}");
                                    send(
                                        &mut sink,
                                        &ServerMessage::Error {
                                            code: "handshake_failed".into(),
                                            message: "the daemon could not read the state this \
                                                      handshake must report; reconnect to retry"
                                                .into(),
                                        },
                                    )
                                    .await?;
                                    return Ok(());
                                }
                            }
                            if device_id.is_some() && daemon.sandbox.get().is_none() {
                                let frame = peers_frame(&daemon, tailnet.as_ref(), peer, viewer_node.as_deref());
                                peers_sent = Some(serde_json::to_string(&frame)?);
                                send(&mut sink, &frame).await?;
                            }
                            // The ack carried what a re-read would, so the first
                            // re-read is a whole period after it.
                            peers_refresh.reset();
                        }
                        _ => {
                            send(&mut sink, &ServerMessage::Error {
                                code: "unauthorized".into(),
                                message: "hello must come first".into(),
                            }).await?;
                            return Ok(());
                        }
                    }
                    continue;
                }

                // Checked before *every* message, not only the mutating ones:
                // a revoked device must not be able to keep reading the event
                // log either. One indexed lookup against a table with a handful
                // of rows, on a connection that is already doing JSON.
                if revoked(&daemon, device_id.as_deref()).await {
                    crate::log_warn!(
                        "ws: closing a connection for revoked device {:?}",
                        device_id.as_deref().unwrap_or("?")
                    );
                    send(&mut sink, &ServerMessage::Error {
                        code: "revoked".into(),
                        message: "this device has been revoked".into(),
                    }).await?;
                    return Ok(());
                }

                // A sandbox serves its own session and no other.
                if let Some(sandbox) = daemon.sandbox.get() {
                    if named_session(&parsed).is_some_and(|named| named != sandbox.session_uid) {
                        send(&mut sink, &ServerMessage::Error {
                            code: "unknown_session".into(),
                            message: format!("this sandbox serves only session {}", sandbox.session_uid),
                        }).await?;
                        continue;
                    }
                }

                if daemon.sandbox.get().is_some() && crate::sandbox::meaningful(&parsed) {
                    let capped = {
                        let mut timer = daemon.timer.lock().unwrap();
                        timer.touch();
                        timer.capped()
                    };
                    if capped && matches!(parsed, ClientMessage::StartSession { .. } | ClientMessage::Compose { .. } | ClientMessage::SendText { .. } | ClientMessage::Answer { .. }) {
                        send(&mut sink, &ServerMessage::Error {
                            code: "sandbox_cap".into(), message: "The monthly cap has been reached.".into()
                        }).await?;
                        continue;
                    }
                }

                // A session that has moved, or is moving, changes only in the place that writes it: every change
                // named to this copy is refused, from every client. Reading it is not a change.
                if let Some(named) = named_session(&parsed).filter(|_| changes(&parsed)) {
                    let uid = match daemon.resolve_optional(named).await {
                        Ok(Some(row)) => Some(row.session_uid),
                        _ => None,
                    };
                    if let Some(why) = uid.and_then(|uid| crate::moves::refusal(&daemon, &uid)) {
                        send(&mut sink, &ServerMessage::Error { code: "moved".into(), message: why }).await?;
                        continue;
                    }
                }

                // The sandboxes a Start answer asks for are made by the paired device that answered ([`crate::starts`]).
                if let (ClientMessage::Answer { request_id, decision: AnswerDecision::Start { .. }, .. }, Some(_)) = (&parsed, &device_id) {
                    daemon.start_devices.answering(request_id, replies_tx.clone());
                }

                if let ClientMessage::OpenToolStream { uid: session_uid, helper } = parsed {
                    let mut stop = daemon.moves.tools.subscribe();
                    let Some(cwd) = daemon.workspace_cwd(&session_uid)? else { anyhow::bail!("Unknown workspace") };
                    if !private_transport || device_id.is_none() || daemon.timer.lock().unwrap().capped() {
                        anyhow::bail!("Tool stream refused");
                    }
                    let codex = if let protocol::ws::ToolHelper::CodexExecServer { version } = &helper {
                        crate::codex_remote::executor(&daemon, version).await
                    } else { None };
                    let codex_version = codex.as_ref().map(|c| c.version.clone());
                    send(&mut sink, &ServerMessage::ToolStreamOpened { codex_version }).await?;
                    let ws = sink.reunite(source).ok().context("Tool stream closed")?;
                    let (io, pipe) = tokio::io::duplex(65536);
                    let run = async {
                        if matches!(helper, protocol::ws::ToolHelper::ClaudeTools) {
                            let (input, output) = tokio::io::split(io);
                            return crate::claude_tools::serve(&cwd, &session_uid, input, output).await;
                        }
                        let codex = codex.context("Missing Codex")?;
                        crate::sandbox_link::serve(codex.path, &cwd, io).await
                    };
                    let revoked = async {
                        while let Ok(id) = revocations.recv().await {
                            if device_id.as_deref() == Some(id.as_str()) { break }
                        }
                    };
                    return tokio::select! {
                        // The helper's end closes its side of the pipe, and the pump ends once that is empty.
                        (r, _) = async { tokio::join!(crate::sandbox_link::pump(ws, pipe, || daemon.timer.lock().unwrap().touch()), run) } => r,
                        _ = revoked => Ok(()),
                        _ = stop.changed() => Ok(()),
                    };
                }
                // A move's messages, off the loop: a move waits for a turn and sends a session.
                if is_move(&parsed) {
                    if device_id.is_none() || (!private_transport && matches!(parsed, ClientMessage::SandboxReach(_) | ClientMessage::SignInSandbox { .. } | ClientMessage::SandboxCredential { .. } | ClientMessage::WorkspaceControl { .. } | ClientMessage::FetchMove { .. } | ClientMessage::StageMove { .. })) {
                        send(&mut sink, &ServerMessage::Error {
                            code: "not_authorised".into(),
                            message: "only a paired device moves a session".into(),
                        }).await?;
                        continue;
                    }
                    let (daemon, replies) = (Arc::clone(&daemon), replies_tx.clone());
                    tokio::spawn(async move {
                        if let Some(reply) = crate::moves::handle(&daemon, &parsed, &replies).await {
                            let _ = replies.send(reply);
                        }
                    });
                    continue;
                }

                // Off the loop: the sample waits half a second for the CPU, and
                // nothing else on this connection may wait behind it.
                if matches!(parsed, ClientMessage::GetMachineStats) {
                    let home = std::env::var_os("HOME").map(std::path::PathBuf::from);
                    let replies = replies_tx.clone();
                    tokio::spawn(async move {
                        let stats = crate::machine::stats(home.as_deref()).await;
                        let _ = replies.send(ServerMessage::MachineStats {
                            cpu: stats.cpu,
                            memory_used: stats.memory_used,
                            memory_total: stats.memory_total,
                            disk_used: stats.disk_used,
                            disk_total: stats.disk_total,
                            captured_at: protocol::time::now_rfc3339(),
                        });
                    });
                    continue;
                }

                // A run's shell: a paired device, and only over a transport nothing on the path can read, since what
                // it carries is a shell's keystrokes and output.
                if let Some(attachment_id) = terminal_frame(&parsed) {
                    let Some(device) = device_id.as_deref().filter(|_| private_transport) else {
                        send(&mut sink, &terminal_closed(attachment_id, protocol::ws::terminal_closed::NOT_AUTHORISED)).await?;
                        continue;
                    };
                    if let Some(reason) = handle_terminal(
                        &daemon,
                        device,
                        parsed,
                        &mut terminal,
                        &mut terminal_opening,
                        &terminal_open_done,
                    ) {
                        send(&mut sink, &reason).await?;
                    }
                    continue;
                }

                // Off the loop, for a paired device: git in a large repository takes
                // seconds, and an approval on this connection must not wait behind it.
                if let ClientMessage::SandboxGithub {
                    session_uid, epoch, address, headers, secret, request_id, action,
                } = parsed {
                    if device_id.is_none() || daemon.sandbox.get().is_some() {
                        send(&mut sink, &ServerMessage::Error {
                            code: "not_authorised".into(),
                            message: "Ask the session's home from a paired device.".into(),
                        }).await?;
                        continue;
                    }
                    let daemon = daemon.clone();
                    let replies = replies_tx.clone();
                    tokio::spawn(async move {
                        let remote = crate::transfer::Remote { address, headers, secret };
                        let reply = daemon.sandbox_github(session_uid, epoch, remote, request_id, action).await;
                        let _ = replies.send(reply);
                    });
                    continue;
                }
                if let ClientMessage::GetRunGit { session_id } = parsed {
                    if device_id.is_none() {
                        send(&mut sink, &ServerMessage::Error {
                            code: "not_authorised".into(),
                            message: "only a paired device may read a session's repository".into(),
                        }).await?;
                        continue;
                    }
                    let daemon = daemon.clone();
                    let replies = replies_tx.clone();
                    tokio::spawn(async move {
                        // Whatever git, or the registry, could not say is the answer's note,
                        // so the reply always names the run it answers.
                        let (git, note) = match daemon.run_git(&session_id).await {
                            Ok(Ok(git)) => (Some(git), None),
                            Ok(Err(note)) => (None, Some(note)),
                            Err(err) => (None, Some(format!("{err}"))),
                        };
                        let _ = replies.send(ServerMessage::RunGit { session_id, git, note });
                    });
                    continue;
                }

                // This computer's GitHub account: off the loop and for a paired device. GitHub is asked,
                // and may take its few seconds.
                if let ClientMessage::GetGithubAccount { request_id } = parsed {
                    if device_id.is_none() || daemon.sandbox.get().is_some() {
                        send(&mut sink, &ServerMessage::Error {
                            code: "not_authorised".into(),
                            message: "only a paired device may read this computer's GitHub account".into(),
                        }).await?;
                        continue;
                    }
                    let gh_bin = daemon.config.gh_bin.clone();
                    let replies = replies_tx.clone();
                    tokio::spawn(async move {
                        let (gh, login) = match crate::github::account(gh_bin.as_deref()).await {
                            Ok(login) => (GhState::SignedIn, Some(login)),
                            Err(crate::github::Unavailable::Missing) => (GhState::Missing, None),
                            Err(crate::github::Unavailable::SignedOut) => (GhState::SignedOut, None),
                            Err(crate::github::Unavailable::NoAccess) => (GhState::NoAccess, None),
                            Err(crate::github::Unavailable::Down) => (GhState::Unknown, None),
                        };
                        let _ = replies.send(ServerMessage::GithubAccount { request_id, gh, login });
                    });
                    continue;
                }

                // A run's conflicts with its base: off the loop and for a paired device, as its
                // repository is; the base's fetch may take seconds.
                if matches!(parsed, ClientMessage::GetConflicts { .. } | ClientMessage::GetConflict { .. }) {
                    if device_id.is_none() {
                        send(&mut sink, &ServerMessage::Error {
                            code: "not_authorised".into(),
                            message: "only a paired device may read a session's conflicts".into(),
                        }).await?;
                        continue;
                    }
                    let daemon = daemon.clone();
                    let replies = replies_tx.clone();
                    tokio::spawn(async move {
                        let reply = match parsed {
                            ClientMessage::GetConflicts { session_id } => {
                                conflicts_reply(&daemon, session_id).await
                            }
                            ClientMessage::GetConflict { session_id, path, head_oid, base_oid } => {
                                conflict_reply(&daemon, session_id, path, &head_oid, &base_oid).await
                            }
                            _ => return,
                        };
                        let _ = replies.send(reply);
                    });
                    continue;
                }

                // Off the loop: a run's diff waits its turn at the folder's git gate, behind a
                // commit whose hooks may take minutes.
                if let ClientMessage::GetDiff { session_id, from_base } = parsed {
                    let daemon = daemon.clone();
                    let replies = replies_tx.clone();
                    tokio::spawn(async move {
                        let _ = replies.send(diff_reply(&daemon, session_id, from_base).await);
                    });
                    continue;
                }

                // What became of a message a Stop cancelled: for a paired device; its notice, pushed as any
                // event is, is the answer, and a refusal is `bad_request`.
                if let ClientMessage::SettleNotSent { session_id, request_id, how } = parsed {
                    let refusal = if device_id.is_none() {
                        Some(("not_authorised", "only a paired device may settle a stopped message".to_string()))
                    } else {
                        daemon
                            .settle_not_sent(&session_id, &request_id, how)
                            .await
                            .err()
                            .map(|why| ("bad_request", why))
                    };
                    if let Some((code, message)) = refusal {
                        send(&mut sink, &ServerMessage::Error { code: code.into(), message }).await?;
                    }
                    continue;
                }

                // An action on a run's repository: off the loop and for a paired device, as
                // the read is; a commit's hooks may take minutes.
                if let ClientMessage::GitAction { request_id, session_uid, action } = parsed {
                    if device_id.is_none() {
                        send(&mut sink, &ServerMessage::Error {
                            code: "not_authorised".into(),
                            message: "only a paired device may act on a session's repository".into(),
                        }).await?;
                        continue;
                    }
                    let daemon = daemon.clone();
                    let replies = replies_tx.clone();
                    tokio::spawn(async move {
                        let result = daemon.git_action(&session_uid, &request_id, &action).await;
                        let _ = replies.send(ServerMessage::GitActionResult {
                            request_id,
                            session_uid,
                            result,
                        });
                    });
                    continue;
                }

                // A removal: off the loop, since a run that is running is stopped first, which takes seconds.
                if let ClientMessage::DeleteSession { session_uid } = parsed {
                    let (daemon, replies) = (Arc::clone(&daemon), replies_tx.clone());
                    tokio::spawn(async move {
                        let _ = replies.send(remove(&daemon, session_uid).await);
                    });
                    continue;
                }

                // Rewind: off the loop (it runs provider RPCs and holds session_control_gate)
                // and restricted to paired devices, matching `git_action` and `start_session`.
                if matches!(&parsed, ClientMessage::Rewind { .. } | ClientMessage::PreviewRewind { .. }) {
                    let (session_id, request_id, prompt_seq, expected_epoch, edit) = match parsed {
                        ClientMessage::Rewind { session_id, request_id, prompt_seq, expected_epoch, edited_prompt, restore_files } =>
                            (session_id, request_id, prompt_seq, expected_epoch, Some((edited_prompt, restore_files))),
                        ClientMessage::PreviewRewind { session_id, request_id, prompt_seq, expected_epoch } =>
                            (session_id, request_id, prompt_seq, expected_epoch, None),
                        _ => unreachable!(),
                    };
                    if device_id.is_none() {
                        send(
                            &mut sink,
                            &refused_rewind(session_id, request_id, REWIND_UNPAIRED),
                        )
                        .await?;
                        continue;
                    }
                    let Ok(permit) = Arc::clone(&rewind_permits).try_acquire_owned() else {
                        send(
                            &mut sink,
                            &refused_rewind(
                                session_id,
                                request_id,
                                "too many concurrent rewind requests on this connection",
                            ),
                        )
                        .await?;
                        continue;
                    };
                    let daemon = daemon.clone();
                    let replies = replies_tx.clone();
                    tokio::spawn(async move {
                        let _permit = permit;
                        let result = match edit {
                            Some((text, files)) => daemon.execute_rewind(&session_id, &request_id, prompt_seq, expected_epoch, text, files).await,
                            None => daemon.preview_rewind(&session_id, prompt_seq, expected_epoch).await,
                        };
                        let _ = replies.send(ServerMessage::RewindResult {
                            session_id,
                            request_id,
                            result,
                        });
                    });
                    continue;
                }

                // A cancel is answered here, not behind the one handoff a connection carries: the handoff it ends is
                // that one, waiting.
                if let ClientMessage::CancelHandoff { request_id, token } = &parsed {
                    let (session_id, result) = if device_id.is_some() && private_transport {
                        crate::handoff::cancel(&daemon, connection.id, token)
                    } else {
                        (
                            String::new(),
                            protocol::ws::HandoffResult::Refused { detail: HANDOFF_NOT_ALLOWED.to_string() },
                        )
                    };
                    send(&mut sink, &ServerMessage::HandoffResult {
                        session_id,
                        request_id: request_id.clone(),
                        result,
                    }).await?;
                    continue;
                }

                // Continuing a conversation with another agent: off the loop (the new session's first answer takes
                // seconds, or a running reply's whole length), for a paired device on a transport nothing on the path
                // can read, since the brief is the conversation's own text.
                if let ClientMessage::PreviewHandoff { session_id, request_id, .. }
                | ClientMessage::ConfirmHandoff { session_id, request_id, .. } = &parsed
                {
                    let (session_id, request_id) = (session_id.clone(), request_id.clone());
                    let allowed = device_id.is_some() && private_transport;
                    let permit = Arc::clone(&handoff_permits).try_acquire_owned().ok();
                    let (Some(permit), true) = (permit, allowed) else {
                        let detail = if allowed {
                            "Another summary is being carried over on this connection."
                        } else {
                            HANDOFF_NOT_ALLOWED
                        };
                        send(&mut sink, &ServerMessage::HandoffResult {
                            session_id,
                            request_id,
                            result: protocol::ws::HandoffResult::Refused { detail: detail.to_string() },
                        }).await?;
                        continue;
                    };
                    let daemon = daemon.clone();
                    let replies = replies_tx.clone();
                    let connection = connection.id;
                    tokio::spawn(async move {
                        let _permit = permit;
                        let result = match parsed {
                            ClientMessage::PreviewHandoff { session_id, agent, model, .. } =>
                                crate::handoff::preview(&daemon, connection, &session_id, agent, model).await,
                            ClientMessage::ConfirmHandoff { session_id, agent, model, token, brief, .. } =>
                                crate::handoff::confirm(&daemon, connection, &session_id, agent, model, token, brief).await,
                            _ => unreachable!(),
                        };
                        let _ = replies.send(ServerMessage::HandoffResult { session_id, request_id, result });
                    });
                    continue;
                }

                // Older apps read titles from the list and cannot decode a title push.
                if reads_titles && titles_pushed.is_none() && matches!(parsed, ClientMessage::Sessions) {
                    titles_pushed = Some(daemon.titles_tx.subscribe());
                }

                // Starting, the folder and project frames that choose where, and the
                // folders' answers to "trust this folder?": any paired device, on any
                // transport the listener admits, with the authority that saying and
                // answering already carry there.
                if matches!(
                    parsed,
                    ClientMessage::ListProjects
                        | ClientMessage::GetProjectGit { .. }
                        | ClientMessage::ListFolder { .. }
                        | ClientMessage::CreateFolder { .. }
                        | ClientMessage::StartSession { .. }
                        | ClientMessage::ListFolderTrust { .. }
                        | ClientMessage::SetFolderTrust { .. }
                        | ClientMessage::ForgetFolderTrust { .. }
                        | ClientMessage::UpdateAccountSettings { .. }
                        | ClientMessage::ContinueAccount { .. }
                        | ClientMessage::SubmitAccountLoginCode { .. }
                        | ClientMessage::CancelAccountLogin { .. }
                        | ClientMessage::ListAccounts { .. }
                        | ClientMessage::AddAccount { .. }
                        | ClientMessage::ActivateAccount { .. }
                        | ClientMessage::SignInAccount { .. }
                        | ClientMessage::RemoveAccount { .. }
                ) {
                    if device_id.is_none() {
                        if matches!(parsed, ClientMessage::AddAccount { .. } | ClientMessage::SignInAccount { .. }) {
                            crate::accounts::log_login_failure(crate::accounts::login_provider(&daemon.store, &parsed), "request", "unpaired");
                        }
                        send(&mut sink, &ServerMessage::Error {
                            code: "not_authorised".into(),
                            message: "only a paired device may start sessions".into(),
                        }).await?;
                        continue;
                    }
                    if accounts_pushed.is_none() && matches!(
                        parsed,
                        ClientMessage::ListAccounts { .. }
                            | ClientMessage::AddAccount { .. }
                            | ClientMessage::ActivateAccount { .. }
                            | ClientMessage::SignInAccount { .. }
                            | ClientMessage::RemoveAccount { .. }
                    ) {
                        accounts_pushed = Some(daemon.accounts_tx.subscribe());
                    }
                    match &parsed {
                        ClientMessage::CancelAccountLogin { request_id } => {
                            if login_input.as_ref().is_some_and(|i| &i.request == request_id) { login_input = None; }
                            continue;
                        }
                        ClientMessage::SubmitAccountLoginCode { .. } => {
                            if let ClientMessage::SubmitAccountLoginCode { request_id, code } = parsed {
                                if let Some(input) = login_input.as_mut().filter(|i| i.request == request_id) { input.submit(code); }
                            }
                            continue;
                        }
                        ClientMessage::AddAccount { request_id, in_app, .. } | ClientMessage::SignInAccount { request_id, in_app, .. } => {
                            if login_input.as_ref().is_some_and(|i| i.active() && &i.request == request_id) { continue; }
                            if !in_app || login_input.as_ref().is_some_and(|i| i.active()) {
                                crate::accounts::log_login_failure(crate::accounts::login_provider(&daemon.store, &parsed), "request", if *in_app { "busy" } else { "old-client" });
                                let reason = if !in_app { "Update CodeConnect to add accounts." } else { "A sign-in is already in progress on this computer." };
                                send(&mut sink, &crate::accounts::refused(request_id.clone(), reason.into())).await?;
                                continue;
                            }
                            let (input, flow) = crate::accounts::LoginInput::new(request_id.clone(), replies_tx.clone(), answered_on == AnsweredOn::Mac);
                            login_input = Some(input);
                            let daemon = daemon.clone();
                            let replies = replies_tx.clone();
                            // Cancel drops the input immediately. The next login on this connection
                            // starts after its predecessor has finished logging the staged slot out.
                            let previous = last_login.take();
                            last_login = Some(tokio::spawn(async move {
                                if let Some(previous) = previous { let _ = previous.await; }
                                daemon.timer.lock().unwrap().signing_in(true);
                                let result = crate::start_session::account_change(&daemon, parsed, Some(flow)).await;
                                daemon.timer.lock().unwrap().signing_in(false);
                                let _ = replies.send(result);
                            }));
                            continue;
                        }
                        _ => {}
                    }
                    let daemon = daemon.clone();
                    let replies = replies_tx.clone();
                    let connection = connection.id;
                    tokio::spawn(async move {
                        match parsed {
                            ClientMessage::ListProjects => {
                                crate::start_session::list_projects(&daemon, &replies).await
                            }
                            parsed => {
                                let _ = replies
                                    .send(crate::start_session::answer(&daemon, connection, parsed).await);
                            }
                        }
                    });
                    continue;
                }

                if let ClientMessage::Compose { session_id, request_id, text, payload_hash, attachments } = parsed {
                    // A first remote message can wait for a Codex installation.
                    let remote = daemon.remote_run(&session_id);
                    let (daemon, id) = (daemon.clone(), connection.id);
                    let answer = async move {
                        let result = daemon.compose(&session_id, &request_id, text, &payload_hash, id, &attachments).await;
                        ServerMessage::ComposeResult { session_id, request_id, result }
                    };
                    if remote {
                        let replies = replies_tx.clone();
                        tokio::spawn(async move { let _ = replies.send(answer.await); });
                    } else {
                        send(&mut sink, &answer.await).await?;
                    }
                    continue;
                }
                handle_message(
                    &daemon,
                    &mut sink,
                    &mut watermarks,
                    &mut backlog,
                    &mut history,
                    device_id.as_deref(),
                    answered_on,
                    connection.id,
                    parsed,
                )
                .await?;
            }

            // One step of a backlog replay, when one is in progress: the next
            // event, or the next page from the store.
            //
            // The future is *ready*, not pending, and that is a decision. A
            // `yield_now` here would be pending on its first poll and so give
            // every other arm strict priority, which starves the replay whenever
            // another arm is ready almost continuously. Both `biased` orders are
            // wrong for the same pair of reasons. `select!` picks uniformly at
            // random among the branches that are ready, so an always-ready branch
            // gets served about every other pass against any one competitor.
            //
            // Every await is in the body, never in the future above, so a step
            // that has begun always finishes. That is what keeps the store read
            // strictly ordered against everything the loop has already
            // processed, which is the whole of the argument that a live event
            // dropped in favour of a replay cannot be lost (see `Backlog`).
            _ = std::future::ready(()), if backlog.in_progress() => {
                backlog.step(&daemon, &mut sink, &mut watermarks, device_id.as_deref()).await?;
                // Hand the runtime back before the next pass. Most steps park on
                // a socket write or a store read and yield of their own accord,
                // but one that skips an event a live delivery already carried
                // parks on nothing — and a run of those would hold a
                // current-thread executor away from every other task on it,
                // which is the very starvation this arm exists to prevent.
                tokio::task::yield_now().await;
            }

            // One step of an earlier page: a store read, one event, or the end.
            // Ready rather than pending for the replay arm's reason, so a page
            // competes for each pass with live delivery and the replay instead
            // of holding them off for its whole length.
            _ = std::future::ready(()), if history.in_progress() => {
                history.step(&daemon, &mut sink).await?;
                tokio::task::yield_now().await;
            }

            broadcast = events.recv() => {
                match broadcast {
                    Ok(event) => {
                        if !authed { continue; }
                        let Some(watermark) = watermarks.get(&event.session_uid).copied() else {
                            continue;
                        };
                        match live_delivery(event.seq, watermark) {
                            Live::Deliver => {
                                let session_uid = event.session_uid.clone();
                                let seq = event.seq;
                                send(&mut sink, &ServerMessage::Event { event }).await?;
                                if let Some(device) = device_id.as_deref() {
                                    daemon.push_gate.note_delivered(device, &session_uid, seq);
                                }
                                watermarks.insert(session_uid, seq);
                            }
                            Live::AlreadySent => {}
                            // Announced only when no replay for that session is
                            // already pending, and the event itself is not sent
                            // either way: the store already has it (`Daemon::ingest`
                            // appends inside the publish gate and only then
                            // broadcasts) and the replay reads it from there.
                            //
                            // `gap_marker`'s own doc says what it means — the
                            // *daemon* published out of order, as opposed to a slow
                            // client — and while that session's backlog is still
                            // being paged out, a seq above the successor carries no
                            // information about publish order at all: it is the
                            // replay not having reached it yet. Emitting the marker
                            // there would assert something unknown, and would
                            // announce one hole twice when the marker behind it was
                            // a real gap.
                            //
                            // The cost is honest and worth stating: an ordinary
                            // `subscribe` also leaves a replay pending with no
                            // marker behind it, so this can suppress a *first*
                            // diagnostic and not only a duplicate. What it cannot do
                            // is hide the bug the marker exists to catch, because
                            // that shows up in the steady state — which is every
                            // moment no replay is pending.
                            Live::Gap => {
                                if !backlog.replaying(&event.session_uid) {
                                    crate::log_warn!(
                                        "ws: {} jumped from seq {watermark} to {}; resyncing from the log",
                                        event.session_uid, event.seq
                                    );
                                    send(&mut sink, &ServerMessage::Event {
                                        event: gap_marker(&event, watermark),
                                    }).await?;
                                    backlog.begin(event.session_uid.clone());
                                }
                            }
                        }
                    }
                    // The marker is unconditional here, unlike the gap's: falling
                    // off the broadcast ring is a fact about *this connection*
                    // that happened, whatever else is in flight, so there is
                    // nothing to infer and nothing to be wrong about.
                    //
                    // The loop stays inline while the paging it asks for does
                    // not, and what bounds it is that it is one indexed
                    // `get_session` and one marker frame per *subscribed*
                    // session — a handful, on a connection that follows the
                    // sessions a phone is looking at. The paging behind it is the
                    // unbounded part, and that is exactly what is handed off.
                    Err(broadcast::error::RecvError::Lagged(skipped)) => {
                        crate::log_warn!("ws: client lagged {skipped} events; resyncing from the log");
                        let sessions: Vec<String> = watermarks.keys().cloned().collect();
                        for session_uid in sessions {
                            let name = daemon
                                .db
                                .get_session(session_uid.clone())
                                .await
                                .ok()
                                .flatten()
                                .map(|row| row.session_id)
                                .unwrap_or_default();
                            send(&mut sink, &ServerMessage::Event {
                                event: resync_marker(&session_uid, &name, skipped),
                            }).await?;
                            backlog.begin(session_uid);
                        }
                    }
                    Err(broadcast::error::RecvError::Closed) => return Ok(()),
                }
            }

            // The push half of revocation. Without it, `codeconnect revoke` reached an
            // idle phone only at the next keepalive — up to 30 seconds during
            // which a device the operator had just cut off was still receiving
            // the live event log.
            withdrawn = revocations.recv() => {
                match withdrawn {
                    Ok(revoked_id) => {
                        if device_id.as_deref() == Some(revoked_id.as_str()) {
                            crate::log_info!("ws: closing {revoked_id}'s connection; it was just revoked");
                            // A best-effort courtesy, so the phone can say why it
                            // was disconnected.
                            let _ = send(&mut sink, &ServerMessage::Error {
                                code: "revoked".into(),
                                message: "this device has been revoked".into(),
                            }).await;
                            return Ok(());
                        }
                    }
                    // Lagged off a 64-slot ring means many revocations landed
                    // at once; re-checking the store is exact and costs one
                    // indexed lookup.
                    Err(broadcast::error::RecvError::Lagged(_)) => {
                        if authed && revoked(&daemon, device_id.as_deref()).await {
                            return Ok(());
                        }
                    }
                    // Unreachable while this task holds the `Arc<Daemon>` that
                    // owns the sender. Returning rather than ignoring is what
                    // keeps it unreachable *safely*: an ignored `Closed` would
                    // be ready on every poll and spin this select loop hot.
                    Err(broadcast::error::RecvError::Closed) => return Ok(()),
                }
            }

            pushed = async {
                match accounts_pushed.as_mut() {
                    Some(listing) => listing.recv().await,
                    None => std::future::pending().await,
                }
            } => {
                match pushed {
                    Ok(listing) => send(&mut sink, &listing).await?,
                    // Those missed are older than the ones still queued, which follow.
                    Err(broadcast::error::RecvError::Lagged(_)) => {}
                    Err(broadcast::error::RecvError::Closed) => return Ok(()),
                }
            }

            changed = async {
                match sign_in_seen.as_mut() {
                    Some(seen) => seen.changed().await,
                    None => std::future::pending().await,
                }
            }, if device_id.is_some() => {
                if changed.is_err() { return Ok(()); }
                let state = sign_in_seen.as_mut().and_then(|seen| seen.borrow_and_update().clone());
                if let Some(state) = state { send(&mut sink, &ServerMessage::SandboxSignIn(state)).await?; }
            }

            titled = async {
                match titles_pushed.as_mut() {
                    Some(titles) => titles.recv().await,
                    None => std::future::pending().await,
                }
            } => {
                match titled {
                    Ok(title) => send(&mut sink, &title).await?,
                    // A title missed is in the session list the app reads next.
                    Err(broadcast::error::RecvError::Lagged(_)) => {}
                    Err(broadcast::error::RecvError::Closed) => return Ok(()),
                }
            }

            Some(reply) = replies.recv() => {
                forget_removed(&reply, &mut watermarks, &mut backlog, &mut history);
                send(&mut sink, &reply).await?;
            }

            Some((attachment_id, opened)) = terminal_opened.recv() => {
                if terminal_opening.as_deref() != Some(attachment_id.as_str()) {
                    continue;
                }
                terminal_opening = None;
                match opened {
                    Ok(opened) => {
                        send(&mut sink, &ServerMessage::TerminalOpened {
                            attachment_id,
                            input_credit: protocol::ws::TERMINAL_INPUT_CREDIT,
                            max_chunk_bytes: protocol::ws::MAX_TERMINAL_CHUNK_BYTES,
                            max_outstanding_credit: protocol::ws::TERMINAL_MAX_OUTSTANDING_CREDIT,
                            folder: opened.folder,
                            replay_end: opened.replay_end,
                        }).await?;
                        terminal = Some(opened.attachment);
                    }
                    Err(reason) => send(&mut sink, &terminal_closed(&attachment_id, reason)).await?,
                }
            }

            // One step of the shell this connection views: one bounded chunk, a credit, or its close.
            () = async {
                match terminal.as_mut() {
                    Some(attachment) => attachment.ready().await,
                    None => std::future::pending().await,
                }
            } => {
                let Some(attachment) = terminal.as_mut() else { continue };
                match attachment.next() {
                    Some(crate::terminal::Step::Output { data, reset, offset }) => {
                        use base64::Engine as _;
                        send(&mut sink, &ServerMessage::TerminalOutput {
                            attachment_id: attachment.id.clone(),
                            data: base64::engine::general_purpose::STANDARD.encode(data),
                            reset,
                            offset,
                        }).await?;
                    }
                    Some(crate::terminal::Step::InputCredit(bytes)) => {
                        send(&mut sink, &ServerMessage::TerminalCredit {
                            attachment_id: attachment.id.clone(),
                            bytes,
                        }).await?;
                    }
                    Some(crate::terminal::Step::Closed(reason)) => {
                        let closed = terminal_closed(&attachment.id, reason);
                        terminal = None;
                        send(&mut sink, &closed).await?;
                    }
                    None => {}
                }
            }

            _ = peers_refresh.tick(), if device_id.is_some() && daemon.sandbox.get().is_none() => {
                let daemon = Arc::clone(&daemon);
                let peers_reader = peers_reader.clone();
                let viewer_node = viewer_node.clone();
                tokio::spawn(async move {
                    let tailnet = daemon.read_tailnet().await;
                    let _ = peers_reader.send(peers_frame(&daemon, tailnet.as_ref(), peer, viewer_node.as_deref()));
                });
            }

            Some(frame) = peers_read.recv() => {
                let json = serde_json::to_string(&frame)?;
                if peers_sent.as_deref() != Some(json.as_str()) {
                    send(&mut sink, &frame).await?;
                    peers_sent = Some(json);
                }
            }

            _ = keepalive.tick() => {
                if authed {
                    // An idle connection sends nothing, so the per-message check
                    // above would never fire on it. Revocation has to reach a
                    // phone that is merely listening, not only one that is
                    // asking for something.
                    if revoked(&daemon, device_id.as_deref()).await {
                        crate::log_warn!(
                            "ws: closing an idle connection for revoked device {:?}",
                            device_id.as_deref().unwrap_or("?")
                        );
                        return Ok(());
                    }
                    // Bounded like every other write: a peer that cannot even
                    // accept a ping in the deadline is gone, and saying so
                    // closes the connection instead of blocking here forever.
                    write_bounded(&mut sink, Message::Ping(Vec::new())).await.context("keepalive failed")?;
                }
            }

            () = &mut auth_deadline, if !authed => {
                crate::log_warn!("ws: client never authenticated; closing");
                return Ok(());
            }
        }
    }
}

/// What to do with a live event, given what this connection has already had.
#[derive(Debug, PartialEq, Eq)]
enum Live {
    Deliver,
    /// Below the watermark: a replay already carried it. Normal, and the only
    /// reason the watermark exists.
    AlreadySent,
    /// Above the successor: something is missing. Never skipped to.
    Gap,
}

/// Live delivery is *successor only*.
///
/// `seq > watermark` looks equivalent and is not. Accepting 2 when 1 has not
/// been sent advances the watermark past 1, and 1 is then discarded by that same
/// test when it arrives — silently, on this connection, for the rest of its
/// life. A client cannot detect a gap it was never told about, and an event log
/// whose replay can quietly omit a fact is not a source of truth.
fn live_delivery(seq: u64, watermark: u64) -> Live {
    let Some(next) = watermark.checked_add(1) else {
        return Live::AlreadySent;
    };
    match seq.cmp(&next) {
        std::cmp::Ordering::Equal => Live::Deliver,
        std::cmp::Ordering::Less => Live::AlreadySent,
        std::cmp::Ordering::Greater => Live::Gap,
    }
}

#[allow(clippy::too_many_arguments)]
async fn handle_message<S>(
    daemon: &Arc<Daemon>,
    sink: &mut S,
    watermarks: &mut HashMap<String, u64>,
    // Where a subscribe asks for its backlog, rather than paging it out here:
    // this function is called from the arm that reads client messages, and a
    // replay awaited on that stack is the whole connection standing still for
    // however long the log is (see `Backlog`).
    backlog: &mut Backlog,
    // Where a `history` request is queued, for the same reason.
    history: &mut History,
    // The authenticated device, when there is one. A client on the static
    // bootstrap token has no device row, so it has nowhere to register a push
    // token — see `RegisterPush`.
    device_id: Option<&str>,
    // What its answers are recorded as coming from.
    answered_on: AnsweredOn,
    // Whose uploads (`crate::uploads`) a message here may attach.
    connection: u64,
    message: ClientMessage,
) -> Result<()>
where
    S: SinkExt<Message> + Unpin,
    <S as futures_util::Sink<Message>>::Error: std::error::Error + Send + Sync + 'static,
{
    match message {
        // A second hello does not re-authenticate, and there is nothing else for
        // it to do.
        ClientMessage::Hello { .. } => {}
        // A shell's frames are this connection's stream, served in `handle_client` (`handle_terminal`).
        ClientMessage::TerminalOpen { .. }
        | ClientMessage::TerminalInput { .. }
        | ClientMessage::TerminalResize { .. }
        | ClientMessage::TerminalCredit { .. }
        | ClientMessage::TerminalDetach { .. } => {
            unreachable!("a terminal frame is served by handle_terminal")
        }
        ClientMessage::SandboxTimer(timer) => {
            let reply = if daemon.sandbox.get().is_some() && device_id.is_some() && timer.cpus > 0 {
                crate::sandbox::refresh(daemon, timer).await
            } else {
                ServerMessage::Error {
                    code: "not_authorised".into(),
                    message: "Only a sandbox has a timer.".into(),
                }
            };
            send(sink, &reply).await?;
        }
        ClientMessage::Ping => {
            send(sink, &ServerMessage::Pong).await?;
            // Each ping is the device reaching this computer. The apps send one every ten
            // seconds, so the Mac's list of devices reads a connected one as seen seconds
            // ago, not as "Connected". Spawned, so the answer above never waits for the
            // store.
            if let Some(device_id) = device_id {
                let daemon = Arc::clone(daemon);
                let device_id = device_id.to_string();
                tokio::spawn(async move {
                    let _ = daemon
                        .db
                        .touch_device(device_id, protocol::time::now_rfc3339())
                        .await;
                });
            }
        }
        // Answered off the loop by `handle_client`, which never passes them here.
        ClientMessage::GetDiff { .. }
        | ClientMessage::SandboxGithub { .. }
        | ClientMessage::GetRunGit { .. }
        | ClientMessage::GetGithubAccount { .. }
        | ClientMessage::GetConflicts { .. }
        | ClientMessage::GetConflict { .. }
        | ClientMessage::GitAction { .. }
        | ClientMessage::DeleteSession { .. }
        | ClientMessage::SettleNotSent { .. }
        | ClientMessage::ListProjects
        | ClientMessage::GetProjectGit { .. }
        | ClientMessage::ListFolder { .. }
        | ClientMessage::CreateFolder { .. }
        | ClientMessage::StartSession { .. }
        | ClientMessage::ListFolderTrust { .. }
        | ClientMessage::SetFolderTrust { .. }
        | ClientMessage::ForgetFolderTrust { .. }
        | ClientMessage::UpdateAccountSettings { .. }
        | ClientMessage::ContinueAccount { .. }
        | ClientMessage::ListAccounts { .. }
        | ClientMessage::AddAccount { .. }
        | ClientMessage::ActivateAccount { .. }
        | ClientMessage::SignInAccount { .. }
        | ClientMessage::RemoveAccount { .. }
        | ClientMessage::SubmitAccountLoginCode { .. }
        | ClientMessage::CancelAccountLogin { .. }
        | ClientMessage::PreviewHandoff { .. }
        | ClientMessage::ConfirmHandoff { .. }
        | ClientMessage::CancelHandoff { .. }
        | ClientMessage::ClaimMove { .. }
        | ClientMessage::WorkspaceMove(_)
        | ClientMessage::SandboxReach(_)
        | ClientMessage::SignInSandbox { .. }
        | ClientMessage::SandboxCredential { .. }
        | ClientMessage::WorkspaceControl { .. }
        | ClientMessage::Compose { .. }
        | ClientMessage::OpenToolStream { .. }
        | ClientMessage::RunMove { .. }
        | ClientMessage::GetMove { .. }
        | ClientMessage::CancelMove { .. }
        | ClientMessage::StageMove { .. }
        | ClientMessage::ActivateMove { .. }
        | ClientMessage::FreezeMove { .. }
        | ClientMessage::LoseMove { .. }
        | ClientMessage::FetchMove { .. }
        | ClientMessage::ReleaseMove { .. }
        | ClientMessage::ChildSandbox { .. }
        | ClientMessage::ChildFinished { .. }
        | ClientMessage::GetMachineStats => {}
        ClientMessage::RegisterPush {
            token,
            environment,
            relay_credential,
        } => {
            // Normalised on the way in, so the column only ever holds one of
            // two spellings and a later reader cannot be surprised by "prod".
            let environment = crate::apns_sender::ApnsEnvironment::parse(
                environment.as_deref().unwrap_or_default(),
            )
            .as_str()
            .to_string();
            let Some(device_id) = device_id else {
                // Refused, and said out loud. A push token belongs to a device
                // row so that revoking the device stops its notifications; the
                // static token has no row, so accepting this would create a
                // notification stream nothing could ever switch off.
                send(
                    sink,
                    &ServerMessage::Error {
                        code: "no_device".into(),
                        message: "push registration needs a paired device; \
                              this connection is on the bootstrap token"
                            .into(),
                    },
                )
                .await?;
                return Ok(());
            };
            // **The mode decides what a registration must carry**, and a
            // registration that cannot be acted on is refused rather than
            // stored: a row the daemon will never send to is a phone waiting
            // for a notification nobody is going to try to deliver.
            let (token, credential) =
                match validated_registration(daemon.push.mode(), &token, relay_credential.as_ref())
                {
                    Ok(accepted) => accepted,
                    Err(refusal) => {
                        crate::log_warn!("push: refusing registration from {device_id}: {refusal}");
                        send(
                            sink,
                            &ServerMessage::Error {
                                code: "push_registration_failed".into(),
                                message: refusal,
                            },
                        )
                        .await?;
                        return Ok(());
                    }
                };
            let registered = daemon
                .register_push(device_id, &token, &environment, credential.as_ref())
                .await;
            match registered {
                Ok(()) => crate::log_info!(
                    "push: device {device_id} registered for {environment} notifications"
                ),
                Err(err) => {
                    crate::log_error!("push: could not register {device_id}: {err:#}");
                    send(
                        sink,
                        &ServerMessage::Error {
                            code: "push_registration_failed".into(),
                            message: format!("could not store the push token: {err}"),
                        },
                    )
                    .await?;
                }
            }
        }
        // A failed read is reported as a failure. `unwrap_or_default` turned a
        // database error into an empty fleet — a phone showing "no sessions"
        // when the truth is "we could not look" is the daemon claiming
        // something it does not know.
        ClientMessage::Sessions => match daemon.sessions_frame().await {
            // A frame past the limit is answered as any reply is ([`oversized_placeholder`]), which for this one
            // depends on its size alone.
            Ok(text) => {
                send_text(
                    sink,
                    &ServerMessage::Sessions {
                        sessions: Vec::new(),
                    },
                    text,
                )
                .await?
            }
            Err(err) => {
                crate::log_error!("could not list sessions: {err:#}");
                send(
                    sink,
                    &ServerMessage::Error {
                        code: "sessions_unavailable".into(),
                        message: format!("could not read the session list: {err}"),
                    },
                )
                .await?;
            }
        },
        // Watermarks are keyed by `session_uid`, so a client that subscribed to
        // `cc-1` is following *that run* and does not silently start receiving a
        // later session's events when the name is reused.
        ClientMessage::Subscribe {
            session_id,
            after_seq,
        } => match daemon.resolve(&session_id).await {
            Ok(row) => {
                watermarks.insert(row.session_uid.clone(), after_seq);
                backlog.begin(row.session_uid);
            }
            Err(err) => {
                send(
                    sink,
                    &ServerMessage::Error {
                        code: "unknown_session".into(),
                        message: format!("{err}"),
                    },
                )
                .await?;
            }
        },
        ClientMessage::History {
            session_id,
            before_seq,
            limit,
            request_id,
            skip_cut,
        } => {
            let session_uid = daemon
                .resolve(&session_id)
                .await
                .map(|row| row.session_uid)
                .map_err(|err| format!("{err}"));
            history.ask(HistoryRequest::new(
                session_id,
                session_uid,
                before_seq,
                limit.min(protocol::ws::MAX_HISTORY_PAGE),
                request_id,
                skip_cut,
            ));
        }
        ClientMessage::StopRun {
            session_id,
            request_id,
        } => {
            let result = daemon.stop_run(&session_id).await;
            // The person's End of a session ends the sessions it started with it, unless its own End was refused.
            if !matches!(result, protocol::ws::StopRunResult::Refused { .. }) {
                daemon.stop_started(&session_id).await;
            }
            send(
                sink,
                &ServerMessage::StopRunResult {
                    session_id,
                    request_id,
                    result,
                },
            )
            .await?;
        }
        ClientMessage::SetModel {
            session_id,
            request_id,
            model,
            effort,
        } => {
            let result = daemon
                .set_setting(
                    &session_id,
                    crate::claude_host::Setting::Model { model, effort },
                )
                .await;
            send(
                sink,
                &ServerMessage::SettingResult {
                    session_id,
                    request_id,
                    result,
                },
            )
            .await?;
        }
        ClientMessage::SetMode {
            session_id,
            request_id,
            mode,
            confirmed,
        } => {
            let result = daemon
                .set_setting(
                    &session_id,
                    crate::claude_host::Setting::Mode { mode, confirmed },
                )
                .await;
            send(
                sink,
                &ServerMessage::SettingResult {
                    session_id,
                    request_id,
                    result,
                },
            )
            .await?;
        }
        ClientMessage::TestPush { request_id } => {
            // Every branch answers the request it was asked — same contract as
            // `delete_session`: a phone holding a spinner can only be released
            // by a result carrying its own correlation id.
            // **Configured, not reachable.** A relay that is down at this
            // instant is still the delivery path this daemon has, and answering
            // `push_unconfigured` would tell the phone to stop offering the
            // button that is the only way to find out when it comes back. The
            // send below reports the real failure.
            let result = if !daemon.push.mode().is_configured() {
                protocol::ws::TestPushResult::PushUnconfigured
            } else if let Some(device) = device_id {
                match daemon.test_push_gate(device).await {
                    Some(retry_after_secs) => {
                        protocol::ws::TestPushResult::RateLimited { retry_after_secs }
                    }
                    None => match daemon.push.send_test(device).await {
                        Ok(crate::apns::TestDelivery::Accepted { apns_id }) => {
                            protocol::ws::TestPushResult::Accepted { apns_id }
                        }
                        Ok(crate::apns::TestDelivery::Unconfigured) => {
                            protocol::ws::TestPushResult::PushUnconfigured
                        }
                        Ok(crate::apns::TestDelivery::NoToken) => {
                            protocol::ws::TestPushResult::NoRegisteredToken
                        }
                        // **Not a dead token.** The registration is intact and
                        // the repair is a fresh bearer, so the phone must not
                        // be told to go and ask Apple for another token.
                        Ok(crate::apns::TestDelivery::CredentialInvalid) => {
                            protocol::ws::TestPushResult::CredentialInvalid
                        }
                        // The relay's own budget, reported with the wait it
                        // named — distinct from the daemon's 30-second floor
                        // above, which is this Mac refusing its own user.
                        Ok(crate::apns::TestDelivery::RateLimited { retry_after_secs }) => {
                            protocol::ws::TestPushResult::RateLimited { retry_after_secs }
                        }
                        Ok(crate::apns::TestDelivery::Failed(reason)) => {
                            protocol::ws::TestPushResult::Failed { reason }
                        }
                        // The sender dropped its half without answering — a bug
                        // worth a log line, reported as a failure rather than a
                        // hang.
                        Err(_) => protocol::ws::TestPushResult::Failed {
                            reason: "the push sender did not report an outcome".into(),
                        },
                    },
                }
            } else {
                // The static bootstrap token has no device row: nothing to
                // send to, and by design nothing it may exercise.
                protocol::ws::TestPushResult::NotPairedDevice
            };
            send(sink, &ServerMessage::TestPushResult { request_id, result }).await?;
        }
        ClientMessage::Unsubscribe { session_id } => {
            // Resolution can fail here — the run may have been forgotten — and
            // an unsubscribe that cannot name anything has nothing to undo, so
            // the id is also removed verbatim in case it was already a uid.
            if let Ok(row) = daemon.resolve(&session_id).await {
                watermarks.remove(&row.session_uid);
            }
            watermarks.remove(&session_id);
        }
        ClientMessage::Answer {
            request_id,
            payload_hash,
            decision,
            session_id,
        } => {
            let result = daemon
                .answer(
                    &request_id,
                    &payload_hash,
                    decision,
                    session_id.as_deref(),
                    answered_on,
                )
                .await;
            send(sink, &ServerMessage::AnswerResult { request_id, result }).await?;
        }
        ClientMessage::SendText {
            session_id,
            text,
            request_id,
            payload_hash,
            submit,
            attachments,
        } => {
            let result = daemon
                .send_text(
                    &session_id,
                    text,
                    request_id.as_deref(),
                    payload_hash.as_deref(),
                    submit,
                    connection,
                    &attachments,
                )
                .await;
            send(sink, &ServerMessage::SendTextResult { session_id, result }).await?;
        }
        ClientMessage::GetCommandCatalog { session_id } => {
            let result = daemon.command_catalog(&session_id).await;
            send(sink, &ServerMessage::CommandCatalog { session_id, result }).await?;
        }

        // Stop the turn a Codex session, or a Claude run CodeConnect started, is
        // running. Every refusal is a typed `Rejected` naming the reason, so a
        // mutation result is never a silence, and any other Claude session is
        // refused by the agent branch inside rather than
        // by this arm — the daemon is the one place that knows which agent a run
        // is hosting.
        ClientMessage::Interrupt {
            session_id,
            request_id,
            turn_id,
            payload_hash,
        } => {
            let result = daemon
                .interrupt(&session_id, &request_id, &turn_id, &payload_hash)
                .await;
            send(
                sink,
                &ServerMessage::InterruptResult {
                    session_id,
                    request_id,
                    result,
                },
            )
            .await?;
        }
        ClientMessage::PutFile {
            session_id,
            upload_id,
            name,
            size,
            offset,
            data,
        } => {
            // A file for a run names its session; one for a start names none, and is held
            // pending, this connection's alone, until a start takes it.
            let session_uid = match (device_id, session_id) {
                (None, _) => Err("only a paired device may send files".to_string()),
                (Some(_), None) => Ok(crate::uploads::PENDING.to_string()),
                (Some(_), Some(session_id)) => daemon
                    .resolve(&session_id)
                    .await
                    .map(|row| row.session_uid)
                    .map_err(|err| format!("{err}")),
            };
            let result = match session_uid {
                Ok(session_uid) => put_file(
                    daemon,
                    connection,
                    &session_uid,
                    &upload_id,
                    &name,
                    size,
                    offset,
                    &data,
                ),
                Err(reason) => protocol::ws::PutFileResult::Refused { reason },
            };
            send(sink, &ServerMessage::PutFileResult { upload_id, result }).await?;
        }
        ClientMessage::PreviewRewind {
            session_id,
            request_id,
            prompt_seq,
            expected_epoch,
        } => {
            let reply = if device_id.is_none() {
                refused_rewind(session_id, request_id, REWIND_UNPAIRED)
            } else {
                let result = daemon
                    .preview_rewind(&session_id, prompt_seq, expected_epoch)
                    .await;
                ServerMessage::RewindResult {
                    session_id,
                    request_id,
                    result,
                }
            };
            send(sink, &reply).await?;
        }
        ClientMessage::Rewind {
            session_id,
            request_id,
            prompt_seq,
            expected_epoch,
            edited_prompt,
            restore_files,
        } => {
            let reply = if device_id.is_none() {
                refused_rewind(session_id, request_id, REWIND_UNPAIRED)
            } else {
                let result = daemon
                    .execute_rewind(
                        &session_id,
                        &request_id,
                        prompt_seq,
                        expected_epoch,
                        edited_prompt,
                        restore_files,
                    )
                    .await;
                ServerMessage::RewindResult {
                    session_id,
                    request_id,
                    result,
                }
            };
            send(sink, &reply).await?;
        }
    }
    Ok(())
}

/// Why a summary asked for by a device that is not paired, or over a transport the path can read, is refused.
const HANDOFF_NOT_ALLOWED: &str =
    "Only a paired device on a private connection may continue a conversation with another agent.";

/// Why a rewind from a device that is not paired is refused.
const REWIND_UNPAIRED: &str = "only a paired device may rewind a session";

/// A rewind's refusal, `reason` said as is.
fn refused_rewind(session_id: String, request_id: String, reason: &str) -> ServerMessage {
    ServerMessage::RewindResult {
        session_id,
        request_id,
        result: protocol::rewind::RewindResult::Refused {
            reason: reason.to_string(),
        },
    }
}

/// One `put_file` chunk, from a paired device only, as every frame that changes this computer's
/// files is: written, or refused with its reason.
#[allow(clippy::too_many_arguments)]
fn put_file(
    daemon: &Daemon,
    connection: u64,
    session_uid: &str,
    upload_id: &str,
    name: &str,
    size: u64,
    offset: u64,
    data: &str,
) -> protocol::ws::PutFileResult {
    use base64::Engine as _;
    use protocol::ws::PutFileResult;
    let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(data) else {
        return PutFileResult::Refused {
            reason: "a chunk's data is base64".into(),
        };
    };
    match daemon.uploads.put(
        &crate::uploads::root(),
        connection,
        session_uid,
        upload_id,
        name,
        size,
        offset,
        &bytes,
    ) {
        Ok(received) => PutFileResult::Received { received },
        Err(reason) => PutFileResult::Refused { reason },
    }
}

/// A connection's hold on the uploads sent on it ([`crate::uploads`]): those no message
/// attached are removed when it is dropped, at the connection's end.
struct UploadOwner {
    id: u64,
    daemon: Arc<Daemon>,
}

impl UploadOwner {
    fn new(daemon: &Arc<Daemon>) -> UploadOwner {
        // From 1: 0 is no connection, which attaches nothing.
        static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
        UploadOwner {
            id: NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed),
            daemon: Arc::clone(daemon),
        }
    }
}

impl Drop for UploadOwner {
    fn drop(&mut self) {
        self.daemon
            .uploads
            .close_connection(&crate::uploads::root(), self.id);
    }
}

/// Keep a diff inside one WebSocket frame *after* JSON escaping.
///
/// The 512KB cap (`protocol::ws::MAX_DIFF_BYTES`) is on the diff text. JSON
/// escaping can nearly double that — a diff is mostly newlines, and every `\n`
/// becomes two bytes — so a capped diff can still encode past the 1MB frame
/// limit. `URLSessionWebSocketTask` defaults to a 1MB maximum message and
/// *fails the connection* rather than the message, which would turn a large
/// diff into a disconnect loop. Shrinking further and keeping `truncated: true`
/// is the honest trade:
/// the phone already knows not to trust an incomplete diff.
/// `reserved` is what the message's `files` take once encoded.
fn fit_diff_in_a_frame(unified: String, truncated: bool, reserved: usize) -> (String, bool) {
    // Headroom for the rest of the message (session id, timestamp, note, keys).
    let ceiling = MAX_CLIENT_MESSAGE_BYTES
        .saturating_sub(4096)
        .saturating_sub(reserved);
    if encoded_len(&unified) <= ceiling {
        return (unified, truncated);
    }

    // Halve until it fits. At most a handful of rounds from any real diff, and
    // each round is a byte-count, not a re-encode of the whole message.
    let mut text = unified;
    while encoded_len(&text) > ceiling && !text.is_empty() {
        let mut end = text.len() / 2;
        while end > 0 && !text.is_char_boundary(end) {
            end -= 1;
        }
        text.truncate(end);
    }
    text.push_str("\nDiff truncated by CodeConnect to fit one message\n");
    (text, true)
}

/// The most a diff's `files` take of its frame once encoded; the rest is the diff's.
const FILES_FRAME_BUDGET: usize = 256 * 1024;

/// Keep a diff's `files` inside [`FILES_FRAME_BUDGET`] once encoded: the longest run of
/// files from the start that fits, saying so when any are left out. A thousand deep paths
/// would otherwise crowd the diff out of its frame.
fn fit_files_in_a_frame(
    files: Option<Vec<protocol::ws::DiffFile>>,
    truncated: bool,
) -> (Option<Vec<protocol::ws::DiffFile>>, bool) {
    let Some(mut files) = files else {
        return (None, truncated);
    };
    // `[` and `]`, then each file and the comma before every one but the first.
    let mut used = 2;
    let fits = files
        .iter()
        .take_while(|file| {
            used += encoded_len(file) + usize::from(used > 2);
            used <= FILES_FRAME_BUDGET
        })
        .count();
    let cut = truncated || fits < files.len();
    files.truncate(fits);
    (Some(files), cut)
}

fn encoded_len<T: serde::Serialize + ?Sized>(value: &T) -> usize {
    serde_json::to_string(value)
        .map(|text| text.len())
        .unwrap_or(0)
}

/// Build the ack, attaching the new credentials when this hello was a pairing.
///
/// **Fallible on purpose.** The one read it makes — the device's authoritative
/// push environment — is a fact the phone persists over its own cached copy, so
/// there is no safe way to guess it: a read that fails cannot be reported as
/// `None`, because `None` is the positive claim "no token is registered" and a
/// phone that believed it would discard a live registration. When the read
/// cannot be substantiated the whole ack fails and the caller closes the
/// connection honestly; the phone reconnects, and a transient database fault is
/// gone by the retry. A freshly paired device is the one case that never reads:
/// its row was just created with no token, so `None` there is the truth and not
/// a collapsed error.
async fn hello_ack(
    daemon: &Arc<Daemon>,
    outcome: AuthOutcome,
    tls_active: bool,
    private_transport: bool,
) -> Result<ServerMessage> {
    let (device_token, device_id, device_name) = match outcome {
        AuthOutcome::Paired {
            device_id,
            device_name,
            token,
        } => (Some(token), Some(device_id), Some(device_name)),
        // An already-paired device is told what it is known as, so a rename on
        // the Mac shows up on the phone without a re-pair.
        AuthOutcome::Device(device) => (
            None,
            Some(device.device_id.clone()),
            Some(device.name.clone()),
        ),
        _ => (None, None, None),
    };
    // **What the daemon holds, not what the phone last said.** A relay binding
    // is the authority for a token's APNs environment and corrects the daemon
    // on an accepted send; a phone that went on resending the value it first
    // cached would undo that correction on every handshake. Absent when this
    // device has no token registered, and absent for a connection with no
    // device row at all — there is nothing to report about nobody.
    let push_environment = match (device_id.as_deref(), device_token.is_some()) {
        // A freshly paired device: its row was created moments ago with no
        // token, so absence is the truth and no read is needed. Reading here
        // would also mean a database fault could sink a handshake that has
        // already minted a token the phone has not yet received.
        (Some(_), true) => None,
        // A reconnecting device: absence is a claim about its row that must be
        // read, never guessed. A failed read fails the ack — see the note on
        // this function — rather than fabricating "no token".
        (Some(device), false) => daemon
            .db
            .push_environment_for(device.to_string())
            .await
            .with_context(|| {
                format!("reading the push environment for {device} to build hello_ack")
            })?,
        // The static bootstrap connection has no device row to report on.
        (None, _) => None,
    };
    let sandbox = match daemon.sandbox.get() {
        Some(sandbox) => Some(crate::sandbox::readiness(daemon, &sandbox.session_uid).await),
        None => None,
    };
    Ok(ServerMessage::HelloAck {
        protocol_version: protocol::PROTOCOL_VERSION,
        protocol_minor: protocol::PROTOCOL_MINOR,
        server_time: protocol::time::now_rfc3339(),
        capabilities: capabilities(daemon, tls_active, private_transport, device_id.is_some()),
        device_token,
        device_id,
        device_name,
        push_environment,
        machine_name: crate::machine::computer_name(),
        machine_os: Some(std::env::consts::OS.to_string()),
        machine_id: daemon.machine_id.get().cloned(),
        machine_home: Some(protocol::home_dir())
            .filter(|home| home.is_absolute() && home.parent().is_some())
            .map(|home| home.display().to_string()),
        sandbox,
    })
}

/// Has this connection's device been revoked since it said hello?
///
/// `None` is the static token, which has no revocation record — deleting
/// `~/.codeconnect/token` is how that one is retired, and existing connections
/// are expected to survive it.
///
/// **A failed lookup is treated as revoked.** It used to be treated as active,
/// on the reasoning that dropping every live connection over a SQLite hiccup
/// turns a transient error into a fleet-wide outage. That gets the direction of
/// failure exactly backwards: this check is an authorisation decision, and an
/// authorisation decision that cannot be made must not be resolved in the
/// caller's favour. The cost of being wrong is asymmetric — a false close costs
/// a reconnect, a false open leaves a revoked phone reading the event log and
/// answering approvals — and the reconnect itself has to authenticate against
/// the same database, so a genuinely broken store denies access either way
/// rather than quietly grandfathering whoever was already inside.
/// The `peers` frame for one reading of this computer's tailnet, told to the
/// connection from `viewer`, whose own Tailscale device is `viewer_node` when known.
fn peers_frame(
    daemon: &Daemon,
    tailnet: Option<&protocol::tailnet::Tailnet>,
    viewer: IpAddr,
    viewer_node: Option<&str>,
) -> ServerMessage {
    protocol::tailnet::peers_frame(
        tailnet,
        daemon.config.tailscale_bin().is_some(),
        daemon.config.ws_port,
        viewer,
        viewer_node,
    )
}

async fn revoked(daemon: &Arc<Daemon>, device_id: Option<&str>) -> bool {
    let Some(device_id) = device_id else {
        return false;
    };
    match daemon.db.device_is_active(device_id.to_string()).await {
        Ok(active) => !active,
        Err(err) => {
            crate::log_error!(
                "could not check revocation for {device_id} ({err:#}); closing the connection \
                 rather than assuming it is still authorised"
            );
            true
        }
    }
}

/// The run `session_uid` removed, and the answer. **By uid, never by name**: `resolve` accepts a name and maps it to
/// the newest run under it, which is right for subscribing and wrong for deleting.
async fn remove(daemon: &Arc<Daemon>, session_uid: String) -> ServerMessage {
    let result = match daemon.remove_session(&session_uid).await {
        Ok(outcome) => outcome,
        // Answered as a delete result, not as a bare `error` frame. An `error` names no session, so a phone waiting on
        // this one cannot tell the failure is its own and sits on a spinner until its timeout.
        Err(err) => {
            crate::log_error!("delete_session {session_uid}: {err:#}");
            protocol::ws::DeleteSessionResult::Failed {
                message: "the daemon could not remove that session".into(),
            }
        }
    };
    ServerMessage::DeleteSessionResult {
        session_uid,
        result,
    }
}

/// What this connection keeps of a run, dropped when `reply` says it is gone. **Only then**: the watermark feeds this
/// socket's replay, and dropping it for a session the daemon refused to delete stops that session's events reaching a
/// phone that still believes it is subscribed, silent until the next reconnect.
fn forget_removed(
    reply: &ServerMessage,
    watermarks: &mut HashMap<String, u64>,
    backlog: &mut Backlog,
    history: &mut History,
) {
    let ServerMessage::DeleteSessionResult {
        session_uid,
        result:
            protocol::ws::DeleteSessionResult::Deleted { .. }
            | protocol::ws::DeleteSessionResult::NotFound,
    } = reply
    else {
        return;
    };
    watermarks.remove(session_uid);
    // And any replay still queued for it. `Backlog::step` refuses to page to a missing watermark anyway, so this is the
    // eager half: without it a delete followed by a fresh subscribe before the next step would hand the new
    // subscription a page read against the old one.
    backlog.drop_session(session_uid);
    // And any page of it still being sent, which ends with the reason.
    history.drop_session(session_uid);
}

/// The session a message is for, when it names one.
fn named_session(message: &ClientMessage) -> Option<&str> {
    match message {
        ClientMessage::Subscribe { session_id, .. }
        | ClientMessage::Unsubscribe { session_id, .. }
        | ClientMessage::History { session_id, .. }
        | ClientMessage::StopRun { session_id, .. }
        | ClientMessage::SetModel { session_id, .. }
        | ClientMessage::SetMode { session_id, .. }
        | ClientMessage::SendText { session_id, .. }
        | ClientMessage::GetDiff { session_id, .. }
        | ClientMessage::SandboxGithub {
            session_uid: session_id,
            ..
        }
        | ClientMessage::GetRunGit { session_id, .. }
        | ClientMessage::SettleNotSent { session_id, .. }
        | ClientMessage::GetConflicts { session_id, .. }
        | ClientMessage::GetConflict { session_id, .. }
        | ClientMessage::GetCommandCatalog { session_id, .. }
        | ClientMessage::Interrupt { session_id, .. }
        | ClientMessage::Compose { session_id, .. }
        | ClientMessage::TerminalOpen { session_id, .. }
        | ClientMessage::Rewind { session_id, .. }
        | ClientMessage::PreviewRewind { session_id, .. }
        | ClientMessage::PreviewHandoff { session_id, .. }
        | ClientMessage::ConfirmHandoff { session_id, .. } => Some(session_id),
        ClientMessage::DeleteSession { session_uid, .. }
        | ClientMessage::GitAction { session_uid, .. }
        | ClientMessage::ContinueAccount { session_uid, .. } => Some(session_uid),
        ClientMessage::Answer { session_id, .. } | ClientMessage::PutFile { session_id, .. } => {
            session_id.as_deref()
        }
        _ => None,
    }
}

/// Whether this message changes the local session. SandboxGithub operates on a separate
/// ref at home, under the move gate, and checks the epoch before reading the sandbox.
fn changes(message: &ClientMessage) -> bool {
    !matches!(
        message,
        ClientMessage::Subscribe { .. }
            | ClientMessage::Unsubscribe { .. }
            | ClientMessage::History { .. }
            | ClientMessage::GetDiff { .. }
            | ClientMessage::SandboxGithub { .. }
            | ClientMessage::GetRunGit { .. }
            | ClientMessage::GetConflicts { .. }
            | ClientMessage::GetConflict { .. }
            | ClientMessage::GetCommandCatalog { .. }
            | ClientMessage::PreviewRewind { .. }
            | ClientMessage::PreviewHandoff { .. }
    )
}

/// Whether a message is a move's ([`crate::moves`]).
fn is_move(message: &ClientMessage) -> bool {
    matches!(
        message,
        ClientMessage::ClaimMove { .. }
            | ClientMessage::WorkspaceMove(_)
            | ClientMessage::SandboxReach(_)
            | ClientMessage::SignInSandbox { .. }
            | ClientMessage::SandboxCredential { .. }
            | ClientMessage::WorkspaceControl { .. }
            | ClientMessage::RunMove { .. }
            | ClientMessage::GetMove { .. }
            | ClientMessage::CancelMove { .. }
            | ClientMessage::StageMove { .. }
            | ClientMessage::ActivateMove { .. }
            | ClientMessage::FreezeMove { .. }
            | ClientMessage::LoseMove { .. }
            | ClientMessage::FetchMove { .. }
            | ClientMessage::ReleaseMove { .. }
            | ClientMessage::ChildSandbox { .. }
            | ClientMessage::ChildFinished { .. }
    )
}

/// How a connection authenticated, for the log. Never includes a credential.
fn describe(outcome: &AuthOutcome) -> String {
    match outcome {
        AuthOutcome::Static => "the static token".to_string(),
        AuthOutcome::Device(device) => format!("device {} ({})", device.device_id, device.name),
        AuthOutcome::Paired {
            device_id,
            device_name,
            ..
        } => {
            format!("newly paired device {device_id} ({device_name})")
        }
        AuthOutcome::Rejected(reason) => format!("rejected: {reason}"),
        AuthOutcome::Revoked => "a revoked device's token".to_string(),
    }
}

/// A backlog replay the connection is part-way through.
///
/// Replay used to run to completion inside the arm that asked for it, and the
/// loop polled nothing else while it did. So the paging is a state the loop
/// steps through instead: one unit of work per pass,
/// competing for each pass with every other arm rather than shutting them all
/// out, and no bound at all on how long a replay may take, because a replay no
/// longer holds anything up.
///
/// **Nothing is lost by stepping, and that is the load-bearing part.**
///
/// - Live delivery is unchanged: [`live_delivery`] still delivers only
///   `seq == watermark + 1`, so a live event arriving during a replay is
///   delivered only when it is exactly the next one — which is in order — and the
///   replay then skips it from its page because the watermark has moved past it.
/// - An event dropped in favour of a replay cannot be lost. `Daemon::ingest`
///   appends to the store and only then broadcasts, both inside the session's
///   publish gate. A replay ends only on a page read that came back empty, and
///   every page read is issued from the arm *body* — that is, strictly after
///   every broadcast the loop has already handled. So the read that ends a replay
///   is issued after any event that replay dropped, and sees it.
/// - **This is why the page read must not be the arm's future.** As the future it
///   would be cancellable: a broadcast could be handled, and its event dropped,
///   while a read issued *before* the drop was still in flight — and if that read
///   came back empty the replay would end having never looked again.
///
/// What changes for the client is that the connection now reads the next client
/// message while a replay is pending, where it used to finish the backlog first.
/// Event frames keep their order against each other; a reply to a message sent
/// behind a `subscribe` can now arrive between two replayed events.
#[derive(Default)]
struct Backlog {
    /// Sessions still to be paged out, the one being paged now at the front.
    /// A session already queued is never queued twice: a replay reads from the
    /// watermark, so the one already asked for carries everything a second
    /// would have.
    sessions: std::collections::VecDeque<String>,
    /// Events read from the store for the front session and not yet sent.
    page: std::collections::VecDeque<Event>,
}

impl Backlog {
    /// Ask for `session_uid` to be paged out.
    ///
    /// Re-asking for the session already at the front **discards the buffered
    /// page**, because that page was read from the watermark this connection had
    /// at the time and the caller has just moved it. A client that subscribed
    /// from seq 900 and then re-subscribed from seq 100 would otherwise be
    /// handed a page holding only events above 900 — every one of which passes
    /// the watermark test — and 101..900 would be skipped in silence. Dropping
    /// the page costs one store read and cannot skip anything, because the next
    /// read is issued from the watermark now in force.
    ///
    /// A session queued behind the front has no page of its own yet, so there is
    /// nothing there to be stale.
    fn begin(&mut self, session_uid: String) {
        if self.sessions.front() == Some(&session_uid) {
            self.page.clear();
        } else if !self.replaying(&session_uid) {
            self.sessions.push_back(session_uid);
        }
    }

    /// Whether this session's backlog is queued or being paged out now.
    fn replaying(&self, session_uid: &str) -> bool {
        self.sessions.iter().any(|queued| queued == session_uid)
    }

    /// Whether there is any paging left to do — the condition on the arm that
    /// does it, so a connection with no backlog polls nothing extra.
    fn in_progress(&self) -> bool {
        !self.sessions.is_empty()
    }

    /// Abandon this session's replay, for a caller that has just taken the
    /// subscription away.
    ///
    /// The step below refuses to replay to a missing watermark anyway, so this is
    /// the eager half rather than the safe one. It is still needed: a delete
    /// followed by a fresh subscribe before the next step would leave the new
    /// subscription holding a page read against the old one.
    fn drop_session(&mut self, session_uid: &str) {
        if self
            .sessions
            .front()
            .is_some_and(|front| front == session_uid)
        {
            self.page.clear();
        }
        self.sessions.retain(|queued| queued != session_uid);
    }

    /// Do exactly one unit of work: send one event, or read one page, or finish
    /// one session. Never more, because everything else this connection owes is
    /// waiting on the pass that follows.
    async fn step<S>(
        &mut self,
        daemon: &Arc<Daemon>,
        sink: &mut S,
        watermarks: &mut HashMap<String, u64>,
        // The authenticated device, when there is one, so each successful send
        // can be recorded against it — the push gate's seen-filter is only as
        // true as this bookkeeping.
        device_id: Option<&str>,
    ) -> Result<()>
    where
        S: SinkExt<Message> + Unpin,
        <S as futures_util::Sink<Message>>::Error: std::error::Error + Send + Sync + 'static,
    {
        let Some(session_uid) = self.sessions.front().cloned() else {
            return Ok(());
        };
        let Some(watermark) = watermarks.get(&session_uid).copied() else {
            // No watermark is no subscription: `delete_session` removes it, and
            // replaying to a subscription that no longer exists is what the old
            // inline `unwrap_or(0)` did here — which restarted that session from
            // seq 0 and sent the phone the whole log it had just unsubscribed
            // from.
            self.page.clear();
            self.sessions.pop_front();
            return Ok(());
        };
        if let Some(event) = self.page.pop_front() {
            // `seq > watermark`, exactly as the inline replay behaved, and
            // deliberately not the `seq == watermark + 1` the live path uses. A
            // hole in the *store* would leave such a page's head permanently
            // unsendable: the watermark would never move, the same page would be
            // re-read for ever, and the connection would livelock. A store gap is
            // passed through instead, visible to the client in the seq it
            // carries, exactly as before.
            if event.seq > watermark {
                let seq = event.seq;
                send(sink, &ServerMessage::Event { event }).await?;
                watermarks.insert(session_uid.clone(), seq);
                // After the successful send, never before: "written to the
                // socket" is the only delivery this side can attest.
                if let Some(device) = device_id {
                    daemon.push_gate.note_delivered(device, &session_uid, seq);
                }
            }
            // Anything at or below the watermark the live arm has already sent,
            // which is the whole of why a live event during a replay is not a
            // duplicate.
            return Ok(());
        }
        // The page is spent. Read the next one from the watermark now in force,
        // so events the live arm delivered meanwhile are not re-read.
        let (page, trailing_watermark) = daemon
            .db
            .events_after_visible_with_watermark(session_uid.clone(), watermark, REPLAY_PAGE)
            .await?;
        if page.is_empty() {
            if trailing_watermark > watermark {
                watermarks.insert(session_uid.clone(), trailing_watermark);
            }
            self.sessions.pop_front();
        } else {
            self.page = page.into();
        }
        Ok(())
    }
}

/// Why a page ended early because its run is gone.
const SESSION_REMOVED: &str = "the session was removed while this page was being sent";

/// The earlier pages a connection owes, served one unit of work per pass.
///
/// Stepped for [`Backlog`]'s reason — a page is up to [`protocol::ws::MAX_HISTORY_PAGE`]
/// frames, and sending them inside the arm that asked would stop live delivery
/// and the replay for all of them — and kept apart from it because
/// a page is not a delivery in order: it moves no watermark, and it never tells
/// the push gate a device has seen anything, since events below a phone's window
/// say nothing about whether it has seen the newest ones.
///
/// **A second request for a run whose page is still being sent is queued behind
/// it**, not merged and not refused: requests are served in arrival order, and
/// each gets its own events and its own end. A phone sends one at a time, so this
/// is the simplest rule that still answers every request it could send.
#[derive(Default)]
struct History {
    /// Requests in arrival order, the one being served at the front.
    requests: VecDeque<HistoryRequest>,
}

/// One `history` request and how far it has got.
struct HistoryRequest {
    /// As the client sent it, so the end names the run the way it asked.
    session_id: String,
    /// The run the reference resolved to when the request arrived.
    session_uid: String,
    before_seq: u64,
    /// Already capped at [`protocol::ws::MAX_HISTORY_PAGE`].
    limit: u32,
    request_id: String,
    /// Minor 75: when `true`, skip events inside committed rewind cuts.
    skip_cut: bool,
    /// The page read from the store, oldest first; `None` until it is read.
    page: Option<VecDeque<Event>>,
    /// The lowest seq sent so far.
    first_seq: u64,
    /// Why the page ends early. Set when the run is unknown, when the store read
    /// fails, or when the run is removed while its page is being sent.
    error: Option<String>,
}

impl HistoryRequest {
    fn new(
        session_id: String,
        session_uid: std::result::Result<String, String>,
        before_seq: u64,
        limit: u32,
        request_id: String,
        skip_cut: bool,
    ) -> HistoryRequest {
        let (session_uid, error) = match session_uid {
            Ok(uid) => (uid, None),
            Err(error) => (String::new(), Some(error)),
        };
        HistoryRequest {
            session_id,
            session_uid,
            before_seq,
            limit,
            request_id,
            skip_cut,
            page: None,
            first_seq: before_seq,
            error,
        }
    }
}

impl History {
    fn ask(&mut self, request: HistoryRequest) {
        self.requests.push_back(request);
    }

    fn in_progress(&self) -> bool {
        !self.requests.is_empty()
    }

    /// End every page of this run still owed, for a caller that has just removed
    /// it. Each still gets its end, carrying the reason, on its next step.
    fn drop_session(&mut self, session_uid: &str) {
        for request in &mut self.requests {
            if request.session_uid == session_uid && request.error.is_none() {
                request.page = None;
                request.error = Some(SESSION_REMOVED.into());
            }
        }
    }

    /// Do exactly one unit of work: read one page, send one event, or send one
    /// end.
    async fn step<S>(&mut self, daemon: &Arc<Daemon>, sink: &mut S) -> Result<()>
    where
        S: SinkExt<Message> + Unpin,
        <S as futures_util::Sink<Message>>::Error: std::error::Error + Send + Sync + 'static,
    {
        let Some(request) = self.requests.front_mut() else {
            return Ok(());
        };
        if request.error.is_none() {
            if let Some(event) = request.page.as_mut().and_then(VecDeque::pop_front) {
                request.first_seq = request.first_seq.min(event.seq);
                return send(sink, &ServerMessage::Event { event }).await;
            }
            // Asked before the page is read and again before its end is sent: a
            // run removed elsewhere — by another connection, or at the Mac — ends
            // its page with the reason, rather than as an empty or short page that
            // reads as the head of the log.
            request.error = match daemon.db.get_session(request.session_uid.clone()).await {
                Ok(Some(_)) => None,
                Ok(None) => Some(SESSION_REMOVED.into()),
                Err(err) => Some(format!("could not read the session: {err}")),
            };
            if request.error.is_none() && request.page.is_none() {
                let page = if request.skip_cut {
                    daemon
                        .db
                        .events_before_visible(
                            request.session_uid.clone(),
                            request.before_seq,
                            request.limit,
                        )
                        .await
                } else {
                    daemon
                        .db
                        .events_before(
                            request.session_uid.clone(),
                            request.before_seq,
                            request.limit,
                        )
                        .await
                };
                match page {
                    Ok(page) => request.page = Some(page.into()),
                    Err(err) => {
                        crate::log_error!(
                            "could not read a history page of {}: {err:#}",
                            request.session_uid
                        );
                        request.error = Some(format!("could not read the log: {err}"));
                    }
                }
                return Ok(());
            }
        }
        let Some(request) = self.requests.pop_front() else {
            return Ok(());
        };
        send(
            sink,
            &ServerMessage::HistoryEnd {
                session_id: request.session_id,
                request_id: request.request_id,
                before_seq: request.before_seq,
                first_seq: request.first_seq,
                error: request.error,
            },
        )
        .await
    }
}

fn resync_marker(session_uid: &str, session_id: &str, skipped: u64) -> Event {
    marker(
        session_uid,
        session_id,
        serde_json::json!({
            "skipped": skipped,
            "reason": "client fell behind the live stream; the log is being replayed",
        }),
    )
}

/// The marker for an out-of-order arrival, as opposed to a slow client.
///
/// A distinct payload because the two are genuinely different problems: falling
/// behind the ring is a client that could not keep up, while a gap here is the
/// *daemon* publishing out of order. Collapsing them would hide a server bug
/// inside a client-shaped message.
fn gap_marker(event: &Event, watermark: u64) -> Event {
    marker(
        &event.session_uid,
        &event.session_id,
        serde_json::json!({
            "skipped": event.seq.saturating_sub(watermark + 1),
            "expected_seq": watermark + 1,
            "received_seq": event.seq,
            "reason": "an event arrived out of order; the log is being replayed from the last \
                       sequence this connection actually received",
        }),
    )
}

fn marker(session_uid: &str, session_id: &str, payload: serde_json::Value) -> Event {
    Event {
        // Never a logged fact: 0 is outside the seq space, so a client cannot
        // mistake a marker for a numbered event or advance a watermark past it.
        seq: 0,
        session_uid: session_uid.to_string(),
        session_id: session_id.to_string(),
        ts: protocol::time::now_rfc3339(),
        kind: EventKind::Resync,
        payload,
        source: Source::Daemon,
        source_event_id: None,
        turn_id: None,
        item_id: None,
    }
}

/// What this daemon will store for a registration, or the reason it will not.
///
/// `Ok` carries the whole of what belongs in the row: the token as it will be
/// stored — normalised here, so no caller can file a spelling the relay would
/// meter as a second binding — and the credential to keep beside it.
///
/// **The mode is the rule.** Relay mode has no way to send without a bearer, so
/// a credential-less registration is refused rather than filed: storing it would
/// leave a phone believing notifications were coming and a daemon unable to
/// send one, and nothing on either side would say so until somebody pressed the
/// test button. Direct mode is the mirror image — it needs no third party, and
/// a credential offered to it is discarded rather than written down, because a
/// bearer this Mac will never present is a secret kept for no reason. Off
/// refuses both: a registration that cannot be acted on is not a registration.
fn validated_registration(
    mode: crate::apns::PushMode,
    token: &str,
    relay_credential: Option<&Redacted>,
) -> Result<(String, Option<Redacted>), String> {
    let token = crate::apns::normalize_device_token(token).map_err(|err| format!("{err}"))?;
    match mode {
        crate::apns::PushMode::Off => {
            Err("push is not configured on this computer, so there is nowhere to register".into())
        }
        crate::apns::PushMode::Direct => Ok((token, None)),
        crate::apns::PushMode::Relay => {
            let credential = relay_credential.ok_or_else(|| {
                "this daemon sends through the push relay and needs a relay credential \
                 alongside the token"
                    .to_string()
            })?;
            // Validated on its exposed bytes and re-wrapped, so the raw bearer
            // lives only inside `checked_credential` and never as a bare
            // `String` a later edit could log. The check normalises nothing —
            // the relay minted it — so the value stored is the value sent.
            crate::apns::checked_credential(credential.expose()).map_err(|err| format!("{err}"))?;
            Ok((token, Some(credential.clone())))
        }
    }
}

pub(crate) fn capabilities(
    daemon: &Arc<Daemon>,
    tls_active: bool,
    private_transport: bool,
    paired: bool,
) -> Capabilities {
    // **One transport, named once.** `push` and `push_relay` are one-hot and
    // both are read off the mode rather than off a predicate: a phone has to
    // choose between registering a bare token and enrolling for a credential,
    // and two flags derived independently could tell it to do both or neither.
    let mode = daemon.push.mode();
    let supported_agents = daemon.supported_agents();
    let supports_codex = supported_agents.contains(&protocol::agent::AgentKind::Codex);
    Capabilities {
        // True: an answer reaches the agent through its run's host, and one
        // that cannot be handed over is refused rather than dropped.
        can_approve_reliably: true,
        // Minor 7. A phone talking to an older daemon finds no such key in the
        // ack and reads that as false, so the swipe is absent rather than
        // present and broken. That default is the *phone's* — it is Swift and
        // never runs serde; `Capabilities.advertises` is where it lives. The
        // `#[serde(default)]` on this field is for Rust decoders only.
        delete_session: true,
        // Same liveness as `push`, but its own flag: a minor-6 daemon can send
        // pushes without understanding the test request, and the phone must be
        // able to tell those apart without version arithmetic. True in relay
        // mode as well, because a test is exactly how a relay path is proven.
        test_push: mode.is_configured(),
        send_text: true,
        // **Direct only, and false in relay mode on purpose.** A client that
        // predates `push_relay` reads this flag alone; a true here would send
        // it to ask for notification permission and register a token with no
        // credential attached, and every relayed send would be refused.
        push: mode == crate::apns::PushMode::Direct,
        push_relay: mode == crate::apns::PushMode::Relay,
        // What the listener holds and can still serve, not what this connection used.
        tls: daemon.serves_tls(),
        tls_active,
        diff: crate::git::git_bin(daemon.config.git_bin.as_deref()).is_some(),
        risk_class: true,
        session_uid: true,
        send_text_idempotent: true,
        prompt_identity: true,
        command_catalog: true,
        // A fact about this connection's wire, the same for every credential:
        // the caller decides it from TLS and the listener's address.
        private_transport,
        // **Derived from the agent list rather than written true**, so the flag
        // cannot outlive the ability it advertises: a stop is something this
        // daemon can perform only for a Codex session, and a build that stopped
        // hosting Codex would go on claiming a Stop button the phone could tap
        // for nothing.
        //
        // **And that is the whole of what it says.** This set is composed once per
        // connection and has no session in hand, so the flag is true on a Claude-only
        // fleet and true for a Codex run that cannot be stopped — see
        // `Capabilities::codex_interrupt`, which names what a client must add to it to
        // know whether one particular session can be stopped right now.
        codex_interrupt: supports_codex,
        // Composed from the same fact and carrying the same caveat: it says this build
        // understands the message, never that a particular session can be composed to.
        // See `Capabilities::codex_compose`.
        codex_compose: supports_codex,
        // **Omitted while the phone can do nothing with it.** This used to read
        // "omitted while it would only say Claude", and the set is no longer only
        // Claude: `supported_agents()` admits Codex now that a coordinator can
        // register one. The field stays empty anyway, because the reason to send it
        // was never the daemon's side — it is a diagnostic row a shipped phone
        // would render, and no shipped phone can act on "codex" yet. Left empty
        // here it is skipped on the wire, keeping the ack byte-identical to minor
        // 14; the daemon still knows its real set through `supported_agents()` for
        // the IPC negotiation, which is the consumer that actually gates on it.
        // This is populated for the phone with the client work that can render what
        // naming an agent opens onto.
        supported_agents: Vec::new(),
        question_card: true,
        hook_only_approvals: true,
        history_pages: true,
        // Starting and browsing are offered to every paired device the start
        // handler serves.
        start_session: paired,
        start_worktree: paired,
        browse_folders: paired,
        machine_stats: true,
        stop_run: true,
        // Stop reaches a Claude run CodeConnect started through its agent host; any other
        // Claude session is refused by the agent branch inside.
        claude_interrupt: true,
        // Each agent's accounts: kept and chosen by a paired device, as starting is.
        accounts: paired,
        // Files for a run's agent: sent by a paired device, as starting is.
        uploads: paired,
        // A run's shell: a paired device, over a transport nothing on the path can read.
        run_terminal: paired && private_transport,
        // A run's repository for its Changes panel: read for a paired device, as its diff's
        // actions will be.
        changes: paired,
        // The actions on a run's repository a paired device may send, one by one.
        git_actions: if paired && daemon.sandbox.get().is_some() {
            vec!["commit".into()]
        } else if paired {
            vec![
                "commit".to_string(),
                "create_pr".to_string(),
                "push".to_string(),
                "merge".to_string(),
                "archive".to_string(),
            ]
        } else {
            Vec::new()
        },
        // A run's conflicts with its base, read for a paired device, as its repository is.
        conflicts: paired,
        // What became of a message a Stop cancelled: said by a paired device, as sending is.
        settle_not_sent: paired,
        // Descriptors for every agent this daemon can host (minor 76), derived from the same
        // `supported_agents()` list that gates IPC and session starts.
        agents: supported_agents
            .iter()
            .filter_map(protocol::ws::AgentDescriptor::for_agent)
            .collect(),
        // Conversation rewind, offered to paired devices only.
        rewind: paired,
        rewind_files: paired,
        // The brief a conversation carries is its own text: paired, over a transport nothing on the path can read.
        provider_handoff: paired && private_transport,
        // This computer's GitHub account, read for a paired device.
        github_account: paired && daemon.sandbox.get().is_none(),
    }
}

/// The most a [`ServerMessage::Conflict`] reply's hunks take, encoded.
const CONFLICT_REPLY_BUDGET: usize = 64 * 1024;

/// The first of `hunks` that fit in `budget` bytes encoded, and whether that is all of them.
fn fitted_hunks(
    mut hunks: Vec<protocol::ws::ConflictHunk>,
    budget: usize,
) -> (Vec<protocol::ws::ConflictHunk>, bool) {
    // The array as encoded: its brackets, and a comma or bracket after each hunk.
    let fitting = |list: &[protocol::ws::ConflictHunk]| {
        let mut used = 1;
        list.iter()
            .take_while(|hunk| {
                used += serde_json::to_vec(hunk)
                    .expect("conflict lines encode")
                    .len()
                    + 1;
                used <= budget
            })
            .count()
    };
    let mut fit = fitting(&hunks);
    if fit < hunks.len()
        && hunks
            .iter()
            .any(|h| h.before.is_some() || h.after.is_some())
    {
        // Context must not displace the conflicting lines an older client could read.
        for hunk in &mut hunks {
            hunk.before = None;
            hunk.after = None;
        }
        fit = fitting(&hunks);
    }
    let complete = fit == hunks.len();
    hunks.truncate(fit);
    (hunks, complete)
}

/// The answer to a [`ClientMessage::GetConflicts`]; whatever git or the registry could not say
/// is its note, so the reply always names the run it answers.
async fn conflicts_reply(daemon: &Daemon, session_id: String) -> ServerMessage {
    let (conflicts, note) = match daemon.conflicts(&session_id).await {
        Ok(read) => read,
        Err(err) => (None, Some(format!("{err}"))),
    };
    ServerMessage::Conflicts {
        session_id,
        conflicts,
        note,
    }
}

/// The answer to a [`ClientMessage::GetConflict`]: the file's hunks in order, as many as fit
/// [`CONFLICT_REPLY_BUDGET`] encoded.
async fn conflict_reply(
    daemon: &Daemon,
    session_id: String,
    path: String,
    head_oid: &str,
    base_oid: &str,
) -> ServerMessage {
    let read = match daemon
        .conflict(&session_id, &path, head_oid, base_oid)
        .await
    {
        Ok(read) => read,
        Err(err) => Err(format!("{err}")),
    };
    match read {
        Ok(hunks) => {
            let (hunks, hunks_complete) = fitted_hunks(hunks, CONFLICT_REPLY_BUDGET);
            ServerMessage::Conflict {
                session_id,
                path,
                hunks: Some(hunks),
                hunks_complete,
                note: None,
            }
        }
        Err(note) => ServerMessage::Conflict {
            session_id,
            path,
            hunks: None,
            hunks_complete: false,
            note: Some(note),
        },
    }
}

/// The answer to a `get_diff`: the run's diff fitted to one frame. Everything git could
/// not do, and an unknown run, is the diff's `note`, so the reply always names the run it
/// answers.
async fn diff_reply(daemon: &Arc<Daemon>, session_id: String, from_base: bool) -> ServerMessage {
    let diff = daemon
        .diff(&session_id, from_base)
        .await
        .unwrap_or_else(|err| crate::git::Diff {
            unified: String::new(),
            truncated: false,
            note: Some(format!("{err}")),
            files: None,
            files_truncated: false,
        });
    let (files, files_truncated) = fit_files_in_a_frame(diff.files, diff.files_truncated);
    let (unified, truncated) =
        fit_diff_in_a_frame(diff.unified, diff.truncated, encoded_len(&files));
    ServerMessage::Diff {
        session_id,
        unified,
        truncated,
        // Stamped when the tree was read, not when the phone renders it: a diff without its
        // age is a fact without its freshness.
        captured_at: protocol::time::now_rfc3339(),
        note: diff.note,
        files,
        files_truncated,
    }
}

/// The attachment a terminal frame names, `None` for any other frame.
fn terminal_frame(message: &ClientMessage) -> Option<&str> {
    match message {
        ClientMessage::TerminalOpen { attachment_id, .. }
        | ClientMessage::TerminalInput { attachment_id, .. }
        | ClientMessage::TerminalResize { attachment_id, .. }
        | ClientMessage::TerminalCredit { attachment_id, .. }
        | ClientMessage::TerminalDetach { attachment_id } => Some(attachment_id),
        _ => None,
    }
}

fn terminal_closed(attachment_id: &str, reason: &str) -> ServerMessage {
    ServerMessage::TerminalClosed {
        attachment_id: attachment_id.to_string(),
        reason: reason.to_string(),
    }
}

/// One terminal frame from a paired device on a private transport, against this connection's attachment and the open
/// in flight. What it answers at once, if anything (a refusal or a close); everything else comes on the loop's
/// terminal arms. A frame for an attachment already gone is dropped: the client sent it before it learnt.
fn handle_terminal(
    daemon: &Arc<Daemon>,
    device_id: &str,
    message: ClientMessage,
    terminal: &mut Option<crate::terminal::Attachment>,
    opening: &mut Option<String>,
    opened: &tokio::sync::mpsc::UnboundedSender<(
        String,
        std::result::Result<crate::terminal::Opened, &'static str>,
    )>,
) -> Option<ServerMessage> {
    use base64::Engine as _;
    use protocol::ws::terminal_closed::PROTOCOL_ERROR;
    // The attachment this connection holds, if `attachment_id` names it.
    fn held<'a>(
        terminal: &'a mut Option<crate::terminal::Attachment>,
        attachment_id: &str,
    ) -> Option<&'a mut crate::terminal::Attachment> {
        terminal
            .as_mut()
            .filter(|attachment| attachment.id == attachment_id)
    }
    // A frame that broke the rules ends the attachment it names.
    let broken = |terminal: &mut Option<crate::terminal::Attachment>, attachment_id: &str| {
        *terminal = None;
        Some(terminal_closed(attachment_id, PROTOCOL_ERROR))
    };
    match message {
        ClientMessage::TerminalOpen {
            attachment_id,
            session_id,
            cols,
            rows,
            output_credit,
            resume_after,
            takeover,
        } => {
            if attachment_id.is_empty()
                || attachment_id.len() > protocol::ws::MAX_ATTACHMENT_ID_BYTES
            {
                return Some(terminal_closed(&attachment_id, PROTOCOL_ERROR));
            }
            // One terminal per connection: this open replaces the one before, which lets its shell go first.
            *terminal = None;
            *opening = Some(attachment_id.clone());
            let daemon = Arc::clone(daemon);
            let opened = opened.clone();
            let device_id = device_id.to_string();
            tokio::spawn(async move {
                let request = crate::terminal::OpenRequest {
                    attachment_id: attachment_id.clone(),
                    session_uid: session_id,
                    cols,
                    rows,
                    output_credit,
                    resume_after,
                    takeover,
                    device_id,
                };
                let result = crate::terminal::open(&daemon, request).await;
                let _ = opened.send((attachment_id, result));
            });
            None
        }
        ClientMessage::TerminalInput {
            attachment_id,
            data,
        } => {
            let attachment = held(terminal, &attachment_id)?;
            let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(data) else {
                return broken(terminal, &attachment_id);
            };
            if attachment.input(bytes).is_err() {
                return broken(terminal, &attachment_id);
            }
            None
        }
        ClientMessage::TerminalResize {
            attachment_id,
            cols,
            rows,
        } => {
            let attachment = held(terminal, &attachment_id)?;
            if !protocol::ws::TERMINAL_COLS.contains(&cols)
                || !protocol::ws::TERMINAL_ROWS.contains(&rows)
            {
                return broken(terminal, &attachment_id);
            }
            attachment.resize(cols, rows);
            None
        }
        ClientMessage::TerminalCredit {
            attachment_id,
            bytes,
        } => {
            let attachment = held(terminal, &attachment_id)?;
            if attachment.credit(bytes).is_err() {
                return broken(terminal, &attachment_id);
            }
            None
        }
        ClientMessage::TerminalDetach { attachment_id } => {
            if held(terminal, &attachment_id).is_some() {
                *terminal = None;
            }
            if opening.as_deref() == Some(attachment_id.as_str()) {
                *opening = None;
            }
            None
        }
        _ => None,
    }
}

/// Serialise and send, never exceeding the frame the client agreed to read.
///
/// Incoming messages are capped at [`MAX_CLIENT_MESSAGE_BYTES`] by the
/// WebSocket config; outgoing ones were not capped at all. That asymmetry is
/// not cosmetic: `URLSessionWebSocketTask` — what the iOS client uses — defaults
/// to a 1MB maximum message and **fails the connection** rather than the
/// message when one arrives over it. A single oversized event therefore does
/// not lose one fact, it disconnects the phone, and the phone reconnects,
/// replays, and hits the same event again. That is a disconnect loop in which
/// the client can never get past the event, and it is reachable from an event
/// payload larger than the diff path's own limit.
///
/// So an oversized frame is replaced by a same-shaped message the client can
/// read, saying what happened. The fact stays in the log with its seq, the
/// watermark still advances, and the phone can fetch the detail another way —
/// which is strictly better than a connection that cannot make progress.
async fn send<S>(sink: &mut S, message: &ServerMessage) -> Result<()>
where
    S: SinkExt<Message> + Unpin,
    <S as futures_util::Sink<Message>>::Error: std::error::Error + Send + Sync + 'static,
{
    let text = serde_json::to_string(message)?;
    send_text(sink, message, text).await
}

/// [`send`] for `message` already written as `text`.
async fn send_text<S>(sink: &mut S, message: &ServerMessage, text: String) -> Result<()>
where
    S: SinkExt<Message> + Unpin,
    <S as futures_util::Sink<Message>>::Error: std::error::Error + Send + Sync + 'static,
{
    let text = if text.len() > MAX_CLIENT_MESSAGE_BYTES {
        crate::log_warn!(
            "ws: an outbound message of {} bytes exceeds the {MAX_CLIENT_MESSAGE_BYTES}-byte \
             frame limit; sending a placeholder instead of failing the connection",
            text.len()
        );
        oversized_placeholder(message, text.len())?
    } else {
        text
    };
    write_bounded(sink, Message::Text(text)).await
}

/// Send one frame under [`WRITE_DEADLINE`]. A write that does not complete in
/// that window means the peer has stopped reading; the connection is closed
/// rather than left wedged inside an un-cancellable `send`, which is what keeps
/// revocation and teardown promptly reachable.
async fn write_bounded<S>(sink: &mut S, message: Message) -> Result<()>
where
    S: SinkExt<Message> + Unpin,
    <S as futures_util::Sink<Message>>::Error: std::error::Error + Send + Sync + 'static,
{
    tokio::time::timeout(write_deadline(), sink.send(message))
        .await
        .context("websocket write stalled past the deadline; peer not reading")?
        .context("websocket write failed")
}

/// The stand-in for a message too large to send.
///
/// An `Event` keeps its identity — seq, session, kind, timestamps — and loses
/// only its payload, so the client's watermark advances exactly as it would
/// have and the timeline shows a fact that happened rather than a hole. Anything
/// else becomes an `Error`, because the alternative is silence.
fn oversized_placeholder(message: &ServerMessage, bytes: usize) -> Result<String> {
    let replacement = match message {
        ServerMessage::Event { event } => ServerMessage::Event {
            event: Event {
                // The keys ingest writes for an oversized payload, which are the
                // ones the phone reads.
                payload: serde_json::json!({
                    "_codeconnect_truncated": true,
                    "_original_bytes": bytes,
                    "reason": "this event was larger than one WebSocket frame; its payload was \
                               dropped so the connection could continue",
                }),
                ..event.clone()
            },
        },
        _ => ServerMessage::Error {
            code: "message_too_large".into(),
            message: format!(
                "a {bytes}-byte reply exceeded the {MAX_CLIENT_MESSAGE_BYTES}-byte frame limit \
                 and was not sent"
            ),
        },
    };
    let text = serde_json::to_string(&replacement)?;
    // A placeholder that is itself too large would reintroduce the bug it
    // exists to remove. Only reachable if an event's *identity* fields are
    // enormous, which nothing here generates — but "nothing generates it" is
    // not a bound.
    if text.len() > MAX_CLIENT_MESSAGE_BYTES {
        return Ok(serde_json::to_string(&ServerMessage::Error {
            code: "message_too_large".into(),
            message: "a reply exceeded the frame limit and was not sent".into(),
        })?);
    }
    Ok(text)
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    /// A redirected `$HOME` for the length of one test, for the same reason
    /// `state.rs`'s revoke tests take one: `Daemon::revoke` sweeps
    /// `$HOME/.ssh/authorized_keys` unconditionally, so a test that revokes
    /// under the developer's own `$HOME` points a function whose job is
    /// deleting lines from `authorized_keys` at the developer's
    /// `authorized_keys`. It is also what keeps the sweep's own seams honest:
    /// `FakeHome` holds a process-wide lock so that only one test at a time is
    /// inside a sweep, and a test that skips it is a second sweep running
    /// through the hook another test armed — which is a flake in that test and
    /// nothing at all in this one, so it has to be taken here rather than left
    /// to whoever debugs it later.
    ///
    /// Named for the test, so a leftover directory in `$TMPDIR` says who left it.
    fn redirected_home(tag: &str) -> crate::legacy_credentials::test_support::FakeHome {
        crate::legacy_credentials::test_support::FakeHome::new(tag)
    }

    /// **Give the daemon a row for a run, hosted by Claude.**
    ///
    /// The agent is a fact about the run, and the run is a row: a daemon that has
    /// never heard of a uid cannot say what is running under it, and refuses
    /// rather than guessing.
    fn hosting_a_claude_run(daemon: &Arc<Daemon>, uid: &str) {
        let now = protocol::time::now_rfc3339();
        let row = crate::store::SessionRow {
            session_uid: uid.to_string(),
            session_id: "cc-term".into(),
            cwd: "/tmp".into(),
            claude_session_id: None,
            transcript_path: None,
            lifecycle: protocol::event::Lifecycle::Live,
            created_at: now.clone(),
            updated_at: now,
            agent: protocol::agent::AgentKind::Claude,
            codex_thread_id: None,
        };
        assert_eq!(daemon.store.begin_run(&row, uid, None, None).unwrap(), None);
    }

    /// **A certificate past its `notAfter` is not advertised.** The listener keeps serving the certificate it
    /// started with; once that has expired no client can validate it, and one told the daemon can encrypt drops
    /// the plain connection that works to try `wss://` again, for as long as the daemon runs.
    #[tokio::test]
    async fn a_certificate_past_its_end_is_not_advertised() {
        let holding = |until: Option<i64>| {
            let daemon = Daemon::new(
                protocol::config::Config::default(),
                Arc::new(crate::store::Store::open_temp("ccd-ws-tls")),
                Arc::new(crate::apns::LoggingPushSender::new()),
                crate::state::Endpoint {
                    host: "test.ts.net".into(),
                    port: 8787,
                    tls: true,
                },
            );
            if let Some(until) = until {
                daemon.tls_until_ms.set(until).unwrap();
            }
            capabilities(&daemon, false, false, true).tls
        };
        let now = protocol::time::now_unix_ms();
        assert!(holding(Some(now + 86_400_000)), "a certificate still valid");
        assert!(
            holding(None),
            "a listener whose certificate's end was never told"
        );
        assert!(!holding(Some(now - 1)), "a certificate past its end");
    }

    /// A daemon with a private store holding exactly one paired device.
    fn daemon_with_a_device() -> (Arc<Daemon>, String) {
        let store = Arc::new(crate::store::Store::open_temp("ccd-ws"));
        let now = protocol::time::now_rfc3339();
        let device_id = "abcd1234".to_string();
        store
            .insert_device(&device_id, "iPhone", "not-a-real-hash", &now, None)
            .unwrap();

        let daemon = Daemon::new(
            protocol::config::Config::default(),
            store,
            Arc::new(crate::apns::LoggingPushSender::new()),
            crate::state::Endpoint {
                host: "test.ts.net".into(),
                port: 8787,
                tls: false,
            },
        );
        (daemon, device_id)
    }

    #[tokio::test]
    async fn a_database_error_closes_the_connection_instead_of_admitting_it() {
        // The defect: `device_is_active` returning `Err` was read as "still
        // active", so a phone that was already connected kept reading the event
        // log and answering approvals for as long as the store stayed broken.
        // An authorisation question that cannot be answered must not be
        // resolved in the caller's favour — the cost is asymmetric, a false
        // close is a reconnect and a false open is a revoked device inside.
        let (daemon, device_id) = daemon_with_a_device();
        assert!(
            !revoked(&daemon, Some(&device_id)).await,
            "a live device must not be treated as revoked"
        );

        daemon.store.break_device_lookups_for_tests();
        assert!(
            daemon.store.device_is_active(&device_id).is_err(),
            "the fixture must actually break the lookup"
        );
        assert!(
            revoked(&daemon, Some(&device_id)).await,
            "an unanswerable revocation check must fail closed"
        );
    }

    #[tokio::test]
    async fn the_static_token_is_unaffected_by_a_database_error() {
        // `None` is the static bootstrap token, which has no revocation record
        // at all: deleting `~/.codeconnect/token` is how that one is retired,
        // and SECURITY.md says open connections deliberately survive it.
        // Failing closed on device lookups must not change that.
        let (daemon, _) = daemon_with_a_device();
        daemon.store.break_device_lookups_for_tests();
        assert!(!revoked(&daemon, None).await);
    }

    #[tokio::test]
    async fn revoking_publishes_a_cancellation_the_same_instant() {
        // Revocation used to reach an idle socket only at its next keepalive,
        // up to 30 seconds later. `codeconnect revoke` does not mean "in a while".
        let _home = redirected_home("ws-revoke-cancels");
        let (daemon, device_id) = daemon_with_a_device();
        let mut cancellations = daemon.revocations_tx.subscribe();

        let outcome = daemon.revoke(&device_id).await.unwrap();
        assert!(outcome.token_revoked);
        assert_eq!(
            cancellations.try_recv().unwrap(),
            device_id,
            "the revoked device id must be published for open sockets to match on"
        );
    }

    fn ip(last: u8) -> std::net::IpAddr {
        std::net::IpAddr::from([100, 64, 0, last])
    }

    #[test]
    fn plaintext_is_trusted_only_on_loopback_or_this_nodes_tailnet_address() {
        let tailnet: Vec<IpAddr> = vec![
            "100.64.12.34".parse().unwrap(),
            "fd7a:115c:a1e0::1".parse().unwrap(),
        ];
        // Loopback never leaves the machine.
        assert_eq!(
            plaintext_trust("127.0.0.1".parse().unwrap(), &tailnet),
            PlaintextTrust::TrustedPath
        );
        // This node's own tailnet addresses: WireGuard carries the bytes.
        assert_eq!(
            plaintext_trust("100.64.12.34".parse().unwrap(), &tailnet),
            PlaintextTrust::TrustedPath
        );
        assert_eq!(
            plaintext_trust("fd7a:115c:a1e0::1".parse().unwrap(), &tailnet),
            PlaintextTrust::TrustedPath
        );
        // A LAN address, an unspecified bind, and a CGNAT-shaped address that
        // is NOT this node's: all TLS-only. The last one is the trap — being
        // in 100.64/10 proves nothing about who carries the packets.
        assert_eq!(
            plaintext_trust("192.168.1.20".parse().unwrap(), &tailnet),
            PlaintextTrust::RequireTls
        );
        assert_eq!(
            plaintext_trust("0.0.0.0".parse().unwrap(), &tailnet),
            PlaintextTrust::RequireTls
        );
        assert_eq!(
            plaintext_trust("100.64.99.99".parse().unwrap(), &tailnet),
            PlaintextTrust::RequireTls
        );
        // No tailscale at all: loopback stays usable, nothing else does.
        assert_eq!(
            plaintext_trust("127.0.0.1".parse().unwrap(), &[]),
            PlaintextTrust::TrustedPath
        );
        assert_eq!(
            plaintext_trust("100.64.12.34".parse().unwrap(), &[]),
            PlaintextTrust::RequireTls
        );
    }

    /// The admission gate, live: a listener that requires TLS drops a
    /// plaintext connection before the WebSocket handshake — the credential
    /// exchange is never reached.
    #[tokio::test]
    async fn a_tls_only_listener_refuses_plaintext_before_the_handshake() {
        let (daemon, _device) = daemon_with_a_device();
        let listener = TcpListener::bind(SocketAddr::from(([127, 0, 0, 1], 0)))
            .await
            .unwrap();
        let addr = listener.local_addr().unwrap();
        let token = Arc::new("static-token-for-tests".to_string());
        // Ended with the test rather than forgotten: a spawned accept loop holds
        // its listener's descriptor for the rest of the process.
        let accepting = tokio::spawn(async move {
            accept_loop(daemon, listener, token, None, PlaintextTrust::RequireTls).await
        });

        let stream = TcpStream::connect(addr).await.unwrap();
        let url = format!("ws://{addr}/");
        let refused = tokio::time::timeout(
            Duration::from_secs(5),
            tokio_tungstenite::client_async(&url, stream),
        )
        .await
        .expect("the refusal is immediate, not a hang");
        assert!(
            refused.is_err(),
            "a plaintext upgrade on a TLS-only listener must fail"
        );
        accepting.abort();
    }

    // --------------------------------------------------- live socket harness

    /// A real listener on loopback, speaking the real protocol.
    ///
    /// The three properties below — a refused major, a cap that actually
    /// refuses, a revocation that closes an idle socket — are all decided in
    /// `handle_client`'s select loop, and a unit test of the predicate under
    /// each one would prove the predicate rather than the behaviour. This costs
    /// one ephemeral port.
    pub(crate) struct LiveServer {
        addr: SocketAddr,
        daemon: Arc<Daemon>,
        token: Arc<String>,
        /// The same database the daemon writes, so a test can read what a
        /// registration actually stored rather than what it hoped it did.
        store: Arc<crate::store::Store>,
        /// The accept loop, ended when the test that started it is over.
        ///
        /// It used to be spawned and forgotten, which leaks the listener's
        /// descriptor for the rest of the process — permanently, since nothing
        /// closes it.
        accepting: tokio::task::JoinHandle<Result<()>>,
    }

    impl Drop for LiveServer {
        fn drop(&mut self) {
            self.accepting.abort();
        }
    }

    async fn live_server(config: protocol::config::Config) -> (LiveServer, String) {
        live_server_pushing(config, Arc::new(crate::apns::LoggingPushSender::new())).await
    }

    /// The same listener, over a daemon whose push is whatever the test needs it
    /// to be — the mode is what every capability and registration rule below
    /// turns on.
    async fn live_server_pushing(
        config: protocol::config::Config,
        push: Arc<dyn crate::apns::PushSender>,
    ) -> (LiveServer, String) {
        live_server_on(config, push, PlaintextTrust::TrustedPath).await
    }

    /// The same listener, classified as `trust` says, as `serve` classifies a real one.
    async fn live_server_on(
        config: protocol::config::Config,
        push: Arc<dyn crate::apns::PushSender>,
        trust: PlaintextTrust,
    ) -> (LiveServer, String) {
        let (daemon, device_id, store, _path) = daemon_with_a_device_pushing(config, push);
        // Bound here rather than inside `serve` so the test learns the port.
        let listener = TcpListener::bind(SocketAddr::from(([127, 0, 0, 1], 0)))
            .await
            .unwrap();
        let addr = listener.local_addr().unwrap();
        let token = Arc::new("static-token-for-tests".to_string());
        let accepting = {
            let daemon = Arc::clone(&daemon);
            let token = Arc::clone(&token);
            tokio::spawn(async move { accept_loop(daemon, listener, token, None, trust).await })
        };
        (
            LiveServer {
                addr,
                daemon,
                token,
                store,
                accepting,
            },
            device_id,
        )
    }

    impl LiveServer {
        /// Connect, `hello`, and return the socket plus the first reply.
        async fn hello(
            &self,
            protocol_version: u32,
            device_token: Option<&str>,
        ) -> (
            tokio_tungstenite::WebSocketStream<TcpStream>,
            serde_json::Value,
        ) {
            self.hello_with_frame(serde_json::json!({
                "type": "hello",
                "protocol_version": protocol_version,
                "token": device_token.unwrap_or(self.token.as_str()),
                "client_name": "test",
            }))
            .await
        }

        async fn hello_with_frame(
            &self,
            hello: serde_json::Value,
        ) -> (
            tokio_tungstenite::WebSocketStream<TcpStream>,
            serde_json::Value,
        ) {
            let stream = TcpStream::connect(self.addr).await.unwrap();
            let url = format!("ws://{}/", self.addr);
            let (mut socket, _) = tokio_tungstenite::client_async(&url, stream).await.unwrap();
            socket.send(Message::Text(hello.to_string())).await.unwrap();
            let reply = next_json(&mut socket).await.expect("a reply to hello");
            (socket, reply)
        }
    }

    /// A `hello` at the current protocol, on the device token these tests pair with,
    /// carrying the `features` key no build reads any more. Used for both the
    /// handshake hello and the second one sent down an already-authenticated socket
    /// — the two are different handlers, and the test below holds both.
    fn hello_frame(token: &str, features: serde_json::Value) -> serde_json::Value {
        serde_json::json!({
            "type": "hello",
            "protocol_version": protocol::PROTOCOL_VERSION,
            "token": token,
            "client_name": "test",
            "features": features,
        })
    }

    /// How a read of the next text frame ended.
    ///
    /// Three outcomes and not two, because silence and closure are different
    /// facts and two tests here turn on the difference: they assert that a
    /// refused client's socket is *closed* rather than merely quiet, which is a
    /// claim a reader that collapsed the two could not make.
    enum Frame {
        Json(serde_json::Value),
        /// The peer closed, or the stream failed.
        Closed,
        /// Nothing arrived in the time allowed.
        Silent,
    }

    /// Read one text frame, waiting no longer than `within`.
    ///
    /// The deadline is absolute rather than per poll, so a keepalive ping — which
    /// is skipped rather than returned — cannot extend the wait a caller asked to
    /// be bounded. A `peers` frame is skipped the same way: every paired device is
    /// sent one after its ack, unasked, and the tests of it read it with
    /// [`next_peers`].
    async fn next_frame(
        socket: &mut tokio_tungstenite::WebSocketStream<TcpStream>,
        within: Duration,
    ) -> Frame {
        let deadline = tokio::time::Instant::now() + within;
        loop {
            match tokio::time::timeout_at(deadline, socket.next()).await {
                Err(_) => return Frame::Silent,
                Ok(Some(Ok(Message::Text(text)))) => {
                    let frame: serde_json::Value = serde_json::from_str(&text).unwrap();
                    if frame["type"] == "peers" {
                        continue;
                    }
                    return Frame::Json(frame);
                }
                Ok(Some(Ok(Message::Close(_))) | None) => return Frame::Closed,
                Ok(Some(Ok(_))) => continue,
                Ok(Some(Err(_))) => return Frame::Closed,
            }
        }
    }

    /// The next text frame, decoded. `None` at close.
    ///
    /// Silence is a panic, not a `None`, and that is what almost every test here
    /// wants: a server that stops answering is a failure, and one that says so
    /// beats a suite that waits. Collapsing it into `None` would also quietly
    /// weaken the two tests that read `None` as "the connection was closed".
    async fn next_json(
        socket: &mut tokio_tungstenite::WebSocketStream<TcpStream>,
    ) -> Option<serde_json::Value> {
        match next_frame(socket, Duration::from_secs(5)).await {
            Frame::Json(value) => Some(value),
            Frame::Closed => None,
            Frame::Silent => panic!("the server must answer within 5s"),
        }
    }

    /// The next text frame, decoded, or `None` for silence as well as closure.
    ///
    /// For the tests that are waiting on a *state* rather than on a frame, and so
    /// have to be able to look, find nothing, and act again. Sharing
    /// [`next_frame`] with [`next_json`] is what keeps the two policies one
    /// reader: the difference between them is the answer to silence and nothing
    /// else.
    async fn next_json_within(
        socket: &mut tokio_tungstenite::WebSocketStream<TcpStream>,
        within: Duration,
    ) -> Option<serde_json::Value> {
        match next_frame(socket, within).await {
            Frame::Json(value) => Some(value),
            Frame::Closed | Frame::Silent => None,
        }
    }

    /// A live Codex run begun as the engine begins one and taking mail, on a daemon
    /// a test drives; no link is attached, so a message to it waits.
    async fn codex_run(daemon: &Arc<Daemon>, uid: &str, name: &str) {
        let now = protocol::time::now_rfc3339();
        let row = crate::store::SessionRow {
            session_uid: uid.to_string(),
            session_id: name.into(),
            cwd: "/tmp".into(),
            claude_session_id: None,
            transcript_path: None,
            lifecycle: protocol::event::Lifecycle::Live,
            created_at: now.clone(),
            updated_at: now,
            agent: protocol::agent::AgentKind::Codex,
            codex_thread_id: None,
        };
        assert_eq!(daemon.store.begin_run(&row, uid, None, None).unwrap(), None);
        daemon.mail_run_live(uid).await;
    }

    /// The next text frame, `peers` included, or `None` for silence or closure.
    async fn next_raw(
        socket: &mut tokio_tungstenite::WebSocketStream<TcpStream>,
        within: Duration,
    ) -> Option<serde_json::Value> {
        let deadline = tokio::time::Instant::now() + within;
        loop {
            match tokio::time::timeout_at(deadline, socket.next()).await {
                Ok(Some(Ok(Message::Text(text)))) => return serde_json::from_str(&text).ok(),
                Ok(Some(Ok(Message::Close(_))) | Some(Err(_)) | None) | Err(_) => return None,
                Ok(Some(Ok(_))) => continue,
            }
        }
    }

    /// The next `peers` frame within `within`, past any other.
    async fn next_peers(
        socket: &mut tokio_tungstenite::WebSocketStream<TcpStream>,
        within: Duration,
    ) -> Option<serde_json::Value> {
        let deadline = tokio::time::Instant::now() + within;
        loop {
            let left = deadline.saturating_duration_since(tokio::time::Instant::now());
            let frame = next_raw(socket, left).await?;
            if frame["type"] == "peers" {
                return Some(frame);
            }
        }
    }

    /// The recorded tailnet with `edit` applied, in which "laptop" is this test's
    /// loopback, so a connection from here comes from the owner's laptop.
    fn tailnet_from_the_laptop(
        edit: impl FnOnce(&mut serde_json::Value),
    ) -> protocol::tailnet::Tailnet {
        let mut status: serde_json::Value = serde_json::from_str(
            &include_str!("../../../fixtures/tailscale/status-six-nodes.json")
                .replace("100.64.0.6", "127.0.0.1"),
        )
        .unwrap();
        edit(&mut status);
        protocol::tailnet::Tailnet::parse(&status.to_string()).unwrap()
    }

    fn set_tailnet(server: &LiveServer, tailnet: Option<protocol::tailnet::Tailnet>) {
        *server
            .daemon
            .test_tailnet
            .lock()
            .unwrap_or_else(|p| p.into_inner()) = tailnet;
    }

    /// A hello with neither a token nor a code, from this test's loopback.
    async fn hello_with_no_credential(
        server: &LiveServer,
    ) -> (
        tokio_tungstenite::WebSocketStream<TcpStream>,
        serde_json::Value,
    ) {
        let stream = TcpStream::connect(server.addr).await.unwrap();
        let url = format!("ws://{}/", server.addr);
        let (mut socket, _) = tokio_tungstenite::client_async(&url, stream).await.unwrap();
        let hello = serde_json::json!({
            "type": "hello",
            "protocol_version": protocol::PROTOCOL_VERSION,
            "client_name": "iPad",
        });
        socket.send(Message::Text(hello.to_string())).await.unwrap();
        let reply = next_raw(&mut socket, Duration::from_secs(5))
            .await
            .expect("a reply to hello");
        (socket, reply)
    }

    /// One hello, sent as `hello`, from this test's loopback; the daemon's first reply.
    async fn hello_raw(server: &LiveServer, hello: serde_json::Value) -> serde_json::Value {
        let stream = TcpStream::connect(server.addr).await.unwrap();
        let url = format!("ws://{}/", server.addr);
        let (mut socket, _) = tokio_tungstenite::client_async(&url, stream).await.unwrap();
        socket.send(Message::Text(hello.to_string())).await.unwrap();
        next_raw(&mut socket, Duration::from_secs(5))
            .await
            .expect("a reply to hello")
    }

    async fn device_name(server: &LiveServer, device_id: &str) -> String {
        let devices = server.daemon.list_devices().await.unwrap();
        devices
            .into_iter()
            .find(|d| d.device_id == device_id)
            .expect("the device is listed")
            .name
    }

    /// **A device is listed under what it calls itself (minor 44), over the real listener.** A new device takes
    /// its `device_name`; a paired one is renamed on its next hello when the name differs; a hello naming nothing
    /// keeps the name the device has, as every client before minor 44 does. Must-fail: drop `device_name` from
    /// the name `authenticate` is given, or the rename after a token hello, and the device reads "iPad" or the
    /// old name.
    #[tokio::test]
    async fn a_device_is_listed_under_what_it_calls_itself_and_renamed_on_its_next_hello() {
        let (server, _device) = live_server(protocol::config::Config::default()).await;
        set_tailnet(&server, Some(tailnet_from_the_laptop(|_| {})));
        let hello = |extra: serde_json::Value| {
            let mut hello = serde_json::json!({
                "type": "hello",
                "protocol_version": protocol::PROTOCOL_VERSION,
                "client_name": "CodeConnect Mac",
            });
            hello
                .as_object_mut()
                .unwrap()
                .extend(extra.as_object().unwrap().clone());
            hello
        };

        let ack = hello_raw(
            &server,
            hello(serde_json::json!({"device_name": "Jordan’s MacBook Air"})),
        )
        .await;
        assert_eq!(ack["type"], "hello_ack", "{ack}");
        assert_eq!(ack["device_name"], "Jordan’s MacBook Air", "{ack}");
        let id = ack["device_id"].as_str().unwrap().to_string();
        let token = ack["device_token"].as_str().unwrap().to_string();

        let again = hello_raw(
            &server,
            hello(serde_json::json!({"token": token, "device_name": "Air"})),
        )
        .await;
        assert_eq!(again["type"], "hello_ack", "{again}");
        assert_eq!(
            device_name(&server, &id).await,
            "Air",
            "renamed on its next hello"
        );

        let older = hello_raw(&server, hello(serde_json::json!({"token": token}))).await;
        assert_eq!(older["type"], "hello_ack", "{older}");
        assert_eq!(
            device_name(&server, &id).await,
            "Air",
            "a hello naming nothing keeps the name"
        );
    }

    /// **A device is listed as the kind of device its app says it is**, over the real listener: an iPhone's
    /// hello marks it `iphone`, a Mac's `mac`, a later hello naming no app keeps the mark, and a device with no
    /// hello since has none. Must-fail: drop the write after the hello, and every device has no `kind`.
    #[tokio::test]
    async fn a_device_is_listed_as_the_kind_its_app_says() {
        let (server, paired) = live_server(protocol::config::Config::default()).await;
        set_tailnet(&server, Some(tailnet_from_the_laptop(|_| {})));
        let kind = |id: String| {
            let daemon = std::sync::Arc::clone(&server.daemon);
            async move {
                let devices = daemon.list_devices().await.unwrap();
                let device = devices
                    .iter()
                    .find(|d| d.device_id == id)
                    .expect("the device is listed");
                serde_json::to_value(device).unwrap()["kind"].clone()
            }
        };
        let hello = |client: Option<&str>, extra: serde_json::Value| {
            let mut hello = serde_json::json!({"type": "hello", "protocol_version": protocol::PROTOCOL_VERSION});
            if let Some(client) = client {
                hello["client_name"] = client.into();
            }
            hello
                .as_object_mut()
                .unwrap()
                .extend(extra.as_object().unwrap().clone());
            hello
        };

        let phone = hello_raw(
            &server,
            hello(Some("CodeConnect iPhone"), serde_json::json!({})),
        )
        .await;
        assert_eq!(phone["type"], "hello_ack", "{phone}");
        let phone_id = phone["device_id"].as_str().unwrap().to_string();
        assert_eq!(kind(phone_id.clone()).await, "iphone");

        let token = phone["device_token"].as_str().unwrap();
        let unnamed = hello_raw(&server, hello(None, serde_json::json!({"token": token}))).await;
        assert_eq!(unnamed["type"], "hello_ack", "{unnamed}");
        assert_eq!(
            kind(phone_id).await,
            "iphone",
            "a hello naming no app keeps the mark"
        );

        let mac = hello_raw(
            &server,
            hello(Some("CodeConnect Mac"), serde_json::json!({})),
        )
        .await;
        assert_eq!(mac["type"], "hello_ack", "{mac}");
        assert_eq!(
            kind(mac["device_id"].as_str().unwrap().to_string()).await,
            "mac"
        );

        assert_eq!(
            kind(paired).await,
            serde_json::Value::Null,
            "no hello since, no mark"
        );
    }

    /// **A device linked by an address that is not its tailnet address is not told about itself**, over the real
    /// listener: its token carries the Tailscale device it was seen from, and that node is left out of its `peers`
    /// frame. Here the device comes from loopback and the tailnet puts the laptop elsewhere, as a Mac paired by its
    /// LAN address would be. Must-fail: pass `None` for the viewer's node, and the laptop is listed to itself.
    #[tokio::test]
    async fn a_device_linked_by_a_lan_address_is_not_listed_to_itself() {
        // The device `live_server` pairs, by its token (its id is what `live_server` returns).
        let (server, _device_id) = live_server(protocol::config::Config::default()).await;
        let device = "device-token-for-tests";
        let mut status: serde_json::Value = serde_json::from_str(include_str!(
            "../../../fixtures/tailscale/status-six-nodes.json"
        ))
        .unwrap();
        for node in status["Peer"].as_object_mut().unwrap().values_mut() {
            if node["HostName"] == "linux-box" {
                node["Online"] = true.into();
            }
        }
        let laptop = status["Peer"]
            .as_object()
            .unwrap()
            .values()
            .find(|node| node["HostName"] == "laptop")
            .and_then(|node| node["ID"].as_str())
            .expect("the laptop's node id")
            .to_string();
        set_tailnet(
            &server,
            Some(protocol::tailnet::Tailnet::parse(&status.to_string()).unwrap()),
        );
        server
            .daemon
            .db
            .stamp_tailnet_node(protocol::hash::sha256_hex(device.as_bytes()), laptop)
            .await
            .unwrap();

        let stream = TcpStream::connect(server.addr).await.unwrap();
        let url = format!("ws://{}/", server.addr);
        let (mut socket, _) = tokio_tungstenite::client_async(&url, stream).await.unwrap();
        let hello = serde_json::json!({
            "type": "hello", "protocol_version": protocol::PROTOCOL_VERSION, "token": device, "client_name": "CodeConnect Mac",
        });
        socket.send(Message::Text(hello.to_string())).await.unwrap();
        let peers = next_peers(&mut socket, Duration::from_secs(5))
            .await
            .expect("a peers frame after the ack");
        let names: Vec<&str> = peers["computers"]
            .as_array()
            .unwrap()
            .iter()
            .map(|c| c["name"].as_str().unwrap())
            .collect();
        assert!(!names.contains(&"laptop"), "listed to itself: {names:?}");
        assert!(
            names.contains(&"linux-box"),
            "the other computer is still listed: {names:?}"
        );
    }

    /// **The owner's own Tailscale device signs in with no code, over the real
    /// listener, and is told the owner's other computers:** the frame
    /// `fixtures/wire/peers.json` records, right after its ack, and again when the
    /// tailnet changes, and not when it does not.
    #[tokio::test]
    async fn the_owners_tailscale_device_signs_in_with_no_code_and_learns_the_other_computers() {
        let (server, _device) = live_server(protocol::config::Config::default()).await;
        set_tailnet(&server, Some(tailnet_from_the_laptop(|_| {})));

        let (mut socket, ack) = hello_with_no_credential(&server).await;
        assert_eq!(ack["type"], "hello_ack", "{ack}");
        assert_eq!(
            ack["device_token"].as_str().map(str::len),
            Some(64),
            "{ack}"
        );
        // The recorded frame, less this test's own computer: a computer is never
        // told about itself.
        let mut expected: serde_json::Value =
            serde_json::from_str(include_str!("../../../fixtures/wire/peers.json")).unwrap();
        let expected = {
            let running = &mut expected["running"];
            running["computers"] = serde_json::json!([]);
            running.clone()
        };
        // Right after the ack, not at the first re-read: the ack and this frame go
        // out back to back, and the first re-read is a whole `PEERS_REFRESH` away.
        assert_eq!(
            next_raw(&mut socket, PEERS_REFRESH / 2).await,
            Some(expected),
            "the frame right after the ack"
        );

        set_tailnet(
            &server,
            Some(tailnet_from_the_laptop(|status| {
                for node in status["Peer"].as_object_mut().unwrap().values_mut() {
                    if node["HostName"] == "linux-box" {
                        node["Online"] = true.into();
                    }
                }
            })),
        );
        let changed = next_peers(&mut socket, Duration::from_secs(5))
            .await
            .expect("a changed tailnet is sent");
        let names: Vec<&str> = changed["computers"]
            .as_array()
            .unwrap()
            .iter()
            .map(|computer| computer["name"].as_str().unwrap())
            .collect();
        assert_eq!(names, ["linux-box"]);
        assert_eq!(
            next_peers(&mut socket, PEERS_REFRESH * 4).await,
            None,
            "an unchanged tailnet is not sent again"
        );
    }

    /// **A computer removed from this one is no longer told about**: the next
    /// re-read of the tailnet drops it from an open connection's `peers`.
    #[tokio::test]
    async fn a_removed_computer_drops_out_of_the_peers_a_viewer_is_told() {
        let (server, _device) = live_server(protocol::config::Config::default()).await;
        set_tailnet(
            &server,
            Some(tailnet_from_the_laptop(|status| {
                for node in status["Peer"].as_object_mut().unwrap().values_mut() {
                    if node["HostName"] == "linux-box" {
                        node["Online"] = true.into();
                    }
                }
            })),
        );
        let (mut socket, ack) = hello_with_no_credential(&server).await;
        assert_eq!(ack["type"], "hello_ack", "{ack}");
        let names = |frame: serde_json::Value| -> Vec<String> {
            frame["computers"]
                .as_array()
                .unwrap()
                .iter()
                .map(|computer| computer["name"].as_str().unwrap().to_string())
                .collect()
        };
        let first = next_peers(&mut socket, Duration::from_secs(5))
            .await
            .unwrap();
        assert_eq!(names(first), ["linux-box"]);

        // linux-box signed in once through Tailscale, and is removed.
        server
            .daemon
            .store
            .insert_device(
                "lb",
                "linux-box",
                "hash-lb",
                "2026-11-08T00:00:00Z",
                Some("n0000000003CNTRL"),
            )
            .unwrap();
        server.daemon.revoke("lb").await.unwrap();
        let after = next_peers(&mut socket, Duration::from_secs(5))
            .await
            .expect("the change is sent");
        assert!(names(after).is_empty());
    }

    /// **A hello with no credential is refused unless Tailscale vouches for the
    /// address it came from:** with no tailnet, from another user's device, from a
    /// tagged one. A code still pairs from there, and nothing else was added.
    #[tokio::test]
    async fn a_hello_with_no_credential_is_refused_unless_tailscale_vouches_for_its_address() {
        let (server, _device) = live_server(protocol::config::Config::default()).await;
        let laptop = |field: &'static str, value: serde_json::Value| {
            tailnet_from_the_laptop(move |status| {
                for node in status["Peer"].as_object_mut().unwrap().values_mut() {
                    if node["HostName"] == "laptop" {
                        node[field] = value.clone();
                    }
                }
            })
        };
        for (case, tailnet) in [
            ("no tailnet", None),
            ("another user's device", Some(laptop("UserID", 9999.into()))),
            (
                "a tagged device",
                Some(laptop("Tags", serde_json::json!(["tag:server"]))),
            ),
        ] {
            set_tailnet(&server, tailnet);
            let (_socket, reply) = hello_with_no_credential(&server).await;
            assert_eq!(reply["type"], "error", "{case}: {reply}");
            assert_eq!(reply["code"], "unauthorized", "{case}: {reply}");
        }
        assert_eq!(server.daemon.list_devices().await.unwrap().len(), 1);

        let (code, _) = server.daemon.create_pairing(300).await.unwrap();
        let stream = TcpStream::connect(server.addr).await.unwrap();
        let url = format!("ws://{}/", server.addr);
        let (mut socket, _) = tokio_tungstenite::client_async(&url, stream).await.unwrap();
        let hello = serde_json::json!({
            "type": "hello",
            "protocol_version": protocol::PROTOCOL_VERSION,
            "pairing_code": code,
            "client_name": "iPad",
        });
        socket.send(Message::Text(hello.to_string())).await.unwrap();
        let ack = next_json(&mut socket).await.unwrap();
        assert_eq!(ack["type"], "hello_ack", "a code still pairs: {ack}");
        assert_eq!(server.daemon.list_devices().await.unwrap().len(), 2);
    }

    /// **Block → Allow, proven at the wire.** A blocked pairing's own token is answered
    /// `revoked` — not `unauthorized` — so the phone keeps it and waits; an unknown token
    /// stays `unauthorized`, so `revoked` is reachable only by a token that matches a
    /// blocked pairing; and once the pairing is unblocked the same token is admitted
    /// again, with no new code. This is the daemon half of the contract the app's
    /// reconnect rests on, read end to end from the handshake frame rather than from a
    /// fixture the app wrote itself: it fails if `TokenAuth::Revoked` is mapped to
    /// `Rejected` in `state.rs`, or if `ws_server` sends `unauthorized` for
    /// `AuthOutcome::Revoked`.
    #[tokio::test]
    async fn a_blocked_pairings_token_is_answered_revoked_and_readmitted_once_unblocked() {
        let (server, device_id) = live_server(protocol::config::Config::default()).await;
        let token = "device-token-for-tests";

        // Live: the held token admits.
        let (_s, ack) = server.hello(protocol::PROTOCOL_VERSION, Some(token)).await;
        assert_eq!(
            ack["type"], "hello_ack",
            "the held token admits while live: {ack}"
        );

        // Blocked: the same token is answered `revoked`, not `unauthorized`.
        server
            .store
            .revoke_device(&device_id, &protocol::time::now_rfc3339())
            .unwrap();
        let (_s, blocked) = server.hello(protocol::PROTOCOL_VERSION, Some(token)).await;
        assert_eq!(
            blocked["type"], "error",
            "a blocked token is refused: {blocked}"
        );
        assert_eq!(
            blocked["code"], "revoked",
            "a blocked pairing's own token is answered `revoked`: {blocked}"
        );

        // A stranger's token stays `unauthorized`: `revoked` is not a free oracle.
        let (_s, stranger) = server
            .hello(protocol::PROTOCOL_VERSION, Some("no-such-token"))
            .await;
        assert_eq!(
            stranger["type"], "error",
            "an unknown token is refused: {stranger}"
        );
        assert_eq!(
            stranger["code"], "unauthorized",
            "an unknown token is `unauthorized`, not `revoked`: {stranger}"
        );

        // Allowed again: the same held token is admitted, no new code.
        server.store.unblock_device(&device_id).unwrap();
        let (_s, readmitted) = server.hello(protocol::PROTOCOL_VERSION, Some(token)).await;
        assert_eq!(
            readmitted["type"], "hello_ack",
            "the unblocked token is admitted again: {readmitted}"
        );
    }

    /// **One computer's agent messages another computer's, over the real
    /// listener.** The sending daemon dials the receiver's port at the address its
    /// tailnet gives the receiving computer; the receiver serves the connection
    /// because its own tailnet says that address is one of the owner's computers,
    /// and heads the message with the name it knows that computer by. A peer
    /// request on a phone's connection after its hello is a bad request, as before.
    #[tokio::test]
    async fn an_agent_messages_an_agent_on_another_computer() {
        // Both daemons run here: "laptop" is this test's loopback.
        let tailnet = protocol::tailnet::Tailnet::parse(
            &include_str!("../../../fixtures/tailscale/status-six-nodes.json")
                .replace("100.64.0.6", "127.0.0.1"),
        )
        .unwrap();
        let (receiver, _device) = live_server(protocol::config::Config::default()).await;
        *receiver
            .daemon
            .test_tailnet
            .lock()
            .unwrap_or_else(|p| p.into_inner()) = Some(tailnet.clone());
        let target = protocol::uid::new().unwrap();
        codex_run(&receiver.daemon, &target, "cc-1").await;
        let (sender, _, _, _) = daemon_with_a_device_pushing(
            protocol::config::Config {
                ws_port: receiver.addr.port(),
                ..protocol::config::Config::default()
            },
            Arc::new(crate::apns::LoggingPushSender::new()),
        );
        let from = protocol::uid::new().unwrap();
        codex_run(&sender, &from, "cc-2").await;

        let status = sender
            .send_agent_message_on(
                Some(&tailnet),
                &from,
                &format!("{target}@laptop"),
                "please review",
                None,
            )
            .await;
        assert_eq!(
            status.state,
            protocol::ipc::MailState::Waiting,
            "{status:?}"
        );
        let refused = sender
            .send_agent_message_on(
                Some(&tailnet),
                &from,
                &format!("{}@laptop", protocol::uid::new().unwrap()),
                "hi",
                None,
            )
            .await;
        assert!(
            refused.state == protocol::ipc::MailState::Refused
                && refused
                    .reason
                    .as_deref()
                    .is_some_and(|r| r.contains("no session here takes messages at")),
            "{refused:?}"
        );

        // A message the receiver never answered is still `sent`, and the sweep
        // offers it again under its own id; the receiver keeps one copy.
        let retried = crate::store::SentMail {
            message_id: protocol::uid::new().unwrap(),
            context_id: protocol::uid::new().unwrap(),
            in_reply_to: None,
            session_uid: from.clone(),
            recipient: format!("{target}@laptop"),
            recipient_computer: "laptop".into(),
            text: "are you there?".into(),
        };
        sender
            .store
            .file_sent_mail(&retried, protocol::time::now_unix_ms())
            .unwrap();
        for _ in 0..2 {
            sender.sweep_mail_on(Some(&tailnet)).await;
        }
        let (_, batch) = receiver.daemon.offer_agent_messages(&target).await.unwrap();
        assert_eq!(
            batch
                .messages
                .iter()
                .map(|m| (m.message_id.as_str(), m.label.as_str(), m.text.as_str()))
                .collect::<Vec<_>>(),
            [
                (status.message_id.as_str(), "cc-2@laptop", "please review"),
                (retried.message_id.as_str(), "cc-2@laptop", "are you there?"),
            ]
        );
        assert!(
            batch
                .messages
                .iter()
                .all(|m| m.from == format!("{from}@laptop")),
            "the sender is a run of the computer the connection came from"
        );
        let (_, mine) = sender.offer_agent_messages(&from).await.unwrap();
        assert_eq!(
            mine.updates
                .iter()
                .map(|u| (u.message_id.as_str(), u.state))
                .collect::<Vec<_>>(),
            [(
                retried.message_id.as_str(),
                protocol::ipc::MailState::Waiting
            )],
            "the sender is told the retry was taken"
        );

        let (mut phone, ack) = receiver.hello(protocol::PROTOCOL_VERSION, None).await;
        assert_eq!(ack["type"], "hello_ack", "{ack}");
        phone
            .send(Message::Text(r#"{"type":"peer_list_agents"}"#.into()))
            .await
            .unwrap();
        let answer = next_json(&mut phone).await.unwrap();
        assert_eq!(answer["code"], "bad_request", "{answer}");
    }

    /// **A computer whose agents could not be listed is named** (B-18): the Mac
    /// is up on the tailnet but nothing answers on its port, and the listing says so
    /// rather than leaving it out. The Windows PC and the iPhone, online too, run no
    /// CodeConnect: they are not asked, nor named (round 2, R2-3). All three are on
    /// loopback, so whatever is dialled is dialled here.
    #[tokio::test]
    async fn a_computer_that_does_not_answer_a_listing_is_named() {
        let status = ["100.64.0.2", "100.64.0.4", "100.64.0.6"].iter().fold(
            include_str!("../../../fixtures/tailscale/status-six-nodes.json").to_string(),
            |status, ip| status.replace(ip, "127.0.0.1"),
        );
        let tailnet = protocol::tailnet::Tailnet::parse(&status).unwrap();
        let closed = std::net::TcpListener::bind("127.0.0.1:0")
            .unwrap()
            .local_addr()
            .unwrap()
            .port();
        let (daemon, _, _, _) = daemon_with_a_device_pushing(
            protocol::config::Config {
                ws_port: closed,
                ..protocol::config::Config::default()
            },
            Arc::new(crate::apns::LoggingPushSender::new()),
        );
        let (agents, unreachable) = daemon.ask_peers(&tailnet).await;
        assert!(agents.is_empty());
        assert_eq!(unreachable.len(), 1, "{unreachable:?}");
        assert!(unreachable[0].starts_with("laptop ("), "{unreachable:?}");
    }

    fn daemon_with_a_device_pushing(
        config: protocol::config::Config,
        push: Arc<dyn crate::apns::PushSender>,
    ) -> (
        Arc<Daemon>,
        String,
        Arc<crate::store::Store>,
        crate::store::TempDb,
    ) {
        let store = Arc::new(crate::store::Store::open_temp("ccd-ws-live"));
        let path = store.temp_db();
        let now = protocol::time::now_rfc3339();
        let device_id = "abcd1234".to_string();
        let device_token = "device-token-for-tests";
        store
            .insert_device(
                &device_id,
                "iPhone",
                &protocol::hash::sha256_hex(device_token.as_bytes()),
                &now,
                None,
            )
            .unwrap();
        let daemon = Daemon::new(
            config,
            Arc::clone(&store),
            push,
            crate::state::Endpoint {
                host: "test.ts.net".into(),
                port: 8787,
                tls: false,
            },
        );
        (daemon, device_id, store, path)
    }

    // ------------------------------------------------------------- a sandbox

    pub(crate) async fn tool_sandbox(
        bin: &std::path::Path,
        project: &str,
    ) -> (LiveServer, protocol::ws::SandboxReach) {
        let mut config = protocol::config::Config::default();
        config
            .agent_bins
            .insert("codex".into(), bin.display().to_string());
        let (server, _) = live_server(config).await;
        let uid = sandboxed(&server);
        server
            .store
            .write()
            .execute(
                "INSERT INTO sandbox_workspaces VALUES (?1, ?2)",
                [uid.as_str(), project],
            )
            .unwrap();
        let reach = protocol::ws::SandboxReach {
            model: None,
            effort: None,
            session_uid: uid,
            agent: protocol::agent::AgentKind::Codex,
            place: "E2B".into(),
            move_id: "reach".into(),
            address: format!("http://{}", server.addr),
            headers: Default::default(),
            secret: server.token.to_string(),
        };
        (server, reach)
    }

    /// Turns `server`'s daemon into a sandbox's, its secret the server's token; the session it serves.
    fn sandboxed(server: &LiveServer) -> String {
        let session_uid = protocol::uid::new().unwrap();
        let sandbox = crate::sandbox::Sandbox {
            session_uid: session_uid.clone(),
            secret: server.token.to_string(),
        };
        assert!(server.daemon.sandbox.set(sandbox).is_ok());
        session_uid
    }

    fn hello_as(token: &str, client_name: &str) -> serde_json::Value {
        serde_json::json!({
            "type": "hello",
            "protocol_version": protocol::PROTOCOL_VERSION,
            "token": token,
            "client_name": client_name,
        })
    }

    /// **A sandbox lets its secret in as a new device, with every capability a paired device has (SX1).** A Mac and
    /// an iPhone saying hello with the secret are each minted a device of their own and its token, and each token
    /// comes back as that device; all four acks carry exactly the capabilities of a device paired on this computer,
    /// and name the session the sandbox serves. Must-fail: without the sandbox branch in `authenticate` the secret is
    /// the static token: no device, no token, and fourteen capabilities off.
    #[tokio::test]
    async fn a_sandbox_admits_its_secret_as_a_new_device_with_a_paired_devices_capabilities() {
        let _env = crate::ProcessEnvRead::take();
        let (server, _device) = live_server(protocol::config::Config::default()).await;
        let (_paired_socket, paired) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        assert_eq!(paired["type"], "hello_ack", "{paired}");
        assert!(
            paired.get("sandbox").is_none(),
            "a computer's daemon names no sandbox: {paired}"
        );
        let session_uid = sandboxed(&server);

        let mut acks = Vec::new();
        for client in ["CodeConnect Mac", "CodeConnect"] {
            let (_socket, ack) = server
                .hello_with_frame(hello_as(&server.token, client))
                .await;
            assert_eq!(ack["type"], "hello_ack", "{ack}");
            let token = ack["device_token"]
                .as_str()
                .expect("the secret mints a device token")
                .to_string();
            let (_again_socket, again) = server.hello_with_frame(hello_as(&token, client)).await;
            assert_eq!(
                again["device_id"], ack["device_id"],
                "the token comes back as its device: {again}"
            );
            assert!(
                again.get("device_token").is_none(),
                "a token is minted once: {again}"
            );
            acks.push(ack);
            acks.push(again);
        }
        assert_ne!(
            acks[0]["device_id"], acks[2]["device_id"],
            "the Mac and the iPhone are two devices"
        );
        // GitHub runs at home for a sandbox's session: the sandbox commits, and names no GitHub account.
        let mut expected = paired["capabilities"].clone();
        expected["git_actions"] = serde_json::json!(["commit"]);
        expected
            .as_object_mut()
            .expect("capabilities are an object")
            .remove("github_account");
        for ack in &acks {
            assert_eq!(ack["capabilities"], expected, "{ack}");
            assert_eq!(ack["sandbox"]["session_uid"], session_uid.as_str(), "{ack}");
            assert!(ack.get("peers").is_none());
        }
    }

    /// **A sandbox refuses a pairing code, and a wrong secret, at its address.** Must-fail: without the refusal in
    /// `authenticate`, the code minted here pairs a device.
    #[tokio::test]
    async fn a_sandbox_refuses_a_pairing_code_and_a_wrong_secret() {
        let _env = crate::ProcessEnvRead::take();
        let (server, _device) = live_server(protocol::config::Config::default()).await;
        sandboxed(&server);
        let (code, _) = server.daemon.create_pairing(300).await.unwrap();
        let reply = hello_raw(
            &server,
            serde_json::json!({
                "type": "hello",
                "protocol_version": protocol::PROTOCOL_VERSION,
                "pairing_code": code,
                "client_name": "CodeConnect",
            }),
        )
        .await;
        assert_eq!(reply["code"], "unauthorized", "{reply}");
        let reply = hello_raw(&server, hello_as("not-the-secret", "CodeConnect")).await;
        assert_eq!(reply["code"], "unauthorized", "{reply}");
        assert!(server
            .daemon
            .list_devices()
            .await
            .unwrap()
            .iter()
            .all(|device| device.device_id == "abcd1234"));
    }

    /// **A sandbox serves its own session and refuses every other by name**, and sends no `peers` frame: it is on
    /// no tailnet. Must-fail: without the check, the other session's messages are not refused by the sandbox.
    #[tokio::test]
    async fn a_sandbox_refuses_a_message_for_another_session() {
        let _env = crate::ProcessEnvRead::take();
        let (server, _device) = live_server(protocol::config::Config::default()).await;
        let session_uid = sandboxed(&server);
        let other = protocol::uid::new().unwrap();
        let (mut socket, ack) = server
            .hello_with_frame(hello_as(&server.token, "CodeConnect Mac"))
            .await;
        assert_eq!(ack["type"], "hello_ack", "{ack}");
        socket
            .send(Message::Text(
                serde_json::json!({"type": "ping"}).to_string(),
            ))
            .await
            .unwrap();
        let pong = next_raw(&mut socket, Duration::from_secs(5))
            .await
            .expect("an answer");
        assert_eq!(
            pong["type"], "pong",
            "the ack is followed by no peers frame: {pong}"
        );
        for message in [
            serde_json::json!({"type": "subscribe", "session_id": other}),
            serde_json::json!({"type": "terminal_open", "attachment_id": "t1", "session_id": other, "cols": 80, "rows": 24, "output_credit": 65536}),
            serde_json::json!({"type": "git_action", "request_id": "g1", "session_uid": other, "action": {"kind": "commit", "message": "m"}}),
        ] {
            socket
                .send(Message::Text(message.to_string()))
                .await
                .unwrap();
            let reply = next_json(&mut socket).await.expect("a refusal");
            assert_eq!(reply["code"], "unknown_session", "{message} -> {reply}");
            assert!(
                reply["message"].as_str().unwrap().contains(&session_uid),
                "{reply}"
            );
        }
    }

    // ------------------------------------------- the push compatibility matrix

    /// A sender that is nothing but a mode. Every rule below is decided by the
    /// mode alone, so a fake that has one is a complete stand-in — and one that
    /// could also deliver would let a test pass for the wrong reason.
    struct ModeSender(crate::apns::PushMode);

    impl crate::apns::PushSender for ModeSender {
        fn send(&self, _hint: &crate::apns::PushHint, _excluded: &[String]) {}
        fn mode(&self) -> crate::apns::PushMode {
            self.0
        }
    }

    async fn server_in(mode: crate::apns::PushMode) -> (LiveServer, String) {
        live_server_pushing(
            protocol::config::Config::default(),
            Arc::new(ModeSender(mode)),
        )
        .await
    }

    /// Send one `register_push` and return whatever came back, or `None` when
    /// the daemon accepted it silently — registration is idempotent and
    /// deliberately unacknowledged, so silence is the success case.
    async fn register(
        socket: &mut tokio_tungstenite::WebSocketStream<TcpStream>,
        document: serde_json::Value,
    ) -> Option<serde_json::Value> {
        socket
            .send(Message::Text(document.to_string()))
            .await
            .unwrap();
        next_json_within(socket, Duration::from_millis(400)).await
    }

    fn registration(token: &str, credential: Option<&str>) -> serde_json::Value {
        let mut document = serde_json::json!({
            "type": "register_push",
            "token": token,
            "environment": "production",
        });
        if let Some(credential) = credential {
            document["relay_credential"] = credential.into();
        }
        document
    }

    const A_TOKEN: &str = "aabbccddeeff00112233445566778899aabbccddeeff00112233445566778899";

    /// **The capability table, one-hot in every mode.**
    ///
    /// `push` and `push_relay` answer different questions — "register a bare
    /// token" and "enrol for a credential first" — and a phone that saw both
    /// would do one of them wrongly. The row that carries the compatibility
    /// story is relay's `push = false`: a client that predates minor 14 reads
    /// only that flag, and reading `true` would send it to register a token
    /// with no bearer, producing a device that never rings and says nothing.
    #[tokio::test]
    async fn the_push_capabilities_are_one_hot_and_honest_in_every_mode() {
        for (mode, push, relay, test) in [
            (crate::apns::PushMode::Direct, true, false, true),
            (crate::apns::PushMode::Relay, false, true, true),
            (crate::apns::PushMode::Off, false, false, false),
        ] {
            let (server, _device) = server_in(mode).await;
            let (_socket, ack) = server.hello(protocol::PROTOCOL_VERSION, None).await;
            assert_eq!(ack["type"], "hello_ack", "{mode:?}");
            assert_eq!(ack["protocol_minor"], protocol::PROTOCOL_MINOR, "{mode:?}");
            let capabilities = &ack["capabilities"];
            assert_eq!(capabilities["push"], push, "push in {mode:?}");
            assert_eq!(capabilities["push_relay"], relay, "push_relay in {mode:?}");
            assert_eq!(capabilities["test_push"], test, "test_push in {mode:?}");
            assert!(
                !(capabilities["push"].as_bool().unwrap()
                    && capabilities["push_relay"].as_bool().unwrap()),
                "the two flags are never both true"
            );
        }
    }

    /// A relay daemon has no way to send without a bearer, so a registration
    /// that carries none is refused with a reason rather than filed — the row
    /// would be a phone waiting for a notification nobody will attempt.
    #[tokio::test]
    async fn a_relay_daemon_refuses_a_registration_that_carries_no_credential() {
        let (server, _device) = server_in(crate::apns::PushMode::Relay).await;
        let (mut socket, _) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        let refusal = register(&mut socket, registration(A_TOKEN, None))
            .await
            .expect("a refusal the phone can act on, not silence");
        assert_eq!(refusal["type"], "error");
        assert_eq!(refusal["code"], "push_registration_failed");
        assert!(
            refusal["message"]
                .as_str()
                .unwrap()
                .contains("relay credential"),
            "the message must name what is missing: {refusal}"
        );
        assert!(
            server.store.push_targets().unwrap().is_empty(),
            "nothing may be stored for a registration that was refused"
        );
    }

    /// The same daemon accepts the whole tuple, and stores it whole.
    #[tokio::test]
    async fn a_relay_daemon_stores_the_tuple_a_current_app_sends() {
        let (server, device) = server_in(crate::apns::PushMode::Relay).await;
        let (mut socket, _) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        assert!(
            register(&mut socket, registration(A_TOKEN, Some("a-relay-bearer")))
                .await
                .is_none(),
            "an accepted registration is answered with silence, by design"
        );
        let stored = server.store.push_targets().unwrap();
        assert_eq!(stored.len(), 1);
        assert_eq!(stored[0].device_id, device);
        assert_eq!(stored[0].token, A_TOKEN);
        assert_eq!(stored[0].environment, "production");
        assert_eq!(
            stored[0].credential.as_ref().map(|c| c.expose()),
            Some("a-relay-bearer")
        );
    }

    /// **A frame still carrying the `features` list minor 15 defined is handled
    /// as if it did not.**
    ///
    /// No shipping phone ever sent the key, and this build no longer names it, so
    /// serde ignores it as an unknown field. Asserted against the live handlers
    /// rather than only at the decode, because the handshake `hello`, a second
    /// `hello` down an authenticated socket and `register_push` are three
    /// different arms, and a refusal at any of them would cut a phone off.
    ///
    /// **Mutation:** add `deny_unknown_fields` to `ClientMessage` and the
    /// handshake is refused.
    #[tokio::test]
    async fn a_frame_still_carrying_features_is_handled_as_if_it_did_not() {
        let advertising = serde_json::json!({"agents": ["claude", "codex"]});
        let (server, device) = server_in(crate::apns::PushMode::Direct).await;

        let (mut socket, ack) = server
            .hello_with_frame(hello_frame("device-token-for-tests", advertising.clone()))
            .await;
        assert_eq!(ack["type"], "hello_ack", "the handshake is accepted: {ack}");

        // A second hello, down the socket that is already authenticated, then a
        // ping: the pong is how the test knows the re-hello was consumed.
        socket
            .send(Message::Text(
                hello_frame("device-token-for-tests", advertising.clone()).to_string(),
            ))
            .await
            .unwrap();
        socket
            .send(Message::Text(r#"{"type":"ping"}"#.into()))
            .await
            .unwrap();
        assert_eq!(
            next_json(&mut socket).await.expect("the ping is answered")["type"],
            "pong",
            "the re-hello was consumed without an error"
        );

        let mut registering = registration(A_TOKEN, None);
        registering["features"] = advertising;
        assert!(
            register(&mut socket, registering).await.is_none(),
            "a frame carrying the key is a good registration, not an error"
        );
        let stored = server.store.push_targets().unwrap();
        assert_eq!(stored.len(), 1);
        assert_eq!(stored[0].device_id, device);
        assert_eq!(stored[0].token, A_TOKEN);
    }

    /// The device's `last_seen_at`, as `codeconnect devices` and the Mac's Settings ›
    /// Devices read it.
    fn last_seen(store: &crate::store::Store, device: &str) -> Option<String> {
        store
            .list_devices()
            .unwrap()
            .into_iter()
            .find(|row| row.device_id == device)
            .and_then(|row| row.last_seen_at)
    }

    /// The device's `last_seen_at` once it is later than `after`, waiting up to two
    /// seconds; the last value read when it never is.
    async fn last_seen_after(
        store: &crate::store::Store,
        device: &str,
        after: &str,
    ) -> Option<String> {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
        loop {
            let seen = last_seen(store, device);
            if seen.as_deref().is_some_and(|seen| seen > after)
                || tokio::time::Instant::now() >= deadline
            {
                return seen;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    }

    /// **A connected device is seen at each ping, not only at its hello.** The apps
    /// ping every ten seconds, and each ping is the device reaching this computer,
    /// so its `last_seen_at`, which Settings › Devices shows as "Last seen … ago",
    /// moves with them instead of growing from the hello for as long as the
    /// connection lasts.
    #[tokio::test]
    async fn a_connected_device_is_seen_at_each_ping_and_not_only_at_its_hello() {
        let (server, device) = live_server(protocol::config::Config::default()).await;
        let (mut socket, ack) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        assert_eq!(ack["type"], "hello_ack", "{ack}");
        let at_hello = last_seen(&server.store, &device).expect("the hello stamps the device");

        tokio::time::sleep(Duration::from_millis(20)).await;
        socket
            .send(Message::Text(r#"{"type":"ping"}"#.into()))
            .await
            .unwrap();
        assert_eq!(
            next_json(&mut socket).await.expect("the ping is answered")["type"],
            "pong"
        );
        let seen = last_seen_after(&server.store, &device, &at_hello).await;
        assert!(
            seen.as_deref().is_some_and(|seen| seen > at_hello.as_str()),
            "a ping is the device reaching this computer: still {seen:?}, the hello's {at_hello}"
        );
    }

    /// **A removal that waits holds up nothing else on its connection**: with the run's control gate held, as while its
    /// agent is being stopped, a ping sent after it is answered at once, and the removal's answer comes when it is done.
    #[tokio::test]
    async fn a_ping_is_answered_while_a_removal_waits() {
        let (server, _device) = live_server(protocol::config::Config::default()).await;
        let uid = seed_backlog(&server.daemon, 1);
        server
            .store
            .set_lifecycle(&uid, protocol::event::Lifecycle::Exited)
            .unwrap();
        let (mut socket, ack) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        assert_eq!(ack["type"], "hello_ack", "{ack}");
        let held = server
            .daemon
            .session_control_gate(&uid)
            .await
            .read_owned()
            .await;
        for frame in [
            serde_json::json!({"type": "delete_session", "session_uid": uid}),
            serde_json::json!({"type": "ping"}),
        ] {
            socket.send(Message::Text(frame.to_string())).await.unwrap();
        }
        let first = next_json_within(&mut socket, Duration::from_secs(2)).await;
        drop(held);
        let second = next_json_within(&mut socket, Duration::from_secs(5)).await;
        assert_eq!(first.unwrap()["type"], "pong");
        let second = second.unwrap();
        assert_eq!(second["type"], "delete_session_result", "{second}");
        assert_eq!(second["result"]["status"], "deleted", "{second}");
    }

    /// **A ping is answered while the store's writer is held.** The ping's touch waits
    /// for the writer; its answer does not, because the Kit judges a link by its
    /// answers and drops one silent for thirty seconds. Held here from a plain thread,
    /// the writer delays only the touch, which lands once the writer is free.
    #[tokio::test]
    async fn a_ping_is_answered_while_the_stores_writer_is_held() {
        let (server, device) = live_server(protocol::config::Config::default()).await;
        let (mut socket, ack) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        assert_eq!(ack["type"], "hello_ack", "{ack}");
        let at_hello = last_seen(&server.store, &device).expect("the hello stamps the device");

        let (held_tx, held_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel::<()>();
        let holder = {
            let store = Arc::clone(&server.store);
            std::thread::spawn(move || {
                let _writer = store.hold_writer();
                held_tx.send(()).unwrap();
                let _ = release_rx.recv();
            })
        };
        held_rx.recv().unwrap();
        tokio::time::sleep(Duration::from_millis(20)).await;
        socket
            .send(Message::Text(r#"{"type":"ping"}"#.into()))
            .await
            .unwrap();
        let answer = next_json_within(&mut socket, Duration::from_secs(2)).await;
        release_tx.send(()).unwrap();
        holder.join().unwrap();

        assert_eq!(
            answer.as_ref().map(|reply| reply["type"].clone()),
            Some(serde_json::json!("pong")),
            "the ping's answer waited for the store's writer: {answer:?}"
        );
        let seen = last_seen_after(&server.store, &device, &at_hello).await;
        assert!(
            seen.as_deref().is_some_and(|seen| seen > at_hello.as_str()),
            "the touch lands once the writer is free: still {seen:?}, the hello's {at_hello}"
        );
    }

    /// **A direct daemon accepts the registration an older phone sends** — that
    /// is the whole of the "old app, new daemon" row — and does not write down a
    /// bearer it will never present, even when one is offered.
    #[tokio::test]
    async fn a_direct_daemon_takes_the_token_alone_and_keeps_no_bearer() {
        let (server, _device) = server_in(crate::apns::PushMode::Direct).await;
        let (mut socket, _) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        assert!(register(&mut socket, registration(A_TOKEN, None))
            .await
            .is_none());
        let stored = server.store.push_targets().unwrap();
        assert_eq!(stored.len(), 1);
        assert_eq!(stored[0].credential, None);

        assert!(
            register(&mut socket, registration(A_TOKEN, Some("offered-anyway")))
                .await
                .is_none()
        );
        let stored = server.store.push_targets().unwrap();
        assert_eq!(
            stored[0].credential, None,
            "a bearer this Mac will never present is a secret kept for no reason"
        );
    }

    /// Off refuses both shapes. A registration that cannot be acted on is not a
    /// registration, and storing one would leave the phone believing otherwise.
    #[tokio::test]
    async fn a_daemon_with_push_off_refuses_a_registration_rather_than_filing_one() {
        let (server, _device) = server_in(crate::apns::PushMode::Off).await;
        let (mut socket, _) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        for credential in [None, Some("a-relay-bearer")] {
            let refusal = register(&mut socket, registration(A_TOKEN, credential))
                .await
                .expect("a refusal, not silence");
            assert_eq!(refusal["code"], "push_registration_failed");
        }
        assert!(server.store.push_targets().unwrap().is_empty());
    }

    /// **The bootstrap token has no device row, in any mode.** A push token
    /// belongs to a row so that revoking the device stops its notifications;
    /// accepting one here would create a stream nothing could switch off.
    #[tokio::test]
    async fn a_bootstrap_connection_can_never_register_a_push_token() {
        for mode in [
            crate::apns::PushMode::Direct,
            crate::apns::PushMode::Relay,
            crate::apns::PushMode::Off,
        ] {
            let (server, _device) = server_in(mode).await;
            // No device token: the harness falls back to the static one.
            let (mut socket, ack) = server.hello(protocol::PROTOCOL_VERSION, None).await;
            assert!(
                ack["device_id"].is_null(),
                "a static connection has no device row: {ack}"
            );
            let refusal = register(&mut socket, registration(A_TOKEN, Some("a-relay-bearer")))
                .await
                .expect("a refusal, not silence");
            assert_eq!(refusal["code"], "no_device", "{mode:?}");
            assert!(server.store.push_targets().unwrap().is_empty());
        }
    }

    /// A token that is not a token is refused before it is stored, so the relay
    /// meters one binding per phone rather than one per spelling — and so a row
    /// can never hold something no sender could address.
    #[tokio::test]
    async fn a_malformed_token_is_refused_rather_than_stored() {
        let (server, _device) = server_in(crate::apns::PushMode::Relay).await;
        let (mut socket, _) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        for bad in [
            "",
            "aabb",
            "not-hex-at-all-not-hex-at-all-not-hex",
            &"a".repeat(600),
        ] {
            let refusal = register(&mut socket, registration(bad, Some("bearer")))
                .await
                .expect("a refusal, not silence");
            assert_eq!(refusal["code"], "push_registration_failed", "{bad:?}");
        }
        assert!(server.store.push_targets().unwrap().is_empty());
    }

    /// **The handshake reports the environment the daemon holds**, which is how
    /// a relay-side correction reaches a phone that would otherwise go on
    /// resending the value it first cached. Absent before there is a token to
    /// have an environment for.
    #[tokio::test]
    async fn the_handshake_carries_the_environment_the_daemon_holds() {
        let (server, _device) = server_in(crate::apns::PushMode::Relay).await;
        let (mut socket, ack) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        assert!(
            ack.get("push_environment").is_none(),
            "a daemon holding no token for this device claims no environment: {ack}"
        );

        assert!(
            register(&mut socket, registration(A_TOKEN, Some("a-relay-bearer")))
                .await
                .is_none()
        );

        let (_socket, ack) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        assert_eq!(ack["push_environment"], "production");

        // The relay corrects the binding; the next handshake carries the
        // correction rather than the value the phone first sent. The credential
        // is the one this device registered with, so the CAS matches the row.
        server
            .store
            .set_push_environment(&device_of(&ack), A_TOKEN, Some("a-relay-bearer"), "sandbox")
            .unwrap();
        let (_socket, ack) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        assert_eq!(
            ack["push_environment"], "sandbox",
            "the daemon reports what it holds, not what it was told"
        );
    }

    fn device_of(ack: &serde_json::Value) -> String {
        ack["device_id"]
            .as_str()
            .expect("a paired ack names the device")
            .to_string()
    }

    /// **A read the handshake cannot make is a failed handshake, never a false
    /// `None`.** Absence of `push_environment` is the positive claim "no token
    /// registered", which a phone persists over its own cached tuple — so a
    /// database fault that was reported as absence would make a phone with a
    /// live registration discard it. When the read cannot be substantiated the
    /// ack fails and the connection closes; the phone reconnects.
    ///
    /// The reproduction drops the one column the read needs, which the auth
    /// path does not touch — so authentication still succeeds and the failure is
    /// isolated to exactly the read under test. A reconnect must error rather
    /// than answer with an ack whose `push_environment` is a fabricated `None`,
    /// and a fresh pair must still ack `None` without reading.
    #[tokio::test]
    async fn a_failed_environment_read_fails_the_handshake_rather_than_faking_absence() {
        let (daemon, device_id, store, path) = daemon_with_a_device_pushing(
            protocol::config::Config::default(),
            Arc::new(ModeSender(crate::apns::PushMode::Relay)),
        );
        // A live relay registration for the reconnecting device.
        store
            .set_push_token(&device_id, A_TOKEN, "production", Some("a-relay-bearer"))
            .unwrap();

        // Break the one read `hello_ack` makes, and nothing the auth path uses:
        // `device_by_token_hash` selects no push column, so a reconnect still
        // authenticates and the failure lands on `push_environment_for` alone.
        let raw = rusqlite::Connection::open(&path).unwrap();
        raw.execute("ALTER TABLE devices DROP COLUMN push_environment", [])
            .expect("SQLite drops the column the read needs");
        drop(raw);

        let reconnect = || {
            AuthOutcome::Device(Box::new(crate::store::DeviceRow {
                device_id: device_id.clone(),
                name: "iPhone".into(),
                created_at: protocol::time::now_rfc3339(),
                last_seen_at: None,
                revoked_at: None,
                tailnet_node: None,
                paired_before_nodes: false,
                kind: None,
            }))
        };
        let result = hello_ack(&daemon, reconnect(), true, true).await;
        assert!(
            result.is_err(),
            "a read it could not make must fail the ack, not fabricate absence: {result:?}"
        );

        // And a *fresh pair* never makes the read at all — its row is new and
        // has no token — so it still succeeds with a truthful `None` even while
        // the column is gone. This is what proves the fix distinguishes "known
        // absent" from "could not read" rather than blanket-failing.
        let fresh = AuthOutcome::Paired {
            device_id: "newly-paired".into(),
            device_name: "iPad".into(),
            token: "a-fresh-device-token".into(),
        };
        match hello_ack(&daemon, fresh, true, true).await {
            Ok(ServerMessage::HelloAck {
                push_environment, ..
            }) => assert_eq!(
                push_environment, None,
                "a device just created has no token, so absence here is the truth"
            ),
            other => panic!("a fresh pair reads nothing and must still ack: {other:?}"),
        }
    }

    #[tokio::test]
    async fn a_client_on_a_different_protocol_major_is_refused_not_warned_about() {
        // The defect: a major mismatch logged a warning and then handed the
        // client the full event log and the approval path. The major version is
        // the "can we talk at all" question — a peer on a different one has, by
        // the definition of the number, a different idea of what these messages
        // mean.
        let (server, _) = live_server(protocol::config::Config::default()).await;
        let (mut socket, reply) = server.hello(protocol::PROTOCOL_VERSION + 1, None).await;
        assert_eq!(reply["type"], "error");
        assert_eq!(reply["code"], "protocol_mismatch");
        assert!(
            next_json(&mut socket).await.is_none(),
            "the connection must be closed, not merely complained at"
        );
    }

    #[tokio::test]
    async fn a_client_on_the_current_major_still_gets_in() {
        let (server, _) = live_server(protocol::config::Config::default()).await;
        let (_socket, reply) = server.hello(protocol::PROTOCOL_VERSION, None).await;
        assert_eq!(reply["type"], "hello_ack");
        assert_eq!(reply["protocol_version"], protocol::PROTOCOL_VERSION);
    }

    #[tokio::test]
    async fn the_engine_speaks_major_two_and_refuses_major_one_in_plain_words() {
        // Literal numbers on purpose: this pins the break itself, which the
        // relative tests above cannot see.
        let (server, _) = live_server(protocol::config::Config::default()).await;
        let (_socket, reply) = server.hello(2, None).await;
        assert_eq!(reply["type"], "hello_ack");
        assert_eq!(reply["protocol_version"], 2);
        let (_socket, reply) = server.hello(1, None).await;
        assert_eq!(reply["type"], "error");
        assert_eq!(reply["code"], "protocol_mismatch");
        assert_eq!(
            reply["message"],
            "This computer runs a different version of CodeConnect. Update CodeConnect on both, then try again."
        );
    }

    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn the_ack_names_this_machine_as_its_owner_named_it() {
        // `scutil` is the owner's own view of the name, read independently of
        // the call under test.
        let scutil = std::process::Command::new("/usr/sbin/scutil")
            .args(["--get", "ComputerName"])
            .output()
            .unwrap();
        let computer_name = String::from_utf8(scutil.stdout).unwrap();
        let (server, _) = live_server(protocol::config::Config::default()).await;
        let (_socket, reply) = server.hello(protocol::PROTOCOL_VERSION, None).await;
        assert_eq!(reply["type"], "hello_ack");
        assert_eq!(reply["machine_name"], computer_name.trim_end_matches('\n'));
        assert_eq!(reply["machine_os"], "macos");
    }

    #[cfg(target_os = "linux")]
    #[tokio::test]
    async fn the_ack_names_this_linux_machine_by_its_hostname() {
        // `uname -n` is the system's own view of the name, read independently
        // of the call under test.
        let uname = std::process::Command::new("uname")
            .arg("-n")
            .output()
            .unwrap();
        let hostname = String::from_utf8(uname.stdout).unwrap();
        let (server, _) = live_server(protocol::config::Config::default()).await;
        let (_socket, reply) = server.hello(protocol::PROTOCOL_VERSION, None).await;
        assert_eq!(reply["type"], "hello_ack");
        assert_eq!(reply["machine_name"], hostname.trim_end_matches('\n'));
        assert_eq!(reply["machine_os"], "linux");
    }

    #[tokio::test]
    async fn the_ack_names_this_computers_home_folder() {
        // `HOME` is read here and again by the daemon's hello: no other test may change it in between.
        let _env = crate::ProcessEnvRead::take();
        let home = std::env::var("HOME").unwrap();
        let (server, _) = live_server(protocol::config::Config::default()).await;
        let (_socket, reply) = server.hello(protocol::PROTOCOL_VERSION, None).await;
        assert_eq!(reply["machine_home"], home.as_str(), "{reply}");
    }

    #[tokio::test]
    async fn every_ack_says_which_daemon_this_is() {
        let (server, _) = live_server(protocol::config::Config::default()).await;
        server
            .daemon
            .machine_id
            .set("0123456789abcdef0123456789abcdef".into())
            .unwrap();
        for _ in 0..2 {
            let (_socket, reply) = server.hello(protocol::PROTOCOL_VERSION, None).await;
            assert_eq!(
                reply["machine_id"], "0123456789abcdef0123456789abcdef",
                "{reply}"
            );
        }
    }

    #[tokio::test]
    async fn the_ack_says_this_daemon_answers_claudes_questions() {
        // A phone offers to answer a question only on this word, and a phone
        // that does not see it shows the question read-only.
        let (server, _) = live_server(protocol::config::Config::default()).await;
        let (_socket, reply) = server.hello(protocol::PROTOCOL_VERSION, None).await;
        assert_eq!(reply["capabilities"]["question_card"], true, "{reply}");
    }

    #[tokio::test]
    async fn the_ack_says_this_daemon_answers_claude_cards_only_through_their_hooks() {
        // A phone offers to answer a Claude approval only on this word, and a
        // phone that does not see it shows the approval read-only: an older
        // daemon types answers into whatever prompt is on screen.
        let (server, _) = live_server(protocol::config::Config::default()).await;
        let (_socket, reply) = server.hello(protocol::PROTOCOL_VERSION, None).await;
        assert_eq!(
            reply["capabilities"]["hook_only_approvals"], true,
            "{reply}"
        );
    }

    #[tokio::test]
    async fn the_listener_refuses_connections_past_the_cap() {
        let config = protocol::config::Config {
            ws_max_connections: 2,
            ws_max_per_peer: 2,
            ..Default::default()
        };
        let (server, _) = live_server(config).await;
        let held: Vec<_> = futures_util::future::join_all(
            (0..2).map(|_| server.hello(protocol::PROTOCOL_VERSION, None)),
        )
        .await;
        for (_, reply) in &held {
            assert_eq!(reply["type"], "hello_ack");
        }

        // The third is dropped at accept, before a handshake is attempted.
        let stream = TcpStream::connect(server.addr).await.unwrap();
        let url = format!("ws://{}/", server.addr);
        let refused = tokio::time::timeout(
            Duration::from_secs(5),
            tokio_tungstenite::client_async(&url, stream),
        )
        .await
        .expect("the refusal must be prompt, not a hang");
        assert!(
            refused.is_err(),
            "a connection past the cap must not complete a handshake"
        );

        // And the cap is a ceiling, not a latch.
        drop(held);
        tokio::time::sleep(Duration::from_millis(150)).await;
        let (_socket, reply) = server.hello(protocol::PROTOCOL_VERSION, None).await;
        assert_eq!(reply["type"], "hello_ack", "room must come back");
    }

    #[tokio::test]
    async fn revoking_closes_an_idle_socket_immediately() {
        let _home = redirected_home("ws-revoke-idle-socket");
        // Before the cancellation broadcast, revocation reached a socket only
        // when that socket next did something — a message, or the 30-second
        // keepalive. A phone sitting on a subscription kept receiving the event
        // log for up to half a minute after `codeconnect revoke`.
        let (server, device_id) = live_server(protocol::config::Config::default()).await;
        let (mut socket, reply) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        assert_eq!(reply["type"], "hello_ack");
        assert_eq!(reply["device_id"], device_id);

        server.daemon.revoke(&device_id).await.unwrap();

        // Well inside the 30s keepalive, and the socket sends nothing that
        // would trigger the per-message check. Requiring the explicit `revoked`
        // frame rather than merely a closed socket is what stops this passing
        // for an unrelated disconnect.
        let told = tokio::time::timeout(Duration::from_secs(3), async {
            while let Some(message) = next_json(&mut socket).await {
                if message["code"] == "revoked" {
                    return true;
                }
            }
            false
        })
        .await
        .unwrap_or(false);
        assert!(
            told,
            "an idle revoked connection must be told and closed without waiting for a keepalive"
        );
        assert!(
            next_json(&mut socket).await.is_none(),
            "and the socket must then close"
        );
    }

    #[test]
    fn the_accept_loop_stops_admitting_at_the_global_cap() {
        // The defect: `listener.accept()` spawned unconditionally, so anything
        // that could reach the tailnet port held file descriptors without a
        // ceiling — and the *local* IPC socket, which carries the CLI, lives on
        // the same budget.
        let limiter = Arc::new(ConnectionLimiter::new(3, 3));
        let permits: Vec<_> = (0..3)
            .map(|i| limiter.admit(ip(i)).expect("under the cap"))
            .collect();
        assert_eq!(limiter.live_total(), 3);
        assert!(
            limiter.admit(ip(9)).is_none(),
            "the fourth connection must be refused"
        );

        // And the cap has to be a *ceiling*, not a one-way latch: closing a
        // connection has to make room for the next one.
        drop(permits);
        assert_eq!(limiter.live_total(), 0);
        assert!(limiter.admit(ip(9)).is_some());
    }

    #[test]
    fn one_peer_cannot_consume_everyone_elses_share() {
        // The global cap alone is not enough. Without a per-peer share, one
        // misbehaving client reaches the global limit by itself and every other
        // device — including the phone the operator is holding — is refused.
        let limiter = Arc::new(ConnectionLimiter::new(10, 2));
        let hog: Vec<_> = (0..2)
            .map(|_| limiter.admit(ip(1)).expect("within its share"))
            .collect();
        assert!(
            limiter.admit(ip(1)).is_none(),
            "a third from the same peer must be refused"
        );
        assert!(
            limiter.admit(ip(2)).is_some(),
            "a different peer must still get in"
        );
        drop(hog);
        assert!(limiter.admit(ip(1)).is_some(), "and its share comes back");
    }

    #[test]
    fn released_peers_are_pruned_rather_than_accumulated() {
        // A long-running daemon would otherwise keep one map entry per address
        // that ever connected — a slow leak keyed by something a peer chooses.
        let limiter = Arc::new(ConnectionLimiter::new(64, 8));
        for i in 0..50 {
            drop(limiter.admit(ip(i)).unwrap());
        }
        let live = limiter.live.lock().unwrap();
        assert_eq!(live.total, 0);
        assert!(
            live.by_peer.is_empty(),
            "{} peer entries survived their connections",
            live.by_peer.len()
        );
    }

    #[test]
    fn an_oversized_event_becomes_a_placeholder_that_keeps_its_sequence() {
        // Incoming messages are capped at the frame limit; outgoing ones were
        // not capped at all. `URLSessionWebSocketTask` fails the *connection*
        // rather than the message when one arrives over its 1MB default, so a
        // single oversized event disconnected the phone — which then
        // reconnected, replayed, and hit the same event again. A loop the
        // client could never get past.
        let mut event = marker(
            "01K1B3XQ8ZC0DE5FGH7JKMNPQR",
            "cc-1",
            serde_json::Value::Null,
        );
        event.seq = 77;
        event.kind = EventKind::ToolCall;
        event.payload = serde_json::json!({ "blob": "x".repeat(2 * MAX_CLIENT_MESSAGE_BYTES) });
        let message = ServerMessage::Event { event };
        let raw = serde_json::to_string(&message).unwrap();
        assert!(raw.len() > MAX_CLIENT_MESSAGE_BYTES, "fixture must be huge");

        let sent = oversized_placeholder(&message, raw.len()).unwrap();
        assert!(
            sent.len() <= MAX_CLIENT_MESSAGE_BYTES,
            "the placeholder is {} bytes",
            sent.len()
        );
        let decoded: serde_json::Value = serde_json::from_str(&sent).unwrap();
        // The identity survives, so the client's watermark still advances and
        // the timeline shows a fact rather than a hole.
        assert_eq!(decoded["event"]["seq"], 77);
        assert_eq!(decoded["event"]["kind"], "tool_call");
        assert_eq!(
            decoded["event"]["session_uid"],
            "01K1B3XQ8ZC0DE5FGH7JKMNPQR"
        );
        // The spellings ingest writes and the phone reads
        // (`Event.isTruncated` reads `_codeconnect_truncated`), so the row says
        // its output was too large rather than drawing an empty payload.
        assert_eq!(decoded["event"]["payload"]["_codeconnect_truncated"], true);
        assert_eq!(decoded["event"]["payload"]["_original_bytes"], raw.len());
    }

    #[test]
    fn an_oversized_reply_that_is_not_an_event_says_so() {
        let message = ServerMessage::Error {
            code: "example".into(),
            message: "y".repeat(2 * MAX_CLIENT_MESSAGE_BYTES),
        };
        let raw = serde_json::to_string(&message).unwrap();
        let sent = oversized_placeholder(&message, raw.len()).unwrap();
        assert!(sent.len() <= MAX_CLIENT_MESSAGE_BYTES);
        let decoded: serde_json::Value = serde_json::from_str(&sent).unwrap();
        assert_eq!(decoded["code"], "message_too_large");
    }

    #[test]
    fn resync_marker_is_recognisable_and_carries_no_seq() {
        let marker = resync_marker("01K1B3XQ8ZC0DE5FGH7JKMNPQR", "cc-1", 42);
        assert_eq!(marker.kind, EventKind::Resync);
        assert_eq!(marker.seq, 0, "a marker must not look like a logged fact");
        assert_eq!(marker.payload["skipped"], 42);
        // It has to name the run it interrupts, or a client following two
        // sessions cannot tell which stream just lost its place.
        assert_eq!(marker.session_uid, "01K1B3XQ8ZC0DE5FGH7JKMNPQR");
        assert_eq!(marker.session_id, "cc-1");
    }

    #[test]
    fn an_out_of_order_event_is_a_gap_and_never_a_skip() {
        // The rule this reduces to. Two tasks commit seq 1 and 2 and
        // publish them in the wrong order; the socket used to accept 2 (because
        // `2 > 0`), move its watermark to 2, and then *discard* 1 by the same
        // test — losing a committed fact on that connection with nothing said.
        assert_eq!(live_delivery(1, 0), Live::Deliver);
        assert_eq!(
            live_delivery(2, 0),
            Live::Gap,
            "seq 2 with nothing delivered is a hole, not the next event"
        );
        // Having taken the gap path and replayed, the late 1 is below the
        // watermark and is correctly a no-op rather than a second delivery.
        assert_eq!(live_delivery(1, 2), Live::AlreadySent);
        assert_eq!(live_delivery(2, 2), Live::AlreadySent);
        assert_eq!(live_delivery(3, 2), Live::Deliver);
        // A client that subscribed from a watermark ahead of the log is never
        // told about events it claims to have; that is a drop, not a resync
        // loop.
        assert_eq!(live_delivery(5, 1_000), Live::AlreadySent);
    }

    #[test]
    fn a_gap_marker_says_what_was_expected_and_what_arrived() {
        let mut event = resync_marker("01K1B3XQ8ZC0DE5FGH7JKMNPQR", "cc-1", 0);
        event.seq = 9;
        let marker = gap_marker(&event, 4);
        assert_eq!(marker.kind, EventKind::Resync);
        assert_eq!(marker.seq, 0, "a marker must not look like a logged fact");
        assert_eq!(marker.payload["expected_seq"], 5);
        assert_eq!(marker.payload["received_seq"], 9);
        assert_eq!(marker.payload["skipped"], 4);
        assert_eq!(marker.session_uid, "01K1B3XQ8ZC0DE5FGH7JKMNPQR");
    }

    #[test]
    fn an_escape_heavy_diff_still_fits_one_frame() {
        // The pathological shape: a diff that is almost entirely newlines, so
        // JSON escaping doubles it. At the 512KB content cap that
        // encodes to ~1MB — past the frame limit — and must be shrunk.
        let nasty = "\n".repeat(protocol::ws::MAX_DIFF_BYTES);
        let (text, truncated) = fit_diff_in_a_frame(nasty, true, 0);
        let encoded = serde_json::to_string(&text).unwrap().len();
        assert!(
            encoded <= MAX_CLIENT_MESSAGE_BYTES,
            "{encoded} bytes still exceeds the frame limit"
        );
        assert!(truncated);
        assert!(text.contains("truncated"));
    }

    #[test]
    fn an_ordinary_diff_is_passed_through_untouched() {
        let diff = "diff --git a/x b/x\n+one\n-two\n".to_string();
        let (text, truncated) = fit_diff_in_a_frame(diff.clone(), false, 0);
        assert_eq!(text, diff, "a small diff must not be rewritten");
        assert!(!truncated);
        // An already-truncated small diff keeps saying so.
        assert!(fit_diff_in_a_frame(diff, true, 0).1);
    }

    /// **A diff with the most files and the largest diff still fits one frame**: a
    /// thousand deep, escape-heavy paths are cut to the files' budget and say so, and
    /// the diff fits beside them, so the whole message stays under the frame limit.
    #[test]
    fn a_diff_with_many_deep_paths_still_fits_one_frame() {
        let deep = |n: usize| protocol::ws::DiffFile {
            path: format!("{}/{n}", "\\\"/".repeat(400)),
            old_path: Some("\n".repeat(400)),
            status: protocol::ws::DiffFileStatus::Renamed,
            added: Some(u64::MAX),
            removed: Some(u64::MAX),
            binary: false,
        };
        let many: Vec<_> = (0..protocol::ws::MAX_DIFF_FILES).map(deep).collect();
        let (files, cut) = fit_files_in_a_frame(Some(many.clone()), false);
        assert!(cut, "a list past its budget says it was cut");
        assert!(encoded_len(&files) <= FILES_FRAME_BUDGET);
        let kept = files.as_ref().unwrap().len();
        assert!(
            encoded_len(&many[..=kept]) > FILES_FRAME_BUDGET,
            "the longest prefix that fits is kept, not fewer: {kept}"
        );
        let (unified, _) = fit_diff_in_a_frame(
            "\n".repeat(protocol::ws::MAX_DIFF_BYTES),
            true,
            encoded_len(&files),
        );
        let message = ServerMessage::Diff {
            session_id: "s".repeat(64),
            unified,
            truncated: true,
            captured_at: protocol::time::now_rfc3339(),
            note: Some("n".repeat(200)),
            files,
            files_truncated: cut,
        };
        let encoded = serde_json::to_string(&message).unwrap().len();
        assert!(encoded <= MAX_CLIENT_MESSAGE_BYTES, "{encoded} bytes");

        let few = vec![deep(1)];
        assert_eq!(
            fit_files_in_a_frame(Some(few.clone()), false),
            (Some(few), false),
            "a list inside its budget passes untouched"
        );
        assert_eq!(fit_files_in_a_frame(None, false), (None, false));
    }

    #[test]
    fn an_empty_diff_survives_the_fitting() {
        let (text, truncated) = fit_diff_in_a_frame(String::new(), false, 0);
        assert_eq!(text, "");
        assert!(!truncated);
    }

    #[test]
    fn multibyte_content_is_never_split_mid_character() {
        // Emoji are 4 bytes and escape to 12; the shrink loop must still land
        // on a character boundary or `String::truncate` panics.
        let nasty = "🔥".repeat(protocol::ws::MAX_DIFF_BYTES / 4);
        let (text, _) = fit_diff_in_a_frame(nasty, true, 0);
        assert!(text.is_char_boundary(0));
        assert!(
            serde_json::to_string(&text).unwrap().len() <= MAX_CLIENT_MESSAGE_BYTES,
            "still too large"
        );
    }

    #[test]
    fn only_a_tls_record_looks_like_tls() {
        // 0x16 is the TLS handshake content type.
        assert!(is_tls_hello(0x16));
        // Every HTTP method a WebSocket upgrade could start with.
        for method in ["GET ", "POST", "HEAD", "OPTI", "PUT ", "CONN"] {
            assert!(
                !is_tls_hello(method.as_bytes()[0]),
                "{method} must not be read as TLS"
            );
        }
        assert!(!is_tls_hello(b'\n'));
        assert!(!is_tls_hello(0x00));
    }

    // --------------------------------------------------------------- backlog

    /// Put one session and `events` facts under it into the store, and answer
    /// with the uid.
    ///
    /// One transaction for the lot, because the replay test below needs tens of
    /// thousands of them and a commit each would cost more than the replay it is
    /// timing. The batch drops the facts of a session it cannot find, so the run's
    /// row goes in first, as the engine writes one, and a full count proves the
    /// seeding worked.
    fn seed_backlog(daemon: &Arc<Daemon>, events: usize) -> String {
        use protocol::event::{Lifecycle, PendingEvent};

        let uid = protocol::uid::new().expect("mint a uid");
        let now = protocol::time::now_rfc3339();
        let row = crate::store::SessionRow {
            session_uid: uid.clone(),
            session_id: "cc-backlog".into(),
            cwd: "/tmp".into(),
            claude_session_id: None,
            transcript_path: None,
            lifecycle: Lifecycle::Live,
            created_at: now.clone(),
            updated_at: now.clone(),
            agent: protocol::agent::AgentKind::Claude,
            codex_thread_id: None,
        };
        assert_eq!(
            daemon.store.begin_run(&row, &uid, None, None).unwrap(),
            None
        );
        let pendings: Vec<PendingEvent> = (0..events)
            .map(|n| PendingEvent {
                session_uid: uid.clone(),
                session_id: "cc-backlog".into(),
                ts: now.clone(),
                kind: EventKind::ToolCall,
                payload: serde_json::json!({ "n": n }),
                source: Source::Daemon,
                source_event_id: None,
                turn_id: None,
                item_id: None,
            })
            .collect();
        let written = daemon
            .store
            .append_batch(&pendings)
            .expect("the backlog is written");
        assert_eq!(written.len(), events, "every seeded event landed");
        uid
    }

    /// The seq of every `event` frame the sink has collected, in order.
    fn replayed_seqs(sink: &CollectSink) -> Vec<u64> {
        sink.0
            .iter()
            .filter_map(|message| match message {
                ServerMessage::Event { event } => Some(event.seq),
                _ => None,
            })
            .collect()
    }

    /// A replay is a state the loop steps through: one unit of work per step,
    /// and an empty page is what ends it.
    ///
    /// The unit here is deliberately "one event *or* one page read", not "one
    /// event", and both are asserted. A step that read a page and then sent its
    /// first event would still look like one event per step from the outside, and
    /// would put an unbounded store read in front of every other arm on the pass
    /// that started a replay — which is a smaller version of the defect the whole
    /// mechanism exists to remove. Counting the frames after the *first* step,
    /// where there are none, is what catches that.
    ///
    /// Driven at [`Backlog`] rather than over a socket because what is under test
    /// is the arithmetic of stepping: a live connection would have to be raced to
    /// observe a single step, and the race would be what the test proved.
    #[tokio::test]
    async fn a_replay_steps_one_event_at_a_time_and_ends_on_an_empty_page() {
        let (daemon, _device) = daemon_with_a_device();
        let uid = seed_backlog(&daemon, 3);
        let mut sink = CollectSink::default();
        let mut watermarks: HashMap<String, u64> = HashMap::new();
        watermarks.insert(uid.clone(), 0);
        let mut backlog = Backlog::default();
        backlog.begin(uid.clone());
        assert!(backlog.in_progress(), "the replay is queued");

        // The first step reads the page and sends nothing.
        backlog
            .step(&daemon, &mut sink, &mut watermarks, None)
            .await
            .unwrap();
        assert!(
            replayed_seqs(&sink).is_empty(),
            "the store read and the send must be separate steps, got {:?}",
            replayed_seqs(&sink)
        );

        // Then one event per step, and the watermark moves with it.
        for seq in 1..=3u64 {
            backlog
                .step(&daemon, &mut sink, &mut watermarks, None)
                .await
                .unwrap();
            assert_eq!(
                replayed_seqs(&sink),
                (1..=seq).collect::<Vec<_>>(),
                "a step sent more than the one event it owed"
            );
            assert_eq!(watermarks[&uid], seq, "the watermark follows the send");
        }

        // The page is spent: one more step reads, comes back empty, and the
        // session is done.
        assert!(backlog.in_progress(), "the session is not finished yet");
        backlog
            .step(&daemon, &mut sink, &mut watermarks, None)
            .await
            .unwrap();
        assert!(!backlog.in_progress(), "an empty page ends that session");
        assert_eq!(
            replayed_seqs(&sink),
            vec![1, 2, 3],
            "and nothing was sent twice"
        );

        // And a step with nothing queued is a no-op rather than a panic: the arm
        // is guarded by `in_progress`, but the guard and the step are two
        // separate lines and only one of them is under this test.
        backlog
            .step(&daemon, &mut sink, &mut watermarks, None)
            .await
            .unwrap();
        assert_eq!(replayed_seqs(&sink), vec![1, 2, 3]);
    }

    /// An event the live arm carried while a replay was pending is skipped by the
    /// replay rather than sent a second time.
    ///
    /// This is what makes stepping safe at all. The live arm delivers only the
    /// exact successor, so an event it delivers mid-replay is in order — and the
    /// watermark it moves is what the replay's page is filtered against on every
    /// subsequent step. Without the filter the phone would see the same seq
    /// twice, which for an event log is a fact that appears to have happened
    /// twice.
    ///
    /// The watermark is moved *between* steps with the page already in hand,
    /// which is precisely the window stepping opens and the old inline replay did
    /// not have.
    #[tokio::test]
    async fn a_replayed_event_the_live_arm_already_carried_is_skipped_not_doubled() {
        let (daemon, _device) = daemon_with_a_device();
        let uid = seed_backlog(&daemon, 3);
        let mut sink = CollectSink::default();
        let mut watermarks: HashMap<String, u64> = HashMap::new();
        watermarks.insert(uid.clone(), 0);
        let mut backlog = Backlog::default();
        backlog.begin(uid.clone());

        // The page is read while the watermark is still 0, so it holds 1, 2, 3.
        backlog
            .step(&daemon, &mut sink, &mut watermarks, None)
            .await
            .unwrap();
        // The live arm then delivers 1 and 2 on this connection.
        watermarks.insert(uid.clone(), 2);

        // Two steps to walk past them, sending nothing.
        for _ in 0..2 {
            backlog
                .step(&daemon, &mut sink, &mut watermarks, None)
                .await
                .unwrap();
            assert!(
                replayed_seqs(&sink).is_empty(),
                "an event the live arm already sent was replayed on top of it, got {:?}",
                replayed_seqs(&sink)
            );
        }

        // And 3, which the live arm did not carry, is still sent.
        backlog
            .step(&daemon, &mut sink, &mut watermarks, None)
            .await
            .unwrap();
        assert_eq!(replayed_seqs(&sink), vec![3], "the tail must still arrive");
    }

    /// Asking again for the session already being paged out throws away the page
    /// read against the watermark that has just moved.
    ///
    /// A phone may subscribe from seq 900, then re-subscribe from 100 — a fresh
    /// install replaying a session it has lost, say. The second `subscribe` moves
    /// the watermark backwards, and a page buffered from the first holds only
    /// events above 900: every one of them passes `seq > watermark`, so 101..900
    /// would be skipped in silence and the phone would be told nothing. Discarding
    /// costs one store read, which is the cheapest possible way to be right.
    ///
    /// Shaped as two `begin`s around one page read, because that is the only
    /// order in which the stale page exists: a `begin` before the read has
    /// nothing to discard, and one after the page is spent discards nothing.
    #[tokio::test]
    async fn re_subscribing_from_further_back_discards_the_page_it_had_read() {
        let (daemon, _device) = daemon_with_a_device();
        let uid = seed_backlog(&daemon, 4);
        let mut sink = CollectSink::default();
        let mut watermarks: HashMap<String, u64> = HashMap::new();
        // Subscribed from the tail: the page read below holds nothing but 4.
        watermarks.insert(uid.clone(), 3);
        let mut backlog = Backlog::default();
        backlog.begin(uid.clone());
        backlog
            .step(&daemon, &mut sink, &mut watermarks, None)
            .await
            .unwrap();

        // Re-subscribed from the start, exactly as `handle_message` does it.
        watermarks.insert(uid.clone(), 0);
        backlog.begin(uid.clone());

        // Stepped to exhaustion. Bounded, so a replay that never ends fails here
        // rather than hanging the suite.
        for _ in 0..64 {
            if !backlog.in_progress() {
                break;
            }
            backlog
                .step(&daemon, &mut sink, &mut watermarks, None)
                .await
                .unwrap();
        }
        assert!(!backlog.in_progress(), "the replay must finish");
        assert_eq!(
            replayed_seqs(&sink),
            vec![1, 2, 3, 4],
            "a page read against the old watermark skipped everything below it"
        );
    }

    /// Deleting a session drops the replay it had queued, rather than leaving one
    /// to be handed to whatever subscribes next.
    ///
    /// `Backlog::step` refuses to page to a watermark that is not there, which
    /// covers the case where nothing re-subscribes. It does not cover the one
    /// where something does: a `subscribe` landing before the next step would
    /// find the session still queued, `begin` would treat it as already asked
    /// for, and the new subscription would inherit a page read against the run
    /// that was deleted.
    #[tokio::test]
    async fn a_deleted_subscription_drops_the_replay_it_had_queued() {
        let (daemon, _device) = daemon_with_a_device();
        let uid = seed_backlog(&daemon, 3);
        let mut sink = CollectSink::default();
        let mut watermarks: HashMap<String, u64> = HashMap::new();
        watermarks.insert(uid.clone(), 0);
        let mut backlog = Backlog::default();
        backlog.begin(uid.clone());
        backlog
            .step(&daemon, &mut sink, &mut watermarks, None)
            .await
            .unwrap();

        backlog.drop_session(&uid);
        assert!(
            !backlog.in_progress() && !backlog.replaying(&uid),
            "the deleted session's replay must be gone, not merely unreachable"
        );

        // And a fresh subscription gets a replay of its own, from its own
        // watermark, rather than the page the deleted one had in hand.
        watermarks.insert(uid.clone(), 0);
        backlog.begin(uid.clone());
        for _ in 0..64 {
            if !backlog.in_progress() {
                break;
            }
            backlog
                .step(&daemon, &mut sink, &mut watermarks, None)
                .await
                .unwrap();
        }
        assert_eq!(
            replayed_seqs(&sink),
            vec![1, 2, 3],
            "the new subscription must get the whole log once"
        );
    }

    /// A gap is announced once, and never for a hole the replay it already
    /// started is on its way to fill.
    ///
    /// `gap_marker` says a specific thing — the *daemon* published out of order,
    /// as opposed to a client that fell behind — and while a session's backlog is
    /// still being paged out, a seq above the successor says nothing about
    /// publish order at all: it is the replay not having reached it yet. Sending
    /// the marker there would assert something unknown, and would announce one
    /// hole twice.
    ///
    /// Both halves are needed, and the second is what stops the first from being
    /// satisfied by a daemon that never announces anything. **They need opposite
    /// treatment, because only one of the two states is observable from the
    /// client.**
    ///
    /// "A replay is running" is observable, and cheaply: a replayed event has
    /// arrived and 19,999 have not, so publishing on the first one lands inside
    /// the replay with most of a second of margin. No barrier is needed for that
    /// direction — the margin *is* the barrier.
    ///
    /// "A replay has ended" is not observable at all. Receiving the last backlog
    /// event is not it: [`Backlog::step`] ends a replay on the empty page read
    /// that comes *after* the last event, a store round trip later, and a publish
    /// landing in that window is correctly suppressed. There is no frame that
    /// says the replay is over. So the second half waits for the *state* by
    /// asking again — publish, look briefly, publish again — rather than for a
    /// moment by timing, and a single publish there is exactly the flake it
    /// replaces: the test failed precisely when the rule worked.
    ///
    /// The retry is bounded overall, so a suppression that never lifts fails here
    /// on its own assertion instead of retrying for ever.
    #[tokio::test]
    async fn a_gap_is_not_announced_while_that_sessions_replay_is_pending() {
        // Tens of thousands of frames go over a real socket below, and
        // `a_write_the_peer_never_takes_is_given_up_on` shortens the write
        // deadline process-wide to 200ms. A test that writes this many frames
        // must not run beside it.
        let _serial = write_deadline_guard().await;
        /// Long enough that a publish sent after the first replayed event is
        /// still comfortably inside the replay: measured above at some 30µs an
        /// event, so this is most of a second of paging.
        const PENDING_REPLAY_EVENTS: usize = 20_000;
        /// Far above anything the store holds, so `live_delivery` can only read
        /// it as a gap.
        const FAR_AHEAD: u64 = 9_000_000;

        let (server, _device_id) = live_server(protocol::config::Config::default()).await;
        let uid = seed_backlog(&server.daemon, PENDING_REPLAY_EVENTS);
        let (mut socket, reply) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        assert_eq!(reply["type"], "hello_ack");

        let out_of_order = Event {
            seq: FAR_AHEAD,
            session_uid: uid.clone(),
            session_id: "cc-backlog".into(),
            ts: protocol::time::now_rfc3339(),
            kind: EventKind::ToolCall,
            payload: serde_json::Value::Null,
            source: Source::Daemon,
            source_event_id: None,
            turn_id: None,
            item_id: None,
        };

        socket
            .send(Message::Text(
                serde_json::json!({
                    "type": "subscribe",
                    "session_id": uid,
                    "after_seq": 0,
                })
                .to_string(),
            ))
            .await
            .unwrap();

        let is_marker = |message: &serde_json::Value| {
            message["type"] == "event" && message["event"]["kind"] == "resync"
        };
        let mut published = false;
        let mut markers_during = 0usize;
        let deadline = tokio::time::Instant::now() + Duration::from_secs(60);
        while tokio::time::Instant::now() < deadline {
            let Some(message) = next_json(&mut socket).await else {
                break;
            };
            if is_marker(&message) {
                markers_during += 1;
                continue;
            }
            let Some(seq) = message["event"]["seq"].as_u64() else {
                continue;
            };
            // The first replayed event proves the replay is running; the publish
            // then lands with thousands still to go.
            if !published {
                published = true;
                server.daemon.events_tx.send(out_of_order.clone()).unwrap();
            }
            if seq as usize == PENDING_REPLAY_EVENTS {
                break;
            }
        }
        assert!(published, "the replay must have sent something");
        assert_eq!(
            markers_during, 0,
            "a hole the pending replay was already on its way to fill was \
             announced as the daemon publishing out of order"
        );

        // And once no replay is pending the same publish is announced, so the
        // silence above is the rule and not a marker path that never fires.
        // Asked again rather than asked once, because nothing on the wire says
        // when the replay ended: a publish that lands in the window between the
        // last replayed event and the empty page read that follows it is
        // suppressed, correctly, and a test that published only there would sit
        // out its read waiting for a marker its own subject had prevented.
        let mut announced = false;
        let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
        while tokio::time::Instant::now() < deadline && !announced {
            server
                .daemon
                .events_tx
                .send(out_of_order.clone())
                .expect("the connection is still reading the broadcast");
            while let Some(message) =
                next_json_within(&mut socket, Duration::from_millis(200)).await
            {
                if is_marker(&message) {
                    announced = true;
                    break;
                }
            }
        }
        assert!(
            announced,
            "a gap with no replay pending must still be announced"
        );
    }

    // --------------------------------------------------------------- history

    /// Ask for one earlier page over a live socket, and collect what it sends:
    /// the seq of every event frame up to the page's `history_end`, and that end.
    async fn history_page(
        socket: &mut tokio_tungstenite::WebSocketStream<TcpStream>,
        session_id: &str,
        before_seq: u64,
        limit: u32,
        request_id: &str,
    ) -> (Vec<u64>, serde_json::Value) {
        socket
            .send(Message::Text(
                serde_json::json!({
                    "type": "history",
                    "session_id": session_id,
                    "before_seq": before_seq,
                    "limit": limit,
                    "request_id": request_id,
                })
                .to_string(),
            ))
            .await
            .unwrap();
        let mut seqs = Vec::new();
        loop {
            let message = next_json(socket).await.expect("the connection stays open");
            match message["type"].as_str() {
                Some("event") => seqs.push(message["event"]["seq"].as_u64().unwrap()),
                Some("history_end") => return (seqs, message),
                _ => panic!("a history page sends events and then its end, got {message}"),
            }
        }
    }

    /// **An earlier page is the newest `limit` events below `before_seq`, oldest
    /// first, and then exactly one `history_end`** — at every edge a phone can
    /// reach: the cap, the head of the log, past the tail, an empty run, and a
    /// run the daemon does not know.
    #[tokio::test]
    async fn a_history_page_is_the_newest_events_below_the_mark_then_its_end() {
        let (server, _device_id) = live_server(protocol::config::Config::default()).await;
        let uid = seed_backlog(&server.daemon, 600);
        let empty = seed_backlog(&server.daemon, 0);
        let (mut socket, reply) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        assert_eq!(reply["type"], "hello_ack");
        assert_eq!(reply["capabilities"]["history_pages"], true);

        // A limit above 500 is served as 500.
        let (seqs, end) = history_page(&mut socket, &uid, 601, 1000, "h1").await;
        assert_eq!(seqs, (101..=600).collect::<Vec<u64>>());
        assert_eq!(end["session_id"], uid.as_str());
        assert_eq!(end["request_id"], "h1");
        assert_eq!(end["before_seq"], 601);
        assert_eq!(end["first_seq"], 101);
        assert!(end.get("error").is_none(), "{end}");

        // The next page down, as a phone pages.
        let (seqs, end) = history_page(&mut socket, &uid, 101, 500, "h2").await;
        assert_eq!(seqs, (1..=100).collect::<Vec<u64>>());
        assert_eq!(end["first_seq"], 1);

        // Nothing is below seq 1, and nothing is below 0.
        for before in [1u64, 0] {
            let (seqs, end) = history_page(&mut socket, &uid, before, 500, "h3").await;
            assert!(seqs.is_empty(), "{seqs:?}");
            assert_eq!(end["first_seq"], before);
            assert!(end.get("error").is_none(), "{end}");
        }

        // Past the tail is the tail, however far past.
        for before in [700u64, u64::MAX] {
            let (seqs, end) = history_page(&mut socket, &uid, before, 3, "h4").await;
            assert_eq!(seqs, vec![598, 599, 600]);
            assert_eq!(end["first_seq"], 598);
            assert_eq!(end["before_seq"], before);
        }

        // A run with no events ends at once, at the mark it was asked about.
        let (seqs, end) = history_page(&mut socket, &empty, 10, 500, "h5").await;
        assert!(seqs.is_empty());
        assert_eq!(end["first_seq"], 10);
        assert!(end.get("error").is_none(), "{end}");

        // A run nobody knows is still answered, with the reason.
        let (seqs, end) =
            history_page(&mut socket, "01K1B3XQ8ZC0DE5FGH7JKMNPQZ", 10, 500, "h6").await;
        assert!(seqs.is_empty());
        assert_eq!(end["request_id"], "h6");
        assert_eq!(end["first_seq"], 10);
        assert!(
            end["error"].as_str().is_some_and(|e| !e.is_empty()),
            "{end}"
        );
    }

    /// A live event for a subscribed run, as `Daemon::ingest` would broadcast it.
    fn live_event(uid: &str, seq: u64) -> Event {
        Event {
            seq,
            session_uid: uid.to_string(),
            session_id: "cc-backlog".into(),
            ts: protocol::time::now_rfc3339(),
            kind: EventKind::ToolCall,
            payload: serde_json::json!({ "live": seq }),
            source: Source::Daemon,
            source_event_id: None,
            turn_id: None,
            item_id: None,
        }
    }

    /// **A page does not hold live delivery back for its whole length.** A live
    /// event published while a 500-event page is being sent reaches the phone
    /// before that page's end — so it was interleaved with the page rather than
    /// queued behind it.
    #[tokio::test]
    async fn live_events_keep_flowing_while_a_page_is_served() {
        let (server, _device_id) = live_server(protocol::config::Config::default()).await;
        let uid = seed_backlog(&server.daemon, 1000);
        let (mut socket, reply) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        assert_eq!(reply["type"], "hello_ack");
        // Subscribed at the tail, so nothing is replayed and the next live seq is
        // 1001.
        socket
            .send(Message::Text(
                serde_json::json!({"type": "subscribe", "session_id": uid, "after_seq": 1000})
                    .to_string(),
            ))
            .await
            .unwrap();
        socket
            .send(Message::Text(
                serde_json::json!({
                    "type": "history", "session_id": uid, "before_seq": 1001,
                    "limit": 500, "request_id": "live",
                })
                .to_string(),
            ))
            .await
            .unwrap();

        let mut page_before_live = None;
        let mut page = Vec::new();
        loop {
            let message = next_json(&mut socket)
                .await
                .expect("the connection stays open");
            match message["type"].as_str() {
                Some("event") => {
                    let seq = message["event"]["seq"].as_u64().unwrap();
                    if seq == 1001 {
                        page_before_live = Some(page.len());
                        continue;
                    }
                    // The first page frame proves the page is being served; the
                    // live event is published with most of it still to go.
                    if page.is_empty() {
                        server
                            .daemon
                            .events_tx
                            .send(live_event(&uid, 1001))
                            .unwrap();
                    }
                    page.push(seq);
                }
                Some("history_end") => break,
                _ => panic!("unexpected frame {message}"),
            }
        }
        assert_eq!(page, (501..=1000).collect::<Vec<u64>>());
        let sent_first = page_before_live
            .expect("the live event must arrive before the page's end, not after it");
        assert!(
            sent_first < 500,
            "the live event waited for the whole page: {sent_first} page events went first"
        );
    }

    /// **A page moves no watermark and tells the push gate nothing.** A device
    /// handed a whole page is still not counted as having seen any of it, and a
    /// subscription's watermark stays where `subscribe` and the replay put it: the
    /// next live seq is delivered as the successor rather than announced as a gap.
    #[tokio::test]
    async fn a_page_moves_no_watermark_and_records_no_delivery() {
        let (server, _device_id) = live_server(protocol::config::Config::default()).await;
        let uid = seed_backlog(&server.daemon, 600);
        let (mut socket, _) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;

        // Unsubscribed: a page of 101..600 to this device, and the gate still
        // rings it for every one of them.
        let (seqs, _) = history_page(&mut socket, &uid, 601, 500, "unsubscribed").await;
        assert_eq!(seqs, (101..=600).collect::<Vec<u64>>());
        let ticket = server.daemon.push_gate.admit_turn_end(&uid);
        let excluded = server
            .daemon
            .push_gate
            .exclusions_if_valid(&uid, ticket, false, 101)
            .expect("the ticket is current");
        assert!(
            excluded.is_empty(),
            "a page was counted as delivery: {excluded:?}"
        );

        // Subscribed at 300: the replay sends 301..600 and moves the watermark.
        socket
            .send(Message::Text(
                serde_json::json!({"type": "subscribe", "session_id": uid, "after_seq": 300})
                    .to_string(),
            ))
            .await
            .unwrap();
        let mut replayed = Vec::new();
        while replayed.last() != Some(&600) {
            let message = next_json(&mut socket).await.unwrap();
            replayed.push(message["event"]["seq"].as_u64().unwrap());
        }
        assert_eq!(replayed, (301..=600).collect::<Vec<u64>>());

        // A page below it, and then the next live seq is still the successor.
        let (seqs, _) = history_page(&mut socket, &uid, 301, 500, "below").await;
        assert_eq!(seqs, (1..=300).collect::<Vec<u64>>());
        server.daemon.events_tx.send(live_event(&uid, 601)).unwrap();
        let message = next_json(&mut socket).await.unwrap();
        assert_eq!(
            message["event"]["seq"], 601,
            "a page moved the watermark, so the next live event was not the successor: {message}"
        );
    }

    /// **Removing a run while its page is being sent ends the page with the
    /// reason**, rather than leaving the phone waiting on an end that never
    /// comes or reading a short page as complete.
    #[tokio::test]
    async fn a_page_cut_short_by_removing_its_session_ends_with_an_error() {
        let (daemon, _device) = daemon_with_a_device();
        let uid = seed_backlog(&daemon, 10);
        daemon
            .store
            .set_lifecycle(&uid, protocol::event::Lifecycle::Exited)
            .unwrap();

        let mut sink = CollectSink::default();
        let mut watermarks: HashMap<String, u64> = HashMap::new();
        let mut backlog = Backlog::default();
        let mut history = History::default();
        let ask = |request_id: &str| ClientMessage::History {
            session_id: uid.clone(),
            before_seq: 11,
            limit: 500,
            request_id: request_id.into(),
            skip_cut: false,
        };
        for request_id in ["cut", "queued"] {
            handle_message(
                &daemon,
                &mut sink,
                &mut watermarks,
                &mut backlog,
                &mut history,
                None,
                AnsweredOn::Iphone,
                1,
                ask(request_id),
            )
            .await
            .unwrap();
        }
        // The page is read, and its first two events are sent.
        for _ in 0..3 {
            history.step(&daemon, &mut sink).await.unwrap();
        }
        let removed = remove(&daemon, uid.clone()).await;
        forget_removed(&removed, &mut watermarks, &mut backlog, &mut history);
        send(&mut sink, &removed).await.unwrap();
        for _ in 0..8 {
            if !history.in_progress() {
                break;
            }
            history.step(&daemon, &mut sink).await.unwrap();
        }
        assert!(!history.in_progress(), "both requests must be answered");

        let frames: Vec<serde_json::Value> = sink
            .0
            .iter()
            .map(|message| serde_json::to_value(message).unwrap())
            .collect();
        assert_eq!(frames[0]["event"]["seq"], 1);
        assert_eq!(frames[1]["event"]["seq"], 2);
        assert_eq!(frames[2]["type"], "delete_session_result");
        assert_eq!(frames[2]["result"]["status"], "deleted", "{}", frames[2]);
        let ends: Vec<&serde_json::Value> = frames
            .iter()
            .filter(|frame| frame["type"] == "history_end")
            .collect();
        assert_eq!(ends.len(), 2, "{frames:?}");
        assert_eq!(ends[0]["request_id"], "cut");
        assert_eq!(ends[0]["first_seq"], 1);
        assert!(ends[0]["error"].is_string(), "{}", ends[0]);
        assert_eq!(ends[1]["request_id"], "queued");
        assert!(ends[1]["error"].is_string(), "{}", ends[1]);
        assert_eq!(frames.len(), 5, "nothing else was sent: {frames:?}");
    }

    /// **A page of a run another connection removes ends with the reason**,
    /// whether the removal lands before the page is read — where an empty page
    /// would otherwise read as the head of the log — or while it is being sent.
    #[tokio::test]
    async fn a_page_of_a_session_removed_elsewhere_ends_with_an_error() {
        let (daemon, _device) = daemon_with_a_device();
        let mut sink = CollectSink::default();
        let mut watermarks: HashMap<String, u64> = HashMap::new();
        let mut backlog = Backlog::default();
        let mut history = History::default();

        for (removed_after_steps, request_id) in [(0usize, "before-read"), (2, "mid-page")] {
            let uid = seed_backlog(&daemon, 10);
            daemon
                .store
                .set_lifecycle(&uid, protocol::event::Lifecycle::Exited)
                .unwrap();
            handle_message(
                &daemon,
                &mut sink,
                &mut watermarks,
                &mut backlog,
                &mut history,
                None,
                AnsweredOn::Iphone,
                1,
                ClientMessage::History {
                    session_id: uid.clone(),
                    before_seq: 11,
                    limit: 500,
                    request_id: request_id.into(),
                    skip_cut: false,
                },
            )
            .await
            .unwrap();
            for _ in 0..removed_after_steps {
                history.step(&daemon, &mut sink).await.unwrap();
            }
            let deleted = serde_json::to_value(remove(&daemon, uid.clone()).await).unwrap();
            assert_eq!(
                deleted["result"]["status"], "deleted",
                "the premise: {deleted}"
            );
            for _ in 0..16 {
                if !history.in_progress() {
                    break;
                }
                history.step(&daemon, &mut sink).await.unwrap();
            }
            assert!(!history.in_progress());
            let end = serde_json::to_value(sink.last()).unwrap();
            assert_eq!(end["type"], "history_end", "{end}");
            assert_eq!(end["request_id"], request_id);
            assert!(end["error"].is_string(), "{request_id}: {end}");
        }
    }

    // ----------------------------------------------------------------- sinks

    /// A sink that decodes and records every server message, so a test can drive
    /// a path exactly as `handle_client` does and read back what the phone would
    /// see.
    #[derive(Default)]
    struct CollectSink(Vec<ServerMessage>);

    impl CollectSink {
        fn last(&self) -> &ServerMessage {
            self.0.last().expect("at least one message was sent")
        }
    }

    impl futures_util::Sink<Message> for CollectSink {
        type Error = std::convert::Infallible;
        fn poll_ready(
            self: std::pin::Pin<&mut Self>,
            _: &mut std::task::Context<'_>,
        ) -> std::task::Poll<Result<(), Self::Error>> {
            std::task::Poll::Ready(Ok(()))
        }
        fn start_send(
            mut self: std::pin::Pin<&mut Self>,
            item: Message,
        ) -> Result<(), Self::Error> {
            if let Message::Text(text) = item {
                self.0
                    .push(serde_json::from_str(&text).expect("server messages are valid json"));
            }
            Ok(())
        }
        fn poll_flush(
            self: std::pin::Pin<&mut Self>,
            _: &mut std::task::Context<'_>,
        ) -> std::task::Poll<Result<(), Self::Error>> {
            std::task::Poll::Ready(Ok(()))
        }
        fn poll_close(
            self: std::pin::Pin<&mut Self>,
            _: &mut std::task::Context<'_>,
        ) -> std::task::Poll<Result<(), Self::Error>> {
            std::task::Poll::Ready(Ok(()))
        }
    }

    /// Shortens the write deadline for one test and restores the production
    /// value on drop, so a test that panics part-way cannot leave every write
    /// behind it running against a 200ms bound.
    ///
    /// **The restore is not enough on its own, because the override is
    /// process-wide** — and neither is the setter taking a guard. A process-wide
    /// override is exclusive only when the test that *sets* it and every test
    /// that could *observe* it both take the same guard; a guard one side holds
    /// alone excludes nothing.
    ///
    /// Here the setter is `a_write_the_peer_never_takes_is_given_up_on`, and the
    /// observer is the test whose own writes must be allowed to take longer than
    /// 200ms: `a_gap_is_not_announced_while_that_sessions_replay_is_pending`,
    /// which pushes tens of thousands of frames over a real socket. Both take
    /// [`write_deadline_guard`].
    struct WriteDeadline;

    impl WriteDeadline {
        fn shortened_to(deadline: Duration) -> WriteDeadline {
            TEST_WRITE_DEADLINE_MS.store(
                deadline.as_millis() as u64,
                std::sync::atomic::Ordering::Relaxed,
            );
            WriteDeadline
        }
    }

    impl Drop for WriteDeadline {
        fn drop(&mut self) {
            TEST_WRITE_DEADLINE_MS.store(0, std::sync::atomic::Ordering::Relaxed);
        }
    }

    /// Serialises the test that shortens the write deadline with the test whose
    /// writes it would cut short — see [`WriteDeadline`]. A `tokio::sync::Mutex`
    /// because the guard is held across the tests' awaits; it does not poison,
    /// so a panicking test still frees the next.
    async fn write_deadline_guard() -> tokio::sync::MutexGuard<'static, ()> {
        static LOCK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
        LOCK.lock().await
    }

    /// A sink whose flush never completes, so a frame written to it is in flight
    /// and never taken — what a peer that stops reading its socket looks like
    /// from the writer's side.
    struct StuckSink;

    impl futures_util::Sink<Message> for StuckSink {
        type Error = std::convert::Infallible;
        fn poll_ready(
            self: std::pin::Pin<&mut Self>,
            _: &mut std::task::Context<'_>,
        ) -> std::task::Poll<Result<(), Self::Error>> {
            std::task::Poll::Ready(Ok(()))
        }
        fn start_send(self: std::pin::Pin<&mut Self>, _: Message) -> Result<(), Self::Error> {
            Ok(())
        }
        fn poll_flush(
            self: std::pin::Pin<&mut Self>,
            _: &mut std::task::Context<'_>,
        ) -> std::task::Poll<Result<(), Self::Error>> {
            std::task::Poll::Pending
        }
        fn poll_close(
            self: std::pin::Pin<&mut Self>,
            _: &mut std::task::Context<'_>,
        ) -> std::task::Poll<Result<(), Self::Error>> {
            std::task::Poll::Ready(Ok(()))
        }
    }

    /// A frame the peer never takes is given up on rather than waited on for
    /// ever.
    ///
    /// Every write in this file rides [`write_bounded`], and the deadline is the
    /// only reason a peer that stops reading its socket cannot wedge the very
    /// send that a revocation or a teardown would ride. Nothing else here tests
    /// it: a real peer with a full kernel send buffer is not something a unit
    /// test can arrange, so this substitutes a sink that simply never completes
    /// its flush — the same shape from the writer's side.
    ///
    /// The deadline is shortened so the test does not wait the production twenty
    /// seconds, and the whole call is wrapped in a longer deadline of its own:
    /// without that, removing the bound under test would hang the suite instead
    /// of failing this assertion.
    #[tokio::test]
    async fn a_write_the_peer_never_takes_is_given_up_on() {
        // The shortened deadline is process-wide, so this takes the write-deadline
        // guard: without it the 200ms below reaches whatever else is running, and
        // `a_gap_is_not_announced_while_that_sessions_replay_is_pending` would
        // fail its own writes for a deadline it never asked for.
        let _serial = write_deadline_guard().await;
        let deadline = Duration::from_millis(200);
        let _shortened = WriteDeadline::shortened_to(deadline);
        let mut sink = StuckSink;
        let outcome = tokio::time::timeout(
            deadline * 10,
            write_bounded(&mut sink, Message::Text("frame".into())),
        )
        .await;
        let Ok(result) = outcome else {
            panic!("the write was never given up on — it is not bounded by WRITE_DEADLINE");
        };
        let err = result.expect_err("a peer that never takes the frame must fail the write");
        assert!(
            format!("{err:#}").contains("peer not reading"),
            "the failure must name what it means, got {err:#}"
        );
    }

    /// **A paired device gets the project list; the bootstrap token gets a
    /// refusal.** A folder that is gone is listed as gone, and a repository's
    /// branch rides along. The list's agent check asks the test's own claude.
    #[tokio::test]
    async fn list_projects_answers_a_paired_device_with_its_folders() {
        let _env = crate::ProcessEnvRead::take();
        let root = std::env::temp_dir().join(format!(
            "ccd-projects-{}-{}",
            std::process::id(),
            protocol::time::now_unix_ms()
        ));
        let (claude, _) = crate::start_session::test_claude(&root.join("claude-rig"));
        let (server, _device) = live_server(protocol::config::Config {
            claude_bin: Some(claude.display().to_string()),
            codex_bin: Some(
                crate::start_session::test_codex(&claude)
                    .display()
                    .to_string(),
            ),
            ..Default::default()
        })
        .await;
        server.store.fixture_account("claude");
        let repo = root.join("app");
        std::fs::create_dir_all(&repo).unwrap();
        let init = std::process::Command::new("git")
            .args(["init", "-q", "-b", "feature/x"])
            .current_dir(&repo)
            .status()
            .unwrap();
        assert!(init.success());
        let gone = root.join("gone");
        for (cwd, at) in [
            (&gone, "2026-11-01T00:00:00.000Z"),
            (&repo, "2026-11-02T00:00:00.000Z"),
        ] {
            let uid = protocol::uid::new().unwrap();
            let row = crate::store::SessionRow {
                session_uid: uid.clone(),
                session_id: "cc-1".into(),
                cwd: cwd.display().to_string(),
                claude_session_id: None,
                transcript_path: None,
                lifecycle: protocol::event::Lifecycle::Exited,
                created_at: at.into(),
                updated_at: at.into(),
                agent: protocol::agent::AgentKind::Claude,
                codex_thread_id: None,
            };
            assert_eq!(
                server.store.begin_run(&row, &uid, None, None).unwrap(),
                None
            );
        }
        let list = Message::Text(r#"{"type":"list_projects"}"#.into());

        let (mut bootstrap, ack) = server.hello(protocol::PROTOCOL_VERSION, None).await;
        assert_eq!(ack["capabilities"]["start_session"], false, "{ack}");
        bootstrap.send(list.clone()).await.unwrap();
        let refused = next_json(&mut bootstrap).await.unwrap();
        assert_eq!(refused["code"], "not_authorised", "{refused}");

        let (mut phone, ack) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        assert_eq!(ack["capabilities"]["start_session"], true, "{ack}");
        phone.send(list).await.unwrap();
        let reply = match next_frame(&mut phone, Duration::from_secs(30)).await {
            Frame::Json(reply) => reply,
            _ => panic!("no projects reply within 30 s"),
        };
        assert_eq!(reply["type"], "projects", "{reply}");
        let projects = reply["projects"].as_array().unwrap();
        assert_eq!(projects.len(), 2, "{reply}");
        assert_eq!(projects[0]["path"], repo.display().to_string());
        assert_eq!(projects[0]["name"], "app");
        assert_eq!(projects[0]["exists"], true);
        assert_eq!(projects[0]["git_branch"], "feature/x");
        assert_eq!(projects[1]["name"], "gone");
        assert_eq!(projects[1]["exists"], false);
        assert!(projects[1].get("git_branch").is_none(), "{reply}");
        let agents: Vec<&str> = reply["agents"]
            .as_array()
            .unwrap()
            .iter()
            .map(|agent| agent["agent"].as_str().unwrap())
            .collect();
        assert_eq!(agents, ["claude", "codex", "antigravity"]);
        assert_eq!(
            reply["agents"][0]["available"], true,
            "the stub claude was asked: {reply}"
        );
        assert_eq!(reply["agents"][0]["signed_in"], true, "{reply}");

        std::fs::remove_dir_all(&root).unwrap();
    }

    /// **A run's first message is titled by an AI, and the title reaches a connected app at once**: ccd files the
    /// message with its first line as the run's title, asks Claude's small model (a stand-in) for a better one, keeps
    /// it, and pushes `session_title` to the connection that read the list; the next list says it too.
    ///
    /// **Mutation:** subscribe no connection to titles, and the phone hears none.
    #[tokio::test]
    async fn a_first_messages_ai_title_reaches_a_connected_app_at_once() {
        let _env = crate::ProcessEnvRead::take();
        let dir =
            std::env::temp_dir().join(format!("cc-ws-title-{}", protocol::uid::new().unwrap()));
        let (claude, _) = crate::start_session::test_claude(&dir);
        std::fs::write(
            format!("{}.ask", claude.display()),
            "Settings dark mode toggle\n",
        )
        .unwrap();
        let codex = crate::start_session::test_codex(&claude);
        let (server, _device) = live_server(protocol::config::Config {
            claude_bin: Some(claude.display().to_string()),
            codex_bin: Some(codex.display().to_string()),
            ..Default::default()
        })
        .await;
        let row_account = server.store.fixture_account("claude");
        let _ = server
            .daemon
            .relaunch_from
            .set((dir.join("root"), Err("this test relaunches nothing".into())));
        let (mut phone, ack) = server
            .hello_with_frame(serde_json::json!({
                "type": "hello", "protocol_version": protocol::PROTOCOL_VERSION,
                "token": "device-token-for-tests", "session_title": true
            }))
            .await;
        assert_eq!(ack["type"], "hello_ack");
        let (mut older, _) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        let list = serde_json::to_string(&ClientMessage::Sessions).unwrap();
        for socket in [&mut older, &mut phone] {
            socket.send(Message::Text(list.clone())).await.unwrap();
            assert_eq!(next_json(socket).await.unwrap()["type"], "sessions");
        }

        let uid = protocol::uid::new().unwrap();
        let session = protocol::event::SessionKey::new(&uid, "cc-1");
        let now = protocol::time::now_rfc3339();
        let row = crate::store::SessionRow {
            session_uid: uid.clone(),
            session_id: "cc-1".into(),
            cwd: "/tmp".into(),
            claude_session_id: None,
            transcript_path: None,
            lifecycle: protocol::event::Lifecycle::Live,
            created_at: now.clone(),
            updated_at: now,
            agent: protocol::agent::AgentKind::Claude,
            codex_thread_id: None,
        };
        server
            .store
            .begin_run(
                &row,
                &uid,
                None,
                Some((&row_account.id, &row_account.slot_id)),
            )
            .unwrap();
        let mut first = protocol::event::PendingEvent::new(
            &session,
            EventKind::UserMessage,
            serde_json::json!({"text": "Add a dark mode toggle to the settings page"}),
            Source::Daemon,
        );
        first.source_event_id = Some("s1".into());
        server.daemon.ingest(first).await.unwrap();

        let titled = loop {
            let frame = next_json(&mut phone)
                .await
                .expect("no title reached the phone");
            if frame["type"] == "session_title" {
                break frame;
            }
        };
        assert_eq!(titled["session_uid"], uid.as_str());
        assert_eq!(titled["title"], "Settings dark mode toggle");
        older.send(Message::Text(list)).await.unwrap();
        let listed = loop {
            let frame = next_json(&mut older).await.unwrap();
            assert_ne!(
                frame["type"], "session_title",
                "older app received a title push"
            );
            if frame["type"] == "sessions" {
                break frame;
            }
        };
        let run = listed["sessions"]
            .as_array()
            .unwrap()
            .iter()
            .find(|run| run["session_uid"] == uid.as_str())
            .cloned();
        assert_eq!(run.unwrap()["title"], "Settings dark mode toggle");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// **A machine-stats sample holds nothing up**: it is advertised, its answer
    /// carries every value, and a `sessions` asked right behind it on the same
    /// connection is answered first, well inside the sample's half second.
    #[tokio::test]
    async fn machine_stats_is_answered_without_holding_up_the_connection() {
        let _env = crate::ProcessEnvRead::take();
        let (server, _device) = live_server(protocol::config::Config::default()).await;
        let (mut phone, ack) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        assert_eq!(ack["capabilities"]["machine_stats"], true, "{ack}");

        let asked = std::time::Instant::now();
        for request in [ClientMessage::GetMachineStats, ClientMessage::Sessions] {
            phone
                .send(Message::Text(serde_json::to_string(&request).unwrap()))
                .await
                .unwrap();
        }
        let first = next_json(&mut phone).await.unwrap();
        let sessions_after = asked.elapsed();
        assert_eq!(first["type"], "sessions", "{first}");
        assert!(
            sessions_after < crate::machine::CPU_WINDOW / 2,
            "sessions waited {sessions_after:?} behind the sample"
        );

        let stats = next_json(&mut phone).await.unwrap();
        assert_eq!(stats["type"], "machine_stats", "{stats}");
        assert!(asked.elapsed() >= crate::machine::CPU_WINDOW, "{stats}");
        for key in [
            "cpu",
            "memory_used",
            "memory_total",
            "disk_used",
            "disk_total",
        ] {
            assert!(stats[key].is_number(), "{key}: {stats}");
        }
    }

    /// **Browsing and making folders answer only a paired device**, as starting
    /// does: the bootstrap token is refused, and a paired phone gets its listing and
    /// its new folder.
    #[tokio::test]
    async fn list_folder_and_create_folder_answer_only_a_paired_device() {
        let (server, _device) = live_server(protocol::config::Config::default()).await;
        let root = std::env::temp_dir().join(format!(
            "ccd-browse-ws-{}-{}",
            std::process::id(),
            protocol::time::now_unix_ms()
        ));
        std::fs::create_dir_all(root.join("app")).unwrap();
        let root = root.canonicalize().unwrap();
        let path = root.display().to_string();
        let list = Message::Text(
            serde_json::to_string(&ClientMessage::ListFolder {
                request_id: "b1".into(),
                path: Some(path.clone()),
                show_hidden: false,
            })
            .unwrap(),
        );
        let create = Message::Text(
            serde_json::to_string(&ClientMessage::CreateFolder {
                request_id: "c1".into(),
                parent: path.clone(),
                name: "made".into(),
            })
            .unwrap(),
        );

        let (mut bootstrap, ack) = server.hello(protocol::PROTOCOL_VERSION, None).await;
        assert_eq!(ack["capabilities"]["browse_folders"], false, "{ack}");
        for request in [list.clone(), create.clone()] {
            bootstrap.send(request).await.unwrap();
            let refused = next_json(&mut bootstrap).await.unwrap();
            assert_eq!(refused["code"], "not_authorised", "{refused}");
        }
        assert!(
            !root.join("made").exists(),
            "a refused create makes nothing"
        );

        let (mut phone, ack) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        assert_eq!(ack["capabilities"]["browse_folders"], true, "{ack}");
        phone.send(list).await.unwrap();
        assert_eq!(
            next_json(&mut phone).await.unwrap(),
            serde_json::json!({"type": "folder_listing", "request_id": "b1", "path": path,
                "folders": ["app"], "truncated": false})
        );
        phone.send(create).await.unwrap();
        assert_eq!(
            next_json(&mut phone).await.unwrap(),
            serde_json::json!({"type": "create_folder_result", "request_id": "c1",
                "result": {"status": "created"}})
        );
        assert!(root.join("made").is_dir());

        std::fs::remove_dir_all(&root).unwrap();
    }

    /// The session a fixture's start outcome names, in `cwd`. Filed long ago, so the
    /// project list's order and dates are the fixture's own.
    fn register_stub_session(store: &crate::store::Store, cwd: String) {
        let row = crate::store::SessionRow {
            session_uid: "01K1B3XQ8ZC0DE5FGH7JKMNPQR".into(),
            session_id: "cc-9".into(),
            cwd,
            claude_session_id: None,
            transcript_path: None,
            lifecycle: protocol::event::Lifecycle::Exited,
            created_at: "2026-01-01T00:00:00.000Z".into(),
            updated_at: "2026-01-01T00:00:00.000Z".into(),
            agent: protocol::agent::AgentKind::Claude,
            codex_thread_id: None,
        };
        assert_eq!(
            store.begin_run(&row, &row.session_uid, None, None).unwrap(),
            None
        );
    }

    /// **The start-session wire a minor-28 daemon sent, still in what this build
    /// sends.** The fixture is what minor 28 emitted, kept as it was: the phone's
    /// tests read its copy under `ios/` as an older Mac. This build may add a
    /// field a minor-28 phone ignores, and nothing else, so every value the
    /// fixture holds must be in this build's wire unchanged. Capabilities removed in X12
    /// leave the record with their removal; any other difference is still a failure.
    /// Its start outcomes are set, not started ([`derived_minor_28_wire`]): this build
    /// checks their shape, not
    /// what a start answers today.
    #[tokio::test]
    async fn the_minor_28_wire_fixture_is_still_in_what_this_build_emits() {
        const FIXTURE: &str = include_str!("../../../fixtures/claude/minor-28-wire.json");
        let committed: serde_json::Value = serde_json::from_str(FIXTURE).unwrap();
        let emitted = derived_minor_28_wire().await;
        if let Some(changed) = first_difference(&committed, &emitted, "$") {
            panic!(
                "a minor-28 phone would read this build differently at {changed}; only a \
                 field it ignores may be added"
            );
        }
    }

    /// Where `wire` stops holding `fixture`: an object may carry fields the
    /// fixture lacks, and every other value must be the same.
    fn first_difference(
        fixture: &serde_json::Value,
        wire: &serde_json::Value,
        at: &str,
    ) -> Option<String> {
        match (fixture, wire) {
            (serde_json::Value::Object(fixture), serde_json::Value::Object(wire)) => {
                fixture.iter().find_map(|(key, value)| match wire.get(key) {
                    Some(sent) => first_difference(value, sent, &format!("{at}.{key}")),
                    None => Some(format!("{at}.{key} (missing)")),
                })
            }
            (serde_json::Value::Array(fixture), serde_json::Value::Array(wire))
                if fixture.len() == wire.len() =>
            {
                fixture
                    .iter()
                    .zip(wire)
                    .enumerate()
                    .find_map(|(index, (value, sent))| {
                        first_difference(value, sent, &format!("{at}[{index}]"))
                    })
            }
            _ => (fixture != wire).then(|| format!("{at}: {fixture} became {wire}")),
        }
    }

    /// **The branch and worktree wire a minor-29 daemon sends, emitted by this
    /// build**, but for its start outcomes, which are set, not started
    /// ([`derived_minor_29_wire`]). The phone's tests read the copy under `ios/`
    /// (byte-identical, by `fixtures/check-duplicated-fixtures.sh`).
    #[tokio::test]
    async fn the_minor_29_wire_fixture_is_what_this_build_emits() {
        const FIXTURE: &str = include_str!("../../../fixtures/claude/minor-29-wire.json");
        let committed: serde_json::Value = serde_json::from_str(FIXTURE).unwrap();
        assert_eq!(
            derived_minor_29_wire().await,
            committed,
            "the committed minor-29 wire contract no longer matches what this build emits. \
             Regenerate it with cargo test -p ccd --bin ccd -- --ignored \
             regenerate_the_minor_29_wire_fixture, then copy it over its copy under ios/ \
             (fixtures/check-duplicated-fixtures.sh names it)"
        );
    }

    /// Rewrite `fixtures/claude/minor-29-wire.json` with what this build emits.
    #[tokio::test]
    #[ignore = "generator, not a gate"]
    async fn regenerate_the_minor_29_wire_fixture() {
        let wire = serde_json::to_string_pretty(&derived_minor_29_wire().await).unwrap();
        std::fs::write(
            concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../../fixtures/claude/minor-29-wire.json"
            ),
            wire + "\n",
        )
        .unwrap();
    }

    /// **The folder wire a minor-30 daemon sends, emitted by this build**, but for
    /// its start outcomes, which are set, not started ([`derived_minor_30_wire`]). The
    /// phone's tests read the copy under `ios/` (byte-identical, by
    /// `fixtures/check-duplicated-fixtures.sh`).
    #[tokio::test]
    async fn the_minor_30_wire_fixture_is_what_this_build_emits() {
        const FIXTURE: &str = include_str!("../../../fixtures/claude/minor-30-wire.json");
        let committed: serde_json::Value = serde_json::from_str(FIXTURE).unwrap();
        assert_eq!(
            derived_minor_30_wire().await,
            committed,
            "the committed minor-30 wire contract no longer matches what this build emits. \
             Regenerate it with cargo test -p ccd --bin ccd -- --ignored \
             regenerate_the_minor_30_wire_fixture, then copy it over its copy under ios/ \
             (fixtures/check-duplicated-fixtures.sh names it)"
        );
    }

    /// Rewrite `fixtures/claude/minor-30-wire.json` with what this build emits.
    #[tokio::test]
    #[ignore = "generator, not a gate"]
    async fn regenerate_the_minor_30_wire_fixture() {
        let wire = serde_json::to_string_pretty(&derived_minor_30_wire().await).unwrap();
        std::fs::write(
            concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../../fixtures/claude/minor-30-wire.json"
            ),
            wire + "\n",
        )
        .unwrap();
    }

    /// **The session-list fields and machine stats a minor-31 daemon sends,
    /// emitted by this build.** The Mac app's tests read the copy under `ios/`
    /// (byte-identical, by `fixtures/check-duplicated-fixtures.sh`).
    #[tokio::test]
    async fn the_minor_31_wire_fixture_is_what_this_build_emits() {
        const FIXTURE: &str = include_str!("../../../fixtures/claude/minor-31-wire.json");
        let committed: serde_json::Value = serde_json::from_str(FIXTURE).unwrap();
        assert_eq!(
            derived_minor_31_wire().await,
            committed,
            "the committed minor-31 wire contract no longer matches what this build emits. \
             Regenerate it with cargo test -p ccd --bin ccd -- --ignored \
             regenerate_the_minor_31_wire_fixture, then copy it over its copy under ios/ \
             (fixtures/check-duplicated-fixtures.sh names it)"
        );
    }

    /// Rewrite `fixtures/claude/minor-31-wire.json` with what this build emits.
    #[tokio::test]
    #[ignore = "generator, not a gate"]
    async fn regenerate_the_minor_31_wire_fixture() {
        let wire = serde_json::to_string_pretty(&derived_minor_31_wire().await).unwrap();
        std::fs::write(
            concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../../fixtures/claude/minor-31-wire.json"
            ),
            wire + "\n",
        )
        .unwrap();
    }

    /// **Ending a run, as a minor-35 daemon sends it, emitted by this build.** The
    /// phone's tests read the copy under `ios/` (byte-identical, by
    /// `fixtures/check-duplicated-fixtures.sh`).
    #[tokio::test]
    async fn the_minor_35_wire_fixture_is_what_this_build_emits() {
        const FIXTURE: &str = include_str!("../../../fixtures/claude/minor-35-wire.json");
        let committed: serde_json::Value = serde_json::from_str(FIXTURE).unwrap();
        assert_eq!(
            derived_minor_35_wire().await,
            committed,
            "the committed minor-35 wire contract no longer matches what this build emits. \
             Regenerate it with cargo test -p ccd --bin ccd -- --ignored \
             regenerate_the_minor_35_wire_fixture, then copy it over its copy under ios/ \
             (fixtures/check-duplicated-fixtures.sh names it)"
        );
    }

    /// Rewrite `fixtures/claude/minor-35-wire.json` with what this build emits.
    #[tokio::test]
    #[ignore = "generator, not a gate"]
    async fn regenerate_the_minor_35_wire_fixture() {
        let wire = serde_json::to_string_pretty(&derived_minor_35_wire().await).unwrap();
        std::fs::write(
            concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../../fixtures/claude/minor-35-wire.json"
            ),
            wire + "\n",
        )
        .unwrap();
    }

    /// The capabilities a paired phone is offered over a live socket, with `stop_run`;
    /// the `stop_run` request and its three answers, the refusal as the daemon words an
    /// unknown run; and a session list holding a run that is `stopping`.
    async fn derived_minor_35_wire() -> serde_json::Value {
        let (server, _device) = live_server(protocol::config::Config::default()).await;
        let (_phone, ack) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        let uid = "01K1B3XQ8ZC0DE5FGH7JKMNPQR";
        let answer = |result| {
            serde_json::to_value(ServerMessage::StopRunResult {
                session_id: uid.into(),
                request_id: "stop-1".into(),
                result,
            })
            .unwrap()
        };
        let stopping = protocol::event::SessionSummary {
            session_uid: uid.into(),
            session_id: uid.into(),
            cwd: "/tmp/ccd-minor-35/app".into(),
            lifecycle: protocol::event::Lifecycle::Stopping,
            link: protocol::event::Link::Attached,
            claude_session_id: None,
            transcript_path: None,
            last_seq: 12,
            created_at: "2026-11-14T07:00:00.000Z".into(),
            updated_at: "2026-11-14T08:00:00.000Z".into(),
            blocked_on: Vec::new(),
            project_label: crate::project_label::project_label("/tmp/ccd-minor-35/app"),
            agent: protocol::agent::AgentKind::Claude,
            codex_thread_id: None,
            codex_link: protocol::event::CodexLink::None,
            pending: Vec::new(),
            model: None,
            permission_mode: None,
            effort: None,
            menus: None,
            model_label: None,
            git_branch: None,
            diff_stat: None,
            relaunchable: false,
            switching: None,
            account: None,
            title: None,
            limit: None,
            archived: false,
            in_worktree: false,
            repo: None,
            started_by: None,
            active_cuts: Vec::new(),
            rewind_epoch: 0,
            rewind: Default::default(),
            place: None,
        };
        serde_json::json!({
            "hello_ack_capabilities": ack["capabilities"],
            "stop_run_request": serde_json::to_value(ClientMessage::StopRun {
                session_id: uid.into(),
                request_id: "stop-1".into(),
            })
            .unwrap(),
            "stop_run_stopping": answer(protocol::ws::StopRunResult::Stopping),
            "stop_run_already_ended": answer(protocol::ws::StopRunResult::AlreadyEnded),
            "stop_run_refused": answer(server.daemon.stop_run(uid).await),
            "sessions": serde_json::to_value(ServerMessage::Sessions {
                sessions: vec![stopping],
            })
            .unwrap(),
        })
    }

    /// The capabilities a paired phone is offered over a live socket, the
    /// `get_machine_stats` request, and the two answers it can get, whole and
    /// with the disk unread; and a session list with and without a branch and
    /// line counts. The answers are this build's encoding of fixed values, so the
    /// fixture is the same on every machine: how they are read is covered by the
    /// tests of `machine` and of the turn-end refresh.
    async fn derived_minor_31_wire() -> serde_json::Value {
        let (server, _device) = live_server(protocol::config::Config::default()).await;
        let (_phone, ack) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        let stats = |disk: Option<(u64, u64)>| ServerMessage::MachineStats {
            cpu: Some(0.38),
            memory_used: Some(76_235_669_504),
            memory_total: Some(206_158_430_208),
            disk_used: disk.map(|(used, _)| used),
            disk_total: disk.map(|(_, total)| total),
            captured_at: "2026-11-07T04:00:00.000Z".into(),
        };
        let summary = |uid: &str, name: &str, cwd: &str, tree: Option<(&str, u64, u64)>| {
            protocol::event::SessionSummary {
                session_uid: uid.into(),
                session_id: name.into(),
                cwd: cwd.into(),
                lifecycle: protocol::event::Lifecycle::Live,
                link: protocol::event::Link::Attached,
                claude_session_id: None,
                transcript_path: None,
                last_seq: 12,
                created_at: "2026-11-07T03:00:00.000Z".into(),
                updated_at: "2026-11-07T04:00:00.000Z".into(),
                blocked_on: Vec::new(),
                project_label: crate::project_label::project_label(cwd),
                agent: protocol::agent::AgentKind::Claude,
                codex_thread_id: None,
                codex_link: protocol::event::CodexLink::None,
                pending: Vec::new(),
                model: None,
                permission_mode: None,
                effort: None,
                menus: None,
                model_label: None,
                git_branch: tree.map(|(branch, _, _)| branch.to_string()),
                diff_stat: tree
                    .map(|(_, added, removed)| protocol::event::DiffStat { added, removed }),

                relaunchable: false,
                switching: None,
                account: None,
                title: None,
                limit: None,
                archived: false,
                in_worktree: false,
                repo: None,
                started_by: None,
                active_cuts: Vec::new(),
                rewind_epoch: 0,
                rewind: Default::default(),
                place: None,
            }
        };
        serde_json::json!({
            "hello_ack_capabilities": ack["capabilities"],
            "get_machine_stats_request": serde_json::to_value(ClientMessage::GetMachineStats)
                .unwrap(),
            "machine_stats": serde_json::to_value(stats(Some((1_400_000_000_000, 4_000_000_000_000))))
                .unwrap(),
            "machine_stats_partial": serde_json::to_value(stats(None)).unwrap(),
            "sessions": serde_json::to_value(ServerMessage::Sessions {
                sessions: vec![
                    summary(
                        "01K1B3XQ8ZC0DE5FGH7JKMNPQR",
                        "cc-1",
                        "/tmp/ccd-minor-31/app",
                        Some(("feature/fleet", 120, 7)),
                    ),
                    summary("01K1B3XQ8ZC0DE5FGH7JKMNPQS", "cc-2", "/tmp/ccd-minor-31/notes", None),
                ],
            })
            .unwrap(),
        })
    }

    /// A folder's folders, a new folder, a start in a folder no session has run in,
    /// and that folder's repository, as a paired phone receives them over a live
    /// socket; and each refusal of a relative path. The start's outcomes are set, not
    /// started: a start runs an agent, and these are the frames the apps decode, as
    /// the launcher route answered them.
    ///
    /// Made afresh under `/tmp/ccd-minor-30`, written as that path wherever it
    /// really is (`/private/tmp/…` on a Mac), so the fixture is the same on every
    /// machine.
    async fn derived_minor_30_wire() -> serde_json::Value {
        use protocol::agent::AgentKind;

        let root = std::path::Path::new("/tmp/ccd-minor-30");
        let _ = std::fs::remove_dir_all(root);
        let src = root.join("src");
        for folder in ["app", ".config", "semi;"] {
            std::fs::create_dir_all(src.join(folder)).unwrap();
        }
        std::fs::write(src.join("README"), "").unwrap();
        let app = src.join("app");
        let git = |args: &[&str]| {
            let status = std::process::Command::new("git")
                .arg("-C")
                .arg(&app)
                .args(["-c", "user.name=t", "-c", "user.email=t@t"])
                .args(args)
                .env("GIT_AUTHOR_DATE", "2026-11-04T09:00:00Z")
                .env("GIT_COMMITTER_DATE", "2026-11-04T09:00:00Z")
                .status()
                .unwrap();
            assert!(status.success(), "git {args:?}");
        };
        git(&["init", "-q", "-b", "main"]);
        git(&["commit", "-q", "--allow-empty", "-m", "first"]);
        let canonical = root.canonicalize().unwrap().display().to_string();
        let at = |folder: &std::path::Path| {
            folder
                .display()
                .to_string()
                .replacen("/tmp/ccd-minor-30", &canonical, 1)
        };

        let (server, _device) = live_server(protocol::config::Config::default()).await;
        register_stub_session(&server.store, at(&app));
        let (mut phone, ack) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        async fn ask(
            phone: &mut tokio_tungstenite::WebSocketStream<TcpStream>,
            message: ClientMessage,
        ) -> (serde_json::Value, serde_json::Value) {
            let request = serde_json::to_value(&message).unwrap();
            phone
                .send(Message::Text(request.to_string()))
                .await
                .unwrap();
            (request, next_json(phone).await.unwrap())
        }
        let list = |path: Option<String>, show_hidden: bool| ClientMessage::ListFolder {
            request_id: "b1".into(),
            path,
            show_hidden,
        };
        let (list_folder_request, folder_listing) =
            ask(&mut phone, list(Some(at(&src)), false)).await;
        let (list_folder_hidden_request, folder_listing_hidden) =
            ask(&mut phone, list(Some(at(&src)), true)).await;
        let (_, folder_listing_unreadable) =
            ask(&mut phone, list(Some(at(&root.join("gone"))), false)).await;
        let (_, folder_listing_relative) = ask(&mut phone, list(Some("src".into()), false)).await;
        let create = |name: &str| ClientMessage::CreateFolder {
            request_id: "c1".into(),
            parent: at(&src),
            name: name.into(),
        };
        let (create_folder_request, create_folder_created) =
            ask(&mut phone, create("new-app")).await;
        let (_, create_folder_failed_exists) = ask(&mut phone, create("new-app")).await;
        let (_, create_folder_failed_not_one_name) = ask(&mut phone, create("a/b")).await;
        let (get_project_git_unlisted_request, project_git_unlisted) =
            ask(&mut phone, ClientMessage::GetProjectGit { path: at(&app) }).await;
        let (_, get_project_git_relative_refused) = ask(
            &mut phone,
            ClientMessage::GetProjectGit {
                path: "src/app".into(),
            },
        )
        .await;

        let reply = |result: protocol::ws::StartSessionResult| {
            serde_json::to_value(ServerMessage::StartSessionResult {
                request_id: "r1".into(),
                result,
            })
            .unwrap()
        };
        let wire = serde_json::json!({
            "hello_ack_capabilities": ack["capabilities"],
            "list_folder_home_request": serde_json::to_value(list(None, false)).unwrap(),
            "list_folder_request": list_folder_request,
            "folder_listing": folder_listing,
            "list_folder_hidden_request": list_folder_hidden_request,
            "folder_listing_hidden": folder_listing_hidden,
            "folder_listing_unreadable": folder_listing_unreadable,
            "folder_listing_relative": folder_listing_relative,
            "create_folder_request": create_folder_request,
            "create_folder_created": create_folder_created,
            "create_folder_failed_exists": create_folder_failed_exists,
            "create_folder_failed_not_one_name": create_folder_failed_not_one_name,
            "start_session_unlisted_request": serde_json::to_value(ClientMessage::StartSession {
                request_id: "r1".into(),
                path: at(&src.join("new-app")),
                agent: AgentKind::Claude,
                prompt: None,
                worktree: None,
                model: None,
                trust: None,
                attachments: Vec::new(),
                effort: None,
                permission_mode: None,
                mode_confirmed: false,
            })
            .unwrap(),
            "start_session_unlisted_started": reply(protocol::ws::StartSessionResult::Started {
                session_uid: "01K1B3XQ8ZC0DE5FGH7JKMNPQR".into(),
                cwd: Some(at(&src.join("new-app"))),
            }),
            "start_session_relative_failed": reply(protocol::ws::StartSessionResult::Failed {
                reason: protocol::ws::StartFailure::LaunchFailed,
                detail: "\"src/new-app\" is not an absolute path".into(),
            }),
            "get_project_git_unlisted_request": get_project_git_unlisted_request,
            "project_git_unlisted": project_git_unlisted,
            "get_project_git_relative_refused": get_project_git_relative_refused,
        });
        let _ = std::fs::remove_dir_all(root);
        serde_json::from_str(&wire.to_string().replace(&canonical, "/tmp/ccd-minor-30")).unwrap()
    }

    /// A repository's worktrees and branches as a paired phone receives them over
    /// a live socket, and the `start_session_result` of a start in each kind of
    /// worktree. The outcomes are set, not started: a start runs an agent, and these
    /// are the frames the apps decode, as the launcher route answered them.
    ///
    /// The repository is made afresh under `/tmp/ccd-minor-29`, and the folder
    /// git reports (`/private/tmp/…` on a Mac) is written as that path, so the
    /// fixture is the same on every machine. Commit dates are fixed, so the
    /// branches come in the same order.
    async fn derived_minor_29_wire() -> serde_json::Value {
        use protocol::agent::AgentKind;
        use protocol::ws::{StartSessionResult, StartWorktree};

        let root = std::path::Path::new("/tmp/ccd-minor-29");
        let _ = std::fs::remove_dir_all(root);
        let (app, notes) = (root.join("app"), root.join("notes"));
        std::fs::create_dir_all(&app).unwrap();
        std::fs::create_dir_all(&notes).unwrap();
        let git = |dir: &std::path::Path, date: &str, args: &[&str]| {
            let status = std::process::Command::new("git")
                .arg("-C")
                .arg(dir)
                .args(["-c", "user.name=t", "-c", "user.email=t@t"])
                .args(args)
                .env("GIT_AUTHOR_DATE", date)
                .env("GIT_COMMITTER_DATE", date)
                .status()
                .unwrap();
            assert!(status.success(), "git {args:?}");
        };
        let commit = |dir: &std::path::Path, date: &str| {
            git(dir, date, &["commit", "-q", "--allow-empty", "-m", date]);
        };
        git(&app, "2026-11-01T09:00:00Z", &["init", "-q", "-b", "main"]);
        commit(&app, "2026-11-01T09:00:00Z");
        for (branch, date) in [
            ("bugfix-12", "2026-11-02T09:00:00Z"),
            ("feature/search", "2026-11-03T09:00:00Z"),
        ] {
            git(&app, date, &["switch", "-q", "-c", branch]);
            commit(&app, date);
        }
        git(&app, "2026-11-01T09:00:00Z", &["switch", "-q", "main"]);
        let review = root.join("app-review");
        let gone = root.join("app-spike");
        for (folder, branch) in [(&review, "review/ui"), (&gone, "old-spike")] {
            let folder = folder.display().to_string();
            git(
                &app,
                "2026-11-01T09:00:00Z",
                &["worktree", "add", "-q", "-b", branch, &folder],
            );
        }
        std::fs::remove_dir_all(&gone).unwrap();
        std::fs::write(app.join("notes.txt"), "uncommitted\n").unwrap();

        let canonical = root.canonicalize().unwrap().display().to_string();
        let at = |folder: &std::path::Path| {
            folder
                .display()
                .to_string()
                .replacen("/tmp/ccd-minor-29", &canonical, 1)
        };
        let (server, _device) = live_server(protocol::config::Config::default()).await;
        for cwd in [at(&app), at(&notes)] {
            let row = crate::store::SessionRow {
                session_uid: protocol::uid::new().unwrap(),
                session_id: "cc-1".into(),
                cwd,
                claude_session_id: None,
                transcript_path: None,
                lifecycle: protocol::event::Lifecycle::Exited,
                created_at: "2026-11-04T09:00:00.000Z".into(),
                updated_at: "2026-11-04T09:00:00.000Z".into(),
                agent: AgentKind::Claude,
                codex_thread_id: None,
            };
            assert_eq!(
                server
                    .store
                    .begin_run(&row, &row.session_uid, None, None)
                    .unwrap(),
                None
            );
        }

        register_stub_session(&server.store, at(&app));
        let (mut phone, ack) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        let get_project_git =
            |path: String| serde_json::to_value(ClientMessage::GetProjectGit { path }).unwrap();
        let mut answers = Vec::new();
        for path in [at(&app), at(&notes)] {
            phone
                .send(Message::Text(get_project_git(path).to_string()))
                .await
                .unwrap();
            answers.push(next_json(&mut phone).await.unwrap());
        }
        let [project_git, project_git_not_a_repository] =
            <[serde_json::Value; 2]>::try_from(answers).unwrap();
        let get_project_git_request = get_project_git(at(&app));

        let reply = |request_id: &str, result: StartSessionResult| {
            serde_json::to_value(ServerMessage::StartSessionResult {
                request_id: request_id.into(),
                result,
            })
            .unwrap()
        };
        let started = |cwd: Option<String>| StartSessionResult::Started {
            session_uid: "01K1B3XQ8ZC0DE5FGH7JKMNPQR".into(),
            cwd,
        };
        let refused = |detail: String| StartSessionResult::Failed {
            reason: protocol::ws::StartFailure::LaunchFailed,
            detail,
        };
        let worktrees = app.join(".claude/worktrees");
        let request = |agent: AgentKind, worktree: StartWorktree| {
            serde_json::to_value(ClientMessage::StartSession {
                request_id: "r1".into(),
                path: at(&app),
                agent,
                prompt: None,
                worktree: Some(worktree),
                model: None,
                trust: None,
                attachments: Vec::new(),
                effort: None,
                permission_mode: None,
                mode_confirmed: false,
            })
            .unwrap()
        };
        let existing = || StartWorktree::Existing { path: at(&review) };
        let branch = || StartWorktree::Branch {
            branch: "feature/search".into(),
        };
        let new = || StartWorktree::New {
            name: "fix-login".into(),
        };

        let wire = serde_json::json!({
            "hello_ack_capabilities": ack["capabilities"],
            "get_project_git_request": get_project_git_request,
            "project_git": project_git,
            "project_git_not_a_repository": project_git_not_a_repository,
            "start_session_existing_request": request(AgentKind::Claude, existing()),
            "start_session_branch_request": request(AgentKind::Codex, branch()),
            "start_session_new_request": request(AgentKind::Claude, new()),
            "start_existing_started": reply("r1", started(Some(at(&review)))),
            "start_branch_started": reply(
                "r2",
                started(Some(at(&worktrees.join("feature+search"))))
            ),
            "start_new_claude_started": reply("r3", started(None)),
            "start_new_codex_started": reply("r4", started(Some(at(&worktrees.join("fix-login"))))),
            "start_new_codex_failed_exists": reply(
                "r5",
                refused("fatal: a branch named 'fix-login' already exists".into())
            ),
            "start_new_failed_invalid_name": reply(
                "r6",
                refused(
                    "\"fix login;\" is not a valid worktree name: use only letters, digits, \
                     dots, underscores and dashes"
                        .into()
                )
            ),
            "start_branch_failed_checked_out": reply(
                "r7",
                refused(format!("old-spike is already checked out in {}", at(&gone)))
            ),
        });
        let _ = std::fs::remove_dir_all(root);
        serde_json::from_str(&wire.to_string().replace(&canonical, "/tmp/ccd-minor-29")).unwrap()
    }

    /// The handshake and project list as a paired phone receives them over a
    /// live socket, and each start outcome as a `start_session_result`. The outcomes
    /// are set, not started: a start runs an agent, and these are the frames the
    /// apps decode, as the launcher route answered them.
    ///
    /// Fixed paths under `/tmp/ccd-minor-28`, so the fixture is the same on every
    /// machine. Which agents can start is set rather than checked: a check asks
    /// this machine's agents, and the fixture would say what it found. The check
    /// the list starts for the next list asks the fixture's own claude.
    async fn derived_minor_28_wire() -> serde_json::Value {
        use protocol::agent::AgentKind;
        use protocol::ws::{AgentAvailability, StartFailure, StartSessionResult};

        let _env = crate::ProcessEnvRead::take();

        let root = std::path::Path::new("/tmp/ccd-minor-28");
        let (app, notes, gone) = (root.join("app"), root.join("notes"), root.join("gone"));
        std::fs::create_dir_all(&app).unwrap();
        std::fs::create_dir_all(&notes).unwrap();
        assert!(!gone.exists(), "{} must not exist", gone.display());
        let init = std::process::Command::new("git")
            .args(["init", "-q", "-b", "main"])
            .current_dir(&app)
            .status()
            .unwrap();
        assert!(init.success());
        let (claude, _) = crate::start_session::test_claude(&root.join("claude-rig"));

        let (server, _device) = live_server(protocol::config::Config {
            claude_bin: Some(claude.display().to_string()),
            codex_bin: Some(
                crate::start_session::test_codex(&claude)
                    .display()
                    .to_string(),
            ),
            ..Default::default()
        })
        .await;
        for (cwd, at, agent) in [
            (&app, "2026-11-04T09:00:00.000Z", AgentKind::Codex),
            (&notes, "2026-11-03T18:30:00.000Z", AgentKind::Claude),
            (&gone, "2026-10-01T08:00:00.000Z", AgentKind::Claude),
        ] {
            let row = crate::store::SessionRow {
                session_uid: protocol::uid::new().unwrap(),
                session_id: "cc-1".into(),
                cwd: cwd.display().to_string(),
                claude_session_id: None,
                transcript_path: None,
                lifecycle: protocol::event::Lifecycle::Exited,
                created_at: at.into(),
                updated_at: at.into(),
                agent,
                codex_thread_id: None,
            };
            assert_eq!(
                server
                    .store
                    .begin_run(&row, &row.session_uid, None, None)
                    .unwrap(),
                None
            );
        }
        // The accounts the check was made on, one per agent the phone can start.
        server.daemon.agents.set(
            vec![None; 2 + protocol::acp::AcpProvider::ALL.len()],
            vec![
                AgentAvailability {
                    agent: AgentKind::Claude,
                    available: true,
                    detail: None,
                    models: Vec::new(),
                    signed_in: None,
                    modes: Vec::new(),
                },
                AgentAvailability {
                    agent: AgentKind::Codex,
                    available: false,
                    detail: Some("could not find the codex binary: install Codex".into()),
                    models: Vec::new(),
                    signed_in: None,
                    modes: Vec::new(),
                },
            ],
        );

        register_stub_session(&server.store, app.display().to_string());
        let (mut phone, ack) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        let list_projects_request = serde_json::to_value(ClientMessage::ListProjects).unwrap();
        phone
            .send(Message::Text(list_projects_request.to_string()))
            .await
            .unwrap();
        let projects = next_json(&mut phone).await.unwrap();

        let reply = |request_id: &str, result: StartSessionResult| {
            serde_json::to_value(ServerMessage::StartSessionResult {
                request_id: request_id.into(),
                result,
            })
            .unwrap()
        };
        let started = StartSessionResult::Started {
            session_uid: "01K1B3XQ8ZC0DE5FGH7JKMNPQR".into(),
            cwd: None,
        };
        let failed = |reason: StartFailure, detail: &str| StartSessionResult::Failed {
            reason,
            detail: detail.into(),
        };
        let starts = crate::start_session::Starts::default();
        let first = starts.once("r-repeat", async { started.clone() }).await;
        let again = starts
            .once("r-repeat", async {
                failed(StartFailure::LaunchFailed, "a second start ran")
            })
            .await;

        serde_json::json!({
            "hello_ack_capabilities": ack["capabilities"],
            "list_projects_request": list_projects_request,
            "start_session_request": serde_json::to_value(ClientMessage::StartSession {
                request_id: "r1".into(),
                path: app.display().to_string(),
                agent: AgentKind::Claude,
                prompt: Some("fix the \"login\" test; then run it\nand commit;".into()),
                worktree: None,
                model: None,
                trust: None,
                attachments: Vec::new(),
                effort: None,
                permission_mode: None,
                mode_confirmed: false,
            })
            .unwrap(),
            "projects": projects,
            "start_started": reply("r1", started),
            "start_failed_folder_missing": reply(
                "r2",
                failed(
                    StartFailure::FolderMissing,
                    &format!("{} no longer exists", gone.display())
                )
            ),
            "start_failed_agent_missing": reply(
                "r3",
                failed(
                    StartFailure::AgentMissing,
                    "could not find the codex binary: install Codex"
                )
            ),
            "start_failed_launch_failed": reply(
                "r4",
                failed(StartFailure::LaunchFailed, "creating tmux session cc-3")
            ),
            "start_repeat": [reply("r-repeat", first), reply("r-repeat", again)],
        })
    }

    /// The `private_transport` capability says whether this connection's bytes
    /// are unreadable in transit, over every transport the daemon serves.
    ///
    /// It is a fact about the wire, so a paired device and the bootstrap token
    /// are told the same. The `ws_allow_plaintext` rows are the ones that matter:
    /// the listener admits the connection on the operator's word, and that word
    /// is about their network, not about the bytes on it.
    #[tokio::test]
    async fn private_transport_is_true_only_where_the_bytes_cannot_be_read_in_transit() {
        let (daemon, _device) = daemon_with_a_device();
        let paired = || {
            AuthOutcome::Device(Box::new(crate::store::DeviceRow {
                device_id: "dev-1".into(),
                name: "iPhone".into(),
                created_at: protocol::time::now_rfc3339(),
                last_seen_at: None,
                revoked_at: None,
                tailnet_node: None,
                paired_before_nodes: false,
                kind: None,
            }))
        };
        let private = |tls_active: bool, trust: PlaintextTrust, outcome: AuthOutcome| {
            let daemon = Arc::clone(&daemon);
            async move {
                match hello_ack(
                    &daemon,
                    outcome,
                    tls_active,
                    tls_active || trust.is_private(),
                )
                .await
                .expect("this device reads cleanly, so the ack builds")
                {
                    ServerMessage::HelloAck { capabilities, .. } => capabilities.private_transport,
                    other => panic!("hello_ack must answer an ack, got {other:?}"),
                }
            }
        };

        assert!(
            private(false, PlaintextTrust::TrustedPath, paired()).await,
            "loopback and this Mac's tailnet address are private already"
        );
        assert!(
            private(true, PlaintextTrust::RequireTls, paired()).await,
            "and so is wss, on any listener"
        );
        assert!(
            !private(false, PlaintextTrust::OperatorAllowed, paired()).await,
            "ws_allow_plaintext admits the connection; it does not make the LAN private"
        );
        assert!(
            private(true, PlaintextTrust::TrustedPath, AuthOutcome::Static).await,
            "the bootstrap token is told the same fact about the same wire"
        );
        assert!(
            !private(false, PlaintextTrust::OperatorAllowed, AuthOutcome::Static).await,
            "and the operator's LAN is not private for it either"
        );
    }

    /// **215 G1 at the wire: a `set_mode` frame that does not say the person confirmed Bypass
    /// permissions is refused.** The frame as an app without the confirmation sends it, with no
    /// `confirmed`, to a Claude run this daemon knows, is answered with the confirmation
    /// refusal: ccd checks the mode before it looks for the run's host.
    #[tokio::test]
    async fn a_set_mode_frame_without_the_confirmation_is_refused() {
        let (server, _) = live_server(protocol::config::Config::default()).await;
        let uid = "01K1B3XQ8ZC0DE5FGH7JKMNPQR";
        hosting_a_claude_run(&server.daemon, uid);
        let (mut phone, _) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        let frame = serde_json::json!({"type": "set_mode", "session_id": uid,
            "request_id": "mode-1", "mode": "bypassPermissions"});
        phone.send(Message::Text(frame.to_string())).await.unwrap();
        let answer = loop {
            let reply = next_json(&mut phone).await.expect("an answer to set_mode");
            if reply["type"] == "setting_result" {
                break reply;
            }
        };
        assert_eq!(answer["request_id"], "mode-1", "{answer}");
        assert_eq!(
            answer["result"]["reason"],
            "Turning on Full Access needs your confirmation in the app; nothing was changed.",
            "{answer}"
        );
    }

    /// On the LAN the operator switched on with `ws_allow_plaintext`, a
    /// paired device may start sessions and browse folders, as it may read, answer and
    /// say there. The bootstrap token still may not, and the ack does not call the LAN
    /// private. The list's agent check asks the test's own claude.
    #[tokio::test]
    async fn a_paired_device_on_the_operator_allowed_lan_may_start_and_browse() {
        let _env = crate::ProcessEnvRead::take();
        let root = std::env::temp_dir().join(format!(
            "ccd-lan-start-{}-{}",
            std::process::id(),
            protocol::time::now_unix_ms()
        ));
        let (claude, _) = crate::start_session::test_claude(&root);
        let (server, _) = live_server_on(
            protocol::config::Config {
                claude_bin: Some(claude.display().to_string()),
                codex_bin: Some(
                    crate::start_session::test_codex(&claude)
                        .display()
                        .to_string(),
                ),
                ..Default::default()
            },
            Arc::new(crate::apns::LoggingPushSender::new()),
            PlaintextTrust::OperatorAllowed,
        )
        .await;
        server.store.fixture_account("claude");
        let list = Message::Text(r#"{"type":"list_projects"}"#.into());

        let (mut bootstrap, ack) = server.hello(protocol::PROTOCOL_VERSION, None).await;
        assert_eq!(ack["capabilities"]["start_session"], false, "{ack}");
        bootstrap.send(list.clone()).await.unwrap();
        let refused = next_json(&mut bootstrap).await.unwrap();
        assert_eq!(refused["code"], "not_authorised", "{refused}");

        let (mut phone, ack) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        assert_eq!(ack["capabilities"]["start_session"], true, "{ack}");
        assert_eq!(ack["capabilities"]["browse_folders"], true, "{ack}");
        assert_eq!(ack["capabilities"]["private_transport"], false, "{ack}");
        phone.send(list).await.unwrap();
        let reply = match next_frame(&mut phone, Duration::from_secs(30)).await {
            Frame::Json(reply) => reply,
            _ => panic!("no projects reply within 30 s"),
        };
        assert_eq!(reply["type"], "projects", "{reply}");
        assert_eq!(reply["agents"][0]["agent"], "claude", "{reply}");
        assert_eq!(
            reply["agents"][0]["available"], true,
            "the stub claude was asked: {reply}"
        );
        assert_eq!(reply["agents"][0]["signed_in"], true, "{reply}");
        std::fs::remove_dir_all(&root).unwrap();
    }

    /// **A run's shell is offered, and served, only to a paired device on a private transport**: never to the
    /// bootstrap token, never over the plaintext LAN the operator allowed, and an open the gate lets through still
    /// names a run the daemon has, or is closed `not_live`.
    #[tokio::test]
    async fn a_runs_shell_is_only_for_a_paired_device_on_a_private_transport() {
        let open = Message::Text(
            r#"{"type":"terminal_open","attachment_id":"t1","session_id":"01NOSUCHRUN","cols":80,"rows":24,"output_credit":65536,"takeover":true}"#.into(),
        );
        let (server, _) = live_server(protocol::config::Config::default()).await;
        let (mut bootstrap, ack) = server.hello(protocol::PROTOCOL_VERSION, None).await;
        assert_eq!(ack["capabilities"]["run_terminal"], false, "{ack}");
        bootstrap.send(open.clone()).await.unwrap();
        let refused = next_json(&mut bootstrap).await.unwrap();
        assert_eq!(refused["type"], "terminal_closed", "{refused}");
        assert_eq!(refused["reason"], "not_authorised", "{refused}");
        let (mut phone, ack) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        assert_eq!(ack["capabilities"]["run_terminal"], true, "{ack}");
        phone.send(open.clone()).await.unwrap();
        let unknown = next_json(&mut phone).await.unwrap();
        assert_eq!(unknown["type"], "terminal_closed", "{unknown}");
        assert_eq!(unknown["reason"], "not_live", "{unknown}");

        let (lan, _) = live_server_on(
            protocol::config::Config::default(),
            Arc::new(crate::apns::LoggingPushSender::new()),
            PlaintextTrust::OperatorAllowed,
        )
        .await;
        let (mut phone, ack) = lan
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        assert_eq!(ack["capabilities"]["run_terminal"], false, "{ack}");
        phone.send(open).await.unwrap();
        let refused = next_json(&mut phone).await.unwrap();
        assert_eq!(refused["reason"], "not_authorised", "{refused}");
    }

    /// **A computer's GitHub account is read only for a paired device**: the bootstrap token is refused and not
    /// told it is offered; a paired device is, and gets the login gh answers, or the state when gh has none.
    #[cfg(unix)]
    #[tokio::test]
    async fn a_computers_github_account_is_read_for_a_paired_device_only() {
        use std::os::unix::fs::PermissionsExt;
        let _env = crate::ProcessEnvRead::take();
        let dir = std::env::temp_dir().join(format!("ccd-gh-account-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let gh = dir.join("gh");
        std::fs::write(&gh, "#!/bin/sh\necho '{\"login\":\"octocat\"}'\n").unwrap();
        std::fs::set_permissions(&gh, std::fs::Permissions::from_mode(0o755)).unwrap();
        let ask = Message::Text(
            serde_json::to_string(&ClientMessage::GetGithubAccount {
                request_id: "g1".into(),
            })
            .unwrap(),
        );

        let (server, _) = live_server(protocol::config::Config {
            gh_bin: Some(gh.to_str().unwrap().into()),
            ..protocol::config::Config::default()
        })
        .await;
        let (mut bootstrap, ack) = server.hello(protocol::PROTOCOL_VERSION, None).await;
        assert!(ack["capabilities"].get("github_account").is_none(), "{ack}");
        bootstrap.send(ask.clone()).await.unwrap();
        let refused = next_json(&mut bootstrap).await.unwrap();
        assert_eq!(refused["code"], "not_authorised", "{refused}");

        let (mut phone, ack) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        assert_eq!(ack["capabilities"]["github_account"], true, "{ack}");
        phone.send(ask.clone()).await.unwrap();
        let account = next_json(&mut phone).await.unwrap();
        assert_eq!(
            account,
            serde_json::json!({"type": "github_account", "request_id": "g1",
                "gh": "signed_in", "login": "octocat"})
        );

        let (without_gh, _) = live_server(protocol::config::Config::default()).await;
        let (mut phone, _) = without_gh
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        phone.send(ask).await.unwrap();
        let account = next_json(&mut phone).await.unwrap();
        assert_eq!(
            account,
            serde_json::json!({"type": "github_account", "request_id": "g1", "gh": "missing"})
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// **A conversation is continued with another agent only for a paired device on a private transport**: the brief
    /// is the conversation's own text, so the bootstrap token and the plaintext LAN the operator allowed are refused,
    /// and are not told it is offered; a paired device is, and its request for a run the computer does not have is
    /// answered in the person's words, and so is a cancel of a summary it does not hold.
    #[tokio::test]
    async fn a_conversation_is_continued_only_for_a_paired_device_on_a_private_transport() {
        let preview = Message::Text(
            r#"{"type":"preview_handoff","session_id":"01NOSUCHRUN","request_id":"h1","agent":"codex","model":"m"}"#
                .into(),
        );
        let offered = |ack: &serde_json::Value| {
            ack["capabilities"]["provider_handoff"]
                .as_bool()
                .unwrap_or(false)
        };
        let refusal = |frame: &serde_json::Value| {
            frame["result"]["detail"]
                .as_str()
                .unwrap_or_default()
                .to_string()
        };
        let (server, _) = live_server(protocol::config::Config::default()).await;
        let (mut bootstrap, ack) = server.hello(protocol::PROTOCOL_VERSION, None).await;
        assert!(!offered(&ack), "{ack}");
        bootstrap.send(preview.clone()).await.unwrap();
        let refused = next_json(&mut bootstrap).await.unwrap();
        assert_eq!(refused["type"], "handoff_result", "{refused}");
        assert_eq!(refused["request_id"], "h1", "{refused}");
        assert_eq!(refusal(&refused), HANDOFF_NOT_ALLOWED, "{refused}");
        let (mut phone, ack) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        assert!(offered(&ack), "{ack}");
        phone.send(preview.clone()).await.unwrap();
        let unknown = next_json(&mut phone).await.unwrap();
        assert_eq!(
            refusal(&unknown),
            "There is no such session on this computer.",
            "{unknown}"
        );
        let cancel = Message::Text(
            r#"{"type":"cancel_handoff","request_id":"c1","token":"no-such-token"}"#.into(),
        );
        phone.send(cancel.clone()).await.unwrap();
        let unheld = next_json(&mut phone).await.unwrap();
        assert_eq!(unheld["type"], "handoff_result", "{unheld}");
        assert_eq!(unheld["request_id"], "c1", "{unheld}");
        assert_eq!(unheld["session_id"], "", "{unheld}");
        assert_eq!(unheld["result"]["status"], "refused", "{unheld}");
        assert_eq!(
            refusal(&unheld),
            "That summary is out of date. Look at the conversation again.",
            "{unheld}"
        );
        bootstrap.send(cancel.clone()).await.unwrap();
        let refused = next_json(&mut bootstrap).await.unwrap();
        assert_eq!(refusal(&refused), HANDOFF_NOT_ALLOWED, "{refused}");

        let (lan, _) = live_server_on(
            protocol::config::Config::default(),
            Arc::new(crate::apns::LoggingPushSender::new()),
            PlaintextTrust::OperatorAllowed,
        )
        .await;
        let (mut phone, ack) = lan
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        assert!(!offered(&ack), "{ack}");
        phone.send(preview).await.unwrap();
        let refused = next_json(&mut phone).await.unwrap();
        assert_eq!(refusal(&refused), HANDOFF_NOT_ALLOWED, "{refused}");
        phone.send(cancel).await.unwrap();
        let refused = next_json(&mut phone).await.unwrap();
        assert_eq!(refusal(&refused), HANDOFF_NOT_ALLOWED, "{refused}");
    }

    /// A stub claude for a list test, signed out, and a live server whose check asks
    /// it; the folder to remove after.
    async fn list_rig(tag: &str) -> (std::path::PathBuf, std::path::PathBuf, LiveServer) {
        let root = std::env::temp_dir().join(format!(
            "ccd-{tag}-{}-{}",
            std::process::id(),
            protocol::time::now_unix_ms()
        ));
        let (claude, _) = crate::start_session::test_claude(&root);
        let (server, _) = live_server(protocol::config::Config {
            claude_bin: Some(claude.display().to_string()),
            codex_bin: Some(
                crate::start_session::test_codex(&claude)
                    .display()
                    .to_string(),
            ),
            ..Default::default()
        })
        .await;
        server.store.fixture_account("claude");
        let rig = (root, claude, server);
        say_signed_in(&rig.1, false);
        rig
    }

    /// What the stub claude's `auth status` says: signed in, or signed out as
    /// 2.1.268 says it (exit 1).
    fn say_signed_in(claude: &std::path::Path, signed_in: bool) {
        let file = |what: &str| format!("{}.{what}", claude.display());
        std::fs::write(
            file("auth"),
            format!("{{\n  \"loggedIn\": {signed_in}\n}}\n"),
        )
        .unwrap();
        std::fs::write(file("auth_exit"), if signed_in { "0" } else { "1" }).unwrap();
    }

    /// What a `projects` frame says of Claude Code's sign-in.
    fn claude_signed_in(frame: &ServerMessage) -> Option<bool> {
        match frame {
            ServerMessage::Projects { agents, .. } => agents
                .iter()
                .find(|agent| agent.agent == protocol::agent::AgentKind::Claude)
                .and_then(|agent| agent.signed_in),
            other => panic!("not a projects frame: {other:?}"),
        }
    }

    /// **A list answers again when the check it started finds the agents changed**
    /// (B17). The first list waits for its check and is answered once. After the
    /// stub claude signs in, the next list is answered from the last check (signed
    /// out) at once, while its own check is still held, and then with what that
    /// check found, the same folder in both. With nothing changed, a list is
    /// answered once.
    #[tokio::test]
    async fn a_list_answers_again_when_its_check_finds_a_change() {
        let _env = crate::ProcessEnvRead::take();
        let (root, claude, server) = list_rig("list-again").await;
        let app = root.join("app");
        std::fs::create_dir_all(&app).unwrap();
        register_stub_session(&server.store, app.display().to_string());
        let folders = |frame: &ServerMessage| match frame {
            ServerMessage::Projects { projects, .. } => projects
                .iter()
                .map(|project| project.path.clone())
                .collect::<Vec<_>>(),
            other => panic!("not a projects frame: {other:?}"),
        };
        let (replies, mut sent) = tokio::sync::mpsc::unbounded_channel();
        let drain = |sent: &mut tokio::sync::mpsc::UnboundedReceiver<ServerMessage>| {
            let mut said = Vec::new();
            while let Ok(frame) = sent.try_recv() {
                assert_eq!(
                    folders(&frame),
                    [app.display().to_string()],
                    "every frame's folder"
                );
                said.push(claude_signed_in(&frame));
            }
            said
        };
        crate::start_session::list_projects(&server.daemon, &replies).await;
        assert_eq!(
            drain(&mut sent),
            [Some(false)],
            "the first list waits for its check"
        );

        say_signed_in(&claude, true);
        let hold = format!("{}.auth_hold", claude.display());
        std::fs::write(&hold, "").unwrap();
        let listing = tokio::spawn({
            let (daemon, replies) = (Arc::clone(&server.daemon), replies.clone());
            async move { crate::start_session::list_projects(&daemon, &replies).await }
        });
        let answer = tokio::time::timeout(Duration::from_secs(10), sent.recv())
            .await
            .expect("answered while its check is held")
            .unwrap();
        assert_eq!(
            claude_signed_in(&answer),
            Some(false),
            "the last check's answer"
        );
        assert_eq!(folders(&answer), [app.display().to_string()]);
        assert!(
            sent.try_recv().is_err(),
            "nothing more while the check is held"
        );
        std::fs::remove_file(&hold).unwrap();
        listing.await.unwrap();
        assert_eq!(drain(&mut sent), [Some(true)], "then what the check found");

        crate::start_session::list_projects(&server.daemon, &replies).await;
        assert_eq!(
            drain(&mut sent),
            [Some(true)],
            "nothing changed: one answer"
        );
        std::fs::remove_dir_all(&root).unwrap();
    }

    /// **Over the wire, the second answer reaches the device that listed**: it
    /// lists (signed out), the stub claude signs in, and the next list gets the
    /// last check's answer and then the new one.
    #[tokio::test]
    async fn the_device_that_listed_hears_what_its_check_found() {
        let _env = crate::ProcessEnvRead::take();
        let (root, claude, server) = list_rig("list-again-wire").await;
        let (mut phone, _) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        async fn next_projects(
            socket: &mut tokio_tungstenite::WebSocketStream<TcpStream>,
        ) -> Option<bool> {
            loop {
                match next_frame(socket, Duration::from_secs(30)).await {
                    Frame::Json(frame) if frame["type"] == "projects" => {
                        let frame: ServerMessage = serde_json::from_value(frame).unwrap();
                        return claude_signed_in(&frame);
                    }
                    Frame::Json(_) => continue,
                    Frame::Closed | Frame::Silent => panic!("no projects frame within 30 s"),
                }
            }
        }
        let list = || Message::Text(r#"{"type":"list_projects"}"#.into());
        phone.send(list()).await.unwrap();
        assert_eq!(next_projects(&mut phone).await, Some(false));
        say_signed_in(&claude, true);
        phone.send(list()).await.unwrap();
        assert_eq!(
            next_projects(&mut phone).await,
            Some(false),
            "the last check's answer"
        );
        assert_eq!(
            next_projects(&mut phone).await,
            Some(true),
            "then what its check found"
        );
        std::fs::remove_dir_all(&root).unwrap();
    }

    /// One list from a paired device on a fresh live server whose check asks a stub
    /// claude, and the lines [`crate::start_session::claude_env_log`] gained meanwhile:
    /// what the stub's runs saw of `HOME`, `PATH` and `XPC_SERVICE_NAME`.
    async fn canary_of_one_list(tag: &str) -> Vec<String> {
        let log = crate::start_session::claude_env_log();
        let from = std::fs::metadata(&log).map_or(0, |meta| meta.len() as usize);
        let root = std::env::temp_dir().join(format!(
            "ccd-{tag}-{}-{}",
            std::process::id(),
            protocol::time::now_unix_ms()
        ));
        let (claude, _) = crate::start_session::test_claude(&root);
        let (server, _) = live_server(protocol::config::Config {
            claude_bin: Some(claude.display().to_string()),
            codex_bin: Some(
                crate::start_session::test_codex(&claude)
                    .display()
                    .to_string(),
            ),
            ..Default::default()
        })
        .await;
        let (mut phone, _) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        phone
            .send(Message::Text(r#"{"type":"list_projects"}"#.into()))
            .await
            .unwrap();
        match next_frame(&mut phone, Duration::from_secs(30)).await {
            Frame::Json(reply) => assert_eq!(reply["type"], "projects", "{reply}"),
            _ => panic!("no projects reply within 30 s"),
        }
        std::fs::remove_dir_all(&root).unwrap();
        let said = std::fs::read_to_string(&log).unwrap_or_default();
        said.get(from..)
            .unwrap_or_default()
            .lines()
            .map(str::to_string)
            .collect()
    }

    /// **A list never runs in a `HOME` another test set**: the check that fails when
    /// a writer no longer takes the process-environment lock. A thread installs a fake
    /// `HOME`, says so, and lets it go by itself 3 s later; only then does this test
    /// list. With the lock, the list waits for the writer, so the stub claude never
    /// sees the fake `HOME`. Without it, the probe runs in it. The writer never waits
    /// for the reader, so this cannot deadlock. Ignored: it holds a writer for 3 s, so
    /// it is run alone.
    #[tokio::test]
    #[ignore = "holds the process-environment lock's writer for 3 s: run alone"]
    async fn a_list_never_runs_in_a_home_another_test_set() {
        let (placed, in_place) = std::sync::mpsc::channel();
        let writer = std::thread::spawn(move || {
            let home = crate::legacy_credentials::test_support::FakeHome::new("mf1");
            placed.send(()).unwrap();
            std::thread::sleep(Duration::from_secs(3));
            drop(home);
        });
        in_place.recv().unwrap();
        let _env = crate::ProcessEnvRead::take();
        let lines = canary_of_one_list("mf1").await;
        writer.join().unwrap();
        assert!(!lines.is_empty(), "the stub claude was run");
        assert!(
            lines.iter().all(|line| !line.contains("/ccd-home-")),
            "a probe ran in the fake HOME: {lines:?}"
        );
    }

    /// **A list never takes the service branch for a label another test set**: the
    /// same shape as `a_list_never_runs_in_a_home_another_test_set`, with
    /// [`crate::LaunchdLabelEnv`] setting this build's own launchd label, which sends
    /// `phone_environment` to launchd's session environment (`XPC_SERVICE_NAME=0`).
    /// Run where the process itself has none of 0, as under `env -i`. Ignored: it
    /// holds a writer for 3 s, so it is run alone.
    #[cfg(target_os = "macos")]
    #[tokio::test]
    #[ignore = "holds the process-environment lock's writer for 3 s: run alone"]
    async fn a_list_never_takes_the_service_branch_for_a_label_another_test_set() {
        let (placed, in_place) = std::sync::mpsc::channel();
        let writer = std::thread::spawn(move || {
            let label = crate::LaunchdLabelEnv::take();
            label.set(Some(protocol::launchd_label()));
            placed.send(()).unwrap();
            std::thread::sleep(Duration::from_secs(3));
            drop(label);
        });
        in_place.recv().unwrap();
        let _env = crate::ProcessEnvRead::take();
        assert_ne!(
            std::env::var_os("XPC_SERVICE_NAME").as_deref(),
            Some(std::ffi::OsStr::new("0")),
            "this process's own XPC_SERVICE_NAME is 0: run it under env -i"
        );
        let lines = canary_of_one_list("mf2").await;
        writer.join().unwrap();
        assert!(!lines.is_empty(), "the stub claude was run");
        assert!(
            lines
                .iter()
                .all(|line| !line.ends_with("XPC_SERVICE_NAME=0")),
            "a probe took the service branch: {lines:?}"
        );
    }

    /// A run may start without a first message: a start with none, an empty one or one of
    /// only white space goes on to the ordinary checks, as a start with one does.
    #[tokio::test]
    async fn a_start_without_a_first_message_goes_on_to_the_ordinary_checks() {
        let _env = crate::ProcessEnvRead::take();
        let (server, _) = live_server(protocol::config::Config::default()).await;
        server.store.fixture_account("claude");
        let (mut phone, _) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        let start = |request_id: &str, prompt: Option<&str>| {
            Message::Text(
                serde_json::to_string(&ClientMessage::StartSession {
                    request_id: request_id.into(),
                    path: "/nonexistent-codeconnect-start-folder".into(),
                    agent: protocol::agent::AgentKind::Claude,
                    prompt: prompt.map(str::to_string),
                    worktree: None,
                    model: None,
                    trust: None,
                    attachments: Vec::new(),
                    effort: None,
                    permission_mode: None,
                    mode_confirmed: false,
                })
                .unwrap(),
            )
        };
        let result = |reply: serde_json::Value| reply["result"].clone();
        for (id, prompt) in [
            ("r-none", None),
            ("r-empty", Some("")),
            ("r-blank", Some(" \n\t")),
            ("r-said", Some("fix the tests")),
        ] {
            phone.send(start(id, prompt)).await.unwrap();
            let reply = loop {
                let message = next_json(&mut phone).await.expect("a start_session_result");
                if message["type"] == "start_session_result" {
                    break message;
                }
            };
            assert_eq!(reply["request_id"], id, "{reply}");
            assert_eq!(result(reply.clone())["reason"], "folder_missing", "{reply}");
        }
    }

    /// The folders' answers to "trust this folder?" are listed, changed and
    /// forgotten by a paired device, each request answered with the whole list.
    /// The bootstrap token is refused all three.
    #[tokio::test]
    async fn folder_answers_are_listed_changed_and_forgotten_by_a_paired_device() {
        use protocol::host::Trust;
        let (server, _) = live_server(protocol::config::Config::default()).await;
        let frame =
            |message: ClientMessage| Message::Text(serde_json::to_string(&message).unwrap());
        let set = |request_id: &str, path: &str, trust: Trust| {
            frame(ClientMessage::SetFolderTrust {
                request_id: request_id.into(),
                path: path.into(),
                trust,
            })
        };
        let forget = |request_id: &str, path: &str| {
            frame(ClientMessage::ForgetFolderTrust {
                request_id: request_id.into(),
                path: path.into(),
            })
        };
        let list = |request_id: &str| {
            frame(ClientMessage::ListFolderTrust {
                request_id: request_id.into(),
            })
        };

        let (mut bootstrap, _) = server.hello(protocol::PROTOCOL_VERSION, None).await;
        for refused in [
            list("b1"),
            set("b2", "/srv/a", Trust::Trusted),
            forget("b3", "/srv/a"),
        ] {
            bootstrap.send(refused).await.unwrap();
            let reply = next_json(&mut bootstrap).await.unwrap();
            assert_eq!(reply["code"], "not_authorised", "{reply}");
        }

        let (mut phone, _) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        /// Sends `message` and returns its `folder_trust` reply's folders as
        /// sorted `[path, trust]` pairs.
        async fn ask(
            phone: &mut tokio_tungstenite::WebSocketStream<TcpStream>,
            message: Message,
            request_id: &str,
        ) -> serde_json::Value {
            phone.send(message).await.unwrap();
            let reply = loop {
                let reply = next_json(phone).await.expect("a folder_trust reply");
                if reply["type"] == "folder_trust" {
                    break reply;
                }
            };
            assert_eq!(reply["request_id"], request_id, "{reply}");
            let mut folders: Vec<(String, String)> = reply["folders"]
                .as_array()
                .unwrap()
                .iter()
                .map(|folder| {
                    (
                        folder["path"].as_str().unwrap().to_string(),
                        folder["trust"].as_str().unwrap().to_string(),
                    )
                })
                .collect();
            folders.sort();
            serde_json::json!(folders)
        }
        assert_eq!(
            ask(&mut phone, list("t1"), "t1").await,
            serde_json::json!([])
        );
        assert_eq!(
            ask(&mut phone, set("t2", "/srv/a", Trust::Trusted), "t2").await,
            serde_json::json!([["/srv/a", "trusted"]])
        );
        assert_eq!(
            ask(&mut phone, set("t3", "/srv/b", Trust::NotTrusted), "t3").await,
            serde_json::json!([["/srv/a", "trusted"], ["/srv/b", "not_trusted"]])
        );
        assert_eq!(
            ask(&mut phone, set("t4", "/srv/a", Trust::NotTrusted), "t4").await,
            serde_json::json!([["/srv/a", "not_trusted"], ["/srv/b", "not_trusted"]])
        );
        assert_eq!(
            ask(&mut phone, forget("t5", "/srv/a"), "t5").await,
            serde_json::json!([["/srv/b", "not_trusted"]])
        );
        assert_eq!(
            ask(&mut phone, list("t6"), "t6").await,
            serde_json::json!([["/srv/b", "not_trusted"]])
        );
    }

    /// **Every accounts call answers at once, and what the agents say follows by push** (0e's rule, 2026-11-23): an
    /// add answers within a bound while its agent takes 3 s to say whether it is signed in, which then arrives pushed;
    /// a sign-in answers at once and, at the login's end, its sign-in and its own facts are pushed with no list; and a
    /// list right after a fresh read answers from what is held and starts no agent.
    #[tokio::test]
    async fn an_accounts_call_answers_at_once_and_what_its_agent_says_follows_by_push() {
        let _env = crate::ProcessEnvRead::take();
        use protocol::agent::AgentKind;
        let agents =
            std::env::temp_dir().join(format!("ccw-push.{}", &protocol::uid::new().unwrap()[20..]));
        std::fs::create_dir_all(&agents).unwrap();
        let codex = crate::accounts::tests::stand_in_codex(&agents);
        std::fs::write(agents.join("slowstatus"), "").unwrap();
        let claude = agents.join("signed-out");
        std::fs::write(&claude, "#!/bin/sh\nexit 1\n").unwrap();
        std::process::Command::new("chmod")
            .arg("755")
            .arg(&claude)
            .status()
            .unwrap();
        let (server, _) = live_server(protocol::config::Config {
            codex_bin: Some(codex.display().to_string()),
            claude_bin: Some(claude.display().to_string()),
            ..protocol::config::Config::default()
        })
        .await;
        let (mut phone, _) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        let send = |message: ClientMessage| Message::Text(serde_json::to_string(&message).unwrap());
        // The next frame of `type` naming `request` (a pushed listing names none) that `wanted` accepts, within 20 s.
        async fn until(
            phone: &mut tokio_tungstenite::WebSocketStream<TcpStream>,
            request: Option<&str>,
            wanted: impl Fn(&serde_json::Value) -> bool,
        ) -> serde_json::Value {
            let started = std::time::Instant::now();
            while started.elapsed() < Duration::from_secs(20) {
                if let Frame::Json(frame) = next_frame(phone, Duration::from_secs(1)).await {
                    if frame["type"] == "accounts"
                        && frame["request_id"].as_str() == request
                        && wanted(&frame)
                    {
                        return frame;
                    }
                }
            }
            panic!("no such frame within 20 s");
        }
        let runs = || std::fs::read_to_string(agents.join("runs")).unwrap_or_default();

        // Adding completes the provider's login before returning a row. Facts follow by push.
        phone
            .send(send(ClientMessage::AddAccount {
                in_app: true,
                method: None,
                request_id: "p1".into(),
                agent: AgentKind::Codex,
                label: "B".into(),
            }))
            .await
            .unwrap();
        let added = until(&mut phone, Some("p1"), |_| true).await;
        let b = added["accounts"][0]["id"].as_str().unwrap();
        assert_eq!(server.store.accounts().unwrap()[0].id, b);
        let read = until(&mut phone, None, |frame| {
            frame["accounts"][0]["signed_in"] == true
                && frame["accounts"][0]["facts"]["email"].is_string()
        })
        .await;
        assert_eq!(
            read["accounts"][0]["facts"]["email"],
            format!("{b}@example.test")
        );

        // Listed right after: answered from what is held, and no agent started.
        let before = runs();
        phone
            .send(send(ClientMessage::ListAccounts {
                request_id: "p3".into(),
            }))
            .await
            .unwrap();
        let listed = until(&mut phone, Some("p3"), |_| true).await;
        assert_eq!(listed["accounts"][0]["signed_in"], true, "{listed}");
        tokio::time::sleep(Duration::from_secs(2)).await;
        assert_eq!(
            runs(),
            before,
            "a list right after a fresh read started an agent"
        );

        // Removed: answered once its own logout is done, not after the other accounts' sign-ins are asked again.
        phone
            .send(send(ClientMessage::AddAccount {
                in_app: true,
                method: None,
                request_id: "p4".into(),
                agent: AgentKind::Codex,
                label: "X".into(),
            }))
            .await
            .unwrap();
        let added = until(&mut phone, Some("p4"), |_| true).await;
        let x = added["accounts"].as_array().unwrap().last().unwrap()["id"]
            .as_str()
            .unwrap()
            .to_string();
        let started = std::time::Instant::now();
        phone
            .send(send(ClientMessage::RemoveAccount {
                request_id: "p5".into(),
                account_id: x,
            }))
            .await
            .unwrap();
        let removed = until(&mut phone, Some("p5"), |_| true).await;
        assert!(
            started.elapsed() < Duration::from_secs(2),
            "removed in {:?}",
            started.elapsed()
        );
        assert_eq!(
            removed["accounts"].as_array().unwrap().len(),
            1,
            "{removed}"
        );
        let _ = std::fs::remove_dir_all(&agents);
    }

    #[tokio::test]
    async fn reopening_a_cancelled_login_waits_for_its_cleanup() {
        let _env = crate::ProcessEnvRead::take();
        let dir = std::env::temp_dir().join(protocol::uid::new().unwrap());
        std::fs::create_dir(&dir).unwrap();
        let claude = crate::accounts::tests::stand_in_claude(&dir);
        let script = std::fs::read_to_string(&claude).unwrap()
            .replace("then echo https://", "then if mkdir \"$here/first\" 2>/dev/null; then echo https://claude.ai/oauth/authorize?fixture; sleep 30; fi; echo https://")
            .replace("then rm -f", "then touch \"$here/cleaning\"; sleep 0.6; rm -f");
        std::fs::write(&claude, script).unwrap();
        let (server, _) = live_server(protocol::config::Config {
            claude_bin: Some(claude.display().to_string()),
            ..Default::default()
        })
        .await;
        let (mut socket, _) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        let add = |id: &str| {
            Message::Text(
                serde_json::to_string(&ClientMessage::AddAccount {
                    request_id: id.into(),
                    agent: protocol::agent::AgentKind::Claude,
                    label: id.into(),
                    in_app: true,
                    method: None,
                })
                .unwrap(),
            )
        };
        socket.send(add("first")).await.unwrap();
        loop {
            let frame = next_json(&mut socket).await.unwrap();
            if frame["request_id"] == "first" {
                assert_eq!(frame["type"], "account_login_started", "{frame}");
                break;
            }
        }
        socket
            .send(Message::Text(
                serde_json::to_string(&ClientMessage::CancelAccountLogin {
                    request_id: "first".into(),
                })
                .unwrap(),
            ))
            .await
            .unwrap();
        // Ending the login may take all of `claude_host::TERM_GRACE`.
        tokio::time::timeout(Duration::from_secs(15), async {
            while !dir.join("cleaning").exists() {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .expect("the first slot must be logging out when Accounts is reopened");
        socket.send(add("second")).await.unwrap();
        loop {
            let frame = next_json(&mut socket).await.unwrap();
            if frame["request_id"] == "second" && frame["type"] != "account_login_started" {
                assert_eq!(frame["type"], "accounts", "{frame}");
                assert!(frame["signed_in_account_id"].is_string());
                break;
            }
        }
        assert_eq!(server.daemon.store.accounts().unwrap().len(), 1);
        let _ = std::fs::remove_dir_all(dir);
    }

    /// **The frames the accounts page reads, in their real order** (recorded for the apps): each add's answer with its
    /// sign-in and facts not read yet, each sign-in's answer, then the pushes that fill them in: a Codex account with
    /// one usage window, a Claude Code account whose sign-in has no plan limits, and one with two windows.
    #[tokio::test]
    async fn the_accounts_pages_frames_arrive_answer_then_push() {
        let _env = crate::ProcessEnvRead::take();
        use protocol::agent::AgentKind;
        let agents =
            std::env::temp_dir().join(format!("ccw-page.{}", &protocol::uid::new().unwrap()[20..]));
        std::fs::create_dir_all(&agents).unwrap();
        let codex = crate::accounts::tests::stand_in_codex(&agents);
        let claude = crate::accounts::tests::stand_in_claude(&agents);
        // The host's usage launch: no plan limits for an account named in `nolimits-<id>`, else both windows.
        let host = agents.join("cc-agent-host");
        std::fs::write(
            &host,
            "#!/bin/sh\nif [ -e \"$(dirname \"$0\")/nolimits-$(basename \"$CLAUDE_CONFIG_DIR\")\" ]; then \
             echo '{\"available\":false,\"plan\":null,\"windows\":[]}'; else \
             echo '{\"available\":true,\"plan\":\"max\",\"windows\":[{\"name\":\"five_hour\",\"utilization\":12,\"resets_at\":1795900000},{\"name\":\"seven_day\",\"utilization\":42,\"resets_at\":1796400000}]}'; fi\n",
        )
        .unwrap();
        std::process::Command::new("chmod")
            .arg("755")
            .arg(&host)
            .status()
            .unwrap();
        let (server, _) = live_server(protocol::config::Config {
            codex_bin: Some(codex.display().to_string()),
            claude_bin: Some(claude.display().to_string()),
            agent_host_bin: Some(host.display().to_string()),
            ..protocol::config::Config::default()
        })
        .await;
        let (mut phone, _) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        let send = |message: ClientMessage| Message::Text(serde_json::to_string(&message).unwrap());
        let mut frames: Vec<serde_json::Value> = Vec::new();
        // Every accounts frame in the order it arrives, until one `done` accepts, within 30 s.
        async fn read_until(
            phone: &mut tokio_tungstenite::WebSocketStream<TcpStream>,
            frames: &mut Vec<serde_json::Value>,
            done: impl Fn(&serde_json::Value) -> bool,
        ) -> serde_json::Value {
            let started = std::time::Instant::now();
            while started.elapsed() < Duration::from_secs(30) {
                if let Frame::Json(frame) = next_frame(phone, Duration::from_secs(1)).await {
                    assert_ne!(
                        frame["type"], "accounts_refused",
                        "sign-in refused: {frame}"
                    );
                    if frame["type"] == "accounts" {
                        frames.push(frame.clone());
                        if done(&frame) {
                            return frame;
                        }
                    }
                }
            }
            panic!("not within 30 s: {frames:#?}");
        }
        let mut ids = Vec::new();
        let row = |frame: &serde_json::Value, id: &str| {
            frame["accounts"]
                .as_array()
                .unwrap()
                .iter()
                .find(|row| row["id"] == id)
                .cloned()
                .unwrap_or_default()
        };
        for (n, (agent, label)) in [
            (AgentKind::Codex, "B"),
            (AgentKind::Claude, "C"),
            (AgentKind::Claude, "D"),
        ]
        .into_iter()
        .enumerate()
        {
            let request = format!("add-{n}");
            phone
                .send(send(ClientMessage::AddAccount {
                    in_app: true,
                    method: None,
                    request_id: request.clone(),
                    agent,
                    label: label.into(),
                }))
                .await
                .unwrap();
            let added = read_until(&mut phone, &mut frames, |frame| {
                frame["request_id"] == request.as_str()
            })
            .await;
            let row = added["accounts"]
                .as_array()
                .unwrap()
                .iter()
                .find(|row| row["label"] == label)
                .unwrap()
                .clone();
            assert_eq!(
                (row.get("signed_in"), row.get("facts")),
                (Some(&serde_json::Value::Bool(true)), None),
                "the login has verified the account, and usage follows: {row}"
            );
            assert_eq!(added["signed_in_account_id"], row["id"]);
            let id = row["id"].as_str().unwrap().to_string();
            if n == 1 {
                std::fs::write(agents.join(format!("nolimits-{id}")), "").unwrap();
            }
            ids.push(id);
        }
        let whole = |frame: &serde_json::Value| {
            frame.get("request_id").is_none()
                && ids.iter().all(|id| {
                    row(frame, id)["signed_in"] == true
                        && row(frame, id)["facts"]["email"].is_string()
                })
                && row(frame, &ids[2])["facts"]["windows"]
                    .as_array()
                    .is_some_and(|windows| windows.len() == 2)
                && row(frame, &ids[1])["facts"]["limits_available"] == false
        };
        // The last sign-in's push may already be the whole one.
        let filled = match frames.last().filter(|frame| whole(frame)) {
            Some(frame) => frame.clone(),
            None => read_until(&mut phone, &mut frames, whole).await,
        };
        assert_eq!(
            row(&filled, &ids[0])["facts"]["windows"]
                .as_array()
                .unwrap()
                .len(),
            1,
            "{filled}"
        );
        assert_eq!(
            row(&filled, &ids[1])["facts"].get("windows"),
            None,
            "no plan limits: no window: {filled}"
        );
        assert_eq!(
            row(&filled, &ids[2])["facts"]["limits_available"],
            true,
            "{filled}"
        );
        crate::switch::window::keep(&frames, "accounts-answer-then-push-wire.json");
        let _ = std::fs::remove_dir_all(&agents);
    }

    /// **A file sent from the start box is held pending, for a paired device only, until its
    /// connection closes** (minor 50): a `put_file` naming no session lands under `.pending`,
    /// the bootstrap token is refused, and closing the phone's connection removes what no start
    /// took.
    #[tokio::test]
    async fn a_start_box_file_is_held_pending_until_its_connection_closes() {
        let (server, _) = live_server(protocol::config::Config::default()).await;
        let chunk = |id: &str| {
            Message::Text(
                serde_json::json!({"type": "put_file", "upload_id": id, "name": "a.txt",
                                   "size": 1, "offset": 0, "data": "YQ=="})
                .to_string(),
            )
        };
        let (mut bootstrap, ack) = server.hello(protocol::PROTOCOL_VERSION, None).await;
        assert_eq!(ack["capabilities"]["uploads"], false, "{ack}");
        bootstrap.send(chunk("pend-b")).await.unwrap();
        let reply = next_json(&mut bootstrap).await.unwrap();
        assert_eq!(reply["result"]["status"], "refused", "{reply}");

        let (mut phone, ack) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        assert_eq!(ack["capabilities"]["uploads"], true, "{ack}");
        phone.send(chunk("pend-p")).await.unwrap();
        let reply = next_json(&mut phone).await.unwrap();
        assert_eq!(
            reply["result"],
            serde_json::json!({"status": "received", "received": 1}),
            "{reply}"
        );
        let file = crate::uploads::root()
            .join(crate::uploads::PENDING)
            .join("pend-p")
            .join("a.txt");
        assert_eq!(std::fs::read(&file).unwrap(), b"a");
        drop(phone);
        let mut gone = false;
        for _ in 0..100 {
            if !file.exists() {
                gone = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert!(gone, "the closed connection's pending file was removed");
    }

    /// **A stopped message is settled by a paired device, once** (minor 75): advertised to it and refused to the
    /// bootstrap token; a request id the run filed no stopped notice for is `bad_request` and files nothing; a settle
    /// reaches the subscribed device as its event, and the same settle again sends nothing.
    #[tokio::test]
    async fn a_stopped_message_is_settled_by_a_paired_device_once() {
        let (server, _) = live_server(protocol::config::Config::default()).await;
        register_stub_session(&server.store, "/tmp".into());
        let uid = "01K1B3XQ8ZC0DE5FGH7JKMNPQR";
        let notice = server
            .daemon
            .ingest(crate::claude_host::not_sent_notice(uid, "uuid-1", "r-1"))
            .await
            .unwrap()
            .unwrap();
        let settle = |request_id: &str| {
            Message::Text(
                serde_json::json!({"type": "settle_not_sent", "session_id": uid,
                                   "request_id": request_id, "how": "deleted"})
                .to_string(),
            )
        };

        let (mut bootstrap, ack) = server.hello(protocol::PROTOCOL_VERSION, None).await;
        assert!(
            ack["capabilities"].get("settle_not_sent").is_none(),
            "{ack}"
        );
        bootstrap.send(settle("r-1")).await.unwrap();
        let reply = next_json(&mut bootstrap).await.unwrap();
        assert_eq!(
            (&reply["type"], &reply["code"]),
            (
                &serde_json::json!("error"),
                &serde_json::json!("not_authorised")
            ),
            "{reply}"
        );

        let (mut phone, ack) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        assert_eq!(ack["capabilities"]["settle_not_sent"], true, "{ack}");
        phone
            .send(Message::Text(
                serde_json::json!({"type": "subscribe", "session_id": uid, "after_seq": notice.seq})
                    .to_string(),
            ))
            .await
            .unwrap();
        phone.send(settle("r-unknown")).await.unwrap();
        let reply = next_json(&mut phone).await.unwrap();
        assert_eq!(
            (&reply["type"], &reply["code"]),
            (
                &serde_json::json!("error"),
                &serde_json::json!("bad_request")
            ),
            "{reply}"
        );
        phone.send(settle("r-1")).await.unwrap();
        let pushed = next_json(&mut phone).await.unwrap();
        assert_eq!(pushed["type"], "event", "{pushed}");
        assert_eq!(pushed["event"]["kind"], "send_not_sent_settled", "{pushed}");
        assert_eq!(
            pushed["event"]["payload"],
            serde_json::json!({"request_id": "r-1", "how": "deleted"}),
            "{pushed}"
        );
        phone.send(settle("r-1")).await.unwrap();
        phone
            .send(Message::Text(
                serde_json::json!({"type": "ping"}).to_string(),
            ))
            .await
            .unwrap();
        let next = next_json(&mut phone).await.unwrap();
        assert_eq!(
            next["type"], "pong",
            "a repeat sends nothing before the pong: {next}"
        );
    }

    /// **A run's repository is read for a paired device only** (minor 58): advertised to it
    /// and not to the bootstrap token, which is refused; the paired device gets the run's
    /// branch, and a run outside a repository answers with a note.
    #[tokio::test]
    async fn a_runs_repository_is_read_for_a_paired_device_only() {
        let (server, _) = live_server(protocol::config::Config::default()).await;
        let repo = std::env::temp_dir().join(format!(
            "ccd-rungit-ws-{}-{}",
            std::process::id(),
            protocol::time::now_unix_ms()
        ));
        std::fs::create_dir_all(&repo).unwrap();
        let git = crate::git::git_bin(None).expect("git must be installed");
        let status = std::process::Command::new(git)
            .arg("-C")
            .arg(&repo)
            .args(["init", "-q", "-b", "trunk"])
            .status()
            .unwrap();
        assert!(status.success());
        register_stub_session(&server.store, repo.to_str().unwrap().into());
        let ask = Message::Text(
            serde_json::json!({"type": "get_run_git", "session_id": "cc-9"}).to_string(),
        );

        let (mut bootstrap, ack) = server.hello(protocol::PROTOCOL_VERSION, None).await;
        assert_eq!(ack["capabilities"]["changes"], false, "{ack}");
        bootstrap.send(ask.clone()).await.unwrap();
        let reply = next_json(&mut bootstrap).await.unwrap();
        assert_eq!(reply["type"], "error", "{reply}");
        assert_eq!(reply["code"], "not_authorised", "{reply}");

        let (mut phone, ack) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        assert_eq!(ack["capabilities"]["changes"], true, "{ack}");
        phone.send(ask.clone()).await.unwrap();
        let reply = next_json(&mut phone).await.unwrap();
        assert_eq!(reply["type"], "run_git", "{reply}");
        assert_eq!(reply["session_id"], "cc-9", "{reply}");
        assert_eq!(reply["git"]["branch"], "trunk", "{reply}");

        std::fs::remove_dir_all(repo.join(".git")).unwrap();
        phone.send(ask).await.unwrap();
        let reply = next_json(&mut phone).await.unwrap();
        assert_eq!(
            reply,
            serde_json::json!({"type": "run_git", "session_id": "cc-9", "note": "not a git repository"})
        );

        phone
            .send(Message::Text(
                serde_json::json!({"type": "get_run_git", "session_id": "no-such-run"}).to_string(),
            ))
            .await
            .unwrap();
        let reply = next_json(&mut phone).await.unwrap();
        assert_eq!(
            reply["type"], "run_git",
            "an unknown run is answered by name: {reply}"
        );
        assert_eq!(reply["session_id"], "no-such-run", "{reply}");
        assert!(reply["note"].is_string(), "{reply}");
        let _ = std::fs::remove_dir_all(&repo);
    }

    /// **A run's conflicts are read for a paired device only** (minor 66): advertised to it and
    /// not to the bootstrap token, which is refused; the paired device's reads name the run and
    /// path they answer, with git's reason as their note.
    #[tokio::test]
    async fn a_runs_conflicts_are_read_for_a_paired_device_only() {
        let (server, _) = live_server(protocol::config::Config::default()).await;
        let repo = std::env::temp_dir().join(format!(
            "ccd-conflicts-ws-{}-{}",
            std::process::id(),
            protocol::time::now_unix_ms()
        ));
        std::fs::create_dir_all(&repo).unwrap();
        let git = crate::git::git_bin(None).expect("git must be installed");
        let status = std::process::Command::new(git)
            .arg("-C")
            .arg(&repo)
            .args(["init", "-q", "-b", "trunk"])
            .status()
            .unwrap();
        assert!(status.success());
        register_stub_session(&server.store, repo.to_str().unwrap().into());
        let list = Message::Text(
            serde_json::json!({"type": "get_conflicts", "session_id": "cc-9"}).to_string(),
        );
        let one = Message::Text(
            serde_json::json!({"type": "get_conflict", "session_id": "cc-9", "path": "a.txt",
                               "head_oid": "HEAD", "base_oid": "main"})
            .to_string(),
        );

        let (mut bootstrap, ack) = server.hello(protocol::PROTOCOL_VERSION, None).await;
        assert!(ack["capabilities"].get("conflicts").is_none(), "{ack}");
        for ask in [list.clone(), one.clone()] {
            bootstrap.send(ask).await.unwrap();
            let reply = next_json(&mut bootstrap).await.unwrap();
            assert_eq!(reply["code"], "not_authorised", "{reply}");
        }

        let (mut phone, ack) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        assert_eq!(ack["capabilities"]["conflicts"], true, "{ack}");
        phone.send(list).await.unwrap();
        assert_eq!(
            next_json(&mut phone).await.unwrap(),
            serde_json::json!({"type": "conflicts", "session_id": "cc-9", "note": "no commit is checked out"})
        );
        phone.send(one).await.unwrap();
        assert_eq!(
            next_json(&mut phone).await.unwrap(),
            serde_json::json!({"type": "conflict", "session_id": "cc-9", "path": "a.txt",
                               "hunks_complete": false, "note": "not a commit id"})
        );
        let _ = std::fs::remove_dir_all(&repo);
    }

    /// **A file's hunks fit the reply's budget, in order**: as many as fit, and whether that is
    /// all of them.
    #[test]
    fn a_files_hunks_fit_the_replys_budget_in_order() {
        let hunk = |text: &str| protocol::ws::ConflictHunk {
            ours: text.into(),
            theirs: String::new(),
            before: None,
            after: None,
        };
        let encoded =
            |hunks: &[protocol::ws::ConflictHunk]| serde_json::to_string(hunks).unwrap().len();
        let hunks = vec![hunk("ab"), hunk("cd"), hunk("ef")];
        let mut with_context = hunks.clone();
        with_context[0].before = Some("x".repeat(100));
        assert_eq!(
            fitted_hunks(with_context, encoded(&hunks)),
            (hunks.clone(), true)
        );
        let all = encoded(&hunks);
        assert_eq!(fitted_hunks(hunks.clone(), all), (hunks.clone(), true));
        assert_eq!(
            fitted_hunks(hunks.clone(), all - 1),
            (hunks[..2].to_vec(), false)
        );
        assert_eq!(fitted_hunks(hunks, 0), (vec![], false));
        // Two hunks whose own lengths sum to the budget: their array, with its brackets and
        // comma, does not fit.
        let big = hunk(&format!("{}\n", "a".repeat(32_743)));
        let one = serde_json::to_string(&big).unwrap().len();
        assert_eq!(2 * one, CONFLICT_REPLY_BUDGET);
        let (kept, complete) = fitted_hunks(vec![big.clone(), big], CONFLICT_REPLY_BUDGET);
        assert_eq!((kept.len(), complete), (1, false));
        assert!(encoded(&kept) <= CONFLICT_REPLY_BUDGET);
    }

    /// **A slow repository read holds nothing else on the connection**: with git taking two
    /// seconds, a ping sent after `get_run_git` is answered first.
    #[cfg(unix)]
    #[tokio::test]
    async fn a_slow_repository_read_does_not_hold_the_connection() {
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!(
            "ccd-rungit-slow-{}-{}",
            std::process::id(),
            protocol::time::now_unix_ms()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let real = crate::git::git_bin(None).expect("git must be installed");
        let slow = dir.join("slow-git");
        std::fs::write(
            &slow,
            format!("#!/bin/sh\nsleep 2\nexec '{}' \"$@\"\n", real.display()),
        )
        .unwrap();
        std::fs::set_permissions(&slow, std::fs::Permissions::from_mode(0o755)).unwrap();
        let config = protocol::config::Config {
            git_bin: Some(slow.to_str().unwrap().into()),
            ..protocol::config::Config::default()
        };
        let (server, _) = live_server(config).await;
        register_stub_session(&server.store, dir.to_str().unwrap().into());
        let (mut phone, _) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        phone
            .send(Message::Text(
                serde_json::json!({"type": "get_run_git", "session_id": "cc-9"}).to_string(),
            ))
            .await
            .unwrap();
        phone
            .send(Message::Text(r#"{"type":"ping"}"#.into()))
            .await
            .unwrap();
        let first = next_json_within(&mut phone, Duration::from_secs(1))
            .await
            .expect("the ping is answered while git is still reading");
        assert_eq!(first["type"], "pong", "{first}");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// **A commit is made for a paired device only** (minor 59): `git_actions` names `commit`
    /// to it and nothing to the bootstrap token, which is refused; the paired device's
    /// commit is answered with its sha.
    #[tokio::test]
    async fn a_commit_is_made_for_a_paired_device_only() {
        let _env = crate::ProcessEnvRead::take();
        let (server, _) = live_server(protocol::config::Config::default()).await;
        let repo = std::env::temp_dir().join(format!(
            "ccd-commit-ws-{}-{}",
            std::process::id(),
            protocol::time::now_unix_ms()
        ));
        std::fs::create_dir_all(&repo).unwrap();
        let git = crate::git::git_bin(None).expect("git must be installed");
        for args in [
            &["init", "-q", "-b", "main"][..],
            &["config", "user.name", "t"],
            &["config", "user.email", "t@example.com"],
            &["commit", "-q", "--allow-empty", "-m", "first"],
        ] {
            let status = std::process::Command::new(&git)
                .arg("-C")
                .arg(&repo)
                .args(args)
                .status()
                .unwrap();
            assert!(status.success());
        }
        std::fs::write(repo.join("a.txt"), "a\n").unwrap();
        register_stub_session(&server.store, repo.to_str().unwrap().into());
        let ask = Message::Text(
            serde_json::json!({"type": "git_action", "request_id": "c-1",
                               "session_uid": "01K1B3XQ8ZC0DE5FGH7JKMNPQR",
                               "action": {"kind": "commit", "message": "Add a"}})
            .to_string(),
        );

        let (mut bootstrap, ack) = server.hello(protocol::PROTOCOL_VERSION, None).await;
        assert!(ack["capabilities"].get("git_actions").is_none(), "{ack}");
        bootstrap.send(ask.clone()).await.unwrap();
        let reply = next_json(&mut bootstrap).await.unwrap();
        assert_eq!(reply["code"], "not_authorised", "{reply}");

        let (mut phone, ack) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        assert_eq!(
            ack["capabilities"]["git_actions"],
            serde_json::json!(["commit", "create_pr", "push", "merge", "archive"]),
            "{ack}"
        );
        phone.send(ask).await.unwrap();
        let reply = next_json(&mut phone).await.unwrap();
        let head = std::process::Command::new(&git)
            .arg("-C")
            .arg(&repo)
            .args(["rev-parse", "HEAD"])
            .output()
            .unwrap();
        assert_eq!(
            reply,
            serde_json::json!({"type": "git_action_result", "request_id": "c-1",
                               "session_uid": "01K1B3XQ8ZC0DE5FGH7JKMNPQR",
                               "result": {"status": "done",
                                          "sha": String::from_utf8(head.stdout).unwrap().trim()}})
        );
        let _ = std::fs::remove_dir_all(&repo);
    }

    /// **A diff waits for a commit off the loop**: with a pre-commit hook taking two seconds,
    /// a `get_diff` sent during the commit holds nothing else on the connection.
    #[cfg(unix)]
    #[tokio::test]
    async fn a_diff_behind_a_slow_commit_does_not_hold_the_connection() {
        let _env = crate::ProcessEnvRead::take();
        use std::os::unix::fs::PermissionsExt;
        let (server, _) = live_server(protocol::config::Config::default()).await;
        let repo = std::env::temp_dir().join(format!(
            "ccd-commit-diff-ws-{}-{}",
            std::process::id(),
            protocol::time::now_unix_ms()
        ));
        std::fs::create_dir_all(&repo).unwrap();
        let git = crate::git::git_bin(None).expect("git must be installed");
        for args in [
            &["init", "-q", "-b", "main"][..],
            &["config", "user.name", "t"],
            &["config", "user.email", "t@example.com"],
            &["commit", "-q", "--allow-empty", "-m", "first"],
        ] {
            let status = std::process::Command::new(&git)
                .arg("-C")
                .arg(&repo)
                .args(args)
                .status()
                .unwrap();
            assert!(status.success());
        }
        let hook = repo.join(".git/hooks/pre-commit");
        std::fs::write(&hook, "#!/bin/sh\nsleep 2\n").unwrap();
        std::fs::set_permissions(&hook, std::fs::Permissions::from_mode(0o755)).unwrap();
        std::fs::write(repo.join("a.txt"), "a\n").unwrap();
        register_stub_session(&server.store, repo.to_str().unwrap().into());
        let (mut phone, _) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        for frame in [
            serde_json::json!({"type": "git_action", "request_id": "c-slow",
                               "session_uid": "01K1B3XQ8ZC0DE5FGH7JKMNPQR",
                               "action": {"kind": "commit", "message": "slow"}}),
            serde_json::json!({"type": "get_diff", "session_id": "cc-9"}),
            serde_json::json!({"type": "ping"}),
        ] {
            phone.send(Message::Text(frame.to_string())).await.unwrap();
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        let first = next_json_within(&mut phone, Duration::from_secs(1))
            .await
            .expect("the ping is answered while the commit's hook runs");
        assert_eq!(first["type"], "pong", "{first}");

        phone
            .send(Message::Text(
                serde_json::json!({"type": "get_diff", "session_id": "no-such-run"}).to_string(),
            ))
            .await
            .unwrap();
        let mut named = None;
        for _ in 0..4 {
            let reply = next_json_within(&mut phone, Duration::from_secs(5))
                .await
                .unwrap();
            if reply["session_id"] == "no-such-run" {
                named = Some(reply);
                break;
            }
        }
        let named = named.expect("an unknown run's diff is answered by name");
        assert_eq!(named["type"], "diff", "{named}");
        assert!(named["note"].is_string(), "{named}");
        let _ = std::fs::remove_dir_all(&repo);
    }

    /// **Accounts are kept and chosen by a paired device only** (minor 48): advertised to it and not to the bootstrap
    /// token, which is refused all three asks. An account is added for its agent, made active, and set back to
    /// Default; another agent's id is refused and nothing changes.
    #[tokio::test]
    async fn accounts_are_kept_and_chosen_by_a_paired_device() {
        // Every listing asks the agent, from the session's environment: here a stand-in for each, signed out.
        let _env = crate::ProcessEnvRead::take();
        use protocol::agent::AgentKind;
        let agents = std::env::temp_dir().join(format!(
            "ccw-agents.{}",
            &protocol::uid::new().unwrap()[20..]
        ));
        std::fs::create_dir_all(&agents).unwrap();
        let stand_in = agents.join("signed-out");
        std::fs::write(&stand_in, "#!/bin/sh\nexit 1\n").unwrap();
        std::process::Command::new("chmod")
            .arg("755")
            .arg(&stand_in)
            .status()
            .unwrap();
        let (server, _) = live_server(protocol::config::Config {
            codex_bin: Some(
                crate::accounts::tests::stand_in_codex(&agents)
                    .display()
                    .to_string(),
            ),
            claude_bin: Some(stand_in.display().to_string()),
            ..protocol::config::Config::default()
        })
        .await;
        let frame =
            |message: ClientMessage| Message::Text(serde_json::to_string(&message).unwrap());
        let list = |id: &str| {
            frame(ClientMessage::ListAccounts {
                request_id: id.into(),
            })
        };
        let add = |id: &str, agent: AgentKind, label: &str| {
            frame(ClientMessage::AddAccount {
                in_app: true,
                method: None,
                request_id: id.into(),
                agent,
                label: label.into(),
            })
        };
        let activate = |id: &str, agent: AgentKind, account: Option<&str>| {
            frame(ClientMessage::ActivateAccount {
                request_id: id.into(),
                agent,
                account_id: account.unwrap_or("missing-account").to_owned(),
                new_sessions_only: false,
            })
        };

        let (mut bootstrap, ack) = server.hello(protocol::PROTOCOL_VERSION, None).await;
        assert_eq!(ack["capabilities"]["accounts"], false, "{ack}");
        for refused in [
            list("b1"),
            add("b2", AgentKind::Codex, "Work"),
            activate("b3", AgentKind::Codex, None),
        ] {
            bootstrap.send(refused).await.unwrap();
            let reply = next_json(&mut bootstrap).await.unwrap();
            assert_eq!(reply["code"], "not_authorised", "{reply}");
        }

        let (mut phone, ack) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        assert_eq!(ack["capabilities"]["accounts"], true, "{ack}");
        // Kept with a made-up computer name: the one this daemon reads is the computer's own.
        let mut kept = ack.clone();
        kept["machine_name"] = "Example Mac".into();
        crate::switch::window::keep(std::slice::from_ref(&kept), "minor-48-hello-wire.json");
        async fn ask(
            phone: &mut tokio_tungstenite::WebSocketStream<TcpStream>,
            message: Message,
            request_id: &str,
        ) -> serde_json::Value {
            phone.send(message).await.unwrap();
            loop {
                let reply = next_json(phone).await.expect("a reply");
                // A pushed listing names no request; it is not the answer.
                if reply["type"] == "accounts" && reply.get("request_id").is_none() {
                    continue;
                }
                // Every answer to an accounts request names it, a refusal (`accounts_refused`) too.
                if reply["type"] == "accounts"
                    || reply["type"] == "accounts_refused"
                    || reply["type"] == "error"
                {
                    assert_eq!(reply["request_id"], request_id, "{reply}");
                    break reply;
                }
            }
        }
        // A change made by one paired device is pushed, naming no request, to each paired connection that has asked
        // about accounts itself, and to no other: one that never asked may be an app that can't read the frame.
        let (mut watcher, _) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        let (mut silent, _) = server
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        ask(&mut watcher, list("w1"), "w1").await;
        let empty = ask(&mut phone, list("a1"), "a1").await;
        assert_eq!(empty["accounts"], serde_json::json!([]), "{empty}");
        assert_eq!(empty["active"], serde_json::json!([]), "{empty}");

        let added = ask(&mut phone, add("a2", AgentKind::Codex, "Work"), "a2").await;
        assert_eq!(server.store.accounts().unwrap().len(), 1);
        let pushed = loop {
            let frame =
                tokio::time::timeout(std::time::Duration::from_secs(10), next_json(&mut watcher))
                    .await
                    .expect("a push within 10 s")
                    .expect("a frame");
            if frame["type"] == "accounts" && frame["accounts"][0]["label"] == "Work" {
                break frame;
            }
        };
        assert_eq!(pushed.get("request_id"), None, "{pushed}");
        assert_eq!(pushed["accounts"][0]["label"], "Work", "{pushed}");
        while let Ok(frame) =
            tokio::time::timeout(std::time::Duration::from_secs(1), next_json(&mut silent)).await
        {
            let frame = frame.expect("a frame");
            assert_ne!(
                frame["type"], "accounts",
                "pushed to a connection that never asked: {frame}"
            );
        }
        let work = added["accounts"][0]["id"].as_str().unwrap().to_string();
        assert!(protocol::uid::is_well_formed(&work), "{added}");
        assert_eq!(added["accounts"][0]["agent"], "codex");
        assert_eq!(
            added["active"],
            serde_json::json!([{"agent":"codex","account_id":work}]),
            "the first account is active: {added}"
        );

        let chosen = ask(
            &mut phone,
            activate("a3", AgentKind::Codex, Some(&work)),
            "a3",
        )
        .await;
        assert_eq!(
            chosen["active"],
            serde_json::json!([{"agent": "codex", "account_id": work}]),
            "{chosen}"
        );

        // Codex's account is not Claude's.
        let refused = ask(
            &mut phone,
            activate("a4", AgentKind::Claude, Some(&work)),
            "a4",
        )
        .await;
        assert_eq!(
            (refused["type"].as_str(), refused["code"].as_str()),
            (Some("accounts_refused"), Some("bad_request")),
            "{refused}"
        );
        let unchanged = ask(&mut phone, list("a5"), "a5").await;
        assert_eq!(unchanged["active"], chosen["active"], "{unchanged}");

        // A second, different verified person can share a requested label. Both rows stay addressable.
        let again = ask(&mut phone, add("a7", AgentKind::Codex, "  Work "), "a7").await;
        assert_eq!(again["accounts"].as_array().unwrap().len(), 2);
        assert_eq!(again["accounts"][0]["id"], work);
        assert_ne!(again["accounts"][1]["id"], work);
        let refused = ask(
            &mut phone,
            add("a8", AgentKind::Codex, &"x".repeat(65)),
            "a8",
        )
        .await;
        assert_eq!(refused["type"], "accounts_refused");
        let invalid = ask(
            &mut phone,
            activate("a9", AgentKind::Codex, Some("missing")),
            "a9",
        )
        .await;
        assert_eq!(invalid["type"], "accounts_refused");
        let listed = ask(&mut phone, list("a10"), "a10").await;
        assert_eq!(listed["active"], chosen["active"]);
    }

    #[tokio::test]
    async fn history_skip_cut_omits_excised_spans_while_legacy_false_preserves_raw_seqs() {
        let (daemon, _device) = daemon_with_a_device();
        let uid = seed_backlog(&daemon, 10);
        let claim = daemon
            .store
            .begin_rewind_op(
                "op-hist-1",
                &uid,
                "req-cut-hist",
                6,
                protocol::rewind::RewindCut::new(6, 8).unwrap(),
                0,
                "2026-11-30T00:00:00Z",
            )
            .unwrap();
        let op = match claim {
            crate::store_rewind::RewindOpClaim::Claimed(op) => op,
            other => panic!("expected Claimed, got {other:?}"),
        };
        daemon
            .store
            .commit_rewind_op_with_cut(&op.op_id, "2026-11-30T00:00:01Z")
            .unwrap();

        let mut sink = CollectSink::default();
        let mut watermarks = HashMap::new();
        let mut backlog = Backlog::default();
        let mut history = History::default();

        // skip_cut: true skips [6, 8] and returns 10, 9, 5, 4, 3 in ascending order.
        handle_message(
            &daemon,
            &mut sink,
            &mut watermarks,
            &mut backlog,
            &mut history,
            None,
            AnsweredOn::Iphone,
            1,
            ClientMessage::History {
                session_id: uid.clone(),
                before_seq: 11,
                limit: 5,
                request_id: "h-cut".into(),
                skip_cut: true,
            },
        )
        .await
        .unwrap();
        while history.in_progress() {
            history.step(&daemon, &mut sink).await.unwrap();
        }
        let visible_seqs: Vec<u64> = sink
            .0
            .iter()
            .filter_map(|msg| match msg {
                ServerMessage::Event { event } => Some(event.seq),
                _ => None,
            })
            .collect();
        assert_eq!(visible_seqs, vec![3, 4, 5, 9, 10]);

        // skip_cut: false (minor <75 legacy behavior) returns raw 6..=10.
        sink.0.clear();
        handle_message(
            &daemon,
            &mut sink,
            &mut watermarks,
            &mut backlog,
            &mut history,
            None,
            AnsweredOn::Iphone,
            1,
            ClientMessage::History {
                session_id: uid.clone(),
                before_seq: 11,
                limit: 5,
                request_id: "h-raw".into(),
                skip_cut: false,
            },
        )
        .await
        .unwrap();
        while history.in_progress() {
            history.step(&daemon, &mut sink).await.unwrap();
        }
        let raw_seqs: Vec<u64> = sink
            .0
            .iter()
            .filter_map(|msg| match msg {
                ServerMessage::Event { event } => Some(event.seq),
                _ => None,
            })
            .collect();
        assert_eq!(raw_seqs, vec![6, 7, 8, 9, 10]);
    }

    #[tokio::test]
    async fn backlog_skips_trailing_cut_and_advances_watermark_for_next_live_event() {
        let (daemon, _device) = daemon_with_a_device();
        let uid = seed_backlog(&daemon, 10);
        // Cut trailing [6, 10] with no seq 11 yet.
        let op = match daemon
            .store
            .begin_rewind_op(
                "op-tail-1",
                &uid,
                "req-cut-tail",
                6,
                protocol::rewind::RewindCut::new(6, 10).unwrap(),
                0,
                "2026-11-30T00:00:00Z",
            )
            .unwrap()
        {
            crate::store_rewind::RewindOpClaim::Claimed(op) => op,
            other => panic!("expected Claimed, got {other:?}"),
        };
        daemon
            .store
            .commit_rewind_op_with_cut(&op.op_id, "2026-11-30T00:00:01Z")
            .unwrap();

        let mut sink = CollectSink::default();
        let mut watermarks = HashMap::new();
        watermarks.insert(uid.clone(), 0);
        let mut backlog = Backlog::default();
        backlog.begin(uid.clone());
        while backlog.in_progress() {
            backlog
                .step(&daemon, &mut sink, &mut watermarks, None)
                .await
                .unwrap();
        }
        let replayed: Vec<u64> = sink
            .0
            .iter()
            .filter_map(|msg| match msg {
                ServerMessage::Event { event } => Some(event.seq),
                _ => None,
            })
            .collect();
        assert_eq!(replayed, vec![1, 2, 3, 4, 5]);
        assert_eq!(
            watermarks.get(&uid).copied(),
            Some(10),
            "watermark must advance past committed trailing cut so seq 11 delivers cleanly"
        );
        assert_eq!(live_delivery(11, 10), Live::Deliver);
    }

    #[tokio::test]
    async fn rewind_capability_and_handler_enforce_paired_device_authorization() {
        let (daemon, device) = daemon_with_a_device();
        assert!(capabilities(&daemon, false, false, true).rewind);
        assert!(!capabilities(&daemon, false, false, false).rewind);

        let mut sink = CollectSink::default();
        let mut watermarks = HashMap::new();
        let mut backlog = Backlog::default();
        let mut history = History::default();
        let request = || ClientMessage::Rewind {
            restore_files: None,
            session_id: "nonexistent".into(),
            request_id: "r2".into(),
            prompt_seq: 1,
            expected_epoch: 0,
            edited_prompt: "again".into(),
        };
        let refused_with = |sink: &CollectSink, words: &str| {
            assert_eq!(sink.0.len(), 1);
            assert!(
                matches!(
                    &sink.0[0],
                    ServerMessage::RewindResult {
                        result: protocol::rewind::RewindResult::Refused { reason },
                        ..
                    } if reason.contains(words)
                ),
                "{:?}",
                sink.0
            );
        };

        // An unpaired connection (`device_id: None`) is refused with the authorization reason.
        handle_message(
            &daemon,
            &mut sink,
            &mut watermarks,
            &mut backlog,
            &mut history,
            None,
            AnsweredOn::Iphone,
            1,
            request(),
        )
        .await
        .unwrap();
        refused_with(&sink, "paired device");

        // A paired connection reaches the daemon's rewind (refusing the unknown session).
        sink.0.clear();
        handle_message(
            &daemon,
            &mut sink,
            &mut watermarks,
            &mut backlog,
            &mut history,
            Some(device.as_str()),
            AnsweredOn::Iphone,
            1,
            request(),
        )
        .await
        .unwrap();
        refused_with(&sink, "no such session");
    }

    #[tokio::test]
    async fn subscribe_with_u64_max_after_seq_completes_without_livelock_or_overflow() {
        let (daemon, _device) = daemon_with_a_device();
        let uid = seed_backlog(&daemon, 5);
        let mut sink = CollectSink::default();
        let mut watermarks = HashMap::new();
        let mut backlog = Backlog::default();
        let mut history = History::default();

        handle_message(
            &daemon,
            &mut sink,
            &mut watermarks,
            &mut backlog,
            &mut history,
            None,
            AnsweredOn::Iphone,
            1,
            ClientMessage::Subscribe {
                session_id: uid.clone(),
                after_seq: u64::MAX,
            },
        )
        .await
        .unwrap();

        let mut steps = 0usize;
        while backlog.in_progress() {
            steps += 1;
            assert!(steps <= 5, "Backlog livelocked on after_seq = u64::MAX");
            backlog
                .step(&daemon, &mut sink, &mut watermarks, None)
                .await
                .unwrap();
        }
        assert!(sink.0.is_empty());
        assert_eq!(watermarks.get(&uid).copied(), Some(u64::MAX));
        assert_eq!(live_delivery(1, u64::MAX), Live::AlreadySent);
    }

    // ------------------------------------------------------------- a move (minor 94)

    /// A git checkout with one commit, a staged, an unstaged and an untracked change: a session's folder.
    fn moving_folder(root: &std::path::Path) -> std::path::PathBuf {
        let folder = root.join("project");
        std::fs::create_dir_all(&folder).unwrap();
        let git = |args: &[&str]| {
            let status = std::process::Command::new("git")
                .args(["-c", "user.name=t", "-c", "user.email=t@example.com"])
                .args(args)
                .current_dir(&folder)
                .status()
                .unwrap();
            assert!(status.success(), "git {args:?}");
        };
        git(&["init", "-q", "-b", "feature"]);
        std::fs::write(folder.join("a.txt"), "one\n").unwrap();
        git(&["add", "a.txt"]);
        git(&["commit", "-q", "-m", "first"]);
        std::fs::write(folder.join("a.txt"), "two\n").unwrap();
        git(&["add", "a.txt"]);
        std::fs::write(folder.join("a.txt"), "three\n").unwrap();
        std::fs::write(folder.join("new.txt"), "untracked\n").unwrap();
        folder
    }

    pub(crate) fn ended_workspace(
        daemon: &Daemon,
        uid: &str,
        agent: protocol::agent::AgentKind,
        name: &str,
    ) {
        let cwd = protocol::root_dir().join("remote").join(uid).join(name);
        protocol::fsperm::private_dir(&cwd).unwrap();
        let row = crate::moves::dormant(uid.to_owned(), agent, cwd.to_string_lossy().into());
        daemon
            .store
            .record_run(&row, &format!("remote:{uid}"), None, None, Some("E2B"))
            .unwrap();
    }

    #[tokio::test]
    async fn a_remote_workspace_needs_fresh_reach_after_restart() -> anyhow::Result<()> {
        use protocol::ws::ToolHelper::{ClaudeTools, CodexExecServer};
        use std::os::unix::fs::PermissionsExt;
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let _env = crate::ProcessEnvRead::take();
        let root = tempfile::tempdir()?;
        let project = root.path().join("Orchard");
        std::fs::create_dir(&project)?;
        let bin = root.path().join("codex-stub");
        std::fs::write(&bin, "#!/bin/sh\n[ \"$1\" = --version ] && { echo 'codex-cli 0.179.0'; exit; }\n[ \"$*\" = 'exec-server --listen stdio' ] || exit 1\necho $$ > exec.pid\n[ -e burst ] && exec /bin/dd if=/dev/zero bs=65536 count=128 2>/dev/null\n/bin/sleep 10 &\nexec /bin/cat\n")?;
        std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o700))?;
        let (sandbox, mut reach) = tool_sandbox(&bin, project.to_str().unwrap()).await;
        let uid = reach.session_uid.clone();
        reach.agent = protocol::agent::AgentKind::Claude;
        let (agent, _) = live_server(Default::default()).await;
        let (mut device, _) = agent
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        ended_workspace(&agent.daemon, &uid, reach.agent.clone(), "Orchard");
        let reach = serde_json::to_value(ClientMessage::SandboxReach(reach))?;
        device.send(ask_frame(reach.clone())).await?;
        let reply = loop {
            let frame = next_json(&mut device).await.unwrap();
            assert_ne!(frame["type"], "error", "{frame}");
            if frame["type"] == "move_state" {
                break frame;
            }
        };
        assert_eq!(reply["stage"], "moved", "{reply}");
        let cwd = protocol::root_dir()
            .join("remote")
            .join(&uid)
            .join("Orchard");
        assert_eq!(std::fs::metadata(&cwd)?.permissions().mode() & 0o777, 0o700);
        assert_eq!(std::fs::read_dir(&cwd)?.count(), 0);
        let row = agent.daemon.sessions().await?.pop().unwrap();
        assert_eq!(row.project_label, "Orchard");
        assert_eq!(row.cwd, cwd.to_string_lossy());
        let place = row.place.unwrap();
        assert!(place.here && place.at == "E2B");
        assert!(!agent.daemon.offers_starts(&uid));
        assert!(agent
            .daemon
            .tool_stream("other", ClaudeTools)
            .await
            .is_err());
        let (ping, pong) = (
            b"{\"id\":1}\n",
            b"{\"id\":1,\"jsonrpc\":\"2.0\",\"result\":{}}\n",
        );
        let bytes = b"\0\xff\x01";
        for (helper, data, answer) in [
            (ClaudeTools, &ping[..], &pong[..]),
            (
                CodexExecServer {
                    version: "0.179.0".into(),
                },
                bytes,
                bytes,
            ),
        ] {
            let (mut tools, _) = agent.daemon.tool_stream(&uid, helper).await?;
            tools.write_all(data).await?;
            let mut line = vec![0; answer.len()];
            tokio::time::timeout(Duration::from_secs(3), tools.read_exact(&mut line)).await??;
            assert_eq!(line, answer);
            // Another device unpaired from the sandbox leaves this stream alone.
            let _ = sandbox.daemon.revocations_tx.send("another-device".into());
            tools.write_all(data).await?;
            tokio::time::timeout(Duration::from_secs(3), tools.read_exact(&mut line)).await??;
        }
        let pid = std::fs::read_to_string(project.join("exec.pid"))?
            .trim()
            .parse()?;
        tokio::time::timeout(Duration::from_secs(3), async {
            while protocol::proc_identity::group_has_members(pid) {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await?;
        std::fs::write(project.join("burst"), "")?;
        let codex = CodexExecServer {
            version: "0.179.0".into(),
        };
        let (mut last, _) = agent.daemon.tool_stream(&uid, codex).await?;
        let mut words = Vec::new();
        let mut part = [0; 32768];
        loop {
            let n = tokio::time::timeout(Duration::from_secs(5), last.read(&mut part)).await??;
            if n == 0 {
                break;
            }
            words.extend_from_slice(&part[..n]);
            tokio::time::sleep(Duration::from_millis(4)).await;
        }
        assert_eq!(words.len(), 8 << 20, "a helper's last output arrives");
        let hash = protocol::hash::send_text_hash(&uid, "again", true);
        for _ in 0..2 {
            let refused = agent
                .daemon
                .send_text(
                    &uid,
                    "again".into(),
                    Some("same"),
                    Some(&hash),
                    true,
                    7,
                    &[],
                )
                .await;
            assert!(
                matches!(refused, protocol::ws::SendTextResult::Refused { .. }),
                "{refused:?}"
            );
        }
        assert!(agent
            .daemon
            .prune_ended_sessions(false, true)
            .await?
            .is_empty());
        assert!(agent.store.folder_trust(&row.cwd)?.is_none());
        assert!(agent.daemon.diff(&uid, false).await.is_err());
        let edit = agent.daemon.preview_rewind(&uid, 1, 1).await;
        assert!(
            matches!(edit, protocol::rewind::RewindResult::Refused { reason }
            if reason == "A Claude message is edited at home. Move this session home to edit it.")
        );
        assert!(agent.store.watched_host(&uid)?.is_none());
        let uploads = crate::uploads::root();
        agent
            .daemon
            .uploads
            .put(&uploads, 7, &uid, "a", "a.txt", 4, 0, b"data")
            .unwrap();
        agent
            .daemon
            .send_text(&uid, "read".into(), None, None, true, 7, &["a".into()])
            .await;
        assert_eq!(
            std::fs::read(uploads.join(&uid).join("remote-a/a.txt"))?,
            b"data"
        );
        let store = Arc::new(crate::store::Store::open(agent.store.temp_db().path())?);
        let restarted = Daemon::new(
            Default::default(),
            store.clone(),
            Arc::new(crate::apns::LoggingPushSender::new()),
            crate::state::Endpoint {
                host: "test.ts.net".into(),
                port: 8787,
                tls: false,
            },
        );
        restarted.recover_hosted_runs(root.path()).await;
        let refused = restarted
            .send_text(&uid, "reply".into(), None, None, true, 7, &[])
            .await;
        assert!(
            matches!(refused, protocol::ws::SendTextResult::Refused { reason } if reason.contains("sandbox"))
        );
        assert!(store.watched_host(&uid)?.is_none());
        assert!(restarted.tool_stream(&uid, ClaudeTools).await.is_err());
        let fresh = serde_json::from_value(reach)?;
        let (tx, _) = tokio::sync::mpsc::unbounded_channel();
        crate::moves::handle(&restarted, &fresh, &tx).await;
        assert!(restarted.tool_stream(&uid, ClaudeTools).await.is_ok());
        Ok(())
    }

    async fn remote_claude(
        root: &std::path::Path,
        host: &std::path::Path,
        version: &str,
    ) -> (LiveServer, LiveServer, serde_json::Value) {
        use serde_json::json;
        let a = mode_daemon(root, host, None).await;
        a.store.fixture_account("claude");
        std::fs::write(root.join("claude/bin/claude.version"), version).unwrap();
        let (s, _) = live_server(Default::default()).await;
        let uid = sandboxed(&s);
        let cwd = root.join("project");
        std::fs::create_dir(&cwd).unwrap();
        s.store
            .write()
            .execute(
                "INSERT INTO sandbox_workspaces VALUES(?1,?2)",
                [&uid, &cwd.display().to_string()],
            )
            .unwrap();
        let reach = json!({"type":"sandbox_reach","move_id":"here","session_uid":uid,
            "agent":"claude","place":"E2B","address":format!("http://{}",s.addr),
            "headers":{},"secret":s.token.as_str()});
        ended_workspace(
            &a.daemon,
            &uid,
            protocol::agent::AgentKind::Claude,
            "project",
        );
        assert_eq!(moving(&a, &reach).await["stage"], "moved");
        (a, s, reach)
    }

    async fn first_remote_message(a: &LiveServer, uid: &str) -> protocol::ws::SendTextResult {
        let text = "@secret and rm a";
        let hash = protocol::hash::send_text_hash(uid, text, true);
        a.daemon
            .send_text(uid, text.into(), Some("first"), Some(&hash), true, 7, &[])
            .await
    }

    #[tokio::test]
    async fn remote_claude_requires_live_tools_and_a_recent_agent() -> anyhow::Result<()> {
        let _env = crate::ProcessEnvRead::take();
        for (version, why) in [
            ("2.1.355", "Update Claude Code"),
            ("2.1.356", "sandbox"),
            ("2.1.200", "Update Claude Code"),
        ] {
            let root = tempfile::tempdir()?;
            let (a, s, reach) =
                remote_claude(root.path(), &silent_host(root.path()), version).await;
            let uid = reach["session_uid"].as_str().unwrap();
            if version == "2.1.356" {
                s.daemon.timer.lock().unwrap().cap();
            }
            let reply = first_remote_message(&a, uid).await;
            assert!(
                matches!(&reply,protocol::ws::SendTextResult::Refused{reason} if reason.contains(why)),
                "{reply:?}"
            );
            assert!(!runs_folder(&a, uid).join("stub.pid").exists());
            if version == "2.1.356" {
                assert!(!root.path().join("claude/bin/claude.argv").exists());
            }
        }
        Ok(())
    }

    #[tokio::test]
    async fn remote_claude_restart_ends_the_detached_host() -> anyhow::Result<()> {
        use protocol::event::Lifecycle;
        use protocol::proc_identity::{boot_identity, read_birth_identity, ProcessIdentity};
        let _env = crate::ProcessEnvRead::take();
        let root = tempfile::tempdir()?;
        let (a, _s, reach) = remote_claude(root.path(), &silent_host(root.path()), "2.1.357").await;
        let uid = reach["session_uid"].as_str().unwrap();
        let mut child = tokio::process::Command::new("/bin/sleep")
            .arg("90")
            .process_group(0)
            .kill_on_drop(true)
            .spawn()?;
        let pid = child.id().unwrap() as i32;
        let host = ProcessIdentity {
            pid,
            birth: read_birth_identity(pid).unwrap(),
        };
        let ended = tokio::spawn(async move { child.wait().await });
        a.store.record_host(uid, &host, boot_identity())?;
        a.store.set_lifecycle(uid, Lifecycle::Live)?;
        a.daemon.moves.reach.lock().await.clear();
        a.daemon.recover_hosted_runs(root.path()).await;
        assert_eq!(
            a.store.get_session(uid)?.unwrap().lifecycle,
            Lifecycle::Exited
        );
        assert!(ended.is_finished());
        assert!(listed_lifecycle(&a.daemon, uid).await.1);
        assert!(!runs_folder(&a, uid).join("stub.pid").exists());
        assert!(a
            .daemon
            .tool_stream(uid, protocol::ws::ToolHelper::ClaudeTools)
            .await
            .is_err());
        assert_eq!(moving(&a, &reach).await["stage"], "moved");
        assert!(a
            .daemon
            .tool_stream(uid, protocol::ws::ToolHelper::ClaudeTools)
            .await
            .is_ok());
        Ok(())
    }

    #[tokio::test]
    async fn remote_claude_large_instructions_keep_the_prefix() -> anyhow::Result<()> {
        let _env = crate::ProcessEnvRead::take();
        let root = tempfile::tempdir()?;
        let (a, _s, reach) = remote_claude(root.path(), &silent_host(root.path()), "2.1.357").await;
        let uid = reach["session_uid"].as_str().unwrap();
        std::fs::write(
            root.path().join("project/CLAUDE.md"),
            format!("FIRST {}LAST", "猫".repeat(105000)),
        )?;
        let (stream, cwd) = a
            .daemon
            .tool_stream(uid, protocol::ws::ToolHelper::ClaudeTools)
            .await?;
        let prompt = crate::claude_bridge::open(&a.daemon, uid, root.path(), stream, &cwd).await?;
        assert!(prompt.contains("FIRST 猫") && !prompt.contains("LAST"));
        assert!(prompt.lines().last().unwrap().contains("read the rest"));
        Ok(())
    }

    #[tokio::test(start_paused = true)]
    async fn remote_claude_silent_stream_outlives_a_lost_peer() -> anyhow::Result<()> {
        use tokio::io::{duplex, AsyncReadExt, AsyncWriteExt};
        use tokio_tungstenite::{tungstenite::protocol::Role, WebSocketStream};
        let (wire, peer) = duplex(65536);
        let (mut app, io) = duplex(65536);
        let (mut tools, pipe) = duplex(65536);
        let (lost, _blackhole) = duplex(65536);
        let (mut stalled, other) = duplex(65536);
        for (wire, role, io) in [
            (wire, Role::Client, io),
            (peer, Role::Server, pipe),
            (lost, Role::Client, other),
        ] {
            let socket = WebSocketStream::from_raw_socket(wire, role, None).await;
            tokio::spawn(crate::sandbox_link::pump(socket, io, || {}));
        }
        stalled.write_all(b"pending").await?;
        app.write_all(b"c").await?;
        assert_eq!(tools.read_u8().await?, b'c');
        let closed = tokio::time::timeout(Duration::from_secs(75), stalled.read_u8()).await;
        tokio::time::sleep(Duration::from_secs(180)).await;
        tools.write_all(b"done").await?;
        assert_eq!(app.read_u8().await?, b'd');
        assert!(
            matches!(closed, Ok(Err(_))),
            "lost peer still holds the call: {closed:?}"
        );
        Ok(())
    }

    async fn native_remote(
        root: &std::path::Path,
    ) -> anyhow::Result<(LiveServer, LiveServer, serde_json::Value)> {
        use std::os::unix::fs::PermissionsExt;
        let host = root.join("host");
        let config = root.join(".claude");
        std::fs::create_dir(&config)?;
        std::fs::write(
            config.join("settings.json"),
            r#"{"permissions":{"deny":["Bash(rm *)"]}}"#,
        )?;
        let native = std::env::var("CODECONNECT_TEST_AGENT_HOST")?;
        std::fs::write(
            &host,
            format!(
                "#!/bin/sh\nexport CLAUDE_CONFIG_DIR='{}'\nunset ENABLE_CLAUDEAI_MCP_SERVERS CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC DISABLE_AUTOUPDATER\nexec '{native}' \"$@\"\n",
                config.display()
            ),
        )?;
        std::fs::set_permissions(&host, std::fs::Permissions::from_mode(0o700))?;
        let servers = remote_claude(root, &host, "2.1.357").await;
        let claude = root.join("claude/bin/claude");
        let script =
            std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/remote_claude.py");
        std::fs::write(
            &claude,
            format!(
                "{}\nexec /usr/bin/python3 -I -B '{}' \"$@\"\n",
                std::fs::read_to_string(&claude)?,
                script.display()
            ),
        )?;
        std::fs::write(root.join("project/CLAUDE.md"), "sandbox instructions")?;
        Ok(servers)
    }

    #[tokio::test]
    #[ignore = "CODECONNECT_TEST_AGENT_HOST names the built native host"]
    async fn remote_claude_restarts_only_for_a_new_message() -> anyhow::Result<()> {
        let _env = crate::ProcessEnvRead::take();
        let tmp = tempfile::tempdir()?;
        let root = tmp.path();
        let (a, _s, reach) = native_remote(root).await?;
        let uid = reach["session_uid"].as_str().unwrap();
        let prompts = root.join("prompts");
        std::fs::write(&prompts, "")?;
        let sent = first_remote_message(&a, uid).await;
        assert!(
            matches!(sent, protocol::ws::SendTextResult::Sent { .. }),
            "{sent:?}"
        );
        tokio::time::timeout(Duration::from_secs(15), async {
            while a
                .store
                .get_session(uid)
                .unwrap()
                .unwrap()
                .claude_session_id
                .is_none()
            {
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await?;
        let restarted = Daemon::new(
            a.daemon.config.clone(),
            Arc::new(crate::store::Store::open(a.store.temp_db().path())?),
            Arc::new(crate::apns::LoggingPushSender::new()),
            crate::state::Endpoint {
                host: "test.ts.net".into(),
                port: 8787,
                tls: false,
            },
        );
        let _ = restarted
            .relaunch_from
            .set(a.daemon.relaunch_from.get().unwrap().clone());
        restarted.recover_hosted_runs(root).await;
        assert_eq!(std::fs::read_to_string(&prompts)?, "first\n");
        let (tx, _) = tokio::sync::mpsc::unbounded_channel();
        crate::moves::handle(&restarted, &serde_json::from_value(reach.clone())?, &tx).await;
        let hash = protocol::hash::send_text_hash(uid, "@secret again", true);
        let sent = restarted
            .send_text(
                uid,
                "@secret again".into(),
                Some("again"),
                Some(&hash),
                true,
                7,
                &[],
            )
            .await;
        if !matches!(sent, protocol::ws::SendTextResult::Sent { .. }) {
            a.daemon.stop_run(uid).await;
        }
        assert!(
            matches!(sent, protocol::ws::SendTextResult::Sent { .. }),
            "{sent:?}"
        );
        tokio::time::timeout(Duration::from_secs(15), async {
            while std::fs::read_to_string(&prompts).unwrap().lines().count() < 2 {
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await?;
        restarted.stop_run(uid).await;
        assert_eq!(std::fs::read_to_string(prompts)?, "first\nagain\n");
        Ok(())
    }

    #[tokio::test]
    #[ignore = "CODECONNECT_TEST_AGENT_HOST names the built native host"]
    async fn remote_claude_plan_after_restart_and_without_a_file() -> anyhow::Result<()> {
        let _env = crate::ProcessEnvRead::take();
        let mut plans = vec![];
        for saved in [true, false] {
            let tmp = tempfile::tempdir()?;
            let root = tmp.path();
            let (a, _s, reach) = native_remote(root).await?;
            let uid = reach["session_uid"].as_str().unwrap();
            if saved {
                let dir = protocol::root_dir().join("plans").join(uid);
                std::fs::create_dir_all(&dir)?;
                let old = dir.join("z.md");
                std::fs::write(&old, "old")?;
                std::fs::File::open(old)?.set_modified(std::time::SystemTime::UNIX_EPOCH)?;
                std::fs::write(dir.join("a.md"), "# Saved on S")?;
            }
            std::fs::write(
                root.join("plan-probe"),
                if saved { "saved" } else { "missing" },
            )?;
            let sent = first_remote_message(&a, uid).await;
            assert!(
                matches!(sent, protocol::ws::SendTextResult::Sent { .. }),
                "{sent:?}"
            );
            let card = tokio::time::timeout(Duration::from_secs(15), async {
                loop {
                    if let Some(row) = a
                        .store
                        .list_pending_approvals()
                        .unwrap()
                        .into_iter()
                        .find(|c| c.request_id == "plan")
                    {
                        return serde_json::from_str::<protocol::ws::ApprovalCard>(&row.card)
                            .unwrap();
                    }
                    tokio::time::sleep(Duration::from_millis(20)).await;
                }
            })
            .await?;
            plans.push(card.tool_input);
            a.daemon.stop_run(uid).await;
        }
        assert_eq!(
            plans,
            vec![
                serde_json::json!({"plan":"# Saved on S"}),
                serde_json::json!({})
            ]
        );
        Ok(())
    }

    #[tokio::test]
    #[ignore = "CODECONNECT_TEST_AGENT_HOST names the built native host"]
    async fn remote_claude_modes_cards_and_reconnect() -> anyhow::Result<()> {
        let _env = crate::ProcessEnvRead::take();
        let tmp = tempfile::tempdir()?;
        let root = tmp.path();
        let config = root.join(".claude");
        let (a, s, reach) = native_remote(root).await?;
        let uid = reach["session_uid"].as_str().unwrap();
        std::fs::write(root.join("project/a"), "one\n")?;
        std::fs::write(root.join("secret"), "private")?;
        let sent = first_remote_message(&a, uid).await;
        assert!(
            matches!(sent, protocol::ws::SendTextResult::Sent { .. }),
            "{sent:?} {:?}",
            std::fs::read_to_string(root.join("runs").join(uid).join("host.log"))
        );
        let wait = |file: &'static str| async move {
            tokio::time::timeout(Duration::from_secs(12), async {
                while !root.join(file).exists() {
                    tokio::time::sleep(Duration::from_millis(20)).await;
                }
            })
            .await
            .unwrap_or_else(|_| {
                panic!(
                    "waiting for {file}: {:?}",
                    std::fs::read_to_string(root.join("runs").join(uid).join("host.log"))
                )
            });
        };
        wait("running").await;
        s.daemon.moves.tools.send_replace(());
        wait("dropped").await;
        std::fs::write(config.join("settings.json"), "{}")?;
        a.daemon.moves.reach.lock().await.clear();
        assert_eq!(moving(&a, &reach).await["stage"], "moved");
        std::fs::write(root.join("fresh"), "")?;
        wait("finished").await;
        let mut cards = vec![];
        for _ in 0..100 {
            cards = a
                .store
                .list_pending_approvals()?
                .into_iter()
                .map(|r| serde_json::from_str::<protocol::ws::ApprovalCard>(&r.card).unwrap())
                .collect();
            if cards.iter().any(|c| c.request_id == "plan") {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let card = |id| {
            cards
                .iter()
                .find(|c| c.request_id == id)
                .unwrap_or_else(|| panic!("{cards:?}"))
        };
        assert_eq!(card("rm").tool_name, "Bash");
        assert_eq!(card("rm").tool_input["command"], "rm a");
        assert_eq!(card("cmd").tool_name, "Bash");
        let disabled = std::fs::read_to_string(root.join("disabled"))?;
        let search = cards.iter().any(|c| {
            c.request_id == "search" && c.tool_name == "Bash" && c.tool_input["command"] == "ls -la"
        });
        assert!(
            disabled.is_empty() && search,
            "unexpected launch overrides [{disabled}], Plan Bash card present = {search}"
        );
        assert!(card("personal").allow_for_session);
        assert!(cards
            .iter()
            .filter(|c| c.tool_name == "Bash")
            .all(|c| !c.allow_for_session));
        assert_eq!(card("plan").tool_input["plan"], "# From S\nstep");
        assert_eq!(std::fs::read_to_string(root.join("project/a"))?, "two\n");
        assert!(!root.join("read-secret").exists());
        assert!(!config.join("plans/test.md").exists());
        let events = a.store.events_after(uid, 0, 50)?;
        assert!(events
            .iter()
            .any(|e| e.payload["message"]["content"][0]["name"] == "Edit"));
        assert!(events
            .iter()
            .any(|e| e.payload["result_details"]["structuredPatch"][0]["newStart"] == 1));
        a.daemon.stop_run(uid).await;
        Ok(())
    }

    async fn moving(server: &LiveServer, m: &serde_json::Value) -> serde_json::Value {
        let request = serde_json::from_value(m.clone()).unwrap();
        let (tx, _) = tokio::sync::mpsc::unbounded_channel();
        serde_json::to_value(
            crate::moves::handle(&server.daemon, &request, &tx)
                .await
                .unwrap(),
        )
        .unwrap()
    }

    async fn workspace(root: &std::path::Path) -> (LiveServer, LiveServer, serde_json::Value) {
        use serde_json::json;
        let (home, _) = mode_home(root, &root.join("no-host")).await;
        crate::sandbox_signin::signed_in(&home.store, &protocol::agent::AgentKind::Claude);
        let (sandbox, _) = live_server(Default::default()).await;
        let uid = sandboxed(&sandbox);
        let mut m = json!({"type":"workspace_move","move_id":uid,"session_uid":uid,"direction":"out",
            "cwd":moving_folder(root),"workspace_cwd":root.join("checkout"),
            "address":format!("http://{}",sandbox.addr),"headers":{},"secret":sandbox.token.as_str()});
        assert_eq!(moving(&home, &m).await["stage"], "moved");
        m["move_id"] = json!(format!("home-{uid}"));
        m["direction"] = json!("home");
        (home, sandbox, m)
    }

    #[tokio::test]
    async fn a_failed_workspace_start_leaves_no_session_or_folder() -> anyhow::Result<()> {
        let _env = crate::ProcessEnvRead::take();
        let root = tempfile::tempdir()?;
        let (_f, _s, mut m) = workspace(root.path()).await;
        let a = mode_daemon(root.path(), &silent_host(root.path()), None).await;
        a.store.fixture_account("claude");
        m["type"] = "sandbox_reach".into();
        m["agent"] = "claude".into();
        m["place"] = "E2B".into();
        let uid = m["session_uid"].as_str().unwrap();
        let reply = moving(&a, &m).await;
        assert_eq!(reply["stage"], "failed", "{reply}");
        assert!(
            reply["reason"]
                .as_str()
                .unwrap()
                .contains("Update Claude Code"),
            "{reply}"
        );
        assert!(a.store.get_session(uid)?.is_none());
        assert!(!protocol::root_dir().join("remote").join(uid).exists());
        assert!(a.daemon.sandbox_target(uid).await.is_err());

        a.store.write().execute_batch(
            "CREATE TRIGGER full BEFORE INSERT ON run_hosts BEGIN SELECT RAISE(ABORT, 'disk full'); END;",
        )?;
        let reply = moving(&a, &m).await;
        assert_eq!(reply["stage"], "failed", "{reply}");
        assert!(a.store.get_session(uid)?.is_none());
        assert!(!protocol::root_dir().join("remote").join(uid).exists());
        Ok(())
    }

    async fn remote_checkout() -> anyhow::Result<(
        tempfile::TempDir,
        LiveServer,
        LiveServer,
        LiveServer,
        serde_json::Value,
    )> {
        let root = tempfile::tempdir()?;
        let (f, s, m) = workspace(root.path()).await;
        let (a, _) = live_server(Default::default()).await;
        let mut reach = m.clone();
        reach["type"] = "sandbox_reach".into();
        reach["agent"] = "claude".into();
        reach["place"] = "E2B".into();
        ended_workspace(
            &a.daemon,
            m["session_uid"].as_str().unwrap(),
            protocol::agent::AgentKind::Claude,
            "checkout",
        );
        assert_eq!(moving(&a, &reach).await["stage"], "moved");
        Ok((root, f, a, s, m))
    }

    #[tokio::test]
    async fn workspace_keeps_a_good_reach() -> anyhow::Result<()> {
        let _env = crate::ProcessEnvRead::take();
        let (_root, _f, a, _s, mut m) = remote_checkout().await?;
        m["type"] = "sandbox_reach".into();
        m["agent"] = "claude".into();
        m["place"] = "E2B".into();
        m["address"] = "http://127.0.0.1:1".into();
        assert_eq!(moving(&a, &m).await["stage"], "failed");
        a.daemon
            .tool_stream(
                m["session_uid"].as_str().unwrap(),
                protocol::ws::ToolHelper::ClaudeTools,
            )
            .await?;
        Ok(())
    }

    #[tokio::test]
    async fn workspace_tool_traffic_delays_pause() -> anyhow::Result<()> {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let _env = crate::ProcessEnvRead::take();
        let (_root, _f, a, s, m) = remote_checkout().await?;
        let mut pipe = a
            .daemon
            .tool_stream(
                m["session_uid"].as_str().unwrap(),
                protocol::ws::ToolHelper::ClaudeTools,
            )
            .await?
            .0;
        s.daemon.timer.lock().unwrap().idle_for_six_minutes();
        pipe.write_all(b"{\"id\":1,\"method\":\"tools/list\"}\n")
            .await?;
        pipe.read_u8().await?;
        let timer = serde_json::from_value(
            serde_json::json!({"deadline_ms":i64::MAX,"warning":"","cpus":2}),
        )?;
        let reply = crate::sandbox::refresh(&s.daemon, timer).await;
        assert!(
            matches!(
                reply,
                protocol::ws::ServerMessage::SandboxTime { quiet: false, .. }
            ),
            "{reply:?}"
        );
        Ok(())
    }

    #[tokio::test]
    async fn workspace_moves_before_its_first_transcript() -> anyhow::Result<()> {
        use protocol::event::{EventKind, PendingEvent, SessionKey, Source};
        use serde_json::json;
        let _env = crate::ProcessEnvRead::take();
        let (_root, f, a, _s, m) = remote_checkout().await?;
        let uid = m["session_uid"].as_str().unwrap();
        a.store.append_event(&PendingEvent::new(
            &SessionKey::new(uid, uid),
            EventKind::UserMessage,
            json!({"text":"first"}),
            Source::Daemon,
        ))?;
        let freeze = json!({"type":"workspace_control","step":"freeze","session_uid":uid,"move_id":m["move_id"]});
        let frozen = moving(&a, &freeze).await;
        assert_eq!(frozen["stage"], "frozen", "{frozen}");
        assert_eq!(moving(&a, &freeze).await, frozen);
        let data = moving(
            &a,
            &json!({"type":"fetch_move","move_id":m["move_id"],"part":0}),
        )
        .await;
        let stage = json!({"type":"stage_move","move_id":m["move_id"],"session_uid":uid,"parts":1,"part":0,"digest":frozen["digest"],"data":data["data"]});
        assert_eq!(moving(&f, &stage).await["stage"], "staged");
        let landed = moving(&f, &m).await;
        assert_eq!(landed["stage"], "home", "{landed}");
        assert_eq!(moving(&f, &stage).await["stage"], "staged");
        assert_eq!(moving(&f, &m).await, landed);
        assert_eq!(f.daemon.sessions().await?[0].last_seq, 1);
        Ok(())
    }

    #[tokio::test]
    async fn workspace_release_stays_frozen_and_replays() -> anyhow::Result<()> {
        let _env = crate::ProcessEnvRead::take();
        let (_root, _f, a, _s, m) = remote_checkout().await?;
        let uid = m["session_uid"].as_str().unwrap();
        let control = |step: &str| serde_json::json!({"type":"workspace_control","step":step,"session_uid":uid,"move_id":m["move_id"]});
        let frozen = moving(&a, &control("freeze")).await;
        assert_eq!(frozen["stage"], "frozen", "{frozen}");
        a.store
            .set_switch_state(uid, Some(crate::store::Store::SWITCH_WAITING))?;
        assert_eq!(moving(&a, &control("release")).await["stage"], "failed");
        assert!(!a.store.place(uid)?.unwrap().here);
        a.store.set_switch_state(uid, None)?;
        assert_eq!(moving(&a, &control("freeze")).await, frozen);
        for _ in 0..2 {
            assert_eq!(moving(&a, &control("release")).await["stage"], "released");
        }
        assert!(a.store.get_session(uid)?.is_none());
        assert!(!protocol::root_dir().join("remote").join(uid).exists());
        Ok(())
    }

    #[tokio::test]
    async fn workspace_keeps_the_pr_on_a_renamed_branch() -> anyhow::Result<()> {
        let _env = crate::ProcessEnvRead::take();
        let root = tempfile::tempdir()?;
        let (f, _s, m) = workspace(root.path()).await;
        let uid = m["session_uid"].as_str().unwrap();
        f.store.remember_pr(uid, "feature", "feature")?;
        for dir in ["project", "checkout"] {
            assert!(std::process::Command::new("git")
                .args([
                    "-c",
                    "user.name=t",
                    "-c",
                    "user.email=t@example.com",
                    "commit",
                    "--allow-empty",
                    "-qm",
                    dir
                ])
                .current_dir(root.path().join(dir))
                .status()?
                .success());
        }
        let landed = moving(&f, &m).await;
        assert_eq!(landed["stage"], "home", "{landed}");
        assert_eq!(
            f.store.pr_head(uid, "feature-2")?.as_deref(),
            Some("feature")
        );
        Ok(())
    }

    #[tokio::test]
    async fn workspace_return_rejects_commits() -> anyhow::Result<()> {
        let _env = crate::ProcessEnvRead::take();
        let root = tempfile::tempdir()?;
        let (f, s, m) = workspace(root.path()).await;
        let uid = m["session_uid"].as_str().unwrap();
        assert_eq!(moving(&f, &m).await["stage"], "home");
        let commit = protocol::ws::GitAction::Commit {
            message: "late".into(),
        };
        let result = s.daemon.git_action(uid, "late", &commit).await;
        assert!(
            matches!(result,protocol::ws::GitActionResult::Refused{ref code,..} if code==protocol::ws::git_refusal::UNKNOWN_SESSION),
            "{result:?}"
        );
        Ok(())
    }

    #[tokio::test]
    async fn workspace_return_closes_the_shell_before_fetch() -> anyhow::Result<()> {
        let _env = crate::ProcessEnvRead::take();
        let root = tempfile::tempdir()?;
        let (f, s, m) = workspace(root.path()).await;
        let req = crate::terminal::OpenRequest {
            attachment_id: "t".into(),
            session_uid: m["session_uid"].as_str().unwrap().into(),
            cols: 80,
            rows: 24,
            output_credit: 65536,
            resume_after: None,
            takeover: false,
            device_id: "d".into(),
        };
        let shell = crate::terminal::open(&s.daemon, req).await.unwrap();
        assert_eq!(moving(&f, &m).await["stage"], "home");
        let _ = shell.attachment.input(b"echo late > late\n".to_vec());
        tokio::time::sleep(Duration::from_millis(200)).await;
        assert!(!root.path().join("checkout/late").exists());
        assert!(s.daemon.terminals.none_open());
        Ok(())
    }

    #[tokio::test]
    async fn workspace_return_replays_the_landing() -> anyhow::Result<()> {
        let _env = crate::ProcessEnvRead::take();
        let root = tempfile::tempdir()?;
        let (f, s, m) = workspace(root.path()).await;
        let project = root.path().join("project");
        let hidden = root.path().join("hidden");
        std::fs::rename(&project, &hidden)?;
        assert_eq!(moving(&f, &m).await["stage"], "failed");
        assert!(s
            .daemon
            .diff(m["session_uid"].as_str().unwrap(), false)
            .await
            .is_ok());
        std::fs::write(root.path().join("checkout/after"), "retry")?;
        std::fs::rename(hidden, &project)?;
        let landed = moving(&f, &m).await;
        assert_eq!(landed["stage"], "home");
        assert_eq!(std::fs::read_to_string(project.join("after"))?, "retry");
        drop(s);
        assert_eq!(moving(&f, &m).await, landed);
        Ok(())
    }

    #[tokio::test]
    async fn workspace_remove_clears_the_folder_and_baseline() -> anyhow::Result<()> {
        let _env = crate::ProcessEnvRead::take();
        let root = tempfile::tempdir()?;
        let (f, _s, mut m) = workspace(root.path()).await;
        m["type"] = "sandbox_reach".into();
        m["agent"] = "claude".into();
        m["place"] = "E2B".into();
        ended_workspace(
            &f.daemon,
            m["session_uid"].as_str().unwrap(),
            protocol::agent::AgentKind::Claude,
            "checkout",
        );
        assert_eq!(moving(&f, &m).await["stage"], "moved");
        let uid = m["session_uid"].as_str().unwrap();
        f.daemon.remove_session(uid).await?;
        assert!(f.store.get_session(uid)?.is_none());
        assert!(f.store.remote_baseline(uid)?.is_none());
        assert!(!protocol::root_dir().join("remote").join(uid).exists());
        assert!(f.daemon.sandbox_target(uid).await.is_err());
        Ok(())
    }

    #[tokio::test]
    async fn workspace_cap_stops_open_tools() -> anyhow::Result<()> {
        use tokio::io::AsyncReadExt;
        let _env = crate::ProcessEnvRead::take();
        let root = tempfile::tempdir()?;
        let (f, s, mut m) = workspace(root.path()).await;
        m["type"] = "sandbox_reach".into();
        m["agent"] = "claude".into();
        m["place"] = "E2B".into();
        ended_workspace(
            &f.daemon,
            m["session_uid"].as_str().unwrap(),
            protocol::agent::AgentKind::Claude,
            "checkout",
        );
        assert_eq!(moving(&f, &m).await["stage"], "moved");
        let uid = m["session_uid"].as_str().unwrap();
        let (mut pipe, _) = f
            .daemon
            .tool_stream(uid, protocol::ws::ToolHelper::ClaudeTools)
            .await?;
        let timer = serde_json::from_value(
            serde_json::json!({"deadline_ms":i64::MAX,"cpus":2,"warning":"","allowance_seconds":0}),
        )?;
        crate::sandbox::refresh(&s.daemon, timer).await;
        assert!(tokio::time::timeout(Duration::from_secs(2), pipe.read_u8())
            .await?
            .is_err());
        Ok(())
    }

    #[tokio::test]
    async fn workspace_returns_the_conversation_to_its_folder_computer() -> anyhow::Result<()> {
        use serde_json::json;
        let _env = crate::ProcessEnvRead::take();
        for same in [true, false] {
            let root = tempfile::tempdir()?;
            let (f, s, m) = workspace(root.path()).await;
            let (other, _) = live_server(Default::default()).await;
            let a = if same { &f } else { &other };
            let uid = m["session_uid"].as_str().unwrap().to_owned();
            let cwd = protocol::root_dir()
                .join("remote")
                .join(&uid)
                .join("checkout");
            protocol::fsperm::private_dir(&cwd)?;
            ended_claude_run(&a.store, &cwd, &uid);
            a.store.write().execute("INSERT INTO session_place(session_uid,here,at,epoch,arrived_seq,frozen_seq) VALUES (?1,1,'E2B',1,0,0)",[&uid])?;
            let control = |step: &str| json!({"type":"workspace_control","step":step,"session_uid":uid,"move_id":m["move_id"]});
            if !same {
                let frozen = loop {
                    let r = moving(a, &control("freeze")).await;
                    if r["stage"] != "waiting" {
                        break r;
                    }
                    tokio::time::sleep(Duration::from_millis(50)).await;
                };
                assert_eq!(frozen["stage"], "frozen");
                for part in 0..frozen["parts"].as_u64().unwrap() {
                    let chunk = moving(
                        a,
                        &json!({"type":"fetch_move","move_id":m["move_id"],"part":part}),
                    )
                    .await;
                    let stage = json!({"type":"stage_move","session_uid":uid,"move_id":m["move_id"],
                        "part":part,"parts":frozen["parts"],"digest":frozen["digest"],"data":chunk["data"]});
                    assert_ne!(moving(&f, &stage).await["stage"], "failed");
                }
                let auth = root.path().join("claude/bin/claude.auth");
                std::fs::write(auth.with_extension("auth_exit"), "1")?;
                std::fs::write(&auth, r#"{"loggedIn":false}"#)?;
                let refused = moving(&f, &m).await;
                assert_eq!(refused["stage"], "failed", "{refused}");
                assert!(s.daemon.diff(&uid, false).await.is_ok());
                std::fs::write(auth.with_extension("auth_exit"), "0")?;
                std::fs::write(auth, r#"{"loggedIn":true}"#)?;
            }
            let landed = moving(&f, &m).await;
            assert_eq!(landed["stage"], "home", "{landed}");
            if !same {
                assert_eq!(moving(a, &control("release")).await["stage"], "released");
                assert!(a.store.get_session(&uid)?.is_none());
            }
            assert_eq!(f.store.get_session(&uid)?.unwrap().cwd, m["cwd"]);
            assert!(!f.daemon.remote_run(&uid));
            assert_eq!(f.daemon.sessions().await?[0].last_seq, 3);
        }
        Ok(())
    }

    /// The folder's computer and the sandbox serve a checkout without either owning the conversation.
    #[tokio::test]
    async fn workspace_moves_without_session_rows() -> anyhow::Result<()> {
        use serde_json::{json, Value};
        async fn ask(
            socket: &mut tokio_tungstenite::WebSocketStream<TcpStream>,
            frame: Value,
            expected: &str,
        ) -> Value {
            socket.send(ask_frame(frame)).await.unwrap();
            loop {
                let reply = next_json(socket).await.unwrap();
                assert_ne!(reply["type"], "error", "{reply}");
                assert_ne!(reply["type"], "terminal_closed", "{reply}");
                if reply["type"] == expected {
                    return reply;
                }
            }
        }
        let _env = crate::ProcessEnvRead::take();
        let root = tempfile::tempdir()?;
        let folder = moving_folder(root.path());
        let checkout = root.path().join("workspace");
        let (home, _) = live_server(Default::default()).await;
        let (sandbox, _) = live_server(Default::default()).await;
        let uid = sandboxed(&sandbox);
        let (mut device, _) = home
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        let address = format!("http://{}", sandbox.addr);
        let transfer = |direction: &str| {
            json!({
                "type":"workspace_move", "session_uid":uid, "move_id":format!("{uid}-{direction}"),
                "direction":direction, "cwd":folder, "workspace_cwd":checkout,
                "address":address, "headers":{}, "secret":sandbox.token.as_str()
            })
        };
        let moved = ask(&mut device, transfer("out"), "move_state").await;
        assert_eq!(moved["stage"], "moved", "{moved}");
        assert_eq!(moved["epoch"], 1);
        assert!(home.store.list_sessions()?.is_empty());
        assert!(sandbox.store.list_sessions()?.is_empty());
        assert_eq!(std::fs::read_to_string(checkout.join("a.txt"))?, "three\n");
        let (mut there, _) = sandbox
            .hello_with_frame(hello_as(&sandbox.token, "CodeConnect"))
            .await;
        let changes = json!({"type":"get_diff","session_id":uid});
        let diff = ask(&mut there, changes, "diff").await;
        assert!(
            diff["unified"].as_str().unwrap().contains("+three"),
            "{diff}"
        );
        let repository = json!({"type":"get_run_git","session_id":uid});
        let git = ask(&mut there, repository, "run_git").await;
        assert_eq!(git["git"]["branch"], "feature", "{git}");
        for (name, value) in [
            ("user.name", "test"),
            ("user.email", "test@example.invalid"),
        ] {
            assert!(std::process::Command::new("git")
                .current_dir(&checkout)
                .args(["config", name, value])
                .status()?
                .success());
        }
        let commit = json!({"type":"git_action","session_uid":uid,"request_id":"c",
            "action":{"kind":"commit","message":"Change a"}});
        let committed = ask(&mut there, commit.clone(), "git_action_result").await;
        assert_eq!(committed["result"]["status"], "done", "{committed}");
        crate::store::Store::open(home.store.temp_db().path())?;
        crate::store::Store::open(sandbox.store.temp_db().path())?;
        assert_eq!(
            ask(&mut there, commit, "git_action_result").await,
            committed
        );
        let opened = ask(
            &mut there,
            json!({"type":"terminal_open","attachment_id":"t","session_id":uid,
            "cols":80,"rows":24,"output_credit":65536}),
            "terminal_opened",
        )
        .await;
        assert_eq!(opened["folder"], checkout.to_string_lossy().as_ref());
        sandbox.daemon.terminals.end_all().await;
        assert_eq!(ask(&mut device, transfer("out"), "move_state").await, moved);
        let mut wrong = transfer("out");
        wrong["workspace_cwd"] = json!(root.path().join("other"));
        assert_eq!(
            ask(&mut device, wrong, "move_state").await["stage"],
            "failed"
        );
        let github = json!({"type":"sandbox_github","session_uid":uid,"epoch":1,
            "address":address,"headers":{},"secret":sandbox.token.as_str()});
        let facts = ask(&mut device, github, "run_git").await;
        assert_eq!(
            facts["git"]["head_oid"], committed["result"]["sha"],
            "{facts}"
        );
        assert_ne!(facts["git"]["head_oid"], git["git"]["head_oid"]);
        assert!(home.store.list_sessions()?.is_empty());
        assert!(sandbox.store.list_sessions()?.is_empty());
        assert!(sandbox.daemon.resolve(&uid).await.is_err());
        assert!(sandbox.daemon.new_session_uid().await.is_err());
        assert!(home.store.github_baseline(&uid, 0).is_err());
        let landed = ask(&mut device, transfer("home"), "move_state").await;
        assert_eq!(landed["stage"], "home", "{landed}");
        assert_eq!(landed["cwd"], folder.to_string_lossy().as_ref());
        assert!(home.store.github_baseline(&uid, 1).is_err());
        Ok(())
    }

    /// An ended Claude run in `folder` with two messages and its record in the agent's home, as a move finds it.
    fn ended_claude_session(store: &crate::store::Store, folder: &std::path::Path) -> String {
        let uid = protocol::uid::new().unwrap();
        ended_claude_run(store, folder, &uid);
        uid
    }

    /// [`ended_claude_session`]'s run, as the session `uid`.
    fn ended_claude_run(store: &crate::store::Store, folder: &std::path::Path, uid: &str) {
        use protocol::event::{EventKind, Lifecycle, PendingEvent, SessionKey, Source};
        let now = protocol::time::now_rfc3339();
        let row = crate::store::SessionRow {
            session_uid: uid.to_string(),
            session_id: uid.to_string(),
            cwd: folder.to_string_lossy().into_owned(),
            claude_session_id: Some("5f0c1e2a-0000-4000-8000-000000000001".into()),
            transcript_path: None,
            lifecycle: Lifecycle::Live,
            created_at: now.clone(),
            updated_at: now,
            agent: protocol::agent::AgentKind::Claude,
            codex_thread_id: None,
        };
        let start =
            serde_json::json!({"type": "start", "uuid": format!("r-{uid}"), "prompt": "first",
            "options": {"cwd": folder, "claude_path": "claude", "trust": "trusted",
                        "mail": {"command": "codeconnect", "args": []}}})
            .to_string();
        store
            .begin_run(&row, &format!("r-{uid}"), Some(&start), None)
            .unwrap();
        let key = SessionKey::new(uid, uid);
        for text in ["first", "second"] {
            store
                .append_event(&PendingEvent::new(
                    &key,
                    EventKind::UserMessage,
                    serde_json::json!({"text": text}),
                    Source::Daemon,
                ))
                .unwrap();
        }
        store
            .append_event(&PendingEvent::new(
                &key,
                EventKind::SessionEnd,
                serde_json::json!({"exit_code": null, "reason": crate::claude_host::PROCESS_ENDED}),
                Source::Daemon,
            ))
            .unwrap();
        store.set_lifecycle(uid, Lifecycle::Exited).unwrap();
        let home = crate::sandbox_signin::signed_in(store, &protocol::agent::AgentKind::Claude);
        let project = home.join("projects").join("-moving-project");
        std::fs::create_dir_all(project.join("memory")).unwrap();
        std::fs::write(
            project.join("5f0c1e2a-0000-4000-8000-000000000001.jsonl"),
            "{\"line\":1}\n",
        )
        .unwrap();
        std::fs::write(project.join("memory").join("MEMORY.md"), "a note\n").unwrap();
    }

    /// An ended Codex run in `folder` with a message and its thread's rollout in the agent's home, as a move finds it.
    fn ended_codex_session(store: &crate::store::Store, folder: &std::path::Path) -> String {
        use protocol::event::{EventKind, Lifecycle, PendingEvent, SessionKey, Source};
        let uid = protocol::uid::new().unwrap();
        let thread = "019b2c00-0000-7000-8000-000000000001";
        let now = protocol::time::now_rfc3339();
        let row = crate::store::SessionRow {
            session_uid: uid.clone(),
            session_id: uid.clone(),
            cwd: folder.to_string_lossy().into_owned(),
            claude_session_id: None,
            transcript_path: None,
            lifecycle: Lifecycle::Starting,
            created_at: now.clone(),
            updated_at: now,
            agent: protocol::agent::AgentKind::Codex,
            codex_thread_id: None,
        };
        store
            .begin_run(&row, &format!("r-{uid}"), None, None)
            .unwrap();
        assert!(store.record_hosted_thread(&uid, thread).unwrap());
        store
            .append_event(&PendingEvent::new(
                &SessionKey::new(&uid, &uid),
                EventKind::UserMessage,
                serde_json::json!({"text": "first"}),
                Source::Daemon,
            ))
            .unwrap();
        store.set_lifecycle(&uid, Lifecycle::Exited).unwrap();
        let home = crate::sandbox_signin::signed_in(store, &protocol::agent::AgentKind::Codex);
        let day = home.join("sessions").join("2026").join("12").join("17");
        std::fs::create_dir_all(&day).unwrap();
        std::fs::write(
            day.join(format!("rollout-2026-12-17T00-00-00-{thread}.jsonl")),
            "{\"line\":1}\n",
        )
        .unwrap();
        uid
    }

    /// Read `socket` until a `move_state` for `move_id` at one of `stages`, failing on `failed`.
    async fn move_state_at(
        socket: &mut tokio_tungstenite::WebSocketStream<TcpStream>,
        move_id: &str,
        stages: &[&str],
    ) -> serde_json::Value {
        loop {
            let frame = next_json_within(socket, Duration::from_secs(60))
                .await
                .expect("the move answers");
            if frame["type"] != "move_state" || frame["move_id"] != move_id {
                continue;
            }
            if stages.contains(&frame["stage"].as_str().unwrap_or_default()) {
                return frame;
            }
            assert_ne!(frame["stage"], "failed", "{frame}");
        }
    }

    fn events_of(store: &crate::store::Store, uid: &str) -> Vec<(u64, String, String)> {
        store
            .events_after(uid, 0, 1000)
            .unwrap()
            .into_iter()
            .map(|e| (e.seq, e.kind.as_str().to_string(), e.payload.to_string()))
            .collect()
    }

    /// **A connection that is no paired device cannot be handed sandboxes it could not make** (PB-13, review): a client on the
    /// static token answers Start, and the call is told at once that no device was there, never left waiting.
    #[tokio::test]
    async fn a_client_that_is_no_paired_device_is_told_no_device_made_the_sandbox() {
        let _env = crate::ProcessEnvRead::take();
        let root =
            std::path::PathBuf::from(format!("/tmp/ccs-{}", &protocol::uid::new().unwrap()[20..]));
        let (home, _device) = live_server(protocol::config::Config::default()).await;
        let folder = moving_folder(&root);
        for (key, value) in [("user.name", "t"), ("user.email", "t@example.com")] {
            let set = std::process::Command::new("git")
                .args(["config", key, value])
                .current_dir(&folder)
                .status()
                .unwrap();
            assert!(set.success());
        }
        let uid = ended_claude_session(&home.store, &folder);
        let call = {
            let daemon = Arc::clone(&home.daemon);
            let uid = uid.clone();
            tokio::spawn(async move {
                crate::starts::start_sessions(
                    &daemon,
                    &uid,
                    vec![protocol::ipc::SessionToStart {
                        title: "Static".into(),
                        brief: "Build it.".into(),
                        place: Some("e2b".into()),
                        size: None,
                    }],
                    std::future::pending(),
                )
                .await
            })
        };
        let card = loop {
            let found =
                home.store
                    .events_after(&uid, 0, 1000)
                    .unwrap()
                    .into_iter()
                    .rev()
                    .map(|event| event.payload["card"].clone())
                    .find(|card| {
                        card["tool_name"] == "sessions_start"
                            && home.daemon.start_asks.try_lock().is_ok_and(|asks| {
                                asks.keys().any(|(_, id)| *id == card["request_id"])
                            })
                    });
            if let Some(card) = found {
                break serde_json::from_value::<protocol::ws::ApprovalCard>(card).unwrap();
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        };
        let (mut client, _) = home
            .hello(protocol::PROTOCOL_VERSION, Some("static-token-for-tests"))
            .await;
        let sessions: Vec<protocol::ws::StartRow> =
            serde_json::from_value(card.tool_input["sessions"].clone()).unwrap();
        let answer = serde_json::to_value(ClientMessage::Answer {
            request_id: card.request_id.clone(),
            payload_hash: card.payload_hash.clone(),
            decision: protocol::ws::AnswerDecision::Start { sessions },
            session_id: Some(uid.clone()),
        })
        .unwrap();
        client
            .send(Message::Text(answer.to_string()))
            .await
            .unwrap();
        let (said, refused) = tokio::time::timeout(Duration::from_secs(20), call)
            .await
            .expect("the call is told at once that no device was there")
            .unwrap();
        assert!(refused, "{said}");
        assert!(said.contains("no device was there"), "{said}");
        let _ = std::fs::remove_dir_all(&root);
    }

    /// **The device that answers a `sessions_start` card is handed its sandboxes on the connection it answered on
    /// and answers them there** (PB-13): home claims each child's move and tells the device, which answers each row
    /// with `child_sandbox`; the call returns then, with the child begun and claimed. A device that closes first
    /// leaves the call told its rows were not made (must-fail: a call that waited on no one).
    #[tokio::test]
    async fn the_device_that_answers_a_start_is_handed_its_sandboxes_and_answers_them() {
        let _env = crate::ProcessEnvRead::take();
        let root =
            std::path::PathBuf::from(format!("/tmp/ccs-{}", &protocol::uid::new().unwrap()[20..]));
        let (home, _device) = live_server(protocol::config::Config::default()).await;
        let folder = moving_folder(&root);
        for (key, value) in [("user.name", "t"), ("user.email", "t@example.com")] {
            let set = std::process::Command::new("git")
                .args(["config", key, value])
                .current_dir(&folder)
                .status()
                .unwrap();
            assert!(set.success());
        }
        let uid = ended_claude_session(&home.store, &folder);
        for closing in [false, true] {
            let call = {
                let daemon = Arc::clone(&home.daemon);
                let uid = uid.clone();
                tokio::spawn(async move {
                    crate::starts::start_sessions(
                        &daemon,
                        &uid,
                        vec![protocol::ipc::SessionToStart {
                            title: if closing { "Closing" } else { "Open" }.into(),
                            brief: "Build it.".into(),
                            place: Some("daytona".into()),
                            size: None,
                        }],
                        std::future::pending(),
                    )
                    .await
                })
            };
            let card = loop {
                let found = home
                    .store
                    .events_after(&uid, 0, 1000)
                    .unwrap()
                    .into_iter()
                    .rev()
                    .map(|event| event.payload["card"].clone())
                    .find(|card| {
                        card["tool_name"] == "sessions_start"
                            && home.daemon.start_asks.try_lock().is_ok_and(|asks| {
                                asks.keys().any(|(_, id)| *id == card["request_id"])
                            })
                    });
                if let Some(card) = found {
                    break serde_json::from_value::<protocol::ws::ApprovalCard>(card).unwrap();
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            };
            let (mut device, _) = home
                .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
                .await;
            let sessions: Vec<protocol::ws::StartRow> =
                serde_json::from_value(card.tool_input["sessions"].clone()).unwrap();
            let answer = serde_json::to_value(ClientMessage::Answer {
                request_id: card.request_id.clone(),
                payload_hash: card.payload_hash.clone(),
                decision: protocol::ws::AnswerDecision::Start { sessions },
                session_id: Some(uid.clone()),
            })
            .unwrap();
            device
                .send(Message::Text(answer.to_string()))
                .await
                .unwrap();
            let handed = loop {
                let frame = next_json_within(&mut device, Duration::from_secs(60))
                    .await
                    .expect("the device is handed its sandboxes");
                if frame["type"] == "started_children" {
                    break frame;
                }
            };
            let child = &handed["children"][0];
            assert_eq!(handed["request_id"], card.request_id.as_str());
            assert_eq!(
                (child["index"].clone(), child["place"].clone()),
                (0.into(), "Daytona".into())
            );
            if closing {
                drop(device);
                let (said, refused) = tokio::time::timeout(Duration::from_secs(20), call)
                    .await
                    .expect("the call returns once the device is gone")
                    .unwrap();
                assert!(refused, "{said}");
                assert!(
                    said.contains("The device that started it went offline"),
                    "{said}"
                );
                continue;
            }
            device
                .send(Message::Text(
                    serde_json::to_value(ClientMessage::ChildSandbox {
                        request_id: card.request_id.clone(),
                        index: 0,
                        reason: None,
                    })
                    .unwrap()
                    .to_string(),
                ))
                .await
                .unwrap();
            let (said, refused) = tokio::time::timeout(Duration::from_secs(20), call)
                .await
                .expect("the device's answer ends the call")
                .unwrap();
            assert!(!refused, "{said}");
            let child_uid = child["session_uid"].as_str().unwrap();
            assert!(
                said.contains(&format!("started as session {child_uid}")),
                "{said}"
            );
            assert!(home
                .store
                .place_of_move(child["move_id"].as_str().unwrap())
                .unwrap()
                .is_some());
        }
        let _ = std::fs::remove_dir_all(&root);
    }

    /// **A session moves to a sandbox and home again through both daemons (S2, SR4, SR5, SR8).** A device claims each
    /// move at home and hands it the sandbox; home's daemon reaches the sandbox's as one of its devices, sends the
    /// code, the log and the agent's record, and its record names the sandbox; the sandbox numbers on from home's last.
    /// While the sandbox writes it, home refuses a message to it. Back, home lands the code, adds the sandbox's events
    /// with their numbers, and the sandbox refuses a message. Must-fail: a sandbox that takes the session over
    /// before home's write (an activate that ignores the epoch) writes while home's record names home.
    #[tokio::test]
    async fn a_session_moves_to_a_sandbox_and_home_through_both_daemons() {
        let _env = crate::ProcessEnvRead::take();
        let root =
            std::path::PathBuf::from(format!("/tmp/ccm-{}", &protocol::uid::new().unwrap()[20..]));
        let (claude, _) = crate::start_session::test_claude(&root.join("claude"));
        let mut config = protocol::config::Config::default();
        config
            .agent_bins
            .insert("claude".into(), claude.to_string_lossy().into_owned());
        let (home, _device) = live_server(config).await;
        let (sandbox, _) = live_server(protocol::config::Config::default()).await;
        let folder = moving_folder(&root);
        let uid = ended_claude_session(&home.store, &folder);
        assert!(sandbox
            .daemon
            .sandbox
            .set(crate::sandbox::Sandbox {
                session_uid: uid.clone(),
                secret: sandbox.token.to_string()
            })
            .is_ok());

        let (mut device, ack) = home
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        assert_eq!(ack["type"], "hello_ack", "{ack}");
        let ask = |frame: serde_json::Value| Message::Text(frame.to_string());
        // Its own move ids: a move's transfer is kept under its id.
        let (m_out, m_home) = (format!("{uid}-out"), format!("{uid}-home"));
        device
            .send(ask(
                serde_json::json!({"type": "claim_move", "move_id": m_out, "direction": "out",
                "session_id": uid, "place": "E2B"}),
            ))
            .await
            .unwrap();
        let claimed = move_state_at(&mut device, &m_out, &["claimed"]).await;
        assert_eq!(
            claimed["cwd"],
            folder.to_string_lossy().as_ref(),
            "{claimed}"
        );
        assert!(claimed["root"].as_str().is_some(), "{claimed}");
        device
            .send(ask(
                serde_json::json!({"type": "claim_move", "move_id": "m-other", "direction": "out",
                "session_id": uid, "place": "Vercel"}),
            ))
            .await
            .unwrap();
        let busy = move_state_at(&mut device, "m-other", &["failed"]).await;
        assert_eq!(busy["reason"], "This session is already moving.");
        device
            .send(ask(
                serde_json::json!({"type": "run_move", "move_id": m_out,
                "address": format!("http://{}", sandbox.addr), "secret": sandbox.token.as_str()}),
            ))
            .await
            .unwrap();
        move_state_at(&mut device, &m_out, &["moved"]).await;
        assert_eq!(
            events_of(&sandbox.store, &uid),
            events_of(&home.store, &uid),
            "the sandbox holds home's log"
        );
        assert_eq!(sandbox.store.place(&uid).unwrap().unwrap().epoch, 1);
        assert!(
            crate::claude_host::run_dir(&protocol::root_dir(), &uid)
                .join("host.log")
                .is_file(),
            "the run's folder its next message launches into"
        );

        device
            .send(ask(
                serde_json::json!({"type": "send_text", "session_id": uid, "text": "at home?",
                "submit": true, "request_id": "r-home"}),
            ))
            .await
            .unwrap();
        let refused = loop {
            let frame = next_json(&mut device).await.unwrap();
            if frame["type"] == "error" {
                break frame;
            }
        };
        assert_eq!(refused["code"], "moved", "{refused}");
        assert!(
            refused["message"].as_str().unwrap().contains("in E2B now"),
            "{refused}"
        );

        use protocol::event::{EventKind, PendingEvent, SessionKey, Source};
        for text in ["third", "fourth"] {
            sandbox
                .store
                .append_event(&PendingEvent::new(
                    &SessionKey::new(&uid, &uid),
                    EventKind::UserMessage,
                    serde_json::json!({"text": text}),
                    Source::Daemon,
                ))
                .unwrap();
        }
        assert_eq!(sandbox.store.max_seq(&uid).unwrap(), 5);

        device
            .send(ask(
                serde_json::json!({"type": "claim_move", "move_id": m_home, "direction": "home",
                "session_id": uid}),
            ))
            .await
            .unwrap();
        move_state_at(&mut device, &m_home, &["claimed"]).await;
        device
            .send(ask(
                serde_json::json!({"type": "run_move", "move_id": m_home,
                "address": format!("http://{}", sandbox.addr), "secret": sandbox.token.as_str()}),
            ))
            .await
            .unwrap();
        move_state_at(&mut device, &m_home, &["home"]).await;
        assert_eq!(
            events_of(&home.store, &uid),
            events_of(&sandbox.store, &uid),
            "home holds the whole log"
        );
        assert!(home.store.place(&uid).unwrap().unwrap().here);
        let (mut there, _) = sandbox
            .hello_with_frame(hello_as(&sandbox.token, "CodeConnect"))
            .await;
        there
            .send(ask(
                serde_json::json!({"type": "send_text", "session_id": uid, "text": "still here?",
                "submit": true, "request_id": "r-there"}),
            ))
            .await
            .unwrap();
        let refused = loop {
            let frame = next_json(&mut there).await.unwrap();
            if frame["type"] == "error" {
                break frame;
            }
        };
        assert_eq!(refused["code"], "moved", "{refused}");
        let _ = std::fs::remove_dir_all(&root);
    }

    #[tokio::test]
    async fn moving_claude_home_preserves_another_sessions_project_memory() -> anyhow::Result<()> {
        use std::fs;
        let _env = crate::ProcessEnvRead::take();
        let original = std::time::UNIX_EPOCH + Duration::from_secs(1_700_000_000);
        let edited = original + Duration::from_millis(123);
        let write = |path: &std::path::Path, text: &str, time| {
            fs::write(path, text)?;
            fs::File::open(path)?.set_modified(time)
        };
        let mut landed = Vec::new();
        let mut times = Vec::new();
        for (case, home_edit, sandbox_edit) in [
            ("home only", true, None),
            ("sandbox only", false, Some("MEMORY.md")),
            ("different files", true, Some("other.md")),
        ] {
            let root = tempfile::tempdir()?;
            let (home, mut device) = mode_home(root.path(), &root.path().join("no-host")).await;
            let folder = moving_folder(root.path());
            let account = crate::accounts::AccountEnv::for_account(
                &protocol::root_dir(),
                &home.store.fixture_account("claude"),
            )?
            .unwrap();
            // The two daemons share a process. Only home uses the account slot.
            let sandbox_home = crate::agent_record::agent_home(
                &protocol::agent::AgentKind::Claude,
                None,
                &crate::start_session::phone_environment(),
            )
            .unwrap();
            let projects = sandbox_home.join("projects");
            fs::create_dir_all(&projects)?;
            let remote = tempfile::tempdir_in(projects)?;
            let project = account
                .folder()
                .join("projects")
                .join(remote.path().file_name().unwrap());
            let local = project.join("memory");
            let away = remote.path().join("memory");
            fs::create_dir_all(&local)?;
            let session = || -> anyhow::Result<String> {
                let uid = ended_claude_session(&home.store, &folder);
                home.store.write().execute(
                    "UPDATE sessions SET claude_session_id = session_uid WHERE session_uid = ?1",
                    [&uid],
                )?;
                fs::write(project.join(format!("{uid}.jsonl")), "{}\n")?;
                Ok(uid)
            };
            let a = session()?;
            let b = session()?;
            let sandbox = sandbox_for(&a).await;
            let note = local.join("MEMORY.md");
            write(&note, "original", original)?;
            write(&local.join("other.md"), "other", original)?;
            move_by(&mut device, &sandbox, &a, "out", true, false).await;
            assert!(remote.path().join(format!("{a}.jsonl")).exists());
            assert!(!remote.path().join(format!("{b}.jsonl")).exists());
            let copy = away.join("MEMORY.md");
            assert_eq!(fs::read_to_string(&copy)?, "original");
            let sent = copy.metadata()?.modified()?;
            if let Some(name) = sandbox_edit {
                write(&away.join(name), "A in sandbox", edited)?;
            }
            if home_edit {
                write(&note, "B at home", edited)?;
            }
            move_by(&mut device, &sandbox, &a, "home", false, false).await;
            assert!(home.store.place(&a)?.unwrap().here);
            let after = fs::read_to_string(&note)?;
            let other = fs::read_to_string(local.join("other.md"))?;
            let received = note.metadata()?.modified()?;
            println!(
                "{case}: MEMORY.md={after:?} other.md={other:?} times preserved={}",
                sent == original && received == edited
            );
            assert_eq!(
                other,
                if sandbox_edit == Some("other.md") {
                    "A in sandbox"
                } else {
                    "other"
                }
            );
            landed.push(after);
            times.push((sent, received));
        }
        assert_eq!(landed, ["B at home", "A in sandbox", "B at home"]);
        assert_eq!(times, [(original, edited); 3]);
        Ok(())
    }

    /// Two daemons on loopback, a session at home in a git folder, and the sandbox serving it with the token as its
    /// secret; a device said hello at home.
    async fn moving_pair(
        tag: &str,
    ) -> (
        LiveServer,
        LiveServer,
        String,
        std::path::PathBuf,
        tokio_tungstenite::WebSocketStream<TcpStream>,
    ) {
        moving_pair_with(
            tag,
            protocol::config::Config::default(),
            protocol::config::Config::default(),
        )
        .await
    }

    /// [`moving_pair`] with home's daemon on `config` and the sandbox's on `sandbox_config`.
    async fn moving_pair_with(
        tag: &str,
        mut config: protocol::config::Config,
        sandbox_config: protocol::config::Config,
    ) -> (
        LiveServer,
        LiveServer,
        String,
        std::path::PathBuf,
        tokio_tungstenite::WebSocketStream<TcpStream>,
    ) {
        let root = std::path::PathBuf::from(format!(
            "/tmp/ccm-{tag}-{}",
            &protocol::uid::new().unwrap()[20..]
        ));
        let (claude, _) = crate::start_session::test_claude(&root.join("claude"));
        config
            .agent_bins
            .insert("claude".into(), claude.to_string_lossy().into_owned());
        let (home, _device) = live_server(config).await;
        let (sandbox, _) = live_server(sandbox_config).await;
        let folder = moving_folder(&root);
        let uid = ended_claude_session(&home.store, &folder);
        assert!(sandbox
            .daemon
            .sandbox
            .set(crate::sandbox::Sandbox {
                session_uid: uid.clone(),
                secret: sandbox.token.to_string()
            })
            .is_ok());
        let (device, _) = home
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        (home, sandbox, uid, root, device)
    }

    fn ask_frame(frame: serde_json::Value) -> Message {
        Message::Text(frame.to_string())
    }

    /// The session `uid` at `server` running under an agent host this test plays: told to stop, its process ends and
    /// its end is filed as the host's reader files the end of a process that ended.
    async fn running_under_a_host(server: &LiveServer, uid: &str) {
        use protocol::event::Lifecycle;
        const HOST: protocol::proc_identity::ProcessIdentity =
            protocol::proc_identity::ProcessIdentity {
                pid: 4242,
                birth: protocol::proc_identity::BirthIdentity {
                    start_sec: 1,
                    start_usec: 2,
                },
            };
        server.store.set_lifecycle(uid, Lifecycle::Live).unwrap();
        server.store.record_host(uid, &HOST, None).unwrap();
        let (to_agent, mut agent) = tokio::sync::mpsc::unbounded_channel();
        server
            .daemon
            .host_link_attached(uid, crate::state::HostLink::Claude(to_agent))
            .await;
        let (daemon, uid) = (Arc::clone(&server.daemon), uid.to_string());
        tokio::spawn(async move {
            if let Some(protocol::host::ToHost::Stop { .. }) = agent.recv().await {
                daemon
                    .end_hosted_run(
                        &uid,
                        HOST,
                        None,
                        Lifecycle::Live,
                        Lifecycle::Exited,
                        serde_json::json!({"exit_code": null, "reason": crate::claude_host::PROCESS_ENDED}),
                    )
                    .await
                    .unwrap();
            }
        });
    }

    /// How a daemon lists the session `uid`: its lifecycle, and whether a message relaunches it.
    async fn listed_lifecycle(daemon: &Daemon, uid: &str) -> (protocol::event::Lifecycle, bool) {
        let session = daemon
            .sessions()
            .await
            .unwrap()
            .into_iter()
            .find(|session| session.session_uid == uid)
            .expect("the session is listed");
        (session.lifecycle, session.relaunchable)
    }

    /// **A session a move stopped reads as it carries on, wherever it is, until its next message; End still ends it.**
    /// Its agent stops for the move out and for nothing else, and it is listed live by home's copy, by the sandbox that
    /// writes it and by home once it is back, its move's end marked so no app draws it as the session's end. End at home
    /// then ends it as any run, relaunchable: a reply carries it on on the Mac. Must-fail: 0.19.71 lists it ended at
    /// every point after the stop, which reads Ended, a "Session ended" row, and Remove in End's and Move's place.
    #[tokio::test]
    async fn a_session_a_move_stopped_reads_live_until_its_next_message() {
        use protocol::event::Lifecycle;
        let _env = crate::ProcessEnvRead::take();
        let (home, sandbox, uid, root, mut device) = moving_pair("carries").await;
        running_under_a_host(&home, &uid).await;
        for direction in ["out", "home"] {
            device
                .send(ask_frame(serde_json::json!({
                    "type": "claim_move", "move_id": direction, "direction": direction,
                    "session_id": uid, "place": "E2B"
                })))
                .await
                .unwrap();
            move_state_at(&mut device, direction, &["claimed"]).await;
            device
                .send(ask_frame(serde_json::json!({
                    "type": "run_move", "move_id": direction,
                    "address": format!("http://{}", sandbox.addr), "secret": sandbox.token.as_str()
                })))
                .await
                .unwrap();
            if direction == "out" {
                move_state_at(&mut device, direction, &["moved"]).await;
                assert_eq!(
                    listed_lifecycle(&home.daemon, &uid).await,
                    (Lifecycle::Live, false),
                    "home's copy"
                );
                assert_eq!(
                    listed_lifecycle(&sandbox.daemon, &uid).await,
                    (Lifecycle::Live, false),
                    "in the sandbox"
                );
                let ends: Vec<serde_json::Value> = sandbox
                    .store
                    .events_after(&uid, 0, 1000)
                    .unwrap()
                    .into_iter()
                    .filter(|event| event.kind == protocol::event::EventKind::SessionEnd)
                    .map(|event| event.payload)
                    .collect();
                assert_eq!(
                    ends.last().and_then(|end| end.get("moved")),
                    Some(&serde_json::Value::Bool(true)),
                    "the move's end: {ends:?}"
                );
            }
        }
        move_state_at(&mut device, "home", &["home"]).await;
        let back = listed_lifecycle(&home.daemon, &uid).await;
        let ended = crate::claude_host::stop_run(&home.daemon, &uid).await;
        let after_end = listed_lifecycle(&home.daemon, &uid).await;
        let _ = std::fs::remove_dir_all(&root);
        assert_eq!(back, (Lifecycle::Live, false), "back home");
        assert!(
            matches!(ended, protocol::ws::StopRunResult::AlreadyEnded),
            "{ended:?}"
        );
        assert_eq!(after_end, (Lifecycle::Exited, true), "ended at home");
    }

    /// **A move given up while it stops the agent marks none of the run's later ends.** The move out is cancelled while
    /// the agent it told to stop has not ended yet; End then ends the run as any run: it reads ended, and relaunchable.
    /// Must-fail: the move's mark outlives its aborted stop, so End's own end is filed as the move's and the session
    /// reads live.
    #[tokio::test]
    async fn a_move_cancelled_while_it_stops_the_agent_marks_no_later_end() {
        use protocol::event::Lifecycle;
        const HOST: protocol::proc_identity::ProcessIdentity =
            protocol::proc_identity::ProcessIdentity {
                pid: 4242,
                birth: protocol::proc_identity::BirthIdentity {
                    start_sec: 1,
                    start_usec: 2,
                },
            };
        let _env = crate::ProcessEnvRead::take();
        let (home, sandbox, uid, root, mut device) = moving_pair("given-up").await;
        home.store.set_lifecycle(&uid, Lifecycle::Live).unwrap();
        home.store.record_host(&uid, &HOST, None).unwrap();
        let (to_agent, mut agent) = tokio::sync::mpsc::unbounded_channel();
        home.daemon
            .host_link_attached(&uid, crate::state::HostLink::Claude(to_agent))
            .await;
        // Its process is slow to end: the move's stop goes unanswered, and End's ends it.
        let (stopped, mut told) = tokio::sync::mpsc::unbounded_channel();
        let (daemon, ending) = (Arc::clone(&home.daemon), uid.clone());
        tokio::spawn(async move {
            let mut stops = 0;
            while let Some(message) = agent.recv().await {
                if !matches!(message, protocol::host::ToHost::Stop { .. }) {
                    continue;
                }
                stops += 1;
                let _ = stopped.send(());
                if stops == 2 {
                    daemon
                        .end_hosted_run(
                            &ending,
                            HOST,
                            None,
                            Lifecycle::Stopping,
                            Lifecycle::Exited,
                            crate::claude_host::stopped_end(),
                        )
                        .await
                        .unwrap();
                }
            }
        });
        device
            .send(ask_frame(serde_json::json!({
                "type": "claim_move", "move_id": "given-up", "direction": "out",
                "session_id": uid, "place": "E2B"
            })))
            .await
            .unwrap();
        move_state_at(&mut device, "given-up", &["claimed"]).await;
        device
            .send(ask_frame(serde_json::json!({
                "type": "run_move", "move_id": "given-up",
                "address": format!("http://{}", sandbox.addr), "secret": sandbox.token.as_str()
            })))
            .await
            .unwrap();
        told.recv().await.expect("the move tells the agent to stop");
        device
            .send(ask_frame(
                serde_json::json!({"type": "cancel_move", "move_id": "given-up"}),
            ))
            .await
            .unwrap();
        move_state_at(&mut device, "given-up", &["cancelled"]).await;
        let ended = crate::claude_host::stop_run(&home.daemon, &uid).await;
        told.recv().await.expect("End tells the agent to stop");
        for _ in 0..200 {
            if home.store.get_session(&uid).unwrap().unwrap().lifecycle == Lifecycle::Exited {
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        let ends: Vec<serde_json::Value> = home
            .store
            .events_after(&uid, 0, 1000)
            .unwrap()
            .into_iter()
            .filter(|event| event.kind == protocol::event::EventKind::SessionEnd)
            .map(|event| event.payload)
            .collect();
        let listed = listed_lifecycle(&home.daemon, &uid).await;
        let _ = std::fs::remove_dir_all(&root);
        assert!(
            matches!(ended, protocol::ws::StopRunResult::Stopping),
            "{ended:?}"
        );
        assert_eq!(
            ends.last().and_then(|end| end.get("moved")),
            None,
            "End's end: {ends:?}"
        );
        assert_eq!(listed, (Lifecycle::Exited, true), "ended");
    }

    /// The model a daemon lists for the session `uid`, and the name it gives it.
    async fn listed_model(daemon: &Daemon, uid: &str) -> (Option<String>, Option<String>) {
        let session = daemon
            .sessions()
            .await
            .unwrap()
            .into_iter()
            .find(|session| session.session_uid == uid)
            .expect("the session is listed");
        (session.model.map(|fact| fact.value), session.model_label)
    }

    /// **A session names its model wherever a move lands it.** Moved out, the sandbox names the model the session ran on
    /// at home; brought home, home names the one it ran on in the sandbox, by the sandbox's own list of models. Must-fail:
    /// 0.19.71's daemons keep the facts they held before the move (the sandbox's none, home's from before it left) and
    /// home keeps its own list of models, so the apps print the raw id and a chip reading "Model".
    #[tokio::test]
    async fn a_moved_session_names_its_model_where_it_lands() {
        use protocol::event::{EventKind, PendingEvent, SessionKey, Source};
        let _env = crate::ProcessEnvRead::take();
        let (home, sandbox, uid, root, mut device) = moving_pair("model").await;
        let models = |name: &str, model: &str| {
            serde_json::json!({"models": [
                {"value": "default", "resolvedModel": "claude-opus-5-5", "displayName": "Default (recommended)",
                 "description": "Use the default model (currently Opus 5.5) · $4/$20 per Mtok"},
                {"value": name.to_lowercase(), "resolvedModel": model, "displayName": name,
                 "description": format!("{name} 5.5 · Efficient for routine tasks")}
            ]})
        };
        // A run on `model` that has ended, as a move finds it.
        let ran = |model: &str| {
            [
                PendingEvent::new(
                    &SessionKey::new(&uid, &uid),
                    EventKind::SessionStart,
                    serde_json::json!({"model": model, "permissionMode": "default"}),
                    Source::Sdk,
                ),
                PendingEvent::new(
                    &SessionKey::new(&uid, &uid),
                    EventKind::TurnComplete,
                    serde_json::json!({}),
                    Source::Sdk,
                ),
                PendingEvent::new(
                    &SessionKey::new(&uid, &uid),
                    EventKind::SessionEnd,
                    serde_json::json!({"exit_code": null, "reason": crate::claude_host::PROCESS_ENDED}),
                    Source::Daemon,
                ),
            ]
        };
        home.store
            .keep_hosted_models(&uid, &models("Sonnet", "claude-sonnet-5-5"))
            .unwrap();
        for event in ran("claude-sonnet-5-5") {
            home.daemon.ingest(event).await.unwrap();
        }
        assert_eq!(
            listed_model(&home.daemon, &uid).await,
            (Some("claude-sonnet-5-5".into()), Some("Sonnet 5.5".into())),
            "at home"
        );
        for direction in ["out", "home"] {
            device
                .send(ask_frame(serde_json::json!({
                    "type": "claim_move", "move_id": direction, "direction": direction,
                    "session_id": uid, "place": "E2B"
                })))
                .await
                .unwrap();
            move_state_at(&mut device, direction, &["claimed"]).await;
            device
                .send(ask_frame(serde_json::json!({
                    "type": "run_move", "move_id": direction,
                    "address": format!("http://{}", sandbox.addr), "secret": sandbox.token.as_str()
                })))
                .await
                .unwrap();
            if direction == "out" {
                move_state_at(&mut device, direction, &["moved"]).await;
                assert_eq!(
                    listed_model(&sandbox.daemon, &uid).await,
                    (Some("claude-sonnet-5-5".into()), Some("Sonnet 5.5".into())),
                    "moved out"
                );
                // Its next run there, on a model of the sandbox's agent's own list.
                sandbox
                    .store
                    .keep_hosted_models(&uid, &models("Haiku", "claude-haiku-5-5"))
                    .unwrap();
                for event in ran("claude-haiku-5-5") {
                    sandbox.daemon.ingest(event).await.unwrap();
                }
            }
        }
        move_state_at(&mut device, "home", &["home"]).await;
        let back = listed_model(&home.daemon, &uid).await;
        let _ = std::fs::remove_dir_all(&root);
        assert_eq!(
            back,
            (Some("claude-haiku-5-5".into()), Some("Haiku 5.5".into())),
            "brought home"
        );
    }

    #[tokio::test]
    async fn a_move_home_reports_the_sandbox_total_even_on_retry() {
        let _env = crate::ProcessEnvRead::take();
        let (_home, sandbox, uid, root, mut device) = moving_pair("usage").await;
        for direction in ["out", "home"] {
            device
                .send(ask_frame(serde_json::json!({
                    "type":"claim_move", "move_id":direction, "direction":direction,
                    "session_id":uid, "place":"E2B"
                })))
                .await
                .unwrap();
            move_state_at(&mut device, direction, &["claimed"]).await;
            device.send(ask_frame(serde_json::json!({
                "type":"run_move", "move_id":direction, "address":format!("http://{}", sandbox.addr),
                "secret":sandbox.token.as_str(), "timer":{
                    "starts_turn":false, "resumed":false, "observed_ms":0, "cpus":2,
                    "deadline_ms":protocol::time::now_unix_ms()+3_600_000,
                    "allowance_seconds":(direction == "out").then_some(3600), "warning":""
                }
            }))).await.unwrap();
            if direction == "out" {
                move_state_at(&mut device, direction, &["moved"]).await;
            }
        }
        let done = move_state_at(&mut device, "home", &["home"]).await;
        device
            .send(ask_frame(
                serde_json::json!({"type":"get_move","move_id":"home"}),
            ))
            .await
            .unwrap();
        let retry = move_state_at(&mut device, "home", &["home"]).await;
        let (month, total): (String, u64) = sandbox
            .store
            .read()
            .query_row("SELECT month, vcpu_ms FROM sandbox_usage", [], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })
            .unwrap();
        let _ = std::fs::remove_dir_all(&root);
        assert!(total > 0);
        let usage = serde_json::json!({"month":month,"vcpu_ms":total});
        assert_eq!(done["usage"], usage);
        assert_eq!(retry["usage"], usage);
    }

    /// Move the pair's session out and home again under ids of its own, with a commit at home on its branch while it
    /// is away.
    async fn out_and_home_after_a_home_commit(
        device: &mut tokio_tungstenite::WebSocketStream<TcpStream>,
        sandbox: &LiveServer,
        uid: &str,
        folder: &std::path::Path,
    ) {
        for (direction, reached) in [("out", "moved"), ("home", "home")] {
            // Its own move ids: a move's transfer is kept under its id.
            let move_id = format!("{uid}-{direction}");
            if direction == "home" {
                let status = std::process::Command::new("git")
                    .args(["-c", "user.name=t", "-c", "user.email=t@example.com"])
                    .args(["commit", "-q", "-m", "at home"])
                    .current_dir(folder)
                    .status()
                    .unwrap();
                assert!(status.success());
            }
            device
                .send(ask_frame(serde_json::json!({
                    "type": "claim_move", "move_id": move_id, "direction": direction,
                    "session_id": uid, "place": "E2B"
                })))
                .await
                .unwrap();
            move_state_at(device, &move_id, &["claimed"]).await;
            device
                .send(ask_frame(serde_json::json!({
                    "type": "run_move", "move_id": move_id,
                    "address": format!("http://{}", sandbox.addr), "secret": sandbox.token.as_str()
                })))
                .await
                .unwrap();
            move_state_at(device, &move_id, &[reached]).await;
        }
    }

    /// **Work that comes home to a changed copy lands where Start makes a worktree, is listed as the repository's on
    /// its branch, and its log says so (C11).** Home committed on the session's branch while it was away, so the work
    /// comes back on `feature-2` in a new worktree: `<repository>/.claude/worktrees/feature-2`, listed at once under
    /// the repository's name with that branch, and one notice names the branch. Must-fail: a worktree beside the
    /// repository, listed by its folder's name with no branch, and a log that says nothing of it.
    #[tokio::test]
    async fn work_that_comes_home_to_a_changed_copy_lands_in_a_worktree_of_the_repository() {
        let _env = crate::ProcessEnvRead::take();
        let (home, sandbox, uid, root, mut device) = moving_pair("landing").await;
        let folder = root.join("project");
        out_and_home_after_a_home_commit(&mut device, &sandbox, &uid, &folder).await;
        let mut listed = None;
        for _ in 0..100 {
            let summary = home
                .daemon
                .sessions()
                .await
                .unwrap()
                .into_iter()
                .find(|summary| summary.session_uid == uid)
                .expect("the session is listed");
            let read = summary.git_branch.is_some();
            listed = Some(summary);
            if read {
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        let listed = listed.unwrap();
        let notices: Vec<serde_json::Value> = home
            .store
            .events_after(&uid, 0, 1000)
            .unwrap()
            .into_iter()
            .filter(|event| event.payload["notification_type"] == "came_back")
            .map(|event| event.payload)
            .collect();
        // Where Start makes one: the main checkout as git names it, its real path.
        let worktree = folder
            .canonicalize()
            .unwrap()
            .join(".claude/worktrees/feature-2");
        let landed = worktree.join("a.txt").is_file();
        let _ = std::fs::remove_dir_all(&root);
        assert_eq!(
            (
                listed.cwd.as_str(),
                listed.project_label.as_str(),
                listed.git_branch.as_deref(),
                listed.in_worktree,
            ),
            (
                worktree.to_str().unwrap(),
                "project",
                Some("feature-2"),
                true
            ),
            "{listed:?}"
        );
        assert!(landed, "the work is in the worktree");
        assert_eq!(
            notices,
            vec![serde_json::json!({"notification_type": "came_back", "branch": "feature-2"})]
        );
    }

    /// **Work that comes home is listed on its branch as soon as the move ends** (C11): home reads the folder the work
    /// landed in before it says the move is over, so with home's git slow the first listing after `home` names
    /// `feature-2`. Must-fail: a read left running in the background lists no branch there.
    #[tokio::test]
    async fn work_that_comes_home_is_listed_on_its_branch_when_the_move_ends() {
        let _env = crate::ProcessEnvRead::take();
        let slow = tempfile::tempdir().unwrap();
        let git = slow.path().join("git");
        std::fs::write(
            &git,
            format!(
                "#!/bin/sh\nsleep 1\nexec {} \"$@\"\n",
                crate::git::git_bin(None).unwrap().display()
            ),
        )
        .unwrap();
        std::fs::set_permissions(&git, std::os::unix::fs::PermissionsExt::from_mode(0o755))
            .unwrap();
        let config = protocol::config::Config {
            git_bin: Some(git.display().to_string()),
            ..protocol::config::Config::default()
        };
        let (home, sandbox, uid, root, mut device) =
            moving_pair_with("listed", config, protocol::config::Config::default()).await;
        out_and_home_after_a_home_commit(&mut device, &sandbox, &uid, &root.join("project")).await;
        let listed = home
            .daemon
            .sessions()
            .await
            .unwrap()
            .into_iter()
            .find(|summary| summary.session_uid == uid)
            .expect("the session is listed");
        let _ = std::fs::remove_dir_all(&root);
        assert_eq!(
            listed.git_branch.as_deref(),
            Some("feature-2"),
            "{listed:?}"
        );
    }

    /// **A title being written in a sandbox goes home with the session** (L20): the move home waits for the sandbox's
    /// title writer as it waits for a turn, so a session moved home right after its first message comes home with the
    /// title written for it. Must-fail: packed before the writer answers, it comes home titled by its first message.
    #[tokio::test]
    async fn a_title_being_written_in_a_sandbox_goes_home_with_the_session() {
        let _env = crate::ProcessEnvRead::take();
        let writer = tempfile::tempdir().unwrap();
        let (claude, _) = crate::start_session::test_claude(writer.path());
        std::fs::write(claude.with_extension("ask"), "Router load test\n").unwrap();
        let slow = writer.path().join("slow-claude");
        std::fs::write(
            &slow,
            format!(
                "#!/bin/sh\n[ \"$1\" = -p ] && sleep 4\nexec '{}' \"$@\"\n",
                claude.display()
            ),
        )
        .unwrap();
        std::fs::set_permissions(&slow, std::os::unix::fs::PermissionsExt::from_mode(0o755))
            .unwrap();
        let sandbox_config = protocol::config::Config {
            claude_bin: Some(slow.display().to_string()),
            ..protocol::config::Config::default()
        };
        let (home, sandbox, uid, root, mut device) =
            moving_pair_with("title", protocol::config::Config::default(), sandbox_config).await;
        sandbox
            .daemon
            .relaunch_from
            .set((root.clone(), Ok(root.join("codeconnect"))))
            .unwrap();
        for (direction, reached) in [("out", "moved"), ("home", "home")] {
            // Its own move ids: a move's transfer is kept under its id.
            let move_id = format!("{uid}-{direction}");
            if direction == "home" {
                // Its first message, written down in the sandbox, starts its title writer there.
                sandbox
                    .daemon
                    .ingest(protocol::event::PendingEvent::new(
                        &protocol::event::SessionKey::new(&uid, &uid),
                        protocol::event::EventKind::UserMessage,
                        serde_json::json!({"text": "first"}),
                        protocol::event::Source::Daemon,
                    ))
                    .await
                    .unwrap();
            }
            device
                .send(ask_frame(serde_json::json!({
                    "type": "claim_move", "move_id": move_id, "direction": direction,
                    "session_id": uid, "place": "E2B"
                })))
                .await
                .unwrap();
            move_state_at(&mut device, &move_id, &["claimed"]).await;
            device
                .send(ask_frame(serde_json::json!({
                    "type": "run_move", "move_id": move_id,
                    "address": format!("http://{}", sandbox.addr), "secret": sandbox.token.as_str()
                })))
                .await
                .unwrap();
            move_state_at(&mut device, &move_id, &[reached]).await;
        }
        let title = home.store.run_titles().unwrap().get(&uid).cloned();
        let _ = std::fs::remove_dir_all(&root);
        assert_eq!(title.as_deref(), Some("Router load test"));
    }

    /// **Every connection that runs a move hears its end, and a move carried on after its flip finishes (review F4,
    /// F3).** Home's record names the sandbox while the sandbox holds nothing (its daemon started again and lost what it
    /// staged); a device that runs the move again, on a second connection too, hears `moved`, and the sandbox writes
    /// the session with home's log. Must-fail: the second connection never hears the end; the sandbox refuses to take
    /// over a package it no longer holds.
    #[tokio::test]
    async fn a_move_carried_on_after_its_flip_finishes_and_every_runner_hears_it() {
        let _env = crate::ProcessEnvRead::take();
        let (home, sandbox, uid, root, mut first) = moving_pair("flip").await;
        assert_eq!(
            home.store
                .claim_move(&uid, "m-carried", protocol::ws::MoveDirection::Out, "E2B")
                .unwrap(),
            crate::store_move::Claim::Claimed
        );
        home.store.freeze_out(&uid, "m-carried", None).unwrap();
        assert_eq!(
            home.store.flip_out(&uid, "m-carried").unwrap(),
            crate::store_move::Flip::Done(1)
        );
        let (mut second, _) = home
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        let run = serde_json::json!({"type": "run_move", "move_id": "m-carried",
            "address": format!("http://{}", sandbox.addr), "secret": sandbox.token.as_str()});
        first.send(ask_frame(run.clone())).await.unwrap();
        second.send(ask_frame(run)).await.unwrap();
        move_state_at(&mut first, "m-carried", &["moved"]).await;
        move_state_at(&mut second, "m-carried", &["moved"]).await;
        assert_eq!(
            events_of(&sandbox.store, &uid),
            events_of(&home.store, &uid)
        );
        assert!(sandbox.store.place(&uid).unwrap().unwrap().here);
        let _ = std::fs::remove_dir_all(&root);
    }

    /// Move the session out through the pair's daemons and say the sandbox's turn is running there.
    async fn out_with_a_running_turn(
        sandbox: &LiveServer,
        uid: &str,
        device: &mut tokio_tungstenite::WebSocketStream<TcpStream>,
    ) {
        device
            .send(ask_frame(
                serde_json::json!({"type": "claim_move", "move_id": "m-out", "direction": "out",
                "session_id": uid, "place": "E2B"}),
            ))
            .await
            .unwrap();
        move_state_at(device, "m-out", &["claimed"]).await;
        device
            .send(ask_frame(
                serde_json::json!({"type": "run_move", "move_id": "m-out",
                "address": format!("http://{}", sandbox.addr), "secret": sandbox.token.as_str()}),
            ))
            .await
            .unwrap();
        move_state_at(device, "m-out", &["moved"]).await;
        sandbox
            .store
            .append_event(&protocol::event::PendingEvent::new(
                &protocol::event::SessionKey::new(uid, uid),
                protocol::event::EventKind::SessionStart,
                serde_json::json!({}),
                protocol::event::Source::Sdk,
            ))
            .unwrap();
    }

    /// **End stops the sandbox's working turn at once; only a plain return waits for it (Q13, LC3).** The sandbox's
    /// agent is told to stop while its turn still runs when the move home says `interrupt`, and not before the turn
    /// ends when it does not. Must-fail: a `run_move` that leaves `interrupt` out of its `freeze_move` waits for a
    /// turn nothing is going to end.
    #[tokio::test]
    async fn a_move_home_that_interrupts_stops_the_sandboxs_agent_while_its_turn_runs() {
        let _env = crate::ProcessEnvRead::take();
        for interrupt in [true, false] {
            let (_home, sandbox, uid, root, mut device) = moving_pair("interrupt").await;
            out_with_a_running_turn(&sandbox, &uid, &mut device).await;
            let (to_agent, mut agent) = tokio::sync::mpsc::unbounded_channel();
            sandbox
                .daemon
                .host_link_attached(&uid, crate::state::HostLink::Claude(to_agent))
                .await;
            device
                .send(ask_frame(
                    serde_json::json!({"type": "claim_move", "move_id": "m-back", "direction": "home",
                    "session_id": uid}),
                ))
                .await
                .unwrap();
            move_state_at(&mut device, "m-back", &["claimed"]).await;
            let mut run = serde_json::json!({"type": "run_move", "move_id": "m-back",
                "address": format!("http://{}", sandbox.addr), "secret": sandbox.token.as_str()});
            if interrupt {
                run["interrupt"] = true.into();
            }
            device.send(ask_frame(run)).await.unwrap();
            move_state_at(&mut device, "m-back", &["waiting"]).await;
            let stopped = tokio::time::timeout(Duration::from_secs(3), agent.recv()).await;
            assert_eq!(
                matches!(stopped, Ok(Some(protocol::host::ToHost::Stop { .. }))),
                interrupt,
                "interrupt {interrupt}: {stopped:?}"
            );
            sandbox
                .store
                .append_event(&protocol::event::PendingEvent::new(
                    &protocol::event::SessionKey::new(&uid, &uid),
                    protocol::event::EventKind::TurnComplete,
                    serde_json::json!({}),
                    protocol::event::Source::Sdk,
                ))
                .unwrap();
            if !interrupt {
                let stopped = tokio::time::timeout(Duration::from_secs(10), agent.recv()).await;
                assert!(
                    matches!(stopped, Ok(Some(protocol::host::ToHost::Stop { .. }))),
                    "{stopped:?}"
                );
            }
            move_state_at(&mut device, "m-back", &["home"]).await;
            let _ = std::fs::remove_dir_all(&root);
        }
    }

    /// A daemon for the mode tests, in `root`: Claude and Codex both ready and signed in, a Claude run's launches made
    /// with `host` as its agent host, so the start a launch records can be read, and Codex's with a stand-in that counts
    /// each app-server launch in `<root>/launches` and waits, the test playing the app-server ([`codex_relaunched`]);
    /// given `serves`, a sandbox serving that session.
    async fn mode_daemon(
        root: &std::path::Path,
        host: &std::path::Path,
        serves: Option<&str>,
    ) -> LiveServer {
        let (claude, _) = crate::start_session::test_claude(&root.join("claude"));
        let codex = claude.with_file_name("codex");
        std::fs::write(
            &codex,
            format!(
                "#!/bin/sh\ncase \" $* \" in *\" app-server \"*) echo launched >> '{}'; exec sleep 30;; esac\n\
                 [ \"$1\" = --version ] && echo 'codex-cli 9.9.9'\nexit 0\n",
                root.join("launches").display()
            ),
        )
        .unwrap();
        std::fs::set_permissions(&codex, std::os::unix::fs::PermissionsExt::from_mode(0o755))
            .unwrap();
        let mut config = protocol::config::Config::default();
        for (agent, bin) in [("claude", &claude), ("codex", &codex)] {
            config
                .agent_bins
                .insert(agent.into(), bin.to_string_lossy().into_owned());
        }
        config.claude_bin = Some(claude.to_string_lossy().into_owned());
        config.codex_bin = Some(codex.to_string_lossy().into_owned());
        config.agent_host_bin = Some(host.to_string_lossy().into_owned());
        let (daemon, _) = live_server(config).await;
        assert!(daemon
            .daemon
            .relaunch_from
            .set((root.to_path_buf(), Ok(root.join("codeconnect"))))
            .is_ok());
        if let Some(uid) = serves {
            assert!(daemon
                .daemon
                .sandbox
                .set(crate::sandbox::Sandbox {
                    session_uid: uid.to_string(),
                    secret: daemon.token.to_string()
                })
                .is_ok());
        }
        daemon
    }

    /// Home for the mode tests ([`mode_daemon`]), a device said hello.
    async fn mode_home(
        root: &std::path::Path,
        host: &std::path::Path,
    ) -> (LiveServer, tokio_tungstenite::WebSocketStream<TcpStream>) {
        let home = mode_daemon(root, host, None).await;
        let (device, _) = home
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        (home, device)
    }

    /// A sandbox's daemon serving the session `uid`: each move out makes a new one.
    async fn sandbox_for(uid: &str) -> LiveServer {
        let (sandbox, _) = live_server(protocol::config::Config::default()).await;
        assert!(sandbox
            .daemon
            .sandbox
            .set(crate::sandbox::Sandbox {
                session_uid: uid.to_string(),
                secret: sandbox.token.to_string()
            })
            .is_ok());
        sandbox
    }

    /// The device runs the claimed move `move_id` with `sandbox`, out or home, interrupting as End does when asked,
    /// until it is over.
    async fn run_to_end(
        device: &mut tokio_tungstenite::WebSocketStream<TcpStream>,
        sandbox: &LiveServer,
        move_id: &str,
        interrupt: bool,
    ) {
        let mut run = serde_json::json!({"type": "run_move", "move_id": move_id,
            "address": format!("http://{}", sandbox.addr), "secret": sandbox.token.as_str()});
        if interrupt {
            run["interrupt"] = true.into();
        }
        device.send(ask_frame(run)).await.unwrap();
        move_state_at(device, move_id, &["moved", "home"]).await;
    }

    /// The device moves the session `uid` under `move_id`, out to `sandbox` or home from it ([`run_to_end`]); the id
    /// names the session too, as a device's move ids are its own, so no move of another test is carried on.
    async fn move_by(
        device: &mut tokio_tungstenite::WebSocketStream<TcpStream>,
        sandbox: &LiveServer,
        uid: &str,
        move_id: &str,
        out: bool,
        interrupt: bool,
    ) {
        let move_id = &format!("{move_id}-{uid}");
        device
            .send(ask_frame(
                serde_json::json!({"type": "claim_move", "move_id": move_id,
                "direction": if out { "out" } else { "home" }, "session_id": uid, "place": "E2B"}),
            ))
            .await
            .unwrap();
        move_state_at(device, move_id, &["claimed"]).await;
        run_to_end(device, sandbox, move_id, interrupt).await;
    }

    /// The device's word that the sandbox `sandbox` of the session `uid` needs its agent's sign-in, and home's answer.
    async fn signs_in(
        device: &mut tokio_tungstenite::WebSocketStream<TcpStream>,
        sandbox: &LiveServer,
        uid: &str,
    ) -> serde_json::Value {
        let move_id = protocol::uid::new().unwrap();
        device
            .send(ask_frame(
                serde_json::json!({"type": "sign_in_sandbox", "move_id": move_id,
                "session_uid": uid, "address": format!("http://{}", sandbox.addr), "headers": {}, "secret": sandbox.token.as_str()}),
            ))
            .await
            .unwrap();
        loop {
            let frame = next_json_within(device, Duration::from_secs(20))
                .await
                .expect("home answers");
            assert_ne!(frame["type"], "error", "{frame}");
            if frame["type"] == "move_state" && frame["move_id"] == move_id {
                return frame;
            }
        }
    }

    /// Where the sign-in in `sandbox` stands, as a device that connects now is told.
    fn stands(sandbox: &LiveServer) -> serde_json::Value {
        let seen = crate::sandbox_signin::subscribe(&sandbox.daemon);
        let state = serde_json::to_value(&*seen.borrow()).unwrap();
        state
    }

    /// **Home asks a sandbox just made until its service answers.** Its port opens a moment after home first asks.
    /// Must-fail: asked once, as a sandbox that runs is.
    #[tokio::test]
    async fn a_new_sandbox_is_asked_until_its_service_answers() {
        let _env = crate::ProcessEnvRead::take();
        let uid = protocol::uid::new().unwrap();
        let sandbox = sandbox_for(&uid).await;
        let port = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = port.local_addr().unwrap();
        drop(port);
        let target = crate::sandbox_link::Target {
            address: format!("http://{address}"),
            secret: sandbox.token.as_str().into(),
            session_uid: uid,
            ..Default::default()
        };
        assert!(crate::sandbox_link::Link::open(&target).await.is_err());
        let served = sandbox.addr;
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(600)).await;
            let port = TcpListener::bind(address).await.unwrap();
            let (mut home, _) = port.accept().await.unwrap();
            let mut service = TcpStream::connect(served).await.unwrap();
            let _ = tokio::io::copy_bidirectional(&mut home, &mut service).await;
        });
        let link = crate::sandbox_link::Link::open_new(&target).await.unwrap();
        assert_eq!(link.minor, protocol::PROTOCOL_MINOR);
    }

    /// **Codex in a sandbox runs on its session's account at home, which alone can renew it.** The sandbox gets the
    /// login as the session goes there, never what renews it; a day later it says its login is due, and home gives it a
    /// newer one, or, while home cannot renew it, leaves it due; once Codex was refused with one, home renews it however
    /// new it is. Must-fail: a login passed on whole; the same login again called a new one, which has two devices ask in
    /// turn without end.
    #[tokio::test]
    async fn codex_in_a_sandbox_runs_on_the_login_its_home_renews() {
        if crate::ran_alone(
            "ws_server::tests::codex_in_a_sandbox_runs_on_the_login_its_home_renews",
        ) {
            return;
        }
        use protocol::agent::AgentKind;
        let _env = crate::ProcessEnvRead::take();
        let root = tempfile::tempdir().unwrap();
        let codex = root.path().join("codex");
        std::fs::write(
            &codex,
            r#"#!/bin/sh
[ "$1" = --version ] && echo 'codex-cli 9.9.9'
[ "$1" = app-server ] || exit 0
while IFS= read -r line; do case "$line" in
  *'"id":1,'*) echo '{"id":1,"result":{"userAgent":"stand-in"}}';;
  *'"refreshToken":true'*)
    if [ -e "$(dirname "$0")/offline" ]; then echo '{"id":2,"error":{"code":-32000,"message":"offline"}}'; continue; fi
    echo renewed >> "$(dirname "$0")/renewals"
    n=$(grep -c . "$(dirname "$0")/renewals")
    printf '{"auth_mode":"chatgpt","last_refresh":"%s","tokens":{"id_token":"id-%s","access_token":"access-%s","refresh_token":"refresh-%s","account_id":"fixture-account"}}'       "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$n" "$n" "$n" > "$CODEX_HOME/auth.json"
    echo '{"id":2,"result":{"account":{"email":"one@example.test","planType":"plus","type":"chatgpt"}}}';;
esac; done
"#,
        )
        .unwrap();
        std::fs::set_permissions(&codex, std::os::unix::fs::PermissionsExt::from_mode(0o755))
            .unwrap();
        let renewals = || {
            std::fs::read_to_string(root.path().join("renewals"))
                .unwrap_or_default()
                .lines()
                .count()
        };
        let config = protocol::config::Config {
            codex_bin: Some(codex.to_string_lossy().into_owned()),
            ..Default::default()
        };
        let (home, _) = live_server(config).await;
        let folder = moving_folder(root.path());
        let uid = ended_codex_session(&home.store, &folder);
        let kept = crate::agent_record::agent_home(
            &AgentKind::Codex,
            None,
            &crate::start_session::phone_environment(),
        )
        .unwrap()
        .join("auth.json");
        let given = || {
            assert_eq!(protocol::fsperm::mode_of(&kept).unwrap(), 0o600);
            let login = protocol::fsperm::private_json(&kept).unwrap();
            assert_eq!(
                login["tokens"]["refresh_token"], "",
                "what renews it stays home"
            );
            assert_eq!(login["tokens"]["account_id"], "fixture-account");
            login["tokens"]["access_token"].as_str().unwrap().to_owned()
        };
        let sandbox = sandbox_for(&uid).await;
        let (mut device, _) = home
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;

        move_by(&mut device, &sandbox, &uid, "m-out", true, false).await;
        assert_eq!((given().as_str(), renewals()), ("fixture-access", 0));
        assert_eq!(stands(&sandbox)["step"], "signed_in");

        // A day later: both copies are as old.
        let own =
            crate::sandbox_signin::signed_in(&home.store, &AgentKind::Codex).join("auth.json");
        for path in [&own, &kept] {
            let mut login = protocol::fsperm::private_json(path).unwrap();
            login["last_refresh"] = "2026-01-01T00:00:00Z".into();
            std::fs::write(path, login.to_string()).unwrap();
        }
        assert_eq!(
            stands(&sandbox),
            serde_json::json!({"agent": "codex", "step": "signed_in", "due": true}),
            "an app before minor 102 reads it too"
        );
        let offline = root.path().join("offline");
        std::fs::write(&offline, "").unwrap();
        let told = sandbox.daemon.sign_in.subscribe();
        let answered = signs_in(&mut device, &sandbox, &uid).await;
        assert_eq!(answered["stage"], "active", "{answered}");
        assert_eq!((given().as_str(), renewals()), ("fixture-access", 0));
        assert!(
            !told.has_changed().unwrap(),
            "no device is told to ask again"
        );
        std::fs::remove_file(&offline).unwrap();
        let answered = signs_in(&mut device, &sandbox, &uid).await;
        assert_eq!(answered["stage"], "active", "{answered}");
        assert_eq!((given().as_str(), renewals()), ("access-1", 1));
        assert!(told.has_changed().unwrap());
        assert_eq!(stands(&sandbox)["step"], "signed_in");

        // Refused with a login renewed just now: home renews it again.
        crate::sandbox_signin::refused(&sandbox.daemon, AgentKind::Codex, "401".into()).await;
        assert_eq!(stands(&sandbox)["step"], "expired");
        std::fs::write(&offline, "").unwrap();
        let answered = signs_in(&mut device, &sandbox, &uid).await;
        let why = answered["reason"].as_str().unwrap();
        assert!(why.contains("sign-in could not be renewed on"), "{why}");
        std::fs::remove_file(&offline).unwrap();
        let answered = signs_in(&mut device, &sandbox, &uid).await;
        assert_eq!(answered["stage"], "active", "{answered}");
        assert_eq!((given().as_str(), renewals()), ("access-2", 2));
        assert_eq!(stands(&sandbox)["step"], "signed_in");
    }

    /// **Claude Code goes to a sandbox only on an account the person allowed there.** One not allowed yet is named in
    /// the refusal, before anything is made; an allowed one gives the sandbox its token, and once Claude Code is refused
    /// with that token, the account has to be allowed again. A sandbox that cannot write the token costs nothing.
    /// Must-fail: a refusal that keeps the token; a full disk that discards it.
    #[tokio::test]
    async fn claude_goes_to_a_sandbox_only_on_an_account_allowed_there() {
        if crate::ran_alone(
            "ws_server::tests::claude_goes_to_a_sandbox_only_on_an_account_allowed_there",
        ) {
            return;
        }
        use protocol::agent::AgentKind;
        let _env = crate::ProcessEnvRead::take();
        let root = tempfile::tempdir().unwrap();
        let (home, _) = live_server(Default::default()).await;
        let folder = moving_folder(root.path());
        let (mut device, _) = home
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        let account = home.store.add_account("claude", "Work").unwrap();
        home.store.activate_account("claude", &account.id).unwrap();
        let start = |move_id: &str| {
            ask_frame(
                serde_json::json!({"type": "claim_move", "move_id": move_id, "direction": "out",
                "place": "E2B", "start": {"cwd": folder, "agent": "claude", "prompt": "first"}}),
            )
        };
        let refused = protocol::uid::new().unwrap();
        device.send(start(&refused)).await.unwrap();
        let answered = move_state_at(&mut device, &refused, &["failed"]).await;
        assert_eq!(answered["allow_account"], account.id.as_str(), "{answered}");
        assert_eq!(
            home.store.list_sessions().unwrap().len(),
            0,
            "nothing is recorded"
        );

        crate::accounts::sandboxes::keep(&account.id, "sk-ant-oat01-allowed").unwrap();
        let begun = protocol::uid::new().unwrap();
        device.send(start(&begun)).await.unwrap();
        let answered = move_state_at(&mut device, &begun, &["claimed"]).await;
        let uid = answered["session_uid"].as_str().unwrap().to_owned();
        let on = home.store.run_account(&uid).unwrap().unwrap();
        assert_eq!(on.id, account.id, "it runs on that account");
        let sandbox = sandbox_for(&uid).await;
        run_to_end(&mut device, &sandbox, &begun, false).await;
        let environment = crate::start_session::phone_environment();
        let token = environment.get(std::ffi::OsStr::new("CLAUDE_CODE_OAUTH_TOKEN"));
        assert_eq!(token.unwrap(), "sk-ant-oat01-allowed");

        // A folder in the token's place stands for a disk that takes no file.
        let there = protocol::root_dir().join("claude-token");
        std::fs::remove_file(&there).unwrap();
        std::fs::create_dir(&there).unwrap();
        let answered = signs_in(&mut device, &sandbox, &uid).await;
        assert_eq!(answered["stage"], "failed", "{answered}");
        let why = answered["reason"].as_str().unwrap();
        assert!(
            why.starts_with("The sandbox could not keep the sign-in: "),
            "{why}"
        );
        assert!(answered["allow_account"].is_null(), "{answered}");
        assert!(crate::accounts::sandboxes::token(&account.id).is_some());
        std::fs::remove_dir(&there).unwrap();
        let answered = signs_in(&mut device, &sandbox, &uid).await;
        assert_eq!(answered["stage"], "active", "{answered}");

        crate::sandbox_signin::refused(&sandbox.daemon, AgentKind::Claude, "401".into()).await;
        assert_eq!(stands(&sandbox)["step"], "expired");
        let answered = signs_in(&mut device, &sandbox, &uid).await;
        assert_eq!(answered["allow_account"], account.id.as_str(), "{answered}");
        assert!(crate::accounts::sandboxes::token(&account.id).is_none());
        crate::accounts::sandboxes::keep(&account.id, "sk-ant-oat01-again").unwrap();
        let answered = signs_in(&mut device, &sandbox, &uid).await;
        assert_eq!(answered["stage"], "active", "{answered}");
        assert_eq!(stands(&sandbox)["step"], "signed_in");
    }

    /// **A session that begins in a sandbox runs on an account that offers its model**, as any start does when an agent's
    /// usage is spread over its accounts. Must-fail: the account chosen without the model.
    #[tokio::test]
    async fn a_sandbox_start_takes_an_account_that_offers_its_model() {
        if crate::ran_alone(
            "ws_server::tests::a_sandbox_start_takes_an_account_that_offers_its_model",
        ) {
            return;
        }
        use protocol::agent::AgentKind;
        let _env = crate::ProcessEnvRead::take();
        let root = tempfile::tempdir().unwrap();
        let codex = root.path().join("codex");
        std::fs::write(
            &codex,
            r#"#!/bin/sh
[ "$1" = --version ] && echo 'codex-cli 9.9.9'
[ "$1" = app-server ] || exit 0
extra=; [ -e "$CODEX_HOME/extra" ] && extra=',{"model":"extra","displayName":"Extra"}'
while IFS= read -r line; do case "$line" in
  *'"id":1,'*) echo '{"id":1,"result":{"userAgent":"stand-in"}}';;
  *model/list*) echo '{"id":2,"result":{"data":[{"model":"basic","displayName":"Basic","isDefault":true}'"$extra"']}}';;
  *account/read*) echo '{"id":2,"result":{"account":{"type":"chatgpt"}}}';;
  *rateLimits/read*) echo '{"id":3,"result":{"rateLimits":{}}}';;
esac; done
"#,
        )
        .unwrap();
        std::fs::set_permissions(&codex, std::os::unix::fs::PermissionsExt::from_mode(0o755))
            .unwrap();
        let (home, _) = live_server(protocol::config::Config {
            codex_bin: Some(codex.to_string_lossy().into_owned()),
            ..Default::default()
        })
        .await;
        let extra = home.store.add_account("codex", "Extra").unwrap();
        let basic = home.store.add_account("codex", "Basic").unwrap();
        for account in [&extra, &basic] {
            home.store.select_account("codex", &account.id).unwrap();
            let folder = crate::sandbox_signin::signed_in(&home.store, &AgentKind::Codex);
            if account.id == extra.id {
                std::fs::write(folder.join("extra"), "").unwrap();
            }
        }
        home.store
            .update_placement(
                &AgentKind::Codex,
                Some(&basic.id),
                None,
                Some(0),
                Some(true),
            )
            .unwrap();
        let folder = moving_folder(root.path());
        let (mut device, _) = home
            .hello(protocol::PROTOCOL_VERSION, Some("device-token-for-tests"))
            .await;
        for (model, account) in [("basic", &basic), ("extra", &extra)] {
            let start = serde_json::json!({"type": "claim_move", "move_id": model, "direction": "out",
                "place": "E2B", "start": {"cwd": folder, "agent": "codex", "model": model}});
            device.send(ask_frame(start)).await.unwrap();
            let claimed = move_state_at(&mut device, model, &["claimed"]).await;
            let on = home
                .store
                .run_account(claimed["session_uid"].as_str().unwrap())
                .unwrap()
                .unwrap();
            assert_eq!(on.label, account.label, "{model}");
        }
    }

    /// A turn of the Claude run `uid` in `store`, its claude's init reporting `mode`, as claude's init is filed.
    fn claude_ran(store: &crate::store::Store, uid: &str, mode: &str) {
        use protocol::event::{EventKind, PendingEvent, SessionKey, Source};
        let key = SessionKey::new(uid, uid);
        for (kind, payload) in [
            (
                EventKind::SessionStart,
                serde_json::json!({"model": "claude-sonnet-5-5", "permissionMode": mode}),
            ),
            (EventKind::TurnComplete, serde_json::json!({})),
        ] {
            store
                .append_event(&PendingEvent::new(&key, kind, payload, Source::Sdk))
                .unwrap();
        }
    }

    /// The Codex run `uid` in `store` names its settings, `approval` and `sandbox`, as its adapter files Codex's.
    fn codex_ran(store: &crate::store::Store, uid: &str, approval: &str, sandbox: &str) {
        codex_ran_in(store, uid, approval, sandbox, "default");
    }

    /// [`codex_ran`], in the collaboration mode `collaboration`.
    fn codex_ran_in(
        store: &crate::store::Store,
        uid: &str,
        approval: &str,
        sandbox: &str,
        collaboration: &str,
    ) {
        store
            .append_event(&protocol::event::PendingEvent::new(
                &protocol::event::SessionKey::new(uid, uid),
                protocol::event::EventKind::Other(protocol::facts::CODEX_SETTINGS.into()),
                serde_json::json!({"model": "gpt-5.5", "effort": "medium", "approval_policy": approval,
                    "sandbox": sandbox, "collaboration_mode": collaboration, "model_provider": "openai"}),
                protocol::event::Source::Codex,
            ))
            .unwrap();
    }

    /// The Codex run `uid`'s stay in the sandbox whose store is `store`: its app-server names never and full access,
    /// and ends ([`codex_stay_ends`]).
    fn codex_stay(store: &crate::store::Store, uid: &str) {
        codex_ran(store, uid, "never", "dangerFullAccess");
        codex_stay_ends(store, uid);
    }

    /// The Codex run `uid`'s app-server, in the store `store`, recorded as a run's is (in an earlier boot, so nothing
    /// waits for it), ends without ccd stopping it.
    fn codex_stay_ends(store: &crate::store::Store, uid: &str) {
        let host = protocol::proc_identity::ProcessIdentity {
            pid: 999_999,
            birth: protocol::proc_identity::BirthIdentity {
                start_sec: 1,
                start_usec: 0,
            },
        };
        let boot = protocol::proc_identity::BootIdentity {
            boot_sec: 1,
            boot_usec: 0,
        };
        store.record_host(uid, &host, Some(boot)).unwrap();
        store
            .append_event(&protocol::event::PendingEvent::new(
                &protocol::event::SessionKey::new(uid, uid),
                protocol::event::EventKind::SessionEnd,
                serde_json::json!({"exit_code": null, "reason": crate::claude_host::PROCESS_ENDED}),
                protocol::event::Source::Daemon,
            ))
            .unwrap();
    }

    /// The Codex sandbox type a resume's `sandbox` names, as Codex's answer names it.
    fn sandbox_type(named: &serde_json::Value) -> &'static str {
        match named.as_str() {
            Some("read-only") => "readOnly",
            Some("danger-full-access") => "dangerFullAccess",
            _ => "workspaceWrite",
        }
    }

    /// Codex's answer to a `thread/resume` asking `params`: a captured answer (Codex 0.164.0, two finished turns) for the
    /// thread asked, resumed as it was asked.
    fn resumed_as_asked(params: &serde_json::Value) -> serde_json::Value {
        let capture: serde_json::Value = serde_json::from_str(include_str!(
            "../../../fixtures/codex/resume-follow-up-turn-0.164.0.json"
        ))
        .unwrap();
        let mut answer = capture["answerAfter"]["result"].clone();
        answer["thread"]["id"] = params["threadId"].clone();
        answer["thread"]["sessionId"] = params["threadId"].clone();
        answer["model"] = params["model"].as_str().unwrap_or("gpt-5.5").into();
        if !params["modelProvider"].is_null() {
            answer["modelProvider"] = params["modelProvider"].clone();
        }
        answer["approvalPolicy"] = params["approvalPolicy"].clone();
        answer["sandbox"] = serde_json::json!({"type": sandbox_type(&params["sandbox"])});
        answer["collaborationMode"] = serde_json::json!({"mode": "default"});
        answer
    }

    /// What a message to the Codex run `uid` on `daemon` (made by [`mode_daemon`] in `root`) sends the codex it
    /// relaunches: this plays its app-server on the run's socket and answers each request, a `thread/resume` with
    /// `resume` of its params (`None`: refused, as Codex refuses a thread with no rollout), until ccd asks nothing for a
    /// while. The requests by method, with their params, and the message's result.
    async fn codex_relaunched(
        daemon: &LiveServer,
        root: &std::path::Path,
        uid: &str,
        resume: impl Fn(&serde_json::Value) -> Option<serde_json::Value>,
    ) -> (
        Vec<(String, serde_json::Value)>,
        protocol::ws::ComposeResult,
    ) {
        daemon.store.fixture_account("codex");
        let folder = runs_folder(daemon, uid);
        std::fs::create_dir_all(&folder).unwrap();
        std::fs::write(folder.join("host.log"), "").unwrap();
        let said = {
            let (daemon, uid) = (Arc::clone(&daemon.daemon), uid.to_string());
            tokio::spawn(async move {
                let hash = protocol::hash::compose_hash(&uid, "go on");
                daemon
                    .compose(&uid, "r-codex", "go on".into(), &hash, 0, &[])
                    .await
            })
        };
        let launches = root.join("launches");
        let waited = tokio::time::Instant::now() + Duration::from_secs(20);
        while !launches.exists() {
            if said.is_finished() || tokio::time::Instant::now() >= waited {
                panic!("codex was not launched: {:?}", said.await);
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        let socket = runs_folder(daemon, uid).join("as.sock");
        let _ = std::fs::remove_file(&socket);
        let listener = tokio::net::UnixListener::bind(&socket).unwrap();
        let (stream, _) = tokio::time::timeout(Duration::from_secs(20), listener.accept())
            .await
            .expect("ccd connected to the app-server")
            .unwrap();
        let mut ws = tokio_tungstenite::accept_async(stream).await.unwrap();
        let mut asked = Vec::new();
        while let Ok(Some(Ok(frame))) =
            tokio::time::timeout(Duration::from_secs(3), ws.next()).await
        {
            let Message::Text(text) = frame else { continue };
            let request: serde_json::Value = serde_json::from_str(&text).unwrap();
            let (Some(method), Some(id)) = (request["method"].as_str(), request.get("id")) else {
                continue;
            };
            let params = request["params"].clone();
            let reply = match method {
                "initialize" => serde_json::json!({"id": id, "result": {"userAgent": "stand-in"}}),
                "model/list" => serde_json::json!({"id": id, "result": {"data": [
                    {"model": "gpt-5.5", "displayName": "GPT-5.5"}]}}),
                "thread/resume" => match resume(&params) {
                    Some(result) => serde_json::json!({"id": id, "result": result}),
                    None => serde_json::json!({"id": id, "error": {"code": -32600,
                        "message": format!("no rollout found for thread id {}", params["threadId"])}}),
                },
                "thread/start" => serde_json::json!({"id": id, "result": {
                    "thread": {"id": "thr-started"}, "model": "gpt-5.5"}}),
                "skills/list" => serde_json::json!({"id": id, "result": {"data": []}}),
                _ => serde_json::json!({"id": id, "result": {}}),
            };
            asked.push((method.to_string(), params));
            ws.send(Message::Text(reply.to_string())).await.unwrap();
        }
        let result = tokio::time::timeout(Duration::from_secs(30), said)
            .await
            .expect("the message was answered")
            .unwrap();
        if let Ok(Some(watched)) = daemon.store.watched_host(uid) {
            // SAFETY: kill(2) on the stand-in this test's daemon launched.
            unsafe { libc::kill(watched.host.pid, libc::SIGKILL) };
        }
        (asked, result)
    }

    /// The folder the run `uid`'s launches on `daemon` use, under the root it relaunches runs in (in production the
    /// state folder, where a move makes the run's folder; a test's root is short, for the socket a launch listens on).
    fn runs_folder(daemon: &LiveServer, uid: &str) -> std::path::PathBuf {
        let (root, _) = daemon.daemon.relaunch_from.get().unwrap();
        crate::claude_host::run_dir(root, uid)
    }

    /// The approval policy and sandbox, and the collaboration mode set after it, that a relaunch's requests name: the
    /// `thread/start` that replaced a thread with no rollout, else the `thread/resume`.
    fn codex_launched_in(asked: &[(String, serde_json::Value)]) -> (String, String, String) {
        let launch = asked
            .iter()
            .rev()
            .find(|(method, _)| method == "thread/start")
            .or_else(|| asked.iter().find(|(method, _)| method == "thread/resume"))
            .map(|(_, params)| params)
            .expect("codex was asked to resume the thread");
        let plan = asked.iter().any(|(method, params)| {
            method == "thread/settings/update" && params["collaborationMode"]["mode"] == "plan"
        });
        let text = |key: &str| launch[key].as_str().unwrap_or("none").to_string();
        (
            text("approvalPolicy"),
            text("sandbox"),
            if plan { "plan" } else { "default" }.to_string(),
        )
    }

    /// The mode a message to the Claude run `uid` relaunches it in at home, on home's Claude account: the start home
    /// records for it, read once the send is answered.
    async fn relaunched_mode(
        home: &LiveServer,
        device: &mut tokio_tungstenite::WebSocketStream<TcpStream>,
        uid: &str,
    ) -> Option<String> {
        home.store.fixture_account("claude");
        device
            .send(ask_frame(
                serde_json::json!({"type": "send_text", "session_id": uid,
                "text": "go on", "submit": true, "request_id": "r-go-on",
                "payload_hash": protocol::hash::send_text_hash(uid, "go on", true)}),
            ))
            .await
            .unwrap();
        let answer = loop {
            let frame = next_json_within(device, Duration::from_secs(60))
                .await
                .expect("the send is answered");
            if frame["type"] == "send_text_result" {
                break frame;
            }
        };
        let start = home.store.claude_relaunch(uid).unwrap().unwrap().start;
        match serde_json::from_str::<protocol::host::ToHost>(&start) {
            Ok(protocol::host::ToHost::Start { uuid, options, .. }) => {
                assert_ne!(uuid, format!("r-{uid}"), "nothing relaunched: {answer}");
                options.permission_mode
            }
            other => panic!("not a start: {start}: {other:?}"),
        }
    }

    /// **A Claude session back from a sandbox goes on at home in home's mode, never in the sandbox's (L15).** Its run
    /// in the sandbox reports Bypass; back home, the start a message relaunches it with names the mode home filed for it
    /// before it left, else Ask before edits: after End when home had filed none, after it began in the sandbox and
    /// came home, and after a second stay with nothing filed at home between the two. Must-fail: home's place
    /// deciding nothing, or naming no mode, or keeping the sandbox's mode as home's.
    #[tokio::test]
    async fn a_claude_session_back_from_a_sandbox_goes_on_in_homes_mode() {
        let _env = crate::ProcessEnvRead::take();
        let cases = [
            ("end", None, 1, "default"),
            ("begun", None, 1, "default"),
            ("again", Some("acceptEdits"), 2, "acceptEdits"),
        ];
        let mut relaunched = Vec::new();
        for (case, filed, stays, _) in cases {
            let root = std::path::PathBuf::from(format!(
                "/tmp/ccm-{case}-{}",
                &protocol::uid::new().unwrap()[20..]
            ));
            let (home, mut device) = mode_home(&root, &root.join("no-host")).await;
            let folder = moving_folder(&root);
            crate::sandbox_signin::signed_in(&home.store, &protocol::agent::AgentKind::Claude);
            let uid = if case == "begun" {
                let begin = format!("m-begin-{}", root.display());
                let begin = begin.replace('/', "-");
                device
                    .send(ask_frame(serde_json::json!({"type": "claim_move", "move_id": begin,
                        "direction": "out", "start": {"cwd": folder, "agent": "claude"}, "place": "E2B"})))
                    .await
                    .unwrap();
                let claimed = move_state_at(&mut device, &begin, &["claimed"]).await;
                let uid = claimed["session_uid"].as_str().unwrap().to_string();
                let sandbox = sandbox_for(&uid).await;
                run_to_end(&mut device, &sandbox, &begin, false).await;
                ended_claude_run(&sandbox.store, &folder, &uid);
                claude_ran(&sandbox.store, &uid, "bypassPermissions");
                move_by(&mut device, &sandbox, &uid, "m-home", false, false).await;
                uid
            } else {
                let uid = ended_claude_session(&home.store, &folder);
                if let Some(mode) = filed {
                    claude_ran(&home.store, &uid, mode);
                }
                for stay in 0..stays {
                    let sandbox = sandbox_for(&uid).await;
                    move_by(
                        &mut device,
                        &sandbox,
                        &uid,
                        &format!("m-out-{stay}"),
                        true,
                        false,
                    )
                    .await;
                    claude_ran(&sandbox.store, &uid, "bypassPermissions");
                    let end = case == "end";
                    move_by(
                        &mut device,
                        &sandbox,
                        &uid,
                        &format!("m-home-{stay}"),
                        false,
                        end,
                    )
                    .await;
                }
                uid
            };
            let newest = home.store.session_facts(&uid).unwrap().permission_mode;
            assert_eq!(
                newest.map(|fact| fact.value).as_deref(),
                Some("bypassPermissions"),
                "{case}: the sandbox's report came home with its log"
            );
            relaunched.push((case, relaunched_mode(&home, &mut device, &uid).await));
            let _ = std::fs::remove_dir_all(&root);
        }
        let expected: Vec<_> = cases
            .iter()
            .map(|(case, _, _, mode)| (*case, Some(mode.to_string())))
            .collect();
        assert_eq!(
            relaunched, expected,
            "home relaunches the session in its own mode"
        );
    }

    /// **A Codex session back from a sandbox resumes at home with home's approval policy and sandbox (L15).** Its run in
    /// the sandbox names never and full access; back home, the resume a message relaunches codex with (its app-server
    /// played here) names the settings home filed before it left, else the preset Default: after End when home had
    /// filed none, and after a second stay with nothing filed at home between the two. Must-fail: home's place naming
    /// nothing, so the resume keeps the newest settings filed, the sandbox's, or keeping the sandbox's settings as
    /// home's.
    #[tokio::test]
    async fn a_codex_session_back_from_a_sandbox_resumes_in_homes_mode() {
        let _env = crate::ProcessEnvRead::take();
        let cases = [
            ("end", None, 1, ("on-request", "workspace-write")),
            ("again", Some("readOnly"), 2, ("on-request", "read-only")),
        ];
        let mut resumed = Vec::new();
        for (case, filed, stays, _) in cases {
            let root = std::path::PathBuf::from(format!(
                "/tmp/ccx-{case}-{}",
                &protocol::uid::new().unwrap()[20..]
            ));
            let (home, mut device) = mode_home(&root, &root.join("no-host")).await;
            let folder = moving_folder(&root);
            let uid = ended_codex_session(&home.store, &folder);
            if let Some(sandbox) = filed {
                codex_ran(&home.store, &uid, "on-request", sandbox);
            }
            for stay in 0..stays {
                let sandbox = sandbox_for(&uid).await;
                move_by(
                    &mut device,
                    &sandbox,
                    &uid,
                    &format!("m-out-{stay}"),
                    true,
                    false,
                )
                .await;
                codex_stay(&sandbox.store, &uid);
                let end = case == "end";
                move_by(
                    &mut device,
                    &sandbox,
                    &uid,
                    &format!("m-home-{stay}"),
                    false,
                    end,
                )
                .await;
            }
            let newest = home.store.newest_codex_settings(&uid).unwrap().unwrap();
            assert_eq!(
                (
                    newest["approval_policy"].as_str(),
                    newest["sandbox"].as_str()
                ),
                (Some("never"), Some("dangerFullAccess")),
                "{case}: the sandbox's settings came home with its log"
            );
            let (asked, _) =
                codex_relaunched(&home, &root, &uid, |params| Some(resumed_as_asked(params))).await;
            let (approval, sandbox, _) = codex_launched_in(&asked);
            resumed.push((case, Some(approval), Some(sandbox)));
            let _ = std::fs::remove_dir_all(&root);
        }
        let expected: Vec<_> = cases
            .iter()
            .map(|(case, _, _, (approval, sandbox))| {
                (*case, Some(approval.to_string()), Some(sandbox.to_string()))
            })
            .collect();
        assert_eq!(
            resumed, expected,
            "home resumes the session with its own settings"
        );
    }

    /// A host for a run's folder that starts and never answers: a launch reaches it and waits for it, the start the
    /// launch records kept.
    fn silent_host(root: &std::path::Path) -> std::path::PathBuf {
        let host = root.join("silent-host");
        std::fs::create_dir_all(root).unwrap();
        std::fs::write(
            &host,
            format!(
                "#!/bin/sh\necho $$ > \"$1/stub.pid\"\nprintf '{{\"protocol_version\":{},\"host_pid\":%s}}' \"$$\" > \
                 \"$1/host.json\"\nexec sleep 30\n",
                protocol::host::HOST_PROTOCOL_VERSION
            ),
        )
        .unwrap();
        std::fs::set_permissions(&host, std::os::unix::fs::PermissionsExt::from_mode(0o755))
            .unwrap();
        host
    }

    /// The mode a rewind of the Claude run `uid` on `daemon` launches its claude in, on its Claude account: the start the
    /// launch records, read once its host (a [`silent_host`]) has been reached and left waiting.
    async fn rewound_mode(daemon: &LiveServer, uid: &str) -> Option<String> {
        daemon.store.fixture_account("claude");
        let folder = runs_folder(daemon, uid);
        std::fs::create_dir_all(&folder).unwrap();
        std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(folder.join("host.log"))
            .unwrap();
        let rewound = crate::claude_host::relaunch_for_rewind(
            &daemon.daemon,
            uid,
            crate::claude_host::RewindLaunchSpec {
                start_uuid: "rewind:a-prompt".into(),
                resume: Some("5f0c1e2a-0000-4000-8000-000000000001".into()),
                resume_session_at: Some("a-prompt".into()),
                fork_session: true,
            },
            tokio::time::Instant::now() + Duration::from_secs(3),
        )
        .await;
        assert!(
            matches!(
                rewound,
                Err(crate::claude_host::RelaunchRewindError::Ambiguous { .. })
            ),
            "the launch reached the host: {rewound:?}"
        );
        let start = daemon.store.hosted_rewind_info(uid).unwrap().unwrap().start;
        if let Ok(pid) = std::fs::read_to_string(runs_folder(daemon, uid).join("stub.pid")) {
            // SAFETY: kill(2) on the pid the host this test started wrote.
            unsafe { libc::kill(pid.trim().parse().unwrap(), libc::SIGKILL) };
        }
        match serde_json::from_str::<protocol::host::ToHost>(&start) {
            Ok(protocol::host::ToHost::Start { uuid, options, .. }) => {
                assert_eq!(uuid, "rewind:a-prompt", "the rewind's own start");
                options.permission_mode
            }
            other => panic!("not a start: {start}: {other:?}"),
        }
    }

    /// **A rewind at home, back from a sandbox, starts in home's mode, never in the sandbox's (L15).** Back home, the
    /// sandbox's Bypass the newest mode filed, a rewind to a prompt of the stay launches its claude in the mode home
    /// filed before the session left, else Ask before edits. Must-fail: a rewind that takes the newest mode filed
    /// launches in Bypass.
    #[tokio::test]
    async fn a_rewind_at_home_after_a_sandbox_starts_in_homes_mode() {
        let _env = crate::ProcessEnvRead::take();
        let cases = [
            ("none filed", None, "default"),
            ("filed", Some("acceptEdits"), "acceptEdits"),
        ];
        let mut launched = Vec::new();
        for (case, filed, _) in cases {
            let root = std::path::PathBuf::from(format!(
                "/tmp/ccr-{}",
                &protocol::uid::new().unwrap()[20..]
            ));
            let host = silent_host(&root);
            let (home, mut device) = mode_home(&root, &host).await;
            let folder = moving_folder(&root);
            let uid = ended_claude_session(&home.store, &folder);
            if let Some(mode) = filed {
                claude_ran(&home.store, &uid, mode);
            }
            let sandbox = sandbox_for(&uid).await;
            move_by(&mut device, &sandbox, &uid, "m-out", true, false).await;
            claude_ran(&sandbox.store, &uid, "bypassPermissions");
            move_by(&mut device, &sandbox, &uid, "m-home", false, false).await;
            launched.push((case, rewound_mode(&home, &uid).await));
            let _ = std::fs::remove_dir_all(&root);
        }
        let expected: Vec<_> = cases
            .iter()
            .map(|(case, _, mode)| (*case, Some(mode.to_string())))
            .collect();
        assert_eq!(launched, expected, "a rewind at home starts in home's mode");
    }

    /// **A session lists the mode its next run starts in, from each move on (L16).** Until a run reports a mode where
    /// the session now is, it is listed in that place's mode, not in the mode filed before it came, right after the
    /// move and after the daemon reads its facts again: in a sandbox Bypass (Claude) or Full Access (Codex); back home,
    /// the mode home filed for it before it left. A mode a run reports where the session is then stands. Must-fail: a
    /// listing of the mode filed before the session came.
    #[tokio::test]
    async fn a_session_lists_the_mode_its_next_run_starts_in_from_each_move_on() {
        use protocol::event::{EventKind, PendingEvent, SessionKey, Source};
        let _env = crate::ProcessEnvRead::take();
        for agent in ["claude", "codex", "codex in plan"] {
            let root = std::path::PathBuf::from(format!(
                "/tmp/ccl-{}-{}",
                agent.replace(' ', "-"),
                &protocol::uid::new().unwrap()[20..]
            ));
            let (home, mut device) = mode_home(&root, &root.join("no-host")).await;
            let folder = moving_folder(&root);
            let (uid, at_home, there, reported, reported_home) = if agent == "claude" {
                let uid = ended_claude_session(&home.store, &folder);
                claude_ran(&home.store, &uid, "default");
                (uid, "default", "bypassPermissions", "plan", "acceptEdits")
            } else if agent == "codex" {
                let uid = ended_codex_session(&home.store, &folder);
                codex_ran(&home.store, &uid, "on-request", "workspaceWrite");
                (uid, "auto", "full-access", "read-only", "read-only")
            } else {
                let uid = ended_codex_session(&home.store, &folder);
                codex_ran_in(&home.store, &uid, "on-request", "workspaceWrite", "plan");
                (uid, "plan", "full-access", "read-only", "read-only")
            };
            let listed = |daemon: &Arc<Daemon>, uid: &str| {
                let (daemon, uid) = (Arc::clone(daemon), uid.to_string());
                async move {
                    let sessions = daemon.sessions().await.unwrap();
                    let session = sessions.iter().find(|s| s.session_uid == uid).unwrap();
                    session
                        .permission_mode
                        .as_ref()
                        .map(|fact| fact.value.clone())
                }
            };
            let reports = |store: &crate::store::Store, mode: &str| {
                if agent == "claude" {
                    store
                        .append_event(&PendingEvent::new(
                            &SessionKey::new(&uid, &uid),
                            EventKind::Other(protocol::facts::TRANSCRIPT_PERMISSION_MODE.into()),
                            serde_json::json!({"permissionMode": mode}),
                            Source::Sdk,
                        ))
                        .unwrap();
                } else {
                    let (approval, sandbox) = match mode {
                        "full-access" => ("never", "dangerFullAccess"),
                        _ => ("on-request", "readOnly"),
                    };
                    codex_ran(store, &uid, approval, sandbox);
                }
            };
            let sandbox = sandbox_for(&uid).await;
            move_by(&mut device, &sandbox, &uid, "m-out", true, false).await;
            let mut steps = vec![(
                "in the sandbox, right after the move",
                listed(&sandbox.daemon, &uid).await,
            )];
            sandbox.daemon.rebuild_session_facts(&uid).await;
            steps.push((
                "in the sandbox, its facts read again",
                listed(&sandbox.daemon, &uid).await,
            ));
            reports(&sandbox.store, reported);
            sandbox.daemon.rebuild_session_facts(&uid).await;
            steps.push((
                "the mode its run reports in the sandbox",
                listed(&sandbox.daemon, &uid).await,
            ));
            reports(&sandbox.store, there);
            move_by(&mut device, &sandbox, &uid, "m-home", false, false).await;
            steps.push((
                "at home, right after the return",
                listed(&home.daemon, &uid).await,
            ));
            home.daemon.rebuild_session_facts(&uid).await;
            steps.push((
                "at home, its facts read again",
                listed(&home.daemon, &uid).await,
            ));
            reports(&home.store, reported_home);
            home.daemon.rebuild_session_facts(&uid).await;
            steps.push((
                "the mode its run reports at home",
                listed(&home.daemon, &uid).await,
            ));
            let expected = [there, there, reported, at_home, at_home, reported_home];
            let expected: Vec<_> = steps
                .iter()
                .zip(expected)
                .map(|((step, _), mode)| (*step, Some(mode.to_string())))
                .collect();
            assert_eq!(steps, expected, "{agent}: the listed mode");
            let _ = std::fs::remove_dir_all(&root);
        }
    }

    /// The person's message in the run `uid`, filed in `store`, a prompt a rewind can go back to: its seq.
    fn prompted(store: &crate::store::Store, uid: &str) -> u64 {
        store
            .append_event(&protocol::event::PendingEvent::new(
                &protocol::event::SessionKey::new(uid, uid),
                protocol::event::EventKind::UserMessage,
                serde_json::json!({"text": "a prompt"}),
                protocol::event::Source::Daemon,
            ))
            .unwrap()
            .unwrap()
            .seq
    }

    /// A rewind of the run `uid` in `store` to its prompt at `prompt`, claimed and so under way: its cut, from the
    /// prompt to the log's end, is made only once the agent has been launched again ([`rewound_through`]).
    fn rewinding_to(store: &crate::store::Store, uid: &str, prompt: u64) -> String {
        let (op, now) = (format!("op-{uid}"), protocol::time::now_rfc3339());
        let cut = protocol::rewind::RewindCut::new(prompt, store.max_seq(uid).unwrap()).unwrap();
        let claim = store
            .begin_rewind_op(&op, uid, "r-rewind", prompt, cut, 0, &now)
            .unwrap();
        assert!(
            matches!(claim, crate::store_rewind::RewindOpClaim::Claimed(_)),
            "{claim:?}"
        );
        op
    }

    /// [`rewinding_to`], the rewind then made: its cut is in the log.
    fn rewound_through(store: &crate::store::Store, uid: &str, prompt: u64) {
        let op = rewinding_to(store, uid, prompt);
        store
            .commit_rewind_op_with_cut(&op, &protocol::time::now_rfc3339())
            .unwrap();
    }

    /// Home's record of the session `uid` says it cannot be read: its place's epoch is no number.
    fn place_unreadable(store: &crate::store::Store, uid: &str) {
        store
            .write()
            .execute(
                "UPDATE session_place SET epoch = 'unreadable' WHERE session_uid = ?1",
                [uid],
            )
            .unwrap();
        assert!(store.place(uid).is_err(), "the premise");
    }

    /// Home's record of the session `uid` holds `kept` as the mode it goes back to, as 0.19.71 kept it: none when home
    /// had filed none, else the newest mode filed, the sandbox's from a first stay at a second move out.
    fn kept_by_0_19_71(store: &crate::store::Store, uid: &str, kept: Option<&str>) {
        store
            .write()
            .execute(
                "UPDATE session_place SET home_mode = ?2 WHERE session_uid = ?1",
                rusqlite::params![uid, kept],
            )
            .unwrap();
    }

    /// **A Claude run at home starts only in a mode home chose (L15 class).** Back from a sandbox whose run reported
    /// Bypass, its claude starts in Ask before edits: when home's record of its place cannot be read; and when 0.19.71
    /// kept the sandbox's Bypass as home's at a second move out. Must-fail: a lookup that fails open to the newest mode
    /// filed, or a kept mode trusted that this build did not keep.
    #[tokio::test]
    async fn a_claude_run_at_home_starts_only_in_a_mode_home_chose() {
        let _env = crate::ProcessEnvRead::take();
        let cases = ["lookup fails", "kept by 0.19.71"];
        let mut launched = Vec::new();
        for case in cases {
            let root = std::path::PathBuf::from(format!(
                "/tmp/ccq-{}",
                &protocol::uid::new().unwrap()[20..]
            ));
            let (home, mut device) = mode_home(&root, &root.join("no-host")).await;
            let folder = moving_folder(&root);
            let uid = ended_claude_session(&home.store, &folder);
            let stays = if case == "kept by 0.19.71" { 2 } else { 1 };
            for stay in 0..stays {
                let sandbox = sandbox_for(&uid).await;
                let (out, back) = (format!("m-out-{stay}"), format!("m-home-{stay}"));
                move_by(&mut device, &sandbox, &uid, &out, true, false).await;
                if stay == 1 {
                    kept_by_0_19_71(&home.store, &uid, Some(r#"{"mode":"bypassPermissions"}"#));
                }
                claude_ran(&sandbox.store, &uid, "bypassPermissions");
                move_by(&mut device, &sandbox, &uid, &back, false, false).await;
            }
            let mode = match case {
                "lookup fails" => {
                    place_unreadable(&home.store, &uid);
                    relaunched_mode(&home, &mut device, &uid).await
                }
                _ => relaunched_mode(&home, &mut device, &uid).await,
            };
            launched.push((case, mode));
            let _ = std::fs::remove_dir_all(&root);
        }
        let expected: Vec<_> = cases
            .iter()
            .map(|case| (*case, Some("default".to_string())))
            .collect();
        assert_eq!(
            launched, expected,
            "a Claude run at home starts in a mode home chose"
        );
    }

    /// **A Codex run at home resumes only in a mode home chose (L15 class).** Back from a sandbox whose run named
    /// never and full access, home's relaunch of codex (its app-server played here) resumes the thread with home's
    /// approval policy, sandbox and collaboration mode, else the preset Default: after a rewind at home takes away
    /// home's own settings; when the thread has no rollout and a new one is started; when home's record of its place
    /// cannot be read; when 0.19.71 kept the sandbox's settings as home's; with home's Plan kept; and on an account
    /// switch, whose resume is checked against the settings asked. Must-fail: the newest settings a rewind left taken as
    /// home's, a new thread started from the sandbox's settings, a lookup that fails open, a kept mode trusted that this
    /// build did not keep, Plan left out of home's mode, or a switch checked against the sandbox's settings.
    #[tokio::test]
    async fn a_codex_run_at_home_resumes_only_in_a_mode_home_chose() {
        let _env = crate::ProcessEnvRead::take();
        let asked_for = "on-request/workspace-write/default";
        let cases = [
            ("rewound", asked_for),
            ("no rollout", asked_for),
            ("lookup fails", asked_for),
            ("kept by 0.19.71", asked_for),
            ("plan kept", "on-request/workspace-write/plan"),
            ("account switch", asked_for),
        ];
        let mut resumed = Vec::new();
        for (case, _) in cases {
            let root = std::path::PathBuf::from(format!(
                "/tmp/ccc-{}",
                &protocol::uid::new().unwrap()[20..]
            ));
            let (home, mut device) = mode_home(&root, &root.join("no-host")).await;
            let folder = moving_folder(&root);
            let uid = ended_codex_session(&home.store, &folder);
            match case {
                "rewound" => codex_ran(&home.store, &uid, "on-request", "workspaceWrite"),
                "plan kept" => {
                    codex_ran_in(&home.store, &uid, "on-request", "workspaceWrite", "plan")
                }
                _ => {}
            }
            let stays = if case == "kept by 0.19.71" { 2 } else { 1 };
            for stay in 0..stays {
                let sandbox = sandbox_for(&uid).await;
                let (out, back) = (format!("m-out-{stay}"), format!("m-home-{stay}"));
                move_by(&mut device, &sandbox, &uid, &out, true, false).await;
                if stay == 1 {
                    kept_by_0_19_71(
                        &home.store,
                        &uid,
                        Some(r#"{"approval_policy":"never","sandbox":"dangerFullAccess"}"#),
                    );
                }
                codex_stay(&sandbox.store, &uid);
                move_by(&mut device, &sandbox, &uid, &back, false, false).await;
            }
            match case {
                "rewound" => {
                    let prompt = prompted(&home.store, &uid);
                    codex_ran(&home.store, &uid, "on-request", "workspaceWrite");
                    rewound_through(&home.store, &uid, prompt);
                }
                "lookup fails" => place_unreadable(&home.store, &uid),
                "account switch" => {
                    let account = home.store.fixture_account("codex");
                    home.store
                        .write()
                        .execute(
                            "INSERT INTO spread_destination(session_uid, account_id, slot_id, label, approved,
                                                            move_id)
                             VALUES (?1, ?2, ?3, 'Work', 1, 'm-switch')",
                            [&uid, &account.id, &account.slot_id],
                        )
                        .unwrap();
                }
                _ => {}
            }
            let refused = case == "no rollout";
            let (asked, result) = codex_relaunched(&home, &root, &uid, |params| {
                (!refused).then(|| resumed_as_asked(params))
            })
            .await;
            // A switch's relaunch is refused when its resume is not the one asked; the refusal says only that nothing
            // was sent, and its reason is in the daemon's log.
            let outcome = match (case, result) {
                ("account switch", protocol::ws::ComposeResult::Rejected { reason }) => {
                    format!("refused: {reason}")
                }
                _ => {
                    let (approval, sandbox, collaboration) = codex_launched_in(&asked);
                    format!("{approval}/{sandbox}/{collaboration}")
                }
            };
            resumed.push((case, outcome));
            let _ = std::fs::remove_dir_all(&root);
        }
        let expected: Vec<_> = cases
            .iter()
            .map(|(case, outcome)| (*case, outcome.to_string()))
            .collect();
        assert_eq!(
            resumed, expected,
            "a Codex run at home resumes in a mode home chose"
        );
    }

    /// **In a sandbox, a run starts again in the mode the person chose there, else in the one that asks nothing (L16
    /// class, note C7: "Switch it back like any session's").** The person switches a session in a sandbox to Ask before
    /// edits (Claude) or Read Only (Codex), and its agent then ends: the next run there starts in that mode, as the
    /// listing shows it. Must-fail: a sandbox's run that always starts in Bypass or Full Access.
    #[tokio::test]
    async fn a_sandbox_run_starts_again_in_the_mode_the_person_chose_there() {
        let _env = crate::ProcessEnvRead::take();
        let mut launched = Vec::new();
        for agent in ["claude", "codex"] {
            let root = std::path::PathBuf::from(format!(
                "/tmp/ccw-{agent}-{}",
                &protocol::uid::new().unwrap()[20..]
            ));
            let (home, mut device) = mode_home(&root, &root.join("no-host")).await;
            let folder = moving_folder(&root);
            let uid = if agent == "claude" {
                ended_claude_session(&home.store, &folder)
            } else {
                ended_codex_session(&home.store, &folder)
            };
            let there = root.join("sandbox");
            let sandbox = mode_daemon(&there, &root.join("no-host"), Some(&uid)).await;
            move_by(&mut device, &sandbox, &uid, "m-out", true, false).await;
            let mode = if agent == "claude" {
                claude_ran(&sandbox.store, &uid, "bypassPermissions");
                sandbox
                    .store
                    .append_event(&protocol::event::PendingEvent::new(
                        &protocol::event::SessionKey::new(&uid, &uid),
                        protocol::event::EventKind::Other(
                            protocol::facts::TRANSCRIPT_PERMISSION_MODE.into(),
                        ),
                        serde_json::json!({"permissionMode": "default"}),
                        protocol::event::Source::Sdk,
                    ))
                    .unwrap();
                let (mut on_sandbox, _) = sandbox
                    .hello_with_frame(hello_as(&sandbox.token, "CodeConnect"))
                    .await;
                relaunched_mode(&sandbox, &mut on_sandbox, &uid)
                    .await
                    .unwrap_or_else(|| "none".into())
            } else {
                codex_ran(&sandbox.store, &uid, "never", "dangerFullAccess");
                codex_ran(&sandbox.store, &uid, "on-request", "readOnly");
                codex_stay_ends(&sandbox.store, &uid);
                let (asked, _) = codex_relaunched(&sandbox, &there, &uid, |params| {
                    Some(resumed_as_asked(params))
                })
                .await;
                let (approval, sandbox_type, collaboration) = codex_launched_in(&asked);
                format!("{approval}/{sandbox_type}/{collaboration}")
            };
            launched.push((agent, mode));
            let _ = std::fs::remove_dir_all(&root);
        }
        assert_eq!(
            launched,
            [
                ("claude", "default".to_string()),
                ("codex", "on-request/read-only/default".to_string())
            ],
            "a sandbox's run starts again in the mode the person chose there"
        );
    }

    /// The person's switch of the Claude run `uid`'s mode to `mode`, as claude reports it, filed in `store`.
    fn claude_switched(store: &crate::store::Store, uid: &str, mode: &str) {
        store
            .append_event(&protocol::event::PendingEvent::new(
                &protocol::event::SessionKey::new(uid, uid),
                protocol::event::EventKind::Other(
                    protocol::facts::TRANSCRIPT_PERMISSION_MODE.into(),
                ),
                serde_json::json!({"permissionMode": mode}),
                protocol::event::Source::Sdk,
            ))
            .unwrap();
    }

    /// The run `uid` in `store` files, by its `agent`, the mode that asks nothing (`free`): Claude's run reports Bypass,
    /// Codex names never and full access; or else the mode that asks: the person's switch to Ask before edits, or
    /// Codex's Default.
    fn files_mode(store: &crate::store::Store, uid: &str, agent: &str, free: bool) {
        match (agent, free) {
            ("claude", true) => claude_ran(store, uid, "bypassPermissions"),
            ("claude", false) => claude_switched(store, uid, "default"),
            (_, true) => codex_ran(store, uid, "never", "dangerFullAccess"),
            (_, false) => codex_ran(store, uid, "on-request", "workspaceWrite"),
        }
    }

    /// The newest event of the run `uid` in `store`, a mode filed, made one no read of its modes can take (its time no
    /// text): its seq and its time, as [`mode_mended`] puts it back.
    fn mode_unreadable(store: &crate::store::Store, uid: &str) -> (i64, String) {
        let conn = store.write();
        let (seq, ts) = conn
            .query_row(
                "SELECT seq, ts FROM events WHERE session_uid = ?1 ORDER BY seq DESC LIMIT 1",
                [uid],
                |row| Ok((row.get::<_, i64>(0)?, row.get::<_, String>(1)?)),
            )
            .unwrap();
        conn.execute(
            "UPDATE events SET ts = CAST(X'FF' AS TEXT) WHERE session_uid = ?1 AND seq = ?2",
            rusqlite::params![uid, seq],
        )
        .unwrap();
        drop(conn);
        assert!(store.session_facts(uid).is_err(), "the premise");
        (seq, ts)
    }

    /// The event [`mode_unreadable`] spoilt, in `store`, as it was.
    fn mode_mended(store: &crate::store::Store, uid: &str, (seq, ts): &(i64, String)) {
        store
            .write()
            .execute(
                "UPDATE events SET ts = ?3 WHERE session_uid = ?1 AND seq = ?2",
                rusqlite::params![uid, seq, ts],
            )
            .unwrap();
    }

    /// A temporary root for a mode test, short for the sockets a launch listens on.
    fn mode_root(tag: &str) -> std::path::PathBuf {
        std::path::PathBuf::from(format!(
            "/tmp/cc{tag}-{}",
            &protocol::uid::new().unwrap()[20..]
        ))
    }

    /// **A rewind at home starts in the mode the person chose there last, never in one from before the prompt it goes
    /// back to (L15 class).** Home's Bypass, then a prompt (at home, or in a sandbox stay the session came back from),
    /// then Ask before edits chosen at home: a rewind to that prompt launches its claude in Ask before edits. Must-fail:
    /// a rewind that reads the mode from before its prompt launches in Bypass.
    #[tokio::test]
    async fn a_rewind_at_home_starts_in_the_mode_the_person_chose_there_last() {
        let _env = crate::ProcessEnvRead::take();
        let cases = ["never moved", "back from a sandbox"];
        let mut launched = Vec::new();
        for case in cases {
            let root = mode_root("r");
            let host = silent_host(&root);
            let (home, mut device) = mode_home(&root, &host).await;
            let folder = moving_folder(&root);
            let uid = ended_claude_session(&home.store, &folder);
            claude_ran(&home.store, &uid, "bypassPermissions");
            let prompt = if case == "never moved" {
                prompted(&home.store, &uid)
            } else {
                let sandbox = sandbox_for(&uid).await;
                move_by(&mut device, &sandbox, &uid, "m-out", true, false).await;
                let prompt = prompted(&sandbox.store, &uid);
                claude_ran(&sandbox.store, &uid, "bypassPermissions");
                move_by(&mut device, &sandbox, &uid, "m-home", false, false).await;
                prompt
            };
            claude_switched(&home.store, &uid, "default");
            rewinding_to(&home.store, &uid, prompt);
            launched.push((case, rewound_mode(&home, &uid).await));
            let _ = std::fs::remove_dir_all(&root);
        }
        let expected: Vec<_> = cases
            .iter()
            .map(|case| (*case, Some("default".to_string())))
            .collect();
        assert_eq!(
            launched, expected,
            "a rewind at home starts in the mode the person chose there last"
        );
    }

    /// The mode the run `uid` at home (made by [`mode_home`] in `root`) starts again in, by its agent: Claude's start,
    /// or Codex's approval policy, sandbox and collaboration mode.
    async fn next_run(
        home: &LiveServer,
        device: &mut tokio_tungstenite::WebSocketStream<TcpStream>,
        root: &std::path::Path,
        uid: &str,
        agent: &str,
    ) -> String {
        if agent == "claude" {
            relaunched_mode(home, device, uid)
                .await
                .unwrap_or_else(|| "none".into())
        } else {
            let (asked, _) =
                codex_relaunched(home, root, uid, |params| Some(resumed_as_asked(params))).await;
            let (approval, sandbox, collaboration) = codex_launched_in(&asked);
            format!("{approval}/{sandbox}/{collaboration}")
        }
    }

    /// The mode a run asks in, by agent, as [`next_run`] reads it.
    fn asking(agent: &str) -> String {
        if agent == "claude" {
            "default"
        } else {
            "on-request/workspace-write/default"
        }
        .to_string()
    }

    /// **After an upgrade, a mode an earlier build filed at home by itself is not the person's (L15 class).** 0.19.71
    /// kept no mode for a session home had filed none for and, back from the sandbox, started its agent in the
    /// sandbox's Bypass or Full Access, whose report is home's newest mode: the next run at home starts in the agent's
    /// mode that asks. Must-fail: a mode filed after the return taken as the person's starts in Bypass or Full Access.
    #[tokio::test]
    async fn a_mode_an_earlier_build_filed_at_home_by_itself_is_not_the_persons() {
        let _env = crate::ProcessEnvRead::take();
        let mut launched = Vec::new();
        for agent in ["claude", "codex"] {
            let root = mode_root("u");
            let (home, mut device) = mode_home(&root, &root.join("no-host")).await;
            let folder = moving_folder(&root);
            let uid = if agent == "claude" {
                ended_claude_session(&home.store, &folder)
            } else {
                ended_codex_session(&home.store, &folder)
            };
            let sandbox = sandbox_for(&uid).await;
            move_by(&mut device, &sandbox, &uid, "m-out", true, false).await;
            if agent == "claude" {
                claude_ran(&sandbox.store, &uid, "bypassPermissions");
            } else {
                codex_stay(&sandbox.store, &uid);
            }
            move_by(&mut device, &sandbox, &uid, "m-home", false, false).await;
            kept_by_0_19_71(&home.store, &uid, None);
            if agent == "claude" {
                claude_ran(&home.store, &uid, "bypassPermissions");
            } else {
                codex_ran(&home.store, &uid, "never", "dangerFullAccess");
            }
            launched.push((
                agent,
                next_run(&home, &mut device, &root, &uid, agent).await,
            ));
            let _ = std::fs::remove_dir_all(&root);
        }
        assert_eq!(
            launched,
            [("claude", asking("claude")), ("codex", asking("codex"))],
            "a mode an earlier build filed at home by itself is not the person's"
        );
    }

    /// **A move out whose read of home's mode fails keeps no older mode (L15 class).** Home's Bypass or Full Access
    /// kept at a first move out, the person turns it off at home after the return, and the second move out cannot read
    /// the modes filed: back home, the next run starts in the agent's mode that asks. Must-fail: a failed read that
    /// leaves the kept mode as it was brings back the Bypass or Full Access the person turned off.
    #[tokio::test]
    async fn a_move_out_that_cannot_read_homes_mode_keeps_no_older_one() {
        let _env = crate::ProcessEnvRead::take();
        let mut launched = Vec::new();
        for agent in ["claude", "codex"] {
            let root = mode_root("f");
            let (home, mut device) = mode_home(&root, &root.join("no-host")).await;
            let folder = moving_folder(&root);
            let uid = if agent == "claude" {
                ended_claude_session(&home.store, &folder)
            } else {
                ended_codex_session(&home.store, &folder)
            };
            files_mode(&home.store, &uid, agent, true);
            for stay in 0..2 {
                let sandbox = sandbox_for(&uid).await;
                let (out, back) = (format!("m-out-{stay}"), format!("m-home-{stay}"));
                let unreadable = (stay == 1).then(|| mode_unreadable(&home.store, &uid));
                move_by(&mut device, &sandbox, &uid, &out, true, false).await;
                if let Some(event) = &unreadable {
                    mode_mended(&home.store, &uid, event);
                    mode_mended(&sandbox.store, &uid, event);
                }
                files_mode(&sandbox.store, &uid, agent, true);
                if agent == "codex" {
                    codex_stay_ends(&sandbox.store, &uid);
                }
                move_by(&mut device, &sandbox, &uid, &back, false, false).await;
                if stay == 0 {
                    files_mode(&home.store, &uid, agent, false);
                }
            }
            launched.push((
                agent,
                next_run(&home, &mut device, &root, &uid, agent).await,
            ));
            let _ = std::fs::remove_dir_all(&root);
        }
        assert_eq!(
            launched,
            [("claude", asking("claude")), ("codex", asking("codex"))],
            "a move out that cannot read home's mode keeps no older one"
        );
    }

    /// **Home's mode is kept from one stay in a sandbox to the next whatever a live rewind at home cut (L15 class).**
    /// Codex in Read Only at home, a prompt, then Plan chosen at home; the session goes to a sandbox and back, runs in
    /// Plan at home, and a rewind at home goes back to that first prompt, which files no settings after its cut; after
    /// a second stay, the next run at home resumes in Read Only and Plan again, never in a mode that asks less.
    /// Must-fail: home's mode read only from what the rewind left, or only from what was filed after the return,
    /// widens it to Default.
    #[tokio::test]
    async fn homes_mode_is_kept_from_one_stay_to_the_next_whatever_a_rewind_cut() {
        let _env = crate::ProcessEnvRead::take();
        let root = mode_root("k");
        let (home, mut device) = mode_home(&root, &root.join("no-host")).await;
        let folder = moving_folder(&root);
        let uid = ended_codex_session(&home.store, &folder);
        codex_ran(&home.store, &uid, "on-request", "readOnly");
        let prompt = prompted(&home.store, &uid);
        codex_ran_in(&home.store, &uid, "on-request", "readOnly", "plan");
        for stay in 0..2 {
            let sandbox = sandbox_for(&uid).await;
            let (out, back) = (format!("m-out-{stay}"), format!("m-home-{stay}"));
            move_by(&mut device, &sandbox, &uid, &out, true, false).await;
            codex_stay(&sandbox.store, &uid);
            move_by(&mut device, &sandbox, &uid, &back, false, false).await;
            if stay == 0 {
                codex_ran_in(&home.store, &uid, "on-request", "readOnly", "plan");
                rewound_through(&home.store, &uid, prompt);
            }
        }
        let resumed = next_run(&home, &mut device, &root, &uid, "codex").await;
        let _ = std::fs::remove_dir_all(&root);
        assert_eq!(
            resumed, "on-request/read-only/plan",
            "home's mode is kept from one stay to the next"
        );
    }

    /// **A mode the person chooses at home is the mode the session goes on in there, also where an earlier build kept
    /// none (L15 class).** Back from a sandbox with no mode 0.19.71 kept, the session starts in the mode that asks; the
    /// person then chooses Read Only at home, which Codex takes and reports: the run resumes, and is listed, in Read
    /// Only. Must-fail: a choice only Codex's report holds is not taken as the person's there, and the run resumes in
    /// Default.
    #[tokio::test]
    async fn a_mode_the_person_chooses_at_home_is_the_one_the_session_goes_on_in() {
        let _env = crate::ProcessEnvRead::take();
        let root = mode_root("c");
        let (home, mut device) = mode_home(&root, &root.join("no-host")).await;
        let folder = moving_folder(&root);
        let uid = ended_codex_session(&home.store, &folder);
        let sandbox = sandbox_for(&uid).await;
        move_by(&mut device, &sandbox, &uid, "m-out", true, false).await;
        codex_stay(&sandbox.store, &uid);
        move_by(&mut device, &sandbox, &uid, "m-home", false, false).await;
        kept_by_0_19_71(&home.store, &uid, None);
        home.store
            .set_lifecycle(&uid, protocol::event::Lifecycle::Live)
            .unwrap();
        let (answers, _asked) = crate::codex_host::answer_channel();
        let (commands, mut commanded) = tokio::sync::mpsc::unbounded_channel();
        home.daemon
            .host_link_attached(&uid, crate::state::HostLink::Codex(answers, commands))
            .await;
        // Codex takes the change and reports the thread's settings.
        let link = {
            let (store, uid) = (Arc::clone(&home.store), uid.clone());
            tokio::spawn(async move {
                while let Some(command) = commanded.recv().await {
                    if let crate::codex_host::LinkCommand::Settings { reply, .. } = command {
                        codex_ran(&store, &uid, "on-request", "readOnly");
                        let _ = reply.send(protocol::ws::SettingResult::Applied {
                            applies: protocol::ws::Applies::Now,
                        });
                    }
                }
            })
        };
        let told = home
            .daemon
            .set_setting(
                &uid,
                crate::claude_host::Setting::Mode {
                    mode: "read-only".into(),
                    confirmed: false,
                },
            )
            .await;
        assert!(
            matches!(told, protocol::ws::SettingResult::Applied { .. }),
            "{told:?}"
        );
        link.abort();
        let newest = home.store.newest_codex_settings(&uid).unwrap();
        let resumed = crate::moves::codex_settings(&home.daemon, &uid, newest)
            .await
            .unwrap_or_default();
        let listed = home
            .daemon
            .sessions()
            .await
            .unwrap()
            .into_iter()
            .find(|s| s.session_uid == uid)
            .unwrap()
            .permission_mode
            .map(|fact| fact.value);
        let _ = std::fs::remove_dir_all(&root);
        assert_eq!(
            (
                format!("{}/{}", resumed["approval_policy"], resumed["sandbox"]),
                listed
            ),
            (
                r#""on-request"/"readOnly""#.to_string(),
                Some("read-only".to_string())
            ),
            "a mode the person chooses at home is the one the session goes on in"
        );
    }

    /// **Sessions a session starts at home start in its mode at home, never in a sandbox's (L15 class).** Home's Ask
    /// before edits (Claude) or Default (Codex), a stay whose run reports Bypass or Full Access, and back home a rewind
    /// to a prompt of the stay: the sessions it asks to start on this computer are listed, and started, in home's mode.
    /// Must-fail: the asking run's newest mode the rewind left, the sandbox's, starts them in Bypass or Full Access.
    #[tokio::test]
    async fn sessions_a_session_starts_at_home_start_in_its_mode_at_home() {
        let _env = crate::ProcessEnvRead::take();
        let mut asked = Vec::new();
        for agent in ["claude", "codex"] {
            let root = mode_root("s");
            let (home, mut device) = mode_home(&root, &root.join("no-host")).await;
            let folder = moving_folder(&root);
            let uid = if agent == "claude" {
                ended_claude_session(&home.store, &folder)
            } else {
                ended_codex_session(&home.store, &folder)
            };
            files_mode(&home.store, &uid, agent, false);
            let sandbox = sandbox_for(&uid).await;
            move_by(&mut device, &sandbox, &uid, "m-out", true, false).await;
            files_mode(&sandbox.store, &uid, agent, true);
            let prompt = prompted(&sandbox.store, &uid);
            move_by(&mut device, &sandbox, &uid, "m-home", false, false).await;
            files_mode(&home.store, &uid, agent, false);
            rewound_through(&home.store, &uid, prompt);
            let call = {
                let (daemon, uid) = (Arc::clone(&home.daemon), uid.clone());
                tokio::spawn(async move {
                    crate::starts::start_sessions(
                        &daemon,
                        &uid,
                        vec![protocol::ipc::SessionToStart {
                            title: "Devices pane".into(),
                            brief: "Build the devices pane.".into(),
                            ..Default::default()
                        }],
                        std::future::pending(),
                    )
                    .await
                })
            };
            let waited = tokio::time::Instant::now() + Duration::from_secs(20);
            let card = loop {
                let card = home
                    .store
                    .events_after(&uid, 0, 1000)
                    .unwrap()
                    .into_iter()
                    .map(|event| event.payload["card"].clone())
                    .find(|card| card["tool_name"] == crate::starts::TOOL);
                if let Some(card) = card {
                    break card;
                }
                assert!(
                    !call.is_finished() && tokio::time::Instant::now() < waited,
                    "no ask was made: {:?}",
                    call.await
                );
                tokio::time::sleep(Duration::from_millis(20)).await;
            };
            asked.push((
                agent,
                card["tool_input"]["sessions"][0]["mode"]
                    .as_str()
                    .unwrap_or("none")
                    .to_string(),
            ));
            crate::starts::close(&home.daemon, &uid, crate::starts::TURN_ENDED).await;
            let _ = tokio::time::timeout(Duration::from_secs(10), call).await;
            let _ = std::fs::remove_dir_all(&root);
        }
        assert_eq!(
            asked,
            [
                ("claude", "default".to_string()),
                ("codex", "auto".to_string())
            ],
            "sessions a session starts at home start in its mode at home"
        );
    }

    /// **A session whose work cannot come home is taken back as it froze, and the sandbox's copy stays refused.**
    /// `lose_move` makes home's record name home again under a new epoch, and the listing says so; asked again, or of
    /// a session at home, it answers home. Must-fail: a record not changed leaves the session "in E2B now" for ever.
    #[tokio::test]
    async fn a_session_whose_work_cannot_come_home_is_home_again() {
        let _env = crate::ProcessEnvRead::take();
        let (home, sandbox, uid, root, mut device) = moving_pair("lose").await;
        out_with_a_running_turn(&sandbox, &uid, &mut device).await;
        assert!(!home.store.place(&uid).unwrap().unwrap().here);
        for round in ["lose-1", "lose-2"] {
            device
                .send(ask_frame(
                    serde_json::json!({"type": "lose_move", "move_id": round, "session_id": uid}),
                ))
                .await
                .unwrap();
            let said = move_state_at(&mut device, round, &["home"]).await;
            assert_eq!(said["session_uid"], uid.as_str(), "{said}");
            let place = home.store.place(&uid).unwrap().unwrap();
            assert!(
                place.here && place.at == "home" && place.move_id.is_none(),
                "{place:?}"
            );
            assert_eq!(place.epoch, 2, "{round}: a second answer changes nothing");
        }
        assert_eq!(
            crate::moves::refusal(&home.daemon, &uid),
            None,
            "home writes the session again"
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    /// **A move home whose repository is gone fails in words before the sandbox is asked to stop (GT7).** The
    /// session stays in its sandbox, which goes on as it was, and the move is over: End can proceed without home.
    /// Must-fail: asking the sandbox first freezes it for a move that cannot land.
    #[tokio::test]
    async fn a_move_home_whose_repository_is_gone_fails_before_the_sandbox_stops() {
        let _env = crate::ProcessEnvRead::take();
        let (home, sandbox, uid, root, mut device) = moving_pair("gone").await;
        out_with_a_running_turn(&sandbox, &uid, &mut device).await;
        let folder = std::path::PathBuf::from(
            home.store
                .get_session(&uid)
                .unwrap()
                .expect("the session")
                .cwd,
        );
        std::fs::remove_dir_all(folder.join(".git")).unwrap();
        device
            .send(ask_frame(
                serde_json::json!({"type": "claim_move", "move_id": "m-back", "direction": "home",
                "session_id": uid}),
            ))
            .await
            .unwrap();
        move_state_at(&mut device, "m-back", &["claimed"]).await;
        device
            .send(ask_frame(
                serde_json::json!({"type": "run_move", "move_id": "m-back",
                "address": format!("http://{}", sandbox.addr), "secret": sandbox.token.as_str()}),
            ))
            .await
            .unwrap();
        let failed = move_state_at(&mut device, "m-back", &["failed"]).await;
        let said = failed["reason"].as_str().unwrap();
        assert!(
            said.ends_with(" has no folder for this session."),
            "{failed}"
        );
        let place = home.store.place(&uid).unwrap().unwrap();
        assert!(
            !place.here && place.move_id.is_none(),
            "still in the sandbox: {place:?}"
        );
        assert!(
            sandbox.store.place(&uid).unwrap().unwrap().here,
            "the sandbox was never asked to stop writing"
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    /// **A move home given up while the sandbox waits for its turn leaves the sandbox writing (review F1).** The
    /// sandbox's turn runs; home asks it to freeze and gives the move up; when the turn ends, nothing freezes, and the
    /// next message there is filed. Must-fail: the freeze made after the cancel leaves nobody writing.
    #[tokio::test]
    async fn a_move_home_given_up_while_the_sandbox_waits_leaves_it_writing() {
        let _env = crate::ProcessEnvRead::take();
        let (home, sandbox, uid, root, mut device) = moving_pair("cancel").await;
        device
            .send(ask_frame(
                serde_json::json!({"type": "claim_move", "move_id": "m-out", "direction": "out",
                "session_id": uid, "place": "E2B"}),
            ))
            .await
            .unwrap();
        move_state_at(&mut device, "m-out", &["claimed"]).await;
        device
            .send(ask_frame(
                serde_json::json!({"type": "run_move", "move_id": "m-out",
                "address": format!("http://{}", sandbox.addr), "secret": sandbox.token.as_str()}),
            ))
            .await
            .unwrap();
        move_state_at(&mut device, "m-out", &["moved"]).await;
        use protocol::event::{EventKind, PendingEvent, SessionKey, Source};
        let file = |kind: EventKind| {
            sandbox
                .store
                .append_event(&PendingEvent::new(
                    &SessionKey::new(&uid, &uid),
                    kind,
                    serde_json::json!({}),
                    Source::Sdk,
                ))
                .unwrap();
        };
        file(EventKind::SessionStart);
        device
            .send(ask_frame(
                serde_json::json!({"type": "claim_move", "move_id": "m-back", "direction": "home",
                "session_id": uid}),
            ))
            .await
            .unwrap();
        move_state_at(&mut device, "m-back", &["claimed"]).await;
        device
            .send(ask_frame(
                serde_json::json!({"type": "run_move", "move_id": "m-back",
                "address": format!("http://{}", sandbox.addr), "secret": sandbox.token.as_str()}),
            ))
            .await
            .unwrap();
        move_state_at(&mut device, "m-back", &["waiting"]).await;
        device
            .send(ask_frame(
                serde_json::json!({"type": "cancel_move", "move_id": "m-back"}),
            ))
            .await
            .unwrap();
        let cancelled = move_state_at(&mut device, "m-back", &["cancelled"]).await;
        assert!(
            cancelled.get("reason").is_none(),
            "the sandbox was told: {cancelled}"
        );
        file(EventKind::TurnComplete);
        tokio::time::sleep(Duration::from_millis(1500)).await;
        let place = sandbox.store.place(&uid).unwrap().unwrap();
        assert!(place.here, "the sandbox writes the session: {place:?}");
        file(EventKind::Notification);
        let _ = (home, std::fs::remove_dir_all(&root));
    }

    /// **A move refuses what it cannot move, and a sandbox of another session (review F6, F8).** A session of an agent
    /// a sandbox cannot run is not recorded; a move home handed a sandbox serving another session takes nothing.
    #[tokio::test]
    async fn a_move_refuses_an_agent_it_cannot_run_and_another_sessions_sandbox() {
        let _env = crate::ProcessEnvRead::take();
        let (home, sandbox, uid, root, mut device) = moving_pair("refuse").await;
        let listed = home.store.list_sessions().unwrap().len();
        device
            .send(ask_frame(
                serde_json::json!({"type": "claim_move", "move_id": "m-acp", "direction": "out",
                "start": {"cwd": root.to_string_lossy(), "agent": "antigravity"}, "place": "E2B"}),
            ))
            .await
            .unwrap();
        let refused = move_state_at(&mut device, "m-acp", &["failed"]).await;
        assert!(
            refused["reason"].as_str().unwrap().starts_with("Not with"),
            "{refused}"
        );
        assert_eq!(
            home.store.list_sessions().unwrap().len(),
            listed,
            "nothing was recorded"
        );

        let (other, _) = live_server(protocol::config::Config::default()).await;
        let stranger = protocol::uid::new().unwrap();
        assert!(other
            .daemon
            .sandbox
            .set(crate::sandbox::Sandbox {
                session_uid: stranger.clone(),
                secret: other.token.to_string()
            })
            .is_ok());
        other
            .store
            .activate(
                "m-their",
                1,
                &crate::store_move::Package {
                    registrations: Vec::new(),
                    session_uid: stranger,
                    at: "E2B".into(),
                    session: None,
                    rows: Default::default(),
                    after_seq: 0,
                    events: Vec::new(),
                    files: Vec::new(),
                },
            )
            .unwrap();
        home.store
            .claim_move(&uid, "m-ours", protocol::ws::MoveDirection::Out, "E2B")
            .unwrap();
        home.store.freeze_out(&uid, "m-ours", None).unwrap();
        home.store.flip_out(&uid, "m-ours").unwrap();
        home.store.end_move(&uid, "m-ours", "moved").unwrap();
        device
            .send(ask_frame(
                serde_json::json!({"type": "claim_move", "move_id": "m-wrong", "direction": "home",
                "session_id": uid}),
            ))
            .await
            .unwrap();
        move_state_at(&mut device, "m-wrong", &["claimed"]).await;
        device
            .send(ask_frame(
                serde_json::json!({"type": "run_move", "move_id": "m-wrong",
                "address": format!("http://{}", other.addr), "secret": other.token.as_str()}),
            ))
            .await
            .unwrap();
        let wrong = move_state_at(&mut device, "m-wrong", &["claimed"]).await;
        let wrong = if wrong.get("reason").is_some() {
            wrong
        } else {
            move_state_at(&mut device, "m-wrong", &["claimed"]).await
        };
        assert!(
            wrong["reason"]
                .as_str()
                .unwrap()
                .contains("another session"),
            "{wrong}"
        );
        assert!(
            !home.store.place(&uid).unwrap().unwrap().here,
            "the session stays in its sandbox"
        );
        let theirs = other
            .store
            .place(&other.daemon.sandbox.get().unwrap().session_uid)
            .unwrap()
            .unwrap();
        assert!(
            theirs.here,
            "the other session's sandbox was not asked to freeze: {theirs:?}"
        );
        let _ = (sandbox, std::fs::remove_dir_all(&root));
    }
}
