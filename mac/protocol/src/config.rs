//! Runtime configuration, loaded from `~/.codeconnect/config.json`.
//!
//! Every field has a working default and a malformed file is a warning, never a
//! startup failure: a daemon that refuses to start because of a stray comma
//! would take the whole product down for a cosmetic reason.

use serde::{Deserialize, Serialize};

fn default_ws_port() -> u16 {
    8787
}
fn default_max_payload_bytes() -> usize {
    512 * 1024
}
fn default_pairing_ttl_secs() -> u64 {
    crate::pairing::PAIRING_TTL_SECS
}
fn default_liveness_sweep_secs() -> u64 {
    60
}
fn default_diff_max_bytes() -> usize {
    crate::ws::MAX_DIFF_BYTES
}
fn default_diff_timeout_ms() -> u64 {
    10_000
}
fn default_cert_refresh_days() -> u64 {
    30
}
fn default_log_max_bytes() -> u64 {
    8 * 1024 * 1024
}
fn default_log_rotate_secs() -> u64 {
    300
}
fn default_ws_max_connections() -> usize {
    64
}
fn default_ws_max_per_peer() -> usize {
    32
}
fn default_ipc_max_connections() -> usize {
    4_096
}
fn default_ipc_write_queue() -> usize {
    1_024
}
fn default_pairing_max_attempts() -> u32 {
    20
}
fn default_pairing_window_secs() -> u64 {
    300
}
fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct Config {
    #[serde(default = "default_ws_port")]
    pub ws_port: u16,
    /// Explicit bind address. When absent the daemon asks `tailscale ip` and
    /// binds the IPv4 address in the answer, because that is the one the QR
    /// advertises.
    ///
    /// Loopback is the fallback, and three different roads lead to it:
    /// Tailscale is not up, it did not answer inside the daemon's three-second
    /// probe budget, or it answered with no IPv4 address at all. All three end
    /// with a daemon no phone can reach, which is why it says so loudly at
    /// startup and keeps watching for a tailnet address rather than settling
    /// there.
    pub ws_bind: Option<String>,
    /// Also listen on `127.0.0.1`, for tools running on the Mac itself.
    ///
    /// The tailnet address is the only one the phone uses, but it is not always
    /// reachable *from this machine*: a third-party network filter that cannot
    /// identify a locally built binary will hold its connections to the utun
    /// interface open and silent (measured — Little Snitch does exactly this to
    /// an unsigned `cargo build` output), while leaving loopback alone. Without
    /// this, the soak harness and any local diagnostic client are at the mercy
    /// of the operator's firewall rules.
    ///
    /// It is not a second door: the bearer token is still required, and the
    /// unix socket next to it has been reachable by this account all along.
    /// Turn it off with `"ws_loopback": false` if the Mac has untrusted local
    /// users.
    #[serde(default = "default_true")]
    pub ws_loopback: bool,

    /// Whether this daemon may ring a phone at all.
    ///
    /// **The only off switch, and the only push setting with a default of
    /// `true`.** Off, the sender is the logging stub, no capability is
    /// advertised, and a registration is refused — the phone is told push is
    /// unconfigured rather than left believing a notification is coming. On is
    /// not a promise of delivery: which transport carries it is decided by the
    /// `apns_*` fields below and nothing else.
    ///
    /// There is deliberately no `push_mode` and no relay URL. A mode setting
    /// would be a second, disagreeing source of truth beside the key fields; a
    /// URL setting would let a config file point every notification this Mac
    /// sends at a stranger's server.
    #[serde(default = "default_true")]
    pub push_enabled: bool,

    /// Where the Apple `.p8` push key lives, and who it belongs to.
    ///
    /// **Presence of any one of these is a request for direct delivery**, and
    /// all four are then required: a half-configured sender would advertise
    /// `push: live` in `hello_ack` and then fail on every send, which is worse
    /// than saying plainly that push is off. None can be guessed — the key id
    /// and team id come from the developer account and the topic is the app's
    /// bundle id. A partial or unreadable set leaves push off with an error and
    /// never falls back to the relay: a Mac that asked to talk to Apple itself
    /// must not start routing its notifications through a third party because a
    /// path was misspelled.
    ///
    /// All four absent is the ordinary case, and it selects the relay — the
    /// key cannot be shipped to a customer's Mac.
    ///
    /// The key is a **private key**. Keep it outside the repository;
    /// `~/.codeconnect/secrets/` is created `0700` for exactly this.
    #[serde(default)]
    pub apns_key_path: Option<String>,
    #[serde(default)]
    pub apns_key_id: Option<String>,
    #[serde(default)]
    pub apns_team_id: Option<String>,
    #[serde(default)]
    pub apns_topic: Option<String>,

    #[serde(default = "default_max_payload_bytes")]
    pub max_payload_bytes: usize,

    /// Try to obtain a certificate — one already sitting in
    /// `~/.codeconnect/tls/` as `<name>.crt` and `<name>.key`, else
    /// `tailscale cert` — and serve `wss://`.
    ///
    /// Failing to get one never stops the daemon starting: the listener falls
    /// back to `ws://` on the bind address. Whether that fallback serves
    /// anybody is the bind's question rather than this one's. On loopback or
    /// this node's tailnet address the bytes are private in transit already, so
    /// the connection is served and `hello_ack.capabilities.tls` tells the
    /// client there is no certificate behind it. On an explicit `ws_bind` that
    /// is neither of those, plaintext would put the bearer token on a network
    /// in the clear, so the admission gate refuses every connection before the
    /// WebSocket handshake — nothing gets far enough to be told anything, and
    /// `ws_allow_plaintext` is the one key that changes it. `tls_required`
    /// refuses the same way on every address, which is what an operator sets it
    /// for.
    pub tls: bool,
    /// Refuse plaintext connections once every client speaks `wss://`.
    ///
    /// Off by default because both schemes share one port during the migration:
    /// turning TLS on must not lock out a phone that has not been updated yet.
    /// Turning this on is the deliberate second step.
    pub tls_required: bool,
    /// Say that plaintext is acceptable on the address `ws_bind` names.
    ///
    /// The daemon's credential is a bearer token, and a connection carries the
    /// event log and the approval path — so plaintext is admitted
    /// only where the bytes are private already: loopback, or this node's own
    /// tailnet address, where WireGuard encrypts the path before it touches a
    /// network. An explicit `ws_bind` onto a LAN is neither, and with no
    /// certificate that listener refuses every connection. This is the one key
    /// that says otherwise, for an operator who knows the network their chosen
    /// address is on and accepts what crosses it in the clear.
    ///
    /// It is honoured only for a bind on the local network: loopback, private
    /// IPv4, IPv4 link-local, IPv6 unique-local (`fc00::/7`) or IPv6 link-local
    /// (`fe80::/10`). It is refused for `0.0.0.0` and `::`, where the operator
    /// cannot know which interfaces they have just put the token on, and for a
    /// public address, where plaintext is not defensible on any hop. Both
    /// refusals have the same way through: bind the LAN address itself.
    ///
    /// `tls_required` still wins. An operator who has declared that every
    /// client speaks `wss://` is not also asking for an exception, and
    /// honouring one would log a promise the admission gate then breaks.
    pub ws_allow_plaintext: bool,
    /// Override the MagicDNS name used for the certificate and the QR host.
    /// Normally discovered from `tailscale status --json`.
    ///
    /// Whatever the QR names, a phone dialling it has to arrive at this
    /// listener, and a name that lands elsewhere is worse than an IP literal:
    /// the literal is visibly wrong, while the name is dialled, answered
    /// perfectly by DNS, and nothing is listening. So the name is weighed
    /// against the bind, and three things come back.
    ///
    /// **Known to point elsewhere**, when the resolver answers with addresses
    /// and the bound one is not among them. The name is never carried: the QR
    /// gets the bind address, and no certificate is obtained, because one for a
    /// name that reaches this daemon nowhere protects a connection nobody
    /// opens.
    ///
    /// **Confirmed to reach this listener**, and it is carried. Either the
    /// resolver puts the bound address behind it, or the shape of the bind
    /// settles it with no lookup at all: `0.0.0.0` and `::` answer on every
    /// interface this Mac has, and on one of this node's own tailnet addresses
    /// the MagicDNS name *is* that address — the one bind where looking up is
    /// actively wrong, since a Mac running `--accept-dns=false` cannot resolve
    /// its own tailnet name and checking would refuse names that work.
    ///
    /// **Nothing decided it**, when the resolver errors, times out, or answers
    /// with no address. Silence is not evidence against a name — reading it as
    /// evidence is what turned a daemon serving `wss://` on a LAN bind into one
    /// refusing every connection, since dropping the name dropped the
    /// certificate request with it and plaintext is not admissible there. So
    /// the name survives, and it is carried whenever a certificate was obtained
    /// for it: validating one is the whole reason a phone dials a name rather
    /// than an address, and that is what earns an unconfirmed name its place.
    /// With no certificate nothing needs the name at all, and the QR carries
    /// the bind address — the one thing here known to be right.
    ///
    /// Setting this field is what buys silence that benefit of the doubt: a
    /// name the operator vouches for is not overruled by a resolver that stayed
    /// quiet. A discovered name gets less. Beside a private or link-local bind
    /// outside Tailscale's own `fd7a:115c:a1e0::/48`, silence refutes it
    /// outright, because a MagicDNS name names this node's tailnet address and
    /// nothing else — no lookup is needed to know the two disagree.
    pub tls_hostname: Option<String>,
    /// Re-issue the certificate when it has fewer days of validity than this.
    #[serde(default = "default_cert_refresh_days")]
    pub cert_refresh_days: u64,

    #[serde(default = "default_pairing_ttl_secs")]
    pub pairing_ttl_secs: u64,

    /// How often the daemon checks each hosted run's recorded host against the
    /// process it names.
    ///
    /// This is the backstop for an end nobody reported: the daemon was down
    /// when the host died, or the Mac slept. Without it a run whose end nobody
    /// reported stays `live` for ever, and the fleet confidently shows agents
    /// that have been gone for days. The same tick stops the process of a run
    /// that has been idle for 30 minutes.
    ///
    /// `0` turns both off, which leaves only the startup pass — and turning it off
    /// entirely restores the defect, so it is spelled as a deliberate choice
    /// rather than offered as a tuning knob.
    #[serde(default = "default_liveness_sweep_secs")]
    pub liveness_sweep_secs: u64,

    #[serde(default = "default_diff_max_bytes")]
    pub diff_max_bytes: usize,
    #[serde(default = "default_diff_timeout_ms")]
    pub diff_timeout_ms: u64,
    /// Explicit path to `git` (launchd has no shell PATH).
    pub git_bin: Option<String>,

    /// Explicit path to the real `claude` binary (launchd has no shell PATH).
    pub claude_bin: Option<String>,

    /// Explicit path to the real `codex` binary, resolved the same way
    /// `claude_bin` is. Flat beside `claude_bin` rather than nested under an
    /// agent map: one field each reads more plainly than a structure.
    #[serde(default)]
    pub codex_bin: Option<String>,

    /// Explicit path to Antigravity's `agy`, tried before the login shell's `PATH`
    /// and its installer's `~/.local/bin/agy`.
    #[serde(default)]
    pub agy_bin: Option<String>,

    /// Explicit absolute binary paths per agent wire name (e.g. `{"opencode": "/opt/homebrew/bin/opencode"}`).
    /// Checked before legacy `claude_bin`/`codex_bin`/`agy_bin` and `PATH` discovery.
    #[serde(default, deserialize_with = "deserialize_agent_bins")]
    pub agent_bins: std::collections::BTreeMap<String, String>,

    /// Explicit path to GitHub's `gh`, tried before the login shell's `PATH`: what a run's
    /// Changes panel reads the repository's GitHub state with.
    #[serde(default)]
    pub gh_bin: Option<String>,

    /// Explicit path to the agent host (`cc-agent-host`) ccd runs for each Claude
    /// run. Unset, it is the one beside ccd's own executable, where the Mac app
    /// installs it.
    #[serde(default)]
    pub agent_host_bin: Option<String>,

    /// Explicit path to `tailscale`. Unset, it is the first of the known install
    /// locations that exists. Set, it is the only one: a path that does not exist
    /// means no Tailscale, so the daemon never runs this computer's and never sees
    /// its tailnet (a test or rig daemon sets one).
    pub tailscale_bin: Option<String>,

    /// Cap on each of the daemon's own launchd logs. One previous generation is
    /// kept alongside, so the ceiling is twice this per stream.
    ///
    /// The daemon rotates these itself because launchd holds the descriptors
    /// open: an external rotator that renames the file would leave launchd
    /// appending to an unlinked inode forever.
    #[serde(default = "default_log_max_bytes")]
    pub log_max_bytes: u64,
    /// How often the cap is checked.
    #[serde(default = "default_log_rotate_secs")]
    pub log_rotate_secs: u64,

    /// How many tailnet WebSocket connections may exist at once.
    ///
    /// The accept loop used to `spawn` unconditionally, so anything that could
    /// reach the tailnet port could hold the daemon's whole file-descriptor
    /// budget open — and the *local* IPC socket, which carries the CLI and
    /// every run's mail server, lives on that same budget.
    ///
    /// The numbers come from that budget rather than from taste. ccd raises its
    /// soft `RLIMIT_NOFILE` to [`crate::fdlimit::TARGET`] as it starts, where
    /// launchd hands it 256. The daemon needs a few dozen for itself (five
    /// SQLite connections plus their WAL and SHM handles, the listeners, the log
    /// files), and the rest is the local IPC socket's. `64` here, on each
    /// of the tailnet and loopback listeners, keeps the network side a small
    /// share, where a larger WebSocket cap would let a remote peer squeeze out
    /// the local side.
    #[serde(default = "default_ws_max_connections")]
    pub ws_max_connections: usize,
    /// How many of those one peer address may hold.
    ///
    /// The global cap alone is not enough: without a per-peer share, one
    /// misbehaving client reaches the global limit by itself and every other
    /// device is refused. Half the global cap, so at least one other peer is
    /// always guaranteed room.
    ///
    /// Generous rather than tight, for two measured reasons. Every connection
    /// arriving on the loopback listener has the *same* peer address, so a tight
    /// per-peer share would act as a global cap on all local tooling at once.
    /// And a client is entitled to open several sockets deliberately — the soak
    /// harness's answer storm opens twenty concurrently, precisely because
    /// pipelining them down one socket would not test the race it is there to
    /// test. Eight refused twelve of those; the cap has to bound a runaway
    /// without breaking a legitimate burst.
    #[serde(default = "default_ws_max_per_peer")]
    pub ws_max_per_peer: usize,
    /// How many local IPC connections may exist at once.
    ///
    /// The larger share of the descriptor budget, because this is the side that
    /// must never starve: every `codeconnect` invocation and every request from a
    /// run's mail server is one of these. The socket is `0600`, so reaching it
    /// already means being the owner of this account — this bounds a runaway, not
    /// an attacker.
    #[serde(default = "default_ipc_max_connections")]
    pub ipc_max_connections: usize,
    /// Frames one IPC connection may have queued for writing.
    ///
    /// The writer used to be fed by an unbounded channel, so a client that
    /// stopped reading — a `codeconnect ls` suspended with ctrl-Z is enough — let the
    /// daemon buffer without limit on its behalf.
    #[serde(default = "default_ipc_write_queue")]
    pub ipc_write_queue: usize,
    /// Failed pairing attempts allowed inside [`Config::pairing_window_secs`].
    ///
    /// Codes have real entropy, so this is not what stops a guess; it is what
    /// stops an *unbounded* number of guesses against a credential whose whole
    /// safety argument is "it expires in five minutes". Zero disables it.
    #[serde(default = "default_pairing_max_attempts")]
    pub pairing_max_attempts: u32,
    /// The window those attempts are counted over.
    #[serde(default = "default_pairing_window_secs")]
    pub pairing_window_secs: u64,
}

impl Default for Config {
    fn default() -> Self {
        Config {
            ws_port: default_ws_port(),
            ws_bind: None,
            ws_loopback: true,
            push_enabled: true,
            apns_key_path: None,
            apns_key_id: None,
            apns_team_id: None,
            apns_topic: None,
            max_payload_bytes: default_max_payload_bytes(),
            tls: true,
            tls_required: false,
            ws_allow_plaintext: false,
            tls_hostname: None,
            cert_refresh_days: default_cert_refresh_days(),
            pairing_ttl_secs: default_pairing_ttl_secs(),
            liveness_sweep_secs: default_liveness_sweep_secs(),
            diff_max_bytes: default_diff_max_bytes(),
            diff_timeout_ms: default_diff_timeout_ms(),
            git_bin: None,
            claude_bin: None,
            codex_bin: None,
            agy_bin: None,
            agent_bins: std::collections::BTreeMap::new(),
            gh_bin: None,
            agent_host_bin: None,
            tailscale_bin: None,
            log_max_bytes: default_log_max_bytes(),
            log_rotate_secs: default_log_rotate_secs(),
            ws_max_connections: default_ws_max_connections(),
            ws_max_per_peer: default_ws_max_per_peer(),
            ipc_max_connections: default_ipc_max_connections(),
            ipc_write_queue: default_ipc_write_queue(),
            pairing_max_attempts: default_pairing_max_attempts(),
            pairing_window_secs: default_pairing_window_secs(),
        }
    }
}

/// The keys in `given` that `known` — the default config, serialised — has no
/// place for.
fn unknown_settings(given: &serde_json::Value, known: &serde_json::Value) -> Vec<String> {
    let (Some(given), Some(known)) = (given.as_object(), known.as_object()) else {
        return Vec::new();
    };
    given
        .keys()
        .filter(|key| !known.contains_key(*key))
        .cloned()
        .collect()
}

/// Where the Tailscale CLI lives when it is installed at all. Neither launchd nor a
/// systemd user unit hands the daemon a shell `PATH`, so lookup is by known install
/// location, never `which`, and the daemon and the CLI share it through
/// [`Config::tailscale_candidates`], so "is Tailscale installed" cannot answer
/// differently on the two sides of one machine. The last two are where Linux
/// distribution packages and NixOS put it. Private: every lookup goes through the
/// config, so `tailscale_bin` decides it.
const TAILSCALE_LOCATIONS: &[&str] = &[
    "/usr/local/bin/tailscale",
    "/opt/homebrew/bin/tailscale",
    "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
    "/usr/bin/tailscale",
    "/run/current-system/sw/bin/tailscale",
];

/// Deserialize `agent_bins` tolerating `"agent_bins": null` and `{"claude": null}` so a null
/// entry never invalidates the entire `config.json`.
fn deserialize_agent_bins<'de, D>(
    deserializer: D,
) -> Result<std::collections::BTreeMap<String, String>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let opt =
        Option::<std::collections::BTreeMap<String, Option<String>>>::deserialize(deserializer)?;
    let mut out = std::collections::BTreeMap::new();
    if let Some(map) = opt {
        for (k, v) in map {
            if let Some(path) = v {
                out.insert(k, path);
            }
        }
    }
    Ok(out)
}

/// True when `value` is a safe absolute file path (non-empty, absolute, not `"/"`, no trailing
/// slash, no `..` traversal components, and no NUL/newline control characters).
pub fn is_valid_agent_bin_path(value: &str) -> bool {
    if value.is_empty() || value.contains(['\0', '\n', '\r']) || value.ends_with('/') {
        return false;
    }
    let path = std::path::Path::new(value);
    path.is_absolute()
        && !path
            .components()
            .any(|c| matches!(c, std::path::Component::ParentDir))
}

impl Config {
    /// Configured binary path for `agent`: checks `agent_bins[agent.as_str()]` first,
    /// falling back to legacy flat fields (`claude_bin`, `codex_bin`, `agy_bin`).
    ///
    /// Fails closed on malformed `agent_bins` entries: if an explicit `agent_bins` entry exists
    /// for `agent` but fails [`is_valid_agent_bin_path`], returns `None` without falling back to
    /// legacy flat fields, while [`Config::has_explicit_agent_bin`] stays `true` so callers do not
    /// fall back to `PATH`.
    pub fn agent_bin(&self, agent: &crate::agent::AgentKind) -> Option<&str> {
        if let Some(path) = self.agent_bins.get(agent.as_str()) {
            return is_valid_agent_bin_path(path).then_some(path.as_str());
        }
        match agent {
            crate::agent::AgentKind::Claude => self.claude_bin.as_deref(),
            crate::agent::AgentKind::Codex => self.codex_bin.as_deref(),
            crate::agent::AgentKind::Acp(crate::acp::AcpProvider::Antigravity) => {
                self.agy_bin.as_deref()
            }
            _ => None,
        }
    }

    /// True if `agent` has an explicit entry in `agent_bins` (including a malformed one, so
    /// explicit overrides fail closed instead of silently falling back to `PATH`).
    pub fn has_explicit_agent_bin(&self, agent: &crate::agent::AgentKind) -> bool {
        self.agent_bins.contains_key(agent.as_str())
    }

    /// Where `tailscale` may be, in the order to try: the configured `tailscale_bin`
    /// alone when it is set, whether or not it exists, else the known locations. A rig
    /// build (`test-launchd-label`) has no known locations: it reads only a tailscale its
    /// config names, so a rig that forgets to name a stand-in sees no tailnet rather than
    /// the owner's, whose computers it would list to its app and the app would join.
    pub fn tailscale_candidates(&self) -> Vec<std::path::PathBuf> {
        match &self.tailscale_bin {
            Some(path) => vec![std::path::PathBuf::from(path)],
            None if cfg!(feature = "test-launchd-label") => Vec::new(),
            None => TAILSCALE_LOCATIONS
                .iter()
                .map(std::path::PathBuf::from)
                .collect(),
        }
    }

    /// The `tailscale` to run: the first of [`Config::tailscale_candidates`] that is
    /// a file, or none.
    pub fn tailscale_bin(&self) -> Option<std::path::PathBuf> {
        self.tailscale_candidates()
            .into_iter()
            .find(|path| path.is_file())
    }

    pub fn load() -> Config {
        let path = crate::config_path();
        let raw = match std::fs::read_to_string(&path) {
            Ok(raw) => raw,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Config::default(),
            Err(err) => {
                eprintln!(
                    "codeconnect: config unreadable at {}: {err}; using defaults",
                    path.display()
                );
                return Config::default();
            }
        };
        match serde_json::from_str::<Config>(&raw) {
            Ok(config) => {
                // A key serde does not recognise is dropped without a word, so a
                // misspelled setting would read as one the user never set.
                if let Ok(given) = serde_json::from_str(&raw) {
                    let known = serde_json::to_value(Config::default())
                        .expect("the default config serialises");
                    for key in unknown_settings(&given, &known) {
                        eprintln!(
                            "codeconnect: config at {} has no setting {key:?}; ignoring it",
                            path.display()
                        );
                    }
                }
                config.sanitised()
            }
            Err(err) => {
                eprintln!(
                    "codeconnect: config invalid at {}: {err}; using defaults",
                    path.display()
                );
                Config::default()
            }
        }
    }

    /// Clamp values whose extremes would break an invariant rather than merely
    /// behave oddly.
    fn sanitised(mut self) -> Config {
        // Validate `agent_bins`: drop unknown agent keys with a warning; for known agents with
        // invalid paths, warn and replace the value with "" so `has_explicit_agent_bin` remains
        // true and `agent_bin` fails closed instead of silently falling back to PATH.
        let mut checked_bins = std::collections::BTreeMap::new();
        for (key, value) in std::mem::take(&mut self.agent_bins) {
            let kind = crate::agent::AgentKind::from_str_lossy(&key);
            if matches!(kind, crate::agent::AgentKind::Unsupported(_)) {
                eprintln!("codeconnect: config agent_bins has unknown agent {key:?}; ignoring it");
                continue;
            }
            if !is_valid_agent_bin_path(&value) {
                eprintln!(
                    "codeconnect: config agent_bins[{key:?}] = {value:?} must be a valid absolute file path; refusing override"
                );
                checked_bins.insert(key, String::new());
                continue;
            }
            checked_bins.insert(key, value);
        }
        self.agent_bins = checked_bins;
        // The daemon binds this address as given; one it cannot parse — most
        // often with a port on it — is the same as none.
        if let Some(bind) = &self.ws_bind {
            if bind.parse::<std::net::IpAddr>().is_err() {
                eprintln!(
                    "codeconnect: ws_bind {bind:?} is not an IP address; ignoring it \
                     (give the bare address; ws_port sets the port)"
                );
                self.ws_bind = None;
            }
        }
        self.max_payload_bytes = self.max_payload_bytes.clamp(4 * 1024, 8 * 1024 * 1024);
        // A pairing code is a weak secret whose safety comes from its lifetime;
        // an hour-long "temporary" code is a standing invitation.
        self.pairing_ttl_secs = self.pairing_ttl_secs.clamp(30, 3_600);
        // Zero is meaningful — it disables the sweep — so only a non-zero value
        // is clamped.
        if self.liveness_sweep_secs != 0 {
            self.liveness_sweep_secs = self.liveness_sweep_secs.clamp(10, 86_400);
        }
        self.diff_max_bytes = self.diff_max_bytes.clamp(1024, 8 * 1024 * 1024);
        self.diff_timeout_ms = self.diff_timeout_ms.clamp(500, 120_000);
        self.cert_refresh_days = self.cert_refresh_days.clamp(1, 80);
        // A cap below a few KB would rotate away the startup banner that says
        // why the daemon is unhappy — the single most useful thing in the file.
        self.log_max_bytes = self.log_max_bytes.clamp(64 * 1024, 1024 * 1024 * 1024);
        self.log_rotate_secs = self.log_rotate_secs.clamp(10, 86_400);
        // A cap of zero would refuse every connection and leave the operator
        // with a daemon that starts, logs nothing unusual, and answers nobody.
        // The upper bounds keep a typo from restoring the unbounded behaviour
        // these exist to remove.
        self.ws_max_connections = self.ws_max_connections.clamp(1, 4_096);
        self.ws_max_per_peer = self.ws_max_per_peer.clamp(1, self.ws_max_connections);
        self.ipc_max_connections = self.ipc_max_connections.clamp(1, 4_096);
        self.ipc_write_queue = self.ipc_write_queue.clamp(8, 65_536);
        // Zero is meaningful here — it disables the limiter — so only the top
        // is clamped.
        self.pairing_max_attempts = self.pairing_max_attempts.min(10_000);
        self.pairing_window_secs = self.pairing_window_secs.clamp(1, 86_400);
        self
    }
}

#[cfg(test)]
mod tests {
    /// Every key the config knows is accepted; a misspelled one is named, and
    /// only it. So is an `apns` block, which no setting ever read: the APNs
    /// settings are the top-level `apns_*` keys.
    #[test]
    fn a_setting_the_config_does_not_have_is_named() {
        let known = serde_json::to_value(super::Config::default()).unwrap();
        let everything = known.clone();
        assert!(super::unknown_settings(&everything, &known).is_empty());
        let given: serde_json::Value = serde_json::from_str(
            r#"{"ws_bnd": "192.168.1.5", "ws_allow_plaintext": true,
                "apns": {"key_id": "X"}, "claude_bin": null}"#,
        )
        .unwrap();
        assert_eq!(
            super::unknown_settings(&given, &known),
            vec!["apns".to_string(), "ws_bnd".to_string()]
        );
    }

    /// **An `apns` block no longer costs the file its settings.** It was a
    /// field nothing read, and a `null` or a mistyped value in it failed the
    /// whole file, so every setting fell back to its default. Now it is a key
    /// with no setting like any other: named, ignored, and the rest applies.
    #[test]
    fn an_apns_block_is_named_and_the_rest_of_the_file_applies() {
        let known = serde_json::to_value(super::Config::default()).unwrap();
        for apns in ["null", r#""x""#, r#"{"production": "yes"}"#] {
            let raw = format!(r#"{{"ws_allow_plaintext": true, "apns": {apns}}}"#);
            let config: super::Config = serde_json::from_str(&raw).expect(&raw);
            assert!(config.ws_allow_plaintext, "{raw}");
            let given: serde_json::Value = serde_json::from_str(&raw).unwrap();
            assert_eq!(
                super::unknown_settings(&given, &known),
                vec!["apns".to_string()]
            );
        }
    }

    /// An address with a port, or a name, is not something the daemon can bind:
    /// it is dropped, as an absent `ws_bind` is; addresses of either family stay.
    #[test]
    fn a_ws_bind_that_is_not_an_ip_address_is_dropped() {
        for given in ["192.168.1.5:8787", "mac.local", ""] {
            let config = super::Config {
                ws_bind: Some(given.into()),
                ..super::Config::default()
            };
            assert_eq!(config.sanitised().ws_bind, None, "{given:?}");
        }
        for given in ["192.168.1.5", "::1", "fd7a:115c:a1e0::1"] {
            let config = super::Config {
                ws_bind: Some(given.into()),
                ..super::Config::default()
            };
            assert_eq!(config.sanitised().ws_bind.as_deref(), Some(given));
        }
    }

    use super::*;

    /// `tailscale_bin` decides where `tailscale` is. A configured path that exists is
    /// that path; one that does not exist is no tailscale and the only candidate, so
    /// nothing falls back to this computer's own; unset is the known locations. Nothing
    /// here runs a tailscale.
    #[test]
    fn a_configured_tailscale_is_the_only_one() {
        let present = std::env::current_exe().unwrap();
        let configured = |path: &str| Config {
            tailscale_bin: Some(path.into()),
            ..Config::default()
        };
        let found = configured(present.to_str().unwrap());
        assert_eq!(found.tailscale_bin(), Some(present.clone()));
        assert_eq!(found.tailscale_candidates(), vec![present]);
        let missing = configured("/nonexistent/tailscale");
        assert_eq!(missing.tailscale_bin(), None);
        assert_eq!(
            missing.tailscale_candidates(),
            vec![std::path::PathBuf::from("/nonexistent/tailscale")]
        );
        #[cfg(not(feature = "test-launchd-label"))]
        assert_eq!(
            Config::default().tailscale_candidates(),
            TAILSCALE_LOCATIONS
                .iter()
                .map(std::path::PathBuf::from)
                .collect::<Vec<_>>()
        );
    }

    /// **A rig build reads no tailscale it was not given.** With `tailscale_bin` unset it
    /// has no candidates at all, so its daemon finds no tailnet, lists no computers to its
    /// app and its Mail reaches none: the owner's real Tailscale, at a known location on
    /// this computer, is never asked. Named, a stand-in is still the one it reads.
    /// Must-fail: give the rig build the known locations again.
    #[cfg(feature = "test-launchd-label")]
    #[test]
    fn a_rig_build_reads_no_tailscale_it_was_not_given() {
        assert_eq!(
            Config::default().tailscale_candidates(),
            Vec::<std::path::PathBuf>::new()
        );
        assert_eq!(Config::default().tailscale_bin(), None);
        let present = std::env::current_exe().unwrap();
        let named = Config {
            tailscale_bin: Some(present.to_str().unwrap().into()),
            ..Config::default()
        };
        assert_eq!(named.tailscale_bin(), Some(present));
    }

    /// The WebSocket listeners, each with its own `ws_max_connections`: the
    /// tailnet address and loopback.
    const WS_LISTENERS: usize = 2;
    /// Descriptors the daemon needs for itself: five SQLite connections plus
    /// their WAL and SHM handles, the listeners and the log files. Rounded up
    /// generously — being wrong in this direction costs a refused connection, and
    /// being wrong in the other costs the local socket.
    const DAEMON_OVERHEAD: usize = 64;

    #[test]
    fn the_connection_caps_fit_inside_the_descriptor_budget() {
        // The caps exist to protect a *shared* file-descriptor budget: the
        // tailnet listener and the local IPC socket draw on the same one, and
        // exhausting it from the network side takes the local socket down with it.
        // Caps whose sum exceeds the budget do not protect it — they are two
        // numbers that happen to be finite. This is the arithmetic that makes
        // them a bound, written down so raising one is a decision rather than
        // an accident.
        let config = Config::default();
        let budget = crate::fdlimit::TARGET as usize;
        let total =
            WS_LISTENERS * config.ws_max_connections + config.ipc_max_connections + DAEMON_OVERHEAD;
        assert!(
            total <= budget,
            "{WS_LISTENERS} × ws {} + ipc {} + {DAEMON_OVERHEAD} overhead = {total}, past the \
             {budget} descriptors ccd raises its limit to",
            config.ws_max_connections,
            config.ipc_max_connections,
        );
        // The local socket must never be the side that starves: the CLI and each
        // run's mail server reach the daemon through it.
        assert!(
            config.ipc_max_connections > config.ws_max_connections,
            "the local side must have the larger share"
        );
        // A per-peer share that equals the global cap is not a share at all.
        assert!(
            config.ws_max_per_peer < config.ws_max_connections,
            "one peer must never be able to take every slot"
        );
        // …and one generous enough for a legitimate burst. The soak harness's
        // answer storm opens twenty sockets at once on purpose, and every
        // loopback client shares one peer address.
        assert!(
            config.ws_max_per_peer >= 20,
            "a per-peer cap of {} refuses a legitimate concurrent burst",
            config.ws_max_per_peer
        );
    }

    #[test]
    fn a_per_peer_cap_above_the_global_one_is_clamped_down() {
        let config: Config =
            serde_json::from_str(r#"{"ws_max_connections": 10, "ws_max_per_peer": 9999}"#).unwrap();
        let config = config.sanitised();
        assert_eq!(config.ws_max_connections, 10);
        assert_eq!(
            config.ws_max_per_peer, 10,
            "a per-peer cap cannot exceed the global one"
        );
    }

    #[test]
    fn a_zero_connection_cap_is_raised_rather_than_refusing_everybody() {
        // A daemon that starts, logs nothing unusual and answers nobody is the
        // worst possible reading of a typo.
        let config: Config = serde_json::from_str(
            r#"{"ws_max_connections": 0, "ipc_max_connections": 0, "ipc_write_queue": 0}"#,
        )
        .unwrap();
        let config = config.sanitised();
        assert!(config.ws_max_connections >= 1);
        assert!(config.ipc_max_connections >= 1);
        assert!(config.ipc_write_queue >= 8);
    }

    #[test]
    fn a_zero_pairing_limit_means_disabled_and_survives_sanitising() {
        // Unlike the connection caps, zero is *meaningful* here — it turns the
        // limiter off — so it must not be clamped up to one, which would be the
        // tightest possible limit rather than none.
        let config: Config = serde_json::from_str(r#"{"pairing_max_attempts": 0}"#).unwrap();
        assert_eq!(config.sanitised().pairing_max_attempts, 0);
    }

    #[test]
    fn partial_config_keeps_other_defaults() {
        let config: Config = serde_json::from_str(r#"{"ws_port": 9999}"#).unwrap();
        assert_eq!(config.ws_port, 9999);
        assert_eq!(config.max_payload_bytes, default_max_payload_bytes());
    }

    #[test]
    fn defaults_are_on_but_never_lock_anyone_out() {
        let config = Config::default();
        assert!(config.tls, "TLS is attempted by default");
        assert!(
            !config.tls_required,
            "plaintext must keep working until the operator opts out"
        );
        assert_eq!(config.pairing_ttl_secs, 300);
        assert_eq!(config.diff_max_bytes, 512 * 1024);
    }

    #[test]
    fn an_older_config_file_still_loads_and_gets_defaults() {
        // The one property that matters for an in-place upgrade: a config file
        // written before these fields existed must not lose behaviour or fail
        // to parse.
        let config: Config = serde_json::from_str(
            r#"{"ws_port":8787,"hold_ms":0,"gate_hook":"PermissionRequest","tmux_status":false}"#,
        )
        .unwrap();
        let config = config.sanitised();
        assert_eq!(config.ws_port, 8787);
        assert!(config.tls);
        assert_eq!(config.pairing_ttl_secs, 300);
    }

    #[test]
    fn a_pairing_ttl_that_defeats_the_point_is_clamped() {
        let config: Config = serde_json::from_str(r#"{"pairing_ttl_secs": 86400}"#).unwrap();
        assert_eq!(config.sanitised().pairing_ttl_secs, 3_600);
        let config: Config = serde_json::from_str(r#"{"pairing_ttl_secs": 0}"#).unwrap();
        assert_eq!(config.sanitised().pairing_ttl_secs, 30);
    }

    #[test]
    fn tls_can_be_turned_off_entirely() {
        let config: Config = serde_json::from_str(r#"{"tls": false}"#).unwrap();
        assert!(!config.sanitised().tls);
    }

    #[test]
    fn the_loopback_listener_is_on_by_default_and_can_be_turned_off() {
        // On by default because a local tool being unable to reach the daemon
        // on the same machine is a support problem with no visible cause; off
        // is one line for anyone who wants only the tailnet.
        assert!(Config::default().ws_loopback);
        let config: Config = serde_json::from_str(r#"{"ws_loopback": false}"#).unwrap();
        assert!(!config.ws_loopback);
        // A config file written before the field existed keeps the default.
        let config: Config = serde_json::from_str(r#"{"ws_port": 8787}"#).unwrap();
        assert!(config.ws_loopback);
    }

    #[test]
    fn plaintext_on_a_chosen_address_is_refused_until_it_is_asked_for() {
        // Fail-closed by default: an operator who has said nothing about their
        // network is not asking for the bearer token to cross it in the clear.
        assert!(!Config::default().ws_allow_plaintext);
        let config: Config = serde_json::from_str(r#"{"ws_allow_plaintext": true}"#).unwrap();
        assert!(config.ws_allow_plaintext);
        // The upgrade case this exists for: a config file written before the
        // field existed keeps the default, so nobody opts in by accident.
        let config: Config = serde_json::from_str(r#"{"ws_bind": "192.168.1.20"}"#).unwrap();
        assert!(!config.ws_allow_plaintext);
        assert_eq!(config.ws_bind.as_deref(), Some("192.168.1.20"));
    }

    #[test]
    fn log_rotation_defaults_are_bounded_and_absurd_values_are_clamped() {
        let config = Config::default();
        assert_eq!(config.log_max_bytes, 8 * 1024 * 1024);
        assert_eq!(config.log_rotate_secs, 300);

        // Zero would rotate on every tick and throw away the startup banner —
        // the one part of the log that explains a daemon that will not work.
        let config: Config =
            serde_json::from_str(r#"{"log_max_bytes":0,"log_rotate_secs":0}"#).unwrap();
        let config = config.sanitised();
        assert_eq!(config.log_max_bytes, 64 * 1024);
        assert_eq!(config.log_rotate_secs, 10);
    }

    #[test]
    fn agent_bins_precedence_null_tolerance_and_fail_closed_validation() {
        use crate::agent::AgentKind;

        // Null map and null values do not break config.json deserialization.
        let cfg_null_map: Config =
            serde_json::from_str(r#"{"ws_port": 9999, "agent_bins": null}"#).unwrap();
        assert_eq!(cfg_null_map.ws_port, 9999);
        assert!(cfg_null_map.agent_bins.is_empty());

        let cfg_null_entry = serde_json::from_str::<Config>(
            r#"{"agy_bin": "/opt/agy", "agent_bins": {"antigravity": null, "claude": "/opt/claude"}}"#,
        )
        .unwrap()
        .sanitised();
        assert_eq!(
            cfg_null_entry.agent_bin(&AgentKind::Claude),
            Some("/opt/claude")
        );
        assert!(cfg_null_entry.has_explicit_agent_bin(&AgentKind::Claude));
        assert_eq!(
            cfg_null_entry.agent_bin(&AgentKind::ANTIGRAVITY),
            Some("/opt/agy")
        );
        assert!(!cfg_null_entry.has_explicit_agent_bin(&AgentKind::ANTIGRAVITY));

        // Precedence: valid agent_bins entry overrides legacy flat field.
        let cfg_override = serde_json::from_str::<Config>(
            r#"{"agy_bin": "/legacy/agy", "agent_bins": {"antigravity": "/override/agy"}}"#,
        )
        .unwrap()
        .sanitised();
        assert_eq!(
            cfg_override.agent_bin(&AgentKind::ANTIGRAVITY),
            Some("/override/agy")
        );

        // Fail-closed: malformed explicit agent_bins values return None (never falling back to
        // legacy flat fields) while keeping has_explicit_agent_bin == true.
        for bad in [
            "",
            "relative/agy",
            "/",
            "/opt/bin/",
            "/opt/../bin/agy",
            "/opt/agy\0evil",
            "/opt/agy\nevil",
            "/opt/agy\revil",
        ] {
            let mut cfg = Config {
                agy_bin: Some("/legacy/agy".into()),
                ..Config::default()
            };
            cfg.agent_bins.insert("antigravity".into(), bad.into());
            // Works both before and after sanitised().
            assert!(
                cfg.has_explicit_agent_bin(&AgentKind::ANTIGRAVITY),
                "{bad:?}"
            );
            assert_eq!(cfg.agent_bin(&AgentKind::ANTIGRAVITY), None, "{bad:?}");
            let cfg = cfg.sanitised();
            assert!(
                cfg.has_explicit_agent_bin(&AgentKind::ANTIGRAVITY),
                "{bad:?}"
            );
            assert_eq!(cfg.agent_bin(&AgentKind::ANTIGRAVITY), None, "{bad:?}");
        }

        // Unknown agent keys in agent_bins are dropped by sanitised().
        let cfg_unknown = serde_json::from_str::<Config>(
            r#"{"agent_bins": {"not-an-agent": "/usr/bin/foo", "claude": "/opt/claude"}}"#,
        )
        .unwrap()
        .sanitised();
        assert!(!cfg_unknown.agent_bins.contains_key("not-an-agent"));
        assert_eq!(
            cfg_unknown.agent_bin(&AgentKind::Claude),
            Some("/opt/claude")
        );
    }
}
