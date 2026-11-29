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

#[cfg(test)]
use serde_json::json;
use serde_json::{Map, Value};

use crate::event::{notice, sdk_event_id, EventKind, PendingEvent, SessionKey, Source};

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
    match message {
        Value::Object(obj) => map_impl(session, turn, ObjRef::Borrowed(obj)),
        _ => Mapped::default(),
    }
}

/// Owned twin of [`map`] that moves message subtrees (`message`, `content`,
/// `commands`, `usage`, `uuid`) instead of cloning them.
pub fn map_owned(session: &SessionKey, turn: Option<&str>, mut message: Value) -> Mapped {
    match &mut message {
        Value::Object(obj) => map_impl(session, turn, ObjRef::Owned(obj)),
        _ => Mapped::default(),
    }
}

enum ObjRef<'a> {
    Borrowed(&'a Map<String, Value>),
    Owned(&'a mut Map<String, Value>),
}

impl<'a> ObjRef<'a> {
    #[inline]
    fn as_map(&self) -> &Map<String, Value> {
        match self {
            ObjRef::Borrowed(m) => m,
            ObjRef::Owned(m) => m,
        }
    }

    #[inline]
    fn text(&self, key: &str) -> Option<&str> {
        self.as_map().get(key).and_then(Value::as_str)
    }

    #[inline]
    fn flag(&self, key: &str) -> bool {
        self.as_map().get(key).and_then(Value::as_bool) == Some(true)
    }

    fn take_or_clone(&mut self, key: &str) -> Option<Value> {
        match self {
            ObjRef::Borrowed(m) => m.get(key).cloned(),
            ObjRef::Owned(m) => m.remove(key),
        }
    }

    fn take_or_clone_str(&mut self, key: &str) -> Option<String> {
        match self {
            ObjRef::Borrowed(m) => m.get(key).and_then(Value::as_str).map(str::to_string),
            ObjRef::Owned(m) => {
                if matches!(m.get(key), Some(Value::String(_))) {
                    match m.remove(key) {
                        Some(Value::String(s)) => Some(s),
                        _ => unreachable!(),
                    }
                } else {
                    None
                }
            }
        }
    }

    fn pick(&mut self, keys: &[&str]) -> Map<String, Value> {
        let mut out = Map::new();
        for &key in keys {
            if let Some(val) = self.take_or_clone(key) {
                out.insert(key.to_string(), val);
            }
        }
        out
    }

    fn push_delivered(&mut self, signals: &mut Vec<Signal>) {
        match self {
            ObjRef::Borrowed(m) => {
                if let Some(arr) = m.get("user_message_uuids").and_then(Value::as_array) {
                    signals.reserve(arr.len());
                    for item in arr {
                        if let Some(uuid) = item.as_str() {
                            signals.push(Signal::Delivered {
                                uuid: uuid.to_string(),
                            });
                        }
                    }
                }
            }
            ObjRef::Owned(m) => {
                if matches!(m.get("user_message_uuids"), Some(Value::Array(_))) {
                    if let Some(Value::Array(arr)) = m.remove("user_message_uuids") {
                        signals.reserve(arr.len());
                        for item in arr {
                            if let Value::String(uuid) = item {
                                signals.push(Signal::Delivered { uuid });
                            }
                        }
                    }
                }
            }
        }
    }
}

#[inline]
fn make_event(
    session: &SessionKey,
    turn: Option<&str>,
    uuid: String,
    kind: EventKind,
    block: usize,
    payload: Value,
) -> PendingEvent {
    let id = sdk_event_id(&uuid, &kind, block);
    PendingEvent::new(session, kind, payload, Source::Sdk)
        .with_source_event_id(id)
        .with_turn_id(turn.map(str::to_string))
        .with_item_id(Some(uuid))
}

#[inline]
fn message_content_payload(content: Value) -> Value {
    let mut inner = Map::new();
    inner.insert("content".to_string(), content);
    let mut outer = Map::new();
    outer.insert("message".to_string(), Value::Object(inner));
    Value::Object(outer)
}

fn map_impl(session: &SessionKey, turn: Option<&str>, mut msg: ObjRef<'_>) -> Mapped {
    if !matches!(msg.as_map().get("uuid"), Some(Value::String(_))) {
        return Mapped::default();
    }
    if msg
        .as_map()
        .get("parent_tool_use_id")
        .is_some_and(|parent| !parent.is_null())
    {
        return Mapped::default();
    }

    let Some(msg_type) = msg.text("type") else {
        return Mapped::default();
    };

    match msg_type {
        "system" => match msg.text("subtype") {
            Some("init") => {
                let uuid = msg.take_or_clone_str("uuid").expect("checked string");
                let payload = Value::Object(msg.pick(&["model", "permissionMode"]));
                let mut signals = Vec::with_capacity(3);
                if let Some(id) = msg.take_or_clone_str("session_id") {
                    signals.push(Signal::SessionId { id });
                }
                if let Some(path) = msg.take_or_clone_str("cwd") {
                    signals.push(Signal::Cwd { path });
                }
                match &mut msg {
                    ObjRef::Borrowed(m) => {
                        if let Some(names) =
                            m.get("terminal_slash_commands").and_then(Value::as_array)
                        {
                            signals.push(Signal::ScreenOnly {
                                names: names
                                    .iter()
                                    .filter_map(Value::as_str)
                                    .map(str::to_string)
                                    .collect(),
                            });
                        }
                    }
                    ObjRef::Owned(m) => {
                        if matches!(m.get("terminal_slash_commands"), Some(Value::Array(_))) {
                            if let Some(Value::Array(arr)) = m.remove("terminal_slash_commands") {
                                signals.push(Signal::ScreenOnly {
                                    names: arr
                                        .into_iter()
                                        .filter_map(|v| match v {
                                            Value::String(s) => Some(s),
                                            _ => None,
                                        })
                                        .collect(),
                                });
                            }
                        }
                    }
                }
                Mapped {
                    events: vec![make_event(
                        session,
                        turn,
                        uuid,
                        EventKind::SessionStart,
                        0,
                        payload,
                    )],
                    signals,
                }
            }
            Some("commands_changed") => {
                let commands = match &mut msg {
                    ObjRef::Borrowed(m) => m.get("commands").and_then(Value::as_array).cloned(),
                    ObjRef::Owned(m) => {
                        if matches!(m.get("commands"), Some(Value::Array(_))) {
                            match m.remove("commands") {
                                Some(Value::Array(arr)) => Some(arr),
                                _ => unreachable!(),
                            }
                        } else {
                            None
                        }
                    }
                };
                match commands {
                    Some(commands) => Mapped {
                        events: Vec::new(),
                        signals: vec![Signal::Commands { commands }],
                    },
                    None => Mapped::default(),
                }
            }
            Some("local_command_output") => {
                let Some(content) = msg.text("content") else {
                    return Mapped::default();
                };
                const OPEN: &str = "<local-command-stdout>";
                const CLOSE: &str = "</local-command-stdout>";
                let mut wrapped = String::with_capacity(OPEN.len() + content.len() + CLOSE.len());
                wrapped.push_str(OPEN);
                wrapped.push_str(content);
                wrapped.push_str(CLOSE);
                let uuid = msg.take_or_clone_str("uuid").expect("checked string");
                Mapped {
                    events: vec![make_event(
                        session,
                        turn,
                        uuid,
                        EventKind::UserMessage,
                        0,
                        message_content_payload(Value::String(wrapped)),
                    )],
                    signals: Vec::new(),
                }
            }
            Some("status") if msg.as_map().contains_key("permissionMode") => {
                let uuid = msg.take_or_clone_str("uuid").expect("checked string");
                let payload = Value::Object(msg.pick(&["permissionMode"]));
                Mapped {
                    events: vec![make_event(
                        session,
                        turn,
                        uuid,
                        EventKind::Other("transcript_permission-mode".into()),
                        0,
                        payload,
                    )],
                    signals: Vec::new(),
                }
            }
            Some(subtype @ ("task_started" | "task_notification")) => {
                let ended = subtype == "task_notification";
                let Some(id) = msg.take_or_clone_str("task_id") else {
                    return Mapped::default();
                };
                let uuid = msg.take_or_clone_str("uuid").expect("checked string");
                let mut payload = Map::new();
                payload.insert("task_id".to_string(), Value::String(id));
                payload.insert("ended".to_string(), Value::Bool(ended));
                Mapped {
                    events: vec![make_event(
                        session,
                        turn,
                        uuid,
                        EventKind::Other(BACKGROUND_TASK.into()),
                        0,
                        Value::Object(payload),
                    )],
                    signals: Vec::new(),
                }
            }
            Some("compact_boundary") => {
                let uuid = msg.take_or_clone_str("uuid").expect("checked string");
                let mut payload = Map::new();
                payload.insert(
                    "notification_type".to_string(),
                    Value::String(notice::COMPACTED.to_string()),
                );
                payload.insert(
                    "message".to_string(),
                    Value::String("Conversation compacted".to_string()),
                );
                Mapped {
                    events: vec![make_event(
                        session,
                        turn,
                        uuid,
                        EventKind::Notification,
                        0,
                        Value::Object(payload),
                    )],
                    signals: Vec::new(),
                }
            }
            _ => Mapped::default(),
        },
        "assistant" => {
            let mut signals = Vec::new();
            msg.push_delivered(&mut signals);
            let uuid = msg.take_or_clone_str("uuid").expect("checked string");
            let event = if let Some(source) = msg.take_or_clone_str("local_command_source") {
                make_event(
                    session,
                    turn,
                    uuid,
                    EventKind::UserMessage,
                    0,
                    message_content_payload(Value::String(source)),
                )
            } else {
                // An API error's reply: the SDK names it by its `error`; a transcript-era claude flagged it.
                let is_api_error = msg.flag("isApiErrorMessage") || msg.text("error").is_some();
                let mut payload = Map::new();
                match &mut msg {
                    ObjRef::Borrowed(m) => {
                        if let Some(inner) = m.get("message") {
                            payload.insert(
                                "message".to_string(),
                                pick_borrowed(inner, &["model", "content"]),
                            );
                        }
                    }
                    ObjRef::Owned(m) => {
                        if let Some(mut inner) = m.remove("message") {
                            let picked = match &mut inner {
                                Value::Object(inner_map) => {
                                    let mut picked_map = Map::new();
                                    for key in ["model", "content"] {
                                        if let Some(v) = inner_map.remove(key) {
                                            picked_map.insert(key.to_string(), v);
                                        }
                                    }
                                    Value::Object(picked_map)
                                }
                                _ => Value::Object(Map::new()),
                            };
                            payload.insert("message".to_string(), picked);
                        }
                    }
                }
                if is_api_error {
                    payload.insert("isApiErrorMessage".to_string(), Value::Bool(true));
                }
                make_event(
                    session,
                    turn,
                    uuid,
                    EventKind::AgentMessage,
                    0,
                    Value::Object(payload),
                )
            };
            Mapped {
                events: vec![event],
                signals,
            }
        }
        "user" if msg.flag("isReplay") => {
            let uuid = msg.take_or_clone_str("uuid").expect("checked string");
            let command_out = match &mut msg {
                ObjRef::Borrowed(m) => m
                    .get("message")
                    .and_then(Value::as_object)
                    .and_then(|inner| inner.get("content"))
                    .and_then(Value::as_str)
                    .filter(|content| is_command_output(content))
                    .map(str::to_string),
                ObjRef::Owned(m) => m
                    .get_mut("message")
                    .and_then(Value::as_object_mut)
                    .and_then(|inner| {
                        let keep = inner
                            .get("content")
                            .and_then(Value::as_str)
                            .is_some_and(is_command_output);
                        if keep {
                            match inner.remove("content") {
                                Some(Value::String(s)) => Some(s),
                                _ => unreachable!(),
                            }
                        } else {
                            None
                        }
                    }),
            };
            let events = match command_out {
                Some(content) => vec![make_event(
                    session,
                    turn,
                    uuid.clone(),
                    EventKind::UserMessage,
                    0,
                    message_content_payload(Value::String(content)),
                )],
                None => Vec::new(),
            };
            Mapped {
                events,
                signals: vec![Signal::Delivered { uuid }],
            }
        }
        "user" => {
            let is_synthetic = msg.flag("isSynthetic");
            let kind = {
                let content = msg
                    .as_map()
                    .get("message")
                    .and_then(Value::as_object)
                    .and_then(|inner| inner.get("content"));
                let blocks = content.and_then(Value::as_array);
                if blocks.is_some_and(|blocks| blocks.iter().any(is_tool_result)) {
                    Some(EventKind::ToolResult)
                } else if !is_synthetic && blocks.is_some_and(|blocks| is_interrupt(blocks)) {
                    Some(EventKind::UserMessage)
                } else {
                    None
                }
            };
            let Some(kind) = kind else {
                return Mapped::default();
            };
            let content = match &mut msg {
                ObjRef::Borrowed(m) => m
                    .get("message")
                    .and_then(Value::as_object)
                    .and_then(|inner| inner.get("content"))
                    .cloned(),
                ObjRef::Owned(m) => m
                    .get_mut("message")
                    .and_then(Value::as_object_mut)
                    .and_then(|inner| inner.remove("content")),
            };
            let Some(content) = content else {
                return Mapped::default();
            };
            let uuid = msg.take_or_clone_str("uuid").expect("checked string");
            Mapped {
                events: vec![make_event(
                    session,
                    turn,
                    uuid,
                    kind,
                    0,
                    message_content_payload(content),
                )],
                signals: Vec::new(),
            }
        }
        "result" => {
            // Compute `failed` BEFORE `pick` removes `subtype`/`is_error` on the Owned path.
            let failed_val = failed(msg.as_map());
            let mut signals = Vec::new();
            msg.push_delivered(&mut signals);
            let uuid = msg.take_or_clone_str("uuid").expect("checked string");
            // A command's own turn (/compact, /clear, /effort) names its command in
            // `local_command`; claude's other ends, an agent turn's among them, carry none.
            let mut end = msg.pick(&["subtype", "is_error", "num_turns", "local_command"]);
            if let Some(failed) = failed_val {
                end.insert("failed".to_string(), failed);
            }
            let usage = Value::Object(msg.pick(&["usage", "total_cost_usd"]));
            let ts = crate::time::now_rfc3339();
            let turn_owned = turn.map(str::to_string);
            let id0 = sdk_event_id(&uuid, &EventKind::TurnComplete, 0);
            let id1 = sdk_event_id(&uuid, &EventKind::Usage, 1);
            let ev_end = PendingEvent::new_with_ts(
                session,
                ts.clone(),
                EventKind::TurnComplete,
                Value::Object(end),
                Source::Sdk,
            )
            .with_source_event_id(id0)
            .with_turn_id(turn_owned.clone())
            .with_item_id(Some(uuid.clone()));
            let ev_usage =
                PendingEvent::new_with_ts(session, ts, EventKind::Usage, usage, Source::Sdk)
                    .with_source_event_id(id1)
                    .with_turn_id(turn_owned)
                    .with_item_id(Some(uuid));
            Mapped {
                events: vec![ev_end, ev_usage],
                signals,
            }
        }
        "command_lifecycle" => {
            let Some(command_uuid) = msg.take_or_clone_str("command_uuid") else {
                return Mapped::default();
            };
            let Some(state) = msg.take_or_clone_str("state") else {
                return Mapped::default();
            };
            Mapped {
                events: Vec::new(),
                signals: vec![Signal::Lifecycle {
                    command_uuid,
                    state,
                }],
            }
        }
        "conversation_reset" => {
            let uuid = msg.take_or_clone_str("uuid").expect("checked string");
            let mut payload = Map::new();
            payload.insert(
                "notification_type".to_string(),
                Value::String(notice::CONVERSATION_CLEARED.to_string()),
            );
            payload.insert(
                "message".to_string(),
                Value::String("Conversation cleared".to_string()),
            );
            let signals = msg
                .take_or_clone_str("new_conversation_id")
                .map(|id| {
                    vec![Signal::Reset {
                        new_conversation_id: id,
                    }]
                })
                .unwrap_or_default();
            Mapped {
                events: vec![make_event(
                    session,
                    turn,
                    uuid,
                    EventKind::Notification,
                    0,
                    Value::Object(payload),
                )],
                signals,
            }
        }
        _ => Mapped::default(),
    }
}

/// How a `result` that failed says so ([`EventKind::TurnComplete`]'s `failed`): its HTTP status, when claude gave
/// one, and its words, its `result` or else its `errors`. None for a result that did not fail, for a turn the person
/// stopped (`aborted_streaming`, `aborted_tools`), and for an `error_during_execution` that names no reason, which may
/// be a stop.
fn failed(result: &Map<String, Value>) -> Option<Value> {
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
fn pick_borrowed(value: &Value, keys: &[&str]) -> Value {
    let mut out = Map::new();
    if let Some(map) = value.as_object() {
        for &key in keys {
            if let Some(field) = map.get(key) {
                out.insert(key.to_string(), field.clone());
            }
        }
    }
    Value::Object(out)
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
            assert_eq!(end(stopped).get("failed"), None, "{reason:?}");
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

    #[test]
    fn map_owned_matches_map_on_capture_and_edge_cases() {
        let mut turn = None::<String>;
        let mut all_msgs = messages();
        all_msgs.extend([
            json!({"type": "result", "subtype": "success", "uuid": "e1", "is_error": true,
                "api_error_status": 529, "terminal_reason": "api_error", "result": "Overloaded"}),
            json!({"type": "result", "subtype": "error_max_turns", "uuid": "e2", "is_error": true,
                "api_error_status": 500.5, "errors": ["", "second"]}),
            json!({"type": "result", "subtype": "error_max_turns", "uuid": "e3", "is_error": true,
                "api_error_status": -1, "errors": []}),
            json!({"type": "system", "subtype": "status", "uuid": "s1", "permissionMode": null}),
            json!({"type": "system", "subtype": "status", "uuid": "s2", "permissionMode": "plan"}),
            json!({"type": "assistant", "uuid": "a1", "message": null}),
            json!({"type": "assistant", "uuid": "a2", "error": "rate_limit"}),
            json!({"type": "assistant", "uuid": "a3",
                "local_command_source": "<local-command-stdout>ok</local-command-stdout>",
                "message": {"content": []}}),
            json!({"type": "user", "uuid": "u1", "isSynthetic": true,
                "message": {"content": [{"type": "tool_result", "tool_use_id": "t1", "content": "ok"}]}}),
            json!({"type": "user", "uuid": "u2", "isReplay": true,
                "message": {"content": "<local-command-stderr>err</local-command-stderr>"}}),
            json!({"type": "system", "subtype": "init"}),
            json!({"type": "command_lifecycle", "command_uuid": "c1", "state": "running"}),
            json!({"type": "conversation_reset", "uuid": "cr1", "new_conversation_id": "n1"}),
            json!("not an object"),
        ]);

        for message in all_msgs {
            if message["type"] == "system" && message["subtype"] == "init" {
                turn = message["uuid"].as_str().map(str::to_string);
            }
            let borrowed = map(&session(), turn.as_deref(), &message);
            let owned = map_owned(&session(), turn.as_deref(), message.clone());
            assert_eq!(
                wire(&owned.events),
                wire(&borrowed.events),
                "events for {message}"
            );
            assert_eq!(owned.signals, borrowed.signals, "signals for {message}");
        }
    }
}
