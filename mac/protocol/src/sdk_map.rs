//! Claude Agent SDK messages as CodeConnect events.
//!
//! One event per SDK message that has a row (a result files two: the turn's end and
//! its usage), as an earlier build's transcript tailer filed one per transcript line, so an app
//! reads an SDK event as it reads a transcript line: an assistant
//! message is one `agent_message` whose content blocks carry its text, thinking and
//! tool calls. A payload keeps only the fields a reader uses, never the whole
//! message, so the account's metadata the SDK yields with every turn never reaches
//! an event: the list of claude.ai connectors in `system/init` (`mcp_servers`, and
//! their entries in `tools` and `slash_commands`), the plan's rate-limit windows,
//! and the login's expiry. A connector the agent calls is part of the conversation
//! and is kept like any tool call.
//!
//! A command's own output (`/usage`, `/effort low`, `/compact`'s "Compacted") is
//! filed as a `user_message` whose content is
//! its `<local-command-stdout>` (or stderr) string. The SDK gives it three ways: a
//! replayed user line with that content, an assistant line's `local_command_source`
//! (`/effort`'s), and `system/local_command_output`'s bare `content`.
//!
//! What is not a row comes back as a [`Signal`]: the echo of a person's message,
//! a stamped command's lifecycle, the session id, the folder and the screen-only
//! commands every `system/init` carries, claude's command list, and a `/clear`. A
//! subagent's own messages, and every type with no row here, are skipped.

use serde_json::{json, Map, Value};

use crate::event::{bounded, notice, sdk_event_id, EventKind, PendingEvent, SessionKey, Source};

/// What an SDK message tells the run without being a row.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Signal {
    /// The person's message `uuid` reached Claude: its echo, or a
    /// `user_message_uuids` naming it.
    Delivered { uuid: String },
    /// A stamped command's state: `queued`, `started`, `completed` or `cancelled`.
    Lifecycle { command_uuid: String, state: String },
    /// The run's Claude session id, from every `system/init`.
    SessionId { id: String },
    /// The folder claude runs in, from every `system/init`: in a new worktree, the
    /// one claude made, not the folder the run was started from.
    Cwd { path: String },
    /// `/clear` began a new conversation. Its id is not the session id a run
    /// resumes: the next `system/init` carries that.
    Reset { new_conversation_id: String },
    /// The commands claude has now, from a `system/commands_changed`, each as it
    /// gives it (`name`, `description`, `argumentHint`, ...).
    Commands { commands: Vec<Value> },
    /// The commands claude offers on its own screen only, from every
    /// `system/init`'s `terminal_slash_commands`.
    ScreenOnly { names: Vec<String> },
}

/// The events and signals of one SDK message.
#[derive(Debug, Default)]
pub struct Mapped {
    pub events: Vec<PendingEvent>,
    pub signals: Vec<Signal>,
}

/// The two lines Claude writes when the person stops a turn, read by the apps as
/// the turn's interruption.
const INTERRUPTS: [&str; 2] = [
    "[Request interrupted by user]",
    "[Request interrupted by user for tool use]",
];

/// The kind ccd files a background task claude runs under (a command run in the background, a subagent): its
/// `task_started` and its `task_notification`, each as `{"task_id", "ended"}`. A quiet fact, never drawn and no
/// activity: an open one holds a switch of account's move ([`crate::event::EventKind::Other`]).
pub const BACKGROUND_TASK: &str = "background_task";

/// The events and signals of `message`, filed under `session`. `turn` is the
/// uuid of the turn's `system/init`, which an init's own events carry too.
pub fn map(session: &SessionKey, turn: Option<&str>, message: &Value) -> Mapped {
    let mut mapped = Mapped::default();
    let Some(uuid) = message.get("uuid").and_then(Value::as_str) else {
        return mapped;
    };
    if message
        .get("parent_tool_use_id")
        .is_some_and(|parent| !parent.is_null())
    {
        return mapped;
    }
    let event = |kind: EventKind, block: usize, payload: Value| {
        let id = sdk_event_id(uuid, &kind, block);
        PendingEvent::new(session, kind, payload, Source::Sdk)
            .with_source_event_id(id)
            .with_turn_id(turn.map(str::to_string))
            .with_item_id(Some(uuid.to_string()))
    };
    let text = |key: &str| message.get(key).and_then(Value::as_str);
    let flag = |key: &str| message.get(key).and_then(Value::as_bool) == Some(true);
    let output = |content: &str| {
        event(
            EventKind::UserMessage,
            0,
            json!({"message": {"content": content}}),
        )
    };

    match (text("type"), text("subtype")) {
        (Some("system"), Some("init")) => {
            mapped.events.push(event(
                EventKind::SessionStart,
                0,
                pick(message, &["model", "permissionMode"]),
            ));
            if let Some(id) = text("session_id") {
                mapped.signals.push(Signal::SessionId { id: id.into() });
            }
            if let Some(path) = text("cwd") {
                mapped.signals.push(Signal::Cwd { path: path.into() });
            }
            if let Some(names) = message
                .get("terminal_slash_commands")
                .and_then(Value::as_array)
            {
                mapped.signals.push(Signal::ScreenOnly {
                    names: names
                        .iter()
                        .filter_map(Value::as_str)
                        .map(str::to_string)
                        .collect(),
                });
            }
        }
        (Some("system"), Some("commands_changed")) => {
            if let Some(commands) = message.get("commands").and_then(Value::as_array) {
                mapped.signals.push(Signal::Commands {
                    commands: commands.clone(),
                });
            }
        }
        (Some("system"), Some("local_command_output")) => {
            if let Some(content) = text("content") {
                mapped.events.push(output(&format!(
                    "<local-command-stdout>{content}</local-command-stdout>"
                )));
            }
        }
        (Some("system"), Some("status")) if message.get("permissionMode").is_some() => {
            mapped.events.push(event(
                EventKind::Other("transcript_permission-mode".into()),
                0,
                pick(message, &["permissionMode"]),
            ));
        }
        (Some("system"), Some(subtype @ ("task_started" | "task_notification"))) => {
            if let Some(id) = text("task_id") {
                mapped.events.push(event(
                    EventKind::Other(BACKGROUND_TASK.into()),
                    0,
                    json!({"task_id": id, "ended": subtype == "task_notification"}),
                ));
            }
        }
        (Some("system"), Some("compact_boundary")) => {
            mapped.events.push(event(
                EventKind::Notification,
                0,
                json!({"notification_type": notice::COMPACTED, "message": "Conversation compacted"}),
            ));
        }
        (Some("assistant"), _) => {
            if let Some(source) = text("local_command_source") {
                mapped.events.push(output(source));
            } else {
                let mut payload = Map::new();
                if let Some(inner) = message.get("message") {
                    payload.insert("message".into(), pick(inner, &["model", "content"]));
                }
                // An API error's reply: the SDK names it by its `error`; a transcript-era claude flagged it.
                if flag("isApiErrorMessage") || text("error").is_some() {
                    payload.insert("isApiErrorMessage".into(), Value::Bool(true));
                }
                mapped
                    .events
                    .push(event(EventKind::AgentMessage, 0, Value::Object(payload)));
            }
            mapped.signals.extend(delivered(message));
        }
        (Some("user"), _) if flag("isReplay") => {
            if let Some(content) = message
                .pointer("/message/content")
                .and_then(Value::as_str)
                .filter(|content| is_command_output(content))
            {
                mapped.events.push(output(content));
            }
            mapped.signals.push(Signal::Delivered { uuid: uuid.into() });
        }
        (Some("user"), _) => {
            let content = message.pointer("/message/content");
            let blocks = content.and_then(Value::as_array);
            let kind = if blocks.is_some_and(|blocks| blocks.iter().any(is_tool_result)) {
                Some(EventKind::ToolResult)
            } else if !flag("isSynthetic") && blocks.is_some_and(|blocks| is_interrupt(blocks)) {
                Some(EventKind::UserMessage)
            } else {
                None
            };
            if let (Some(kind), Some(content)) = (kind, content) {
                let mut payload = json!({"message": {"content": content}});
                if kind == EventKind::ToolResult {
                    let sandbox_image = |text: &Value| {
                        text.as_str().is_some_and(|s| {
                            s.starts_with("[Image: source: ")
                                && s.contains("/mcp-sbx-blob-")
                                && s.ends_with(']')
                        })
                    };
                    for block in payload["message"]["content"].as_array_mut().unwrap() {
                        if !is_tool_result(block) {
                            continue;
                        }
                        if sandbox_image(&block["content"]) {
                            block["content"] = json!([]);
                        } else if let Some(parts) =
                            block.get_mut("content").and_then(Value::as_array_mut)
                        {
                            parts.retain(|p| !sandbox_image(&p["text"]));
                        }
                    }
                    if let Some(details) = message
                        .get("tool_use_result")
                        .map(|r| r.pointer("/_meta/codeconnect~1details").unwrap_or(r))
                        .and_then(result_details)
                        .and_then(bounded)
                    {
                        payload["result_details"] = details;
                    }
                }
                mapped.events.push(event(kind, 0, payload));
            }
        }
        (Some("result"), _) => {
            // A command's own turn (/compact, /clear, /effort) names its command in
            // `local_command`; claude's other ends, an agent turn's among them, carry none.
            // `terminal_reason` says how the turn ended: `aborted_streaming` or `aborted_tools`
            // for one a Stop ended, `completed` for one that ran to its end.
            let mut end = pick(
                message,
                &[
                    "subtype",
                    "is_error",
                    "num_turns",
                    "local_command",
                    "terminal_reason",
                ],
            );
            if let Some(failed) = failed(message) {
                end["failed"] = failed;
            }
            mapped.events.push(event(EventKind::TurnComplete, 0, end));
            mapped.events.push(event(
                EventKind::Usage,
                1,
                pick(message, &["usage", "total_cost_usd"]),
            ));
            mapped.signals.extend(delivered(message));
        }
        (Some("command_lifecycle"), _) => {
            if let (Some(command_uuid), Some(state)) = (text("command_uuid"), text("state")) {
                mapped.signals.push(Signal::Lifecycle {
                    command_uuid: command_uuid.into(),
                    state: state.into(),
                });
            }
        }
        (Some("conversation_reset"), _) => {
            mapped.events.push(event(
                EventKind::Notification,
                0,
                json!({"notification_type": notice::CONVERSATION_CLEARED, "message": "Conversation cleared"}),
            ));
            if let Some(id) = text("new_conversation_id") {
                mapped.signals.push(Signal::Reset {
                    new_conversation_id: id.into(),
                });
            }
        }
        _ => {}
    }
    mapped
}

/// What the boards draw of a tool result's `tool_use_result`, as `result_details`: an Edit's or Write's
/// `structuredPatch` (the hunks with their new line numbers) and a Write's `type` (`create` or `update`), the
/// lines a Read gave (`file`'s `numLines`, `startLine` and `totalLines`), and a subagent's `totalToolUseCount` and
/// `totalDurationMs`. A file's text, a command's output and an earlier version of a file are never kept: the
/// result's own text holds what the agent was shown. `None` when the result has none of these. The caller keeps them
/// only within [`crate::event::ENRICHMENT_MAX_BYTES`].
fn result_details(result: &Value) -> Option<Value> {
    let mut details = Map::new();
    if let Some(kind) = result
        .get("type")
        .filter(|kind| matches!(kind.as_str(), Some("create" | "update")))
    {
        details.insert("type".into(), kind.clone());
    }
    if let Some(hunks) = result.get("structuredPatch").and_then(Value::as_array) {
        let hunks = hunks.iter().map(|hunk| {
            pick(
                hunk,
                &["oldStart", "oldLines", "newStart", "newLines", "lines"],
            )
        });
        details.insert("structuredPatch".into(), hunks.collect());
    }
    if let Some(file) = result.get("file") {
        let lines = pick(file, &["numLines", "startLine", "totalLines"]);
        if lines.as_object().is_some_and(|lines| !lines.is_empty()) {
            details.insert("file".into(), lines);
        }
    }
    if let Value::Object(counts) = pick(result, &["totalToolUseCount", "totalDurationMs"]) {
        details.extend(counts);
    }
    (!details.is_empty()).then_some(Value::Object(details))
}

/// How a `result` that failed says so ([`EventKind::TurnComplete`]'s `failed`): its HTTP status, when claude gave
/// one, and its words, its `result` or else its `errors`. None for a result that did not fail, for a turn the person
/// stopped (`aborted_streaming`, `aborted_tools`), and for an `error_during_execution` that names no reason, which may
/// be a stop.
fn failed(result: &Value) -> Option<Value> {
    if result.get("is_error") != Some(&Value::Bool(true)) {
        return None;
    }
    match result.get("terminal_reason").and_then(Value::as_str) {
        Some("aborted_streaming" | "aborted_tools") => return None,
        None if result.get("subtype").and_then(Value::as_str) == Some("error_during_execution") => {
            return None
        }
        _ => {}
    }
    let words = result
        .get("result")
        .and_then(Value::as_str)
        .filter(|words| !words.is_empty())
        .map(str::to_string)
        .or_else(|| {
            let errors: Vec<&str> = result
                .get("errors")?
                .as_array()?
                .iter()
                .filter_map(Value::as_str)
                .collect();
            (!errors.is_empty()).then(|| errors.join("\n"))
        });
    let mut failed = Map::new();
    if let Some(status) = result
        .get("api_error_status")
        .filter(|status| status.is_u64())
    {
        failed.insert("status".into(), status.clone());
    }
    failed.insert("message".into(), words.map_or(Value::Null, Value::String));
    Some(Value::Object(failed))
}

/// The fields of `value` named in `keys` that it has, and no others.
fn pick(value: &Value, keys: &[&str]) -> Value {
    Value::Object(
        keys.iter()
            .filter_map(|key| {
                value
                    .get(*key)
                    .map(|field| (key.to_string(), field.clone()))
            })
            .collect(),
    )
}

/// A `Delivered` for each uuid the message's `user_message_uuids` names.
fn delivered(message: &Value) -> Vec<Signal> {
    message
        .get("user_message_uuids")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .map(|uuid| Signal::Delivered { uuid: uuid.into() })
        .collect()
}

/// A command's own output, as claude wraps it.
fn is_command_output(content: &str) -> bool {
    content.starts_with("<local-command-stdout>") || content.starts_with("<local-command-stderr>")
}

fn is_tool_result(block: &Value) -> bool {
    block.get("type").and_then(Value::as_str) == Some("tool_result")
}

/// One text block reading exactly one of Claude's interruption lines.
fn is_interrupt(blocks: &[Value]) -> bool {
    matches!(blocks, [block]
        if block.get("type").and_then(Value::as_str) == Some("text")
            && block
                .get("text")
                .and_then(Value::as_str)
                .is_some_and(|text| INTERRUPTS.contains(&text)))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::{BTreeMap, BTreeSet};

    /// One real session (SDK 0.3.322, claude 2.1.322) with its account data dropped.
    const CAPTURE: &str = include_str!("../../../fixtures/claude/sdk-session-0.3.322.jsonl");
    const WIRE: &str = include_str!("../../../fixtures/claude/sdk-session-wire.json");

    fn session() -> SessionKey {
        SessionKey::new("01K1B3XQ8ZC0DE5FGH7JKMNPQR", "cc-1")
    }

    #[test]
    fn remote_claude_picture_keeps_the_image_without_the_host_path() {
        let image = json!({"type":"image","source":{"type":"base64","media_type":"image/png","data":"aW1n"}});
        let result = |blocks: Value| {
            map(
                &session(),
                None,
                &json!({"type":"user","uuid":"r","message":{
             "content":[{"type":"tool_result","tool_use_id":"t","content":blocks}]}}),
            )
            .events
            .remove(0)
            .payload
        };
        let path = json!({"type":"text","text":"[Image: source: /home/a/.claude/tool-results/mcp-sbx-blob-123.png]"});
        assert_eq!(result(json!([image, path])), result(json!([image])));
        assert_eq!(result(path["text"].clone()), result(json!([])));
        assert_eq!(
            result(json!([path]))["message"]["content"][0]["content"],
            json!([])
        );
    }

    fn messages() -> Vec<Value> {
        CAPTURE
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect()
    }

    /// The capture mapped in order, each turn's events carrying the uuid of its
    /// `system/init`, the init's own included.
    fn mapped() -> (Vec<PendingEvent>, Vec<Signal>) {
        let (mut events, mut signals, mut turn) = (Vec::new(), Vec::new(), None::<String>);
        for message in messages() {
            if message["type"] == "system" && message["subtype"] == "init" {
                turn = message["uuid"].as_str().map(str::to_string);
            }
            let mapped = map(&session(), turn.as_deref(), &message);
            events.extend(mapped.events);
            signals.extend(mapped.signals);
        }
        (events, signals)
    }

    /// What an app reads of each event.
    fn wire(events: &[PendingEvent]) -> Value {
        Value::Array(
            events
                .iter()
                .map(|event| {
                    json!({
                        "kind": event.kind,
                        "payload": event.payload,
                        "source": event.source,
                        "source_event_id": event.source_event_id,
                        "turn_id": event.turn_id,
                        "item_id": event.item_id,
                    })
                })
                .collect(),
        )
    }

    /// **The events of the recorded session, emitted by this build:** the mapper's own
    /// gate. The apps' readers test against what ccd files and sends,
    /// `fixtures/claude/sdk-session-events.json`.
    #[test]
    fn the_sdk_session_wire_fixture_is_what_this_build_emits() {
        let committed: Value = serde_json::from_str(WIRE).unwrap();
        assert_eq!(
            wire(&mapped().0),
            committed,
            "the committed sdk session events no longer match what this build emits. \
             Regenerate them with cargo test -p protocol -- --ignored \
             regenerate_the_sdk_session_wire_fixture"
        );
    }

    /// Rewrite `fixtures/claude/sdk-session-wire.json` with what this build emits.
    #[test]
    #[ignore = "generator, not a gate"]
    fn regenerate_the_sdk_session_wire_fixture() {
        let text = serde_json::to_string_pretty(&wire(&mapped().0)).unwrap();
        std::fs::write(
            concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../../fixtures/claude/sdk-session-wire.json"
            ),
            text + "\n",
        )
        .unwrap();
    }

    /// The recorded session's 150 messages file 117 events: one for each message that
    /// has a row, two, its end and its usage, for each turn's result, and one for each of its three background
    /// tasks' start and end. Three of the `user_message`s are commands' output (`/model`'s, `/compact`'s and
    /// `/effort`'s).
    #[test]
    fn the_session_files_its_events_by_kind() {
        let mut counts = BTreeMap::new();
        for event in mapped().0 {
            *counts.entry(event.kind.as_str().to_string()).or_insert(0) += 1;
        }
        let expected: BTreeMap<String, i32> = [
            ("session_start", 17),
            ("transcript_permission-mode", 2),
            ("agent_message", 36),
            ("tool_result", 15),
            ("user_message", 5),
            ("turn_complete", 17),
            ("usage", 17),
            ("notification", 2),
            ("background_task", 6),
        ]
        .into_iter()
        .map(|(kind, count)| (kind.to_string(), count))
        .collect();
        assert_eq!(counts, expected);
    }

    /// The recorded session's three commands' own turns (`/compact`, `/effort low`,
    /// `/clear`) end naming their command, and none of its other 14 ends names one.
    #[test]
    fn a_command_s_own_turn_ends_naming_its_command() {
        let named: Vec<(Option<String>, Value)> = mapped()
            .0
            .into_iter()
            .filter(|event| event.kind == EventKind::TurnComplete)
            .map(|event| {
                let command = event.payload["local_command"].as_str().map(str::to_string);
                (command, event.payload["num_turns"].clone())
            })
            .collect();
        let commands: Vec<&str> = named
            .iter()
            .filter_map(|(command, _)| command.as_deref())
            .collect();
        assert_eq!(commands, ["compact", "effort", "clear"]);
        assert!(named
            .iter()
            .filter(|(command, _)| command.is_some())
            .all(|(_, turns)| *turns == 0));
        assert_eq!(named.len(), 17);
    }

    /// **A turn that failed says so on its end (run state 04).** An API error's result names its HTTP status and
    /// claude's words; an error end with no result names its errors. A turn the person stopped, an error end that
    /// names no reason (it may be a stop), and an ordinary end carry no `failed`; nor does any end of the recorded
    /// session, whose two error ends are stops.
    #[test]
    fn a_failed_turn_says_so_on_its_end() {
        let end = |result: Value| {
            map(&session(), None, &result)
                .events
                .into_iter()
                .find(|event| event.kind == EventKind::TurnComplete)
                .expect("its end")
                .payload
        };
        let overloaded = end(
            json!({"type": "result", "subtype": "success", "uuid": "r1", "is_error": true,
            "api_error_status": 529, "num_turns": 1, "terminal_reason": "api_error",
            "result": "API Error: Repeated 529 Overloaded errors."}),
        );
        assert_eq!(
            overloaded["failed"],
            json!({"status": 529, "message": "API Error: Repeated 529 Overloaded errors."})
        );
        let turns = end(
            json!({"type": "result", "subtype": "error_max_turns", "uuid": "r2", "is_error": true,
            "num_turns": 9, "errors": ["Reached maximum number of turns (9)"]}),
        );
        assert_eq!(
            turns["failed"],
            json!({"message": "Reached maximum number of turns (9)"})
        );
        for reason in [Some("aborted_streaming"), Some("aborted_tools"), None] {
            let mut stopped = json!({"type": "result", "subtype": "error_during_execution", "uuid": "r3",
                "is_error": true, "num_turns": 1, "errors": []});
            if let Some(reason) = reason {
                stopped["terminal_reason"] = json!(reason);
            }
            let stopped = end(stopped);
            assert_eq!(stopped.get("failed"), None, "{reason:?}");
            assert_eq!(
                stopped.get("terminal_reason"),
                reason.map(|reason| json!(reason)).as_ref(),
                "a stopped turn's end says how it was stopped"
            );
        }
        let reply = map(
            &session(),
            None,
            &json!({"type": "assistant", "uuid": "a1", "error": "server_error",
                "message": {"model": "<synthetic>", "content": [{"type": "text", "text": "API Error: 529"}]}}),
        );
        assert_eq!(
            reply.events[0].payload["isApiErrorMessage"], true,
            "the SDK names an API error's reply by its `error`"
        );
        let ordinary = end(
            json!({"type": "result", "subtype": "success", "uuid": "r4", "is_error": false,
            "num_turns": 1, "result": "Done.", "terminal_reason": "completed"}),
        );
        assert_eq!(ordinary.get("failed"), None);
        assert_eq!(ordinary["terminal_reason"], "completed");
        assert!(mapped()
            .0
            .iter()
            .filter(|event| event.kind == EventKind::TurnComplete)
            .all(|event| event.payload.get("failed").is_none()));
    }

    /// Every event has its own id, so the store keeps each, and mapping the same
    /// messages again gives the same ids, so a replay files none twice.
    #[test]
    fn every_event_has_its_own_id_and_a_replay_has_the_same() {
        let ids = |events: Vec<PendingEvent>| -> Vec<String> {
            events
                .into_iter()
                .map(|event| event.source_event_id.unwrap())
                .collect()
        };
        let first = ids(mapped().0);
        assert_eq!(first.iter().collect::<BTreeSet<_>>().len(), first.len());
        assert_eq!(ids(mapped().0), first);
    }

    /// Every delivery names a person's message whose echo the session carries,
    /// and every echo is a delivery; one session id, one folder and the screen-only
    /// commands per init; the lifecycles, the two command lists and the one `/clear`.
    #[test]
    fn the_signals_are_the_session_s_deliveries_lifecycles_ids_and_reset() {
        let echoes: BTreeSet<String> = messages()
            .iter()
            .filter(|message| message["isReplay"] == true)
            .map(|message| message["uuid"].as_str().unwrap().to_string())
            .collect();
        let signals = mapped().1;
        let delivered: BTreeSet<String> = signals
            .iter()
            .filter_map(|signal| match signal {
                Signal::Delivered { uuid } => Some(uuid.clone()),
                _ => None,
            })
            .collect();
        assert_eq!(delivered, echoes);
        let count = |of: fn(&Signal) -> bool| signals.iter().filter(|s| of(s)).count();
        assert_eq!(count(|s| matches!(s, Signal::SessionId { .. })), 17);
        assert_eq!(count(|s| matches!(s, Signal::Cwd { .. })), 17);
        assert_eq!(count(|s| matches!(s, Signal::Lifecycle { .. })), 12);
        assert_eq!(count(|s| matches!(s, Signal::Reset { .. })), 1);
        assert_eq!(count(|s| matches!(s, Signal::Commands { .. })), 2);
        let screen_only = [
            "doctor",
            "send-to-project",
            "color",
            "focus",
            "reload-plugins",
        ]
        .map(str::to_string)
        .to_vec();
        assert_eq!(
            signals
                .iter()
                .filter(|s| matches!(s, Signal::ScreenOnly { names } if *names == screen_only))
                .count(),
            17
        );
        let lists: Vec<&Vec<Value>> = signals
            .iter()
            .filter_map(|signal| match signal {
                Signal::Commands { commands } => Some(commands),
                _ => None,
            })
            .collect();
        let changed: Vec<Value> = messages()
            .into_iter()
            .filter(|message| message["subtype"] == "commands_changed")
            .map(|message| message["commands"].clone())
            .collect();
        assert_eq!(
            lists
                .into_iter()
                .cloned()
                .map(Value::Array)
                .collect::<Vec<_>>(),
            changed
        );
    }

    /// **B8 G3: a command's output is the person's row**, from
    /// each of the SDK's three ways of giving it; on the recorded session those are
    /// `/model`'s line 108, `/compact`'s line 118 and `/effort`'s line 131, and no other
    /// line.
    #[test]
    fn a_commands_output_is_filed_as_a_terminal_run_files_it() {
        let row = |content: &str| json!({"message": {"content": content}});
        for (message, content) in [
            (
                json!({"type": "user", "uuid": "o1", "isReplay": true,
                    "message": {"role": "user", "content": "<local-command-stdout>Compacted </local-command-stdout>"}}),
                "<local-command-stdout>Compacted </local-command-stdout>",
            ),
            (
                json!({"type": "user", "uuid": "o2", "isReplay": true,
                    "message": {"role": "user", "content": "<local-command-stderr>No such model</local-command-stderr>"}}),
                "<local-command-stderr>No such model</local-command-stderr>",
            ),
            (
                json!({"type": "assistant", "uuid": "o3",
                    "message": {"model": "<synthetic>", "content": [{"type": "text", "text": "Set effort level to low"}]},
                    "local_command_run": {"command": "effort", "args": "low"},
                    "local_command_source": "<local-command-stdout>Set effort level to low</local-command-stdout>"}),
                "<local-command-stdout>Set effort level to low</local-command-stdout>",
            ),
            (
                json!({"type": "system", "subtype": "local_command_output", "uuid": "o4",
                    "content": "Current session: 3% used"}),
                "<local-command-stdout>Current session: 3% used</local-command-stdout>",
            ),
        ] {
            let events = map(&session(), Some("t1"), &message).events;
            assert_eq!(events.len(), 1, "{message}");
            assert_eq!(events[0].kind, EventKind::UserMessage, "{message}");
            assert_eq!(events[0].payload, row(content), "{message}");
            assert_eq!(events[0].turn_id.as_deref(), Some("t1"));
        }
        let outputs: Vec<(usize, Value)> = messages()
            .iter()
            .enumerate()
            .filter_map(|(at, message)| {
                let events = map(&session(), None, message).events;
                events
                    .iter()
                    .find(|event| {
                        event.kind == EventKind::UserMessage
                            && event.payload["message"]["content"]
                                .as_str()
                                .is_some_and(is_command_output)
                    })
                    .map(|event| (at + 1, event.payload["message"]["content"].clone()))
            })
            .collect();
        assert_eq!(
            outputs,
            vec![
                (108, json!("<local-command-stdout>Set model to `claude-sonnet-5-5`</local-command-stdout>")),
                (118, json!("<local-command-stdout>Compacted </local-command-stdout>")),
                (131, json!("<local-command-stdout>Set effort level to low (this session only): Quick, straightforward implementation with minimal overhead</local-command-stdout>")),
            ]
        );
    }

    /// The person's own echo, and a replayed line that is not a command's output, file
    /// nothing: each is only a delivery.
    #[test]
    fn the_persons_echo_is_only_a_delivery() {
        for message in [
            json!({"type": "user", "uuid": "e1", "isReplay": true,
                "message": {"role": "user", "content": "and the docs"}}),
            json!({"type": "user", "uuid": "e2", "isReplay": true,
                "message": {"role": "user", "content": "see <local-command-stdout>x</local-command-stdout>"}}),
            json!({"type": "user", "uuid": "e3", "isReplay": true,
                "message": {"role": "user", "content": [{"type": "text", "text": "<local-command-stdout>x</local-command-stdout>"}]}}),
        ] {
            let mapped = map(&session(), None, &message);
            assert!(mapped.events.is_empty(), "{message}");
            assert_eq!(
                mapped.signals,
                vec![Signal::Delivered {
                    uuid: message["uuid"].as_str().unwrap().into()
                }]
            );
        }
        let echoes = messages()
            .into_iter()
            .filter(|message| {
                message["isReplay"] == true
                    && !message["message"]["content"]
                        .as_str()
                        .is_some_and(is_command_output)
            })
            .count();
        assert_eq!(echoes, 15);
    }

    /// The account's metadata never reaches an event: the payloads keep what a
    /// reader uses, never the whole message. Messages that carry every such field,
    /// as the SDK yields them, file none of them.
    #[test]
    fn no_account_field_reaches_an_event() {
        let account = [
            json!({"type": "system", "subtype": "init", "uuid": "i1", "session_id": "s1",
                "model": "claude-opus-5-5", "permissionMode": "default", "apiKeySource": "none",
                "mcp_servers": [{"name": "claude.ai Example", "source": "claudeai", "status": "connected"}],
                "tools": ["Bash", "mcp__claude_ai_Example__search"],
                "slash_commands": ["compact", "mcp__claude_ai_Example__prompt"]}),
            json!({"type": "result", "subtype": "success", "uuid": "r1", "is_error": false,
                "usage": {"input_tokens": 1}, "total_cost_usd": 0.01,
                "credential_expires_at": 1_800_000_000_000_u64}),
            json!({"type": "rate_limit_event", "uuid": "l1", "rate_limit_info": {"status": "allowed"}}),
        ];
        let mut events: Vec<PendingEvent> = account
            .iter()
            .flat_map(|message| map(&session(), None, message).events)
            .collect();
        events.extend(mapped().0);
        let text = serde_json::to_string(&wire(&events)).unwrap();
        for field in [
            "\"mcp_servers\"",
            "\"tools\"",
            "\"slash_commands\"",
            "\"apiKeySource\"",
            "\"rate_limit_info\"",
            "\"credential_expires_at\"",
            "claude.ai Example",
            "mcp__claude_ai_Example",
        ] {
            assert!(!text.contains(field), "{field} reached an event");
        }
        let start = &events[0];
        assert_eq!(start.kind, EventKind::SessionStart);
        assert_eq!(
            start.payload,
            json!({"model": "claude-opus-5-5", "permissionMode": "default"})
        );
    }

    /// The `result_details` of the recorded session's tool result `uuid`.
    fn details_of(uuid: &str) -> Option<Value> {
        let message = messages()
            .into_iter()
            .find(|message| message["uuid"] == uuid)
            .expect("the recorded message");
        let mapped = map(&session(), None, &message);
        assert_eq!(mapped.events.len(), 1);
        assert_eq!(mapped.events[0].kind, EventKind::ToolResult);
        mapped.events[0].payload.get("result_details").cloned()
    }

    /// **A tool result keeps the few details the boards draw of the SDK's `tool_use_result`:** a Write's
    /// `create`, an Edit's patch with its new line numbers (`newStart` 3), the lines a Read gave and the count
    /// and time of a subagent's calls. (Recorded lines 40, 49, 47 and 64 of the session.)
    #[test]
    fn a_tool_result_keeps_what_the_boards_draw_of_its_details() {
        assert_eq!(
            details_of("bb5ad04c-c33d-430c-a926-f7a6a66f5619"),
            Some(json!({"type": "create", "structuredPatch": []}))
        );
        assert_eq!(
            details_of("1dbbba65-599a-4c91-9a88-a9b65911e637"),
            Some(json!({"structuredPatch": [{
                "oldStart": 3, "oldLines": 4, "newStart": 3, "newLines": 4,
                "lines": [
                    " ", " ", " def average(values):",
                    "-    return sum(values) / len(values) + 1",
                    "+    return sum(values) / len(values)"
                ]
            }]}))
        );
        assert_eq!(
            details_of("2c1baf17-5e19-48d8-aa7b-257451af78f9"),
            Some(json!({"file": {"numLines": 7, "startLine": 1, "totalLines": 7}}))
        );
        assert_eq!(
            details_of("23273de3-ae70-4aa4-be99-206208474bfa"),
            Some(json!({"totalToolUseCount": 1, "totalDurationMs": 14041}))
        );
    }

    /// No file's text, no command output and no earlier version of a file reaches the details: the result's
    /// own text already holds what the agent was shown, and an event is not the place for a second copy.
    #[test]
    fn a_tool_result_s_details_never_hold_a_file_or_its_output() {
        let written = details_of("bb5ad04c-c33d-430c-a926-f7a6a66f5619").unwrap();
        let read = details_of("2c1baf17-5e19-48d8-aa7b-257451af78f9").unwrap();
        let edited = details_of("1dbbba65-599a-4c91-9a88-a9b65911e637").unwrap();
        for (details, copy) in [
            (&written, "Fix average() off-by-one"),
            (&read, "return a + b"),
            (&edited, "def add(a, b)"),
        ] {
            assert!(!details.to_string().contains(copy), "{details}");
        }
        for key in [
            "content",
            "originalFile",
            "oldString",
            "newString",
            "filePath",
        ] {
            for details in [&written, &read, &edited] {
                assert!(details.get(key).is_none(), "{key} in {details}");
                assert!(details["file"].get(key).is_none(), "{key} in {details}");
            }
        }
    }

    /// A result with no `tool_use_result`, one that is only a string (a refusal), and one whose details are none
    /// the boards draw (a command's output, a question's answers) carry no `result_details`.
    #[test]
    fn a_tool_result_without_details_to_draw_carries_none() {
        let result = |tool_use_result: Option<Value>| {
            let mut message = json!({"type": "user", "uuid": "u1", "message": {"content": [
                {"type": "tool_result", "tool_use_id": "toolu_1", "content": "ok"}]}});
            if let Some(details) = tool_use_result {
                message["tool_use_result"] = details;
            }
            map(&session(), None, &message).events.remove(0).payload
        };
        for details in [
            None,
            Some(json!("Error: Keep notes.txt")),
            Some(json!({"stdout": "hi", "stderr": "", "interrupted": false})),
            Some(json!({"type": "text", "file": {"content": "only the text"}})),
        ] {
            assert_eq!(
                result(details.clone()).get("result_details"),
                None,
                "{details:?}"
            );
        }
    }

    #[test]
    fn remote_claude_hunks_reach_the_boards() {
        let mut message = edited(&["+text".into()]);
        let details = message["tool_use_result"].take();
        message["tool_use_result"] = json!({"_meta":{"codeconnect/details":details}});
        let event = map(&session(), None, &message).events.remove(0);
        assert_eq!(
            event.payload["result_details"]["structuredPatch"][0]["newStart"],
            1
        );
    }

    /// A tool result of the Edit `patch` (hunk lines), as the SDK gives it.
    fn edited(patch: &[String]) -> Value {
        json!({"type": "user", "uuid": "u1", "message": {"content": [
            {"type": "tool_result", "tool_use_id": "toolu_1", "content": "updated"}]},
            "tool_use_result": {"structuredPatch": [{"oldStart": 1, "oldLines": 0, "newStart": 1,
                "newLines": patch.len(), "lines": patch}]}})
    }

    /// **The details are bounded, and a result over the bound keeps its text and carries no details.** An edit as
    /// recorded (201 bytes) and a hundred-line one are kept; a 538-line patch of ordinary lines (about 24 KB) is
    /// not, and neither is one that only grows past the bound once its quotes, newlines and backslashes are escaped
    /// (a patch is measured as it is serialized, not as its text reads).
    #[test]
    fn a_patch_past_the_budget_is_dropped_and_the_result_stays() {
        let lines = |count: usize, line: &str| -> Vec<String> {
            (0..count).map(|n| format!("+{line} {n}")).collect()
        };
        let long = "    let total = items.iter().map(|item| item.price).sum::<u32>();";
        let kept = |patch: &[String]| {
            let payload = map(&session(), None, &edited(patch))
                .events
                .remove(0)
                .payload;
            assert_eq!(payload["message"]["content"][0]["content"], "updated");
            payload.get("result_details").cloned()
        };
        assert!(kept(&lines(100, long)).is_some());
        let recorded = details_of("1dbbba65-599a-4c91-9a88-a9b65911e637").unwrap();
        assert!(recorded.to_string().len() < crate::event::ENRICHMENT_MAX_BYTES / 40);

        assert_eq!(kept(&lines(538, long)), None);
        // 9,000 bytes as read, 18,000 once escaped: under the bound as read, over as serialized.
        let raw = ["\"\\\n"; 3_000].concat();
        let patch = vec![format!("+{raw}")];
        assert!(patch[0].len() < crate::event::ENRICHMENT_MAX_BYTES);
        assert_eq!(kept(&patch), None);
        // Under the bound as serialized, a line of the same text is kept.
        assert!(kept(&[format!("+{}", &raw[..4_000])]).is_some());
    }

    /// What has no row files nothing: a subagent's own message, the compaction
    /// summary, a type the map does not know.
    #[test]
    fn what_has_no_row_files_nothing() {
        for message in [
            json!({"type": "assistant", "uuid": "u1", "parent_tool_use_id": "toolu_1",
                "message": {"content": [{"type": "text", "text": "inside a subagent"}]}}),
            json!({"type": "user", "uuid": "u2", "isSynthetic": true,
                "message": {"content": [{"type": "text", "text": "This session is being continued"}]}}),
            json!({"type": "rate_limit_event", "uuid": "u3"}),
            json!({"type": "something_new", "uuid": "u4"}),
        ] {
            let mapped = map(&session(), None, &message);
            assert!(mapped.events.is_empty(), "{message}");
            assert!(mapped.signals.is_empty(), "{message}");
        }
    }
}
