//! An agent's accounts on this computer (N4, protocol minor 48).
//!
//! An account is a row in the store ([`crate::store::Account`]) and a folder of ccd's own, `<root>/accounts/<agent>/<id>/`
//! (0700), named only by the id ccd made. A start on it is given the folder in the one variable its agent reads for
//! that: Claude Code's config and sign-in store (`CLAUDE_CONFIG_DIR` and `CLAUDE_SECURESTORAGE_CONFIG_DIR`) and Codex's whole home (`CODEX_HOME`). An agent's
//! Default is the agent as it is on this computer: nothing is added to its environment and nothing taken out.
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

use std::collections::HashMap;
use std::ffi::OsString;
use std::os::unix::fs::DirBuilderExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use protocol::agent::AgentKind;

use crate::store::Account;

mod login;
mod profile;
pub(crate) mod spread;
pub(crate) use login::{bind_verified, clean_slots, legacy_add, staged_login};

/// `agent`'s ACP provider when it keeps accounts (`supports_accounts`), its account facts read from its spec.
fn account_spec(agent: &str) -> Option<&'static protocol::acp::spec::AcpSpec> {
    protocol::acp::AcpProvider::from_wire(agent)
        .map(|provider| provider.spec())
        .filter(|spec| spec.capabilities.supports_accounts)
}

/// `program`'s argv for its own `what` (`login`, `logout`): Codex's `login` / `logout`, Claude Code's
/// `auth login` / `auth logout`, an ACP provider's `account_login` / `account_logout`.
fn login_args<'a>(agent: &str, program: &'a Path, what: &'static str) -> Vec<&'a std::ffi::OsStr> {
    let mut args = vec![program.as_os_str()];
    if let Some(spec) = account_spec(agent) {
        let own = if what == "login" {
            spec.account_login
        } else {
            spec.account_logout
        };
        args.extend(own.iter().map(std::ffi::OsStr::new));
        return args;
    }
    if agent == "claude" {
        args.push(std::ffi::OsStr::new("auth"));
    }
    args.push(std::ffi::OsStr::new(what));
    if agent == "codex" {
        args.extend(CODEX_STORE.map(std::ffi::OsStr::new));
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
        let folder = root.join("accounts").join(agent).join(slot);
        protocol::fsperm::private_dir(&folder)?;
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

    /// The account `agent`'s starts use now, read once per start; None for its Default.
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

    /// A Codex account's home holds only its own credential (`auth.json`): every other entry of the person's own Codex
    /// home (`CODEX_HOME` in `environment`, else `~/.codex`) that it lacks is linked into it before each launch, so a
    /// start on the account has the person's config, trust, skills and threads, and a thread one account started
    /// resumes on another (measured on codex 0.170.0, 2026-11-22: linked homes share the state db and `sessions/`).
    /// The person's `sessions/` is made (0700) when it is not there yet, so an account's first thread is recorded in
    /// it. Accepted misses: a `CODEX_HOME` the person sets only in a shell file is not seen here (the home linked is
    /// the environment's, else `~/.codex`); and any other entry codex makes in the account's home before the person's
    /// home has it stays the account's own.
    /// An ACP provider's home is linked the same way, its spec naming the person's home (`account_home_default`) and
    /// the entries that stay the account's own: Grok's sign-in and service socket (measured on grok
    /// 1.0.98, 2026-12-04: a session records itself under `sessions/`).
    pub(crate) fn link_shared(&self, environment: &HashMap<OsString, OsString>) {
        let (default, credentials, other): (&str, &[&str], &[&str]) = match self.variable {
            "CODEX_HOME" => (".codex", &["auth.json"], &[]),
            variable => match protocol::acp::AcpProvider::ALL
                .iter()
                .map(|provider| provider.spec())
                .find(|spec| {
                    spec.account_env_var == Some(variable) && !spec.account_credentials.is_empty()
                }) {
                Some(spec) => (
                    spec.account_home_default,
                    spec.account_credentials,
                    spec.account_own,
                ),
                None => return,
            },
        };
        let own = match environment.get(std::ffi::OsStr::new(self.variable)) {
            Some(home) => PathBuf::from(home),
            None => match environment.get(std::ffi::OsStr::new("HOME")) {
                Some(home) => Path::new(home).join(default),
                None => return,
            },
        };
        if self.variable == "CODEX_HOME" {
            if let Err(err) = std::fs::DirBuilder::new()
                .recursive(true)
                .mode(0o700)
                .create(own.join("sessions"))
            {
                crate::log_error!("could not make the Codex home's sessions folder: {err}");
            }
        }
        link_entries(&own, &self.folder, &[credentials, other].concat());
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
        if self.variable == "CLAUDE_SECURESTORAGE_CONFIG_DIR" {
            let mut config = OsString::from("CLAUDE_CONFIG_DIR=");
            config.push(&self.folder);
            argv.push(config);
        }
        argv
    }
}

/// Links into `to` each entry of `from` that `to` lacks, but for the `kept` names, the account's own. A kept name
/// `dir/rest` (OpenCode's `opencode/auth.json`) makes `dir` a folder of `to`'s own, into which every entry of
/// `from/dir` but `rest` is linked the same way.
fn link_entries(from: &Path, to: &Path, kept: &[&str]) {
    let Ok(entries) = std::fs::read_dir(from) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let here = to.join(&name);
        let inner: Vec<&str> = kept
            .iter()
            .filter_map(|kept| kept.split_once('/'))
            .filter(|(dir, _)| name == *dir)
            .map(|(_, rest)| rest)
            .collect();
        if !inner.is_empty() {
            if here.symlink_metadata().is_err() {
                if let Err(err) = std::fs::DirBuilder::new().mode(0o700).create(&here) {
                    crate::log_error!(
                        "could not make {} in an account's home: {err}",
                        here.display()
                    );
                    continue;
                }
            }
            if here.symlink_metadata().is_ok_and(|meta| meta.is_dir()) {
                link_entries(&entry.path(), &here, &inner);
            }
            continue;
        }
        if kept.iter().any(|kept| name == *kept) || here.symlink_metadata().is_ok() {
            continue;
        }
        if let Err(err) = std::os::unix::fs::symlink(entry.path(), &here) {
            crate::log_error!(
                "could not link {} into an account's home: {err}",
                here.display()
            );
        }
    }
}

/// agy's folders that hold a session's own files, under its home: each file or folder there named for the session's id,
/// alone or before a `.` (`<id>.db`, `<id>.db-wal`, `<id>/`, `<id>.pbtxt`), measured on agy 1.5.15 (2026-11-26): with
/// them copied into another signed-in home, the session resumes there with its conversation.
const AGY_SESSION_FOLDERS: [&str; 3] = [
    "antigravity-cli/conversations",
    "antigravity-cli/brain",
    "antigravity-cli/annotations",
];

/// agy's home on `account`, its folder, or on its Default agy's own (`~/.gemini`, `HOME` in `environment`).
pub(crate) fn agy_home(
    account: Option<&AccountEnv>,
    environment: &HashMap<OsString, OsString>,
) -> Option<PathBuf> {
    match account {
        Some(account) => Some(account.folder.clone()),
        None => environment
            .get(std::ffi::OsStr::new("HOME"))
            .map(|home| Path::new(home).join(".gemini")),
    }
}

/// The HOME agy's print mode reads an account's folder from: `<folder>/.home`, whose `.gemini` is a link to the folder
/// itself (`..`), as agy's print mode takes no folder but `HOME/.gemini` (U7, 2026-11-26). So agy reads the account's
/// own sign-in, with no copy of it, and all it writes there lands in the account's folder, which goes whole, link and
/// all, when the account is removed. Made the first time it is asked for.
pub(crate) fn agy_print_home(folder: &Path) -> std::io::Result<PathBuf> {
    let home = folder.join(".home");
    protocol::fsperm::private_dir(&home)?;
    let gemini = home.join(".gemini");
    if gemini.symlink_metadata().is_err() {
        std::os::unix::fs::symlink("..", &gemini)?;
    }
    Ok(home)
}

/// Moves agy's session `id` from the home `from` into the home `to`: `to`'s files of that session are removed, then
/// `from`'s copied in, so the session resumed in `to` is the one it left in `from`. Nothing else in either home is
/// touched, and `from` keeps its copy. A link is neither followed nor copied. An id that is not one plain name, or a
/// session with no conversation file in `from` (`conversations/<id>.db`), moves nothing and is refused before anything
/// in `to` is removed.
pub(crate) fn carry_agy_session(from: &Path, to: &Path, id: &str) -> std::io::Result<()> {
    if id.is_empty() || id.starts_with('.') || id.contains('/') {
        return Err(std::io::Error::other(
            "agy named its session with more than a name",
        ));
    }
    if !from
        .join(AGY_SESSION_FOLDERS[0])
        .join(format!("{id}.db"))
        .is_file()
    {
        return Err(std::io::Error::other(
            "agy has no conversation file for it on the account it is on; choose that account again to carry on",
        ));
    }
    let named = |name: &std::ffi::OsStr| {
        name.to_str().is_some_and(|name| {
            name.strip_prefix(id)
                .is_some_and(|rest| rest.is_empty() || rest.starts_with('.'))
        })
    };
    for folder in AGY_SESSION_FOLDERS {
        let (source, target) = (from.join(folder), to.join(folder));
        if let Ok(entries) = std::fs::read_dir(&target) {
            for entry in entries.flatten().filter(|entry| named(&entry.file_name())) {
                if entry.file_type()?.is_dir() {
                    std::fs::remove_dir_all(entry.path())?;
                } else {
                    std::fs::remove_file(entry.path())?;
                }
            }
        }
        let Ok(entries) = std::fs::read_dir(&source) else {
            continue;
        };
        for entry in entries.flatten().filter(|entry| named(&entry.file_name())) {
            std::fs::DirBuilder::new()
                .recursive(true)
                .mode(0o700)
                .create(&target)?;
            copy_tree(&entry.path(), &target.join(entry.file_name()))?;
        }
    }
    Ok(())
}

/// `from`, a file or a folder with everything in it, copied to `to`; a link is left out.
fn copy_tree(from: &Path, to: &Path) -> std::io::Result<()> {
    let kind = std::fs::symlink_metadata(from)?.file_type();
    if kind.is_dir() {
        std::fs::DirBuilder::new().mode(0o700).create(to)?;
        for entry in std::fs::read_dir(from)?.flatten() {
            copy_tree(&entry.path(), &to.join(entry.file_name()))?;
        }
    } else if kind.is_file() {
        std::fs::copy(from, to)?;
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
            agent, account_id, ..
        } => match store.activate_account(agent.as_str(), account_id.as_deref()) {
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
        | ClientMessage::ActivateAccount { request_id, .. }
        | ClientMessage::SignInAgent { request_id, .. }
        | ClientMessage::SignOutAgent { request_id, .. } => request_id.clone(),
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
        request_id,
        accounts: accounts
            .into_iter()
            .map(|account| protocol::ws::AgentAccount {
                provider_id: account.provider_id,
                same_as: None,
                id: account.id,
                agent: AgentKind::from_str_lossy(&account.agent),
                label: account.label,
                signed_in: None,
                signing_in: false,
                not_separate: false,
                facts: None,
                email: account.email,
            })
            .collect(),
        active,
        defaults: Vec::new(),
        settings,
        agent_sign_ins: Vec::new(),
    }
}

/// What each account (and each agent's Default, keyed [`default_key`]) says of itself, and each account's sign-in, read
/// behind the accounts calls and kept in memory only: never stored, never logged. A read, found or not, is held for
/// [`FACTS_FRESH`]; the sign-ins are read again once that long has passed, or when a call may have changed one.
/// One refresh runs at a time; a call during one asks it to go round once more.
#[derive(Default)]
pub(crate) struct Facts {
    known:
        std::sync::Mutex<HashMap<String, (Option<protocol::ws::AccountFacts>, std::time::Instant)>>,
    /// Each account's `signed_in` and `not_separate` as its agent last said ([`with_signed_in`]), read behind every
    /// accounts call; an account not read yet has none, so its row says nothing of its sign-in.
    signed: std::sync::Mutex<HashMap<String, (Option<bool>, bool)>>,
    /// When the sign-ins were last read (none when a call may have changed one since), and how many times a call has
    /// so asked: a read begun before such a call is kept but not taken for fresh.
    signed_at: std::sync::Mutex<(Option<std::time::Instant>, u64)>,
    /// A refresh is running, and whether a call asked for another after it.
    pub(crate) refresh_lock: tokio::sync::Mutex<()>,
    reading: std::sync::Mutex<std::collections::HashSet<String>>,
    /// Keys forgotten while being read: that read found the old sign-in's facts, so it is not kept.
    dropped: std::sync::Mutex<std::collections::HashSet<String>>,
}

/// The key of `agent`'s Default among [`Facts`].
pub(crate) fn default_key(agent: &AgentKind) -> String {
    format!("default:{}", agent.as_str())
}

/// How long what an account says of itself is shown without reading it again.
pub(crate) const FACTS_FRESH: std::time::Duration = std::time::Duration::from_secs(60);

/// How long one read of an account may take: an app-server started, two questions, ended.
const FACTS_WAIT: std::time::Duration = std::time::Duration::from_secs(20);

impl Facts {
    /// The keys among `keys` held for less than [`FACTS_FRESH`] are left; each other one not being read now is
    /// claimed for a read and returned.
    pub(crate) fn claim_stale(&self, keys: &[String]) -> Vec<String> {
        let known = self.known.lock().unwrap();
        let mut reading = self.reading.lock().unwrap();
        keys.iter()
            .filter(|key| {
                known
                    .get(*key)
                    .is_none_or(|(_, at)| at.elapsed() >= FACTS_FRESH)
            })
            .filter(|key| reading.insert((*key).clone()))
            .cloned()
            .collect()
    }

    /// The read of `key` is over: what it found, if anything, is kept.
    pub(crate) fn get(&self, key: &str) -> Option<protocol::ws::AccountFacts> {
        self.known.lock().unwrap().get(key)?.0.clone()
    }

    pub(crate) fn read(&self, key: &str, facts: Option<protocol::ws::AccountFacts>) {
        if !self.dropped.lock().unwrap().remove(key) {
            self.known
                .lock()
                .unwrap()
                .insert(key.to_string(), (facts, std::time::Instant::now()));
        }
        self.reading.lock().unwrap().remove(key);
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
            .and_then(|(facts, _)| facts.as_ref())
            .map(|facts| facts.windows.clone())
            .unwrap_or_default()
    }

    /// What is held for `key` is as old as [`FACTS_FRESH`], so the next refresh reads it again.
    pub(crate) fn age(&self, key: &str) {
        if let Some((_, at)) = self.known.lock().unwrap().get_mut(key) {
            *at = at.checked_sub(FACTS_FRESH).unwrap();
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
        let Some((Some(facts), _)) = known.get_mut(key) else {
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

    /// Whether the agent whose Default is `key` (Antigravity's: it keeps one sign-in and no accounts of ours) is
    /// signed in, as it just said: the listing's [`protocol::ws::AgentSignIn`] for it.
    pub(crate) fn keep_agent_signed(&self, key: &str, signed_in: Option<bool>) {
        self.signed
            .lock()
            .unwrap()
            .insert(key.to_string(), (signed_in, false));
    }

    /// What is held for `key`, its facts and its sign-in, goes (its sign-in changed, or it was removed).
    pub(crate) fn forget(&self, key: &str) {
        self.known.lock().unwrap().remove(key);
        self.signed.lock().unwrap().remove(key);
        if self.reading.lock().unwrap().contains(key) {
            self.dropped.lock().unwrap().insert(key.to_string());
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
                signed.insert(
                    account.id.clone(),
                    (account.signed_in, account.not_separate),
                );
            }
            // An account whose sign-in runs in Terminal and is still signed out is read again on the next call: the
            // person comes back from Terminal to the app, and that call is the one that should find it signed in.
            let waiting = accounts.iter().any(|account| {
                account.signed_in == Some(false)
                    && account_spec(account.agent.as_str())
                        .is_some_and(|spec| spec.account_login_in_terminal)
            });
            signed_at.0 = (!waiting).then(std::time::Instant::now);
        }
    }

    /// `reply`, an accounts listing, with what is held: each account's sign-in as last read, each account's facts,
    /// each agent's Default's, and an account marked `same_as_another` when another account of its agent, or its
    /// Default, has its email.
    pub(crate) fn told(
        &self,
        mut reply: protocol::ws::ServerMessage,
    ) -> protocol::ws::ServerMessage {
        let protocol::ws::ServerMessage::Accounts {
            accounts,
            defaults,
            agent_sign_ins,
            ..
        } = &mut reply
        else {
            return reply;
        };
        let signed = self.signed.lock().unwrap();
        let known = self.known.lock().unwrap();
        for account in accounts.iter_mut() {
            if let Some(&(signed_in, not_separate)) = signed.get(&account.id) {
                (account.signed_in, account.not_separate) = (signed_in, not_separate);
            }
            account.facts = known.get(&account.id).and_then(|(facts, _)| facts.clone());
        }
        for agent in [AgentKind::Codex, AgentKind::Claude, AgentKind::ANTIGRAVITY] {
            let default = known
                .get(&default_key(&agent))
                .and_then(|(facts, _)| facts.clone());
            if let Some(facts) = default {
                defaults.push(protocol::ws::DefaultAccount { agent, facts });
            }
        }
        let mut people = HashMap::new();
        if let Some(id) = defaults
            .iter()
            .find(|d| d.agent == AgentKind::Claude)
            .and_then(|d| d.facts.provider_id.as_ref())
        {
            people.insert(id.clone(), "Default".to_owned());
        }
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
        // Antigravity's one sign-in, as last read, beside the one a sign-in going marked.
        let key = default_key(&AgentKind::ANTIGRAVITY);
        if let Some(&(signed_in, _)) = signed.get(&key) {
            sign_in_of(agent_sign_ins, AgentKind::ANTIGRAVITY).signed_in = signed_in;
        }
        reply
    }
}

/// Antigravity's own sign-in as agy has just said it (`Some((signed_in, plan))`: its `authenticate`'s answer, with its
/// tier, or its `logout`'s), kept so the listing carries it at once; `None`, not known (a sign-in that ended without
/// agy's answer), read again by the refresh.
pub(crate) fn keep_antigravity(facts: &Facts, said: Option<(bool, Option<String>)>) {
    let key = default_key(&AgentKind::ANTIGRAVITY);
    let Some((signed_in, plan)) = said else {
        facts.forget(&key);
        return;
    };
    facts.keep_agent_signed(&key, Some(signed_in));
    facts.read(
        &key,
        signed_in.then(|| protocol::ws::AccountFacts {
            provider_id: None,
            email: None,
            plan,
            windows: Vec::new(),
            limits_available: None,
            read_at: protocol::time::now_rfc3339(),
        }),
    );
}

/// `agent`'s entry among `sign_ins`, added when it has none.
fn sign_in_of(
    sign_ins: &mut Vec<protocol::ws::AgentSignIn>,
    agent: AgentKind,
) -> &mut protocol::ws::AgentSignIn {
    let at = match sign_ins.iter().position(|entry| entry.agent == agent) {
        Some(at) => at,
        None => {
            sign_ins.push(protocol::ws::AgentSignIn {
                agent,
                signed_in: None,
                signing_in: false,
            });
            sign_ins.len() - 1
        }
    };
    &mut sign_ins[at]
}

/// What Claude Code at `claude` says of the account whose folder `account` gives (its Default, the person's own,
/// for none): its email, and its plan when it names one, from `auth status` with the folder as its config directory
/// (an account's sign-in keeps its identity there). None when it is not signed in, or did not answer within
/// [`FACTS_WAIT`]. Its usage is not read here.
pub(crate) async fn read_claude_facts(
    environment: &HashMap<OsString, OsString>,
    account: Option<&AccountEnv>,
    claude: &Path,
) -> Option<protocol::ws::AccountFacts> {
    claude_login(environment, account, claude).await.flatten()
}

/// An authenticated reading, an explicit sign-out, or no trustworthy answer.
async fn claude_login(
    environment: &HashMap<OsString, OsString>,
    account: Option<&AccountEnv>,
    claude: &Path,
) -> Option<Option<protocol::ws::AccountFacts>> {
    let probe = profile::Probe::new().ok()?;
    let mut command = probe.command(
        environment,
        account,
        &[
            claude.as_os_str(),
            std::ffi::OsStr::new("auth"),
            std::ffi::OsStr::new("status"),
        ],
    );
    command
        .current_dir(protocol::home_dir())
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null());
    let output = crate::start_session::agent_output(command, FACTS_WAIT).await?;
    let status = crate::start_session::auth_status_object(&output.stdout)?;
    if output.status.code() == Some(1) && status["loggedIn"] == false {
        return Some(None);
    }
    if !output.status.success() || status["loggedIn"] != true {
        return None;
    }
    let (provider_id, email) = probe.person(&status).unzip();
    Some(Some(protocol::ws::AccountFacts {
        provider_id,
        limits_available: None,
        email,
        plan: status["subscriptionType"].as_str().map(str::to_string),
        windows: Vec::new(),
        read_at: protocol::time::now_rfc3339(),
    }))
}

/// What Claude Code at `claude` says of its plan's limits for the account whose folder `account` gives (its Default for
/// none), asked through the agent host's short `--usage` launch (cc-agent-host/src/usage.rs) with the account's variables:
/// whether plan limits apply, its plan, and each plan-wide window it names (five hours, seven days). None when the
/// host did not answer within [`FACTS_WAIT`].
pub(crate) async fn read_claude_usage(
    environment: &HashMap<OsString, OsString>,
    account: Option<&AccountEnv>,
    claude: &Path,
    host: &Path,
) -> Option<(bool, Option<String>, Vec<protocol::ws::UsageWindow>)> {
    let args = [
        host.as_os_str(),
        std::ffi::OsStr::new("--usage"),
        claude.as_os_str(),
    ];
    let probe = if account.is_none() {
        Some(profile::Probe::new().ok()?)
    } else {
        None
    };
    let mut command = match &probe {
        Some(probe) => probe.command(environment, None, &args),
        None => crate::start_session::account_command(environment, account, &args).await,
    };
    command
        .current_dir(protocol::home_dir())
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null());
    let output = crate::start_session::agent_output(command, FACTS_WAIT).await?;
    // The host's one line, after whatever the user's shell printed as it started.
    let text = String::from_utf8_lossy(&output.stdout);
    let said: serde_json::Value = serde_json::from_str(text.lines().last()?).ok()?;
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

/// What the codex at `codex` says of the account whose home `account` gives (its Default for none): its email and
/// plan (`account/read`) and its usage windows (`account/rateLimits/read`), asked of an app-server started in that
/// home and ended once it has answered. None when it could not be asked or did not answer within [`FACTS_WAIT`].
pub(crate) async fn read_facts(
    environment: &HashMap<OsString, OsString>,
    account: Option<&AccountEnv>,
    codex: &Path,
    usage: Option<&crate::store::Store>,
) -> Option<protocol::ws::AccountFacts> {
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt};
    let asking = concat!(
        r#"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"codeconnect-ccd","title":"CodeConnect daemon","version":"0"}}}"#,
        "\n",
        r#"{"method":"initialized"}"#,
        "\n",
        r#"{"id":2,"method":"account/read","params":{}}"#,
        "\n",
        r#"{"id":3,"method":"account/rateLimits/read","params":{}}"#,
        "\n",
    );
    let mut args = vec![codex.as_os_str(), std::ffi::OsStr::new("app-server")];
    args.extend(codex_store(account));
    let mut command = crate::start_session::account_command(environment, account, &args).await;
    command
        .current_dir(protocol::home_dir())
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null());
    let mut child = crate::spawn::spawn(&mut command).ok()?;
    let asked = async {
        let mut stdin = child.stdin.take()?;
        stdin.write_all(asking.as_bytes()).await.ok()?;
        let mut lines = tokio::io::BufReader::new(child.stdout.take()?).lines();
        let (mut said_account, mut said_limits) = (None, None);
        while said_account.is_none() || (usage.is_some() && said_limits.is_none()) {
            let line = lines.next_line().await.ok()??;
            // What the user's shell prints as it starts is not the agent's.
            let Ok(value) = serde_json::from_str::<serde_json::Value>(&line) else {
                continue;
            };
            // An answer is its result; a refusal or a null is no facts.
            if !value["result"].is_object() {
                if value["id"] == 2 || (usage.is_some() && value["id"] == 3) {
                    return None;
                }
                continue;
            }
            match value["id"].as_u64() {
                Some(2) => said_account = Some(value["result"].clone()),
                Some(3) => said_limits = Some(value["result"].clone()),
                _ => {}
            }
        }
        drop(stdin);
        let account_read = said_account?;
        let limits = said_limits.unwrap_or_default();
        let windows = codex_windows(&limits["rateLimits"]);
        if let Some(store) = usage {
            if let Err(err) =
                store.codex_limit_read(account.map(AccountEnv::id), &limits["rateLimits"], &windows)
            {
                crate::log_error!("could not record Codex account exhaustion: {err:#}");
            }
        }
        Some(protocol::ws::AccountFacts {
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
    let facts = tokio::time::timeout(FACTS_WAIT, asked).await.ok().flatten();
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
    legacy: std::sync::Mutex<Option<Account>>,
    /// The one going: its number, its account, and how to end it.
    going: std::sync::Mutex<Option<(u64, String, Ending)>>,
    count: std::sync::atomic::AtomicU64,
}

/// How long a sign-in may wait for the person in the browser before its login is ended.
pub(crate) const SIGN_IN_WAIT: std::time::Duration = std::time::Duration::from_secs(600);

/// `reply`, an accounts listing, with each account's `signed_in` as its agent says with its home: Codex's
/// `login status`, and `not_separate` when that sign-in is not in the home; Claude Code's `auth status`, its config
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
            if row.agent == AgentKind::ANTIGRAVITY.as_str() {
                if let (Some(agy), Ok(Some(home))) =
                    (agents.agy, AccountEnv::for_account(root, row))
                {
                    let known = crate::start_session::KnownAgents::default();
                    account.signed_in =
                        crate::start_session::agy_offer(&known, environment, agy, Some(&home))
                            .await
                            .and_then(|offer| offer.signed_in);
                }
                return;
            }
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
            account.not_separate = signed_in && !home.folder().join("auth.json").exists();
            account.signed_in = Some(signed_in && !account.not_separate);
        }
    });
    futures_util::future::join_all(asked).await;
    reply
}

/// What a registry provider's account says of its sign-in, as its spec reads it (`account_status`): a file in its home
/// that holds more than an empty `{}`, or its own command's answer, run in its home with its program at `program`;
/// None when it is not read, or its command did not answer within [`FACTS_WAIT`].
async fn provider_signed_in(
    environment: &HashMap<OsString, OsString>,
    home: &AccountEnv,
    program: Option<&Path>,
    spec: &protocol::acp::spec::AcpSpec,
) -> Option<bool> {
    use protocol::acp::spec::AccountStatus;
    match spec.account_status {
        AccountStatus::Unread => None,
        AccountStatus::File(name) => {
            Some(match std::fs::read_to_string(home.folder().join(name)) {
                Ok(kept) => !kept.trim().is_empty() && kept.trim() != "{}",
                Err(err) if err.kind() == std::io::ErrorKind::NotFound => false,
                Err(_) => return None,
            })
        }
        AccountStatus::Command(args, reads) => {
            let program = program?;
            let argv: Vec<&std::ffi::OsStr> = std::iter::once(program.as_os_str())
                .chain(args.iter().map(std::ffi::OsStr::new))
                .collect();
            let mut command =
                crate::start_session::account_command(environment, Some(home), &argv).await;
            command
                .current_dir(protocol::home_dir())
                .stdin(std::process::Stdio::null())
                .stdout(std::process::Stdio::piped())
                .stderr(std::process::Stdio::null());
            let output = crate::start_session::agent_output(command, FACTS_WAIT).await?;
            Some(reads(&String::from_utf8_lossy(&output.stdout)))
        }
    }
}

/// `word` as one word of a POSIX shell line, in single quotes.
fn sh_word(word: &std::ffi::OsStr) -> String {
    format!("'{}'", word.to_string_lossy().replace('\'', "'\\''"))
}

/// Has the person's own Terminal run `program`'s sign-in for the account whose home `home` gives: writes
/// `sign-in.command` in the home (0700) that removes itself first, goes to the home, and execs the sign-in with the
/// account's environment exactly as a launch gives it ([`AccountEnv::argv`]); Terminal runs it after the person's
/// login shell's own files.
fn open_in_terminal(home: &AccountEnv, agent: &str, program: &Path) -> std::io::Result<()> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    let words: Vec<OsString> = home
        .argv()
        .into_iter()
        .chain(
            login_args(agent, program, "login")
                .into_iter()
                .map(OsString::from),
        )
        .collect();
    let line: Vec<String> = words.iter().map(|word| sh_word(word)).collect();
    let script = home.folder().join("sign-in.command");
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o700)
        .open(&script)?;
    // Hold the lock for the lifetime of the interactive process. Revoking its marker ends the
    // login even when the daemon that opened Terminal has since restarted.
    std::fs::File::create(home.folder().join(".sign-in-lock"))?;
    std::fs::File::create(home.folder().join(".sign-in-allowed"))?;
    let lock = if cfg!(target_os = "macos") {
        "/usr/bin/lockf -k"
    } else {
        "flock"
    };
    let supervise = r#"
[ -f .sign-in-allowed ] || exit 1
exec 3<&0
"$@" <&3 &
login=$!
(while [ -f .sign-in-allowed ]; do sleep 1; done
 kill "$login" 2>/dev/null) &
watch=$!
wait "$login"
result=$?
rm -f .sign-in-allowed
kill "$watch" 2>/dev/null
exit "$result"
"#;
    writeln!(
        file,
        "#!/bin/sh\nrm -f \"$0\"\ncd {} || exit 1\nexec {lock} .sign-in-lock /bin/sh -c {} sign-in {}",
        sh_word(home.folder().as_os_str()),
        sh_word(std::ffi::OsStr::new(supervise)),
        line.join(" ")
    )?;
    drop(file);
    // A test never opens a window on the screen it runs on: it runs the script itself.
    let opener = if cfg!(test) {
        "/usr/bin/true"
    } else {
        "/usr/bin/open"
    };
    let opened = crate::spawn::output_std(
        std::process::Command::new(opener)
            .args(["-a", "Terminal"])
            .arg(&script)
            .stdin(std::process::Stdio::null())
            .stderr(std::process::Stdio::null()),
    )?
    .status;
    if opened.success() {
        Ok(())
    } else {
        let _ = std::fs::remove_file(&script);
        Err(std::io::Error::other(format!(
            "Terminal did not open it ({opened})"
        )))
    }
}

/// Signs `account_id` in with its agent's own login on this computer, `codex` being Codex's path here. Answers at
/// once: the listing, that account `signing_in`. The login runs on in a group of its own; when it ends (finished in
/// the browser, after `wait`, or replaced by a newer sign-in), its group is ended and `on_end` called, which pushes
/// the list. The handle is the login's, for a test to wait on.
#[allow(clippy::too_many_arguments)]
async fn login_in_slot(
    store: &crate::store::Store,
    sign_ins: &Arc<SignIns>,
    on_end: impl FnOnce(bool) + Send + 'static,
    environment: &HashMap<OsString, OsString>,
    agents: Agents<'_>,
    request_id: String,
    account: &Account,
    wait: std::time::Duration,
) -> (
    protocol::ws::ServerMessage,
    Option<tokio::task::JoinHandle<()>>,
) {
    // An Antigravity account signs in as Antigravity's own sign-in does, in its own folder.
    if account.agent == AgentKind::ANTIGRAVITY.as_str() {
        let home = match AccountEnv::for_account(&protocol::root_dir(), account) {
            Ok(home) => home,
            Err(err) => {
                return (
                    unavailable(request_id, "set up the account's folder", err.into()),
                    None,
                )
            }
        };
        return sign_in_agent(
            store,
            sign_ins,
            move |said| on_end(matches!(said, Some((true, _)))),
            environment,
            AgentKind::ANTIGRAVITY,
            agents.agy,
            request_id,
            wait,
            home.as_ref(),
        )
        .await;
    }
    let Some(program) = agents.path(&account.agent) else {
        let missing = format!(
            "{} isn't installed on this computer.",
            product(&account.agent)
        );
        return (refused(request_id, missing), None);
    };
    let home = match AccountEnv::for_account(&protocol::root_dir(), account) {
        Ok(Some(home)) => home,
        Ok(None) => {
            return (
                refused(
                    request_id,
                    "This account's agent can't be signed in from here.".into(),
                ),
                None,
            )
        }
        Err(err) => {
            return (
                unavailable(request_id, "set up the account's folder", err.into()),
                None,
            )
        }
    };
    // A sign-in that asks the person things runs in their own Terminal; its row says it is signed in once its status,
    // read when the accounts are next asked for, says so.
    if account_spec(&account.agent).is_some_and(|spec| spec.account_login_in_terminal) {
        home.link_shared(environment);
        return match open_in_terminal(&home, &account.agent, program) {
            Ok(()) => (listing(store, Some(request_id)), None),
            Err(err) => (
                unavailable(request_id, "open the sign-in in Terminal", err.into()),
                None,
            ),
        };
    }
    // In a group of its own, so ending it ends what it started ([`crate::start_session::agent_command`]).
    let mut login = crate::start_session::account_command(
        environment,
        Some(&home),
        &login_args(&account.agent, program, "login"),
    )
    .await;
    login
        .current_dir(protocol::home_dir())
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null());
    let (end, ended) = tokio::sync::oneshot::channel::<tokio::sync::oneshot::Sender<()>>();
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
    // The answer is read before the login starts, so it says this account is signing in, and the push at the
    // login's end is the newer.
    let reply = sign_ins.marked(listing(store, Some(request_id.clone())));
    let mut child = match crate::spawn::spawn(&mut login) {
        Ok(child) => child,
        Err(err) => {
            sign_ins.forget(mine);
            return (
                unavailable(request_id, "start the sign-in", err.into()),
                None,
            );
        }
    };
    if let Err(err) = store.record_login_process(&account.slot_id, child.id()) {
        crate::start_session::end_agent(&mut child).await;
        sign_ins.forget(mine);
        return (unavailable(request_id, "keep the sign-in", err), None);
    }
    let running = {
        let sign_ins = Arc::clone(sign_ins);
        tokio::spawn(async move {
            let mut told = None;
            let success = tokio::select! {
                status = child.wait() => status.is_ok_and(|s| s.success()),
                ending = ended => { told = ending.ok(); false },
                _ = tokio::time::sleep(wait) => false,
            };
            // Its group ended as a run host's is ([`crate::start_session::end_agent`]).
            crate::start_session::end_agent(&mut child).await;
            sign_ins.forget(mine);
            if let Some(told) = told {
                let _ = told.send(());
            }
            on_end(success);
        })
    };
    (reply, Some(running))
}

/// Signs Antigravity in with agy's own sign-in, agy at `agy` (`agent`, any other refused): `authenticate` with Google's
/// personal sign-in, for which agy opens the browser on this computer and listens for Google's answer itself. Answers
/// at once: the listing, Antigravity `signing_in`; on one of CodeConnect's accounts (`account`), in that account's
/// folder (agy's `--gemini-dir`), that account signing in. It takes the computer's one sign-in slot, under Antigravity's
/// Default's key or the account's, as an account's sign-in does ([`sign_in`]); it ends when agy answers (whether it signed in or not),
/// after `wait`, or when a newer sign-in replaces it, and then agy is ended and `on_end` called with what agy said: its
/// sign-in and its tier when it answered `authenticate` (signed in on a result, not on an error), `None` otherwise.
#[allow(clippy::too_many_arguments)]
pub(crate) async fn sign_in_agent(
    store: &crate::store::Store,
    sign_ins: &Arc<SignIns>,
    on_end: impl FnOnce(Option<(bool, Option<String>)>) + Send + 'static,
    environment: &HashMap<OsString, OsString>,
    agent: AgentKind,
    agy: Option<&Path>,
    request_id: String,
    wait: std::time::Duration,
    account: Option<&AccountEnv>,
) -> (
    protocol::ws::ServerMessage,
    Option<tokio::task::JoinHandle<()>>,
) {
    if agent != AgentKind::ANTIGRAVITY {
        return (refused(request_id, NO_SIGN_IN_OF_ITS_OWN.into()), None);
    }
    let Some(agy) = agy else {
        return (refused(request_id, AGY_MISSING.into()), None);
    };
    let Some(mut signing) =
        crate::start_session::Agy::start(environment, agy, account.map(AccountEnv::folder))
    else {
        return (
            unavailable(
                request_id,
                "start the sign-in",
                anyhow::anyhow!("agy did not start"),
            ),
            None,
        );
    };
    if let Some(home) = account {
        if let Err(err) = store.record_login_process(home.row_and_slot().1, signing.pid()) {
            signing.end().await;
            return (unavailable(request_id, "keep the sign-in", err), None);
        }
    }
    let (end, ended) = tokio::sync::oneshot::channel::<tokio::sync::oneshot::Sender<()>>();
    let mine = sign_ins
        .count
        .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    if let Some((_, _, earlier)) = sign_ins.going.lock().unwrap().replace((
        mine,
        account.map_or_else(|| default_key(&agent), |account| account.id().to_string()),
        end,
    )) {
        let _ = earlier.send(tokio::sync::oneshot::channel().0);
    }
    let reply = sign_ins.marked(listing(store, Some(request_id)));
    let running = {
        let sign_ins = Arc::clone(sign_ins);
        tokio::spawn(async move {
            let mut told = None;
            let mut said = None;
            {
                let signed = async {
                    signing
                        .call(
                            "initialize",
                            serde_json::json!({"protocolVersion": 1, "clientCapabilities": {}}),
                        )
                        .await?;
                    signing
                        .call(
                            "authenticate",
                            serde_json::json!({"methodId": "oauth-personal"}),
                        )
                        .await
                };
                tokio::select! {
                    answer = signed => said = answer.map(|answer| {
                        let tier = answer["result"]["_meta"]["antigravity"]["tier"]["name"].as_str();
                        (answer.get("result").is_some(), tier.map(str::to_string))
                    }),
                    ending = ended => told = ending.ok(),
                    _ = tokio::time::sleep(wait) => {}
                }
            }
            signing.end().await;
            sign_ins.forget(mine);
            if let Some(told) = told {
                let _ = told.send(());
            }
            on_end(said);
        })
    };
    (reply, Some(running))
}

/// Signs Antigravity out of this computer, agy at `agy` (`agent`, any other refused): agy's own `logout`. The listing,
/// Antigravity signed out in `facts` once agy has answered; or refused `accounts_unavailable` with agy's words when it
/// could not, or when it did not answer within [`LOGOUT_WAIT`].
pub(crate) async fn sign_out_agent(
    store: &crate::store::Store,
    facts: &Facts,
    environment: &HashMap<OsString, OsString>,
    agent: AgentKind,
    agy: Option<&Path>,
    request_id: String,
) -> protocol::ws::ServerMessage {
    if agent != AgentKind::ANTIGRAVITY {
        return refused(request_id, NO_SIGN_IN_OF_ITS_OWN.into());
    }
    let Some(agy) = agy else {
        return refused(request_id, AGY_MISSING.into());
    };
    let Some(mut signing) = crate::start_session::Agy::start(environment, agy, None) else {
        return unavailable(
            request_id,
            "sign Antigravity out",
            anyhow::anyhow!("agy did not start"),
        );
    };
    let said = tokio::time::timeout(LOGOUT_WAIT, async {
        signing
            .call(
                "initialize",
                serde_json::json!({"protocolVersion": 1, "clientCapabilities": {}}),
            )
            .await?;
        signing.call("logout", serde_json::json!({})).await
    })
    .await;
    signing.end().await;
    match said {
        Ok(Some(reply)) if reply.get("error").is_none() => {
            keep_antigravity(facts, Some((false, None)));
            listing(store, Some(request_id))
        }
        Ok(Some(reply)) => refused_as(
            request_id,
            "accounts_unavailable",
            format!(
                "Antigravity couldn't sign out: {}",
                reply["error"]["message"].as_str().unwrap_or("agy refused")
            ),
        ),
        _ => refused_as(
            request_id,
            "accounts_unavailable",
            "Antigravity didn't answer, so it may still be signed in.".into(),
        ),
    }
}

/// Why a sign-in or sign-out of an agent's own is refused for an agent that keeps accounts of CodeConnect's instead.
const NO_SIGN_IN_OF_ITS_OWN: &str =
    "This agent signs in through its accounts on this computer, not on its own.";

/// Why Antigravity's sign-in or sign-out is refused when no agy is found.
const AGY_MISSING: &str = "Antigravity isn't installed on this computer.";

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
        if let (
            protocol::ws::ServerMessage::Accounts {
                accounts,
                agent_sign_ins,
                ..
            },
            Some(going),
        ) = (&mut reply, going)
        {
            for account in accounts.iter_mut().filter(|account| account.id == going) {
                account.signing_in = true;
            }
            if going == default_key(&AgentKind::ANTIGRAVITY) {
                sign_in_of(agent_sign_ins, AgentKind::ANTIGRAVITY).signing_in = true;
            }
        }
        reply
    }

    /// Ends the sign-in going for `account_id`, if one is, and waits until its login's group is gone.
    async fn end_for(&self, account_id: &str) {
        let going = {
            let mut going = self.going.lock().unwrap();
            match going.as_ref() {
                Some((_, account, _)) if account == account_id => going.take(),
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
            let chosen = store
                .active_account(&account.agent)
                .ok()
                .flatten()
                .is_some_and(|active| active.id == account.id);
            // Once another account is chosen, its open sessions move with their next message ([`crate::switch`]).
            let words = if chosen {
                "Sessions are running on this account. Choose another account first.".to_string()
            } else {
                format!(
                    "Open sessions started on {} move with their next message; end them or send to them first.",
                    account.label
                )
            };
            return refused_as(request_id, "accounts_in_use", words);
        }
        Err(err) => return unavailable(request_id, "read the account's sessions", err),
    }
    // A sign-in held for it is ended first, so no credential lands in its home after it is gone.
    sign_ins.end_for(&account.id).await;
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
    if agent == "antigravity" {
        let agy = agents.agy.context(AGY_MISSING)?;
        let mut signing = crate::start_session::Agy::start(environment, agy, Some(home.folder()))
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
    if let Some(spec) = account_spec(agent).filter(|s| s.account_logout.is_empty()) {
        for name in spec.account_credentials {
            if let Err(err) =
                remove_credential(&protocol::root_dir(), agent, home.row_and_slot().1, name)
            {
                if err.kind() != std::io::ErrorKind::NotFound {
                    return Err(err)
                        .context("CodeConnect couldn't clear the account's files. Try again.");
                }
            }
        }
        ensure!(
            spec.account_credentials
                .iter()
                .all(|name| missing_file(&home.folder().join(name))),
            "CodeConnect couldn't clear the account's files. Try again."
        );
        return Ok(());
    }
    if agent == "codex" && missing_file(&home.folder().join("auth.json")) {
        return Ok(());
    }
    let program = agents
        .path(agent)
        .ok_or_else(|| anyhow!("{} isn't installed on this computer.", product(agent)))?;
    let mut logout = crate::start_session::account_command(
        environment,
        Some(home),
        &login_args(agent, program, "logout"),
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
    use std::collections::HashMap;
    use std::ffi::OsString;
    use std::path::Path;
    use std::sync::Arc;

    #[test]
    fn spread_settings_round_trip_including_default_and_survive_reopen() {
        let store = crate::store::Store::open_temp("ccd-spread");
        let db = store.temp_db();
        let work = store.add_account("claude", "Work").unwrap();
        for change in [
            serde_json::json!({"spread":true}),
            serde_json::json!({"enabled":false}),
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
        assert_eq!(prefs["rows"][1]["enabled"], false);
        assert!(prefs["rows"][1]["account_id"].is_null());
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
        super::login_in_slot(
            store,
            sign_ins,
            move |_| ended(),
            environment,
            agents,
            request,
            &row,
            wait,
        )
        .await
    }

    /// A stand-in codex in `dir`: `login` writes `auth.json` into its `CODEX_HOME`, or, while `dir/hang` exists, waits
    /// as the npm launcher does: its native login a child (pid in `dir/kid`), passed SIGTERM and nothing else (its own
    /// pid in `dir/pid`); `login status` succeeds once that home has one, after 3 s while `dir/slowstatus` exists.
    /// Each run's first two words go into `dir/runs`. Its app-server names an account's email only once that home
    /// is signed in (the Default's always).
    pub(crate) fn stand_in_codex(dir: &Path) -> std::path::PathBuf {
        let path = dir.join("codex");
        std::fs::write(
            &path,
            "#!/bin/sh\nhere=$(dirname \"$0\")\necho \"$1 $2\" >> \"$here/runs\"\nif [ \"$1\" = login ] && [ \"$2\" = status ]; then [ -e \"$here/slowstatus\" ] && sleep 3; [ -f \"$CODEX_HOME/auth.json\" ] || [ -f \"$here/keyring-login\" ]; exit $?; fi\n\
             if [ \"$1\" = login ] && [ -e \"$here/keyring\" ]; then echo '{}' > \"$here/keyring-login\"; exit 0; fi\n\
             if [ \"$1\" = login ]; then if [ -e \"$here/hang\" ]; then sleep 30 & kid=$!; echo $kid > \"$here/kid\"; echo $$ > \"$here/pid\"; trap 'kill -TERM $kid; exit 0' TERM; wait; fi; echo '{}' > \"$CODEX_HOME/auth.json\"; fi\n\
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
             if [ \"$1\" = auth ] && [ \"$2\" = login ]; then if [ -n \"$CLAUDE_CONFIG_DIR\" ]; then printf '{\"oauthAccount\":{\"accountUuid\":\"%s\",\"emailAddress\":\"%s@example.test\"}}' \"$n\" \"$n\" > \"$CLAUDE_CONFIG_DIR/.claude.json\"; else echo \"$n@example.test\" > \"$here/shared-identity\"; echo \"$n\" >> \"$here/shared\"; fi; : > \"$here/item-$n\"; echo 'Login successful'; exit 0; fi\n\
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
    /// with when it was read; the Default's too, from the person's own home; two accounts signed in as one email are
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
        let mut keys = vec![
            a.id.clone(),
            super::default_key(&protocol::agent::AgentKind::Codex),
        ];
        assert_eq!(facts.claim_stale(&keys), keys, "nothing held: both read");
        assert_eq!(
            facts.claim_stale(&keys),
            Vec::<String>::new(),
            "one read at a time per account"
        );
        // Both read first, then kept one after the other: what is fresh is judged from when each was kept, and a
        // slow read between the two would age the first.
        let (of_a, of_default) = tokio::join!(
            super::read_facts(&environment, Some(&on_a), &codex, Some(&store)),
            super::read_facts(&environment, None, &codex, Some(&store))
        );
        facts.read(&a.id, of_a);
        facts.read(
            &super::default_key(&protocol::agent::AgentKind::Codex),
            of_default,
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
        assert_eq!(
            told["defaults"][0]["facts"]["email"], "default@example.test",
            "{told}"
        );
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
            let home = if key == a.id {
                Some(&on_a)
            } else {
                Some(&on_b)
            };
            facts.read(
                &key,
                super::read_facts(&environment, home, &codex, Some(&store)).await,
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
            super::read_facts(&environment, None, &codex, Some(&store)).await,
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
    /// written; its status reads signed in; its email is read from that folder; the Default's is the person's own; and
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
        // Its email, and the Default's, the person's own.
        let on_a = super::AccountEnv::for_account(&protocol::root_dir(), &a)
            .unwrap()
            .unwrap();
        let facts = super::read_claude_facts(&environment, Some(&on_a), &claude)
            .await
            .unwrap();
        // Only the email and the plan are kept: the organisation, its tier and the rest never leave the read.
        let mut kept = serde_json::to_value(&facts).unwrap();
        kept.as_object_mut().unwrap().remove("read_at");
        assert_eq!(
            kept,
            serde_json::json!({"provider_id": a.id, "email": format!("{}@example.test", a.id), "plan": "max"})
        );
        std::fs::write(root.join("item-default"), "").unwrap();
        let default = super::read_claude_facts(&environment, None, &claude).await;
        assert_eq!(
            default.and_then(|facts| facts.email).as_deref(),
            Some("default@example.test")
        );
        // A link inside the folder to a place outside it, which its removal must not follow.
        let outside = root.join("outside");
        std::fs::create_dir_all(&outside).unwrap();
        std::fs::write(outside.join("kept"), "the person's").unwrap();
        std::os::unix::fs::symlink(&outside, folder.join("link-out")).unwrap();
        // The Default has no row, so no id reaches a folder outside an added account's.
        let refused = serde_json::to_value(
            super::remove_with(
                &store,
                &super::SignIns::default(),
                &environment,
                agents,
                "r0".into(),
                super::default_key(&protocol::agent::AgentKind::Claude),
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
        assert_eq!(
            std::fs::read_link(folder.join("link-out")).unwrap(),
            outside
        );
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
        let read = super::read_claude_usage(
            &environment,
            Some(&on_a),
            Path::new("/stand-in/claude"),
            &host,
        )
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
    /// the home: the listing says `not_separate`, and not signed in.
    #[tokio::test]
    async fn a_sign_in_kept_outside_the_accounts_home_is_not_separate() {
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
            (
                reply["accounts"][0]["signed_in"].as_bool(),
                reply["accounts"][0]["not_separate"].as_bool()
            ),
            (Some(false), Some(true)),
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
    /// that account's row, not the Default's.
    #[test]
    fn the_listing_names_antigravitys_account_in_use() {
        let store = crate::store::Store::open_temp("ccd-agy-active");
        let _db = store.temp_db();
        let b = store.add_account("antigravity", "B").unwrap();
        assert!(store.activate_account("antigravity", Some(&b.id)).unwrap());
        let listed = serde_json::to_value(super::listing(&store, None)).unwrap();
        assert_eq!(
            listed["active"],
            serde_json::json!([{"agent": "antigravity", "account_id": b.id}]),
            "{listed}"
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

    /// **An added Antigravity account signs in in its own folder** (306 #5): its sign-in is agy's `authenticate` in the
    /// account's home (`--gemini-dir`), answered at once with the account signing in, and the person's own agy is not
    /// signed in by it.
    #[tokio::test]
    async fn an_antigravity_account_signs_in_in_its_own_folder() {
        let _env = crate::ProcessEnvRead::take();
        let root = std::env::temp_dir().join(format!(
            "ccs-agyacctin.{}",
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
        let store = crate::store::Store::open_temp("ccd-agyacctin");
        let _db = store.temp_db();
        let a = store.add_account("antigravity", "A").unwrap();
        let on_a = super::AccountEnv::for_account(&protocol::root_dir(), &a)
            .unwrap()
            .unwrap();
        let (ended, heard) = std::sync::mpsc::channel::<()>();
        let (answered, running) = sign_in(
            &store,
            &Arc::new(super::SignIns::default()),
            move || {
                let _ = ended.send(());
            },
            &environment,
            super::Agents {
                codex: None,
                claude: None,
                agy: Some(&agy),
                acp: &[],
            },
            "s1".into(),
            a.id.clone(),
            std::time::Duration::from_secs(10),
        )
        .await;
        assert_eq!(
            serde_json::to_value(&answered).unwrap()["accounts"][0]["signing_in"],
            true,
            "{answered:?}"
        );
        running.unwrap().await.unwrap();
        assert!(
            heard.try_recv().is_ok(),
            "the list is pushed when agy answers"
        );
        assert!(
            on_a.folder().join("signed").exists(),
            "A is signed in in its own folder"
        );
        assert!(
            !root.join("signed").exists(),
            "the person's own agy is not signed in by it"
        );
        let _ = std::fs::remove_dir_all(on_a.folder());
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

    /// **Antigravity signs in and out with agy's own sign-in, and its plan is agy's tier, as agy names it** (S2):
    /// signed out, a sign-in runs agy's `authenticate` with Google's personal sign-in, answered at once with the
    /// listing marking it signing in, and pushes the list when agy answers; agy then offers a start signed in, its
    /// plan the tier agy names ("Google AI Pro" here, never a name of ours), or none when agy names none. A
    /// sign-out runs agy's `logout`, after which it is signed out. A sign-in agy never finishes ends at its bound,
    /// signed out. Either is refused for an agent with accounts of its own, and with no agy found.
    #[tokio::test]
    async fn antigravity_signs_in_and_out_and_its_plan_is_agys_tier() {
        let _env = crate::ProcessEnvRead::take();
        let root = std::env::temp_dir().join(format!(
            "ccs-agysign.{}",
            &protocol::uid::new().unwrap()[20..]
        ));
        let home = root.join("home");
        std::fs::create_dir_all(&home).unwrap();
        let agy = stand_in_agy(&root);
        let environment: HashMap<OsString, OsString> = HashMap::from([
            (OsString::from("HOME"), home.clone().into_os_string()),
            (OsString::from("SHELL"), OsString::from("/bin/sh")),
            (OsString::from("PATH"), OsString::from("/usr/bin:/bin")),
        ]);
        let store = crate::store::Store::open_temp("ccd-agysign");
        let _db = store.temp_db();
        let sign_ins = Arc::new(super::SignIns::default());
        let known = crate::start_session::KnownAgents::default();
        let offered = || async {
            known.forget(&protocol::agent::AgentKind::ANTIGRAVITY, None);
            crate::start_session::agy_offer(&known, &environment, &agy, None)
                .await
                .expect("agy answered")
        };
        assert_eq!(offered().await.signed_in, Some(false));
        std::fs::write(root.join("tier"), "Google AI Pro").unwrap();

        // What the daemon keeps of agy's answers, as each list carries it: at once, never "not known" till a refresh.
        let facts = Arc::new(super::Facts::default());
        let carried = |reply: protocol::ws::ServerMessage| {
            let told = serde_json::to_value(facts.told(reply)).unwrap();
            (
                told["agent_sign_ins"].clone(),
                told["defaults"][0]["facts"]["plan"].clone(),
            )
        };
        let (changed, heard) = std::sync::mpsc::channel::<()>();
        let kept = Arc::clone(&facts);
        let (reply, running) = super::sign_in_agent(
            &store,
            &sign_ins,
            move |said| {
                super::keep_antigravity(&kept, said);
                let _ = changed.send(());
            },
            &environment,
            protocol::agent::AgentKind::ANTIGRAVITY,
            Some(&agy),
            "g1".into(),
            std::time::Duration::from_secs(10),
            None,
        )
        .await;
        assert_eq!(
            serde_json::to_value(&reply).unwrap()["agent_sign_ins"],
            serde_json::json!([{"agent": "antigravity", "signing_in": true}])
        );
        running.unwrap().await.unwrap();
        assert!(
            heard.try_recv().is_ok(),
            "the list is pushed when agy answers"
        );
        assert_eq!(
            carried(super::listing(&store, None)),
            (
                serde_json::json!([{"agent": "antigravity", "signed_in": true}]),
                serde_json::json!("Google AI Pro")
            ),
            "the list that ends the sign-in says signed in, with agy's tier"
        );
        let asks = std::fs::read_to_string(root.join("asks")).unwrap();
        assert!(
            asks.contains(r#""method":"authenticate","params":{"methodId":"oauth-personal"}"#),
            "{asks}"
        );
        std::fs::remove_file(root.join("tier")).unwrap();
        let signed = offered().await;
        assert_eq!(
            (signed.signed_in, signed.tier.as_deref()),
            (Some(true), None)
        );
        assert_eq!(
            crate::start_session::agy_default_facts(&signed).map(|facts| facts.plan),
            Some(None),
            "no tier named: signed in, no plan"
        );
        std::fs::write(root.join("tier"), "Google AI Pro").unwrap();
        let pro = offered().await;
        assert_eq!(
            crate::start_session::agy_default_facts(&pro).and_then(|facts| facts.plan),
            Some("Google AI Pro".to_string())
        );
        // As the listing carries it.
        let held = super::Facts::default();
        let key = super::default_key(&protocol::agent::AgentKind::ANTIGRAVITY);
        held.keep_agent_signed(&key, pro.signed_in);
        held.read(&key, crate::start_session::agy_default_facts(&pro));
        let told = serde_json::to_value(held.told(super::listing(&store, None))).unwrap();
        assert_eq!(
            (
                &told["defaults"][0]["agent"],
                &told["defaults"][0]["facts"]["plan"]
            ),
            (
                &serde_json::json!("antigravity"),
                &serde_json::json!("Google AI Pro")
            )
        );
        assert_eq!(
            told["agent_sign_ins"],
            serde_json::json!([{"agent": "antigravity", "signed_in": true}])
        );

        let out = super::sign_out_agent(
            &store,
            &facts,
            &environment,
            protocol::agent::AgentKind::ANTIGRAVITY,
            Some(&agy),
            "g2".into(),
        )
        .await;
        assert!(
            matches!(out, protocol::ws::ServerMessage::Accounts { .. }),
            "{out:?}"
        );
        assert_eq!(
            carried(out),
            (
                serde_json::json!([{"agent": "antigravity", "signed_in": false}]),
                serde_json::Value::Null
            ),
            "the sign-out's own answer says signed out"
        );
        assert_eq!(
            offered().await.signed_in,
            Some(false),
            "signed out by agy's logout"
        );

        std::fs::write(root.join("hang"), "").unwrap();
        let (_, late) = super::sign_in_agent(
            &store,
            &sign_ins,
            |_| {},
            &environment,
            protocol::agent::AgentKind::ANTIGRAVITY,
            Some(&agy),
            "g3".into(),
            std::time::Duration::from_millis(500),
            None,
        )
        .await;
        late.unwrap().await.unwrap();
        assert_eq!(
            offered().await.signed_in,
            Some(false),
            "a sign-in agy never finished ends at its bound, signed out"
        );

        let refusal = |reply: protocol::ws::ServerMessage| match reply {
            protocol::ws::ServerMessage::AccountsRefused { code, message, .. } => (code, message),
            other => panic!("not refused: {other:?}"),
        };
        let claude = super::sign_in_agent(
            &store,
            &sign_ins,
            |_| {},
            &environment,
            protocol::agent::AgentKind::Claude,
            Some(&agy),
            "g4".into(),
            std::time::Duration::from_secs(1),
            None,
        )
        .await
        .0;
        assert_eq!(refusal(claude).0, "bad_request");
        let missing = super::sign_out_agent(
            &store,
            &facts,
            &environment,
            protocol::agent::AgentKind::ANTIGRAVITY,
            None,
            "g5".into(),
        )
        .await;
        assert_eq!(
            refusal(missing),
            (
                "bad_request".to_string(),
                "Antigravity isn't installed on this computer.".to_string()
            )
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    /// Antigravity's sign-in as each listing carries it (S2), built as ccd builds one (its sign-in slot's mark, then
    /// what is held): signed in with agy's tier "Google AI Pro", signed in with no tier named, signed out, and signing
    /// in; and signed in with its plan's limits, read by agy's own /usage as ccd reads them (records shaped as agy 1.5.15
    /// prints them; of them, its Gemini week, partly used); and, beside that Default, an added account (minor 57), signed
    /// in in its own folder with its own plan and no windows, the one in use. Its read time is fixed, and the added
    /// account's id written as one fixed id, so the frames are the same at every build.
    fn antigravity_sign_in_frames() -> serde_json::Value {
        let store = crate::store::Store::open_temp("ccd-agy-frames");
        let _db = store.temp_db();
        let key = super::default_key(&protocol::agent::AgentKind::ANTIGRAVITY);
        let usage = crate::start_session::agy_usage_windows(
            "Gemini Models\tWeekly Limit Remaining\t80%\t2026-12-03T00:47:31Z\n\
             Gemini Models\tFive Hour Limit Remaining\t45%\t2026-11-26T05:47:31Z\n\
             Claude and GPT models\tWeekly Limit Remaining\t100%\t1970-01-01T00:00:00Z\n\
             Claude and GPT models\tFive Hour Limit Remaining\t100%\t1970-01-01T00:00:00Z\n",
        );
        let frame = |signed_in: Option<bool>, plan: Option<&str>, going: bool| {
            let facts = super::Facts::default();
            facts.keep_agent_signed(&key, signed_in);
            facts.read(
                &key,
                (signed_in == Some(true)).then(|| protocol::ws::AccountFacts {
                    provider_id: None,
                    email: None,
                    plan: plan.map(str::to_string),
                    windows: if plan == Some("Google AI Ultra") {
                        usage.clone()
                    } else {
                        Vec::new()
                    },
                    limits_available: None,
                    read_at: "2026-11-25T12:00:00.000Z".into(),
                }),
            );
            let sign_ins = super::SignIns::default();
            if going {
                *sign_ins.going.lock().unwrap() =
                    Some((0, key.clone(), tokio::sync::oneshot::channel().0));
            }
            serde_json::to_value(facts.told(sign_ins.marked(super::listing(&store, None)))).unwrap()
        };
        let with_accounts = {
            let store = crate::store::Store::open_temp("ccd-agy-accounts-frame");
            let _db = store.temp_db();
            let added = store.add_account("antigravity", "Antigravity 2").unwrap();
            assert!(store
                .activate_account("antigravity", Some(&added.id))
                .unwrap());
            let facts = super::Facts::default();
            let read = |plan: &str, windows| protocol::ws::AccountFacts {
                provider_id: None,
                email: None,
                plan: Some(plan.into()),
                windows,
                limits_available: None,
                read_at: "2026-11-25T12:00:00.000Z".into(),
            };
            facts.keep_agent_signed(&key, Some(true));
            facts.read(&key, Some(read("Google AI Ultra", usage.clone())));
            facts.keep_agent_signed(&added.id, Some(true));
            facts.read(&added.id, Some(read("Google AI Pro", Vec::new())));
            let told = serde_json::to_string(&facts.told(super::listing(&store, None)))
                .unwrap()
                .replace(&added.id, "01K1B3XQ8ZC0DE5FGH7AGYACC2");
            serde_json::from_str::<serde_json::Value>(&told).unwrap()
        };
        serde_json::json!({
            "with_accounts": with_accounts,
            "signed_in_pro": frame(Some(true), Some("Google AI Pro"), false),
            "signed_in_no_tier": frame(Some(true), None, false),
            "signed_out": frame(Some(false), None, false),
            "signing_in": frame(Some(false), None, true),
            "signed_in_usage": frame(Some(true), Some("Google AI Ultra"), false),
        })
    }

    /// **The Antigravity sign-in frames the apps are tested and rendered with are what this build emits**
    /// (`fixtures/accounts/antigravity-sign-in-wire.json`).
    #[test]
    fn the_antigravity_sign_in_wire_fixture_is_what_this_build_emits() {
        let recorded: serde_json::Value = serde_json::from_str(include_str!(
            "../../../fixtures/accounts/antigravity-sign-in-wire.json"
        ))
        .unwrap();
        assert_eq!(recorded, antigravity_sign_in_frames());
    }

    /// Rewrite `fixtures/accounts/antigravity-sign-in-wire.json` with what this build emits.
    #[test]
    #[ignore = "generator, not a gate"]
    fn regenerate_the_antigravity_sign_in_wire_fixture() {
        let wire = serde_json::to_string_pretty(&antigravity_sign_in_frames()).unwrap();
        std::fs::write(
            concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../../fixtures/accounts/antigravity-sign-in-wire.json"
            ),
            wire + "\n",
        )
        .unwrap();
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

    /// **Removing an account signs it out and keeps its home as links** (306 Slice D, D1, D2): the stand-in's logout runs
    /// with the account's home and takes its credential; the row and the agent's choice of it go (Default again); the
    /// home stays, its links still the person's, so a thread recorded through it still resolves. A logout that leaves
    /// the credential is refused and nothing is removed.
    #[tokio::test]
    async fn removing_an_account_signs_it_out_and_keeps_its_home_as_links() {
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
        assert!(store.activate_account("codex", Some(&a.id)).unwrap());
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
        let sessions = folder.join("sessions");
        assert!(
            sessions
                .symlink_metadata()
                .unwrap()
                .file_type()
                .is_symlink(),
            "D2: the home stays as links"
        );
        assert!(
            sessions.join("rollout-a.jsonl").exists(),
            "a thread recorded through it still resolves"
        );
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

    /// **A Codex account's home is the person's, but for its credential** (306 Slice A, gates A1–A3): after a launch's
    /// linking, the account sees the person's config; a file one account writes under `sessions/` is the other's too;
    /// the person's `auth.json` is never linked; an entry the person's home gains later is linked at the next launch,
    /// and a link already there is left as it is.
    #[test]
    fn a_codex_accounts_home_is_the_persons_but_for_its_credential() {
        let root =
            std::env::temp_dir().join(format!("ccs-home.{}", &protocol::uid::new().unwrap()[20..]));
        let own = root.join("own-codex");
        std::fs::create_dir_all(own.join("sessions")).unwrap();
        std::fs::write(own.join("config.toml"), "model = \"x\"\n").unwrap();
        std::fs::write(own.join("auth.json"), "{}").unwrap();
        std::fs::write(own.join("state_5.sqlite"), "").unwrap();
        let environment: HashMap<OsString, OsString> =
            HashMap::from([(OsString::from("CODEX_HOME"), own.clone().into_os_string())]);
        let account = |label: &str| {
            let account = crate::store::Account {
                slot_id: protocol::uid::new().unwrap(),
                provider_id: None,
                email: None,
                id: protocol::uid::new().unwrap(),
                agent: "codex".into(),
                label: label.into(),
            };
            super::AccountEnv::for_account(&root, &account)
                .unwrap()
                .unwrap()
        };
        let (a, b) = (account("A"), account("B"));
        let home = |env: &super::AccountEnv| {
            Path::new(
                env.argv()
                    .last()
                    .unwrap()
                    .to_str()
                    .unwrap()
                    .split_once('=')
                    .unwrap()
                    .1,
            )
            .to_path_buf()
        };
        a.link_shared(&environment);
        b.link_shared(&environment);
        assert_eq!(
            std::fs::read_to_string(home(&a).join("config.toml")).unwrap(),
            "model = \"x\"\n",
            "A1"
        );
        std::fs::write(home(&a).join("sessions").join("rollout-1.jsonl"), "{}").unwrap();
        assert!(
            home(&b).join("sessions").join("rollout-1.jsonl").exists(),
            "A2: A's thread is B's too"
        );
        assert!(home(&a)
            .join("state_5.sqlite")
            .symlink_metadata()
            .unwrap()
            .file_type()
            .is_symlink());
        assert!(
            home(&a).join("auth.json").symlink_metadata().is_err(),
            "the credential is the account's own"
        );
        std::fs::create_dir(own.join("skills")).unwrap();
        a.link_shared(&environment);
        for name in ["config.toml", "sessions", "state_5.sqlite", "skills"] {
            let meta = home(&a).join(name).symlink_metadata().unwrap();
            assert!(meta.file_type().is_symlink(), "A3: {name} is still a link");
            assert_eq!(
                std::fs::read_link(home(&a).join(name)).unwrap(),
                own.join(name)
            );
        }
        let _ = std::fs::remove_dir_all(&root);
    }

    /// **A Grok account's home is the person's but for its sign-in and service socket**: its start drops XAI_API_KEY
    /// and points GROK_HOME at its folder; `sessions/` and the config are the person's own `~/.grok`'s, linked;
    /// `auth.json` and `leader.sock` stay the account's; its sign-in and sign-out are Grok's own commands.
    #[test]
    fn a_grok_accounts_home_is_the_persons_but_for_its_sign_in() {
        let root =
            std::env::temp_dir().join(format!("ccs-grok.{}", &protocol::uid::new().unwrap()[20..]));
        let own = root.join("own-grok");
        std::fs::create_dir_all(own.join("sessions")).unwrap();
        std::fs::write(own.join("config.toml"), "model = \"x\"\n").unwrap();
        std::fs::write(own.join("auth.json"), "{\"token\":\"person\"}").unwrap();
        std::fs::write(own.join("leader.sock"), "").unwrap();
        let environment: HashMap<OsString, OsString> =
            HashMap::from([(OsString::from("GROK_HOME"), own.clone().into_os_string())]);
        let account = crate::store::Account {
            slot_id: protocol::uid::new().unwrap(),
            provider_id: None,
            email: None,
            id: protocol::uid::new().unwrap(),
            agent: "grok".into(),
            label: "Work".into(),
        };
        let env = super::AccountEnv::for_account(&root, &account)
            .unwrap()
            .unwrap();
        let argv: Vec<String> = env
            .argv()
            .iter()
            .map(|a| a.to_string_lossy().into_owned())
            .collect();
        let home = env.folder().to_path_buf();
        assert_eq!(
            argv,
            [
                "/usr/bin/env",
                "-u",
                "XAI_API_KEY",
                &format!("GROK_HOME={}", home.display())
            ],
            "G1: the account's home, and the key that would outrank its sign-in dropped"
        );
        env.link_shared(&environment);
        for name in ["config.toml", "sessions"] {
            assert_eq!(
                std::fs::read_link(home.join(name)).unwrap(),
                own.join(name),
                "G2: {name} is the person's"
            );
        }
        for name in ["auth.json", "leader.sock"] {
            assert!(
                home.join(name).symlink_metadata().is_err(),
                "G3: {name} is the account's own"
            );
        }
        let grok = Path::new("/bin/grok");
        assert_eq!(
            super::login_args("grok", grok, "login"),
            [grok.as_os_str(), "login".as_ref(), "--oauth".as_ref()]
        );
        assert_eq!(
            super::login_args("grok", grok, "logout"),
            [grok.as_os_str(), "logout".as_ref()]
        );
        let _ = std::fs::remove_dir_all(&root);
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
        std::fs::write(&credential, "test credential").unwrap();
        let history = home.folder().join("opencode/opencode.db");
        rusqlite::Connection::open(&history)
            .unwrap()
            .execute_batch(
                "CREATE TABLE messages(body TEXT); INSERT INTO messages VALUES ('hello')",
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
        drop(db);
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
            (AcpProvider::Hermes, &["auth.json", ".env"]),
            (
                AcpProvider::Omp,
                &["agent.db", "agent.db-shm", "agent.db-wal"],
            ),
            (
                AcpProvider::QwenCode,
                &["settings.json", "oauth_creds.json", ".env"],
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
            std::os::unix::fs::symlink(shared.path(), home.folder().join("shared")).unwrap();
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
            assert_eq!(
                std::fs::read_link(home.folder().join("shared")).unwrap(),
                shared.path()
            );
            assert!(shared.path().is_file());
            assert!(store.accounts().unwrap().is_empty());
            std::fs::remove_dir_all(home.folder()).unwrap();
        }
    }

    /// **A Grok account signs in and out with Grok's own commands, in its own home**: Add's sign-in runs `grok login
    /// --oauth` with GROK_HOME the account's folder, so the token lands there; Remove runs `grok logout`, which leaves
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
             if [ \"$1\" = login ]; then echo '{\"token\":\"t\"}' > \"$GROK_HOME/auth.json\"; fi\n\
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
                .contains("token"),
            "S1: the token is in the account's own home"
        );
        let runs = std::fs::read_to_string(root.join("runs")).unwrap();
        assert_eq!(
            runs.lines().next().unwrap(),
            format!("login --oauth {}", folder.display()),
            "S2"
        );
        assert!(
            folder
                .join("sessions")
                .symlink_metadata()
                .unwrap()
                .file_type()
                .is_symlink(),
            "S3"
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

    /// **A sign-in that asks things runs in the person's own Terminal, with the account's environment**: an OMP
    /// account's Add writes `sign-in.command` (0700) in its folder and answers at once; the script removes itself,
    /// goes to the folder and runs `omp login` with PI_CODING_AGENT_DIR the folder and the ambient key that would
    /// outrank its sign-in dropped; once OMP says the account is signed in, its row does. (A test runs the script
    /// itself: its opener is `true`, never Terminal.)
    #[tokio::test]
    async fn a_sign_in_that_asks_runs_in_terminal_with_the_accounts_environment() {
        let _env = crate::ProcessEnvRead::take();
        let root =
            std::env::temp_dir().join(format!("ccs-term.{}", &protocol::uid::new().unwrap()[20..]));
        let home = root.join("home");
        std::fs::create_dir_all(home.join(".omp").join("agent").join("sessions")).unwrap();
        let omp = root.join("omp");
        std::fs::write(
            &omp,
            "#!/bin/sh\nhere=$(dirname \"$0\")\n\
             if [ \"$1\" = login ]; then echo \"login $PI_CODING_AGENT_DIR key=${OPENAI_API_KEY:-none} pwd=$(pwd)\" >> \"$here/runs\"; echo x > \"$PI_CODING_AGENT_DIR/agent.db\"; fi\n\
             if [ \"$1\" = usage ]; then if [ -f \"$PI_CODING_AGENT_DIR/agent.db\" ]; then echo '{\"accounts\":[{\"id\":\"a\"}]}'; else echo '{\"accounts\":[]}'; fi; fi\n",
        )
        .unwrap();
        std::process::Command::new("chmod")
            .arg("755")
            .arg(&omp)
            .status()
            .unwrap();
        let environment: HashMap<OsString, OsString> = HashMap::from([
            (OsString::from("HOME"), home.clone().into_os_string()),
            (OsString::from("SHELL"), OsString::from("/bin/sh")),
            (OsString::from("PATH"), OsString::from("/usr/bin:/bin")),
            (OsString::from("OPENAI_API_KEY"), OsString::from("ambient")),
        ]);
        let store = crate::store::Store::open_temp("ccd-term");
        let _db = store.temp_db();
        let a = store.add_account("omp", "Work").unwrap();
        let folder = protocol::root_dir()
            .join("accounts")
            .join("omp")
            .join(&a.id);
        let acp = [(protocol::acp::AcpProvider::Omp, omp.clone())];
        let agents = || super::Agents {
            codex: None,
            claude: None,
            agy: None,
            acp: &acp,
        };
        let (reply, running) = sign_in(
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
        assert!(running.is_none(), "T1: nothing runs on behind the answer");
        assert_eq!(
            serde_json::to_value(&reply).unwrap()["type"],
            "accounts",
            "T1"
        );
        let script = folder.join("sign-in.command");
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(
            script.metadata().unwrap().permissions().mode() & 0o777,
            0o700,
            "T2"
        );
        assert!(
            folder
                .join("sessions")
                .symlink_metadata()
                .unwrap()
                .file_type()
                .is_symlink(),
            "T2: linked"
        );
        let facts = super::Facts::default();
        let before = super::with_signed_in(
            &store.accounts().unwrap(),
            &environment,
            agents(),
            super::listing(&store, None),
        )
        .await;
        assert_eq!(
            serde_json::to_value(&before).unwrap()["accounts"][0]["signed_in"],
            false,
            "T6"
        );
        let asked = facts.signed_stale().unwrap();
        facts.keep_signed(&before, asked);
        assert!(
            facts.signed_stale().is_some(),
            "T6: signed out in Terminal, read again on the next call"
        );
        let ran = std::process::Command::new("/bin/sh")
            .arg(&script)
            .env("OPENAI_API_KEY", "ambient")
            .current_dir(&root)
            .status()
            .unwrap();
        assert!(ran.success(), "T3");
        assert!(!script.exists(), "T3: the script removed itself");
        let runs = std::fs::read_to_string(root.join("runs")).unwrap();
        let folder_real = std::fs::canonicalize(&folder).unwrap();
        assert_eq!(
            runs.trim(),
            format!(
                "login {} key=none pwd={}",
                folder.display(),
                folder_real.display()
            ),
            "T3: the account's home, in it, and the ambient key dropped"
        );
        assert!(
            folder
                .join("agent.db")
                .symlink_metadata()
                .unwrap()
                .file_type()
                .is_file(),
            "T3: its own"
        );
        let told = super::with_signed_in(
            &store.accounts().unwrap(),
            &environment,
            agents(),
            super::listing(&store, None),
        )
        .await;
        assert_eq!(
            serde_json::to_value(&told).unwrap()["accounts"][0]["signed_in"],
            true,
            "T4"
        );
        let asked = facts.signed_stale().unwrap();
        facts.keep_signed(&told, asked);
        assert!(
            facts.signed_stale().is_none(),
            "T7: signed in, held as fresh"
        );
        use protocol::acp::spec::AccountStatus;
        let reads = |provider: protocol::acp::AcpProvider| match provider.spec().account_status {
            AccountStatus::Command(_, reads) => reads,
            other => panic!("{other:?}"),
        };
        assert!(
            !reads(protocol::acp::AcpProvider::Omp)("{\"accounts\":[]}"),
            "T5"
        );
        assert!(
            reads(protocol::acp::AcpProvider::Hermes)("openrouter (1 credentials):\n  #1  x\n"),
            "T5"
        );
        assert!(!reads(protocol::acp::AcpProvider::Hermes)(""), "T5");
        let _ = std::fs::remove_dir_all(&root);
    }

    /// **An OpenCode account's home is the person's XDG_DATA_HOME but for its sign-in**: its start sets XDG_DATA_HOME to
    /// its folder; there `opencode/` is a folder of its own holding its `auth.json`, with OpenCode's sessions database
    /// linked from the person's, and every other app's data is the person's, linked.
    #[test]
    fn an_opencode_accounts_home_is_the_persons_but_for_its_sign_in() {
        let root =
            std::env::temp_dir().join(format!("ccs-oc.{}", &protocol::uid::new().unwrap()[20..]));
        let own = root.join("share");
        std::fs::create_dir_all(own.join("opencode")).unwrap();
        std::fs::create_dir_all(own.join("otherapp")).unwrap();
        std::fs::write(own.join("opencode").join("auth.json"), "{\"openai\":{}}").unwrap();
        std::fs::write(own.join("opencode").join("opencode.db"), "").unwrap();
        let environment: HashMap<OsString, OsString> = HashMap::from([(
            OsString::from("XDG_DATA_HOME"),
            own.clone().into_os_string(),
        )]);
        let account = crate::store::Account {
            slot_id: protocol::uid::new().unwrap(),
            provider_id: None,
            email: None,
            id: protocol::uid::new().unwrap(),
            agent: "opencode".into(),
            label: "Work".into(),
        };
        let env = super::AccountEnv::for_account(&root, &account)
            .unwrap()
            .unwrap();
        let home = env.folder().to_path_buf();
        assert!(env
            .argv()
            .contains(&OsString::from(format!("XDG_DATA_HOME={}", home.display()))));
        env.link_shared(&environment);
        let opencode = home.join("opencode").symlink_metadata().unwrap();
        assert!(
            opencode.is_dir() && !opencode.file_type().is_symlink(),
            "O1: opencode/ is its own folder"
        );
        assert_eq!(
            std::fs::read_link(home.join("opencode").join("opencode.db")).unwrap(),
            own.join("opencode").join("opencode.db"),
            "O2: its sessions are the person's"
        );
        assert!(
            home.join("opencode")
                .join("auth.json")
                .symlink_metadata()
                .is_err(),
            "O3: its sign-in is its own"
        );
        assert_eq!(
            std::fs::read_link(home.join("otherapp")).unwrap(),
            own.join("otherapp"),
            "O4"
        );
        assert!(
            !own.join("sessions").exists(),
            "O5: nothing made in the person's own data folder"
        );
        use protocol::acp::spec::AccountStatus;
        let AccountStatus::Command(_, reads) =
            protocol::acp::AcpProvider::OpenCode.spec().account_status
        else {
            panic!("OpenCode reads its sign-in by its command")
        };
        assert!(reads("┌  Credentials ~/.local/share/opencode/auth.json\n│\n●  OpenAI api\n└  1 credentials\n"), "O6");
        assert!(!reads("┌  Credentials\n│\n└  0 credentials\n"), "O6");
        let _ = std::fs::remove_dir_all(&root);
    }

    /// **An account's first Codex thread is the person's too** (306): with no Codex home of the person's yet, an
    /// account's launch links a `sessions/` made in the person's home, so the thread its codex records there resumes
    /// from any other account.
    #[test]
    fn an_accounts_first_codex_thread_is_the_persons_too() {
        let root = std::env::temp_dir().join(format!(
            "ccs-first.{}",
            &protocol::uid::new().unwrap()[20..]
        ));
        let own = root.join("own-codex");
        let environment: HashMap<OsString, OsString> =
            HashMap::from([(OsString::from("CODEX_HOME"), own.clone().into_os_string())]);
        let account = crate::store::Account {
            slot_id: protocol::uid::new().unwrap(),
            provider_id: None,
            email: None,
            id: protocol::uid::new().unwrap(),
            agent: "codex".into(),
            label: "A".into(),
        };
        let a = super::AccountEnv::for_account(&root, &account)
            .unwrap()
            .unwrap();
        a.link_shared(&environment);
        assert_eq!(
            std::fs::read_link(a.folder().join("sessions")).ok(),
            Some(own.join("sessions"))
        );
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
