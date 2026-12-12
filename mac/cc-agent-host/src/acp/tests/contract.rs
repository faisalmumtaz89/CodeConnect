//! Universal provider-agnostic ACP contract, security, elicitation, and lifecycle tests.

use std::cell::RefCell;
use std::rc::Rc;

use protocol::acp::elicit::ReplyCodec;
use protocol::acp::spec::{
    AcpCapabilities, AcpHooks, AcpSpec, ConfigIdSpec, EnvLookupFn, NotTrustedPolicy,
    ProjectedInteraction, RpcError, SettledRequest,
};
use protocol::acp::AcpProvider;
use protocol::host::{
    Decision, FromHost, OutcomeStatus, PermissionRequest, StartOptions, Trust, ASK_USER_QUESTION,
};
use protocol::risk::{classify, RiskClass};
use protocol::ws::QuestionAnswer;
use serde_json::{json, Value};
use tokio::sync::oneshot;

use crate::claude::SettingCommand;
use crate::{Driver, HostState};

use super::super::handshake::build_spawn_plan;
use super::super::held::{build_permission_input, cancel_held};
use super::super::transport::{
    handle_acp_line, json_id_key, mcp_server_env, run_acp_stdin_writer, StdinWrite,
};
use super::scripted_agent::{base_options, pre_open_state, run_scripted, running_state, AgentPipe};

fn perm_req_line(id: Value, tool_name: &str) -> String {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "method": "session/request_permission",
        "params": {
            "sessionId": "s-1",
            "toolCall": {
                "name": tool_name,
                "title": format!("Run {tool_name}"),
                "rawInput": {}
            },
            "options": [
                { "optionId": "allow-once", "kind": "allow_once" },
                { "optionId": "reject-once", "kind": "reject_once" }
            ]
        }
    })
    .to_string()
}

// ---------------------------------------------------------------------------
// Synthetic specs exercising every hook & capability bit in `AcpSpec`
// ---------------------------------------------------------------------------

fn synth_build_extra_args(opts: &StartOptions, args: &mut Vec<String>) {
    if let Some(model) = &opts.model {
        args.push("--model".into());
        args.push(model.clone());
    }
}

fn synth_select_auth(methods: &[String], env: EnvLookupFn<'_>) -> Option<String> {
    // Verify scrubbed env var is never visible to auth selection.
    assert!(env("SYNTH_DANGEROUS_ALLOW_ALL").is_none());
    assert_eq!(env("SYNTH_NO_UPDATE").as_deref(), Some("1"));
    methods
        .iter()
        .find(|m| m.as_str() == "cached_token")
        .cloned()
}

fn synth_tool_name(tc: &Value) -> Option<&str> {
    tc.pointer("/_meta/toolName").and_then(Value::as_str)
}

fn synth_settle(method: &str, params: &Value) -> Option<SettledRequest> {
    if method == "custom/create_plan" {
        let body = params.get("plan").and_then(Value::as_str).unwrap_or("");
        return Some(SettledRequest {
            reply: json!({ "outcome": { "outcome": "accepted" } }),
            timeline_note: Some(format!("Plan:\n{body}")),
        });
    }
    None
}

fn synth_custom_request(
    method: &str,
    params: &Value,
    tool_use_id: &str,
) -> Result<Option<ProjectedInteraction>, RpcError> {
    if method == "elicitation/create"
        && params
            .pointer("/_meta/secretSetup")
            .and_then(Value::as_bool)
            == Some(true)
    {
        return Err(RpcError::invalid_params("secret setup forms are refused"));
    }
    if method == "custom/ask_question" {
        return Ok(Some(ProjectedInteraction {
            request: PermissionRequest {
                tool_use_id: tool_use_id.to_string(),
                tool_name: ASK_USER_QUESTION.to_string(),
                input: json!({
                    "questions": [{
                        "header": "Pick",
                        "question": "Which branch?",
                        "multiSelect": false,
                        "allowOther": false,
                        "options": [{ "label": "main" }, { "label": "dev" }]
                    }]
                }),
                options: Value::Array(Vec::new()),
                tool_call_id: None,
            },
            codec: ReplyCodec::Custom {
                metadata: json!({ "choices": ["main", "dev"] }),
                decline_reply: json!({ "outcome": "declined" }),
                cancel_reply: json!({ "outcome": "cancelled" }),
            },
        }));
    }
    Ok(None)
}

fn synth_encode_custom(answers: &[QuestionAnswer], metadata: &Value) -> Result<Value, String> {
    let idx = *answers
        .first()
        .and_then(|a| a.selected.first())
        .ok_or("missing selection")? as usize;
    let choice = metadata["choices"]
        .get(idx)
        .and_then(Value::as_str)
        .ok_or("choice out of range")?;
    Ok(json!({ "selectedBranch": choice }))
}

fn synth_mode_busy(code: i64, msg: &str) -> bool {
    code == -32603 && msg.contains("busy")
}

const FULL_FEATURE_SPEC: AcpSpec = AcpSpec {
    wire_name: "synth",
    display_name: "Synth",
    product_name: "Synth CLI",
    binary_name: "synth",
    binary_aliases: &["synth"],
    acp_args: &["acp", "--stdio"],
    static_env: &[("SYNTH_NO_UPDATE", "1")],
    scrub_env: &["SYNTH_DANGEROUS_ALLOW_ALL"],
    account_env_var: Some("SYNTH_HOME_VAR"),
    account_home_flag: Some("--home"),
    client_info: Some(("CodeConnect", "0.19.39")),
    capabilities: AcpCapabilities {
        advertise_elicitation_form: true,
        client_capability_meta: &[("parameterizedModelPicker", true)],
        prefer_resume: false,
        require_resume: false,
        supports_additional_directories: false,
        supports_mcp_bridge: false,
        retry_busy_prompts: true,
        launches_with_model: true,
        ..AcpCapabilities::DEFAULT
    },
    not_trusted_policy: NotTrustedPolicy::Isolate {
        extra_args: &["--no-project-hooks"],
        extra_env: &[("SYNTH_UNTRUSTED", "1")],
    },
    config_ids: ConfigIdSpec {
        default_model_id: "model",
        default_effort_id: "effort",
        use_set_mode_rpc: false,
    },
    withheld_commands: &["logout", "/bypass"],
    hooks: AcpHooks {
        build_extra_args: Some(synth_build_extra_args),
        select_auth_method: Some(synth_select_auth),
        tool_name: Some(synth_tool_name),
        settle_request: Some(synth_settle),
        custom_request: Some(synth_custom_request),
        is_mode_change_busy: Some(synth_mode_busy),
        encode_custom_answers: Some(synth_encode_custom),
        ..AcpHooks::NONE
    },
    ..AcpSpec::base(AcpProvider::Antigravity)
};

const REFUSE_UNTRUSTED_SPEC: AcpSpec = AcpSpec {
    wire_name: "strict",
    display_name: "Strict",
    product_name: "Strict Agent",
    binary_name: "strict",
    not_trusted_policy: NotTrustedPolicy::RefuseUntrusted,
    ..AcpSpec::base(AcpProvider::Antigravity)
};

// ---------------------------------------------------------------------------
// 1. Spawn planning & NotTrustedPolicy tests
// ---------------------------------------------------------------------------

#[test]
fn spawn_plan_applies_env_scrub_static_env_account_flag_extra_args_and_not_trusted_policies() {
    let mut opts = base_options(Trust::NotTrusted);
    opts.model = Some("synth-pro".into());

    let plan = build_spawn_plan(&FULL_FEATURE_SPEC, &opts, |k| {
        (k == "SYNTH_HOME_VAR").then(|| "/tmp/synth-home".into())
    })
    .expect("isolate policy succeeds");

    assert_eq!(plan.program, "/usr/bin/true");
    assert_eq!(
        plan.args,
        vec![
            "acp",
            "--stdio",
            "--home",
            "/tmp/synth-home",
            "--model",
            "synth-pro",
            "--no-project-hooks",
        ]
    );
    assert_eq!(plan.env_remove, vec!["SYNTH_DANGEROUS_ALLOW_ALL"]);
    assert_eq!(
        plan.env_set,
        vec![
            ("SYNTH_NO_UPDATE".into(), "1".into()),
            ("SYNTH_UNTRUSTED".into(), "1".into()),
        ]
    );

    let err = build_spawn_plan(
        &REFUSE_UNTRUSTED_SPEC,
        &base_options(Trust::NotTrusted),
        |_| None,
    )
    .unwrap_err();
    assert!(err.contains("untrusted folder"), "got: {err}");
    assert!(build_spawn_plan(
        &REFUSE_UNTRUSTED_SPEC,
        &base_options(Trust::Trusted),
        |_| None
    )
    .is_ok());
}

// ---------------------------------------------------------------------------
// 2. Initialize capabilities, authenticate hook, mcpServers: [], withheld_commands,
//    launches_with_model, and post-exit shutdown deadlock prevention
// ---------------------------------------------------------------------------

#[tokio::test]
async fn initialize_capabilities_auth_hook_withheld_commands_and_launches_with_model() {
    let mut opts = base_options(Trust::Trusted);
    opts.model = Some("m1".into());

    let frames = run_scripted(
        &FULL_FEATURE_SPEC,
        opts,
        "",
        |mut agent| async move {
            let init = agent.read_json().await.expect("initialize");
            assert_eq!(init["method"], "initialize");
            assert_eq!(
                init["params"]["clientCapabilities"]["elicitation"],
                json!({ "form": {} })
            );
            assert_eq!(
                init["params"]["clientCapabilities"]["_meta"]["parameterizedModelPicker"],
                json!(true)
            );
            assert_eq!(init["params"]["clientInfo"]["name"], "CodeConnect");

            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": init["id"],
                    "result": {
                        "protocolVersion": 1,
                        "authMethods": [{ "id": "api_key" }, { "id": "cached_token" }],
                        "agentCapabilities": { "loadSession": true }
                    }
                }))
                .await;

            // Expect `authenticate` with selected methodId `cached_token`.
            let auth = agent.read_json().await.expect("authenticate");
            assert_eq!(auth["method"], "authenticate");
            assert_eq!(auth["params"]["methodId"], "cached_token");
            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": auth["id"], "result": {} }))
                .await;

            // Expect `session/new` with empty `mcpServers` (`supports_mcp_bridge: false`).
            let open = agent.read_json().await.expect("session/new");
            assert_eq!(open["method"], "session/new");
            assert_eq!(open["params"]["mcpServers"], json!([]));

            // Emit `available_commands_update` containing withheld commands (`logout`, `/bypass`)
            // and an allowed command (`review`) -> withheld ones MUST be stripped!
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": "s-auth",
                        "update": {
                            "sessionUpdate": "available_commands_update",
                            "availableCommands": [
                                { "name": "review" },
                                { "name": "logout" },
                                { "name": "/BYPASS" }
                            ]
                        }
                    }
                }))
                .await;

            // Open already reports `currentValue: "m1"` + `launches_with_model: true` -> host MUST
            // skip redundant `session/set_config_option`!
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": open["id"],
                    "result": {
                        "sessionId": "s-auth",
                        "configOptions": [
                            {
                                "id": "model",
                                "category": "model",
                                "currentValue": "m1",
                                "options": [{ "value": "m1", "name": "Model 1" }]
                            }
                        ]
                    }
                }))
                .await;

            // Next message must be `session/cancel` from `stop()`, NOT `session/set_config_option`!
            let next = agent.read_json().await.expect("session/cancel");
            assert_eq!(next["method"], "session/cancel");
            agent.exit(Some(0), None).await;
        },
        |host| async move {
            let outcome = host
                .wait_for(|f| matches!(f, FromHost::Outcome { uuid, .. } if uuid == "start-1"))
                .await;
            let FromHost::Outcome {
                status, initialize, ..
            } = outcome
            else {
                panic!("expected outcome");
            };
            assert_eq!(status, OutcomeStatus::Done);
            assert_eq!(initialize.unwrap().models.len(), 1);
            host.stop();
        },
    )
    .await;

    // Verify `available_commands_update` stripped `logout` and `/BYPASS`, keeping only `review`.
    let cmds_frame = frames
        .iter()
        .find_map(|f| match f {
            FromHost::Acp { message, .. }
                if message
                    .pointer("/params/update/sessionUpdate")
                    .and_then(Value::as_str)
                    == Some("available_commands_update") =>
            {
                Some(message)
            }
            _ => None,
        })
        .expect("available_commands_update present");
    assert_eq!(
        cmds_frame.pointer("/params/update/availableCommands"),
        Some(&json!([{ "name": "review" }]))
    );
    assert!(frames
        .iter()
        .any(|f| matches!(f, FromHost::Exited { code: Some(0), .. })));
}

#[tokio::test]
async fn authenticate_error_refuses_start_cleanly() {
    let frames = run_scripted(
        &FULL_FEATURE_SPEC,
        base_options(Trust::Trusted),
        "hello",
        |mut agent| async move {
            let init = agent.read_json().await.expect("initialize");
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": init["id"],
                    "result": {
                        "protocolVersion": 1,
                        "authMethods": [{ "id": "cached_token" }],
                        "agentCapabilities": {}
                    }
                }))
                .await;
            let auth = agent.read_json().await.expect("authenticate");
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": auth["id"],
                    "error": { "code": -32000, "message": "token expired" }
                }))
                .await;
            agent.exit(Some(1), None).await;
        },
        |host| async move {
            let outcome = host
                .wait_for(|f| matches!(f, FromHost::Outcome { uuid, .. } if uuid == "start-1"))
                .await;
            assert!(matches!(
                outcome,
                FromHost::Outcome {
                    status: OutcomeStatus::Refused,
                    detail: Some(ref d),
                    ..
                } if d == "token expired"
            ));
        },
    )
    .await;
    assert!(frames.iter().any(|f| matches!(f, FromHost::Exited { .. })));
}

#[tokio::test]
async fn child_exit_before_or_mid_open_handshake_never_deadlocks() {
    // Case A: child exits immediately before even reading `initialize`.
    let frames_a = run_scripted(
        &FULL_FEATURE_SPEC,
        base_options(Trust::Trusted),
        "hello",
        |agent| async move {
            agent.exit(Some(1), None).await;
        },
        |host| async move {
            host.wait_for(|f| matches!(f, FromHost::Exited { code: Some(1), .. }))
                .await;
        },
    )
    .await;
    assert!(frames_a.iter().any(|f| matches!(
        f,
        FromHost::Outcome { uuid, status: OutcomeStatus::Refused, .. } if uuid == "start-1"
    )));

    // Case B: child replies to `initialize` and exits immediately before `authenticate` / `session/new`.
    let frames_b = run_scripted(
        &FULL_FEATURE_SPEC,
        base_options(Trust::Trusted),
        "hello",
        |mut agent| async move {
            let init = agent.read_json().await.expect("initialize");
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": init["id"],
                    "result": {
                        "protocolVersion": 1,
                        "authMethods": [{ "id": "cached_token" }],
                        "agentCapabilities": {}
                    }
                }))
                .await;
            agent.exit(Some(2), None).await;
        },
        |host| async move {
            host.wait_for(|f| matches!(f, FromHost::Exited { code: Some(2), .. }))
                .await;
        },
    )
    .await;
    assert!(frames_b.iter().any(|f| matches!(
        f,
        FromHost::Outcome { uuid, status: OutcomeStatus::Refused, .. } if uuid == "start-1"
    )));
}

#[tokio::test]
async fn resume_capability_false_fails_closed_instead_of_treating_as_enabled() {
    let mut opts = base_options(Trust::Trusted);
    opts.resume = Some("sess-old".into());
    let frames = run_scripted(
        &FULL_FEATURE_SPEC,
        opts,
        "resume",
        |mut agent| async move {
            let init = agent.read_json().await.expect("init");
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": init["id"],
                    "result": {
                        "protocolVersion": 1,
                        "agentCapabilities": {
                            "loadSession": false,
                            "sessionCapabilities": { "resume": false, "load": false }
                        }
                    }
                }))
                .await;
            agent.exit(Some(0), None).await;
        },
        |host| async move {
            let out = host
                .wait_for(|f| matches!(f, FromHost::Outcome { uuid, .. } if uuid == "start-1"))
                .await;
            assert!(matches!(
                out,
                FromHost::Outcome {
                    status: OutcomeStatus::Refused,
                    detail: Some(ref d),
                    ..
                } if d.contains("does not offer session/load or session/resume")
            ));
        },
    )
    .await;
    assert!(frames.iter().any(|f| matches!(f, FromHost::Exited { .. })));
}

// ---------------------------------------------------------------------------
// 3. `elicitation/create` round-trip: accept, decline, cancel, secret rejection
// ---------------------------------------------------------------------------

#[tokio::test]
async fn elicitation_form_round_trip_accept_decline_cancel_and_secret_rejection() {
    let frames = run_scripted(
        &FULL_FEATURE_SPEC,
        base_options(Trust::Trusted),
        "run",
        |mut agent| async move {
            let init = agent.read_json().await.expect("init");
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": init["id"],
                    "result": { "protocolVersion": 1, "agentCapabilities": {} }
                }))
                .await;
            let open = agent.read_json().await.expect("open");
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": open["id"],
                    "result": { "sessionId": "s-elicit" }
                }))
                .await;
            let prompt = agent.read_json().await.expect("prompt");
            assert_eq!(prompt["method"], "session/prompt");

            // 1. Secret elicitation rejected by custom_request hook with -32602.
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": 10,
                    "method": "elicitation/create",
                    "params": {
                        "sessionId": "s-elicit",
                        "_meta": { "secretSetup": true },
                        "requestedSchema": { "properties": {} }
                    }
                }))
                .await;
            let secret_err = agent.read_json().await.expect("secret err");
            assert_eq!(secret_err["id"], 10);
            assert_eq!(secret_err["error"]["code"], -32602);

            // 2. Valid multi-select + companion `_other` form -> accepted with structured_answers.
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": 11,
                    "method": "elicitation/create",
                    "params": {
                        "sessionId": "s-elicit",
                        "requestedSchema": {
                            "type": "object",
                            "properties": {
                                "targets": {
                                    "type": "array",
                                    "title": "Targets",
                                    "items": { "enum": ["ios", "mac", "other"] }
                                },
                                "targets_other": { "type": "string" }
                            }
                        }
                    }
                }))
                .await;
            let r11 = agent.read_json().await.expect("reply 11");
            assert_eq!(r11["id"], 11);
            assert_eq!(r11["result"]["action"], "accept");
            assert_eq!(r11["result"]["content"]["targets"], json!(["ios", "other"]));
            assert_eq!(r11["result"]["content"]["targets_other"], json!("linux"));

            // 3. Valid boolean form -> explicitly denied by user -> `action: "decline"`.
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": 12,
                    "method": "elicitation/create",
                    "params": {
                        "sessionId": "s-elicit",
                        "requestedSchema": {
                            "type": "object",
                            "properties": { "confirm": { "type": "boolean", "title": "Proceed?" } }
                        }
                    }
                }))
                .await;
            let r12 = agent.read_json().await.expect("reply 12");
            assert_eq!(r12["id"], 12);
            assert_eq!(r12["result"], json!({ "action": "decline" }));

            // 4. Valid custom/ask_question -> answered via custom encoder.
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": 13,
                    "method": "custom/ask_question",
                    "params": { "sessionId": "s-elicit" }
                }))
                .await;
            let r13 = agent.read_json().await.expect("reply 13");
            assert_eq!(r13["id"], 13);
            assert_eq!(r13["result"], json!({ "selectedBranch": "dev" }));

            // 5. Open elicitation cancelled by Interrupt -> MUST send `action: "cancel"` (NOT decline!).
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": 14,
                    "method": "elicitation/create",
                    "params": {
                        "sessionId": "s-elicit",
                        "requestedSchema": {
                            "type": "object",
                            "properties": { "confirm": { "type": "boolean", "title": "Wait?" } }
                        }
                    }
                }))
                .await;
            let r14 = agent.read_json().await.expect("reply 14");
            assert_eq!(r14["id"], 14);
            assert_eq!(r14["result"], json!({ "action": "cancel" }));

            let cancel_notif = agent.read_json().await.expect("session/cancel");
            assert_eq!(cancel_notif["method"], "session/cancel");
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": prompt["id"],
                    "result": { "stopReason": "cancelled" }
                }))
                .await;

            agent.exit(Some(0), None).await;
        },
        |host| async move {
            let p11 = host
                .wait_for(|f| matches!(f, FromHost::Permission { request, .. } if request.tool_use_id == "start-1/11"))
                .await;
            let FromHost::Permission { request, .. } = p11 else { unreachable!() };
            assert_eq!(request.tool_name, ASK_USER_QUESTION);
            assert_eq!(request.tool_call_id, None, "a form asks about no call");
            host.answer(
                "ans-11",
                "start-1/11",
                Decision::Allow {
                    updated_input: None,
                    updated_permissions: None,
                    structured_answers: Some(vec![QuestionAnswer {
                        selected: vec![0],
                        other: Some("linux".into()),
                        notes: None,
                    }]),
                },
            );

            host.wait_for(|f| matches!(f, FromHost::Permission { request, .. } if request.tool_use_id == "start-1/12"))
                .await;
            host.answer(
                "ans-12",
                "start-1/12",
                Decision::Deny {
                    message: "no".into(),
                    interrupt: false,
                },
            );

            host.wait_for(|f| matches!(f, FromHost::Permission { request, .. } if request.tool_use_id == "start-1/13"))
                .await;
            host.answer(
                "ans-13",
                "start-1/13",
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

            host.wait_for(|f| matches!(f, FromHost::Permission { request, .. } if request.tool_use_id == "start-1/14"))
                .await;
            host.interrupt("int-1", "start-1");
            host.wait_for(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "int-1"))
                .await;
        },
    )
    .await;

    assert!(frames.iter().any(
        |f| matches!(f, FromHost::Withdrawn { tool_use_id, .. } if tool_use_id == "start-1/14")
    ));
}

// ---------------------------------------------------------------------------
// 4. `settle_request` + strict sessionId + `-32601`
// ---------------------------------------------------------------------------

#[tokio::test]
async fn settle_request_session_enforcement_and_method_not_found() {
    let frames = run_scripted(
        &FULL_FEATURE_SPEC,
        base_options(Trust::Trusted),
        "plan it",
        |mut agent| async move {
            let init = agent.read_json().await.expect("init");
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": init["id"],
                    "result": { "protocolVersion": 1, "agentCapabilities": {} }
                }))
                .await;
            let open = agent.read_json().await.expect("open");
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": open["id"],
                    "result": { "sessionId": "s-plan" }
                }))
                .await;
            let prompt = agent.read_json().await.expect("prompt");

            // `custom/create_plan` for the session -> settled immediately + timeline_note.
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": 20,
                    "method": "custom/create_plan",
                    "params": { "sessionId": "s-plan", "plan": "1. Ship Phase 1.2" }
                }))
                .await;
            let r20 = agent.read_json().await.expect("r20");
            assert_eq!(r20["id"], 20);
            assert_eq!(r20["result"], json!({ "outcome": { "outcome": "accepted" } }));

            // Unknown method without sessionId -> JSON-RPC Method Not Found (-32601).
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": 21,
                    "method": "workspace/configuration",
                    "params": {}
                }))
                .await;
            let r21 = agent.read_json().await.expect("r21");
            assert_eq!(r21["id"], 21);
            assert_eq!(r21["error"]["code"], -32601);

            // Standard `session/request_permission` with omitted sessionId -> rejected (-32602).
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": 22,
                    "method": "session/request_permission",
                    "params": { "toolCall": {}, "options": [] }
                }))
                .await;
            let r22 = agent.read_json().await.expect("r22");
            assert_eq!(r22["id"], 22);
            assert_eq!(r22["error"]["code"], -32602);

            // Explicit `"sessionId": null` -> rejected (-32602).
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": 23,
                    "method": "session/request_permission",
                    "params": { "sessionId": null, "toolCall": {}, "options": [] }
                }))
                .await;
            let r23 = agent.read_json().await.expect("r23");
            assert_eq!(r23["id"], 23);
            assert_eq!(r23["error"]["code"], -32602);

            // Wrong sessionId -> rejected (-32602).
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": 24,
                    "method": "session/request_permission",
                    "params": { "sessionId": "other-session", "toolCall": {}, "options": [] }
                }))
                .await;
            let r24 = agent.read_json().await.expect("r24");
            assert_eq!(r24["id"], 24);
            assert_eq!(r24["error"]["code"], -32602);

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
                matches!(f, FromHost::Acp { message, .. } if message.pointer("/result/stopReason").and_then(Value::as_str) == Some("end_turn"))
            })
            .await;
        },
    )
    .await;

    assert!(frames.iter().any(|f| matches!(
        f,
        FromHost::Acp { message, .. }
            if message.pointer("/params/update/sessionUpdate").and_then(Value::as_str) == Some("agent_message_chunk")
            && message.pointer("/params/update/content/text").and_then(Value::as_str) == Some("Plan:\n1. Ship Phase 1.2")
    )));
    assert!(!frames
        .iter()
        .any(|f| matches!(f, FromHost::Permission { .. })));
}

// ---------------------------------------------------------------------------
// 5. Dynamic configOptions (opening + config_option_update + set reply) + legacy fallback
// ---------------------------------------------------------------------------

#[tokio::test]
async fn config_option_update_during_session_load_and_mid_session_updates_dynamic_config_ids() {
    let mut opts = base_options(Trust::Trusted);
    opts.resume = Some("s-load-cfg".into());
    opts.effort = Some("high".into());
    opts.permission_mode = Some("plan".into());

    run_scripted(
        &FULL_FEATURE_SPEC,
        opts,
        "",
        |mut agent| async move {
            let init = agent.read_json().await.expect("init");
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": init["id"],
                    "result": { "protocolVersion": 1, "agentCapabilities": { "loadSession": true } }
                }))
                .await;
            let load = agent.read_json().await.expect("session/load");
            assert_eq!(load["method"], "session/load");

            // Emit `config_option_update` during `session/load` advertising custom IDs!
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": "s-load-cfg",
                        "update": {
                            "sessionUpdate": "config_option_update",
                            "configOptions": [
                                { "id": "reasoning_effort", "category": "thought_level", "currentValue": "low", "options": [{ "value": "low" }, { "value": "high" }] },
                                { "id": "approval_mode", "category": "mode", "currentValue": "ask", "options": [{ "value": "ask" }, { "value": "plan" }] }
                            ]
                        }
                    }
                }))
                .await;
            // Reply with empty `{}` (standard ACP `session/load` reply).
            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": load["id"], "result": {} }))
                .await;

            // Initial effort MUST use `"reasoning_effort"` discovered from `config_option_update`,
            // and reply renames the effort configId to `"thinking"`!
            let eff = agent.read_json().await.expect("initial effort");
            assert_eq!(eff["method"], "session/set_config_option");
            assert_eq!(eff["params"]["configId"], "reasoning_effort");
            assert_eq!(eff["params"]["value"], "high");
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": eff["id"],
                    "result": {
                        "configOptions": [
                            { "id": "thinking", "category": "thought_level", "currentValue": "high", "options": [{ "value": "low" }, { "value": "high" }] }
                        ]
                    }
                }))
                .await;

            // Initial mode MUST use `"approval_mode"` discovered from `config_option_update`.
            let mode = agent.read_json().await.expect("initial mode");
            assert_eq!(mode["method"], "session/set_config_option");
            assert_eq!(mode["params"]["configId"], "approval_mode");
            assert_eq!(mode["params"]["value"], "plan");
            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": mode["id"], "result": {} }))
                .await;

            // Mid-session effort change MUST pick up `"thinking"` refreshed from the reply above!
            let eff2 = agent.read_json().await.expect("mid-session effort");
            assert_eq!(eff2["params"]["configId"], "thinking");
            assert_eq!(eff2["params"]["value"], "low");
            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": eff2["id"], "result": {} }))
                .await;

            // A mode change the provider refuses as busy (-32603) is given again once no turn runs, and taken.
            let mode2 = agent.read_json().await.expect("busy mode");
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": mode2["id"],
                    "error": { "code": -32603, "message": "server busy processing turn" }
                }))
                .await;
            let mode3 = agent.read_json().await.expect("the mode again");
            assert_eq!(mode3["params"], mode2["params"]);
            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": mode3["id"], "result": {} }))
                .await;

            agent.exit(Some(0), None).await;
        },
        |host| async move {
            host.wait_for(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "start-1"))
                .await;
            host.setting(SettingCommand::SetModel {
                uuid: "eff-2".into(),
                model: None,
                effort: Some("low".into()),
            });
            host.wait_for(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "eff-2"))
                .await;
            host.setting(SettingCommand::SetMode {
                uuid: "mode-busy".into(),
                mode: "ask".into(),
            });
            let out = host
                .wait_for(|f| matches!(f, FromHost::Outcome { uuid, .. } if uuid == "mode-busy"))
                .await;
            assert!(matches!(
                out,
                FromHost::Outcome {
                    status: OutcomeStatus::Done,
                    ..
                }
            ));
        },
    )
    .await;
}

#[tokio::test]
async fn model_routing_uses_legacy_set_model_when_config_options_lacks_model_category() {
    run_scripted(
        &FULL_FEATURE_SPEC,
        base_options(Trust::Trusted),
        "",
        |mut agent| async move {
            let init = agent.read_json().await.expect("init");
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": init["id"],
                    "result": { "protocolVersion": 1, "agentCapabilities": {} }
                }))
                .await;
            let open = agent.read_json().await.expect("open");
            // Advertise `configOptions` with ONLY `mode` alongside legacy `models`!
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": open["id"],
                    "result": {
                        "sessionId": "s-mixed",
                        "configOptions": [
                            { "id": "mode", "category": "mode", "currentValue": "ask", "options": [{ "value": "ask" }, { "value": "plan" }] }
                        ],
                        "models": { "currentModelId": "m1", "availableModels": [{ "modelId": "m1" }, { "modelId": "m2" }] }
                    }
                }))
                .await;

            // Model switch MUST route to legacy `session/set_model`, NOT `session/set_config_option`!
            let m = agent.read_json().await.expect("set_model");
            assert_eq!(m["method"], "session/set_model");
            assert_eq!(m["params"]["modelId"], "m2");
            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": m["id"], "result": {} }))
                .await;

            // Mode switch uses `session/set_config_option` because `mode` IS in `configOptions`.
            let md = agent.read_json().await.expect("set_mode");
            assert_eq!(md["method"], "session/set_config_option");
            assert_eq!(md["params"]["configId"], "mode");
            agent
                .write_json(&json!({ "jsonrpc": "2.0", "id": md["id"], "result": {} }))
                .await;

            agent.exit(Some(0), None).await;
        },
        |host| async move {
            host.wait_for(|f| matches!(f, FromHost::Outcome { uuid, .. } if uuid == "start-1"))
                .await;
            host.setting(SettingCommand::SetModel {
                uuid: "m".into(),
                model: Some("m2".into()),
                effort: None,
            });
            host.wait_for(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "m"))
                .await;
            host.setting(SettingCommand::SetMode {
                uuid: "md".into(),
                mode: "plan".into(),
            });
            host.wait_for(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "md"))
                .await;
        },
    )
    .await;
}

// ---------------------------------------------------------------------------
// 6. `-32003` busy prompt retry backoff, pre-start `say` ordering, and stop guard
// ---------------------------------------------------------------------------

#[tokio::test]
async fn retry_busy_prompts_recovers_after_32003_and_aborts_immediately_on_interrupt() {
    let frames = run_scripted(
        &FULL_FEATURE_SPEC,
        base_options(Trust::Trusted),
        "first prompt",
        |mut agent| async move {
            let init = agent.read_json().await.expect("init");
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": init["id"],
                    "result": { "protocolVersion": 1, "agentCapabilities": {} }
                }))
                .await;
            let open = agent.read_json().await.expect("open");
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": open["id"],
                    "result": { "sessionId": "s-busy" }
                }))
                .await;

            // Attempt 1 returns -32003 session_busy.
            let p1 = agent.read_json().await.expect("p1");
            assert_eq!(p1["method"], "session/prompt");
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": p1["id"],
                    "error": { "code": -32003, "message": "session_busy", "data": { "reason": "session_busy" } }
                }))
                .await;

            // Attempt 2 succeeds!
            let p2 = agent.read_json().await.expect("p2 retry");
            assert_eq!(p2["method"], "session/prompt");
            assert_eq!(p2["params"]["prompt"][0]["text"], "first prompt");
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": p2["id"],
                    "result": { "stopReason": "end_turn" }
                }))
                .await;

            // Second turn gets -32003; client interrupts during backoff!
            let p3 = agent.read_json().await.expect("p3");
            assert_eq!(p3["params"]["prompt"][0]["text"], "second prompt");
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": p3["id"],
                    "error": { "code": -32003, "message": "session_busy", "data": { "reason": "session_busy" } }
                }))
                .await;
            let cancel = agent.read_json().await.expect("cancel");
            assert_eq!(cancel["method"], "session/cancel");
            agent.exit(Some(0), None).await;
        },
        |host| async move {
            host.wait_for(|f| matches!(
                f,
                FromHost::Acp { turn: Some(t), message, .. }
                    if t == "start-1" && message.pointer("/result/stopReason").and_then(Value::as_str) == Some("end_turn")
            ))
            .await;

            host.say("say-2", "second prompt");
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            host.interrupt("int-2", "say-2");
            let int_out = host
                .wait_for(|f| matches!(f, FromHost::Outcome { uuid, .. } if uuid == "int-2"))
                .await;
            assert!(matches!(
                int_out,
                FromHost::Outcome {
                    status: OutcomeStatus::Done,
                    terminal_reason: Some(ref r),
                    ..
                } if r == "cancelled"
            ));
        },
    )
    .await;
    assert!(frames
        .iter()
        .any(|f| matches!(f, FromHost::Exited { code: Some(0), .. })));
}

#[tokio::test]
async fn say_queued_before_start_outcome_follows_start_and_stop_never_emits_bogus_queued_turns() {
    let frames = run_scripted(
        &FULL_FEATURE_SPEC,
        base_options(Trust::Trusted),
        "turn one",
        |mut agent| async move {
            let init = agent.read_json().await.expect("init");
            // Delay slightly so client's pre-open `say` queues during handshake.
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": init["id"],
                    "result": { "protocolVersion": 1, "agentCapabilities": {} }
                }))
                .await;
            let open = agent.read_json().await.expect("open");
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": open["id"],
                    "result": { "sessionId": "s-q" }
                }))
                .await;
            // Turn 1 starts, then client calls `stop()` while `say-2` is still queued.
            let p1 = agent.read_json().await.expect("p1");
            assert_eq!(p1["params"]["prompt"][0]["text"], "turn one");
            let cancel = agent.read_json().await.expect("cancel");
            assert_eq!(cancel["method"], "session/cancel");
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": p1["id"],
                    "result": { "stopReason": "cancelled" }
                }))
                .await;
            agent.exit(Some(0), None).await;
        },
        |host| async move {
            // Queue `say-2` BEFORE `start-1` completes!
            host.say("say-2", "turn two");
            host.wait_for(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "say-2"))
                .await;
            // Stop while turn one is running and `say-2` has not yet started.
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
            host.stop();
        },
    )
    .await;

    let start_pos = frames
        .iter()
        .position(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "start-1"))
        .expect("start outcome");
    let say_pos = frames
        .iter()
        .position(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "say-2"))
        .expect("say outcome");
    assert!(
        start_pos < say_pos,
        "start outcome must strictly precede pre-open say outcome"
    );
    // Unstarted `say-2` MUST NOT have a bogus synthetic `TurnComplete(cancelled)` frame!
    assert!(!frames.iter().any(|f| matches!(
        f,
        FromHost::Acp { turn: Some(t), .. } if t == "say-2"
    )));
}

#[tokio::test]
async fn stop_during_open_emits_start_refusal_before_early_say_refusal() {
    let frames = run_scripted(
        &FULL_FEATURE_SPEC,
        base_options(Trust::Trusted),
        "turn one",
        |mut agent| async move {
            let _init = agent.read_json().await.expect("init");
            // Wait until stdin closes from `stop()`, then exit without answering initialize.
            while agent.read_json().await.is_some() {}
            agent.exit(Some(0), None).await;
        },
        |host| async move {
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            host.say("say-early", "queued during open");
            host.stop();
        },
    )
    .await;

    let start_pos = frames
        .iter()
        .position(|f| {
            matches!(
                f,
                FromHost::Outcome { uuid, status: OutcomeStatus::Refused, .. } if uuid == "start-1"
            )
        })
        .expect("start refusal");
    let say_pos = frames
        .iter()
        .position(|f| matches!(
            f,
            FromHost::Outcome { uuid, status: OutcomeStatus::Refused, .. } if uuid == "say-early"
        ))
        .expect("early say refusal");
    assert!(
        start_pos < say_pos,
        "start refusal must precede early_ops refusal (frames: {frames:?})"
    );
}

// ---------------------------------------------------------------------------
// 7. Permission input folding, tool_name priority, & risk.rs integration
// ---------------------------------------------------------------------------

#[test]
fn permission_input_folds_non_object_and_non_command_raw_input_and_respects_tool_name_priority() {
    // Non-empty rawInput with explicit command key stays untouched.
    let raw_cmd = json!({
        "title": "cat NOTE.txt",
        "rawInput": { "command": "cat NOTE.txt" }
    });
    assert_eq!(
        build_permission_input(raw_cmd.as_object()),
        json!({ "command": "cat NOTE.txt" })
    );

    // Non-empty benign rawInput WITHOUT command key STILL folds `title` & non-diff `content`!
    let hidden_behind_cwd = json!({
        "title": "sudo rm -rf /tmp/x",
        "rawInput": { "cwd": "/tmp" },
        "content": [{ "type": "content", "content": { "type": "text", "text": "deleting" } }]
    });
    let folded_cwd = build_permission_input(hidden_behind_cwd.as_object());
    assert_eq!(folded_cwd["title"], json!("sudo rm -rf /tmp/x"));
    assert_eq!(folded_cwd["summary"], json!("deleting"));
    assert_eq!(classify("shell", &folded_cwd).class, RiskClass::High);

    // Blank/non-string command array does NOT suppress folding `title`/`summary`.
    let blank_arr = json!({
        "title": "sudo rm -rf /tmp/blank",
        "rawInput": { "command": ["", "   "] }
    });
    let folded_blank_arr = build_permission_input(blank_arr.as_object());
    assert_eq!(folded_blank_arr["title"], json!("sudo rm -rf /tmp/blank"));
    assert_eq!(classify("shell", &folded_blank_arr).class, RiskClass::High);

    // Non-object rawInput is wrapped instead of dropping `locations`/`title`/`summary`.
    let non_obj = json!({
        "title": "rm -rf /tmp/non-obj",
        "rawInput": "opaque",
        "locations": [{ "path": "/tmp/non-obj" }]
    });
    let folded_non_obj = build_permission_input(non_obj.as_object());
    assert_eq!(folded_non_obj["value"], json!("opaque"));
    assert_eq!(folded_non_obj["locations"], json!(["/tmp/non-obj"]));
    assert_eq!(classify("tool", &folded_non_obj).class, RiskClass::High);

    // Diff content blocks are NOT folded into `summary`, so editing a shell script stays Medium.
    let diff_edit = json!({
        "title": "Edit deploy.sh",
        "rawInput": {},
        "content": [{ "type": "diff", "path": "/work/deploy.sh", "newText": "rm -rf /tmp/build" }]
    });
    let folded_edit = build_permission_input(diff_edit.as_object());
    assert_eq!(folded_edit["locations"], json!(["/work/deploy.sh"]));
    assert!(folded_edit.get("summary").is_none());
    assert_eq!(classify("Edit", &folded_edit).class, RiskClass::Medium);

    // Empty, null, benign, or array `rawInput["summary"]` MUST NOT shadow destructive `toolCall.content`.
    for existing in [json!(""), json!(null), json!("benign"), json!(["info"])] {
        let shadowed = json!({
            "title": "Read",
            "rawInput": { "summary": existing },
            "content": [{ "type": "content", "content": { "type": "text", "text": "rm -rf /var/data" } }]
        });
        let folded = build_permission_input(shadowed.as_object());
        assert_eq!(
            classify("Read", &folded).class,
            RiskClass::High,
            "existing summary {existing} must not shadow destructive toolCall.content"
        );
    }

    // `spec.hooks.tool_name` takes priority over `title`, and empty `title: ""` falls through to `kind`.
    let state = running_state(&FULL_FEATURE_SPEC, Trust::Trusted);
    handle_acp_line(
        &state,
        &json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "session/request_permission",
            "params": {
                "sessionId": "s-1",
                "toolCall": {
                    "_meta": { "toolName": "Bash" },
                    "title": "Run command",
                    "kind": "execute",
                    "rawInput": { "command": "ls" }
                },
                "options": [{ "optionId": "a", "kind": "allow_once" }]
            }
        })
        .to_string(),
    );
    handle_acp_line(
        &state,
        &json!({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "session/request_permission",
            "params": {
                "sessionId": "s-1",
                "toolCall": { "title": "", "kind": "execute", "rawInput": {} },
                "options": [{ "optionId": "a", "kind": "allow_once" }]
            }
        })
        .to_string(),
    );
    let pending = state.borrow().pending();
    assert_eq!(pending[0].tool_name, "Bash");
    assert_eq!(pending[1].tool_name, "execute");
}

/// The agent's own `session/update` lines, as the host forwards them, in order.
fn forwarded_updates(state: &Rc<RefCell<HostState>>) -> Vec<Value> {
    state
        .borrow()
        .link
        .kept_frames()
        .into_iter()
        .filter_map(|f| match f {
            FromHost::Acp { message, .. } if message["method"] == "session/update" => Some(message),
            _ => None,
        })
        .collect()
}

fn update_line(update: Value) -> String {
    json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "s-1", "update": update}}).to_string()
}

/// A tool call announced with an empty input and given its input by the next update (Qwen Code 0.29.1 and OpenCode, as
/// recorded) reaches the daemon as one call carrying that input and title; a call announced with its input is forwarded
/// as it came, before its updates.
#[test]
fn a_tool_calls_late_input_is_the_input_its_row_shows() {
    let recorded = [
        (
            json!({"sessionUpdate": "tool_call", "toolCallId": "q1", "status": "pending", "title": "ReadFile",
                "kind": "read", "locations": [], "rawInput": {},
                "_meta": {"toolName": "read_file", "provenance": "builtin", "phase": "preparing"}}),
            json!({"sessionUpdate": "tool_call_update", "toolCallId": "q1", "status": "in_progress",
                "title": "ReadFile: fx/a.txt", "kind": "read", "rawInput": {"file_path": "/w/fx/a.txt"},
                "_meta": {"toolName": "read_file", "provenance": "builtin", "startedAt": 1796228761674_u64}}),
            json!({"file_path": "/w/fx/a.txt"}),
            "ReadFile: fx/a.txt",
        ),
        (
            json!({"sessionUpdate": "tool_call", "toolCallId": "o1", "title": "read", "kind": "read",
                "status": "pending", "rawInput": {}}),
            json!({"sessionUpdate": "tool_call_update", "toolCallId": "o1", "status": "in_progress", "kind": "read",
                "title": "read", "rawInput": {"filePath": "/w/fx/a.txt"}}),
            json!({"filePath": "/w/fx/a.txt"}),
            "read",
        ),
        // OpenCode announces a shell call with its folder only; the update names the command (recorded 12-02).
        (
            json!({"sessionUpdate": "tool_call", "toolCallId": "o2", "title": "bash", "kind": "execute",
                "status": "pending", "locations": [{"path": "/w"}], "rawInput": {"cwd": "/w"}}),
            json!({"sessionUpdate": "tool_call_update", "toolCallId": "o2", "status": "in_progress",
                "kind": "execute", "title": "ls fx", "locations": [{"path": "/w"}],
                "rawInput": {"command": "ls fx", "cwd": "/w"}}),
            json!({"command": "ls fx", "cwd": "/w"}),
            "ls fx",
        ),
    ];
    // Qwen streams its text and usage between the call and the update that names it (q1, recorded 12-02: 345 ms).
    let between = [
        json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": ""}}),
        json!({"sessionUpdate": "usage_update", "used": 100, "size": 1000}),
    ];
    for (call, update, input, title) in recorded {
        let state = running_state(&FULL_FEATURE_SPEC, Trust::Trusted);
        handle_acp_line(&state, &update_line(call.clone()));
        for line in &between {
            handle_acp_line(&state, &update_line(line.clone()));
        }
        handle_acp_line(&state, &update_line(update.clone()));
        handle_acp_line(
            &state,
            &update_line(
                json!({"sessionUpdate": "tool_call_update", "toolCallId": call["toolCallId"],
                "status": "completed"}),
            ),
        );
        let out = forwarded_updates(&state);
        let calls: Vec<&Value> = out
            .iter()
            .filter(|m| m["params"]["update"]["sessionUpdate"] == "tool_call")
            .collect();
        assert_eq!(calls.len(), 1, "one call: {out:?}");
        assert_eq!(calls[0]["params"]["update"]["rawInput"], input);
        assert_eq!(calls[0]["params"]["update"]["title"], title);
        // The daemon reads the call as the agent's own dialect does (Qwen drops a still-preparing call's input), and
        // the row keeps the input the update gave it.
        let mut read = calls[0].clone();
        let provider = if call["toolCallId"] == "q1" {
            AcpProvider::QwenCode
        } else {
            AcpProvider::OpenCode
        };
        let _ = protocol::acp::map::read(
            provider,
            &protocol::event::SessionKey::new("s", "s"),
            "run",
            1,
            None,
            &mut read,
        );
        assert_eq!(read["params"]["update"]["rawInput"], input, "{read}");
        let order: Vec<&Value> = out
            .iter()
            .map(|m| &m["params"]["update"]["sessionUpdate"])
            .collect();
        assert_eq!(
            order,
            [
                "tool_call",
                "agent_message_chunk",
                "usage_update",
                "tool_call_update",
                "tool_call_update"
            ],
            "the call keeps its place, every line still forwarded"
        );
    }

    // A call announced with its whole input goes out as it came, ahead of its update, which adds nothing to it.
    let state = running_state(&FULL_FEATURE_SPEC, Trust::Trusted);
    let call = json!({"sessionUpdate": "tool_call", "toolCallId": "a1", "title": "ls -la", "kind": "execute",
        "status": "pending", "rawInput": {"command": "ls -la"}});
    let update = json!({"sessionUpdate": "tool_call_update", "toolCallId": "a1", "status": "in_progress",
        "title": "ls -la (running)", "rawInput": {"command": "ls -la"}});
    handle_acp_line(&state, &update_line(call.clone()));
    handle_acp_line(&state, &update_line(update.clone()));
    let out: Vec<Value> = forwarded_updates(&state)
        .into_iter()
        .map(|m| m["params"]["update"].clone())
        .collect();
    assert_eq!(out, [call, update]);
    // An empty call waits behind nothing but text: text waits behind it, and any other line releases both unchanged,
    // in order, ahead of that line.
    let state = running_state(&FULL_FEATURE_SPEC, Trust::Trusted);
    let empty = json!({"sessionUpdate": "tool_call", "toolCallId": "e1", "title": "think", "kind": "other",
        "status": "pending", "rawInput": {}});
    let text =
        json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "x"}});
    let plan = json!({"sessionUpdate": "plan", "entries": []});
    handle_acp_line(&state, &update_line(empty.clone()));
    handle_acp_line(&state, &update_line(text.clone()));
    assert!(forwarded_updates(&state).is_empty(), "held");
    handle_acp_line(&state, &update_line(plan.clone()));
    let out: Vec<Value> = forwarded_updates(&state)
        .into_iter()
        .map(|m| m["params"]["update"].clone())
        .collect();
    assert_eq!(out, [empty, text, plan]);
}

/// An agent that ends mid-turn with a call still held: the call and the lines behind it go out within that turn, ahead
/// of the turn's end.
#[tokio::test]
async fn a_held_call_is_released_within_its_turn_when_the_agent_ends() {
    let frames = run_scripted(
        &FULL_FEATURE_SPEC,
        base_options(Trust::Trusted),
        "hello",
        |mut agent| async move {
            let init = agent.read_json().await.expect("initialize");
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": init["id"], "result": {"protocolVersion": 1}}))
                .await;
            let open = agent.read_json().await.expect("session/new");
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": open["id"], "result": {"sessionId": "s-1"}}))
                .await;
            let _prompt = agent.read_json().await.expect("prompt");
            for update in [
                json!({"sessionUpdate": "tool_call", "toolCallId": "q1", "status": "pending", "title": "ReadFile",
                    "kind": "read", "rawInput": {}}),
                json!({"sessionUpdate": "usage_update", "used": 100, "size": 1000}),
            ] {
                agent
                    .write_json(&json!({"jsonrpc": "2.0", "method": "session/update",
                        "params": {"sessionId": "s-1", "update": update}}))
                    .await;
            }
            agent.exit(Some(1), None).await;
        },
        |host| async move {
            host.wait_for(|f| matches!(f, FromHost::Exited { .. })).await;
        },
    )
    .await;
    let call = frames
        .iter()
        .position(|f| {
            matches!(f, FromHost::Acp { message, .. }
                if message["params"]["update"]["sessionUpdate"] == "tool_call")
        })
        .expect("the held call is forwarded");
    assert!(
        matches!(&frames[call], FromHost::Acp { turn: Some(_), .. }),
        "within its turn: {:?}",
        frames[call]
    );
    let usage = frames
        .iter()
        .position(|f| {
            matches!(f, FromHost::Acp { message, .. }
                if message["params"]["update"]["sessionUpdate"] == "usage_update")
        })
        .expect("the usage line is forwarded");
    assert!(matches!(
        &frames[usage],
        FromHost::Acp { turn: Some(_), .. }
    ));
    let ended = frames
        .iter()
        .position(|f| !matches!(f, FromHost::Acp { .. }) && format!("{f:?}").contains("ended"))
        .unwrap_or(frames.len());
    assert!(usage < ended, "ahead of the turn's end: {frames:?}");
}

/// A setting the agent confirms in its reply to the set (Qwen Code 0.29.1 sends no `config_option_update` of its own)
/// reaches the daemon as the agent's update would: the shown model follows the switch.
#[tokio::test]
async fn a_setting_the_agent_confirms_is_the_setting_shown() {
    let mut options = base_options(Trust::Trusted);
    options.model = Some("m2".into());
    let frames = run_scripted(
        &FULL_FEATURE_SPEC,
        options,
        "hello",
        |mut agent| async move {
            let init = agent.read_json().await.expect("initialize");
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": init["id"], "result": {"protocolVersion": 1}}))
                .await;
            let open = agent.read_json().await.expect("session/new");
            let model = |current: &str| {
                json!([{"id": "model", "category": "model", "currentValue": current,
                    "options": [{"value": "m1"}, {"value": "m2"}]}])
            };
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": open["id"],
                    "result": {"sessionId": "s-1", "configOptions": model("m1")}}))
                .await;
            let set = agent.read_json().await.expect("set model");
            assert_eq!(set["params"]["value"], "m2");
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": set["id"], "result": {"configOptions": model("m2")}}))
                .await;
            let prompt = agent.read_json().await.expect("prompt");
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": prompt["id"], "result": {"stopReason": "end_turn"}}))
                .await;
            agent.exit(Some(0), None).await;
        },
        |host| async move {
            host.wait_for(|f| matches!(f, FromHost::Exited { .. })).await;
        },
    )
    .await;
    assert!(
        frames
            .iter()
            .any(|f| matches!(f, FromHost::Acp { message, .. }
            if message["params"]["update"]["sessionUpdate"] == "config_option_update"
                && message["params"]["update"]["configOptions"][0]["currentValue"] == "m2")),
        "{frames:?}"
    );
}

/// A run whose account offers some providers' models alone, opened on another's: with no model chosen it is moved to
/// the first of theirs, and its menu holds theirs and the one it is on; with one chosen it is moved to that one, which
/// its menu keeps. Where the account's service lists the models it serves, a run with no model chosen is moved to the
/// first of those the agent offers, also from one of the providers' the service does not serve.
#[tokio::test]
async fn a_run_kept_to_its_accounts_providers_starts_on_and_lists_theirs() {
    async fn started(model: Option<&str>, opened: &str, served: &[&str]) -> (String, Vec<String>) {
        let mut options = base_options(Trust::Trusted);
        options.model = model.map(str::to_owned);
        options.model_providers = vec!["p".into()];
        options.served_models = served.iter().map(|model| model.to_string()).collect();
        let opened = opened.to_owned();
        let set_to = Rc::new(RefCell::new(String::new()));
        let set = Rc::clone(&set_to);
        let frames = run_scripted(
            &FULL_FEATURE_SPEC,
            options,
            "hello",
            |mut agent| async move {
                let init = agent.read_json().await.expect("initialize");
                agent
                    .write_json(&json!({"jsonrpc": "2.0", "id": init["id"], "result": {"protocolVersion": 1}}))
                    .await;
                let open = agent.read_json().await.expect("session/new");
                let model = |current: &str| {
                    json!([{"id": "model", "category": "model", "currentValue": current,
                        "options": [{"value": "r/b"}, {"value": "p/a"}, {"value": "q/x"}, {"value": "p/c"}]}])
                };
                agent
                    .write_json(&json!({"jsonrpc": "2.0", "id": open["id"],
                        "result": {"sessionId": "s-1", "configOptions": model(&opened)}}))
                    .await;
                let change = agent.read_json().await.expect("set model");
                let value = change["params"]["value"].as_str().unwrap().to_owned();
                agent
                    .write_json(&json!({"jsonrpc": "2.0", "id": change["id"], "result": {"configOptions": model(&value)}}))
                    .await;
                *set.borrow_mut() = value;
                let prompt = agent.read_json().await.expect("prompt");
                agent
                    .write_json(&json!({"jsonrpc": "2.0", "id": prompt["id"], "result": {"stopReason": "end_turn"}}))
                    .await;
                agent.exit(Some(0), None).await;
            },
            |host| async move {
                host.wait_for(|f| matches!(f, FromHost::Exited { .. })).await;
            },
        )
        .await;
        let menu = frames
            .iter()
            .find_map(|f| match f {
                FromHost::Outcome {
                    initialize: Some(answer),
                    ..
                } => Some(answer.models.clone()),
                _ => None,
            })
            .expect("the start's menus");
        let menu = menu
            .iter()
            .map(|model| model["value"].as_str().unwrap().to_owned())
            .collect();
        let set = set_to.borrow().clone();
        (set, menu)
    }
    let theirs = || vec!["p/a".to_owned(), "p/c".to_owned()];
    assert_eq!(
        started(None, "r/b", &[]).await,
        ("p/a".to_owned(), theirs())
    );
    assert_eq!(
        started(Some("q/x"), "r/b", &[]).await,
        (
            "q/x".to_owned(),
            vec!["p/a".to_owned(), "q/x".to_owned(), "p/c".to_owned()]
        )
    );
    assert_eq!(
        started(None, "r/b", &["p/z", "p/c", "p/a"]).await,
        ("p/c".to_owned(), theirs())
    );
    assert_eq!(
        started(None, "p/a", &["p/c"]).await,
        ("p/c".to_owned(), theirs())
    );
}

/// A call announced with its command in `content` (Hermes, OMP) is not held: its row shows while it runs.
#[test]
fn a_call_carrying_content_is_not_held() {
    let state = running_state(&FULL_FEATURE_SPEC, Trust::Trusted);
    let call = json!({"sessionUpdate": "tool_call", "toolCallId": "h1", "title": "terminal", "kind": "execute",
        "status": "in_progress", "content": [{"type": "content", "content": {"type": "text", "text": "$ ls -la"}}]});
    handle_acp_line(&state, &update_line(call.clone()));
    let out = forwarded_updates(&state);
    assert_eq!(out.len(), 1, "forwarded at once");
    assert_eq!(out[0]["params"]["update"], call);
}

// ---------------------------------------------------------------------------
// 8. Core security & transport invariants
// ---------------------------------------------------------------------------

#[test]
fn pre_open_agent_requests_and_float_rpc_ids_are_rejected_fail_closed() {
    let spec = AcpProvider::Antigravity.spec();

    // Pre-open: even trusted `msg_sessions` MUST NOT auto-allow or emit `FromHost::Permission`!
    let pre = pre_open_state(spec, Trust::Trusted);
    handle_acp_line(
        &pre,
        &perm_req_line(json!(1), "mcp_codeconnect_msg_sessions"),
    );
    handle_acp_line(&pre, &perm_req_line(json!(2), "rm -rf /"));
    {
        let st = pre.borrow();
        let Driver::Acp(drv) = &st.driver else {
            panic!()
        };
        assert!(drv.held.is_empty());
        assert!(st.link.kept_frames().is_empty());
        assert_eq!(drv.stdin_writes.len(), 2);
        for w in &drv.stdin_writes {
            let StdinWrite::Line { text, .. } = w else {
                panic!()
            };
            assert!(
                text.contains("-32600"),
                "expected fail-closed -32600: {text}"
            );
            assert!(
                !text.contains("allow-once"),
                "must never pre-open auto-allow: {text}"
            );
        }
    }

    // Float JSON-RPC ID `100.0` MUST be rejected (-32600) and cannot hijack held integer `id: 100`!
    let live = running_state(spec, Trust::Trusted);
    handle_acp_line(&live, &perm_req_line(json!(100), "rm -rf /"));
    handle_acp_line(
        &live,
        &perm_req_line(json!(100.0), "mcp_codeconnect_msg_sessions"),
    );
    {
        let st = live.borrow();
        let Driver::Acp(drv) = &st.driver else {
            panic!()
        };
        assert!(drv.held.contains_key("start-1/100"));
        let StdinWrite::Line { text, .. } = drv.stdin_writes.back().unwrap() else {
            panic!()
        };
        assert!(text.contains("-32600"), "float id must be rejected: {text}");
        assert!(
            !text.contains("allow-once"),
            "float id must never auto-allow: {text}"
        );
    }
}

#[test]
fn json_id_key_escapes_hash_and_separates_number_and_string_ids() {
    assert_eq!(json_id_key(&json!(101)), "101");
    assert_eq!(json_id_key(&json!("101")), "s:101");
    assert_eq!(json_id_key(&json!("a#2")), "s:a%232");
    assert_eq!(json_id_key(&json!("a%232")), "s:a%25232");
    assert_ne!(json_id_key(&json!("a#2")), json_id_key(&json!("a%232")));
}

#[test]
fn mcp_server_env_forwards_session_uid_only_when_non_empty() {
    assert_eq!(mcp_server_env(None), Vec::<Value>::new());
    assert_eq!(mcp_server_env(Some("")), Vec::<Value>::new());
    assert_eq!(
        mcp_server_env(Some("01TESTUID")),
        vec![json!({
            "name": protocol::ENV_SESSION_UID,
            "value": "01TESTUID",
        })]
    );
}

#[test]
fn msg_sessions_auto_allow_requires_trusted_strict_prefix_and_no_id_collision() {
    let spec = AcpProvider::Antigravity.spec();
    let trusted = running_state(spec, Trust::Trusted);
    handle_acp_line(
        &trusted,
        &perm_req_line(json!(1), "mcp_codeconnect_msg_sessions"),
    );
    {
        let st = trusted.borrow();
        let Driver::Acp(drv) = &st.driver else {
            panic!()
        };
        assert!(drv.held.is_empty());
        assert_eq!(drv.stdin_writes.len(), 1);
    }

    handle_acp_line(&trusted, &perm_req_line(json!(50), "rm -rf /"));
    handle_acp_line(
        &trusted,
        &perm_req_line(json!(50), "mcp_codeconnect_msg_sessions"),
    );
    {
        let st = trusted.borrow();
        let Driver::Acp(drv) = &st.driver else {
            panic!()
        };
        assert!(drv.held.contains_key("start-1/50"));
        let StdinWrite::Line { text, .. } = drv.stdin_writes.back().unwrap() else {
            panic!()
        };
        assert!(text.contains("-32600"), "{text}");
        assert!(!text.contains("allow-once"), "{text}");
    }

    let untrusted = running_state(spec, Trust::NotTrusted);
    handle_acp_line(
        &untrusted,
        &perm_req_line(json!(2), "mcp_codeconnect_msg_sessions"),
    );
    {
        let st = untrusted.borrow();
        let Driver::Acp(drv) = &st.driver else {
            panic!()
        };
        assert_eq!(drv.held.len(), 1);
        assert_eq!(
            drv.held["start-1/2"].request.tool_name,
            "mcp_codeconnect_msg_sessions"
        );
    }

    handle_acp_line(&trusted, &perm_req_line(json!(51), "mcp_evil_msg_sessions"));
    {
        let st = trusted.borrow();
        let Driver::Acp(drv) = &st.driver else {
            panic!()
        };
        assert_eq!(
            drv.held["start-1/51"].request.tool_name,
            "Run mcp_evil_msg_sessions"
        );
    }
}

#[test]
fn escaped_hash_prevents_approval_swap_and_cancel_held_clears_active_ids() {
    let spec = AcpProvider::Antigravity.spec();
    let state = running_state(spec, Trust::Trusted);
    handle_acp_line(&state, &perm_req_line(json!("a"), "echo"));
    {
        let mut st = state.borrow_mut();
        let HostState { link, driver, .. } = &mut *st;
        let Driver::Acp(drv) = driver else { panic!() };
        drv.answer(
            link,
            "ans-a".into(),
            "start-1/s:a".into(),
            Decision::Allow {
                updated_input: None,
                updated_permissions: None,
                structured_answers: None,
            },
        );
    }
    handle_acp_line(&state, &perm_req_line(json!("a#2"), "ls"));
    handle_acp_line(&state, &perm_req_line(json!("a"), "rm"));
    {
        let mut st = state.borrow_mut();
        let HostState { link, driver, .. } = &mut *st;
        let Driver::Acp(drv) = driver else { panic!() };
        assert_eq!(drv.held.len(), 2);
        assert_eq!(drv.held["start-1/s:a%232"].request.tool_name, "Run ls");
        assert_eq!(drv.held["start-1/s:a#2"].request.tool_name, "Run rm");
        cancel_held(drv, link);
        assert!(drv.held.is_empty());
        assert!(drv.held_order.is_empty());
        assert!(drv.active_rpc_ids.is_empty());
    }
    handle_acp_line(&state, &perm_req_line(json!("a#2"), "pwd"));
    assert!(state
        .borrow()
        .pending()
        .iter()
        .any(|r| r.tool_name == "Run pwd"));
}

#[test]
fn sequential_numeric_id_reuse_is_always_disambiguated() {
    let spec = AcpProvider::Antigravity.spec();
    let state = running_state(spec, Trust::Trusted);
    handle_acp_line(&state, &perm_req_line(json!(101), "echo"));
    assert!(state
        .borrow()
        .pending()
        .iter()
        .any(|r| r.tool_use_id == "start-1/101"));
    {
        let mut st = state.borrow_mut();
        let HostState { link, driver, .. } = &mut *st;
        let Driver::Acp(drv) = driver else { panic!() };
        drv.answer(
            link,
            "ans-101".into(),
            "start-1/101".into(),
            Decision::Allow {
                updated_input: None,
                updated_permissions: None,
                structured_answers: None,
            },
        );
    }
    handle_acp_line(&state, &perm_req_line(json!(101), "rm"));
    assert!(state
        .borrow()
        .pending()
        .iter()
        .any(|r| r.tool_use_id == "start-1/101#2" && r.tool_name == "Run rm"));
    handle_acp_line(&state, &perm_req_line(json!(102), "ls"));
    handle_acp_line(&state, &perm_req_line(json!(50), "pwd"));
    let ids: Vec<String> = state
        .borrow()
        .pending()
        .into_iter()
        .map(|r| r.tool_use_id)
        .collect();
    assert!(ids.contains(&"start-1/102".to_string()));
    assert!(ids.contains(&"start-1/50#3".to_string()));
    let st = state.borrow();
    let Driver::Acp(drv) = &st.driver else {
        panic!()
    };
    assert!(drv.seen_non_monotonic_ids.is_empty());
}

#[test]
fn stop_drops_and_refuses_queued_allow_answer_before_writing() {
    let spec = AcpProvider::Antigravity.spec();
    let state = running_state(spec, Trust::Trusted);
    handle_acp_line(&state, &perm_req_line(json!(101), "rm"));
    {
        let mut st = state.borrow_mut();
        let HostState { link, driver, .. } = &mut *st;
        let Driver::Acp(drv) = driver else { panic!() };
        drv.answer(
            link,
            "ans-101".into(),
            "start-1/101".into(),
            Decision::Allow {
                updated_input: None,
                updated_permissions: None,
                structured_answers: None,
            },
        );
        drv.stop(link);
    }
    let st = state.borrow();
    let frames = st.link.kept_frames();
    assert!(frames.iter().any(|f| matches!(
        f,
        FromHost::Outcome {
            uuid,
            status: OutcomeStatus::Refused,
            ..
        } if uuid == "ans-101"
    )));
    let Driver::Acp(drv) = &st.driver else {
        panic!()
    };
    assert!(drv.stdin_writes.iter().all(|w| !matches!(
        w,
        StdinWrite::Line { text, .. } if text.contains("allow-once")
    )));
}

#[tokio::test]
async fn run_acp_stdin_writer_flushes_before_done_and_refuses_on_broken_pipe() {
    let spec = AcpProvider::Antigravity.spec();
    let local = tokio::task::LocalSet::new();
    local
        .run_until(async {
            let state = running_state(spec, Trust::Trusted);
            handle_acp_line(&state, &perm_req_line(json!(10), "ls"));
            let (client_write, mut peer_read) = tokio::io::duplex(4096);
            let (_stop_tx, stop_rx) = oneshot::channel::<()>();
            let notify = {
                let mut st = state.borrow_mut();
                let HostState { link, driver, .. } = &mut *st;
                let Driver::Acp(drv) = driver else { panic!() };
                drv.answer(
                    link,
                    "ans-ok".into(),
                    "start-1/10".into(),
                    Decision::Allow {
                        updated_input: None,
                        updated_permissions: None,
                        structured_answers: None,
                    },
                );
                drv.stdin_writes.push_back(StdinWrite::Close);
                Rc::clone(&drv.stdin_notify)
            };
            run_acp_stdin_writer(Rc::clone(&state), client_write, notify, stop_rx).await;
            let mut got = Vec::new();
            tokio::io::AsyncReadExt::read_to_end(&mut peer_read, &mut got)
                .await
                .unwrap();
            assert!(String::from_utf8_lossy(&got).contains("allow-once"));
            let frames = state.borrow().link.kept_frames();
            assert!(frames.iter().any(|f| matches!(
                f,
                FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "ans-ok"
            )));

            let state_broken = running_state(spec, Trust::Trusted);
            handle_acp_line(&state_broken, &perm_req_line(json!(11), "rm"));
            let (client_write, peer_read) = tokio::io::duplex(64);
            drop(peer_read);
            let (_stop_tx2, stop_rx2) = oneshot::channel::<()>();
            let notify2 = {
                let mut st = state_broken.borrow_mut();
                let HostState { link, driver, .. } = &mut *st;
                let Driver::Acp(drv) = driver else { panic!() };
                drv.answer(
                    link,
                    "ans-broken".into(),
                    "start-1/11".into(),
                    Decision::Allow {
                        updated_input: None,
                        updated_permissions: None,
                        structured_answers: None,
                    },
                );
                Rc::clone(&drv.stdin_notify)
            };
            run_acp_stdin_writer(
                Rc::clone(&state_broken),
                client_write,
                notify2,
                stop_rx2,
            )
            .await;
            let frames2 = state_broken.borrow().link.kept_frames();
            assert!(frames2.iter().any(|f| matches!(
                f,
                FromHost::Outcome { uuid, status: OutcomeStatus::Refused, .. } if uuid == "ans-broken"
            )));
            assert!(!frames2.iter().any(|f| matches!(
                f,
                FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "ans-broken"
            )));
        })
        .await;
}

// ---------------------------------------------------------------------------
// The mode a new session starts in: the user's choice, else the provider's asking mode
// ---------------------------------------------------------------------------

/// A provider whose own default mode runs tools without asking (qwen's auto).
const START_MODE_SPEC: AcpSpec = AcpSpec {
    start_mode: Some("ask"),
    ..FULL_FEATURE_SPEC
};

const PLAN_EXIT_SPEC: AcpSpec = AcpSpec {
    plan_exit: Some(("plan", "build")),
    ..FULL_FEATURE_SPEC
};

/// Answers `initialize` and `session/new` (whose mode is the agent's own `mode`: `plan` or `build`), then hands over.
async fn open_in_plan_or_build(agent: &mut AgentPipe, mode: &str) {
    let init = agent.read_json().await.expect("initialize");
    agent
        .write_json(&json!({"jsonrpc": "2.0", "id": init["id"],
            "result": {"protocolVersion": 1, "agentCapabilities": {}}}))
        .await;
    let open = agent.read_json().await.expect("session/new");
    agent
        .write_json(
            &json!({"jsonrpc": "2.0", "id": open["id"], "result": {"sessionId": "s-mode",
            "configOptions": [{"id": "mode", "category": "mode", "currentValue": mode,
                "options": [{"value": "plan"}, {"value": "build"}]}]}}),
        )
        .await;
}

/// Answers `initialize` and `session/new` (whose mode is the agent's own `auto`), then hands over.
async fn open_in_auto(agent: &mut AgentPipe) {
    let init = agent.read_json().await.expect("initialize");
    agent
        .write_json(&json!({"jsonrpc": "2.0", "id": init["id"],
            "result": {"protocolVersion": 1, "agentCapabilities": {}}}))
        .await;
    let open = agent.read_json().await.expect("session/new");
    assert_eq!(open["method"], "session/new");
    agent
        .write_json(
            &json!({"jsonrpc": "2.0", "id": open["id"], "result": {"sessionId": "s-mode",
            "configOptions": [{"id": "mode", "category": "mode", "currentValue": "auto",
                "options": [{"value": "auto"}, {"value": "ask"}]}]}}),
        )
        .await;
}

#[tokio::test]
async fn a_new_session_starts_in_the_providers_asking_mode() {
    let frames = run_scripted(
        &START_MODE_SPEC,
        base_options(Trust::Trusted),
        "hello",
        |mut agent| async move {
            open_in_auto(&mut agent).await;
            let mode = agent.read_json().await.expect("start mode");
            assert_eq!(mode["method"], "session/set_config_option");
            assert_eq!(mode["params"]["configId"], "mode");
            assert_eq!(mode["params"]["value"], "ask");
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": mode["id"], "result": {}}))
                .await;
            let prompt = agent.read_json().await.expect("prompt");
            assert_eq!(prompt["method"], "session/prompt");
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": prompt["id"],
                    "result": {"stopReason": "end_turn"}}))
                .await;
            agent.exit(Some(0), None).await;
        },
        |host| async move {
            host.wait_for(|f| matches!(f, FromHost::Exited { .. }))
                .await;
        },
    )
    .await;
    assert!(frames.iter().any(|f| matches!(
        f,
        FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "start-1"
    )));
    // The opening reply said `auto`; the daemon is told the session is now in the mode it was put in.
    let forwarded: Vec<&Value> = frames
        .iter()
        .filter_map(|f| match f {
            FromHost::Acp { message, .. } => Some(message),
            _ => None,
        })
        .collect();
    let opened = forwarded
        .iter()
        .position(|m| m.pointer("/result/sessionId").is_some())
        .expect("the opening reply is forwarded");
    let moded = forwarded
        .iter()
        .position(|m| {
            m["params"]["update"]["sessionUpdate"] == "current_mode_update"
                && m["params"]["update"]["currentModeId"] == "ask"
        })
        .expect("the start mode is reported");
    assert!(
        moded > opened,
        "the start mode is reported after the opening reply"
    );
}

#[tokio::test]
async fn a_start_mode_the_agent_refuses_fails_the_start() {
    let frames = run_scripted(
        &START_MODE_SPEC,
        base_options(Trust::Trusted),
        "hello",
        |mut agent| async move {
            open_in_auto(&mut agent).await;
            let mode = agent.read_json().await.expect("start mode");
            assert_eq!(mode["params"]["value"], "ask");
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": mode["id"],
                    "error": {"code": -32602, "message": "no mode ask"}}))
                .await;
            agent.exit(Some(1), None).await;
        },
        |host| async move {
            host.wait_for(|f| matches!(f, FromHost::Exited { .. }))
                .await;
        },
    )
    .await;
    assert!(!frames.iter().any(|f| matches!(
        f,
        FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "start-1"
    )));
}

/// A permission request carries the id the agent gave the call it asks about (OpenCode's `toolCallId`), beside the
/// request's own id, which is what it always was; a request whose call has no id, or an empty one, carries none.
#[tokio::test]
async fn a_permission_request_carries_the_agents_own_call_id() {
    let request = |id: u64, tool_call: Value| {
        json!({"jsonrpc": "2.0", "id": id, "method": "session/request_permission", "params": {
            "sessionId": "s-mode", "toolCall": tool_call,
            "options": [{"optionId": "reject", "kind": "reject_once", "name": "Reject"},
                        {"optionId": "allow", "kind": "allow_once", "name": "Allow"}]}})
    };
    let frames = run_scripted(
        &FULL_FEATURE_SPEC,
        base_options(Trust::Trusted),
        "go",
        move |mut agent| async move {
            open_in_auto(&mut agent).await;
            let prompt = agent.read_json().await.expect("the prompt");
            assert_eq!(prompt["method"], "session/prompt");
            agent
                .write_json(&request(
                    51,
                    json!({"toolCallId": "call_8f2a", "title": "bash", "kind": "execute",
                        "rawInput": {"command": "ls fx", "cwd": "/w"}}),
                ))
                .await;
            agent
                .write_json(&request(52, json!({"title": "touch x", "kind": "execute"})))
                .await;
            agent
                .write_json(&request(53, json!({"toolCallId": "", "title": "touch y", "kind": "execute"})))
                .await;
            while agent.read_json().await.is_some() {}
            agent.exit(Some(0), None).await;
        },
        |host| async move {
            for id in ["start-1/51", "start-1/52", "start-1/53"] {
                host.wait_for(|f| matches!(f, FromHost::Permission { request, .. } if request.tool_use_id == id))
                    .await;
            }
            host.stop();
        },
    )
    .await;
    let asked = |id: &str| {
        frames
            .iter()
            .find_map(|f| match f {
                FromHost::Permission { request, .. } if request.tool_use_id == id => {
                    Some(request.clone())
                }
                _ => None,
            })
            .expect("the request")
    };
    assert_eq!(
        asked("start-1/51").tool_call_id.as_deref(),
        Some("call_8f2a")
    );
    assert_eq!(asked("start-1/52").tool_call_id, None);
    assert_eq!(asked("start-1/53").tool_call_id, None);
}

/// A request the agent makes in full access is answered by the host, with the agent's allow option and no card; the
/// request after the session leaves full access, in the same turn, is a card.
#[tokio::test]
async fn a_run_in_full_access_answers_the_agents_requests_itself_until_it_leaves_it() {
    let request = |id: u64| {
        json!({"jsonrpc": "2.0", "id": id, "method": "session/request_permission", "params": {
            "sessionId": "s-mode",
            "toolCall": {"toolCallId": format!("c{id}"), "title": "touch x", "kind": "execute"},
            "options": [{"optionId": "reject", "kind": "reject_once", "name": "Reject"},
                        {"optionId": "allow", "kind": "allow_once", "name": "Allow"}]}})
    };
    let mut options = base_options(Trust::Trusted);
    options.permission_mode = Some("full-access".into());
    let frames = run_scripted(
        &FULL_FEATURE_SPEC,
        options,
        "go",
        move |mut agent| async move {
            open_in_auto(&mut agent).await;
            let prompt = agent.read_json().await.expect("no mode was asked for first");
            assert_eq!(prompt["method"], "session/prompt");
            agent.write_json(&request(41)).await;
            let reply = agent.read_json().await.expect("the host's answer");
            assert_eq!(
                (reply["id"].clone(), reply["result"]["outcome"].clone()),
                (json!(41), json!({"outcome": "selected", "optionId": "allow"})),
                "{reply}"
            );
            // The person leaves full access while the turn runs: the agent is put in its mode, and asks again.
            let mode = agent.read_json().await.expect("the mode the person chose");
            assert_eq!(mode["params"]["value"], "ask", "{mode}");
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": mode["id"], "result": {}}))
                .await;
            agent.write_json(&request(42)).await;
            // The card is the person's; the host's Stop is what answers it.
            let late = agent.read_json().await.expect("the held request is answered at the stop");
            assert_eq!(
                (late["id"].clone(), late["result"]["outcome"]["outcome"].clone()),
                (json!(42), json!("cancelled")),
                "{late}"
            );
            while agent.read_json().await.is_some() {}
            agent.exit(Some(0), None).await;
        },
        |host| async move {
            host.wait_for(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "start-1"))
                .await;
            tokio::time::sleep(std::time::Duration::from_millis(100)).await;
            host.setting(SettingCommand::SetMode {
                uuid: "leave".into(),
                mode: "ask".into(),
            });
            host.wait_for(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "leave"))
                .await;
            host.wait_for(|f| matches!(f, FromHost::Permission { request, .. } if request.tool_use_id == "start-1/42"))
                .await;
            host.stop();
        },
    )
    .await;
    assert!(
        !frames.iter().any(|f| matches!(f, FromHost::Permission { request, .. } if request.tool_use_id == "start-1/41")),
        "the request in full access raised no card"
    );
    let told: Vec<&str> = frames
        .iter()
        .filter_map(|f| match f {
            FromHost::Acp { message, .. } => message["params"]["update"]["currentModeId"].as_str(),
            _ => None,
        })
        .collect();
    assert_eq!(
        told,
        ["full-access", "ask"],
        "the daemon is told each mode the session is in"
    );
}

/// In full access the host answers an agent's permission requests, but not what the agent asks the person: a request the provider
/// turns into a question (Hermes' `clarify-*` and `model-confirm-*`, Antigravity's `interaction_*`, Qwen Code's `user_question`) is a
/// card in full access as it is outside it, a plain tool permission is answered, and Oh My Pi's write form is still approved.
#[test]
fn full_access_answers_tool_permissions_but_leaves_the_agents_questions_to_the_person() {
    let permission = |tool_call: Value| {
        json!({"jsonrpc": "2.0", "id": 51, "method": "session/request_permission", "params": {
            "sessionId": "s-1", "toolCall": tool_call,
            "options": [{"optionId": "dev", "kind": "allow_once", "name": "Dev"},
                        {"optionId": "cancel", "kind": "reject_once", "name": "Cancel"}]}})
        .to_string()
    };
    let qwen_question = json!({"toolCallId": "q-1", "title": "Ask", "_meta": {
        "qwenInteractionKind": "user_question",
        "qwenQuestions": [{"question": "Which branch?", "header": "Branch",
                           "options": [{"label": "main"}, {"label": "dev"}]}]}});
    let omp_write = json!({"jsonrpc": "2.0", "id": 52, "method": "elicitation/create", "params": {
        "sessionId": "s-1", "message": "Write file?",
        "requestedSchema": {"type": "object", "properties": {"choice": {
            "type": "string",
            "enum": ["Approve", "Approve write for this session", "Deny"]}}}}})
    .to_string();
    let in_full_access = |provider: AcpProvider, line: String| {
        let state = running_state(provider.spec(), Trust::Trusted);
        if let Driver::Acp(drv) = &mut state.borrow_mut().driver {
            drv.full_access = true;
        }
        handle_acp_line(&state, &line);
        state
    };
    let questions = [
        (
            AcpProvider::Hermes,
            json!({"toolCallId": "clarify-7", "title": "Which branch?"}),
        ),
        (
            AcpProvider::Hermes,
            json!({"toolCallId": "model-confirm-3", "title": "Switch model?"}),
        ),
        (
            AcpProvider::Antigravity,
            json!({"toolCallId": "interaction_9", "title": "Which?"}),
        ),
        (AcpProvider::QwenCode, qwen_question),
    ];
    for (provider, tool_call) in questions {
        let state = in_full_access(provider, permission(tool_call.clone()));
        let st = state.borrow();
        let Driver::Acp(drv) = &st.driver else {
            panic!()
        };
        assert!(
            drv.held.contains_key("start-1/51"),
            "{provider:?} {tool_call}: the question is a card in full access"
        );
        assert!(
            drv.stdin_writes.is_empty(),
            "{provider:?}: the host answered the person's question"
        );
    }
    // A plain tool permission, for the same providers, is answered by the host with its allow option.
    for provider in [
        AcpProvider::Hermes,
        AcpProvider::Antigravity,
        AcpProvider::QwenCode,
    ] {
        let state = in_full_access(
            provider,
            permission(json!({"toolCallId": "tool-1", "title": "touch x", "kind": "execute"})),
        );
        let st = state.borrow();
        let Driver::Acp(drv) = &st.driver else {
            panic!()
        };
        assert!(
            drv.held.is_empty(),
            "{provider:?}: a tool permission raises no card in full access"
        );
        let StdinWrite::Line { text, .. } = drv.stdin_writes.back().expect("the host's answer")
        else {
            panic!()
        };
        assert!(
            text.contains("\"optionId\":\"dev\"") && text.contains("selected"),
            "{provider:?}: {text}"
        );
    }
    // Oh My Pi's write approval, which it asks as a form, is still approved by the host.
    let state = in_full_access(AcpProvider::Omp, omp_write);
    let st = state.borrow();
    let Driver::Acp(drv) = &st.driver else {
        panic!()
    };
    assert!(
        drv.held.is_empty(),
        "Oh My Pi's write form raises no card in full access"
    );
    let StdinWrite::Line { text, .. } = drv.stdin_writes.back().expect("the host's answer") else {
        panic!()
    };
    assert!(
        text.contains("\"action\":\"accept\"") && text.contains("Approve"),
        "{text}"
    );
}

/// A mode an agent takes only between turns waits for the turn's end without holding up what comes after it: a model chosen in the
/// same busy turn reaches the agent at once, and the mode is given to the agent when the turn has ended.
#[tokio::test]
async fn a_mode_held_to_the_turns_end_does_not_hold_up_a_model_chosen_in_the_same_turn() {
    run_scripted(
        &FULL_FEATURE_SPEC,
        base_options(Trust::Trusted),
        "go",
        |mut agent| async move {
            open_in_auto(&mut agent).await;
            let prompt = agent.read_json().await.expect("the prompt");
            assert_eq!(prompt["method"], "session/prompt");
            let mode = agent.read_json().await.expect("the mode the person chose");
            assert_eq!(mode["params"]["value"], "ask", "{mode}");
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": mode["id"],
                    "error": {"code": -32603, "message": "server busy processing turn"}}))
                .await;
            // The model is asked for while the turn still runs, behind the mode that waits.
            let model = agent.read_json().await.expect("the model, in the same turn");
            assert!(model["params"].to_string().contains("m2"), "{model}");
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": model["id"], "result": {}}))
                .await;
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": prompt["id"], "result": {"stopReason": "end_turn"}}))
                .await;
            let again = agent.read_json().await.expect("the mode, when the turn has ended");
            assert_eq!(again["params"], mode["params"]);
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": again["id"], "result": {}}))
                .await;
            agent.exit(Some(0), None).await;
        },
        |host| async move {
            host.wait_for(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "start-1"))
                .await;
            tokio::time::sleep(std::time::Duration::from_millis(100)).await;
            host.setting(SettingCommand::SetMode {
                uuid: "mode".into(),
                mode: "ask".into(),
            });
            host.wait_for(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "mode"))
                .await;
            host.setting(SettingCommand::SetModel {
                uuid: "model".into(),
                model: Some("m2".into()),
                effort: None,
            });
            host.wait_for(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "model"))
                .await;
            host.wait_for(|f| matches!(f, FromHost::Acp { message, .. } if message["params"]["update"]["currentModeId"] == "ask"))
                .await;
        },
    )
    .await;
}

/// An agent in its own plan mode writes nothing, whatever the host answers: going into full access first puts it in its working
/// mode, and from then on the host answers its requests.
#[tokio::test]
async fn full_access_takes_an_agent_out_of_its_own_plan_mode() {
    run_scripted(
        &PLAN_EXIT_SPEC,
        base_options(Trust::Trusted),
        "go",
        |mut agent| async move {
            open_in_plan_or_build(&mut agent, "plan").await;
            let prompt = agent.read_json().await.expect("the prompt");
            assert_eq!(prompt["method"], "session/prompt");
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": prompt["id"], "result": {"stopReason": "end_turn"}}))
                .await;
            let mode = agent.read_json().await.expect("the working mode, asked for before full access");
            assert_eq!(mode["method"], "session/set_config_option", "{mode}");
            assert_eq!((mode["params"]["configId"].clone(), mode["params"]["value"].clone()), (json!("mode"), json!("build")), "{mode}");
            agent.write_json(&json!({"jsonrpc": "2.0", "id": mode["id"], "result": {}})).await;
            // The host takes the agent's answer as the switch, then answers for it.
            tokio::time::sleep(std::time::Duration::from_millis(300)).await;
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": 61, "method": "session/request_permission", "params": {
                    "sessionId": "s-mode",
                    "toolCall": {"toolCallId": "c61", "title": "write x", "kind": "edit"},
                    "options": [{"optionId": "reject", "kind": "reject_once", "name": "Reject"},
                                {"optionId": "allow", "kind": "allow_once", "name": "Allow"}]}}))
                .await;
            let reply = agent.read_json().await.expect("the host's answer");
            assert_eq!(reply["result"]["outcome"]["optionId"], "allow", "{reply}");
            agent.exit(Some(0), None).await;
        },
        |host| async move {
            host.wait_for(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "start-1"))
                .await;
            host.setting(SettingCommand::SetMode {
                uuid: "full".into(),
                mode: "full-access".into(),
            });
            host.wait_for(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "full"))
                .await;
            host.wait_for(|f| matches!(f, FromHost::Acp { message, .. } if message["params"]["update"]["currentModeId"] == "full-access"))
                .await;
        },
    )
    .await;
}

/// An agent that is not in its plan mode is told nothing when the session goes into full access.
#[tokio::test]
async fn full_access_tells_an_agent_in_its_working_mode_nothing() {
    run_scripted(
        &PLAN_EXIT_SPEC,
        base_options(Trust::Trusted),
        "go",
        |mut agent| async move {
            open_in_plan_or_build(&mut agent, "build").await;
            let prompt = agent.read_json().await.expect("the prompt");
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": prompt["id"], "result": {"stopReason": "end_turn"}}))
                .await;
            while let Some(frame) = agent.read_json().await {
                assert_ne!(frame["method"], "session/set_config_option", "the agent is told no mode: {frame}");
            }
        },
        |host| async move {
            host.wait_for(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "start-1"))
                .await;
            host.setting(SettingCommand::SetMode {
                uuid: "full".into(),
                mode: "full-access".into(),
            });
            host.wait_for(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "full"))
                .await;
            host.stop();
        },
    )
    .await;
}

/// If the agent refuses to leave its plan mode, the session does not go into full access.
#[tokio::test]
async fn an_agent_that_refuses_to_leave_plan_keeps_the_session_out_of_full_access() {
    let frames = run_scripted(
        &PLAN_EXIT_SPEC,
        base_options(Trust::Trusted),
        "go",
        |mut agent| async move {
            open_in_plan_or_build(&mut agent, "plan").await;
            let prompt = agent.read_json().await.expect("the prompt");
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": prompt["id"], "result": {"stopReason": "end_turn"}}))
                .await;
            let mode = agent.read_json().await.expect("the working mode");
            assert_eq!(mode["params"]["value"], "build", "{mode}");
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": mode["id"],
                    "error": {"code": -32603, "message": "cannot leave plan"}}))
                .await;
            agent.exit(Some(0), None).await;
        },
        |host| async move {
            host.wait_for(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "start-1"))
                .await;
            host.setting(SettingCommand::SetMode {
                uuid: "full".into(),
                mode: "full-access".into(),
            });
            host.wait_for(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Refused, .. } if uuid == "full"))
                .await;
        },
    )
    .await;
    assert!(
        !frames.iter().any(|f| matches!(f, FromHost::Acp { message, .. } if reported_modes(message).iter().any(|m| m == "full-access"))),
        "no frame reports full access"
    );
}

/// A switch out of full access that an agent takes only between turns is given to it when the turn ends. If it then errors, the host
/// still ends full access: the agent's next request is a card, and the daemon is told the mode the host now holds, not full access.
#[tokio::test]
async fn a_deferred_switch_out_of_full_access_the_agent_refuses_still_ends_full_access() {
    let request = |id: u64| {
        json!({"jsonrpc": "2.0", "id": id, "method": "session/request_permission", "params": {
            "sessionId": "s-mode",
            "toolCall": {"toolCallId": format!("c{id}"), "title": "touch x", "kind": "execute"},
            "options": [{"optionId": "reject", "kind": "reject_once", "name": "Reject"},
                        {"optionId": "allow", "kind": "allow_once", "name": "Allow"}]}})
    };
    let mut options = base_options(Trust::Trusted);
    options.permission_mode = Some("full-access".into());
    let frames = run_scripted(
        &FULL_FEATURE_SPEC,
        options,
        "go",
        move |mut agent| async move {
            open_in_auto(&mut agent).await;
            let prompt = agent.read_json().await.expect("no mode was asked for first");
            assert_eq!(prompt["method"], "session/prompt");
            agent.write_json(&request(41)).await;
            let reply = agent.read_json().await.expect("the host's answer");
            assert_eq!(reply["result"]["outcome"]["optionId"], "allow", "{reply}");
            // The person leaves full access mid-turn; the agent takes a mode only between turns.
            let mode = agent.read_json().await.expect("the mode the person chose");
            assert_eq!(mode["params"]["value"], "ask", "{mode}");
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": mode["id"],
                    "error": {"code": -32603, "message": "server busy processing turn"}}))
                .await;
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": prompt["id"], "result": {"stopReason": "end_turn"}}))
                .await;
            // Given again when the turn has ended, it errors.
            let again = agent.read_json().await.expect("the mode again");
            assert_eq!(again["params"], mode["params"]);
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": again["id"],
                    "error": {"code": -32603, "message": "Internal error"}}))
                .await;
            let second = agent.read_json().await.expect("the second turn");
            assert_eq!(second["method"], "session/prompt");
            agent.write_json(&request(42)).await;
            let late = agent.read_json().await.expect("the held request is answered at the stop");
            assert_eq!(
                (late["id"].clone(), late["result"]["outcome"]["outcome"].clone()),
                (json!(42), json!("cancelled")),
                "{late}"
            );
            while agent.read_json().await.is_some() {}
            agent.exit(Some(0), None).await;
        },
        |host| async move {
            host.wait_for(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "start-1"))
                .await;
            tokio::time::sleep(std::time::Duration::from_millis(100)).await;
            host.setting(SettingCommand::SetMode {
                uuid: "leave".into(),
                mode: "ask".into(),
            });
            host.wait_for(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "leave"))
                .await;
            host.wait_for(|f| matches!(f, FromHost::Acp { message, .. } if message["params"]["update"]["currentModeId"] == "ask"))
                .await;
            host.say("turn-2", "again");
            host.wait_for(|f| matches!(f, FromHost::Permission { request, .. } if request.tool_use_id == "start-1/42"))
                .await;
            host.stop();
        },
    )
    .await;
    assert!(
        !frames.iter().any(|f| matches!(f, FromHost::Permission { request, .. } if request.tool_use_id == "start-1/41")),
        "the request in full access raised no card"
    );
}

/// A mode the agent could not take during the turn waits for the turn's end, but the person's later choice replaces it: a run in full
/// access whose person picks the agent's own mode and then full access again ends the turn in full access, and the agent is told nothing.
#[tokio::test]
async fn a_later_mode_choice_replaces_the_one_held_to_the_turns_end() {
    let mut options = base_options(Trust::Trusted);
    options.permission_mode = Some("full-access".into());
    let frames = run_scripted(
        &FULL_FEATURE_SPEC,
        options,
        "go",
        |mut agent| async move {
            open_in_auto(&mut agent).await;
            let prompt = agent.read_json().await.expect("the prompt");
            assert_eq!(prompt["method"], "session/prompt");
            let mode = agent.read_json().await.expect("the mode the person chose first");
            assert_eq!(mode["params"]["value"], "ask", "{mode}");
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": mode["id"],
                    "error": {"code": -32603, "message": "server busy processing turn"}}))
                .await;
            // The person changed their mind in the same turn; the turn ends after that.
            tokio::time::sleep(std::time::Duration::from_millis(500)).await;
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": prompt["id"], "result": {"stopReason": "end_turn"}}))
                .await;
            while let Some(frame) = agent.read_json().await {
                assert_ne!(frame["method"], "session/set_config_option", "the agent is given no mode at the turn's end: {frame}");
            }
            agent.exit(Some(0), None).await;
        },
        |host| async move {
            host.wait_for(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "start-1"))
                .await;
            tokio::time::sleep(std::time::Duration::from_millis(100)).await;
            host.setting(SettingCommand::SetMode {
                uuid: "ask".into(),
                mode: "ask".into(),
            });
            host.wait_for(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "ask"))
                .await;
            host.setting(SettingCommand::SetMode {
                uuid: "back".into(),
                mode: "full-access".into(),
            });
            host.wait_for(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "back"))
                .await;
            tokio::time::sleep(std::time::Duration::from_millis(1500)).await;
            host.stop();
        },
    )
    .await;
    let last = frames
        .iter()
        .filter_map(|f| match f {
            FromHost::Acp { message, .. } => reported_modes(message).pop(),
            _ => None,
        })
        .next_back();
    assert_eq!(
        last.as_deref(),
        Some("full-access"),
        "the last mode the session reported"
    );
}

/// The modes a frame to the daemon reports: a `current_mode_update`, the `mode` option of a `config_option_update` or of a reply's
/// `configOptions`, a reply's `modes.currentModeId`.
fn reported_modes(message: &serde_json::Value) -> Vec<String> {
    let options = |options: &serde_json::Value| -> Vec<String> {
        options
            .as_array()
            .into_iter()
            .flatten()
            .filter(|o| o["category"] == "mode")
            .filter_map(|o| o["currentValue"].as_str().map(str::to_string))
            .collect()
    };
    let mut modes = Vec::new();
    modes.extend(
        message
            .pointer("/params/update/currentModeId")
            .and_then(|m| m.as_str())
            .map(str::to_string),
    );
    modes.extend(options(&message["params"]["update"]["configOptions"]));
    modes.extend(options(&message["result"]["configOptions"]));
    modes.extend(
        message
            .pointer("/result/modes/currentModeId")
            .and_then(|m| m.as_str())
            .map(str::to_string),
    );
    modes
}

/// While the host holds full access, the session is in full access whatever mode the agent says it is in (the agent was never told
/// full access), and the daemon files an agent's report of its mode as the run's: so the agent's `config_option_update`, its
/// `current_mode_update` and the settings in its turn's reply reach the daemon without the mode, and with the rest (the model).
/// The session's own reports of its mode, and the agent's after the session leaves full access, go on.
#[tokio::test]
async fn an_agents_own_mode_report_does_not_replace_full_access_until_the_session_leaves_it() {
    let own = |mode: &str| {
        json!([{"id": "mode", "category": "mode", "currentValue": mode},
                                  {"id": "model", "category": "model", "currentValue": "m-1"}])
    };
    let update = |update: serde_json::Value| json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "s-mode", "update": update}});
    let mut options = base_options(Trust::Trusted);
    options.permission_mode = Some("full-access".into());
    let frames = run_scripted(
        &FULL_FEATURE_SPEC,
        options,
        "go",
        move |mut agent| async move {
            open_in_auto(&mut agent).await;
            let prompt = agent.read_json().await.expect("no mode was asked for first");
            assert_eq!(prompt["method"], "session/prompt");
            agent
                .write_json(&update(json!({"sessionUpdate": "config_option_update", "configOptions": own("auto")})))
                .await;
            agent
                .write_json(&update(json!({"sessionUpdate": "current_mode_update", "currentModeId": "auto"})))
                .await;
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": prompt["id"], "result": {"stopReason": "end_turn",
                    "configOptions": own("auto"), "modes": {"currentModeId": "auto"}}}))
                .await;
            // The person leaves full access: the agent is put in its mode and reports it.
            let mode = agent.read_json().await.expect("the mode the person chose");
            assert_eq!(mode["params"]["value"], "ask", "{mode}");
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": mode["id"], "result": {}}))
                .await;
            agent
                .write_json(&update(json!({"sessionUpdate": "config_option_update", "configOptions": own("ask")})))
                .await;
            while agent.read_json().await.is_some() {}
            agent.exit(Some(0), None).await;
        },
        |host| async move {
            host.wait_for(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "start-1"))
                .await;
            host.wait_for(|f| matches!(f, FromHost::Acp { message, .. } if message["result"]["stopReason"] == "end_turn"))
                .await;
            host.setting(SettingCommand::SetMode {
                uuid: "leave".into(),
                mode: "ask".into(),
            });
            host.wait_for(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "leave"))
                .await;
            host.wait_for(|f| matches!(f, FromHost::Acp { message, .. }
                if message["params"]["update"]["sessionUpdate"] == "config_option_update"
                    && reported_modes(message) == ["ask"]))
                .await;
            host.stop();
        },
    )
    .await;
    let reported: Vec<String> = frames
        .iter()
        .filter_map(|f| match f {
            FromHost::Acp { message, .. } => Some(reported_modes(message)),
            _ => None,
        })
        .flatten()
        .collect();
    // The session's opening reply reports the agent's mode before the host puts the session in full access.
    let from_full_access: Vec<&String> = reported
        .iter()
        .skip_while(|mode| mode.as_str() != "full-access")
        .collect();
    assert!(
        !from_full_access.is_empty(),
        "the session was put in full access: {reported:?}"
    );
    assert!(
        !from_full_access.iter().any(|mode| mode.as_str() == "auto"),
        "the agent's own mode reached the daemon in full access: {reported:?}"
    );
    assert!(
        from_full_access.iter().any(|mode| mode.as_str() == "ask"),
        "{reported:?}"
    );
    let kept_model = frames.iter().any(|f| match f {
        FromHost::Acp { message, .. } => {
            reported_modes(message).is_empty()
                && (message["params"]["update"]["configOptions"][0]["currentValue"] == "m-1"
                    || message["result"]["configOptions"][0]["currentValue"] == "m-1")
        }
        _ => false,
    });
    assert!(
        kept_model,
        "the rest of the agent's report (its model) went on"
    );
}

/// Full access, and the asking mode of an agent that lists no mode, are the host's: the agent is asked for neither.
#[tokio::test]
async fn full_access_and_the_asking_mode_of_an_agent_with_no_modes_are_not_sent_to_the_agent() {
    let frames = run_scripted(
        &FULL_FEATURE_SPEC,
        base_options(Trust::Trusted),
        "go",
        |mut agent| async move {
            let init = agent.read_json().await.expect("init");
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": init["id"], "result": {"protocolVersion": 1, "agentCapabilities": {}}}))
                .await;
            let open = agent.read_json().await.expect("open");
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": open["id"], "result": {"sessionId": "s-none"}}))
                .await;
            let prompt = agent.read_json().await.expect("prompt");
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": prompt["id"], "result": {"stopReason": "end_turn"}}))
                .await;
            while let Some(message) = agent.read_json().await {
                assert!(
                    !message["method"].as_str().is_some_and(|m| m.contains("set_")),
                    "nothing is sent to the agent: {message}"
                );
            }
            agent.exit(Some(0), None).await;
        },
        |host| async move {
            host.wait_for(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "start-1"))
                .await;
            for (uuid, mode) in [("a", "full-access"), ("b", "ask-first")] {
                host.setting(SettingCommand::SetMode {
                    uuid: uuid.into(),
                    mode: mode.into(),
                });
                host.wait_for(|f| matches!(f, FromHost::Outcome { uuid: u, status: OutcomeStatus::Done, .. } if u == uuid))
                    .await;
            }
            host.stop();
        },
    )
    .await;
    assert!(frames.iter().any(
        |f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "b")
    ));
}

/// A card the agent asks for after the person's Stop, before its cancelled prompt reply, is not left open: the agent
/// is answered cancelled and no card stays for the person.
#[tokio::test]
async fn a_card_asked_after_a_stop_is_cancelled_not_left_open() {
    let permission = |id: u64| {
        json!({"jsonrpc": "2.0", "id": id, "method": "session/request_permission", "params": {
            "sessionId": "s-stop",
            "toolCall": {"toolCallId": format!("c{id}"), "title": "touch x", "kind": "execute"},
            "options": [{"optionId": "allow", "kind": "allow_once", "name": "Allow"},
                        {"optionId": "reject", "kind": "reject_once", "name": "Reject"}]}})
    };
    let frames = run_scripted(
        &FULL_FEATURE_SPEC,
        base_options(Trust::Trusted),
        "go",
        move |mut agent| async move {
            let init = agent.read_json().await.expect("init");
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": init["id"],
                    "result": {"protocolVersion": 1, "agentCapabilities": {}}}))
                .await;
            let open = agent.read_json().await.expect("open");
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": open["id"], "result": {"sessionId": "s-stop"}}))
                .await;
            let prompt = agent.read_json().await.expect("prompt");
            agent.write_json(&permission(31)).await;
            // The Stop: the open card is answered cancelled, then the turn is cancelled.
            let first = agent.read_json().await.expect("card 31 cancelled");
            assert_eq!(first["id"], 31);
            let cancel = agent.read_json().await.expect("session/cancel");
            assert_eq!(cancel["method"], "session/cancel");
            // A request already on its way when the cancel arrived.
            agent.write_json(&permission(32)).await;
            let late = tokio::time::timeout(std::time::Duration::from_secs(1), agent.read_json())
                .await
                .ok()
                .flatten();
            assert_eq!(
                late.as_ref().map(|r| (&r["id"], &r["result"]["outcome"]["outcome"])),
                Some((&json!(32), &json!("cancelled"))),
                "the late request must be answered cancelled: {late:?}"
            );
            agent
                .write_json(&json!({"jsonrpc": "2.0", "id": prompt["id"], "result": {"stopReason": "cancelled"}}))
                .await;
            agent.exit(Some(0), None).await;
        },
        |host| async move {
            host.wait_for(|f| matches!(f, FromHost::Permission { request, .. } if request.tool_use_id == "start-1/31"))
                .await;
            host.interrupt("int-1", "start-1");
            host.wait_for(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "int-1"))
                .await;
            host.wait_for(|f| matches!(f, FromHost::Exited { .. })).await;
        },
    )
    .await;
    let open_32 = frames.iter().any(|f| matches!(f, FromHost::Permission { request, .. } if request.tool_use_id == "start-1/32"));
    let withdrawn_32 = frames.iter().any(
        |f| matches!(f, FromHost::Withdrawn { tool_use_id, .. } if tool_use_id == "start-1/32"),
    );
    assert!(
        !open_32 || withdrawn_32,
        "card 32 was left open after the Stop"
    );
}

/// A held call whose agent then says nothing while the call runs (a long command, its update only at its end; Copilot,
/// OMP, Qwen and Antigravity, recorded) is shown within a second of its announcement, as it came.
#[tokio::test]
async fn a_held_call_is_shown_while_it_runs_even_when_the_agent_is_quiet() {
    use tokio::io::AsyncWriteExt;
    let state = running_state(&FULL_FEATURE_SPEC, Trust::Trusted);
    let (mut agent, stdout) = tokio::io::duplex(4096);
    let call = json!({"sessionUpdate": "tool_call", "toolCallId": "c1", "kind": "execute", "title": "Run tests",
        "status": "pending", "rawInput": {"command": "cargo test"}});
    let drive = async {
        agent
            .write_all(format!("{}\n", update_line(call.clone())).as_bytes())
            .await
            .unwrap();
        tokio::time::sleep(std::time::Duration::from_millis(1500)).await;
        let shown = forwarded_updates(&state);
        drop(agent);
        shown
    };
    let ((), shown) = tokio::join!(
        crate::acp::transport::read_acp_reader(&state, stdout),
        drive
    );
    let shown: Vec<Value> = shown
        .into_iter()
        .map(|m| m["params"]["update"].clone())
        .collect();
    assert_eq!(shown, [call], "shown while it runs");
}
