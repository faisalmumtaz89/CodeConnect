//! Provider-agnostic ACP host test suite (`ScriptedAcpAgent`, universal contracts, replay, and
//! strict recursive zero-provider-name architectural guard).

mod contract;
mod replay;
mod scripted_agent;

use std::collections::HashSet;
use std::path::{Path, PathBuf};

use protocol::acp::AcpProvider;

fn collect_non_test_rs_files(dir: &Path, out: &mut Vec<PathBuf>) {
    for entry in std::fs::read_dir(dir)
        .expect("src/acp dir exists")
        .filter_map(Result::ok)
    {
        let path = entry.path();
        if path.is_dir() {
            if path.file_name().and_then(|s| s.to_str()) == Some("tests") {
                continue;
            }
            collect_non_test_rs_files(&path, out);
        } else if path.extension().and_then(|s| s.to_str()) == Some("rs") {
            out.push(path);
        }
    }
}

/// Split an identifier or source text into lowercased sub-words along non-alphanumeric boundaries,
/// underscores, and camelCase transitions (`OpenCodeMode` -> `["open", "code", "mode"]`,
/// `is_antigravity` -> `["is", "antigravity"]`, `AGY_CLI` -> `["agy", "cli"]`).
fn split_subwords(src: &str) -> Vec<String> {
    let mut words = Vec::new();
    let mut cur = String::new();
    let chars: Vec<char> = src.chars().collect();
    for (idx, &ch) in chars.iter().enumerate() {
        if !ch.is_ascii_alphanumeric() {
            if !cur.is_empty() {
                words.push(std::mem::take(&mut cur).to_ascii_lowercase());
            }
            continue;
        }
        let prev = idx.checked_sub(1).map(|i| chars[i]);
        let next = chars.get(idx + 1).copied();
        let camel_boundary = !cur.is_empty()
            && ch.is_ascii_uppercase()
            && (prev.is_some_and(|p| p.is_ascii_lowercase() || p.is_ascii_digit())
                || (prev.is_some_and(|p| p.is_ascii_uppercase())
                    && next.is_some_and(|n| n.is_ascii_lowercase())));
        if camel_boundary {
            words.push(std::mem::take(&mut cur).to_ascii_lowercase());
        }
        cur.push(ch);
    }
    if !cur.is_empty() {
        words.push(cur.to_ascii_lowercase());
    }
    words
}

/// Structural architecture guard: fails CI if ANY non-test file under `cc-agent-host/src/acp/`
/// (recursively) mentions any provider wire/binary/variant name, `gemini`, `AcpProvider`,
/// `providers::`, `#[path`, or `include!`. All provider knowledge must live strictly in
/// `protocol::acp::providers::<name>`.
#[test]
fn host_acp_modules_contain_zero_provider_names_or_coupling() {
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("src/acp");
    let mut files = Vec::new();
    collect_non_test_rs_files(&dir, &mut files);
    assert!(
        files.len() >= 7,
        "expected modular acp/ files, found {}",
        files.len()
    );

    let mut forbidden: HashSet<String> = [
        "antigravity",
        "agy",
        "gemini",
        "opencode",
        "hermes",
        "omp",
        "grok",
        "kimi",
        "cursor",
        "copilot",
        "droid",
        "qwen",
        "devin",
    ]
    .into_iter()
    .map(String::from)
    .collect();

    // Dynamically include every compiled AcpProvider's wire name, binary name, aliases, and variant.
    for &p in AcpProvider::ALL {
        let spec = p.spec();
        forbidden.insert(spec.wire_name.to_ascii_lowercase());
        forbidden.insert(spec.binary_name.to_ascii_lowercase());
        forbidden.insert(format!("{p:?}").to_ascii_lowercase());
        for &alias in spec.binary_aliases {
            forbidden.insert(alias.to_ascii_lowercase());
        }
    }

    for path in files {
        let src = std::fs::read_to_string(&path).expect("read acp module");
        assert!(
            !src.contains("AcpProvider"),
            "{} must not reference AcpProvider directly; consume &AcpSpec only",
            path.display()
        );
        assert!(
            !src.contains("providers::"),
            "{} must not import protocol::acp::providers::*",
            path.display()
        );
        assert!(
            !src.contains("#[path") && !src.contains("#![path") && !src.contains("include!"),
            "{} must not use #[path] or include!",
            path.display()
        );
        let words = split_subwords(&src);
        for word in &words {
            assert!(
                !forbidden.contains(word),
                "{} must remain provider-agnostic, found forbidden provider sub-word `{word}`",
                path.display()
            );
        }
        // Also catch two-word compound forms like `open` + `code` (`OpenCode` / `open_code`).
        for pair in words.windows(2) {
            let joined = format!("{}{}", pair[0], pair[1]);
            assert!(
                !forbidden.contains(&joined),
                "{} must remain provider-agnostic, found forbidden compound provider name `{joined}`",
                path.display()
            );
        }
    }
}
