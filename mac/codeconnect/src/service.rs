//! `codeconnect daemon install | uninstall | status | restart` — the LaunchAgent
//! on macOS, a systemd user unit on Linux.
//!
//! ## Why launchd at all
//!
//! `ccd` is deliberately not the agents' parent, so losing it costs a reconnect
//! and nothing else. That is exactly what makes automatic restart worth having:
//! there is no downside to being restarted, and every minute the daemon is dead
//! is a minute the phone is blind. launchd is the only thing on macOS that will
//! restart it after a crash, a logout or a reboot without a login item, a shell
//! and a `nohup`.
//!
//! ## The three things that cost real debugging time
//!
//! 1. **launchd hands a process no shell PATH.** Not a short one — none. Every
//!    external binary is therefore resolved to an absolute path *at install
//!    time* and written into the plist's `EnvironmentVariables`, and the daemon
//!    additionally resolves `git` and `tailscale` from candidate lists
//!    in code. Belt and braces, because the two failures look identical from
//!    the outside (a daemon that starts and then quietly cannot do anything).
//! 2. **A plist naming a relative program silently never runs.** The binary path
//!    is resolved and *checked* here, before the job is bootstrapped, so a typo
//!    is an error at the terminal rather than a job that flaps forever.
//! 3. **launchd holds the log files open.** Rotating by rename would leave it
//!    writing to an unlinked inode, so the daemon truncates in place instead
//!    (see `ccd::logrotate`) and the paths are shared through `protocol` so the
//!    plist and the rotator can never point at different files.
//!
//! ## Linux
//!
//! The same commands manage a systemd user unit, `com.codeconnect.ccd.service`,
//! which does what the LaunchAgent does: it restarts ccd after a crash and not
//! after a clean exit, gives it an absolute program and `PATH`, and appends to the
//! same two log files. Stopping it ends ccd alone (`KillMode=process`), as
//! launchd ends only the job's own process group, so the helpers ccd starts to
//! outlive it are left running; `uninstall` first asks ccd to end each run it started
//! whose host still runs, a Claude run's agent host or a Codex run's app-server, on both.
//! The unit sets `CODECONNECT_SERVICE` to the label, which is how ccd knows this unit
//! runs it.

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use anyhow::{bail, Context, Result};
use protocol::ipc::{ClientFrame, DaemonFrame, DaemonInfo};

/// What the daemon's definition is called, and the kind of thing that runs it,
/// in the words the operator sees.
#[cfg(target_os = "macos")]
const SERVICE: &str = "LaunchAgent";
#[cfg(target_os = "macos")]
const JOB: &str = "launchd job";
#[cfg(target_os = "macos")]
const DEFINITION: &str = "plist";
#[cfg(target_os = "macos")]
const UNLOAD: &str = "`launchctl bootout`";
#[cfg(target_os = "macos")]
const AGAIN: &str = "at login";
#[cfg(target_os = "macos")]
const KICKED: &str = "kickstart returned";
#[cfg(target_os = "macos")]
const DEFINITION_ROW: &str = "plist    ";
#[cfg(target_os = "macos")]
const MANAGER_ROW: &str = "launchd  ";
#[cfg(target_os = "linux")]
const SERVICE: &str = "systemd user unit";
#[cfg(target_os = "linux")]
const JOB: &str = "systemd unit";
#[cfg(target_os = "linux")]
const DEFINITION: &str = "unit";
#[cfg(target_os = "linux")]
const UNLOAD: &str = "`systemctl --user disable --now`";
#[cfg(target_os = "linux")]
const AGAIN: &str = "at boot";
#[cfg(target_os = "linux")]
const KICKED: &str = "the restart returned";
#[cfg(target_os = "linux")]
const DEFINITION_ROW: &str = "unit     ";
#[cfg(target_os = "linux")]
const MANAGER_ROW: &str = "systemd  ";

/// How long to wait for the daemon to answer its socket after a bootstrap or a
/// takeover. Generous: a cold start opens SQLite and may shell out to
/// `tailscale cert`.
const READY_TIMEOUT: Duration = Duration::from_secs(15);

/// launchd will not restart a job more often than this. Five seconds is the
/// documented minimum that still stops a crash-looping job from spinning a core;
/// below it launchd applies its own floor anyway.
const THROTTLE_INTERVAL_SECS: u32 = 5;

pub fn command(args: &[String]) -> Result<()> {
    if let Some(refusal) = protocol::test_label_refusal() {
        bail!("{refusal}");
    }
    match args.first().map(String::as_str) {
        Some("install") => install(&args[1..]),
        Some("uninstall") => crate::no_arguments(&args[1..], "codeconnect daemon uninstall")
            .and_then(|()| uninstall()),
        Some("status") => {
            crate::no_arguments(&args[1..], "codeconnect daemon status").and_then(|()| status())
        }
        #[cfg(target_os = "macos")]
        Some("folders") => {
            crate::no_arguments(&args[1..], "codeconnect daemon folders").and_then(|()| folders())
        }
        Some("restart") => {
            crate::no_arguments(&args[1..], "codeconnect daemon restart").and_then(|()| {
                let info = restart()?;
                println!(
                    "the daemon restarted (pid {}, version {})",
                    info.pid, info.version
                );
                Ok(())
            })
        }
        Some(other) => {
            usage();
            bail!("unknown daemon command {other:?}")
        }
        None => {
            usage();
            Ok(())
        }
    }
}

#[cfg(target_os = "macos")]
fn usage() {
    eprintln!(
        "\
codeconnect daemon — the ccd LaunchAgent

  codeconnect daemon install [--no-takeover]   write the LaunchAgent and start it
  codeconnect daemon status                    plist, launchd job and live daemon
  codeconnect daemon restart                   restart the managed daemon
  codeconnect daemon folders                   let it open Desktop, Documents, Downloads
  codeconnect daemon uninstall                 end its runs, stop it and remove the LaunchAgent

Installing stops whatever ccd is running — its own job included, because the
plist cannot be replaced under a live one. Sessions survive it: their agent
hosts keep running and the new daemon attaches to them again. `--no-takeover`
refuses instead of stopping anything; to pick up new binaries without rewriting
the plist, use
`codeconnect daemon restart`."
    );
}

#[cfg(target_os = "linux")]
fn usage() {
    eprintln!(
        "\
codeconnect daemon — the ccd systemd user unit

  codeconnect daemon install [--no-takeover]   write the unit and start it
  codeconnect daemon status                    unit, its state and live daemon
  codeconnect daemon restart                   restart the managed daemon
  codeconnect daemon uninstall                 end its runs, stop it and remove the unit

Installing stops whatever ccd is running — its own unit's included, so the new
definition is the one that runs. Sessions survive it: their agent hosts keep
running and the new daemon attaches to them again. `--no-takeover` refuses
instead of stopping anything; to pick up new binaries without rewriting the
unit, use
`codeconnect daemon restart`."
    );
}

// ------------------------------------------------------------------ commands

fn install(args: &[String]) -> Result<()> {
    let mut takeover = true;
    for arg in args {
        match arg.as_str() {
            "--no-takeover" => takeover = false,
            other => bail!(
                "unexpected argument {other:?}; usage: codeconnect daemon install [--no-takeover]"
            ),
        }
    }
    // The daemon reads this file as it starts and falls back to its defaults when
    // the file is invalid; the file is named here, to the person who just edited
    // it, not only in the daemon's log.
    protocol::config::Config::load();
    // Asked before anything is stopped or written, so a machine with nothing to
    // run the unit is told so and left exactly as it was.
    #[cfg(target_os = "linux")]
    systemd_ready("Start the daemon yourself instead; nothing restarts it if it stops:")?;
    let ccd = resolve_ccd()?;
    let definition = definition_path();

    // Deal with whatever is already running *before* writing anything, so a
    // refusal leaves the machine exactly as it was.
    //
    // `--no-takeover` applies to *any* running daemon, including one this same
    // LaunchAgent is managing. Installing necessarily stops what is running —
    // the plist cannot be replaced under a live job — so exempting "our own"
    // daemon would make the flag mean something other than what it says on the
    // single most common invocation of the command.
    let running = daemon_info().map(|info| {
        let how = match &info.launchd_label {
            Some(label) if info.is_launchd_managed() => format!("this {SERVICE}, {label}"),
            Some(label) => format!("{JOB} {label}"),
            None => "started by hand".to_string(),
        };
        (info, how)
    });
    if let Some((info, how)) = &running {
        if !takeover {
            bail!(
                "ccd is already running as pid {} ({how}), and installing has to stop \
                 it — the {DEFINITION} cannot be replaced under a live job.\n  \
                 To pick up new binaries without rewriting the {DEFINITION}: `codeconnect daemon restart`.\n  \
                 To go ahead anyway: drop --no-takeover.\n\
                 Sessions survive either way; their agent hosts keep running.",
                info.pid
            );
        }
    }
    // Linger changes the machine too, so it waits until no refusal is left and
    // comes before anything is stopped.
    #[cfg(target_os = "linux")]
    ensure_linger()?;
    if let Some((info, how)) = running {
        if info.is_launchd_managed() {
            println!(
                "stopping the running ccd (pid {}) to reinstall over it",
                info.pid
            );
        } else {
            println!("taking over from ccd pid {} ({how})", info.pid);
            stop_daemon(info.pid)?;
        }
    }

    // An old job must be unloaded before the file under it changes, or launchd
    // keeps running the previous program — and gone before the new one is
    // loaded; `unload_job` returns only once it is.
    unload_job()?;

    #[cfg(target_os = "linux")]
    if !definition.exists() {
        settle_port(&protocol::config_path())?;
    }

    let document = definition_document(&ccd, &path_value());
    write_atomically(&definition, &document)
        .with_context(|| format!("writing {}", definition.display()))?;
    println!("wrote {}", definition.display());

    load_job(&definition)?;

    match wait_for_daemon(READY_TIMEOUT) {
        Some(info) => {
            println!(
                "the daemon is running (pid {}, version {}) and starts again {AGAIN}",
                info.pid, info.version
            );
            if !info.is_launchd_managed() {
                println!(
                    "note: the running daemon does not report our label \
                     ({:?}); it may be an older binary",
                    info.launchd_label
                );
            }
            Ok(())
        }
        None => bail!(
            "the {SERVICE} was installed but ccd did not answer {} within {}s; \
             check {}",
            protocol::socket_path().display(),
            READY_TIMEOUT.as_secs(),
            protocol::daemon_stderr_log().display()
        ),
    }
}

/// How long `daemon uninstall` waits for ccd's answer to [`ClientFrame::StopHostedRuns`],
/// which comes within 20 s, once each run's agent host or app-server has exited.
const STOP_HOSTS_WITHIN: Duration = Duration::from_secs(25);

/// `daemon uninstall`'s first step, before ccd goes: ask the daemon at `socket` to end
/// every run it started whose host still runs, a Claude run's agent host or a Codex run's
/// app-server ([`ClientFrame::StopHostedRuns`]). A host outlives ccd by design, so one left
/// would run on with no daemon. What to tell the person. When ccd cannot be asked, or its
/// answer does not come, the hosts still running among the runs under `root` are named by
/// pid.
fn stop_hosted_runs(socket: &Path, root: &Path) -> String {
    let answer = match crate::daemon::DaemonLink::connect(socket, STOP_HOSTS_WITHIN) {
        Ok(mut link) => link.request(&ClientFrame::StopHostedRuns),
        Err(_) => {
            return format!(
                "ccd is not running, so the runs it started were not stopped{}",
                hosts_running(root)
            )
        }
    };
    match answer {
        Ok(DaemonFrame::HostedRunsStopped { stopped, left }) if left.is_empty() => {
            format!("ended {stopped} run(s)")
        }
        Ok(DaemonFrame::HostedRunsStopped { stopped, left }) => format!(
            "ended {stopped} run(s); still running, pids {}",
            left.iter()
                .map(u32::to_string)
                .collect::<Vec<_>>()
                .join(", ")
        ),
        Ok(other) => format!(
            "could not confirm the runs were stopped (ccd answered {other:?}){}",
            hosts_running(root)
        ),
        Err(err) => format!(
            "could not confirm the runs were stopped ({err:#}){}",
            hosts_running(root)
        ),
    }
}

/// The hosts still running among the runs under `root`, by pid: an agent host by the pid
/// it wrote into its `host.json`, a Codex run's app-server by its leader's pid in `as.pid`,
/// each only while that pid runs the program it should (`cc-agent-host`; `codex`, or the
/// `node` an npm install runs it under). Nothing when there are none, else "; still
/// running, pids …".
fn hosts_running(root: &Path) -> String {
    let runs = || {
        std::fs::read_dir(root.join("runs"))
            .into_iter()
            .flatten()
            .flatten()
    };
    let runs_program = |pid: i32, program: &dyn Fn(&str) -> bool| {
        child_image(pid).is_some_and(|image| {
            image
                .file_name()
                .is_some_and(|name| program(&name.to_string_lossy()))
        })
    };
    let hosts = runs()
        .filter_map(|run| {
            let record = std::fs::read(run.path().join("host.json")).ok()?;
            serde_json::from_slice::<protocol::host::HostFile>(&record).ok()
        })
        .map(|record| record.host_pid)
        .filter(|pid| runs_program(*pid, &|name| name.starts_with("cc-agent-host")));
    let leaders = runs()
        .filter_map(|run| {
            let text = std::fs::read_to_string(run.path().join("as.pid")).ok()?;
            text.trim().parse::<i32>().ok()
        })
        .filter(|pid| runs_program(*pid, &|name| name.starts_with("codex") || name == "node"));
    let mut pids: Vec<i32> = hosts.chain(leaders).collect();
    pids.sort_unstable();
    if pids.is_empty() {
        String::new()
    } else {
        format!(
            "; still running, pids {}",
            pids.iter()
                .map(i32::to_string)
                .collect::<Vec<_>>()
                .join(", ")
        )
    }
}

/// The child's own image, or `None` if it has no image to report (it is gone).
#[cfg(target_os = "macos")]
pub(crate) fn child_image(pid: i32) -> Option<std::path::PathBuf> {
    let mut buf = vec![0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
    // SAFETY: `buf` is exactly the size this call documents and outlives it.
    let n = unsafe { libc::proc_pidpath(pid, buf.as_mut_ptr().cast(), buf.len() as u32) };
    if n <= 0 {
        return None;
    }
    buf.truncate(n as usize);
    Some(std::path::PathBuf::from(std::ffi::OsString::from(
        String::from_utf8(buf).ok()?,
    )))
}

/// The child's own image, or `None` if it has no image to report: the kernel's
/// `/proc/<pid>/exe` link, which a dead or zombie child no longer has.
#[cfg(target_os = "linux")]
pub(crate) fn child_image(pid: i32) -> Option<std::path::PathBuf> {
    std::fs::read_link(format!("/proc/{pid}/exe")).ok()
}

fn uninstall() -> Result<()> {
    // With no systemd manager there is no unit to remove, and a daemon started by
    // hand is not this command's to stop. A unit file present means a manager this
    // shell cannot reach (`su`, `sudo -u`): removal below says so.
    #[cfg(target_os = "linux")]
    if let Some(reason) = no_systemd().filter(|_| !definition_path().exists()) {
        bail!(
            "this computer has no systemd user manager (`systemctl --user` failed: {reason}), \
             so there is no CodeConnect service to remove; nothing was changed.\n\n  \
             To stop a daemon you started yourself, stop it: `codeconnect daemon status` \
             shows its pid."
        );
    }
    println!(
        "{}",
        stop_hosted_runs(&protocol::socket_path(), &protocol::root_dir())
    );
    let plist = definition_path();
    stop_for_removal(&plist)?;

    match std::fs::remove_file(&plist) {
        Ok(()) => println!("removed {}", plist.display()),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            println!("{} was not installed", plist.display());
        }
        Err(err) => return Err(err).context(format!("removing {}", plist.display())),
    }
    #[cfg(target_os = "linux")]
    {
        systemctl(&["daemon-reload"])?;
        println!(
            "linger stays on for this user: other services may rely on it; \
             `loginctl disable-linger` turns it off"
        );
    }

    // Honest rather than optimistic: a daemon somebody started by hand is not
    // affected by any of the above, and saying "stopped" would be a lie.
    if let Some(info) = daemon_info() {
        println!(
            "note: a ccd is still running (pid {}, {}); it was not started by \
             this {SERVICE}, so it was left alone",
            info.pid,
            info.launchd_label
                .clone()
                .unwrap_or_else(|| "started by hand".into())
        );
    }
    Ok(())
}

/// Stop the job ahead of removing its definition, or refuse to go further.
#[cfg(target_os = "macos")]
fn stop_for_removal(plist: &Path) -> Result<()> {
    let uid = user_id()?;
    let booted = launchctl(&["bootout".into(), service_target(uid)])?;
    if booted.ok {
        println!("stopped {}", protocol::launchd_label());
    } else if booted.stderr.contains("No such process")
        || booted.stderr.contains("not find")
        || booted.stderr.contains("no such")
    {
        println!("{} was not loaded", protocol::launchd_label());
    } else {
        // Stop here rather than delete the plist anyway. An unrecognised
        // failure means the job may well still be loaded, and removing its
        // definition would leave a daemon running that nothing can manage,
        // restart or stop — and no file to point `launchctl` at to find out.
        // Reporting and leaving everything in place is recoverable; that is not.
        bail!(
            "`launchctl bootout` failed ({}): {}\n\
             {} was left in place, because removing it while the job may still be \
             loaded would leave a daemon nothing can manage. Investigate with \
             `launchctl print {}`, then run this again.",
            booted.status,
            booted.stderr.trim(),
            plist.display(),
            service_target(uid),
        );
    }
    Ok(())
}

/// Stop and disable the unit ahead of removing it, or refuse to go further —
/// for the same reason as on macOS: a unit file deleted under a unit that may
/// still be running leaves a daemon nothing can manage.
#[cfg(target_os = "linux")]
fn stop_for_removal(unit: &Path) -> Result<()> {
    let stopped = systemctl(&["disable", "--now", &unit_name()])?;
    if stopped.ok {
        println!("stopped {}", unit_name());
    } else if stopped.stderr.contains("does not exist") || stopped.stderr.contains("not loaded") {
        println!("{} was not loaded", unit_name());
    } else {
        bail!(
            "`systemctl --user disable --now {}` failed ({}): {}\n\
             {} was left in place, because removing it while the unit may still be \
             running would leave a daemon nothing can manage. Investigate with \
             `systemctl --user status {}`, then run this again.",
            unit_name(),
            stopped.status,
            stopped.stderr.trim(),
            unit.display(),
            unit_name(),
        );
    }
    Ok(())
}

fn restart() -> Result<DaemonInfo> {
    // The daemon reads this file as it starts and falls back to its defaults when
    // the file is invalid; the file is named here, to the person who just edited
    // it, not only in the daemon's log.
    protocol::config::Config::load();
    #[cfg(target_os = "linux")]
    systemd_ready(
        "To restart a daemon you started yourself, stop it (`codeconnect daemon status` shows \
         its pid) and start it again:",
    )?;
    if !definition_path().exists() {
        bail!(
            "{} is not installed; run `codeconnect daemon install` first",
            definition_path().display()
        );
    }
    kick_job()?;
    match wait_for_daemon(READY_TIMEOUT) {
        Some(info) => Ok(info),
        None => bail!(
            "{KICKED} but ccd did not answer within {}s; check {}",
            READY_TIMEOUT.as_secs(),
            protocol::daemon_stderr_log().display()
        ),
    }
}

/// Has the daemon read Desktop, Documents and Downloads once, while someone is
/// at this Mac to answer the dialog macOS shows for each it has no answer for.
#[cfg(target_os = "macos")]
fn folders() -> Result<()> {
    use protocol::ipc::FolderOutcome;
    println!(
        "macOS asks once whether CodeConnect's daemon, named \"ccd\", may open your Desktop, \
         Documents and Downloads folders. Your phone lists folders and starts sessions with \
         that permission. Answer each dialog on this Mac's screen."
    );
    let reply = crate::daemon::request_waiting(&ClientFrame::AskFolderAccess)?;
    let DaemonFrame::Folders { folders } = reply else {
        bail!("ccd answered {reply:?} to the folder question");
    };
    for access in &folders {
        let said = match &access.outcome {
            FolderOutcome::Allowed => "allowed".to_string(),
            FolderOutcome::Refused { error } => format!("not allowed ({error})"),
            FolderOutcome::Absent => "no such folder".to_string(),
        };
        println!("  {}: {said}", access.folder);
    }
    println!(
        "To change an answer: System Settings \u{2192} Privacy & Security \u{2192} Files and \
         Folders \u{2192} ccd."
    );
    Ok(())
}

fn status() -> Result<()> {
    let plist = definition_path();
    println!("{DEFINITION_ROW}{}", describe_plist(&plist));

    let job = job_state()?;
    println!("{MANAGER_ROW}{job}");

    match daemon_info() {
        // `endpoint_port == 0` is the probe's marker for "something owns the
        // socket but could not describe itself". Printing `ws://:0 · 0 sessions`
        // for that would be inventing facts about a daemon we never reached.
        Some(info) if info.endpoint_port == 0 => {
            println!(
                "daemon   pid {} · {} — it does not answer `daemon_info`",
                info.pid, info.version
            );
            println!("managed  unknown; `codeconnect daemon install` will take over from it");
        }
        Some(info) => {
            println!(
                "daemon   pid {} · version {} · build {}",
                info.pid,
                info.version,
                info.build_id.as_deref().unwrap_or("unknown")
            );
            println!(
                "         protocol {}.{} · up since {}",
                info.protocol_version, info.protocol_minor, info.started_at
            );
            println!(
                "         {}://{}:{}",
                if info.tls { "wss" } else { "ws" },
                info.endpoint_host,
                info.endpoint_port,
            );
            if let Some(line) = stale_binary_line(&info) {
                println!("{line}");
            }
            println!(
                "managed  {}",
                match &info.launchd_label {
                    Some(label) if info.is_launchd_managed() => format!("yes ({label})"),
                    Some(other) => format!("by a different job ({other})"),
                    None if can_take_over() =>
                        "no — started by hand; `codeconnect daemon install` takes over".to_string(),
                    None => "no — started by hand".to_string(),
                }
            );
        }
        None => println!(
            "daemon   not answering {}",
            protocol::socket_path().display()
        ),
    }
    println!("logs     {}", protocol::logs_dir().display());
    Ok(())
}

// ------------------------------------------------------------------- helpers

/// Whether `codeconnect daemon install` could take over a daemon started by
/// hand: always under launchd, and under systemd only where it has a manager.
#[cfg(target_os = "macos")]
fn can_take_over() -> bool {
    true
}

#[cfg(target_os = "linux")]
fn can_take_over() -> bool {
    no_systemd().is_none()
}

fn describe_plist(path: &Path) -> String {
    match std::fs::metadata(path) {
        Ok(meta) => format!("{} ({} bytes)", path.display(), meta.len()),
        Err(_) => format!("{} (not installed)", path.display()),
    }
}

#[cfg(target_os = "macos")]
/// What launchd thinks of the job, from `launchctl list`.
///
/// `launchctl list` rather than `launchctl print`: its output has been the same
/// plist-ish dict for a decade, whereas `print` is a human-readable dump that
/// has changed shape between macOS releases.
fn job_state() -> Result<String> {
    let result = launchctl(&["list".into(), protocol::launchd_label().into()])?;
    if !result.ok {
        return Ok(format!("{} is not loaded", protocol::launchd_label()));
    }
    let pid = plist_field(&result.stdout, "PID");
    let last_exit = plist_field(&result.stdout, "LastExitStatus");
    Ok(match (pid, last_exit) {
        (Some(pid), _) => format!("loaded, running as pid {pid}"),
        // No PID means launchd is holding it between restarts; the last exit
        // status is the only clue as to why, so it is not swallowed.
        (None, Some(status)) => {
            format!("loaded but not running (last exit status {status})")
        }
        (None, None) => "loaded".to_string(),
    })
}

/// Pull `"Key" = value;` out of `launchctl list` output.
#[cfg(target_os = "macos")]
fn plist_field(text: &str, key: &str) -> Option<String> {
    let needle = format!("\"{key}\" = ");
    let line = text
        .lines()
        .find(|line| line.trim_start().starts_with(&needle))?;
    let value = line
        .trim()
        .strip_prefix(&needle)?
        .trim_end_matches(';')
        .trim();
    Some(value.trim_matches('"').to_string())
}

/// Whether launchd is actually holding this job right now.
///
/// **Asked of launchd, not of the filesystem.** A plist on disk says somebody
/// installed the daemon once; it does not say the job is loaded. An update that
/// restarted on the strength of a stale plist would bootstrap a service the
/// user had deliberately unloaded — enabling something nobody asked for, which
/// is the one thing this product promises never to do.
#[cfg(target_os = "macos")]
pub fn job_is_loaded() -> bool {
    launchctl(&["list".into(), protocol::launchd_label().into()])
        .map(|result| result.ok)
        .unwrap_or(false)
}

/// How the managed daemon comes onto the installed binaries, so the caller says what happened
/// rather than implying a restart that did not occur.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Onto {
    /// It was restarted onto them.
    Restarted,
    /// It restarts itself onto them once no run's shell is open and no session is starting
    /// (`DaemonInfo::restarts_when_idle`): restarting it now would end those.
    WhenIdle,
    /// It already runs them.
    AlreadyOn,
    /// No daemon is loaded in the service manager.
    NoManagedDaemon,
}

/// Bring the managed daemon onto newly installed binaries, if — and only if — its service manager
/// is holding it. One that restarts itself is left to; one already running these files is left
/// alone; an older one, which does neither, is restarted. A daemon somebody started by hand is left
/// alone: it is theirs, and killing it is not an update's
/// business.
pub fn bring_daemon_onto_installed() -> Result<Onto> {
    if !job_is_loaded() {
        return Ok(Onto::NoManagedDaemon);
    }
    if let Some(info) = daemon_info() {
        if info.exe_sha.is_some() && stale_binary_line(&info).is_none() {
            return Ok(Onto::AlreadyOn);
        }
        if info.restarts_when_idle {
            return Ok(Onto::WhenIdle);
        }
    }
    restart()?;
    Ok(Onto::Restarted)
}

#[cfg(target_os = "macos")]
pub fn plist_path() -> PathBuf {
    protocol::home_dir()
        .join("Library/LaunchAgents")
        .join(format!("{}.plist", protocol::launchd_label()))
}

#[cfg(target_os = "macos")]
fn service_target(uid: u32) -> String {
    format!("gui/{uid}/{}", protocol::launchd_label())
}

/// The real user id, asked of the system rather than guessed from `$HOME`.
///
/// `gui/<uid>` is the domain a LaunchAgent lives in; getting it wrong means
/// bootstrapping into somebody else's session, which fails with a permission
/// error that reads like a bug in this program.
#[cfg(target_os = "macos")]
fn user_id() -> Result<u32> {
    let output = Command::new("/usr/bin/id")
        .arg("-u")
        .stdin(Stdio::null())
        .output()
        .context("running /usr/bin/id -u")?;
    String::from_utf8_lossy(&output.stdout)
        .trim()
        .parse()
        .context("parsing the output of /usr/bin/id -u")
}

struct Run {
    ok: bool,
    status: std::process::ExitStatus,
    stdout: String,
    stderr: String,
}

/// Every launchd call goes through here, so a rig build that is not set up for a job of its own
/// (`protocol::test_label_refusal`) makes none.
#[cfg(target_os = "macos")]
fn launchctl(args: &[String]) -> Result<Run> {
    if let Some(refusal) = protocol::test_label_refusal() {
        bail!("{refusal}");
    }
    let output = Command::new("/bin/launchctl")
        .args(args)
        .stdin(Stdio::null())
        .output()
        .context("running /bin/launchctl")?;
    Ok(Run {
        ok: output.status.success(),
        status: output.status,
        stdout: String::from_utf8_lossy(&output.stdout).into_owned(),
        stderr: String::from_utf8_lossy(&output.stderr).into_owned(),
    })
}

#[cfg(target_os = "macos")]
fn definition_path() -> PathBuf {
    plist_path()
}

#[cfg(target_os = "macos")]
fn definition_document(ccd: &Path, path_value: &str) -> String {
    plist_document(ccd, path_value)
}

/// Unload the job ahead of replacing its definition, and return once launchd no
/// longer has it.
///
/// `bootout` returns before launchd has removed the job: that waits for the old
/// daemon to exit, and the daemon drops its socket before it does. A bootstrap
/// in between is refused ("Operation already in progress"), and when the removal
/// then completes nothing is loaded at all. So this waits on launchd itself,
/// which is also after the old daemon has let go of `ccd.lock` and its socket —
/// and waits even when the bootout failed, since that is also what a job still
/// being removed answers.
#[cfg(target_os = "macos")]
fn unload_job() -> Result<()> {
    let target = service_target(user_id()?);
    launchctl(&["bootout".into(), target.clone()])?;
    let deadline = Instant::now() + Duration::from_secs(10);
    while job_is_loaded() {
        if Instant::now() >= deadline {
            bail!(
                "launchd still has {target} 10s after {UNLOAD}; check `launchctl print {target}`"
            );
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    Ok(())
}

#[cfg(target_os = "macos")]
fn load_job(plist: &Path) -> Result<()> {
    let uid = user_id()?;
    // `enable` clears a disable recorded by an earlier `bootout -w`-style flow;
    // it is a no-op otherwise and must precede the bootstrap.
    let _ = launchctl(&["enable".into(), service_target(uid)]);
    let bootstrap = launchctl(&[
        "bootstrap".into(),
        format!("gui/{uid}"),
        plist.to_string_lossy().into_owned(),
    ])?;
    if !bootstrap.ok {
        bail!(
            "launchctl bootstrap failed ({}): {}",
            bootstrap.status,
            bootstrap.stderr.trim()
        );
    }
    Ok(())
}

#[cfg(target_os = "macos")]
fn kick_job() -> Result<()> {
    let result = launchctl(&["kickstart".into(), "-k".into(), service_target(user_id()?)])?;
    if !result.ok {
        bail!(
            "launchctl kickstart failed ({}): {}",
            result.status,
            result.stderr.trim()
        );
    }
    Ok(())
}

#[cfg(target_os = "linux")]
fn unit_name() -> String {
    format!("{}.service", protocol::launchd_label())
}

#[cfg(target_os = "linux")]
fn definition_path() -> PathBuf {
    protocol::home_dir()
        .join(".config/systemd/user")
        .join(unit_name())
}

#[cfg(target_os = "linux")]
fn definition_document(ccd: &Path, path_value: &str) -> String {
    unit_document(ccd, path_value)
}

#[cfg(target_os = "linux")]
fn systemctl(args: &[&str]) -> Result<Run> {
    let output = Command::new("systemctl")
        .arg("--user")
        .args(args)
        .stdin(Stdio::null())
        .output()
        .context("running systemctl --user")?;
    Ok(Run {
        ok: output.status.success(),
        status: output.status,
        stdout: String::from_utf8_lossy(&output.stdout).into_owned(),
        stderr: String::from_utf8_lossy(&output.stderr).into_owned(),
    })
}

/// Why this user has no systemd manager to run the unit — no systemd, or a
/// container without one — or `None` when there is one.
#[cfg(target_os = "linux")]
pub(crate) fn no_systemd() -> Option<String> {
    match systemctl(&["show-environment"]) {
        Ok(run) if run.ok => None,
        Ok(run) => Some(run.stderr.trim().to_string()),
        Err(err) => Some(format!("{err:#}")),
    }
}

/// A computer with no systemd manager gets the reason before anything changes,
/// then `instead` and the line that runs the daemon by hand.
#[cfg(target_os = "linux")]
fn systemd_ready(instead: &str) -> Result<()> {
    let Some(reason) = no_systemd() else {
        return Ok(());
    };
    bail!(
        "this computer has no systemd user manager for CodeConnect's daemon to run \
         under (`systemctl --user` failed: {reason}); nothing was changed.\n\n  \
         {instead}\n\n    {}",
        hand_run_line()
    )
}

/// The one line that runs the daemon without a service manager, appending to
/// the log files the unit would. Nothing restarts a daemon started this way.
#[cfg(target_os = "linux")]
pub(crate) fn hand_run_line() -> String {
    let ccd = resolve_ccd().unwrap_or_else(|_| protocol::root_dir().join("bin/ccd"));
    let word = |path: &Path| format!("'{}'", path.to_string_lossy().replace('\'', r"'\''"));
    format!(
        "mkdir -p {} && nohup {} >>{} 2>>{} </dev/null &",
        word(&protocol::logs_dir()),
        word(&ccd),
        word(&protocol::daemon_stdout_log()),
        word(&protocol::daemon_stderr_log())
    )
}

/// Keep this user's systemd manager running at boot and after logout — which
/// systemd calls linger — so the daemon does too. Without it the unit stops with
/// the user's last session and does not start at boot. Asked for only when it is
/// off; turning it on for oneself needs polkit's leave, and a refusal is reported
/// with the command that does it, before anything else has changed.
#[cfg(target_os = "linux")]
fn ensure_linger() -> Result<()> {
    let uid = unsafe { libc::getuid() }.to_string();
    let lingering = Command::new("loginctl")
        .args(["show-user", &uid, "-p", "Linger", "--value"])
        .stdin(Stdio::null())
        .output()
        .is_ok_and(|out| String::from_utf8_lossy(&out.stdout).trim() == "yes");
    if lingering {
        return Ok(());
    }
    let enabled = Command::new("loginctl")
        .arg("enable-linger")
        .stdin(Stdio::null())
        .output()
        .context("running loginctl enable-linger")?;
    if !enabled.status.success() {
        bail!(
            "the daemon has to keep running when you are logged out, which systemd calls \
             linger, and turning it on was refused (`loginctl enable-linger`: {}). Run \
             `sudo loginctl enable-linger {uid}`, then install again; nothing was changed.",
            String::from_utf8_lossy(&enabled.stderr).trim()
        );
    }
    println!("turned on linger, so the daemon starts at boot and outlives your logins");
    Ok(())
}

/// A first install's port. When another program listens on the one CodeConnect uses everywhere, ccd would end at every
/// start, so the next free one is kept in `config` as `ws_port`, where it stays the same for the devices paired with it.
/// A `config` that names a port, or that cannot be read, is left as it is.
#[cfg(target_os = "linux")]
fn settle_port(config: &Path) -> Result<()> {
    let mut settings = match std::fs::read_to_string(config) {
        Ok(text) => match serde_json::from_str(&text) {
            Ok(serde_json::Value::Object(settings)) => settings,
            _ => return Ok(()),
        },
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => serde_json::Map::new(),
        Err(_) => return Ok(()),
    };
    let usual = protocol::config::Config::default().ws_port;
    if settings.contains_key("ws_port") || !port_taken(usual) {
        return Ok(());
    }
    let Some(port) = (usual + 1..usual + 100).find(|port| !port_taken(*port)) else {
        return Ok(());
    };
    settings.insert("ws_port".into(), port.into());
    write_atomically(config, &serde_json::to_string_pretty(&settings)?)
        .with_context(|| format!("writing {}", config.display()))?;
    println!(
        "another program on this computer listens on port {usual}, so CodeConnect uses {port} \
         (`ws_port` in {})",
        config.display()
    );
    Ok(())
}

/// Whether a program listens on `port`, on any of this computer's addresses.
#[cfg(target_os = "linux")]
fn port_taken(port: u16) -> bool {
    std::net::TcpListener::bind((std::net::Ipv4Addr::UNSPECIFIED, port))
        .is_err_and(|err| err.kind() == std::io::ErrorKind::AddrInUse)
}

/// Stop and disable the unit ahead of replacing it. `--now` waits for the stop,
/// and the socket is waited on after it: the new daemon refuses to start while
/// the old one still holds `ccd.lock`.
#[cfg(target_os = "linux")]
fn unload_job() -> Result<()> {
    let was_active = job_is_loaded();
    systemctl(&["disable", "--now", &unit_name()])?;
    if was_active {
        wait_for_daemon_to_stop(Duration::from_secs(10)).context(format!(
            "the previous daemon did not release its socket after {UNLOAD}"
        ))?;
    }
    Ok(())
}

/// Enable and start the unit just written. The logs directory is made first:
/// systemd opens the two log files before ccd runs, and does not create their
/// directory.
#[cfg(target_os = "linux")]
fn load_job(_unit: &Path) -> Result<()> {
    protocol::fsperm::private_dir(&protocol::logs_dir())
        .with_context(|| format!("creating {}", protocol::logs_dir().display()))?;
    for args in [vec!["daemon-reload"], vec!["enable", "--now", &unit_name()]] {
        let run = systemctl(&args)?;
        if !run.ok {
            bail!(
                "`systemctl --user {}` failed ({}): {}",
                args.join(" "),
                run.status,
                run.stderr.trim()
            );
        }
    }
    Ok(())
}

#[cfg(target_os = "linux")]
fn kick_job() -> Result<()> {
    let run = systemctl(&["restart", &unit_name()])?;
    if !run.ok {
        bail!(
            "`systemctl --user restart {}` failed ({}): {}",
            unit_name(),
            run.status,
            run.stderr.trim()
        );
    }
    Ok(())
}

/// Whether the unit is running now, or waiting to restart after a crash, as a
/// launchd job between restarts is still loaded — not whether it is enabled. An
/// update restarts what is running and nothing else: a unit somebody stopped
/// stays stopped, and a running one that was never enabled still gets the new
/// binaries.
#[cfg(target_os = "linux")]
pub fn job_is_loaded() -> bool {
    systemctl(&["show", &unit_name(), "-p", "ActiveState", "--value"])
        .is_ok_and(|run| matches!(run.stdout.trim(), "active" | "activating" | "reloading"))
}

/// What systemd thinks of the unit, from `systemctl --user show`.
#[cfg(target_os = "linux")]
fn job_state() -> Result<String> {
    if let Some(reason) = no_systemd() {
        return Ok(format!(
            "none — no systemd user manager on this computer (`systemctl --user`: {reason})"
        ));
    }
    let run = systemctl(&[
        "show",
        &unit_name(),
        "-p",
        "LoadState,UnitFileState,ActiveState,SubState,MainPID,ExecMainStatus",
    ])?;
    Ok(describe_unit_state(&run.stdout))
}

#[cfg(target_os = "linux")]
fn describe_unit_state(show: &str) -> String {
    let field = |key: &str| {
        show.lines()
            .find_map(|line| line.strip_prefix(key)?.strip_prefix('='))
            .unwrap_or("")
    };
    if field("LoadState") == "not-found" || field("LoadState").is_empty() {
        return format!("{} is not installed", unit_name());
    }
    let mut state = format!(
        "{}, {} ({})",
        field("UnitFileState"),
        field("ActiveState"),
        field("SubState")
    );
    match field("MainPID") {
        "" | "0" => {
            if !field("ExecMainStatus").is_empty() {
                state.push_str(&format!(", last exit status {}", field("ExecMainStatus")));
            }
        }
        pid => state.push_str(&format!(", running as pid {pid}")),
    }
    state
}

/// The installed `ccd`, as an absolute path that exists.
///
/// The installed prefix wins over the one next to this binary: `codeconnect daemon
/// install` run out of a cargo target directory should still point launchd at
/// the *installed* daemon, or the job would break the next time the target
/// directory is cleaned.
fn resolve_ccd() -> Result<PathBuf> {
    let mut candidates = Vec::new();
    if let Some(explicit) = std::env::var_os("CODECONNECT_CCD_BIN") {
        candidates.push(PathBuf::from(explicit));
    }
    candidates.push(protocol::root_dir().join("bin/ccd"));
    if let Ok(current) = std::env::current_exe() {
        if let Some(dir) = current.parent() {
            candidates.push(dir.join("ccd"));
        }
    }
    for candidate in candidates {
        if !candidate.is_file() {
            continue;
        }
        let absolute = candidate.canonicalize().unwrap_or(candidate);
        if !protocol::claude_bin::is_executable_file(&absolute) {
            continue;
        }
        return Ok(absolute);
    }
    bail!(
        "could not find an executable ccd; run ./install.sh first (looked in {} \
         and next to this binary)",
        protocol::root_dir().join("bin").display()
    )
}

/// The `PATH` launchd will hand the daemon.
///
/// Built from where the tools actually are on *this* machine rather than from a
/// fixed list, because that is the whole point of resolving at install time: a
/// Homebrew prefix, a volume-mounted toolchain or a `~/.local/bin` install are
/// all invisible to launchd otherwise.
fn path_value() -> String {
    let mut dirs: Vec<PathBuf> = vec![protocol::root_dir().join("bin")];
    for tool in ["git", "tailscale", "claude", "sh"] {
        if let Some(found) = locate(tool) {
            if let Some(dir) = found.parent() {
                dirs.push(dir.to_path_buf());
            }
        }
    }
    for fallback in [
        "/usr/local/bin",
        "/opt/homebrew/bin",
        "/usr/bin",
        "/bin",
        "/usr/sbin",
        "/sbin",
    ] {
        dirs.push(PathBuf::from(fallback));
    }
    let nixos = Path::new(protocol::system_tool::NIXOS);
    if nixos.is_dir() {
        dirs.push(nixos.to_path_buf());
    }

    let mut seen = BTreeSet::new();
    dirs.into_iter()
        .filter(|dir| seen.insert(dir.clone()))
        .map(|dir| dir.to_string_lossy().into_owned())
        .collect::<Vec<_>>()
        .join(":")
}

/// Where a tool is, checking the usual install prefixes before `PATH`.
///
/// `PATH` is consulted last on purpose: this runs in the operator's shell, which
/// may have a `PATH` entry that launchd will never see, so a hit from a known
/// absolute location is the more durable answer.
fn locate(tool: &str) -> Option<PathBuf> {
    let home = protocol::home_dir();
    let candidates = [
        home.join(".local/bin").join(tool),
        home.join(".claude/local").join(tool),
        PathBuf::from("/opt/homebrew/bin").join(tool),
        PathBuf::from("/usr/local/bin").join(tool),
        PathBuf::from("/usr/bin").join(tool),
        PathBuf::from("/bin").join(tool),
        PathBuf::from("/Applications/Tailscale.app/Contents/MacOS").join(tool),
    ];
    candidates
        .into_iter()
        .find(|candidate| candidate.is_file())
        .or_else(|| protocol::claude_bin::search_path(tool))
}

/// The staleness line for `daemon status`, or `None` while the running
/// daemon and the file on disk agree (or an older daemon has nothing to
/// compare). The one sentence that would have named both silent stale
/// deploys this line exists because of.
fn stale_binary_line(info: &DaemonInfo) -> Option<String> {
    let (path, running_sha) = (info.exe_path.as_deref()?, info.exe_sha.as_deref()?);
    let on_disk = protocol::hash::sha256_file_hex(std::path::Path::new(path)).ok()?;
    (on_disk != running_sha).then(|| {
        format!(
            "         STALE: the binary at {path} has changed since this daemon \
             started — `codeconnect daemon restart` picks it up"
        )
    })
}

/// Ask the running daemon who it is. `None` means nothing is answering.
fn daemon_info() -> Option<DaemonInfo> {
    match crate::daemon::request(&ClientFrame::DaemonInfo) {
        Ok(DaemonFrame::Daemon(info)) => Some(info),
        // A daemon too old to know the frame answers with an error rather than
        // silence, and that is still proof that something owns the socket.
        Ok(_) | Err(_) => legacy_daemon_probe(),
    }
}

/// Is *something* holding the socket, even if it cannot describe itself?
///
/// A daemon predating `daemon_info` does not answer the frame, and treating that
/// as "no daemon" would bootstrap a second one straight into a socket conflict —
/// which is precisely the upgrade path every existing installation takes exactly
/// once. The pid comes from `lsof`, which answers the same question the frame
/// would have ("who owns this socket?") from the outside.
fn legacy_daemon_probe() -> Option<DaemonInfo> {
    std::os::unix::net::UnixStream::connect(protocol::socket_path()).ok()?;
    Some(DaemonInfo {
        pid: socket_owner().unwrap_or(0),
        version: "unknown (predates `codeconnect daemon`)".into(),
        protocol_version: 0,
        protocol_minor: 0,
        started_at: String::new(),
        launchd_label: None,
        endpoint_host: String::new(),
        bind_ip: None,
        exe_path: None,
        exe_sha: None,
        build_id: None,
        endpoint_port: 0,
        tls: false,
        restarts_when_idle: false,
    })
}

/// The pid holding the daemon socket open, per `lsof`.
///
/// Ambiguity is `None`, not a guess: this pid is about to be sent a signal, and
/// signalling the wrong process is not a recoverable mistake. A caller that gets
/// `None` tells the operator to stop the daemon by hand instead.
fn socket_owner() -> Option<u32> {
    let output = Command::new("/usr/sbin/lsof")
        .arg("-t")
        .arg(protocol::socket_path())
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    let pids: Vec<u32> = String::from_utf8_lossy(&output.stdout)
        .lines()
        .filter_map(|line| line.trim().parse().ok())
        .collect();
    match pids.as_slice() {
        [pid] => Some(*pid),
        _ => None,
    }
}

fn wait_for_daemon(timeout: Duration) -> Option<DaemonInfo> {
    let deadline = Instant::now() + timeout;
    loop {
        if let Some(info) = daemon_info() {
            return Some(info);
        }
        if Instant::now() >= deadline {
            return None;
        }
        std::thread::sleep(Duration::from_millis(150));
    }
}

/// Wait until nothing is answering the daemon socket.
///
/// The inverse of [`wait_for_daemon`], and the more important half: starting a
/// second daemon while the first is still alive would put two processes on one
/// SQLite file, and the migration is not a thing to run twice concurrently. On
/// macOS launchd is asked instead (`unload_job`).
#[cfg(target_os = "linux")]
fn wait_for_daemon_to_stop(timeout: Duration) -> Result<()> {
    let deadline = Instant::now() + timeout;
    loop {
        if daemon_info().is_none() {
            return Ok(());
        }
        if Instant::now() >= deadline {
            bail!(
                "something is still answering {} after {}s",
                protocol::socket_path().display(),
                timeout.as_secs()
            );
        }
        std::thread::sleep(Duration::from_millis(100));
    }
}

/// Ask a hand-started daemon to exit, and wait until its socket is free.
///
/// SIGTERM, not SIGKILL: `ccd` handles it, removes its socket and exits
/// cleanly, and nothing it owns needs a forced kill — the sessions are in their
/// agent hosts and the log is in SQLite. If it will not go, that is reported rather than
/// escalated, because a daemon that ignores SIGTERM is a bug worth seeing.
fn stop_daemon(pid: u32) -> Result<()> {
    if pid == 0 {
        bail!(
            "something is holding {} but is too old to say which process it is; \
             stop it by hand (`pkill -f ccd`) and run this again",
            protocol::socket_path().display()
        );
    }
    let killed = Command::new(protocol::system_tool::at("/bin/kill"))
        .arg("-TERM")
        .arg(pid.to_string())
        .stdin(Stdio::null())
        .status()
        .context("running kill")?;
    if !killed.success() {
        bail!("could not signal ccd pid {pid} ({killed})");
    }

    let deadline = Instant::now() + Duration::from_secs(10);
    while Instant::now() < deadline {
        if daemon_info().is_none() {
            println!("previous ccd stopped");
            return Ok(());
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    bail!("ccd pid {pid} did not exit after SIGTERM; stop it by hand and retry")
}

fn write_atomically(path: &Path, contents: &str) -> Result<()> {
    let parent = path
        .parent()
        .ok_or_else(|| anyhow::anyhow!("{} has no parent directory", path.display()))?;
    std::fs::create_dir_all(parent)?;
    let temp = parent.join(format!(".{}.tmp", file_name(path)));
    std::fs::write(&temp, contents)?;
    // Rename rather than truncate-and-write: launchd may be reading the file at
    // this instant, and half a plist parses as no plist.
    std::fs::rename(&temp, path)?;
    Ok(())
}

fn file_name(path: &Path) -> String {
    path.file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_else(|| "plist".to_string())
}

/// Generate the LaunchAgent.
///
/// Generated rather than shipped as a file with a `__HOME__` placeholder: the
/// binary path and `PATH` are resolved on the machine being installed onto, and
/// a template can only ever encode one guess at where things are.
#[cfg(target_os = "macos")]
pub(crate) fn plist_document(ccd: &Path, path_value: &str) -> String {
    let home = protocol::home_dir();
    format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<!--
  Generated by `codeconnect daemon install`. Edit that command, not this file: a
  reinstall overwrites it, and the paths below were resolved on this machine.

  * LaunchAgent, not LaunchDaemon: ccd needs the user's login session for the
    keychain (APNs .p8) and for the tailnet identity.
  * KeepAlive/SuccessfulExit=false restarts ccd after a crash but respects a
    clean exit, so `launchctl bootout` does not fight a restart loop.
  * ccd is deliberately NOT the parent of any agent. Each session's agent host
    runs in a session of its own; restarting this job costs a reconnect.
  * The log files are truncated in place by ccd itself once they pass its cap.
    launchd holds them open, so rotating by rename would leave it appending to
    an unlinked inode.
-->
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>{label}</string>

    <key>ProgramArguments</key>
    <array>
        <string>{ccd}</string>
    </array>

    <key>RunAtLoad</key>
    <true/>

    <key>KeepAlive</key>
    <dict>
        <key>SuccessfulExit</key>
        <false/>
    </dict>

    <key>ThrottleInterval</key>
    <integer>{throttle}</integer>

    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>{path}</string>
        <key>HOME</key>
        <string>{home}</string>
        <key>CODECONNECT_LOG</key>
        <string>info</string>{rig}
    </dict>

    <key>StandardOutPath</key>
    <string>{stdout}</string>
    <key>StandardErrorPath</key>
    <string>{stderr}</string>

    <key>ProcessType</key>
    <string>Interactive</string>
</dict>
</plist>
"#,
        label = xml_escape(protocol::launchd_label()),
        ccd = xml_escape(&ccd.to_string_lossy()),
        throttle = THROTTLE_INTERVAL_SECS,
        path = xml_escape(path_value),
        home = xml_escape(&home.to_string_lossy()),
        stdout = xml_escape(&protocol::daemon_stdout_log().to_string_lossy()),
        stderr = xml_escape(&protocol::daemon_stderr_log().to_string_lossy()),
        rig = rig_environment(),
    )
}

/// What a rig build's job adds to its environment: its label, so the daemon recognises its own
/// job, and the folders the rig gave it, so it never falls back to the owner's — a tmux with no
/// `TMUX_TMPDIR` is the owner's server. Nothing, in a shipped build.
#[cfg(target_os = "macos")]
fn rig_environment() -> String {
    #[cfg(feature = "test-launchd-label")]
    {
        [protocol::TEST_LABEL_VAR, "CODECONNECT_HOME", "TMUX_TMPDIR"]
            .into_iter()
            .filter_map(|name| std::env::var(name).ok().map(|value| (name, value)))
            .map(|(name, value)| {
                format!(
                    "\n        <key>{}</key>\n        <string>{}</string>",
                    xml_escape(name),
                    xml_escape(&value)
                )
            })
            .collect()
    }
    #[cfg(not(feature = "test-launchd-label"))]
    String::new()
}

/// Escape the five XML entities.
///
/// Not paranoia: `$HOME` is user-controlled and a directory named `A&B` is
/// perfectly legal on macOS. An unescaped `&` makes the whole plist unparseable,
/// and launchd's diagnostic for that is a job that simply never starts.
#[cfg(target_os = "macos")]
fn xml_escape(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for ch in value.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            other => out.push(other),
        }
    }
    out
}

/// Generate the systemd user unit, as the plist is generated on macOS.
#[cfg(target_os = "linux")]
fn unit_document(ccd: &Path, path_value: &str) -> String {
    let home = protocol::home_dir();
    format!(
        "# Generated by `codeconnect daemon install`. Edit that command, not this file: a
# reinstall overwrites it, and the paths below were resolved on this machine.
#
# * Restart=on-failure restarts ccd after a crash but respects a clean exit, so
#   stopping the unit does not fight a restart loop.
# * KillMode=process ends ccd alone. The agent host it starts for each Claude
#   run, and the other helpers it starts to outlive it, are left running.
# * The log files are truncated in place by ccd itself once they pass its cap;
#   systemd appends to them.
# * UnsetEnvironment: with that mark, which a sign-in can leave in systemd's own
#   environment, NixOS's login shells keep the short PATH below.
[Unit]
Description=CodeConnect daemon (ccd)

[Service]
ExecStart={ccd}
Restart=on-failure
RestartSec={throttle}
KillMode=process
Environment={path} {home} CODECONNECT_LOG=info CODECONNECT_SERVICE={label}
UnsetEnvironment=__NIXOS_SET_ENVIRONMENT_DONE
StandardOutput=append:{stdout}
StandardError=append:{stderr}

[Install]
WantedBy=default.target
",
        ccd = unit_quote(&ccd.to_string_lossy()),
        throttle = THROTTLE_INTERVAL_SECS,
        path = unit_quote(&format!("PATH={path_value}")),
        home = unit_quote(&format!("HOME={}", home.to_string_lossy())),
        label = protocol::launchd_label(),
        stdout = unit_specifiers(&protocol::daemon_stdout_log().to_string_lossy()),
        stderr = unit_specifiers(&protocol::daemon_stderr_log().to_string_lossy()),
    )
}

/// A value quoted for a unit file: `"`, `\` and `%` escaped, so a home directory
/// with a space or a percent sign is still read back as the path it is.
#[cfg(target_os = "linux")]
fn unit_quote(value: &str) -> String {
    let escaped = unit_specifiers(value)
        .replace('\\', "\\\\")
        .replace('"', "\\\"");
    format!("\"{escaped}\"")
}

/// A value with systemd's `%` specifiers made literal.
#[cfg(target_os = "linux")]
fn unit_specifiers(value: &str) -> String {
    value.replace('%', "%%")
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A folder of this test's own, under the temporary folder.
    fn scratch(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "cc-uninstall-{tag}-{}-{}",
            std::process::id(),
            protocol::time::now_unix_ms()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    /// **B7 G7 (b): uninstall's first step asks ccd to end the hosted runs** on the socket
    /// it is given, and says what ccd answered.
    #[test]
    fn uninstall_first_asks_ccd_to_end_the_hosted_runs() {
        use std::io::{BufRead, Write};
        let dir = scratch("asked");
        let socket = dir.join("ccd.sock");
        let listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
        listener.set_nonblocking(true).unwrap();
        // The stand-in ccd: the one line it is sent, or nothing if none comes within 5 s.
        let daemon = std::thread::spawn(move || {
            let until = Instant::now() + Duration::from_secs(5);
            let stream = loop {
                match listener.accept() {
                    Ok((stream, _)) => break stream,
                    Err(_) if Instant::now() < until => {
                        std::thread::sleep(Duration::from_millis(20))
                    }
                    Err(_) => return String::new(),
                }
            };
            stream.set_nonblocking(false).unwrap();
            let mut out = stream.try_clone().unwrap();
            let mut line = String::new();
            let _ = std::io::BufReader::new(stream).read_line(&mut line);
            let answer = DaemonFrame::HostedRunsStopped {
                stopped: 2,
                left: vec![4242],
            };
            let _ = writeln!(out, "{}", serde_json::to_string(&answer).unwrap());
            line
        });
        let said = stop_hosted_runs(&socket, &dir);
        let asked = daemon.join().unwrap();
        let _ = std::fs::remove_dir_all(&dir);
        assert!(
            matches!(
                serde_json::from_str::<ClientFrame>(asked.trim()),
                Ok(ClientFrame::StopHostedRuns)
            ),
            "ccd was asked {asked:?}"
        );
        assert_eq!(said, "ended 2 run(s); still running, pids 4242");
    }

    /// **With no ccd to ask,** uninstall names the hosts still running among the runs, by
    /// pid: a live process running a program named `cc-agent-host` (its `host.json`) or
    /// `codex` (a Codex run's `as.pid`), and neither another live process nor a pid no
    /// process has.
    #[test]
    fn with_ccd_down_uninstall_names_the_hosts_still_running() {
        let dir = scratch("down");
        // Each stand-in is a copy of this test binary running `a_stand_in_waits_on_stdin`.
        // Not a copy of a system binary: macOS can kill a copy of one of its own, and a
        // copy of uutils coreutils runs only under a tool's own name. On Linux a process
        // another test forks in the moment the copy is written holds it open for writing
        // until it execs, and starting the copy meanwhile fails "text file busy": tried again.
        let stand_in = |name: &str| {
            let program = dir.join(name);
            std::fs::copy(std::env::current_exe().unwrap(), &program).unwrap();
            let mut tries = 0;
            loop {
                let started = Command::new(&program)
                    .args([
                        "--exact",
                        "service::tests::a_stand_in_waits_on_stdin",
                        "--ignored",
                    ])
                    .env("CC_STAND_IN", "1")
                    .stdin(Stdio::piped())
                    .stdout(Stdio::null())
                    .spawn();
                match started {
                    Err(e) if e.kind() == std::io::ErrorKind::ExecutableFileBusy && tries < 100 => {
                        tries += 1;
                        std::thread::sleep(Duration::from_millis(10));
                    }
                    started => break started.unwrap(),
                }
            }
        };
        let mut host = stand_in("cc-agent-host");
        let mut codex = stand_in("codex");
        let mut other = Command::new("/bin/sleep").arg("60").spawn().unwrap();
        for (run, pid) in [
            ("a", host.id() as i32),
            ("b", other.id() as i32),
            ("c", i32::MAX),
        ] {
            let folder = dir.join("runs").join(run);
            std::fs::create_dir_all(&folder).unwrap();
            let record = serde_json::json!({"protocol_version": 1, "host_pid": pid});
            std::fs::write(folder.join("host.json"), record.to_string()).unwrap();
        }
        for (run, pid) in [("d", codex.id()), ("e", other.id())] {
            let folder = dir.join("runs").join(run);
            std::fs::create_dir_all(&folder).unwrap();
            std::fs::write(folder.join("as.pid"), format!("{pid}\n")).unwrap();
        }
        let said = stop_hosted_runs(&dir.join("no-ccd.sock"), &dir);
        for (name, child) in [("cc-agent-host", &mut host), ("codex", &mut codex)] {
            if let Some(status) = child.try_wait().unwrap() {
                panic!("the {name} stand-in ended before the check was done ({status}), so the check proves nothing");
            }
        }
        let mut named = [host.id(), codex.id()];
        named.sort_unstable();
        for child in [&mut host, &mut codex, &mut other] {
            let _ = child.kill();
            let _ = child.wait();
        }
        let _ = std::fs::remove_dir_all(&dir);
        assert_eq!(
            said,
            format!(
                "ccd is not running, so the runs it started were not stopped; still running, \
                 pids {}, {}",
                named[0], named[1]
            )
        );
    }

    /// The process behind each stand-in of the test above: it waits until its stdin closes.
    #[test]
    #[ignore = "a stand-in process, started by with_ccd_down_uninstall_names_the_hosts_still_running"]
    fn a_stand_in_waits_on_stdin() {
        if std::env::var_os("CC_STAND_IN").is_some() {
            let _ = std::io::stdin().read_line(&mut String::new());
        }
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn the_generated_plist_is_valid_and_names_absolute_paths() {
        let document = plist_document(
            Path::new("/Users/someone/.codeconnect/bin/ccd"),
            "/opt/homebrew/bin:/usr/bin",
        );
        assert!(document.contains("<string>com.codeconnect.ccd</string>"));
        assert!(document.contains("/Users/someone/.codeconnect/bin/ccd"));
        assert!(document.contains("<key>RunAtLoad</key>\n    <true/>"));
        assert!(document.contains("<key>SuccessfulExit</key>"));
        assert!(document.contains("<key>ThrottleInterval</key>"));
        assert!(document.contains("<integer>5</integer>"));
        // Every path in ProgramArguments and PATH must be absolute: launchd has
        // no working directory the operator would recognise and no shell PATH.
        for line in document.lines() {
            if let Some(value) = line.trim().strip_prefix("<string>") {
                let value = value.trim_end_matches("</string>");
                if value.contains('/') && !value.starts_with("http") {
                    assert!(
                        value.starts_with('/') || value.starts_with("gui/"),
                        "relative path in the plist: {value}"
                    );
                }
            }
        }
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn the_plist_parses_as_a_property_list() {
        // The failure this catches is silent: launchd rejects a malformed plist
        // by never starting the job, with nothing in any log the operator reads.
        let document = plist_document(Path::new("/tmp/ccd"), "/usr/bin");
        let path = std::env::temp_dir().join(format!(
            "cc-plist-test-{}-{}.plist",
            std::process::id(),
            protocol::time::now_unix_ms()
        ));
        std::fs::write(&path, &document).unwrap();
        let output = Command::new("/usr/bin/plutil")
            .arg("-lint")
            .arg(&path)
            .output()
            .expect("plutil must exist on macOS");
        let _ = std::fs::remove_file(&path);
        assert!(
            output.status.success(),
            "plutil rejected the plist: {}{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn a_home_with_xml_metacharacters_still_produces_a_valid_plist() {
        let document = plist_document(Path::new("/Users/a&b/<c>/ccd"), "/usr/bin");
        assert!(
            document.contains("/Users/a&amp;b/&lt;c&gt;/ccd"),
            "{document}"
        );
        assert!(!document.contains("/Users/a&b/"), "raw ampersand survived");
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn xml_escape_covers_every_entity() {
        assert_eq!(
            xml_escape("a&b<c>d\"e'f"),
            "a&amp;b&lt;c&gt;d&quot;e&apos;f"
        );
        assert_eq!(xml_escape("plain"), "plain");
        assert_eq!(xml_escape(""), "");
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn launchctl_list_output_is_parsed_for_pid_and_exit_status() {
        let sample = "{\n\
            \t\"LimitLoadToSessionType\" = \"Aqua\";\n\
            \t\"Label\" = \"com.codeconnect.ccd\";\n\
            \t\"OnDemand\" = false;\n\
            \t\"LastExitStatus\" = 0;\n\
            \t\"PID\" = 15714;\n\
            };\n";
        assert_eq!(plist_field(sample, "PID").as_deref(), Some("15714"));
        assert_eq!(plist_field(sample, "LastExitStatus").as_deref(), Some("0"));
        assert_eq!(
            plist_field(sample, "Label").as_deref(),
            Some("com.codeconnect.ccd")
        );
        assert_eq!(plist_field(sample, "Nonexistent"), None);

        // The between-restarts shape: launchd reports the job with no PID.
        let stopped =
            "{\n\t\"Label\" = \"com.codeconnect.ccd\";\n\t\"LastExitStatus\" = 256;\n};\n";
        assert_eq!(plist_field(stopped, "PID"), None);
        assert_eq!(
            plist_field(stopped, "LastExitStatus").as_deref(),
            Some("256")
        );
    }

    #[test]
    fn the_path_is_absolute_deduplicated_and_covers_the_tools_we_shell_out_to() {
        let path = path_value();
        assert!(!path.is_empty());
        let dirs: Vec<&str> = path.split(':').collect();
        for dir in &dirs {
            assert!(dir.starts_with('/'), "relative PATH entry: {dir}");
        }
        let mut unique = dirs.clone();
        unique.sort_unstable();
        unique.dedup();
        assert_eq!(unique.len(), dirs.len(), "PATH repeats a directory: {path}");
        assert!(dirs.contains(&"/usr/bin"), "{path}");
        assert!(
            path.contains(
                &protocol::root_dir()
                    .join("bin")
                    .to_string_lossy()
                    .to_string()
            ),
            "the installed prefix must be on the daemon's PATH: {path}"
        );
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn the_plist_and_the_rotator_agree_on_the_log_paths() {
        // Two files whose only relationship is that they must name the same
        // paths. If they diverge, the log grows without bound and nothing says
        // so, which is why this is asserted rather than commented.
        let document = plist_document(Path::new("/tmp/ccd"), "/usr/bin");
        assert!(document.contains(&protocol::daemon_stdout_log().to_string_lossy().to_string()));
        assert!(document.contains(&protocol::daemon_stderr_log().to_string_lossy().to_string()));
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn the_service_target_names_the_gui_domain() {
        assert_eq!(service_target(501), "gui/501/com.codeconnect.ccd");
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn the_plist_lands_in_the_user_launch_agents_directory() {
        let path = plist_path();
        assert!(
            path.ends_with("Library/LaunchAgents/com.codeconnect.ccd.plist"),
            "{path:?}"
        );
        assert!(path.is_absolute());
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn the_generated_unit_restarts_on_failure_and_ends_ccd_alone() {
        let document = unit_document(
            Path::new("/home/someone/.codeconnect/bin/ccd"),
            "/usr/local/bin:/usr/bin",
        );
        for line in [
            "ExecStart=\"/home/someone/.codeconnect/bin/ccd\"",
            "Restart=on-failure",
            "RestartSec=5",
            "KillMode=process",
            "CODECONNECT_SERVICE=com.codeconnect.ccd",
            "\"PATH=/usr/local/bin:/usr/bin\"",
            "WantedBy=default.target",
        ] {
            assert!(document.contains(line), "{line} missing:\n{document}");
        }
    }

    /// A first install steps aside for a program that listens on the usual port, and keeps the port it took beside the
    /// person's other settings; a port the person chose stays, whoever listens on it.
    #[cfg(target_os = "linux")]
    #[test]
    fn a_first_install_steps_aside_for_a_program_on_its_port() {
        let dir = std::env::temp_dir().join(format!(
            "codeconnect-port-{}-{}",
            std::process::id(),
            protocol::time::now_unix_ms()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let config = dir.join("config.json");
        let usual = protocol::config::Config::default().ws_port;
        // Held on one address only, as a program on the tailnet address would; another test run may hold it already.
        let _held = std::net::TcpListener::bind(("127.0.0.1", usual));
        let kept = || -> serde_json::Value {
            serde_json::from_str(&std::fs::read_to_string(&config).unwrap()).unwrap()
        };

        settle_port(&config).unwrap();
        let port = kept()["ws_port"].as_u64().unwrap() as u16;
        assert!(port > usual && !port_taken(port), "{port}");

        std::fs::write(&config, r#"{"hold_ms": 5}"#).unwrap();
        settle_port(&config).unwrap();
        assert_eq!(kept()["hold_ms"], 5);
        assert!(kept()["ws_port"].is_u64());

        for person_s in [format!(r#"{{"ws_port": {usual}}}"#), "{not json".into()] {
            std::fs::write(&config, &person_s).unwrap();
            settle_port(&config).unwrap();
            assert_eq!(std::fs::read_to_string(&config).unwrap(), person_s);
        }
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn a_home_with_quotes_spaces_or_percents_survives_the_unit_file() {
        assert_eq!(unit_quote("/home/a b"), "\"/home/a b\"");
        assert_eq!(unit_quote("/home/50%"), "\"/home/50%%\"");
        assert_eq!(unit_quote(r#"/home/a"b\c"#), r#""/home/a\"b\\c""#);
        assert_eq!(unit_specifiers("/logs/100%/ccd.log"), "/logs/100%%/ccd.log");
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn the_unit_and_the_rotator_agree_on_the_log_paths() {
        let document = unit_document(Path::new("/tmp/ccd"), "/usr/bin");
        for log in [protocol::daemon_stdout_log(), protocol::daemon_stderr_log()] {
            let line = format!("append:{}", log.to_string_lossy());
            assert!(document.contains(&line), "{line} missing:\n{document}");
        }
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn the_unit_lands_in_the_user_systemd_directory() {
        let path = definition_path();
        assert!(
            path.ends_with(".config/systemd/user/com.codeconnect.ccd.service"),
            "{path:?}"
        );
        assert!(path.is_absolute());
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn systemctl_show_output_is_described_for_each_state() {
        let running = "LoadState=loaded\nUnitFileState=enabled\nActiveState=active\n\
                       SubState=running\nMainPID=4242\nExecMainStatus=0\n";
        assert_eq!(
            describe_unit_state(running),
            "enabled, active (running), running as pid 4242"
        );
        let crashed = "LoadState=loaded\nUnitFileState=enabled\nActiveState=activating\n\
                       SubState=auto-restart\nMainPID=0\nExecMainStatus=101\n";
        assert_eq!(
            describe_unit_state(crashed),
            "enabled, activating (auto-restart), last exit status 101"
        );
        let missing = "LoadState=not-found\nUnitFileState=\nActiveState=inactive\n\
                       SubState=dead\nMainPID=0\nExecMainStatus=0\n";
        assert_eq!(
            describe_unit_state(missing),
            "com.codeconnect.ccd.service is not installed"
        );
    }

    #[test]
    fn the_stale_line_speaks_only_on_a_real_mismatch() {
        let dir = std::env::temp_dir().join(format!("cc-stale-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("ccd");
        std::fs::write(&path, b"generation one").unwrap();
        let sha = protocol::hash::sha256_hex(b"generation one");
        let info = |exe_sha: Option<String>| DaemonInfo {
            pid: 1,
            version: "0".into(),
            protocol_version: 1,
            protocol_minor: 0,
            started_at: String::new(),
            launchd_label: None,
            endpoint_host: String::new(),
            endpoint_port: 0,
            tls: false,
            bind_ip: None,
            exe_path: Some(path.to_string_lossy().to_string()),
            exe_sha,
            build_id: None,
            restarts_when_idle: false,
        };

        assert!(
            stale_binary_line(&info(Some(sha.clone()))).is_none(),
            "matching bytes stay silent"
        );

        std::fs::write(&path, b"generation two").unwrap();
        let line = stale_binary_line(&info(Some(sha))).expect("changed bytes speak");
        assert!(line.contains("STALE"));
        assert!(line.contains("codeconnect daemon restart"));

        assert!(
            stale_binary_line(&info(None)).is_none(),
            "an older daemon with no hash gets no accusation"
        );
        std::fs::remove_dir_all(&dir).ok();
    }
}
