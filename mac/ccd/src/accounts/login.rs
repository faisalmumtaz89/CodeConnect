use super::*;
use crate::store::Store;
use anyhow::{anyhow, ensure, Context, Result};
use protocol::ws::{AccountFacts, ClientMessage, ServerMessage};

fn identity(agent: &str, home: &AccountEnv, facts: &AccountFacts) -> Option<(String, String)> {
    let email = facts.email.as_deref()?.trim();
    if email.is_empty() {
        return None;
    }
    let id = match agent {
        "codex" => {
            if !home.folder().join("auth.json").is_file() {
                return None;
            }
            email.to_ascii_lowercase()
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

async fn close_terminal(folder: &Path) -> std::io::Result<bool> {
    use std::os::fd::AsRawFd;
    if let Err(err) = std::fs::remove_file(folder.join(".sign-in-allowed")) {
        if err.kind() != std::io::ErrorKind::NotFound {
            return Err(err);
        }
    }
    let lock = match std::fs::File::open(folder.join(".sign-in-lock")) {
        Ok(lock) => lock,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(true),
        Err(err) => return Err(err),
    };
    let deadline = tokio::time::Instant::now() + LOGOUT_WAIT;
    loop {
        // SAFETY: the file holds this descriptor across the flock call.
        if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } == 0 {
            return Ok(true);
        }
        let err = std::io::Error::last_os_error();
        if err.kind() != std::io::ErrorKind::WouldBlock {
            return Err(err);
        }
        if tokio::time::Instant::now() >= deadline {
            return Ok(false);
        }
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    }
}

async fn clear(store: &Store, env: &HashMap<OsString, OsString>, agents: Agents<'_>) -> Result<()> {
    let root = protocol::root_dir();
    for (agent, slot, discard) in store.slots_to_clean()? {
        let home =
            AccountEnv::for_slot(&root, &agent, &slot, &slot)?.context("unknown account agent")?;
        if account_spec(&agent).is_some_and(|s| s.account_login_in_terminal)
            && !close_terminal(home.folder()).await?
        {
            continue;
        }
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
        if (discard && agent != "claude" && agent != "copilot")
            || logout_home(env, agents, &agent, &home).await.is_ok()
        {
            if discard {
                std::fs::remove_dir_all(home.folder())?;
            }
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
) -> ServerMessage {
    let (request, agent, target, token) = match message {
        ClientMessage::AddAccount {
            request_id,
            agent,
            label,
            token,
        } => (request_id, Some((agent, label)), None, token),
        ClientMessage::SignInAccount {
            request_id,
            account_id,
            token,
        } => (request_id, None, Some(account_id), token),
        _ => unreachable!(),
    };
    let Ok(_guard) = signs.slots.try_lock() else {
        return refused(
            request,
            "A sign-in is already in progress on this computer.".into(),
        );
    };
    let result = verify_login(
        store,
        signs,
        env,
        agents,
        (agent, target, token),
        &request,
        wait,
    )
    .await;
    if let Err(err) = clear(store, env, agents).await {
        crate::log_error!("could not finish account cleanup: {err}");
    }
    match result {
        Ok(()) => listing(store, Some(request)),
        Err(e) => refused(request, e.to_string()),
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
) -> Result<()> {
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
    if named && target.is_some() && old.is_some_and(|old| old.provider_id.is_none()) {
        return Err(anyhow!(
            "This account's previous sign-in could not be verified. Use Add Account to sign in."
        ));
    }
    store.stage_slot(agent, &row.slot_id)?;
    let home = AccountEnv::for_account(&root, &row)?
        .context("This agent has no accounts on this computer.")?;
    if agent == "copilot" {
        let token = token.context("Enter a GitHub token with Copilot access.")?;
        let user = bearer_user("https://api.github.com/copilot_internal/user", &token)
            .await
            .context("GitHub could not verify this token's Copilot access.")?;
        let name = field(&user, "login")
            .context("GitHub did not return a Copilot account.")?
            .to_owned();
        if let Some(previous) = old.and_then(|r| r.provider_id.as_deref()) {
            ensure!(
                name.eq_ignore_ascii_case(previous),
                "This token belongs to another GitHub account."
            );
        }
        protocol::copilot::store(&row.slot_id, &token)
            .context("CodeConnect could not save the Copilot token.")?;
        row.provider_id = Some(name.to_ascii_lowercase());
        row.email = Some(name);
        return store.accept_slot(&row, old);
    }
    let (send, done) = tokio::sync::oneshot::channel();
    let (reply, child) = login_in_slot(
        store,
        signs,
        move |ok| {
            let _ = send.send(ok);
        },
        env,
        agents,
        request.to_string(),
        &row,
        wait,
    )
    .await;
    if let ServerMessage::AccountsRefused { message, .. } = reply {
        return Err(anyhow!(message));
    }
    if let Some(child) = child {
        child.await?;
        ensure!(
            done.await.unwrap_or(false),
            "Sign-in ended before it finished. Try again."
        );
    } else if let Some(spec) = account_spec(agent).filter(|s| s.account_login_in_terminal) {
        tokio::time::timeout(wait, async {
            while provider_signed_in(env, &home, Some(program), spec).await != Some(true) {
                if !home.folder().join(".sign-in-allowed").is_file() {
                    ensure!(
                        provider_signed_in(env, &home, Some(program), spec).await == Some(true),
                        "Sign-in ended before it finished. Try again."
                    );
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_secs(1)).await;
            }
            Ok::<_, anyhow::Error>(())
        })
        .await
        .context("Sign-in timed out. Try again.")??;
    } else {
        return Err(anyhow!("Sign-in did not start."));
    }
    let mut command_identity = None;
    if named {
        let status = facts(agent, &home, program, env)
            .await
            .context("The agent could not verify this sign-in.")?;
        let (id, email) = identity(agent, &home, &status)
            .context("The agent could not verify this account's identity.")?;
        if let Some(old) = old.filter(|r| r.provider_id.is_some()) {
            ensure!(old.provider_id.as_ref() == Some(&id), "Your browser signed in as {email}, not {}. Switch accounts in your browser and try again.", old.email.as_deref().unwrap_or(&old.label));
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
        let status = status_output(env, &home, program, omp::ACCOUNTS)
            .await
            .filter(|output| omp::signed_in(output))
            .context("The agent could not verify this sign-in.")?;
        command_identity = omp::account_identity(&status);
    } else if let Some(spec) = account_spec(agent) {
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
                    .join("antigravity-cli/antigravity-oauth-token"),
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
            user.and_then(|v| Some((field(&v, "id")?.to_owned(), field(&v, "email")?.to_owned())))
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
        _ => command_identity,
    };
    if let Some((id, email)) = person {
        if let Some(previous) = old.and_then(|r| r.provider_id.as_ref()) {
            ensure!(previous == &id, "This sign-in belongs to another account.");
        }
        row.provider_id = Some(id);
        row.email = Some(email);
    } else if matches!(agent.as_str(), "antigravity" | "qwen-code" | "grok" | "omp")
        && old.is_some_and(|r| r.provider_id.is_some())
    {
        return Err(anyhow!(
            "The agent could not verify this account's identity."
        ));
    }
    store.accept_slot(&row, old)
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
    let token = field(&value["tokens"], "access_token")?.into();
    let user = bearer_user("https://auth.qwen.ai/api/oauth/userinfo", &token)
        .await
        .ok()?;
    Some((
        field(&user, "sub")?.to_owned(),
        field(&user, "email")
            .or_else(|| field(&user, "name"))?
            .to_owned(),
    ))
}

/// Send a token only to the provider's fixed HTTPS endpoint, through stdin.
async fn bearer_user(
    url: &'static str,
    token: &protocol::secret::Redacted,
) -> Result<serde_json::Value> {
    use std::process::Stdio;
    use tokio::io::AsyncWriteExt;
    let value = token.expose();
    ensure!(
        !value.is_empty() && value.len() <= 16384 && value.bytes().all(|b| b.is_ascii_graphic()),
        "Invalid sign-in token."
    );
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
            url,
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true);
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
