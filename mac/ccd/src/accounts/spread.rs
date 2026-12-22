//! Placement preferences and the account chosen for one session.
use super::{AccountEnv, Facts};
use crate::state::Daemon;
use crate::store::Store;
use anyhow::{ensure, Context, Result};
use protocol::agent::AgentKind;
use protocol::ws::{AccountPlacement, AccountSettings};
use rusqlite::{Connection, OptionalExtension};
use std::collections::HashMap;
use std::ffi::OsString;
use std::path::Path;
use std::sync::Arc;

const RECORD_LIMIT: &str = "INSERT INTO exhausted_accounts(agent,account_id,minutes,model_group,expires,hit_at)
        VALUES (?1,?2,?3,?4,?5,?6) ON CONFLICT(agent,account_id,minutes,model_group) DO UPDATE SET
        expires=coalesce(max(expires,excluded.expires),excluded.expires,expires), hit_at=excluded.hit_at";

fn rows(conn: &Connection, prefs: &mut AccountSettings) -> Result<()> {
    let mut query =
        conn.prepare("SELECT id FROM accounts WHERE agent=?1 ORDER BY created_at,id")?;
    let mut ids = Vec::new();
    for id in query.query_map([prefs.agent.as_str()], |r| r.get::<_, String>(0))? {
        ids.push(id?);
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

pub(crate) enum ResumeHome {
    Use(Option<AccountEnv>),
    Choose,
}

/// Keep the assigned home when it still exists. Only a removed row needs a model lookup and placement.
pub(crate) async fn spread_home(
    daemon: &Arc<Daemon>,
    root: &Path,
    agent: &AgentKind,
    uid: &str,
    model: impl std::future::Future<Output = Result<Option<String>>>,
) -> Result<Option<AccountEnv>> {
    // A sandbox keeps no accounts: its agent resumes on the sign-in on the sandbox's own disk (minor 94).
    if daemon.sandbox.get().is_some() {
        return Ok(None);
    }
    match daemon
        .db
        .resume_home(root.to_owned(), agent.clone(), uid.to_owned())
        .await?
    {
        // Its own account, signed out since: it goes on the selected one.
        ResumeHome::Use(Some(own))
            if daemon.account_facts.signed_in(own.id()) == Some(false)
                && daemon.store.run_account_id(uid)?.as_deref() == Some(own.id())
                && !daemon.store.spread_enabled(uid) =>
        {
            match daemon.store.active_account(agent.as_str())? {
                Some(account) => Ok(AccountEnv::for_account(root, &account)?),
                None => Ok(None),
            }
        }
        ResumeHome::Use(home) => Ok(Some(
            home.context("Add an account before resuming this session.")?,
        )),
        ResumeHome::Choose => {
            let environment = crate::start_session::phone_environment();
            choose(
                daemon,
                root,
                agent,
                model.await?.as_deref(),
                &environment,
                None,
            )
            .await
        }
    }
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
        if enabled.is_some() || position.is_some() {
            let index = prefs
                .rows
                .iter()
                .position(|r| Some(r.account_id.as_str()) == id)
                .context("That account is no longer here.")?;
            if let Some(on) = enabled {
                prefs.rows[index].enabled = on;
            }
            if let Some(to) = position {
                ensure!(to < prefs.rows.len(), "That position is no longer here.");
                let row = prefs.rows.remove(index);
                prefs.rows.insert(to, row);
            }
        }
        if let Some(on) = spread {
            prefs.spread = on;
        }
        tx.execute("INSERT INTO account_placement(agent,settings) VALUES (?1,?2) ON CONFLICT(agent) DO UPDATE SET settings=excluded.settings",
            (agent.as_str(),serde_json::to_string(&prefs)?))?;
        // Spreading places each run itself: a move a click asked for and the run has not made yet is dropped.
        if spread == Some(true) {
            tx.execute(
                "UPDATE run_hosts SET switching = NULL, switch_to = NULL
                  WHERE coalesce(switching, ?2) = ?2 AND session_uid IN
                        (SELECT session_uid FROM all_sessions WHERE agent = ?1 AND lifecycle IN ('live', 'exited'))",
                (agent.as_str(), Store::SWITCH_WAITING),
            )?;
        }
        if spread == Some(false) || enabled == Some(false) {
            tx.execute("DELETE FROM spread_destination WHERE session_uid IN (SELECT session_uid FROM all_sessions WHERE agent=?1)
                AND (?2 OR account_id IS ?3) AND session_uid NOT IN (SELECT session_uid FROM run_hosts WHERE switching=?4)",
                (agent.as_str(), spread == Some(false), id, Store::SWITCH_MOVED))?;
        }
        tx.commit()?;
        Ok(())
    }

    pub(crate) fn resume_home(
        &self,
        root: &Path,
        agent: &AgentKind,
        uid: &str,
    ) -> Result<ResumeHome> {
        let dest: Option<(Option<String>, Option<String>)> = self
            .read()
            .query_row(
                "SELECT account_id,slot_id FROM spread_destination WHERE session_uid=?1 AND approved=1",
                [uid],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        match dest {
            Some((Some(id), Some(slot))) => {
                ensure!(self.read().query_row("SELECT EXISTS(SELECT 1 FROM accounts WHERE agent=?1 AND id=?2 AND slot_id=?3)",
                    (agent.as_str(), &id, &slot), |r| r.get::<_,bool>(0))?, "The destination account has changed.");
                Ok(ResumeHome::Use(AccountEnv::for_slot(
                    root,
                    agent.as_str(),
                    &id,
                    &slot,
                )?))
            }
            Some(_) => Ok(ResumeHome::Choose),
            None if !self.spread_enabled(uid) => Ok(ResumeHome::Use(
                match self.switch_destination(uid, agent.as_str())? {
                    Some(account) => AccountEnv::for_account(root, &account)?,
                    None => None,
                },
            )),
            None => match self.run_account_id(uid)? {
                None => Ok(ResumeHome::Choose),
                Some(_) => match self.run_account(uid)? {
                    Some(account) => Ok(ResumeHome::Use(AccountEnv::for_account(root, &account)?)),
                    None => Ok(ResumeHome::Choose),
                },
            },
        }
    }

    /// The model menu of the account's newest session, the models of it the account can use
    /// ([`crate::accounts::account_models`]): what an ACP provider offers when its own listing gives none.
    pub(crate) fn observed_models(
        &self,
        agent: &AgentKind,
        home: Option<&AccountEnv>,
    ) -> Result<Vec<protocol::ws::AgentModel>> {
        let (id, slot) = home.map(AccountEnv::row_and_slot).unzip();
        let conn = self.read();
        let menu: Option<String> = conn
            .query_row(
                "SELECT json_extract(h.initialize,'$.models')
            FROM run_hosts h JOIN all_sessions s USING(session_uid)
            WHERE s.agent=?1 AND h.account_id IS ?2 AND coalesce(h.slot_id,h.account_id) IS ?3
            AND json_type(h.initialize,'$.models')='array' ORDER BY s.updated_at DESC LIMIT 1",
                (agent.as_str(), id, slot),
                |r| r.get(0),
            )
            .optional()?;
        let models: Vec<serde_json::Value> = serde_json::from_str(menu.as_deref().unwrap_or("[]"))?;
        let models = protocol::acp::common::menu_models(&models);
        Ok(match home {
            Some(home) => crate::accounts::account_models(agent, home, models),
            None => models,
        })
    }

    /// The modes the newest hosted run of `agent` on this computer reported, as its start's outcome gave them
    /// (`{value, label}`), which are none for an agent that lists no mode of its own (the host leaves `modes` out of the stored
    /// answer then); `None` when no run has started yet.
    pub(crate) fn observed_modes(
        &self,
        agent: &AgentKind,
    ) -> Result<Option<Vec<serde_json::Value>>> {
        let modes: Option<String> = self
            .read()
            .query_row(
                "SELECT COALESCE(json_extract(h.initialize,'$.modes'),'[]')
            FROM run_hosts h JOIN all_sessions s USING(session_uid)
            WHERE s.agent=?1 AND h.initialize IS NOT NULL
            ORDER BY s.updated_at DESC LIMIT 1",
                [agent.as_str()],
                |r| r.get(0),
            )
            .optional()?;
        Ok(modes.as_deref().map(serde_json::from_str).transpose()?)
    }

    /// Keep the reset of the limiting window even if the next usage probe cannot answer.
    pub(crate) fn record_full_window(
        &self,
        agent: &AgentKind,
        id: Option<&str>,
        windows: &[protocol::ws::UsageWindow],
        now: i64,
    ) -> Result<()> {
        if let Some(full) = windows
            .iter()
            .filter(|w| w.used_percent >= 100 && w.resets_at > now)
            .max_by_key(|w| w.resets_at)
        {
            let group = if *agent == AgentKind::ANTIGRAVITY {
                "gemini"
            } else {
                ""
            };
            self.write().execute(
                RECORD_LIMIT,
                (
                    agent.as_str(),
                    id.unwrap_or(""),
                    full.window_minutes,
                    group,
                    full.resets_at,
                    protocol::time::now_rfc3339(),
                ),
            )?;
        }
        Ok(())
    }

    /// Codex can report account exhaustion before any turn fails. Its flag has no window ID,
    /// so check again at the next reported reset, or when Codex explicitly clears an undated limit.
    pub(crate) fn codex_limit_read(
        &self,
        id: Option<&str>,
        limits: &serde_json::Value,
        windows: &[protocol::ws::UsageWindow],
    ) -> Result<()> {
        let now = protocol::time::now_unix_ms() / 1000;
        self.record_full_window(&AgentKind::Codex, id, windows, now)?;
        let id = id.unwrap_or("");
        match limits.get("rateLimitReachedType") {
            Some(flag) if flag == "rate_limit_reached" => {
                let reset = ["primary", "secondary"]
                    .iter()
                    .filter_map(|key| limits[*key]["resetsAt"].as_i64())
                    .filter(|end| *end > 0)
                    .min_by_key(|end| (*end <= now, *end));
                if reset.is_none_or(|end| end > now) {
                    self.write().execute(
                        "INSERT OR REPLACE INTO exhausted_accounts(agent,account_id,minutes,model_group,expires,hit_at)
                         VALUES ('codex',?1,0,'',?2,?3)",
                        (id, reset, protocol::time::now_rfc3339()),
                    )?;
                }
            }
            Some(flag) if flag.is_null() => {
                self.write().execute("DELETE FROM exhausted_accounts WHERE agent='codex' AND account_id=?1 AND minutes=0 AND expires IS NULL", [id])?;
            }
            _ => {}
        }
        Ok(())
    }

    pub(crate) fn exhausted(
        &self,
        agent: &AgentKind,
        id: Option<&str>,
        model: Option<&str>,
        now: i64,
        facts: &Facts,
    ) -> Result<bool> {
        let Some(key) = id else { return Ok(true) };
        let reading = facts
            .known
            .lock()
            .unwrap()
            .get(key)
            .filter(|r| r.measured.elapsed() < super::FACTS_FRESH)
            .and_then(|r| r.facts.clone());
        let mut conn = self.write();
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let id = id.unwrap_or("");
        if let Some(reading) = reading {
            for w in reading
                .windows
                .iter()
                .filter(|w| w.used_percent < 100 && w.resets_at > now)
            {
                tx.execute("DELETE FROM exhausted_accounts WHERE agent=?1 AND account_id=?2 AND minutes=?3 AND model_group='' AND expires IS NULL AND hit_at < ?4",
                    (agent.as_str(),id,w.window_minutes,&reading.read_at))?;
            }
        }
        let hit = tx.query_row("SELECT EXISTS(SELECT 1 FROM exhausted_accounts WHERE agent=?1 AND account_id=?2 AND (expires IS NULL OR expires>?3) AND (model_group='' OR instr(lower(?4), model_group)>0))",
            (agent.as_str(),id,now,model.unwrap_or("")), |r|r.get(0))?;
        tx.commit()?;
        Ok(hit)
    }
}

impl Facts {
    fn room(&self, key: &str, agent: &AgentKind, model: Option<&str>, now: i64) -> Option<u32> {
        if !matches!(
            *agent,
            AgentKind::Claude | AgentKind::Codex | AgentKind::ANTIGRAVITY
        ) {
            return None;
        }
        if *agent == AgentKind::ANTIGRAVITY
            && !model.is_some_and(|s| s.to_ascii_lowercase().contains("gemini"))
        {
            return None;
        }
        let known = self.known.lock().unwrap();
        let reading = known.get(key)?;
        if reading.measured.elapsed() >= super::FACTS_FRESH {
            return None;
        }
        reading
            .facts
            .as_ref()?
            .windows
            .iter()
            .filter(|w| {
                w.resets_at > now
                    || *agent == AgentKind::ANTIGRAVITY && w.resets_at == 0 && w.used_percent == 0
            })
            .map(|w| 100u32.saturating_sub(w.used_percent))
            .min()
    }
}

struct Candidate {
    home: AccountEnv,
    room: Option<u32>,
}

fn pick(mut candidates: Vec<Candidate>, current: Option<&str>) -> Option<Candidate> {
    candidates.retain(|candidate| candidate.room != Some(0));
    let best = candidates.iter().filter_map(|c| c.room).max();
    let first = candidates.iter().position(|c| c.room == best)?;
    // A one-point change is within the precision of the provider's rounded percentages.
    let selected = current
        .and_then(|id| {
            candidates.iter().position(|c| {
                c.home.id() == id
                    && match (c.room, best) {
                        (Some(room), Some(best)) => best.saturating_sub(room) <= 1,
                        (None, None) => true,
                        _ => false,
                    }
            })
        })
        .unwrap_or(first);
    candidates.into_iter().nth(selected)
}

/// An enabled, added account's home.
pub(crate) fn row_home(
    daemon: &Daemon,
    root: &Path,
    agent: &AgentKind,
    id: Option<&str>,
    accounts: &[crate::store::Account],
) -> Result<Option<AccountEnv>> {
    let Some(account) = accounts
        .iter()
        .find(|a| Some(a.id.as_str()) == id && a.agent == agent.as_str())
    else {
        return Ok(None);
    };
    if daemon.account_facts.signed.lock().unwrap().get(&account.id) == Some(&Some(false)) {
        return Ok(None);
    }
    Ok(AccountEnv::for_account(root, account)?)
}

pub(crate) async fn choose(
    daemon: &Arc<Daemon>,
    root: &Path,
    agent: &AgentKind,
    model: Option<&str>,
    env: &HashMap<OsString, OsString>,
    current: Option<&str>,
) -> Result<Option<AccountEnv>> {
    // A sandbox keeps no accounts: its agent starts on the sign-in on the sandbox's own disk (minor 94).
    if daemon.sandbox.get().is_some() {
        return Ok(None);
    }
    let Some(prefs) = daemon.store.placement(agent)?.filter(|p| p.spread) else {
        return Ok(Some(
            AccountEnv::active(&daemon.store, root, agent)?
                .context("Add an account before starting a session.")?,
        ));
    };
    crate::start_session::refresh_facts(daemon).await;
    let accounts = daemon.store.accounts()?;
    let login_path = crate::start_session::login_shell_path(env).await;
    let launcher = crate::state::codex_launcher().ok();
    let now = protocol::time::now_unix_ms() / 1000;
    let selected = model.filter(|m| !m.is_empty() && *m != "default");
    let active = daemon.store.active_account(agent.as_str())?.map(|a| a.id);
    let reference = current.or(active.as_deref());
    let native_menu = matches!(
        *agent,
        AgentKind::Claude | AgentKind::Codex | AgentKind::ANTIGRAVITY
    );
    let mut reference_route = None;
    let mut choices = Vec::new();
    let mut people = std::collections::HashSet::new();
    for row in &prefs.rows {
        let key = row.account_id.as_str();
        let id = Some(key);
        if !row.enabled && !(id == reference && native_menu) {
            continue;
        }
        let Some(home) = row_home(daemon, root, agent, id, &accounts)? else {
            continue;
        };
        let configured = daemon.config.agent_bin(agent);
        if daemon.config.has_explicit_agent_bin(agent) && configured.is_none() {
            continue;
        }
        let offer = crate::start_session::agent_availability_in(
            agent,
            &daemon.agents,
            env,
            Some(&home),
            configured,
            login_path.as_deref(),
            launcher.as_deref(),
            false,
        )
        .await;
        let route = daemon.agents.routing(agent, Some(&home), selected);
        if id == reference {
            reference_route = Some(route.clone());
        }
        if *agent == AgentKind::Claude && row.enabled {
            let Some(person) = daemon.account_facts.get(key).and_then(|f| f.provider_id) else {
                continue;
            };
            let bound = accounts
                .iter()
                .find(|row| Some(row.id.as_str()) == id)
                .and_then(|row| row.provider_id.as_ref());
            if bound.is_some_and(|b| b != &person) || !people.insert(person) {
                continue;
            }
        }
        if !row.enabled
            || daemon.store.exhausted(
                agent,
                id,
                route.1.as_deref().or(selected),
                now,
                &daemon.account_facts,
            )?
            || !offer.available
            || offer.signed_in == Some(false)
        {
            continue;
        }
        if let Some(model) = selected {
            let offers = offer.models.iter().any(|offered| offered.value == model)
                || route.1.as_deref() == Some(model);
            if !offers
                && (native_menu
                    || !daemon
                        .store
                        .observed_models(agent, Some(&home))?
                        .iter()
                        .any(|m| m.value == model))
            {
                continue;
            }
        }
        let room = daemon
            .account_facts
            .room(key, agent, selected.or(route.1.as_deref()), now);
        choices.push((Candidate { home, room }, route));
    }
    if current.is_none() && reference_route.as_ref().is_none_or(|(_, m)| m.is_none()) {
        if let Some((_, route)) = choices.first() {
            reference_route = Some(route.clone());
        }
    }
    let choices = choices
        .into_iter()
        .filter(|(candidate, route)| {
            Some(candidate.home.id()) == reference
                || same_route(agent, selected, reference_route.as_ref(), route)
        })
        .map(|(c, _)| c)
        .collect();
    Ok(Some(
        pick(choices, current)
            .context("No enabled account can start this model right now.")?
            .home,
    ))
}

pub(crate) fn same_route(
    agent: &AgentKind,
    selected: Option<&str>,
    source: Option<&(Option<String>, Option<String>)>,
    target: &(Option<String>, Option<String>),
) -> bool {
    match *agent {
        AgentKind::Claude | AgentKind::Codex | AgentKind::ANTIGRAVITY => source.is_some_and(|s| {
            s.0 == target.0
                && (selected.is_some() && s.1.is_none() || target.1.is_some() && s.1 == target.1)
        }),
        AgentKind::Acp(protocol::acp::AcpProvider::Grok) => true,
        _ => selected.is_none_or(|id| {
            id.split_once('/')
                .is_some_and(|(p, m)| !p.is_empty() && !m.is_empty())
        }),
    }
}

impl Store {
    pub(crate) fn save_destination(
        &self,
        uid: &str,
        agent: &AgentKind,
        home: Option<&AccountEnv>,
        offered_at: Option<&str>,
    ) -> Result<()> {
        let mut conn = self.write();
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let (id, slot) = home.map(AccountEnv::row_and_slot).unzip();
        let prefs = saved(&tx, agent)?.context("Spreading is off.")?;
        ensure!(
            prefs.spread
                && prefs
                    .rows
                    .iter()
                    .find(|r| Some(r.account_id.as_str()) == id)
                    .is_none_or(|r| r.enabled),
            "This account is no longer enabled."
        );
        let id = id.context("Choose an account to continue.")?;
        let label: String = tx.query_row(
            "SELECT coalesce(email,label) FROM accounts WHERE id=?1 AND slot_id=?2 AND agent=?3",
            (id, slot, agent.as_str()),
            |r| r.get(0),
        )?;
        let saved = tx.execute("INSERT OR REPLACE INTO spread_destination(session_uid,account_id,slot_id,label,approved,offered_at,move_id)
            SELECT session_uid,?2,?3,?4,?5 IS NULL,?5,?6 FROM run_hosts WHERE session_uid=?1 AND account_id IS NOT ?2 AND (?5 IS NULL OR limit_at=?5)
            AND NOT EXISTS (SELECT 1 FROM spread_destination WHERE session_uid=?1 AND approved=1)",
            rusqlite::params![uid,id,slot,label,offered_at, protocol::uid::uuid_v4()?])?;
        ensure!(saved == 1, "The session has already moved on.");
        tx.commit()?;
        Ok(())
    }

    pub(crate) fn approve_spread(&self, uid: &str, id: Option<&str>, delivery: &str) -> Result<()> {
        let row = self
            .get_session(uid)?
            .context("That session is no longer here.")?;
        let prefs = self.placement(&row.agent)?.context("Spreading is off.")?;
        ensure!(
            prefs.spread
                && prefs
                    .rows
                    .iter()
                    .any(|r| Some(r.account_id.as_str()) == id && r.enabled),
            "This account is no longer enabled."
        );
        let changed=self.write().execute("UPDATE spread_destination SET approved=1, delivery=?3 WHERE approved=0 AND session_uid=?1 AND account_id IS ?2 AND offered_at=(SELECT limit_at FROM run_hosts WHERE session_uid=?1) AND EXISTS(SELECT 1 FROM accounts a WHERE a.id=spread_destination.account_id AND a.slot_id=spread_destination.slot_id)",(uid,id,delivery))?;
        ensure!(
            changed == 1,
            "This account is no longer available for this session."
        );
        Ok(())
    }

    pub(crate) fn spread_enabled(&self, uid: &str) -> bool {
        self.read().query_row("SELECT json_extract(p.settings,'$.spread') FROM account_placement p JOIN all_sessions s ON p.agent=s.agent WHERE s.session_uid=?1",[uid],|r|r.get(0)).unwrap_or(false)
    }

    pub(crate) fn delivery(&self, uid: &str) -> Result<Option<String>> {
        Ok(self
            .read()
            .query_row(
                "SELECT delivery FROM spread_destination WHERE session_uid=?1 AND approved=1",
                [uid],
                |r| r.get(0),
            )
            .optional()?
            .flatten())
    }

    pub(crate) fn check_delivery(&self, uid: &str, request: &str) -> Result<()> {
        let pending = self.delivery(uid)?;
        ensure!(
            match pending.as_deref() {
                Some(id) => request == id,
                None => !request.starts_with(CONTINUE_PREFIX),
            },
            "The session's account has changed. Check its account and try again."
        );
        Ok(())
    }

    pub(crate) fn move_id(&self, uid: &str) -> Result<String> {
        Ok(self.read().query_row(
            "SELECT move_id FROM spread_destination WHERE session_uid=?1 AND approved=1",
            [uid],
            |r| r.get(0),
        )?)
    }

    pub(crate) fn destination(&self, uid: &str) -> Result<Option<protocol::event::RunAccount>> {
        Ok(self.read().query_row("SELECT account_id,label FROM spread_destination WHERE session_uid=?1 AND approved=1",[uid],|r|Ok(protocol::event::RunAccount{id:r.get(0)?,label:r.get(1)?})).optional()?)
    }

    pub(crate) fn clear_destination(&self, uid: &str) -> Result<()> {
        self.write()
            .execute("DELETE FROM spread_destination WHERE session_uid=?1", [uid])?;
        Ok(())
    }

    fn cold(&self, uid: &str, now: i64) -> Result<bool> {
        let last:Option<String>=self.read().query_row("SELECT max(ts) FROM events WHERE session_uid=?1 AND source='sdk' AND kind IN ('user_message','agent_message','turn_complete','tool_call','tool_result','usage')",[uid],|r|r.get(0))?;
        Ok(last
            .as_deref()
            .and_then(protocol::time::unix_ms_from_rfc3339)
            .is_some_and(|ms| now - ms >= 3_600_000))
    }
}

pub(crate) async fn session_model(daemon: &Daemon, uid: &str, agent: &AgentKind) -> Option<String> {
    if *agent == AgentKind::Codex {
        return daemon
            .db
            .newest_codex_settings(uid.to_owned())
            .await
            .ok()
            .flatten()
            .filter(|settings| settings["model_provider"].is_string())?
            .get("model")?
            .as_str()
            .map(str::to_owned);
    }
    let selected = daemon.selected_model(uid).await.ok().flatten();
    if *agent == AgentKind::Claude {
        if let Some(alias) = &selected {
            let models = daemon.store.hosted_models(uid).ok().flatten()?;
            if let Some(id) =
                crate::claude_host::entry_model_id(&models, alias).filter(|id| id != "default")
            {
                return Some(id);
            }
        }
    }
    selected.filter(|m| m != "default").or_else(|| {
        daemon
            .store
            .session_facts(uid)
            .ok()?
            .model
            .map(|m| m.value)
            .filter(|m| m != "default")
    })
}

pub(crate) async fn cold_destination(
    daemon: &Arc<Daemon>,
    uid: &str,
    agent: &AgentKind,
    request: &str,
) -> Result<bool> {
    if daemon.store.destination(uid)?.is_some() {
        return Ok(daemon.store.delivery(uid)?.is_none_or(|id| id == request));
    }
    if *agent != AgentKind::Claude || !daemon.store.cold(uid, protocol::time::now_unix_ms())? {
        return Ok(false);
    }
    let Some(model) = session_model(daemon, uid, agent)
        .await
        .filter(|m| m != "default")
    else {
        return Ok(false);
    };
    let current = daemon.store.run_account_id(uid)?;
    let home = choose(
        daemon,
        &protocol::root_dir(),
        agent,
        Some(&model),
        &crate::start_session::phone_environment(),
        current.as_deref(),
    )
    .await?;
    if current.as_deref() == home.as_ref().map(AccountEnv::id) {
        return Ok(false);
    }
    daemon
        .store
        .save_destination(uid, agent, home.as_ref(), None)?;
    Ok(true)
}

// Antigravity's Gemini weekly window is account-scoped. Only pair a provider quota refusal
// with a fresh, full window for the model that made the request.
pub(crate) async fn gemini_reset(
    daemon: &Daemon,
    uid: &str,
    message: &serde_json::Value,
) -> Option<i64> {
    let quota = message["result"]["stopReason"] == "rate_limit"
        || message["error"]["data"]["details"]
            .as_array()
            .is_some_and(|entries| {
                entries
                    .iter()
                    .any(|e| e["@type"] == "type.googleapis.com/google.rpc.QuotaFailure")
            });
    if !quota {
        return None;
    }
    let model = session_model(daemon, uid, &AgentKind::ANTIGRAVITY).await?;
    let key = daemon.store.run_account_id(uid).ok()??;
    let now = protocol::time::now_unix_ms() / 1000;
    if daemon
        .account_facts
        .room(&key, &AgentKind::ANTIGRAVITY, Some(&model), now)
        != Some(0)
    {
        return None;
    }
    daemon
        .account_facts
        .windows(&key)
        .iter()
        .find(|w| w.window_minutes == 10080 && w.used_percent >= 100 && w.resets_at > now)
        .map(|w| w.resets_at)
}

pub(crate) async fn limit(
    daemon: &Arc<Daemon>,
    uid: &str,
    limit: &protocol::event::RunLimit,
    reset: Option<i64>,
    current: Option<String>,
) -> Result<()> {
    use protocol::event::LimitKind;
    let (minutes, group) = match limit.which {
        LimitKind::FiveHour => (300, ""),
        LimitKind::Weekly => (10080, ""),
        LimitKind::WeeklyOpus => (10080, "opus"),
        LimitKind::WeeklySonnet => (10080, "sonnet"),
        // Metered credit purchases and workspace policy are distinct from a subscription window.
        _ => return Ok(()),
    };
    let Some(row) = daemon.store.get_session(uid)? else {
        return Ok(());
    };
    let Some(key) = current.clone() else {
        return Ok(());
    };
    let now = protocol::time::now_unix_ms() / 1000;
    let end = reset.or_else(|| {
        if !group.is_empty() {
            return None;
        }
        daemon
            .account_facts
            .known
            .lock()
            .unwrap()
            .get(&key)
            .filter(|r| r.measured.elapsed() < super::FACTS_FRESH)?
            .facts
            .as_ref()?
            .windows
            .iter()
            .find(|w| w.window_minutes == minutes && w.resets_at > now)
            .map(|w| w.resets_at)
    });
    if end.is_some_and(|t| t > 0 && t <= now) {
        return Ok(());
    }
    let end = end.filter(|t| *t > now);
    let group = if row.agent == AgentKind::ANTIGRAVITY {
        "gemini"
    } else {
        group
    };
    daemon.store.write().execute(
        RECORD_LIMIT,
        (
            row.agent.as_str(),
            current.as_deref().unwrap_or(""),
            minutes,
            group,
            end,
            &limit.at,
        ),
    )?;
    if !matches!(
        row.agent,
        AgentKind::Claude | AgentKind::Codex | AgentKind::ANTIGRAVITY
    ) || !daemon
        .store
        .placement(&row.agent)?
        .is_some_and(|p| p.spread)
    {
        return Ok(());
    }
    let Some(model) = session_model(daemon, uid, &row.agent)
        .await
        .filter(|m| m != "default")
    else {
        return Ok(());
    };
    let home = choose(
        daemon,
        &protocol::root_dir(),
        &row.agent,
        Some(&model),
        &crate::start_session::phone_environment(),
        current.as_deref(),
    )
    .await?;
    daemon
        .store
        .save_destination(uid, &row.agent, home.as_ref(), Some(&limit.at))
}

pub(crate) const CONTINUE_PREFIX: &str = "account-continue-";

pub(crate) async fn continue_on(
    daemon: &Arc<Daemon>,
    uid: &str,
    id: Option<&str>,
    request: &str,
) -> Result<()> {
    use protocol::ws::{ComposeResult, SendTextResult};
    let row = daemon
        .store
        .get_session(uid)?
        .context("This session is no longer here.")?;
    ensure!(
        matches!(
            row.agent,
            AgentKind::Claude | AgentKind::Codex | AgentKind::ANTIGRAVITY
        ),
        "This agent cannot resume across accounts."
    );
    let delivery = format!("{CONTINUE_PREFIX}{request}");
    {
        let _guard = daemon.move_gate(uid).await.lock_owned().await;
        ensure!(
            daemon.store.certainly_quiet(uid, &delivery)?
                && !daemon.has_pending_card(uid).await
                && !daemon.replaying(uid).await,
            "This session is still working."
        );
        let key = id.context("Choose an account to continue.")?;
        let model = session_model(daemon, uid, &row.agent).await;
        ensure!(
            daemon.account_facts.signed.lock().unwrap().get(key) != Some(&Some(false))
                && !daemon.store.exhausted(
                    &row.agent,
                    id,
                    model.as_deref(),
                    protocol::time::now_unix_ms() / 1000,
                    &daemon.account_facts
                )?,
            "This account is no longer available for this session."
        );
        daemon.store.approve_spread(uid, id, &delivery)?;
    }
    let text = "Continue";
    let failure = if row.agent == AgentKind::Codex {
        match daemon
            .compose(
                uid,
                &delivery,
                text.into(),
                &protocol::hash::compose_hash(uid, text),
                0,
                &[],
            )
            .await
        {
            ComposeResult::Rejected { reason } | ComposeResult::Indeterminate { reason } => {
                Some(reason)
            }
            _ => None,
        }
    } else {
        match daemon
            .send_text(
                uid,
                text.into(),
                Some(&delivery),
                Some(&protocol::hash::send_text_hash(uid, text, true)),
                true,
                0,
                &[],
            )
            .await
        {
            SendTextResult::Refused { reason } | SendTextResult::Indeterminate { reason } => {
                Some(reason)
            }
            _ => None,
        }
    };
    if let Some(reason) = failure {
        daemon.store.write().execute("UPDATE spread_destination SET approved=0, delivery=NULL WHERE session_uid=?1 AND delivery=?2 AND session_uid NOT IN (SELECT session_uid FROM run_hosts WHERE switching IS NOT NULL)",(uid,delivery))?;
        anyhow::bail!(reason);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use protocol::event::{EventKind, Lifecycle, PendingEvent, SessionKey, Source};

    #[test]
    fn spread_ranks_only_fresh_windows_for_the_selected_agent_and_model() {
        use protocol::acp::AcpProvider;
        let facts = Facts::default();
        let reading = protocol::ws::AccountFacts {
            provider_id: None,
            email: None,
            plan: None,
            limits_available: None,
            read_at: protocol::time::now_rfc3339(),
            windows: vec![protocol::ws::UsageWindow {
                used_percent: 74,
                window_minutes: 10080,
                resets_at: 100,
            }],
        };
        facts.read("home", Some(reading));
        assert_eq!(
            facts.room("home", &AgentKind::ANTIGRAVITY, Some("gemini-pro"), 1),
            Some(26)
        );
        assert_eq!(
            facts.room("home", &AgentKind::ANTIGRAVITY, Some("claude-sonnet"), 1),
            None
        );
        for provider in AcpProvider::ALL
            .iter()
            .filter(|p| **p != AcpProvider::Antigravity)
        {
            assert_eq!(
                facts.room("home", &AgentKind::Acp(*provider), Some("example"), 1),
                None
            );
        }
        assert_eq!(facts.room("home", &AgentKind::Claude, None, 101), None);
        facts.age("home");
        assert_eq!(facts.room("home", &AgentKind::Codex, None, 1), None);
    }

    #[test]
    fn spread_keeps_warm_runs_and_persists_only_the_accepted_limit_destination() {
        let store = Store::open_temp("spread-move");
        let db = store.temp_db();
        let root = db.path().parent().unwrap();
        let uid = protocol::uid::new().unwrap();
        let agent = AgentKind::Claude;
        let now = protocol::time::now_unix_ms();
        let at = protocol::time::rfc3339_from_unix_ms(now);
        let row = crate::store::SessionRow {
            session_uid: uid.clone(),
            session_id: uid.clone(),
            cwd: "/tmp".into(),
            claude_session_id: None,
            transcript_path: None,
            lifecycle: Lifecycle::Live,
            created_at: at.clone(),
            updated_at: at.clone(),
            agent: agent.clone(),
            codex_thread_id: None,
        };
        store.begin_run(&row, "first", None, None).unwrap();
        let other = store.add_account("claude", "Work").unwrap();
        let home = AccountEnv::for_account(root, &other).unwrap().unwrap();
        store.activate_account("claude", &other.id).unwrap();
        store
            .update_placement(&agent, None, None, None, Some(true))
            .unwrap();
        assert!(matches!(
            store.resume_home(root, &agent, &uid).unwrap(),
            ResumeHome::Choose
        ));
        assert!(!store.cold(&uid, now).unwrap());
        let mut event = PendingEvent::new(
            &SessionKey::new(&uid, &uid),
            EventKind::AgentMessage,
            serde_json::json!({"text":"Kept"}),
            Source::Sdk,
        );
        event.ts = at.clone();
        store.append_event(&event).unwrap();
        assert!(!store.cold(&uid, now + 3_599_999).unwrap());
        assert!(store.cold(&uid, now + 3_600_000).unwrap());
        store
            .set_run_limit(
                &uid,
                Some(&protocol::event::RunLimit {
                    which: protocol::event::LimitKind::Weekly,
                    at: at.clone(),
                    next_account: None,
                }),
            )
            .unwrap();
        store
            .save_destination(&uid, &agent, Some(&home), Some(&at))
            .unwrap();
        assert!(store.destination(&uid).unwrap().is_none());
        assert_eq!(
            store.run_limits().unwrap()[0]
                .1
                .next_account
                .as_ref()
                .unwrap()
                .id,
            other.id
        );
        assert!(store.approve_spread(&uid, None, "wrong").is_err());
        store
            .approve_spread(&uid, Some(&other.id), "continue")
            .unwrap();
        assert!(store
            .approve_spread(&uid, Some(&other.id), "again")
            .is_err());
        let reopened = Store::open(db.path()).unwrap();
        assert!(
            matches!(reopened.resume_home(root, &agent, &uid).unwrap(), ResumeHome::Use(Some(approved)) if approved.folder() == home.folder())
        );
        assert_eq!(reopened.run_account_id(&uid).unwrap(), None);
        assert_eq!(
            reopened.delivery(&uid).unwrap().as_deref(),
            Some("continue")
        );
        reopened
            .update_placement(&agent, Some(&other.id), Some(false), None, None)
            .unwrap();
        assert!(reopened.destination(&uid).unwrap().is_none());
    }

    /// An account's observed models are its newest session's menu, each value once, and none on an account that has
    /// run no session.
    #[test]
    fn observed_models_are_the_newest_sessions_menu_on_that_account() {
        let store = Store::open_temp("observed-models");
        let root = std::env::temp_dir().join(protocol::uid::new().unwrap());
        let agent = AgentKind::Acp(protocol::acp::AcpProvider::QwenCode);
        let row = store.add_account(agent.as_str(), "Work").unwrap();
        let other = store.add_account(agent.as_str(), "Other").unwrap();
        let home = AccountEnv::for_account(&root, &row).unwrap().unwrap();
        let idle = AccountEnv::for_account(&root, &other).unwrap().unwrap();
        for (uid, updated, models) in [
            (
                "01M97DWZCZGXV8SZEW3CV2P1B1",
                "2026-12-01T00:00:00Z",
                r#"[{"value":"old"}]"#,
            ),
            (
                "01M97DWZCZGXV8SZEW3CV2P1B2",
                "2026-12-02T00:00:00Z",
                r#"[{"value":"a","displayName":"A"},{"value":"a","displayName":"A"},{"value":"b"}]"#,
            ),
        ] {
            let conn = store.write();
            conn.execute(
                "INSERT INTO codex_sessions(session_uid, session_id, cwd, lifecycle, created_at, updated_at, agent)
                 VALUES (?1, ?1, '/', 'live', ?2, ?2, ?3)",
                (uid, updated, agent.as_str()),
            )
            .unwrap();
            conn.execute(
                "INSERT INTO run_hosts(session_uid, request_id, account_id, slot_id, initialize)
                 VALUES (?1, ?1, ?2, ?3, json_object('models', json(?4)))",
                (uid, &row.id, &row.slot_id, models),
            )
            .unwrap();
        }
        let observed = store.observed_models(&agent, Some(&home)).unwrap();
        assert_eq!(
            observed
                .iter()
                .map(|m| (m.value.as_str(), m.label.as_str()))
                .collect::<Vec<_>>(),
            [("a", "A"), ("b", "b")]
        );
        assert!(store
            .observed_models(&agent, Some(&idle))
            .unwrap()
            .is_empty());
        std::fs::remove_dir_all(root).unwrap();
    }

    /// An OpenCode account's observed menu holds its subscription's models alone: a ChatGPT account's, OpenAI's, not
    /// the free OpenCode models OpenCode 2.0.14 offers in every session.
    #[test]
    fn an_opencode_accounts_observed_models_are_its_subscriptions() {
        let store = Store::open_temp("observed-opencode");
        let root = std::env::temp_dir().join(protocol::uid::new().unwrap());
        let agent = AgentKind::Acp(protocol::acp::AcpProvider::OpenCode);
        let row = store.add_account(agent.as_str(), "Work").unwrap();
        let home = AccountEnv::for_account(&root, &row).unwrap().unwrap();
        std::fs::create_dir_all(home.folder().join("opencode")).unwrap();
        std::fs::write(
            home.folder().join("opencode/auth.json"),
            r#"{"openai":{"type":"oauth","access":"a"}}"#,
        )
        .unwrap();
        let uid = "01M97DWZCZGXV8SZEW3CV2P1B3";
        let conn = store.write();
        conn.execute(
            "INSERT INTO codex_sessions(session_uid, session_id, cwd, lifecycle, created_at, updated_at, agent)
             VALUES (?1, ?1, '/', 'live', '2026-12-02T00:00:00Z', '2026-12-02T00:00:00Z', ?2)",
            (uid, agent.as_str()),
        )
        .unwrap();
        conn.execute(
            "INSERT INTO run_hosts(session_uid, request_id, account_id, slot_id, initialize)
             VALUES (?1, ?1, ?2, ?3, json_object('models', json(?4)))",
            (
                uid,
                &row.id,
                &row.slot_id,
                r#"[{"value":"opencode/big-pickle","name":"Big Pickle"},{"value":"opencode/gpt-5-nano"},
                    {"value":"openai/gpt-5.4","name":"GPT-5.4"}]"#,
            ),
        )
        .unwrap();
        drop(conn);
        let observed = store.observed_models(&agent, Some(&home)).unwrap();
        std::fs::remove_dir_all(root).unwrap();
        assert_eq!(
            observed
                .iter()
                .map(|model| model.value.as_str())
                .collect::<Vec<_>>(),
            ["openai/gpt-5.4"]
        );
    }
}
