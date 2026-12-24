//! Moving a session between its home and a sandbox, and beginning one in a sandbox (minor 94).
//!
//! **Home runs every move.** A device claims it at the session's home before it makes or wakes the sandbox
//! ([`claim`]): from then the session takes no message and a second move is refused, "already moving". The device
//! then hands home the sandbox's address, the provider's headers and its secret ([`run`]), which home keeps in memory
//! for the move, and home's daemon reaches the sandbox's as one of its devices ([`crate::sandbox_link`]). Each move
//! holds the session's move gate while it runs.
//!
//! **Out.** Home waits for the session's turn to end, stops its agent and its shell, and freezes at its log's last
//! event. It sends the session's package (its row, its rewinds, its events, its agent's own record and its attached
//! files), which the sandbox holds staged, writing nothing ([`stage`]). Once the sandbox has the whole package,
//! checked, home's record names the sandbox, one write refused when home's log went on past the point it froze at
//! ([`crate::store_move::Store::flip_out`]); the sandbox then takes the session over under that record's epoch
//! ([`activate`]), its agent starting again, in Bypass or Full Access, on the next message. A session that begins in
//! a sandbox is recorded at home first, with nothing in its log, and sends only its code; the device starts it there
//! once it has moved.
//!
//! **Back.** The sandbox waits for its turn to end, stops its agent and its shell, stops writing, and packs what
//! changed ([`freeze`]); home fetches it, checks that its own agent can start the session (installed, signed in),
//! puts the agent's record and the attached files in place, and adds the sandbox's events with their numbers in the
//! same write that names home again ([`crate::store_move::Store::flip_home`]); the sandbox's copy is then released
//! ([`release`]), and the device deletes the sandbox. The agent starts again at home, on home's own sign-in, in the
//! mode the person chose for the session at home, else Ask before edits or Codex's Default, never the sandbox's.
//!
//! **A step that fails leaves the session where it was**, in words. A move cut short (a lost answer, home's daemon
//! restarted) is carried on by the device's next [`run`] with the same move id, from what each side holds: home asks
//! the sandbox where it stands ([`get`]) and never assumes.

use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use anyhow::{bail, Context, Result};
use base64::Engine;
use protocol::agent::AgentKind;
use protocol::event::Lifecycle;
use protocol::ws::{ClientMessage, MoveDirection, MoveStage, SandboxStart, ServerMessage};
use tokio::sync::{mpsc::UnboundedSender, Mutex};

use crate::agent_record::{self, Record};
use crate::sandbox_link::{Link, Target};
use crate::sandbox_signin::Denied;
use crate::state::Daemon;
use crate::store_move::{Claim, Flip, Package, Place, HOME};

/// The most bytes of a package one part carries before base64, so a part's message stays under what a daemon takes
/// in one ([`protocol::ws::MAX_CLIENT_MESSAGE_BYTES`]).
const PART_BYTES: usize = 512 * 1024;
/// How long a sandbox has to answer one message of a move.
const ASK_WAIT: Duration = Duration::from_secs(120);

/// The minor from which a sandbox takes its agent's sign-in from home.
const SIGN_IN_MINOR: u32 = 102;
/// How often a move looks again at a turn it waits for, and home at a sandbox that is freezing.
const POLL: Duration = Duration::from_millis(500);
/// How long a stopped agent has to end before the move gives up.
const STOP_WAIT: Duration = Duration::from_secs(30);

/// The moves this daemon is running or taking part in, in memory.
#[derive(Default)]
pub(crate) struct Moves {
    pub(crate) reach: Mutex<HashMap<String, Arc<Target>>>,
    pub(crate) tools: tokio::sync::watch::Sender<()>,
    /// Home: each running move, by id, with the stage it is at and the way to stop it.
    running: Mutex<HashMap<String, (MoveStage, tokio::task::AbortHandle)>>,
    /// Home: the sandbox each move reaches, by id, as a device handed it.
    targets: Mutex<HashMap<String, Arc<Target>>>,
    /// Home: the connections that ran each move, by id, each told its stages and its end.
    listeners: Mutex<HashMap<String, Vec<UnboundedSender<ServerMessage>>>>,
    /// A sandbox: the package each move is sending it, by id.
    staging: Mutex<HashMap<String, Staging>>,
    /// A sandbox: each move home's frozen package, by id; `None` while it is being made.
    frozen: Mutex<HashMap<String, Option<Arc<Vec<u8>>>>>,
    /// The sessions whose agent a move is stopping now ([`stop_agent`]).
    stopping: std::sync::Mutex<std::collections::HashSet<String>>,
}

impl Moves {
    /// A move is stopping the session `uid`'s agent now: the end its run files is the move's.
    pub(crate) fn stops(&self, uid: &str) -> bool {
        self.stopping
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .contains(uid)
    }
}

/// A move stopping the session's agent, until the stop is over: it ends, fails, or the move is given up and the stop's
/// task aborted with it.
struct Stopping<'a> {
    moves: &'a Moves,
    uid: &'a str,
}

impl<'a> Stopping<'a> {
    fn new(moves: &'a Moves, uid: &'a str) -> Stopping<'a> {
        moves
            .stopping
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .insert(uid.to_string());
        Stopping { moves, uid }
    }
}

impl Drop for Stopping<'_> {
    fn drop(&mut self) {
        self.moves
            .stopping
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .remove(self.uid);
    }
}

/// A package arriving in parts.
struct Staging {
    session_uid: String,
    digest: String,
    parts: Vec<Option<Vec<u8>>>,
}

/// How a move ended short of its end.
enum Stop {
    /// The session stays where it was and the move is over, in words.
    Failed(String),
    /// The move holds, and the device's next `run_move` carries it on, in words.
    Again(String),
}

impl From<anyhow::Error> for Stop {
    fn from(err: anyhow::Error) -> Stop {
        Stop::Again(format!("{err:#}"))
    }
}

fn state(move_id: &str, stage: MoveStage, uid: Option<&str>) -> ServerMessage {
    let mut message = ServerMessage::move_state(move_id, stage);
    if let ServerMessage::MoveState { session_uid, .. } = &mut message {
        *session_uid = uid.map(str::to_string);
    }
    message
}

fn with_reason(mut message: ServerMessage, why: &str) -> ServerMessage {
    if let ServerMessage::MoveState { reason, .. } = &mut message {
        *reason = Some(why.to_string());
    }
    message
}

fn refused(move_id: &str, why: &str) -> ServerMessage {
    ServerMessage::move_failed(move_id, why)
}

/// [`refused`] in the words of `why`, naming the Claude account the person has yet to allow in sandboxes.
fn denied(move_id: &str, why: &anyhow::Error) -> ServerMessage {
    let mut message = refused(move_id, &format!("{why:#}"));
    if let (ServerMessage::MoveState { allow_account, .. }, Some(Denied::Allow(id))) =
        (&mut message, why.downcast_ref())
    {
        *allow_account = Some(id.clone());
    }
    message
}

/// The moving messages a connection sends, answered: what is said at once, and what a running move says later on
/// `replies`. `None` for a message that is not about a move.
pub(crate) async fn handle(
    daemon: &Arc<Daemon>,
    message: &ClientMessage,
    replies: &UnboundedSender<ServerMessage>,
) -> Option<ServerMessage> {
    // A session started in a sandbox ([`crate::starts`]) is answered in words only when it is refused.
    match message {
        ClientMessage::ChildSandbox {
            request_id,
            index,
            reason,
        } => {
            return (!daemon
                .start_devices
                .answer(request_id, *index, reason.clone()))
            .then(|| ServerMessage::Error {
                code: "not_waiting".into(),
                message: "No sandbox is waited for under that row.".into(),
            });
        }
        ClientMessage::ChildFinished { session_id } => {
            return crate::starts::coming_home(daemon, session_id)
                .await
                .err()
                .map(|message| ServerMessage::Error {
                    code: "not_coming_home".into(),
                    message,
                });
        }
        _ => {}
    }
    Some(match message {
        ClientMessage::WorkspaceControl {
            move_id,
            session_uid,
            step,
        } => workspace_control(daemon, session_uid, move_id, step)
            .await
            .unwrap_or_else(|e| refused(move_id, &format!("{e:#}"))),
        ClientMessage::SandboxReach(m) => reach(daemon, m)
            .await
            .unwrap_or_else(|e| refused(&m.move_id, &format!("{e:#}"))),
        ClientMessage::WorkspaceMove(m) => workspace_move(daemon, m)
            .await
            .unwrap_or_else(|e| refused(&m.move_id, &format!("{e:#}"))),
        ClientMessage::SignInSandbox {
            move_id,
            session_uid,
            address,
            headers,
            secret,
        } => {
            let target = Target {
                address: address.clone(),
                headers: headers.clone(),
                secret: secret.clone(),
                session_uid: session_uid.clone(),
                ..Default::default()
            };
            match sign_in(daemon, move_id, &target).await {
                Ok(()) => state(move_id, MoveStage::Active, Some(session_uid)),
                Err(why) => denied(move_id, &why),
            }
        }
        ClientMessage::SandboxCredential {
            move_id,
            agent,
            credential,
        } => match crate::sandbox_signin::take(daemon, agent, credential).await {
            Ok(stage) => state(move_id, stage, None),
            Err(why) => refused(move_id, &format!("{why:#}")),
        },
        ClientMessage::ClaimMove {
            move_id,
            direction,
            session_id,
            start,
            place,
        } => {
            claim(
                daemon,
                move_id,
                *direction,
                session_id.as_deref(),
                start.as_ref(),
                place,
            )
            .await
        }
        ClientMessage::RunMove {
            move_id,
            address,
            headers,
            secret,
            timer,
            interrupt,
        } => {
            run(
                daemon,
                move_id,
                address,
                headers,
                secret,
                timer.as_ref(),
                *interrupt,
                replies,
            )
            .await
        }
        ClientMessage::GetMove { move_id } => get(daemon, move_id).await,
        ClientMessage::CancelMove { move_id } => cancel(daemon, move_id).await,
        ClientMessage::StageMove {
            move_id,
            session_uid,
            part,
            parts,
            digest,
            data,
        } => stage(daemon, move_id, session_uid, *part, *parts, digest, data).await,
        ClientMessage::ActivateMove { move_id, epoch } => activate(daemon, move_id, *epoch).await,
        ClientMessage::FreezeMove { move_id, interrupt } => {
            freeze(daemon, move_id, *interrupt).await
        }
        ClientMessage::LoseMove {
            move_id,
            session_id,
        } => lose(daemon, move_id, session_id).await,
        ClientMessage::FetchMove { move_id, part } => fetch(daemon, move_id, *part).await,
        ClientMessage::ReleaseMove { move_id, epoch } => release(daemon, move_id, *epoch).await,
        _ => return None,
    })
}

// ---------------------------------------------------------------------------------------------------------------------
// Home
// ---------------------------------------------------------------------------------------------------------------------

pub(crate) fn dormant(uid: String, agent: AgentKind, cwd: String) -> crate::store::SessionRow {
    let now = protocol::time::now_rfc3339();
    crate::store::SessionRow {
        session_uid: uid.clone(),
        session_id: uid,
        cwd,
        claude_session_id: None,
        transcript_path: None,
        lifecycle: Lifecycle::Exited,
        created_at: now.clone(),
        updated_at: now,
        agent,
        codex_thread_id: None,
    }
}

async fn reach(daemon: &Arc<Daemon>, m: &protocol::ws::SandboxReach) -> Result<ServerMessage> {
    let (uid, store, reach) = (&m.session_uid, &daemon.store, &daemon.moves.reach);
    if daemon.sandbox.get().is_some()
        || !protocol::uid::is_well_formed(uid)
        || !matches!(m.agent, AgentKind::Claude | AgentKind::Codex)
        || m.place.is_empty()
        || m.place == HOME
    {
        bail!("This computer cannot host that session.");
    }
    let _gate = daemon.move_gate(uid).await.lock_owned().await;
    let target = Target {
        address: m.address.clone(),
        headers: m.headers.clone(),
        secret: m.secret.clone(),
        session_uid: uid.clone(),
        ..Default::default()
    };
    let (_, workspace) = Link::workspace(&target).await?;
    let name = workspace.file_name().context("Missing project name")?;
    let cwd = protocol::root_dir().join("remote").join(uid).join(name);
    let existing = daemon.db.get_session(uid.clone()).await?;
    if let Some(row) = &existing {
        let place = store.place(uid)?.context("Session at home")?;
        let here = place.here && place.at == m.place && place.move_id.is_none();
        if !here || Path::new(&row.cwd) != cwd || row.agent != m.agent {
            bail!("The session moved or is moving.");
        }
    } else {
        if cwd.try_exists()? {
            let empty = std::fs::read_dir(&cwd)?.next().is_none();
            anyhow::ensure!(empty, "The session folder is not empty.");
        }
        let row = dormant(uid.clone(), m.agent.clone(), cwd.to_string_lossy().into());
        let id = format!("remote:{uid}");
        let existing = store.record_run(&row, &id, None, None, Some(&m.place))?;
        anyhow::ensure!(existing.is_none(), "This session already exists.");
    }
    reach.lock().await.insert(uid.clone(), Arc::new(target));
    if existing.is_none() {
        use protocol::ws::{DeleteSessionResult, SendTextResult};
        let start = async {
            protocol::fsperm::private_dir(&cwd)?;
            let pick = crate::upgrade::Pick {
                model: m.model.clone().filter(|model| model != "default"),
                effort: m.effort.clone(),
                sent: false,
            };
            store.keep_pick(uid, Some(&pick))?;
            if m.agent == AgentKind::Codex {
                let deadline = tokio::time::Instant::now() + crate::start_session::START_TIMEOUT;
                crate::codex_host::relaunch(daemon, uid, None, deadline)
                    .await
                    .map_err(anyhow::Error::msg)?;
                anyhow::ensure!(
                    daemon.wait_for_codex_link(uid, deadline).await.is_some(),
                    crate::codex_refusals::RELAUNCH_FAILED
                );
            } else {
                match crate::claude_host::resume_without_prompt(
                    daemon,
                    uid,
                    format!("remote:{uid}"),
                )
                .await
                {
                    SendTextResult::Sent { .. } | SendTextResult::Duplicate { .. } => {}
                    SendTextResult::Refused { reason }
                    | SendTextResult::Indeterminate { reason } => bail!(reason),
                }
            }
            Ok(())
        }
        .await;
        if let Err(why) = start {
            if !matches!(
                daemon.delete_exited_session(uid).await,
                Ok(DeleteSessionResult::Deleted { .. } | DeleteSessionResult::NotFound)
            ) {
                return Ok(with_reason(
                    state(&m.move_id, MoveStage::Unknown, Some(uid)),
                    &why.to_string(),
                ));
            }
            return Err(why);
        }
    }
    crate::mail::waiter_registered(daemon, uid);
    Ok(state(&m.move_id, MoveStage::Moved, Some(uid)))
}

impl Daemon {
    pub(crate) async fn forget_workspace(&self, uid: &str) {
        self.moves.reach.lock().await.remove(uid);
        let folder = protocol::root_dir().join("remote").join(uid);
        let _ = std::fs::remove_dir_all(folder);
    }
}

async fn workspace_control(
    d: &Arc<Daemon>,
    uid: &str,
    id: &str,
    step: &str,
) -> Result<ServerMessage> {
    use anyhow::ensure;
    use MoveStage::*;
    let store = &d.store;
    ensure!(protocol::uid::is_well_formed(uid), "Unknown session");
    let _control = if d.sandbox.get().is_some() || step == "release" {
        Some(d.session_control_gate(uid).await.write_owned().await)
    } else {
        None
    };
    let _gate = d.move_gate(uid).await.lock_owned().await;
    let reply = |stage| state(id, stage, Some(uid));
    if let Some(s) = d.sandbox.get() {
        ensure!(
            uid == s.session_uid && store.workspace_cwd(uid)?.is_some(),
            "Wrong workspace"
        );
        let args = [uid, id];
        let hold = "INSERT INTO workspace_returns VALUES (?1,?2,NULL,NULL)
            ON CONFLICT(session_uid) DO UPDATE SET move_id=?2 WHERE move_id=?2 AND cwd IS NULL";
        let change = match step {
            "freeze" => {
                let _register = d.registration_gate(uid).await.lock_owned().await;
                ensure!(
                    store.write().execute(hold, args)? == 1,
                    "Another move owns this checkout."
                );
                d.moves.tools.send_replace(());
                d.terminals.end_all().await;
                d.moves.tools.closed().await;
                ensure!(d.terminals.none_open(), "A shell is still running.");
                return Ok(reply(Frozen));
            }
            "resume" => {
                "DELETE FROM workspace_returns WHERE session_uid=?1 AND move_id=?2 AND cwd IS NULL"
            }
            "release" => "UPDATE workspace_returns SET cwd='' WHERE session_uid=?1 AND move_id=?2",
            _ => bail!("Unknown move"),
        };
        ensure!(
            store.write().execute(change, args)? == 1,
            "Another move owns this checkout."
        );
        let mut r = reply(if step == "resume" { Active } else { Released });
        if let ServerMessage::MoveState {
            stage: Released,
            usage,
            ..
        } = &mut r
        {
            *usage = Some(d.timer.lock().unwrap().finish(store)?);
        }
        return Ok(r);
    }
    if step == "forget" {
        store
            .write()
            .execute("DELETE FROM remote_baselines WHERE session_uid=?1", [uid])?;
        return Ok(reply(Home));
    }
    if step == "release" {
        d.delete_ended(uid, Some(id)).await?;
        ensure!(
            store.get_session(uid)?.is_none(),
            "The session is still running."
        );
        d.moves.frozen.lock().await.remove(id);
        return Ok(reply(Released));
    }
    if step == "freeze" && store.get_session(uid)?.is_none() {
        return Ok(reply(Released));
    }
    let place = store.place(uid)?.context("Unknown session")?;
    ensure!(
        place.at != HOME && (place.here || place.move_id.as_deref() == Some(id)),
        "This session has moved."
    );
    if step == "stop" {
        stop_agent(d, uid).await?;
        d.moves.reach.lock().await.remove(uid);
        return Ok(reply(Frozen));
    }
    if step == "resume" {
        ensure!(
            place.here || store.unfreeze(uid, id)?,
            "The session is not moving."
        );
        d.moves.frozen.lock().await.remove(id);
        return Ok(reply(Active));
    }
    ensure!(step == "freeze", "Unknown move");
    if place.here {
        until_quiet(d, uid).await;
        stop_agent(d, uid).await?;
        d.title_written(uid).await;
        store.freeze_here(uid, id)?;
    } else if let Some(Some(bytes)) = d.moves.frozen.lock().await.get(id) {
        return Ok(frozen_reply(id, uid, bytes));
    }
    let packed = async {
        let mut pkg = store.package_home(uid, id)?;
        let row = store.get_session(uid)?.context("No session")?;
        if row.claude_session_id.is_none() && row.codex_thread_id.is_none() {
            pkg.files = agent_record::read_uploads(&protocol::root_dir(), uid)?;
        } else {
            pkg = with_files(d, uid, &row, pkg).await?;
        }
        Ok::<_, anyhow::Error>(serde_json::to_vec(&pkg)?)
    }
    .await;
    let bytes = match packed {
        Ok(bytes) => bytes,
        Err(e) => {
            if place.here {
                store.unfreeze(uid, id)?;
            }
            return Err(e);
        }
    };
    let r = frozen_reply(id, uid, &bytes);
    let data = Some(Arc::new(bytes));
    d.moves.frozen.lock().await.insert(id.into(), data);
    Ok(r)
}

/// The folder's computer keeps only the checkout baseline. The sandbox serves this UID at epoch one.
async fn workspace_move(
    daemon: &Arc<Daemon>,
    m: &protocol::ws::WorkspaceMove,
) -> Result<ServerMessage> {
    let (id, uid) = (&m.move_id, &m.session_uid);
    if daemon.sandbox.get().is_some() || !protocol::uid::is_well_formed(uid) {
        bail!("Ask the folder's computer with the session's uid.");
    }
    let _gate = daemon.move_gate(uid).await.lock_owned().await;
    use anyhow::ensure;
    use rusqlite::OptionalExtension;
    use ServerMessage::MoveState;
    let store = &daemon.store;
    let sql = "SELECT cwd,usage FROM workspace_returns WHERE session_uid=?1 AND move_id=?2";
    let read = |r: &rusqlite::Row| Ok((r.get(0)?, r.get::<_, Option<String>>(1)?));
    let result = store.read().query_row(sql, [uid, id], read).optional()?;
    if let Some((path, total)) = result {
        let mut r = state(id, MoveStage::Home, Some(uid));
        if let MoveState { cwd, usage, .. } = &mut r {
            *cwd = Some(path);
            *usage = total.map(|s| serde_json::from_str(&s)).transpose()?;
        }
        return Ok(r);
    }
    let mut final_usage = None;
    let target = Target {
        address: m.address.clone(),
        headers: m.headers.clone(),
        secret: m.secret.clone(),
        session_uid: uid.clone(),
        ..Default::default()
    };
    let mut link = Link::open(&target).await?;
    if link.minor < 101 {
        bail!("Update the sandbox before moving this session.");
    }
    if serves(&link, uid).is_err() {
        bail!("This sandbox serves another session.");
    }
    let saved = store.remote_baseline(uid)?;
    let (home, there) = (Path::new(&m.cwd), Path::new(&m.workspace_cwd));
    if let Some(b) = &saved {
        let served = link.sandbox.as_ref().and_then(|s| s.workspace_cwd.as_ref());
        if (!m.cwd.is_empty() && b.home != home)
            || b.sandbox != there
            || served != Some(&m.workspace_cwd)
        {
            bail!("This sandbox does not hold the expected checkout.");
        }
    }
    let remote = remote(&target);
    let (stage, landed) = match m.direction {
        MoveDirection::Out => {
            if saved.is_none() {
                if store.place(uid)?.is_some()
                    || daemon.db.get_session(uid.clone()).await?.is_some()
                {
                    bail!("This session already exists.");
                }
                let baseline = remote.send(id, home, there, Some(uid)).await?;
                store.write().execute(
                    "INSERT INTO remote_baselines VALUES (?1, ?2)",
                    [uid, &serde_json::to_string(&baseline)?],
                )?;
            }
            (MoveStage::Moved, None)
        }
        MoveDirection::Home => {
            let baseline = saved.context("This computer has no checkout to bring home.")?;
            let local = store.get_session(uid)?;
            let mut package = None;
            let mut files = Vec::new();
            let mut agent = AgentKind::Claude;
            let mut sessions = Default::default();
            let mut thread = None;
            if let Some(row) = local.as_ref() {
                ensure!(daemon.remote_run(uid), "This session has moved.");
                until_quiet(daemon, uid).await;
                stop_agent(daemon, uid).await?;
                agent = row.agent.clone();
                if row.claude_session_id.is_some() {
                    let home = agent_home(daemon, uid, &agent)?.context("No agent home")?;
                    sessions = claude_sessions(daemon, uid, row).await?;
                    let record = Record::Claude {
                        sessions: &sessions,
                    };
                    files = agent_record::read_record(&home, &record)?;
                }
            } else if let Some(s) = {
                let mut parts = daemon.moves.staging.lock().await;
                parts.remove(id)
            } {
                ensure!(
                    s.session_uid == *uid && s.parts.iter().all(Option::is_some),
                    "Missing conversation"
                );
                let bytes: Vec<u8> = s.parts.iter().flatten().flatten().copied().collect();
                let mut pkg: Package = serde_json::from_slice(&bytes)?;
                ensure!(pkg.session_uid == *uid && pkg.at == HOME, "Wrong session");
                let row = pkg.session.as_ref().context("No session")?;
                let name = row
                    .get("agent")
                    .and_then(serde_json::Value::as_str)
                    .context("No agent")?;
                agent = AgentKind::from_str_lossy(name);
                if let Err(why) = can_start(daemon, uid, &agent).await {
                    daemon.moves.staging.lock().await.insert(id.clone(), s);
                    bail!("{why} It stays in the sandbox.");
                }
                (thread, sessions) = carried(&pkg, None, Vec::new())?;
                files = std::mem::take(&mut pkg.files);
                run_folder(daemon, uid)?;
                package = Some(pkg);
            } else if m.cwd.is_empty() {
                bail!("Missing conversation");
            }
            let control = |step: &str| ClientMessage::WorkspaceControl {
                move_id: id.clone(),
                session_uid: uid.clone(),
                step: step.into(),
            };
            let frozen = link.ask(id, &control("freeze"), ASK_WAIT).await?;
            let ready = matches!(
                frozen,
                MoveState {
                    stage: MoveStage::Frozen,
                    ..
                }
            );
            ensure!(ready, "The sandbox did not stop.");
            let result = remote
                .receive(uid, &crate::secret::device_id()?, &baseline)
                .await;
            let landing = match result {
                Ok(landed) => landed,
                Err(e) => {
                    link.ask(id, &control("resume"), ASK_WAIT).await?;
                    return Err(e);
                }
            };
            let path = landing.path.to_string_lossy().into_owned();
            let home = agent_home(daemon, uid, &agent)?;
            let slug = path.replace(|c: char| !c.is_ascii_alphanumeric(), "-");
            for file in &mut files {
                if let Some(rest) = file.path.strip_prefix("projects/") {
                    let (_, name) = rest.split_once('/').context("Invalid project")?;
                    if !name.starts_with("memory/") {
                        file.path = format!("projects/{slug}/{name}");
                    }
                }
            }
            let record = match thread.as_deref() {
                Some(thread) => Record::Codex { thread },
                None => Record::Claude {
                    sessions: &sessions,
                },
            };
            agent_record::write_files(
                home.as_deref(),
                &protocol::root_dir(),
                &files,
                uid,
                &record,
            )?;
            let finish = |tx: &rusqlite::Connection| -> Result<()> {
                tx.execute("DELETE FROM remote_baselines WHERE session_uid=?1", [uid])?;
                tx.execute(
                    "INSERT INTO workspace_returns VALUES(?1,?2,?3,NULL)",
                    [uid, id, &path],
                )?;
                crate::store_move::note_landing(tx, uid, &landing)
            };
            if let Some(mut pkg) = package {
                pkg.session
                    .as_mut()
                    .unwrap()
                    .insert("cwd".into(), path.clone().into());
                store.activate_with(id, 2, &pkg, finish)?;
                daemon.rebuild_session_facts(uid).await;
            } else {
                let mut conn = store.write();
                let tx = conn.transaction()?;
                if local.is_some() {
                    for table in ["sessions", "codex_sessions"] {
                        tx.execute(
                            &format!("UPDATE {table} SET cwd=?2 WHERE session_uid=?1"),
                            [uid, &path],
                        )?;
                    }
                    tx.execute(
                        "UPDATE session_place SET at='home',epoch=epoch+1 WHERE session_uid=?1",
                        [uid],
                    )?;
                }
                finish(&tx)?;
                tx.commit()?;
            }
            if local.is_some() {
                daemon.forget_workspace(uid).await;
            }
            daemon.read_tree(uid).await;
            // Once home owns the session, a lost release answer must never restart its old writer.
            let released = link.ask(id, &control("release"), ASK_WAIT).await;
            if let Ok(MoveState {
                stage: MoveStage::Released,
                usage,
                ..
            }) = released
            {
                let sql = "UPDATE workspace_returns SET usage=?2 WHERE session_uid=?1";
                if let Ok(total) = serde_json::to_string(&usage) {
                    let _ = store.write().execute(sql, [uid, &total]);
                }
                final_usage = usage;
            }
            (MoveStage::Home, Some(path))
        }
    };
    let mut reply = state(id, stage, Some(uid));
    if let MoveState {
        epoch, cwd, usage, ..
    } = &mut reply
    {
        *usage = final_usage;
        *epoch = landed.is_none().then_some(1);
        *cwd = landed;
    }
    Ok(reply)
}

/// Claim a move at the session's home ([`ClientMessage::ClaimMove`]).
pub(crate) async fn claim(
    daemon: &Arc<Daemon>,
    move_id: &str,
    direction: MoveDirection,
    session_id: Option<&str>,
    start: Option<&SandboxStart>,
    place: &str,
) -> ServerMessage {
    if daemon.sandbox.get().is_some() {
        return refused(move_id, "A move is claimed at the session's home.");
    }
    if move_id.is_empty()
        || move_id.len() > 64
        || !move_id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        return refused(
            move_id,
            "A move needs an id of its own: letters, digits, '-' and '_'.",
        );
    }
    if let Some(start) =
        start.filter(|start| !matches!(start.agent, AgentKind::Claude | AgentKind::Codex))
    {
        return refused(
            move_id,
            &format!("Not with {} yet.", start.agent.display_name()),
        );
    }
    let row = match (direction, session_id, start) {
        (MoveDirection::Out, None, Some(start)) => match begin(daemon, move_id, start, place).await
        {
            Ok(row) => row,
            Err(why) => return denied(move_id, &why),
        },
        (_, Some(reference), None) => match daemon.resolve_optional(reference).await {
            Ok(Some(row)) => row,
            Ok(None) => return refused(move_id, "There is no such session on this computer."),
            Err(err) => {
                return refused(
                    move_id,
                    &format!("This computer could not read its sessions: {err:#}"),
                )
            }
        },
        _ => {
            return refused(
                move_id,
                "A move names its session, or a session to begin, not both.",
            )
        }
    };
    if !matches!(row.agent, AgentKind::Claude | AgentKind::Codex) {
        return refused(
            move_id,
            &format!("Not with {} yet.", row.agent.display_name()),
        );
    }
    if direction == MoveDirection::Out && start.is_none() {
        if let Some(why) = stays_home(daemon, &row.session_uid).await {
            return refused(move_id, &why);
        }
        let account = crate::sandbox_signin::account_of(daemon, &row.session_uid, &row.agent)
            .and_then(|account| Ok(crate::sandbox_signin::ready(&row.agent, &account)?));
        if let Err(why) = account {
            return denied(move_id, &why);
        }
    }
    let uid = row.session_uid.clone();
    let claimed = daemon
        .db
        .run({
            let (uid, move_id, place) = (uid.clone(), move_id.to_string(), place.to_string());
            move |store| store.claim_move(&uid, &move_id, direction, &place)
        })
        .await;
    match claimed {
        Ok(Claim::Claimed) => {}
        Ok(Claim::Busy) => return refused(move_id, "This session is already moving."),
        Ok(Claim::Over) => return get(daemon, move_id).await,
        Ok(Claim::Refused(why)) => return refused(move_id, &why),
        Err(err) => return refused(move_id, &format!("The move could not be claimed: {err:#}")),
    }
    let mut message = state(move_id, MoveStage::Claimed, Some(&uid));
    if let ServerMessage::MoveState { root, cwd, .. } = &mut message {
        *root = Some(protocol::root_dir().to_string_lossy().into_owned());
        *cwd = Some(row.cwd.clone());
    }
    message
}

/// Why the session `uid` does not move out to a sandbox: another session started it and is listed as its starter (here
/// and not archived), or it started sessions that are still open (live, or in a sandbox or on the way to one).
async fn stays_home(daemon: &Arc<Daemon>, uid: &str) -> Option<String> {
    if daemon.remote_run(uid) {
        return Some("This session is already in a sandbox.".into());
    }
    if let Ok(Some(started)) = daemon.db.started_session(uid.to_string()).await {
        let main = started.main_uid;
        let archived = daemon.db.archived_runs().await;
        if !archived.is_ok_and(|runs| runs.contains(&main))
            && !matches!(daemon.db.get_session(main).await, Ok(None))
        {
            return Some("A session another session started stays where it started.".into());
        }
    }
    let children = daemon.db.started_from(uid.to_string()).await.ok()?;
    for child in children {
        let open = match daemon.db.get_session(child.clone()).await {
            Ok(Some(row)) => !matches!(row.lifecycle, Lifecycle::Exited | Lifecycle::Failed),
            _ => false,
        } || matches!(daemon.store.place(&child), Ok(Some(place)) if !place.here || place.move_id.is_some());
        if open {
            return Some(
                "This session has sessions it started that are still open, so it stays here."
                    .into(),
            );
        }
    }
    None
}

/// Record the session `start` names, which begins in a sandbox under `move_id`: its row, ended and never run, titled by
/// its first message, on the account any start would take, and the move's claim, before anything is sent. Again for the
/// same move, the session it recorded.
async fn begin(
    daemon: &Arc<Daemon>,
    move_id: &str,
    start: &SandboxStart,
    place: &str,
) -> Result<crate::store::SessionRow> {
    if let Ok(Some((uid, _))) = daemon.store.place_of_move(move_id) {
        return match daemon.db.get_session(uid).await {
            Ok(Some(row)) => Ok(row),
            _ => bail!("This computer could not read the session it recorded."),
        };
    }
    if !Path::new(&start.cwd).is_absolute() || !Path::new(&start.cwd).is_dir() {
        bail!("There is no folder {} on this computer.", start.cwd);
    }
    let account = crate::accounts::spread::choose(
        daemon,
        &protocol::root_dir(),
        &start.agent,
        start.model.as_deref(),
        &crate::start_session::phone_environment(),
        None,
    )
    .await?
    .context("Add an account before starting a session.")?;
    crate::sandbox_signin::ready(&start.agent, &account)?;
    let uid = protocol::uid::new()?;
    let row = dormant(uid, start.agent.clone(), start.cwd.clone());
    // Home takes it in its agent's own default mode: the mode a new session starts in.
    let kept = row.clone();
    let (move_id, place) = (move_id.to_string(), place.to_string());
    let title = start
        .prompt
        .as_deref()
        .and_then(|text| crate::store::title_of(&serde_json::json!({ "text": text })));
    daemon
        .db
        .run(move |store| {
            let account = Some(account.row_and_slot());
            store.begin_in_sandbox(
                &kept,
                account,
                &move_id,
                &place,
                Some("{}"),
                title.as_deref(),
            )
        })
        .await
        .context("The session could not be recorded")?;
    Ok(row)
}

/// Run the claimed move `move_id` with the sandbox a device handed home ([`ClientMessage::RunMove`]): at once its
/// stage, then each stage on `replies` as the move goes on.
#[allow(clippy::too_many_arguments)]
async fn run(
    daemon: &Arc<Daemon>,
    move_id: &str,
    address: &str,
    headers: &BTreeMap<String, String>,
    secret: &str,
    timer: Option<&protocol::ws::SandboxTimer>,
    interrupt: bool,
    replies: &UnboundedSender<ServerMessage>,
) -> ServerMessage {
    if daemon.sandbox.get().is_some() {
        return refused(move_id, "A move is run by the session's home.");
    }
    let Ok(Some((uid, place))) = daemon.store.place_of_move(move_id) else {
        return refused(move_id, "There is no such move.");
    };
    let Some(direction) = place
        .direction
        .filter(|_| place.move_id.as_deref() == Some(move_id))
    else {
        return get(daemon, move_id).await;
    };
    let target = Arc::new(Target {
        address: address.to_string(),
        headers: headers.clone(),
        secret: secret.to_string(),
        token: Mutex::new(None),
        session_uid: uid.clone(),
        timer: timer.cloned(),
        interrupt,
    });
    daemon
        .moves
        .targets
        .lock()
        .await
        .insert(move_id.to_string(), Arc::clone(&target));
    daemon
        .moves
        .listeners
        .lock()
        .await
        .entry(move_id.to_string())
        .or_default()
        .push(replies.clone());
    let mut running = daemon.moves.running.lock().await;
    if let Some((stage, _)) = running.get(move_id) {
        return state(move_id, *stage, Some(&uid));
    }
    let task = {
        let (daemon, move_id, uid) = (Arc::clone(daemon), move_id.to_string(), uid.clone());
        tokio::spawn(async move {
            let tell = |stage: MoveStage| {
                let daemon = Arc::clone(&daemon);
                let (move_id, uid) = (move_id.clone(), uid.clone());
                async move {
                    if let Some(entry) = daemon.moves.running.lock().await.get_mut(&move_id) {
                        entry.0 = stage;
                    }
                    tell_all(&daemon, &move_id, state(&move_id, stage, Some(&uid)), false).await;
                }
            };
            let outcome = match direction {
                MoveDirection::Out => go_out(&daemon, &uid, &move_id, &target, &tell).await,
                MoveDirection::Home => come_home(&daemon, &uid, &move_id, &target, &tell).await,
            };
            daemon.moves.running.lock().await.remove(&move_id);
            let said = match outcome {
                Ok(stage) => {
                    daemon.moves.targets.lock().await.remove(&move_id);
                    if stage == MoveStage::Home {
                        get(&daemon, &move_id).await
                    } else {
                        state(&move_id, stage, Some(&uid))
                    }
                }
                Err(Stop::Failed(why)) => {
                    daemon.moves.targets.lock().await.remove(&move_id);
                    crate::log_warn!("{uid}: its move {move_id} failed: {why}");
                    with_reason(state(&move_id, MoveStage::Failed, Some(&uid)), &why)
                }
                Err(Stop::Again(why)) => {
                    crate::log_warn!("{uid}: its move {move_id} stopped short: {why}");
                    with_reason(state(&move_id, MoveStage::Claimed, Some(&uid)), &why)
                }
            };
            tell_all(&daemon, &move_id, said, true).await;
        })
    };
    running.insert(
        move_id.to_string(),
        (MoveStage::Claimed, task.abort_handle()),
    );
    state(move_id, MoveStage::Claimed, Some(&uid))
}

/// Tell every connection that ran the move `move_id` its state, the last time when `last`.
async fn tell_all(daemon: &Daemon, move_id: &str, message: ServerMessage, last: bool) {
    let mut listeners = daemon.moves.listeners.lock().await;
    if let Some(replies) = listeners.get_mut(move_id) {
        replies.retain(|reply| reply.send(message.clone()).is_ok());
    }
    if last {
        listeners.remove(move_id);
    }
}

/// The session `uid` goes to the sandbox `target` under `move_id`.
async fn go_out<F, Fut>(
    daemon: &Arc<Daemon>,
    uid: &str,
    move_id: &str,
    target: &Target,
    tell: &F,
) -> Result<MoveStage, Stop>
where
    F: Fn(MoveStage) -> Fut,
    Fut: std::future::Future<Output = ()>,
{
    let _gate = daemon.move_gate(uid).await.lock_owned().await;
    let place = current(daemon, uid, move_id)?;
    let mut link = None;
    if place.here {
        let begun = daemon.store.begun_for(uid, move_id)?;
        let row = daemon
            .db
            .get_session(uid.to_string())
            .await?
            .context("the session is gone")?;
        if !begun {
            tell(MoveStage::Waiting).await;
            until_quiet(daemon, uid).await;
            stop_agent(daemon, uid).await?;
        }
        daemon
            .terminals
            .end(uid, protocol::ws::terminal_closed::MOVED);
        let mode = mode_at_home(daemon, uid, &row.agent).await;
        let (u, m) = (uid.to_string(), move_id.to_string());
        daemon
            .db
            .run(move |store| store.freeze_out(&u, &m, Some(&mode)))
            .await?;
        tell(MoveStage::Sending).await;
        let mut open = Link::open_new(target).await?;
        serves(&open, uid)?;
        // A sandbox made by an older app signs its agent in by itself.
        if open.minor >= SIGN_IN_MINOR {
            crate::sandbox_signin::give(daemon, &mut open, uid, move_id, &row.agent).await?;
        }
        // The code first, at the same path there. Its refusals are in words; the move holds, nothing moved, for the
        // device to cancel or run again.
        let folder = Path::new(&row.cwd);
        crate::log_info!("{uid}: its move {move_id} sends its code");
        let baseline = remote(target).send(move_id, folder, folder, None).await?;
        crate::log_info!("{uid}: its move {move_id} sent its code");
        let (u, m, kept) = (
            uid.to_string(),
            move_id.to_string(),
            serde_json::to_string(&baseline).context("the baseline")?,
        );
        daemon
            .db
            .run(move |store| store.keep_baseline(&u, &m, &kept))
            .await?;
        stage_package(daemon, &mut open, uid, move_id, &place).await?;
        let (u, m) = (uid.to_string(), move_id.to_string());
        match daemon.db.run(move |store| store.flip_out(&u, &m)).await? {
            Flip::Done(epoch) => {
                crate::log_info!(
                    "{uid}: its move {move_id}: home's record names the sandbox, epoch {epoch}"
                )
            }
            Flip::Refused(why) => {
                let _ = open
                    .ask(
                        move_id,
                        &ClientMessage::CancelMove {
                            move_id: move_id.into(),
                        },
                        ASK_WAIT,
                    )
                    .await;
                end(daemon, uid, move_id, "failed").await;
                return Err(Stop::Failed(why));
            }
        }
        link = Some(open);
    }
    let place = current(daemon, uid, move_id)?;
    let mut link = match link {
        Some(link) => link,
        None => {
            // A move carried on after its flip: the sandbox takes over what it holds, or the package again when it
            // has lost it (its daemon started again). Home's copy files nothing since the flip, so it is the same.
            let mut open = Link::open(target).await?;
            serves(&open, uid)?;
            let there = open
                .ask(
                    move_id,
                    &ClientMessage::GetMove {
                        move_id: move_id.into(),
                    },
                    ASK_WAIT,
                )
                .await?;
            if !matches!(
                there,
                ServerMessage::MoveState {
                    stage: MoveStage::Active,
                    ..
                }
            ) {
                stage_package(daemon, &mut open, uid, move_id, &place).await?;
            }
            open
        }
    };
    let epoch = place.epoch;
    match link
        .ask(
            move_id,
            &ClientMessage::ActivateMove {
                move_id: move_id.into(),
                epoch,
            },
            ASK_WAIT,
        )
        .await?
    {
        ServerMessage::MoveState {
            stage: MoveStage::Active,
            ..
        } => {}
        other => {
            return Err(Stop::Again(format!(
                "the sandbox did not take the session over: {other:?}"
            )))
        }
    }
    end(daemon, uid, move_id, "moved").await;
    crate::log_info!("{uid}: its move {move_id}: the sandbox writes it");
    Ok(MoveStage::Moved)
}

/// The session `uid` comes home from the sandbox `target` under `move_id`.
async fn come_home<F, Fut>(
    daemon: &Arc<Daemon>,
    uid: &str,
    move_id: &str,
    target: &Target,
    tell: &F,
) -> Result<MoveStage, Stop>
where
    F: Fn(MoveStage) -> Fut,
    Fut: std::future::Future<Output = ()>,
{
    let _gate = daemon.move_gate(uid).await.lock_owned().await;
    let place = current(daemon, uid, move_id)?;
    // The code has nowhere to land: said before the sandbox is asked to stop, so it goes on as it was.
    if !place.here {
        if let Some(baseline) = place.baseline.as_deref() {
            let baseline: crate::transfer::Baseline =
                serde_json::from_str(baseline).context("the baseline")?;
            if baseline.repository_gone() {
                end(daemon, uid, move_id, "failed").await;
                let at = crate::machine::computer_name().unwrap_or_else(|| "This computer".into());
                return Err(Stop::Failed(format!(
                    "{at} has no folder for this session."
                )));
            }
        }
    }
    let mut link = Link::open(target).await?;
    serves(&link, uid)?;
    if !place.here {
        tell(MoveStage::Waiting).await;
        let (parts, digest) = loop {
            match link
                .ask(
                    move_id,
                    &ClientMessage::FreezeMove {
                        move_id: move_id.into(),
                        interrupt: target.interrupt,
                    },
                    ASK_WAIT,
                )
                .await?
            {
                ServerMessage::MoveState {
                    stage: MoveStage::Frozen,
                    parts: Some(parts),
                    digest: Some(digest),
                    ..
                } => break (parts, digest),
                ServerMessage::MoveState {
                    stage: MoveStage::Waiting,
                    ..
                } => tokio::time::sleep(POLL).await,
                ServerMessage::MoveState { reason, .. } => {
                    return Err(Stop::Again(
                        reason.unwrap_or_else(|| "the sandbox did not stop".into()),
                    ))
                }
                _ => return Err(Stop::Again("the sandbox answered something else".into())),
            }
        };
        tell(MoveStage::Fetching).await;
        crate::log_info!("{uid}: its move {move_id} fetches its package, {parts} parts");
        let mut bytes = Vec::new();
        for part in 0..parts {
            match link
                .ask(
                    move_id,
                    &ClientMessage::FetchMove {
                        move_id: move_id.into(),
                        part,
                    },
                    ASK_WAIT,
                )
                .await?
            {
                ServerMessage::MovePart { data, .. } => bytes.extend(
                    base64::engine::general_purpose::STANDARD
                        .decode(data)
                        .context("a part that is not base64")?,
                ),
                _ => return Err(Stop::Again("the sandbox did not send a part".into())),
            }
        }
        if protocol::hash::sha256_hex(&bytes) != digest {
            return Err(Stop::Again(
                "the package home fetched is not the one the sandbox packed".into(),
            ));
        }
        let pkg: Package = serde_json::from_slice(&bytes).context("the package")?;
        crate::log_info!(
            "{uid}: its move {move_id} fetched its package, {} bytes",
            bytes.len()
        );
        let row = daemon
            .db
            .get_session(uid.to_string())
            .await?
            .context("the session has no record at home")?;
        if let Err(why) = can_start(daemon, uid, &row.agent).await {
            let _ = link
                .ask(
                    move_id,
                    &ClientMessage::CancelMove {
                        move_id: move_id.into(),
                    },
                    ASK_WAIT,
                )
                .await;
            end(daemon, uid, move_id, "failed").await;
            return Err(Stop::Failed(format!("{why} It stays in the sandbox.")));
        }
        let baseline: crate::transfer::Baseline = serde_json::from_str(
            place
                .baseline
                .as_deref()
                .context("home kept no record of the code it sent")?,
        )
        .context("the baseline")?;
        let landing = remote(target).receive(uid, move_id, &baseline).await?;
        crate::log_info!(
            "{uid}: its move {move_id} landed its code at {}",
            landing.path.display()
        );
        let mut pkg = pkg;
        if let Some(session) = pkg.session.as_mut() {
            session.insert(
                "cwd".into(),
                landing.path.to_string_lossy().into_owned().into(),
            );
        }
        let home = agent_home(daemon, uid, &row.agent)?;
        let (files, u) = (pkg.files.clone(), uid.to_string());
        // Home's own name for the thread, when it has one: a thread keeps its id through a move.
        let u2 = uid.to_string();
        let known = daemon
            .db
            .run(move |store| store.claude_session_ids(&u2))
            .await?;
        let (thread, sessions) = carried(&pkg, row.codex_thread_id.clone(), known)?;
        let agent = row.agent.clone();
        tokio::task::spawn_blocking(move || {
            let record = match agent {
                AgentKind::Codex => Record::Codex {
                    thread: thread
                        .as_deref()
                        .context("Codex named no thread for this session")?,
                },
                _ => Record::Claude {
                    sessions: &sessions,
                },
            };
            agent_record::write_files(home.as_deref(), &protocol::root_dir(), &files, &u, &record)
        })
        .await
        .context("putting the agent's record in place")??;
        run_folder(daemon, uid)?;
        let came_back = (landing.path != baseline.home).then(|| landing.branch.clone());
        let m = move_id.to_string();
        match daemon
            .db
            .run(move |store| store.flip_home(&m, &pkg, Some(&landing)))
            .await?
        {
            Flip::Done(epoch) => {
                crate::log_info!(
                    "{uid}: its move {move_id}: home's record names home, epoch {epoch}"
                );
                daemon.rebuild_session_facts(uid).await;
                // The folder the work landed in, its repository and branch, is read before the move is said to be over.
                daemon.read_tree(uid).await;
                if let Some(branch) = came_back {
                    let notice = protocol::event::PendingEvent::new(
                        &protocol::event::SessionKey::new(&row.session_uid, &row.session_id),
                        protocol::event::EventKind::Notification,
                        serde_json::json!({
                            "notification_type": protocol::event::notice::CAME_BACK,
                            "branch": branch,
                        }),
                        protocol::event::Source::Daemon,
                    )
                    .with_source_event_id(format!("came_back:{move_id}"));
                    if let Err(err) = daemon.ingest(notice).await {
                        crate::log_error!(
                            "{uid}: could not file the branch its work came back on: {err:#}"
                        );
                    }
                }
            }
            Flip::Refused(why) => {
                let _ = link
                    .ask(
                        move_id,
                        &ClientMessage::CancelMove {
                            move_id: move_id.into(),
                        },
                        ASK_WAIT,
                    )
                    .await;
                end(daemon, uid, move_id, "failed").await;
                return Err(Stop::Failed(why));
            }
        }
    }
    let epoch = current(daemon, uid, move_id)?.epoch;
    let usage = match link
        .ask(
            move_id,
            &ClientMessage::ReleaseMove {
                move_id: move_id.into(),
                epoch,
            },
            ASK_WAIT,
        )
        .await?
    {
        ServerMessage::MoveState {
            stage: MoveStage::Released,
            usage,
            ..
        } => usage,
        other => {
            return Err(Stop::Again(format!(
                "the sandbox did not give the session up: {other:?}"
            )))
        }
    };
    let (u, m) = (uid.to_string(), move_id.to_string());
    daemon
        .db
        .run(move |store| store.end_move_with_usage(&u, &m, "home", usage.as_ref()))
        .await?;
    crate::log_info!("{uid}: its move {move_id}: the sandbox gave it up");
    crate::starts::landed(daemon, uid).await;
    Ok(MoveStage::Home)
}

/// The session's place, while `move_id` holds it.
fn current(daemon: &Daemon, uid: &str, move_id: &str) -> Result<Place, Stop> {
    match daemon.store.place(uid)? {
        Some(place) if place.move_id.as_deref() == Some(move_id) => Ok(place),
        _ => Err(Stop::Failed("This move is over.".into())),
    }
}

/// The run's folder under the state root, which its agent's next start launches into: made for a session this daemon
/// takes over without one, as a start makes it.
pub(crate) fn run_folder(daemon: &Daemon, uid: &str) -> Result<()> {
    let root = daemon
        .relaunch_from
        .get()
        .map(|(root, _)| root.clone())
        .unwrap_or_else(protocol::root_dir);
    let dir = crate::claude_host::run_dir(&root, uid);
    if !dir.join("host.log").is_file() {
        crate::start_session::make_run_dir(&root, &dir)
            .with_context(|| format!("making the session's folder {}", dir.display()))?;
    }
    Ok(())
}

/// The sandbox `target`, for its code.
pub(crate) fn remote(target: &Target) -> crate::transfer::Remote {
    crate::transfer::Remote {
        address: target.address.clone(),
        headers: target.headers.clone(),
        secret: target.secret.clone(),
    }
}

/// The move `move_id` of `uid` is over at `stage`, the session where it now is.
async fn end(daemon: &Daemon, uid: &str, move_id: &str, stage: &'static str) {
    let (u, m) = (uid.to_string(), move_id.to_string());
    if let Err(err) = daemon
        .db
        .run(move |store| store.end_move(&u, &m, stage))
        .await
    {
        crate::log_error!("{uid}: could not keep that its move {move_id} ended: {err:#}");
    }
}

/// The sandbox on `link` serves the session `uid`, as its hello's answer names it: a sandbox of another session is
/// sent nothing and asked nothing, and the move holds for the right one.
fn serves(link: &Link, uid: &str) -> Result<(), Stop> {
    match link.sandbox.as_ref().map(|s| s.session_uid.as_str()) {
        Some(served) if served == uid => Ok(()),
        _ => Err(Stop::Again(
            "The sandbox home was handed serves another session; nothing was sent or taken.".into(),
        )),
    }
}

/// Make the package of the session `uid` its move out `move_id` sends, and stage it in the sandbox on `link` unless the
/// sandbox holds it already: a session that begins there sends no record, only its code.
async fn stage_package(
    daemon: &Arc<Daemon>,
    link: &mut Link,
    uid: &str,
    move_id: &str,
    place: &Place,
) -> Result<(), Stop> {
    let mut pkg = if daemon.store.begun_for(uid, move_id)? {
        Package {
            registrations: Vec::new(),
            session_uid: uid.to_string(),
            at: place.going_to.clone().unwrap_or_default(),
            session: None,
            rows: BTreeMap::new(),
            after_seq: 0,
            events: Vec::new(),
            files: Vec::new(),
        }
    } else {
        let row = daemon
            .db
            .get_session(uid.to_string())
            .await?
            .context("the session is gone")?;
        package_out(daemon, uid, move_id, &row).await?
    };
    pkg = daemon
        .db
        .run(move |store| {
            pkg.carry_push(store)?;
            Ok(pkg)
        })
        .await?;
    let bytes = serde_json::to_vec(&pkg).context("the package")?;
    let digest = protocol::hash::sha256_hex(&bytes);
    let there = link
        .ask(
            move_id,
            &ClientMessage::GetMove {
                move_id: move_id.into(),
            },
            ASK_WAIT,
        )
        .await?;
    if !matches!(
        there,
        ServerMessage::MoveState { stage: MoveStage::Staged, digest: Some(ref held), .. } if *held == digest
    ) {
        crate::log_info!(
            "{uid}: its move {move_id} sends its package, {} bytes",
            bytes.len()
        );
        send_package(link, move_id, uid, &bytes, &digest).await?;
    }
    crate::log_info!("{uid}: its move {move_id}: the sandbox holds the whole package");
    Ok(())
}

/// Send `bytes`, the package of `uid` with `digest`, in parts; the sandbox holds it whole and checked.
async fn send_package(
    link: &mut Link,
    move_id: &str,
    uid: &str,
    bytes: &[u8],
    digest: &str,
) -> Result<()> {
    let chunks: Vec<&[u8]> = if bytes.is_empty() {
        vec![&[][..]]
    } else {
        bytes.chunks(PART_BYTES).collect()
    };
    let parts = chunks.len() as u32;
    for (part, chunk) in chunks.into_iter().enumerate() {
        let reply = link
            .ask(
                move_id,
                &ClientMessage::StageMove {
                    move_id: move_id.into(),
                    session_uid: uid.into(),
                    part: part as u32,
                    parts,
                    digest: digest.into(),
                    data: base64::engine::general_purpose::STANDARD.encode(chunk),
                },
                ASK_WAIT,
            )
            .await?;
        match reply {
            ServerMessage::MoveState {
                stage: MoveStage::Staging | MoveStage::Staged,
                ..
            } => {}
            ServerMessage::MoveState { reason, .. } => {
                bail!(
                    "the sandbox did not keep the package: {}",
                    reason.unwrap_or_default()
                )
            }
            _ => bail!("the sandbox answered a part with something else"),
        }
    }
    match link
        .ask(
            move_id,
            &ClientMessage::GetMove {
                move_id: move_id.into(),
            },
            ASK_WAIT,
        )
        .await?
    {
        ServerMessage::MoveState {
            stage: MoveStage::Staged,
            digest: Some(held),
            ..
        } if held == digest => Ok(()),
        other => bail!("the sandbox does not hold the whole package: {other:?}"),
    }
}

/// The package of `row` going out under `move_id`: home's rows and events to the point it froze at, its agent's own
/// record and its attached files.
async fn package_out(
    daemon: &Arc<Daemon>,
    uid: &str,
    move_id: &str,
    row: &crate::store::SessionRow,
) -> Result<Package> {
    let (u, m) = (uid.to_string(), move_id.to_string());
    let pkg = daemon
        .db
        .run(move |store| store.package_out(&u, &m))
        .await?;
    with_files(daemon, uid, row, pkg).await
}

async fn with_files(
    daemon: &Daemon,
    uid: &str,
    row: &crate::store::SessionRow,
    mut pkg: Package,
) -> Result<Package> {
    let home = agent_home(daemon, uid, &row.agent)?.context("this agent keeps no record here")?;
    let sessions = claude_sessions(daemon, uid, row).await?;
    let (agent, thread) = (row.agent.clone(), row.codex_thread_id.clone());
    let uid = uid.to_string();
    pkg.files = tokio::task::spawn_blocking(move || {
        let record = match agent {
            AgentKind::Codex => Record::Codex {
                thread: thread
                    .as_deref()
                    .context("Codex named no thread for this session")?,
            },
            _ => Record::Claude {
                sessions: &sessions,
            },
        };
        let mut files = agent_record::read_record(&home, &record)?;
        files.extend(agent_record::read_uploads(&protocol::root_dir(), &uid)?);
        Ok::<_, anyhow::Error>(files)
    })
    .await
    .context("reading the agent's record")??;
    Ok(pkg)
}

/// The agent's own record a package carries: the Codex thread (`known`, home's name for it, else the package's) and
/// the Claude Code session ids `sessions` (home's own), its row and its events name. What a package may write is that
/// record and nothing else.
fn carried(
    pkg: &Package,
    known: Option<String>,
    mut sessions: Vec<String>,
) -> Result<(Option<String>, std::collections::BTreeSet<String>)> {
    let text = |row: &crate::store_move::Row, key: &str| row.get(key)?.as_str().map(str::to_string);
    let thread = known.or_else(|| {
        pkg.session
            .as_ref()
            .and_then(|s| text(s, "codex_thread_id"))
    });
    sessions.extend(pkg.events.iter().filter_map(|event| {
        let payload: serde_json::Value =
            serde_json::from_str(event.get("payload")?.as_str()?).ok()?;
        payload.get("session_id")?.as_str().map(str::to_string)
    }));
    let current = pkg
        .session
        .as_ref()
        .and_then(|s| text(s, "claude_session_id"));
    Ok((
        thread,
        agent_record::claude_sessions(current.as_deref(), sessions)?,
    ))
}

/// The Claude Code session ids `row` has had: its own and every one its events name.
async fn claude_sessions(
    daemon: &Daemon,
    uid: &str,
    row: &crate::store::SessionRow,
) -> Result<std::collections::BTreeSet<String>> {
    if row.agent != AgentKind::Claude {
        return Ok(Default::default());
    }
    let u = uid.to_string();
    let named = daemon
        .db
        .run(move |store| store.claude_session_ids(&u))
        .await?;
    agent_record::claude_sessions(row.claude_session_id.as_deref(), named)
}

/// The account the session `uid`'s agent runs on here: in a sandbox none; at home, the run's own, or, for a run that
/// has none recorded (one that began in a sandbox), the agent's active account, which its next start takes.
fn account(
    daemon: &Daemon,
    uid: &str,
    agent: &AgentKind,
) -> Result<Option<crate::accounts::AccountEnv>> {
    if daemon.sandbox.get().is_some() {
        return Ok(None);
    }
    let root = protocol::root_dir();
    Ok(
        match crate::accounts::AccountEnv::for_session(&daemon.store, &root, agent, uid)? {
            Some(account) => Some(account),
            None => crate::accounts::AccountEnv::active(&daemon.store, &root, agent)?,
        },
    )
}

/// The home of the session `uid`'s agent here: its account's folder, or the agent's own home.
fn agent_home(daemon: &Daemon, uid: &str, agent: &AgentKind) -> Result<Option<PathBuf>> {
    let account = account(daemon, uid, agent)?;
    Ok(agent_record::agent_home(
        agent,
        account.as_ref().map(|a| a.folder()),
        &crate::start_session::phone_environment(),
    ))
}

/// Give the sandbox the session `target` names is in its agent's sign-in again ([`ClientMessage::SignInSandbox`]).
async fn sign_in(daemon: &Arc<Daemon>, move_id: &str, target: &Target) -> Result<()> {
    let uid = &target.session_uid;
    let _gate = daemon.move_gate(uid).await.lock_owned().await;
    let row = daemon.db.get_session(uid.clone()).await?;
    let row = row.context("There is no such session on this computer.")?;
    if !matches!(daemon.store.place(uid)?, Some(place) if !place.here) {
        bail!("This session is not in a sandbox.");
    }
    let mut link = Link::open(target).await?;
    if serves(&link, uid).is_err() || link.minor < SIGN_IN_MINOR {
        bail!("This sandbox takes no sign-in from this computer. Move the session home.");
    }
    crate::sandbox_signin::give(daemon, &mut link, uid, move_id, &row.agent).await
}

/// Whether home's own agent can start the session `uid` (installed, signed in), or why not: on the account its next
/// start takes.
async fn can_start(daemon: &Daemon, uid: &str, agent: &AgentKind) -> Result<(), String> {
    let environment = crate::start_session::phone_environment();
    let account = Some(
        crate::sandbox_signin::account_of(daemon, uid, agent).map_err(|err| format!("{err:#}"))?,
    );
    let configured = daemon.config.agent_bin(agent);
    match agent {
        AgentKind::Claude => crate::start_session::claude_preflight(
            &environment,
            account.as_ref(),
            configured,
            false,
        )
        .await
        .map(|_| ())
        .map_err(|refusal| match refusal {
            protocol::ws::StartSessionResult::Failed { detail, .. } => detail,
            _ => "Claude Code cannot start here.".into(),
        }),
        AgentKind::Codex => {
            let ready = crate::start_session::codex_probe(&environment, configured)
                .await
                .map_err(|(_, detail)| detail)?;
            if crate::start_session::codex_signed_in(&environment, account.as_ref(), &ready.path)
                .await
            {
                Ok(())
            } else {
                Err(format!(
                    "Codex on {} isn’t signed in.",
                    crate::start_session::this_computer()
                ))
            }
        }
        other => Err(format!("Not with {} yet.", other.display_name())),
    }
}

/// Home takes back the session `reference` whose work in its sandbox cannot come home ([`ClientMessage::LoseMove`]).
async fn lose(daemon: &Arc<Daemon>, lose_id: &str, reference: &str) -> ServerMessage {
    if daemon.sandbox.get().is_some() {
        return refused(lose_id, "A session is ended from its home.");
    }
    let row = match daemon.resolve_optional(reference).await {
        Ok(Some(row)) => row,
        Ok(None) => return refused(lose_id, "There is no such session on this computer."),
        Err(err) => {
            return refused(
                lose_id,
                &format!("This computer could not read its sessions: {err:#}"),
            )
        }
    };
    let uid = row.session_uid;
    let Ok(Some(place)) = daemon.store.place(&uid) else {
        return with_reason(
            state(lose_id, MoveStage::Home, Some(&uid)),
            "This session is at home.",
        );
    };
    let move_id = place.move_id.clone().unwrap_or_default();
    if daemon.moves.running.lock().await.contains_key(&move_id) {
        return refused(lose_id, "This session is moving.");
    }
    let _gate = daemon.move_gate(&uid).await.lock_owned().await;
    let u = uid.clone();
    match daemon.db.run(move |store| store.lose_place(&u)).await {
        Ok(true) => {
            daemon.moves.targets.lock().await.remove(&move_id);
            crate::log_info!(
                "{uid}: its sandbox could not give it back; home's record names home again"
            );
            // Remove asks for this: the session that started it hears that it was removed.
            crate::starts::report(daemon, &uid, crate::starts::Ending::Removed, None).await;
            with_reason(
                state(lose_id, MoveStage::Home, Some(&uid)),
                "Work only in the sandbox is lost.",
            )
        }
        Ok(false) => with_reason(
            state(lose_id, MoveStage::Home, Some(&uid)),
            "This session is at home.",
        ),
        Err(err) => refused(
            lose_id,
            &format!("The session could not be taken back: {err:#}"),
        ),
    }
}

/// Where the move `move_id` stands ([`ClientMessage::GetMove`]), at home or in a sandbox.
async fn get(daemon: &Arc<Daemon>, move_id: &str) -> ServerMessage {
    if daemon.sandbox.get().is_some() {
        return sandbox_stage(daemon, move_id).await;
    }
    if let Some((stage, _)) = daemon.moves.running.lock().await.get(move_id) {
        return state(move_id, *stage, None);
    }
    match daemon.store.place_of_move(move_id) {
        Ok(Some((uid, place))) if place.move_id.as_deref() == Some(move_id) => {
            state(move_id, MoveStage::Claimed, Some(&uid))
        }
        Ok(Some((uid, place))) => {
            let stage = match place.last_stage.as_deref() {
                Some("moved") => MoveStage::Moved,
                Some("home") => MoveStage::Home,
                Some("cancelled") => MoveStage::Cancelled,
                _ => MoveStage::Failed,
            };
            let mut message = state(move_id, stage, Some(&uid));
            if let ServerMessage::MoveState {
                stage: MoveStage::Home,
                usage,
                ..
            } = &mut message
            {
                *usage = place
                    .last_usage
                    .as_deref()
                    .and_then(|s| serde_json::from_str(s).ok());
            }
            message
        }
        _ => state(move_id, MoveStage::Unknown, None),
    }
}

/// Give up the move `move_id` ([`ClientMessage::CancelMove`]): at home before its write, the session where it was; in a
/// sandbox, what it staged, or its freeze.
pub(crate) async fn cancel(daemon: &Arc<Daemon>, move_id: &str) -> ServerMessage {
    if let Some(sandbox) = daemon.sandbox.get() {
        // A freeze waiting for its turn sees this and does not freeze; one already made is undone here.
        daemon.moves.staging.lock().await.remove(move_id);
        daemon.moves.frozen.lock().await.remove(move_id);
        let (u, m) = (sandbox.session_uid.clone(), move_id.to_string());
        let _ = daemon.db.run(move |store| store.unfreeze(&u, &m)).await;
        // Answered `active` when this sandbox writes its session, whichever move it froze for, if any.
        return match daemon.store.place(&sandbox.session_uid) {
            Ok(Some(place)) if place.here => {
                state(move_id, MoveStage::Active, Some(&sandbox.session_uid))
            }
            _ => sandbox_stage(daemon, move_id).await,
        };
    }
    let Ok(Some((uid, place))) = daemon.store.place_of_move(move_id) else {
        return state(move_id, MoveStage::Unknown, None);
    };
    if !place.here && move_id == format!("home-{uid}") {
        return state(move_id, MoveStage::Frozen, Some(&uid));
    }
    // Only a move that waits for its agent's turn is stopped; one that sends or takes the session is never cut.
    {
        let mut running = daemon.moves.running.lock().await;
        if let Some((stage, _)) = running
            .get(move_id)
            .filter(|(stage, _)| *stage != MoveStage::Waiting)
        {
            return with_reason(
                state(move_id, *stage, Some(&uid)),
                "This session is moving.",
            );
        }
        if let Some((_, task)) = running.remove(move_id) {
            task.abort();
        }
    }
    let _gate = daemon.move_gate(&uid).await.lock_owned().await;
    // One write that a flip already made wins: then the move finishes when it is run again.
    let (u, m) = (uid.clone(), move_id.to_string());
    match daemon.db.run(move |store| store.cancel_move(&u, &m)).await {
        Ok(true) => {}
        Ok(false) => {
            let now = get(daemon, move_id).await;
            return match now {
                ServerMessage::MoveState { stage: MoveStage::Claimed, .. } => with_reason(
                    now,
                    "Too late to cancel: the session has changed place; the move finishes when it is run again.",
                ),
                other => other,
            };
        }
        Err(err) => return with_reason(get(daemon, move_id).await, &format!("{err:#}")),
    }
    let target = daemon.moves.targets.lock().await.remove(move_id);
    let mut said = state(move_id, MoveStage::Cancelled, Some(&uid));
    if place.direction == Some(MoveDirection::Home) {
        // The sandbox writes the session again; one that cannot be told waits, frozen, for the next move home.
        let unfrozen = match target {
            Some(target) => match Link::open(&target).await {
                Ok(mut link) => matches!(
                    link.ask(
                        move_id,
                        &ClientMessage::CancelMove {
                            move_id: move_id.into()
                        },
                        ASK_WAIT
                    )
                    .await,
                    Ok(ServerMessage::MoveState {
                        stage: MoveStage::Active,
                        ..
                    })
                ),
                Err(_) => false,
            },
            None => false,
        };
        if !unfrozen {
            said = with_reason(
                said,
                "Cancelled. The sandbox was not reached, so it waits for the session to be moved home again.",
            );
        }
    }
    if daemon.store.begun_for(&uid, move_id).unwrap_or(false) {
        // A session another one started and the call was told began: its starter hears it did not.
        crate::starts::report(daemon, &uid, crate::starts::Ending::Died, None).await;
        if let Err(err) = daemon
            .db
            .run({
                let uid = uid.clone();
                move |store| store.delete_exited_session(&uid)
            })
            .await
        {
            crate::log_error!("{uid}: could not remove the session that never began: {err:#}");
        }
    }
    said
}

/// Until the session `uid`'s turn has ended and no card of it is open.
pub(crate) async fn until_quiet(daemon: &Arc<Daemon>, uid: &str) {
    loop {
        let running = match daemon.codex_commands(uid).await {
            Some(commands) => {
                let (reply, told) = tokio::sync::oneshot::channel();
                commands
                    .send(crate::codex_host::LinkCommand::TurnRunning(reply))
                    .is_ok()
                    && told.await.unwrap_or(true)
            }
            None => daemon
                .db
                .turn_running(uid.to_string())
                .await
                .unwrap_or(true),
        };
        if !running && !daemon.replaying(uid).await && !daemon.has_pending_card(uid).await {
            return;
        }
        tokio::time::sleep(POLL).await;
    }
}

/// End the session `uid`'s agent, when it runs: its end is filed as any process's end, marked the move's
/// ([`protocol::event::MOVED`]), which its next message starts again, wherever it is then.
async fn stop_agent(daemon: &Arc<Daemon>, uid: &str) -> Result<()> {
    let _stopping = Stopping::new(&daemon.moves, uid);
    if !daemon.stop_through_link(uid).await {
        return Ok(());
    }
    let deadline = tokio::time::Instant::now() + STOP_WAIT;
    if crate::switch::ended_for_move(daemon, uid, deadline).await {
        Ok(())
    } else {
        bail!("the session's agent did not end")
    }
}

/// The mode the session `uid` goes back to at home, as a move out keeps it: the mode it goes on in at home now
/// ([`mode_from`]), else the agent's mode that asks, as JSON.
async fn mode_at_home(daemon: &Daemon, uid: &str, agent: &AgentKind) -> String {
    mode_from(daemon, uid, agent)
        .await
        .map_or_else(|| ask_mode(agent), |(mode, _)| mode)
        .to_string()
}

/// The mode home kept for the session at `place` ([`mode_at_home`], [`chosen_at_home`]), as JSON: null when it kept
/// none.
fn kept_at_home(place: &Place) -> serde_json::Value {
    place
        .home_mode
        .as_deref()
        .and_then(|kept| serde_json::from_str(kept).ok())
        .unwrap_or_default()
}

/// The mode a run of the session `uid` starts, or starts again, in at this daemon, as home keeps a mode (Claude Code's
/// mode, or Codex's approval policy, sandbox and collaboration mode), with the event it holds as of; none for a session
/// that never left home and has no mode filed:
/// - in a sandbox, the newest mode filed there, else the mode that asks nothing;
/// - at home, for a session that never left, the newest mode filed;
/// - at home, back from a sandbox, the mode the person chose at home: the one home keeps for it ([`mode_at_home`],
///   [`chosen_at_home`]), unless a mode was filed after both its return and that keeping, by a run home started in it
///   or by the person; the agent's mode that asks when home keeps none this build kept, since a mode an earlier build
///   kept or filed there may be one no one chose.
///
/// A mode filed counts whether or not a rewind cut it: a rewind takes turns away, never the mode chosen after them. A
/// read that fails decides the agent's mode that asks. So a run at home starts in a mode that asks nothing only where
/// the person chose it at home.
pub(crate) async fn mode_from(
    daemon: &Daemon,
    uid: &str,
    agent: &AgentKind,
) -> Option<(serde_json::Value, u64)> {
    let u = uid.to_string();
    let read = daemon
        .db
        .run(move |store| Ok((store.place(&u)?, store.newest_mode_filed(&u)?)))
        .await;
    let (place, filed) = match read {
        Ok(read) => read,
        Err(err) => {
            crate::log_error!(
                "{uid}: its place or its modes could not be read, so it starts in the mode that asks: {err:#}"
            );
            return Some((ask_mode(agent), 0));
        }
    };
    let filed = filed.map(|event| {
        let mode = match agent {
            AgentKind::Codex => serde_json::json!({
                "approval_policy": event.payload["approval_policy"],
                "sandbox": event.payload["sandbox"],
                "collaboration_mode": event.payload["collaboration_mode"],
            }),
            _ => serde_json::json!({
                "mode": protocol::facts::permission_mode_fact(&event).map(|fact| fact.value),
            }),
        };
        (mode, event.seq)
    });
    let sandbox = daemon.sandbox.get().is_some();
    let Some(place) = place.filter(|place| sandbox || (place.here && place.epoch > 0)) else {
        return filed;
    };
    let since = place.arrived_seq;
    if sandbox || (place.here && place.at != HOME) {
        return Some(
            filed
                .filter(|(_, seq)| *seq > since)
                .unwrap_or_else(|| (free_mode(agent), since)),
        );
    }
    let mut kept = kept_at_home(&place);
    let Some(kept_at) = kept["seq"].as_u64() else {
        return Some((ask_mode(agent), since));
    };
    let since = since.max(kept_at);
    if let Some(filed) = filed.filter(|(_, seq)| *seq > since) {
        return Some(filed);
    }
    if let Some(kept) = kept.as_object_mut() {
        kept.remove("seq");
    }
    Some((kept, since))
}

/// The person's choice of `chosen`, a mode of the run `uid`'s agent's menu, which its agent took or may have taken: at
/// home, for a session back from a sandbox, the mode home keeps for it from then on ([`mode_from`]), as of its log's
/// newest event; a Codex run's Plan with the approval policy and sandbox it goes on in.
pub(crate) async fn chosen_at_home(daemon: &Daemon, uid: &str, agent: &AgentKind, chosen: &str) {
    if daemon.sandbox.get().is_some() || daemon.remote_run(uid) {
        return;
    }
    let mode = match agent {
        AgentKind::Codex => {
            let Some((mut mode, _)) = mode_from(daemon, uid, agent).await else {
                return;
            };
            crate::codex_host::put_in_mode(&mut mode, chosen);
            mode
        }
        _ => serde_json::json!({"mode": chosen}),
    };
    let (u, kept) = (uid.to_string(), mode.to_string());
    if let Err(err) = daemon
        .db
        .run(move |store| store.keep_home_mode(&u, &kept))
        .await
    {
        crate::log_error!("{uid}: the mode chosen for it at home could not be kept: {err:#}");
    }
}

/// The permission mode a Claude Code run of the session `uid` starts, or starts again, in at this daemon
/// ([`mode_from`]).
pub(crate) async fn claude_mode(daemon: &Daemon, uid: &str) -> Option<String> {
    let (mode, _) = mode_from(daemon, uid, &AgentKind::Claude).await?;
    mode["mode"].as_str().map(str::to_string)
}

/// What a Codex run of the session `uid` resumes, or starts a thread, with at this daemon: `kept`, the newest settings
/// filed for it, with the approval policy, sandbox and collaboration mode it starts in ([`mode_from`]) in their place.
pub(crate) async fn codex_settings(
    daemon: &Daemon,
    uid: &str,
    kept: Option<serde_json::Value>,
) -> Option<serde_json::Value> {
    let Some((mode, _)) = mode_from(daemon, uid, &AgentKind::Codex).await else {
        return kept;
    };
    let mut settings = kept.unwrap_or_else(|| serde_json::json!({}));
    for key in ["approval_policy", "sandbox", "collaboration_mode"] {
        settings[key] = mode[key].clone();
    }
    Some(settings)
}

/// The value of `mode`, as home keeps a mode, in its agent's mode menu: what a session's mode chip reads.
pub(crate) fn menu_mode(agent: &AgentKind, mode: &serde_json::Value) -> Option<String> {
    match agent {
        AgentKind::Codex => protocol::facts::codex_mode(
            mode["approval_policy"].as_str()?,
            mode["sandbox"].as_str()?,
            mode["collaboration_mode"].as_str().unwrap_or("default"),
        )
        .map(str::to_string),
        _ => mode["mode"].as_str().map(str::to_string),
    }
}

/// The mode that asks before it edits, by agent, as home keeps a mode: Claude Code's Ask before edits, Codex's preset
/// Default.
fn ask_mode(agent: &AgentKind) -> serde_json::Value {
    match agent {
        AgentKind::Codex => {
            serde_json::json!({"approval_policy": "on-request", "sandbox": "workspaceWrite",
            "collaboration_mode": "default"})
        }
        _ => serde_json::json!({"mode": "default"}),
    }
}

/// The mode that asks nothing, by agent, as home keeps a mode: a sandbox's ([`sandbox_mode`]).
fn free_mode(agent: &AgentKind) -> serde_json::Value {
    match agent {
        AgentKind::Codex => {
            serde_json::json!({"approval_policy": "never", "sandbox": "dangerFullAccess",
            "collaboration_mode": "default"})
        }
        _ => serde_json::json!({"mode": SANDBOX_CLAUDE_MODE}),
    }
}

/// The mode a run in a sandbox starts in, by its agent: one that asks nothing.
pub(crate) fn sandbox_mode(agent: &AgentKind) -> &'static str {
    match agent {
        AgentKind::Codex => "full-access",
        _ => SANDBOX_CLAUDE_MODE,
    }
}

const SANDBOX_CLAUDE_MODE: &str = "bypassPermissions";

/// The line a start in a sandbox carries in its brief (GT8): git there never asks for a sign-in, and pull requests are
/// opened from home. Its agent is sent it after the person's words; their row keeps their words ([`persons_words`]).
pub(crate) const NO_GITHUB: &str =
    "No GitHub access here; CodeConnect\u{2019}s Create PR opens pull requests.";

/// The person's own words in `prompt`, a start's first message as its agent was sent it: in a sandbox, without the
/// [`NO_GITHUB`] line the start put after them (only the paths of the start's files follow that line).
pub(crate) fn persons_words(daemon: &Daemon, prompt: &str) -> String {
    let line = format!("\n\n{NO_GITHUB}");
    match (daemon.sandbox.get(), prompt.rsplit_once(line.as_str())) {
        (Some(_), Some((words, after))) => format!("{words}{after}"),
        _ => prompt.to_string(),
    }
}

// ---------------------------------------------------------------------------------------------------------------------
// A sandbox
// ---------------------------------------------------------------------------------------------------------------------

/// The session this sandbox serves, when this daemon is one.
fn served(daemon: &Daemon) -> Option<String> {
    daemon
        .sandbox
        .get()
        .map(|sandbox| sandbox.session_uid.clone())
}

fn frozen_reply(move_id: &str, uid: &str, bytes: &[u8]) -> ServerMessage {
    let mut message = state(move_id, MoveStage::Frozen, Some(uid));
    if let ServerMessage::MoveState { digest, parts, .. } = &mut message {
        *digest = Some(protocol::hash::sha256_hex(bytes));
        *parts = Some(bytes.len().div_ceil(PART_BYTES).max(1) as u32);
    }
    message
}

/// Where the move `move_id` stands in this sandbox.
async fn sandbox_stage(daemon: &Arc<Daemon>, move_id: &str) -> ServerMessage {
    let Some(uid) = served(daemon) else {
        return state(move_id, MoveStage::Unknown, None);
    };
    if let Some(staging) = daemon.moves.staging.lock().await.get(move_id) {
        let whole = staging.parts.iter().all(Option::is_some);
        let mut message = state(
            move_id,
            if whole {
                MoveStage::Staged
            } else {
                MoveStage::Staging
            },
            Some(&uid),
        );
        if let ServerMessage::MoveState { digest, parts, .. } = &mut message {
            *digest = Some(staging.digest.clone());
            *parts = Some(staging.parts.iter().filter(|p| p.is_some()).count() as u32);
        }
        return message;
    }
    if let Some(frozen) = daemon.moves.frozen.lock().await.get(move_id) {
        return match frozen {
            Some(bytes) => frozen_reply(move_id, &uid, bytes),
            None => state(move_id, MoveStage::Waiting, Some(&uid)),
        };
    }
    match daemon.store.place(&uid) {
        Ok(Some(place))
            if place.move_id.as_deref() == Some(move_id)
                || place.last_move.as_deref() == Some(move_id) =>
        {
            let stage = match place.last_stage.as_deref() {
                _ if place.move_id.as_deref() == Some(move_id) => MoveStage::Waiting,
                Some("released") => MoveStage::Released,
                _ => MoveStage::Active,
            };
            let mut message = state(move_id, stage, Some(&uid));
            if let ServerMessage::MoveState { epoch, usage, .. } = &mut message {
                *epoch = Some(place.epoch);
                if stage == MoveStage::Released {
                    match daemon.timer.lock().unwrap().finish(&daemon.store) {
                        Ok(total) => *usage = Some(total),
                        Err(err) => return refused(move_id, &format!("{err:#}")),
                    }
                }
            }
            message
        }
        _ => state(move_id, MoveStage::Unknown, Some(&uid)),
    }
}

/// Hold part `part` of the package `move_id` sends ([`ClientMessage::StageMove`]).
async fn stage(
    daemon: &Arc<Daemon>,
    move_id: &str,
    session_uid: &str,
    part: u32,
    parts: u32,
    digest: &str,
    data: &str,
) -> ServerMessage {
    if daemon.sandbox.get().is_none()
        && matches!(daemon.store.place(session_uid), Ok(Some(p)) if p.at == HOME && p.last_move.as_deref() == Some(move_id))
    {
        return state(move_id, MoveStage::Staged, Some(session_uid));
    }
    let uid = match served(daemon) {
        Some(uid) => uid,
        None if matches!(daemon.store.remote_baseline(session_uid), Ok(Some(_))) => {
            session_uid.into()
        }
        None => return refused(move_id, "Only a sandbox takes a session in."),
    };
    if session_uid != uid {
        return refused(move_id, &format!("This sandbox serves only session {uid}."));
    }
    if matches!(daemon.store.place(&uid), Ok(Some(_))) {
        return sandbox_stage(daemon, move_id).await;
    }
    let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(data) else {
        return refused(move_id, "A part that is not base64.");
    };
    if parts == 0 || part >= parts || parts as usize > protocol::ws::MAX_CLIENT_MESSAGE_BYTES {
        return refused(move_id, "A part out of its package.");
    }
    {
        let mut staging = daemon.moves.staging.lock().await;
        let entry = staging
            .entry(move_id.to_string())
            .or_insert_with(|| Staging {
                session_uid: uid.clone(),
                digest: digest.to_string(),
                parts: vec![None; parts as usize],
            });
        if entry.digest != digest || entry.parts.len() != parts as usize {
            *entry = Staging {
                session_uid: uid.clone(),
                digest: digest.to_string(),
                parts: vec![None; parts as usize],
            };
        }
        if entry.session_uid != uid {
            return refused(move_id, "Wrong session");
        }
        entry.parts[part as usize] = Some(bytes);
        if entry.parts.iter().all(Option::is_some) {
            let whole: Vec<u8> = entry.parts.iter().flatten().flatten().copied().collect();
            if protocol::hash::sha256_hex(&whole) != entry.digest {
                staging.remove(move_id);
                return refused(move_id, "The package did not arrive whole.");
            }
        }
    }
    if daemon.sandbox.get().is_none() {
        return state(move_id, MoveStage::Staged, Some(&uid));
    }
    sandbox_stage(daemon, move_id).await
}

/// Take the staged session over under `epoch` ([`ClientMessage::ActivateMove`]): its agent's record and attached files
/// in place, then its rows and events, one write.
async fn activate(daemon: &Arc<Daemon>, move_id: &str, epoch: u64) -> ServerMessage {
    let Some(uid) = served(daemon) else {
        return refused(move_id, "Only a sandbox takes a session in.");
    };
    let _gate = daemon.move_gate(&uid).await.lock_owned().await;
    if !matches!(daemon.store.workspace_cwd(&uid), Ok(None)) {
        return refused(move_id, "The agent runs on a computer.");
    }
    if let Ok(Some(place)) = daemon.store.place(&uid) {
        if place.last_move.as_deref() == Some(move_id) && place.epoch == epoch {
            return sandbox_stage(daemon, move_id).await;
        }
    }
    let whole = match daemon.moves.staging.lock().await.get(move_id) {
        Some(staging)
            if staging.parts.iter().all(Option::is_some) && staging.session_uid == uid =>
        {
            staging
                .parts
                .iter()
                .flatten()
                .flatten()
                .copied()
                .collect::<Vec<u8>>()
        }
        _ => {
            return refused(
                move_id,
                "This sandbox holds no whole package for that move.",
            )
        }
    };
    let taken = async {
        let pkg: Package = serde_json::from_slice(&whole).context("the package")?;
        anyhow::ensure!(pkg.session_uid == uid, "a package of another session");
        let agent = pkg
            .session
            .as_ref()
            .and_then(|s| s.get("agent")?.as_str())
            .map(AgentKind::from_str_lossy);
        let home = agent.as_ref().and_then(|agent| {
            agent_record::agent_home(agent, None, &crate::start_session::phone_environment())
        });
        let (files, u) = (pkg.files.clone(), uid.clone());
        let (thread, sessions) = carried(&pkg, None, Vec::new())?;
        tokio::task::spawn_blocking(move || {
            let record = match (agent, thread.as_deref()) {
                (Some(AgentKind::Codex), Some(thread)) => Record::Codex { thread },
                _ => Record::Claude {
                    sessions: &sessions,
                },
            };
            agent_record::write_files(home.as_deref(), &protocol::root_dir(), &files, &u, &record)
        })
        .await??;
        if pkg.session.is_some() {
            run_folder(daemon, &uid)?;
        }
        let m = move_id.to_string();
        daemon
            .db
            .run(move |store| store.activate(&m, epoch, &pkg))
            .await
    };
    match taken.await {
        Ok(()) => {
            daemon.moves.staging.lock().await.remove(move_id);
            daemon.rebuild_session_facts(&uid).await;
            sandbox_stage(daemon, move_id).await
        }
        Err(err) => refused(
            move_id,
            &format!("This sandbox could not take the session over: {err:#}"),
        ),
    }
}

/// Stop writing the session and pack what goes home ([`ClientMessage::FreezeMove`]): once its turn has ended, its
/// agent and its shell stopped. Answered at once with where the freeze stands; home asks again until it is `frozen`.
async fn freeze(daemon: &Arc<Daemon>, move_id: &str, interrupt: bool) -> ServerMessage {
    let Some(uid) = served(daemon) else {
        return refused(move_id, "Only a sandbox sends a session home.");
    };
    match daemon.store.place(&uid) {
        // It writes the session, or it froze for a move home that was given up, which passes to this one.
        Ok(Some(place)) if place.here || (place.move_id.is_some() && place.at != HOME) => {}
        _ => return refused(move_id, "This sandbox does not write the session."),
    }
    {
        let mut frozen = daemon.moves.frozen.lock().await;
        if frozen.contains_key(move_id) {
            drop(frozen);
            return sandbox_stage(daemon, move_id).await;
        }
        frozen.insert(move_id.to_string(), None);
    }
    let (daemon2, move_id2) = (Arc::clone(daemon), move_id.to_string());
    tokio::spawn(async move {
        let daemon = daemon2;
        let move_id = move_id2;
        let packed = async {
            let _gate = daemon.move_gate(&uid).await.lock_owned().await;
            // An End does not wait for the turn: the agent stops at once and the turn it cut ends with it.
            if interrupt {
                stop_agent(&daemon, &uid).await?;
            }
            until_quiet(&daemon, &uid).await;
            // A title being written for it goes home with it.
            daemon.title_written(&uid).await;
            stop_agent(&daemon, &uid).await?;
            daemon
                .terminals
                .end(&uid, protocol::ws::terminal_closed::MOVED);
            let (u, m) = (uid.clone(), move_id.clone());
            daemon
                .db
                .run(move |store| store.freeze_here(&u, &m))
                .await?;
            // Given up while its turn ran or it froze: written again, as the cancel found it not yet frozen.
            if !daemon.moves.frozen.lock().await.contains_key(&move_id) {
                let (u, m) = (uid.clone(), move_id.clone());
                daemon.db.run(move |store| store.unfreeze(&u, &m)).await?;
                return Ok(None);
            }
            let (u, m) = (uid.clone(), move_id.clone());
            let pkg = daemon
                .db
                .run(move |store| store.package_home(&u, &m))
                .await?;
            let row = daemon
                .db
                .get_session(uid.clone())
                .await?
                .context("the session is gone")?;
            let pkg = with_files(&daemon, &uid, &row, pkg).await?;
            Ok::<_, anyhow::Error>(Some(serde_json::to_vec(&pkg)?))
        };
        match packed.await {
            Ok(Some(bytes)) => {
                // Kept only while the move home still wants it: a cancel removed it and wrote the session again.
                if let Some(entry) = daemon.moves.frozen.lock().await.get_mut(&move_id) {
                    *entry = Some(Arc::new(bytes));
                }
            }
            Ok(None) => {}
            Err(err) => {
                crate::log_error!("{uid}: could not pack the session to send it home: {err:#}");
                daemon.moves.frozen.lock().await.remove(&move_id);
                let _ = daemon
                    .db
                    .run({
                        let (u, m) = (uid.clone(), move_id.clone());
                        move |store| store.unfreeze(&u, &m)
                    })
                    .await;
            }
        }
    });
    sandbox_stage(daemon, move_id).await
}

/// Part `part` of the frozen package `move_id` ([`ClientMessage::FetchMove`]).
async fn fetch(daemon: &Arc<Daemon>, move_id: &str, part: u32) -> ServerMessage {
    let bytes = match daemon.moves.frozen.lock().await.get(move_id) {
        Some(Some(bytes)) => Arc::clone(bytes),
        _ => return refused(move_id, "This sandbox has packed nothing for that move."),
    };
    let start = part as usize * PART_BYTES;
    if start > bytes.len() || (start == bytes.len() && start > 0) {
        return refused(move_id, "A part out of its package.");
    }
    let end = (start + PART_BYTES).min(bytes.len());
    ServerMessage::MovePart {
        move_id: move_id.to_string(),
        part,
        data: base64::engine::general_purpose::STANDARD.encode(&bytes[start..end]),
    }
}

/// Home's record names home again under `epoch` ([`ClientMessage::ReleaseMove`]): this copy refuses every change.
async fn release(daemon: &Arc<Daemon>, move_id: &str, epoch: u64) -> ServerMessage {
    let Some(uid) = served(daemon) else {
        return refused(move_id, "Only a sandbox gives a session back.");
    };
    if let Ok(Some(place)) = daemon.store.place(&uid) {
        if place.last_move.as_deref() == Some(move_id) {
            return sandbox_stage(daemon, move_id).await;
        }
    }
    let (u, m) = (uid.clone(), move_id.to_string());
    if let Err(err) = daemon
        .db
        .run(move |store| store.release(&u, &m, epoch))
        .await
    {
        return refused(move_id, &format!("{err:#}"));
    }
    daemon
        .terminals
        .end(&uid, protocol::ws::terminal_closed::MOVED);
    daemon.moves.frozen.lock().await.remove(move_id);
    sandbox_stage(daemon, move_id).await
}

/// Why a message about the session `uid` is refused here, when its place refuses it: another place writes it now,
/// or a move holds it.
pub(crate) fn refusal(daemon: &Daemon, uid: &str) -> Option<String> {
    let place = daemon.store.place(uid).ok().flatten()?;
    if place.move_id.is_some() {
        return Some("This session is moving.".to_string());
    }
    let at = if place.at == HOME {
        "its home".to_string()
    } else {
        place.at.clone()
    };
    (!place.here).then(|| format!("This session is in {at} now: it changes only there."))
}
