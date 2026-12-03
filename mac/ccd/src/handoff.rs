use std::collections::HashMap;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::{ensure, Result};
use protocol::agent::AgentKind;
use protocol::event::Lifecycle;
use protocol::proc_identity::{boot_identity, group_has_members, liveness, Liveness};
use protocol::ws::{ClientMessage, HandoffResult, ServerMessage, StartSessionResult};
use rusqlite::{params, Connection, OptionalExtension, TransactionBehavior};

use crate::start_session::HandoffTarget;
use crate::state::Daemon;
use crate::store::{SessionRow, Store, WatchedHost};

pub(crate) const READ_ONLY: &str =
    "This run is read-only after a provider handoff. Open the current run.";
const STALE: &str = "The source, workspace, account or reviewed history changed. Preview it again.";
const BUSY: &str =
    "The source must be a hosted, quiet run with no outstanding work, mail, cards or terminal.";
const UNCERTAIN: &str =
    "The destination has not confirmed a safe outcome. No other writer was started.";
const TTL: Duration = Duration::from_secs(300);

#[derive(Debug, PartialEq, Eq, Clone)]
struct Workspace {
    cwd: String,
    dev: u64,
    ino: u64,
    checkout: Option<(PathBuf, String, String)>,
}

impl Workspace {
    async fn read(cwd: &str, git: Option<&str>) -> Result<Self> {
        let canonical = tokio::fs::canonicalize(cwd).await?;
        let meta = tokio::fs::metadata(&canonical).await?;
        ensure!(meta.is_dir(), "{STALE}");
        let real = canonical
            .to_str()
            .ok_or_else(|| anyhow::anyhow!("{STALE}"))?;
        let mut root = None;
        for parent in canonical.ancestors() {
            match tokio::fs::symlink_metadata(parent.join(".git")).await {
                Ok(_) => {
                    root = Some(parent);
                    break;
                }
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => return Err(e.into()),
            }
        }
        let checkout = if let Some(root) = root {
            let trees = crate::git::worktrees(real, git, Duration::from_secs(3))
                .await
                .ok_or_else(|| anyhow::anyhow!("Could not verify the current worktree."))?;
            let branch = trees
                .into_iter()
                .find(|tree| !tree.prunable && Path::new(&tree.path) == root)
                .and_then(|tree| tree.branch)
                .ok_or_else(|| anyhow::anyhow!("Use a worktree on a named branch."))?;
            let head = crate::git::ref_oid(real, git, "HEAD", Duration::from_secs(3))
                .await
                .ok_or_else(|| anyhow::anyhow!("The worktree's HEAD could not be verified."))?;
            Some((root.to_owned(), branch, head))
        } else {
            None
        };
        Ok(Self {
            cwd: real.to_owned(),
            dev: meta.dev(),
            ino: meta.ino(),
            checkout,
        })
    }
}

#[derive(Debug, PartialEq, Eq)]
struct Scope {
    uid: String,
    agent: AgentKind,
    model: String,
    source_account: Option<String>,
    account: Option<String>,
    workspace: Workspace,
    through: u64,
    epoch: u64,
    fingerprint: String,
}

struct Review {
    scope: Scope,
    connection: u64,
    created: Instant,
}

#[derive(Default)]
pub(crate) struct Reviews(Mutex<HashMap<String, Review>>);

impl Reviews {
    fn keep(&self, scope: Scope, connection: u64) -> Result<String> {
        let token = protocol::uid::uuid_v4()?;
        let mut all = self.0.lock().expect("handoff reviews lock");
        all.retain(|_, r| r.created.elapsed() < TTL && r.connection != connection);
        ensure!(all.len() < 128, "Too many outstanding handoff reviews.");
        all.insert(
            token.clone(),
            Review {
                scope,
                connection,
                created: Instant::now(),
            },
        );
        Ok(token)
    }

    fn take(&self, token: &str, connection: u64) -> Result<Scope> {
        let mut all = self.0.lock().expect("handoff reviews lock");
        ensure!(
            all.get(token)
                .is_some_and(|r| r.created.elapsed() < TTL && r.connection == connection),
            "This handoff review has expired. Preview it again."
        );
        Ok(all.remove(token).expect("checked review").scope)
    }
}

#[derive(Clone)]
pub(crate) struct Transfer {
    source: String,
    source_agent: AgentKind,
    target_agent: AgentKind,
    source_account: Option<String>,
    target_account: Option<String>,
    through: u64,
    epoch: u64,
    confirmation: String,
}

fn accounts_match(db: &Connection, t: &Transfer) -> Result<bool> {
    Ok(db.query_row(
        "SELECT EXISTS(SELECT 1 FROM run_hosts WHERE session_uid = ?1 AND account_id IS ?2 AND switching IS NULL)
           AND (SELECT account_id FROM account_selection WHERE agent = ?3) IS ?2
           AND (SELECT account_id FROM account_selection WHERE agent = ?4) IS ?5",
        params![t.source, t.source_account, t.source_agent.as_str(), t.target_agent.as_str(), t.target_account], |r| r.get(0))?)
}

fn eligible(db: &Connection, uid: &str) -> Result<bool> {
    Ok(db.query_row("SELECT NOT (
        EXISTS(SELECT 1 FROM provider_handoffs WHERE session_uid=?1)
        OR EXISTS(SELECT 1 FROM archived_runs WHERE session_uid=?1)
        OR EXISTS(SELECT 1 FROM handoff_aborted WHERE session_uid=?1)
        OR EXISTS(SELECT 1 FROM rewind_ops WHERE session_uid=?1 AND (state IN ('prepared','provider_rewound') OR edited_prompt IS NOT NULL))
        OR EXISTS(SELECT 1 FROM mail WHERE session_uid=?1 AND state IN ('waiting','offered'))
        OR EXISTS(SELECT 1 FROM mail_wake WHERE session_uid=?1 AND outstanding=1)
        OR EXISTS(SELECT 1 FROM pending_approvals WHERE session_uid=?1)
        OR EXISTS(SELECT 1 FROM codex_pending_approvals WHERE session_uid=?1)
        OR EXISTS(SELECT 1 FROM text_mutations WHERE session_uid=?1 AND status IN ('applying','indeterminate'))
        OR EXISTS(SELECT 1 FROM mutation_ledger WHERE session_uid=?1 AND status IN ('applying','indeterminate'))
        OR EXISTS(SELECT 1 FROM answer_claims WHERE session_uid=?1)
        OR EXISTS(SELECT 1 FROM started_sessions WHERE session_uid=?1 OR main_uid=?1)
    )", [uid], |r| r.get(0))?)
}

impl Transfer {
    pub(crate) fn record(&self, db: &Connection, target: &SessionRow) -> Result<()> {
        ensure!(
            target.agent == self.target_agent
                && accounts_match(db, self)?
                && eligible(db, &self.source)?,
            "{STALE}"
        );
        let same: bool = db.query_row(
            "SELECT EXISTS(SELECT 1 FROM all_sessions WHERE session_uid=?1 AND lifecycle='exited' AND agent=?2)
             AND (SELECT COALESCE(MAX(rewind_epoch),0) FROM session_rewind_cuts WHERE session_uid=?1)=?3
             AND NOT EXISTS(SELECT 1 FROM events WHERE session_uid=?1 AND seq>?4
                            AND NOT(kind='session_end' AND source='daemon'))",
            params![self.source, self.source_agent.as_str(), self.epoch, self.through], |r| r.get(0))?;
        ensure!(same, "{STALE}");
        db.execute("INSERT INTO provider_handoffs(session_uid,target_uid,source_through_seq,source_epoch,confirmation_hash)
            VALUES (?1,?2,?3,?4,?5)", params![self.source,target.session_uid,self.through,self.epoch,self.confirmation])?;
        Ok(())
    }

    fn pause(&self, store: &Store) -> Result<()> {
        let mut conn = store.write();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        ensure!(
            accounts_match(&tx, self)? && eligible(&tx, &self.source)?,
            "{STALE}"
        );
        let fresh: bool = tx.query_row("SELECT
            (SELECT COALESCE(MAX(seq),0) FROM events WHERE session_uid=?1)=?2 AND
            (SELECT COALESCE(MAX(rewind_epoch),0) FROM session_rewind_cuts WHERE session_uid=?1)=?3",
            params![self.source,self.through,self.epoch], |r| r.get(0))?;
        ensure!(fresh, "{STALE}");
        let table = match self.source_agent {
            AgentKind::Claude => "sessions",
            AgentKind::Codex => "codex_sessions",
            _ => anyhow::bail!("{BUSY}"),
        };
        ensure!(
            tx.execute(
                &format!(
                    "UPDATE {table} SET lifecycle='stopping',updated_at=?2
            WHERE session_uid=?1 AND lifecycle='live'"
                ),
                params![self.source, protocol::time::now_rfc3339()]
            )? == 1,
            "{STALE}"
        );
        tx.execute(
            "INSERT OR IGNORE INTO handoff_pauses VALUES (?1)",
            [&self.source],
        )?;
        tx.commit()?;
        Ok(())
    }
}

impl crate::db::Db {
    pub(crate) async fn handoff_parent(&self, uid: String) -> Result<Option<String>> {
        self.run(move |store| {
            Ok(store
                .read()
                .query_row(
                    "SELECT session_uid FROM provider_handoffs WHERE target_uid=?1",
                    [uid],
                    |r| r.get(0),
                )
                .optional()?)
        })
        .await
    }
}

impl Daemon {
    pub(crate) async fn handoff_fenced(&self, uid: &str) -> bool {
        let uid = uid.to_owned();
        self.db
            .run(move |store| {
                Ok(store.read().query_row(
                    "SELECT EXISTS(SELECT 1 FROM provider_handoffs WHERE session_uid=?1)
                 OR EXISTS(SELECT 1 FROM handoff_aborted WHERE session_uid=?1)",
                    [uid],
                    |row| row.get(0),
                )?)
            })
            .await
            .unwrap_or(true)
    }
}

fn gone(host: &WatchedHost) -> bool {
    matches!((host.boot, boot_identity()), (Some(a),Some(b)) if a != b)
        || liveness(&host.host) == Liveness::Gone && !group_has_members(host.host.pid)
}

async fn source(
    d: &Daemon,
    uid: &str,
    agent: &AgentKind,
) -> Result<(SessionRow, WatchedHost, Option<String>)> {
    let row =
        d.db.get_session(uid.into())
            .await?
            .ok_or_else(|| anyhow::anyhow!("This run no longer exists."))?;
    ensure!(
        matches!(
            (&row.agent, agent),
            (AgentKind::Claude, AgentKind::Codex) | (AgentKind::Codex, AgentKind::Claude)
        ),
        "Choose the other supported provider (Claude or Codex)."
    );
    let source_agent = row.agent.clone();
    let uid_owned = uid.to_owned();
    let account =
        d.db.run(move |store| {
            let current = store.run_account_id(&uid_owned)?;
            let eligible = eligible(&store.read(), &uid_owned)?;
            ensure!(
                eligible
                    && store.switch_state(&uid_owned)?.is_none()
                    && store.active_account(source_agent.as_str())?.map(|a| a.id) == current,
                "{BUSY}"
            );
            Ok(current)
        })
        .await?;
    ensure!(
        d.relaunch_from.get().is_some()
            && !d.terminals.has_shell(uid)
            && !d.has_pending_cards(uid).await
            && !d.replaying(uid).await,
        "{BUSY}"
    );
    let host =
        d.db.watched_host(uid.into())
            .await?
            .ok_or_else(|| anyhow::anyhow!("{BUSY}"))?;
    ensure!(host.host.pid > 1 && host.boot.is_some(), "{BUSY}");
    match row.lifecycle {
        Lifecycle::Live => {
            ensure!(
                liveness(&host.host) == Liveness::Alive
                    && host.boot == boot_identity()
                    && d.has_host_link(uid).await
                    && !tokio::time::timeout(Duration::from_secs(3), d.may_be_working(&row))
                        .await
                        .unwrap_or(true)
                    && d.db.certainly_quiet(uid.into(), String::new()).await?,
                "{BUSY}"
            );
        }
        Lifecycle::Exited => {
            let uid_owned = uid.to_owned();
            let paused: bool =
                d.db.run(move |store| {
                    Ok(store.read().query_row(
                        "SELECT EXISTS(SELECT 1 FROM handoff_pauses WHERE session_uid=?1)",
                        [uid_owned],
                        |r| r.get(0),
                    )?)
                })
                .await?;
            ensure!(
                paused && gone(&host) && !d.has_host_link(uid).await,
                "{BUSY}"
            );
        }
        _ => anyhow::bail!("{BUSY}"),
    }
    ensure!(
        match row.agent {
            AgentKind::Claude =>
                row.claude_session_id
                    .as_ref()
                    .is_some_and(|id| !id.is_empty())
                    && matches!(
                        d.db.hosted_link(uid.into())
                            .await?
                            .and_then(|link| link.start)
                            .and_then(|s| serde_json::from_str::<protocol::host::ToHost>(&s).ok()),
                        Some(protocol::host::ToHost::Start { options, .. }) if options.worktree.is_none()
                            || (options.cwd != row.cwd && Path::new(&row.cwd).is_absolute())
                    ),
            AgentKind::Codex => row
                .codex_thread_id
                .as_ref()
                .is_some_and(|id| !id.is_empty()),
            _ => false,
        },
        "The source has no confirmed native resume identity."
    );
    Ok((row, host, account))
}

async fn release_failed(d: &Daemon, uid: &str, target: &str) -> Result<bool> {
    if d.has_host_link(target).await
        || !matches!(d.db.get_session(target.into()).await?, Some(row) if row.lifecycle == Lifecycle::Failed)
    {
        return Ok(false);
    }
    if d.db
        .watched_host(target.into())
        .await?
        .is_some_and(|host| !gone(&host))
    {
        return Ok(false);
    }
    let (uid, target) = (uid.to_owned(), target.to_owned());
    d.db.run(move |store| {
        let mut conn = store.write();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        if tx.execute(
            "DELETE FROM provider_handoffs WHERE session_uid=?1 AND target_uid=?2 AND accepted=0
            AND EXISTS(SELECT 1 FROM all_sessions WHERE session_uid=?2 AND lifecycle='failed')",
            params![uid, target],
        )? != 1
        {
            return Ok(false);
        }
        tx.execute("INSERT INTO handoff_aborted VALUES(?1)", [&target])?;
        tx.execute("INSERT OR IGNORE INTO archived_runs VALUES(?1)", [&target])?;
        tx.commit()?;
        Ok(true)
    })
    .await
}

async fn outcome(d: &Daemon, uid: &str, target: &str) -> Result<HandoffResult> {
    let deadline = tokio::time::Instant::now() + crate::start_session::START_TIMEOUT;
    loop {
        let target_uid = target.to_owned();
        let state = d.db.run(move |store| Ok(store.read().query_row(
            "SELECT h.accepted, s.lifecycle FROM provider_handoffs h JOIN all_sessions s ON s.session_uid=h.target_uid
                WHERE h.target_uid=?1", [target_uid], |r| Ok((r.get::<_, bool>(0)?,r.get::<_,String>(1)?))).optional()?)).await?;
        match state
            .as_ref()
            .map(|(ack, lifecycle)| (*ack, lifecycle.as_str()))
        {
            Some((true, _)) => {
                return Ok(HandoffResult::Started {
                    session_uid: target.into(),
                })
            }
            Some((false, "starting")) if tokio::time::Instant::now() < deadline => {
                tokio::time::sleep(Duration::from_millis(100)).await
            }
            Some((false, "failed")) if release_failed(d, uid, target).await? => {
                anyhow::bail!("The destination failed and no longer runs. The brief may have reached it; nothing was resent. The source is available again.")
            }
            _ => anyhow::bail!("{UNCERTAIN}"),
        }
    }
}

type Confirmation<'a> = Option<(&'a str, &'a str)>;

async fn transact(
    d: &Arc<Daemon>,
    request: &str,
    uid: &str,
    agent: &AgentKind,
    model: &str,
    confirm: Confirmation<'_>,
    connection: u64,
) -> Result<HandoffResult> {
    ensure!(
        crate::state::is_a_plain_client_id(request)
            && crate::state::is_a_plain_client_id(uid)
            && !model.is_empty()
            && model.len() <= 256
            && !model.chars().any(char::is_control),
        "Invalid handoff request."
    );
    let mut confirmation = None;
    if let Some((token, brief)) = confirm {
        ensure!(
            token.len() == 36
                && !brief.trim().is_empty()
                && brief.len() <= protocol::ws::MAX_COMPOSE_BYTES
                && !brief.contains('\0'),
            "The first message must be nonempty text, at most 8192 bytes."
        );
        confirmation = Some(protocol::hash::sha256_hex(&serde_json::to_vec(&(
            request, uid, agent, model, token, brief,
        ))?));
    }
    let gate = d.session_control_gate(uid).await;
    let source_uid = uid.to_owned();
    let existing =
        d.db.run(move |store| {
            Ok(store
                .read()
                .query_row(
                    "SELECT target_uid,confirmation_hash FROM provider_handoffs
        WHERE session_uid=?1",
                    [source_uid],
                    |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)),
                )
                .optional()?)
        })
        .await?;
    if let Some((target, hash)) = existing {
        if confirmation.as_deref() == Some(&hash) {
            return outcome(d, uid, &target).await;
        }
        let _control = gate.clone().write_owned().await;
        ensure!(release_failed(d, uid, &target).await?, "{READ_ONLY}");
    }
    let reviewed = if let Some((token, _)) = confirm {
        let scope = d.handoff_reviews.take(token, connection)?;
        ensure!(
            scope.uid == uid && &scope.agent == agent && scope.model == model,
            "{STALE}"
        );
        Some(scope)
    } else {
        None
    };
    source(d, uid, agent).await?;
    let target = HandoffTarget::prepare(d, agent, model)
        .await
        .map_err(anyhow::Error::msg)?;
    let _control = gate.write_owned().await;
    let (row, host, source_account) = source(d, uid, agent).await?;
    let snapshot = crate::handoff_evidence::snapshot(d, uid).await?;
    let scope = Scope {
        uid: uid.into(),
        agent: agent.clone(),
        model: model.into(),
        account: target.account().map(str::to_owned),
        source_account,
        workspace: Workspace::read(&row.cwd, d.config.git_bin.as_deref()).await?,
        through: snapshot.through_seq,
        epoch: snapshot.epoch,
        fingerprint: snapshot.fingerprint,
    };
    let Some((_, brief)) = confirm else {
        let token = d.handoff_reviews.keep(scope, connection)?;
        return Ok(HandoffResult::Preview {
            token,
            brief: snapshot.brief,
            omitted: snapshot.omitted,
        });
    };
    ensure!(reviewed.as_ref() == Some(&scope), "{STALE}");
    let transfer = Transfer {
        source: uid.into(),
        source_agent: row.agent,
        target_agent: agent.clone(),
        source_account: scope.source_account,
        target_account: scope.account,
        through: scope.through,
        epoch: scope.epoch,
        confirmation: confirmation.expect("confirm hash"),
    };
    if row.lifecycle == Lifecycle::Live {
        let pause = transfer.clone();
        d.db.run(move |s| pause.pause(s)).await?;
        d.stop_through_link(uid).await;
        tokio::spawn(crate::claude_host::escalate_stop(d.clone(), uid.into()));
        let deadline = tokio::time::Instant::now() + Duration::from_secs(25);
        loop {
            if gone(&host)
                && !d.has_host_link(uid).await
                && d.db
                    .get_session(uid.into())
                    .await?
                    .is_some_and(|r| r.lifecycle == Lifecycle::Exited)
            {
                break;
            }
            ensure!(
                tokio::time::Instant::now() < deadline,
                "The source has not fully stopped. No target was started."
            );
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    }
    ensure!(
        gone(&host)
            && !d.terminals.has_shell(uid)
            && Workspace::read(&row.cwd, d.config.git_bin.as_deref()).await? == scope.workspace,
        "{STALE}"
    );
    let launched = target
        .launch(d, &scope.workspace.cwd, brief, transfer)
        .await;
    let source_uid = uid.to_owned();
    let child: Option<String> =
        d.db.run(move |store| {
            Ok(store
                .read()
                .query_row(
                    "SELECT target_uid FROM provider_handoffs WHERE session_uid=?1",
                    [source_uid],
                    |r| r.get(0),
                )
                .optional()?)
        })
        .await?;
    if let Some(child) = child {
        if matches!(launched, StartSessionResult::Started {ref session_uid,..} if session_uid!=&child)
        {
            anyhow::bail!("{UNCERTAIN}");
        }
        outcome(d, uid, &child).await
    } else {
        anyhow::bail!("No target run was admitted. The original run was not replaced.");
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::store::{DeleteOutcome, TempDb};
    use protocol::event::{EventKind, PendingEvent, SessionKey, Source};

    fn row(uid: &str, agent: AgentKind, lifecycle: Lifecycle) -> SessionRow {
        SessionRow {
            session_uid: uid.into(),
            session_id: uid.into(),
            cwd: "/tmp".into(),
            claude_session_id: Some("native-claude".into()),
            transcript_path: None,
            codex_thread_id: None,
            agent,
            lifecycle,
            created_at: "2026-01-01T00:00:00Z".into(),
            updated_at: "2026-01-01T00:00:00Z".into(),
        }
    }

    pub(crate) fn seed(store: &Store, source: AgentKind, lifecycle: Lifecycle) -> Transfer {
        let uid = protocol::uid::new().unwrap();
        store
            .begin_run(
                &row(&uid, source.clone(), lifecycle),
                &uid,
                Some("{}"),
                None,
            )
            .unwrap();
        Transfer {
            source: uid,
            source_agent: source.clone(),
            target_agent: if source == AgentKind::Claude {
                AgentKind::Codex
            } else {
                AgentKind::Claude
            },
            source_account: None,
            target_account: None,
            through: 0,
            epoch: 0,
            confirmation: "reviewed".into(),
        }
    }

    pub(crate) async fn reviewed_confirm(
        d: &Arc<Daemon>,
        source: AgentKind,
        cwd: &str,
        model: &str,
    ) -> ClientMessage {
        let uid = protocol::uid::new().unwrap();
        let agent = if source == AgentKind::Codex {
            AgentKind::Claude
        } else {
            AgentKind::Codex
        };
        let mut source_row = row(&uid, source.clone(), Lifecycle::Starting);
        source_row.cwd = cwd.into();
        let start = serde_json::json!({"type":"start","uuid":"initial","prompt":"one",
            "options":{"cwd":cwd,"claude_path":"/not-invoked","trust":"not_trusted","mail":{"command":"none","args":[]}}}).to_string();
        d.store
            .begin_run(&source_row, &uid, Some(&start), None)
            .unwrap();
        if source == AgentKind::Codex {
            assert!(d.store.record_hosted_thread(&uid, "native-source").unwrap());
        }
        d.store
            .record_host(
                &uid,
                &protocol::proc_identity::ProcessIdentity {
                    pid: 2147483640,
                    birth: protocol::proc_identity::BirthIdentity {
                        start_sec: 1,
                        start_usec: 0,
                    },
                },
                boot_identity(),
            )
            .unwrap();
        d.store.set_lifecycle(&uid, Lifecycle::Exited).unwrap();
        d.store
            .write()
            .execute("INSERT INTO handoff_pauses VALUES(?1)", [&uid])
            .unwrap();
        let result = answer(
            d,
            ClientMessage::PreviewHandoff {
                request_id: "review".into(),
                session_id: uid.clone(),
                agent: agent.clone(),
                model: model.into(),
            },
            7,
        )
        .await;
        let ServerMessage::HandoffResult {
            result: HandoffResult::Preview { token, .. },
            ..
        } = result
        else {
            panic!("Preview refused: {result:?}")
        };
        ClientMessage::ConfirmHandoff {
            request_id: "confirm".into(),
            session_id: uid,
            agent,
            model: model.into(),
            token,
            brief: "Edited line one.\nLine two: 42.".into(),
        }
    }

    fn child(store: &Store, transfer: &Transfer, uid: &str) -> Result<()> {
        store.begin_linked_run(
            &row(uid, transfer.target_agent.clone(), Lifecycle::Starting),
            uid,
            Some("{}"),
            None,
            Some(transfer),
        )?;
        Ok(())
    }

    fn daemon(store: Store) -> Arc<Daemon> {
        Daemon::new(
            Default::default(),
            Arc::new(store),
            Arc::new(crate::apns::LoggingPushSender::new()),
            crate::state::Endpoint {
                host: "localhost".into(),
                port: 0,
                tls: false,
            },
        )
    }

    #[test]
    fn two_independent_writers_can_admit_only_one_linked_child() {
        let path = TempDb::unique("handoff-fence");
        let store = Store::open(path.path()).unwrap();
        let transfer = seed(&store, AgentKind::Claude, Lifecycle::Exited);
        let left = Store::open(path.path()).unwrap();
        let right = Store::open(path.path()).unwrap();
        let start = std::sync::Barrier::new(2);
        let wins = std::thread::scope(|s| {
            let run = |db, uid| {
                start.wait();
                child(&db, &transfer, uid).is_ok()
            };
            let a = s.spawn(move || run(left, "left"));
            let b = s.spawn(move || run(right, "right"));
            [a.join().unwrap(), b.join().unwrap()]
                .into_iter()
                .filter(|won| *won)
                .count()
        });
        assert_eq!(wins, 1);
        let reopened = Store::open(path.path()).unwrap();
        assert_eq!(reopened.list_sessions().unwrap().len(), 2);
        assert!(reopened
            .set_lifecycle(&transfer.source, Lifecycle::Starting)
            .is_err());
        assert!(!reopened.relaunchable(&transfer.source).unwrap());
        assert!(matches!(
            reopened.delete_exited_session(&transfer.source).unwrap(),
            DeleteOutcome::NotExited { .. }
        ));
        assert!(reopened
            .prune_exited_sessions(&[], false)
            .unwrap()
            .is_empty());
    }

    #[test]
    fn admission_rechecks_events_epoch_account_and_request_namespace_before_spawn() {
        let path = TempDb::unique("handoff-cas");
        let store = Store::open(path.path()).unwrap();
        let t = seed(&store, AgentKind::Claude, Lifecycle::Exited);
        for altered in [
            Transfer {
                epoch: 1,
                ..t.clone()
            },
            Transfer {
                target_account: Some("unknown".into()),
                ..t.clone()
            },
        ] {
            assert!(child(&store, &altered, "candidate").is_err());
        }
        assert!(
            child(&store, &t, &t.source).is_err(),
            "a regular start ID cannot masquerade as handoff"
        );
        let event = PendingEvent::new(
            &SessionKey::new(&t.source, &t.source),
            EventKind::UserMessage,
            serde_json::json!({"text":"later"}),
            Source::Daemon,
        );
        store.append_event(&event).unwrap();
        assert!(child(&store, &t, "stale").is_err());
        assert_eq!(store.list_sessions().unwrap().len(), 1);
        assert!(store.handoff_edges().unwrap().is_empty());
    }

    #[tokio::test]
    async fn a_pause_recovers_after_restart_and_failed_target_cannot_resurrect() {
        let path = TempDb::unique("handoff-pause");
        let store = Store::open(path.path()).unwrap();
        let t = seed(&store, AgentKind::Claude, Lifecycle::Live);
        t.pause(&store).unwrap();
        drop(store);
        let store = Store::open(path.path()).unwrap();
        assert_eq!(
            store.get_session(&t.source).unwrap().unwrap().lifecycle,
            Lifecycle::Stopping
        );
        store.set_lifecycle(&t.source, Lifecycle::Exited).unwrap();
        assert!(store.relaunchable(&t.source).unwrap());
        child(&store, &t, "failed-target").unwrap();
        assert!(!store.relaunchable(&t.source).unwrap());
        store
            .set_lifecycle("failed-target", Lifecycle::Failed)
            .unwrap();
        drop(store);
        let d = daemon(Store::open(path.path()).unwrap());
        assert!(release_failed(&d, &t.source, "failed-target")
            .await
            .unwrap());
        assert!(d.handoff_fenced("failed-target").await);
        assert!(!d.handoff_fenced(&t.source).await);
        assert!(d.store.relaunchable(&t.source).unwrap());
    }

    #[tokio::test]
    async fn accepted_confirm_replays_after_exit_and_can_never_release_the_fence() {
        let path = TempDb::unique("handoff-replay");
        let store = Store::open(path.path()).unwrap();
        let mut t = seed(&store, AgentKind::Claude, Lifecycle::Exited);
        let token = protocol::uid::uuid_v4().unwrap();
        let brief = "edited exact text";
        t.confirmation = protocol::hash::sha256_hex(
            &serde_json::to_vec(&("id", &t.source, &t.target_agent, "model", &token, brief))
                .unwrap(),
        );
        child(&store, &t, "accepted").unwrap();
        store.set_lifecycle("accepted", Lifecycle::Live).unwrap();
        store.set_lifecycle("accepted", Lifecycle::Exited).unwrap();
        drop(store);
        let d = daemon(Store::open(path.path()).unwrap());
        let result = transact(
            &d,
            "id",
            &t.source,
            &t.target_agent,
            "model",
            Some((&token, brief)),
            102,
        )
        .await
        .unwrap();
        assert!(matches!(result,HandoffResult::Started {session_uid} if session_uid=="accepted"));
        assert!(transact(
            &d,
            "id",
            &t.source,
            &t.target_agent,
            "model",
            Some((&token, "altered")),
            102
        )
        .await
        .is_err());
        d.store
            .set_lifecycle("accepted", Lifecycle::Failed)
            .unwrap();
        assert!(!release_failed(&d, &t.source, "accepted").await.unwrap());
        assert!(d.handoff_fenced(&t.source).await);
        assert_eq!(d.store.list_sessions().unwrap().len(), 2);
    }
}

pub(crate) async fn answer(
    daemon: &Arc<Daemon>,
    message: ClientMessage,
    connection: u64,
) -> ServerMessage {
    let (request_id, session_id, agent, model, review) = match message {
        ClientMessage::PreviewHandoff {
            request_id,
            session_id,
            agent,
            model,
        } => (request_id, session_id, agent, model, None),
        ClientMessage::ConfirmHandoff {
            request_id,
            session_id,
            agent,
            model,
            token,
            brief,
        } => (request_id, session_id, agent, model, Some((token, brief))),
        _ => unreachable!("handoff dispatch"),
    };
    let result = transact(
        daemon,
        &request_id,
        &session_id,
        &agent,
        &model,
        review.as_ref().map(|(t, b)| (t.as_str(), b.as_str())),
        connection,
    )
    .await
    .unwrap_or_else(|err| HandoffResult::Refused {
        detail: err.to_string(),
    });
    ServerMessage::HandoffResult {
        request_id,
        session_id,
        result,
    }
}
