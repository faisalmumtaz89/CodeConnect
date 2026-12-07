//! The settings and project decisions shared by Claude accounts.
use serde_json::{Map, Value};
use std::fs;
use std::io::{self, Write};
use std::os::unix::fs::{symlink, MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

pub(super) const ENTRIES: &[&str] = &[
    "settings.json",
    "settings.local.json",
    "CLAUDE.md",
    "agents",
    "commands",
    "skills",
    "output-styles",
    "plugins",
];
const PROJECT: &[&str] = &[
    "mcpServers",
    "hasTrustDialogAccepted",
    "enabledMcpjsonServers",
    "disabledMcpjsonServers",
    "enableAllProjectMcpServers",
];

fn object(path: &Path) -> io::Result<Map<String, Value>> {
    match fs::read(path) {
        Ok(bytes) => Ok(serde_json::from_slice(&bytes)?),
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(Map::new()),
        Err(err) => Err(err),
    }
}

fn copy_fields(to: &mut Map<String, Value>, from: Option<&Map<String, Value>>, keys: &[&str]) {
    for &key in keys {
        if let Some(value) = from.and_then(|map| map.get(key)) {
            to.insert(key.into(), value.clone());
        } else {
            to.remove(key);
        }
    }
}

fn projected(
    mut own: Map<String, Value>,
    shared: &Map<String, Value>,
) -> io::Result<Map<String, Value>> {
    copy_fields(&mut own, Some(shared), &["mcpServers"]);
    let invalid = || {
        io::Error::new(
            io::ErrorKind::InvalidData,
            "invalid Claude project settings",
        )
    };
    let projects = shared
        .get("projects")
        .map(|v| v.as_object().ok_or_else(invalid))
        .transpose()?;
    if projects.is_none() && !own.contains_key("projects") {
        return Ok(own);
    }
    let entries = own
        .entry("projects")
        .or_insert_with(|| Value::Object(Map::new()))
        .as_object_mut()
        .ok_or_else(invalid)?;
    for (key, entry) in entries.iter_mut() {
        let source = projects.and_then(|p| p.get(key)).and_then(Value::as_object);
        copy_fields(entry.as_object_mut().ok_or_else(invalid)?, source, PROJECT);
    }
    for (key, entry) in projects.into_iter().flatten() {
        if !entries.contains_key(key) {
            let mut new = Map::new();
            copy_fields(
                &mut new,
                Some(entry.as_object().ok_or_else(invalid)?),
                PROJECT,
            );
            if !new.is_empty() {
                entries.insert(key.clone(), Value::Object(new));
            }
        }
    }
    Ok(own)
}

const STALE_LOCK: Duration = Duration::from_secs(10);

fn lock_profile(slot: &Path) -> io::Result<PathBuf> {
    let lock = slot.join(".claude.json.lock");
    match fs::create_dir(&lock) {
        Ok(()) => return Ok(lock),
        Err(e) if e.kind() == io::ErrorKind::AlreadyExists => match fs::symlink_metadata(&lock) {
            Ok(meta)
                if meta.is_dir()
                    && meta
                        .modified()
                        .ok()
                        .and_then(|mtime| SystemTime::now().duration_since(mtime).ok())
                        .is_some_and(|age| age > STALE_LOCK) =>
            {
                match fs::remove_dir(&lock) {
                    Ok(()) => {}
                    Err(err) if err.kind() == io::ErrorKind::NotFound => {}
                    Err(err) => return Err(err),
                }
            }
            Err(err) if err.kind() == io::ErrorKind::NotFound => {}
            _ => return Err(e),
        },
        Err(e) => return Err(e),
    }
    fs::create_dir(&lock)?;
    Ok(lock)
}

// The slot can acquire a local history or settings file before the shared directory contains it.
fn keep_local(slot: &Path, name: &str, source: &Path) -> io::Result<()> {
    let lock = lock_profile(slot)?;
    let result = (|| {
        let entry = slot.join(name);
        if fs::symlink_metadata(&entry)?.is_symlink() {
            return Ok(());
        }
        let local = slot.join(".codeconnect-local");
        match fs::create_dir(&local) {
            Ok(()) => (),
            Err(e)
                if e.kind() == io::ErrorKind::AlreadyExists
                    && fs::symlink_metadata(&local)?.is_dir() => {}
            Err(e) => return Err(e),
        }
        let saved = local.join(name);
        match fs::symlink_metadata(&saved) {
            Err(e) if e.kind() == io::ErrorKind::NotFound => (),
            Ok(_) => {
                return Err(io::Error::other(format!(
                    "An earlier copy of {name} is already saved in the account."
                )))
            }
            Err(e) => return Err(e),
        }
        fs::rename(&entry, saved)?;
        symlink(source, entry)
    })();
    result.and(fs::remove_dir(lock))
}

pub(super) fn share(slot: &Path, dir: &Path, profile: &Path) -> io::Result<()> {
    if fs::canonicalize(dir).ok() == Some(fs::canonicalize(slot)?) {
        return Err(io::Error::other(
            "The shared configuration points at this account",
        ));
    }
    let target = slot.join(".claude.json");
    for name in [".claude.json", ".config.json"] {
        match fs::symlink_metadata(slot.join(name)) {
            Ok(meta) if !meta.is_file() || meta.nlink() != 1 => {
                return Err(io::Error::other(
                    "Claude account profile must be a private file",
                ));
            }
            Ok(_) => (),
            Err(e) if e.kind() == io::ErrorKind::NotFound => (),
            Err(e) => return Err(e),
        }
    }
    for &name in ENTRIES {
        let source = dir.join(name);
        let destination = slot.join(name);
        match fs::read_link(&destination) {
            Ok(old) if old == source => (),
            Ok(_) if source.try_exists()? => {
                let temp = slot.join(protocol::uid::new().map_err(io::Error::other)?);
                symlink(source, &temp)?;
                if let Err(e) = fs::rename(&temp, destination) {
                    let _ = fs::remove_file(temp);
                    return Err(e);
                }
            }
            Ok(_) => fs::remove_file(destination)?,
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                if source.try_exists()? {
                    symlink(source, destination)?;
                }
            }
            Err(e) if e.kind() == io::ErrorKind::InvalidInput => {
                if source.try_exists()? {
                    keep_local(slot, name, &source)?;
                }
            }
            Err(e) => return Err(e),
        }
    }
    let shared = object(profile)?;
    let own = object(&target)?;
    if projected(own.clone(), &shared)? == own {
        return Ok(());
    }

    // Claude also takes this directory lock before replacing its global config.
    let temp = slot.join(format!(
        ".profile-{}",
        protocol::uid::new().map_err(io::Error::other)?
    ));
    let lock = lock_profile(slot)?;
    let result = (|| {
        let own = object(&target)?;
        let next = projected(own.clone(), &object(profile)?)?;
        if next != own {
            let mut file = fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(&temp)?;
            file.write_all(&serde_json::to_vec(&next)?)?;
            fs::rename(&temp, &target)?;
        }
        Ok(())
    })();
    let _ = fs::remove_file(temp);
    result.and(fs::remove_dir(lock))
}

/// A status read starts with no cached person, using the caller's original credential selector.
pub(super) struct Probe(std::path::PathBuf);

impl Probe {
    pub(super) fn new() -> io::Result<Self> {
        use std::os::unix::fs::DirBuilderExt;
        let path = std::env::temp_dir().join(format!(
            "cc-profile-{}",
            protocol::uid::new().map_err(io::Error::other)?
        ));
        fs::DirBuilder::new().mode(0o700).create(&path)?;
        Ok(Self(path))
    }

    fn command(
        &self,
        env: &std::collections::HashMap<std::ffi::OsString, std::ffi::OsString>,
        account: &super::AccountEnv,
        args: &[&std::ffi::OsStr],
    ) -> tokio::process::Command {
        use std::ffi::OsStr;
        let mut config = std::ffi::OsString::from("CLAUDE_CONFIG_DIR=");
        config.push(&self.0);
        let mut wrapped = vec![OsStr::new("/usr/bin/env"), config.as_os_str()];
        wrapped.extend_from_slice(args);
        crate::start_session::agent_command(env, Some(account), &wrapped)
    }

    pub(super) async fn status(
        &self,
        environment: &std::collections::HashMap<std::ffi::OsString, std::ffi::OsString>,
        account: &super::AccountEnv,
        claude: &Path,
        wait: std::time::Duration,
    ) -> Option<(std::process::ExitStatus, Value)> {
        use std::{ffi::OsStr, process::Stdio};
        let mut command = self.command(
            environment,
            account,
            &[claude.as_os_str(), OsStr::new("auth"), OsStr::new("status")],
        );
        command
            .current_dir(&self.0)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        let output = crate::start_session::agent_output(command, wait).await?;
        Some((
            output.status,
            crate::start_session::auth_status_object(&output.stdout)?,
        ))
    }

    pub(super) async fn wait_for_person(
        &self,
        environment: &std::collections::HashMap<std::ffi::OsString, std::ffi::OsString>,
        account: &super::AccountEnv,
        claude: &Path,
        email: Option<&str>,
    ) -> Option<(String, String)> {
        use std::{ffi::OsStr, process::Stdio, time::Duration};
        use tokio::io::AsyncWriteExt;
        let mut args = vec![claude.as_os_str()];
        args.extend(
            [
                "--output-format",
                "stream-json",
                "--verbose",
                "--input-format",
                "stream-json",
                "--setting-sources=",
                "--restricted",
            ]
            .map(OsStr::new),
        );
        let mut cmd = self.command(environment, account, &args);
        cmd.current_dir(&self.0)
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        let mut child = crate::spawn::spawn(&mut cmd).ok()?;
        let deadline = tokio::time::Instant::now() + Duration::from_secs(4);
        let result = tokio::time::timeout_at(deadline, async {
            child.stdin.as_mut()?.write_all(b"{\"type\":\"control_request\",\"request_id\":\"1\",\"request\":{\"subtype\":\"initialize\"}}\n").await.ok()?;
            loop {
                if self.person(email).is_some() { break; }
                if child.try_wait().ok()?.is_some() { return None; }
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
            Some(())
        }).await.ok().flatten();
        crate::start_session::end_agent(&mut child).await;
        result?;
        let remaining = deadline.checked_duration_since(tokio::time::Instant::now())?;
        let (exit, confirmed) = self.status(environment, account, claude, remaining).await?;
        if !exit.success() || confirmed["loggedIn"] != true {
            return None;
        }
        self.person(Some(confirmed["email"].as_str()?))
    }

    pub(super) fn person(&self, expected: Option<&str>) -> Option<(String, String)> {
        let config = object(&self.0.join(".claude.json")).ok()?;
        let profile = config.get("oauthAccount")?;
        let email = profile["emailAddress"].as_str()?.trim();
        let id = profile["accountUuid"].as_str()?.trim();
        (!id.is_empty()
            && !email.is_empty()
            && expected.is_none_or(|other| email.eq_ignore_ascii_case(other)))
        .then(|| (id.into(), email.into()))
    }
}

impl Drop for Probe {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}
