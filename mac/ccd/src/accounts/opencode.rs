//! The subscriptions an OpenCode account signs in to ([`Choice`]), and its sign-in, read from the account's own
//! folder: no OpenCode is run to read it.
//!
//! 2.x keeps each sign-in in its database (`opencode/opencode.db`, table `credential`), 1.x in `opencode/auth.json`
//! (`{"<provider>": {"type": "oauth", …}}`). 1.19 makes the database too, with no credential in it, and an account
//! 2.x has not run yet has only its `auth.json`: the database is read first, then `auth.json`.

use anyhow::Context;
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

    /// The id 2.x keeps with the credential of its sign-in method.
    fn method_id(self) -> &'static str {
        match self {
            Choice::ChatGpt => "chatgpt-headless",
            _ => "device",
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

    /// Whether `saved` is this sign-in, as OpenCode `major` keeps it: its provider's, and on 2.x, its method's.
    pub(crate) fn saved(self, saved: &Subscription, major: u32) -> bool {
        saved.choice == self && (major < 2 || saved.method.as_deref() == Some(self.method_id()))
    }

    /// Whether the model `id` (`provider/model`) is one this subscription offers: an OpenCode account's include
    /// OpenCode Go's.
    fn offers(self, id: &str) -> bool {
        let provider = id.split_once('/').map_or("", |(provider, _)| provider);
        provider == self.provider() || (self == Choice::OpenCode && provider == "opencode-go")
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
    /// When the access token expires, as OpenCode keeps it (milliseconds since the epoch).
    #[cfg_attr(not(test), allow(dead_code))]
    pub(crate) expires: Option<i64>,
    /// 2.x's id of the sign-in method.
    pub(crate) method: Option<String>,
    /// 1.x's id of the account (its record's `accountId`).
    #[cfg_attr(not(test), allow(dead_code))]
    pub(crate) account_id: Option<String>,
    /// What 2.x keeps of the account (its credential's `metadata`).
    pub(crate) metadata: Option<serde_json::Value>,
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
        let (value, method): (String, Option<String>) = db
            .query_row(
                "SELECT value, method_id FROM credential WHERE integration_id = ?1 AND (active = 1 OR active IS NULL) \
                 ORDER BY active DESC, time_created DESC, id DESC LIMIT 1",
                [choice.provider()],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .ok()?;
        let value: serde_json::Value = serde_json::from_str(&value).ok()?;
        Some(Subscription {
            method,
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
        method: None,
        account_id: None,
        metadata: None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A sign-in is the one chosen when it is its provider's and, on 2.x, its method's; an account signs in again to
    /// the subscription its identity names, ChatGPT for one made before the choice.
    #[test]
    fn a_sign_in_is_the_chosen_subscription_and_an_account_keeps_its_own() {
        let saved = |choice, method: Option<&str>| Subscription {
            choice,
            access: "a".into(),
            expires: None,
            method: method.map(Into::into),
            account_id: None,
            metadata: None,
        };
        for (choice, method) in [
            (Choice::ChatGpt, "chatgpt-headless"),
            (Choice::Copilot, "device"),
            (Choice::SuperGrok, "device"),
            (Choice::OpenCode, "device"),
        ] {
            assert!(choice.saved(&saved(choice, None), 1), "{choice:?}");
            assert!(choice.saved(&saved(choice, Some(method)), 2), "{choice:?}");
            assert!(!choice.saved(&saved(choice, None), 2), "{choice:?}");
            assert!(!choice.saved(&saved(choice, Some("api")), 2), "{choice:?}");
            assert_eq!(Choice::named(Some(choice.method())).unwrap(), choice);
        }
        assert!(!Choice::Copilot.saved(&saved(Choice::ChatGpt, Some("device")), 2));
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
                method: None,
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
                method: Some("device".into()),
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
