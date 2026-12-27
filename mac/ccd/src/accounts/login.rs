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

/// Only fixed categories and numeric process/HTTP status may enter a sign-in log.
#[derive(Debug)]
pub(super) enum Failure {
    Exit(Option<i32>),
    Http(u16),
    Missing,
}

impl std::fmt::Display for Failure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Exit(Some(code)) => write!(f, "exit-{code}"),
            Self::Exit(None) => f.write_str("signal"),
            Self::Http(status) => write!(f, "http-{}xx", status / 100),
            Self::Missing => f.write_str("missing-field"),
        }
    }
}
impl std::error::Error for Failure {}

pub(crate) fn login_provider(store: &Store, message: &ClientMessage) -> &'static str {
    let kind = match message {
        ClientMessage::AddAccount { agent, .. } => agent.clone(),
        ClientMessage::SignInAccount { account_id, .. } => {
            let Some(row) = store
                .accounts()
                .ok()
                .and_then(|rows| rows.into_iter().find(|r| &r.id == account_id))
            else {
                return "unknown";
            };
            AgentKind::from_str_lossy(&row.agent)
        }
        _ => return "unknown",
    };
    match kind {
        AgentKind::Claude => "claude",
        AgentKind::Codex => "codex",
        AgentKind::Acp(provider) => provider.wire_name(),
        AgentKind::Unsupported(_) => "unknown",
    }
}

pub(crate) fn log_login_failure(provider: &'static str, stage: &'static str, reason: &str) {
    crate::log_error!("sign-in failed provider={provider} stage={stage} reason={reason}");
}

fn failure_reason(code: &str, error: &anyhow::Error) -> String {
    if let Some(failure) = error.downcast_ref::<Failure>() {
        return failure.to_string();
    }
    match code {
        "login_expired" => "timeout",
        "login_cancelled" => "cancelled",
        "identity_unavailable" => "missing-field",
        _ if error.is::<rusqlite::Error>() => "database",
        _ if error.is::<serde_json::Error>() => "invalid-json",
        _ => match error.downcast_ref::<std::io::Error>().map(|e| e.kind()) {
            Some(std::io::ErrorKind::NotFound) => "missing-file",
            Some(std::io::ErrorKind::PermissionDenied) => "permission-denied",
            Some(std::io::ErrorKind::InvalidData) => "invalid-data",
            Some(_) => "io",
            None => "rejected",
        },
    }
    .into()
}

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
        "codex" => read_facts(env, home, program, None, false).await,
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

pub(super) async fn clear(
    store: &Store,
    root: &Path,
    env: &HashMap<OsString, OsString>,
    agents: Agents<'_>,
) -> Result<()> {
    for (agent, slot, discard) in store.slots_to_clean()? {
        let home =
            AccountEnv::for_slot(root, &agent, &slot, &slot)?.context("unknown account agent")?;
        if let Some((process, boot)) = store.login_process(&slot)? {
            let ended = crate::claude_host::stop_group(process, boot).await;
            if ended != crate::claude_host::Ladder::Done
                && protocol::proc_identity::liveness(&process)
                    != protocol::proc_identity::Liveness::Gone
            {
                continue;
            }
        }
        // File-backed credentials disappear with an abandoned slot, even if its CLI
        // exited before creating a grant or was uninstalled during sign-in.
        let logged_out =
            (discard && agent != "claude") || logout_home(env, agents, &agent, &home).await.is_ok();
        if discard {
            std::fs::remove_dir_all(home.folder())?;
            // The agent's folder goes with its last slot: one that still holds another is not empty, and stays.
            let _ = std::fs::remove_dir(root.join("accounts").join(&agent));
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
        if let Err(err) = clear(store, &protocol::root_dir(), env, agents).await {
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
    let provider = login_provider(store, &message);
    let mut stage = "request";
    let (request, agent, target, method) = match message {
        ClientMessage::AddAccount {
            request_id,
            agent,
            label,
            in_app: true,
            method,
        } => (request_id, Some((agent, label)), None, method),
        ClientMessage::SignInAccount {
            request_id,
            account_id,
            in_app: true,
            method,
        } => (request_id, None, Some(account_id), method),
        ClientMessage::AddAccount { request_id, .. }
        | ClientMessage::SignInAccount { request_id, .. } => {
            log_login_failure(provider, stage, "old-client");
            return refused(request_id, "Update CodeConnect to add accounts.".into());
        }
        _ => unreachable!(),
    };
    let Ok(_guard) = signs.slots.try_lock() else {
        log_login_failure(provider, stage, "busy");
        return refused(
            request,
            "A sign-in is already in progress on this computer.".into(),
        );
    };
    let (mut cancelled, prompt) =
        flow.map_or((None, None), |f| (Some(f.cancelled), Some(f.prompt)));
    let verify = async {
        if method.as_deref() == Some(protocol::ws::SANDBOXES) {
            return sandboxes::allow(store, signs, env, agents, target, &request, wait, prompt)
                .await;
        }
        verify_login(
            store,
            signs,
            env,
            agents,
            (agent, target),
            &request,
            wait,
            prompt,
            method.as_deref(),
            &mut stage,
        )
        .await
    };
    let result = tokio::select! {
        biased;
        _ = async { if let Some(cancelled) = cancelled.as_mut() { let _ = cancelled.await; } }, if cancelled.is_some() => Err(("login_cancelled", anyhow!("Sign-in cancelled."))),
        result = tokio::time::timeout(wait, verify) => match result {
            Ok(result) => result.map_err(|e| {
                let code = if e.is::<IdentityUnavailable>() { "identity_unavailable" } else { "accounts_unavailable" };
                (code, e)
            }),
            Err(_) => Err(("login_expired", anyhow!("Sign-in timed out. Try again."))),
        },
    };
    if result.is_err() {
        signs.end(None).await;
    }
    if let Err(err) = clear(store, &protocol::root_dir(), env, agents).await {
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
        Err((code, error)) => {
            log_login_failure(provider, stage, &failure_reason(code, &error));
            ServerMessage::AccountsRefused {
                request_id: request,
                code: code.into(),
                message: error.to_string(),
            }
        }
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
    target: (Option<(AgentKind, String)>, Option<String>),
    request: &str,
    wait: std::time::Duration,
    prompt: Option<runner::Prompt>,
    method: Option<&str>,
    stage: &mut &'static str,
) -> Result<String> {
    let (agent, target) = target;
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
    // OpenCode signs in to the subscription chosen, or, signing in again, to the account's own, by the command of its
    // major version.
    let chosen = if agent == "opencode" {
        let choice = match old {
            Some(old) => opencode::Choice::of(old.provider_id.as_deref()),
            None => opencode::Choice::named(method)?,
        };
        let version = crate::acp_probe::version_check_cached(
            protocol::acp::AcpProvider::OpenCode.spec(),
            None,
            None,
            env,
            program,
        )
        .await
        .map_err(|(_, detail)| anyhow!(detail))?
        .context("OpenCode did not report its version.")?;
        Some((choice, version.number.0))
    } else {
        None
    };
    let args = runner::login_args(
        agent,
        chosen.map_or(method, |(choice, _)| Some(choice.method())),
        prompt.as_ref().is_some_and(|p| p.on_mac),
        chosen.map(|(_, major)| major),
    )?;
    *stage = "prepare";
    store.stage_slot(agent, &row.slot_id)?;
    let home = AccountEnv::for_account(&root, &row)?
        .context("This agent has no accounts on this computer.")?;
    *stage = "launch";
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
        &args,
    )
    .await?;
    *stage = "login";
    child.await.context("Sign-in ended before it finished.")??;
    *stage = "identity";
    if agent == "copilot" {
        let (name, id, email) = copilot_identity(home.folder()).await?;
        if let Some(previous) = old.and_then(|r| r.provider_id.as_deref()) {
            ensure!(
                id == previous
                    || (old
                        .and_then(|r| r.email.as_deref())
                        .is_some_and(|s| s.eq_ignore_ascii_case(&name))
                        && name.eq_ignore_ascii_case(previous)),
                "This sign-in belongs to another GitHub account."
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
        row.provider_id = Some(id);
        row.email = Some(email);
        *stage = "save";
        store.accept_slot(&row, old)?;
        return Ok(row.id);
    }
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
    let person: Option<(String, Option<String>)> = match agent.as_str() {
        "antigravity" => {
            let credentials = private_json(
                &home
                    .folder()
                    .join(protocol::acp::providers::antigravity::OAUTH_TOKEN_FILE),
            )
            .context("Antigravity did not save this account's sign-in.")?;
            let token = field(&credentials["token"], "access_token")
                .context(Failure::Missing)
                .context("Antigravity did not save this account's sign-in.")?;
            let user = bearer_user(
                "https://www.googleapis.com/oauth2/v2/userinfo",
                &token.into(),
            )
            .await
            .context(IdentityUnavailable)?;
            Some(user)
                .filter(|v| v["verified_email"] != false && v["email_verified"] != false)
                .and_then(|v| Some((field(&v, "id")?.to_owned(), field(&v, "email")?.to_owned())))
                .map(|(id, email)| (id, Some(email)))
        }
        "qwen-code" => Some(
            qwen::identity(store, env, program, &home)
                .await
                .map(|(id, email)| (id, Some(email)))
                .context(IdentityUnavailable)?,
        ),
        // Grok Build 2's Cursor sign-in names no email (`"email": null`, 2.0.15): its user id keeps the account, and
        // the email is the one Grok reports of itself, when it does.
        "grok" => {
            let value = private_json(&home.folder().join("auth.json"))?;
            let mut records = protocol::acp::providers::grok::credential_records(&value);
            let person = records
                .next()
                .filter(|_| records.next().is_none())
                .and_then(|record| {
                    Some((
                        field(record, "user_id")?.to_owned(),
                        field(record, "email").map(str::to_owned),
                    ))
                });
            match person {
                Some((id, None)) => {
                    let about = status_output(env, &home, program, &["about", "--json"]).await;
                    Some((
                        id,
                        about.and_then(|said| protocol::acp::providers::grok::about_email(&said)),
                    ))
                }
                person => person,
            }
        }
        "hermes" => {
            let auth = private_json(&home.folder().join("auth.json"))?;
            let token = auth["providers"]["nous"]["access_token"]
                .as_str()
                .map(str::to_owned)
                .context(Failure::Missing)
                .context("The provider did not save a credential.")?
                .into();
            let profile =
                bearer_user("https://portal.nousresearch.com/api/oauth/account", &token).await?;
            nous_identity(token.expose(), &profile)
        }
        "opencode" => {
            let (choice, _) = chosen.expect("an OpenCode sign-in has its subscription and version");
            let saved = opencode::chosen_sign_in(home.folder(), choice)
                .context(Failure::Missing)
                .context("The provider did not save a credential.")?;
            let person = opencode_identity(choice, &opencode_reply(choice, &saved).await?);
            // A GitHub account whose email is private is named by its login.
            if let Some((_, None, Some(login))) = &person {
                if row.label.is_empty() {
                    row.label.clone_from(login);
                }
            }
            person.map(|(id, email, _)| (id, email))
        }
        _ => command_identity.map(|(id, email)| (id, Some(email))),
    };
    if let Some((id, email)) = person {
        if let Some(previous) = old.and_then(|r| r.provider_id.as_ref()) {
            ensure!(previous == &id, "This sign-in belongs to another account.");
        }
        bind_person(&mut row.provider_id, &mut row.email, id, email);
    } else if !named {
        return Err(IdentityUnavailable.into());
    }
    if !identified(&row) {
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
    *stage = "save";
    store.accept_slot(&row, old)?;
    Ok(row.id)
}

async fn copilot_identity(folder: &Path) -> Result<(String, String, String)> {
    let config = protocol::acp::providers::copilot::read_config(&folder.join("config.json"))?;
    let (login, token) = protocol::acp::providers::copilot::selected_login(&config)
        .context(Failure::Missing)
        .context("Copilot did not save the account.")?;
    let token = token.into();
    let user = bearer_user("https://api.github.com/copilot_internal/user", &token)
        .await
        .context("GitHub could not verify this account's Copilot access.")?;
    let name = field(&user, "login")
        .context(Failure::Missing)
        .context("GitHub did not return a Copilot account.")?
        .to_owned();
    let user = bearer_user("https://api.github.com/user", &token).await?;
    let id = user["id"]
        .as_u64()
        .context(Failure::Missing)
        .context("GitHub did not return the account ID.")?
        .to_string();
    ensure!(
        name.eq_ignore_ascii_case(login)
            && field(&user, "login").is_some_and(|handle| handle.eq_ignore_ascii_case(&name)),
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
            .context(Failure::Missing)
            .context("GitHub did not return a verified account email.")?
            .to_string()
    };
    Ok((name, id, email))
}

/// Nous names an account by its Privy id where it has one, else by the `sub` of the token that just
/// passed the profile check. Its email is kept when the profile gives a valid one.
fn nous_identity(token: &str, profile: &serde_json::Value) -> Option<(String, Option<String>)> {
    use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
    let user = &profile["user"];
    let id = match field(user, "privy_did") {
        Some(privy_did) => privy_did.to_owned(),
        None => {
            let claims = URL_SAFE_NO_PAD.decode(token.split('.').nth(1)?).ok()?;
            field(&serde_json::from_slice(&claims).ok()?, "sub")?.to_owned()
        }
    };
    let email = field(user, "email").filter(|email| valid_email(email));
    Some((id, email.map(str::to_owned)))
}

/// What names the person an OpenCode subscription sign-in `saved` belongs to: its provider's answer to the access token
/// OpenCode saved, never renewed here (Copilot's only once GitHub says the account has Copilot), or, for an OpenCode
/// account, what OpenCode kept of it.
async fn opencode_reply(
    choice: opencode::Choice,
    saved: &opencode::Subscription,
) -> Result<serde_json::Value> {
    use opencode::Choice;
    let token = saved.access.clone().into();
    Ok(match choice {
        Choice::ChatGpt => bearer_user("https://chatgpt.com/backend-api/me", &token).await?,
        Choice::Copilot => {
            bearer_user("https://api.github.com/copilot_internal/user", &token)
                .await
                .context("GitHub could not verify this account's Copilot access.")?;
            bearer_user("https://api.github.com/user", &token).await?
        }
        Choice::SuperGrok => bearer_user("https://auth.x.ai/oauth2/userinfo", &token).await?,
        Choice::OpenCode => saved.metadata.clone().unwrap_or_default(),
    })
}

/// Who an OpenCode subscription's `reply` ([`opencode_reply`]) names: the account's identity, its provider's id after the
/// subscription's prefix ([`opencode::Choice::prefix`]); its email, where the reply gives a valid one (ChatGPT's always
/// gives one); and the login of a GitHub account, which names one whose email is private.
fn opencode_identity(
    choice: opencode::Choice,
    reply: &serde_json::Value,
) -> Option<(String, Option<String>, Option<String>)> {
    use opencode::Choice;
    let email = || {
        field(reply, "email")
            .filter(|email| valid_email(email))
            .map(str::to_owned)
    };
    let (id, email, login) = match choice {
        Choice::ChatGpt => (
            field(reply, "id")?.to_owned(),
            Some(field(reply, "email")?.to_owned()),
            None,
        ),
        Choice::Copilot => (
            reply["id"].as_u64()?.to_string(),
            email(),
            Some(field(reply, "login")?.to_owned()),
        ),
        Choice::SuperGrok => (field(reply, "sub")?.to_owned(), email(), None),
        Choice::OpenCode => (field(reply, "accountID")?.to_owned(), email(), None),
    };
    Some((format!("{}{id}", choice.prefix()), email, login))
}

/// A kept account has a stable id from its provider, and an email only if the provider gave a valid one.
/// A verified sign-in is the row's identity; the address it names is the row's, and one it does not name leaves the
/// row's own (a reconnect whose profile has no address).
pub(super) fn bind_person(
    provider_id: &mut Option<String>,
    held: &mut Option<String>,
    id: String,
    email: Option<String>,
) {
    *provider_id = Some(id);
    *held = email.or(held.take());
}

fn identified(row: &Account) -> bool {
    match row.email.as_deref() {
        Some(email) => valid_email(email),
        None => row.provider_id.is_some(),
    }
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

#[path = "qwen.rs"]
mod qwen;

/// Send a token only to the provider's fixed HTTPS endpoint, through stdin.
pub(super) async fn bearer_user(
    url: &'static str,
    token: &protocol::secret::Redacted,
) -> Result<serde_json::Value> {
    bearer_get(url, token, &[]).await
}

/// `url`'s JSON reply to the token, with `headers` (name, value) beside it; the token's line and theirs go to curl
/// through stdin, never on its command line.
pub(super) async fn bearer_get(
    url: &str,
    token: &protocol::secret::Redacted,
    headers: &[(&str, &str)],
) -> Result<serde_json::Value> {
    identity_response(bearer_output(bearer_command(url), token, headers).await?)
}

/// `url`'s JSON reply to `body`, POSTed as JSON with the token; the token's line goes to curl through stdin.
pub(super) async fn bearer_post(
    url: &str,
    token: &protocol::secret::Redacted,
    body: &str,
) -> Result<serde_json::Value> {
    let mut command = bearer_command(url);
    command.args(["--header", "Content-Type: application/json", "--data", body]);
    identity_response(bearer_output(command, token, &[]).await?)
}

async fn bearer_output(
    mut command: tokio::process::Command,
    token: &protocol::secret::Redacted,
    headers: &[(&str, &str)],
) -> Result<std::process::Output> {
    use tokio::io::AsyncWriteExt;
    let value = token.expose();
    ensure!(
        !value.is_empty() && value.len() <= 16384 && value.bytes().all(|b| b.is_ascii_graphic()),
        "Invalid sign-in token."
    );
    ensure!(
        headers.iter().all(|(_, value)| value.len() <= 1024
            && value.bytes().all(|b| b == b' ' || b.is_ascii_graphic())),
        "Invalid request header."
    );
    let mut child = crate::spawn::spawn(&mut command)?;
    let mut input = child
        .stdin
        .take()
        .context("Could not check the sign-in token.")?;
    input.write_all(b"Authorization: Bearer ").await?;
    input.write_all(value.as_bytes()).await?;
    input.write_all(b"\n").await?;
    for (name, value) in headers {
        input
            .write_all(format!("{name}: {value}\n").as_bytes())
            .await?;
    }
    drop(input);
    Ok(child.wait_with_output().await?)
}

fn identity_response(output: std::process::Output) -> Result<serde_json::Value> {
    let split = output.stdout.iter().rposition(|&b| b == b'\n');
    let status = split.and_then(|i| {
        std::str::from_utf8(&output.stdout[i + 1..])
            .ok()?
            .parse::<u16>()
            .ok()
    });
    if let Some(status) = status.filter(|s| (300..600).contains(s)) {
        return Err(anyhow::Error::new(Failure::Http(status)))
            .context("The provider declined the sign-in.");
    }
    if !output.status.success() {
        return Err(anyhow::Error::new(Failure::Exit(output.status.code())))
            .context("The provider declined the sign-in.");
    }
    let end = split
        .filter(|_| matches!(status, Some(200..=299)))
        .context("The provider did not return an HTTP success status.")?;
    Ok(serde_json::from_slice(&output.stdout[..end])?)
}

fn bearer_command(url: &str) -> tokio::process::Command {
    use std::process::Stdio;
    let mut command = tokio::process::Command::new(protocol::system_tool::curl());
    command
        .env_clear()
        .args([
            "--disable",
            "--silent",
            "--fail",
            "--write-out",
            "\n%{http_code}",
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
fn bearer_profile_requests_json() {
    let command = bearer_command("https://api.github.com/user");
    let args: Vec<_> = command.as_std().get_args().collect();
    assert!(args
        .windows(2)
        .any(|a| a == ["--header", "Accept: application/json"]));
}

#[test]
fn identity_check_records_only_the_http_failure_class() {
    use std::os::unix::process::ExitStatusExt;
    let output = |code, body: &[u8]| std::process::Output {
        status: std::process::ExitStatus::from_raw(code << 8),
        stdout: body.to_vec(),
        stderr: Vec::new(),
    };
    for (body, expected) in [
        (b"private-fixture\n401".as_slice(), "http-4xx"),
        (b"\n503", "http-5xx"),
        (b"\n000", "exit-22"),
    ] {
        let err = identity_response(output(22, body))
            .unwrap_err()
            .context(IdentityUnavailable);
        assert_eq!(failure_reason("identity_unavailable", &err), expected);
    }
    assert_eq!(
        identity_response(output(0, b"{\"sub\":\"example\"}\n200")).unwrap()["sub"],
        "example"
    );
    assert_eq!(
        failure_reason("identity_unavailable", &IdentityUnavailable.into()),
        "missing-field"
    );
}

#[test]
fn nous_names_an_account_by_its_privy_id_else_by_the_token_subject() {
    use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
    let token = |claims: &str| format!("h.{}.s", URL_SAFE_NO_PAD.encode(claims));
    let signed = token(r#"{"sub":"nas_user:1"}"#);
    let profile = |user: &str| serde_json::from_str(&format!(r#"{{"user":{user}}}"#)).unwrap();
    let pair = |id: &str| Some((id.to_owned(), Some("a@b.test".to_owned())));
    let both = profile(r#"{"privy_did":"did:privy:1","email":"a@b.test"}"#);
    assert_eq!(nous_identity(&signed, &both), pair("did:privy:1"));
    let native = profile(r#"{"privy_did":null,"email":"a@b.test"}"#);
    assert_eq!(nous_identity(&signed, &native), pair("nas_user:1"));
    assert_eq!(nous_identity(&token("{}"), &native), None);
    assert_eq!(nous_identity("opaque", &native), None);
}

#[test]
fn a_nous_account_without_an_email_is_kept_by_its_stable_id() {
    use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
    let token = |claims: &str| format!("h.{}.s", URL_SAFE_NO_PAD.encode(claims));
    let signed = token(r#"{"sub":"nas_user:1"}"#);
    let profile = |user: &str| serde_json::from_str(&format!(r#"{{"user":{user}}}"#)).unwrap();
    let id = |value: &str| Some((value.to_owned(), None));
    assert_eq!(
        nous_identity(&signed, &profile(r#"{"privy_did":"did:privy:1"}"#)),
        id("did:privy:1")
    );
    assert_eq!(
        nous_identity(&signed, &profile(r#"{"email":null}"#)),
        id("nas_user:1")
    );
    assert_eq!(
        nous_identity(&signed, &profile(r#"{"email":"not an address"}"#)),
        id("nas_user:1")
    );
    assert_eq!(
        nous_identity(&token("{}"), &profile(r#"{"email":"a@b.test"}"#)).map(|p| p.1),
        None
    );
}

#[test]
fn an_account_needs_a_stable_id_or_a_valid_email() {
    let account = |provider_id: Option<&str>, email: Option<&str>| Account {
        provider_id: provider_id.map(Into::into),
        email: email.map(Into::into),
        ..fresh("hermes".into(), "Work".into()).unwrap()
    };
    assert!(identified(&account(Some("nas_user:1"), None)));
    assert!(identified(&account(None, Some("a@b.test"))));
    assert!(!identified(&account(None, None)));
    assert!(!identified(&account(
        Some("nas_user:1"),
        Some("not an address")
    )));
}

/// Each OpenCode subscription's reply, shaped as its provider's, names the account; a GitHub account whose email is
/// private keeps its login to be named by.
#[test]
fn an_opencode_subscription_names_its_account() {
    use opencode::Choice;
    use serde_json::json;
    let email = Some("person@example.test");
    for (choice, reply, person) in [
        (
            Choice::ChatGpt,
            json!({"id": "user-abc", "email": "person@example.test", "name": "P"}),
            Some(("user-abc", email, None)),
        ),
        (
            Choice::Copilot,
            json!({"login": "octo", "id": 123, "email": null, "name": "Octo"}),
            Some(("github-copilot:123", None, Some("octo"))),
        ),
        (
            Choice::Copilot,
            json!({"login": "octo", "id": 123, "email": "person@example.test"}),
            Some(("github-copilot:123", email, Some("octo"))),
        ),
        (
            Choice::SuperGrok,
            json!({"email": "person@example.test", "email_verified": true, "family_name": "F", "given_name": "G",
                   "name": "G F", "picture": "https://example.test/p.png", "sub": "s1"}),
            Some(("xai:s1", email, None)),
        ),
        (
            Choice::OpenCode,
            json!({"server": "https://opencode.ai", "accountID": "acc1", "email": "person@example.test",
                   "orgID": "o1", "orgName": "Org"}),
            Some(("opencode:acc1", email, None)),
        ),
        (Choice::ChatGpt, json!({"id": "user-abc"}), None),
        (Choice::Copilot, json!({"login": "octo", "id": "123"}), None),
        (
            Choice::OpenCode,
            json!({"email": "person@example.test"}),
            None,
        ),
    ] {
        assert_eq!(
            opencode_identity(choice, &reply),
            person.map(|(id, email, login)| (
                id.to_owned(),
                email.map(str::to_owned),
                login.map(str::to_owned)
            )),
            "{choice:?} {reply}"
        );
    }
}
