//! OpenCode (`opencode acp`) provider specification and isolated dialect hooks.
//!
//! Isolation invariant: this file must never import or reference any sibling provider module.

use serde_json::{json, Value};

use crate::acp::spec::{
    AccountStatus, AcpCapabilities, AcpHooks, AcpSpec, ConfigIdSpec, ModelDiscoverySpec,
    NotTrustedPolicy,
};
use crate::acp::AcpProvider;

pub const SPEC: AcpSpec = AcpSpec {
    wire_name: "opencode",
    display_name: "OpenCode",
    product_name: "OpenCode",
    binary_name: "opencode",
    // `opencode2` is the installer's 2.x alias sharing accounts and session history.
    binary_aliases: &["opencode", "opencode2"],
    acp_args: &["acp"],
    version_args: &["--version"],
    // Verified release-line floors: 1.18.31 recordings and 2.0.14 private-child startup.
    min_versions: &[(1, 18, 31), (2, 0, 14)],
    home_install_dirs: &[".opencode/bin", ".local/bin"],
    // 1.x cannot answer ACP questions; 2.x ignores the guard and negotiates form elicitation. OpenCode's own `build`
    // mode runs shell commands and edits without asking (1.19.6, a real run); CodeConnect asks first, as for Claude.
    static_env: &[
        ("OPENCODE_CLIENT", "acp"),
        ("OPENCODE_ENABLE_QUESTION_TOOL", "false"),
        (
            "OPENCODE_CONFIG_CONTENT",
            r#"{"permission":{"edit":"ask","bash":"ask"}}"#,
        ),
    ],
    // Scrub terminal-overlay/account env keys while preserving explicit user `OPENCODE_CONFIG_DIR`.
    scrub_env: &[
        "XDG_DATA_HOME",
        "XDG_STATE_HOME",
        "OPENCODE_DB",
        "OPENCODE_AUTH_CONTENT",
    ],
    // An account's own XDG_DATA_HOME (OpenCode's only home variable): its sign-in, `opencode/auth.json`, is its own;
    // its sessions (`opencode/opencode.db`) and every other app's data are the person's, linked (measured on opencode
    // 1.19.6, 12-04). Its login asks which AI company, so it runs in the person's Terminal.
    account_env_var: Some("XDG_DATA_HOME"),
    account_outranking: &[
        "ANTHROPIC_API_KEY",
        "OPENAI_API_KEY",
        "GEMINI_API_KEY",
        "OPENROUTER_API_KEY",
        "XAI_API_KEY",
    ],
    account_home_default: ".local/share",
    account_credentials: &["opencode/auth.json"],
    account_login: &["auth", "login"],
    account_login_in_terminal: true,
    account_status: AccountStatus::Command(&["auth", "list"], signed_in),
    capabilities: AcpCapabilities {
        advertise_elicitation_form: true,
        supports_accounts: true,
        ..AcpCapabilities::DEFAULT
    },
    not_trusted_policy: NotTrustedPolicy::RefuseUntrusted,
    model_discovery: ModelDiscoverySpec::LiveSessionOnly,
    config_ids: ConfigIdSpec {
        default_model_id: "model",
        default_effort_id: "effort",
        use_set_mode_rpc: false,
    },
    safe_modes: &["build", "plan"],
    withheld_commands: &[],
    compact_command: Some("/compact"),
    hooks: AcpHooks {
        normalize_tool_update: Some(normalize_tool_update),
        ..AcpHooks::NONE
    },
    ..AcpSpec::base(AcpProvider::OpenCode)
};

/// `opencode auth list` counts at least one credential (`└  1 credentials`; `0 credentials` for none).
fn signed_in(output: &str) -> bool {
    output.lines().any(|line| {
        let words: Vec<&str> = line.split_whitespace().collect();
        words.windows(2).any(|pair| {
            pair[1] == "credentials" && pair[0].parse::<u32>().is_ok_and(|count| count > 0)
        })
    })
}

/// Normalize OpenCode's `{ output?, metadata?: { output?, exit? } }` `rawOutput` object in-place,
/// hoisting `stdout` and `exitCode` only when those canonical fields are absent.
fn normalize_tool_update(update: &mut Value) {
    let Some(raw_obj) = update.get_mut("rawOutput").and_then(Value::as_object_mut) else {
        return;
    };

    let has_shared_output = ["stdout", "stderr", "output_for_prompt"]
        .iter()
        .any(|k| raw_obj.get(*k).is_some_and(|v| !v.is_null()));
    let has_shared_exit = raw_obj.get("exitCode").is_some_and(|v| !v.is_null())
        || raw_obj.get("exit_code").is_some_and(|v| !v.is_null());

    let output = if has_shared_output {
        None
    } else {
        raw_obj
            .get("output")
            .and_then(Value::as_str)
            .or_else(|| {
                raw_obj
                    .get("metadata")
                    .and_then(|m| m.get("output"))
                    .and_then(Value::as_str)
            })
            .map(str::to_string)
    };
    let exit_code = if has_shared_exit {
        None
    } else {
        raw_obj
            .get("metadata")
            .and_then(|m| m.get("exit"))
            .and_then(Value::as_i64)
    };

    if let Some(stdout) = output {
        raw_obj.insert("stdout".into(), Value::String(stdout));
    }
    if let Some(code) = exit_code {
        raw_obj.insert("exitCode".into(), json!(code));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalize_hoists_output_and_metadata_exit_without_overwriting_existing_fields() {
        let mut from_meta = json!({
            "rawOutput": {
                "metadata": { "output": "ok\n", "exit": 0 }
            }
        });
        normalize_tool_update(&mut from_meta);
        assert_eq!(from_meta["rawOutput"]["stdout"], "ok\n");
        assert_eq!(from_meta["rawOutput"]["exitCode"], 0);

        let mut top_output = json!({
            "rawOutput": {
                "output": "top",
                "metadata": { "output": "nested", "exit": 2 }
            }
        });
        normalize_tool_update(&mut top_output);
        assert_eq!(top_output["rawOutput"]["stdout"], "top");
        assert_eq!(top_output["rawOutput"]["exitCode"], 2);

        // Existing shared fields are never overwritten.
        let mut preserved = json!({
            "rawOutput": {
                "stdout": "keep",
                "exit_code": 7,
                "output": "ignored",
                "metadata": { "output": "ignored", "exit": 0 }
            }
        });
        normalize_tool_update(&mut preserved);
        assert_eq!(preserved["rawOutput"]["stdout"], "keep");
        assert!(preserved["rawOutput"].get("exitCode").is_none());
    }
}
