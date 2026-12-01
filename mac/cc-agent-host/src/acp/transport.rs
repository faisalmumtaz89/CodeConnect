//! JSON-RPC stdio transport, zero-AST `RawValue` streaming pass-through, synchronous
//! `session/load` replay suppression, `config_option_update` tracking, `withheld_commands`
//! filtering, and flush-ordered stdin writing for ACP children.

use std::borrow::Cow;
use std::cell::RefCell;
use std::collections::VecDeque;
use std::rc::Rc;

use serde::Deserialize;
use serde_json::value::RawValue;
use serde_json::{json, Value};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::sync::{oneshot, Notify};

use crate::link::Outgoing;
use crate::HostState;

use super::driver::{AcpDriver, AcpPhase};
use super::handshake::filter_withheld_commands;
use super::held::handle_agent_request;

/// Hard upper bound on a single ACP stdout JSON-RPC line so a broken/unterminated stream cannot OOM
/// the host process. Overlong lines are discarded up to the next `\n`.
const MAX_ACP_LINE_BYTES: usize = 16 * 1024 * 1024;

/// Capacity threshold above which an empty read buffer is shrunk back down to 16 KiB so one huge
/// tool output does not pin peak RSS for the remainder of the session.
const READ_BUF_SHRINK_THRESHOLD: usize = 256 * 1024;
const READ_BUF_BASE_CAPACITY: usize = 16 * 1024;

/// Queued write toward the ACP child's stdin.
pub(super) enum StdinWrite {
    Line {
        text: String,
        /// Optional command UUID whose `Done` outcome must wait until `text` is written and
        /// flushed to the child's stdin (or reported `Refused` if the write fails).
        ack_uuid: Option<String>,
    },
    Close,
}

/// Escape `%` and `#` inside non-numeric JSON-RPC IDs so `#<seq>` disambiguation suffixes can
/// never collide with a raw string ID like `"a#2"`.
pub(super) fn escape_id_component(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
        match ch {
            '%' => out.push_str("%25"),
            '#' => out.push_str("%23"),
            other => out.push(other),
        }
    }
    out
}

/// Encode a JSON-RPC `id` unambiguously so numeric `101`, string `"101"`, and `"101#2"` never
/// collide, while preserving the plain numeric form (`101`) expected by existing fixtures.
pub(super) fn json_id_key(id: &Value) -> String {
    match id {
        Value::Number(n) => n.to_string(),
        Value::String(s) => format!("s:{}", escape_id_component(s)),
        other => format!("j:{}", escape_id_component(&other.to_string())),
    }
}

/// Format the CodeConnect MCP server `env` array passed in `session/new` / `session/load` /
/// `session/resume`.
pub(super) fn mcp_server_env(session_uid: Option<&str>) -> Vec<Value> {
    match session_uid {
        Some(uid) if !uid.is_empty() => vec![json!({
            "name": protocol::ENV_SESSION_UID,
            "value": uid,
        })],
        _ => Vec::new(),
    }
}

/// Drop and refuse any queued permission/question answer replies (carrying an `ack_uuid`) before
/// `stop()` queues `cancel_held` and `session/cancel`, so an `Allow` followed immediately by
/// `Stop` never reaches the child process.
pub(super) fn drop_and_refuse_queued_answers(drv: &mut AcpDriver, link: &mut crate::link::Link) {
    let mut kept = VecDeque::with_capacity(drv.stdin_writes.len());
    while let Some(item) = drv.stdin_writes.pop_front() {
        match item {
            StdinWrite::Line {
                ack_uuid: Some(uuid),
                ..
            } => {
                link.send(Outgoing::outcome_refused(
                    uuid,
                    "the session is no longer accepting answers",
                ));
            }
            other => kept.push_back(other),
        }
    }
    drv.stdin_writes = kept;
}

/// Refuse any in-flight or queued stdin answer acknowledgements on pipe failure or child exit.
pub(super) fn refuse_pending_stdin_acks(drv: &mut AcpDriver, link: &mut crate::link::Link) {
    if let Some(uuid) = drv.in_flight_stdin_ack.take() {
        link.send(Outgoing::outcome_refused(
            uuid,
            "the session is no longer accepting answers",
        ));
    }
    while let Some(item) = drv.stdin_writes.pop_front() {
        if let StdinWrite::Line {
            ack_uuid: Some(uuid),
            ..
        } = item
        {
            link.send(Outgoing::outcome_refused(
                uuid,
                "the session is no longer accepting answers",
            ));
        }
    }
}

/// Drain `drv.stdin_writes` into any `AsyncWrite` child stdin, confirming `ack_uuid` outcomes ONLY
/// after `write_all` + `flush` succeed and prioritizing `stop_rx` ahead of blocked writes.
pub(super) async fn run_acp_stdin_writer<W: AsyncWrite + Unpin>(
    state_rc: Rc<RefCell<HostState>>,
    mut stdin: W,
    notify: Rc<Notify>,
    mut stop_rx: oneshot::Receiver<()>,
) {
    let mut stopping = false;
    loop {
        if !stopping && stop_rx.try_recv().is_ok() {
            stopping = true;
        }
        let next = {
            let mut st = state_rc.borrow_mut();
            match &mut st.driver {
                crate::Driver::Acp(drv) => {
                    if drv.phase == AcpPhase::Ended {
                        break;
                    }
                    let item = drv.stdin_writes.pop_front();
                    if let Some(StdinWrite::Line {
                        ack_uuid: Some(ref uuid),
                        ..
                    }) = item
                    {
                        drv.in_flight_stdin_ack = Some(uuid.clone());
                    }
                    item
                }
                _ => return,
            }
        };
        match next {
            Some(StdinWrite::Line { text, ack_uuid }) => {
                let written = if stopping {
                    tokio::time::timeout(std::time::Duration::from_millis(50), async {
                        stdin.write_all(text.as_bytes()).await?;
                        stdin.flush().await
                    })
                    .await
                    .is_ok_and(|r| r.is_ok())
                } else {
                    tokio::select! {
                        biased;
                        // Prioritize stop/exit ahead of a blocked write so a backpressured Allow
                        // answer never flushes after Stop was requested.
                        _ = &mut stop_rx => {
                            false
                        }
                        res = async {
                            stdin.write_all(text.as_bytes()).await?;
                            stdin.flush().await
                        } => res.is_ok(),
                    }
                };
                if written {
                    if ack_uuid.is_some() {
                        let mut st = state_rc.borrow_mut();
                        let HostState { link, driver, .. } = &mut *st;
                        if let crate::Driver::Acp(drv) = driver {
                            if let Some(uuid) = drv.in_flight_stdin_ack.take() {
                                if !drv.exited_sent {
                                    link.send(Outgoing::outcome_done(uuid));
                                }
                            }
                        }
                    }
                } else {
                    if ack_uuid.is_some() {
                        let mut st = state_rc.borrow_mut();
                        let HostState { link, driver, .. } = &mut *st;
                        if let crate::Driver::Acp(drv) = driver {
                            if let Some(uuid) = drv.in_flight_stdin_ack.take() {
                                if !drv.exited_sent {
                                    link.send(Outgoing::outcome_refused(
                                        uuid,
                                        "the session is no longer accepting answers",
                                    ));
                                }
                            }
                        }
                    }
                    break;
                }
            }
            Some(StdinWrite::Close) => {
                break;
            }
            None => {
                if stopping {
                    break;
                }
                let ended = {
                    let st = state_rc.borrow();
                    matches!(&st.driver, crate::Driver::Acp(d) if d.phase == AcpPhase::Ended)
                };
                if ended {
                    break;
                }
                tokio::select! {
                    biased;
                    _ = &mut stop_rx => {
                        stopping = true;
                    }
                    _ = notify.notified() => {}
                }
            }
        }
    }
    drop(stdin);
    let mut st = state_rc.borrow_mut();
    let HostState { link, driver, .. } = &mut *st;
    if let crate::Driver::Acp(drv) = driver {
        drv.stdin_closed = true;
        if !drv.exited_sent {
            refuse_pending_stdin_acks(drv, link);
        }
    }
}

/// Read newline-delimited JSON-RPC frames from any `AsyncRead` child stdout stream, bounding line
/// memory and shrinking peak capacity back down after large outputs.
pub(super) async fn read_acp_reader<R: AsyncRead + Unpin>(
    state_rc: &Rc<RefCell<HostState>>,
    mut stdout: R,
) {
    let mut buf = Vec::<u8>::with_capacity(READ_BUF_BASE_CAPACITY);
    let mut chunk = [0u8; READ_BUF_BASE_CAPACITY];
    let mut scan_from = 0usize;
    let mut skipping_overlong = false;
    loop {
        match stdout.read(&mut chunk).await {
            Ok(0) => break,
            Ok(n) => {
                let mut slice = &chunk[..n];
                if skipping_overlong {
                    if let Some(nl) = slice.iter().position(|&b| b == b'\n') {
                        skipping_overlong = false;
                        slice = &slice[nl + 1..];
                    } else {
                        continue;
                    }
                }
                if slice.is_empty() {
                    continue;
                }
                buf.extend_from_slice(slice);
                let mut start = 0usize;
                let mut search_from = scan_from;
                while let Some(rel) = buf[search_from..].iter().position(|&b| b == b'\n') {
                    let end = search_from + rel;
                    let mut line_bytes = &buf[start..end];
                    if line_bytes.ends_with(b"\r") {
                        line_bytes = &line_bytes[..line_bytes.len() - 1];
                    }
                    if !line_bytes.is_empty() && line_bytes.len() <= MAX_ACP_LINE_BYTES {
                        if let Ok(text) = std::str::from_utf8(line_bytes) {
                            handle_acp_line(state_rc, text);
                        }
                    }
                    start = end + 1;
                    search_from = start;
                }
                if start > 0 {
                    buf.drain(..start);
                }
                if buf.len() > MAX_ACP_LINE_BYTES {
                    buf.clear();
                    skipping_overlong = true;
                }
                if buf.is_empty() && buf.capacity() > READ_BUF_SHRINK_THRESHOLD {
                    buf.shrink_to(READ_BUF_BASE_CAPACITY);
                }
                scan_from = buf.len();
            }
            Err(_) => break,
        }
    }
    if !skipping_overlong && !buf.is_empty() && buf.len() <= MAX_ACP_LINE_BYTES {
        let mut line_bytes = buf.as_slice();
        if line_bytes.ends_with(b"\r") {
            line_bytes = &line_bytes[..line_bytes.len() - 1];
        }
        if !line_bytes.is_empty() {
            if let Ok(text) = std::str::from_utf8(line_bytes) {
                handle_acp_line(state_rc, text);
            }
        }
    }
}

/// Zero-AST JSON-RPC envelope classifier. Deserializing into a struct guarantees the input is a
/// syntactically valid JSON object while avoiding `serde_json::Value` allocation on every
/// streaming notification line.
#[derive(Deserialize)]
struct EnvelopePeek<'a> {
    #[serde(default, borrow)]
    method: Option<&'a RawValue>,
    #[serde(default, borrow)]
    id: Option<&'a RawValue>,
}

/// Zero-AST `session/update` discriminator used exclusively while `session/load` history replay
/// is in progress.
#[derive(Deserialize)]
struct UpdateEnvelopePeek<'a> {
    #[serde(default, borrow)]
    params: Option<UpdateParamsPeek<'a>>,
}

#[derive(Deserialize)]
struct UpdateParamsPeek<'a> {
    #[serde(default, borrow)]
    update: Option<UpdateBodyPeek<'a>>,
}

#[derive(Deserialize)]
struct UpdateBodyPeek<'a> {
    #[serde(default, rename = "sessionUpdate", borrow)]
    session_update: Option<Cow<'a, str>>,
}

/// Historical transcript replay updates emitted by ACP agents during `session/load`.
/// Metadata notifications (`available_commands_update`, `config_option_update`,
/// `current_mode_update`, `usage_update`) are NOT suppressed so live session menus stay current.
fn is_load_replay_transcript_update(kind: &str) -> bool {
    matches!(
        kind,
        "user_message_chunk"
            | "agent_message_chunk"
            | "agent_thought_chunk"
            | "tool_call"
            | "tool_call_update"
            | "plan"
    )
}

/// Classify and dispatch a single JSON-RPC line from the ACP child process.
///
/// Hot path (streaming notifications without an `id`): zero `serde_json::Value` AST construction
/// and zero `Box<RawValue>` heap allocation — the borrowed `&RawValue` is serialized straight into
/// the wire frame. Only rare `config_option_update` and `available_commands_update` (when
/// `withheld_commands` is non-empty) inspect a parsed `Value`.
pub(super) fn handle_acp_line(state_rc: &Rc<RefCell<HostState>>, text: &str) {
    let trimmed = text.trim();
    let Ok(peek) = serde_json::from_str::<EnvelopePeek<'_>>(trimmed) else {
        return;
    };

    let method: Option<Cow<'_, str>> = peek
        .method
        .and_then(|raw| serde_json::from_str::<Cow<'_, str>>(raw.get()).ok());
    let id_raw = peek.id.filter(|raw| raw.get() != "null");

    let mut st = state_rc.borrow_mut();
    let HostState { link, driver, .. } = &mut *st;
    let crate::Driver::Acp(drv) = driver else {
        return;
    };
    if drv.exited_sent {
        return;
    }

    match (method.as_deref(), id_raw) {
        // Agent-to-client RPC request (has both string `method` and non-null `id`).
        (Some(m), Some(_)) => {
            let Ok(val) = serde_json::from_str::<Value>(trimmed) else {
                return;
            };
            handle_agent_request(drv, link, m, val);
        }
        // Hot path: streaming notification (has string `method`, no `id`).
        (Some(m), None) => {
            if m == "session/update" {
                if drv.replaying_load {
                    if let Ok(upd) = serde_json::from_str::<UpdateEnvelopePeek<'_>>(trimmed) {
                        if let Some(kind) = upd
                            .params
                            .and_then(|p| p.update)
                            .and_then(|u| u.session_update)
                        {
                            if is_load_replay_transcript_update(&kind) {
                                return;
                            }
                        }
                    }
                }
                // Keep `drv.config_state` synchronized with `config_option_update` notifications
                // (e.g. during `session/load` or mid-session model changes) with zero cost on
                // normal token chunks.
                if trimmed.contains("config_option_update") {
                    if let Ok(val) = serde_json::from_str::<Value>(trimmed) {
                        if val
                            .pointer("/params/update/sessionUpdate")
                            .and_then(Value::as_str)
                            == Some("config_option_update")
                        {
                            if let Some(opts) = val.pointer("/params/update/configOptions") {
                                drv.config_state.update_from_config_options(opts);
                            }
                        }
                    }
                }
                // Enforce `spec.withheld_commands` on streaming `available_commands_update` so
                // disallowed commands never leave the host.
                if !drv.spec.withheld_commands.is_empty()
                    && trimmed.contains("available_commands_update")
                {
                    if let Ok(mut val) = serde_json::from_str::<Value>(trimmed) {
                        if val
                            .pointer("/params/update/sessionUpdate")
                            .and_then(Value::as_str)
                            == Some("available_commands_update")
                        {
                            if let Some(arr) = val
                                .pointer_mut("/params/update/availableCommands")
                                .and_then(Value::as_array_mut)
                            {
                                filter_withheld_commands(arr, drv.spec.withheld_commands);
                            }
                            drv.forward_value(link, val);
                            return;
                        }
                    }
                }
            }
            if let Ok(raw) = serde_json::from_str::<&RawValue>(trimmed) {
                drv.forward_raw_ref(link, raw);
            }
        }
        // JSON-RPC response to one of our outgoing `rpc_call` requests (no string `method`, numeric `id`).
        (None, Some(raw_id)) => {
            if let Ok(num_id) = raw_id.get().parse::<i64>() {
                // Synchronously end `session/load` replay suppression before the next line in the
                // same read buffer is processed so live post-load updates are never dropped.
                if drv.load_call_id == Some(num_id) {
                    drv.load_call_id = None;
                    drv.replaying_load = false;
                }
                if let Some(tx) = drv.calls.remove(&num_id) {
                    if let Ok(val) = serde_json::from_str::<Value>(trimmed) {
                        let _ = tx.send(val);
                    }
                }
            }
        }
        (None, None) => {}
    }
}
