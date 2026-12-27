//! Fetching one published file over https, as `codeconnect update` and ccd's agent copies do.

use std::path::Path;
use std::process::{Command, Stdio};

/// The `curl` that fetches `url` into `into`, refusing anything that is not plain https, is larger than `max_bytes`,
/// or takes longer than `max_seconds`.
///
/// `-q` first, always: without it curl reads `~/.curlrc`, which can add URLs, attach headers or redirect output, and
/// what gets installed is not something a dotfile gets to redirect. `--proto '=https'` and `--proto-redir` keep
/// every hop on https, so a redirect cannot walk the download down to plaintext.
pub fn command(url: &str, into: &Path, max_bytes: u64, max_seconds: u64) -> Command {
    let mut command = Command::new(crate::system_tool::curl());
    command
        .args([
            "-q",
            "-fsSL",
            "--proto",
            "=https",
            "--proto-redir",
            "=https",
        ])
        .arg("--max-time")
        .arg(max_seconds.to_string())
        .arg("--max-filesize")
        .arg(max_bytes.to_string())
        .arg("-o")
        .arg(into)
        .arg(url)
        .stdin(Stdio::null());
    command
}
