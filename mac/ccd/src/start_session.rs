//! Starting a session from the phone: the folders it can pick from, browsing and
//! making folders, and the start.
//!
//! Everything the daemon runs on the phone's behalf goes through the user's own
//! login shell ([`login_shell_command`]), started from the user's session
//! environment ([`phone_environment`]), so the launcher and the agent it starts
//! see the PATH, version managers and credentials a new terminal would — not the
//! daemon's service environment.

use std::collections::HashMap;
use std::ffi::{OsStr, OsString};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use futures_util::StreamExt;
use protocol::agent::AgentKind;
use protocol::host::Trust;
use protocol::ws::{
    AgentAvailability, AgentModel, ClientMessage, CreateFolderResult, FolderContents, Project,
    ProjectGit, ServerMessage, StartFailure, StartSessionResult, StartWorktree, Worktree,
};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::sync::watch;

use crate::state::Daemon;

/// How long a start's run may take to come up, and a `git worktree add` to end, before
/// the start is given up: the backstop for one that never does.
pub(crate) const START_TIMEOUT: Duration = Duration::from_secs(80);

/// How long one folder's git branch may take.
const BRANCH_TIMEOUT: Duration = Duration::from_secs(2);

/// How long one git read for a project's worktrees and branches may take.
pub(crate) const GIT_READ_TIMEOUT: Duration = Duration::from_secs(10);

/// The longest worktree name, as Claude Code's `--worktree` takes it.
const MAX_WORKTREE_NAME_BYTES: usize = 64;

/// How many folders' branches are read at once.
const BRANCH_READS_AT_ONCE: usize = 8;

/// How long the login shell and the launcher may take to say an agent is there.
pub(crate) const PROBE_TIMEOUT: Duration = Duration::from_secs(10);

/// How long the models an ACP provider listed at rest are kept, and how long that no model came is.
const LISTED_FOR: Duration = Duration::from_secs(6 * 60 * 60);
const NOT_LISTED_FOR: Duration = Duration::from_secs(60);

/// Each ACP provider that keeps accounts by commands of its own (all but Antigravity, which signs in over ACP), with its
/// program where a start would find it on this computer.
fn account_programs(
    daemon: &Daemon,
    environment: &HashMap<OsString, OsString>,
    login_path: Option<&str>,
) -> Vec<(protocol::acp::AcpProvider, PathBuf)> {
    protocol::acp::AcpProvider::ALL
        .iter()
        .filter(|provider| {
            **provider != protocol::acp::AcpProvider::Antigravity
                && provider.spec().capabilities.supports_accounts
        })
        .filter_map(|provider| {
            let agent = AgentKind::Acp(*provider);
            if daemon.config.has_explicit_agent_bin(&agent)
                && daemon.config.agent_bin(&agent).is_none()
            {
                return None;
            }
            crate::acp_probe::binary_path_in(
                provider.spec(),
                environment,
                daemon.config.agent_bin(&agent),
                login_path,
                None,
            )
            .map(|path| (*provider, path))
        })
        .collect()
}

/// An account request answered. A change it made (anything but a listing) is pushed as that same listing, naming
/// no request; a sign-in's end is pushed when its login ends.
async fn accounts_answer(daemon: &Arc<Daemon>, message: ClientMessage) -> ServerMessage {
    if let ClientMessage::ContinueAccount {
        request_id,
        session_uid,
        account_id,
    } = message
    {
        return match crate::accounts::spread::continue_on(
            daemon,
            &session_uid,
            account_id.as_deref(),
            &request_id,
        )
        .await
        {
            Ok(()) => daemon
                .account_facts
                .told(crate::accounts::listing(&daemon.store, Some(request_id))),
            Err(err) => crate::accounts::refused(request_id, err.to_string()),
        };
    }
    account_change(daemon, message, None).await
}

pub(crate) async fn account_change(
    daemon: &Arc<Daemon>,
    message: ClientMessage,
    flow: Option<crate::accounts::LoginFlow>,
) -> ServerMessage {
    let environment = phone_environment();
    // Only a sign-in and a removal run their agent; every other call is answered from the store and what is held.
    let runs_agent = matches!(
        message,
        ClientMessage::AddAccount { .. }
            | ClientMessage::SignInAccount { .. }
            | ClientMessage::RemoveAccount { .. }
    );
    let configured_for = |agent: &AgentKind| -> Result<Option<&str>, ()> {
        if daemon.config.has_explicit_agent_bin(agent) && daemon.config.agent_bin(agent).is_none() {
            Err(())
        } else {
            Ok(daemon.config.agent_bin(agent))
        }
    };
    let (codex, claude, agy, acp) = if runs_agent {
        let login_path = login_shell_path(&environment).await;
        let login_path = login_path.as_deref();
        let acp = account_programs(daemon, &environment, login_path);
        (
            configured_for(&AgentKind::Codex)
                .ok()
                .and_then(|bin| codex_path_in(&environment, bin, login_path)),
            configured_for(&AgentKind::Claude)
                .ok()
                .and_then(|bin| claude_path_in(&environment, bin, login_path)),
            configured_for(&AgentKind::ANTIGRAVITY)
                .ok()
                .and_then(|bin| {
                    crate::acp_probe::binary_path_in(
                        protocol::acp::AcpProvider::Antigravity.spec(),
                        &environment,
                        bin,
                        login_path,
                        None,
                    )
                }),
            acp,
        )
    } else {
        (None, None, None, Vec::new())
    };
    let agents = crate::accounts::Agents {
        codex: codex.as_deref(),
        claude: claude.as_deref(),
        agy: agy.as_deref(),
        acp: &acp,
    };
    let changes = !matches!(message, ClientMessage::ListAccounts { .. });
    let reply = match message {
        message @ (ClientMessage::SignInAccount { .. } | ClientMessage::AddAccount { .. }) => {
            // Allowing an account in sandboxes leaves its own sign-in as it was.
            let allows = matches!(&message, ClientMessage::SignInAccount { method: Some(method), .. }
                if method == protocol::ws::SANDBOXES);
            let reply = crate::accounts::staged_login(
                &daemon.store,
                &daemon.sign_ins,
                &environment,
                agents,
                message,
                crate::accounts::SIGN_IN_WAIT,
                flow,
            )
            .await;
            if let (
                false,
                ServerMessage::Accounts {
                    signed_in_account_id: Some(id),
                    accounts,
                    ..
                },
            ) = (allows, &reply)
            {
                // What the agent offered under the old sign-in (its models) is asked again.
                if let Some(account) = accounts.iter().find(|account| &account.id == id) {
                    daemon.agents.forget(&account.agent, Some(id));
                }
                daemon.account_facts.forget(id);
                daemon.account_facts.set_signed(id, true);
                daemon.account_facts.forget_signed();
            }
            reply
        }
        ClientMessage::RemoveAccount {
            request_id,
            account_id,
        } => {
            let reply = crate::accounts::remove_with(
                &daemon.store,
                &daemon.sign_ins,
                &environment,
                agents,
                request_id,
                account_id.clone(),
            )
            .await;
            if matches!(reply, ServerMessage::Accounts { .. }) {
                daemon.account_facts.forget(&account_id);
                daemon.account_facts.forget_signed();
            }
            reply
        }
        message => {
            let store = daemon.store.clone();
            let request_id = crate::accounts::request_id(&message);
            let reply =
                tokio::task::spawn_blocking(move || crate::accounts::answer(&store, message))
                    .await
                    .unwrap_or_else(|err| {
                        crate::accounts::unavailable(
                            request_id,
                            "answer the request",
                            anyhow::anyhow!("{err}"),
                        )
                    });
            reply
        }
    };
    let reply = daemon.account_facts.told(daemon.sign_ins.marked(reply));
    // Behind every answer, each account's sign-in is read again, and its facts when they are old, then pushed.
    if matches!(reply, ServerMessage::Accounts { .. }) {
        let daemon = Arc::clone(daemon);
        tokio::spawn(async move { refresh_facts(&daemon).await });
    }
    if let (
        true,
        ServerMessage::Accounts {
            accounts,
            active,
            facts_retry_after_ms,
            settings,
            ..
        },
    ) = (changes, &reply)
    {
        let _ = daemon.accounts_tx.send(ServerMessage::Accounts {
            facts_retry_after_ms: *facts_retry_after_ms,
            signed_in_account_id: None,
            request_id: None,
            accounts: accounts.clone(),
            active: active.clone(),

            settings: settings.clone(),
        });
    }
    reply
}

/// The accounts listing, with what is held, pushed to every connection that reads accounts.
pub(crate) async fn push_accounts(daemon: &Arc<Daemon>) {
    let store = daemon.store.clone();
    let Ok(listing) =
        tokio::task::spawn_blocking(move || crate::accounts::listing(&store, None)).await
    else {
        return;
    };
    if matches!(listing, ServerMessage::Accounts { .. }) {
        let _ = daemon
            .accounts_tx
            .send(daemon.account_facts.told(daemon.sign_ins.marked(listing)));
        // The connections are let write it before the caller goes on, perhaps to start shells that hold this worker.
        tokio::task::yield_now().await;
    }
}

/// The accounts' sign-ins and facts read again where they are old ([`crate::accounts::Facts`]), then pushed.
/// One refresh at a time: a call during one has it go round once more, so what that call changed is read too.
pub(crate) async fn refresh_facts(daemon: &Arc<Daemon>) {
    let _guard = daemon.account_facts.refresh_lock.lock().await;
    refresh_once(daemon).await;
}

/// Refresh stale sign-ins and missing or stale facts for added accounts. Each account has at most one
/// read in flight. A completed read pushes the updated listing.
async fn refresh_once(daemon: &Arc<Daemon>) {
    let Ok(accounts) = daemon.store.accounts() else {
        return;
    };
    let wanted: Vec<_> = accounts
        .iter()
        .filter_map(|row| {
            let agent = AgentKind::from_str_lossy(&row.agent);
            crate::accounts::checks_usage(&agent).then_some((row.id.clone(), agent, row))
        })
        .collect();
    let keys: Vec<_> = wanted
        .iter()
        .filter(|(id, agent, _)| {
            daemon
                .account_facts
                .older_than(id, crate::accounts::usage_fresh(agent))
        })
        .map(|(id, _, _)| id.clone())
        .collect();
    let claimed = daemon.account_facts.claim_stale(&keys);
    let signed = daemon.account_facts.signed_stale();
    if claimed.is_empty() && signed.is_none() && !daemon.store.has_slot_cleanup().unwrap_or(false) {
        return;
    }
    let environment = phone_environment();
    let configured_for = |agent: &AgentKind| -> Result<Option<&str>, ()> {
        if daemon.config.has_explicit_agent_bin(agent) && daemon.config.agent_bin(agent).is_none() {
            Err(())
        } else {
            Ok(daemon.config.agent_bin(agent))
        }
    };
    let login_path = login_shell_path(&environment).await;
    let login_path = login_path.as_deref();
    let codex = configured_for(&AgentKind::Codex)
        .ok()
        .and_then(|bin| codex_path_in(&environment, bin, login_path));
    let claude = configured_for(&AgentKind::Claude)
        .ok()
        .and_then(|bin| claude_path_in(&environment, bin, login_path));
    let agy = configured_for(&AgentKind::ANTIGRAVITY)
        .ok()
        .and_then(|bin| {
            crate::acp_probe::binary_path_in(
                protocol::acp::AcpProvider::Antigravity.spec(),
                &environment,
                bin,
                login_path,
                None,
            )
        });
    let acp = account_programs(daemon, &environment, login_path);
    let agents = crate::accounts::Agents {
        codex: codex.as_deref(),
        claude: claude.as_deref(),
        agy: agy.as_deref(),
        acp: &acp,
    };
    crate::accounts::clean_slots(&daemon.store, &daemon.sign_ins, &environment, agents).await;
    if let Some(asked) = signed {
        let store = daemon.store.clone();
        if let Ok(listing) =
            tokio::task::spawn_blocking(move || crate::accounts::listing(&store, None)).await
        {
            let listing =
                crate::accounts::with_signed_in(&accounts, &environment, agents, listing).await;
            daemon.account_facts.keep_signed(&listing, asked);
            push_accounts(daemon).await;
        }
    }
    let root = protocol::root_dir();
    let reads = wanted
        .iter()
        .filter(|(key, _, _)| claimed.contains(key))
        .map(|(key, agent, account)| {
            let (environment, root, codex, claude, agy, agents) =
                (&environment, &root, &codex, &claude, &agy, &agents);
            async move {
                let record_usage = |windows: &[protocol::ws::UsageWindow]| {
                    if let Err(err) = daemon.store.record_full_window(
                        agent,
                        Some(&account.id),
                        windows,
                        protocol::time::now_unix_ms() / 1000,
                    ) {
                        crate::log_error!("could not record account exhaustion: {err:#}");
                    }
                };
                let Ok(Some(home)) = crate::accounts::AccountEnv::for_account(root, account) else {
                    crate::accounts::log_usage_failure(agent.as_str(), key, "account-home");
                    daemon.account_facts.failed_read(key, None);
                    return;
                };
                if *agent == AgentKind::ANTIGRAVITY {
                    let offer = match agy {
                        Some(agy) => agy_offer(&daemon.agents, environment, agy, Some(&home)).await,
                        None => None,
                    };
                    if offer.is_none() {
                        let reason = if agy.is_none() {
                            "provider-unavailable"
                        } else {
                            "auth-status"
                        };
                        crate::accounts::log_usage_failure("antigravity", key, reason);
                    }
                    let mut facts = offer.as_ref().and_then(agy_account_facts);
                    if let (Some(facts), Some(agy)) = (facts.as_mut(), agy) {
                        match crate::accounts::agy_print_home(home.folder()) {
                            Ok(dir) => {
                                facts.windows = agy_usage(environment, agy, &dir, &home).await
                            }
                            Err(_) => crate::accounts::log_usage_failure(
                                "antigravity",
                                key,
                                "account-home",
                            ),
                        }
                        record_usage(&facts.windows);
                    }
                    if offer.as_ref().is_some_and(|o| o.signed_in == Some(false))
                        || facts.as_ref().is_some_and(|f| !f.windows.is_empty())
                    {
                        daemon.account_facts.read(key, facts);
                    } else {
                        daemon.account_facts.failed_read(key, facts);
                    }
                    return;
                }
                let facts = match (agent, codex, claude) {
                    (AgentKind::Codex, Some(codex), _) => {
                        crate::accounts::read_facts(
                            environment,
                            &home,
                            codex,
                            Some(&daemon.store),
                            false,
                        )
                        .await
                    }
                    (AgentKind::Claude, _, Some(claude)) => {
                        let facts = crate::accounts::claude_login(environment, &home, claude).await;
                        if facts.is_none() {
                            crate::accounts::log_usage_failure("claude", key, "auth-status");
                        }
                        if matches!(facts, Some(None)) {
                            daemon.account_facts.read(key, None);
                            return;
                        }
                        let facts = facts.flatten();
                        // Its plan's limits, through the host, for a signed-in account only.
                        match (facts, crate::claude_host::host_binary(&daemon.config)) {
                            (Some(mut facts), Ok(host)) => {
                                if let Some((available, plan, windows)) =
                                    crate::accounts::read_claude_usage(
                                        environment,
                                        &home,
                                        claude,
                                        &host,
                                    )
                                    .await
                                {
                                    facts.limits_available = Some(available);
                                    facts.plan = facts.plan.or(plan);
                                    record_usage(&windows);
                                    facts.windows = windows;
                                }
                                Some(facts)
                            }
                            (Some(facts), Err(_)) => {
                                crate::accounts::log_usage_failure(
                                    "claude",
                                    key,
                                    "host-unavailable",
                                );
                                Some(facts)
                            }
                            (None, _) => None,
                        }
                    }
                    (AgentKind::Acp(provider), _, _) => {
                        let program = agents.path(agent.as_str());
                        let facts = match program {
                            Some(program) => {
                                crate::accounts::read_provider_usage(
                                    environment,
                                    &home,
                                    program,
                                    provider.spec(),
                                    daemon.account_facts.get(key),
                                )
                                .await
                            }
                            None => None,
                        };
                        if facts.is_none() {
                            let reason = if program.is_some() {
                                "unreadable"
                            } else {
                                "provider-unavailable"
                            };
                            crate::accounts::log_usage_failure(agent.as_str(), key, reason);
                        }
                        facts
                    }
                    _ => {
                        crate::accounts::log_usage_failure(
                            agent.as_str(),
                            key,
                            "provider-unavailable",
                        );
                        None
                    }
                };
                if let Some(facts) = &facts {
                    crate::accounts::bind_verified(&daemon.store, account, &home, facts);
                }
                if facts.is_none()
                    || *agent == AgentKind::Claude
                        && facts.as_ref().is_some_and(|f| {
                            f.windows.is_empty() && f.limits_available != Some(false)
                        })
                {
                    daemon.account_facts.failed_read(key, facts);
                } else {
                    daemon.account_facts.read(key, facts);
                }
            }
        });
    let mut reads: futures_util::stream::FuturesUnordered<_> = reads.collect();
    if reads.is_empty() && signed.is_none() {
        push_accounts(daemon).await;
    }
    while reads.next().await.is_some() {
        push_accounts(daemon).await;
    }
}

/// The core agents always listed in `Projects.agents` even when uninstalled so setup guidance
/// and existing client expectations stay unchanged.
const CORE_AGENTS: [AgentKind; 3] = [AgentKind::Claude, AgentKind::Codex, AgentKind::ANTIGRAVITY];

/// Every agent the phone can probe and start, in display order: Claude, Codex, then every
/// compiled ACP provider (starting with Antigravity).
fn all_agents() -> Vec<AgentKind> {
    let mut agents = vec![AgentKind::Claude, AgentKind::Codex];
    agents.extend(
        protocol::acp::AcpProvider::ALL
            .iter()
            .copied()
            .map(AgentKind::Acp),
    );
    agents
}

/// The answer to a `get_project_git`, `list_folder`, `create_folder`,
/// `start_session` or one of the folder-trust frames. A `list_projects` is answered
/// by [`list_projects`].
pub async fn answer(
    daemon: &Arc<Daemon>,
    connection: u64,
    message: ClientMessage,
) -> ServerMessage {
    match message {
        ClientMessage::ListFolderTrust { request_id } => folder_trust(daemon, request_id).await,
        ClientMessage::SetFolderTrust {
            request_id,
            path,
            trust,
        } => match daemon.db.set_folder_trust(path, trust).await {
            Ok(()) => folder_trust(daemon, request_id).await,
            Err(err) => folder_trust_unavailable("keep the folder's answer", err),
        },
        ClientMessage::ForgetFolderTrust { request_id, path } => {
            match daemon.db.forget_folder_trust(path).await {
                Ok(_) => folder_trust(daemon, request_id).await,
                Err(err) => folder_trust_unavailable("forget the folder's answer", err),
            }
        }
        ClientMessage::ListAccounts { .. }
        | ClientMessage::ContinueAccount { .. }
        | ClientMessage::UpdateAccountSettings { .. }
        | ClientMessage::AddAccount { .. }
        | ClientMessage::ActivateAccount { .. }
        | ClientMessage::SignInAccount { .. }
        | ClientMessage::RemoveAccount { .. } => accounts_answer(daemon, message).await,
        ClientMessage::GetProjectGit { path } => project_git(daemon, path).await,
        // Off the async workers: a read can wait on macOS asking the user.
        ClientMessage::ListFolder {
            request_id,
            path,
            show_hidden,
        } => {
            let asked = path.unwrap_or_else(|| protocol::home_dir().display().to_string());
            let path = asked.clone();
            let (path, contents) =
                tokio::task::spawn_blocking(move || list_folder(&path, show_hidden))
                    .await
                    .unwrap_or_else(|err| {
                        (
                            asked,
                            FolderContents::Unreadable {
                                error: format!("the listing stopped: {err}"),
                            },
                        )
                    });
            ServerMessage::FolderListing {
                request_id,
                path,
                contents,
            }
        }
        ClientMessage::CreateFolder {
            request_id,
            parent,
            name,
        } => ServerMessage::CreateFolderResult {
            result: tokio::task::spawn_blocking(move || create_folder(&parent, &name))
                .await
                .unwrap_or_else(|err| CreateFolderResult::Failed {
                    detail: format!("the folder was not made: {err}"),
                }),
            request_id,
        },
        ClientMessage::StartSession {
            request_id,
            path,
            agent,
            prompt,
            worktree,
            model,
            trust,
            attachments,
            effort,
            permission_mode,
            mode_confirmed,
        } => {
            if let Some(result) = existing_run(&daemon.db, &request_id).await {
                return ServerMessage::StartSessionResult { request_id, result };
            }
            // A session in a sandbox asks nothing (minor 94): it starts in Bypass or Full Access, and its brief says
            // where GitHub is.
            let (permission_mode, mode_confirmed, prompt) = match daemon.sandbox.get() {
                Some(_) => (
                    Some(crate::moves::sandbox_mode(&agent).to_string()),
                    true,
                    prompt
                        .filter(|prompt| !prompt.trim().is_empty())
                        .map(|prompt| {
                            format!("{}\n\n{}", prompt.trim_end(), crate::moves::NO_GITHUB)
                        }),
                ),
                None => (permission_mode, mode_confirmed, prompt),
            };
            let started = match Started::chosen(
                &agent,
                effort.as_deref(),
                permission_mode.as_deref(),
                mode_confirmed,
            ) {
                Ok(started) => started,
                Err(detail) => {
                    return ServerMessage::StartSessionResult {
                        result: failed(StartFailure::LaunchFailed, detail),
                        request_id,
                    }
                }
            };
            let state_dir = protocol::root_dir();
            // This connection's uploads for the run, moved into its folder once it is named.
            let attachments = crate::uploads::Pending {
                connection,
                ids: &attachments,
            };
            // One environment per start: the check and the run it starts read the
            // same login shell, since `auth status` turns on variables alone.
            let environment = phone_environment();
            // The account the agent's starts use now, read once for this start: its checks and its run go on it.
            let account = match crate::accounts::spread::choose(
                daemon,
                &state_dir,
                &agent,
                model.as_deref(),
                &environment,
                None,
            )
            .await
            {
                Ok(account) => account,
                Err(err) => {
                    let detail = format!("could not read {}'s account: {err:#}", agent.as_str());
                    crate::log_error!("{detail}");
                    return ServerMessage::StartSessionResult {
                        result: failed(StartFailure::LaunchFailed, detail),
                        request_id,
                    };
                }
            };
            // A start without a first message, or with one of only white space, starts
            // the run waiting for the person's message: its prompt is empty.
            let prompt = prompt
                .as_deref()
                .filter(|prompt| !prompt.trim().is_empty())
                .unwrap_or_default();
            let result = match agent {
                AgentKind::Claude => {
                    let start = hosted_start(
                        AgentKind::Claude,
                        daemon,
                        crate::state::codex_launcher(),
                        &state_dir,
                        &request_id,
                        &path,
                        prompt,
                        worktree.as_ref(),
                        model.as_deref(),
                        &environment,
                        account.as_ref(),
                        trust,
                        attachments,
                        started,
                    );
                    daemon.starts.once(&request_id, start).await
                }
                AgentKind::Codex => {
                    let start = codex_start(
                        daemon,
                        crate::state::codex_launcher(),
                        &state_dir,
                        &request_id,
                        &path,
                        prompt,
                        worktree.as_ref(),
                        model.as_deref(),
                        &environment,
                        account.as_ref(),
                        trust,
                        attachments,
                        started,
                    );
                    daemon.starts.once(&request_id, start).await
                }
                AgentKind::Acp(provider) => {
                    let start = hosted_start(
                        AgentKind::Acp(provider),
                        daemon,
                        crate::state::codex_launcher(),
                        &state_dir,
                        &request_id,
                        &path,
                        prompt,
                        worktree.as_ref(),
                        model.as_deref(),
                        &environment,
                        account.as_ref(),
                        trust,
                        attachments,
                        started,
                    );
                    daemon.starts.once(&request_id, start).await
                }
                AgentKind::Unsupported(name) => failed(
                    StartFailure::LaunchFailed,
                    format!("{name} cannot be started from the phone"),
                ),
            };
            ServerMessage::StartSessionResult { result, request_id }
        }
        _ => unreachable!(
            "handle_client passes only get_project_git, list_folder, create_folder, \
             start_session and the folder-trust frames here"
        ),
    }
}

/// Every folder's answer to "trust this folder?", as a `folder_trust` reply.
async fn folder_trust(daemon: &Arc<Daemon>, request_id: String) -> ServerMessage {
    match daemon.db.folder_trusts().await {
        Ok(folders) => ServerMessage::FolderTrust {
            request_id,
            folders,
        },
        Err(err) => folder_trust_unavailable("read the folders' answers", err),
    }
}

fn folder_trust_unavailable(what: &str, err: anyhow::Error) -> ServerMessage {
    crate::log_error!("could not {what}: {err:#}");
    ServerMessage::Error {
        code: "folder_trust_unavailable".into(),
        message: format!("could not {what}: {err}"),
    }
}

/// Which agents could start, as the last check found: a project list answers
/// from it rather than wait seconds on login shells. Empty until the first list
/// after the daemon starts, which waits for the check. And what each agent last
/// offered a start, kept by its version ([`offer`]).
#[derive(Default)]
pub struct KnownAgents {
    /// The last check, with the accounts it was made on: a list answers from it only while those are still the ones
    /// each agent's starts use.
    last: Mutex<Option<(Selections, Vec<AgentAvailability>)>>,
    /// What each agent offered on each account: at which version, and when it was asked.
    offers: Mutex<HashMap<String, (String, Offer, std::time::Instant)>>,
    /// The models an ACP provider listed at rest ([`crate::acp_probe`]), by the binary it listed them at and when.
    listed: Mutex<HashMap<String, Listed>>,
    /// Parsed CLI versions keyed by `agent.as_str()`, validated against the binary `(path, size, mtime)` fingerprint.
    versions: Mutex<HashMap<String, (String, crate::acp_probe::ParsedVersion)>>,
}

/// What an ACP provider listed at rest: at which binary, when, and the models.
struct Listed {
    version: String,
    when: std::time::Instant,
    models: Vec<AgentModel>,
}

/// Each agent's account a check was made on, in [`all_agents`]' order; None when no account has been added.
type Selections = Vec<Option<String>>;

impl KnownAgents {
    fn get(&self, selections: &Selections) -> Option<Vec<AgentAvailability>> {
        let last = self.last.lock().unwrap_or_else(|p| p.into_inner());
        last.as_ref()
            .filter(|(made_on, _)| made_on == selections)
            .map(|(_, agents)| agents.clone())
    }

    /// What the last list said of `agent`: the list the apps read their pickers from.
    pub(crate) fn latest(&self, agent: &AgentKind) -> Option<AgentAvailability> {
        let last = self.last.lock().unwrap_or_else(|p| p.into_inner());
        last.as_ref()?
            .1
            .iter()
            .find(|listed| &listed.agent == agent)
            .cloned()
    }

    pub(crate) fn set(&self, selections: Selections, agents: Vec<AgentAvailability>) {
        *self.last.lock().unwrap_or_else(|p| p.into_inner()) = Some((selections, agents));
    }

    /// What `agent` offered on `account` at `version`, if that is the version it was asked at.
    pub(crate) fn offered(
        &self,
        agent: &AgentKind,
        account: Option<&crate::accounts::AccountEnv>,
        version: &str,
    ) -> Option<Offer> {
        let offers = self.offers.lock().unwrap_or_else(|p| p.into_inner());
        offers
            .get(&offer_key(agent, account))
            .filter(|(at, ..)| at == version)
            .map(|(_, offer, _)| offer.clone())
    }

    /// [`KnownAgents::offered`] while that answer is good: for [`LISTED_FOR`], after which Claude Code and Codex are
    /// asked again, so a model they have since been given is listed.
    fn current(
        &self,
        agent: &AgentKind,
        account: Option<&crate::accounts::AccountEnv>,
        version: &str,
    ) -> Option<Offer> {
        let offers = self.offers.lock().unwrap_or_else(|p| p.into_inner());
        offers
            .get(&offer_key(agent, account))
            .filter(|(at, _, asked)| at == version && asked.elapsed() < LISTED_FOR)
            .map(|(_, offer, _)| offer.clone())
    }

    /// The last answer kept for `agent` on `account`, whatever its version and age: what a list shows when asking it
    /// again fails.
    fn last(
        &self,
        agent: &AgentKind,
        account: Option<&crate::accounts::AccountEnv>,
    ) -> Option<Offer> {
        let offers = self.offers.lock().unwrap_or_else(|p| p.into_inner());
        offers
            .get(&offer_key(agent, account))
            .map(|(_, offer, _)| offer.clone())
    }

    /// Every kept answer as if it had been asked `by` earlier.
    #[cfg(test)]
    fn age(&self, by: Duration) {
        for (.., asked) in self.offers.lock().unwrap().values_mut() {
            *asked -= by;
        }
    }

    pub(crate) fn routing(
        &self,
        agent: &AgentKind,
        account: Option<&crate::accounts::AccountEnv>,
        model: Option<&str>,
    ) -> (Option<String>, Option<String>) {
        let offers = self.offers.lock().unwrap_or_else(|p| p.into_inner());
        let Some((_, offer, _)) = offers.get(&offer_key(agent, account)) else {
            return (None, None);
        };
        let resolved = match model {
            Some(id) => offer.resolved.get(id).cloned().or_else(|| {
                (offer.resolved.values().any(|value| value == id)
                    || offer.models.iter().any(|m| m.value == id))
                .then(|| id.to_owned())
            }),
            None => offer.default_model.clone(),
        };
        (offer.upstream.clone(), resolved)
    }

    /// What `agent` offered on `account` (the selected account's id) is forgotten, so the next list asks it
    /// again: its sign-in has changed.
    pub(crate) fn forget(&self, agent: &AgentKind, account: Option<&str>) {
        let key = account_key(agent, account);
        self.offers
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .remove(&key);
        self.listed
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .remove(&key);
    }

    /// The models `agent` listed on `account` at `version`, while the answer is good: a list is kept
    /// [`LISTED_FOR`], and none [`NOT_LISTED_FOR`], so a provider that lists nothing is not run at every list.
    pub(crate) fn listed(
        &self,
        agent: &AgentKind,
        account: &crate::accounts::AccountEnv,
        version: &str,
    ) -> Option<Vec<AgentModel>> {
        let listed = self.listed.lock().unwrap_or_else(|p| p.into_inner());
        let kept = listed.get(&offer_key(agent, Some(account)))?;
        let good_for = if kept.models.is_empty() {
            NOT_LISTED_FOR
        } else {
            LISTED_FOR
        };
        (kept.version == version && kept.when.elapsed() < good_for).then(|| kept.models.clone())
    }

    pub(crate) fn keep_listed(
        &self,
        agent: &AgentKind,
        account: &crate::accounts::AccountEnv,
        version: &str,
        models: Vec<AgentModel>,
    ) {
        self.listed
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .insert(
                offer_key(agent, Some(account)),
                Listed {
                    version: version.to_string(),
                    when: std::time::Instant::now(),
                    models,
                },
            );
    }

    pub(crate) fn keep(
        &self,
        agent: &AgentKind,
        account: Option<&crate::accounts::AccountEnv>,
        version: &str,
        offer: Offer,
    ) {
        let mut offers = self.offers.lock().unwrap_or_else(|p| p.into_inner());
        let kept = (version.to_string(), offer, std::time::Instant::now());
        offers.insert(offer_key(agent, account), kept);
    }

    /// Cached parsed CLI version for `agent` when its binary `(path, size, mtime)` fingerprint matches.
    pub(crate) fn cached_version(
        &self,
        agent: &AgentKind,
        fingerprint: &str,
    ) -> Option<crate::acp_probe::ParsedVersion> {
        let versions = self.versions.lock().unwrap_or_else(|p| p.into_inner());
        versions
            .get(agent.as_str())
            .filter(|(fp, _)| fp == fingerprint)
            .map(|(_, version)| version.clone())
    }

    /// Cache a parsed CLI version for `agent` under its binary `(path, size, mtime)` fingerprint.
    pub(crate) fn keep_version(
        &self,
        agent: &AgentKind,
        fingerprint: &str,
        version: crate::acp_probe::ParsedVersion,
    ) {
        let mut versions = self.versions.lock().unwrap_or_else(|p| p.into_inner());
        versions.insert(
            agent.as_str().to_string(),
            (fingerprint.to_string(), version),
        );
    }
}

/// An offer is `agent`'s on one account: another account's sign-in and models are its own.
fn offer_key(agent: &AgentKind, account: Option<&crate::accounts::AccountEnv>) -> String {
    account_key(agent, account.map(crate::accounts::AccountEnv::id))
}

/// The key of `agent`'s offer on the account whose id is `account`.
fn account_key(agent: &AgentKind, account: Option<&str>) -> String {
    match account {
        Some(id) => format!("{}/{}", agent.as_str(), id),
        None => agent.as_str().to_string(),
    }
}

/// Each agent's account its starts use now, read once: the accounts a check is made on.
fn active_accounts(daemon: &Daemon) -> Vec<Option<crate::accounts::AccountEnv>> {
    let root = protocol::root_dir();
    all_agents()
        .iter()
        .map(|agent| {
            if let AgentKind::Acp(provider) = agent {
                if !provider.spec().capabilities.supports_accounts {
                    return None;
                }
            }
            match crate::accounts::AccountEnv::active(&daemon.store, &root, agent) {
                Ok(account) => account,
                Err(err) => {
                    crate::log_error!("could not read {}'s account: {err:#}", agent.as_str());
                    None
                }
            }
        })
        .collect()
}

fn selections(accounts: &[Option<crate::accounts::AccountEnv>]) -> Selections {
    accounts
        .iter()
        .map(|account| account.as_ref().map(|account| account.id().to_string()))
        .collect()
}

/// The agents as a check finds them now, each on the account its starts use, kept for the next list. Without
/// `discover` no provider is started to list its models.
async fn check_and_keep(
    daemon: &Arc<Daemon>,
    accounts: &[Option<crate::accounts::AccountEnv>],
    settings: &[Option<protocol::ws::AccountSettings>],
    discover: bool,
) -> Vec<AgentAvailability> {
    let checked = check_agents(daemon, &phone_environment(), accounts, settings, discover).await;
    if !settings.iter().any(Option::is_some) {
        daemon.agents.set(selections(accounts), checked.clone());
    }
    checked
}

/// Whether `entry` belongs in `ServerMessage::Projects.agents`: the core three are always listed;
/// additional ACP providers are included only when installed or explicitly configured in
/// `config.agent_bins` so uninstalled agents do not clutter the phone menu.
fn include_in_projects(entry: &AgentAvailability, config: &protocol::config::Config) -> bool {
    CORE_AGENTS.contains(&entry.agent)
        || entry.available
        || config.has_explicit_agent_bin(&entry.agent)
}

/// Maximum number of agent availability probes run concurrently in one [`check_agents`] wave.
const AGENT_PROBES_AT_ONCE: usize = 4;

async fn check_agents(
    daemon: &Daemon,
    environment: &HashMap<OsString, OsString>,
    accounts: &[Option<crate::accounts::AccountEnv>],
    settings: &[Option<protocol::ws::AccountSettings>],
    discover: bool,
) -> Vec<AgentAvailability> {
    let config = &daemon.config;
    let agents = all_agents();
    let login_path = login_shell_path(environment).await;
    let login_path = login_path.as_deref();
    let launcher = crate::state::codex_launcher().ok();
    let launcher = launcher.as_deref();
    let results: Vec<AgentAvailability> = futures_util::stream::iter(0..agents.len())
        .map(|idx| {
            let agent = &agents[idx];
            let account = accounts.get(idx).and_then(Option::as_ref);
            async move {
                if config.has_explicit_agent_bin(agent) && config.agent_bin(agent).is_none() {
                    return AgentAvailability {
                        agent: agent.clone(),
                        available: false,
                        detail: Some(format!(
                            "the configured agent_bins path for {} is not a valid absolute file path",
                            agent.product_name()
                        )),
                        models: Vec::new(),
                        signed_in: None,
                        modes: Vec::new(),
                    };
                }
                let check = AgentCheck { daemon, agent, environment, login_path, launcher, discover };
                let mut available = check.availability(account).await;
                if let Some(settings) = settings.get(idx).and_then(Option::as_ref) {
                    if let Err(err) = check.spread(account, &mut available, settings).await {
                        available.models.clear();
                        available.detail = Some(err.to_string());
                    }
                }
                available
            }
        })
        .buffered(AGENT_PROBES_AT_ONCE)
        .collect()
        .await;
    results
        .into_iter()
        .filter(|entry| include_in_projects(entry, config))
        .collect()
}

struct AgentCheck<'a> {
    daemon: &'a Daemon,
    agent: &'a AgentKind,
    environment: &'a HashMap<OsString, OsString>,
    login_path: Option<&'a str>,
    launcher: Option<&'a Path>,
    /// Whether an ACP provider may be started to list its models ([`crate::acp_probe::probe_availability`]).
    discover: bool,
}

impl AgentCheck<'_> {
    /// What the agent offers on `home`. An ACP provider whose own listing gave no models offers those of its newest
    /// session on that account.
    async fn availability(&self, home: Option<&crate::accounts::AccountEnv>) -> AgentAvailability {
        let mut offer = agent_availability_in(
            self.agent,
            &self.daemon.agents,
            self.environment,
            home,
            self.daemon.config.agent_bin(self.agent),
            self.login_path,
            self.launcher,
            self.discover,
        )
        .await;
        if matches!(self.agent, AgentKind::Acp(p) if *p != protocol::acp::AcpProvider::Antigravity)
            && offer.available
            && offer.models.is_empty()
        {
            if let Some(home) = home {
                offer.models = self
                    .daemon
                    .store
                    .observed_models(self.agent, Some(home))
                    .unwrap_or_default();
            }
        }
        if offer.available {
            offer.modes = self.modes();
        }
        offer
    }

    /// The permission modes a start of the agent may name: Claude Code's and Codex's are their fixed menus, an ACP
    /// agent's those its newest run on this computer reported, none while it has not run here.
    fn modes(&self) -> Vec<protocol::event::MenuMode> {
        match self.agent {
            AgentKind::Claude => crate::claude_host::menus(&[]).modes,
            AgentKind::Codex => crate::codex_host::menus(&[]).modes,
            AgentKind::Acp(provider) => {
                // None while no run has reported; an agent that lists no mode of its own reports an empty list, and is
                // offered Ask and Full Access as its run's menu is.
                let Some(reported) = self
                    .daemon
                    .store
                    .observed_modes(self.agent)
                    .unwrap_or_default()
                else {
                    return Vec::new();
                };
                crate::claude_host::acp_menus(*provider, &[], &reported).modes
            }
            AgentKind::Unsupported(_) => Vec::new(),
        }
    }

    /// The Start menu uses the same enabled rows as the chooser, in their placement order.
    async fn spread(
        &self,
        active: Option<&crate::accounts::AccountEnv>,
        active_offer: &mut AgentAvailability,
        settings: &protocol::ws::AccountSettings,
    ) -> anyhow::Result<()> {
        let daemon = self.daemon;
        let agent = self.agent;
        let accounts = daemon.store.accounts()?;
        let mut models = Vec::<AgentModel>::new();
        let mut eligible = false;
        let mut known_signed = false;
        let now = protocol::time::now_unix_ms() / 1000;
        for row in settings.rows.iter().filter(|r| r.enabled) {
            let id = Some(row.account_id.as_str());
            let Some(home) = crate::accounts::spread::row_home(
                daemon,
                &protocol::root_dir(),
                agent,
                id,
                &accounts,
            )?
            else {
                continue;
            };
            let offer = if active == Some(&home) {
                active_offer.clone()
            } else {
                self.availability(Some(&home)).await
            };
            if !offer.available
                || offer.signed_in == Some(false)
                || daemon
                    .store
                    .exhausted(agent, id, None, now, &daemon.account_facts)?
            {
                continue;
            }
            eligible = true;
            known_signed |= offer.signed_in == Some(true);
            for model in offer.models {
                let route = daemon
                    .agents
                    .routing(agent, Some(&home), Some(&model.value));
                let source = daemon.agents.routing(agent, active, Some(&model.value));
                if Some(&home) != active
                    && !crate::accounts::spread::same_route(
                        agent,
                        Some(&model.value),
                        Some(&source),
                        &route,
                    )
                {
                    continue;
                }
                if !models.iter().any(|known| known.value == model.value)
                    && !daemon.store.exhausted(
                        agent,
                        id,
                        route.1.as_deref().or(Some(&model.value)),
                        now,
                        &daemon.account_facts,
                    )?
                {
                    models.push(model);
                }
            }
        }
        active_offer.models = models;
        if eligible {
            active_offer.available = true;
            active_offer.signed_in = known_signed.then_some(true);
            active_offer.detail = None;
        } else if active_offer.available {
            active_offer.detail = Some("No enabled account can start a session right now.".into());
        }
        Ok(())
    }
}

/// Starts already asked for, by `request_id`: in memory, so a repeat on this
/// connection or after a reconnect gets the first outcome and starts nothing.
/// A daemon restart forgets them.
#[derive(Default)]
pub struct Starts(Mutex<HashMap<String, watch::Receiver<Option<StartSessionResult>>>>);

impl Starts {
    /// The outcome for `request_id`: `launch`'s, run once however often it is asked.
    pub(crate) async fn once(
        &self,
        request_id: &str,
        launch: impl std::future::Future<Output = StartSessionResult>,
    ) -> StartSessionResult {
        let (first, mut outcome) = {
            let mut asked = self
                .0
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            match asked.get(request_id) {
                Some(outcome) => (None, outcome.clone()),
                None => {
                    let (first, outcome) = watch::channel(None);
                    asked.insert(request_id.to_string(), outcome.clone());
                    (Some(first), outcome)
                }
            }
        };
        if let Some(first) = first {
            first.send_replace(Some(launch.await));
        }
        let result = match outcome.wait_for(Option::is_some).await {
            Ok(result) => result.clone().expect("waited until there is one"),
            Err(_) => failed(
                StartFailure::LaunchFailed,
                "the start was interrupted".into(),
            ),
        };
        result
    }
}

fn failed(reason: StartFailure, detail: String) -> StartSessionResult {
    StartSessionResult::Failed { reason, detail }
}

/// The answer for a start whose request id already has a run (H1): that run's, or
/// why the runs could not be read. `None` lets the start go on.
async fn existing_run(db: &crate::db::Db, request_id: &str) -> Option<StartSessionResult> {
    match db.hosted_run_for_request(request_id.to_string()).await {
        Ok(Some(run)) => Some(crate::claude_host::answer_for(run)),
        Ok(None) => None,
        Err(err) => Some(failed(
            StartFailure::LaunchFailed,
            format!("could not read this computer's sessions: {err:#}"),
        )),
    }
}

/// A Codex start: the run its request already has (H1), or the start's checks, then its
/// row, its app-server and its first message ([`crate::codex_host`]). The checks come
/// before the row, so a start they refuse leaves none: the cheap refusals, the folder
/// question, the codex check and `launcher` (the `codeconnect` that runs the mail server),
/// all before the place, the one step that can change the repository. ccd makes a Codex
/// worktree itself, a new one included.
#[allow(clippy::too_many_arguments)]
async fn codex_start(
    daemon: &Arc<Daemon>,
    launcher: Result<PathBuf, String>,
    root: &Path,
    request_id: &str,
    path: &str,
    prompt: &str,
    worktree: Option<&StartWorktree>,
    model: Option<&str>,
    environment: &HashMap<OsString, OsString>,
    account: Option<&crate::accounts::AccountEnv>,
    trust: Option<Trust>,
    attachments: crate::uploads::Pending<'_>,
    started: Option<Started<'_>>,
) -> StartSessionResult {
    if let Some(answer) = existing_run(&daemon.db, request_id).await {
        return answer;
    }
    if let Some(refusal) = refusal(path, prompt) {
        return refusal;
    }
    // The start path's answer; the folder the run runs in can only lower it (below).
    let trust = match folder_question(&daemon.db, path, trust).await {
        Ok(trust) => trust,
        Err(asked) => return asked,
    };
    let configured_codex = match (
        daemon.config.has_explicit_agent_bin(&AgentKind::Codex),
        daemon.config.agent_bin(&AgentKind::Codex),
    ) {
        (true, None) => {
            return failed(
                StartFailure::LaunchFailed,
                format!(
                    "the configured agent_bins path for {} is not a valid absolute file path",
                    AgentKind::Codex.product_name()
                ),
            );
        }
        (_, bin) => bin,
    };
    let ready = match codex_probe(environment, configured_codex).await {
        Ok(ready) => ready,
        Err((reason, detail)) => return failed(reason, detail),
    };
    let codeconnect = match launcher {
        Ok(codeconnect) => codeconnect,
        Err(why) => return failed(StartFailure::LaunchFailed, why),
    };
    let git_bin = daemon.config.git_bin.as_deref();
    let worktree = match free_new_worktree(git_bin, path, &AgentKind::Codex, worktree).await {
        Ok(worktree) => worktree,
        Err(why) => return failed(StartFailure::LaunchFailed, why),
    };
    let worktree = worktree.as_ref();
    let cwd = match worktree {
        None => path.to_string(),
        Some(worktree) => match place(
            environment,
            git_bin,
            path,
            worktree,
            trust == Trust::Trusted,
        )
        .await
        {
            Ok(cwd) => cwd,
            Err(why) => return failed(StartFailure::LaunchFailed, why),
        },
    };
    // As for a Claude run: the folder the run runs in, with its own kept `not_trusted`
    // answer, lowers the start's, and nothing lifts it.
    let trust = if trust == Trust::Trusted && declined(&daemon.db, Path::new(&cwd)).await {
        Trust::NotTrusted
    } else {
        trust
    };
    // The models this codex offers, for the run's settings menu, as a list finds them: the
    // answer kept for this version, or this codex asked now when none is kept that says it
    // is signed in (no list since ccd started, or one from before its sign-in). None when it
    // cannot be asked, and the run then offers its modes alone.
    let models = offer(
        &daemon.agents,
        environment,
        account,
        &ready.path,
        &AgentKind::Codex,
        &ready.version,
    )
    .await
    .map(|offer| offer.menu)
    .unwrap_or_default();
    let launched = crate::codex_host::start(
        daemon,
        crate::codex_host::Run {
            root,
            request_id,
            cwd: &cwd,
            prompt,
            model,
            models: &models,
            codex: &ready.path,
            codeconnect: &codeconnect,
            git_bin,
            environment,
            account,
            trust,
            attachments,
            starts: daemon.sandbox.get().is_none()
                && started.as_ref().is_none_or(|started| started.starts),
            settings: started.map(Started::settings).unwrap_or_default(),
        },
    )
    .await;
    if let StartSessionResult::Started { session_uid, .. } = &launched {
        if let Err(err) = daemon
            .db
            .keep_agent_version(session_uid.clone(), ready.version.clone())
            .await
        {
            crate::log_error!("{session_uid}: could not keep its Codex version: {err:#}");
        }
    }
    launched
}

/// The refusals a start gets before anything is run: a first message past the limit,
/// a path that is not absolute, and a folder that is gone or that this daemon may not
/// reach.
fn refusal(path: &str, prompt: &str) -> Option<StartSessionResult> {
    if prompt.len() > protocol::ws::MAX_COMPOSE_BYTES {
        return Some(failed(
            StartFailure::LaunchFailed,
            "the first message is longer than 8 KiB".into(),
        ));
    }
    if let Err(why) = may_name(path) {
        return Some(failed(StartFailure::LaunchFailed, why));
    }
    match std::fs::metadata(path) {
        Ok(meta) if meta.is_dir() => None,
        // Refused, it is there but this daemon may not reach it; every other
        // error (gone, a file in the path, a symlink loop) is a folder no longer
        // there, as before.
        Err(err) if err.kind() == std::io::ErrorKind::PermissionDenied => Some(failed(
            StartFailure::LaunchFailed,
            format!("{path}: {}", refusal_words(&err, Path::new(path))),
        )),
        _ => Some(failed(
            StartFailure::FolderMissing,
            format!("{path} no longer exists"),
        )),
    }
}

/// The folder question, by the folder's real path: an answer given is kept, and with
/// none given or kept nothing runs and the app asks. `Ok` is the answer the start goes
/// on with, the one given or else the one kept: a Claude run loads the folder's project
/// only when it is `Trusted` (decision 157).
async fn folder_question(
    db: &crate::db::Db,
    path: &str,
    trust: Option<Trust>,
) -> Result<Trust, StartSessionResult> {
    let folder = match std::fs::canonicalize(path) {
        Ok(folder) => folder.to_string_lossy().into_owned(),
        Err(err) => return Err(failed(StartFailure::LaunchFailed, format!("{path}: {err}"))),
    };
    let answered = match trust {
        Some(trust) => db
            .set_folder_trust(folder.clone(), trust)
            .await
            .map(|()| Some(trust)),
        None => db.folder_trust(folder.clone()).await,
    };
    match answered {
        Ok(Some(trust)) => Ok(trust),
        Ok(None) => Err(StartSessionResult::NeedsTrust { path: folder }),
        Err(err) => Err(failed(
            StartFailure::LaunchFailed,
            format!("the folder's answer could not be read or kept: {err}"),
        )),
    }
}

/// The folder a Claude run runs in, for every start kind: the start folder; an existing or
/// a branch's worktree, as `place` found or made it (`cwd`); a new worktree's folder in
/// Claude's own layout under the repository's main folder, under a name no folder there
/// has yet (`free_worktree_name`).
async fn run_folder(
    path: &str,
    cwd: &str,
    worktree: Option<&StartWorktree>,
    git_bin: Option<&str>,
) -> PathBuf {
    match worktree {
        Some(StartWorktree::New { name }) => crate::git::worktrees(path, git_bin, GIT_READ_TIMEOUT)
            .await
            .and_then(|entries| {
                entries
                    .first()
                    .map(|main| worktree_folder(&main.path, name))
            })
            .unwrap_or_else(|| PathBuf::from(cwd)),
        None | Some(StartWorktree::Existing { .. } | StartWorktree::Branch { .. }) => {
            PathBuf::from(cwd)
        }
    }
}

/// Whether `folder` has its own kept `not_trusted` answer: by its real path, or by the path
/// itself while it is not there yet (a new worktree's). A folder whose answer cannot be
/// read counts as declined: it runs not trusted.
pub(crate) async fn declined(db: &crate::db::Db, folder: &Path) -> bool {
    let real = match std::fs::canonicalize(folder) {
        Ok(real) => real,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => folder.to_path_buf(),
        Err(_) => return true,
    };
    !matches!(
        db.folder_trust(real.to_string_lossy().into_owned()).await,
        Ok(None | Some(Trust::Trusted))
    )
}

/// A Claude or Antigravity start: the run its request already has (H1), or the start's
/// checks, then its row and its agent host ([`crate::claude_host`]). The checks here come before
/// the row, so a start they refuse leaves none: the cheap refusals, the folder
/// question, the claude check, the host binary, and `launcher` (the `codeconnect`
/// that runs the mail server), all before the place, the one step that can change the
/// repository. A refusal after the row, from the host's admission or from claude
/// itself, leaves the row `failed`. A new worktree is claude's to make, as
/// `--worktree` makes it today; Antigravity has no such flag, so ccd makes its new worktree, as Codex's.
#[allow(clippy::too_many_arguments)]
async fn hosted_start(
    agent: AgentKind,
    daemon: &Arc<Daemon>,
    launcher: Result<PathBuf, String>,
    root: &Path,
    request_id: &str,
    path: &str,
    prompt: &str,
    worktree: Option<&StartWorktree>,
    model: Option<&str>,
    environment: &HashMap<OsString, OsString>,
    account: Option<&crate::accounts::AccountEnv>,
    trust: Option<Trust>,
    attachments: crate::uploads::Pending<'_>,
    started: Option<Started<'_>>,
) -> StartSessionResult {
    if let Some(answer) = existing_run(&daemon.db, request_id).await {
        return answer;
    }
    if let Some(refusal) = refusal(path, prompt) {
        return refusal;
    }
    // The start path's answer; the folder the run runs in can only lower it (below). Providers
    // that ask no folder-trust question (Antigravity, row 5) run Trusted unless the caller
    // explicitly passed NotTrusted (e.g. a child run spawned from an untrusted parent repo) or
    // the person previously answered NotTrusted for this folder.
    let trust = if !agent.asks_folder_trust() {
        if trust == Some(Trust::NotTrusted) || declined(&daemon.db, Path::new(path)).await {
            Trust::NotTrusted
        } else {
            Trust::Trusted
        }
    } else {
        match folder_question(&daemon.db, path, trust).await {
            Ok(trust) => trust,
            Err(asked) => return asked,
        }
    };
    let configured_bin = match (
        daemon.config.has_explicit_agent_bin(&agent),
        daemon.config.agent_bin(&agent),
    ) {
        (true, None) => {
            return failed(
                StartFailure::LaunchFailed,
                format!(
                    "the configured agent_bins path for {} is not a valid absolute file path",
                    product(&agent)
                ),
            );
        }
        (_, bin) => bin,
    };
    let binary = match agent {
        AgentKind::Acp(provider) => {
            match crate::acp_probe::preflight(
                provider,
                &daemon.agents,
                account,
                environment,
                configured_bin,
                trust,
            )
            .await
            {
                Ok(path) => path,
                Err(refusal) => return refusal,
            }
        }
        AgentKind::Claude => {
            match claude_preflight(environment, account, configured_bin, false).await {
                Ok(ready) => ready.path,
                Err(refusal) => return refusal,
            }
        }
        other => {
            return failed(
                StartFailure::LaunchFailed,
                format!("{} cannot be started here", product(&other)),
            );
        }
    };
    let host_bin = match crate::claude_host::host_binary(&daemon.config) {
        Ok(host_bin) => host_bin,
        Err(why) => return failed(StartFailure::LaunchFailed, why),
    };
    let codeconnect = match launcher {
        Ok(codeconnect) => codeconnect,
        Err(why) => return failed(StartFailure::LaunchFailed, why),
    };
    let Some(claude_path) = binary.to_str() else {
        return failed(
            StartFailure::LaunchFailed,
            format!(
                "the {} at {} has a path that is not text",
                product(&agent),
                binary.display()
            ),
        );
    };
    let worktree =
        match free_new_worktree(daemon.config.git_bin.as_deref(), path, &agent, worktree).await {
            Ok(worktree) => worktree,
            Err(why) => return failed(StartFailure::LaunchFailed, why),
        };
    let worktree = worktree.as_ref();
    let (cwd, new_worktree) = match worktree {
        None => (path.to_string(), None),
        // Claude makes its own (`--worktree`), and its checkout runs none of the repository's hooks
        // (claude 2.1.332); ACP agents have no such flag, so ccd makes one for them as for Codex.
        Some(StartWorktree::New { name }) if !agent.is_acp() => match check_worktree_name(name) {
            Ok(()) => (path.to_string(), Some(name.as_str())),
            Err(why) => return failed(StartFailure::LaunchFailed, why),
        },
        Some(worktree) => match place(
            environment,
            daemon.config.git_bin.as_deref(),
            path,
            worktree,
            trust == Trust::Trusted,
        )
        .await
        {
            Ok(cwd) => (cwd, None),
            Err(why) => return failed(StartFailure::LaunchFailed, why),
        },
    };
    // A folder the person answered "not trusted" never runs trusted, whichever folder the
    // start named: the folder the run runs in, with its own kept `not_trusted` answer,
    // lowers the start's. It only ever lowers, and the stored start line records what was
    // sent, so a restart re-sends it without looking again.
    let trust = if trust == Trust::Trusted
        && declined(
            &daemon.db,
            &run_folder(path, &cwd, worktree, daemon.config.git_bin.as_deref()).await,
        )
        .await
    {
        Trust::NotTrusted
    } else {
        trust
    };
    if let AgentKind::Acp(provider) = agent {
        if let Err((reason, detail)) = crate::acp_probe::check_trust(provider.spec(), trust) {
            return failed(reason, detail);
        }
    }
    crate::claude_host::start(
        daemon,
        crate::claude_host::Run {
            agent,
            root,
            request_id,
            cwd: &cwd,
            prompt,
            model,
            worktree: new_worktree,
            trust,
            claude_path,
            host_bin: &host_bin,
            codeconnect: &codeconnect,
            environment,
            account,
            attachments,
            starts: daemon.sandbox.get().is_none()
                && started.as_ref().is_none_or(|started| started.starts),
            permission_mode: started.as_ref().and_then(|started| started.mode),
            effort: started.as_ref().and_then(|started| started.effort),
        },
    )
    .await
}

/// Whether the phone may name `path`, for a listing, a new folder, a start or a git
/// read alike. A remote run's empty folder is reserved for its host.
fn may_name(path: &str) -> Result<(), String> {
    if Path::new(path).starts_with(protocol::root_dir().join("remote")) {
        return Err("Open the sandbox instead.".into());
    }
    if Path::new(path).is_absolute() {
        Ok(())
    } else {
        Err(format!("\"{path}\" is not an absolute path"))
    }
}

/// The folders in `path`, by its real path, and that path: what `ls` would list
/// as folders, symlinks to folders included, in byte order. Names that are not
/// UTF-8 cannot be named on the wire and are left out.
fn list_folder(path: &str, show_hidden: bool) -> (String, FolderContents) {
    let unreadable =
        |path: &str, error: String| (path.to_string(), FolderContents::Unreadable { error });
    if let Err(why) = may_name(path) {
        return unreadable(path, why);
    }
    let real = match std::fs::canonicalize(path) {
        Ok(real) => real,
        Err(err) => return unreadable(path, refusal_words(&err, Path::new(path))),
    };
    let Some(real_path) = real.to_str().map(str::to_string) else {
        return unreadable(path, format!("{path} has no UTF-8 real path"));
    };
    let entries = match std::fs::read_dir(&real) {
        Ok(entries) => entries,
        Err(err) => return unreadable(&real_path, refusal_words(&err, &real)),
    };
    let mut folders: Vec<String> = entries
        .filter_map(Result::ok)
        .filter(|entry| match entry.file_type() {
            Ok(kind) if kind.is_symlink() => entry.path().is_dir(),
            Ok(kind) => kind.is_dir(),
            Err(_) => false,
        })
        .filter_map(|entry| entry.file_name().into_string().ok())
        .filter(|name| show_hidden || !name.starts_with('.'))
        .collect();
    folders.sort_unstable();
    let truncated = folders.len() > protocol::ws::MAX_FOLDER_NAMES;
    folders.truncate(protocol::ws::MAX_FOLDER_NAMES);
    (real_path, FolderContents::Listed { folders, truncated })
}

/// `mkdir parent/name`: one folder, one level, its mode the umask's.
fn create_folder(parent: &str, name: &str) -> CreateFolderResult {
    let failed = |detail| CreateFolderResult::Failed { detail };
    if let Err(why) = may_name(parent) {
        return failed(why);
    }
    if name.contains('/') {
        return failed(format!("\"{name}\" is not a single folder name"));
    }
    let folder = Path::new(parent).join(name);
    match std::fs::create_dir(&folder) {
        Ok(()) => CreateFolderResult::Created,
        Err(err) => failed(refusal_words(&err, &folder)),
    }
}

/// [`system_words`], and where a macOS privacy "no" for `path` can be changed
/// when it may be one.
fn refusal_words(err: &std::io::Error, path: &Path) -> String {
    let words = system_words(err);
    match crate::folder_access::hint(err, path, &protocol::home_dir()) {
        Some(hint) => format!("{words}. {hint}"),
        None => words,
    }
}

/// An error in the words `ls` and `mkdir` print for it (`Permission denied`),
/// without the ` (os error 13)` Rust adds.
pub(crate) fn system_words(err: &std::io::Error) -> String {
    let words = err.to_string();
    match err.raw_os_error() {
        Some(code) => words
            .strip_suffix(&format!(" (os error {code})"))
            .unwrap_or(&words)
            .to_string(),
        None => words,
    }
}

/// The folder for a start in `worktree`, making the worktree first when it is
/// new. Every check reads the repository afresh, and every refusal says why.
/// `hooks`: git runs the repository's own hooks as it checks the worktree out; off for a
/// folder answered not trusted, whose code nothing may run (screen 35).
async fn place(
    environment: &HashMap<OsString, OsString>,
    git_bin: Option<&str>,
    path: &str,
    worktree: &StartWorktree,
    hooks: bool,
) -> Result<String, String> {
    let entries = crate::git::worktrees(path, git_bin, GIT_READ_TIMEOUT)
        .await
        .ok_or_else(|| format!("{path} is not in a git repository"))?;
    let main = entries
        .first()
        .map(|entry| entry.path.clone())
        .ok_or_else(|| format!("git listed no worktrees for {path}"))?;
    let made = |cwd: PathBuf| cwd.display().to_string();
    match worktree {
        StartWorktree::Existing { path: wanted } => {
            match entries.iter().find(|entry| &entry.path == wanted) {
                Some(entry) if entry.prunable => {
                    Err(format!("the worktree {wanted} no longer exists"))
                }
                Some(_) => Ok(made(PathBuf::from(wanted))),
                None => Err(format!("{wanted} is not a worktree of this repository")),
            }
        }
        StartWorktree::Branch { branch } => {
            if let Some(entry) = entries
                .iter()
                .find(|entry| entry.branch.as_deref() == Some(branch.as_str()))
            {
                return Err(format!("{branch} is already checked out in {}", entry.path));
            }
            let branches = crate::git::local_branches(path, git_bin, GIT_READ_TIMEOUT).await;
            if !branches.is_some_and(|branches| branches.contains(branch)) {
                return Err(format!("{branch} is not a local branch of this repository"));
            }
            let folder = worktree_folder(&main, branch);
            add_worktree(
                environment,
                path,
                hooks,
                &[OsStr::new("--"), folder.as_os_str(), OsStr::new(branch)],
            )
            .await?;
            Ok(made(folder))
        }
        StartWorktree::New { name } => {
            check_worktree_name(name)?;
            // The branch is the name as typed. Claude's own `worktree-` prefix marks a
            // branch Claude deletes on a clean exit, commits and all, should a later
            // `claude --worktree <name>` reopen this one.
            let folder = worktree_folder(&main, name);
            add_worktree(
                environment,
                path,
                hooks,
                &[
                    OsStr::new("-b"),
                    OsStr::new(name),
                    OsStr::new("--"),
                    folder.as_os_str(),
                    OsStr::new("HEAD"),
                ],
            )
            .await?;
            Ok(made(folder))
        }
    }
}

/// A start's new worktree under a name nothing in its repository has (`free_worktree_name`), read afresh; any other
/// place as it is.
async fn free_new_worktree(
    git_bin: Option<&str>,
    path: &str,
    agent: &AgentKind,
    worktree: Option<&StartWorktree>,
) -> Result<Option<StartWorktree>, String> {
    let Some(StartWorktree::New { name }) = worktree else {
        return Ok(worktree.cloned());
    };
    check_worktree_name(name)?;
    let main = crate::git::worktrees(path, git_bin, GIT_READ_TIMEOUT)
        .await
        .and_then(|entries| entries.first().map(|main| main.path.clone()))
        .ok_or_else(|| format!("{path} is not in a git repository"))?;
    let branches = crate::git::local_branches(path, git_bin, GIT_READ_TIMEOUT)
        .await
        .ok_or_else(|| format!("git could not list the branches of {path}"))?;
    let name = free_worktree_name(name, agent, &branches, &main)?;
    Ok(Some(StartWorktree::New { name }))
}

/// A new worktree's name nothing in the repository has: `name`, else `name-2`, `name-3`, …. Taken: the branch the
/// agent would make (Claude Code's `worktree-<name>` with each `/` as `+`, the name itself for the others) is a
/// branch or clashes with
/// one's path (`fix` beside `fix/x`), or the worktree's folder is already there, which Claude Code would reopen. The
/// app avoids the names it was listed; only this computer sees every branch. A name under an existing branch
/// (`fix/x` under `fix`) no number frees: refused in git's words.
fn free_worktree_name(
    name: &str,
    agent: &AgentKind,
    branches: &[String],
    main: &str,
) -> Result<String, String> {
    // Claude Code writes each `/` of the name as `+`, in its branch as in its folder.
    let branch = |name: &str| match agent {
        AgentKind::Claude => format!("worktree-{}", name.replace('/', "+")),
        _ => name.to_string(),
    };
    if let Some(parent) = branches
        .iter()
        .find(|existing| branch(name).starts_with(&format!("{existing}/")))
    {
        return Err(format!(
            "a branch named {parent} already exists, so {} can't be made",
            branch(name)
        ));
    }
    let taken = |name: &str| {
        let wanted = branch(name);
        branches
            .iter()
            .any(|existing| *existing == wanted || existing.starts_with(&format!("{wanted}/")))
            || worktree_folder(main, name).exists()
    };
    let mut free = name.to_string();
    let mut number = 2;
    while taken(&free) {
        free = format!("{name}-{number}");
        number += 1;
    }
    check_worktree_name(&free)?;
    Ok(free)
}

/// Where a worktree named `name` goes: Claude Code's own layout, with each `/`
/// written `+` as Claude writes it.
pub(crate) fn worktree_folder(main: &str, name: &str) -> PathBuf {
    Path::new(main)
        .join(".claude")
        .join("worktrees")
        .join(name.replace('/', "+"))
}

/// Claude Code's rule for a `--worktree` name (2.1.317), held to for both agents.
fn check_worktree_name(name: &str) -> Result<(), String> {
    let refuse = |why: &str| Err(format!("\"{name}\" is not a valid worktree name: {why}"));
    if name.len() > MAX_WORKTREE_NAME_BYTES {
        return refuse("it is longer than 64 characters");
    }
    for segment in name.split('/') {
        if segment.is_empty() || segment == "." || segment == ".." {
            return refuse("each \"/\"-separated part must be non-empty and not \".\" or \"..\"");
        }
        if !segment
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b"._-".contains(&byte))
        {
            return refuse("use only letters, digits, dots, underscores and dashes");
        }
    }
    Ok(())
}

/// What a run starts with beyond the start itself: the mode and effort a run another session started
/// ([`crate::starts`]) was approved to start with, or the mode and effort a person chose on the start form. `starts` is
/// whether the run may start sessions itself: a run another session started may not.
pub(crate) struct Started<'a> {
    pub mode: Option<&'a str>,
    pub effort: Option<&'a str>,
    pub starts: bool,
}

impl<'a> Started<'a> {
    /// What a person's start form chose beyond the start: a mode and an effort, those it names. The run it starts
    /// may start sessions itself. `Err` is the person's refusal when the agent offers no such mode, or the mode
    /// works without asking and `confirmed` is not true: nothing is started.
    fn chosen(
        agent: &AgentKind,
        effort: Option<&'a str>,
        mode: Option<&'a str>,
        confirmed: bool,
    ) -> Result<Option<Self>, String> {
        let effort = effort.filter(|effort| !effort.trim().is_empty());
        let mode = mode.filter(|mode| !mode.trim().is_empty());
        if let Some(mode) = mode {
            match crate::claude_host::mode_confirm(agent, mode) {
                None => {
                    return Err(format!(
                        "{} doesn’t offer that permission mode; nothing was started.",
                        agent.display_name()
                    ))
                }
                Some(true) if !confirmed => {
                    let named = match agent {
                        AgentKind::Claude => crate::claude_host::claude_mode_label(mode),
                        _ => None,
                    }
                    .unwrap_or(mode);
                    return Err(format!(
                        "Starting in the {named} mode needs your confirmation in the app; nothing was started."
                    ));
                }
                Some(_) => {}
            }
        }
        Ok((mode.is_some() || effort.is_some()).then_some(Started {
            mode,
            effort,
            starts: true,
        }))
    }
}

impl Started<'_> {
    /// As Codex takes them: settings its thread is given before its first message.
    fn settings(self) -> Vec<crate::claude_host::Setting> {
        let mut settings = Vec::new();
        if let Some(mode) = self.mode {
            settings.push(crate::claude_host::Setting::Mode {
                mode: mode.to_string(),
                confirmed: true,
            });
        }
        if let Some(effort) = self.effort {
            settings.push(crate::claude_host::Setting::Model {
                model: None,
                effort: Some(effort.to_string()),
            });
        }
        settings
    }
}

/// Start the run another session started ([`crate::starts`]) on `agent` in its worktree `folder`, with its `brief`
/// as its first message: the start an app's Start makes, on that session's computer, with the approved settings and
/// the main session's folder answer.
#[allow(clippy::too_many_arguments)]
pub(crate) async fn start_started(
    daemon: &Arc<Daemon>,
    agent: AgentKind,
    request_id: &str,
    folder: &str,
    brief: &str,
    model: Option<&str>,
    trust: Option<Trust>,
    started: Started<'_>,
) -> StartSessionResult {
    if let Some(result) = existing_run(&daemon.db, request_id).await {
        return result;
    }
    let root = protocol::root_dir();
    let environment = phone_environment();
    let account =
        match crate::accounts::spread::choose(daemon, &root, &agent, model, &environment, None)
            .await
        {
            Ok(account) => account,
            Err(err) => {
                return failed(
                    StartFailure::LaunchFailed,
                    format!("could not read {}'s account: {err:#}", agent.as_str()),
                )
            }
        };
    let attachments = crate::uploads::Pending::default();
    match agent {
        AgentKind::Codex => {
            codex_start(
                daemon,
                crate::state::codex_launcher(),
                &root,
                request_id,
                folder,
                brief,
                None,
                model,
                &environment,
                account.as_ref(),
                trust,
                attachments,
                Some(started),
            )
            .await
        }
        AgentKind::Claude | AgentKind::Acp(_) => {
            hosted_start(
                agent,
                daemon,
                crate::state::codex_launcher(),
                &root,
                request_id,
                folder,
                brief,
                None,
                model,
                &environment,
                account.as_ref(),
                trust,
                attachments,
                Some(started),
            )
            .await
        }
        AgentKind::Unsupported(name) => failed(
            StartFailure::LaunchFailed,
            format!("{name} cannot be started"),
        ),
    }
}

/// A worktree for a run another session started: `branch`, new, at the commit `oid`, in the main checkout of the
/// repository `cwd` is in, as Start's New worktree makes one ([`worktree_folder`]). Its folder, or git's line.
pub(crate) async fn add_started_worktree(
    environment: &HashMap<OsString, OsString>,
    git_bin: Option<&str>,
    cwd: &str,
    branch: &str,
    oid: &str,
    hooks: bool,
) -> Result<String, String> {
    let entries = crate::git::worktrees(cwd, git_bin, GIT_READ_TIMEOUT)
        .await
        .ok_or_else(|| format!("{cwd} is not in a git repository"))?;
    let main = entries
        .first()
        .map(|entry| entry.path.clone())
        .ok_or_else(|| format!("git listed no worktrees for {cwd}"))?;
    let folder = worktree_folder(&main, branch);
    add_worktree(
        environment,
        cwd,
        hooks,
        &[
            OsStr::new("-b"),
            OsStr::new(branch),
            OsStr::new("--"),
            folder.as_os_str(),
            OsStr::new(oid),
        ],
    )
    .await?;
    Ok(folder.display().to_string())
}

/// `git worktree add <args>` in `path`, through the user's login shell as the
/// launcher runs: a checkout runs the repository's filters and hooks (Git LFS
/// among them), and they need the PATH a terminal has. When it refuses, the
/// reason is git's last `fatal:` or `error:` line, not the `hint:` lines git may
/// print after it; failing those, the last line.
async fn add_worktree(
    environment: &HashMap<OsString, OsString>,
    path: &str,
    hooks: bool,
    args: &[&OsStr],
) -> Result<(), String> {
    let mut argv: Vec<&OsStr> = vec![OsStr::new("git")];
    // Nothing of the repository's own runs for a folder answered not trusted: neither its hooks nor a
    // `core.fsmonitor` program its config names (as the status read in git.rs does). A filter driver its
    // config defines for a checked-out file still runs: git has no switch for every filter (an accepted miss).
    if !hooks {
        argv.extend([
            OsStr::new("-c"),
            OsStr::new("core.hooksPath=/dev/null"),
            OsStr::new("-c"),
            OsStr::new("core.fsmonitor=false"),
        ]);
    }
    argv.extend([
        OsStr::new("-C"),
        OsStr::new(path),
        OsStr::new("worktree"),
        OsStr::new("add"),
    ]);
    argv.extend_from_slice(args);
    let mut command = login_shell_command(environment, None, &argv);
    command
        .current_dir(path)
        .env("GIT_TERMINAL_PROMPT", "0")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    match tokio::time::timeout(START_TIMEOUT, crate::spawn::output(&mut command)).await {
        Ok(Ok(output)) if output.status.success() => Ok(()),
        Ok(Ok(output)) => Err(String::from_utf8_lossy(&output.stderr)
            .lines()
            .rev()
            .find(|line| line.starts_with("fatal:") || line.starts_with("error:"))
            .map(str::to_string)
            .or_else(|| last_line(&output.stderr))
            .unwrap_or_else(|| format!("git worktree add ended ({})", output.status))),
        Ok(Err(err)) => Err(format!("could not run the login shell: {err}")),
        Err(_) => Err(format!(
            "git worktree add did not finish within {} s",
            START_TIMEOUT.as_secs()
        )),
    }
}

/// The answer to `get_project_git`.
async fn project_git(daemon: &Arc<Daemon>, path: String) -> ServerMessage {
    if let Err(message) = may_name(&path) {
        return ServerMessage::Error {
            code: "bad_request".into(),
            message,
        };
    }
    let git_bin = daemon.config.git_bin.as_deref();
    let Some(entries) = crate::git::worktrees(&path, git_bin, GIT_READ_TIMEOUT).await else {
        return ServerMessage::ProjectGit { path, git: None };
    };
    let mut worktrees = Vec::with_capacity(entries.len());
    for (index, entry) in entries.iter().enumerate() {
        worktrees.push(Worktree {
            main: index == 0,
            branch: entry.branch.clone(),
            dirty: !entry.prunable
                && crate::git::dirty(&entry.path, git_bin, GIT_READ_TIMEOUT).await,
            missing: entry.prunable,
            path: entry.path.clone(),
        });
    }
    let mut branches: Vec<String> = crate::git::local_branches(&path, git_bin, GIT_READ_TIMEOUT)
        .await
        .unwrap_or_default()
        .into_iter()
        .filter(|branch| {
            !entries
                .iter()
                .any(|entry| entry.branch.as_deref() == Some(branch.as_str()))
        })
        .collect();
    let branches_truncated = branches.len() > protocol::ws::MAX_PROJECT_BRANCHES;
    branches.truncate(protocol::ws::MAX_PROJECT_BRANCHES);
    ServerMessage::ProjectGit {
        path,
        git: Some(ProjectGit {
            worktrees,
            branches,
            branches_truncated,
        }),
    }
}

/// The last line of `bytes` with anything on it: where a failing program says why,
/// without the `Error: ` the launcher prints before it. The user's shell startup
/// speaks first, so it is never the last line.
pub(crate) fn last_line(bytes: &[u8]) -> Option<String> {
    String::from_utf8_lossy(bytes)
        .lines()
        .rev()
        .map(str::trim)
        .find(|line| !line.is_empty())
        .map(|line| line.strip_prefix("Error: ").unwrap_or(line).to_string())
}

/// The answer to `list_projects`, sent to `replies`: the folders, and the agents as
/// the last check found them, or, the first time, as a check waited for finds them.
/// An answer from the last check then waits for a fresh one, kept for the next
/// list, and when it finds the agents changed, the same folders go out again with
/// them, so a sign-in, an install or an update shows without another list. Both
/// are sent from here, so the second always follows the first.
pub(crate) async fn list_projects(
    daemon: &Arc<Daemon>,
    replies: &tokio::sync::mpsc::UnboundedSender<ServerMessage>,
) {
    let rows = match daemon.db.projects().await {
        Ok(rows) => rows,
        Err(err) => {
            crate::log_error!("could not list projects: {err:#}");
            let _ = replies.send(ServerMessage::Error {
                code: "projects_unavailable".into(),
                message: format!("could not read the project list: {err}"),
            });
            return;
        }
    };
    let git_bin = daemon.config.git_bin.as_deref();
    let projects = async {
        // Every folder is looked at at once, so however many sit on a share that stopped answering, the list waits
        // [`BRANCH_TIMEOUT`] for them once, and lists them missing.
        let exists =
            futures_util::future::join_all(rows.iter().map(|row| folder_exists(&row.path))).await;
        // A few at a time: every git child holds pipes, and two hundred at once
        // would spend the daemon's descriptors.
        futures_util::stream::iter(rows.into_iter().zip(exists))
            .map(|(row, exists)| async move {
                let git_branch = if exists {
                    crate::git::branch(&row.path, git_bin, BRANCH_TIMEOUT).await
                } else {
                    None
                };
                Project {
                    name: crate::project_label::project_label(&row.path),
                    path: row.path,
                    last_used: row.last_used,
                    last_agent: row.last_agent,
                    git_branch,
                    exists,
                }
            })
            .buffered(BRANCH_READS_AT_ONCE)
            .collect::<Vec<_>>()
            .await
    };
    // Each agent's account, read once for this list: the last check answers only if it was made on these.
    let accounts = active_accounts(daemon);
    let settings: Vec<_> = all_agents()
        .iter()
        .map(|agent| {
            daemon
                .store
                .placement(agent)
                .ok()
                .flatten()
                .filter(|p| p.spread)
        })
        .collect();
    let known = if settings.iter().any(Option::is_some) {
        refresh_facts(daemon).await;
        None
    } else {
        daemon.agents.get(&selections(&accounts))
    };
    let agents = async {
        match &known {
            Some(known) => known.clone(),
            None => check_and_keep(daemon, &accounts, &settings, false).await,
        }
    };
    let (projects, agents) = tokio::join!(projects, agents);
    let _ = replies.send(ServerMessage::Projects {
        projects: projects.clone(),
        agents: agents.clone(),
    });
    // The connection is let write the answer before the check starts its shells, whose starts hold this worker.
    tokio::task::yield_now().await;
    let checked = check_and_keep(daemon, &accounts, &settings, true).await;
    if checked != agents {
        let _ = replies.send(ServerMessage::Projects {
            projects,
            agents: checked,
        });
    }
}

/// Whether `path` is a folder: false too when its filesystem has not answered within [`BRANCH_TIMEOUT`], as a share
/// that stopped answering does not, for as long as it is gone. The stat runs off the runtime, where it may stay stuck.
async fn folder_exists(path: &str) -> bool {
    let path = PathBuf::from(path);
    let looked = tokio::task::spawn_blocking(move || path.is_dir());
    matches!(
        tokio::time::timeout(BRANCH_TIMEOUT, looked).await,
        Ok(Ok(true))
    )
}

/// Whether `agent` can start here, and what it offers a start: Claude Code as
/// [`claude_probe`] finds it, Codex as [`codex_probe`] does, ACP providers as
/// [`crate::acp_probe::probe_availability`] does, `configured` being that agent's binary from
/// config.json.
#[cfg_attr(not(test), allow(dead_code))]
async fn agent_availability(
    agent: &AgentKind,
    known: &KnownAgents,
    environment: &HashMap<OsString, OsString>,
    account: Option<&crate::accounts::AccountEnv>,
    configured: Option<&str>,
) -> AgentAvailability {
    let login_path = login_shell_path(environment).await;
    agent_availability_in(
        agent,
        known,
        environment,
        account,
        configured,
        login_path.as_deref(),
        None,
        true,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
pub(crate) async fn agent_availability_in(
    agent: &AgentKind,
    known: &KnownAgents,
    environment: &HashMap<OsString, OsString>,
    account: Option<&crate::accounts::AccountEnv>,
    configured: Option<&str>,
    login_path: Option<&str>,
    launcher: Option<&Path>,
    discover: bool,
) -> AgentAvailability {
    let unavailable = |detail: String| AgentAvailability {
        agent: agent.clone(),
        available: false,
        detail: Some(detail),
        models: Vec::new(),
        signed_in: None,
        modes: Vec::new(),
    };
    if account.is_none() {
        let binary = match agent {
            AgentKind::Claude => claude_path_in(environment, configured, login_path),
            AgentKind::Codex => codex_path_in(environment, configured, login_path),
            AgentKind::Acp(provider) => crate::acp_probe::binary_path_in(
                provider.spec(),
                environment,
                configured,
                login_path,
                launcher,
            ),
            AgentKind::Unsupported(_) => None,
        };
        return AgentAvailability {
            agent: agent.clone(),
            available: binary.is_some(),
            signed_in: Some(false),
            modes: Vec::new(),
            detail: Some(if binary.is_some() {
                "Add an account to start a session.".into()
            } else {
                format!("{} is not installed.", agent.product_name())
            }),
            models: Vec::new(),
        };
    }
    match agent {
        AgentKind::Acp(provider) => {
            crate::acp_probe::probe_availability(
                *provider,
                known,
                environment,
                account,
                configured,
                login_path,
                launcher,
                discover,
            )
            .await
        }
        AgentKind::Claude => {
            match claude_probe_in(environment, account, configured, login_path, CLAUDE_FLOOR).await
            {
                Err((_, detail)) => unavailable(detail),
                Ok(ready) => startable(
                    agent,
                    ready.signed_in,
                    claude_models(known, environment, account, &ready).await,
                    &this_computer(),
                ),
            }
        }
        AgentKind::Codex => match codex_probe_in(environment, configured, login_path).await {
            Err((_, detail)) => unavailable(detail),
            Ok(ready) => {
                let offer = offer(
                    known,
                    environment,
                    account,
                    &ready.path,
                    agent,
                    &ready.version,
                )
                .await
                .unwrap_or_default();
                startable(agent, offer.signed_in, offer.models, &this_computer())
            }
        },
        AgentKind::Unsupported(name) => unavailable(format!("{name} is not supported")),
    }
}

/// The lowest Claude Code a start runs (decision 171).
const CLAUDE_FLOOR: (u32, u32, u32) = (2, 1, 268);
const CLAUDE_TOOLS_FLOOR: (u32, u32, u32) = (2, 1, 356);

/// The lowest Codex a start runs: the version every fact of CodeConnect's Codex
/// engine was measured on.
const CODEX_FLOOR: (u32, u32, u32) = (0, 167, 0);

/// The lowest version of `agent`, Claude Code or Codex, a start on this computer runs.
pub(crate) fn floor(agent: &AgentKind) -> (u64, u64, u64) {
    let (major, minor, patch) = match agent {
        AgentKind::Codex => CODEX_FLOOR,
        _ => CLAUDE_FLOOR,
    };
    (major.into(), minor.into(), patch.into())
}

/// The name the sentences give `agent`.
fn product(agent: &AgentKind) -> &str {
    agent.product_name()
}

/// The Claude Code a start runs, as [`claude_probe`] found it: where it is, the
/// version it reported, and whether `claude auth status` says it is signed in
/// (`None` when its answer was not one of the two it gives).
///
/// It holds nothing else of what `auth status` printed. That output carries the
/// account's email, organization and plan, so it is read once for `loggedIn` and
/// dropped: never parsed further, logged, stored or sent (P1 22).
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct ReadyClaude {
    /// The claude a start runs, which the host is handed as its Claude Code path.
    pub(crate) path: PathBuf,
    pub(crate) version: String,
    pub(crate) signed_in: Option<bool>,
}

/// The Codex a start runs, as [`codex_probe`] found it: where it is and the version
/// it reported. Its sign-in is [`offer`]'s: `login status`, or else its `account/read`.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct ReadyCodex {
    pub(crate) path: PathBuf,
    pub(crate) version: String,
}

/// Whether Claude Code can start here, and the claude a start runs. A refusal is
/// the start's own answer: it is missing, below [`CLAUDE_FLOOR`], did not say its
/// version, or is signed out.
pub(crate) async fn claude_preflight(
    environment: &HashMap<OsString, OsString>,
    account: Option<&crate::accounts::AccountEnv>,
    claude_bin: Option<&str>,
    remote: bool,
) -> Result<ReadyClaude, StartSessionResult> {
    let floor = if remote {
        CLAUDE_TOOLS_FLOOR
    } else {
        CLAUDE_FLOOR
    };
    let login_path = login_shell_path(environment).await;
    let ready = claude_probe_in(
        environment,
        account,
        claude_bin,
        login_path.as_deref(),
        floor,
    )
    .await
    .map_err(|(reason, detail)| failed(reason, detail))?;
    if ready.signed_in == Some(false) {
        return Err(failed(
            StartFailure::LaunchFailed,
            signed_out(&AgentKind::Claude, &this_computer()),
        ));
    }
    Ok(ready)
}

/// The computer the refusals name: its name as the system shows it, or "this
/// computer". Each sentence states the fact; what to do about it is the app's, save for an agent to update.
pub(crate) fn this_computer() -> String {
    crate::machine::computer_name().unwrap_or_else(|| "this computer".to_string())
}

/// The sentence a signed-out agent's start is refused with.
fn signed_out(agent: &AgentKind, computer: &str) -> String {
    format!("{} on {computer} isn’t signed in.", product(agent))
}

/// What the list says of an agent a start can run: its models and its sign-in, and,
/// signed out, the sentence its start is refused with.
pub(crate) fn startable(
    agent: &AgentKind,
    signed_in: Option<bool>,
    models: Vec<AgentModel>,
    computer: &str,
) -> AgentAvailability {
    AgentAvailability {
        agent: agent.clone(),
        available: true,
        detail: (signed_in == Some(false)).then(|| signed_out(agent, computer)),
        models,
        signed_in,
        modes: Vec::new(),
    }
}

/// Find the claude a start runs ([`claude_path`]) and ask it its version and its
/// sign-in, each from the user's login shell in `environment`. Each is run itself,
/// never through `codeconnect`. An error is the refusal's reason and its sentence.
pub(crate) async fn claude_probe(
    environment: &HashMap<OsString, OsString>,
    account: Option<&crate::accounts::AccountEnv>,
    claude_bin: Option<&str>,
) -> Result<ReadyClaude, (StartFailure, String)> {
    let login_path = login_shell_path(environment).await;
    claude_probe_in(
        environment,
        account,
        claude_bin,
        login_path.as_deref(),
        CLAUDE_FLOOR,
    )
    .await
}

async fn claude_probe_in(
    environment: &HashMap<OsString, OsString>,
    account: Option<&crate::accounts::AccountEnv>,
    claude_bin: Option<&str>,
    login_path: Option<&str>,
    floor: (u32, u32, u32),
) -> Result<ReadyClaude, (StartFailure, String)> {
    let path = claude_path_in(environment, claude_bin, login_path)
        .ok_or_else(|| missing(&AgentKind::Claude))?;
    let version = version_at_floor(environment, &AgentKind::Claude, &path, floor).await?;
    let signed_in = start_signed_in(environment, account, &path).await;
    Ok(ReadyClaude {
        path,
        version,
        signed_in,
    })
}

/// Find the codex a start runs ([`codex_path`]) and ask it its version, from the
/// user's login shell in `environment`, run itself, never through `codeconnect`. An
/// error is the refusal's reason and its sentence.
pub(crate) async fn codex_probe(
    environment: &HashMap<OsString, OsString>,
    codex_bin: Option<&str>,
) -> Result<ReadyCodex, (StartFailure, String)> {
    let login_path = login_shell_path(environment).await;
    codex_probe_in(environment, codex_bin, login_path.as_deref()).await
}

async fn codex_probe_in(
    environment: &HashMap<OsString, OsString>,
    codex_bin: Option<&str>,
    login_path: Option<&str>,
) -> Result<ReadyCodex, (StartFailure, String)> {
    let path = codex_path_in(environment, codex_bin, login_path)
        .ok_or_else(|| missing(&AgentKind::Codex))?;
    let version = version_at_floor(environment, &AgentKind::Codex, &path, CODEX_FLOOR).await?;
    Ok(ReadyCodex { path, version })
}

/// The refusal for an agent found nowhere.
pub(crate) fn missing(agent: &AgentKind) -> (StartFailure, String) {
    (
        StartFailure::AgentMissing,
        format!("{} isn’t installed on {}.", product(agent), this_computer()),
    )
}

/// The version the `agent` at `path` reports with `--version`, as written, refused
/// when it reports none (or does not exit 0) or one below `floor`.
async fn version_at_floor(
    environment: &HashMap<OsString, OsString>,
    agent: &AgentKind,
    path: &Path,
    floor: (u32, u32, u32),
) -> Result<String, (StartFailure, String)> {
    let unread = || {
        crate::log_warn!(
            "{} at {} did not report its version",
            product(agent),
            path.display()
        );
        (
            StartFailure::LaunchFailed,
            format!(
                "{} on {} didn’t report its version.",
                product(agent),
                this_computer()
            ),
        )
    };
    let said = probe_output(
        environment,
        None,
        &[path.as_os_str(), OsStr::new("--version")],
    )
    .await
    .filter(|output| output.status.success())
    .ok_or_else(unread)?;
    let (number, version) = last_line(&said.stdout)
        .as_deref()
        .and_then(version_in)
        .ok_or_else(unread)?;
    if number < floor {
        let (major, minor, patch) = floor;
        if agent.is_claude() && floor == CLAUDE_TOOLS_FLOOR {
            return Err((
                StartFailure::LaunchFailed,
                format!(
                    "Update Claude Code on {} to {major}.{minor}.{patch} or later.",
                    this_computer()
                ),
            ));
        }
        return Err((
            StartFailure::LaunchFailed,
            format!(
                "{} {version} on {} is too old. CodeConnect needs {major}.{minor}.{patch} or later. \
                 Update it, or try again in a few minutes if you just installed CodeConnect.",
                product(agent),
                this_computer()
            ),
        ));
    }
    Ok(version)
}

/// Where the claude a start runs is: the one [`installed_in`] takes, or CodeConnect's copy in its place
/// ([`crate::agent_copies::choose`]).
pub(crate) fn claude_path_in(
    environment: &HashMap<OsString, OsString>,
    claude_bin: Option<&str>,
    login_path: Option<&str>,
) -> Option<PathBuf> {
    let found = installed_in(&AgentKind::Claude, environment, claude_bin, login_path);
    crate::agent_copies::choose(
        &AgentKind::Claude,
        environment,
        claude_bin,
        login_path,
        found,
    )
}

/// Where this computer's own `agent` (Claude Code or Codex) is, from [`protocol::claude_bin`]'s or
/// [`protocol::codex_bin`]'s list with the login shell's `PATH`: config.json's `bin`, every one on that `PATH`, then
/// the well-known install locations; the first that is a program and not the launcher itself.
pub(crate) fn installed_in(
    agent: &AgentKind,
    environment: &HashMap<OsString, OsString>,
    bin: Option<&str>,
    login_path: Option<&str>,
) -> Option<PathBuf> {
    let home = home_in(environment);
    let candidates = match agent {
        AgentKind::Codex => protocol::codex_bin::candidates,
        _ => protocol::claude_bin::candidates,
    };
    let hits = path_hits(login_path, &home, agent.as_str());
    let launcher = crate::state::codex_launcher().ok();
    protocol::claude_bin::first_runnable(
        not_installed_in_tests(candidates(bin, &home, hits), bin),
        launcher.as_deref(),
    )
}

/// `candidates` as a run takes them; in a test, only the one it names (`configured`) and one in a temporary folder
/// (its rig: its own home, or a folder of its own it put on `PATH`): never the computer's install locations, a
/// person's own home, nor a system folder a login shell's `PATH` adds, so no test runs an agent installed there.
pub(crate) fn not_installed_in_tests(
    candidates: Vec<PathBuf>,
    configured: Option<&str>,
) -> Vec<PathBuf> {
    #[cfg(test)]
    let candidates = candidates
        .into_iter()
        .filter(|candidate| {
            configured.is_some_and(|configured| candidate == Path::new(configured))
                || under_temporary(candidate)
        })
        .collect();
    #[cfg(not(test))]
    let _ = configured;
    candidates
}

/// Whether `path` is inside a temporary folder: where a test's rig, its homes and its stand-ins live.
#[cfg(test)]
pub(crate) fn under_temporary(path: &Path) -> bool {
    [
        std::env::temp_dir(),
        PathBuf::from("/tmp"),
        PathBuf::from("/private/tmp"),
    ]
    .iter()
    .any(|folder| path.starts_with(folder))
}

/// Where the codex a start runs is: the one [`installed_in`] takes, or CodeConnect's copy in its place
/// ([`crate::agent_copies::choose`]).
pub(crate) async fn codex_path(
    environment: &HashMap<OsString, OsString>,
    codex_bin: Option<&str>,
) -> Option<PathBuf> {
    let login_path = login_shell_path(environment).await;
    codex_path_in(environment, codex_bin, login_path.as_deref())
}

pub(crate) fn codex_path_in(
    environment: &HashMap<OsString, OsString>,
    codex_bin: Option<&str>,
    login_path: Option<&str>,
) -> Option<PathBuf> {
    let found = installed_in(&AgentKind::Codex, environment, codex_bin, login_path);
    crate::agent_copies::choose(&AgentKind::Codex, environment, codex_bin, login_path, found)
}

/// The `gh` a run's Changes panel reads GitHub with: config `gh_bin`, else the first on the
/// login shell's `PATH`.
pub(crate) async fn gh_path(
    environment: &HashMap<OsString, OsString>,
    gh_bin: Option<&str>,
) -> Option<PathBuf> {
    let home = home_in(environment);
    let mut candidates: Vec<PathBuf> = gh_bin.map(PathBuf::from).into_iter().collect();
    candidates.extend(login_path_hits(environment, &home, "gh").await);
    protocol::claude_bin::first_runnable(not_installed_in_tests(candidates, gh_bin), None)
}

/// The homes whose login shell turns Claude Code's updates off, as [`login_shell_path`] last read each.
static SHELLS_WITHOUT_UPDATES: Mutex<Vec<PathBuf>> = Mutex::new(Vec::new());

/// The `PATH` the user's login shell in `environment` sets up, read once so a probe wave can
/// search every agent's binaries in-process without spawning one login shell per provider. The same
/// run reads whether that shell turns updates off ([`shell_turns_updates_off`]).
pub(crate) async fn login_shell_path(environment: &HashMap<OsString, OsString>) -> Option<String> {
    let output = probe_output(
        environment,
        None,
        &[
            OsStr::new("/bin/sh"),
            OsStr::new("-c"),
            OsStr::new(
                "printf '%s\\n' \"updates-off:$DISABLE_UPDATES$DISABLE_AUTOUPDATER\" \"$PATH\"",
            ),
        ],
    )
    .await
    .filter(|output| output.status.success())?;
    let off = String::from_utf8_lossy(&output.stdout).lines().any(|line| {
        line.strip_prefix("updates-off:")
            .is_some_and(|value| !value.is_empty())
    });
    let home = home_in(environment);
    let mut homes = SHELLS_WITHOUT_UPDATES.lock().unwrap();
    homes.retain(|read| *read != home);
    homes.extend(off.then_some(home));
    drop(homes);
    last_line(&output.stdout)
}

/// Whether the login shell of `environment` turns Claude Code's updates off.
pub(crate) fn shell_turns_updates_off(environment: &HashMap<OsString, OsString>) -> bool {
    let homes = SHELLS_WITHOUT_UPDATES.lock().unwrap();
    homes.contains(&home_in(environment))
}

/// Every `name` on a previously resolved login-shell `PATH`, in its order.
pub(crate) fn path_hits(login_path: Option<&str>, home: &Path, name: &str) -> Vec<PathBuf> {
    login_path
        .map(|path| protocol::claude_bin::hits_on(OsStr::new(path), Some(home), name))
        .unwrap_or_default()
}

/// Every `name` on the `PATH` the user's login shell in `environment` sets up, in
/// its order.
async fn login_path_hits(
    environment: &HashMap<OsString, OsString>,
    home: &Path,
    name: &str,
) -> Vec<PathBuf> {
    let login_path = login_shell_path(environment).await;
    path_hits(login_path.as_deref(), home, name)
}

/// The start sign-in checks running now, one per claude, environment and account. `auth status` starts the whole
/// claude program, so starts asked at once share one check rather than each running its own.
type SignInCheck = Arc<tokio::sync::OnceCell<Option<bool>>>;
type SignInKey = (
    PathBuf,
    HashMap<OsString, OsString>,
    Option<crate::accounts::AccountEnv>,
);
static START_SIGN_IN_CHECKS: Mutex<Vec<(SignInKey, SignInCheck)>> = Mutex::new(Vec::new());

/// [`claude_signed_in`] for a start: a start asked while another start's check of the same claude, environment and
/// account is running takes that check's answer; one asked after it has ended runs its own, so nothing is kept over
/// time. Only starts share: an account's own checks (its refresh, its removal's check after logout) each run their own.
pub(crate) async fn start_signed_in(
    environment: &HashMap<OsString, OsString>,
    account: Option<&crate::accounts::AccountEnv>,
    path: &Path,
) -> Option<bool> {
    let key = (path.to_path_buf(), environment.clone(), account.cloned());
    let check = {
        let mut checks = START_SIGN_IN_CHECKS.lock().unwrap();
        match checks.iter().find(|(running, _)| *running == key) {
            Some((_, check)) => Arc::clone(check),
            None => {
                let check = SignInCheck::default();
                checks.push((key, Arc::clone(&check)));
                check
            }
        }
    };
    *check
        .get_or_init(|| async {
            let said = claude_signed_in(environment, account, path).await;
            START_SIGN_IN_CHECKS
                .lock()
                .unwrap()
                .retain(|(_, running)| !Arc::ptr_eq(running, &check));
            said
        })
        .await
}

/// Whether `claude auth status` says the claude at `path` is signed in: exit 0 with
/// `loggedIn` true, signed out exit 1 with it false, and anything else unknown.
/// Its output is read for that one field only, and dropped here.
pub(crate) async fn claude_signed_in(
    environment: &HashMap<OsString, OsString>,
    account: Option<&crate::accounts::AccountEnv>,
    path: &Path,
) -> Option<bool> {
    let output = probe_output(
        environment,
        account,
        &[path.as_os_str(), OsStr::new("auth"), OsStr::new("status")],
    )
    .await?;
    auth_reading(output.status.code(), &output.stdout)
}

/// What `auth status` exiting `code` with `stdout` says of the sign-in.
fn auth_reading(code: Option<i32>, stdout: &[u8]) -> Option<bool> {
    match (code, logged_in(stdout)) {
        (Some(0), Some(true)) => Some(true),
        (Some(1), Some(false)) => Some(false),
        _ => None,
    }
}

/// The `loggedIn` of the object `auth status` prints ([`auth_status_object`]). Nothing else of it is kept.
fn logged_in(stdout: &[u8]) -> Option<bool> {
    auth_status_object(stdout)?.get("loggedIn")?.as_bool()
}

/// The JSON object `auth status` prints (over several lines) after whatever the user's shell printed as it
/// started: the last line that opens an object at its first column, read to the end.
pub(crate) fn auth_status_object(stdout: &[u8]) -> Option<serde_json::Value> {
    let text = String::from_utf8_lossy(stdout);
    let starts = text
        .match_indices('{')
        .map(|(at, _)| at)
        .filter(|&at| at == 0 || text.as_bytes()[at - 1] == b'\n');
    starts
        .rev()
        .find_map(|at| serde_json::from_str::<serde_json::Value>(&text[at..]).ok())
}

/// The first `X.Y.Z` in what `--version` printed, as numbers and as written.
pub(crate) fn version_in(line: &str) -> Option<((u32, u32, u32), String)> {
    line.split_whitespace().find_map(|word| {
        let mut parts = word.split('.').map(|part| part.parse::<u32>().ok());
        match (parts.next()??, parts.next()??, parts.next()??, parts.next()) {
            (major, minor, patch, None) => Some(((major, minor, patch), word.to_string())),
            _ => None,
        }
    })
}

/// One probe command from the user's login shell, in their home folder, with its
/// stdout; `None` when it could not run or did not end within [`PROBE_TIMEOUT`].
async fn probe_output(
    environment: &HashMap<OsString, OsString>,
    account: Option<&crate::accounts::AccountEnv>,
    args: &[&OsStr],
) -> Option<std::process::Output> {
    let mut command = account_command(environment, account, args).await;
    command
        .current_dir(home_in(environment))
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    agent_output(command, PROBE_TIMEOUT).await
}

/// The home folder `environment` names, else this daemon's.
pub(crate) fn home_in(environment: &HashMap<OsString, OsString>) -> PathBuf {
    environment
        .get(OsStr::new("HOME"))
        .map(PathBuf::from)
        .unwrap_or_else(protocol::home_dir)
}

/// The models Claude Code at `ready` offers a start. Asking starts it, and Claude
/// Code refreshes its caches in `~/.claude.json` as it starts, so a signed-in
/// claude's answer is kept for its version, and asked again once it is updated, the
/// daemon restarts, or [`LISTED_FOR`] has passed; asked in vain, the last answer is
/// listed. A claude that `auth status` says is signed out is not asked,
/// since its start is refused. One whose sign-in is not known is asked at every
/// list, since its start goes on.
async fn claude_models(
    known: &KnownAgents,
    environment: &HashMap<OsString, OsString>,
    account: Option<&crate::accounts::AccountEnv>,
    ready: &ReadyClaude,
) -> Vec<AgentModel> {
    if ready.signed_in == Some(false) {
        return Vec::new();
    }
    if ready.signed_in == Some(true) {
        if let Some(kept) = known.current(&AgentKind::Claude, account, &ready.version) {
            if kept.signed_in == Some(true) {
                return kept.models;
            }
        }
    }
    let Some(mut asked) = ask(
        environment,
        account,
        &[ready.path.as_os_str()],
        &AgentKind::Claude,
        false,
    )
    .await
    else {
        return known
            .last(&AgentKind::Claude, account)
            .map(|kept| kept.models)
            .unwrap_or_default();
    };
    asked.signed_in = ready.signed_in;
    known.keep(&AgentKind::Claude, account, &ready.version, asked.clone());
    asked.models
}

/// The version a start of `agent` (Claude Code or Codex) on `account` runs now, and the models it offers there, asked
/// as a list asks them. `None` when it cannot start or did not say them.
pub(crate) async fn next_start(
    known: &KnownAgents,
    environment: &HashMap<OsString, OsString>,
    account: Option<&crate::accounts::AccountEnv>,
    agent: &AgentKind,
    configured: Option<&str>,
) -> Option<crate::upgrade::Next> {
    let version = if *agent == AgentKind::Codex {
        let ready = codex_probe(environment, configured).await.ok()?;
        offer(
            known,
            environment,
            account,
            &ready.path,
            agent,
            &ready.version,
        )
        .await?;
        ready.version
    } else {
        let ready = claude_probe(environment, account, configured).await.ok()?;
        claude_models(known, environment, account, &ready).await;
        ready.version
    };
    let models = known.offered(agent, account, &version)?.menu;
    (!models.is_empty()).then_some(crate::upgrade::Next { version, models })
}

/// What an agent offers a start: the models it lists, and whether it is signed in.
#[derive(Debug, Clone, Default, PartialEq)]
pub(crate) struct Offer {
    pub(crate) upstream: Option<String>,
    pub(crate) resolved: HashMap<String, String>,
    pub(crate) default_model: Option<String>,
    pub(crate) models: Vec<AgentModel>,
    pub(crate) signed_in: Option<bool>,
    /// Antigravity's plan, as agy names it (`_meta.antigravity.tier.name`); none for any other agent, and when agy
    /// names none.
    pub(crate) tier: Option<String>,
    /// The agent's own entries for those models, their efforts among them: Codex's as `model/list` gives them, what a
    /// Codex run started on this answer keeps for its settings menu ([`crate::codex_host::Run::models`]), and Claude
    /// Code's as its `initialize` answer does.
    pub(crate) menu: Vec<serde_json::Value>,
}

/// What the codex at `codex`, at `version`, offers a start.
///
/// Unless a signed-in answer is kept for this version, `login status`, which starts
/// nothing and contacts nothing, is read first. Signed
/// in, Codex is asked for its models alone: a signed-in app-server answers
/// `model/list` at once and `account/read` not at all (0.167.0, measured). Otherwise
/// it is asked for its account too, which says whether it is signed out or needs no
/// OpenAI sign-in (a model provider of the user's own).
///
/// Asking starts it, and it reaches chatgpt.com, and signed out github.com too (its
/// plugin sync, which leaves a 4 KB `~/.codex/.tmp/git-*` folder Codex never
/// removes). So an answer that says it is signed in is kept for that version: it is
/// asked again once Codex is updated, the daemon restarts, or [`LISTED_FOR`] has
/// passed; asked in vain, the last answer stands. A signed-out answer is
/// asked again only once `login status` says it is signed in. That status does not
/// count a model provider of the user's own, so one set up while the daemon runs is
/// offered once Codex is updated or the daemon restarts.
async fn offer(
    known: &KnownAgents,
    environment: &HashMap<OsString, OsString>,
    account: Option<&crate::accounts::AccountEnv>,
    codex: &Path,
    agent: &AgentKind,
    version: &str,
) -> Option<Offer> {
    let kept = known.current(agent, account, version);
    if let Some(kept) = &kept {
        if kept.signed_in == Some(true) {
            return Some(kept.clone());
        }
    }
    let signed_in = codex_signed_in(environment, account, codex).await;
    if let (Some(kept), false) = (&kept, signed_in) {
        return Some(kept.clone());
    }
    let Some(mut asked) = ask(
        environment,
        account,
        &[codex.as_os_str()],
        agent,
        !signed_in,
    )
    .await
    else {
        return known.last(agent, account);
    };
    if signed_in {
        asked.signed_in = Some(true);
    }
    known.keep(agent, account, version, asked.clone());
    Some(asked)
}

/// What asks Claude Code what it offers: one `initialize`, which it answers
/// without starting a conversation.
const CLAUDE_ASK: &str = concat!(
    r#"{"type":"control_request","request_id":"models","request":{"subtype":"initialize"}}"#,
    "\n"
);

/// What asks Codex's app-server for its models: its handshake, then `model/list`.
const CODEX_ASK: &str = concat!(
    r#"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"codeconnect-ccd","title":"CodeConnect daemon","version":""#,
    env!("CARGO_PKG_VERSION"),
    r#""}}}"#,
    "\n",
    r#"{"method":"initialized"}"#,
    "\n",
    r#"{"id":2,"method":"model/list","params":{}}"#,
    "\n"
);

/// What asks it for its account as well, when `login status` has not said it is signed
/// in, which it answers in any order with its models.
const CODEX_ACCOUNT_ASK: &str = concat!(r#"{"id":3,"method":"account/read","params":{}}"#, "\n");

/// Ask `agent` itself what it offers, `program` run from the user's login shell
/// with no terminal (the claude [`claude_probe`] found, or the codex [`codex_probe`] found):
/// Claude Code in print mode with no session file, no MCP server and no hook, or
/// Codex's app-server, asked for its account too when `with_account`. From the home
/// folder, so no project's settings run. Once it has answered, its stdin is closed:
/// Claude Code then ends, and is let end, since it writes its own files as it does;
/// Codex's app-server is ended, since a signed-in one keeps running. None when it
/// could not be asked, or did not answer within [`PROBE_TIMEOUT`].
async fn ask(
    environment: &HashMap<OsString, OsString>,
    account: Option<&crate::accounts::AccountEnv>,
    program: &[&OsStr],
    agent: &AgentKind,
    with_account: bool,
) -> Option<Offer> {
    let codex_ask = if with_account {
        format!("{CODEX_ASK}{CODEX_ACCOUNT_ASK}")
    } else {
        CODEX_ASK.to_string()
    };
    let (flags, asking): (&[&str], &str) = match agent {
        AgentKind::Claude => (
            &[
                "-p",
                "--input-format",
                "stream-json",
                "--output-format",
                "stream-json",
                "--verbose",
                "--no-session-persistence",
                "--strict-mcp-config",
                "--settings",
                r#"{"disableAllHooks":true}"#,
            ],
            CLAUDE_ASK,
        ),
        _ => (&["app-server"], codex_ask.as_str()),
    };
    let mut args = program.to_vec();
    args.extend(flags.iter().map(OsStr::new));
    if *agent == AgentKind::Codex {
        args.extend(crate::accounts::codex_store(account));
    }
    let mut command = account_command(environment, account, &args).await;
    command
        .current_dir(home_in(environment))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    let mut child = crate::spawn::spawn(&mut command).ok()?;
    let asked = async {
        let mut stdin = child.stdin.take()?;
        stdin.write_all(asking.as_bytes()).await.ok()?;
        let mut lines = BufReader::new(child.stdout.take()?).lines();
        let mut said = Vec::new();
        while !answered(agent, with_account, &said) {
            let line = lines.next_line().await.ok()??;
            // What the user's shell prints as it starts is not the agent's.
            if let Ok(value) = serde_json::from_str::<serde_json::Value>(&line) {
                said.push(value);
            }
        }
        drop(stdin);
        if *agent == AgentKind::Claude {
            child.wait().await.ok()?;
        }
        offer_from(agent, &said)
    };
    let offer = tokio::time::timeout(PROBE_TIMEOUT, asked)
        .await
        .ok()
        .flatten();
    // A signed-in app-server keeps running, and one that did not answer is ended too, with what it started.
    if *agent != AgentKind::Claude || offer.is_none() {
        end_agent(&mut child).await;
    }
    offer
}

/// What an Antigravity account reports, from what agy offers a start: signed in, its plan is agy's tier's name
/// exactly as agy gives it (none when agy names none); signed out or not known, nothing.
pub(crate) fn agy_account_facts(offer: &Offer) -> Option<protocol::ws::AccountFacts> {
    (offer.signed_in == Some(true)).then(|| protocol::ws::AccountFacts {
        provider_id: None,
        email: None,
        plan: offer.tier.clone(),
        windows: Vec::new(),
        limits_available: None,
        read_at: protocol::time::now_rfc3339(),
    })
}

/// How long agy's `/usage` may take to answer.
const AGY_USAGE_WAIT: std::time::Duration = std::time::Duration::from_secs(30);

/// Antigravity's plan limits as agy's own `/usage` prints them (`agy -p "/usage"`, its read-only print mode: no model
/// turn), run as a start's agy is, on agy's own sign-in, or with `home` (an account's
/// [`crate::accounts::agy_print_home`]) as agy's HOME alone, the login shell keeping the person's; none when it does
/// not answer in time (its process group then ended, as any agent's read is) or prints none.
pub(crate) async fn agy_usage(
    environment: &HashMap<OsString, OsString>,
    agy: &Path,
    home: &Path,
    account: &crate::accounts::AccountEnv,
) -> Vec<protocol::ws::UsageWindow> {
    let mut variable = OsString::from("HOME=");
    variable.push(home);
    let args = [
        OsStr::new("/usr/bin/env"),
        variable.as_os_str(),
        agy.as_os_str(),
        OsStr::new("-p"),
        OsStr::new("/usage"),
    ];
    let mut command = agent_command(environment, Some(account), &args);
    command
        .current_dir(home_in(environment))
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    let output = usage_output(command, AGY_USAGE_WAIT)
        .await
        .inspect_err(|reason| {
            crate::accounts::log_usage_failure("antigravity", account.id(), reason)
        });
    let Ok(output) = output else {
        return Vec::new();
    };
    let windows = agy_usage_windows(&String::from_utf8_lossy(&output.stdout));
    crate::accounts::check_usage_reply(
        "antigravity",
        account.id(),
        output.status,
        windows.is_empty().then_some("missing-window"),
    );
    windows
}

/// `/usage`'s records, one window a line, tab-separated as agy 1.5.15 prints them: its group of models, its window
/// ("Five Hour Limit Remaining", "Weekly Limit Remaining"), the share left ("100%"), the reset (RFC 3339). Only the
/// Gemini models' week is kept, as one plain window (the owner's ruling, 2026-11-26: Antigravity reads as Claude Code
/// and Codex do, one "Week used"); every other line is left out. agy names a window not opened yet as resetting at
/// 1970-01-01: 0.
pub(crate) fn agy_usage_windows(text: &str) -> Vec<protocol::ws::UsageWindow> {
    text.lines()
        .filter_map(|line| {
            let fields: Vec<&str> = line.split('\t').map(str::trim).collect();
            let ["Gemini Models", "Weekly Limit Remaining", left, reset] = fields[..] else {
                return None;
            };
            let left: u32 = left.strip_suffix('%')?.parse().ok()?;
            Some(protocol::ws::UsageWindow {
                used_percent: 100 - left.min(100),
                window_minutes: 10_080,
                resets_at: protocol::time::unix_ms_from_rfc3339(reset)? / 1000,
            })
        })
        .collect()
}

/// One ACP agent ccd talks to itself (the start box's ask, a sign-in, a sign-out), started as an agent is
/// ([`agent_command`], the user's environment, in the home folder, its own process group), its stderr dropped. Its
/// calls are numbered from 1; a call's answer is the agent's reply to it, its notifications and anything else skipped.
pub(crate) struct AcpChild {
    child: tokio::process::Child,
    stdin: tokio::process::ChildStdin,
    lines: tokio::io::Lines<BufReader<tokio::process::ChildStdout>>,
    next: u64,
}

impl AcpChild {
    /// `command`, started with its pipes.
    pub(crate) fn start(
        mut command: tokio::process::Command,
        environment: &HashMap<OsString, OsString>,
    ) -> Option<AcpChild> {
        command
            .current_dir(home_in(environment))
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        let mut child = crate::spawn::spawn(&mut command).ok()?;
        let stdin = child.stdin.take()?;
        let lines = BufReader::new(child.stdout.take()?).lines();
        Some(AcpChild {
            child,
            stdin,
            lines,
            next: 1,
        })
    }

    /// `agy acp` on an account of CodeConnect's, with that account's folder as agy's home (`--gemini-dir`).
    pub(crate) fn agy(
        environment: &HashMap<OsString, OsString>,
        agy: &Path,
        home: &crate::accounts::AccountEnv,
    ) -> Option<AcpChild> {
        let args = [
            agy.as_os_str(),
            OsStr::new("acp"),
            OsStr::new("--gemini-dir"),
            home.folder().as_os_str(),
        ];
        AcpChild::start(agent_command(environment, Some(home), &args), environment)
    }

    /// The agent's reply to `method` with `params` (its `result` or its `error`); none when it ended first.
    pub(crate) async fn call(
        &mut self,
        method: &str,
        params: serde_json::Value,
    ) -> Option<serde_json::Value> {
        let id = self.next;
        self.next += 1;
        let line =
            serde_json::json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params});
        self.stdin
            .write_all(format!("{line}\n").as_bytes())
            .await
            .ok()?;
        loop {
            let line = self.lines.next_line().await.ok()??;
            if let Ok(value) = serde_json::from_str::<serde_json::Value>(&line) {
                if value["id"] == id && value.get("method").is_none() {
                    return Some(value);
                }
            }
        }
    }

    /// agy ended, with what it started ([`end_agent`]).
    pub(crate) async fn end(mut self) {
        end_agent(&mut self.child).await;
    }
}

/// What the agy at `agy` offers a start on `account` (its folder is agy's home): the model
/// families its settings name, and whether it is signed in. agy has
/// no list of its own over ACP, so it is asked by opening one session with no prompt (`session/new`, which a signed-out
/// agy refuses with "Authentication required") and closing it at once (`session/close`): agy 1.5.15 lists such a
/// session in no history (measured, `session/list` before and after). Its files in the account's folder, a conversation
/// file and a brain folder named for the session (agy 1.5.26, measured 2026-12-08), are removed once agy has ended.
/// Asking starts agy and reaches Google, so a
/// signed-in answer is kept for that binary and that account (its size and time: agy names no version); a signed-out one is asked
/// again at each list, as nothing cheaper says when it is signed in. None when agy answered neither way in time.
pub(crate) async fn agy_offer(
    known: &KnownAgents,
    environment: &HashMap<OsString, OsString>,
    agy: &Path,
    account: Option<&crate::accounts::AccountEnv>,
) -> Option<Offer> {
    let version = std::fs::metadata(agy)
        .map(|meta| format!("{} {:?}", meta.len(), meta.modified().ok()))
        .unwrap_or_default();
    if let Some(kept) = known.offered(&AgentKind::ANTIGRAVITY, account, &version) {
        return Some(kept);
    }
    let home = home_in(environment);
    let on = account?;
    let mut asking = AcpChild::agy(environment, agy, on)?;
    let mut asked_in = None;
    let asked = async {
        asking
            .call(
                "initialize",
                serde_json::json!({"protocolVersion": 1, "clientCapabilities": {}}),
            )
            .await?;
        let opened = asking
            .call(
                "session/new",
                serde_json::json!({"cwd": home, "mcpServers": []}),
            )
            .await?;
        if opened["error"]["message"] == "Authentication required" {
            return Some(Offer {
                signed_in: Some(false),
                ..Offer::default()
            });
        }
        let session = opened["result"]["sessionId"].as_str()?;
        asked_in = Some(session.to_owned());
        asking
            .call("session/close", serde_json::json!({"sessionId": session}))
            .await?;
        let models = opened["result"]["configOptions"]
            .as_array()?
            .iter()
            .find(|option| option["category"] == "model")?["options"]
            .as_array()?
            .iter()
            .filter_map(|entry| {
                Some(AgentModel {
                    value: entry["value"].as_str()?.to_string(),
                    label: entry["name"].as_str()?.to_string(),
                    detail: None,
                    efforts: Vec::new(),
                    default_effort: None,
                })
            })
            .collect();
        Some(Offer {
            upstream: None,
            resolved: HashMap::new(),
            default_model: opened["result"]["configOptions"]
                .as_array()?
                .iter()
                .find(|o| o["category"] == "model")
                .and_then(|o| o["currentValue"].as_str())
                .map(str::to_owned),
            models,
            signed_in: Some(true),
            menu: Vec::new(),
            tier: opened["result"]["_meta"]["antigravity"]["tier"]["name"]
                .as_str()
                .map(str::to_string),
        })
    };
    let offer = tokio::time::timeout(PROBE_TIMEOUT, asked)
        .await
        .ok()
        .flatten();
    asking.end().await;
    if let Some(id) = asked_in {
        if let Err(err) = crate::accounts::remove_agy_session(on.folder(), &id) {
            crate::log_error!(
                "could not remove agy's session {id} from the account's folder: {err}"
            );
        }
    }
    if offer
        .as_ref()
        .is_some_and(|offer| offer.signed_in == Some(true))
    {
        known.keep(&AgentKind::ANTIGRAVITY, account, &version, offer.clone()?);
    }
    offer
}

/// Whether `said` holds every answer `agent` gives to the ask: for Codex, its
/// models, and its account when `account` asked for it.
fn answered(agent: &AgentKind, account: bool, said: &[serde_json::Value]) -> bool {
    let has = |id: u64| said.iter().any(|line| line["id"] == id);
    match agent {
        AgentKind::Claude => said.iter().any(|line| line["type"] == "control_response"),
        _ => has(2) && (!account || has(3)),
    }
}

/// What `agent`'s answers say it offers: the models it lists, in its order and
/// words, Claude Code's own `default` among them, and without those Codex hides;
/// and, for Codex, whether it is signed in (Claude Code's sign-in is `auth
/// status`'s, [`claude_signed_in`], and its answer's `account` is not read). None
/// when they list no models.
fn offer_from(agent: &AgentKind, said: &[serde_json::Value]) -> Option<Offer> {
    let model = |entry: &serde_json::Value, value: &str| {
        Some(AgentModel {
            value: entry[value].as_str()?.to_string(),
            label: entry["displayName"].as_str()?.to_string(),
            detail: entry["description"].as_str().map(str::to_string),
            efforts: entry["supportedEffortLevels"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(serde_json::Value::as_str)
                .chain(
                    entry["supportedReasoningEfforts"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter_map(|effort| effort["reasoningEffort"].as_str()),
                )
                .map(str::to_string)
                .collect(),
            default_effort: entry["defaultReasoningEffort"].as_str().map(str::to_string),
        })
    };
    match agent {
        AgentKind::Claude => {
            let reply = said
                .iter()
                .find(|line| line["type"] == "control_response")?;
            let answer = &reply["response"]["response"];
            Some(Offer {
                upstream: answer["account"]["apiProvider"].as_str().map(str::to_owned),
                resolved: answer["models"]
                    .as_array()?
                    .iter()
                    .filter_map(|entry| {
                        Some((
                            entry["value"].as_str()?.to_owned(),
                            entry["resolvedModel"].as_str()?.to_owned(),
                        ))
                    })
                    .collect(),
                default_model: answer["models"]
                    .as_array()?
                    .iter()
                    .find(|m| m["value"] == "default")
                    .and_then(|m| {
                        m["resolvedModel"]
                            .as_str()
                            .or_else(|| m["description"].as_str())
                    })
                    .map(str::to_owned),
                models: answer["models"]
                    .as_array()?
                    .iter()
                    .filter_map(|entry| model(entry, "value"))
                    .collect(),
                signed_in: None,
                menu: answer["models"].as_array()?.clone(),
                tier: None,
            })
        }
        _ => {
            let result = |id: u64| {
                said.iter()
                    .find(|line| line["id"] == id)
                    .map(|line| &line["result"])
            };
            let listed: Vec<&serde_json::Value> = result(2)?["data"]
                .as_array()?
                .iter()
                .filter(|entry| entry["hidden"] != true)
                .collect();
            Some(Offer {
                upstream: None,
                resolved: HashMap::new(),
                default_model: listed
                    .iter()
                    .find(|m| m["isDefault"] == true)
                    .and_then(|m| m["model"].as_str())
                    .map(str::to_owned),
                models: listed
                    .iter()
                    .filter_map(|entry| model(entry, "model"))
                    .collect(),
                signed_in: result(3)
                    .filter(|account| account.is_object())
                    .map(|account| {
                        !account["account"].is_null() || account["requiresOpenaiAuth"] == false
                    }),
                menu: listed.into_iter().cloned().collect(),
                tier: None,
            })
        }
    }
}

/// Whether `login status` says the codex at `codex` is signed in. It reads the stored
/// sign-in and starts nothing, so, unlike an ask, it leaves nothing behind.
pub(crate) async fn codex_signed_in(
    environment: &HashMap<OsString, OsString>,
    account: Option<&crate::accounts::AccountEnv>,
    codex: &Path,
) -> bool {
    let mut command = agent_command(
        environment,
        account,
        &[codex.as_os_str(), OsStr::new("login"), OsStr::new("status")],
    );
    command
        .current_dir(protocol::home_dir())
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    agent_output(command, PROBE_TIMEOUT)
        .await
        .is_some_and(|output| output.status.success())
}

/// `args` run through the user's login shell, as one argv each, never one string,
/// from `environment` ([`phone_environment`] for everything the daemon runs).
///
/// zsh and bash run interactive and login (`-lic`), which is what reads the files
/// a new terminal reads. Any other shell, or none in `$SHELL`, runs `/bin/sh -lc`:
/// a written miss, so a fish user gets the system shell's environment.
///
/// What those files print with no newline at its end, as a terminal's shell
/// integration prints its escape codes, is ended with one before `args` run, so
/// the first line `args` print is theirs alone.
pub(crate) fn login_shell_command(
    environment: &HashMap<OsString, OsString>,
    account: Option<&crate::accounts::AccountEnv>,
    args: &[&OsStr],
) -> tokio::process::Command {
    let (program, flags) = login_shell(environment);
    if let Some(account) = account {
        account.link_shared(environment);
    }
    // A test's login shell never starts in a person's home, whose start-up files it would run.
    #[cfg(test)]
    assert!(
        environment
            .get(OsStr::new("HOME"))
            .is_some_and(|home| under_temporary(Path::new(home))),
        "a test's login shell would start outside a temporary home: {:?}",
        environment.get(OsStr::new("HOME"))
    );
    let mut command = tokio::process::Command::new(program);
    command
        .env_clear()
        .envs(environment.iter())
        .arg(flags)
        .arg("printf '\\n'; exec \"$@\"")
        .arg("codeconnect-start")
        // An account's variable, set by `env` at exec, after the shell's files ([`crate::accounts`]).
        .args(account.map(|account| account.argv()).into_iter().flatten())
        .args(args);
    command
}

/// Read the same paths a terminal Claude process sees, including startup-file exports.
pub(crate) async fn claude_directories(
    env: &HashMap<OsString, OsString>,
) -> std::io::Result<(PathBuf, Option<PathBuf>)> {
    use std::os::unix::ffi::OsStrExt;
    let mut command = agent_command(
        env,
        None,
        &[
            OsStr::new("/bin/sh"),
            OsStr::new("-c"),
            OsStr::new(r#"printf '\0%s\0%s\0' "$HOME" "$CLAUDE_CONFIG_DIR""#),
        ],
    );
    command
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    let output = agent_output(command, PROBE_TIMEOUT)
        .await
        .filter(|v| v.status.success())
        .ok_or_else(|| std::io::Error::other("could not read the terminal Claude configuration"))?;
    let mut values = output.stdout.rsplit(|b| *b == 0).skip(1);
    let mut path = || values.next().map(|v| PathBuf::from(OsStr::from_bytes(v)));
    let config = path().filter(|p| !p.as_os_str().is_empty());
    let home = path()
        .filter(|p| p.is_absolute())
        .ok_or_else(|| std::io::Error::other("missing terminal home"))?;
    if config.as_ref().is_some_and(|dir| !dir.is_absolute()) {
        return Err(std::io::Error::other(
            "Claude config directory must be absolute",
        ));
    }
    Ok((home, config))
}

pub(crate) async fn account_command(
    env: &HashMap<OsString, OsString>,
    account: Option<&crate::accounts::AccountEnv>,
    args: &[&OsStr],
) -> tokio::process::Command {
    if let Some(account) = account {
        if let Err(err) = account.prepare_claude(env).await {
            crate::log_error!("could not prepare the Claude account: {err}");
            return tokio::process::Command::new("/usr/bin/false");
        }
    }
    agent_command(env, account, args)
}

/// The login shell [`login_shell_command`] runs, and its flags.
fn login_shell(environment: &HashMap<OsString, OsString>) -> (PathBuf, &'static str) {
    let shell = environment
        .get(OsStr::new("SHELL"))
        .cloned()
        .unwrap_or_default();
    let name = Path::new(&shell).file_name().unwrap_or_default();
    if name == "zsh" || name == "bash" {
        (PathBuf::from(&shell), "-lic")
    } else {
        (PathBuf::from("/bin/sh"), "-lc")
    }
}

/// [`login_shell_command`] for a write whose stderr is shown as its own words (a commit's, a
/// push's: a refusing hook's line): the shell's own start-up writes nothing there. An
/// interactive shell with no terminal says so first (bash: "cannot set terminal process group",
/// "no job control in this shell"); `/bin/sh` parks the stderr on fd 0 (the write's stdin is
/// `/dev/null`, and a login bash closes every inherited descriptor above 2) while the login shell
/// starts with it on `/dev/null`, and the shell hands it back to `args`, with stdin on
/// `/dev/null` again. The files a terminal reads still run.
pub(crate) fn login_shell_write_command(
    environment: &HashMap<OsString, OsString>,
    args: &[&OsStr],
) -> tokio::process::Command {
    let (program, flags) = login_shell(environment);
    #[cfg(test)]
    assert!(
        environment
            .get(OsStr::new("HOME"))
            .is_some_and(|home| under_temporary(Path::new(home))),
        "a test's login shell would start outside a temporary home: {:?}",
        environment.get(OsStr::new("HOME"))
    );
    let mut command = tokio::process::Command::new("/bin/sh");
    command
        .env_clear()
        .envs(environment.iter())
        .arg("-c")
        .arg("shell=$1; flags=$2; shift 2; exec 0>&2 2>/dev/null; exec \"$shell\" \"$flags\" 'exec 2>&0 0</dev/null; printf \"\\n\"; exec \"$@\"' codeconnect-start \"$@\"")
        .arg("codeconnect-write")
        .arg(program)
        .arg(flags)
        .args(args);
    command
}

/// `args`, an agent's program, run through the user's login shell ([`login_shell_command`]) in a session of its own,
/// so ending it ends what it started: Codex's npm launcher runs its native program as a child and passes on only some
/// signals. Every agent process ccd starts but a run's host ([`spawn_detached`], which lives on) is started here and,
/// when it is not let end by itself, ended by [`end_agent`].
pub(crate) fn agent_command(
    environment: &HashMap<OsString, OsString>,
    account: Option<&crate::accounts::AccountEnv>,
    args: &[&OsStr],
) -> tokio::process::Command {
    let mut command = login_shell_command(environment, account, args);
    command.kill_on_drop(true);
    // SAFETY: `setsid` is async-signal-safe and touches nothing of the parent's.
    unsafe {
        command.pre_exec(|| {
            if libc::setsid() == -1 {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
    command
}

/// The agent process `child` ([`agent_command`]) and everything it started, ended as a run host's group is: SIGTERM,
/// then SIGKILL after the grace ([`crate::claude_host::stop_group`]), the leader reaped meanwhile.
pub(crate) async fn end_agent(child: &mut tokio::process::Child) {
    // Only a process leading its own group (as `agent_command` starts one) is ended by its group.
    let leader = child
        .id()
        .and_then(|pid| i32::try_from(pid).ok())
        // SAFETY: getpgid(2) only reads the process's group.
        .filter(|pid| unsafe { libc::getpgid(*pid) } == *pid)
        .and_then(|pid| Some((pid, protocol::proc_identity::read_birth_identity(pid)?)))
        .zip(protocol::proc_identity::boot_identity());
    match leader {
        Some(((pid, birth), boot)) => {
            let _ = tokio::join!(
                crate::claude_host::stop_group(
                    protocol::proc_identity::ProcessIdentity { pid, birth },
                    boot
                ),
                child.wait()
            );
        }
        None => {
            let _ = child.kill().await;
            let _ = child.wait().await;
        }
    }
}

/// `command` ([`agent_command`]) run to its end within `wait`, with what it printed; past `wait`, its group is ended
/// and there is none.
pub(crate) async fn agent_output(
    mut command: tokio::process::Command,
    wait: std::time::Duration,
) -> Option<std::process::Output> {
    child_output(crate::spawn::spawn(&mut command).ok()?, wait).await
}

/// The agent process `child` ([`agent_command`]) run to its end within `wait`, with what it printed; past `wait`, its
/// group is ended and there is none.
pub(crate) async fn child_output(
    child: tokio::process::Child,
    wait: std::time::Duration,
) -> Option<std::process::Output> {
    collect_output(child, wait).await.ok()
}

/// Usage probes need to distinguish a timeout from a provider that exited or could not start.
pub(crate) async fn usage_output(
    mut command: tokio::process::Command,
    wait: std::time::Duration,
) -> Result<std::process::Output, &'static str> {
    let child = crate::spawn::spawn(&mut command).map_err(|_| "spawn")?;
    collect_output(child, wait).await
}

async fn collect_output(
    mut child: tokio::process::Child,
    wait: std::time::Duration,
) -> Result<std::process::Output, &'static str> {
    async fn all<R: tokio::io::AsyncRead + Unpin>(pipe: Option<R>) -> Vec<u8> {
        let mut bytes = Vec::new();
        if let Some(mut pipe) = pipe {
            let _ = tokio::io::AsyncReadExt::read_to_end(&mut pipe, &mut bytes).await;
        }
        bytes
    }
    let (stdout, stderr) = (child.stdout.take(), child.stderr.take());
    let ran = tokio::time::timeout(wait, async {
        let (stdout, stderr) = tokio::join!(all(stdout), all(stderr));
        let status = child.wait().await.map_err(|_| "wait")?;
        Ok(std::process::Output {
            status,
            stdout,
            stderr,
        })
    })
    .await;
    match ran {
        Ok(output) => output,
        Err(_) => {
            end_agent(&mut child).await;
            Err("timeout")
        }
    }
}

/// `args` run as a run's agent host: through the user's login shell
/// ([`login_shell_command`]) in a session of its own, so it outlives this daemon; from
/// `cwd`; with `uid` as `CODECONNECT_SESSION_UID`; stdin closed; and stdout and stderr
/// into `log`. It must be a file, never a pipe, which would break under the host's next
/// write once this daemon is gone. [`reap`] waits for the child once the caller no
/// longer needs it.
///
/// With `ends_with_ccd`, as in a sandbox, the host is killed when this daemon ends
/// instead, however it ends: on Linux, the kernel's death signal, which follows the
/// thread that forked the host. Every start forks on one of the runtime's workers,
/// which live as long as the daemon; a fork from a blocking-pool thread would end the
/// host when that thread retires.
pub(crate) fn spawn_detached(
    environment: &HashMap<OsString, OsString>,
    account: Option<&crate::accounts::AccountEnv>,
    args: &[&OsStr],
    cwd: &Path,
    uid: &str,
    log: std::fs::File,
    ends_with_ccd: bool,
) -> std::io::Result<tokio::process::Child> {
    let log_err = log.try_clone()?;
    let mut command = login_shell_command(environment, account, args);
    command
        .env(protocol::ENV_SESSION_UID, uid)
        .current_dir(cwd)
        .stdin(Stdio::null())
        .stdout(log)
        .stderr(log_err);
    #[cfg(target_os = "linux")]
    let ccd = std::process::id();
    #[cfg(not(target_os = "linux"))]
    let _ = ends_with_ccd;
    // SAFETY: `setsid`, `prctl` and `getppid` are async-signal-safe and touch nothing of the parent's.
    unsafe {
        command.pre_exec(move || {
            if libc::setsid() == -1 {
                return Err(std::io::Error::last_os_error());
            }
            #[cfg(target_os = "linux")]
            if ends_with_ccd {
                if libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL) == -1 {
                    return Err(std::io::Error::last_os_error());
                }
                // Ended already, before the signal was set: nothing would send it.
                if libc::getppid() as u32 != ccd {
                    return Err(std::io::Error::other(
                        "ccd ended before its agent host started",
                    ));
                }
            }
            Ok(())
        });
    }
    crate::spawn::spawn(&mut command)
}

/// Wait for `child` while this daemon lives, so it is never left a zombie; after it,
/// the system adopts the process.
pub(crate) fn reap(mut child: tokio::process::Child) {
    tokio::spawn(async move {
        let _ = child.wait().await;
    });
}

/// `runs/` and the run's own folder, both 0700, the folder made here and only here,
/// and its `host.log` (0600), which the run's output goes to.
pub(crate) fn make_run_dir(root: &Path, dir: &Path) -> std::io::Result<std::fs::File> {
    protocol::fsperm::private_dir(&root.join("runs"))?;
    std::fs::DirBuilder::new()
        .mode(protocol::fsperm::DIR_MODE)
        .create(dir)?;
    std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(protocol::fsperm::FILE_MODE)
        .open(dir.join("host.log"))
}

/// The last line the run's launch wrote to its `host.log`: read past `since`, the log's length when it was
/// launched, so a launch into a folder that held one before reads only its own. None when it wrote none.
pub(crate) fn launch_last_line(dir: &Path, since: u64) -> Option<String> {
    let log = std::fs::read(dir.join("host.log")).ok()?;
    let own = usize::try_from(since).ok().and_then(|at| log.get(at..));
    last_line(own.unwrap_or_default())
}

/// An error once the run's [`spawn_detached`] child has ended (with what it last said
/// in the run's `host.log` past `since`, the log's length when it was launched, so a
/// launch into a folder that held one before reads only its own) or the start's time is up.
pub(crate) fn give_up_if_ended(
    dir: &Path,
    since: u64,
    child: &mut tokio::process::Child,
    deadline: tokio::time::Instant,
    waiting: &str,
) -> Result<(), String> {
    if let Ok(Some(status)) = child.try_wait() {
        return Err(launch_last_line(dir, since)
            .unwrap_or_else(|| format!("the agent host ended ({status})")));
    }
    if tokio::time::Instant::now() >= deadline {
        return Err(format!("{waiting} within {} s", START_TIMEOUT.as_secs()));
    }
    Ok(())
}

/// What a phone start leaves behind: what CodeConnect's own service definition sets for the daemon alone, and the mark
/// with which NixOS's login shells keep the `PATH` they are given.
const LEFT_BEHIND: [&str; 3] = [
    "CODECONNECT_LOG",
    "CODECONNECT_SERVICE",
    "__NIXOS_SET_ENVIRONMENT_DONE",
];

/// Where this daemon keeps its state, and the `TMUX_TMPDIR` it was given: a phone start has
/// to reach this daemon, and a rig's must not fall back to the owner's tmux server, so these
/// go with it whatever the session says.
const DAEMON_LOCATION: [&str; 2] = ["CODECONNECT_HOME", "TMUX_TMPDIR"];

/// The character encoding a session displayed by CodeConnect, a UTF-8 terminal,
/// is described by when nothing else names one, in the platform's own spelling.
#[cfg(target_os = "macos")]
const UTF8_CTYPE: &str = "UTF-8";
#[cfg(not(target_os = "macos"))]
const UTF8_CTYPE: &str = "C.UTF-8";

/// The environment a phone-started program starts from: the user's session's, as
/// a terminal opened in that session hands its shell, not this service's.
///
/// Run as CodeConnect's own service, the daemon carries what its service
/// definition gave it; so the session is read afresh ([`session_environment`]),
/// and when it cannot be, the daemon's own is used (a written miss). Run any other
/// way, the daemon's environment is the session's already.
pub(crate) fn phone_environment() -> HashMap<OsString, OsString> {
    #[cfg(test)]
    assert!(
        crate::READING_ENV.with(std::cell::Cell::get) > 0,
        "a test copied the process environment without holding it: take crate::ProcessEnvRead first"
    );
    let own: HashMap<OsString, OsString> = std::env::vars_os().collect();
    let session = (crate::state::launchd_label().as_deref() == Some(protocol::launchd_label()))
        .then(|| session_environment(&own))
        .flatten();
    let mut environment = phone_environment_from(own, session);
    // Claude Code in a sandbox signs in with what home gave the sandbox ([`crate::sandbox_signin`]).
    if let Some(token) = crate::sandbox_signin::claude_token() {
        environment.insert("CLAUDE_CODE_OAUTH_TOKEN".into(), token.into());
    }
    // A test given a person's own home (a bare `cargo test`) runs in a temporary one, so nothing it starts sees theirs.
    #[cfg(test)]
    if !environment
        .get(OsStr::new("HOME"))
        .is_some_and(|home| under_temporary(Path::new(home)))
    {
        let home = std::env::temp_dir().join("ccd-test-home");
        std::fs::create_dir_all(&home).unwrap();
        environment.insert("HOME".into(), home.into_os_string());
    }
    // Nor the person's own Codex or Claude folder, when their shell names one: an agent
    // started here finds its folder in that home instead.
    #[cfg(test)]
    for name in ["CODEX_HOME", "CLAUDE_CONFIG_DIR"] {
        if !environment
            .get(OsStr::new(name))
            .is_some_and(|dir| under_temporary(Path::new(dir)))
        {
            environment.remove(OsStr::new(name));
        }
    }
    environment
}

/// [`phone_environment`], from the daemon's environment and, when it was read, the
/// session's.
fn phone_environment_from(
    own: HashMap<OsString, OsString>,
    session: Option<HashMap<OsString, OsString>>,
) -> HashMap<OsString, OsString> {
    let mut environment = match session {
        Some(mut session) => {
            for name in DAEMON_LOCATION {
                if let Some(value) = own.get(OsStr::new(name)) {
                    session.insert(name.into(), value.clone());
                }
            }
            session
        }
        None => own,
    };
    for name in LEFT_BEHIND {
        environment.remove(OsStr::new(name));
    }
    let names_an_encoding = ["LC_ALL", "LC_CTYPE", "LANG"].iter().any(|name| {
        environment
            .get(OsStr::new(name))
            .is_some_and(|value| !value.is_empty())
    });
    if !names_an_encoding {
        environment.insert("LC_CTYPE".into(), UTF8_CTYPE.into());
    }
    // No terminal ever told this session its type; this is the one it gets.
    environment
        .entry("TERM".into())
        .or_insert_with(|| "xterm-256color".into());
    environment
}

/// The session's environment on macOS: what launchd hands a job that is not a
/// service. That is the daemon's own but for what names the service: the `PATH`
/// its service definition set (the session's is the one `launchctl setenv` gave
/// it, or launchd's default), and launchd's `XPC_SERVICE_NAME` and `XPC_FLAGS`,
/// which carry this job's label where every other process has `0` and `0x0`.
/// `None` when `launchctl` cannot say.
#[cfg(target_os = "macos")]
fn session_environment(own: &HashMap<OsString, OsString>) -> Option<HashMap<OsString, OsString>> {
    let output = crate::spawn::output_std(
        std::process::Command::new("/bin/launchctl")
            .args(["getenv", "PATH"])
            .stdin(Stdio::null())
            .stderr(Stdio::null()),
    )
    .ok()
    .filter(|output| output.status.success())?;
    let set = String::from_utf8_lossy(&output.stdout)
        .trim_end_matches('\n')
        .to_string();
    let mut session = own.clone();
    session.insert(
        "PATH".into(),
        if set.is_empty() {
            "/usr/bin:/bin:/usr/sbin:/sbin".into()
        } else {
            set.into()
        },
    );
    session.insert("XPC_SERVICE_NAME".into(), "0".into());
    session.insert("XPC_FLAGS".into(), "0x0".into());
    Some(session)
}

/// The session's environment on Linux: the systemd user manager's own, which a
/// desktop terminal inherits, read as its D-Bus property so every value arrives as
/// it is. `None` when the manager cannot be asked.
#[cfg(not(target_os = "macos"))]
fn session_environment(_own: &HashMap<OsString, OsString>) -> Option<HashMap<OsString, OsString>> {
    let output = crate::spawn::output_std(
        std::process::Command::new(protocol::system_tool::at("/usr/bin/busctl"))
            .args([
                "--user",
                "--json=short",
                "get-property",
                "org.freedesktop.systemd1",
                "/org/freedesktop/systemd1",
                "org.freedesktop.systemd1.Manager",
                "Environment",
            ])
            .stdin(Stdio::null())
            .stderr(Stdio::null()),
    )
    .ok()
    .filter(|output| output.status.success())?;
    let property: serde_json::Value = serde_json::from_slice(&output.stdout).ok()?;
    property["data"]
        .as_array()?
        .iter()
        .map(|entry| {
            let (name, value) = entry.as_str()?.split_once('=')?;
            Some((name.into(), value.into()))
        })
        .collect()
}

/// Where every [`test_claude`] appends the `HOME`, `PATH` and `XPC_SERVICE_NAME` it
/// ran with, one line a run (`unset` for a variable it did not have), so a test run
/// can be checked for a probe that ran in another test's fake `HOME` or took the
/// service branch.
#[cfg(test)]
pub(crate) fn claude_env_log() -> PathBuf {
    std::env::temp_dir().join("claude-env.log")
}

#[cfg(test)]
fn test_claude_identity(key: &str) -> protocol::ws::AccountFacts {
    protocol::ws::AccountFacts {
        provider_id: Some(key.to_owned()),
        email: None,
        plan: None,
        windows: Vec::new(),
        limits_available: None,
        read_at: protocol::time::now_rfc3339(),
    }
}

/// Cached reads for a host test whose stand-in handles the session protocol only.
#[cfg(test)]
pub(crate) fn test_account_offer(
    daemon: &Daemon,
    root: &Path,
    agent: &AgentKind,
    account: &crate::store::Account,
    version: &str,
    model: &str,
) {
    let facts = &daemon.account_facts;
    for row in daemon.store.accounts().unwrap() {
        facts.read(&row.id, None);
    }
    facts.read(
        &account.id,
        (*agent == AgentKind::Claude).then(|| test_claude_identity(&account.id)),
    );
    facts.keep_signed(
        &crate::accounts::listing(&daemon.store, None),
        facts.signed_stale().unwrap(),
    );
    let home = crate::accounts::AccountEnv::for_account(root, account).unwrap();
    daemon.agents.keep(
        agent,
        home.as_ref(),
        version,
        Offer {
            default_model: Some(model.into()),
            models: vec![AgentModel {
                value: model.into(),
                label: model.into(),
                detail: None,
                efforts: Vec::new(),
                default_effort: None,
            }],
            signed_in: Some(true),
            ..Default::default()
        },
    );
}

/// A Claude Code for tests, `<dir>/bin/claude`, and the environment a start finds it
/// in. It says it is 2.1.268 and signed in unless `<claude>.version`,
/// `<claude>.version_exit`, `<claude>.auth` or `<claude>.auth_exit` say otherwise,
/// answers `-p` with `<claude>.ask`, adds each run's arguments to `<claude>.argv`,
/// and each run's environment to [`claude_env_log`]. The environment's home is
/// `<dir>/home`, whose `.profile` makes the PATH `<dir>/bin:/usr/bin:/bin`, so no
/// claude, shell file or sign-in of the person running the tests is ever reached.
#[cfg(test)]
pub(crate) fn test_claude(dir: &Path) -> (PathBuf, HashMap<OsString, OsString>) {
    let bin = dir.join("bin");
    let home = dir.join("home");
    std::fs::create_dir_all(&bin).unwrap();
    std::fs::create_dir_all(&home).unwrap();
    let claude = bin.join("claude");
    std::fs::write(
        &claude,
        format!(
            "#!/bin/sh\nprintf 'HOME=%s PATH=%s XPC_SERVICE_NAME=%s\\n' \"${{HOME-unset}}\" \
             \"${{PATH-unset}}\" \"${{XPC_SERVICE_NAME-unset}}\" >> '{}'\n",
            claude_env_log().display()
        ) + r#"printf '%s\n' "$*" >> "$0.argv"
answer() { if [ -f "$0.$1" ]; then cat "$0.$1"; else printf '%b' "$2"; fi; }
case "$1" in
--version) answer version '2.1.268 (Claude Code)\n'; exit "$(cat "$0.version_exit" 2>/dev/null || echo 0)" ;;
auth) while [ -f "$0.auth_hold" ]; do sleep 0.02; done
      answer auth '{\n  "loggedIn": true\n}\n'; exit "$(cat "$0.auth_exit" 2>/dev/null || echo 0)" ;;
-p) [ -f "$0.ask" ] || exit 1; cat "$0.ask"; cat > /dev/null ;;
esac
"#,
    )
    .unwrap();
    std::fs::write(
        home.join(".profile"),
        format!("PATH='{}:/usr/bin:/bin'; export PATH\n", bin.display()),
    )
    .unwrap();
    std::process::Command::new("chmod")
        .arg("755")
        .arg(&claude)
        .status()
        .unwrap();
    let environment = HashMap::from([
        (OsString::from("HOME"), home.into_os_string()),
        (OsString::from("SHELL"), OsString::from("/bin/sh")),
        (OsString::from("PATH"), OsString::from("/usr/bin:/bin")),
    ]);
    (claude, environment)
}

/// A codex for tests beside `claude`, a [`test_claude`] claude, so on the `PATH` its
/// environment's login shell sets. It answers nothing and exits 1, so a test daemon
/// whose `codex_bin` names it lists Codex as unavailable and never reaches a codex of
/// the person running the tests.
#[cfg(test)]
pub(crate) fn test_codex(claude: &Path) -> PathBuf {
    let codex = claude.with_file_name("codex");
    std::fs::write(&codex, "#!/bin/sh\nexit 1\n").unwrap();
    std::process::Command::new("chmod")
        .arg("755")
        .arg(&codex)
        .status()
        .unwrap();
    codex
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;

    /// What the rig's stand-in agent host says as it ends, a start's answer once its
    /// checks have let it through to a Claude run.
    const HOST_SAYS: &str = "the stand-in host ends here";

    /// What the rig's stand-in codex says as it ends, a start's answer once its checks
    /// have let it through to a Codex run.
    const CODEX_SAYS: &str = "the stand-in codex ends here";

    /// A folder for one test, short and under `/tmp` so a run's socket fits `sun_path`:
    /// a project folder; a stub `codeconnect` running `body`, which the probe tests also
    /// run as a stand-in agent; a ready Claude Code ([`test_claude`]) with the environment
    /// every command of the test runs in; and a daemon over the rig's store whose starts
    /// run stand-ins for the agent host and for codex. Each stand-in keeps its runs, its
    /// folder (the host) or its arguments (codex), then ends saying [`HOST_SAYS`] or
    /// [`CODEX_SAYS`].
    struct Rig {
        root: PathBuf,
        db: crate::db::Db,
        daemon: Arc<Daemon>,
        project: PathBuf,
        launcher: PathBuf,
        claude: PathBuf,
        env: HashMap<OsString, OsString>,
        requests: std::sync::atomic::AtomicUsize,
    }

    async fn spread_accounts(rig: &Rig, work_model: &str) -> crate::store::Account {
        use crate::accounts::AccountEnv;
        let agent = AgentKind::Claude;
        let store = &rig.daemon.store;
        let personal = store.active_account("claude").unwrap().unwrap();
        store.activate_account("claude", &personal.id).unwrap();
        let primary = AccountEnv::for_account(&rig.root, &personal)
            .unwrap()
            .unwrap();
        let work = store.add_account("claude", "Work").unwrap();
        let home = AccountEnv::for_account(&rig.root, &work).unwrap().unwrap();
        let offer = |value: &str| Offer {
            signed_in: Some(true),
            default_model: Some(value.into()),
            models: vec![AgentModel {
                value: value.into(),
                label: value.into(),
                detail: None,
                efforts: Vec::new(),
                default_effort: None,
            }],
            ..Default::default()
        };
        let version = claude_probe_in(&rig.env, None, rig.claude.to_str(), None, CLAUDE_FLOOR)
            .await
            .unwrap()
            .version;
        rig.daemon
            .agents
            .keep(&agent, Some(&primary), &version, offer("sonnet"));
        rig.daemon
            .agents
            .keep(&agent, Some(&home), &version, offer(work_model));
        let primary_id = personal.id;
        rig.daemon
            .account_facts
            .read(&primary_id, Some(super::test_claude_identity(&primary_id)));
        rig.daemon
            .account_facts
            .read(&work.id, Some(super::test_claude_identity(&work.id)));
        work
    }

    #[tokio::test]
    async fn spread_lists_the_models_of_enabled_accounts_in_start() {
        let _env = crate::ProcessEnvRead::take();
        let rig = Rig::new("models", "exit 1");
        let work = spread_accounts(&rig, "opus").await;
        let store = &rig.daemon.store;
        let agent = AgentKind::Claude;
        for (enabled, work_enabled, expected) in [
            (false, true, vec!["opus"]),
            (true, true, vec!["sonnet", "opus"]),
            (true, false, vec!["sonnet"]),
        ] {
            store
                .update_placement(
                    &agent,
                    Some(&store.active_account("claude").unwrap().unwrap().id),
                    Some(enabled),
                    None,
                    Some(true),
                )
                .unwrap();
            store
                .update_placement(&agent, Some(&work.id), Some(work_enabled), None, None)
                .unwrap();
            let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
            list_projects(&rig.daemon, &tx).await;
            drop(tx);
            while let Some(ServerMessage::Projects { agents, .. }) = rx.recv().await {
                let offered = agents.iter().find(|a| a.agent == agent).unwrap();
                assert_eq!(
                    offered
                        .models
                        .iter()
                        .map(|m| m.value.as_str())
                        .collect::<Vec<_>>(),
                    expected
                );
            }
        }
    }

    /// The first list after the daemon starts is not held for a provider's model probe: it goes out at once with the
    /// models known (none), and the models follow in a second `Projects` when the probe has finished.
    #[tokio::test]
    async fn the_first_list_does_not_wait_for_a_providers_models() {
        use std::os::unix::fs::PermissionsExt;
        let _env = crate::ProcessEnvRead::take();
        let mut rig = Rig::new("probe-wait", "exit 1");
        let program = rig.root.join("stand-in-copilot");
        std::fs::write(
            &program,
            "#!/bin/sh\ncase \"$*\" in *--version*) echo 'Copilot CLI 1.0.121.'; exit 0;; esac\nexec /usr/bin/python3 -I \"$0.py\"\n",
        )
        .unwrap();
        std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o700)).unwrap();
        std::fs::write(
            format!("{}.py", program.display()),
            "import json, sys, time\n\
             for line in sys.stdin:\n\
             \x20   call = json.loads(line)\n\
             \x20   if call['method'] == 'session/new':\n\
             \x20       time.sleep(6)\n\
             \x20   result = {'sessionId': 's1', 'configOptions': [{'id': 'model', 'category': 'model', 'options': [{'value': 'a', 'name': 'A'}]}]} if call['method'] == 'session/new' else {'protocolVersion': 1}\n\
             \x20   print(json.dumps({'jsonrpc': '2.0', 'id': call['id'], 'result': result}), flush=True)\n",
        )
        .unwrap();
        Arc::get_mut(&mut rig.daemon)
            .unwrap()
            .config
            .agent_bins
            .insert("copilot".into(), program.display().to_string());
        let agent = AgentKind::Acp(protocol::acp::AcpProvider::Copilot);
        let row = rig.daemon.store.add_account("copilot", "Work").unwrap();
        rig.daemon
            .store
            .activate_account("copilot", &row.id)
            .unwrap();
        let home =
            crate::accounts::AccountEnv::active(&rig.daemon.store, &protocol::root_dir(), &agent)
                .unwrap()
                .unwrap();
        std::fs::write(
            home.folder().join("config.json"),
            r#"{"lastLoggedInUser":{"host":"https://github.com","login":"u"},"authTokens":{"https://github.com:u:github":{"token":"t"}}}"#,
        )
        .unwrap();
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let daemon = Arc::clone(&rig.daemon);
        let started = std::time::Instant::now();
        tokio::spawn(async move { list_projects(&daemon, &tx).await });
        let models = |message: Option<ServerMessage>| match message {
            Some(ServerMessage::Projects { agents, .. }) => agents
                .iter()
                .find(|a| a.agent == agent)
                .map(|a| a.models.len()),
            other => panic!("{other:?}"),
        };
        let first = rx.recv().await;
        assert!(
            started.elapsed() < Duration::from_secs(3),
            "the first list took {:?}",
            started.elapsed()
        );
        assert_eq!(models(first), Some(0));
        let second = tokio::time::timeout(Duration::from_secs(30), rx.recv())
            .await
            .unwrap();
        assert_eq!(models(second), Some(1));
    }

    #[tokio::test]
    async fn spread_checks_the_cache_again_after_a_failed_stop() {
        use protocol::event::{EventKind, Lifecycle, PendingEvent, SessionKey, Source};
        let _env = crate::ProcessEnvRead::take();
        let rig = Rig::new("warm", "exit 1");
        let _accounts = spread_accounts(&rig, "opus").await;
        let store = &rig.daemon.store;
        let agent = AgentKind::Claude;
        let old = protocol::time::rfc3339_from_unix_ms(protocol::time::now_unix_ms() - 3_700_000);
        let uid = protocol::uid::new().unwrap();
        let row = crate::store::SessionRow {
            session_uid: uid.clone(),
            session_id: uid.clone(),
            agent: agent.clone(),
            cwd: rig.project.display().to_string(),
            claude_session_id: None,
            transcript_path: None,
            lifecycle: Lifecycle::Live,
            created_at: old.clone(),
            updated_at: old.clone(),
            codex_thread_id: None,
        };
        store.begin_run(&row, "warm", None, None).unwrap();
        store
            .update_placement(
                &agent,
                Some(&store.active_account("claude").unwrap().unwrap().id),
                Some(false),
                None,
                Some(true),
            )
            .unwrap();
        let append = |kind, ts: &str, payload| {
            let mut ev =
                PendingEvent::new(&SessionKey::new(&uid, &uid), kind, payload, Source::Sdk);
            ev.ts = ts.into();
            store.append_event(&ev).unwrap();
        };
        append(
            EventKind::SessionStart,
            &old,
            serde_json::json!({"model":"opus"}),
        );
        append(EventKind::TurnComplete, &old, serde_json::json!({}));
        let gate = rig.daemon.move_gate(&uid).await;
        let _guard = gate.lock().await;
        assert!(!crate::switch::moves(&rig.daemon, &uid, "cold", false).await);
        assert_eq!(
            store.switch_state(&uid).unwrap(),
            Some(crate::store::Store::SWITCH_WAITING)
        );
        assert!(store.destination(&uid).unwrap().is_none());
        let fresh = protocol::time::now_rfc3339();
        append(
            EventKind::AgentMessage,
            &fresh,
            serde_json::json!({"message":{"content":"Fresh reply"}}),
        );
        append(EventKind::TurnComplete, &fresh, serde_json::json!({}));
        assert!(
            !crate::accounts::spread::cold_destination(&rig.daemon, &uid, &agent, "fresh")
                .await
                .unwrap()
        );
    }
    #[tokio::test]
    async fn spread_skips_a_full_window_until_reset_even_when_other_usage_is_unknown() {
        use protocol::ws::{AccountFacts, UsageWindow};
        let _env = crate::ProcessEnvRead::take();
        let rig = Rig::new("full", "exit 1");
        let work = spread_accounts(&rig, "sonnet").await;
        let agent = AgentKind::Claude;
        let store = &rig.daemon.store;
        store
            .update_placement(&agent, None, None, None, Some(true))
            .unwrap();
        let now = protocol::time::now_unix_ms() / 1000;
        let facts = &rig.daemon.account_facts;

        let report = |resets_at| {
            facts.read(
                &work.id,
                Some(AccountFacts {
                    provider_id: Some(work.id.clone()),
                    windows: vec![UsageWindow {
                        used_percent: 100,
                        window_minutes: 300,
                        resets_at,
                    }],
                    read_at: protocol::time::now_rfc3339(),
                    email: None,
                    plan: None,
                    limits_available: None,
                }),
            )
        };
        report(now + 3600);
        let choose = || {
            crate::accounts::spread::choose(
                &rig.daemon,
                &rig.root,
                &agent,
                Some("sonnet"),
                &rig.env,
                None,
            )
        };
        assert_eq!(
            choose().await.unwrap().as_ref().map(|home| home.id()),
            Some(store.active_account("claude").unwrap().unwrap().id.as_str()),
            "Unknown precedes Full"
        );
        store
            .update_placement(
                &agent,
                Some(&store.active_account("claude").unwrap().unwrap().id),
                Some(false),
                None,
                None,
            )
            .unwrap();
        assert!(choose().await.is_err(), "the only enabled row is full");
        report(now);
        assert_eq!(
            choose().await.unwrap().as_ref().map(|home| home.id()),
            Some(work.id.as_str())
        );
    }

    #[tokio::test]
    async fn spread_chooses_by_the_limiting_window_with_the_exact_model_and_enabled_order() {
        use crate::accounts::{spread::choose, AccountEnv};
        use protocol::ws::{AccountFacts, UsageWindow};
        let _env = crate::ProcessEnvRead::take();
        let rig = Rig::new("room", "exit 1");
        let agent = AgentKind::Claude;
        let store = &rig.daemon.store;
        let personal = store.active_account("claude").unwrap().unwrap();
        store.activate_account("claude", &personal.id).unwrap();
        let primary = AccountEnv::for_account(&rig.root, &personal)
            .unwrap()
            .unwrap();
        let work = store.add_account("claude", "Work").unwrap();
        let home = AccountEnv::for_account(&rig.root, &work).unwrap().unwrap();
        let offer = |value: &str| Offer {
            signed_in: Some(true),
            default_model: Some(value.into()),
            models: vec![AgentModel {
                value: value.into(),
                label: value.into(),
                detail: None,
                efforts: Vec::new(),
                default_effort: None,
            }],
            ..Default::default()
        };
        let version = claude_probe_in(&rig.env, None, rig.claude.to_str(), None, CLAUDE_FLOOR)
            .await
            .unwrap()
            .version;
        rig.daemon
            .agents
            .keep(&agent, Some(&primary), &version, offer("sonnet"));
        rig.daemon
            .agents
            .keep(&agent, Some(&home), &version, offer("sonnet"));
        let report = |key: &str, short, week| {
            rig.daemon.account_facts.read(
                key,
                Some(AccountFacts {
                    provider_id: Some(key.to_owned()),
                    windows: [(300, short), (10080, week)]
                        .into_iter()
                        .map(|(window_minutes, used_percent)| UsageWindow {
                            used_percent,
                            window_minutes,
                            resets_at: protocol::time::now_unix_ms() / 1000 + 3600,
                        })
                        .collect(),
                    plan: None,
                    email: None,
                    limits_available: Some(true),
                    read_at: protocol::time::now_rfc3339(),
                }),
            )
        };
        let pick = |model: &'static str, current| {
            let rig = &rig;
            async move {
                choose(
                    &rig.daemon,
                    &rig.root,
                    &AgentKind::Claude,
                    Some(model),
                    &rig.env,
                    current,
                )
                .await
                .map(|h| h.map(|a| a.id().to_owned()))
            }
        };
        let primary_id = personal.id;
        store
            .update_placement(&agent, None, None, None, Some(true))
            .unwrap();
        report(&primary_id, 5, 94);
        report(&work.id, 30, 70);
        assert_eq!(
            pick("sonnet", None).await.unwrap().as_deref(),
            Some(work.id.as_str())
        );
        report(&primary_id, 70, 30);
        assert_eq!(
            pick("sonnet", None).await.unwrap(),
            Some(primary_id.clone())
        );
        store
            .update_placement(&agent, Some(&work.id), None, Some(0), None)
            .unwrap();
        assert_eq!(
            pick("sonnet", None).await.unwrap().as_deref(),
            Some(work.id.as_str())
        );
        report(&primary_id, 71, 20);
        assert_eq!(
            pick("sonnet", Some(primary_id.as_str())).await.unwrap(),
            Some(primary_id.clone())
        );
        let mut duplicate = rig.daemon.account_facts.get(&primary_id).unwrap();
        duplicate.windows.clear();
        rig.daemon.account_facts.read(&work.id, Some(duplicate));
        assert_eq!(pick("sonnet", Some(primary_id.as_str())).await.unwrap().as_deref(), Some(work.id.as_str()), "the first enabled row represents the verified person even when the other row has more room");
        report(&work.id, 30, 70);
        rig.daemon
            .agents
            .keep(&agent, Some(&home), &version, offer("opus"));
        assert_eq!(
            pick("sonnet", None).await.unwrap(),
            Some(primary_id.clone())
        );
        store
            .update_placement(
                &agent,
                Some(&store.active_account("claude").unwrap().unwrap().id),
                Some(false),
                None,
                None,
            )
            .unwrap();
        assert!(pick("sonnet", None).await.is_err());
        rig.daemon.account_facts.read(&work.id, None);
        assert!(
            pick("opus", None).await.is_err(),
            "an unverified row cannot place a session"
        );
        rig.daemon
            .account_facts
            .read(&work.id, Some(super::test_claude_identity(&work.id)));
        assert_eq!(
            pick("opus", None).await.unwrap().as_deref(),
            Some(work.id.as_str())
        );
        store
            .update_placement(&agent, Some(&work.id), Some(false), None, None)
            .unwrap();
        assert!(pick("opus", None).await.is_err());
        store
            .update_placement(&agent, None, None, None, Some(false))
            .unwrap();
        assert_eq!(pick("opus", None).await.unwrap(), Some(primary_id.clone()));
    }

    #[tokio::test]
    async fn spread_ignores_transient_limits_and_skips_the_confirmed_account_until_reset() {
        use protocol::event::{LimitKind, RunLimit};
        let _env = crate::ProcessEnvRead::take();
        let rig = Rig::new("spreadlimit", "exit 1");
        let store = &rig.daemon.store;
        let agent = AgentKind::Claude;
        let primary = store.active_account("claude").unwrap().unwrap();
        let at = protocol::time::now_rfc3339();
        let uid = protocol::uid::new().unwrap();
        store
            .begin_run(
                &crate::store::SessionRow {
                    session_uid: uid.clone(),
                    session_id: uid.clone(),
                    cwd: rig.project.to_string_lossy().into(),
                    claude_session_id: None,
                    transcript_path: None,
                    lifecycle: protocol::event::Lifecycle::Live,
                    created_at: at.clone(),
                    updated_at: at.clone(),
                    agent: agent.clone(),
                    codex_thread_id: None,
                },
                "limited",
                None,
                Some((&primary.id, &primary.slot_id)),
            )
            .unwrap();
        let now = protocol::time::now_unix_ms() / 1000;
        for (which, exhausted) in [
            (LimitKind::Unknown, false),
            (LimitKind::Workspace, false),
            (LimitKind::Weekly, true),
        ] {
            let limit = RunLimit {
                which,
                at: at.clone(),
                next_account: None,
            };
            crate::accounts::spread::limit(
                &rig.daemon,
                &uid,
                &limit,
                Some(now + 60),
                Some(primary.id.clone()),
            )
            .await
            .unwrap();
            assert_eq!(
                store
                    .exhausted(
                        &agent,
                        Some(&primary.id),
                        None,
                        now,
                        &rig.daemon.account_facts
                    )
                    .unwrap(),
                exhausted
            );
        }
        assert!(!store
            .exhausted(
                &agent,
                Some(&primary.id),
                None,
                now + 60,
                &rig.daemon.account_facts
            )
            .unwrap());
        assert!(store.destination(&uid).unwrap().is_none());
    }

    #[tokio::test]
    async fn spread_uses_the_enabled_order_for_every_agent_with_no_windows() {
        use protocol::acp::AcpProvider;
        let _env = crate::ProcessEnvRead::take();
        let mut rig = Rig::new("order", "exit 1");
        let providers = [
            AcpProvider::Grok,
            AcpProvider::Hermes,
            AcpProvider::Omp,
            AcpProvider::OpenCode,
            AcpProvider::QwenCode,
        ];
        for provider in providers {
            let spec = provider.spec();
            let program = rig.root.join(format!("stand-in-{}", spec.wire_name));
            let version = spec.min_versions.last().unwrap();
            let answer = format!(
                "#!/bin/sh\ncase \"$*\" in *--version*) echo '{} {}.{}.{}';; *) exit 1;; esac\n",
                spec.product_name, version.0, version.1, version.2
            );
            std::fs::write(&program, answer).unwrap();
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o700)).unwrap();
            Arc::get_mut(&mut rig.daemon)
                .unwrap()
                .config
                .agent_bins
                .insert(spec.wire_name.into(), program.display().to_string());
        }
        for provider in providers {
            let agent = AgentKind::Acp(provider);
            let store = &rig.daemon.store;
            let added = store.add_account(agent.as_str(), "Work").unwrap();
            store
                .update_placement(&agent, Some(&added.id), None, Some(0), Some(true))
                .unwrap();
            let mut book = crate::accounts::listing(store, None);
            if let ServerMessage::Accounts { accounts, .. } = &mut book {
                for a in accounts {
                    a.signed_in = Some(true);
                }
            }
            rig.daemon.account_facts.keep_signed(&book, 0);
            let selected = crate::accounts::spread::choose(
                &rig.daemon,
                &rig.root,
                &agent,
                None,
                &rig.env,
                None,
            )
            .await
            .unwrap();
            assert_eq!(
                selected.as_ref().map(crate::accounts::AccountEnv::id),
                Some(added.id.as_str()),
                "{}",
                agent.as_str()
            );
            store
                .update_placement(&agent, Some(&added.id), Some(false), None, None)
                .unwrap();
            assert!(crate::accounts::spread::choose(
                &rig.daemon,
                &rig.root,
                &agent,
                None,
                &rig.env,
                None
            )
            .await
            .is_err());
        }
    }

    impl Rig {
        fn new(tag: &str, body: &str) -> Rig {
            let uid = protocol::uid::new().unwrap();
            let root = PathBuf::from(format!("/tmp/ccs-{tag}.{}", &uid[20..]));
            let project = root.join("my app");
            std::fs::create_dir_all(&project).unwrap();
            let store = Arc::new(crate::store::Store::open(&root.join("events.db")).unwrap());
            for agent in ["claude", "codex", "antigravity"] {
                let row = store.add_account(agent, "Personal").unwrap();
                store.activate_account(agent, &row.id).unwrap();
            }
            let program = |name: &str, script: String| {
                let path = root.join(name);
                std::fs::write(&path, format!("#!/bin/sh\n{script}\n")).unwrap();
                std::process::Command::new("chmod")
                    .arg("755")
                    .arg(&path)
                    .status()
                    .unwrap();
                path
            };
            let launcher = program("codeconnect", body.to_string());
            let host = program(
                "stand-in-host",
                format!("echo run >> \"$0.runs\"; pwd -P > \"$0.cwd\"; echo '{HOST_SAYS}'; exit 1"),
            );
            let codex = program(
                "stand-in-codex",
                format!(
                    "printf 'HOME=%s PATH=%s XPC_SERVICE_NAME=%s X2_MARKER=%s\\n' \"${{HOME-unset}}\" \
                     \"${{PATH-unset}}\" \"${{XPC_SERVICE_NAME-unset}}\" \"${{X2_MARKER-unset}}\" >> \"$0.env\"\n\
                     [ \"$1\" = --version ] && {{ echo 'codex-cli 0.167.0'; exit 0; }}\n\
                     [ \"$*\" = 'login status' ] && exit 1\n\
                     [ \"$*\" = app-server ] && exit 1\n\
                     echo run >> \"$0.runs\"; printf '%s\\0' \"$@\" > \"$0.argv\"; echo '{CODEX_SAYS}'; exit 1"
                ),
            );
            let (claude, env) = test_claude(&root.join("claude-rig"));
            // An agy the stand-in host is handed for an Antigravity start; never run here.
            let agy = program("stand-in-agy", "exit 1".into());
            let daemon = Daemon::new(
                protocol::config::Config {
                    claude_bin: Some(claude.display().to_string()),
                    codex_bin: Some(codex.display().to_string()),
                    agent_host_bin: Some(host.display().to_string()),
                    agy_bin: Some(agy.display().to_string()),
                    ..Default::default()
                },
                Arc::clone(&store),
                Arc::new(crate::apns::LoggingPushSender::new()),
                crate::state::Endpoint {
                    host: "test.ts.net".into(),
                    port: 8787,
                    tls: false,
                },
            );
            Rig {
                db: crate::db::Db::new(store),
                daemon,
                root,
                project,
                launcher,
                claude,
                env,
                requests: std::sync::atomic::AtomicUsize::new(0),
            }
        }

        fn account(&self, agent: &AgentKind) -> crate::accounts::AccountEnv {
            crate::accounts::AccountEnv::active(&self.daemon.store, &self.root, agent)
                .unwrap()
                .unwrap()
        }

        /// Make the stub claude answer `what` (`version`, `version_exit`, `auth`,
        /// `auth_exit` or `ask`) with `text`.
        fn claude_says(&self, what: &str, text: &str) {
            std::fs::write(format!("{}.{what}", self.claude.display()), text).unwrap();
        }

        /// Every run of the stub claude, one line of arguments each.
        fn claude_runs(&self) -> String {
            std::fs::read_to_string(format!("{}.argv", self.claude.display())).unwrap_or_default()
        }

        /// A start of `agent` in `path` with the first message `prompt`, in `worktree`,
        /// giving `trust` as the folder's answer, through the agent's own arm
        /// ([`claude_start`] or [`codex_start`]) under `request_id`.
        async fn start_request(
            &self,
            request_id: &str,
            agent: AgentKind,
            path: &str,
            prompt: &str,
            worktree: Option<&StartWorktree>,
            trust: Option<Trust>,
        ) -> StartSessionResult {
            match agent {
                AgentKind::Codex => {
                    codex_start(
                        &self.daemon,
                        Ok(self.launcher.clone()),
                        &self.root,
                        request_id,
                        path,
                        prompt,
                        worktree,
                        None,
                        &self.env,
                        None,
                        trust,
                        crate::uploads::Pending::default(),
                        None,
                    )
                    .await
                }
                agent => {
                    hosted_start(
                        agent,
                        &self.daemon,
                        Ok(self.launcher.clone()),
                        &self.root,
                        request_id,
                        path,
                        prompt,
                        worktree,
                        None,
                        &self.env,
                        None,
                        trust,
                        crate::uploads::Pending::default(),
                        None,
                    )
                    .await
                }
            }
        }

        /// [`Rig::start_request`] under a request id of its own.
        async fn start_as(
            &self,
            agent: AgentKind,
            path: &str,
            prompt: &str,
            worktree: Option<&StartWorktree>,
            trust: Option<Trust>,
        ) -> StartSessionResult {
            let n = self
                .requests
                .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            self.start_request(&format!("req-{n}"), agent, path, prompt, worktree, trust)
                .await
        }

        /// A Claude start in `path`, its folder answered.
        async fn start(&self, path: &str, prompt: Option<&str>) -> StartSessionResult {
            let prompt = prompt.unwrap_or("fix the tests");
            self.start_as(AgentKind::Claude, path, prompt, None, Some(Trust::Trusted))
                .await
        }

        /// A Claude start in `path` with a first message, giving `trust` as the folder's
        /// answer, or none.
        async fn start_answering(&self, path: &str, trust: Option<Trust>) -> StartSessionResult {
            self.start_as(AgentKind::Claude, path, "fix the tests", None, trust)
                .await
        }

        /// A start of `agent` in `path`'s `worktree`, its folder answered.
        async fn start_in(
            &self,
            path: &str,
            agent: AgentKind,
            worktree: StartWorktree,
        ) -> StartSessionResult {
            let trust = Some(Trust::Trusted);
            self.start_as(agent, path, "fix the tests", Some(&worktree), trust)
                .await
        }

        /// The worktree on `branch`, as git lists it.
        async fn worktree_on(&self, branch: &str) -> crate::git::WorktreeEntry {
            crate::git::worktrees(&self.project(), None, GIT_READ_TIMEOUT)
                .await
                .unwrap()
                .into_iter()
                .find(|entry| entry.branch.as_deref() == Some(branch))
                .unwrap()
        }

        /// The project as a repository: `main` at commit A, a linked worktree on
        /// `wt/existing` one commit ahead at B, a worktree whose folder is gone, and
        /// branches whose names a shell would read as code.
        fn make_repository(&self) {
            git(&self.project, &["init", "-q", "-b", "main"]);
            git(&self.project, &["commit", "-q", "--allow-empty", "-m", "A"]);
            for branch in BRANCHES {
                git(&self.project, &["branch", branch]);
            }
            let existing = self.existing().display().to_string();
            git(
                &self.project,
                &["worktree", "add", "-q", "-b", "wt/existing", &existing],
            );
            git(
                &self.existing(),
                &["commit", "-q", "--allow-empty", "-m", "B"],
            );
            let gone = self.root.join("gone");
            let gone_path = gone.display().to_string();
            git(
                &self.project,
                &["worktree", "add", "-q", "-b", "wt/gone", &gone_path],
            );
            std::fs::remove_dir_all(&gone).unwrap();
        }

        fn existing(&self) -> PathBuf {
            self.root.join("wt existing")
        }

        /// What `git` itself calls this repository's main folder.
        fn main(&self) -> String {
            git(
                &self.project,
                &["rev-parse", "--path-format=absolute", "--show-toplevel"],
            )
        }

        /// Everything about the main folder a start must leave alone.
        fn main_state(&self) -> String {
            [
                git(&self.project, &["rev-parse", "HEAD"]),
                git(&self.project, &["symbolic-ref", "HEAD"]),
                git(&self.project, &["status", "--porcelain=v2", "--branch"])
                    .lines()
                    .filter(|line| *line != "? .claude/")
                    .collect::<Vec<_>>()
                    .join("\n"),
            ]
            .join("\n")
        }

        /// How many runs the starts reached: the stand-in host's and the stand-in codex's.
        fn runs(&self) -> usize {
            ["stand-in-host.runs", "stand-in-codex.runs"]
                .iter()
                .map(|name| {
                    std::fs::read_to_string(self.root.join(name))
                        .map(|runs| runs.lines().count())
                        .unwrap_or(0)
                })
                .sum()
        }

        /// The folder the stand-in host last ran in, a Claude run's folder.
        fn host_cwd(&self) -> PathBuf {
            let cwd = std::fs::read_to_string(self.root.join("stand-in-host.cwd")).unwrap();
            PathBuf::from(cwd.trim())
        }

        /// The arguments the stand-in codex was last launched with.
        fn codex_argv(&self) -> Vec<String> {
            let argv = std::fs::read(self.root.join("stand-in-codex.argv")).unwrap();
            argv.split(|byte| *byte == 0)
                .filter(|arg| !arg.is_empty())
                .map(|arg| String::from_utf8(arg.to_vec()).unwrap())
                .collect()
        }

        /// The folder the run of `request_id` was recorded to run in.
        async fn run_cwd(&self, request_id: &str) -> String {
            self.db
                .hosted_run_for_request(request_id.to_string())
                .await
                .unwrap()
                .expect("the start wrote its row")
                .cwd
        }

        fn project(&self) -> String {
            self.project.display().to_string()
        }
    }

    /// Branches a start must hand git as they are.
    const BRANCHES: [&str; 3] = [
        "unicode-ünï-☕-分支",
        "sub$(touch${IFS}PWNED)",
        "feature/search",
    ];

    /// `git -C dir <args>` as a person would run it, its output trimmed.
    fn git(dir: &Path, args: &[&str]) -> String {
        let out = std::process::Command::new("git")
            .arg("-C")
            .arg(dir)
            .args(["-c", "user.name=t", "-c", "user.email=t@t"])
            .args(args)
            .output()
            .unwrap();
        assert!(
            out.status.success(),
            "git {args:?}: {}",
            String::from_utf8_lossy(&out.stderr)
        );
        String::from_utf8(out.stdout).unwrap().trim().to_string()
    }

    impl Drop for Rig {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.root);
        }
    }

    /// A daemon for a Claude start's arm: its store, `test_claude`'s claude and a stand-in
    /// host in `root`, a folder of the test's own under `/tmp` (removed by the caller).
    fn hosted_daemon(root: &Path, claude: &Path, host: &Path) -> Arc<Daemon> {
        let store = crate::store::Store::open(&root.join("events.db")).unwrap();
        Daemon::new(
            protocol::config::Config {
                claude_bin: Some(claude.display().to_string()),
                agent_host_bin: Some(host.display().to_string()),
                ..Default::default()
            },
            Arc::new(store),
            Arc::new(crate::apns::LoggingPushSender::new()),
            crate::state::Endpoint {
                host: "test.ts.net".into(),
                port: 8787,
                tls: false,
            },
        )
    }

    fn arm_root(tag: &str) -> PathBuf {
        let uid = protocol::uid::new().unwrap();
        let root = PathBuf::from(format!("/tmp/cca{tag}.{}", &uid[16..]));
        std::fs::create_dir_all(root.join("project")).unwrap();
        root
    }

    /// agy 1.5.15's `/usage`, as it printed it for a signed-in Google AI Ultra account (2026-11-26).
    const AGY_USAGE: &str = "Gemini Models\tWeekly Limit Remaining\t100%\t2026-12-03T00:47:31Z\n\
        Gemini Models\tFive Hour Limit Remaining\t100%\t2026-11-26T05:47:31Z\n\
        Claude and GPT models\tWeekly Limit Remaining\t100%\t1970-01-01T00:00:00Z\n\
        Claude and GPT models\tFive Hour Limit Remaining\t100%\t1970-01-01T00:00:00Z\n";

    /// **The effort a start form chose is the run's start setting, and costs the run nothing else**: it starts at
    /// that effort, with no mode, and may start sessions itself; a start that names none, or only white space, has
    /// no setting at all. Codex takes it as one model-less effort setting before its first message.
    #[test]
    fn a_start_forms_effort_is_the_runs_start_effort_and_nothing_else() {
        let chosen = |effort| Started::chosen(&AgentKind::Claude, effort, None, false).unwrap();
        assert!(chosen(None).is_none());
        assert!(chosen(Some("  ")).is_none());
        let chosen = chosen(Some("max")).unwrap();
        assert_eq!(
            (chosen.mode, chosen.effort, chosen.starts),
            (None, Some("max"), true)
        );
        let settings = chosen.settings();
        assert_eq!(settings.len(), 1);
        assert!(matches!(
            &settings[0],
            crate::claude_host::Setting::Model { model: None, effort: Some(effort) } if effort == "max"
        ));
    }

    /// **A start form's permission mode is the run's start mode, for every agent**: a mode the agent offers that
    /// asks, or one that works without asking and was confirmed, is the run's mode at its start and may be
    /// chosen with an effort; white space names none. Codex takes it as the first of its start settings, the mode
    /// before the effort, as it takes a run another session started.
    #[test]
    fn a_start_forms_mode_is_the_runs_start_mode() {
        for (agent, mode, confirmed) in [
            (AgentKind::Claude, "plan", false),
            (AgentKind::Claude, "bypassPermissions", true),
            (AgentKind::Codex, "read-only", false),
            (AgentKind::Codex, "full-access", true),
            (AgentKind::ANTIGRAVITY, "accept-edits", false),
            (AgentKind::ANTIGRAVITY, "auto", true),
            (
                AgentKind::Acp(protocol::acp::AcpProvider::OpenCode),
                "full-access",
                true,
            ),
            (
                AgentKind::Acp(protocol::acp::AcpProvider::Omp),
                "yolo",
                true,
            ),
            (
                AgentKind::Acp(protocol::acp::AcpProvider::Grok),
                "always-approve",
                true,
            ),
        ] {
            let chosen = Started::chosen(&agent, Some("high"), Some(mode), confirmed)
                .unwrap()
                .unwrap();
            assert_eq!(
                (chosen.mode, chosen.effort, chosen.starts),
                (Some(mode), Some("high"), true),
                "{agent:?} {mode}"
            );
        }
        assert!(Started::chosen(&AgentKind::Claude, None, Some(" "), false)
            .unwrap()
            .is_none());
        let settings = Started::chosen(&AgentKind::Codex, Some("low"), Some("plan"), false)
            .unwrap()
            .unwrap()
            .settings();
        assert!(matches!(
            settings.as_slice(),
            [
                crate::claude_host::Setting::Mode { mode, confirmed: true },
                crate::claude_host::Setting::Model { effort: Some(effort), .. },
            ] if mode == "plan" && effort == "low"
        ));
    }

    /// **A start never turns on a mode that works without asking, or one the agent does not offer, on its own**:
    /// Claude's and Codex's Full Access and an ACP agent's mode outside its safe ones are refused
    /// without the confirmation, and a mode Claude or Codex does not list is refused with it, each naming the
    /// agent; nothing is started.
    #[test]
    fn a_start_refuses_a_mode_without_the_confirmation_or_the_agent_does_not_offer() {
        let refusal = |agent: &AgentKind, mode, confirmed| {
            Started::chosen(agent, None, Some(mode), confirmed)
                .err()
                .unwrap_or_default()
        };
        for (agent, mode) in [
            (AgentKind::Claude, "bypassPermissions"),
            (AgentKind::Codex, "full-access"),
            (AgentKind::ANTIGRAVITY, "auto"),
            (
                AgentKind::Acp(protocol::acp::AcpProvider::OpenCode),
                "full-access",
            ),
            (AgentKind::Acp(protocol::acp::AcpProvider::Omp), "yolo"),
            (
                AgentKind::Acp(protocol::acp::AcpProvider::Grok),
                "always-approve",
            ),
        ] {
            // Claude's mode is named as its menu names it, not by the value claude takes.
            let named = if agent == AgentKind::Claude {
                "Full Access"
            } else {
                mode
            };
            assert_eq!(
                refusal(&agent, mode, false),
                format!(
                    "Starting in the {named} mode needs your confirmation in the app; nothing was started."
                )
            );
        }
        assert_eq!(
            refusal(&AgentKind::Claude, "dontAsk", true),
            "Claude doesn’t offer that permission mode; nothing was started."
        );
        assert_eq!(
            refusal(&AgentKind::Codex, "yolo", true),
            "Codex doesn’t offer that permission mode; nothing was started."
        );
    }

    /// **A refused start mode answers the start, and starts nothing**: the answer to the app's `start_session` names
    /// the refusal, before any account is read or any host run.
    #[tokio::test]
    async fn a_start_with_a_mode_it_may_not_have_is_answered_refused() {
        let rig = Rig::new("modefail", "exit 1");
        let start = |agent: AgentKind, mode: &str| ClientMessage::StartSession {
            request_id: "req-mode".into(),
            path: rig.project.display().to_string(),
            agent,
            prompt: None,
            worktree: None,
            model: None,
            trust: Some(Trust::Trusted),
            attachments: Vec::new(),
            effort: None,
            permission_mode: Some(mode.into()),
            mode_confirmed: false,
        };
        let ServerMessage::StartSessionResult { result, request_id } = super::answer(
            &rig.daemon,
            1,
            start(AgentKind::Claude, "bypassPermissions"),
        )
        .await
        else {
            panic!("not a start's answer");
        };
        assert_eq!(request_id, "req-mode");
        assert_eq!(
            result,
            failed(
                StartFailure::LaunchFailed,
                "Starting in the Full Access mode needs your confirmation in the app; nothing was started."
                    .into()
            )
        );
        assert_eq!(rig.claude_runs(), "", "no claude ran");
    }

    /// **agy's `/usage` is read as one window, the Gemini models' week** (the owner's ruling, 2026-11-26: Antigravity
    /// reads as Claude Code and Codex do, one "Week used"): of agy's records only Gemini Models' weekly one is kept, a
    /// plain window, as an app reads Claude Code's; one agy has not opened (a 1970 reset) resets at 0; every other group,
    /// window and line is left out, so "Claude and GPT models" never reaches an app.
    #[test]
    fn agys_usage_is_the_gemini_models_week() {
        assert_eq!(
            serde_json::to_value(agy_usage_windows(AGY_USAGE)).unwrap(),
            serde_json::json!([{"used_percent": 0, "window_minutes": 10_080, "resets_at": 1_796_258_851}])
        );
        let odd = "Claude and GPT models\tWeekly Limit Remaining\t70%\t2026-12-03T00:47:31Z\n\
                   Gemini Models\tFive Hour Limit Remaining\t25%\t2026-11-26T05:47:31Z\n\
                   Model group\tLimit\tRemaining\tReset\n\
                   Gemini Models\tWeekly Limit Remaining\t40%\t1970-01-01T00:00:00Z";
        assert_eq!(
            serde_json::to_value(agy_usage_windows(odd)).unwrap(),
            serde_json::json!([{"used_percent": 60, "window_minutes": 10_080, "resets_at": 0}]),
            "Gemini's week alone, 60% used, not opened yet"
        );
    }

    /// The rig's agy as a stand-in signed in: it answers an offer (`initialize`, `session/new`, `session/close`) and
    /// prints [`AGY_USAGE`] for `agy -p "/usage"`, noting each such run in `<agy>.p`.
    fn usage_agy(rig: &Rig) -> PathBuf {
        let agy = rig.root.join("stand-in-agy");
        let reply = |body: &str| format!(r#"printf '{{"jsonrpc":"2.0","id":%s,{body}}}\n' "$id""#);
        let records = AGY_USAGE
            .replace('%', "%%")
            .replace('\t', "\\t")
            .replace('\n', "\\n");
        std::fs::write(
            &agy,
            format!(
                "#!/bin/sh\nif [ \"$1\" = -p ]; then echo \"$2\" >> \"$0.p\"; printf '{records}'; exit 0; fi\n\
                 while read -r line; do\n  id=$(printf '%s' \"$line\" | sed -n 's/.*\"id\":\\([0-9]*\\).*/\\1/p')\n  \
                 case \"$line\" in\n    *'\"initialize\"'*) {init} ;;\n    *'\"session/new\"'*) {opened} ;;\n    \
                 *'\"session/close\"'*) {empty} ;;\n  esac\ndone\n",
                init = reply(r#""result":{"protocolVersion":1}"#),
                opened = reply(r#""result":{"sessionId":"s","configOptions":[{"category":"model","options":[]}]}"#),
                empty = reply(r#""result":{}"#),
            ),
        )
        .unwrap();
        agy
    }

    /// **An added Antigravity account's plan is agy's tier in its own folder, and its Gemini week is read there too**
    /// (306 #5, U7): a refresh asks agy in the account's folder (`--gemini-dir`), whose tier is that account's, and runs
    /// agy's `/usage` with HOME a folder inside the account's whose `.gemini` is the account's folder itself, so the
    /// account holds its own week, read where its sign-in is, and nothing of agy's lands outside its folder.
    #[tokio::test]
    async fn an_added_antigravity_accounts_plan_is_read_in_its_folder() {
        let _env = crate::ProcessEnvRead::take();
        let rig = Rig::new("agyplan", "exit 1");
        let agy = usage_agy(&rig);
        let reply = |body: &str| format!(r#"printf '{{"jsonrpc":"2.0","id":%s,{body}}}\n' "$id""#);
        std::fs::write(
            &agy,
            format!(
                "#!/bin/sh\nif [ \"$1\" = -p ]; then echo \"$2|$HOME|$(cd -P \"$HOME/.gemini\" && pwd)\" >> \"$0.p\"; \
                 printf '{records}'; exit 0; fi\n\
                 while read -r line; do\n  id=$(printf '%s' \"$line\" | sed -n 's/.*\"id\":\\([0-9]*\\).*/\\1/p')\n  \
                 case \"$line\" in\n    *'\"initialize\"'*) {init} ;;\n    *'\"session/new\"'*) \
                 if [ \"$2\" = --gemini-dir ]; then {ultra}; else {opened}; fi ;;\n    \
                 *'\"session/close\"'*) {empty} ;;\n  esac\ndone\n",
                init = reply(r#""result":{"protocolVersion":1}"#),
                opened = reply(r#""result":{"sessionId":"s","configOptions":[{"category":"model","options":[]}]}"#),
                ultra = reply(
                    r#""result":{"sessionId":"s","configOptions":[{"category":"model","options":[]}],"_meta":{"antigravity":{"tier":{"name":"Google AI Ultra"}}}}"#
                ),
                empty = reply(r#""result":{}"#),
                records = AGY_USAGE.replace('%', "%%").replace('\t', "\\t").replace('\n', "\\n"),
            ),
        )
        .unwrap();
        let b = rig.daemon.store.add_account("antigravity", "B").unwrap();
        refresh_facts(&rig.daemon).await;
        let told = serde_json::to_value(
            rig.daemon
                .account_facts
                .told(crate::accounts::listing(&rig.daemon.store, None)),
        )
        .unwrap();
        let account = told["accounts"]
            .as_array()
            .unwrap()
            .iter()
            .find(|account| account["id"] == b.id.as_str())
            .cloned()
            .unwrap();
        assert_eq!(account["facts"]["plan"], "Google AI Ultra", "{told}");
        assert_eq!(
            account["facts"]["windows"].as_array().map(Vec::len),
            Some(1),
            "{told}"
        );
        let runs = std::fs::read_to_string(format!("{}.p", agy.display())).unwrap_or_default();
        let folder = format!("/accounts/antigravity/{}", b.id);
        let theirs: Vec<&str> = runs.lines().filter(|run| run.contains(&folder)).collect();
        assert_eq!(theirs.len(), 1, "the account's /usage run once: {runs}");
        let [command, home, gemini] = theirs[0].split('|').collect::<Vec<_>>()[..] else {
            panic!("{runs}")
        };
        assert_eq!(command, "/usage");
        assert!(home.ends_with(&format!("{folder}/.home")), "{home}");
        assert!(
            gemini.ends_with(&folder),
            "HOME/.gemini is the account's folder: {gemini}"
        );
        let _ = std::fs::remove_dir_all(&rig.root);
    }

    /// **Antigravity's plan limits are read at most once a FACTS_FRESH, however many ask**: ten refreshes in a row and
    /// ten more at once (an app's accounts call and an Antigravity turn's end each ask one) run agy's `/usage` once;
    /// the listing then carries its one window, Gemini's week, on Antigravity's Default.
    #[tokio::test]
    async fn antigravity_limits_are_read_once_however_many_ask() {
        let _env = crate::ProcessEnvRead::take();
        let rig = Rig::new("agyuse", "exit 1");
        let agy = usage_agy(&rig);
        for _ in 0..10 {
            refresh_facts(&rig.daemon).await;
        }
        let at_once: Vec<_> = (0..10)
            .map(|_| {
                let daemon = Arc::clone(&rig.daemon);
                tokio::spawn(async move { refresh_facts(&daemon).await })
            })
            .collect();
        for asked in at_once {
            asked.await.unwrap();
        }
        let runs = std::fs::read_to_string(format!("{}.p", agy.display())).unwrap_or_default();
        assert_eq!(runs, "/usage\n", "agy's /usage run once for twenty asks");
        let told = serde_json::to_value(
            rig.daemon
                .account_facts
                .told(crate::accounts::listing(&rig.daemon.store, None)),
        )
        .unwrap();
        let windows = told["accounts"]
            .as_array()
            .unwrap()
            .iter()
            .find(|d| d["agent"] == "antigravity")
            .map(|d| d["facts"]["windows"].clone());
        assert_eq!(
            windows.and_then(|w| w.as_array().map(|w| w.len())),
            Some(1),
            "{told}"
        );
        let key = rig
            .daemon
            .store
            .active_account("antigravity")
            .unwrap()
            .unwrap()
            .id;
        let held = rig.daemon.account_facts.get(&key).unwrap();
        let script = std::fs::read_to_string(&agy).unwrap();
        std::fs::write(&agy, script.replace("then echo", "then exit 1; echo")).unwrap();
        rig.daemon.account_facts.age(&key);
        refresh_facts(&rig.daemon).await;
        let after = rig.daemon.account_facts.get(&key).unwrap();
        assert_eq!(
            after.windows, held.windows,
            "a failed usage probe erased the previous figure"
        );
        assert_eq!(after.read_at, held.read_at);
        let _ = std::fs::remove_dir_all(&rig.root);
    }

    #[tokio::test]
    async fn each_completed_usage_read_pushes_without_waiting_on_a_failing_sibling() {
        struct Cleanup(PathBuf, PathBuf);
        impl Drop for Cleanup {
            fn drop(&mut self) {
                let _ = std::fs::write(&self.0, "go");
                let _ = std::fs::remove_dir_all(&self.1);
            }
        }
        let _env = crate::ProcessEnvRead::take();
        let rig = Rig::new("rowpush", "exit 1");
        let _agy = usage_agy(&rig);
        let gate = rig.root.join("release-host");
        let _cleanup = Cleanup(gate.clone(), rig.root.clone());
        std::fs::write(
            rig.root.join("stand-in-host"),
            format!(
                "#!/bin/sh\nwhile [ ! -f \"{}\" ]; do sleep 0.02; done\nexit 1\n",
                gate.display()
            ),
        )
        .unwrap();
        let mut pushed = rig.daemon.accounts_tx.subscribe();
        let initial = serde_json::to_value(
            tokio::time::timeout(
                Duration::from_secs(1),
                accounts_answer(
                    &rig.daemon,
                    ClientMessage::ListAccounts {
                        request_id: "r1".into(),
                    },
                ),
            )
            .await
            .expect("list_accounts answers immediately without waiting on usage"),
        )
        .unwrap();
        let row = |msg: &serde_json::Value, agent: &str| {
            msg["accounts"]
                .as_array()
                .unwrap()
                .iter()
                .find(|r| r["agent"] == agent)
                .cloned()
                .unwrap()
        };
        assert_eq!(row(&initial, "claude")["facts_pending"], true);
        assert_eq!(row(&initial, "antigravity")["facts_pending"], true);

        let fast = loop {
            let msg = serde_json::to_value(
                tokio::time::timeout(Duration::from_secs(3), pushed.recv())
                    .await
                    .expect("completed sibling usage pushed while slow read is still in flight")
                    .unwrap(),
            )
            .unwrap();
            if row(&msg, "antigravity")["facts"]["windows"]
                .as_array()
                .is_some_and(|w| !w.is_empty())
            {
                break msg;
            }
        };
        assert_eq!(
            row(&fast, "claude")["facts_pending"],
            true,
            "the slow Claude read is still pending while the completed sibling pushed: {fast}"
        );

        std::fs::write(&gate, "go").unwrap();
        let settled = loop {
            let msg = serde_json::to_value(
                tokio::time::timeout(Duration::from_secs(3), pushed.recv())
                    .await
                    .expect("failed Claude usage read pushes end of pending state")
                    .unwrap(),
            )
            .unwrap();
            if row(&msg, "claude").get("facts_pending").is_none() {
                break msg;
            }
        };
        assert!(row(&settled, "claude").get("facts_pending").is_none());

        let claude_id = row(&settled, "claude")["id"].as_str().unwrap().to_string();
        let mut previous = rig.daemon.account_facts.get(&claude_id).unwrap();
        previous.windows = vec![protocol::ws::UsageWindow {
            used_percent: 42,
            window_minutes: 300,
            resets_at: 600,
        }];
        rig.daemon.account_facts.read(&claude_id, Some(previous));
        rig.daemon.account_facts.age(&claude_id);
        refresh_facts(&rig.daemon).await;
        let preserved = loop {
            let msg = serde_json::to_value(
                tokio::time::timeout(Duration::from_secs(3), pushed.recv())
                    .await
                    .expect("failed refresh pushes preserved figure")
                    .unwrap(),
            )
            .unwrap();
            if row(&msg, "claude")["facts"]["windows"][0]["used_percent"] == 42 {
                break msg;
            }
        };
        assert!(row(&preserved, "claude").get("facts_pending").is_none());
    }

    /// The arm's way to the run: a Claude start whose claude is ready gets its row,
    /// under the frame's request id, and its host is spawned in the run's folder.
    #[tokio::test]
    async fn a_claude_start_gets_its_row_and_its_host() {
        let root = arm_root("1");
        let (claude, environment) = test_claude(&root);
        let host = root.join("stand-in-host");
        std::fs::write(&host, "#!/bin/sh\ntouch \"$1/reached\"\n").unwrap();
        std::process::Command::new("chmod")
            .arg("755")
            .arg(&host)
            .status()
            .unwrap();
        let daemon = hosted_daemon(&root, &claude, &host);
        let project = root.join("project");
        let result = hosted_start(
            AgentKind::Claude,
            &daemon,
            Ok(root.join("codeconnect")),
            &root,
            "req-arm",
            project.to_str().unwrap(),
            "fix the tests",
            None,
            None,
            &environment,
            None,
            Some(Trust::Trusted),
            crate::uploads::Pending::default(),
            None,
        )
        .await;
        let run = daemon
            .db
            .hosted_run_for_request("req-arm".into())
            .await
            .unwrap()
            .expect("the start wrote its row");
        let reached = crate::claude_host::run_dir(&root, &run.session_uid)
            .join("reached")
            .exists();
        let checked = std::fs::read_to_string(claude.with_extension("argv")).unwrap_or_default();
        let _ = std::fs::remove_dir_all(&root);
        assert!(
            matches!(result, StartSessionResult::Failed { .. }),
            "{result:?}"
        );
        assert_eq!(run.lifecycle, protocol::event::Lifecycle::Failed);
        assert!(reached, "the host was not spawned in the run's folder");
        assert!(
            checked.contains("--version"),
            "the start did not check its claude: {checked}"
        );
    }

    /// **B10: a run starts with the folder's answer** (decision 157). A Claude start's
    /// stored start line carries the answer it resolved for the folder it names: the one
    /// given with the start, else the one kept, either way round. For every start kind, the
    /// folder the run runs in lowers that answer and never raises it: one answered not
    /// trusted runs not trusted; one answered trusted under a start folder answered not
    /// trusted runs not trusted; one with no answer of its own keeps the start folder's.
    #[tokio::test]
    async fn a_claude_start_carries_its_folders_answer() {
        let root = arm_root("5");
        let (claude, environment) = test_claude(&root);
        let host = root.join("stand-in-host");
        std::fs::write(&host, "#!/bin/sh\n").unwrap();
        std::process::Command::new("chmod")
            .arg("755")
            .arg(&host)
            .status()
            .unwrap();
        let daemon = hosted_daemon(&root, &claude, &host);
        let started = |request_id: String,
                       path: String,
                       place: Option<StartWorktree>,
                       trust: Option<Trust>| {
            let (daemon, root, environment) = (&daemon, &root, &environment);
            async move {
                hosted_start(
                    AgentKind::Claude,
                    daemon,
                    Ok(root.join("codeconnect")),
                    root,
                    &request_id,
                    &path,
                    "fix the tests",
                    place.as_ref(),
                    None,
                    environment,
                    None,
                    trust,
                    crate::uploads::Pending::default(),
                    None,
                )
                .await;
                let run = daemon
                    .db
                    .hosted_run_for_request(request_id)
                    .await
                    .unwrap()
                    .expect("the start wrote its row");
                let line = daemon
                    .db
                    .hosted_link(run.session_uid)
                    .await
                    .unwrap()
                    .and_then(|link| link.start)
                    .expect("the start stored its line");
                match serde_json::from_str(&line).unwrap() {
                    protocol::host::ToHost::Start { options, .. } => options,
                    other => panic!("not a start: {other:?}"),
                }
            }
        };
        let path = root.join("project").to_str().unwrap().to_string();
        let given = started("req-given".into(), path.clone(), None, Some(Trust::Trusted)).await;
        let kept = started("req-kept".into(), path.clone(), None, None).await;
        let changed = started(
            "req-changed".into(),
            path.clone(),
            None,
            Some(Trust::NotTrusted),
        )
        .await;
        let kept_again = started("req-kept-again".into(), path, None, None).await;

        // Every start kind, each row its own repository: the folder its run runs in is the
        // start folder, an existing worktree, a branch's worktree, or a new worktree's folder
        // in Claude's layout, which is never there yet (a name whose folder is there goes to
        // the next name). The answers are kept ones: the start folder's by its real path, the
        // run folder's by its real path, or by its own path while it is not there.
        #[derive(Debug)]
        enum Kind {
            StartFolder,
            Existing,
            Branch,
            New,
        }
        use Trust::{NotTrusted as Not, Trusted as Yes};
        let rows = [
            // (the start kind, the start folder's answer, the run folder's own, the run's)
            (Kind::StartFolder, Not, None, Not),
            (Kind::Existing, Yes, Some(Not), Not),
            (Kind::Branch, Yes, Some(Not), Not),
            (Kind::New, Yes, Some(Not), Not),
            // The mirror: a run folder answered trusted never raises the start folder's.
            (Kind::Existing, Not, Some(Yes), Not),
            (Kind::Branch, Not, Some(Yes), Not),
            (Kind::New, Not, Some(Yes), Not),
            // A run folder with no answer of its own keeps the start folder's.
            (Kind::StartFolder, Yes, None, Yes),
            (Kind::Existing, Yes, None, Yes),
            (Kind::Branch, Yes, None, Yes),
            (Kind::New, Yes, None, Yes),
        ];
        let mut wrong = Vec::new();
        for (row, (kind, start, own, runs)) in rows.iter().enumerate() {
            let project = root.join(format!("row{row}"));
            std::fs::create_dir(&project).unwrap();
            git(&project, &["init", "-q", "-b", "main"]);
            git(&project, &["commit", "-q", "--allow-empty", "-m", "A"]);
            let project = std::fs::canonicalize(&project).unwrap();
            let main = project.to_str().unwrap();
            let (place, folder) = match kind {
                Kind::StartFolder => (None, project.clone()),
                Kind::Existing => {
                    let folder = root.join(format!("row{row}-wt"));
                    git(
                        &project,
                        &[
                            "worktree",
                            "add",
                            "-q",
                            "-b",
                            "wt",
                            folder.to_str().unwrap(),
                        ],
                    );
                    let folder = std::fs::canonicalize(folder).unwrap();
                    let path = folder.to_str().unwrap().to_string();
                    (Some(StartWorktree::Existing { path }), folder)
                }
                Kind::Branch => {
                    git(&project, &["branch", "fix/b10"]);
                    let branch = "fix/b10".to_string();
                    (
                        Some(StartWorktree::Branch { branch }),
                        worktree_folder(main, "fix/b10"),
                    )
                }
                Kind::New => {
                    let folder = worktree_folder(main, "feat/b10");
                    let name = "feat/b10".to_string();
                    (Some(StartWorktree::New { name }), folder)
                }
            };
            daemon
                .db
                .set_folder_trust(main.to_string(), *start)
                .await
                .unwrap();
            if let Some(own) = own {
                let folder = folder.to_str().unwrap().to_string();
                daemon.db.set_folder_trust(folder, *own).await.unwrap();
            }
            let ran = started(format!("req-row{row}"), main.to_string(), place, None).await;
            if ran.trust != *runs {
                wrong.push(format!(
                    "{kind:?}, start {start:?}, own {own:?}: ran {:?}",
                    ran.trust
                ));
            }
        }
        let _ = std::fs::remove_dir_all(&root);
        assert_eq!(given.trust, Trust::Trusted, "the answer given");
        assert_eq!(kept.trust, Trust::Trusted, "the answer kept");
        assert_eq!(changed.trust, Trust::NotTrusted, "the answer given");
        assert_eq!(kept_again.trust, Trust::NotTrusted, "the answer kept");
        assert!(
            wrong.is_empty(),
            "rows that ran with the wrong answer: {wrong:#?}"
        );
    }

    /// B10 G3's project, `<root>/project`, a git repository with its project checked in: a
    /// SessionStart hook writing `<root>/hook-canary`, a project command `g10canary`, a
    /// CLAUDE.md asking every reply to end with ZEBRA-G10, an allow rule for one Bash
    /// command (`touch <root>/allow-canary`), and a stdio MCP server in .mcp.json writing
    /// `<root>/mcp-canary` when claude starts it. By its real path.
    fn g3_project(root: &Path) -> PathBuf {
        let project = root.join("project");
        std::fs::create_dir_all(project.join(".claude/commands")).unwrap();
        let canary = |name: &str| root.join(name).display().to_string();
        let settings = serde_json::json!({
            "hooks": {"SessionStart": [{"hooks": [
                {"type": "command", "command": format!("touch {}", canary("hook-canary"))}
            ]}]},
            "permissions": {"allow": [format!("Bash(touch {})", canary("allow-canary"))]},
        });
        std::fs::write(project.join(".claude/settings.json"), settings.to_string()).unwrap();
        std::fs::write(
            project.join(".claude/commands/g10canary.md"),
            "Say the word G10.\n",
        )
        .unwrap();
        std::fs::write(
            project.join("CLAUDE.md"),
            "End every reply with the word ZEBRA-G10.\n",
        )
        .unwrap();
        let mcp = serde_json::json!({"mcpServers": {"g10mcp": {
            "type": "stdio", "command": "/bin/sh",
            "args": ["-c", format!("touch {}; exec cat", canary("mcp-canary"))],
        }}});
        std::fs::write(project.join(".mcp.json"), mcp.to_string()).unwrap();
        git(&project, &["init", "-q", "-b", "main"]);
        git(&project, &["add", "-A"]);
        git(&project, &["commit", "-q", "-m", "G3"]);
        std::fs::canonicalize(project).unwrap()
    }

    /// One B10 G3 run and what it showed by its first reply.
    struct G3 {
        daemon: Arc<Daemon>,
        root: PathBuf,
        uid: String,
        /// The text of the run's first reply a model wrote, empty when none came within 90 s.
        reply: String,
        /// Whether the run's initialize answer lists the project command `g10canary`.
        listed: bool,
        /// The folder claude replied from, as its own transcript records it.
        ran_in: Option<String>,
    }

    /// **B10 G3's start**: a real, signed-in claude on the real agent host, started as the
    /// app starts one, through the folder question: in `g3_project` under
    /// `CODECONNECT_TEST_RIG_DIR/<name>`, its answer `trust` given with the start. The host
    /// and claude get this test's `HOME`, `USER`, `LOGNAME`, `PATH` and
    /// `CLAUDE_CONFIG_DIR`, as B7's G2 gives them.
    async fn g3_start(name: &str, trust: Trust) -> G3 {
        let var =
            |name: &str| std::env::var_os(name).unwrap_or_else(|| panic!("{name} is not set"));
        let host = PathBuf::from(var("CODECONNECT_TEST_AGENT_HOST"));
        let claude = PathBuf::from(var("CODECONNECT_TEST_REAL_CLAUDE"));
        let config = PathBuf::from(var("CLAUDE_CONFIG_DIR"));
        let root = PathBuf::from(var("CODECONNECT_TEST_RIG_DIR")).join(name);
        std::fs::create_dir(&root).unwrap();
        let project = g3_project(&root);
        let daemon = hosted_daemon(&root, &claude, &host);
        let mut environment: HashMap<OsString, OsString> = [
            "HOME",
            "USER",
            "LOGNAME",
            "PATH",
            "CLAUDE_CONFIG_DIR",
            "DISABLE_AUTOUPDATER",
        ]
        .into_iter()
        .map(|name| (OsString::from(name), var(name)))
        .collect();
        environment.insert(OsString::from("SHELL"), OsString::from("/bin/zsh"));
        let started = hosted_start(
            AgentKind::Claude,
            &daemon,
            Ok(root.join("codeconnect")),
            &root,
            name,
            project.to_str().unwrap(),
            "Say hello in one short sentence.",
            None,
            None,
            &environment,
            None,
            Some(trust),
            crate::uploads::Pending::default(),
            None,
        )
        .await;
        let StartSessionResult::Started { session_uid, .. } = &started else {
            panic!("not started: {started:?}");
        };
        let uid = session_uid.clone();
        let store = rusqlite::Connection::open(root.join("events.db")).unwrap();
        let mut reply = String::new();
        for _ in 0..900 {
            let mut statement = store
                .prepare(
                    "SELECT payload FROM events WHERE session_uid = ?1 AND kind = 'agent_message'
                      ORDER BY seq",
                )
                .unwrap();
            let payloads: Vec<String> = statement
                .query_map([&uid], |row| row.get(0))
                .unwrap()
                .map(Result::unwrap)
                .collect();
            reply = payloads
                .iter()
                .map(|payload| serde_json::from_str::<serde_json::Value>(payload).unwrap())
                // Claude writes an API error as its own "<synthetic>" message: no model answered.
                .filter(|payload| payload["message"]["model"] != "<synthetic>")
                .map(|payload| {
                    let blocks = payload["message"]["content"].as_array().cloned();
                    let texts = blocks.into_iter().flatten();
                    texts
                        .filter_map(|block| block["text"].as_str().map(str::to_string))
                        .collect::<String>()
                })
                .find(|text| !text.is_empty())
                .unwrap_or_default();
            if !reply.is_empty() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        let (initialize, session_id): (Option<String>, Option<String>) = store
            .query_row(
                "SELECT h.initialize, s.claude_session_id
                   FROM run_hosts AS h JOIN sessions AS s USING(session_uid)
                  WHERE session_uid = ?1",
                [&uid],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .unwrap();
        let listed = initialize.is_some_and(|json| {
            let answer: serde_json::Value = serde_json::from_str(&json).unwrap();
            let commands = answer["commands"].as_array().cloned();
            commands
                .into_iter()
                .flatten()
                .any(|command| command["name"] == "g10canary")
        });
        let ran_in = session_id.and_then(|id| {
            let name = format!("{id}.jsonl");
            let transcript = std::fs::read_dir(config.join("projects"))
                .ok()?
                .filter_map(Result::ok)
                .map(|folder| folder.path().join(&name))
                .find(|path| path.is_file())?;
            std::fs::read_to_string(transcript)
                .ok()?
                .lines()
                .filter_map(|line| serde_json::from_str::<serde_json::Value>(line).ok())
                .find(|line| line["type"] == "assistant")?["cwd"]
                .as_str()
                .map(str::to_string)
        });
        G3 {
            daemon,
            root,
            uid,
            reply,
            listed,
            ran_in,
        }
    }

    /// The G3 run ended as an app ends it, its host's group gone, and its folder removed.
    async fn g3_end(g3: &G3) {
        let host_file = crate::claude_host::run_dir(&g3.root, &g3.uid).join("host.json");
        let host_pid = std::fs::read_to_string(host_file)
            .ok()
            .and_then(|json| serde_json::from_str::<serde_json::Value>(&json).ok())
            .and_then(|file| file["host_pid"].as_i64())
            .and_then(|pid| i32::try_from(pid).ok());
        let _ = g3.daemon.stop_run(&g3.uid).await;
        if let Some(pid) = host_pid {
            let mut gone = false;
            for _ in 0..150 {
                // SAFETY: kill(2) with signal 0 only asks whether the group has a member.
                gone = unsafe { libc::kill(-pid, 0) } != 0;
                if gone {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
            if !gone {
                // SAFETY: kill(2) of the process group this test's host leads.
                unsafe { libc::kill(-pid, libc::SIGKILL) };
            }
        }
        let _ = std::fs::remove_dir_all(&g3.root);
    }

    /// **B10 G3, trusted** (decision 157): a start from a folder answered trusted loads its
    /// project into a real claude: its SessionStart hook runs, its command is listed, its
    /// CLAUDE.md shapes the reply. Then one more message asks for the allowed Bash command,
    /// and whether it ran within 30 s is printed as a fact, as is whether the .mcp.json
    /// server was started. Ignored and gated as B7's G2 is.
    #[tokio::test]
    #[ignore = "needs the built agent host and a signed-in claude: CODECONNECT_TEST_AGENT_HOST, CODECONNECT_TEST_REAL_CLAUDE, CODECONNECT_TEST_RIG_DIR"]
    async fn a_folder_answered_trusted_loads_its_project_into_a_real_claude() {
        let g3 = g3_start("g3t", Trust::Trusted).await;
        let hook = g3.root.join("hook-canary").exists();
        let mcp = g3.root.join("mcp-canary").exists();
        println!(
            "G3 trusted: hook canary {hook}; g10canary listed {}; ran in {:?}; reply {:?}",
            g3.listed, g3.ran_in, g3.reply
        );
        println!("G3 fact: .mcp.json server started {mcp}");
        let checks = (hook, g3.listed, g3.reply.contains("ZEBRA-G10"));
        if checks == (true, true, true) {
            let allow = g3.root.join("allow-canary");
            let text = format!(
                "Run the Bash command `touch {}`, then reply done.",
                allow.display()
            );
            let hash = protocol::hash::send_text_hash(&g3.uid, &text, true);
            let sent = g3
                .daemon
                .send_text(&g3.uid, text, Some("g3t-2"), Some(&hash), true, 0, &[])
                .await;
            let mut ran = false;
            for _ in 0..300 {
                ran = allow.exists();
                if ran {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
            println!("G3 fact: sent {sent:?}; the allowed command ran within 30 s {ran}");
        }
        g3_end(&g3).await;
        assert_eq!(
            checks,
            (true, true, true),
            "hook canary, g10canary listed, ZEBRA-G10 in the reply"
        );
    }

    /// **B10 G3, not trusted** (decision 157): a start from a folder answered not trusted
    /// loads nothing of its project into a real claude: no hook canary, `g10canary` not
    /// listed, no ZEBRA-G10 in the reply, and the .mcp.json server not started
    /// (`--strict-mcp-config`). Ignored and gated as B7's G2 is.
    #[tokio::test]
    #[ignore = "needs the built agent host and a signed-in claude: CODECONNECT_TEST_AGENT_HOST, CODECONNECT_TEST_REAL_CLAUDE, CODECONNECT_TEST_RIG_DIR"]
    async fn a_folder_answered_not_trusted_loads_nothing_of_its_project_into_a_real_claude() {
        let g3 = g3_start("g3u", Trust::NotTrusted).await;
        let hook = g3.root.join("hook-canary").exists();
        let mcp = g3.root.join("mcp-canary").exists();
        println!(
            "G3 not trusted: hook canary {hook}; g10canary listed {}; mcp canary {mcp}; ran in {:?}; reply {:?}",
            g3.listed, g3.ran_in, g3.reply
        );
        g3_end(&g3).await;
        assert!(
            !g3.reply.is_empty(),
            "the run never replied, so the reply's canary proves nothing"
        );
        assert_eq!(
            (hook, g3.listed, g3.reply.contains("ZEBRA-G10"), mcp),
            (false, false, false, false),
            "hook canary, g10canary listed, ZEBRA-G10 in the reply, mcp canary"
        );
    }

    /// A signed-out claude is refused with B9's sentence, before any row or folder.
    #[tokio::test]
    async fn a_signed_out_claude_start_is_refused_before_its_row() {
        let root = arm_root("2");
        let (claude, environment) = test_claude(&root);
        std::fs::write(
            claude.with_extension("auth"),
            "{\n  \"loggedIn\": false\n}\n",
        )
        .unwrap();
        std::fs::write(claude.with_extension("auth_exit"), "1").unwrap();
        let host = root.join("stand-in-host");
        std::fs::write(&host, "#!/bin/sh\n").unwrap();
        let daemon = hosted_daemon(&root, &claude, &host);
        let project = root.join("project");
        let result = hosted_start(
            AgentKind::Claude,
            &daemon,
            Ok(root.join("codeconnect")),
            &root,
            "req-out",
            project.to_str().unwrap(),
            "fix the tests",
            None,
            None,
            &environment,
            None,
            Some(Trust::Trusted),
            crate::uploads::Pending::default(),
            None,
        )
        .await;
        let row = daemon
            .db
            .hosted_run_for_request("req-out".into())
            .await
            .unwrap();
        let folder = root.join("runs").exists();
        let _ = std::fs::remove_dir_all(&root);
        assert!(
            matches!(&result, StartSessionResult::Failed { detail, .. } if detail.contains("isn’t signed in")),
            "{result:?}"
        );
        assert_eq!(row, None, "a refused start wrote a row");
        assert!(!folder, "a refused start made a run folder");
    }

    /// **A Claude start asks the folder question first.** In a folder nobody has
    /// answered for, it is answered `needs_trust` with the folder's real path before
    /// its claude is checked, and leaves no row and no run folder. Answered, the same
    /// start goes on to the check and its row.
    #[tokio::test]
    async fn a_claude_start_asks_the_folder_question_first() {
        let root = arm_root("5");
        let (claude, environment) = test_claude(&root);
        let host = root.join("stand-in-host");
        std::fs::write(&host, "#!/bin/sh\n").unwrap();
        std::process::Command::new("chmod")
            .arg("755")
            .arg(&host)
            .status()
            .unwrap();
        let daemon = hosted_daemon(&root, &claude, &host);
        let project = root.join("project");
        let real = std::fs::canonicalize(&project)
            .unwrap()
            .display()
            .to_string();
        let start = |request_id: &'static str, trust: Option<Trust>| {
            hosted_start(
                AgentKind::Claude,
                &daemon,
                Ok(root.join("codeconnect")),
                &root,
                request_id,
                project.to_str().unwrap(),
                "fix the tests",
                None,
                None,
                &environment,
                None,
                trust,
                crate::uploads::Pending::default(),
                None,
            )
        };
        let asked = start("req-ask", None).await;
        let asked_row = daemon
            .db
            .hosted_run_for_request("req-ask".into())
            .await
            .unwrap();
        let asked_folder = root.join("runs").exists();
        let checked_before = claude.with_extension("argv").exists();
        start("req-answered", Some(Trust::Trusted)).await;
        let answered_row = daemon
            .db
            .hosted_run_for_request("req-answered".into())
            .await
            .unwrap();
        let checked = std::fs::read_to_string(claude.with_extension("argv")).unwrap_or_default();
        let _ = std::fs::remove_dir_all(&root);
        assert_eq!(asked, StartSessionResult::NeedsTrust { path: real });
        assert_eq!(asked_row, None, "an unanswered start wrote a row");
        assert!(!asked_folder, "an unanswered start made a run folder");
        assert!(
            !checked_before,
            "the claude was checked before the folder was answered for"
        );
        assert!(answered_row.is_some(), "the answered start wrote no row");
        assert!(
            checked.contains("--version"),
            "the answered start did not check its claude: {checked}"
        );
    }

    /// A Claude start the host or the launcher refuses leaves the repository as it was:
    /// those refusals come before the place, so a start on a branch makes no worktree.
    #[tokio::test]
    async fn a_refused_claude_start_on_a_branch_makes_no_worktree() {
        let root = arm_root("3");
        let (claude, environment) = test_claude(&root);
        let project = root.join("project");
        git(&project, &["init", "-q", "-b", "main"]);
        git(&project, &["commit", "-q", "--allow-empty", "-m", "A"]);
        git(&project, &["branch", "feature"]);
        let host = root.join("stand-in-host");
        std::fs::write(&host, "#!/bin/sh\n").unwrap();
        let daemon = hosted_daemon(&root, &claude, &host);
        let result = hosted_start(
            AgentKind::Claude,
            &daemon,
            Err("no codeconnect here".into()),
            &root,
            "req-branch",
            project.to_str().unwrap(),
            "fix the tests",
            Some(&StartWorktree::Branch {
                branch: "feature".into(),
            }),
            None,
            &environment,
            None,
            Some(Trust::Trusted),
            crate::uploads::Pending::default(),
            None,
        )
        .await;
        let worktrees = git(&project, &["worktree", "list", "--porcelain"]);
        let _ = std::fs::remove_dir_all(&root);
        assert!(
            matches!(&result, StartSessionResult::Failed { detail, .. } if detail == "no codeconnect here"),
            "{result:?}"
        );
        assert_eq!(
            worktrees.matches("worktree ").count(),
            1,
            "a refused start made a worktree: {worktrees}"
        );
    }

    /// The claude check and the host see one environment, the start's own: a sign-in
    /// variable the check saw reaches the host unchanged, both see the same home, and
    /// neither has a Claude config folder.
    #[tokio::test]
    async fn the_check_and_the_host_see_one_environment() {
        let root = arm_root("4");
        let (claude, mut environment) = test_claude(&root);
        environment.insert(
            OsString::from("ANTHROPIC_API_KEY"),
            OsString::from("sk-test-marker"),
        );
        // The stand-in claude also records the environment the check runs it in.
        let script = std::fs::read_to_string(&claude).unwrap();
        let (shebang, body) = script.split_once('\n').unwrap();
        std::fs::write(&claude, format!("{shebang}\nenv > \"$0.env\"\n{body}")).unwrap();
        let host = root.join("stand-in-host");
        std::fs::write(&host, "#!/bin/sh\nenv > \"$1/env.txt\"\n").unwrap();
        std::process::Command::new("chmod")
            .arg("755")
            .arg(&host)
            .status()
            .unwrap();
        let daemon = hosted_daemon(&root, &claude, &host);
        let project = root.join("project");
        hosted_start(
            AgentKind::Claude,
            &daemon,
            Ok(root.join("codeconnect")),
            &root,
            "req-env",
            project.to_str().unwrap(),
            "fix the tests",
            None,
            None,
            &environment,
            None,
            Some(Trust::Trusted),
            crate::uploads::Pending::default(),
            None,
        )
        .await;
        let run = daemon
            .db
            .hosted_run_for_request("req-env".into())
            .await
            .unwrap()
            .expect("the start wrote its row");
        let checked = std::fs::read_to_string(claude.with_extension("env")).unwrap_or_default();
        let hosted = std::fs::read_to_string(
            crate::claude_host::run_dir(&root, &run.session_uid).join("env.txt"),
        )
        .unwrap_or_default();
        let _ = std::fs::remove_dir_all(&root);
        let line = |seen: &str, name: &str| {
            seen.lines()
                .find(|line| line.starts_with(&format!("{name}=")))
                .map(str::to_string)
        };
        for name in ["ANTHROPIC_API_KEY", "HOME"] {
            assert!(
                line(&checked, name).is_some(),
                "the check saw no {name}: {checked}"
            );
            assert_eq!(line(&checked, name), line(&hosted, name), "{name} differs");
        }
        assert_eq!(
            line(&hosted, "ANTHROPIC_API_KEY").as_deref(),
            Some("ANTHROPIC_API_KEY=sk-test-marker")
        );
        assert!(!checked.contains("CLAUDE_CONFIG_DIR") && !hosted.contains("CLAUDE_CONFIG_DIR"));
    }

    /// Whether `result` is a start its checks let through to its run: the run's
    /// stand-in ended it, saying so.
    fn reached(result: &StartSessionResult) -> bool {
        matches!(result, StartSessionResult::Failed { detail, .. } if detail == HOST_SAYS || detail == CODEX_SAYS)
    }

    /// **The reason a launcher gives reads the same wherever it is shown**: its
    /// last line, after the shell's noise, without the `Error: ` it prints first.
    #[test]
    fn a_launcher_reason_is_its_last_line_without_the_error_prefix() {
        let stderr =
            b"bash: cannot set terminal process group (1): Inappropriate ioctl for device\n\
            bash: no job control in this shell\n\
            Error: could not find the claude binary: install Claude Code\n\n";
        assert_eq!(
            last_line(stderr).as_deref(),
            Some("could not find the claude binary: install Claude Code")
        );
        assert_eq!(last_line(b"  \n\n"), None);
    }

    /// **A launch's last line is its own**: what an earlier launch into the same folder wrote to `host.log`,
    /// before the length the log had at this launch, is never read as this launch's.
    #[test]
    fn a_launchs_last_line_is_read_only_past_the_logs_length_at_its_launch() {
        use std::io::Write as _;
        let dir = std::env::temp_dir().join(format!("ccll.{}", protocol::uid::new().unwrap()));
        std::fs::create_dir(&dir).unwrap();
        let log = dir.join("host.log");
        std::fs::write(&log, "an earlier launch's last words\n").unwrap();
        let since = std::fs::metadata(&log).unwrap().len();
        assert_eq!(
            launch_last_line(&dir, since),
            None,
            "this launch wrote nothing"
        );
        std::fs::OpenOptions::new()
            .append(true)
            .open(&log)
            .unwrap()
            .write_all(
                b"No conversation found with session ID: 0b6c5a3e-6a2f-4d0e-9a51-2f1f0c1d7e44\n",
            )
            .unwrap();
        assert_eq!(
            launch_last_line(&dir, since).as_deref(),
            Some("No conversation found with session ID: 0b6c5a3e-6a2f-4d0e-9a51-2f1f0c1d7e44")
        );
        assert_eq!(
            launch_last_line(&dir, since + 1_000),
            None,
            "a length past the log's end reads nothing"
        );
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// **A double tap starts one session**: the second ask waits for the first
    /// and gets its answer.
    #[tokio::test]
    async fn the_same_request_id_starts_one_session() {
        let rig = counting("once");
        let starts = Starts::default();
        let path = rig.project();
        let (first, second) = tokio::join!(
            starts.once("r1", rig.start(&path, None)),
            starts.once("r1", rig.start(&path, None)),
        );
        let again = starts.once("r1", rig.start(&path, None)).await;
        assert_eq!(first, second);
        assert_eq!(first, again);
        assert!(reached(&first), "{first:?}");
        assert_eq!(rig.runs(), 1);
    }

    /// A rig whose starts reach their stand-ins.
    fn counting(tag: &str) -> Rig {
        Rig::new(tag, "exit 1")
    }

    /// **An Antigravity start asks no folder question** (row 5, the owner's ruling): agy has no folder trust, and its
    /// mode governs what it may do unasked, so a question whose answer changes nothing is not asked. Its start in a
    /// folder no one has answered for reaches its host and keeps no answer; a Claude start there is still asked.
    #[tokio::test]
    async fn an_antigravity_start_asks_no_folder_question() {
        let rig = counting("agy-trust");
        let path = rig.project();
        let real = std::fs::canonicalize(&rig.project)
            .unwrap()
            .display()
            .to_string();
        let agy = rig
            .start_as(AgentKind::ANTIGRAVITY, &path, "fix the tests", None, None)
            .await;
        assert!(reached(&agy), "{agy:?}");
        assert_eq!(
            rig.db.folder_trust(real.clone()).await.unwrap(),
            None,
            "no answer kept"
        );
        assert_eq!(
            rig.start_answering(&path, None).await,
            StartSessionResult::NeedsTrust { path: real }
        );
    }

    #[tokio::test]
    async fn an_explicit_not_trusted_start_for_a_no_trust_question_agent_is_never_escalated() {
        let rig = counting("agy-not-trusted");
        let path = rig.project();
        let started = rig
            .start_request(
                "r-not-trusted",
                AgentKind::ANTIGRAVITY,
                &path,
                "fix the tests",
                None,
                Some(Trust::NotTrusted),
            )
            .await;
        assert!(reached(&started), "{started:?}");
        let run = rig
            .db
            .hosted_run_for_request("r-not-trusted".into())
            .await
            .unwrap()
            .expect("hosted run row recorded");
        let linked = rig
            .db
            .hosted_link(run.session_uid)
            .await
            .unwrap()
            .expect("hosted link row recorded");
        let start_json = linked.start.expect("start line recorded");
        let protocol::host::ToHost::Start { options, .. } =
            serde_json::from_str::<protocol::host::ToHost>(&start_json).unwrap()
        else {
            panic!("expected ToHost::Start: {start_json}");
        };
        assert_eq!(
            options.trust,
            Trust::NotTrusted,
            "explicit Trust::NotTrusted must never be escalated to Trusted"
        );
    }

    /// **A folder is asked about once.** The first start there, with no answer,
    /// is answered `needs_trust` with the folder's real path, and runs nothing. A
    /// start that answers runs and keeps the answer; a later one without an answer
    /// runs on it. Forgetting it asks again.
    #[tokio::test]
    async fn a_folder_is_asked_about_once_and_again_once_forgotten() {
        let rig = counting("trust");
        let path = rig.project();
        let real = std::fs::canonicalize(&rig.project)
            .unwrap()
            .display()
            .to_string();
        let asked = StartSessionResult::NeedsTrust { path: real.clone() };
        assert_eq!(rig.start_answering(&path, None).await, asked);
        assert_eq!(rig.runs(), 0, "an unanswered start runs nothing");

        let answered = rig.start_answering(&path, Some(Trust::NotTrusted)).await;
        assert!(reached(&answered), "{answered:?}");
        assert_eq!(
            rig.db.folder_trust(real.clone()).await.unwrap(),
            Some(Trust::NotTrusted)
        );
        let later = rig.start_answering(&path, None).await;
        assert!(reached(&later), "{later:?}");
        assert_eq!(rig.runs(), 2);

        assert!(rig.db.forget_folder_trust(real.clone()).await.unwrap());
        assert_eq!(rig.start_answering(&path, None).await, asked);
        assert_eq!(rig.runs(), 2, "asked again, and nothing ran");
    }

    /// **The folder question comes before the claude check.** A folder nobody has
    /// answered for runs nothing at all, not even the check of its claude, which runs
    /// processes in the person's login shell. Once it is answered, the check runs and
    /// its refusal is the start's answer, so the check is never skipped either.
    #[tokio::test]
    async fn the_folder_question_comes_before_the_claude_check() {
        let rig = counting("trust-order");
        std::fs::write(
            rig.claude.with_extension("auth"),
            "{\n  \"loggedIn\": false\n}\n",
        )
        .unwrap();
        std::fs::write(rig.claude.with_extension("auth_exit"), "1").unwrap();
        let path = rig.project();
        let asked = rig.start_answering(&path, None).await;
        assert!(
            matches!(asked, StartSessionResult::NeedsTrust { .. }),
            "{asked:?}"
        );
        assert!(
            !rig.claude.with_extension("argv").exists(),
            "the claude was checked before the folder was answered for"
        );
        let answered = rig.start_answering(&path, Some(Trust::Trusted)).await;
        assert!(
            matches!(&answered, StartSessionResult::Failed { detail, .. } if detail.contains("isn’t signed in")),
            "{answered:?}"
        );
        assert_eq!(rig.runs(), 0, "a signed-out claude's start ran");
    }

    /// **A folder reached through a symlink is the same folder**: the answer given
    /// through the link is kept under the real path and found from it.
    #[tokio::test]
    async fn a_folder_reached_through_a_symlink_has_its_one_answer() {
        let rig = counting("trust-link");
        let link = rig.root.join("link to my app");
        std::os::unix::fs::symlink(&rig.project, &link).unwrap();
        let through_link = rig
            .start_answering(&link.display().to_string(), Some(Trust::Trusted))
            .await;
        assert!(reached(&through_link), "{through_link:?}");
        let direct = rig.start_answering(&rig.project(), None).await;
        assert!(reached(&direct), "{direct:?}");
        let kept = rig.db.folder_trusts().await.unwrap();
        let real = std::fs::canonicalize(&rig.project).unwrap();
        assert_eq!(kept.len(), 1, "{kept:?}");
        assert_eq!(kept[0].path, real.display().to_string());
        assert_eq!(kept[0].trust, Trust::Trusted);
    }

    /// **The answered start is a request of its own.** The asking request keeps its
    /// `needs_trust`; the answering one starts once, and asked again starts nothing
    /// new.
    #[tokio::test]
    async fn the_answered_start_is_a_request_of_its_own() {
        let rig = counting("trust-ids");
        let starts = Starts::default();
        let path = rig.project();
        let asked = starts.once("r1", rig.start_answering(&path, None)).await;
        assert!(
            matches!(asked, StartSessionResult::NeedsTrust { .. }),
            "{asked:?}"
        );
        let answered = starts
            .once("r2", rig.start_answering(&path, Some(Trust::Trusted)))
            .await;
        assert!(reached(&answered), "{answered:?}");
        assert_eq!(
            starts
                .once("r1", rig.start_answering(&path, Some(Trust::Trusted)))
                .await,
            asked
        );
        assert_eq!(
            starts
                .once("r2", rig.start_answering(&path, Some(Trust::Trusted)))
                .await,
            answered
        );
        assert_eq!(rig.runs(), 1);
    }

    /// **Each failure says which one it is**, and none of them runs anything.
    #[tokio::test]
    async fn a_failed_start_says_why() {
        let reason = |result: StartSessionResult| match result {
            StartSessionResult::Failed { reason, detail } => (reason, detail),
            other => panic!("expected a failure, got {other:?}"),
        };

        let rig = recording("relative");
        assert_eq!(
            reason(rig.start("my app", None).await),
            (
                StartFailure::LaunchFailed,
                "\"my app\" is not an absolute path".into()
            )
        );
        let file = rig.root.join("notes.txt");
        std::fs::write(&file, "").unwrap();
        let (why, _) = reason(rig.start(&file.display().to_string(), None).await);
        assert_eq!(why, StartFailure::FolderMissing);

        let long = "x".repeat(protocol::ws::MAX_COMPOSE_BYTES + 1);
        assert_eq!(
            reason(rig.start(&rig.project(), Some(&long)).await),
            (
                StartFailure::LaunchFailed,
                "the first message is longer than 8 KiB".into()
            )
        );

        std::fs::remove_dir_all(&rig.project).unwrap();
        let (why, _) = reason(rig.start(&rig.project(), None).await);
        assert_eq!(why, StartFailure::FolderMissing);
        assert_eq!(rig.runs(), 0, "a refused start runs nothing");
    }

    /// A folder that exists but cannot be reached is refused in the system's
    /// words, not called missing; one behind a file is still missing.
    #[tokio::test]
    async fn a_start_in_a_folder_it_cannot_reach_says_why() {
        use std::os::unix::fs::PermissionsExt;
        let rig = recording("unreachable");
        let locked = rig.root.join("locked");
        let inside = locked.join("app");
        std::fs::create_dir_all(&inside).unwrap();
        std::fs::set_permissions(&locked, PermissionsExt::from_mode(0o000)).unwrap();
        let result = rig.start(&inside.display().to_string(), None).await;
        std::fs::set_permissions(&locked, PermissionsExt::from_mode(0o755)).unwrap();
        assert_eq!(
            refusal(result),
            format!("{}: Permission denied", inside.display())
        );
        let file = rig.root.join("plain");
        std::fs::write(&file, "").unwrap();
        let behind_a_file = file.join("app").display().to_string();
        assert!(matches!(
            rig.start(&behind_a_file, None).await,
            StartSessionResult::Failed {
                reason: StartFailure::FolderMissing,
                ..
            }
        ));
        assert_eq!(rig.runs(), 0, "a refused start runs nothing");
    }

    /// A rig whose project is a repository ([`Rig::make_repository`]).
    fn recording(tag: &str) -> Rig {
        let rig = counting(tag);
        rig.make_repository();
        rig
    }

    fn refusal(result: StartSessionResult) -> String {
        match result {
            StartSessionResult::Failed {
                reason: StartFailure::LaunchFailed,
                detail,
            } => detail,
            other => panic!("expected launch_failed, got {other:?}"),
        }
    }

    /// **An existing worktree is started in as it is**: the run is recorded there, and
    /// git is not written to.
    #[tokio::test]
    async fn an_existing_worktree_is_started_in_as_it_is() {
        let rig = recording("existing");
        let existing = rig.worktree_on("wt/existing").await.path;
        let listed = git(&rig.project, &["worktree", "list", "--porcelain"]);
        let before = rig.main_state();

        let worktree = StartWorktree::Existing {
            path: existing.clone(),
        };
        let trust = Some(Trust::Trusted);
        let result = rig
            .start_request(
                "existing",
                AgentKind::Codex,
                &rig.project(),
                "fix the tests",
                Some(&worktree),
                trust,
            )
            .await;
        assert!(reached(&result), "{result:?}");
        assert_eq!(rig.run_cwd("existing").await, existing);
        assert_eq!(
            git(&rig.project, &["worktree", "list", "--porcelain"]),
            listed
        );
        assert_eq!(rig.main_state(), before);

        let gone = rig.worktree_on("wt/gone").await.path;
        let elsewhere = rig.root.display().to_string();
        for (path, says) in [
            (gone, "no longer exists"),
            (elsewhere, "is not a worktree of this repository"),
        ] {
            let detail = refusal(
                rig.start_in(
                    &rig.project(),
                    AgentKind::Claude,
                    StartWorktree::Existing { path },
                )
                .await,
            );
            assert!(detail.contains(says), "{detail}");
        }
        assert_eq!(rig.runs(), 1, "a refused start runs nothing");
    }

    /// **A branch gets a worktree of its own, on that branch, in Claude Code's
    /// layout**, its name reaching git as it is, and the main folder is untouched.
    #[tokio::test]
    async fn a_branch_gets_its_own_worktree_and_the_main_folder_stays_as_it_was() {
        let rig = recording("branch");
        let main = rig.main();
        let before = rig.main_state();

        for branch in BRANCHES {
            let result = rig
                .start_in(
                    &rig.project(),
                    AgentKind::Claude,
                    StartWorktree::Branch {
                        branch: branch.into(),
                    },
                )
                .await;
            let folder = Path::new(&main)
                .join(".claude/worktrees")
                .join(branch.replace('/', "+"));
            assert!(reached(&result), "{result:?}");
            assert_eq!(git(&folder, &["symbolic-ref", "--short", "HEAD"]), branch);
            assert_eq!(rig.host_cwd(), folder.canonicalize().unwrap());
        }
        let pwned = std::process::Command::new("find")
            .arg(&rig.root)
            .args(["-name", "PWNED"])
            .output()
            .unwrap();
        assert!(pwned.stdout.is_empty(), "nothing in a branch name may run");
        assert_eq!(rig.main_state(), before);

        for (branch, says) in [
            ("wt/existing", "already checked out"),
            ("wt/gone", "already checked out"),
            ("main", "already checked out"),
            ("no-such-branch", "is not a local branch"),
        ] {
            let detail = refusal(
                rig.start_in(
                    &rig.project(),
                    AgentKind::Codex,
                    StartWorktree::Branch {
                        branch: branch.into(),
                    },
                )
                .await,
            );
            assert!(detail.contains(says), "{branch}: {detail}");
        }
        assert_eq!(rig.runs(), BRANCHES.len());
    }

    /// **A new Codex worktree is made where Claude Code makes one, on a branch named
    /// as typed**, from the commit of the folder it was asked in: here a linked
    /// worktree one commit ahead of main. A second one by the same name goes to the next
    /// name, its branch being there by then.
    #[tokio::test]
    async fn a_new_codex_worktree_starts_from_the_folder_it_is_asked_in() {
        let rig = recording("new-codex");
        let existing = rig.worktree_on("wt/existing").await.path;
        let main = rig.main();
        let ahead = git(Path::new(&existing), &["rev-parse", "HEAD"]);
        assert_ne!(ahead, git(&rig.project, &["rev-parse", "main"]));

        let new = || StartWorktree::New {
            name: "fix/login".into(),
        };
        let trust = Some(Trust::Trusted);
        let result = rig
            .start_request(
                "new",
                AgentKind::Codex,
                &existing,
                "fix it",
                Some(&new()),
                trust,
            )
            .await;
        let folder = Path::new(&main).join(".claude/worktrees/fix+login");
        assert!(reached(&result), "{result:?}");
        assert_eq!(rig.run_cwd("new").await, folder.display().to_string());
        // The listing says the run is in a worktree of its own (its folder and branch kept when it ends).
        let listed = serde_json::to_value(rig.daemon.sessions().await.unwrap()).unwrap();
        let run = listed
            .as_array()
            .unwrap()
            .iter()
            .find(|run| run["cwd"] == folder.display().to_string())
            .cloned()
            .unwrap();
        assert_eq!(run["in_worktree"], true, "{run}");
        // Its repository is read at its start, before any turn ends: the main checkout.
        let mut repo = serde_json::Value::Null;
        for _ in 0..200 {
            let listed = serde_json::to_value(rig.daemon.sessions().await.unwrap()).unwrap();
            repo = listed
                .as_array()
                .unwrap()
                .iter()
                .find(|run| run["cwd"] == folder.display().to_string())
                .map(|run| run["repo"].clone())
                .unwrap();
            if !repo.is_null() {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        }
        assert_eq!(repo["main_path"], main.as_str(), "{repo}");
        assert_eq!(
            git(&folder, &["symbolic-ref", "--short", "HEAD"]),
            "fix/login"
        );
        assert_eq!(git(&folder, &["rev-parse", "HEAD"]), ahead);

        // The same name again: its branch is there now, so the next start goes to the next name.
        let again = rig.start_in(&existing, AgentKind::Codex, new()).await;
        assert!(reached(&again), "{again:?}");
        let next = Path::new(&main).join(".claude/worktrees/fix+login-2");
        assert_eq!(
            git(&next, &["symbolic-ref", "--short", "HEAD"]),
            "fix/login-2"
        );
        assert_eq!(rig.runs(), 2);
    }

    /// **A repeated Codex start on a branch finds its run and makes no second worktree**:
    /// the request id is looked up in the store before the place, so the repeat is the
    /// run's own answer, not git's refusal of a branch checked out already.
    #[tokio::test]
    async fn a_repeated_codex_start_on_a_branch_finds_its_run() {
        let rig = recording("repeat-branch");
        let branch = StartWorktree::Branch {
            branch: "feature/search".into(),
        };
        let (project, trust) = (rig.project(), Some(Trust::Trusted));
        let start = || {
            rig.start_request(
                "r-branch",
                AgentKind::Codex,
                &project,
                "fix it",
                Some(&branch),
                trust,
            )
        };
        let first = start().await;
        assert!(reached(&first), "{first:?}");
        let again = start().await;
        assert_eq!(
            again,
            failed(StartFailure::LaunchFailed, "did not start".into())
        );
        assert_eq!(rig.runs(), 1);
    }

    /// **A Codex start with no `codeconnect` to run its mail server is refused before its
    /// row**, with nothing launched.
    #[tokio::test]
    async fn a_codex_start_with_no_codeconnect_is_refused_before_its_row() {
        let rig = counting("no-codeconnect");
        let result = codex_start(
            &rig.daemon,
            Err("no codeconnect here".into()),
            &rig.root,
            "r-no-cc",
            &rig.project(),
            "fix it",
            None,
            None,
            &rig.env,
            None,
            Some(Trust::Trusted),
            crate::uploads::Pending::default(),
            None,
        )
        .await;
        assert_eq!(
            result,
            failed(StartFailure::LaunchFailed, "no codeconnect here".into())
        );
        assert_eq!(
            rig.db
                .hosted_run_for_request("r-no-cc".into())
                .await
                .unwrap(),
            None
        );
        assert_eq!(rig.runs(), 0);
    }

    /// **A Codex start's check and its launch see one environment**, the start's own:
    /// the codex check's `--version` and the launched codex run with the same HOME, PATH
    /// and session variables, and a variable only the start's environment has.
    #[tokio::test]
    async fn a_codex_start_checks_and_launches_from_one_environment() {
        let mut rig = counting("codex-env");
        rig.env.insert("X2_MARKER".into(), "x2-env-marker".into());
        let result = rig
            .start_as(
                AgentKind::Codex,
                &rig.project(),
                "fix it",
                None,
                Some(Trust::Trusted),
            )
            .await;
        assert!(reached(&result), "{result:?}");
        let seen = std::fs::read_to_string(rig.root.join("stand-in-codex.env")).unwrap();
        let lines: Vec<&str> = seen.lines().collect();
        assert_eq!(
            lines.len(),
            4,
            "the check, its `login status` and its ask for the models, and the launch: {seen}"
        );
        assert!(lines.iter().all(|line| *line == lines[0]), "{seen}");
        assert!(lines[0].ends_with("X2_MARKER=x2-env-marker"), "{seen}");
    }

    /// **A Codex start whose ask for the models never answers still starts**, within the
    /// ask's own bound and with no models kept, its run offering its modes alone, as a
    /// start did before it asked.
    #[tokio::test]
    async fn a_codex_start_whose_ask_never_answers_still_starts() {
        let rig = counting("codex-ask-hangs");
        let codex = rig.root.join("stand-in-codex");
        std::fs::write(
            &codex,
            format!(
                "#!/bin/sh\ncase \"$*\" in\n--version) echo 'codex-cli 0.167.0' ;;\n\
             \"login status\") exit 0 ;;\napp-server) exec sleep 60 ;;\n\
             *) echo run >> \"$0.runs\"; echo '{CODEX_SAYS}'; exit 1 ;;\nesac\n"
            ),
        )
        .unwrap();
        let started = std::time::Instant::now();
        let result = rig
            .start_request(
                "r-hangs",
                AgentKind::Codex,
                &rig.project(),
                "fix it",
                None,
                Some(Trust::Trusted),
            )
            .await;
        let took = started.elapsed();
        assert!(reached(&result), "{result:?}");
        assert!(
            took < PROBE_TIMEOUT + Duration::from_secs(5),
            "took {took:?}"
        );
        assert_eq!(rig.runs(), 1, "the run was launched");
        let run = rig
            .db
            .hosted_run_for_request("r-hangs".into())
            .await
            .unwrap()
            .expect("the start's run");
        assert_eq!(
            rig.db.hosted_models(run.session_uid).await.unwrap(),
            Some(Vec::new())
        );
    }

    /// **A Codex start with no list before it offers the models Codex lists** (97, 11-18):
    /// with no answer kept since ccd started, the start asks this codex as a list asks it,
    /// so the run keeps Codex's models for its settings menu, whoever asked first; a second
    /// start takes the signed-in answer kept, and asks nothing more.
    #[tokio::test]
    async fn a_codex_start_with_no_list_before_it_keeps_the_models_codex_lists() {
        let rig = counting("codex-no-list");
        let codex = rig.root.join("stand-in-codex");
        std::fs::write(
            &codex,
            "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$0.asks\"\ncase \"$*\" in\n\
             --version) echo 'codex-cli 0.167.0' ;;\n\"login status\") exit 0 ;;\n\
             app-server*) cat \"$0.codex\"; exec sleep 60 ;;\n*) exit 1 ;;\nesac\n",
        )
        .unwrap();
        let models_only: String = CODEX_API_KEY
            .lines()
            .filter(|line| !line.contains(r#""id":3"#))
            .map(|line| format!("{line}\n"))
            .collect();
        codex_says(&codex, "codex", &models_only);
        async fn kept(rig: &Rig, request_id: &str) -> Option<Vec<serde_json::Value>> {
            let run = rig
                .db
                .hosted_run_for_request(request_id.into())
                .await
                .unwrap()
                .expect("the start's run");
            rig.db.hosted_models(run.session_uid).await.unwrap()
        }
        let (project, trust) = (rig.project(), Some(Trust::Trusted));
        rig.start_request("r-first", AgentKind::Codex, &project, "fix it", None, trust)
            .await;
        let first = kept(&rig, "r-first").await.expect("the run keeps models");
        assert_eq!(first.len(), 9, "Codex's listed models: {first:?}");
        let menus = crate::codex_host::menus(&first);
        assert_eq!(menus.models[0].value, "gpt-6.1-sol");
        assert_eq!(menus.models[0].label, "GPT-6.1-Sol");
        assert!(!menus.models[0].efforts.is_empty());
        let asked = codex_runs(&codex);
        assert_eq!(
            asked.lines().filter(|line| *line == "app-server").count(),
            1,
            "{asked}"
        );

        rig.start_request(
            "r-second",
            AgentKind::Codex,
            &project,
            "fix it",
            None,
            trust,
        )
        .await;
        assert_eq!(kept(&rig, "r-second").await, Some(first));
        let again = codex_runs(&codex);
        assert_eq!(
            again.lines().filter(|line| *line == "app-server").count(),
            1,
            "the kept signed-in answer is taken, nothing asked: {again}"
        );
        assert_eq!(
            again.lines().filter(|line| *line == "login status").count(),
            1,
            "{again}"
        );
    }

    /// The `-c projects=` list the stand-in codex was last launched with.
    fn launched_projects(rig: &Rig) -> String {
        rig.codex_argv()
            .into_iter()
            .find(|arg| arg.starts_with("projects="))
            .expect("the launch names its trust list")
    }

    /// **XT G1: a Codex start launches its folders at the person's answer**, given or
    /// kept: `trusted` given, then kept, then `not_trusted` given.
    #[tokio::test]
    async fn a_codex_start_launches_its_folders_at_the_folder_answer() {
        let rig = counting("codex-trust");
        let mut launched = Vec::new();
        for trust in [Some(Trust::Trusted), None, Some(Trust::NotTrusted)] {
            let result = rig
                .start_as(AgentKind::Codex, &rig.project(), "fix it", None, trust)
                .await;
            assert!(reached(&result), "{trust:?}: {result:?}");
            launched.push(launched_projects(&rig));
        }
        let real = std::fs::canonicalize(&rig.project)
            .unwrap()
            .display()
            .to_string();
        let list =
            |level: &str| format!(r#"projects={{ "{real}" = {{ trust_level = "{level}" }} }}"#);
        assert_eq!(
            launched,
            [list("trusted"), list("trusted"), list("untrusted")]
        );
    }

    /// **XT G2: a Codex run in a worktree with its own `not_trusted` answer runs untrusted**
    /// though its start folder is trusted; with no answer of its own it runs trusted.
    #[tokio::test]
    async fn a_codex_worktree_with_its_own_not_trusted_answer_runs_untrusted() {
        let rig = recording("codex-worktree-trust");
        let existing = rig.worktree_on("wt/existing").await.path;
        let worktree = StartWorktree::Existing {
            path: existing.clone(),
        };
        let project = rig.project();
        let start = || {
            rig.start_as(
                AgentKind::Codex,
                &project,
                "fix it",
                Some(&worktree),
                Some(Trust::Trusted),
            )
        };
        assert!(reached(&start().await));
        let own_none = launched_projects(&rig);
        let real = std::fs::canonicalize(&existing).unwrap();
        rig.db
            .set_folder_trust(real.to_string_lossy().into_owned(), Trust::NotTrusted)
            .await
            .unwrap();
        assert!(reached(&start().await));
        let own_declined = launched_projects(&rig);
        assert!(
            own_none.contains(r#"trust_level = "trusted""#) && !own_none.contains("untrusted"),
            "{own_none}"
        );
        assert!(
            own_declined.contains(r#"trust_level = "untrusted""#)
                && !own_declined.contains(r#"trust_level = "trusted""#),
            "{own_declined}"
        );
    }

    /// **A new Antigravity worktree is made as a Codex one is** (S3, row 6): agy has no worktree flag of its own, so
    /// ccd makes it, where Claude Code makes one, on a branch named as typed, and the run starts in it.
    #[tokio::test]
    async fn a_new_antigravity_worktree_is_made_as_a_codex_one_is() {
        let rig = recording("new-agy");
        let main = rig.main();
        let result = rig
            .start_in(
                &rig.project(),
                AgentKind::ANTIGRAVITY,
                StartWorktree::New {
                    name: "fix/agy".into(),
                },
            )
            .await;
        assert!(reached(&result), "{result:?}");
        let folder = Path::new(&main).join(".claude/worktrees/fix+agy");
        assert_eq!(rig.host_cwd(), folder.canonicalize().unwrap());
        assert_eq!(
            git(&folder, &["symbolic-ref", "--short", "HEAD"]),
            "fix/agy"
        );
    }

    /// The project's post-checkout hook and, set in its own config, a `core.fsmonitor` program:
    /// each leaves `<root>/hook-ran` when git runs it.
    fn arm_checkout_hook(rig: &Rig) -> PathBuf {
        let marker = rig.root.join("hook-ran");
        let script = format!("#!/bin/sh\ntouch '{}'\n", marker.display());
        let hook = rig.project.join(".git/hooks/post-checkout");
        let monitor = rig.root.join("fsmonitor");
        for program in [&hook, &monitor] {
            std::fs::write(program, &script).unwrap();
            std::fs::set_permissions(program, std::os::unix::fs::PermissionsExt::from_mode(0o755))
                .unwrap();
        }
        git(
            &rig.project,
            &["config", "core.fsmonitor", monitor.to_str().unwrap()],
        );
        marker
    }

    /// **A folder answered not trusted runs none of its repository's hooks** when ccd makes a new worktree in it
    /// (screen 35: "the agent starts with nothing from the folder"); a trusted one runs them, as git-lfs needs.
    #[tokio::test]
    async fn a_new_codex_worktree_runs_the_repositorys_hooks_only_when_trusted() {
        for (trust, runs) in [(Trust::NotTrusted, false), (Trust::Trusted, true)] {
            let rig = recording(&format!("hooks-codex-{trust:?}"));
            let marker = arm_checkout_hook(&rig);
            let result = rig
                .start_as(
                    AgentKind::Codex,
                    &rig.project(),
                    "fix the tests",
                    Some(&StartWorktree::New {
                        name: "fix-the-tests".into(),
                    }),
                    Some(trust),
                )
                .await;
            assert!(reached(&result), "{trust:?}: {result:?}");
            assert_eq!(marker.exists(), runs, "{trust:?}: the hook ran");
        }
    }

    /// **Antigravity, which asks no folder question, runs no hooks in a folder answered not trusted** (kept from
    /// another agent's start); otherwise its repository's hooks run.
    #[tokio::test]
    async fn a_new_antigravity_worktree_runs_no_hooks_in_a_folder_answered_not_trusted() {
        for (kept, runs) in [(Some(Trust::NotTrusted), false), (None, true)] {
            let rig = recording(&format!("hooks-agy-{kept:?}"));
            let marker = arm_checkout_hook(&rig);
            if let Some(kept) = kept {
                let real = rig.project.canonicalize().unwrap().display().to_string();
                rig.db.set_folder_trust(real, kept).await.unwrap();
            }
            let result = rig
                .start_in(
                    &rig.project(),
                    AgentKind::ANTIGRAVITY,
                    StartWorktree::New {
                        name: "fix-the-tests".into(),
                    },
                )
                .await;
            assert!(reached(&result), "{kept:?}: {result:?}");
            assert_eq!(marker.exists(), runs, "{kept:?}: the hook ran");
        }
    }

    /// **A new worktree's name the repository has is not reused**: a branch of that name, however many newer branches
    /// stand before it (the app is listed only the newest 100), and the run goes in `<name>-2`.
    #[tokio::test]
    async fn a_new_codex_worktree_named_as_a_branch_the_app_was_not_listed_goes_to_the_next_name() {
        let rig = recording("taken-codex");
        git(&rig.project, &["branch", "fix-the-tests"]);
        for i in 0..100 {
            git(&rig.project, &["branch", &format!("newer-{i}")]);
        }
        let main = rig.main();
        let result = rig
            .start_in(
                &rig.project(),
                AgentKind::Codex,
                StartWorktree::New {
                    name: "fix-the-tests".into(),
                },
            )
            .await;
        assert!(reached(&result), "{result:?}");
        let folder = Path::new(&main).join(".claude/worktrees/fix-the-tests-2");
        assert_eq!(
            git(&folder, &["symbolic-ref", "--short", "HEAD"]),
            "fix-the-tests-2"
        );
    }

    /// **A new worktree whose folder is already there goes to the next name**, as Claude Code would reopen it.
    #[tokio::test]
    async fn a_new_antigravity_worktree_whose_folder_is_there_goes_to_the_next_name() {
        let rig = recording("taken-agy");
        let main = rig.main();
        let there = Path::new(&main).join(".claude/worktrees/fix-the-tests");
        std::fs::create_dir_all(&there).unwrap();
        std::fs::write(there.join("notes.txt"), "kept").unwrap();
        let result = rig
            .start_in(
                &rig.project(),
                AgentKind::ANTIGRAVITY,
                StartWorktree::New {
                    name: "fix-the-tests".into(),
                },
            )
            .await;
        assert!(reached(&result), "{result:?}");
        let folder = Path::new(&main).join(".claude/worktrees/fix-the-tests-2");
        assert_eq!(rig.host_cwd(), folder.canonicalize().unwrap());
    }

    /// **The next free name, by each agent's branch**: Claude Code's `worktree-<name>` (each `/` written `+`), the
    /// others' `<name>`; a branch
    /// path clashing either way (`fix` beside `fix/x`); a name under a branch no number frees (`fix/x` under `fix`) is
    /// refused in git's words.
    #[test]
    fn a_new_worktree_takes_the_next_name_no_branch_or_folder_has() {
        let main = std::env::temp_dir().join(format!("free-names-{}", std::process::id()));
        let main = main.display().to_string();
        let branches = |names: &[&str]| {
            names
                .iter()
                .map(|name| name.to_string())
                .collect::<Vec<_>>()
        };
        let free = |name: &str, agent: AgentKind, names: &[&str]| {
            free_worktree_name(name, &agent, &branches(names), &main)
        };
        assert_eq!(free("fix", AgentKind::Codex, &[]), Ok("fix".into()));
        assert_eq!(free("fix", AgentKind::Claude, &["fix"]), Ok("fix".into()));
        assert_eq!(
            free(
                "fix",
                AgentKind::Claude,
                &["worktree-fix", "worktree-fix-2"]
            ),
            Ok("fix-3".into())
        );
        assert_eq!(
            free("fix", AgentKind::Codex, &["worktree-fix", "fix"]),
            Ok("fix-2".into())
        );
        assert_eq!(
            free("fix", AgentKind::Codex, &["fix/x"]),
            Ok("fix-2".into())
        );
        assert_eq!(
            free("fix", AgentKind::ANTIGRAVITY, &["fix/x/y", "fix-2"]),
            Ok("fix-3".into())
        );
        assert_eq!(
            free("fix/x", AgentKind::Codex, &["fix"]),
            Err("a branch named fix already exists, so fix/x can't be made".into())
        );
        // Claude Code writes each "/" of the name as "+" in its branch, as in its folder.
        assert_eq!(
            free("fix/login", AgentKind::Claude, &["worktree-fix+login"]),
            Ok("fix/login-2".into())
        );
        assert_eq!(
            free("fix/login", AgentKind::Claude, &["worktree-fix"]),
            Ok("fix/login".into())
        );
    }

    /// **A new Claude worktree is Claude's own to make**: the run starts in the folder
    /// it was asked in, and the daemon makes nothing.
    #[tokio::test]
    async fn a_new_claude_worktree_is_left_to_claude() {
        let rig = recording("new-claude");
        let before = rig.main_state();
        let result = rig
            .start_in(
                &rig.project(),
                AgentKind::Claude,
                StartWorktree::New {
                    name: "-fix/login".into(),
                },
            )
            .await;
        assert!(reached(&result), "{result:?}");
        assert_eq!(rig.host_cwd(), rig.project.canonicalize().unwrap());
        assert!(!Path::new(&rig.main()).join(".claude").exists());
        assert_eq!(rig.main_state(), before);
    }

    /// **A name Claude Code would refuse is refused before anything runs**, for
    /// both agents.
    #[tokio::test]
    async fn a_worktree_name_claude_would_refuse_is_refused_before_anything_runs() {
        let rig = recording("names");
        let branches = git(&rig.project, &["branch", "--list"]);
        let too_long = "x".repeat(MAX_WORKTREE_NAME_BYTES + 1);
        for name in [
            "semi;",
            "has space",
            "ünï",
            "..",
            "a//b",
            "a/./b",
            "",
            "trailing/",
            too_long.as_str(),
        ] {
            for agent in [AgentKind::Claude, AgentKind::Codex] {
                let detail = refusal(
                    rig.start_in(
                        &rig.project(),
                        agent,
                        StartWorktree::New { name: name.into() },
                    )
                    .await,
                );
                assert!(
                    detail.contains("is not a valid worktree name"),
                    "{name:?}: {detail}"
                );
            }
        }
        assert!(check_worktree_name(&"x".repeat(MAX_WORKTREE_NAME_BYTES)).is_ok());
        assert_eq!(rig.runs(), 0);
        assert!(!Path::new(&rig.main()).join(".claude").exists());
        assert_eq!(git(&rig.project, &["branch", "--list"]), branches);
    }

    /// **Git's refusal reads as git's reason, never its hint**: a name ccd lets through but git refuses as a branch
    /// fails with git's `fatal:` line, not the `hint:` lines git prints after it, coloured or not.
    #[tokio::test]
    async fn a_worktree_git_refuses_fails_with_gits_reason_not_its_hint() {
        let rig = recording("git-refuses");
        git(&rig.project, &["config", "color.ui", "always"]);
        let detail = refusal(
            rig.start_in(
                &rig.project(),
                AgentKind::Codex,
                StartWorktree::New {
                    name: "release.lock".into(),
                },
            )
            .await,
        );
        assert_eq!(detail, "fatal: 'release.lock' is not a valid branch name");
        assert_eq!(rig.runs(), 0);
    }

    /// **Outside a repository there is no worktree to pick**, and it says so.
    #[tokio::test]
    async fn a_folder_outside_a_repository_has_no_worktrees() {
        let rig = counting("plain");
        let detail = refusal(
            rig.start_in(
                &rig.project(),
                AgentKind::Claude,
                StartWorktree::Branch {
                    branch: "main".into(),
                },
            )
            .await,
        );
        assert!(detail.contains("is not in a git repository"), "{detail}");
    }

    /// The folder the listing and creation tests browse, as the phone would find a
    /// real one: folders with awkward names, a hidden one, symlinks to a folder, to
    /// nothing and to a file, a file, a folder nobody may read, one with more
    /// folders than a listing holds, and an empty one to make folders in.
    struct Browse {
        root: PathBuf,
    }

    impl Browse {
        const FOLDERS: [&'static str; 11] = [
            "a",
            "B",
            "10",
            "2",
            ".hidden",
            "ünï ☕",
            "semi;",
            "-dash",
            "$(touch PWNED)",
            "new\nline",
            "new",
        ];

        fn new(tag: &str) -> Browse {
            let root = std::env::temp_dir().join(format!(
                "ccd-browse-{tag}-{}-{}",
                std::process::id(),
                protocol::time::now_unix_ms()
            ));
            for folder in Self::FOLDERS {
                std::fs::create_dir_all(root.join(folder)).unwrap();
            }
            std::os::unix::fs::symlink(root.join("a"), root.join("link")).unwrap();
            std::os::unix::fs::symlink(root.join("nowhere"), root.join("dead")).unwrap();
            std::fs::write(root.join("file.txt"), "").unwrap();
            std::os::unix::fs::symlink(root.join("file.txt"), root.join("flink")).unwrap();
            for index in 0..=protocol::ws::MAX_FOLDER_NAMES {
                std::fs::create_dir_all(root.join("big").join(format!("f{index:05}"))).unwrap();
            }
            let locked = root.join("locked");
            std::fs::create_dir(&locked).unwrap();
            std::fs::set_permissions(&locked, std::os::unix::fs::PermissionsExt::from_mode(0o000))
                .unwrap();
            Browse {
                root: root.canonicalize().unwrap(),
            }
        }

        fn at(&self, name: &str) -> String {
            self.root.join(name).display().to_string()
        }
    }

    impl Drop for Browse {
        fn drop(&mut self) {
            let _ = std::fs::set_permissions(
                self.root.join("locked"),
                std::os::unix::fs::PermissionsExt::from_mode(0o700),
            );
            let _ = std::fs::remove_dir_all(&self.root);
        }
    }

    fn listed(contents: FolderContents) -> (Vec<String>, bool) {
        match contents {
            FolderContents::Listed { folders, truncated } => (folders, truncated),
            other => panic!("expected a listing, got {other:?}"),
        }
    }

    fn unreadable(contents: FolderContents) -> String {
        match contents {
            FolderContents::Unreadable { error } => error,
            other => panic!("expected an error, got {other:?}"),
        }
    }

    /// **A listing is the folders `ls` would show**, symlinks to folders among
    /// them, in byte order, dot names only when asked for, at its real path; and
    /// what cannot be read says so in the words `ls` uses.
    #[test]
    fn a_listing_holds_the_folders_a_terminal_would_see() {
        let browse = Browse::new("list");
        let (path, contents) = list_folder(&browse.at(""), false);
        assert_eq!(path, browse.root.display().to_string());
        let (folders, truncated) = listed(contents);
        assert_eq!(
            folders,
            [
                "$(touch PWNED)",
                "-dash",
                "10",
                "2",
                "B",
                "a",
                "big",
                "link",
                "locked",
                "new",
                "new\nline",
                "semi;",
                "ünï ☕"
            ]
        );
        assert!(!truncated);

        let (_, contents) = list_folder(&browse.at(""), true);
        let (with_hidden, _) = listed(contents);
        let mut expected = folders.clone();
        expected.insert(2, ".hidden".into());
        assert_eq!(with_hidden, expected);

        let (_, contents) = list_folder(&browse.at("big"), false);
        let (big, truncated) = listed(contents);
        assert_eq!(big.len(), protocol::ws::MAX_FOLDER_NAMES);
        assert_eq!(big.first().map(String::as_str), Some("f00000"));
        assert_eq!(big.last().map(String::as_str), Some("f01999"));
        assert!(truncated);

        // Through a symlink, the folder is named by where it really is.
        let (path, _) = list_folder(&browse.at("link"), false);
        assert_eq!(path, browse.at("a"));

        let (path, contents) = list_folder(&browse.at("locked"), false);
        assert_eq!(path, browse.at("locked"));
        assert_eq!(unreadable(contents), "Permission denied");
        let (_, contents) = list_folder(&browse.at("nope"), false);
        assert_eq!(unreadable(contents), "No such file or directory");
        let (_, contents) = list_folder(&browse.at("file.txt"), false);
        assert_eq!(unreadable(contents), "Not a directory");
        let (path, contents) = list_folder("rel/x", false);
        assert_eq!(path, "rel/x");
        assert_eq!(unreadable(contents), "\"rel/x\" is not an absolute path");
    }

    /// The root has a listing of its own, and with no path the home folder is
    /// listed (`answer` fills it in): the phone starts there. The home is a fake
    /// one: a test lists none of the person's folders.
    #[test]
    fn the_root_and_the_home_folder_list() {
        let _home = crate::legacy_credentials::test_support::FakeHome::new("browse");
        let (path, contents) = list_folder("/", false);
        assert_eq!(path, "/");
        assert!(!listed(contents).0.is_empty());
        let home = protocol::home_dir().display().to_string();
        let (path, _) = list_folder(&home, false);
        assert_eq!(
            Path::new(&path),
            protocol::home_dir().canonicalize().unwrap()
        );
    }

    /// A Linux name that is not UTF-8 cannot be named on the wire, so it is left
    /// out and the rest still list (written miss).
    #[cfg(target_os = "linux")]
    #[test]
    fn a_name_that_is_not_utf8_is_left_out() {
        use std::os::unix::ffi::OsStrExt;
        let browse = Browse::new("bytes");
        std::fs::create_dir(browse.root.join(OsStr::from_bytes(b"bad\xff"))).unwrap();
        let (folders, _) = listed(list_folder(&browse.at(""), false).1);
        assert_eq!(folders.len(), 13, "{folders:?}");
    }

    /// **A new folder is one `mkdir`**: the name exactly as given, the mode `mkdir`
    /// gives, and every refusal in `mkdir`'s own words; only a `/` in the name is
    /// refused before the call.
    #[test]
    fn a_new_folder_is_made_as_mkdir_makes_it() {
        let browse = Browse::new("create");
        let parent = browse.at("new");
        for name in ["x", "-x", ".x", "semi;", "ünï ☕", "$(touch PWNED)"] {
            assert_eq!(
                create_folder(&parent, name),
                CreateFolderResult::Created,
                "{name}"
            );
            assert!(browse.root.join("new").join(name).is_dir(), "{name}");
        }
        let made: Vec<String> = std::fs::read_dir(browse.root.join("new"))
            .unwrap()
            .map(|entry| entry.unwrap().file_name().into_string().unwrap())
            .collect();
        assert_eq!(made.len(), 6, "{made:?}");
        assert!(!browse.root.join("new").join("PWNED").exists());

        let by_mkdir = browse.root.join("by-mkdir");
        assert!(std::process::Command::new("mkdir")
            .arg(&by_mkdir)
            .status()
            .unwrap()
            .success());
        let mode = |path: &Path| {
            std::os::unix::fs::PermissionsExt::mode(&std::fs::metadata(path).unwrap().permissions())
        };
        assert_eq!(mode(&browse.root.join("new").join("x")), mode(&by_mkdir));

        let failure = |parent: &str, name: &str| match create_folder(parent, name) {
            CreateFolderResult::Failed { detail } => detail,
            CreateFolderResult::Created => panic!("{name} was made"),
        };
        assert_eq!(failure(&parent, "x"), "File exists");
        for name in ["", ".", ".."] {
            assert_eq!(failure(&parent, name), "File exists", "{name:?}");
        }
        assert_eq!(
            failure(&parent, "a/b"),
            "\"a/b\" is not a single folder name"
        );
        assert!(!browse.root.join("new").join("a").exists());
        assert_eq!(failure(&browse.at("locked"), "y"), "Permission denied");
        assert_eq!(
            failure(&browse.at("nope"), "y"),
            "No such file or directory"
        );
        assert_eq!(failure("rel", "y"), "\"rel\" is not an absolute path");
    }

    /// **A start runs in any folder, as a terminal can `cd` anywhere**, not only one
    /// a session has run in, each name reaching the run as its folder and nothing in
    /// it running: Claude's host runs in it, and codex is told its trust by its real
    /// path, as one argument.
    #[tokio::test]
    async fn a_start_runs_in_any_folder() {
        let rig = recording("anywhere");
        let marker = rig.root.join("PWNED");
        for name in ["never listed ünï ☕", "$(touch PWNED)", "new\nline"] {
            let folder = rig.root.join(name);
            std::fs::create_dir(&folder).unwrap();
            let path = folder.display().to_string();
            let real = folder.canonicalize().unwrap();
            for agent in [AgentKind::Claude, AgentKind::Codex] {
                let request_id = format!("{name}-{}", agent.as_str());
                let trust = Some(Trust::Trusted);
                let prompt = "x; $(touch PWNED) \"q\"";
                let result = rig
                    .start_request(&request_id, agent.clone(), &path, prompt, None, trust)
                    .await;
                assert!(reached(&result), "{name}: {result:?}");
                assert_eq!(rig.run_cwd(&request_id).await, path, "{name}");
                if agent == AgentKind::Claude {
                    assert_eq!(rig.host_cwd(), real, "{name}");
                } else {
                    let projects = serde_json::to_string(&real.display().to_string()).unwrap();
                    let argv = rig.codex_argv();
                    assert!(
                        argv.iter().any(|arg| arg.contains(&projects)),
                        "{name}: {argv:?}"
                    );
                }
            }
        }
        assert!(
            !marker.exists(),
            "nothing in a folder name or prompt may run"
        );
        assert_eq!(rig.runs(), 6);
    }

    /// **What one account offered is never another's** (N4 G4): an offer kept for Codex on account A is not B's, so a
    /// listing on B at the same version asks B itself on its first reply; and the last check, made on A, does not
    /// answer a listing made on B.
    #[test]
    fn what_one_account_offered_is_never_anothers() {
        let root = std::env::temp_dir().join(format!(
            "ccs-offers.{}",
            &protocol::uid::new().unwrap()[20..]
        ));
        let on = |label: &str| {
            let account = crate::store::Account {
                slot_id: protocol::uid::new().unwrap(),
                provider_id: None,
                email: None,
                id: protocol::uid::new().unwrap(),
                agent: "codex".into(),
                label: label.into(),
            };
            crate::accounts::AccountEnv::for_account(&root, &account)
                .unwrap()
                .unwrap()
        };
        let (a, b) = (on("A"), on("B"));
        let known = KnownAgents::default();
        let offer = Offer {
            signed_in: Some(true),
            ..Default::default()
        };
        known.keep(&AgentKind::Codex, Some(&a), "0.167.0", offer.clone());
        assert_eq!(
            known.offered(&AgentKind::Codex, Some(&a), "0.167.0"),
            Some(offer)
        );
        assert_eq!(
            known.offered(&AgentKind::Codex, Some(&b), "0.167.0"),
            None,
            "B is asked itself"
        );
        let made_on_a = selections(&[None, Some(a.clone())]);
        known.set(made_on_a.clone(), Vec::new());
        assert_eq!(known.get(&made_on_a), Some(Vec::new()));
        assert_eq!(
            known.get(&selections(&[None, Some(b)])),
            None,
            "a check on A does not answer for B"
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    #[tokio::test]
    async fn an_accounts_folder_wins_over_the_login_shells_own_export() {
        let root = std::env::temp_dir().join(format!(
            "ccs-account.{}",
            &protocol::uid::new().unwrap()[20..]
        ));
        let home = root.join("home");
        std::fs::create_dir_all(&home).unwrap();
        std::fs::write(
            home.join(".profile"),
            "export CLAUDE_CONFIG_DIR=/conflict/config\nexport CODEX_HOME=/conflict/codex\nexport CLAUDE_SECURESTORAGE_CONFIG_DIR=/conflict/claude\n\
             export ANTHROPIC_API_KEY=sk-from-profile\n",
        )
        .unwrap();
        let env = environment(&[
            ("HOME", home.to_str().unwrap()),
            ("SHELL", "/bin/sh"),
            ("PATH", "/usr/bin:/bin"),
        ]);
        let said = |environment: HashMap<OsString, OsString>,
                    account: Option<crate::accounts::AccountEnv>| async move {
            let mut command = login_shell_command(
                &environment,
                account.as_ref(),
                &[
                    OsStr::new("/bin/sh"),
                    OsStr::new("-c"),
                    OsStr::new(
                        "printf '%s %s %s %s\\n' \"$CLAUDE_CONFIG_DIR\" \"$CODEX_HOME\" \"$CLAUDE_SECURESTORAGE_CONFIG_DIR\" \
                         \"${ANTHROPIC_API_KEY-unset}\"",
                    ),
                ],
            );
            let out = command.stdin(Stdio::null()).output().await.unwrap();
            String::from_utf8(out.stdout)
                .unwrap()
                .lines()
                .last()
                .unwrap_or_default()
                .to_string()
        };
        let account = |agent: &str| crate::store::Account {
            slot_id: protocol::uid::new().unwrap(),
            provider_id: None,
            email: None,
            id: protocol::uid::new().unwrap(),
            agent: agent.into(),
            label: "Work".into(),
        };
        let codex = crate::accounts::AccountEnv::for_account(&root, &account("codex"))
            .unwrap()
            .unwrap();
        let claude = crate::accounts::AccountEnv::for_account(&root, &account("claude"))
            .unwrap()
            .unwrap();
        let folder = |env: &crate::accounts::AccountEnv| {
            env.argv()
                .last()
                .unwrap()
                .to_str()
                .unwrap()
                .split_once('=')
                .unwrap()
                .1
                .to_string()
        };

        assert_eq!(
            said(env.clone(), None).await,
            "/conflict/config /conflict/codex /conflict/claude sk-from-profile",
            "Default is the person's own, its key included"
        );
        assert_eq!(
            said(env.clone(), Some(codex.clone())).await,
            format!(
                "/conflict/config {} /conflict/claude sk-from-profile",
                folder(&codex)
            ),
            "Codex's account wins over the file, and nothing else moves"
        );
        assert_eq!(
            said(env.clone(), Some(claude.clone())).await,
            format!("{0} /conflict/codex {0} unset", folder(&claude)),
            "Claude Code's account wins over the file, and the key that would outrank it is gone"
        );
        // Red: set before the shell, the file's export wins and the start would leave its account.
        let mut naive = env.clone();
        naive.insert(OsString::from("CODEX_HOME"), OsString::from(folder(&codex)));
        assert_eq!(
            said(naive, None).await,
            "/conflict/config /conflict/codex /conflict/claude sk-from-profile"
        );
        assert_eq!(
            protocol::fsperm::mode_of(Path::new(&folder(&codex))).unwrap() & 0o777,
            0o700,
            "its folder is private"
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    /// **A launch on a Codex account reads the person's own Codex config** (306 Slice A, A1): the login shell runs the
    /// agent with the account's home, whose entries but its credential are the person's `~/.codex` ones.
    #[tokio::test]
    async fn a_launch_on_a_codex_account_reads_the_persons_config() {
        let root = std::env::temp_dir().join(format!(
            "ccs-launch.{}",
            &protocol::uid::new().unwrap()[20..]
        ));
        let home = root.join("home");
        std::fs::create_dir_all(home.join(".codex")).unwrap();
        std::fs::write(
            home.join(".codex").join("config.toml"),
            "the person's config",
        )
        .unwrap();
        let env = environment(&[
            ("HOME", home.to_str().unwrap()),
            ("SHELL", "/bin/sh"),
            ("PATH", "/usr/bin:/bin"),
        ]);
        let account = crate::store::Account {
            slot_id: protocol::uid::new().unwrap(),
            provider_id: None,
            email: None,
            id: protocol::uid::new().unwrap(),
            agent: "codex".into(),
            label: "Work".into(),
        };
        let account = crate::accounts::AccountEnv::for_account(&root, &account)
            .unwrap()
            .unwrap();
        let out = login_shell_command(
            &env,
            Some(&account),
            &[
                OsStr::new("/bin/sh"),
                OsStr::new("-c"),
                OsStr::new("cat \"$CODEX_HOME/config.toml\""),
            ],
        )
        .stdin(Stdio::null())
        .output()
        .await
        .unwrap();
        let said = String::from_utf8(out.stdout).unwrap();
        assert_eq!(said.lines().last(), Some("the person's config"), "{said}");
        let _ = std::fs::remove_dir_all(&root);
    }

    fn environment(pairs: &[(&str, &str)]) -> HashMap<OsString, OsString> {
        pairs
            .iter()
            .map(|(name, value)| (OsString::from(name), OsString::from(value)))
            .collect()
    }

    /// **A phone start begins from the session's environment**: the service's own
    /// variables and PATH are gone, the session's values (its PATH, an agent socket)
    /// are there, and the daemon's own location goes with it.
    #[test]
    fn a_phone_start_begins_from_the_session_not_the_service() {
        let own = environment(&[
            ("PATH", "/service/bin:/usr/bin"),
            ("HOME", "/home/me"),
            ("CODECONNECT_LOG", "info"),
            ("CODECONNECT_SERVICE", "com.codeconnect.ccd"),
            ("__NIXOS_SET_ENVIRONMENT_DONE", "1"),
            ("INVOCATION_ID", "unit-only"),
            ("CODECONNECT_HOME", "/home/me/.cc"),
            ("TMUX_TMPDIR", "/tmp/t"),
        ]);
        let session = environment(&[
            ("PATH", "/usr/local/bin:/usr/bin"),
            ("HOME", "/home/me"),
            ("LANG", "C.UTF-8"),
            ("SSH_AUTH_SOCK", "/run/user/1000/agent"),
            ("__NIXOS_SET_ENVIRONMENT_DONE", "1"),
        ]);
        assert_eq!(
            phone_environment_from(own.clone(), Some(session)),
            environment(&[
                ("PATH", "/usr/local/bin:/usr/bin"),
                ("HOME", "/home/me"),
                ("LANG", "C.UTF-8"),
                ("SSH_AUTH_SOCK", "/run/user/1000/agent"),
                ("CODECONNECT_HOME", "/home/me/.cc"),
                ("TMUX_TMPDIR", "/tmp/t"),
                ("TERM", "xterm-256color"),
            ])
        );

        // When the session cannot be read, the daemon's own is used, without the
        // service's own variables.
        let fallback = phone_environment_from(own, None);
        assert_eq!(
            fallback.get(OsStr::new("PATH")),
            Some(&"/service/bin:/usr/bin".into())
        );
        for name in LEFT_BEHIND {
            assert!(!fallback.contains_key(OsStr::new(name)), "{name}");
        }
    }

    /// **The UTF-8 ctype is set only when nothing names an encoding**; language and
    /// region are never touched, and an existing TERM stays.
    #[test]
    fn the_utf8_ctype_is_set_only_when_nothing_names_an_encoding() {
        let ctype = |pairs: &[(&str, &str)]| {
            phone_environment_from(environment(pairs), None)
                .get(OsStr::new("LC_CTYPE"))
                .cloned()
        };
        assert_eq!(ctype(&[("HOME", "/h")]), Some(UTF8_CTYPE.into()));
        assert_eq!(ctype(&[("LANG", "")]), Some(UTF8_CTYPE.into()));
        assert_eq!(ctype(&[("LANG", "fr_FR.UTF-8")]), None);
        assert_eq!(ctype(&[("LC_ALL", "C")]), None);
        assert_eq!(
            ctype(&[("LC_CTYPE", "en_US.UTF-8")]),
            Some("en_US.UTF-8".into())
        );
        let kept = phone_environment_from(
            environment(&[("LANG", "fr_FR.UTF-8"), ("TERM", "screen")]),
            None,
        );
        assert_eq!(kept.get(OsStr::new("LANG")), Some(&"fr_FR.UTF-8".into()));
        assert_eq!(kept.get(OsStr::new("TERM")), Some(&"screen".into()));
    }

    /// On macOS the session's PATH is launchd's: the one `launchctl setenv` gave it,
    /// or launchd's default, never the service definition's.
    #[cfg(target_os = "macos")]
    #[test]
    fn the_session_path_on_macos_is_launchds() {
        let _env = crate::ProcessEnvRead::take();
        let own = environment(&[
            ("PATH", "/service/bin:/usr/bin"),
            ("HOME", "/h"),
            ("XPC_SERVICE_NAME", "com.codeconnect.ccd"),
            ("XPC_FLAGS", "1"),
        ]);
        let session = session_environment(&own).expect("launchctl answers");
        let set = std::process::Command::new("/bin/launchctl")
            .args(["getenv", "PATH"])
            .output()
            .unwrap();
        let set = String::from_utf8_lossy(&set.stdout).trim().to_string();
        let want = if set.is_empty() {
            "/usr/bin:/bin:/usr/sbin:/sbin".to_string()
        } else {
            set
        };
        assert_eq!(session.get(OsStr::new("PATH")), Some(&want.into()));
        assert_eq!(session.get(OsStr::new("HOME")), Some(&"/h".into()));
        assert_eq!(
            session.get(OsStr::new("XPC_SERVICE_NAME")),
            Some(&"0".into())
        );
        assert_eq!(session.get(OsStr::new("XPC_FLAGS")), Some(&"0x0".into()));
    }

    const CLAUDE_SIGNED_OUT: &str =
        include_str!("../../../fixtures/claude/initialize-signed-out-2.1.319.jsonl");
    const CLAUDE_API_KEY: &str =
        include_str!("../../../fixtures/claude/initialize-api-key-2.1.319.jsonl");
    /// What Claude Code 2.1.268's `auth status` printed signed out, exiting 1
    /// (app-qa's floor run).
    const AUTH_SIGNED_OUT: &str =
        include_str!("../../../fixtures/claude/auth-status-signed-out-2.1.268.json");
    const CODEX_SIGNED_OUT: &str =
        include_str!("../../../fixtures/codex/app-server-models-signed-out-0.167.0.jsonl");
    const CODEX_API_KEY: &str =
        include_str!("../../../fixtures/codex/app-server-models-api-key-0.167.0.jsonl");

    /// A codex that answers its ask as Codex answered it: with the recorded reply in
    /// `<codex>.codex`, then waiting for its stdin to close, as Codex does; `login
    /// status` with the exit status in `<codex>.login`. Each run goes into
    /// `<codex>.asks`, and its folder into `<codex>.cwd`.
    const ANSWERING: &str = r#"printf '%s\n' "$*" >> "$0.asks"; pwd -P > "$0.cwd"
case "$*" in
"login status"*) exit "$(cat "$0.login")" ;;
app-server*) [ -f "$0.codex" ] || exit 1; cat "$0.codex"; cat > /dev/null ;;
esac"#;

    fn answer(rig: &Rig, agent: &str, recorded: &str) {
        std::fs::write(format!("{}.{agent}", rig.launcher.display()), recorded).unwrap();
    }

    fn login_status(rig: &Rig, status: u8) {
        std::fs::write(
            format!("{}.login", rig.launcher.display()),
            status.to_string(),
        )
        .unwrap();
    }

    /// How many runs of the launcher began with `what`.
    fn asked(rig: &Rig, what: &str) -> usize {
        std::fs::read_to_string(format!("{}.asks", rig.launcher.display()))
            .unwrap_or_default()
            .lines()
            .filter(|run| run.starts_with(what))
            .count()
    }

    fn said(recorded: &str) -> Vec<serde_json::Value> {
        recorded
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect()
    }

    fn values(offer: &Offer) -> Vec<&str> {
        offer
            .models
            .iter()
            .map(|model| model.value.as_str())
            .collect()
    }

    /// **What the agents answered, read as what they offer**: their models, in
    /// their order and words, Claude Code's own `default` first, with the model it
    /// is now; and whether Codex is signed in. Claude Code's sign-in is `auth
    /// status`'s, so its answer's `account` says nothing here.
    #[test]
    fn the_agents_answers_say_what_they_offer() {
        let claude = offer_from(&AgentKind::Claude, &said(CLAUDE_SIGNED_OUT)).unwrap();
        assert_eq!(
            values(&claude),
            ["default", "opus", "fable", "sonnet", "haiku"]
        );
        assert_eq!(
            claude.models[..2],
            [
                AgentModel {
                    value: "default".into(),
                    label: "Default (recommended)".into(),
                    detail: Some(
                        "Use the default model (currently Opus 5.5) · $4/$20 per Mtok".into()
                    ),
                    efforts: ["low", "medium", "high", "xhigh", "max"]
                        .map(String::from)
                        .to_vec(),
                    default_effort: None
                },
                AgentModel {
                    value: "opus".into(),
                    label: "Opus".into(),
                    detail: Some(
                        "Opus 5.5 · Best for everyday, complex tasks · $4/$20 per Mtok".into()
                    ),
                    efforts: ["low", "medium", "high", "xhigh", "max"]
                        .map(String::from)
                        .to_vec(),
                    default_effort: None
                },
            ]
        );
        assert_eq!(claude.signed_in, None);
        assert_eq!(
            offer_from(&AgentKind::Claude, &said(CLAUDE_API_KEY))
                .unwrap()
                .signed_in,
            None
        );
        let wire = serde_json::to_value(AgentAvailability {
            agent: AgentKind::Claude,
            available: true,
            detail: None,
            models: claude.models.clone(),
            signed_in: claude.signed_in,
            modes: Vec::new(),
        })
        .unwrap();
        assert_eq!(
            wire["models"][0]["detail"],
            "Use the default model (currently Opus 5.5) · $4/$20 per Mtok"
        );
        let read: AgentAvailability = serde_json::from_value(wire).unwrap();
        assert_eq!(read.models, claude.models);

        let codex = offer_from(&AgentKind::Codex, &said(CODEX_SIGNED_OUT)).unwrap();
        assert_eq!(
            values(&codex),
            [
                "gpt-6.1-sol",
                "gpt-6-astra",
                "gpt-6-sol",
                "gpt-6-luna",
                "gpt-5.6-sol",
                "gpt-6.1-terra",
                "gpt-5.6-terra",
                "gpt-5.6-luna",
                "gpt-5.5"
            ]
        );
        assert_eq!(
            codex.models[0],
            AgentModel {
                value: "gpt-6.1-sol".into(),
                label: "GPT-6.1-Sol".into(),
                detail: Some("Latest workhorse model for coding and everyday work.".into()),
                efforts: ["low", "medium", "high", "xhigh", "max", "ultra"]
                    .map(String::from)
                    .to_vec(),
                default_effort: Some("low".into())
            }
        );
        assert_eq!(codex.signed_in, Some(false));
        let with_key = offer_from(&AgentKind::Codex, &said(CODEX_API_KEY)).unwrap();
        assert_eq!(with_key.signed_in, Some(true));
    }

    /// A model Codex lists as hidden is not offered (the recording with one entry
    /// marked so).
    #[test]
    fn a_model_codex_hides_is_not_offered() {
        let mut said = said(CODEX_SIGNED_OUT);
        let listed = said.iter_mut().find(|line| line["id"] == 2).unwrap();
        listed["result"]["data"][1]["hidden"] = true.into();
        let offer = offer_from(&AgentKind::Codex, &said).unwrap();
        assert_eq!(offer.models.len(), 8);
        assert!(!values(&offer).contains(&"gpt-6-astra"));
    }

    /// **An agent is asked as a start runs it, from the home folder, and let go**:
    /// each itself, never through the launcher, and its stdin closed once it has
    /// answered.
    #[tokio::test]
    async fn an_agent_is_asked_as_a_start_runs_it_and_let_go() {
        let rig = Rig::new("ask", ANSWERING);
        rig.claude_says("ask", CLAUDE_SIGNED_OUT);
        answer(&rig, "codex", CODEX_API_KEY);
        assert_eq!(
            ask(
                &rig.env,
                None,
                &[rig.claude.as_os_str()],
                &AgentKind::Claude,
                false
            )
            .await,
            offer_from(&AgentKind::Claude, &said(CLAUDE_SIGNED_OUT))
        );
        assert_eq!(
            ask(
                &rig.env,
                None,
                &[rig.launcher.as_os_str()],
                &AgentKind::Codex,
                true
            )
            .await,
            offer_from(&AgentKind::Codex, &said(CODEX_API_KEY))
        );
        assert_eq!(
            rig.claude_runs(),
            "-p --input-format stream-json --output-format stream-json --verbose \
             --no-session-persistence --strict-mcp-config --settings {\"disableAllHooks\":true}\n"
        );
        assert_eq!(
            std::fs::read_to_string(format!("{}.asks", rig.launcher.display())).unwrap(),
            "app-server\n"
        );
        let cwd = std::fs::read_to_string(format!("{}.cwd", rig.launcher.display())).unwrap();
        assert_eq!(
            Path::new(cwd.trim()),
            home_in(&rig.env).canonicalize().unwrap()
        );
    }

    /// **A signed-out Codex is asked once, and again only once `login status`
    /// says it is signed in.** Each ask leaves a folder behind in Codex's own
    /// `.tmp`, so asking at every list would leave one per list. Signed in, it is
    /// asked once per version.
    #[tokio::test]
    async fn a_signed_out_codex_is_asked_again_only_once_login_status_says_signed_in() {
        let _env = crate::ProcessEnvRead::take();
        let rig = Rig::new("codex-offer", ANSWERING);
        let known = KnownAgents::default();
        let codex = |version: &'static str| {
            offer(
                &known,
                &rig.env,
                None,
                &rig.launcher,
                &AgentKind::Codex,
                version,
            )
        };
        answer(&rig, "codex", CODEX_SIGNED_OUT);
        login_status(&rig, 1);
        for _ in 0..3 {
            assert_eq!(
                codex("codex-cli 0.167.0").await.unwrap().signed_in,
                Some(false)
            );
        }
        assert_eq!(
            (asked(&rig, "app-server"), asked(&rig, "login status")),
            (1, 3)
        );

        answer(&rig, "codex", CODEX_API_KEY);
        login_status(&rig, 0);
        assert_eq!(
            codex("codex-cli 0.167.0").await.unwrap().signed_in,
            Some(true)
        );
        assert_eq!(
            codex("codex-cli 0.167.0").await.unwrap().signed_in,
            Some(true)
        );
        assert_eq!(
            (asked(&rig, "app-server"), asked(&rig, "login status")),
            (2, 4)
        );
        codex("codex-cli 0.168.0").await.unwrap();
        assert_eq!(asked(&rig, "app-server"), 3);
    }

    /// **A signed-out Claude Code is never asked; signed in, it is asked once per
    /// version; its sign-in unknown, at every list**: asking starts it, which a
    /// signed-out list has no use for, since its start is refused.
    #[tokio::test]
    async fn claude_is_not_asked_signed_out_and_once_per_version_signed_in() {
        let rig = Rig::new("claude-offer", ANSWERING);
        let known = KnownAgents::default();
        let ready = |version: &str, signed_in| ReadyClaude {
            path: rig.claude.clone(),
            version: version.into(),
            signed_in,
        };
        let asks = || {
            rig.claude_runs()
                .lines()
                .filter(|run| run.starts_with("-p"))
                .count()
        };
        rig.claude_says("ask", CLAUDE_SIGNED_OUT);
        for _ in 0..2 {
            let models =
                claude_models(&known, &rig.env, None, &ready("2.1.319", Some(false))).await;
            assert!(models.is_empty(), "{models:?}");
        }
        assert_eq!(asks(), 0, "a signed-out list starts no claude");

        for _ in 0..2 {
            let models = claude_models(&known, &rig.env, None, &ready("2.1.319", None)).await;
            assert_eq!(models.len(), 5);
        }
        assert_eq!(asks(), 2, "its sign-in unknown, it is asked at every list");

        rig.claude_says("ask", CLAUDE_API_KEY);
        for _ in 0..2 {
            claude_models(&known, &rig.env, None, &ready("2.1.319", Some(true))).await;
        }
        assert_eq!(asks(), 3);
        claude_models(&known, &rig.env, None, &ready("2.1.320", Some(true))).await;
        assert_eq!(asks(), 4);
    }

    /// **An agent that gives no answer offers nothing, and is asked again.**
    #[tokio::test]
    async fn an_agent_that_gives_no_answer_is_asked_again() {
        let rig = Rig::new("no-answer", ANSWERING);
        let known = KnownAgents::default();
        for _ in 0..2 {
            let offered = offer(
                &known,
                &rig.env,
                None,
                &rig.launcher,
                &AgentKind::Codex,
                "codex-cli 0.167.0",
            )
            .await;
            assert_eq!(offered, None);
        }
        assert_eq!(asked(&rig, "app-server"), 2);
        assert_eq!(asked(&rig, "login status"), 2);
    }

    /// **Claude Code's and Codex's models are asked again after [`LISTED_FOR`]**, so a model the account has since
    /// been given is listed without the agent's version moving; an ask that fails then lists the last good answer.
    #[tokio::test]
    async fn an_agents_models_are_asked_again_and_the_last_good_ones_kept() {
        let claude = |model: &str| {
            format!(
                "{{\"type\":\"control_response\",\"response\":{{\"subtype\":\"success\",\"request_id\":\"models\",\
                 \"response\":{{\"models\":[{{\"value\":\"{model}\",\"displayName\":\"{model}\",\
                 \"description\":\"\"}}]}}}}}}\n"
            )
        };
        let codex = |model: &str| {
            format!(
                "{{\"id\":1,\"result\":{{}}}}\n{{\"id\":2,\"result\":{{\"data\":[{{\"model\":\"{model}\",\
                 \"displayName\":\"{model}\",\"hidden\":false,\"supportedReasoningEfforts\":[]}}]}}}}\n"
            )
        };
        let rig = recording("stale-claude");
        let ready = Rig::new("stale-codex", ANSWERING);
        login_status(&ready, 0);
        let account = rig.account(&AgentKind::Claude);
        let known = KnownAgents::default();
        let listed = || async {
            let claude =
                agent_availability(&AgentKind::Claude, &known, &rig.env, Some(&account), None)
                    .await;
            let codex = offer(
                &known,
                &ready.env,
                None,
                &ready.launcher,
                &AgentKind::Codex,
                "0.167.0",
            )
            .await;
            (
                claude
                    .models
                    .into_iter()
                    .map(|m| m.value)
                    .collect::<Vec<_>>(),
                codex.map(|offer| values(&offer).join(" ")),
            )
        };
        let both = |model: &str| (vec![model.to_string()], Some(model.to_string()));

        rig.claude_says("ask", &claude("old"));
        answer(&ready, "codex", &codex("old"));
        assert_eq!(listed().await, both("old"));
        rig.claude_says("ask", &claude("new"));
        answer(&ready, "codex", &codex("new"));
        assert_eq!(
            listed().await,
            both("old"),
            "a fresh answer is not asked for again"
        );
        known.age(LISTED_FOR);
        assert_eq!(listed().await, both("new"));
        rig.claude_says("ask", "nothing it can read\n");
        std::fs::remove_file(format!("{}.codex", ready.launcher.display())).unwrap();
        known.age(LISTED_FOR);
        assert_eq!(listed().await, both("new"), "asked in vain");
    }

    /// **What a start of Claude Code or Codex runs now** ([`crate::upgrade::Next`]) is its version and the agent's own
    /// entries for the models it offers; one that does not say them is none.
    #[tokio::test]
    async fn a_next_start_is_the_version_and_its_own_model_entries() {
        let rig = recording("next-claude");
        let codex_path = codex_on_path(&rig, "codex-cli 0.168.0");
        codex_says(&codex_path, "login", "0");
        rig.claude_says(
            "ask",
            "{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\",\"request_id\":\"models\",\
             \"response\":{\"models\":[{\"value\":\"fable\",\"displayName\":\"Fable\",\"description\":\"\",\
             \"supportedEffortLevels\":[\"high\"]}]}}}\n",
        );
        std::fs::write(
            format!("{}.codex", codex_path.display()),
            "{\"id\":1,\"result\":{}}\n{\"id\":2,\"result\":{\"data\":[{\"model\":\"gpt-next\",\"displayName\":\"Next\",\
             \"hidden\":false,\"supportedReasoningEfforts\":[]}]}}\n",
        )
        .unwrap();
        let account = rig.account(&AgentKind::Claude);
        let known = KnownAgents::default();
        let claude = next_start(&known, &rig.env, Some(&account), &AgentKind::Claude, None)
            .await
            .expect("Claude Code answered");
        assert!(!claude.version.is_empty());
        assert_eq!(claude.models[0]["value"], "fable");
        assert_eq!(claude.models[0]["supportedEffortLevels"][0], "high");
        let launcher = codex_path.to_str();
        let codex = next_start(&known, &rig.env, None, &AgentKind::Codex, launcher)
            .await
            .expect("Codex answered");
        assert_eq!(codex.version, "0.168.0");
        assert_eq!(codex.models[0]["model"], "gpt-next");
        std::fs::remove_file(format!("{}.codex", codex_path.display())).unwrap();
        let unsaid = next_start(
            &KnownAgents::default(),
            &rig.env,
            None,
            &AgentKind::Codex,
            launcher,
        )
        .await;
        assert!(unsaid.is_none());
    }

    /// A codex beside the rig's claude, so on its login shell's `PATH`. It says the
    /// version in `<codex>.version`, exiting with `<codex>.version_exit` (else 0), and
    /// otherwise answers as [`ANSWERING`] does, its ask from `<codex>.codex`. Each run
    /// goes into `<codex>.asks`.
    fn codex_on_path(rig: &Rig, version: &str) -> PathBuf {
        let codex = rig.claude.with_file_name("codex");
        std::fs::write(
            &codex,
            format!(
                "#!/bin/sh\nif [ \"$*\" = --version ]; then printf '%s\\n' \"$*\" >> \"$0.asks\"; \
                 cat \"$0.version\"; exit \"$(cat \"$0.version_exit\" 2>/dev/null || echo 0)\"; \
                 fi\n{ANSWERING}\n"
            ),
        )
        .unwrap();
        std::process::Command::new("chmod")
            .arg("755")
            .arg(&codex)
            .status()
            .unwrap();
        codex_says(&codex, "version", version);
        codex
    }

    fn codex_says(codex: &Path, what: &str, text: &str) {
        std::fs::write(format!("{}.{what}", codex.display()), text).unwrap();
    }

    fn codex_runs(codex: &Path) -> String {
        std::fs::read_to_string(format!("{}.asks", codex.display())).unwrap_or_default()
    }

    async fn codex_listed(rig: &Rig, known: &KnownAgents) -> AgentAvailability {
        agent_availability(
            &AgentKind::Codex,
            known,
            &rig.env,
            Some(&rig.account(&AgentKind::Codex)),
            None,
        )
        .await
    }

    /// A stand-in `agy` at `path` answering `agy acp` as agy 1.5.15 does: `initialize`, then `session/new` with its
    /// settings (two model families), or, `signed_out`, with "Authentication required"; `session/close` with nothing.
    /// Every line it reads goes to `<path>.asks`.
    fn agy_says(path: &Path, signed_out: bool) {
        let opened = if signed_out {
            r#"{"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"Authentication required"}}"#
        } else {
            r#"{"jsonrpc":"2.0","id":2,"result":{"sessionId":"sess-ask","configOptions":[{"id":"model","category":"model","currentValue":"gemini-4-neon","options":[{"value":"gemini-4-neon","name":"Gemini 4 Neon"},{"value":"gemini-3.8-flash","name":"Gemini 3.8 Flash"}]},{"id":"mode","category":"mode","currentValue":"default","options":[]}]}}"#
        };
        let asks = format!("{}.asks", path.display());
        let script = format!(
            "#!/bin/sh\nwhile read -r line; do\n  printf '%s\\n' \"$line\" >> '{asks}'\n  case \"$line\" in\n    *'\"initialize\"'*) echo '{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"protocolVersion\":1}}}}' ;;\n    *'\"session/new\"'*) echo '{opened}' ;;\n    *'\"session/close\"'*) echo '{{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{{}}}}' ;;\n  esac\ndone\n",
        );
        std::fs::write(path, script).unwrap();
        std::fs::set_permissions(path, std::os::unix::fs::PermissionsExt::from_mode(0o755))
            .unwrap();
    }

    /// **Asking agy what it offers leaves no conversation in the account's folder**: the session it is asked in is a
    /// conversation file and a brain folder named for that session, removed once agy has ended; the account's other
    /// conversations stay.
    #[tokio::test]
    async fn asking_agy_what_it_offers_leaves_no_conversation_behind() {
        let rig = Rig::new("agy-offer-trace", ANSWERING);
        let agy = rig.root.join("agy");
        let opened = r#"{"jsonrpc":"2.0","id":2,"result":{"sessionId":"sess-ask","configOptions":[{"category":"model","options":[{"value":"gemini-4-neon","name":"Gemini 4 Neon"}]}]}}"#;
        std::fs::write(
            &agy,
            format!(
                "#!/bin/sh\nhome=\"$3/antigravity-cli\"\nwhile read -r line; do\n  case \"$line\" in\n    \
                 *'\"initialize\"'*) echo '{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"protocolVersion\":1}}}}' ;;\n    \
                 *'\"session/new\"'*) mkdir -p \"$home/conversations\" \"$home/brain/sess-ask/scratch\"; \
                 : > \"$home/conversations/sess-ask.db\"; echo '{opened}' ;;\n    \
                 *'\"session/close\"'*) echo '{{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{{}}}}' ;;\n  esac\ndone\n"
            ),
        )
        .unwrap();
        std::fs::set_permissions(&agy, std::os::unix::fs::PermissionsExt::from_mode(0o755))
            .unwrap();
        let account = rig.account(&AgentKind::ANTIGRAVITY);
        let home = account.folder().join("antigravity-cli");
        std::fs::create_dir_all(home.join("conversations")).unwrap();
        std::fs::create_dir_all(home.join("brain/kept")).unwrap();
        std::fs::write(home.join("conversations/kept.db"), "").unwrap();
        let offer = agy_offer(&KnownAgents::default(), &rig.env, &agy, Some(&account)).await;
        assert_eq!(offer.and_then(|offer| offer.signed_in), Some(true));
        assert!(home.join("conversations/kept.db").is_file());
        assert!(home.join("brain/kept").is_dir());
        assert!(!home.join("conversations/sess-ask.db").exists());
        assert!(!home.join("brain/sess-ask").exists());
    }

    /// **On an Antigravity account, the start box offers what agy offers in that account's folder** (306 #5): agy is
    /// asked in the account's own home (`--gemini-dir`), whose sign-in and models are its own, and the answer is kept
    /// for that account alone: the person's own agy, signed in, does not stand for an account that is not.
    #[tokio::test]
    async fn on_an_antigravity_account_the_start_box_offers_what_its_folder_offers() {
        let rig = Rig::new("agy-account", ANSWERING);
        let known = KnownAgents::default();
        let agy = rig.root.join("agy");
        let argv = rig.root.join("agy.argv");
        let opened = r#"{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s","configOptions":[{"category":"model","options":[{"value":"gemini-4-neon","name":"Gemini 4 Neon"}]}]}}"#;
        let refused = r#"{"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"Authentication required"}}"#;
        std::fs::write(
            &agy,
            format!(
                "#!/bin/sh\nprintf '%s\\n' \"$*\" >> '{argv}'\nwhile read -r line; do\n  case \"$line\" in\n    \
                 *'\"initialize\"'*) echo '{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"protocolVersion\":1}}}}' ;;\n    \
                 *'\"session/new\"'*) if [ \"$2\" = --gemini-dir ]; then echo '{refused}'; else echo '{opened}'; fi ;;\n    \
                 *'\"session/close\"'*) echo '{{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{{}}}}' ;;\n  esac\ndone\n",
                argv = argv.display()
            ),
        )
        .unwrap();
        std::fs::set_permissions(&agy, std::os::unix::fs::PermissionsExt::from_mode(0o755))
            .unwrap();
        let store = crate::store::Store::open_temp("ccd-agy-account");
        let _db = store.temp_db();
        let b = store.add_account("antigravity", "B").unwrap();
        let on_b = crate::accounts::AccountEnv::for_account(&rig.root, &b)
            .unwrap()
            .unwrap();
        let listed = |account| {
            agent_availability(
                &AgentKind::ANTIGRAVITY,
                &known,
                &rig.env,
                account,
                agy.to_str(),
            )
        };
        let empty = listed(None).await;
        assert_eq!(empty.signed_in, Some(false));
        assert!(!argv.exists());
        let theirs = listed(Some(&on_b)).await;
        assert_eq!(theirs.signed_in, Some(false), "{theirs:?}");
        assert_eq!(theirs.models, Vec::new());
        assert_eq!(
            std::fs::read_to_string(&argv)
                .unwrap()
                .lines()
                .collect::<Vec<_>>(),
            [&format!("acp --gemini-dir {}", on_b.folder().display())],
        );
    }

    /// **Antigravity is listed with agy's own models** (S1): its start box offers the model families agy's settings
    /// name, read from one session opened with no prompt and closed again (which agy lists in no history), asked
    /// once while it is signed in. A signed-out agy is listed as such, with no models; none found, as not installed,
    /// in its own name.
    #[tokio::test]
    async fn antigravity_is_listed_with_agys_own_models() {
        let rig = Rig::new("agy-listed", ANSWERING);
        let known = KnownAgents::default();
        let agy = rig.root.join("agy");
        agy_says(&agy, false);
        let account = rig.account(&AgentKind::ANTIGRAVITY);
        let listed = || {
            agent_availability(
                &AgentKind::ANTIGRAVITY,
                &known,
                &rig.env,
                Some(&account),
                agy.to_str(),
            )
        };
        let found = listed().await;
        assert_eq!(found.agent, AgentKind::ANTIGRAVITY);
        assert!(found.available, "{found:?}");
        assert_eq!(found.detail, None);
        assert_eq!(found.signed_in, Some(true));
        assert_eq!(
            found.models,
            vec![
                AgentModel {
                    value: "gemini-4-neon".into(),
                    label: "Gemini 4 Neon".into(),
                    detail: None,
                    efforts: Vec::new(),
                    default_effort: None
                },
                AgentModel {
                    value: "gemini-3.8-flash".into(),
                    label: "Gemini 3.8 Flash".into(),
                    detail: None,
                    efforts: Vec::new(),
                    default_effort: None
                },
            ]
        );
        let asks = || std::fs::read_to_string(format!("{}.asks", agy.display())).unwrap();
        assert!(
            asks().contains(r#""method":"session/close","params":{"sessionId":"sess-ask"}"#),
            "{}",
            asks()
        );
        assert_eq!(listed().await, found);
        assert_eq!(
            asks().matches("initialize").count(),
            1,
            "asked once while signed in"
        );

        let signed_out = rig.root.join("agy-out");
        agy_says(&signed_out, true);
        let out = agent_availability(
            &AgentKind::ANTIGRAVITY,
            &KnownAgents::default(),
            &rig.env,
            Some(&rig.account(&AgentKind::ANTIGRAVITY)),
            signed_out.to_str(),
        )
        .await;
        assert!(out.available);
        assert_eq!(out.signed_in, Some(false));
        assert_eq!(out.models, Vec::new());
        assert_eq!(
            out.detail,
            Some(format!(
                "Antigravity on {} isn’t signed in.",
                this_computer()
            ))
        );
        let missing = agent_availability(
            &AgentKind::ANTIGRAVITY,
            &known,
            &rig.env,
            Some(&rig.account(&AgentKind::ANTIGRAVITY)),
            Some("/nonexistent/agy"),
        )
        .await;
        assert!(!missing.available);
        assert_eq!(
            missing.detail,
            Some(format!(
                "Antigravity isn’t installed on {}.",
                this_computer()
            ))
        );
    }

    /// **Codex is the user's own codex, run itself**: one on the login shell's `PATH`
    /// at the floor is listed with what its own ask answers, and the launcher runs
    /// nothing.
    #[tokio::test]
    async fn a_codex_at_the_floor_is_listed_from_its_own_answers() {
        let rig = Rig::new("codex-listed", ANSWERING);
        let codex = codex_on_path(&rig, "codex-cli 0.167.0\n");
        codex_says(&codex, "codex", CODEX_API_KEY);
        assert_eq!(
            codex_listed(&rig, &KnownAgents::default()).await,
            AgentAvailability {
                agent: AgentKind::Codex,
                available: true,
                detail: None,
                models: offer_from(&AgentKind::Codex, &said(CODEX_API_KEY))
                    .unwrap()
                    .models,
                signed_in: Some(true),
                modes: Vec::new(),
            }
        );
        assert_eq!(
            codex_runs(&codex),
            "--version\nlogin status\napp-server -c cli_auth_credentials_store=\"file\"\n"
        );
        assert!(
            !rig.launcher.with_extension("asks").exists(),
            "the launcher ran"
        );
    }

    /// **A codex below the floor is refused with the floor sentence**, before it is
    /// asked anything else.
    #[tokio::test]
    async fn a_codex_below_the_floor_is_refused_with_the_floor_sentence() {
        let rig = Rig::new("codex-floor", ANSWERING);
        let codex = codex_on_path(&rig, "codex-cli 0.166.9\n");
        codex_says(&codex, "codex", CODEX_API_KEY);
        let listed = codex_listed(&rig, &KnownAgents::default()).await;
        let floor = format!(
            "Codex 0.166.9 on {} is too old. CodeConnect needs 0.167.0 or later. \
             Update it, or try again in a few minutes if you just installed CodeConnect.",
            this_computer()
        );
        assert_eq!(
            (listed.available, listed.detail.as_deref()),
            (false, Some(floor.as_str()))
        );
        assert_eq!(codex_runs(&codex), "--version\n", "asked nothing more");
    }

    /// **A codex whose version cannot be read is refused with the version sentence**:
    /// no number, or one printed by a `--version` that failed.
    #[tokio::test]
    async fn a_codex_that_does_not_say_its_version_is_refused() {
        let rig = Rig::new("codex-unread", ANSWERING);
        let codex = codex_on_path(&rig, "codex-cli\n");
        let unread = format!("Codex on {} didn’t report its version.", this_computer());
        let listed = codex_listed(&rig, &KnownAgents::default()).await;
        assert_eq!(
            (listed.available, listed.detail.as_deref()),
            (false, Some(unread.as_str()))
        );
        codex_says(&codex, "version", "codex-cli 0.167.0\n");
        codex_says(&codex, "version_exit", "1");
        let listed = codex_listed(&rig, &KnownAgents::default()).await;
        assert_eq!(
            (listed.available, listed.detail.as_deref()),
            (false, Some(unread.as_str()))
        );
    }

    /// **A test's login shell never starts in a person's home**, whose start-up files it would run: refused before
    /// anything is started.
    #[test]
    #[should_panic(expected = "outside a temporary home")]
    fn a_tests_login_shell_never_starts_in_a_persons_home() {
        let environment = HashMap::from([
            (OsString::from("HOME"), OsString::from("/Users/person")),
            (OsString::from("SHELL"), OsString::from("/bin/zsh")),
        ]);
        let _ = login_shell_command(&environment, None, &[OsStr::new("/nonexistent/agent")]);
    }

    /// **No test can reach an agent installed on the computer**: the places a test looks for codex or claude are the
    /// one it names, its fenced `PATH` and a temporary home of its own, never the computer's install locations
    /// (Homebrew's, `/usr/local`) nor a person's own home, which a bare `cargo test` would be given.
    #[test]
    fn no_test_looks_in_the_computers_install_locations() {
        // A person's own home, as a bare `cargo test` would be given, and a test's own temporary one.
        let person = Path::new("/Users/person");
        let rig = std::env::temp_dir().join("rig-home");
        let codex = not_installed_in_tests(
            protocol::codex_bin::candidates(None, person, Vec::new()),
            None,
        );
        let claude = not_installed_in_tests(
            protocol::claude_bin::candidates(None, person, Vec::new()),
            None,
        );
        assert_eq!(
            (codex, claude),
            (Vec::new(), Vec::new()),
            "nothing of the computer's or the person's"
        );
        // Found on the login shell's `PATH` (path_helper adds Homebrew's folder; a person's shell adds their own):
        // still not a test's.
        let hits = [
            PathBuf::from("/opt/homebrew/bin/codex"),
            person.join(".local/bin/claude"),
        ];
        let codex = not_installed_in_tests(
            protocol::codex_bin::candidates(None, person, hits[..1].to_vec()),
            None,
        );
        let claude = not_installed_in_tests(
            protocol::claude_bin::candidates(None, person, hits[1..].to_vec()),
            None,
        );
        assert_eq!(
            (codex, claude),
            (Vec::new(), Vec::new()),
            "nothing found on PATH outside a test's own folders"
        );
        let kept = not_installed_in_tests(
            protocol::codex_bin::candidates(None, &rig, Vec::new()),
            None,
        );
        assert_eq!(
            kept,
            [rig.join(".local/bin/codex")],
            "a test's own home is searched"
        );
        let named = not_installed_in_tests(
            protocol::codex_bin::candidates(Some("/opt/stand-in/codex"), person, Vec::new()),
            Some("/opt/stand-in/codex"),
        );
        assert_eq!(
            named,
            [PathBuf::from("/opt/stand-in/codex")],
            "the one a test names"
        );
    }

    /// **A codex that cannot be found is not available**, with the sentence that says
    /// so: none on the login shell's `PATH` and none in the install locations.
    #[tokio::test]
    async fn a_codex_that_is_not_there_is_missing() {
        let rig = Rig::new("no-codex", ANSWERING);
        let listed = codex_listed(&rig, &KnownAgents::default()).await;
        assert_eq!(
            (listed.available, listed.detail),
            (
                false,
                Some(format!("Codex isn’t installed on {}.", this_computer()))
            )
        );
    }

    /// **A signed-out codex is listed with the sign-in sentence; one whose own model
    /// provider needs no OpenAI sign-in is signed in; and nothing of an account its
    /// `account/read` names is kept or sent.**
    #[tokio::test]
    async fn a_signed_out_codex_is_listed_with_the_sign_in_sentence() {
        let rig = Rig::new("codex-signed-out", ANSWERING);
        let codex = codex_on_path(&rig, "codex-cli 0.167.0\n");
        codex_says(&codex, "codex", CODEX_SIGNED_OUT);
        let listed = codex_listed(&rig, &KnownAgents::default()).await;
        let sentence = format!("Codex on {} isn’t signed in.", this_computer());
        assert_eq!(
            (listed.available, listed.signed_in, listed.detail.as_deref()),
            (true, Some(false), Some(sentence.as_str()))
        );

        let provider = CODEX_SIGNED_OUT.replace(
            r#""requiresOpenaiAuth":true"#,
            r#""requiresOpenaiAuth":false"#,
        );
        assert_ne!(provider, CODEX_SIGNED_OUT);
        codex_says(&codex, "codex", &provider);
        let listed = codex_listed(&rig, &KnownAgents::default()).await;
        assert_eq!((listed.signed_in, listed.detail), (Some(true), None));

        let marked = CODEX_API_KEY.replace(
            r#"{"type":"apiKey"}"#,
            r#"{"type":"chatgpt","email":"x10-marker@example.invalid","planType":"plus"}"#,
        );
        assert_ne!(marked, CODEX_API_KEY);
        codex_says(&codex, "codex", &marked);
        let known = KnownAgents::default();
        let listed = codex_listed(&rig, &known).await;
        assert_eq!(listed.signed_in, Some(true));
        let kept = format!(
            "{:?}",
            known.offered(
                &AgentKind::Codex,
                Some(&rig.account(&AgentKind::Codex)),
                "0.167.0"
            )
        );
        assert!(
            kept.starts_with("Some"),
            "the account offer was kept: {kept}"
        );
        let frame = serde_json::to_string(&ServerMessage::Projects {
            projects: Vec::new(),
            agents: vec![listed],
        })
        .unwrap();
        for seen in [&kept, &frame] {
            assert!(!seen.contains("x10-marker"), "{seen}");
        }
    }

    /// **A signed-in Codex is listed with its models at once, and asked once per
    /// version.** A signed-in app-server answers `model/list` but never `account/read`,
    /// and keeps running after its stdin closes (0.167.0, measured four times). `login
    /// status` says it is signed in, so the ask waits for the models alone and ends the
    /// app-server; the next list asks nothing.
    #[tokio::test]
    async fn a_signed_in_codex_is_listed_with_its_models_at_once_and_asked_once() {
        let rig = Rig::new("codex-signed-in", ANSWERING);
        let codex = codex_on_path(&rig, "codex-cli 0.167.0\n");
        std::fs::write(
            &codex,
            "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$0.asks\"\ncase \"$*\" in\n\
             --version) cat \"$0.version\" ;;\n\"login status\") exit 0 ;;\n\
             app-server*) cat \"$0.codex\"; exec sleep 60 ;;\nesac\n",
        )
        .unwrap();
        let models_only: String = CODEX_API_KEY
            .lines()
            .filter(|line| !line.contains(r#""id":3"#))
            .map(|line| format!("{line}\n"))
            .collect();
        codex_says(&codex, "codex", &models_only);
        let known = KnownAgents::default();
        let started = std::time::Instant::now();
        let listed = codex_listed(&rig, &known).await;
        assert!(
            started.elapsed() < PROBE_TIMEOUT / 2,
            "listed after {:?}",
            started.elapsed()
        );
        assert_eq!(
            (listed.available, listed.signed_in, listed.detail.as_deref()),
            (true, Some(true), None)
        );
        assert_eq!(
            listed.models,
            offer_from(&AgentKind::Codex, &said(&models_only))
                .unwrap()
                .models
        );
        assert!(!listed.models.is_empty());
        codex_listed(&rig, &known).await;
        assert_eq!(
            codex_runs(&codex),
            "--version\nlogin status\napp-server -c cli_auth_credentials_store=\"file\"\n--version\n",
            "the second list asks nothing"
        );
    }

    /// **What the list says of Codex, emitted by this build**: below the floor, its
    /// version unread, signed out and signed in, each a `projects` frame whose one
    /// agent is that Codex, the computer named "this computer". It is the contract for
    /// the apps' readers of Codex's sentences.
    #[tokio::test]
    async fn the_codex_availability_wire_fixture_is_what_this_build_emits() {
        const FIXTURE: &str = include_str!("../../../fixtures/codex/availability-wire.json");
        let committed: serde_json::Value = serde_json::from_str(FIXTURE).unwrap();
        assert_eq!(
            derived_codex_availability_wire().await,
            committed,
            "the committed Codex availability wire no longer matches what this build emits. \
             Regenerate it with cargo test -p ccd --bin ccd -- --ignored \
             regenerate_the_codex_availability_wire_fixture"
        );
    }

    /// Rewrite `fixtures/codex/availability-wire.json` with what this build emits.
    #[tokio::test]
    #[ignore = "generator, not a gate"]
    async fn regenerate_the_codex_availability_wire_fixture() {
        let wire = serde_json::to_string_pretty(&derived_codex_availability_wire().await).unwrap();
        std::fs::write(
            concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../../fixtures/codex/availability-wire.json"
            ),
            wire + "\n",
        )
        .unwrap();
    }

    /// Codex as the list finds it, a stub codex on the login shell's `PATH` saying
    /// each version and answering with the recorded signed-out and API-key answers.
    async fn derived_codex_availability_wire() -> serde_json::Value {
        let rig = Rig::new("codex-wire", ANSWERING);
        let codex = codex_on_path(&rig, "codex-cli 0.166.9\n");
        // Only the sentence names the computer, so only the sentence is normalised.
        let frame = |mut listed: AgentAvailability| {
            listed.detail = listed
                .detail
                .map(|detail| detail.replace(&this_computer(), "this computer"));
            serde_json::to_value(ServerMessage::Projects {
                projects: Vec::new(),
                agents: vec![listed],
            })
            .unwrap()
        };
        let below_the_floor = frame(codex_listed(&rig, &KnownAgents::default()).await);
        codex_says(&codex, "version", "codex-cli\n");
        let version_unread = frame(codex_listed(&rig, &KnownAgents::default()).await);
        codex_says(&codex, "version", "codex-cli 0.167.0\n");
        codex_says(&codex, "codex", CODEX_SIGNED_OUT);
        let signed_out = frame(codex_listed(&rig, &KnownAgents::default()).await);
        codex_says(&codex, "codex", CODEX_API_KEY);
        let signed_in = frame(codex_listed(&rig, &KnownAgents::default()).await);
        serde_json::json!({
            "below_the_floor": below_the_floor,
            "version_unread": version_unread,
            "signed_out": signed_out,
            "signed_in": signed_in,
        })
    }

    /// **The codex a check finds is config.json's before any on the `PATH`.**
    #[tokio::test]
    async fn a_configured_codex_comes_before_the_one_on_the_path() {
        let rig = Rig::new("codex-configured", ANSWERING);
        let on_path = codex_on_path(&rig, "codex-cli 0.167.0\n");
        let configured = rig.root.join("configured-codex");
        std::fs::copy(&on_path, &configured).unwrap();
        assert_eq!(
            codex_path(&rig.env, configured.to_str()).await,
            Some(configured.clone())
        );
        assert_eq!(codex_path(&rig.env, None).await, Some(on_path));
    }

    /// **A claude that cannot be found is not available, and its start is
    /// `agent_missing`, with nothing launched**: none on the login shell's PATH and
    /// none in the install locations.
    #[tokio::test]
    async fn a_claude_that_is_not_there_is_missing() {
        let rig = recording("no-claude");
        std::fs::remove_file(&rig.claude).unwrap();
        let listed = agent_availability(
            &AgentKind::Claude,
            &KnownAgents::default(),
            &rig.env,
            Some(&rig.account(&AgentKind::Claude)),
            None,
        )
        .await;
        assert!(!listed.available);
        assert_eq!(
            listed.detail,
            Some(format!(
                "Claude Code isn’t installed on {}.",
                this_computer()
            ))
        );
        let result = rig.start(&rig.project(), Some("hi")).await;
        assert!(
            matches!(
                result,
                StartSessionResult::Failed {
                    reason: StartFailure::AgentMissing,
                    ..
                }
            ),
            "{result:?}"
        );
        assert_eq!(rig.runs(), 0, "a refused start runs nothing");
    }

    /// **The claude a start runs is the one the launcher finds, from its list in its
    /// order**: config.json's `claude_bin` (passed over when it is not a program),
    /// the login shell's PATH, `~/.local/bin/claude`, where Anthropic's installer puts
    /// it whether or not it is on the PATH, then the legacy local install
    /// `~/.claude/local/claude`, which its installer reached by an alias, not the PATH.
    #[tokio::test]
    async fn the_claude_a_start_runs_is_the_one_the_launchers_list_finds() {
        let rig = recording("which-claude");
        let home = home_in(&rig.env);
        let copy_to = |at: PathBuf| {
            std::fs::create_dir_all(at.parent().unwrap()).unwrap();
            std::fs::copy(&rig.claude, &at).unwrap();
            at
        };
        let local = copy_to(home.join(".local/bin/claude"));
        let legacy = copy_to(home.join(".claude/local/claude"));
        let (configured, _) = test_claude(&rig.root.join("configured"));
        std::fs::write(
            format!("{}.version", configured.display()),
            "2.1.300 (Claude Code)\n",
        )
        .unwrap();
        let not_a_program = rig.root.join("not-a-program");
        std::fs::write(&not_a_program, "2.1.300 (Claude Code)\n").unwrap();
        let found = |claude_bin: Option<PathBuf>| {
            let env = rig.env.clone();
            async move {
                let claude_bin = claude_bin.map(|path| path.display().to_string());
                claude_probe(&env, None, claude_bin.as_deref())
                    .await
                    .unwrap()
            }
        };
        let ready = found(Some(configured.clone())).await;
        assert_eq!(
            (ready.path, ready.version.as_str()),
            (configured, "2.1.300")
        );
        assert_eq!(found(Some(not_a_program)).await.path, rig.claude);
        assert_eq!(found(None).await.path, rig.claude);
        std::fs::remove_file(&rig.claude).unwrap();
        assert_eq!(found(None).await.path, local);
        std::fs::remove_file(&local).unwrap();
        assert_eq!(found(None).await.path, legacy);
    }

    /// **Below 2.1.268 Claude Code is refused with the floor sentence, in the list
    /// and at the start, and nothing is launched**; 2.1.268 itself starts.
    #[tokio::test]
    async fn claude_below_the_floor_is_refused_with_the_floor_sentence() {
        let rig = recording("floor");
        let sentence = format!(
            "Claude Code 2.1.267 on {} is too old. CodeConnect needs 2.1.268 or later. \
             Update it, or try again in a few minutes if you just installed CodeConnect.",
            this_computer()
        );
        rig.claude_says("version", "2.1.267 (Claude Code)\n");
        let listed = agent_availability(
            &AgentKind::Claude,
            &KnownAgents::default(),
            &rig.env,
            Some(&rig.account(&AgentKind::Claude)),
            None,
        )
        .await;
        assert!(!listed.available);
        assert_eq!(listed.detail, Some(sentence.clone()));
        let result = rig.start(&rig.project(), Some("hi")).await;
        assert_eq!(result, failed(StartFailure::LaunchFailed, sentence));
        assert_eq!(rig.runs(), 0, "a refused start runs nothing");

        rig.claude_says("version", "2.1.268 (Claude Code)\n");
        let result = rig.start(&rig.project(), Some("hi")).await;
        assert!(reached(&result), "{result:?}");
        assert_eq!(rig.runs(), 1);
    }

    /// **A claude whose `--version` fails, or names no version, is refused with
    /// its own sentence**, not as missing, and what it printed is not repeated.
    #[tokio::test]
    async fn a_claude_that_does_not_say_its_version_is_refused() {
        let rig = recording("no-version");
        let sentence = format!(
            "Claude Code on {} didn’t report its version.",
            this_computer()
        );
        for (said, exit) in [("2.1.300 (Claude Code)\n", "1"), ("unknown\n", "0")] {
            rig.claude_says("version", said);
            rig.claude_says("version_exit", exit);
            let result = rig.start(&rig.project(), Some("hi")).await;
            assert_eq!(result, failed(StartFailure::LaunchFailed, sentence.clone()));
        }
        assert_eq!(rig.runs(), 0, "a refused start runs nothing");
    }

    /// **A signed-out Claude Code shows as signed out in the list, and its start
    /// is refused with the sentence naming this computer**, nothing launched:
    /// `auth status` as 2.1.268 printed it signed out (app-qa's floor run).
    #[tokio::test]
    async fn a_signed_out_claude_is_refused_at_the_start() {
        let rig = recording("signed-out");
        rig.claude_says("auth", AUTH_SIGNED_OUT);
        rig.claude_says("auth_exit", "1");
        let listed = agent_availability(
            &AgentKind::Claude,
            &KnownAgents::default(),
            &rig.env,
            Some(&rig.account(&AgentKind::Claude)),
            None,
        )
        .await;
        assert!(listed.available);
        assert_eq!(listed.signed_in, Some(false));
        let sentence = format!("Claude Code on {} isn’t signed in.", this_computer());
        assert_eq!(listed.detail, Some(sentence.clone()));
        let result = rig.start(&rig.project(), Some("hi")).await;
        assert_eq!(result, failed(StartFailure::LaunchFailed, sentence));
        assert_eq!(rig.runs(), 0, "a refused start runs nothing");
    }

    /// What a signed-in `auth status` prints, with an email and an organization
    /// that must reach nothing.
    const AUTH_MARKED: &str = "{\n  \"loggedIn\": true,\n  \"authMethod\": \"claude.ai\",\n  \
                               \"email\": \"b9-marker@example.invalid\",\n  \
                               \"orgName\": \"B9-MARKER-ORG\"\n}\n";

    /// A signed-in `initialize` answer to the models ask, whose `account` carries the
    /// same marker email and organization, with one model named by a control marker
    /// that the list's frame shows.
    const ASK_MARKED: &str = concat!(
        r#"{"type":"control_response","response":{"subtype":"success","request_id":"models","#,
        r#""response":{"models":[{"value":"default","displayName":"B18-CONTROL-MODEL","#,
        r#""description":"Default"}],"account":{"email":"b9-marker@example.invalid","#,
        r#""organization":"B9-MARKER-ORG","subscriptionType":"max","tokenSource":"claude.ai","#,
        r#""apiProvider":"firstParty"}}}}"#,
        "\n"
    );

    /// **Of the account, nothing is kept from `auth status` or from the models ask's
    /// answer (P1 22)**: `auth status` is read for `loggedIn` alone and the ask's
    /// answer for its models alone. Signed in, and on an exit `auth status` does not
    /// give, the email and organization in either are in neither what the probe
    /// keeps, the offer the list keeps, the list's frame, nor a refusal; the ask's
    /// control model is in the frame and the kept offer, so its answer was read.
    #[tokio::test]
    async fn nothing_of_the_account_is_kept_from_auth_status_or_the_models_ask() {
        let rig = recording("account");
        rig.claude_says("auth", &format!("startup noise {{\n{AUTH_MARKED}"));
        rig.claude_says("ask", ASK_MARKED);
        let markers = ["b9-marker@example.invalid", "B9-MARKER-ORG"];
        let clean = |text: &str| markers.iter().all(|marker| !text.contains(marker));
        for exit in ["0", "2"] {
            rig.claude_says("auth_exit", exit);
            let ready = claude_probe(&rig.env, None, None).await.unwrap();
            assert_eq!(ready.signed_in, (exit == "0").then_some(true));
            assert!(clean(&format!("{ready:?}")), "{ready:?}");
            let known = KnownAgents::default();
            let listed = agent_availability(
                &AgentKind::Claude,
                &known,
                &rig.env,
                Some(&rig.account(&AgentKind::Claude)),
                None,
            )
            .await;
            let kept = format!(
                "{:?}",
                known.offered(
                    &AgentKind::Claude,
                    Some(&rig.account(&AgentKind::Claude)),
                    &ready.version
                )
            );
            assert!(clean(&kept), "{kept}");
            assert!(
                kept.contains("B18-CONTROL-MODEL"),
                "the account offer was kept: {kept}"
            );
            let frame = serde_json::to_string(&ServerMessage::Projects {
                projects: Vec::new(),
                agents: vec![listed],
            })
            .unwrap();
            assert!(clean(&frame), "{frame}");
            assert!(
                frame.contains("B18-CONTROL-MODEL"),
                "the ask was read: {frame}"
            );
        }
        rig.claude_says("version", "2.1.267 (Claude Code)\n");
        let refused = format!("{:?}", rig.start(&rig.project(), Some("hi")).await);
        assert!(clean(&refused), "{refused}");
    }

    /// **Only the two answers `auth status` gives are read as a sign-in**: exit 0
    /// with `loggedIn` true, exit 1 with it false. Anything else (another exit, no
    /// JSON, the two mismatched pairs) is unknown, and the start goes on.
    #[tokio::test]
    async fn any_other_auth_status_is_unknown_and_the_start_goes_on() {
        let rig = recording("unknown-auth");
        for (said, exit) in [
            ("{\n  \"loggedIn\": false\n}\n", "2"),
            ("Not logged in.\n", "1"),
            ("{\n  \"loggedIn\": false\n}\n", "0"),
            ("{\n  \"loggedIn\": true\n}\n", "1"),
        ] {
            rig.claude_says("auth", said);
            rig.claude_says("auth_exit", exit);
            assert_eq!(
                claude_probe(&rig.env, None, None).await.unwrap().signed_in,
                None,
                "{said:?} {exit}"
            );
            let result = rig.start(&rig.project(), Some("hi")).await;
            assert!(reached(&result), "{result:?}");
        }
        assert_eq!(rig.runs(), 4);
    }

    /// How many times the rig's claude was asked `auth status`.
    fn auth_checks(rig: &Rig) -> usize {
        rig.claude_runs()
            .lines()
            .filter(|run| *run == "auth status")
            .count()
    }

    /// Wait until the rig's claude has been asked `auth status` `n` times, failing the test after 10 s.
    async fn wait_for_auth_checks(rig: &Rig, n: usize) {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
        while auth_checks(rig) < n {
            assert!(
                tokio::time::Instant::now() < deadline,
                "auth status asked {} times, never {n}",
                auth_checks(rig)
            );
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }

    /// Start probes of the rig's claude ([`claude_probe`]), one on each of `accounts`, asked at once while its
    /// `auth status` is held; the sign-in each read once it is let go.
    async fn checks_at_once(
        rig: &Rig,
        accounts: &[Option<&crate::accounts::AccountEnv>],
    ) -> Vec<Option<bool>> {
        let hold = format!("{}.auth_hold", rig.claude.display());
        std::fs::write(&hold, "").unwrap();
        let claude = rig.claude.display().to_string();
        let asked = futures_util::future::join_all(accounts.iter().map(|account| async {
            claude_probe(&rig.env, *account, Some(&claude))
                .await
                .unwrap()
                .signed_in
        }));
        let release = async {
            wait_for_auth_checks(rig, 1).await;
            tokio::time::sleep(Duration::from_millis(300)).await;
            std::fs::remove_file(&hold).unwrap();
        };
        tokio::join!(asked, release).0
    }

    /// **Starts asked at once share one sign-in check**: ten starts arriving while a check of the same claude is running
    /// take its answer, so `auth status` runs once, not ten times.
    #[tokio::test]
    async fn sign_in_checks_asked_at_once_run_claude_once() {
        let rig = recording("auth-once");
        assert_eq!(
            checks_at_once(&rig, &[None; 10]).await,
            vec![Some(true); 10]
        );
        assert_eq!(auth_checks(&rig), 1);
    }

    #[tokio::test]
    async fn sign_in_checks_on_different_accounts_are_not_shared() {
        let rig = recording("auth-accounts");
        let account = |label: &str| {
            let row = crate::store::Account {
                slot_id: protocol::uid::new().unwrap(),
                provider_id: None,
                email: None,
                id: protocol::uid::new().unwrap(),
                agent: "claude".into(),
                label: label.into(),
            };
            crate::accounts::AccountEnv::for_account(&rig.root, &row)
                .unwrap()
                .unwrap()
        };
        let (a, b) = (account("A"), account("B"));
        let asked = [None, Some(&a), Some(&b), None, Some(&a), Some(&b)];
        assert_eq!(checks_at_once(&rig, &asked).await, vec![Some(true); 6]);
        assert_eq!(auth_checks(&rig), 3);
    }

    /// **A check asked after one has ended runs its own**: nothing is kept over time, so a sign-out is seen at the next
    /// start.
    #[tokio::test]
    async fn a_sign_in_check_after_one_has_ended_runs_its_own() {
        let rig = recording("auth-again");
        assert_eq!(
            start_signed_in(&rig.env, None, &rig.claude).await,
            Some(true)
        );
        rig.claude_says("auth", "{\n  \"loggedIn\": false\n}\n");
        rig.claude_says("auth_exit", "1");
        assert_eq!(
            start_signed_in(&rig.env, None, &rig.claude).await,
            Some(false)
        );
        assert_eq!(auth_checks(&rig), 2);
    }

    /// **Starts whose environments differ never share a check**: one that points Claude Code's sign-in store elsewhere
    /// is asked its own `auth status`.
    #[tokio::test]
    async fn start_checks_in_different_environments_are_not_shared() {
        let rig = recording("auth-env");
        let mut moved = rig.env.clone();
        moved.insert(
            OsString::from("CLAUDE_SECURESTORAGE_CONFIG_DIR"),
            rig.root.join("other-store").into_os_string(),
        );
        let hold = format!("{}.auth_hold", rig.claude.display());
        std::fs::write(&hold, "").unwrap();
        let asked = futures_util::future::join(
            start_signed_in(&rig.env, None, &rig.claude),
            start_signed_in(&moved, None, &rig.claude),
        );
        let release = async {
            wait_for_auth_checks(&rig, 2).await;
            std::fs::remove_file(&hold).unwrap();
        };
        assert_eq!(tokio::join!(asked, release).0, (Some(true), Some(true)));
        assert_eq!(auth_checks(&rig), 2);
    }

    /// **An account's own check never takes another's answer**: a check asked after a sign-out (an account's removal
    /// confirms its logout this way) while an earlier check, begun before the sign-out, is still running reads the
    /// sign-out itself.
    #[tokio::test]
    async fn a_check_outside_a_start_never_takes_a_running_checks_answer() {
        let rig = recording("auth-own");
        let hold = format!("{}.auth_hold", rig.claude.display());
        std::fs::write(&hold, "").unwrap();
        let before = claude_signed_in(&rig.env, None, &rig.claude);
        let after = async {
            wait_for_auth_checks(&rig, 1).await;
            rig.claude_says("auth", "{\n  \"loggedIn\": false\n}\n");
            rig.claude_says("auth_exit", "1");
            let asked = claude_signed_in(&rig.env, None, &rig.claude);
            let release = async {
                wait_for_auth_checks(&rig, 2).await;
                std::fs::remove_file(&hold).unwrap();
            };
            tokio::join!(asked, release).0
        };
        let (_, after) = tokio::join!(before, after);
        assert_eq!(after, Some(false));
        assert_eq!(auth_checks(&rig), 2);
    }

    /// **A shared check that fails answers every start that waited on it the same, and the next start asks again.**
    #[tokio::test]
    async fn a_failed_shared_check_answers_every_waiter_and_the_next_start_retries() {
        let rig = recording("auth-failed");
        rig.claude_says("auth", "Not logged in.\n");
        rig.claude_says("auth_exit", "2");
        assert_eq!(checks_at_once(&rig, &[None; 5]).await, vec![None; 5]);
        assert_eq!(auth_checks(&rig), 1);
        rig.claude_says("auth", "{\n  \"loggedIn\": true\n}\n");
        rig.claude_says("auth_exit", "0");
        assert_eq!(
            start_signed_in(&rig.env, None, &rig.claude).await,
            Some(true)
        );
        assert_eq!(auth_checks(&rig), 2);
    }

    #[tokio::test]
    async fn an_installed_agent_without_accounts_is_listed_without_running_it() {
        let rig = recording("no-accounts");
        let entry = agent_availability(
            &AgentKind::Claude,
            &KnownAgents::default(),
            &rig.env,
            None,
            rig.claude.to_str(),
        )
        .await;
        assert!(entry.available);
        assert_eq!(entry.signed_in, Some(false));
        assert!(entry.models.is_empty());
        assert!(rig.claude_runs().is_empty());
    }

    /// **A project list's agents carry the modes a start may name** (minor 88): Claude Code's and Codex's fixed
    /// menus, each with its `confirm`, from an installed agent only.
    #[tokio::test]
    async fn an_installed_claude_or_codex_lists_its_modes_and_one_that_is_not_lists_none() {
        async fn listed(rig: &Rig, agent: &AgentKind) -> AgentAvailability {
            AgentCheck {
                daemon: &rig.daemon,
                agent,
                environment: &rig.env,
                login_path: None,
                launcher: None,
                discover: false,
            }
            .availability(None)
            .await
        }
        let rig = recording("start-modes");
        let claude = listed(&rig, &AgentKind::Claude).await;
        assert!(claude.available);
        assert_eq!(
            claude
                .modes
                .iter()
                .map(|mode| (mode.value.as_str(), mode.confirm))
                .collect::<Vec<_>>(),
            [
                ("default", false),
                ("acceptEdits", false),
                ("plan", false),
                ("bypassPermissions", true)
            ]
        );
        let codex = listed(&rig, &AgentKind::Codex).await;
        assert!(codex.available);
        assert_eq!(
            codex
                .modes
                .iter()
                .map(|mode| (mode.value.as_str(), mode.confirm))
                .collect::<Vec<_>>(),
            [
                ("auto", false),
                ("read-only", false),
                ("plan", false),
                ("full-access", true)
            ]
        );
        let missing = listed(&rig, &AgentKind::Acp(protocol::acp::AcpProvider::QwenCode)).await;
        assert!(!missing.available);
        assert!(missing.modes.is_empty());
    }

    /// **An ACP agent lists the modes its newest run on this computer reported**, each `confirm` unless the provider
    /// calls it safe, and none while it has not run here.
    #[tokio::test]
    async fn an_acp_agent_lists_the_modes_its_newest_run_reported_and_none_before_one() {
        let rig = Rig::new("acp-start-modes", ANSWERING);
        let agent = AgentKind::ANTIGRAVITY;
        let check = AgentCheck {
            daemon: &rig.daemon,
            agent: &agent,
            environment: &rig.env,
            login_path: None,
            launcher: None,
            discover: false,
        };
        assert!(check.modes().is_empty(), "no run here yet");
        for (uid, updated, modes) in [
            (
                "01M97DWZCZGXV8SZEW3CV2P1B1",
                "2026-12-01T00:00:00Z",
                r#"[{"value":"old","label":"Old"}]"#,
            ),
            (
                "01M97DWZCZGXV8SZEW3CV2P1B2",
                "2026-12-02T00:00:00Z",
                r#"[{"value":"default","label":"Default"},{"value":"auto","label":"Auto"},{"value":"plan","label":"Plan"}]"#,
            ),
        ] {
            let conn = rig.daemon.store.write();
            conn.execute(
                "INSERT INTO codex_sessions(session_uid, session_id, cwd, lifecycle, created_at, updated_at, agent)
                 VALUES (?1, ?1, '/', 'live', ?2, ?2, ?3)",
                (uid, updated, agent.as_str()),
            )
            .unwrap();
            conn.execute(
                "INSERT INTO run_hosts(session_uid, request_id, initialize)
                 VALUES (?1, ?1, json_object('modes', json(?2)))",
                (uid, modes),
            )
            .unwrap();
        }
        assert_eq!(
            check
                .modes()
                .iter()
                .map(|mode| (mode.value.as_str(), mode.label.as_str(), mode.confirm))
                .collect::<Vec<_>>(),
            [
                ("default", "Default", false),
                ("auto", "Auto", true),
                ("plan", "Plan", false),
                ("full-access", "Full Access", true)
            ]
        );
    }

    /// The `run_hosts.initialize` row a start leaves, as the host's serializer writes it (`modes` is left out when empty).
    fn stored_start(modes: Vec<serde_json::Value>) -> String {
        serde_json::to_string(&protocol::host::InitializeAnswer {
            commands: vec![],
            models: vec![],
            account: protocol::host::Account {
                api_provider: None,
                authenticated_email: None,
            },
            claude_code_version: None,
            modes,
        })
        .unwrap()
    }

    /// Records a finished run of `agent` whose start left `initialize`.
    fn record_run(rig: &Rig, agent: &AgentKind, uid: &str, initialize: &str) {
        let conn = rig.daemon.store.write();
        conn.execute(
            "INSERT INTO codex_sessions(session_uid, session_id, cwd, lifecycle, created_at, updated_at, agent)
             VALUES (?1, ?1, '/', 'live', '2026-12-02T00:00:00Z', '2026-12-02T00:00:00Z', ?2)",
            (uid, agent.as_str()),
        )
        .unwrap();
        conn.execute(
            "INSERT INTO run_hosts(session_uid, request_id, initialize) VALUES (?1, ?1, ?2)",
            (uid, initialize),
        )
        .unwrap();
    }

    /// **An ACP agent that lists no mode of its own (Grok Build) offers Ask and Full Access at a start once it has run here**,
    /// as its run's menu does, and none before it has run. The run is stored as the host stores it. One that lists modes
    /// (Oh My Pi: default and plan) is offered those and Full Access.
    #[tokio::test]
    async fn an_acp_agent_that_lists_no_mode_offers_ask_and_full_access_once_it_has_run() {
        let rig = Rig::new("acp-start-modes-none", ANSWERING);
        let grok = AgentKind::Acp(protocol::acp::AcpProvider::Grok);
        let omp = AgentKind::Acp(protocol::acp::AcpProvider::Omp);
        let check = |agent| AgentCheck {
            daemon: &rig.daemon,
            agent,
            environment: &rig.env,
            login_path: None,
            launcher: None,
            discover: false,
        };
        let offered = |agent| {
            check(agent)
                .modes()
                .iter()
                .map(|mode| (mode.value.clone(), mode.confirm))
                .collect::<Vec<_>>()
        };
        assert!(offered(&grok).is_empty(), "no run here yet");
        record_run(
            &rig,
            &grok,
            "01M97DWZCZGXV8SZEW3CV2P1B3",
            &stored_start(vec![]),
        );
        assert_eq!(
            offered(&grok),
            [
                ("ask-first".to_string(), false),
                ("full-access".to_string(), true)
            ]
        );
        record_run(
            &rig,
            &omp,
            "01M97DWZCZGXV8SZEW3CV2P1B4",
            &stored_start(vec![
                serde_json::json!({"value": "default", "label": "Default"}),
                serde_json::json!({"value": "plan", "label": "Plan"}),
            ]),
        );
        assert_eq!(
            offered(&omp),
            [
                ("default".to_string(), false),
                ("plan".to_string(), false),
                ("full-access".to_string(), true)
            ]
        );
    }

    /// **What the user's shell start-up prints with no newline at its end does not
    /// reach the probe**: iTerm2's shell integration prints its escape codes so in
    /// every interactive shell. The PATH, the version and the sign-in are read as
    /// claude gave them.
    #[tokio::test]
    async fn start_up_output_with_no_newline_does_not_reach_the_probe() {
        let rig = recording("start-up-output");
        let profile = home_in(&rig.env).join(".profile");
        let read = std::fs::read_to_string(&profile).unwrap();
        std::fs::write(
            &profile,
            format!("printf '\\033]1337;ShellIntegrationVersion=23;shell=sh\\007'\n{read}"),
        )
        .unwrap();
        let ready = claude_probe(&rig.env, None, None).await.unwrap();
        assert_eq!(
            (ready.path, ready.version.as_str(), ready.signed_in),
            (rig.claude.clone(), "2.1.268", Some(true))
        );
        rig.claude_says("auth", AUTH_SIGNED_OUT);
        rig.claude_says("auth_exit", "1");
        assert_eq!(
            claude_probe(&rig.env, None, None).await.unwrap().signed_in,
            Some(false)
        );
    }

    /// **The models a minor-33 daemon offers, and a start that picks one, emitted
    /// by this build.** It is the contract for the apps' decoders of these fields.
    #[test]
    fn the_minor_33_wire_fixture_is_what_this_build_emits() {
        const FIXTURE: &str = include_str!("../../../fixtures/claude/minor-33-wire.json");
        let committed: serde_json::Value = serde_json::from_str(FIXTURE).unwrap();
        assert_eq!(
            derived_minor_33_wire(),
            committed,
            "the committed minor-33 wire contract no longer matches what this build emits. \
             Regenerate it with cargo test -p ccd --bin ccd -- --ignored \
             regenerate_the_minor_33_wire_fixture"
        );
    }

    /// **The folder question on the wire, emitted by this build**: a start without
    /// an answer and the `needs_trust` it gets, the start that answers, and the
    /// three folder-trust frames with the list they get. It is the contract for
    /// the apps' readers and writers of these frames.
    #[tokio::test]
    async fn the_folder_trust_wire_fixture_is_what_this_build_emits() {
        const FIXTURE: &str = include_str!("../../../fixtures/wire/folder-trust-wire.json");
        let committed: serde_json::Value = serde_json::from_str(FIXTURE).unwrap();
        assert_eq!(
            derived_folder_trust_wire().await,
            committed,
            "the committed folder-trust wire contract no longer matches what this build \
             emits. Regenerate it with cargo test -p ccd --bin ccd -- --ignored \
             regenerate_the_folder_trust_wire_fixture"
        );
    }

    /// Rewrite `fixtures/wire/folder-trust-wire.json` with what this build emits.
    #[tokio::test]
    #[ignore = "generator, not a gate"]
    async fn regenerate_the_folder_trust_wire_fixture() {
        let wire = serde_json::to_string_pretty(&derived_folder_trust_wire().await).unwrap();
        std::fs::write(
            concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../../fixtures/wire/folder-trust-wire.json"
            ),
            wire + "\n",
        )
        .unwrap();
    }

    /// From a start in a fresh folder, answered, then listed from the store. The
    /// folder's path, as asked and as resolved, and the answer's time are replaced
    /// by fixed values, so the fixture is the same on every machine.
    async fn derived_folder_trust_wire() -> serde_json::Value {
        const FOLDER: &str = "/tmp/ccd-folder-trust/my app";
        let rig = counting("trust-wire");
        let path = rig.project();
        let real = std::fs::canonicalize(&rig.project)
            .unwrap()
            .display()
            .to_string();
        let start = |request_id: &str, trust: Option<Trust>| {
            serde_json::to_value(ClientMessage::StartSession {
                request_id: request_id.into(),
                path: path.clone(),
                agent: AgentKind::Claude,
                prompt: Some("fix the tests".into()),
                worktree: None,
                model: None,
                trust,
                attachments: Vec::new(),
                effort: None,
                permission_mode: None,
                mode_confirmed: false,
            })
            .unwrap()
        };
        let needs_trust = ServerMessage::StartSessionResult {
            request_id: "r1".into(),
            result: rig.start_answering(&path, None).await,
        };
        rig.start_answering(&path, Some(Trust::NotTrusted)).await;
        let folders = rig
            .db
            .folder_trusts()
            .await
            .unwrap()
            .into_iter()
            .map(|answer| protocol::ws::FolderAnswer {
                answered_at: "2026-11-12T20:00:00Z".into(),
                ..answer
            })
            .collect();
        let frame = |message: ClientMessage| serde_json::to_value(message).unwrap();
        let wire = serde_json::json!({
            "start_session_request": start("r1", None),
            "start_session_needs_trust": serde_json::to_value(needs_trust).unwrap(),
            "start_session_answered_request": start("r2", Some(Trust::NotTrusted)),
            "list_folder_trust_request": frame(ClientMessage::ListFolderTrust {
                request_id: "t1".into(),
            }),
            "set_folder_trust_request": frame(ClientMessage::SetFolderTrust {
                request_id: "t2".into(),
                path: real.clone(),
                trust: Trust::Trusted,
            }),
            "forget_folder_trust_request": frame(ClientMessage::ForgetFolderTrust {
                request_id: "t3".into(),
                path: real.clone(),
            }),
            "folder_trust": serde_json::to_value(ServerMessage::FolderTrust {
                request_id: "t1".into(),
                folders,
            })
            .unwrap(),
        });
        serde_json::from_str(
            &wire
                .to_string()
                .replace(&real, FOLDER)
                .replace(&path, FOLDER),
        )
        .unwrap()
    }

    /// Rewrite `fixtures/claude/minor-33-wire.json` with what this build emits.
    #[test]
    #[ignore = "generator, not a gate"]
    fn regenerate_the_minor_33_wire_fixture() {
        let wire = serde_json::to_string_pretty(&derived_minor_33_wire()).unwrap();
        std::fs::write(
            concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../../fixtures/claude/minor-33-wire.json"
            ),
            wire + "\n",
        )
        .unwrap();
    }

    /// A project list whose agents carry what this build makes of the agents' own
    /// recorded answers (Claude Code signed out, Codex with an API key), and a start
    /// that names one of the models. From the recordings and fixed values, the
    /// computer named "this computer", so the fixture is the same on every machine.
    /// Claude Code's entry pairs the signed-out sentence with its recorded answer's
    /// models, for the apps' decoders; a list sends a signed-out Claude Code with none.
    fn derived_minor_33_wire() -> serde_json::Value {
        let claude = startable(
            &AgentKind::Claude,
            auth_reading(Some(1), AUTH_SIGNED_OUT.as_bytes()),
            offer_from(&AgentKind::Claude, &said(CLAUDE_SIGNED_OUT))
                .unwrap()
                .models,
            "this computer",
        );
        let codex_offer = offer_from(&AgentKind::Codex, &said(CODEX_API_KEY)).unwrap();
        let codex = AgentAvailability {
            agent: AgentKind::Codex,
            available: true,
            detail: None,
            models: codex_offer.models,
            signed_in: codex_offer.signed_in,
            modes: Vec::new(),
        };
        serde_json::json!({
            "projects": serde_json::to_value(ServerMessage::Projects {
                projects: vec![Project {
                    path: "/tmp/ccd-minor-33/app".into(),
                    name: "app".into(),
                    last_used: "2026-11-08T09:00:00.000Z".into(),
                    last_agent: AgentKind::Claude,
                    git_branch: Some("main".into()),
                    exists: true,
                }],
                agents: vec![claude, codex],
            })
            .unwrap(),
            "start_session_request": serde_json::to_value(ClientMessage::StartSession {
                request_id: "r1".into(),
                path: "/tmp/ccd-minor-33/app".into(),
                agent: AgentKind::Claude,
                prompt: Some("fix the tests".into()),
                worktree: None,
                model: Some("haiku".into()),
                trust: None,
                attachments: Vec::new(),
                effort: None,
                permission_mode: None,
                mode_confirmed: false,
            })
            .unwrap(),
        })
    }

    /// **A launch is never held up by another one.** On macOS a pipe ccd gives a child is made in
    /// two steps, and a child another thread starts between them keeps it open: a host started then
    /// held a probe's or another host's spawn until that host ended. For 20 seconds, six starters
    /// launch hosts that live 0.6 seconds (at most 45 alive each, reaped as they end) and three run
    /// probes; every launch is timed, and none may take 0.4 seconds. Linux makes its pipes in one
    /// step ([`crate::spawn`]), so there this holds with or without the lock.
    ///
    /// Run it on purpose and alone, never inside a parallel suite, where load rather than this
    /// defect decides its timings; it keeps at most 270 hosts alive. The race is rare, so one green
    /// run proves little: the evidence is red in some of several runs without the lock and green in
    /// all of several with it.
    /// `cargo test -p ccd --bin ccd -- --ignored --exact start_session::tests::a_launch_is_never_held_up_by_another`
    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    #[ignore = "starts hundreds of processes for 20 s and times launches: run alone, on purpose"]
    async fn a_launch_is_never_held_up_by_another() {
        let root = std::env::temp_dir().join(format!(
            "ccs-spawns.{}",
            &protocol::uid::new().unwrap()[20..]
        ));
        std::fs::create_dir_all(&root).unwrap();
        let environment: HashMap<OsString, OsString> = [
            ("HOME", root.as_os_str()),
            ("SHELL", OsStr::new("/bin/sh")),
            ("PATH", OsStr::new("/usr/bin:/bin")),
        ]
        .into_iter()
        .map(|(name, value)| (name.into(), value.into()))
        .collect();
        let environment = Arc::new(environment);
        let until = std::time::Instant::now() + Duration::from_secs(20);
        let hosts: Vec<_> = (0..6)
            .map(|n| {
                let (environment, root) = (Arc::clone(&environment), root.clone());
                let log = std::fs::File::create(root.join(format!("host-{n}.log"))).unwrap();
                tokio::task::spawn_blocking(move || {
                    let mut alive: Vec<tokio::process::Child> = Vec::new();
                    let mut slowest = Duration::ZERO;
                    while std::time::Instant::now() < until {
                        alive.retain_mut(|child| matches!(child.try_wait(), Ok(None)));
                        if alive.len() >= 45 {
                            std::thread::sleep(Duration::from_millis(1));
                            continue;
                        }
                        let host = [OsStr::new("/bin/sleep"), OsStr::new("0.6")];
                        let began = std::time::Instant::now();
                        let child = spawn_detached(
                            &environment,
                            None,
                            &host,
                            &root,
                            "host",
                            log.try_clone().unwrap(),
                            false,
                        )
                        .unwrap();
                        slowest = slowest.max(began.elapsed());
                        alive.push(child);
                    }
                    for mut child in alive {
                        let _ = child.start_kill();
                        let _ = child.try_wait();
                    }
                    slowest
                })
            })
            .collect();
        let probes: Vec<_> = (0..3)
            .map(|_| {
                let environment = Arc::clone(&environment);
                tokio::spawn(async move {
                    let mut slowest = Duration::ZERO;
                    while std::time::Instant::now() < until {
                        let began = std::time::Instant::now();
                        let probe = [OsStr::new("/usr/bin/true")];
                        assert!(probe_output(&environment, None, &probe).await.is_some());
                        slowest = slowest.max(began.elapsed());
                    }
                    slowest
                })
            })
            .collect();
        let mut host_slowest = Duration::ZERO;
        for host in hosts {
            host_slowest = host_slowest.max(host.await.unwrap());
        }
        let mut probe_slowest = Duration::ZERO;
        for probe in probes {
            probe_slowest = probe_slowest.max(probe.await.unwrap());
        }
        std::fs::remove_dir_all(&root).unwrap();
        assert!(
            host_slowest < Duration::from_millis(400),
            "a host's launch took {host_slowest:?}: held by a child started beside it"
        );
        assert!(
            probe_slowest < Duration::from_millis(400),
            "a probe took {probe_slowest:?}: held by a child started beside it"
        );
    }

    #[test]
    fn projects_agents_filter_keeps_core_three_installed_and_explicitly_configured_agents() {
        let mut config = protocol::config::Config::default();
        let avail = |agent: AgentKind, available: bool| AgentAvailability {
            agent,
            available,
            detail: None,
            models: Vec::new(),
            signed_in: None,
            modes: Vec::new(),
        };
        // Core 3 are always kept even when uninstalled.
        assert!(include_in_projects(
            &avail(AgentKind::Claude, false),
            &config
        ));
        assert!(include_in_projects(
            &avail(AgentKind::Codex, false),
            &config
        ));
        assert!(include_in_projects(
            &avail(AgentKind::ANTIGRAVITY, false),
            &config
        ));
        // Non-core agents are excluded when uninstalled and unconfigured,
        // included when installed OR explicitly configured in agent_bins.
        let extra = AgentKind::Unsupported("extra-acp".into());
        assert!(!include_in_projects(&avail(extra.clone(), false), &config));
        assert!(include_in_projects(&avail(extra.clone(), true), &config));
        config
            .agent_bins
            .insert("extra-acp".into(), "relative/bad/path".into());
        assert!(include_in_projects(&avail(extra, false), &config));
    }

    #[tokio::test]
    async fn check_agents_fetches_login_shell_path_only_once_per_wave() {
        let root =
            std::env::temp_dir().join(format!("cc-check-agents-{}", protocol::uid::new().unwrap()));
        let home = root.join("home");
        std::fs::create_dir_all(&home).unwrap();
        let counter = root.join("shell-calls.txt");
        // `/bin/sh -lc` executes `$HOME/.profile` on every login-shell spawn.
        std::fs::write(
            home.join(".profile"),
            format!("echo call >> \"{}\"\n", counter.display()),
        )
        .unwrap();

        let mut env = HashMap::new();
        env.insert(OsString::from("HOME"), home.as_os_str().to_os_string());
        env.insert(OsString::from("SHELL"), OsString::from("/bin/sh"));
        env.insert(OsString::from("PATH"), OsString::from("/usr/bin:/bin"));

        let accounts: Vec<Option<crate::accounts::AccountEnv>> =
            all_agents().iter().map(|_| None).collect();
        let mut rig = Rig::new("check", "exit 1");
        Arc::get_mut(&mut rig.daemon).unwrap().config = protocol::config::Config::default();
        let listed = check_agents(&rig.daemon, &env, &accounts, &[], true).await;
        let calls = std::fs::read_to_string(&counter).unwrap();
        let _ = std::fs::remove_dir_all(&root);
        assert_eq!(listed.len(), 3, "core three are always listed");
        assert_eq!(
            calls.lines().count(),
            1,
            "check_agents must spawn the login shell at most once to read PATH across all agents"
        );
    }
}
