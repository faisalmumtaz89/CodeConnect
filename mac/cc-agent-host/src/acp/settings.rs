//! Dynamic ACP config-option tracking and serialized settings runner (`SetModel`, `SetMode`).

use std::cell::RefCell;
use std::rc::Rc;

use protocol::acp::common::find_config_id_by_category;
use protocol::acp::spec::AcpSpec;
use serde_json::{json, Value};
use tokio::sync::Notify;

use crate::claude::SettingCommand;
use crate::link::Outgoing;
use crate::HostState;

use super::driver::AcpPhase;

/// Per-session ACP configuration option IDs discovered from `session/new` / `session/load` /
/// `session/resume`, `config_option_update` notifications, and `session/set_config_option` replies.
#[derive(Debug, Clone)]
pub(super) struct ConfigState {
    pub model_config_id: String,
    pub effort_config_id: String,
    pub mode_config_id: Option<String>,
    /// True only when a `category == "model"` entry was actually advertised in `configOptions`.
    pub has_model_config_option: bool,
    pub has_legacy_models: bool,
    pub has_legacy_modes: bool,
}

impl ConfigState {
    pub fn from_spec(spec: &'static AcpSpec) -> Self {
        Self {
            model_config_id: spec.config_ids.default_model_id.to_string(),
            effort_config_id: spec.config_ids.default_effort_id.to_string(),
            mode_config_id: None,
            has_model_config_option: false,
            has_legacy_models: false,
            has_legacy_modes: false,
        }
    }

    pub fn update_from_opening(&mut self, open_result: &Value) {
        self.has_legacy_models = open_result.get("models").is_some_and(Value::is_object);
        self.has_legacy_modes = open_result.get("modes").is_some_and(Value::is_object);
        if let Some(opts) = open_result.get("configOptions") {
            self.update_from_config_options(opts);
        }
    }

    pub fn update_from_config_options(&mut self, config_options: &Value) {
        if let Some(id) = find_config_id_by_category(config_options, "model") {
            self.model_config_id = id;
            self.has_model_config_option = true;
        }
        if let Some(id) = find_config_id_by_category(config_options, "thought_level") {
            self.effort_config_id = id;
        }
        if let Some(id) = find_config_id_by_category(config_options, "mode") {
            self.mode_config_id = Some(id);
        }
    }
}

/// Issue an ACP setting RPC and return either the raw reply `Value` or `(rpc_error_code, message)`.
async fn acp_set_raw(
    state_rc: &Rc<RefCell<HostState>>,
    spec: &'static AcpSpec,
    session_id: &str,
    method: &str,
    mut params: Value,
) -> Result<Value, (Option<i64>, String)> {
    if let Some(obj) = params.as_object_mut() {
        obj.insert("sessionId".into(), Value::String(session_id.to_string()));
    }
    let rx = {
        let mut st = state_rc.borrow_mut();
        let crate::Driver::Acp(drv) = &mut st.driver else {
            return Err((None, "the session is not taking settings".into()));
        };
        if drv.phase == AcpPhase::Ended || drv.stop_requested || drv.stdin_closed {
            return Err((None, "the session is not taking settings".into()));
        }
        drv.rpc_call(method, params)
    };
    let reply = rx
        .await
        .map_err(|_| (None, format!("{} ended", spec.binary_name)))?;
    if let Some(err) = reply.get("error") {
        let code = err.get("code").and_then(Value::as_i64);
        let msg = err
            .get("message")
            .and_then(Value::as_str)
            .map(str::to_string)
            .unwrap_or_else(|| format!("{} refused {method}", spec.binary_name));
        return Err((code, msg));
    }
    if let Some(opts) = reply.pointer("/result/configOptions") {
        let mut st = state_rc.borrow_mut();
        let HostState { link, driver, .. } = &mut *st;
        if let crate::Driver::Acp(drv) = driver {
            drv.config_state.update_from_config_options(opts);
            // The settings the agent confirms in its reply reach the daemon as its own `config_option_update` would.
            drv.forward_value(
                link,
                json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": session_id,
                    "update": {"sessionUpdate": "config_option_update", "configOptions": opts}}}),
            );
        }
    }
    Ok(reply)
}

/// Apply a model selection using `session/set_config_option` (when a `model` configOption is
/// advertised or no legacy `models` object exists) or legacy `session/set_model`.
pub(super) async fn apply_model(
    state_rc: &Rc<RefCell<HostState>>,
    spec: &'static AcpSpec,
    session_id: &str,
    model: &str,
) -> Result<(), String> {
    let (use_config, config_id) = {
        let st = state_rc.borrow();
        let crate::Driver::Acp(drv) = &st.driver else {
            return Err("the session is not taking settings".into());
        };
        (
            drv.config_state.has_model_config_option || !drv.config_state.has_legacy_models,
            drv.config_state.model_config_id.clone(),
        )
    };
    if use_config {
        acp_set_raw(
            state_rc,
            spec,
            session_id,
            "session/set_config_option",
            json!({ "configId": config_id, "value": model }),
        )
        .await
        .map(|_| ())
        .map_err(|(_, msg)| msg)
    } else {
        acp_set_raw(
            state_rc,
            spec,
            session_id,
            "session/set_model",
            json!({ "modelId": model }),
        )
        .await
        .map(|_| ())
        .map_err(|(_, msg)| msg)
    }
}

/// Apply a reasoning-effort / thought-level selection using the dynamically discovered `configId`.
pub(super) async fn apply_effort(
    state_rc: &Rc<RefCell<HostState>>,
    spec: &'static AcpSpec,
    session_id: &str,
    effort: &str,
) -> Result<(), String> {
    let config_id = {
        let st = state_rc.borrow();
        let crate::Driver::Acp(drv) = &st.driver else {
            return Err("the session is not taking settings".into());
        };
        drv.config_state.effort_config_id.clone()
    };
    acp_set_raw(
        state_rc,
        spec,
        session_id,
        "session/set_config_option",
        json!({ "configId": config_id, "value": effort }),
    )
    .await
    .map(|_| ())
    .map_err(|(_, msg)| msg)
}

/// What [`apply_mode`] answers when the agent takes a mode only between turns.
const MODE_BUSY: &str = "mode cannot be changed while a turn is running";

/// Apply a permission mode selection via `session/set_mode` or `session/set_config_option`,
/// translating provider-specific busy-mode errors through `spec.hooks.is_mode_change_busy`.
pub(super) async fn apply_mode(
    state_rc: &Rc<RefCell<HostState>>,
    spec: &'static AcpSpec,
    session_id: &str,
    mode: &str,
) -> Result<(), String> {
    let (mode_config_id, tell, was_full_access) = {
        let mut st = state_rc.borrow_mut();
        let crate::Driver::Acp(drv) = &mut st.driver else {
            return Err("the session is not taking settings".into());
        };
        // A mode chosen now replaces one still held to the turn's end.
        drv.deferred_mode = None;
        // Leaving full access takes effect before the agent is told: its next request, which may follow its answer at once,
        // is a card.
        let was_full_access = drv.full_access;
        if mode != protocol::acp::FULL_ACCESS {
            drv.full_access = false;
        }
        // Full access, and the asking mode of an agent that lists none, are the host's: it answers the agent's requests or it
        // does not, and the agent is told nothing. Except that an agent in its plan mode writes nothing whatever the host
        // answers: it is first told its working mode.
        let tell = if mode != protocol::acp::FULL_ACCESS && mode != protocol::acp::ASK {
            Some(mode)
        } else if mode == protocol::acp::FULL_ACCESS {
            spec.plan_exit
                .filter(|(plan, _)| drv.agent_mode.as_deref() == Some(*plan))
                .map(|(_, working)| working)
        } else {
            None
        };
        let config_id = if spec.config_ids.use_set_mode_rpc {
            None
        } else {
            drv.config_state.mode_config_id.clone()
        };
        (config_id, tell, was_full_access)
    };
    let Some(tell) = tell else {
        return switched_to(state_rc, mode);
    };
    let res = if let Some(config_id) = mode_config_id {
        acp_set_raw(
            state_rc,
            spec,
            session_id,
            "session/set_config_option",
            json!({ "configId": config_id, "value": tell }),
        )
        .await
    } else {
        acp_set_raw(
            state_rc,
            spec,
            session_id,
            "session/set_mode",
            json!({ "modeId": tell }),
        )
        .await
    };
    if let Err((code, msg)) = res {
        // The agent kept its mode, so the session keeps the one it was in.
        if let crate::Driver::Acp(drv) = &mut state_rc.borrow_mut().driver {
            drv.full_access = was_full_access;
        }
        return Err(match (code, spec.hooks.is_mode_change_busy) {
            (Some(c), Some(check_busy)) if check_busy(c, &msg) => MODE_BUSY.to_string(),
            _ => msg,
        });
    }
    switched_to(state_rc, mode)
}

/// The session is in `mode` from now: in full access the host answers the agent's requests, in any other mode it does not,
/// and the daemon is told the mode the session is in as the agent's own `current_mode_update` would tell it.
fn switched_to(state_rc: &Rc<RefCell<HostState>>, mode: &str) -> Result<(), String> {
    let mut st = state_rc.borrow_mut();
    let HostState { link, driver, .. } = &mut *st;
    let crate::Driver::Acp(drv) = driver else {
        return Err("the session is not taking settings".into());
    };
    drv.full_access = mode == protocol::acp::FULL_ACCESS;
    let sid = drv.session_id.clone().unwrap_or_default();
    drv.forward_value(
        link,
        json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid,
            "update": {"sessionUpdate": "current_mode_update", "currentModeId": mode}}}),
    );
    Ok(())
}

/// Serialized background task applying queued `SetModel` and `SetMode` commands in FIFO order.
pub(super) async fn run_acp_settings(
    state_rc: Rc<RefCell<HostState>>,
    spec: &'static AcpSpec,
    notify: Rc<Notify>,
) {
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
                crate::Driver::Acp(drv)
                    if drv.open_failed || drv.stop_requested || drv.stdin_closed =>
                {
                    match drv.queued_settings.pop_front() {
                        Some(cmd) => NextSetting::Refuse(cmd),
                        None => NextSetting::Wait,
                    }
                }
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
                let res = apply_mode(&state_rc, spec, &sid, &mode).await;
                if res.as_ref().err().map(String::as_str) != Some(MODE_BUSY) {
                    res
                } else {
                    // The agent takes a mode only between turns: the choice is taken as made, which the daemon words as
                    // applying from the next turn, and the host gives it to the agent when the turn ends, before the next
                    // prompt starts (`apply_deferred_mode`). Settings that follow in the same turn do not wait for it. When
                    // no turn runs after all, it is given now.
                    let now = {
                        let mut st = state_rc.borrow_mut();
                        let HostState { link, driver, .. } = &mut *st;
                        link.send(Outgoing::outcome_done(uuid.clone()));
                        match driver {
                            crate::Driver::Acp(drv) if drv.running_turn.is_some() => {
                                drv.deferred_mode = Some(mode);
                                None
                            }
                            _ => Some(mode),
                        }
                    };
                    if let Some(mode) = now {
                        apply_deferred_mode(&state_rc, spec, &sid, &mode).await;
                    }
                    continue;
                }
            }
            SettingCommand::SetModel {
                model: None,
                effort: None,
                ..
            } => Err("nothing to change".to_string()),
            SettingCommand::SetModel { model, effort, .. } => {
                let mut r = Ok(());
                if let Some(m) = model {
                    r = apply_model(&state_rc, spec, &sid, &m).await;
                }
                if r.is_ok() {
                    if let Some(e) = effort {
                        r = apply_effort(&state_rc, spec, &sid, &e).await;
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

/// Give the agent the mode it could not take during the turn, now that the turn has ended. If it then refuses it, an agent's
/// own mode stays the one it is in; full access, which the host holds, is ended all the same: the host stops answering for
/// the agent, so its next request is a card, and the session reports the mode asked for, which is what the host now does.
pub(super) async fn apply_deferred_mode(
    state_rc: &Rc<RefCell<HostState>>,
    spec: &'static AcpSpec,
    session_id: &str,
    mode: &str,
) {
    if let Err(refusal) = apply_mode(state_rc, spec, session_id, mode).await {
        eprintln!("the agent refused the mode {mode} at the turn's end: {refusal}");
        if holds_full_access(state_rc) {
            let _ = switched_to(state_rc, mode);
        }
    }
}

/// Whether the host holds the session in full access, answering the agent's requests itself.
fn holds_full_access(state_rc: &Rc<RefCell<HostState>>) -> bool {
    matches!(&state_rc.borrow().driver, crate::Driver::Acp(drv) if drv.full_access)
}
