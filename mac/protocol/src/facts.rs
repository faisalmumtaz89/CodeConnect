//! What a run's latest facts are, read off its events (minor 23).
//!
//! A phone that holds only a run's newest events cannot see the event that last
//! set its model, its permission mode or its effort once that event is older than
//! what it holds. The daemon keeps them from the whole log and sends them on the run's
//! [`crate::event::SessionSummary`], each with the seq of the event that decided
//! it, so a phone keeps whichever of the two is newer.
//!
//! **The model rule is the phone's, ported**, so the daemon and the phone cannot
//! name two different models for one run: `SessionState.modelFact(of:)`,
//! `LocalCommandLine.parse` and `ModelConfirmation.parse` in the iOS app.

use crate::event::{Event, EventKind, Fact, Source};

/// The kind an earlier build's transcript tailer filed Claude's permission-mode line
/// under, read from a log that build wrote.
pub const TRANSCRIPT_PERMISSION_MODE: &str = "transcript_permission-mode";

/// The kind ccd files a Codex run's settings under, as Codex names them in its report of a
/// change or its answer to the run's start or a resume: its `model`, `effort`,
/// `approval_policy`, `sandbox` and `collaboration_mode`.
pub const CODEX_SETTINGS: &str = "codex_settings";

/// The menu mode a Codex run's settings are (minor 43), by Codex's approval policy, sandbox
/// and collaboration mode: `full-access` whenever it asks nothing with full access (never,
/// full access), in Plan too, since Plan keeps the approval and sandbox it was entered with
/// and a run that asks nothing must read so; else `plan` whenever its collaboration mode is
/// Plan; else `auto` (on request, workspace write) or `read-only` (on request, read only).
/// Any other combination is none of the menu's modes and decides no fact.
pub fn codex_mode(approval: &str, sandbox: &str, collaboration: &str) -> Option<&'static str> {
    match (approval, sandbox, collaboration) {
        ("never", "dangerFullAccess", "default" | "plan") => Some("full-access"),
        (_, _, "plan") => Some("plan"),
        ("on-request", "workspaceWrite", "default") => Some("auto"),
        ("on-request", "readOnly", "default") => Some("read-only"),
        _ => None,
    }
}

/// The kind ccd files an Antigravity run's settings under: the current `model` (a family, as agy's `model` option
/// names it), `effort` (its `thought_level`) and `mode`, as agy's `configOptions` give them at the session's opening
/// and at each change, or the `mode` alone of a `current_mode_update`.
pub const ACP_SETTINGS: &str = "acp_settings";

/// Whether `event` is a Codex run's settings ([`CODEX_SETTINGS`]).
fn codex_settings(event: &Event) -> bool {
    matches!(&event.kind, EventKind::Other(kind) if kind == CODEX_SETTINGS)
}

/// Whether `event` is an agent's report of its run's settings, a Codex run's ([`CODEX_SETTINGS`]) or an Antigravity
/// run's ([`ACP_SETTINGS`]), whose `model` and `effort` are the run's as named.
fn settings_report(event: &Event) -> bool {
    codex_settings(event) || matches!(&event.kind, EventKind::Other(kind) if kind == ACP_SETTINGS)
}

/// A run's facts, each as of the newest event that decided it.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct SessionFacts {
    pub model: Option<Fact>,
    /// The newest receipt of a model change claude gave the run (its `Set model to …` line, a
    /// `user_message` [`model_fact`] reads), whatever was filed since; it outlives the run's end.
    pub model_receipt: Option<Fact>,
    pub permission_mode: Option<Fact>,
    pub effort: Option<Fact>,
    /// The seq of the run's newest `session_end`, 0 before one. `effort` is the live
    /// process's own: an effort decided before the end is not the next process's until that
    /// process is given it (a relaunch gives it, as [`Self::ended_with`]) and says so. A switch
    /// of account's end ([`crate::event::SWITCHED_TO`]) is the exception: its relaunch gives the
    /// next process the effort with no word of it, so the effort is kept through that end.
    pub ended: u64,
    /// The effort the run's process held when its newest end came: what the ended run shows. None when that process
    /// named none. Kept only by an in-order fold, as the live path folds; an effort folded after its end is left out.
    pub ended_with: Option<Fact>,
}

#[inline]
fn update_fact(slot: &mut Option<Fact>, seq: u64, value: &str) {
    match slot {
        Some(held) if held.seq >= seq => {}
        Some(held) => {
            if held.value != value {
                held.value.clear();
                held.value.push_str(value);
            }
            held.seq = seq;
        }
        None => {
            *slot = Some(Fact {
                value: value.to_string(),
                seq,
            });
        }
    }
}

#[inline]
fn hook_permission_mode(event: &Event) -> Option<&str> {
    if event.source != Source::Hook {
        return None;
    }
    // A card files the hook that raised it under `hook`; every other hook
    // event is the hook's input as it arrived.
    let input = if event.kind == EventKind::ApprovalRequest {
        event.payload.get("hook")?
    } else {
        &event.payload
    };
    if input.get("agent_id").is_some_and(|agent| !agent.is_null()) {
        return None;
    }
    input.get("permission_mode")?.as_str()
}

impl SessionFacts {
    /// Fold one event in. A fact it decides replaces the one held only when its event is
    /// newer, so the model, the mode and the effort may be folded in any order. `ended_with`
    /// is the one exception: it is taken at the end from the effort then held, so an end
    /// folded before an earlier effort leaves it empty where the store's read-back names it.
    /// The live path folds each run's events in the order they are filed, which never does that.
    pub fn observe(&mut self, event: &Event) {
        let seq = event.seq;
        let need_perm = || self.permission_mode.as_ref().is_none_or(|h| h.seq < seq);
        match &event.kind {
            EventKind::SessionStart => {
                if self.model.as_ref().is_none_or(|h| h.seq < seq) {
                    if let Some(model) = event
                        .payload
                        .get("model")
                        .and_then(serde_json::Value::as_str)
                        .filter(|m| !m.is_empty())
                    {
                        update_fact(&mut self.model, seq, model);
                    }
                }
                if need_perm() {
                    let mode = match event.source {
                        Source::Sdk => event
                            .payload
                            .get("permissionMode")
                            .and_then(serde_json::Value::as_str),
                        Source::Hook => hook_permission_mode(event),
                        _ => None,
                    };
                    if let Some(mode) = mode {
                        update_fact(&mut self.permission_mode, seq, mode);
                    }
                }
            }
            EventKind::UserMessage => {
                let need_model = self.model.as_ref().is_none_or(|h| h.seq < seq);
                let need_receipt = self.model_receipt.as_ref().is_none_or(|h| h.seq < seq);
                let need_effort =
                    seq > self.ended && self.effort.as_ref().is_none_or(|h| h.seq < seq);
                if need_model || need_receipt || need_effort {
                    if let Some(content) = event
                        .payload
                        .get("message")
                        .and_then(|m| m.get("content"))
                        .and_then(serde_json::Value::as_str)
                    {
                        with_local_command_output(content, |line| {
                            if need_model || need_receipt {
                                if let Some((_, name)) = parse_model_receipt(line) {
                                    if need_receipt {
                                        update_fact(&mut self.model_receipt, seq, name);
                                    }
                                    if need_model {
                                        update_fact(&mut self.model, seq, name);
                                    }
                                    return;
                                }
                            }
                            if need_effort {
                                if let Some(effort) = parse_effort_receipt(line) {
                                    update_fact(&mut self.effort, seq, effort);
                                }
                            }
                        });
                    }
                }
                if event.source == Source::Hook && need_perm() {
                    if let Some(mode) = hook_permission_mode(event) {
                        update_fact(&mut self.permission_mode, seq, mode);
                    }
                }
            }
            EventKind::Notification => {
                if seq > self.ended
                    && self.effort.as_ref().is_none_or(|h| h.seq < seq)
                    && event
                        .payload
                        .get("notification_type")
                        .and_then(serde_json::Value::as_str)
                        == Some(crate::event::notice::MODEL_SET)
                {
                    if let Some(effort) = event
                        .payload
                        .get("effort")
                        .and_then(serde_json::Value::as_str)
                    {
                        update_fact(&mut self.effort, seq, effort);
                    }
                }
                if event.source == Source::Hook && need_perm() {
                    if let Some(mode) = hook_permission_mode(event) {
                        update_fact(&mut self.permission_mode, seq, mode);
                    }
                }
            }
            EventKind::SessionEnd => {
                if event.source == Source::Hook && need_perm() {
                    if let Some(mode) = hook_permission_mode(event) {
                        update_fact(&mut self.permission_mode, seq, mode);
                    }
                }
                if seq > self.ended {
                    self.ended = seq;
                    self.ended_with = None;
                    if self
                        .effort
                        .as_ref()
                        .is_some_and(|held| held.seq < self.ended)
                    {
                        self.ended_with = if event.payload.get(crate::event::SWITCHED_TO).is_some()
                        {
                            self.effort.clone()
                        } else {
                            self.effort.take()
                        };
                    }
                }
            }
            EventKind::Other(kind) if kind == CODEX_SETTINGS => {
                if self.model.as_ref().is_none_or(|h| h.seq < seq) {
                    if let Some(model) = event
                        .payload
                        .get("model")
                        .and_then(serde_json::Value::as_str)
                        .filter(|m| !m.is_empty())
                    {
                        update_fact(&mut self.model, seq, model);
                    }
                }
                if need_perm() {
                    if let Some(mode) = codex_permission_mode(&event.payload) {
                        update_fact(&mut self.permission_mode, seq, mode);
                    }
                }
                if seq > self.ended && self.effort.as_ref().is_none_or(|h| h.seq < seq) {
                    if let Some(effort) = event
                        .payload
                        .get("effort")
                        .and_then(serde_json::Value::as_str)
                    {
                        update_fact(&mut self.effort, seq, effort);
                    }
                }
            }
            EventKind::Other(kind) if kind == ACP_SETTINGS => {
                if self.model.as_ref().is_none_or(|h| h.seq < seq) {
                    if let Some(model) = event
                        .payload
                        .get("model")
                        .and_then(serde_json::Value::as_str)
                        .filter(|m| !m.is_empty())
                    {
                        update_fact(&mut self.model, seq, model);
                    }
                }
                if need_perm() {
                    if let Some(mode) = event
                        .payload
                        .get("mode")
                        .and_then(serde_json::Value::as_str)
                    {
                        update_fact(&mut self.permission_mode, seq, mode);
                    }
                }
                if seq > self.ended && self.effort.as_ref().is_none_or(|h| h.seq < seq) {
                    if let Some(effort) = event
                        .payload
                        .get("effort")
                        .and_then(serde_json::Value::as_str)
                    {
                        update_fact(&mut self.effort, seq, effort);
                    }
                }
            }
            EventKind::Other(kind) if kind == TRANSCRIPT_PERMISSION_MODE => {
                if need_perm() {
                    if let Some(mode) = event
                        .payload
                        .get("permissionMode")
                        .and_then(serde_json::Value::as_str)
                    {
                        update_fact(&mut self.permission_mode, seq, mode);
                    }
                }
            }
            _ => {
                if event.source == Source::Hook && need_perm() {
                    if let Some(mode) = hook_permission_mode(event) {
                        update_fact(&mut self.permission_mode, seq, mode);
                    }
                }
            }
        }
    }
}

#[inline]
fn codex_permission_mode(payload: &serde_json::Value) -> Option<&'static str> {
    let text = |key: &str| payload.get(key).and_then(serde_json::Value::as_str);
    codex_mode(
        text("approval_policy")?,
        text("sandbox")?,
        text("collaboration_mode")?,
    )
}

/// What one event says the run's effort is, if anything: the `effort` of a `model_set`
/// notice, which ccd files when claude has taken an app's effort change (minor 39), or
/// claude's own receipt for a typed `/effort` on a user line (`Set effort level to low (this
/// session only): …`), read as [`model_fact`] reads `Set model to`, or a Codex run's settings
/// report's `effort` ([`CODEX_SETTINGS`]), or an Antigravity run's ([`ACP_SETTINGS`]). A receipt in another wording is
/// not read.
pub fn effort_fact(event: &Event) -> Option<Fact> {
    let value = match event.kind {
        EventKind::Notification => {
            if event.payload.get("notification_type")?.as_str()? != crate::event::notice::MODEL_SET
            {
                return None;
            }
            event.payload.get("effort")?.as_str()?.to_string()
        }
        EventKind::UserMessage => {
            let content = event.payload.get("message")?.get("content")?.as_str()?;
            with_local_command_output(content, |line| {
                parse_effort_receipt(line).map(str::to_string)
            })
            .flatten()?
        }
        _ if settings_report(event) => event.payload.get("effort")?.as_str()?.to_string(),
        _ => return None,
    };
    Some(Fact {
        value,
        seq: event.seq,
    })
}

/// What one event says the run's model is, if anything: a `session_start`
/// carrying a non-empty `model`, Claude Code's `/model` receipt on a
/// transcript user line, or a Codex run's settings' `model`
/// ([`CODEX_SETTINGS`]) or an Antigravity run's ([`ACP_SETTINGS`]), an agent's own receipt as Claude's is. Both verbs of the
/// receipt are facts about the model in force; which one it was is not this fact's
/// business.
pub fn model_fact(event: &Event) -> Option<Fact> {
    let value = match event.kind {
        EventKind::SessionStart => {
            let model = event.payload.get("model")?.as_str()?;
            if model.is_empty() {
                return None;
            }
            model.to_string()
        }
        EventKind::UserMessage => {
            let content = event.payload.get("message")?.get("content")?.as_str()?;
            model_receipt(content)?.1
        }
        _ if settings_report(event) => {
            let model = event.payload.get("model")?.as_str()?;
            if model.is_empty() {
                return None;
            }
            model.to_string()
        }
        _ => return None,
    };
    Some(Fact {
        value,
        seq: event.seq,
    })
}

/// What one event says the main agent's permission mode is, if anything: the
/// `permission_mode` of a hook's input that names no `agent_id`, Claude's own
/// permission-mode transcript line, the `permissionMode` of an SDK run's init, or the menu
/// mode a Codex run's settings are ([`codex_mode`]), or an Antigravity run's settings' `mode` ([`ACP_SETTINGS`]).
///
/// A background agent's hook carries its `agent_id`, and its mode (measured:
/// `bubble`) is that agent's, never the run's.
pub fn permission_mode_fact(event: &Event) -> Option<Fact> {
    if codex_settings(event) {
        return Some(Fact {
            value: codex_permission_mode(&event.payload)?.to_string(),
            seq: event.seq,
        });
    }
    let mode = match &event.kind {
        EventKind::Other(kind) if kind == TRANSCRIPT_PERMISSION_MODE => {
            event.payload.get("permissionMode")?.as_str()?
        }
        EventKind::Other(kind) if kind == ACP_SETTINGS => event.payload.get("mode")?.as_str()?,
        EventKind::SessionStart if event.source == Source::Sdk => {
            event.payload.get("permissionMode")?.as_str()?
        }
        _ if event.source == Source::Hook => hook_permission_mode(event)?,
        _ => return None,
    };
    Some(Fact {
        value: mode.to_string(),
        seq: event.seq,
    })
}

#[inline]
fn parse_effort_receipt(line: &str) -> Option<&str> {
    line.strip_prefix("Set effort level to ")?
        .split_whitespace()
        .next()
}

#[inline]
fn parse_model_receipt(line: &str) -> Option<(bool, &str)> {
    let (kept, name) = if let Some(rest) = line.strip_prefix("Set model to ") {
        let name = match rest.find(" and saved") {
            Some(end) => &rest[..end],
            None => rest,
        };
        (false, name)
    } else {
        (true, line.strip_prefix("Kept model as ")?)
    };
    let name = trim_foundation_ws(name);
    (!name.is_empty()).then(|| (kept, unwrapped(name)))
}

/// The model a `/model` receipt names, and whether it was `Kept` rather than
/// `Set`, from the content of a transcript user line — `ModelConfirmation.parse`
/// over the `.output` case of `LocalCommandLine.parse`.
fn model_receipt(content: &str) -> Option<(bool, String)> {
    with_local_command_output(content, |line| {
        parse_model_receipt(line).map(|(kept, name)| (kept, name.to_string()))
    })?
}

/// The name out of its code span: Claude Code 2.1.319 writes
/// ``Set model to `Opus 5.5` and saved…`` to its transcript, and draws the name
/// plain. One backtick off each end of a name longer than two characters, and
/// nothing else, as `ModelConfirmation.unwrapped` does on the phone.
fn unwrapped(name: &str) -> &str {
    // Both ends are single-byte ASCII backticks, so byte len > 2 iff >= 3 Unicode scalars.
    if name.len() > 2 && name.starts_with('`') && name.ends_with('`') {
        &name[1..name.len() - 1]
    } else {
        name
    }
}

/// Pass the ANSI-stripped, trimmed text of a `<local-command-stdout>` line to `f`
/// without heap allocation on common lines (no CSI or `<= 256` bytes with CSI).
fn with_local_command_output<R>(content: &str, f: impl FnOnce(&str) -> R) -> Option<R> {
    const OPEN: &str = "<local-command-stdout>";
    const CLOSE: &str = "</local-command-stdout>";
    let trimmed = trim_start_foundation_ws_nl(content);
    let after = trimmed.strip_prefix(OPEN)?;
    let inner = match after.find(CLOSE) {
        Some(end) => &after[..end],
        None => trim_end_foundation_ws_nl(after),
    };
    let Some(first_csi) = inner.find("\x1b[") else {
        return Some(f(trim_foundation_ws_nl(inner)));
    };
    if inner.len() <= 256 {
        let mut stack = [0u8; 256];
        let mut len = 0usize;
        strip_ansi_from(inner, first_csi, |chunk| {
            stack[len..len + chunk.len()].copy_from_slice(chunk);
            len += chunk.len();
        });
        let stripped = std::str::from_utf8(&stack[..len]).expect("CSI bytes are ASCII");
        Some(f(trim_foundation_ws_nl(stripped)))
    } else {
        let mut heap = Vec::with_capacity(inner.len());
        strip_ansi_from(inner, first_csi, |chunk| heap.extend_from_slice(chunk));
        let stripped = std::str::from_utf8(&heap).expect("CSI bytes are ASCII");
        Some(f(trim_foundation_ws_nl(stripped)))
    }
}

/// Removes ECMA-48 CSI sequences starting at `first_csi`: `ESC [`, any parameter
/// and intermediate bytes (0x20-0x3F), then one final byte (0x40-0x7E) if there
/// is one. Anything else stops the strip and stays — losing styling is fine,
/// losing content is not.
fn strip_ansi_from(text: &str, mut pos: usize, mut write: impl FnMut(&[u8])) {
    let bytes = text.as_bytes();
    if pos > 0 {
        write(&bytes[..pos]);
    }
    loop {
        let mut i = pos + 2;
        while i < bytes.len() && (0x20..=0x3f).contains(&bytes[i]) {
            i += 1;
        }
        if i < bytes.len() && (0x40..=0x7e).contains(&bytes[i]) {
            i += 1;
        }
        if i >= bytes.len() {
            break;
        }
        match text[i..].find("\x1b[") {
            Some(rel) => {
                if rel > 0 {
                    write(&bytes[i..i + rel]);
                }
                pos = i + rel;
            }
            None => {
                write(&bytes[i..]);
                break;
            }
        }
    }
}

#[inline]
fn trim_foundation_ws(s: &str) -> &str {
    let bytes = s.as_bytes();
    if bytes.is_empty() {
        return s;
    }
    let first = bytes[0];
    let last = bytes[bytes.len() - 1];
    if first > b' ' && first < 0x80 && last > b' ' && last < 0x80 {
        return s;
    }
    s.trim_matches(is_whitespace)
}

#[inline]
fn trim_start_foundation_ws_nl(s: &str) -> &str {
    if s.as_bytes().first().is_some_and(|&b| b > b' ' && b < 0x80) {
        return s;
    }
    s.trim_start_matches(is_whitespace_or_newline)
}

#[inline]
fn trim_end_foundation_ws_nl(s: &str) -> &str {
    if s.as_bytes().last().is_some_and(|&b| b > b' ' && b < 0x80) {
        return s;
    }
    s.trim_end_matches(is_whitespace_or_newline)
}

#[inline]
fn trim_foundation_ws_nl(s: &str) -> &str {
    let bytes = s.as_bytes();
    if bytes.is_empty() {
        return s;
    }
    let first = bytes[0];
    let last = bytes[bytes.len() - 1];
    if first > b' ' && first < 0x80 && last > b' ' && last < 0x80 {
        return s;
    }
    s.trim_matches(is_whitespace_or_newline)
}

/// Foundation's `CharacterSet.whitespaces`, as enumerated on macOS 26: general
/// category Zs, tab, and U+200B. Not `char::is_whitespace`, which differs on
/// U+200B and on the line separators.
fn is_whitespace(c: char) -> bool {
    matches!(
        c,
        '\t' | ' ' | '\u{a0}' | '\u{1680}' | '\u{2000}'
            ..='\u{200b}' | '\u{202f}' | '\u{205f}' | '\u{3000}'
    )
}

/// Foundation's `CharacterSet.whitespacesAndNewlines`, as enumerated on macOS 26:
/// [`is_whitespace`] plus U+000A-U+000D, U+0085, U+2028 and U+2029.
fn is_whitespace_or_newline(c: char) -> bool {
    is_whitespace(c) || matches!(c, '\n'..='\r' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn event(seq: u64, kind: EventKind, source: Source, payload: serde_json::Value) -> Event {
        Event {
            seq,
            session_uid: "01K1B3XQ8ZC0DE5FGH7JKMNPQR".into(),
            session_id: "cc-1".into(),
            ts: format!("2026-10-14T10:00:{seq:02}.000Z"),
            kind,
            payload,
            source,
            source_event_id: None,
            turn_id: None,
            item_id: None,
        }
    }

    fn user_line(seq: u64, content: &str) -> Event {
        event(
            seq,
            EventKind::UserMessage,
            Source::Transcript,
            json!({"type": "user", "message": {"role": "user", "content": content}}),
        )
    }

    /// **The effort is a `model_set` notice's or claude's `/effort` receipt's, and nothing
    /// else's** (minor 39). The receipt is the one a hosted run files from claude's recorded
    /// answer to `/effort low` (`fixtures/claude/minor-38-wire.json`'s `output_effort`).
    #[test]
    fn the_effort_is_a_model_set_notices_or_claudes_receipts() {
        let notice = event(
            7,
            EventKind::Notification,
            Source::Daemon,
            serde_json::json!({"notification_type": "model_set", "effort": "high"}),
        );
        assert_eq!(
            effort_fact(&notice),
            Some(Fact {
                value: "high".into(),
                seq: 7
            })
        );
        let receipt = user_line(
            11,
            "<local-command-stdout>Set effort level to low (this session only): Quick, straightforward implementation with minimal overhead</local-command-stdout>",
        );
        assert_eq!(
            effort_fact(&receipt),
            Some(Fact {
                value: "low".into(),
                seq: 11
            })
        );
        for other in [
            user_line(12, "Set effort level to low"),
            user_line(
                13,
                "<local-command-stdout>Effort set to low</local-command-stdout>",
            ),
            event(
                8,
                EventKind::Notification,
                Source::Daemon,
                serde_json::json!({"notification_type": "compacted", "effort": "high"}),
            ),
            event(
                9,
                EventKind::Notification,
                Source::Daemon,
                serde_json::json!({"notification_type": "model_set"}),
            ),
            event(
                10,
                EventKind::UserMessage,
                Source::Sdk,
                serde_json::json!({"effort": "high"}),
            ),
        ] {
            assert_eq!(effort_fact(&other), None, "{other:?}");
        }
    }

    /// **The same strings, through the phone's parser and through this one.**
    ///
    /// Each case is a transcript user line's content; the expected column is what
    /// the iOS app's `LocalCommandLine.parse` then `ModelConfirmation.parse`
    /// produced for it, run on this machine from `ios/CodeConnect/Model/` at
    /// 7c34442 (`set:` / `kept:` and the name, or none). The last five, a model
    /// name in a code span as Claude Code 2.1.319 writes it, are the phone's
    /// `testTheReceiptRuleThePhoneAndTheDaemonShare` (`ios/CodeConnectTests/`), run on 5651749f.
    #[test]
    fn the_model_receipt_reads_every_string_exactly_as_the_phone_does() {
        const E: &str = "\u{1b}";
        let cases: Vec<(String, Option<&str>)> = vec![
            ("<local-command-stdout>Set model to claude-sonnet-5 and saved as your default for new sessions</local-command-stdout>".into(), Some("set:claude-sonnet-5")),
            (format!("<local-command-stdout>{E}[1mKept model as {E}[1mOpus 5{E}[22m</local-command-stdout>"), Some("kept:Opus 5")),
            ("<local-command-stdout>Set model to opus[1m] (claude-opus-5[1m])</local-command-stdout>".into(), Some("set:opus[1m] (claude-opus-5[1m])")),
            ("  \n<local-command-stdout>Set model to sonnet</local-command-stdout>\n".into(), Some("set:sonnet")),
            ("<local-command-stdout>Set model to </local-command-stdout>".into(), None),
            ("<local-command-stdout>Model 'bananas' not found</local-command-stdout>".into(), None),
            ("<command-name>/model</command-name>\n<command-args>sonnet</command-args>".into(), None),
            ("Set model to sonnet".into(), None),
            ("<local-command-stdout>Set model to sonnet".into(), Some("set:sonnet")),
            ("<local-command-stdout>Kept model as\u{a0}Haiku</local-command-stdout>".into(), None),
            ("<local-command-stdout>Set model to \u{a0}Sonnet 5\u{a0} and saved as default</local-command-stdout>".into(), Some("set:Sonnet 5")),
            ("<local-command-stdout>Set model to sonnet\tand saved</local-command-stdout>".into(), Some("set:sonnet\tand saved")),
            (format!("<local-command-stdout>{E}[2~Set model to x</local-command-stdout>"), Some("set:x")),
            (format!("<local-command-stdout>{E}[12\nSet model to x</local-command-stdout>"), Some("set:x")),
            ("<local-command-stdout>Set model to Sonnet\nsecond line</local-command-stdout>".into(), Some("set:Sonnet\nsecond line")),
            ("<local-command-stdout>Set model to x and saved and saved</local-command-stdout>".into(), Some("set:x")),
            ("<local-command-stdout>Kept model as x and saved</local-command-stdout>".into(), Some("kept:x and saved")),
            ("<local-command-caveat>Caveat: Set model to x</local-command-caveat>".into(), None),
            ("".into(), None),
            ("<local-command-stdout></local-command-stdout>".into(), None),
            (format!("<local-command-stdout>Set model to x{E}</local-command-stdout>"), Some("set:x\u{1b}")),
            ("<local-command-stdout>Set model to x\r\n</local-command-stdout>".into(), Some("set:x")),
            ("<local-command-stdout>Set model to Ünïcödé 🚀</local-command-stdout>".into(), Some("set:Ünïcödé 🚀")),
            (format!("<local-command-stdout>{E}[31mSet model to{E}[0m sonnet</local-command-stdout>"), Some("set:sonnet")),
            ("<local-command-stdout>Set model to \u{b}x</local-command-stdout>".into(), Some("set:\u{b}x")),
            ("<local-command-stdout>set model to sonnet</local-command-stdout>".into(), None),
            ("<local-command-stdout>Kept model as </local-command-stdout>".into(), None),
            ("<local-command-stdout>Set model to \u{3000}x\u{3000}</local-command-stdout>".into(), Some("set:x")),
            ("<local-command-stdout>x</local-command-stdout><local-command-stdout>Set model to y</local-command-stdout>".into(), None),
            ("<local-command-stdout> Set model to y</local-command-stdout>".into(), Some("set:y")),
            ("\u{2028}<local-command-stdout>Kept model as y\u{2029}</local-command-stdout>".into(), Some("kept:y")),
            (format!("<local-command-stdout>Set model to {E}[38;2;1;2;3mfable{E}[39m and saved</local-command-stdout>"), Some("set:fable")),
            ("\t<local-command-stdout>Set model to x\t\u{85}</local-command-stdout>".into(), Some("set:x")),
            ("<local-command-stdout>Set model to \u{1680}x\u{200b}</local-command-stdout>".into(), Some("set:x")),
            ("<local-command-stdout>Set model to x\u{85}y</local-command-stdout>".into(), Some("set:x\u{85}y")),
            ("<local-command-stdout>Set model to \u{85}x</local-command-stdout>".into(), Some("set:\u{85}x")),
            ("<local-command-stdout>Set model to \u{180e}x</local-command-stdout>".into(), Some("set:\u{180e}x")),
            ("<local-command-stdout>Set model to \u{c}x</local-command-stdout>".into(), Some("set:\u{c}x")),
            ("<local-command-stdout>Set model to `Opus 5.5` and saved as your default for new sessions</local-command-stdout>".into(), Some("set:Opus 5.5")),
            ("<local-command-stdout>Kept model as `Opus 5.5`</local-command-stdout>".into(), Some("kept:Opus 5.5")),
            ("<local-command-stdout>Set model to ``</local-command-stdout>".into(), Some("set:``")),
            ("<local-command-stdout>Set model to ` `</local-command-stdout>".into(), Some("set: ")),
            ("<local-command-stdout>Set model to `opus` (claude-opus-5[1m])</local-command-stdout>".into(), Some("set:`opus` (claude-opus-5[1m])")),
        ];
        assert_eq!(
            cases.len(),
            43,
            "the table the phone was run on has 43 rows"
        );
        for (content, expected) in &cases {
            let got = model_receipt(content)
                .map(|(kept, name)| format!("{}:{name}", if kept { "kept" } else { "set" }));
            assert_eq!(got.as_deref(), *expected, "content {content:?}");
        }
    }

    /// The phone's `modelFact(of:)`: a `session_start` with a non-empty `model`,
    /// or a `/model` receipt on a user line. Both verbs are a fact about the model
    /// in force.
    #[test]
    fn the_model_comes_from_a_session_start_or_a_receipt() {
        let start = event(
            1,
            EventKind::SessionStart,
            Source::Hook,
            json!({"hook_event_name": "SessionStart", "model": "claude-opus-5[1m]"}),
        );
        assert_eq!(
            model_fact(&start),
            Some(Fact {
                value: "claude-opus-5[1m]".into(),
                seq: 1,
            })
        );
        let kept = user_line(
            7,
            "<local-command-stdout>Kept model as claude-sonnet-5</local-command-stdout>",
        );
        assert_eq!(
            model_fact(&kept),
            Some(Fact {
                value: "claude-sonnet-5".into(),
                seq: 7,
            })
        );
        for silent in [
            event(
                2,
                EventKind::SessionStart,
                Source::Hook,
                json!({"model": ""}),
            ),
            event(
                3,
                EventKind::SessionStart,
                Source::Codex,
                json!({"thread_id": "t"}),
            ),
            event(
                4,
                EventKind::SessionStart,
                Source::Hook,
                json!({"model": 5}),
            ),
            // A receipt is read only off a user line, and only off a string content.
            event(
                5,
                EventKind::AgentMessage,
                Source::Transcript,
                json!({"message": {"content": "<local-command-stdout>Set model to x</local-command-stdout>"}}),
            ),
            event(
                6,
                EventKind::UserMessage,
                Source::Transcript,
                json!({"message": {"content": [{"type": "text", "text": "<local-command-stdout>Set model to x</local-command-stdout>"}]}}),
            ),
        ] {
            assert_eq!(model_fact(&silent), None, "{silent:?}");
        }
    }

    /// The mode is the main agent's: a hook carrying no `agent_id`, or Claude's
    /// own transcript line. A background agent's hook (measured: `bubble`, with an
    /// `effort` of its own) speaks for that agent, never for the run.
    #[test]
    fn only_the_main_agent_decides_the_permission_mode() {
        let main = event(
            3,
            EventKind::ToolCall,
            Source::Hook,
            json!({"hook_event_name": "PreToolUse", "permission_mode": "acceptEdits"}),
        );
        assert_eq!(
            permission_mode_fact(&main),
            Some(Fact {
                value: "acceptEdits".into(),
                seq: 3
            })
        );
        let line = event(
            4,
            EventKind::Other(TRANSCRIPT_PERMISSION_MODE.into()),
            Source::Transcript,
            json!({"type": "permission-mode", "permissionMode": "plan"}),
        );
        assert_eq!(
            permission_mode_fact(&line),
            Some(Fact {
                value: "plan".into(),
                seq: 4
            })
        );
        // A card files its hook under `hook`.
        let card = event(
            5,
            EventKind::ApprovalRequest,
            Source::Hook,
            json!({"card": {"permission_mode": "ignored"}, "hook": {"permission_mode": "default"}}),
        );
        assert_eq!(
            permission_mode_fact(&card).map(|fact| fact.value),
            Some("default".into())
        );

        let fork: serde_json::Value = serde_json::from_str(include_str!(
            "../../../fixtures/claude/askuq-fork-permissionrequest-2.1.286.json"
        ))
        .unwrap();
        assert_eq!(fork["permission_mode"], "bubble", "the premise");
        assert!(fork["agent_id"].is_string(), "the premise");
        for background in [
            event(
                6,
                EventKind::ApprovalRequest,
                Source::Hook,
                json!({"card": {}, "hook": fork}),
            ),
            event(
                7,
                EventKind::Other("hook_PermissionRequest".into()),
                Source::Hook,
                fork.clone(),
            ),
            event(8, EventKind::ToolCall, Source::Hook, fork.clone()),
        ] {
            assert_eq!(permission_mode_fact(&background), None, "{background:?}");
        }
        // Only a hook's input is read for it: the same key on another source is
        // not the agent reporting its mode.
        let quoted = event(
            9,
            EventKind::UserMessage,
            Source::Transcript,
            json!({"permission_mode": "bypassPermissions"}),
        );
        assert_eq!(permission_mode_fact(&quoted), None);
    }

    /// **The effort ends with the run's process** (decision 210): an effort before the run's
    /// end no longer holds, and one after it does, folded in any order.
    #[test]
    fn the_effort_ends_with_the_run() {
        let events = [
            event(
                3,
                EventKind::Notification,
                Source::Daemon,
                json!({"notification_type": "model_set", "effort": "high"}),
            ),
            event(
                5,
                EventKind::SessionEnd,
                Source::Daemon,
                json!({"exit_code": 1, "reason": "Stopped: its process ended"}),
            ),
        ];
        for order in [[0, 1], [1, 0]] {
            let mut facts = SessionFacts::default();
            for index in order {
                facts.observe(&events[index]);
            }
            assert_eq!(facts.effort, None, "{order:?}");
        }
        let mut facts = SessionFacts::default();
        for event in &events {
            facts.observe(event);
        }
        facts.observe(&event(
            8,
            EventKind::Notification,
            Source::Daemon,
            json!({"notification_type": "model_set", "effort": "low"}),
        ));
        assert_eq!(
            facts.effort,
            Some(Fact {
                value: "low".into(),
                seq: 8
            })
        );
    }

    /// **The effort a run's process ended with is kept for the ended run** (decision 210, narrowed): High at the end
    /// is `ended_with`; a relaunched process that names none ends with none, never the earlier High. Folded in order,
    /// as the live path folds; an effort folded after its end is left out (Default), the safe side.
    #[test]
    fn the_effort_a_process_ended_with_is_kept_and_never_carried_on() {
        let effort = |seq, level: &str| {
            event(
                seq,
                EventKind::Notification,
                Source::Daemon,
                json!({"notification_type": "model_set", "effort": level}),
            )
        };
        let end = |seq| {
            event(
                seq,
                EventKind::SessionEnd,
                Source::Daemon,
                json!({"exit_code": 1}),
            )
        };
        let mut facts = SessionFacts::default();
        facts.observe(&effort(3, "high"));
        facts.observe(&end(5));
        assert_eq!(
            facts.ended_with,
            Some(Fact {
                value: "high".into(),
                seq: 3
            })
        );
        assert_eq!(facts.effort, None);
        facts.observe(&end(9));
        assert_eq!(facts.ended_with, None, "the relaunched process named none");
        let mut late = SessionFacts::default();
        late.observe(&end(5));
        late.observe(&effort(3, "high"));
        assert_eq!(
            late.ended_with, None,
            "an effort folded after its end is left out"
        );
    }

    /// Folded in any order, each fact is the newest event's, and a background
    /// agent's hook after the main agent's changes nothing.
    #[test]
    fn the_newest_deciding_event_wins_whatever_the_order() {
        let fork: serde_json::Value = serde_json::from_str(include_str!(
            "../../../fixtures/claude/askuq-fork-permissionrequest-2.1.286.json"
        ))
        .unwrap();
        let events = [
            event(1, EventKind::SessionStart, Source::Hook, json!({"model": "claude-opus-5[1m]", "permission_mode": "default"})),
            user_line(5, "<local-command-stdout>Set model to claude-sonnet-5 and saved</local-command-stdout>"),
            event(6, EventKind::Other(TRANSCRIPT_PERMISSION_MODE.into()), Source::Transcript, json!({"permissionMode": "acceptEdits"})),
            event(9, EventKind::ApprovalRequest, Source::Hook, json!({"card": {}, "hook": fork})),
        ];
        for order in [[0, 1, 2, 3], [3, 2, 1, 0], [2, 0, 3, 1]] {
            let mut facts = SessionFacts::default();
            for index in order {
                facts.observe(&events[index]);
            }
            assert_eq!(
                facts.model.as_ref().map(|m| (m.value.as_str(), m.seq)),
                Some(("claude-sonnet-5", 5))
            );
            assert_eq!(
                facts.permission_mode,
                Some(Fact {
                    value: "acceptEdits".into(),
                    seq: 6
                })
            );
        }
    }

    /// **A Codex run's settings decide its model, its effort and its mode** (minor
    /// 43): the model and the effort as Codex names them; the mode as the menu's, a run
    /// asking nothing reading `full-access` in Plan
    /// too; and a combination no menu mode is, or a report with no effort, decides nothing of
    /// that.
    /// **An Antigravity run's settings** (`acp_settings`, its opening's and each change's current values) decide
    /// its model, effort and mode, each only when it names it: a mode change alone decides the mode alone.
    #[test]
    fn an_antigravity_settings_report_decides_what_it_names() {
        let report = |seq, payload| {
            event(
                seq,
                EventKind::Other(ACP_SETTINGS.into()),
                Source::Acp,
                payload,
            )
        };
        let all = report(
            4,
            json!({"model": "gemini-4-neon", "effort": "high", "mode": "default"}),
        );
        let value = |fact: Option<Fact>| fact.map(|fact| fact.value);
        assert_eq!(value(model_fact(&all)), Some("gemini-4-neon".into()));
        assert_eq!(value(effort_fact(&all)), Some("high".into()));
        assert_eq!(value(permission_mode_fact(&all)), Some("default".into()));
        let mode = report(5, json!({"mode": "plan"}));
        assert_eq!(value(model_fact(&mode)), None);
        assert_eq!(value(effort_fact(&mode)), None);
        assert_eq!(value(permission_mode_fact(&mode)), Some("plan".into()));
    }

    #[test]
    fn a_codex_settings_report_decides_its_model_effort_and_mode() {
        let report = |seq, approval: &str, sandbox: &str, mode: &str, effort: serde_json::Value| {
            event(
                seq,
                EventKind::Other(CODEX_SETTINGS.into()),
                Source::Codex,
                json!({"model": "gpt-6-astra", "effort": effort, "approval_policy": approval,
                       "sandbox": sandbox, "collaboration_mode": mode}),
            )
        };
        for (approval, sandbox, mode, read) in [
            ("on-request", "workspaceWrite", "default", Some("auto")),
            ("on-request", "readOnly", "default", Some("read-only")),
            ("on-request", "workspaceWrite", "plan", Some("plan")),
            ("on-request", "readOnly", "plan", Some("plan")),
            ("never", "dangerFullAccess", "default", Some("full-access")),
            ("never", "dangerFullAccess", "plan", Some("full-access")),
            ("never", "workspaceWrite", "default", None),
            ("on-request", "dangerFullAccess", "default", None),
        ] {
            let decided = permission_mode_fact(&report(4, approval, sandbox, mode, json!("high")));
            assert_eq!(
                decided.map(|fact| fact.value),
                read.map(str::to_string),
                "{approval} {sandbox} {mode}"
            );
        }
        let reported = report(4, "on-request", "workspaceWrite", "default", json!("high"));
        assert_eq!(
            model_fact(&reported).map(|fact| fact.value),
            Some("gpt-6-astra".into())
        );
        assert_eq!(
            effort_fact(&reported).map(|fact| fact.value),
            Some("high".into())
        );
        let no_effort = report(
            5,
            "on-request",
            "workspaceWrite",
            "default",
            serde_json::Value::Null,
        );
        assert_eq!(
            effort_fact(&no_effort),
            None,
            "a report with no effort decides none"
        );
    }

    #[test]
    fn observe_matches_standalone_extractors_across_kinds_sources_and_orders() {
        fn reference_observe(facts: &mut SessionFacts, ev: &Event) {
            if let Some(fact) = model_fact(ev) {
                if ev.kind == EventKind::UserMessage
                    && facts
                        .model_receipt
                        .as_ref()
                        .is_none_or(|held| held.seq < fact.seq)
                {
                    facts.model_receipt = Some(fact.clone());
                }
                if facts.model.as_ref().is_none_or(|held| held.seq < fact.seq) {
                    facts.model = Some(fact);
                }
            }
            if let Some(fact) = permission_mode_fact(ev) {
                if facts
                    .permission_mode
                    .as_ref()
                    .is_none_or(|held| held.seq < fact.seq)
                {
                    facts.permission_mode = Some(fact);
                }
            }
            if ev.kind == EventKind::SessionEnd && ev.seq > facts.ended {
                facts.ended = ev.seq;
                facts.ended_with = None;
                if facts
                    .effort
                    .as_ref()
                    .is_some_and(|held| held.seq < facts.ended)
                {
                    facts.ended_with = if ev.payload.get(crate::event::SWITCHED_TO).is_some() {
                        facts.effort.clone()
                    } else {
                        facts.effort.take()
                    };
                }
            }
            if let Some(fact) = effort_fact(ev) {
                if fact.seq > facts.ended
                    && facts.effort.as_ref().is_none_or(|held| held.seq < fact.seq)
                {
                    facts.effort = Some(fact);
                }
            }
        }

        let corpus = vec![
            // seq == 0 edge case
            event(
                0,
                EventKind::SessionStart,
                Source::Sdk,
                json!({"model": "claude-0", "permissionMode": "default"}),
            ),
            // Hook permission_mode on SessionStart, UserMessage, Notification, SessionEnd, ApprovalRequest
            event(
                1,
                EventKind::SessionStart,
                Source::Hook,
                json!({"model": "claude-1", "permission_mode": "plan"}),
            ),
            event(
                2,
                EventKind::UserMessage,
                Source::Hook,
                json!({
                    "permission_mode": "acceptEdits",
                    "message": {"content": "<local-command-stdout>Set effort level to medium</local-command-stdout>"}
                }),
            ),
            event(
                3,
                EventKind::Notification,
                Source::Hook,
                json!({"notification_type": "model_set", "effort": "high", "permission_mode": "default"}),
            ),
            // SWITCHED_TO: null still counts as present via `.get(SWITCHED_TO).is_some()`
            event(
                4,
                EventKind::SessionEnd,
                Source::Hook,
                json!({"switched_to": null, "permission_mode": "bypassPermissions"}),
            ),
            // ApprovalRequest with hook.agent_id: null still applies
            event(
                5,
                EventKind::ApprovalRequest,
                Source::Hook,
                json!({"hook": {"agent_id": null, "permission_mode": "plan"}}),
            ),
            // CODEX_SETTINGS / ACP_SETTINGS / TRANSCRIPT_PERMISSION_MODE with Source::Hook do NOT fall back to hook permission_mode
            event(
                6,
                EventKind::Other(CODEX_SETTINGS.into()),
                Source::Hook,
                json!({"model": "gpt-x", "effort": "low", "permission_mode": "ignored"}),
            ),
            event(
                7,
                EventKind::Other(ACP_SETTINGS.into()),
                Source::Hook,
                json!({"model": "gemini-x", "permission_mode": "ignored"}),
            ),
            event(
                8,
                EventKind::Other(TRANSCRIPT_PERMISSION_MODE.into()),
                Source::Hook,
                json!({"permission_mode": "ignored"}),
            ),
            // Receipt updating model_receipt independently when model has newer seq
            event(
                12,
                EventKind::SessionStart,
                Source::Sdk,
                json!({"model": "claude-newer", "permissionMode": "default"}),
            ),
            user_line(
                10,
                "<local-command-stdout>Set model to `claude-older` and saved</local-command-stdout>",
            ),
            // Large (>256B) ANSI-decorated local command output exercising heap spill path
            user_line(
                15,
                &format!(
                    "<local-command-stdout>\x1b[38;2;1;2;3mSet model to {}\x1b[0m</local-command-stdout>",
                    "m".repeat(300)
                ),
            ),
            // Ordinary SessionEnd clears effort and preserves ended_with
            event(16, EventKind::SessionEnd, Source::Daemon, json!({"exit_code": 0})),
            // Repeated same-value updates exercising in-place buffer reuse
            event(
                17,
                EventKind::Notification,
                Source::Daemon,
                json!({"notification_type": "model_set", "effort": "high"}),
            ),
            event(
                18,
                EventKind::Notification,
                Source::Daemon,
                json!({"notification_type": "model_set", "effort": "high"}),
            ),
            event(
                19,
                EventKind::Notification,
                Source::Daemon,
                json!({"notification_type": "model_set", "effort": "low"}),
            ),
        ];

        // Forward order
        let mut fast = SessionFacts::default();
        let mut oracle = SessionFacts::default();
        for ev in &corpus {
            fast.observe(ev);
            reference_observe(&mut oracle, ev);
            assert_eq!(fast, oracle, "mismatch after forward seq={}", ev.seq);
        }

        // Reverse order
        let mut fast_rev = SessionFacts::default();
        let mut oracle_rev = SessionFacts::default();
        for ev in corpus.iter().rev() {
            fast_rev.observe(ev);
            reference_observe(&mut oracle_rev, ev);
            assert_eq!(
                fast_rev, oracle_rev,
                "mismatch after reverse seq={}",
                ev.seq
            );
        }

        // Long (>256B) ANSI strip with bare ESC, OSC-like, malformed CSI, and UTF-8
        let long_ansi = format!(
            "<local-command-stdout>\x1b[1mSet model to {}ü🚀\x1b[12\n\x1b</local-command-stdout>",
            "x".repeat(270)
        );
        let parsed = model_receipt(&long_ansi);
        assert_eq!(
            parsed,
            Some((false, format!("{}ü🚀\n\x1b", "x".repeat(270))))
        );
    }
}
