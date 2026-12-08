//! An OpenCode account's subscription sign-in, read from the account's own folder: no OpenCode is run to read it.
//!
//! 2.x keeps each sign-in in its database (`opencode/opencode.db`, table `credential`), 1.x in `opencode/auth.json`
//! (`{"<provider>": {"type": "oauth", …}}`). 1.19 makes the database too, with no credential in it, and an account
//! 2.x has not run yet has only its `auth.json`: the database is read first, then `auth.json`.

use std::path::Path;

/// The subscriptions an OpenCode account signs in to, by OpenCode's provider id, in the order they are looked for.
const SUBSCRIPTIONS: [&str; 4] = ["openai", "github-copilot", "xai", "opencode"];

/// An OpenCode account's subscription sign-in: an OAuth credential of one of [`SUBSCRIPTIONS`]. An API key is no
/// subscription.
#[derive(Debug, PartialEq)]
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) struct Subscription {
    /// OpenCode's id of the provider.
    pub(crate) provider: &'static str,
    /// The OAuth access token.
    pub(crate) access: String,
    /// When the access token expires, as OpenCode keeps it (milliseconds since the epoch).
    pub(crate) expires: Option<i64>,
    /// 2.x's id of the sign-in method.
    pub(crate) method: Option<String>,
    /// 1.x's id of the account (its record's `accountId`).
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
    SUBSCRIPTIONS.into_iter().find_map(|provider| {
        let (value, method): (String, Option<String>) = db
            .query_row(
                "SELECT value, method_id FROM credential WHERE integration_id = ?1 AND (active = 1 OR active IS NULL) \
                 ORDER BY active DESC, time_created DESC, id DESC LIMIT 1",
                [provider],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .ok()?;
        let value: serde_json::Value = serde_json::from_str(&value).ok()?;
        Some(Subscription {
            method,
            metadata: value.get("metadata").cloned(),
            ..oauth(provider, &value)?
        })
    })
}

/// 1.x's sign-in, in `auth.json`.
fn legacy(file: &Path) -> Option<Subscription> {
    let auth = protocol::fsperm::private_json(file).ok()?;
    SUBSCRIPTIONS.into_iter().find_map(|provider| {
        let record = &auth[provider];
        Some(Subscription {
            account_id: record["accountId"].as_str().map(str::to_owned),
            ..oauth(provider, record)?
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

/// `record` as `provider`'s subscription, when it is an OAuth credential with an access token.
fn oauth(provider: &'static str, record: &serde_json::Value) -> Option<Subscription> {
    if record["type"] != "oauth" {
        return None;
    }
    Some(Subscription {
        provider,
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
                provider: "openai",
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
                provider: "github-copilot",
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
