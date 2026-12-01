//! Host-side link to `ccd` (`mac/protocol/src/host.rs`): monotonic sequence numbers,
//! unacknowledged replay buffer, state superseding, single active attacher replacement,
//! and backpressured Unix-socket delivery.
//!
//! Runs strictly on a single-threaded Tokio `LocalSet`, preserving exact synchronous
//! line-in-chunk ordering with zero mutexes.

use std::cell::{Cell, RefCell};
use std::collections::VecDeque;
use std::rc::Rc;

use protocol::host::{FromHost, InitializeAnswer, OutcomeStatus, PermissionRequest};
use serde::Serialize;
use serde_json::value::RawValue;
use serde_json::Value;
use tokio::sync::{oneshot, Notify};

const REPLAY_CHUNK_BYTES: usize = 65_536;

/// What `FromHost::State` reports of the run, besides open permission requests.
#[derive(Debug, Clone, Default)]
pub struct Facts {
    pub session_id: Option<String>,
    pub model: Option<String>,
    pub effort: Option<String>,
    pub permission_mode: Option<String>,
}

/// Unsequenced payload turned into a sequenced [`FromHost`] wire frame by [`Link::send`].
pub enum Outgoing {
    Sdk {
        message: Value,
    },
    Acp {
        turn: Option<String>,
        message: Value,
    },
    /// Zero-AST streaming ACP pass-through: `message` is already-validated JSON object text
    /// serialized directly into the `FromHost::Acp` wire envelope without building a `Value` tree.
    AcpRaw {
        turn: Option<String>,
        message: Box<RawValue>,
    },
    Permission {
        request: PermissionRequest,
    },
    Withdrawn {
        tool_use_id: String,
    },
    Outcome {
        uuid: String,
        status: OutcomeStatus,
        detail: Option<String>,
        initialize: Option<InitializeAnswer>,
        cancelled: Option<Vec<String>>,
        terminal_reason: Option<String>,
    },
    Exited {
        code: Option<i32>,
        signal: Option<String>,
    },
}

#[derive(Serialize)]
struct AcpRawFrame<'a> {
    #[serde(rename = "type")]
    kind: &'static str,
    seq: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    turn: Option<&'a str>,
    message: &'a RawValue,
}

impl Outgoing {
    pub fn outcome_done(uuid: String) -> Self {
        Self::Outcome {
            uuid,
            status: OutcomeStatus::Done,
            detail: None,
            initialize: None,
            cancelled: None,
            terminal_reason: None,
        }
    }

    pub fn outcome_refused(uuid: String, detail: impl Into<String>) -> Self {
        Self::Outcome {
            uuid,
            status: OutcomeStatus::Refused,
            detail: Some(detail.into()),
            initialize: None,
            cancelled: None,
            terminal_reason: None,
        }
    }
}

struct KeptEntry {
    seq: u64,
    is_state: bool,
    wire: Rc<String>,
}

/// Per-connection control handle registered with [`Link`] when a connection attaches.
pub struct ConnHandle {
    pub id: u64,
    pub closed: Rc<Cell<bool>>,
    pub attach_gen: Rc<Cell<u64>>,
    pub written_seq: Rc<Cell<u64>>,
    pub notify: Rc<Notify>,
    pub close_tx_w: RefCell<Option<oneshot::Sender<()>>>,
    pub close_tx_r: RefCell<Option<oneshot::Sender<()>>>,
}

impl ConnHandle {
    pub fn new(id: u64) -> (Rc<Self>, oneshot::Receiver<()>, oneshot::Receiver<()>) {
        let (tx_w, rx_w) = oneshot::channel();
        let (tx_r, rx_r) = oneshot::channel();
        let handle = Rc::new(Self {
            id,
            closed: Rc::new(Cell::new(false)),
            attach_gen: Rc::new(Cell::new(0)),
            written_seq: Rc::new(Cell::new(0)),
            notify: Rc::new(Notify::new()),
            close_tx_w: RefCell::new(Some(tx_w)),
            close_tx_r: RefCell::new(Some(tx_r)),
        });
        (handle, rx_w, rx_r)
    }

    pub fn close(&self) {
        self.closed.set(true);
        if let Some(tx) = self.close_tx_w.borrow_mut().take() {
            let _ = tx.send(());
        }
        if let Some(tx) = self.close_tx_r.borrow_mut().take() {
            let _ = tx.send(());
        }
        self.notify.notify_waiters();
    }
}

pub struct Link {
    seq: u64,
    kept: VecDeque<KeptEntry>,
    has_state: bool,
    finished: bool,
    drained: bool,
    attacher: Option<Rc<ConnHandle>>,
}

impl Link {
    pub fn new() -> Self {
        Self {
            seq: 0,
            kept: VecDeque::new(),
            has_state: false,
            finished: false,
            drained: false,
            attacher: None,
        }
    }

    #[cfg(test)]
    pub fn is_drained(&self) -> bool {
        self.drained
    }

    #[cfg(test)]
    pub fn kept_frames(&self) -> Vec<FromHost> {
        self.kept
            .iter()
            .map(|e| serde_json::from_str::<FromHost>(&e.wire).expect("valid FromHost"))
            .collect()
    }

    fn push_wire(&mut self, seq: u64, mut wire: String, is_state: bool) {
        wire.push('\n');
        if is_state {
            self.has_state = true;
        }
        self.kept.push_back(KeptEntry {
            seq,
            is_state,
            wire: Rc::new(wire),
        });
        if let Some(conn) = &self.attacher {
            conn.notify.notify_one();
        }
    }

    fn push_frame(&mut self, frame: FromHost, is_state: bool) {
        let seq = match &frame {
            FromHost::Sdk { seq, .. }
            | FromHost::Acp { seq, .. }
            | FromHost::Permission { seq, .. }
            | FromHost::Withdrawn { seq, .. }
            | FromHost::Outcome { seq, .. }
            | FromHost::State { seq, .. }
            | FromHost::Exited { seq, .. } => *seq,
        };
        let wire = serde_json::to_string(&frame).expect("FromHost serialization is infallible");
        self.push_wire(seq, wire, is_state);
    }

    /// Zero-AST, zero-extra-allocation ACP streaming pass-through: writes a borrowed `&RawValue`
    /// straight into the sequenced `FromHost::Acp` wire string without boxing a `RawValue` first.
    pub fn send_acp_raw(&mut self, turn: Option<&str>, message: &RawValue) {
        self.seq += 1;
        let seq = self.seq;
        let raw_frame = AcpRawFrame {
            kind: "acp",
            seq,
            turn,
            message,
        };
        let wire =
            serde_json::to_string(&raw_frame).expect("AcpRawFrame serialization is infallible");
        self.push_wire(seq, wire, false);
    }

    pub fn send(&mut self, body: Outgoing) {
        if let Outgoing::AcpRaw { turn, message } = body {
            self.send_acp_raw(turn.as_deref(), &message);
            return;
        }
        self.seq += 1;
        let seq = self.seq;
        let frame = match body {
            Outgoing::Sdk { message } => FromHost::Sdk { seq, message },
            Outgoing::Acp { turn, message } => FromHost::Acp { seq, turn, message },
            Outgoing::AcpRaw { .. } => unreachable!(),
            Outgoing::Permission { request } => FromHost::Permission { seq, request },
            Outgoing::Withdrawn { tool_use_id } => FromHost::Withdrawn { seq, tool_use_id },
            Outgoing::Outcome {
                uuid,
                status,
                detail,
                initialize,
                cancelled,
                terminal_reason,
            } => FromHost::Outcome {
                seq,
                uuid,
                status,
                detail,
                initialize,
                cancelled,
                terminal_reason,
            },
            Outgoing::Exited { code, signal } => FromHost::Exited { seq, code, signal },
        };
        self.push_frame(frame, false);
    }

    /// Drop every kept message with `seq <= up_to`.
    fn drop_up_to(&mut self, up_to: u64) {
        while let Some(front) = self.kept.front() {
            if front.seq <= up_to {
                self.kept.pop_front();
            } else {
                break;
            }
        }
        if self.kept.is_empty() {
            self.has_state = false;
        }
    }

    fn check_drained(&mut self) {
        if self.finished && self.kept.is_empty() {
            self.drained = true;
        }
    }

    /// Acknowledge everything up to `seq`. Returns `true` if the host is now completely drained.
    pub fn ack(&mut self, seq: u64) -> bool {
        self.drop_up_to(seq);
        self.check_drained();
        self.drained
    }

    /// Mark the run as finished. Returns `true` if already drained.
    pub fn finish(&mut self) -> bool {
        self.finished = true;
        self.check_drained();
        self.drained
    }

    /// Attach `conn` starting after committed cursor `after`, replacing any older attacher,
    /// stripping superseded `state` frames, and appending a fresh `state` snapshot.
    /// Returns `true` if the run was already finished and `after` acknowledged the last message.
    pub fn attach(
        &mut self,
        conn: Rc<ConnHandle>,
        after: u64,
        facts: &Facts,
        pending: Vec<PermissionRequest>,
    ) -> bool {
        if let Some(prev) = &self.attacher {
            if prev.id != conn.id {
                prev.close();
            }
        }
        let next_gen = conn.attach_gen.get().wrapping_add(1);
        conn.attach_gen.set(next_gen);
        conn.written_seq.set(0);
        self.attacher = Some(Rc::clone(&conn));

        self.drop_up_to(after);
        if self.has_state && !self.kept.is_empty() {
            self.kept.retain(|entry| !entry.is_state);
            self.has_state = false;
        }

        // A run that is already over and committed up to `after`: this attach is the end's ack.
        if self.finished && self.kept.is_empty() {
            self.drained = true;
            return true;
        }

        self.seq += 1;
        let state_frame = FromHost::State {
            seq: self.seq,
            session_id: facts.session_id.clone(),
            model: facts.model.clone(),
            effort: facts.effort.clone(),
            permission_mode: facts.permission_mode.clone(),
            pending,
        };
        self.push_frame(state_frame, true);
        false
    }

    pub fn closed(&mut self, conn_id: u64) {
        if self.attacher.as_ref().is_some_and(|c| c.id == conn_id) {
            self.attacher = None;
        }
    }

    /// Collect the next chunk of unsent frames (`seq > written_seq`) up to ~64 KiB
    /// for `conn_id`. Returns `None` if `conn_id` is no longer active or caught up.
    pub fn next_chunk(&self, conn_id: u64, written_seq: u64) -> Option<(Vec<u8>, u64)> {
        if !self.attacher.as_ref().is_some_and(|c| c.id == conn_id) {
            return None;
        }
        let start_idx = self.kept.partition_point(|entry| entry.seq <= written_seq);
        if start_idx >= self.kept.len() {
            return None;
        }
        let mut buf = Vec::new();
        let mut end_seq = written_seq;
        for entry in self.kept.iter().skip(start_idx) {
            let bytes = entry.wire.as_bytes();
            if !buf.is_empty() && buf.len() + bytes.len() > REPLAY_CHUNK_BYTES {
                break;
            }
            buf.extend_from_slice(bytes);
            end_seq = entry.seq;
        }
        (!buf.is_empty()).then_some((buf, end_seq))
    }
}

/// Fast parser for canonical Rust `ToHost::Ack` lines (`{"type":"ack","seq":<uint>}`).
pub fn parse_canonical_ack(line: &str) -> Option<u64> {
    let rest = line.strip_prefix(r#"{"type":"ack","seq":"#)?;
    let num = rest.strip_suffix('}')?;
    if num.is_empty() || (num.len() > 1 && num.starts_with('0')) {
        return None;
    }
    if !num.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    num.parse::<u64>().ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn canonical_ack_parses_strict_json_only() {
        assert_eq!(parse_canonical_ack(r#"{"type":"ack","seq":0}"#), Some(0));
        assert_eq!(parse_canonical_ack(r#"{"type":"ack","seq":42}"#), Some(42));
        assert_eq!(parse_canonical_ack(r#"{"type":"ack","seq":01}"#), None);
        assert_eq!(parse_canonical_ack(r#"{"type":"ack","seq":-1}"#), None);
        assert_eq!(parse_canonical_ack(r#"{"type":"ack","seq": 42}"#), None);
        assert_eq!(parse_canonical_ack(r#"{"type":"say","uuid":"a"}"#), None);
    }

    #[test]
    fn link_replays_supersedes_state_and_drains_on_ack() {
        let mut link = Link::new();
        let (c1, _rx1_w, _rx1_r) = ConnHandle::new(1);
        let facts = Facts::default();

        assert!(!link.attach(Rc::clone(&c1), 0, &facts, vec![]));
        link.send(Outgoing::outcome_done("u1".into()));
        link.send(Outgoing::Exited {
            code: Some(0),
            signal: None,
        });
        assert!(!link.finish());

        // Re-attaching replaces c1, strips old state (seq 1), keeps u1 (seq 2) and exited (seq 3), appends fresh state (seq 4).
        let (c2, _rx2_w, _rx2_r) = ConnHandle::new(2);
        assert!(!link.attach(Rc::clone(&c2), 0, &facts, vec![]));
        assert!(c1.closed.get());
        let (chunk, end_seq) = link.next_chunk(2, 0).expect("chunk for c2");
        let lines: Vec<Value> = std::str::from_utf8(&chunk)
            .unwrap()
            .lines()
            .map(|l| serde_json::from_str(l).unwrap())
            .collect();
        let types: Vec<&str> = lines.iter().map(|v| v["type"].as_str().unwrap()).collect();
        assert_eq!(types, vec!["outcome", "exited", "state"]);
        assert_eq!(end_seq, 4);

        // Acking up to exited (3) leaves state (4) unacked; acking 4 drains.
        assert!(!link.ack(3));
        assert!(link.ack(4));
        assert!(link.is_drained());
    }

    fn seqs(chunk: &[u8]) -> Vec<u64> {
        std::str::from_utf8(chunk)
            .unwrap()
            .lines()
            .map(|l| {
                serde_json::from_str::<Value>(l).unwrap()["seq"]
                    .as_u64()
                    .unwrap()
            })
            .collect()
    }

    #[test]
    fn an_ack_drops_what_it_commits_and_keeps_the_tail_a_stale_one_drops_nothing() {
        let mut link = Link::new();
        let (c1, _w, _r) = ConnHandle::new(1);
        link.attach(Rc::clone(&c1), 0, &Facts::default(), vec![]);
        for n in 0..4 {
            link.send(Outgoing::outcome_done(format!("u{n}")));
        }
        assert!(!link.ack(3));
        assert_eq!(seqs(&link.next_chunk(1, 0).unwrap().0), vec![4, 5]);
        assert!(!link.ack(2));
        assert_eq!(seqs(&link.next_chunk(1, 0).unwrap().0), vec![4, 5]);
        assert!(!link.ack(99));
        assert!(link.next_chunk(1, 0).is_none());
        assert!(link.finish());
    }

    #[test]
    fn a_frame_over_the_chunk_size_goes_whole_and_alone_and_the_rest_follow_in_order() {
        let mut link = Link::new();
        let (c1, _w, _r) = ConnHandle::new(1);
        link.attach(Rc::clone(&c1), 0, &Facts::default(), vec![]);
        link.send(Outgoing::Sdk {
            message: json!({ "big": "x".repeat(REPLAY_CHUNK_BYTES * 2) }),
        });
        for n in 0..3 {
            link.send(Outgoing::outcome_done(format!("u{n}")));
        }
        let (first, end) = link.next_chunk(1, 0).unwrap();
        assert_eq!(seqs(&first)[0], 1);
        let (big, end) = link.next_chunk(1, end).unwrap();
        assert!(big.len() > REPLAY_CHUNK_BYTES);
        assert_eq!(seqs(&big), vec![2]);
        let (rest, end) = link.next_chunk(1, end).unwrap();
        assert_eq!(seqs(&rest), vec![3, 4, 5]);
        assert!(link.next_chunk(1, end).is_none());
    }

    #[test]
    fn a_message_sent_while_a_replay_is_part_written_follows_it_in_order() {
        let mut link = Link::new();
        for n in 0..3 {
            link.send(Outgoing::outcome_done(format!("u{n}")));
        }
        let (c1, _w, _r) = ConnHandle::new(1);
        link.attach(Rc::clone(&c1), 0, &Facts::default(), vec![]);
        assert_eq!(seqs(&link.next_chunk(1, 0).unwrap().0), vec![1, 2, 3, 4]);
        link.send(Outgoing::outcome_done("live".into()));
        // A writer that got only 1 and 2 out goes on with 3 and 4, then the live message.
        assert_eq!(seqs(&link.next_chunk(1, 2).unwrap().0), vec![3, 4, 5]);
    }

    #[test]
    fn attach_at_exited_seq_drains_immediately() {
        let mut link = Link::new();
        link.send(Outgoing::Exited {
            code: Some(0),
            signal: None,
        });
        assert!(!link.finish());
        let (c1, _rx1_w, _rx1_r) = ConnHandle::new(1);
        assert!(link.attach(c1, 1, &Facts::default(), vec![]));
        assert!(link.is_drained());
    }

    #[test]
    fn acp_raw_frame_matches_structured_from_host_acp() {
        let mut link = Link::new();
        let raw_json = r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hi\n\"quoted\""}}}}"#;
        let raw: Box<RawValue> = serde_json::from_str(raw_json).unwrap();
        link.send(Outgoing::AcpRaw {
            turn: Some("t-1".into()),
            message: raw,
        });
        let raw_no_turn: Box<RawValue> = serde_json::from_str(raw_json).unwrap();
        link.send(Outgoing::AcpRaw {
            turn: None,
            message: raw_no_turn,
        });
        let frames = link.kept_frames();
        assert_eq!(frames.len(), 2);
        let expected_msg: Value = serde_json::from_str(raw_json).unwrap();
        assert_eq!(
            frames[0],
            FromHost::Acp {
                seq: 1,
                turn: Some("t-1".into()),
                message: expected_msg.clone(),
            }
        );
        assert_eq!(
            frames[1],
            FromHost::Acp {
                seq: 2,
                turn: None,
                message: expected_msg,
            }
        );
    }
}
