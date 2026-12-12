//! Provider-aware ACP message mapper: turns forwarded `FromHost::Acp` frames into timeline events.
//!
//! Zero-copy chunk path: [`Read::Chunk`] borrows `&'a str` directly from `message` so `ccd` can
//! append into its open text buffer without allocating a throwaway `String` per streamed token.
//! In-place normalization: [`read`] accepts `&'a mut Value` so `spec.hooks.normalize_tool_update`
//! mutates `params.update` directly without deep-cloning the JSON envelope.

use serde_json::{json, Value};

use crate::event::{bounded, EventKind, PendingEvent, SessionKey, Source};
use crate::facts::ACP_SETTINGS;

use super::common::config_option_leaf_count;
use super::spec::{AcpSpec, NotificationAction, UsageSample};
use super::AcpProvider;

/// What one forwarded ACP message is.
#[derive(Debug)]
pub enum Read<'a> {
    /// A piece of the agent's reply, or of its thinking: joined with the pieces next to it.
    Chunk { thought: bool, text: &'a str },
    /// The events the message files, none for one the timeline does not draw.
    Events(Vec<PendingEvent>),
}

/// Map `message`, the line `seq` of the host started as `run`, of the turn `turn`, using
/// `provider`'s dialect hooks where defined. Mutates `message["params"]["update"]` in-place when
/// `provider.spec().hooks.normalize_tool_update` is set (zero envelope clones).
pub fn read<'a>(
    provider: AcpProvider,
    session: &SessionKey,
    run: &str,
    seq: u64,
    turn: Option<&str>,
    message: &'a mut Value,
) -> Read<'a> {
    read_with_spec(provider.spec(), session, run, seq, turn, message)
}

fn read_with_spec<'a>(
    spec: &AcpSpec,
    session: &SessionKey,
    run: &str,
    seq: u64,
    turn: Option<&str>,
    message: &'a mut Value,
) -> Read<'a> {
    if let Some(norm) = spec.hooks.normalize_tool_update {
        let is_tool_update = message.get("method").and_then(Value::as_str)
            == Some("session/update")
            && matches!(
                message
                    .get("params")
                    .and_then(|p| p.get("update"))
                    .and_then(|u| u.get("sessionUpdate"))
                    .and_then(Value::as_str),
                Some("tool_call" | "tool_call_update")
            );
        if is_tool_update {
            if let Some(update) = message.get_mut("params").and_then(|p| p.get_mut("update")) {
                norm(update);
            }
        }
    }
    read_normalized(spec, session, run, seq, turn, message)
}

fn read_normalized<'a>(
    spec: &AcpSpec,
    session: &SessionKey,
    run: &str,
    seq: u64,
    turn: Option<&str>,
    message: &'a Value,
) -> Read<'a> {
    let event = |kind: EventKind, id: String, payload: Value| {
        PendingEvent::new(session, kind, payload, Source::Acp)
            .with_source_event_id(id)
            .with_turn_id(turn.map(str::to_string))
    };

    if let Some(method) = message.get("method").and_then(Value::as_str) {
        if let Some(classify) = spec.hooks.classify_notification {
            match classify(method, &message["params"]) {
                NotificationAction::Default => {}
                NotificationAction::Suppress => return Read::Events(Vec::new()),
                NotificationAction::FailureNotice {
                    message: msg,
                    auth_required,
                } => {
                    let mut payload = json!({ "message": msg });
                    if auth_required {
                        payload["auth_required"] = json!(true);
                    }
                    return Read::Events(vec![event(
                        EventKind::Error,
                        format!("{run}/notice/{seq}"),
                        payload,
                    )]);
                }
            }
        }
        if method == "session/update" {
            let update = &message["params"]["update"];
            let text = |key: &str| update.get(key).and_then(Value::as_str);
            let call = text("toolCallId").unwrap_or_default();
            return match text("sessionUpdate") {
                Some(kind @ ("agent_message_chunk" | "agent_thought_chunk")) => {
                    match update["content"]["text"].as_str() {
                        Some(words) if update["content"]["type"] == "text" => Read::Chunk {
                            thought: kind == "agent_thought_chunk",
                            text: words,
                        },
                        _ => Read::Events(Vec::new()),
                    }
                }
                Some("tool_call") => {
                    let name = resolve_tool_name(spec, update).unwrap_or("tool");
                    let mut payload = json!({
                        "tool_use_id": call,
                        "tool_name": name,
                        "tool_input": update.get("rawInput").cloned().unwrap_or_else(|| json!({})),
                    });
                    // What the call does, as the agent named it (ACP `kind`): its completion need not say it again.
                    if let Some(kind) = text("kind") {
                        payload["kind"] = kind.into();
                    }
                    let mut events = vec![event(
                        EventKind::ToolCall,
                        format!("{run}/tool_call/{call}"),
                        payload,
                    )];
                    events.extend(result(spec, update, call).map(|payload| {
                        event(
                            EventKind::ToolResult,
                            format!("{run}/tool_result/{call}"),
                            payload,
                        )
                    }));
                    Read::Events(events)
                }
                Some("config_option_update") => Read::Events(
                    settings(&update["configOptions"])
                        .map(|payload| {
                            event(
                                EventKind::Other(ACP_SETTINGS.into()),
                                format!("{run}/settings/{seq}"),
                                payload,
                            )
                        })
                        .into_iter()
                        .collect(),
                ),
                Some("current_mode_update") => Read::Events(
                    text("currentModeId")
                        .map(|mode| {
                            event(
                                EventKind::Other(ACP_SETTINGS.into()),
                                format!("{run}/settings/{seq}"),
                                json!({ "mode": mode }),
                            )
                        })
                        .into_iter()
                        .collect(),
                ),
                Some("tool_call_update") => Read::Events(
                    result(spec, update, call)
                        .map(|payload| {
                            event(
                                EventKind::ToolResult,
                                format!("{run}/tool_result/{call}"),
                                payload,
                            )
                        })
                        .into_iter()
                        .collect(),
                ),
                _ => Read::Events(Vec::new()),
            };
        }
        return Read::Events(Vec::new());
    }

    let turn_end = |reason: &str| {
        event(
            EventKind::TurnComplete,
            format!("{run}/turn/{seq}"),
            json!({ "stop_reason": reason }),
        )
    };
    // Check `stopReason` and `error` BEFORE `opening_settings`: a `session/prompt` reply that also
    // carries settings metadata must never swallow `TurnComplete`.
    if let Some(reason) = message["result"]["stopReason"].as_str() {
        let mut events = Vec::with_capacity(2);
        if let Some(payload) = opening_settings(&message["result"]) {
            events.push(event(
                EventKind::Other(ACP_SETTINGS.into()),
                format!("{run}/settings/{seq}"),
                payload,
            ));
        }
        events.push(turn_end(reason));
        return Read::Events(events);
    }
    if let Some(error) = message.get("error") {
        let words = error["message"]
            .as_str()
            .unwrap_or("the agent refused the prompt");
        let mut end = turn_end("error");
        end.payload["failed"] = json!({ "message": error["message"].as_str() });
        return Read::Events(vec![
            event(
                EventKind::Error,
                format!("{run}/error/{seq}"),
                json!({ "message": words }),
            ),
            end,
        ]);
    }
    // The reply to the session's opening (`session/new`, `session/resume`, `session/load`): its settings.
    if let Some(payload) = opening_settings(&message["result"]) {
        return Read::Events(vec![event(
            EventKind::Other(ACP_SETTINGS.into()),
            format!("{run}/settings/{seq}"),
            payload,
        )]);
    }
    Read::Events(Vec::new())
}

/// Extract context usage (`used` tokens and/or `size` window) from standard `usage_update` or a
/// provider-specific `extract_usage` hook.
pub fn usage_of(provider: AcpProvider, message: &Value) -> Option<UsageSample> {
    if let Some(update) = message.get("params").and_then(|p| p.get("update")) {
        if update.get("sessionUpdate").and_then(Value::as_str) == Some("usage_update") {
            if let (Some(used), Some(size)) = (
                update.get("used").and_then(Value::as_u64),
                update.get("size").and_then(Value::as_u64),
            ) {
                return Some(UsageSample {
                    used: Some(used),
                    size: Some(size),
                });
            }
        }
    }
    if let Some(extract) = provider.spec().hooks.extract_usage {
        return extract(message);
    }
    None
}

/// The `usage` event of the turn that ends at line `seq` of `run`.
pub fn usage(
    session: &SessionKey,
    run: &str,
    seq: u64,
    turn: Option<&str>,
    used: u64,
    size: u64,
) -> PendingEvent {
    let payload = if size > 0 {
        json!({ "last": { "totalTokens": used }, "modelContextWindow": size })
    } else {
        json!({ "last": { "totalTokens": used } })
    };
    PendingEvent::new(session, EventKind::Usage, payload, Source::Acp)
        .with_source_event_id(format!("{run}/usage/{seq}"))
        .with_turn_id(turn.map(str::to_string))
}

/// Extract current settings from `configOptions` (standard ACP) merged per-key with legacy
/// `models.currentModelId` / `modes.currentModeId` fallbacks on a session opening reply.
fn opening_settings(result: &Value) -> Option<Value> {
    let mut current = match settings(&result["configOptions"]) {
        Some(Value::Object(map)) => map,
        _ => serde_json::Map::new(),
    };
    if !current.contains_key("model") {
        if let Some(m) = result
            .pointer("/models/currentModelId")
            .and_then(Value::as_str)
        {
            current.insert("model".into(), m.into());
        }
    }
    if !current.contains_key("mode") {
        if let Some(mode) = result
            .pointer("/modes/currentModeId")
            .and_then(Value::as_str)
        {
            current.insert("mode".into(), mode.into());
        }
    }
    (!current.is_empty()).then_some(Value::Object(current))
}

/// The settings ACP `configOptions` report as current, mapped by category (`model`, `thought_level`
/// as `effort`, `mode`). When multiple `thought_level` options exist (e.g. a boolean toggle +
/// multi-level selector), the option with the most leaf choices wins (including grouped options).
fn settings(options: &Value) -> Option<Value> {
    let arr = options.as_array()?;
    let mut current = serde_json::Map::new();
    let mut best_effort_len: Option<usize> = None;
    for option in arr {
        let Some(cat) = option["category"].as_str() else {
            continue;
        };
        let Some(val) = option["currentValue"].as_str() else {
            continue;
        };
        match cat {
            "model" => {
                current.insert("model".into(), val.into());
            }
            "mode" => {
                current.insert("mode".into(), val.into());
            }
            "thought_level" => {
                let len = config_option_leaf_count(option);
                if best_effort_len.is_none_or(|best| len >= best) {
                    best_effort_len = Some(len);
                    current.insert("effort".into(), val.into());
                }
            }
            _ => {}
        }
    }
    (!current.is_empty()).then_some(Value::Object(current))
}

/// The run of chunks that began at line `first` of `run`, of `turn`, as one event.
pub fn joined(
    session: &SessionKey,
    run: &str,
    thought: bool,
    text: &str,
    first: u64,
    turn: Option<&str>,
) -> PendingEvent {
    let kind = if thought {
        EventKind::Reasoning
    } else {
        EventKind::AgentMessage
    };
    PendingEvent::new(session, kind, json!({ "text": text }), Source::Acp)
        .with_source_event_id(format!("{run}/text/{first}"))
        .with_turn_id(turn.map(str::to_string))
}

fn resolve_tool_name<'a>(spec: &AcpSpec, update: &'a Value) -> Option<&'a str> {
    if let Some(hook) = spec.hooks.tool_name {
        if let Some(name) = hook(update) {
            return Some(name);
        }
    }
    default_tool_name(update)
}

fn default_tool_name(update: &Value) -> Option<&str> {
    let named = match update.get("kind").and_then(Value::as_str) {
        Some("execute") => "Run",
        Some("read") => "Read",
        Some("edit") => "Edit",
        Some("delete") => "Delete",
        Some("move") => "Move",
        Some("search") => "Search",
        Some("fetch") => "Fetch",
        Some("think") => "Think",
        _ => return update.get("title").and_then(Value::as_str),
    };
    Some(named)
}

/// A finished tool's result: its status, and what it printed or wrote as text (reading `content`
/// text blocks first, falling back to normalized `rawOutput` whenever no text block is present —
/// even when `diff` blocks remain in `content` — then appending any `diff` blocks).
fn result(spec: &AcpSpec, update: &Value, call: &str) -> Option<Value> {
    let status = update.get("status").and_then(Value::as_str)?;
    if status != "completed" && status != "failed" {
        return None;
    }
    let mut text_output: Vec<String> = Vec::new();
    let mut diff_output: Vec<String> = Vec::new();
    let mut diffs: Vec<Value> = Vec::new();
    if let Some(items) = update.get("content").and_then(Value::as_array) {
        for item in items {
            match item.get("type").and_then(Value::as_str) {
                Some("content") => {
                    if let Some(t) = item
                        .get("content")
                        .and_then(|c| c.get("text"))
                        .and_then(Value::as_str)
                    {
                        text_output.push(t.to_string());
                    }
                }
                // A new file's diff has no old text: its path and its whole new text.
                Some("diff") => {
                    if let (Some(path), Some(new_text)) = (
                        item.get("path").and_then(Value::as_str),
                        item.get("newText").and_then(Value::as_str),
                    ) {
                        diffs.push(json!({
                            "path": path,
                            "old_text": item.get("oldText").and_then(Value::as_str),
                            "new_text": new_text,
                        }));
                    }
                    diff_output.push(format!(
                        "{}\n{}",
                        item.get("path").and_then(Value::as_str).unwrap_or_default(),
                        item.get("newText")
                            .and_then(Value::as_str)
                            .unwrap_or_default()
                    ));
                }
                _ => {}
            }
        }
    }

    if text_output.is_empty() {
        if let Some(raw) = update.get("rawOutput") {
            match raw {
                Value::String(s) if !s.is_empty() => text_output.push(s.clone()),
                Value::Object(obj) => {
                    // Pick at most one primary output alias and one error alias so overlapping
                    // fields (e.g. `stdout` + `output`) are never duplicated.
                    if let Some(primary) = ["stdout", "output", "content"].iter().find_map(|k| {
                        obj.get(*k)
                            .and_then(Value::as_str)
                            .filter(|s| !s.is_empty())
                    }) {
                        text_output.push(primary.to_string());
                    }
                    if let Some(err_out) = ["stderr", "error"].iter().find_map(|k| {
                        obj.get(*k)
                            .and_then(Value::as_str)
                            .filter(|s| !s.is_empty())
                    }) {
                        if text_output.first().map(String::as_str) != Some(err_out) {
                            text_output.push(err_out.to_string());
                        }
                    }
                }
                _ => {}
            }
        }
    }

    text_output.extend(diff_output);
    let aggregated = match text_output.len() {
        0 => String::new(),
        1 => text_output.into_iter().next().unwrap_or_default(),
        _ => text_output.join("\n"),
    };

    let mut payload = json!({
        "tool_use_id": call,
        "tool": update.get("kind").and_then(Value::as_str).unwrap_or("other"),
        "status": status,
        "aggregated_output": aggregated,
    });
    if let Some(name) = resolve_tool_name(spec, update) {
        payload["tool_name"] = name.into();
    }
    if let Some(input) = update.get("rawInput") {
        payload["tool_input"] = input.clone();
    }
    // How a command ended, as its agent's hook left it in `rawOutput.exitCode`: none where none was given.
    if let Some(code) = update
        .pointer("/rawOutput/exitCode")
        .and_then(Value::as_i64)
    {
        payload["exit_code"] = code.into();
    }
    if let Some(diffs) = (!diffs.is_empty())
        .then(|| bounded(Value::Array(diffs)))
        .flatten()
    {
        payload["diffs"] = diffs;
    }
    Some(payload)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::acp::spec::AcpHooks;

    fn session() -> SessionKey {
        SessionKey::new("01RUN", "01RUN")
    }

    #[test]
    fn stop_reason_takes_precedence_over_opening_settings() {
        let mut msg = json!({
            "jsonrpc": "2.0",
            "id": 9,
            "result": {
                "stopReason": "end_turn",
                "configOptions": [{ "category": "mode", "currentValue": "plan" }]
            }
        });
        let Read::Events(events) = read(
            AcpProvider::Antigravity,
            &session(),
            "r1",
            5,
            Some("t1"),
            &mut msg,
        ) else {
            panic!("expected events");
        };
        assert!(events.iter().any(|e| e.kind == EventKind::TurnComplete));
        assert!(events
            .iter()
            .any(|e| e.kind == EventKind::Other(ACP_SETTINGS.into())));
    }

    #[test]
    fn opening_settings_merges_partial_config_options_with_legacy_fallbacks() {
        let mut msg = json!({
            "jsonrpc": "2.0",
            "id": 2,
            "result": {
                "configOptions": [{ "category": "mode", "currentValue": "ask" }],
                "models": { "currentModelId": "claude-sonnet" }
            }
        });
        let Read::Events(events) = read(
            AcpProvider::Antigravity,
            &session(),
            "r1",
            2,
            None,
            &mut msg,
        ) else {
            panic!("expected events");
        };
        assert_eq!(events.len(), 1);
        assert_eq!(
            events[0].payload,
            json!({ "mode": "ask", "model": "claude-sonnet" })
        );
    }

    #[test]
    fn raw_output_fallback_does_not_duplicate_aliased_fields() {
        let mut msg = json!({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "update": {
                    "sessionUpdate": "tool_call_update",
                    "toolCallId": "tc1",
                    "status": "completed",
                    "rawOutput": { "stdout": "ok", "output": "ok", "stderr": "warn", "error": "warn" }
                }
            }
        });
        let Read::Events(events) = read(
            AcpProvider::Antigravity,
            &session(),
            "r1",
            3,
            None,
            &mut msg,
        ) else {
            panic!("expected events");
        };
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].payload["aggregated_output"], "ok\nwarn");
    }

    #[test]
    fn diff_content_block_does_not_suppress_normalized_raw_output() {
        // Copilot / Qwen strip duplicate text blocks while retaining `diff` blocks alongside
        // normalized `rawOutput.{stdout,stderr}`. Both normalized output and diff must survive.
        let mut msg = json!({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "update": {
                    "sessionUpdate": "tool_call_update",
                    "toolCallId": "tc-diff",
                    "status": "failed",
                    "rawOutput": {
                        "type": "shell_result",
                        "output": "partial",
                        "exitCode": null,
                        "error": "timed out"
                    },
                    "content": [
                        { "type": "content", "content": { "type": "text", "text": "Command: run\nExit Code: null" } },
                        { "type": "diff", "path": "a.rs", "newText": "fn main() {}" }
                    ]
                }
            }
        });
        let Read::Events(events) = read(AcpProvider::QwenCode, &session(), "r1", 4, None, &mut msg)
        else {
            panic!("expected events");
        };
        assert_eq!(events.len(), 1);
        assert_eq!(
            events[0].payload["aggregated_output"],
            "partial\ntimed out\na.rs\nfn main() {}"
        );
    }

    /// The result `provider`'s hooks and the mapper make of the completed update `update`.
    fn result_of(provider: AcpProvider, update: Value) -> Value {
        let mut update = update;
        update["sessionUpdate"] = json!("tool_call_update");
        update["toolCallId"] = json!("tc-1");
        let mut message = json!({"jsonrpc": "2.0", "method": "session/update",
            "params": {"sessionId": "s-1", "update": update}});
        let Read::Events(mut events) = read(provider, &session(), "r1", 1, None, &mut message)
        else {
            panic!("expected events");
        };
        assert_eq!(events.len(), 1);
        events.remove(0).payload
    }

    /// **A command's exit code reaches its result as each agent gives it**, the providers' own hooks having
    /// hoisted it to `rawOutput.exitCode`: Grok's and Qwen's as sent, Copilot's from its `shell_exit` entry,
    /// Hermes' from its text, OpenCode's from `metadata.exit`, Oh My Pi's `details.exitCode`. A failed
    /// command's is the number it exited with; a result that gave none (null, absent, an agent that has none)
    /// carries no `exit_code`.
    #[test]
    fn a_command_s_exit_code_reaches_its_result() {
        let exit = |provider, update: Value| result_of(provider, update).get("exit_code").cloned();
        let completed =
            |raw: Value| json!({"status": "completed", "kind": "execute", "rawOutput": raw});
        assert_eq!(
            exit(
                AcpProvider::Grok,
                completed(json!({"stdout": "bad", "exitCode": 101}))
            ),
            Some(json!(101))
        );
        assert_eq!(
            exit(
                AcpProvider::QwenCode,
                completed(
                    json!({"type": "shell_result", "output": "no", "exitCode": 1, "error": null})
                )
            ),
            Some(json!(1))
        );
        assert_eq!(
            exit(
                AcpProvider::Copilot,
                completed(
                    json!({"content": "boom\n<shellId: sh-9 completed with exit code 2>\n",
                    "contents": [{"type": "terminal", "text": "boom"}, {"type": "shell_exit", "exitCode": 2}]})
                )
            ),
            Some(json!(2))
        );
        assert_eq!(
            exit(
                AcpProvider::Hermes,
                json!({"status": "completed", "kind": "execute", "content": [{"type": "content",
                    "content": {"type": "text", "text": "terminal result\n- **output:** nope\n- **exit_code:** 3\n- **approval:** allowed"}}]})
            ),
            Some(json!(3))
        );
        assert_eq!(
            exit(
                AcpProvider::OpenCode,
                completed(json!({"output": "x", "metadata": {"output": "x", "exit": 4}}))
            ),
            Some(json!(4))
        );
        assert_eq!(
            exit(
                AcpProvider::Omp,
                json!({"status": "failed", "kind": "execute",
                    "content": [{"type": "content", "content": {"type": "text", "text": "$ make"}}],
                    "rawOutput": {"content": [{"type": "text", "text": "x"}],
                        "details": {"exitCode": 5, "wallTimeMs": 400}}})
            ),
            Some(json!(5))
        );
        // A command that ran and exited 0 says so; nothing is said where nothing was given.
        assert_eq!(
            exit(
                AcpProvider::Grok,
                completed(json!({"stdout": "ok", "exitCode": 0}))
            ),
            Some(json!(0))
        );
        for (provider, update) in [
            (AcpProvider::Grok, completed(json!({"stdout": "ok"}))),
            (
                AcpProvider::QwenCode,
                completed(json!({"output": "t", "exitCode": null, "error": "timed out"})),
            ),
            (AcpProvider::Grok, completed(json!("plain text output"))),
            (
                AcpProvider::Grok,
                json!({"status": "completed", "kind": "read"}),
            ),
            (
                AcpProvider::OpenCode,
                completed(json!({"output": "read", "metadata": {"preview": "read"}})),
            ),
        ] {
            assert_eq!(
                exit(provider, update.clone()),
                None,
                "{provider:?} {update}"
            );
        }
    }

    /// **An edit's diff reaches its result with the old text it replaced**, `null` for a file the edit
    /// created, beside the `aggregated_output` the result had before, unchanged. A diff block without a
    /// path or a new text is no diff; a result with no diff block carries no `diffs`; diffs past the
    /// enrichment budget are dropped, the output and the status staying.
    #[test]
    fn an_edit_s_diffs_reach_its_result() {
        let edited =
            |blocks: Value| json!({"status": "completed", "kind": "edit", "content": blocks});
        let payload = result_of(
            AcpProvider::OpenCode,
            edited(json!([
                {"type": "diff", "path": "/w/a.rs", "oldText": "fn a() {}", "newText": "fn a() { 1 }"},
                {"type": "diff", "path": "/w/new.rs", "oldText": null, "newText": "fn n() {}"},
                {"type": "diff", "path": "/w/made.rs", "newText": ""},
                {"type": "diff", "path": "/w/odd.rs", "oldText": "x"},
                {"type": "diff", "newText": "no path"},
                {"type": "content", "content": {"type": "text", "text": "Edit applied"}}
            ])),
        );
        assert_eq!(
            payload["diffs"],
            json!([
                {"path": "/w/a.rs", "old_text": "fn a() {}", "new_text": "fn a() { 1 }"},
                {"path": "/w/new.rs", "old_text": null, "new_text": "fn n() {}"},
                {"path": "/w/made.rs", "old_text": null, "new_text": ""}
            ])
        );
        assert_eq!(payload["status"], "completed");
        assert_eq!(
            payload["aggregated_output"],
            "Edit applied\n/w/a.rs\nfn a() { 1 }\n/w/new.rs\nfn n() {}\n/w/made.rs\n\n/w/odd.rs\n\n\nno path"
        );

        let plain = result_of(
            AcpProvider::OpenCode,
            edited(json!([{"type": "content", "content": {"type": "text", "text": "done"}}])),
        );
        assert!(plain.get("diffs").is_none());

        let big = "q\"\n".repeat(4_000);
        let large = result_of(
            AcpProvider::OpenCode,
            edited(json!([{"type": "diff", "path": "/w/big.rs", "oldText": big, "newText": big}])),
        );
        assert!(
            large.get("diffs").is_none(),
            "past the budget as serialized"
        );
        assert_eq!(large["status"], "completed");
        assert_eq!(large["aggregated_output"], format!("/w/big.rs\n{big}"));
    }

    #[test]
    fn dialect_hooks_mutate_in_place_and_propagate_auth_required() {
        fn norm(u: &mut Value) {
            u["toolCallId"] = json!("normalized-id");
            u["rawOutput"] = json!("hook-output");
        }
        fn custom_name(u: &Value) -> Option<&str> {
            u.pointer("/_meta/tool").and_then(Value::as_str)
        }
        fn classify(method: &str, _params: &Value) -> NotificationAction {
            if method == "x/auth" {
                NotificationAction::FailureNotice {
                    message: "sign in".into(),
                    auth_required: true,
                }
            } else {
                NotificationAction::Default
            }
        }
        let spec = AcpSpec {
            hooks: AcpHooks {
                normalize_tool_update: Some(norm),
                tool_name: Some(custom_name),
                classify_notification: Some(classify),
                ..AcpHooks::NONE
            },
            ..AcpSpec::base(AcpProvider::Antigravity)
        };

        let mut notice = json!({ "jsonrpc": "2.0", "method": "x/auth", "params": {} });
        let Read::Events(ev) = read_with_spec(&spec, &session(), "r1", 1, None, &mut notice) else {
            panic!("expected events");
        };
        assert_eq!(ev[0].kind, EventKind::Error);
        assert_eq!(ev[0].payload["auth_required"], true);

        let mut tc = json!({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "update": {
                    "sessionUpdate": "tool_call",
                    "toolCallId": "raw-id",
                    "status": "completed",
                    "_meta": { "tool": "CustomBash" }
                }
            }
        });
        let Read::Events(ev) = read_with_spec(&spec, &session(), "r1", 2, None, &mut tc) else {
            panic!("expected events");
        };
        assert_eq!(ev.len(), 2);
        assert_eq!(ev[0].payload["tool_use_id"], "normalized-id");
        assert_eq!(ev[0].payload["tool_name"], "CustomBash");
        assert_eq!(ev[1].payload["aggregated_output"], "hook-output");
    }

    #[test]
    fn grouped_thought_level_selects_longest_leaf_count() {
        let opts = json!([
            { "category": "thought_level", "currentValue": "on", "options": [{ "value": "off" }, { "value": "on" }] },
            { "category": "thought_level", "currentValue": "high", "options": [
                { "group": "std", "options": [{ "value": "low" }, { "value": "medium" }, { "value": "high" }] }
            ]}
        ]);
        assert_eq!(settings(&opts), Some(json!({ "effort": "high" })));
    }

    #[test]
    fn every_provider_fixture_replays_cleanly_through_map() {
        let fixtures_dir =
            std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../fixtures/acp");
        for &provider in AcpProvider::ALL {
            let wire = provider.wire_name();
            let path = fixtures_dir.join(format!("{wire}.jsonl"));
            let raw = std::fs::read_to_string(&path).unwrap_or_else(|e| {
                panic!("missing ACP transcript fixture {}: {e}", path.display())
            });
            let mut saw_settings = false;
            let mut saw_tool_call = false;
            let mut saw_tool_result = false;
            let mut saw_chunk = false;
            let mut saw_turn_complete = false;
            let mut saw_usage_used = None;
            let mut saw_usage_size = None;
            let mut tool_call_event = None;
            let mut tool_result_event = None;

            for (idx, line) in raw.lines().enumerate() {
                if line.trim().is_empty() {
                    continue;
                }
                let mut msg: Value = serde_json::from_str(line)
                    .unwrap_or_else(|e| panic!("{wire}.jsonl line {}: invalid JSON: {e}", idx + 1));
                if let Some(u) = usage_of(provider, &msg) {
                    if let Some(used) = u.used {
                        saw_usage_used = Some(used);
                    }
                    if let Some(size) = u.size {
                        saw_usage_size = Some(size);
                    }
                }
                match read(
                    provider,
                    &session(),
                    "run-1",
                    idx as u64,
                    Some("turn-1"),
                    &mut msg,
                ) {
                    Read::Chunk { text, .. } => {
                        assert!(!text.is_empty());
                        saw_chunk = true;
                    }
                    Read::Events(events) => {
                        for ev in events {
                            match ev.kind {
                                EventKind::Other(ref k) if k == ACP_SETTINGS => saw_settings = true,
                                EventKind::ToolCall => {
                                    saw_tool_call = true;
                                    tool_call_event = Some(ev.payload);
                                }
                                EventKind::ToolResult => {
                                    saw_tool_result = true;
                                    tool_result_event = Some(ev.payload);
                                }
                                EventKind::TurnComplete => saw_turn_complete = true,
                                _ => {}
                            }
                        }
                    }
                }
            }

            assert!(saw_settings, "{wire} fixture missing opening settings");
            assert!(saw_tool_call, "{wire} fixture missing ToolCall");
            assert!(saw_tool_result, "{wire} fixture missing ToolResult");
            assert!(saw_chunk, "{wire} fixture missing text chunk");
            assert!(saw_turn_complete, "{wire} fixture missing TurnComplete");

            let tc = tool_call_event.expect("tool call");
            let tr = tool_result_event.expect("tool result");
            match provider {
                AcpProvider::Antigravity => {
                    assert_eq!(tr.get("exit_code"), None);
                    assert_eq!(tr["status"], "completed");
                    assert_eq!(
                        tr["aggregated_output"],
                        "[workspace]\nmembers = [\"protocol\"]"
                    );
                    assert_eq!((saw_usage_used, saw_usage_size), (Some(4200), Some(200000)));
                }
                AcpProvider::Copilot => {
                    assert_eq!(tr["exit_code"], 0);
                    assert_eq!(tr["status"], "completed");
                    assert_eq!(tr["aggregated_output"], "test result: ok. 12 passed");
                }
                AcpProvider::Grok => {
                    assert_eq!(tc["tool_name"], "shell_exec");
                    assert_eq!(tr["exit_code"], 0);
                    assert_eq!(tr["status"], "completed");
                    assert_eq!(tr["aggregated_output"], "Finished dev profile");
                    assert_eq!(
                        (saw_usage_used, saw_usage_size),
                        (Some(15_400), Some(500_000))
                    );
                }
                // A real opencode 1.19.6 read (Track 1 gate, 2026-12-02, rig paths cut).
                AcpProvider::OpenCode => {
                    assert_eq!(tc["kind"], "read");
                    assert_eq!(tr.get("exit_code"), None);
                    assert_eq!(tr["status"], "completed");
                    assert_eq!(tr["aggregated_output"], "This is fx/a.txt. TODO: check a.");
                }
                AcpProvider::Omp => {
                    assert_eq!(tr["exit_code"], 0);
                    assert_eq!(tr["status"], "completed");
                    assert_eq!(tr["aggregated_output"], "0 warnings");
                }
                AcpProvider::Hermes => {
                    assert_eq!(tc["tool_name"], "terminal");
                    assert_eq!(tc["tool_input"], json!({ "command": "ls -la" }));
                    assert_eq!(tr["exit_code"], 0);
                    assert_eq!(tr["status"], "completed");
                    assert_eq!(tr["aggregated_output"], "Cargo.toml\nsrc");
                }
                AcpProvider::QwenCode => {
                    assert_eq!(tc["tool_name"], "run_shell_command");
                    // Fixture carries a non-empty preparing placeholder; `normalize_tool_update`
                    // must strip it so `tool_input` becomes empty `{}`.
                    assert_eq!(tc["tool_input"], json!({}));
                    assert_eq!(tr["exit_code"], 0);
                    assert_eq!(tr["status"], "completed");
                    assert_eq!(tr["aggregated_output"], "4 passed");
                }
            }
        }
    }

    /// An Antigravity run's lines, as agy sends them.
    mod agy {
        use super::super::*;
        /// Antigravity's dialect, as ccd reads an agy run.
        fn read<'a>(
            session: &SessionKey,
            run: &str,
            seq: u64,
            turn: Option<&str>,
            message: &'a Value,
        ) -> Read<'a> {
            read_normalized(
                AcpProvider::Antigravity.spec(),
                session,
                run,
                seq,
                turn,
                message,
            )
        }

        use crate::event::{EventKind, PendingEvent, Source};
        use serde_json::json;

        fn session() -> SessionKey {
            SessionKey::new("01RUN", "01RUN")
        }

        fn update(update: Value) -> Value {
            json!({"jsonrpc": "2.0", "method": "session/update",
                   "params": {"sessionId": "sess-1", "update": update}})
        }

        fn events(read: Read) -> Vec<PendingEvent> {
            match read {
                Read::Events(events) => events,
                Read::Chunk { .. } => panic!("a chunk, not events"),
            }
        }

        #[test]
        fn the_agents_words_and_thoughts_are_chunks() {
            let words = update(json!({"sessionUpdate": "agent_message_chunk",
                                      "content": {"type": "text", "text": "Hel"}}));
            assert!(matches!(read(&session(), "c-start", 3, None, &words),
                Read::Chunk { thought: false, text } if text == "Hel"));
            let thought = update(json!({"sessionUpdate": "agent_thought_chunk",
                                        "content": {"type": "text", "text": "hmm"}}));
            assert!(matches!(read(&session(), "c-start", 4, None, &thought),
                Read::Chunk { thought: true, text } if text == "hmm"));
            let joined = joined(&session(), "c-start", false, "Hello", 3, Some("c-say"));
            assert_eq!(joined.kind, EventKind::AgentMessage);
            assert_eq!(joined.payload, json!({"text": "Hello"}));
            assert_eq!(joined.source, Source::Acp);
            assert_eq!(joined.source_event_id.as_deref(), Some("c-start/text/3"));
            assert_eq!(joined.turn_id.as_deref(), Some("c-say"));
            assert_eq!(
                super::joined(&session(), "c-start", true, "hmm", 4, None).kind,
                EventKind::Reasoning
            );
        }

        #[test]
        fn a_tool_call_and_its_result_are_filed_as_a_hooks_are() {
            let call = update(json!({"sessionUpdate": "tool_call", "toolCallId": "call_1",
                "title": "cat NOTE.txt", "kind": "read", "status": "pending",
                "rawInput": {"command": "cat NOTE.txt"}}));
            let filed = events(read(&session(), "c-start", 5, None, &call));
            assert_eq!(filed.len(), 1);
            assert_eq!(filed[0].kind, EventKind::ToolCall);
            assert_eq!(
                filed[0].payload,
                json!({"tool_use_id": "call_1", "tool_name": "Read", "kind": "read",
                       "tool_input": {"command": "cat NOTE.txt"}})
            );
            assert_eq!(
                filed[0].source_event_id.as_deref(),
                Some("c-start/tool_call/call_1")
            );
            // Still running: nothing yet.
            let running = update(json!({"sessionUpdate": "tool_call_update",
                                        "toolCallId": "call_1", "status": "in_progress"}));
            assert!(events(read(&session(), "c-start", 6, None, &running)).is_empty());
            let done = update(
                json!({"sessionUpdate": "tool_call_update", "toolCallId": "call_1",
                "status": "completed",
                "content": [{"type": "content", "content": {"type": "text", "text": "the word"}}]}),
            );
            let filed = events(read(&session(), "c-start", 7, None, &done));
            assert_eq!(filed[0].kind, EventKind::ToolResult);
            assert_eq!(
                filed[0].payload,
                json!({"tool_use_id": "call_1", "tool": "other", "status": "completed",
                       "aggregated_output": "the word"})
            );
            assert_eq!(
                filed[0].source_event_id.as_deref(),
                Some("c-start/tool_result/call_1")
            );
        }

        #[test]
        fn a_failed_tool_and_a_new_files_diff_keep_what_people_see() {
            let failed = update(
                json!({"sessionUpdate": "tool_call_update", "toolCallId": "call_2",
                "status": "failed", "kind": "execute",
                "content": [{"type": "content", "content": {"type": "text", "text": "exit 1"}}]}),
            );
            let filed = events(read(&session(), "c-start", 8, None, &failed));
            assert_eq!(filed[0].payload["status"], "failed");
            assert_eq!(filed[0].payload["tool"], "execute");
            assert_eq!(filed[0].payload["aggregated_output"], "exit 1");
            let written = update(json!({"sessionUpdate": "tool_call", "toolCallId": "call_3",
                "title": "Write a.txt", "kind": "edit", "status": "completed",
                "content": [{"type": "diff", "path": "/p/a.txt", "oldText": null, "newText": "hi"}]}));
            let filed = events(read(&session(), "c-start", 9, None, &written));
            assert_eq!(
                filed.len(),
                2,
                "a call that comes finished files its result too"
            );
            assert_eq!(filed[1].payload["aggregated_output"], "/p/a.txt\nhi");
            assert_eq!(filed[1].payload["tool_name"], "Edit", "named by its kind");
        }

        #[test]
        fn a_tool_is_named_by_its_kind_and_one_of_no_known_kind_by_its_title() {
            for (kind, name) in [
                ("execute", "Run"),
                ("read", "Read"),
                ("edit", "Edit"),
                ("delete", "Delete"),
                ("move", "Move"),
                ("search", "Search"),
                ("fetch", "Fetch"),
                ("think", "Think"),
            ] {
                let call = update(json!({"sessionUpdate": "tool_call", "toolCallId": "c",
                    "title": "ls -la", "kind": kind, "rawInput": {"command": "ls -la"}}));
                assert_eq!(
                    events(read(&session(), "c-start", 1, None, &call))[0].payload["tool_name"],
                    name
                );
            }
            for kind in [Some("other"), None] {
                let mut tool = json!({"sessionUpdate": "tool_call", "toolCallId": "c", "title": "Ask the docs"});
                if let Some(kind) = kind {
                    tool["kind"] = kind.into();
                }
                assert_eq!(
                    events(read(&session(), "c-start", 1, None, &update(tool)))[0].payload
                        ["tool_name"],
                    "Ask the docs"
                );
            }
        }

        #[test]
        fn the_prompts_reply_ends_the_turn_and_an_error_says_so() {
            let reply = json!({"jsonrpc": "2.0", "id": 3, "result": {"stopReason": "end_turn"}});
            let filed = events(read(&session(), "c-start", 10, Some("c-say"), &reply));
            assert_eq!(
                filed[0].turn_id.as_deref(),
                Some("c-say"),
                "its turn is the prompt's"
            );
            assert_eq!(filed[0].kind, EventKind::TurnComplete);
            assert_eq!(filed[0].payload, json!({"stop_reason": "end_turn"}));
            assert_eq!(filed[0].source_event_id.as_deref(), Some("c-start/turn/10"));
            let refused = json!({"jsonrpc": "2.0", "id": 4,
                                 "error": {"code": -32000, "message": "Authentication required"}});
            let filed = events(read(&session(), "c-start", 11, None, &refused));
            assert_eq!(filed[0].kind, EventKind::Error);
            assert_eq!(
                filed[0].payload,
                json!({"message": "Authentication required"})
            );
            assert_eq!(filed[1].kind, EventKind::TurnComplete);
            assert_eq!(
                filed[1].payload["failed"],
                json!({"message": "Authentication required"}),
                "the refused turn's end says it failed (run state 04)"
            );
            assert_eq!(filed[0].payload.get("failed"), None);
        }

        /// agy's settings as its `configOptions` give them (agy 1.5.15's shape, values cut down): the model family, the
        /// current model's thought levels and the mode, each with its `currentValue`, and one option of no category.
        fn options(model: &str, effort: &str, mode: &str) -> Value {
            json!([
                {"id": "model", "name": "Model", "category": "model", "type": "select", "currentValue": model,
                 "options": [{"value": "gemini-4-neon", "name": "Gemini 4 Neon"},
                             {"value": "gemini-3.8-flash", "name": "Gemini 3.8 Flash"}]},
                {"id": "thought_level", "name": "Thinking Level", "category": "thought_level", "type": "select",
                 "currentValue": effort, "options": [{"value": "low", "name": "Low"}, {"value": "high", "name": "High"}]},
                {"id": "mode", "name": "Mode", "category": "mode", "type": "select", "currentValue": mode,
                 "options": [{"value": "default", "name": "Default"}, {"value": "plan", "name": "Plan"}]},
                {"id": "other", "name": "Other", "type": "select", "currentValue": "x", "options": []}
            ])
        }

        #[test]
        fn the_sessions_opening_and_each_change_file_its_settings() {
            let settings = |filed: Vec<PendingEvent>| {
                assert_eq!(filed.len(), 1);
                assert_eq!(
                    filed[0].kind,
                    EventKind::Other(crate::facts::ACP_SETTINGS.into())
                );
                (
                    filed[0].source_event_id.clone().unwrap(),
                    filed[0].payload.clone(),
                )
            };
            let opening = json!({"jsonrpc": "2.0", "id": 2, "result": {"sessionId": "sess-1",
                "configOptions": options("gemini-4-neon", "high", "default")}});
            assert_eq!(
                settings(events(read(&session(), "c-start", 3, None, &opening))),
                (
                    "c-start/settings/3".to_string(),
                    json!({"model": "gemini-4-neon", "effort": "high", "mode": "default"})
                )
            );
            let changed = update(json!({"sessionUpdate": "config_option_update",
                "configOptions": options("gemini-3.8-flash", "low", "plan")}));
            assert_eq!(
                settings(events(read(
                    &session(),
                    "c-start",
                    7,
                    Some("c-say"),
                    &changed
                ))),
                (
                    "c-start/settings/7".to_string(),
                    json!({"model": "gemini-3.8-flash", "effort": "low", "mode": "plan"})
                )
            );
            let mode =
                update(json!({"sessionUpdate": "current_mode_update", "currentModeId": "plan"}));
            assert_eq!(
                settings(events(read(&session(), "c-start", 8, None, &mode))),
                ("c-start/settings/8".to_string(), json!({"mode": "plan"}))
            );
        }

        #[test]
        fn updates_the_timeline_does_not_draw_file_nothing() {
            for kind in ["plan", "available_commands_update", "usage_update"] {
                let message = update(json!({"sessionUpdate": kind}));
                assert!(
                    events(read(&session(), "c-start", 12, None, &message)).is_empty(),
                    "{kind}"
                );
            }
            let image = update(json!({"sessionUpdate": "agent_message_chunk",
                                      "content": {"type": "image", "data": "", "mimeType": "image/png"}}));
            assert!(events(read(&session(), "c-start", 13, None, &image)).is_empty());
        }

        /// agy's own read, as a real run sent it (Kit G's read capture, 2026-11-30, its rig paths cut): its call carries
        /// the kind and the file as `Path`, which reach the app as they came.
        #[test]
        fn an_agy_read_reaches_the_app_with_its_kind_and_its_file() {
            let call = update(
                json!({"args": {"EndLine": 5, "Path": "<rig>/NOTE.txt", "StartLine": 1}, "kind": "read",
                "locations": [{"path": "<rig>/NOTE.txt"}], "name": "read_file",
                "rawInput": {"EndLine": 5, "Path": "<rig>/NOTE.txt", "StartLine": 1}, "sessionUpdate": "tool_call",
                "status": "in_progress", "title": "File NOTE.txt", "toolCallId": "call_18324918747697730891"}),
            );
            let filed = events(read(&session(), "c-start", 5, None, &call));
            assert_eq!(filed.len(), 1);
            assert_eq!(filed[0].payload["kind"], "read");
            assert_eq!(filed[0].payload["tool_name"], "Read");
            assert_eq!(filed[0].payload["tool_input"]["Path"], "<rig>/NOTE.txt");
            let done = update(
                json!({"args": {"EndLine": 5, "Path": "<rig>/NOTE.txt", "StartLine": 1},
                "content": [{"content": {"text": "1: first line of the note", "type": "text"}, "type": "content"}],
                "kind": "read", "locations": [{"path": "<rig>/NOTE.txt"}], "name": "read_file",
                "rawInput": {"EndLine": 5, "Path": "<rig>/NOTE.txt", "StartLine": 1},
                "rawOutput": "1: first line of the note", "sessionUpdate": "tool_call_update", "status": "completed",
                "title": "File NOTE.txt", "toolCallId": "call_18324918747697730891"}),
            );
            let filed = events(read(&session(), "c-start", 6, None, &done));
            assert_eq!(filed[0].kind, EventKind::ToolResult);
            assert_eq!(filed[0].payload["tool"], "read");
            assert_eq!(filed[0].payload["status"], "completed");
        }
    }
}
