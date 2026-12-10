//! Agent Client Protocol (ACP) provider registry, specifications, elicitation codecs, and mapper.
//!
//! Single source of truth shared by `protocol`, `cc-agent-host`, and `ccd`. Adding a new ACP CLI
//! requires:
//!   1. Creating one isolated file `providers/<name>.rs` exporting `pub const SPEC: AcpSpec`.
//!   2. Adding its variant to [`AcpProvider`], [`AcpProvider::ALL`], and [`AcpProvider::spec`].
//!
//! Neither `cc-agent-host` nor `ccd` switches on individual ACP provider names.

pub mod common;
pub mod elicit;
pub mod map;
pub mod providers;
pub mod spec;

use spec::AcpSpec;

/// The permission mode in which CodeConnect answers an ACP agent's permission requests itself, so the agent asks no one:
/// a mode of every ACP agent's menu, chosen at a start or in a running session, in or out of a turn, with no restart.
pub const FULL_ACCESS: &str = "full-access";
/// What its menu calls it.
pub const FULL_ACCESS_LABEL: &str = "Full Access";
/// The mode of an agent that lists no modes of its own, the one it asks in, so that a session in [`FULL_ACCESS`] has one to
/// go back to. No agent has a mode of this id.
pub const ASK: &str = "ask-first";
/// What its menu calls it.
pub const ASK_LABEL: &str = "Ask";

/// Closed enum of all ACP providers compiled into this build.
///
/// Dispatch is exhaustive via `const fn spec(self) -> &'static AcpSpec` — zero vtables, zero
/// monomorphization bloat, and compile-time enforcement when adding a new provider.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AcpProvider {
    Antigravity,
    OpenCode,
    Hermes,
    Omp,
    Grok,
    Copilot,
    QwenCode,
}

impl AcpProvider {
    /// Every compiled ACP provider in display/probe order.
    pub const ALL: &'static [AcpProvider] = &[
        AcpProvider::Antigravity,
        AcpProvider::OpenCode,
        AcpProvider::Hermes,
        AcpProvider::Omp,
        AcpProvider::Grok,
        AcpProvider::Copilot,
        AcpProvider::QwenCode,
    ];

    /// Return the static specification and pure dialect hooks for this provider.
    #[deny(unreachable_patterns)]
    pub const fn spec(self) -> &'static AcpSpec {
        match self {
            AcpProvider::Antigravity => &providers::antigravity::SPEC,
            AcpProvider::OpenCode => &providers::opencode::SPEC,
            AcpProvider::Hermes => &providers::hermes::SPEC,
            AcpProvider::Omp => &providers::omp::SPEC,
            AcpProvider::Grok => &providers::grok::SPEC,
            AcpProvider::Copilot => &providers::copilot::SPEC,
            AcpProvider::QwenCode => &providers::qwen_code::SPEC,
        }
    }

    /// Canonical wire/storage name (e.g. `"antigravity"`, `"qwen-code"`).
    pub const fn wire_name(self) -> &'static str {
        self.spec().wire_name
    }

    /// Short human-facing name for sentences.
    pub const fn display_name(self) -> &'static str {
        self.spec().display_name
    }

    /// Product name for start menus and setup views.
    pub const fn product_name(self) -> &'static str {
        self.spec().product_name
    }

    /// Decode a wire/storage name into an [`AcpProvider`], if known by this build.
    pub fn from_wire(value: &str) -> Option<AcpProvider> {
        // Linear scan over a tiny static slice (<= 20 entries); compiler turns it into fast compares.
        let mut i = 0;
        while i < Self::ALL.len() {
            if Self::ALL[i].wire_name() == value {
                return Some(Self::ALL[i]);
            }
            i += 1;
        }
        None
    }
}

#[cfg(test)]
mod tests {
    use std::collections::HashSet;

    use crate::agent::AgentKind;

    use super::*;

    #[test]
    fn registry_invariants_hold_for_every_provider() {
        let mut wire_names = HashSet::new();
        let mut display_names = HashSet::new();
        for &provider in AcpProvider::ALL {
            let s = provider.spec();
            assert_eq!(
                s.provider, provider,
                "SPEC.provider mismatch for {provider:?}"
            );
            assert!(!s.wire_name.is_empty());
            assert!(!s.display_name.is_empty());
            assert!(!s.product_name.is_empty());
            assert!(!s.binary_name.is_empty());
            assert!(!s.binary_aliases.is_empty());
            assert_eq!(s.binary_aliases[0], s.binary_name);
            assert!(!s.acp_args.is_empty());
            if !s.min_versions.is_empty() {
                assert!(
                    !s.version_args.is_empty(),
                    "{} declares min_versions without version_args",
                    s.wire_name
                );
                for pair in s.min_versions.windows(2) {
                    assert!(
                        pair[0].0 < pair[1].0,
                        "{} min_versions must be strictly ascending by major version",
                        s.wire_name
                    );
                }
            }
            if !s.capabilities.supports_mcp_bridge {
                assert!(
                    s.mcp_tool_prefixes.is_empty(),
                    "{} disables supports_mcp_bridge so mcp_tool_prefixes must be empty",
                    s.wire_name
                );
            }
            assert!(
                wire_names.insert(s.wire_name),
                "duplicate wire_name {}",
                s.wire_name
            );
            assert!(
                display_names.insert(s.display_name),
                "duplicate display_name {}",
                s.display_name
            );
            assert_eq!(AcpProvider::from_wire(s.wire_name), Some(provider));

            let kind = AgentKind::Acp(provider);
            assert!(kind.is_acp());
            assert_eq!(kind.as_acp(), Some(provider));
            assert!(kind.runs_in_agent_host());
            assert!(!kind.is_claude());
            assert_eq!(AgentKind::from_str_lossy(kind.as_str()), kind);
            let encoded = serde_json::to_string(&kind).unwrap();
            assert_eq!(encoded, format!("\"{}\"", s.wire_name));
            assert_eq!(serde_json::from_str::<AgentKind>(&encoded).unwrap(), kind);
        }
    }
}
