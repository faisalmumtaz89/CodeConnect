use super::*;
use base64::Engine;
use protocol::secret::Redacted;
use std::ffi::OsStr;
use std::process::Stdio;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, BufReader};

/// The subject and the verified email of the account's subscription profile.
pub(super) async fn identity(
    store: &Store,
    env: &HashMap<OsString, OsString>,
    program: &Path,
    home: &AccountEnv,
) -> Result<(String, String)> {
    let user = profile(store, env, program, home).await?;
    Ok((
        field(&user, "sub").context(IdentityUnavailable)?.to_owned(),
        field(&user, "email")
            .filter(|s| valid_email(s))
            .context(IdentityUnavailable)?
            .to_owned(),
    ))
}

/// Qwen's subscription service reads the grant from this slot and authenticates the profile itself.
pub(in crate::accounts) async fn profile(
    store: &Store,
    env: &HashMap<OsString, OsString>,
    program: &Path,
    home: &AccountEnv,
) -> Result<serde_json::Value> {
    let grant = private_json(&home.folder().join("subscription_credentials.json"))?;
    ensure!(
        grant["baseUrl"] == "https://auth.qwen.ai" && grant["clientId"] == "qwen-code-cli",
        IdentityUnavailable
    );
    let token: Redacted = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .encode(protocol::secret::random_bytes::<32>()?)
        .into();
    let mut args = vec![program.as_os_str()];
    args.extend(
        [
            "serve",
            "--hostname",
            "127.0.0.1",
            "--port",
            "0",
            "--require-auth",
            "--no-open",
            "--no-local-control",
        ]
        .map(OsStr::new),
    );
    let mut command = crate::start_session::agent_command(env, Some(home), &args);
    command
        .current_dir(home.folder())
        .env("QWEN_SERVER_TOKEN", token.expose())
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    let mut child = crate::spawn::spawn(&mut command)?;
    let profile = async {
        store.record_login_process(home.row_and_slot().1, child.id())?;
        let stdout = child.stdout.take().context(IdentityUnavailable)?;
        let mut lines = BufReader::new(stdout.take(65536)).lines();
        while let Some(line) = lines.next_line().await? {
            let Some(port) = line
                .strip_prefix("qwen serve listening on http://127.0.0.1:")
                .and_then(|s| s.split_whitespace().next())
                .and_then(|s| s.trim_end_matches('/').parse::<u16>().ok())
                .filter(|p| *p != 0)
            else {
                continue;
            };
            let user = subscription_profile(port, &token).await?;
            ensure!(
                child.try_wait()?.is_none() && user["email_verified"] != false,
                IdentityUnavailable
            );
            return Ok(user);
        }
        Err(IdentityUnavailable.into())
    };
    let result = tokio::time::timeout(Duration::from_secs(25), profile).await;
    crate::start_session::end_agent(&mut child).await;
    result.context(IdentityUnavailable)?
}

async fn subscription_profile(port: u16, token: &Redacted) -> Result<serde_json::Value> {
    let origin = format!("http://127.0.0.1:{port}");
    loop {
        let mut command = tokio::process::Command::new("/usr/bin/curl");
        command
            .env_clear()
            .args([
                "--disable",
                "--silent",
                "--noproxy",
                "*",
                "--proto",
                "=http",
                "--max-time",
                "10",
                "--max-filesize",
                "65536",
                "--write-out",
                "\n%{http_code}",
                "--header",
                "@-",
                "--header",
                "Content-Type: application/json",
                "--header",
                &format!("Origin: {origin}"),
                "--data",
                "{}",
                &format!("{origin}/auth/subscription/userinfo"),
            ])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true);
        let output = bearer_output(command, token).await?;
        // The listener announces its port before the subscription runtime has finished starting.
        let starting = output.status.success()
            && output
                .stdout
                .strip_suffix(b"\n503")
                .and_then(|body| serde_json::from_slice::<serde_json::Value>(body).ok())
                .is_some_and(|v| v["code"] == "daemon_runtime_starting");
        if !starting {
            return identity_response(output);
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[tokio::test]
    async fn qwen_reads_the_subscription_profile_from_its_own_slot() {
        let _env = crate::ProcessEnvRead::take();
        let store = Store::open_temp("ccd-qwen-profile");
        let id = protocol::uid::new().unwrap();
        let dir = std::env::temp_dir().join(&id);
        let home = AccountEnv::for_slot(&dir, "qwen-code", &id, &id)
            .unwrap()
            .unwrap();
        store.stage_slot("qwen-code", &id).unwrap();
        let program = dir.join("qwen");
        std::fs::write(&program, r#"#!/usr/bin/python3
import json, os, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
assert sys.argv[1:] == ['serve', '--hostname', '127.0.0.1', '--port', '0', '--require-auth', '--no-open', '--no-local-control']
assert os.path.samefile(os.environ['QWEN_HOME'], os.getcwd())
assert 'DASHSCOPE_API_KEY' not in os.environ
class Profile(BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def do_POST(self):
        assert self.path == '/auth/subscription/userinfo'
        assert self.headers['Origin'] == 'http://127.0.0.1:%d' % self.server.server_port
        assert self.headers['Authorization'] == 'Bearer ' + os.environ['QWEN_SERVER_TOKEN']
        assert self.headers['Content-Type'] == 'application/json'
        assert json.loads(self.rfile.read(int(self.headers['Content-Length']))) == {}
        if self.server.starting:
            status, body = 503, {'code':'daemon_runtime_starting'}
            self.server.starting = False
        else:
            status, body = 200, {'sub':'test-sub','name':'Test','email':'q@example.test','member_type':'test'}
        self.send_response(status)
        self.end_headers()
        self.wfile.write(json.dumps(body).encode())
server = HTTPServer(('127.0.0.1', 0), Profile)
server.starting = True
print('qwen serve listening on http://127.0.0.1:%d (mode=local, workspace=%s)' % (server.server_port, os.getcwd()), flush=True)
server.serve_forever()
"#).unwrap();
        std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o700)).unwrap();
        std::fs::write(home.folder().join("subscription_credentials.json"), r#"{"baseUrl":"https://auth.qwen.ai","clientId":"qwen-code-cli","tokens":{"access_token":"fixture"}}"#).unwrap();
        let env = HashMap::from([
            ("HOME".into(), dir.as_os_str().into()),
            ("SHELL".into(), "/bin/sh".into()),
            ("PATH".into(), "/usr/bin:/bin".into()),
            ("DASHSCOPE_API_KEY".into(), "unused".into()),
        ]);
        let result = identity(&store, &env, &program, &home).await;
        std::fs::remove_dir_all(dir).unwrap();
        assert_eq!(
            result.unwrap(),
            ("test-sub".into(), "q@example.test".into())
        );
    }
}
