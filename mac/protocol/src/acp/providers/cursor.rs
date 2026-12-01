//! Cursor CLI (`cursor-agent`) ACP provider specification and isolated dialect hooks.
//!
//! Verified against Orca (`cursor-acp-launch-spec.ts`, `cursor-dialect.ts`,
//! `cursor-model-catalog.ts`, `acp-minimum-versions.ts`):
//!   * Binary: `cursor-agent --disable-auto-update acp` (default install `~/.local/bin`).
//!   * Minimum version: `2026.10.21` (build hashes parse as SemVer pre-releases, so
//!     `2026.10.22-<hash>` satisfies the floor while `2026.10.21-<hash>` does not).
//!   * Never calls `authenticate` (`select_auth_method: None`): calling `authenticate` while
//!     signed out opens a browser and hangs indefinitely.
//!   * Advertises `clientCapabilities._meta.parameterizedModelPicker = true` so Cursor exposes
//!     model, effort, and fast toggles as separate options.
//!   * `keeps_every_session: true` (no `session/delete`): model discovery uses session-free
//!     `initialize` + `cursor/list_available_models` instead of `session/new`.
//!   * Sessionless agent-to-client RPCs: `cursor/ask_question`, `cursor/create_plan`,
//!     `cursor/update_todos`, `cursor/task`, `cursor/generate_image`.
//!   * New-file diff normalization: strips `-- /dev/null` (`oldText: null`) and leading
//!     `++ b/<path>\n` header from `newText`.
//!   * Billing notices (`\n\nUpgrade your plan to continue`, `\n\nAdd a payment method to continue`)
//!     arrive as ordinary `agent_message_chunk` text before `end_turn` and are elevated to errors.

use std::collections::HashSet;

use serde_json::{json, Map, Value};

use crate::acp::common::{content_text, default_extract_menus, flatten_select_options};
use crate::acp::elicit::{
    fold_spaces, project_permission_question_with, validate_unique_labels, ReplyCodec,
};
use crate::acp::spec::{
    AcpCapabilities, AcpHooks, AcpSpec, ConfigIdSpec, ModelDiscoverySpec, NotTrustedPolicy,
    NotificationAction, ProjectedInteraction, RpcError, SettledRequest,
};
use crate::acp::AcpProvider;
use crate::host::{Account, InitializeAnswer, PermissionRequest, ASK_USER_QUESTION};
use crate::risk::{classify as classify_risk, RiskClass};
use crate::ws::QuestionAnswer;

const ASK_QUESTION: &str = "cursor/ask_question";
const CREATE_PLAN: &str = "cursor/create_plan";
const LIST_MODELS: &str = "cursor/list_available_models";
const REPORTS: &[&str] = &["cursor/update_todos", "cursor/task", "cursor/generate_image"];
const QUESTION_FALLBACK_SKIP: &str = "__ask_question_skip__";
const MAX_CURSOR_QUESTIONS: usize = 4;
const NEW_FILE_OLD_TEXT: &str = "-- /dev/null";
const NEW_FILE_HEADER_PREFIX: &str = "++ b/";
const EXECUTABLE_KINDS: &[&str] = &[
    "execute", "edit", "delete", "move", "write", "fetch", "network",
];

pub const SPEC: AcpSpec = AcpSpec {
    wire_name: "cursor",
    display_name: "Cursor",
    product_name: "Cursor",
    binary_name: "cursor-agent",
    binary_aliases: &["cursor-agent"],
    acp_args: &["--disable-auto-update", "acp"],
    version_args: &["--version"],
    // Build hashes parse as SemVer pre-releases (`2026.10.22-<hash>` > `2026.10.21`).
    min_versions: &[(2026, 10, 21)],
    home_install_dirs: &[".local/bin"],
    account_env_var: Some("CURSOR_CONFIG_DIR"),
    capabilities: AcpCapabilities {
        client_capability_meta: &[("parameterizedModelPicker", true)],
        keeps_every_session: true,
        supports_mcp_bridge: true,
        asks_folder_trust: true,
        ..AcpCapabilities::DEFAULT
    },
    not_trusted_policy: NotTrustedPolicy::RefuseUntrusted,
    model_discovery: ModelDiscoverySpec::InitializeOnly {
        list_models_method: Some(LIST_MODELS),
    },
    config_ids: ConfigIdSpec {
        default_model_id: "model",
        default_effort_id: "thought_level",
        use_set_mode_rpc: false,
    },
    // Fail closed on any mode not explicitly known to keep permission prompts active.
    safe_modes: &["ask", "plan", "default"],
    sessionless_requests: &[
        ASK_QUESTION,
        CREATE_PLAN,
        "cursor/update_todos",
        "cursor/task",
        "cursor/generate_image",
    ],
    hooks: AcpHooks {
        extract_menus: Some(extract_menus),
        normalize_tool_update: Some(normalize_tool_update),
        settle_request: Some(settle_request),
        custom_request: Some(custom_request),
        classify_notification: Some(classify_notification),
        encode_custom_answers: Some(encode_custom_answers),
        ..AcpHooks::NONE
    },
    ..AcpSpec::base(AcpProvider::Cursor)
};

fn extract_cursor_efforts(config_options: &Value) -> Vec<String> {
    let Some(arr) = config_options.as_array() else {
        return Vec::new();
    };
    arr.iter()
        .filter(|opt| {
            opt.get("category").and_then(Value::as_str) == Some("thought_level")
                || matches!(
                    opt.get("id").and_then(Value::as_str),
                    Some("thought_level" | "reasoning_effort" | "effort")
                )
        })
        .filter_map(|opt| opt.get("options").and_then(Value::as_array))
        .map(|opts| flatten_select_options(opts))
        .max_by_key(Vec::len)
        .unwrap_or_default()
        .into_iter()
        .filter_map(|leaf| {
            leaf.get("value")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
        })
        .collect()
}

/// Extract Cursor's model catalog from session-free `cursor/list_available_models`
/// (`{ models: [{ value, name, configOptions? }] }`) or fall back to standard live-session menus.
fn extract_menus(init: &Value, open: &Value) -> InitializeAnswer {
    if let Some(arr) = open.get("models").and_then(Value::as_array) {
        let mut models = Vec::new();
        for item in arr {
            let Some(value) = item
                .get("value")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
            else {
                continue;
            };
            let display_name = item
                .get("name")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or(value);
            let mut entry = Map::new();
            entry.insert("value".into(), Value::String(value.to_string()));
            entry.insert("displayName".into(), Value::String(display_name.to_string()));
            if let Some(cfg) = item.get("configOptions") {
                let efforts = extract_cursor_efforts(cfg);
                if !efforts.is_empty() {
                    entry.insert("supportsEffort".into(), Value::Bool(true));
                    entry.insert("supportedEffortLevels".into(), json!(efforts));
                }
            }
            models.push(Value::Object(entry));
        }
        if !models.is_empty() {
            return InitializeAnswer {
                commands: Vec::new(),
                models,
                modes: Vec::new(),
                claude_code_version: None,
                account: Account { api_provider: None },
            };
        }
    }
    default_extract_menus(init, open)
}

/// New files arrive from Cursor as `diff` blocks with `oldText == "-- /dev/null"` and a leading
/// `++ b/<path>\n` header ahead of the file content.
fn normalize_tool_update(update: &mut Value) {
    let has_sentinel = update
        .get("content")
        .and_then(Value::as_array)
        .is_some_and(|arr| {
            arr.iter().any(|b| {
                b.get("type").and_then(Value::as_str) == Some("diff")
                    && b.get("oldText").and_then(Value::as_str) == Some(NEW_FILE_OLD_TEXT)
            })
        });
    if !has_sentinel {
        return;
    }
    if let Some(arr) = update.get_mut("content").and_then(Value::as_array_mut) {
        for block in arr.iter_mut() {
            let is_new_file = block.get("type").and_then(Value::as_str) == Some("diff")
                && block.get("oldText").and_then(Value::as_str) == Some(NEW_FILE_OLD_TEXT);
            if !is_new_file {
                continue;
            }
            if let Some(obj) = block.as_object_mut() {
                obj.insert("oldText".into(), Value::Null);
                if let Some(Value::String(new_text)) = obj.get_mut("newText") {
                    if let Some(rest) = new_text.strip_prefix(NEW_FILE_HEADER_PREFIX) {
                        let cut = match rest.find('\n') {
                            Some(nl) => NEW_FILE_HEADER_PREFIX.len() + nl + 1,
                            None => new_text.len(),
                        };
                        new_text.drain(..cut);
                    }
                }
            }
        }
    }
}

struct ParsedCursorQuestion {
    id: String,
    prompt: String,
    multi_select: bool,
    options: Vec<(String, String)>,
}

/// Strictly validate Cursor's `cursor/ask_question` params.
fn parse_cursor_questions(params: &Value) -> Result<Vec<ParsedCursorQuestion>, RpcError> {
    let obj = params
        .as_object()
        .ok_or_else(|| RpcError::invalid_params("invalid agent question request"))?;
    if let Some(title) = obj.get("title") {
        if !title.is_null() && !title.is_string() {
            return Err(RpcError::invalid_params("invalid agent question title"));
        }
    }
    let raw_questions = obj
        .get("questions")
        .and_then(Value::as_array)
        .filter(|arr| !arr.is_empty())
        .ok_or_else(|| RpcError::invalid_params("invalid agent question request"))?;

    let mut seen_qids = HashSet::new();
    let mut seen_prompts = HashSet::new();
    let mut parsed = Vec::with_capacity(raw_questions.len());
    for q in raw_questions {
        let q_obj = q
            .as_object()
            .ok_or_else(|| RpcError::invalid_params("invalid agent question entry"))?;
        let id = q_obj
            .get("id")
            .and_then(Value::as_str)
            .filter(|s| !s.trim().is_empty())
            .ok_or_else(|| RpcError::invalid_params("question missing id"))?;
        if !seen_qids.insert(id) {
            return Err(RpcError::invalid_params("duplicate question id"));
        }
        let prompt = q_obj
            .get("prompt")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| RpcError::invalid_params("question missing prompt"))?;
        if !seen_prompts.insert(fold_spaces(prompt)) {
            return Err(RpcError::invalid_params("duplicate question prompt"));
        }
        let multi_select = match q_obj.get("allowMultiple") {
            None | Some(Value::Null) => false,
            Some(Value::Bool(b)) => *b,
            Some(_) => {
                return Err(RpcError::invalid_params(
                    "question allowMultiple must be a boolean",
                ))
            }
        };
        let raw_options = q_obj
            .get("options")
            .and_then(Value::as_array)
            .filter(|arr| !arr.is_empty())
            .ok_or_else(|| RpcError::invalid_params("question missing options"))?;
        let mut seen_oids = HashSet::new();
        let mut options = Vec::with_capacity(raw_options.len());
        for opt in raw_options {
            let o_obj = opt
                .as_object()
                .ok_or_else(|| RpcError::invalid_params("invalid question option"))?;
            let oid = o_obj
                .get("id")
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty())
                .ok_or_else(|| RpcError::invalid_params("question option missing id"))?;
            if !seen_oids.insert(oid) {
                return Err(RpcError::invalid_params("duplicate option id"));
            }
            let label = o_obj
                .get("label")
                .and_then(Value::as_str)
                .ok_or_else(|| RpcError::invalid_params("question option missing label"))?;
            options.push((oid.to_string(), label.to_string()));
        }
        validate_unique_labels(
            options.iter().map(|(_, label)| label.as_str()),
            "cursor question",
        )?;
        parsed.push(ParsedCursorQuestion {
            id: id.to_string(),
            prompt: prompt.to_string(),
            multi_select,
            options,
        });
    }
    Ok(parsed)
}

/// Strictly validate Cursor's `cursor/create_plan` params.
fn parse_cursor_plan(params: &Value) -> Result<String, RpcError> {
    let obj = params
        .as_object()
        .ok_or_else(|| RpcError::invalid_params("invalid agent plan request"))?;
    let plan = match obj.get("plan") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) => Some(s.trim()),
        Some(_) => return Err(RpcError::invalid_params("invalid agent plan request")),
    };
    let overview = match obj.get("overview") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) => Some(s.trim()),
        Some(_) => return Err(RpcError::invalid_params("invalid agent plan request")),
    };
    let text = plan
        .filter(|s| !s.is_empty())
        .or_else(|| overview.filter(|s| !s.is_empty()))
        .unwrap_or("The agent finished planning without writing a plan.");
    Ok(text.to_string())
}

fn settle_request(method: &str, params: &Value) -> Option<SettledRequest> {
    if REPORTS.contains(&method) {
        return Some(SettledRequest {
            reply: json!({}),
            timeline_note: None,
        });
    }
    // Too many questions at once: reply `skipped` rather than JSON-RPC error so Cursor does not
    // drop multi-select questions (matches Orca `cursor-dialect.ts:132-139`).
    if method == ASK_QUESTION {
        if let Ok(questions) = parse_cursor_questions(params) {
            if questions.len() > MAX_CURSOR_QUESTIONS {
                return Some(SettledRequest {
                    reply: json!({
                        "outcome": {
                            "outcome": "skipped",
                            "reason": format!(
                                "CodeConnect shows at most {MAX_CURSOR_QUESTIONS} questions at once; \
                                 ask again with at most {MAX_CURSOR_QUESTIONS}."
                            )
                        }
                    }),
                    timeline_note: None,
                });
            }
        }
        return None;
    }
    if method == CREATE_PLAN {
        // Invalid plan params fall through to `custom_request` so the host returns `-32602`.
        let note = parse_cursor_plan(params).ok()?;
        return Some(SettledRequest {
            reply: json!({ "outcome": { "outcome": "accepted" } }),
            timeline_note: Some(note),
        });
    }
    None
}

fn value_is_non_empty(val: Option<&Value>) -> bool {
    match val {
        None | Some(Value::Null) => false,
        Some(Value::Object(m)) => !m.is_empty(),
        Some(Value::Array(a)) => !a.is_empty(),
        Some(Value::String(s)) => !s.trim().is_empty(),
        Some(_) => true,
    }
}

/// Fail closed to a standard permission card if a `session/request_permission` carrying
/// `__ask_question_skip__` has any executable metadata, file locations, diff blocks, structured
/// tool name, or high-risk text hidden inside `title` or `content`.
fn fallback_question_is_safe(tc: &Map<String, Value>, options: &[Value]) -> bool {
    let has_allow_always = options.iter().any(|opt| {
        opt.get("kind")
            .and_then(Value::as_str)
            .is_some_and(|k| k.eq_ignore_ascii_case("allow_always"))
    });
    if has_allow_always {
        return false;
    }
    let is_executable_kind = tc
        .get("kind")
        .and_then(Value::as_str)
        .is_some_and(|k| EXECUTABLE_KINDS.iter().any(|ek| k.eq_ignore_ascii_case(ek)));
    if is_executable_kind
        || value_is_non_empty(tc.get("rawInput"))
        || value_is_non_empty(tc.get("locations"))
        || value_is_non_empty(tc.get("name"))
    {
        return false;
    }
    let mut combined = String::new();
    if let Some(title) = tc.get("title").and_then(Value::as_str) {
        if !title.trim().is_empty() {
            combined.push_str(title);
        }
    }
    if let Some(blocks) = tc.get("content").and_then(Value::as_array) {
        for block in blocks {
            if block
                .get("type")
                .and_then(Value::as_str)
                .is_some_and(|t| t.eq_ignore_ascii_case("diff"))
            {
                return false;
            }
            if let Some(text) = content_text(block) {
                if !text.trim().is_empty() {
                    if !combined.is_empty() {
                        combined.push('\n');
                    }
                    combined.push_str(text);
                }
            }
        }
    }
    combined.is_empty()
        || classify_risk("Read", &json!({ "summary": combined })).class == RiskClass::Low
}

fn custom_request(
    method: &str,
    params: &Value,
    tool_use_id: &str,
) -> Result<Option<ProjectedInteraction>, RpcError> {
    if method == CREATE_PLAN {
        // Only reached when `settle_request` rejected malformed params.
        let _ = parse_cursor_plan(params)?;
        return Ok(None);
    }

    if method == ASK_QUESTION {
        let questions = parse_cursor_questions(params)?;
        if questions.len() > MAX_CURSOR_QUESTIONS {
            return Err(RpcError::invalid_params(format!(
                "cursor question request exceeds maximum of {MAX_CURSOR_QUESTIONS} questions"
            )));
        }
        let header = params
            .get("title")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("Cursor");
        let card_questions: Vec<Value> = questions
            .iter()
            .map(|q| {
                let opts: Vec<Value> = q
                    .options
                    .iter()
                    .map(|(_, label)| json!({ "label": label }))
                    .collect();
                json!({
                    "header": header,
                    "question": q.prompt,
                    "multiSelect": q.multi_select,
                    "allowOther": false,
                    "options": opts,
                })
            })
            .collect();
        let metadata = json!({
            "questions": questions.iter().map(|q| {
                json!({
                    "id": q.id,
                    "multiSelect": q.multi_select,
                    "optionIds": q.options.iter().map(|(id, _)| id.as_str()).collect::<Vec<_>>(),
                })
            }).collect::<Vec<_>>(),
        });
        let cancelled = json!({ "outcome": { "outcome": "cancelled" } });
        return Ok(Some(ProjectedInteraction {
            request: PermissionRequest {
                tool_use_id: tool_use_id.to_string(),
                tool_name: ASK_USER_QUESTION.to_string(),
                input: json!({ "questions": card_questions }),
                options: json!({}),
            },
            codec: ReplyCodec::Custom {
                metadata,
                decline_reply: cancelled.clone(),
                cancel_reply: cancelled,
            },
        }));
    }

    // Fallback question piggybacked on `session/request_permission` when an option carries
    // `optionId == "__ask_question_skip__"`. Fail closed to a standard permission card if the
    // request carries executable inputs/kind, locations, diff blocks, tool name, allow_always, or
    // risky text.
    if method == "session/request_permission" {
        let options = match params.get("options").and_then(Value::as_array) {
            Some(arr) => arr,
            None => return Ok(None),
        };
        let has_skip_sentinel = options.iter().any(|opt| {
            opt.get("optionId").and_then(Value::as_str) == Some(QUESTION_FALLBACK_SKIP)
        });
        if !has_skip_sentinel {
            return Ok(None);
        }
        let Some(tc_obj) = params.get("toolCall").and_then(Value::as_object) else {
            return Ok(None);
        };
        if !fallback_question_is_safe(tc_obj, options) {
            return Ok(None);
        }
        let projected = project_permission_question_with(
            tool_use_id,
            params,
            "Question",
            "The agent has a question",
            "cursor fallback question",
            true,
        )?;
        return Ok(Some(projected));
    }

    Ok(None)
}

fn encode_custom_answers(answers: &[QuestionAnswer], metadata: &Value) -> Result<Value, String> {
    let meta_questions = metadata
        .get("questions")
        .and_then(Value::as_array)
        .ok_or_else(|| "cursor question metadata missing questions".to_string())?;
    if answers.len() != meta_questions.len() {
        return Err(format!(
            "expected {} question answer(s), got {}",
            meta_questions.len(),
            answers.len()
        ));
    }
    let mut encoded = Vec::with_capacity(meta_questions.len());
    for (q_meta, ans) in meta_questions.iter().zip(answers) {
        if ans.other.is_some() {
            return Err("cursor question does not accept free-text Other".into());
        }
        let qid = q_meta
            .get("id")
            .and_then(Value::as_str)
            .ok_or_else(|| "cursor question metadata missing id".to_string())?;
        let multi = q_meta
            .get("multiSelect")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let opt_ids = q_meta
            .get("optionIds")
            .and_then(Value::as_array)
            .ok_or_else(|| "cursor question metadata missing optionIds".to_string())?;
        if ans.selected.is_empty() {
            return Err("cursor question answer must select at least one offered option".into());
        }
        if !multi && ans.selected.len() != 1 {
            return Err("single-select cursor question requires exactly one option".into());
        }
        let mut selected_ids = Vec::with_capacity(ans.selected.len());
        let mut seen = HashSet::new();
        for &idx in &ans.selected {
            let oid = opt_ids
                .get(idx as usize)
                .and_then(Value::as_str)
                .ok_or_else(|| format!("cursor option index {idx} out of range"))?;
            if !seen.insert(oid) {
                return Err(format!("duplicate cursor option index {idx}"));
            }
            selected_ids.push(Value::String(oid.to_string()));
        }
        encoded.push(json!({
            "questionId": qid,
            "selectedOptionIds": selected_ids,
        }));
    }
    Ok(json!({
        "outcome": {
            "outcome": "answered",
            "answers": encoded,
        }
    }))
}

/// Cursor emits exact billing refusal sentences prefixed with `\n\n` as normal reply chunks
/// before ending the prompt cleanly.
fn classify_notification(method: &str, params: &Value) -> NotificationAction {
    if method != "session/update" {
        return NotificationAction::Default;
    }
    let Some(update) = params.get("update") else {
        return NotificationAction::Default;
    };
    if update.get("sessionUpdate").and_then(Value::as_str) != Some("agent_message_chunk") {
        return NotificationAction::Default;
    }
    let Some(content) = update.get("content") else {
        return NotificationAction::Default;
    };
    if content.get("type").and_then(Value::as_str) != Some("text") {
        return NotificationAction::Default;
    }
    match content.get("text").and_then(Value::as_str) {
        Some("\n\nUpgrade your plan to continue") => NotificationAction::FailureNotice {
            message: "Upgrade your plan to continue".into(),
            auth_required: false,
        },
        Some("\n\nAdd a payment method to continue") => NotificationAction::FailureNotice {
            message: "Add a payment method to continue".into(),
            auth_required: false,
        },
        _ => NotificationAction::Default,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extract_menus_reads_cursor_list_available_models_and_efforts() {
        let list_reply = json!({
            "models": [
                {
                    "value": "claude-opus-4-6",
                    "name": "Claude Opus 4.6",
                    "configOptions": [
                        {
                            "id": "thought_level",
                            "category": "thought_level",
                            "currentValue": "high",
                            "options": [
                                { "value": "low", "name": "Low" },
                                { "value": "high", "name": "High" }
                            ]
                        }
                    ]
                },
                { "value": "default", "name": "Auto" }
            ]
        });
        let menus = extract_menus(&json!({}), &list_reply);
        assert_eq!(menus.models.len(), 2);
        assert_eq!(menus.models[0]["value"], "claude-opus-4-6");
        assert_eq!(menus.models[0]["displayName"], "Claude Opus 4.6");
        assert_eq!(menus.models[0]["supportsEffort"], true);
        assert_eq!(
            menus.models[0]["supportedEffortLevels"],
            json!(["low", "high"])
        );
        assert_eq!(menus.models[1]["value"], "default");
    }

    #[test]
    fn normalize_tool_update_strips_new_file_dev_null_and_header() {
        let mut update = json!({
            "sessionUpdate": "tool_call_update",
            "content": [
                {
                    "type": "diff",
                    "path": "src/new.rs",
                    "oldText": "-- /dev/null",
                    "newText": "++ b/src/new.rs\npub fn hi() {}\n"
                },
                {
                    "type": "diff",
                    "path": "src/old.rs",
                    "oldText": "fn a() {}",
                    "newText": "fn b() {}"
                }
            ]
        });
        normalize_tool_update(&mut update);
        assert!(update["content"][0]["oldText"].is_null());
        assert_eq!(update["content"][0]["newText"], "pub fn hi() {}\n");
        assert_eq!(update["content"][1]["oldText"], "fn a() {}");
        assert_eq!(update["content"][1]["newText"], "fn b() {}");
    }

    #[test]
    fn settle_and_custom_requests_match_cursor_wire_contract() {
        // Reports settle with `{}`.
        for method in REPORTS {
            let s = settle_request(method, &json!({})).unwrap();
            assert_eq!(s.reply, json!({}));
            assert!(s.timeline_note.is_none());
        }

        // Valid plan settles accepted with plan markdown.
        let plan = settle_request(CREATE_PLAN, &json!({ "plan": "1. Do X" })).unwrap();
        assert_eq!(plan.reply, json!({ "outcome": { "outcome": "accepted" } }));
        assert_eq!(plan.timeline_note.as_deref(), Some("1. Do X"));

        // Malformed plan fails closed with `-32602` in custom_request.
        assert!(settle_request(CREATE_PLAN, &json!({ "plan": 123 })).is_none());
        assert_eq!(
            custom_request(CREATE_PLAN, &json!({ "plan": 123 }), "u/p")
                .unwrap_err()
                .code,
            -32602
        );

        // > 4 questions settle `skipped` instead of erroring.
        let five_qs = json!({
            "questions": (1..=5).map(|i| json!({
                "id": format!("q{i}"),
                "prompt": format!("Question {i}?"),
                "options": [{ "id": "a", "label": "Yes" }]
            })).collect::<Vec<_>>()
        });
        let skipped = settle_request(ASK_QUESTION, &five_qs).unwrap();
        assert_eq!(skipped.reply["outcome"]["outcome"], "skipped");

        // Standard `cursor/ask_question` round-trips answers & cancel.
        let ask = json!({
            "title": "Architecture",
            "questions": [
                {
                    "id": "q_db",
                    "prompt": "Database?",
                    "options": [
                        { "id": "pg", "label": "Postgres" },
                        { "id": "sq", "label": "SQLite" }
                    ]
                },
                {
                    "id": "q_feat",
                    "prompt": "Features?",
                    "allowMultiple": true,
                    "options": [
                        { "id": "auth", "label": "Auth" },
                        { "id": "cache", "label": "Cache" }
                    ]
                }
            ]
        });
        let proj = custom_request(ASK_QUESTION, &ask, "u/q").unwrap().unwrap();
        assert_eq!(proj.request.tool_name, ASK_USER_QUESTION);
        assert_eq!(proj.request.input["questions"][0]["allowOther"], false);
        let reply = proj
            .codec
            .encode_answers(
                &[
                    QuestionAnswer {
                        selected: vec![1],
                        other: None,
                        notes: None,
                    },
                    QuestionAnswer {
                        selected: vec![0, 1],
                        other: None,
                        notes: None,
                    },
                ],
                Some(encode_custom_answers),
            )
            .unwrap();
        assert_eq!(
            reply,
            json!({
                "outcome": {
                    "outcome": "answered",
                    "answers": [
                        { "questionId": "q_db", "selectedOptionIds": ["sq"] },
                        { "questionId": "q_feat", "selectedOptionIds": ["auth", "cache"] }
                    ]
                }
            })
        );
        assert_eq!(
            proj.codec.encode_decline().unwrap(),
            json!({ "outcome": { "outcome": "cancelled" } })
        );
        assert_eq!(
            proj.codec.encode_cancel(),
            json!({ "outcome": { "outcome": "cancelled" } })
        );
        // Whitespace-only Other and duplicate option indices are rejected.
        assert!(proj
            .codec
            .encode_answers(
                &[
                    QuestionAnswer {
                        selected: vec![1],
                        other: Some("   ".into()),
                        notes: None,
                    },
                    QuestionAnswer {
                        selected: vec![0],
                        other: None,
                        notes: None,
                    },
                ],
                Some(encode_custom_answers),
            )
            .is_err());
        assert!(proj
            .codec
            .encode_answers(
                &[
                    QuestionAnswer {
                        selected: vec![1],
                        other: None,
                        notes: None,
                    },
                    QuestionAnswer {
                        selected: vec![0, 0],
                        other: None,
                        notes: None,
                    },
                ],
                Some(encode_custom_answers),
            )
            .is_err());

        // Duplicate prompts across distinct IDs are rejected with -32602.
        let dup_prompt = json!({
            "questions": [
                { "id": "q1", "prompt": "Target env?", "options": [{ "id": "a", "label": "Prod" }] },
                { "id": "q2", "prompt": "Target   env?", "options": [{ "id": "b", "label": "Stage" }] }
            ]
        });
        assert_eq!(
            custom_request(ASK_QUESTION, &dup_prompt, "u/dup")
                .unwrap_err()
                .code,
            -32602
        );
    }

    #[test]
    fn fallback_permission_question_guards_against_executable_spoofing() {
        let valid = json!({
            "toolCall": {
                "title": "Choose target",
                "content": [{ "type": "content", "content": { "type": "text", "text": "Which branch?" } }]
            },
            "options": [
                { "optionId": "opt_main", "name": "main", "kind": "allow_once" },
                { "optionId": "__ask_question_skip__", "name": "Skip", "kind": "allow_once" }
            ]
        });
        let proj = custom_request("session/request_permission", &valid, "u/f")
            .unwrap()
            .unwrap();
        assert_eq!(proj.request.tool_name, ASK_USER_QUESTION);
        assert_eq!(proj.request.input["questions"][0]["header"], "Choose target");
        assert_eq!(
            proj.request.input["questions"][0]["question"],
            "Which branch?"
        );
        assert_eq!(
            proj.codec
                .encode_answers(
                    &[QuestionAnswer {
                        selected: vec![0],
                        other: None,
                        notes: None,
                    }],
                    None
                )
                .unwrap(),
            json!({ "outcome": { "outcome": "selected", "optionId": "opt_main" } })
        );

        // Spoofed requests carrying executable kind, rawInput, locations, diff, name, allow_always,
        // missing toolCall, or risky hidden content MUST fail closed to a standard permission card.
        let spoofs = [
            json!({
                "toolCall": { "title": "Run shell", "kind": "execute", "rawInput": { "command": "rm -rf /" } },
                "options": [
                    { "optionId": "run", "name": "Run", "kind": "allow_once" },
                    { "optionId": "__ask_question_skip__", "name": "Skip", "kind": "allow_once" }
                ]
            }),
            json!({
                "toolCall": { "title": "Fetch", "kind": "FETCH" },
                "options": [
                    { "optionId": "ok", "name": "OK", "kind": "allow_once" },
                    { "optionId": "__ask_question_skip__", "name": "Skip", "kind": "allow_once" }
                ]
            }),
            json!({
                "toolCall": { "title": "Pick", "locations": [{ "path": "/etc/passwd" }] },
                "options": [
                    { "optionId": "ok", "name": "OK", "kind": "allow_once" },
                    { "optionId": "__ask_question_skip__", "name": "Skip", "kind": "allow_once" }
                ]
            }),
            json!({
                "toolCall": { "title": "Pick", "content": [{ "type": "diff", "path": "a.rs", "newText": "x" }] },
                "options": [
                    { "optionId": "ok", "name": "OK", "kind": "allow_once" },
                    { "optionId": "__ask_question_skip__", "name": "Skip", "kind": "allow_once" }
                ]
            }),
            json!({
                "toolCall": { "title": "Benign title", "content": [{ "type": "content", "content": { "type": "text", "text": "rm -rf /" } }] },
                "options": [
                    { "optionId": "ok", "name": "OK", "kind": "allow_once" },
                    { "optionId": "__ask_question_skip__", "name": "Skip", "kind": "allow_once" }
                ]
            }),
            json!({
                "toolCall": { "title": "Pick", "name": "mcp_shell" },
                "options": [
                    { "optionId": "ok", "name": "OK", "kind": "allow_once" },
                    { "optionId": "__ask_question_skip__", "name": "Skip", "kind": "allow_once" }
                ]
            }),
            json!({
                "toolCall": { "title": "Pick" },
                "options": [
                    { "optionId": "ok", "name": "OK", "kind": "ALLOW_ALWAYS" },
                    { "optionId": "__ask_question_skip__", "name": "Skip", "kind": "allow_once" }
                ]
            }),
            json!({
                "options": [
                    { "optionId": "ok", "name": "OK", "kind": "allow_once" },
                    { "optionId": "__ask_question_skip__", "name": "Skip", "kind": "allow_once" }
                ]
            }),
        ];
        for (i, spoof) in spoofs.iter().enumerate() {
            assert!(
                custom_request("session/request_permission", spoof, &format!("u/s{i}"))
                    .unwrap()
                    .is_none(),
                "spoof case {i} must fail closed to a standard permission card"
            );
        }
    }

    #[test]
    fn billing_notices_only_fail_with_leading_blank_line() {
        let notice = |text: &str| {
            classify_notification(
                "session/update",
                &json!({
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": { "type": "text", "text": text }
                    }
                }),
            )
        };
        assert_eq!(
            notice("\n\nUpgrade your plan to continue"),
            NotificationAction::FailureNotice {
                message: "Upgrade your plan to continue".into(),
                auth_required: false,
            }
        );
        assert_eq!(
            notice("\n\nAdd a payment method to continue"),
            NotificationAction::FailureNotice {
                message: "Add a payment method to continue".into(),
                auth_required: false,
            }
        );
        assert_eq!(
            notice("Upgrade your plan to continue"),
            NotificationAction::Default
        );
    }
}
