use super::*;
use protocol::ws::{ClientMessage, ComposeResult, SandboxReach};
use std::fs;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;

async fn reach(r: &Rig, target: &SandboxReach) {
    let (tx, _) = tokio::sync::mpsc::unbounded_channel();
    let message = ClientMessage::SandboxReach(target.clone());
    crate::moves::handle(&r.daemon, &message, &tx).await;
    assert!(r.daemon.remote_run(&target.session_uid));
}

async fn setup(version: &str) -> (Rig, impl Drop, SandboxReach) {
    let mut r = rig();
    let bin = stand_in(&r, "exec /bin/sleep 45");
    let script = fs::read_to_string(&bin).unwrap();
    fs::write(bin, script.replace("0.167.0", "0.179.0")).unwrap();
    let exec = r.root.join("sandbox-codex");
    fs::write(
        &exec,
        format!(
            r#"#!/bin/sh
if [ "$1" = --version ]; then echo codex-cli {version}; exit; fi
[ "$*" = 'exec-server --listen stdio' ] || exit 1
while read -r message; do
    case "$message" in
    *drop*) exit 1 ;;
    *run*) echo executed >> calls; sleep 30 & pid=$!; echo "$pid" > server ;;
    *clean*) kill "$pid"; wait "$pid" 2>/dev/null ;;
    esac
    echo "$message"
done
"#
        ),
    )
    .unwrap();
    fs::set_permissions(&exec, fs::Permissions::from_mode(0o700)).unwrap();
    let (server, target) = crate::ws_server::tests::tool_sandbox(&exec, &r.project).await;
    r.daemon = relauncher(&r);
    reach(&r, &target).await;
    (r, server, target)
}

async fn connect(r: &Rig, n: usize) -> (Socket, Value) {
    let mut ws = accept_launch(r, n).await;
    let add = asked(&mut ws, "environment/add").await;
    assert_eq!(add["params"]["environmentId"], "sbx");
    answer(&mut ws, &add, json!({})).await;
    (ws, add["params"].clone())
}

async fn thread(ws: &mut Socket, r: &Rig, resume: bool, proof: bool) -> (String, String) {
    let e = json!([{"environmentId":"sbx","cwd":r.project}]);
    let frames = frames_of(LIVE_FRAMES);
    let id = frames[17]["params"]["threadId"].as_str().unwrap();
    let turn = frames[17]["params"]["turnId"].as_str().unwrap();
    let skills = asked(ws, "skills/list").await;
    answer(ws, &skills, json!({"data":[]})).await;
    let call = next_frame(ws).await.unwrap();
    let method = if resume {
        "thread/resume"
    } else {
        "thread/start"
    };
    assert_eq!(call["method"], method);
    let p = &call["params"];
    assert_eq!(p["approvalPolicy"], "never");
    assert_eq!(p["sandbox"], "danger-full-access");
    assert_eq!(
        p["config"]["mcp_servers.codeconnect"]["command"],
        CODECONNECT
    );
    let local = json!([{"environmentId":"local"}, e[0]]);
    let settings = json!({"id":id,"turns":[],"environments": if proof {&e}else{&local}});
    assert_eq!(p["environments"], e);
    if resume {
        assert_eq!(p["threadId"], id);
        let old = json!({"id":id,"turns":[],"environments":local});
        answer(ws, &call, json!({"thread":old})).await;
        let update = next_frame(ws).await.unwrap();
        assert_eq!(update["method"], "thread/settings/update");
        assert_eq!(update["params"]["environments"], e);
        answer(ws, &update, json!({})).await;
        let read = next_frame(ws).await.unwrap();
        assert_eq!(read["method"], "thread/read");
        assert_eq!(read["params"]["threadId"], id);
        answer(ws, &read, json!({"thread":settings})).await;
    } else {
        answer(ws, &call, json!({"thread":settings})).await;
    }
    (id.into(), turn.into())
}

async fn tools(add: &Value) -> tokio_tungstenite::WebSocketStream<tokio::net::TcpStream> {
    let url = add["execServerUrl"].as_str().unwrap();
    let mut req = url.into_client_request().unwrap();
    let token = add["authBearerToken"].as_str().unwrap();
    req.headers_mut()
        .insert("Authorization", format!("Bearer {token}").parse().unwrap());
    let tcp = tokio::net::TcpStream::connect(req.uri().authority().unwrap().as_str())
        .await
        .unwrap();
    tokio_tungstenite::client_async(req, tcp).await.unwrap().0
}

#[tokio::test]
async fn remote_codex_refuses_different_versions() {
    let _env = crate::ProcessEnvRead::take();
    let (r, _server, target) = setup("0.178.0").await;
    let reply = said_now(&r.daemon, &target.session_uid, "wrong").await;
    assert!(
        matches!(&reply, ComposeResult::Rejected { reason } if reason.contains("0.179.0")),
        "{reply:?}"
    );
    assert_eq!(launches(&r), 0);
}

#[tokio::test]
async fn remote_codex_proves_each_launch_including_mail() {
    let _env = crate::ProcessEnvRead::take();
    let (mut r, _server, target) = setup("0.179.0").await;
    let uid = target.session_uid.as_str();
    for (n, proof) in [(1, false), (2, true), (3, false), (4, true)] {
        let sent = if n < 4 {
            Some(saying(&r.daemon, uid, &format!("msg-{n}"), "hello"))
        } else {
            r.daemon = relauncher(&r);
            mail_kept_for(&r, uid, "waiting");
            r.daemon.wake_if_due(uid).await;
            assert_eq!(launches(&r), 3);
            reach(&r, &target).await;
            None
        };
        let (mut ws, _) = connect(&r, n).await;
        let (_, turn) = thread(&mut ws, &r, n > 2, proof).await;
        if !proof {
            let calls = until_closed(ws).await;
            assert!(calls.is_empty(), "{calls:?}");
            assert!(matches!(
                sent.unwrap().await.unwrap(),
                ComposeResult::Rejected { .. }
            ));
            let pid = r.daemon.store.watched_host(uid).unwrap().unwrap().host.pid;
            assert!(group_ends(pid).await);
            continue;
        }
        let call = next_frame(&mut ws).await.unwrap();
        assert_eq!(call["method"], "turn/start");
        assert_eq!(call["params"]["environments"][0]["environmentId"], "sbx");
        if n == 4 {
            assert_eq!(call["params"]["input"][0]["text"], crate::mail::nudge());
        }
        answer(&mut ws, &call, json!({"turn":{"id":turn}})).await;
        if let Some(sent) = sent {
            assert!(matches!(sent.await.unwrap(), ComposeResult::Started { .. }));
            app_server_ended(&r, uid, ws).await;
            r.daemon = relauncher(&r);
            r.daemon
                .recover_codex_runs(&r.root, Ok(CODECONNECT.into()))
                .await;
            assert!(matches!(
                said_now(&r.daemon, uid, "no-reach").await,
                ComposeResult::Rejected { .. }
            ));
            assert_eq!(launches(&r), 2);
            reach(&r, &target).await;
        } else {
            let pid = r.daemon.store.watched_host(uid).unwrap().unwrap().host.pid;
            r.daemon = relauncher(&r);
            r.daemon
                .recover_codex_runs(&r.root, Ok(CODECONNECT.into()))
                .await;
            assert!(group_ends(pid).await);
            drop(ws);
            assert_eq!(launches(&r), 4);
        }
    }
    assert!(!Path::new(&r.project).join("calls").exists());
}

#[tokio::test]
async fn remote_codex_approves_only_the_sandbox_and_cleans_its_terminals() {
    let _env = crate::ProcessEnvRead::take();
    let (r, _server, target) = setup("0.179.0").await;
    let uid = target.session_uid.as_str();
    let sent = saying(&r.daemon, uid, "first", "hello");
    let (mut ws, add) = connect(&r, 1).await;
    let (id, turn) = thread(&mut ws, &r, false, true).await;
    let mut pipe = tools(&add).await;
    pipe.send(Message::text("drop")).await.unwrap();
    assert!(!matches!(pipe.next().await, Some(Ok(Message::Text(_)))));
    let mut pipe = tools(&add).await;
    let call = asked(&mut ws, "turn/start").await;
    answer(&mut ws, &call, json!({"turn":{"id":turn}})).await;
    assert!(matches!(sent.await.unwrap(), ComposeResult::Started { .. }));
    turn_begun(&r.daemon, uid, &mut ws, &id, &turn).await;
    let mut ask = frames_of(LIVE_FRAMES)[17].clone();
    tell(&mut ws, &ask).await;
    assert!(next_frame(&mut ws).await.unwrap().get("error").is_some());
    ask["params"]["environmentId"] = json!("sbx");
    tell(&mut ws, &ask).await;
    let cards = cards_of(&r.daemon, uid, 1).await;
    let decision = answering(&r.daemon, uid, &cards[0], "accept");
    let response = next_frame(&mut ws).await.unwrap();
    assert_eq!(response["result"]["decision"], "accept");
    tell(&mut ws, &resolved(&json!(id), &ask["id"])).await;
    assert!(matches!(
        decision.await.unwrap(),
        protocol::ws::AnswerResult::Applied { .. }
    ));
    pipe.send(Message::text("run")).await.unwrap();
    assert_eq!(pipe.next().await.unwrap().unwrap(), Message::text("run"));
    let pid = fs::read_to_string(Path::new(&r.project).join("server"))
        .unwrap()
        .trim()
        .parse::<i32>()
        .unwrap();
    let stop = stopping(&r.daemon, uid, "stop", &turn);
    let interrupt = asked(&mut ws, "turn/interrupt").await;
    answer(&mut ws, &interrupt, json!({})).await;
    let clean = asked(&mut ws, "thread/backgroundTerminals/clean").await;
    assert_eq!(clean["params"]["threadId"], id);
    pipe.send(Message::text("clean")).await.unwrap();
    assert_eq!(pipe.next().await.unwrap().unwrap(), Message::text("clean"));
    answer(&mut ws, &clean, json!({})).await;
    tell(&mut ws, &its_turn_ended("interrupted")).await;
    assert!(matches!(
        stop.await.unwrap(),
        protocol::ws::InterruptResult::Aborted { .. }
    ));
    assert!(protocol::proc_identity::exited(pid));
    assert_eq!(
        fs::read_to_string(Path::new(&r.project).join("calls")).unwrap(),
        "executed\n"
    );
    app_server_ended(&r, uid, ws).await;
}
