//! A provider owns its OAuth exchange. Only the paired connection that started it can answer the browser prompt.
use super::{Account, AccountEnv};
use anyhow::{ensure, Context, Result};
use protocol::secret::Redacted;
use protocol::ws::ServerMessage;
use std::ffi::{OsStr, OsString};
use std::fs::File;
use std::io::{Read, Write};
use std::os::fd::{AsRawFd, OwnedFd};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::process::Stdio;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc,
};
use tokio::io::{unix::AsyncFd, Interest};
use tokio::sync::{mpsc, oneshot};

pub(crate) struct LoginInput {
    pub request: String,
    cancel: oneshot::Sender<()>,
    code: mpsc::Sender<Redacted>,
    accepting: Arc<AtomicBool>,
}

pub(crate) struct LoginFlow {
    pub cancelled: oneshot::Receiver<()>,
    pub prompt: Prompt,
}

pub(crate) struct Prompt {
    pub(super) on_mac: bool,
    replies: mpsc::UnboundedSender<ServerMessage>,
    code: mpsc::Receiver<Redacted>,
    accepting: Arc<AtomicBool>,
}

impl LoginInput {
    pub fn new(
        request: String,
        replies: mpsc::UnboundedSender<ServerMessage>,
        on_mac: bool,
    ) -> (Self, LoginFlow) {
        let (cancel, cancelled) = oneshot::channel();
        let (send, code) = mpsc::channel(1);
        let accepting = Arc::new(AtomicBool::new(false));
        (
            Self {
                request,
                cancel,
                code: send,
                accepting: accepting.clone(),
            },
            LoginFlow {
                cancelled,
                prompt: Prompt {
                    on_mac,
                    replies,
                    code,
                    accepting,
                },
            },
        )
    }

    pub fn active(&self) -> bool {
        !self.cancel.is_closed()
    }

    pub fn submit(&mut self, value: Redacted) {
        if self.accepting.swap(false, Ordering::AcqRel) {
            let _ = self.code.try_send(value);
        }
    }
}

impl Prompt {
    fn show(
        &self,
        request: &str,
        link: &str,
        needs_code: bool,
        hint: &str,
        user_code: Option<String>,
    ) -> Result<()> {
        self.accepting.store(needs_code, Ordering::Release);
        self.replies
            .send(ServerMessage::AccountLoginStarted {
                request_id: request.into(),
                link: link.into(),
                needs_code,
                hint: hint.into(),
                user_code: user_code.map(Into::into),
            })
            .map_err(|_| anyhow::anyhow!("Sign-in cancelled."))
    }
}

pub(super) struct BrowserLogin {
    output: AsyncFd<File>,
    input: AsyncFd<File>,
    agent: String,
    /// The terminal the program draws its screen on, kept open for the program to open; Return ends a line there.
    terminal: Option<OwnedFd>,
}

/// `agent`'s arguments that sign it in by `method`; OpenCode's, those of its major version `opencode`.
pub(super) fn login_args(
    agent: &str,
    method: Option<&str>,
    on_mac: bool,
    opencode: Option<u32>,
) -> Result<Vec<&'static str>> {
    if agent == "opencode" {
        let major = opencode.context("OpenCode did not report its version.")?;
        return super::opencode::Choice::named(method)?.login_args(major);
    }
    ensure!(
        method.is_none() || agent == "omp",
        "This agent does not offer a sign-in method choice."
    );
    let args: &'static [&'static str] = match agent {
        "claude" => &["auth", "login", "--claudeai"],
        "codex" if on_mac => &["login", "-c", "cli_auth_credentials_store=\"file\""],
        "codex" => &[
            "login",
            "-c",
            "cli_auth_credentials_store=\"file\"",
            "--device-auth",
        ],
        "omp" => match method.unwrap_or("anthropic") {
            "anthropic" => &["login", "anthropic"],
            "openai-codex-device" if on_mac => &["login", "openai-codex"],
            "openai-codex-device" => &["login", "openai-codex-device"],
            _ => anyhow::bail!("This Oh My Pi method cannot verify an account."),
        },
        _ => {
            super::account_spec(agent)
                .context("This agent cannot sign in here.")?
                .account_login
        }
    };
    Ok(args.to_vec())
}

fn prepare_copilot(slot: &Path) -> Result<()> {
    set_setting(slot, "Copilot", &[], "storeTokenPlaintext", true)
}

/// Qwen's sign-in terminal installs Qwen's newest release into its home as it exits (`updates/npm`, 256-266 MB for
/// 0.29.7, measured 2026-12-08), and that home then runs the downloaded copy instead of the installed Qwen.
/// `general.enableAutoUpdate` is Qwen's only switch for it, and Qwen keeps it when it rewrites its settings.
fn prepare_qwen(slot: &Path) -> Result<()> {
    set_setting(slot, "Qwen", &["general"], "enableAutoUpdate", false)
}

/// Sets `key` to `value` in the agent's own `settings.json` in `slot`, inside the objects `sections` name (outermost
/// first), keeping the rest of the file: written whole, 0600, under a new name and then moved over the old.
fn set_setting(
    slot: &Path,
    product: &str,
    sections: &[&str],
    key: &str,
    value: bool,
) -> Result<()> {
    use std::os::unix::fs::OpenOptionsExt;
    let path = slot.join("settings.json");
    let mut settings = match super::private_json(&path) {
        Ok(v) => v,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => serde_json::json!({}),
        Err(e) => return Err(e.into()),
    };
    let invalid = || format!("Invalid {product} settings.");
    let mut object = settings.as_object_mut().with_context(invalid)?;
    for section in sections {
        object = object
            .entry(*section)
            .or_insert_with(|| serde_json::json!({}))
            .as_object_mut()
            .with_context(invalid)?;
    }
    object.insert(key.into(), value.into());
    let temp = slot.join(protocol::uid::new()?);
    let file = std::fs::OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(0o600)
        .open(&temp)?;
    serde_json::to_writer(file, &settings)?;
    std::fs::rename(temp, path)?;
    Ok(())
}

impl BrowserLogin {
    pub async fn start(
        env: &std::collections::HashMap<OsString, OsString>,
        row: &Account,
        home: &AccountEnv,
        program: &Path,
        args: &[&str],
    ) -> Result<(Self, tokio::process::Child)> {
        let agent = row.agent.as_str();
        if agent == "copilot" {
            prepare_copilot(home.folder())?;
        }
        if agent == "qwen-code" {
            prepare_qwen(home.folder())?;
        }
        // Set BROWSER after the login shell's environment. echo hands its URL to the same output reader.
        let mut argv = vec![OsStr::new("/usr/bin/env")];
        let mut agy_home = OsString::from("HOME=");
        if agent == "antigravity" {
            // Gateway access can make agy skip Google login before displaying a link.
            argv.extend(
                ["-u", "AGY_LLM_GATEWAY_URL", "-u", "AGY_LLM_GATEWAY_API_KEY"].map(OsStr::new),
            );
            // agy's sign-in indexes the Antigravity app's conversations in `HOME/.gemini/antigravity`, whatever its
            // `--gemini-dir` (measured 2026-12-09), so its HOME is the account's own.
            agy_home.push(super::agy_print_home(home.folder())?);
            argv.push(&agy_home);
        }
        argv.extend([OsStr::new("BROWSER=/bin/echo"), program.as_os_str()]);
        argv.extend(args.iter().map(OsStr::new));
        if let Some(flag) = super::account_spec(agent).and_then(|s| s.account_home_flag) {
            argv.push(OsStr::new(flag));
            argv.push(home.folder().as_os_str());
        }
        home.prepare_claude(env).await?;
        let draws = matches!(agent, "qwen-code" | "copilot") || *args == super::sandboxes::SETUP;
        let (output, input, child, terminal) = if draws {
            // Only the agent is on the terminal, which is its own once it opens it by name: a question from the login
            // shell's files, as oh-my-zsh's when an update is due, would wait there unseen.
            let (master, slave) = crate::terminal::open_terminal(240, 40)?;
            let name = crate::terminal::slave_name(master.as_raw_fd())?;
            let own = [
                OsStr::new("/bin/sh"),
                OsStr::new("-c"),
                OsStr::new(r#"exec "$@" <>"$0" >&0 2>&0"#),
                OsStr::from_bytes(name.to_bytes()),
            ];
            argv.splice(..0, own);
            let input = master.try_clone()?;
            let mut command = crate::start_session::agent_command(env, Some(home), &argv);
            command
                .current_dir(home.folder())
                .env("TERM", "xterm-256color")
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null());
            (
                master,
                input,
                crate::spawn::spawn(&mut command)?,
                Some(slave),
            )
        } else {
            let mut command = crate::start_session::login_shell_command(env, Some(home), &argv);
            command.current_dir(home.folder()).kill_on_drop(true);
            let (output, input, child) = crate::spawn::spawn_login(command)?;
            (output, input, child, None)
        };
        Ok((
            Self {
                output: AsyncFd::new(File::from(output))?,
                input: AsyncFd::new(File::from(input))?,
                agent: agent.into(),
                terminal,
            },
            child,
        ))
    }

    async fn write(&self, mut bytes: &[u8]) -> Result<()> {
        while !bytes.is_empty() {
            let n = self
                .input
                .async_io(Interest::WRITABLE, |mut fd| fd.write(bytes))
                .await?;
            ensure!(n > 0, "The sign-in input closed.");
            bytes = &bytes[n..];
        }
        Ok(())
    }

    /// Carry the sign-in between the program and the person until it ends; the last of what it printed.
    pub async fn interact(
        &self,
        request: &str,
        mut prompt: Option<Prompt>,
        child: &mut tokio::process::Child,
    ) -> Result<String> {
        let mut buf = [0; 4096];
        let mut output = Vec::new();
        let mut link = None;
        let mut selected = false;
        let mut quit_typed = false;
        let mut quit_sent = false;
        let needs_link = prompt.is_some();
        let mut exited = false;
        let mut eof = false;
        while !(exited && eof) {
            tokio::select! {
                status = child.wait(), if !exited => {
                    let status = status?;
                    if !status.success() {
                        return Err(anyhow::Error::new(super::login::Failure::Exit(status.code())))
                            .context("Sign-in ended before it finished. Try again.");
                    }
                    exited = true;
                }
                read = async {
                    if exited {
                        // The child has finished writing. A descendant may still own the pipe.
                        match self.output.get_ref().read(&mut buf) {
                            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => Ok(0),
                            result => result,
                        }
                    } else {
                        self.output.async_io(Interest::READABLE, |mut fd| fd.read(&mut buf)).await
                    }
                }, if !eof => {
                    let n = match read {
                        Err(e) if e.raw_os_error() == Some(libc::EIO) && self.terminal.is_some() => 0,
                        other => other?,
                    };
                    if n == 0 { eof = true; continue; }
                    output.extend_from_slice(&buf[..n]);
                    if output.len() > 32768 { output.drain(..output.len()-24576); }
                    let text = plain(&output);
                    if self.agent == "qwen-code" && link.is_some() && text.contains("Qwen OAuth Authentication Error") {
                        anyhow::bail!("Qwen declined the sign-in. Try again.");
                    }
                    // Claude Code's terminal says why and waits to try again.
                    if let Some((why, _)) = text.split_once("OAuth error: ").filter(|_| self.terminal.is_some()).and_then(|(_, rest)| rest.split_once('\r')) {
                        anyhow::bail!("{why}");
                    }
                    if !exited && self.agent == "qwen-code" && !selected && text.contains("Qwen Account with Subscription") {
                        self.write(b"\r").await?;
                        selected = true;
                    }
                    // OpenCode 1's Copilot sign-in asks the GitHub deployment type, GitHub.com chosen already.
                    if !exited && self.agent == "opencode" && !selected && text.contains("Select GitHub deployment type") {
                        self.write(b"\r").await?;
                        selected = true;
                    }
                    if !exited && self.agent == "qwen-code" && link.is_some() {
                        // After exchanging the grant Qwen opens its chat editor. Sending /quit while
                        // the OAuth dialog is still mounted loses the keystrokes.
                        if !quit_typed && text.contains("Signed in successfully") {
                            self.write(b"/quit").await?;
                            quit_typed = true;
                            output.clear();
                        } else if quit_typed && !quit_sent && text.contains("/quit") {
                            self.write(b"\r").await?;
                            quit_sent = true;
                        }
                    }
                    if link.is_none() {
                        if let Some((url, user_code, paste)) = handoff(&self.agent, &text) {
                            if let Some(p) = &prompt {
                                let hint = if self.agent == "claude" { "Paste the code from Claude here." } else if paste { "After signing in, paste the code or final page URL here." }
                                    else if user_code.is_some() { "Enter this code on the provider’s website." }
                                    else { "Finish signing in on the provider’s website." };
                                p.show(request, &url, paste, hint, user_code)?;
                            }
                            link = Some(url);
                        }
                    }
                }
                value = async { prompt.as_mut().expect("guarded prompt").code.recv().await }, if !exited && prompt.is_some() && link.is_some() => {
                    let value = value.context("Sign-in cancelled.")?;
                    let value = value.expose();
                    let url = link.as_deref().expect("guarded link");
                    if let Err(problem) = validate_response(&self.agent, url, value) {
                        prompt.as_ref().expect("guarded prompt").show(request, url, true, &problem.to_string(), None)?;
                        continue;
                    }
                    // A terminal marks what it pastes; without the marks Claude Code drops the Return after a long code.
                    let typed = if self.terminal.is_some() {
                        format!("\x1b[200~{value}\x1b[201~\r")
                    } else {
                        format!("{value}\n")
                    };
                    self.write(typed.as_bytes()).await?;
                    prompt = None;
                }

            }
        }
        ensure!(
            !needs_link || link.is_some(),
            "The agent did not provide a sign-in link."
        );
        Ok(plain(&output))
    }
}

// Strip terminal colour and cursor controls without interpreting them as input.
fn plain(bytes: &[u8]) -> String {
    let mut clean = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i..].starts_with(b"\x1b[") {
            i += 2;
            while i < bytes.len() && !(0x40..=0x7e).contains(&bytes[i]) {
                i += 1;
            }
        } else if bytes[i..].starts_with(b"\x1b]") {
            i += 2;
            while i < bytes.len() && bytes[i] != 7 && !bytes[i..].starts_with(b"\x1b\\") {
                i += 1;
            }
            if bytes.get(i) == Some(&27) {
                i += 1;
            }
        } else {
            clean.push(bytes[i]);
        }
        i += 1;
    }
    String::from_utf8_lossy(&clean).into_owned()
}

fn param(uri: &http::Uri, key: &str) -> Option<String> {
    let mut values = form_urlencoded::parse(uri.query()?.as_bytes()).filter(|(k, _)| k == key);
    let first = values.next()?.1.into_owned();
    (values.next().is_none() && !first.is_empty()).then_some(first)
}

fn handoff(agent: &str, text: &str) -> Option<(String, Option<String>, bool)> {
    for word in text.split_inclusive(char::is_whitespace) {
        // A pipe read may end in the middle of a URL.
        if !word.ends_with(char::is_whitespace) {
            continue;
        }
        let word = word.trim();
        let Ok(uri) = word.parse::<http::Uri>() else {
            continue;
        };
        if uri.scheme_str() != Some("https") || word.len() > 8192 {
            continue;
        }
        let host = uri.authority().map(|a| a.as_str()).unwrap_or("");
        let path = uri.path();
        let device = match (agent, host) {
            ("claude" | "omp", "claude.ai") if path.ends_with("/authorize") => false,
            ("antigravity", "accounts.google.com")
                if path == "/o/oauth2/auth"
                    && param(&uri, "redirect_uri").as_deref()
                        == Some("https://antigravity.google/oauth-callback")
                    && param(&uri, "state").is_some() =>
            {
                false
            }
            ("codex" | "omp", "auth.openai.com")
                if path == "/oauth/authorize"
                    && param(&uri, "state").is_some()
                    && param(&uri, "code_challenge").is_some()
                    && param(&uri, "code_challenge_method").as_deref() == Some("S256")
                    && matches!(
                        param(&uri, "redirect_uri").as_deref(),
                        Some(
                            "http://localhost:1455/auth/callback"
                                | "http://127.0.0.1:1455/auth/callback"
                        )
                    ) =>
            {
                return Some((word.to_owned(), None, false))
            }
            ("codex" | "opencode" | "omp", "auth.openai.com") if path.ends_with("/device") => true,
            ("grok", "auth.x.ai" | "accounts.x.ai")
                if path.contains("device") || path.contains("activate") =>
            {
                true
            }
            // Grok Build 2 signs in with Cursor: the link carries its challenge, and `grok login` waits for the approval.
            ("grok", "cursor.com")
                if path == "/api/auth/login"
                    && param(&uri, "redirect_uri")
                        .is_some_and(|to| to.starts_with("/loginDeepControl?")) =>
            {
                return Some((word.to_owned(), None, false))
            }
            ("opencode", "auth.x.ai" | "accounts.x.ai") if path.ends_with("/device") => true,
            ("opencode", "opencode.ai") if path == "/console/device" => true,
            ("hermes", "portal.nousresearch.com")
                if path == "/manage-subscription"
                    || path.contains("device")
                    || path.contains("verify")
                    || path.contains("activate") =>
            {
                true
            }
            ("copilot" | "opencode", "github.com")
                if path == "/login/device" && uri.query().is_none() =>
            {
                true
            }
            ("qwen-code", "chat.qwen.ai") if path == "/authorize" => true,
            _ => continue,
        };
        let user_code = if device {
            let valid = |s: &str| {
                if agent == "copilot" {
                    return s.len() == 9
                        && s.as_bytes()[4] == b'-'
                        && s.bytes()
                            .enumerate()
                            .all(|(i, b)| i == 4 || b.is_ascii_uppercase() || b.is_ascii_digit());
                }
                (4..=32).contains(&s.len())
                    && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
            };
            // A link that carries its own code (RFC 8628's verification_uri_complete) asks for none.
            if param(&uri, "user_code").is_some_and(|s| valid(&s)) {
                return Some((word.to_owned(), None, false));
            }
            let code = text
                .split_inclusive(char::is_whitespace)
                .filter(|s| s.ends_with(char::is_whitespace))
                .map(str::trim)
                .find(|s| valid(s) && s.contains('-') && !s.bytes().any(|b| b.is_ascii_lowercase()))
                .map(str::to_owned);
            if code.is_none() {
                continue;
            }
            code
        } else {
            None
        };
        return Some((word.to_owned(), user_code, !device));
    }
    None
}

fn validate_response(agent: &str, link: &str, value: &str) -> Result<()> {
    ensure!(
        !value.is_empty() && value.len() <= 8192 && value.bytes().all(|b| b.is_ascii_graphic()),
        "Paste one sign-in code or the final page URL."
    );
    if value.contains("://") {
        let url: http::Uri = value
            .parse()
            .context("Paste one sign-in code or the final page URL.")?;
        let source: http::Uri = link.parse()?;
        let redirect = param(&source, "redirect_uri").context("This sign-in needs the code.")?;
        ensure!(
            value.split('?').next() == Some(redirect.as_str())
                && param(&url, "code").is_some()
                && param(&url, "state") == param(&source, "state"),
            "This URL belongs to another sign-in."
        );
    } else if agent == "claude" {
        let (_, state) = value
            .rsplit_once('#')
            .context("Copy all of the code, including the # in the middle.")?;
        let uri: http::Uri = link.parse()?;
        if let Some(expected) = param(&uri, "state") {
            ensure!(expected == state, "This code belongs to another sign-in.");
        }
        // Claude also issues opaque authorization links. Its CLI validates those responses.
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_device_code_must_be_complete_before_the_browser_handoff() {
        let partial = "https://auth.openai.com/codex/device\nABCD-E";
        assert!(handoff("codex", partial).is_none());
        let (_, code, paste) = handoff("codex", &format!("{partial}FGH\n")).unwrap();
        assert_eq!(code.as_deref(), Some("ABCD-EFGH"));
        assert!(!paste);
    }

    #[test]
    fn copilot_login_preserves_slot_settings() {
        let slot = std::env::temp_dir().join(protocol::uid::new().unwrap());
        std::fs::create_dir(&slot).unwrap();
        let path = slot.join("settings.json");
        std::fs::write(&path, r#"{"theme":"dark","storeTokenPlaintext":false}"#).unwrap();
        prepare_copilot(&slot).unwrap();
        assert_eq!(
            super::super::private_json(&path).unwrap(),
            serde_json::json!({"theme":"dark","storeTokenPlaintext":true})
        );
        assert_eq!(protocol::fsperm::mode_of(&path).unwrap(), 0o600);
        std::fs::remove_dir_all(slot).unwrap();
    }

    #[test]
    fn qwen_login_preserves_slot_settings() {
        let slot = std::env::temp_dir().join(protocol::uid::new().unwrap());
        std::fs::create_dir(&slot).unwrap();
        let path = slot.join("settings.json");
        std::fs::write(
            &path,
            r#"{"ui":{"autoModeAcknowledged":true},"general":{"vimMode":true,"enableAutoUpdate":true}}"#,
        )
        .unwrap();
        prepare_qwen(&slot).unwrap();
        assert_eq!(
            super::super::private_json(&path).unwrap(),
            serde_json::json!({"ui":{"autoModeAcknowledged":true},"general":{"vimMode":true,"enableAutoUpdate":false}})
        );
        assert_eq!(protocol::fsperm::mode_of(&path).unwrap(), 0o600);
        std::fs::remove_dir_all(slot).unwrap();
    }

    #[test]
    fn copilot_device_handoff() {
        let url = "https://github.com/login/device";
        assert_eq!(
            handoff(
                "copilot",
                &format!("First copy your one-time code: ABCD-EFGH\n{url}\n")
            ),
            Some((url.into(), Some("ABCD-EFGH".into()), false))
        );
        assert!(handoff("copilot", &format!("{url}\nABCD-EF\n")).is_none());
        assert!(handoff(
            "copilot",
            "https://github.com/login/device/other ABCD-EFGH\n"
        )
        .is_none());
    }

    /// OpenCode signs in by a code, on the Mac too, to the subscription chosen, by its line's own command; an OpenCode
    /// account needs 2.x.
    #[test]
    fn opencode_signs_in_by_code_to_each_subscription_on_each_line() {
        let chatgpt: (&[&str], &[&str]) = (
            &[
                "auth",
                "login",
                "--provider",
                "openai",
                "--method",
                "ChatGPT Pro/Plus (headless)",
            ],
            &[
                "auth",
                "login",
                "openai",
                "--method",
                "chatgpt-headless",
                "--standalone",
            ],
        );
        for on_mac in [false, true] {
            for (method, (one, two)) in [
                (None, chatgpt),
                (Some("openai-codex"), chatgpt),
                (
                    Some("github-copilot"),
                    (
                        &[
                            "auth",
                            "login",
                            "--provider",
                            "github-copilot",
                            "--method",
                            "Login with GitHub Copilot",
                        ][..],
                        &[
                            "auth",
                            "login",
                            "github-copilot",
                            "--method",
                            "device",
                            "--answer",
                            "deploymentType=github.com",
                            "--standalone",
                        ][..],
                    ),
                ),
                (
                    Some("xai"),
                    (
                        &[
                            "auth",
                            "login",
                            "--provider",
                            "xai",
                            "--method",
                            "SuperGrok Subscription",
                        ][..],
                        &["auth", "login", "xai", "--method", "device", "--standalone"][..],
                    ),
                ),
            ] {
                assert_eq!(
                    login_args("opencode", method, on_mac, Some(1)).unwrap(),
                    one,
                    "{method:?}"
                );
                assert_eq!(
                    login_args("opencode", method, on_mac, Some(2)).unwrap(),
                    two,
                    "{method:?}"
                );
            }
            assert_eq!(
                login_args("opencode", Some("opencode"), on_mac, Some(2)).unwrap(),
                [
                    "auth",
                    "login",
                    "opencode",
                    "--method",
                    "device",
                    "--standalone"
                ]
            );
            assert_eq!(
                login_args("opencode", Some("opencode"), on_mac, Some(1))
                    .unwrap_err()
                    .to_string(),
                "OpenCode account needs OpenCode 2. Update OpenCode, then try again."
            );
            assert!(login_args("opencode", Some("anthropic"), on_mac, Some(2)).is_err());
        }
    }

    /// Each subscription's device page, as each OpenCode line prints it, is handed off with its code when the link does
    /// not carry it; no other page of those hosts is.
    #[test]
    fn opencode_hands_off_each_subscriptions_device_page() {
        let chatgpt = "https://auth.openai.com/codex/device";
        let github = "https://github.com/login/device";
        for (said, link, code) in [
            (
                "●  Go to: https://auth.openai.com/codex/device\n│\n●  Enter code: QU34-5CJFY\n",
                chatgpt,
                Some("QU34-5CJFY"),
            ),
            (
                "●  Enter code: QU5W-OHMZO\n│\n●  https://auth.openai.com/codex/device\n",
                chatgpt,
                Some("QU5W-OHMZO"),
            ),
            (
                "●  Go to: https://github.com/login/device\n│\n●  Enter code: D934-77DC\n",
                github,
                Some("D934-77DC"),
            ),
            (
                "●  Enter code: 7318-FBC6\n│\n●  https://github.com/login/device\n",
                github,
                Some("7318-FBC6"),
            ),
            (
                "●  Go to: https://accounts.x.ai/oauth2/device?user_code=ZH3B-Y9VM\n│\n●  Open https://accounts.x.ai/oauth2/device on any device and enter code: ZH3B-Y9VM\n",
                "https://accounts.x.ai/oauth2/device?user_code=ZH3B-Y9VM",
                None,
            ),
            (
                "●  Open https://accounts.x.ai/oauth2/device on any device and enter code: Q4MS-6TCP\n│\n●  https://accounts.x.ai/oauth2/device?user_code=Q4MS-6TCP\n",
                "https://accounts.x.ai/oauth2/device",
                Some("Q4MS-6TCP"),
            ),
            (
                "●  Enter code: GBTB-QTFM\n│\n●  https://opencode.ai/console/device?user_code=GBTB-QTFM&client_id=opencode-cli\n",
                "https://opencode.ai/console/device?user_code=GBTB-QTFM&client_id=opencode-cli",
                None,
            ),
        ] {
            assert_eq!(
                handoff("opencode", said),
                Some((link.into(), code.map(Into::into), false)),
                "{said}"
            );
        }
        for page in [
            "https://github.com/login",
            "https://github.com/login/device?skip=1",
            "https://accounts.x.ai/sign-in",
            "https://opencode.ai/console",
            "https://auth.openai.com/log-in",
            "https://auth.openai.com/oauth/authorize?response_type=code&redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback&state=test&code_challenge=fixture&code_challenge_method=S256",
        ] {
            assert!(
                handoff("opencode", &format!("{page} ABCD-EFGH\n")).is_none(),
                "{page}"
            );
        }
    }

    #[test]
    fn chatgpt_browser_handoff_waits_for_the_local_callback() {
        assert!(!login_args("codex", None, true, None)
            .unwrap()
            .contains(&"--device-auth"));
        assert!(login_args("codex", None, false, None)
            .unwrap()
            .contains(&"--device-auth"));
        for (on_mac, method) in [(true, "openai-codex"), (false, "openai-codex-device")] {
            assert_eq!(
                login_args("omp", Some("openai-codex-device"), on_mac, None).unwrap(),
                ["login", method]
            );
        }
        for (agent, host) in [("codex", "127.0.0.1"), ("omp", "localhost")] {
            let url = format!("https://auth.openai.com/oauth/authorize?response_type=code&redirect_uri=http%3A%2F%2F{host}%3A1455%2Fauth%2Fcallback&state=test&code_challenge=fixture&code_challenge_method=S256");
            assert_eq!(
                handoff(agent, &format!("{url}\n")),
                Some((url.clone(), None, false))
            );
            assert!(handoff(agent, &format!("{}\n", url.replace(host, "example.org"))).is_none());
        }
    }

    #[test]
    fn a_device_link_that_carries_its_code_asks_for_none() {
        let link = "https://portal.nousresearch.com/manage-subscription?user_code=ABCD-EFGH";
        let text = format!("1. Open: {link}\n2. If prompted, enter code: ABCD-EFGH\n");
        assert_eq!(handoff("hermes", &text), Some((link.into(), None, false)));
        assert!(handoff(
            "hermes",
            &text.replace("/manage-subscription", "/manage-subscription/other")
        )
        .is_none());
    }

    /// Grok Build 2 signs in through Cursor: `grok login` prints a browser link carrying its own challenge and waits
    /// for the approval, so no code is asked.
    #[test]
    fn grok_build_2s_cursor_link_asks_for_no_code() {
        let link = "https://cursor.com/api/auth/login?redirect_uri=%2FloginDeepControl%3Fchallenge%3Dab_c-1%26uuid%3D00000000-0000-4000-8000-000000000000%26mode%3Dlogin%26redirectTarget%3Dcli%26surface%3Dgrok-build%26signInStarted%3D1&force_authkit=1";
        let text = format!(
            "Open this URL in a browser to sign in:\n\n  {link}\n\nWaiting for the sign-in to finish...\n"
        );
        assert_eq!(handoff("grok", &text), Some((link.into(), None, false)));
        assert!(handoff("grok", &text.replace("/api/auth/login", "/api/auth/other")).is_none());
        assert!(handoff("grok", &text.replace("%2FloginDeepControl", "%2Fother")).is_none());
        assert!(handoff("opencode", &text).is_none());
    }

    #[test]
    fn a_pasted_callback_must_match_the_prompt_and_contain_one_code() {
        let link = "https://accounts.google.com/o/oauth2/auth?state=one&redirect_uri=https%3A%2F%2Fantigravity.google%2Foauth-callback";
        let callback = "https://antigravity.google/oauth-callback?code=test&state=one";
        assert!(validate_response("antigravity", link, callback).is_ok());
        for invalid in [
            callback.replace("state=one", "state=two"),
            callback.replace("antigravity.google", "example.test"),
            format!("{callback}&code=again"),
            "first\nsecond".into(),
        ] {
            assert!(validate_response("antigravity", link, &invalid).is_err());
        }
    }

    #[test]
    fn half_a_claude_code_is_asked_for_again() {
        let link = "https://claude.ai/oauth/authorize?opaque";
        assert!(validate_response("claude", link, "code#state").is_ok());
        let half = validate_response("claude", link, "code").unwrap_err();
        assert_eq!(
            half.to_string(),
            "Copy all of the code, including the # in the middle."
        );
    }
}
