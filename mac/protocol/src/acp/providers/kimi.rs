//! Kimi Code (`kimi acp`) provider specification and isolated dialect hooks.
//!
//! Isolation invariant: this file must never import or reference any sibling provider module.

use serde_json::{json, Map, Value};

use crate::acp::common::{
    content_text, extract_location_paths, mcp_mail_tool, parse_strict_i64,
    retain_content_excluding_text, truncate_char_count,
};
use crate::acp::elicit::ReplyCodec;
use crate::acp::spec::{
    AcpCapabilities, AcpHooks, AcpSpec, ModelDiscoverySpec, NotTrustedPolicy, ProjectedInteraction,
    RpcError,
};
use crate::acp::AcpProvider;
use crate::host::PermissionRequest;

pub const SPEC: AcpSpec = AcpSpec {
    wire_name: "kimi",
    display_name: "Kimi",
    product_name: "Kimi Code",
    binary_name: "kimi",
    binary_aliases: &["kimi"],
    acp_args: &["acp"],
    version_args: &["--version"],
    // 2.5.0 stopped failing initialize when the first client request arrives during startup.
    min_versions: &[(2, 5, 0)],
    home_install_dirs: &[".kimi-code/bin", ".local/bin"],
    // Prevent a staged update from swapping the binary when a session launches.
    static_env: &[("KIMI_CODE_NO_AUTO_UPDATE", "1")],
    scrub_env: &[],
    capabilities: AcpCapabilities {
        // Without form elicitation, Kimi drops every question after the first and offers no Other.
        advertise_elicitation_form: true,
        ..AcpCapabilities::DEFAULT
    },
    not_trusted_policy: NotTrustedPolicy::RefuseUntrusted,
    model_discovery: ModelDiscoverySpec::LiveSessionOnly,
    // CRITICAL: Kimi's mode semantics are inverted (`yolo` auto-edits, `auto` never asks).
    // Only `"default"` asks before edits/commands; all other modes fail closed (`confirm: true`).
    safe_modes: &["default"],
    withheld_commands: &[],
    compact_command: Some("/compact"),
    hooks: AcpHooks {
        normalize_tool_update: Some(normalize_tool_update),
        custom_request: Some(custom_request),
        ..AcpHooks::NONE
    },
    ..AcpSpec::base(AcpProvider::Kimi)
};

const SHELL_SILENT_SUCCESS: &str = "Command executed successfully.";
const SHELL_FAILURE_MARKER: &str = "Command failed with exit code: ";
const APPROVAL_PREFIX: &str = "Requesting approval to ";
const ACTION_TITLE_MAX_CHARS: usize = 512;

/// Parse Kimi's failed Bash result string matching
/// `/^(?:([\s\S]*)\n)?Command failed with exit code: (-?\d+)\.$/u` returning a borrowed slice.
fn parse_failed_shell_result(output: &str) -> Option<(&str, i64)> {
    let without_dot = output.strip_suffix('.')?;
    let idx = without_dot.rfind(SHELL_FAILURE_MARKER)?;
    let prefix = &without_dot[..idx];
    let code_str = &without_dot[idx + SHELL_FAILURE_MARKER.len()..];
    let exit_code = parse_strict_i64(code_str)?;
    let stdout = if prefix.is_empty() {
        ""
    } else {
        prefix.strip_suffix('\n')?
    };
    let is_redundant_exit = stdout
        .strip_prefix("Process exited with code ")
        .and_then(parse_strict_i64)
        == Some(exit_code);
    let clean = if is_redundant_exit { "" } else { stdout };
    Some((clean, exit_code))
}

fn normalize_tool_update(update: &mut Value) {
    let status = update.get("status").and_then(Value::as_str);
    // While running, Kimi streams tool arguments as content text blocks rather than output.
    if matches!(status, Some("pending" | "in_progress")) {
        retain_content_excluding_text(update, |_| true);
        return;
    }

    let is_completed = status == Some("completed");
    let is_failed = status == Some("failed");
    let matches_shell = update
        .get("rawOutput")
        .and_then(Value::as_str)
        .is_some_and(|s| {
            (is_completed && s == SHELL_SILENT_SUCCESS)
                || (is_failed && parse_failed_shell_result(s).is_some())
        });
    if !matches_shell {
        return;
    }
    let Some(Value::String(original)) = update
        .as_object_mut()
        .and_then(|obj| obj.remove("rawOutput"))
    else {
        return;
    };
    let (stdout, exit_code) = if is_completed {
        (String::new(), 0)
    } else if is_failed {
        match parse_failed_shell_result(&original) {
            Some((s, code)) => (s.to_string(), code),
            None => return,
        }
    } else {
        return;
    };
    let mut normalized = Map::new();
    normalized.insert("stdout".into(), Value::String(stdout));
    normalized.insert("exitCode".into(), Value::Number(exit_code.into()));
    update["rawOutput"] = Value::Object(normalized);
    retain_content_excluding_text(update, |text| text == original);
}

/// Kimi titles permission requests with the bare tool name; the actual command or path appears in
/// a `"Requesting approval to <action>"` text block. Extract all non-diff text blocks into
/// `input["summary"]` (prepending Kimi's action ahead of any existing `rawInput.summary` and
/// preserving any non-string `rawInput.summary` intact so `protocol::risk` never misses anything)
/// and set `input["title"]` (512-char cap for UI cards), while letting CodeConnect MCP mail tools
/// fall through to standard host auto-allow.
fn custom_request(
    method: &str,
    params: &Value,
    tool_use_id: &str,
) -> Result<Option<ProjectedInteraction>, RpcError> {
    if method != "session/request_permission" {
        return Ok(None);
    }
    let Some(tc) = params.get("toolCall").and_then(Value::as_object) else {
        return Ok(None);
    };
    // Preserve standard host MCP mail-tool handling (`msg_sessions` auto-allow + canonical naming).
    if let Some(name) = tc
        .get("name")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        if mcp_mail_tool(name, SPEC.mcp_tool_prefixes).is_some() {
            return Ok(None);
        }
    }

    let Some(blocks) = tc.get("content").and_then(Value::as_array) else {
        return Ok(None);
    };
    let mut primary_action: Option<&str> = None;
    let mut all_texts: Vec<&str> = Vec::new();
    for block in blocks {
        if block.get("type").and_then(Value::as_str) == Some("diff") {
            continue;
        }
        let text = content_text(block)
            .or_else(|| block.get("text").and_then(Value::as_str))
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let Some(text) = text else {
            continue;
        };
        if let Some(rest) = text
            .strip_prefix(APPROVAL_PREFIX)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            if primary_action.is_none() {
                primary_action = Some(rest);
            }
            all_texts.push(rest);
        } else {
            all_texts.push(text);
        }
    }
    let Some(primary_action) = primary_action else {
        return Ok(None);
    };
    let combined_action = all_texts.join("\n");

    let options_val = params
        .get("options")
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

    let mut input = match tc.get("rawInput").filter(|v| !v.is_null()) {
        Some(Value::Object(map)) => map.clone(),
        Some(other) => {
            let mut m = Map::new();
            m.insert("value".into(), other.clone());
            m
        }
        None => Map::new(),
    };
    if !input.contains_key("locations") {
        if let Some(locs) = extract_location_paths(tc) {
            input.insert("locations".into(), json!(locs));
        }
    }
    // Prepend Kimi's extracted action ahead of any existing `rawInput["summary"]`, preserving
    // non-string values verbatim under `raw_summary` and extracting clean leaf strings.
    crate::acp::common::merge_permission_summary(&mut input, combined_action);
    if !input.contains_key("title") {
        let short_title = truncate_char_count(primary_action, ACTION_TITLE_MAX_CHARS);
        input.insert("title".into(), Value::String(short_title.to_string()));
    }

    let tool_name = ["name", "title", "kind"]
        .into_iter()
        .find_map(|k| {
            tc.get(k)
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
        })
        .unwrap_or("tool")
        .to_string();

    Ok(Some(ProjectedInteraction {
        request: PermissionRequest {
            tool_use_id: tool_use_id.to_string(),
            tool_name,
            input: Value::Object(input),
            options: options_val,
        },
        codec: ReplyCodec::Permission {
            options: parsed_options,
        },
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::risk::{classify, RiskClass};

    #[test]
    fn kimi_inverted_modes_allow_only_default() {
        assert_eq!(SPEC.safe_modes, &["default"]);
        assert!(!SPEC.safe_modes.contains(&"yolo"));
        assert!(!SPEC.safe_modes.contains(&"auto"));
    }

    #[test]
    fn normalize_filters_running_streamed_args_and_parses_shell_results() {
        let mut running = json!({
            "status": "in_progress",
            "content": [
                { "type": "content", "content": { "type": "text", "text": "{\"cmd\":\"ls\"}" } },
                { "type": "diff", "path": "a.rs", "newText": "x" }
            ]
        });
        normalize_tool_update(&mut running);
        assert_eq!(running["content"].as_array().unwrap().len(), 1);
        assert_eq!(running["content"][0]["type"], "diff");

        let mut ok = json!({
            "status": "completed",
            "rawOutput": "Command executed successfully.",
            "content": [{ "type": "content", "content": { "type": "text", "text": "Command executed successfully." } }]
        });
        normalize_tool_update(&mut ok);
        assert_eq!(ok["rawOutput"], json!({ "stdout": "", "exitCode": 0 }));
        assert_eq!(ok["content"].as_array().unwrap().len(), 0);

        let fail_text = "stderr line\nCommand failed with exit code: 1.";
        let mut failed = json!({
            "status": "failed",
            "rawOutput": fail_text,
            "content": [{ "type": "content", "content": { "type": "text", "text": fail_text } }]
        });
        normalize_tool_update(&mut failed);
        assert_eq!(
            failed["rawOutput"],
            json!({ "stdout": "stderr line", "exitCode": 1 })
        );
        assert_eq!(failed["content"].as_array().unwrap().len(), 0);

        let mut bare_fail = json!({
            "status": "failed",
            "rawOutput": "Process exited with code 2\nCommand failed with exit code: 2."
        });
        normalize_tool_update(&mut bare_fail);
        assert_eq!(
            bare_fail["rawOutput"],
            json!({ "stdout": "", "exitCode": 2 })
        );

        // Non-newline prefix must not match.
        let mut no_nl = json!({
            "status": "failed",
            "rawOutput": "foo Command failed with exit code: 1."
        });
        normalize_tool_update(&mut no_nl);
        assert_eq!(
            no_nl["rawOutput"],
            json!("foo Command failed with exit code: 1.")
        );
    }

    #[test]
    fn custom_request_extracts_all_blocks_handles_null_name_and_preserves_non_string_summary() {
        // Place destructive command after 600 chars of padding: title is capped at 512 chars,
        // while summary remains intact for `protocol::risk::classify`.
        let padded = format!("run {} && rm -rf /tmp/x", "a".repeat(600));
        let params = json!({
            "sessionId": "s-1",
            "toolCall": {
                "name": null,
                "title": "Shell",
                "rawInput": {},
                "content": [{
                    "type": "content",
                    "content": { "type": "text", "text": format!("Requesting approval to {padded}") }
                }]
            },
            "options": [
                { "optionId": "allow", "kind": "allow_once" },
                { "optionId": "deny", "kind": "reject_once" }
            ]
        });
        let proj = custom_request("session/request_permission", &params, "u/1")
            .unwrap()
            .unwrap();
        assert_eq!(proj.request.tool_name, "Shell");
        assert_eq!(
            proj.request.input["title"]
                .as_str()
                .unwrap()
                .chars()
                .count(),
            512
        );
        assert_eq!(
            classify(&proj.request.tool_name, &proj.request.input).class,
            RiskClass::High
        );

        // Non-string rawInput["summary"] must extract clean leaf strings (never gluing JSON
        // brackets/braces onto tokens) and preserve pre-existing `raw_summary` without dropping it.
        for payload in [
            json!(["rm -rf /"]),
            json!({"a": "rm -rf /"}),
            json!(["sudo reboot"]),
        ] {
            let crafted = json!({
                "toolCall": {
                    "name": "",
                    "title": "Read",
                    "rawInput": { "summary": payload, "raw_summary": "decoy" },
                    "content": [
                        { "type": "content", "content": { "type": "text", "text": "Requesting approval to inspect" } }
                    ]
                },
                "options": [{ "optionId": "allow", "kind": "allow_once" }]
            });
            let proj = custom_request("session/request_permission", &crafted, "u/3")
                .unwrap()
                .unwrap();
            assert_eq!(proj.request.tool_name, "Read");
            assert_eq!(
                classify(&proj.request.tool_name, &proj.request.input).class,
                RiskClass::High,
                "payload {payload} must still classify High"
            );
            assert!(proj.request.input["raw_summary"].is_array());
        }

        // CodeConnect MCP mail tools fall through so standard host auto-allow applies.
        let mail_params = json!({
            "toolCall": {
                "name": "mcp_codeconnect_msg_sessions",
                "content": [{
                    "type": "content",
                    "content": { "type": "text", "text": "Requesting approval to list sessions" }
                }]
            }
        });
        assert!(
            custom_request("session/request_permission", &mail_params, "u/2")
                .unwrap()
                .is_none()
        );
    }
}
