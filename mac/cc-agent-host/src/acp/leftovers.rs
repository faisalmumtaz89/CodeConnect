//! Process-group cleanup for background subprocesses left behind by an ACP agent.

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
use tokio::process::Command;

/// Find any processes still alive in the host's process group (excluding the host itself).
async fn leftovers() -> Vec<i32> {
    let my_pid = std::process::id() as i32;
    #[cfg(unix)]
    {
        // Only reap processes in our own process group if we lead it.
        if unsafe { libc::getpgrp() } != my_pid {
            return Vec::new();
        }
    }
    #[cfg(target_os = "linux")]
    {
        let mut pids = Vec::new();
        let Ok(entries) = std::fs::read_dir("/proc") else {
            return pids;
        };
        for entry in entries.flatten() {
            let name = entry.file_name();
            let Some(pid) = name.to_str().and_then(|s| s.parse::<i32>().ok()) else {
                continue;
            };
            if pid <= 0 || pid == my_pid {
                continue;
            }
            let Ok(stat) = std::fs::read_to_string(entry.path().join("stat")) else {
                continue;
            };
            let Some(rparen) = stat.rfind(')') else {
                continue;
            };
            let rest = stat[rparen + 1..].trim_start();
            // Fields after `(comm)`: state(0), ppid(1), pgrp(2)
            let mut fields = rest.split_ascii_whitespace();
            let state = fields.next();
            let _ppid = fields.next();
            let pgrp = fields.next().and_then(|s| s.parse::<i32>().ok());
            if pgrp == Some(my_pid) && state != Some("Z") {
                pids.push(pid);
            }
        }
        pids
    }
    #[cfg(target_os = "macos")]
    {
        let mut pids = vec![0i32; 16];
        loop {
            let count = unsafe {
                libc::proc_listpgrppids(
                    my_pid,
                    pids.as_mut_ptr().cast(),
                    std::mem::size_of_val(&pids[..]) as i32,
                )
            }
            .max(0) as usize;
            if count < pids.len() {
                pids.truncate(count);
                pids.retain(|&pid| pid > 0 && pid != my_pid);
                return pids;
            }
            pids.resize(pids.len() * 2, 0);
        }
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    {
        let Ok(out) = Command::new("/bin/ps")
            .args(["-A", "-o", "pid=,pgid=,state=,comm="])
            .output()
            .await
        else {
            return Vec::new();
        };
        let text = String::from_utf8_lossy(&out.stdout);
        let mut pids = Vec::new();
        for line in text.lines() {
            let mut parts = line.split_whitespace();
            let (Some(pid_s), Some(pgid_s), Some(state), Some(comm)) =
                (parts.next(), parts.next(), parts.next(), parts.next())
            else {
                continue;
            };
            let (Ok(pid), Ok(pgid)) = (pid_s.parse::<i32>(), pgid_s.parse::<i32>()) else {
                continue;
            };
            if pid > 0
                && pgid == my_pid
                && pid != my_pid
                && !state.starts_with('Z')
                && comm.rsplit('/').next() != Some("ps")
            {
                pids.push(pid);
            }
        }
        pids
    }
}

/// Terminate any lingering descendants in our process group (SIGTERM -> grace period -> SIGKILL)
/// before reporting `Exited` to `ccd`.
pub(super) async fn end_leftovers() {
    let signal_all = |pids: &[i32], sig: i32| {
        #[cfg(unix)]
        for &pid in pids {
            if pid > 0 {
                unsafe {
                    if libc::getpgid(pid) != std::process::id() as i32 {
                        continue;
                    }
                    libc::kill(pid, sig);
                }
            }
        }
    };
    let initial = leftovers().await;
    if initial.is_empty() {
        return;
    }
    signal_all(&initial, libc::SIGTERM);
    for _ in 0..20 {
        if leftovers().await.is_empty() {
            return;
        }
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    }
    let remaining = leftovers().await;
    signal_all(&remaining, libc::SIGKILL);
}
