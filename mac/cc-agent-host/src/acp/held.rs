//! Held agent-to-client interactive requests (permissions, `elicitation/create` forms,
//! provider-specific `custom_request` projections, and immediate `settle_request` RPCs).

use protocol::acp::common::{extract_location_paths, mcp_mail_tool};
use protocol::acp::elicit::{project_acp_form, ReplyCodec};
use protocol::host::{Decision, PermissionRequest, Trust};
use serde_json::{json, Map, Value};

use crate::link::Outgoing;

use super::driver::AcpDriver;
use super::transport::json_id_key;

/// Explicit shell command keys that indicate `rawInput` already carries an executable command
/// (matched case-insensitively to align with `protocol::risk`).
const EXPLICIT_COMMAND_KEYS: &[&str] = &["command", "cmd", "shell_command", "script"];

/// An open interactive request waiting on a human answer (or cancellation).
pub(super) struct HeldInteraction {
    pub id: Value,
    pub request: PermissionRequest,
    pub codec: ReplyCodec,
}

/// Write a JSON-RPC error object for `id` directly to the agent's stdin queue.
fn reply_error(drv: &mut AcpDriver, id: Value, code: i64, message: impl Into<String>) {
    let mut obj = Map::new();
    obj.insert("id".into(), id);
    obj.insert(
        "error".into(),
        json!({ "code": code, "message": message.into() }),
    );
    drv.write_jsonrpc(obj);
}

/// Validate that a JSON-RPC request `id` is strictly a string or exact integer (`i64`/`u64`),
/// rejecting floats (`100.0` / `1e2`), booleans, arrays, and objects to prevent cross-parser
/// numeric ID confusion (`100` vs `100.0` in JS/Python agents).
fn is_valid_rpc_id(id: &Value) -> bool {
    match id {
        Value::String(_) => true,
        Value::Number(n) => n.is_i64() || n.is_u64(),
        _ => false,
    }
}

/// Extract human-readable non-diff text from `toolCall.content` (skipping `diff` blocks so file
/// edits containing shell commands never trigger false-positive command risk alerts).
fn extract_content_summary(update: &Map<String, Value>) -> Option<String> {
    let items = update.get("content").and_then(Value::as_array)?;
    let mut parts = Vec::new();
    for item in items {
        let kind = item.get("type").and_then(Value::as_str);
        if kind == Some("diff") {
            continue;
        }
        let text = item
            .pointer("/content/text")
            .and_then(Value::as_str)
            .or_else(|| item.get("text").and_then(Value::as_str))
            .map(str::trim)
            .filter(|s| !s.is_empty());
        if let Some(t) = text {
            parts.push(t);
        }
    }
    if parts.is_empty() {
        None
    } else {
        Some(parts.join("\n"))
    }
}

fn has_explicit_command_key(obj: &Map<String, Value>) -> bool {
    obj.iter().any(|(k, v)| {
        EXPLICIT_COMMAND_KEYS
            .iter()
            .any(|ck| k.eq_ignore_ascii_case(ck))
            && (v.as_str().is_some_and(|s| !s.trim().is_empty())
                || v.as_array().is_some_and(|a| {
                    a.iter()
                        .any(|item| item.as_str().is_some_and(|s| !s.trim().is_empty()))
                }))
    })
}

/// Build the `PermissionRequest.input` object shown to the user and scored by `protocol::risk`.
///
/// Preserves non-empty `rawInput` carrying an explicit command untouched (adding `locations` only
/// when present and absent from `rawInput`). Whenever `rawInput` has no explicit command key (or
/// is empty/omitted/non-object), folds non-diff `content` under `summary` and `title` under
/// `title` so risk classification and phone cards see the real operation.
pub(super) fn build_permission_input(update: Option<&Map<String, Value>>) -> Value {
    let Some(u) = update else {
        return json!({});
    };
    let raw = u.get("rawInput").filter(|v| !v.is_null());
    let mut obj = match raw {
        Some(Value::Object(map)) => map.clone(),
        Some(other) => {
            let mut m = Map::new();
            m.insert("value".into(), other.clone());
            m
        }
        None => Map::new(),
    };
    let has_cmd = has_explicit_command_key(&obj);
    if !obj.contains_key("locations") {
        if let Some(locs) = extract_location_paths(u) {
            obj.insert("locations".into(), json!(locs));
        }
    }
    if !has_cmd {
        if let Some(summary) = extract_content_summary(u) {
            protocol::acp::common::merge_permission_summary(&mut obj, summary);
        }
        if !obj.contains_key("title") {
            if let Some(title) = u
                .get("title")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                obj.insert("title".into(), Value::String(title.to_string()));
            }
        }
    }
    Value::Object(obj)
}

/// Validate `params.sessionId` when present, rejecting explicit `null`, non-string values, or
/// mismatched session IDs.
fn validate_present_session_id(drv: &AcpDriver, params: &Value) -> Result<bool, &'static str> {
    let Some(expected) = drv.session_id.as_deref() else {
        return Err("session is not ready for requests");
    };
    match params.get("sessionId") {
        Some(Value::String(got)) if got == expected => Ok(true),
        Some(_) => Err("sessionId does not match active session"),
        None => Ok(false),
    }
}

/// Enforce that the request named the active session.
fn require_session(had_session_id: bool) -> Result<(), &'static str> {
    if had_session_id {
        Ok(())
    } else {
        Err("missing sessionId")
    }
}

/// Hold a projected interactive card and emit [`Outgoing::Permission`] to `ccd`.
fn hold_interaction(
    drv: &mut AcpDriver,
    link: &mut crate::link::Link,
    id_val: Value,
    rpc_key: String,
    mut request: PermissionRequest,
    codec: ReplyCodec,
) {
    // A request that crossed the person's Stop is answered cancelled, as the Stop answered the cards it found open.
    if drv.stopping_turn.is_some() {
        let mut obj = Map::new();
        obj.insert("id".into(), id_val);
        obj.insert("result".into(), codec.encode_cancel());
        drv.write_jsonrpc(obj);
        return;
    }
    let tool_use_id = drv.allocate_tool_use_id(&id_val, &rpc_key);
    if drv.held.contains_key(&tool_use_id) {
        reply_error(drv, id_val, -32600, "duplicate request id");
        return;
    }
    request.tool_use_id = tool_use_id.clone();
    drv.active_rpc_ids.insert(rpc_key);
    drv.held_order.push(tool_use_id.clone());
    drv.held.insert(
        tool_use_id,
        HeldInteraction {
            id: id_val,
            request: request.clone(),
            codec,
        },
    );
    link.send(Outgoing::Permission { request });
}

/// Dispatch any agent-to-client JSON-RPC request (carrying both `method` and non-null `id`).
pub(super) fn handle_agent_request(
    drv: &mut AcpDriver,
    link: &mut crate::link::Link,
    method: &str,
    val: Value,
) {
    if drv.stop_requested || drv.stdin_closed {
        return;
    }
    let Some(id_val) = val.get("id").filter(|v| !v.is_null()).cloned() else {
        return;
    };
    if !is_valid_rpc_id(&id_val) {
        reply_error(drv, id_val, -32600, "invalid request id");
        return;
    }

    // Fail closed on any agent-to-client RPC arriving before the session open handshake and start
    // outcome have completed (or during `session/load` history replay) so pre-auth auto-allow and
    // pre-live `FromHost::Permission` link teardown are impossible.
    if drv.replaying_load || drv.session_id.is_none() || drv.early_acp.is_some() {
        reply_error(drv, id_val, -32600, "session is not ready for requests");
        return;
    }

    // Enforce the duplicate in-flight JSON-RPC ID guard FIRST — before settle_request,
    // custom_request, or msg_sessions auto-allow — so a colliding request ID can never spoof or
    // auto-approve a held dangerous tool card.
    let rpc_key = json_id_key(&id_val);
    if drv.active_rpc_ids.contains(&rpc_key) {
        reply_error(drv, id_val, -32600, "duplicate in-flight request id");
        return;
    }

    let params = val.get("params").unwrap_or(&Value::Null);
    let had_session_id = match validate_present_session_id(drv, params) {
        Ok(present) => present,
        Err(msg) => {
            reply_error(drv, id_val, -32602, msg);
            return;
        }
    };

    // 1. Non-interactive provider-specific RPCs settled immediately without a card.
    if let Some(settle) = drv.spec.hooks.settle_request {
        if let Some(settled) = settle(method, params) {
            if let Err(msg) = require_session(had_session_id) {
                reply_error(drv, id_val, -32602, msg);
                return;
            }
            let mut obj = Map::new();
            obj.insert("id".into(), id_val);
            obj.insert("result".into(), settled.reply);
            drv.write_jsonrpc(obj);
            if let Some(note) = settled.timeline_note {
                if !note.is_empty() {
                    let synthetic = json!({
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": {
                            "sessionId": drv.session_id.as_deref().unwrap_or(""),
                            "update": {
                                "sessionUpdate": "agent_message_chunk",
                                "content": { "type": "text", "text": note },
                            }
                        }
                    });
                    drv.forward_value(link, synthetic);
                }
            }
            return;
        }
    }

    // 2. Provider-specific interactive projection / rejection hook (runs before generic
    //    `elicitation/create` and `session/request_permission` so provider guards like secret
    //    rejection or custom question RPCs take precedence).
    if let Some(custom) = drv.spec.hooks.custom_request {
        match custom(method, params, "") {
            Ok(Some(proj)) => {
                if let Err(msg) = require_session(had_session_id) {
                    reply_error(drv, id_val, -32602, msg);
                    return;
                }
                hold_interaction(drv, link, id_val, rpc_key, proj.request, proj.codec);
                return;
            }
            Err(rpc_err) => {
                reply_error(drv, id_val, rpc_err.code, rpc_err.message);
                return;
            }
            Ok(None) => {}
        }
    }

    // 2b. In full access the host answers the agent's permission requests itself: a `session/request_permission` with
    //     its allow option, and what the provider asks as something else (`spec.hooks.approval_reply`) with its
    //     approval. It comes after the provider's own hook: what that turns into a question for the person (Hermes'
    //     `clarify-*`, an Antigravity `interaction_*`, a Qwen `user_question`) stays a card, which is not the host's to
    //     answer.
    if drv.full_access {
        let allow = (method == "session/request_permission")
            .then(|| {
                params["options"].as_array().and_then(|options| {
                    ["allow_once", "allow_always"].iter().find_map(|kind| {
                        options.iter().find_map(|option| {
                            (option["kind"] == *kind).then(|| option["optionId"].clone())
                        })
                    })
                })
            })
            .flatten()
            .map(|option| json!({"outcome": {"outcome": "selected", "optionId": option}}));
        let reply = allow.or_else(|| {
            drv.spec
                .hooks
                .approval_reply
                .and_then(|approve| approve(method, params))
        });
        if let Some(reply) = reply {
            if let Err(msg) = require_session(had_session_id) {
                reply_error(drv, id_val, -32602, msg);
                return;
            }
            let mut obj = Map::new();
            obj.insert("id".into(), id_val);
            obj.insert("result".into(), reply);
            drv.write_jsonrpc(obj);
            return;
        }
    }

    // 3. Standard ACP `elicitation/create` form projection when advertised.
    if method == "elicitation/create" && drv.spec.capabilities.advertise_elicitation_form {
        if let Err(msg) = require_session(had_session_id) {
            reply_error(drv, id_val, -32602, msg);
            return;
        }
        match project_acp_form("", params, "action", false, None) {
            Ok(proj) => {
                hold_interaction(drv, link, id_val, rpc_key, proj.request, proj.codec);
            }
            Err(rpc_err) => {
                reply_error(drv, id_val, rpc_err.code, rpc_err.message);
            }
        }
        return;
    }

    // 4. Standard ACP `session/request_permission`.
    if method == "session/request_permission" {
        if let Err(msg) = require_session(had_session_id) {
            reply_error(drv, id_val, -32602, msg);
            return;
        }
        let params_obj = params.as_object();
        let update_val = params_obj.and_then(|p| p.get("toolCall"));
        let update = update_val.and_then(Value::as_object);
        let options_val = params_obj
            .and_then(|p| p.get("options"))
            .filter(|v| !v.is_null())
            .cloned()
            .unwrap_or_else(|| Value::Array(Vec::new()));
        let parsed_options: Vec<(String, String)> = options_val
            .as_array()
            .map(|arr| {
                arr.iter()
                    .filter_map(|o| {
                        let oid = o.get("optionId")?.as_str()?.to_string();
                        let kind = o.get("kind")?.as_str()?.to_string();
                        Some((oid, kind))
                    })
                    .collect()
            })
            .unwrap_or_default();

        // Match CodeConnect's MCP mail tools ONLY against structured tool identity (`name` or
        // `spec.hooks.tool_name`), never free-form `title`.
        let hook_tool_name = update_val.and_then(|tc| {
            drv.spec
                .hooks
                .tool_name
                .and_then(|hook| hook(tc))
                .map(str::trim)
                .filter(|s| !s.is_empty())
        });
        let tool_internal_name = update
            .and_then(|u| u.get("name"))
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or(hook_tool_name)
            .unwrap_or("");
        let mail_tool = if drv.spec.capabilities.supports_mcp_bridge {
            mcp_mail_tool(tool_internal_name, drv.spec.mcp_tool_prefixes)
        } else {
            None
        };
        if drv.options.trust == Trust::Trusted
            && mail_tool.is_some_and(|t| t.is_auto_allowed_in_trusted_folder())
        {
            if let Some((allow_id, _)) = parsed_options.iter().find(|(_, k)| k == "allow_once") {
                let mut obj = Map::new();
                obj.insert("id".into(), id_val);
                obj.insert(
                    "result".into(),
                    json!({ "outcome": { "outcome": "selected", "optionId": allow_id } }),
                );
                drv.write_jsonrpc(obj);
                return;
            }
        }

        // Priority matches `protocol::acp::map::resolve_tool_name`: canonical mail tool ->
        // `spec.hooks.tool_name` -> non-empty `title` -> non-empty `kind` -> `"tool"`.
        let tool_name = if let Some(mail) = mail_tool {
            mail.canonical_name().to_string()
        } else {
            hook_tool_name
                .or_else(|| {
                    update
                        .and_then(|u| u.get("title"))
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                })
                .or_else(|| {
                    update
                        .and_then(|u| u.get("kind"))
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                })
                .unwrap_or("tool")
                .to_string()
        };
        let input = build_permission_input(update);
        let request = PermissionRequest {
            tool_use_id: String::new(),
            tool_name,
            input,
            options: options_val,
            tool_call_id: update
                .and_then(|u| u.get("toolCallId"))
                .and_then(Value::as_str)
                .filter(|id| !id.is_empty())
                .map(str::to_string),
        };
        hold_interaction(
            drv,
            link,
            id_val,
            rpc_key,
            request,
            ReplyCodec::Permission {
                options: parsed_options,
            },
        );
        return;
    }

    // 5. Any unknown agent-to-client RPC fails closed with JSON-RPC Method Not Found.
    reply_error(drv, id_val, -32601, format!("{method} is not offered"));
}

/// Apply a human [`Decision`] to an open held interaction and enqueue its JSON-RPC reply.
pub(super) fn answer_held(
    drv: &mut AcpDriver,
    link: &mut crate::link::Link,
    uuid: String,
    tool_use_id: String,
    decision: Decision,
) {
    if drv.stop_requested || drv.stdin_closed {
        link.send(Outgoing::outcome_refused(
            uuid,
            "the request is no longer open",
        ));
        return;
    }
    let Some(open) = drv.held.get(&tool_use_id) else {
        link.send(Outgoing::outcome_refused(
            uuid,
            "the request is no longer open",
        ));
        return;
    };

    let binary = drv.spec.binary_name;
    let encoded: Result<Value, String> = match (&open.codec, &decision) {
        (ReplyCodec::Permission { options }, Decision::Allow { .. }) => options
            .iter()
            .find(|(_, k)| k == "allow_once")
            .map(|(oid, _)| json!({ "outcome": { "outcome": "selected", "optionId": oid } }))
            .ok_or_else(|| format!("{binary} offered no allow_once")),
        (
            codec,
            Decision::Allow {
                structured_answers, ..
            },
        ) => match structured_answers.as_deref() {
            Some(answers) => codec.encode_answers(answers, drv.spec.hooks.encode_custom_answers),
            None => Err("question answer is missing structured_answers".to_string()),
        },
        (ReplyCodec::Permission { .. }, Decision::Deny { .. }) => open
            .codec
            .encode_decline()
            .map_err(|_| format!("{binary} offered no reject_once")),
        (codec, Decision::Deny { .. }) => codec.encode_decline(),
    };

    let result = match encoded {
        Ok(val) => val,
        Err(detail) => {
            link.send(Outgoing::outcome_refused(uuid, detail));
            return;
        }
    };

    let open = drv.held.remove(&tool_use_id).expect("checked present");
    drv.active_rpc_ids.remove(&json_id_key(&open.id));
    drv.held_order.retain(|id| id != &tool_use_id);
    let mut obj = Map::new();
    obj.insert("id".into(), open.id);
    obj.insert("result".into(), result);
    drv.write_jsonrpc_with_ack(obj, Some(uuid));
}

/// Cancel every open held interaction using its codec-specific cancellation reply and emit
/// [`Outgoing::Withdrawn`] so `ccd` closes each open card cleanly.
pub(super) fn cancel_held(drv: &mut AcpDriver, link: &mut crate::link::Link) {
    let ids = std::mem::take(&mut drv.held_order);
    for tool_use_id in ids {
        if let Some(open) = drv.held.remove(&tool_use_id) {
            drv.active_rpc_ids.remove(&json_id_key(&open.id));
            let mut obj = Map::new();
            obj.insert("id".into(), open.id);
            obj.insert("result".into(), open.codec.encode_cancel());
            drv.write_jsonrpc(obj);
            link.send(Outgoing::Withdrawn { tool_use_id });
        }
    }
    drv.held.clear();
    drv.active_rpc_ids.clear();
}
