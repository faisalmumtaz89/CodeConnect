//! Short `--usage <claude>` launch for `ccd`'s account facts: spawns `claude`
//! restricted with empty setting sources, sends `initialize` + `get_usage`
//! (`skip_behaviors: true`), prints the filtered `{ available, plan, windows }`
//! JSON line to stdout, and exits.

use std::process::Stdio;

use serde::Serialize;
use serde_json::{json, Number, Value};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::Command;

#[derive(Serialize)]
struct KeptWindow {
    name: &'static str,
    utilization: Number,
    resets_at: i64,
}

#[derive(Serialize)]
struct KeptUsage {
    available: bool,
    plan: Option<String>,
    windows: Vec<KeptWindow>,
}

fn is_leap_year(year: i64) -> bool {
    (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
}

fn days_in_month(year: i64, month: u32) -> u32 {
    match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 => {
            if is_leap_year(year) {
                29
            } else {
                28
            }
        }
        _ => 0,
    }
}

/// Parse an ISO-8601 / RFC-3339 timestamp with optional fractional seconds and
/// `Z` / `±HH:MM` / `±HHMM` offset into Unix milliseconds, matching JS `Date.parse`.
pub fn parse_iso8601_ms(s: &str) -> Option<i64> {
    let bytes = s.as_bytes();
    if bytes.len() < 20 {
        return None;
    }
    if bytes[4] != b'-' || bytes[7] != b'-' || !matches!(bytes[10], b'T' | b't' | b' ') {
        return None;
    }
    if bytes[13] != b':' || bytes[16] != b':' {
        return None;
    }
    let d = |i: usize| -> Option<u32> {
        let b = *bytes.get(i)?;
        b.is_ascii_digit().then_some((b - b'0') as u32)
    };
    let year = (d(0)? * 1000 + d(1)? * 100 + d(2)? * 10 + d(3)?) as i64;
    let month = d(5)? * 10 + d(6)?;
    let day = d(8)? * 10 + d(9)?;
    let hour = d(11)? * 10 + d(12)?;
    let minute = d(14)? * 10 + d(15)?;
    let second = d(17)? * 10 + d(18)?;
    if !(1..=12).contains(&month)
        || day < 1
        || day > days_in_month(year, month)
        || hour > 23
        || minute > 59
        || second > 60
    {
        return None;
    }
    let second = second.min(59);

    let mut idx = 19usize;
    let mut millis: i64 = 0;
    if bytes.get(idx) == Some(&b'.') {
        idx += 1;
        let frac_start = idx;
        let mut digits = [0u32; 3];
        let mut count = 0usize;
        while idx < bytes.len() && bytes[idx].is_ascii_digit() {
            if count < 3 {
                digits[count] = (bytes[idx] - b'0') as u32;
            }
            count += 1;
            idx += 1;
        }
        if idx == frac_start {
            return None;
        }
        millis = (digits[0] * 100 + digits[1] * 10 + digits[2]) as i64;
    }

    let offset_ms: i64 = match bytes.get(idx).copied() {
        Some(b'Z' | b'z') => {
            if idx + 1 != bytes.len() {
                return None;
            }
            0
        }
        Some(sign @ (b'+' | b'-')) => {
            idx += 1;
            let oh = d(idx)? * 10 + d(idx + 1)?;
            idx += 2;
            if bytes.get(idx) == Some(&b':') {
                idx += 1;
            }
            let om = d(idx)? * 10 + d(idx + 1)?;
            idx += 2;
            if idx != bytes.len() || oh > 23 || om > 59 {
                return None;
            }
            let total = ((oh as i64) * 3600 + (om as i64) * 60) * 1000;
            if sign == b'+' {
                total
            } else {
                -total
            }
        }
        _ => return None,
    };

    Some(
        protocol::time::unix_ms_from_civil(year, month, day, hour, minute, second) + millis
            - offset_ms,
    )
}

fn kept_usage(answer: &Value) -> KeptUsage {
    let available = answer
        .get("rate_limits_available")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let plan = answer
        .get("subscription_type")
        .and_then(Value::as_str)
        .map(str::to_string);
    let mut windows = Vec::new();
    if let Some(limits) = answer.get("rate_limits").and_then(Value::as_object) {
        for name in ["five_hour", "seven_day"] {
            let Some(win) = limits.get(name).and_then(Value::as_object) else {
                continue;
            };
            let Some(util) = win.get("utilization").and_then(Value::as_number) else {
                continue;
            };
            let Some(resets_ms) = win
                .get("resets_at")
                .and_then(Value::as_str)
                .and_then(parse_iso8601_ms)
            else {
                continue;
            };
            windows.push(KeptWindow {
                name,
                utilization: util.clone(),
                resets_at: resets_ms.div_euclid(1000),
            });
        }
    }
    KeptUsage {
        available,
        plan,
        windows,
    }
}

/// The Claude Agent SDK wire level this host implements (the version of `@anthropic-ai/claude-agent-sdk` whose
/// stream-json and control requests it speaks), told to claude as `CLAUDE_AGENT_SDK_VERSION`, as the SDK tells it.
/// It moves when the wire this host speaks moves.
const SDK_WIRE_VERSION: &str = "0.3.322";

/// claude's environment as the SDK gives it: its entrypoint and wire version unless already set, the SDK's
/// session-state flag unless any casing of it is set, and no NODE_OPTIONS or DEBUG (DEBUG only for the SDK's own
/// debug switch).
pub fn configure_claude_env(cmd: &mut Command) {
    let set = |name: &str| std::env::var_os(name).is_some_and(|v| !v.is_empty());
    if !set("CLAUDE_CODE_ENTRYPOINT") {
        cmd.env("CLAUDE_CODE_ENTRYPOINT", "sdk-ts");
    }
    if !set("CLAUDE_AGENT_SDK_VERSION") {
        cmd.env("CLAUDE_AGENT_SDK_VERSION", SDK_WIRE_VERSION);
    }
    let reads_state = "CLAUDE_CODE_SDK_READS_SESSION_STATE";
    if !std::env::vars_os().any(|(k, _)| k.to_string_lossy().eq_ignore_ascii_case(reads_state)) {
        cmd.env(reads_state, "1");
    }
    cmd.env_remove("NODE_OPTIONS");
    let debug_sdk = std::env::var("DEBUG_CLAUDE_AGENT_SDK")
        .ok()
        .is_some_and(|v| v == "1" || v.eq_ignore_ascii_case("true"));
    if debug_sdk {
        cmd.env("DEBUG", "1");
    } else {
        cmd.env_remove("DEBUG");
    }
}

async fn read_control_response(
    reader: &mut BufReader<tokio::process::ChildStdout>,
    request_id: &str,
) -> Result<Value, String> {
    let mut raw = Vec::new();
    loop {
        raw.clear();
        let n = reader
            .read_until(b'\n', &mut raw)
            .await
            .map_err(|err| format!("reading claude stdout: {err}"))?;
        if n == 0 {
            return Err(format!("claude exited before answering {request_id}"));
        }
        let mut slice = raw.as_slice();
        if slice.ends_with(b"\n") {
            slice = &slice[..slice.len() - 1];
        }
        if slice.ends_with(b"\r") {
            slice = &slice[..slice.len() - 1];
        }
        if slice.is_empty() {
            continue;
        }
        let Ok(line) = std::str::from_utf8(slice) else {
            continue;
        };
        let Ok(val) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        if val.get("type").and_then(Value::as_str) != Some("control_response") {
            continue;
        }
        let Some(resp) = val.get("response").and_then(Value::as_object) else {
            continue;
        };
        if resp.get("request_id").and_then(Value::as_str) != Some(request_id) {
            continue;
        }
        if resp.get("subtype").and_then(Value::as_str) == Some("success") {
            return Ok(resp.get("response").cloned().unwrap_or(Value::Null));
        }
        let detail = resp
            .get("error")
            .and_then(Value::as_str)
            .unwrap_or("control request failed");
        return Err(detail.to_string());
    }
}

const EXIT_WAIT: std::time::Duration = std::time::Duration::from_secs(3);

async fn end_claude(
    child: &mut tokio::process::Child,
    stdin: tokio::process::ChildStdin,
    reader: &mut BufReader<tokio::process::ChildStdout>,
    wait: std::time::Duration,
) {
    drop(stdin);
    let drain = async {
        let _ = tokio::io::copy(reader, &mut tokio::io::sink()).await;
        std::future::pending::<()>().await
    };
    if tokio::time::timeout(wait, async {
        tokio::select! {
            _ = child.wait() => {}
            _ = drain => {}
        }
    })
    .await
    .is_err()
    {
        let _ = child.kill().await;
        let _ = child.wait().await;
    }
}

pub async fn print_usage(claude_path: &str) -> Result<(), String> {
    let mut cmd = Command::new(claude_path);
    cmd.args([
        "--output-format",
        "stream-json",
        "--verbose",
        "--input-format",
        "stream-json",
        "--setting-sources=",
        "--restricted",
    ])
    .stdin(Stdio::piped())
    .stdout(Stdio::piped())
    .stderr(Stdio::inherit())
    .kill_on_drop(true);
    configure_claude_env(&mut cmd);

    let mut child = cmd
        .spawn()
        .map_err(|err| format!("Failed to spawn {claude_path}: {err}"))?;
    let mut stdin = child.stdin.take().ok_or("missing claude stdin")?;
    let stdout = child.stdout.take().ok_or("missing claude stdout")?;
    let mut reader = BufReader::new(stdout);

    let init_req = format!(
        "{}\n",
        json!({
            "type": "control_request",
            "request_id": "req_1",
            "request": { "subtype": "initialize" }
        })
    );
    stdin
        .write_all(init_req.as_bytes())
        .await
        .map_err(|err| format!("writing initialize: {err}"))?;
    stdin
        .flush()
        .await
        .map_err(|err| format!("flushing initialize: {err}"))?;
    let _ = read_control_response(&mut reader, "req_1").await?;

    let usage_req = format!(
        "{}\n",
        json!({
            "type": "control_request",
            "request_id": "req_2",
            "request": { "subtype": "get_usage", "skip_behaviors": true }
        })
    );
    stdin
        .write_all(usage_req.as_bytes())
        .await
        .map_err(|err| format!("writing get_usage: {err}"))?;
    stdin
        .flush()
        .await
        .map_err(|err| format!("flushing get_usage: {err}"))?;
    let answer = read_control_response(&mut reader, "req_2").await?;

    let kept = kept_usage(&answer);
    let out = serde_json::to_string(&kept).map_err(|err| format!("serializing usage: {err}"))?;
    {
        use std::io::Write;
        let mut stdout = std::io::stdout().lock();
        writeln!(stdout, "{out}").map_err(|err| format!("writing usage: {err}"))?;
    }

    end_claude(&mut child, stdin, &mut reader, EXIT_WAIT).await;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_iso8601_handles_utc_offsets_fractions_and_rejects_invalid_dates() {
        assert_eq!(parse_iso8601_ms("1970-01-01T00:00:00Z"), Some(0));
        assert_eq!(
            parse_iso8601_ms("2026-04-15T12:30:00.5Z"),
            Some(parse_iso8601_ms("2026-04-15T12:30:00.500Z").unwrap())
        );
        assert_eq!(
            parse_iso8601_ms("2026-04-15T14:30:00+02:00"),
            parse_iso8601_ms("2026-04-15T12:30:00Z")
        );
        assert_eq!(
            parse_iso8601_ms("2026-04-15T07:30:00-0500"),
            parse_iso8601_ms("2026-04-15T12:30:00Z")
        );
        assert!(parse_iso8601_ms("2024-02-29T00:00:00Z").is_some());
        assert_eq!(parse_iso8601_ms("2026-02-29T00:00:00Z"), None);
        assert_eq!(parse_iso8601_ms("2026-04-31T00:00:00Z"), None);
        assert_eq!(parse_iso8601_ms("not-a-date"), None);
    }

    #[test]
    fn kept_usage_keeps_only_plan_wide_windows_and_strips_extra_fields() {
        let answer = json!({
            "rate_limits_available": true,
            "subscription_type": "max",
            "organization_id": "secret-org",
            "rate_limits": {
                "five_hour": { "utilization": 42.5, "resets_at": "2026-04-15T12:00:00Z" },
                "seven_day": { "utilization": 10, "resets_at": "bad" },
                "seven_day_sonnet": { "utilization": 99, "resets_at": "2026-04-15T12:00:00Z" }
            }
        });
        let kept = serde_json::to_value(kept_usage(&answer)).unwrap();
        assert_eq!(kept["available"], true);
        assert_eq!(kept["plan"], "max");
        assert!(kept.get("organization_id").is_none());
        let windows = kept["windows"].as_array().unwrap();
        assert_eq!(windows.len(), 1);
        assert_eq!(windows[0]["name"], "five_hour");
        assert_eq!(windows[0]["utilization"], 42.5);
    }

    #[tokio::test]
    async fn print_usage_waits_for_claude_to_finish_after_closing_stdin() {
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!(
            "cc-usage-exit-{}-{}",
            std::process::id(),
            protocol::uid::new().unwrap()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let lock = dir.join(".claude.json.lock");
        let script = dir.join("fake-claude");
        let body = format!(
            "#!/bin/sh\n\
             IFS= read -r _init || exit 1\n\
             printf '%s\\n' '{{\"type\":\"control_response\",\"response\":{{\"subtype\":\"success\",\"request_id\":\"req_1\",\"response\":{{}}}}}}'\n\
             IFS= read -r _usage || exit 1\n\
             mkdir \"{lock}\"\n\
             printf '%s\\n' '{{\"type\":\"control_response\",\"response\":{{\"subtype\":\"success\",\"request_id\":\"req_2\",\"response\":{{\"rate_limits_available\":true,\"subscription_type\":\"max\",\"rate_limits\":{{\"seven_day\":{{\"utilization\":12,\"resets_at\":\"2026-12-14T00:00:00Z\"}}}}}}}}}}'\n\
             cat >/dev/null\n\
             sleep 0.05\n\
             rmdir \"{lock}\"\n",
            lock = lock.display()
        );
        std::fs::write(&script, body).unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();

        print_usage(script.to_str().unwrap()).await.unwrap();
        let lock_left = lock.exists();
        let _ = std::fs::remove_dir_all(&dir);
        assert!(
            !lock_left,
            "print_usage killed claude before it released .claude.json.lock on stdin EOF"
        );
    }

    #[tokio::test]
    async fn end_claude_kills_after_wait_expires() {
        let mut child = Command::new("/bin/sh")
            .args(["-c", "sleep 30"])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let stdin = child.stdin.take().unwrap();
        let mut reader = BufReader::new(child.stdout.take().unwrap());
        end_claude(
            &mut child,
            stdin,
            &mut reader,
            std::time::Duration::from_millis(100),
        )
        .await;
        assert!(child.try_wait().unwrap().is_some());
    }
}
