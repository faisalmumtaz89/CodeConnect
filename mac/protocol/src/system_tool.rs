//! Where the system's own programs are. Each is run from a fixed place, never looked up on `PATH`: a service manager
//! hands the daemon no shell's.

use std::path::{Path, PathBuf};

/// Where NixOS keeps every system program: its `/bin` and `/usr/bin` hold only `sh` and `env`.
pub const NIXOS: &str = "/run/current-system/sw/bin";

/// The system's `curl`.
pub fn curl() -> PathBuf {
    at("/usr/bin/curl")
}

/// The system's `tar`. Alpine's is busybox's, at `/bin/tar` and nowhere else; the other distributions but NixOS link
/// `/bin` into `/usr`.
pub fn tar() -> PathBuf {
    at(if cfg!(target_os = "macos") {
        "/usr/bin/tar"
    } else {
        "/bin/tar"
    })
}

/// The program at `usual`, or NixOS's of the same name where there is none.
pub fn at(usual: &str) -> PathBuf {
    among(Path::new(usual), Path::new(NIXOS))
}

fn among(usual: &Path, nixos: &Path) -> PathBuf {
    let other = nixos.join(usual.file_name().unwrap_or_default());
    if !usual.exists() && other.is_file() {
        return other;
    }
    usual.to_path_buf()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_program_is_nixos_s_only_where_the_usual_place_has_none() {
        let dir = std::env::temp_dir().join(format!(
            "protocol-system-tool-{}-{}",
            std::process::id(),
            crate::time::now_unix_ms()
        ));
        let (bin, nixos) = (dir.join("bin"), dir.join("sw"));
        for folder in [&bin, &nixos] {
            std::fs::create_dir_all(folder).unwrap();
        }
        let usual = bin.join("tar");
        assert_eq!(among(&usual, &nixos), usual, "neither: the usual one");
        std::fs::write(nixos.join("tar"), "").unwrap();
        assert_eq!(among(&usual, &nixos), nixos.join("tar"));
        std::fs::write(&usual, "").unwrap();
        assert_eq!(among(&usual, &nixos), usual);
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
