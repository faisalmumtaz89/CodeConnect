//! An Antigravity run's `agy acp` messages as timeline events (Agent Client Protocol).
//!
//! The agent host forwards each `session/update` notification and each `session/prompt`
//! reply whole ([`crate::host::FromHost::Acp`]). The agent's words and thoughts arrive as
//! chunks: [`read`] hands each back as a [`Read::Chunk`], and the link joins a run of them
//! into one event ([`joined`]) when something else arrives. Everything else is filed in
//! the shapes the apps already draw: a tool call and its result as a hook's are
//! (`tool_use_id`, `tool_name`, `tool_input`; the name its ACP kind's word), its result's outcome as `status` and
//! `aggregated_output`, and the prompt's reply as the turn's end. The session's settings, as its opening's reply
//! (which the host forwards too) and each `config_option_update` and `current_mode_update` name them, are filed as
//! the run's settings ([`ACP_SETTINGS`]). Updates the timeline does not draw (plans, commands, usage) file nothing; the
//! link keeps a turn's newest context ([`usage_of`]) and files it once at the turn's end ([`usage`]).
//!
//! Event ids are stable across a replay and unique to the host that sent them: each begins
//! with `run`, the uuid of the start that host was started with (a relaunch's is its own), as
//! a relaunched host numbers its lines from 1 again. A tool's id goes on with its
//! `toolCallId`; a turn's end and a joined text, with the host's sequence number of their line. Each event carries
//! its line's turn, the uuid of the command whose prompt was running, which is what an app
//! names to stop it.

use serde_json::{Map, Value};

use crate::event::{push_u64_dec, EventKind, PendingEvent, SessionKey, Source};
use crate::facts::ACP_SETTINGS;

/// What one forwarded message is.
#[derive(Debug)]
pub enum Read {
    /// A piece of the agent's reply, or of its thinking: joined with the pieces next to it.
    Chunk { thought: bool, text: String },
    /// The events the message files, none for one the timeline does not draw.
    Events(Vec<PendingEvent>),
}

/// Borrowed fast-path check for a text/thought streaming chunk (`agent_message_chunk`
/// or `agent_thought_chunk` with `content.type == "text"`), avoiding a per-chunk
/// `String` allocation when callers append directly into a coalescing buffer.
pub fn read_chunk(message: &Value) -> Option<(bool, &str)> {
    let obj = message.as_object()?;
    if obj.get("method").and_then(Value::as_str) != Some("session/update") {
        return None;
    }
    let update = obj
        .get("params")
        .and_then(Value::as_object)?
        .get("update")
        .and_then(Value::as_object)?;
    let thought = match update.get("sessionUpdate").and_then(Value::as_str)? {
        "agent_message_chunk" => false,
        "agent_thought_chunk" => true,
        _ => return None,
    };
    let content = update.get("content").and_then(Value::as_object)?;
    if content.get("type").and_then(Value::as_str) != Some("text") {
        return None;
    }
    Some((thought, content.get("text").and_then(Value::as_str)?))
}

/// What `message`, the line `seq` of the host started as `run`, of the turn `turn`, is.
pub fn read(
    session: &SessionKey,
    run: &str,
    seq: u64,
    turn: Option<&str>,
    message: &Value,
) -> Read {
    match message {
        Value::Object(obj) => read_impl(session, run, seq, turn, ObjRef::Borrowed(obj)),
        _ => Read::Events(Vec::new()),
    }
}

/// Owned twin of [`read`] that moves `rawInput` and chunk text instead of cloning.
pub fn read_owned(
    session: &SessionKey,
    run: &str,
    seq: u64,
    turn: Option<&str>,
    mut message: Value,
) -> Read {
    match &mut message {
        Value::Object(obj) => read_impl(session, run, seq, turn, ObjRef::Owned(obj)),
        _ => Read::Events(Vec::new()),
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

    fn take_or_clone(&mut self, key: &str) -> Option<Value> {
        match self {
            ObjRef::Borrowed(m) => m.get(key).cloned(),
            ObjRef::Owned(m) => m.remove(key),
        }
    }
}

fn acp_id_str(run: &str, segment: &str, tail: &str) -> String {
    let mut out = String::with_capacity(run.len() + segment.len() + tail.len() + 2);
    out.push_str(run);
    out.push('/');
    out.push_str(segment);
    out.push('/');
    out.push_str(tail);
    out
}

fn acp_id_seq(run: &str, segment: &str, seq: u64) -> String {
    let mut out = String::with_capacity(run.len() + segment.len() + 12);
    out.push_str(run);
    out.push('/');
    out.push_str(segment);
    out.push('/');
    push_u64_dec(&mut out, seq);
    out
}

fn read_impl(
    session: &SessionKey,
    run: &str,
    seq: u64,
    turn: Option<&str>,
    mut msg: ObjRef<'_>,
) -> Read {
    let event = |kind: EventKind, id: String, payload: Value| {
        PendingEvent::new(session, kind, payload, Source::Acp)
            .with_source_event_id(id)
            .with_turn_id(turn.map(str::to_string))
    };

    if msg.as_map().get("method").and_then(Value::as_str) == Some("session/update") {
        let mut update = match &mut msg {
            ObjRef::Borrowed(m) => match m
                .get("params")
                .and_then(Value::as_object)
                .and_then(|p| p.get("update"))
                .and_then(Value::as_object)
            {
                Some(u) => ObjRef::Borrowed(u),
                None => return Read::Events(Vec::new()),
            },
            ObjRef::Owned(m) => match m
                .get_mut("params")
                .and_then(Value::as_object_mut)
                .and_then(|p| p.get_mut("update"))
                .and_then(Value::as_object_mut)
            {
                Some(u) => ObjRef::Owned(u),
                None => return Read::Events(Vec::new()),
            },
        };

        let Some(kind) = update.as_map().get("sessionUpdate").and_then(Value::as_str) else {
            return Read::Events(Vec::new());
        };

        return match kind {
            "agent_message_chunk" | "agent_thought_chunk" => {
                let thought = kind == "agent_thought_chunk";
                match &mut update {
                    ObjRef::Borrowed(u) => {
                        let Some(content) = u.get("content").and_then(Value::as_object) else {
                            return Read::Events(Vec::new());
                        };
                        if content.get("type").and_then(Value::as_str) == Some("text") {
                            if let Some(words) = content.get("text").and_then(Value::as_str) {
                                return Read::Chunk {
                                    thought,
                                    text: words.to_string(),
                                };
                            }
                        }
                        Read::Events(Vec::new())
                    }
                    ObjRef::Owned(u) => {
                        let Some(content) = u.get_mut("content").and_then(Value::as_object_mut)
                        else {
                            return Read::Events(Vec::new());
                        };
                        if content.get("type").and_then(Value::as_str) == Some("text")
                            && matches!(content.get("text"), Some(Value::String(_)))
                        {
                            if let Some(Value::String(text)) = content.remove("text") {
                                return Read::Chunk { thought, text };
                            }
                        }
                        Read::Events(Vec::new())
                    }
                }
            }
            "tool_call" => {
                let call = update
                    .as_map()
                    .get("toolCallId")
                    .and_then(Value::as_str)
                    .unwrap_or_default()
                    .to_string();
                let kind_str = update.as_map().get("kind").and_then(Value::as_str);
                let resolved_name = tool_name_from(update.as_map(), kind_str).map(str::to_string);
                let finished = matches!(
                    update.as_map().get("status").and_then(Value::as_str),
                    Some("completed" | "failed")
                );
                // When finished, BOTH ToolCall and ToolResult carry `rawInput`.
                let result_payload = if finished {
                    result_with(
                        update.as_map(),
                        &call,
                        kind_str,
                        resolved_name.as_deref(),
                        update.as_map().get("rawInput").cloned(),
                    )
                } else {
                    None
                };
                let tool_input = update
                    .take_or_clone("rawInput")
                    .unwrap_or_else(|| Value::Object(Map::new()));
                let mut call_payload = Map::new();
                call_payload.insert("tool_use_id".to_string(), Value::String(call.clone()));
                call_payload.insert(
                    "tool_name".to_string(),
                    Value::String(resolved_name.unwrap_or_else(|| "tool".to_string())),
                );
                call_payload.insert("tool_input".to_string(), tool_input);

                if let Some(res_payload) = result_payload {
                    let ts = crate::time::now_rfc3339();
                    let turn_owned = turn.map(str::to_string);
                    let ev_call = PendingEvent::new_with_ts(
                        session,
                        ts.clone(),
                        EventKind::ToolCall,
                        Value::Object(call_payload),
                        Source::Acp,
                    )
                    .with_source_event_id(acp_id_str(run, "tool_call", &call))
                    .with_turn_id(turn_owned.clone());
                    let ev_res = PendingEvent::new_with_ts(
                        session,
                        ts,
                        EventKind::ToolResult,
                        res_payload,
                        Source::Acp,
                    )
                    .with_source_event_id(acp_id_str(run, "tool_result", &call))
                    .with_turn_id(turn_owned);
                    Read::Events(vec![ev_call, ev_res])
                } else {
                    Read::Events(vec![event(
                        EventKind::ToolCall,
                        acp_id_str(run, "tool_call", &call),
                        Value::Object(call_payload),
                    )])
                }
            }
            "config_option_update" => Read::Events(
                update
                    .as_map()
                    .get("configOptions")
                    .and_then(settings)
                    .map(|payload| {
                        vec![event(
                            EventKind::Other(ACP_SETTINGS.into()),
                            acp_id_seq(run, "settings", seq),
                            payload,
                        )]
                    })
                    .unwrap_or_default(),
            ),
            "current_mode_update" => Read::Events(
                update
                    .as_map()
                    .get("currentModeId")
                    .and_then(Value::as_str)
                    .map(|mode| {
                        let mut payload = Map::new();
                        payload.insert("mode".to_string(), Value::String(mode.to_string()));
                        vec![event(
                            EventKind::Other(ACP_SETTINGS.into()),
                            acp_id_seq(run, "settings", seq),
                            Value::Object(payload),
                        )]
                    })
                    .unwrap_or_default(),
            ),
            "tool_call_update" => {
                let status = update.as_map().get("status").and_then(Value::as_str);
                if !matches!(status, Some("completed" | "failed")) {
                    return Read::Events(Vec::new());
                }
                let call = update
                    .as_map()
                    .get("toolCallId")
                    .and_then(Value::as_str)
                    .unwrap_or_default()
                    .to_string();
                let raw_input = update.take_or_clone("rawInput");
                let u_map = update.as_map();
                let kind_str = u_map.get("kind").and_then(Value::as_str);
                let resolved_name = tool_name_from(u_map, kind_str);
                Read::Events(
                    result_with(u_map, &call, kind_str, resolved_name, raw_input)
                        .map(|payload| {
                            vec![event(
                                EventKind::ToolResult,
                                acp_id_str(run, "tool_result", &call),
                                payload,
                            )]
                        })
                        .unwrap_or_default(),
                )
            }
            _ => Read::Events(Vec::new()),
        };
    }

    // The reply to the session's opening (`session/new`, `session/resume`), which the host forwards: its settings.
    if let Some(res_obj) = msg.as_map().get("result").and_then(Value::as_object) {
        if let Some(payload) = res_obj.get("configOptions").and_then(settings) {
            return Read::Events(vec![event(
                EventKind::Other(ACP_SETTINGS.into()),
                acp_id_seq(run, "settings", seq),
                payload,
            )]);
        }
        if let Some(reason) = res_obj.get("stopReason").and_then(Value::as_str) {
            let mut payload = Map::new();
            payload.insert("stop_reason".to_string(), Value::String(reason.to_string()));
            return Read::Events(vec![event(
                EventKind::TurnComplete,
                acp_id_seq(run, "turn", seq),
                Value::Object(payload),
            )]);
        }
    }
    if let Some(error) = msg.as_map().get("error") {
        let raw_msg = error.get("message").and_then(Value::as_str);
        let words = raw_msg.unwrap_or("the agent refused the prompt");
        let mut err_payload = Map::new();
        err_payload.insert("message".to_string(), Value::String(words.to_string()));

        let mut failed_obj = Map::new();
        failed_obj.insert(
            "message".to_string(),
            raw_msg.map_or(Value::Null, |s| Value::String(s.to_string())),
        );
        let mut end_payload = Map::new();
        end_payload.insert(
            "stop_reason".to_string(),
            Value::String("error".to_string()),
        );
        end_payload.insert("failed".to_string(), Value::Object(failed_obj));

        let ts = crate::time::now_rfc3339();
        let turn_owned = turn.map(str::to_string);
        let ev_err = PendingEvent::new_with_ts(
            session,
            ts.clone(),
            EventKind::Error,
            Value::Object(err_payload),
            Source::Acp,
        )
        .with_source_event_id(acp_id_seq(run, "error", seq))
        .with_turn_id(turn_owned.clone());
        let ev_end = PendingEvent::new_with_ts(
            session,
            ts,
            EventKind::TurnComplete,
            Value::Object(end_payload),
            Source::Acp,
        )
        .with_source_event_id(acp_id_seq(run, "turn", seq))
        .with_turn_id(turn_owned);
        return Read::Events(vec![ev_err, ev_end]);
    }
    Read::Events(Vec::new())
}

/// The context a `usage_update` reports: the tokens in use and the window's size. None for any other message.
pub fn usage_of(message: &Value) -> Option<(u64, u64)> {
    let update = message
        .as_object()?
        .get("params")?
        .as_object()?
        .get("update")?
        .as_object()?;
    if update.get("sessionUpdate").and_then(Value::as_str) != Some("usage_update") {
        return None;
    }
    Some((update.get("used")?.as_u64()?, update.get("size")?.as_u64()?))
}

/// The `usage` event of the turn that ends at the line `seq` of the host started as `run`: its newest context, in the
/// keys a Claude or Codex turn's usage has (`last.totalTokens`, `modelContextWindow`), filed once at the turn's end.
pub fn usage(
    session: &SessionKey,
    run: &str,
    seq: u64,
    turn: Option<&str>,
    used: u64,
    size: u64,
) -> PendingEvent {
    let mut last = Map::new();
    last.insert("totalTokens".to_string(), Value::from(used));
    let mut payload = Map::new();
    payload.insert("last".to_string(), Value::Object(last));
    payload.insert("modelContextWindow".to_string(), Value::from(size));
    PendingEvent::new(
        session,
        EventKind::Usage,
        Value::Object(payload),
        Source::Acp,
    )
    .with_source_event_id(acp_id_seq(run, "usage", seq))
    .with_turn_id(turn.map(str::to_string))
}

/// The settings agy's `configOptions` say are current, as the run's settings are filed ([`ACP_SETTINGS`]): each
/// option's `currentValue` by its category (`model`, `thought_level` as `effort`, `mode`). None when they name none.
fn settings(options: &Value) -> Option<Value> {
    let mut current = Map::new();
    for option in options.as_array()? {
        let Some(obj) = option.as_object() else {
            continue;
        };
        let Some(key) = obj
            .get("category")
            .and_then(Value::as_str)
            .and_then(|cat| match cat {
                "model" => Some("model"),
                "thought_level" => Some("effort"),
                "mode" => Some("mode"),
                _ => None,
            })
        else {
            continue;
        };
        if let Some(val) = obj.get("currentValue").and_then(Value::as_str) {
            current.insert(key.to_string(), Value::String(val.to_string()));
        }
    }
    (!current.is_empty()).then_some(Value::Object(current))
}

/// The run of chunks that began at the line `first` of the host started as `run`, of the turn
/// `turn`, as one event.
pub fn joined(
    session: &SessionKey,
    run: &str,
    thought: bool,
    text: impl Into<String>,
    first: u64,
    turn: Option<&str>,
) -> PendingEvent {
    joined_inner(session, run, thought, text.into(), first, turn)
}

fn joined_inner(
    session: &SessionKey,
    run: &str,
    thought: bool,
    text: String,
    first: u64,
    turn: Option<&str>,
) -> PendingEvent {
    let kind = if thought {
        EventKind::Reasoning
    } else {
        EventKind::AgentMessage
    };
    let mut payload = Map::new();
    payload.insert("text".to_string(), Value::String(text));
    PendingEvent::new(session, kind, Value::Object(payload), Source::Acp)
        .with_source_event_id(acp_id_seq(run, "text", first))
        .with_turn_id(turn.map(str::to_string))
}

/// A tool's name on its row: the word for its ACP `kind`, as the row's argument already shows what agy's title
/// repeats (a command, a path); a tool of no known kind (`other`, or none) by its title.
fn tool_name_from<'a>(update: &'a Map<String, Value>, kind: Option<&str>) -> Option<&'a str> {
    let named = match kind {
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

/// A finished tool's result: its status, and what it printed or wrote as text. Nothing
/// while it is still running.
fn result_with(
    update: &Map<String, Value>,
    call: &str,
    kind: Option<&str>,
    resolved_name: Option<&str>,
    raw_input: Option<Value>,
) -> Option<Value> {
    let status = update.get("status").and_then(Value::as_str)?;
    if status != "completed" && status != "failed" {
        return None;
    }
    let mut aggregated = String::new();
    let mut any_output = false;
    if let Some(items) = update.get("content").and_then(Value::as_array) {
        for item in items {
            let Some(obj) = item.as_object() else {
                continue;
            };
            match obj.get("type").and_then(Value::as_str) {
                Some("content") => {
                    if let Some(text) = obj
                        .get("content")
                        .and_then(Value::as_object)
                        .and_then(|c| c.get("text"))
                        .and_then(Value::as_str)
                    {
                        if any_output {
                            aggregated.push('\n');
                        }
                        aggregated.push_str(text);
                        any_output = true;
                    }
                }
                // A new file's diff has no old text: its path and its whole new text.
                Some("diff") => {
                    if any_output {
                        aggregated.push('\n');
                    }
                    if let Some(path) = obj.get("path").and_then(Value::as_str) {
                        aggregated.push_str(path);
                    }
                    aggregated.push('\n');
                    if let Some(new_text) = obj.get("newText").and_then(Value::as_str) {
                        aggregated.push_str(new_text);
                    }
                    any_output = true;
                }
                _ => {}
            }
        }
    }
    let mut payload = Map::new();
    payload.insert("tool_use_id".to_string(), Value::String(call.to_string()));
    payload.insert(
        "tool".to_string(),
        Value::String(kind.unwrap_or("other").to_string()),
    );
    payload.insert("status".to_string(), Value::String(status.to_string()));
    payload.insert("aggregated_output".to_string(), Value::String(aggregated));
    if let Some(name) = resolved_name {
        payload.insert("tool_name".to_string(), Value::String(name.to_string()));
    }
    if let Some(input) = raw_input {
        payload.insert("tool_input".to_string(), input);
    }
    Some(Value::Object(payload))
}

#[cfg(test)]
mod tests {
    use super::*;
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
            json!({"tool_use_id": "call_1", "tool_name": "Read",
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
            let mut tool =
                json!({"sessionUpdate": "tool_call", "toolCallId": "c", "title": "Ask the docs"});
            if let Some(kind) = kind {
                tool["kind"] = kind.into();
            }
            assert_eq!(
                events(read(&session(), "c-start", 1, None, &update(tool)))[0].payload["tool_name"],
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
        let mode = update(json!({"sessionUpdate": "current_mode_update", "currentModeId": "plan"}));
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

    #[test]
    fn read_owned_and_read_chunk_match_read_across_variants() {
        let finished_with_input = update(json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call_fin",
            "title": "Run test",
            "kind": "execute",
            "status": "completed",
            "rawInput": {"command": "cargo test"},
            "content": [
                {"type": "content", "content": {"type": "text", "text": "line1"}},
                {"type": "diff", "path": "/a.rs", "newText": "fn main() {}"},
                {"type": "diff"},
                {"type": "content", "content": {"type": "image"}}
            ]
        }));
        let finished_null_input = update(json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call_null",
            "title": "No input",
            "kind": "other",
            "status": "failed",
            "rawInput": null
        }));
        let cases = vec![
            update(
                json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "hi"}}),
            ),
            update(
                json!({"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "hmm"}}),
            ),
            update(
                json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "image", "data": ""}}),
            ),
            finished_with_input.clone(),
            finished_null_input,
            update(
                json!({"sessionUpdate": "tool_call_update", "toolCallId": "c2", "status": "completed",
                "rawInput": {"k": 1}, "content": [{"type": "content", "content": {"type": "text", "text": "ok"}}]}),
            ),
            update(
                json!({"sessionUpdate": "config_option_update", "configOptions": options("m1", "low", "plan")}),
            ),
            update(json!({"sessionUpdate": "current_mode_update", "currentModeId": "default"})),
            json!({"jsonrpc": "2.0", "id": 1, "result": {"stopReason": "end_turn"}}),
            json!({"jsonrpc": "2.0", "id": 2, "result": {"configOptions": options("m2", "high", "default")}}),
            json!({"jsonrpc": "2.0", "id": 3, "error": {"code": -1, "message": "boom"}}),
            json!({"jsonrpc": "2.0", "id": 4, "error": {"code": -1}}),
            json!({"jsonrpc": "2.0", "id": 5, "error": null}),
            json!("not an object"),
        ];

        for (idx, msg) in cases.into_iter().enumerate() {
            let borrowed = read(&session(), "r1", idx as u64, Some("t1"), &msg);
            let owned = read_owned(&session(), "r1", idx as u64, Some("t1"), msg.clone());
            let chunk = read_chunk(&msg);
            match (&borrowed, &owned) {
                (
                    Read::Chunk {
                        thought: t1,
                        text: s1,
                    },
                    Read::Chunk {
                        thought: t2,
                        text: s2,
                    },
                ) => {
                    assert_eq!((t1, s1), (t2, s2));
                    assert_eq!(chunk, Some((*t1, s1.as_str())));
                }
                (Read::Events(e1), Read::Events(e2)) => {
                    assert_eq!(chunk, None);
                    assert_eq!(e1.len(), e2.len(), "case {idx}");
                    for (a, b) in e1.iter().zip(e2.iter()) {
                        assert_eq!(a.kind, b.kind, "case {idx}");
                        assert_eq!(a.payload, b.payload, "case {idx}");
                        assert_eq!(a.source, b.source, "case {idx}");
                        assert_eq!(a.source_event_id, b.source_event_id, "case {idx}");
                        assert_eq!(a.turn_id, b.turn_id, "case {idx}");
                    }
                }
                _ => panic!("chunk vs events mismatch at case {idx}"),
            }
        }

        // Verify finished tool_call preserves rawInput on BOTH ToolCall and ToolResult in owned path.
        let both = events(read_owned(&session(), "r1", 99, None, finished_with_input));
        assert_eq!(both.len(), 2);
        assert_eq!(
            both[0].payload["tool_input"],
            json!({"command": "cargo test"})
        );
        assert_eq!(
            both[1].payload["tool_input"],
            json!({"command": "cargo test"})
        );
        assert_eq!(
            both[1].payload["aggregated_output"],
            "line1\n/a.rs\nfn main() {}\n\n"
        );

        // Verify joined accepts owned String without extra clone.
        let j = joined(&session(), "r1", false, String::from("owned text"), 5, None);
        assert_eq!(j.payload, json!({"text": "owned text"}));
    }
}
