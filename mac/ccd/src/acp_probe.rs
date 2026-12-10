//! Provider-agnostic ACP binary resolution, version checks, trust preflight, and at-rest
//! availability/model probing for `ccd`.
//!
//! Every rule here is driven strictly by [`AcpSpec`] (zero hardcoded provider branches):
//!   * Binary lookup fails closed on an explicit `config.json` path (no silent fallback to
//!     `PATH`); otherwise it searches every alias in `spec.binary_aliases` along a single
//!     pre-fetched login-shell `PATH`, then `spec.home_install_dirs` under `$HOME` and
//!     standard Homebrew/local fallbacks.
//!   * Version verification runs `spec.version_args` (e.g. `--version` or `acp --version`)
//!     under `spec.scrub_env` + `spec.static_env` via `/usr/bin/env` + `/bin/sh -c 'exec "$@"'`
//!     with sentinel isolation (ignoring login-shell startup banners), bounded stdout/stderr
//!     capture, forward semver scanning, and SemVer pre-release ordering.
//!   * Trust preflight enforces [`NotTrustedPolicy::RefuseUntrusted`] before spawning.
//!   * Availability probing honors [`ModelDiscoverySpec`]: the provider's own listing command, or
//!     its ACP `initialize` (and one session opened and closed at once), says the models at rest;
//!     `LiveSessionOnly` spawns nothing, and the models come from sessions already run.

use std::collections::HashMap;
use std::ffi::{OsStr, OsString};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;

use protocol::acp::common::{default_extract_menus, menu_models};
use protocol::acp::spec::{AcpSpec, ModelDiscoverySpec, NotTrustedPolicy};
use protocol::acp::AcpProvider;
use protocol::agent::AgentKind;
use protocol::host::Trust;
use protocol::ws::{AgentAvailability, AgentModel, StartFailure, StartSessionResult};
use tokio::io::{AsyncRead, AsyncReadExt};

use crate::start_session::{
    agent_command, agy_offer, end_agent, home_in, login_shell_path, missing,
    not_installed_in_tests, path_hits, startable, this_computer, AcpChild, KnownAgents,
    PROBE_TIMEOUT,
};

/// Upper bound on bytes read from each stream (`stdout`, `stderr`) during `version_check` (256 KiB).
const MAX_VERSION_OUTPUT_BYTES: usize = 256 * 1024;
/// Sentinel printed to stdout and stderr right before exec'ing the target CLI in `version_check`
/// so login-shell startup banners (e.g. `nvm use`) are discarded before semver parsing.
const VERSION_SENTINEL: &str = "__CC_ACP_VERSION_BEGIN__";

/// Parsed SemVer triple + pre-release flag + display string.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct ParsedVersion {
    pub(crate) number: (u32, u32, u32),
    pub(crate) is_prerelease: bool,
    pub(crate) raw: String,
}

impl ParsedVersion {
    /// SemVer 2.0.0 §11.3: a pre-release `X.Y.Z-alpha` is strictly lower than release `X.Y.Z`,
    /// whereas build metadata `X.Y.Z+build` does not lower precedence.
    pub(crate) fn meets_floor(&self, floor: (u32, u32, u32)) -> bool {
        self.number > floor || (self.number == floor && !self.is_prerelease)
    }
}

/// Select the applicable minimum version floor from `floors` (ordered by ascending major version):
/// the last floor with `floor.major <= version.major`, or the first floor for older majors.
pub(crate) fn minimum_floor_for(
    version: (u32, u32, u32),
    floors: &[(u32, u32, u32)],
) -> Option<(u32, u32, u32)> {
    floors
        .iter()
        .rev()
        .find(|&&(maj, _, _)| maj <= version.0)
        .or_else(|| floors.first())
        .copied()
}

/// Resolve the runnable binary for an ACP provider using a pre-fetched login-shell `PATH` and
/// optional pre-resolved `launcher` path (avoiding repeated `current_exe`/`canonicalize` syscalls
/// across a multi-agent probe wave).
///
/// When `configured` is explicitly set (`Some`), fails closed on that exact path without
/// falling back to `PATH` or default install locations.
pub(crate) fn binary_path_in(
    spec: &AcpSpec,
    environment: &HashMap<OsString, OsString>,
    configured: Option<&str>,
    login_path: Option<&str>,
    launcher: Option<&Path>,
) -> Option<PathBuf> {
    let owned_launcher = launcher
        .is_none()
        .then(|| crate::state::codex_launcher().ok())
        .flatten();
    let launcher_ref = launcher.or(owned_launcher.as_deref());
    if let Some(explicit) = configured {
        return protocol::claude_bin::first_runnable(vec![PathBuf::from(explicit)], launcher_ref);
    }
    let home = home_in(environment);
    let mut candidates: Vec<PathBuf> = Vec::new();
    for alias in spec.binary_aliases {
        candidates.extend(path_hits(login_path, &home, alias));
    }
    for dir in spec.home_install_dirs {
        for alias in spec.binary_aliases {
            candidates.push(home.join(dir).join(alias));
        }
    }
    for system_dir in ["/opt/homebrew/bin", "/usr/local/bin"] {
        for alias in spec.binary_aliases {
            candidates.push(Path::new(system_dir).join(alias));
        }
    }
    protocol::claude_bin::first_runnable(not_installed_in_tests(candidates, None), launcher_ref)
}

/// Resolve the runnable binary for an ACP provider by fetching the login-shell `PATH` once.
pub(crate) async fn binary_path(
    spec: &AcpSpec,
    environment: &HashMap<OsString, OsString>,
    configured: Option<&str>,
) -> Option<PathBuf> {
    if configured.is_some() {
        return binary_path_in(spec, environment, configured, None, None);
    }
    let login_path = login_shell_path(environment).await;
    binary_path_in(spec, environment, configured, login_path.as_deref(), None)
}

/// Enforce [`AcpSpec::not_trusted_policy`]. Must be checked both before worktree creation and
/// again if `run_folder` lowers `trust` to [`Trust::NotTrusted`], as well as on relaunch.
pub(crate) fn check_trust(spec: &AcpSpec, trust: Trust) -> Result<(), (StartFailure, String)> {
    if trust == Trust::NotTrusted && spec.not_trusted_policy == NotTrustedPolicy::RefuseUntrusted {
        return Err((
            StartFailure::LaunchFailed,
            format!(
                "{} cannot run in an untrusted folder because it may load repository-local \
                 tools or configuration. Trust the folder first to start {}.",
                spec.product_name, spec.product_name
            ),
        ));
    }
    Ok(())
}

/// Verify the CLI version at `path` against `spec.min_versions` using `spec.version_args`,
/// consulting and populating [`KnownAgents`]'s `(path, size, mtime)`-keyed parsed-version cache when
/// given, so starts and availability probes avoid spawning login shells for unchanged binaries.
/// Returns the version read, or `Ok(None)` at once (no spawn) when `spec.min_versions` is empty. Transient
/// unread/timeout failures are never cached. On `account` the CLI runs in the account's home, as each of its runs
/// does: Hermes, asked outside one, runs on the person's own `~/.hermes` and installs its default plugins there.
pub(crate) async fn version_check_cached(
    spec: &AcpSpec,
    known: Option<&KnownAgents>,
    account: Option<&crate::accounts::AccountEnv>,
    environment: &HashMap<OsString, OsString>,
    path: &Path,
) -> Result<Option<ParsedVersion>, (StartFailure, String)> {
    if spec.min_versions.is_empty() {
        return Ok(None);
    }
    let agent = AgentKind::Acp(spec.provider);
    let fingerprint = known.map(|_| binary_fingerprint(path, None));
    let parsed = if let (Some(k), Some(fp)) = (known, fingerprint.as_deref()) {
        if let Some(cached) = k.cached_version(&agent, fp) {
            cached
        } else {
            let fresh = read_cli_version(spec, account, environment, path).await?;
            k.keep_version(&agent, fp, fresh.clone());
            fresh
        }
    } else {
        read_cli_version(spec, account, environment, path).await?
    };

    if let Some(floor) = minimum_floor_for(parsed.number, spec.min_versions) {
        if !parsed.meets_floor(floor) {
            let (major, minor, patch) = floor;
            return Err((
                StartFailure::LaunchFailed,
                format!(
                    "{} {} on {} is older than {major}.{minor}.{patch}, the oldest \
                     CodeConnect works with.",
                    spec.product_name,
                    parsed.raw,
                    this_computer()
                ),
            ));
        }
    }
    Ok(Some(parsed))
}

async fn read_cli_version(
    spec: &AcpSpec,
    account: Option<&crate::accounts::AccountEnv>,
    environment: &HashMap<OsString, OsString>,
    path: &Path,
) -> Result<ParsedVersion, (StartFailure, String)> {
    let unread = || {
        crate::log_warn!(
            "{} at {} did not report its version",
            spec.product_name,
            path.display()
        );
        (
            StartFailure::LaunchFailed,
            format!(
                "{} on {} didn’t report its version.",
                spec.product_name,
                this_computer()
            ),
        )
    };
    let extra: Vec<OsString> = spec.version_args.iter().map(OsString::from).collect();
    // A provider may make its folders on any run, as OpenCode makes its data, state, cache and config folders when its
    // version is asked: its XDG folders are a throwaway one of ccd's, removed afterwards, never the person's own.
    let throwaway = protocol::root_dir()
        .join("throwaway")
        .join(protocol::uid::new().map_err(|_| unread())?);
    protocol::fsperm::private_dir(&throwaway).map_err(|_| unread())?;
    let folders = [
        ("XDG_DATA_HOME", "data"),
        ("XDG_STATE_HOME", "state"),
        ("XDG_CACHE_HOME", "cache"),
        ("XDG_CONFIG_HOME", "config"),
    ]
    .map(|(name, folder)| {
        let mut set = OsString::from(format!("{name}="));
        set.push(throwaway.join(folder));
        set
    });
    let mut command = scrubbed_agent_command(
        spec,
        environment,
        account,
        path,
        &extra,
        &folders,
        Some(VERSION_SENTINEL),
    );
    command
        .current_dir(home_in(environment))
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let said = bounded_agent_output(command, PROBE_TIMEOUT, MAX_VERSION_OUTPUT_BYTES).await;
    let _ = std::fs::remove_dir_all(&throwaway);
    let said = said
        .filter(|output| output.status.success())
        .ok_or_else(unread)?;
    let stdout = String::from_utf8_lossy(&said.stdout);
    let stderr = String::from_utf8_lossy(&said.stderr);
    after_sentinel(&stdout, VERSION_SENTINEL)
        .and_then(parse_semver_in)
        .or_else(|| after_sentinel(&stderr, VERSION_SENTINEL).and_then(parse_semver_in))
        .ok_or_else(unread)
}

/// Resolve and version-check an ACP provider binary without yet evaluating folder trust
/// (used by `relaunch`, which computes lowered folder trust after reading the saved run row).
pub(crate) async fn preflight_binary_and_version(
    provider: AcpProvider,
    known: &KnownAgents,
    account: Option<&crate::accounts::AccountEnv>,
    environment: &HashMap<OsString, OsString>,
    configured: Option<&str>,
) -> Result<PathBuf, (StartFailure, String)> {
    let spec = provider.spec();
    let agent = AgentKind::Acp(provider);
    let path = binary_path(spec, environment, configured)
        .await
        .ok_or_else(|| missing(&agent))?;
    version_check_cached(spec, Some(known), account, environment, &path).await?;
    Ok(path)
}

/// Full start preflight for an ACP provider: trust policy, binary resolution, and version floor.
pub(crate) async fn preflight(
    provider: AcpProvider,
    known: &KnownAgents,
    account: Option<&crate::accounts::AccountEnv>,
    environment: &HashMap<OsString, OsString>,
    configured: Option<&str>,
    trust: Trust,
) -> Result<PathBuf, StartSessionResult> {
    let spec = provider.spec();
    if let Err((reason, detail)) = check_trust(spec, trust) {
        return Err(StartSessionResult::Failed { reason, detail });
    }
    preflight_binary_and_version(provider, known, account, environment, configured)
        .await
        .map_err(|(reason, detail)| StartSessionResult::Failed { reason, detail })
}

/// Probe availability and optional at-rest model list for an ACP provider using a pre-fetched
/// login-shell `PATH` and optional pre-resolved launcher path. Without `discover`, no provider is started to list
/// its models: the list is what an earlier probe kept, or none.
#[allow(clippy::too_many_arguments)]
pub(crate) async fn probe_availability(
    provider: AcpProvider,
    known: &KnownAgents,
    environment: &HashMap<OsString, OsString>,
    account: Option<&crate::accounts::AccountEnv>,
    configured: Option<&str>,
    login_path: Option<&str>,
    launcher: Option<&Path>,
    discover: bool,
) -> AgentAvailability {
    let spec = provider.spec();
    let agent = AgentKind::Acp(provider);
    let unavailable = |detail: String| AgentAvailability {
        agent: agent.clone(),
        available: false,
        detail: Some(detail),
        models: Vec::new(),
        signed_in: None,
        modes: Vec::new(),
    };
    let Some(path) = binary_path_in(spec, environment, configured, login_path, launcher) else {
        return unavailable(missing(&agent).1);
    };
    let version = match version_check_cached(spec, Some(known), account, environment, &path).await {
        Ok(version) => version,
        Err((_, detail)) => return unavailable(detail),
    };
    match spec.model_discovery {
        ModelDiscoverySpec::AntigravityOffer => {
            let offer = agy_offer(known, environment, &path, account)
                .await
                .unwrap_or_default();
            startable(&agent, offer.signed_in, offer.models, &this_computer())
        }
        ModelDiscoverySpec::Cli { .. } | ModelDiscoverySpec::Acp { .. } => {
            let major = version.map(|version| version.number.0);
            let models =
                discovered_models(spec, known, environment, &path, account, major, discover).await;
            startable(&agent, None, models, &this_computer())
        }
        ModelDiscoverySpec::File { name, parse } => {
            let models = account
                .and_then(|account| {
                    protocol::fsperm::private_json(&account.folder().join(name)).ok()
                })
                .map(|file| parse(&file))
                .unwrap_or_default();
            startable(&agent, None, models, &this_computer())
        }
        ModelDiscoverySpec::LiveSessionOnly => {
            startable(&agent, None, Vec::new(), &this_computer())
        }
    }
}

/// How long a provider's own model listing, or its ACP opening, may take.
const DISCOVERY_TIMEOUT: Duration = Duration::from_secs(20);
/// Upper bound on bytes read from a provider's model listing (4 MiB).
const MAX_MODELS_OUTPUT_BYTES: usize = 4 * 1024 * 1024;
/// Printed before a provider's model listing, as [`VERSION_SENTINEL`] is before its version.
const MODELS_SENTINEL: &str = "__CC_ACP_MODELS_BEGIN__";

/// The models `spec` lists on `account` as its [`ModelDiscoverySpec`] says: asked only of an account the provider says
/// is signed in, and kept for the binary and the account ([`KnownAgents::listed`]), a list for hours and no list for
/// a minute. A provider's own command is the one of its `major` version; with no version read, none is run.
async fn discovered_models(
    spec: &AcpSpec,
    known: &KnownAgents,
    environment: &HashMap<OsString, OsString>,
    path: &Path,
    account: Option<&crate::accounts::AccountEnv>,
    major: Option<u32>,
    discover: bool,
) -> Vec<AgentModel> {
    let Some(account) = account else {
        return Vec::new();
    };
    let agent = AgentKind::Acp(spec.provider);
    let version = binary_fingerprint(path, None);
    if let Some(kept) = known.listed(&agent, account, &version) {
        return kept;
    }
    if !discover {
        return Vec::new();
    }
    let signed_in = crate::accounts::provider_signed_in(environment, account, Some(path), spec)
        .await
        == Some(true);
    let models = match spec.model_discovery {
        _ if !signed_in => Vec::new(),
        ModelDiscoverySpec::Cli { args, parse } => match major {
            Some(major) => cli_models(spec, environment, path, account, &args(major), parse).await,
            None => Vec::new(),
        },
        ModelDiscoverySpec::Acp { .. } => acp_models(spec, environment, path, account).await,
        ModelDiscoverySpec::LiveSessionOnly
        | ModelDiscoverySpec::AntigravityOffer
        | ModelDiscoverySpec::File { .. } => Vec::new(),
    };
    let models = crate::accounts::account_models(&agent, account, models);
    known.keep_listed(&agent, account, &version, models.clone());
    models
}

/// The models the provider's own command prints, run in `account`'s home.
async fn cli_models(
    spec: &AcpSpec,
    environment: &HashMap<OsString, OsString>,
    path: &Path,
    account: &crate::accounts::AccountEnv,
    args: &[&str],
    parse: fn(&str) -> Vec<AgentModel>,
) -> Vec<AgentModel> {
    let args: Vec<OsString> = args.iter().map(OsString::from).collect();
    let mut command = scrubbed_agent_command(
        spec,
        environment,
        Some(account),
        path,
        &args,
        &[],
        Some(MODELS_SENTINEL),
    );
    command
        .current_dir(home_in(environment))
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    bounded_agent_output(command, DISCOVERY_TIMEOUT, MAX_MODELS_OUTPUT_BYTES)
        .await
        .filter(|output| output.status.success())
        .and_then(|output| {
            let stdout = String::from_utf8_lossy(&output.stdout);
            after_sentinel(&stdout, MODELS_SENTINEL).map(parse)
        })
        .unwrap_or_default()
}

/// The provider's reply to `authenticate` by `method`, started in ACP mode with `args` on `account`; none when it
/// refused or did not answer in time.
pub(crate) async fn authenticated(
    spec: &AcpSpec,
    environment: &HashMap<OsString, OsString>,
    path: &Path,
    account: &crate::accounts::AccountEnv,
    args: &[&str],
    method: &str,
    then: &str,
) -> Option<(serde_json::Value, serde_json::Value)> {
    let args: Vec<OsString> = args.iter().map(OsString::from).collect();
    let command = scrubbed_agent_command(spec, environment, Some(account), path, &args, &[], None);
    let mut child = AcpChild::start(command, environment)?;
    let asked = async {
        child
            .call(
                "initialize",
                serde_json::json!({"protocolVersion": 1, "clientCapabilities": {}}),
            )
            .await?;
        let reply = child
            .call("authenticate", serde_json::json!({"methodId": method}))
            .await
            .filter(|reply| reply.get("error").is_none())?;
        let next = child
            .call(then, serde_json::json!({}))
            .await
            .unwrap_or_default();
        Some((reply, next))
    };
    let replies = tokio::time::timeout(DISCOVERY_TIMEOUT, asked)
        .await
        .ok()
        .flatten();
    child.end().await;
    replies
}

/// The models the provider offers over ACP on `account`: from `initialize` and from its `list_method`, or, with
/// `open_session`, from one `session/new` closed at once, read as a live session's are ([`AcpHooks::extract_menus`]).
async fn acp_models(
    spec: &AcpSpec,
    environment: &HashMap<OsString, OsString>,
    path: &Path,
    account: &crate::accounts::AccountEnv,
) -> Vec<AgentModel> {
    let ModelDiscoverySpec::Acp {
        args,
        list_method,
        open_session,
        residue,
    } = spec.model_discovery
    else {
        return Vec::new();
    };
    let args: Vec<OsString> = args.iter().map(OsString::from).collect();
    let command = scrubbed_agent_command(spec, environment, Some(account), path, &args, &[], None);
    let Some(mut child) = AcpChild::start(command, environment) else {
        return Vec::new();
    };
    let mut opened_session = None;
    let asked = async {
        let initialized = child
            .call(
                "initialize",
                serde_json::json!({"protocolVersion": 1, "clientCapabilities": {}}),
            )
            .await?;
        let mut opened = serde_json::Value::Null;
        if let Some(method) = list_method {
            let reply = child.call(method, serde_json::json!({})).await;
            opened = reply
                .map(|reply| reply["result"].clone())
                .unwrap_or_default();
        } else if open_session {
            let reply = child
                .call(
                    "session/new",
                    serde_json::json!({"cwd": home_in(environment), "mcpServers": []}),
                )
                .await?;
            if let Some(session) = reply["result"]["sessionId"].as_str() {
                opened_session = Some(session.to_owned());
                child
                    .call("session/close", serde_json::json!({"sessionId": session}))
                    .await?;
            }
            opened = reply["result"].clone();
        }
        let extract = spec.hooks.extract_menus.unwrap_or(default_extract_menus);
        Some(menu_models(
            &extract(&initialized["result"], &opened).models,
        ))
    };
    let models = tokio::time::timeout(DISCOVERY_TIMEOUT, asked)
        .await
        .ok()
        .flatten();
    child.end().await;
    if let Some(session) = opened_session {
        remove_residue(account.folder(), residue, &session);
    }
    models.unwrap_or_default()
}

/// Remove what the session `session`, opened to list models, left in the account's home: each of `residue`, a path
/// under it with `{session}` for the session's id. A session id that is not a plain name removes nothing.
fn remove_residue(home: &Path, residue: &[&str], session: &str) {
    if session.is_empty()
        || !session
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-')
    {
        return;
    }
    for pattern in residue {
        let path = home.join(pattern.replace("{session}", session));
        let _ = if path.is_dir() {
            std::fs::remove_dir_all(&path)
        } else {
            std::fs::remove_file(&path)
        };
    }
}

/// Build an [`agent_command`] for `spec` with `spec.scrub_env` removed both from `environment`
/// and post-login-shell via `/usr/bin/env -u`, and `spec.static_env` and `set` (`NAME=value` each) applied via
/// `/usr/bin/env`. On an `account`, the command runs in the account's home.
///
/// Always invokes the target binary through `/bin/sh -c 'exec "$@"'` after `/usr/bin/env` so a
/// binary path containing `=` or starting with `-` can never be misinterpreted by POSIX/BSD/GNU
/// `env(1)` as an environment assignment or flag. When `sentinel` is `Some(marker)`, prints the
/// marker line to both stdout and stderr immediately before `exec "$@"` so login-shell startup
/// output is unambiguously separated from the CLI's own output.
fn scrubbed_agent_command(
    spec: &AcpSpec,
    environment: &HashMap<OsString, OsString>,
    account: Option<&crate::accounts::AccountEnv>,
    path: &Path,
    extra_args: &[OsString],
    set: &[OsString],
    sentinel: Option<&str>,
) -> tokio::process::Command {
    let mut env_copy = environment.clone();
    for key in spec.scrub_env {
        env_copy.remove(OsStr::new(key));
    }
    let mut owned_args: Vec<OsString> = Vec::new();
    let needs_env = !spec.scrub_env.is_empty() || !spec.static_env.is_empty() || !set.is_empty();
    if needs_env {
        owned_args.push(OsString::from("/usr/bin/env"));
        // What the account sets (its home variable and the others its launch gives) is set before this runs, and is
        // the account's: it is not scrubbed.
        let own: Vec<String> = account
            .map(|account| account.argv())
            .into_iter()
            .flatten()
            .filter_map(|arg| Some(arg.to_str()?.split_once('=')?.0.to_owned()))
            .collect();
        for key in spec
            .scrub_env
            .iter()
            .filter(|key| !own.iter().any(|set| set == *key))
        {
            owned_args.push(OsString::from("-u"));
            owned_args.push(OsString::from(key));
        }
        for (k, v) in spec.static_env {
            owned_args.push(OsString::from(format!("{k}={v}")));
        }
        owned_args.extend(set.iter().cloned());
    }
    if let Some(marker) = sentinel {
        owned_args.push(OsString::from("/bin/sh"));
        owned_args.push(OsString::from("-c"));
        owned_args.push(OsString::from(
            "printf '%s\\n' \"$1\"; printf '%s\\n' \"$1\" >&2; shift; exec \"$@\"",
        ));
        owned_args.push(OsString::from("codeconnect-env"));
        owned_args.push(OsString::from(marker));
    } else if needs_env {
        owned_args.push(OsString::from("/bin/sh"));
        owned_args.push(OsString::from("-c"));
        owned_args.push(OsString::from("exec \"$@\""));
        owned_args.push(OsString::from("codeconnect-env"));
    }
    owned_args.push(path.as_os_str().to_os_string());
    owned_args.extend(extra_args.iter().cloned());
    let arg_refs: Vec<&OsStr> = owned_args.iter().map(OsString::as_os_str).collect();
    agent_command(&env_copy, account, &arg_refs)
}

/// Run `command` with a timeout and per-stream byte cap (`max_bytes`). Uses `tokio::try_join!` so
/// if either stream overflows `max_bytes`, the sibling reader is cancelled immediately and the
/// entire process group is terminated via [`end_agent`] without waiting for `wait`.
async fn bounded_agent_output(
    mut command: tokio::process::Command,
    wait: Duration,
    max_bytes: usize,
) -> Option<std::process::Output> {
    async fn read_capped<R: AsyncRead + Unpin>(
        pipe: Option<R>,
        max_bytes: usize,
    ) -> Result<Vec<u8>, ()> {
        let Some(pipe) = pipe else {
            return Ok(Vec::new());
        };
        let mut buf = Vec::new();
        let mut limited = pipe.take((max_bytes as u64).saturating_add(1));
        limited.read_to_end(&mut buf).await.map_err(|_| ())?;
        if buf.len() > max_bytes {
            return Err(());
        }
        Ok(buf)
    }

    let mut child = crate::spawn::spawn(&mut command).ok()?;
    let (stdout, stderr) = (child.stdout.take(), child.stderr.take());
    let ran = tokio::time::timeout(wait, async {
        let (stdout, stderr) = tokio::try_join!(
            read_capped(stdout, max_bytes),
            read_capped(stderr, max_bytes)
        )
        .ok()?;
        let status = child.wait().await.ok()?;
        Some(std::process::Output {
            status,
            stdout,
            stderr,
        })
    })
    .await;
    match ran {
        Ok(Some(output)) => Some(output),
        Ok(None) | Err(_) => {
            end_agent(&mut child).await;
            None
        }
    }
}

/// Stable cache fingerprint for a probed binary (path + size + mtime + reported version).
fn binary_fingerprint(path: &Path, version: Option<&str>) -> String {
    let meta = std::fs::metadata(path)
        .map(|meta| format!("{} {:?}", meta.len(), meta.modified().ok()))
        .unwrap_or_default();
    match version {
        Some(v) => format!("{} {meta} {v}", path.display()),
        None => format!("{} {meta}", path.display()),
    }
}

/// Return the slice strictly after the first exact `sentinel` line, discarding any earlier
/// login-shell startup banners.
pub(crate) fn after_sentinel<'a>(text: &'a str, sentinel: &str) -> Option<&'a str> {
    let mut offset = 0;
    for line in text.split_inclusive('\n') {
        let trimmed = line.trim_end_matches(['\r', '\n']);
        offset += line.len();
        if trimmed == sentinel {
            return Some(&text[offset..]);
        }
    }
    None
}

/// Extract the first semantic version `(major, minor, patch)` from CLI version output (scanning
/// forward so the CLI's own leading version line wins over trailing runtime/update lines).
pub(crate) fn parse_semver_in(text: &str) -> Option<ParsedVersion> {
    text.lines().find_map(|line| {
        line.split_whitespace().find_map(|word| {
            parse_semver_token(word)
                .or_else(|| {
                    word.rsplit_once('/').and_then(|(_, tail)| {
                        parse_semver_token(tail).or_else(|| {
                            tail.rsplit_once(':')
                                .and_then(|(_, t2)| parse_semver_token(t2))
                        })
                    })
                })
                .or_else(|| {
                    word.rsplit_once(':')
                        .and_then(|(_, tail)| parse_semver_token(tail))
                })
        })
    })
}

fn parse_semver_token(token: &str) -> Option<ParsedVersion> {
    let trimmed = token
        .trim_matches(|c: char| matches!(c, '(' | ')' | '[' | ']' | ',' | ';' | '"' | '\''))
        .trim_end_matches('.');
    let stripped = trimmed
        .strip_prefix('v')
        .or_else(|| trimmed.strip_prefix('V'))
        .unwrap_or(trimmed);
    let without_build = stripped
        .split_once('+')
        .map_or(stripped, |(before_build, _)| before_build);
    let (core, is_prerelease) = match without_build.split_once('-') {
        Some((head, pre)) if !pre.is_empty() => (head, true),
        Some(_) => return None,
        None => (without_build, false),
    };
    let mut parts = core.split('.');
    let major = parse_ascii_u32(parts.next()?)?;
    let minor = parse_ascii_u32(parts.next()?)?;
    let patch = parse_ascii_u32(parts.next()?)?;
    if parts.next().is_some() {
        return None;
    }
    Some(ParsedVersion {
        number: (major, minor, patch),
        is_prerelease,
        raw: stripped.to_string(),
    })
}

fn parse_ascii_u32(segment: &str) -> Option<u32> {
    if segment.is_empty() || !segment.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    segment.parse().ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    struct TestDir(PathBuf);

    impl TestDir {
        fn new(tag: &str) -> Self {
            let path = std::env::temp_dir().join(format!(
                "cc-acp-probe-{tag}-{}",
                protocol::uid::new().unwrap()
            ));
            std::fs::create_dir_all(&path).unwrap();
            Self(path)
        }

        fn path(&self) -> &Path {
            &self.0
        }
    }

    impl Drop for TestDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn make_executable(dir: &Path, name: &str, body: &str) -> PathBuf {
        let path = dir.join(name);
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent).unwrap();
        }
        std::fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
        let mut perms = std::fs::metadata(&path).unwrap().permissions();
        perms.set_mode(0o755);
        std::fs::set_permissions(&path, perms).unwrap();
        path
    }

    fn test_env(home: &Path) -> HashMap<OsString, OsString> {
        let mut env = HashMap::new();
        env.insert(OsString::from("HOME"), home.as_os_str().to_os_string());
        env.insert(OsString::from("SHELL"), OsString::from("/bin/sh"));
        env.insert(
            OsString::from("PATH"),
            OsString::from("/usr/bin:/bin:/usr/local/bin"),
        );
        env
    }

    fn base_test_spec() -> AcpSpec {
        let mut spec = AcpSpec::base(AcpProvider::Antigravity);
        spec.wire_name = "test-acp";
        spec.display_name = "TestACP";
        spec.product_name = "Test ACP";
        spec.binary_name = "test-acp";
        spec.binary_aliases = &["test-acp", "test-acp-alt"];
        spec.home_install_dirs = &[".test-acp/bin", ".local/bin"];
        spec
    }

    #[test]
    fn parse_semver_scans_forward_handles_delimiters_and_prerelease_ordering() {
        // Multi-line output: leading CLI version wins over trailing runtime/update version.
        let v = parse_semver_in("my-cli 0.4.0\nNode.js v22.11.0\nUpdate available: 0.9.0").unwrap();
        assert_eq!(v.number, (0, 4, 0));
        assert!(!v.is_prerelease);
        assert!(!v.meets_floor((0, 5, 0)));

        // Pre-release at floor is strictly below release floor; build metadata meets floor.
        let pre = parse_semver_in("hermes-acp v1.2.0-rc.1 (commit abc)").unwrap();
        assert_eq!(pre.number, (1, 2, 0));
        assert!(pre.is_prerelease);
        assert!(!pre.meets_floor((1, 2, 0)));
        assert!(pre.meets_floor((1, 1, 9)));

        let build = parse_semver_in("hermes-acp 1.2.0+build.5").unwrap();
        assert!(!build.is_prerelease);
        assert!(build.meets_floor((1, 2, 0)));

        // Combined slash + colon delimiter and trailing sentence period.
        assert_eq!(
            parse_semver_in("pkg/cli:2.0.10").unwrap().number,
            (2, 0, 10)
        );
        assert_eq!(
            parse_semver_in("running version 1.2.3.").unwrap().number,
            (1, 2, 3)
        );
        assert_eq!(parse_semver_in("no version here 1.2"), None);
    }

    #[test]
    fn binary_path_in_fails_closed_on_missing_configured_and_honors_alias_priority() {
        let tmp = TestDir::new("path");
        let home = tmp.path().join("home");
        let path_dir = tmp.path().join("bin");
        let env = test_env(&home);
        let spec = base_test_spec();

        // 1. Falls back to home_install_dirs when PATH has nothing.
        let installed = make_executable(&home.join(".test-acp/bin"), "test-acp-alt", "exit 0");
        assert_eq!(
            binary_path_in(&spec, &env, None, Some(path_dir.to_str().unwrap()), None),
            Some(installed)
        );

        // 2. PATH alias beats home_install_dirs, and primary alias beats secondary alias.
        let alt_on_path = make_executable(&path_dir, "test-acp-alt", "exit 0");
        assert_eq!(
            binary_path_in(&spec, &env, None, Some(path_dir.to_str().unwrap()), None),
            Some(alt_on_path)
        );
        let primary_on_path = make_executable(&path_dir, "test-acp", "exit 0");
        assert_eq!(
            binary_path_in(&spec, &env, None, Some(path_dir.to_str().unwrap()), None),
            Some(primary_on_path)
        );

        // 3. Explicit configured path beats PATH when runnable.
        let custom = make_executable(&tmp.path().join("custom"), "my-bin", "exit 0");
        assert_eq!(
            binary_path_in(
                &spec,
                &env,
                Some(custom.to_str().unwrap()),
                Some(path_dir.to_str().unwrap()),
                None,
            ),
            Some(custom)
        );

        // 4. Explicit configured path that is missing NEVER silently falls back to PATH.
        let missing_custom = tmp.path().join("custom/does-not-exist");
        assert_eq!(
            binary_path_in(
                &spec,
                &env,
                Some(missing_custom.to_str().unwrap()),
                Some(path_dir.to_str().unwrap()),
                None,
            ),
            None
        );
    }

    #[test]
    fn check_trust_refuses_untrusted_only_when_policy_is_refuse_untrusted() {
        let mut spec = base_test_spec();
        spec.not_trusted_policy = NotTrustedPolicy::RefuseUntrusted;
        assert!(check_trust(&spec, Trust::Trusted).is_ok());
        let err = check_trust(&spec, Trust::NotTrusted).unwrap_err();
        assert_eq!(err.0, StartFailure::LaunchFailed);
        assert!(err.1.contains("untrusted folder"), "{}", err.1);

        spec.not_trusted_policy = NotTrustedPolicy::Isolate {
            extra_args: &[],
            extra_env: &[],
        };
        assert!(check_trust(&spec, Trust::NotTrusted).is_ok());
    }

    #[test]
    fn minimum_floor_for_handles_multi_release_line_floors() {
        let floors = &[(1, 18, 31), (2, 0, 14)];
        assert_eq!(minimum_floor_for((0, 9, 0), floors), Some((1, 18, 31)));
        assert_eq!(minimum_floor_for((1, 18, 30), floors), Some((1, 18, 31)));
        assert_eq!(minimum_floor_for((1, 18, 31), floors), Some((1, 18, 31)));
        assert_eq!(minimum_floor_for((2, 0, 13), floors), Some((2, 0, 14)));
        assert_eq!(minimum_floor_for((2, 0, 14), floors), Some((2, 0, 14)));
        assert_eq!(minimum_floor_for((3, 0, 0), floors), Some((2, 0, 14)));
        assert_eq!(minimum_floor_for((1, 0, 0), &[]), None);
    }

    /// A Grok older than its floor runs its plugin hooks only after a reload, so `ls` and `touch` would run unasked: it
    /// is refused, by name.
    #[tokio::test]
    async fn grok_below_the_release_whose_hook_asks_is_refused() {
        let tmp = TestDir::new("grok-floor");
        let home = tmp.path().join("home");
        std::fs::create_dir_all(&home).unwrap();
        let env = test_env(&home);
        let spec = AcpProvider::Grok.spec();
        let old = make_executable(
            tmp.path(),
            "grok-old",
            "echo 'grok 1.0.41 (4220f3b224a6)'\n",
        );
        let err = version_check_cached(spec, None, None, &env, &old)
            .await
            .unwrap_err();
        assert!(err.1.contains("older than 1.0.42"), "{}", err.1);
        let current = make_executable(
            tmp.path(),
            "grok-current",
            "echo 'grok 1.0.98 (11c359439e88)'\n",
        );
        let ok = version_check_cached(spec, None, None, &env, &current)
            .await
            .unwrap();
        assert_eq!(ok.map(|v| v.raw).as_deref(), Some("1.0.98"));
    }

    /// Hermes asked its version writes to its home, its default plugins among it (0.23.6): on an account, that is the
    /// account's folder, never the person's own `~/.hermes`.
    #[tokio::test]
    async fn hermes_is_asked_its_version_in_the_accounts_home() {
        let tmp = TestDir::new("hermes-version-home");
        let home = tmp.path().join("home");
        std::fs::create_dir_all(&home).unwrap();
        let env = test_env(&home);
        let account = crate::accounts::AccountEnv::for_slot(
            &tmp.path().join("root"),
            "hermes",
            "account",
            &protocol::uid::new().unwrap(),
        )
        .unwrap()
        .unwrap();
        let hermes = make_executable(
            tmp.path(),
            "hermes",
            "mkdir -p \"${HERMES_HOME:-$HOME/.hermes}/plugins\"\necho 'Hermes Agent v0.23.6'\n",
        );
        let version = version_check_cached(
            AcpProvider::Hermes.spec(),
            None,
            Some(&account),
            &env,
            &hermes,
        )
        .await
        .unwrap();
        assert_eq!(version.map(|v| v.raw).as_deref(), Some("0.23.6"));
        assert!(
            !home.join(".hermes").exists(),
            "the person's own home was used"
        );
        assert!(account.folder().join("plugins").is_dir());
    }

    /// Grok Build 2 runs from 2.0.15, the first 2.x whose ask-before-every-command plugin was measured to ask; an
    /// older 2.x is refused as older than that, and 1.x keeps its own floor.
    #[tokio::test]
    async fn grok_build_2_runs_from_its_first_measured_release() {
        let tmp = TestDir::new("grok-line");
        let home = tmp.path().join("home");
        std::fs::create_dir_all(&home).unwrap();
        let env = test_env(&home);
        let spec = AcpProvider::Grok.spec();
        let unified = make_executable(
            tmp.path(),
            "grok-unified",
            "echo 'grok 2.0.15 (f5c6f2a85b5a, public 1.0.106) [unified]'\n",
        );
        let ok = version_check_cached(spec, None, None, &env, &unified)
            .await
            .unwrap();
        assert_eq!(ok.map(|v| v.raw).as_deref(), Some("2.0.15"));
        let early = make_executable(
            tmp.path(),
            "grok-early",
            "echo 'grok 2.0.14 (0a1b2c3d4e5f, public 1.0.105) [unified]'\n",
        );
        let err = version_check_cached(spec, None, None, &env, &early)
            .await
            .unwrap_err();
        assert!(
            err.1.starts_with("Grok Build 2.0.14 on ") && err.1.contains("older than 2.0.15"),
            "{}",
            err.1
        );
        let legacy = make_executable(
            tmp.path(),
            "grok-legacy",
            "echo 'grok 1.0.106 (f5c6f2a85b5a)'\n",
        );
        let ok = version_check_cached(spec, None, None, &env, &legacy)
            .await
            .unwrap();
        assert_eq!(ok.map(|v| v.raw).as_deref(), Some("1.0.106"));
    }

    /// A grok takes only its own major's sign-in (1.x xAI's, 2.x Cursor's): an account signed in with the other kind
    /// is not signed in for the installed grok, so it is never started on, spread to, or asked its models.
    #[tokio::test]
    async fn an_account_signed_in_with_the_other_groks_kind_is_signed_out() {
        let tmp = TestDir::new("grok-kinds");
        let env = test_env(tmp.path());
        let spec = AcpProvider::Grok.spec();
        let legacy = make_executable(tmp.path(), "grok-1", "echo 'grok 1.0.106 (f5c6f2a85b5a)'\n");
        let unified = make_executable(
            tmp.path(),
            "grok-2",
            "echo 'grok 2.0.15 (f5c6f2a85b5a, public 1.0.106) [unified]'\n",
        );
        let account = |auth: &str| {
            let id = protocol::uid::new().unwrap();
            let home = crate::accounts::AccountEnv::for_slot(tmp.path(), "grok", &id, &id)
                .unwrap()
                .unwrap();
            std::fs::write(home.folder().join("auth.json"), auth).unwrap();
            home
        };
        let xai = account(r#"{"https://auth.x.ai::client": {"key": "xai-token"}}"#);
        let cursor = account(
            r#"{"cursor::session": {"key": "cursor-token", "email": null, "user_id": "user-1"}}"#,
        );
        let signed = |home: &crate::accounts::AccountEnv, program: PathBuf| {
            let (env, home) = (env.clone(), home.clone());
            async move { crate::accounts::provider_signed_in(&env, &home, Some(&program), spec).await }
        };
        assert_eq!(signed(&xai, legacy.clone()).await, Some(true));
        assert_eq!(signed(&cursor, unified.clone()).await, Some(true));
        assert_eq!(signed(&xai, unified).await, Some(false));
        assert_eq!(signed(&cursor, legacy).await, Some(false));
    }

    /// An OMP older than its floor ignores `--approval-mode` and would write files unasked: it is refused, by name.
    #[tokio::test]
    async fn omp_below_the_release_that_asks_is_refused() {
        let tmp = TestDir::new("omp-floor");
        let home = tmp.path().join("home");
        std::fs::create_dir_all(&home).unwrap();
        let env = test_env(&home);
        let spec = AcpProvider::Omp.spec();
        let old = make_executable(tmp.path(), "omp-old", "echo omp/19.4.0\n");
        let err = version_check_cached(spec, None, None, &env, &old)
            .await
            .unwrap_err();
        assert!(err.1.contains("older than 19.4.1"), "{}", err.1);
        let current = make_executable(tmp.path(), "omp-current", "echo omp/19.4.1\n");
        let ok = version_check_cached(spec, None, None, &env, &current)
            .await
            .unwrap();
        assert_eq!(ok.map(|v| v.raw).as_deref(), Some("19.4.1"));
    }

    #[tokio::test]
    async fn version_check_enforces_floors_caching_shell_banner_isolation_and_immediate_flood_abort(
    ) {
        let tmp = TestDir::new("ver");
        let home = tmp.path().join("home");
        std::fs::create_dir_all(&home).unwrap();
        // Login-shell startup noise containing a high semver (like `nvm use`) must NOT spoof version.
        std::fs::write(
            home.join(".profile"),
            "echo 'Now using node v22.11.0'\necho 'nvm 9.9.9' >&2\n",
        )
        .unwrap();
        let mut env = test_env(&home);
        env.insert(OsString::from("SECRET_SCRUB"), OsString::from("leaked"));

        let mut spec = base_test_spec();
        spec.version_args = &["acp", "--version"];
        spec.min_versions = &[(1, 2, 0), (2, 0, 14)];
        spec.scrub_env = &["SECRET_SCRUB"];
        spec.static_env = &[("STATIC_FLAG", "ok")];

        let count_file = tmp.path().join("ver-calls.txt");
        // Passing binary inside a directory containing `=` verifies `/usr/bin/env` does NOT
        // treat the binary path as an env assignment and hijack onto `extra_args[0]`.
        let good = make_executable(
            &tmp.path().join("v=1"),
            "good-bin",
            &format!(
                r#"
echo x >> "{}"
if [ "$1" != "acp" ] || [ "$2" != "--version" ]; then exit 2; fi
if [ -n "$SECRET_SCRUB" ]; then echo "leaked"; exit 3; fi
if [ "$STATIC_FLAG" != "ok" ]; then echo "missing static"; exit 4; fi
echo "test-acp v1.2.5"
"#,
                count_file.display()
            ),
        );
        let known = KnownAgents::default();
        let ver = version_check_cached(&spec, Some(&known), None, &env, &good)
            .await
            .unwrap();
        assert_eq!(ver.map(|v| v.raw).as_deref(), Some("1.2.5"));
        // Second cached check must not spawn `good-bin` again.
        let ver2 = version_check_cached(&spec, Some(&known), None, &env, &good)
            .await
            .unwrap();
        assert_eq!(ver2.map(|v| v.raw).as_deref(), Some("1.2.5"));
        assert_eq!(
            std::fs::read_to_string(&count_file)
                .unwrap()
                .lines()
                .count(),
            1,
            "second version_check_cached must hit KnownAgents cache"
        );

        // Broken 2.0.13 fails the 2.x release-line floor (2.0.14) even though > 1.2.0.
        let bad_v2 = make_executable(tmp.path(), "bad-v2", "echo 'test-acp 2.0.13'");
        let err = version_check_cached(&spec, None, None, &env, &bad_v2)
            .await
            .unwrap_err();
        assert_eq!(err.0, StartFailure::LaunchFailed);
        assert!(err.1.contains("older than 2.0.14"), "{}", err.1);

        // Pre-release at floor fails closed.
        let pre = make_executable(tmp.path(), "pre-bin", "echo 'test-acp 1.2.0-rc.1'");
        let err = version_check_cached(&spec, None, None, &env, &pre)
            .await
            .unwrap_err();
        assert_eq!(err.0, StartFailure::LaunchFailed);
        assert!(err.1.contains("older than 1.2.0"), "{}", err.1);

        // Broken CLI printing no version fails closed even though `.profile` printed `v22.11.0`.
        let broken = make_executable(tmp.path(), "broken-bin", "echo 'hello world'");
        let err = version_check_cached(&spec, None, None, &env, &broken)
            .await
            .unwrap_err();
        assert_eq!(err.0, StartFailure::LaunchFailed);
        assert!(err.1.contains("didn’t report its version"), "{}", err.1);

        // Hostile CLI flooding stdout while holding stderr open is aborted immediately via
        // `tokio::try_join!` rather than waiting for the 10s PROBE_TIMEOUT.
        let flood = make_executable(
            tmp.path(),
            "flood-bin",
            "dd if=/dev/zero bs=65536 count=8 2>/dev/null | tr '\\0' 'A'; sleep 30",
        );
        let started = std::time::Instant::now();
        let err = version_check_cached(&spec, None, None, &env, &flood)
            .await
            .unwrap_err();
        assert_eq!(err.0, StartFailure::LaunchFailed);
        assert!(
            started.elapsed() < Duration::from_secs(5),
            "flooding child should abort immediately via try_join!, took {:?}",
            started.elapsed()
        );

        // When min_versions is empty, version_check skips spawning completely.
        spec.min_versions = &[];
        let never_run = make_executable(tmp.path(), "never-run", "exit 99");
        assert_eq!(
            version_check_cached(&spec, None, None, &env, &never_run)
                .await
                .unwrap(),
            None
        );
    }

    /// A stand-in provider: `--version` answers `version`; any other run logs its arguments to `<program>.args` and
    /// answers ACP calls from `reply` (python, given the method), logging each method to `<program>.calls`; `listing`
    /// is printed for a run whose first argument is `models`.
    fn provider_stand_in(
        dir: &Path,
        name: &str,
        version: &str,
        reply: &str,
        listing: &str,
    ) -> PathBuf {
        let program = make_executable(
            dir,
            name,
            &format!(
                "case \"$*\" in *--version*) echo '{version}'; exit 0;; esac\n\
                 [ \"$*\" = 'usage accounts --json' ] && {{ echo '{{\"accounts\":[{{}}]}}'; exit 0; }}\n\
                 [ \"$*\" = 'auth list' ] && {{ echo '1 credentials'; exit 0; }}\n\
                 printf '%s\\n' \"$*\" >> \"$0.args\"\n\
                 printf '%s %s %s\\n' \"$XDG_DATA_HOME\" \"$XDG_STATE_HOME\" \"$XDG_CACHE_HOME\" >> \"$0.home\"\n\
                 [ \"$1\" = models ] && {{ cat \"$0.listing\"; exit 0; }}\n\
                 exec /usr/bin/python3 -I \"$0.py\" \"$0\""
            ),
        );
        let script = format!(
            "import json, sys\n\
             for line in sys.stdin:\n\
             \x20   call = json.loads(line)\n\
             \x20   open(sys.argv[1] + '.calls', 'a').write(call['method'] + '\\n')\n\
             \x20   reply = {reply}\n\
             \x20   result = reply.get(call['method'], {{}})\n\
             \x20   print(json.dumps({{'jsonrpc': '2.0', 'id': call['id'], 'result': result}}), flush=True)\n"
        );
        std::fs::write(format!("{}.py", program.display()), script).unwrap();
        std::fs::write(format!("{}.listing", program.display()), listing).unwrap();
        program
    }

    /// What each provider's own status reads as a sign-in, in the account's home (Oh My Pi's is a command, which its
    /// stand-in answers).
    fn sign_in(account: &crate::accounts::AccountEnv, provider: AcpProvider) {
        let file = match provider {
            AcpProvider::Grok => Some((
                "auth.json",
                r#"{"https://auth.x.ai::c":{"key":"k"},"cursor::session":{"key":"k"}}"#,
            )),
            AcpProvider::Copilot => Some((
                "config.json",
                r#"{"lastLoggedInUser":{"host":"https://github.com","login":"u"},"authTokens":{"https://github.com:u:github":{"token":"t"}}}"#,
            )),
            AcpProvider::OpenCode => Some((
                "opencode/auth.json",
                r#"{"openai":{"type":"oauth","access":"a"}}"#,
            )),
            _ => None,
        };
        if let Some((name, text)) = file {
            let path = account.folder().join(name);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, text).unwrap();
        }
    }

    fn lines_of(program: &Path, extension: &str) -> Vec<String> {
        std::fs::read_to_string(format!("{}.{extension}", program.display()))
            .unwrap_or_default()
            .lines()
            .map(str::to_owned)
            .collect()
    }

    async fn offered(
        provider: AcpProvider,
        program: &Path,
        env: &HashMap<OsString, OsString>,
        root: &Path,
        known: &KnownAgents,
    ) -> Vec<(String, String)> {
        let id = protocol::uid::new().unwrap();
        let account = crate::accounts::AccountEnv::for_slot(root, provider.wire_name(), &id, &id)
            .unwrap()
            .unwrap();
        sign_in(&account, provider);
        let path = program.display().to_string();
        let offer = probe_availability(
            provider,
            known,
            env,
            Some(&account),
            Some(&path),
            None,
            None,
            true,
        )
        .await;
        assert!(offer.available, "{:?}", offer.detail);
        offer
            .models
            .into_iter()
            .map(|model| (model.value, model.label))
            .collect()
    }

    /// Copilot lists its models in a session only: one is opened and closed at once, each value listed once, and the
    /// answer is kept so the next list asks nothing.
    #[tokio::test]
    async fn copilot_lists_its_models_from_one_session_opened_and_closed() {
        let tmp = TestDir::new("copilot-models");
        let env = test_env(tmp.path());
        let program = provider_stand_in(
            tmp.path(),
            "copilot",
            "Copilot CLI 1.0.121.",
            "{'session/new': {'sessionId': 's1', 'configOptions': [{'id': 'model', 'category': 'model', 'options': [\
             {'value': 'a', 'name': 'A'}, {'value': 'auto', 'name': 'Auto'}, {'value': 'auto', 'name': 'Auto'}]}]}}",
            "",
        );
        let known = KnownAgents::default();
        let models = offered(AcpProvider::Copilot, &program, &env, tmp.path(), &known).await;
        assert_eq!(
            models,
            [("a".into(), "A".into()), ("auto".into(), "Auto".into())]
        );
        assert_eq!(lines_of(&program, "args"), ["--acp"]);
        assert_eq!(
            lines_of(&program, "calls"),
            ["initialize", "session/new", "session/close"]
        );
    }

    /// Qwen's refresh token is single-use and a Qwen ended while it renews it loses the new one, so no Qwen is
    /// started to list models: its file holds them.
    #[tokio::test]
    async fn qwen_lists_its_models_from_its_own_file_and_starts_nothing() {
        let tmp = TestDir::new("qwen-models");
        let env = test_env(tmp.path());
        let program = provider_stand_in(tmp.path(), "qwen", "0.29.5", "{}", "");
        let id = protocol::uid::new().unwrap();
        let account = crate::accounts::AccountEnv::for_slot(tmp.path(), "qwen-code", &id, &id)
            .unwrap()
            .unwrap();
        let path = program.display().to_string();
        let known = KnownAgents::default();
        let ask = || {
            probe_availability(
                AcpProvider::QwenCode,
                &known,
                &env,
                Some(&account),
                Some(&path),
                None,
                None,
                true,
            )
        };
        assert!(ask().await.models.is_empty(), "no file, no models");
        std::fs::write(
            account.folder().join("subscription_credentials.json"),
            r#"{"models":["qwen4-max"],"modelMetadata":[{"id":"qwen4-max","name":"Qwen4-Max"}]}"#,
        )
        .unwrap();
        let models: Vec<_> = ask()
            .await
            .models
            .into_iter()
            .map(|m| (m.value, m.label))
            .collect();
        assert_eq!(
            models,
            [("qwen4-max(qwen-subscription)".into(), "Qwen4-Max".into())]
        );
        assert!(lines_of(&program, "args").is_empty(), "Qwen was started");
    }

    /// Grok 1 lists its models in `initialize`, which stand when its model list names none, and no session is opened.
    #[tokio::test]
    async fn grok_lists_its_models_with_no_session() {
        let tmp = TestDir::new("grok-models");
        let env = test_env(tmp.path());
        let program = provider_stand_in(
            tmp.path(),
            "grok",
            "grok 1.0.104",
            "{'initialize': {'protocolVersion': 1, '_meta': {'modelState': {'availableModels': [\
             {'modelId': 'grok-4.7', 'name': 'Grok 4.7', 'description': 'Frontier'}]}}}}",
            "",
        );
        let models = offered(
            AcpProvider::Grok,
            &program,
            &env,
            tmp.path(),
            &KnownAgents::default(),
        )
        .await;
        assert_eq!(models, [("grok-4.7".into(), "Grok 4.7".into())]);
        assert_eq!(lines_of(&program, "args"), ["agent --no-leader stdio"]);
        assert_eq!(
            lines_of(&program, "calls"),
            ["initialize", "_x.ai/models/list"]
        );
    }

    /// Grok Build 2 lists only Auto in `initialize`; `_x.ai/models/list` lists every model it serves, and no session
    /// is opened (2.0.15: Auto and 55 more).
    #[tokio::test]
    async fn grok_build_2_lists_its_models_from_its_model_list() {
        let tmp = TestDir::new("grok-2-models");
        let env = test_env(tmp.path());
        let program = provider_stand_in(
            tmp.path(),
            "grok",
            "grok 2.0.15 (f5c6f2a85b5a, public 1.0.106) [unified]",
            "{'initialize': {'protocolVersion': 1, '_meta': {'modelState': {'availableModels': [\
             {'modelId': 'default', 'name': 'Auto'}]}}}, '_x.ai/models/list': {'result': {'currentModelId': \
             'grok-4.7', 'availableModels': [{'modelId': 'default', 'name': 'Auto'}, {'modelId': 'grok-4.7', \
             'name': 'Grok 4.7'}, {'modelId': 'claude-opus-5-5', 'name': 'Claude Opus 5.5'}]}}}",
            "",
        );
        let models = offered(
            AcpProvider::Grok,
            &program,
            &env,
            tmp.path(),
            &KnownAgents::default(),
        )
        .await;
        assert_eq!(
            models,
            [
                ("default".into(), "Auto".into()),
                ("grok-4.7".into(), "Grok 4.7".into()),
                ("claude-opus-5-5".into(), "Claude Opus 5.5".into())
            ]
        );
        assert_eq!(
            lines_of(&program, "calls"),
            ["initialize", "_x.ai/models/list"]
        );
    }

    /// OpenCode and Oh My Pi print their models by a command of their own: no ACP session is opened, which each
    /// would keep in its history.
    #[tokio::test]
    async fn opencode_and_omp_list_their_models_by_their_own_command() {
        let tmp = TestDir::new("cli-models");
        let env = test_env(tmp.path());
        let opencode = provider_stand_in(
            tmp.path(),
            "opencode",
            "1.19.6",
            "{}",
            "opencode/big-pickle\n{\n  \"id\": \"big-pickle\",\n  \"providerID\": \"opencode\",\n  \"name\": \"Big Pickle\",\n  \"limit\": {\n    \"context\": 2\n  }\n}\nopenai/gpt-5.4\n{\n  \"providerID\": \"openai\",\n  \"name\": \"GPT-5.4\"\n}\n",
        );
        let omp = provider_stand_in(
            tmp.path(),
            "omp",
            "omp/19.4.6",
            "{}",
            r#"{"models":[{"selector":"anthropic/claude-fable-5","name":"Claude Fable 5","thinking":["low"]}]}"#,
        );
        let known = KnownAgents::default();
        // An account offers its own subscription's models alone: a ChatGPT account, OpenAI's, not OpenCode's free ones.
        assert_eq!(
            offered(AcpProvider::OpenCode, &opencode, &env, tmp.path(), &known).await,
            [("openai/gpt-5.4".into(), "openai/GPT-5.4".into())]
        );
        assert_eq!(
            offered(AcpProvider::Omp, &omp, &env, tmp.path(), &known).await,
            [("anthropic/claude-fable-5".into(), "Claude Fable 5".into())]
        );
        assert_eq!(lines_of(&opencode, "args"), ["models --verbose"]);
        // OpenCode scrubs `XDG_DATA_HOME` and `XDG_STATE_HOME` from a start's environment: the account's own
        // folders, which its launch sets, are still its data and its state. Its cache is in its folder too, never the
        // person's `~/.cache/opencode`.
        let home = lines_of(&opencode, "home");
        let (data, state) = home[0].split_once(' ').unwrap();
        let (state, cache) = state.split_once(' ').unwrap();
        let folder = format!("{}/accounts/opencode/", tmp.path().display());
        assert!(data.starts_with(&folder), "{home:?}");
        assert!(
            state.starts_with(&folder) && state.ends_with("/state"),
            "{home:?}"
        );
        assert_eq!(cache, format!("{data}/cache"), "{home:?}");
        assert_eq!(lines_of(&omp, "args"), ["models --json"]);
        assert!(lines_of(&opencode, "calls").is_empty() && lines_of(&omp, "calls").is_empty());

        // OpenCode 2 lists on a server of its own (`--standalone`), one `provider/model` id a line, and refuses
        // `--verbose`.
        let opencode2 = provider_stand_in(
            tmp.path(),
            "opencode2",
            "opencode v2.4.6",
            "{}",
            "opencode/big-pickle\nopenai/gpt-5.4\nopencode-go/kimi-k2\n",
        );
        let models = offered(AcpProvider::OpenCode, &opencode2, &env, tmp.path(), &known).await;
        assert_eq!(lines_of(&opencode2, "args"), ["models --standalone"]);
        assert_eq!(models, [("openai/gpt-5.4".into(), "openai/gpt-5.4".into())]);
        // An OpenCode account offers OpenCode's models and OpenCode Go's.
        let id = protocol::uid::new().unwrap();
        let account = crate::accounts::AccountEnv::for_slot(tmp.path(), "opencode", &id, &id)
            .unwrap()
            .unwrap();
        std::fs::create_dir_all(account.folder().join("opencode")).unwrap();
        std::fs::write(
            account.folder().join("opencode/auth.json"),
            r#"{"opencode":{"type":"oauth","access":"a"}}"#,
        )
        .unwrap();
        let path = opencode2.display().to_string();
        let offer = probe_availability(
            AcpProvider::OpenCode,
            &known,
            &env,
            Some(&account),
            Some(&path),
            None,
            None,
            true,
        )
        .await;
        assert_eq!(
            offer
                .models
                .into_iter()
                .map(|model| model.value)
                .collect::<Vec<_>>(),
            ["opencode/big-pickle", "opencode-go/kimi-k2"]
        );
    }

    /// An answer is kept for the binary and the account: a second list runs nothing, until the account signs in again.
    #[tokio::test]
    async fn a_listed_answer_is_kept_for_the_binary_and_the_account() {
        let tmp = TestDir::new("kept-models");
        let env = test_env(tmp.path());
        let omp = provider_stand_in(
            tmp.path(),
            "omp",
            "omp/19.4.6",
            "{}",
            r#"{"models":[{"selector":"a/b","name":"B"}]}"#,
        );
        let known = KnownAgents::default();
        let id = protocol::uid::new().unwrap();
        let account = crate::accounts::AccountEnv::for_slot(tmp.path(), "omp", &id, &id)
            .unwrap()
            .unwrap();
        let path = omp.display().to_string();
        for _ in 0..2 {
            let offer = probe_availability(
                AcpProvider::Omp,
                &known,
                &env,
                Some(&account),
                Some(&path),
                None,
                None,
                true,
            )
            .await;
            assert_eq!(offer.models.len(), 1);
        }
        assert_eq!(lines_of(&omp, "args"), ["models --json"]);
        known.forget(&AgentKind::Acp(AcpProvider::Omp), Some(&id));
        probe_availability(
            AcpProvider::Omp,
            &known,
            &env,
            Some(&account),
            Some(&path),
            None,
            None,
            true,
        )
        .await;
        assert_eq!(
            lines_of(&omp, "args"),
            ["models --json", "models --json"],
            "a sign-in asks again"
        );
    }

    /// A provider is asked only for an account it says is signed in, and what it lists is kept for the binary: a
    /// different binary is asked again. No list is kept too, for a minute, so a provider that lists nothing is not
    /// run at every list.
    #[tokio::test]
    async fn only_a_signed_in_account_is_asked_and_an_empty_answer_is_kept_briefly() {
        let tmp = TestDir::new("signed-models");
        let env = test_env(tmp.path());
        let known = KnownAgents::default();
        let copilot = provider_stand_in(
            tmp.path(),
            "copilot",
            "Copilot CLI 1.0.121.",
            "{'session/new': {'sessionId': 's1', 'configOptions': [{'id': 'model', 'category': 'model', 'options': [{'value': 'a', 'name': 'A'}]}]}}",
            "",
        );
        let id = protocol::uid::new().unwrap();
        let account = crate::accounts::AccountEnv::for_slot(tmp.path(), "copilot", &id, &id)
            .unwrap()
            .unwrap();
        let path = copilot.display().to_string();
        let ask = || {
            probe_availability(
                AcpProvider::Copilot,
                &known,
                &env,
                Some(&account),
                Some(&path),
                None,
                None,
                true,
            )
        };
        assert!(ask().await.models.is_empty());
        assert!(
            lines_of(&copilot, "args").is_empty(),
            "a signed-out account was asked"
        );
        sign_in(&account, AcpProvider::Copilot);
        assert!(
            ask().await.models.is_empty(),
            "no list is kept for a minute"
        );
        known.forget(&AgentKind::Acp(AcpProvider::Copilot), Some(&id));
        assert_eq!(ask().await.models.len(), 1);
        assert_eq!(ask().await.models.len(), 1);
        assert_eq!(lines_of(&copilot, "args").len(), 1, "a list is kept");
        let mut grown = std::fs::read_to_string(&copilot).unwrap();
        grown.push_str("# a newer Copilot\n");
        std::fs::write(&copilot, grown).unwrap();
        assert_eq!(ask().await.models.len(), 1);
        assert_eq!(lines_of(&copilot, "args").len(), 2, "a new binary is asked");
    }

    /// What the session opened to list models left in the account's home is removed, and nothing else.
    #[tokio::test]
    async fn the_probes_session_leaves_nothing_behind() {
        let tmp = TestDir::new("residue-models");
        let env = test_env(tmp.path());
        let copilot = provider_stand_in(
            tmp.path(),
            "copilot",
            "Copilot CLI 1.0.121.",
            "{'session/new': {'sessionId': 's1', 'configOptions': [{'id': 'model', 'category': 'model', 'options': [{'value': 'a', 'name': 'A'}]}]}}",
            "",
        );
        let id = protocol::uid::new().unwrap();
        let account = crate::accounts::AccountEnv::for_slot(tmp.path(), "copilot", &id, &id)
            .unwrap()
            .unwrap();
        sign_in(&account, AcpProvider::Copilot);
        let state = account.folder().join("session-state");
        std::fs::create_dir_all(state.join("s1/checkpoints")).unwrap();
        std::fs::create_dir_all(state.join("other")).unwrap();
        std::fs::create_dir_all(state.join(".session-operation-locks")).unwrap();
        std::fs::write(state.join(".session-operation-locks/s1.lock"), "").unwrap();
        std::fs::write(state.join(".session-operation-locks/other.lock"), "").unwrap();
        let path = copilot.display().to_string();
        let offer = probe_availability(
            AcpProvider::Copilot,
            &KnownAgents::default(),
            &env,
            Some(&account),
            Some(&path),
            None,
            None,
            true,
        )
        .await;
        assert_eq!(offer.models.len(), 1);
        assert!(!state.join("s1").exists());
        assert!(!state.join(".session-operation-locks/s1.lock").exists());
        assert!(state.join("other").exists());
        assert!(state.join(".session-operation-locks/other.lock").exists());
    }
}
