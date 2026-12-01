//! Provider-agnostic Agent Client Protocol (ACP) host driver, speaking JSON-RPC 2.0 over stdio.
//!
//! All provider-specific flags, environment rules, capability toggles, and dialect hooks live
//! exclusively in [`protocol::acp::spec::AcpSpec`]; this module and its children contain zero
//! provider names or provider-specific branches.

mod driver;
mod handshake;
mod held;
mod leftovers;
mod settings;
mod transport;

#[cfg(test)]
mod tests;

pub use driver::{spawn_acp, AcpDriver};
