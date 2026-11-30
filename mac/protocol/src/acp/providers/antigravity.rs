//! Google Antigravity (`agy acp`) provider specification and isolated dialect hooks.
//!
//! Isolation invariant: this file must never import or reference any sibling provider module.

use std::collections::HashSet;

use serde_json::{json, Value};

use crate::acp::common::{effort_rank, flatten_select_options};
use crate::acp::elicit::{project_acp_form, validate_unique_labels, ReplyCodec};
use crate::acp::spec::{
    AcpCapabilities, AcpHooks, AcpSpec, ConfigIdSpec, ModelDiscoverySpec, NotTrustedPolicy,
    ProjectedInteraction, RpcError,
};
use crate::acp::AcpProvider;
use crate::host::{Account, InitializeAnswer, PermissionRequest, StartOptions, ASK_USER_QUESTION};

pub const SPEC: AcpSpec = AcpSpec {
    wire_name: "antigravity",
    display_name: "Antigravity",
    product_name: "Antigravity",
    binary_name: "agy",
    binary_aliases: &["agy"],
    acp_args: &["acp"],
    version_args: &["--version"],
    min_version: Some((1, 5, 5)),
    home_install_dirs: &[".local/bin"],
    static_env: &[("AGY_CLI_DISABLE_AUTO_UPDATE", "true")],
    scrub_env: &[],
    account_env_var: Some("CODECONNECT_GEMINI_DIR"),
    account_home_flag: Some("--gemini-dir"),
    client_info: None,
    capabilities: AcpCapabilities {
        // Keep false in Phase 1.1 so existing golden `acp.test.ts` initialize assertion stays byte-identical;
        // Phase 1.2 enables elicitation handling explicitly alongside updated host tests.
        advertise_elicitation_form: false,
        client_capability_meta: &[],
        prefer_resume: true,
        require_resume: true,
        supports_additional_directories: true,
        supports_mcp_bridge: true,
        asks_folder_trust: false,
        keeps_every_session: true,
        reopen_moves_session: false,
        retry_busy_prompts: false,
        has_account_facts: true,
        supports_agent_sign_in: true,
        launches_with_model: false,
    },
    not_trusted_policy: NotTrustedPolicy::Isolate {
        extra_args: &[],
        extra_env: &[],
    },
    model_discovery: ModelDiscoverySpec::AntigravityOffer,
    config_ids: ConfigIdSpec {
        default_model_id: "model",
        default_effort_id: "thought_level",
        use_set_mode_rpc: true,
    },
    // Antigravity's built-in modes all ask before destructive operations; unknown future modes fail closed.
    safe_modes: &["default", "accept-edits", "auto", "plan"],
    mcp_tool_prefixes: &["mcp_codeconnect_"],
    sessionless_requests: &[],
    withheld_commands: &["logout"],
    compact_command: Some("/compact"),
    hooks: AcpHooks {
        build_extra_args: Some(build_extra_args),
        extract_menus: Some(extract_family_effort_menus),
        custom_request: Some(custom_request),
        ..AcpHooks::NONE
    },
    ..AcpSpec::base(AcpProvider::Antigravity)
};

fn build_extra_args(_options: &StartOptions, args: &mut Vec<String>) {
    if let Ok(home) = std::env::var("CODECONNECT_GEMINI_DIR") {
        if !home.is_empty() {
            args.push("--gemini-dir".to_string());
            args.push(home);
        }
    }
}

/// Extract Antigravity's per-family effort levels from `models.availableModels` (`<family>-<level>`),
/// borrowing `&str` slices directly from `opening` with zero throwaway `String` collections.
fn extract_family_effort_menus(_init: &Value, opening: &Value) -> InitializeAnswer {
    let config_options = opening
        .get("configOptions")
        .and_then(Value::as_array)
        .map(Vec::as_slice)
        .unwrap_or(&[]);
    let of = |category: &str| -> Vec<&Value> {
        config_options
            .iter()
            .find(|opt| opt.get("category").and_then(Value::as_str) == Some(category))
            .and_then(|opt| opt.get("options"))
            .and_then(Value::as_array)
            .map(|arr| flatten_select_options(arr))
            .unwrap_or_default()
    };
    let model_options = of("model");
    let family_set: HashSet<&str> = model_options
        .iter()
        .filter_map(|opt| opt.get("value").and_then(Value::as_str))
        .collect();
    let ids: Vec<&str> = opening
        .pointer("/models/availableModels")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|m| m.get("modelId").and_then(Value::as_str))
        .collect();

    let mut models = Vec::with_capacity(model_options.len());
    for opt in &model_options {
        let Some(value) = opt.get("value").and_then(Value::as_str) else {
            continue;
        };
        let name = opt.get("name").and_then(Value::as_str).unwrap_or(value);
        let prefix = format!("{value}-");
        let mut levels: Vec<&str> = Vec::new();
        for &id in &ids {
            if family_set.contains(id) {
                continue;
            }
            if let Some(level) = id.strip_prefix(&prefix) {
                if !level.is_empty() && !level.contains('-') && !levels.contains(&level) {
                    levels.push(level);
                }
            }
        }
        levels.sort_by_key(|&l| effort_rank(l));
        models.push(json!({
            "value": value,
            "displayName": name,
            "supportedEffortLevels": levels,
        }));
    }

    let modes = of("mode")
        .into_iter()
        .filter_map(|opt| {
            let value = opt.get("value").and_then(Value::as_str)?;
            let label = opt.get("name").and_then(Value::as_str).unwrap_or(value);
            Some(json!({ "value": value, "label": label }))
        })
        .collect();

    InitializeAnswer {
        commands: Vec::new(),
        models,
        account: Account { api_provider: None },
        claude_code_version: None,
        modes,
    }
}

/// Project Antigravity's `elicitation/create` forms (stripping the dummy count boilerplate) and
/// formless `session/request_permission` questions (`toolCallId` starting with `"interaction_"`),
/// ensuring `interaction_*` questions are never auto-approved.
fn custom_request(
    method: &str,
    params: &Value,
    tool_use_id: &str,
) -> Result<Option<ProjectedInteraction>, RpcError> {
    if method == "elicitation/create" {
        let msg = params
            .get("message")
            .and_then(Value::as_str)
            .map(str::trim)
            .unwrap_or("");
        let strip = is_dummy_question_count(msg).then_some(msg);
        return project_acp_form(tool_use_id, params, "action", false, strip).map(Some);
    }
    if method == "session/request_permission" {
        let tc = &params["toolCall"];
        let call_id = tc.get("toolCallId").and_then(Value::as_str).unwrap_or("");
        if call_id.starts_with("interaction_") {
            let options = params
                .get("options")
                .and_then(Value::as_array)
                .ok_or_else(|| {
                    RpcError::invalid_params("interaction permission missing options")
                })?;
            let mut option_ids = Vec::new();
            let mut labels = Vec::new();
            let mut reject_option_id = None;
            for opt in options {
                let Some(oid) = opt
                    .get("optionId")
                    .and_then(Value::as_str)
                    .filter(|s| !s.trim().is_empty())
                else {
                    continue;
                };
                if reject_option_id.is_none()
                    && opt.get("kind").and_then(Value::as_str) == Some("reject_once")
                {
                    reject_option_id = Some(oid.to_string());
                }
                let label = opt
                    .get("name")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or_else(|| oid.trim());
                option_ids.push(oid.to_string());
                labels.push(label.to_string());
            }
            if option_ids.is_empty() {
                return Err(RpcError::invalid_params(
                    "interaction question has no options",
                ));
            }
            validate_unique_labels(
                labels.iter().map(String::as_str),
                "antigravity interaction question",
            )?;
            let ui_options: Vec<Value> = labels
                .into_iter()
                .map(|label| json!({ "label": label }))
                .collect();
            let question = tc
                .get("title")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("Antigravity has a question");
            return Ok(Some(ProjectedInteraction {
                request: PermissionRequest {
                    tool_use_id: tool_use_id.to_string(),
                    tool_name: ASK_USER_QUESTION.to_string(),
                    input: json!({
                        "questions": [{
                            "question": question,
                            "header": "Question",
                            "multiSelect": false,
                            "allowOther": false,
                            "options": ui_options,
                        }]
                    }),
                    options: json!({}),
                },
                codec: ReplyCodec::SinglePermissionOption {
                    option_ids,
                    reject_option_id,
                },
            }));
        }
    }
    Ok(None)
}

fn is_dummy_question_count(msg: &str) -> bool {
    if msg == "The agent has a question." {
        return true;
    }
    if let Some(rest) = msg.strip_prefix("The agent has ") {
        if let Some(num) = rest.strip_suffix(" questions.") {
            return !num.is_empty() && num.bytes().all(|b| b.is_ascii_digit());
        }
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dummy_question_count_boilerplate_is_stripped_even_with_whitespace() {
        assert!(is_dummy_question_count("The agent has a question."));
        assert!(is_dummy_question_count("The agent has 3 questions."));
        assert!(!is_dummy_question_count("The agent has questions."));
        assert!(!is_dummy_question_count("Choose a deployment target"));

        let params = json!({
            "mode": "form",
            "message": "  The agent has a question.  ",
            "requestedSchema": {
                "type": "object",
                "properties": {
                    "env": { "type": "string", "enum": ["dev", "prod"] }
                }
            }
        });
        let proj = custom_request("elicitation/create", &params, "u/1")
            .unwrap()
            .unwrap();
        // Boilerplate message stripped so the field key is used instead of "The agent has a question."
        assert_eq!(proj.request.input["questions"][0]["question"], "env");
    }

    #[test]
    fn interaction_permission_projects_as_question_and_rejects_duplicate_labels() {
        let params = json!({
            "toolCall": { "toolCallId": "interaction_42", "title": "  Continue?  " },
            "options": [
                { "optionId": "yes", "name": "  Proceed  ", "kind": "allow_once" },
                { "optionId": "no", "name": "", "kind": "reject_once" }
            ]
        });
        let proj = custom_request("session/request_permission", &params, "u/2")
            .unwrap()
            .unwrap();
        assert_eq!(proj.request.tool_name, ASK_USER_QUESTION);
        assert_eq!(proj.request.input["questions"][0]["question"], "Continue?");
        assert_eq!(proj.request.input["questions"][0]["allowOther"], false);
        assert_eq!(
            proj.request.input["questions"][0]["options"],
            json!([{ "label": "Proceed" }, { "label": "no" }])
        );

        let dup = json!({
            "toolCall": { "toolCallId": "interaction_43", "title": "Pick" },
            "options": [
                { "optionId": "a", "name": "Same  label" },
                { "optionId": "b", "name": "Same label" }
            ]
        });
        assert_eq!(
            custom_request("session/request_permission", &dup, "u/3")
                .unwrap_err()
                .code,
            -32602
        );
    }

    #[test]
    fn family_effort_menus_extracts_sorted_efforts_without_family_collisions() {
        let opening = json!({
            "configOptions": [
                {
                    "category": "model",
                    "options": [
                        { "value": "gemini-4", "name": "Gemini 4" },
                        { "value": "gemini-4-pro", "name": "Gemini 4 Pro" }
                    ]
                },
                {
                    "category": "mode",
                    "options": [{ "value": "default", "name": "Default" }]
                }
            ],
            "models": {
                "availableModels": [
                    { "modelId": "gemini-4-high" },
                    { "modelId": "gemini-4-pro" },
                    { "modelId": "gemini-4-low" },
                    { "modelId": "gemini-4-custom" },
                    { "modelId": "gemini-4-medium" }
                ]
            }
        });
        let ans = extract_family_effort_menus(&Value::Null, &opening);
        assert_eq!(ans.models.len(), 2);
        assert_eq!(
            ans.models[0]["supportedEffortLevels"],
            json!(["low", "medium", "high", "custom"])
        );
        assert_eq!(ans.models[1]["supportedEffortLevels"], json!([]));
        assert_eq!(ans.modes, vec![json!({ "value": "default", "label": "Default" })]);
    }
}
