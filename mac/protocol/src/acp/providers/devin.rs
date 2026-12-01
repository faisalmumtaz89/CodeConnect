//! Devin (`devin acp --process-model in-process`) provider specification and isolated dialect hooks.
//!
//! Isolation invariant: this file must never import or reference any sibling provider module.

use serde_json::Value;

use crate::acp::elicit::project_acp_form;
use crate::acp::spec::{
    AcpCapabilities, AcpHooks, AcpSpec, ModelDiscoverySpec, NotTrustedPolicy, ProjectedInteraction,
    RpcError,
};
use crate::acp::AcpProvider;

pub const SPEC: AcpSpec = AcpSpec {
    wire_name: "devin",
    display_name: "Devin",
    product_name: "Devin",
    binary_name: "devin",
    binary_aliases: &["devin"],
    // In-process avoids sharing a long-lived daemon with another session's environment.
    acp_args: &["acp", "--process-model", "in-process"],
    version_args: &["--version"],
    // Release verified live with modes, model selection, and `--process-model in-process`.
    min_versions: &[(3000, 14, 30821)],
    home_install_dirs: &[".local/bin"],
    static_env: &[],
    scrub_env: &[],
    capabilities: AcpCapabilities {
        // Devin's `ask_user_question` rides ACP form elicitation; without it Devin asks in text.
        advertise_elicitation_form: true,
        // Devin does not load external `mcpServers` passed on `session/new`.
        supports_mcp_bridge: false,
        ..AcpCapabilities::DEFAULT
    },
    not_trusted_policy: NotTrustedPolicy::RefuseUntrusted,
    model_discovery: ModelDiscoverySpec::LiveSessionOnly,
    // `smart` and `bypass` self-approve actions; exclude them so Decision 214 fails closed.
    safe_modes: &["ask", "accept-edits"],
    // Devin never receives CodeConnect's MCP server; keep prefixes empty so nothing can spoof it.
    mcp_tool_prefixes: &[],
    // Mode commands bypass the host permission picker; login/logout belong to terminal setup.
    withheld_commands: &["ask", "plan", "code", "smart", "bypass", "login", "logout"],
    compact_command: Some("/compact"),
    hooks: AcpHooks {
        custom_request: Some(custom_request),
        ..AcpHooks::NONE
    },
    ..AcpSpec::base(AcpProvider::Devin)
};

const ALLOW_OTHER_META_KEY: &str = "cognition.ai/allowOther";

/// Recursively detect any key (case-insensitively) naming a cloud-setup flow (`cloudSetup` /
/// `cloud_setup`) anywhere under `_meta` so secret forms fail closed even if nested.
fn contains_cloud_setup_key(val: &Value, depth: u8) -> bool {
    if depth > 8 {
        return true; // Fail closed on pathological nesting.
    }
    match val {
        Value::Object(map) => map.iter().any(|(k, v)| {
            let lower = k.to_ascii_lowercase();
            lower.contains("cloudsetup")
                || lower.contains("cloud_setup")
                || lower.contains("cloud-setup")
                || contains_cloud_setup_key(v, depth + 1)
        }),
        Value::Array(arr) => arr.iter().any(|v| contains_cloud_setup_key(v, depth + 1)),
        _ => false,
    }
}

/// Detect any property schema carrying secret-input hints (`writeOnly: true` or
/// `format: "password"`), which must never be collected via inline write-in into SQLite.
fn schema_requests_secret(params: &Value) -> bool {
    let Some(props) = params
        .get("requestedSchema")
        .and_then(|s| s.get("properties"))
        .and_then(Value::as_object)
    else {
        return false;
    };
    props.values().any(|prop| {
        prop.get("writeOnly").and_then(Value::as_bool) == Some(true)
            || prop
                .get("format")
                .and_then(Value::as_str)
                .is_some_and(|f| f.eq_ignore_ascii_case("password"))
            || prop
                .get("items")
                .and_then(|it| it.get("writeOnly"))
                .and_then(Value::as_bool)
                == Some(true)
            || prop
                .get("items")
                .and_then(|it| it.get("format"))
                .and_then(Value::as_str)
                .is_some_and(|f| f.eq_ignore_ascii_case("password"))
    })
}

/// Only Devin's `ask_user_question` forms (`_meta["cognition.ai/allowOther"] == true`, zero
/// cloud-setup metadata keys, and zero secret-typed properties) are projected to cards.
/// `/cloud-setup` forms may request secrets that would otherwise be persisted into SQLite
/// transcripts, so every other form fails closed with JSON-RPC `-32602`.
fn custom_request(
    method: &str,
    params: &Value,
    tool_use_id: &str,
) -> Result<Option<ProjectedInteraction>, RpcError> {
    if method != "elicitation/create" {
        return Ok(None);
    }
    if params.get("mode").and_then(Value::as_str) == Some("url") {
        return Err(RpcError::invalid_params("unsupported elicitation mode: url"));
    }
    let meta = params.get("_meta");
    let allow_other = meta
        .and_then(Value::as_object)
        .and_then(|m| m.get(ALLOW_OTHER_META_KEY))
        .and_then(Value::as_bool)
        == Some(true);
    let has_cloud_setup = meta.is_some_and(|m| contains_cloud_setup_key(m, 0))
        || params
            .get("requestedSchema")
            .and_then(|s| s.get("_meta"))
            .is_some_and(|m| contains_cloud_setup_key(m, 0));
    if !allow_other || has_cloud_setup || schema_requests_secret(params) {
        return Err(RpcError::invalid_params(
            "Unsupported Devin elicitation form",
        ));
    }
    // Devin's `ask_user_question` reads free-text write-ins directly as the field's string value.
    project_acp_form(tool_use_id, params, "action", true, None).map(Some)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ws::QuestionAnswer;
    use serde_json::json;

    #[test]
    fn cloud_setup_nested_and_secret_elicitations_fail_closed_with_invalid_params() {
        let secret_forms = [
            json!({
                "mode": "form",
                "_meta": {
                    "cognition.ai/allowOther": true,
                    "cognition.ai/cloudSetupStep": "api_keys"
                },
                "requestedSchema": {
                    "type": "object",
                    "properties": { "env": { "type": "string", "enum": ["staging", "prod"] } }
                }
            }),
            json!({
                "mode": "form",
                "_meta": {
                    "cognition.ai/allowOther": true,
                    "cognition.ai": { "cloud_setup": true }
                },
                "requestedSchema": {
                    "type": "object",
                    "properties": { "env": { "type": "string", "enum": ["staging", "prod"] } }
                }
            }),
            json!({
                "mode": "form",
                "_meta": { "cognition.ai/allowOther": true },
                "requestedSchema": {
                    "type": "object",
                    "properties": {
                        "apiKey": { "type": "string", "format": "password", "enum": ["a", "b"] }
                    }
                }
            }),
            json!({
                "mode": "form",
                "_meta": { "cognition.ai/allowOther": true },
                "requestedSchema": {
                    "type": "object",
                    "properties": {
                        "secret": { "type": "string", "writeOnly": true, "enum": ["a", "b"] }
                    }
                }
            }),
            json!({
                "mode": "form",
                "requestedSchema": {
                    "type": "object",
                    "properties": { "env": { "type": "string", "enum": ["staging", "prod"] } }
                }
            }),
            json!({
                "mode": "url",
                "_meta": { "cognition.ai/allowOther": true },
                "url": "https://example.com"
            }),
        ];
        for (i, form) in secret_forms.iter().enumerate() {
            assert_eq!(
                custom_request("elicitation/create", form, &format!("u/{i}"))
                    .unwrap_err()
                    .code,
                -32602,
                "secret/unmarked form #{i} must fail closed"
            );
        }
        assert!(SPEC.mcp_tool_prefixes.is_empty());
    }

    #[test]
    fn allow_other_question_projects_with_inline_write_in_enabled() {
        let form = json!({
            "mode": "form",
            "_meta": { "cognition.ai/allowOther": true },
            "requestedSchema": {
                "type": "object",
                "properties": {
                    "framework": {
                        "type": "string",
                        "title": "Which test runner?",
                        "enum": ["pytest", "vitest"]
                    }
                }
            }
        });
        let proj = custom_request("elicitation/create", &form, "u/4")
            .unwrap()
            .unwrap();
        assert_eq!(proj.request.input["questions"][0]["allowOther"], true);
        let reply = proj
            .codec
            .encode_answers(
                &[QuestionAnswer {
                    selected: vec![],
                    other: Some("cargo test".into()),
                    notes: None,
                }],
                None,
            )
            .unwrap();
        assert_eq!(
            reply,
            json!({ "action": "accept", "content": { "framework": "cargo test" } })
        );
    }
}
