//! The relay's state: which installations exist, which tokens they own, and
//! nothing that could be used to reach one.
//!
//! **No column here holds a raw device token or a raw bearer.** Both arrive on
//! every request and both are hashed before anything is written, so a copy of
//! this file — a backup, a disk snapshot, a stolen volume — is a record of who
//! exists and not a means of pushing to them.
//!
//! Migrations are an ordered list applied inside one transaction, and the list
//! is append-only. Editing an entry that has already run changes the schema of
//! a fresh database and not of the deployed one, which is the failure that ends
//! with two production shapes and one set of queries.

use std::path::Path;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::{Context, Result};
use rusqlite::{Connection, OpenFlags, OptionalExtension, Transaction, TransactionBehavior};

use crate::api::Relay;
use crate::ratelimit::Limiter;

/// Every schema change this relay has ever made, in order.
///
/// The index of an entry is its version, so entries are appended and never
/// rewritten or reordered.
const MIGRATIONS: &[&str] = &[
    // One attested app installation: the App Attest public key it proved, the
    // receipt Apple issued for it, and the assertion counter that makes a
    // replayed assertion visible.
    //
    // `key_id_hash` rather than the key id itself: the id is not secret, but it
    // is a stable per-installation identifier and there is no query that needs
    // to read it back — only to recognise it.
    //
    // `counter_trusted` because a restored backup's counters describe a moment
    // that has passed. A restore marks them untrusted rather than deleting the
    // installation, so the next successful assertion re-establishes the value
    // instead of forcing every phone through a fresh attestation.
    "CREATE TABLE installations (
         id                 INTEGER PRIMARY KEY,
         key_id_hash        TEXT NOT NULL UNIQUE,
         public_key         BLOB NOT NULL,
         receipt            BLOB,
         attest_environment TEXT NOT NULL,
         counter            INTEGER NOT NULL,
         counter_trusted    INTEGER NOT NULL,
         bundle_version     TEXT,
         validation_category INTEGER,
         created_ms         INTEGER NOT NULL,
         updated_ms         INTEGER NOT NULL
     )",
    // One `(token, environment)` a bearer may push to.
    //
    // `generation` is what a database restore invalidates: every bearer records
    // the generation it was minted under, and raising the floor held outside
    // this file refuses all of them at once. Without it, restoring a snapshot
    // taken before a revocation brings the revoked bearer back to life.
    "CREATE TABLE bindings (
         id              INTEGER PRIMARY KEY,
         installation_id INTEGER NOT NULL REFERENCES installations(id),
         token_hash      TEXT NOT NULL,
         environment     TEXT NOT NULL,
         bearer_hash     TEXT NOT NULL UNIQUE,
         generation      INTEGER NOT NULL,
         status          TEXT NOT NULL,
         terminal_reason TEXT,
         created_ms      INTEGER NOT NULL,
         updated_ms      INTEGER NOT NULL
     )",
    // **At most one live bearer per token, enforced by the database.**
    //
    // Enrollment replacing a credential is two statements — revoke the old row,
    // insert the new one — and a partial index is what makes the pair atomic in
    // the sense that matters: an interleaving that left both active cannot
    // commit. Checked in application code instead, two concurrent enrollments
    // for one phone would both read "none active" and both insert.
    //
    // Partial, so the revoked rows the retention policy keeps for thirty days
    // do not collide with anything.
    "CREATE UNIQUE INDEX bindings_one_active_per_token
         ON bindings (token_hash) WHERE status = 'active'",
    // Outstanding enrollment challenges. The hash rather than the challenge for
    // the same reason as everything else here: a leaked table must not let
    // anyone answer a challenge they were not issued.
    "CREATE TABLE challenges (
         id             INTEGER PRIMARY KEY,
         challenge_hash TEXT NOT NULL UNIQUE,
         issued_ms      INTEGER NOT NULL,
         expires_ms     INTEGER NOT NULL,
         consumed_ms    INTEGER
     )",
    // Abuse counters, keyed by an opaque string the caller derives. Nothing
    // here is joinable to a binding or an address by anyone reading the file.
    "CREATE TABLE rate_buckets (
         bucket_key    TEXT PRIMARY KEY,
         day_start_ms  INTEGER NOT NULL,
         day_count     INTEGER NOT NULL
     )",
    // The three lookups that are not already an index.
    //
    // A lifecycle operation retires everything one installation still holds, a
    // challenge is issued far more often than it is spent and the expired ones
    // are swept on that path, and every rotated address bucket has to be found
    // by the day it belonged to. Each of those is a full scan otherwise, and the
    // last two are scans of the tables that grow fastest.
    "CREATE INDEX bindings_by_installation ON bindings (installation_id);
     CREATE INDEX challenges_by_expiry ON challenges (expires_ms);
     CREATE INDEX rate_buckets_by_day ON rate_buckets (day_start_ms)",
    // Covering/partial indexes eliminating full table scans on terminal pruning
    // and APNs 410 unregistered token checks.
    "CREATE INDEX bindings_terminal_by_updated
         ON bindings (updated_ms) WHERE status <> 'active';
     CREATE INDEX bindings_unregistered_by_token
         ON bindings (token_hash) WHERE terminal_reason = 'unregistered';
     CREATE INDEX installations_by_updated
         ON installations (updated_ms)",
];

/// How long a revoked binding is kept before it is deleted.
///
/// Thirty days, which is the retention the privacy statement publishes. What
/// the row is worth for those thirty days is an answer to "why did this phone
/// stop receiving pushes"; after them it is a record of who existed and nothing
/// anyone needs.
pub const REVOKED_RETENTION_MS: i64 = 30 * 24 * 60 * 60 * 1_000;

/// What one sweep removed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Pruned {
    pub bindings: usize,
    pub installations: usize,
}

/// Delete every terminal record whose thirty days are up.
///
/// Called from two places, and both are needed. The credential-issuing path
/// keeps the common case immediate — on a relay phones are enrolling against,
/// a row leaves within one enrollment of its deadline for the price of two
/// statements somebody was already paying for. [`spawn_sweeps`] is what makes
/// thirty days a maximum rather than "thirty days, then until the next
/// enrollment", which on a weekend or an incident with enrollment switched off
/// is indefinite.
///
/// Measured from `updated_ms`, which is when the row became terminal — a
/// binding revoked today is kept for thirty days from today and not from the
/// day it was created.
///
/// **An installation outlives its last binding by the same thirty days and no
/// longer.** Nothing in the relay references an installation that holds no
/// binding: its public key can authorise nothing, its counter measures nothing,
/// and the retention schedule promises the App Attest record is kept until
/// lifecycle termination rather than forever. The timestamp is part of the rule
/// and not merely of the binding's, because an enrollment writes the
/// installation row before the binding it is about to issue — an orphan test
/// without one would delete the row the very statement after it was inserted.
pub fn prune_terminal_records(conn: &Connection, now_ms: i64) -> rusqlite::Result<Pruned> {
    let cutoff = now_ms - REVOKED_RETENTION_MS;
    let bindings = {
        let mut stmt = conn
            .prepare_cached("DELETE FROM bindings WHERE status <> 'active' AND updated_ms <= ?1")?;
        stmt.execute([cutoff])?
    };
    let installations = {
        let mut stmt = conn.prepare_cached(
            "DELETE FROM installations
             WHERE updated_ms <= ?1
               AND NOT EXISTS (SELECT 1 FROM bindings WHERE bindings.installation_id = installations.id)",
        )?;
        stmt.execute([cutoff])?
    };
    Ok(Pruned {
        bindings,
        installations,
    })
}

/// How often the retention rules are applied with no traffic to apply them.
///
/// **Sized to the tightest promise.** A row can outlive its deadline by at most
/// one interval, and the shortest deadline the relay publishes is the
/// challenge table's ten minutes — so a minute keeps every published maximum
/// accurate to a minute, which is the resolution a retention statement is worth.
/// Three indexed deletes against small tables is not work worth spacing out
/// further, and it is the same interval the request path already sweeps rate
/// buckets on.
const SWEEP_INTERVAL: Duration = Duration::from_secs(60);

/// What one pass over every retention rule removed.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Swept {
    pub challenges: usize,
    pub bindings: usize,
    pub installations: usize,
    pub rate_buckets: usize,
}

impl Swept {
    fn is_empty(self) -> bool {
        self == Swept::default()
    }
}

/// Apply every retention rule once, against the clock the caller names.
///
/// One function rather than three call sites so that "what the relay keeps" is
/// a single list somebody can read, and so that a rule added to the schedule
/// without being added here is a rule that is visibly missing.
pub fn sweep(conn: &Connection, limiter: &Limiter, now_ms: i64) -> Result<Swept> {
    let tx = Transaction::new_unchecked(conn, TransactionBehavior::Immediate)
        .context("beginning retention sweep transaction")?;
    let challenges = crate::challenge::prune(&tx, now_ms)?;
    let Pruned {
        bindings,
        installations,
    } = prune_terminal_records(&tx, now_ms).context("pruning terminal binding records")?;
    let rate_buckets = limiter.sweep(&tx, now_ms)?;
    tx.commit().context("committing retention sweep")?;
    Ok(Swept {
        challenges,
        bindings,
        installations,
        rate_buckets,
    })
}

/// Run [`sweep`] now, and every [`SWEEP_INTERVAL`] for as long as the process
/// lives.
///
/// **Every other sweep in the relay is a side effect of somebody else's
/// request**, and traffic is the one thing a published retention maximum
/// cannot be conditional on. A weekend, an incident with enrollment switched
/// off, a fleet that has stopped pushing: under any of them the ten minutes,
/// the thirty days and the day quietly become "until the next caller", which is
/// unbounded growth and a privacy statement that is no longer true. This is
/// what makes each of them a maximum. The opportunistic calls stay where they
/// are — one statement each, on paths that were already writing — because they
/// are what keeps the ordinary case immediate rather than up to a minute late.
///
/// The first tick is immediate, so a relay that has just been restored or
/// redeployed does not serve its first minute holding state its own schedule
/// says it deleted.
///
/// **`spawn_blocking` and the shared connection, as the backup job does it.**
/// The sweep is disk work behind the one mutex every request contends for; on a
/// runtime worker it would stall every request the process is serving for as
/// long as SQLite takes.
pub fn spawn_sweeps(relay: &Relay) {
    tokio::spawn(sweeps_gated(
        Arc::clone(&relay.db),
        Some(Arc::clone(&relay.writer_gate)),
        Arc::clone(&relay.limiter),
        SWEEP_INTERVAL,
    ));
}

#[cfg(test)]
async fn sweeps(db: Arc<Mutex<Connection>>, limiter: Arc<Limiter>, period: Duration) {
    sweeps_gated(db, None, limiter, period).await;
}

/// The loop itself, given the state it works on and the period it works at
/// rather than reaching for either — so it can be driven at a speed a test can
/// wait through, against a database with no relay listening behind it.
///
/// **A failed pass is logged and the loop continues.** The failures this can
/// meet — a full disk, a database that has gone read-only — are conditions that
/// end, and a task that returned on the first of them would leave a relay whose
/// retention silently stopped being enforced with nothing to say so. The next
/// tick tries again.
async fn sweeps_gated(
    db: Arc<Mutex<Connection>>,
    writer_gate: Option<Arc<tokio::sync::Semaphore>>,
    limiter: Arc<Limiter>,
    period: Duration,
) {
    let mut ticker = tokio::time::interval(period);
    loop {
        ticker.tick().await;
        let permit = match writer_gate.as_ref() {
            Some(gate) => Some(
                Arc::clone(gate)
                    .acquire_owned()
                    .await
                    .expect("writer_gate semaphore closed"),
            ),
            None => None,
        };
        let db = Arc::clone(&db);
        let limiter = Arc::clone(&limiter);
        let now = crate::enroll::now_ms();
        let done = tokio::task::spawn_blocking(move || {
            let _permit = permit;
            let conn = db.lock().unwrap_or_else(|e| e.into_inner());
            sweep(&conn, &limiter, now)
        })
        .await;
        match done {
            // Silent when there was nothing to remove, which is most minutes:
            // a line a minute saying "nothing" is a line nobody reads, and the
            // ones that say what left are the ones worth finding.
            Ok(Ok(swept)) if swept.is_empty() => {}
            Ok(Ok(swept)) => tracing::info!(
                challenges = swept.challenges,
                bindings = swept.bindings,
                installations = swept.installations,
                rate_buckets = swept.rate_buckets,
                "retention sweep"
            ),
            Ok(Err(e)) => tracing::error!(error = %format!("{e:#}"), "the retention sweep failed"),
            Err(e) => tracing::error!(error = %e, "the retention sweep did not finish"),
        }
    }
}

/// How long a statement waits for a writer before giving up.
///
/// SQLite's default is zero: a second connection meeting a held write lock
/// returns `SQLITE_BUSY` immediately rather than waiting the few milliseconds
/// the writer needs. Under WAL that is the difference between a checkpoint
/// being invisible and a checkpoint being an error the caller sees.
const BUSY_TIMEOUT_MS: u32 = 5_000;

/// Short busy timeout for inline WAL pool readers so a transient WAL recovery
/// stall cannot park a runtime worker thread for seconds.
const READER_BUSY_TIMEOUT_MS: u32 = 250;

/// Small pool of read-only WAL connections so concurrent reads (`/v1/credential/status`,
/// `/v1/push` auth, `/readyz`, challenge/installation prechecks) never serialize behind
/// `PRAGMA synchronous = FULL` commits on the single writer connection.
///
/// Each connection is capped at `cache_size = -128` (128 KiB max) to keep peak `VmHWM`
/// tightly bounded.
pub(crate) struct ReaderPool {
    conns: Vec<Mutex<Connection>>,
    next: AtomicUsize,
}

impl ReaderPool {
    fn pool_size() -> usize {
        std::thread::available_parallelism().map_or(2, |n| n.get().clamp(2, 4))
    }

    /// Open a read-only pool matching the exact file backing `writer`, or return `None`
    /// for in-memory / non-WAL databases (preserving `:memory:` test fixtures and
    /// restored-file databases whose path differs from `config.db_path`).
    pub(crate) fn try_open_for(writer: &Connection) -> Option<Self> {
        let path_str = writer.path()?;
        if path_str.is_empty() {
            return None;
        }
        let mode: String = writer
            .query_row("PRAGMA journal_mode", [], |r| r.get(0))
            .ok()?;
        if !mode.eq_ignore_ascii_case("wal") {
            return None;
        }
        let path = Path::new(path_str);
        let size = Self::pool_size();
        let mut conns = Vec::with_capacity(size);
        for _ in 0..size {
            match open_reader_with_timeout(path, READER_BUSY_TIMEOUT_MS) {
                Ok(conn) => conns.push(Mutex::new(conn)),
                Err(_) => return None,
            }
        }
        Some(Self {
            conns,
            next: AtomicUsize::new(0),
        })
    }

    pub(crate) fn with_conn<F, R>(&self, f: F) -> R
    where
        F: FnOnce(&Connection) -> R,
    {
        let start = self.next.fetch_add(1, Ordering::Relaxed) % self.conns.len();
        for offset in 0..self.conns.len() {
            let idx = (start + offset) % self.conns.len();
            if let Ok(guard) = self.conns[idx].try_lock() {
                return f(&guard);
            }
        }
        let guard = self.conns[start]
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        f(&guard)
    }
}

pub(crate) fn open_reader(path: &Path) -> Result<Connection> {
    open_reader_with_timeout(path, BUSY_TIMEOUT_MS)
}

fn open_reader_with_timeout(path: &Path, busy_timeout_ms: u32) -> Result<Connection> {
    let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
    let conn = Connection::open_with_flags(path, flags)
        .with_context(|| format!("opening read-only relay database at {}", path.display()))?;
    conn.execute_batch(
        "PRAGMA query_only = ON; PRAGMA cache_size = -128; PRAGMA temp_store = MEMORY;",
    )
    .context("configuring read-only relay connection")?;
    conn.busy_timeout(Duration::from_millis(u64::from(busy_timeout_ms)))
        .context("setting reader busy timeout")?;
    conn.set_prepared_statement_cache_capacity(16);
    Ok(conn)
}

/// Open the database at `path`, applying any migrations it has not seen.
pub fn open(path: &std::path::Path) -> Result<Connection> {
    let mut conn = Connection::open(path)
        .with_context(|| format!("opening the relay database at {}", path.display()))?;
    prepare(&conn)?;
    migrate(&mut conn)?;
    Ok(conn)
}

/// The same database with no file behind it.
#[cfg(test)]
pub fn open_in_memory() -> Result<Connection> {
    let mut conn = Connection::open_in_memory().context("opening an in-memory relay database")?;
    prepare(&conn)?;
    migrate(&mut conn)?;
    Ok(conn)
}

fn prepare(conn: &Connection) -> Result<()> {
    // WAL so a reader never blocks the writer. The pragma answers with the
    // mode it settled on, which is why it is a query rather than an execute —
    // and an in-memory database answers `memory`, which is correct for it.
    conn.query_row("PRAGMA journal_mode = WAL", [], |row| {
        row.get::<_, String>(0)
    })
    .context("setting the journal mode")?;
    // Off by default in SQLite, so `bindings.installation_id` would reference
    // nothing and a deleted installation would leave bindings pointing at a row
    // that is gone.
    conn.execute_batch("PRAGMA foreign_keys = ON; PRAGMA cache_size = -512;")
        .context("enabling foreign keys")?;
    conn.busy_timeout(std::time::Duration::from_millis(u64::from(BUSY_TIMEOUT_MS)))
        .context("setting the busy timeout")?;
    conn.set_prepared_statement_cache_capacity(24);
    Ok(())
}

/// Pure read-only schema version check for `/readyz` (no DDL; fails closed when
/// `schema_version` is missing, empty, or zero).
pub(crate) fn read_schema_version(conn: &Connection) -> Result<u32> {
    let mut stmt = conn
        .prepare_cached("SELECT version FROM schema_version WHERE id = 1")
        .context("preparing schema version read")?;
    let version: u32 = stmt
        .query_row([], |r| r.get(0))
        .context("reading the schema version")?;
    if version == 0 {
        anyhow::bail!("database schema version is 0");
    }
    Ok(version)
}

/// The schema version this database is at: the number of migrations applied.
pub fn schema_version(conn: &Connection) -> Result<u32> {
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS schema_version (
             id      INTEGER PRIMARY KEY CHECK (id = 1),
             version INTEGER NOT NULL
         )",
    )
    .context("creating the schema version table")?;
    let version: Option<u32> = conn
        .query_row("SELECT version FROM schema_version WHERE id = 1", [], |r| {
            r.get(0)
        })
        .optional()
        .context("reading the schema version")?;
    Ok(version.unwrap_or(0))
}

/// Apply every migration this database has not seen, in one transaction.
///
/// One transaction for the whole run rather than one each: a process killed
/// halfway through a multi-statement upgrade would otherwise leave a schema
/// that is at no version at all, and the next start would try to apply a
/// migration to a table it had already created.
fn migrate(conn: &mut Connection) -> Result<()> {
    let applied = schema_version(conn)? as usize;
    if applied >= MIGRATIONS.len() {
        return Ok(());
    }
    let tx = conn.transaction().context("beginning the migration")?;
    for (index, statement) in MIGRATIONS.iter().enumerate().skip(applied) {
        tx.execute_batch(statement)
            .with_context(|| format!("applying schema migration {}", index + 1))?;
    }
    tx.execute(
        "INSERT INTO schema_version (id, version) VALUES (1, ?1)
         ON CONFLICT (id) DO UPDATE SET version = excluded.version",
        [MIGRATIONS.len() as i64],
    )
    .context("recording the schema version")?;
    tx.commit().context("committing the migration")?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn installation(conn: &Connection) -> i64 {
        keyed_installation(conn, "0f0e0d0c")
    }

    fn keyed_installation(conn: &Connection, key_id_hash: &str) -> i64 {
        conn.execute(
            "INSERT INTO installations
                (key_id_hash, public_key, receipt, attest_environment, counter,
                 counter_trusted, bundle_version, validation_category, created_ms, updated_ms)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
            rusqlite::params![
                key_id_hash,
                vec![1u8, 2, 3],
                Option::<Vec<u8>>::None,
                "development",
                0i64,
                1i64,
                "1.2.3",
                0i64,
                1_700_000_000_000i64,
                1_700_000_000_000i64,
            ],
        )
        .unwrap();
        conn.last_insert_rowid()
    }

    fn bind(
        conn: &Connection,
        installation_id: i64,
        token_hash: &str,
        bearer_hash: &str,
    ) -> rusqlite::Result<usize> {
        conn.execute(
            "INSERT INTO bindings
                (installation_id, token_hash, environment, bearer_hash, generation,
                 status, terminal_reason, created_ms, updated_ms)
             VALUES (?1, ?2, 'production', ?3, 1, 'active', NULL, ?4, ?4)",
            rusqlite::params![
                installation_id,
                token_hash,
                bearer_hash,
                1_700_000_000_000i64
            ],
        )
    }

    #[test]
    fn a_fresh_database_reaches_the_current_version_and_stays_there() {
        let conn = open_in_memory().unwrap();
        assert_eq!(schema_version(&conn).unwrap() as usize, MIGRATIONS.len());

        // Re-running is what every restart does.
        let mut conn = conn;
        migrate(&mut conn).unwrap();
        migrate(&mut conn).unwrap();
        assert_eq!(schema_version(&conn).unwrap() as usize, MIGRATIONS.len());

        let tables: Vec<String> = conn
            .prepare("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name")
            .unwrap()
            .query_map([], |r| r.get(0))
            .unwrap()
            .collect::<rusqlite::Result<_>>()
            .unwrap();
        for expected in [
            "bindings",
            "challenges",
            "installations",
            "rate_buckets",
            "schema_version",
        ] {
            assert!(tables.contains(&expected.to_string()), "{tables:?}");
        }
    }

    /// **Two live bearers for one phone is the failure this index exists for.**
    /// The second one would keep working after the first was revoked.
    #[test]
    fn one_token_cannot_hold_two_active_bindings_but_may_be_rebound_after_a_revocation() {
        let conn = open_in_memory().unwrap();
        let id = installation(&conn);

        bind(&conn, id, "token-hash", "bearer-one").expect("the first binding");
        let clash = bind(&conn, id, "token-hash", "bearer-two")
            .expect_err("a second active binding for the same token");
        assert!(clash.to_string().contains("UNIQUE"), "{clash}");

        conn.execute(
            "UPDATE bindings SET status = 'revoked', terminal_reason = 'rotated' WHERE bearer_hash = 'bearer-one'",
            [],
        )
        .unwrap();
        bind(&conn, id, "token-hash", "bearer-two").expect("a replacement after revocation");

        let active: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM bindings WHERE token_hash = 'token-hash' AND status = 'active'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(active, 1);
    }

    #[test]
    fn an_installation_and_its_binding_survive_a_round_trip() {
        let conn = open_in_memory().unwrap();
        let id = installation(&conn);
        bind(&conn, id, "token-hash", "bearer-one").unwrap();

        let (key_id_hash, environment, counter, trusted): (String, String, i64, i64) = conn
            .query_row(
                "SELECT key_id_hash, attest_environment, counter, counter_trusted
                 FROM installations WHERE id = ?1",
                [id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .unwrap();
        assert_eq!(key_id_hash, "0f0e0d0c");
        assert_eq!(environment, "development");
        assert_eq!(counter, 0);
        assert_eq!(trusted, 1);

        let (token_hash, status, generation, owner): (String, String, i64, i64) = conn
            .query_row(
                "SELECT token_hash, status, generation, installation_id
                 FROM bindings WHERE bearer_hash = 'bearer-one'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .unwrap();
        assert_eq!(token_hash, "token-hash");
        assert_eq!(status, "active");
        assert_eq!(generation, 1);
        assert_eq!(owner, id);
    }

    /// **The retention promise is about the file**, so it is asserted about the
    /// file: a binding revoked yesterday is still there and one revoked a month
    /// ago is not — and the installation nothing references any longer goes with
    /// it, because a public key and a receipt nobody can authorise anything with
    /// are exactly what the schedule promises not to keep.
    #[test]
    fn a_revoked_binding_lives_thirty_days_and_takes_its_last_installation_with_it() {
        let conn = open_in_memory().unwrap();
        let id = installation(&conn);
        let lone = keyed_installation(&conn, "0a0b0c0d");
        let revoked_ms = 1_700_000_000_000i64;

        bind(&conn, id, "token-one", "bearer-one").unwrap();
        bind(&conn, id, "token-two", "bearer-two").unwrap();
        bind(&conn, lone, "token-three", "bearer-three").unwrap();
        conn.execute(
            "UPDATE bindings SET status = 'revoked', terminal_reason = 'rotated', updated_ms = ?1
             WHERE bearer_hash IN ('bearer-one', 'bearer-three')",
            [revoked_ms],
        )
        .unwrap();

        let survivors = |conn: &Connection| -> Vec<String> {
            conn.prepare("SELECT bearer_hash FROM bindings ORDER BY id")
                .unwrap()
                .query_map([], |r| r.get(0))
                .unwrap()
                .collect::<rusqlite::Result<_>>()
                .unwrap()
        };
        let installations = |conn: &Connection| -> Vec<String> {
            conn.prepare("SELECT key_id_hash FROM installations ORDER BY id")
                .unwrap()
                .query_map([], |r| r.get(0))
                .unwrap()
                .collect::<rusqlite::Result<_>>()
                .unwrap()
        };

        assert_eq!(
            prune_terminal_records(&conn, revoked_ms + REVOKED_RETENTION_MS - 1).unwrap(),
            Pruned {
                bindings: 0,
                installations: 0
            }
        );
        assert_eq!(
            survivors(&conn),
            ["bearer-one", "bearer-two", "bearer-three"]
        );
        assert_eq!(installations(&conn), ["0f0e0d0c", "0a0b0c0d"]);

        assert_eq!(
            prune_terminal_records(&conn, revoked_ms + REVOKED_RETENTION_MS).unwrap(),
            Pruned {
                bindings: 2,
                installations: 1
            }
        );
        // The active row is untouched however long it has been there: it is
        // retained until an explicit lifecycle termination and not before — and
        // so is the installation that still holds it.
        assert_eq!(survivors(&conn), ["bearer-two"]);
        assert_eq!(installations(&conn), ["0f0e0d0c"]);
        assert_eq!(
            prune_terminal_records(&conn, revoked_ms + REVOKED_RETENTION_MS * 12).unwrap(),
            Pruned {
                bindings: 0,
                installations: 0
            }
        );
        assert_eq!(survivors(&conn), ["bearer-two"]);
        assert_eq!(installations(&conn), ["0f0e0d0c"]);
    }

    /// **An installation is never deleted out from under a binding it still
    /// holds**, and never within its thirty days — the sweep runs where an
    /// enrollment writes the installation row a statement before its first
    /// binding, and a rule without the timestamp would delete that row.
    #[test]
    fn an_installation_written_this_moment_survives_a_sweep_that_finds_no_binding() {
        let conn = open_in_memory().unwrap();
        let now = 1_700_000_000_000i64;
        let id = keyed_installation(&conn, "0f0e0d0c");
        conn.execute("UPDATE installations SET updated_ms = ?1", [now])
            .unwrap();

        assert_eq!(
            prune_terminal_records(&conn, now).unwrap(),
            Pruned {
                bindings: 0,
                installations: 0
            }
        );
        bind(&conn, id, "token-one", "bearer-one").expect("the row it was written for");
    }

    /// A binding for an installation that does not exist is a row nothing can
    /// ever authorise, and it is refused rather than written.
    #[test]
    fn a_binding_cannot_point_at_an_installation_that_is_not_there() {
        let conn = open_in_memory().unwrap();
        let orphan = bind(&conn, 4242, "token-hash", "bearer-one")
            .expect_err("a foreign key that references nothing");
        assert!(orphan.to_string().contains("FOREIGN KEY"), "{orphan}");
    }

    /// The file on disk is the thing an attacker would read, so the assertion
    /// is about its bytes rather than about the code that wrote them.
    #[test]
    fn no_column_can_hold_a_raw_token_or_a_raw_bearer() {
        let conn = open_in_memory().unwrap();
        let columns: Vec<String> = conn
            .prepare(
                "SELECT name FROM pragma_table_info('bindings')
                 UNION ALL SELECT name FROM pragma_table_info('installations')
                 UNION ALL SELECT name FROM pragma_table_info('challenges')",
            )
            .unwrap()
            .query_map([], |r| r.get(0))
            .unwrap()
            .collect::<rusqlite::Result<_>>()
            .unwrap();
        for column in ["token", "bearer", "credential", "challenge"] {
            assert!(
                !columns.iter().any(|name| name == column),
                "{column:?} would be a raw value; the schema stores hashes"
            );
        }
        for column in ["token_hash", "bearer_hash", "challenge_hash", "key_id_hash"] {
            assert!(columns.iter().any(|name| name == column), "{columns:?}");
        }
    }

    const DAY_MS: i64 = 24 * 60 * 60 * 1_000;
    const NOW: i64 = 1_800_000_000_000;

    fn limiter() -> Limiter {
        Limiter::new(std::path::Path::new("/nonexistent/ip-pepper"))
    }

    fn revoke(conn: &Connection, bearer_hash: &str, updated_ms: i64) {
        conn.execute(
            "UPDATE bindings SET status = 'revoked', terminal_reason = 'rotated', updated_ms = ?1
             WHERE bearer_hash = ?2",
            rusqlite::params![updated_ms, bearer_hash],
        )
        .unwrap();
    }

    fn bucket(conn: &Connection, key: &str, day_start_ms: i64) {
        conn.execute(
            "INSERT INTO rate_buckets (bucket_key, day_start_ms, day_count) VALUES (?1, ?2, 1)",
            rusqlite::params![key, day_start_ms],
        )
        .unwrap();
    }

    /// One row on each side of each of the three deadlines, so the sweep is
    /// shown to be the retention policy rather than a delete.
    #[test]
    fn one_sweep_removes_what_is_past_its_deadline_and_leaves_what_is_not() {
        let conn = open_in_memory().unwrap();
        let limiter = limiter();
        let day_start = NOW - NOW.rem_euclid(DAY_MS);

        crate::challenge::store(&conn, "expired", NOW - crate::challenge::LIFETIME_MS).unwrap();
        crate::challenge::store(&conn, "outstanding", NOW).unwrap();

        let old = keyed_installation(&conn, "0f0e0d0c");
        let recent = keyed_installation(&conn, "0a0b0c0d");
        bind(&conn, old, "token-one", "bearer-old").unwrap();
        bind(&conn, recent, "token-two", "bearer-new").unwrap();
        revoke(&conn, "bearer-old", NOW - REVOKED_RETENTION_MS);
        revoke(&conn, "bearer-new", NOW);
        conn.execute(
            "UPDATE installations SET updated_ms = ?1 WHERE id = ?2",
            rusqlite::params![NOW - REVOKED_RETENTION_MS, old],
        )
        .unwrap();
        conn.execute(
            "UPDATE installations SET updated_ms = ?1 WHERE id = ?2",
            rusqlite::params![NOW, recent],
        )
        .unwrap();

        bucket(&conn, "enroll:yesterday", day_start - DAY_MS);
        bucket(&conn, "enroll:today", day_start);

        assert_eq!(
            sweep(&conn, &limiter, NOW).unwrap(),
            Swept {
                challenges: 1,
                bindings: 1,
                installations: 1,
                rate_buckets: 1,
            }
        );

        let survivors = |table: &str, column: &str| -> Vec<String> {
            conn.prepare(&format!("SELECT {column} FROM {table} ORDER BY {column}"))
                .unwrap()
                .query_map([], |r| r.get(0))
                .unwrap()
                .collect::<rusqlite::Result<_>>()
                .unwrap()
        };
        assert_eq!(survivors("bindings", "bearer_hash"), ["bearer-new"]);
        assert_eq!(survivors("installations", "key_id_hash"), ["0a0b0c0d"]);
        assert_eq!(survivors("rate_buckets", "bucket_key"), ["enroll:today"]);
        let outstanding: i64 = conn
            .query_row("SELECT COUNT(*) FROM challenges", [], |r| r.get(0))
            .unwrap();
        assert_eq!(outstanding, 1);

        // And a second pass at the same moment has nothing left to do, so the
        // minute-by-minute cost of the timer on a quiet relay is three deletes
        // that match no rows.
        assert_eq!(sweep(&conn, &limiter, NOW).unwrap(), Swept::default());
    }

    /// The sweeps under test are driven at a period a test can wait through;
    /// the deadlines are real, so the rows are seeded far enough in the past
    /// that the wall clock the loop reads puts every one of them past its own.
    fn stale() -> Connection {
        let conn = open_in_memory().unwrap();
        crate::challenge::store(&conn, "expired", 0).unwrap();
        let id = keyed_installation(&conn, "0f0e0d0c");
        bind(&conn, id, "token-one", "bearer-old").unwrap();
        revoke(&conn, "bearer-old", 0);
        conn.execute("UPDATE installations SET updated_ms = 0", [])
            .unwrap();
        bucket(&conn, "enroll:long-ago", 0);
        conn
    }

    fn remaining(db: &Arc<Mutex<Connection>>) -> i64 {
        let conn = db.lock().unwrap_or_else(|e| e.into_inner());
        conn.query_row(
            "SELECT (SELECT COUNT(*) FROM challenges)
                  + (SELECT COUNT(*) FROM bindings)
                  + (SELECT COUNT(*) FROM installations)
                  + (SELECT COUNT(*) FROM rate_buckets)",
            [],
            |r| r.get(0),
        )
        .unwrap()
    }

    /// Poll rather than sleep a fixed length, so the assertion is about what the
    /// loop did and not about how fast the machine running it was.
    async fn until(db: &Arc<Mutex<Connection>>, wanted: i64) {
        tokio::time::timeout(Duration::from_secs(10), async {
            while remaining(db) != wanted {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .unwrap_or_else(|_| panic!("the sweeps left {} rows, wanted {wanted}", remaining(db)));
    }

    /// **The tick is what is under test**, not the statements it runs: nothing
    /// here issues a challenge, enrols a credential or spends a rate bucket, so
    /// every opportunistic sweep in the relay is unreachable and the table is
    /// emptied by the timer or not at all.
    #[tokio::test]
    async fn the_timer_alone_empties_a_relay_that_nobody_is_calling() {
        let db = Arc::new(Mutex::new(stale()));
        assert_eq!(remaining(&db), 4);

        let task = tokio::spawn(sweeps(
            Arc::clone(&db),
            Arc::new(limiter()),
            Duration::from_millis(10),
        ));
        until(&db, 0).await;
        task.abort();
    }

    /// **A pass that fails is a pass, not the end of the schedule.** A database
    /// that will not take a write is a condition that ends — a full disk, a
    /// volume remounted read-only — and a task that returned on the first one
    /// would leave a relay keeping everything forever with nothing but one old
    /// log line to say so.
    #[tokio::test]
    async fn a_sweep_that_fails_does_not_stop_the_ones_after_it() {
        let conn = stale();
        // Every delete a pass makes now raises "attempt to write a readonly
        // database", which is the failure being simulated rather than a
        // stand-in for it.
        conn.execute_batch("PRAGMA query_only = ON").unwrap();
        let db = Arc::new(Mutex::new(conn));

        let task = tokio::spawn(sweeps(
            Arc::clone(&db),
            Arc::new(limiter()),
            Duration::from_millis(10),
        ));
        tokio::time::sleep(Duration::from_millis(100)).await;
        assert_eq!(remaining(&db), 4, "a failing pass must remove nothing");
        assert!(!task.is_finished(), "the loop stopped on a failing pass");

        db.lock()
            .unwrap_or_else(|e| e.into_inner())
            .execute_batch("PRAGMA query_only = OFF")
            .unwrap();

        // Nothing else has changed, so what removes the rows the failing passes
        // left behind is a later tick of the same task.
        until(&db, 0).await;
        assert!(!task.is_finished());
        task.abort();
    }

    #[test]
    fn migration_seven_indexes_eliminate_full_scans_on_hot_queries() {
        let conn = open_in_memory().unwrap();
        let plan_of = |sql: &str| -> Vec<String> {
            conn.prepare(&format!("EXPLAIN QUERY PLAN {sql}"))
                .unwrap()
                .query_map([], |r| r.get::<_, String>(3))
                .unwrap()
                .collect::<rusqlite::Result<_>>()
                .unwrap()
        };

        let cases = [
            (
                "DELETE FROM bindings WHERE status <> 'active' AND updated_ms <= 100",
                "bindings_terminal_by_updated",
            ),
            (
                "SELECT 1 FROM bindings WHERE token_hash = 'abc' AND terminal_reason = 'unregistered' LIMIT 1",
                "bindings_unregistered_by_token",
            ),
            (
                "DELETE FROM installations WHERE updated_ms <= 100 AND NOT EXISTS (SELECT 1 FROM bindings WHERE bindings.installation_id = installations.id)",
                "installations_by_updated",
            ),
        ];
        for (sql, expected_index) in cases {
            let plan = plan_of(sql);
            assert!(
                plan.iter().any(|line| line.contains(expected_index)),
                "query `{sql}` did not use index `{expected_index}`: {plan:?}"
            );
            assert!(
                !plan.iter().any(|line| line.contains("SCAN ")),
                "query `{sql}` fell back to full table SCAN: {plan:?}"
            );
        }
    }
}
