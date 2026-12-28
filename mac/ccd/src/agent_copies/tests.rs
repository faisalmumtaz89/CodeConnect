use super::*;
use std::sync::Mutex;

/// The public half of the tests' signing key.
const TEST_AGENTS_KEY: [u8; 32] = [
    0x00, 0x39, 0x20, 0x14, 0xd6, 0x82, 0x37, 0x73, 0x86, 0x6a, 0xc7, 0xe8, 0xf3, 0x3f, 0x52, 0xb6,
    0x98, 0xd6, 0xac, 0xb6, 0xa4, 0xf6, 0x49, 0xb1, 0x4f, 0x6f, 0xbb, 0xae, 0x61, 0x98, 0xa7, 0x6d,
];

/// Its private half.
const TEST_SEED: &[u8; 32] = b"codeconnect agent list TEST key!";

/// A vendor's files and a signed list, in a temporary root of their own, and what was fetched.
struct Rig {
    dir: tempfile::TempDir,
    published: Mutex<HashMap<String, PathBuf>>,
    fetched: Mutex<Vec<String>>,
}

impl Rig {
    fn new() -> Rig {
        let dir = tempfile::TempDir::new().unwrap();
        std::fs::create_dir(dir.path().join("vendor")).unwrap();
        std::fs::create_dir(dir.path().join("home")).unwrap();
        Rig {
            dir,
            published: Mutex::default(),
            fetched: Mutex::default(),
        }
    }

    fn root(&self) -> PathBuf {
        self.dir.path().join("root")
    }

    fn environment(&self) -> HashMap<OsString, OsString> {
        [
            ("HOME", self.dir.path().join("home").into_os_string()),
            ("SHELL", "/bin/sh".into()),
            ("PATH", "/usr/bin:/bin".into()),
        ]
        .into_iter()
        .map(|(name, value)| (OsString::from(name), value))
        .collect()
    }

    /// Publish the vendor's file of `agent` at `version`, a program saying `says`, and return its release as the
    /// list names it.
    fn release(&self, agent: &AgentKind, version: &str, says: &str) -> serde_json::Value {
        let script = format!("#!/bin/sh\necho '{says} (stand-in)'\n");
        let vendor = self.dir.path().join("vendor");
        let file = vendor.join(format!("{}-{version}", agent.as_str()));
        if *agent == AgentKind::Codex {
            let package = vendor.join(format!("package-{version}"));
            std::fs::create_dir_all(package.join("bin")).unwrap();
            executable(&package.join("bin").join("codex"), &script);
            let mut tar = std::process::Command::new(protocol::system_tool::tar());
            tar.arg("-czf")
                .arg(&file)
                .arg("-C")
                .arg(&package)
                .arg("bin");
            assert!(crate::spawn::output_std(&mut tar).unwrap().status.success());
        } else {
            std::fs::write(&file, script).unwrap();
        }
        let sha256 = protocol::hash::sha256_file_hex(&file).unwrap();
        self.published
            .lock()
            .unwrap()
            .insert(vendor_url(agent, version), file);
        serde_json::json!({ "version": version, "files": { PLATFORM.0: { "sha256": sha256 } } })
    }

    /// Publish the list `payload`, signed with `seed`.
    fn publish(&self, seed: &[u8; 32], payload: serde_json::Value) {
        let pair = ring::signature::Ed25519KeyPair::from_seed_unchecked(seed).unwrap();
        let payload = serde_json::to_vec(&payload).unwrap();
        let base64 = base64::engine::general_purpose::STANDARD;
        let envelope = serde_json::json!({
            "payload": base64.encode(&payload),
            "signature": base64.encode(pair.sign(&payload)),
        });
        let file = self.dir.path().join("vendor").join("approved.json");
        std::fs::write(&file, envelope.to_string()).unwrap();
        self.published
            .lock()
            .unwrap()
            .insert(LIST_URL.to_string(), file);
    }

    fn list(&self, serial: u64, agents: &[(&AgentKind, serde_json::Value)]) {
        let agents: serde_json::Map<_, _> = agents
            .iter()
            .map(|(agent, release)| (agent.as_str().to_string(), release.clone()))
            .collect();
        self.publish(
            TEST_SEED,
            serde_json::json!({ "serial": serial, "ccd": "0.0.1", "agents": agents }),
        );
    }

    async fn refresh(&self, running: &[&str]) -> Result<()> {
        self.refresh_wanting(true, running).await
    }

    async fn refresh_wanting(&self, wanted: bool, running: &[&str]) -> Result<()> {
        let fetch = |url: String, into: PathBuf, _: u64| {
            self.fetched.lock().unwrap().push(url.clone());
            let file = self.published.lock().unwrap().get(&url).cloned();
            async move {
                std::fs::copy(file.context("not published")?, into)?;
                Ok(())
            }
        };
        let running = running.iter().map(|version| version.to_string()).collect();
        refresh(
            &self.root(),
            &self.environment(),
            &TEST_AGENTS_KEY,
            fetch,
            |_, _| wanted,
            &running,
        )
        .await
    }

    /// The version of `agent` in force, and the copies on disk.
    fn state(&self, agent: &AgentKind) -> (Option<String>, Vec<String>) {
        let mut copies: Vec<String> = std::fs::read_dir(folder(&self.root(), agent))
            .into_iter()
            .flatten()
            .flatten()
            .filter(|entry| entry.path().is_dir())
            .map(|entry| entry.file_name().to_string_lossy().into_owned())
            .collect();
        copies.sort();
        (approved(&self.root(), agent), copies)
    }
}

fn executable(path: &Path, text: &str) {
    std::fs::write(path, text).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
}

fn at(version: &str, copies: &[&str]) -> (Option<String>, Vec<String>) {
    (
        Some(version.to_string()),
        copies.iter().map(|copy| copy.to_string()).collect(),
    )
}

/// The key the test signs with is the one the constant names.
#[test]
fn the_test_key_is_the_public_half_of_the_tests_seed() {
    use ring::signature::KeyPair;
    let pair = ring::signature::Ed25519KeyPair::from_seed_unchecked(TEST_SEED).unwrap();
    assert_eq!(pair.public_key().as_ref(), TEST_AGENTS_KEY);
}

/// A signed list's versions are fetched from the vendors, unpacked and put in force, both agents'.
#[tokio::test]
async fn the_approved_versions_are_fetched_and_put_in_force() {
    let rig = Rig::new();
    let claude = rig.release(&AgentKind::Claude, "2.1.400", "2.1.400");
    let codex = rig.release(&AgentKind::Codex, "0.200.0", "codex-cli 0.200.0");
    rig.list(
        1,
        &[(&AgentKind::Claude, claude), (&AgentKind::Codex, codex)],
    );
    rig.refresh(&[]).await.unwrap();
    assert_eq!(rig.state(&AgentKind::Claude), at("2.1.400", &["2.1.400"]));
    assert_eq!(rig.state(&AgentKind::Codex), at("0.200.0", &["0.200.0"]));
    for (agent, version) in [
        (AgentKind::Claude, "2.1.400"),
        (AgentKind::Codex, "0.200.0"),
    ] {
        let program = program(&rig.root(), &agent, version);
        assert!(protocol::claude_bin::is_executable_file(&program));
    }
    assert_eq!(rig.fetched.lock().unwrap().len(), 3);
}

/// The release's ccd takes no list the tests' key signed.
#[test]
fn a_release_takes_no_list_the_test_key_signed() {
    let rig = Rig::new();
    rig.list(1, &[]);
    let file = rig.published.lock().unwrap()[LIST_URL].clone();
    let list = std::fs::read(file).unwrap();
    assert!(open(&list, &TEST_AGENTS_KEY).is_ok());
    let refused = open(&list, &AGENTS_KEY)
        .err()
        .expect("signed with the test key");
    assert!(format!("{refused:#}").contains("signature"), "{refused:#}");
}

/// A list another key signed, one older than the last taken and one for a newer ccd change nothing.
#[tokio::test]
async fn a_list_that_is_not_ours_or_is_behind_is_refused() {
    let rig = Rig::new();
    let first = rig.release(&AgentKind::Claude, "2.1.400", "2.1.400");
    let second = rig.release(&AgentKind::Claude, "2.1.401", "2.1.401");
    rig.list(5, &[(&AgentKind::Claude, first)]);
    rig.refresh(&[]).await.unwrap();
    let kept = at("2.1.400", &["2.1.400"]);

    let payload = |serial: u64, ccd: &str| serde_json::json!({ "serial": serial, "ccd": ccd, "agents": { "claude": second.clone() } });
    for (seed, serial, ccd, why) in [
        (b"another key, not the list's key!", 6, "0.0.1", "signature"),
        (TEST_SEED, 4, "0.0.1", "serial 4"),
        (TEST_SEED, 6, "999.0.0", "999.0.0"),
    ] {
        rig.publish(seed, payload(serial, ccd));
        let refused = format!("{:#}", rig.refresh(&[]).await.unwrap_err());
        assert!(refused.contains(why), "{refused}");
        assert_eq!(rig.state(&AgentKind::Claude), kept, "{why}");
    }
}

/// A file that is not the one the list names, and one that says another version, change nothing; neither holds the
/// other agent back.
#[tokio::test]
async fn a_fetch_that_fails_changes_nothing_and_is_tried_again() {
    let rig = Rig::new();
    let first = rig.release(&AgentKind::Claude, "2.1.400", "2.1.400");
    rig.list(1, &[(&AgentKind::Claude, first)]);
    rig.refresh(&[]).await.unwrap();

    let mut wrong_hash = rig.release(&AgentKind::Claude, "2.1.401", "2.1.401");
    wrong_hash["files"][PLATFORM.0]["sha256"] = "0".repeat(64).into();
    let codex = rig.release(&AgentKind::Codex, "0.200.0", "codex-cli 0.200.0");
    rig.list(
        2,
        &[(&AgentKind::Claude, wrong_hash), (&AgentKind::Codex, codex)],
    );
    rig.refresh(&[]).await.unwrap();
    assert_eq!(rig.state(&AgentKind::Claude), at("2.1.400", &["2.1.400"]));
    assert_eq!(rig.state(&AgentKind::Codex), at("0.200.0", &["0.200.0"]));

    let lies = rig.release(&AgentKind::Claude, "2.1.402", "2.1.9");
    rig.list(3, &[(&AgentKind::Claude, lies)]);
    rig.refresh(&[]).await.unwrap();
    assert_eq!(rig.state(&AgentKind::Claude), at("2.1.400", &["2.1.400"]));

    let right = rig.release(&AgentKind::Claude, "2.1.402", "2.1.402");
    rig.list(4, &[(&AgentKind::Claude, right)]);
    rig.refresh(&[]).await.unwrap();
    assert_eq!(rig.state(&AgentKind::Claude), at("2.1.402", &["2.1.402"]));
}

/// A file that did not install is not fetched again while the list names it, read after read; a download that did not
/// arrive is, and so is a version the list names another file for.
#[tokio::test]
async fn a_file_that_did_not_install_is_not_fetched_again() {
    let rig = Rig::new();
    let claude = AgentKind::Claude;
    let fetches = || {
        let fetched = rig.fetched.lock().unwrap();
        fetched
            .iter()
            .filter(|url| url.as_str() != LIST_URL)
            .count()
    };
    let broken = rig.release(&claude, "2.1.401", "2.1.9");
    let url = vendor_url(&claude, "2.1.401");
    let file = rig.published.lock().unwrap().remove(&url).unwrap();
    rig.list(1, &[(&claude, broken)]);
    for _ in 0..2 {
        rig.refresh(&[]).await.unwrap();
    }
    assert_eq!(fetches(), 2, "a download that failed is tried again");
    rig.published.lock().unwrap().insert(url, file);
    for _ in 0..3 {
        rig.refresh(&[]).await.unwrap();
    }
    assert_eq!(fetches(), 3, "its file did not install");
    assert_eq!(rig.state(&claude), (None, Vec::new()));

    let fixed = rig.release(&claude, "2.1.401", "2.1.401");
    rig.list(2, &[(&claude, fixed)]);
    rig.refresh(&[]).await.unwrap();
    assert_eq!(rig.state(&claude), at("2.1.401", &["2.1.401"]));
}

/// A copy is kept while its version is approved or a live run runs it, and removed otherwise; a list that goes back
/// takes effect even before the older version is there.
#[tokio::test]
async fn copies_nothing_needs_are_removed_and_a_withdrawal_takes_effect_at_once() {
    let rig = Rig::new();
    for (serial, version, running) in [
        (1, "2.1.400", &[][..]),
        (2, "2.1.401", &["2.1.400"][..]),
        (3, "2.1.402", &["2.1.400"][..]),
    ] {
        let release = rig.release(&AgentKind::Claude, version, version);
        rig.list(serial, &[(&AgentKind::Claude, release)]);
        rig.refresh(running).await.unwrap();
    }
    assert_eq!(
        rig.state(&AgentKind::Claude),
        at("2.1.402", &["2.1.400", "2.1.402"])
    );

    let mut back = rig.release(&AgentKind::Claude, "2.1.399", "2.1.399");
    back["files"][PLATFORM.0]["sha256"] = "0".repeat(64).into();
    rig.list(4, &[(&AgentKind::Claude, back)]);
    rig.refresh(&[]).await.unwrap();
    assert_eq!(rig.state(&AgentKind::Claude), at("2.1.399", &[]));
}

/// Where no copy would be run, none is fetched, and the list's version is in force all the same.
#[tokio::test]
async fn nothing_is_fetched_for_a_copy_that_would_not_be_run() {
    let rig = Rig::new();
    let release = rig.release(&AgentKind::Claude, "2.1.400", "2.1.400");
    rig.list(1, &[(&AgentKind::Claude, release)]);
    rig.refresh_wanting(false, &[]).await.unwrap();
    assert_eq!(rig.state(&AgentKind::Claude), at("2.1.400", &[]));
    assert_eq!(*rig.fetched.lock().unwrap(), [LIST_URL]);
}

/// A computer with its own agents, installed as a vendor installs them, and our copies of an approved version.
struct Computer {
    dir: tempfile::TempDir,
}

impl Computer {
    fn new() -> Computer {
        let computer = Computer {
            dir: tempfile::TempDir::new().unwrap(),
        };
        std::fs::create_dir_all(computer.home().join("path")).unwrap();
        computer
    }

    fn home(&self) -> PathBuf {
        self.dir.path().join("home")
    }

    fn environment(&self) -> HashMap<OsString, OsString> {
        [
            ("HOME", self.home().into_os_string()),
            (
                "CODECONNECT_HOME",
                self.dir.path().join("root").into_os_string(),
            ),
            ("PATH", "/usr/bin:/bin".into()),
        ]
        .into_iter()
        .map(|(name, value)| (OsString::from(name), value))
        .collect()
    }

    /// Install `agent` saying `says` at `at` under the home folder, linked into the `PATH`.
    fn own(&self, agent: &AgentKind, at: &str, says: &str) -> PathBuf {
        let program = self.home().join(at);
        std::fs::create_dir_all(program.parent().unwrap()).unwrap();
        executable(&program, &format!("#!/bin/sh\necho '{says}'\n"));
        let link = self.home().join("path").join(agent.as_str());
        let _ = std::fs::remove_file(&link);
        std::os::unix::fs::symlink(&program, &link).unwrap();
        link
    }

    /// Put our copy of `agent` at `version` in force.
    fn copy(&self, agent: &AgentKind, version: &str) -> PathBuf {
        let root = self.dir.path().join("root");
        let copy = program(&root, agent, version);
        std::fs::create_dir_all(copy.parent().unwrap()).unwrap();
        executable(&copy, "#!/bin/sh\n");
        std::fs::write(folder(&root, agent).join("approved"), version).unwrap();
        copy
    }

    fn start_runs(&self, agent: &AgentKind, configured: Option<&Path>) -> Option<PathBuf> {
        let path = self.home().join("path");
        let pick = match agent {
            AgentKind::Codex => crate::start_session::codex_path_in,
            _ => crate::start_session::claude_path_in,
        };
        pick(
            &self.environment(),
            configured.and_then(Path::to_str),
            path.to_str(),
        )
    }
}

/// Updates turned off in the person's shell profile keep their own Claude Code, which every start's read of the shell's
/// `PATH` sees.
#[tokio::test]
async fn updates_turned_off_in_the_shell_profile_keep_the_persons_own() {
    let computer = Computer::new();
    let claude = AgentKind::Claude;
    let ours = computer.copy(&claude, "2.1.400");
    let own = computer.own(&claude, NATIVE, "2.1.300 (Claude Code)");
    let mut environment = computer.environment();
    environment.insert("SHELL".into(), "/bin/sh".into());
    let profile = computer.home().join(".profile");
    for (text, expected) in [
        ("export DISABLE_AUTOUPDATER=1\n", &own),
        ("", &ours),
        ("export DISABLE_UPDATES=1\necho welcome\n", &own),
    ] {
        std::fs::write(&profile, text).unwrap();
        let read = crate::start_session::login_shell_path(&environment).await;
        assert!(read.is_some_and(|path| path.contains("/usr/bin")), "{text}");
        let path = computer.home().join("path");
        let runs = crate::start_session::claude_path_in(&environment, None, path.to_str());
        assert_eq!(runs.as_ref(), Some(expected), "{text:?}");
    }
}

/// The first start after ccd starts reads the shell before it chooses its program.
#[tokio::test]
async fn the_first_start_sees_updates_turned_off_in_the_shell_profile() {
    for (off, takes_ours) in [("export DISABLE_UPDATES=1\n", false), ("", true)] {
        let computer = Computer::new();
        let claude = AgentKind::Claude;
        let ours = computer.copy(&claude, "2.1.400");
        executable(&ours, "#!/bin/sh\necho '2.1.400 (Claude Code)'\n");
        let own = computer.own(&claude, NATIVE, "2.1.300 (Claude Code)");
        let mut environment = computer.environment();
        environment.insert("SHELL".into(), "/bin/sh".into());
        let path = computer.home().join("path");
        let profile = format!("{off}PATH='{}:/usr/bin:/bin'\n", path.display());
        std::fs::write(computer.home().join(".profile"), profile).unwrap();
        let ready = crate::start_session::claude_probe(&environment, None, None)
            .await
            .unwrap();
        assert_eq!(ready.path, if takes_ours { ours } else { own }, "{off:?}");
    }
}

const NATIVE: &str = ".local/share/claude/versions/2.1.300";
const NPM: &str = "npm/lib/node_modules/@openai/codex/bin/codex";

/// Our copy is run in place of an older vendor install of either agent, and of any install too old to start.
#[test]
fn our_copy_replaces_an_older_vendor_install_and_any_too_old_to_start() {
    let computer = Computer::new();
    let claude = AgentKind::Claude;
    let ours = computer.copy(&claude, "2.1.400");
    assert_eq!(computer.start_runs(&claude, None), None, "not installed");
    for (at, says, takes_ours) in [
        (NATIVE, "2.1.300 (Claude Code)", true),
        (".claude/local/claude", "2.1.399 (Claude Code)", true),
        (
            "a/node_modules/@anthropic-ai/claude-code/bin/claude.exe",
            "2.1.300",
            true,
        ),
        (
            "homebrew/Caskroom/claude-code/2.1.300/claude",
            "2.1.300",
            true,
        ),
        (NATIVE, "2.1.400 (Claude Code)", false),
        (NATIVE, "2.1.401 (Claude Code)", false),
        (NATIVE, "no version here", false),
        ("tools/claude", "2.1.268 (Claude Code)", false),
        ("tools/claude", "2.1.267 (Claude Code)", true),
    ] {
        let own = computer.own(&claude, at, says);
        let expected = if takes_ours { &ours } else { &own };
        assert_eq!(
            computer.start_runs(&claude, None).as_ref(),
            Some(expected),
            "{at}: {says}"
        );
    }
    let own = computer.own(&claude, "tools/claude", "2.1.267 (Claude Code)");
    assert_eq!(
        computer.start_runs(&claude, Some(&own)),
        Some(own.clone()),
        "config.json's claude is run as it is"
    );
    std::fs::remove_file(&ours).unwrap();
    assert_eq!(computer.start_runs(&claude, None), Some(own), "no copy yet");

    let codex = AgentKind::Codex;
    let ours = computer.copy(&codex, "0.200.0");
    for (at, says) in [
        (NPM, "codex-cli 0.174.0"),
        ("tools/codex", "codex-cli 0.166.9"),
    ] {
        computer.own(&codex, at, says);
        assert_eq!(computer.start_runs(&codex, None), Some(ours.clone()));
    }
    let own = computer.own(&codex, NPM, "codex-cli 0.200.0");
    assert_eq!(computer.start_runs(&codex, None), Some(own));
}

/// Each way of telling an agent not to update keeps the person's own.
#[test]
fn an_install_told_not_to_update_is_run_as_it_is() {
    let computer = Computer::new();
    let claude = AgentKind::Claude;
    let ours = computer.copy(&claude, "2.1.400");
    let own = computer.own(&claude, NATIVE, "2.1.300 (Claude Code)");
    let settings = computer.home().join(".claude/settings.json");
    std::fs::create_dir_all(settings.parent().unwrap()).unwrap();
    for (text, off) in [
        (r#"{"autoUpdatesChannel":"latest","env":{}}"#, false),
        (r#"{"autoUpdatesChannel":"stable"}"#, true),
        (r#"{"env":{"DISABLE_UPDATES":"1"}}"#, true),
        (r#"{"env":{"DISABLE_AUTOUPDATER":"1"}}"#, true),
        ("not json", true),
    ] {
        std::fs::write(&settings, text).unwrap();
        let expected = if off { &own } else { &ours };
        assert_eq!(
            computer.start_runs(&claude, None).as_ref(),
            Some(expected),
            "{text}"
        );
    }
    let old = computer.own(&claude, "tools/claude", "2.1.267 (Claude Code)");
    assert_eq!(
        computer.start_runs(&claude, None),
        Some(old),
        "too old to start, and still the person's choice"
    );
    std::fs::remove_file(&settings).unwrap();
    for name in ["DISABLE_UPDATES", "DISABLE_AUTOUPDATER"] {
        let mut environment = computer.environment();
        assert!(!updates_off(&claude, &environment, &settings));
        environment.insert(name.into(), "1".into());
        assert!(updates_off(&claude, &environment, &settings), "{name}");
    }
    let managed = computer.home().join("managed.json");
    std::fs::write(&managed, r#"{"autoUpdatesChannel":"stable"}"#).unwrap();
    assert!(updates_off(&claude, &computer.environment(), &managed));

    let codex = AgentKind::Codex;
    let ours = computer.copy(&codex, "0.200.0");
    let own = computer.own(&codex, NPM, "codex-cli 0.174.0");
    let config = computer.home().join(".codex/config.toml");
    std::fs::create_dir_all(config.parent().unwrap()).unwrap();
    for (text, off) in [
        ("check_for_update_on_startup = false # mine\n", true),
        ("check_for_update_on_startup = true\n", false),
        ("[profiles.a]\ncheck_for_update_on_startup = false\n", false),
    ] {
        std::fs::write(&config, text).unwrap();
        let expected = if off { &own } else { &ours };
        assert_eq!(
            computer.start_runs(&codex, None).as_ref(),
            Some(expected),
            "{text}"
        );
    }
}

/// An update of the person's own install is seen, though npm gives the new file the old one's size and time.
#[test]
fn an_updated_install_is_asked_its_version_again() {
    let computer = Computer::new();
    let codex = AgentKind::Codex;
    let ours = computer.copy(&codex, "0.200.0");
    let program = computer.home().join(NPM);
    let fixed = std::time::UNIX_EPOCH + Duration::from_secs(499_162_500);
    let install = |says: &str| {
        let _ = std::fs::remove_file(&program);
        let own = computer.own(&codex, NPM, says);
        std::fs::File::options()
            .write(true)
            .open(&program)
            .unwrap()
            .set_modified(fixed)
            .unwrap();
        own
    };
    install("codex-cli 0.174.0");
    assert_eq!(computer.start_runs(&codex, None), Some(ours));
    let own = install("codex-cli 0.201.0");
    assert_eq!(computer.start_runs(&codex, None), Some(own));
}

/// A sandbox's pinned CLI is an npm install, replaced as any. A start while its newer copy is downloading runs the
/// pinned one, and one after it the copy.
#[tokio::test]
async fn a_start_during_a_download_runs_the_pinned_cli() {
    let rig = Rig::new();
    let computer = Computer::new();
    let claude = AgentKind::Claude;
    let release = rig.release(&claude, "2.1.400", "2.1.400");
    rig.list(1, &[(&claude, release)]);
    let pinned = computer.own(
        &claude,
        "opt/node/lib/node_modules/@anthropic-ai/claude-code/bin/claude.exe",
        "2.1.300 (Claude Code)",
    );
    let (downloading, finish) = (tokio::sync::Notify::new(), tokio::sync::Notify::new());
    let fetch = |url: String, into: PathBuf, _: u64| {
        let file = rig.published.lock().unwrap()[&url].clone();
        let (downloading, finish) = (&downloading, &finish);
        async move {
            if url != LIST_URL {
                downloading.notify_one();
                finish.notified().await;
            }
            std::fs::copy(file, into)?;
            Ok(())
        }
    };
    let root = computer.dir.path().join("root");
    let (environment, running) = (rig.environment(), HashSet::new());
    let refreshing = refresh(
        &root,
        &environment,
        &TEST_AGENTS_KEY,
        fetch,
        |_, _| true,
        &running,
    );
    tokio::pin!(refreshing);
    tokio::select! {
        done = &mut refreshing => panic!("finished without its download: {done:?}"),
        () = downloading.notified() => {}
    }
    assert_eq!(computer.start_runs(&claude, None), Some(pinned));
    finish.notify_one();
    refreshing.await.unwrap();
    assert_eq!(
        computer.start_runs(&claude, None),
        Some(program(&root, &claude, "2.1.400"))
    );
}
