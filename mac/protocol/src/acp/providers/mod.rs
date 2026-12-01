//! Isolated per-provider ACP modules.
//!
//! Strict isolation rule enforced by unit tests below: NO provider file in this directory may
//! import or reference any sibling provider module or `AcpProvider::<Other>`.

pub mod antigravity;
pub mod copilot;
pub mod cursor;
pub mod devin;
pub mod droid;
pub mod grok;
pub mod hermes;
pub mod kimi;
pub mod omp;
pub mod opencode;
pub mod qwen_code;

/// Canonical module filename stem for each compiled [`crate::acp::AcpProvider`].
/// Exhaustive match guarantees every variant maps to its exact file under `src/acp/providers/`.
pub const fn provider_file_stem(provider: crate::acp::AcpProvider) -> &'static str {
    match provider {
        crate::acp::AcpProvider::Antigravity => "antigravity",
        crate::acp::AcpProvider::OpenCode => "opencode",
        crate::acp::AcpProvider::Hermes => "hermes",
        crate::acp::AcpProvider::Omp => "omp",
        crate::acp::AcpProvider::Grok => "grok",
        crate::acp::AcpProvider::Kimi => "kimi",
        crate::acp::AcpProvider::Cursor => "cursor",
        crate::acp::AcpProvider::Copilot => "copilot",
        crate::acp::AcpProvider::Droid => "droid",
        crate::acp::AcpProvider::QwenCode => "qwen_code",
        crate::acp::AcpProvider::Devin => "devin",
    }
}

#[cfg(test)]
mod tests {
    use std::path::Path;

    use crate::acp::AcpProvider;

    use super::provider_file_stem;

    /// Strip Rust comments (`//`, nested `/* ... */`) and string/raw-string literals so isolation
    /// checks inspect real code tokens (zero false positives in comments/strings, zero whitespace
    /// evasion).
    fn tokenize_rust_code(src: &str) -> Vec<String> {
        let bytes = src.as_bytes();
        let mut i = 0usize;
        let mut tokens = Vec::new();
        while i < bytes.len() {
            let b = bytes[i];
            // Line comment
            if b == b'/' && i + 1 < bytes.len() && bytes[i + 1] == b'/' {
                i += 2;
                while i < bytes.len() && bytes[i] != b'\n' {
                    i += 1;
                }
                continue;
            }
            // Nested block comment
            if b == b'/' && i + 1 < bytes.len() && bytes[i + 1] == b'*' {
                i += 2;
                let mut depth = 1usize;
                while i + 1 < bytes.len() && depth > 0 {
                    if bytes[i] == b'/' && bytes[i + 1] == b'*' {
                        depth += 1;
                        i += 2;
                    } else if bytes[i] == b'*' && bytes[i + 1] == b'/' {
                        depth -= 1;
                        i += 2;
                    } else {
                        i += 1;
                    }
                }
                continue;
            }
            // Raw string literal r#"..."# / br#"..."#
            if (b == b'r' || (b == b'b' && i + 1 < bytes.len() && bytes[i + 1] == b'r'))
                && i + 1 < bytes.len()
            {
                let mut j = if b == b'b' { i + 2 } else { i + 1 };
                let mut hashes = 0usize;
                while j < bytes.len() && bytes[j] == b'#' {
                    hashes += 1;
                    j += 1;
                }
                if j < bytes.len() && bytes[j] == b'"' {
                    j += 1;
                    while j < bytes.len() {
                        if bytes[j] == b'"' {
                            let mut h = 0usize;
                            while h < hashes && j + 1 + h < bytes.len() && bytes[j + 1 + h] == b'#'
                            {
                                h += 1;
                            }
                            if h == hashes {
                                j += 1 + hashes;
                                break;
                            }
                        }
                        j += 1;
                    }
                    i = j;
                    continue;
                }
            }
            // Normal string literal
            if b == b'"' {
                i += 1;
                while i < bytes.len() {
                    if bytes[i] == b'\\' {
                        i += 2;
                    } else if bytes[i] == b'"' {
                        i += 1;
                        break;
                    } else {
                        i += 1;
                    }
                }
                continue;
            }
            // Char literal (skip `'a'`, `'\''`, `'\\'`) while leaving lifetimes `'a` intact
            if b == b'\'' {
                if i + 2 < bytes.len() && bytes[i + 1] != b'\\' && bytes[i + 2] == b'\'' {
                    i += 3;
                    continue;
                }
                if i + 3 < bytes.len() && bytes[i + 1] == b'\\' && bytes[i + 3] == b'\'' {
                    i += 4;
                    continue;
                }
                i += 1;
                continue;
            }
            // Path separator `::`
            if b == b':' && i + 1 < bytes.len() && bytes[i + 1] == b':' {
                tokens.push("::".to_string());
                i += 2;
                continue;
            }
            // Raw identifier `r#<ident>` (so `r#mod` never tokenizes as `r`, `#`, `mod`).
            if b == b'r'
                && i + 2 < bytes.len()
                && bytes[i + 1] == b'#'
                && (bytes[i + 2].is_ascii_alphabetic() || bytes[i + 2] == b'_')
            {
                let start = i;
                i += 2;
                while i < bytes.len() && (bytes[i].is_ascii_alphanumeric() || bytes[i] == b'_') {
                    i += 1;
                }
                tokens.push(src[start..i].to_string());
                continue;
            }
            // Identifier
            if b.is_ascii_alphabetic() || b == b'_' {
                let start = i;
                i += 1;
                while i < bytes.len() && (bytes[i].is_ascii_alphanumeric() || bytes[i] == b'_') {
                    i += 1;
                }
                tokens.push(src[start..i].to_string());
                continue;
            }
            // Punctuation relevant to imports/attributes/macros
            if matches!(
                b,
                b'#' | b'!' | b'[' | b']' | b'{' | b'}' | b'(' | b')' | b';' | b'*' | b',' | b'='
            ) {
                tokens.push((b as char).to_string());
            }
            i += 1;
        }
        tokens
    }

    /// Computes the maximum `super` ascent depth reached by any path inside a `use ...;` statement,
    /// handling grouped imports like `use super::{a, super::cursor};` and `use {super::a, super::b};`.
    fn max_super_depth_in_use(stmt: &[String]) -> usize {
        let mut stack = vec![0usize];
        let mut cur = 0usize;
        let mut max_depth = 0usize;
        for tok in stmt {
            match tok.as_str() {
                "super" => {
                    cur += 1;
                    if cur > max_depth {
                        max_depth = cur;
                    }
                }
                "{" => {
                    stack.push(cur);
                }
                "," => {
                    cur = *stack.last().unwrap_or(&0);
                }
                "}" => {
                    cur = stack.pop().unwrap_or(0);
                }
                _ => {}
            }
        }
        max_depth
    }

    fn check_provider_source(
        own_stem: &str,
        own_variant: &str,
        sibling_stems: &[&str],
        other_variants: &[&str],
        src: &str,
    ) -> Result<(), String> {
        let tokens = tokenize_rust_code(src);
        let mut i = 0usize;
        let mut brace_is_mod: Vec<bool> = Vec::new();
        let mut mod_depth = 0usize;
        let mut pending_mod = false;

        while i < tokens.len() {
            // Track inline `mod <ident> { ... }` nesting depth so `use super::*;` inside
            // `#[cfg(test)] mod tests { ... }` refers to the provider file itself (`mod_depth == 1`),
            // while `super::super::*` or `super::super::<sibling>` still reaches `providers` and fails.
            match tokens[i].as_str() {
                "mod" => {
                    pending_mod = true;
                    i += 1;
                    continue;
                }
                "{" => {
                    brace_is_mod.push(pending_mod);
                    if pending_mod {
                        mod_depth += 1;
                        pending_mod = false;
                    }
                    i += 1;
                    continue;
                }
                "}" => {
                    pending_mod = false;
                    if let Some(was_mod) = brace_is_mod.pop() {
                        if was_mod {
                            mod_depth = mod_depth.saturating_sub(1);
                        }
                    }
                    i += 1;
                    continue;
                }
                ";" => {
                    pending_mod = false;
                    i += 1;
                    continue;
                }
                _ => {}
            }

            let raw_tok = tokens[i].as_str();
            let tok = raw_tok.strip_prefix("r#").unwrap_or(raw_tok);

            // Forbid `include!(...)` macros which could inline a sibling provider source file.
            if tok == "include" && tokens.get(i + 1).map(String::as_str) == Some("!") {
                return Err(format!("{own_stem}.rs must not use include! macros"));
            }

            // Forbid `type <Ident> = ... AcpProvider ...;` alias bypasses.
            // Match raw keyword `"type"` (never `r#type`, which is an ordinary identifier).
            if raw_tok == "type" {
                let start = i;
                while i < tokens.len() && tokens[i] != ";" {
                    i += 1;
                }
                let stmt = &tokens[start..i];
                if stmt
                    .iter()
                    .any(|t| t.strip_prefix("r#").unwrap_or(t) == "AcpProvider")
                {
                    return Err(format!(
                        "{own_stem}.rs must not create a type alias for AcpProvider"
                    ));
                }
                i += 1;
                continue;
            }

            // Forbid `#[path = ...]` and `#[cfg_attr(..., path = ...)]` (outer or inner `#![...]`).
            if raw_tok == "#" {
                let open_bracket = if tokens.get(i + 1).map(String::as_str) == Some("[") {
                    Some(i + 1)
                } else if tokens.get(i + 1).map(String::as_str) == Some("!")
                    && tokens.get(i + 2).map(String::as_str) == Some("[")
                {
                    Some(i + 2)
                } else {
                    None
                };
                if let Some(start_b) = open_bracket {
                    let mut depth = 1usize;
                    let mut j = start_b + 1;
                    while j < tokens.len() && depth > 0 {
                        match tokens[j].strip_prefix("r#").unwrap_or(&tokens[j]) {
                            "[" => depth += 1,
                            "]" => depth -= 1,
                            "path"
                                if tokens.get(j + 1).map(String::as_str) == Some("=") =>
                            {
                                return Err(format!(
                                    "{own_stem}.rs must not use path attributes"
                                ));
                            }
                            _ => {}
                        }
                        j += 1;
                    }
                    i = j;
                    continue;
                }
            }

            // Inspect complete `use ...;` statements (handles grouped `{a, b}`, wildcards `*`,
            // aliases `as P`, raw identifiers `r#...`, and arbitrary whitespace around `::`).
            // Match raw keyword `"use"` (never `r#use`, which is an ordinary identifier).
            if raw_tok == "use" {
                let start = i;
                while i < tokens.len() && tokens[i] != ";" {
                    i += 1;
                }
                let stmt = &tokens[start..i];
                fn norm(t: &str) -> &str {
                    t.strip_prefix("r#").unwrap_or(t)
                }
                let reaches_providers_ns = stmt.iter().any(|t| norm(t) == "providers")
                    || max_super_depth_in_use(stmt) > mod_depth;
                let mentions_enum = stmt.iter().any(|t| norm(t) == "AcpProvider");
                if (reaches_providers_ns || mentions_enum) && stmt.iter().any(|t| t == "*") {
                    return Err(format!(
                        "{own_stem}.rs must not wildcard-import from sibling providers or AcpProvider"
                    ));
                }
                if (reaches_providers_ns || mentions_enum) && stmt.iter().any(|t| norm(t) == "as") {
                    return Err(format!(
                        "{own_stem}.rs must not alias providers namespace or AcpProvider"
                    ));
                }
                if reaches_providers_ns {
                    for &sib in sibling_stems {
                        if stmt.iter().any(|t| norm(t) == sib) {
                            return Err(format!(
                                "{own_stem}.rs must not import sibling provider module `{sib}`"
                            ));
                        }
                    }
                }
                if mentions_enum {
                    for &var in other_variants {
                        if stmt.iter().any(|t| norm(t) == var) {
                            return Err(format!(
                                "{own_stem}.rs must not import sibling variant `AcpProvider::{var}`"
                            ));
                        }
                    }
                }
                i += 1;
                continue;
            }

            // Catch inline path expressions `providers :: <sibling>`.
            if tok == "providers" && tokens.get(i + 1).map(String::as_str) == Some("::") {
                if let Some(next) = tokens.get(i + 2).map(|t| t.strip_prefix("r#").unwrap_or(t)) {
                    if sibling_stems.contains(&next) {
                        return Err(format!(
                            "{own_stem}.rs must not reference sibling provider `{next}`"
                        ));
                    }
                }
            }

            // Catch inline path expressions `super :: ... :: <sibling>` when ascending past `mod_depth`.
            if tok == "super" && tokens.get(i + 1).map(String::as_str) == Some("::") {
                let mut super_count = 0usize;
                let mut j = i;
                while tokens.get(j).map(String::as_str) == Some("super")
                    && tokens.get(j + 1).map(String::as_str) == Some("::")
                {
                    super_count += 1;
                    j += 2;
                }
                if super_count > mod_depth {
                    if let Some(next) = tokens.get(j).map(|t| t.strip_prefix("r#").unwrap_or(t)) {
                        if sibling_stems.contains(&next) {
                            return Err(format!(
                                "{own_stem}.rs must not reference sibling provider `{next}`"
                            ));
                        }
                    }
                }
                i = j;
                continue;
            }

            // Catch `AcpProvider :: <OtherVariant>` (safe against unrelated types like `std::io::Cursor`
            // because `use ...::AcpProvider as ...` and `type P = AcpProvider` are both forbidden above).
            if tok == "AcpProvider" && tokens.get(i + 1).map(String::as_str) == Some("::") {
                if let Some(next) = tokens.get(i + 2).map(|t| t.strip_prefix("r#").unwrap_or(t)) {
                    if next != own_variant && other_variants.contains(&next) {
                        return Err(format!(
                            "{own_stem}.rs must not reference sibling variant `AcpProvider::{next}`"
                        ));
                    }
                }
            }

            i += 1;
        }
        Ok(())
    }

    fn collect_rs_files_recursive(dir: &Path, out: &mut Vec<std::path::PathBuf>) {
        for entry in std::fs::read_dir(dir)
            .expect("providers dir readable")
            .filter_map(Result::ok)
        {
            let path = entry.path();
            if path.is_dir() {
                collect_rs_files_recursive(&path, out);
            } else if path.extension().and_then(|s| s.to_str()) == Some("rs") {
                out.push(path);
            }
        }
    }

    /// Structural isolation guard: fails CI if any provider file imports or references another
    /// provider module or variant, ensuring upstream churn in one CLI can never silently couple
    /// into another provider.
    #[test]
    fn provider_files_never_reference_sibling_providers() {
        let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("src/acp/providers");
        let mut all_files = Vec::new();
        collect_rs_files_recursive(&dir, &mut all_files);
        let provider_files: Vec<_> = all_files
            .into_iter()
            .filter(|p| p != &dir.join("mod.rs"))
            .collect();

        assert_eq!(
            provider_files.len(),
            AcpProvider::ALL.len(),
            "every AcpProvider variant must have exactly one isolated flat file under src/acp/providers/"
        );

        let all_stems: Vec<&str> = AcpProvider::ALL
            .iter()
            .map(|&p| provider_file_stem(p))
            .collect();
        let all_variants: Vec<String> = AcpProvider::ALL
            .iter()
            .map(|&p| format!("{p:?}"))
            .collect();

        for &provider in AcpProvider::ALL {
            let own_stem = provider_file_stem(provider);
            let own_variant = format!("{provider:?}");
            let path = dir.join(format!("{own_stem}.rs"));
            let content = std::fs::read_to_string(&path)
                .unwrap_or_else(|e| panic!("missing provider file {}: {e}", path.display()));
            let sibling_stems: Vec<&str> = all_stems
                .iter()
                .copied()
                .filter(|&s| s != own_stem)
                .collect();
            let other_variants: Vec<&str> = all_variants
                .iter()
                .map(String::as_str)
                .filter(|&v| v != own_variant)
                .collect();
            if let Err(err) = check_provider_source(
                own_stem,
                &own_variant,
                &sibling_stems,
                &other_variants,
                &content,
            ) {
                panic!("{err}");
            }
        }
    }

    #[test]
    fn isolation_checker_catches_evasions_and_ignores_comments_and_strings() {
        let siblings = &["cursor", "grok"];
        let others = &["Cursor", "Grok"];

        // Clean provider referencing itself, comments mentioning siblings, prefix-similar names,
        // unrelated std types (`std::io::Cursor`), and `#[cfg(test)] mod tests { use super::*; }`.
        let clean = r##"
            // Unlike super::cursor or AcpProvider::Grok, this provider is isolated.
            /* Nested /* super::grok */ comment */
            use crate::acp::AcpProvider;
            const DOC: &str = "super::cursor AcpProvider::Grok";
            const RAW: &str = r#"use super::*; AcpProvider::Cursor"#;
            pub fn kind() -> AcpProvider { AcpProvider::Antigravity }
            pub fn grok_like_helper() { let _ = std::io::Cursor::new(&b""[..]); }
            #[cfg(test)]
            mod tests {
                use super::*;
                use super::{kind, grok_like_helper};
                #[test]
                fn t() { let _ = super::kind(); }
            }
        "##;
        assert!(check_provider_source("antigravity", "Antigravity", siblings, others, clean).is_ok());

        // Evasion attempts that MUST be caught (both top-level and inside nested `mod tests`):
        let evasions = [
            "use super::cursor;",
            "use super::r#cursor;",
            "use super::{antigravity, cursor};",
            "use super::*;",
            "use super as P; fn f() { let _ = P::cursor::SPEC; }",
            "use crate::acp::providers as p; fn f() { let _ = p::cursor::SPEC; }",
            "use crate::acp::r#providers::r#cursor;",
            "use crate::acp::AcpProvider::*;",
            "use crate::acp::AcpProvider::{Antigravity, Grok};",
            "use crate::acp::AcpProvider as P; fn f() { let _ = P::Grok; }",
            "type P = crate::acp::AcpProvider; fn f() { let _ = P::Grok; }",
            "fn f() { let _ = r#AcpProvider::r#Grok; }",
            "fn f() { let _ = super :: cursor :: SPEC; }",
            "fn f() { let _ = super :: r#cursor :: SPEC; }",
            "#[path = \"cursor.rs\"] mod sneaky;",
            "#[cfg_attr(all(), path = \"cursor.rs\")] mod sneaky;",
            "include!(\"cursor.rs\");",
            "fn f(r#mod: ()) { use super::cursor; }",
            "#[cfg(test)] mod tests { use super::super::*; }",
            "#[cfg(test)] mod tests { use super::super::cursor; }",
            "#[cfg(test)] mod tests { use super::{kind, super::cursor}; }",
            "#[cfg(test)] mod tests { fn f() { let _ = super::super::cursor::SPEC; } }",
            "#[cfg(test)] mod tests { fn f() { let _ = crate::acp::AcpProvider::Grok; } }",
            "fn f(r#type: ()) { use super::cursor; }",
            "fn f(r#use: ()) { use super::cursor; }",
        ];
        for bad in evasions {
            assert!(
                check_provider_source("antigravity", "Antigravity", siblings, others, bad).is_err(),
                "isolation checker failed to catch evasion: {bad}"
            );
        }
    }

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
