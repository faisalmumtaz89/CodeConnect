//! Oh My Pi (`omp acp`) provider specification and isolated dialect hooks.
//!
//! Isolation invariant: this file must never import or reference any sibling provider module.

use std::collections::HashSet;

use serde_json::Value;

use crate::acp::common::{content_text, used_percent};
use crate::acp::spec::{
    AccountStatus, AccountUsage, AcpCapabilities, AcpHooks, AcpSpec, ConfigIdSpec,
    ModelDiscoverySpec, NotTrustedPolicy, PlanUsage,
};
use crate::acp::AcpProvider;
use crate::host::StartOptions;
use crate::ws::{AgentModel, UsageWindow};

pub const SPEC: AcpSpec = AcpSpec {
    wire_name: "omp",
    display_name: "OMP",
    product_name: "Oh My Pi",
    binary_name: "omp",
    binary_aliases: &["omp"],
    // OMP's default approval mode lets file writes through unasked (19.4.1); `always-ask` asks before each write (as an
    // elicitation form) and each shell command (as a permission request).
    acp_args: &["acp", "--approval-mode", "always-ask"],
    version_args: &["--version"],
    // The release verified to ask before writes under `--approval-mode always-ask`; an older one that ignores the flag
    // would write unasked, so it is refused.
    min_versions: &[(19, 4, 1)],
    home_install_dirs: &[".local/bin"],
    // Answering forms marks the session as having a UI, so `pty: true` bash would try to open a
    // TUI overlay ACP cannot render and fail; headless OMP sets `PI_NO_PTY=1` too.
    static_env: &[("PI_NO_PTY", "1")],
    scrub_env: &[],
    account_env_var: Some("PI_CODING_AGENT_DIR"),
    account_outranking: &[
        "OMP_AUTH_BROKER_URL",
        "OMP_AUTH_BROKER_TOKEN",
        "ANTHROPIC_API_KEY",
        "OPENAI_API_KEY",
        "GEMINI_API_KEY",
        "OPENROUTER_API_KEY",
        "XAI_API_KEY",
    ],
    account_credentials: &["agent.db", "agent.db-shm", "agent.db-wal"],
    account_login: &["login"],
    account_status: AccountStatus::Command(ACCOUNTS, signed_in),
    account_usage: AccountUsage::Command {
        args: &["usage", "--json"],
        parse: plan_usage,
    },
    capabilities: AcpCapabilities {
        advertise_elicitation_form: true,
        retry_busy_prompts: true,
        launches_with_model: true,
        supports_accounts: true,
        ..AcpCapabilities::DEFAULT
    },
    not_trusted_policy: NotTrustedPolicy::RefuseUntrusted,
    // Opening a session to ask would leave an empty one in OMP's own history, which has no way to remove it.
    model_discovery: ModelDiscoverySpec::Cli {
        args: models_args,
        parse: parse_models,
    },
    config_ids: ConfigIdSpec {
        default_model_id: "model",
        default_effort_id: "thinking",
        use_set_mode_rpc: false,
    },
    withheld_commands: &[],
    compact_command: Some("/compact"),
    hooks: AcpHooks {
        build_extra_args: Some(build_extra_args),
        normalize_tool_update: Some(normalize_tool_update),
        approval_reply: Some(approval_reply),
        ..AcpHooks::NONE
    },
    plan_exit: Some(("plan", "default")),
    ..AcpSpec::base(AcpProvider::Omp)
};

/// OMP asks to write, as it asks to run a command (a permission request), with an `elicitation/create` form of one field
/// whose choices are `Approve`, `Approve write for this session` and `Deny` (19.4.1, recorded). That form, and no other,
/// is answered `Approve`.
fn approval_reply(method: &str, params: &Value) -> Option<Value> {
    if method != "elicitation/create" {
        return None;
    }
    let properties = params.pointer("/requestedSchema/properties")?.as_object()?;
    let [(field, schema)] = properties.iter().collect::<Vec<_>>()[..] else {
        return None;
    };
    let choices: Vec<&str> = schema["enum"]
        .as_array()?
        .iter()
        .filter_map(Value::as_str)
        .collect();
    (choices == ["Approve", "Approve write for this session", "Deny"])
        .then(|| serde_json::json!({"action": "accept", "content": {field.as_str(): "Approve"}}))
}

/// `omp usage accounts --json` names at least one signed-in account (`{"accounts":[…]}`).
pub const ACCOUNTS: &[&str] = &["usage", "accounts", "--json"];

/// The native credit listing includes the immutable account ID from the stored OAuth grant.
pub fn account_identity(output: &str, backend: &str) -> Option<(String, String)> {
    let reply: Value = serde_json::from_str(output).ok()?;
    let [account] = reply["accounts"].as_array()?.as_slice() else {
        return None;
    };
    let id = account["accountId"].as_str()?.trim();
    let email = account["email"].as_str()?.trim();
    (account["provider"] == backend && !id.is_empty() && !email.is_empty())
        .then(|| (format!("{backend}:{id}"), email.to_owned()))
}

/// `omp usage --json`: the signed-in account's report names its plan (`subscriptionPlan`, or `planType`) and its
/// limits; only a plan-wide one (`scope.shared`) is a window, one a window length once, the fullest.
fn plan_usage(reply: &Value) -> Option<PlanUsage> {
    let report = reply["reports"].as_array()?.first()?;
    let plan = ["subscriptionPlan", "planType"]
        .into_iter()
        .find_map(|key| report["metadata"][key].as_str())
        .map(str::to_owned);
    let mut windows: Vec<UsageWindow> = Vec::new();
    for limit in report["limits"].as_array()? {
        if limit["scope"]["shared"] != true || limit["amount"]["unit"] != "percent" {
            continue;
        }
        let window = UsageWindow {
            used_percent: used_percent(limit["amount"]["used"].as_f64()?),
            window_minutes: limit["window"]["durationMs"].as_u64()? / 60_000,
            resets_at: limit["window"]["resetsAt"].as_i64()? / 1000,
        };
        match windows
            .iter_mut()
            .find(|held| held.window_minutes == window.window_minutes)
        {
            Some(held) if held.used_percent < window.used_percent => *held = window,
            Some(_) => {}
            None => windows.push(window),
        }
    }
    Some(PlanUsage {
        plan,
        windows,
        limits_available: None,
    })
}

/// Every OMP release lists its models by one command.
fn models_args(_major: u32) -> Vec<&'static str> {
    vec!["models", "--json"]
}

/// `omp models --json` prints `{"models":[{"selector":…,"name":…},…]}`.
fn parse_models(output: &str) -> Vec<AgentModel> {
    let Ok(reply) = serde_json::from_str::<Value>(output) else {
        return Vec::new();
    };
    reply["models"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|model| {
            Some(AgentModel {
                value: model["selector"].as_str()?.to_string(),
                label: model["name"].as_str()?.to_string(),
                detail: None,
                efforts: Vec::new(),
                default_effort: None,
            })
        })
        .collect()
}

pub fn signed_in(output: &str) -> bool {
    serde_json::from_str::<serde_json::Value>(output.trim())
        .ok()
        .and_then(|reply| {
            reply["accounts"]
                .as_array()
                .map(|accounts| !accounts.is_empty())
        })
        .unwrap_or(false)
}

/// Only pass `--model` on fresh starts (`resume.is_none()`) and strictly reject leading `-`,
/// NUL, whitespace, or control characters to prevent CLI flag injection. Unsafe model values
/// fail closed here and fall back to JSON-RPC `session/set_config_option`.
fn build_extra_args(options: &StartOptions, args: &mut Vec<String>) {
    if options.resume.is_some() {
        return;
    }
    let Some(model) = options.model.as_deref().map(str::trim) else {
        return;
    };
    if model.is_empty()
        || model.starts_with('-')
        || model.contains('\0')
        || model.chars().any(|c| c.is_control() || c.is_whitespace())
    {
        return;
    }
    args.push("--model".to_string());
    args.push(model.to_string());
}

/// Return byte length after stripping trailing `\n\nWall time: \d+(?:\.\d+)? seconds` in O(n) time.
fn wall_time_stripped_len(text: &str) -> usize {
    const PREFIX: &str = "\n\nWall time: ";
    const SUFFIX: &str = " seconds";
    let Some(without_suffix) = text.strip_suffix(SUFFIX) else {
        return text.len();
    };
    let Some(pos) = without_suffix.rfind(PREFIX) else {
        return text.len();
    };
    let num = &without_suffix[pos + PREFIX.len()..];
    let valid_num = match num.split_once('.') {
        Some((int_part, frac_part)) => {
            !int_part.is_empty()
                && !frac_part.is_empty()
                && int_part.bytes().all(|b| b.is_ascii_digit())
                && frac_part.bytes().all(|b| b.is_ascii_digit())
        }
        None => !num.is_empty() && num.bytes().all(|b| b.is_ascii_digit()),
    };
    if valid_num {
        pos
    } else {
        text.len()
    }
}

/// Strip exit and timing notices in-place without allocating a second copy of `output`.
fn strip_command_notices_in_place(output: &mut String, exit_code: Option<i64>, timed: bool) {
    if let Some(code) = exit_code {
        let notice = format!("\n\nCommand exited with code {code}");
        if output.ends_with(&notice) {
            let new_len = output.len() - notice.len();
            output.truncate(new_len);
        }
    }
    if timed {
        let new_len = wall_time_stripped_len(output);
        output.truncate(new_len);
    }
}

struct ParsedOmpDetails {
    exit_code: Option<i64>,
    timed: bool,
    can_infer_zero: bool,
}

/// Strictly validate `rawOutput.details` (matching Zod's `toolResultSchema`):
/// - When absent, returns `Some(no details)`.
/// - When present, MUST be an object; if `"exitCode"` key is present it MUST be an integer `i64`
///   (rejecting `null`/float/string so we never fabricate `exitCode: 0`); if `"wallTimeMs"` key
///   is present it MUST be a finite non-negative number.
/// - Only foreground completed commands with `wallTimeMs`, `timedOut != true`, absent/null
///   `signal`, and strictly absent `async` / `service` keys may infer `exitCode: 0`.
fn parse_omp_details(
    raw_obj: &serde_json::Map<String, Value>,
    status_completed: bool,
    raw_input_async: bool,
) -> Option<ParsedOmpDetails> {
    let Some(details_val) = raw_obj.get("details") else {
        return Some(ParsedOmpDetails {
            exit_code: None,
            timed: false,
            can_infer_zero: false,
        });
    };
    let details = details_val.as_object()?;
    let exit_code = match details.get("exitCode") {
        None => None,
        Some(v) => Some(v.as_i64()?),
    };
    let timed = match details.get("wallTimeMs") {
        None => false,
        Some(v) => {
            let n = v.as_f64()?;
            if !n.is_finite() || n < 0.0 {
                return None;
            }
            true
        }
    };
    let timed_out = details.get("timedOut").and_then(Value::as_bool) == Some(true);
    let has_signal = details.get("signal").is_some_and(|v| !v.is_null());
    // Match Orca strictly: `async` and `service` must be absent (even `null` forbids inferring 0).
    let has_async = details.contains_key("async");
    let has_service = details.contains_key("service");
    let can_infer_zero = status_completed
        && timed
        && !timed_out
        && !has_signal
        && !has_async
        && !has_service
        && !raw_input_async;
    Some(ParsedOmpDetails {
        exit_code,
        timed,
        can_infer_zero,
    })
}

/// OMP repeats the executed command as a `"$ <cmd>"` first text block in `update.content`, and
/// delivers the real output in `rawOutput.{ content: [{ type: "text", text }], details }`.
fn normalize_tool_update(update: &mut Value) {
    let status_completed = update.get("status").and_then(Value::as_str) == Some("completed");
    let raw_input_async = update
        .get("rawInput")
        .and_then(|r| r.get("async"))
        .and_then(Value::as_bool)
        == Some(true);

    let (texts, parsed_details) = {
        let Some(echo) = update
            .get("content")
            .and_then(Value::as_array)
            .and_then(|arr| arr.first())
            .and_then(content_text)
            .filter(|t| t.starts_with("$ "))
        else {
            return;
        };

        let raw_parsed = update
            .get("rawOutput")
            .and_then(Value::as_object)
            .and_then(|o| {
                let arr = o.get("content")?.as_array()?;
                let details = parse_omp_details(o, status_completed, raw_input_async)?;
                Some((o, arr, details))
            });

        if let Some((raw_obj, _, _)) = &raw_parsed {
            let has_canonical = [
                "exitCode",
                "exit_code",
                "stdout",
                "stderr",
                "output_for_prompt",
            ]
            .iter()
            .any(|k| raw_obj.get(*k).is_some_and(|v| !v.is_null()))
                || raw_obj.get("signal").is_some_and(|v| !v.is_null())
                || raw_obj.get("timed_out") == Some(&Value::Bool(true));
            if has_canonical {
                return;
            }
        }

        let texts: Vec<String> = raw_parsed
            .as_ref()
            .map(|(_, arr, _)| {
                arr.iter()
                    .filter_map(|block| {
                        if block.get("type").and_then(Value::as_str) == Some("text") {
                            block
                                .get("text")
                                .and_then(Value::as_str)
                                .map(str::to_string)
                        } else {
                            None
                        }
                    })
                    .collect()
            })
            .unwrap_or_default();

        if texts.iter().any(|t| t == echo) {
            return;
        }
        (texts, raw_parsed.map(|(_, _, d)| d))
    };

    // Drop the leading `$ ` echo and any duplicate text blocks in O(M + K) using a HashSet.
    if let Some(arr) = update.get_mut("content").and_then(Value::as_array_mut) {
        if !arr.is_empty() {
            arr.remove(0);
            if !texts.is_empty() {
                let text_set: HashSet<&str> = texts.iter().map(String::as_str).collect();
                arr.retain(|block| match content_text(block) {
                    Some(t) => !text_set.contains(t),
                    None => true,
                });
            }
        }
    }

    let Some(details) = parsed_details else {
        return;
    };

    let mut stdout = match texts.len() {
        0 => String::new(),
        1 => texts.into_iter().next().unwrap_or_default(),
        _ => texts.join("\n"),
    };
    strip_command_notices_in_place(&mut stdout, details.exit_code, details.timed);
    let exit_code = details
        .exit_code
        .or_else(|| details.can_infer_zero.then_some(0));

    if let Some(raw_obj) = update.get_mut("rawOutput").and_then(Value::as_object_mut) {
        raw_obj.insert("stdout".into(), Value::String(stdout));
        if let Some(code) = exit_code {
            raw_obj.insert("exitCode".into(), Value::Number(code.into()));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// `omp usage --json` as 19.4.6 prints it: a plan-wide window (`shared`) and a model-tier one that is not.
    #[test]
    fn usage_is_the_plan_and_its_plan_wide_windows() {
        let reply = json!({"reports": [{
            "provider": "anthropic",
            "limits": [
                {"scope": {"shared": true}, "window": {"durationMs": 604_800_000u64, "resetsAt": 1_797_134_400_141u64},
                 "amount": {"used": 13, "unit": "percent"}},
                {"scope": {"tier": "fable"}, "window": {"durationMs": 604_800_000u64, "resetsAt": 1_797_134_400_000u64},
                 "amount": {"used": 90, "unit": "percent"}}
            ],
            "metadata": {"subscriptionPlan": "Max 20x"}
        }]});
        assert_eq!(
            plan_usage(&reply),
            Some(PlanUsage {
                plan: Some("Max 20x".into()),
                windows: vec![UsageWindow {
                    used_percent: 13,
                    window_minutes: 10_080,
                    resets_at: 1_797_134_400
                }],
                limits_available: None,
            })
        );
        let free = json!({"reports": [{
            "limits": [{"scope": {"shared": true}, "window": {"durationMs": 2_592_000_000u64, "resetsAt": 1_799_209_525_000u64},
                        "amount": {"used": 0, "unit": "percent"}}],
            "metadata": {"planType": "free"}
        }]});
        let usage = plan_usage(&free).unwrap();
        assert_eq!(usage.plan.as_deref(), Some("free"));
        assert_eq!(usage.windows[0].window_minutes, 43_200);
        assert_eq!(plan_usage(&json!({"reports": []})), None);
        assert_eq!(plan_usage(&json!({})), None);
    }

    #[test]
    fn an_oauth_account_reports_its_own_email() {
        let record =
            json!({"provider":"anthropic", "email":"omp@example.test", "accountId":"subject"});
        let parse = |records: Vec<Value>| {
            account_identity(&json!({"accounts":records}).to_string(), "anthropic")
        };
        assert_eq!(
            parse(vec![record.clone()]),
            Some(("anthropic:subject".into(), "omp@example.test".into()))
        );
        assert!(parse(vec![record.clone(), record]).is_none());
        assert!(parse(vec![
            json!({"provider":"anthropic","email":"omp@example.test"})
        ])
        .is_none());
        assert!(parse(vec![
            json!({"provider":"openai-codex","email":"omp@example.test","accountId":"subject"})
        ])
        .is_none());
    }

    use crate::agent::AgentKind;
    use crate::host::{McpCommand, Trust};
    use serde_json::json;

    fn opts(model: Option<&str>, resume: Option<&str>) -> StartOptions {
        StartOptions {
            agent: AgentKind::Acp(AcpProvider::Omp),
            cwd: "/tmp".into(),
            claude_path: "omp".into(),
            trust: Trust::Trusted,
            resume: resume.map(str::to_string),
            resume_session_at: None,
            fork_session: false,
            enable_file_checkpointing: false,
            model: model.map(str::to_string),
            model_providers: Vec::new(),
            served_models: Vec::new(),
            effort: None,
            worktree: None,
            permission_mode: None,
            additional_directories: Vec::new(),
            mail: McpCommand {
                command: "cc".into(),
                args: Vec::new(),
            },
        }
    }

    #[test]
    fn build_extra_args_blocks_flag_injection_control_chars_and_resume_override() {
        let mut ok_args = vec!["acp".into()];
        build_extra_args(&opts(Some("anthropic/claude-4"), None), &mut ok_args);
        assert_eq!(ok_args, vec!["acp", "--model", "anthropic/claude-4"]);

        for bad in [
            "--yolo",
            "-e",
            "model\0--flag",
            "model with space",
            "model\nline",
            "   ",
        ] {
            let mut args = vec!["acp".into()];
            build_extra_args(&opts(Some(bad), None), &mut args);
            assert_eq!(
                args,
                vec!["acp"],
                "unsafe model `{bad:?}` must not be passed"
            );
        }

        // Resumed sessions must not inject `--model` on CLI argv.
        let mut resumed_args = vec!["acp".into()];
        build_extra_args(
            &opts(Some("anthropic/claude-4"), Some("s-1")),
            &mut resumed_args,
        );
        assert_eq!(resumed_args, vec!["acp"]);
    }

    #[test]
    fn normalize_strips_command_echo_and_infers_foreground_exit_code() {
        let mut update = json!({
            "status": "completed",
            "content": [
                { "type": "content", "content": { "type": "text", "text": "$ cargo check" } },
                { "type": "content", "content": { "type": "text", "text": "Finished dev\n\nWall time: 1.25 seconds" } }
            ],
            "rawOutput": {
                "content": [{ "type": "text", "text": "Finished dev\n\nWall time: 1.25 seconds" }],
                "details": { "wallTimeMs": 1250 }
            }
        });
        normalize_tool_update(&mut update);
        assert_eq!(update["rawOutput"]["stdout"], "Finished dev");
        assert_eq!(update["rawOutput"]["exitCode"], 0);
        assert_eq!(update["content"].as_array().unwrap().len(), 0);
    }

    #[test]
    fn normalize_rejects_null_exit_code_null_async_and_invalid_details_without_fabricating_zero() {
        let mut failed = json!({
            "status": "failed",
            "content": [
                { "type": "content", "content": { "type": "text", "text": "$ false" } }
            ],
            "rawOutput": {
                "content": [{ "type": "text", "text": "boom\n\nWall time: 0.4 seconds\n\nCommand exited with code 1" }],
                "details": { "exitCode": 1, "wallTimeMs": 400 }
            }
        });
        normalize_tool_update(&mut failed);
        assert_eq!(failed["rawOutput"]["stdout"], "boom");
        assert_eq!(failed["rawOutput"]["exitCode"], 1);

        // `details.exitCode: null` fails schema validation and MUST NOT fabricate `exitCode: 0`.
        let mut null_exit = json!({
            "status": "completed",
            "content": [
                { "type": "content", "content": { "type": "text", "text": "$ cmd" } }
            ],
            "rawOutput": {
                "content": [{ "type": "text", "text": "out" }],
                "details": { "exitCode": null, "wallTimeMs": 100 }
            }
        });
        normalize_tool_update(&mut null_exit);
        assert!(null_exit["rawOutput"].get("stdout").is_none());
        assert!(null_exit["rawOutput"].get("exitCode").is_none());

        // `details.async: null` or `details.service: null` MUST NOT fabricate `exitCode: 0`.
        let mut null_async = json!({
            "status": "completed",
            "content": [
                { "type": "content", "content": { "type": "text", "text": "$ sleep 10" } }
            ],
            "rawOutput": {
                "content": [{ "type": "text", "text": "started" }],
                "details": { "wallTimeMs": 5, "async": null }
            }
        });
        normalize_tool_update(&mut null_async);
        assert_eq!(null_async["rawOutput"]["stdout"], "started");
        assert!(null_async["rawOutput"].get("exitCode").is_none());

        // Async rawInput must NOT have exitCode 0 inferred.
        let mut bg = json!({
            "status": "completed",
            "rawInput": { "async": true },
            "content": [
                { "type": "content", "content": { "type": "text", "text": "$ sleep 10" } }
            ],
            "rawOutput": {
                "content": [{ "type": "text", "text": "started" }],
                "details": { "wallTimeMs": 5 }
            }
        });
        normalize_tool_update(&mut bg);
        assert_eq!(bg["rawOutput"]["stdout"], "started");
        assert!(bg["rawOutput"].get("exitCode").is_none());

        // Running update with `$ ` echo but no rawOutput still drops echo from content.
        let mut running = json!({
            "status": "in_progress",
            "content": [
                { "type": "content", "content": { "type": "text", "text": "$ ls" } }
            ]
        });
        normalize_tool_update(&mut running);
        assert_eq!(running["content"].as_array().unwrap().len(), 0);
    }
}
