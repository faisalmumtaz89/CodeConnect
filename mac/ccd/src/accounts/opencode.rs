//! The subscriptions an OpenCode account signs in to ([`Choice`]), and its sign-in, read from the account's own
//! folder: no OpenCode is run to read it.
//!
//! 2.x keeps each sign-in in its database (`opencode/opencode.db`, table `credential`), 1.x in `opencode/auth.json`
//! (`{"<provider>": {"type": "oauth", …}}`). 1.19 makes the database too, with no credential in it, and an account
//! 2.x has not run yet has only its `auth.json`: the database is read first, then `auth.json`.

use anyhow::Context;
use protocol::acp::common::used_percent;
use protocol::acp::spec::PlanUsage;
use protocol::ws::UsageWindow;
use std::path::Path;

/// A subscription an OpenCode account signs in to, by a code shown on any device.
#[derive(Debug, Clone, Copy, PartialEq)]
pub(crate) enum Choice {
    ChatGpt,
    Copilot,
    SuperGrok,
    OpenCode,
}

/// Every [`Choice`], in the order an account's sign-in is looked for.
const CHOICES: [Choice; 4] = [
    Choice::ChatGpt,
    Choice::Copilot,
    Choice::SuperGrok,
    Choice::OpenCode,
];

impl Choice {
    /// The subscription a sign-in's `method` names (`AddAccount.method`, minor 85): ChatGPT when it names none.
    pub(crate) fn named(method: Option<&str>) -> anyhow::Result<Choice> {
        let method = method.unwrap_or(Choice::ChatGpt.method());
        CHOICES
            .into_iter()
            .find(|choice| choice.method() == method)
            .context("This agent does not offer a sign-in method choice.")
    }

    /// The subscription the account named `provider_id` signed in to, by its prefix: ChatGPT for any other, as an
    /// account made before the choice is.
    pub(crate) fn of(provider_id: Option<&str>) -> Choice {
        CHOICES
            .into_iter()
            .find(|choice| {
                !choice.prefix().is_empty()
                    && provider_id.is_some_and(|id| id.starts_with(choice.prefix()))
            })
            .unwrap_or(Choice::ChatGpt)
    }

    /// Its name in a sign-in's `method`.
    pub(crate) fn method(self) -> &'static str {
        match self {
            Choice::ChatGpt => "openai-codex",
            Choice::Copilot => "github-copilot",
            Choice::SuperGrok => "xai",
            Choice::OpenCode => "opencode",
        }
    }

    /// OpenCode's id of the provider that keeps its sign-in.
    fn provider(self) -> &'static str {
        match self {
            Choice::ChatGpt => "openai",
            Choice::Copilot => "github-copilot",
            Choice::SuperGrok => "xai",
            Choice::OpenCode => "opencode",
        }
    }

    /// What an account's identity (`provider_id`) starts with: none for ChatGPT, as accounts made before the choice.
    pub(crate) fn prefix(self) -> &'static str {
        match self {
            Choice::ChatGpt => "",
            Choice::Copilot => "github-copilot:",
            Choice::SuperGrok => "xai:",
            Choice::OpenCode => "opencode:",
        }
    }

    /// `opencode`'s arguments that sign it in on OpenCode `major`, each printing a link and a code with no terminal.
    /// 1.x has no OpenCode account.
    pub(crate) fn login_args(self, major: u32) -> anyhow::Result<Vec<&'static str>> {
        if major >= 2 {
            let args: &[&'static str] = match self {
                Choice::ChatGpt => &["auth", "login", "openai", "--method", "chatgpt-headless"],
                Choice::Copilot => &[
                    "auth",
                    "login",
                    "github-copilot",
                    "--method",
                    "device",
                    "--answer",
                    "deploymentType=github.com",
                ],
                Choice::SuperGrok => &["auth", "login", "xai", "--method", "device"],
                Choice::OpenCode => &["auth", "login", "opencode", "--method", "device"],
            };
            return Ok(protocol::acp::providers::opencode::standalone(major, args));
        }
        let (provider, method) = match self {
            Choice::ChatGpt => ("openai", "ChatGPT Pro/Plus (headless)"),
            Choice::Copilot => ("github-copilot", "Login with GitHub Copilot"),
            Choice::SuperGrok => ("xai", "SuperGrok Subscription"),
            Choice::OpenCode => {
                anyhow::bail!("OpenCode account needs OpenCode 2. Update OpenCode, then try again.")
            }
        };
        Ok(vec![
            "auth",
            "login",
            "--provider",
            provider,
            "--method",
            method,
        ])
    }

    /// The providers (the `provider` of a `provider/model` id) of the models this subscription offers: an OpenCode
    /// account's include OpenCode Go's.
    pub(crate) fn providers(self) -> &'static [&'static str] {
        match self {
            Choice::ChatGpt => &["openai"],
            Choice::Copilot => &["github-copilot"],
            Choice::SuperGrok => &["xai"],
            Choice::OpenCode => &["opencode", "opencode-go"],
        }
    }

    /// Whether the model `id` (`provider/model`) is one this subscription offers.
    fn offers(self, id: &str) -> bool {
        let provider = id.split_once('/').map_or("", |(provider, _)| provider);
        self.providers().contains(&provider)
    }
}

/// The models of `listed` the account in `home` can use: its subscription's alone, none with no subscription.
pub(crate) fn subscription_models(
    home: &Path,
    listed: Vec<protocol::ws::AgentModel>,
) -> Vec<protocol::ws::AgentModel> {
    let Some(saved) = subscription(home) else {
        return Vec::new();
    };
    listed
        .into_iter()
        .filter(|model| saved.choice.offers(&model.value))
        .collect()
}

/// An OpenCode account's subscription sign-in: an OAuth credential of one of [`CHOICES`]. An API key is no
/// subscription.
#[derive(Debug, PartialEq)]
pub(crate) struct Subscription {
    /// The subscription it signs in to.
    pub(crate) choice: Choice,
    /// The OAuth access token.
    pub(crate) access: String,
    /// When the access token expires, as OpenCode keeps it (milliseconds since the epoch; 0 for none known).
    pub(crate) expires: Option<i64>,
    /// 1.x's id of the account (its record's `accountId`).
    pub(crate) account_id: Option<String>,
    /// What 2.x keeps of the account (its credential's `metadata`).
    pub(crate) metadata: Option<serde_json::Value>,
}

impl Subscription {
    /// Whether the access token has not expired at `now` (milliseconds since the epoch); one with no expiry known has
    /// not.
    fn current(&self, now: i64) -> bool {
        self.expires
            .is_none_or(|expires| expires <= 0 || expires > now)
    }
}

/// ChatGPT is asked as a browser asks it.
const CHATGPT_USER_AGENT: &str = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)";

/// ChatGPT's list of the Codex models it serves an account. It lists a model only to a Codex as new as the model needs
/// (its `minimal_client_version`, 0.155.0 for GPT-6 Luna), while OpenCode, which names no version, is served every one:
/// the list is asked as by a Codex newer than any.
const CODEX_MODELS: &str = "https://chatgpt.com/backend-api/codex/models?client_version=999.0.0";

/// ChatGPT's reply at `url` for the ChatGPT sign-in `saved`.
async fn chatgpt_get(saved: &Subscription, url: &str) -> Option<serde_json::Value> {
    let account = saved.account_id.as_deref().or_else(|| {
        saved
            .metadata
            .as_ref()
            .and_then(|metadata| metadata["accountID"].as_str())
    });
    let mut headers = vec![("User-Agent", CHATGPT_USER_AGENT)];
    headers.extend(account.map(|account| ("ChatGPT-Account-Id", account)));
    super::login::bearer_get(url, &saved.access.clone().into(), &headers)
        .await
        .ok()
}

/// The file in an account's folder that keeps the models ChatGPT served it last ([`keep_models`]).
const SERVED_MODELS_FILE: &str = "chatgpt-models.json";

/// The models, best first, ChatGPT serves the account in `home` when it signed in to ChatGPT, as `openai/<model>` ids
/// ([`codex_models`]): asked with the access token OpenCode saved, never renewed here, while it has not expired, and
/// otherwise, or when ChatGPT does not answer or lists none, the ones it served last ([`kept_models`]). None for any
/// other sign-in.
pub(crate) async fn served_models(home: &Path) -> Vec<String> {
    let Some(saved) = subscription(home).filter(|saved| saved.choice == Choice::ChatGpt) else {
        return Vec::new();
    };
    if saved.current(protocol::time::now_unix_ms()) {
        if let Some(models) = ask_served_models(home, &saved).await {
            return models;
        }
    }
    kept_models(home)
}

/// The models ChatGPT serves the account in `home` for its sign-in `saved` ([`codex_models`]), kept in its folder
/// ([`keep_models`]); none when ChatGPT does not answer or lists none.
async fn ask_served_models(home: &Path, saved: &Subscription) -> Option<Vec<String>> {
    let models = codex_models(&chatgpt_get(saved, CODEX_MODELS).await?);
    if models.is_empty() {
        return None;
    }
    keep_models(home, &models);
    Some(models)
}

/// Keeps `models` in the account's folder `home`, owner-only, as the ones ChatGPT served it last.
fn keep_models(home: &Path, models: &[String]) {
    let kept = serde_json::json!(models).to_string();
    if let Err(err) =
        protocol::fsperm::write_private(&home.join(SERVED_MODELS_FILE), kept.as_bytes())
    {
        crate::log_error!("could not keep the models ChatGPT serves an OpenCode account: {err}");
    }
}

/// The models ChatGPT served the account in `home` last, as its folder keeps them ([`keep_models`]); none when none
/// were kept or they cannot be read.
fn kept_models(home: &Path) -> Vec<String> {
    protocol::fsperm::private_json(&home.join(SERVED_MODELS_FILE))
        .ok()
        .and_then(|kept| serde_json::from_value(kept).ok())
        .unwrap_or_default()
}

/// The models of ChatGPT's Codex model list `reply` that Codex offers in its own model menu (`visibility` "list"), by
/// their `priority`, as `openai/<model>` ids.
fn codex_models(reply: &serde_json::Value) -> Vec<String> {
    let mut listed: Vec<(i64, &str)> = reply["models"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|model| model["visibility"] == "list")
        .filter_map(|model| {
            Some((
                model["priority"].as_i64().unwrap_or(i64::MAX),
                model["slug"].as_str()?,
            ))
        })
        .collect();
    listed.sort_by_key(|(priority, _)| *priority);
    listed
        .into_iter()
        .map(|(_, slug)| format!("{}/{slug}", Choice::ChatGpt.provider()))
        .collect()
}

/// What the account in `home` says of its subscription's plan and usage, asked of the subscription's own endpoint with
/// the access token OpenCode saved, never renewed here, and only while it has not expired: ChatGPT's plan and windows,
/// Copilot's as Copilot reports them, SuperGrok's plan alone with no request (xAI reports no usage for it), and an
/// OpenCode account's OpenCode Go windows. None when there is none to read. A ChatGPT account is also asked, alongside,
/// which models ChatGPT serves it, which its folder keeps for its sessions ([`served_models`]).
pub(crate) async fn usage(home: &Path) -> Option<PlanUsage> {
    use super::login::bearer_get;
    let saved = subscription(home)?;
    let token = saved.access.clone().into();
    match saved.choice {
        Choice::SuperGrok => Some(plan_only("SuperGrok")),
        _ if !saved.current(protocol::time::now_unix_ms()) => None,
        Choice::ChatGpt => {
            let (usage, _) = tokio::join!(
                chatgpt_get(&saved, "https://chatgpt.com/backend-api/wham/usage"),
                ask_served_models(home, &saved)
            );
            chatgpt_usage(&usage?)
        }
        Choice::Copilot => {
            let reply =
                bearer_get("https://api.github.com/copilot_internal/user", &token, &[]).await;
            protocol::acp::providers::copilot::plan_usage(&reply.ok()?)
        }
        Choice::OpenCode => {
            let metadata = saved.metadata.as_ref()?;
            let org = metadata["orgID"].as_str().filter(|org| !org.is_empty())?;
            let url = format!("{}/zen/go/v1/usage", origin(metadata["server"].as_str())?);
            go_usage(bearer_get(&url, &token, &[("x-opencode-org-id", org)]).await)
        }
    }
}

fn plan_only(plan: &str) -> PlanUsage {
    PlanUsage {
        plan: Some(plan.to_owned()),
        windows: Vec::new(),
        limits_available: None,
    }
}

/// ChatGPT's `wham/usage`: its plan (`plan_type`, named as "ChatGPT Plus") and a window for each of its primary and
/// secondary limits.
fn chatgpt_usage(reply: &serde_json::Value) -> Option<PlanUsage> {
    let mut plan = reply["plan_type"].as_str()?.chars();
    let first = plan.next()?;
    let windows = ["primary_window", "secondary_window"]
        .into_iter()
        .filter_map(|name| {
            let window = &reply["rate_limit"][name];
            Some(UsageWindow {
                used_percent: used_percent(window["used_percent"].as_f64()?),
                window_minutes: window["limit_window_seconds"].as_u64()? / 60,
                resets_at: window["reset_at"].as_i64()?,
            })
        })
        .collect();
    Some(PlanUsage {
        plan: Some(format!("ChatGPT {}{}", first.to_uppercase(), plan.as_str())),
        windows,
        limits_available: None,
    })
}

/// OpenCode Go's usage (`zen/go/v1/usage`, as OpenCode 2.4.6 reads it): its rolling, weekly and monthly windows. An
/// OpenCode account with no OpenCode Go is refused (403), and its plan is OpenCode's.
fn go_usage(reply: anyhow::Result<serde_json::Value>) -> Option<PlanUsage> {
    let reply = match reply {
        Ok(reply) => reply,
        Err(err) => {
            return matches!(
                err.downcast_ref::<super::login::Failure>(),
                Some(super::login::Failure::Http(403))
            )
            .then(|| plan_only("OpenCode"))
        }
    };
    let usage = reply["usage"].as_object()?;
    let windows = [
        ("rolling", 5 * 60),
        ("weekly", 7 * 24 * 60),
        ("monthly", 30 * 24 * 60),
    ]
    .into_iter()
    .filter_map(|(name, minutes)| {
        let window = usage.get(name)?;
        Some(UsageWindow {
            used_percent: used_percent(window["percent"].as_f64()?),
            window_minutes: minutes,
            resets_at: protocol::time::unix_ms_from_rfc3339(window["resetsAt"].as_str()?)? / 1000,
        })
    })
    .collect();
    Some(PlanUsage {
        plan: Some("OpenCode Go".into()),
        windows,
        limits_available: None,
    })
}

/// The HTTPS origin of the OpenCode console `server` an account signed in to; OpenCode's own when none is kept.
fn origin(server: Option<&str>) -> Option<String> {
    let Some(server) = server else {
        return Some("https://opencode.ai".into());
    };
    let uri: http::Uri = server.parse().ok()?;
    let authority = uri.authority()?;
    (uri.scheme_str() == Some("https")).then(|| format!("https://{authority}"))
}

/// The sign-in in the account's folder `home` when it is to `choice`, the subscription a sign-in chose. OpenCode 2
/// keeps no column of the method that signed in (`method_id` is empty), so the subscription is what is compared.
pub(crate) fn chosen_sign_in(home: &Path, choice: Choice) -> Option<Subscription> {
    subscription(home).filter(|saved| saved.choice == choice)
}

/// The subscription sign-in in the account's folder `home`; none when it holds none, or when its `opencode` folder
/// or a file in it is a link.
pub(crate) fn subscription(home: &Path) -> Option<Subscription> {
    if !super::history::real_directory(&home.join("opencode")).ok()? {
        return None;
    }
    // SQLite refuses a database path with a link anywhere in it, as the folder above the account's may have.
    let folder = home.canonicalize().ok()?.join("opencode");
    stored(&folder.join("opencode.db")).or_else(|| legacy(&folder.join("auth.json")))
}

/// 2.x's sign-in: each provider's credential chosen as OpenCode chooses it, the active one, else the newest.
fn stored(database: &Path) -> Option<Subscription> {
    use rusqlite::{Connection, OpenFlags};
    let db = Connection::open_with_flags(
        database,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NOFOLLOW,
    )
    .ok()?;
    CHOICES.into_iter().find_map(|choice| {
        let value: String = db
            .query_row(
                "SELECT value FROM credential WHERE integration_id = ?1 AND (active = 1 OR active IS NULL) \
                 ORDER BY active DESC, time_created DESC, id DESC LIMIT 1",
                [choice.provider()],
                |row| row.get(0),
            )
            .ok()?;
        let value: serde_json::Value = serde_json::from_str(&value).ok()?;
        Some(Subscription {
            metadata: value.get("metadata").cloned(),
            ..oauth(choice, &value)?
        })
    })
}

/// 1.x's sign-in, in `auth.json`.
fn legacy(file: &Path) -> Option<Subscription> {
    let auth = protocol::fsperm::private_json(file).ok()?;
    CHOICES.into_iter().find_map(|choice| {
        let record = &auth[choice.provider()];
        Some(Subscription {
            account_id: record["accountId"].as_str().map(str::to_owned),
            ..oauth(choice, record)?
        })
    })
}

/// The tables of 2.x's database that hold a sign-in: its credentials, and its OpenCode account's and console's.
const SIGN_IN_TABLES: [&str; 4] = ["credential", "account", "control_account", "account_state"];

/// Clears 2.x's sign-in from the account's folder `home`: every row of [`SIGN_IN_TABLES`] its database has, in one
/// transaction, overwritten where it lay, then confirms none is left. Every other table, the sessions among them, is
/// kept. A folder with no database has none to clear.
pub(crate) fn clear_sign_in(home: &Path) -> anyhow::Result<()> {
    use rusqlite::{Connection, OpenFlags};
    if !super::history::real_directory(&home.join("opencode"))? {
        return Ok(());
    }
    let database = home.canonicalize()?.join("opencode/opencode.db");
    if super::missing_file(&database) {
        return Ok(());
    }
    let mut db = Connection::open_with_flags(
        &database,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NOFOLLOW,
    )?;
    // A deleted row's bytes are zeroed, so no token is left in the file's free space.
    db.pragma_update_and_check(None, "secure_delete", true, |row| row.get::<_, bool>(0))?;
    let transaction = db.transaction()?;
    let mut tables = Vec::new();
    for table in SIGN_IN_TABLES {
        let exists: bool = transaction.query_row(
            "SELECT EXISTS (SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1)",
            [table],
            |row| row.get(0),
        )?;
        if exists {
            transaction.execute(&format!("DELETE FROM {table}"), [])?;
            tables.push(table);
        }
    }
    transaction.commit()?;
    // While another connection, as a running OpenCode's, has the database open, the zeroed pages stay in its
    // write-ahead log and the old ones in the database until a checkpoint: one now copies them in and empties the log.
    let busy: i64 = db.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |row| row.get(0))?;
    anyhow::ensure!(busy == 0, "OpenCode's database is busy");
    for table in tables {
        let left: i64 = db.query_row(&format!("SELECT count(*) FROM {table}"), [], |row| {
            row.get(0)
        })?;
        anyhow::ensure!(
            left == 0,
            "OpenCode's sign-in is still in its {table} table"
        );
    }
    Ok(())
}

/// `record` as the subscription `choice`'s sign-in, when it is an OAuth credential with an access token.
fn oauth(choice: Choice, record: &serde_json::Value) -> Option<Subscription> {
    if record["type"] != "oauth" {
        return None;
    }
    Some(Subscription {
        choice,
        access: record["access"]
            .as_str()
            .filter(|access| !access.is_empty())?
            .to_owned(),
        expires: record["expires"].as_i64(),
        account_id: None,
        metadata: None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn window(used_percent: u32, window_minutes: u64, resets_at: i64) -> UsageWindow {
        UsageWindow {
            used_percent,
            window_minutes,
            resets_at,
        }
    }

    /// ChatGPT's `wham/usage` names the plan "ChatGPT" and its type, and a window for each limit it has.
    #[test]
    fn chatgpt_usage_names_its_plan_and_each_limit() {
        let free = serde_json::json!({"plan_type": "free", "rate_limit": {"allowed": true, "limit_reached": false,
            "primary_window": {"used_percent": 0, "limit_window_seconds": 2592000, "reset_after_seconds": 2444803,
                               "reset_at": 1799209525},
            "secondary_window": null}});
        assert_eq!(
            chatgpt_usage(&free),
            Some(PlanUsage {
                plan: Some("ChatGPT Free".into()),
                windows: vec![window(0, 43200, 1799209525)],
                limits_available: None,
            })
        );
        let plus = serde_json::json!({"plan_type": "plus", "rate_limit": {
            "primary_window": {"used_percent": 12.5, "limit_window_seconds": 18000, "reset_at": 1799000000},
            "secondary_window": {"used_percent": 40, "limit_window_seconds": 604800, "reset_at": 1799500000}}});
        assert_eq!(
            chatgpt_usage(&plus).map(|usage| (usage.plan, usage.windows)),
            Some((
                Some("ChatGPT Plus".into()),
                vec![window(13, 300, 1799000000), window(40, 10080, 1799500000)]
            ))
        );
        assert_eq!(
            chatgpt_usage(&serde_json::json!({"plan_type": "pro"})).and_then(|usage| usage.plan),
            Some("ChatGPT Pro".into())
        );
        assert_eq!(chatgpt_usage(&serde_json::json!({})), None);
    }

    /// ChatGPT's Codex model list (a ChatGPT Free account's, 12-09) gives the models Codex offers in its menu, by their
    /// priority, as OpenAI's; the ones it keeps out of its menu are left out.
    #[test]
    fn chatgpt_serves_the_models_codex_lists_by_priority() {
        let reply = serde_json::json!({"models": [
            {"slug": "gpt-reserve", "visibility": "hide", "priority": 1},
            {"slug": "gpt-5.6-luna", "visibility": "list", "priority": 4},
            {"slug": "gpt-5.6-terra", "visibility": "hide", "priority": 3},
            {"slug": "gpt-6-luna", "visibility": "list", "priority": 2},
            {"slug": "codex-auto-review", "visibility": "hide", "priority": 5}]});
        assert_eq!(
            codex_models(&reply),
            ["openai/gpt-6-luna", "openai/gpt-5.6-luna"]
        );
        assert!(
            codex_models(&serde_json::json!({"detail": "Invalid client_version format"}))
                .is_empty()
        );
    }

    /// A ChatGPT account whose sign-in has expired is served the models ChatGPT served it last, kept in its folder,
    /// with no request; none when none were kept or what was kept cannot be read, and none for another subscription.
    #[tokio::test]
    async fn an_expired_chatgpt_sign_in_is_served_the_models_kept_last() {
        let home = std::env::temp_dir().join(protocol::uid::new().unwrap());
        std::fs::create_dir_all(home.join("opencode")).unwrap();
        let sign_in = |record: &str| {
            protocol::fsperm::write_private(
                &home.join("opencode/auth.json"),
                format!("{{{record}}}").as_bytes(),
            )
            .unwrap();
        };
        let kept = |contents: &[u8]| {
            protocol::fsperm::write_private(&home.join("chatgpt-models.json"), contents).unwrap();
        };
        sign_in(r#""openai":{"type":"oauth","access":"a","expires":5,"accountId":"acc"}"#);
        assert!(served_models(&home).await.is_empty());
        kept(br#"["openai/gpt-6-luna","openai/gpt-5.6-luna"]"#);
        assert_eq!(
            served_models(&home).await,
            ["openai/gpt-6-luna", "openai/gpt-5.6-luna"]
        );
        kept(b"[\"openai/gpt-6");
        assert!(served_models(&home).await.is_empty());
        kept(br#"["openai/gpt-6-luna"]"#);
        sign_in(r#""github-copilot":{"type":"oauth","access":"a","expires":5}"#);
        assert!(served_models(&home).await.is_empty());
        std::fs::remove_dir_all(&home).unwrap();
    }

    /// The models kept for an account are read back as they were kept, from a file only its owner can read.
    #[test]
    fn the_models_chatgpt_served_are_kept_owner_only() {
        let home = std::env::temp_dir().join(protocol::uid::new().unwrap());
        std::fs::create_dir_all(&home).unwrap();
        assert!(kept_models(&home).is_empty());
        let models = [
            "openai/gpt-6-luna".to_owned(),
            "openai/gpt-5.6-luna".to_owned(),
        ];
        keep_models(&home, &models);
        assert_eq!(kept_models(&home), models);
        assert_eq!(
            protocol::fsperm::mode_of(&home.join(SERVED_MODELS_FILE)).unwrap(),
            0o600
        );
        std::fs::remove_dir_all(&home).unwrap();
    }

    /// OpenCode Go's usage gives its three windows; an OpenCode account with no OpenCode Go (403) is named alone, and
    /// any other refusal reads as nothing.
    #[test]
    fn an_opencode_account_reads_opencode_go_or_names_its_plan() {
        let go = serde_json::json!({"usage": {
            "rolling": {"percent": 25, "status": "ok", "resetsAt": "2026-12-09T05:00:00.000Z"},
            "weekly": {"percent": 60, "status": "ok", "resetsAt": "2026-12-14T00:00:00.000Z"},
            "monthly": {"percent": 100, "status": "rate-limited", "resetsAt": "2027-01-01T00:00:00.000Z"}}});
        assert_eq!(
            go_usage(Ok(go)),
            Some(PlanUsage {
                plan: Some("OpenCode Go".into()),
                windows: vec![
                    window(25, 300, 1796792400),
                    window(60, 10080, 1797206400),
                    window(100, 43200, 1798761600)
                ],
                limits_available: None,
            })
        );
        let refused = |status| {
            Err(
                anyhow::Error::new(super::super::login::Failure::Http(status))
                    .context("The provider declined the sign-in."),
            )
        };
        assert_eq!(go_usage(refused(403)), Some(plan_only("OpenCode")));
        assert_eq!(go_usage(refused(401)), None);
        assert_eq!(origin(None).as_deref(), Some("https://opencode.ai"));
        assert_eq!(
            origin(Some("https://console.example.test/workspace")).as_deref(),
            Some("https://console.example.test")
        );
        assert_eq!(origin(Some("http://console.example.test")), None);
    }

    /// A token is used only while it has not expired; one with no expiry known has not.
    #[test]
    fn an_expired_token_is_not_used() {
        let saved = |expires| Subscription {
            choice: Choice::ChatGpt,
            access: "a".into(),
            expires,
            account_id: None,
            metadata: None,
        };
        for (expires, current) in [
            (None, true),
            (Some(0), true),
            (Some(999), false),
            (Some(1000), false),
            (Some(1001), true),
        ] {
            assert_eq!(saved(expires).current(1000), current, "{expires:?}");
        }
    }

    /// A sign-in is the one chosen when it is that subscription's; an account signs in again to the subscription its
    /// identity names, ChatGPT for one made before the choice.
    #[test]
    fn a_sign_in_is_the_chosen_subscription_and_an_account_keeps_its_own() {
        let home = std::env::temp_dir().join(protocol::uid::new().unwrap());
        std::fs::create_dir_all(home.join("opencode")).unwrap();
        std::fs::write(
            home.join("opencode/auth.json"),
            r#"{"github-copilot":{"type":"oauth","access":"a"}}"#,
        )
        .unwrap();
        let chosen = |choice| chosen_sign_in(&home, choice).map(|saved| saved.choice);
        assert_eq!(chosen(Choice::Copilot), Some(Choice::Copilot));
        assert_eq!(chosen(Choice::ChatGpt), None);
        std::fs::remove_dir_all(&home).unwrap();
        for choice in CHOICES {
            assert_eq!(Choice::named(Some(choice.method())).unwrap(), choice);
        }
        assert_eq!(Choice::named(None).unwrap(), Choice::ChatGpt);
        assert!(Choice::named(Some("anthropic")).is_err());
        for (id, choice) in [
            (Some("github-copilot:123"), Choice::Copilot),
            (Some("xai:s1"), Choice::SuperGrok),
            (Some("opencode:acc1"), Choice::OpenCode),
            (Some("user-abc"), Choice::ChatGpt),
            (None, Choice::ChatGpt),
        ] {
            assert_eq!(Choice::of(id), choice, "{id:?}");
        }
    }

    /// 2.x's credential is the active one, else the newest, as OpenCode chooses it; 1.x's record keeps its account id.
    #[test]
    fn a_subscription_is_read_as_opencode_chooses_it() {
        let home = std::env::temp_dir().join(protocol::uid::new().unwrap());
        let folder = home.join("opencode");
        std::fs::create_dir_all(&folder).unwrap();
        std::fs::write(
            folder.join("auth.json"),
            r#"{"xai":{"type":"api","key":"k"},"openai":{"type":"oauth","access":"one","expires":5,"accountId":"acc"}}"#,
        )
        .unwrap();
        assert_eq!(
            subscription(&home),
            Some(Subscription {
                choice: Choice::ChatGpt,
                access: "one".into(),
                expires: Some(5),
                account_id: Some("acc".into()),
                metadata: None,
            })
        );
        let db = rusqlite::Connection::open(folder.join("opencode.db")).unwrap();
        db.execute_batch(
            r#"CREATE TABLE credential(id TEXT PRIMARY KEY, integration_id TEXT, label TEXT, value TEXT,
                connector_id TEXT, method_id TEXT, active INTEGER, time_created INTEGER, time_updated INTEGER);
               INSERT INTO credential VALUES
                ('a', 'github-copilot', 'L', '{"type":"oauth","access":"old"}', NULL, 'device', NULL, 1, 1),
                ('b', 'github-copilot', 'L', '{"type":"oauth","access":"newest","expires":9,"metadata":{"user":"u"}}',
                 NULL, 'device', NULL, 2, 2),
                ('c', 'github-copilot', 'L', '{"type":"oauth","access":"inactive"}', NULL, 'device', 0, 3, 3);"#,
        )
        .unwrap();
        assert_eq!(
            subscription(&home),
            Some(Subscription {
                choice: Choice::Copilot,
                access: "newest".into(),
                expires: Some(9),
                account_id: None,
                metadata: Some(serde_json::json!({"user": "u"})),
            })
        );
        db.execute(
            "INSERT INTO credential VALUES ('d', 'github-copilot', 'L', '{\"type\":\"oauth\",\"access\":\"chosen\"}', \
             NULL, 'device', 1, 0, 0)",
            [],
        )
        .unwrap();
        assert_eq!(
            subscription(&home).map(|chosen| chosen.access),
            Some("chosen".into())
        );
        std::fs::remove_dir_all(&home).unwrap();
    }
}
