//! An agent's accounts on this computer (N4, protocol minor 48).
//!
//! An account is a row in the store ([`crate::store::Account`]) and a folder of ccd's own, `<root>/accounts/<agent>/<id>/`
//! (0700), named only by the id ccd made. A start on it is given the folder in the one variable its agent reads for
//! that provider.
//!
//! The variable is set at exec, after the login shell's start-up files ([`AccountEnv::argv`]), so nothing those files
//! export can move a start off its account; `/usr/bin/env` execs the agent in its place, so the process ccd spawned
//! keeps its pid throughout.
//!
//! A named Claude Code account also drops the environment's credentials that outrank a stored login, so the account's
//! own sign-in is what pays. Claude Code's order (code.claude.com/docs/en/authentication, "Authentication precedence"):
//! a cloud provider (`CLAUDE_CODE_USE_BEDROCK`, `_VERTEX`, `_FOUNDRY`), `ANTHROPIC_AUTH_TOKEN`, `ANTHROPIC_API_KEY`,
//! `apiKeyHelper`, `CLAUDE_CODE_OAUTH_TOKEN`, a named profile (`ANTHROPIC_PROFILE`) or federation variables
//! (`ANTHROPIC_FEDERATION_RULE_ID` with `ANTHROPIC_ORGANIZATION_ID`; unsetting either stops them), then the stored
//! login. `apiKeyHelper` and an active `oidc_federation` profile are settings and files, not the environment, and stay
//! the person's. Codex's documentation (learn.chatgpt.com/docs/auth) names no environment credential that outranks its
//! home's login, so a Codex account drops nothing.

use protocol::fsperm::private_json;
use std::collections::HashMap;
use std::ffi::OsString;
use std::os::unix::fs::DirBuilderExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use protocol::agent::AgentKind;

use crate::store::Account;

mod history;
mod login;
mod opencode;
mod profile;
mod runner;
pub(crate) mod sandboxes;
pub(crate) use runner::{LoginFlow, LoginInput};
pub(crate) mod spread;
pub(crate) use history::{carry_transcript, Transcript};
pub(crate) use login::{
    bind_verified, clean_slots, log_login_failure, login_provider, staged_login,
};

/// `agent`'s ACP provider when it keeps accounts (`supports_accounts`), its account facts read from its spec.
fn account_spec(agent: &str) -> Option<&'static protocol::acp::spec::AcpSpec> {
    protocol::acp::AcpProvider::from_wire(agent)
        .map(|provider| provider.spec())
        .filter(|spec| spec.capabilities.supports_accounts)
}

/// The provider's logout argv, using the same credential store as its login.
fn logout_args<'a>(agent: &str, program: &'a Path) -> Vec<&'a std::ffi::OsStr> {
    let mut args = vec![program.as_os_str()];
    if let Some(spec) = account_spec(agent) {
        args.extend(spec.account_logout.iter().map(std::ffi::OsStr::new));
    } else {
        if agent == "claude" {
            args.push(std::ffi::OsStr::new("auth"));
        }
        args.push(std::ffi::OsStr::new("logout"));
        if agent == "codex" {
            args.extend(CODEX_STORE.map(std::ffi::OsStr::new));
        }
    }
    args
}

/// Keep named Codex sessions on the same credential store as their staged login.
pub(crate) fn codex_store<'a>(
    account: Option<&AccountEnv>,
) -> impl Iterator<Item = &'a std::ffi::OsStr> {
    let args: &'a [&str] = if account.is_some() { &CODEX_STORE } else { &[] };
    args.iter().map(std::ffi::OsStr::new)
}
const CODEX_STORE: [&str; 2] = ["-c", r#"cli_auth_credentials_store="file""#];

/// The variable that points `agent` at an account's folder: Claude Code's and Codex's, else its provider's
/// `account_env_var` (Antigravity's whole home, which the host gives agy as its `--gemini-dir`; Grok's `GROK_HOME`).
fn variable(agent: &str) -> Option<&'static str> {
    match agent {
        "claude" => Some("CLAUDE_SECURESTORAGE_CONFIG_DIR"),
        "codex" => Some("CODEX_HOME"),
        _ => account_spec(agent).and_then(|spec| spec.account_env_var),
    }
}

/// The environment's credentials that outrank `agent`'s stored login (see the module's note).
fn outranking(agent: &str) -> &'static [&'static str] {
    match agent {
        "claude" => &[
            "CLAUDE_CODE_USE_BEDROCK",
            "CLAUDE_CODE_USE_VERTEX",
            "CLAUDE_CODE_USE_FOUNDRY",
            "ANTHROPIC_AUTH_TOKEN",
            "ANTHROPIC_API_KEY",
            "CLAUDE_CODE_OAUTH_TOKEN",
            "CLAUDE_CODE_OAUTH_REFRESH_TOKEN",
            "CLAUDE_CODE_OAUTH_SCOPES",
            "ANTHROPIC_PROFILE",
            "ANTHROPIC_FEDERATION_RULE_ID",
        ],
        _ => account_spec(agent).map_or(&[], |spec| spec.account_outranking),
    }
}

/// The longest label kept, in characters.
const LABEL_MAX: usize = 64;

/// An account's folder, as a start on it is given it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct AccountEnv {
    id: String,
    variable: &'static str,
    outranking: &'static [&'static str],
    folder: PathBuf,
}

/// The programs of the agents on this computer, as a start would find them.
#[derive(Debug, Clone, Copy, Default)]
pub(crate) struct Agents<'a> {
    pub(crate) codex: Option<&'a Path>,
    pub(crate) claude: Option<&'a Path>,
    /// Antigravity's `agy`, which signs its accounts in and out by its own ACP calls, never by a command of its own.
    pub(crate) agy: Option<&'a Path>,
    /// Each other ACP provider that keeps accounts and signs in by a command of its own (`account_login`), found.
    pub(crate) acp: &'a [(protocol::acp::AcpProvider, PathBuf)],
}

impl Agents<'_> {
    /// The program of the agent `agent` names (`codex`, `claude`, or an ACP provider in `acp`).
    pub(crate) fn path(&self, agent: &str) -> Option<&Path> {
        match agent {
            "antigravity" => self.agy,
            "codex" => self.codex,
            "claude" => self.claude,
            _ => self
                .acp
                .iter()
                .find(|(provider, _)| provider.wire_name() == agent)
                .map(|(_, path)| path.as_path()),
        }
    }
}

/// An agent's name as a person reads it.
fn product(agent: &str) -> String {
    AgentKind::from_str_lossy(agent).product_name().to_string()
}

/// Older releases linked the external CLI home's entries into the slot.
fn detach_legacy_links(folder: &Path, agent: &str) -> std::io::Result<()> {
    for entry in std::fs::read_dir(folder)? {
        let entry = entry?;
        let name = entry.file_name();
        let kind = entry.file_type()?;
        if kind.is_symlink() {
            let shared = match agent {
                "claude" => name.to_str().is_some_and(|s| profile::ENTRIES.contains(&s)),
                "codex" => name == "config.toml",
                _ => false,
            };
            if !shared {
                match std::fs::remove_file(entry.path()) {
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                    other => other?,
                }
            }
        } else if agent == "opencode" && name == "opencode" && kind.is_dir() {
            detach_legacy_links(&entry.path(), "")?;
        }
    }
    Ok(())
}

impl AccountEnv {
    /// `account`'s folder under `root`, made (0700) when it is not there yet. None for an agent with no such variable.
    pub(crate) fn for_account(
        root: &Path,
        account: &Account,
    ) -> std::io::Result<Option<AccountEnv>> {
        Self::for_slot(root, &account.agent, &account.id, &account.slot_id)
    }

    pub(crate) fn for_slot(
        root: &Path,
        agent: &str,
        id: &str,
        slot: &str,
    ) -> std::io::Result<Option<Self>> {
        let Some(variable) = variable(agent) else {
            return Ok(None);
        };
        if !protocol::uid::is_well_formed(slot) {
            return Err(std::io::Error::other("an account id ccd did not make"));
        }
        let accounts = root.join("accounts");
        let provider = accounts.join(agent);
        let folder = provider.join(slot);
        for dir in [&accounts, &provider, &folder] {
            protocol::fsperm::private_dir(dir)?;
        }
        detach_legacy_links(&folder, agent)?;
        Ok(Some(Self {
            id: id.into(),
            variable,
            outranking: outranking(agent),
            folder,
        }))
    }

    pub(crate) fn for_session(
        store: &crate::store::Store,
        root: &Path,
        agent: &AgentKind,
        uid: &str,
    ) -> anyhow::Result<Option<Self>> {
        match store.run_home(uid)? {
            Some((id, slot)) => Ok(Self::for_slot(root, agent.as_str(), &id, &slot)?),
            None => Ok(None),
        }
    }

    /// The account `agent`'s starts use now, read once per start; None when no account is selected.
    pub(crate) fn active(
        store: &crate::store::Store,
        root: &Path,
        agent: &AgentKind,
    ) -> anyhow::Result<Option<AccountEnv>> {
        match store.active_account(agent.as_str())? {
            Some(account) => Ok(AccountEnv::for_account(root, &account)?),
            None => Ok(None),
        }
    }

    /// Codex reads the shared configuration and keeps its credentials and history in the slot.
    pub(crate) fn link_shared(&self, environment: &HashMap<OsString, OsString>) {
        if self.variable != "CODEX_HOME" {
            return;
        }
        let dir = environment
            .get(std::ffi::OsStr::new("CODEX_HOME"))
            .map(PathBuf::from)
            .or_else(|| {
                environment
                    .get(std::ffi::OsStr::new("HOME"))
                    .map(|home| Path::new(home).join(".codex"))
            });
        let Some(config) = dir
            .map(|dir| dir.join("config.toml"))
            .filter(|p| p.is_file())
        else {
            return;
        };
        let destination = self.folder.join("config.toml");
        if let Err(err) = std::os::unix::fs::symlink(config, destination) {
            if err.kind() != std::io::ErrorKind::AlreadyExists {
                crate::log_error!("could not share the Codex configuration: {err}");
            }
        }
    }

    pub(crate) async fn prepare_claude(
        &self,
        environment: &HashMap<OsString, OsString>,
    ) -> std::io::Result<()> {
        if self.variable != "CLAUDE_SECURESTORAGE_CONFIG_DIR" {
            return Ok(());
        }
        let (home, config) = crate::start_session::claude_directories(environment).await?;
        let dir = config.clone().unwrap_or_else(|| home.join(".claude"));
        let profile = config.unwrap_or(home).join(".claude.json");
        let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(2);
        loop {
            match profile::share(&self.folder, &dir, &profile) {
                Err(e)
                    if e.kind() == std::io::ErrorKind::AlreadyExists
                        && tokio::time::Instant::now() < deadline =>
                {
                    tokio::time::sleep(std::time::Duration::from_millis(25)).await;
                }
                result => return result,
            }
        }
    }

    /// The account's home, as its agent is given it.
    pub(crate) fn folder(&self) -> &Path {
        &self.folder
    }

    /// The account's id, as a run records it.
    pub(crate) fn id(&self) -> &str {
        &self.id
    }

    pub(crate) fn row_and_slot(&self) -> (&str, &str) {
        (
            &self.id,
            self.folder
                .file_name()
                .and_then(|s| s.to_str())
                .expect("a validated slot id"),
        )
    }

    /// The argv a launch runs its agent behind: `/usr/bin/env -u <outranking>… NAME=<folder>`, run by the login
    /// shell's `exec` after its start-up files.
    pub(crate) fn argv(&self) -> Vec<OsString> {
        let mut setting = OsString::from(self.variable);
        setting.push("=");
        setting.push(&self.folder);
        let mut argv = vec![OsString::from("/usr/bin/env")];
        for name in self.outranking {
            argv.extend([OsString::from("-u"), OsString::from(name)]);
        }
        argv.push(setting);
        if self.variable == "COPILOT_HOME" {
            argv.push("COPILOT_DISABLE_KEYTAR=1".into());
            let mut gh = OsString::from("GH_CONFIG_DIR=");
            gh.push(self.folder.join("gh"));
            argv.push(gh);
        }
        if self.variable == "GEMINI_HOME" {
            argv.push("AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1".into());
            argv.push("SSH_CONNECTION=127.0.0.1 0 127.0.0.1 0".into());
        }
        if self.variable == "HERMES_HOME" {
            let mut shared = OsString::from("HERMES_SHARED_AUTH_DIR=");
            shared.push(self.folder.join("shared"));
            argv.push(shared);
        }
        if self.variable == "XDG_DATA_HOME" {
            let mut state = OsString::from("XDG_STATE_HOME=");
            state.push(self.folder.join("state"));
            argv.push(state);
            let mut cache = OsString::from("XDG_CACHE_HOME=");
            cache.push(self.folder.join("cache"));
            argv.push(cache);
            let mut config = OsString::from("XDG_CONFIG_HOME=");
            config.push(self.folder.join("config"));
            argv.push(config);
        }
        if self.variable == "CLAUDE_SECURESTORAGE_CONFIG_DIR" {
            let mut config = OsString::from("CLAUDE_CONFIG_DIR=");
            config.push(&self.folder);
            argv.push(config);
        }
        argv
    }
}

/// agy's folders that hold a session's own files, under its home: each file or folder there named for the session's id,
/// alone or before a `.` (`<id>.db`, `<id>.db-wal`, `<id>/`, `<id>.pbtxt`), measured on agy 1.5.15 (2026-11-26): with
/// them copied into another signed-in home, the session resumes there with its conversation.
const AGY_CONVERSATIONS: &str = "antigravity-cli/conversations";
const AGY_SESSION_FOLDERS: [&str; 3] = [
    "antigravity-cli/brain",
    "antigravity-cli/annotations",
    AGY_CONVERSATIONS,
];

/// The HOME agy's print mode reads an account's folder from: `<folder>/.home`, whose `.gemini` is a link to the folder
/// itself (`..`), as agy's print mode takes no folder but `HOME/.gemini` (U7, 2026-11-26). So agy reads the account's
/// own sign-in, with no copy of it, and all it writes there lands in the account's folder, which goes whole, link and
/// all, when the account is removed. Made the first time it is asked for.
pub(crate) fn agy_print_home(folder: &Path) -> std::io::Result<PathBuf> {
    let home = folder.join(".home");
    protocol::fsperm::private_dir(&home)?;
    let gemini = home.join(".gemini");
    match std::os::unix::fs::symlink("..", &gemini) {
        Ok(()) => {}
        Err(e)
            if e.kind() == std::io::ErrorKind::AlreadyExists
                && std::fs::read_link(&gemini)? == Path::new("..") => {}
        Err(e) => return Err(e),
    }
    Ok(home)
}

/// Moves agy's session `id` from the home `from` into the home `to`: `to`'s files of that session are removed, then
/// `from`'s copied in, so the session resumed in `to` is the one it left in `from`. Nothing else in either home is
/// touched, and `from` keeps its copy. A link is neither followed nor copied. An id that is not one plain name, or a
/// session with no conversation file in `from` (`conversations/<id>.db`), moves nothing and is refused before anything
/// in `to` is removed.
pub(crate) fn carry_agy_session(from: &Path, to: &Path, id: &str) -> std::io::Result<()> {
    plain_agy_session(id)?;
    if !history::real_directory(&from.join("antigravity-cli"))?
        || !history::real_directory(&from.join(AGY_CONVERSATIONS))?
        || !from
            .join(AGY_CONVERSATIONS)
            .join(format!("{id}.db"))
            .symlink_metadata()
            .is_ok_and(|m| m.is_file())
    {
        return Err(std::io::Error::other(
            "agy has no conversation file for it on the account it is on; choose that account again to carry on",
        ));
    }
    for folder in AGY_SESSION_FOLDERS {
        history::real_directory(&from.join(folder))?;
    }
    protocol::fsperm::private_dir(&to.join("antigravity-cli"))?;
    remove_agy_session(to, id)?;
    for folder in AGY_SESSION_FOLDERS {
        let Ok(entries) = std::fs::read_dir(from.join(folder)) else {
            continue;
        };
        for entry in entries
            .flatten()
            .filter(|entry| agy_session_named(&entry.file_name(), id))
        {
            std::fs::DirBuilder::new()
                .recursive(true)
                .mode(0o700)
                .create(to.join(folder))?;
            copy_tree(from, to, &Path::new(folder).join(entry.file_name()))?;
        }
    }
    Ok(())
}

/// Removes agy's session `id` from the home `home`: each file or folder in agy's session folders named for it. A link
/// is not followed. An id that is not one plain name, or a session folder that is not a folder, removes nothing and is
/// refused.
pub(crate) fn remove_agy_session(home: &Path, id: &str) -> std::io::Result<()> {
    plain_agy_session(id)?;
    for folder in AGY_SESSION_FOLDERS {
        history::real_directory(&home.join(folder))?;
    }
    for folder in AGY_SESSION_FOLDERS {
        let Ok(entries) = std::fs::read_dir(home.join(folder)) else {
            continue;
        };
        for entry in entries
            .flatten()
            .filter(|entry| agy_session_named(&entry.file_name(), id))
        {
            if entry.file_type()?.is_dir() {
                std::fs::remove_dir_all(entry.path())?;
            } else {
                std::fs::remove_file(entry.path())?;
            }
        }
    }
    Ok(())
}

/// An error unless agy's session id `id` is one plain name.
fn plain_agy_session(id: &str) -> std::io::Result<()> {
    if id.is_empty() || id.starts_with('.') || id.contains('/') {
        return Err(std::io::Error::other(
            "agy named its session with more than a name",
        ));
    }
    Ok(())
}

/// Whether `name` is one of session `id`'s files or folders: the id alone or before a `.`.
fn agy_session_named(name: &std::ffi::OsStr, id: &str) -> bool {
    name.to_str().is_some_and(|name| {
        name.strip_prefix(id)
            .is_some_and(|rest| rest.is_empty() || rest.starts_with('.'))
    })
}

/// `from`, a file or a folder with everything in it, copied to `to`; a link is left out.
fn copy_tree(from: &Path, to: &Path, path: &Path) -> std::io::Result<()> {
    let source = from.join(path);
    let kind = std::fs::symlink_metadata(&source)?.file_type();
    if kind.is_dir() {
        protocol::fsperm::private_dir(&to.join(path))?;
        for entry in std::fs::read_dir(source)? {
            copy_tree(from, to, &path.join(entry?.file_name()))?;
        }
    } else if kind.is_file() {
        history::copy_transcript_file(from, to, path)?;
    }
    Ok(())
}

/// A device's ask about accounts, answered with every account and each agent's active one once the ask's change is
/// made. An unknown agent, or an id that is not one of the agent's, is refused and nothing changes; a refusal names the
/// request it answers (`AccountsRefused`).
pub(crate) fn answer(
    store: &crate::store::Store,
    message: protocol::ws::ClientMessage,
) -> protocol::ws::ServerMessage {
    use protocol::ws::ClientMessage;
    let request_id = request_id(&message);
    match message {
        ClientMessage::ListAccounts { .. } => {}
        ClientMessage::UpdateAccountSettings {
            agent,
            account_id,
            enabled,
            position,
            spread,
            ..
        } => {
            if variable(agent.as_str()).is_none() {
                return refused(request_id, "This agent has no separate accounts.".into());
            }
            if let Err(err) =
                store.update_placement(&agent, account_id.as_deref(), enabled, position, spread)
            {
                return refused(request_id, err.to_string());
            }
        }
        ClientMessage::ActivateAccount { agent, .. } if variable(agent.as_str()).is_none() => {
            return refused(
                request_id,
                "This agent has no accounts on this computer.".into(),
            );
        }
        ClientMessage::ActivateAccount {
            agent,
            account_id,
            new_sessions_only,
            ..
        } => match if new_sessions_only {
            store.select_account(agent.as_str(), &account_id)
        } else {
            store.activate_account(agent.as_str(), &account_id)
        } {
            Ok(true) => {}
            Ok(false) => {
                return refused(
                    request_id,
                    format!(
                        "That account isn't one of {}'s accounts on this computer.",
                        product(agent.as_str())
                    ),
                )
            }
            Err(err) => return unavailable(request_id, "choose the account", err),
        },
        _ => unreachable!("only the account frames are answered here"),
    }
    listing(store, Some(request_id))
}

/// The request an accounts ask names.
pub(crate) fn request_id(message: &protocol::ws::ClientMessage) -> String {
    use protocol::ws::ClientMessage;
    match message {
        ClientMessage::ListAccounts { request_id }
        | ClientMessage::ContinueAccount { request_id, .. }
        | ClientMessage::UpdateAccountSettings { request_id, .. }
        | ClientMessage::AddAccount { request_id, .. }
        | ClientMessage::ActivateAccount { request_id, .. } => request_id.clone(),
        _ => unreachable!("only the account frames are answered here"),
    }
}

pub(crate) fn listing(
    store: &crate::store::Store,
    request_id: Option<String>,
) -> protocol::ws::ServerMessage {
    let accounts = match store.accounts() {
        Ok(accounts) => accounts,
        Err(err) => {
            return unavailable(
                request_id.clone().unwrap_or_default(),
                "read the accounts",
                err,
            )
        }
    };
    let mut active = Vec::new();
    let mut settings = Vec::new();
    let keeping = protocol::acp::AcpProvider::ALL
        .iter()
        .filter(|provider| provider.spec().capabilities.supports_accounts)
        .map(|provider| AgentKind::Acp(*provider));
    for agent in [AgentKind::Claude, AgentKind::Codex]
        .into_iter()
        .chain(keeping)
    {
        match store.placement(&agent) {
            Ok(Some(prefs)) => settings.push(prefs),
            Ok(None) => {}
            Err(err) => {
                return unavailable(request_id.unwrap_or_default(), "read account settings", err)
            }
        }
        match store.active_account(agent.as_str()) {
            Ok(Some(account)) => active.push(protocol::ws::ActiveAccount {
                agent,
                account_id: account.id,
            }),
            Ok(None) => {}
            Err(err) => {
                return unavailable(
                    request_id.clone().unwrap_or_default(),
                    "read the accounts",
                    err,
                )
            }
        }
    }
    protocol::ws::ServerMessage::Accounts {
        facts_retry_after_ms: None,
        signed_in_account_id: None,
        request_id,
        accounts: accounts
            .into_iter()
            .map(|account| protocol::ws::AgentAccount {
                sandboxes: sandboxes::token(&account.id).is_some(),
                provider_id: account.provider_id,
                same_as: None,
                id: account.id,
                agent: AgentKind::from_str_lossy(&account.agent),
                label: account.label,
                signed_in: None,
                signing_in: false,
                facts_pending: false,
                facts: None,
                email: account.email,
            })
            .collect(),
        active,

        settings,
    }
}

pub(crate) fn checks_usage(agent: &AgentKind) -> bool {
    match agent {
        AgentKind::Claude | AgentKind::Codex => true,
        AgentKind::Acp(provider) => {
            *agent == AgentKind::ANTIGRAVITY
                || !matches!(
                    provider.spec().account_usage,
                    protocol::acp::spec::AccountUsage::Unread
                )
        }
        AgentKind::Unsupported(_) => false,
    }
}

/// What the ACP provider `spec` says of the plan and usage of the account in `home`, as its `account_usage` reads
/// them, with its program at `program`. None when the provider did not answer, or not as it is read. `held` is what
/// was read of the account before.
pub(crate) async fn read_provider_usage(
    environment: &HashMap<OsString, OsString>,
    home: &AccountEnv,
    program: &Path,
    spec: &protocol::acp::spec::AcpSpec,
    held: Option<protocol::ws::AccountFacts>,
) -> Option<protocol::ws::AccountFacts> {
    use protocol::acp::spec::{AccountUsage, PlanUsage};
    // An account the program is not signed in with, such as a sign-in of the other Grok major, is neither started nor
    // asked of an endpoint.
    if matches!(spec.account_usage, AccountUsage::Authenticate { .. })
        && provider_signed_in(environment, home, Some(program), spec).await == Some(false)
    {
        return None;
    }
    // The plan is asked of the provider once: asking starts the provider, whose sign-in the asking may renew. The
    // windows are asked of its endpoint each time; with no sign-in it takes (none, or one that has expired), no figure
    // read before is current.
    if let (Some(held), AccountUsage::Authenticate { windows, .. }) = (&held, spec.account_usage) {
        return match ask_first(windows, home).await {
            None => Some(protocol::ws::AccountFacts {
                windows: Vec::new(),
                ..held.clone()
            }),
            Some(usage) => Some(protocol::ws::AccountFacts {
                windows: usage?.windows,
                read_at: protocol::time::now_rfc3339(),
                ..held.clone()
            }),
        };
    }
    let plan_only = |plan: Option<&serde_json::Value>| {
        let plan = plan?.as_str()?.trim();
        (!plan.is_empty()).then(|| PlanUsage {
            plan: Some(plan.to_owned()),
            windows: Vec::new(),
            limits_available: None,
        })
    };
    let usage = match spec.account_usage {
        AccountUsage::Unread => None,
        AccountUsage::Command { args, parse } => {
            let output = status_output(environment, home, program, args).await?;
            parse(&serde_json::from_str(&output).ok()?)
        }
        AccountUsage::Endpoint(endpoint) => ask_endpoint(endpoint, home).await?,
        AccountUsage::Authenticate {
            args,
            method,
            plan,
            plan_method,
            windows,
        } => {
            let (reply, asked) = crate::acp_probe::authenticated(
                spec,
                environment,
                program,
                home,
                args,
                method,
                plan_method.0,
            )
            .await?;
            let mut usage = plan_only(reply.pointer(plan))
                .or_else(|| plan_only(asked.pointer(plan_method.1)))?;
            if let Some(Some(read)) = ask_first(windows, home).await {
                usage.windows = read.windows;
            }
            Some(usage)
        }
        AccountUsage::Subscription => opencode::usage(home.folder()).await,
    }?;
    Some(protocol::ws::AccountFacts {
        provider_id: None,
        email: None,
        plan: usage.plan,
        windows: usage.windows,
        limits_available: usage.limits_available,
        read_at: protocol::time::now_rfc3339(),
    })
}

/// What `endpoint` says of the account in `home`: none for an account with no sign-in the endpoint takes, `Some(None)`
/// for a read that failed. The token goes only to the endpoint's fixed address.
async fn ask_endpoint(
    endpoint: protocol::acp::spec::UsageEndpoint,
    home: &AccountEnv,
) -> Option<Option<protocol::acp::spec::PlanUsage>> {
    let token = (endpoint.token)(home.folder())?.into();
    let reply = match endpoint.body {
        Some(body) => login::bearer_post(endpoint.url, &token, body).await,
        None => login::bearer_user(endpoint.url, &token).await,
    };
    Some(reply.ok().and_then(|reply| (endpoint.parse)(&reply)))
}

/// What the first of `endpoints` that takes the account's sign-in says of it, as [`ask_endpoint`] reads it.
async fn ask_first(
    endpoints: &[protocol::acp::spec::UsageEndpoint],
    home: &AccountEnv,
) -> Option<Option<protocol::acp::spec::PlanUsage>> {
    for endpoint in endpoints {
        if let Some(read) = ask_endpoint(*endpoint, home).await {
            return Some(read);
        }
    }
    None
}

struct CachedFacts {
    facts: Option<protocol::ws::AccountFacts>,
    identity_confirmed: bool,
    measured: std::time::Instant,
    attempted: std::time::Instant,
}

impl CachedFacts {
    fn reported(&self) -> Option<protocol::ws::AccountFacts> {
        let mut facts = self.facts.clone()?;
        if !self.identity_confirmed {
            facts.provider_id = None;
            facts.email = None;
        }
        Some(facts)
    }
}

/// Cached readings keyed by account ID.
#[derive(Default)]
pub(crate) struct Facts {
    known: std::sync::Mutex<HashMap<String, CachedFacts>>,
    /// Each account's last sign-in status ([`with_signed_in`]), read behind every
    /// accounts call; an account not read yet has none, so its row says nothing of its sign-in.
    signed: std::sync::Mutex<HashMap<String, Option<bool>>>,
    /// When the sign-ins were last read (none when a call may have changed one since), and how many times a call has
    /// so asked: a read begun before such a call is kept but not taken for fresh.
    signed_at: std::sync::Mutex<(Option<std::time::Instant>, u64)>,
    /// A refresh is running, and whether a call asked for another after it.
    pub(crate) refresh_lock: tokio::sync::Mutex<()>,
    reading: std::sync::Mutex<std::collections::HashSet<String>>,
    /// Keys forgotten while being read: that read found the old sign-in's facts, so it is not kept.
    dropped: std::sync::Mutex<std::collections::HashSet<String>>,
}

/// How long what an account says of itself is shown without reading it again.
pub(crate) const FACTS_FRESH: std::time::Duration = std::time::Duration::from_secs(60);

/// How long what a provider's endpoint said of an account is shown without asking it again.
const ENDPOINT_FRESH: std::time::Duration = std::time::Duration::from_secs(300);

/// How long what `agent` said of an account's usage is shown without reading it again: a provider's endpoint, or its
/// subscription's, is asked every five minutes, its own command and the rest each minute ([`FACTS_FRESH`]).
pub(crate) fn usage_fresh(agent: &AgentKind) -> std::time::Duration {
    match agent {
        AgentKind::Acp(provider)
            if matches!(
                provider.spec().account_usage,
                protocol::acp::spec::AccountUsage::Endpoint(_)
                    | protocol::acp::spec::AccountUsage::Authenticate { .. }
                    | protocol::acp::spec::AccountUsage::Subscription
            ) =>
        {
            ENDPOINT_FRESH
        }
        _ => FACTS_FRESH,
    }
}

/// How long one read of an account may take: an app-server started, two questions, ended.
const FACTS_WAIT: std::time::Duration = std::time::Duration::from_secs(20);

impl Facts {
    /// Whether what is held for `key` was read, or tried, `fresh` ago or longer, or is not held.
    pub(crate) fn older_than(&self, key: &str, fresh: std::time::Duration) -> bool {
        self.known
            .lock()
            .unwrap()
            .get(key)
            .is_none_or(|r| r.attempted.elapsed() >= fresh)
    }

    /// The keys among `keys` held for less than [`FACTS_FRESH`] are left; each other one not being read now is
    /// claimed for a read and returned.
    pub(crate) fn claim_stale(&self, keys: &[String]) -> Vec<String> {
        let known = self.known.lock().unwrap();
        let mut reading = self.reading.lock().unwrap();
        keys.iter()
            .filter(|key| {
                known
                    .get(*key)
                    .is_none_or(|r| r.attempted.elapsed() >= FACTS_FRESH)
            })
            .filter(|key| reading.insert((*key).clone()))
            .cloned()
            .collect()
    }

    /// The last reading, with identity only when the latest probe confirmed it.
    pub(crate) fn get(&self, key: &str) -> Option<protocol::ws::AccountFacts> {
        self.known.lock().unwrap().get(key)?.reported()
    }

    pub(crate) fn read(&self, key: &str, facts: Option<protocol::ws::AccountFacts>) {
        self.finish_read(key, facts, false);
    }

    /// A failed probe is throttled like any other attempt. Its last good sample keeps its original
    /// age for spread decisions. A verified different identity must never inherit the old sample.
    pub(crate) fn failed_read(&self, key: &str, identity: Option<protocol::ws::AccountFacts>) {
        self.finish_read(key, identity, true);
    }

    fn finish_read(&self, key: &str, facts: Option<protocol::ws::AccountFacts>, failed: bool) {
        let mut dropped = self.dropped.lock().unwrap();
        if !dropped.remove(key) {
            let mut known = self.known.lock().unwrap();
            let now = std::time::Instant::now();
            match known.get_mut(key) {
                Some(held)
                    if failed
                        && held.facts.as_ref().is_some_and(|previous| {
                            facts.as_ref().is_none_or(|new| {
                                new.provider_id == previous.provider_id
                                    && new.email == previous.email
                            })
                        }) =>
                {
                    held.identity_confirmed = facts.is_some();
                    held.attempted = now
                }
                _ => {
                    known.insert(
                        key.to_owned(),
                        CachedFacts {
                            identity_confirmed: facts.is_some(),
                            facts,
                            measured: now,
                            attempted: now,
                        },
                    );
                }
            }
        }
        self.reading.lock().unwrap().remove(key);
    }

    /// What the last accounts listing said of the account `id`'s sign-in, as the apps' account rows say it; none when
    /// it was not read yet or its agent could not say.
    pub(crate) fn signed_in(&self, id: &str) -> Option<bool> {
        self.signed.lock().unwrap().get(id).copied().flatten()
    }

    /// When the sign-ins are to be read again (never read, read [`FACTS_FRESH`] ago, or a call may have changed one):
    /// the count of such calls the read begins at, for [`Facts::keep_signed`].
    pub(crate) fn signed_stale(&self) -> Option<u64> {
        let (at, asked) = *self.signed_at.lock().unwrap();
        at.is_none_or(|at| at.elapsed() >= FACTS_FRESH)
            .then_some(asked)
    }

    /// A call may have changed a sign-in (an account added, removed, or a sign-in ended): the next refresh reads them.
    pub(crate) fn forget_signed(&self) {
        let mut signed_at = self.signed_at.lock().unwrap();
        *signed_at = (None, signed_at.1 + 1);
    }

    /// `key`'s usage windows, as last held; none when nothing is held for it.
    pub(crate) fn windows(&self, key: &str) -> Vec<protocol::ws::UsageWindow> {
        self.known
            .lock()
            .unwrap()
            .get(key)
            .and_then(|r| r.facts.as_ref())
            .map(|facts| facts.windows.clone())
            .unwrap_or_default()
    }

    /// What is held for `key` is as old as [`FACTS_FRESH`], so the next refresh reads it again.
    #[cfg(test)]
    pub(crate) fn age(&self, key: &str) {
        if let Some(r) = self.known.lock().unwrap().get_mut(key) {
            r.attempted -= FACTS_FRESH;
            r.measured -= FACTS_FRESH;
        }
    }

    /// `key`'s held usage windows as its agent has just said some of them (Codex's sparse rolling update): each window
    /// `windows` names replaces the held one of its length, one it does not name is kept, and the rest of what is held,
    /// and when it was read, kept. Whether anything was held to update: an account with nothing held is left to its
    /// read.
    pub(crate) fn update_windows(
        &self,
        key: &str,
        windows: Vec<protocol::ws::UsageWindow>,
    ) -> bool {
        let mut known = self.known.lock().unwrap();
        let Some(facts) = known.get_mut(key).and_then(|r| r.facts.as_mut()) else {
            return false;
        };
        facts.windows.retain(|held| {
            !windows
                .iter()
                .any(|said| said.window_minutes == held.window_minutes)
        });
        facts.windows.extend(windows);
        facts.windows.sort_by_key(|window| window.window_minutes);
        true
    }

    pub(crate) fn set_signed(&self, id: &str, value: bool) {
        self.signed
            .lock()
            .unwrap()
            .insert(id.to_owned(), Some(value));
    }

    /// What is held for `key`, its facts and its sign-in, goes (its sign-in changed, or it was removed).
    pub(crate) fn forget(&self, key: &str) {
        let mut dropped = self.dropped.lock().unwrap();
        self.known.lock().unwrap().remove(key);
        self.signed.lock().unwrap().remove(key);
        if self.reading.lock().unwrap().contains(key) {
            dropped.insert(key.to_string());
        }
    }

    /// What `listing` ([`with_signed_in`]'s, begun at `asked`, [`Facts::signed_stale`]) says of each account's sign-in,
    /// kept for the answers that follow; nothing is kept if a call has asked for another read since it began.
    pub(crate) fn keep_signed(&self, listing: &protocol::ws::ServerMessage, asked: u64) {
        if let protocol::ws::ServerMessage::Accounts { accounts, .. } = listing {
            let mut signed_at = self.signed_at.lock().unwrap();
            // A call asked for another read since this one began: what it found may be older than that call.
            if signed_at.1 != asked {
                return;
            }
            let mut signed = self.signed.lock().unwrap();
            for account in accounts {
                signed.insert(account.id.clone(), account.signed_in);
            }
            signed_at.0 = Some(std::time::Instant::now());
        }
    }

    /// `reply`, an accounts listing, with what is held: each account's sign-in as last read, each account's facts,
    /// with duplicate identities marked among accounts for the same provider.
    pub(crate) fn told(
        &self,
        mut reply: protocol::ws::ServerMessage,
    ) -> protocol::ws::ServerMessage {
        let protocol::ws::ServerMessage::Accounts {
            accounts,
            facts_retry_after_ms,
            ..
        } = &mut reply
        else {
            return reply;
        };
        let signed = self.signed.lock().unwrap();
        let known = self.known.lock().unwrap();
        *facts_retry_after_ms = accounts
            .iter()
            .filter_map(|row| known.get(&row.id))
            .map(|r| {
                FACTS_FRESH
                    .saturating_sub(r.attempted.elapsed())
                    .as_nanos()
                    .div_ceil(1_000_000) as u64
            })
            .max();
        for account in accounts.iter_mut() {
            if let Some(&signed_in) = signed.get(&account.id) {
                account.signed_in = signed_in;
            }
            account.facts_pending =
                checks_usage(&account.agent) && !known.contains_key(&account.id);
            account.facts = known.get(&account.id).and_then(CachedFacts::reported);
        }
        let mut people: HashMap<String, String> = HashMap::new();
        for row in accounts.iter_mut().filter(|r| r.agent == AgentKind::Claude) {
            if let Some(facts) = &row.facts {
                if let Some(id) = &facts.provider_id {
                    match people.entry(id.clone()) {
                        std::collections::hash_map::Entry::Occupied(name) => {
                            row.same_as = Some(name.get().clone())
                        }
                        std::collections::hash_map::Entry::Vacant(entry) => {
                            entry.insert(
                                row.email
                                    .as_ref()
                                    .or(facts.email.as_ref())
                                    .unwrap_or(&row.label)
                                    .clone(),
                            );
                        }
                    }
                }
            }
        }
        reply
    }
}

pub(crate) async fn read_claude_facts(
    environment: &HashMap<OsString, OsString>,
    account: &AccountEnv,
    claude: &Path,
) -> Option<protocol::ws::AccountFacts> {
    claude_login(environment, account, claude).await.flatten()
}

/// An authenticated reading, an explicit sign-out, or no trustworthy answer.
pub(crate) async fn claude_login(
    environment: &HashMap<OsString, OsString>,
    account: &AccountEnv,
    claude: &Path,
) -> Option<Option<protocol::ws::AccountFacts>> {
    let probe = profile::Probe::new().ok()?;
    let (exit, status) = probe
        .status(environment, account, claude, FACTS_WAIT)
        .await?;
    if exit.code() == Some(1) && status["loggedIn"] == false {
        return Some(None);
    }
    if !exit.success() || status["loggedIn"] != true {
        return None;
    }
    let expected = status["email"].as_str().filter(|s| !s.trim().is_empty());
    let person = match expected.and_then(|email| probe.person(Some(email))) {
        Some(person) => Some(person),
        None => {
            probe
                .wait_for_person(environment, account, claude, expected)
                .await
        }
    };
    let (provider_id, email) = person.unzip();
    Some(Some(protocol::ws::AccountFacts {
        provider_id,
        limits_available: None,
        email,
        plan: status["subscriptionType"].as_str().map(str::to_string),
        windows: Vec::new(),
        read_at: protocol::time::now_rfc3339(),
    }))
}

/// Only ccd's account ID suffix and fixed diagnostic categories belong in this log.
pub(crate) fn log_usage_failure(provider: &str, id: &str, reason: impl std::fmt::Display) {
    let suffix = if protocol::uid::is_well_formed(id) {
        &id[id.len() - 4..]
    } else {
        "unknown"
    };
    crate::log_error!("usage read failed provider={provider} account={suffix} reason={reason}");
}

/// Report at most one error for a completed command; keep any figures its stdout supplied.
pub(crate) fn check_usage_reply(
    provider: &str,
    id: &str,
    status: std::process::ExitStatus,
    problem: Option<&'static str>,
) {
    if !status.success() {
        log_usage_failure(provider, id, login::Failure::Exit(status.code()));
    } else if let Some(reason) = problem {
        log_usage_failure(provider, id, reason);
    }
}

/// What Claude Code at `claude` says of its plan's limits for the account in the folder `account` supplies, asked through the agent host's short `--usage` launch (cc-agent-host/src/usage.rs) with the account's variables:
/// whether plan limits apply, its plan, and each plan-wide window it names (five hours, seven days). None when the
/// host did not answer within [`FACTS_WAIT`].
pub(crate) async fn read_claude_usage(
    environment: &HashMap<OsString, OsString>,
    account: &AccountEnv,
    claude: &Path,
    host: &Path,
) -> Option<(bool, Option<String>, Vec<protocol::ws::UsageWindow>)> {
    let args = [
        host.as_os_str(),
        std::ffi::OsStr::new("--usage"),
        claude.as_os_str(),
    ];
    let mut command =
        crate::start_session::account_command(environment, Some(account), &args).await;
    command
        .current_dir(protocol::home_dir())
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null());
    let output = crate::start_session::usage_output(command, FACTS_WAIT)
        .await
        .inspect_err(|reason| log_usage_failure("claude", account.id(), reason))
        .ok()?;
    // Only the last line is the host's; the shell may have written a banner.
    let text = String::from_utf8_lossy(&output.stdout);
    let reading = text
        .lines()
        .last()
        .ok_or("empty-reply")
        .and_then(|line| serde_json::from_str(line).map_err(|_| "invalid-json"))
        .and_then(|value| claude_windows(&value).ok_or("missing-field"));
    let problem = match &reading {
        Err(reason) => Some(*reason),
        Ok((true, _, windows)) if windows.is_empty() => Some("missing-window"),
        _ => None,
    };
    check_usage_reply("claude", account.id(), output.status, problem);
    output.status.success().then(|| reading.ok()).flatten()
}

fn claude_windows(
    said: &serde_json::Value,
) -> Option<(bool, Option<String>, Vec<protocol::ws::UsageWindow>)> {
    let windows = said["windows"]
        .as_array()?
        .iter()
        .filter_map(|window| {
            let minutes = match window["name"].as_str()? {
                "five_hour" => 5 * 60,
                "seven_day" => 7 * 24 * 60,
                _ => return None,
            };
            let used = window["utilization"].as_f64()?.clamp(0.0, 100.0);
            // Only a truly full window rules this account out of placement.
            let used_percent = if used >= 100.0 {
                100
            } else {
                (used.round() as u32).min(99)
            };
            Some(protocol::ws::UsageWindow {
                used_percent,
                window_minutes: minutes,
                resets_at: window["resets_at"].as_i64()?,
            })
        })
        .collect();
    Some((
        said["available"].as_bool()?,
        said["plan"].as_str().map(str::to_string),
        windows,
    ))
}

/// What the codex at `codex` says of the account whose home `account` supplies: its email and
/// plan (`account/read`) and its usage windows (`account/rateLimits/read`), asked of an app-server started in that
/// home and ended once it has answered. None when it could not be asked or did not answer within [`FACTS_WAIT`]. With
/// `renew`, Codex renews the account's login first.
pub(crate) async fn read_facts(
    environment: &HashMap<OsString, OsString>,
    account: &AccountEnv,
    codex: &Path,
    usage: Option<&crate::store::Store>,
    renew: bool,
) -> Option<protocol::ws::AccountFacts> {
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt};
    let initialize = concat!(
        r#"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"codeconnect-ccd","title":"CodeConnect daemon","version":"0"}}}"#,
        "\n",
    );
    let asking = format!(
        concat!(
            r#"{{"method":"initialized"}}"#,
            "\n",
            r#"{{"id":2,"method":"account/read","params":{{"refreshToken":{}}}}}"#,
            "\n",
            r#"{{"id":3,"method":"account/rateLimits/read","params":{{}}}}"#,
            "\n",
        ),
        renew
    );
    let mut args = vec![codex.as_os_str(), std::ffi::OsStr::new("app-server")];
    args.extend(codex_store(Some(account)));
    let mut command =
        crate::start_session::account_command(environment, Some(account), &args).await;
    command
        .current_dir(protocol::home_dir())
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null());
    let failed = |reason: &'static str| {
        if usage.is_some() {
            log_usage_failure("codex", account.id(), reason);
        }
    };
    let mut child = crate::spawn::spawn(&mut command)
        .inspect_err(|_| failed("spawn"))
        .ok()?;
    let asked = async {
        let mut stdin = child.stdin.take().ok_or("pipe")?;
        stdin
            .write_all(initialize.as_bytes())
            .await
            .map_err(|_| "write")?;
        let mut lines = tokio::io::BufReader::new(child.stdout.take().ok_or("pipe")?).lines();
        let (mut said_account, mut said_limits) = (None, None);
        while said_account.is_none() || (usage.is_some() && said_limits.is_none()) {
            let line = lines
                .next_line()
                .await
                .map_err(|_| "read")?
                .ok_or("incomplete-reply")?;
            // What the user's shell prints as it starts is not the agent's.
            let Ok(value) = serde_json::from_str::<serde_json::Value>(&line) else {
                continue;
            };
            // An answer is its result; a refusal or a null is no facts.
            if !value["result"].is_object() {
                if value["id"] == 2 || (usage.is_some() && value["id"] == 3) {
                    return Err("provider-refused");
                }
                continue;
            }
            match value["id"].as_u64() {
                Some(1) => stdin
                    .write_all(asking.as_bytes())
                    .await
                    .map_err(|_| "write")?,
                Some(2) => said_account = Some(value["result"].clone()),
                Some(3) => said_limits = Some(value["result"].clone()),
                _ => {}
            }
        }
        drop(stdin);
        let account_read = said_account.ok_or("missing-field")?;
        let limits = said_limits.unwrap_or_default();
        let windows = codex_windows(&limits["rateLimits"]);
        if let Some(store) = usage {
            if !limits["rateLimits"].is_object() {
                return Err("missing-field");
            }
            if let Err(err) =
                store.codex_limit_read(Some(account.id()), &limits["rateLimits"], &windows)
            {
                crate::log_error!("could not record Codex account exhaustion: {err:#}");
            }
        }
        Ok(protocol::ws::AccountFacts {
            provider_id: None,
            limits_available: None,
            email: account_read["account"]["email"]
                .as_str()
                .map(str::to_string),
            plan: account_read["account"]["planType"]
                .as_str()
                .map(str::to_string),
            windows,
            read_at: protocol::time::now_rfc3339(),
        })
    };
    let facts = tokio::time::timeout(FACTS_WAIT, asked)
        .await
        .unwrap_or(Err("timeout"))
        .inspect_err(|reason| failed(reason))
        .ok();
    // A signed-in app-server keeps running: it is ended, with what it started, answered or not.
    crate::start_session::end_agent(&mut child).await;
    facts
}

/// The usage windows Codex's `rateLimits` names (`account/rateLimits/read`'s answer, `account/rateLimits/updated`'s
/// word): its primary and secondary, each that it gives.
pub(crate) fn codex_windows(limits: &serde_json::Value) -> Vec<protocol::ws::UsageWindow> {
    let window = |window: &serde_json::Value| {
        Some(protocol::ws::UsageWindow {
            used_percent: u32::try_from(window["usedPercent"].as_u64()?).ok()?,
            window_minutes: window["windowDurationMins"].as_u64()?,
            resets_at: window["resetsAt"].as_i64()?,
        })
    };
    ["primary", "secondary"]
        .iter()
        .filter_map(|which| window(&limits[which]))
        .collect()
}

/// How a sign-in going is ended: it is sent where to say its login's group is gone.
type Ending = tokio::sync::oneshot::Sender<tokio::sync::oneshot::Sender<()>>;

/// The sign-in a computer is running, by its number, and how to end it. One at a time: the agent's callback is one port.
#[derive(Default)]
pub(crate) struct SignIns {
    slots: tokio::sync::Mutex<()>,
    /// The one going: its number, its account, and how to end it.
    going: std::sync::Mutex<Option<(u64, String, Ending)>>,
    count: std::sync::atomic::AtomicU64,
}

/// How long a sign-in may wait for the person in the browser before its login is ended.
pub(crate) const SIGN_IN_WAIT: std::time::Duration = std::time::Duration::from_secs(600);

/// `reply`, an accounts listing, with each account's `signed_in` as its agent says with its home: Codex's
/// `login status`, requiring a credential in the account directory; Claude Code's `auth status`, its config
/// directory the account's folder; Antigravity's agy, asked as a start asks it, in the account's folder. Not known
/// for an agent not on this computer.
pub(crate) async fn with_signed_in(
    rows: &[Account],
    environment: &HashMap<OsString, OsString>,
    agents: Agents<'_>,
    mut reply: protocol::ws::ServerMessage,
) -> protocol::ws::ServerMessage {
    let protocol::ws::ServerMessage::Accounts { accounts, .. } = &mut reply else {
        return reply;
    };
    let root = protocol::root_dir();
    // Every account asked at once: each ask is a login shell and the agent's own start.
    let asked = accounts.iter_mut().map(|account| {
        let row = rows.iter().find(|row| row.id == account.id);
        let root = &root;
        async move {
            let Some(row) = row else { return };
            if let Some(spec) = account_spec(&row.agent) {
                if let Ok(Some(home)) = AccountEnv::for_account(root, row) {
                    account.signed_in =
                        provider_signed_in(environment, &home, agents.path(&row.agent), spec).await;
                }
                return;
            }
            let (Some(program), Ok(Some(home))) =
                (agents.path(&row.agent), AccountEnv::for_account(root, row))
            else {
                return;
            };
            if row.agent == "claude" {
                account.signed_in =
                    crate::start_session::claude_signed_in(environment, Some(&home), program).await;
                return;
            }
            let signed_in =
                crate::start_session::codex_signed_in(environment, Some(&home), program).await;
            // Signed in with no credential in the account's own home: Codex keeps it in the computer's
            // credential store, shared, so this account is not separate.
            account.signed_in = Some(signed_in && home.folder().join("auth.json").is_file());
        }
    });
    futures_util::future::join_all(asked).await;
    reply
}

/// The providers whose models alone `agent`'s runs on `home` use, where the agent offers others too: an OpenCode
/// account's subscription's ([`opencode::Choice::providers`]), given to a run's start (`StartOptions::model_providers`);
/// none for any other account.
pub(crate) fn model_providers(agent: &AgentKind, home: Option<&AccountEnv>) -> Vec<String> {
    match home {
        Some(home) if *agent == AgentKind::Acp(protocol::acp::AcpProvider::OpenCode) => {
            opencode::subscription(home.folder())
                .map(|saved| {
                    saved
                        .choice
                        .providers()
                        .iter()
                        .map(|provider| provider.to_string())
                        .collect()
                })
                .unwrap_or_default()
        }
        _ => Vec::new(),
    }
}

/// The models, best first, the service of `agent`'s account `home` serves it, where the service lists them: an OpenCode
/// account's ChatGPT subscription's ([`opencode::served_models`]), given to a run's start (`StartOptions::served_models`);
/// none for any other account.
pub(crate) async fn served_models(agent: &AgentKind, home: Option<&AccountEnv>) -> Vec<String> {
    match home {
        Some(home) if *agent == AgentKind::Acp(protocol::acp::AcpProvider::OpenCode) => {
            opencode::served_models(home.folder()).await
        }
        _ => Vec::new(),
    }
}

/// The models of `listed`, as `agent` offered them on `home` (its own listing, or a session's menu), that the account
/// can use: an OpenCode account's subscription's alone ([`opencode::subscription_models`]); every other agent's, all.
pub(crate) fn account_models(
    agent: &AgentKind,
    home: &AccountEnv,
    listed: Vec<protocol::ws::AgentModel>,
) -> Vec<protocol::ws::AgentModel> {
    if *agent == AgentKind::Acp(protocol::acp::AcpProvider::OpenCode) {
        opencode::subscription_models(home.folder(), listed)
    } else {
        listed
    }
}

/// What a registry provider's account says of its sign-in, as its spec reads it (`account_status`): a file in its home
/// that holds more than an empty `{}`, or its own command's answer, run in its home with its program at `program`;
/// None when it is not read, or its command did not answer within [`FACTS_WAIT`]. OpenCode's is its subscription in
/// its own store ([`opencode::subscription`]), read with no OpenCode run.
pub(crate) async fn provider_signed_in(
    environment: &HashMap<OsString, OsString>,
    home: &AccountEnv,
    program: Option<&Path>,
    spec: &protocol::acp::spec::AcpSpec,
) -> Option<bool> {
    use protocol::acp::spec::AccountStatus;
    match spec.account_status {
        AccountStatus::Unread if spec.provider == protocol::acp::AcpProvider::Antigravity => {
            crate::start_session::agy_offer(
                &crate::start_session::KnownAgents::default(),
                environment,
                program?,
                Some(home),
            )
            .await
            .and_then(|offer| offer.signed_in)
        }
        AccountStatus::Unread if spec.provider == protocol::acp::AcpProvider::OpenCode => {
            Some(opencode::subscription(home.folder()).is_some())
        }
        AccountStatus::Unread => None,
        AccountStatus::File(name, valid) => {
            let read = if spec.provider == protocol::acp::AcpProvider::Copilot {
                protocol::acp::providers::copilot::read_config
            } else {
                private_json
            };
            match read(&home.folder().join(name)) {
                Ok(value) if spec.provider == protocol::acp::AcpProvider::Grok && valid(&value) => {
                    // A grok takes only its own major's sign-in; with no version read, the file's word stands.
                    let installed = match program {
                        Some(program) => crate::acp_probe::version_check_cached(
                            spec,
                            None,
                            None,
                            environment,
                            program,
                        )
                        .await
                        .ok()
                        .flatten(),
                        None => None,
                    };
                    Some(installed.is_none_or(|version| {
                        protocol::acp::providers::grok::takes_sign_in(&value, version.number.0)
                    }))
                }
                Ok(value) => Some(valid(&value)),
                Err(err)
                    if matches!(
                        err.kind(),
                        std::io::ErrorKind::NotFound | std::io::ErrorKind::InvalidData
                    ) || err.raw_os_error() == Some(libc::ELOOP) =>
                {
                    Some(false)
                }
                Err(_) => None,
            }
        }
        AccountStatus::Command(args, reads) => {
            let output = status_output(environment, home, program?, args).await?;
            Some(reads(&output))
        }
    }
}

async fn status_output(
    environment: &HashMap<OsString, OsString>,
    home: &AccountEnv,
    program: &Path,
    args: &[&str],
) -> Option<String> {
    let argv: Vec<_> = std::iter::once(program.as_os_str())
        .chain(args.iter().map(std::ffi::OsStr::new))
        .collect();
    let mut command = crate::start_session::account_command(environment, Some(home), &argv).await;
    command
        .current_dir(protocol::home_dir())
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null());
    let output = crate::start_session::agent_output(command, FACTS_WAIT).await?;
    output
        .status
        .success()
        .then(|| String::from_utf8_lossy(&output.stdout).into_owned())
}

/// Supervise a staged login until the provider exits or the owning connection ends it.
#[allow(clippy::too_many_arguments)]
async fn login_in_slot(
    store: &crate::store::Store,
    sign_ins: &Arc<SignIns>,
    environment: &HashMap<OsString, OsString>,
    program: &Path,
    request_id: String,
    account: &Account,
    home: &AccountEnv,
    wait: std::time::Duration,
    prompt: Option<runner::Prompt>,
    args: &[&str],
) -> anyhow::Result<tokio::task::JoinHandle<anyhow::Result<String>>> {
    let (browser, mut child) =
        runner::BrowserLogin::start(environment, account, home, program, args).await?;
    let (end, mut ended) = tokio::sync::oneshot::channel::<tokio::sync::oneshot::Sender<()>>();
    let mine = sign_ins
        .count
        .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    if let Some((_, _, earlier)) =
        sign_ins
            .going
            .lock()
            .unwrap()
            .replace((mine, account.id.clone(), end))
    {
        let _ = earlier.send(tokio::sync::oneshot::channel().0);
    }
    if let Err(err) = store.record_login_process(&account.slot_id, child.id()) {
        drop(browser);
        crate::start_session::end_agent(&mut child).await;
        sign_ins.forget(mine);
        return Err(err.context("CodeConnect could not record the sign-in process."));
    }
    let sign_ins = Arc::clone(sign_ins);
    Ok(tokio::spawn(async move {
        let mut told = None;
        let outcome = tokio::select! {
            biased;
            ending = &mut ended => {
                told = ending.ok();
                Err(anyhow::anyhow!("Sign-in cancelled."))
            }
            _ = tokio::time::sleep(wait) => Err(anyhow::anyhow!("Sign-in timed out. Try again.")),
            result = browser.interact(&request_id, prompt, &mut child) => result,
        };
        // Close our pipe ends or PTY master before reaping. A terminal application can still
        // be flushing its final screen when it receives the termination signal.
        drop(browser);
        crate::start_session::end_agent(&mut child).await;
        sign_ins.forget(mine);
        if let Some(told) = told {
            let _ = told.send(());
        }
        outcome
    }))
}

impl SignIns {
    /// The sign-in numbered `mine` is over: it is no longer the one going.
    fn forget(&self, mine: u64) {
        let mut going = self.going.lock().unwrap();
        if going.as_ref().is_some_and(|(number, _, _)| *number == mine) {
            *going = None;
        }
    }

    /// `reply`, an accounts listing, with the account a sign-in is going for marked `signing_in`.
    pub(crate) fn marked(
        &self,
        mut reply: protocol::ws::ServerMessage,
    ) -> protocol::ws::ServerMessage {
        let going = self
            .going
            .lock()
            .unwrap()
            .as_ref()
            .map(|(_, account, _)| account.clone());
        if let (protocol::ws::ServerMessage::Accounts { accounts, .. }, Some(going)) =
            (&mut reply, going)
        {
            for account in accounts.iter_mut().filter(|account| account.id == going) {
                account.signing_in = true;
            }
        }
        reply
    }

    /// Wait for the owned login group to end before its staged folder can be removed.
    async fn end(&self, account_id: Option<&str>) {
        let going = {
            let mut going = self.going.lock().unwrap();
            match going.as_ref() {
                Some((_, account, _)) if account_id.is_none_or(|id| account == id) => going.take(),
                _ => None,
            }
        };
        if let Some((_, _, end)) = going {
            let (told, gone) = tokio::sync::oneshot::channel();
            if end.send(told).is_ok() {
                let _ = gone.await;
            }
        }
    }
}

/// How long an agent's logout may take before the removal is refused.
const LOGOUT_WAIT: std::time::Duration = std::time::Duration::from_secs(30);

/// Unlink a credential relative to real directories under the daemon root, including any provider subdirectory.
fn remove_credential(root: &Path, agent: &str, id: &str, name: &str) -> std::io::Result<()> {
    use std::ffi::CString;
    use std::os::fd::{AsRawFd, FromRawFd};

    if !protocol::uid::is_well_formed(id) {
        return Err(std::io::Error::other("an account id ccd did not make"));
    }
    let mut dir = std::fs::File::open(root)?;
    let mut parents = name.split('/');
    let file = CString::new(parents.next_back().unwrap())?;
    for part in ["accounts", agent, id].into_iter().chain(parents) {
        let part = CString::new(part)?;
        // Hold each directory open so replacing its path with a link cannot redirect the unlink.
        let flags = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC;
        let fd = unsafe { libc::openat(dir.as_raw_fd(), part.as_ptr(), flags) };
        if fd == -1 {
            return Err(std::io::Error::last_os_error());
        }
        dir = unsafe { std::fs::File::from_raw_fd(fd) };
    }
    if unsafe { libc::unlinkat(dir.as_raw_fd(), file.as_ptr(), 0) } == -1 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(())
}

/// Signs the account out and drops its row and active choice. Its home can hold local conversations.
pub(crate) async fn remove_with(
    store: &crate::store::Store,
    sign_ins: &SignIns,
    environment: &HashMap<OsString, OsString>,
    agents: Agents<'_>,
    request_id: String,
    account_id: String,
) -> protocol::ws::ServerMessage {
    let account = match store.accounts() {
        Ok(accounts) => accounts
            .into_iter()
            .find(|account| account.id == account_id),
        Err(err) => return unavailable(request_id, "read the accounts", err),
    };
    let Some(account) = account else {
        return refused(
            request_id,
            "That account is no longer on this computer.".into(),
        );
    };
    match store.account_in_use(&account.id) {
        Ok(false) => {}
        Ok(true) => {
            // A click moves no session while Spread usage is on, and a session clicked away moves with a message it takes
            // while idle ([`crate::switch::moves`]).
            let words = "Sessions are still using this account. To move them, turn off Spread usage, click another \
                         signed-in account, then message each session when it’s idle."
                .into();
            return refused_as(request_id, "accounts_in_use", words);
        }
        Err(err) => return unavailable(request_id, "read the account's sessions", err),
    }
    // A sign-in held for it is ended first, so no credential lands in its home after it is gone.
    sign_ins.end(Some(&account.id)).await;
    let home = match AccountEnv::for_account(&protocol::root_dir(), &account) {
        Ok(Some(home)) => home,
        Ok(None) => {
            return refused(
                request_id,
                "This account's agent can't be signed in from here.".into(),
            )
        }
        Err(err) => return unavailable(request_id, "find the account's folder", err.into()),
    };
    match logout_home(environment, agents, &account.agent, &home).await {
        Ok(()) => remove_row(store, &account, request_id),
        Err(err) => refused_as(request_id, "accounts_unavailable", err.to_string()),
    }
}

async fn logout_home(
    environment: &HashMap<OsString, OsString>,
    agents: Agents<'_>,
    agent: &str,
    home: &AccountEnv,
) -> anyhow::Result<()> {
    use anyhow::{anyhow, ensure, Context};
    let program = agents.path(agent).filter(|path| path.is_file());
    let files = match agent {
        "codex" if program.is_none() => Some(&["auth.json"][..]),
        "antigravity" if program.is_some() => None,
        _ => account_spec(agent)
            .filter(|spec| program.is_none() || spec.account_logout.is_empty())
            .map(|spec| spec.account_credentials),
    };
    if let Some(files) = files {
        for name in files {
            match remove_credential(&protocol::root_dir(), agent, home.row_and_slot().1, name) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => {
                    return Err(e)
                        .context("CodeConnect couldn't clear the account's files. Try again.")
                }
            }
        }
        // OpenCode 2 keeps its sign-in in the database that holds its sessions: the sign-in goes, the sessions stay.
        if agent == "opencode" {
            opencode::clear_sign_in(home.folder())
                .context("CodeConnect couldn't clear the account's files. Try again.")?;
        }
        ensure!(
            files
                .iter()
                .all(|name| missing_file(&home.folder().join(name))),
            "CodeConnect couldn't clear the account's files. Try again."
        );
        return Ok(());
    }
    if agent == "antigravity" {
        let agy = agents.agy.context("Antigravity is not installed.")?;
        let mut signing = crate::start_session::AcpChild::agy(environment, agy, home)
            .context("Antigravity could not start.")?;
        let reply = tokio::time::timeout(LOGOUT_WAIT, async {
            signing
                .call(
                    "initialize",
                    serde_json::json!({"protocolVersion":1, "clientCapabilities":{}}),
                )
                .await?;
            signing.call("logout", serde_json::json!({})).await
        })
        .await;
        signing.end().await;
        ensure!(matches!(reply, Ok(Some(said)) if said.get("result").is_some()), "Antigravity couldn't sign the account out, so nothing was removed. Try removing it again.");
        let offer = crate::start_session::agy_offer(
            &crate::start_session::KnownAgents::default(),
            environment,
            agy,
            Some(home),
        )
        .await;
        ensure!(
            offer.and_then(|o| o.signed_in) == Some(false),
            "Antigravity couldn't confirm the account is signed out. Try removing it again."
        );
        return Ok(());
    }
    if agent == "codex" && missing_file(&home.folder().join("auth.json")) {
        return Ok(());
    }
    let program =
        program.ok_or_else(|| anyhow!("{} isn't installed on this computer.", product(agent)))?;
    let mut logout = crate::start_session::account_command(
        environment,
        Some(home),
        &logout_args(agent, program),
    )
    .await;
    logout
        .current_dir(protocol::home_dir())
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null());
    crate::start_session::agent_output(logout, LOGOUT_WAIT).await;
    let out = if agent == "claude" {
        crate::start_session::claude_signed_in(environment, Some(home), program).await
            == Some(false)
    } else if let Some(spec) = account_spec(agent) {
        provider_signed_in(environment, home, Some(program), spec).await == Some(false)
    } else {
        missing_file(&home.folder().join("auth.json"))
    };
    ensure!(
        out,
        "{} couldn't sign the account out, so nothing was removed. Try removing it again.",
        product(agent)
    );
    Ok(())
}

fn remove_row(
    store: &crate::store::Store,
    account: &Account,
    request_id: String,
) -> protocol::ws::ServerMessage {
    if let Err(err) = store.remove_account(&account.id) {
        return unavailable(request_id, "remove the account", err);
    }
    sandboxes::forget(&account.id);
    // The remaining accounts' sign-ins are what is held; the read behind the answer asks again.
    listing(store, Some(request_id))
}

fn missing_file(path: &Path) -> bool {
    matches!(path.symlink_metadata(), Err(err) if err.kind() == std::io::ErrorKind::NotFound)
}

fn refused_as(request_id: String, code: &str, message: String) -> protocol::ws::ServerMessage {
    protocol::ws::ServerMessage::AccountsRefused {
        request_id,
        code: code.into(),
        message,
    }
}

pub(crate) fn refused(request_id: String, message: String) -> protocol::ws::ServerMessage {
    protocol::ws::ServerMessage::AccountsRefused {
        request_id,
        code: "bad_request".into(),
        message,
    }
}

pub(crate) fn unavailable(
    request_id: String,
    what: &str,
    err: anyhow::Error,
) -> protocol::ws::ServerMessage {
    crate::log_error!("could not {what}: {err:#}");
    protocol::ws::ServerMessage::AccountsRefused {
        request_id,
        code: "accounts_unavailable".into(),
        // What failed, in a whole sentence; the error itself is the log's.
        message: format!("CodeConnect couldn't {what}. Try again."),
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use protocol::agent::AgentKind;
    use std::collections::HashMap;
    use std::ffi::OsString;
    use std::path::Path;
    use std::sync::Arc;
    #[test]
    fn qwen_subscription_credentials_stay_out_of_shared_config() {
        let store = crate::store::Store::open_temp("qwen-links");
        let db = store.temp_db();
        let root = db.path().parent().unwrap();
        let source = db.path().with_extension("cli");
        std::fs::create_dir_all(&source).unwrap();
        std::fs::write(source.join("subscription_credentials.json"), "fixture").unwrap();
        let row = store.add_account("qwen-code", "Work").unwrap();
        let home = super::AccountEnv::for_account(root, &row).unwrap().unwrap();
        home.link_shared(&HashMap::from([(
            OsString::from("QWEN_HOME"),
            source.into_os_string(),
        )]));
        assert!(home
            .folder()
            .join("subscription_credentials.json")
            .symlink_metadata()
            .is_err());
    }

    #[test]
    fn copilot_exposes_a_private_home_for_each_token() {
        let spec = protocol::acp::AcpProvider::Copilot.spec();
        assert!(spec.capabilities.supports_accounts);
        assert_eq!(spec.account_env_var, Some("COPILOT_HOME"));
    }
    #[tokio::test]
    async fn copilot_recognizes_the_config_written_by_device_login() {
        let store = crate::store::Store::open_temp("copilot-device");
        let db = store.temp_db();
        let row = store.add_account("copilot", "Work").unwrap();
        let home = super::AccountEnv::for_account(db.path().parent().unwrap(), &row)
            .unwrap()
            .unwrap();
        std::fs::write(
            home.folder().join("config.json"),
            r#"// Copilot CLI configuration
// This file is managed by the CLI.
{
  "loggedInUsers": [{"host": "https://github.com", "login": "example", "kind": "github"}],
  "lastLoggedInUser": {"host": "https://github.com", "login": "example"},
  "authTokens": {
    "https://github.com:example:github": {"token": "synthetic-selected"},
    "https://github.com:example": {"token": "synthetic-alias"}
  }
}
"#,
        )
        .unwrap();
        assert_eq!(
            super::provider_signed_in(
                &HashMap::new(),
                &home,
                None,
                super::account_spec("copilot").unwrap()
            )
            .await,
            Some(true)
        );
    }

    /// A run on an OpenCode account is started with its subscription's model providers, which the host keeps it to;
    /// one on an account with no sign-in, or of another agent, with none.
    #[test]
    fn an_opencode_accounts_runs_use_its_subscriptions_models() {
        let root = std::env::temp_dir().join(protocol::uid::new().unwrap());
        let opencode = AgentKind::Acp(protocol::acp::AcpProvider::OpenCode);
        let home = |agent: &str, auth: Option<&str>| {
            let id = protocol::uid::new().unwrap();
            let home = super::AccountEnv::for_slot(&root, agent, &id, &id)
                .unwrap()
                .unwrap();
            if let Some(auth) = auth {
                std::fs::create_dir_all(home.folder().join("opencode")).unwrap();
                std::fs::write(home.folder().join("opencode/auth.json"), auth).unwrap();
            }
            home
        };
        let chatgpt = home(
            "opencode",
            Some(r#"{"openai":{"type":"oauth","access":"a"}}"#),
        );
        let account = home(
            "opencode",
            Some(r#"{"opencode":{"type":"oauth","access":"a"}}"#),
        );
        let none = home("opencode", None);
        let claude = home("claude", None);
        let providers = [
            super::model_providers(&opencode, Some(&chatgpt)),
            super::model_providers(&opencode, Some(&account)),
            super::model_providers(&opencode, Some(&none)),
            super::model_providers(&opencode, None),
            super::model_providers(&AgentKind::Claude, Some(&claude)),
        ];
        std::fs::remove_dir_all(&root).unwrap();
        assert_eq!(
            providers,
            [
                vec!["openai".to_owned()],
                vec!["opencode".to_owned(), "opencode-go".to_owned()],
                Vec::new(),
                Vec::new(),
                Vec::new()
            ]
        );
    }

    /// The tokens OpenCode reads from the environment for a subscription, which would outrank the account's own
    /// sign-in, are unset for an OpenCode account's commands.
    #[test]
    fn an_opencode_account_unsets_the_tokens_that_outrank_its_sign_in() {
        let root = std::env::temp_dir().join(protocol::uid::new().unwrap());
        let id = protocol::uid::new().unwrap();
        let argv: Vec<String> = super::AccountEnv::for_slot(&root, "opencode", &id, &id)
            .unwrap()
            .unwrap()
            .argv()
            .into_iter()
            .map(|arg| arg.into_string().unwrap())
            .collect();
        std::fs::remove_dir_all(&root).unwrap();
        for name in ["COPILOT_GITHUB_TOKEN", "OPENCODE_API_KEY", "GITHUB_TOKEN"] {
            assert!(
                argv.windows(2).any(|pair| pair == ["-u", name]),
                "{name}: {argv:?}"
            );
        }
    }

    /// An OpenCode account is signed in when its own store holds a subscription's OAuth sign-in: 2.x's database, or
    /// 1.x's `auth.json`, which an account 2.x has not run yet still has alone. An API key is no subscription. No
    /// OpenCode is run to read it.
    #[tokio::test]
    async fn an_opencode_account_reads_its_sign_in_from_its_own_store() {
        use std::os::unix::fs::PermissionsExt;
        let root = std::env::temp_dir().join(protocol::uid::new().unwrap());
        std::fs::create_dir_all(&root).unwrap();
        let env = HashMap::from([
            ("HOME".into(), root.as_os_str().into()),
            ("SHELL".into(), "/bin/sh".into()),
            ("PATH".into(), "/usr/bin:/bin".into()),
        ]);
        let program = root.join("opencode");
        std::fs::write(&program, "#!/bin/sh\ntouch \"$0.ran\"\n").unwrap();
        std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o700)).unwrap();
        let oauth = r#"{"type":"oauth","access":"a","refresh":"r","expires":1}"#;
        let key = r#"{"type":"key","key":"k"}"#;
        let signed_in = |database: Option<&str>, auth: Option<&str>| {
            let id = protocol::uid::new().unwrap();
            let home = super::AccountEnv::for_slot(&root, "opencode", &id, &id)
                .unwrap()
                .unwrap();
            let folder = home.folder().join("opencode");
            std::fs::create_dir_all(&folder).unwrap();
            if let Some(value) = database {
                let db = rusqlite::Connection::open(folder.join("opencode.db")).unwrap();
                db.execute_batch(
                    "CREATE TABLE credential(id TEXT PRIMARY KEY, integration_id TEXT, label TEXT, value TEXT, \
                     connector_id TEXT, method_id TEXT, active INTEGER, time_created INTEGER, time_updated INTEGER)",
                )
                .unwrap();
                if !value.is_empty() {
                    db.execute(
                        "INSERT INTO credential VALUES ('c1', 'openai', 'ChatGPT', ?1, NULL, 'chatgpt', 1, 1, 1)",
                        [value],
                    )
                    .unwrap();
                }
            }
            if let Some(record) = auth {
                std::fs::write(
                    folder.join("auth.json"),
                    format!(r#"{{"openai":{record}}}"#),
                )
                .unwrap();
            }
            let program = program.clone();
            let env = env.clone();
            async move {
                super::provider_signed_in(
                    &env,
                    &home,
                    Some(&program),
                    super::account_spec("opencode").unwrap(),
                )
                .await
            }
        };
        assert_eq!(signed_in(Some(oauth), None).await, Some(true), "2.x");
        assert_eq!(signed_in(None, Some(oauth)).await, Some(true), "1.x");
        assert_eq!(
            signed_in(Some(""), Some(oauth)).await,
            Some(true),
            "upgraded"
        );
        assert_eq!(
            signed_in(Some(key), Some(r#"{"type":"api","key":"k"}"#)).await,
            Some(false),
            "API key"
        );
        assert_eq!(signed_in(None, None).await, Some(false), "empty");
        assert!(!program.with_extension("ran").exists());
        std::fs::remove_dir_all(&root).unwrap();
    }

    /// A provider's endpoint, Grok's billing one included, is asked every five minutes; its own command and the three
    /// agents read before, each minute.
    #[test]
    fn a_providers_endpoint_is_asked_less_often_than_its_command() {
        let minute = std::time::Duration::from_secs(60);
        for (agent, fresh) in [
            ("copilot", 5 * minute),
            ("hermes", 5 * minute),
            ("opencode", 5 * minute),
            ("omp", minute),
            ("grok", 5 * minute),
            ("claude", minute),
            ("codex", minute),
            ("antigravity", minute),
        ] {
            assert_eq!(
                super::usage_fresh(&AgentKind::from_str_lossy(agent)),
                fresh,
                "{agent}"
            );
        }
        let facts = super::Facts::default();
        assert!(facts.older_than("x", 5 * minute), "nothing held: read");
        facts.read("x", None);
        assert!(!facts.older_than("x", minute));
        facts.age("x");
        assert!(facts.older_than("x", minute));
        assert!(!facts.older_than("x", 5 * minute));
    }

    #[test]
    fn every_provider_that_reports_a_plan_is_read_for_it() {
        for (agent, read) in [
            ("claude", true),
            ("codex", true),
            ("antigravity", true),
            ("omp", true),
            ("copilot", true),
            ("hermes", true),
            ("grok", true),
            ("qwen-code", false),
            ("opencode", true),
        ] {
            assert_eq!(
                super::checks_usage(&AgentKind::from_str_lossy(agent)),
                read,
                "{agent}"
            );
        }
    }

    /// An OpenCode account's plan is its subscription's: SuperGrok's, which reports no usage, is named with no request.
    #[tokio::test]
    async fn an_opencode_accounts_plan_is_its_subscriptions() {
        let root = std::env::temp_dir().join(protocol::uid::new().unwrap());
        let id = protocol::uid::new().unwrap();
        let home = super::AccountEnv::for_slot(&root, "opencode", &id, &id)
            .unwrap()
            .unwrap();
        std::fs::create_dir_all(home.folder().join("opencode")).unwrap();
        std::fs::write(
            home.folder().join("opencode/auth.json"),
            r#"{"xai":{"type":"oauth","access":"a","expires":1}}"#,
        )
        .unwrap();
        let facts = super::read_provider_usage(
            &HashMap::new(),
            &home,
            Path::new("/nonexistent/opencode"),
            super::account_spec("opencode").unwrap(),
            None,
        )
        .await;
        std::fs::remove_dir_all(&root).unwrap();
        assert_eq!(
            facts.map(|facts| (facts.plan, facts.windows)),
            Some((Some("SuperGrok".into()), Vec::new()))
        );
    }

    /// A provider's command prints its report, and Grok names its plan in `authenticate`'s reply: each is read as its
    /// spec says, in the account's home, and a provider that says nothing reads as nothing.
    #[tokio::test]
    async fn a_providers_plan_and_usage_are_read_as_its_spec_says() {
        use std::os::unix::fs::PermissionsExt;
        let store = crate::store::Store::open_temp("provider-usage");
        let db = store.temp_db();
        let root = db.path().parent().unwrap();
        let env = HashMap::from([
            ("HOME".into(), root.as_os_str().into()),
            ("SHELL".into(), "/bin/sh".into()),
            ("PATH".into(), "/usr/bin:/bin".into()),
        ]);
        let program = |name: &str, body: &str| {
            let path = root.join(name);
            std::fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
            path
        };
        let home = |agent: &str| {
            let row = store
                .add_account(agent, &protocol::uid::new().unwrap())
                .unwrap();
            super::AccountEnv::for_account(root, &row).unwrap().unwrap()
        };
        let omp = program(
            "omp",
            r#"[ "$*" = "usage --json" ] || exit 1
echo '{"reports":[{"limits":[{"scope":{"shared":true},"window":{"durationMs":604800000,"resetsAt":1797134400000},"amount":{"used":13,"unit":"percent"}}],"metadata":{"subscriptionPlan":"Max 20x"}}]}'"#,
        );
        let facts = super::read_provider_usage(
            &env,
            &home("omp"),
            &omp,
            protocol::acp::AcpProvider::Omp.spec(),
            None,
        )
        .await
        .unwrap();
        assert_eq!(facts.plan.as_deref(), Some("Max 20x"));
        assert_eq!(facts.windows[0].used_percent, 13);
        let grok = program(
            "grok",
            r#"[ "$*" = "agent --no-leader stdio" ] || exit 1
while read -r line; do
  id=${line#*\"id\":}; id=${id%%,*}
  case "$line" in
    *'"authenticate"'*) [ -n "$GROK_HOME" ] || exit 1
      echo '{"jsonrpc":"2.0","id":'$id',"result":{"_meta":{"subscription_tier":"SuperGrok"}}}';;
    *) echo '{"jsonrpc":"2.0","id":'$id',"result":{"protocolVersion":1}}';;
  esac
done"#,
        );
        let signed_in = home("grok");
        protocol::fsperm::write_private(
            &signed_in.folder().join("auth.json"),
            br#"{"https://auth.x.ai::client":{"key":"expired-token","expires_at":"2020-01-01T00:00:00.000000Z"}}"#,
        )
        .unwrap();
        let facts = super::read_provider_usage(
            &env,
            &signed_in,
            &grok,
            protocol::acp::AcpProvider::Grok.spec(),
            None,
        )
        .await
        .unwrap();
        assert_eq!(facts.plan.as_deref(), Some("SuperGrok"));
        assert!(facts.windows.is_empty() && facts.limits_available.is_none());
        let silent = program("silent", "exit 1");
        for (agent, provider) in [
            ("omp", protocol::acp::AcpProvider::Omp),
            ("grok", protocol::acp::AcpProvider::Grok),
        ] {
            assert!(
                super::read_provider_usage(&env, &home(agent), &silent, provider.spec(), None)
                    .await
                    .is_none(),
                "{agent}"
            );
        }
        // A plan alone, once read, is held: the provider is not started again to ask it. Figures are read again, but
        // not of an account with no sign-in.
        let held = protocol::ws::AccountFacts {
            provider_id: None,
            email: None,
            plan: Some("plus".into()),
            windows: Vec::new(),
            limits_available: None,
            read_at: protocol::time::now_rfc3339(),
        };
        assert_eq!(
            super::read_provider_usage(
                &env,
                &home("grok"),
                &silent,
                protocol::acp::AcpProvider::Grok.spec(),
                Some(held.clone()),
            )
            .await,
            None
        );
        // A figure read before is not kept once the account's xAI sign-in has expired: CodeConnect does not renew it,
        // so no reading is current until Grok runs again. The plan is kept.
        let expired = home("grok");
        protocol::fsperm::write_private(
            &expired.folder().join("auth.json"),
            br#"{"https://auth.x.ai::client":{"key":"expired-token","expires_at":"2020-01-01T00:00:00.000000Z"}}"#,
        )
        .unwrap();
        let measured = protocol::ws::AccountFacts {
            windows: vec![protocol::ws::UsageWindow {
                used_percent: 95,
                window_minutes: 10080,
                resets_at: 1_700_000_000,
            }],
            ..held.clone()
        };
        let read = super::read_provider_usage(
            &env,
            &expired,
            &silent,
            protocol::acp::AcpProvider::Grok.spec(),
            Some(measured),
        )
        .await;
        assert_eq!(
            read.as_ref().and_then(|facts| facts.plan.as_deref()),
            Some("plus"),
            "{read:?}"
        );
        assert!(read.is_some_and(|facts| facts.windows.is_empty()));
        assert!(super::read_provider_usage(
            &env,
            &home("omp"),
            &silent,
            protocol::acp::AcpProvider::Omp.spec(),
            Some(held)
        )
        .await
        .is_none());
    }

    /// An account signed in with the kind the installed grok does not take (an xAI one, read under 1.x, after a grok
    /// update to 2.x) is not asked its usage again: its endpoints are not polled, and what was read is kept as it was.
    #[tokio::test]
    async fn a_wrong_kind_account_is_not_asked_its_usage() {
        use std::os::unix::fs::PermissionsExt;
        let store = crate::store::Store::open_temp("grok-wrong-kind-usage");
        let db = store.temp_db();
        let root = db.path().parent().unwrap();
        let env = HashMap::from([
            ("HOME".into(), root.as_os_str().into()),
            ("SHELL".into(), "/bin/sh".into()),
            ("PATH".into(), "/usr/bin:/bin".into()),
        ]);
        let grok = root.join("grok-unified");
        std::fs::write(
            &grok,
            "#!/bin/sh\necho 'grok 2.0.15 (f5c6f2a85b5a, public 1.0.106) [unified]'\n",
        )
        .unwrap();
        std::fs::set_permissions(&grok, std::fs::Permissions::from_mode(0o700)).unwrap();
        let row = store.add_account("grok", "Work").unwrap();
        let home = super::AccountEnv::for_account(root, &row).unwrap().unwrap();
        protocol::fsperm::write_private(
            &home.folder().join("auth.json"),
            br#"{"https://auth.x.ai::client":{"key":"xai-token","expires_at":"2020-01-01T00:00:00.000000Z"}}"#,
        )
        .unwrap();
        let held = protocol::ws::AccountFacts {
            provider_id: None,
            email: None,
            plan: Some("SuperGrok".into()),
            windows: Vec::new(),
            limits_available: None,
            read_at: protocol::time::now_rfc3339(),
        };
        let read = super::read_provider_usage(
            &env,
            &home,
            &grok,
            protocol::acp::AcpProvider::Grok.spec(),
            Some(held),
        )
        .await;
        assert_eq!(read, None);
    }

    /// Grok Build 2, signed in with Cursor, names no plan in `authenticate`'s reply: its plan is the one
    /// `_x.ai/account/usage` names, asked in the same process (2.0.15).
    #[tokio::test]
    async fn a_grok_build_2_plan_is_the_one_its_account_usage_names() {
        use std::os::unix::fs::PermissionsExt;
        let store = crate::store::Store::open_temp("grok-2-plan");
        let db = store.temp_db();
        let root = db.path().parent().unwrap();
        let env = HashMap::from([
            ("HOME".into(), root.as_os_str().into()),
            ("SHELL".into(), "/bin/sh".into()),
            ("PATH".into(), "/usr/bin:/bin".into()),
        ]);
        let grok = root.join("grok-cursor");
        std::fs::write(
            &grok,
            r#"#!/bin/sh
[ "$*" = "agent --no-leader stdio" ] || exit 1
while read -r line; do
  id=${line#*\"id\":}; id=${id%%,*}
  case "$line" in
    *'"authenticate"'*) echo '{"jsonrpc":"2.0","id":'$id',"result":{"_meta":{"subscription_tier":null,"email":null}}}';;
    *'"_x.ai/account/usage"'*) echo '{"jsonrpc":"2.0","id":'$id',"result":{"kind":"planUsage","plan":"Pro","period":"monthly","usedPercent":0.02,"resetsAtMs":1797841483000}}';;
    *) echo '{"jsonrpc":"2.0","id":'$id',"result":{"protocolVersion":1}}';;
  esac
done
"#,
        )
        .unwrap();
        std::fs::set_permissions(&grok, std::fs::Permissions::from_mode(0o700)).unwrap();
        let row = store.add_account("grok", "Cursor").unwrap();
        let home = super::AccountEnv::for_account(root, &row).unwrap().unwrap();
        protocol::fsperm::write_private(
            &home.folder().join("auth.json"),
            br#"{"cursor::session":{"key":"expired-token","expires_at":"2020-01-01T00:00:00Z","user_id":"u"}}"#,
        )
        .unwrap();
        let facts = super::read_provider_usage(
            &env,
            &home,
            &grok,
            protocol::acp::AcpProvider::Grok.spec(),
            None,
        )
        .await;
        assert_eq!(
            facts.as_ref().and_then(|facts| facts.plan.as_deref()),
            Some("Pro"),
            "{facts:?}"
        );
    }

    #[tokio::test]
    async fn qwen_preferences_are_not_a_login() {
        let store = crate::store::Store::open_temp("qwen-preferences");
        let db = store.temp_db();
        let root = db.path().parent().unwrap();
        let row = store.add_account("qwen-code", "Work").unwrap();
        let home = super::AccountEnv::for_account(root, &row).unwrap().unwrap();
        std::fs::write(
            home.folder().join("settings.json"),
            r#"{"ui":{"autoModeAcknowledged":true}}"#,
        )
        .unwrap();
        assert_eq!(
            super::provider_signed_in(
                &HashMap::new(),
                &home,
                None,
                super::account_spec("qwen-code").unwrap()
            )
            .await,
            Some(false)
        );
    }

    #[tokio::test]
    async fn grok_requires_its_own_key() {
        let store = crate::store::Store::open_temp("grok-keys");
        let db = store.temp_db();
        let root = db.path().parent().unwrap();
        let row = store.add_account("grok", "Work").unwrap();
        let home = super::AccountEnv::for_account(root, &row).unwrap().unwrap();
        std::fs::write(home.folder().join("auth.json"), r#"{"token":"fixture"}"#).unwrap();
        assert_eq!(
            super::provider_signed_in(
                &HashMap::new(),
                &home,
                None,
                super::account_spec("grok").unwrap()
            )
            .await,
            Some(false)
        );
    }
    #[test]
    fn placement_lists_only_the_accounts_added() {
        let store = crate::store::Store::open_temp("owned-rows");
        let _db = store.temp_db();
        store
            .update_placement(&AgentKind::Claude, None, None, None, Some(true))
            .unwrap();
        assert!(store
            .placement(&AgentKind::Claude)
            .unwrap()
            .unwrap()
            .rows
            .is_empty());
    }

    #[test]
    fn placement_changes_survive_reopen() {
        let store = crate::store::Store::open_temp("ccd-spread");
        let db = store.temp_db();
        let work = store.add_account("claude", "Work").unwrap();
        for change in [
            serde_json::json!({"spread":true}),
            serde_json::json!({"account_id":work.id,"enabled":false}),
            serde_json::json!({"account_id":work.id,"position":0}),
        ] {
            let mut frame = serde_json::json!({"type":"update_account_settings","agent":"claude","request_id":"prefs"});
            frame
                .as_object_mut()
                .unwrap()
                .extend(change.as_object().unwrap().clone());
            let reply = super::answer(&store, serde_json::from_value(frame).unwrap());
            assert_eq!(serde_json::to_value(reply).unwrap()["type"], "accounts");
        }
        drop(store);
        let reopened = crate::store::Store::open(db.path()).unwrap();
        let book = serde_json::to_value(super::listing(&reopened, None)).unwrap();
        let prefs = &book["settings"][0];
        assert_eq!(prefs["spread"], true);
        assert_eq!(prefs["rows"][0]["account_id"], work.id);
        assert_eq!(prefs["rows"][0]["enabled"], false);
        assert_eq!(prefs["rows"].as_array().unwrap().len(), 1);
    }

    #[test]
    fn named_claude_accounts_clear_inherited_oauth_grants() {
        for name in [
            "CLAUDE_CODE_OAUTH_REFRESH_TOKEN",
            "CLAUDE_CODE_OAUTH_SCOPES",
        ] {
            assert!(super::outranking("claude").contains(&name), "{name}");
        }
    }

    // Exercise the provider command on a slot chosen by the test.
    #[allow(clippy::too_many_arguments)]
    async fn sign_in(
        store: &crate::store::Store,
        sign_ins: &Arc<super::SignIns>,
        ended: impl FnOnce() + Send + 'static,
        environment: &HashMap<OsString, OsString>,
        agents: super::Agents<'_>,
        request: String,
        id: String,
        wait: std::time::Duration,
    ) -> (
        protocol::ws::ServerMessage,
        Option<tokio::task::JoinHandle<()>>,
    ) {
        let row = store
            .accounts()
            .unwrap()
            .into_iter()
            .find(|row| row.id == id)
            .unwrap();
        let task = start_login(
            store,
            sign_ins,
            environment,
            agents,
            &row,
            request.clone(),
            wait,
        )
        .await;
        let listing = sign_ins.marked(super::listing(store, Some(request)));
        (
            listing,
            Some(tokio::spawn(async move {
                let _ = task.await.unwrap();
                ended();
            })),
        )
    }

    pub(super) async fn start_login(
        store: &crate::store::Store,
        signs: &Arc<super::SignIns>,
        env: &HashMap<OsString, OsString>,
        agents: super::Agents<'_>,
        row: &super::Account,
        request: String,
        wait: std::time::Duration,
    ) -> tokio::task::JoinHandle<anyhow::Result<String>> {
        let home = super::AccountEnv::for_account(&protocol::root_dir(), row)
            .unwrap()
            .unwrap();
        super::login_in_slot(
            store,
            signs,
            env,
            agents.path(&row.agent).unwrap(),
            request,
            row,
            &home,
            wait,
            None,
            &super::runner::login_args(&row.agent, None, false, None).unwrap(),
        )
        .await
        .unwrap()
    }

    /// A stand-in codex in `dir`: `login` writes `auth.json` into its `CODEX_HOME`, or, while `dir/hang` exists, waits
    /// as the npm launcher does: its native login a child (pid in `dir/kid`), passed SIGTERM and nothing else (its own
    /// pid in `dir/pid`); `login status` succeeds once that home has one, after 3 s while `dir/slowstatus` exists.
    /// Each run's first two words go into `dir/runs`. Its app-server names an account's email only once that home
    /// is signed in.
    pub(crate) fn stand_in_codex(dir: &Path) -> std::path::PathBuf {
        let path = dir.join("codex");
        std::fs::write(
            &path,
            "#!/bin/sh\nhere=$(dirname \"$0\")\necho \"$1 $2\" >> \"$here/runs\"\nif [ \"$1\" = login ] && [ \"$2\" = status ]; then [ -e \"$here/slowstatus\" ] && sleep 3; [ -f \"$CODEX_HOME/auth.json\" ] || [ -f \"$here/keyring-login\" ]; exit $?; fi\n\
             if [ \"$1\" = login ] && [ -e \"$here/keyring\" ]; then echo '{}' > \"$here/keyring-login\"; exit 0; fi\n\
             if [ \"$1\" = login ]; then\n\
               echo 'https://auth.openai.com/codex/device'\n\
               echo 'TEST-CODE'\n\
               if [ -e \"$here/hang\" ]; then sleep 30 & kid=$!; echo $kid > \"$here/kid\"; echo $$ > \"$here/pid\"; trap 'kill -TERM $kid; exit 0' TERM; wait; fi\n\
               n=$(basename \"$CODEX_HOME\"); [ ! -e \"$here/same\" ] || n=same\n\
               claims=$(printf '{\"sub\":\"subject-%s\",\"email\":\"%s@example.test\"}' \"$n\" \"$n\" | base64 | tr -d '=\\n' | tr '/+' '_-')\n\
               printf '{\"tokens\":{\"access_token\":\"fixture\",\"id_token\":\"fixture.%s.fixture\"}}' \"$claims\" > \"$CODEX_HOME/auth.json\"\n\
             fi\n\
             if [ \"$1\" = app-server ] && [ -e \"$here/hangfacts\" ]; then sleep 120 & kid=$!; echo $kid > \"$here/kid\"; wait; fi\n\
             if [ \"$1\" = app-server ]; then n=$(basename \"${CODEX_HOME:-default}\"); while IFS= read -r line; do case \"$line\" in *'\"id\":1,'*) printf '{\"id\":1,\"result\":{\"userAgent\":\"stand-in\"}}\\n';; *account/rateLimits/read*) printf '{\"id\":3,\"result\":{\"rateLimits\":{\"primary\":{\"usedPercent\":42,\"windowDurationMins\":300,\"resetsAt\":1800000000},\"secondary\":null,\"planType\":\"plus\"}}}\\n';; *account/read*) [ -e \"$here/same\" ] && n=same; if [ -n \"$CODEX_HOME\" ] && [ ! -f \"$CODEX_HOME/auth.json\" ] && [ ! -e \"$here/keyring-login\" ]; then printf '{\"id\":2,\"result\":{\"account\":null,\"requiresOpenaiAuth\":true}}\\n'; else printf '{\"id\":2,\"result\":{\"account\":{\"email\":\"%s@example.test\",\"planType\":\"plus\",\"type\":\"chatgpt\",\"workspaceName\":null},\"requiresOpenaiAuth\":true}}\\n' \"$n\"; fi;; esac; done; exit 0; fi\n\
             if [ \"$1\" = logout ]; then echo \"$CODEX_HOME\" >> \"$here/logouts\"; [ -e \"$here/keep\" ] || rm -f \"$CODEX_HOME/auth.json\"; fi\n",
        )
        .unwrap();
        std::process::Command::new("chmod")
            .arg("755")
            .arg(&path)
            .status()
            .unwrap();
        path
    }

    /// A stand-in claude in `dir`, shaped from real claude 2.1.330 (app-qa's records, 2026-11-22): `auth login`
    /// writes the account's identity where its config directory points and a keychain item named from its storage
    /// folder (a file `item-<folder>` here), prints "Login successful" and exits 0; `auth status` prints one JSON
    /// object, pretty-printed over several lines as the real one is, with the real key list (signed out: analyticsDisabled, apiProvider, authMethod, configDirectory,
    /// consoleProfileSignInOffered, loggedIn, loginExpiresAt null, projectsDirectory; signed in: those, plus email (the
    /// identity its config directory holds, the person's shared one without it), orgId, orgName, planTier,
    /// storedClaudeAiLogin and subscriptionType, all made up but the email) and exits 0 signed in, 1 signed out; `auth logout` takes the item and exits 0. A login
    /// run without a config directory of its own writes the person's shared identity, and says so in `shared`.
    pub(crate) fn stand_in_claude(dir: &Path) -> std::path::PathBuf {
        let path = dir.join("claude");
        std::fs::write(
            &path,
            "#!/bin/sh\nhere=$(dirname \"$0\")\nn=$(basename \"${CLAUDE_SECURESTORAGE_CONFIG_DIR:-default}\")\n\
             if [ \"$1\" = auth ] && [ \"$2\" = login ]; then echo https://claude.ai/oauth/authorize?fixture; if [ -n \"$CLAUDE_CONFIG_DIR\" ]; then printf '{\"oauthAccount\":{\"accountUuid\":\"%s\",\"emailAddress\":\"%s@example.test\"}}' \"$n\" \"$n\" > \"$CLAUDE_CONFIG_DIR/.claude.json\"; else echo \"$n@example.test\" > \"$here/shared-identity\"; echo \"$n\" >> \"$here/shared\"; fi; : > \"$here/item-$n\"; echo 'Login successful'; exit 0; fi\n\
             if [ \"$1\" = auth ] && [ \"$2\" = status ]; then if [ -n \"$CLAUDE_CONFIG_DIR\" ]; then e=\"$n@example.test\"; else e=$(cat \"$here/shared-identity\" 2>/dev/null || echo default@example.test); fi; if [ -e \"$here/item-$n\" ]; then if [ -n \"$CLAUDE_CONFIG_DIR\" ] && [ ! -f \"$CLAUDE_CONFIG_DIR/.claude.json\" ]; then printf '{\"oauthAccount\":{\"accountUuid\":\"%s\",\"emailAddress\":\"%s\"}}' \"$n\" \"$e\" > \"$CLAUDE_CONFIG_DIR/.claude.json\"; fi; printf '{\\n  \"loggedIn\": true,\\n  \"authMethod\": \"claude.ai\",\\n  \"apiProvider\": \"firstParty\",\\n  \"email\": \"%s\",\\n  \"orgId\": \"org-made-up\",\\n  \"orgName\": \"Made Up Org\",\\n  \"planTier\": \"made-up-tier\",\\n  \"subscriptionType\": \"max\",\\n  \"storedClaudeAiLogin\": true,\\n  \"loginExpiresAt\": \"2026-12-01T00:00:00Z\",\\n  \"consoleProfileSignInOffered\": false,\\n  \"analyticsDisabled\": false,\\n  \"projectsDirectory\": \"/p\",\\n  \"configDirectory\": \"%s\"\\n}\\n' \"$e\" \"${CLAUDE_CONFIG_DIR:-}\"; exit 0; fi; printf '{\\n  \"loggedIn\": false,\\n  \"authMethod\": \"none\",\\n  \"apiProvider\": \"firstParty\",\\n  \"loginExpiresAt\": null,\\n  \"consoleProfileSignInOffered\": true,\\n  \"analyticsDisabled\": false,\\n  \"projectsDirectory\": \"/p\",\\n  \"configDirectory\": \"%s\"\\n}\\n' \"${CLAUDE_CONFIG_DIR:-}\"; exit 1; fi\n\
             if [ \"$1\" = auth ] && [ \"$2\" = logout ]; then rm -f \"$here/item-$n\"; exit 0; fi\nexit 2\n",
        )
        .unwrap();
        std::process::Command::new("chmod")
            .arg("755")
            .arg(&path)
            .status()
            .unwrap();
        path
    }

    /// Every entry under `dir`, with its kind and bytes, to compare a tree before and after.
    fn tree(dir: &Path) -> Vec<(String, bool, Vec<u8>)> {
        let mut out = Vec::new();
        for entry in walk(dir) {
            let meta = entry.symlink_metadata().unwrap();
            let bytes = if meta.is_file() {
                std::fs::read(&entry).unwrap()
            } else {
                Vec::new()
            };
            out.push((
                entry.strip_prefix(dir).unwrap().display().to_string(),
                meta.is_dir(),
                bytes,
            ));
        }
        out.sort();
        out
    }

    fn walk(dir: &Path) -> Vec<std::path::PathBuf> {
        let mut out = Vec::new();
        for entry in std::fs::read_dir(dir).into_iter().flatten().flatten() {
            let path = entry.path();
            if entry.file_type().unwrap().is_dir() {
                out.extend(walk(&path));
            }
            out.push(path);
        }
        out
    }

    /// **A sign-in writes only the account's own credential, and its listing says so** (306 Slice B, B1, B2): the
    /// stand-in codex's login, run by the service with A's home, leaves the person's own Codex home and B's home as
    /// they were; the reply names A signed in and B not.
    #[tokio::test]
    async fn a_sign_in_writes_only_its_own_credential() {
        let _env = crate::ProcessEnvRead::take();
        let root = std::env::temp_dir().join(format!(
            "ccs-signin.{}",
            &protocol::uid::new().unwrap()[20..]
        ));
        let home = root.join("home");
        std::fs::create_dir_all(home.join(".codex").join("sessions")).unwrap();
        std::fs::write(home.join(".codex").join("config.toml"), "x").unwrap();
        let codex = stand_in_codex(&root);
        let environment: HashMap<OsString, OsString> = HashMap::from([
            (OsString::from("HOME"), home.clone().into_os_string()),
            (OsString::from("SHELL"), OsString::from("/bin/sh")),
            (OsString::from("PATH"), OsString::from("/usr/bin:/bin")),
        ]);
        let store = crate::store::Store::open_temp("ccd-signin");
        let _db = store.temp_db();
        let a = store.add_account("codex", "A").unwrap();
        let b = store.add_account("codex", "B").unwrap();
        let folder = |id: &str| protocol::root_dir().join("accounts").join("codex").join(id);
        let person_before = tree(&home);
        let sign_ins = Arc::new(super::SignIns::default());
        let (changed, heard) = std::sync::mpsc::channel::<()>();
        let (answered, running) = sign_in(
            &store,
            &sign_ins,
            {
                let changed = changed.clone();
                move || {
                    let _ = changed.send(());
                }
            },
            &environment,
            super::Agents {
                codex: Some(&codex),
                claude: None,
                agy: None,
                acp: &[],
            },
            "s1".into(),
            a.id.clone(),
            std::time::Duration::from_secs(20),
        )
        .await;
        let answered = serde_json::to_value(&answered).unwrap();
        let row_of = |reply: &serde_json::Value, id: &str| {
            reply["accounts"]
                .as_array()
                .unwrap()
                .iter()
                .find(|row| row["id"] == id)
                .unwrap()
                .clone()
        };
        assert_eq!(answered["request_id"], "s1", "answered at once: {answered}");
        assert_eq!(row_of(&answered, &a.id)["signing_in"], true, "{answered}");
        running.unwrap().await.unwrap();
        assert!(
            heard.try_recv().is_ok(),
            "the list is pushed when the login ends"
        );
        let reply = serde_json::to_value(
            sign_ins.marked(
                super::with_signed_in(
                    &store.accounts().unwrap(),
                    &environment,
                    super::Agents {
                        codex: Some(&codex),
                        claude: None,
                        agy: None,
                        acp: &[],
                    },
                    super::listing(&store, None),
                )
                .await,
            ),
        )
        .unwrap();
        assert_eq!(
            row_of(&reply, &a.id).get("signing_in"),
            None,
            "no longer signing in: {reply}"
        );
        let signed = |id: &str| {
            reply["accounts"]
                .as_array()
                .unwrap()
                .iter()
                .find(|row| row["id"] == id)
                .unwrap()["signed_in"]
                .clone()
        };
        assert_eq!(
            (signed(&a.id), signed(&b.id)),
            (serde_json::json!(true), serde_json::json!(false)),
            "B2"
        );
        assert!(
            folder(&a.id)
                .join("auth.json")
                .symlink_metadata()
                .unwrap()
                .is_file(),
            "A's own credential"
        );
        assert!(
            folder(&b.id).join("auth.json").symlink_metadata().is_err(),
            "B untouched"
        );
        assert_eq!(
            tree(&home),
            person_before,
            "B1: the person's home is as it was"
        );
        let _ = std::fs::remove_dir_all(folder(&a.id));
        let _ = std::fs::remove_dir_all(folder(&b.id));
        let _ = std::fs::remove_dir_all(&root);
    }

    /// **What a Codex account says of itself is read in its own home, shown, and never stored** (306 Slices C and F):
    /// email and plan from `account/read`, each usage window `account/rateLimits/read` names (an unnamed one absent),
    /// with when it was read; two accounts signed in as one email are
    /// marked; and none of it reaches the store.
    #[tokio::test]
    async fn a_codex_account_reports_its_plan_and_usage() {
        let _env = crate::ProcessEnvRead::take();
        let root = std::env::temp_dir().join(format!(
            "ccs-facts.{}",
            &protocol::uid::new().unwrap()[20..]
        ));
        let home = root.join("home");
        std::fs::create_dir_all(home.join(".codex")).unwrap();
        let codex = stand_in_codex(&root);
        let environment: HashMap<OsString, OsString> = HashMap::from([
            (OsString::from("HOME"), home.clone().into_os_string()),
            (OsString::from("SHELL"), OsString::from("/bin/sh")),
            (OsString::from("PATH"), OsString::from("/usr/bin:/bin")),
        ]);
        let store = crate::store::Store::open_temp("ccd-facts");
        let _db = store.temp_db();
        let a = store.add_account("codex", "A").unwrap();
        let on_a = super::AccountEnv::for_account(&protocol::root_dir(), &a)
            .unwrap()
            .unwrap();
        // Signed in, as its sign-in leaves it: the stand-in names an account's email only then.
        std::fs::create_dir_all(on_a.folder()).unwrap();
        std::fs::write(on_a.folder().join("auth.json"), "{}").unwrap();
        let facts = super::Facts::default();
        let mut keys = vec![a.id.clone()];
        assert_eq!(facts.claim_stale(&keys), keys, "nothing held: both read");
        assert_eq!(
            facts.claim_stale(&keys),
            Vec::<String>::new(),
            "one read at a time per account"
        );
        // Both read first, then kept one after the other: what is fresh is judged from when each was kept, and a
        // slow read between the two would age the first.
        facts.read(
            &a.id,
            super::read_facts(&environment, &on_a, &codex, Some(&store), false).await,
        );
        assert_eq!(
            facts.claim_stale(&keys),
            Vec::<String>::new(),
            "fresh: not read again"
        );
        let told = serde_json::to_value(facts.told(super::listing(&store, None))).unwrap();
        let row = &told["accounts"][0];
        assert_eq!(
            row["facts"]["email"],
            format!("{}@example.test", a.id),
            "{told}"
        );
        assert_eq!(row["facts"]["plan"], "plus");
        assert_eq!(
            row["facts"]["windows"],
            serde_json::json!([{"used_percent": 42, "window_minutes": 300, "resets_at": 1800000000}]),
            "the one window Codex names; the other absent"
        );
        assert!(row["facts"]["read_at"].is_string());
        assert_eq!(row.get("same_as_another"), None);
        // Two accounts signed in as one email are marked.
        std::fs::write(root.join("same"), "").unwrap();
        let b = store.add_account("codex", "B").unwrap();
        let on_b = super::AccountEnv::for_account(&protocol::root_dir(), &b)
            .unwrap()
            .unwrap();
        // Signed in, as its sign-in leaves it: the stand-in names an account's email only then.
        std::fs::create_dir_all(on_b.folder()).unwrap();
        std::fs::write(on_b.folder().join("auth.json"), "{}").unwrap();
        facts.forget(&a.id);
        keys.push(b.id.clone());
        for key in facts.claim_stale(&keys) {
            let home = if key == a.id { &on_a } else { &on_b };
            facts.read(
                &key,
                super::read_facts(&environment, home, &codex, Some(&store), false).await,
            );
        }
        let told = serde_json::to_value(facts.told(super::listing(&store, None))).unwrap();
        assert_eq!(
            (
                told["accounts"][0]["same_as_another"].as_bool(),
                told["accounts"][1]["same_as_another"].as_bool()
            ),
            (None, None),
            "{told}"
        );
        crate::switch::window::keep(std::slice::from_ref(&told), "accounts-facts-wire.json");
        for id in [&a.id, &b.id] {
            let _ = std::fs::remove_dir_all(
                protocol::root_dir().join("accounts").join("codex").join(id),
            );
        }
        let _ = std::fs::remove_dir_all(&root);
    }

    /// **A facts read that hangs leaves nothing running** (the agent-launch class): an app-server that starts a child
    /// of its own, as Codex's npm launcher does, and never answers is ended at the read's bound with what it started.
    #[tokio::test]
    async fn a_facts_read_that_hangs_leaves_nothing_running() {
        let _env = crate::ProcessEnvRead::take();
        let root =
            std::env::temp_dir().join(format!("ccs-hang.{}", &protocol::uid::new().unwrap()[20..]));
        let home = root.join("home");
        std::fs::create_dir_all(home.join(".codex")).unwrap();
        let codex = stand_in_codex(&root);
        std::fs::write(root.join("hangfacts"), "").unwrap();
        let environment: HashMap<OsString, OsString> = HashMap::from([
            (OsString::from("HOME"), home.clone().into_os_string()),
            (OsString::from("SHELL"), OsString::from("/bin/sh")),
            (OsString::from("PATH"), OsString::from("/usr/bin:/bin")),
        ]);
        let store = crate::store::Store::open_temp("codex-usage-timeout");
        assert_eq!(
            super::read_facts(
                &environment,
                &super::AccountEnv::for_account(
                    &root,
                    &store.add_account("codex", "Test").unwrap()
                )
                .unwrap()
                .unwrap(),
                &codex,
                Some(&store),
                false
            )
            .await,
            None,
            "no answer, no facts"
        );
        let kid: i32 = std::fs::read_to_string(root.join("kid"))
            .unwrap()
            .trim()
            .parse()
            .unwrap();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
        while unsafe { libc::kill(kid, 0) } == 0 {
            assert!(
                std::time::Instant::now() < deadline,
                "the app-server's child {kid} was left running"
            );
            tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        }
        let _ = std::fs::remove_dir_all(&root);
    }

    /// **A Claude Code account signs in, is read and is removed in its own folder, never the person's identity**
    /// (306 Slices B, C and D for Claude; measured on claude 2.1.330, 2026-11-22): its `auth login` runs with both the
    /// storage variable and the config directory set to the account's folder, so the person's shared identity is never
    /// written; its status reads signed in; its email is read from that folder; and
    /// its removal signs it out with the same two variables and takes the row.
    #[tokio::test]
    async fn a_claude_account_lives_in_its_own_folder() {
        let _env = crate::ProcessEnvRead::take();
        let root = std::env::temp_dir().join(format!(
            "ccs-claude.{}",
            &protocol::uid::new().unwrap()[20..]
        ));
        let home = root.join("home");
        std::fs::create_dir_all(&home).unwrap();
        let claude = stand_in_claude(&root);
        let agents = super::Agents {
            codex: None,
            claude: Some(&claude),
            agy: None,
            acp: &[],
        };
        let environment: HashMap<OsString, OsString> = HashMap::from([
            (OsString::from("HOME"), home.clone().into_os_string()),
            (OsString::from("SHELL"), OsString::from("/bin/sh")),
            (OsString::from("PATH"), OsString::from("/usr/bin:/bin")),
        ]);
        let store = crate::store::Store::open_temp("ccd-claude-acct");
        let _db = store.temp_db();
        let a = store.add_account("claude", "A").unwrap();
        let folder = protocol::root_dir()
            .join("accounts")
            .join("claude")
            .join(&a.id);
        let (answered, running) = sign_in(
            &store,
            &Arc::new(super::SignIns::default()),
            || {},
            &environment,
            agents,
            "s1".into(),
            a.id.clone(),
            std::time::Duration::from_secs(20),
        )
        .await;
        assert_eq!(
            serde_json::to_value(&answered).unwrap()["accounts"][0]["signing_in"],
            true,
            "{answered:?}"
        );
        running.unwrap().await.unwrap();
        assert!(
            !root.join("shared").exists(),
            "the person's shared identity was written"
        );
        assert!(
            folder.join(".claude.json").exists(),
            "the account's identity is in its own folder"
        );
        let listed = serde_json::to_value(
            super::with_signed_in(
                &store.accounts().unwrap(),
                &environment,
                agents,
                super::listing(&store, None),
            )
            .await,
        )
        .unwrap();
        assert_eq!(listed["accounts"][0]["signed_in"], true, "{listed}");
        // The email of the account that just signed in.
        let on_a = super::AccountEnv::for_account(&protocol::root_dir(), &a)
            .unwrap()
            .unwrap();
        let facts = super::read_claude_facts(&environment, &on_a, &claude)
            .await
            .unwrap();
        // Only the email and the plan are kept: the organisation, its tier and the rest never leave the read.
        let mut kept = serde_json::to_value(&facts).unwrap();
        kept.as_object_mut().unwrap().remove("read_at");
        assert_eq!(
            kept,
            serde_json::json!({"provider_id": a.id, "email": format!("{}@example.test", a.id), "plan": "max"})
        );
        // A link inside the folder to a place outside it, which its removal must not follow.
        std::fs::write(root.join("item-default"), "external").unwrap();
        let outside = root.join("outside");
        std::fs::create_dir_all(&outside).unwrap();
        std::fs::write(outside.join("kept"), "the person's").unwrap();
        std::os::unix::fs::symlink(&outside, folder.join("link-out")).unwrap();
        // An unknown account id cannot remove a directory.
        let refused = serde_json::to_value(
            super::remove_with(
                &store,
                &super::SignIns::default(),
                &environment,
                agents,
                "r0".into(),
                "missing-account".to_owned(),
            )
            .await,
        )
        .unwrap();
        assert_eq!(refused["type"], "accounts_refused", "{refused}");
        // Removed: signed out with the same two variables, the row gone.
        let removed = serde_json::to_value(
            super::remove_with(
                &store,
                &super::SignIns::default(),
                &environment,
                agents,
                "r1".into(),
                a.id.clone(),
            )
            .await,
        )
        .unwrap();
        assert_eq!(removed["accounts"], serde_json::json!([]), "{removed}");
        assert!(
            !root.join(format!("item-{}", a.id)).exists(),
            "its keychain item is gone"
        );
        assert!(
            root.join("item-default").exists(),
            "the person's own is untouched"
        );
        assert!(super::missing_file(&folder.join("link-out")));
        assert_eq!(
            std::fs::read_to_string(outside.join("kept")).unwrap(),
            "the person's"
        );
        let _ = std::fs::remove_dir_all(&folder);
        let _ = std::fs::remove_dir_all(&root);
    }

    /// **A Claude Code account's plan limits are read through the host's `--usage` launch** (306 Slice F) with the
    /// account's two variables: the plan-wide windows it names become usage windows (seven days as 10 080 minutes, the
    /// share rounded to a whole percent, the reset in Unix seconds), with whether plan limits apply and the plan; a line
    /// the user's shell printed first is passed over.
    #[tokio::test]
    async fn a_claude_accounts_plan_limits_are_read_through_the_host() {
        let _env = crate::ProcessEnvRead::take();
        let root = std::env::temp_dir().join(format!(
            "ccs-usage.{}",
            &protocol::uid::new().unwrap()[20..]
        ));
        std::fs::create_dir_all(root.join("home")).unwrap();
        let host = root.join("cc-agent-host");
        std::fs::write(
            &host,
            "#!/bin/sh\nprintf '%s %s %s\\n' \"$1\" \"$CLAUDE_SECURESTORAGE_CONFIG_DIR\" \"$CLAUDE_CONFIG_DIR\" > \"$(dirname \"$0\")/asked\"\n\
             echo 'a line from the shell'\n\
             echo '{\"available\":true,\"plan\":\"max\",\"windows\":[{\"name\":\"seven_day\",\"utilization\":41.6,\"resets_at\":1795928400},{\"name\":\"five_hour\",\"utilization\":99.6,\"resets_at\":1795924800}]}'\n",
        )
        .unwrap();
        std::process::Command::new("chmod")
            .arg("755")
            .arg(&host)
            .status()
            .unwrap();
        let environment: HashMap<OsString, OsString> = HashMap::from([
            (OsString::from("HOME"), root.join("home").into_os_string()),
            (OsString::from("SHELL"), OsString::from("/bin/sh")),
            (OsString::from("PATH"), OsString::from("/usr/bin:/bin")),
        ]);
        let store = crate::store::Store::open_temp("ccd-claude-usage");
        let _db = store.temp_db();
        let a = store.add_account("claude", "A").unwrap();
        let on_a = super::AccountEnv::for_account(&protocol::root_dir(), &a)
            .unwrap()
            .unwrap();
        let read =
            super::read_claude_usage(&environment, &on_a, Path::new("/stand-in/claude"), &host)
                .await;
        assert_eq!(
            read,
            Some((
                true,
                Some("max".to_string()),
                vec![
                    protocol::ws::UsageWindow {
                        used_percent: 42,
                        window_minutes: 7 * 24 * 60,
                        resets_at: 1_795_928_400,
                    },
                    protocol::ws::UsageWindow {
                        used_percent: 99,
                        window_minutes: 300,
                        resets_at: 1_795_924_800
                    }
                ]
            ))
        );
        let folder = on_a.folder().display().to_string();
        assert_eq!(
            std::fs::read_to_string(root.join("asked")).unwrap().trim(),
            format!("--usage {folder} {folder}"),
            "asked with both of the account's variables"
        );
        let _ = std::fs::remove_dir_all(on_a.folder());
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn a_failed_usage_read_keeps_the_sample_but_cannot_verify_a_person() {
        let cache = super::Facts::default();
        let sample =
            |person: &str, windows: Vec<protocol::ws::UsageWindow>| protocol::ws::AccountFacts {
                provider_id: Some(person.into()),
                email: Some(format!("{person}@example.test")),
                plan: None,
                limits_available: None,
                windows,
                read_at: person.into(),
            };
        let window = protocol::ws::UsageWindow {
            used_percent: 40,
            window_minutes: 300,
            resets_at: 300,
        };
        cache.read("row", Some(sample("one", vec![window.clone()])));
        cache.failed_read("row", None);
        let held = cache.get("row").unwrap();
        assert_eq!(held.windows.as_slice(), std::slice::from_ref(&window));
        assert!(held.provider_id.is_none() && held.email.is_none());
        assert_eq!(held.read_at, "one");
        cache.failed_read("row", Some(sample("one", vec![])));
        assert_eq!(cache.get("row").unwrap(), sample("one", vec![window]));
        cache.failed_read("row", Some(sample("two", vec![])));
        assert_eq!(cache.get("row").unwrap(), sample("two", vec![]));
        cache.read("row", None);
        assert!(cache.get("row").is_none());
    }

    #[test]
    fn only_usage_rows_awaiting_their_first_read_report_pending() {
        let store = crate::store::Store::open_temp("ccd-pending-facts");
        let _db = store.temp_db();
        let claude = store.add_account("claude", "Work").unwrap();
        let qwen = store.add_account("qwen-code", "Work").unwrap();
        let facts = super::Facts::default();
        let pending = |id: &str| {
            let reply = serde_json::to_value(facts.told(super::listing(&store, None))).unwrap();
            reply["accounts"]
                .as_array()
                .unwrap()
                .iter()
                .find(|row| row["id"] == id)
                .unwrap()
                .get("facts_pending")
                .cloned()
        };
        assert_eq!(pending(&claude.id), Some(serde_json::json!(true)));
        assert_eq!(pending(&qwen.id), None);
        facts.read(&claude.id, None);
        assert_eq!(
            pending(&claude.id),
            None,
            "an unsuccessful read has finished"
        );
        let retry = || {
            serde_json::to_value(facts.told(super::listing(&store, None))).unwrap()
                ["facts_retry_after_ms"]
                .as_u64()
                .unwrap()
        };
        assert!((1..=60_000).contains(&retry()));
        facts.age(&claude.id);
        assert_eq!(retry(), 0);
    }

    /// **A sign-in read begun before a sign-in ended is never shown** (round 2): the read's answer, older than the
    /// end, is not written, and the account's own held answer went with the end, so its row says nothing of its
    /// sign-in until it is read again; no timing, the calls in the order the race makes them.
    #[test]
    fn a_sign_in_read_begun_before_a_sign_in_ended_is_never_shown() {
        let store = crate::store::Store::open_temp("ccd-signed-race");
        let _db = store.temp_db();
        let x = store.add_account("codex", "X").unwrap();
        let facts = super::Facts::default();
        let read_as = |signed_in: bool| {
            let mut listing = super::listing(&store, None);
            if let protocol::ws::ServerMessage::Accounts { accounts, .. } = &mut listing {
                accounts[0].signed_in = Some(signed_in);
            }
            listing
        };
        // An earlier round held X signed out.
        let first = facts.signed_stale().unwrap();
        facts.keep_signed(&read_as(false), first);
        // A round begins its read; X's login ends meanwhile; the round's read, from before the end, comes in.
        facts.forget_signed();
        let begun = facts.signed_stale().unwrap();
        facts.forget(&x.id);
        facts.forget_signed();
        facts.keep_signed(&read_as(false), begun);
        let told = serde_json::to_value(facts.told(super::listing(&store, None))).unwrap();
        assert_eq!(
            told["accounts"][0].get("signed_in"),
            None,
            "not read yet: {told}"
        );
        assert!(facts.signed_stale().is_some(), "read again");
    }

    #[test]
    fn removing_a_credential_refuses_a_link_in_its_parent_path() {
        let id = protocol::uid::new().unwrap();
        let root = std::env::temp_dir().join(&id);
        let provider = root.join("accounts/opencode");
        let folder = provider.join(&id);
        let target = root.join("target");
        std::fs::create_dir_all(target.join("opencode")).unwrap();
        std::fs::write(target.join("opencode/auth.json"), "shared").unwrap();
        std::fs::create_dir_all(&provider).unwrap();

        std::os::unix::fs::symlink(&target, &folder).unwrap();
        let remove = || super::remove_credential(&root, "opencode", &id, "opencode/auth.json");
        assert!(remove().is_err());
        std::fs::remove_file(&folder).unwrap();
        std::fs::create_dir(&folder).unwrap();
        std::os::unix::fs::symlink(target.join("opencode"), folder.join("opencode")).unwrap();
        assert!(remove().is_err());
        assert_eq!(
            std::fs::read_to_string(target.join("opencode/auth.json")).unwrap(),
            "shared"
        );
        std::fs::remove_dir_all(root).unwrap();
    }

    /// **A sign-in Codex keeps in the computer's credential store is not separate** (306): with Codex storing its
    /// credential outside the account's home (the keyring), a sign-in that ends signed in leaves no auth.json in
    /// the home: the listing reports a missing credential.
    #[tokio::test]
    async fn a_codex_account_without_a_slot_credential_is_signed_out() {
        let _env = crate::ProcessEnvRead::take();
        let root = std::env::temp_dir().join(format!(
            "ccs-keyring.{}",
            &protocol::uid::new().unwrap()[20..]
        ));
        let home = root.join("home");
        std::fs::create_dir_all(home.join(".codex")).unwrap();
        let codex = stand_in_codex(&root);
        std::fs::write(root.join("keyring"), "").unwrap();
        let environment: HashMap<OsString, OsString> = HashMap::from([
            (OsString::from("HOME"), home.clone().into_os_string()),
            (OsString::from("SHELL"), OsString::from("/bin/sh")),
            (OsString::from("PATH"), OsString::from("/usr/bin:/bin")),
        ]);
        let store = crate::store::Store::open_temp("ccd-keyring");
        let _db = store.temp_db();
        let a = store.add_account("codex", "A").unwrap();
        let sign_ins = Arc::new(super::SignIns::default());
        let (_, running) = sign_in(
            &store,
            &sign_ins,
            || {},
            &environment,
            super::Agents {
                codex: Some(&codex),
                claude: None,
                agy: None,
                acp: &[],
            },
            "s1".into(),
            a.id.clone(),
            std::time::Duration::from_secs(20),
        )
        .await;
        running.unwrap().await.unwrap();
        let reply = serde_json::to_value(
            super::with_signed_in(
                &store.accounts().unwrap(),
                &environment,
                super::Agents {
                    codex: Some(&codex),
                    claude: None,
                    agy: None,
                    acp: &[],
                },
                super::listing(&store, None),
            )
            .await,
        )
        .unwrap();
        assert_eq!(
            reply["accounts"][0]["signed_in"].as_bool(),
            Some(false),
            "{reply}"
        );
        let _ = std::fs::remove_dir_all(
            protocol::root_dir()
                .join("accounts")
                .join("codex")
                .join(&a.id),
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    /// A stand-in `agy` in `root` answering `agy acp` (its state in `root`, or with `--gemini-dir <folder>` in that
    /// folder) as agy 1.5.15 does for a sign-in: `authenticate` signs it in
    /// (a file `signed`; with a file `hang`, only after 30 s), `logout` out; `session/new` signed in answers a
    /// session with a model option and, when a file `tier` names one, `_meta.antigravity.tier.name` (as `authenticate`
    /// does too); signed out,
    /// "Authentication required". Every line it reads goes to `asks`.
    pub(super) fn stand_in_agy(root: &Path) -> std::path::PathBuf {
        let d = root.display();
        let reply = |body: &str| format!(r#"printf '{{"jsonrpc":"2.0","id":%s,{body}}}\n' "$id""#);
        let script = format!(
            r#"#!/bin/sh
d='{d}'
if [ "$1" = acp ] && [ "$2" = --login ] && [ "$3" = --gemini-dir ] && [ "$4" = "$GEMINI_HOME" ]; then
  mkdir -p "$4/antigravity-cli"
  echo '{{"token":{{"access_token":"fixture"}},"auth_method":"consumer"}}' > "$4/antigravity-cli/antigravity-oauth-token"
  : > "$4/signed"; exit 0
fi
[ "$2" = --gemini-dir ] && d="$3"
while read -r line; do
  printf '%s\n' "$line" >> "$d/asks"
  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
  case "$line" in
    *'"initialize"'*) {init} ;;
    *'"authenticate"'*) [ -e "$d/hang" ] && sleep 30; : > "$d/signed"
      if [ -e "$d/tier" ]; then printf '{{"jsonrpc":"2.0","id":%s,"result":{{"_meta":{{"antigravity":{{"tier":{{"name":"%s"}}}}}}}}}}\n' "$id" "$(cat "$d/tier")"; else {empty}; fi ;;
    *'"logout"'*) [ -e "$d/keep" ] || rm -f "$d/signed"; {empty} ;;
    *'"session/close"'*) {empty} ;;
    *'"session/new"'*)
      if [ ! -e "$d/signed" ]; then {refused}
      elif [ -e "$d/tier" ]; then printf '{{"jsonrpc":"2.0","id":%s,"result":{{"sessionId":"s","configOptions":[{{"category":"model","options":[]}}],"_meta":{{"antigravity":{{"tier":{{"name":"%s"}}}}}}}}}}\n' "$id" "$(cat "$d/tier")"
      else {opened}
      fi ;;
  esac
done
"#,
            init = reply(r#""result":{"protocolVersion":1}"#),
            empty = reply(r#""result":{}"#),
            refused = reply(r#""error":{"code":-32000,"message":"Authentication required"}"#),
            opened = reply(
                r#""result":{"sessionId":"s","configOptions":[{"category":"model","options":[]}]}"#
            ),
        );
        let agy = root.join("agy");
        std::fs::write(&agy, script).unwrap();
        std::fs::set_permissions(&agy, std::os::unix::fs::PermissionsExt::from_mode(0o755))
            .unwrap();
        agy
    }

    /// **The listing names Antigravity's account in use, as it names Claude Code's and Codex's** (306): an app marks
    /// the selected account's row.
    #[test]
    fn the_listing_names_antigravitys_account_in_use() {
        let store = crate::store::Store::open_temp("ccd-agy-active");
        let _db = store.temp_db();
        let b = store.add_account("antigravity", "B").unwrap();
        assert!(store.activate_account("antigravity", &b.id).unwrap());
        let listed = serde_json::to_value(super::listing(&store, None)).unwrap();
        assert_eq!(
            listed["active"],
            serde_json::json!([{"agent": "antigravity", "account_id": b.id}]),
            "{listed}"
        );
    }

    /// **`new_sessions_only` is the choice without the move** (minor 91): the same `activate_account` ask makes the
    /// account the one new starts use, and with the flag marks no running session to move; without it each is marked.
    #[test]
    fn an_activation_for_new_sessions_only_moves_no_running_session() {
        use protocol::ws::ClientMessage;
        let store = crate::store::Store::open_temp("ccd-new-only");
        let _db = store.temp_db();
        let a = store.add_account("codex", "A").unwrap();
        let b = store.add_account("codex", "B").unwrap();
        let run = protocol::uid::new().unwrap();
        let now = protocol::time::now_rfc3339();
        let row = crate::store::SessionRow {
            session_uid: run.clone(),
            session_id: "cx-1".into(),
            cwd: "/tmp".into(),
            claude_session_id: None,
            transcript_path: None,
            lifecycle: protocol::event::Lifecycle::Live,
            created_at: now.clone(),
            updated_at: now,
            agent: AgentKind::Codex,
            codex_thread_id: Some("th_ABC123".into()),
        };
        assert_eq!(
            store
                .begin_run(&row, &run, None, Some((&a.id, &a.slot_id)))
                .unwrap(),
            None
        );
        let activate = |account: &str, new_sessions_only: bool| ClientMessage::ActivateAccount {
            request_id: "r".into(),
            agent: AgentKind::Codex,
            account_id: account.to_owned(),
            new_sessions_only,
        };
        let listed = serde_json::to_value(super::answer(&store, activate(&b.id, true))).unwrap();
        assert_eq!(
            listed["active"],
            serde_json::json!([{"agent": "codex", "account_id": b.id}]),
            "{listed}"
        );
        assert_eq!(
            store.switch_state(&run).unwrap(),
            None,
            "the run stays on A"
        );

        super::answer(&store, activate(&a.id, false));
        super::answer(&store, activate(&b.id, false));
        assert_eq!(
            store.switch_state(&run).unwrap(),
            Some(crate::store::Store::SWITCH_WAITING)
        );
    }

    /// **An added Antigravity account's sign-in is agy's in its own folder** (306 #5): the listing's `signed_in` for each
    /// Antigravity account is what agy says in that account's home (`--gemini-dir`), not the person's own agy's.
    #[tokio::test]
    async fn an_antigravity_accounts_sign_in_is_read_in_its_own_folder() {
        let _env = crate::ProcessEnvRead::take();
        let root = std::env::temp_dir().join(format!(
            "ccs-agysigned.{}",
            &protocol::uid::new().unwrap()[20..]
        ));
        let home = root.join("home");
        std::fs::create_dir_all(&home).unwrap();
        let agy = stand_in_agy(&root);
        let environment: HashMap<OsString, OsString> = HashMap::from([
            (OsString::from("HOME"), home.into_os_string()),
            (OsString::from("SHELL"), OsString::from("/bin/sh")),
            (OsString::from("PATH"), OsString::from("/usr/bin:/bin")),
        ]);
        let store = crate::store::Store::open_temp("ccd-agysigned");
        let _db = store.temp_db();
        // The person's own agy is signed in; A is too, in its folder; B is not.
        std::fs::write(root.join("signed"), "").unwrap();
        let a = store.add_account("antigravity", "A").unwrap();
        let b = store.add_account("antigravity", "B").unwrap();
        let folder = |account: &crate::store::Account| {
            super::AccountEnv::for_account(&protocol::root_dir(), account)
                .unwrap()
                .unwrap()
                .folder()
                .to_path_buf()
        };
        std::fs::write(folder(&a).join("signed"), "").unwrap();
        let listed = serde_json::to_value(
            super::with_signed_in(
                &store.accounts().unwrap(),
                &environment,
                super::Agents {
                    codex: None,
                    claude: None,
                    agy: Some(&agy),
                    acp: &[],
                },
                super::listing(&store, None),
            )
            .await,
        )
        .unwrap();
        let signed = |id: &str| {
            listed["accounts"]
                .as_array()
                .unwrap()
                .iter()
                .find(|account| account["id"] == id)
                .map(|account| account["signed_in"].clone())
        };
        assert_eq!(signed(&a.id), Some(serde_json::json!(true)), "{listed}");
        assert_eq!(signed(&b.id), Some(serde_json::json!(false)), "{listed}");
        let _ = std::fs::remove_dir_all(folder(&a));
        let _ = std::fs::remove_dir_all(folder(&b));
        let _ = std::fs::remove_dir_all(&root);
    }

    #[tokio::test]
    async fn removing_an_antigravity_account_signs_out_its_folder_and_keeps_what_a_run_records() {
        let _env = crate::ProcessEnvRead::take();
        let root = std::env::temp_dir().join(format!(
            "ccs-agyremove.{}",
            &protocol::uid::new().unwrap()[20..]
        ));
        let home = root.join("home");
        std::fs::create_dir_all(&home).unwrap();
        let agy = stand_in_agy(&root);
        let environment: HashMap<OsString, OsString> = HashMap::from([
            (OsString::from("HOME"), home.into_os_string()),
            (OsString::from("SHELL"), OsString::from("/bin/sh")),
            (OsString::from("PATH"), OsString::from("/usr/bin:/bin")),
        ]);
        let store = crate::store::Store::open_temp("ccd-agyremove");
        let _db = store.temp_db();
        // The person's own agy, signed in.
        std::fs::write(root.join("signed"), "").unwrap();
        let a = store.add_account("antigravity", "A").unwrap();
        let b = store.add_account("antigravity", "B").unwrap();
        let folder = |account: &crate::store::Account| {
            let home = super::AccountEnv::for_account(&protocol::root_dir(), account)
                .unwrap()
                .unwrap();
            std::fs::write(home.folder().join("signed"), "").unwrap();
            home.folder().to_path_buf()
        };
        let (on_a, on_b) = (folder(&a), folder(&b));
        let conversation = on_a.join("antigravity-cli/conversations/sess-1.db");
        std::fs::create_dir_all(conversation.parent().unwrap()).unwrap();
        std::fs::write(&conversation, "the run's conversation").unwrap();
        // An ended run recorded on A.
        let run = protocol::uid::new().unwrap();
        let now = protocol::time::now_rfc3339();
        let row = crate::store::SessionRow {
            session_uid: run.clone(),
            session_id: "ag-1".into(),
            cwd: "/tmp".into(),
            claude_session_id: None,
            transcript_path: None,
            lifecycle: protocol::event::Lifecycle::Live,
            created_at: now.clone(),
            updated_at: now,
            agent: protocol::agent::AgentKind::ANTIGRAVITY,
            codex_thread_id: None,
        };
        assert_eq!(
            store
                .begin_run(&row, &run, None, Some((&a.id, &a.slot_id)))
                .unwrap(),
            None
        );
        store
            .set_lifecycle(&run, protocol::event::Lifecycle::Exited)
            .unwrap();
        let agents = super::Agents {
            codex: None,
            claude: None,
            agy: Some(&agy),
            acp: &[],
        };
        let remove = |id: &str| {
            let (environment, store) = (&environment, &store);
            let id = id.to_string();
            async move {
                serde_json::to_value(
                    super::remove_with(
                        store,
                        &super::SignIns::default(),
                        environment,
                        agents,
                        "r".into(),
                        id,
                    )
                    .await,
                )
                .unwrap()
            }
        };
        std::fs::write(on_a.join("keep"), "").unwrap();
        let kept = remove(&a.id).await;
        assert_eq!(kept["type"], "accounts_refused", "agy is still signed in");
        assert!(on_a.join("signed").exists());
        assert_eq!(store.accounts().unwrap().len(), 2);
        std::fs::remove_file(on_a.join("keep")).unwrap();
        let left = remove(&b.id).await;
        assert_eq!(left["accounts"].as_array().map(Vec::len), Some(1), "{left}");
        assert!(on_b.is_dir());
        assert!(super::missing_file(&on_b.join("signed")));
        let gone = remove(&a.id).await;
        assert_eq!(gone["accounts"], serde_json::json!([]), "{gone}");
        assert!(
            !on_a.join("signed").exists(),
            "A is signed out in its own folder"
        );
        assert_eq!(
            std::fs::read_to_string(&conversation).unwrap(),
            "the run's conversation",
            "the folder a run records stays"
        );
        assert!(
            root.join("signed").exists(),
            "the person's own agy is still signed in"
        );
        let _ = std::fs::remove_dir_all(&on_a);
        let _ = std::fs::remove_dir_all(&on_b);
        let _ = std::fs::remove_dir_all(&root);
    }

    /// **A sign-in not finished ends, and a new one replaces the one going** (306 Slice B, B3): a login that waits past
    /// its bound is ended and refused `sign_in_timed_out`; a second sign-in ends the first's login, whose request is
    /// answered with the listing as it stands, and runs its own.
    #[tokio::test]
    async fn a_sign_in_times_out_and_a_new_one_replaces_the_one_going() {
        let _env = crate::ProcessEnvRead::take();
        let root = std::env::temp_dir().join(format!(
            "ccs-signin2.{}",
            &protocol::uid::new().unwrap()[20..]
        ));
        let home = root.join("home");
        std::fs::create_dir_all(home.join(".codex")).unwrap();
        let codex = stand_in_codex(&root);
        let environment: HashMap<OsString, OsString> = HashMap::from([
            (OsString::from("HOME"), home.clone().into_os_string()),
            (OsString::from("SHELL"), OsString::from("/bin/sh")),
            (OsString::from("PATH"), OsString::from("/usr/bin:/bin")),
        ]);
        let store = crate::store::Store::open_temp("ccd-signin2");
        let _db = store.temp_db();
        let a = store.add_account("codex", "A").unwrap();
        let sign_ins = Arc::new(super::SignIns::default());
        let (changed, heard) = std::sync::mpsc::channel::<()>();
        let signed_in = || async {
            let reply = super::with_signed_in(
                &store.accounts().unwrap(),
                &environment,
                super::Agents {
                    codex: Some(&codex),
                    claude: None,
                    agy: None,
                    acp: &[],
                },
                super::listing(&store, None),
            )
            .await;
            serde_json::to_value(&reply).unwrap()["accounts"][0]["signed_in"].clone()
        };
        let gone = |pid: i32| async move {
            for _ in 0..100 {
                // SAFETY: kill(2) with signal 0 only asks whether the process exists.
                if unsafe { libc::kill(pid, 0) } != 0 {
                    return true;
                }
                tokio::time::sleep(std::time::Duration::from_millis(50)).await;
            }
            false
        };
        let pid = || async {
            for _ in 0..200 {
                if let Some(pid) = std::fs::read_to_string(root.join("pid"))
                    .ok()
                    .and_then(|s| s.trim().parse::<i32>().ok())
                {
                    return pid;
                }
                tokio::time::sleep(std::time::Duration::from_millis(25)).await;
            }
            panic!("the login never started");
        };

        std::fs::write(root.join("hang"), "").unwrap();
        let (_, late) = sign_in(
            &store,
            &sign_ins,
            {
                let changed = changed.clone();
                move || {
                    let _ = changed.send(());
                }
            },
            &environment,
            super::Agents {
                codex: Some(&codex),
                claude: None,
                agy: None,
                acp: &[],
            },
            "s1".into(),
            a.id.clone(),
            std::time::Duration::from_millis(600),
        )
        .await;
        late.unwrap().await.unwrap();
        assert!(
            heard.try_recv().is_ok(),
            "the list is pushed when the bound ends the login"
        );
        assert_eq!(
            signed_in().await,
            false,
            "a login ended by the bound signed nothing in"
        );
        let kid = || {
            std::fs::read_to_string(root.join("kid"))
                .unwrap()
                .trim()
                .parse::<i32>()
                .unwrap()
        };
        assert!(gone(pid().await).await, "the timed-out login is ended");
        assert!(
            gone(kid()).await,
            "and the login it started, as a launcher's child"
        );
        std::fs::remove_file(root.join("pid")).unwrap();

        let (_, first) = sign_in(
            &store,
            &sign_ins,
            {
                let changed = changed.clone();
                move || {
                    let _ = changed.send(());
                }
            },
            &environment,
            super::Agents {
                codex: Some(&codex),
                claude: None,
                agy: None,
                acp: &[],
            },
            "s2".into(),
            a.id.clone(),
            std::time::Duration::from_secs(20),
        )
        .await;
        let first_pid = pid().await;
        let first_kid = kid();
        std::fs::remove_file(root.join("hang")).unwrap();
        let (_, second) = sign_in(
            &store,
            &sign_ins,
            {
                let changed = changed.clone();
                move || {
                    let _ = changed.send(());
                }
            },
            &environment,
            super::Agents {
                codex: Some(&codex),
                claude: None,
                agy: None,
                acp: &[],
            },
            "s3".into(),
            a.id.clone(),
            std::time::Duration::from_secs(20),
        )
        .await;
        first.unwrap().await.unwrap();
        assert!(
            gone(first_pid).await,
            "the first login is ended by the second sign-in"
        );
        assert!(gone(first_kid).await, "and the login it started");
        second.unwrap().await.unwrap();
        assert_eq!(
            signed_in().await,
            true,
            "the second sign-in's login signed A in"
        );
        let _ = std::fs::remove_dir_all(
            protocol::root_dir()
                .join("accounts")
                .join("codex")
                .join(&a.id),
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    #[tokio::test]
    async fn removing_a_codex_account_preserves_each_homes_own_history() {
        let _env = crate::ProcessEnvRead::take();
        let root = std::env::temp_dir().join(format!(
            "ccs-remove.{}",
            &protocol::uid::new().unwrap()[20..]
        ));
        let home = root.join("home");
        std::fs::create_dir_all(home.join(".codex").join("sessions")).unwrap();
        std::fs::write(
            home.join(".codex").join("sessions").join("rollout-a.jsonl"),
            "{}",
        )
        .unwrap();
        let codex = stand_in_codex(&root);
        let environment: HashMap<OsString, OsString> = HashMap::from([
            (OsString::from("HOME"), home.clone().into_os_string()),
            (OsString::from("SHELL"), OsString::from("/bin/sh")),
            (OsString::from("PATH"), OsString::from("/usr/bin:/bin")),
        ]);
        let store = crate::store::Store::open_temp("ccd-remove");
        let _db = store.temp_db();
        let a = store.add_account("codex", "A").unwrap();
        assert!(store.activate_account("codex", &a.id).unwrap());
        let folder = protocol::root_dir()
            .join("accounts")
            .join("codex")
            .join(&a.id);
        let (_, running) = sign_in(
            &store,
            &Arc::new(super::SignIns::default()),
            || {},
            &environment,
            super::Agents {
                codex: Some(&codex),
                claude: None,
                agy: None,
                acp: &[],
            },
            "s1".into(),
            a.id.clone(),
            std::time::Duration::from_secs(20),
        )
        .await;
        running.unwrap().await.unwrap();
        assert!(folder.join("auth.json").exists(), "signed in");

        std::fs::write(root.join("keep"), "").unwrap();
        let kept = serde_json::to_value(
            super::remove_with(
                &store,
                &super::SignIns::default(),
                &environment,
                super::Agents {
                    codex: Some(&codex),
                    claude: None,
                    agy: None,
                    acp: &[],
                },
                "r1".into(),
                a.id.clone(),
            )
            .await,
        )
        .unwrap();
        assert_eq!(
            (kept["type"].as_str(), kept["code"].as_str()),
            (Some("accounts_refused"), Some("accounts_unavailable")),
            "{kept}"
        );
        assert_eq!(
            store.accounts().unwrap().len(),
            1,
            "nothing removed while the credential is there"
        );
        std::fs::remove_file(root.join("keep")).unwrap();

        let gone = serde_json::to_value(
            super::remove_with(
                &store,
                &super::SignIns::default(),
                &environment,
                super::Agents {
                    codex: Some(&codex),
                    claude: None,
                    agy: None,
                    acp: &[],
                },
                "r2".into(),
                a.id.clone(),
            )
            .await,
        )
        .unwrap();
        assert_eq!(
            (
                gone["type"].as_str(),
                gone["accounts"].clone(),
                gone["active"].clone()
            ),
            (
                Some("accounts"),
                serde_json::json!([]),
                serde_json::json!([])
            ),
            "{gone}"
        );
        let logouts = std::fs::read_to_string(root.join("logouts")).unwrap();
        assert!(
            logouts.lines().all(|line| Path::new(line) == folder),
            "D1: {logouts}"
        );
        assert!(
            folder.join("auth.json").symlink_metadata().is_err(),
            "the credential is gone"
        );
        assert!(super::missing_file(&folder.join("sessions")));
        assert!(home.join(".codex/sessions/rollout-a.jsonl").is_file());
        let _ = std::fs::remove_dir_all(&folder);
        let _ = std::fs::remove_dir_all(&root);
    }

    /// **Removing an account ends its sign-in first** (306 Slice D, minor 1): a sign-in held for A, then A removed: by
    /// the time the removal answers, the login and the child it started are gone, so no credential can land in the
    /// kept home later.
    #[tokio::test]
    async fn removing_an_account_ends_its_sign_in_first() {
        let _env = crate::ProcessEnvRead::take();
        let root = std::env::temp_dir().join(format!(
            "ccs-remove2.{}",
            &protocol::uid::new().unwrap()[20..]
        ));
        let home = root.join("home");
        std::fs::create_dir_all(home.join(".codex")).unwrap();
        let codex = stand_in_codex(&root);
        let environment: HashMap<OsString, OsString> = HashMap::from([
            (OsString::from("HOME"), home.clone().into_os_string()),
            (OsString::from("SHELL"), OsString::from("/bin/sh")),
            (OsString::from("PATH"), OsString::from("/usr/bin:/bin")),
        ]);
        let store = crate::store::Store::open_temp("ccd-remove2");
        let _db = store.temp_db();
        let a = store.add_account("codex", "A").unwrap();
        let sign_ins = Arc::new(super::SignIns::default());
        std::fs::write(root.join("hang"), "").unwrap();
        let read = |name: &str| -> Option<i32> {
            std::fs::read_to_string(root.join(name))
                .ok()?
                .trim()
                .parse()
                .ok()
        };
        let alive = |pid: i32| unsafe { libc::kill(pid, 0) } == 0;
        let (_, running) = sign_in(
            &store,
            &sign_ins,
            || {},
            &environment,
            super::Agents {
                codex: Some(&codex),
                claude: None,
                agy: None,
                acp: &[],
            },
            "s1".into(),
            a.id.clone(),
            std::time::Duration::from_secs(20),
        )
        .await;
        // The stand-in writes `pid` after `kid`: once it is there, so is the login's child.
        while read("pid").is_none() {
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let removed = super::remove_with(
            &store,
            &sign_ins,
            &environment,
            super::Agents {
                codex: Some(&codex),
                claude: None,
                agy: None,
                acp: &[],
            },
            "r1".into(),
            a.id.clone(),
        )
        .await;
        assert!(
            !alive(read("pid").unwrap()),
            "the login is gone when the removal answers"
        );
        assert!(!alive(read("kid").unwrap()), "and the login it started");
        running.unwrap().await.unwrap();
        assert_eq!(
            serde_json::to_value(&removed).unwrap()["accounts"],
            serde_json::json!([])
        );
        let _ = std::fs::remove_dir_all(
            protocol::root_dir()
                .join("accounts")
                .join("codex")
                .join(&a.id),
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn codex_shares_only_its_configuration() {
        let store = crate::store::Store::open_temp("codex-shared-config");
        let db = store.temp_db();
        let root = db.path().parent().unwrap();
        let own = db.path().with_extension("cli");
        std::fs::create_dir(&own).unwrap();
        for name in ["config.toml", "auth.json", "state_5.sqlite", "other-secret"] {
            std::fs::write(own.join(name), "fixture").unwrap();
        }
        let row = store.add_account("codex", "Work").unwrap();
        let slot = super::AccountEnv::for_account(root, &row).unwrap().unwrap();
        slot.link_shared(&HashMap::from([(
            "CODEX_HOME".into(),
            own.clone().into_os_string(),
        )]));
        assert_eq!(
            std::fs::read_link(slot.folder().join("config.toml")).unwrap(),
            own.join("config.toml")
        );
        assert_eq!(slot.folder().read_dir().unwrap().count(), 1);
    }

    #[tokio::test]
    async fn removing_an_opencode_account_keeps_its_local_conversations() {
        let _env = crate::ProcessEnvRead::take();
        let store = crate::store::Store::open_temp("ccd-remove-opencode");
        let account = store.add_account("opencode", "Work").unwrap();
        let home = super::AccountEnv::for_account(&protocol::root_dir(), &account)
            .unwrap()
            .unwrap();
        let share = std::env::temp_dir().join(&account.id);
        std::fs::create_dir_all(share.join("opencode")).unwrap();
        let environment = HashMap::from([(
            OsString::from("XDG_DATA_HOME"),
            share.clone().into_os_string(),
        )]);
        home.link_shared(&environment);
        let credential = home.folder().join("opencode/auth.json");
        std::fs::create_dir_all(credential.parent().unwrap()).unwrap();
        std::fs::write(&credential, "test credential").unwrap();
        let history = home.folder().join("opencode/opencode.db");
        rusqlite::Connection::open(&history)
            .unwrap()
            .execute_batch(
                "CREATE TABLE messages(body TEXT); INSERT INTO messages VALUES ('hello');
                 CREATE TABLE session(id TEXT); INSERT INTO session VALUES ('ses_kept');
                 CREATE TABLE credential(id TEXT, integration_id TEXT, value TEXT);
                 INSERT INTO credential VALUES ('c1', 'openai', '{\"type\":\"oauth\",\"access\":\"secret-credential-token\"}');
                 CREATE TABLE account(id TEXT, email TEXT, access_token TEXT);
                 INSERT INTO account VALUES ('a1', 'person@example.test', 'secret-account-token');",
            )
            .unwrap();
        assert!(history.symlink_metadata().unwrap().is_file());

        let reply = super::remove_with(
            &store,
            &super::SignIns::default(),
            &environment,
            super::Agents::default(),
            "r".into(),
            account.id,
        )
        .await;
        assert!(
            matches!(reply, protocol::ws::ServerMessage::Accounts { .. }),
            "{reply:?}"
        );
        assert!(store.accounts().unwrap().is_empty());
        assert!(super::missing_file(&credential));
        let db = rusqlite::Connection::open_with_flags(
            &history,
            rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
        )
        .expect("the account's conversation database must survive removal");
        let message: String = db
            .query_row("SELECT body FROM messages", [], |row| row.get(0))
            .unwrap();
        assert_eq!(message, "hello");
        // OpenCode 2's sign-in goes with the account; its sessions stay, and no token is left in the file.
        let count = |table: &str| {
            db.query_row(&format!("SELECT count(*) FROM {table}"), [], |row| {
                row.get::<_, i64>(0)
            })
            .unwrap()
        };
        assert_eq!(
            (count("credential"), count("account"), count("session")),
            (0, 0, 1)
        );
        drop(db);
        let bytes = std::fs::read(&history).unwrap();
        for token in ["secret-credential-token", "secret-account-token"] {
            assert!(
                !bytes
                    .windows(token.len())
                    .any(|window| window == token.as_bytes()),
                "{token} left in the database file"
            );
        }
        std::fs::remove_dir_all(home.folder()).unwrap();
        std::fs::remove_dir_all(share).unwrap();
    }

    #[tokio::test]
    async fn removing_an_account_without_a_logout_clears_its_own_files() {
        use protocol::acp::AcpProvider;
        let _env = crate::ProcessEnvRead::take();
        let store = crate::store::Store::open_temp("ccd-remove-home");
        let environment = crate::start_session::phone_environment();
        for (provider, credentials) in [
            (AcpProvider::OpenCode, &["opencode/auth.json"][..]),
            (
                AcpProvider::Hermes,
                &["auth.json", ".env", "shared/nous_auth.json"],
            ),
            (
                AcpProvider::Omp,
                &["agent.db", "agent.db-shm", "agent.db-wal"],
            ),
            (
                AcpProvider::QwenCode,
                &[
                    "settings.json",
                    "oauth_creds.json",
                    "subscription_credentials.json",
                    ".env",
                ],
            ),
        ] {
            let account = store.add_account(provider.wire_name(), "Work").unwrap();
            let home = super::AccountEnv::for_account(&protocol::root_dir(), &account)
                .unwrap()
                .unwrap();
            for name in credentials {
                let file = home.folder().join(name);
                std::fs::create_dir_all(file.parent().unwrap()).unwrap();
                std::fs::write(file, "test credential").unwrap();
            }
            if provider == AcpProvider::Hermes {
                std::fs::create_dir(home.folder().join("gateway")).unwrap();
                std::fs::write(home.folder().join("gateway_state.json"), "{}").unwrap();
            }
            let shared = store.temp_db();
            std::os::unix::fs::symlink(shared.path(), home.folder().join("old-link")).unwrap();
            let agents = [(provider, "/usr/bin/false".into())];
            let reply = super::remove_with(
                &store,
                &super::SignIns::default(),
                &environment,
                super::Agents {
                    acp: &agents,
                    ..Default::default()
                },
                "r".into(),
                account.id,
            )
            .await;
            assert!(
                matches!(reply, protocol::ws::ServerMessage::Accounts { .. }),
                "{reply:?}"
            );
            for name in credentials {
                assert!(
                    super::missing_file(&home.folder().join(name)),
                    "{provider:?} left {name}"
                );
            }
            if provider == AcpProvider::Hermes {
                assert!(home.folder().join("gateway").is_dir());
                assert_eq!(
                    std::fs::read_to_string(home.folder().join("gateway_state.json")).unwrap(),
                    "{}"
                );
            }
            assert!(super::missing_file(&home.folder().join("old-link")));
            assert!(shared.path().is_file());
            assert!(store.accounts().unwrap().is_empty());
            std::fs::remove_dir_all(home.folder()).unwrap();
        }
    }

    /// **A Grok account signs in and out with Grok's own commands, in its own home**: Add's sign-in runs `grok login
    /// --device-auth` with GROK_HOME the account's folder, so the token lands there; Remove runs `grok logout`, which leaves
    /// `{}`, and only then drops the row; a logout that leaves the token keeps the account.
    #[tokio::test]
    async fn a_grok_account_signs_in_and_out_in_its_own_home() {
        let _env = crate::ProcessEnvRead::take();
        let root = std::env::temp_dir().join(format!(
            "ccs-grok-in.{}",
            &protocol::uid::new().unwrap()[20..]
        ));
        let home = root.join("home");
        std::fs::create_dir_all(home.join(".grok").join("sessions")).unwrap();
        let grok = root.join("grok");
        std::fs::write(
            &grok,
            "#!/bin/sh\nhere=$(dirname \"$0\")\necho \"$* $GROK_HOME\" >> \"$here/runs\"\n\
             if [ \"$1\" = login ]; then echo '{\"https://issuer.example.test::cli\":{\"key\":\"fixture\"}}' > \"$GROK_HOME/auth.json\"; fi\n\
             if [ \"$1\" = logout ] && [ ! -e \"$here/keep\" ]; then echo '{}' > \"$GROK_HOME/auth.json\"; fi\n",
        )
        .unwrap();
        std::process::Command::new("chmod")
            .arg("755")
            .arg(&grok)
            .status()
            .unwrap();
        let environment: HashMap<OsString, OsString> = HashMap::from([
            (OsString::from("HOME"), home.clone().into_os_string()),
            (OsString::from("SHELL"), OsString::from("/bin/sh")),
            (OsString::from("PATH"), OsString::from("/usr/bin:/bin")),
        ]);
        let store = crate::store::Store::open_temp("ccd-grok-in");
        let _db = store.temp_db();
        let a = store.add_account("grok", "Work").unwrap();
        let folder = protocol::root_dir()
            .join("accounts")
            .join("grok")
            .join(&a.id);
        let acp = [(protocol::acp::AcpProvider::Grok, grok.clone())];
        let agents = || super::Agents {
            codex: None,
            claude: None,
            agy: None,
            acp: &acp,
        };
        let (_, running) = sign_in(
            &store,
            &Arc::new(super::SignIns::default()),
            || {},
            &environment,
            agents(),
            "s1".into(),
            a.id.clone(),
            std::time::Duration::from_secs(20),
        )
        .await;
        running.unwrap().await.unwrap();
        assert!(
            std::fs::read_to_string(folder.join("auth.json"))
                .unwrap()
                .contains("\"key\""),
            "S1: the token is in the account's own home"
        );
        let runs = std::fs::read_to_string(root.join("runs")).unwrap();
        assert_eq!(
            runs.lines().next().unwrap(),
            format!("login --device-auth {}", folder.display()),
            "S2"
        );
        assert!(
            super::missing_file(&folder.join("sessions")),
            "session history stays private"
        );

        std::fs::write(root.join("keep"), "").unwrap();
        let kept = serde_json::to_value(
            super::remove_with(
                &store,
                &super::SignIns::default(),
                &environment,
                agents(),
                "r1".into(),
                a.id.clone(),
            )
            .await,
        )
        .unwrap();
        assert_eq!(
            kept["type"], "accounts_refused",
            "R1: still signed in, kept: {kept}"
        );
        std::fs::remove_file(root.join("keep")).unwrap();
        let gone = serde_json::to_value(
            super::remove_with(
                &store,
                &super::SignIns::default(),
                &environment,
                agents(),
                "r2".into(),
                a.id.clone(),
            )
            .await,
        )
        .unwrap();
        assert_eq!(gone["type"], "accounts", "R2: {gone}");
        assert!(store.accounts().unwrap().is_empty(), "R2: its row is gone");
        let _ = std::fs::remove_dir_all(&root);
    }

    /// Two empty agy homes under a fresh temp folder.
    fn two_agy_homes(tag: &str) -> (std::path::PathBuf, std::path::PathBuf) {
        let root = std::env::temp_dir().join(format!(
            "ccs-agycarry-{tag}.{}",
            &protocol::uid::new().unwrap()[20..]
        ));
        let (a, b) = (root.join("a"), root.join("b"));
        std::fs::create_dir_all(&a).unwrap();
        std::fs::create_dir_all(&b).unwrap();
        (a, b)
    }

    #[test]
    fn a_session_with_no_conversation_file_is_not_carried() {
        let (from, to) = two_agy_homes("noconv");
        let annotation = from.join("antigravity-cli/annotations/sess-1.pbtxt");
        std::fs::create_dir_all(annotation.parent().unwrap()).unwrap();
        std::fs::write(&annotation, "its annotation").unwrap();
        let said = super::carry_agy_session(&from, &to, "sess-1").unwrap_err();
        assert!(
            said.to_string().contains("choose that account again"),
            "{said}"
        );
        assert!(!to.join("antigravity-cli").exists(), "nothing is copied");
        assert!(annotation.is_file(), "the source keeps its files");
    }

    #[test]
    fn carrying_back_from_a_home_without_the_conversation_keeps_the_one_left_behind() {
        let (on_a, on_b) = two_agy_homes("back");
        let conversation = on_a.join("antigravity-cli/conversations/sess-1.db");
        std::fs::create_dir_all(conversation.parent().unwrap()).unwrap();
        std::fs::write(&conversation, "the run's conversation").unwrap();
        super::carry_agy_session(&on_a, &on_b, "sess-1").unwrap();
        std::fs::remove_file(on_b.join("antigravity-cli/conversations/sess-1.db")).unwrap();
        let said = super::carry_agy_session(&on_b, &on_a, "sess-1");
        assert_eq!(
            std::fs::read_to_string(&conversation).ok().as_deref(),
            Some("the run's conversation")
        );
        assert!(said.is_err());
    }
}

#[cfg(test)]
mod login_tests;
#[cfg(test)]
mod opencode_real_tests;
