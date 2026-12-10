//! Declarative specifications and pure-function hooks for Agent Client Protocol (ACP) providers.
//!
//! Every provider file under [`crate::acp::providers`] exports a `pub const SPEC: AcpSpec` built
//! from [`AcpSpec::base`] and [`AcpHooks::NONE`]. All fields are static data or `Option<fn>`
//! hooks — zero vtables, zero monomorphization bloat, zero Tokio or regex dependencies — so
//! `protocol`, `cc-agent-host`, and `ccd` share a single source of truth.

use serde_json::Value;

use crate::host::{InitializeAnswer, PermissionRequest, StartOptions};
use crate::ws::{AgentModel, QuestionAnswer, UsageWindow};

/// What an ACP provider binary looks like on disk and on the wire.
#[derive(Debug, Clone, Copy)]
pub struct AcpSpec {
    pub provider: super::AcpProvider,
    /// Canonical wire/storage name (e.g. `"antigravity"`, `"qwen-code"`).
    pub wire_name: &'static str,
    /// Short human-facing name for sentences ("Antigravity", "OpenCode").
    pub display_name: &'static str,
    /// Product name for start menus & setup ("Antigravity", "Qwen Code").
    pub product_name: &'static str,
    /// Primary CLI executable name, also used in error messages (e.g. `"agy"`, `"opencode"`).
    pub binary_name: &'static str,
    /// Ordered CLI executable aliases to search on PATH (first entry should equal `binary_name`).
    pub binary_aliases: &'static [&'static str],
    /// Base arguments passed to start ACP mode (e.g. `&["acp"]`, `&["exec", "--output-format", "acp"]`).
    pub acp_args: &'static [&'static str],
    /// Arguments used to check CLI version (default `&["--version"]`; Hermes uses `&["acp", "--version"]`
    /// because bare `--version` triggers a network check).
    pub version_args: &'static [&'static str],
    /// Minimum verified CLI semver floors `(major, minor, patch)`, ordered by ascending major
    /// version (one floor per supported release line, e.g. `&[(1, 18, 31), (2, 0, 14)]`).
    /// Empty slice skips CLI version probing.
    pub min_versions: &'static [(u32, u32, u32)],
    /// Extra directories relative to `$HOME` where the CLI installer drops its binary.
    pub home_install_dirs: &'static [&'static str],
    /// Static environment variables always injected into the ACP child process.
    pub static_env: &'static [(&'static str, &'static str)],
    /// Files the CLI reads at launch, as (path, contents): the host writes them under its own run folder before
    /// spawning, and `{support_dir}` in `acp_args` names that folder.
    pub support_files: &'static [(&'static str, &'static str)],
    /// Environment variable names scrubbed from the inherited environment before spawning.
    pub scrub_env: &'static [&'static str],
    /// Environment variable holding a per-account home directory, if the provider supports it.
    pub account_env_var: Option<&'static str>,
    /// CLI flag used when passing an account home directory (e.g. `Some("--gemini-dir")` for `agy`).
    pub account_home_flag: Option<&'static str>,
    /// Environment credentials that outrank the provider's stored login (Grok's `XAI_API_KEY`): unset for a start on
    /// a named account, so the account's own sign-in is what pays.
    pub account_outranking: &'static [&'static str],
    /// Credential files kept in the account's home and cleared for providers without a logout command.
    pub account_credentials: &'static [&'static str],
    /// The provider's own sign-in, run in an account's home (empty for an interactive CLI with no login subcommand,
    /// and for OpenCode, whose sign-in is the subscription's chosen and its version's).
    pub account_login: &'static [&'static str],
    /// The provider's own sign-out, run in an account's home before it is removed (empty: none).
    pub account_logout: &'static [&'static str],
    /// How an account's sign-in is read without asking anything.
    pub account_status: AccountStatus,
    /// Where an account's plan and usage are read from.
    pub account_usage: AccountUsage,
    /// Optional `clientInfo` sent in ACP `initialize` (`None` omits `clientInfo`).
    pub client_info: Option<(&'static str, &'static str)>,
    /// Wire capabilities advertised on `initialize` and behavioral toggles for `cc-agent-host` & `ccd`.
    pub capabilities: AcpCapabilities,
    /// How `ccd` handles `Trust::NotTrusted` folders for this provider.
    pub not_trusted_policy: NotTrustedPolicy,
    /// How `ccd` discovers available models at rest (before a session is open).
    pub model_discovery: ModelDiscoverySpec,
    /// Configuration option IDs & write semantics for models, effort, and modes.
    pub config_ids: ConfigIdSpec,
    /// Allowlist of permission modes that still ask before destructive/arbitrary actions.
    /// Any mode NOT in this list fails closed to `confirm: true` (Decision 214) and is dropped on crash relaunch.
    pub safe_modes: &'static [&'static str],
    /// The mode a new or reopened session is put in when the user chose none: the provider's own mode that asks before
    /// edits and shell commands, where its CLI's default does not (`None` keeps the CLI's default).
    pub start_mode: Option<&'static str>,
    /// The mode that has the provider act without asking, where CodeConnect launches it asking: the provider's own
    /// no-asking launch, offered as one more permission mode (`None`: the provider has none to offer).
    pub no_asking: Option<NoAsking>,
    /// Exact server-tool prefixes recognized as CodeConnect's own `codeconnect mcp` bridge
    /// (prevents untrusted third-party MCP servers from spoofing `msg_sessions`).
    pub mcp_tool_prefixes: &'static [&'static str],
    /// Slash commands withheld from menus because they subvert host permissions or clear transcripts.
    pub withheld_commands: &'static [&'static str],
    /// Slash command sent for `/compact`, if supported (`None` = no compaction command).
    pub compact_command: Option<&'static str>,
    /// Optional pure-function dialect hooks. Every field defaults to `None` (zero cost when unused).
    pub hooks: AcpHooks,
}

impl AcpSpec {
    /// Construct a fail-closed baseline spec for `provider` (forcing every provider file to name
    /// its own [`AcpProvider`] variant explicitly at compile time).
    pub const fn base(provider: super::AcpProvider) -> Self {
        Self {
            provider,
            wire_name: "",
            display_name: "",
            product_name: "",
            binary_name: "",
            binary_aliases: &[],
            acp_args: &["acp"],
            version_args: &["--version"],
            min_versions: &[],
            home_install_dirs: &[".local/bin"],
            static_env: &[],
            support_files: &[],
            scrub_env: &[],
            account_env_var: None,
            account_home_flag: None,
            account_outranking: &[],
            account_credentials: &[],
            account_login: &[],
            account_logout: &[],
            account_status: AccountStatus::Unread,
            account_usage: AccountUsage::Unread,
            client_info: None,
            capabilities: AcpCapabilities::DEFAULT,
            not_trusted_policy: NotTrustedPolicy::RefuseUntrusted,
            model_discovery: ModelDiscoverySpec::LiveSessionOnly,
            config_ids: ConfigIdSpec::DEFAULT,
            safe_modes: &[
                "default",
                "ask",
                "plan",
                "read-only",
                "accept-edits",
                "normal",
            ],
            start_mode: None,
            no_asking: None,
            mcp_tool_prefixes: &[
                "mcp_codeconnect_",
                "mcp__codeconnect__",
                "codeconnect__",
                "codeconnect:",
                "codeconnect/",
            ],
            withheld_commands: &[],
            compact_command: None,
            hooks: AcpHooks::NONE,
        }
    }
}

/// A provider's no-asking launch: what CodeConnect's asking launch ([`AcpSpec::acp_args`] and
/// [`AcpSpec::static_env`]) is replaced by when a run starts in the mode `mode`. The provider is launched that way for
/// the run's whole life, so a run is switched into the mode or out of it only by a start.
#[derive(Debug, Clone, Copy)]
pub struct NoAsking {
    /// The permission mode's id, one no mode of the provider's own has.
    pub mode: &'static str,
    /// The mode's name in the apps, the provider's own where it has one.
    pub label: &'static str,
    /// The arguments that start ACP mode, in place of [`AcpSpec::acp_args`].
    pub acp_args: &'static [&'static str],
    /// Environment variables set after [`AcpSpec::static_env`], so one of the same name replaces it.
    pub env: &'static [(&'static str, &'static str)],
    /// The mode (id and name) that is the asking launch, for an agent that lists no modes of its own: listed before
    /// `mode`, and applied by launching, so the agent is never asked for it.
    pub asking: Option<(&'static str, &'static str)>,
}

impl AcpSpec {
    /// The no-asking launch the permission mode `mode` names, if the provider has one and it is that.
    pub fn no_asking_for(&self, mode: Option<&str>) -> Option<&NoAsking> {
        self.no_asking
            .as_ref()
            .filter(|no_asking| mode == Some(no_asking.mode))
    }
}

/// Capabilities & protocol behaviors declared per ACP provider.
#[derive(Debug, Clone, Copy)]
pub struct AcpCapabilities {
    /// Advertise `clientCapabilities.elicitation.form = {}` on `initialize`.
    pub advertise_elicitation_form: bool,
    /// Optional extra `_meta` key/value pairs merged into `clientCapabilities._meta`.
    pub client_capability_meta: &'static [(&'static str, bool)],
    /// Whether this provider prefers `session/resume` over `session/load` when both are advertised.
    pub prefer_resume: bool,
    /// Whether this provider requires `session/resume` exclusively (refusing when unadvertised).
    pub require_resume: bool,
    /// Whether `session/new` / `session/resume` accepts the non-standard `additionalDirectories` field.
    pub supports_additional_directories: bool,
    /// Whether the provider's ACP server honors `mcpServers` passed on `session/new`.
    pub supports_mcp_bridge: bool,
    /// Whether `ccd` should ask the folder-trust question before starting in a new directory.
    pub asks_folder_trust: bool,
    /// Whether reopening in another folder moves the session (requires `session/list` lookup first).
    pub reopen_moves_session: bool,
    /// Whether `-32003` (`session_busy`) prompt refusals should be retried with backoff (OMP).
    pub retry_busy_prompts: bool,
    /// Whether this provider has dedicated account/usage facts polling in `ccd` (Antigravity only).
    pub has_account_facts: bool,
    /// Whether `ccd` supports multi-account switching (`accounts.rs`) for this provider (Antigravity only).
    pub supports_accounts: bool,
    /// Whether the provider accepts `--model` at CLI launch time (OMP).
    pub launches_with_model: bool,
}

impl AcpCapabilities {
    pub const DEFAULT: Self = Self {
        advertise_elicitation_form: false,
        client_capability_meta: &[],
        prefer_resume: false,
        require_resume: false,
        supports_additional_directories: false,
        supports_mcp_bridge: true,
        asks_folder_trust: true,
        reopen_moves_session: false,
        retry_busy_prompts: false,
        has_account_facts: false,
        supports_accounts: false,
        launches_with_model: false,
    };
}

/// How an account's sign-in is read, in its own home, without asking anything.
#[derive(Debug, Clone, Copy)]
pub enum AccountStatus {
    /// Not read: its row says nothing of its sign-in.
    Unread,
    /// The provider credential and its validation rule.
    File(&'static str, fn(&serde_json::Value) -> bool),
    /// Signed in when the provider's command, run in the account's home, prints what this reads as a sign-in.
    Command(&'static [&'static str], fn(&str) -> bool),
}

/// An account's plan, and the usage windows and plan limits a provider reports for it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PlanUsage {
    pub plan: Option<String>,
    pub windows: Vec<UsageWindow>,
    /// `Some(false)` where the provider says no plan limits apply.
    pub limits_available: Option<bool>,
}

/// A fixed HTTPS endpoint the provider's own sign-in credential opens (`token` reads it from the account's home, none
/// for a sign-in the endpoint does not take); `parse` reads the reply.
#[derive(Debug, Clone, Copy)]
pub struct UsageEndpoint {
    pub url: &'static str,
    /// A JSON body POSTed to `url`; none reads it with GET.
    pub body: Option<&'static str>,
    pub token: fn(&std::path::Path) -> Option<String>,
    pub parse: fn(&serde_json::Value) -> Option<PlanUsage>,
}

/// Where an account's plan and usage are read from, in its own home; what the provider does not say is not read.
#[derive(Debug, Clone, Copy)]
pub enum AccountUsage {
    /// Not read: its rows say nothing of plan or usage.
    Unread,
    /// The provider's command, run in the account's home, prints JSON that `parse` reads.
    Command {
        args: &'static [&'static str],
        parse: fn(&serde_json::Value) -> Option<PlanUsage>,
    },
    /// The plan and usage the endpoint's reply gives.
    Endpoint(UsageEndpoint),
    /// The provider started in ACP mode with `args`, `initialize`d and `authenticate`d by `method`, then asked
    /// `plan_method.0` in the same process; the plan is the text at the JSON pointer `plan` in the first reply, else
    /// at `plan_method.1` in the second, asked once. The usage windows are those the reply of the first of `windows`
    /// that takes the account's sign-in gives, asked each time.
    Authenticate {
        args: &'static [&'static str],
        method: &'static str,
        plan: &'static str,
        plan_method: (&'static str, &'static str),
        windows: &'static [UsageEndpoint],
    },
    /// The subscription the account signed in to, as its own sign-in says, read by `ccd` from the account's home and
    /// asked of that subscription's endpoint (OpenCode's).
    Subscription,
}

/// How an ACP provider enforces `Trust::NotTrusted` when launched in an untrusted repository.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NotTrustedPolicy {
    /// Provider executes no repo-local hooks/MCP/plugins from `cwd` (or honors isolation args/env).
    Isolate {
        extra_args: &'static [&'static str],
        extra_env: &'static [(&'static str, &'static str)],
    },
    /// Provider loads project-local executable config/MCP/hooks from `cwd` and has no verified
    /// flag to disable them: `ccd` fails closed and refuses `Trust::NotTrusted`.
    RefuseUntrusted,
}

/// How `ccd` lists the models an ACP provider offers before a session is open.
#[derive(Debug, Clone, Copy)]
pub enum ModelDiscoverySpec {
    /// No source at rest: the menu holds the models of sessions already run.
    LiveSessionOnly,
    /// Antigravity's dedicated `agy_offer` probe (kept isolated to Antigravity).
    AntigravityOffer,
    /// The provider's own command, `args` of its major version, run in the account's home, prints the models and
    /// `parse` reads them. No session is opened, for providers that keep every session they open.
    Cli {
        args: fn(u32) -> Vec<&'static str>,
        parse: fn(&str) -> Vec<AgentModel>,
    },
    /// A file the provider keeps in the account's home (JSON) holds the models, and `parse` reads them. No process is
    /// started, for a provider whose every run may renew the account's sign-in.
    File {
        name: &'static str,
        parse: fn(&serde_json::Value) -> Vec<AgentModel>,
    },
    /// The provider started in ACP mode with `args`: `initialize`, then `list_method`, a method of its own that lists
    /// the models with no session, or, when `open_session`, one `session/new` closed at once. The models are read
    /// from its answers as a live session's are. The session leaves a trace in the account's home that the probe
    /// removes: each of `residue`, a path under it with `{session}` for the session's id.
    Acp {
        args: &'static [&'static str],
        list_method: Option<&'static str>,
        open_session: bool,
        residue: &'static [&'static str],
    },
}

/// How model, effort, and mode config options are addressed for a provider.
#[derive(Debug, Clone, Copy)]
pub struct ConfigIdSpec {
    /// Fallback `configId` when `configOptions` has not advertised a `category == "model"` ID.
    pub default_model_id: &'static str,
    /// Fallback `configId` when `configOptions` has not advertised a `category == "thought_level"` ID.
    pub default_effort_id: &'static str,
    /// Whether mode changes use `session/set_mode` (true, e.g. Antigravity) or `session/set_config_option`.
    pub use_set_mode_rpc: bool,
}

impl ConfigIdSpec {
    pub const DEFAULT: Self = Self {
        default_model_id: "model",
        default_effort_id: "thought_level",
        use_set_mode_rpc: false,
    };
}

/// JSON-RPC error returned directly to the ACP agent by a dialect hook.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RpcError {
    pub code: i64,
    pub message: String,
}

impl RpcError {
    pub fn invalid_params(message: impl Into<String>) -> Self {
        Self {
            code: -32602,
            message: message.into(),
        }
    }
}

/// Non-interactive agent-to-client RPC that the host answers immediately without raising a card.
#[derive(Debug, Clone, PartialEq)]
pub struct SettledRequest {
    /// JSON-RPC `result` object written directly to agent stdin.
    pub reply: Value,
    /// Optional synthetic `session/update` text emitted into the timeline (e.g. plan body).
    pub timeline_note: Option<String>,
}

/// A dialect-projected interactive card (permission or `AskUserQuestion` form) plus the codec
/// that turns the human's answer back into that provider's exact JSON-RPC reply.
#[derive(Debug, Clone, PartialEq)]
pub struct ProjectedInteraction {
    pub request: PermissionRequest,
    pub codec: super::elicit::ReplyCodec,
}

/// Extracted context window usage sample: token count (`used`) and/or window size (`size`).
/// Either field may be omitted when a provider reports them on separate notifications (e.g. Grok's
/// `x.ai/models/update` announces `size` while `response_completed` reports `used`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct UsageSample {
    pub used: Option<u64>,
    pub size: Option<u64>,
}

/// Result of inspecting a non-standard ACP notification in a dialect hook.
#[derive(Debug, Clone, PartialEq)]
pub enum NotificationAction {
    /// Proceed with standard ACP mapping.
    Default,
    /// Suppress this notification from timeline mapping.
    Suppress,
    /// Surface an explicit failure/notice message as an error event.
    FailureNotice {
        message: String,
        auth_required: bool,
    },
}

/// Environment lookup function passed into pure auth-method selection hooks (reflecting the
/// child's scrubbed/effective spawn environment, never raw host env vars that were scrubbed).
pub type EnvLookupFn<'a> = &'a dyn Fn(&str) -> Option<String>;
/// Hook that selects an ACP `authenticate` method ID from advertised methods and environment.
pub type SelectAuthMethodFn = fn(&[String], EnvLookupFn<'_>) -> Option<String>;
/// Hook that projects a provider-specific interactive RPC into a canonical card + reply codec.
pub type CustomRequestFn = fn(&str, &Value, &str) -> Result<Option<ProjectedInteraction>, RpcError>;
/// Hook that encodes structured question answers into a provider-specific JSON-RPC result.
pub type EncodeCustomAnswersFn = fn(&[QuestionAnswer], &Value) -> Result<Value, String>;

/// Pure synchronous dialect hooks. Every field defaults to `None`.
#[derive(Clone, Copy)]
pub struct AcpHooks {
    /// Append extra CLI arguments before spawning (e.g. `--gemini-dir`, `--model`, `--always-approve`).
    pub build_extra_args: Option<fn(&StartOptions, &mut Vec<String>)>,
    /// Choose an ACP `authenticate` method ID from advertised `authMethods` + env lookup.
    pub select_auth_method: Option<SelectAuthMethodFn>,
    /// Extract models & modes menus from the session opening reply (and/or initialize reply).
    pub extract_menus: Option<fn(&Value, &Value) -> InitializeAnswer>,
    /// Mutate a `session/update` `tool_call` / `tool_call_update` object in-place to normalize
    /// provider quirks (`rawInput`, `rawOutput`, `content`, `diff`) without cloning the envelope.
    pub normalize_tool_update: Option<fn(&mut Value)>,
    /// Extract a structured tool identifier (e.g. `_meta.toolName` — never free-form `title` or
    /// command arguments) from a `tool_call` / `tool_call_update` object. Used both for timeline
    /// tool naming and structured MCP bridge tool identification.
    pub tool_name: Option<fn(&Value) -> Option<&str>>,
    /// Handle non-interactive agent-to-client RPCs immediately (e.g. `craft/drainMidTurnQueue`,
    /// `_x.ai/exit_plan_mode`).
    pub settle_request: Option<fn(&str, &Value) -> Option<SettledRequest>>,
    /// Project a provider-specific interactive RPC (or specialized `session/request_permission` /
    /// `elicitation/create`) into a canonical `PermissionRequest` + `ReplyCodec`.
    /// Returning `Err(RpcError)` rejects the request on the wire with that exact JSON-RPC error.
    pub custom_request: Option<CustomRequestFn>,
    /// Classify a non-standard JSON-RPC notification (e.g. Grok `_x.ai/*`, Hermes signed-out text).
    pub classify_notification: Option<fn(&str, &Value) -> NotificationAction>,
    /// Extract context-window usage from provider-specific notifications (e.g. Grok `response_completed`).
    pub extract_usage: Option<fn(&Value) -> Option<UsageSample>>,
    /// Detect provider-specific mode-change-while-busy errors (e.g. Hermes `-32603`).
    pub is_mode_change_busy: Option<fn(i64, &str) -> bool>,
    /// Encode structured `QuestionAnswer`s when a custom codec requires provider-specific formatting.
    pub encode_custom_answers: Option<EncodeCustomAnswersFn>,
}

impl std::fmt::Debug for AcpHooks {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("AcpHooks")
            .field("build_extra_args", &self.build_extra_args.is_some())
            .field("select_auth_method", &self.select_auth_method.is_some())
            .field("extract_menus", &self.extract_menus.is_some())
            .field(
                "normalize_tool_update",
                &self.normalize_tool_update.is_some(),
            )
            .field("tool_name", &self.tool_name.is_some())
            .field("settle_request", &self.settle_request.is_some())
            .field("custom_request", &self.custom_request.is_some())
            .field(
                "classify_notification",
                &self.classify_notification.is_some(),
            )
            .field("extract_usage", &self.extract_usage.is_some())
            .field("is_mode_change_busy", &self.is_mode_change_busy.is_some())
            .field(
                "encode_custom_answers",
                &self.encode_custom_answers.is_some(),
            )
            .finish()
    }
}

impl AcpHooks {
    pub const NONE: Self = Self {
        build_extra_args: None,
        select_auth_method: None,
        extract_menus: None,
        normalize_tool_update: None,
        tool_name: None,
        settle_request: None,
        custom_request: None,
        classify_notification: None,
        extract_usage: None,
        is_mode_change_busy: None,
        encode_custom_answers: None,
    };
}
