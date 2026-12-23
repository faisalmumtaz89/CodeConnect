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

async fn setup(computer: &str, version: &str) -> (Rig, impl Drop, SandboxReach) {
    let (r, server, target) = pair(computer, version).await;
    let name = Path::new(&r.project).file_name().unwrap().to_str().unwrap();
    crate::ws_server::tests::ended_workspace(
        &r.daemon,
        &target.session_uid,
        target.agent.clone(),
        name,
    );
    reach(&r, &target).await;
    (r, server, target)
}

async fn pair(computer: &str, version: &str) -> (Rig, impl Drop, SandboxReach) {
    let mut r = rig();
    let bin = stand_in(&r, "exec /bin/sleep 45");
    let script = fs::read_to_string(&bin).unwrap();
    fs::write(bin, script.replace("0.167.0", computer)).unwrap();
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
async fn remote_codex_refuses_old_computer() {
    let _env = crate::ProcessEnvRead::take();
    let (r, _server, target) = setup("0.178.0", "0.179.0").await;
    let reply = said_now(&r.daemon, &target.session_uid, "wrong").await;
    assert!(
        matches!(&reply, ComposeResult::Rejected { reason } if reason.contains("0.179.0") && reason.contains("Update Codex")),
        "{reply:?}"
    );
    assert_eq!(launches(&r), 0);
}

fn with_npm(test: &str) -> Option<std::path::PathBuf> {
    let Some(folder) = std::env::var_os("TEST_NPM_DIR") else {
        let dir = tempfile::tempdir().unwrap();
        let bin = dir.path().join("npm");
        fs::write(
            &bin,
            r#"#!/bin/sh
echo "$@" >> "$TEST_NPM_DIR/calls"
if [ -f "$TEST_NPM_DIR/delay" ]; then
    while [ -d "$TEST_NPM_DIR" ] && [ ! -f "$TEST_NPM_DIR/ready" ]; do sleep 0.05; done
fi
while [ "$1" != "--prefix" ]; do [ "$#" -gt 0 ] || exit 1; shift; done
mkdir -p "$2/node_modules/.bin"
cp "$TEST_NPM_DIR/copy" "$2/node_modules/.bin/codex"
"#,
        )
        .unwrap();
        fs::set_permissions(&bin, fs::Permissions::from_mode(0o700)).unwrap();
        let status = crate::spawn::spawn_std(
            std::process::Command::new(std::env::current_exe().unwrap())
                .arg(test)
                .arg("--nocapture")
                .env("PATH", format!("{}:/usr/bin:/bin", dir.path().display()))
                .env("TEST_NPM_DIR", dir.path())
                .env("CODECONNECT_HOME", dir.path().join("cc")),
        )
        .unwrap()
        .wait()
        .unwrap();
        assert!(status.success());
        return None;
    };
    Some(folder.into())
}

#[tokio::test]
async fn remote_codex_matches_newer_versions_and_reuses_the_install() {
    let _env = crate::ProcessEnvRead::take();
    let Some(dir) = with_npm("remote_codex_matches_newer_versions_and_reuses_the_install") else {
        return;
    };
    let (r, _server, target) = setup("0.180.1", "0.179.0").await;
    let uid = &target.session_uid;
    for bad in [
        "0.178.0",
        "0.180.1 --global",
        "01.2.3",
        "+1.2.3",
        "0.180.1/../",
        "1.2.3-beta",
    ] {
        let helper = protocol::ws::ToolHelper::CodexExecServer {
            version: bad.into(),
        };
        assert!(r.daemon.tool_stream(uid, helper).await.is_err(), "{bad}");
    }
    assert!(!dir.join("calls").exists());
    let no_copy = said_now(&r.daemon, uid, "unavailable").await;
    assert!(
        matches!(&no_copy, ComposeResult::Rejected { reason } if reason.contains("sandbox") && reason.contains("install")),
        "{no_copy:?}"
    );
    assert_eq!(launches(&r), 0);
    fs::copy(r.root.join("sandbox-codex"), dir.join("copy")).unwrap();
    let wrong = said_now(&r.daemon, uid, "wrong package").await;
    assert!(matches!(wrong, ComposeResult::Rejected { .. }));
    assert_eq!(launches(&r), 0);
    let script = fs::read_to_string(r.root.join("sandbox-codex")).unwrap();
    fs::write(dir.join("copy"), script.replace("0.179.0", "0.180.1")).unwrap();
    fs::set_permissions(dir.join("copy"), fs::Permissions::from_mode(0o700)).unwrap();
    let mut sent = saying(&r.daemon, uid, "retry", "hello");
    let (mut ws, add) = tokio::select! {
        result = &mut sent => panic!("retry did not launch: {result:?}"),
        pair = connect(&r, 1) => pair,
    };
    let (_, turn) = thread(&mut ws, &r, false, true).await;
    let call = asked(&mut ws, "turn/start").await;
    answer(&mut ws, &call, json!({"turn":{"id":turn}})).await;
    assert!(matches!(sent.await.unwrap(), ComposeResult::Started { .. }));
    for _ in 0..2 {
        let mut pipe = tools(&add).await;
        pipe.send(Message::text("hello")).await.unwrap();
        assert_eq!(pipe.next().await.unwrap().unwrap(), Message::text("hello"));
    }
    let calls = fs::read_to_string(dir.join("calls")).unwrap();
    assert_eq!(calls.lines().count(), 3, "{calls}");
    assert!(calls.lines().all(|l| l.contains("@openai/codex@0.180.1")));
    app_server_ended(&r, uid, ws).await;
}

#[tokio::test]
async fn remote_codex_proves_each_launch_including_mail() {
    let _env = crate::ProcessEnvRead::take();
    let (mut r, _server, target) = setup("0.179.0", "0.179.0").await;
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
async fn remote_codex_interrupt_preserves_servers_until_session_stop() {
    let _env = crate::ProcessEnvRead::take();
    let (r, _server, target) = setup("0.179.0", "0.179.0").await;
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
    tell(&mut ws, &its_turn_ended("interrupted")).await;
    tokio::select! {
        result = stop => assert!(matches!(result.unwrap(), protocol::ws::InterruptResult::Aborted { .. })),
        call = next_frame(&mut ws) => panic!("unexpected request on interrupt: {call:?}"),
    }
    assert!(!protocol::proc_identity::exited(pid));
    assert_eq!(
        r.daemon.stop_run(uid).await,
        protocol::ws::StopRunResult::Stopping
    );
    let clean = asked(&mut ws, "thread/backgroundTerminals/clean").await;
    assert_eq!(clean["params"]["threadId"], id);
    pipe.send(Message::text("clean")).await.unwrap();
    assert_eq!(pipe.next().await.unwrap().unwrap(), Message::text("clean"));
    answer(&mut ws, &clean, json!({})).await;
    assert!(protocol::proc_identity::exited(pid));
    assert_eq!(
        fs::read_to_string(Path::new(&r.project).join("calls")).unwrap(),
        "executed\n"
    );
    drop(ws);
    row_once(&r, uid, Lifecycle::Exited).await;
}

async fn first_message(r: &Rig, uid: &str) -> Socket {
    let mut sent = saying(&r.daemon, uid, "first", "hello");
    let (mut ws, _) = tokio::select! {
        result = &mut sent => panic!("first launch: {result:?}"),
        pair = connect(r, 1) => pair,
    };
    let (id, turn) = thread(&mut ws, r, false, true).await;
    let call = asked(&mut ws, "turn/start").await;
    answer(&mut ws, &call, json!({"turn":{"id":turn}})).await;
    assert!(matches!(sent.await.unwrap(), ComposeResult::Started { .. }));
    turn_begun(&r.daemon, uid, &mut ws, &id, &turn).await;
    ws
}

#[tokio::test]
async fn remote_codex_subagent_edits_and_questions_raise_cards() {
    let _env = crate::ProcessEnvRead::take();
    let (r, _server, target) = setup("0.179.0", "0.179.0").await;
    let uid = &target.session_uid;
    let mut ws = first_message(&r, uid).await;
    let file = frames_of(FILE_FRAMES);
    let mut command = frames_of(LIVE_FRAMES)[17].clone();
    command["params"]["threadId"] = file[19]["params"]["threadId"].clone();
    let mut local = file[19].clone();
    local["params"]["environmentId"] = json!("local");
    for bad in [command, local] {
        tell(&mut ws, &bad).await;
        assert_eq!(next_frame(&mut ws).await.unwrap()["error"]["code"], -32602);
    }
    tell(&mut ws, &file[17]).await;
    tell(&mut ws, &file[19]).await;
    let (mut question, _, _) = plan_question();
    question["id"] = json!(1);
    tell(&mut ws, &question).await;
    let cards = tokio::select! {
        response = next_frame(&mut ws) => panic!("refused child: {response:?}"),
        cards = cards_of(&r.daemon, uid, 2) => cards,
    };
    assert!(cards.iter().any(|c| c.tool_name == "request_user_input"));
    assert!(cards
        .iter()
        .any(|c| c.tool_input["changes"][0]["diff"].is_string()));
    app_server_ended(&r, uid, ws).await;
}

#[tokio::test]
async fn remote_codex_first_launch_can_resume_after_ccd_restarts() {
    let _env = crate::ProcessEnvRead::take();
    let (mut r, _server, target) = setup("0.179.0", "0.179.0").await;
    let uid = &target.session_uid;
    assert!(r.daemon.store.begin_relaunch(uid, None).unwrap().is_some());
    r.daemon.store.fail_unhosted_starts().unwrap();
    r.daemon.store.fail_codex_starts().unwrap();
    r.daemon.store.recover_moves().unwrap();
    r.daemon = relauncher(&r);
    r.daemon
        .recover_codex_runs(&r.root, Ok(CODECONNECT.into()))
        .await;
    assert_eq!(
        r.daemon.store.get_session(uid).unwrap().unwrap().lifecycle,
        Lifecycle::Exited
    );
    reach(&r, &target).await;
    let ws = first_message(&r, uid).await;
    app_server_ended(&r, uid, ws).await;
}

#[tokio::test]
async fn remote_codex_pick_allows_a_slow_sandbox_install() {
    let _env = crate::ProcessEnvRead::take();
    let Some(dir) = with_npm("remote_codex_pick_allows_a_slow_sandbox_install") else {
        return;
    };
    let (r, _server, target) = setup("0.179.0", "0.179.0").await;
    let uid = &target.session_uid;
    let mut ws = first_message(&r, uid).await;
    tell(&mut ws, &its_turn_ended("completed")).await;
    let until = Instant::now() + Duration::from_secs(10);
    while !r
        .daemon
        .store
        .events_after(uid, 0, 500)
        .unwrap()
        .iter()
        .any(|e| e.kind == protocol::event::EventKind::TurnComplete)
    {
        assert!(Instant::now() < until);
        tokio::time::sleep(POLL).await;
    }
    let bin = r.root.join("stand-in-codex");
    for (source, dest) in [
        (bin.clone(), bin),
        (r.root.join("sandbox-codex"), dir.join("copy")),
    ] {
        fs::write(
            &dest,
            fs::read_to_string(source)
                .unwrap()
                .replace("0.179.0", "0.180.0"),
        )
        .unwrap();
        fs::set_permissions(dest, fs::Permissions::from_mode(0o700)).unwrap();
    }
    fs::write(dir.join("delay"), "").unwrap();
    r.daemon
        .db
        .keep_pick(
            uid.clone(),
            Some(crate::upgrade::Pick {
                model: Some("gpt-5.4".into()),
                effort: None,
                sent: false,
            }),
        )
        .await
        .unwrap();
    let mut sent = saying(&r.daemon, uid, "second", "after the update");
    let until = Instant::now() + Duration::from_secs(15);
    while !dir.join("calls").exists() {
        assert!(
            Instant::now() < until && !sent.is_finished(),
            "install never began"
        );
        tokio::time::sleep(POLL).await;
    }
    tokio::time::pause();
    tokio::time::advance(Duration::from_secs(21)).await;
    tokio::time::resume();
    fs::write(dir.join("ready"), "").unwrap();
    let (mut ws, _) = tokio::select! {
        result = &mut sent => panic!("relaunch during install: {result:?}"),
        pair = connect(&r, 2) => pair,
    };
    let (_, turn) = thread(&mut ws, &r, true, true).await;
    let call = asked(&mut ws, "turn/start").await;
    answer(&mut ws, &call, json!({"turn":{"id":turn}})).await;
    assert!(matches!(sent.await.unwrap(), ComposeResult::Started { .. }));
    app_server_ended(&r, uid, ws).await;
}

#[tokio::test]
async fn remote_codex_starts_with_its_pick_before_a_message() {
    let _env = crate::ProcessEnvRead::take();
    let (r, _server, target) = pair("0.179.0", "0.179.0").await;
    let uid = target.session_uid.clone();
    let mut frame = json!(ClientMessage::SandboxReach(target));
    frame["model"] = json!("gpt-test");
    frame["effort"] = json!("high");
    let message = serde_json::from_value(frame).unwrap();
    let (tx, _) = tokio::sync::mpsc::unbounded_channel();
    let start = crate::moves::handle(&r.daemon, &message, &tx);
    tokio::pin!(start);
    let (mut ws, reply) = tokio::join!(
        async {
            let (mut ws, _) = connect(&r, 1).await;
            let skills = asked(&mut ws, "skills/list").await;
            answer(&mut ws, &skills, json!({"data":[]})).await;
            let call = asked(&mut ws, "thread/start").await;
            assert_eq!(call["params"]["model"], "gpt-test");
            answer(&mut ws, &call, json!({"thread":{"id":"fresh","turns":[],"environments":call["params"]["environments"]},
            "model":"gpt-test","reasoningEffort":"low","approvalPolicy":"never","sandbox":{"type":"dangerFullAccess"}})).await;
            let set = asked(&mut ws, "thread/settings/update").await;
            assert_eq!(set["params"]["effort"], "high");
            answer(&mut ws, &set, json!({})).await;
            ws
        },
        async {
            let reply = start.await;
            assert_eq!(
                r.daemon.store.get_session(&uid).unwrap().unwrap().lifecycle,
                Lifecycle::Live
            );
            reply
        }
    );
    assert_eq!(json!(reply)["stage"], "moved");
    assert!(summary_of(&r.daemon, &uid).await.menus.is_some());
    let sent = saying(&r.daemon, &uid, "first", "hello");
    let turn = asked(&mut ws, "turn/start").await;
    answer(&mut ws, &turn, json!({"turn":{"id":"one"}})).await;
    assert!(matches!(sent.await.unwrap(), ComposeResult::Started { .. }));
    app_server_ended(&r, &uid, ws).await;
}
