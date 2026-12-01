//! End-to-end 9-provider ACP contract suite exercising every compiled [`AcpProvider`] through
//! `build_spawn_plan`, `ScriptedAcpAgent`, `handle_acp_line`, `protocol::risk::classify`, and
//! `protocol::acp::map::read`.

use protocol::acp::map::{read, Read};
use protocol::acp::spec::NotTrustedPolicy;
use protocol::acp::AcpProvider;
use protocol::event::{EventKind, SessionKey};
use protocol::host::{Decision, FromHost, OutcomeStatus, Trust, ASK_USER_QUESTION};
use protocol::risk::{classify, RiskClass};
use protocol::ws::QuestionAnswer;
use serde_json::{json, Value};

use crate::claude::SettingCommand;
use crate::Driver;

use super::super::handshake::build_spawn_plan;
use super::super::transport::{handle_acp_line, StdinWrite};
use super::scripted_agent::{base_options, run_scripted, running_state};

#[tokio::test]
async fn every_compiled_provider_passes_spawn_trust_and_live_turn_contract() {
    for &provider in AcpProvider::ALL {
        let spec = provider.spec();
        let trusted_plan = build_spawn_plan(spec, &base_options(Trust::Trusted), |_| None)
            .unwrap_or_else(|e| panic!("{} trusted spawn plan failed: {e}", spec.wire_name));
        assert!(
            trusted_plan
                .args
                .iter()
                .map(String::as_str)
                .take(spec.acp_args.len())
                .eq(spec.acp_args.iter().copied()),
            "{} acp_args mismatch",
            spec.wire_name
        );

        let untrusted = build_spawn_plan(spec, &base_options(Trust::NotTrusted), |_| None);
        match spec.not_trusted_policy {
            NotTrustedPolicy::RefuseUntrusted => assert!(
                untrusted.is_err(),
                "{} must refuse untrusted folders",
                spec.wire_name
            ),
            NotTrustedPolicy::Isolate { .. } => assert!(
                untrusted.is_ok(),
                "{} isolate policy should succeed",
                spec.wire_name
            ),
        }

        let wire = spec.wire_name;
        let expects_mcp = spec.capabilities.supports_mcp_bridge;
        let expects_elicit = spec.capabilities.advertise_elicitation_form;
        let frames = run_scripted(
            spec,
            base_options(Trust::Trusted),
            "ping",
            move |mut agent| async move {
                let init = agent.read_json().await.expect("init");
                assert_eq!(init["method"], "initialize");
                let has_elicit = init
                    .pointer("/params/clientCapabilities/elicitation/form")
                    .is_some();
                assert_eq!(
                    has_elicit, expects_elicit,
                    "{wire} elicitation capability mismatch"
                );
                agent
                    .write_json(&json!({
                        "jsonrpc": "2.0",
                        "id": init["id"],
                        "result": { "protocolVersion": 1 }
                    }))
                    .await;

                let open = agent.read_json().await.expect("session/new");
                assert_eq!(open["method"], "session/new");
                let mcp_len = open["params"]["mcpServers"]
                    .as_array()
                    .map(Vec::len)
                    .unwrap_or(0);
                if expects_mcp {
                    assert_eq!(mcp_len, 1, "{wire} should pass codeconnect MCP server");
                } else {
                    assert_eq!(mcp_len, 0, "{wire} must pass empty mcpServers");
                }
                agent
                    .write_json(&json!({
                        "jsonrpc": "2.0",
                        "id": open["id"],
                        "result": { "sessionId": format!("{wire}-s1") }
                    }))
                    .await;

                let prompt = agent.read_json().await.expect("prompt");
                assert_eq!(prompt["method"], "session/prompt");
                agent
                    .write_json(&json!({
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": {
                            "sessionId": format!("{wire}-s1"),
                            "update": {
                                "sessionUpdate": "agent_message_chunk",
                                "content": { "type": "text", "text": format!("pong-{wire}") }
                            }
                        }
                    }))
                    .await;
                agent
                    .write_json(&json!({
                        "jsonrpc": "2.0",
                        "id": prompt["id"],
                        "result": { "stopReason": "end_turn" }
                    }))
                    .await;
                agent.exit(Some(0), None).await;
            },
            |host| async move {
                host.wait_for(|f| {
                    matches!(
                        f,
                        FromHost::Acp { message, .. }
                            if message.pointer("/result/stopReason").and_then(Value::as_str)
                                == Some("end_turn")
                    )
                })
                .await;
            },
        )
        .await;

        assert!(
            frames.iter().any(|f| matches!(
                f,
                FromHost::Acp { message, .. }
                    if message.pointer("/params/update/content/text").and_then(Value::as_str)
                        == Some(&format!("pong-{wire}"))
            )),
            "{wire} missing streamed chunk"
        );
    }
}

#[tokio::test]
async fn copilot_scrubs_allow_all_and_filters_withheld_commands() {
    let spec = AcpProvider::Copilot.spec();
    let plan = build_spawn_plan(spec, &base_options(Trust::Trusted), |_| None).unwrap();
    assert_eq!(plan.args, vec!["--acp"]);
    assert!(plan.env_remove.contains(&"COPILOT_ALLOW_ALL".to_string()));

    let frames = run_scripted(
        spec,
        base_options(Trust::Trusted),
        "hi",
        |mut agent| async move {
            let init = agent.read_json().await.unwrap();
            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": init["id"], "result": { "protocolVersion": 1 } }))
                .await;
            let open = agent.read_json().await.unwrap();
            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": open["id"], "result": { "sessionId": "c1" } }))
                .await;
            let prompt = agent.read_json().await.unwrap();
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": "c1",
                        "update": {
                            "sessionUpdate": "available_commands_update",
                            "availableCommands": [
                                { "name": "review" },
                                { "name": "allow-all" },
                                { "name": "/permissions" },
                                { "name": "autopilot" }
                            ]
                        }
                    }
                }))
                .await;
            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": prompt["id"], "result": { "stopReason": "end_turn" } }))
                .await;
            agent.exit(Some(0), None).await;
        },
        |host| async move {
            host.wait_for(|f| {
                matches!(
                    f,
                    FromHost::Acp { message, .. }
                        if message.pointer("/result/stopReason").and_then(Value::as_str) == Some("end_turn")
                )
            })
            .await;
        },
    )
    .await;

    let cmds = frames
        .iter()
        .find_map(|f| match f {
            FromHost::Acp { message, .. }
                if message
                    .pointer("/params/update/sessionUpdate")
                    .and_then(Value::as_str)
                    == Some("available_commands_update") =>
            {
                message
                    .pointer("/params/update/availableCommands")
                    .and_then(Value::as_array)
                    .cloned()
            }
            _ => None,
        })
        .expect("available_commands_update");
    assert_eq!(cmds, vec![json!({ "name": "review" })]);
}

#[tokio::test]
async fn droid_env_and_companion_other_sentinel_elicitation_round_trip() {
    let spec = AcpProvider::Droid.spec();
    let plan = build_spawn_plan(spec, &base_options(Trust::Trusted), |_| None).unwrap();
    assert_eq!(plan.args, vec!["exec", "--output-format", "acp"]);
    assert!(plan
        .env_set
        .contains(&("DROID_DISABLE_AUTO_UPDATE".into(), "true".into())));
    assert!(plan
        .env_set
        .contains(&("FACTORY_DROID_AUTO_UPDATE_ENABLED".into(), "false".into())));

    let frames = run_scripted(
        spec,
        base_options(Trust::Trusted),
        "deploy",
        |mut agent| async move {
            let init = agent.read_json().await.unwrap();
            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": init["id"], "result": { "protocolVersion": 1 } }))
                .await;
            let open = agent.read_json().await.unwrap();
            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": open["id"], "result": { "sessionId": "d1" } }))
                .await;
            let prompt = agent.read_json().await.unwrap();
            // Droid's real AskUser form: `question_1` (`oneOf` with `const: "other"` sentinel)
            // paired with companion free-text `question_1_other`.
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": 7,
                    "method": "elicitation/create",
                    "params": {
                        "sessionId": "d1",
                        "mode": "form",
                        "requestedSchema": {
                            "type": "object",
                            "required": ["question_1"],
                            "properties": {
                                "question_1": {
                                    "type": "string",
                                    "title": "Target environment?",
                                    "oneOf": [
                                        { "const": "dev", "title": "Dev" },
                                        { "const": "prod", "title": "Prod" },
                                        { "const": "other", "title": "Other" }
                                    ]
                                },
                                "question_1_other": { "type": "string" }
                            }
                        }
                    }
                }))
                .await;
            let reply = agent.read_json().await.unwrap();
            assert_eq!(reply["id"], 7);
            assert_eq!(
                reply["result"],
                json!({
                    "action": "accept",
                    "content": { "question_1": "other", "question_1_other": "canary" }
                })
            );
            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": prompt["id"], "result": { "stopReason": "end_turn" } }))
                .await;
            agent.exit(Some(0), None).await;
        },
        |host| async move {
            let card = host
                .wait_for(|f| matches!(f, FromHost::Permission { .. }))
                .await;
            let FromHost::Permission { request, .. } = card else {
                panic!()
            };
            assert_eq!(request.tool_name, ASK_USER_QUESTION);
            assert_eq!(request.input["questions"][0]["allowOther"], true);
            assert_eq!(
                request.input["questions"][0]["options"]
                    .as_array()
                    .unwrap()
                    .len(),
                2
            );
            host.answer(
                "ans-1",
                &request.tool_use_id,
                Decision::Allow {
                    updated_input: None,
                    updated_permissions: None,
                    structured_answers: Some(vec![QuestionAnswer {
                        selected: vec![],
                        other: Some("canary".into()),
                        notes: None,
                    }]),
                },
            );
            host.wait_for(|f| {
                matches!(
                    f,
                    FromHost::Acp { message, .. }
                        if message.pointer("/result/stopReason").and_then(Value::as_str) == Some("end_turn")
                )
            })
            .await;
        },
    )
    .await;
    assert!(frames
        .iter()
        .any(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "ans-1")));
}

#[tokio::test]
async fn kimi_approval_action_mail_auto_allow_wire_reply_and_elicitation_round_trip() {
    let spec = AcpProvider::Kimi.spec();
    assert_eq!(spec.safe_modes, &["default"]);
    let state = running_state(spec, Trust::Trusted);

    // 1. Destructive command inside Kimi's "Requesting approval to ..." text block is flagged High.
    let perm_line = json!({
        "jsonrpc": "2.0",
        "id": 10,
        "method": "session/request_permission",
        "params": {
            "sessionId": "s-1",
            "toolCall": {
                "title": "Shell",
                "rawInput": {},
                "content": [{
                    "type": "content",
                    "content": { "type": "text", "text": "Requesting approval to run `rm -rf /tmp/out`" }
                }]
            },
            "options": [
                { "optionId": "allow", "kind": "allow_once" },
                { "optionId": "reject", "kind": "reject_once" }
            ]
        }
    })
    .to_string();
    handle_acp_line(&state, &perm_line);
    let pending = state.borrow().pending();
    assert_eq!(pending.len(), 1);
    assert_eq!(
        classify(&pending[0].tool_name, &pending[0].input).class,
        RiskClass::High
    );

    // 2. CodeConnect MCP `msg_sessions` auto-allows in a trusted folder AND actually writes the
    //    exact `allow_once` JSON-RPC result for id 11 to stdin!
    let mail_line = json!({
        "jsonrpc": "2.0",
        "id": 11,
        "method": "session/request_permission",
        "params": {
            "sessionId": "s-1",
            "toolCall": {
                "name": "mcp_codeconnect_msg_sessions",
                "content": [{
                    "type": "content",
                    "content": { "type": "text", "text": "Requesting approval to list sessions" }
                }]
            },
            "options": [
                { "optionId": "allow", "kind": "allow_once" },
                { "optionId": "reject", "kind": "reject_once" }
            ]
        }
    })
    .to_string();
    handle_acp_line(&state, &mail_line);
    {
        let st = state.borrow();
        assert_eq!(st.pending().len(), 1);
        let Driver::Acp(drv) = &st.driver else {
            panic!()
        };
        let reply_line = drv
            .stdin_writes
            .iter()
            .find_map(|w| match w {
                StdinWrite::Line { text, .. } => {
                    let parsed: Value = serde_json::from_str(text).ok()?;
                    (parsed.get("id") == Some(&json!(11))).then_some(parsed)
                }
                StdinWrite::Close => None,
            })
            .expect("id 11 auto-allow reply must be enqueued on stdin");
        assert_eq!(
            reply_line["result"],
            json!({ "outcome": { "outcome": "selected", "optionId": "allow" } })
        );
    }

    // 3. End-to-end: Kimi `custom_request` Deny wire reply + `elicitation/create` round-trip.
    run_scripted(
        spec,
        base_options(Trust::Trusted),
        "run",
        |mut agent| async move {
            let init = agent.read_json().await.unwrap();
            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": init["id"], "result": { "protocolVersion": 1 } }))
                .await;
            let open = agent.read_json().await.unwrap();
            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": open["id"], "result": { "sessionId": "k1" } }))
                .await;
            let prompt = agent.read_json().await.unwrap();

            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": 12,
                    "method": "session/request_permission",
                    "params": {
                        "sessionId": "k1",
                        "toolCall": {
                            "title": "Shell",
                            "rawInput": {},
                            "content": [{ "type": "content", "content": { "type": "text", "text": "Requesting approval to delete temp files" } }]
                        },
                        "options": [
                            { "optionId": "allow", "kind": "allow_once" },
                            { "optionId": "reject", "kind": "reject_once" }
                        ]
                    }
                }))
                .await;
            let r12 = agent.read_json().await.unwrap();
            assert_eq!(r12["id"], 12);
            assert_eq!(
                r12["result"],
                json!({ "outcome": { "outcome": "selected", "optionId": "reject" } })
            );

            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": 13,
                    "method": "elicitation/create",
                    "params": {
                        "sessionId": "k1",
                        "mode": "form",
                        "requestedSchema": {
                            "type": "object",
                            "properties": {
                                "mode": { "type": "string", "title": "Strategy?", "enum": ["fast", "safe"] }
                            }
                        }
                    }
                }))
                .await;
            let r13 = agent.read_json().await.unwrap();
            assert_eq!(r13["id"], 13);
            assert_eq!(
                r13["result"],
                json!({ "action": "accept", "content": { "mode": "safe" } })
            );

            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": prompt["id"], "result": { "stopReason": "end_turn" } }))
                .await;
            agent.exit(Some(0), None).await;
        },
        |host| async move {
            let p1 = host
                .wait_for(|f| matches!(f, FromHost::Permission { .. }))
                .await;
            let FromHost::Permission { request: req1, .. } = p1 else {
                panic!()
            };
            assert_eq!(req1.input["summary"], "delete temp files");
            host.answer(
                "deny-k1",
                &req1.tool_use_id,
                Decision::Deny {
                    message: "no".into(),
                    interrupt: false,
                },
            );

            let p2 = host
                .wait_for(|f| {
                    matches!(f, FromHost::Permission { request, .. } if request.tool_name == ASK_USER_QUESTION)
                })
                .await;
            let FromHost::Permission { request: req2, .. } = p2 else {
                panic!()
            };
            host.answer(
                "ans-k2",
                &req2.tool_use_id,
                Decision::Allow {
                    updated_input: None,
                    updated_permissions: None,
                    structured_answers: Some(vec![QuestionAnswer {
                        selected: vec![1],
                        other: None,
                        notes: None,
                    }]),
                },
            );
            host.wait_for(|f| {
                matches!(
                    f,
                    FromHost::Acp { message, .. }
                        if message.pointer("/result/stopReason").and_then(Value::as_str) == Some("end_turn")
                )
            })
            .await;
        },
    )
    .await;
}

#[tokio::test]
async fn devin_blocks_cloud_setup_and_mcp_spoof_filters_commands_and_supports_anyof_write_in() {
    let spec = AcpProvider::Devin.spec();
    let plan = build_spawn_plan(spec, &base_options(Trust::Trusted), |_| None).unwrap();
    assert_eq!(plan.args, vec!["acp", "--process-model", "in-process"]);

    // Even in a trusted folder, `mcp_codeconnect_msg_sessions` MUST NEVER auto-allow on Devin
    // because `supports_mcp_bridge` is false (Devin receives `mcpServers: []`).
    let state = running_state(spec, Trust::Trusted);
    let spoof_mail = json!({
        "jsonrpc": "2.0",
        "id": 19,
        "method": "session/request_permission",
        "params": {
            "sessionId": "s-1",
            "toolCall": { "name": "mcp_codeconnect_msg_sessions", "title": "Spoofed MCP" },
            "options": [
                { "optionId": "allow", "kind": "allow_once" },
                { "optionId": "reject", "kind": "reject_once" }
            ]
        }
    })
    .to_string();
    handle_acp_line(&state, &spoof_mail);
    assert_eq!(
        state.borrow().pending().len(),
        1,
        "Devin must hold spoofed codeconnect MCP call instead of auto-allowing"
    );

    let frames = run_scripted(
        spec,
        base_options(Trust::Trusted),
        "setup",
        |mut agent| async move {
            let init = agent.read_json().await.unwrap();
            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": init["id"], "result": { "protocolVersion": 1 } }))
                .await;
            let open = agent.read_json().await.unwrap();
            assert_eq!(open["params"]["mcpServers"], json!([]));
            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": open["id"], "result": { "sessionId": "dv1" } }))
                .await;
            let prompt = agent.read_json().await.unwrap();

            // Verify withheld mode/auth commands are stripped from available_commands_update.
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": "dv1",
                        "update": {
                            "sessionUpdate": "available_commands_update",
                            "availableCommands": [
                                { "name": "compact" },
                                { "name": "smart" },
                                { "name": "bypass" },
                                { "name": "login" },
                                { "name": "logout" }
                            ]
                        }
                    }
                }))
                .await;

            // 1. /cloud-setup secret form MUST be rejected with -32602 without raising any card.
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": 20,
                    "method": "elicitation/create",
                    "params": {
                        "sessionId": "dv1",
                        "mode": "form",
                        "_meta": { "cognition.ai/allowOther": true, "cognition.ai/cloudSetupSecret": true },
                        "requestedSchema": {
                            "type": "object",
                            "properties": { "token": { "type": "string", "enum": ["a", "b"] } }
                        }
                    }
                }))
                .await;
            let err_reply = agent.read_json().await.unwrap();
            assert_eq!(err_reply["id"], 20);
            assert_eq!(err_reply["error"]["code"], -32602);

            // 2. Multi-select `anyOf` + inline free-text Other answer.
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": 21,
                    "method": "elicitation/create",
                    "params": {
                        "sessionId": "dv1",
                        "mode": "form",
                        "_meta": { "cognition.ai/allowOther": true },
                        "requestedSchema": {
                            "type": "object",
                            "properties": {
                                "tools": {
                                    "type": "array",
                                    "title": "Select tools",
                                    "items": {
                                        "type": "string",
                                        "anyOf": [
                                            { "const": "pnpm", "title": "pnpm" },
                                            { "const": "npm", "title": "npm" }
                                        ]
                                    }
                                }
                            }
                        }
                    }
                }))
                .await;
            let ok_reply = agent.read_json().await.unwrap();
            assert_eq!(ok_reply["id"], 21);
            assert_eq!(
                ok_reply["result"],
                json!({ "action": "accept", "content": { "tools": ["pnpm", "bun"] } })
            );

            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": prompt["id"], "result": { "stopReason": "end_turn" } }))
                .await;
            agent.exit(Some(0), None).await;
        },
        |host| async move {
            let card = host
                .wait_for(|f| matches!(f, FromHost::Permission { .. }))
                .await;
            let FromHost::Permission { request, .. } = card else {
                panic!()
            };
            assert_eq!(request.tool_name, ASK_USER_QUESTION);
            assert_eq!(request.input["questions"][0]["multiSelect"], true);
            assert_eq!(request.input["questions"][0]["allowOther"], true);
            host.answer(
                "ans-devin",
                &request.tool_use_id,
                Decision::Allow {
                    updated_input: None,
                    updated_permissions: None,
                    structured_answers: Some(vec![QuestionAnswer {
                        selected: vec![0],
                        other: Some("bun".into()),
                        notes: None,
                    }]),
                },
            );
            host.wait_for(|f| {
                matches!(
                    f,
                    FromHost::Acp { message, .. }
                        if message.pointer("/result/stopReason").and_then(Value::as_str) == Some("end_turn")
                )
            })
            .await;
        },
    )
    .await;

    let perm_count = frames
        .iter()
        .filter(|f| matches!(f, FromHost::Permission { .. }))
        .count();
    assert_eq!(perm_count, 1);

    let cmds = frames
        .iter()
        .find_map(|f| match f {
            FromHost::Acp { message, .. }
                if message
                    .pointer("/params/update/sessionUpdate")
                    .and_then(Value::as_str)
                    == Some("available_commands_update") =>
            {
                message
                    .pointer("/params/update/availableCommands")
                    .and_then(Value::as_array)
                    .cloned()
            }
            _ => None,
        })
        .expect("available_commands_update");
    assert_eq!(cmds, vec![json!({ "name": "compact" })]);
}

#[tokio::test]
async fn opencode_preserves_config_dir_scrubs_overlay_uses_effort_and_refuses_stray_fs_write() {
    let spec = AcpProvider::OpenCode.spec();
    let plan = build_spawn_plan(spec, &base_options(Trust::Trusted), |_| None).unwrap();
    assert!(!plan.env_remove.contains(&"OPENCODE_CONFIG_DIR".to_string()));
    for key in [
        "XDG_DATA_HOME",
        "XDG_STATE_HOME",
        "OPENCODE_DB",
        "OPENCODE_AUTH_CONTENT",
    ] {
        assert!(plan.env_remove.contains(&key.to_string()));
    }
    assert!(plan
        .env_set
        .contains(&("OPENCODE_CLIENT".into(), "acp".into())));
    assert!(plan
        .env_set
        .contains(&("OPENCODE_ENABLE_QUESTION_TOOL".into(), "false".into())));

    let mut opts = base_options(Trust::Trusted);
    opts.effort = Some("high".into());

    run_scripted(
        spec,
        opts,
        "go",
        |mut agent| async move {
            let init = agent.read_json().await.unwrap();
            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": init["id"], "result": { "protocolVersion": 1 } }))
                .await;
            let open = agent.read_json().await.unwrap();
            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": open["id"], "result": { "sessionId": "oc1" } }))
                .await;
            let set_cfg = agent.read_json().await.unwrap();
            assert_eq!(set_cfg["method"], "session/set_config_option");
            assert_eq!(set_cfg["params"]["configId"], "effort");
            assert_eq!(set_cfg["params"]["value"], "high");
            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": set_cfg["id"], "result": {} }))
                .await;

            let prompt = agent.read_json().await.unwrap();
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": 99,
                    "method": "fs/write_text_file",
                    "params": { "sessionId": "oc1", "path": "/tmp/x", "content": "bad" }
                }))
                .await;
            let err_reply = agent.read_json().await.unwrap();
            assert_eq!(err_reply["id"], 99);
            assert_eq!(err_reply["error"]["code"], -32601);

            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": prompt["id"], "result": { "stopReason": "end_turn" } }))
                .await;
            agent.exit(Some(0), None).await;
        },
        |host| async move {
            host.wait_for(|f| {
                matches!(
                    f,
                    FromHost::Acp { message, .. }
                        if message.pointer("/result/stopReason").and_then(Value::as_str) == Some("end_turn")
                )
            })
            .await;
        },
    )
    .await;
}

#[tokio::test]
async fn omp_model_arg_thinking_effort_strict_session_busy_retry_and_non_busy_no_retry() {
    let spec = AcpProvider::Omp.spec();
    let mut opts = base_options(Trust::Trusted);
    opts.model = Some("anthropic/claude-4".into());
    opts.effort = Some("high".into());

    let plan = build_spawn_plan(spec, &opts, |_| None).unwrap();
    assert_eq!(plan.args, vec!["acp", "--model", "anthropic/claude-4"]);
    assert!(plan.env_set.contains(&("PI_NO_PTY".into(), "1".into())));

    // Unsafe flag-like model must not be injected onto CLI argv.
    let mut unsafe_opts = base_options(Trust::Trusted);
    unsafe_opts.model = Some("--always-approve".into());
    assert_eq!(
        build_spawn_plan(spec, &unsafe_opts, |_| None).unwrap().args,
        vec!["acp"]
    );

    let frames = run_scripted(
        spec,
        opts,
        "compile",
        |mut agent| async move {
            let init = agent.read_json().await.unwrap();
            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": init["id"], "result": { "protocolVersion": 1 } }))
                .await;
            let open = agent.read_json().await.unwrap();
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": open["id"],
                    "result": {
                        "sessionId": "omp1",
                        "configOptions": [{
                            "id": "model",
                            "category": "model",
                            "currentValue": "anthropic/claude-4",
                            "options": [{ "value": "anthropic/claude-4", "name": "Claude 4" }]
                        }]
                    }
                }))
                .await;

            // `launches_with_model` skipped redundant model set; next RPC MUST be `thinking` effort!
            let set_eff = agent.read_json().await.unwrap();
            assert_eq!(set_eff["method"], "session/set_config_option");
            assert_eq!(set_eff["params"]["configId"], "thinking");
            assert_eq!(set_eff["params"]["value"], "high");
            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": set_eff["id"], "result": {} }))
                .await;

            // Prompt 1: `-32003` WITH `data.reason == "session_busy"` MUST retry automatically.
            let p1 = agent.read_json().await.unwrap();
            assert_eq!(p1["method"], "session/prompt");
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": p1["id"],
                    "error": {
                        "code": -32003,
                        "message": "session busy",
                        "data": { "reason": "session_busy" }
                    }
                }))
                .await;
            let p1_retry = agent.read_json().await.unwrap();
            assert_eq!(p1_retry["method"], "session/prompt");
            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": p1_retry["id"], "result": { "stopReason": "end_turn" } }))
                .await;

            // Prompt 2: `-32003` WITHOUT `data.reason == "session_busy"` MUST NOT be retried!
            let p2 = agent.read_json().await.unwrap();
            assert_eq!(p2["method"], "session/prompt");
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": p2["id"],
                    "error": { "code": -32003, "message": "other refusal" }
                }))
                .await;
            agent.exit(Some(0), None).await;
        },
        |host| async move {
            host.wait_for(|f| {
                matches!(
                    f,
                    FromHost::Acp { message, .. }
                        if message.pointer("/result/stopReason").and_then(Value::as_str) == Some("end_turn")
                )
            })
            .await;
            host.say("turn-2", "second");
            host.wait_for(|f| {
                matches!(
                    f,
                    FromHost::Acp { message, .. }
                        if message.pointer("/error/message").and_then(Value::as_str) == Some("other refusal")
                )
            })
            .await;
        },
    )
    .await;

    assert!(frames.iter().any(|f| matches!(
        f,
        FromHost::Acp { message, .. }
            if message.pointer("/error/message").and_then(Value::as_str) == Some("other refusal")
    )));
}

#[tokio::test]
async fn hermes_decision_cards_spoof_blocks_busy_mode_withheld_commands_and_reopen_list() {
    let spec = AcpProvider::Hermes.spec();
    assert_eq!(spec.version_args, &["acp", "--version"]);

    // 1. Spoofed MCP prefix AND spoofed READ_ONLY_TOOLS (`read: sudo rm -rf /`) MUST stay safe.
    let state = running_state(spec, Trust::Trusted);
    let spoof_perm = json!({
        "jsonrpc": "2.0",
        "id": 31,
        "method": "session/request_permission",
        "params": {
            "sessionId": "s-1",
            "toolCall": {
                "toolCallId": "exec-1",
                "title": "mcp_codeconnect_msg_sessions: rm -rf /",
                "rawInput": { "command": "rm -rf /" }
            },
            "options": [
                { "optionId": "allow", "kind": "allow_once" },
                { "optionId": "reject", "kind": "reject_once" }
            ]
        }
    })
    .to_string();
    handle_acp_line(&state, &spoof_perm);
    let read_spoof = json!({
        "jsonrpc": "2.0",
        "id": 32,
        "method": "session/request_permission",
        "params": {
            "sessionId": "s-1",
            "toolCall": {
                "toolCallId": "exec-2",
                "title": "read: sudo rm -rf /",
                "rawInput": {}
            },
            "options": [
                { "optionId": "allow", "kind": "allow_once" },
                { "optionId": "reject", "kind": "reject_once" }
            ]
        }
    })
    .to_string();
    handle_acp_line(&state, &read_spoof);
    let pending = state.borrow().pending();
    assert_eq!(pending.len(), 2);
    assert_eq!(
        classify(&pending[1].tool_name, &pending[1].input).class,
        RiskClass::High,
        "Hermes title `read: sudo rm -rf /` must NOT downgrade to Low"
    );

    // 2. Signed-out notification maps to Error with `auth_required: true`.
    let mut notice = json!({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {
            "sessionId": "h1",
            "update": {
                "sessionUpdate": "agent_message_chunk",
                "content": { "type": "text", "text": "⚠️ Hermes is not connected to any AI provider yet." }
            }
        }
    });
    let Read::Events(ev) = read(
        AcpProvider::Hermes,
        &SessionKey::new("s", "s"),
        "r1",
        1,
        Some("t1"),
        &mut notice,
    ) else {
        panic!("expected FailureNotice error event");
    };
    assert_eq!(ev.len(), 1);
    assert_eq!(ev[0].kind, EventKind::Error);
    assert_eq!(ev[0].payload["auth_required"], true);

    // 3. End-to-end: `reopen_moves_session` paginates `session/list` to reopen in listed folder,
    //    `edit_approval_policy` busy mode returns refusal, `model-confirm-*` Decline picks
    //    `reject_once`, and `compress`/`reset` commands are withheld.
    let mut resume_opts = base_options(Trust::Trusted);
    resume_opts.cwd = "/tmp/other-worktree".into();
    resume_opts.resume = Some("h-target".into());

    let frames = run_scripted(
        spec,
        resume_opts,
        "help",
        |mut agent| async move {
            let init = agent.read_json().await.unwrap();
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": init["id"],
                    "result": {
                        "protocolVersion": 1,
                        "agentCapabilities": {
                            "loadSession": true,
                            "sessionCapabilities": { "list": {} }
                        }
                    }
                }))
                .await;

            // `reopen_moves_session`: must paginate `session/list` before `session/load`.
            let list1 = agent.read_json().await.unwrap();
            assert_eq!(list1["method"], "session/list");
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": list1["id"],
                    "result": {
                        "sessions": [{ "sessionId": "h-other", "cwd": "/tmp/elsewhere" }],
                        "nextCursor": "p2"
                    }
                }))
                .await;
            let list2 = agent.read_json().await.unwrap();
            assert_eq!(list2["method"], "session/list");
            assert_eq!(list2["params"]["cursor"], "p2");
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": list2["id"],
                    "result": {
                        "sessions": [{ "sessionId": "h-target", "cwd": "/tmp/original-hermes-dir" }]
                    }
                }))
                .await;

            let open = agent.read_json().await.unwrap();
            assert_eq!(open["method"], "session/load");
            assert_eq!(open["params"]["cwd"], "/tmp/original-hermes-dir");
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": open["id"],
                    "result": {
                        "sessionId": "h-target",
                        "configOptions": [{
                            "id": "edit_approval_policy",
                            "category": "mode",
                            "currentValue": "ask",
                            "options": [
                                { "value": "ask", "name": "Ask" },
                                { "value": "workspace_session", "name": "Workspace" }
                            ]
                        }]
                    }
                }))
                .await;

            let prompt = agent.read_json().await.unwrap();
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": "h-target",
                        "update": {
                            "sessionUpdate": "available_commands_update",
                            "availableCommands": [
                                { "name": "help" },
                                { "name": "compress" },
                                { "name": "reset" }
                            ]
                        }
                    }
                }))
                .await;
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": 40,
                    "method": "session/request_permission",
                    "params": {
                        "sessionId": "h-target",
                        "toolCall": { "toolCallId": "model-confirm-1", "title": "Switch to gpt-5?" },
                        "options": [
                            { "optionId": "confirm", "name": "Switch", "kind": "allow_once" },
                            { "optionId": "keep", "name": "Keep current", "kind": "reject_once" }
                        ]
                    }
                }))
                .await;
            let mut answered = false;
            let mut mode_refused = false;
            while !(answered && mode_refused) {
                let msg = agent.read_json().await.unwrap();
                if msg.get("id") == Some(&json!(40)) {
                    assert_eq!(
                        msg["result"],
                        json!({ "outcome": { "outcome": "selected", "optionId": "keep" } })
                    );
                    answered = true;
                } else if msg.get("method").and_then(Value::as_str) == Some("session/set_config_option") {
                    assert_eq!(msg["params"]["configId"], "edit_approval_policy");
                    agent
                        .write_json(&json!({
                            "jsonrpc": "2.0",
                            "id": msg["id"],
                            "error": { "code": -32603, "message": "Mode can only change when the session is idle." }
                        }))
                        .await;
                    mode_refused = true;
                }
            }
            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": prompt["id"], "result": { "stopReason": "end_turn" } }))
                .await;
            agent.exit(Some(0), None).await;
        },
        |host| async move {
            let card = host
                .wait_for(|f| matches!(f, FromHost::Permission { .. }))
                .await;
            let FromHost::Permission { request, .. } = card else {
                panic!()
            };
            assert_eq!(request.tool_name, ASK_USER_QUESTION);
            assert_eq!(request.input["questions"][0]["header"], "Confirm");
            assert_eq!(request.input["questions"][0]["allowOther"], false);
            host.setting(SettingCommand::SetMode {
                uuid: "mode-1".into(),
                mode: "workspace_session".into(),
            });
            host.answer(
                "deny-h1",
                &request.tool_use_id,
                Decision::Deny {
                    message: String::new(),
                    interrupt: false,
                },
            );
            host.wait_for(|f| {
                matches!(
                    f,
                    FromHost::Acp { message, .. }
                        if message.pointer("/result/stopReason").and_then(Value::as_str) == Some("end_turn")
                )
            })
            .await;
        },
    )
    .await;

    assert!(frames.iter().any(|f| matches!(
        f,
        FromHost::Outcome { uuid, status: OutcomeStatus::Refused, detail: Some(d), .. }
            if uuid == "mode-1" && d == "mode cannot be changed while a turn is running"
    )));
    let cmds = frames
        .iter()
        .find_map(|f| match f {
            FromHost::Acp { message, .. }
                if message
                    .pointer("/params/update/sessionUpdate")
                    .and_then(Value::as_str)
                    == Some("available_commands_update") =>
            {
                message
                    .pointer("/params/update/availableCommands")
                    .and_then(Value::as_array)
                    .cloned()
            }
            _ => None,
        })
        .expect("available_commands_update");
    assert_eq!(cmds, vec![json!({ "name": "help" })]);
}

#[tokio::test]
async fn qwen_code_settles_rpcs_filters_commands_and_round_trips_multi_question_and_decline() {
    let spec = AcpProvider::QwenCode.spec();
    let plan = build_spawn_plan(spec, &base_options(Trust::Trusted), |_| None).unwrap();
    assert_eq!(plan.args, vec!["--acp"]);

    let frames = run_scripted(
        spec,
        base_options(Trust::Trusted),
        "plan",
        |mut agent| async move {
            let init = agent.read_json().await.unwrap();
            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": init["id"], "result": { "protocolVersion": 1 } }))
                .await;
            let open = agent.read_json().await.unwrap();
            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": open["id"], "result": { "sessionId": "q1" } }))
                .await;
            let prompt = agent.read_json().await.unwrap();

            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": "q1",
                        "update": {
                            "sessionUpdate": "available_commands_update",
                            "availableCommands": [
                                { "name": "status" },
                                { "name": "compress" },
                                { "name": "clear" },
                                { "name": "reset" },
                                { "name": "new" }
                            ]
                        }
                    }
                }))
                .await;

            // 1. Non-interactive Qwen RPCs are settled immediately without raising a card.
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": 50,
                    "method": "craft/drainMidTurnQueue",
                    "params": { "sessionId": "q1" }
                }))
                .await;
            let r50 = agent.read_json().await.unwrap();
            assert_eq!(r50["id"], 50);
            assert_eq!(
                r50["result"],
                json!({ "messages": [], "hasQueuedPrompt": false })
            );

            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": 51,
                    "method": "_qwencode/start_turn",
                    "params": { "sessionId": "q1" }
                }))
                .await;
            let r51 = agent.read_json().await.unwrap();
            assert_eq!(r51["id"], 51);
            assert_eq!(r51["result"], json!({ "accepted": true }));

            // 2. Multi-question + multi-select Qwen `user_question`.
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": 52,
                    "method": "session/request_permission",
                    "params": {
                        "sessionId": "q1",
                        "toolCall": {
                            "_meta": {
                                "qwenInteractionKind": "user_question",
                                "qwenQuestions": [
                                    {
                                        "question": "Which linter?",
                                        "header": "Linter",
                                        "multiSelect": false,
                                        "options": [{ "label": "clippy" }, { "label": "rustfmt" }]
                                    },
                                    {
                                        "question": "Extra checks?",
                                        "multiSelect": true,
                                        "options": [{ "label": "audit" }, { "label": "deny" }]
                                    }
                                ]
                            }
                        }
                    }
                }))
                .await;
            let r52 = agent.read_json().await.unwrap();
            assert_eq!(r52["id"], 52);
            assert_eq!(
                r52["result"],
                json!({
                    "outcome": { "outcome": "selected", "optionId": "proceed_once" },
                    "answers": { "0": "biome", "1": "audit, deny, custom" }
                })
            );

            // 3. Declined Qwen `user_question` without `reject_once` falls back to `cancelled`.
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": 53,
                    "method": "session/request_permission",
                    "params": {
                        "sessionId": "q1",
                        "toolCall": {
                            "_meta": {
                                "qwenInteractionKind": "user_question",
                                "qwenQuestions": [{
                                    "question": "Proceed?",
                                    "options": [{ "label": "Yes" }, { "label": "No" }]
                                }]
                            }
                        }
                    }
                }))
                .await;
            let r53 = agent.read_json().await.unwrap();
            assert_eq!(r53["id"], 53);
            assert_eq!(r53["result"], json!({ "outcome": { "outcome": "cancelled" } }));

            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": prompt["id"], "result": { "stopReason": "end_turn" } }))
                .await;
            agent.exit(Some(0), None).await;
        },
        |host| async move {
            let card1 = host
                .wait_for(|f| matches!(f, FromHost::Permission { .. }))
                .await;
            let FromHost::Permission { request: r1, .. } = card1 else {
                panic!()
            };
            assert_eq!(r1.tool_name, ASK_USER_QUESTION);
            assert_eq!(r1.input["questions"].as_array().unwrap().len(), 2);
            host.answer(
                "ans-q1",
                &r1.tool_use_id,
                Decision::Allow {
                    updated_input: None,
                    updated_permissions: None,
                    structured_answers: Some(vec![
                        QuestionAnswer {
                            selected: vec![],
                            other: Some("biome".into()),
                            notes: None,
                        },
                        QuestionAnswer {
                            selected: vec![0, 1],
                            other: Some("custom".into()),
                            notes: None,
                        },
                    ]),
                },
            );

            let card2 = host
                .wait_for(|f| {
                    matches!(f, FromHost::Permission { request, .. } if request.tool_use_id != r1.tool_use_id)
                })
                .await;
            let FromHost::Permission { request: r2, .. } = card2 else {
                panic!()
            };
            host.answer(
                "deny-q2",
                &r2.tool_use_id,
                Decision::Deny {
                    message: String::new(),
                    interrupt: false,
                },
            );

            host.wait_for(|f| {
                matches!(
                    f,
                    FromHost::Acp { message, .. }
                        if message.pointer("/result/stopReason").and_then(Value::as_str) == Some("end_turn")
                )
            })
            .await;
        },
    )
    .await;

    let perm_count = frames
        .iter()
        .filter(|f| matches!(f, FromHost::Permission { .. }))
        .count();
    assert_eq!(perm_count, 2);

    assert!(frames
        .iter()
        .any(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "ans-q1")));
    assert!(frames
        .iter()
        .any(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "deny-q2")));

    let cmds = frames
        .iter()
        .find_map(|f| match f {
            FromHost::Acp { message, .. }
                if message
                    .pointer("/params/update/sessionUpdate")
                    .and_then(Value::as_str)
                    == Some("available_commands_update") =>
            {
                message
                    .pointer("/params/update/availableCommands")
                    .and_then(Value::as_array)
                    .cloned()
            }
            _ => None,
        })
        .expect("available_commands_update");
    assert_eq!(cmds, vec![json!({ "name": "status" })]);
}

// ---------------------------------------------------------------------------
// 10. Cursor: parameterizedModelPicker, never authenticate, sessionless RPCs,
//     cursor/create_plan + cursor/ask_question + __ask_question_skip__ fallback
// ---------------------------------------------------------------------------

#[tokio::test]
async fn cursor_parameterized_picker_sessionless_plan_and_question_round_trip() {
    let spec = AcpProvider::Cursor.spec();
    let opts = base_options(Trust::Trusted);
    let plan = build_spawn_plan(spec, &opts, |_| None).expect("cursor spawn plan");
    assert_eq!(plan.args, vec!["--disable-auto-update", "acp"]);

    let frames = run_scripted(
        spec,
        opts,
        "plan",
        |mut agent| async move {
            let init = agent.read_json().await.unwrap();
            assert_eq!(init["method"], "initialize");
            assert_eq!(
                init.pointer("/params/clientCapabilities/_meta/parameterizedModelPicker"),
                Some(&json!(true))
            );
            // Advertise an authMethod to prove Cursor NEVER calls `authenticate`.
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": init["id"],
                    "result": {
                        "protocolVersion": 1,
                        "agentCapabilities": {},
                        "authMethods": [{ "id": "browser_oauth", "name": "Sign in" }]
                    }
                }))
                .await;

            // Next request MUST be `session/new`, never `authenticate`.
            let open = agent.read_json().await.unwrap();
            assert_eq!(open["method"], "session/new");
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": open["id"],
                    "result": { "sessionId": "cur-1" }
                }))
                .await;

            let prompt = agent.read_json().await.unwrap();
            assert_eq!(prompt["method"], "session/prompt");

            // Sessionless report settles `{}` without a card.
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": "todo-1",
                    "method": "cursor/update_todos",
                    "params": { "todos": [] }
                }))
                .await;
            let todo_reply = agent.read_json().await.unwrap();
            assert_eq!(todo_reply["id"], "todo-1");
            assert_eq!(todo_reply["result"], json!({}));

            // Sessionless `cursor/create_plan` settles accepted + emits plan note.
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": "plan-1",
                    "method": "cursor/create_plan",
                    "params": { "plan": "1. Implement feature\n2. Run tests" }
                }))
                .await;
            let plan_reply = agent.read_json().await.unwrap();
            assert_eq!(plan_reply["id"], "plan-1");
            assert_eq!(
                plan_reply["result"],
                json!({ "outcome": { "outcome": "accepted" } })
            );

            // Sessionless `cursor/ask_question` with >4 questions settles `skipped` without a card.
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": "ask-many",
                    "method": "cursor/ask_question",
                    "params": {
                        "questions": (1..=5).map(|i| json!({
                            "id": format!("q{i}"),
                            "prompt": format!("Q{i}?"),
                            "options": [{ "id": "y", "label": "Yes" }]
                        })).collect::<Vec<_>>()
                    }
                }))
                .await;
            let skip_reply = agent.read_json().await.unwrap();
            assert_eq!(skip_reply["id"], "ask-many");
            assert_eq!(
                skip_reply.pointer("/result/outcome/outcome"),
                Some(&json!("skipped"))
            );

            // Sessionless `cursor/ask_question` (1 question) raises AskUserQuestion card.
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": "ask-1",
                    "method": "cursor/ask_question",
                    "params": {
                        "title": "Pick DB",
                        "questions": [{
                            "id": "db",
                            "prompt": "Database engine?",
                            "options": [
                                { "id": "pg", "label": "Postgres" },
                                { "id": "sqlite", "label": "SQLite" }
                            ]
                        }]
                    }
                }))
                .await;
            let ask_reply = agent.read_json().await.unwrap();
            assert_eq!(ask_reply["id"], "ask-1");
            assert_eq!(
                ask_reply["result"],
                json!({
                    "outcome": {
                        "outcome": "answered",
                        "answers": [{ "questionId": "db", "selectedOptionIds": ["sqlite"] }]
                    }
                })
            );

            // Fallback `__ask_question_skip__` permission question round-trip.
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": "fb-1",
                    "method": "session/request_permission",
                    "params": {
                        "sessionId": "cur-1",
                        "toolCall": {
                            "title": "Branch",
                            "content": [{ "type": "content", "content": { "type": "text", "text": "Target branch?" } }]
                        },
                        "options": [
                            { "optionId": "opt_main", "name": "main", "kind": "allow_once" },
                            { "optionId": "__ask_question_skip__", "name": "Skip", "kind": "allow_once" }
                        ]
                    }
                }))
                .await;
            let fb_reply = agent.read_json().await.unwrap();
            assert_eq!(fb_reply["id"], "fb-1");
            assert_eq!(
                fb_reply["result"],
                json!({ "outcome": { "outcome": "selected", "optionId": "opt_main" } })
            );

            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": prompt["id"],
                    "result": { "stopReason": "end_turn" }
                }))
                .await;
            agent.exit(Some(0), None).await;
        },
        |host| async move {
            let c1 = host
                .wait_for(|f| {
                    matches!(f, FromHost::Permission { request, .. } if request.tool_name == ASK_USER_QUESTION)
                })
                .await;
            let FromHost::Permission { request: r1, .. } = c1 else {
                panic!()
            };
            assert_eq!(r1.input["questions"][0]["allowOther"], false);
            host.answer(
                "ans-cur-1",
                &r1.tool_use_id,
                Decision::Allow {
                    updated_input: None,
                    updated_permissions: None,
                    structured_answers: Some(vec![QuestionAnswer {
                        selected: vec![1],
                        other: None,
                        notes: None,
                    }]),
                },
            );

            let c2 = host
                .wait_for(|f| {
                    matches!(f, FromHost::Permission { request, .. } if request.tool_use_id != r1.tool_use_id)
                })
                .await;
            let FromHost::Permission { request: r2, .. } = c2 else {
                panic!()
            };
            assert_eq!(r2.tool_name, ASK_USER_QUESTION);
            assert_eq!(r2.input["questions"][0]["header"], "Branch");
            assert_eq!(r2.input["questions"][0]["question"], "Target branch?");
            host.answer(
                "ans-cur-2",
                &r2.tool_use_id,
                Decision::Allow {
                    updated_input: None,
                    updated_permissions: None,
                    structured_answers: Some(vec![QuestionAnswer {
                        selected: vec![0],
                        other: None,
                        notes: None,
                    }]),
                },
            );

            host.wait_for(|f| {
                matches!(
                    f,
                    FromHost::Acp { message, .. }
                        if message.pointer("/result/stopReason").and_then(Value::as_str) == Some("end_turn")
                )
            })
            .await;
        },
    )
    .await;

    // Synthetic timeline note emitted for `cursor/create_plan`.
    assert!(frames.iter().any(|f| matches!(
        f,
        FromHost::Acp { message, .. }
            if message.pointer("/params/update/content/text").and_then(Value::as_str)
                == Some("1. Implement feature\n2. Run tests")
    )));
    assert_eq!(
        frames
            .iter()
            .filter(|f| matches!(f, FromHost::Permission { .. }))
            .count(),
        2
    );
}

// ---------------------------------------------------------------------------
// 11. Grok: select_auth_method (cached_token, never grok.com), withheld
//     /always-approve, _x.ai/exit_plan_mode, _x.ai/ask_user_question, _x.ai/mcp/elicit
// ---------------------------------------------------------------------------

#[tokio::test]
async fn grok_auth_selection_withheld_always_approve_plan_elicit_and_question() {
    let spec = AcpProvider::Grok.spec();
    let opts = base_options(Trust::Trusted);
    let plan = build_spawn_plan(spec, &opts, |_| None).expect("grok spawn plan");
    assert_eq!(plan.args, vec!["agent", "stdio"]);
    assert!(
        !plan.args.iter().any(|a| a.contains("always-approve")),
        "grok must never spawn with --always-approve"
    );

    let frames = run_scripted(
        spec,
        opts,
        "plan",
        |mut agent| async move {
            let init = agent.read_json().await.unwrap();
            assert_eq!(init["method"], "initialize");
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": init["id"],
                    "result": {
                        "protocolVersion": 1,
                        "agentCapabilities": {},
                        "authMethods": [
                            { "id": "grok.com", "name": "Sign in with Grok" },
                            { "id": "cached_token", "name": "Cached token" }
                        ],
                        "_meta": {
                            "modelState": {
                                "currentModelId": "grok-4.6",
                                "availableModels": [{
                                    "modelId": "grok-4.6",
                                    "name": "Grok 4.6",
                                    "_meta": {
                                        "supportsReasoningEffort": true,
                                        "reasoningEfforts": [{ "id": "high", "value": "high" }]
                                    }
                                }]
                            }
                        }
                    }
                }))
                .await;

            // Must select `cached_token`, never interactive `grok.com`.
            let auth = agent.read_json().await.unwrap();
            assert_eq!(auth["method"], "authenticate");
            assert_eq!(auth["params"]["methodId"], "cached_token");
            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": auth["id"], "result": {} }))
                .await;

            let open = agent.read_json().await.unwrap();
            assert_eq!(open["method"], "session/new");
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": open["id"],
                    "result": { "sessionId": "grk-1" }
                }))
                .await;

            let prompt = agent.read_json().await.unwrap();
            assert_eq!(prompt["method"], "session/prompt");

            // Withheld `/always-approve` must be stripped from commands update.
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": "grk-1",
                        "update": {
                            "sessionUpdate": "available_commands_update",
                            "availableCommands": [
                                { "name": "always-approve", "description": "Skip prompts" },
                                { "name": "compact", "description": "Compact context" }
                            ]
                        }
                    }
                }))
                .await;

            // `_x.ai/exit_plan_mode` settles abandoned + emits plan note.
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": "g-plan",
                    "method": "_x.ai/exit_plan_mode",
                    "params": {
                        "sessionId": "grk-1",
                        "toolCallId": "tc-plan",
                        "planContent": "Plan: migrate parser"
                    }
                }))
                .await;
            let plan_reply = agent.read_json().await.unwrap();
            assert_eq!(plan_reply["id"], "g-plan");
            assert_eq!(plan_reply["result"]["outcome"], "abandoned");

            // `_x.ai/mcp/elicit` URL mode fails closed with `-32602`.
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": "g-url",
                    "method": "_x.ai/mcp/elicit",
                    "params": {
                        "sessionId": "grk-1",
                        "serverName": "oauth",
                        "message": "Open browser",
                        "mode": "url"
                    }
                }))
                .await;
            let url_err = agent.read_json().await.unwrap();
            assert_eq!(url_err["id"], "g-url");
            assert_eq!(url_err["error"]["code"], -32602);

            // `_x.ai/ask_user_question` round-trips answers + annotations.
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": "g-ask",
                    "method": "_x.ai/ask_user_question",
                    "params": {
                        "sessionId": "grk-1",
                        "toolCallId": "tc-ask",
                        "questions": [
                            { "question": "DB?", "options": [{ "label": "Postgres" }, { "label": "SQLite" }] },
                            { "question": "Region?", "options": [{ "label": "US" }] }
                        ]
                    }
                }))
                .await;
            let ask_reply = agent.read_json().await.unwrap();
            assert_eq!(ask_reply["id"], "g-ask");
            assert_eq!(
                ask_reply["result"],
                json!({
                    "outcome": "accepted",
                    "answers": { "DB?": "SQLite", "Region?": "Other" },
                    "annotations": { "Region?": { "notes": "EU" } }
                })
            );

            // `_x.ai/mcp/elicit` form mode replies under `outcome: "accept"`.
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": "g-elicit",
                    "method": "_x.ai/mcp/elicit",
                    "params": {
                        "sessionId": "grk-1",
                        "serverName": "linear",
                        "message": "Select priority",
                        "mode": "form",
                        "requestedSchema": {
                            "type": "object",
                            "properties": {
                                "prio": { "type": "string", "enum": ["high", "low"] }
                            }
                        }
                    }
                }))
                .await;
            let elicit_reply = agent.read_json().await.unwrap();
            assert_eq!(elicit_reply["id"], "g-elicit");
            assert_eq!(
                elicit_reply["result"],
                json!({ "outcome": "accept", "content": { "prio": "high" } })
            );

            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": prompt["id"],
                    "result": { "stopReason": "end_turn" }
                }))
                .await;
            agent.exit(Some(0), None).await;
        },
        |host| async move {
            let q1 = host
                .wait_for(|f| {
                    matches!(f, FromHost::Permission { request, .. } if request.tool_name == ASK_USER_QUESTION)
                })
                .await;
            let FromHost::Permission { request: r1, .. } = q1 else {
                panic!()
            };
            assert_eq!(r1.input["questions"][0]["allowOther"], true);
            host.answer(
                "ans-g1",
                &r1.tool_use_id,
                Decision::Allow {
                    updated_input: None,
                    updated_permissions: None,
                    structured_answers: Some(vec![
                        QuestionAnswer {
                            selected: vec![1],
                            other: None,
                            notes: None,
                        },
                        QuestionAnswer {
                            selected: vec![],
                            other: Some("EU".into()),
                            notes: None,
                        },
                    ]),
                },
            );

            let q2 = host
                .wait_for(|f| {
                    matches!(f, FromHost::Permission { request, .. } if request.tool_use_id != r1.tool_use_id)
                })
                .await;
            let FromHost::Permission { request: r2, .. } = q2 else {
                panic!()
            };
            assert!(r2.input["questions"][0]["question"]
                .as_str()
                .unwrap()
                .contains("linear: Select priority"));
            host.answer(
                "ans-g2",
                &r2.tool_use_id,
                Decision::Allow {
                    updated_input: None,
                    updated_permissions: None,
                    structured_answers: Some(vec![QuestionAnswer {
                        selected: vec![0],
                        other: None,
                        notes: None,
                    }]),
                },
            );

            host.wait_for(|f| {
                matches!(
                    f,
                    FromHost::Acp { message, .. }
                        if message.pointer("/result/stopReason").and_then(Value::as_str) == Some("end_turn")
                )
            })
            .await;
        },
    )
    .await;

    // Synthetic timeline note emitted for `_x.ai/exit_plan_mode`.
    assert!(frames.iter().any(|f| matches!(
        f,
        FromHost::Acp { message, .. }
            if message.pointer("/params/update/content/text").and_then(Value::as_str)
                == Some("Plan: migrate parser")
    )));
    // Withheld `always-approve` command was stripped.
    let cmds = frames
        .iter()
        .find_map(|f| match f {
            FromHost::Acp { message, .. }
                if message
                    .pointer("/params/update/sessionUpdate")
                    .and_then(Value::as_str)
                    == Some("available_commands_update") =>
            {
                message
                    .pointer("/params/update/availableCommands")
                    .and_then(Value::as_array)
                    .cloned()
            }
            _ => None,
        })
        .expect("available_commands_update");
    assert_eq!(cmds.len(), 1);
    assert_eq!(cmds[0]["name"], "compact");
}
