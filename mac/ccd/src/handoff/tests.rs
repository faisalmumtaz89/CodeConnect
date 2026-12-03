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
