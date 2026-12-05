//! Keep the pre-send contents until Claude's conversation cut commits. The SDK owns the
//! forward restore. On failure (including restart) put back only regular files it could change.

use std::ffi::{CStr, CString};
use std::fs::{self, File, OpenOptions};
use std::io::{self, BufRead, BufReader, ErrorKind};
use std::os::fd::{AsRawFd, FromRawFd};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

#[derive(Serialize, Deserialize)]
struct Entry {
    path: PathBuf,
    parent_dev: u64,
    parent_ino: u64,
    mode: Option<u32>,
}

fn parent(path: &Path) -> io::Result<(File, CString)> {
    let invalid = || io::Error::new(ErrorKind::InvalidInput, "invalid checkpoint path");
    if !path.is_absolute() {
        return Err(invalid());
    }
    let dir = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY)
        .open(path.parent().ok_or_else(invalid)?)?;
    let name = CString::new(path.file_name().ok_or_else(invalid)?.as_bytes())?;
    Ok((dir, name))
}

fn open_at(dir: &File, name: &CStr, flags: i32) -> io::Result<File> {
    let fd = unsafe {
        libc::openat(
            dir.as_raw_fd(),
            name.as_ptr(),
            flags | libc::O_CLOEXEC | libc::O_NOFOLLOW | libc::O_NONBLOCK,
            0o600 as libc::c_uint,
        )
    };
    if fd == -1 {
        Err(io::Error::last_os_error())
    } else {
        Ok(unsafe { File::from_raw_fd(fd) })
    }
}

fn unlink(dir: &File, name: &CStr) -> io::Result<()> {
    if unsafe { libc::unlinkat(dir.as_raw_fd(), name.as_ptr(), 0) } == -1 {
        let err = io::Error::last_os_error();
        if err.kind() != ErrorKind::NotFound {
            return Err(err);
        }
    }
    Ok(())
}

pub(super) fn save(backup: &Path, paths: &[String]) -> io::Result<()> {
    fs::DirBuilder::new().mode(0o700).create(backup)?;
    let mut entries = Vec::new();
    for path in paths {
        let path = Path::new(path);
        let (dir, name) = parent(path)?;
        let meta = dir.metadata()?;
        let mode = match open_at(&dir, &name, libc::O_RDONLY) {
            Ok(mut input) => {
                let file = input.metadata()?;
                if !file.is_file() || file.nlink() != 1 {
                    continue;
                }
                let mut out = File::create(backup.join(entries.len().to_string()))?;
                io::copy(&mut input, &mut out)?;
                out.sync_all()?;
                Some(file.mode() & 0o7777)
            }
            Err(err) if err.kind() == ErrorKind::NotFound => None,
            Err(err) if err.raw_os_error() == Some(libc::ELOOP) => continue,
            Err(err) => return Err(err),
        };
        entries.push(Entry {
            path: path.into(),
            parent_dev: meta.dev(),
            parent_ino: meta.ino(),
            mode,
        });
    }
    let manifest = File::create(backup.join("pending"))?;
    serde_json::to_writer(&manifest, &entries)?;
    manifest.sync_all()?;
    fs::rename(backup.join("pending"), backup.join("files"))?;
    File::open(backup)?.sync_all()
}

fn same_contents(file: File, saved: File) -> io::Result<bool> {
    let (mut file, mut saved) = (BufReader::new(file), BufReader::new(saved));
    loop {
        let (a, b) = (file.fill_buf()?, saved.fill_buf()?);
        let len = a.len().min(b.len());
        if len == 0 {
            return Ok(a.is_empty() && b.is_empty());
        }
        if a[..len] != b[..len] {
            return Ok(false);
        }
        file.consume(len);
        saved.consume(len);
    }
}

pub(super) fn undo(backup: &Path) -> io::Result<()> {
    let manifest = match File::open(backup.join("files")) {
        Ok(file) => file,
        Err(err) if err.kind() == ErrorKind::NotFound => return Ok(()),
        Err(err) => return Err(err),
    };
    let entries: Vec<Entry> = serde_json::from_reader(manifest)?;
    for (index, entry) in entries.iter().enumerate() {
        let (dir, name) = parent(&entry.path)?;
        let meta = dir.metadata()?;
        if (meta.dev(), meta.ino()) != (entry.parent_dev, entry.parent_ino) {
            return Err(io::Error::other("a checkpoint directory moved"));
        }
        match open_at(&dir, &name, libc::O_RDONLY) {
            Ok(file) => {
                let meta = file.metadata()?;
                if !meta.is_file() || meta.nlink() != 1 {
                    continue;
                }
                if entry.mode == Some(meta.mode() & 0o7777)
                    && same_contents(file, File::open(backup.join(index.to_string()))?)?
                {
                    continue;
                }
            }
            Err(err) if err.kind() == ErrorKind::NotFound => {}
            Err(err) if err.raw_os_error() == Some(libc::ELOOP) => continue,
            Err(err) => return Err(err),
        }
        if let Some(mode) = entry.mode {
            let tmp = CString::new(format!(
                ".cc-rewind-{}",
                protocol::uid::new().map_err(io::Error::other)?
            ))?;
            let mut input = File::open(backup.join(index.to_string()))?;
            let mut out = open_at(&dir, &tmp, libc::O_CREAT | libc::O_EXCL | libc::O_WRONLY)?;
            let result = (|| {
                io::copy(&mut input, &mut out)?;
                out.set_permissions(fs::Permissions::from_mode(mode))?;
                out.sync_all()?;
                if unsafe {
                    libc::renameat(
                        dir.as_raw_fd(),
                        tmp.as_ptr(),
                        dir.as_raw_fd(),
                        name.as_ptr(),
                    )
                } == -1
                {
                    return Err(io::Error::last_os_error());
                }
                Ok(())
            })();
            if result.is_err() {
                unlink(&dir, &tmp)?;
            }
            result?;
        } else {
            unlink(&dir, &name)?;
        }
    }
    Ok(())
}
