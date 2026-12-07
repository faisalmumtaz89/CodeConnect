use super::*;
use crate::store::Store;
use anyhow::{anyhow, ensure, Context, Result};
use protocol::ws::{AccountFacts, ClientMessage, ServerMessage};

#[derive(Debug)]
struct IdentityUnavailable;
impl std::fmt::Display for IdentityUnavailable {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("The agent could not verify this account's identity.")
    }
}
impl std::error::Error for IdentityUnavailable {}

fn identity(agent: &str, home: &AccountEnv, facts: &AccountFacts) -> Option<(String, String)> {
    let email = facts.email.as_deref()?.trim();
    if email.is_empty() {
        return None;
    }
    let id = match agent {
        "codex" => {
            use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
            let auth = private_json(&home.folder().join("auth.json")).ok()?;
            let tokens = &auth["tokens"];
            field(tokens, "access_token")?;
            let claims = field(tokens, "id_token")?.split('.').nth(1)?;
            let payload: serde_json::Value =
                serde_json::from_slice(&URL_SAFE_NO_PAD.decode(claims).ok()?).ok()?;
            if !field(&payload, "email")?.eq_ignore_ascii_case(email) {
                return None;
            }
            field(&payload, "sub")?.to_owned()
        }
        "claude" => facts.provider_id.clone()?,
        _ => return None,
    };
    (!id.is_empty()).then(|| (id, email.to_string()))
}

pub(crate) fn bind_verified(store: &Store, row: &Account, home: &AccountEnv, facts: &AccountFacts) {
    if let Some((id, email)) = identity(&row.agent, home, facts) {
        if let Err(err) = store.bind_account(row, &id, &email) {
            crate::log_error!("could not keep the account identity: {err}");
        }
    }
}

async fn facts(
    agent: &str,
    home: &AccountEnv,
    program: &Path,
    env: &HashMap<OsString, OsString>,
) -> Option<AccountFacts> {
    match agent {
        "claude" => read_claude_facts(env, home, program).await,
        "codex" => read_facts(env, home, program, None).await,
        _ => None,
    }
}

fn fresh(agent: String, label: String) -> Result<Account> {
    let id = protocol::uid::new()?;
    Ok(Account {
        slot_id: id.clone(),
        id,
        agent,
        label,
        provider_id: None,
        email: None,
    })
}

async fn clear(store: &Store, env: &HashMap<OsString, OsString>, agents: Agents<'_>) -> Result<()> {
    let root = protocol::root_dir();
    for (agent, slot, discard) in store.slots_to_clean()? {
        let home =
            AccountEnv::for_slot(&root, &agent, &slot, &slot)?.context("unknown account agent")?;
        if let Some((process, boot)) = store.login_process(&slot)? {
            if protocol::proc_identity::boot_identity() == Some(boot) {
                let ended = crate::claude_host::stop_group(process, boot).await;
                if ended != crate::claude_host::Ladder::Done
                    && protocol::proc_identity::liveness(&process)
                        != protocol::proc_identity::Liveness::Gone
                {
                    continue;
                }
            }
        }
        // File-backed credentials disappear with an abandoned slot, even if its CLI
        // exited before creating a grant or was uninstalled during sign-in.
        let logged_out = (discard && agent != "claude" && agent != "copilot")
            || logout_home(env, agents, &agent, &home).await.is_ok();
        if discard {
            std::fs::remove_dir_all(home.folder())?;
        }
        // If the secure store was unavailable, keep its slot key for a later logout retry.
        if logged_out {
            store.cleaned_slot(&slot)?;
        }
    }
    Ok(())
}

pub(crate) async fn clean_slots(
    store: &Store,
    signs: &SignIns,
    env: &HashMap<OsString, OsString>,
    agents: Agents<'_>,
) {
    if matches!(store.has_slot_cleanup(), Ok(false)) {
        return;
    }
    if let Ok(_guard) = signs.slots.try_lock() {
        if let Err(err) = clear(store, env, agents).await {
            crate::log_error!("could not clean an account folder: {err}");
        }
    }
}

pub(crate) async fn staged_login(
    store: &Store,
    signs: &Arc<SignIns>,
    env: &HashMap<OsString, OsString>,
    agents: Agents<'_>,
    message: ClientMessage,
    wait: std::time::Duration,
    flow: Option<LoginFlow>,
) -> ServerMessage {
    let (request, agent, target, token, method) = match message {
        ClientMessage::AddAccount {
            request_id,
            agent,
            label,
            token,
            in_app: true,
            method,
        } => (request_id, Some((agent, label)), None, token, method),
        ClientMessage::SignInAccount {
            request_id,
            account_id,
            token,
            in_app: true,
            method,
        } => (request_id, None, Some(account_id), token, method),
        ClientMessage::AddAccount { request_id, .. }
        | ClientMessage::SignInAccount { request_id, .. } => {
            return refused(request_id, "Update CodeConnect to add accounts.".into())
        }
        _ => unreachable!(),
    };
    let Ok(_guard) = signs.slots.try_lock() else {
        return refused(
            request,
            "A sign-in is already in progress on this computer.".into(),
        );
    };
    let (mut cancelled, prompt) =
        flow.map_or((None, None), |f| (Some(f.cancelled), Some(f.prompt)));
    let verify = verify_login(
        store,
        signs,
        env,
        agents,
        (agent, target, token),
        &request,
        wait,
        prompt,
        method.as_deref(),
    );
    let result = tokio::select! {
        biased;
        _ = async { if let Some(cancelled) = cancelled.as_mut() { let _ = cancelled.await; } }, if cancelled.is_some() => Err(("login_cancelled", "Sign-in cancelled.".into())),
        result = tokio::time::timeout(wait, verify) => match result {
            Ok(result) => result.map_err(|e| {
                let code = if e.is::<IdentityUnavailable>() { "identity_unavailable" } else { "accounts_unavailable" };
                (code, e.to_string())
            }),
            Err(_) => Err(("login_expired", "Sign-in timed out. Try again.".into())),
        },
    };
    if result.is_err() {
        signs.end(None).await;
    }
    if let Err(err) = clear(store, env, agents).await {
        crate::log_error!("could not finish account cleanup: {err}");
    }
    match result {
        Ok(id) => {
            let mut book = listing(store, Some(request));
            if let ServerMessage::Accounts {
                signed_in_account_id,
                ..
            } = &mut book
            {
                *signed_in_account_id = Some(id);
            }
            book
        }
        Err((code, message)) => ServerMessage::AccountsRefused {
            request_id: request,
            code: code.into(),
            message,
        },
    }
}

async fn verified_claude_id(
    env: &HashMap<OsString, OsString>,
    home: &AccountEnv,
    claude: &Path,
) -> Result<Option<String>> {
    let error = || anyhow!("The agent could not verify the existing account. Try again.");
    claude_login(env, home, claude)
        .await
        .ok_or_else(error)?
        .map(|facts| facts.provider_id.ok_or_else(error))
        .transpose()
}

#[allow(clippy::too_many_arguments)]
async fn verify_login(
    store: &Store,
    signs: &Arc<SignIns>,
    env: &HashMap<OsString, OsString>,
    agents: Agents<'_>,
    target: (
        Option<(AgentKind, String)>,
        Option<String>,
        Option<protocol::secret::Redacted>,
    ),
    request: &str,
    wait: std::time::Duration,
    prompt: Option<runner::Prompt>,
    method: Option<&str>,
) -> Result<String> {
    let (agent, target, token) = target;
    let rows = store.accounts()?;
    let old = rows.iter().find(|r| Some(&r.id) == target.as_ref());
    let mut row = if let Some(old) = old {
        Account {
            slot_id: protocol::uid::new()?,
            ..old.clone()
        }
    } else if let Some((agent, label)) = agent {
        let label = label.trim();
        ensure!(
            label.chars().count() <= LABEL_MAX,
            "The account name is too long."
        );
        fresh(agent.as_str().into(), label.into())?
    } else {
        return Err(anyhow!("That account is no longer on this computer."));
    };
    let agent = &row.agent;
    ensure!(
        token.is_none() || agent == "copilot",
        "Only Copilot accepts a sign-in token."
    );
    ensure!(
        method.is_none() || agent == "omp",
        "Only Oh My Pi accepts a sign-in method."
    );
    let program = agents
        .path(agent)
        .ok_or_else(|| anyhow!("{} isn't installed on this computer.", product(agent)))?;
    let named = matches!(agent.as_str(), "claude" | "codex");
    let root = protocol::root_dir();
    // Older rows acquire a binding only from an authenticated status in their original folder.
    if named {
        for existing in rows
            .iter()
            .filter(|r| r.agent == *agent && r.provider_id.is_none())
        {
            let home =
                AccountEnv::for_account(&root, existing)?.context("unknown account agent")?;
            if let Some(status) = facts(agent, &home, program, env).await {
                bind_verified(store, existing, &home, &status);
            }
        }
    }
    let rows = store.accounts()?;
    let old = old
        .map(|old| {
            rows.iter()
                .find(|r| r.id == old.id)
                .context("That account is no longer on this computer.")
        })
        .transpose()?;
    if agent == "copilot" {
        let token = token.context("Enter a GitHub token with Copilot access.")?;
        let user = bearer_user("https://api.github.com/copilot_internal/user", &token)
            .await
            .context("GitHub could not verify this token's Copilot access.")?;
        let name = field(&user, "login")
            .context("GitHub did not return a Copilot account.")?
            .to_owned();
        let user = bearer_user("https://api.github.com/user", &token).await?;
        let id = user["id"]
            .as_u64()
            .context("GitHub did not return the account ID.")?
            .to_string();
        ensure!(
            field(&user, "login").is_some_and(|handle| handle.eq_ignore_ascii_case(&name)),
            "GitHub returned a different account."
        );
        let email = if let Some(email) = field(&user, "email").filter(|email| valid_email(email)) {
            email.to_string()
        } else {
            let emails = bearer_user("https://api.github.com/user/emails", &token).await?;
            emails
                .as_array()
                .into_iter()
                .flatten()
                .find(|item| item["primary"] == true && item["verified"] == true)
                .and_then(|item| field(item, "email"))
                .filter(|email| valid_email(email))
                .context("This GitHub token cannot read the account email.")?
                .to_string()
        };
        if let Some(previous) = old.and_then(|r| r.provider_id.as_deref()) {
            ensure!(
                id == previous
                    || (old
                        .and_then(|r| r.email.as_deref())
                        .is_some_and(|s| s.eq_ignore_ascii_case(&name))
                        && name.eq_ignore_ascii_case(previous)),
                "This token belongs to another GitHub account."
            );
        }
        ensure!(
            !rows
                .iter()
                .filter(|other| other.agent == *agent && other.id != row.id)
                .any(|other| other
                    .provider_id
                    .as_deref()
                    .is_some_and(|prior| prior == id || prior.eq_ignore_ascii_case(&name))),
            "This GitHub account has already been added."
        );
        store.stage_slot(agent, &row.slot_id)?;
        AccountEnv::for_account(&root, &row)?
            .context("This agent has no accounts on this computer.")?;
        protocol::copilot::store(&row.slot_id, &token)
            .context("CodeConnect could not save the Copilot token.")?;
        row.provider_id = Some(id);
        row.email = Some(email);
        store.accept_slot(&row, old)?;
        return Ok(row.id);
    }
    store.stage_slot(agent, &row.slot_id)?;
    let home = AccountEnv::for_account(&root, &row)?
        .context("This agent has no accounts on this computer.")?;
    let child = login_in_slot(
        store,
        signs,
        env,
        program,
        request.to_owned(),
        &row,
        &home,
        wait,
        prompt,
        method,
    )
    .await?;
    child.await.context("Sign-in ended before it finished.")??;
    let mut command_identity = None;
    if named {
        let status = facts(agent, &home, program, env)
            .await
            .context("The agent could not verify this sign-in.")?;
        let (id, email) = identity(agent, &home, &status).context(IdentityUnavailable)?;
        if let Some(old) = old.filter(|r| r.provider_id.is_some()) {
            // Minor 83 bound Codex to the verified email. Upgrade it on the next verified login.
            let legacy_codex = agent == "codex"
                && old
                    .provider_id
                    .as_deref()
                    .is_some_and(|prior| prior.eq_ignore_ascii_case(&email))
                && old
                    .email
                    .as_deref()
                    .is_some_and(|prior| prior.eq_ignore_ascii_case(&email));
            ensure!(legacy_codex || old.provider_id.as_ref() == Some(&id), "Your browser signed in as {email}, not {}. Switch accounts in your browser and try again.", old.email.as_deref().unwrap_or(&old.label));
        }
        if agent == "claude" {
            let already = || {
                anyhow!(
                    "{email} is already here. Switch accounts in your browser, then Add Account."
                )
            };
            for other in rows.iter().filter(|r| r.agent == *agent && r.id != row.id) {
                let other_home =
                    AccountEnv::for_account(&root, other)?.context("unknown account agent")?;
                if verified_claude_id(env, &other_home, program)
                    .await?
                    .as_ref()
                    == Some(&id)
                {
                    return Err(already());
                }
            }
        }
        row.provider_id = Some(id);
        row.email = Some(email);
    } else if agent == "omp" {
        use protocol::acp::providers::omp;
        let backend = if method == Some("openai-codex-device") {
            "openai-codex"
        } else {
            "anthropic"
        };
        // A fresh private database must contain an enabled OAuth grant for the selected backend.
        // Only its presence is read; OMP resolves the account identity even for encrypted grants.
        let db = rusqlite::Connection::open_with_flags(
            home.folder().join("agent.db"),
            rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY | rusqlite::OpenFlags::SQLITE_OPEN_NOFOLLOW,
        )
        .context("Oh My Pi did not save the account.")?;
        let grants: u32 = db.query_row(
            "SELECT count(*) FROM auth_credentials WHERE provider = ?1 AND credential_type = 'oauth' AND disabled_cause IS NULL AND length(data) > 0",
            [backend], |r| r.get(0))?;
        drop(db);
        ensure!(grants == 1, "Oh My Pi did not save the account.");
        // With no credit target this native command lists the signed-in account and makes no changes.
        let status = status_output(
            env,
            &home,
            program,
            &["usage", "reset", "--provider", backend, "--json"],
        )
        .await
        .context(IdentityUnavailable)?;
        command_identity = omp::account_identity(&status, backend);
    } else if let Some(spec) = account_spec(agent)
        .filter(|_| !matches!(agent.as_str(), "antigravity" | "opencode" | "hermes"))
    {
        ensure!(
            provider_signed_in(env, &home, Some(program), spec).await == Some(true),
            "The agent could not verify this sign-in."
        );
    }
    let person = match agent.as_str() {
        "antigravity" => {
            let credentials = private_json(
                &home
                    .folder()
                    .join(protocol::acp::providers::antigravity::OAUTH_TOKEN_FILE),
            )
            .context("Antigravity did not save this account's sign-in.")?;
            let token = field(&credentials["token"], "access_token")
                .context("Antigravity did not save this account's sign-in.")?;
            let user = bearer_user(
                "https://www.googleapis.com/oauth2/v2/userinfo",
                &token.into(),
            )
            .await
            .ok();
            user.filter(|v| v["verified_email"] != false && v["email_verified"] != false)
                .and_then(|v| Some((field(&v, "id")?.to_owned(), field(&v, "email")?.to_owned())))
        }
        "qwen-code" => qwen_identity(&home).await,
        "grok" => {
            let value = private_json(&home.folder().join("auth.json"))?;
            let mut records = protocol::acp::providers::grok::credential_records(&value);
            records
                .next()
                .filter(|_| records.next().is_none())
                .and_then(|record| {
                    Some((
                        field(record, "user_id")?.to_owned(),
                        field(record, "email")?.to_owned(),
                    ))
                })
        }
        "hermes" | "opencode" => {
            let (record, endpoint) = if agent == "hermes" {
                let auth = private_json(&home.folder().join("auth.json"))?;
                (
                    auth["providers"]["nous"]["access_token"]
                        .as_str()
                        .map(str::to_owned),
                    "https://portal.nousresearch.com/api/oauth/account",
                )
            } else {
                let auth = private_json(&home.folder().join("opencode/auth.json"))?;
                (
                    auth["openai"]["access"]
                        .as_str()
                        .filter(|_| auth["openai"]["type"] == "oauth")
                        .map(str::to_owned),
                    "https://chatgpt.com/backend-api/me",
                )
            };
            let token = record
                .context("The provider did not save a credential.")?
                .into();
            let profile = bearer_user(endpoint, &token).await?;
            if agent == "hermes" {
                let user = &profile["user"];
                field(user, "privy_did").zip(field(user, "email"))
            } else {
                field(&profile, "id").zip(field(&profile, "email"))
            }
            .map(|(id, email)| (id.to_owned(), email.to_owned()))
        }
        _ => command_identity,
    };
    if let Some((id, email)) = person {
        if let Some(previous) = old.and_then(|r| r.provider_id.as_ref()) {
            ensure!(previous == &id, "This sign-in belongs to another account.");
        }
        row.provider_id = Some(id);
        row.email = Some(email);
    } else if !named {
        return Err(IdentityUnavailable.into());
    }
    if !row.email.as_deref().is_some_and(valid_email) {
        return Err(IdentityUnavailable.into());
    }
    ensure!(
        !rows.iter().any(|other| other.id != row.id
            && other.agent == row.agent
            && (other.provider_id == row.provider_id
                || (agent == "codex"
                    && other
                        .provider_id
                        .as_deref()
                        .zip(other.email.as_deref())
                        .is_some_and(|(prior, email)| prior.eq_ignore_ascii_case(email)
                            && row
                                .email
                                .as_deref()
                                .is_some_and(|current| current.eq_ignore_ascii_case(email)))))),
        "This account has already been added."
    );
    store.accept_slot(&row, old)?;
    Ok(row.id)
}

fn valid_email(value: &str) -> bool {
    value.split_once('@').is_some_and(|(local, domain)| {
        !local.is_empty() && !domain.is_empty() && !domain.contains('@')
    }) && !value.chars().any(|c| c.is_whitespace() || c.is_control())
}

fn field<'a>(value: &'a serde_json::Value, name: &str) -> Option<&'a str> {
    value
        .get(name)?
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty())
}

async fn qwen_identity(home: &AccountEnv) -> Option<(String, String)> {
    let value = private_json(&home.folder().join("subscription_credentials.json")).ok()?;
    // The subscription client matches its fixed issuer and client ID before using a saved grant.
    if value["baseUrl"] != "https://auth.qwen.ai" || value["clientId"] != "qwen-code-cli" {
        return None;
    }
    let token = field(&value["tokens"], "access_token")?.into();
    let user = bearer_user("https://auth.qwen.ai/api/oauth/userinfo", &token)
        .await
        .ok()?;
    if user["email_verified"] == false {
        return None;
    }
    Some((
        field(&user, "sub")?.to_owned(),
        field(&user, "email")?.to_owned(),
    ))
}

/// Send a token only to the provider's fixed HTTPS endpoint, through stdin.
async fn bearer_user(
    url: &'static str,
    token: &protocol::secret::Redacted,
) -> Result<serde_json::Value> {
    use tokio::io::AsyncWriteExt;
    let value = token.expose();
    ensure!(
        !value.is_empty() && value.len() <= 16384 && value.bytes().all(|b| b.is_ascii_graphic()),
        "Invalid sign-in token."
    );
    let mut command = bearer_command(url);
    let mut child = crate::spawn::spawn(&mut command)?;
    let mut input = child
        .stdin
        .take()
        .context("Could not check the sign-in token.")?;
    input.write_all(b"Authorization: Bearer ").await?;
    input.write_all(value.as_bytes()).await?;
    input.write_all(b"\n").await?;
    drop(input);
    let output = child.wait_with_output().await?;
    ensure!(
        output.status.success(),
        "The provider declined the sign-in."
    );
    Ok(serde_json::from_slice(&output.stdout)?)
}

fn bearer_command(url: &'static str) -> tokio::process::Command {
    use std::process::Stdio;
    let mut command = tokio::process::Command::new("/usr/bin/curl");
    command
        .env_clear()
        .args([
            "--disable",
            "--silent",
            "--fail",
            "--max-time",
            "10",
            "--proto",
            "=https",
            "--header",
            "@-",
            "--header",
            "Accept: application/json",
            url,
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true);
    command
}

#[test]
fn qwen_subscription_userinfo_requests_json() {
    let command = bearer_command("https://auth.qwen.ai/api/oauth/userinfo");
    let args: Vec<_> = command.as_std().get_args().collect();
    assert!(args
        .windows(2)
        .any(|a| a == ["--header", "Accept: application/json"]));
}
