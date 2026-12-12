//! GitHub Copilot (`copilot --acp`) provider specification and isolated dialect hooks.
//!
//! Isolation invariant: this file must never import or reference any sibling provider module.

use serde_json::{Map, Value};

use crate::acp::common::{parse_strict_i64, retain_content_excluding_text, used_percent};
use crate::acp::spec::{
    AccountStatus, AccountUsage, AcpCapabilities, AcpHooks, AcpSpec, ModelDiscoverySpec,
    NotTrustedPolicy, PlanUsage, UsageEndpoint,
};
use crate::acp::AcpProvider;
use crate::ws::UsageWindow;

pub const SPEC: AcpSpec = AcpSpec {
    wire_name: "copilot",
    display_name: "Copilot",
    product_name: "GitHub Copilot",
    binary_name: "copilot",
    binary_aliases: &["copilot"],
    acp_args: &["--acp"],
    version_args: &["--version"],
    // Earlier ACP releases ran without enterprise managed settings (policy, MCP, permissions).
    min_versions: &[(1, 0, 88)],
    home_install_dirs: &[".local/bin"],
    static_env: &[],
    // An inherited allow-all would approve everything behind the chat's permission mode.
    scrub_env: &["COPILOT_ALLOW_ALL"],
    account_env_var: Some("COPILOT_HOME"),
    account_outranking: &["COPILOT_GITHUB_TOKEN", "GH_TOKEN", "GITHUB_TOKEN"],
    account_login: &["login", "--device-code", "--host", "https://github.com"],
    account_credentials: &["config.json"],
    account_status: AccountStatus::File("config.json", |v| selected_login(v).is_some()),
    account_usage: AccountUsage::Endpoint(UsageEndpoint {
        url: "https://api.github.com/copilot_internal/user",
        body: None,
        token: |folder| {
            let config = read_config(&folder.join("config.json")).ok()?;
            selected_login(&config).map(|(_, token)| token.to_owned())
        },
        parse: plan_usage,
    }),
    capabilities: AcpCapabilities {
        supports_accounts: true,
        ..AcpCapabilities::DEFAULT
    },
    not_trusted_policy: NotTrustedPolicy::RefuseUntrusted,
    // Copilot lists no models but in a session. One opened and closed at once is in none of its session lists, but
    // leaves its folder under `session-state`, which the probe removes.
    model_discovery: ModelDiscoverySpec::Acp {
        args: &["--acp"],
        list_method: None,
        open_session: true,
        residue: &[
            "session-state/{session}",
            "session-state/.session-operation-locks/{session}.lock",
        ],
    },
    safe_modes: &["default", "ask", "plan", "read-only", "accept-edits"],
    // These slash commands switch Copilot into self-approving behind CodeConnect's permission cards.
    withheld_commands: &["allow-all", "permissions", "autopilot"],
    compact_command: Some("/compact"),
    hooks: AcpHooks {
        normalize_tool_update: Some(normalize_tool_update),
        ..AcpHooks::NONE
    },
    plan_exit: Some((
        "https://agentclientprotocol.com/protocol/session-modes#plan",
        "https://agentclientprotocol.com/protocol/session-modes#agent",
    )),
    ..AcpSpec::base(AcpProvider::Copilot)
};

/// Copilot CLI writes a header of `//` comment lines above its JSON configuration.
pub fn read_config(path: &std::path::Path) -> std::io::Result<Value> {
    use std::io::Read;
    let mut contents = String::new();
    crate::fsperm::open_private_read(path)?.read_to_string(&mut contents)?;
    let mut json = contents.trim_start();
    while json.starts_with("//") {
        json = json
            .split_once('\n')
            .map_or("", |(_, rest)| rest.trim_start());
    }
    serde_json::from_str(json).map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))
}

/// The CLI keys credentials by the host and login selected for its next session.
pub fn selected_login(config: &Value) -> Option<(&str, &str)> {
    let selected = &config["lastLoggedInUser"];
    if selected["host"] != "https://github.com" {
        return None;
    }
    let user = selected["login"]
        .as_str()
        .filter(|s| !s.is_empty() && !s.contains(':') && !s.chars().any(char::is_control))?;
    let key = format!("https://github.com:{user}");
    let tokens = &config["authTokens"];
    let entry = tokens
        .get(format!("{key}:github"))
        .or_else(|| tokens.get(key))?;
    Some((user, entry["token"].as_str().filter(|s| !s.is_empty())?))
}

/// `copilot_internal/user`: the plan (`copilot_plan`) and the month's premium requests (`quota_snapshots`), which
/// are not limited on some plans (`unlimited`) and otherwise reset on `quota_reset_date_utc`. OpenCode's Copilot
/// subscription reads the same reply.
pub fn plan_usage(reply: &Value) -> Option<PlanUsage> {
    let plan = reply["copilot_plan"].as_str().filter(|p| !p.is_empty())?;
    let premium = &reply["quota_snapshots"]["premium_interactions"];
    let mut usage = PlanUsage {
        plan: Some(plan.to_owned()),
        windows: Vec::new(),
        limits_available: None,
    };
    if premium["unlimited"] == true {
        usage.limits_available = Some(false);
    } else if let (Some(left), Some(resets_ms)) = (
        premium["percent_remaining"].as_f64(),
        reply["quota_reset_date_utc"]
            .as_str()
            .and_then(crate::time::unix_ms_from_rfc3339),
    ) {
        usage.windows.push(UsageWindow {
            used_percent: used_percent(100.0 - left),
            window_minutes: 30 * 24 * 60,
            resets_at: resets_ms / 1000,
        });
    }
    Some(usage)
}

const SHELL_ID_PREFIX: &str = "<shellId: ";
const SHELL_EXIT_INFIX: &str = " completed with exit code ";

/// Strip trailing `\n?<shellId: [^>\n]+ completed with exit code -?\d+>\s*$` in O(n) time,
/// matching the leftmost `<shellId: ` after the last `\n` or `>` before the closing `>`
/// (mathematically identical to JS regex `/\n?<shellId: [^>\n]+ completed with exit code -?\d+>\s*$/u`).
fn strip_shell_exit_trailer(content: &str) -> &str {
    let trimmed = content.trim_end();
    let Some(before_gt) = trimmed.strip_suffix('>') else {
        return content;
    };
    let seg_start = before_gt.rfind(['\n', '>']).map_or(0, |idx| idx + 1);
    let tail_seg = &before_gt[seg_start..];
    let Some(rel_start) = tail_seg.find(SHELL_ID_PREFIX) else {
        return content;
    };
    let tag_start = seg_start + rel_start;
    let inner = &before_gt[tag_start + SHELL_ID_PREFIX.len()..];
    let Some(infix_pos) = inner.rfind(SHELL_EXIT_INFIX) else {
        return content;
    };
    let shell_id = &inner[..infix_pos];
    let exit_str = &inner[infix_pos + SHELL_EXIT_INFIX.len()..];
    if shell_id.is_empty() || parse_strict_i64(exit_str).is_none() {
        return content;
    }
    let cut = if tag_start > 0 && content.as_bytes()[tag_start - 1] == b'\n' {
        tag_start - 1
    } else {
        tag_start
    };
    &content[..cut]
}

/// Copilot tool results arrive as `{ content, detailedContent, contents }` and repeat `content`
/// as a `content` text block. Validate `contents` (if present) strictly, take the first
/// `type == "shell_exit"` entry's `exitCode`, strip the `<shellId: ...>` trailer when present,
/// normalize `rawOutput` to `{ stdout, exitCode? }`, and remove the duplicate text block.
fn normalize_tool_update(update: &mut Value) {
    let parsed = update
        .get("rawOutput")
        .and_then(Value::as_object)
        .and_then(|raw_obj| {
            let original = raw_obj.get("content").and_then(Value::as_str)?;
            let exit_code = match raw_obj.get("contents") {
                None => None,
                Some(Value::Array(arr)) => {
                    // Validate each element matches `{ type: string, exitCode?: int }`.
                    for entry in arr {
                        let obj = entry.as_object()?;
                        obj.get("type").and_then(Value::as_str)?;
                        if let Some(ec) = obj.get("exitCode") {
                            ec.as_i64()?;
                        }
                    }
                    // Match Orca's `contents.find(e => e.type === 'shell_exit')?.exitCode`.
                    arr.iter()
                        .find(|entry| {
                            entry.get("type").and_then(Value::as_str) == Some("shell_exit")
                        })
                        .and_then(|entry| entry.get("exitCode").and_then(Value::as_i64))
                }
                Some(_) => return None,
            };
            let stdout = match exit_code {
                Some(_) => strip_shell_exit_trailer(original).to_string(),
                None => original.to_string(),
            };
            Some((original.to_string(), stdout, exit_code))
        });

    let Some((original_owned, stdout, exit_code)) = parsed else {
        return;
    };

    let mut normalized = Map::new();
    normalized.insert("stdout".into(), Value::String(stdout));
    if let Some(code) = exit_code {
        normalized.insert("exitCode".into(), Value::Number(code.into()));
    }
    update["rawOutput"] = Value::Object(normalized);
    retain_content_excluding_text(update, |text| text == original_owned);
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    /// `copilot_internal/user`: an unlimited plan has no limits to show; a capped one has the month's premium window.
    #[test]
    fn usage_is_the_plan_and_the_months_premium_window_unless_unlimited() {
        let unlimited = json!({"copilot_plan": "business", "quota_reset_date_utc": "2027-01-01T00:00:00.000Z",
            "quota_snapshots": {"premium_interactions": {"unlimited": true, "percent_remaining": 100.0}}});
        assert_eq!(
            plan_usage(&unlimited),
            Some(PlanUsage {
                plan: Some("business".into()),
                windows: Vec::new(),
                limits_available: Some(false),
            })
        );
        let capped = json!({"copilot_plan": "pro", "quota_reset_date_utc": "2027-01-01T00:00:00.000Z",
            "quota_snapshots": {"premium_interactions": {"unlimited": false, "percent_remaining": 72.4}}});
        let usage = plan_usage(&capped).unwrap();
        assert_eq!(
            usage.windows,
            [UsageWindow {
                used_percent: 28,
                window_minutes: 43_200,
                resets_at: 1_798_761_600
            }]
        );
        assert_eq!(usage.limits_available, None);
        assert_eq!(plan_usage(&json!({"quota_snapshots": {}})), None);
    }

    #[test]
    fn copilot_uses_only_the_selected_github_login() {
        let mut config = json!({"lastLoggedInUser":{"host":"https://github.com","login":"second_org"},
            "authTokens":{"https://github.com:first:github":{"token":"first-grant"},
            "https://github.com:second_org:github":{"token":"selected-grant"},"https://github.com:second_org":{"token":"alias"}}});
        assert_eq!(
            selected_login(&config),
            Some(("second_org", "selected-grant"))
        );
        config["lastLoggedInUser"]["login"] = json!("missing");
        assert!(selected_login(&config).is_none());
        config["lastLoggedInUser"] = json!({"host":"https://example.org","login":"second_org"});
        assert!(selected_login(&config).is_none());
    }

    #[test]
    fn strip_trailer_matches_valid_and_rejects_malformed_trailers() {
        assert_eq!(
            strip_shell_exit_trailer("ok\n<shellId: sh-1 completed with exit code 0>"),
            "ok"
        );
        assert_eq!(
            strip_shell_exit_trailer("<shellId: sh-2 completed with exit code -1>  \n"),
            ""
        );
        // Only one preceding newline is stripped (`\n?`).
        assert_eq!(
            strip_shell_exit_trailer("line1\n\n<shellId: sh-3 completed with exit code 2>"),
            "line1\n"
        );
        // Leftmost match on the final line when shellId itself contains `<shellId: `.
        assert_eq!(
            strip_shell_exit_trailer("ok\n<shellId: a <shellId: b completed with exit code 0>"),
            "ok"
        );
        // Rejects `>` or `\n` inside shellId, empty shellId, or non-integer exit code.
        let bad_gt = "ok\n<shellId: a>b completed with exit code 0>";
        assert_eq!(strip_shell_exit_trailer(bad_gt), bad_gt);
        let bad_nl = "ok\n<shellId: a\nb completed with exit code 0>";
        assert_eq!(strip_shell_exit_trailer(bad_nl), bad_nl);
        let bad_empty = "ok\n<shellId:  completed with exit code 0>";
        assert_eq!(strip_shell_exit_trailer(bad_empty), bad_empty);
        let bad_code = "ok\n<shellId: s1 completed with exit code +0>";
        assert_eq!(strip_shell_exit_trailer(bad_code), bad_code);
        // Leaves unrelated trailing whitespace intact.
        assert_eq!(strip_shell_exit_trailer("hello   "), "hello   ");
    }

    #[test]
    fn normalize_extracts_shell_exit_strips_trailer_and_deduplicates_content() {
        let raw_text = "hello world\n<shellId: s42 completed with exit code 0>\n";
        let mut update = json!({
            "sessionUpdate": "tool_call_update",
            "toolCallId": "tc1",
            "status": "completed",
            "rawOutput": {
                "content": raw_text,
                "contents": [
                    { "type": "terminal", "text": "hello world" },
                    { "type": "shell_exit", "exitCode": 0 }
                ]
            },
            "content": [
                { "type": "content", "content": { "type": "text", "text": raw_text } },
                { "type": "diff", "path": "a.rs", "newText": "fn main() {}" }
            ]
        });
        normalize_tool_update(&mut update);
        assert_eq!(
            update["rawOutput"],
            json!({ "stdout": "hello world", "exitCode": 0 })
        );
        assert_eq!(update["content"].as_array().unwrap().len(), 1);
        assert_eq!(update["content"][0]["type"], "diff");

        // First `shell_exit` without `exitCode` does not skip to a later `shell_exit`.
        let mut first_missing_code = json!({
            "rawOutput": {
                "content": raw_text,
                "contents": [
                    { "type": "shell_exit" },
                    { "type": "shell_exit", "exitCode": 9 }
                ]
            }
        });
        normalize_tool_update(&mut first_missing_code);
        assert_eq!(
            first_missing_code["rawOutput"],
            json!({ "stdout": raw_text })
        );

        // Non-array `contents` leaves update untouched (matches Zod validation).
        let mut bad_contents = json!({
            "rawOutput": { "content": "hi", "contents": "not-an-array" }
        });
        normalize_tool_update(&mut bad_contents);
        assert_eq!(bad_contents["rawOutput"]["content"], "hi");
    }

    #[test]
    fn normalize_without_shell_exit_preserves_content_verbatim() {
        let raw_text = "file contents\n<shellId: literal completed with exit code 0>";
        let mut update = json!({
            "rawOutput": { "content": raw_text },
            "content": [
                { "type": "content", "content": { "type": "text", "text": raw_text } }
            ]
        });
        normalize_tool_update(&mut update);
        assert_eq!(update["rawOutput"], json!({ "stdout": raw_text }));
        assert_eq!(update["content"].as_array().unwrap().len(), 0);
        assert_eq!(
            strip_shell_exit_trailer("<shellId: old> done<shellId: s1 completed with exit code 0>"),
            "<shellId: old> done"
        );
        assert_eq!(
            strip_shell_exit_trailer("out\n<shellId: a <shellId: b completed with exit code 0>"),
            "out"
        );
    }
}
