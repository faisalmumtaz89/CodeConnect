//! **CodeConnect's own copies of Claude Code and Codex.** The repository's `agents` branch holds one signed list
//! naming the approved version of each and the SHA-256 of each vendor file. ccd reads it at start and every hour,
//! fetches the approved versions into `<root>/agents/<agent>/<version>`, checked against it, and records in
//! `<root>/agents/<agent>/approved` the version in force. A read or a fetch that fails changes nothing and is tried
//! again at the next one. A copy that is neither approved nor run by a live run is removed.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::ffi::{OsStr, OsString};
use std::future::Future;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;
use std::time::Duration;

use anyhow::{bail, ensure, Context, Result};
use base64::Engine;
use protocol::agent::AgentKind;
use protocol::build_identity::parse_version;
use serde::Deserialize;

use crate::state::Daemon;

/// The agents CodeConnect keeps copies of.
const AGENTS: [AgentKind; 2] = [AgentKind::Claude, AgentKind::Codex];

/// Where the signed list is read.
const LIST_URL: &str =
    "https://raw.githubusercontent.com/faisalmumtaz89/CodeConnect/agents/approved.json";

/// The public half of the tests' signing key, whose private half is in this module's tests.
const TEST_AGENTS_KEY: [u8; 32] = [
    0x00, 0x39, 0x20, 0x14, 0xd6, 0x82, 0x37, 0x73, 0x86, 0x6a, 0xc7, 0xe8, 0xf3, 0x3f, 0x52, 0xb6,
    0x98, 0xd6, 0xac, 0xb6, 0xa4, 0xf6, 0x49, 0xb1, 0x4f, 0x6f, 0xbb, 0xae, 0x61, 0x98, 0xa7, 0x6d,
];

/// The Ed25519 key whose signature the list carries: the test key until the release's is set.
const AGENTS_KEY: [u8; 32] = TEST_AGENTS_KEY;

const LIST_LIMIT: u64 = 64 * 1024;
/// A vendor file is a few hundred megabytes.
const COPY_LIMIT: u64 = 1024 * 1024 * 1024;
/// How long one fetch may take: a few hundred megabytes on a slow line.
const FETCH_SECONDS: u64 = 60 * 60;
/// How long a fetched program has to say its version: its first run, which macOS scans.
const FIRST_RUN: Duration = Duration::from_secs(120);
const READ_EVERY: Duration = Duration::from_secs(60 * 60);

/// The system tar ([`crate`]'s machines have it here; Alpine's busybox nowhere else).
#[cfg(target_os = "macos")]
const TAR: &str = "/usr/bin/tar";
#[cfg(not(target_os = "macos"))]
const TAR: &str = "/bin/tar";

/// This computer's files, by the name the list gives them, Claude Code's releases and Codex's archives.
#[cfg(all(target_os = "macos", target_arch = "aarch64"))]
const PLATFORM: (&str, &str, &str) = ("macos-aarch64", "darwin-arm64", "aarch64-apple-darwin");
#[cfg(all(target_os = "macos", target_arch = "x86_64"))]
const PLATFORM: (&str, &str, &str) = ("macos-x86_64", "darwin-x64", "x86_64-apple-darwin");
#[cfg(all(target_os = "linux", target_arch = "x86_64"))]
const PLATFORM: (&str, &str, &str) = ("linux-x86_64", "linux-x64", "x86_64-unknown-linux-musl");
#[cfg(all(target_os = "linux", target_arch = "aarch64"))]
const PLATFORM: (&str, &str, &str) = ("linux-aarch64", "linux-arm64", "aarch64-unknown-linux-musl");

#[derive(Deserialize)]
struct Envelope {
    payload: String,
    signature: String,
}

#[derive(Deserialize)]
struct Approved {
    serial: u64,
    /// The oldest ccd that takes this list.
    ccd: String,
    agents: BTreeMap<String, Release>,
}

#[derive(Deserialize)]
struct Release {
    version: String,
    files: BTreeMap<String, VendorFile>,
}

#[derive(Deserialize)]
struct VendorFile {
    sha256: String,
}

/// The list in `envelope`, when `key` signed it.
fn open(envelope: &[u8], key: &[u8]) -> Result<Approved> {
    let envelope: Envelope = serde_json::from_slice(envelope).context("not a signed list")?;
    let base64 = base64::engine::general_purpose::STANDARD;
    let payload = base64.decode(envelope.payload).context("its payload")?;
    let signature = base64.decode(envelope.signature).context("its signature")?;
    ring::signature::UnparsedPublicKey::new(&ring::signature::ED25519, key)
        .verify(&payload, &signature)
        .map_err(|_| anyhow::anyhow!("its signature is not the list key's"))?;
    serde_json::from_slice(&payload).context("its payload")
}

fn folder(root: &Path, agent: &AgentKind) -> PathBuf {
    root.join("agents").join(agent.as_str())
}

/// The version of `agent` in force, as the last list taken named it.
pub(crate) fn approved(root: &Path, agent: &AgentKind) -> Option<String> {
    std::fs::read_to_string(folder(root, agent).join("approved")).ok()
}

/// Where the program of the copy of `agent` at `version` is, or would be.
pub(crate) fn program(root: &Path, agent: &AgentKind, version: &str) -> PathBuf {
    let copy = folder(root, agent).join(version);
    match agent {
        AgentKind::Codex => copy.join("bin").join("codex"),
        _ => copy.join(agent.as_str()),
    }
}

/// Where the vendor publishes `agent` at `version` for this computer.
fn vendor_url(agent: &AgentKind, version: &str) -> String {
    let (_, claude, codex) = PLATFORM;
    match agent {
        AgentKind::Codex => format!(
            "https://github.com/openai/codex/releases/download/rust-v{version}/codex-package-{codex}.tar.gz"
        ),
        _ => format!("https://downloads.claude.ai/claude-code-releases/{version}/{claude}/claude"),
    }
}

/// Fetch `url` into `into`, at most `max_bytes`.
async fn curl(url: String, into: PathBuf, max_bytes: u64) -> Result<()> {
    let mut command = tokio::process::Command::from(protocol::download::command(
        &url,
        &into,
        max_bytes,
        FETCH_SECONDS,
    ));
    command.kill_on_drop(true);
    let status = crate::spawn::spawn(&mut command)?.wait().await?;
    ensure!(status.success(), "could not download {url}");
    Ok(())
}

/// Read the list with `fetch` and bring `root`'s copies to it: the list is taken when `key` signed it, its serial is
/// no lower than the last one taken and this ccd is new enough for it. `running` is the versions live runs run.
async fn refresh<Fetch, Fetched>(
    root: &Path,
    environment: &HashMap<OsString, OsString>,
    key: &[u8],
    fetch: Fetch,
    running: &HashSet<String>,
) -> Result<()>
where
    Fetch: Fn(String, PathBuf, u64) -> Fetched,
    Fetched: Future<Output = Result<()>>,
{
    let agents = root.join("agents");
    protocol::fsperm::private_dir(&agents)?;
    // What a fetch cut short left behind.
    for entry in std::fs::read_dir(&agents)?.flatten() {
        if entry.file_name().to_string_lossy().starts_with(".tmp") {
            let _ = std::fs::remove_dir_all(entry.path());
        }
    }
    let temporary = tempfile::TempDir::new_in(&agents)?;
    let fetched = temporary.path().join("approved.json");
    fetch(LIST_URL.to_string(), fetched.clone(), LIST_LIMIT).await?;
    let list = open(&std::fs::read(&fetched)?, key)?;
    let kept = agents.join("approved.json");
    if let Some(last) = std::fs::read(&kept).ok().and_then(|at| open(&at, key).ok()) {
        ensure!(
            list.serial >= last.serial,
            "its serial {} is below {}, already taken",
            list.serial,
            last.serial
        );
    }
    let oldest = parse_version(&list.ccd).context("its oldest ccd is not a version")?;
    if parse_version(env!("CARGO_PKG_VERSION")) < Some(oldest) {
        bail!("it needs ccd {} or newer", list.ccd);
    }
    std::fs::rename(&fetched, &kept)?;
    for agent in &AGENTS {
        let Some(release) = list.agents.get(agent.as_str()) else {
            continue;
        };
        if let Err(err) = bring(root, environment, agent, release, &fetch, running).await {
            crate::log_warn!(
                "{} {} is not installed, and is tried again within the hour: {err:#}",
                agent.product_name(),
                release.version
            );
        }
    }
    Ok(())
}

/// Bring the copy of `agent` to `release`, and put its version in force: once the copy is there, or at once when the
/// list went back to an older one, which withdraws the newer.
async fn bring<Fetch, Fetched>(
    root: &Path,
    environment: &HashMap<OsString, OsString>,
    agent: &AgentKind,
    release: &Release,
    fetch: &Fetch,
    running: &HashSet<String>,
) -> Result<()>
where
    Fetch: Fn(String, PathBuf, u64) -> Fetched,
    Fetched: Future<Output = Result<()>>,
{
    let version = release.version.as_str();
    // A version names a folder and a part of an address, so it is three numbers and nothing else.
    let number = parse_version(version).context("its version is not one")?;
    let now = approved(root, agent);
    let folder = folder(root, agent);
    protocol::fsperm::private_dir(&folder)?;
    let installed = if program(root, agent, version).exists() {
        Ok(())
    } else {
        install(root, environment, agent, release, fetch).await
    };
    let withdraws = now
        .as_deref()
        .and_then(parse_version)
        .is_some_and(|now| number < now);
    if installed.is_ok() || withdraws {
        std::fs::write(folder.join("approved.new"), version)?;
        std::fs::rename(folder.join("approved.new"), folder.join("approved"))?;
    }
    let in_force = approved(root, agent);
    for entry in std::fs::read_dir(&folder)?.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        if entry.path().is_dir()
            && Some(name.as_str()) != in_force.as_deref()
            && name != version
            && !running.contains(&name)
        {
            std::fs::remove_dir_all(entry.path())?;
        }
    }
    installed
}

/// Fetch `release`'s file for this computer, check it, unpack it, hear its version and move it into place.
async fn install<Fetch, Fetched>(
    root: &Path,
    environment: &HashMap<OsString, OsString>,
    agent: &AgentKind,
    release: &Release,
    fetch: &Fetch,
) -> Result<()>
where
    Fetch: Fn(String, PathBuf, u64) -> Fetched,
    Fetched: Future<Output = Result<()>>,
{
    let version = release.version.as_str();
    let file = release
        .files
        .get(PLATFORM.0)
        .with_context(|| format!("the list has no file for {}", PLATFORM.0))?;
    let temporary = tempfile::TempDir::new_in(root.join("agents"))?;
    let got = temporary.path().join("download");
    fetch(vendor_url(agent, version), got.clone(), COPY_LIMIT).await?;
    ensure!(
        protocol::hash::sha256_file_hex(&got)? == file.sha256,
        "the file is not the one the list names"
    );
    let copy = temporary.path().join(version);
    std::fs::create_dir(&copy)?;
    let program = match agent {
        AgentKind::Codex => {
            let mut tar = tokio::process::Command::new(TAR);
            tar.arg("-xzf")
                .arg(&got)
                .arg("-C")
                .arg(&copy)
                .stdin(Stdio::null())
                .kill_on_drop(true);
            let status = crate::spawn::spawn(&mut tar)?.wait().await?;
            ensure!(status.success(), "the archive could not be unpacked");
            copy.join("bin").join("codex")
        }
        _ => {
            let program = copy.join(agent.as_str());
            std::fs::rename(&got, &program)?;
            std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o755))?;
            program
        }
    };
    let said =
        crate::start_session::agent_output(version_command(environment, &program), FIRST_RUN)
            .await
            .filter(|output| output.status.success())
            .and_then(|output| crate::start_session::last_line(&output.stdout))
            .and_then(|line| crate::start_session::version_in(&line));
    ensure!(
        said.is_some_and(|(_, said)| said == version),
        "it did not say it is {version}"
    );
    std::fs::rename(&copy, folder(root, agent).join(version))?;
    Ok(())
}

/// `program --version`, as a probe of an agent runs it.
fn version_command(
    environment: &HashMap<OsString, OsString>,
    program: &Path,
) -> tokio::process::Command {
    let mut command = crate::start_session::agent_command(
        environment,
        None,
        &[program.as_os_str(), OsStr::new("--version")],
    );
    command
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    command
}

/// Read the list at start and every hour, for the life of the daemon.
pub(crate) async fn keep_current(daemon: Arc<Daemon>, root: PathBuf) {
    loop {
        let environment = crate::start_session::phone_environment();
        match daemon.db.running_agent_versions().await {
            Ok(running) => {
                if let Err(err) = refresh(&root, &environment, &AGENTS_KEY, curl, &running).await {
                    crate::log_warn!("the list of approved agents was not taken: {err:#}");
                }
            }
            Err(err) => crate::log_error!("could not read what the live runs run: {err:#}"),
        }
        tokio::time::sleep(READ_EVERY).await;
    }
}

#[cfg(test)]
mod tests;
