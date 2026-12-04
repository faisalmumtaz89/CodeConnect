#![allow(clippy::disallowed_methods)]

#[allow(dead_code)]
mod common;

use common::Home;
use protocol::event::Event;
use protocol::ws::{AnswerDecision, AnswerOutcome, AnswerPath, ResolvedBy, UnrecordedDecision};
use rusqlite::{params, Connection};

#[test]
fn restart_closes_only_the_abandoned_child_request_once() {
    let home = Home::new("start-recovery");
    let first = home.start("first.out");
    first.wait_until_serving();
    drop(first);

    let fixture: serde_json::Value =
        serde_json::from_str(include_str!("../../../fixtures/wire/r3-start-ask.json")).unwrap();
    let event = |key: &str| serde_json::from_value::<Event>(fixture[key].clone()).unwrap();
    let abandoned = event("card_with_from_trail");
    let db = Connection::open(home.0.join("events.db")).unwrap();
    db.execute(
        "INSERT INTO sessions(session_uid, session_id, cwd, lifecycle, created_at, updated_at)
         VALUES (?1, ?2, ?3, 'live', ?4, ?4)",
        params![
            abandoned.session_uid,
            abandoned.session_id,
            home.0.to_str().unwrap(),
            abandoned.ts
        ],
    )
    .unwrap();
    db.execute(
        "INSERT INTO run_hosts(session_uid, request_id) VALUES (?1, ?1)",
        [&abandoned.session_uid],
    )
    .unwrap();
    let request = |id: &str| {
        let mut ask = abandoned.clone();
        ask.payload["card"]["request_id"] = id.into();
        ask.source_event_id = Some(format!("perm:{id}"));
        ask
    };
    let mut host = request(&format!("start-{}", protocol::uid::new().unwrap()));
    host.payload["card"]["question_hold"] = "held".into();
    let resolved = event("resolved_after_start");
    let denied = event("resolved_after_keep_in_this_session");
    let pending_id = format!("start-{}", protocol::uid::new().unwrap());
    let pending = request(&pending_id);
    db.execute(
        "INSERT INTO pending_approvals(session_uid, session_id, request_id, card, generation, created_ms)
         VALUES (?1, ?2, ?3, ?4, 0, 1)",
        params![pending.session_uid, pending.session_id, pending_id, pending.payload["card"].to_string()],
    ).unwrap();
    let abandoned = request(&format!("start-{}", protocol::uid::new().unwrap()));
    let first_lost = request(&format!("start-{}", protocol::uid::new().unwrap()));
    let facts = [
        request(resolved.payload["request_id"].as_str().unwrap()),
        resolved,
        request(denied.payload["request_id"].as_str().unwrap()),
        denied,
        host,
        pending,
        request("start-malformed"),
        first_lost.clone(),
        abandoned.clone(),
    ];
    let final_seq = facts.len() + 2;
    for (index, fact) in facts.into_iter().enumerate() {
        db.execute(
            "INSERT INTO events(session_uid, session_id, seq, ts, kind, payload, source, source_event_id)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            params![
                fact.session_uid, fact.session_id, index + 1, fact.ts, fact.kind.as_str(),
                fact.payload.to_string(), fact.source.as_str(), fact.source_event_id
            ],
        )
        .unwrap();
    }

    db.execute_batch(&format!(
        "CREATE TRIGGER refuse_close BEFORE INSERT ON events WHEN NEW.seq = {final_seq}
         BEGIN SELECT RAISE(ABORT, 'injected storage fault'); END;"
    ))
    .unwrap();
    let mut refused = home.start("fault.out");
    assert!(!refused.wait_for_exit().success());
    assert!(refused.output().contains("injected storage fault"));
    assert!(!refused.output().contains("ipc listening"));
    let first_receipt = || {
        db.query_row(
            "SELECT payload FROM events WHERE seq = ?1",
            [final_seq - 1],
            |row| row.get::<_, String>(0),
        )
        .unwrap()
    };
    let saved = first_receipt();
    assert_eq!(
        serde_json::from_str::<AnswerOutcome<UnrecordedDecision>>(&saved)
            .unwrap()
            .request_id,
        first_lost.payload["card"]["request_id"].as_str().unwrap()
    );
    db.execute_batch("DROP TRIGGER refuse_close").unwrap();
    for log in ["restart.out", "repeat.out"] {
        let daemon = home.start(log);
        daemon.wait_until_serving();
        let events: i64 = db
            .query_row("SELECT count(*) FROM events", [], |row| row.get(0))
            .unwrap();
        assert_eq!(
            events, final_seq as i64,
            "only the two abandoned requests get new facts"
        );
        assert_eq!(first_receipt(), saved);
        let payload: String = db.query_row(
            "SELECT payload FROM events WHERE seq = ?1 AND kind = 'approval_resolved' AND source = 'daemon'",
            [final_seq], |row| row.get(0),
        ).unwrap();
        let outcome: AnswerOutcome<UnrecordedDecision> = serde_json::from_str(&payload).unwrap();
        assert_eq!(
            outcome.request_id,
            abandoned.payload["card"]["request_id"].as_str().unwrap()
        );
        assert_eq!(outcome.session_id, abandoned.session_id);
        assert_eq!(outcome.resolved_by, ResolvedBy::Restart);
        assert_eq!(outcome.decision, UnrecordedDecision::Unrecorded);
        assert_eq!(outcome.applied_via, AnswerPath::None);
        assert!(outcome.indeterminate);
        assert_eq!(outcome.answered_on, None);
        assert!(serde_json::from_value::<AnswerDecision>(
            serde_json::to_value(outcome.decision).unwrap()
        )
        .is_err());
        assert!(db
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM pending_approvals WHERE request_id = ?1)",
                [&pending_id],
                |row| row.get::<_, bool>(0)
            )
            .unwrap());
    }
}
