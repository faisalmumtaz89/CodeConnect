//! Files a person sends a session's agent (minor 50, `put_file`).
//!
//! An upload lands under `~/.codeconnect/uploads/<session_uid>/<upload_id>/<name>`, never in
//! the run's folder. It is bound to the connection and the run of its first chunk, written to
//! [`PART`] in its own folder as its chunks arrive in order, and renamed to `<name>` at exactly the size
//! its first chunk named. A message on that connection attaches it by id: from then it is the
//! message's ([`Uploads::claim`]), and the agent reads it at its path, which the message
//! carries as a line of its text ([`attached`]). An upload no message attached is removed
//! when its connection closes; a run's whole folder goes with the run.
//!
//! An upload sent before its run exists, for a start in the start box, names no session: it is
//! held under [`PENDING`], its connection's alone, and the start that attaches it moves it into
//! the new run's folder by rename, under the same id, before the run's first message is written
//! ([`Uploads::adopt`]).
//!
//! The daemon enforces every bound here; a client's own checks are a courtesy to the person.

use std::collections::{HashMap, HashSet};
use std::io::Write;
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Condvar, Mutex};

use protocol::ws::{MAX_ATTACHMENTS, MAX_UPLOAD_BYTES, MAX_UPLOAD_CHUNK_BYTES};

/// The longest file name an upload may have, in bytes.
pub const MAX_NAME_BYTES: usize = 255;

/// What an upload is written to in its own folder until it is whole: one name, so a person's
/// file name of any allowed length fits beside it, and no name an upload may have, since none
/// starts with a dot.
const PART: &str = ".part";

/// The folder, in place of a run's uid, of uploads sent before their run exists: no run's uid
/// starts with a dot.
pub const PENDING: &str = ".pending";

/// The uploads a start attaches: sent from `connection` before the run was named, in order.
#[derive(Clone, Copy, Default)]
pub struct Pending<'a> {
    pub connection: u64,
    pub ids: &'a [String],
}

/// Where uploads live: `~/.codeconnect/uploads`.
pub fn root() -> PathBuf {
    protocol::root_dir().join("uploads")
}

/// `session_uid`'s folder under `root`, made `0700` when it is not there yet: the one folder its
/// Claude is given to read beside its own (`additionalDirectories`).
pub fn session_folder(root: &Path, session_uid: &str) -> std::io::Result<PathBuf> {
    let folder = root.join(session_uid);
    protocol::fsperm::private_dir(&folder)?;
    Ok(folder)
}

/// Async twin of [`session_folder`] that runs directory creation off Tokio worker threads.
pub async fn session_folder_async(root: PathBuf, session_uid: String) -> std::io::Result<PathBuf> {
    tokio::task::spawn_blocking(move || session_folder(&root, &session_uid))
        .await
        .map_err(std::io::Error::other)?
}

/// Remove `session_uid`'s uploads, with its run.
pub fn remove_session(root: &Path, session_uid: &str) {
    match std::fs::remove_dir_all(root.join(session_uid)) {
        Ok(()) => {}
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
        Err(err) => crate::log_error!("could not remove {session_uid}'s uploads: {err}"),
    }
}

/// Remove the start box's uploads no start took, when ccd starts: each was its connection's,
/// and no connection outlives the process that held it.
pub fn remove_pending(root: &Path) {
    remove_session(root, PENDING);
}

/// The line before a message's attached files' paths ([`attached`]).
pub const ATTACHED: &str = "Attached:";

/// `text` with each attached file's path on a line after [`ATTACHED`], as the agent is sent it.
pub fn attached(text: String, paths: &[PathBuf]) -> String {
    if paths.is_empty() {
        return text;
    }
    let mut lines = String::from(ATTACHED);
    for path in paths {
        lines.push('\n');
        lines.push_str(&path.to_string_lossy());
    }
    if text.is_empty() {
        lines
    } else {
        format!("{text}\n\n{lines}")
    }
}

/// One path component a person's device chose: not empty, not starting with a dot, no
/// separator, no control character (a name is a line of the agent's message), at most
/// [`MAX_NAME_BYTES`].
fn is_component(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= MAX_NAME_BYTES
        && !value.starts_with('.')
        && !value
            .chars()
            .any(|c| c == '/' || c == '\\' || c.is_control())
}

enum UploadPhase {
    /// Receiving chunks; owns the open `.part` file handle.
    Open(std::fs::File),
    /// A chunk write or final rename is executing off-lock. If `discard` is set
    /// by connection close or session removal while busy, the active writer
    /// cleans up the directory and entry when its I/O completes.
    Busy { discard: bool },
    /// An `adopt` rename from `.pending` into `target_session` is executing
    /// off-lock.
    Adopting {
        target_session: String,
        /// Connection closed while adopting: discard only if adopt fails and rolls back to `.pending`.
        discard_on_fail: bool,
        /// Target session (or `.pending`) is being deleted: discard even if rename succeeded.
        session_removed: bool,
    },
    /// All bytes received and renamed to `<name>`.
    Complete,
    /// Directory removal is executing off-lock; the key stays reserved until
    /// `remove_dir_all` finishes so same-`upload_id` reuse cannot race removal.
    Deleting,
}

struct Upload {
    generation: u64,
    connection: u64,
    session_uid: String,
    name: String,
    size: u64,
    received: u64,
    phase: UploadPhase,
    /// A message attached it: no connection's close removes it.
    claimed: bool,
}

#[derive(Default)]
struct UploadsState {
    next_generation: u64,
    entries: HashMap<String, Upload>,
    /// Sessions currently undergoing `remove_session`: serializes concurrent
    /// session removals and rejects new uploads or adoptions into those
    /// sessions until directory removal completes.
    deleting_sessions: HashSet<String>,
}

/// Every upload this daemon holds, by id.
#[derive(Clone, Default)]
pub struct Uploads {
    held: Arc<Mutex<UploadsState>>,
    /// Notified whenever an upload leaves `Busy`/`Adopting`/`Deleting` or a
    /// session finishes deletion so `remove_session` waits out concurrent I/O
    /// before calling `remove_dir_all`.
    phase_changed: Arc<Condvar>,
}

struct DiscardItem {
    id: String,
    generation: u64,
    session_uid: String,
    file: Option<std::fs::File>,
}

fn touches_session(upload: &Upload, session_uid: &str) -> bool {
    upload.session_uid == session_uid
        || matches!(
            &upload.phase,
            UploadPhase::Adopting { target_session, .. } if target_session == session_uid
        )
}

impl Uploads {
    fn remove_if_generation(&self, upload_id: &str, generation: u64) {
        let removed = {
            let mut held = self.held.lock().unwrap();
            if held
                .entries
                .get(upload_id)
                .is_some_and(|upload| upload.generation == generation)
            {
                held.entries.remove(upload_id);
                true
            } else {
                false
            }
        };
        if removed {
            self.phase_changed.notify_all();
        }
    }

    fn finish_discard_one(&self, root: &Path, session_uid: &str, upload_id: &str, generation: u64) {
        remove_upload_dir(root, session_uid, upload_id);
        self.remove_if_generation(upload_id, generation);
    }

    fn mark_deleting_and_discard(
        &self,
        root: &Path,
        session_uid: &str,
        upload_id: &str,
        generation: u64,
    ) {
        {
            let mut held = self.held.lock().unwrap();
            if let Some(upload) = held.entries.get_mut(upload_id) {
                if upload.generation == generation {
                    upload.phase = UploadPhase::Deleting;
                }
            }
        }
        self.finish_discard_one(root, session_uid, upload_id, generation);
    }

    fn take_connection_discards(&self, connection: u64) -> Vec<DiscardItem> {
        let mut held = self.held.lock().unwrap();
        let mut items = Vec::new();
        for (id, upload) in held.entries.iter_mut() {
            if upload.connection != connection || upload.claimed {
                continue;
            }
            match &mut upload.phase {
                UploadPhase::Open(_) | UploadPhase::Complete => {
                    let prev = std::mem::replace(&mut upload.phase, UploadPhase::Deleting);
                    let file = match prev {
                        UploadPhase::Open(file) => Some(file),
                        _ => None,
                    };
                    items.push(DiscardItem {
                        id: id.clone(),
                        generation: upload.generation,
                        session_uid: upload.session_uid.clone(),
                        file,
                    });
                }
                UploadPhase::Busy { discard } => {
                    *discard = true;
                }
                UploadPhase::Adopting {
                    discard_on_fail, ..
                } => {
                    *discard_on_fail = true;
                }
                UploadPhase::Deleting => {}
            }
        }
        items
    }

    fn finish_discards(&self, root: &Path, items: Vec<DiscardItem>) {
        // Close file descriptors and remove directories strictly off-lock.
        for mut item in items {
            drop(item.file.take());
            remove_upload_dir(root, &item.session_uid, &item.id);
            self.remove_if_generation(&item.id, item.generation);
        }
    }

    /// Write one chunk of `upload_id` for `session_uid`, from `connection`: the bytes held after
    /// it, or why it was refused, the upload then removed.
    #[allow(clippy::too_many_arguments)]
    pub fn put(
        &self,
        root: &Path,
        connection: u64,
        session_uid: &str,
        upload_id: &str,
        name: &str,
        size: u64,
        offset: u64,
        data: &[u8],
    ) -> Result<u64, String> {
        if !is_component(upload_id) || !is_component(name) {
            return Err("an upload's id and name are each one file name".into());
        }
        enum PutPlan {
            Create {
                generation: u64,
            },
            Append {
                generation: u64,
                file: std::fs::File,
                received: u64,
            },
            RefuseAndDiscard {
                generation: u64,
                session_uid: String,
                file: Option<std::fs::File>,
                reason: String,
            },
        }

        let plan = {
            let mut held = self.held.lock().unwrap();
            if held.deleting_sessions.contains(session_uid) {
                return Err("that session's uploads are being removed".into());
            }
            match held.entries.get_mut(upload_id) {
                None => {
                    if offset != 0 {
                        return Err("an upload starts at offset 0".into());
                    }
                    if size > MAX_UPLOAD_BYTES {
                        return Err(format!("a file is at most {MAX_UPLOAD_BYTES} bytes"));
                    }
                    if data.len() > MAX_UPLOAD_CHUNK_BYTES || data.len() as u64 > size {
                        return Err(format!("a chunk is at most {MAX_UPLOAD_CHUNK_BYTES} bytes"));
                    }
                    let generation = held.next_generation;
                    held.next_generation = held.next_generation.wrapping_add(1);
                    held.entries.insert(
                        upload_id.to_string(),
                        Upload {
                            generation,
                            connection,
                            session_uid: session_uid.to_string(),
                            name: name.to_string(),
                            size,
                            received: 0,
                            phase: UploadPhase::Busy { discard: false },
                            claimed: false,
                        },
                    );
                    PutPlan::Create { generation }
                }
                Some(upload) if matches!(upload.phase, UploadPhase::Deleting) => {
                    return Err("that upload is being removed".into());
                }
                Some(upload)
                    if upload.connection != connection || upload.session_uid != session_uid =>
                {
                    // Another connection's or run's upload under this id: refused, and left alone.
                    return Err("that upload is not this connection's".into());
                }
                Some(upload)
                    if matches!(
                        upload.phase,
                        UploadPhase::Complete | UploadPhase::Adopting { .. }
                    ) =>
                {
                    return Err("that upload is already complete".into());
                }
                Some(upload) if matches!(upload.phase, UploadPhase::Busy { .. }) => {
                    return Err("another chunk of that upload is in flight".into());
                }
                Some(upload) => {
                    let refused = if upload.name != name || upload.size != size {
                        Some("an upload's name and size are its first chunk's".to_string())
                    } else if offset != upload.received {
                        Some(format!(
                            "the next chunk starts at {}, not {offset}",
                            upload.received
                        ))
                    } else if data.len() > MAX_UPLOAD_CHUNK_BYTES
                        || upload.received + data.len() as u64 > upload.size
                    {
                        Some(format!(
                            "a chunk is at most {MAX_UPLOAD_CHUNK_BYTES} bytes and ends within the file"
                        ))
                    } else {
                        None
                    };
                    if let Some(reason) = refused {
                        let prev = std::mem::replace(&mut upload.phase, UploadPhase::Deleting);
                        let file = match prev {
                            UploadPhase::Open(file) => Some(file),
                            _ => None,
                        };
                        PutPlan::RefuseAndDiscard {
                            generation: upload.generation,
                            session_uid: upload.session_uid.clone(),
                            file,
                            reason,
                        }
                    } else {
                        let prev = std::mem::replace(
                            &mut upload.phase,
                            UploadPhase::Busy { discard: false },
                        );
                        let UploadPhase::Open(file) = prev else {
                            unreachable!("checked Open above");
                        };
                        PutPlan::Append {
                            generation: upload.generation,
                            file,
                            received: upload.received,
                        }
                    }
                }
            }
        };

        let (generation, mut file, received) = match plan {
            PutPlan::RefuseAndDiscard {
                generation,
                session_uid,
                file,
                reason,
            } => {
                drop(file);
                self.finish_discard_one(root, &session_uid, upload_id, generation);
                return Err(reason);
            }
            PutPlan::Create { generation } => match create(root, session_uid, upload_id) {
                Ok(file) => (generation, file, 0),
                Err(err) => {
                    self.remove_if_generation(upload_id, generation);
                    return Err(format!("could not keep the file: {err}"));
                }
            },
            PutPlan::Append {
                generation,
                file,
                received,
            } => (generation, file, received),
        };

        if let Err(err) = file.write_all(data) {
            drop(file);
            self.mark_deleting_and_discard(root, session_uid, upload_id, generation);
            return Err(format!("could not keep the file: {err}"));
        }

        let new_received = received + data.len() as u64;
        let finished = new_received == size;
        let next_phase = if finished {
            drop(file);
            let folder = root.join(session_uid).join(upload_id);
            if let Err(err) = std::fs::rename(folder.join(PART), folder.join(name)) {
                self.mark_deleting_and_discard(root, session_uid, upload_id, generation);
                return Err(format!("could not keep the file: {err}"));
            }
            UploadPhase::Complete
        } else {
            UploadPhase::Open(file)
        };

        let deferred_phase = {
            let mut held = self.held.lock().unwrap();
            match held.entries.get_mut(upload_id) {
                Some(upload) if upload.generation == generation => {
                    let discard = matches!(upload.phase, UploadPhase::Busy { discard: true });
                    if discard {
                        upload.phase = UploadPhase::Deleting;
                        Some(next_phase)
                    } else {
                        upload.received = new_received;
                        upload.phase = next_phase;
                        None
                    }
                }
                _ => Some(next_phase),
            }
        };

        if let Some(discarded) = deferred_phase {
            drop(discarded);
            self.finish_discard_one(root, session_uid, upload_id, generation);
            return Err("the connection or session closed".into());
        }
        self.phase_changed.notify_all();
        Ok(new_received)
    }

    /// Attach `ids`, in order, to a message from `connection` to `session_uid`'s run: their
    /// paths, or why none was attached. Each must be complete and this run's, and either this
    /// connection's own or already attached by a message (a retry). From here no connection's
    /// close removes them.
    pub fn claim(
        &self,
        root: &Path,
        connection: u64,
        session_uid: &str,
        ids: &[String],
    ) -> Result<Vec<PathBuf>, String> {
        if ids.len() > MAX_ATTACHMENTS {
            return Err(format!(
                "a message attaches at most {MAX_ATTACHMENTS} files"
            ));
        }
        let mut held = self.held.lock().unwrap();
        let mut paths = Vec::with_capacity(ids.len());
        for (index, id) in ids.iter().enumerate() {
            if ids[..index].contains(id) {
                return Err(format!("{id} is attached twice"));
            }
            let Some(upload) = held.entries.get(id) else {
                return Err(format!("{id} is not an upload this computer holds"));
            };
            if matches!(upload.phase, UploadPhase::Deleting) {
                return Err(format!("{id} is not an upload this computer holds"));
            }
            if upload.session_uid != session_uid {
                return Err(format!("{id} was sent for another session"));
            }
            if !matches!(upload.phase, UploadPhase::Complete) {
                return Err(format!("{id} is not complete"));
            }
            if !upload.claimed && upload.connection != connection {
                return Err(format!("{id} is another connection's"));
            }
            paths.push(root.join(session_uid).join(id).join(&upload.name));
        }
        for id in ids {
            held.entries.get_mut(id).expect("checked above").claimed = true;
        }
        Ok(paths)
    }

    /// Give the start's `pending` uploads to the run `session_uid`, which is not yet recorded: each
    /// moved by rename from [`PENDING`] into the run's folder, and attached. Their new paths, or
    /// why none was given, every one of them then where it was. Each must be complete,
    /// unattached, pending and `pending`'s connection's.
    pub fn adopt(
        &self,
        root: &Path,
        pending: Pending<'_>,
        session_uid: &str,
    ) -> Result<Vec<PathBuf>, String> {
        let ids = pending.ids;
        if ids.is_empty() {
            return Ok(Vec::new());
        }
        if ids.len() > MAX_ATTACHMENTS {
            return Err(format!("a start attaches at most {MAX_ATTACHMENTS} files"));
        }
        let reserved: Vec<(String, u64, String)> = {
            let mut held = self.held.lock().unwrap();
            if held.deleting_sessions.contains(session_uid)
                || held.deleting_sessions.contains(PENDING)
            {
                return Err("that session's uploads are being removed".into());
            }
            for (index, id) in ids.iter().enumerate() {
                if ids[..index].contains(id) {
                    return Err(format!("{id} is attached twice"));
                }
                match held.entries.get(id) {
                    Some(upload)
                        if upload.session_uid == PENDING
                            && upload.connection == pending.connection
                            && matches!(upload.phase, UploadPhase::Complete)
                            && !upload.claimed => {}
                    _ => {
                        return Err(format!(
                            "{id} is not a finished upload this start may attach"
                        ))
                    }
                }
            }
            let mut reserved = Vec::with_capacity(ids.len());
            for id in ids {
                let upload = held.entries.get_mut(id).expect("checked above");
                upload.phase = UploadPhase::Adopting {
                    target_session: session_uid.to_string(),
                    discard_on_fail: false,
                    session_removed: false,
                };
                reserved.push((id.clone(), upload.generation, upload.name.clone()));
            }
            reserved
        };

        let restore_on_error = |err: String| -> Result<Vec<PathBuf>, String> {
            let mut to_discard = Vec::new();
            {
                let mut held = self.held.lock().unwrap();
                let pending_deleting = held.deleting_sessions.contains(PENDING);
                for (id, generation, _) in &reserved {
                    if let Some(upload) = held.entries.get_mut(id) {
                        if upload.generation == *generation {
                            let discard = matches!(
                                upload.phase,
                                UploadPhase::Adopting {
                                    discard_on_fail: true,
                                    ..
                                }
                            ) || pending_deleting;
                            if discard {
                                upload.phase = UploadPhase::Deleting;
                                to_discard.push(DiscardItem {
                                    id: id.clone(),
                                    generation: *generation,
                                    session_uid: PENDING.to_string(),
                                    file: None,
                                });
                            } else {
                                upload.phase = UploadPhase::Complete;
                            }
                        }
                    }
                }
            }
            if !to_discard.is_empty() {
                self.finish_discards(root, to_discard);
            } else {
                self.phase_changed.notify_all();
            }
            Err(err)
        };

        let folder = match session_folder(root, session_uid) {
            Ok(folder) => folder,
            Err(err) => {
                return restore_on_error(format!(
                    "could not make the session's uploads folder: {err}"
                ));
            }
        };
        for (index, (id, _, _)) in reserved.iter().enumerate() {
            if let Err(err) = std::fs::rename(root.join(PENDING).join(id), folder.join(id)) {
                // Every one moved so far goes back, so a refused start leaves them all pending.
                for (moved, _, _) in &reserved[..index] {
                    let _ = std::fs::rename(folder.join(moved), root.join(PENDING).join(moved));
                }
                return restore_on_error(format!("could not move {id} to the session: {err}"));
            }
        }

        let mut paths = Vec::with_capacity(reserved.len());
        let mut removed_discards = Vec::new();
        {
            let mut held = self.held.lock().unwrap();
            let target_removed = held.deleting_sessions.contains(session_uid)
                || reserved.iter().any(|(id, generation, _)| {
                    held.entries.get(id).is_some_and(|upload| {
                        upload.generation == *generation
                            && matches!(
                                upload.phase,
                                UploadPhase::Adopting {
                                    session_removed: true,
                                    ..
                                }
                            )
                    })
                });
            if target_removed {
                for (id, generation, _) in reserved {
                    if let Some(upload) = held.entries.get_mut(&id) {
                        if upload.generation == generation {
                            upload.session_uid = session_uid.to_string();
                            upload.phase = UploadPhase::Deleting;
                            removed_discards.push(DiscardItem {
                                id,
                                generation,
                                session_uid: session_uid.to_string(),
                                file: None,
                            });
                        }
                    }
                }
            } else {
                for (id, generation, name) in reserved {
                    if let Some(upload) = held.entries.get_mut(&id) {
                        if upload.generation == generation {
                            upload.session_uid = session_uid.to_string();
                            upload.claimed = true;
                            upload.phase = UploadPhase::Complete;
                        }
                    }
                    paths.push(folder.join(id).join(name));
                }
            }
        }
        if !removed_discards.is_empty() {
            self.finish_discards(root, removed_discards);
            return Err("that session's uploads were removed".into());
        }
        self.phase_changed.notify_all();
        Ok(paths)
    }

    /// Async twin of [`adopt`] that moves pending uploads off Tokio worker threads.
    pub async fn adopt_async(
        &self,
        root: PathBuf,
        connection: u64,
        ids: Vec<String>,
        session_uid: String,
    ) -> Result<Vec<PathBuf>, String> {
        if ids.is_empty() {
            return Ok(Vec::new());
        }
        let this = self.clone();
        tokio::task::spawn_blocking(move || {
            this.adopt(
                &root,
                Pending {
                    connection,
                    ids: &ids,
                },
                &session_uid,
            )
        })
        .await
        .map_err(|err| format!("could not move the start's uploads: {err}"))?
    }

    /// `connection` closed: remove every upload of its that no message attached.
    #[cfg(test)]
    pub fn close_connection(&self, root: &Path, connection: u64) {
        let items = self.take_connection_discards(connection);
        if !items.is_empty() {
            self.finish_discards(root, items);
        }
    }

    /// Non-blocking connection teardown for [`Drop`] sites on Tokio workers:
    /// transitions unattached uploads to `Deleting` immediately, skips spawning
    /// when none exist, and offloads directory removal to the blocking pool.
    pub fn close_connection_in_background(&self, root: PathBuf, connection: u64) {
        let items = self.take_connection_discards(connection);
        if items.is_empty() {
            return;
        }
        if let Ok(handle) = tokio::runtime::Handle::try_current() {
            let this = self.clone();
            handle.spawn_blocking(move || this.finish_discards(&root, items));
        } else {
            self.finish_discards(&root, items);
        }
    }

    /// `session_uid`'s run was removed: forget its uploads and remove their folder.
    pub fn remove_session(&self, root: &Path, session_uid: &str) {
        let mut owned: HashSet<(String, u64)> = HashSet::new();
        let mut files: Vec<std::fs::File> = Vec::new();
        {
            let mut held = self.held.lock().unwrap();
            while held.deleting_sessions.contains(session_uid) {
                held = self.phase_changed.wait(held).unwrap();
            }
            held.deleting_sessions.insert(session_uid.to_string());
            for (id, upload) in held.entries.iter_mut() {
                if !touches_session(upload, session_uid) {
                    continue;
                }
                match &mut upload.phase {
                    UploadPhase::Open(_) | UploadPhase::Complete => {
                        let prev = std::mem::replace(&mut upload.phase, UploadPhase::Deleting);
                        if let UploadPhase::Open(file) = prev {
                            files.push(file);
                        }
                        owned.insert((id.clone(), upload.generation));
                    }
                    UploadPhase::Busy { discard } => {
                        *discard = true;
                    }
                    UploadPhase::Adopting {
                        session_removed, ..
                    } => {
                        *session_removed = true;
                    }
                    UploadPhase::Deleting => {}
                }
            }
        }
        // Close open file descriptors strictly off-lock.
        drop(files);
        // Wait for any in-flight writers, adoptions, or connection discards
        // touching `session_uid` to finish their filesystem I/O before calling
        // `remove_dir_all`, preventing `ENOTEMPTY` races and orphaned files.
        {
            let mut held = self.held.lock().unwrap();
            while held.entries.iter().any(|(id, upload)| {
                touches_session(upload, session_uid)
                    && !owned.contains(&(id.clone(), upload.generation))
            }) {
                held = self.phase_changed.wait(held).unwrap();
            }
        }
        remove_session(root, session_uid);
        {
            let mut held = self.held.lock().unwrap();
            for (id, generation) in owned {
                if held
                    .entries
                    .get(&id)
                    .is_some_and(|upload| upload.generation == generation)
                {
                    held.entries.remove(&id);
                }
            }
            held.deleting_sessions.remove(session_uid);
        }
        self.phase_changed.notify_all();
    }

    /// Async twin of [`remove_session`] for deleting one or more ended sessions'
    /// upload directories off Tokio workers while awaiting completion.
    pub async fn remove_sessions_async(&self, root: PathBuf, session_uids: Vec<String>) {
        if session_uids.is_empty() {
            return;
        }
        let this = self.clone();
        let _ = tokio::task::spawn_blocking(move || {
            for session_uid in &session_uids {
                this.remove_session(&root, session_uid);
            }
        })
        .await;
    }
}

/// The upload's folder, made exclusively, and its [`PART`] file in it, created `0600` and never
/// through a link.
fn create(root: &Path, session_uid: &str, upload_id: &str) -> std::io::Result<std::fs::File> {
    let folder = session_folder(root, session_uid)?.join(upload_id);
    std::fs::DirBuilder::new()
        .mode(protocol::fsperm::DIR_MODE)
        .create(&folder)?;
    match std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(protocol::fsperm::FILE_MODE)
        .custom_flags(libc::O_NOFOLLOW)
        .open(folder.join(PART))
    {
        Ok(file) => Ok(file),
        Err(err) => {
            let _ = std::fs::remove_dir(&folder);
            Err(err)
        }
    }
}

/// Remove one upload's folder on disk.
fn remove_upload_dir(root: &Path, session_uid: &str, upload_id: &str) {
    let folder = root.join(session_uid).join(upload_id);
    if let Err(err) = std::fs::remove_dir_all(&folder) {
        if err.kind() != std::io::ErrorKind::NotFound {
            crate::log_error!("could not remove upload {upload_id}: {err}");
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    const UID: &str = "01UPLOADTESTRUN000000000000";

    fn root(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("ccd-uploads-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        dir
    }

    fn mode(path: &Path) -> u32 {
        std::fs::symlink_metadata(path)
            .unwrap()
            .permissions()
            .mode()
            & 0o777
    }

    /// **A file sent in two chunks lands whole, owner-only, at its own name, and only at exactly
    /// its size.** Until the last byte it is [`PART`]: nothing a message could attach.
    #[test]
    fn a_file_in_two_chunks_lands_owner_only_at_its_name_only_at_its_size() {
        let root = root("whole");
        let uploads = Uploads::default();
        assert_eq!(
            uploads.put(&root, 1, UID, "u1", "a.png", 5, 0, b"abc"),
            Ok(3)
        );
        let folder = root.join(UID).join("u1");
        assert!(!folder.join("a.png").exists());
        assert_eq!(
            uploads.claim(&root, 1, UID, &["u1".into()]),
            Err("u1 is not complete".into())
        );
        assert_eq!(
            uploads.put(&root, 1, UID, "u1", "a.png", 5, 3, b"de"),
            Ok(5)
        );
        assert_eq!(std::fs::read(folder.join("a.png")).unwrap(), b"abcde");
        assert!(!folder.join(PART).exists());
        assert_eq!(mode(&folder.join("a.png")), 0o600);
        assert_eq!(mode(&folder), 0o700);
        assert_eq!(mode(&root.join(UID)), 0o700);
        std::fs::remove_dir_all(&root).unwrap();
    }

    /// **The start box's uploads no start took go when ccd starts again**: what the next process
    /// finds is the files, and no connection or upload in memory. A run's own files stay.
    #[test]
    fn a_restart_removes_the_pending_uploads_no_start_took() {
        let root = root("restart");
        let before = Uploads::default();
        assert_eq!(before.put(&root, 1, PENDING, "p1", "a", 1, 0, b"a"), Ok(1));
        assert_eq!(before.put(&root, 1, UID, "u1", "b", 1, 0, b"b"), Ok(1));

        remove_pending(&root);
        assert!(!root.join(PENDING).exists());
        assert_eq!(
            std::fs::read(root.join(UID).join("u1").join("b")).unwrap(),
            b"b"
        );
        std::fs::remove_dir_all(&root).unwrap();
    }

    /// **A file whose name is as long as a name may be lands under it.** Its partial file has a
    /// name of its own, so the person's name never grows past what the filesystem takes.
    #[test]
    fn a_file_named_at_the_longest_a_name_may_be_lands() {
        let root = root("longest");
        let uploads = Uploads::default();
        let name = format!("{}.txt", "a".repeat(MAX_NAME_BYTES - 4));
        assert_eq!(uploads.put(&root, 1, UID, "u1", &name, 1, 0, b"x"), Ok(1));
        assert_eq!(
            std::fs::read(root.join(UID).join("u1").join(&name)).unwrap(),
            b"x"
        );
        std::fs::remove_dir_all(&root).unwrap();
    }

    /// **Every bound is the daemon's**: the size, the chunk, the order, the name, and the first
    /// chunk's size and name; a refused chunk takes its upload with it.
    #[test]
    fn the_daemon_refuses_what_breaks_a_bound_and_drops_the_upload() {
        let root = root("bounds");
        let uploads = Uploads::default();
        let big = vec![0u8; MAX_UPLOAD_CHUNK_BYTES + 1];
        for (id, name, size, offset, data) in [
            ("u1", "a", MAX_UPLOAD_BYTES + 1, 0, &b"x"[..]),
            ("u2", "a", MAX_UPLOAD_BYTES, 0, &big[..]),
            ("u3", "a", 5, 1, &b"x"[..]),
            ("u4", "../a", 5, 0, &b"x"[..]),
            (".u5", "a", 5, 0, &b"x"[..]),
            ("u6", ".a", 5, 0, &b"x"[..]),
            ("u7", "a\nb", 5, 0, &b"x"[..]),
            ("u8", "a", 1, 0, &b"xy"[..]),
        ] {
            assert!(
                uploads
                    .put(&root, 1, UID, id, name, size, offset, data)
                    .is_err(),
                "{id} {name} {size} {offset}"
            );
        }
        assert_eq!(uploads.put(&root, 1, UID, "u9", "a", 5, 0, b"ab"), Ok(2));
        assert!(uploads.put(&root, 1, UID, "u9", "a", 5, 1, b"c").is_err());
        assert!(!root.join(UID).join("u9").exists());
        assert_eq!(uploads.put(&root, 1, UID, "u10", "a", 5, 0, b"ab"), Ok(2));
        assert!(uploads.put(&root, 1, UID, "u10", "a", 6, 2, b"c").is_err());
        assert!(!root.join(UID).join("u10").exists());
        let _ = std::fs::remove_dir_all(&root);
    }

    /// **An upload is its connection's and its run's**, and a link where its file would be is
    /// never written through.
    #[test]
    fn an_upload_is_its_connections_and_runs_and_no_link_is_written_through() {
        let root = root("bound");
        let uploads = Uploads::default();
        assert_eq!(uploads.put(&root, 1, UID, "u1", "a", 4, 0, b"ab"), Ok(2));
        assert!(uploads.put(&root, 2, UID, "u1", "a", 4, 2, b"cd").is_err());
        assert!(uploads
            .put(
                &root,
                1,
                "01OTHERRUN0000000000000000",
                "u1",
                "a",
                4,
                2,
                b"cd"
            )
            .is_err());
        assert_eq!(uploads.put(&root, 1, UID, "u1", "a", 4, 2, b"cd"), Ok(4));
        assert_eq!(
            uploads.claim(&root, 2, UID, &["u1".into()]),
            Err("u1 is another connection's".into())
        );
        assert_eq!(
            uploads.claim(&root, 1, "01OTHERRUN0000000000000000", &["u1".into()]),
            Err("u1 was sent for another session".into())
        );

        let target = root.join("target");
        std::fs::write(&target, b"keep").unwrap();
        let folder = root.join(UID).join("u2");
        std::fs::create_dir_all(&folder).unwrap();
        std::os::unix::fs::symlink(&target, folder.join(PART)).unwrap();
        assert!(uploads
            .put(&root, 1, UID, "u2", "b", 4, 0, b"evil")
            .is_err());
        assert_eq!(std::fs::read(&target).unwrap(), b"keep");
        let _ = std::fs::remove_dir_all(&root);
    }

    /// **A message owns what it attached**: a closing connection removes only uploads no message
    /// attached, and an attached one can be attached again (a retry) from another connection.
    #[test]
    fn a_closing_connection_removes_only_what_no_message_attached() {
        let root = root("claim");
        let uploads = Uploads::default();
        assert_eq!(uploads.put(&root, 1, UID, "kept", "a", 1, 0, b"a"), Ok(1));
        assert_eq!(uploads.put(&root, 1, UID, "left", "b", 1, 0, b"b"), Ok(1));
        assert_eq!(uploads.put(&root, 1, UID, "half", "c", 2, 0, b"c"), Ok(1));
        let paths = uploads.claim(&root, 1, UID, &["kept".into()]).unwrap();
        assert_eq!(paths, vec![root.join(UID).join("kept").join("a")]);
        uploads.close_connection(&root, 1);
        assert!(root.join(UID).join("kept").join("a").exists());
        assert!(!root.join(UID).join("left").exists());
        assert!(!root.join(UID).join("half").exists());
        assert_eq!(uploads.claim(&root, 2, UID, &["kept".into()]), Ok(paths));
        assert!(uploads.claim(&root, 2, UID, &["left".into()]).is_err());
        uploads.remove_session(&root, UID);
        assert!(!root.join(UID).exists());
        assert!(uploads.claim(&root, 2, UID, &["kept".into()]).is_err());
        let _ = std::fs::remove_dir_all(&root);
    }

    /// **A file sent before its run exists waits pending, its connection's alone, and a start
    /// moves it into the run's folder.** A message cannot attach it; another connection's start
    /// cannot take it; a start naming one file it may not take moves none; the moved file is the
    /// run's, and a closing connection no longer removes it.
    #[test]
    fn a_pending_upload_moves_whole_into_the_run_its_start_names() {
        let root = root("pending");
        let uploads = Uploads::default();
        assert_eq!(
            uploads.put(&root, 1, PENDING, "p1", "a.png", 2, 0, b"ab"),
            Ok(2)
        );
        assert_eq!(
            uploads.put(&root, 1, PENDING, "p2", "b.txt", 1, 0, b"b"),
            Ok(1)
        );
        assert_eq!(
            uploads.put(&root, 1, PENDING, "half", "c", 2, 0, b"c"),
            Ok(1)
        );
        assert_eq!(mode(&root.join(PENDING).join("p1").join("a.png")), 0o600);
        assert_eq!(
            uploads.claim(&root, 1, UID, &["p1".into()]),
            Err("p1 was sent for another session".into())
        );
        let both = ["p1".to_string(), "p2".to_string()];
        let theirs = Pending {
            connection: 2,
            ids: &both,
        };
        assert!(uploads.adopt(&root, theirs, UID).is_err());
        let with_half = ["p1".to_string(), "half".to_string()];
        let mixed = Pending {
            connection: 1,
            ids: &with_half,
        };
        assert!(uploads.adopt(&root, mixed, UID).is_err());
        assert!(root.join(PENDING).join("p1").join("a.png").exists());
        let mine = Pending {
            connection: 1,
            ids: &both,
        };
        // The second cannot move (something is already where it would go): the first goes back.
        let blocker = root.join(UID).join("p2").join("x");
        std::fs::create_dir_all(&blocker).unwrap();
        assert!(uploads.adopt(&root, mine, UID).is_err());
        assert!(root.join(PENDING).join("p1").join("a.png").exists());
        assert!(!root.join(UID).join("p1").exists());
        std::fs::remove_dir_all(root.join(UID).join("p2")).unwrap();
        let paths = uploads.adopt(&root, mine, UID).unwrap();
        assert_eq!(
            paths,
            vec![
                root.join(UID).join("p1").join("a.png"),
                root.join(UID).join("p2").join("b.txt")
            ]
        );
        assert!(!root.join(PENDING).join("p1").exists());
        assert_eq!(std::fs::read(&paths[0]).unwrap(), b"ab");
        uploads.close_connection(&root, 1);
        assert!(paths[1].exists());
        assert!(!root.join(PENDING).join("half").exists());
        assert!(uploads
            .adopt(&root, mine, "01OTHERRUN0000000000000000")
            .is_err());
        let _ = std::fs::remove_dir_all(&root);
    }

    /// **The attachments reach the agent as path lines, and only then.** No attachment leaves the
    /// text as it was; attachments alone are the whole text.
    #[test]
    fn attachments_are_path_lines_after_the_text() {
        let path = PathBuf::from("/h/.codeconnect/uploads/r/u1/a.png");
        assert_eq!(attached("hi".into(), &[]), "hi");
        assert_eq!(
            attached("hi".into(), std::slice::from_ref(&path)),
            "hi\n\nAttached:\n/h/.codeconnect/uploads/r/u1/a.png"
        );
        assert_eq!(
            attached(String::new(), &[path.clone(), path]),
            "Attached:\n/h/.codeconnect/uploads/r/u1/a.png\n/h/.codeconnect/uploads/r/u1/a.png"
        );
    }

    #[test]
    fn close_connection_in_background_falls_back_synchronously_outside_runtime() {
        let root = root("bg-sync");
        let uploads = Uploads::default();
        assert_eq!(uploads.put(&root, 1, UID, "u1", "a.txt", 1, 0, b"x"), Ok(1));
        uploads.close_connection_in_background(root.clone(), 1);
        assert!(!root.join(UID).join("u1").exists());
        let _ = std::fs::remove_dir_all(&root);
    }

    #[tokio::test]
    async fn close_connection_in_background_removes_files_off_runtime_and_guards_deleting() {
        let root = root("bg-async");
        let uploads = Uploads::default();
        assert_eq!(uploads.put(&root, 1, UID, "u1", "a.txt", 1, 0, b"x"), Ok(1));
        // Reserve Deleting phase explicitly to confirm concurrent put is refused without clobbering.
        {
            let mut held = uploads.held.lock().unwrap();
            held.entries.get_mut("u1").unwrap().phase = UploadPhase::Deleting;
        }
        assert_eq!(
            uploads.put(&root, 1, UID, "u1", "a.txt", 1, 0, b"y"),
            Err("that upload is being removed".into())
        );
        {
            let mut held = uploads.held.lock().unwrap();
            held.entries.get_mut("u1").unwrap().phase = UploadPhase::Complete;
        }
        uploads.close_connection_in_background(root.clone(), 1);
        for _ in 0..100 {
            if !root.join(UID).join("u1").exists()
                && uploads.held.lock().unwrap().entries.is_empty()
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
        assert!(!root.join(UID).join("u1").exists());
        assert!(uploads.held.lock().unwrap().entries.is_empty());

        // Async session removal awaits completion so files and map entries are gone on return.
        assert_eq!(uploads.put(&root, 2, UID, "u2", "b.txt", 1, 0, b"z"), Ok(1));
        uploads
            .remove_sessions_async(root.clone(), vec![UID.to_string()])
            .await;
        assert!(!root.join(UID).exists());
        assert!(uploads.held.lock().unwrap().entries.is_empty());

        // Async adoption moves pending files off-runtime and updates map ownership.
        assert_eq!(
            uploads.put(&root, 3, PENDING, "p-async", "c.txt", 2, 0, b"ok"),
            Ok(2)
        );
        let adopted = uploads
            .adopt_async(root.clone(), 3, vec!["p-async".into()], UID.to_string())
            .await
            .unwrap();
        assert_eq!(adopted, vec![root.join(UID).join("p-async").join("c.txt")]);
        assert_eq!(std::fs::read(&adopted[0]).unwrap(), b"ok");
        assert!(!root.join(PENDING).join("p-async").exists());
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn remove_session_waits_out_busy_upload_and_blocks_new_puts_until_done() {
        let root = root("busy-race");
        let uploads = Uploads::default();
        assert_eq!(
            uploads.put(&root, 1, UID, "u-busy", "a.txt", 4, 0, b"ab"),
            Ok(2)
        );
        let generation = {
            let mut held = uploads.held.lock().unwrap();
            let entry = held.entries.get_mut("u-busy").unwrap();
            entry.phase = UploadPhase::Busy { discard: false };
            entry.generation
        };

        let (done_tx, done_rx) = std::sync::mpsc::channel();
        let bg_uploads = uploads.clone();
        let bg_root = root.clone();
        let remover = std::thread::spawn(move || {
            bg_uploads.remove_session(&bg_root, UID);
            let _ = done_tx.send(());
        });

        // Wait until remove_session has entered deleting_sessions and flagged discard=true.
        for _ in 0..100 {
            let flagged = {
                let held = uploads.held.lock().unwrap();
                held.deleting_sessions.contains(UID)
                    && matches!(
                        held.entries.get("u-busy").map(|u| &u.phase),
                        Some(UploadPhase::Busy { discard: true })
                    )
            };
            if flagged {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        assert!(
            done_rx.try_recv().is_err(),
            "remove_session must wait for Busy upload before calling remove_dir_all"
        );
        assert_eq!(
            uploads.put(&root, 2, UID, "u-new", "b.txt", 1, 0, b"x"),
            Err("that session's uploads are being removed".into())
        );

        // Simulate the in-flight writer finishing its deferred discard cleanly.
        uploads.mark_deleting_and_discard(&root, UID, "u-busy", generation);
        done_rx
            .recv_timeout(std::time::Duration::from_secs(5))
            .expect("remove_session must unblock once Busy upload exits");
        remover.join().unwrap();

        assert!(!root.join(UID).exists());
        let held = uploads.held.lock().unwrap();
        assert!(held.entries.is_empty());
        assert!(held.deleting_sessions.is_empty());
        drop(held);
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn close_connection_during_failed_adopt_discards_pending_upload() {
        let root = root("adopt-close");
        let uploads = Uploads::default();
        assert_eq!(
            uploads.put(&root, 1, PENDING, "p1", "a.txt", 1, 0, b"a"),
            Ok(1)
        );
        // Block target path with a non-empty directory so rename fails and rolls back.
        let blocker = root.join(UID).join("p1").join("blocker");
        std::fs::create_dir_all(&blocker).unwrap();

        // Simulate a connection close racing an in-flight Adopting state.
        {
            let mut held = uploads.held.lock().unwrap();
            held.entries.get_mut("p1").unwrap().phase = UploadPhase::Adopting {
                target_session: UID.to_string(),
                discard_on_fail: false,
                session_removed: false,
            };
        }
        uploads.close_connection(&root, 1);
        assert!(matches!(
            uploads
                .held
                .lock()
                .unwrap()
                .entries
                .get("p1")
                .map(|u| &u.phase),
            Some(UploadPhase::Adopting {
                discard_on_fail: true,
                ..
            })
        ));

        // Reset to Complete and verify a real failed adopt leaves p1 intact when connection stays open,
        // then remove_session on UID cleanly rejects and clears blocker.
        {
            let mut held = uploads.held.lock().unwrap();
            held.entries.get_mut("p1").unwrap().phase = UploadPhase::Complete;
        }
        let pending = Pending {
            connection: 1,
            ids: &["p1".to_string()],
        };
        assert!(uploads.adopt(&root, pending, UID).is_err());
        assert!(root.join(PENDING).join("p1").join("a.txt").exists());
        uploads.close_connection(&root, 1);
        assert!(!root.join(PENDING).join("p1").exists());
        assert!(uploads.held.lock().unwrap().entries.is_empty());
        let _ = std::fs::remove_dir_all(&root);
    }
}
