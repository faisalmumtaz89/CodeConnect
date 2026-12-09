//! Tests that run a real OpenCode, each ignored unless asked for (`--ignored`), on the binary named by
//! `CODECONNECT_TEST_OPENCODE_1` (a 1.x) or `CODECONNECT_TEST_OPENCODE_2` (a 2.x). Each runs it in folders of its own:
//! a temporary HOME with every XDG folder inside it, and nothing of the person's environment.

use super::*;
use std::io::{BufRead, BufReader, Read, Write};
use std::process::Stdio;
use std::time::{Duration, Instant};

/// The OpenCode the variable `name` names; a test that runs a real OpenCode is not run without it.
fn real(name: &str) -> PathBuf {
    std::env::var_os(name)
        .map(PathBuf::from)
        .unwrap_or_else(|| panic!("set {name} to a real OpenCode binary to run this test"))
}

/// A temporary folder, removed when dropped.
struct Temp(PathBuf);

impl Temp {
    fn new() -> Temp {
        let dir = std::env::temp_dir().join(protocol::uid::new().unwrap());
        std::fs::create_dir_all(&dir).unwrap();
        Temp(dir)
    }
}

impl Drop for Temp {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// The environment a test runs a real OpenCode in: a temporary `home`, and nothing of the person's.
fn isolated(home: &Path) -> HashMap<OsString, OsString> {
    HashMap::from([
        ("HOME".into(), home.as_os_str().into()),
        ("SHELL".into(), "/bin/sh".into()),
        ("PATH".into(), "/usr/bin:/bin".into()),
        ("BROWSER".into(), "/usr/bin/true".into()),
        ("OPENCODE_DISABLE_AUTOUPDATE".into(), "1".into()),
    ])
}

/// `program` on the account folder `slot` (its XDG folders) in `home`'s environment.
fn command(program: &Path, home: &Path, slot: &Path) -> std::process::Command {
    let mut command = std::process::Command::new(program);
    command
        .env_clear()
        .envs(isolated(home))
        .env("XDG_DATA_HOME", slot)
        .env("XDG_STATE_HOME", slot.join("state"))
        .env("XDG_CACHE_HOME", slot.join("cache"))
        .env("XDG_CONFIG_HOME", slot.join("config"))
        .current_dir(home);
    command
}

/// `program` with `args`, run on the account folder `slot`, to its end within 90 s; its output kept in files, so a
/// long output never stalls it.
fn run(program: &Path, home: &Path, slot: &Path, args: &[&str]) -> std::process::Output {
    let out = home.join(format!("{}.out", protocol::uid::new().unwrap()));
    let err = out.with_extension("err");
    let mut child = command(program, home, slot)
        .args(args)
        .stdin(Stdio::null())
        .stdout(std::fs::File::create(&out).unwrap())
        .stderr(std::fs::File::create(&err).unwrap())
        .spawn()
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(90);
    let status = loop {
        if let Some(status) = child.try_wait().unwrap() {
            break status;
        }
        if Instant::now() > deadline {
            let _ = child.kill();
            panic!("OpenCode {args:?} did not finish within 90 s");
        }
        std::thread::sleep(Duration::from_millis(50));
    };
    std::process::Output {
        status,
        stdout: std::fs::read(&out).unwrap(),
        stderr: std::fs::read(&err).unwrap(),
    }
}

/// The access token the mock OpenCode Console gives, whose bytes a test looks for.
const MARKER: &str = "oc-access-SECRET-MARKER-123";

/// A mock OpenCode Console on a local port, answering the device sign-in as OpenCode 2.4.6's console does
/// (`core/src/plugin/provider/opencode.ts`) and 404 to anything else.
struct Console {
    port: u16,
}

impl Console {
    fn start() -> Console {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        std::thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                std::thread::spawn(move || answer(stream, port));
            }
        });
        Console { port }
    }

    fn server(&self) -> String {
        format!("server=http://127.0.0.1:{}", self.port)
    }
}

fn answer(mut stream: std::net::TcpStream, port: u16) -> std::io::Result<()> {
    let mut reader = BufReader::new(stream.try_clone()?);
    let mut request = String::new();
    reader.read_line(&mut request)?;
    let mut length = 0;
    loop {
        let mut header = String::new();
        reader.read_line(&mut header)?;
        let header = header.trim_end().to_ascii_lowercase();
        if header.is_empty() {
            break;
        }
        if let Some(value) = header.strip_prefix("content-length:") {
            length = value.trim().parse().unwrap_or(0);
        }
    }
    reader.read_exact(&mut vec![0; length])?;
    let mut words = request.split_whitespace();
    let (method, path) = (words.next(), words.next().and_then(|p| p.split('?').next()));
    let (status, body) = match (method, path) {
        (Some("POST"), Some("/auth/device/code")) => (
            "200 OK",
            format!(
                r#"{{"device_code":"dev","user_code":"MOCK-CODE","verification_uri_complete":"http://127.0.0.1:{port}/device?user_code=MOCK-CODE","expires_in":600,"interval":1}}"#
            ),
        ),
        (Some("POST"), Some("/auth/device/token")) => (
            "200 OK",
            format!(
                r#"{{"access_token":"{MARKER}","refresh_token":"oc-refresh-SECRET-MARKER-456","expires_in":3600,"org_id":null}}"#
            ),
        ),
        (Some("GET"), Some("/api/user")) => (
            "200 OK",
            r#"{"id":"usr_mock","email":"mock@example.invalid"}"#.to_owned(),
        ),
        (Some("GET"), Some("/api/orgs")) => (
            "200 OK",
            r#"[{"id":"org_mock","name":"Mock Org"}]"#.to_owned(),
        ),
        _ => ("404 Not Found", r#"{"error":"not found"}"#.to_owned()),
    };
    write!(
        stream,
        "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    )
}

/// A real OpenCode 2 signed in to an OpenCode account by its device flow, against `console`, in the account folder
/// `slot`.
fn device_login(program: &Path, home: &Path, slot: &Path, console: &Console) {
    let said = run(
        program,
        home,
        slot,
        &[
            "auth",
            "login",
            "opencode",
            "--method",
            "device",
            "--answer",
            &console.server(),
            "--standalone",
        ],
    );
    assert!(
        said.status.success(),
        "{}\n{}",
        String::from_utf8_lossy(&said.stdout),
        String::from_utf8_lossy(&said.stderr)
    );
}

/// A real OpenCode 2's sign-in to an OpenCode account is the one the sign-in chose, named by what OpenCode kept of
/// the account.
#[test]
#[ignore = "runs a real OpenCode 2 (CODECONNECT_TEST_OPENCODE_2)"]
fn a_real_opencode_2_sign_in_is_the_one_chosen() {
    let program = real("CODECONNECT_TEST_OPENCODE_2");
    let temp = Temp::new();
    let slot = temp.0.join("slot");
    std::fs::create_dir_all(&slot).unwrap();
    device_login(&program, &temp.0, &slot, &Console::start());
    let saved = opencode::chosen_sign_in(&slot, opencode::Choice::OpenCode);
    assert!(saved.is_some(), "{:?}", opencode::subscription(&slot));
    let saved = saved.unwrap();
    assert_eq!(saved.access, MARKER);
    assert_eq!(
        saved
            .metadata
            .as_ref()
            .and_then(|metadata| metadata["accountID"].as_str()),
        Some("usr_mock"),
        "{:?}",
        saved.metadata
    );
}

/// A real OpenCode run over ACP (`opencode acp`), on the account folder `slot` in the project folder `project`,
/// initialized; ended when dropped, a test that fails included.
struct Acp {
    child: std::process::Child,
    input: std::process::ChildStdin,
    lines: std::sync::mpsc::Receiver<String>,
    next: u64,
}

impl Acp {
    fn start(program: &Path, home: &Path, slot: &Path, project: &Path) -> Acp {
        let mut child = command(program, home, slot)
            .arg("acp")
            .current_dir(project)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let input = child.stdin.take().unwrap();
        let output = child.stdout.take().unwrap();
        let (send, lines) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            for line in BufReader::new(output).lines().map_while(Result::ok) {
                if send.send(line).is_err() {
                    break;
                }
            }
        });
        let mut acp = Acp {
            child,
            input,
            lines,
            next: 1,
        };
        acp.call(
            "initialize",
            serde_json::json!({"protocolVersion": 1, "clientCapabilities": {}}),
        )
        .expect("initialize");
        acp
    }

    /// Asks `method` with `params`, not waiting for the answer: its id.
    fn send(&mut self, method: &str, params: serde_json::Value) -> u64 {
        let id = self.next;
        self.next += 1;
        let call =
            serde_json::json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params});
        writeln!(self.input, "{call}").unwrap();
        id
    }

    /// Its answer to `method` with `params`, within 90 s: its result, or its error.
    fn call(
        &mut self,
        method: &str,
        params: serde_json::Value,
    ) -> Result<serde_json::Value, serde_json::Value> {
        let id = self.send(method, params);
        let deadline = Instant::now() + Duration::from_secs(90);
        loop {
            let line = self
                .lines
                .recv_timeout(deadline.saturating_duration_since(Instant::now()))
                .unwrap_or_else(|_| panic!("OpenCode did not answer {method}"));
            let Ok(reply) = serde_json::from_str::<serde_json::Value>(&line) else {
                continue;
            };
            if reply["id"] == id {
                return match reply.get("error") {
                    Some(error) => Err(error.clone()),
                    None => Ok(reply["result"].clone()),
                };
            }
        }
    }
}

impl Drop for Acp {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// A real OpenCode's answer over ACP, on the account folder `slot` in the project folder `project`, to `method` with
/// `params`: its result, or its error.
fn acp(
    program: &Path,
    home: &Path,
    slot: &Path,
    project: &Path,
    method: &str,
    params: serde_json::Value,
) -> Result<serde_json::Value, serde_json::Value> {
    Acp::start(program, home, slot, project).call(method, params)
}

/// A session a real OpenCode opened on one account moves to another, as a switch of accounts moves it, and OpenCode
/// loads it there in the session's own project, as the switch's start does.
async fn moves_to_another_account(program: &Path) {
    let temp = Temp::new();
    let project = temp.0.join("project");
    std::fs::create_dir_all(&project).unwrap();
    let root = temp.0.join("root");
    let account = || {
        let id = protocol::uid::new().unwrap();
        AccountEnv::for_slot(&root, "opencode", &id, &id)
            .unwrap()
            .unwrap()
    };
    let (from, to) = (account(), account());
    let opened = acp(
        program,
        &temp.0,
        from.folder(),
        &project,
        "session/new",
        serde_json::json!({"cwd": project, "mcpServers": []}),
    )
    .expect("session/new");
    let id = opened["sessionId"]
        .as_str()
        .unwrap_or_else(|| panic!("no session id: {opened}"))
        .to_owned();
    let moved = carry_transcript(
        Some(&from),
        Some(&to),
        Transcript {
            agent: &AgentKind::Acp(protocol::acp::AcpProvider::OpenCode),
            id: &id,
            program,
            cwd: &project,
        },
        &isolated(&temp.0),
    )
    .await;
    assert!(moved.is_ok(), "{moved:?}");
    let loaded = acp(
        program,
        &temp.0,
        to.folder(),
        &project,
        "session/load",
        serde_json::json!({"sessionId": id, "cwd": project, "mcpServers": []}),
    );
    assert!(loaded.is_ok(), "{}: {loaded:?}", program.display());
}

#[tokio::test]
#[ignore = "runs a real OpenCode 2 (CODECONNECT_TEST_OPENCODE_2)"]
async fn a_real_opencode_2_session_moves_to_another_account() {
    moves_to_another_account(&real("CODECONNECT_TEST_OPENCODE_2")).await;
}

#[tokio::test]
#[ignore = "runs a real OpenCode 1 (CODECONNECT_TEST_OPENCODE_1)"]
async fn a_real_opencode_1_session_moves_to_another_account() {
    moves_to_another_account(&real("CODECONNECT_TEST_OPENCODE_1")).await;
}

/// A session a real OpenCode moved from one account to another, given a turn there, and moved back keeps that turn:
/// the account it ran on before ends with the newest copy, not its own older one. `export` is the program's own export
/// command. The turn is the person's words alone: OpenCode keeps them before it asks any model, and none needs to
/// answer.
async fn moves_back_with_its_newest_turn(program: &Path, export: &[&str]) {
    let temp = Temp::new();
    let project = temp.0.join("project");
    std::fs::create_dir_all(&project).unwrap();
    let root = temp.0.join("root");
    let account = || {
        let id = protocol::uid::new().unwrap();
        AccountEnv::for_slot(&root, "opencode", &id, &id)
            .unwrap()
            .unwrap()
    };
    let (first, second) = (account(), account());
    let opened = acp(
        program,
        &temp.0,
        first.folder(),
        &project,
        "session/new",
        serde_json::json!({"cwd": project, "mcpServers": []}),
    )
    .expect("session/new");
    let id = opened["sessionId"].as_str().unwrap().to_owned();
    let carry = |from: &AccountEnv, to: &AccountEnv| {
        let (from, to, id, project) = (from.clone(), to.clone(), id.clone(), project.clone());
        let environment = isolated(&temp.0);
        async move {
            carry_transcript(
                Some(&from),
                Some(&to),
                Transcript {
                    agent: &AgentKind::Acp(protocol::acp::AcpProvider::OpenCode),
                    id: &id,
                    program,
                    cwd: &project,
                },
                &environment,
            )
            .await
        }
    };
    let there = carry(&first, &second).await;
    assert!(there.is_ok(), "{there:?}");
    let words = format!(
        "the turn on the second account {}",
        protocol::uid::new().unwrap()
    );
    let mut args = export.to_vec();
    args.push(&id);
    let mut turn = Acp::start(program, &temp.0, second.folder(), &project);
    let loaded = turn.call(
        "session/load",
        serde_json::json!({"sessionId": id, "cwd": project, "mcpServers": []}),
    );
    assert!(loaded.is_ok(), "{loaded:?}");
    turn.send(
        "session/prompt",
        serde_json::json!({"sessionId": id, "prompt": [{"type": "text", "text": words}]}),
    );
    // The turn's words are kept before any model is asked: the second account's own export shows them.
    let deadline = Instant::now() + Duration::from_secs(60);
    while !String::from_utf8_lossy(&run(program, &temp.0, second.folder(), &args).stdout)
        .contains(&words)
    {
        assert!(
            Instant::now() < deadline,
            "the second account never kept the turn"
        );
        std::thread::sleep(Duration::from_millis(500));
    }
    drop(turn);
    let back = carry(&second, &first).await;
    assert!(back.is_ok(), "{back:?}");
    let exported = run(program, &temp.0, first.folder(), &args);
    assert!(
        String::from_utf8_lossy(&exported.stdout).contains(&words),
        "{}: the first account's copy has no turn from the second: {}",
        program.display(),
        String::from_utf8_lossy(&exported.stderr)
    );
}

#[tokio::test]
#[ignore = "runs a real OpenCode 2 (CODECONNECT_TEST_OPENCODE_2)"]
async fn a_real_opencode_2_session_moved_back_keeps_its_newest_turn() {
    moves_back_with_its_newest_turn(
        &real("CODECONNECT_TEST_OPENCODE_2"),
        &["session", "export", "--standalone"],
    )
    .await;
}

#[tokio::test]
#[ignore = "runs a real OpenCode 1 (CODECONNECT_TEST_OPENCODE_1)"]
async fn a_real_opencode_1_session_moved_back_keeps_its_newest_turn() {
    moves_back_with_its_newest_turn(&real("CODECONNECT_TEST_OPENCODE_1"), &["export"]).await;
}

/// The person's own OpenCode folders under `home` that exist.
fn made(home: &Path) -> Vec<&'static str> {
    [
        ".config/opencode",
        ".local/share/opencode",
        ".local/state/opencode",
        ".cache/opencode",
    ]
    .into_iter()
    .filter(|folder| home.join(folder).exists())
    .collect()
}

/// A real OpenCode, 1.x and 2.x, makes nothing in the person's own folders: not when its version is asked, with no
/// account, nor when an account's command runs (its models listed).
#[tokio::test]
#[ignore = "runs a real OpenCode 1 and 2 (CODECONNECT_TEST_OPENCODE_1, CODECONNECT_TEST_OPENCODE_2)"]
async fn a_real_opencode_makes_nothing_in_the_persons_own_folders() {
    let spec = protocol::acp::AcpProvider::OpenCode.spec();
    for program in [
        real("CODECONNECT_TEST_OPENCODE_1"),
        real("CODECONNECT_TEST_OPENCODE_2"),
    ] {
        let known = crate::start_session::KnownAgents::default();
        let asked = Temp::new();
        let version = crate::acp_probe::version_check_cached(
            spec,
            Some(&known),
            None,
            &isolated(&asked.0),
            &program,
        )
        .await;
        assert!(version.is_ok(), "{version:?}");
        // The version is kept, so the account's command below is the only run in its home.
        let listed = Temp::new();
        let id = protocol::uid::new().unwrap();
        let account = AccountEnv::for_slot(&listed.0.join("root"), "opencode", &id, &id)
            .unwrap()
            .unwrap();
        std::fs::create_dir_all(account.folder().join("opencode")).unwrap();
        std::fs::write(
            account.folder().join("opencode/auth.json"),
            r#"{"openai":{"type":"oauth","access":"a"}}"#,
        )
        .unwrap();
        let path = program.display().to_string();
        crate::acp_probe::probe_availability(
            protocol::acp::AcpProvider::OpenCode,
            &known,
            &isolated(&listed.0),
            Some(&account),
            Some(&path),
            None,
            None,
            true,
        )
        .await;
        assert_eq!(
            (made(&asked.0), made(&listed.0)),
            (Vec::new(), Vec::new()),
            "{}: (the version asked, an account's command)",
            program.display()
        );
    }
}

/// Clearing a real OpenCode 2 sign-in leaves none of its token's bytes in the account's database, though another
/// connection, as a running OpenCode's, has the database open.
#[test]
#[ignore = "runs a real OpenCode 2 (CODECONNECT_TEST_OPENCODE_2)"]
fn a_real_opencode_2_sign_in_is_cleared_while_its_database_is_open() {
    let program = real("CODECONNECT_TEST_OPENCODE_2");
    let temp = Temp::new();
    let slot = temp.0.join("slot");
    std::fs::create_dir_all(&slot).unwrap();
    device_login(&program, &temp.0, &slot, &Console::start());
    let database = slot.join("opencode/opencode.db");
    let held = rusqlite::Connection::open(&database).unwrap();
    let rows: i64 = held
        .query_row("SELECT count(*) FROM credential", [], |row| row.get(0))
        .unwrap();
    assert_eq!(rows, 1);
    opencode::clear_sign_in(&slot).unwrap();
    let holds = |path: &Path| {
        std::fs::read(path).is_ok_and(|bytes| {
            bytes
                .windows(MARKER.len())
                .any(|window| window == MARKER.as_bytes())
        })
    };
    let found = (
        holds(&database),
        holds(&slot.join("opencode/opencode.db-wal")),
    );
    drop(held);
    assert_eq!(
        found,
        (false, false),
        "the token in (opencode.db, opencode.db-wal)"
    );
}
