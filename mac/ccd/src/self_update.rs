//! **Every computer keeps itself on the newest CodeConnect release.**
//!
//! A daemon its own job runs (launchd or systemd) runs `codeconnect update` from beside itself once a
//! day by the wall clock, and as soon as a newer client speaks to it: a hello naming a newer release,
//! or a hello on a newer protocol major, which it refuses as ever. `codeconnect update` fetches the
//! newest release, verifies it, never installs an older one, and swaps `bin`; the binary watch
//! (`watch_own_binary` in main.rs) then restarts the daemon onto it once nothing would be cut. A
//! client only brings the check forward: which release is installed is the updater's, read from the
//! release feed. A check that fails (the network not up yet) is tried again within the hour.
//!
//! A daemon started by hand, a test's or a rig's, never updates itself.

use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime};

/// The shortest gap between two checks: GitHub answers an address 60 times an hour.
const CHECK_GAP: Duration = Duration::from_secs(10 * 60);
/// How long a check that found the release, or found none newer, holds.
const DAILY_GAP: Duration = Duration::from_secs(24 * 60 * 60);
/// How often the daemon looks at the clock: a computer asleep through its check, a check that
/// failed, or a client's word that came inside the gap, is acted on within the hour.
const LOOK_EVERY: Duration = Duration::from_secs(60 * 60);

pub(crate) struct SelfUpdate {
    /// `codeconnect` beside this daemon's own file, while its own job runs it; `None` otherwise.
    codeconnect: Option<PathBuf>,
    /// Where each check's output goes, replaced by the next.
    log: PathBuf,
    times: Arc<Mutex<Times>>,
}

/// When checks ran, by the wall clock, and whether a client asked for one the gap held back.
#[derive(Default, Clone, Copy)]
struct Times {
    started: Option<SystemTime>,
    /// The last check that ended without an error.
    succeeded: Option<SystemTime>,
    asked: bool,
}

impl Times {
    /// Whether a look at the clock runs a check now: one is owed (asked for, or none has succeeded
    /// for a day) and the last started at least the gap ago.
    fn due(&self, now: SystemTime) -> bool {
        let since = |at: Option<SystemTime>| {
            at.map_or(Duration::MAX, |at| {
                now.duration_since(at).unwrap_or(Duration::MAX)
            })
        };
        let owed = self.asked || since(self.succeeded) >= DAILY_GAP;
        owed && since(self.started) >= CHECK_GAP
    }
}

impl SelfUpdate {
    pub(crate) fn new(own_file: Option<&Path>, managed: bool, root: &Path) -> Self {
        Self {
            codeconnect: own_file
                .filter(|_| managed)
                .and_then(Path::parent)
                .map(|bin| bin.join("codeconnect")),
            log: root.join("update.log"),
            times: Arc::default(),
        }
    }

    /// A client named its release in its hello: a newer one than this daemon's asks for a check.
    pub(crate) fn heard_release(&self, release: &str) {
        let own = protocol::build_identity::parse_version(env!("CARGO_PKG_VERSION"));
        if protocol::build_identity::parse_version(release).is_some_and(|theirs| Some(theirs) > own)
        {
            self.ask();
        }
    }

    /// A client on a newer protocol major said hello: it asks for a check.
    pub(crate) fn heard_newer_major(&self) {
        self.ask();
    }

    /// A check now, or at the next look once the gap has passed.
    fn ask(&self) {
        self.lock().asked = true;
        self.look();
    }

    /// The daily look at the clock, for the life of the daemon.
    pub(crate) async fn daily(&self) {
        loop {
            tokio::time::sleep(LOOK_EVERY).await;
            self.look();
        }
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Times> {
        self.times.lock().unwrap_or_else(|held| held.into_inner())
    }

    /// Runs `codeconnect update` when one is due. Returns whether it ran one.
    fn look(&self) -> bool {
        let Some(codeconnect) = &self.codeconnect else {
            return false;
        };
        let now = SystemTime::now();
        {
            let mut times = self.lock();
            if !times.due(now) {
                return false;
            }
            times.started = Some(now);
            times.asked = false;
        }
        match run_update(codeconnect, &self.log) {
            Ok(mut child) => {
                crate::log_info!(
                    "checking for a newer CodeConnect release ({})",
                    self.log.display()
                );
                let times = Arc::clone(&self.times);
                tokio::spawn(async move {
                    if child.wait().await.is_ok_and(|status| status.success()) {
                        let mut times = times.lock().unwrap_or_else(|held| held.into_inner());
                        times.succeeded = Some(SystemTime::now());
                    }
                });
                true
            }
            Err(err) => {
                crate::log_warn!("could not run {} update: {err}", codeconnect.display());
                false
            }
        }
    }
}

/// `codeconnect update` in a session of its own, so it outlives this daemon, its output into `log`.
fn run_update(codeconnect: &Path, log: &Path) -> std::io::Result<tokio::process::Child> {
    let out = std::fs::File::create(log)?;
    let err = out.try_clone()?;
    let mut command = tokio::process::Command::new(codeconnect);
    command
        .arg("update")
        .stdin(Stdio::null())
        .stdout(out)
        .stderr(err);
    // SAFETY: `setsid` is async-signal-safe and touches nothing of the parent's.
    unsafe {
        command.pre_exec(|| {
            if libc::setsid() == -1 {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
    crate::spawn::spawn(&mut command)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A daemon nothing would start again never updates itself, whatever a client says.
    #[tokio::test]
    async fn a_daemon_started_by_hand_never_runs_an_update() {
        let update = SelfUpdate::new(
            Some(Path::new("/nonexistent/bin/ccd")),
            false,
            &std::env::temp_dir(),
        );
        update.heard_newer_major();
        update.heard_release("999.0.0");
        assert!(!update.look());
        assert!(update.lock().started.is_none());
    }

    /// What makes a check due: none yet; a day since one succeeded; a client's ask once the gap has
    /// passed. A failed one is owed again at the next look past the gap.
    #[test]
    fn a_check_is_due_when_owed_and_past_the_gap() {
        let now = SystemTime::now();
        let ago = |secs: u64| Some(now - Duration::from_secs(secs));
        assert!(Times::default().due(now), "never checked");
        let fresh = Times {
            started: ago(60),
            succeeded: ago(50),
            asked: false,
        };
        assert!(!fresh.due(now), "checked a minute ago");
        assert!(
            !Times {
                asked: true,
                ..fresh
            }
            .due(now),
            "asked inside the gap: held for the next look"
        );
        assert!(
            Times {
                asked: true,
                started: ago(700),
                ..fresh
            }
            .due(now),
            "asked, past the gap"
        );
        let failed = Times {
            started: ago(700),
            succeeded: ago(2 * 24 * 3600),
            asked: false,
        };
        assert!(
            failed.due(now),
            "the last check failed: owed again past the gap"
        );
        let day = Times {
            started: ago(25 * 3600),
            succeeded: ago(25 * 3600),
            asked: false,
        };
        assert!(day.due(now), "a day since the last success");
    }

    /// Only a client newer than this daemon asks; an ask runs a check, and a check that exits
    /// non-zero is not a success.
    #[tokio::test]
    async fn an_ask_runs_a_check_and_only_a_clean_exit_counts() {
        let dir = std::env::temp_dir().join(format!("ccd-self-update-{}", std::process::id()));
        std::fs::create_dir_all(dir.join("bin")).unwrap();
        // A stand-in `codeconnect` that fails, so no test fetches anything.
        let stand_in = dir.join("bin").join("codeconnect");
        std::fs::write(&stand_in, "#!/bin/sh\nexit 1\n").unwrap();
        std::fs::set_permissions(
            &stand_in,
            std::os::unix::fs::PermissionsExt::from_mode(0o755),
        )
        .unwrap();
        let update = SelfUpdate::new(Some(&dir.join("bin").join("ccd")), true, &dir);
        update.heard_release(env!("CARGO_PKG_VERSION"));
        update.heard_release("0.0.1");
        update.heard_release("not a version");
        assert!(
            update.lock().started.is_none(),
            "this release, an older one or none asks nothing"
        );
        update.heard_release("999.0.0");
        assert!(update.lock().started.is_some(), "a newer one runs a check");
        tokio::time::sleep(Duration::from_millis(500)).await;
        assert!(
            update.lock().succeeded.is_none(),
            "a failed check is no success"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }
}
