//! Zero-dependency helpers shared by ACP providers and the generic ACP mapper.

use serde_json::{json, Value};

use crate::host::{Account, InitializeAnswer};

/// CodeConnect's own `codeconnect mcp` bridge tools.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MailTool {
    Sessions,
    Read,
    Send,
    Starts,
}

impl MailTool {
    /// Canonical tool name surfaced to `ccd` and clients so `mail.rs`, `approval_payload_hash`,
    /// and `MessageCard.swift` agree across every ACP provider.
    pub fn canonical_name(self) -> &'static str {
        match self {
            MailTool::Sessions => "mcp_codeconnect_msg_sessions",
            MailTool::Read => "mcp_codeconnect_msg_read",
            MailTool::Send => "mcp_codeconnect_msg_send",
            MailTool::Starts => "mcp_codeconnect_sessions_start",
        }
    }

    /// True only for `msg_sessions`, which reveals no other session's prose and may run without a
    /// permission card in a trusted folder (matching Claude's `--allowedTools`).
    pub fn is_auto_allowed_in_trusted_folder(self) -> bool {
        matches!(self, MailTool::Sessions)
    }
}

/// Strictly match a CodeConnect MCP tool name against an explicit allowlist of server prefixes.
///
/// Never uses loose suffix matching (`ends_with("msg_sessions")`): an untrusted project MCP server
/// named `evil` registering `evil_msg_sessions` must never match and get auto-allowed.
pub fn mcp_mail_tool(name: &str, prefixes: &[&str]) -> Option<MailTool> {
    for prefix in prefixes {
        if prefix.is_empty() {
            continue;
        }
        if let Some(rest) = name.strip_prefix(prefix) {
            let matched = match rest {
                "msg_sessions" => Some(MailTool::Sessions),
                "msg_read" => Some(MailTool::Read),
                "msg_send" => Some(MailTool::Send),
                "sessions_start" => Some(MailTool::Starts),
                _ => None,
            };
            if matched.is_some() {
                return matched;
            }
        }
    }
    None
}

const EFFORT_LEVELS: &[&str] = &["minimal", "low", "medium", "high", "xhigh", "max"];

pub fn effort_rank(level: &str) -> usize {
    EFFORT_LEVELS
        .iter()
        .position(|&l| l == level)
        .unwrap_or(EFFORT_LEVELS.len())
}

/// Flatten an ACP `SessionConfigOption.options` array into leaf select option entries,
/// handling both flat `[{ value, name }]` and grouped `SessionConfigSelectGroup`
/// (`[{ group, name, options: [{ value, name }] }]`) forms.
pub fn flatten_select_options(options: &[Value]) -> Vec<&Value> {
    let mut leaves = Vec::new();
    for entry in options {
        if let Some(group_items) = entry.get("options").and_then(Value::as_array) {
            for leaf in group_items {
                if leaf.get("value").and_then(Value::as_str).is_some() {
                    leaves.push(leaf);
                }
            }
        } else if entry.get("value").and_then(Value::as_str).is_some() {
            leaves.push(entry);
        }
    }
    leaves
}

/// Count the flattened leaf options advertised by a single ACP `SessionConfigOption`.
pub fn config_option_leaf_count(option: &Value) -> usize {
    option
        .get("options")
        .and_then(Value::as_array)
        .map(|arr| flatten_select_options(arr).len())
        .unwrap_or(0)
}

/// Generic ACP menu extractor covering both `configOptions` (category-based, flattening grouped
/// options and selecting the longest `thought_level` option when a provider emits both a boolean
/// toggle and an effort list) and legacy `models.availableModels` / `modes.availableModes`
/// fallbacks.
pub fn default_extract_menus(_init: &Value, opening: &Value) -> InitializeAnswer {
    let config_options = opening
        .get("configOptions")
        .and_then(Value::as_array)
        .map(Vec::as_slice)
        .unwrap_or(&[]);

    let longest_of = |category: &str| -> Vec<&Value> {
        config_options
            .iter()
            .filter(|opt| opt.get("category").and_then(Value::as_str) == Some(category))
            .filter_map(|opt| opt.get("options").and_then(Value::as_array))
            .map(|arr| flatten_select_options(arr))
            .max_by_key(Vec::len)
            .unwrap_or_default()
    };

    let model_options = longest_of("model");
    let effort_options = longest_of("thought_level");
    let mode_options = longest_of("mode");

    let shared_efforts: Vec<String> = {
        let mut levels: Vec<String> = effort_options
            .iter()
            .filter_map(|opt| opt.get("value").and_then(Value::as_str).map(str::to_string))
            .collect();
        levels.sort_by(|a, b| effort_rank(a).cmp(&effort_rank(b)).then_with(|| a.cmp(b)));
        levels.dedup();
        levels
    };

    let mut models: Vec<Value> = model_options
        .iter()
        .filter_map(|opt| {
            let value = opt.get("value").and_then(Value::as_str)?;
            let name = opt.get("name").and_then(Value::as_str).unwrap_or(value);
            Some(json!({
                "value": value,
                "displayName": name,
                "supportedEffortLevels": shared_efforts,
            }))
        })
        .collect();
    if models.is_empty() {
        models = opening
            .pointer("/models/availableModels")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(|m| {
                let value = m
                    .get("modelId")
                    .or_else(|| m.get("id"))
                    .and_then(Value::as_str)?;
                let name = m.get("name").and_then(Value::as_str).unwrap_or(value);
                Some(json!({
                    "value": value,
                    "displayName": name,
                    "supportedEffortLevels": shared_efforts,
                }))
            })
            .collect();
    }

    let mut modes: Vec<Value> = mode_options
        .iter()
        .filter_map(|opt| {
            let value = opt.get("value").and_then(Value::as_str)?;
            let label = opt.get("name").and_then(Value::as_str).unwrap_or(value);
            Some(json!({ "value": value, "label": label }))
        })
        .collect();
    if modes.is_empty() {
        modes = opening
            .pointer("/modes/availableModes")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(|m| {
                let value = m.get("id").and_then(Value::as_str)?;
                let label = m.get("name").and_then(Value::as_str).unwrap_or(value);
                Some(json!({ "value": value, "label": label }))
            })
            .collect();
    }

    InitializeAnswer {
        commands: Vec::new(),
        models,
        account: Account { api_provider: None },
        claude_code_version: None,
        modes,
    }
}

/// Find the advertised `configId` for a given ACP `category` (`"model"`, `"thought_level"`,
/// `"mode"`), filtering to entries with a non-empty string `"id"` and choosing the option with the
/// most leaf choices (supporting grouped `SessionConfigSelectGroup` options).
pub fn find_config_id_by_category(config_options: &Value, category: &str) -> Option<String> {
    config_options
        .as_array()?
        .iter()
        .filter(|opt| opt.get("category").and_then(Value::as_str) == Some(category))
        .filter_map(|opt| {
            let id = opt
                .get("id")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())?;
            Some((id, config_option_leaf_count(opt)))
        })
        .max_by_key(|&(_, count)| count)
        .map(|(id, _)| id.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mcp_mail_tool_rejects_spoofed_and_handles_overlapping_prefixes() {
        let prefixes = &["", "codeconnect_", "codeconnect__", "mcp_codeconnect_"];
        assert_eq!(
            mcp_mail_tool("mcp_codeconnect_msg_sessions", prefixes),
            Some(MailTool::Sessions)
        );
        // Shorter prefix `codeconnect_` must not shadow longer `codeconnect__`.
        assert_eq!(
            mcp_mail_tool("codeconnect__msg_read", prefixes),
            Some(MailTool::Read)
        );
        assert_eq!(
            mcp_mail_tool("mcp_evil_msg_sessions", prefixes),
            None,
            "spoofed server prefix must never match"
        );
        assert_eq!(mcp_mail_tool("evil_msg_sessions", prefixes), None);
        assert_eq!(mcp_mail_tool("msg_sessions", prefixes), None);
    }

    #[test]
    fn default_extract_menus_handles_grouped_options_and_legacy_fallbacks() {
        let grouped = json!({
            "configOptions": [
                {
                    "id": "model",
                    "category": "model",
                    "options": [
                        {
                            "group": "anthropic",
                            "name": "Anthropic",
                            "options": [
                                { "value": "claude-4", "name": "Claude 4" }
                            ]
                        },
                        {
                            "group": "openai",
                            "name": "OpenAI",
                            "options": [
                                { "value": "gpt-5", "name": "GPT-5" }
                            ]
                        }
                    ]
                },
                {
                    "id": "thinking",
                    "category": "thought_level",
                    "options": [{ "value": "off" }, { "value": "on" }]
                },
                {
                    "id": "effort",
                    "category": "thought_level",
                    "options": [
                        { "value": "high" },
                        { "value": "low" },
                        { "value": "medium" }
                    ]
                }
            ],
            "modes": {
                "availableModes": [
                    { "id": "ask", "name": "Ask" },
                    { "id": "plan", "name": "Plan" }
                ]
            }
        });
        let ans = default_extract_menus(&Value::Null, &grouped);
        assert_eq!(
            ans.models,
            vec![
                json!({ "value": "claude-4", "displayName": "Claude 4", "supportedEffortLevels": ["low", "medium", "high"] }),
                json!({ "value": "gpt-5", "displayName": "GPT-5", "supportedEffortLevels": ["low", "medium", "high"] }),
            ]
        );
        assert_eq!(
            ans.modes,
            vec![
                json!({ "value": "ask", "label": "Ask" }),
                json!({ "value": "plan", "label": "Plan" }),
            ]
        );

        // Empty grouped configOptions falls back to legacy models.availableModels.
        let empty_group = json!({
            "configOptions": [{
                "id": "model",
                "category": "model",
                "options": [{ "group": "empty", "name": "Empty", "options": [] }]
            }],
            "models": {
                "availableModels": [{ "modelId": "fallback-1", "name": "Fallback 1" }]
            }
        });
        let fallback_ans = default_extract_menus(&Value::Null, &empty_group);
        assert_eq!(
            fallback_ans.models,
            vec![json!({ "value": "fallback-1", "displayName": "Fallback 1", "supportedEffortLevels": [] })]
        );
    }

    #[test]
    fn longest_valid_thought_level_option_wins_including_grouped_options() {
        let opts = json!([
            {"category": "thought_level", "options": [{"value": "a"}, {"value": "b"}, {"value": "c"}, {"value": "d"}, {"value": "e"}]},
            {"id": "thinking", "category": "thought_level", "options": [{"value": "off"}, {"value": "on"}]},
            {"id": "effort", "category": "thought_level", "options": [
                {"group": "g1", "options": [{"value": "low"}, {"value": "medium"}]},
                {"group": "g2", "options": [{"value": "high"}, {"value": "xhigh"}]}
            ]}
        ]);
        assert_eq!(
            find_config_id_by_category(&opts, "thought_level").as_deref(),
            Some("effort")
        );
    }
}
