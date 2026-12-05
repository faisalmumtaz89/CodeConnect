//! Placement preferences and the account chosen for one session.
use crate::store::Store;
use anyhow::{ensure, Context, Result};
use protocol::agent::AgentKind;
use protocol::ws::{AccountPlacement, AccountSettings};
use rusqlite::{Connection, OptionalExtension};

fn rows(conn: &Connection, prefs: &mut AccountSettings) -> Result<()> {
    let mut query =
        conn.prepare("SELECT id FROM accounts WHERE agent=?1 ORDER BY created_at,id")?;
    let mut ids = vec![None];
    for id in query.query_map([prefs.agent.as_str()], |r| r.get::<_, String>(0))? {
        ids.push(Some(id?));
    }
    prefs.rows.retain(|row| ids.contains(&row.account_id));
    for account_id in ids {
        if !prefs.rows.iter().any(|r| r.account_id == account_id) {
            prefs.rows.push(AccountPlacement {
                account_id,
                enabled: true,
            });
        }
    }
    Ok(())
}

fn saved(conn: &Connection, agent: &AgentKind) -> Result<Option<AccountSettings>> {
    let json: Option<String> = conn
        .query_row(
            "SELECT settings FROM account_placement WHERE agent=?1",
            [agent.as_str()],
            |r| r.get(0),
        )
        .optional()?;
    Ok(json.map(|s| serde_json::from_str(&s)).transpose()?)
}

impl Store {
    pub(crate) fn placement(&self, agent: &AgentKind) -> Result<Option<AccountSettings>> {
        let conn = self.read();
        let mut prefs = saved(&conn, agent)?;
        if let Some(p) = &mut prefs {
            rows(&conn, p)?;
        }
        Ok(prefs)
    }

    pub(crate) fn update_placement(
        &self,
        agent: &AgentKind,
        id: Option<&str>,
        enabled: Option<bool>,
        position: Option<usize>,
        spread: Option<bool>,
    ) -> Result<()> {
        let mut conn = self.write();
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let mut prefs = saved(&tx, agent)?.unwrap_or_else(|| AccountSettings {
            agent: agent.clone(),
            spread: false,
            rows: vec![],
        });
        rows(&tx, &mut prefs)?;
        let index = prefs
            .rows
            .iter()
            .position(|r| r.account_id.as_deref() == id)
            .context("That account is no longer here.")?;
        if let Some(on) = enabled {
            prefs.rows[index].enabled = on;
        }
        if let Some(to) = position {
            ensure!(to < prefs.rows.len(), "That position is no longer here.");
            let row = prefs.rows.remove(index);
            prefs.rows.insert(to, row);
        }
        if let Some(on) = spread {
            prefs.spread = on;
        }
        tx.execute("INSERT INTO account_placement(agent,settings) VALUES (?1,?2) ON CONFLICT(agent) DO UPDATE SET settings=excluded.settings",
            (agent.as_str(),serde_json::to_string(&prefs)?))?;
        tx.commit()?;
        Ok(())
    }
}
