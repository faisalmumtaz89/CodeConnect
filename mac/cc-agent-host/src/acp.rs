//! Antigravity ACP driver (`agy acp`), speaking JSON-RPC 2.0 over stdio with
//! full parity to `mac/agent-host/src/acp.ts`.

use std::cell::RefCell;
use std::collections::{HashMap, HashSet, VecDeque};
use std::process::Stdio;
use std::rc::Rc;

use protocol::host::{
    Account, Decision, InitializeAnswer, OutcomeStatus, PermissionRequest, StartOptions,
};
use serde_json::{json, Map, Value};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::process::{ChildStdin, ChildStdout, Command};
use tokio::sync::{oneshot, Notify};

use crate::claude::SettingCommand;
use crate::link::Outgoing;
use crate::{one_line, signal_name, HostState};

const PROTOCOL_VERSION: i64 = 1;
/// CodeConnect's listing tool as agy names it, answered Allow without a card. Reading and sending a message ask.
const READING_TOOLS: &[&str] = &["mcp_codeconnect_msg_sessions"];
const EFFORT_LEVELS: &[&str] = &["low", "medium", "high", "xhigh", "max"];

fn effort_rank(level: &str) -> usize {
    EFFORT_LEVELS
        .iter()
        .position(|&l| l == level)
        .unwrap_or(EFFORT_LEVELS.len())
}

fn menus(opening: &Value) -> InitializeAnswer {
    let config_options = opening
        .get("configOptions")
        .and_then(Value::as_array)
        .map(Vec::as_slice)
        .unwrap_or(&[]);
    let of = |category: &str| -> &[Value] {
        config_options
            .iter()
            .find(|opt| opt.get("category").and_then(Value::as_str) == Some(category))
            .and_then(|opt| opt.get("options"))
            .and_then(Value::as_array)
            .map(Vec::as_slice)
            .unwrap_or(&[])
    };
    let model_options = of("model");
    let family_set: HashSet<String> = model_options
        .iter()
        .filter_map(|opt| opt.get("value").and_then(Value::as_str).map(str::to_string))
        .collect();
    let ids: Vec<String> = opening
        .get("models")
        .and_then(|m| m.get("availableModels"))
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|m| m.get("modelId").and_then(Value::as_str).map(str::to_string))
                .collect()
        })
        .unwrap_or_default();

    let models = model_options
        .iter()
        .map(|opt| {
            let value_str = opt.get("value").and_then(Value::as_str).unwrap_or("");
            let prefix = format!("{value_str}-");
            let mut levels: Vec<String> = ids
                .iter()
                .filter(|id| id.starts_with(&prefix) && !family_set.contains(id.as_str()))
                .map(|id| id[prefix.len()..].to_string())
                .filter(|level| !level.contains('-'))
                .collect();
            levels.sort_by_key(|l| effort_rank(l));
            json!({
                "value": opt.get("value").cloned().unwrap_or(Value::Null),
                "displayName": opt.get("name").cloned().unwrap_or(Value::Null),
                "supportedEffortLevels": levels,
            })
        })
        .collect();

    let modes = of("mode")
        .iter()
        .map(|opt| {
            json!({
                "value": opt.get("value").cloned().unwrap_or(Value::Null),
                "label": opt.get("name").cloned().unwrap_or(Value::Null),
            })
        })
        .collect();

    InitializeAnswer {
        commands: Vec::new(),
        models,
        account: Account { api_provider: None },
        claude_code_version: None,
        modes,
    }
}

fn json_id_key(id: &Value) -> String {
    match id {
        Value::String(s) => s.clone(),
        Value::Number(n) => n.to_string(),
        other => other.to_string(),
    }
}

struct AcpHeld {
    id: Value,
    request: PermissionRequest,
    options: Vec<(String, String)>, // (optionId, kind)
}

struct QueuedPrompt {
    uuid: String,
    text: String,
}

enum EarlyOp {
    Say {
        uuid: String,
        text: String,
    },
    Setting(SettingCommand),
    Interrupt {
        uuid: String,
        turn_id: String,
    },
    Answer {
        uuid: String,
        tool_use_id: String,
        decision: Decision,
    },
}

impl EarlyOp {
    fn refuse(self, link: &mut crate::link::Link) {
        match self {
            Self::Say { uuid, .. } => {
                link.send(Outgoing::outcome_refused(
                    uuid,
                    "the session is not taking messages",
                ));
            }
            Self::Setting(cmd) => {
                link.send(Outgoing::outcome_refused(
                    cmd.uuid().to_string(),
                    "the session is not taking settings",
                ));
            }
            Self::Interrupt { uuid, .. } => {
                link.send(Outgoing::outcome_refused(uuid, "that turn is not running"));
            }
            Self::Answer { uuid, .. } => {
                link.send(Outgoing::outcome_refused(
                    uuid,
                    "the request is no longer open",
                ));
            }
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum AcpPhase {
    PendingSpawn,
    Running,
    Ended,
}

pub struct AcpDriver {
    start_uuid: String,
    start_prompt: String,
    options: StartOptions,
    phase: AcpPhase,
    stop_requested: bool,
    stopped: bool,
    open_failed: bool,
    exited_sent: bool,
    session_id: Option<String>,
    early_ops: Vec<EarlyOp>,
    early_acp: Option<Vec<Value>>,
    queued_prompts: VecDeque<QueuedPrompt>,
    queued_settings: VecDeque<SettingCommand>,
    stdin_writes: VecDeque<Option<String>>, // Some(line) to write, None to close stdin
    held_order: Vec<String>,
    held: HashMap<String, AcpHeld>,
    next_id: i64,
    calls: HashMap<i64, oneshot::Sender<Value>>,
    prompt_call_id: Option<i64>,
    running_turn: Option<String>,
    stopping_turn: Option<(String, Vec<String>)>,
    stdin_notify: Rc<Notify>,
    prompt_notify: Rc<Notify>,
    settings_notify: Rc<Notify>,
    stop_tx: Option<oneshot::Sender<()>>,
}

impl AcpDriver {
    pub fn new(start_uuid: String, start_prompt: String, options: StartOptions) -> Self {
        Self {
            start_uuid,
            start_prompt,
            options,
            phase: AcpPhase::PendingSpawn,
            stop_requested: false,
            stopped: false,
            open_failed: false,
            exited_sent: false,
            session_id: None,
            early_ops: Vec::new(),
            early_acp: Some(Vec::new()),
            queued_prompts: VecDeque::new(),
            queued_settings: VecDeque::new(),
            stdin_writes: VecDeque::new(),
            held_order: Vec::new(),
            held: HashMap::new(),
            next_id: 1,
            calls: HashMap::new(),
            prompt_call_id: None,
            running_turn: None,
            stopping_turn: None,
            stdin_notify: Rc::new(Notify::new()),
            prompt_notify: Rc::new(Notify::new()),
            settings_notify: Rc::new(Notify::new()),
            stop_tx: None,
        }
    }

    pub fn pending(&self) -> Vec<PermissionRequest> {
        self.held_order
            .iter()
            .filter_map(|id| self.held.get(id).map(|h| h.request.clone()))
            .collect()
    }

    fn write_jsonrpc(&mut self, mut obj: Map<String, Value>) {
        obj.insert("jsonrpc".into(), Value::String("2.0".into()));
        let mut s = serde_json::to_string(&Value::Object(obj))
            .expect("jsonrpc serialization is infallible");
        s.push('\n');
        self.stdin_writes.push_back(Some(s));
        self.stdin_notify.notify_one();
    }

    fn rpc_call(&mut self, method: &str, params: Value) -> oneshot::Receiver<Value> {
        let id = self.next_id;
        self.next_id += 1;
        let (tx, rx) = oneshot::channel();
        self.calls.insert(id, tx);
        if method == "session/prompt" {
            self.prompt_call_id = Some(id);
        }
        let mut obj = Map::new();
        obj.insert("id".into(), Value::Number(id.into()));
        obj.insert("method".into(), Value::String(method.to_string()));
        obj.insert("params".into(), params);
        self.write_jsonrpc(obj);
        rx
    }

    fn forward(&mut self, link: &mut crate::link::Link, message: Value) {
        if let Some(buf) = self.early_acp.as_mut() {
            buf.push(message);
        } else {
            link.send(Outgoing::Acp {
                turn: self.running_turn.clone(),
                message,
            });
        }
    }

    fn cancel_held(&mut self, link: &mut crate::link::Link) {
        let ids = std::mem::take(&mut self.held_order);
        for tool_use_id in ids {
            if let Some(open) = self.held.remove(&tool_use_id) {
                let mut obj = Map::new();
                obj.insert("id".into(), open.id);
                obj.insert(
                    "result".into(),
                    json!({ "outcome": { "outcome": "cancelled" } }),
                );
                self.write_jsonrpc(obj);
                link.send(Outgoing::Withdrawn { tool_use_id });
            }
        }
        self.held.clear();
    }

    pub fn say(&mut self, link: &mut crate::link::Link, uuid: String, text: String) {
        match self.phase {
            AcpPhase::PendingSpawn => {
                self.early_ops.push(EarlyOp::Say { uuid, text });
            }
            AcpPhase::Running => {
                self.queued_prompts.push_back(QueuedPrompt {
                    uuid: uuid.clone(),
                    text,
                });
                link.send(Outgoing::outcome_done(uuid));
                self.prompt_notify.notify_one();
            }
            AcpPhase::Ended => {
                link.send(Outgoing::outcome_refused(
                    uuid,
                    "the session is not taking messages",
                ));
            }
        }
    }

    pub fn setting(&mut self, link: &mut crate::link::Link, cmd: SettingCommand) {
        match self.phase {
            AcpPhase::PendingSpawn => {
                self.early_ops.push(EarlyOp::Setting(cmd));
            }
            AcpPhase::Running => {
                self.queued_settings.push_back(cmd);
                self.settings_notify.notify_one();
            }
            AcpPhase::Ended => {
                link.send(Outgoing::outcome_refused(
                    cmd.uuid().to_string(),
                    "the session is not taking settings",
                ));
            }
        }
    }

    pub fn interrupt(&mut self, link: &mut crate::link::Link, uuid: String, turn_id: String) {
        match self.phase {
            AcpPhase::PendingSpawn => {
                self.early_ops.push(EarlyOp::Interrupt { uuid, turn_id });
            }
            AcpPhase::Running => {
                if self.running_turn.as_deref() != Some(turn_id.as_str())
                    || self.stopping_turn.is_some()
                {
                    link.send(Outgoing::outcome_refused(uuid, "that turn is not running"));
                    return;
                }
                let cancelled: Vec<String> =
                    self.queued_prompts.drain(..).map(|p| p.uuid).collect();
                self.stopping_turn = Some((uuid, cancelled));
                self.cancel_held(link);
                if let Some(sid) = self.session_id.clone() {
                    let mut obj = Map::new();
                    obj.insert("method".into(), Value::String("session/cancel".into()));
                    obj.insert("params".into(), json!({ "sessionId": sid }));
                    self.write_jsonrpc(obj);
                }
            }
            AcpPhase::Ended => {
                link.send(Outgoing::outcome_refused(uuid, "that turn is not running"));
            }
        }
    }

    pub fn answer(
        &mut self,
        link: &mut crate::link::Link,
        uuid: String,
        tool_use_id: String,
        decision: Decision,
    ) {
        match self.phase {
            AcpPhase::PendingSpawn => {
                self.early_ops.push(EarlyOp::Answer {
                    uuid,
                    tool_use_id,
                    decision,
                });
            }
            AcpPhase::Running => {
                let kind = match decision {
                    Decision::Allow { .. } => "allow_once",
                    Decision::Deny { .. } => "reject_once",
                };
                let option_id = self.held.get(&tool_use_id).and_then(|req| {
                    req.options
                        .iter()
                        .find(|(_, k)| k == kind)
                        .map(|(oid, _)| oid.clone())
                });
                let Some(option_id) = option_id else {
                    let detail = if self.held.contains_key(&tool_use_id) {
                        format!("agy offered no {kind}")
                    } else {
                        "the request is no longer open".to_string()
                    };
                    link.send(Outgoing::outcome_refused(uuid, detail));
                    return;
                };
                let open = self.held.remove(&tool_use_id).unwrap();
                self.held_order.retain(|id| id != &tool_use_id);
                let mut obj = Map::new();
                obj.insert("id".into(), open.id);
                obj.insert(
                    "result".into(),
                    json!({ "outcome": { "outcome": "selected", "optionId": option_id } }),
                );
                self.write_jsonrpc(obj);
                link.send(Outgoing::outcome_done(uuid));
            }
            AcpPhase::Ended => {
                link.send(Outgoing::outcome_refused(
                    uuid,
                    "the request is no longer open",
                ));
            }
        }
    }

    pub fn stop(&mut self, link: &mut crate::link::Link) {
        if self.stop_requested || self.phase == AcpPhase::Ended {
            return;
        }
        self.stop_requested = true;
        self.stopped = true;
        if self.phase == AcpPhase::Running {
            self.cancel_held(link);
            if let Some(sid) = self.session_id.clone() {
                let mut obj = Map::new();
                obj.insert("method".into(), Value::String("session/cancel".into()));
                obj.insert("params".into(), json!({ "sessionId": sid }));
                self.write_jsonrpc(obj);
            }
            self.stdin_writes.push_back(None);
            if let Some(tx) = self.stop_tx.take() {
                let _ = tx.send(());
            }
            self.stdin_notify.notify_one();
        }
    }
}

pub fn spawn_acp(state_rc: Rc<RefCell<HostState>>) {
    tokio::task::spawn_local(async move {
        // Yield once so same-chunk commands (`start\nstop\n` or `start\nsay\n`) queue first.
        tokio::task::yield_now().await;

        let (start_uuid, start_prompt, options, stdin_notify, prompt_notify, settings_notify) = {
            let mut st = state_rc.borrow_mut();
            let HostState { link, driver, .. } = &mut *st;
            let crate::Driver::Acp(drv) = driver else {
                return;
            };
            if drv.stop_requested {
                drv.phase = AcpPhase::Ended;
                let start_uuid = drv.start_uuid.clone();
                link.send(Outgoing::outcome_refused(
                    start_uuid,
                    "the session was stopped",
                ));
                for op in std::mem::take(&mut drv.early_ops) {
                    op.refuse(link);
                }
                if link.finish() {
                    std::process::exit(0);
                }
                return;
            }
            (
                drv.start_uuid.clone(),
                drv.start_prompt.clone(),
                drv.options.clone(),
                Rc::clone(&drv.stdin_notify),
                Rc::clone(&drv.prompt_notify),
                Rc::clone(&drv.settings_notify),
            )
        };

        let mut args = vec!["acp".to_string()];
        if let Ok(home) = std::env::var("CODECONNECT_GEMINI_DIR") {
            if !home.is_empty() {
                args.push("--gemini-dir".to_string());
                args.push(home);
            }
        }

        let mut cmd = Command::new(&options.claude_path);
        cmd.args(&args)
            .current_dir(&options.cwd)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit());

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
                if let crate::Driver::Acp(drv) = driver {
                    drv.phase = AcpPhase::Ended;
                    drv.exited_sent = true;
                    link.send(Outgoing::outcome_refused(start_uuid, detail));
                    for op in std::mem::take(&mut drv.early_ops) {
                        op.refuse(link);
                    }
                }
                if link.finish() {
                    std::process::exit(0);
                }
                return;
            }
        };

        let child_stdin = child.stdin.take().expect("piped stdin");
        let child_stdout = child.stdout.take().expect("piped stdout");

        let (stop_tx, stop_rx) = oneshot::channel::<()>();
        // Transition to Running and replay any early ops received in the same chunk as `start`.
        {
            let mut st = state_rc.borrow_mut();
            let HostState { link, driver, .. } = &mut *st;
            if let crate::Driver::Acp(drv) = driver {
                drv.phase = AcpPhase::Running;
                drv.stop_tx = Some(stop_tx);
                let ops = std::mem::take(&mut drv.early_ops);
                for op in ops {
                    match op {
                        EarlyOp::Say { uuid, text } => drv.say(link, uuid, text),
                        EarlyOp::Setting(cmd) => drv.setting(link, cmd),
                        EarlyOp::Interrupt { uuid, turn_id } => drv.interrupt(link, uuid, turn_id),
                        EarlyOp::Answer {
                            uuid,
                            tool_use_id,
                            decision,
                        } => drv.answer(link, uuid, tool_use_id, decision),
                    }
                }
            }
        }

        // Spawn stdin writer task.
        let stdin_state = Rc::clone(&state_rc);
        let stdin_notify_clone = Rc::clone(&stdin_notify);
        tokio::task::spawn_local(async move {
            run_acp_stdin(stdin_state, child_stdin, stdin_notify_clone, stop_rx).await;
        });

        // Spawn stdout reader task.
        let stdout_state = Rc::clone(&state_rc);
        let (stdout_done_tx, stdout_done_rx) = oneshot::channel::<()>();
        tokio::task::spawn_local(async move {
            read_acp_stdout(&stdout_state, child_stdout).await;
            let _ = stdout_done_tx.send(());
        });

        // Spawn settings task (serialized).
        let settings_state = Rc::clone(&state_rc);
        let settings_notify_clone = Rc::clone(&settings_notify);
        let (settings_done_tx, settings_done_rx) = oneshot::channel::<()>();
        tokio::task::spawn_local(async move {
            run_acp_settings(settings_state, settings_notify_clone).await;
            let _ = settings_done_tx.send(());
        });

        // Spawn prompt loop task (serialized).
        let prompt_state = Rc::clone(&state_rc);
        let prompt_notify_clone = Rc::clone(&prompt_notify);
        let (prompt_done_tx, prompt_done_rx) = oneshot::channel::<()>();
        tokio::task::spawn_local(async move {
            run_acp_prompts(prompt_state, prompt_notify_clone).await;
            let _ = prompt_done_tx.send(());
        });

        // Run open handshake (`initialize` -> `session/new` or `session/resume` -> initial settings).
        let open_state = Rc::clone(&state_rc);
        let open_uuid = start_uuid.clone();
        let open_prompt = start_prompt.clone();
        let open_opts = options.clone();
        let (open_done_tx, open_done_rx) = oneshot::channel::<()>();
        tokio::task::spawn_local(async move {
            let res = open_acp_session(&open_state, &open_opts).await;
            {
                let mut st = open_state.borrow_mut();
                let HostState { link, driver, .. } = &mut *st;
                if let crate::Driver::Acp(drv) = driver {
                    match res {
                        Ok(initialize) => {
                            link.send(Outgoing::Outcome {
                                uuid: open_uuid.clone(),
                                status: OutcomeStatus::Done,
                                detail: None,
                                initialize: Some(initialize),
                                cancelled: None,
                                terminal_reason: None,
                            });
                            if let Some(buffered) = drv.early_acp.take() {
                                for msg in buffered {
                                    link.send(Outgoing::Acp {
                                        turn: None,
                                        message: msg,
                                    });
                                }
                            }
                            if !open_prompt.is_empty() {
                                // Start prompt goes ahead of any early `say` queued before open finished.
                                drv.queued_prompts.push_front(QueuedPrompt {
                                    uuid: open_uuid,
                                    text: open_prompt,
                                });
                            }
                            drv.prompt_notify.notify_one();
                            drv.settings_notify.notify_one();
                        }
                        Err(err_msg) => {
                            drv.open_failed = true;
                            link.send(Outgoing::outcome_refused(open_uuid, err_msg));
                            drv.stdin_writes.push_back(None);
                            drv.stdin_notify.notify_one();
                            drv.settings_notify.notify_one();
                        }
                    }
                }
            }
            let _ = open_done_tx.send(());
        });

        // Wait for `agy` child exit.
        let status = child.wait().await.ok();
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

        {
            let mut st = state_rc.borrow_mut();
            if let crate::Driver::Acp(drv) = &mut st.driver {
                drv.phase = AcpPhase::Ended;
            }
        }

        // End any leftover background processes in our process group before reporting `exited`.
        end_leftovers().await;

        // Wait briefly for stdout pipe to drain (up to 200 ms, matching `acp.ts:319`).
        let _ = tokio::time::timeout(std::time::Duration::from_millis(200), stdout_done_rx).await;

        // Resolve any unanswered JSON-RPC calls so open, prompt, and in-flight settings finish first.
        {
            let mut st = state_rc.borrow_mut();
            if let crate::Driver::Acp(drv) = &mut st.driver {
                let stopped = drv.stopped;
                let prompt_id = drv.prompt_call_id;
                let pending_calls = std::mem::take(&mut drv.calls);
                for (id, tx) in pending_calls {
                    let reply = if stopped && Some(id) == prompt_id {
                        json!({ "result": { "stopReason": "cancelled" } })
                    } else {
                        json!({ "error": { "message": "agy ended" } })
                    };
                    let _ = tx.send(reply);
                }
                drv.held.clear();
                drv.held_order.clear();
                drv.stdin_notify.notify_one();
                drv.prompt_notify.notify_one();
                drv.settings_notify.notify_one();
            }
        }

        let _ = open_done_rx.await;
        let _ = prompt_done_rx.await;
        let _ = settings_done_rx.await;

        // Drain any remaining queued settings AFTER `settings_done_rx` so FIFO order is preserved
        // relative to any setting that was in flight when `agy` exited.
        let mut st = state_rc.borrow_mut();
        let HostState { link, driver, .. } = &mut *st;
        if let crate::Driver::Acp(drv) = driver {
            while let Some(cmd) = drv.queued_settings.pop_front() {
                link.send(Outgoing::outcome_refused(
                    cmd.uuid().to_string(),
                    "the session is not taking settings",
                ));
            }
            drv.exited_sent = true;
        }
        link.send(Outgoing::Exited { code, signal });
        if link.finish() {
            std::process::exit(0);
        }
    });
}

async fn open_acp_session(
    state_rc: &Rc<RefCell<HostState>>,
    options: &StartOptions,
) -> Result<InitializeAnswer, String> {
    let init_rx = {
        let mut st = state_rc.borrow_mut();
        let crate::Driver::Acp(drv) = &mut st.driver else {
            return Err("session ended".into());
        };
        drv.rpc_call(
            "initialize",
            json!({
                "protocolVersion": PROTOCOL_VERSION,
                "clientCapabilities": {
                    "fs": { "readTextFile": false, "writeTextFile": false },
                    "terminal": false,
                }
            }),
        )
    };
    let initialized = init_rx.await.map_err(|_| "agy ended".to_string())?;
    if let Some(err) = initialized.get("error") {
        let msg = err
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("agy refused initialize");
        return Err(msg.to_string());
    }
    let proto_ver = initialized
        .get("result")
        .and_then(|r| r.get("protocolVersion"))
        .and_then(Value::as_i64);
    if proto_ver != Some(PROTOCOL_VERSION) {
        let shown = initialized
            .get("result")
            .and_then(|r| r.get("protocolVersion"))
            .map(|v| v.to_string())
            .unwrap_or_else(|| "undefined".to_string());
        return Err(format!(
            "agy speaks ACP version {shown}, not {PROTOCOL_VERSION}"
        ));
    }

    if options.resume.is_some() {
        let can_resume = initialized
            .get("result")
            .and_then(|r| r.get("agentCapabilities"))
            .and_then(|a| a.get("sessionCapabilities"))
            .and_then(|s| s.get("resume"))
            .is_some_and(|v| !v.is_null());
        if !can_resume {
            return Err(
                "this agy does not offer session/resume, so the session cannot go on".to_string(),
            );
        }
    }

    let mut opening = Map::new();
    opening.insert("cwd".into(), Value::String(options.cwd.clone()));
    opening.insert(
        "mcpServers".into(),
        json!([{
            "name": "codeconnect",
            "command": options.mail.command,
            "args": options.mail.args,
            "env": [],
        }]),
    );
    if !options.additional_directories.is_empty() {
        opening.insert(
            "additionalDirectories".into(),
            json!(options.additional_directories),
        );
    }

    let (method, params) = if let Some(resume) = &options.resume {
        opening.insert("sessionId".into(), Value::String(resume.clone()));
        ("session/resume", Value::Object(opening))
    } else {
        ("session/new", Value::Object(opening))
    };

    let open_rx = {
        let mut st = state_rc.borrow_mut();
        let crate::Driver::Acp(drv) = &mut st.driver else {
            return Err("session ended".into());
        };
        drv.rpc_call(method, params)
    };
    let reply = open_rx.await.map_err(|_| "agy ended".to_string())?;
    if let Some(err) = reply.get("error") {
        let fallback = if options.resume.is_some() {
            "agy refused to resume the session"
        } else {
            "agy refused to open the session"
        };
        let msg = err
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or(fallback);
        return Err(msg.to_string());
    }

    let sid = options.resume.clone().unwrap_or_else(|| {
        reply
            .get("result")
            .and_then(|r| r.get("sessionId"))
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string()
    });
    let init_menus = menus(reply.get("result").unwrap_or(&Value::Null));

    {
        let mut st = state_rc.borrow_mut();
        let HostState { link, driver, .. } = &mut *st;
        if let crate::Driver::Acp(drv) = driver {
            drv.session_id = Some(sid.clone());
            drv.forward(link, reply);
        }
    }

    if let Some(model) = &options.model {
        acp_set(
            state_rc,
            &sid,
            "session/set_config_option",
            json!({ "configId": "model", "value": model }),
        )
        .await?;
    }
    if let Some(effort) = &options.effort {
        acp_set(
            state_rc,
            &sid,
            "session/set_config_option",
            json!({ "configId": "thought_level", "value": effort }),
        )
        .await?;
    }
    if let Some(mode) = &options.permission_mode {
        acp_set(
            state_rc,
            &sid,
            "session/set_mode",
            json!({ "modeId": mode }),
        )
        .await?;
    }

    Ok(init_menus)
}

async fn acp_set(
    state_rc: &Rc<RefCell<HostState>>,
    session_id: &str,
    method: &str,
    mut params: Value,
) -> Result<(), String> {
    if let Some(obj) = params.as_object_mut() {
        obj.insert("sessionId".into(), Value::String(session_id.to_string()));
    }
    let rx = {
        let mut st = state_rc.borrow_mut();
        let crate::Driver::Acp(drv) = &mut st.driver else {
            return Err("the session is not taking settings".into());
        };
        if drv.phase == AcpPhase::Ended {
            return Err("the session is not taking settings".into());
        }
        drv.rpc_call(method, params)
    };
    let reply = rx.await.map_err(|_| "agy ended".to_string())?;
    if let Some(err) = reply.get("error") {
        let msg = err
            .get("message")
            .and_then(Value::as_str)
            .map(str::to_string)
            .unwrap_or_else(|| format!("agy refused {method}"));
        return Err(msg);
    }
    Ok(())
}

async fn run_acp_prompts(state_rc: Rc<RefCell<HostState>>, notify: Rc<Notify>) {
    loop {
        let next = {
            let mut st = state_rc.borrow_mut();
            match &mut st.driver {
                crate::Driver::Acp(drv) if drv.phase == AcpPhase::Ended => return,
                crate::Driver::Acp(drv)
                    if drv.early_acp.is_none()
                        && drv.session_id.is_some()
                        && drv.running_turn.is_none() =>
                {
                    if let Some(prompt) = drv.queued_prompts.pop_front() {
                        let sid = drv.session_id.clone().unwrap();
                        drv.running_turn = Some(prompt.uuid.clone());
                        let rx = drv.rpc_call(
                            "session/prompt",
                            json!({
                                "sessionId": sid,
                                "prompt": [{ "type": "text", "text": prompt.text }],
                            }),
                        );
                        Some((prompt.uuid, rx))
                    } else {
                        None
                    }
                }
                _ => None,
            }
        };
        let Some((uuid, rx)) = next else {
            notify.notified().await;
            continue;
        };
        let Ok(reply) = rx.await else {
            continue;
        };
        let mut st = state_rc.borrow_mut();
        let HostState { link, driver, .. } = &mut *st;
        if let crate::Driver::Acp(drv) = driver {
            let reason = reply
                .get("result")
                .and_then(|r| r.get("stopReason"))
                .and_then(Value::as_str)
                .map(str::to_string);
            link.send(Outgoing::Acp {
                turn: Some(uuid),
                message: reply,
            });
            drv.running_turn = None;
            if let Some((stop_uuid, cancelled)) = drv.stopping_turn.take() {
                link.send(Outgoing::Outcome {
                    uuid: stop_uuid,
                    status: OutcomeStatus::Done,
                    detail: None,
                    initialize: None,
                    cancelled: Some(cancelled),
                    terminal_reason: reason,
                });
            }
        }
    }
}

async fn run_acp_settings(state_rc: Rc<RefCell<HostState>>, notify: Rc<Notify>) {
    loop {
        enum NextSetting {
            Run(SettingCommand, String),
            Refuse(SettingCommand),
            Wait,
            Stop,
        }
        let next = {
            let mut st = state_rc.borrow_mut();
            match &mut st.driver {
                crate::Driver::Acp(drv) if drv.phase == AcpPhase::Ended => NextSetting::Stop,
                crate::Driver::Acp(drv) if drv.open_failed => match drv.queued_settings.pop_front()
                {
                    Some(cmd) => NextSetting::Refuse(cmd),
                    None => NextSetting::Wait,
                },
                crate::Driver::Acp(drv) if drv.early_acp.is_none() && drv.session_id.is_some() => {
                    match drv.queued_settings.pop_front() {
                        Some(cmd) => NextSetting::Run(cmd, drv.session_id.clone().unwrap()),
                        None => NextSetting::Wait,
                    }
                }
                crate::Driver::Acp(_) => NextSetting::Wait,
                _ => NextSetting::Stop,
            }
        };
        let (cmd, sid) = match next {
            NextSetting::Stop => return,
            NextSetting::Wait => {
                notify.notified().await;
                continue;
            }
            NextSetting::Refuse(cmd) => {
                state_rc.borrow_mut().link.send(Outgoing::outcome_refused(
                    cmd.uuid().to_string(),
                    "the session is not taking settings",
                ));
                continue;
            }
            NextSetting::Run(cmd, sid) => (cmd, sid),
        };
        let uuid = cmd.uuid().to_string();
        let res = match cmd {
            SettingCommand::SetMode { mode, .. } => {
                acp_set(
                    &state_rc,
                    &sid,
                    "session/set_mode",
                    json!({ "modeId": mode }),
                )
                .await
            }
            SettingCommand::SetModel {
                model: None,
                effort: None,
                ..
            } => Err("nothing to change".to_string()),
            SettingCommand::SetModel { model, effort, .. } => {
                let mut r = Ok(());
                if let Some(m) = model {
                    r = acp_set(
                        &state_rc,
                        &sid,
                        "session/set_config_option",
                        json!({ "configId": "model", "value": m }),
                    )
                    .await;
                }
                if r.is_ok() {
                    if let Some(e) = effort {
                        r = acp_set(
                            &state_rc,
                            &sid,
                            "session/set_config_option",
                            json!({ "configId": "thought_level", "value": e }),
                        )
                        .await;
                    }
                }
                r
            }
        };
        let mut st = state_rc.borrow_mut();
        match res {
            Ok(()) => st.link.send(Outgoing::outcome_done(uuid)),
            Err(detail) => st.link.send(Outgoing::outcome_refused(uuid, detail)),
        }
    }
}

async fn run_acp_stdin(
    state_rc: Rc<RefCell<HostState>>,
    mut stdin: ChildStdin,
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
                crate::Driver::Acp(drv) => drv.stdin_writes.pop_front(),
                _ => return,
            }
        };
        match next {
            Some(Some(line)) => {
                if stopping {
                    let ok = tokio::time::timeout(std::time::Duration::from_millis(50), async {
                        stdin.write_all(line.as_bytes()).await?;
                        stdin.flush().await
                    })
                    .await
                    .is_ok_and(|r| r.is_ok());
                    if !ok {
                        break;
                    }
                } else {
                    tokio::select! {
                        biased;
                        _ = &mut stop_rx => {
                            // Current blocked write was interrupted by stop; drop stdin promptly.
                            break;
                        }
                        res = async {
                            stdin.write_all(line.as_bytes()).await?;
                            stdin.flush().await
                        } => {
                            if res.is_err() {
                                break;
                            }
                        }
                    }
                }
            }
            Some(None) => {
                drop(stdin);
                return;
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
}

async fn read_acp_stdout(state_rc: &Rc<RefCell<HostState>>, mut stdout: ChildStdout) {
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
                            handle_acp_line(state_rc, text);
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
                handle_acp_line(state_rc, text);
            }
        }
    }
}

fn handle_acp_line(state_rc: &Rc<RefCell<HostState>>, text: &str) {
    let Ok(val) = serde_json::from_str::<Value>(text) else {
        return;
    };
    if !val.is_object() {
        return;
    }

    let mut st = state_rc.borrow_mut();
    let HostState { link, driver, .. } = &mut *st;
    let crate::Driver::Acp(drv) = driver else {
        return;
    };
    if drv.exited_sent {
        return;
    }

    let method = val.get("method").and_then(Value::as_str);
    let id = val.get("id").filter(|v| !v.is_null());

    if let (Some("session/request_permission"), Some(id_val)) = (method, id) {
        let id_val = id_val.clone();
        let params = val.get("params").and_then(Value::as_object);
        let update = params
            .and_then(|p| p.get("toolCall"))
            .and_then(Value::as_object);
        let options_val = params
            .and_then(|p| p.get("options"))
            .filter(|v| !v.is_null())
            .cloned()
            .unwrap_or_else(|| Value::Array(Vec::new()));
        let parsed_options: Vec<(String, String)> = options_val
            .as_array()
            .map(|arr| {
                arr.iter()
                    .filter_map(|o| {
                        let oid = o.get("optionId")?.as_str()?.to_string();
                        let kind = o.get("kind")?.as_str()?.to_string();
                        Some((oid, kind))
                    })
                    .collect()
            })
            .unwrap_or_default();

        let tool_internal_name = update
            .and_then(|u| u.get("name"))
            .and_then(Value::as_str)
            .unwrap_or("");
        if READING_TOOLS.contains(&tool_internal_name) {
            if let Some((allow_id, _)) = parsed_options.iter().find(|(_, k)| k == "allow_once") {
                let mut obj = Map::new();
                obj.insert("id".into(), id_val);
                obj.insert(
                    "result".into(),
                    json!({ "outcome": { "outcome": "selected", "optionId": allow_id } }),
                );
                drv.write_jsonrpc(obj);
                return;
            }
        }

        let tool_use_id = format!("{}/{}", drv.start_uuid, json_id_key(&id_val));
        // A CodeConnect tool's card is named by agy's name for it, as Claude's is, since agy's title ("Run
        // mcp_codeconnect_msg_send") says nothing of what it asks; every other card keeps agy's title.
        let tool_name = update
            .and_then(|u| {
                u.get("name")
                    .filter(|v| {
                        v.as_str()
                            .is_some_and(|n| n.starts_with("mcp_codeconnect_"))
                    })
                    .or_else(|| u.get("title").filter(|v| !v.is_null()))
                    .or_else(|| u.get("kind").filter(|v| !v.is_null()))
            })
            .and_then(Value::as_str)
            .unwrap_or("tool")
            .to_string();
        let input = update
            .and_then(|u| u.get("rawInput"))
            .filter(|v| !v.is_null())
            .cloned()
            .unwrap_or_else(|| json!({}));
        let request = PermissionRequest {
            tool_use_id: tool_use_id.clone(),
            tool_name,
            input,
            options: options_val,
        };
        if !drv.held.contains_key(&tool_use_id) {
            drv.held_order.push(tool_use_id.clone());
        }
        drv.held.insert(
            tool_use_id,
            AcpHeld {
                id: id_val,
                request: request.clone(),
                options: parsed_options,
            },
        );
        link.send(Outgoing::Permission { request });
    } else if let (Some(m), Some(id_val)) = (method, id) {
        let mut obj = Map::new();
        obj.insert("id".into(), id_val.clone());
        obj.insert(
            "error".into(),
            json!({ "code": -32601, "message": format!("{m} is not offered") }),
        );
        drv.write_jsonrpc(obj);
    } else if method.is_some() {
        drv.forward(link, val);
    } else if let Some(num_id) = id.and_then(Value::as_i64) {
        if let Some(tx) = drv.calls.remove(&num_id) {
            let _ = tx.send(val);
        }
    }
}

/// Find any processes still alive in the host's process group (excluding the host itself).
async fn leftovers() -> Vec<i32> {
    let my_pid = std::process::id() as i32;
    #[cfg(unix)]
    {
        // Only reap processes in our own process group if we lead it.
        if unsafe { libc::getpgrp() } != my_pid {
            return Vec::new();
        }
    }
    #[cfg(target_os = "linux")]
    {
        let mut pids = Vec::new();
        let Ok(entries) = std::fs::read_dir("/proc") else {
            return pids;
        };
        for entry in entries.flatten() {
            let name = entry.file_name();
            let Some(pid) = name.to_str().and_then(|s| s.parse::<i32>().ok()) else {
                continue;
            };
            if pid <= 0 || pid == my_pid {
                continue;
            }
            let Ok(stat) = std::fs::read_to_string(entry.path().join("stat")) else {
                continue;
            };
            let Some(rparen) = stat.rfind(')') else {
                continue;
            };
            let rest = stat[rparen + 1..].trim_start();
            // Fields after `(comm)`: state(0), ppid(1), pgrp(2)
            let mut fields = rest.split_ascii_whitespace();
            let state = fields.next();
            let _ppid = fields.next();
            let pgrp = fields.next().and_then(|s| s.parse::<i32>().ok());
            if pgrp == Some(my_pid) && state != Some("Z") {
                pids.push(pid);
            }
        }
        pids
    }
    #[cfg(not(target_os = "linux"))]
    {
        let Ok(out) = Command::new("/bin/ps")
            .args(["-A", "-o", "pid=,pgid=,state=,comm="])
            .output()
            .await
        else {
            return Vec::new();
        };
        let text = String::from_utf8_lossy(&out.stdout);
        let mut pids = Vec::new();
        for line in text.lines() {
            let mut parts = line.split_whitespace();
            let (Some(pid_s), Some(pgid_s), Some(state), Some(comm)) =
                (parts.next(), parts.next(), parts.next(), parts.next())
            else {
                continue;
            };
            let (Ok(pid), Ok(pgid)) = (pid_s.parse::<i32>(), pgid_s.parse::<i32>()) else {
                continue;
            };
            if pid > 0
                && pgid == my_pid
                && pid != my_pid
                && !state.starts_with('Z')
                && comm.rsplit('/').next() != Some("ps")
            {
                pids.push(pid);
            }
        }
        pids
    }
}

async fn end_leftovers() {
    let signal_all = |pids: &[i32], sig: i32| {
        #[cfg(unix)]
        for &pid in pids {
            if pid > 0 {
                unsafe {
                    libc::kill(pid, sig);
                }
            }
        }
    };
    let initial = leftovers().await;
    if initial.is_empty() {
        return;
    }
    signal_all(&initial, libc::SIGTERM);
    for _ in 0..20 {
        if leftovers().await.is_empty() {
            return;
        }
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    }
    let remaining = leftovers().await;
    signal_all(&remaining, libc::SIGKILL);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn menus_sorts_efforts_lowest_first_and_excludes_family_ids() {
        let opening = json!({
            "configOptions": [
                {
                    "category": "model",
                    "options": [
                        { "value": "gemini-4", "name": "Gemini 4" },
                        { "value": "gemini-4-pro", "name": "Gemini 4 Pro" }
                    ]
                },
                {
                    "category": "mode",
                    "options": [{ "value": "code", "name": "Code" }]
                }
            ],
            "models": {
                "availableModels": [
                    { "modelId": "gemini-4-high" },
                    { "modelId": "gemini-4-pro" },
                    { "modelId": "gemini-4-low" },
                    { "modelId": "gemini-4-custom" },
                    { "modelId": "gemini-4-medium" }
                ]
            }
        });
        let ans = menus(&opening);
        assert_eq!(ans.models.len(), 2);
        assert_eq!(
            ans.models[0]["supportedEffortLevels"],
            json!(["low", "medium", "high", "custom"])
        );
        assert_eq!(ans.modes, vec![json!({ "value": "code", "label": "Code" })]);
    }
}
