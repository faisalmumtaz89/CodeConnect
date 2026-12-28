//! **CodeConnect's own copies of Claude Code and Codex.** The repository's `agents` branch holds one signed list
//! naming the approved version of each and the SHA-256 of each vendor file. ccd reads it at start and every hour,
//! fetches the approved versions into `<root>/agents/<agent>/<version>`, checked against it, and records in
//! `<root>/agents/<agent>/approved` the version in force. A read or a fetch that fails changes nothing and is tried
//! again at the next one. A copy that is neither approved nor run by a live run is removed.
//!
//! A start runs our copy only in place of an older vendor install, or of any install too old for a start, and only
//! while the person lets the agent update itself ([`replaces`]); a binary config.json names, and an install as new as
//! the approved version, are run as they are. The person's own files are never changed, and nothing is fetched for a
//! computer that would run no copy.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::ffi::{OsStr, OsString};
use std::future::Future;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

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

/// The public half of the Ed25519 key whose signature the list carries. The workflow that signs the list reads it here.
const AGENTS_KEY: [u8; 32] = [
    0x15, 0xc9, 0x7e, 0x53, 0xbd, 0xaf, 0x67, 0x45, 0x3d, 0xbd, 0xdf, 0xdb, 0xff, 0xea, 0x89, 0x6c,
    0x4f, 0x7b, 0x96, 0x63, 0x2a, 0x44, 0x83, 0x99, 0xf3, 0x4e, 0x2a, 0x35, 0x38, 0x4d, 0xa6, 0x34,
];

const LIST_LIMIT: u64 = 64 * 1024;
/// A vendor file is a few hundred megabytes.
const COPY_LIMIT: u64 = 1024 * 1024 * 1024;
/// How long one fetch may take: a few hundred megabytes on a slow line.
const FETCH_SECONDS: u64 = 60 * 60;
/// How long a fetched program has to say its version: its first run, which macOS scans.
const FIRST_RUN: Duration = Duration::from_secs(120);
const READ_EVERY: Duration = Duration::from_secs(60 * 60);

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

/// CodeConnect's folder as `environment` has it.
fn root_in(environment: &HashMap<OsString, OsString>) -> PathBuf {
    let root = match environment.get(OsStr::new("CODECONNECT_HOME")) {
        Some(root) => PathBuf::from(root),
        None => crate::start_session::home_in(environment).join(".codeconnect"),
    };
    std::path::absolute(&root).unwrap_or(root)
}

/// The program a start of `agent` runs, when `found` is the one this computer's own lookup takes: our copy of the
/// approved version where it [`replaces`] `found` and is there, else `found`.
pub(crate) fn choose(
    agent: &AgentKind,
    environment: &HashMap<OsString, OsString>,
    configured: Option<&str>,
    login_path: Option<&str>,
    found: Option<PathBuf>,
) -> Option<PathBuf> {
    let found = found?;
    let root = root_in(environment);
    let ours = approved(&root, agent)
        .map(|version| (program(&root, agent, &version), version))
        .filter(|(ours, version)| {
            ours.is_file() && replaces(agent, environment, configured, login_path, &found, version)
        });
    Some(ours.map_or(found, |(ours, _)| ours))
}

/// Whether our copy of `agent` at `version` is run in place of `found`: not a binary config.json names, one the person
/// has not told not to update, older than `version`, and a vendor's own install or below the agent's
/// [`crate::start_session::floor`], which no start runs.
pub(crate) fn replaces(
    agent: &AgentKind,
    environment: &HashMap<OsString, OsString>,
    configured: Option<&str>,
    login_path: Option<&str>,
    found: &Path,
    version: &str,
) -> bool {
    if configured.is_some_and(|configured| found == Path::new(configured)) {
        return false;
    }
    let Ok(program) = found.canonicalize() else {
        return false;
    };
    !updates_off(agent, environment, Path::new(MANAGED_SETTINGS))
        && own_version(environment, login_path, &program)
            .zip(parse_version(version))
            .is_some_and(|(own, approved)| {
                own < approved
                    && (vendor_install(agent, &program) || own < crate::start_session::floor(agent))
            })
}

/// Whether `program`, links followed, is where a vendor's installer, npm or Homebrew puts `agent`.
fn vendor_install(agent: &AgentKind, program: &Path) -> bool {
    let places: &[&str] = match agent {
        AgentKind::Codex => &["/packages/standalone/", "/node_modules/@openai/codex"],
        _ => &[
            "/.local/share/claude/versions/",
            "/.claude/local/",
            "/node_modules/@anthropic-ai/claude-code",
        ],
    };
    let program = program.to_string_lossy();
    places
        .iter()
        .chain(&["/Caskroom/", "/Cellar/"])
        .any(|place| program.contains(place))
}

/// Claude Code's settings the computer's owner sets for everyone on it.
#[cfg(all(not(test), target_os = "macos"))]
const MANAGED_SETTINGS: &str = "/Library/Application Support/ClaudeCode/managed-settings.json";
#[cfg(all(not(test), not(target_os = "macos")))]
const MANAGED_SETTINGS: &str = "/etc/claude-code/managed-settings.json";
/// A test reads none of this computer's own.
#[cfg(test)]
const MANAGED_SETTINGS: &str = "/nonexistent/managed-settings.json";

/// Whether the person has told `agent` not to update itself: in `environment`, in its login shell or in its settings,
/// `managed` Claude Code's for the whole computer. Claude Code's settings that cannot be read as JSON count as having said so.
fn updates_off(
    agent: &AgentKind,
    environment: &HashMap<OsString, OsString>,
    managed: &Path,
) -> bool {
    let home = crate::start_session::home_in(environment);
    let folder = |variable: &str, or: &str| {
        environment
            .get(OsStr::new(variable))
            .filter(|folder| !folder.is_empty())
            .map_or_else(|| home.join(or), PathBuf::from)
    };
    if *agent == AgentKind::Codex {
        let config = folder("CODEX_HOME", ".codex").join("config.toml");
        return std::fs::read_to_string(config).is_ok_and(|config| {
            // The setting is a top-level one: it stands before the file's first table.
            config
                .lines()
                .map(|line| line.split('#').next().unwrap_or_default())
                .take_while(|line| !line.trim_start().starts_with('['))
                .any(|line| {
                    line.split_whitespace().collect::<String>()
                        == "check_for_update_on_startup=false"
                })
        });
    }
    const OFF: [&str; 2] = ["DISABLE_UPDATES", "DISABLE_AUTOUPDATER"];
    let set = |name: &&str| {
        environment
            .get(OsStr::new(name))
            .is_some_and(|value| !value.is_empty())
    };
    let settings = |file: PathBuf| {
        let Ok(text) = std::fs::read(file) else {
            return false;
        };
        let Ok(settings) = serde_json::from_slice::<serde_json::Value>(&text) else {
            return true;
        };
        settings["autoUpdatesChannel"] == "stable"
            || OFF.iter().any(|name| {
                let value = &settings["env"][name];
                !value.is_null() && value != ""
            })
    };
    OFF.iter().any(set)
        || crate::start_session::shell_turns_updates_off(environment)
        || settings(folder("CLAUDE_CONFIG_DIR", ".claude").join("settings.json"))
        || settings(managed.to_path_buf())
}

/// What a program file is, as far as telling whether it was replaced: npm writes every file with one fixed
/// modification time, so the file's own identity and change time are read.
type Identity = (u64, u64, i64, i64);

/// The version the program at `program` reports, asked once for each file it has been.
pub(crate) fn own_version(
    environment: &HashMap<OsString, OsString>,
    login_path: Option<&str>,
    program: &Path,
) -> Option<(u64, u64, u64)> {
    type Asked = HashMap<PathBuf, (Identity, Option<(u64, u64, u64)>)>;
    static ASKED: Mutex<Option<Asked>> = Mutex::new(None);
    let file = std::fs::metadata(program).ok()?;
    let identity = (file.ino(), file.len(), file.ctime(), file.ctime_nsec());
    let mut asked = ASKED.lock().unwrap_or_else(|held| held.into_inner());
    let asked = asked.get_or_insert_with(HashMap::new);
    if let Some((_, version)) = asked.get(program).filter(|(was, _)| *was == identity) {
        return *version;
    }
    let version = ask_version(environment, login_path, program);
    asked.insert(program.to_path_buf(), (identity, version));
    version
}

/// Run `program --version`, waiting [`crate::start_session::PROBE_TIMEOUT`] for it.
fn ask_version(
    environment: &HashMap<OsString, OsString>,
    login_path: Option<&str>,
    program: &Path,
) -> Option<(u64, u64, u64)> {
    let mut command = std::process::Command::new(program);
    command
        .arg("--version")
        .env_clear()
        .envs(environment)
        .current_dir(crate::start_session::home_in(environment))
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    // An npm install finds its `node` on the login shell's `PATH`.
    if let Some(path) = login_path {
        command.env("PATH", path);
    }
    let mut child = crate::spawn::spawn_std(&mut command).ok()?;
    let until = Instant::now() + crate::start_session::PROBE_TIMEOUT;
    while child.try_wait().ok()?.is_none() {
        if Instant::now() >= until {
            let _ = child.kill();
            let _ = child.wait();
            return None;
        }
        std::thread::sleep(Duration::from_millis(5));
    }
    let said = child.wait_with_output().ok()?;
    let line = said.status.success().then_some(said.stdout)?;
    let line = crate::start_session::last_line(&line)?;
    parse_version(&crate::start_session::version_in(&line)?.1)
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
/// no lower than the last one taken and this ccd is new enough for it. A copy is fetched where `wanted` says one
/// would be run. `running` is the versions live runs run.
async fn refresh<Fetch, Fetched>(
    root: &Path,
    environment: &HashMap<OsString, OsString>,
    key: &[u8],
    fetch: Fetch,
    wanted: impl Fn(&AgentKind, &str) -> bool,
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
        let wanted = wanted(agent, &release.version);
        if let Err(err) = bring(root, environment, agent, release, wanted, &fetch, running).await {
            crate::log_warn!(
                "{} {} is not installed: {err:#}",
                agent.product_name(),
                release.version
            );
        }
    }
    Ok(())
}

/// Bring the copy of `agent` to `release`, and put its version in force: once the copy is there or when none is
/// wanted, or at once when the list went back to an older one, which withdraws the newer.
async fn bring<Fetch, Fetched>(
    root: &Path,
    environment: &HashMap<OsString, OsString>,
    agent: &AgentKind,
    release: &Release,
    wanted: bool,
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
    let installed = if !wanted || program(root, agent, version).exists() {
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

/// Fetch `release`'s file for this computer, check it, unpack it, hear its version and move it into place. A file that
/// arrived and did not install is remembered, and not fetched again while the list names it.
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
    let failed = folder(root, agent).join("failed");
    let named = format!("{version} {}", file.sha256);
    ensure!(
        std::fs::read_to_string(&failed).map_or(true, |failed| failed != named),
        "the file the list names did not install before"
    );
    let temporary = tempfile::TempDir::new_in(root.join("agents"))?;
    let got = temporary.path().join("download");
    fetch(vendor_url(agent, version), got.clone(), COPY_LIMIT).await?;
    let placed = place(
        root,
        environment,
        agent,
        version,
        &file.sha256,
        temporary.path(),
    )
    .await;
    if placed.is_err() {
        std::fs::write(failed, named)?;
    }
    placed
}

/// Check the file fetched into `temporary`, unpack it, hear its version and move it into place.
async fn place(
    root: &Path,
    environment: &HashMap<OsString, OsString>,
    agent: &AgentKind,
    version: &str,
    sha256: &str,
    temporary: &Path,
) -> Result<()> {
    let got = temporary.join("download");
    ensure!(
        protocol::hash::sha256_file_hex(&got)? == sha256,
        "the file is not the one the list names"
    );
    let copy = temporary.join(version);
    std::fs::create_dir(&copy)?;
    let program = match agent {
        AgentKind::Codex => {
            let mut tar = tokio::process::Command::new(protocol::system_tool::tar());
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
        read_list(&daemon, &root).await;
        tokio::time::sleep(READ_EVERY).await;
    }
}

async fn read_list(daemon: &Daemon, root: &Path) {
    let environment = crate::start_session::phone_environment();
    let login_path = crate::start_session::login_shell_path(&environment).await;
    let login_path = login_path.as_deref();
    let wanted = |agent: &AgentKind, version: &str| {
        let configured = daemon.config.agent_bin(agent);
        crate::start_session::installed_in(agent, &environment, configured, login_path).is_some_and(
            |found| replaces(agent, &environment, configured, login_path, &found, version),
        )
    };
    match daemon.db.running_agent_versions().await {
        Ok(running) => {
            if let Err(err) = refresh(root, &environment, &AGENTS_KEY, curl, wanted, &running).await
            {
                crate::log_warn!("the list of approved agents was not taken: {err:#}");
            }
        }
        Err(err) => crate::log_error!("could not read what the live runs run: {err:#}"),
    }
    // What the runs still on an older version are offered.
    daemon.read_next_starts(&environment, login_path).await;
}

#[cfg(test)]
mod tests;
