//! **Every computer keeps itself on the newest CodeConnect release.**
//!
//! A daemon its own job runs (launchd or systemd) runs `codeconnect update` from beside itself once a
//! day by the wall clock, and as soon as a newer client speaks to it: a hello naming a newer release,
//! or a hello on a newer protocol major, which it refuses as ever. `codeconnect update` fetches the
//! newest release, verifies it, never installs an older one, and swaps `bin`; the binary watch
//! (`watch_own_binary` in main.rs) then restarts the daemon onto it once nothing would be cut, or at
//! once after a newer major spoke, since a client that cannot talk to this daemon cannot use what it
//! holds open either. A client only makes the check come sooner: which release is installed is the
//! updater's, read from the release feed.
//!
//! A daemon started by hand, a test's or a rig's, never updates itself.

use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;
use std::time::{Duration, SystemTime};

/// The shortest gap between two checks a client sets off: GitHub answers an address 60 times an hour.
const HINT_GAP: Duration = Duration::from_secs(10 * 60);
/// The gap between two daily checks.
const DAILY_GAP: Duration = Duration::from_secs(24 * 60 * 60);
/// How often the daily check looks at the clock: a computer asleep through its check runs it soon
/// after it wakes.
const DAILY_LOOK_EVERY: Duration = Duration::from_secs(60 * 60);

pub(crate) struct SelfUpdate {
    /// `codeconnect` beside this daemon's own file, while its own job runs it; `None` otherwise.
    codeconnect: Option<PathBuf>,
    /// Where each check's output goes, replaced by the next.
    log: PathBuf,
    /// When a check last started, by the wall clock.
    last: Mutex<Option<SystemTime>>,
    newer_major: AtomicBool,
}

impl SelfUpdate {
    pub(crate) fn new(own_file: Option<&Path>, managed: bool, root: &Path) -> Self {
        Self {
            codeconnect: own_file
                .filter(|_| managed)
                .and_then(Path::parent)
                .map(|bin| bin.join("codeconnect")),
            log: root.join("update.log"),
            last: Mutex::new(None),
            newer_major: AtomicBool::new(false),
        }
    }

    /// A client named its release in its hello: a newer one than this daemon's sets a check off.
    pub(crate) fn heard_release(&self, release: &str) {
        let own = protocol::build_identity::parse_version(env!("CARGO_PKG_VERSION"));
        if protocol::build_identity::parse_version(release).is_some_and(|theirs| Some(theirs) > own)
        {
            self.check(HINT_GAP);
        }
    }

    /// A client on a newer protocol major said hello: a check now, and the new binary restarted onto
    /// at once.
    pub(crate) fn heard_newer_major(&self) {
        self.newer_major.store(true, Ordering::SeqCst);
        self.check(HINT_GAP);
    }

    /// Whether a client on a newer protocol major has spoken since this daemon started.
    pub(crate) fn newer_major_heard(&self) -> bool {
        self.newer_major.load(Ordering::SeqCst)
    }

    /// The daily check, for the life of the daemon.
    pub(crate) async fn daily(&self) {
        loop {
            tokio::time::sleep(DAILY_LOOK_EVERY).await;
            self.check(DAILY_GAP);
        }
    }

    /// Runs `codeconnect update` unless one started less than `gap` ago. Returns whether it ran one.
    fn check(&self, gap: Duration) -> bool {
        let Some(codeconnect) = &self.codeconnect else {
            return false;
        };
        let now = SystemTime::now();
        {
            let mut last = self.last.lock().unwrap_or_else(|held| held.into_inner());
            if last.is_some_and(|then| now.duration_since(then).is_ok_and(|since| since < gap)) {
                return false;
            }
            *last = Some(now);
        }
        match run_update(codeconnect, &self.log) {
            Ok(child) => {
                crate::log_info!(
                    "checking for a newer CodeConnect release ({})",
                    self.log.display()
                );
                crate::start_session::reap(child);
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
    #[test]
    fn a_daemon_started_by_hand_never_runs_an_update() {
        let root = std::env::temp_dir();
        let update = SelfUpdate::new(Some(Path::new("/nonexistent/bin/ccd")), false, &root);
        update.heard_newer_major();
        assert!(!update.check(Duration::ZERO));
        assert!(update.newer_major_heard());
    }

    /// The gap holds: a second check inside it runs nothing.
    #[tokio::test]
    async fn checks_keep_their_gap() {
        let dir = std::env::temp_dir().join(format!("ccd-self-update-{}", std::process::id()));
        std::fs::create_dir_all(dir.join("bin")).unwrap();
        // A stand-in `codeconnect` that does nothing, so no test fetches anything.
        let stand_in = dir.join("bin").join("codeconnect");
        std::fs::write(&stand_in, "#!/bin/sh\nexit 0\n").unwrap();
        std::fs::set_permissions(
            &stand_in,
            std::os::unix::fs::PermissionsExt::from_mode(0o755),
        )
        .unwrap();
        let update = SelfUpdate::new(Some(&dir.join("bin").join("ccd")), true, &dir);
        let checked = |update: &SelfUpdate| update.last.lock().unwrap().is_some();
        // A client on this release, an older one, or one that names no version, sets nothing off.
        update.heard_release(env!("CARGO_PKG_VERSION"));
        update.heard_release("0.0.1");
        update.heard_release("not a version");
        assert!(!checked(&update));
        // A newer one does.
        update.heard_release("999.0.0");
        assert!(checked(&update));
        *update.last.lock().unwrap() = None;
        assert!(update.check(HINT_GAP));
        assert!(
            !update.check(HINT_GAP),
            "a second check inside the gap runs nothing"
        );
        assert!(update.check(Duration::ZERO), "past the gap, it runs again");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
