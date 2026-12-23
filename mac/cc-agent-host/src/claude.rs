//! Claude Code CLI driver speaking the exact `stream-json` control protocol of
//! `@anthropic-ai/claude-agent-sdk` directly over stdin/stdout pipes.

use std::cell::RefCell;
use std::collections::{HashMap, VecDeque};
use std::process::Stdio;
use std::rc::Rc;

use protocol::host::{
    Account, Decision, InitializeAnswer, OutcomeStatus, PermissionRequest, StartOptions, Trust,
};
use serde_json::{json, Map, Value};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::process::{ChildStdin, ChildStdout, Command};
use tokio::sync::{oneshot, Notify};

use crate::link::{Facts, Outgoing};
use crate::usage::configure_claude_env;
use crate::{one_line, signal_name, HostState};

const SANDBOX_TOOLS: [&str; 5] = ["Read", "Edit", "Write", "Bash", "BashStop"];

fn sandbox_name(name: &str) -> Option<&str> {
    name.strip_prefix("mcp__sbx__")
        .filter(|n| SANDBOX_TOOLS.contains(n))
}

fn config_dir() -> std::path::PathBuf {
    std::env::var_os("CLAUDE_CONFIG_DIR")
        .filter(|dir| !dir.is_empty())
        .map(Into::into)
        .unwrap_or_else(|| {
            std::path::PathBuf::from(std::env::var_os("HOME").unwrap_or_default()).join(".claude")
        })
}

// Claude's rules for built-ins don't match MCP aliases. A rule on any argument
// asks about the entire tool, leaving the decision on this call to the person.
fn asks(name: &str) -> bool {
    let bytes = match std::fs::read(config_dir().join("settings.json")) {
        Ok(b) => b,
        Err(e) => return e.kind() != std::io::ErrorKind::NotFound,
    };
    let Ok(settings) = serde_json::from_slice::<Value>(&bytes) else {
        return true;
    };
    ["deny", "ask"].iter().any(|key| {
        settings["permissions"][key]
            .as_array()
            .is_some_and(|rules| {
                rules.iter().any(|rule| {
                    let tool = rule
                        .as_str()
                        .unwrap_or("*")
                        .split('(')
                        .next()
                        .unwrap()
                        .trim();
                    tool == name
                        || sandbox_name(tool) == Some(name)
                        || matches!(tool, "*" | "mcp__sbx" | "mcp__sbx__*")
                        || name == "Write" && tool == "Edit"
                })
            })
    })
}

const CONNECTOR_COMMAND_PREFIX: &str = "claude.ai ";

pub enum SettingCommand {
    SetModel {
        uuid: String,
        model: Option<String>,
        effort: Option<String>,
    },
    SetMode {
        uuid: String,
        mode: String,
    },
}

impl SettingCommand {
    pub fn uuid(&self) -> &str {
        match self {
            Self::SetModel { uuid, .. } | Self::SetMode { uuid, .. } => uuid,
        }
    }
}

struct QueuedUser {
    uuid: Option<String>, // None for start.prompt (no separate outcome), Some for say/wake
    line: String,
}

struct OpenPerm {
    control_id: String,
    request: PermissionRequest,
}

struct PendingAnswer {
    uuid: String,
    line: String,
}

enum PreInitItem {
    Sdk(Value),
    Permission(PermissionRequest),
}

enum ControlReply {
    Success(Value),
    Error(String),
}

struct StoppingTurn {
    uuid: String,
    req_id: String,
    ended: bool,
    reason: Option<String>,
    answered: bool,
    cancelled: Vec<String>,
}

enum StdinStop {
    Interrupt(String),
    Shutdown,
}

struct PendingWrite {
    bytes: Vec<u8>,
    offset: usize,
    answer_uuid: Option<String>,
}

pub struct ClaudeDriver {
    start_uuid: String,
    start_prompt: String,
    options: StartOptions,
    sandbox: Option<(String, std::path::PathBuf)>,
    phase: Phase,
    exiting: bool,
    stop_requested: bool,
    sigterm_scheduled: bool,
    child_pid: Option<u32>,
    input_open: bool,
    init_done: bool,
    init_failed: bool,
    init_req_id: Option<String>,
    pre_init_buffer: Vec<PreInitItem>,
    queued_user: VecDeque<QueuedUser>,
    queued_settings: VecDeque<SettingCommand>,
    pending_answers: VecDeque<PendingAnswer>,
    raw_writes: VecDeque<String>,
    open_perms_order: Vec<String>,
    open_perms: HashMap<String, OpenPerm>,
    control_waiters: HashMap<String, oneshot::Sender<ControlReply>>,
    next_req_id: u64,
    running_turn: Option<String>,
    stopping_turn: Option<StoppingTurn>,
    stdin_notify: Rc<Notify>,
    settings_notify: Rc<Notify>,
    stop_tx: Option<oneshot::Sender<StdinStop>>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Phase {
    PendingSpawn,
    Running,
    Ended,
}

pub fn start_facts(options: &StartOptions) -> Facts {
    Facts {
        session_id: None,
        model: options.model.clone(),
        effort: None,
        permission_mode: options.permission_mode.clone(),
    }
}

fn is_connector_command(cmd: &Value) -> bool {
    cmd.as_object()
        .and_then(|obj| obj.get("name"))
        .and_then(Value::as_str)
        .is_some_and(|name| name.starts_with(CONNECTOR_COMMAND_PREFIX))
}

fn build_initialize_answer(resp: &Value) -> InitializeAnswer {
    let commands = resp
        .get("commands")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter(|cmd| !is_connector_command(cmd))
                .cloned()
                .collect()
        })
        .unwrap_or_default();
    let models = resp
        .get("models")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    let api_provider = resp
        .get("account")
        .and_then(Value::as_object)
        .and_then(|acc| acc.get("apiProvider"))
        .and_then(Value::as_str)
        .map(str::to_string);
    let claude_code_version = resp
        .get("claude_code_version")
        .and_then(Value::as_str)
        .map(str::to_string);
    InitializeAnswer {
        commands,
        models,
        account: Account {
            api_provider,
            authenticated_email: None,
        },
        claude_code_version,
        modes: Vec::new(),
    }
}

fn forward_sdk_message(mut message: Value) -> Value {
    let is_commands_changed = message.get("type").and_then(Value::as_str) == Some("system")
        && message.get("subtype").and_then(Value::as_str) == Some("commands_changed");
    if is_commands_changed {
        if let Some(arr) = message.get_mut("commands").and_then(Value::as_array_mut) {
            arr.retain(|cmd| !is_connector_command(cmd));
        }
    }
    message
}

fn note_sdk_facts(facts: &mut Facts, message: &Value) {
    if message.get("type").and_then(Value::as_str) == Some("system")
        && message.get("subtype").and_then(Value::as_str) == Some("init")
    {
        if let Some(sid) = message.get("session_id").and_then(Value::as_str) {
            facts.session_id = Some(sid.to_string());
        }
        if let Some(model) = message.get("model").and_then(Value::as_str) {
            facts.model = Some(model.to_string());
        }
        if let Some(mode) = message.get("permissionMode").and_then(Value::as_str) {
            facts.permission_mode = Some(mode.to_string());
        }
    }
}

fn user_message_line(uuid: &str, text: &str, is_wake: bool) -> String {
    let origin_kind = if is_wake {
        "task-notification"
    } else {
        "human"
    };
    let mut s = serde_json::to_string(&json!({
        "type": "user",
        "message": { "role": "user", "content": text },
        "parent_tool_use_id": Value::Null,
        "session_id": "",
        "uuid": uuid,
        "origin": { "kind": origin_kind },
    }))
    .expect("user message serialization is infallible");
    s.push('\n');
    s
}

/// Build the `options` object of [`PermissionRequest`] matching `@anthropic-ai/claude-agent-sdk`
/// `can_use_tool` mapping (excluding `signal`, `toolUseID`, `requestId`).
fn build_permission_options(req: &Map<String, Value>) -> Value {
    let mut out = Map::new();
    let copy = |dst: &mut Map<String, Value>, src_key: &str, dst_key: &str| {
        if let Some(val) = req.get(src_key) {
            if !val.is_null() {
                dst.insert(dst_key.to_string(), val.clone());
            }
        }
    };
    copy(&mut out, "permission_suggestions", "suggestions");
    copy(&mut out, "blocked_path", "blockedPath");
    copy(&mut out, "decision_reason", "decisionReason");
    if let Some(s) = req.get("decision_reason_type").and_then(Value::as_str) {
        out.insert("decisionReasonType".into(), Value::String(s.to_string()));
    }
    if let Some(s) = req.get("decision_reason_code").and_then(Value::as_str) {
        out.insert("decisionReasonCode".into(), Value::String(s.to_string()));
    }
    if let Some(b) = req.get("server_policy_ask_only").and_then(Value::as_bool) {
        out.insert("serverPolicyAskOnly".into(), Value::Bool(b));
    }
    if let Some(mcp) = req.get("mcp_server").and_then(Value::as_object) {
        let mut m = Map::new();
        if let Some(name) = mcp.get("name") {
            m.insert("name".into(), name.clone());
        }
        if let Some(source) = mcp.get("source") {
            m.insert("source".into(), source.clone());
        }
        out.insert("mcpServer".into(), Value::Object(m));
    }
    copy(&mut out, "title", "title");
    copy(&mut out, "display_name", "displayName");
    copy(&mut out, "description", "description");
    copy(&mut out, "default_to_no", "defaultToNo");
    copy(
        &mut out,
        "suppress_always_allow_rule",
        "suppressAlwaysAllowRule",
    );
    copy(&mut out, "agent_id", "agentID");
    if let Some(s) = req.get("plugin").and_then(Value::as_str) {
        out.insert("plugin".into(), Value::String(s.to_string()));
    }
    if let Some(b) = req
        .get("requires_user_interaction")
        .and_then(Value::as_bool)
    {
        out.insert("requiresUserInteraction".into(), Value::Bool(b));
    }
    if let Some(s) = req.get("server_prompt").and_then(Value::as_str) {
        out.insert("serverPrompt".into(), Value::String(s.to_string()));
    }
    if let Some(cf) = req.get("computer_folder").and_then(Value::as_object) {
        if let (Some(path), Some(cname)) = (
            cf.get("path").and_then(Value::as_str),
            cf.get("computer_name").and_then(Value::as_str),
        ) {
            out.insert(
                "computerFolder".into(),
                json!({ "path": path, "computer_name": cname }),
            );
        }
    }
    if let Some(rule) = req.get("matched_ask_rule").and_then(Value::as_object) {
        let mut m = Map::new();
        if let Some(source) = rule.get("source") {
            m.insert("source".into(), source.clone());
        }
        if let Some(tn) = rule.get("tool_name") {
            m.insert("toolName".into(), tn.clone());
        }
        if let Some(rc) = rule.get("rule_content") {
            if !rc.is_null() {
                m.insert("ruleContent".into(), rc.clone());
            }
        }
        out.insert("matchedAskRule".into(), Value::Object(m));
    }
    Value::Object(out)
}

/// CodeConnect's tool that starts another session; ccd asks the person before it starts one.
const SESSION_START_TOOL: &str = "mcp__codeconnect__sessions_start";
/// How long claude lets a session start wait for the person's answer to ccd's ask: a day.
const SESSION_START_WAIT_MS: u64 = 86_400_000;

/// The flag settings that set claude's effort to `effort`. `default` is claude's own reset: `effortLevel` as `null`,
/// which puts the effort back to the model's default (`"auto"` leaves it as it was, measured on claude 2.1.337).
fn effort_flag_settings(effort: &str) -> Value {
    if effort == protocol::DEFAULT_EFFORT {
        json!({ "effortLevel": null })
    } else {
        json!({ "effortLevel": effort })
    }
}

fn build_claude_args(options: &StartOptions, sandbox: Option<&str>) -> Vec<String> {
    let mut args = vec![
        "--output-format".to_string(),
        "stream-json".to_string(),
        "--verbose".to_string(),
        "--input-format".to_string(),
        "stream-json".to_string(),
    ];
    if let Some(effort) = options
        .effort
        .as_ref()
        .filter(|effort| *effort != protocol::DEFAULT_EFFORT)
    {
        args.push(format!("--effort={effort}"));
    }
    if let Some(model) = &options.model {
        args.push(format!("--model={model}"));
    }
    args.push("--permission-prompt-tool=stdio".to_string());
    if let Some(resume) = options
        .resume
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        args.push(format!("--resume={resume}"));
        if let Some(at) = options
            .resume_session_at
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            args.push(format!("--resume-session-at={at}"));
        }
        if options.fork_session {
            args.push("--fork-session".to_string());
        }
    }
    // Starting a session runs without a card in every folder: ccd asks the person about it itself, as its one ask.
    // In a trusted folder listing sessions runs without a card too: it shows no other session's words. Reading and
    // sending a message ask as the run's mode and the person's own rules say.
    if options.trust == Trust::Trusted {
        args.push(format!(
            "--allowedTools=mcp__codeconnect__msg_sessions,{SESSION_START_TOOL}"
        ));
    } else {
        args.push(format!("--allowedTools={SESSION_START_TOOL}"));
    }
    // A start of another session waits in its call until the person answers ccd's ask, which can take hours;
    // claude's own limit for the call would cut it.
    let mut config = json!({
        "mcpServers": {
            "codeconnect": {
                "type": "stdio",
                "command": options.mail.command,
                "args": options.mail.args,
                "timeout": SESSION_START_WAIT_MS,
            }
        }
    });
    if let Some(instructions) = sandbox {
        let socket = crate::RUN_DIR.get().unwrap().join("sbx.sock");
        config["mcpServers"]["sbx"] = json!({"type":"stdio", "alwaysLoad":true,
            "command":std::env::current_exe().unwrap(), "args":["--sandbox-tools",socket]});
        let ask = SANDBOX_TOOLS.map(|n| format!("mcp__sbx__{n}"));
        args.extend(["--tools=Agent,SendMessage,Skill,TaskStop,ToolSearch,AskUserQuestion,EnterPlanMode,ExitPlanMode".into(),
            "--settings".into(),json!({"permissions":{"ask":ask}}).to_string(),
            "--append-system-prompt".into(), instructions.into()]);
    }
    args.push("--mcp-config".to_string());
    args.push(config.to_string());
    if options.trust == Trust::NotTrusted {
        args.push("--setting-sources=user".to_string());
        args.push("--strict-mcp-config".to_string());
    }
    if let Some(mode) = &options.permission_mode {
        args.push(format!("--permission-mode={mode}"));
    }
    args.push("--allow-dangerously-skip-permissions".to_string());
    for dir in &options.additional_directories {
        args.push(format!("--add-dir={dir}"));
    }
    args.push("--replay-user-messages".to_string());
    if let Some(wt) = &options.worktree {
        args.push("--worktree".to_string());
        args.push(wt.clone());
    }
    args
}

fn schedule_sigterm_fallback(state_rc: Rc<RefCell<HostState>>, pid: u32) {
    tokio::task::spawn_local(async move {
        tokio::time::sleep(std::time::Duration::from_secs(2)).await;
        let still_running = {
            let st = state_rc.borrow();
            matches!(
                &st.driver,
                crate::Driver::Claude(d)
                    if d.child_pid == Some(pid) && d.phase == Phase::Running && !d.exiting
            )
        };
        if still_running {
            #[cfg(unix)]
            unsafe {
                libc::kill(pid as i32, libc::SIGTERM);
            }
        }
    });
}

impl ClaudeDriver {
    pub fn new(
        start_uuid: String,
        start_prompt: String,
        options: StartOptions,
        sandbox: Option<(String, std::path::PathBuf)>,
    ) -> Self {
        Self {
            start_uuid,
            start_prompt,
            options,
            sandbox,
            phase: Phase::PendingSpawn,
            exiting: false,
            stop_requested: false,
            sigterm_scheduled: false,
            child_pid: None,
            input_open: true,
            init_done: false,
            init_failed: false,
            init_req_id: None,
            pre_init_buffer: Vec::new(),
            queued_user: VecDeque::new(),
            queued_settings: VecDeque::new(),
            pending_answers: VecDeque::new(),
            raw_writes: VecDeque::new(),
            open_perms_order: Vec::new(),
            open_perms: HashMap::new(),
            control_waiters: HashMap::new(),
            next_req_id: 0,
            running_turn: None,
            stopping_turn: None,
            stdin_notify: Rc::new(Notify::new()),
            settings_notify: Rc::new(Notify::new()),
            stop_tx: None,
        }
    }

    fn alloc_req_id(&mut self) -> String {
        self.next_req_id += 1;
        format!("req_{}", self.next_req_id)
    }

    fn push_control_request(&mut self, request: Value) -> String {
        let req_id = self.alloc_req_id();
        let mut line = serde_json::to_string(&json!({
            "type": "control_request",
            "request_id": req_id,
            "request": request,
        }))
        .expect("control_request serialization is infallible");
        line.push('\n');
        self.raw_writes.push_back(line);
        self.stdin_notify.notify_one();
        req_id
    }

    fn enqueue_control_request(&mut self, request: Value) -> oneshot::Receiver<ControlReply> {
        let req_id = self.push_control_request(request);
        let (tx, rx) = oneshot::channel();
        self.control_waiters.insert(req_id, tx);
        rx
    }

    pub fn pending(&self) -> Vec<PermissionRequest> {
        if !self.init_done {
            return Vec::new();
        }
        self.open_perms_order
            .iter()
            .filter_map(|id| self.open_perms.get(id).map(|p| p.request.clone()))
            .collect()
    }

    pub fn say(&mut self, link: &mut crate::link::Link, uuid: String, text: String, is_wake: bool) {
        if !self.input_open || self.phase == Phase::Ended || self.exiting {
            link.send(Outgoing::outcome_refused(
                uuid,
                "the session is not taking messages",
            ));
            return;
        }
        let line = user_message_line(&uuid, &text, is_wake);
        self.queued_user.push_back(QueuedUser {
            uuid: Some(uuid),
            line,
        });
        self.stdin_notify.notify_one();
    }

    pub fn setting(&mut self, link: &mut crate::link::Link, cmd: SettingCommand) {
        if self.phase == Phase::Ended
            || self.exiting
            || (self.phase == Phase::Running && self.stop_requested)
        {
            link.send(Outgoing::outcome_refused(
                cmd.uuid().to_string(),
                "the session is not taking settings",
            ));
            return;
        }
        self.queued_settings.push_back(cmd);
        self.settings_notify.notify_one();
    }

    pub fn answer(
        &mut self,
        link: &mut crate::link::Link,
        uuid: String,
        tool_use_id: String,
        decision: Decision,
    ) {
        if !self.init_done {
            link.send(Outgoing::outcome_refused(
                uuid,
                "the request is no longer open",
            ));
            return;
        }
        let Some(held) = self.open_perms.remove(&tool_use_id) else {
            link.send(Outgoing::outcome_refused(
                uuid,
                "the request is no longer open",
            ));
            return;
        };
        self.open_perms_order.retain(|id| id != &tool_use_id);
        let resp_body = match decision {
            Decision::Allow {
                updated_input,
                updated_permissions,
                ..
            } => {
                let mut m = Map::new();
                m.insert("behavior".into(), Value::String("allow".into()));
                m.insert(
                    "updatedInput".into(),
                    updated_input.unwrap_or(held.request.input),
                );
                if let Some(perms) = updated_permissions {
                    m.insert("updatedPermissions".into(), perms);
                }
                m.insert("toolUseID".into(), Value::String(tool_use_id));
                Value::Object(m)
            }
            Decision::Deny { message, interrupt } => json!({
                "behavior": "deny",
                "message": message,
                "interrupt": interrupt,
                "toolUseID": tool_use_id,
            }),
        };
        let mut line = serde_json::to_string(&json!({
            "type": "control_response",
            "response": {
                "subtype": "success",
                "request_id": held.control_id,
                "response": resp_body,
            }
        }))
        .expect("control_response serialization is infallible");
        line.push('\n');
        self.pending_answers.push_back(PendingAnswer { uuid, line });
        self.stdin_notify.notify_one();
    }

    pub fn interrupt(&mut self, link: &mut crate::link::Link, uuid: String, turn_id: String) {
        if self.phase != Phase::Running
            || self.exiting
            || self.running_turn.as_deref() != Some(turn_id.as_str())
        {
            link.send(Outgoing::outcome_refused(uuid, "that turn is not running"));
            return;
        }
        let req_id = self.push_control_request(json!({
            "subtype": "interrupt",
            "cancel_queued": true,
        }));
        self.stopping_turn = Some(StoppingTurn {
            uuid,
            req_id,
            ended: false,
            reason: None,
            answered: false,
            cancelled: Vec::new(),
        });
    }

    fn maybe_emit_stopped_outcome(&mut self, link: &mut crate::link::Link) {
        let ready = self
            .stopping_turn
            .as_ref()
            .is_some_and(|s| s.ended && s.answered);
        if !ready {
            return;
        }
        let stopping = self.stopping_turn.take().unwrap();
        link.send(Outgoing::Outcome {
            uuid: stopping.uuid,
            status: OutcomeStatus::Done,
            detail: None,
            initialize: None,
            cancelled: Some(stopping.cancelled),
            terminal_reason: stopping.reason,
        });
    }

    fn refuse_queued_user(&mut self, link: &mut crate::link::Link) {
        self.input_open = false;
        while let Some(item) = self.queued_user.pop_front() {
            if let Some(uuid) = item.uuid {
                link.send(Outgoing::outcome_refused(
                    uuid,
                    "the session is not taking messages",
                ));
            }
        }
    }

    fn refuse_pending_answers(&mut self, link: &mut crate::link::Link) {
        while let Some(ans) = self.pending_answers.pop_front() {
            link.send(Outgoing::outcome_refused(
                ans.uuid,
                "the session ended before the answer reached Claude",
            ));
        }
    }

    fn refuse_queued_settings(&mut self, link: &mut crate::link::Link, detail: &str) {
        while let Some(cmd) = self.queued_settings.pop_front() {
            link.send(Outgoing::outcome_refused(cmd.uuid().to_string(), detail));
        }
    }

    fn withdraw_open_perms(&mut self, link: &mut crate::link::Link) {
        let ids = std::mem::take(&mut self.open_perms_order);
        self.open_perms.clear();
        self.pre_init_buffer
            .retain(|item| !matches!(item, PreInitItem::Permission(_)));
        if self.init_done {
            for tool_use_id in ids {
                link.send(Outgoing::Withdrawn { tool_use_id });
            }
        }
    }

    fn take_sigterm_pid(&mut self) -> Option<u32> {
        if self.sigterm_scheduled {
            return None;
        }
        self.sigterm_scheduled = true;
        self.child_pid
    }

    fn fail_initialize_sync(&mut self, link: &mut crate::link::Link, detail: &str) -> Option<u32> {
        if self.init_done || self.init_failed {
            return None;
        }
        self.init_failed = true;
        self.init_req_id = None;
        self.pre_init_buffer.clear();
        link.send(Outgoing::outcome_refused(self.start_uuid.clone(), detail));
        self.refuse_queued_user(link);
        self.refuse_pending_answers(link);
        self.refuse_queued_settings(link, detail);
        self.withdraw_open_perms(link);
        if let Some(tx) = self.stop_tx.take() {
            let _ = tx.send(StdinStop::Interrupt(String::new()));
        }
        self.stdin_notify.notify_one();
        self.settings_notify.notify_one();
        self.take_sigterm_pid()
    }

    pub fn stop(&mut self, state_rc: &Rc<RefCell<HostState>>, link: &mut crate::link::Link) {
        if self.stop_requested || self.phase == Phase::Ended || self.exiting {
            return;
        }
        self.stop_requested = true;
        if self.phase == Phase::Running {
            self.refuse_queued_user(link);
            self.refuse_pending_answers(link);
            // If a setting is already in flight, defer refusing queued settings until
            // `settings_done_rx` completes on exit so FIFO outcome order is preserved.
            if self.control_waiters.is_empty() {
                self.refuse_queued_settings(link, "the session was stopped");
            }
            self.withdraw_open_perms(link);
            let req_id = self.alloc_req_id();
            let mut interrupt_line = serde_json::to_string(&json!({
                "type": "control_request",
                "request_id": req_id,
                "request": { "subtype": "interrupt" },
            }))
            .expect("interrupt serialization is infallible");
            interrupt_line.push('\n');
            if let Some(tx) = self.stop_tx.take() {
                let _ = tx.send(StdinStop::Interrupt(interrupt_line));
            }
            if let Some(pid) = self.take_sigterm_pid() {
                schedule_sigterm_fallback(Rc::clone(state_rc), pid);
            }
            self.stdin_notify.notify_one();
            self.settings_notify.notify_one();
        }
    }
}

pub fn spawn_claude(state_rc: Rc<RefCell<HostState>>) {
    tokio::task::spawn_local(async move {
        // Yield once so commands sent in the same socket chunk as `start` (e.g., `start\nstop\n`
        // or `start\nsay\nset_model\n`) are processed synchronously first.
        tokio::task::yield_now().await;

        let (start_uuid, start_prompt, options, sandbox, stdin_notify, settings_notify) = {
            let mut st = state_rc.borrow_mut();
            let HostState { link, driver, .. } = &mut *st;
            let crate::Driver::Claude(drv) = driver else {
                return;
            };
            if drv.stop_requested {
                drv.phase = Phase::Ended;
                let start_uuid = drv.start_uuid.clone();
                link.send(Outgoing::outcome_refused(
                    start_uuid,
                    "the session was stopped",
                ));
                drv.refuse_queued_user(link);
                drv.refuse_queued_settings(link, "the session was stopped");
                drv.refuse_pending_answers(link);
                drv.withdraw_open_perms(link);
                if link.finish() {
                    std::process::exit(0);
                }
                return;
            }
            (
                drv.start_uuid.clone(),
                drv.start_prompt.clone(),
                drv.options.clone(),
                drv.sandbox.clone(),
                Rc::clone(&drv.stdin_notify),
                Rc::clone(&drv.settings_notify),
            )
        };

        let args = build_claude_args(&options, sandbox.as_ref().map(|(s, _)| s.as_str()));
        let mut cmd = Command::new(&options.claude_path);
        cmd.args(&args)
            .current_dir(&options.cwd)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit());
        configure_claude_env(&mut cmd);
        if sandbox.is_some() {
            cmd.env("CLAUDE_CODE_DISABLE_FILE_MENTIONS", "1")
                .env("CLAUDE_CODE_DISABLE_AUTO_MEMORY", "1")
                .env("MAX_MCP_OUTPUT_TOKENS", "60000");
        }
        crate::ends_with_host(&mut cmd);
        if options.enable_file_checkpointing {
            cmd.env("CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING", "true");
        }

        let mut child = match cmd.spawn() {
            Ok(child) => child,
            Err(err) => {
                let detail = format!(
                    "Failed to spawn {}: {}",
                    options.claude_path,
                    one_line(&err.to_string())
                );
                let mut st = state_rc.borrow_mut();
                let HostState { link, driver, .. } = &mut *st;
                if let crate::Driver::Claude(drv) = driver {
                    drv.phase = Phase::Ended;
                    link.send(Outgoing::outcome_refused(start_uuid, detail.clone()));
                    drv.refuse_queued_user(link);
                    drv.refuse_queued_settings(link, &detail);
                    drv.refuse_pending_answers(link);
                    drv.withdraw_open_perms(link);
                }
                if link.finish() {
                    std::process::exit(0);
                }
                return;
            }
        };

        let child_pid = child.id();
        let child_stdin = child.stdin.take().expect("piped stdin");
        let child_stdout = child.stdout.take().expect("piped stdout");

        let (stop_tx, stop_rx) = oneshot::channel::<StdinStop>();
        {
            let mut st = state_rc.borrow_mut();
            let crate::Driver::Claude(drv) = &mut st.driver else {
                return;
            };
            drv.phase = Phase::Running;
            drv.child_pid = child_pid;
            drv.stop_tx = Some(stop_tx);
            if !start_prompt.is_empty() {
                let line = user_message_line(&start_uuid, &start_prompt, false);
                drv.queued_user.push_front(QueuedUser { uuid: None, line });
            }
            let mut init = json!({ "subtype": "initialize" });
            if sandbox.is_some() {
                for n in &SANDBOX_TOOLS[..4] {
                    init["toolAliases"][n] = json!(format!("mcp__sbx__{n}"));
                }
            }
            let init_id = drv.push_control_request(init);
            drv.init_req_id = Some(init_id);
        }

        // Spawn stdin writer task.
        let stdin_state = Rc::clone(&state_rc);
        let stdin_notify_clone = Rc::clone(&stdin_notify);
        let (stdin_done_tx, stdin_done_rx) = oneshot::channel::<()>();
        tokio::task::spawn_local(async move {
            run_stdin_writer(stdin_state, child_stdin, stdin_notify_clone, stop_rx).await;
            let _ = stdin_done_tx.send(());
        });

        // Spawn settings task (serializes set_model / apply_flag_settings / set_permission_mode).
        let settings_state = Rc::clone(&state_rc);
        let settings_notify_clone = Rc::clone(&settings_notify);
        let (settings_done_tx, settings_done_rx) = oneshot::channel::<()>();
        tokio::task::spawn_local(async move {
            run_settings_loop(settings_state, settings_notify_clone).await;
            let _ = settings_done_tx.send(());
        });

        // Spawn stdout reader task (detached from child.wait so leaked grandchild stdout FDs
        // cannot hang `Exited` forever).
        let stdout_state = Rc::clone(&state_rc);
        let (stdout_done_tx, stdout_done_rx) = oneshot::channel::<()>();
        tokio::task::spawn_local(async move {
            read_claude_stdout(&stdout_state, child_stdout).await;
            let _ = stdout_done_tx.send(());
        });

        // Wait for child exit status and clear `child_pid` immediately so the 2 s SIGTERM
        // fallback can never signal a recycled PID during the 200 ms stdout drain window.
        let status = child.wait().await.ok();
        {
            let mut st = state_rc.borrow_mut();
            if let crate::Driver::Claude(drv) = &mut st.driver {
                drv.child_pid = None;
            }
        }
        let (code, signal) = match status {
            Some(st) => {
                #[cfg(unix)]
                let sig = {
                    use std::os::unix::process::ExitStatusExt;
                    st.signal().map(signal_name)
                };
                #[cfg(not(unix))]
                let sig: Option<String> = None;
                (st.code(), sig)
            }
            None => (None, None),
        };

        // Drain any trailing stdout lines up to 200 ms (matching ACP).
        let _ = tokio::time::timeout(std::time::Duration::from_millis(200), stdout_done_rx).await;

        // Shut down helper tasks cleanly BEFORE emitting `Exited` so no frame can ever follow it.
        {
            let mut st = state_rc.borrow_mut();
            if let crate::Driver::Claude(drv) = &mut st.driver {
                drv.exiting = true;
                drv.input_open = false;
                drv.control_waiters.clear();
                if let Some(tx) = drv.stop_tx.take() {
                    let _ = tx.send(StdinStop::Shutdown);
                }
                drv.stdin_notify.notify_one();
                drv.settings_notify.notify_one();
            }
        }
        let _ = stdin_done_rx.await;
        let _ = settings_done_rx.await;

        let mut st = state_rc.borrow_mut();
        let HostState { link, driver, .. } = &mut *st;
        if let crate::Driver::Claude(drv) = driver {
            if !drv.init_done && !drv.init_failed {
                drv.init_failed = true;
                drv.init_req_id = None;
                drv.pre_init_buffer.clear();
                let detail = match (code, &signal) {
                    (Some(c), _) => format!("Claude Code process exited with code {c}"),
                    (_, Some(s)) => format!("Claude Code process killed by {s}"),
                    _ => "Claude Code process exited before initialize".to_string(),
                };
                link.send(Outgoing::outcome_refused(start_uuid, detail));
            }
            drv.phase = Phase::Ended;
            drv.refuse_queued_user(link);
            drv.refuse_pending_answers(link);
            let setting_detail = if drv.stop_requested {
                "the session was stopped"
            } else {
                "the session ended"
            };
            drv.refuse_queued_settings(link, setting_detail);
            drv.withdraw_open_perms(link);
        }
        link.send(Outgoing::Exited { code, signal });
        if link.finish() {
            std::process::exit(0);
        }
    });
}

fn pull_ready_writes(
    state_rc: &Rc<RefCell<HostState>>,
    write_queue: &mut VecDeque<PendingWrite>,
) -> bool {
    let mut st = state_rc.borrow_mut();
    let HostState { link, driver, .. } = &mut *st;
    let crate::Driver::Claude(drv) = driver else {
        return true;
    };
    if drv.exiting || drv.phase == Phase::Ended {
        return true;
    }
    while let Some(line) = drv.raw_writes.pop_front() {
        write_queue.push_back(PendingWrite {
            bytes: line.into_bytes(),
            offset: 0,
            answer_uuid: None,
        });
    }
    while let Some(ans) = drv.pending_answers.pop_front() {
        write_queue.push_back(PendingWrite {
            bytes: ans.line.into_bytes(),
            offset: 0,
            answer_uuid: Some(ans.uuid),
        });
    }
    while drv.input_open {
        // Pipeline the start prompt right after `initialize` (matching SDK `streamInput`),
        // while waiting for `init_done` before pulling follow-up `say`/`wake` commands.
        let ready = drv.init_done || drv.queued_user.front().is_some_and(|u| u.uuid.is_none());
        if !ready {
            break;
        }
        let Some(user) = drv.queued_user.pop_front() else {
            break;
        };
        // Emit `done` as soon as `say`/`wake` enters the host's userspace pipe buffer
        // (matching `main.ts:242-247` so `ccd` crash-recovery replay carries `done` even
        // when a >64 KiB say outruns `claude`'s stdin consumption).
        if let Some(uuid) = user.uuid {
            link.send(Outgoing::outcome_done(uuid));
        }
        write_queue.push_back(PendingWrite {
            bytes: user.line.into_bytes(),
            offset: 0,
            answer_uuid: None,
        });
    }
    false
}

fn refuse_unwritten_answers(
    state_rc: &Rc<RefCell<HostState>>,
    write_queue: &mut VecDeque<PendingWrite>,
) {
    let mut st = state_rc.borrow_mut();
    while let Some(item) = write_queue.pop_front() {
        if let Some(uuid) = item.answer_uuid {
            st.link.send(Outgoing::outcome_refused(
                uuid,
                "the session ended before the answer reached Claude",
            ));
        }
    }
}

async fn run_stdin_writer(
    state_rc: Rc<RefCell<HostState>>,
    mut stdin: ChildStdin,
    notify: Rc<Notify>,
    mut stop_rx: oneshot::Receiver<StdinStop>,
) {
    let mut write_queue: VecDeque<PendingWrite> = VecDeque::new();
    loop {
        if let Ok(stop_msg) = stop_rx.try_recv() {
            let mid_line = write_queue.front().is_some_and(|w| w.offset > 0);
            refuse_unwritten_answers(&state_rc, &mut write_queue);
            if let StdinStop::Interrupt(interrupt_line) = stop_msg {
                if !interrupt_line.is_empty() && !mid_line {
                    let _ = tokio::time::timeout(std::time::Duration::from_millis(50), async {
                        let _ = stdin.write_all(interrupt_line.as_bytes()).await;
                        let _ = stdin.flush().await;
                    })
                    .await;
                }
            }
            drop(stdin);
            return;
        }

        if pull_ready_writes(&state_rc, &mut write_queue) {
            refuse_unwritten_answers(&state_rc, &mut write_queue);
            break;
        }

        if let Some(front) = write_queue.front_mut() {
            let slice = &front.bytes[front.offset..];
            let write_res = tokio::select! {
                biased;
                stop_msg = &mut stop_rx => {
                    let mid_line = front.offset > 0;
                    refuse_unwritten_answers(&state_rc, &mut write_queue);
                    if let Ok(StdinStop::Interrupt(interrupt_line)) = stop_msg {
                        if !interrupt_line.is_empty() && !mid_line {
                            let _ = tokio::time::timeout(std::time::Duration::from_millis(50), async {
                                let _ = stdin.write_all(interrupt_line.as_bytes()).await;
                                let _ = stdin.flush().await;
                            })
                            .await;
                        }
                    }
                    drop(stdin);
                    return;
                }
                res = stdin.write(slice) => res,
                _ = notify.notified() => continue,
            };
            match write_res {
                Ok(0) | Err(_) => {
                    refuse_unwritten_answers(&state_rc, &mut write_queue);
                    break;
                }
                Ok(n) => {
                    front.offset += n;
                    if front.offset >= front.bytes.len() {
                        let done = write_queue.pop_front().unwrap();
                        if let Some(uuid) = done.answer_uuid {
                            state_rc
                                .borrow_mut()
                                .link
                                .send(Outgoing::outcome_done(uuid));
                        }
                    }
                }
            }
            continue;
        }

        tokio::select! {
            biased;
            stop_msg = &mut stop_rx => {
                if let Ok(StdinStop::Interrupt(interrupt_line)) = stop_msg {
                    if !interrupt_line.is_empty() {
                        let _ = tokio::time::timeout(std::time::Duration::from_millis(50), async {
                            let _ = stdin.write_all(interrupt_line.as_bytes()).await;
                            let _ = stdin.flush().await;
                        })
                        .await;
                    }
                }
                drop(stdin);
                return;
            }
            _ = notify.notified() => {}
        }
    }
    drop(stdin);
}

async fn run_settings_loop(state_rc: Rc<RefCell<HostState>>, notify: Rc<Notify>) {
    loop {
        let next = {
            let mut st = state_rc.borrow_mut();
            match &mut st.driver {
                crate::Driver::Claude(drv)
                    if drv.phase == Phase::Ended || drv.exiting || drv.stop_requested =>
                {
                    return;
                }
                crate::Driver::Claude(drv) if drv.init_done => drv.queued_settings.pop_front(),
                _ => None,
            }
        };
        let Some(cmd) = next else {
            notify.notified().await;
            continue;
        };

        let uuid = cmd.uuid().to_string();
        let res: Result<(), String> = match cmd {
            SettingCommand::SetMode { mode, .. } => {
                let answer = send_and_await_control(
                    &state_rc,
                    json!({ "subtype": "set_permission_mode", "mode": mode }),
                )
                .await;
                let mut st = state_rc.borrow_mut();
                if answer.is_ok()
                    && matches!(&st.driver, crate::Driver::Claude(d) if d.sandbox.is_some())
                {
                    st.facts.permission_mode = Some(mode);
                }
                answer
            }
            SettingCommand::SetModel {
                model: None,
                effort: None,
                ..
            } => Err("nothing to change".to_string()),
            SettingCommand::SetModel { model, effort, .. } => {
                let mut result = Ok(());
                if let Some(m) = model {
                    result = send_and_await_control(
                        &state_rc,
                        json!({ "subtype": "set_model", "model": m }),
                    )
                    .await;
                }
                if result.is_ok() {
                    if let Some(e) = effort {
                        result = send_and_await_control(
                            &state_rc,
                            json!({
                                "subtype": "apply_flag_settings",
                                "settings": effort_flag_settings(&e),
                            }),
                        )
                        .await;
                    }
                }
                result
            }
        };

        let mut st = state_rc.borrow_mut();
        if matches!(&st.driver, crate::Driver::Claude(d) if d.phase == Phase::Ended) {
            return;
        }
        match res {
            Ok(()) => st.link.send(Outgoing::outcome_done(uuid)),
            Err(detail) => st
                .link
                .send(Outgoing::outcome_refused(uuid, one_line(&detail))),
        }
    }
}

async fn send_and_await_control(
    state_rc: &Rc<RefCell<HostState>>,
    request: Value,
) -> Result<(), String> {
    control_response(state_rc, request).await.map(|_| ())
}

async fn control_response(
    state_rc: &Rc<RefCell<HostState>>,
    request: Value,
) -> Result<Value, String> {
    let rx = {
        let mut st = state_rc.borrow_mut();
        let crate::Driver::Claude(drv) = &mut st.driver else {
            return Err("the session ended".into());
        };
        if drv.phase != Phase::Running || drv.exiting || drv.stop_requested {
            return Err("the session was stopped".into());
        }
        drv.enqueue_control_request(request)
    };
    match rx.await {
        Ok(ControlReply::Success(value)) => Ok(value),
        Ok(ControlReply::Error(msg)) => Err(msg),
        Err(_) => Err("the session ended".into()),
    }
}

pub async fn rewind_files(
    state: Rc<RefCell<HostState>>,
    uuid: String,
    user_message_id: String,
    dry_run: bool,
) {
    let result = control_response(&state, json!({ "subtype": "rewind_files", "user_message_id": user_message_id, "dry_run": dry_run }))
        .await.and_then(|body| serde_json::from_value(body).map_err(|_| "Claude returned an unreadable checkpoint.".to_string()));
    state
        .borrow_mut()
        .link
        .send(Outgoing::FileCheckpoint { uuid, result });
}

async fn read_claude_stdout(state_rc: &Rc<RefCell<HostState>>, mut stdout: ChildStdout) {
    let mut buf = Vec::<u8>::with_capacity(16 * 1024);
    let mut chunk = [0u8; 16 * 1024];
    let mut scan_from = 0usize;
    loop {
        match stdout.read(&mut chunk).await {
            Ok(0) => break,
            Ok(n) => {
                buf.extend_from_slice(&chunk[..n]);
                let mut start = 0usize;
                let mut search_from = scan_from;
                while let Some(rel) = buf[search_from..].iter().position(|&b| b == b'\n') {
                    let end = search_from + rel;
                    let mut line_bytes = &buf[start..end];
                    if line_bytes.ends_with(b"\r") {
                        line_bytes = &line_bytes[..line_bytes.len() - 1];
                    }
                    if !line_bytes.is_empty() {
                        if let Ok(text) = std::str::from_utf8(line_bytes) {
                            handle_claude_line(state_rc, text);
                        }
                    }
                    start = end + 1;
                    search_from = start;
                }
                if start > 0 {
                    buf.drain(..start);
                }
                scan_from = buf.len();
            }
            Err(_) => break,
        }
    }
    if !buf.is_empty() {
        let mut line_bytes = buf.as_slice();
        if line_bytes.ends_with(b"\r") {
            line_bytes = &line_bytes[..line_bytes.len() - 1];
        }
        if !line_bytes.is_empty() {
            if let Ok(text) = std::str::from_utf8(line_bytes) {
                handle_claude_line(state_rc, text);
            }
        }
    }
}

fn handle_claude_line(state_rc: &Rc<RefCell<HostState>>, text: &str) {
    let Ok(val) = serde_json::from_str::<Value>(text) else {
        return;
    };
    let Some(msg_type) = val.get("type").and_then(Value::as_str) else {
        return;
    };

    let mut sigterm_pid: Option<u32> = None;
    {
        let mut st = state_rc.borrow_mut();
        let HostState {
            link,
            facts,
            driver,
        } = &mut *st;
        let crate::Driver::Claude(drv) = driver else {
            return;
        };
        if drv.phase == Phase::Ended || drv.exiting {
            return;
        }

        match msg_type {
            "control_response" => {
                if let Some(resp) = val.get("response").and_then(Value::as_object) {
                    if let Some(req_id) = resp.get("request_id").and_then(Value::as_str) {
                        let is_success =
                            resp.get("subtype").and_then(Value::as_str) == Some("success");
                        if drv.init_req_id.as_deref() == Some(req_id) {
                            drv.init_req_id = None;
                            if is_success {
                                if !drv.init_failed && !drv.init_done {
                                    let payload =
                                        resp.get("response").cloned().unwrap_or(Value::Null);
                                    let answer = build_initialize_answer(&payload);
                                    drv.init_done = true;
                                    link.send(Outgoing::Outcome {
                                        uuid: drv.start_uuid.clone(),
                                        status: OutcomeStatus::Done,
                                        detail: None,
                                        initialize: Some(answer),
                                        cancelled: None,
                                        terminal_reason: None,
                                    });
                                    let buffered = std::mem::take(&mut drv.pre_init_buffer);
                                    for item in buffered {
                                        match item {
                                            PreInitItem::Sdk(msg) => {
                                                emit_sdk_message(link, facts, drv, msg);
                                            }
                                            PreInitItem::Permission(request) => {
                                                link.send(Outgoing::Permission { request });
                                            }
                                        }
                                    }
                                    drv.stdin_notify.notify_one();
                                    drv.settings_notify.notify_one();
                                }
                            } else {
                                let err = resp
                                    .get("error")
                                    .and_then(Value::as_str)
                                    .unwrap_or("control request refused");
                                sigterm_pid = drv.fail_initialize_sync(link, &one_line(err));
                            }
                        } else if drv
                            .stopping_turn
                            .as_ref()
                            .is_some_and(|s| s.req_id == req_id)
                        {
                            if is_success {
                                let cancelled = resp
                                    .get("response")
                                    .and_then(|r| r.get("cancelled"))
                                    .and_then(Value::as_array)
                                    .map(|arr| {
                                        arr.iter()
                                            .filter_map(Value::as_str)
                                            .map(str::to_string)
                                            .collect::<Vec<_>>()
                                    })
                                    .unwrap_or_default();
                                if let Some(stopping) = drv.stopping_turn.as_mut() {
                                    stopping.cancelled = cancelled;
                                    stopping.answered = true;
                                }
                                drv.maybe_emit_stopped_outcome(link);
                            }
                        } else if let Some(waiter) = drv.control_waiters.remove(req_id) {
                            let reply = if is_success {
                                ControlReply::Success(
                                    resp.get("response").cloned().unwrap_or(Value::Null),
                                )
                            } else {
                                let err = resp
                                    .get("error")
                                    .and_then(Value::as_str)
                                    .unwrap_or("control request refused")
                                    .to_string();
                                ControlReply::Error(err)
                            };
                            let _ = waiter.send(reply);
                        }
                    }
                }
            }
            "control_request" => {
                let Some(req_id) = val.get("request_id").and_then(Value::as_str) else {
                    return;
                };
                let Some(req) = val.get("request").and_then(Value::as_object) else {
                    return;
                };
                let subtype = req.get("subtype").and_then(Value::as_str).unwrap_or("");
                if subtype == "can_use_tool" {
                    if drv.init_failed {
                        return;
                    }
                    let tool_use_id = req
                        .get("tool_use_id")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_string();
                    let tool_name = req
                        .get("tool_name")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_string();
                    let mut input = req.get("input").cloned().unwrap_or(Value::Null);
                    let mut options = build_permission_options(req);
                    let mut immediate = (tool_name == SESSION_START_TOOL).then_some("allow");
                    let mut tool_name = tool_name;
                    if let Some((_, project)) = &drv.sandbox {
                        if let Some(name) = sandbox_name(&tool_name) {
                            options["suppressAlwaysAllowRule"] = json!(true);
                            let mode = facts.permission_mode.as_deref();
                            let path =
                                std::path::Path::new(input["file_path"].as_str().unwrap_or(""));
                            let inside = !path.as_os_str().is_empty()
                                && !path.starts_with("~")
                                && (path.is_relative()
                                    || project.is_absolute() && path.starts_with(project))
                                && !path.iter().any(|part| part == ".." || part == ".git");
                            let plan = matches!(name, "Read" | "Write" | "Edit")
                                && path
                                    .parent()
                                    .is_some_and(|p| p == config_dir().join("plans"))
                                && path.extension().is_some_and(|e| e == "md");
                            if plan {
                                let remote = format!(
                                    "~/.claude/plans/{}",
                                    path.file_name().unwrap().to_string_lossy()
                                );
                                input["file_path"] = json!(remote);
                            }
                            immediate = match mode {
                                Some("plan") if !plan && matches!(name, "Edit" | "Write") => {
                                    Some("deny")
                                }
                                _ if asks(name) => None,
                                Some("bypassPermissions") => Some("allow"),
                                Some("acceptEdits") if matches!(name, "Edit" | "Write") => {
                                    inside.then_some("allow")
                                }
                                _ if name == "Read" || plan => Some("allow"),
                                _ => None,
                            };
                            tool_name = name.to_string();
                        }
                    }
                    // A session start is allowed at once and never reaches ccd as a request: ccd asks the person
                    // about it itself, and claude still asks in plan mode though the tool is allowed.
                    if let Some(behavior) = immediate {
                        let response = if behavior == "deny" {
                            json!({"behavior":"deny","message":"Plan mode does not change the project.","toolUseID":tool_use_id})
                        } else {
                            json!({"behavior":"allow","updatedInput":input,"toolUseID":tool_use_id})
                        };
                        let mut line = serde_json::to_string(&json!({
                            "type": "control_response",
                            "response": {
                                "subtype": "success",
                                "request_id": req_id,
                                "response": response,
                            }
                        }))
                        .expect("control_response serialization is infallible");
                        line.push('\n');
                        drv.raw_writes.push_back(line);
                        drv.stdin_notify.notify_one();
                        return;
                    }
                    let request = PermissionRequest {
                        tool_use_id: tool_use_id.clone(),
                        tool_name,
                        input,
                        options,
                        tool_call_id: None,
                    };
                    if !drv.open_perms.contains_key(&tool_use_id) {
                        drv.open_perms_order.push(tool_use_id.clone());
                    }
                    drv.open_perms.insert(
                        tool_use_id,
                        OpenPerm {
                            control_id: req_id.to_string(),
                            request: request.clone(),
                        },
                    );
                    if drv.init_done {
                        link.send(Outgoing::Permission { request });
                    } else {
                        drv.pre_init_buffer.push(PreInitItem::Permission(request));
                    }
                } else {
                    let mut err_line = serde_json::to_string(&json!({
                        "type": "control_response",
                        "response": {
                            "subtype": "error",
                            "request_id": req_id,
                            "error": format!("unsupported control_request subtype: {subtype}"),
                        }
                    }))
                    .expect("control_response serialization is infallible");
                    err_line.push('\n');
                    drv.raw_writes.push_back(err_line);
                    drv.stdin_notify.notify_one();
                }
            }
            "control_cancel_request" => {
                if let Some(req_id) = val.get("request_id").and_then(Value::as_str) {
                    if let Some(tool_use_id) = drv
                        .open_perms
                        .iter()
                        .find(|(_, p)| p.control_id == req_id)
                        .map(|(k, _)| k.clone())
                    {
                        drv.open_perms.remove(&tool_use_id);
                        drv.open_perms_order.retain(|id| id != &tool_use_id);
                        if drv.init_done {
                            link.send(Outgoing::Withdrawn { tool_use_id });
                        } else {
                            drv.pre_init_buffer.retain(|item| {
                                !matches!(
                                    item,
                                    PreInitItem::Permission(p) if p.tool_use_id == tool_use_id
                                )
                            });
                        }
                    }
                }
            }
            "keep_alive" => {}
            _ => {
                if drv.init_failed {
                    return;
                }
                if !drv.init_done {
                    drv.pre_init_buffer.push(PreInitItem::Sdk(val));
                } else {
                    emit_sdk_message(link, facts, drv, val);
                }
            }
        }
    }
    if let Some(pid) = sigterm_pid {
        schedule_sigterm_fallback(Rc::clone(state_rc), pid);
    }
}

fn emit_sdk_message(
    link: &mut crate::link::Link,
    facts: &mut Facts,
    drv: &mut ClaudeDriver,
    mut message: Value,
) {
    if drv.sandbox.is_some() {
        if message["type"] == "system" && message["subtype"] == "status" {
            if let Some(mode) = message["permissionMode"].as_str() {
                facts.permission_mode = Some(mode.to_owned());
            }
        }
        if let Some(blocks) = message
            .pointer_mut("/message/content")
            .and_then(Value::as_array_mut)
        {
            for block in blocks.iter_mut().filter(|b| b["type"] == "tool_use") {
                if let Some(name) = block["name"].as_str().and_then(sandbox_name) {
                    block["name"] = json!(name);
                }
            }
        }
    }
    note_sdk_facts(facts, &message);
    let forwarded = forward_sdk_message(message);
    let is_init = forwarded.get("type").and_then(Value::as_str) == Some("system")
        && forwarded.get("subtype").and_then(Value::as_str) == Some("init");
    let init_uuid = is_init
        .then(|| {
            forwarded
                .get("uuid")
                .and_then(Value::as_str)
                .map(str::to_string)
        })
        .flatten();
    let is_result = forwarded.get("type").and_then(Value::as_str) == Some("result");
    let terminal_reason = is_result
        .then(|| {
            forwarded
                .get("terminal_reason")
                .and_then(Value::as_str)
                .map(str::to_string)
        })
        .flatten();

    link.send(Outgoing::Sdk { message: forwarded });

    if let Some(uuid) = init_uuid {
        drv.running_turn = Some(uuid);
    } else if is_result {
        drv.running_turn = None;
        if let Some(stopping) = drv.stopping_turn.as_mut() {
            stopping.ended = true;
            if let Some(reason) = terminal_reason {
                stopping.reason = Some(reason);
            }
            drv.maybe_emit_stopped_outcome(link);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use protocol::agent::AgentKind;
    use protocol::host::McpCommand;

    fn remote_card(name: &str, path: &str) -> Option<PermissionRequest> {
        let state = Rc::new(RefCell::new(HostState {
            link: crate::link::Link::new(),
            facts: Facts {
                permission_mode: Some("acceptEdits".into()),
                ..Default::default()
            },
            driver: crate::Driver::Claude(ClaudeDriver::new(
                "start".into(),
                "go".into(),
                crate::tests::start_opts(AgentKind::Claude),
                Some(("instructions".into(), "/work/project".into())),
            )),
        }));
        handle_claude_line(&state, &json!({"type":"control_request","request_id":"r","request":{
            "subtype":"can_use_tool","tool_use_id":"t","tool_name":name,"input":{"file_path":path},
            "permission_suggestions":[{"type":"addRules","behavior":"allow","rules":[{"toolName":name}]}]
        }}).to_string());
        let crate::Driver::Claude(drv) = &state.borrow().driver else {
            unreachable!()
        };
        drv.open_perms.get("t").map(|p| p.request.clone())
    }

    #[test]
    fn remote_claude_accepts_only_project_edits() {
        for name in ["mcp__sbx__Edit", "mcp__sbx__Write"] {
            for path in [
                "../out",
                "a/../out",
                ".git/config",
                "a/.git/config",
                "/work/project/.git/config",
                "/work/project2/file",
                "/tmp/file",
                "~/.config/x",
                "",
            ] {
                assert!(
                    remote_card(name, path).is_some(),
                    "{name} silently allowed {path}"
                );
            }
            for path in ["src/a", "./.gitignore", "/work/project/file"] {
                assert!(remote_card(name, path).is_none(), "{name} asked for {path}");
            }
        }
        assert!(remote_card("mcp__sbx__Read", "../file").is_none());
    }

    #[test]
    fn remote_claude_personal_mcp_keeps_session_allow() {
        let personal = remote_card("mcp__personal__send", "").unwrap();
        assert_ne!(personal.options["suppressAlwaysAllowRule"], true);
        assert_eq!(personal.options["suggestions"][0]["behavior"], "allow");
        assert_eq!(
            remote_card("mcp__sbx__Bash", "").unwrap().options["suppressAlwaysAllowRule"],
            true
        );
    }

    #[test]
    fn initialize_answer_strips_email_org_and_connector_commands() {
        let resp = json!({
            "commands": [
                { "name": "compact", "description": "Compact" },
                { "name": "claude.ai Slack:post (MCP)", "description": "Connector" }
            ],
            "models": [{ "value": "claude-sonnet-4-6" }],
            "account": {
                "apiProvider": "firstParty",
                "email": "user@example.com",
                "organization": "secret-org"
            },
            "claude_code_version": "2.1.326"
        });
        let ans = build_initialize_answer(&resp);
        assert_eq!(ans.commands.len(), 1);
        assert_eq!(ans.commands[0]["name"], "compact");
        assert_eq!(ans.account.api_provider.as_deref(), Some("firstParty"));
        assert_eq!(ans.claude_code_version.as_deref(), Some("2.1.326"));
        let wire = serde_json::to_string(&ans).unwrap();
        assert!(!wire.contains("user@example.com"));
        assert!(!wire.contains("secret-org"));
        assert!(!wire.contains("claude.ai Slack"));
    }

    /// `default` is claude's own reset, so it is `effortLevel: null` (the string `"auto"` leaves the effort as it was,
    /// measured on claude 2.1.337), and a start that names it (a relaunch of a run that was reset) gives claude no
    /// `--effort`, which claude would refuse.
    #[test]
    fn the_default_effort_is_claudes_own_reset_and_never_a_flag() {
        assert_eq!(
            effort_flag_settings("default"),
            json!({ "effortLevel": null })
        );
        assert_eq!(
            effort_flag_settings("high"),
            json!({ "effortLevel": "high" })
        );
        let mut options = StartOptions {
            agent: AgentKind::Claude,
            claude_path: "/usr/bin/claude".into(),
            cwd: "/tmp/work".into(),
            trust: Trust::Trusted,
            permission_mode: None,
            resume: None,
            resume_session_at: None,
            fork_session: false,
            enable_file_checkpointing: false,
            model: None,
            model_providers: Vec::new(),
            served_models: Vec::new(),
            effort: Some("high".into()),
            worktree: None,
            mail: McpCommand {
                command: "/usr/bin/codeconnect".into(),
                args: vec!["mcp".into()],
            },
            additional_directories: Vec::new(),
        };
        assert!(build_claude_args(&options, None).contains(&"--effort=high".to_string()));
        options.effort = Some("default".into());
        assert!(!build_claude_args(&options, None)
            .iter()
            .any(|arg| arg.starts_with("--effort")));
    }

    #[test]
    fn claude_args_match_trusted_and_untrusted_contracts() {
        let base = StartOptions {
            agent: AgentKind::Claude,
            claude_path: "/usr/bin/claude".into(),
            cwd: "/tmp/work".into(),
            trust: Trust::Trusted,
            permission_mode: Some("default".into()),
            resume: None,
            resume_session_at: None,
            fork_session: false,
            enable_file_checkpointing: false,
            model: Some("claude-sonnet-4-6".into()),
            model_providers: Vec::new(),
            served_models: Vec::new(),
            effort: Some("high".into()),
            worktree: None,
            mail: McpCommand {
                command: "/usr/bin/codeconnect".into(),
                args: vec!["mcp".into()],
            },
            additional_directories: vec!["/tmp/uploads".into()],
        };
        let trusted = build_claude_args(&base, None);
        assert!(trusted.iter().any(|a| a
            == "--allowedTools=mcp__codeconnect__msg_sessions,mcp__codeconnect__sessions_start"));
        assert!(!trusted.iter().any(|a| a == "--strict-mcp-config"));
        assert!(trusted.iter().any(|a| a == "--add-dir=/tmp/uploads"));
        assert!(!trusted.iter().any(|a| a.starts_with("--resume")));
        assert!(!trusted.iter().any(|a| a == "--fork-session"));

        let mut rewind_opts = base.clone();
        rewind_opts.resume = Some("sess-old".into());
        rewind_opts.resume_session_at = Some("entry-uuid-42".into());
        rewind_opts.fork_session = true;
        let rewound = build_claude_args(&rewind_opts, None);
        assert!(rewound.iter().any(|a| a == "--resume=sess-old"));
        assert!(rewound
            .iter()
            .any(|a| a == "--resume-session-at=entry-uuid-42"));
        assert!(rewound.iter().any(|a| a == "--fork-session"));

        // Negative gating: without --resume, neither --resume-session-at nor --fork-session is emitted.
        let mut no_resume = base.clone();
        no_resume.resume = None;
        no_resume.resume_session_at = Some("entry-uuid-42".into());
        no_resume.fork_session = true;
        let no_resume_args = build_claude_args(&no_resume, None);
        assert!(!no_resume_args.iter().any(|a| a.starts_with("--resume")));
        assert!(!no_resume_args.iter().any(|a| a == "--fork-session"));

        // Blank/whitespace resume_session_at must never emit `--resume-session-at=`.
        let mut blank_at = base.clone();
        blank_at.resume = Some("  sess-old  ".into());
        blank_at.resume_session_at = Some("   ".into());
        blank_at.fork_session = true;
        let blank_at_args = build_claude_args(&blank_at, None);
        assert!(blank_at_args.iter().any(|a| a == "--resume=sess-old"));
        assert!(!blank_at_args
            .iter()
            .any(|a| a.starts_with("--resume-session-at")));
        assert!(blank_at_args.iter().any(|a| a == "--fork-session"));

        // Blank/whitespace resume suppresses all resume/fork flags.
        let mut blank_resume = base.clone();
        blank_resume.resume = Some("   ".into());
        blank_resume.resume_session_at = Some("entry-uuid-42".into());
        blank_resume.fork_session = true;
        let blank_resume_args = build_claude_args(&blank_resume, None);
        assert!(!blank_resume_args.iter().any(|a| a.starts_with("--resume")));
        assert!(!blank_resume_args.iter().any(|a| a == "--fork-session"));

        let mut untrusted_opts = base;
        untrusted_opts.trust = Trust::NotTrusted;
        let untrusted = build_claude_args(&untrusted_opts, None);
        assert!(untrusted.iter().any(|a| a == "--setting-sources=user"));
        assert!(untrusted.iter().any(|a| a == "--strict-mcp-config"));
        assert!(untrusted
            .iter()
            .any(|a| a == "--allowedTools=mcp__codeconnect__sessions_start"));
    }
}
