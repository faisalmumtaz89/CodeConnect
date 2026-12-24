//! Where a session is written, and the store's half of moving it between its home and a sandbox (minor 94).
//!
//! A session has one writer. `session_place` says, for each session that has moved or is moving, whether this daemon
//! writes it (`here`), where it runs (`at`: "home" or the provider's name), and how many times home's record has
//! changed place (`epoch`). A session with no row has never moved and is written here.
//!
//! The session changes place at one moment, one write in home's daemon, in both directions: out, once the sandbox has
//! confirmed the package ([`Store::flip_out`]); back, the sandbox's events and rows are added in the same write that
//! names home again ([`Store::flip_home`]). Each is refused when home's log moved past the point it froze at, and then
//! nothing changes. A sandbox writes the session only once it has imported it under the epoch home named
//! ([`Store::activate`]), and stops before it sends it home ([`Store::freeze_here`]).
//!
//! A copy written elsewhere files nothing: every event appended to it is refused (`append_in_tx`), a message does
//! not relaunch it, and it is neither deleted nor pruned.

use std::collections::BTreeMap;

use anyhow::{bail, ensure, Context, Result};
use protocol::ws::MoveDirection;
use rusqlite::types::{Value as SqlValue, ValueRef};
use rusqlite::{params, Connection, OptionalExtension, TransactionBehavior};
use serde::{Deserialize, Serialize};

use crate::store::Store;

/// Where a session runs when it runs at its home.
pub(crate) const HOME: &str = "home";

/// The tables a package carries besides the session's own row and its events: what the session needs to go on
/// elsewhere, its rewinds included. Its cards, claims, mail and pending messages are this daemon's own and stay.
const CARRIED: &[&str] = &[
    "run_hosts",
    "run_titles",
    "run_repos",
    "prompt_checkpoints",
    "session_rewind_cuts",
    "rewind_ops",
    "commit_notes",
];

/// The columns of `run_hosts` that are a daemon's own: the account the run is on and a switch between accounts. A
/// sandbox has no account, and home keeps its own when the session comes back.
const HOME_ONLY_HOST_COLUMNS: &[&str] = &[
    "account_id",
    "slot_id",
    "switching",
    "switch_to",
    "launch_account",
    "launch_slot",
    "limit_which",
    "limit_at",
];

/// The columns of `run_hosts` the session brings home: how its agent starts again, what it said of its models and its
/// commands, and the host that last ran it, which a Codex start relaunches from. Home reads that host as gone: it ran
/// under another machine's boot.
const RETURNING_HOST_COLUMNS: &[&str] = &[
    "start",
    "initialize",
    "commands",
    "commands_at",
    "screen_only",
    "host_pid",
    "host_start_sec",
    "host_start_usec",
    "boot_sec",
    "boot_usec",
];

/// The columns of a session's row it brings home: its agent's own session and folder, and its lifecycle. Its name,
/// agent and creation are home's.
const RETURNING_SESSION_COLUMNS: &[&str] = &[
    "cwd",
    "claude_session_id",
    "transcript_path",
    "lifecycle",
    "updated_at",
    "codex_thread_id",
];

/// A session's place, as `session_place` holds it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Place {
    /// This daemon writes the session.
    pub here: bool,
    /// Where the session runs: [`HOME`] or the provider's name.
    pub at: String,
    /// The flips home's record has made.
    pub epoch: u64,
    /// The last event the session had when it came to this daemon.
    pub arrived_seq: u64,
    /// The last event the session had when this daemon stopped writing it, or froze it to send it.
    pub frozen_seq: u64,
    /// The move under way, and which way it goes.
    pub move_id: Option<String>,
    pub direction: Option<MoveDirection>,
    /// Where a move out goes.
    pub going_to: Option<String>,
    /// Home: the mode the session goes back to, as the move that took it out found it.
    pub home_mode: Option<String>,
    /// Home: what the code was when it went out, which its return is compared with ([`crate::transfer::Baseline`]).
    pub baseline: Option<String>,
    /// The last move that ended, and how: "moved", "home", "failed" or "cancelled".
    pub last_move: Option<String>,
    pub last_stage: Option<String>,
    pub last_usage: Option<String>,
}

/// What a claim found ([`Store::claim_move`]).
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Claim {
    /// The move is this daemon's now.
    Claimed,
    /// Another move holds the session.
    Busy,
    /// This move is over.
    Over,
    /// The session is not where the move starts from, in words.
    Refused(String),
}

/// What a flip did ([`Store::flip_out`], [`Store::flip_home`]).
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Flip {
    /// Home's record names the other place now, under this epoch.
    Done(u64),
    /// Nothing changed, in words.
    Refused(String),
}

/// One row of a table, by column, as JSON.
pub(crate) type Row = BTreeMap<String, serde_json::Value>;

/// A relay destination only. No home device identity or login token travels with it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct Destination {
    token: protocol::secret::Redacted,
    environment: String,
    credential: protocol::secret::Redacted,
}

/// What a move carries of a session besides its code.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct Package {
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub registrations: Vec<Destination>,
    pub session_uid: String,
    /// Where the session goes.
    pub at: String,
    /// The session's row in its agent's table; absent for a session that begins in the sandbox.
    pub session: Option<Row>,
    /// The [`CARRIED`] tables' rows, by table.
    pub rows: BTreeMap<String, Vec<Row>>,
    /// The session's events after `after_seq`, each as it was filed.
    pub after_seq: u64,
    pub events: Vec<Row>,
    /// The agent's own record and the files attached to its messages.
    pub files: Vec<crate::agent_record::File>,
}

impl Package {
    pub(crate) fn carry_push(&mut self, store: &Store) -> Result<()> {
        self.registrations = store
            .push_targets()?
            .into_iter()
            .filter_map(|target| {
                Some(Destination {
                    token: target.token.into(),
                    environment: target.environment,
                    credential: target.credential?,
                })
            })
            .collect();
        Ok(())
    }

    /// The last event the package holds.
    pub(crate) fn last_seq(&self) -> u64 {
        self.after_seq + self.events.len() as u64
    }
}

fn active_devices(conn: &Connection) -> Result<Vec<String>> {
    let mut stmt = conn.prepare("SELECT device_id FROM devices WHERE revoked_at IS NULL")?;
    let rows = stmt.query_map([], |row| row.get(0))?;
    Ok(rows.collect::<rusqlite::Result<_>>()?)
}

fn direction_str(direction: MoveDirection) -> &'static str {
    match direction {
        MoveDirection::Out => "out",
        MoveDirection::Home => "home",
    }
}

fn place_in(conn: &Connection, uid: &str) -> Result<Option<Place>> {
    Ok(conn
        .prepare_cached(
            "SELECT here, at, epoch, arrived_seq, frozen_seq, move_id, direction, going_to, home_mode,
                    last_move, last_stage, baseline, last_usage
               FROM session_place WHERE session_uid = ?1",
        )?
        .query_row(params![uid], |row| {
            Ok(Place {
                here: row.get(0)?,
                at: row.get(1)?,
                epoch: row.get::<_, i64>(2)? as u64,
                arrived_seq: row.get::<_, i64>(3)? as u64,
                frozen_seq: row.get::<_, i64>(4)? as u64,
                move_id: row.get(5)?,
                direction: row
                    .get::<_, Option<String>>(6)?
                    .map(|d| if d == "home" { MoveDirection::Home } else { MoveDirection::Out }),
                going_to: row.get(7)?,
                home_mode: row.get(8)?,
                last_move: row.get(9)?,
                last_stage: row.get(10)?,
                baseline: row.get(11)?,
                last_usage: row.get(12)?,
            })
        })
        .optional()?)
}

fn max_seq_in(conn: &Connection, uid: &str) -> Result<u64> {
    let seq: i64 = conn
        .prepare_cached("SELECT COALESCE(MAX(seq), 0) FROM events WHERE session_uid = ?1")?
        .query_row(params![uid], |row| row.get(0))?;
    Ok(seq as u64)
}

/// The table the session `uid`'s row is in, and that row.
fn session_row_in(conn: &Connection, uid: &str) -> Result<Option<(&'static str, Row)>> {
    for table in ["sessions", "codex_sessions"] {
        if let Some(row) = rows_in(conn, table, uid, "")?.pop() {
            return Ok(Some((table, row)));
        }
    }
    Ok(None)
}

/// `table`'s rows of the session `uid`, `filter` added to the query. `table` and `filter` are this file's own text.
fn rows_in(conn: &Connection, table: &str, uid: &str, filter: &str) -> Result<Vec<Row>> {
    let mut stmt = conn.prepare(&format!(
        "SELECT * FROM {table} WHERE session_uid = ?1 {filter}"
    ))?;
    let names: Vec<String> = stmt.column_names().into_iter().map(String::from).collect();
    let rows = stmt.query_map(params![uid], |row| {
        let mut out = Row::new();
        for (i, name) in names.iter().enumerate() {
            let value = match row.get_ref(i)? {
                ValueRef::Null => serde_json::Value::Null,
                ValueRef::Integer(n) => n.into(),
                ValueRef::Real(f) => f.into(),
                ValueRef::Text(t) => String::from_utf8_lossy(t).into_owned().into(),
                ValueRef::Blob(_) => {
                    return Err(rusqlite::Error::InvalidColumnType(
                        i,
                        name.clone(),
                        rusqlite::types::Type::Blob,
                    ))
                }
            };
            out.insert(name.clone(), value);
        }
        Ok(out)
    })?;
    Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
}

/// `table`'s columns, from the schema.
fn columns_of(conn: &Connection, table: &str) -> Result<Vec<String>> {
    let mut stmt = conn.prepare(&format!("PRAGMA table_info({table})"))?;
    let names = stmt.query_map([], |row| row.get::<_, String>(1))?;
    Ok(names.collect::<rusqlite::Result<Vec<_>>>()?)
}

fn sql_value(value: &serde_json::Value) -> Result<SqlValue> {
    Ok(match value {
        serde_json::Value::Null => SqlValue::Null,
        serde_json::Value::String(s) => SqlValue::Text(s.clone()),
        serde_json::Value::Number(n) => match n.as_i64() {
            Some(i) => SqlValue::Integer(i),
            None => SqlValue::Real(n.as_f64().context("a number SQLite cannot hold")?),
        },
        other => bail!("a value SQLite does not hold: {other}"),
    })
}

/// Write `row` of the session `uid` into `table` as it is, but for `cleared`, written NULL. Only `table`'s own columns
/// are named, and the row must be `uid`'s: a package writes nothing of another session.
fn insert_row(
    conn: &Connection,
    table: &str,
    uid: &str,
    row: &Row,
    cleared: &[&str],
) -> Result<()> {
    ensure!(
        row.get("session_uid").and_then(|v| v.as_str()) == Some(uid),
        "a {table} row of another session"
    );
    let columns = columns_of(conn, table)?;
    let named: Vec<&String> = row.keys().filter(|name| columns.contains(name)).collect();
    ensure!(
        named.len() == row.len(),
        "a {table} row with a column this daemon does not have"
    );
    let values = named
        .iter()
        .map(|name| {
            if cleared.contains(&name.as_str()) {
                Ok(SqlValue::Null)
            } else {
                sql_value(&row[*name])
            }
        })
        .collect::<Result<Vec<_>>>()?;
    let list = named
        .iter()
        .map(|n| n.as_str())
        .collect::<Vec<_>>()
        .join(", ");
    let marks = vec!["?"; named.len()].join(", ");
    conn.execute(
        &format!("INSERT INTO {table}({list}) VALUES ({marks})"),
        rusqlite::params_from_iter(values),
    )?;
    Ok(())
}

/// Set `columns` of the session `uid`'s row in `table` to `row`'s.
fn update_row(
    conn: &Connection,
    table: &str,
    uid: &str,
    row: &Row,
    columns: &[&str],
) -> Result<()> {
    let sets = columns
        .iter()
        .enumerate()
        .map(|(i, c)| format!("{c} = ?{}", i + 2))
        .collect::<Vec<_>>()
        .join(", ");
    let mut values = vec![SqlValue::Text(uid.to_string())];
    for column in columns {
        values.push(sql_value(
            row.get(*column).unwrap_or(&serde_json::Value::Null),
        )?);
    }
    conn.execute(
        &format!("UPDATE {table} SET {sets} WHERE session_uid = ?1"),
        rusqlite::params_from_iter(values),
    )?;
    Ok(())
}

/// The package's events, numbered on from `after`, each the next one.
fn check_events(pkg: &Package) -> Result<()> {
    for (i, event) in pkg.events.iter().enumerate() {
        ensure!(
            event.get("seq").and_then(|v| v.as_u64()) == Some(pkg.after_seq + 1 + i as u64),
            "the package's events are not numbered on from {}",
            pkg.after_seq
        );
    }
    Ok(())
}

pub(crate) fn note_landing(
    tx: &Connection,
    uid: &str,
    landing: &crate::transfer::Landing,
) -> Result<()> {
    if let Some(from) = &landing.renamed_from {
        tx.execute(
            "UPDATE pr_heads SET local_branch=?3
                     WHERE session_uid=?1 AND COALESCE(local_branch,branch)=?2",
            params![uid, from, landing.branch],
        )?;
        tx.execute(
            "UPDATE started_sessions SET branch=?3 WHERE session_uid=?1 AND branch=?2",
            params![uid, from, landing.branch],
        )?;
    }
    Ok(())
}

impl Store {
    /// The session `uid`'s place, when it has moved or is moving.
    pub(crate) fn place(&self, uid: &str) -> Result<Option<Place>> {
        place_in(&self.read(), uid)
    }

    /// Every session's place this daemon keeps, by uid.
    pub(crate) fn places(&self) -> Result<BTreeMap<String, Place>> {
        let conn = self.read();
        let uids: Vec<String> = conn
            .prepare("SELECT session_uid FROM session_place")?
            .query_map([], |row| row.get(0))?
            .collect::<rusqlite::Result<_>>()?;
        let mut out = BTreeMap::new();
        for uid in uids {
            if let Some(place) = place_in(&conn, &uid)? {
                out.insert(uid, place);
            }
        }
        Ok(out)
    }

    /// The session whose move is `move_id`, under way or the last to end, and its place.
    pub(crate) fn place_of_move(&self, move_id: &str) -> Result<Option<(String, Place)>> {
        let conn = self.read();
        let uid: Option<String> = conn
            .query_row(
                "SELECT session_uid FROM session_place WHERE move_id = ?1 OR last_move = ?1",
                params![move_id],
                |row| row.get(0),
            )
            .optional()?;
        match uid {
            Some(uid) => Ok(place_in(&conn, &uid)?.map(|place| (uid, place))),
            None => Ok(None),
        }
    }

    /// Home: claim the move `move_id` of the session `uid` in `direction`, to `going_to` when it goes out. The same
    /// claim again is [`Claim::Claimed`], and [`Claim::Over`] once it has ended; any other move under way is
    /// [`Claim::Busy`].
    pub(crate) fn claim_move(
        &self,
        uid: &str,
        move_id: &str,
        direction: MoveDirection,
        going_to: &str,
    ) -> Result<Claim> {
        let mut conn = self.write();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let place = place_in(&tx, uid)?;
        if place.as_ref().and_then(|p| p.last_move.as_deref()) == Some(move_id) {
            return Ok(Claim::Over);
        }
        if let Some(open) = place.as_ref().and_then(|p| p.move_id.as_deref()) {
            return Ok(if open == move_id {
                Claim::Claimed
            } else {
                Claim::Busy
            });
        }
        let here = place.as_ref().is_none_or(|p| p.here);
        match (direction, here) {
            (MoveDirection::Out, false) => {
                return Ok(Claim::Refused(
                    "This session is already in a sandbox.".into(),
                ))
            }
            (MoveDirection::Home, true) => {
                return Ok(Claim::Refused("This session is already at home.".into()))
            }
            _ => {}
        }
        tx.execute(
            "INSERT INTO session_place(session_uid, here, at, epoch, arrived_seq, frozen_seq, move_id, direction,
                                       going_to)
             VALUES (?1, 1, ?2, 0, 0, 0, ?3, ?4, ?5)
             ON CONFLICT(session_uid) DO UPDATE SET move_id = ?3, direction = ?4, going_to = ?5",
            params![
                uid,
                HOME,
                move_id,
                direction_str(direction),
                (direction == MoveDirection::Out).then_some(going_to)
            ],
        )?;
        tx.commit()?;
        Ok(Claim::Claimed)
    }

    /// Home: the move `move_id` is over at `stage`, with the session where it now is.
    pub(crate) fn end_move(&self, uid: &str, move_id: &str, stage: &str) -> Result<()> {
        self.end_move_with_usage(uid, move_id, stage, None)
    }

    pub(crate) fn end_move_with_usage(
        &self,
        uid: &str,
        move_id: &str,
        stage: &str,
        usage: Option<&protocol::ws::SandboxUsage>,
    ) -> Result<()> {
        self.write().execute(
            "UPDATE session_place SET move_id = NULL, direction = NULL, going_to = NULL, last_move = ?2,
                                      last_stage = ?3, last_usage = ?4
              WHERE session_uid = ?1 AND move_id = ?2",
            params![uid, move_id, stage, usage.map(serde_json::to_string).transpose()?],
        )?;
        Ok(())
    }

    /// Home: keep what the code of the session `uid` was when its move out `move_id` sent it.
    pub(crate) fn keep_baseline(&self, uid: &str, move_id: &str, baseline: &str) -> Result<()> {
        let changed = self.write().execute(
            "UPDATE session_place SET baseline = ?3 WHERE session_uid = ?1 AND move_id = ?2",
            params![uid, move_id, baseline],
        )?;
        ensure!(changed == 1, "{uid} is not moving under {move_id}");
        Ok(())
    }

    /// Home: give up the move `move_id` of the session `uid`, in one write that only a move whose flip has not been
    /// made can win: whether it was given up. A flip made first leaves it to finish; one tried after finds no move.
    pub(crate) fn cancel_move(&self, uid: &str, move_id: &str) -> Result<bool> {
        Ok(self.write().execute(
            "UPDATE session_place SET move_id = NULL, direction = NULL, going_to = NULL, last_move = ?2,
                                      last_stage = 'cancelled'
              WHERE session_uid = ?1 AND move_id = ?2
                AND ((direction = 'out' AND here = 1) OR (direction = 'home' AND here = 0))",
            params![uid, move_id],
        )? == 1)
    }

    /// Home: the session `uid`, whose sandbox cannot give it back, is home's again as it froze at move-out, under a new
    /// epoch, any move of it over. Whether it was in a sandbox: what only the sandbox held is lost.
    pub(crate) fn lose_place(&self, uid: &str) -> Result<bool> {
        let mut conn = self.write();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let changed = tx.execute(
            "UPDATE session_place
                SET here = 1, at = ?2, epoch = epoch + 1, move_id = NULL, direction = NULL, going_to = NULL,
                    last_move = COALESCE(move_id, last_move), last_stage = 'lost'
              WHERE session_uid = ?1 AND here = 0",
            params![uid, HOME],
        )?;
        let devices = active_devices(&tx)?;
        let seq = max_seq_in(&tx, uid)?;
        tx.commit()?;
        if changed == 1 {
            self.push_gate.reseed(uid, seq, devices);
        }
        Ok(changed == 1)
    }

    /// The Claude Code session ids the session `uid`'s events name.
    pub(crate) fn claude_session_ids(&self, uid: &str) -> Result<Vec<String>> {
        let conn = self.read();
        let ids = conn
            .prepare(
                "SELECT DISTINCT json_extract(payload, '$.session_id') FROM events
                  WHERE session_uid = ?1 AND json_type(payload, '$.session_id') = 'text'",
            )?
            .query_map(params![uid], |row| row.get::<_, String>(0))?
            .collect::<rusqlite::Result<_>>()?;
        Ok(ids)
    }

    /// Home: the session `uid`, its agent stopped for the move out `move_id`, freezes at its log's last event, which
    /// the flip checks, with `mode`, the mode it goes back to, kept as of that event (none without one). The point it
    /// froze at.
    pub(crate) fn freeze_out(&self, uid: &str, move_id: &str, mode: Option<&str>) -> Result<u64> {
        let mut conn = self.write();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let seq = max_seq_in(&tx, uid)?;
        let changed = tx.execute(
            "UPDATE session_place SET frozen_seq = ?3, home_mode = json_set(?4, '$.seq', ?3)
              WHERE session_uid = ?1 AND move_id = ?2 AND direction = 'out' AND here = 1",
            params![uid, move_id, seq as i64, mode],
        )?;
        ensure!(changed == 1, "{uid} is not moving out under {move_id}");
        tx.commit()?;
        Ok(seq)
    }

    /// Home: `mode` the mode the session `uid`, back from a sandbox, goes on in at home, as the person chose it there,
    /// kept as of its log's newest event.
    pub(crate) fn keep_home_mode(&self, uid: &str, mode: &str) -> Result<()> {
        self.write().execute(
            "UPDATE session_place SET home_mode = json_set(?2, '$.seq',
                    (SELECT coalesce(max(seq), 0) FROM events WHERE session_uid = ?1))
              WHERE session_uid = ?1 AND here = 1 AND epoch > 0",
            params![uid, mode],
        )?;
        Ok(())
    }

    /// Home: the package of the session `uid` its move out `move_id` sends: its row, the [`CARRIED`] rows and its
    /// events up to the point it froze at.
    pub(crate) fn package_out(&self, uid: &str, move_id: &str) -> Result<Package> {
        let conn = self.read();
        let place = place_in(&conn, uid)?.context("the session is not moving")?;
        ensure!(
            place.move_id.as_deref() == Some(move_id)
                && place.direction == Some(MoveDirection::Out),
            "{uid} is not moving out under {move_id}"
        );
        package_in(
            &conn,
            uid,
            place.going_to.unwrap_or_default(),
            0,
            place.frozen_seq,
        )
    }

    /// Home: the record of the move out `move_id` names the sandbox: one write, refused when the session's log moved
    /// past the point it froze at. Again for a flip already made, its epoch.
    pub(crate) fn flip_out(&self, uid: &str, move_id: &str) -> Result<Flip> {
        let mut conn = self.write();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let place = place_in(&tx, uid)?.context("the session is not moving")?;
        ensure!(
            place.move_id.as_deref() == Some(move_id)
                && place.direction == Some(MoveDirection::Out),
            "{uid} is not moving out under {move_id}"
        );
        if !place.here {
            return Ok(Flip::Done(place.epoch));
        }
        let seq = max_seq_in(&tx, uid)?;
        if seq != place.frozen_seq {
            return Ok(Flip::Refused(format!(
                "This session changed at home while it was moving (its log went on past {}), so it stays at home.",
                place.frozen_seq
            )));
        }
        let epoch = place.epoch + 1;
        tx.execute(
            "UPDATE session_place SET here = 0, at = going_to, epoch = ?2 WHERE session_uid = ?1",
            params![uid, epoch as i64],
        )?;
        tx.commit()?;
        Ok(Flip::Done(epoch))
    }

    /// Home: the session coming home under `move_id` takes `pkg`, the sandbox's events and rows, and home's record
    /// names home again, in one write; the move holds the session until the sandbox has given it up. Refused when
    /// home's log is not where the session left it. Again for a flip already made, its epoch.
    pub(crate) fn flip_home(
        &self,
        move_id: &str,
        pkg: &Package,
        landing: Option<&crate::transfer::Landing>,
    ) -> Result<Flip> {
        let uid = pkg.session_uid.as_str();
        let mut conn = self.write();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let place = place_in(&tx, uid)?.context("the session is not moving")?;
        ensure!(
            place.move_id.as_deref() == Some(move_id)
                && place.direction == Some(MoveDirection::Home),
            "{uid} is not coming home under {move_id}"
        );
        if place.here {
            return Ok(Flip::Done(place.epoch));
        }
        let seq = max_seq_in(&tx, uid)?;
        if seq != pkg.after_seq {
            return Ok(Flip::Refused(format!(
                "This session's log at home is at {seq} and the sandbox's goes on from {}: it stays in the sandbox.",
                pkg.after_seq
            )));
        }
        check_events(pkg)?;
        for event in &pkg.events {
            insert_row(&tx, "events", uid, event, &[])?;
        }
        let (table, _) = session_row_in(&tx, uid)?.context("the session has no record at home")?;
        let session = pkg.session.as_ref().context("the package has no session")?;
        update_row(&tx, table, uid, session, RETURNING_SESSION_COLUMNS)?;
        for table in CARRIED {
            let rows = pkg.rows.get(*table).map(Vec::as_slice).unwrap_or_default();
            if *table == "run_hosts" {
                let row = rows.first().context("the package has no run_hosts row")?;
                update_row(&tx, table, uid, row, RETURNING_HOST_COLUMNS)?;
                continue;
            }
            tx.execute(
                &format!("DELETE FROM {table} WHERE session_uid = ?1"),
                params![uid],
            )?;
            for row in rows {
                insert_row(&tx, table, uid, row, &[])?;
            }
        }
        // Only a collision during this landing can rename the local side of a PR, or the branch a started session's
        // report names.
        if let Some(landing) = landing {
            note_landing(&tx, uid, landing)?;
        }
        let epoch = place.epoch + 1;
        tx.execute(
            "UPDATE session_place SET here = 1, at = ?2, epoch = ?3, arrived_seq = ?4 WHERE session_uid = ?1",
            params![uid, HOME, epoch as i64, pkg.last_seq() as i64],
        )?;
        let devices = active_devices(&tx)?;
        tx.commit()?;
        self.push_gate.reseed(uid, pkg.last_seq(), devices);
        Ok(Flip::Done(epoch))
    }

    /// Home: record the session `begins` that a device starts in a sandbox under `move_id`, before anything is sent:
    /// its row, ended and never run, with nothing in its log, claimed by the move, and its `title`. `mode` is the mode
    /// it takes when it comes home, `account` the account and slot it runs on. Again for the same move, nothing new.
    pub(crate) fn begin_in_sandbox(
        &self,
        begins: &crate::store::SessionRow,
        account: Option<(&str, &str)>,
        move_id: &str,
        going_to: &str,
        mode: Option<&str>,
        title: Option<&str>,
    ) -> Result<()> {
        if self
            .begin_run(begins, &format!("move:{move_id}"), None, account)?
            .is_some()
        {
            return Ok(());
        }
        self.write().execute(
            "INSERT INTO session_place(session_uid, here, at, epoch, arrived_seq, frozen_seq, move_id, direction,
                                       going_to, home_mode)
             VALUES (?1, 1, ?2, 0, 0, 0, ?3, 'out', ?4, ?5)",
            params![begins.session_uid, HOME, move_id, going_to, mode],
        )?;
        if let Some(title) = title {
            self.write().execute(
                "INSERT OR IGNORE INTO run_titles(session_uid, title) VALUES (?1, ?2)",
                params![begins.session_uid, title],
            )?;
        }
        Ok(())
    }

    /// Test: the session `uid` is written by the sandbox at `at` now, as after a move out that ended.
    #[cfg(test)]
    pub(crate) fn seed_in_sandbox(&self, uid: &str, at: &str) -> Result<()> {
        self.write().execute(
            "INSERT INTO session_place(session_uid, here, at, epoch, arrived_seq, frozen_seq, last_move, last_stage)
             VALUES (?1, 0, ?2, 1, 0, 0, 'm-seed', 'moved')",
            params![uid, at],
        )?;
        Ok(())
    }

    /// Home: whether the session `uid` was recorded for `move_id` to begin in a sandbox: that move sends no record of
    /// it, only its code.
    pub(crate) fn begun_for(&self, uid: &str, move_id: &str) -> Result<bool> {
        Ok(self.read().query_row(
            "SELECT EXISTS(SELECT 1 FROM run_hosts WHERE session_uid = ?1 AND request_id = ?2)",
            params![uid, format!("move:{move_id}")],
            |row| row.get(0),
        )?)
    }

    /// Whether the run `uid`'s last end is one it carries on from ([`protocol::event::MOVED`]): its agent stopped to
    /// move, or ended by itself in a sandbox, and has not run since.
    pub(crate) fn ended_by_move(&self, uid: &str) -> Result<bool> {
        Ok(self
            .read()
            .query_row(
                "SELECT COALESCE(json_extract(payload, '$.moved'), 0) FROM events
                  WHERE session_uid = ?1 AND kind = ?2 ORDER BY seq DESC LIMIT 1",
                params![uid, protocol::event::EventKind::SessionEnd.as_str()],
                |row| row.get::<_, bool>(0),
            )
            .optional()?
            .unwrap_or(false))
    }

    /// A sandbox: take the session over from `pkg` under `epoch`, home's record naming this sandbox, in one write:
    /// its row, its rows without home's accounts, its events as they were filed. A session that begins here brings
    /// no row, and its start makes it. Again for the same move, nothing new.
    pub(crate) fn activate(&self, move_id: &str, epoch: u64, pkg: &Package) -> Result<()> {
        self.activate_with(move_id, epoch, pkg, |_| Ok(()))
    }

    pub(crate) fn activate_with(
        &self,
        move_id: &str,
        epoch: u64,
        pkg: &Package,
        finish: impl FnOnce(&Connection) -> Result<()>,
    ) -> Result<()> {
        let uid = pkg.session_uid.as_str();
        let mut conn = self.write();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        if let Some(place) = place_in(&tx, uid)? {
            ensure!(
                place.last_move.as_deref() == Some(move_id) && place.epoch == epoch,
                "{uid} was taken over by another move"
            );
            return Ok(());
        }
        check_events(pkg)?;
        ensure!(
            pkg.after_seq == 0,
            "a sandbox takes a session with all its events"
        );
        // Push-only rows cannot authenticate (a token hash is hex). A phone already
        // registered here wins. A later registration takes over by token as usual.
        for target in &pkg.registrations {
            let id = crate::secret::device_id()?;
            tx.execute(
                "INSERT INTO devices(device_id,name,token_hash,created_at,push_token,push_environment,push_credential)
                 SELECT ?1,'Phone ' || ?1,'push:' || ?1,datetime('now'),?2,?3,?4
                 WHERE NOT EXISTS (SELECT 1 FROM devices WHERE push_token=?2)",
                params![id,target.token.expose(),target.environment,target.credential.expose()],
            )?;
        }
        if let Some(session) = &pkg.session {
            let agent = session
                .get("agent")
                .and_then(|v| v.as_str())
                .unwrap_or_default();
            let table = if agent == "codex" {
                "codex_sessions"
            } else {
                "sessions"
            };
            insert_row(&tx, table, uid, session, &[])?;
            for table in CARRIED {
                for row in pkg.rows.get(*table).map(Vec::as_slice).unwrap_or_default() {
                    let cleared = if *table == "run_hosts" {
                        HOME_ONLY_HOST_COLUMNS
                    } else {
                        &[]
                    };
                    insert_row(&tx, table, uid, row, cleared)?;
                }
            }
            for event in &pkg.events {
                insert_row(&tx, "events", uid, event, &[])?;
            }
        }
        tx.execute(
            "INSERT INTO session_place(session_uid, here, at, epoch, arrived_seq, frozen_seq, last_move, last_stage)
             VALUES (?1, 1, ?2, ?3, ?4, ?4, ?5, 'active')",
            params![uid, pkg.at, epoch as i64, pkg.last_seq() as i64, move_id],
        )?;
        finish(&tx)?;
        let devices = active_devices(&tx)?;
        tx.commit()?;
        self.push_gate.reseed(uid, pkg.last_seq(), devices);
        Ok(())
    }

    /// A sandbox: stop writing the session `uid` to send it home under `move_id`. The point it froze at; again for
    /// the same move, the same point. A freeze for a move home that was given up passes to this one: home's record
    /// names this sandbox, and only one move home is under way at a time.
    pub(crate) fn freeze_here(&self, uid: &str, move_id: &str) -> Result<u64> {
        let mut conn = self.write();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let place = place_in(&tx, uid)?.context("this sandbox has not taken the session over")?;
        if !place.here {
            ensure!(
                place.move_id.is_some() && place.at != HOME,
                "this sandbox no longer writes the session"
            );
            tx.execute(
                "UPDATE session_place SET move_id = ?2 WHERE session_uid = ?1",
                params![uid, move_id],
            )?;
            tx.commit()?;
            return Ok(place.frozen_seq);
        }
        let seq = max_seq_in(&tx, uid)?;
        tx.execute(
            "UPDATE session_place SET here = 0, frozen_seq = ?2, move_id = ?3, direction = 'home'
              WHERE session_uid = ?1",
            params![uid, seq as i64, move_id],
        )?;
        tx.commit()?;
        Ok(seq)
    }

    /// A sandbox: write the session `uid` again, its move home `move_id` given up before home took it.
    pub(crate) fn unfreeze(&self, uid: &str, move_id: &str) -> Result<bool> {
        Ok(self.write().execute(
            "UPDATE session_place SET here = 1, move_id = NULL, direction = NULL
              WHERE session_uid = ?1 AND move_id = ?2 AND direction = 'home' AND here = 0 AND at != ?3",
            params![uid, move_id, HOME],
        )? == 1)
    }

    /// A sandbox: the package of the session `uid` its move home `move_id` takes: its row, the [`CARRIED`] rows
    /// and its events since it arrived, up to the point it froze at.
    pub(crate) fn package_home(&self, uid: &str, move_id: &str) -> Result<Package> {
        let conn = self.read();
        let place = place_in(&conn, uid)?.context("this sandbox has not taken the session over")?;
        ensure!(
            !place.here && place.move_id.as_deref() == Some(move_id),
            "the session is not frozen for {move_id}"
        );
        package_in(
            &conn,
            uid,
            HOME.to_string(),
            place.arrived_seq,
            place.frozen_seq,
        )
    }

    /// A sandbox: home's record names home again under `epoch`; this copy refuses every change from now on.
    pub(crate) fn release(&self, uid: &str, move_id: &str, epoch: u64) -> Result<()> {
        let changed = self.write().execute(
            "UPDATE session_place SET at = ?3, epoch = ?4, move_id = NULL, direction = NULL, last_move = ?2,
                                      last_stage = 'released'
              WHERE session_uid = ?1 AND move_id = ?2 AND here = 0",
            params![uid, move_id, HOME, epoch as i64],
        )?;
        ensure!(changed == 1, "{uid} is not frozen for {move_id}");
        Ok(())
    }
}

/// The package of the session `uid`, going to `at`, with its events after `after` up to `through`.
fn package_in(
    conn: &Connection,
    uid: &str,
    at: String,
    after: u64,
    through: u64,
) -> Result<Package> {
    let session = session_row_in(conn, uid)?.map(|(_, row)| row);
    let mut rows = BTreeMap::new();
    for table in CARRIED {
        let found = rows_in(conn, table, uid, "")?;
        if !found.is_empty() {
            rows.insert(table.to_string(), found);
        }
    }
    let events = rows_in(
        conn,
        "events",
        uid,
        &format!("AND seq > {after} AND seq <= {through} ORDER BY seq"),
    )?;
    let pkg = Package {
        registrations: Vec::new(),
        session_uid: uid.to_string(),
        at,
        session,
        rows,
        after_seq: after,
        events,
        files: Vec::new(),
    };
    check_events(&pkg)?;
    ensure!(
        pkg.last_seq() == through,
        "the session's log has a gap before {through}"
    );
    Ok(pkg)
}

/// Whether the session `uid` is written by another place now: every event appended to it is refused.
pub(crate) fn written_elsewhere(conn: &Connection, uid: &str) -> Result<bool> {
    Ok(conn
        .prepare_cached("SELECT here = 0 FROM session_place WHERE session_uid = ?1")?
        .query_row(params![uid], |row| row.get::<_, bool>(0))
        .optional()?
        .unwrap_or(false))
}

/// The condition, on a row of `alias` with a `session_uid`, that its session is neither moving nor written elsewhere:
/// what a relaunch, a delete and a prune require.
pub(crate) fn stays_here(alias: &str) -> String {
    format!(
        "NOT EXISTS (SELECT 1 FROM session_place p WHERE p.session_uid = {alias}.session_uid
                        AND (p.here = 0 OR p.move_id IS NOT NULL))"
    )
}

#[cfg(test)]
mod tests {
    use protocol::agent::AgentKind;
    use protocol::event::{EventKind, Lifecycle, PendingEvent, SessionKey, Source};
    use protocol::ws::MoveDirection;
    use serde_json::json;

    use super::{Claim, Flip, HOME};
    use crate::store::{DeleteOutcome, SessionRow, Store};

    /// A hosted Claude session at home that ended between turns, as a move finds it: its start kept, two messages and
    /// its process's end in its log.
    fn ended_session(store: &Store) -> String {
        let uid = protocol::uid::new().unwrap();
        let now = protocol::time::now_rfc3339();
        let row = SessionRow {
            session_uid: uid.clone(),
            session_id: uid.clone(),
            cwd: "/tmp/project".into(),
            claude_session_id: Some("claude-1".into()),
            transcript_path: None,
            lifecycle: Lifecycle::Live,
            created_at: now.clone(),
            updated_at: now,
            agent: AgentKind::Claude,
            codex_thread_id: None,
        };
        store
            .begin_run(&row, &format!("r-{uid}"), Some(r#"{"type":"start"}"#), None)
            .unwrap();
        for text in ["first", "second"] {
            say(store, &uid, text).unwrap();
        }
        store
            .append_event(&PendingEvent::new(
                &SessionKey::new(&uid, &uid),
                EventKind::SessionEnd,
                json!({"exit_code": null, "reason": crate::claude_host::PROCESS_ENDED}),
                Source::Daemon,
            ))
            .unwrap();
        store.set_lifecycle(&uid, Lifecycle::Exited).unwrap();
        uid
    }

    fn say(store: &Store, uid: &str, text: &str) -> anyhow::Result<()> {
        store
            .append_event(&PendingEvent::new(
                &SessionKey::new(uid, uid),
                EventKind::UserMessage,
                json!({"text": text}),
                Source::Daemon,
            ))
            .map(|_| ())
    }

    fn log(store: &Store, uid: &str) -> Vec<(u64, String)> {
        store
            .events_after(uid, 0, 1000)
            .unwrap()
            .into_iter()
            .map(|event| (event.seq, event.payload.to_string()))
            .collect()
    }

    /// Home's side of a move out, to its write: claimed, frozen, packed.
    fn out(home: &Store, uid: &str, move_id: &str) -> super::Package {
        assert_eq!(
            home.claim_move(uid, move_id, MoveDirection::Out, "E2B")
                .unwrap(),
            Claim::Claimed
        );
        home.freeze_out(uid, move_id, Some(r#"{"mode":"acceptEdits"}"#))
            .unwrap();
        home.package_out(uid, move_id).unwrap()
    }

    #[test]
    fn moved_history_is_silent_for_offline_phones() {
        let home = Store::open_temp("push-home");
        let sandbox = Store::open_temp("push-away");
        let uid = ended_session(&home);
        for _ in 3..30 {
            say(&home, &uid, "hello").unwrap();
        }
        for (id, token) in [("one", "aa"), ("two", "bb")] {
            home.insert_device(id, id, id, "now", None).unwrap();
            home.set_push_token(id, token, "production", Some("credential"))
                .unwrap();
        }
        let mut pkg = out(&home, &uid, "out");
        pkg.carry_push(&home).unwrap();
        let pkg = serde_json::from_slice(&serde_json::to_vec(&pkg).unwrap()).unwrap();
        home.flip_out(&uid, "out").unwrap();
        sandbox.activate("out", 1, &pkg).unwrap();
        home.end_move(&uid, "out", "moved").unwrap();
        let targets = sandbox.push_targets().unwrap();
        assert_eq!(targets.len(), 2);
        for target in &targets {
            assert_eq!(target.environment, "production");
            assert_eq!(target.credential.as_ref().unwrap().expose(), "credential");
        }
        let check = |store: &Store, last: u64| {
            let gate = &store.push_gate;
            let mut rings = 0;
            for seq in 1..=last + 1 {
                let ticket = gate.admit_turn_end(&uid);
                let seen = gate.exclusions_if_valid(&uid, ticket, true, seq).unwrap();
                let count = store
                    .push_targets()
                    .unwrap()
                    .iter()
                    .filter(|t| !seen.contains(&t.device_id))
                    .count();
                if seq <= last {
                    rings += count;
                } else {
                    assert_eq!(count, 2);
                }
            }
            assert_eq!(rings, 0);
        };
        check(&sandbox, 30);
        say(&sandbox, &uid, "away").unwrap();
        home.claim_move(&uid, "back", MoveDirection::Home, "")
            .unwrap();
        sandbox.freeze_here(&uid, "back").unwrap();
        let back = sandbox.package_home(&uid, "back").unwrap();
        home.flip_home("back", &back, None).unwrap();
        assert!(back.registrations.is_empty());
        check(&home, 31);
        sandbox
            .insert_device("local", "Local", "hash", "now", None)
            .unwrap();
        sandbox
            .set_push_token("local", "aa", "sandbox", Some("fresh"))
            .unwrap();
        assert_eq!(sandbox.push_targets().unwrap().len(), 2);
        assert_eq!(
            sandbox
                .push_target_for("local")
                .unwrap()
                .unwrap()
                .credential
                .unwrap()
                .expose(),
            "fresh"
        );
    }
    /// **A started session whose work comes home on another branch is recorded on that branch** (C11, starts): home's
    /// copy changed, so `cc/settings-alpha` comes back as `cc/settings-alpha-2` (a real landing), and the record its
    /// main session's report reads names it. Must-fail: the record keeps the branch it was started on, so the main
    /// session is told to merge a branch without the work.
    #[test]
    fn a_started_session_coming_home_on_another_branch_is_recorded_on_it() {
        let tmp = tempfile::tempdir().unwrap();
        let (folder, away) = (tmp.path().join("home"), tmp.path().join("away"));
        let git = |dir: &std::path::Path, args: &[&str]| {
            let status = std::process::Command::new("git")
                .args(["-c", "user.name=t", "-c", "user.email=t@example.com"])
                .args(args)
                .current_dir(dir)
                .status()
                .unwrap();
            assert!(status.success(), "git {args:?}");
        };
        std::fs::create_dir_all(&folder).unwrap();
        git(&folder, &["init", "-q", "-b", "cc/settings-alpha"]);
        git(&folder, &["commit", "-q", "--allow-empty", "-m", "start"]);
        let baseline = crate::git::package::send(&folder, &away, &tmp.path().join("out")).unwrap();
        crate::git::package::install(&away, &tmp.path().join("out")).unwrap();
        git(&away, &["commit", "-q", "--allow-empty", "-m", "away"]);
        git(&folder, &["commit", "-q", "--allow-empty", "-m", "home"]);
        let back = tmp.path().join("back");
        crate::git::package::pack_return(&away, &baseline.tip, &back).unwrap();
        let landing = crate::git::package::land(&baseline, &back).unwrap();
        assert_eq!(landing.branch, "cc/settings-alpha-2");

        let home = Store::open_temp("move-home");
        let sandbox = Store::open_temp("move-sandbox");
        let uid = ended_session(&home);
        home.keep_started_session(&uid, "main", "cc/settings-alpha", "alpha")
            .unwrap();
        let pkg = out(&home, &uid, "m-out");
        home.flip_out(&uid, "m-out").unwrap();
        sandbox.activate("m-out", 1, &pkg).unwrap();
        home.end_move(&uid, "m-out", "moved").unwrap();
        home.claim_move(&uid, "m-home", MoveDirection::Home, "")
            .unwrap();
        sandbox.freeze_here(&uid, "m-home").unwrap();
        let back = sandbox.package_home(&uid, "m-home").unwrap();
        home.flip_home("m-home", &back, Some(&landing)).unwrap();
        assert_eq!(
            home.started_session(&uid).unwrap().unwrap().branch,
            "cc/settings-alpha-2"
        );
    }

    /// **A session goes out and comes home with one running count and one writer (SR4, gate G3).** Out, the sandbox
    /// takes home's events with their numbers and goes on from home's last; home files nothing once its record names
    /// the sandbox. Back, home adds the sandbox's events with their numbers in the write that names home again, and
    /// the sandbox's copy files nothing after its release. Must-fail: the sandbox numbering its events from 1, or home
    /// filing into a moved copy.
    #[test]
    fn a_session_goes_out_and_comes_home_with_one_running_count_and_one_writer() {
        let home = Store::open_temp("move-home");
        let sandbox = Store::open_temp("move-sandbox");
        let uid = ended_session(&home);
        let pkg = out(&home, &uid, "m-out");
        assert_eq!((pkg.after_seq, pkg.last_seq()), (0, 3));
        assert_eq!(home.flip_out(&uid, "m-out").unwrap(), Flip::Done(1));
        sandbox.activate("m-out", 1, &pkg).unwrap();
        sandbox.activate("m-out", 1, &pkg).unwrap();
        home.end_move(&uid, "m-out", "moved").unwrap();
        assert_eq!(
            log(&sandbox, &uid),
            log(&home, &uid),
            "the sandbox holds home's log as it was"
        );
        assert!(
            sandbox.claude_relaunch(&uid).unwrap().is_some(),
            "the sandbox's next message starts its agent"
        );
        assert!(
            say(&home, &uid, "late at home").is_err(),
            "home files nothing into a moved copy"
        );

        say(&sandbox, &uid, "third").unwrap();
        say(&sandbox, &uid, "fourth").unwrap();
        assert_eq!(
            sandbox.max_seq(&uid).unwrap(),
            5,
            "the sandbox numbers on from home's last"
        );

        assert_eq!(
            home.claim_move(&uid, "m-home", MoveDirection::Home, "")
                .unwrap(),
            Claim::Claimed
        );
        assert_eq!(sandbox.freeze_here(&uid, "m-home").unwrap(), 5);
        assert!(
            say(&sandbox, &uid, "while freezing").is_err(),
            "a frozen sandbox files nothing"
        );
        let back = sandbox.package_home(&uid, "m-home").unwrap();
        assert_eq!((back.after_seq, back.last_seq()), (3, 5));
        assert_eq!(
            home.flip_home("m-home", &back, None).unwrap(),
            Flip::Done(2)
        );
        assert_eq!(
            home.flip_home("m-home", &back, None).unwrap(),
            Flip::Done(2),
            "a flip again is the same flip"
        );
        sandbox.release(&uid, "m-home", 2).unwrap();
        home.end_move(&uid, "m-home", "home").unwrap();
        assert!(
            home.claude_relaunch(&uid).unwrap().is_some(),
            "home's next message starts its agent"
        );
        assert!(
            sandbox.claude_relaunch(&uid).unwrap().is_none(),
            "a released copy starts nothing"
        );
        assert_eq!(
            log(&home, &uid),
            log(&sandbox, &uid),
            "home holds the whole log, numbered as written"
        );
        say(&home, &uid, "home again").unwrap();
        assert_eq!(home.max_seq(&uid).unwrap(), 6);
        assert!(
            say(&sandbox, &uid, "late in the sandbox").is_err(),
            "a released copy files nothing"
        );
        let place = home.place(&uid).unwrap().unwrap();
        assert!(
            place.here && place.at == HOME && place.epoch == 2 && place.arrived_seq == 5,
            "{place:?}"
        );
        assert_eq!(home.session_facts(&uid).unwrap().permission_mode, None);
        assert_eq!(
            home.place(&uid).unwrap().unwrap().home_mode.as_deref(),
            Some(r#"{"mode":"acceptEdits","seq":3}"#)
        );
    }

    /// **The write is refused when home's log moved past the point it froze at (attack C4).** An event filed at home
    /// after the freeze leaves home's record naming home, the move failing in words, and nobody writing the sandbox's
    /// copy. Must-fail: without the check, the record names the sandbox and the late event is lost to it.
    #[test]
    fn the_write_is_refused_when_homes_log_moved_past_where_it_froze() {
        let home = Store::open_temp("move-c4");
        let uid = ended_session(&home);
        out(&home, &uid, "m-c4");
        say(&home, &uid, "a late fact at home").unwrap();
        match home.flip_out(&uid, "m-c4").unwrap() {
            Flip::Refused(why) => assert!(why.contains("stays at home"), "{why}"),
            done => panic!("the write went through: {done:?}"),
        }
        let place = home.place(&uid).unwrap().unwrap();
        assert!(place.here && place.epoch == 0, "{place:?}");
        say(&home, &uid, "home goes on").unwrap();
    }

    /// **A copy another place writes refuses every change (SR8, SI6).** It files no event, its next message does not
    /// start it again, and it is neither deleted nor pruned; nor is a session while a move holds it. Must-fail:
    /// without the place in the relaunch's query the moved copy is one to relaunch.
    #[test]
    fn a_moved_copy_files_nothing_and_is_neither_relaunched_deleted_nor_pruned() {
        let home = Store::open_temp("move-sr8");
        let uid = ended_session(&home);
        assert!(
            home.claude_relaunch(&uid).unwrap().is_some(),
            "the premise: an ended run its message relaunches"
        );
        out(&home, &uid, "m-sr8");
        assert!(
            home.claude_relaunch(&uid).unwrap().is_none(),
            "a run a move holds is not relaunched"
        );
        assert_eq!(home.flip_out(&uid, "m-sr8").unwrap(), Flip::Done(1));
        home.end_move(&uid, "m-sr8", "moved").unwrap();
        assert!(
            home.claude_relaunch(&uid).unwrap().is_none(),
            "a moved copy is not relaunched"
        );
        assert!(!home.relaunchable(&uid).unwrap());
        assert!(say(&home, &uid, "anything").is_err());
        assert!(matches!(
            home.delete_exited_session(&uid).unwrap(),
            DeleteOutcome::NotExited { lifecycle } if lifecycle == "moved"
        ));
        assert!(home
            .prune_exited_sessions(&[], true, false)
            .unwrap()
            .iter()
            .all(|gone| gone.session_uid != uid));
        assert!(
            !home.account_in_use("any").unwrap(),
            "an ended moved copy holds no account"
        );
    }

    /// **A move is claimed once (SR5).** A second move of the session is refused while one holds it; the same claim
    /// again is the same claim; once over, the claim says so and claims nothing.
    #[test]
    fn a_move_is_claimed_once() {
        let home = Store::open_temp("move-claim");
        let uid = ended_session(&home);
        assert_eq!(
            home.claim_move(&uid, "m-a", MoveDirection::Out, "E2B")
                .unwrap(),
            Claim::Claimed
        );
        assert_eq!(
            home.claim_move(&uid, "m-b", MoveDirection::Out, "Vercel")
                .unwrap(),
            Claim::Busy
        );
        assert_eq!(
            home.claim_move(&uid, "m-a", MoveDirection::Out, "E2B")
                .unwrap(),
            Claim::Claimed
        );
        assert!(matches!(
            home.claim_move(&uid, "m-c", MoveDirection::Home, "")
                .unwrap(),
            Claim::Busy
        ));
        home.end_move(&uid, "m-a", "cancelled").unwrap();
        assert_eq!(
            home.claim_move(&uid, "m-a", MoveDirection::Out, "E2B")
                .unwrap(),
            Claim::Over
        );
        assert!(matches!(
            home.claim_move(&uid, "m-d", MoveDirection::Home, "")
                .unwrap(),
            Claim::Refused(_)
        ));
    }

    /// **A session that begins in a sandbox is recorded at home first (S1-a).** Its row is there, ended, with nothing
    /// in its log, before anything is sent; it comes home with the sandbox's whole log, its name home's.
    #[test]
    fn a_session_begun_in_a_sandbox_is_recorded_at_home_first() {
        let home = Store::open_temp("move-s1-home");
        let sandbox = Store::open_temp("move-s1-sandbox");
        let uid = protocol::uid::new().unwrap();
        let now = protocol::time::now_rfc3339();
        let row = SessionRow {
            session_uid: uid.clone(),
            session_id: uid.clone(),
            cwd: "/tmp/project".into(),
            claude_session_id: None,
            transcript_path: None,
            lifecycle: Lifecycle::Exited,
            created_at: now.clone(),
            updated_at: now.clone(),
            agent: AgentKind::Claude,
            codex_thread_id: None,
        };
        home.begin_in_sandbox(&row, None, "m-s1", "Daytona", Some("{}"), None)
            .unwrap();
        home.begin_in_sandbox(&row, None, "m-s1", "Daytona", Some("{}"), None)
            .unwrap();
        assert!(home.begun_for(&uid, "m-s1").unwrap());
        assert!(home.get_session(&uid).unwrap().is_some() && home.max_seq(&uid).unwrap() == 0);
        home.freeze_out(&uid, "m-s1", None).unwrap();
        let pkg = super::Package {
            registrations: Vec::new(),
            session_uid: uid.clone(),
            at: "Daytona".into(),
            session: None,
            rows: Default::default(),
            after_seq: 0,
            events: Vec::new(),
            files: Vec::new(),
        };
        assert_eq!(home.flip_out(&uid, "m-s1").unwrap(), Flip::Done(1));
        sandbox.activate("m-s1", 1, &pkg).unwrap();
        home.end_move(&uid, "m-s1", "moved").unwrap();
        assert!(
            home.begun_for(&uid, "m-s1").unwrap() && !home.begun_for(&uid, "m-s1-home").unwrap()
        );
        let mut there = row.clone();
        there.session_id = "cc-1".into();
        there.claude_session_id = Some("claude-s1".into());
        sandbox
            .begin_run(&there, "r-sandbox", Some(r#"{"type":"start"}"#), None)
            .unwrap();
        say(&sandbox, &uid, "begun here").unwrap();
        home.claim_move(&uid, "m-s1-home", MoveDirection::Home, "")
            .unwrap();
        sandbox.freeze_here(&uid, "m-s1-home").unwrap();
        let back = sandbox.package_home(&uid, "m-s1-home").unwrap();
        assert_eq!(
            home.flip_home("m-s1-home", &back, None).unwrap(),
            Flip::Done(2)
        );
        let kept = home.get_session(&uid).unwrap().unwrap();
        assert_eq!(kept.session_id, uid, "its name is home's");
        assert_eq!(
            kept.claude_session_id.as_deref(),
            Some("claude-s1"),
            "its agent's session came home"
        );
        assert_eq!(log(&home, &uid), log(&sandbox, &uid));
    }

    /// **A cancel is one write that loses to a flip already made (review F2).** Cancelled before the flip, the flip
    /// is refused; after the flip, the cancel changes nothing and the session is where the flip put it. Must-fail: an
    /// end that does not look at the flip records a cancelled move while home's record names the sandbox.
    #[test]
    fn a_cancel_loses_to_a_flip_already_made() {
        let home = Store::open_temp("move-cancel");
        let uid = ended_session(&home);
        out(&home, &uid, "m-flipped");
        assert_eq!(home.flip_out(&uid, "m-flipped").unwrap(), Flip::Done(1));
        assert!(
            !home.cancel_move(&uid, "m-flipped").unwrap(),
            "too late: the record names the sandbox"
        );
        let place = home.place(&uid).unwrap().unwrap();
        assert!(
            !place.here && place.move_id.as_deref() == Some("m-flipped"),
            "{place:?}"
        );

        let other = ended_session(&home);
        out(&home, &other, "m-cancelled");
        assert!(home.cancel_move(&other, "m-cancelled").unwrap());
        assert!(
            home.flip_out(&other, "m-cancelled").is_err(),
            "a cancelled move flips nothing"
        );
        let place = home.place(&other).unwrap().unwrap();
        assert!(
            place.here
                && place.move_id.is_none()
                && place.last_stage.as_deref() == Some("cancelled"),
            "{place:?}"
        );
    }

    /// **A sandbox frozen for a move home that was given up is taken over by the next one (review F1).** The next move
    /// home freezes it at the same point under its own id, and home takes the session. Must-fail: a sandbox that
    /// answers only the move it froze for stays frozen with nobody writing.
    #[test]
    fn a_sandbox_frozen_for_an_abandoned_move_home_goes_home_with_the_next() {
        let home = Store::open_temp("move-abandoned-home");
        let sandbox = Store::open_temp("move-abandoned-sandbox");
        let uid = ended_session(&home);
        let pkg = out(&home, &uid, "m-out");
        home.flip_out(&uid, "m-out").unwrap();
        sandbox.activate("m-out", 1, &pkg).unwrap();
        home.end_move(&uid, "m-out", "moved").unwrap();
        say(&sandbox, &uid, "there").unwrap();
        assert_eq!(
            home.claim_move(&uid, "m-home-1", MoveDirection::Home, "")
                .unwrap(),
            Claim::Claimed
        );
        assert_eq!(sandbox.freeze_here(&uid, "m-home-1").unwrap(), 4);
        assert!(home.cancel_move(&uid, "m-home-1").unwrap());
        assert_eq!(
            home.claim_move(&uid, "m-home-2", MoveDirection::Home, "")
                .unwrap(),
            Claim::Claimed
        );
        assert_eq!(sandbox.freeze_here(&uid, "m-home-2").unwrap(), 4);
        let back = sandbox.package_home(&uid, "m-home-2").unwrap();
        assert_eq!(
            home.flip_home("m-home-2", &back, None).unwrap(),
            Flip::Done(2)
        );
        sandbox.release(&uid, "m-home-2", 2).unwrap();
        assert_eq!(log(&home, &uid), log(&sandbox, &uid));
    }

    /// **A Codex session that began in a sandbox starts again at home (S1).** Home's record of it never had an
    /// app-server; the return brings the one that last ran it, which Codex's next start at home needs as the run it
    /// relaunches. Must-fail: with only the start line coming home, home's next message has no run to relaunch.
    #[test]
    fn a_codex_session_begun_in_a_sandbox_starts_again_at_home() {
        let home = Store::open_temp("move-s1-codex-home");
        let sandbox = Store::open_temp("move-s1-codex-sandbox");
        let uid = protocol::uid::new().unwrap();
        let now = protocol::time::now_rfc3339();
        let mut row = SessionRow {
            session_uid: uid.clone(),
            session_id: uid.clone(),
            cwd: "/tmp/project".into(),
            claude_session_id: None,
            transcript_path: None,
            lifecycle: Lifecycle::Exited,
            created_at: now.clone(),
            updated_at: now,
            agent: AgentKind::Codex,
            codex_thread_id: None,
        };
        home.begin_in_sandbox(&row, None, "m-s1", "E2B", Some("{}"), None)
            .unwrap();
        home.freeze_out(&uid, "m-s1", None).unwrap();
        home.flip_out(&uid, "m-s1").unwrap();
        let begun = super::Package {
            registrations: Vec::new(),
            session_uid: uid.clone(),
            at: "E2B".into(),
            session: None,
            rows: Default::default(),
            after_seq: 0,
            events: Vec::new(),
            files: Vec::new(),
        };
        sandbox.activate("m-s1", 1, &begun).unwrap();
        home.end_move(&uid, "m-s1", "moved").unwrap();
        row.lifecycle = Lifecycle::Starting;
        sandbox
            .begin_run(&row, "r-there", Some(r#"{"type":"start"}"#), None)
            .unwrap();
        let host = protocol::proc_identity::current_identity().unwrap();
        sandbox.record_host(&uid, &host, None).unwrap();
        assert!(sandbox
            .record_hosted_thread(&uid, "019b0000-0000-7000-8000-00000000abcd")
            .unwrap());
        sandbox.set_lifecycle(&uid, Lifecycle::Live).unwrap();
        say(&sandbox, &uid, "begun there").unwrap();
        sandbox
            .append_event(&PendingEvent::new(
                &SessionKey::new(&uid, &uid),
                EventKind::SessionEnd,
                json!({"exit_code": null, "reason": crate::claude_host::PROCESS_ENDED}),
                Source::Daemon,
            ))
            .unwrap();
        sandbox.set_lifecycle(&uid, Lifecycle::Exited).unwrap();
        assert!(
            sandbox.relaunchable(&uid).unwrap(),
            "the premise: the sandbox's next message relaunches it"
        );
        home.claim_move(&uid, "m-home", MoveDirection::Home, "")
            .unwrap();
        sandbox.freeze_here(&uid, "m-home").unwrap();
        let back = sandbox.package_home(&uid, "m-home").unwrap();
        assert_eq!(
            home.flip_home("m-home", &back, None).unwrap(),
            Flip::Done(2)
        );
        home.end_move(&uid, "m-home", "home").unwrap();
        assert!(
            home.relaunchable(&uid).unwrap(),
            "home's next message relaunches it"
        );
    }
}
