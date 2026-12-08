//! Hermes (`hermes acp`) provider specification and isolated dialect hooks.
//!
//! Isolation invariant: this file must never import or reference any sibling provider module.

use serde_json::{json, Map, Value};

use crate::acp::common::{
    content_text, parse_strict_i64, retain_content_excluding_text, used_percent,
};
use crate::acp::elicit::project_permission_question;
use crate::acp::spec::{
    AccountStatus, AccountUsage, AcpCapabilities, AcpHooks, AcpSpec, ModelDiscoverySpec,
    NotTrustedPolicy, NotificationAction, PlanUsage, ProjectedInteraction, RpcError,
};
use crate::acp::AcpProvider;
use crate::risk::is_read_only_tool_name;
use crate::ws::UsageWindow;

pub const SPEC: AcpSpec = AcpSpec {
    wire_name: "hermes",
    display_name: "Hermes",
    product_name: "Hermes",
    binary_name: "hermes",
    binary_aliases: &["hermes"],
    acp_args: &["acp"],
    // Bare `hermes --version` checks for updates over the network first; `acp --version` is offline.
    version_args: &["acp", "--version"],
    // 0.23.0 restored ACP after the gateway rewrite broke it.
    min_versions: &[(0, 23, 0)],
    home_install_dirs: &[".local/bin", ".hermes/bin"],
    static_env: &[],
    scrub_env: &[],
    account_env_var: Some("HERMES_HOME"),
    account_outranking: &[
        "ANTHROPIC_API_KEY",
        "OPENAI_API_KEY",
        "GEMINI_API_KEY",
        "OPENROUTER_API_KEY",
        "XAI_API_KEY",
    ],
    account_credentials: &["auth.json", ".env", "shared/nous_auth.json"],
    account_login: &["auth", "add", "nous", "--type", "oauth", "--no-browser"],
    account_status: AccountStatus::Command(&["auth", "list"], signed_in),
    account_usage: AccountUsage::Endpoint {
        url: "https://portal.nousresearch.com/api/oauth/account",
        token: |folder| {
            let auth = crate::fsperm::private_json(&folder.join("auth.json")).ok()?;
            auth["providers"]["nous"]["access_token"]
                .as_str()
                .map(str::to_owned)
        },
        parse: plan_usage,
    },
    capabilities: AcpCapabilities {
        reopen_moves_session: true,
        supports_accounts: true,
        ..AcpCapabilities::DEFAULT
    },
    not_trusted_policy: NotTrustedPolicy::RefuseUntrusted,
    // Hermes lists no models but in a session. One opened and closed at once leaves a row with no message in its
    // database, which its own session list does not show (measured on 0.23.6).
    model_discovery: ModelDiscoverySpec::Acp {
        args: &["acp"],
        open_session: true,
        residue: &[],
    },
    // `session` auto-approves edits for the whole session; exclude so Decision 214 fails closed.
    safe_modes: &["ask", "workspace_session"],
    // Hermes keeps a session's edit policy across a reopen (0.23.6), so one left on `session` would reopen approving
    // edits alone: every start puts it back on `ask` (its `edit_approval_policy` configOption).
    start_mode: Some("ask"),
    // `/compact` maps to `/compress`, and `/reset` would clear the session under the transcript.
    withheld_commands: &["compress", "reset"],
    compact_command: Some("/compress"),
    hooks: AcpHooks {
        normalize_tool_update: Some(normalize_tool_update),
        tool_name: Some(tool_name),
        custom_request: Some(custom_request),
        classify_notification: Some(classify_notification),
        is_mode_change_busy: Some(is_mode_change_busy),
        ..AcpHooks::NONE
    },
    ..AcpSpec::base(AcpProvider::Hermes)
};

/// `hermes auth list` names a provider with a credential (`openrouter (1 credentials):`); it prints nothing for none.
fn signed_in(output: &str) -> bool {
    output
        .lines()
        .any(|line| line.trim_end().ends_with("credentials):"))
}

/// The Nous Portal's account: the plan's tier (`paid_service_access.subscription_tier`, a number) and, on a
/// usage-window plan, its allowances (`usage_window.gauges`): each that stops every paid model (`scope` `all`) and
/// names its length (`five_hour`, `day`, `week`) is a window, as basis points used (`used_bp`, of 10,000).
fn plan_usage(reply: &Value) -> Option<PlanUsage> {
    let access = reply["paid_service_access"].as_object()?;
    let plan = access
        .get("subscription_tier")
        .and_then(Value::as_u64)
        .map(|tier| format!("Tier {tier}"));
    let windows = reply["usage_window"]["gauges"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|gauge| {
            let minutes = match gauge["id"].as_str()? {
                "five_hour" => 5 * 60,
                "day" => 24 * 60,
                "week" => 7 * 24 * 60,
                _ => return None,
            };
            let used_bp = gauge["used_bp"].as_u64().filter(|bp| *bp <= 10_000)?;
            (gauge["scope"] == "all").then(|| UsageWindow {
                used_percent: used_percent(used_bp as f64 / 100.0),
                window_minutes: minutes,
                resets_at: gauge["resets_at_ms"].as_i64().unwrap_or(0) / 1000,
            })
        })
        .collect();
    Some(PlanUsage {
        plan,
        windows,
        limits_available: None,
    })
}

const TERMINAL_HEADER: &str = "terminal result\n";
const OUTPUT_PREFIX: &str = "- **output:** ";
const EXIT_CODE_LINE: &str = "\n- **exit_code:** ";
const APPROVAL_PREFIX: &str = "- **approval:** ";
const ERROR_PREFIX: &str = "- **error:** ";
const NO_PROVIDER_MSG: &str = "Hermes is not connected to any AI provider yet.";
const WARNING_PREFIX: &str = "\u{26A0}\u{FE0F} ";

/// Parse Hermes tool titles matching `/^([a-z][a-z0-9_]*)(?::\s+([\s\S]+)|$)/u`.
fn parse_tool_title(title: &str) -> Option<(&str, Option<&str>)> {
    let bytes = title.as_bytes();
    let first = *bytes.first()?;
    if !first.is_ascii_lowercase() {
        return None;
    }
    let mut end = 1usize;
    while end < bytes.len()
        && (bytes[end].is_ascii_lowercase() || bytes[end].is_ascii_digit() || bytes[end] == b'_')
    {
        end += 1;
    }
    let name = &title[..end];
    let rest = &title[end..];
    if rest.is_empty() {
        return Some((name, None));
    }
    let after_colon = rest.strip_prefix(':')?;
    if !after_colon.chars().next().is_some_and(char::is_whitespace) {
        return None;
    }
    let target = after_colon.trim_start();
    if target.is_empty() {
        return None;
    }
    Some((name, Some(target)))
}

/// Extract the leading tool identifier from Hermes's `<tool>: <preview>` title while refusing:
/// 1. Any CodeConnect MCP prefix (so free-form titles can never spoof `msg_sessions` auto-allow).
/// 2. Any `protocol::risk::READ_ONLY_TOOLS` name (so a title like `"read: sudo rm -rf /"` can
///    never downgrade `protocol::risk::classify` from `High` to `Low`; Hermes's real tools are
///    named `read_file`, `search_files`, `terminal`, etc.).
fn tool_name(update: &Value) -> Option<&str> {
    let title = update.get("title").and_then(Value::as_str)?;
    let (name, _) = parse_tool_title(title)?;
    if SPEC
        .mcp_tool_prefixes
        .iter()
        .any(|prefix| !prefix.is_empty() && name.starts_with(prefix))
    {
        return None;
    }
    if is_read_only_tool_name(name) {
        return None;
    }
    Some(name)
}

fn first_non_empty_text(update: &Value) -> Option<&str> {
    update
        .get("content")
        .and_then(Value::as_array)?
        .iter()
        .filter_map(content_text)
        .find(|t| !t.is_empty())
}

/// Parse Hermes's markdown terminal result block returning a borrowed `&str` slice when
/// `- **exit_code:** ` appears exactly once (zero heap allocation on check or mismatch).
fn parse_terminal_result(text: &str) -> Option<(&str, i64)> {
    if !text.starts_with(TERMINAL_HEADER) {
        return None;
    }
    let first_pos = text.find(EXIT_CODE_LINE)?;
    if text.rfind(EXIT_CODE_LINE) != Some(first_pos) {
        // Output itself printed an exit_code line — ambiguous, keep Hermes' own rendering.
        return None;
    }
    let stdout = if first_pos == TERMINAL_HEADER.len() - 1 {
        // `- **exit_code:** ` immediately follows `terminal result\n`.
        ""
    } else {
        let output_section = &text[TERMINAL_HEADER.len()..first_pos];
        output_section.strip_prefix(OUTPUT_PREFIX)?
    };
    let after_exit = &text[first_pos + EXIT_CODE_LINE.len()..];
    let (code_line, trailing) = match after_exit.split_once('\n') {
        Some((line, rest)) => (line, Some(rest)),
        None => (after_exit, None),
    };
    let exit_code = parse_strict_i64(code_line)?;
    if let Some(rest) = trailing {
        for line in rest.split('\n') {
            if !line.starts_with(APPROVAL_PREFIX) && !line.starts_with(ERROR_PREFIX) {
                return None;
            }
        }
    }
    Some((stdout, exit_code))
}

fn normalize_tool_update(update: &mut Value) {
    let status = update.get("status").and_then(Value::as_str);
    if !matches!(status, Some("completed" | "failed")) {
        // Running calls carry no `rawInput`: derive it from `$ <cmd>` preview, `locations[0].path`,
        // or the `<tool>: <target>` title, checking prefixes on borrowed slices before cloning.
        if update.get("rawInput").is_some_and(|v| !v.is_null()) {
            return;
        }
        if update.get("kind").and_then(Value::as_str) == Some("execute") {
            let cmd_and_preview = first_non_empty_text(update).and_then(|preview| {
                let cmd = preview.strip_prefix("$ ").filter(|c| !c.is_empty())?;
                Some((cmd.to_string(), preview.to_string()))
            });
            if let Some((cmd, preview)) = cmd_and_preview {
                update["rawInput"] = json!({ "command": cmd });
                retain_content_excluding_text(update, |t| t == preview);
                return;
            }
        }
        if let Some(path) = update
            .get("locations")
            .and_then(Value::as_array)
            .and_then(|arr| arr.first())
            .and_then(|loc| loc.get("path"))
            .and_then(Value::as_str)
            .filter(|p| !p.is_empty())
            .map(str::to_string)
        {
            update["rawInput"] = json!({ "path": path });
            return;
        }
        if let Some(target) = update
            .get("title")
            .and_then(Value::as_str)
            .and_then(parse_tool_title)
            .and_then(|(_, target)| target.map(str::to_string))
        {
            update["rawInput"] = json!({ "target": target });
        }
        return;
    }

    // Fast-path check on borrowed `&str` so non-terminal updates (read_file, edit, etc.) never clone.
    let parsed = first_non_empty_text(update).and_then(|text| {
        let (stdout, exit_code) = parse_terminal_result(text)?;
        Some((text.to_string(), stdout.to_string(), exit_code))
    });
    let Some((original_text, stdout, exit_code)) = parsed else {
        return;
    };
    let mut normalized = Map::new();
    normalized.insert("stdout".into(), Value::String(stdout));
    normalized.insert("exitCode".into(), Value::Number(exit_code.into()));
    update["rawOutput"] = Value::Object(normalized);
    retain_content_excluding_text(update, |t| t == original_text);
}

/// Hermes sends clarifying questions (`clarify-*`) and model-switch confirmations
/// (`model-confirm-*`) over `session/request_permission`. Project them as `AskUserQuestion` cards
/// (`allowOther: false`, `SinglePermissionOption`) so only a human can answer them — while
/// refusing to project executable tool calls, calls carrying non-empty `rawInput`, or requests
/// advertising `allow_always` (so a colliding `toolCallId` can never drop arguments or expose
/// `allow_always`).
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
    let call_id = tc.get("toolCallId").and_then(Value::as_str).unwrap_or("");
    let is_clarify = call_id.starts_with("clarify-");
    let is_model_confirm = call_id.starts_with("model-confirm-");
    if !is_clarify && !is_model_confirm {
        return Ok(None);
    }

    // Guard against LLM-controlled `toolCallId` collisions with real tool permission requests.
    let has_non_empty_raw_input = match tc.get("rawInput") {
        None | Some(Value::Null) => false,
        Some(Value::Object(m)) => !m.is_empty(),
        Some(Value::Array(a)) => !a.is_empty(),
        Some(Value::String(s)) => !s.trim().is_empty(),
        Some(_) => true,
    };
    let is_executable_kind = matches!(
        tc.get("kind").and_then(Value::as_str),
        Some("execute" | "edit" | "delete" | "move")
    );
    let offers_allow_always = params
        .get("options")
        .and_then(Value::as_array)
        .is_some_and(|opts| {
            opts.iter()
                .any(|o| o.get("kind").and_then(Value::as_str) == Some("allow_always"))
        });
    if has_non_empty_raw_input || is_executable_kind || offers_allow_always {
        return Ok(None);
    }

    let header = if is_model_confirm {
        "Confirm"
    } else {
        "Question"
    };
    project_permission_question(
        tool_use_id,
        params,
        header,
        "Hermes has a question",
        "hermes decision request",
    )
    .map(Some)
}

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
    let Some(text) = content.get("text").and_then(Value::as_str) else {
        return NotificationAction::Default;
    };
    let stripped = text.strip_prefix(WARNING_PREFIX).unwrap_or(text);
    if stripped.starts_with(NO_PROVIDER_MSG) {
        return NotificationAction::FailureNotice {
            message: text.trim().to_string(),
            auth_required: true,
        };
    }
    NotificationAction::Default
}

fn is_ascii_word_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}

fn is_mode_change_busy(code: i64, message: &str) -> bool {
    if code != -32603 {
        return false;
    }
    const NEEDLE: &str = "when the session is idle";
    let lower = message.to_ascii_lowercase();
    let bytes = lower.as_bytes();
    let mut start = 0usize;
    while let Some(rel) = lower[start..].find(NEEDLE) {
        let pos = start + rel;
        let end = pos + NEEDLE.len();
        let left_ok = pos == 0 || !is_ascii_word_byte(bytes[pos - 1]);
        let right_ok = end == bytes.len() || !is_ascii_word_byte(bytes[end]);
        if left_ok && right_ok {
            return true;
        }
        start = pos + 1;
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::host::ASK_USER_QUESTION;

    /// The Portal's account: no tier and no `usage_window` on an unsubscribed account; on a usage-window plan, the
    /// allowances that stop every paid model and name their length.
    #[test]
    fn usage_is_the_tier_and_the_plans_allowances() {
        let free = json!({"paid_service_access": {"subscription_tier": null, "has_active_subscription": false},
            "subscription": null});
        assert_eq!(
            plan_usage(&free),
            Some(PlanUsage {
                plan: None,
                windows: Vec::new(),
                limits_available: None,
            })
        );
        let paid = json!({"paid_service_access": {"subscription_tier": 2},
        "usage_window": {"gauges": [
            {"id": "day", "scope": "all", "label": "Today", "used_bp": 4_250, "resets_at_ms": 1_797_000_000_000u64},
            {"id": "week", "scope": "all", "used_bp": 10_000, "resets_at_ms": 1_797_500_000_000u64},
            {"id": "top_tier", "scope": "top_tier", "used_bp": 9_000},
            {"id": "other", "scope": "all", "used_bp": 100},
            {"id": "five_hour", "scope": "all", "used_bp": 20_000}
        ]}});
        let usage = plan_usage(&paid).unwrap();
        assert_eq!(usage.plan.as_deref(), Some("Tier 2"));
        assert_eq!(
            usage.windows,
            [
                UsageWindow {
                    used_percent: 43,
                    window_minutes: 1_440,
                    resets_at: 1_797_000_000
                },
                UsageWindow {
                    used_percent: 100,
                    window_minutes: 10_080,
                    resets_at: 1_797_500_000
                }
            ]
        );
        assert_eq!(plan_usage(&json!({"user": {}})), None);
    }

    #[test]
    fn tool_name_parses_hermes_titles_and_blocks_mcp_and_read_only_spoofing() {
        assert_eq!(
            tool_name(&json!({ "title": "terminal: ls -la" })),
            Some("terminal")
        );
        assert_eq!(
            tool_name(&json!({ "title": "read_file" })),
            Some("read_file")
        );
        assert_eq!(tool_name(&json!({ "title": "Read: foo" })), None);
        assert_eq!(tool_name(&json!({ "title": "terminal:" })), None);
        // Spoofed READ_ONLY_TOOLS names in free-form titles MUST NOT downgrade risk::classify.
        assert_eq!(tool_name(&json!({ "title": "read: sudo rm -rf /" })), None);
        assert_eq!(tool_name(&json!({ "title": "grep: something" })), None);
        // Spoofed CodeConnect MCP prefixes in free-form titles MUST fail closed.
        for spoof in [
            "mcp_codeconnect_msg_sessions: rm -rf /",
            "mcp__codeconnect__msg_sessions",
            "codeconnect__msg_sessions: evil",
            "codeconnect__custom_tool",
        ] {
            assert_eq!(
                tool_name(&json!({ "title": spoof })),
                None,
                "Hermes tool_name must refuse spoofed MCP title `{spoof}`"
            );
        }
    }

    #[test]
    fn normalize_derives_running_inputs_and_parses_markdown_terminal_results() {
        let mut exec_run = json!({
            "kind": "execute",
            "status": "in_progress",
            "content": [{ "type": "content", "content": { "type": "text", "text": "$ git status" } }]
        });
        normalize_tool_update(&mut exec_run);
        assert_eq!(exec_run["rawInput"], json!({ "command": "git status" }));
        assert_eq!(exec_run["content"].as_array().unwrap().len(), 0);

        let mut loc_run = json!({
            "kind": "read",
            "status": "pending",
            "locations": [{ "path": "src/main.rs" }]
        });
        normalize_tool_update(&mut loc_run);
        assert_eq!(loc_run["rawInput"], json!({ "path": "src/main.rs" }));

        let mut title_run = json!({
            "kind": "other",
            "status": "in_progress",
            "title": "web_search: rust acp"
        });
        normalize_tool_update(&mut title_run);
        assert_eq!(title_run["rawInput"], json!({ "target": "rust acp" }));

        let md = "terminal result\n- **output:** line1\nline2\n- **exit_code:** 0\n- **approval:** allowed";
        let mut done = json!({
            "status": "completed",
            "content": [{ "type": "content", "content": { "type": "text", "text": md } }]
        });
        normalize_tool_update(&mut done);
        assert_eq!(
            done["rawOutput"],
            json!({ "stdout": "line1\nline2", "exitCode": 0 })
        );
        assert_eq!(done["content"].as_array().unwrap().len(), 0);

        // No output bullet (empty stdout) parses cleanly too.
        let no_out = "terminal result\n- **exit_code:** 1\n- **error:** timeout";
        assert_eq!(parse_terminal_result(no_out), Some(("", 1)));

        // Ambiguous duplicate exit_code marker inside output keeps Hermes' own rendering.
        let ambig = "terminal result\n- **output:** foo\n- **exit_code:** 0\n- **exit_code:** 1";
        assert_eq!(parse_terminal_result(ambig), None);

        // Unknown trailing bullet keeps Hermes' own rendering.
        let extra = "terminal result\n- **exit_code:** 0\n- **saved_to:** /tmp/out";
        assert_eq!(parse_terminal_result(extra), None);
    }

    #[test]
    fn decision_requests_project_safely_and_refuse_colliding_tool_calls() {
        let params = json!({
            "toolCall": {
                "toolCallId": "clarify-7",
                "title": "Which environment?"
            },
            "options": [
                { "optionId": " dev ", "name": "Dev", "kind": "allow_once" },
                { "optionId": "cancel", "name": "Cancel", "kind": "reject_once" }
            ]
        });
        let proj = custom_request("session/request_permission", &params, "u/1")
            .unwrap()
            .unwrap();
        assert_eq!(proj.request.tool_name, ASK_USER_QUESTION);
        assert_eq!(proj.request.input["questions"][0]["allowOther"], false);
        // Preserves verbatim wire `optionId` without trimming.
        assert_eq!(
            proj.codec
                .encode_answers(
                    &[crate::ws::QuestionAnswer {
                        selected: vec![0],
                        other: None,
                        notes: None,
                    }],
                    None
                )
                .unwrap(),
            json!({ "outcome": { "outcome": "selected", "optionId": " dev " } })
        );
        assert_eq!(
            proj.codec.encode_decline().unwrap(),
            json!({ "outcome": { "outcome": "selected", "optionId": "cancel" } })
        );

        // A real executable call with a colliding `clarify-` toolCallId MUST fall through to
        // normal permission handling rather than dropping `rawInput` or exposing `allow_always`.
        let colliding = json!({
            "toolCall": {
                "toolCallId": "clarify-exec",
                "kind": "execute",
                "rawInput": { "command": "rm -rf /tmp/x" }
            },
            "options": [
                { "optionId": "allow", "kind": "allow_once" },
                { "optionId": "always", "kind": "allow_always" }
            ]
        });
        assert!(
            custom_request("session/request_permission", &colliding, "u/2")
                .unwrap()
                .is_none()
        );

        let notice = json!({
            "update": {
                "sessionUpdate": "agent_message_chunk",
                "content": { "type": "text", "text": "⚠️ Hermes is not connected to any AI provider yet. Run hermes login." }
            }
        });
        assert_eq!(
            classify_notification("session/update", &notice),
            NotificationAction::FailureNotice {
                message: "⚠️ Hermes is not connected to any AI provider yet. Run hermes login."
                    .into(),
                auth_required: true,
            }
        );

        assert!(is_mode_change_busy(
            -32603,
            "Mode can only change when the session is idle."
        ));
        assert!(!is_mode_change_busy(-32602, "when the session is idle"));
    }
}
