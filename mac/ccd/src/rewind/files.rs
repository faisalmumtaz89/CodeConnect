//! Keep the pre-send contents until Claude's conversation cut commits. The SDK owns the
//! forward restore. On failure (including restart) put back only regular files it could change.

use std::ffi::{CStr, CString};
use std::fs::{self, File};
use std::io::{self, BufRead, BufReader, ErrorKind, Seek};
use std::os::fd::{AsRawFd, FromRawFd};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};
use std::path::{Component, Path, PathBuf};

use serde::{Deserialize, Serialize};

#[derive(Serialize, Deserialize)]
struct Entry {
    path: PathBuf,
    parent_dev: u64,
    parent_ino: u64,
    mode: Option<u32>,
    #[serde(default)]
    original: Option<(u64, i64, i64)>,
}

/// Open the session folder and every descendant directory without following a link.
struct Folder<'a> {
    root: &'a Path,
    canonical: PathBuf,
    dir: File,
}

impl<'a> Folder<'a> {
    fn open(root: &'a Path) -> io::Result<Self> {
        if !root.is_absolute() {
            return Err(io::Error::other("missing session folder"));
        }
        // macOS spells its system temporary and variable-data directories both ways.
        #[cfg(target_os = "macos")]
        let canonical =
            if root.starts_with("/tmp") || root.starts_with("/var") || root.starts_with("/etc") {
                Path::new("/private").join(root.strip_prefix("/").unwrap())
            } else {
                root.to_owned()
            };
        #[cfg(not(target_os = "macos"))]
        let canonical = root.to_owned();
        let mut dir = File::open("/")?;
        for component in canonical
            .strip_prefix("/")
            .map_err(io::Error::other)?
            .components()
        {
            let Component::Normal(part) = component else {
                return Err(io::Error::other("invalid session folder"));
            };
            dir = open_at(
                &dir,
                &CString::new(part.as_bytes())?,
                libc::O_RDONLY | libc::O_DIRECTORY,
            )?;
        }
        Ok(Self {
            root,
            canonical,
            dir,
        })
    }

    fn parent(&self, path: &Path) -> io::Result<(File, CString)> {
        let invalid = || {
            io::Error::new(
                ErrorKind::InvalidInput,
                "path is outside the session folder",
            )
        };
        let relative = path
            .strip_prefix(self.root)
            .or_else(|_| path.strip_prefix(&self.canonical))
            .map_err(|_| invalid())?;
        let mut parts = relative.components();
        let Some(Component::Normal(name)) = parts.next_back() else {
            return Err(invalid());
        };
        let mut dir = self.dir.try_clone()?;
        for component in parts {
            let Component::Normal(part) = component else {
                return Err(invalid());
            };
            dir = open_at(
                &dir,
                &CString::new(part.as_bytes())?,
                libc::O_RDONLY | libc::O_DIRECTORY,
            )?;
        }
        Ok((dir, CString::new(name.as_bytes())?))
    }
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

fn stat_at(dir: &File, name: &CStr) -> io::Result<Option<libc::stat>> {
    let mut stat = std::mem::MaybeUninit::uninit();
    // fstatat does not open the file for reading and never follows the last component.
    if unsafe {
        libc::fstatat(
            dir.as_raw_fd(),
            name.as_ptr(),
            stat.as_mut_ptr(),
            libc::AT_SYMLINK_NOFOLLOW,
        )
    } == 0
    {
        return Ok(Some(unsafe { stat.assume_init() }));
    }
    let err = io::Error::last_os_error();
    if err.kind() == ErrorKind::NotFound {
        Ok(None)
    } else {
        Err(err)
    }
}

#[cfg(target_os = "macos")]
fn copy_full(input: &File, out: &File) -> io::Result<()> {
    let flags = libc::COPYFILE_DATA | libc::COPYFILE_METADATA;
    if unsafe {
        libc::fcopyfile(
            input.as_raw_fd(),
            out.as_raw_fd(),
            std::ptr::null_mut(),
            flags,
        )
    } != 0
    {
        return Err(io::Error::last_os_error());
    }
    let src = input.metadata()?;
    let dst = out.metadata()?;
    if (src.uid(), src.gid(), src.mode()) != (dst.uid(), dst.gid(), dst.mode()) {
        return Err(io::Error::other(
            "could not preserve the file owner or permissions",
        ));
    }
    out.sync_all()
}

#[cfg(target_os = "linux")]
fn copy_full(mut input: &File, mut out: &File) -> io::Result<()> {
    use xattr::FileExt;
    let meta = input.metadata()?;
    io::copy(&mut input, &mut out)?;
    if (out.metadata()?.uid(), out.metadata()?.gid()) != (meta.uid(), meta.gid())
        && unsafe { libc::fchown(out.as_raw_fd(), meta.uid(), meta.gid()) } != 0
    {
        return Err(io::Error::last_os_error());
    }
    out.set_permissions(meta.permissions())?;
    // A new file may inherit a default POSIX ACL from its destination directory.
    for name in out.list_xattr()? {
        if input.get_xattr(&name)?.is_none() {
            out.remove_xattr(name)?;
        }
    }
    for name in input.list_xattr()? {
        let value = input
            .get_xattr(&name)?
            .ok_or_else(|| io::Error::other("file attributes changed"))?;
        out.set_xattr(name, &value)?;
    }
    out.set_times(
        fs::FileTimes::new()
            .set_accessed(meta.accessed()?)
            .set_modified(meta.modified()?),
    )?;
    out.sync_all()
}

fn named(path: &Path, err: io::Error) -> io::Error {
    io::Error::new(err.kind(), format!("{}: {err}", path.display()))
}

// Device, inode and change time distinguish replacements and metadata-only changes.
type Identity = (libc::dev_t, libc::ino_t, i64, i64);

type Observed = (u64, u64, Option<Identity>);

fn identity(stat: &libc::stat) -> Identity {
    (stat.st_dev, stat.st_ino, stat.st_ctime, stat.st_ctime_nsec)
}

fn capture(
    folder: &Folder<'_>,
    path: &Path,
    backup: Option<PathBuf>,
) -> io::Result<(Option<Entry>, String, Observed)> {
    let (dir, name) = folder.parent(path)?;
    let parent = dir.metadata()?;
    let stat = stat_at(&dir, &name)?;
    let observed = stat.as_ref().map(identity);
    let skipped = stat
        .as_ref()
        .is_some_and(|st| st.st_mode & libc::S_IFMT == libc::S_IFLNK);
    let mut entry = Entry {
        path: path.into(),
        parent_dev: parent.dev(),
        parent_ino: parent.ino(),
        mode: None,
        original: None,
    };

    let state = match stat {
        None => "absent".to_owned(),
        Some(st) if st.st_mode & libc::S_IFMT == libc::S_IFLNK => {
            format!("link:{}", st.st_ino)
        }
        Some(st) if st.st_mode & libc::S_IFMT == libc::S_IFREG && st.st_nlink == 1 => {
            let mut file = open_at(&dir, &name, libc::O_RDONLY)?;
            let meta = file.metadata()?;
            if !meta.is_file()
                || meta.nlink() != 1
                || meta.ino() != st.st_ino
                || meta.dev() != st.st_dev as u64
            {
                return Err(io::Error::other("file changed while opening it"));
            }
            entry.mode = Some(meta.mode() & 0o7777);
            entry.original = Some((meta.ino(), meta.ctime(), meta.ctime_nsec()));
            let hash = protocol::hash::sha256_reader_hex(&mut file)?;
            if let Some(backup) = backup {
                file.rewind()?;
                copy_full(&file, &File::create_new(backup)?)?;
            }
            let after = file.metadata()?;
            if (meta.ctime(), meta.ctime_nsec()) != (after.ctime(), after.ctime_nsec()) {
                return Err(io::Error::other("file changed while reading it"));
            }
            format!(
                "{}:{}:{}:{}:{hash}",
                meta.dev(),
                meta.ino(),
                meta.ctime(),
                meta.ctime_nsec()
            )
        }
        Some(_) => return Err(io::Error::other("not a regular single-link file")),
    };
    let confirmation =
        protocol::hash::sha256_hex(format!("{}:{}:{state}", parent.dev(), parent.ino()).as_bytes());
    Ok((
        (!skipped).then_some(entry),
        confirmation,
        (parent.dev(), parent.ino(), observed),
    ))
}

/// Read each confirmation from the same open file used for the rollback copy.
/// Publish the manifest only after every confirmation and backup succeeds.
pub(super) fn snapshot(
    root: &Path,
    paths: &[String],
    save: Option<(&Path, &[String])>,
) -> io::Result<Vec<String>> {
    let folder = Folder::open(root)?;
    if let Some((backup, expected)) = save {
        if paths.len() != expected.len() {
            return Err(io::Error::other(
                "Reopen the edit in an updated app to confirm the current files.",
            ));
        }
        fs::DirBuilder::new().mode(0o700).create(backup)?;
    }
    let mut entries = Vec::new();
    let mut confirmations = Vec::with_capacity(paths.len());
    let mut observed = Vec::new();
    for (index, path) in paths.iter().enumerate() {
        let path = Path::new(path);
        let destination = save.map(|(backup, _)| backup.join(entries.len().to_string()));
        let (entry, confirmation, state) =
            capture(&folder, path, destination).map_err(|e| named(path, e))?;
        if let Some((_, expected)) = save {
            if confirmation != expected[index] {
                return Err(named(
                    path,
                    io::Error::other("file changed since preview. Reopen the edit."),
                ));
            }
            observed.push(state);
        }
        confirmations.push(confirmation);
        entries.extend(entry);
    }
    if let Some((backup, _)) = save {
        // A large backup takes time. Check every parent and leaf again before making it recoverable.
        let current = Folder::open(root)?;
        for (path, state) in paths.iter().map(Path::new).zip(observed) {
            let (dir, name) = current.parent(path).map_err(|e| named(path, e))?;
            let parent = dir.metadata().map_err(|e| named(path, e))?;
            let leaf = stat_at(&dir, &name).map_err(|e| named(path, e))?;
            if (parent.dev(), parent.ino(), leaf.as_ref().map(identity)) != state {
                return Err(named(
                    path,
                    io::Error::other("file changed while keeping the current files"),
                ));
            }
        }
        let manifest = File::create_new(backup.join("pending"))?;
        serde_json::to_writer(&manifest, &entries)?;
        manifest.sync_all()?;
        fs::rename(backup.join("pending"), backup.join("files"))?;
        File::open(backup)?.sync_all()?;
    }
    Ok(confirmations)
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

pub(super) fn undo(root: &Path, backup: &Path) -> io::Result<()> {
    let manifest = match File::open(backup.join("files")) {
        Ok(file) => file,
        Err(err) if err.kind() == ErrorKind::NotFound => return Ok(()),
        Err(err) => return Err(err),
    };
    let entries: Vec<Entry> = serde_json::from_reader(manifest)?;
    let folder = Folder::open(root).map_err(|err| {
        io::Error::new(
            err.kind(),
            entries
                .iter()
                .map(|e| format!("{}: {err}", e.path.display()))
                .collect::<Vec<_>>()
                .join("\n"),
        )
    })?;
    let mut failures = Vec::new();
    for (index, entry) in entries.iter().enumerate() {
        if let Err(err) = put_back(&folder, &backup.join(index.to_string()), entry) {
            failures.push(named(&entry.path, err).to_string());
        }
    }
    if failures.is_empty() {
        Ok(())
    } else {
        Err(io::Error::other(failures.join("\n")))
    }
}

fn put_back(folder: &Folder<'_>, saved: &Path, entry: &Entry) -> io::Result<()> {
    let (dir, name) = folder.parent(&entry.path)?;
    let meta = dir.metadata()?;
    if (meta.dev(), meta.ino()) != (entry.parent_dev, entry.parent_ino) {
        return Err(io::Error::other("the original directory moved"));
    }
    if let Some(st) = stat_at(&dir, &name)? {
        if st.st_mode & libc::S_IFMT == libc::S_IFDIR {
            return Err(io::Error::other("a directory now occupies this path"));
        }
        if st.st_mode & libc::S_IFMT != libc::S_IFREG || st.st_nlink != 1 {
            return Err(io::Error::other(
                "a link or special file now occupies this path",
            ));
        }
        if let Some(original) = entry.original {
            if (st.st_ino, st.st_ctime, st.st_ctime_nsec) == original {
                return Ok(());
            }
        }
        // Older manifests contain only the data and mode. Keep an untouched original intact.
        if entry.original.is_none()
            && entry.mode == Some(u32::from(st.st_mode) & 0o7777)
            && same_contents(open_at(&dir, &name, libc::O_RDONLY)?, File::open(saved)?)?
        {
            return Ok(());
        }
    }
    if let Some(mode) = entry.mode {
        let tmp = CString::new(format!(
            ".cc-rewind-{}",
            protocol::uid::new().map_err(io::Error::other)?
        ))?;
        let mut input = File::open(saved)?;
        let mut out = open_at(&dir, &tmp, libc::O_CREAT | libc::O_EXCL | libc::O_WRONLY)?;
        let result = (|| {
            if entry.original.is_some() {
                copy_full(&input, &out)?;
            } else {
                io::copy(&mut input, &mut out)?;
                out.set_permissions(fs::Permissions::from_mode(mode))?;
                out.sync_all()?;
            }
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
    dir.sync_all()
}
