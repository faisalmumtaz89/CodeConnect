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
        Temp(dir.canonicalize().unwrap())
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

/// `program` with `args`, run on the account folder `slot` (its XDG folders) in `home`'s environment, to its end
/// within 90 s; its output kept in files, so a long output never stalls it.
fn run(program: &Path, home: &Path, slot: &Path, args: &[&str]) -> std::process::Output {
    let out = home.join(format!("{}.out", protocol::uid::new().unwrap()));
    let err = out.with_extension("err");
    let mut child = std::process::Command::new(program)
        .env_clear()
        .envs(isolated(home))
        .env("XDG_DATA_HOME", slot)
        .env("XDG_STATE_HOME", slot.join("state"))
        .env("XDG_CACHE_HOME", slot.join("cache"))
        .env("XDG_CONFIG_HOME", slot.join("config"))
        .args(args)
        .current_dir(home)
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
