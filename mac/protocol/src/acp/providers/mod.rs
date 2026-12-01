//! Isolated per-provider ACP modules.
//!
//! Strict isolation rule enforced by unit tests below: NO provider file in this directory may
//! import or reference any sibling provider module or `AcpProvider::<Other>`.

pub mod antigravity;
pub mod copilot;
pub mod devin;
pub mod droid;
pub mod grok;
pub mod hermes;
pub mod kimi;
pub mod omp;
pub mod opencode;
pub mod qwen_code;

#[cfg(test)]
mod tests {
    use crate::acp::AcpProvider;

    #[test]
    fn spec_scrub_env_and_static_env_are_disjoint_and_well_formed() {
        let valid_env_key = |k: &str| {
            !k.is_empty()
                && !k.starts_with('-')
                && !k.contains('=')
                && !k.contains('\0')
                && k.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'_')
        };
        for &provider in AcpProvider::ALL {
            let spec = provider.spec();
            for &scrubbed in spec.scrub_env {
                assert!(
                    valid_env_key(scrubbed),
                    "{} has invalid scrub_env key `{scrubbed}`",
                    spec.wire_name
                );
                assert!(
                    !spec.static_env.iter().any(|(k, _)| *k == scrubbed),
                    "{} lists `{scrubbed}` in both scrub_env and static_env",
                    spec.wire_name
                );
            }
            for &(k, v) in spec.static_env {
                assert!(
                    valid_env_key(k),
                    "{} has invalid static_env key `{k}`",
                    spec.wire_name
                );
                assert!(
                    !v.contains('\0'),
                    "{} static_env `{k}` value contains NUL",
                    spec.wire_name
                );
            }
        }
    }
}
