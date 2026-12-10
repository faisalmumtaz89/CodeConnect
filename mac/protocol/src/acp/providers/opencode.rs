//! OpenCode (`opencode acp`) provider specification and isolated dialect hooks.
//!
//! Isolation invariant: this file must never import or reference any sibling provider module.

use serde_json::{json, Value};

use crate::acp::spec::{
    AccountUsage, AcpCapabilities, AcpHooks, AcpSpec, ConfigIdSpec, ModelDiscoverySpec, NoAsking,
    NotTrustedPolicy,
};
use crate::acp::AcpProvider;
use crate::ws::AgentModel;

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
    // OpenCode's free models, which no account's subscription offers, are neither listed nor offered (2.4.6; 1.x
    // ignores it).
    static_env: &[
        ("OPENCODE_CLIENT", "acp"),
        ("OPENCODE_ENABLE_QUESTION_TOOL", "false"),
        ("OPENCODE_DISABLE_FREE_MODELS", "1"),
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
    account_env_var: Some("XDG_DATA_HOME"),
    account_outranking: &[
        "OPENCODE_DB",
        "OPENCODE_AUTH_CONTENT",
        "ANTHROPIC_API_KEY",
        "OPENAI_API_KEY",
        "GEMINI_API_KEY",
        "OPENROUTER_API_KEY",
        "XAI_API_KEY",
        // GitHub Copilot's and OpenCode's own subscription tokens (2.4.6's integration env methods), and the GitHub
        // token 1.19.6 and 2.0.14 offer Copilot's models on.
        "COPILOT_GITHUB_TOKEN",
        "OPENCODE_API_KEY",
        "GITHUB_TOKEN",
    ],
    account_credentials: &["opencode/auth.json"],
    account_usage: AccountUsage::Subscription,
    capabilities: AcpCapabilities {
        advertise_elicitation_form: true,
        supports_accounts: true,
        ..AcpCapabilities::DEFAULT
    },
    not_trusted_policy: NotTrustedPolicy::RefuseUntrusted,
    // Opening a session to ask would leave an empty one in OpenCode's own history, which has no way to remove it.
    model_discovery: ModelDiscoverySpec::Cli {
        args: models_args,
        parse: parse_models,
    },
    config_ids: ConfigIdSpec {
        default_model_id: "model",
        default_effort_id: "effort",
        use_set_mode_rpc: false,
    },
    safe_modes: &["build", "plan"],
    // Its own `build` agent with every permission allowed, as OpenCode's rules say it.
    no_asking: Some(NoAsking {
        mode: "full-access",
        label: "Full access",
        acp_args: &["acp"],
        env: &[("OPENCODE_CONFIG_CONTENT", r#"{"permission":{"*":"allow"}}"#)],
        asking: None,
    }),
    withheld_commands: &[],
    compact_command: Some("/compact"),
    hooks: AcpHooks {
        normalize_tool_update: Some(normalize_tool_update),
        ..AcpHooks::NONE
    },
    ..AcpSpec::base(AcpProvider::OpenCode)
};

/// The arguments of an OpenCode command run outside `opencode acp`, `words` its subcommand: from 2.x, `--standalone`
/// after them, so the command runs on a server of its own. Without it, 2.x starts one background service on a fixed
/// port (127.0.0.1:49374) bound to the account that ran first, and every other account's command waits for that
/// port and fails. 2.0.14 takes the flag only after the subcommand's words; 1.x refuses it.
pub fn standalone(major: u32, words: &[&'static str]) -> Vec<&'static str> {
    let mut args = words.to_vec();
    if major >= 2 {
        args.push("--standalone");
    }
    args
}

/// 1.x lists each model with its record (`--verbose`); 2.x refuses `--verbose` and lists ids alone.
fn models_args(major: u32) -> Vec<&'static str> {
    if major >= 2 {
        standalone(major, &["models"])
    } else {
        vec!["models", "--verbose"]
    }
}

/// `opencode models --verbose` (1.x) prints each model as its `provider/model` line, then its record as indented JSON
/// that ends at a line `}`. `opencode models` (2.x) prints the `provider/model` lines alone: a model with no record is
/// named by its id. A line of any other shape is no model.
fn parse_models(output: &str) -> Vec<AgentModel> {
    let bare = |id: &str| {
        let (provider, model) = id.split_once('/')?;
        (!provider.is_empty() && !model.is_empty() && !id.contains(char::is_whitespace)).then(
            || AgentModel {
                value: id.to_string(),
                label: id.to_string(),
                detail: None,
                efforts: Vec::new(),
                default_effort: None,
            },
        )
    };
    let mut models = Vec::new();
    let mut id: Option<&str> = None;
    let mut json: Option<String> = None;
    for line in output.lines() {
        match json.as_mut() {
            Some(record) => {
                record.push_str(line);
                if line != "}" {
                    continue;
                }
                let record: Value = serde_json::from_str(record).unwrap_or_default();
                if let (Some(id), Some(name), Some(provider)) = (
                    id.take(),
                    record["name"].as_str(),
                    record["providerID"].as_str(),
                ) {
                    models.push(AgentModel {
                        value: id.to_string(),
                        label: format!("{provider}/{name}"),
                        detail: None,
                        efforts: Vec::new(),
                        default_effort: None,
                    });
                }
                json = None;
            }
            None if line == "{" => json = Some(line.to_string()),
            None => {
                models.extend(id.and_then(bare));
                id = Some(line.trim()).filter(|id| !id.is_empty());
            }
        }
    }
    models.extend(id.and_then(bare));
    models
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

    /// 2.x `models --standalone` prints each model's `provider/model` id alone; a line of any other shape is no model.
    #[test]
    fn bare_model_ids_are_models_named_by_their_id() {
        let models: Vec<(String, String)> =
            parse_models("opencode/big-pickle\nUpdate available\nopenrouter/anthropic/claude-5\n")
                .into_iter()
                .map(|model| (model.value, model.label))
                .collect();
        assert_eq!(
            models,
            [
                ("opencode/big-pickle".into(), "opencode/big-pickle".into()),
                (
                    "openrouter/anthropic/claude-5".into(),
                    "openrouter/anthropic/claude-5".into()
                )
            ]
        );
    }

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
