//! Tests for `session/load` history replay suppression (including same-burst synchronous clear)
//! and zero-AST `RawValue` streaming pass-through framing.

use protocol::acp::spec::{AcpCapabilities, AcpSpec};
use protocol::acp::AcpProvider;
use protocol::host::{FromHost, OutcomeStatus, Trust};
use serde_json::{json, Value};

use super::scripted_agent::{base_options, run_scripted};

const LOAD_CAPABLE_SPEC: AcpSpec = AcpSpec {
    wire_name: "loader",
    display_name: "Loader",
    product_name: "Loader CLI",
    binary_name: "loader",
    capabilities: AcpCapabilities {
        prefer_resume: false,
        require_resume: false,
        ..AcpCapabilities::DEFAULT
    },
    ..AcpSpec::base(AcpProvider::Antigravity)
};

#[tokio::test]
async fn session_load_suppresses_transcript_replay_but_keeps_metadata_and_same_burst_live_updates()
{
    let mut opts = base_options(Trust::Trusted);
    opts.resume = Some("sess-reloaded".into());

    let frames = run_scripted(
        &LOAD_CAPABLE_SPEC,
        opts,
        "continue work",
        |mut agent| async move {
            let init = agent.read_json().await.expect("init");
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": init["id"],
                    "result": {
                        "protocolVersion": 1,
                        "agentCapabilities": { "loadSession": true }
                    }
                }))
                .await;

            // Must select `session/load` when resume is requested and `loadSession: true`.
            let load = agent.read_json().await.expect("session/load");
            assert_eq!(load["method"], "session/load");
            assert_eq!(load["params"]["sessionId"], "sess-reloaded");

            // Emit historical replay transcript chunks (MUST be suppressed!).
            for kind in [
                "user_message_chunk",
                "agent_message_chunk",
                "agent_thought_chunk",
                "tool_call",
                "tool_call_update",
                "plan",
            ] {
                agent
                    .write_json(&json!({
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": {
                            "sessionId": "sess-reloaded",
                            "update": {
                                "sessionUpdate": kind,
                                "content": { "type": "text", "text": format!("STALE-{kind}") }
                            }
                        }
                    }))
                    .await;
            }

            // Emit live metadata during `session/load` (MUST be preserved after start outcome!).
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": "sess-reloaded",
                        "update": {
                            "sessionUpdate": "available_commands_update",
                            "availableCommands": [{ "name": "review" }]
                        }
                    }
                }))
                .await;
            agent
                .write_json(&json!({
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": "sess-reloaded",
                        "update": {
                            "sessionUpdate": "current_mode_update",
                            "currentModeId": "plan"
                        }
                    }
                }))
                .await;

            // Non-object & malformed lines must be ignored cleanly without breaking stream.
            agent.write_raw("not json at all\n[1, 2, 3]\n42\n").await;

            // CRITICAL SAME-BURST REGRESSION TEST: write the `session/load` reply AND an immediate
            // post-load live `agent_message_chunk` in a SINGLE `write_raw` burst so `read_acp_reader`
            // processes both in the same read loop without yielding!
            let load_id = load["id"].as_i64().unwrap();
            let burst = format!(
                "{{\"jsonrpc\":\"2.0\",\"id\":{load_id},\"result\":{{}}}}\n\
                 {{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{{\"sessionId\":\"sess-reloaded\",\"update\":{{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{{\"type\":\"text\",\"text\":\"SAME-BURST-POST-LOAD\"}}}}}}}}\n"
            );
            agent.write_raw(&burst).await;

            // Live turn chunk (raw JSON with Unicode & quotes) MUST arrive via zero-heap `send_acp_raw`.
            let prompt = agent.read_json().await.expect("prompt");
            assert_eq!(prompt["method"], "session/prompt");
            agent
                .write_raw(
                    "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-reloaded\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"LIVE 🚀 \\\"ok\\\"\"}}}}\r\n",
                )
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
            host.wait_for(|f| matches!(
                f,
                FromHost::Acp { message, .. }
                    if message.pointer("/result/stopReason").and_then(Value::as_str) == Some("end_turn")
            ))
            .await;
        },
    )
    .await;

    // Start outcome must precede all ACP frames.
    let outcome_pos = frames
        .iter()
        .position(|f| matches!(f, FromHost::Outcome { uuid, status: OutcomeStatus::Done, .. } if uuid == "start-1"))
        .expect("start outcome");
    let first_acp_pos = frames
        .iter()
        .position(|f| matches!(f, FromHost::Acp { .. }))
        .expect("acp frame");
    assert!(outcome_pos < first_acp_pos);

    // Zero STALE replay messages leaked!
    let all_acp: Vec<&Value> = frames
        .iter()
        .filter_map(|f| match f {
            FromHost::Acp { message, .. } => Some(message),
            _ => None,
        })
        .collect();
    for msg in &all_acp {
        let s = msg.to_string();
        assert!(!s.contains("STALE-"), "stale replay chunk leaked: {s}");
    }

    // Same-burst post-load update MUST NOT have been dropped!
    assert!(all_acp.iter().any(|m| {
        m.pointer("/params/update/content/text")
            .and_then(Value::as_str)
            == Some("SAME-BURST-POST-LOAD")
    }));

    // Metadata updates during load WERE preserved.
    assert!(all_acp.iter().any(|m| {
        m.pointer("/params/update/sessionUpdate")
            .and_then(Value::as_str)
            == Some("available_commands_update")
    }));
    assert!(all_acp.iter().any(|m| {
        m.pointer("/params/update/sessionUpdate")
            .and_then(Value::as_str)
            == Some("current_mode_update")
    }));

    // Live raw chunk after load arrived intact with exact turn & Unicode text.
    assert!(frames.iter().any(|f| matches!(
        f,
        FromHost::Acp { turn: Some(t), message, .. }
            if t == "start-1"
            && message.pointer("/params/update/content/text").and_then(Value::as_str) == Some("LIVE 🚀 \"ok\"")
    )));
}
