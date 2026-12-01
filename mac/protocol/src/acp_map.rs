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

use serde_json::Value;

use crate::acp::AcpProvider;
use crate::event::SessionKey;

pub use crate::acp::map::{joined, usage, Read};

/// Compatibility wrapper calling [`crate::acp::map::read`] for Antigravity.
pub fn read<'a>(
    session: &SessionKey,
    run: &str,
    seq: u64,
    turn: Option<&str>,
    message: &'a Value,
) -> Read<'a> {
    crate::acp::map::read_ref(AcpProvider::Antigravity, session, run, seq, turn, message)
}

/// Compatibility wrapper calling [`crate::acp::map::usage_of`] for Antigravity.
pub fn usage_of(message: &Value) -> Option<(u64, u64)> {
    let sample = crate::acp::map::usage_of(AcpProvider::Antigravity, message)?;
    Some((sample.used?, sample.size?))
}

#[cfg(test)]
mod tests {
    use super::*;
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
}
