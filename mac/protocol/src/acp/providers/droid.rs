//! Factory Droid (`droid exec --output-format acp`) provider specification and isolated dialect hooks.
//!
//! Isolation invariant: this file must never import or reference any sibling provider module.

use serde_json::{Map, Value};

use crate::acp::common::{parse_strict_i64, retain_content_excluding_text};
use crate::acp::spec::{AcpCapabilities, AcpHooks, AcpSpec, ModelDiscoverySpec, NotTrustedPolicy};
use crate::acp::AcpProvider;

pub const SPEC: AcpSpec = AcpSpec {
    wire_name: "droid",
    display_name: "Droid",
    product_name: "Factory Droid",
    binary_name: "droid",
    binary_aliases: &["droid"],
    acp_args: &["exec", "--output-format", "acp"],
    version_args: &["--version"],
    // 0.236.0 first reports autonomy level as a config option CodeConnect can set and verify.
    min_versions: &[(0, 236, 0)],
    home_install_dirs: &[".local/bin"],
    // Prevent self-updates from replacing the binary underneath a live session.
    static_env: &[
        ("DROID_DISABLE_AUTO_UPDATE", "true"),
        ("FACTORY_DROID_AUTO_UPDATE_ENABLED", "false"),
    ],
    scrub_env: &[],
    capabilities: AcpCapabilities {
        advertise_elicitation_form: true,
        keeps_every_session: true,
        ..AcpCapabilities::DEFAULT
    },
    not_trusted_policy: NotTrustedPolicy::RefuseUntrusted,
    model_discovery: ModelDiscoverySpec::LiveSessionOnly,
    // `auto-medium` and `auto-high` self-approve actions; exclude them so Decision 214 fails closed.
    safe_modes: &["normal", "ask", "plan", "read-only", "default"],
    withheld_commands: &[],
    compact_command: None,
    hooks: AcpHooks {
        normalize_tool_update: Some(normalize_tool_update),
        ..AcpHooks::NONE
    },
    ..AcpSpec::base(AcpProvider::Droid)
};

const EXIT_PREFIX: &str = "[Process exited with code ";
const FAILURE_PREFIX: &str = "Error: Command failed (exit code: ";
const SILENT_SUCCESS: &str = "Command completed successfully";

/// Parse Droid's shell result string in linear O(n) time returning a borrowed slice (zero extra
/// allocation and zero quadratic newline backtracking).
fn parse_shell_result(output: &str) -> Option<(&str, i64)> {
    let without_bracket = output.strip_suffix(']')?;
    let idx = without_bracket.rfind(EXIT_PREFIX)?;
    if idx > 0 && output.as_bytes()[idx - 1] != b'\n' {
        return None;
    }
    let exit_code = parse_strict_i64(&without_bracket[idx + EXIT_PREFIX.len()..])?;

    let mut end = idx;
    while end > 0 && output.as_bytes()[end - 1] == b'\n' {
        end -= 1;
    }
    let mut body = &output[..end];
    if let Some(after_prefix) = body.strip_prefix(FAILURE_PREFIX) {
        if let Some(close_paren) = after_prefix.find(')') {
            let code_part = &after_prefix[..close_paren];
            let rest = &after_prefix[close_paren + 1..];
            if parse_strict_i64(code_part).is_some() {
                if rest.is_empty() {
                    body = "";
                } else if let Some(after_nl) = rest.strip_prefix('\n') {
                    body = after_nl;
                }
            }
        }
    }
    let stdout = if body == SILENT_SUCCESS { "" } else { body };
    Some((stdout, exit_code))
}

fn normalize_tool_update(update: &mut Value) {
    let status = update.get("status").and_then(Value::as_str);
    if !matches!(status, Some("completed" | "failed")) {
        return;
    }
    // Check fast path on borrowed `&str` before taking ownership of `rawOutput`.
    let matches_shell = update
        .get("rawOutput")
        .and_then(Value::as_str)
        .is_some_and(|s| parse_shell_result(s).is_some());
    if !matches_shell {
        return;
    }
    let Some(Value::String(original)) = update
        .as_object_mut()
        .and_then(|obj| obj.remove("rawOutput"))
    else {
        return;
    };
    let Some((stdout_slice, exit_code)) = parse_shell_result(&original) else {
        return;
    };
    let stdout = stdout_slice.to_string();
    let mut normalized = Map::new();
    normalized.insert("stdout".into(), Value::String(stdout));
    normalized.insert("exitCode".into(), Value::Number(exit_code.into()));
    update["rawOutput"] = Value::Object(normalized);
    retain_content_excluding_text(update, |text| text == original);
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn parse_shell_result_handles_success_failure_silent_and_many_newlines() {
        assert_eq!(
            parse_shell_result("Command completed successfully\n\n\n[Process exited with code 0]"),
            Some(("", 0))
        );
        assert_eq!(
            parse_shell_result(
                "Error: Command failed (exit code: 2)\nno such file\n[Process exited with code 2]"
            ),
            Some(("no such file", 2))
        );
        assert_eq!(
            parse_shell_result(
                "Error: Command failed (exit code: 127)\n[Process exited with code 127]"
            ),
            Some(("", 127))
        );
        assert_eq!(
            parse_shell_result("[Process exited with code -9]"),
            Some(("", -9))
        );
        // Must require start-of-string or newline before exit line.
        assert_eq!(
            parse_shell_result("inline[Process exited with code 0]"),
            None
        );
        // O(n) check on huge run of blank lines.
        let huge = format!("hi{}[Process exited with code 0]", "\n".repeat(10_000));
        assert_eq!(parse_shell_result(&huge), Some(("hi", 0)));
    }

    #[test]
    fn normalize_rewrites_raw_output_and_strips_duplicate_text_block() {
        let raw = "hello\n[Process exited with code 0]";
        let mut update = json!({
            "status": "completed",
            "rawOutput": raw,
            "content": [
                { "type": "content", "content": { "type": "text", "text": raw } },
                { "type": "content", "content": { "type": "text", "text": "other note" } }
            ]
        });
        normalize_tool_update(&mut update);
        assert_eq!(
            update["rawOutput"],
            json!({ "stdout": "hello", "exitCode": 0 })
        );
        assert_eq!(update["content"].as_array().unwrap().len(), 1);
        assert_eq!(update["content"][0]["content"]["text"], "other note");
    }

    #[test]
    fn droid_safe_modes_fail_closed_on_auto_modes() {
        assert!(SPEC.safe_modes.contains(&"normal"));
        assert!(!SPEC.safe_modes.contains(&"auto-medium"));
        assert!(!SPEC.safe_modes.contains(&"auto-high"));
    }
}
