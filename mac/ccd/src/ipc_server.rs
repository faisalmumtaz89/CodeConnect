//! Unix-socket server at `~/.codeconnect/ccd.sock`.
//!
//! Every client is served by one uniform loop: every connection gets a writer
//! task fed by an mpsc channel, so nothing has to own the socket exclusively.
//!
//! Connections are inbound-only: the daemon never dials a session.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use anyhow::{bail, Context, Result};
use protocol::ipc::{ClientFrame, DaemonFrame, MAX_FRAME_BYTES};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::mpsc;

use crate::state::Daemon;

pub async fn serve(daemon: Arc<Daemon>, socket_path: PathBuf) -> Result<()> {
    if let Some(parent) = socket_path.parent() {
        std::fs::create_dir_all(parent)
            .with_context(|| format!("creating {}", parent.display()))?;
    }
    reclaim_socket(&socket_path).await?;

    let listener = UnixListener::bind(&socket_path)
        .with_context(|| format!("binding {}", socket_path.display()))?;
    // The socket is the daemon's local trust boundary: owner-only.
    set_owner_only(&socket_path)?;
    crate::log_info!("ipc listening on {}", socket_path.display());

    // One permit per live connection. Not a defence against a hostile peer —
    // the socket is `0600`, so reaching it means being this account — but
    // against a runaway: a shell loop spawning `codeconnect ls` used
    // to spawn a task and hold a descriptor per attempt with no ceiling at all,
    // and exhausting the descriptor budget here takes the *tailnet* listener
    // down with it.
    let limit = Arc::new(tokio::sync::Semaphore::new(
        daemon.config.ipc_max_connections,
    ));

    loop {
        match listener.accept().await {
            Ok((stream, _addr)) => {
                // Admitted before the spawn: a task that spawns and then waits
                // has already cost the descriptor and the task.
                let Ok(permit) = Arc::clone(&limit).try_acquire_owned() else {
                    crate::log_warn!(
                        "ipc: refusing a connection; at the limit of {}",
                        daemon.config.ipc_max_connections
                    );
                    drop(stream);
                    continue;
                };
                let daemon = Arc::clone(&daemon);
                tokio::spawn(async move {
                    // Released on every exit path, including a panic.
                    let _permit = permit;
                    if let Err(err) = handle_connection(daemon, stream).await {
                        crate::log_debug!("ipc connection ended: {err:#}");
                    }
                });
            }
            Err(err) => {
                crate::log_error!("ipc accept failed: {err}");
                // Back off rather than spin on a persistent error (EMFILE).
                tokio::time::sleep(std::time::Duration::from_millis(200)).await;
            }
        }
    }
}

/// The guarded folders, read by this daemon only when it is CodeConnect's own
/// job: macOS keeps an answer for whatever started the reader, so a ccd started
/// from a terminal would have the terminal asked, and the answer kept for it.
async fn ask_folder_access() -> DaemonFrame {
    if let Some(refusal) = not_the_job() {
        return refusal;
    }
    let (home, root) = (protocol::home_dir(), protocol::root_dir());
    match tokio::task::spawn_blocking(move || crate::folder_access::ask_and_note(&home, &root))
        .await
    {
        Ok(folders) => DaemonFrame::Folders { folders },
        Err(err) => DaemonFrame::Error {
            message: format!("the folders could not be read: {err}"),
        },
    }
}

/// The refusal for a ccd that is not CodeConnect's own job, which has no
/// folder answers to ask for or keep.
fn not_the_job() -> Option<DaemonFrame> {
    (crate::state::launchd_label().as_deref() != Some(protocol::launchd_label())).then(|| {
        DaemonFrame::Error {
            message: format!(
                "this ccd was not started as {}, so macOS would keep the answers for \
                 whatever started it; start it with `codeconnect daemon install` and ask again",
                protocol::launchd_label()
            ),
        }
    })
}

/// Remove a socket left behind by a `kill -9`, but never one a live daemon owns.
async fn reclaim_socket(path: &Path) -> Result<()> {
    if !path.exists() {
        return Ok(());
    }
    match UnixStream::connect(path).await {
        Ok(_) => bail!(
            "another ccd is already listening on {}; refusing to steal it",
            path.display()
        ),
        Err(_) => {
            // Not a warning. Reaching here means the connect *failed*, which is
            // to say nothing is listening — so the file is a leftover and
            // removing it is the only correct action, never a fault. It is the
            // ordinary state after a `kill -9`, and this product's central
            // claim is that a `kill -9` costs nothing but a reconnect: a daemon
            // that warns every time it makes good on that promise is teaching
            // its operator to skim past warnings. Measured on the owner's
            // machine: 90 of these in one error log, one per restart, against
            // 105 starts.
            crate::log_info!("removing stale socket {}", path.display());
            std::fs::remove_file(path)
                .with_context(|| format!("removing stale socket {}", path.display()))?;
            Ok(())
        }
    }
}

fn set_owner_only(path: &Path) -> Result<()> {
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))
        .with_context(|| format!("chmod 600 {}", path.display()))
}

async fn handle_connection(daemon: Arc<Daemon>, stream: UnixStream) -> Result<()> {
    let (read_half, mut write_half) = stream.into_split();
    // Bounded, and the bound is the point. This used to be an unbounded
    // channel, so a client that stopped reading — a `codeconnect ls` suspended with
    // ctrl-Z — let the daemon buffer
    // frames on its behalf until memory ran out, with nothing anywhere saying
    // so. Bounded turns that into backpressure the *reader* feels: the read
    // loop awaits on a full queue and stops taking new work from a peer that
    // is not consuming its replies, which is the honest shape of the problem.
    let (tx, mut rx) = mpsc::channel::<DaemonFrame>(daemon.config.ipc_write_queue);

    let writer = tokio::spawn(async move {
        while let Some(frame) = rx.recv().await {
            let Ok(mut line) = serde_json::to_vec(&frame) else {
                continue;
            };
            line.push(b'\n');
            if write_half.write_all(&line).await.is_err() {
                break;
            }
            let _ = write_half.flush().await;
        }
    });

    let mut reader = BufReader::new(read_half);

    let result = read_loop(&daemon, &mut reader, &tx).await;

    drop(tx);
    let _ = writer.await;
    result
}

async fn read_loop(
    daemon: &Arc<Daemon>,
    reader: &mut BufReader<tokio::net::unix::OwnedReadHalf>,
    tx: &mpsc::Sender<DaemonFrame>,
) -> Result<()> {
    loop {
        let Some(line) = read_line_limited(reader, MAX_FRAME_BYTES).await? else {
            return Ok(());
        };
        if line.is_empty() {
            continue;
        }
        let frame: ClientFrame = match serde_json::from_slice(&line) {
            Ok(frame) => frame,
            Err(err) => {
                crate::log_warn!("ipc: undecodable frame ({err})");
                let _ = tx
                    .send(DaemonFrame::Error {
                        message: format!("undecodable frame: {err}"),
                    })
                    .await;
                continue;
            }
        };

        // Before the dispatch below, so a request that asks this daemon to
        // manage an SSH key is answered without any part of it being carried
        // out — a device must not end up revoked, or a code minted, on the
        // strength of a flag the daemon then declines to honour.
        if let Some(refusal) = frame.ssh_refusal() {
            crate::log_warn!("ipc: refused an SSH request from an older shim ({refusal})");
            let _ = tx
                .send(DaemonFrame::Error {
                    message: refusal.to_string(),
                })
                .await;
            continue;
        }

        match frame {
            ClientFrame::ListSessions => {
                // An unreadable database is reported, not rendered as an empty
                // fleet. `codeconnect ls` printing nothing is the operator's evidence
                // that no sessions exist, and it must not also be what a failed
                // query looks like.
                let frame = match daemon.sessions().await {
                    Ok(sessions) => DaemonFrame::Sessions { sessions },
                    Err(err) => {
                        crate::log_error!("could not list sessions: {err:#}");
                        DaemonFrame::Error {
                            message: format!("could not read the session list: {err:#}"),
                        }
                    }
                };
                let _ = tx.send(frame).await;
            }
            ClientFrame::PruneSessions { dry_run, all } => {
                // Counted before the prune, so the two halves of the report
                // describe the same moment: what went, and what was left behind
                // and why.
                let (kept_live, kept_unknown) = match daemon.sessions().await {
                    Ok(sessions) => (
                        sessions
                            .iter()
                            .filter(|s| {
                                matches!(
                                    s.lifecycle,
                                    protocol::event::Lifecycle::Live
                                        | protocol::event::Lifecycle::Starting
                                        | protocol::event::Lifecycle::Stopping
                                )
                            })
                            .count(),
                        sessions
                            .iter()
                            .filter(|s| s.lifecycle == protocol::event::Lifecycle::Unknown)
                            .count(),
                    ),
                    Err(err) => {
                        crate::log_error!("prune: could not read the session list: {err:#}");
                        (0, 0)
                    }
                };
                // Counted after the prune, so it describes what is left rather
                // than what was there — and reported however the prune went,
                // because an orphan is invisible everywhere else.
                let frame = match daemon.prune_ended_sessions(dry_run, all).await {
                    Ok(removed) => {
                        // Counted *after*, unlike the two above, and that is the
                        // point: an ended run still present once the prune has
                        // run is one the prune deliberately held back. On a dry
                        // run everything is still there, so leave out what would
                        // have gone rather than reporting the whole set as held.
                        let kept: Vec<_> = daemon
                            .sessions()
                            .await
                            .unwrap_or_default()
                            .into_iter()
                            .filter(|s| {
                                matches!(
                                    s.lifecycle,
                                    protocol::event::Lifecycle::Exited
                                        | protocol::event::Lifecycle::Failed
                                ) && !removed.iter().any(|row| row.session_uid == s.session_uid)
                            })
                            .collect();
                        let kept_resumable = kept.iter().filter(|s| !all && s.relaunchable).count();
                        DaemonFrame::Pruned {
                            kept_held: kept.len() - kept_resumable,
                            kept_resumable,
                            orphan_events: daemon.db.orphan_event_count().await.unwrap_or_default(),
                            removed: removed
                                .into_iter()
                                .map(|row| protocol::ipc::PrunedSummary {
                                    session_uid: row.session_uid,
                                    session_id: row.session_id,
                                    cwd: row.cwd,
                                    created_at: row.created_at,
                                    updated_at: row.updated_at,
                                    events: row.events,
                                })
                                .collect(),
                            kept_live,
                            kept_unknown,
                            dry_run,
                        }
                    }
                    // A failed prune is an error, never an empty removal list:
                    // "nothing needed removing" and "the delete failed" must
                    // not print the same way.
                    Err(err) => DaemonFrame::Error {
                        message: format!("could not remove stopped sessions: {err:#}"),
                    },
                };
                let _ = tx.send(frame).await;
            }
            ClientFrame::CreatePairing { ttl_secs, .. } => {
                let ttl = if ttl_secs == 0 {
                    daemon.config.pairing_ttl_secs
                } else {
                    ttl_secs
                };
                // Before anything is minted: a code for a listener that refuses
                // every phone is a code that can never work.
                if let Some(refusal) = daemon.listener_refusal.get() {
                    let _ = tx
                        .send(DaemonFrame::Error {
                            message: format!("no phone can pair with this daemon. {refusal}"),
                        })
                        .await;
                    continue;
                }
                let frame = match daemon.create_pairing(ttl).await {
                    Ok((code, expires_at)) => DaemonFrame::Pairing {
                        code,
                        expires_at,
                        host: daemon.endpoint.host.clone(),
                        port: daemon.endpoint.port,
                        tls: daemon.serves_tls(),
                        allow_ssh: protocol::ipc::AlwaysFalse,
                    },
                    Err(err) => DaemonFrame::Error {
                        message: format!("{err:#}"),
                    },
                };
                let _ = tx.send(frame).await;
            }
            ClientFrame::ListDevices => {
                let frame = match daemon.list_devices().await {
                    Ok(devices) => DaemonFrame::Devices { devices },
                    Err(err) => DaemonFrame::Error {
                        message: format!("{err:#}"),
                    },
                };
                let _ = tx.send(frame).await;
            }
            ClientFrame::RevokeDevice { device, .. } => {
                let frame = match daemon.revoke(&device).await {
                    // `AlwaysFalse` is not "no sweep was attempted": `revoke`
                    // does sweep `~/.ssh/authorized_keys`. It is that this
                    // reply carries no count, because five of the sweep's
                    // outcomes remove nothing — no absolute `$HOME`, a file it
                    // cannot read, one it cannot rewrite, one that changed
                    // underneath it, and tagged lines that are not the
                    // marker-and-key pair — and a `0` on the wire
                    // would read as "the file is clean now" for all of them.
                    // The sweep says which it was in the daemon's log.
                    Ok(outcome) => DaemonFrame::Revoked {
                        device: outcome.device,
                        token_revoked: outcome.token_revoked,
                        ssh_key_removed: protocol::ipc::AlwaysFalse,
                    },
                    Err(err) => DaemonFrame::Error {
                        message: format!("{err:#}"),
                    },
                };
                let _ = tx.send(frame).await;
            }
            ClientFrame::UnblockDevice { device } => {
                let frame = match daemon.unblock(&device).await {
                    Ok(device) => DaemonFrame::Unblocked { device },
                    Err(err) => DaemonFrame::Error {
                        message: format!("{err:#}"),
                    },
                };
                let _ = tx.send(frame).await;
            }
            ClientFrame::DaemonInfo => {
                let _ = tx.send(DaemonFrame::Daemon(daemon.info().await)).await;
            }
            ClientFrame::StopHostedRuns => {
                let (stopped, left) = daemon
                    .stop_hosted_runs(std::time::Duration::from_secs(20))
                    .await;
                let _ = tx
                    .send(DaemonFrame::HostedRunsStopped { stopped, left })
                    .await;
            }
            ClientFrame::AskFolderAccess => {
                let _ = tx.send(ask_folder_access().await).await;
            }
            ClientFrame::FolderAccessAsked => {
                let frame = not_the_job().unwrap_or_else(|| DaemonFrame::FolderAccessAsked {
                    asked: crate::folder_access::asked(&protocol::root_dir()),
                });
                let _ = tx.send(frame).await;
            }
            ClientFrame::SendAgentMessage {
                from_uid,
                to,
                text,
                reply_to,
            } => {
                let status = daemon
                    .send_agent_message(&from_uid, &to, &text, reply_to.as_deref())
                    .await;
                let _ = tx.send(DaemonFrame::AgentMessageResult { status }).await;
            }
            ClientFrame::ReadAgentMessages { from_uid } => {
                let (offer, batch) = match daemon.offer_agent_messages(&from_uid).await {
                    Ok(offered) => offered,
                    Err(message) => {
                        let _ = tx.send(DaemonFrame::Error { message }).await;
                        continue;
                    }
                };
                // A message from the session that started this one asks for an answer in its report.
                let answers_its_starter = batch
                    .messages
                    .iter()
                    .any(|message| message.answer_to.is_some());
                let facts = batch.facts.clone();
                let _ = tx
                    .send(DaemonFrame::AgentMessages {
                        offer: offer.clone(),
                        messages: batch.messages,
                        updates: batch.updates,
                        more_pending: batch.more_pending,
                    })
                    .await;
                // The next frame says whether the answer reached the agent; anything
                // else, the connection closing included, leaves the batch unread.
                let confirmed = matches!(
                    read_line_limited(reader, MAX_FRAME_BYTES).await,
                    Ok(Some(line)) if matches!(
                        serde_json::from_slice::<ClientFrame>(&line),
                        Ok(ClientFrame::MailRead { offer: named }) if named == offer
                    )
                );
                if confirmed {
                    daemon.read_offered_mail(&offer).await;
                    daemon.note_mail_received(&from_uid, &facts).await;
                    if answers_its_starter {
                        crate::starts::owe_report(daemon, &from_uid).await;
                    }
                    let _ = tx.send(DaemonFrame::Ack).await;
                } else {
                    daemon.release_offered_mail(&offer).await;
                }
                return Ok(());
            }
            ClientFrame::StartSessions { from_uid, sessions } => {
                // The ask lasts while this connection does: the call's end closes it.
                let closed = async {
                    let _ = read_line_limited(reader, MAX_FRAME_BYTES).await;
                };
                let (text, refused) =
                    crate::starts::start_sessions(daemon, &from_uid, sessions, closed).await;
                let _ = tx
                    .send(DaemonFrame::SessionsStarted { text, refused })
                    .await;
                return Ok(());
            }
            ClientFrame::MailRead { .. } => {
                let _ = tx
                    .send(DaemonFrame::Error {
                        message: "no messages were offered on this connection".into(),
                    })
                    .await;
            }
            ClientFrame::ListAgents { from_uid } => {
                let frame = match daemon.list_agents(&from_uid).await {
                    Ok((you, agents, unreachable)) => DaemonFrame::Agents {
                        you,
                        agents,
                        unreachable,
                    },
                    Err(message) => DaemonFrame::Error { message },
                };
                let _ = tx.send(frame).await;
            }
        }
    }
}

/// Read one newline-terminated frame with a hard ceiling.
///
/// `read_until` would happily grow its buffer to whatever the peer sends;
/// scanning `fill_buf` chunks bounds the allocation at the cap instead. Returns
/// `None` at clean EOF.
async fn read_line_limited(
    reader: &mut BufReader<tokio::net::unix::OwnedReadHalf>,
    max: usize,
) -> Result<Option<Vec<u8>>> {
    let mut out: Vec<u8> = Vec::new();
    loop {
        let (eof, found, used) = {
            let available = reader.fill_buf().await?;
            if available.is_empty() {
                (true, false, 0)
            } else {
                match available.iter().position(|&byte| byte == b'\n') {
                    Some(pos) => {
                        out.extend_from_slice(&available[..pos]);
                        (false, true, pos + 1)
                    }
                    None => {
                        let len = available.len();
                        out.extend_from_slice(available);
                        (false, false, len)
                    }
                }
            }
        };
        reader.consume(used);
        if eof {
            return Ok(if out.is_empty() { None } else { Some(out) });
        }
        if found {
            return Ok(Some(out));
        }
        if out.len() > max {
            bail!("frame exceeds {max} bytes");
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use protocol::pairing::DeviceSummary;
    use tokio::io::AsyncBufReadExt;

    /// A daemon on its own database, served over a socket in a temp directory.
    ///
    /// The whole point of these tests is what the *socket* does with a frame, so
    /// they go through `serve` rather than calling the handler: the refusal has
    /// to sit ahead of the dispatch, and only a real round trip can show that.
    async fn served_daemon() -> (Arc<Daemon>, PathBuf) {
        static COUNTER: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
        let n = COUNTER.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let stamp = format!(
            "{}-{}-{}",
            std::process::id(),
            n,
            protocol::time::now_unix_ms()
        );

        let store = Arc::new(crate::store::Store::open_temp("ccd-ipc"));
        let daemon = Daemon::new(
            protocol::config::Config::default(),
            store,
            Arc::new(crate::apns::LoggingPushSender::new()),
            crate::state::Endpoint {
                host: "test.ts.net".into(),
                port: 8787,
                tls: false,
            },
        );

        let socket = std::env::temp_dir().join(format!("ccd-ipc-{stamp}.sock"));
        tokio::spawn(serve(Arc::clone(&daemon), socket.clone()));
        // The listener binds inside the task, so the first connect may arrive
        // before the path exists.
        for _ in 0..200 {
            if UnixStream::connect(&socket).await.is_ok() {
                return (daemon, socket);
            }
            tokio::time::sleep(std::time::Duration::from_millis(5)).await;
        }
        panic!("the ipc server never came up on {}", socket.display());
    }

    /// Send one frame, read one reply.
    async fn exchange(socket: &Path, line: &str) -> DaemonFrame {
        let stream = UnixStream::connect(socket).await.unwrap();
        let (read_half, mut write_half) = stream.into_split();
        write_half.write_all(line.as_bytes()).await.unwrap();
        write_half.write_all(b"\n").await.unwrap();
        write_half.flush().await.unwrap();

        let mut reply = String::new();
        BufReader::new(read_half)
            .read_line(&mut reply)
            .await
            .unwrap();
        serde_json::from_str(&reply)
            .unwrap_or_else(|err| panic!("undecodable reply {reply:?}: {err}"))
    }

    #[tokio::test]
    async fn prune_accounts_for_every_lifecycle() {
        use protocol::event::Lifecycle::*;

        let (daemon, socket) = served_daemon().await;
        for lifecycle in [Starting, Live, Stopping, Exited, Failed, Unknown] {
            let uid = format!("{lifecycle:?}");
            let row = crate::store::SessionRow {
                session_uid: uid.clone(),
                session_id: uid.clone(),
                cwd: "/tmp".into(),
                claude_session_id: None,
                transcript_path: None,
                lifecycle,
                created_at: "2026-01-01T00:00:00Z".into(),
                updated_at: "2026-01-01T00:00:00Z".into(),
                agent: protocol::agent::AgentKind::Claude,
                codex_thread_id: None,
            };
            daemon.store.begin_run(&row, &uid, None, None).unwrap();
        }
        let reply = exchange(&socket, r#"{"type":"prune_sessions","dry_run":true}"#).await;
        let DaemonFrame::Pruned {
            removed,
            kept_live,
            kept_unknown,
            kept_held,
            ..
        } = reply
        else {
            panic!("expected a prune report, got {reply:?}");
        };
        assert_eq!(
            removed
                .iter()
                .map(|row| row.session_uid.as_str())
                .collect::<Vec<_>>(),
            ["Exited", "Failed"]
        );
        assert_eq!((kept_live, kept_unknown, kept_held), (3, 1, 0));
    }

    /// **An ended run the person's next message carries on is kept, and counted, unless `all` is asked**, and a dry run
    /// says what the prune then does.
    #[tokio::test]
    async fn prune_keeps_the_runs_a_message_resumes_unless_all_is_asked() {
        use protocol::event::{EventKind, Lifecycle, PendingEvent, SessionKey, Source};

        let (daemon, socket) = served_daemon().await;
        for (uid, claude) in [("Ended", None), ("Resumable", Some("sess-1"))] {
            let row = crate::store::SessionRow {
                session_uid: uid.into(),
                session_id: uid.into(),
                cwd: "/tmp".into(),
                claude_session_id: claude.map(str::to_string),
                transcript_path: None,
                lifecycle: Lifecycle::Exited,
                created_at: "2026-01-01T00:00:00Z".into(),
                updated_at: "2026-01-01T00:00:00Z".into(),
                agent: protocol::agent::AgentKind::Claude,
                codex_thread_id: None,
            };
            daemon.store.begin_run(&row, uid, Some("{}"), None).unwrap();
            daemon
                .ingest(PendingEvent::new(
                    &SessionKey::new(uid, uid),
                    EventKind::SessionEnd,
                    serde_json::json!({"reason": crate::claude_host::PROCESS_ENDED}),
                    Source::Daemon,
                ))
                .await
                .unwrap();
        }
        for (frame, gone, resumable) in [
            (
                r#"{"type":"prune_sessions","dry_run":true}"#,
                vec!["Ended"],
                1,
            ),
            (
                r#"{"type":"prune_sessions","dry_run":true,"all":true}"#,
                vec!["Ended", "Resumable"],
                0,
            ),
            (r#"{"type":"prune_sessions"}"#, vec!["Ended"], 1),
            (
                r#"{"type":"prune_sessions","all":true}"#,
                vec!["Resumable"],
                0,
            ),
        ] {
            let reply = exchange(&socket, frame).await;
            let DaemonFrame::Pruned {
                removed,
                kept_held,
                kept_resumable,
                ..
            } = reply
            else {
                panic!("expected a prune report, got {reply:?}");
            };
            let removed: Vec<_> = removed.iter().map(|row| row.session_uid.as_str()).collect();
            assert_eq!(
                (removed, kept_resumable, kept_held),
                (gone, resumable, 0),
                "{frame}"
            );
        }
        assert!(daemon.store.get_session("Resumable").unwrap().is_none());
    }

    fn error_message(frame: DaemonFrame) -> String {
        match frame {
            DaemonFrame::Error { message } => message,
            other => panic!("expected a refusal, got {other:?}"),
        }
    }

    /// Only CodeConnect's own job reads the guarded folders; any other ccd says
    /// why instead. (The job's own read is the owner's live check: here it
    /// would read this machine's real Desktop.)
    #[tokio::test]
    async fn a_ccd_that_is_not_the_job_reads_no_folder() {
        let env = crate::LaunchdLabelEnv::take();
        let (_daemon, socket) = served_daemon().await;
        for label in [None, Some("0"), Some("com.example.other")] {
            env.set(label);
            for frame in [
                r#"{"type":"ask_folder_access"}"#,
                r#"{"type":"folder_access_asked"}"#,
            ] {
                let message = error_message(exchange(&socket, frame).await);
                assert!(
                    message.contains("was not started as com.codeconnect.ccd")
                        && message.contains("codeconnect daemon install"),
                    "{label:?} {frame}: {message}"
                );
            }
        }
    }

    async fn paired_device(daemon: &Arc<Daemon>) -> DeviceSummary {
        let (code, _) = daemon.create_pairing(300).await.unwrap();
        daemon
            .authenticate(
                "static-token-for-tests",
                None,
                Some(&code),
                Some("iPhone"),
                Err(protocol::tailnet::Refusal::Unknown),
            )
            .await;
        let devices = daemon.list_devices().await.unwrap();
        assert_eq!(devices.len(), 1, "the pairing code must buy one device");
        devices.into_iter().next().unwrap()
    }

    /// **Messages are read only once their answer reached the agent**, which the
    /// tool says on the connection that carried them: a connection that closes
    /// first leaves them unread for the next call, and a confirmed one leaves none.
    #[tokio::test]
    async fn mail_is_read_only_once_its_connection_confirms_it() {
        let (daemon, socket) = served_daemon().await;
        let uid = protocol::uid::new().unwrap();
        let now = protocol::time::now_rfc3339();
        let run = crate::store::SessionRow {
            session_uid: uid.clone(),
            session_id: "cc-1".into(),
            cwd: "/tmp".into(),
            claude_session_id: None,
            transcript_path: None,
            lifecycle: protocol::event::Lifecycle::Live,
            created_at: now.clone(),
            updated_at: now,
            agent: protocol::agent::AgentKind::Codex,
            codex_thread_id: None,
        };
        assert_eq!(
            daemon.store.begin_run(&run, &uid, None, None).unwrap(),
            None
        );
        daemon.mail_run_live(&uid).await;
        daemon
            .store
            .take_mail(
                &crate::store::MailIntake {
                    message_id: "m1".into(),
                    context_id: "c1".into(),
                    in_reply_to: None,
                    session_uid: uid.clone(),
                    sender_computer: String::new(),
                    sender_uid: "sender".into(),
                    sender: "sender@studio".into(),
                    sender_label: "cc-2@studio".into(),
                    sender_agent: "Codex".into(),
                    sender_project: "api".into(),
                    text: "hi".into(),
                },
                protocol::time::now_unix_ms(),
                crate::mail::LIMITS,
            )
            .unwrap();
        let read = serde_json::to_string(&ClientFrame::ReadAgentMessages {
            from_uid: uid.clone(),
        })
        .unwrap();
        let offered = |frame: DaemonFrame| match frame {
            DaemonFrame::AgentMessages {
                offer, messages, ..
            } => (offer, messages.len()),
            other => panic!("expected messages, got {other:?}"),
        };

        // Read, and the connection closes with no confirmation.
        assert_eq!(offered(exchange(&socket, &read).await).1, 1);
        let mut unread = 0;
        for _ in 0..200 {
            unread = offered(exchange(&socket, &read).await).1;
            if unread == 1 {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(5)).await;
        }
        assert_eq!(unread, 1, "an unconfirmed read leaves the message unread");

        // Released by the last exchange closing; read, then confirm.
        let mut answer = None;
        for _ in 0..200 {
            let stream = UnixStream::connect(&socket).await.unwrap();
            let (read_half, mut write_half) = stream.into_split();
            let mut reader = BufReader::new(read_half);
            write_half
                .write_all(format!("{read}\n").as_bytes())
                .await
                .unwrap();
            let mut line = String::new();
            reader.read_line(&mut line).await.unwrap();
            let (offer, count) = offered(serde_json::from_str(&line).unwrap());
            if count == 0 {
                tokio::time::sleep(std::time::Duration::from_millis(5)).await;
                continue;
            }
            let confirm = serde_json::to_string(&ClientFrame::MailRead { offer }).unwrap();
            write_half
                .write_all(format!("{confirm}\n").as_bytes())
                .await
                .unwrap();
            line.clear();
            reader.read_line(&mut line).await.unwrap();
            answer = Some(serde_json::from_str::<DaemonFrame>(&line).unwrap());
            break;
        }
        assert!(matches!(answer, Some(DaemonFrame::Ack)), "{answer:?}");
        assert_eq!(
            offered(exchange(&socket, &read).await).1,
            0,
            "a confirmed read leaves nothing unread"
        );
        // Its session's log says what it read, once, when the read reached it.
        let received: Vec<_> = daemon
            .store
            .events_after(&uid, 0, 1000)
            .unwrap()
            .into_iter()
            .filter(|event| {
                event.payload["notification_type"] == protocol::event::notice::MAIL_RECEIVED
            })
            .map(|event| event.payload)
            .collect();
        assert_eq!(received.len(), 1, "{received:?}");
        assert_eq!(
            (
                &received[0]["message_id"],
                &received[0]["from_uid"],
                &received[0]["from_computer"],
                &received[0]["from_project"],
                &received[0]["text"]
            ),
            (
                &serde_json::json!("m1"),
                &serde_json::json!("sender"),
                &serde_json::json!("studio"),
                &serde_json::json!("api"),
                &serde_json::json!("hi")
            )
        );
    }

    /// A daemon whose listener refuses every connection makes no pairing code:
    /// the operator is told why, at the one moment they are asking for
    /// something to hand to a phone, rather than given a code no phone can use.
    #[tokio::test]
    async fn a_daemon_no_phone_can_reach_makes_no_pairing_code() {
        let (daemon, socket) = served_daemon().await;
        assert!(
            matches!(
                exchange(&socket, r#"{"type":"create_pairing","ttl_secs":300}"#).await,
                DaemonFrame::Pairing { .. }
            ),
            "a reachable daemon makes a code"
        );
        daemon
            .listener_refusal
            .set("ws 192.168.1.20:8787 will REFUSE EVERY CONNECTION: the reason".into())
            .unwrap();
        let message =
            error_message(exchange(&socket, r#"{"type":"create_pairing","ttl_secs":300}"#).await);
        assert!(
            message.contains("REFUSE EVERY CONNECTION: the reason"),
            "{message}"
        );
    }

    #[tokio::test]
    async fn a_shim_asking_to_install_an_ssh_key_is_refused_instead_of_paired() {
        let (_daemon, socket) = served_daemon().await;
        let message = error_message(
            exchange(
                &socket,
                r#"{"type":"create_pairing","ttl_secs":300,"allow_ssh":true}"#,
            )
            .await,
        );
        assert!(message.contains("does not manage SSH keys"), "{message}");
        assert!(message.contains("--ssh"), "{message}");
    }

    #[tokio::test]
    async fn an_ssh_only_revoke_leaves_the_device_exactly_as_it_was() {
        let (daemon, socket) = served_daemon().await;
        let before = paired_device(&daemon).await;
        assert!(before.is_active(), "the device starts paired");

        let message = error_message(
            exchange(
                &socket,
                &format!(
                    r#"{{"type":"revoke_device","device":"{}","ssh_only":true}}"#,
                    before.device_id
                ),
            )
            .await,
        );
        assert!(message.contains("does not manage SSH keys"), "{message}");

        // The refusal is worth nothing if the device was revoked on the way to
        // it: a shim asking for half an operation must get none of it.
        let after = daemon.list_devices().await.unwrap();
        assert_eq!(after.len(), 1);
        assert!(after[0].is_active(), "the device must still be paired");
        assert_eq!(after[0].revoked_at, None);
    }

    #[tokio::test]
    async fn a_revoke_without_the_flag_still_revokes() {
        // This drives a real revocation, and a revocation sweeps
        // `$HOME/.ssh/authorized_keys`. Without a redirect it sweeps the
        // developer's own file — and, running beside the sweep's own tests,
        // it sweeps *theirs*: `$HOME` is process-global, so a sweep taken
        // without this lock reads whichever fake home another test currently
        // has installed and rewrites that test's fixture underneath it.
        let _home = crate::legacy_credentials::test_support::FakeHome::new("ipc-revoke");
        let (daemon, socket) = served_daemon().await;
        let device = paired_device(&daemon).await;

        let reply = exchange(
            &socket,
            &format!(
                r#"{{"type":"revoke_device","device":"{}"}}"#,
                device.device_id
            ),
        )
        .await;
        match reply {
            DaemonFrame::Revoked { token_revoked, .. } => assert!(token_revoked),
            other => panic!("expected a revocation, got {other:?}"),
        }
        assert!(!daemon.list_devices().await.unwrap()[0].is_active());
    }
}
