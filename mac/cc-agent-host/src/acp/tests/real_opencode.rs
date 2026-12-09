//! The host's opening of a real OpenCode, each test ignored unless asked for (`--ignored`), on the binary named by
//! `CODECONNECT_TEST_OPENCODE_1` (a 1.x) or `CODECONNECT_TEST_OPENCODE_2` (a 2.x). Each runs it in folders of its own:
//! a temporary HOME with every XDG folder inside it, and nothing of the person's environment.

use std::cell::RefCell;
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::time::{Duration, Instant};

use protocol::acp::AcpProvider;
use protocol::agent::AgentKind;
use protocol::host::{FromHost, OutcomeStatus, Trust};
use serde_json::Value;

use super::super::driver::{drive_acp_io, AcpDriver};
use super::super::handshake::build_spawn_plan;
use super::scripted_agent::base_options;
use crate::link::{Facts, Link};
use crate::{Driver, HostState};

/// The OpenCode the variable `name` names; a test that runs a real OpenCode is not run without it.
fn real(name: &str) -> PathBuf {
    std::env::var_os(name)
        .map(PathBuf::from)
        .unwrap_or_else(|| panic!("set {name} to a real OpenCode binary to run this test"))
}

/// A temporary folder, removed when dropped.
struct Temp(PathBuf);

impl Drop for Temp {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// The model a frame says the session is on, where it says one: its opening's or a settings change's.
fn current_model(frame: &FromHost) -> Option<String> {
    let FromHost::Acp { message, .. } = frame else {
        return None;
    };
    message
        .pointer("/result/configOptions")
        .or_else(|| message.pointer("/params/update/configOptions"))
        .and_then(Value::as_array)
        .and_then(|options| options.iter().find(|option| option["category"] == "model"))
        .and_then(|option| option["currentValue"].as_str())
        .or_else(|| {
            message
                .pointer("/result/models/currentModelId")
                .and_then(Value::as_str)
        })
        .map(str::to_owned)
}

/// The environment a test runs a real OpenCode in: a temporary `home`, the account folder `slot` (its XDG folders),
/// and nothing of the person's.
fn environment(home: &Path, slot: &Path) -> Vec<(&'static str, PathBuf)> {
    vec![
        ("HOME", home.to_owned()),
        ("PATH", "/usr/bin:/bin".into()),
        ("BROWSER", "/usr/bin/true".into()),
        ("OPENCODE_DISABLE_AUTOUPDATE", "1".into()),
        ("XDG_DATA_HOME", slot.to_owned()),
        ("XDG_STATE_HOME", slot.join("state")),
        ("XDG_CACHE_HOME", slot.join("cache")),
        ("XDG_CONFIG_HOME", slot.join("config")),
    ]
}

/// The models ChatGPT serves a ChatGPT account through Codex, best first (a ChatGPT Free account's, 12-09).
const SERVED: [&str; 2] = ["openai/gpt-6-luna", "openai/gpt-5.6-luna"];

/// A real OpenCode on an account signed in to ChatGPT alone (a ChatGPT sign-in no service is asked about), opened by
/// the host with no model chosen and the models ChatGPT serves the account ([`SERVED`]): it starts on the first of
/// those it offers, not on OpenCode's own choice, and its menu holds OpenAI's models and the one it is on, not
/// OpenCode's free ones. `two`: the program is OpenCode 2, which keeps its sign-ins in its database.
async fn starts_on_its_subscriptions_model(program: PathBuf, two: bool) {
    let temp = Temp(std::env::temp_dir().join(protocol::uid::new().unwrap()));
    let (home, slot, project) = (
        temp.0.join("home"),
        temp.0.join("slot"),
        temp.0.join("project"),
    );
    for folder in [&home, &slot.join("opencode"), &project] {
        std::fs::create_dir_all(folder).unwrap();
    }
    if two {
        // A first run makes the database; the sign-in is kept in it as OpenCode 2 keeps a ChatGPT one (its own import of
        // a 1.x sign-in, `import_legacy_credentials`, writes this row).
        let made = std::process::Command::new(&program)
            .args(["session", "list", "--standalone"])
            .env_clear()
            .envs(environment(&home, &slot))
            .current_dir(&project)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
            .unwrap();
        assert!(made.success());
        rusqlite::Connection::open(slot.join("opencode/opencode.db"))
            .unwrap()
            .execute(
                "INSERT INTO credential (id, integration_id, label, value, time_created, time_updated) \
                 VALUES ('cred_fake', 'openai', 'OAuth', ?1, 1, 1)",
                [r#"{"type":"oauth","methodID":"chatgpt-browser","refresh":"fake-refresh","access":"fake-access","expires":4102444800000,"metadata":{"accountID":"acct"}}"#],
            )
            .unwrap();
    } else {
        std::fs::write(
            slot.join("opencode/auth.json"),
            r#"{"openai":{"type":"oauth","access":"fake-access","refresh":"fake-refresh","expires":4102444800000,"accountId":"acct"}}"#,
        )
        .unwrap();
    }
    let spec = AcpProvider::OpenCode.spec();
    let mut options = base_options(Trust::Trusted);
    options.agent = AgentKind::Acp(AcpProvider::OpenCode);
    options.claude_path = program.display().to_string();
    options.cwd = project.display().to_string();
    options.model_providers = vec!["openai".into()];
    options.served_models = SERVED.map(str::to_owned).to_vec();
    let plan = build_spawn_plan(spec, &options, |_| None).unwrap();
    let mut child = tokio::process::Command::new(&plan.program)
        .args(&plan.args)
        .env_clear()
        .envs(environment(&home, &slot))
        .envs(plan.env_set.iter().map(|(name, value)| (name, value)))
        .current_dir(&project)
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    let (stdout, stdin) = (child.stdout.take().unwrap(), child.stdin.take().unwrap());
    let frames =
        tokio::task::LocalSet::new()
            .run_until(async move {
                let (_exited, exit_rx) = tokio::sync::oneshot::channel();
                let state = Rc::new(RefCell::new(HostState {
                    link: Link::new(),
                    facts: Facts::default(),
                    driver: Driver::Acp(AcpDriver::new(
                        spec,
                        "start-1".into(),
                        String::new(),
                        options,
                    )),
                }));
                let driver = tokio::task::spawn_local(drive_acp_io(
                    Rc::clone(&state),
                    stdout,
                    stdin,
                    exit_rx,
                    false,
                ));
                let deadline = Instant::now() + Duration::from_secs(90);
                while !state.borrow().link.kept_frames().iter().any(
                    |frame| matches!(frame, FromHost::Outcome { uuid, .. } if uuid == "start-1"),
                ) {
                    assert!(
                        Instant::now() < deadline,
                        "no start outcome: {:?}",
                        state.borrow().link.kept_frames()
                    );
                    tokio::time::sleep(Duration::from_millis(50)).await;
                }
                let frames = state.borrow().link.kept_frames();
                driver.abort();
                frames
            })
            .await;
    drop(child);
    let Some(FromHost::Outcome {
        status,
        detail,
        initialize: Some(answer),
        ..
    }) = frames
        .iter()
        .find(|frame| matches!(frame, FromHost::Outcome { uuid, .. } if uuid == "start-1"))
    else {
        panic!("no start outcome with menus: {frames:?}");
    };
    assert_eq!(*status, OutcomeStatus::Done, "{detail:?}");
    let current = frames.iter().rev().find_map(current_model);
    let menu: Vec<&str> = answer
        .models
        .iter()
        .filter_map(|model| model["value"].as_str())
        .collect();
    let others: Vec<&&str> = menu
        .iter()
        .filter(|model| !model.starts_with("openai/") && Some(**model) != current.as_deref())
        .collect();
    let served = SERVED.into_iter().find(|model| menu.contains(model));
    assert!(
        served.is_some() && current.as_deref() == served && others.is_empty(),
        "{}: on {current:?}, not {served:?}; {} of its {} menu models are not OpenAI's: {:?}",
        program.display(),
        others.len(),
        menu.len(),
        others.iter().take(5).collect::<Vec<_>>()
    );
}

#[tokio::test]
#[ignore = "runs a real OpenCode 2 (CODECONNECT_TEST_OPENCODE_2)"]
async fn a_real_opencode_2_starts_on_its_subscriptions_model() {
    starts_on_its_subscriptions_model(real("CODECONNECT_TEST_OPENCODE_2"), true).await;
}

#[tokio::test]
#[ignore = "runs a real OpenCode 1 (CODECONNECT_TEST_OPENCODE_1)"]
async fn a_real_opencode_1_starts_on_its_subscriptions_model() {
    starts_on_its_subscriptions_model(real("CODECONNECT_TEST_OPENCODE_1"), false).await;
}
