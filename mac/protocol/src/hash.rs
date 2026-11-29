//! Payload hashing for the stale-approval race.
//!
//! `payload_hash` is a hash of the card text the phone checks before drawing
//! it. The daemon recomputes it from its own record and rejects a mismatch, so
//! an approval tapped against a stale card can never be applied to a different
//! command.

use sha2::{Digest, Sha256};

/// Raw digest, for callers that need the bytes rather than the hex text.
pub fn sha256_bytes(bytes: &[u8]) -> [u8; 32] {
    Sha256::digest(bytes).into()
}

pub fn sha256_hex(bytes: &[u8]) -> String {
    hex_of(sha256_bytes(bytes))
}

/// [`sha256_hex`] of a file's bytes, read through a small buffer rather than whole: an
/// executable is megabytes, and reading it whole only to hash it raised a process's peak memory
/// by its size.
pub fn sha256_file_hex(path: &std::path::Path) -> std::io::Result<String> {
    sha256_reader_hex(std::fs::File::open(path)?)
}

/// [`sha256_hex`] of an already-opened stream, read through a fixed 32 KiB stack buffer so
/// callers that pin a file descriptor early can hash it without re-opening by path or allocating.
pub fn sha256_reader_hex<R: std::io::Read>(mut reader: R) -> std::io::Result<String> {
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 32 * 1024];
    loop {
        match reader.read(&mut buf) {
            Ok(0) => break,
            Ok(read) => hasher.update(&buf[..read]),
            Err(err) if err.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(err) => return Err(err),
        }
    }
    Ok(hex_of(hasher.finalize().into()))
}

/// Shared lowercase ASCII hex alphabet reused by digest and UUID formatters.
pub(crate) const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";

/// The one hex encoder. Lowercase, fixed width, no separators — the single
/// spelling every digest in this codebase has, so two equal digests can never
/// compare unequal as text.
fn hex_of(digest: [u8; 32]) -> String {
    let mut out = [0u8; 64];
    for (i, byte) in digest.into_iter().enumerate() {
        out[i * 2] = HEX_LOWER[(byte >> 4) as usize];
        out[i * 2 + 1] = HEX_LOWER[(byte & 0x0f) as usize];
    }
    String::from_utf8(out.to_vec()).expect("hex digits are ASCII")
}

/// Fixed-size stack buffer feeding block-aligned chunks into `Sha256` without
/// intermediate heap allocations.
struct HashBuf {
    hasher: Sha256,
    buf: [u8; 1024],
    len: usize,
}

impl HashBuf {
    fn new() -> Self {
        Self {
            hasher: Sha256::new(),
            buf: [0u8; 1024],
            len: 0,
        }
    }

    #[inline]
    fn push_byte(&mut self, byte: u8) {
        if self.len == self.buf.len() {
            self.hasher.update(self.buf);
            self.len = 0;
        }
        self.buf[self.len] = byte;
        self.len += 1;
    }

    #[inline]
    fn push_bytes(&mut self, bytes: &[u8]) {
        let end = self.len + bytes.len();
        if end <= self.buf.len() {
            self.buf[self.len..end].copy_from_slice(bytes);
            self.len = end;
        } else {
            self.flush_and_push(bytes);
        }
    }

    #[cold]
    #[inline(never)]
    fn flush_and_push(&mut self, mut bytes: &[u8]) {
        if self.len > 0 {
            let take = self.buf.len() - self.len;
            self.buf[self.len..].copy_from_slice(&bytes[..take]);
            self.hasher.update(self.buf);
            self.len = 0;
            bytes = &bytes[take..];
        }
        if bytes.len() >= self.buf.len() {
            let aligned = bytes.len() & !63;
            self.hasher.update(&bytes[..aligned]);
            bytes = &bytes[aligned..];
        }
        self.buf[..bytes.len()].copy_from_slice(bytes);
        self.len = bytes.len();
    }

    fn push_usize_dec(&mut self, mut value: usize) {
        let mut digits = [0u8; 20];
        let mut pos = digits.len();
        loop {
            pos -= 1;
            digits[pos] = b'0' + (value % 10) as u8;
            value /= 10;
            if value == 0 {
                break;
            }
        }
        self.push_bytes(&digits[pos..]);
    }
    fn push_json_str(&mut self, s: &str) {
        self.push_byte(b'"');
        let bytes = s.as_bytes();
        let mut start = 0;
        for (i, &b) in bytes.iter().enumerate() {
            if b < 0x20 || b == b'"' || b == b'\\' {
                if start < i {
                    self.push_bytes(&bytes[start..i]);
                }
                match b {
                    b'"' => self.push_bytes(b"\\\""),
                    b'\\' => self.push_bytes(b"\\\\"),
                    0x08 => self.push_bytes(b"\\b"),
                    0x0c => self.push_bytes(b"\\f"),
                    b'\n' => self.push_bytes(b"\\n"),
                    b'\r' => self.push_bytes(b"\\r"),
                    b'\t' => self.push_bytes(b"\\t"),
                    _ => {
                        let esc = [
                            b'\\',
                            b'u',
                            b'0',
                            b'0',
                            HEX_LOWER[(b >> 4) as usize],
                            HEX_LOWER[(b & 0x0f) as usize],
                        ];
                        self.push_bytes(&esc);
                    }
                }
                start = i + 1;
            }
        }
        if start < bytes.len() {
            self.push_bytes(&bytes[start..]);
        }
        self.push_byte(b'"');
    }

    fn write_canonical_json(&mut self, value: &serde_json::Value) {
        match value {
            serde_json::Value::Null => self.push_bytes(b"null"),
            serde_json::Value::Bool(true) => self.push_bytes(b"true"),
            serde_json::Value::Bool(false) => self.push_bytes(b"false"),
            serde_json::Value::Number(n) => {
                use std::fmt::Write;
                let _ = write!(self, "{n}");
            }
            serde_json::Value::String(s) => self.push_json_str(s),
            serde_json::Value::Array(items) => {
                self.push_byte(b'[');
                for (i, item) in items.iter().enumerate() {
                    if i > 0 {
                        self.push_byte(b',');
                    }
                    self.write_canonical_json(item);
                }
                self.push_byte(b']');
            }
            serde_json::Value::Object(map) => {
                self.push_byte(b'{');
                for (i, (k, v)) in map.iter().enumerate() {
                    if i > 0 {
                        self.push_byte(b',');
                    }
                    self.push_json_str(k);
                    self.push_byte(b':');
                    self.write_canonical_json(v);
                }
                self.push_byte(b'}');
            }
        }
    }

    fn push_length_prefixed(&mut self, field: &[u8]) {
        self.push_byte(b'\n');
        self.push_usize_dec(field.len());
        self.push_byte(b':');
        self.push_bytes(field);
    }

    fn finish_hex(mut self) -> String {
        if self.len > 0 {
            self.hasher.update(&self.buf[..self.len]);
        }
        hex_of(self.hasher.finalize().into())
    }
}

impl std::fmt::Write for HashBuf {
    fn write_str(&mut self, s: &str) -> std::fmt::Result {
        self.push_bytes(s.as_bytes());
        Ok(())
    }
}

/// Fast lower-bound byte estimate for compact JSON serialization so
/// [`approval_payload_text`] allocates once without doubling reallocations.
fn estimate_json_bytes(value: &serde_json::Value) -> usize {
    match value {
        serde_json::Value::Null => 4,
        serde_json::Value::Bool(_) => 5,
        serde_json::Value::Number(_) => 12,
        serde_json::Value::String(s) => s.len() + 2,
        serde_json::Value::Array(items) => {
            2 + items.len() + items.iter().map(estimate_json_bytes).sum::<usize>()
        }
        serde_json::Value::Object(map) => {
            2 + map
                .iter()
                .map(|(k, v)| k.len() + 4 + estimate_json_bytes(v))
                .sum::<usize>()
        }
    }
}

/// Canonical text for an approval card: the tool name plus its input rendered
/// as sorted-key JSON. `serde_json::Value` maps are BTreeMap-backed only with
/// the `preserve_order` feature *off*, which is the default — so key order is
/// already deterministic. We still round-trip through `to_string` on the Value
/// rather than the raw bytes the input arrived in, because their whitespace is
/// not guaranteed stable across Claude Code versions.
pub fn approval_payload_text(tool_name: &str, tool_input: &serde_json::Value) -> String {
    let est = estimate_json_bytes(tool_input);
    let mut buf = Vec::with_capacity(tool_name.len() + 1 + est + (est >> 4) + 16);
    buf.extend_from_slice(tool_name.as_bytes());
    buf.push(b'\n');
    serde_json::to_writer(&mut buf, tool_input).expect("writing JSON to Vec cannot fail");
    String::from_utf8(buf).expect("serde_json emits valid UTF-8")
}

/// Compute [`approval_payload_text`] and [`approval_payload_hash`] in a single
/// JSON serialization pass.
pub fn approval_payload_text_and_hash(
    tool_name: &str,
    tool_input: &serde_json::Value,
) -> (String, String) {
    let text = approval_payload_text(tool_name, tool_input);
    let hash = sha256_hex(text.as_bytes());
    (text, hash)
}

pub fn approval_payload_hash(tool_name: &str, tool_input: &serde_json::Value) -> String {
    let mut buf = HashBuf::new();
    buf.push_bytes(tool_name.as_bytes());
    buf.push_byte(b'\n');
    buf.write_canonical_json(tool_input);
    buf.finish_hex()
}

/// [`sha256_hex`] of `value`'s compact canonical JSON encoding, streamed
/// directly into `Sha256` without allocating an intermediate JSON string.
pub fn sha256_json_hex(value: &serde_json::Value) -> String {
    let mut buf = HashBuf::new();
    buf.write_canonical_json(value);
    buf.finish_hex()
}

fn hash_tagged_fields(domain: &str, fixed: &[&str], extra: &[String]) -> String {
    let mut buf = HashBuf::new();
    buf.push_bytes(domain.as_bytes());
    for field in fixed {
        buf.push_length_prefixed(field.as_bytes());
    }
    for field in extra {
        buf.push_length_prefixed(field.as_bytes());
    }
    buf.finish_hex()
}

/// Identity of one `send_text` mutation: what is typed, where, and whether it
/// is submitted.
///
/// Not the text alone. A `request_id` makes a retry idempotent, but only if the
/// daemon can also tell a *retry* from a *different* mutation reusing the id —
/// otherwise a captured frame could be replayed with new text under an id the
/// ledger already trusts. Binding the target and the submit flag as well means
/// the ledger's answer to "is this the same mutation?" cannot be forged by
/// changing any part of what would actually be typed.
///
/// The session is hashed exactly as the client named it (a uid or a name),
/// because that is the only string both sides can agree on before the daemon
/// has resolved it.
///
/// Fields are length-prefixed rather than joined by a separator. A plain
/// `"{session}\n{submit}\n{text}"` is ambiguous the moment `text` contains a
/// newline — `("cc-1", "true\nx")` and `("cc-1\ntrue", "x")` produce identical
/// material — and an ambiguity in a hash that authorises typing is a way to
/// make one mutation answer for another.
pub fn send_text_hash(session_ref: &str, text: &str, submit: bool) -> String {
    send_text_hash_with(session_ref, text, submit, &[])
}

/// [`send_text_hash`] for a message that attaches uploads (minor 50): the ids, in order, are
/// further fields of the same material, so a message attaching none hashes exactly as before
/// and a retry cannot attach other files under the same id.
pub fn send_text_hash_with(
    session_ref: &str,
    text: &str,
    submit: bool,
    attachments: &[String],
) -> String {
    let fixed = [session_ref, if submit { "submit" } else { "stage" }, text];
    hash_tagged_fields("codeconnect.send_text.v1", &fixed, attachments)
}

/// **Identity of one phone answer to a Codex approval.**
///
/// The whole authorization surface of the decision, in the same length-prefixed,
/// domain-tagged shape as [`send_text_hash`] and for the same reason: the ledger
/// treats a retry under the same request id with *different* material as a conflict
/// rather than a replay, so anything that could make this answer a different answer
/// has to be inside the preimage. The card's own `payload_hash` carries the question
/// and the exact option table it was displayed with; `option_id` is what the phone
/// chose; `decision` is the body that will actually be written, which for an
/// amendment is a structure the option id alone does not determine; and `thread_id`
/// is which conversation the request belongs to.
///
/// The decision is hashed as its serialized JSON, because that is precisely what
/// goes on the wire — hashing a rendering of it would let two decisions that
/// serialize differently share an identity.
pub fn answer_hash(
    request_id: &str,
    payload_hash: &str,
    option_id: &str,
    thread_id: &str,
    decision: &serde_json::Value,
) -> String {
    let est = estimate_json_bytes(decision);
    let mut wire = Vec::with_capacity(est + (est >> 4) + 16);
    serde_json::to_writer(&mut wire, decision).expect("writing JSON to Vec cannot fail");
    let mut buf = HashBuf::new();
    buf.push_bytes(b"codeconnect.answer.v1");
    for field in [request_id, payload_hash, option_id, thread_id] {
        buf.push_length_prefixed(field.as_bytes());
    }
    buf.push_length_prefixed(&wire);
    buf.finish_hex()
}

/// Identity of one `interrupt` mutation: which session's which turn is aborted.
///
/// The same length-prefixed, domain-tagged shape as [`send_text_hash`], for the
/// same reason: a retry with the same `request_id` but a different target turn
/// must be recognised as a *different* mutation and refused, not silently
/// treated as a replay that aborts the wrong turn. There is no submit flag —
/// aborting is not staged.
pub fn interrupt_hash(session_ref: &str, turn_id: &str) -> String {
    hash_tagged_fields("codeconnect.interrupt.v1", &[session_ref, turn_id], &[])
}

/// Identity of one `compose` mutation: which session is told which text.
///
/// The same length-prefixed, domain-tagged shape as [`interrupt_hash`], for the same
/// reason — a retry under one `request_id` carrying different TEXT is a different
/// mutation and is refused rather than replayed.
///
/// **The turn the compose was composed against is deliberately NOT in it.** A phone
/// composes a message; whether that message becomes a new turn or joins a running one is
/// decided by what the session is doing at the instant the daemon looks, and the phone
/// cannot know that when it hashes. Putting the turn in here would make the honest retry
/// of an unacknowledged send — the whole reason the hash exists — a conflict whenever the
/// session moved in between. The route and the turn ARE part of the ledger's claimed
/// material, which is where a replay reads them from; this hash is what binds an id to the
/// words.
pub fn compose_hash(session_ref: &str, text: &str) -> String {
    compose_hash_with(session_ref, text, &[])
}

/// [`compose_hash`] for a message that attaches uploads, as [`send_text_hash_with`] is.
pub fn compose_hash_with(session_ref: &str, text: &str, attachments: &[String]) -> String {
    hash_tagged_fields("codeconnect.compose.v1", &[session_ref, text], attachments)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    /// **A file hashes as its bytes do**, whatever its size: empty, inside one read, and across
    /// many.
    #[test]
    fn a_file_hashes_as_its_bytes() {
        let dir = std::env::temp_dir().join(format!("cc-file-hash-{}", crate::uid::new().unwrap()));
        std::fs::create_dir(&dir).unwrap();
        for size in [0, 100, 3 * 1024 * 1024 + 7] {
            let bytes: Vec<u8> = (0..size).map(|n| (n * 31 % 251) as u8).collect();
            let path = dir.join(format!("{size}.bin"));
            std::fs::write(&path, &bytes).unwrap();
            assert_eq!(
                sha256_file_hex(&path).unwrap(),
                sha256_hex(&bytes),
                "{size} bytes"
            );
        }
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn known_vector() {
        // NIST/RFC-6234 canonical vector for "abc".
        assert_eq!(
            sha256_hex(b"abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
        assert_eq!(
            sha256_hex(b""),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        );
    }

    #[test]
    fn payload_hash_is_key_order_independent() {
        let a = json!({"command": "touch /tmp/x", "description": "d"});
        let b: serde_json::Value =
            serde_json::from_str(r#"{"description":"d","command":"touch /tmp/x"}"#).unwrap();
        assert_eq!(
            approval_payload_hash("Bash", &a),
            approval_payload_hash("Bash", &b)
        );
    }

    #[test]
    fn payload_hash_detects_command_change() {
        let a = json!({"command": "touch /tmp/x"});
        let b = json!({"command": "rm -rf /tmp/x"});
        assert_ne!(
            approval_payload_hash("Bash", &a),
            approval_payload_hash("Bash", &b)
        );
    }

    #[test]
    fn payload_hash_detects_tool_change() {
        let input = json!({"command": "ls"});
        assert_ne!(
            approval_payload_hash("Bash", &input),
            approval_payload_hash("Write", &input)
        );
    }

    /// The exact vector the iOS client pins too (SendTextIdentityTests): one
    /// literal on each side is what proves the two implementations are the
    /// same function rather than two functions that agree on easy inputs.
    #[test]
    fn send_text_hash_matches_the_cross_language_vector() {
        assert_eq!(
            send_text_hash("cc-1", "hi", true),
            "832d56d28203c01645209f9b61d192de468301d1c2bdb6090a607b15ab8026a9"
        );
    }

    #[test]
    fn send_text_hash_covers_every_part_of_the_mutation() {
        let base = send_text_hash("cc-1", "deploy to prod", true);
        assert_eq!(base, send_text_hash("cc-1", "deploy to prod", true));
        // Changing the text, the target or the submit flag is a *different*
        // mutation and must not be able to ride an already-trusted request id.
        assert_ne!(base, send_text_hash("cc-1", "rm -rf /", true));
        assert_ne!(base, send_text_hash("cc-2", "deploy to prod", true));
        assert_ne!(base, send_text_hash("cc-1", "deploy to prod", false));
    }

    #[test]
    fn interrupt_hash_binds_session_and_turn() {
        let base = interrupt_hash("cc-1", "turn-7");
        assert_eq!(base, interrupt_hash("cc-1", "turn-7"));
        // A different turn or session is a different mutation, never a replay.
        assert_ne!(base, interrupt_hash("cc-1", "turn-8"));
        assert_ne!(base, interrupt_hash("cc-2", "turn-7"));
        // Distinct domain tag: it can never equal a send_text hash.
        assert_ne!(base, send_text_hash("cc-1", "turn-7", true));
        // Separator-safe: a turn id containing a newline cannot impersonate a
        // different (session, turn).
        assert_ne!(
            interrupt_hash("cc-1", "a\nb"),
            interrupt_hash("cc-1\na", "b")
        );
    }

    #[test]
    fn send_text_hash_is_not_confusable_by_moving_the_separator() {
        // The fields are newline-joined, so a text that *contains* newlines
        // must not be able to impersonate a different (session, submit, text).
        assert_ne!(
            send_text_hash("cc-1", "true\nx", true),
            send_text_hash("cc-1\ntrue", "x", true)
        );
    }

    /// **A message attaching nothing hashes exactly as a minor-49 one** (the values are that
    /// build's), and attachments are bound in order: other files, or the same in another
    /// order, are another message.
    #[test]
    fn attachments_bind_in_order_and_none_leaves_the_hash_as_it_was() {
        assert_eq!(
            send_text_hash_with("cc-1", "look", true, &[]),
            "164da7901a086ecdb87c002eae6b63408738d330b84ccba7f345cafd0b386c57"
        );
        assert_eq!(
            compose_hash_with("cc-1", "look", &[]),
            "688d7743d5b103572930859255089830f3ac02e1a340987c4e8d8cb4b7592996"
        );
        let [a, b] = ["u1".to_string(), "u2".to_string()];
        let both = send_text_hash_with("cc-1", "look", true, &[a.clone(), b.clone()]);
        assert_ne!(both, send_text_hash("cc-1", "look", true));
        assert_ne!(
            both,
            send_text_hash_with("cc-1", "look", true, &[b.clone(), a.clone()])
        );
        assert_ne!(
            both,
            send_text_hash_with("cc-1", "look", true, std::slice::from_ref(&a))
        );
        assert_ne!(
            compose_hash_with("cc-1", "look", std::slice::from_ref(&a)),
            compose_hash("cc-1", "look")
        );
        // An id is its own field: it cannot be moved into the text.
        assert_ne!(
            compose_hash_with("cc-1", "look", &[a]),
            compose_hash("cc-1", "look\n2:u1")
        );
    }

    #[test]
    fn sha256_reader_hex_retries_interrupted_reads() {
        struct FlakyReader<'a> {
            data: &'a [u8],
            pos: usize,
            interrupt_next: bool,
        }

        impl std::io::Read for FlakyReader<'_> {
            fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
                if self.interrupt_next {
                    self.interrupt_next = false;
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::Interrupted,
                        "simulated EINTR",
                    ));
                }
                if self.pos >= self.data.len() {
                    return Ok(0);
                }
                let take = (self.data.len() - self.pos).min(buf.len()).min(7);
                buf[..take].copy_from_slice(&self.data[self.pos..self.pos + take]);
                self.pos += take;
                self.interrupt_next = true;
                Ok(take)
            }
        }

        let payload = vec![b'a'; 70_000];
        let reader = FlakyReader {
            data: &payload,
            pos: 0,
            interrupt_next: true,
        };
        assert_eq!(sha256_reader_hex(reader).unwrap(), sha256_hex(&payload));
        assert_eq!(sha256_reader_hex(&b""[..]).unwrap(), sha256_hex(b""));
    }

    #[test]
    fn streaming_canonical_json_and_tagged_hashes_match_string_oracle() {
        // Exhaustive control-character string (0x00..=0x1f), quotes, backslashes, slashes, DEL, UTF-8.
        let mut all_controls = String::new();
        for b in 0u8..=0x7f {
            all_controls.push(b as char);
        }
        all_controls.push_str("—λ café 🚀");

        let cases: Vec<serde_json::Value> = vec![
            json!(null),
            json!(true),
            json!(false),
            json!(0),
            json!(-0.0),
            json!(0.0),
            json!(1.0),
            json!(-1.5e-20),
            json!(1.7976931348623157e308_f64),
            json!(i64::MIN),
            json!(i64::MAX),
            json!(u64::MAX),
            json!(""),
            json!(all_controls),
            json!([null, true, false, 0, -1, 1.5, "", all_controls, {}, []]),
            json!({
                "z": "last",
                "a": "first",
                "ctrl\n\"\\key": all_controls,
                "nested": {
                    "empty_arr": [],
                    "empty_obj": {},
                    "big": "line\t\"q\"\\b\n".repeat(400),
                    "nums": [0, -0.0, 1.0, 42, -999999999999i64, u64::MAX]
                }
            }),
        ];

        for (idx, val) in cases.iter().enumerate() {
            let tool = if idx % 2 == 0 { "Bash" } else { "Write" };
            let oracle_text = format!("{tool}\n{val}");
            let oracle_hash = sha256_hex(oracle_text.as_bytes());
            assert_eq!(approval_payload_text(tool, val), oracle_text, "case {idx}");
            assert_eq!(approval_payload_hash(tool, val), oracle_hash, "case {idx}");
            assert_eq!(
                approval_payload_text_and_hash(tool, val),
                (oracle_text, oracle_hash),
                "case {idx}"
            );
            assert_eq!(
                sha256_json_hex(val),
                sha256_hex(val.to_string().as_bytes()),
                "sha256_json_hex case {idx}"
            );
        }

        // Domain-tagged length-prefixed hashes against String-concatenation oracle,
        // including empty fields (`\n0:`), newlines, colons, UTF-8, and attachments.
        let oracle_tagged = |domain: &str, fields: &[&str]| -> String {
            let mut m = String::from(domain);
            for f in fields {
                m.push('\n');
                m.push_str(&f.len().to_string());
                m.push(':');
                m.push_str(f);
            }
            sha256_hex(m.as_bytes())
        };
        let attach = vec!["".to_string(), "u1\n:é".to_string(), "u2".to_string()];
        for submit in [false, true] {
            let mode = if submit { "submit" } else { "stage" };
            assert_eq!(
                send_text_hash_with("", "hi\n0:λ", submit, &attach),
                oracle_tagged(
                    "codeconnect.send_text.v1",
                    &["", mode, "hi\n0:λ", "", "u1\n:é", "u2"]
                )
            );
        }
        assert_eq!(
            compose_hash_with("s1", "", &attach),
            oracle_tagged("codeconnect.compose.v1", &["s1", "", "", "u1\n:é", "u2"])
        );
        assert_eq!(
            interrupt_hash("", "t:1\n"),
            oracle_tagged("codeconnect.interrupt.v1", &["", "t:1\n"])
        );
        let decision = json!({"accept": true, "note": all_controls});
        let decision_wire = decision.to_string();
        assert_eq!(
            answer_hash("r1", "", "opt", "th", &decision),
            oracle_tagged(
                "codeconnect.answer.v1",
                &["r1", "", "opt", "th", &decision_wire]
            )
        );
    }
}
