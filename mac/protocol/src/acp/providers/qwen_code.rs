//! Qwen Code (`qwen --acp`) provider specification and isolated dialect hooks.
//!
//! Isolation invariant: this file must never import or reference any sibling provider module.

use std::collections::HashSet;

use serde_json::{json, Map, Value};

use crate::acp::common::retain_content_excluding_text;
use crate::acp::elicit::{fold_spaces, validate_unique_labels, ReplyCodec};
use crate::acp::spec::{
    AccountStatus, AcpCapabilities, AcpHooks, AcpSpec, ModelDiscoverySpec, NotTrustedPolicy,
    ProjectedInteraction, RpcError, SettledRequest,
};
use crate::acp::AcpProvider;
use crate::host::{PermissionRequest, ASK_USER_QUESTION};
use crate::ws::{AgentModel, QuestionAnswer};

pub const SPEC: AcpSpec = AcpSpec {
    wire_name: "qwen-code",
    display_name: "Qwen Code",
    product_name: "Qwen Code",
    binary_name: "qwen",
    binary_aliases: &["qwen"],
    acp_args: &["--acp"],
    version_args: &["--version"],
    // 0.16.0 added the permission modes and ACP behavior verified here.
    min_versions: &[(0, 16, 0)],
    home_install_dirs: &[".local/bin"],
    static_env: &[],
    scrub_env: &[],
    account_env_var: Some("QWEN_HOME"),
    account_outranking: &["OPENAI_API_KEY", "DASHSCOPE_API_KEY", "ANTHROPIC_API_KEY"],
    account_credentials: &[
        "settings.json",
        "oauth_creds.json",
        "subscription_credentials.json",
        ".env",
    ],
    account_status: AccountStatus::File("subscription_credentials.json", signed_in),
    capabilities: AcpCapabilities {
        supports_accounts: true,
        ..AcpCapabilities::DEFAULT
    },
    not_trusted_policy: NotTrustedPolicy::RefuseUntrusted,
    // Every Qwen process that needs the grant renews it, and the refresh token is single-use: a Qwen ended while its
    // refresh is in flight loses the new one, and Qwen deletes the credential when the old one is refused. So no Qwen
    // is started to ask: its own file holds the list it last loaded.
    model_discovery: ModelDiscoverySpec::File {
        name: "subscription_credentials.json",
        parse: stored_models,
    },
    // `auto`, `auto-edit` and `yolo` approve on their own; `default` asks before edits and shell commands (0.29.1).
    safe_modes: &["default"],
    start_mode: Some("default"),
    // `/compact` maps to `/compress`; `/clear`, `/reset`, and `/new` wipe transcript state.
    withheld_commands: &["compress", "clear", "reset", "new"],
    compact_command: Some("/compress"),
    hooks: AcpHooks {
        normalize_tool_update: Some(normalize_tool_update),
        tool_name: Some(tool_name),
        settle_request: Some(settle_request),
        custom_request: Some(custom_request),
        encode_custom_answers: Some(encode_custom_answers),
        ..AcpHooks::NONE
    },
    plan_exit: Some(("plan", "default")),
    ..AcpSpec::base(AcpProvider::QwenCode)
};

/// Qwen titles carry the call's arguments (`Shell: <cmd>`); structured `_meta.toolName` is the
/// authoritative tool identifier (trimmed, rejecting whitespace-only values).
fn tool_name(update: &Value) -> Option<&str> {
    update
        .get("_meta")
        .and_then(|m| m.get("toolName"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
}

fn normalize_tool_update(update: &mut Value) {
    // A call announced while its arguments are still streaming carries a placeholder `{}` rawInput.
    if update
        .get("_meta")
        .and_then(|m| m.get("phase"))
        .and_then(Value::as_str)
        == Some("preparing")
    {
        if let Some(obj) = update.as_object_mut() {
            obj.remove("rawInput");
        }
        return;
    }

    let shell_record = update
        .get("rawOutput")
        .and_then(Value::as_object)
        .and_then(|o| {
            if o.get("type").and_then(Value::as_str) != Some("shell_result") {
                return None;
            }
            let output = o.get("output").and_then(Value::as_str)?;
            // `exitCode` must be present and either `null` or an integer.
            let exit_val = o.get("exitCode")?;
            let exit_code = if exit_val.is_null() {
                None
            } else {
                Some(exit_val.as_i64()?)
            };
            // `error` is optional/nullable string; fail match on non-string non-null values.
            let error = match o.get("error") {
                None | Some(Value::Null) => None,
                Some(Value::String(s)) => (!s.is_empty()).then(|| s.clone()),
                Some(_) => return None,
            };
            Some((output.to_string(), error, exit_code))
        });

    let Some((stdout, stderr, exit_code)) = shell_record else {
        return;
    };

    let mut normalized = Map::new();
    normalized.insert("stdout".into(), Value::String(stdout));
    if let Some(err) = stderr {
        normalized.insert("stderr".into(), Value::String(err));
    }
    if let Some(code) = exit_code {
        normalized.insert("exitCode".into(), Value::Number(code.into()));
    }
    update["rawOutput"] = Value::Object(normalized);
    // Strip Qwen's redundant text rendering (`Command: ...\nExit Code: N`).
    retain_content_excluding_text(update, |_| true);
}

/// Settle Qwen's non-interactive mid-turn queue poll and background-task turn-start RPCs.
fn settle_request(method: &str, _params: &Value) -> Option<SettledRequest> {
    match method {
        "craft/drainMidTurnQueue" => Some(SettledRequest {
            reply: json!({ "messages": [], "hasQueuedPrompt": false }),
            timeline_note: None,
        }),
        "_qwencode/start_turn" => Some(SettledRequest {
            reply: json!({ "accepted": true }),
            timeline_note: None,
        }),
        _ => None,
    }
}

/// Project Qwen's `ask_user_question` (`session/request_permission` with
/// `toolCall._meta.qwenInteractionKind == "user_question"`) into CodeConnect's canonical
/// `AskUserQuestion` card with `ReplyCodec::Custom`.
fn custom_request(
    method: &str,
    params: &Value,
    tool_use_id: &str,
) -> Result<Option<ProjectedInteraction>, RpcError> {
    if method != "session/request_permission" {
        return Ok(None);
    }
    let Some(meta) = params
        .get("toolCall")
        .and_then(|tc| tc.get("_meta"))
        .and_then(Value::as_object)
    else {
        return Ok(None);
    };
    if meta.get("qwenInteractionKind").and_then(Value::as_str) != Some("user_question") {
        return Ok(None);
    }
    let Some(raw_questions) = meta.get("qwenQuestions").and_then(Value::as_array) else {
        return Err(RpcError::invalid_params(
            "qwen user_question missing qwenQuestions array",
        ));
    };
    if raw_questions.is_empty() {
        return Err(RpcError::invalid_params(
            "qwen user_question has empty qwenQuestions",
        ));
    }

    let mut ui_questions = Vec::with_capacity(raw_questions.len());
    let mut meta_questions = Vec::with_capacity(raw_questions.len());
    let mut seen_questions = HashSet::new();

    for (idx, q) in raw_questions.iter().enumerate() {
        let raw_qtext = q
            .get("question")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| {
                RpcError::invalid_params(format!("qwen question {} missing text", idx + 1))
            })?;
        let mut qtext = raw_qtext.to_string();
        if !seen_questions.insert(fold_spaces(&qtext)) {
            qtext = format!("{qtext} ({})", idx + 1);
            if !seen_questions.insert(fold_spaces(&qtext)) {
                return Err(RpcError::invalid_params(format!(
                    "qwen duplicate question prompt: {qtext}"
                )));
            }
        }
        let header = q
            .get("header")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| format!("Q{}", idx + 1));
        let multi = q
            .get("multiSelect")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let raw_opts = q
            .get("options")
            .and_then(Value::as_array)
            .filter(|opts| !opts.is_empty())
            .ok_or_else(|| {
                RpcError::invalid_params(format!("qwen question {} has no options", idx + 1))
            })?;

        let mut labels = Vec::with_capacity(raw_opts.len());
        let mut ui_opts = Vec::with_capacity(raw_opts.len());
        for opt in raw_opts {
            let label = opt.get("label").and_then(Value::as_str).ok_or_else(|| {
                RpcError::invalid_params(format!(
                    "qwen question {} has option missing label",
                    idx + 1
                ))
            })?;
            labels.push(label.to_string());
            let mut ui_opt = Map::new();
            ui_opt.insert("label".into(), Value::String(label.to_string()));
            if let Some(desc) = opt
                .get("description")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                ui_opt.insert("description".into(), Value::String(desc.to_string()));
            }
            ui_opts.push(Value::Object(ui_opt));
        }
        validate_unique_labels(
            labels.iter().map(String::as_str),
            &format!("qwen question {}", idx + 1),
        )?;

        ui_questions.push(json!({
            "question": qtext,
            "header": header,
            "multiSelect": multi,
            "allowOther": true,
            "options": ui_opts,
        }));
        meta_questions.push(json!({
            "multiSelect": multi,
            "labels": labels,
        }));
    }

    // Honor advertised `allow_once` / `reject_once` optionIds when present (defaulting to Qwen's
    // canonical `proceed_once` and `cancelled` when `options` omits them).
    let advertised = params.get("options").and_then(Value::as_array);
    let proceed_option_id = advertised
        .and_then(|opts| {
            opts.iter().find_map(|o| {
                (o.get("kind").and_then(Value::as_str) == Some("allow_once"))
                    .then(|| o.get("optionId").and_then(Value::as_str))
                    .flatten()
                    .filter(|s| !s.trim().is_empty())
            })
        })
        .unwrap_or("proceed_once");
    let cancel_reply = json!({ "outcome": { "outcome": "cancelled" } });
    let decline_reply = advertised
        .and_then(|opts| {
            opts.iter().find_map(|o| {
                (o.get("kind").and_then(Value::as_str) == Some("reject_once"))
                    .then(|| o.get("optionId").and_then(Value::as_str))
                    .flatten()
                    .filter(|s| !s.trim().is_empty())
            })
        })
        .map(|oid| json!({ "outcome": { "outcome": "selected", "optionId": oid } }))
        .unwrap_or_else(|| cancel_reply.clone());

    Ok(Some(ProjectedInteraction {
        request: PermissionRequest {
            tool_use_id: tool_use_id.to_string(),
            tool_name: ASK_USER_QUESTION.to_string(),
            input: json!({ "questions": ui_questions }),
            options: json!({}),
            tool_call_id: None,
        },
        codec: ReplyCodec::Custom {
            metadata: json!({
                "proceedOptionId": proceed_option_id,
                "questions": meta_questions,
            }),
            decline_reply,
            cancel_reply,
        },
    }))
}

/// Encode structured `QuestionAnswer`s back to Qwen's `{ outcome: { outcome: "selected",
/// optionId }, answers: { "0": "...", "1": "..." } }` wire reply.
fn encode_custom_answers(answers: &[QuestionAnswer], metadata: &Value) -> Result<Value, String> {
    let questions = metadata
        .get("questions")
        .and_then(Value::as_array)
        .ok_or("qwen question metadata missing questions")?;
    if answers.len() != questions.len() {
        return Err(format!(
            "expected {} qwen answer(s), got {}",
            questions.len(),
            answers.len()
        ));
    }
    let proceed_option_id = metadata
        .get("proceedOptionId")
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .unwrap_or("proceed_once");

    let mut map = Map::new();
    for (idx, (q, ans)) in questions.iter().zip(answers).enumerate() {
        let multi = q
            .get("multiSelect")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let labels = q
            .get("labels")
            .and_then(Value::as_array)
            .ok_or("qwen question metadata missing labels")?;
        let other = ans
            .other
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty());

        let mut parts: Vec<&str> = Vec::new();
        let mut seen_idx = HashSet::new();
        for &sel in &ans.selected {
            if !seen_idx.insert(sel) {
                return Err(format!("qwen question {} selects option twice", idx + 1));
            }
            let label = labels
                .get(sel as usize)
                .and_then(Value::as_str)
                .ok_or_else(|| format!("qwen question {} option out of range", idx + 1))?;
            parts.push(label);
        }
        if !multi {
            if !parts.is_empty() && other.is_some() {
                return Err(format!(
                    "qwen single-select question {} cannot combine choice and Other",
                    idx + 1
                ));
            }
            if parts.len() > 1 {
                return Err(format!(
                    "qwen single-select question {} accepts at most one choice",
                    idx + 1
                ));
            }
        }
        if let Some(typed) = other {
            parts.push(typed);
        }
        if parts.is_empty() {
            return Err(format!("qwen question {} requires an answer", idx + 1));
        }
        map.insert(idx.to_string(), Value::String(parts.join(", ")));
    }

    Ok(json!({
        "outcome": { "outcome": "selected", "optionId": proceed_option_id },
        "answers": Value::Object(map),
    }))
}

/// `subscription_credentials.json`'s `models` (ids) and `modelMetadata` (names), as a live session's menu names them:
/// each id carries the suffix of the auth type.
fn stored_models(value: &Value) -> Vec<AgentModel> {
    value["models"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|id| {
            let id = id.as_str()?;
            let metadata = value["modelMetadata"]
                .as_array()
                .and_then(|all| all.iter().find(|model| model["id"] == id));
            Some(AgentModel {
                value: format!("{id}(qwen-subscription)"),
                label: metadata
                    .and_then(|model| model["name"].as_str())
                    .unwrap_or(id)
                    .to_owned(),
                detail: metadata
                    .and_then(|model| model["description"].as_str())
                    .map(str::to_owned),
                efforts: Vec::new(),
                default_effort: None,
            })
        })
        .collect()
}

fn signed_in(value: &Value) -> bool {
    let tokens = &value["tokens"];
    value["baseUrl"] == "https://auth.qwen.ai"
        && value["clientId"] == "qwen-code-cli"
        && value["revision"].as_str().is_some_and(|s| !s.is_empty())
        && tokens["token_type"] == "Bearer"
        && ["access_token", "refresh_token"]
            .iter()
            .all(|name| tokens[name].as_str().is_some_and(|s| !s.trim().is_empty()))
        && tokens["scope"].is_string()
        && tokens["expires_in"].as_f64().is_some_and(|n| n > 0.0)
        && tokens["expiresAt"].is_number()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ans(selected: Vec<u32>, other: Option<&str>) -> QuestionAnswer {
        QuestionAnswer {
            selected,
            other: other.map(str::to_string),
            notes: None,
        }
    }

    /// The models its file holds, named as a live session's menu names them (measured on 0.29.5: the same three).
    #[test]
    fn stored_models_are_the_menus_models() {
        let file = json!({
            "models": ["qwen4-max", "qwen3.8-flash", "bare"],
            "modelMetadata": [
                {"id": "qwen3.8-flash", "name": "Qwen3.8-Flash", "description": "Fast"},
                {"id": "qwen4-max", "name": "Qwen4-Max"}
            ]
        });
        let models: Vec<_> = stored_models(&file)
            .into_iter()
            .map(|m| (m.value, m.label, m.detail))
            .collect();
        assert_eq!(
            models,
            [
                (
                    "qwen4-max(qwen-subscription)".into(),
                    "Qwen4-Max".into(),
                    None
                ),
                (
                    "qwen3.8-flash(qwen-subscription)".into(),
                    "Qwen3.8-Flash".into(),
                    Some("Fast".into())
                ),
                ("bare(qwen-subscription)".into(), "bare".into(), None),
            ]
        );
        assert!(stored_models(&json!({})).is_empty());
    }

    #[test]
    fn normalize_strips_preparing_placeholder_and_rewrites_shell_result() {
        let mut prep = json!({
            "_meta": { "phase": "preparing", "toolName": "  run_shell_command  " },
            "rawInput": {}
        });
        assert_eq!(tool_name(&prep), Some("run_shell_command"));
        assert_eq!(tool_name(&json!({ "_meta": { "toolName": "   " } })), None);
        normalize_tool_update(&mut prep);
        assert!(prep.get("rawInput").is_none());

        let mut done = json!({
            "status": "failed",
            "rawOutput": {
                "type": "shell_result",
                "output": "partial",
                "exitCode": null,
                "error": "timed out"
            },
            "content": [
                { "type": "content", "content": { "type": "text", "text": "Command: sleep 99\nExit Code: null" } },
                { "type": "diff", "path": "x.txt", "newText": "hi" }
            ]
        });
        normalize_tool_update(&mut done);
        assert_eq!(
            done["rawOutput"],
            json!({ "stdout": "partial", "stderr": "timed out" })
        );
        assert_eq!(done["content"].as_array().unwrap().len(), 1);
        assert_eq!(done["content"][0]["type"], "diff");
    }

    #[test]
    fn settle_request_handles_mid_turn_queue_and_start_turn() {
        assert_eq!(
            settle_request("craft/drainMidTurnQueue", &json!({}))
                .unwrap()
                .reply,
            json!({ "messages": [], "hasQueuedPrompt": false })
        );
        assert_eq!(
            settle_request("_qwencode/start_turn", &json!({}))
                .unwrap()
                .reply,
            json!({ "accepted": true })
        );
        assert!(settle_request("unknown/method", &json!({})).is_none());
    }

    #[test]
    fn user_question_honors_options_and_encodes_indexed_answers() {
        let params = json!({
            "toolCall": {
                "_meta": {
                    "qwenInteractionKind": "user_question",
                    "qwenQuestions": [
                        {
                            "question": "Pick runtime",
                            "header": "Runtime",
                            "multiSelect": false,
                            "options": [
                                { "label": "Node", "description": "Node.js 22" },
                                { "label": "Bun" }
                            ]
                        },
                        {
                            "question": "Select features",
                            "multiSelect": true,
                            "options": [
                                { "label": "Lint" },
                                { "label": "Test" }
                            ]
                        }
                    ]
                }
            },
            "options": [
                { "optionId": "submit_answers", "kind": "allow_once" },
                { "optionId": "reject_once", "kind": "reject_once" }
            ]
        });
        let proj = custom_request("session/request_permission", &params, "u/1")
            .unwrap()
            .unwrap();
        assert_eq!(proj.request.tool_name, ASK_USER_QUESTION);
        assert_eq!(proj.request.input["questions"][0]["allowOther"], true);
        assert_eq!(
            proj.request.input["questions"][0]["options"][0]["description"],
            "Node.js 22"
        );

        let reply = proj
            .codec
            .encode_answers(
                &[ans(vec![1], None), ans(vec![0], Some("Bench"))],
                Some(encode_custom_answers),
            )
            .unwrap();
        assert_eq!(
            reply,
            json!({
                "outcome": { "outcome": "selected", "optionId": "submit_answers" },
                "answers": { "0": "Bun", "1": "Lint, Bench" }
            })
        );
        // Decline selects `reject_once` while Cancel returns `cancelled`.
        assert_eq!(
            proj.codec.encode_decline().unwrap(),
            json!({ "outcome": { "outcome": "selected", "optionId": "reject_once" } })
        );
        assert_eq!(
            proj.codec.encode_cancel(),
            json!({ "outcome": { "outcome": "cancelled" } })
        );

        // Single-select combining choice + Other must fail closed.
        assert!(proj
            .codec
            .encode_answers(
                &[ans(vec![0], Some("Deno")), ans(vec![1], None)],
                Some(encode_custom_answers),
            )
            .is_err());

        // Malformed empty qwenQuestions fails closed with -32602.
        let bad = json!({
            "toolCall": {
                "_meta": {
                    "qwenInteractionKind": "user_question",
                    "qwenQuestions": []
                }
            }
        });
        assert_eq!(
            custom_request("session/request_permission", &bad, "u/2")
                .unwrap_err()
                .code,
            -32602
        );
    }
}
