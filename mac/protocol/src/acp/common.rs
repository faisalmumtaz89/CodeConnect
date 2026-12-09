//! Zero-dependency helpers shared by ACP providers and the generic ACP mapper.

use serde_json::{json, Value};

use crate::host::{Account, InitializeAnswer};
use crate::ws::AgentModel;

/// ACP standard `session/list` pagination request parameter (`"cursor"`).
pub const SESSION_LIST_PAGE_KEY: &str = "cursor";
/// ACP standard `session/list` pagination response field (`"nextCursor"`).
pub const SESSION_LIST_NEXT_PAGE_KEY: &str = "nextCursor";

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

/// Count the flattened leaf options advertised by a single ACP `SessionConfigOption` without
/// allocating an intermediate vector.
pub fn config_option_leaf_count(option: &Value) -> usize {
    let Some(options) = option.get("options").and_then(Value::as_array) else {
        return 0;
    };
    let mut count = 0usize;
    for entry in options {
        if let Some(group_items) = entry.get("options").and_then(Value::as_array) {
            for leaf in group_items {
                if leaf.get("value").and_then(Value::as_str).is_some() {
                    count += 1;
                }
            }
        } else if entry.get("value").and_then(Value::as_str).is_some() {
            count += 1;
        }
    }
    count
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
                let value = ["modelId", "id"]
                    .into_iter()
                    .find_map(|k| m.get(k).and_then(Value::as_str).filter(|s| !s.is_empty()))?;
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
        account: Account {
            api_provider: None,
            authenticated_email: None,
        },
        claude_code_version: None,
        modes,
    }
}

/// A window's share used, in whole percent: 100 only for a window that is full, so an account is ruled out of
/// placement only when it truly is.
pub fn used_percent(used: f64) -> u32 {
    let used = used.clamp(0.0, 100.0);
    if used >= 100.0 {
        100
    } else {
        (used.round() as u32).min(99)
    }
}

/// The models of a menu as `extract_menus` gives them (`value`, `displayName` or `label` or `name`, `description`),
/// each value once: Copilot lists `auto` twice.
pub fn menu_models(menu: &[Value]) -> Vec<AgentModel> {
    let mut models: Vec<AgentModel> = Vec::new();
    for entry in menu {
        let Some(value) = entry["value"].as_str() else {
            continue;
        };
        if models.iter().any(|model| model.value == value) {
            continue;
        }
        models.push(AgentModel {
            value: value.to_owned(),
            label: ["displayName", "label", "name"]
                .into_iter()
                .find_map(|key| entry[key].as_str())
                .unwrap_or(value)
                .to_owned(),
            detail: entry["description"].as_str().map(str::to_owned),
            efforts: Vec::new(),
            default_effort: None,
        });
    }
    models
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

/// Extract text from a standard ACP `ToolCallContent` text block
/// (`{ "type": "content", "content": { "type": "text", "text": "..." } }`).
pub fn content_text(block: &Value) -> Option<&str> {
    if block.get("type").and_then(Value::as_str) != Some("content") {
        return None;
    }
    let inner = block.get("content")?;
    if inner.get("type").and_then(Value::as_str) != Some("text") {
        return None;
    }
    inner.get("text").and_then(Value::as_str)
}

/// Remove matching text blocks from `update["content"]` in-place while leaving all non-text blocks
/// (e.g. diffs, images, terminal blocks) untouched.
pub fn retain_content_excluding_text(update: &mut Value, exclude: impl Fn(&str) -> bool) {
    if let Some(arr) = update.get_mut("content").and_then(Value::as_array_mut) {
        arr.retain(|block| match content_text(block) {
            Some(text) => !exclude(text),
            None => true,
        });
    }
}

/// Extract deduplicated non-empty file paths from `toolCall.locations` (or `diff` content blocks
/// as fallback) in O(N) time while preserving first-seen order.
pub fn extract_location_paths(update: &serde_json::Map<String, Value>) -> Option<Vec<String>> {
    let mut seen: std::collections::HashSet<&str> = std::collections::HashSet::new();
    let mut paths = Vec::new();
    if let Some(arr) = update.get("locations").and_then(Value::as_array) {
        for loc in arr {
            if let Some(path) = loc
                .get("path")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                if seen.insert(path) {
                    paths.push(path.to_string());
                }
            }
        }
    }
    if paths.is_empty() {
        if let Some(arr) = update.get("content").and_then(Value::as_array) {
            for item in arr {
                if item.get("type").and_then(Value::as_str) == Some("diff") {
                    if let Some(path) = item
                        .get("path")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                    {
                        if seen.insert(path) {
                            paths.push(path.to_string());
                        }
                    }
                }
            }
        }
    }
    (!paths.is_empty()).then_some(paths)
}

/// Strictly parse a decimal signed integer (`^-?\d+$`), rejecting leading `+`, whitespace, or
/// non-ASCII digits.
pub fn parse_strict_i64(s: &str) -> Option<i64> {
    let digits = s.strip_prefix('-').unwrap_or(s);
    if digits.is_empty() || !digits.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    s.parse::<i64>().ok()
}

/// Return a prefix of `s` containing at most `max_chars` Unicode scalar values, sliced cleanly on
/// a UTF-8 char boundary without allocating.
pub fn truncate_char_count(s: &str, max_chars: usize) -> &str {
    match s.char_indices().nth(max_chars) {
        Some((byte_idx, _)) => &s[..byte_idx],
        None => s,
    }
}

/// Collect clean non-empty leaf strings from a JSON value without gluing JSON punctuation (`[`,
/// `{`, `"`) onto command tokens, bounded by depth and total bytes.
fn collect_clean_leaves(
    value: &Value,
    depth: u32,
    max_bytes: usize,
    out: &mut Vec<String>,
    total_bytes: &mut usize,
) {
    const MAX_DEPTH: u32 = 8;
    if depth > MAX_DEPTH || *total_bytes >= max_bytes {
        return;
    }
    match value {
        Value::String(s) => {
            let trimmed = s.trim();
            if trimmed.is_empty() {
                return;
            }
            let remaining = max_bytes.saturating_sub(*total_bytes);
            if remaining == 0 {
                return;
            }
            if trimmed.len() <= remaining {
                *total_bytes += trimmed.len();
                out.push(trimmed.to_string());
            } else {
                // Slice cleanly on a UTF-8 char boundary.
                let mut end = remaining;
                while end > 0 && !trimmed.is_char_boundary(end) {
                    end -= 1;
                }
                if end > 0 {
                    *total_bytes += end;
                    out.push(trimmed[..end].to_string());
                }
            }
        }
        Value::Array(items) => {
            for item in items {
                collect_clean_leaves(item, depth + 1, max_bytes, out, total_bytes);
                if *total_bytes >= max_bytes {
                    break;
                }
            }
        }
        Value::Object(map) => {
            for v in map.values() {
                collect_clean_leaves(v, depth + 1, max_bytes, out, total_bytes);
                if *total_bytes >= max_bytes {
                    break;
                }
            }
        }
        Value::Null | Value::Bool(_) | Value::Number(_) => {}
    }
}

/// Merge `extra_summary` ahead of any existing `summary` field in `obj` without dropping or
/// mangling existing values:
///   * Absent / `null` / empty / duplicate string -> sets `"summary"` cleanly to `extra_summary`.
///   * Non-empty distinct string -> prepends `extra_summary` ahead of `existing` separated by `\n`.
///   * Non-string value (array/object/etc.) -> preserves the original verbatim in `"raw_summary"`
///     (never overwriting a pre-existing `"raw_summary"` — merging both into an array instead) and
///     extracts clean leaf strings separated by `\n` so tokenizers never see glued JSON brackets.
pub fn merge_permission_summary(obj: &mut serde_json::Map<String, Value>, extra_summary: String) {
    const MAX_LEAF_BYTES: usize = 16 * 1024;
    match obj.remove("summary") {
        None | Some(Value::Null) => {
            obj.insert("summary".into(), Value::String(extra_summary));
        }
        Some(Value::String(existing)) => {
            let trimmed = existing.trim();
            let merged = if trimmed.is_empty() || trimmed == extra_summary {
                extra_summary
            } else {
                format!("{extra_summary}\n{existing}")
            };
            obj.insert("summary".into(), Value::String(merged));
        }
        Some(other_val) => {
            let mut leaves = Vec::new();
            let mut total = 0usize;
            collect_clean_leaves(&other_val, 0, MAX_LEAF_BYTES, &mut leaves, &mut total);
            match obj.remove("raw_summary") {
                None => {
                    obj.insert("raw_summary".into(), other_val);
                }
                Some(Value::Array(mut prev)) => {
                    prev.push(other_val);
                    obj.insert("raw_summary".into(), Value::Array(prev));
                }
                Some(prev) => {
                    obj.insert("raw_summary".into(), Value::Array(vec![prev, other_val]));
                }
            }
            let merged = if leaves.is_empty() {
                extra_summary
            } else {
                format!("{extra_summary}\n{}", leaves.join("\n"))
            };
            obj.insert("summary".into(), Value::String(merged));
        }
    }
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
            vec![
                json!({ "value": "fallback-1", "displayName": "Fallback 1", "supportedEffortLevels": [] })
            ]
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
