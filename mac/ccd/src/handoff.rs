//! Provider transition: preview is read-only; confirmation is bound to that connection's reviewed
//! snapshot. Under the source control gate, a live→stopping transaction keeps a native-resume
//! pause first. Until a child row exists, a crash leaves only the original run, resumable once
//! its process group ends. Admitting the target inserts its host row AND retires the source in
//! one transaction before spawning. Only the matching native receipt acknowledges delivery. An
//! uncertain admission is never retried automatically; only a failed, gone, never-acknowledged
//! child can be retired to release the source again.
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::{ensure, Context, Result};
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
pub(crate) const PENDING_DESTINATION: &str =
    "This destination hasn't confirmed the handoff yet. Wait for confirmation before sending.";
const STALE: &str = "The source, workspace, account or reviewed history changed. Preview it again.";
const BUSY: &str =
    "The source must be a hosted, quiet run with no outstanding work, mail, cards or terminal.";
const UNCERTAIN: &str =
    "The destination has not confirmed a safe outcome. No other writer was started.";
const ABORTED: &str = "This attempt ended and released its source. The brief may have reached the destination; nothing was resent. Check the current run before continuing.";
const MISSING_TARGET: &str = "The destination record is missing. CodeConnect cannot verify that its process stopped. The original remains read-only; do not resend the brief.";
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
    token: String,
    scope: Scope,
    connection: u64,
    created: Instant,
}

#[derive(Default)]
pub(crate) struct Reviews {
    previews: Mutex<Vec<Review>>,
    confirming: Mutex<std::collections::HashSet<String>>,
}

struct Confirming<'a> {
    reviews: &'a Reviews,
    uid: &'a str,
}

impl Drop for Confirming<'_> {
    fn drop(&mut self) {
        self.reviews
            .confirming
            .lock()
            .expect("confirmations lock")
            .remove(self.uid);
    }
}

impl Reviews {
    fn begin_confirm<'a>(&'a self, uid: &'a str) -> Result<Confirming<'a>> {
        let mut active = self.confirming.lock().expect("confirmations lock");
        ensure!(!active.contains(uid), "A provider switch is already in progress for this run. Wait for its result; do not resend the brief.");
        ensure!(
            active.len() < 128,
            "Too many provider switches are in progress."
        );
        active.insert(uid.to_owned());
        Ok(Confirming { reviews: self, uid })
    }
    fn keep(&self, scope: Scope, connection: u64) -> Result<String> {
        let token = protocol::uid::uuid_v4()?;
        let mut all = self.previews.lock().expect("handoff reviews lock");
        all.retain(|r| r.created.elapsed() < TTL);
        let mut owned = all
            .iter()
            .enumerate()
            .filter(|(_, r)| r.connection == connection);
        if let Some((first, _)) = owned.next() {
            if owned.count() >= 31 {
                all.remove(first);
            }
        }
        ensure!(all.len() < 128, "Too many outstanding handoff reviews.");
        all.push(Review {
            token: token.clone(),
            scope,
            connection,
            created: Instant::now(),
        });
        Ok(token)
    }

    pub(crate) fn close_connection(&self, connection: u64) {
        self.previews
            .lock()
            .expect("handoff reviews lock")
            .retain(|review| review.connection != connection);
    }

    fn take(
        &self,
        token: &str,
        connection: u64,
        uid: &str,
        agent: &AgentKind,
        model: &str,
    ) -> Result<Scope> {
        let mut all = self.previews.lock().expect("handoff reviews lock");
        let index = all
            .iter()
            .position(|r| {
                r.token == token && r.created.elapsed() < TTL && r.connection == connection
            })
            .context("This handoff review has expired. Preview it again.")?;
        let scope = &all[index].scope;
        ensure!(
            scope.uid == uid && &scope.agent == agent && scope.model == model,
            "{STALE}"
        );
        Ok(all.remove(index).scope)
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
    fingerprint: String,
    pub(crate) receipt_uuid: String,
    brief_hash: String,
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
        OR EXISTS(SELECT 1 FROM provider_handoffs WHERE target_uid=?1 AND accepted=0)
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
    pub(crate) fn launch_id(&self) -> String {
        format!("provider-handoff:{}", self.receipt_uuid)
    }

    pub(crate) fn record(
        &self,
        db: &Connection,
        target: &SessionRow,
        start: Option<&str>,
    ) -> Result<()> {
        ensure!(
            target.agent == self.target_agent
                && accounts_match(db, self)?
                && eligible(db, &self.source)?
                && crate::handoff_evidence::matches_review(
                    db,
                    &self.source,
                    self.through,
                    &self.fingerprint
                )?,
            "{STALE}"
        );
        let same: bool = db.query_row(
            "SELECT EXISTS(SELECT 1 FROM all_sessions WHERE session_uid=?1 AND lifecycle='exited' AND agent=?2)
             AND (SELECT COALESCE(MAX(rewind_epoch),0) FROM session_rewind_cuts WHERE session_uid=?1)=?3
             AND NOT EXISTS(SELECT 1 FROM events WHERE session_uid=?1 AND seq>?4
                            AND NOT(kind='session_end' AND source='daemon'))",
            params![self.source, self.source_agent.as_str(), self.epoch, self.through], |r| r.get(0))?;
        ensure!(same, "{STALE}");
        let receipt = if target.agent == AgentKind::Claude {
            let Some(protocol::host::ToHost::Start { uuid, .. }) =
                start.map(serde_json::from_str).transpose()?
            else {
                anyhow::bail!("Missing Claude handoff delivery identity.");
            };
            ensure!(
                uuid == self.receipt_uuid,
                "Unexpected initial message identity."
            );
            uuid
        } else {
            self.receipt_uuid.clone()
        };
        db.execute("INSERT INTO provider_handoffs(session_uid,target_uid,source_through_seq,source_epoch,confirmation_hash,receipt_uuid,brief_hash)
            VALUES (?1,?2,?3,?4,?5,?6,?7)", params![self.source,target.session_uid,self.through,self.epoch,self.confirmation,receipt,self.brief_hash])?;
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

pub(crate) struct CodexReceipt {
    uuid: String,
    digest: String,
}

impl CodexReceipt {
    pub(crate) async fn pending(d: &Daemon, uid: &str) -> Result<Option<Self>> {
        let uid = uid.to_owned();
        d.db.run(move |store| {
            Ok(store
                .read()
                .query_row(
                    "SELECT receipt_uuid,brief_hash FROM provider_handoffs
            WHERE target_uid=?1 AND accepted=0 AND receipt_uuid IS NOT NULL AND brief_hash IS NOT NULL",
                    [uid],
                    |r| {
                        Ok(Self {
                            uuid: r.get(0)?,
                            digest: r.get(1)?,
                        })
                    },
                )
                .optional()?)
        })
        .await
    }

    pub(crate) async fn accept(
        &self,
        d: &Daemon,
        uid: &str,
        thread: &str,
        item: &serde_json::Value,
    ) -> Result<bool> {
        if item["type"] != "userMessage" || item["clientId"].as_str() != Some(&self.uuid) {
            return Ok(false);
        }
        let Some([part]) = item["content"].as_array().map(Vec::as_slice) else {
            return Ok(false);
        };
        let Some(text) = part["text"].as_str() else {
            return Ok(false);
        };
        if part["type"] != "text"
            || text.len() > protocol::ws::MAX_COMPOSE_BYTES
            || protocol::hash::sha256_hex(text.as_bytes()) != self.digest
        {
            return Ok(false);
        }
        let (uid, thread, uuid) = (uid.to_owned(), thread.to_owned(), self.uuid.clone());
        d.db.run(move |s| {
            Ok(s.write().execute(
                "UPDATE provider_handoffs SET accepted=1 WHERE target_uid=?1
            AND receipt_uuid=?2 AND accepted=0 AND EXISTS(SELECT 1 FROM codex_sessions
            WHERE session_uid=?1 AND codex_thread_id=?3 AND lifecycle='live')",
                params![uid, uuid, thread],
            )? == 1)
        })
        .await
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
    pub(crate) async fn handoff_limits_start(&self, uid: &str) -> bool {
        let uid = uid.to_owned();
        self.db
            .run(move |store| {
                Ok(store.read().query_row(
                    "SELECT EXISTS(
            SELECT 1 FROM provider_handoffs WHERE session_uid=?1 OR target_uid=?1
            UNION ALL SELECT 1 FROM handoff_aborted WHERE session_uid=?1
            UNION ALL SELECT 1 FROM handoff_pauses WHERE session_uid=?1)",
                    [uid],
                    |r| r.get(0),
                )?)
            })
            .await
            .unwrap_or(true)
    }

    pub(crate) async fn handoff_fenced(&self, uid: &str) -> bool {
        self.handoff_write_refusal(uid, true).await.is_some()
    }

    pub(crate) async fn handoff_write_refusal(
        &self,
        uid: &str,
        include_pending_target: bool,
    ) -> Option<&'static str> {
        let uid = uid.to_owned();
        self.db
            .run(move |store| {
                Ok(store.read().query_row(
                    "SELECT CASE WHEN EXISTS(SELECT 1 FROM provider_handoffs h WHERE h.session_uid=?1
                         AND h.accepted=0 AND NOT EXISTS(SELECT 1 FROM all_sessions s WHERE s.session_uid=h.target_uid))
                 THEN 3 WHEN EXISTS(SELECT 1 FROM provider_handoffs WHERE session_uid=?1)
                 OR EXISTS(SELECT 1 FROM handoff_aborted WHERE session_uid=?1)
                 THEN 1 WHEN ?2 AND EXISTS(SELECT 1 FROM provider_handoffs WHERE target_uid=?1 AND accepted=0)
                 THEN 2 ELSE 0 END",
                    params![uid,include_pending_target],
                    |row| Ok(match row.get::<_, i64>(0)? {
                        0 => None,
                        2 => Some(PENDING_DESTINATION),
                        3 => Some(MISSING_TARGET),
                        _ => Some(READ_ONLY),
                    }),
                )?)
            })
            .await
            .unwrap_or(Some(READ_ONLY))
    }
}

pub(crate) async fn start_write(
    d: &Daemon,
    uid: &str,
) -> Result<tokio::sync::OwnedMutexGuard<()>, String> {
    let guard = d.registration_gate(uid).await.lock_owned().await;
    if matches!(d.db.hosted_link(uid.into()).await, Ok(Some(link)) if link.lifecycle == Lifecycle::Starting)
    {
        Ok(guard)
    } else {
        Err("The run is no longer starting. No initial message was sent.".into())
    }
}

pub(crate) async fn stop_pending_start(d: &Arc<Daemon>, uid: &str) -> protocol::ws::StopRunResult {
    use protocol::proc_identity::{group_warrant, GroupWarrant};
    use protocol::ws::StopRunResult;
    let refuse = |reason: &str| StopRunResult::Refused {
        reason: reason.into(),
    };
    let _guard = d.registration_gate(uid).await.lock_owned().await;
    if !matches!(d.db.handoff_parent(uid.into()).await, Ok(Some(_))) {
        return refuse("It is still starting; end it once it has started.");
    }
    let Ok(Some(watch)) = d.db.watched_host(uid.into()).await else {
        return refuse(
            "The destination's process has not been recorded yet. Try End again shortly.",
        );
    };
    let Some(boot) = watch.boot.filter(|b| {
        watch.host.pid > 1
            && liveness(&watch.host) == Liveness::Alive
            && group_warrant(&watch.host, *b) == GroupWarrant::Warranted
    }) else {
        return refuse(
            "The destination's process identity could not be verified. Nothing was signalled.",
        );
    };
    let owner = watch.host;
    let target = uid.to_owned();
    let claimed =
        d.db.run(move |store| {
            let mut conn = store.write();
            let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
            let can_stop: bool = tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM provider_handoffs h
            JOIN run_hosts r ON r.session_uid=h.target_uid
            WHERE h.target_uid=?1 AND h.accepted=0 AND r.host_pid=?2 AND r.host_start_sec=?3
              AND r.host_start_usec=?4 AND r.boot_sec=?5 AND r.boot_usec=?6)",
                params![
                    target,
                    owner.pid,
                    owner.birth.start_sec,
                    owner.birth.start_usec,
                    boot.boot_sec,
                    boot.boot_usec
                ],
                |r| r.get(0),
            )?;
            if !can_stop {
                return Ok(false);
            }
            let mut changed = 0;
            for table in ["sessions", "codex_sessions"] {
                changed += tx.execute(
                    &format!(
                        "UPDATE {table} SET lifecycle='stopping', updated_at=?2
                WHERE session_uid=?1 AND lifecycle='starting'"
                    ),
                    params![target, protocol::time::now_rfc3339()],
                )?;
            }
            ensure!(changed <= 1, "Duplicate run identity.");
            tx.commit()?;
            Ok(changed == 1)
        })
        .await;
    if !matches!(claimed, Ok(true)) {
        return refuse("The destination changed before it could be stopped. Refresh the run.");
    }
    d.stop_through_link(uid).await;
    let (d, uid) = (Arc::clone(d), uid.to_owned());
    tokio::spawn(async move {
        let _ = crate::claude_host::stop_group(owner, boot).await;
        crate::claude_host::end_if_host_gone(&d, &uid).await;
        reconcile(&d).await;
    });
    StopRunResult::Stopping
}

pub(crate) fn gone(host: &WatchedHost) -> bool {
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
        || !matches!(d.db.get_session(target.into()).await?, Some(row) if matches!(row.lifecycle,Lifecycle::Failed|Lifecycle::Exited))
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
        let hash: Option<String> = tx.query_row(
            "DELETE FROM provider_handoffs WHERE session_uid=?1 AND target_uid=?2 AND accepted=0
            AND NOT EXISTS(SELECT 1 FROM provider_handoffs WHERE session_uid=?2)
            AND EXISTS(SELECT 1 FROM run_hosts WHERE session_uid=?2)
            AND EXISTS(SELECT 1 FROM all_sessions WHERE session_uid=?2 AND lifecycle IN ('failed','exited'))
            RETURNING confirmation_hash",
            params![uid, target], |r| r.get(0),
        ).optional()?;
        let Some(hash) = hash else {
            return Ok(false);
        };
        tx.execute("DELETE FROM handoff_abort_receipts WHERE expires_at<=unixepoch()", [])?;
        tx.execute("INSERT INTO handoff_abort_receipts(target_uid,confirmation_hash,expires_at)
            VALUES(?1,?2,unixepoch()+86400)", params![target,hash])?;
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
            "SELECT h.accepted, COALESCE(s.lifecycle,'missing') FROM provider_handoffs h LEFT JOIN all_sessions s ON s.session_uid=h.target_uid
                WHERE h.target_uid=?1 UNION ALL SELECT 0,'aborted' FROM handoff_aborted WHERE session_uid=?1
                UNION ALL SELECT 0,'aborted' FROM handoff_abort_receipts WHERE target_uid=?1 AND expires_at>unixepoch()",
                [target_uid], |r| Ok((r.get::<_, bool>(0)?,r.get::<_,String>(1)?))).optional()?)).await?;
        match state
            .as_ref()
            .map(|(ack, lifecycle)| (*ack, lifecycle.as_str()))
        {
            Some((_, "missing")) => anyhow::bail!("{MISSING_TARGET}"),
            Some((true, _)) => {
                return Ok(HandoffResult::Started {
                    session_uid: target.into(),
                })
            }
            Some((false, "starting" | "live" | "stopping"))
                if tokio::time::Instant::now() < deadline =>
            {
                tokio::time::sleep(Duration::from_millis(100)).await
            }
            Some((false, "aborted")) => anyhow::bail!("{ABORTED}"),
            Some((false, "failed" | "exited")) => {
                if release_failed(d, uid, target).await? {
                    anyhow::bail!("{ABORTED}");
                }
                ensure!(tokio::time::Instant::now() < deadline, "{UNCERTAIN}");
                tokio::time::sleep(Duration::from_millis(200)).await;
            }
            _ => anyhow::bail!("{UNCERTAIN}"),
        }
    }
}

pub(crate) async fn reconcile(d: &Daemon) {
    let ended = d.db.run(|store| {
        store.write().execute("DELETE FROM handoff_abort_receipts WHERE expires_at<=unixepoch()", [])?;
        let db = store.read();
        let mut stmt = db.prepare("SELECT h.session_uid,h.target_uid FROM provider_handoffs h
            JOIN all_sessions s ON s.session_uid=h.target_uid WHERE h.accepted=0 AND s.lifecycle IN ('failed','exited')")?;
        let pairs=stmt.query_map([], |r| Ok((r.get::<_,String>(0)?, r.get::<_,String>(1)?)))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(pairs)
    }).await;
    if let Ok(pairs) = ended {
        for (source, child) in pairs {
            let _ = release_failed(d, &source, &child).await;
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
    let _confirming = confirm
        .map(|_| d.handoff_reviews.begin_confirm(uid))
        .transpose()?;
    let gate = d.session_control_gate(uid).await;
    let source_uid = uid.to_owned();
    let replay_hash = confirmation.clone();
    let existing =
        d.db.run(move |store| {
            Ok(store
                .read()
                .query_row(
                    "SELECT target_uid,confirmation_hash,1 AS aborted,0 AS missing FROM handoff_abort_receipts
                        WHERE confirmation_hash=?2 AND expires_at>unixepoch()
                     UNION ALL SELECT target_uid,confirmation_hash,0,
                         NOT EXISTS(SELECT 1 FROM all_sessions s WHERE s.session_uid=h.target_uid)
                         FROM provider_handoffs h WHERE h.session_uid=?1
                     ORDER BY aborted DESC LIMIT 1",
                    params![source_uid,replay_hash],
                    |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_,bool>(2)?,r.get::<_,bool>(3)?)),
                )
                .optional()?)
        })
        .await?;
    if let Some((target, hash, aborted, missing)) = existing {
        ensure!(!aborted, "{ABORTED}");
        ensure!(!missing, "{MISSING_TARGET}");
        if confirmation.as_deref() == Some(&hash) {
            return outcome(d, uid, &target).await;
        }
        let _control = gate.clone().write_owned().await;
        ensure!(release_failed(d, uid, &target).await?, "{READ_ONLY}");
    }
    let reviewed = if let Some((token, _)) = confirm {
        Some(
            d.handoff_reviews
                .take(token, connection, uid, agent, model)?,
        )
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
        fingerprint: scope.fingerprint,
        receipt_uuid: protocol::uid::uuid_v4()?,
        brief_hash: protocol::hash::sha256_hex(brief.as_bytes()),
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
    let launch_hash = transfer.confirmation.clone();
    let launched = target
        .launch(d, &scope.workspace.cwd, brief, transfer)
        .await;
    let source_uid = uid.to_owned();
    let child: Option<String> =
        d.db.run(move |store| {
            Ok(store
                .read()
                .query_row(
                    "SELECT target_uid FROM provider_handoffs WHERE session_uid=?1 AND confirmation_hash=?2
                       UNION ALL SELECT target_uid FROM handoff_abort_receipts
                        WHERE confirmation_hash=?2 AND expires_at>unixepoch()",
                    params![source_uid, launch_hash],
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
    } else if let StartSessionResult::Started { session_uid, .. } = launched {
        outcome(d, uid, &session_uid).await
    } else {
        anyhow::bail!("The switch did not complete. If a target was launched, it may have received the brief. Nothing was resent.");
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

#[cfg(test)]
pub(crate) mod tests;
