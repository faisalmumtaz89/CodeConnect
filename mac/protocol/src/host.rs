//! The protocol between ccd and the agent host it runs for each Claude or Antigravity run.
//!
//! One JSON object per line over the run's unix socket, whole lines only. ccd's first
//! line on every connection is [`ToHost::Attach`] with its committed cursor. The host
//! replays every later message in order, then sends one [`FromHost::State`]. Every
//! message the host sends carries a sequence number, and the host keeps each one until
//! ccd acknowledges it with [`ToHost::Ack`], which ccd sends only once what the message
//! produced is committed. Every command carries a uuid ccd minted, and its
//! [`FromHost::Outcome`] names that uuid.
//!
//! The host's own record is [`HostFile`], `host.json` in the run's folder. ccd reads its
//! protocol version before attaching and stops a host whose version it does not know.
//! Changes are additive only.
//!
//! `fixtures/host/messages.jsonl` holds a line of every message, emitted by this
//! module's tests. It is the fixture for the agent host's side of the same lines.
//!
//! An Antigravity run's host speaks the Agent Client Protocol to `agy acp` and sends each
//! message agy writes as [`FromHost::Acp`]; its permission requests and the commands that
//! drive it are the lines a Claude run's are.

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::agent::AgentKind;

/// The version the host writes into `host.json`. A new host is admitted only at this
/// version, but a restarted ccd attaches a running host again without reading it: a change
/// to this version brings with it, in the same change, the stop for a host still running
/// the old one (P0 H9).
pub const HOST_PROTOCOL_VERSION: u32 = 1;

/// `host.json`, created by the host exclusively, so a second host for the same run
/// exits. Its start time is not here: ccd reads the host's birth identity from the
/// kernel ([`crate::proc_identity`]), the form a process cannot write for itself. claude
/// runs in the host's process group, whose id is `host_pid`, and ccd reaches it through
/// that group alone.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HostFile {
    pub protocol_version: u32,
    pub host_pid: i32,
}

/// A line ccd sends the host. `Start` is the large one and goes once per run, a line at a time, so its size costs
/// nothing worth an indirection at every place that builds or reads one.
#[allow(clippy::large_enum_variant)]
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ToHost {
    /// The first line of every connection: `after` is ccd's committed cursor, 0 for
    /// none. A newer connection replaces an older one.
    Attach {
        after: u64,
    },
    /// Every message up to `seq` is committed and may be dropped.
    Ack {
        seq: u64,
    },
    /// Starts the run's one `query()` with its first message, or, when `prompt` is empty, with
    /// none: the run then waits for the person's first `say`.
    Start {
        uuid: String,
        options: StartOptions,
        prompt: String,
    },
    /// One message into Claude's input, stamped with `uuid`, so the echo,
    /// `command_lifecycle` and `user_message_uuids` name the command itself.
    Say {
        uuid: String,
        text: String,
    },
    /// The line that wakes the run's agent for its mail, `text` being the fixed nudge: one
    /// more message into Claude's input, stamped with `uuid` and marked as a background
    /// notification, not the person's words. Queued with the person's messages, answered as
    /// a `say` is.
    Wake {
        uuid: String,
        text: String,
    },
    /// The answer to the permission request `tool_use_id`.
    Answer {
        uuid: String,
        tool_use_id: String,
        decision: Decision,
    },
    /// The model, the effort, or both in that order, for the rest of the session. ccd sends
    /// one of the two per line, so each outcome is one change.
    SetModel {
        uuid: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        model: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        effort: Option<String>,
    },
    SetMode {
        uuid: String,
        mode: String,
    },
    /// The app's Stop of the turn `turn_id`, its `system/init` uuid: the host interrupts it, and nothing queued runs
    /// after it, only while that turn is the one claude is running; any other is refused.
    Interrupt {
        uuid: String,
        turn_id: String,
    },
    /// Ends the run: the host interrupts, ends Claude's input and closes the query.
    Stop {
        uuid: String,
    },
}

/// What the run's `query()` is started with.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StartOptions {
    /// The agent the run runs. Absent, Claude: every start before Antigravity is one.
    #[serde(default, skip_serializing_if = "AgentKind::is_claude")]
    pub agent: AgentKind,
    pub cwd: String,
    /// The path of the agent's binary the probe found, whichever agent `agent` names: claude,
    /// or Antigravity's `agy`. Named for the one agent it was first for.
    pub claude_path: String,
    /// The mode the app chose. Absent, `query()` is given none, and claude picks its
    /// starting mode itself: the person's `defaultMode`, else its own default.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub permission_mode: Option<String>,
    pub trust: Trust,
    /// The Claude session to continue.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resume: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    /// The effort claude starts at (`--effort`): a relaunch's, the effort the run ended with. Absent, claude's own
    /// default. A host that predates it ignores it, and claude starts at its default.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    /// A new worktree for claude to make and start in, as `claude --worktree <name>`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub worktree: Option<String>,
    /// Folders the agent may read beside its own (claude's `additionalDirectories`, `--add-dir`; agy's
    /// session `additionalDirectories`): the run's uploads folder (minor 50), so a file sent with a
    /// message is read without a card. A host that predates it ignores it, and such a file asks first.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub additional_directories: Vec<String>,
    /// CodeConnect's mail server, run by Claude as a stdio MCP server.
    pub mail: McpCommand,
}

/// The person's answer to "trust this folder?".
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Trust {
    Trusted,
    NotTrusted,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct McpCommand {
    pub command: String,
    pub args: Vec<String>,
}

/// An answer to a permission request, as the SDK's `PermissionResult` takes it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "behavior", rename_all = "snake_case")]
pub enum Decision {
    Allow {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        updated_input: Option<Value>,
        /// The SDK's `updatedPermissions` for "Allow for this session": claude's own allow
        /// rules for this request, each with the session as its destination, never a settings
        /// file.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        updated_permissions: Option<Value>,
    },
    Deny {
        message: String,
        /// The deny also ends claude's turn, as the person's deny of a main-conversation call does.
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        interrupt: bool,
    },
}

/// A line the host sends ccd. Each carries its sequence number.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum FromHost {
    /// A message the SDK yielded, untouched but for a `system/commands_changed`'s
    /// claude.ai connectors' commands, which the host leaves out as it does from the
    /// initialize answer's.
    Sdk { seq: u64, message: Value },
    /// A message `agy acp` wrote, untouched: a `session/update` notification, or the reply
    /// to a `session/prompt`. Its permission requests come as [`FromHost::Permission`].
    /// `turn` is the uuid of the command whose prompt was running (the `start`'s or a
    /// `say`'s): the turn an `interrupt` names.
    Acp {
        seq: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        turn: Option<String>,
        message: Value,
    },
    /// A `canUseTool` call, held in the host until it is answered or withdrawn.
    Permission {
        seq: u64,
        request: PermissionRequest,
    },
    /// The request's signal aborted: its card closes.
    Withdrawn { seq: u64, tool_use_id: String },
    /// What became of command `uuid`.
    Outcome {
        seq: u64,
        uuid: String,
        status: OutcomeStatus,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        detail: Option<String>,
        /// On `start`'s outcome: the SDK's initialize answer.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        initialize: Option<InitializeAnswer>,
        /// On `interrupt`'s outcome: the uuids its receipt lists as cancelled.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cancelled: Option<Vec<String>>,
        /// On `interrupt`'s outcome: the stopped turn's `result.terminal_reason` (`aborted_tools`,
        /// `aborted_streaming`, `completed`, …).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        terminal_reason: Option<String>,
    },
    /// Sent once after every replay, so it is never older than anything replayed.
    State {
        seq: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        session_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        model: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        effort: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        permission_mode: Option<String>,
        /// The permission requests still waiting for an answer.
        pending: Vec<PermissionRequest>,
    },
    /// Claude ended. The host exits once this is acknowledged.
    Exited {
        seq: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        code: Option<i32>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        signal: Option<String>,
    },
}

/// Single-pass streaming deserializer for [`FromHost`].
///
/// Serde's derived `#[serde(tag = "type")]` buffers the entire JSON object —
/// including nested `message: Value` subtrees — into an intermediate `Content`
/// tree before replaying it into the target variant. Because every field name
/// across all seven variants has a single unambiguous Rust type, deserializing
/// directly from `MapAccess` accepts keys in any order with zero `Content`
/// buffering and smaller generated code.
impl<'de> Deserialize<'de> for FromHost {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: serde::Deserializer<'de>,
    {
        use serde::de::{Error as DeError, IgnoredAny, MapAccess, Visitor as DeVisitor};

        #[derive(Clone, Copy, PartialEq, Eq)]
        enum Tag {
            Sdk,
            Acp,
            Permission,
            Withdrawn,
            Outcome,
            State,
            Exited,
        }

        const VARIANTS: &[&str] = &[
            "sdk",
            "acp",
            "permission",
            "withdrawn",
            "outcome",
            "state",
            "exited",
        ];

        impl<'de> Deserialize<'de> for Tag {
            fn deserialize<D2: serde::Deserializer<'de>>(d: D2) -> Result<Self, D2::Error> {
                struct TagVisitor;
                impl<'de> DeVisitor<'de> for TagVisitor {
                    type Value = Tag;
                    fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                        f.write_str("a FromHost type tag")
                    }
                    fn visit_str<E: DeError>(self, v: &str) -> Result<Tag, E> {
                        match v {
                            "sdk" => Ok(Tag::Sdk),
                            "acp" => Ok(Tag::Acp),
                            "permission" => Ok(Tag::Permission),
                            "withdrawn" => Ok(Tag::Withdrawn),
                            "outcome" => Ok(Tag::Outcome),
                            "state" => Ok(Tag::State),
                            "exited" => Ok(Tag::Exited),
                            other => Err(E::unknown_variant(other, VARIANTS)),
                        }
                    }
                }
                d.deserialize_str(TagVisitor)
            }
        }

        enum Field {
            Type,
            Seq,
            Message,
            Turn,
            Request,
            ToolUseId,
            Uuid,
            Status,
            Detail,
            Initialize,
            Cancelled,
            TerminalReason,
            SessionId,
            Model,
            Effort,
            PermissionMode,
            Pending,
            Code,
            Signal,
            Ignore,
        }

        impl<'de> Deserialize<'de> for Field {
            fn deserialize<D2: serde::Deserializer<'de>>(d: D2) -> Result<Self, D2::Error> {
                struct FieldVisitor;
                impl<'de> DeVisitor<'de> for FieldVisitor {
                    type Value = Field;
                    fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                        f.write_str("a FromHost field name")
                    }
                    fn visit_str<E: DeError>(self, v: &str) -> Result<Field, E> {
                        Ok(match v {
                            "type" => Field::Type,
                            "seq" => Field::Seq,
                            "message" => Field::Message,
                            "turn" => Field::Turn,
                            "request" => Field::Request,
                            "tool_use_id" => Field::ToolUseId,
                            "uuid" => Field::Uuid,
                            "status" => Field::Status,
                            "detail" => Field::Detail,
                            "initialize" => Field::Initialize,
                            "cancelled" => Field::Cancelled,
                            "terminal_reason" => Field::TerminalReason,
                            "session_id" => Field::SessionId,
                            "model" => Field::Model,
                            "effort" => Field::Effort,
                            "permission_mode" => Field::PermissionMode,
                            "pending" => Field::Pending,
                            "code" => Field::Code,
                            "signal" => Field::Signal,
                            _ => Field::Ignore,
                        })
                    }
                }
                d.deserialize_identifier(FieldVisitor)
            }
        }

        #[derive(Default)]
        struct Slots {
            message: Option<Value>,
            turn: Option<Option<String>>,
            request: Option<PermissionRequest>,
            tool_use_id: Option<String>,
            uuid: Option<String>,
            status: Option<OutcomeStatus>,
            detail: Option<Option<String>>,
            initialize: Option<Option<InitializeAnswer>>,
            cancelled: Option<Option<Vec<String>>>,
            terminal_reason: Option<Option<String>>,
            session_id: Option<Option<String>>,
            model: Option<Option<String>>,
            effort: Option<Option<String>>,
            permission_mode: Option<Option<String>>,
            pending: Option<Vec<PermissionRequest>>,
            code: Option<Option<i32>>,
            signal: Option<Option<String>>,
        }

        enum DeferredErr {
            Duplicate(&'static str),
            Json(serde_json::Error),
        }

        #[cold]
        #[inline(never)]
        fn apply_deferred(
            tag: Tag,
            deferred: Vec<(Field, Value)>,
            slots: &mut Slots,
        ) -> Result<(), DeferredErr> {
            for (field, val) in deferred {
                match (tag, field) {
                    (Tag::Sdk | Tag::Acp, Field::Message) => {
                        if slots.message.is_some() {
                            return Err(DeferredErr::Duplicate("message"));
                        }
                        slots.message = Some(val);
                    }
                    (Tag::Acp, Field::Turn) => {
                        if slots.turn.is_some() {
                            return Err(DeferredErr::Duplicate("turn"));
                        }
                        slots.turn = Some(serde_json::from_value(val).map_err(DeferredErr::Json)?);
                    }
                    (Tag::Permission, Field::Request) => {
                        if slots.request.is_some() {
                            return Err(DeferredErr::Duplicate("request"));
                        }
                        slots.request =
                            Some(serde_json::from_value(val).map_err(DeferredErr::Json)?);
                    }
                    (Tag::Withdrawn, Field::ToolUseId) => {
                        if slots.tool_use_id.is_some() {
                            return Err(DeferredErr::Duplicate("tool_use_id"));
                        }
                        slots.tool_use_id =
                            Some(serde_json::from_value(val).map_err(DeferredErr::Json)?);
                    }
                    (Tag::Outcome, Field::Uuid) => {
                        if slots.uuid.is_some() {
                            return Err(DeferredErr::Duplicate("uuid"));
                        }
                        slots.uuid = Some(serde_json::from_value(val).map_err(DeferredErr::Json)?);
                    }
                    (Tag::Outcome, Field::Status) => {
                        if slots.status.is_some() {
                            return Err(DeferredErr::Duplicate("status"));
                        }
                        slots.status =
                            Some(serde_json::from_value(val).map_err(DeferredErr::Json)?);
                    }
                    (Tag::Outcome, Field::Detail) => {
                        if slots.detail.is_some() {
                            return Err(DeferredErr::Duplicate("detail"));
                        }
                        slots.detail =
                            Some(serde_json::from_value(val).map_err(DeferredErr::Json)?);
                    }
                    (Tag::Outcome, Field::Initialize) => {
                        if slots.initialize.is_some() {
                            return Err(DeferredErr::Duplicate("initialize"));
                        }
                        slots.initialize =
                            Some(serde_json::from_value(val).map_err(DeferredErr::Json)?);
                    }
                    (Tag::Outcome, Field::Cancelled) => {
                        if slots.cancelled.is_some() {
                            return Err(DeferredErr::Duplicate("cancelled"));
                        }
                        slots.cancelled =
                            Some(serde_json::from_value(val).map_err(DeferredErr::Json)?);
                    }
                    (Tag::Outcome, Field::TerminalReason) => {
                        if slots.terminal_reason.is_some() {
                            return Err(DeferredErr::Duplicate("terminal_reason"));
                        }
                        slots.terminal_reason =
                            Some(serde_json::from_value(val).map_err(DeferredErr::Json)?);
                    }
                    (Tag::State, Field::SessionId) => {
                        if slots.session_id.is_some() {
                            return Err(DeferredErr::Duplicate("session_id"));
                        }
                        slots.session_id =
                            Some(serde_json::from_value(val).map_err(DeferredErr::Json)?);
                    }
                    (Tag::State, Field::Model) => {
                        if slots.model.is_some() {
                            return Err(DeferredErr::Duplicate("model"));
                        }
                        slots.model = Some(serde_json::from_value(val).map_err(DeferredErr::Json)?);
                    }
                    (Tag::State, Field::Effort) => {
                        if slots.effort.is_some() {
                            return Err(DeferredErr::Duplicate("effort"));
                        }
                        slots.effort =
                            Some(serde_json::from_value(val).map_err(DeferredErr::Json)?);
                    }
                    (Tag::State, Field::PermissionMode) => {
                        if slots.permission_mode.is_some() {
                            return Err(DeferredErr::Duplicate("permission_mode"));
                        }
                        slots.permission_mode =
                            Some(serde_json::from_value(val).map_err(DeferredErr::Json)?);
                    }
                    (Tag::State, Field::Pending) => {
                        if slots.pending.is_some() {
                            return Err(DeferredErr::Duplicate("pending"));
                        }
                        slots.pending =
                            Some(serde_json::from_value(val).map_err(DeferredErr::Json)?);
                    }
                    (Tag::Exited, Field::Code) => {
                        if slots.code.is_some() {
                            return Err(DeferredErr::Duplicate("code"));
                        }
                        slots.code = Some(serde_json::from_value(val).map_err(DeferredErr::Json)?);
                    }
                    (Tag::Exited, Field::Signal) => {
                        if slots.signal.is_some() {
                            return Err(DeferredErr::Duplicate("signal"));
                        }
                        slots.signal =
                            Some(serde_json::from_value(val).map_err(DeferredErr::Json)?);
                    }
                    // Foreign fields belonging to other variants are ignored.
                    _ => {}
                }
            }
            Ok(())
        }

        struct FromHostVisitor;

        impl<'de> DeVisitor<'de> for FromHostVisitor {
            type Value = FromHost;

            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a FromHost JSON object")
            }

            fn visit_map<A>(self, mut map: A) -> Result<Self::Value, A::Error>
            where
                A: MapAccess<'de>,
            {
                let mut tag: Option<Tag> = None;
                let mut seq: Option<u64> = None;
                let mut slots = Slots::default();
                // Only populated when a variant-specific field arrives before `"type"`
                // (e.g., `serde_json::from_value` whose `BTreeMap` sorts keys alphabetically).
                // On wire JSON where `"type"` is emitted first, this stays empty (zero alloc).
                let mut deferred: Vec<(Field, Value)> = Vec::new();

                while let Some(field) = map.next_key::<Field>()? {
                    match field {
                        Field::Type => {
                            if tag.is_some() {
                                return Err(DeError::duplicate_field("type"));
                            }
                            tag = Some(map.next_value()?);
                        }
                        Field::Seq => {
                            if seq.is_some() {
                                return Err(DeError::duplicate_field("seq"));
                            }
                            seq = Some(map.next_value()?);
                        }
                        Field::Ignore => {
                            let _: IgnoredAny = map.next_value()?;
                        }
                        other if tag.is_none() => {
                            deferred.push((other, map.next_value()?));
                        }
                        Field::Message if matches!(tag, Some(Tag::Sdk | Tag::Acp)) => {
                            if slots.message.is_some() {
                                return Err(DeError::duplicate_field("message"));
                            }
                            slots.message = Some(map.next_value()?);
                        }
                        Field::Turn if matches!(tag, Some(Tag::Acp)) => {
                            if slots.turn.is_some() {
                                return Err(DeError::duplicate_field("turn"));
                            }
                            slots.turn = Some(map.next_value()?);
                        }
                        Field::Request if matches!(tag, Some(Tag::Permission)) => {
                            if slots.request.is_some() {
                                return Err(DeError::duplicate_field("request"));
                            }
                            slots.request = Some(map.next_value()?);
                        }
                        Field::ToolUseId if matches!(tag, Some(Tag::Withdrawn)) => {
                            if slots.tool_use_id.is_some() {
                                return Err(DeError::duplicate_field("tool_use_id"));
                            }
                            slots.tool_use_id = Some(map.next_value()?);
                        }
                        Field::Uuid if matches!(tag, Some(Tag::Outcome)) => {
                            if slots.uuid.is_some() {
                                return Err(DeError::duplicate_field("uuid"));
                            }
                            slots.uuid = Some(map.next_value()?);
                        }
                        Field::Status if matches!(tag, Some(Tag::Outcome)) => {
                            if slots.status.is_some() {
                                return Err(DeError::duplicate_field("status"));
                            }
                            slots.status = Some(map.next_value()?);
                        }
                        Field::Detail if matches!(tag, Some(Tag::Outcome)) => {
                            if slots.detail.is_some() {
                                return Err(DeError::duplicate_field("detail"));
                            }
                            slots.detail = Some(map.next_value()?);
                        }
                        Field::Initialize if matches!(tag, Some(Tag::Outcome)) => {
                            if slots.initialize.is_some() {
                                return Err(DeError::duplicate_field("initialize"));
                            }
                            slots.initialize = Some(map.next_value()?);
                        }
                        Field::Cancelled if matches!(tag, Some(Tag::Outcome)) => {
                            if slots.cancelled.is_some() {
                                return Err(DeError::duplicate_field("cancelled"));
                            }
                            slots.cancelled = Some(map.next_value()?);
                        }
                        Field::TerminalReason if matches!(tag, Some(Tag::Outcome)) => {
                            if slots.terminal_reason.is_some() {
                                return Err(DeError::duplicate_field("terminal_reason"));
                            }
                            slots.terminal_reason = Some(map.next_value()?);
                        }
                        Field::SessionId if matches!(tag, Some(Tag::State)) => {
                            if slots.session_id.is_some() {
                                return Err(DeError::duplicate_field("session_id"));
                            }
                            slots.session_id = Some(map.next_value()?);
                        }
                        Field::Model if matches!(tag, Some(Tag::State)) => {
                            if slots.model.is_some() {
                                return Err(DeError::duplicate_field("model"));
                            }
                            slots.model = Some(map.next_value()?);
                        }
                        Field::Effort if matches!(tag, Some(Tag::State)) => {
                            if slots.effort.is_some() {
                                return Err(DeError::duplicate_field("effort"));
                            }
                            slots.effort = Some(map.next_value()?);
                        }
                        Field::PermissionMode if matches!(tag, Some(Tag::State)) => {
                            if slots.permission_mode.is_some() {
                                return Err(DeError::duplicate_field("permission_mode"));
                            }
                            slots.permission_mode = Some(map.next_value()?);
                        }
                        Field::Pending if matches!(tag, Some(Tag::State)) => {
                            if slots.pending.is_some() {
                                return Err(DeError::duplicate_field("pending"));
                            }
                            slots.pending = Some(map.next_value()?);
                        }
                        Field::Code if matches!(tag, Some(Tag::Exited)) => {
                            if slots.code.is_some() {
                                return Err(DeError::duplicate_field("code"));
                            }
                            slots.code = Some(map.next_value()?);
                        }
                        Field::Signal if matches!(tag, Some(Tag::Exited)) => {
                            if slots.signal.is_some() {
                                return Err(DeError::duplicate_field("signal"));
                            }
                            slots.signal = Some(map.next_value()?);
                        }
                        _ => {
                            let _: IgnoredAny = map.next_value()?;
                        }
                    }
                }

                let tag = tag.ok_or_else(|| DeError::missing_field("type"))?;
                if !deferred.is_empty() {
                    apply_deferred(tag, deferred, &mut slots).map_err(|err| match err {
                        DeferredErr::Duplicate(field) => DeError::duplicate_field(field),
                        DeferredErr::Json(err) => DeError::custom(err),
                    })?;
                }
                let seq = seq.ok_or_else(|| DeError::missing_field("seq"))?;
                Ok(match tag {
                    Tag::Sdk => FromHost::Sdk {
                        seq,
                        message: slots
                            .message
                            .ok_or_else(|| DeError::missing_field("message"))?,
                    },
                    Tag::Acp => FromHost::Acp {
                        seq,
                        turn: slots.turn.flatten(),
                        message: slots
                            .message
                            .ok_or_else(|| DeError::missing_field("message"))?,
                    },
                    Tag::Permission => FromHost::Permission {
                        seq,
                        request: slots
                            .request
                            .ok_or_else(|| DeError::missing_field("request"))?,
                    },
                    Tag::Withdrawn => FromHost::Withdrawn {
                        seq,
                        tool_use_id: slots
                            .tool_use_id
                            .ok_or_else(|| DeError::missing_field("tool_use_id"))?,
                    },
                    Tag::Outcome => FromHost::Outcome {
                        seq,
                        uuid: slots.uuid.ok_or_else(|| DeError::missing_field("uuid"))?,
                        status: slots
                            .status
                            .ok_or_else(|| DeError::missing_field("status"))?,
                        detail: slots.detail.flatten(),
                        initialize: slots.initialize.flatten(),
                        cancelled: slots.cancelled.flatten(),
                        terminal_reason: slots.terminal_reason.flatten(),
                    },
                    Tag::State => FromHost::State {
                        seq,
                        session_id: slots.session_id.flatten(),
                        model: slots.model.flatten(),
                        effort: slots.effort.flatten(),
                        permission_mode: slots.permission_mode.flatten(),
                        pending: slots
                            .pending
                            .ok_or_else(|| DeError::missing_field("pending"))?,
                    },
                    Tag::Exited => FromHost::Exited {
                        seq,
                        code: slots.code.flatten(),
                        signal: slots.signal.flatten(),
                    },
                })
            }
        }

        deserializer.deserialize_map(FromHostVisitor)
    }
}

/// A `canUseTool` call. `input` is the one the card's hash covers. `options` is the
/// call's options object as the SDK gives it, without its abort signal, its tool-use id
/// and its control request id: an answer goes by `tool_use_id` alone.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PermissionRequest {
    pub tool_use_id: String,
    pub tool_name: String,
    pub input: Value,
    pub options: Value,
}

/// The tool whose permission request is a question to the person, not a
/// permission. Matched by name only: its options are never inspected to decide.
pub const ASK_USER_QUESTION: &str = "AskUserQuestion";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OutcomeStatus {
    Done,
    Refused,
}

/// The SDK's initialize answer, as far as ccd keeps it, or an Antigravity run's menus in its shape.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct InitializeAnswer {
    /// The SDK's command list, as it gives it but for the claude.ai connectors' commands
    /// (named `claude.ai <connector>:<prompt> (MCP)`), which the host leaves out: they name
    /// the account's connected services.
    pub commands: Vec<Value>,
    /// The SDK's model list, as it gives it.
    pub models: Vec<Value>,
    pub account: Account,
    /// The version of the claude that answered.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub claude_code_version: Option<String>,
    /// An Antigravity run's modes, as agy's `mode` option offers them (`{value, label}`); its models are agy's model
    /// families in Claude's shape (`value`, `displayName`, `supportedEffortLevels`). Empty for Claude.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub modes: Vec<Value>,
}

/// Of the account, only which provider Claude uses. Every other key the SDK gives (the
/// email, the organization and the rest) has no field here, so it is dropped when a
/// line is read.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Account {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub api_provider: Option<String>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const GOLDEN: &str = include_str!("../../../fixtures/host/messages.jsonl");

    fn to_host_name(message: &ToHost) -> &'static str {
        match message {
            ToHost::Attach { .. } => "attach",
            ToHost::Ack { .. } => "ack",
            ToHost::Start { .. } => "start",
            ToHost::Say { .. } => "say",
            ToHost::Wake { .. } => "wake",
            ToHost::Answer { .. } => "answer",
            ToHost::SetModel { .. } => "set_model",
            ToHost::SetMode { .. } => "set_mode",
            ToHost::Interrupt { .. } => "interrupt",
            ToHost::Stop { .. } => "stop",
        }
    }

    fn from_host_name(message: &FromHost) -> &'static str {
        match message {
            FromHost::Sdk { .. } => "sdk",
            FromHost::Acp { .. } => "acp",
            FromHost::Permission { .. } => "permission",
            FromHost::Withdrawn { .. } => "withdrawn",
            FromHost::Outcome { .. } => "outcome",
            FromHost::State { .. } => "state",
            FromHost::Exited { .. } => "exited",
        }
    }

    const TO_HOST: [&str; 10] = [
        "attach",
        "ack",
        "start",
        "say",
        "wake",
        "answer",
        "set_model",
        "set_mode",
        "interrupt",
        "stop",
    ];
    const FROM_HOST: [&str; 7] = [
        "sdk",
        "acp",
        "permission",
        "withdrawn",
        "outcome",
        "state",
        "exited",
    ];

    fn request() -> PermissionRequest {
        PermissionRequest {
            tool_use_id: "toolu_01".into(),
            tool_name: "Bash".into(),
            input: json!({"command": "cargo test", "description": "Run the tests"}),
            options: json!({"title": "Claude wants to run cargo test", "displayName": "Run command"}),
        }
    }

    fn mail() -> McpCommand {
        McpCommand {
            command: "/Users/person/.codeconnect/bin/codeconnect".into(),
            args: vec![
                "mcp".into(),
                "--session-uid".into(),
                "01ABCDEFGHJKMNPQRSTVWXYZ00".into(),
                "--socket".into(),
                "/Users/person/.codeconnect/ccd.sock".into(),
            ],
        }
    }

    /// One value of every message, in the order of `fixtures/host/messages.jsonl`.
    fn lines() -> Vec<(&'static str, Value)> {
        let to = |message: ToHost| ("to_host", serde_json::to_value(message).unwrap());
        let from = |message: FromHost| ("from_host", serde_json::to_value(message).unwrap());
        vec![
            to(ToHost::Attach { after: 0 }),
            to(ToHost::Ack { seq: 7 }),
            to(ToHost::Start {
                uuid: "c-start".into(),
                options: StartOptions {
                    agent: AgentKind::Claude,
                    cwd: "/Users/person/project".into(),
                    claude_path: "/Users/person/.local/bin/claude".into(),
                    permission_mode: None,
                    trust: Trust::Trusted,
                    resume: None,
                    model: None,
                    effort: None,
                    worktree: Some("feature-x".into()),
                    additional_directories: vec![
                        "/Users/person/.codeconnect/uploads/01ABCDEFGHJKMNPQRSTVWXYZ00".into(),
                    ],
                    mail: mail(),
                },
                prompt: "fix the tests".into(),
            }),
            to(ToHost::Start {
                uuid: "c-continue".into(),
                options: StartOptions {
                    agent: AgentKind::Claude,
                    cwd: "/Users/person/project".into(),
                    claude_path: "/Users/person/.local/bin/claude".into(),
                    permission_mode: Some("acceptEdits".into()),
                    trust: Trust::NotTrusted,
                    resume: Some("5f0c1e2a-0000-4000-8000-000000000001".into()),
                    model: Some("opus".into()),
                    effort: Some("high".into()),
                    worktree: None,
                    additional_directories: Vec::new(),
                    mail: mail(),
                },
                prompt: "and the docs".into(),
            }),
            to(ToHost::Start {
                uuid: "c-antigravity".into(),
                options: StartOptions {
                    agent: AgentKind::Antigravity,
                    cwd: "/Users/person/project".into(),
                    claude_path: "/Users/person/.local/bin/agy".into(),
                    permission_mode: None,
                    trust: Trust::Trusted,
                    resume: None,
                    model: None,
                    effort: None,
                    worktree: None,
                    additional_directories: Vec::new(),
                    mail: mail(),
                },
                prompt: "fix the tests".into(),
            }),
            to(ToHost::Say {
                uuid: "c-say".into(),
                text: "also the README".into(),
            }),
            to(ToHost::Wake {
                uuid: "c-wake".into(),
                text: crate::ipc::MAIL_NUDGE_ACT.into(),
            }),
            to(ToHost::Answer {
                uuid: "c-allow".into(),
                tool_use_id: "toolu_01".into(),
                decision: Decision::Allow {
                    updated_input: Some(json!({"command": "cargo test"})),
                    updated_permissions: Some(json!([{"type": "addRules",
                        "rules": [{"toolName": "Bash", "ruleContent": "cargo test"}],
                        "behavior": "allow", "destination": "session"}])),
                },
            }),
            to(ToHost::Answer {
                uuid: "c-allow-plain".into(),
                tool_use_id: "toolu_03".into(),
                decision: Decision::Allow {
                    updated_input: None,
                    updated_permissions: None,
                },
            }),
            to(ToHost::Answer {
                uuid: "c-deny".into(),
                tool_use_id: "toolu_02".into(),
                decision: Decision::Deny {
                    message: "Not now".into(),
                    interrupt: true,
                },
            }),
            to(ToHost::SetModel {
                uuid: "c-model".into(),
                model: Some("sonnet".into()),
                effort: Some("high".into()),
            }),
            to(ToHost::SetMode {
                uuid: "c-mode".into(),
                mode: "plan".into(),
            }),
            to(ToHost::Interrupt {
                uuid: "c-interrupt".into(),
                turn_id: "9d1f0000-0000-4000-8000-000000000002".into(),
            }),
            to(ToHost::Stop {
                uuid: "c-stop".into(),
            }),
            from(FromHost::Sdk {
                seq: 1,
                message: json!({"type": "system", "subtype": "init", "session_id": "5f0c1e2a-0000-4000-8000-000000000001", "uuid": "9d1f0000-0000-4000-8000-000000000002"}),
            }),
            from(FromHost::Acp {
                seq: 1,
                turn: Some("c-say".into()),
                message: json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "sess-1", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Done."}}}}),
            }),
            from(FromHost::Acp {
                seq: 2,
                turn: None,
                message: json!({"jsonrpc": "2.0", "id": 3, "result": {"stopReason": "end_turn"}}),
            }),
            from(FromHost::Permission {
                seq: 2,
                request: request(),
            }),
            from(FromHost::Withdrawn {
                seq: 3,
                tool_use_id: "toolu_01".into(),
            }),
            from(FromHost::Outcome {
                seq: 4,
                uuid: "c-start".into(),
                status: OutcomeStatus::Done,
                detail: None,
                initialize: Some(InitializeAnswer {
                    commands: vec![
                        json!({"name": "compact", "description": "Clear conversation history but keep a summary in context", "argumentHint": "<optional custom summarization instructions>"}),
                    ],
                    models: vec![
                        json!({"value": "default", "displayName": "Default (recommended)", "description": "Opus for complex tasks", "supportsEffort": true, "supportedEffortLevels": ["low", "medium", "high"]}),
                    ],
                    account: Account {
                        api_provider: Some("firstParty".into()),
                    },
                    claude_code_version: Some("2.1.322".into()),
                    modes: Vec::new(),
                }),
                cancelled: None,
                terminal_reason: None,
            }),
            from(FromHost::Outcome {
                seq: 5,
                uuid: "c-interrupt".into(),
                status: OutcomeStatus::Done,
                detail: None,
                initialize: None,
                cancelled: Some(vec!["c-say".into()]),
                terminal_reason: Some("aborted_tools".into()),
            }),
            from(FromHost::Outcome {
                seq: 6,
                uuid: "c-mode".into(),
                status: OutcomeStatus::Refused,
                detail: Some("no such permission mode: plann".into()),
                initialize: None,
                cancelled: None,
                terminal_reason: None,
            }),
            from(FromHost::State {
                seq: 7,
                session_id: Some("5f0c1e2a-0000-4000-8000-000000000001".into()),
                model: Some("sonnet".into()),
                effort: Some("high".into()),
                permission_mode: Some("default".into()),
                pending: vec![request()],
            }),
            from(FromHost::Exited {
                seq: 8,
                code: Some(0),
                signal: None,
            }),
            from(FromHost::Exited {
                seq: 9,
                code: None,
                signal: Some("SIGTERM".into()),
            }),
            (
                "host_json",
                serde_json::to_value(HostFile {
                    protocol_version: HOST_PROTOCOL_VERSION,
                    host_pid: 4242,
                })
                .unwrap(),
            ),
        ]
    }

    fn derived() -> Vec<Value> {
        lines()
            .into_iter()
            .map(|(dir, message)| json!({"dir": dir, "message": message}))
            .collect()
    }

    fn golden() -> Vec<Value> {
        GOLDEN
            .lines()
            .enumerate()
            .map(|(n, line)| {
                serde_json::from_str(line)
                    .unwrap_or_else(|e| panic!("messages.jsonl line {} is not JSON: {e}", n + 1))
            })
            .collect()
    }

    /// **The golden file is what this build emits**, line by line, as JSON values.
    #[test]
    fn the_host_golden_is_what_this_build_emits() {
        let (derived, golden) = (derived(), golden());
        for (n, (ours, committed)) in derived.iter().zip(&golden).enumerate() {
            assert_eq!(
                ours,
                committed,
                "messages.jsonl line {} no longer matches what this build emits. Regenerate it with \
                 cargo test -p protocol -- --ignored regenerate_the_host_golden",
                n + 1
            );
        }
        assert_eq!(
            derived.len(),
            golden.len(),
            "messages.jsonl has a different number of lines"
        );
    }

    /// Every line decodes as its direction says and re-encodes to itself.
    #[test]
    fn every_golden_line_decodes_and_reencodes_to_itself() {
        for (n, line) in golden().into_iter().enumerate() {
            let message = line["message"].clone();
            let again = match line["dir"].as_str() {
                Some("to_host") => serde_json::to_value(
                    serde_json::from_value::<ToHost>(message.clone())
                        .unwrap_or_else(|e| panic!("line {}: not a ToHost: {e}", n + 1)),
                ),
                Some("from_host") => serde_json::to_value(
                    serde_json::from_value::<FromHost>(message.clone())
                        .unwrap_or_else(|e| panic!("line {}: not a FromHost: {e}", n + 1)),
                ),
                Some("host_json") => serde_json::to_value(
                    serde_json::from_value::<HostFile>(message.clone())
                        .unwrap_or_else(|e| panic!("line {}: not a HostFile: {e}", n + 1)),
                ),
                other => panic!("line {}: unknown dir {other:?}", n + 1),
            }
            .unwrap();
            assert_eq!(
                again,
                message,
                "line {} does not re-encode to itself",
                n + 1
            );
        }
    }

    /// Every message of both directions, and `host.json`, has a line.
    #[test]
    fn every_message_has_a_golden_line() {
        let mut to_host = std::collections::BTreeSet::new();
        let mut from_host = std::collections::BTreeSet::new();
        let mut host_json = 0;
        for line in golden() {
            let message = line["message"].clone();
            match line["dir"].as_str() {
                Some("to_host") => {
                    to_host.insert(to_host_name(&serde_json::from_value(message).unwrap()));
                }
                Some("from_host") => {
                    from_host.insert(from_host_name(&serde_json::from_value(message).unwrap()));
                }
                _ => host_json += 1,
            }
        }
        assert_eq!(to_host, TO_HOST.into_iter().collect());
        assert_eq!(from_host, FROM_HOST.into_iter().collect());
        assert_eq!(host_json, 1);
    }

    /// The account is read for its provider alone: an email and an organization in a
    /// start outcome are gone once the line is read.
    #[test]
    fn an_account_keeps_only_its_provider() {
        let line = r#"{"type":"outcome","seq":4,"uuid":"c-start","status":"done","initialize":{"commands":[],"models":[],"account":{"api_provider":"firstParty","email":"marker-7f3a@example.com","organization":"Marker Org 7f3a","subscriptionType":"max"}}}"#;
        let read: FromHost = serde_json::from_str(line).unwrap();
        let kept = serde_json::to_string(&read).unwrap();
        assert!(kept.contains("firstParty"), "{kept}");
        for marker in ["marker-7f3a@example.com", "Marker Org 7f3a", "max"] {
            assert!(!kept.contains(marker), "{marker} survived: {kept}");
        }
    }

    /// Rewrite `fixtures/host/messages.jsonl` with what this build emits.
    #[test]
    #[ignore = "generator, not a gate"]
    fn regenerate_the_host_golden() {
        let text: String = derived()
            .iter()
            .map(|line| serde_json::to_string(line).unwrap() + "\n")
            .collect();
        std::fs::write(
            concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../../fixtures/host/messages.jsonl"
            ),
            text,
        )
        .unwrap();
    }

    #[test]
    fn from_host_streaming_deserialize_handles_key_order_unknowns_nulls_and_errors() {
        // Every golden FromHost message decodes identically whether `"type"` is first or last,
        // and with extra unknown fields placed before and after `"type"`.
        for line in golden() {
            if line["dir"] != "from_host" {
                continue;
            }
            let obj = line["message"].as_object().unwrap();
            let expected: FromHost = serde_json::from_value(line["message"].clone()).unwrap();

            // Put `"type"` last with unknown fields before and after.
            let mut entries: Vec<String> = vec![r#""future_before":{"nested":[1,2,3]}"#.into()];
            for (k, v) in obj {
                if k != "type" {
                    entries.push(format!(
                        "{}:{}",
                        serde_json::to_string(k).unwrap(),
                        serde_json::to_string(v).unwrap()
                    ));
                }
            }
            entries.push(format!(
                r#""type":{}"#,
                serde_json::to_string(&obj["type"]).unwrap()
            ));
            entries.push(r#""future_after":true"#.into());
            let reordered = format!("{{{}}}", entries.join(","));
            let decoded: FromHost = serde_json::from_str(&reordered)
                .unwrap_or_else(|e| panic!("failed on {reordered}: {e}"));
            assert_eq!(decoded, expected);
        }

        // Escaped key/tag strings decode cleanly.
        let escaped = r#"{"\u0074ype":"\u0073dk","seq":42,"message":{"ok":true}}"#;
        assert_eq!(
            serde_json::from_str::<FromHost>(escaped).unwrap(),
            FromHost::Sdk {
                seq: 42,
                message: json!({"ok": true}),
            }
        );

        // Explicit null optional fields decode to None.
        let explicit_nulls = r#"{"type":"state","seq":1,"session_id":null,"model":null,"effort":null,"permission_mode":null,"pending":[]}"#;
        assert_eq!(
            serde_json::from_str::<FromHost>(explicit_nulls).unwrap(),
            FromHost::State {
                seq: 1,
                session_id: None,
                model: None,
                effort: None,
                permission_mode: None,
                pending: Vec::new(),
            }
        );

        // Foreign variant field after OR before `"type"` (including incompatible type,
        // duplicated foreign field, and `serde_json::from_value` alphabetical BTreeMap order)
        // is ignored rather than failing type/duplicate checks.
        for valid in [
            r#"{"type":"sdk","seq":1,"code":"not-an-int","message":{}}"#,
            r#"{"code":"ECONNRESET","type":"sdk","seq":1,"message":{}}"#,
            r#"{"code":1,"code":2,"type":"sdk","seq":1,"message":{}}"#,
        ] {
            assert_eq!(
                serde_json::from_str::<FromHost>(valid).unwrap(),
                FromHost::Sdk {
                    seq: 1,
                    message: json!({}),
                },
                "expected Ok for {valid}"
            );
        }
        assert_eq!(
            serde_json::from_str::<FromHost>(
                r#"{"status":"idle","type":"state","seq":1,"pending":[]}"#
            )
            .unwrap(),
            FromHost::State {
                seq: 1,
                session_id: None,
                model: None,
                effort: None,
                permission_mode: None,
                pending: Vec::new(),
            }
        );
        assert_eq!(
            serde_json::from_value::<FromHost>(
                json!({"type": "sdk", "seq": 1, "message": {}, "code": "not-an-int"})
            )
            .unwrap(),
            FromHost::Sdk {
                seq: 1,
                message: json!({}),
            }
        );
        assert_eq!(
            serde_json::from_value::<FromHost>(
                json!({"type": "exited", "seq": 1, "request": "user_stop"})
            )
            .unwrap(),
            FromHost::Exited {
                seq: 1,
                code: None,
                signal: None,
            }
        );

        // Error cases: missing type, missing seq, missing required field, duplicate field
        // (both before, after, and straddling `"type"`), unknown variant, non-object.
        for bad in [
            r#"{"seq":1,"message":{}}"#,
            r#"{"type":"sdk","message":{}}"#,
            r#"{"type":"sdk","seq":1}"#,
            r#"{"type":"state","seq":1}"#,
            r#"{"type":"sdk","type":"sdk","seq":1,"message":{}}"#,
            r#"{"type":"sdk","seq":1,"seq":2,"message":{}}"#,
            r#"{"type":"sdk","seq":1,"message":{},"message":{}}"#,
            r#"{"message":{},"type":"sdk","seq":1,"message":{}}"#,
            r#"{"message":{},"message":{},"type":"sdk","seq":1}"#,
            r#"{"type":"unknown_variant","seq":1}"#,
            r#"[]"#,
        ] {
            assert!(
                serde_json::from_str::<FromHost>(bad).is_err(),
                "expected error for {bad}"
            );
        }
    }
}
