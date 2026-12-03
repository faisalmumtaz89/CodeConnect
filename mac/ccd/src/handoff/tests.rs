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
    let fingerprint = crate::handoff_evidence::read(store, &uid, None)
        .unwrap()
        .fingerprint;
    Transfer {
        fingerprint,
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
        receipt_uuid: protocol::uid::uuid_v4().unwrap(),
        brief_hash: protocol::hash::sha256_hex(b"edited exact text"),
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
    let mut process = tokio::process::Command::new("/bin/sleep")
        .arg("60")
        .process_group(0)
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    let pid = process.id().unwrap() as i32;
    let host = protocol::proc_identity::ProcessIdentity {
        pid,
        birth: protocol::proc_identity::read_birth_identity(pid).unwrap(),
    };
    d.store.record_host(&uid, &host, boot_identity()).unwrap();
    d.store.set_lifecycle(&uid, Lifecycle::Live).unwrap();
    let (stop, stopped) = tokio::sync::oneshot::channel::<()>();
    match source {
        AgentKind::Claude => {
            let (commands, mut rx) = tokio::sync::mpsc::unbounded_channel();
            d.host_link_attached(&uid, crate::state::HostLink::Claude(commands))
                .await;
            tokio::spawn(async move {
                if matches!(rx.recv().await, Some(protocol::host::ToHost::Stop { .. })) {
                    let _ = stop.send(());
                }
            });
        }
        AgentKind::Codex => {
            let (commands, mut rx) = tokio::sync::mpsc::unbounded_channel();
            let (answers, _rx) = crate::codex_host::answer_channel();
            d.host_link_attached(&uid, crate::state::HostLink::Codex(answers, commands))
                .await;
            tokio::spawn(async move {
                while let Some(cmd) = rx.recv().await {
                    match cmd {
                        crate::codex_host::LinkCommand::TurnRunning(reply) => {
                            let _ = reply.send(false);
                        }
                        crate::codex_host::LinkCommand::Stop => {
                            let _ = stop.send(());
                            break;
                        }
                        _ => panic!("unexpected source control"),
                    }
                }
            });
        }
        _ => unreachable!(),
    }
    let key = SessionKey::new(&uid, &uid);
    let begin = if source == AgentKind::Claude {
        EventKind::SessionStart
    } else {
        EventKind::UserMessage
    };
    for kind in [begin, EventKind::TurnComplete] {
        d.store
            .append_event(&PendingEvent::new(
                &key,
                kind,
                serde_json::json!({}),
                Source::Daemon,
            ))
            .unwrap();
    }
    let (run, owner) = (uid.clone(), Arc::clone(d));
    tokio::spawn(async move {
        if stopped.await.is_err() {
            return;
        }
        assert!(
            owner.store.handoff_edges().unwrap().is_empty(),
            "no target before stop"
        );
        assert_eq!(
            owner.store.get_session(&run).unwrap().unwrap().lifecycle,
            Lifecycle::Stopping
        );
        process.kill().await.unwrap();
        owner
            .end_hosted_run(
                &run,
                host,
                None,
                Lifecycle::Stopping,
                Lifecycle::Exited,
                crate::claude_host::stopped_end(),
            )
            .await
            .unwrap();
        owner.host_link_detached(&run).await;
    });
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

#[test]
fn multiple_reviews_are_independent_and_one_connection_cannot_displace_another() {
    let reviews = Reviews::default();
    let scope = |model: &str| Scope {
        uid: "source".into(),
        agent: AgentKind::Codex,
        model: model.into(),
        source_account: None,
        account: None,
        workspace: Workspace {
            cwd: "/tmp".into(),
            dev: 1,
            ino: 2,
            checkout: None,
        },
        through: 3,
        epoch: 0,
        fingerprint: "x".into(),
    };
    let first = reviews.keep(scope("first"), 10).unwrap();
    let second = reviews.keep(scope("second"), 10).unwrap();
    let peer = reviews.keep(scope("peer"), 11).unwrap();
    for _ in 2..32 {
        reviews.keep(scope("other"), 10).unwrap();
    }
    let take = |token: &str, connection, model: &str| {
        reviews.take(token, connection, "source", &AgentKind::Codex, model)
    };
    assert!(take(&second, 11, "second").is_err());
    assert!(take(&second, 10, "different-model").is_err());
    assert_eq!(take(&second, 10, "second").unwrap(), scope("second"));
    assert!(take(&second, 10, "second").is_err());
    reviews.keep(scope("replacement"), 10).unwrap();
    let newest = reviews.keep(scope("newest"), 10).unwrap();
    assert!(take(&first, 10, "first").is_err());
    for id in 12..15 {
        for _ in 0..32 {
            if reviews.keep(scope("parallel"), id).is_err() {
                break;
            }
        }
    }
    assert!(reviews.keep(scope("global limit"), 15).is_err());
    reviews.close_connection(10);
    assert!(take(&newest, 10, "newest").is_err());
    assert_eq!(take(&peer, 11, "peer").unwrap(), scope("peer"));
    assert!(reviews.keep(scope("fresh connection"), 15).is_ok());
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
    d.watch_hosted_runs().await;
    assert_eq!(
        outcome(&d, &t.source, "failed-target")
            .await
            .unwrap_err()
            .to_string(),
        ABORTED
    );
    assert!(d.handoff_fenced("failed-target").await);
    assert!(!d.handoff_fenced(&t.source).await);
    assert!(d.store.relaunchable(&t.source).unwrap());
    assert!(
        d.handoff_limits_start(&t.source).await,
        "no source process is running yet"
    );
    assert!(d
        .store
        .begin_claude_relaunch(&t.source, "{}", None)
        .unwrap());
    assert!(d
        .store
        .advance_lifecycle(&t.source, Lifecycle::Starting, Lifecycle::Live)
        .unwrap());
    assert!(!d.handoff_limits_start(&t.source).await);
    assert!(!d.handoff_fenced(&t.source).await);
    assert!(d.handoff_fenced("failed-target").await);
}

#[tokio::test]
async fn paused_handoff_recovery_waits_for_the_whole_recorded_group_and_repairs_old_failures() {
    use protocol::proc_identity::{read_birth_identity, ProcessIdentity};
    let path = TempDb::unique("handoff-recorded-death");
    let root = path.path().with_extension("root");
    let d = daemon(Store::open(path.path()).unwrap());
    d.relaunch_from
        .set((root.clone(), Err("no launcher".into())))
        .unwrap();
    let t = seed(&d.store, AgentKind::Claude, Lifecycle::Live);
    t.pause(&d.store).unwrap();
    let uid = &t.source;
    d.store.set_lifecycle(uid, Lifecycle::Exited).unwrap();
    assert!(d.store.begin_claude_relaunch(uid, "{}", None).unwrap());
    let mut leader = tokio::process::Command::new("/bin/sleep")
        .arg("60")
        .process_group(0)
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    let pid = leader.id().unwrap() as i32;
    let host = ProcessIdentity {
        pid,
        birth: read_birth_identity(pid).unwrap(),
    };
    let mut member = tokio::process::Command::new("/bin/sleep")
        .arg("60")
        .process_group(pid)
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    let today = boot_identity().unwrap();
    d.store.record_host(uid, &host, Some(today)).unwrap();
    leader.kill().await.unwrap();
    for _ in 0..2 {
        d.recover_hosted_runs(&root).await;
        d.watch_hosted_runs().await;
        assert!(!d.store.relaunchable(uid).unwrap());
        assert!(member.try_wait().unwrap().is_none());
    }
    d.store.set_lifecycle(uid, Lifecycle::Exited).unwrap();
    assert!(!d.store.relaunchable(uid).unwrap());
    assert!(!d.store.begin_claude_relaunch(uid, "{}", None).unwrap());
    assert_eq!(d.store.watched_host(uid).unwrap().unwrap().host, host);
    d.store.set_lifecycle(uid, Lifecycle::Starting).unwrap();
    member.kill().await.unwrap();
    d.watch_hosted_runs().await;
    assert!(d.store.relaunchable(uid).unwrap());
    let mut stranger = tokio::process::Command::new("/bin/sleep")
        .arg("60")
        .process_group(0)
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    let pid = stranger.id().unwrap() as i32;
    let actual = ProcessIdentity {
        pid,
        birth: read_birth_identity(pid).unwrap(),
    };
    let mut other = actual;
    other.birth.start_usec ^= 1;
    for (identity, boot) in [(actual, None), (other, Some(today))] {
        d.store.set_lifecycle(uid, Lifecycle::Failed).unwrap();
        d.store.record_host(uid, &identity, boot).unwrap();
        d.store
            .write()
            .execute(
                "UPDATE sessions SET updated_at='2000-01-01T00:00:00Z' WHERE session_uid=?1",
                [uid],
            )
            .unwrap();
        d.recover_hosted_runs(&root).await;
        d.watch_hosted_runs().await;
        assert!(!d.store.relaunchable(uid).unwrap());
        assert!(stranger.try_wait().unwrap().is_none());
    }
    let mut earlier = today;
    earlier.boot_sec ^= 1;
    d.store.record_host(uid, &actual, Some(earlier)).unwrap();
    d.recover_hosted_runs(&root).await;
    assert!(d.store.relaunchable(uid).unwrap());
    assert!(stranger.try_wait().unwrap().is_none());
    assert!(d.store.begin_claude_relaunch(uid, "{}", None).unwrap());
    d.store.set_lifecycle(uid, Lifecycle::Failed).unwrap();
    let dir = crate::claude_host::run_dir(&root, uid);
    protocol::fsperm::private_dir(&dir).unwrap();
    let claim = dir.join("host.json");
    assert!(std::process::Command::new("mkfifo")
        .arg(&claim)
        .status()
        .unwrap()
        .success());
    d.recover_hosted_runs(&root).await;
    assert!(!d.store.relaunchable(uid).unwrap());
    std::fs::remove_file(&claim).unwrap();
    protocol::fsperm::write_private(&claim, &[b'0'; 8192]).unwrap();
    d.recover_hosted_runs(&root).await;
    assert!(!d.store.relaunchable(uid).unwrap());
    protocol::fsperm::write_private(
        &claim,
        &serde_json::to_vec(&protocol::host::HostFile {
            protocol_version: 1,
            host_pid: pid,
        })
        .unwrap(),
    )
    .unwrap();
    d.recover_hosted_runs(&root).await;
    assert!(!d.store.relaunchable(uid).unwrap());
    stranger.kill().await.unwrap();
    d.watch_hosted_runs().await;
    assert!(d.store.relaunchable(uid).unwrap());
    assert!(d.store.begin_claude_relaunch(uid, "{}", None).unwrap());
    let mut hung = tokio::process::Command::new("/bin/sleep")
        .arg("60")
        .process_group(0)
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    let pid = hung.id().unwrap() as i32;
    d.store
        .record_host(
            uid,
            &ProcessIdentity {
                pid,
                birth: read_birth_identity(pid).unwrap(),
            },
            Some(today),
        )
        .unwrap();
    d.store
        .write()
        .execute(
            "UPDATE sessions SET updated_at='2000-01-01T00:00:00Z' WHERE session_uid=?1",
            [uid],
        )
        .unwrap();
    d.watch_hosted_runs().await;
    assert!(!d.store.relaunchable(uid).unwrap());
    tokio::time::timeout(Duration::from_secs(5), hung.wait())
        .await
        .unwrap()
        .unwrap();
    d.watch_hosted_runs().await;
    assert!(d.store.relaunchable(uid).unwrap());
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn archiving_a_childless_paused_handoff_retires_only_its_resume_entitlement() {
    for delete in [true, false] {
        let path = TempDb::unique("handoff-pause-archive");
        let store = Store::open(path.path()).unwrap();
        let transfer = seed(&store, AgentKind::Claude, Lifecycle::Live);
        transfer.pause(&store).unwrap();
        let uid = &transfer.source;
        store.set_lifecycle(uid, Lifecycle::Exited).unwrap();
        assert!(matches!(
            store.delete_exited_session(uid).unwrap(),
            DeleteOutcome::NotExited { .. }
        ));
        store
            .append_event(&PendingEvent::new(
                &SessionKey::new(uid, uid),
                EventKind::Notification,
                serde_json::json!({"notification_type":protocol::event::notice::ARCHIVED}),
                Source::Daemon,
            ))
            .unwrap();
        drop(store);
        let store = Store::open(path.path()).unwrap();
        assert!(!store.relaunchable(uid).unwrap());
        if delete {
            assert!(matches!(
                store.delete_exited_session(uid).unwrap(),
                DeleteOutcome::Deleted { .. }
            ));
        } else {
            assert_eq!(store.prune_exited_sessions(&[], false).unwrap().len(), 1);
        }
        assert!(store.get_session(uid).unwrap().is_none());
    }
}

#[tokio::test]
async fn preinit_end_requires_a_pending_destination_and_its_live_group_warrant() {
    use protocol::proc_identity::{read_birth_identity, ProcessIdentity};
    use protocol::ws::StopRunResult;
    let path = TempDb::unique("handoff-preinit-stop");
    let store = Store::open(path.path()).unwrap();
    let t = seed(&store, AgentKind::Claude, Lifecycle::Live);
    t.pause(&store).unwrap();
    store.set_lifecycle(&t.source, Lifecycle::Exited).unwrap();
    child(&store, &t, "destination").unwrap();
    store
        .begin_run(
            &row("ordinary", AgentKind::Codex, Lifecycle::Starting),
            "ordinary",
            None,
            None,
        )
        .unwrap();
    let d = daemon(store);
    assert!(matches!(
        d.stop_run(&t.source).await,
        StopRunResult::Refused { .. }
    ));
    assert!(matches!(
        d.stop_run("ordinary").await,
        StopRunResult::Refused { .. }
    ));
    assert!(matches!(
        d.stop_run("destination").await,
        StopRunResult::Refused { .. }
    ));
    let mut process = tokio::process::Command::new("/bin/sleep")
        .arg("60")
        .process_group(0)
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    let pid = process.id().unwrap() as i32;
    let identity = ProcessIdentity {
        pid,
        birth: read_birth_identity(pid).unwrap(),
    };
    d.store.record_host("destination", &identity, None).unwrap();
    assert!(matches!(
        d.stop_run("destination").await,
        StopRunResult::Refused { .. }
    ));
    let mut stale = identity;
    stale.birth.start_usec += 1;
    d.store
        .record_host("destination", &stale, boot_identity())
        .unwrap();
    assert!(matches!(
        d.stop_run("destination").await,
        StopRunResult::Refused { .. }
    ));
    assert!(process.try_wait().unwrap().is_none());
    d.store
        .record_host("destination", &identity, boot_identity())
        .unwrap();
    assert_eq!(d.stop_run("destination").await, StopRunResult::Stopping);
    assert!(
        start_write(&d, "destination").await.is_err(),
        "a delayed initialization cannot disclose a prompt after End"
    );
    tokio::time::timeout(Duration::from_secs(5), process.wait())
        .await
        .unwrap()
        .unwrap();
    tokio::time::timeout(Duration::from_secs(10), async {
        while d.handoff_fenced(&t.source).await {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap();
    assert!(d.handoff_fenced("destination").await);
    assert!(d.store.relaunchable(&t.source).unwrap());
    assert_eq!(
        d.store.get_session("ordinary").unwrap().unwrap().lifecycle,
        Lifecycle::Starting
    );
}

#[tokio::test]
async fn checkpoint_upgrade_distrusts_live_transitions_and_unwinds_only_dead_leaves() {
    let path = TempDb::unique("legacy-handoff-chain");
    let store = Store::open(path.path()).unwrap();
    for (id, agent, state) in [
        ("first", AgentKind::Claude, Lifecycle::Exited),
        ("second", AgentKind::Codex, Lifecycle::Exited),
        ("third", AgentKind::Claude, Lifecycle::Starting),
    ] {
        store
            .begin_run(&row(id, agent, state), id, Some("{}"), None)
            .unwrap();
    }
    store.write().execute_batch(
        "ALTER TABLE provider_handoffs DROP COLUMN receipt_uuid;
         ALTER TABLE provider_handoffs DROP COLUMN brief_hash;
         DROP VIEW handoff_closed_mailboxes;
         CREATE VIEW handoff_closed_mailboxes AS SELECT session_uid FROM handoff_pauses
           UNION ALL SELECT session_uid FROM provider_handoffs UNION ALL SELECT session_uid FROM handoff_aborted;
         DROP TRIGGER clear_claude_handoff_pause; DROP TRIGGER clear_codex_handoff_pause;
         CREATE TRIGGER clear_claude_handoff_pause AFTER UPDATE OF lifecycle ON sessions
           WHEN NEW.lifecycle='live' AND OLD.lifecycle='starting' BEGIN
           DELETE FROM handoff_pauses WHERE session_uid=NEW.session_uid;
           UPDATE provider_handoffs SET accepted=1 WHERE target_uid=NEW.session_uid; END;
         CREATE TRIGGER clear_codex_handoff_pause AFTER UPDATE OF lifecycle ON codex_sessions
           WHEN NEW.lifecycle='live' AND OLD.lifecycle='starting' BEGIN
           DELETE FROM handoff_pauses WHERE session_uid=NEW.session_uid;
           UPDATE provider_handoffs SET accepted=1 WHERE target_uid=NEW.session_uid; END;
         INSERT INTO provider_handoffs VALUES('first','second',0,0,'old',1),('second','third',0,0,'old',0);
         INSERT INTO handoff_pauses VALUES('first'),('second');"
    ).unwrap();
    drop(store);
    let d = daemon(Store::open(path.path()).unwrap());
    d.store.set_lifecycle("third", Lifecycle::Live).unwrap();
    assert!(CodexReceipt::pending(&d, "second").await.unwrap().is_none());
    assert_eq!(d.store.read().query_row(
        "SELECT COUNT(*) FROM provider_handoffs WHERE accepted=0 AND receipt_uuid IS NULL AND brief_hash IS NULL", [], |r| r.get::<_, i64>(0)).unwrap(), 2);
    assert!(d
        .store
        .read()
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM handoff_closed_mailboxes WHERE session_uid='third')",
            [],
            |r| r.get::<_, bool>(0)
        )
        .unwrap());
    reconcile(&d).await;
    for id in ["first", "second", "third"] {
        assert!(d.handoff_fenced(id).await);
    }
    drop(d);
    let d = daemon(Store::open(path.path()).unwrap());
    assert!(!release_failed(&d, "first", "second").await.unwrap());
    d.store.set_lifecycle("third", Lifecycle::Exited).unwrap();
    assert!(release_failed(&d, "second", "third").await.unwrap());
    assert!(release_failed(&d, "first", "second").await.unwrap());
    assert!(!d.handoff_fenced("first").await);
    assert!(d.handoff_fenced("second").await && d.handoff_fenced("third").await);
    assert_eq!(d.store.list_sessions().unwrap().len(), 3);
}

#[tokio::test]
async fn aborted_confirm_survives_target_prune_reopen_and_expires_without_resending() {
    let path = TempDb::unique("pruned-handoff-abort");
    let store = Store::open(path.path()).unwrap();
    let mut t = seed(&store, AgentKind::Claude, Lifecycle::Live);
    let token = protocol::uid::uuid_v4().unwrap();
    let brief = "private fixture text";
    t.confirmation = protocol::hash::sha256_hex(
        &serde_json::to_vec(&("id", &t.source, &t.target_agent, "model", &token, brief)).unwrap(),
    );
    t.pause(&store).unwrap();
    store.set_lifecycle(&t.source, Lifecycle::Exited).unwrap();
    child(&store, &t, "target").unwrap();
    store.set_lifecycle("target", Lifecycle::Failed).unwrap();
    let d = daemon(store);
    reconcile(&d).await;
    let removed = d.store.prune_exited_sessions(&[], false).unwrap();
    assert_eq!(removed.len(), 1);
    assert!(d.store.get_session("target").unwrap().is_none());
    assert_eq!(
        outcome(&d, &t.source, "target")
            .await
            .unwrap_err()
            .to_string(),
        ABORTED
    );
    drop(d);
    let d = daemon(Store::open(path.path()).unwrap());
    let replay = |text| {
        transact(
            &d,
            "id",
            &t.source,
            &t.target_agent,
            "model",
            Some((&token, text)),
            100,
        )
    };
    assert_eq!(replay(brief).await.unwrap_err().to_string(), ABORTED);
    assert_ne!(replay("different").await.unwrap_err().to_string(), ABORTED);
    assert_eq!(d.store.list_sessions().unwrap().len(), 1);
    d.store
        .write()
        .execute(
            "UPDATE handoff_abort_receipts SET expires_at=unixepoch()-1",
            [],
        )
        .unwrap();
    assert_ne!(replay(brief).await.unwrap_err().to_string(), ABORTED);
    reconcile(&d).await;
    assert_eq!(
        d.store
            .read()
            .query_row("SELECT COUNT(*) FROM handoff_abort_receipts", [], |r| r
                .get::<_, i64>(0))
            .unwrap(),
        0
    );
    assert!(d.store.handoff_edges().unwrap().is_empty());
    assert_eq!(d.store.list_sessions().unwrap().len(), 1);
}

#[tokio::test]
async fn a_missing_checkpoint_target_is_neither_a_receipt_nor_a_warrant_to_prune_the_source() {
    let path = TempDb::unique("missing-checkpoint-target");
    let store = Store::open(path.path()).unwrap();
    let t = seed(&store, AgentKind::Claude, Lifecycle::Exited);
    store
        .write()
        .execute_batch(
            "ALTER TABLE provider_handoffs DROP COLUMN receipt_uuid;
        ALTER TABLE provider_handoffs DROP COLUMN brief_hash;",
        )
        .unwrap();
    store.write().execute("INSERT INTO provider_handoffs(session_uid,target_uid,confirmation_hash,source_epoch,source_through_seq,accepted)
        VALUES(?1,'lost','legacy',0,0,1)",[&t.source]).unwrap();
    drop(store);
    let d = daemon(Store::open(path.path()).unwrap());
    reconcile(&d).await;
    assert!(d.handoff_fenced(&t.source).await);
    assert!(!release_failed(&d, &t.source, "lost").await.unwrap());
    assert_eq!(
        d.handoff_write_refusal(&t.source, true).await,
        Some(MISSING_TARGET)
    );
    assert_eq!(
        outcome(&d, &t.source, "lost")
            .await
            .unwrap_err()
            .to_string(),
        MISSING_TARGET
    );
    assert_eq!(
        transact(&d, "id", &t.source, &t.target_agent, "model", None, 2)
            .await
            .unwrap_err()
            .to_string(),
        MISSING_TARGET
    );
    assert!(matches!(
        d.store.delete_exited_session(&t.source).unwrap(),
        DeleteOutcome::NotExited { .. }
    ));
    assert!(d
        .store
        .prune_exited_sessions(&[], false)
        .unwrap()
        .is_empty());
    assert!(d
        .store
        .set_lifecycle(&t.source, Lifecycle::Starting)
        .is_err());
    assert_eq!(
        d.store.handoff_edges().unwrap(),
        vec![(t.source, "lost".into(), false)]
    );
}

#[tokio::test]
async fn accepted_confirm_replays_after_exit_and_can_never_release_the_fence() {
    let path = TempDb::unique("handoff-replay");
    let store = Store::open(path.path()).unwrap();
    let mut t = seed(&store, AgentKind::Claude, Lifecycle::Exited);
    let token = protocol::uid::uuid_v4().unwrap();
    let brief = "edited exact text";
    t.confirmation = protocol::hash::sha256_hex(
        &serde_json::to_vec(&("id", &t.source, &t.target_agent, "model", &token, brief)).unwrap(),
    );
    child(&store, &t, "accepted").unwrap();
    store.record_hosted_thread("accepted", "thread").unwrap();
    store.set_lifecycle("accepted", Lifecycle::Live).unwrap();
    let before = daemon(store);
    let receipt = CodexReceipt::pending(&before, "accepted")
        .await
        .unwrap()
        .unwrap();
    let item = |id: &str, text: &str| serde_json::json!({"type":"userMessage","clientId":id,"content":[{"type":"text","text":text}]});
    assert!(!receipt
        .accept(
            &before,
            "accepted",
            "wrong-thread",
            &item(&t.receipt_uuid, brief)
        )
        .await
        .unwrap());
    assert!(!receipt
        .accept(
            &before,
            "accepted",
            "thread",
            &item(&t.receipt_uuid, "wrong text")
        )
        .await
        .unwrap());
    assert!(!receipt
        .accept(&before, "accepted", "thread", &item("wrong-uuid", brief))
        .await
        .unwrap());
    assert!(before.handoff_fenced("accepted").await);
    assert!(receipt
        .accept(&before, "accepted", "thread", &item(&t.receipt_uuid, brief))
        .await
        .unwrap());
    before
        .store
        .set_lifecycle("accepted", Lifecycle::Exited)
        .unwrap();
    drop(before);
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
