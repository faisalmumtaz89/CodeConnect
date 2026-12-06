//! Copilot tokens are keyed by the credential slot so a reconnect can be staged independently.
use crate::secret::Redacted;
use std::io;

const SERVICE: &str = "com.codeconnect.copilot";

#[cfg(target_os = "macos")]
mod keyring {
    use super::*;
    use security_framework::{base::Error, passwords};

    fn error(e: Error) -> io::Error {
        if e.code() == -25300 {
            io::ErrorKind::NotFound.into()
        } else {
            io::Error::other(e)
        }
    }

    pub(super) fn read(slot: &str) -> io::Result<Vec<u8>> {
        passwords::get_generic_password(SERVICE, slot).map_err(error)
    }

    pub(super) fn store(slot: &str, token: &str) -> io::Result<()> {
        passwords::set_generic_password(SERVICE, slot, token.as_bytes()).map_err(error)
    }

    pub(super) fn remove(slot: &str) -> io::Result<()> {
        match passwords::delete_generic_password(SERVICE, slot).map_err(error) {
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
            other => other,
        }
    }
}

#[cfg(target_os = "linux")]
mod keyring {
    use super::*;
    use std::io::Write;
    use std::process::{Command, Stdio};

    fn command(verb: &str, slot: &str) -> Command {
        let mut cmd = Command::new("/usr/bin/secret-tool");
        cmd.arg(verb);
        if verb == "store" {
            cmd.arg("--label=CodeConnect Copilot");
        }
        cmd.args(["service", SERVICE, "slot", slot])
            .stderr(Stdio::null());
        cmd
    }

    pub(super) fn read(slot: &str) -> io::Result<Vec<u8>> {
        let output = command("lookup", slot).output()?;
        if !output.status.success() {
            return Err(io::Error::other("Copilot token unavailable"));
        }
        Ok(output.stdout)
    }

    pub(super) fn store(slot: &str, token: &str) -> io::Result<()> {
        let mut child = command("store", slot)
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .spawn()?;
        let write = child
            .stdin
            .take()
            .expect("piped input")
            .write_all(token.as_bytes());
        let status = child.wait()?;
        write?;
        if status.success() {
            Ok(())
        } else {
            Err(io::Error::other("Could not save the Copilot token"))
        }
    }

    pub(super) fn remove(slot: &str) -> io::Result<()> {
        let output = command("clear", slot).stderr(Stdio::piped()).output()?;
        if output.status.success() || (output.status.code() == Some(1) && output.stderr.is_empty())
        {
            Ok(())
        } else {
            Err(io::Error::other("Could not remove the Copilot token"))
        }
    }
}

pub fn token(slot: &str) -> io::Result<Redacted> {
    let bytes = keyring::read(slot)?;
    let token = String::from_utf8(bytes).map_err(|_| io::Error::other("Invalid Copilot token"))?;
    Ok(token.trim_end().into())
}

pub fn store(slot: &str, token: &Redacted) -> io::Result<()> {
    keyring::store(slot, token.expose())
}

pub fn remove(slot: &str) -> io::Result<()> {
    keyring::remove(slot)
}
