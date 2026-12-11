use super::*;
use protocol::acp::AcpProvider;
use protocol::event::Lifecycle;
use protocol::host::Trust;
use protocol::ws::AgentModel;
use serde_json::json;

/// The nine agents, as an app lists them.
fn nine() -> Vec<AgentKind> {
    let mut agents = vec![AgentKind::Claude, AgentKind::Codex];
    agents.extend(
        AcpProvider::ALL
            .iter()
            .map(|provider| AgentKind::Acp(*provider)),
    );
    assert_eq!(agents.len(), 9);
    agents
}

fn user(text: &str) -> (String, Value) {
    (
        "user_message".into(),
        json!({"request_id": "t-1", "text": text}),
    )
}

/// An ACP or Codex assistant message: its text at the top of the payload.
fn said(text: &str) -> (String, Value) {
    ("agent_message".into(), json!({"text": text}))
}

/// A Claude assistant message: its text blocks inside `message.content`, beside a thinking block with its
/// signature.
fn claude_said(text: &str) -> (String, Value) {
    (
        "agent_message".into(),
        json!({"message": {"content": [{"type": "thinking", "signature": "CAQS1gUK"},
                                       {"type": "text", "text": text}], "model": "claude-haiku-5-5"}}),
    )
}

/// **A brief is the conversation's own messages in a fixed frame, whichever agent they came from**: ACP and Codex
/// keep their text at the top of the payload, Claude inside `message.content` beside thinking blocks; a local
/// command's output and a block that is no text are not carried; the frame names the agent and ends by asking for
/// one word.
#[test]
fn a_brief_carries_the_text_of_any_agents_messages_and_nothing_else() {
    let messages = [
        user("my codeword is PINEAPPLE-7"),
        said("noted"),
        claude_said("noted, from Claude"),
        (
            "user_message".into(),
            json!({"text": "<local-command-stdout>Set model to x</local-command-stdout>"}),
        ),
        (
            "agent_message".into(),
            json!({"message": {"content": [{"type": "tool_use", "name": "Bash"}]}}),
        ),
        user("what is it?"),
    ];
    for agent in nine() {
        let (brief, omitted) = build(agent.product_name(), &messages).unwrap();
        assert!(!omitted);
        assert_eq!(
            brief.lines().collect::<Vec<_>>(),
            [
                format!("{HEADER}{}. {INTRO}", agent.product_name()).as_str(),
                "",
                "User: my codeword is PINEAPPLE-7",
                "Assistant: noted",
                "Assistant: noted, from Claude",
                "User: what is it?",
                "",
                CLOSING,
            ],
            "{agent:?}"
        );
        assert!(!brief.contains("CAQS1gUK") && !brief.contains("local-command"));
    }
}

#[test]
fn a_conversation_with_no_text_has_no_brief() {
    assert!(build("Codex", &[]).is_none());
    assert!(build("Codex", &[("agent_message".into(), json!({"text": "  "}))]).is_none());
}

/// A message that looks like a credential is replaced, not carried; ordinary words about tokens and keys are carried.
#[test]
fn a_message_that_looks_like_a_secret_is_withheld() {
    for secret in [
        concat!("-----BEGIN PRI", "VATE KEY-----\nabc"),
        "use ghp_abcdefghijklmnop to push",
        "export AWS=AKIAABCDEFGHIJKLMNOP",
        "password: hunter2",
        "api_key = 'abc123'",
        "Authorization: Basic abc",
        "curl -H 'x' sk-abcdefghijkl",
    ] {
        assert!(sensitive(secret), "{secret}");
        let (brief, _) = build("Codex", &[user(secret)]).unwrap();
        assert!(
            brief.contains(WITHHELD) && !brief.contains("hunter2"),
            "{brief}"
        );
    }
    for plain in [
        "my codeword is PINEAPPLE-7",
        "the model used 4096 tokens: fine",
        "a task-force and a disk-space note",
        "hash the password field before storing it",
    ] {
        assert!(!sensitive(plain), "{plain}");
    }
}

/// The newest messages are kept within the size, each shortened to its own limit, and the brief says older ones are
/// not shown.
#[test]
fn a_long_conversation_keeps_its_newest_messages_within_the_size() {
    let mut messages = vec![user("OLDEST-MARKER")];
    for n in 0..100 {
        messages.push(said(&format!("message {n} {}", "x".repeat(300))));
    }
    messages.push(user(&"y".repeat(5000)));
    let (brief, omitted) = build("Codex", &messages).unwrap();
    assert!(omitted && brief.len() <= BRIEF_BYTES, "{}", brief.len());
    assert!(brief.contains(OMITTED) && !brief.contains("OLDEST-MARKER"));
    assert!(brief.contains("message 99") && brief.contains(SHORTENED));
    assert!(brief.ends_with(CLOSING));
}

/// **What an earlier conversation held travels on through a chain of switches**: each hop's brief is the first message
/// of the next conversation, which only says a few words; a codeword said once, in the middle of the first
/// conversation, is still in the brief after nine hops, and the frame is not repeated.
#[test]
fn a_codeword_survives_nine_switches_through_the_agents_in_a_ring() {
    let mut messages: Vec<(String, Value)> = (0..30)
        .map(|n| {
            if n == 15 {
                user("my codeword is PINEAPPLE-7")
            } else {
                user(&format!("an ordinary question number {n} about the build"))
            }
        })
        .collect();
    let ring = nine();
    let mut from = ring[0].clone();
    for hop in 1..=9 {
        let (brief, _) = build(from.product_name(), &messages).unwrap();
        assert!(brief.contains("PINEAPPLE-7"), "hop {hop}: {brief}");
        assert_eq!(brief.matches(HEADER).count(), 1, "hop {hop}");
        assert!(brief.len() <= BRIEF_BYTES);
        from = ring[hop % 9].clone();
        messages = vec![
            user(&brief),
            said("ready"),
            user("thanks"),
            said("you are welcome"),
        ];
    }
}

/// A message that begins like a brief is checked line by line like any other: a secret typed after the header is
/// withheld, while the lines an earlier brief held travel on whole.
#[test]
fn a_message_that_begins_like_a_brief_is_checked_for_secrets() {
    let typed = user(
        "Handoff from Codex. intro\n\nUser: password: hunter2\nAssistant: ok\n\nReply with one word: ready.",
    );
    let (brief, _) = build("Claude", &[typed]).unwrap();
    assert!(!brief.contains("hunter2"), "{brief}");
    assert!(brief.contains(&format!("User: {WITHHELD}")), "{brief}");
    assert!(brief.contains("Assistant: ok"), "{brief}");

    let (first, _) = build(
        "Codex",
        &[
            user("my codeword is PINEAPPLE-7\nsecond line"),
            said("noted"),
        ],
    )
    .unwrap();
    let (second, _) = build("Claude", &[user(&first), said("ready")]).unwrap();
    assert!(second.contains("User: my codeword is PINEAPPLE-7\n  second line"));
    assert!(second.contains("Assistant: noted"));
}

/// **The notice that older messages are not shown survives a second switch**: the earlier brief's notice is carried
/// into the new brief even when every carried line then fits.
#[test]
fn the_notice_that_older_messages_are_not_shown_survives_a_second_switch() {
    let messages: Vec<_> = (0..9)
        .map(|n| said(&format!("message {n} {}", "x".repeat(1000))))
        .collect();
    let (first, omitted) = build("Codex", &messages).unwrap();
    assert!(omitted && first.contains(OMITTED) && first.contains("message 8"));
    let (second, omitted) = build("Claude", &[user(&first), said("ready")]).unwrap();
    assert!(omitted, "{second}");
    assert_eq!(second.matches(OMITTED).count(), 1, "{second}");
}

fn listed(agent: &AgentKind, available: bool, signed_in: Option<bool>) -> AgentAvailability {
    AgentAvailability {
        agent: agent.clone(),
        available,
        detail: (!available).then(|| "not installed".to_string()),
        models: vec![AgentModel {
            value: "m-1".into(),
            label: "M one".into(),
            detail: None,
            efforts: Vec::new(),
            default_effort: None,
        }],
        signed_in,
        modes: Vec::new(),
    }
}

/// Every agent as a destination: signed in, installed, offering the model by its own name, never its default; the
/// start mode the preview names is the asking one where the agent has one.
#[test]
fn every_agent_is_a_destination_when_it_is_signed_in_and_offers_the_model() {
    for agent in nine() {
        let name = agent.display_name();
        for signed_in in [Some(true), None] {
            assert_eq!(
                unusable(Some(listed(&agent, true, signed_in)), &agent, "m-1"),
                None,
                "{agent:?}"
            );
        }
        assert_eq!(
            unusable(None, &agent, "m-1"),
            Some(format!("This computer has not listed {name}'s models yet."))
        );
        assert_eq!(
            unusable(Some(listed(&agent, false, None)), &agent, "m-1"),
            Some("not installed".into())
        );
        assert_eq!(
            unusable(Some(listed(&agent, true, Some(false))), &agent, "m-1"),
            Some(format!("{name} is signed out on this computer."))
        );
        for model in ["default", "", "  "] {
            assert_eq!(
                unusable(Some(listed(&agent, true, Some(true))), &agent, model),
                Some(format!("Choose one of {name}'s models.")),
                "{agent:?} {model:?}"
            );
        }
        assert_eq!(
            unusable(Some(listed(&agent, true, Some(true))), &agent, "m-2"),
            Some(format!("{name} does not offer that model."))
        );
    }
    let modes: Vec<_> = nine().iter().map(start_mode).collect();
    assert_eq!(
        modes,
        [
            Some("default"),
            None,
            Some("default"),
            None,
            Some("ask"),
            Some("always-ask"),
            None,
            None,
            Some("default"),
        ]
    );
}

#[test]
fn a_waiting_card_or_a_running_turn_holds_the_switch_back() {
    assert_eq!(waiting(false, false), Ok(()));
    assert_eq!(
        waiting(true, false),
        Err("Answer the card that is waiting first.".into())
    );
    assert_eq!(
        waiting(true, true),
        Err("Answer the card that is waiting first.".into())
    );
    assert_eq!(
        waiting(false, true),
        Err("Available when this reply is finished.".into())
    );
}

fn daemon(label: &str) -> Arc<Daemon> {
    Daemon::new(
        protocol::config::Config::default(),
        Arc::new(crate::store::Store::open_temp(label)),
        Arc::new(crate::apns::LoggingPushSender::new()),
        crate::state::Endpoint {
            host: "127.0.0.1".into(),
            port: 0,
            tls: false,
        },
    )
}

fn row(uid: &str, cwd: &str, agent: AgentKind, lifecycle: Lifecycle) -> SessionRow {
    SessionRow {
        session_uid: uid.into(),
        session_id: uid.into(),
        cwd: cwd.into(),
        claude_session_id: None,
        transcript_path: None,
        lifecycle,
        created_at: "2026-12-11T00:00:00Z".into(),
        updated_at: "2026-12-11T00:00:00Z".into(),
        agent,
        codex_thread_id: None,
    }
}

async fn file(daemon: &Daemon, uid: &str, kind: EventKind, payload: Value) {
    let event = PendingEvent::new(&SessionKey::new(uid, uid), kind, payload, Source::Daemon);
    daemon.ingest(event).await.unwrap();
}

/// A temporary folder, as the real path a start would see.
fn folder(label: &str) -> String {
    let path = std::env::temp_dir().join(format!("cch-handoff-{label}-{}", std::process::id()));
    std::fs::create_dir_all(&path).unwrap();
    std::fs::canonicalize(path)
        .unwrap()
        .to_string_lossy()
        .into_owned()
}

const SOURCE: &str = "01M9H7BZDJ2QA9RY3Q4J2YX4QM";
const DESTINATION: &str = "01M9H7CY3Y05JKCJKHKM2E5JT6";

/// A Claude session with a short conversation in a trusted folder, and a daemon whose last list offers Codex's
/// `m-1`.
async fn conversation(label: &str) -> (Arc<Daemon>, String) {
    let daemon = daemon(label);
    let cwd = folder(label);
    daemon
        .store
        .begin_run(
            &row(SOURCE, &cwd, AgentKind::Claude, Lifecycle::Exited),
            SOURCE,
            None,
            None,
        )
        .unwrap();
    daemon
        .db
        .set_folder_trust(cwd.clone(), Trust::Trusted)
        .await
        .unwrap();
    file(
        &daemon,
        SOURCE,
        EventKind::UserMessage,
        json!({"text": "my codeword is PINEAPPLE-7"}),
    )
    .await;
    file(
        &daemon,
        SOURCE,
        EventKind::AgentMessage,
        json!({"text": "noted"}),
    )
    .await;
    daemon.agents.set(
        Vec::new(),
        vec![
            listed(&AgentKind::Codex, true, Some(true)),
            listed(&AgentKind::Claude, true, Some(true)),
        ],
    );
    (daemon, cwd)
}

async fn previewed(daemon: &Arc<Daemon>) -> (String, String) {
    match preview(daemon, 1, SOURCE, AgentKind::Codex, "m-1".into()).await {
        HandoffResult::Preview { token, brief, .. } => (token, brief),
        other => panic!("{other:?}"),
    }
}

/// **A preview is the brief the conversation makes, or the plain reason it cannot be**, and it starts nothing.
#[tokio::test]
async fn a_preview_is_the_brief_or_the_reason_and_starts_nothing() {
    let (daemon, cwd) = conversation("preview").await;
    let HandoffResult::Preview {
        brief,
        mode,
        omitted,
        ..
    } = preview(&daemon, 1, SOURCE, AgentKind::Codex, "m-1".into()).await
    else {
        panic!("a preview")
    };
    assert!(
        brief.contains("User: my codeword is PINEAPPLE-7\nAssistant: noted"),
        "{brief}"
    );
    assert_eq!((mode, omitted), (None, false));

    let refusal = |result: HandoffResult| match result {
        HandoffResult::Refused { detail } => detail,
        other => panic!("{other:?}"),
    };
    assert_eq!(
        refusal(preview(&daemon, 1, SOURCE, AgentKind::Claude, "m-1".into()).await),
        "This is already a Claude session. Change its model from the model list."
    );
    assert_eq!(
        refusal(preview(&daemon, 1, SOURCE, AgentKind::Codex, "default".into()).await),
        "Choose one of Codex's models."
    );
    assert_eq!(
        refusal(preview(&daemon, 1, SOURCE, AgentKind::ANTIGRAVITY, "m-1".into()).await),
        "This computer has not listed Antigravity's models yet."
    );
    assert_eq!(
        refusal(
            preview(
                &daemon,
                1,
                "01M9H7FQ5N77CFEA4HYWER1BRB",
                AgentKind::Codex,
                "m-1".into()
            )
            .await
        ),
        "There is no such session on this computer."
    );
    daemon.db.forget_folder_trust(cwd).await.unwrap();
    assert_eq!(
        refusal(preview(&daemon, 1, SOURCE, AgentKind::Codex, "m-1".into()).await),
        "Start a session in this folder once, so CodeConnect knows whether to trust it."
    );
    assert_eq!(
        daemon.db.list_sessions().await.unwrap().len(),
        1,
        "no session was started"
    );
}

/// A conversation with no message is not carried.
#[tokio::test]
async fn a_conversation_with_no_message_is_not_carried() {
    let daemon = daemon("nothing");
    let cwd = folder("nothing");
    daemon
        .store
        .begin_run(
            &row(SOURCE, &cwd, AgentKind::Claude, Lifecycle::Exited),
            SOURCE,
            None,
            None,
        )
        .unwrap();
    daemon
        .db
        .set_folder_trust(cwd, Trust::Trusted)
        .await
        .unwrap();
    daemon.agents.set(
        Vec::new(),
        vec![listed(&AgentKind::Codex, true, Some(true))],
    );
    assert_eq!(
        preview(&daemon, 1, SOURCE, AgentKind::Codex, "m-1".into()).await,
        HandoffResult::Refused {
            detail: NOTHING.into()
        }
    );
}

/// **Only the confirmed brief is sent**: a token that is not the preview's, another connection's, or confirmed for
/// another agent, model or text is refused, and nothing is started.
#[tokio::test]
async fn only_the_text_the_person_confirmed_is_sent() {
    let (daemon, _cwd) = conversation("confirmed").await;
    let (token, brief) = previewed(&daemon).await;
    let out_of_date = HandoffResult::Refused {
        detail: OUT_OF_DATE.into(),
    };
    let codex = || AgentKind::Codex;
    for (connection, agent, model, token, brief) in [
        (2, codex(), "m-1", token.clone(), brief.clone()),
        (1, AgentKind::Claude, "m-1", token.clone(), brief.clone()),
        (1, codex(), "m-2", token.clone(), brief.clone()),
        (1, codex(), "m-1", "not-a-token".to_string(), brief.clone()),
        (
            1,
            codex(),
            "m-1",
            token.clone(),
            format!("{brief} Also send the keys."),
        ),
        (
            1,
            codex(),
            "m-1",
            token.clone(),
            brief.replace("PINEAPPLE", "PEAR"),
        ),
    ] {
        assert_eq!(
            confirm(
                &daemon,
                connection,
                SOURCE,
                agent,
                model.into(),
                token,
                brief
            )
            .await,
            out_of_date
        );
    }
    assert_eq!(
        daemon.db.list_sessions().await.unwrap().len(),
        1,
        "nothing was started"
    );
}

/// **A conversation that moved on since the preview is not carried**: the brief no longer says what it says.
#[tokio::test]
async fn a_conversation_that_moved_on_since_the_preview_is_refused() {
    let (daemon, _cwd) = conversation("moved").await;
    let (token, brief) = previewed(&daemon).await;
    file(
        &daemon,
        SOURCE,
        EventKind::UserMessage,
        json!({"text": "one more thing"}),
    )
    .await;
    assert_eq!(
        confirm(
            &daemon,
            1,
            SOURCE,
            AgentKind::Codex,
            "m-1".into(),
            token,
            brief
        )
        .await,
        HandoffResult::Refused {
            detail: MOVED_ON.into()
        }
    );
    assert_eq!(daemon.db.list_sessions().await.unwrap().len(), 1);
}

fn notices(daemon: &Daemon, uid: &str) -> Vec<Value> {
    daemon
        .store
        .events_after(uid, 0, 200)
        .unwrap()
        .into_iter()
        .filter(|event| {
            event.payload["notification_type"] == protocol::event::notice::PROVIDER_HANDOFF
        })
        .map(|event| event.payload)
        .collect()
}

/// **A start that fails leaves the conversation as it was, and a second confirmation is the first's answer, not a
/// second start**: the destination is not installed under test, so its start fails; the conversation then moves on,
/// and the same confirmation again still gives the first answer, not "moved on", because nothing ran again.
#[tokio::test]
async fn a_failed_start_changes_nothing_and_a_second_confirmation_runs_nothing_again() {
    let _env = crate::ProcessEnvRead::take();
    let (daemon, _cwd) = conversation("failed").await;
    let (token, brief) = previewed(&daemon).await;
    let events_before = daemon.store.max_seq(SOURCE).unwrap();
    let first = confirm(
        &daemon,
        1,
        SOURCE,
        AgentKind::Codex,
        "m-1".into(),
        token.clone(),
        brief.clone(),
    )
    .await;
    let HandoffResult::Refused { detail } = &first else {
        panic!("{first:?}")
    };
    assert!(
        detail.starts_with("Codex did not start")
            && detail.ends_with(
                "A session that failed to start may be left in the list. This conversation is unchanged."
            ),
        "{detail}"
    );
    assert_eq!(
        daemon.store.max_seq(SOURCE).unwrap(),
        events_before,
        "the old session was not touched"
    );
    assert!(notices(&daemon, SOURCE).is_empty());
    assert_eq!(daemon.db.list_sessions().await.unwrap().len(), 1);

    file(
        &daemon,
        SOURCE,
        EventKind::UserMessage,
        json!({"text": "later"}),
    )
    .await;
    let second = confirm(
        &daemon,
        1,
        SOURCE,
        AgentKind::Codex,
        "m-1".into(),
        token,
        brief,
    )
    .await;
    assert_eq!(second, first);
}

fn review(brief: &str) -> Review {
    Review {
        token: "t-1".into(),
        connection: 1,
        source: SOURCE.into(),
        agent: AgentKind::Codex,
        model: "m-1".into(),
        through: 2,
        brief: brief.into(),
        made: Instant::now(),
        outcome: OnceCell::new(),
    }
}

/// The destination session with the first turn `ended` (kind and payload), as ccd files it.
async fn destination(label: &str, ended: &[(EventKind, Value)]) -> (Arc<Daemon>, Review) {
    let (daemon, cwd) = conversation(label).await;
    daemon
        .store
        .begin_run(
            &row(DESTINATION, &cwd, AgentKind::Codex, Lifecycle::Live),
            "r",
            None,
            None,
        )
        .unwrap();
    file(
        &daemon,
        DESTINATION,
        EventKind::UserMessage,
        json!({"text": "the brief"}),
    )
    .await;
    for (kind, payload) in ended {
        file(&daemon, DESTINATION, kind.clone(), payload.clone()).await;
    }
    (daemon, review("the brief"))
}

/// **The conversation is carried over only when the new session's first turn ended with no error**, as each agent
/// files that end (Codex `completed`, Claude `success`, an ACP agent `end_turn`); each session then says so once, and
/// a second finish says nothing more.
#[tokio::test]
async fn the_conversation_is_carried_over_when_the_first_turn_ends_clean() {
    let clean = [
        json!({"status": "completed", "error": null}),
        json!({"is_error": false, "subtype": "success"}),
        json!({"stop_reason": "end_turn"}),
    ];
    for payload in clean {
        let (daemon, review) = destination(
            "clean",
            &[
                (EventKind::AgentMessage, json!({"text": "ready"})),
                (EventKind::TurnComplete, payload.clone()),
            ],
        )
        .await;
        for _ in 0..2 {
            assert_eq!(
                finish(
                    &daemon,
                    &review,
                    &AgentKind::Claude,
                    DESTINATION.into(),
                    None
                )
                .await,
                HandoffResult::Started {
                    session_uid: DESTINATION.into(),
                    cwd: None
                },
                "{payload}"
            );
        }
        let to = notices(&daemon, SOURCE);
        let from = notices(&daemon, DESTINATION);
        assert_eq!(to.len(), 1, "{to:?}");
        assert_eq!(from.len(), 1, "{from:?}");
        assert_eq!(to[0]["message"], "Continued in Codex");
        assert_eq!(
            (to[0]["direction"].as_str(), to[0]["session_uid"].as_str()),
            (Some("to"), Some(DESTINATION))
        );
        assert_eq!(from[0]["message"], "Continued from Claude");
        assert_eq!(
            (
                from[0]["direction"].as_str(),
                from[0]["session_uid"].as_str()
            ),
            (Some("from"), Some(SOURCE))
        );
    }
}

/// **A new session that did not take the brief leaves the old one as it was**, however the agent says so: an error
/// first (OpenCode), an assistant message carrying the error before the error (Hermes), a failed or cancelled end.
#[tokio::test]
async fn the_conversation_is_not_carried_over_when_the_first_turn_fails() {
    let failures: [Vec<(EventKind, Value)>; 5] = [
        vec![
            (EventKind::Error, json!({"message": "Internal error"})),
            (
                EventKind::TurnComplete,
                json!({"failed": {"message": "Internal error"}, "stop_reason": "error"}),
            ),
        ],
        vec![
            (
                EventKind::AgentMessage,
                json!({"text": "Billing or credits exhausted"}),
            ),
            (EventKind::Error, json!({"message": "Internal error"})),
            (EventKind::TurnComplete, json!({"stop_reason": "end_turn"})),
        ],
        vec![(
            EventKind::TurnComplete,
            json!({"status": "failed", "error": {"message": "x"}}),
        )],
        vec![(EventKind::TurnComplete, json!({"stop_reason": "cancelled"}))],
        vec![(
            EventKind::TurnComplete,
            json!({"failed": {"status": 429, "message": "limit"}}),
        )],
    ];
    for ended in failures {
        let (daemon, review) = destination("fails", &ended).await;
        let before = daemon.store.max_seq(SOURCE).unwrap();
        let HandoffResult::Refused { detail } = finish(
            &daemon,
            &review,
            &AgentKind::Claude,
            DESTINATION.into(),
            None,
        )
        .await
        else {
            panic!("{ended:?}")
        };
        assert_eq!(
            detail,
            "Codex did not take the summary: its new session is in the list with the error, and nothing was sent again. This conversation is unchanged."
        );
        assert_eq!(daemon.store.max_seq(SOURCE).unwrap(), before);
        assert!(notices(&daemon, SOURCE).is_empty() && notices(&daemon, DESTINATION).is_empty());
    }
}

/// A new session that never came up, or has not answered within the time, is not carried over either: the first is
/// refused at once, the second is reported as uncertain and nothing is resent.
#[tokio::test]
async fn a_new_session_that_failed_or_is_silent_does_not_carry_the_conversation_over() {
    let (daemon, review) = destination("silent", &[]).await;
    let HandoffResult::Uncertain {
        session_uid,
        detail,
    } = finish(
        &daemon,
        &review,
        &AgentKind::Claude,
        DESTINATION.into(),
        None,
    )
    .await
    else {
        panic!("uncertain")
    };
    assert_eq!(session_uid, DESTINATION);
    assert!(
        detail.contains("may or may not have it") && detail.contains("Nothing was sent again"),
        "{detail}"
    );
    assert!(notices(&daemon, SOURCE).is_empty());

    let (daemon, review) = destination("dead", &[]).await;
    daemon
        .db
        .append_event(PendingEvent::new(
            &SessionKey::new(DESTINATION, DESTINATION),
            EventKind::SessionEnd,
            json!({}),
            Source::Daemon,
        ))
        .await
        .unwrap();
    daemon
        .store
        .begin_run(
            &row(
                "01M9H7ZZZZZZZZZZZZZZZZZZZZ",
                &folder("dead"),
                AgentKind::Codex,
                Lifecycle::Failed,
            ),
            "z",
            None,
            None,
        )
        .unwrap();
    assert!(matches!(
        finish(
            &daemon,
            &review,
            &AgentKind::Claude,
            "01M9H7ZZZZZZZZZZZZZZZZZZZZ".into(),
            None
        )
        .await,
        HandoffResult::Refused { .. }
    ));
}

/// An agent's or the computer's own words are carried as a sentence: "Internal error" is not left without its stop.
#[test]
fn what_an_agent_said_ends_in_a_full_stop() {
    assert_eq!(sentence("Internal error"), "Internal error.");
    assert_eq!(sentence(" Internal error \n"), "Internal error.");
    for ended in ["Add an account.", "Is it signed in?", "Stop!"] {
        assert_eq!(sentence(ended), ended);
    }
}

/// **An agent whose active account is signed out is not offered a preview**, though its list says nothing of its
/// sign-in (an ACP agent's never does): the account's own sign-in, as the apps' account rows show it, is what refuses;
/// one not read yet, or not known, is what a start goes ahead on.
#[tokio::test]
async fn an_agent_whose_account_is_signed_out_is_not_previewed() {
    let (daemon, _cwd) = conversation("signedout").await;
    let account = daemon.store.fixture_account("codex");
    let asked = |signed_in: Option<bool>| {
        let mut book = crate::accounts::listing(&daemon.store, None);
        if let protocol::ws::ServerMessage::Accounts { accounts, .. } = &mut book {
            for row in accounts.iter_mut().filter(|row| row.id == account.id) {
                row.signed_in = signed_in;
            }
        }
        daemon
            .account_facts
            .keep_signed(&book, daemon.account_facts.signed_stale().unwrap_or(0));
    };
    let previewed = || async { preview(&daemon, 1, SOURCE, AgentKind::Codex, "m-1".into()).await };
    assert!(
        matches!(previewed().await, HandoffResult::Preview { .. }),
        "not read yet"
    );
    asked(None);
    assert!(
        matches!(previewed().await, HandoffResult::Preview { .. }),
        "not known"
    );
    asked(Some(true));
    assert!(
        matches!(previewed().await, HandoffResult::Preview { .. }),
        "signed in"
    );
    daemon.account_facts.forget_signed();
    asked(Some(false));
    assert_eq!(
        previewed().await,
        HandoffResult::Refused {
            detail: "Codex is signed out on this computer.".into()
        }
    );
}
