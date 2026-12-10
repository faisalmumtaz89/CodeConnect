//! Provider-agnostic ACP child spawn planning and open handshake
//! (`initialize` -> optional `authenticate` -> `session/new` | `session/resume` | `session/load`
//! -> initial settings).

use std::cell::RefCell;
use std::process::Stdio;
use std::rc::Rc;

use protocol::acp::common::default_extract_menus;
use protocol::acp::spec::{AcpSpec, NotTrustedPolicy};
use protocol::host::{InitializeAnswer, StartOptions, Trust};
use serde_json::{json, Map, Value};
use tokio::process::Command;

use crate::HostState;

use super::driver::AcpPhase;
use super::settings::{apply_effort, apply_mode, apply_model};
use super::transport::mcp_server_env;

pub(super) const PROTOCOL_VERSION: i64 = 1;

/// Pure, testable description of the ACP child process spawn parameters.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct SpawnPlan {
    pub program: String,
    pub args: Vec<String>,
    pub env_set: Vec<(String, String)>,
    pub env_remove: Vec<String>,
}

/// Build the exact command, arguments, and environment mutations for launching an ACP child,
/// enforcing [`NotTrustedPolicy`] fail-closed before any process is spawned.
pub(super) fn build_spawn_plan(
    spec: &'static AcpSpec,
    options: &StartOptions,
    env_lookup: impl Fn(&str) -> Option<String>,
) -> Result<SpawnPlan, String> {
    let no_asking = spec.no_asking_for(options.permission_mode.as_deref());
    let launch_args = no_asking.map_or(spec.acp_args, |no_asking| no_asking.acp_args);
    let mut args: Vec<String> = launch_args.iter().map(|s| (*s).to_string()).collect();

    if let (Some(env_var), Some(flag)) = (spec.account_env_var, spec.account_home_flag) {
        if let Some(home) = env_lookup(env_var).filter(|v| !v.is_empty()) {
            args.push(flag.to_string());
            args.push(home);
        }
    }

    if let Some(build_extra) = spec.hooks.build_extra_args {
        build_extra(options, &mut args);
    }

    let env_remove: Vec<String> = spec.scrub_env.iter().map(|s| (*s).to_string()).collect();
    let no_asking_env = no_asking.map_or(&[][..], |no_asking| no_asking.env);
    let mut env_set: Vec<(String, String)> = spec
        .static_env
        .iter()
        .filter(|(k, _)| !no_asking_env.iter().any(|(set, _)| set == k))
        .chain(no_asking_env)
        .map(|(k, v)| ((*k).to_string(), (*v).to_string()))
        .collect();

    // An account's home ccd set for this start, a folder of CodeConnect's own accounts, is kept where the provider's
    // scrub removes the variable it is in (OpenCode's XDG_DATA_HOME): set again after the scrub. Any other value of that
    // variable, the person's own, is scrubbed as before.
    if let Some(var) = spec
        .account_env_var
        .filter(|var| spec.scrub_env.contains(var))
    {
        let accounts = protocol::root_dir().join("accounts");
        if let Some(home) =
            env_lookup(var).filter(|home| std::path::Path::new(home).starts_with(&accounts))
        {
            env_set.push((
                "XDG_STATE_HOME".into(),
                std::path::Path::new(&home)
                    .join("state")
                    .to_string_lossy()
                    .into_owned(),
            ));
            env_set.push((var.to_string(), home));
        }
    }

    if options.trust == Trust::NotTrusted {
        match spec.not_trusted_policy {
            NotTrustedPolicy::Isolate {
                extra_args,
                extra_env,
            } => {
                args.extend(extra_args.iter().map(|s| (*s).to_string()));
                env_set.extend(
                    extra_env
                        .iter()
                        .map(|(k, v)| ((*k).to_string(), (*v).to_string())),
                );
            }
            NotTrustedPolicy::RefuseUntrusted => {
                return Err(format!(
                    "{} cannot start in an untrusted folder because it cannot isolate project-local hooks or MCP servers",
                    spec.product_name
                ));
            }
        }
    }

    Ok(SpawnPlan {
        program: options.claude_path.clone(),
        args,
        env_set,
        env_remove,
    })
}

/// Write `spec.support_files` under `dir` and name it where `args` say `{support_dir}`.
pub(super) fn with_support_files(
    spec: &AcpSpec,
    args: Vec<String>,
    dir: &std::path::Path,
) -> Result<Vec<String>, String> {
    for (path, contents) in spec.support_files {
        let file = dir.join(path);
        if let Some(parent) = file.parent() {
            std::fs::create_dir_all(parent)
                .map_err(|e| format!("support folder {}: {e}", parent.display()))?;
        }
        std::fs::write(&file, contents)
            .map_err(|e| format!("support file {}: {e}", file.display()))?;
    }
    let dir = dir.to_string_lossy();
    Ok(args
        .into_iter()
        .map(|a| a.replace("{support_dir}", &dir))
        .collect())
}

/// Build a configured [`tokio::process::Command`] from [`build_spawn_plan`].
pub(super) fn build_spawn_command(
    spec: &'static AcpSpec,
    options: &StartOptions,
) -> Result<Command, String> {
    let plan = build_spawn_plan(spec, options, |k| std::env::var(k).ok())?;
    let args = match crate::RUN_DIR.get() {
        Some(run_dir) => with_support_files(spec, plan.args, &run_dir.join("support"))?,
        None if spec.support_files.is_empty() => plan.args,
        None => return Err("the host has no run folder for its support files".into()),
    };
    let mut cmd = Command::new(&plan.program);
    cmd.args(&args)
        .current_dir(&options.cwd)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit());
    for var in &plan.env_remove {
        cmd.env_remove(var);
    }
    for (k, v) in &plan.env_set {
        cmd.env(k, v);
    }
    if spec.provider == protocol::acp::AcpProvider::Copilot {
        let dir = std::env::var_os("COPILOT_HOME")
            .map(std::path::PathBuf::from)
            .ok_or("Choose a Copilot account before starting.")?;
        let root = protocol::root_dir().join("accounts/copilot");
        dir.file_name()
            .and_then(|s| s.to_str())
            .filter(|s| dir.parent() == Some(root.as_path()) && protocol::uid::is_well_formed(s))
            .ok_or("Invalid Copilot account directory.")?;
        protocol::acp::providers::copilot::read_config(&dir.join("config.json"))
            .ok()
            .filter(|v| protocol::acp::providers::copilot::selected_login(v).is_some())
            .ok_or("Sign in to this Copilot account again.")?;
        for name in spec.account_outranking {
            cmd.env_remove(name);
        }
        cmd.env("COPILOT_DISABLE_KEYTAR", "1")
            .env("GH_CONFIG_DIR", dir.join("gh"));
    }
    Ok(cmd)
}

/// Lookup an environment variable as seen by the spawned child process: keys scrubbed by
/// `spec.scrub_env` return `None` (unless re-injected by `static_env` or untrusted isolation),
/// and `static_env` overrides the host environment.
fn child_env_lookup(spec: &'static AcpSpec, options: &StartOptions, key: &str) -> Option<String> {
    if options.trust == Trust::NotTrusted {
        if let NotTrustedPolicy::Isolate { extra_env, .. } = spec.not_trusted_policy {
            if let Some((_, v)) = extra_env.iter().rev().find(|(k, _)| *k == key) {
                return Some((*v).to_string());
            }
        }
    }
    if let Some((_, v)) = spec.static_env.iter().rev().find(|(k, _)| *k == key) {
        return Some((*v).to_string());
    }
    if spec.scrub_env.contains(&key) {
        return None;
    }
    std::env::var(key).ok()
}

/// Extract advertised `authMethods` IDs from an ACP `initialize` result (accepting both objects
/// `{ "id": "..." }` per the ACP schema and plain strings).
fn extract_auth_method_ids(init_result: &Value) -> Vec<String> {
    let Some(arr) = init_result.get("authMethods").and_then(Value::as_array) else {
        return Vec::new();
    };
    arr.iter()
        .filter_map(|item| {
            item.as_str()
                .or_else(|| item.get("id").and_then(Value::as_str))
                .filter(|s| !s.is_empty())
                .map(str::to_string)
        })
        .collect()
}

/// Build the `initialize` RPC `params` object according to [`AcpSpec`], omitting optional keys
/// when unused so providers with strict capability contracts stay byte-compatible.
pub(super) fn build_initialize_params(spec: &'static AcpSpec) -> Value {
    let mut caps = Map::new();
    caps.insert(
        "fs".into(),
        json!({ "readTextFile": false, "writeTextFile": false }),
    );
    caps.insert("terminal".into(), Value::Bool(false));
    if spec.capabilities.advertise_elicitation_form {
        caps.insert("elicitation".into(), json!({ "form": {} }));
    }
    if !spec.capabilities.client_capability_meta.is_empty() {
        let mut meta = Map::new();
        for &(k, v) in spec.capabilities.client_capability_meta {
            meta.insert(k.to_string(), Value::Bool(v));
        }
        caps.insert("_meta".into(), Value::Object(meta));
    }

    let mut params = Map::new();
    params.insert(
        "protocolVersion".into(),
        Value::Number(PROTOCOL_VERSION.into()),
    );
    params.insert("clientCapabilities".into(), Value::Object(caps));
    if let Some((name, version)) = spec.client_info {
        params.insert(
            "clientInfo".into(),
            json!({ "name": name, "version": version }),
        );
    }
    Value::Object(params)
}

/// Filter withheld slash commands (`spec.withheld_commands`) out of a JSON command array (used
/// both on `InitializeAnswer.commands` and streaming `available_commands_update` notifications).
pub(super) fn filter_withheld_commands(commands: &mut Vec<Value>, withheld: &[&str]) {
    if withheld.is_empty() {
        return;
    }
    commands.retain(|cmd| {
        let Some(name) = cmd.get("name").and_then(Value::as_str) else {
            return true;
        };
        let bare = name.trim().strip_prefix('/').unwrap_or(name.trim());
        !withheld.iter().any(|w| {
            let bare_w = w.trim().strip_prefix('/').unwrap_or(w.trim());
            bare_w.eq_ignore_ascii_case(bare)
        })
    });
}

/// Check whether `open_result` already reports `expected_model` as its active model.
fn open_result_has_model(open_result: &Value, expected_model: &str) -> bool {
    if let Some(arr) = open_result.get("configOptions").and_then(Value::as_array) {
        if arr.iter().any(|opt| {
            opt.get("category").and_then(Value::as_str) == Some("model")
                && opt.get("currentValue").and_then(Value::as_str) == Some(expected_model)
        }) {
            return true;
        }
    }
    open_result
        .pointer("/models/currentModelId")
        .and_then(Value::as_str)
        == Some(expected_model)
}

/// The model a session opening reply says the session is on: its `model` configOption's, else its legacy
/// `models.currentModelId`.
fn open_result_model(open_result: &Value) -> Option<String> {
    open_result
        .get("configOptions")
        .and_then(Value::as_array)
        .and_then(|options| {
            options
                .iter()
                .find(|opt| opt.get("category").and_then(Value::as_str) == Some("model"))
        })
        .and_then(|opt| opt.get("currentValue").and_then(Value::as_str))
        .or_else(|| {
            open_result
                .pointer("/models/currentModelId")
                .and_then(Value::as_str)
        })
        .map(str::to_owned)
}

/// Helper: check capability flag that may be advertised either as `{}` (object) or `true`.
/// Explicit `false` or `null` fails closed.
fn capability_enabled(val: Option<&Value>) -> bool {
    val.is_some_and(|v| v.is_object() || v == &Value::Bool(true))
}

/// Execute the full ACP opening handshake against the connected child stream.
pub(super) async fn open_acp_session(
    state_rc: &Rc<RefCell<HostState>>,
    spec: &'static AcpSpec,
    options: &StartOptions,
) -> Result<InitializeAnswer, String> {
    let binary = spec.binary_name;
    let init_rx = {
        let mut st = state_rc.borrow_mut();
        let crate::Driver::Acp(drv) = &mut st.driver else {
            return Err("session ended".into());
        };
        if drv.phase == AcpPhase::Ended || drv.stdin_closed {
            return Err(format!("{binary} ended"));
        }
        drv.rpc_call("initialize", build_initialize_params(spec))
    };
    let initialized = init_rx.await.map_err(|_| format!("{binary} ended"))?;
    if let Some(err) = initialized.get("error") {
        let msg = err
            .get("message")
            .and_then(Value::as_str)
            .map(str::to_string)
            .unwrap_or_else(|| format!("{binary} refused initialize"));
        return Err(msg);
    }
    let init_result = initialized.get("result").unwrap_or(&Value::Null);
    let proto_ver = init_result.get("protocolVersion").and_then(Value::as_i64);
    if proto_ver != Some(PROTOCOL_VERSION) {
        let shown = init_result
            .get("protocolVersion")
            .map(|v| v.to_string())
            .unwrap_or_else(|| "undefined".to_string());
        return Err(format!(
            "{binary} speaks ACP version {shown}, not {PROTOCOL_VERSION}"
        ));
    }

    // Optional provider-selected `authenticate` handshake using scrubbed child env.
    let mut email = None;
    if let Some(select_auth) = spec.hooks.select_auth_method {
        let methods = extract_auth_method_ids(init_result);
        let lookup = |k: &str| child_env_lookup(spec, options, k);
        if let Some(method_id) = select_auth(&methods, &lookup) {
            let auth_rx = {
                let mut st = state_rc.borrow_mut();
                let crate::Driver::Acp(drv) = &mut st.driver else {
                    return Err("session ended".into());
                };
                if drv.phase == AcpPhase::Ended || drv.stdin_closed {
                    return Err(format!("{binary} ended"));
                }
                drv.rpc_call("authenticate", json!({ "methodId": method_id }))
            };
            let auth_reply = auth_rx.await.map_err(|_| format!("{binary} ended"))?;
            if let Some(err) = auth_reply.get("error") {
                let msg = err
                    .get("message")
                    .and_then(Value::as_str)
                    .map(str::to_string)
                    .unwrap_or_else(|| format!("{binary} authentication failed"));
                return Err(msg);
            }
            if spec.provider == protocol::acp::AcpProvider::Grok {
                email = auth_reply
                    .pointer("/result/_meta/email")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned);
            }
        }
    }

    // Select `session/new`, `session/resume`, or `session/load` based on advertised capabilities.
    let agent_caps = init_result.get("agentCapabilities");
    let can_resume = capability_enabled(
        agent_caps
            .and_then(|a| a.get("sessionCapabilities"))
            .and_then(|s| s.get("resume")),
    );
    let can_load = agent_caps
        .and_then(|a| a.get("loadSession"))
        .and_then(Value::as_bool)
        == Some(true)
        || capability_enabled(
            agent_caps
                .and_then(|a| a.get("sessionCapabilities"))
                .and_then(|s| s.get("load")),
        );

    let (method, is_load) = if options.resume.is_some() {
        if spec.capabilities.require_resume {
            if !can_resume {
                return Err(format!(
                    "this {binary} does not offer session/resume, so the session cannot go on"
                ));
            }
            ("session/resume", false)
        } else if spec.capabilities.prefer_resume && can_resume {
            ("session/resume", false)
        } else if can_load {
            ("session/load", true)
        } else if can_resume {
            ("session/resume", false)
        } else {
            return Err(format!(
                "this {binary} does not offer session/load or session/resume, so the session cannot go on"
            ));
        }
    } else {
        ("session/new", false)
    };

    // When reopening moves a session into the caller's cwd, query `session/list` (bounded
    // pagination with page-token cycle protection) and reopen in the session's listed folder if found.
    let reopen_cwd = if let Some(resume_id) = options.resume.as_deref() {
        let can_list = capability_enabled(
            agent_caps
                .and_then(|a| a.get("sessionCapabilities"))
                .and_then(|s| s.get("list")),
        );
        if spec.capabilities.reopen_moves_session && can_list {
            lookup_listed_session_folder(state_rc, binary, resume_id).await?
        } else {
            None
        }
    } else {
        None
    };

    let mut opening = Map::new();
    opening.insert(
        "cwd".into(),
        Value::String(reopen_cwd.unwrap_or_else(|| options.cwd.clone())),
    );
    if spec.capabilities.supports_mcp_bridge {
        let mcp_env = mcp_server_env(std::env::var(protocol::ENV_SESSION_UID).ok().as_deref());
        opening.insert(
            "mcpServers".into(),
            json!([{
                "name": "codeconnect",
                "command": options.mail.command,
                "args": options.mail.args,
                "env": mcp_env,
            }]),
        );
    } else {
        opening.insert("mcpServers".into(), Value::Array(Vec::new()));
    }
    if spec.capabilities.supports_additional_directories
        && !options.additional_directories.is_empty()
    {
        opening.insert(
            "additionalDirectories".into(),
            json!(options.additional_directories),
        );
    }
    if let Some(resume) = &options.resume {
        opening.insert("sessionId".into(), Value::String(resume.clone()));
    }

    let open_rx = {
        let mut st = state_rc.borrow_mut();
        let crate::Driver::Acp(drv) = &mut st.driver else {
            return Err("session ended".into());
        };
        if drv.phase == AcpPhase::Ended || drv.stdin_closed {
            return Err(format!("{binary} ended"));
        }
        if is_load {
            drv.replaying_load = true;
        }
        drv.rpc_call(method, Value::Object(opening))
    };
    let open_res = open_rx.await;
    // Defensive clear on exit/error paths (the normal happy path clears `replaying_load`
    // synchronously inside `transport::handle_acp_line` when `load_call_id` returns).
    if is_load {
        let mut st = state_rc.borrow_mut();
        if let crate::Driver::Acp(drv) = &mut st.driver {
            drv.replaying_load = false;
            drv.load_call_id = None;
        }
    }
    let reply = open_res.map_err(|_| format!("{binary} ended"))?;
    if let Some(err) = reply.get("error") {
        let fallback = if options.resume.is_some() {
            format!("{binary} refused to resume the session")
        } else {
            format!("{binary} refused to open the session")
        };
        let msg = err
            .get("message")
            .and_then(Value::as_str)
            .map(str::to_string)
            .unwrap_or(fallback);
        return Err(msg);
    }

    let open_result = reply.get("result").unwrap_or(&Value::Null);
    let sid = options
        .resume
        .clone()
        .or_else(|| {
            open_result
                .get("sessionId")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
        })
        .ok_or_else(|| format!("{binary} opened a session without a sessionId"))?;

    let extract = spec.hooks.extract_menus.unwrap_or(default_extract_menus);
    let mut init_menus = extract(init_result, open_result);
    init_menus.account.authenticated_email = email;
    filter_withheld_commands(&mut init_menus.commands, spec.withheld_commands);
    let already_on_model = options.resume.is_none()
        && options
            .model
            .as_deref()
            .map(str::trim)
            .filter(|m| !m.is_empty())
            .is_some_and(|m| {
                spec.capabilities.launches_with_model && open_result_has_model(open_result, m)
            });
    let opened_on = open_result_model(open_result);

    {
        let mut st = state_rc.borrow_mut();
        let HostState { link, driver, .. } = &mut *st;
        if let crate::Driver::Acp(drv) = driver {
            drv.config_state.update_from_opening(open_result);
            drv.session_id = Some(sid.clone());
            drv.forward_value(link, reply);
        }
    }

    if let Some(model) = &options.model {
        if !already_on_model {
            apply_model(state_rc, spec, &sid, model).await?;
        }
    }
    // An account that offers some of the agent's models alone (an OpenCode subscription's) starts, when the person
    // chose none, on the first of them the session offers, and its menu holds those and the one it is on. Where its
    // service lists the models it serves, it starts on one of those, the first the session offers.
    if !options.model_providers.is_empty() {
        let offered = |model: &str| {
            model.split_once('/').is_some_and(|(provider, _)| {
                options
                    .model_providers
                    .iter()
                    .any(|offered| offered == provider)
            })
        };
        let served = |model: &str| {
            options.served_models.is_empty()
                || options.served_models.iter().any(|served| served == model)
        };
        let mut current = options.model.clone().or(opened_on);
        if options.model.is_none()
            && !current
                .as_deref()
                .is_some_and(|model| offered(model) && served(model))
        {
            let menu: Vec<&str> = init_menus
                .models
                .iter()
                .filter_map(|model| model["value"].as_str())
                .collect();
            let first = options
                .served_models
                .iter()
                .map(String::as_str)
                .find(|model| offered(model) && menu.contains(model))
                .or_else(|| menu.iter().copied().find(|model| offered(model)))
                .map(str::to_owned);
            if let Some(first) = first {
                apply_model(state_rc, spec, &sid, &first).await?;
                current = Some(first);
            }
        }
        init_menus.models.retain(|model| {
            model["value"]
                .as_str()
                .is_some_and(|model| offered(model) || current.as_deref() == Some(model))
        });
    }
    if let Some(effort) = &options.effort {
        apply_effort(state_rc, spec, &sid, effort).await?;
    }
    if let Some(mode) = options.permission_mode.as_deref().or(spec.start_mode) {
        apply_mode(state_rc, spec, &sid, mode).await?;
        // The opening reply forwarded above names the mode the agent opened in; the daemon is told the one it is in now,
        // as the agent's own `current_mode_update` would tell it.
        let mut st = state_rc.borrow_mut();
        let HostState { link, driver, .. } = &mut *st;
        if let crate::Driver::Acp(drv) = driver {
            drv.forward_value(
                link,
                json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid,
                    "update": {"sessionUpdate": "current_mode_update", "currentModeId": mode}}}),
            );
        }
    }

    Ok(init_menus)
}

/// Bounded paginated `session/list` lookup used before reopening a session on providers whose
/// `session/load`/`session/resume` relocates the session into the caller's `cwd`.
async fn lookup_listed_session_folder(
    state_rc: &Rc<RefCell<HostState>>,
    binary: &str,
    session_id: &str,
) -> Result<Option<String>, String> {
    use protocol::acp::common::{SESSION_LIST_NEXT_PAGE_KEY, SESSION_LIST_PAGE_KEY};
    const MAX_LIST_PAGES: usize = 64;
    let mut page_token: Option<String> = None;
    let mut seen_tokens = std::collections::HashSet::new();
    for _ in 0..MAX_LIST_PAGES {
        let params = match &page_token {
            Some(tok) => json!({ SESSION_LIST_PAGE_KEY: tok }),
            None => json!({}),
        };
        let list_rx = {
            let mut st = state_rc.borrow_mut();
            let crate::Driver::Acp(drv) = &mut st.driver else {
                return Err("session ended".into());
            };
            if drv.phase == AcpPhase::Ended || drv.stdin_closed {
                return Err(format!("{binary} ended"));
            }
            drv.rpc_call("session/list", params)
        };
        let reply = list_rx.await.map_err(|_| format!("{binary} ended"))?;
        if let Some(err) = reply.get("error") {
            let msg = err
                .get("message")
                .and_then(Value::as_str)
                .map(str::to_string)
                .unwrap_or_else(|| format!("{binary} refused session/list"));
            return Err(msg);
        }
        let result = reply.get("result").unwrap_or(&Value::Null);
        if let Some(sessions) = result.get("sessions").and_then(Value::as_array) {
            for entry in sessions {
                if entry.get("sessionId").and_then(Value::as_str) == Some(session_id) {
                    if let Some(cwd) = entry
                        .get("cwd")
                        .and_then(Value::as_str)
                        .filter(|s| !s.is_empty())
                    {
                        return Ok(Some(cwd.to_string()));
                    }
                }
            }
        }
        let next = result
            .get(SESSION_LIST_NEXT_PAGE_KEY)
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        match next {
            Some(tok) if seen_tokens.insert(tok.clone()) => page_token = Some(tok),
            _ => return Ok(None),
        }
    }
    Ok(None)
}
