//! On Linux with no systemd user manager there is no unit for `codeconnect daemon
//! uninstall` to remove: it says so, and what to do instead. With a unit installed,
//! the manager is only out of this shell's reach (`su`, `sudo -u`), and the unit is
//! not reported as absent. The unreachable manager is a `systemctl` on PATH that
//! fails as one with no bus does.
#![cfg(target_os = "linux")]

use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::{Command, Output};

fn uninstall(home: &Path) -> Output {
    let bin = home.join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    std::fs::create_dir_all(home.join("cc")).unwrap();
    let systemctl = bin.join("systemctl");
    std::fs::write(
        &systemctl,
        "#!/bin/sh\necho 'Failed to connect to bus: No medium found' >&2\nexit 1\n",
    )
    .unwrap();
    std::fs::set_permissions(&systemctl, std::fs::Permissions::from_mode(0o755)).unwrap();
    Command::new(env!("CARGO_BIN_EXE_codeconnect"))
        .args(["daemon", "uninstall"])
        .env("PATH", format!("{}:/usr/bin:/bin", bin.display()))
        .env("HOME", home)
        .env("CODECONNECT_HOME", home.join("cc"))
        .env("TMUX_TMPDIR", home)
        .output()
        .expect("running codeconnect")
}

fn scratch() -> std::path::PathBuf {
    std::env::temp_dir().join(format!(
        "cc-nosd-{}",
        protocol::uid::new().expect("a unique test directory")
    ))
}

#[test]
fn the_printed_hand_start_line_starts_the_daemon_wherever_home_is() {
    for name in ["plain", "QA Home", "O'Brien Home", "$HOME `id` ₂"] {
        let root = scratch();
        let home = root.join(name);
        let bin = home.join("bin");
        std::fs::create_dir_all(&bin).unwrap();
        let ccd = bin.join("ccd");
        for (file, script) in [
            (bin.join("systemctl"), "#!/bin/sh\nexit 1\n"),
            (
                ccd.clone(),
                "#!/bin/sh\necho started\necho diagnostic >&2\n",
            ),
        ] {
            std::fs::write(&file, script).unwrap();
            std::fs::set_permissions(file, std::fs::Permissions::from_mode(0o755)).unwrap();
        }
        let state = home.join("cc");
        let install = Command::new(env!("CARGO_BIN_EXE_codeconnect"))
            .args(["daemon", "install"])
            .env("PATH", format!("{}:/usr/bin:/bin", bin.display()))
            .env("HOME", &home)
            .env("CODECONNECT_HOME", &state)
            .env("CODECONNECT_CCD_BIN", &ccd)
            .output()
            .expect("running codeconnect");
        let said = String::from_utf8_lossy(&install.stderr);
        assert_eq!(install.status.code(), Some(1), "{said}");
        let line = said
            .lines()
            .map(str::trim)
            .find(|l| l.starts_with("mkdir -p "))
            .unwrap_or_else(|| panic!("no hand-start line: {said}"));
        for _ in 0..2 {
            let shell = Command::new("/bin/sh")
                .args(["-c", &format!("{line}\nwait $!")])
                .current_dir(&root)
                .output()
                .expect("running /bin/sh");
            assert!(shell.status.success(), "{name}: {shell:?}");
        }
        let out = std::fs::read_to_string(state.join("logs/ccd.out.log"));
        let err = std::fs::read_to_string(state.join("logs/ccd.err.log"));
        let made: Vec<_> = std::fs::read_dir(&root)
            .unwrap()
            .flatten()
            .map(|e| e.file_name())
            .collect();
        std::fs::remove_dir_all(&root).unwrap();
        assert_eq!(
            out.ok().as_deref(),
            Some("started\nstarted\n"),
            "{name}: {line}"
        );
        assert_eq!(
            err.ok().as_deref(),
            Some("diagnostic\ndiagnostic\n"),
            "{name}: {line}"
        );
        assert_eq!(made, [std::ffi::OsString::from(name)], "{name}: {line}");
    }
}

#[test]
fn uninstall_without_systemd_says_there_is_no_service_to_remove() {
    let home = scratch();
    let run = uninstall(&home);
    std::fs::remove_dir_all(&home).unwrap();

    let said = String::from_utf8_lossy(&run.stderr);
    assert_eq!(run.status.code(), Some(1), "{said}");
    assert!(said.contains("no CodeConnect service to remove"), "{said}");
    assert!(said.contains("No medium found"), "{said}");
    assert!(
        said.contains("`codeconnect daemon status` shows its pid"),
        "{said}"
    );
}

#[test]
fn uninstall_out_of_reach_of_an_installed_unit_leaves_it_and_says_so() {
    let home = scratch();
    let unit = home.join(".config/systemd/user/com.codeconnect.ccd.service");
    std::fs::create_dir_all(unit.parent().unwrap()).unwrap();
    std::fs::write(&unit, "[Unit]\n").unwrap();
    let run = uninstall(&home);
    let kept = unit.exists();
    std::fs::remove_dir_all(&home).unwrap();

    let said = String::from_utf8_lossy(&run.stderr);
    assert_eq!(run.status.code(), Some(1), "{said}");
    assert!(!said.contains("no CodeConnect service to remove"), "{said}");
    assert!(said.contains("was left in place"), "{said}");
    assert!(kept, "the unit was removed: {said}");
}
