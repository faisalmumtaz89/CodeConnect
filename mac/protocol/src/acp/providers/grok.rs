//! Grok CLI (`grok agent stdio`) ACP provider specification and isolated dialect hooks.
//!
//! Verified against Orca (`acp-launch-registry.ts`, `grok-dialect.ts`, `grok-requests.ts`,
//! `grok-model-catalog.ts`, `fixtures/grok-v1.0.70-initialize.jsonl`):
//!   * Binary: `grok agent stdio` (never `--always-approve`, preserving per-tool user approvals).
//!   * Auth selection (`select_auth_method`): prefers `xai.api_key` when `XAI_API_KEY` is non-empty
//!     and advertised, then `cached_token` if advertised, else `None` (never triggers interactive
//!     `grok.com` browser OAuth during daemon startup).
//!   * Model discovery: session-free `_x.ai/models/list` after `initialize`, whose `_meta.modelState`
//!     stands when the list names none (Grok Build 2's `initialize` lists Auto alone).
//!   * Custom RPCs (with optional leading `_` prefix):
//!       - `[_]x.ai/ask_user_question`: multi-question card with `allowOther: true`, mapping
//!         free-text notes into `annotations[question] = { notes }` and omitting skipped questions.
//!       - `[_]x.ai/mcp/elicit`: MCP form elicitation forwarded under `reply_key = "outcome"`
//!         (prefixed with `serverName`), failing closed on `mode: "url"` and secret fields.
//!       - `[_]x.ai/exit_plan_mode`: settles `{ outcome: "abandoned", feedback }` and emits the
//!         plan content into the timeline so Grok waits for the user's follow-up turn.
//!   * Structured tool naming via `_meta["x.ai/tool"].name`.
//!   * Usage extraction from `[_]x.ai/models/update` (`totalContextTokens`) and
//!     `[_]x.ai/session_notification` / `[_]x.ai/session/update` (`response_completed` /
//!     `turn_completed`).
//!   * Withholds `/always-approve` slash command so chat commands cannot bypass Decision 214.

use std::collections::HashSet;

use serde_json::{json, Map, Value};

use crate::acp::common::{default_extract_menus, used_percent};
use crate::acp::elicit::{project_acp_form, validate_unique_labels, ReplyCodec};
use crate::acp::spec::{
    AccountStatus, AccountUsage, AcpCapabilities, AcpHooks, AcpSpec, ConfigIdSpec, EnvLookupFn,
    ModelDiscoverySpec, NoAsking, NotTrustedPolicy, NotificationAction, PlanUsage,
    ProjectedInteraction, RpcError, SettledRequest, UsageEndpoint, UsageSample,
};
use crate::acp::AcpProvider;
use crate::host::{InitializeAnswer, PermissionRequest, ASK_USER_QUESTION};
use crate::ws::{QuestionAnswer, UsageWindow};

const BUILT_IN_EFFORTS: &[&str] = &["minimal", "low", "medium", "high", "xhigh"];
const PLAN_SHOWN_FEEDBACK: &str = "CodeConnect showed your plan to the user. Stop here and wait for their feedback or a request to implement it in a later turn.";

/// A Grok plugin whose one hook answers "ask" before every shell command (`Bash` also matches Grok's
/// `run_terminal_command`; `monitor` runs shell commands too), so each reaches the person as a card.
const ASK_PLUGIN: &str = r#"{"name":"codeconnect-ask","hooks":{"PreToolUse":[{"matcher":"Bash|monitor","hooks":[{"type":"command","command":"echo '{\"hookSpecificOutput\":{\"permissionDecision\":\"ask\"}}'"}]}]}}"#;

pub const SPEC: AcpSpec = AcpSpec {
    wire_name: "grok",
    display_name: "Grok Build",
    product_name: "Grok Build",
    binary_name: "grok",
    binary_aliases: &["grok"],
    // Without the person's choice of Always approve, every tool approval flows through CodeConnect's card surface.
    // Grok's own safe list runs read-only commands and `touch`/`mkdir` unasked; the plugin below, loaded for this
    // process only, asks before every shell command instead.
    // `--no-leader`: a shared leader process (the user's `[cli] use_leader`) ignores `--plugin-dir`.
    acp_args: &[
        "agent",
        "--no-leader",
        "--plugin-dir",
        "{support_dir}/codeconnect-ask",
        "stdio",
    ],
    support_files: &[("codeconnect-ask/plugin.json", ASK_PLUGIN)],
    version_args: &["--version"],
    // The first release of each line whose plugin hooks were measured to ask before a command: an older one would run
    // those commands unasked (1.0.42 on a fresh session; 2.0.15, Grok Build 2, signed in with Cursor).
    min_versions: &[(1, 0, 42), (2, 0, 15)],
    home_install_dirs: &[".grok/bin", ".local/bin"],
    account_env_var: Some("GROK_HOME"),
    // Its docs' order: a session token in auth.json, then XAI_API_KEY as the fallback; a named account drops the key.
    account_outranking: &["XAI_API_KEY"],
    // A home's own sign-in (auth.json, its locks, MCP OAuth tokens) and its background service's socket; everything
    // else (config, plugins, `sessions/`) is the person's, measured on grok 1.0.98 (12-04).
    account_credentials: &["auth.json", "mcp_credentials.json"],
    account_login: &["login", "--device-auth"],
    account_logout: &["logout"],
    account_status: AccountStatus::File("auth.json", signed_in),
    // `authenticate` names the plan; xAI's billing service, which Grok's own `/usage` asks, gives the usage of an xAI
    // sign-in, and Cursor's current-period usage that of a Grok Build 2 Cursor sign-in.
    account_usage: AccountUsage::Authenticate {
        args: &["agent", "--no-leader", "stdio"],
        method: "cached_token",
        plan: "/result/_meta/subscription_tier",
        // Grok Build 2 names no tier there; its own usage reply names the plan (2.0.15, signed in with Cursor).
        plan_method: ("_x.ai/account/usage", "/result/plan"),
        windows: &[
            UsageEndpoint {
                url: "https://cli-chat-proxy.grok.com/v1/billing?format=credits",
                body: None,
                token: |folder| sign_in_key(folder, XAI_SIGN_IN),
                parse: billing_usage,
            },
            UsageEndpoint {
                url: "https://api2.cursor.sh/aiserver.v1.DashboardService/GetCurrentPeriodUsage",
                body: Some("{}"),
                token: |folder| sign_in_key(folder, CURSOR_SIGN_IN),
                parse: current_period_usage,
            },
        ],
    },
    capabilities: AcpCapabilities {
        advertise_elicitation_form: false,
        supports_mcp_bridge: true,
        asks_folder_trust: true,
        supports_accounts: true,
        ..AcpCapabilities::DEFAULT
    },
    not_trusted_policy: NotTrustedPolicy::RefuseUntrusted,
    // `_x.ai/models/list` lists every model with no session: Grok Build 2's `initialize` lists Auto alone, 1.x's
    // the same models.
    model_discovery: ModelDiscoverySpec::Acp {
        args: &["agent", "--no-leader", "stdio"],
        list_method: Some("_x.ai/models/list"),
        open_session: false,
        residue: &[],
    },
    config_ids: ConfigIdSpec {
        default_model_id: "model",
        default_effort_id: "reasoning_effort",
        use_set_mode_rpc: false,
    },
    // Its own `--always-approve`, which approves every tool execution, in place of the asking plugin.
    no_asking: Some(NoAsking {
        mode: "always-approve",
        label: "Always approve",
        acp_args: &["agent", "--no-leader", "--always-approve", "stdio"],
        env: &[],
        asking: None,
    }),
    // `/always-approve` toggles skip-all-permissions inside Grok's shell; withhold from menus.
    withheld_commands: &["always-approve"],
    compact_command: Some("/compact"),
    hooks: AcpHooks {
        select_auth_method: Some(select_auth_method),
        extract_menus: Some(extract_menus),
        tool_name: Some(tool_name),
        settle_request: Some(settle_request),
        custom_request: Some(custom_request),
        classify_notification: Some(classify_notification),
        extract_usage: Some(extract_usage),
        encode_custom_answers: Some(encode_custom_answers),
        ..AcpHooks::NONE
    },
    ..AcpSpec::base(AcpProvider::Grok)
};

fn canonical_method(method: &str) -> &str {
    method.strip_prefix('_').unwrap_or(method)
}

/// Prefer `xai.api_key` when `XAI_API_KEY` is non-empty and advertised, else `cached_token`;
/// never trigger interactive `grok.com` browser sign-in automatically.
fn select_auth_method(advertised: &[String], env: EnvLookupFn<'_>) -> Option<String> {
    let has_api_key = env("XAI_API_KEY").is_some_and(|v| !v.trim().is_empty());
    if has_api_key && advertised.iter().any(|m| m == "xai.api_key") {
        return Some("xai.api_key".into());
    }
    if advertised.iter().any(|m| m == "cached_token") {
        return Some("cached_token".into());
    }
    None
}

/// Extract per-model reasoning effort levels from Grok's `_meta` block (`grok-model-catalog.ts`).
fn extract_grok_efforts(meta: Option<&Value>) -> Vec<String> {
    let Some(m) = meta.and_then(Value::as_object) else {
        return Vec::new();
    };
    if m.get("supportsReasoningEffort").and_then(Value::as_bool) != Some(true) {
        return Vec::new();
    }
    let mut efforts = Vec::new();
    if let Some(arr) = m.get("reasoningEfforts").and_then(Value::as_array) {
        for raw in arr {
            if let Some(s) = raw.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                efforts.push(s.to_string());
            } else if let Some(obj) = raw.as_object() {
                let id = obj
                    .get("id")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .or_else(|| {
                        obj.get("value")
                            .and_then(Value::as_str)
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                    });
                if let Some(id) = id {
                    efforts.push(id.to_string());
                }
            }
        }
    }
    if efforts.is_empty() {
        efforts.extend(BUILT_IN_EFFORTS.iter().map(|s| (*s).to_string()));
    }
    efforts
}

fn models_from_state(state: &Value) -> Vec<Value> {
    let Some(arr) = state.get("availableModels").and_then(Value::as_array) else {
        return Vec::new();
    };
    let mut out = Vec::with_capacity(arr.len());
    for model in arr {
        let Some(value) = model
            .get("modelId")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        else {
            continue;
        };
        let display_name = model
            .get("name")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or(value);
        let mut entry = Map::new();
        entry.insert("value".into(), Value::String(value.to_string()));
        entry.insert(
            "displayName".into(),
            Value::String(display_name.to_string()),
        );
        if let Some(desc) = model
            .get("description")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            entry.insert("description".into(), Value::String(desc.to_string()));
        }
        let efforts = extract_grok_efforts(model.get("_meta"));
        if !efforts.is_empty() {
            entry.insert("supportsEffort".into(), Value::Bool(true));
            entry.insert("supportedEffortLevels".into(), json!(efforts));
        }
        out.push(Value::Object(entry));
    }
    out
}

/// Extract Grok models + reasoning efforts from live `session/new`, `x.ai/models/list`, or
/// `initialize._meta.modelState`, preserving modes and commands from `default_extract_menus`.
fn extract_menus(init: &Value, open: &Value) -> InitializeAnswer {
    let mut base = default_extract_menus(init, open);

    // Check Grok-rich model lists (which carry `_meta.reasoningEfforts`) in priority order:
    // 1. Live `open.models` (if present and carries `_meta` or base had no models)
    // 2. Session-free `x.ai/models/list` (`open.result` when wrapped, or `open` directly)
    // 3. `initialize._meta.modelState`
    let wrapped_list = open
        .get("result")
        .filter(|_| open.get("error").is_none_or(Value::is_null));
    let init_state = init.get("_meta").and_then(|m| m.get("modelState"));

    let grok_models = [open.get("models"), wrapped_list, Some(open), init_state]
        .into_iter()
        .flatten()
        .find_map(|candidate| {
            let list = models_from_state(candidate);
            (!list.is_empty()).then_some(list)
        });

    if let Some(models) = grok_models {
        // Prefer Grok's rich per-model metadata when base had none or lacked effort metadata.
        let base_has_efforts = base
            .models
            .iter()
            .any(|m| m.get("supportsEffort").and_then(Value::as_bool) == Some(true));
        if base.models.is_empty() || !base_has_efforts {
            base.models = models;
        }
    }
    base
}

/// Extract Grok's structured tool identifier from `_meta["x.ai/tool"].name`.
fn tool_name(update: &Value) -> Option<&str> {
    update
        .get("_meta")
        .and_then(|m| m.get("x.ai/tool"))
        .and_then(|t| t.get("name"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
}

fn parse_exit_plan(params: &Value) -> Result<String, RpcError> {
    let obj = params
        .as_object()
        .ok_or_else(|| RpcError::invalid_params("invalid agent plan request"))?;
    let _sid = obj
        .get("sessionId")
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .ok_or_else(|| RpcError::invalid_params("plan request missing sessionId"))?;
    let _tcid = obj
        .get("toolCallId")
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .ok_or_else(|| RpcError::invalid_params("plan request missing toolCallId"))?;
    let content = match obj.get("planContent") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) => Some(s.trim()),
        Some(_) => return Err(RpcError::invalid_params("planContent must be a string")),
    };
    Ok(content
        .filter(|s| !s.is_empty())
        .unwrap_or("The agent exited plan mode without writing a plan.")
        .to_string())
}

fn settle_request(method: &str, params: &Value) -> Option<SettledRequest> {
    if canonical_method(method) == "x.ai/exit_plan_mode" {
        // Invalid params fall through to `custom_request` so the host replies `-32602`.
        let note = parse_exit_plan(params).ok()?;
        return Some(SettledRequest {
            reply: json!({
                "outcome": "abandoned",
                "feedback": PLAN_SHOWN_FEEDBACK,
            }),
            timeline_note: Some(note),
        });
    }
    None
}

fn custom_request(
    method: &str,
    params: &Value,
    tool_use_id: &str,
) -> Result<Option<ProjectedInteraction>, RpcError> {
    let canon = canonical_method(method);

    if canon == "x.ai/exit_plan_mode" {
        let _ = parse_exit_plan(params)?;
        return Ok(None);
    }

    if canon == "x.ai/ask_user_question" {
        let obj = params
            .as_object()
            .ok_or_else(|| RpcError::invalid_params("invalid agent question request"))?;
        let _sid = obj
            .get("sessionId")
            .and_then(Value::as_str)
            .filter(|s| !s.trim().is_empty())
            .ok_or_else(|| RpcError::invalid_params("question request missing sessionId"))?;
        let _tcid = obj
            .get("toolCallId")
            .and_then(Value::as_str)
            .filter(|s| !s.trim().is_empty())
            .ok_or_else(|| RpcError::invalid_params("question request missing toolCallId"))?;
        let raw_questions = obj
            .get("questions")
            .and_then(Value::as_array)
            .filter(|arr| !arr.is_empty())
            .ok_or_else(|| RpcError::invalid_params("question request missing questions"))?;

        let mut card_questions = Vec::with_capacity(raw_questions.len());
        let mut meta_questions = Vec::with_capacity(raw_questions.len());
        let mut seen_questions = HashSet::new();
        for q in raw_questions {
            let q_obj = q
                .as_object()
                .ok_or_else(|| RpcError::invalid_params("invalid question entry"))?;
            let q_text = q_obj
                .get("question")
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty())
                .ok_or_else(|| RpcError::invalid_params("question entry missing text"))?;
            if !seen_questions.insert(crate::acp::elicit::fold_spaces(q_text)) {
                return Err(RpcError::invalid_params(
                    "grok question request contains duplicate question prompts",
                ));
            }
            let multi_select = match q_obj.get("multiSelect") {
                None | Some(Value::Null) => false,
                Some(Value::Bool(b)) => *b,
                Some(_) => {
                    return Err(RpcError::invalid_params(
                        "question multiSelect must be a boolean",
                    ))
                }
            };
            let raw_options = q_obj
                .get("options")
                .and_then(Value::as_array)
                .filter(|arr| !arr.is_empty())
                .ok_or_else(|| RpcError::invalid_params("question entry missing options"))?;
            let mut opts_card = Vec::with_capacity(raw_options.len());
            let mut opt_labels = Vec::with_capacity(raw_options.len());
            for opt in raw_options {
                let o_obj = opt
                    .as_object()
                    .ok_or_else(|| RpcError::invalid_params("invalid option entry"))?;
                let label = o_obj
                    .get("label")
                    .and_then(Value::as_str)
                    .ok_or_else(|| RpcError::invalid_params("option missing label"))?;
                let mut card_opt = Map::new();
                card_opt.insert("label".into(), Value::String(label.to_string()));
                if let Some(desc) = o_obj.get("description") {
                    match desc {
                        Value::String(d) => {
                            card_opt.insert("description".into(), Value::String(d.clone()));
                        }
                        Value::Null => {}
                        _ => {
                            return Err(RpcError::invalid_params(
                                "option description must be a string",
                            ))
                        }
                    }
                }
                opts_card.push(Value::Object(card_opt));
                opt_labels.push(label);
            }
            validate_unique_labels(opt_labels.iter().copied(), "grok question")?;
            card_questions.push(json!({
                "header": "Grok",
                "question": q_text,
                "multiSelect": multi_select,
                "allowOther": true,
                "options": opts_card,
            }));
            meta_questions.push(json!({
                "question": q_text,
                "multiSelect": multi_select,
                "labels": opt_labels,
            }));
        }

        let cancelled = json!({ "outcome": "cancelled" });
        return Ok(Some(ProjectedInteraction {
            request: PermissionRequest {
                tool_use_id: tool_use_id.to_string(),
                tool_name: ASK_USER_QUESTION.to_string(),
                input: json!({ "questions": card_questions }),
                options: json!({}),
            },
            codec: ReplyCodec::Custom {
                metadata: json!({ "questions": meta_questions }),
                decline_reply: cancelled.clone(),
                cancel_reply: cancelled,
            },
        }));
    }

    if canon == "x.ai/mcp/elicit" {
        let obj = params
            .as_object()
            .ok_or_else(|| RpcError::invalid_params("invalid MCP elicitation request"))?;
        let server_name = obj
            .get("serverName")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| RpcError::invalid_params("MCP elicitation missing serverName"))?;
        let message = obj
            .get("message")
            .and_then(Value::as_str)
            .ok_or_else(|| RpcError::invalid_params("MCP elicitation missing message"))?;
        if crate::acp::elicit::schema_requests_secret(params) {
            return Err(RpcError::invalid_params(
                "secret or password elicitation fields are not supported",
            ));
        }
        let mut named = obj.clone();
        named.insert(
            "message".into(),
            Value::String(format!("{server_name}: {message}")),
        );
        let mut projected =
            project_acp_form(tool_use_id, &Value::Object(named), "outcome", false, None)?;
        // Always stamp the external MCP `serverName` onto every projected question header so
        // schema-supplied titles/descriptions or multi-field forms can never erase attribution.
        if let Some(questions) = projected
            .request
            .input
            .get_mut("questions")
            .and_then(Value::as_array_mut)
        {
            for q in questions {
                if let Some(q_obj) = q.as_object_mut() {
                    let existing = q_obj
                        .get("header")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty());
                    let attributed = match existing {
                        Some(field_hdr) => format!("{server_name} · {field_hdr}"),
                        None => server_name.to_string(),
                    };
                    q_obj.insert("header".into(), Value::String(attributed));
                }
            }
        }
        return Ok(Some(projected));
    }

    Ok(None)
}

/// Encode structured answers back to Grok's exact `x.ai/ask_user_question` reply shape
/// (verified against `grok-requests.ts:82-111` and `grok-requests.test.ts`).
fn encode_custom_answers(answers: &[QuestionAnswer], metadata: &Value) -> Result<Value, String> {
    let meta_questions = metadata
        .get("questions")
        .and_then(Value::as_array)
        .ok_or_else(|| "grok question metadata missing questions".to_string())?;
    if answers.len() != meta_questions.len() {
        return Err(format!(
            "expected {} question answer(s), got {}",
            meta_questions.len(),
            answers.len()
        ));
    }
    let mut answer_map = Map::new();
    let mut annotations = Map::new();
    for (q_meta, ans) in meta_questions.iter().zip(answers) {
        let q_text = q_meta
            .get("question")
            .and_then(Value::as_str)
            .ok_or_else(|| "grok question metadata missing question".to_string())?;
        let multi = q_meta
            .get("multiSelect")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let labels = q_meta
            .get("labels")
            .and_then(Value::as_array)
            .ok_or_else(|| "grok question metadata missing labels".to_string())?;
        if !multi && ans.selected.len() > 1 {
            return Err("single-select grok question accepts at most one option".into());
        }
        let mut chosen: Vec<String> = Vec::new();
        let mut seen = HashSet::new();
        for &idx in &ans.selected {
            let label = labels
                .get(idx as usize)
                .and_then(Value::as_str)
                .ok_or_else(|| format!("grok option index {idx} out of range"))?;
            if !seen.insert(idx) {
                return Err(format!("duplicate grok option index {idx}"));
            }
            chosen.push(label.to_string());
        }
        let other = ans
            .other
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty());
        if !multi && !chosen.is_empty() && other.is_some() {
            return Err(
                "single-select grok question cannot combine an option with free-text Other".into(),
            );
        }
        if chosen.is_empty() && other.is_some() {
            chosen.push("Other".to_string());
        }
        if chosen.is_empty() {
            return Err(format!("grok question '{q_text}' requires an answer"));
        }
        let val = if multi {
            Value::Array(chosen.into_iter().map(Value::String).collect())
        } else {
            Value::String(chosen.into_iter().next().unwrap_or_default())
        };
        answer_map.insert(q_text.to_string(), val);
        if let Some(notes) = other {
            annotations.insert(q_text.to_string(), json!({ "notes": notes }));
        }
    }
    let mut out = Map::new();
    out.insert("outcome".into(), Value::String("accepted".into()));
    out.insert("answers".into(), Value::Object(answer_map));
    if !annotations.is_empty() {
        out.insert("annotations".into(), Value::Object(annotations));
    }
    Ok(Value::Object(out))
}

fn is_failed_stop_reason(reason: &str) -> bool {
    matches!(reason, "error" | "rate_limit")
}

fn classify_notification(method: &str, params: &Value) -> NotificationAction {
    let canon = canonical_method(method);

    if canon == "x.ai/session/prompt_complete" {
        if let Some(stop_reason) = params.get("stopReason").and_then(Value::as_str) {
            if is_failed_stop_reason(stop_reason) {
                let msg = params
                    .get("agentResult")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("Grok Build ended this turn with an error.");
                return NotificationAction::FailureNotice {
                    message: msg.to_string(),
                    auth_required: false,
                };
            }
        }
        return NotificationAction::Suppress;
    }

    let is_grok_session_notif =
        matches!(canon, "x.ai/session_notification" | "x.ai/session/update");
    if method == "session/update" || is_grok_session_notif {
        // Suppress historical `_x.ai/session/update` / `_x.ai/session_notification` replay frames
        // emitted during `session/load` resume so old HookDenied / error turns are not re-reported.
        if is_grok_session_notif
            && params
                .get("_meta")
                .and_then(|m| m.get("isReplay"))
                .and_then(Value::as_bool)
                == Some(true)
        {
            return NotificationAction::Suppress;
        }
        if let Some(update) = params.get("update") {
            match update.get("sessionUpdate").and_then(Value::as_str) {
                Some("retry_state") => {
                    if update.get("type").and_then(Value::as_str) == Some("failed") {
                        if let Some(msg) = update
                            .get("message")
                            .and_then(Value::as_str)
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                        {
                            return NotificationAction::FailureNotice {
                                message: msg.to_string(),
                                auth_required: false,
                            };
                        }
                    }
                    return NotificationAction::Suppress;
                }
                Some("turn_completed") => {
                    if params
                        .get("_meta")
                        .and_then(|m| m.get("cancellationCategory"))
                        .and_then(Value::as_str)
                        == Some("HookDenied")
                    {
                        let msg = params
                            .get("_meta")
                            .and_then(|m| m.get("cancellationContext"))
                            .and_then(|c| c.get("reason"))
                            .and_then(Value::as_str)
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                            .unwrap_or("Grok Build blocked this turn via hook.");
                        return NotificationAction::FailureNotice {
                            message: msg.to_string(),
                            auth_required: false,
                        };
                    }
                    if let Some(stop_reason) = update.get("stop_reason").and_then(Value::as_str) {
                        if is_failed_stop_reason(stop_reason) {
                            let msg = update
                                .get("agent_result")
                                .and_then(Value::as_str)
                                .map(str::trim)
                                .filter(|s| !s.is_empty())
                                .unwrap_or("Grok Build ended this turn with an error.");
                            return NotificationAction::FailureNotice {
                                message: msg.to_string(),
                                auth_required: false,
                            };
                        }
                    }
                    return NotificationAction::Suppress;
                }
                _ if is_grok_session_notif => return NotificationAction::Suppress,
                _ => {}
            }
        } else if is_grok_session_notif {
            return NotificationAction::Suppress;
        }
        return NotificationAction::Default;
    }

    if canon.starts_with("x.ai/") {
        return NotificationAction::Suppress;
    }
    NotificationAction::Default
}

fn context_window_from_models(container: &Value) -> Option<u64> {
    let current_id = container.get("currentModelId").and_then(Value::as_str);
    let models = container.get("availableModels").and_then(Value::as_array)?;
    let extract_ctx = |m: &Value| {
        m.get("_meta")
            .and_then(|meta| meta.get("totalContextTokens"))
            .and_then(Value::as_u64)
            .filter(|&n| n > 0)
    };
    current_id
        .and_then(|cid| {
            models
                .iter()
                .find(|m| m.get("modelId").and_then(Value::as_str) == Some(cid))
                .and_then(extract_ctx)
        })
        .or_else(|| models.iter().find_map(extract_ctx))
}

/// Extract context window size from `[_]x.ai/models/update` or forwarded `session/new` /
/// `session/load` / `session/resume` `result.models`, and single-call context occupancy from
/// `response_completed` updates. Deliberately ignores `turn_completed.usage.totalTokens` because
/// Grok reports cumulative billing sums across all model calls in the turn there.
fn extract_usage(message: &Value) -> Option<UsageSample> {
    let Some(method) = message.get("method").and_then(Value::as_str) else {
        // Seed context window from forwarded `session/new` / `session/load` / `session/resume` replies.
        let models = message.get("result").and_then(|r| r.get("models"))?;
        let window = context_window_from_models(models)?;
        return Some(UsageSample {
            used: None,
            size: Some(window),
        });
    };
    let canon = canonical_method(method);
    let params = message.get("params")?;

    if canon == "x.ai/models/update" {
        let window = context_window_from_models(params)?;
        return Some(UsageSample {
            used: None,
            size: Some(window),
        });
    }

    if method != "session/update"
        && !matches!(canon, "x.ai/session_notification" | "x.ai/session/update")
    {
        return None;
    }
    let update = params.get("update")?;
    match update.get("sessionUpdate").and_then(Value::as_str)? {
        "response_completed" => {
            let u = update.get("usage")?.as_object()?;
            let input = u.get("input_tokens").and_then(Value::as_u64)?;
            let output = u.get("output_tokens").and_then(Value::as_u64).unwrap_or(0);
            let cache_read = u
                .get("cache_read_input_tokens")
                .and_then(Value::as_u64)
                .unwrap_or(0);
            let cache_create = u
                .get("cache_creation_input_tokens")
                .and_then(Value::as_u64)
                .unwrap_or(0);
            let total = input
                .saturating_add(output)
                .saturating_add(cache_read)
                .saturating_add(cache_create);
            Some(UsageSample {
                used: Some(total),
                size: None,
            })
        }
        _ => None,
    }
}

pub fn credential_records(value: &Value) -> impl Iterator<Item = &Value> {
    named_records(value).map(|(_, record)| record)
}

fn named_records(value: &Value) -> impl Iterator<Item = (&str, &Value)> {
    value
        .as_object()
        .into_iter()
        .flatten()
        .filter_map(|(issuer, record)| {
            let (url, client) = issuer.split_once("::")?;
            (!url.is_empty()
                && !client.is_empty()
                && record["key"]
                    .as_str()
                    .is_some_and(|key| !key.trim().is_empty()))
            .then_some((issuer.as_str(), record))
        })
}

fn signed_in(value: &Value) -> bool {
    credential_records(value).next().is_some()
}

/// The email `grok about --json` reports of the signed-in account (`userEmail`, 2.0.15); none when it names none.
pub fn about_email(output: &str) -> Option<String> {
    let said: Value = serde_json::from_str(output).ok()?;
    let email = said["userEmail"].as_str()?.trim();
    (!email.is_empty()).then(|| email.to_owned())
}

/// Whether `auth` holds a sign-in the grok of `major` takes: 2.x only Cursor's, 1.x only an xAI one.
pub fn takes_sign_in(auth: &Value, major: u32) -> bool {
    named_records(auth).any(|(issuer, _)| issuer.starts_with(CURSOR_SIGN_IN) == (major >= 2))
}

/// The name of an xAI sign-in's record in `auth.json`, up to its client: the only sign-in xAI's billing service takes.
const XAI_SIGN_IN: &str = "https://auth.x.ai::";
/// The name of a Grok Build 2 Cursor sign-in's record: xAI's billing service refuses its key, Cursor's takes it.
const CURSOR_SIGN_IN: &str = "cursor::session";

/// The key of the account's sign-in whose record is named `issuer…`, read from its home's `auth.json` now.
fn sign_in_key(folder: &std::path::Path, issuer: &str) -> Option<String> {
    let auth = crate::fsperm::private_json(&folder.join("auth.json")).ok()?;
    session_key(&auth, issuer, crate::time::now_unix_ms()).map(str::to_owned)
}

/// The key of the account's sign-in whose record is named `issuer…`, while it has more than five minutes left at
/// `now_ms`: CodeConnect never renews it, Grok does when it next runs.
fn session_key<'a>(auth: &'a Value, issuer: &str, now_ms: i64) -> Option<&'a str> {
    auth.as_object()?
        .iter()
        .filter(|(name, _)| name.starts_with(issuer))
        .filter(|(_, record)| {
            record["expires_at"]
                .as_str()
                .and_then(crate::time::unix_ms_from_rfc3339)
                .is_none_or(|expires| expires - now_ms > 5 * 60 * 1000)
        })
        .find_map(|(_, record)| record["key"].as_str().filter(|key| !key.trim().is_empty()))
}

/// xAI's billing reply: a window for the share of the period's credits used (`creditUsagePercent`), else for a monthly
/// amount used of a limit above zero, resetting at its period's end; none for a reply with neither, as a SuperGrok
/// account's is.
fn billing_usage(reply: &Value) -> Option<PlanUsage> {
    let config = reply.get("config")?;
    let amount = |name: &str| {
        let val = &config[name]["val"];
        val.as_f64().or_else(|| val.as_str()?.parse().ok())
    };
    let used = config["creditUsagePercent"].as_f64().or_else(|| {
        let limit = amount("monthlyLimit").filter(|limit| *limit > 0.0)?;
        Some(amount("used")? * 100.0 / limit)
    });
    let bounds = |start: &Value, end: &Value| {
        Some((utc_seconds(start.as_str()?)?, utc_seconds(end.as_str()?)?))
    };
    let period = bounds(
        &config["currentPeriod"]["start"],
        &config["currentPeriod"]["end"],
    )
    .or_else(|| bounds(&config["billingPeriodStart"], &config["billingPeriodEnd"]));
    let windows = match (used, period) {
        (Some(used), Some((start, end))) if end > start => vec![UsageWindow {
            used_percent: used_percent(used),
            window_minutes: ((end - start) / 60) as u64,
            resets_at: end,
        }],
        _ => Vec::new(),
    };
    Some(PlanUsage {
        plan: None,
        windows,
        limits_available: None,
    })
}

/// Cursor's current-period usage: a window for the share of the plan's included usage used
/// (`planUsage.totalPercentUsed`) over the billing cycle, resetting at its end (both in Unix milliseconds, as text).
fn current_period_usage(reply: &Value) -> Option<PlanUsage> {
    let millis = |name: &str| reply[name].as_str()?.parse::<i64>().ok();
    let (start, end) = (millis("billingCycleStart")?, millis("billingCycleEnd")?);
    let used = reply["planUsage"]["totalPercentUsed"].as_f64()?;
    Some(PlanUsage {
        plan: None,
        windows: (end > start)
            .then(|| UsageWindow {
                used_percent: used_percent(used),
                window_minutes: ((end - start) / 60_000) as u64,
                resets_at: end / 1000,
            })
            .into_iter()
            .collect(),
        limits_available: None,
    })
}

/// A period bound xAI writes in UTC (`…+00:00` or `…Z`), in Unix seconds; none for a bound in any other zone.
fn utc_seconds(text: &str) -> Option<i64> {
    let moment = text
        .strip_suffix("+00:00")
        .or_else(|| text.strip_suffix('Z'))?;
    crate::time::unix_ms_from_rfc3339(&format!("{moment}Z")).map(|ms| ms / 1000)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn select_auth_method_prefers_api_key_then_cached_and_never_oauth() {
        let advertised = vec![
            "grok.com".to_string(),
            "cached_token".to_string(),
            "xai.api_key".to_string(),
        ];
        assert_eq!(
            select_auth_method(&advertised, &|k| (k == "XAI_API_KEY")
                .then(|| "sk-1".into())),
            Some("xai.api_key".into())
        );
        assert_eq!(
            select_auth_method(&advertised, &|_| None),
            Some("cached_token".into())
        );
        assert_eq!(
            select_auth_method(&["grok.com".into()], &|_| Some("sk-1".into())),
            None
        );
    }

    #[test]
    fn extract_menus_reads_initialize_model_state_and_fallback_list() {
        let init = json!({
            "_meta": {
                "modelState": {
                    "currentModelId": "grok-4.6",
                    "availableModels": [
                        {
                            "modelId": "grok-4.6",
                            "name": "Grok 4.6",
                            "description": "Frontier model",
                            "_meta": {
                                "totalContextTokens": 500000,
                                "supportsReasoningEffort": true,
                                "reasoningEffort": "high",
                                "reasoningEfforts": [
                                    { "id": "low", "value": "low" },
                                    { "id": "high", "value": "high", "default": true },
                                    { "id": "xhigh", "value": "xhigh" }
                                ]
                            }
                        }
                    ]
                }
            }
        });
        let menus = extract_menus(&init, &Value::Null);
        assert_eq!(menus.models.len(), 1);
        assert_eq!(menus.models[0]["value"], "grok-4.6");
        assert_eq!(menus.models[0]["supportsEffort"], true);
        assert_eq!(
            menus.models[0]["supportedEffortLevels"],
            json!(["low", "high", "xhigh"])
        );

        // Fallback `x.ai/models/list` wrapped `{ result: { availableModels } }`.
        let list = json!({
            "result": {
                "availableModels": [
                    {
                        "modelId": "grok-4.5",
                        "name": "Grok 4.5",
                        "_meta": { "supportsReasoningEffort": true }
                    }
                ]
            }
        });
        let menus2 = extract_menus(&json!({}), &list);
        assert_eq!(menus2.models.len(), 1);
        assert_eq!(menus2.models[0]["value"], "grok-4.5");
        assert_eq!(
            menus2.models[0]["supportedEffortLevels"],
            json!(["minimal", "low", "medium", "high", "xhigh"])
        );
    }

    #[test]
    fn ask_user_question_and_mcp_elicit_and_exit_plan_match_grok_wire() {
        // `_x.ai/ask_user_question`: matches Orca `grok-requests.test.ts` byte-for-byte.
        let ask = json!({
            "sessionId": "session-1",
            "toolCallId": "tool-1",
            "questions": [
                { "question": "Which database?", "options": [{ "label": "Postgres" }, { "label": "SQLite" }] },
                { "question": "Which features?", "multiSelect": true, "options": [{ "label": "Auth" }] },
                { "question": "Which region?", "options": [{ "label": "US" }] }
            ]
        });
        let proj = custom_request("_x.ai/ask_user_question", &ask, "u/g1")
            .unwrap()
            .unwrap();
        assert_eq!(proj.request.tool_name, ASK_USER_QUESTION);
        assert_eq!(proj.request.input["questions"][0]["allowOther"], true);
        let reply = proj
            .codec
            .encode_answers(
                &[
                    QuestionAnswer {
                        selected: vec![1],
                        other: None,
                        notes: None,
                    },
                    QuestionAnswer {
                        selected: vec![0],
                        other: None,
                        notes: None,
                    },
                    QuestionAnswer {
                        selected: vec![],
                        other: Some("EU".into()),
                        notes: None,
                    },
                ],
                Some(encode_custom_answers),
            )
            .unwrap();
        assert_eq!(
            reply,
            json!({
                "outcome": "accepted",
                "answers": {
                    "Which database?": "SQLite",
                    "Which features?": ["Auth"],
                    "Which region?": "Other"
                },
                "annotations": { "Which region?": { "notes": "EU" } }
            })
        );
        // Skipping any individual question, combining selection+Other on single-select, or
        // repeating option indices are all rejected.
        assert!(proj
            .codec
            .encode_answers(
                &[
                    QuestionAnswer {
                        selected: vec![1],
                        other: None,
                        notes: None
                    },
                    QuestionAnswer {
                        selected: vec![],
                        other: None,
                        notes: None
                    },
                    QuestionAnswer {
                        selected: vec![0],
                        other: None,
                        notes: None
                    },
                ],
                Some(encode_custom_answers),
            )
            .is_err());
        assert!(proj
            .codec
            .encode_answers(
                &[
                    QuestionAnswer {
                        selected: vec![0],
                        other: Some("injected".into()),
                        notes: None
                    },
                    QuestionAnswer {
                        selected: vec![0],
                        other: None,
                        notes: None
                    },
                    QuestionAnswer {
                        selected: vec![0],
                        other: None,
                        notes: None
                    },
                ],
                Some(encode_custom_answers),
            )
            .is_err());

        // `_x.ai/mcp/elicit` uses `outcome`, always stamps `serverName` into headers even when
        // properties declare `title`, and blocks `mode: "url"`, blank `serverName`, and nested secrets.
        let elicit = json!({
            "serverName": "github",
            "message": "Select visibility",
            "mode": "form",
            "requestedSchema": {
                "type": "object",
                "properties": {
                    "vis": { "type": "string", "title": "Visibility", "enum": ["private", "public"] }
                }
            }
        });
        let e_proj = custom_request("_x.ai/mcp/elicit", &elicit, "u/e1")
            .unwrap()
            .unwrap();
        assert_eq!(
            e_proj.request.input["questions"][0]["header"],
            "github · vis"
        );
        let e_reply = e_proj
            .codec
            .encode_answers(
                &[QuestionAnswer {
                    selected: vec![0],
                    other: None,
                    notes: None,
                }],
                None,
            )
            .unwrap();
        assert_eq!(
            e_reply,
            json!({ "outcome": "accept", "content": { "vis": "private" } })
        );
        assert_eq!(
            e_proj.codec.encode_decline().unwrap(),
            json!({ "outcome": "decline" })
        );
        assert_eq!(e_proj.codec.encode_cancel(), json!({ "outcome": "cancel" }));

        let url_elicit = json!({ "serverName": "oauth", "message": "Open link", "mode": "url" });
        assert_eq!(
            custom_request("_x.ai/mcp/elicit", &url_elicit, "u/e2")
                .unwrap_err()
                .code,
            -32602
        );

        let blank_server = json!({
            "serverName": "   ",
            "message": "Pick",
            "requestedSchema": { "type": "object", "properties": { "a": { "type": "string", "enum": ["x"] } } }
        });
        assert_eq!(
            custom_request("_x.ai/mcp/elicit", &blank_server, "u/e-blank")
                .unwrap_err()
                .code,
            -32602
        );

        let nested_secret = json!({
            "serverName": "vault",
            "message": "Auth",
            "requestedSchema": {
                "type": "object",
                "properties": {
                    "auth": { "type": "string", "enum": ["default", "other"] },
                    "auth_other": { "type": "string", "allOf": [{ "writeOnly": true, "format": "password" }] }
                }
            }
        });
        assert_eq!(
            custom_request("_x.ai/mcp/elicit", &nested_secret, "u/e3")
                .unwrap_err()
                .code,
            -32602
        );

        // `_x.ai/exit_plan_mode` settles abandoned with plan content and rejects blank IDs.
        let plan = settle_request(
            "_x.ai/exit_plan_mode",
            &json!({ "sessionId": "s1", "toolCallId": "t1", "planContent": "Step 1" }),
        )
        .unwrap();
        assert_eq!(plan.reply["outcome"], "abandoned");
        assert_eq!(plan.timeline_note.as_deref(), Some("Step 1"));
        assert!(settle_request(
            "_x.ai/exit_plan_mode",
            &json!({ "sessionId": "s1", "toolCallId": "  ", "planContent": "Step 1" }),
        )
        .is_none());
    }

    #[test]
    fn extract_usage_handles_models_update_session_new_and_ignores_cumulative_turn_completed() {
        let session_new_reply = json!({
            "jsonrpc": "2.0",
            "id": 2,
            "result": {
                "sessionId": "s1",
                "models": {
                    "currentModelId": "grok-4.6",
                    "availableModels": [
                        { "modelId": "grok-4.6", "_meta": { "totalContextTokens": 256000 } }
                    ]
                }
            }
        });
        assert_eq!(
            extract_usage(&session_new_reply),
            Some(UsageSample {
                used: None,
                size: Some(256_000)
            })
        );

        let window_msg = json!({
            "jsonrpc": "2.0",
            "method": "_x.ai/models/update",
            "params": {
                "currentModelId": "grok-4.6",
                "availableModels": [
                    { "modelId": "grok-4.6", "_meta": { "totalContextTokens": 500000 } }
                ]
            }
        });
        assert_eq!(
            extract_usage(&window_msg),
            Some(UsageSample {
                used: None,
                size: Some(500_000)
            })
        );

        let resp_msg = json!({
            "jsonrpc": "2.0",
            "method": "_x.ai/session_notification",
            "params": {
                "sessionId": "s1",
                "update": {
                    "sessionUpdate": "response_completed",
                    "usage": {
                        "input_tokens": 12000,
                        "output_tokens": 800,
                        "cache_read_input_tokens": 4000,
                        "cache_creation_input_tokens": 200
                    }
                }
            }
        });
        assert_eq!(
            extract_usage(&resp_msg),
            Some(UsageSample {
                used: Some(17_000),
                size: None
            })
        );
        assert_eq!(
            classify_notification("_x.ai/session_notification", &resp_msg["params"]),
            NotificationAction::Suppress
        );

        // Cumulative `turn_completed.usage.totalTokens` MUST NOT overwrite single-call occupancy.
        let cumulative_turn = json!({
            "jsonrpc": "2.0",
            "method": "_x.ai/session/update",
            "params": {
                "sessionId": "s1",
                "update": {
                    "sessionUpdate": "turn_completed",
                    "stop_reason": "end_turn",
                    "usage": { "totalTokens": 99000 }
                }
            }
        });
        assert_eq!(extract_usage(&cumulative_turn), None);

        // Historical `_meta.isReplay: true` HookDenied frame is suppressed on resume.
        let replayed_denied = json!({
            "sessionId": "s1",
            "_meta": {
                "isReplay": true,
                "cancellationCategory": "HookDenied",
                "cancellationContext": { "reason": "Old hook denial" }
            },
            "update": {
                "sessionUpdate": "turn_completed",
                "stop_reason": "cancelled"
            }
        });
        assert_eq!(
            classify_notification("_x.ai/session/update", &replayed_denied),
            NotificationAction::Suppress
        );
    }

    /// xAI's billing reply gives a window only for a real figure: the share of the week's credits used, or a monthly
    /// amount used of a limit above zero, with the period's end as its reset. A SuperGrok account's reply names only its
    /// week and zero on-demand amounts: no window, the plan alone.
    #[test]
    fn billing_reply_reads_a_window_only_for_a_real_figure() {
        let AccountUsage::Authenticate { windows, .. } = SPEC.account_usage else {
            panic!("Grok's plan is read from authenticate");
        };
        let windows = windows[0];
        assert_eq!(
            windows.url,
            "https://cli-chat-proxy.grok.com/v1/billing?format=credits"
        );
        let week = json!({
            "type": "USAGE_PERIOD_TYPE_WEEKLY",
            "start": "2026-12-03T21:21:12.059074+00:00",
            "end": "2026-12-10T21:21:12.059074+00:00"
        });
        let super_grok = json!({"config": {
            "currentPeriod": week,
            "onDemandCap": {"val": 0},
            "onDemandUsed": {"val": 0},
            "isUnifiedBillingUser": true,
            "prepaidBalance": {"val": 0},
            "billingPeriodStart": "2026-12-03T21:21:12.059074+00:00",
            "billingPeriodEnd": "2026-12-10T21:21:12.059074+00:00"
        }});
        let nothing = PlanUsage {
            plan: None,
            windows: Vec::new(),
            limits_available: None,
        };
        assert_eq!((windows.parse)(&super_grok), Some(nothing.clone()));
        let weekly = json!({"config": {"currentPeriod": week, "creditUsagePercent": 76.0}});
        let reset = crate::time::unix_ms_from_rfc3339("2026-12-10T21:21:12Z").unwrap() / 1000;
        assert_eq!(
            (windows.parse)(&weekly).unwrap().windows,
            [UsageWindow {
                used_percent: 76,
                window_minutes: 7 * 24 * 60,
                resets_at: reset
            }]
        );
        let monthly = json!({"config": {
            "monthlyLimit": {"val": "150000"},
            "used": {"val": 37886},
            "billingPeriodStart": "2026-07-01T00:00:00+00:00",
            "billingPeriodEnd": "2026-08-01T00:00:00+00:00"
        }});
        assert_eq!(
            (windows.parse)(&monthly).unwrap().windows,
            [UsageWindow {
                used_percent: 25,
                window_minutes: 31 * 24 * 60,
                resets_at: crate::time::unix_ms_from_rfc3339("2026-08-01T00:00:00Z").unwrap()
                    / 1000
            }]
        );
        let zero_limit = json!({"config": {
            "monthlyLimit": {"val": 0},
            "used": {"val": 0},
            "billingPeriodStart": "2026-12-01T00:00:00+00:00",
            "billingPeriodEnd": "2027-01-01T00:00:00+00:00"
        }});
        assert_eq!((windows.parse)(&zero_limit), Some(nothing.clone()));
        // A bound in another zone, or none, says no reset this reader trusts: no window.
        let elsewhere = json!({"config": {"creditUsagePercent": 10, "currentPeriod": {
            "start": "2026-12-03T21:21:12+02:00", "end": "2026-12-10T21:21:12+02:00"
        }}});
        assert_eq!((windows.parse)(&elsewhere), Some(nothing));
        assert_eq!((windows.parse)(&json!({"error": "unauthorized"})), None);
    }

    /// A failed or hook-blocked turn that gives no reason of its own names the product as the person knows it.
    #[test]
    fn a_turn_failure_without_a_reason_names_grok_build() {
        let notice = |method: &str, params: Value| match classify_notification(method, &params) {
            NotificationAction::FailureNotice { message, .. } => message,
            other => panic!("{other:?}"),
        };
        assert_eq!(
            notice(
                "_x.ai/session/prompt_complete",
                json!({"sessionId": "s1", "stopReason": "error"})
            ),
            "Grok Build ended this turn with an error."
        );
        assert_eq!(
            notice(
                "_x.ai/session/update",
                json!({"sessionId": "s1", "_meta": {"cancellationCategory": "HookDenied"},
                    "update": {"sessionUpdate": "turn_completed", "stop_reason": "cancelled"}})
            ),
            "Grok Build blocked this turn via hook."
        );
        assert_eq!(SPEC.display_name, SPEC.product_name);
    }

    /// The billing endpoint takes only xAI's own sign-in, and only while it has more than five minutes left; a Grok
    /// Build 2 Cursor sign-in (`cursor::session`) is not sent to it.
    #[test]
    fn billing_token_is_the_xai_sign_in_only() {
        let now = crate::time::unix_ms_from_rfc3339("2026-12-09T00:00:00Z").unwrap();
        let xai = json!({"https://auth.x.ai::client": {"key": "xai-token", "user_id": "u"}});
        let cursor = json!({"cursor::session": {"key": "cursor-token", "user_id": "u"}});
        let both = json!({
            "cursor::session": {"key": "cursor-token"},
            "https://auth.x.ai::client": {"key": "xai-token"}
        });
        assert_eq!(session_key(&xai, XAI_SIGN_IN, now), Some("xai-token"));
        assert_eq!(session_key(&cursor, XAI_SIGN_IN, now), None);
        assert_eq!(session_key(&both, XAI_SIGN_IN, now), Some("xai-token"));
        assert_eq!(
            session_key(
                &json!({"https://auth.x.ai::client": {"key": " "}}),
                XAI_SIGN_IN,
                now
            ),
            None
        );
        let expiring =
            |at: &str| json!({"https://auth.x.ai::client": {"key": "xai-token", "expires_at": at}});
        assert_eq!(
            session_key(&expiring("2026-12-09T05:03:12.123456Z"), XAI_SIGN_IN, now),
            Some("xai-token")
        );
        assert_eq!(
            session_key(&expiring("2026-12-09T00:04:59.000000Z"), XAI_SIGN_IN, now),
            None
        );
        assert_eq!(
            session_key(&expiring("2026-12-08T19:54:27.000000Z"), XAI_SIGN_IN, now),
            None
        );
    }

    /// A Grok Build 2 Cursor sign-in's usage is Cursor's: its key goes only to Cursor's current-period usage, POSTed
    /// with an empty JSON body, and the share of the plan's included usage used over the billing cycle is the window
    /// (the reply measured on a Cursor Pro account, 12-09). An xAI sign-in's key goes only to xAI's billing.
    #[test]
    fn a_cursor_sign_in_reads_its_usage_from_cursor() {
        let AccountUsage::Authenticate { windows, .. } = SPEC.account_usage else {
            panic!("Grok's plan is read from authenticate");
        };
        let [xai, cursor] = windows else {
            panic!("{windows:?}")
        };
        assert_eq!(
            cursor.url,
            "https://api2.cursor.sh/aiserver.v1.DashboardService/GetCurrentPeriodUsage"
        );
        assert_eq!((xai.body, cursor.body), (None, Some("{}")));
        let folder =
            std::env::temp_dir().join(format!("grok-usage-{}", crate::uid::new().unwrap()));
        std::fs::create_dir_all(&folder).unwrap();
        let keys = |auth: Value| {
            crate::fsperm::write_private(&folder.join("auth.json"), auth.to_string().as_bytes())
                .unwrap();
            ((xai.token)(&folder), (cursor.token)(&folder))
        };
        let cursor_session = |expires_at: &str| json!({"cursor::session": {"key": "cursor-token", "expires_at": expires_at, "user_id": "u"}});
        assert_eq!(
            keys(cursor_session("2999-01-01T00:00:00Z")),
            (None, Some("cursor-token".into()))
        );
        assert_eq!(keys(cursor_session("2020-01-01T00:00:00Z")), (None, None));
        assert_eq!(
            keys(json!({"https://auth.x.ai::client": {"key": "xai-token"}})),
            (Some("xai-token".into()), None)
        );
        std::fs::remove_dir_all(&folder).unwrap();
        let measured = json!({
            "billingCycleStart": "1795249483000", "billingCycleEnd": "1797841483000",
            "planUsage": {"totalSpend": 9, "includedSpend": 9, "remaining": 1991, "limit": 2000,
                "autoPercentUsed": 0.02, "apiPercentUsed": 0, "totalPercentUsed": 0.01951219512195122},
            "enabled": true
        });
        let window = |used_percent| PlanUsage {
            plan: None,
            windows: vec![UsageWindow {
                used_percent,
                window_minutes: 30 * 24 * 60,
                resets_at: 1_797_841_483,
            }],
            limits_available: None,
        };
        assert_eq!((cursor.parse)(&measured), Some(window(0)));
        let mut busy = measured.clone();
        busy["planUsage"]["totalPercentUsed"] = json!(42.6);
        assert_eq!((cursor.parse)(&busy), Some(window(43)));
        assert_eq!((cursor.parse)(&json!({"code": "unauthenticated"})), None);
    }

    /// Grok Build 2's Cursor sign-in, with the fields `grok login` 2.0.15 saved: one `cursor::session` record that names
    /// its user and no email, a signed-in account as an xAI one is.
    #[test]
    fn a_cursor_sign_in_is_one_signed_in_record() {
        let auth = json!({"cursor::session": {
            "auth_mode": "oidc", "coding_data_retention_opt_out": true, "create_time": "2026-12-09T08:24:54Z",
            "email": null, "expires_at": "2027-02-07T08:24:54Z", "key": "cursor-token",
            "oidc_issuer": "https://issuer.example.test", "refresh_token": "refresh", "user_id": "user-1"
        }});
        let records: Vec<_> = credential_records(&auth).collect();
        assert_eq!(records.len(), 1);
        assert_eq!(records[0]["user_id"], "user-1");
        assert!(records[0]["email"].is_null());
        assert!(signed_in(&auth));
    }

    /// `grok about --json` 2.0.15, signed in with Cursor, names the account's email; an answer without one names none.
    #[test]
    fn grok_about_names_the_accounts_email() {
        let measured = r#"{"cliVersion":"2.0.15","latestStatus":"unavailable","latestVersion":null,"agentHost":null,
            "model":"Auto","subscriptionTier":"Pro","osPlatform":"darwin","osArch":"arm64",
            "userEmail":"person@example.test","terminalProgram":"unknown","shell":"zsh","lastRequestId":null}"#;
        assert_eq!(
            about_email(measured).as_deref(),
            Some("person@example.test")
        );
        for none in [
            r#"{"userEmail":null}"#,
            r#"{"userEmail":"  "}"#,
            r#"{"cliVersion":"2.0.15"}"#,
            "About Grok Build",
            "",
        ] {
            assert_eq!(about_email(none), None, "{none}");
        }
    }

    /// A grok takes only its own major's sign-in: 1.x an xAI one, 2.x Cursor's (1.0.106 and 2.0.15, measured), so a
    /// home signed in with the other kind is not signed in for the installed grok.
    #[test]
    fn an_installed_grok_takes_only_its_own_kind_of_sign_in() {
        let xai =
            json!({"https://auth.x.ai::client": {"key": "xai-token", "email": "a@example.test"}});
        let cursor =
            json!({"cursor::session": {"key": "cursor-token", "email": null, "user_id": "user-1"}});
        let both = json!({
            "https://auth.x.ai::client": {"key": "xai-token"},
            "cursor::session": {"key": "cursor-token"}
        });
        let takes = |auth: &Value, major| takes_sign_in(auth, major);
        assert!(takes(&xai, 1) && !takes(&xai, 2));
        assert!(takes(&cursor, 2) && !takes(&cursor, 1));
        assert!(takes(&both, 1) && takes(&both, 2));
        assert!(!takes(&json!({}), 1) && !takes(&json!({}), 2));
    }
}
