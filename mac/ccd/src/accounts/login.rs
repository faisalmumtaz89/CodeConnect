use super::*;
use crate::store::Store;
use anyhow::{anyhow, ensure, Context, Result};
use protocol::ws::{AccountFacts, ClientMessage, ServerMessage};

fn identity(
    agent: &str,
    home: Option<&AccountEnv>,
    facts: &AccountFacts,
) -> Option<(String, String)> {
    let email = facts.email.as_deref()?.trim();
    if email.is_empty() {
        return None;
    }
    let id = match agent {
        "codex" => {
            if home.is_some_and(|h| !h.folder().join("auth.json").is_file()) {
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
    if let Some((id, email)) = identity(&row.agent, Some(home), facts) {
        if let Err(err) = store.bind_account(row, &id, &email) {
            crate::log_error!("could not keep the account identity: {err}");
        }
    }
}

async fn facts(
    agent: &str,
    home: Option<&AccountEnv>,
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

// Before minor 82 the app obtains an id and immediately asks to sign it in. Only
// that reply carries the provisional row. A list or a restart cannot publish it.
pub(crate) fn legacy_add(
    store: &Store,
    signs: &SignIns,
    agent: AgentKind,
    label: String,
    request: String,
) -> ServerMessage {
    let label = label.trim();
    if variable(agent.as_str()).is_none() {
        return refused(
            request,
            "This agent has no accounts on this computer.".into(),
        );
    }
    if label.is_empty() || label.chars().count() > LABEL_MAX {
        return refused(
            request,
            format!("An account's name is 1 to {LABEL_MAX} characters."),
        );
    }
    let mut reply = listing(store, Some(request.clone()));
    if let ServerMessage::Accounts { accounts, .. } = &mut reply {
        if accounts
            .iter()
            .any(|a| a.agent == agent && a.label == label)
        {
            return refused(
                request,
                format!(
                    "{} already has an account named {label} on this computer.",
                    product(agent.as_str())
                ),
            );
        }
        let row = match fresh(agent.as_str().to_string(), label.into()) {
            Ok(row) => row,
            Err(e) => return unavailable(request, "start the sign-in", e),
        };
        accounts.push(protocol::ws::AgentAccount {
            provider_id: None,
            same_as: None,
            id: row.id.clone(),
            agent,
            label: row.label.clone(),
            signed_in: None,
            signing_in: false,
            not_separate: false,
            facts: None,
            email: None,
        });
        *signs.legacy.lock().unwrap() = Some(row);
    }
    reply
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
        if logout_home(env, agents, &agent, &home).await.is_ok() {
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
    let (request, agent, target) = match message {
        ClientMessage::AddAccount {
            request_id, agent, ..
        } => (request_id, Some(agent), None),
        ClientMessage::SignInAccount {
            request_id,
            account_id,
            ..
        } => (request_id, None, Some(account_id)),
        _ => unreachable!(),
    };
    let Ok(_guard) = signs.slots.try_lock() else {
        return refused(
            request,
            "A sign-in is already in progress on this computer.".into(),
        );
    };
    let result = verify_login(store, signs, env, agents, (agent, target), &request, wait).await;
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
    home: Option<&AccountEnv>,
    claude: &Path,
) -> Result<Option<String>> {
    let error = || {
        anyhow!(
            "The agent could not verify the {} account. Try again.",
            if home.is_none() {
                "Default"
            } else {
                "existing"
            }
        )
    };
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
    target: (Option<AgentKind>, Option<String>),
    request: &str,
    wait: std::time::Duration,
) -> Result<()> {
    let (agent, target) = target;
    let rows = store.accounts()?;
    let old = rows.iter().find(|r| Some(&r.id) == target.as_ref());
    let mut row = if let Some(old) = old {
        Account {
            slot_id: protocol::uid::new()?,
            ..old.clone()
        }
    } else if let Some(agent) = agent {
        fresh(agent.as_str().into(), String::new())?
    } else {
        let mut pending = signs.legacy.lock().unwrap();
        ensure!(
            pending
                .as_ref()
                .is_some_and(|r| Some(&r.id) == target.as_ref()),
            "That account is no longer on this computer."
        );
        pending.take().unwrap()
    };
    let agent = &row.agent;
    let program = if agent == "antigravity" {
        agents.agy
    } else {
        agents.path(agent)
    }
    .ok_or_else(|| anyhow!("{} isn't installed on this computer.", product(agent)))?;
    let named = matches!(agent.as_str(), "claude" | "codex");
    let root = protocol::root_dir();
    // Older rows acquire a binding only from an authenticated status in their original folder.
    if named {
        let default = if agent == "claude"
            && rows
                .iter()
                .any(|r| r.agent == *agent && r.provider_id.is_none())
        {
            verified_claude_id(env, None, program).await?
        } else {
            None
        };
        for existing in rows
            .iter()
            .filter(|r| r.agent == *agent && r.provider_id.is_none())
        {
            let home =
                AccountEnv::for_account(&root, existing)?.context("unknown account agent")?;
            if let Some(status) = facts(agent, Some(&home), program, env).await {
                if default.is_none() || default != status.provider_id {
                    bind_verified(store, existing, &home, &status);
                }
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
                ensure!(
                    home.folder().join(".sign-in-allowed").is_file(),
                    "Sign-in ended before it finished. Try again."
                );
                tokio::time::sleep(std::time::Duration::from_secs(1)).await;
            }
            Ok::<_, anyhow::Error>(())
        })
        .await
        .context("Sign-in timed out. Try again.")??;
    } else {
        return Err(anyhow!("Sign-in did not start."));
    }
    if named {
        let status = facts(agent, Some(&home), program, env)
            .await
            .context("The agent could not verify this sign-in.")?;
        let (id, email) = identity(agent, Some(&home), &status)
            .context("The agent could not verify this account's identity.")?;
        if let Some(old) = old {
            ensure!(old.provider_id.as_ref() == Some(&id), "Your browser signed in as {email}, not {}. Switch accounts in your browser and try again.", old.email.as_deref().unwrap_or(&old.label));
        }
        if agent == "claude" {
            let already = || {
                anyhow!(
                    "{email} is already here. Switch accounts in your browser, then Add Account."
                )
            };
            if verified_claude_id(env, None, program).await?.as_ref() == Some(&id) {
                return Err(already());
            }
            for other in rows.iter().filter(|r| r.agent == *agent && r.id != row.id) {
                let other_home =
                    AccountEnv::for_account(&root, other)?.context("unknown account agent")?;
                if verified_claude_id(env, Some(&other_home), program)
                    .await?
                    .as_ref()
                    == Some(&id)
                {
                    return Err(already());
                }
            }
        } else if old.is_none() {
            let default = facts(agent, None, program, env)
                .await
                .context("The agent could not verify the Default account. Try again.")?;
            ensure!(
                identity(agent, None, &default).is_none_or(|(other, _)| id != other),
                "{email} is already here. Switch accounts in your browser, then Add Account."
            );
        }
        row.provider_id = Some(id);
        row.email = Some(email);
    } else if let Some(spec) = account_spec(agent).filter(|_| agent != "antigravity") {
        ensure!(
            provider_signed_in(env, &home, Some(program), spec).await == Some(true),
            "The agent could not verify this sign-in."
        );
    }
    store.accept_slot(&row, old)
}
