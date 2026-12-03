use super::*;
use crate::store::SessionRow;
use protocol::{
    agent::AgentKind,
    event::{Event, EventKind as K, Lifecycle, PendingEvent, SessionKey, Source as S},
};
use serde_json::json;

fn run(store: &Store, agent: AgentKind) -> SessionKey {
    run_with_uid(store, agent, protocol::uid::new().unwrap())
}

fn run_with_uid(store: &Store, agent: AgentKind, uid: String) -> SessionKey {
    let key = SessionKey::new(&uid, &uid);
    let now = protocol::time::now_rfc3339();
    store
        .begin_run(
            &SessionRow {
                session_uid: uid.clone(),
                session_id: uid.clone(),
                cwd: "/work".into(),
                claude_session_id: None,
                codex_thread_id: None,
                transcript_path: None,
                lifecycle: Lifecycle::Live,
                created_at: now.clone(),
                updated_at: now,
                agent,
            },
            &uid,
            None,
            None,
        )
        .unwrap();
    key
}

fn event(store: &Store, key: &SessionKey, kind: K, source: S, p: Value) -> u64 {
    store
        .append_event(&PendingEvent::new(key, kind, p, source))
        .unwrap()
        .unwrap()
        .seq
}

fn evidence(s: &Store, k: &SessionKey, q: &str) -> String {
    read(s, &k.uid, Some(q)).unwrap().brief
}

#[test]
fn sdk_recording_keeps_only_confirmed_dialogue_and_local_shell_output() {
    let s = Store::open_temp("handoff-sdk");
    let k = run(&s, AgentKind::Claude);
    let events: Vec<Event> = serde_json::from_str(include_str!(
        "../../../../fixtures/claude/sdk-session-events.json"
    ))
    .unwrap();
    for e in &events[..85] {
        let mut row = PendingEvent::new(&k, e.kind.clone(), e.payload.clone(), e.source);
        row.source_event_id = e.source_event_id.clone();
        assert_eq!(s.append_event(&row).unwrap().unwrap().seq, e.seq);
    }
    assert!(!evidence(&s, &k, "#2").contains("fix the tests"));
    let uuid = events[1]
        .source_event_id
        .as_deref()
        .unwrap()
        .strip_prefix("say:")
        .unwrap();
    assert!(
        crate::store_rewind::bind_delivered_claude_uuid_in_tx(&s.write(), &k.uid, uuid).unwrap()
    );
    let brief = read(&s, &k.uid, None).unwrap().brief;
    assert!(
        brief.contains("fix the tests")
            && brief.contains("Bash requested.")
            && brief.contains("Assistant]")
    );
    for forbidden in [
        "local-command-stdout",
        "Request interrupted",
        "CAQS",
        "toolu_",
        "python3 -m unittest",
        "Traceback (most recent",
    ] {
        assert!(!brief.contains(forbidden), "{forbidden}");
    }
    assert!(evidence(&s, &k, "#70").is_empty());
    assert!(evidence(&s, &k, "#84").is_empty());
    let shell = events
        .iter()
        .find(|e| {
            e.kind == K::ToolResult && e.payload.to_string().contains("Traceback (most recent")
        })
        .unwrap();
    let text = evidence(&s, &k, &format!("#{}", shell.seq));
    assert!(text.contains("Traceback (most recent") && !text.contains("tool_use_id"));
    let plan = events
        .iter()
        .find(|e| e.kind == K::ToolResult && e.payload.to_string().contains("User has approved"))
        .unwrap();
    assert!(!evidence(&s, &k, &format!("#{}", plan.seq)).contains("User has approved"));

    let approval_capture: Vec<Event> = serde_json::from_str(include_str!(
        "../../../../fixtures/claude/denied-call-wire.json"
    ))
    .unwrap();
    for kind in [K::ApprovalRequest, K::ApprovalResolved] {
        let recorded = approval_capture.iter().find(|e| e.kind == kind).unwrap();
        let seq = event(&s, &k, kind, recorded.source, recorded.payload.clone());
        let hit = read(&s, &k.uid, Some(&format!("{}#{seq}", k.uid))).unwrap();
        assert!(hit.brief.is_empty() && hit.omitted);
    }
}

#[test]
fn reopening_indexes_a_clear_written_before_the_boundary_index_existed() {
    let s = Store::open_temp("handoff-old-clears");
    let path = s.temp_db();
    let k = run(&s, AgentKind::Claude);
    s.write().execute_batch("DROP INDEX handoff_boundaries_v3;
        CREATE INDEX handoff_boundaries ON events(session_uid,seq) WHERE kind IN ('notification','session_start','user_message')
        AND CASE WHEN octet_length(payload)>65536 THEN 1 WHEN NOT json_valid(payload) THEN 1
            WHEN kind='notification' THEN json_extract(payload,'$.notification_type')='conversation_cleared'
            WHEN kind='session_start' THEN json_extract(payload,'$.source')='clear' ELSE json_extract(payload,'$.command')='clear' END").unwrap();
    let capture: Vec<Event> = serde_json::from_str(include_str!(
        "../../../../fixtures/claude/sdk-session-events.json"
    ))
    .unwrap();
    for seq in [7, 106, 117] {
        let e = &capture[seq - 1];
        event(&s, &k, e.kind.clone(), e.source, e.payload.clone());
    }
    event(
        &s,
        &k,
        K::UserMessage,
        S::Daemon,
        json!({"text":"large ordinary paste ".repeat(4096)}),
    );
    drop(s);
    let reopened = Store::open(path.path()).unwrap();
    assert!(evidence(&reopened, &k, "#1").is_empty());
    assert!(evidence(&reopened, &k, "#3").contains("noted"));
    let after = read(&reopened, &k.uid, None).unwrap();
    assert!(after.omitted && after.brief.contains(OMISSIONS) && after.brief.contains("noted"));
    let clear = event(
        &reopened,
        &k,
        K::UserMessage,
        S::Daemon,
        json!({"command":"clear","text":"x".repeat(ROW_BYTES)}),
    );
    assert!(evidence(&reopened, &k, "#3").is_empty());
    reopened
        .write()
        .execute(
            "UPDATE events SET payload='{' WHERE session_uid=?1 AND seq=?2",
            params![k.uid, clear],
        )
        .unwrap();
    let result = read(&reopened, &k.uid, Some("#3")).unwrap();
    assert!(result.brief.is_empty() && result.omitted);
}

#[test]
fn public_identifiers_and_hash_searches_survive_but_assignments_are_omitted() {
    let s = Store::open_temp("handoff-public-ids");
    let k = run(&s, AgentKind::Codex);
    let say = |t: &str| {
        event(
            &s,
            &k,
            K::UserMessage,
            S::Codex,
            json!({"interrupted":false,"text":t}),
        )
    };
    let public = [
        "Review the C# change in PR #42 before increasing the token limit.",
        "Use commit e321ec1d5e025a65b5f54231fe033d023b0fba01 and UUID 6ba7b810-9dad-11d1-80b4-00c04fd430c8.",
        "Inputs live under /work/codeconnect/long-project-name/2026/fixture-12/native/command-outputs/test-data.json",
        "The primary key is session_uid. The token limit is unchanged.",
        "Literal issue labels: #0 #000000 #18446744073709551616.",
        "Open https://github.com/example-labs89/fictional-project",
        "Read testRelaunchableExitedRunKeepsItsDraftButCannotStartAHandoff.",
        "Inspect ProviderHandoffSheetViewControllerTests.",
        "Run persistent_recovery_2_retries_without_replaying_input.",
        "The folder is /Users/Alice/Projects/CodeConnect/mac/ccd",
        "max_tokens: 4096; tokens: 1200 used.",
        "Use pip install --user or systemctl --user.",
        "The secret sauce is caching. Fix the reset password flow.",
        "Tested with curl and then ran git diff -u",
    ];
    for line in public {
        say(line);
    }
    let clean = read(&s, &k.uid, None).unwrap();
    assert!(!clean.omitted && public.iter().all(|line| clean.brief.contains(line)));
    for (i, line) in public.iter().enumerate() {
        assert!(
            evidence(&s, &k, &format!("#{}", i + 1)).contains(line),
            "{line}"
        );
        assert!(evidence(&s, &k, line).contains(line), "{line}");
    }
    for q in ["C#", "PR #42", &format!("{}#1", k.uid.to_ascii_lowercase())] {
        assert!(read(&s, &k.uid.to_ascii_lowercase(), Some(q))
            .unwrap()
            .brief
            .contains(public[0]));
    }
    for q in ["#0", "#000000", "#18446744073709551616"] {
        assert!(evidence(&s, &k, q).contains("Literal issue labels"));
    }
    for t in [
        "DB_PWD=canary",
        "sk_live_x9",
        "token = canary",
        "{\"password\": \"canary\"}",
        "The previous commit is unrelated. The value is e321ec1d5e025a65b5f54231fe033d023b0fba01",
    ] {
        let seq = say(t);
        let hidden = read(&s, &k.uid, Some(&format!("#{seq}"))).unwrap();
        assert!(hidden.brief.is_empty() && hidden.omitted, "{t}");
    }
    let stored_lower = run_with_uid(
        &s,
        AgentKind::Codex,
        protocol::uid::new().unwrap().to_ascii_lowercase(),
    );
    assert!(read(&s, &stored_lower.uid, None)
        .unwrap()
        .brief
        .contains(&stored_lower.uid));
    assert!(read(&s, &stored_lower.uid.to_ascii_uppercase(), None)
        .unwrap()
        .brief
        .contains(&stored_lower.uid));
    assert!(read(&s, "not-a-run-id", None).is_err());
    let brief = read(&s, &k.uid, None).unwrap();
    assert!(
        brief.omitted
            && brief.brief.contains(OMISSIONS)
            && !brief.brief.contains("canary")
            && !brief.brief.contains("sk_live_")
    );
}

#[test]
fn credentials_are_omitted_before_compaction_exact_lookup_and_search() {
    use base64::Engine;
    let s = Store::open_temp("handoff-credential-shapes");
    let k = run(&s, AgentKind::Codex);
    let data: Vec<u8> = (0..32).map(|i| ((i * 73 + 187) % 256) as u8).collect();
    let key64 = base64::engine::general_purpose::STANDARD.encode(&data);
    let url64 = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(&data);
    let basic = format!(
        "Basic {}",
        base64::engine::general_purpose::STANDARD.encode("sample:canary")
    );
    let jwt = format!(
        "{}.{}.{}",
        base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(r#"{"alg":"HS256"}"#),
        base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(r#"{"sub":"example"}"#),
        url64
    );
    let aws_like = ["hY7JFke9O", "iTfM5Kc", "wrQUNm02N", "CLr3AN4kd"].join("/");
    let aws_in_path = format!("Source under {aws_like}");
    let aws_in_absolute = format!("cd /{aws_like}");
    for t in [
        "DB_PASSWORD_LOCAL=canary",
        "PGPASSWORD=canary",
        "SECRET_KEY_BASE=canary",
        r#"{"clientSecret":"canary"}"#,
        r#"{"accessToken":"canary"}"#,
        "env['refreshToken'] = canary",
        "**ACCESS_TOKEN**: canary",
        "`apiKey` is canary",
        "curl -sSu demo:canary https://example.invalid",
        "mysql -pcanary",
        "mysqldump --password=canary",
        "Bearer\tcanary",
        "--auth-token canary",
        "API_KEY_V2=canary",
        "STRIPE_SECRET_PROD=canary",
        "AUTH_TOKEN_1=canary",
        r#"{"dbPassword":"canary"}"#,
        r#"{"privateKey":"canary"}"#,
        r#"env["API_KEY"] = "canary""#,
        "hf_publictestingvalue",
        "xapp-example",
        "xoxa-example",
        "xoxr-example",
        "xoxs-example",
        "glpat-example",
        "ghu_example",
        "whsec_demo",
        "xoxe-example",
        "npm_canary",
        "pypi-demo",
        "sk_test_example",
        "DB_PASS=canary",
        "REDIS_PASS=canary",
        "PGPASS=canary",
        "?pass=canary",
        "pw=canary",
        "pass: canary",
        "auth=canary",
        "CURL -U user:canary",
        "MYSQL -Pcanary",
        "SSHPASS -P canary",
        &aws_in_path,
        &aws_in_absolute,
        &basic,
        &jwt,
        &key64,
        &url64,
        &aws_like,
    ] {
        let line = format!("Confidential test sentinel: {t}");
        let seq = event(
            &s,
            &k,
            K::UserMessage,
            S::Codex,
            json!({"interrupted":false,"text":line}),
        );
        let default = read(&s, &k.uid, None).unwrap();
        assert!(
            default.omitted
                && default.brief.contains(OMISSIONS)
                && !default.brief.contains("test sentinel"),
            "{t}"
        );
        let exact = read(&s, &k.uid, Some(&format!("#{seq}"))).unwrap();
        assert!(exact.brief.is_empty() && exact.omitted, "{t}");
        let output = event(
            &s,
            &k,
            K::ToolResult,
            S::Codex,
            json!({"tool":"command_execution",
            "interrupted":false,"status":"completed","aggregated_output":line,"exit_code":0}),
        );
        let hit = read(&s, &k.uid, Some(&format!("#{output}"))).unwrap();
        assert!(
            hit.brief.contains("exit code: 0")
                && hit.omitted
                && !hit.brief.contains("test sentinel"),
            "{t}"
        );
    }
    assert!(evidence(&s, &k, "sentinel").is_empty());
}

#[test]
fn path_hints_do_not_reclassify_encoded_keys_as_source_identifiers() {
    use base64::Engine;
    for n in 0..512_u32 {
        let bytes = protocol::hash::sha256_bytes(&n.to_be_bytes());
        for encoding in [
            base64::engine::general_purpose::STANDARD_NO_PAD,
            base64::engine::general_purpose::URL_SAFE_NO_PAD,
        ] {
            let value = encoding.encode(&bytes[..30]);
            for prefix in ["", "file ", "cd /", "repo /tmp/"] {
                assert!(sensitive(&format!("{prefix}{value}")), "seed {n}");
            }
        }
    }
}

#[test]
fn reopening_the_v2_index_respects_clear_aliases_and_unreadable_reset_stubs() {
    let s = Store::open_temp("handoff-alias-index");
    let k = run(&s, AgentKind::Claude);
    let path = s.temp_db();
    s.write().execute_batch("DROP INDEX handoff_boundaries_v3;
        CREATE INDEX handoff_boundaries_v2 ON events(session_uid,seq) WHERE
        kind IN ('notification','session_start','user_message') AND CASE
        WHEN NOT json_valid(payload) THEN 1 WHEN json_type(payload)!='object' OR json_type(payload,'$._preview') IS NOT NULL THEN 1
        WHEN kind='notification' THEN json_type(payload,'$.notification_type') NOT IN ('null','text') OR json_extract(payload,'$.notification_type')='conversation_cleared'
        WHEN kind='session_start' THEN json_type(payload,'$.source') NOT IN ('null','text') OR json_extract(payload,'$.source')='clear'
        ELSE json_type(payload,'$.command') NOT IN ('null','text') OR json_extract(payload,'$.command')='clear' END").unwrap();
    let reply = |s: &Store| {
        event(
            s,
            &k,
            K::AgentMessage,
            S::Sdk,
            json!({"message":{"content":[{"type":"text","text":"calibration"}]}}),
        )
    };
    let clear = |s: &Store, name| {
        s.append_event(&crate::claude_host::person_row(
            &k.uid,
            name,
            &format!("/{name}"),
            None,
            Some(name),
        ))
        .unwrap();
    };
    let first = reply(&s);
    clear(&s, "reset");
    drop(s);
    let reopened = Store::open(path.path()).unwrap();
    assert!(evidence(&reopened, &k, &format!("#{first}")).is_empty());
    let later = reply(&reopened);
    assert!(evidence(&reopened, &k, &format!("#{later}")).contains("calibration"));
    clear(&reopened, "new");
    assert!(evidence(&reopened, &k, &format!("#{later}")).is_empty());
    let last = reply(&reopened);
    event(
        &reopened,
        &k,
        K::UserMessage,
        S::Daemon,
        json!({"_codeconnect_truncated":true,"_original_bytes":900000,"_preview":"incomplete"}),
    );
    assert!(evidence(&reopened, &k, &format!("#{last}")).is_empty());
}

#[test]
fn transcript_capture_rejects_meta_tools_and_scheduled_input_as_user_words() {
    let fixture = include_str!("../../../../fixtures/claude/transcript-user-lines-wire.json");
    for e in serde_json::from_str::<Vec<Event>>(fixture).unwrap() {
        let r = project("user_message", "transcript", &e.payload, false, false);
        assert_eq!(
            r.is_some(),
            e.payload["promptSource"] == "typed",
            "{}",
            e.seq
        );
        if let Some((role, _, _)) = r {
            assert_eq!(role, "User");
        }
    }
    let p = json!({"message":{"content":[{"type":"text","text":"public sentence"},
        {"type":"tool_use","input":{"text":"nested canary"}},{"type":"thinking","text":"hidden thought"},
        {"type":"image","source":{"data":"image canary"}}]}});
    assert_eq!(
        project("agent_message", "sdk", &p, false, false),
        Some(("Assistant", "public sentence".into(), true))
    );
    assert!(!sensitive(
        "Use the task-4932 record to check disk-space reporting."
    ));
    assert!(sensitive(
        "Credential sk-test-value must not leave this computer."
    ));
    assert!(project(
        "agent_message",
        "sdk",
        &json!({"message":{"content":[{"type":"text","text":{"blob":"nested canary"}}]}}),
        false,
        false
    )
    .is_none());
}

#[test]
fn deliberate_lookup_recovers_matching_old_output_not_command_sidecars_or_credentials() {
    let s = Store::open_temp("handoff-output");
    let k = run(&s, AgentKind::Codex);
    let fixture: Value = serde_json::from_str(include_str!(
        "../../../../fixtures/codex/phone-turn-stream-0.153.4.json"
    ))
    .unwrap();
    let mut result = fixture["frames"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|f| f.get("event"))
        .find(|e| e["kind"] == "tool_result" && e["payload"]["aggregated_output"].is_string())
        .unwrap()["payload"]
        .clone();
    for kind in [K::ApprovalRequest, K::ApprovalResolved, K::Reasoning] {
        let recorded = fixture["frames"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|f| f.get("event"))
            .find(|e| e["kind"] == kind.as_str())
            .unwrap();
        assert!(project(
            kind.as_str(),
            recorded["source"].as_str().unwrap(),
            &recorded["payload"],
            true,
            true
        )
        .is_none());
    }
    result["command"] = "never-index-arguments".into();
    result["sidecar"] = json!({"text":"never-index-sidecar"});
    result["aggregated_output"] = format!(
        "{}\nfound record Δelta-741 at shard five",
        "line 例\n".repeat(1400)
    )
    .into();
    let seq = event(&s, &k, K::ToolResult, S::Codex, result.clone());
    let brief = read(&s, &k.uid, None).unwrap();
    assert!(brief.brief.contains("exit code: 0"));
    assert!(brief.omitted && !brief.brief.contains("record Δelta"));
    let hit = evidence(&s, &k, "δELTA-741");
    assert!(hit.contains("record Δelta-741") && hit.contains(&format!("#{}", seq)));
    for q in ["never-index-arguments", "never-index-sidecar"] {
        assert!(evidence(&s, &k, q).is_empty());
    }
    result["aggregated_output"] =
        "first safe-looking line\nAuthorization: Bearer synthetic-canary".into();
    event(&s, &k, K::ToolResult, S::Codex, result.clone());
    assert!(!evidence(&s, &k, "#2").contains("safe-looking"));
    assert!(evidence(&s, &k, "synthetic-canary").is_empty());
    result["interrupted"] = true.into();
    result["aggregated_output"] = "unsafe interrupted body".into();
    event(&s, &k, K::ToolResult, S::Codex, result);
    let receipt = evidence(&s, &k, "#3");
    assert!(
        receipt.contains("marked interrupted")
            && !receipt.contains("success")
            && !receipt.contains("unsafe interrupted body")
    );
}

#[test]
fn stopped_or_unacknowledged_sends_are_not_eligible_even_on_exact_lookup() {
    let s = Store::open_temp("handoff-unsent");
    let k = run(&s, AgentKind::Codex);
    let row = crate::claude_host::person_row(
        &k.uid,
        &crate::claude_host::send_uuid(&k.uid, "req"),
        "not received",
        Some("req"),
        None,
    )
    .with_turn_id(Some("t".into()));
    s.append_event(&row).unwrap();
    assert!(evidence(&s, &k, "#1").is_empty());
    s.write().execute("INSERT INTO mutation_ledger(operation_kind,session_uid,client_request_id,claimed_hash,
         thread_id,generation,route,status,started_at,outcome) VALUES('compose',?1,'req','h','t',1,'turn_start','done','now','stopped')",[&k.uid]).unwrap();
    assert!(evidence(&s, &k, "#1").is_empty());
    s.write()
        .execute(
            "UPDATE mutation_ledger SET outcome='turn_start t' WHERE session_uid=?1",
            [&k.uid],
        )
        .unwrap();
    assert!(evidence(&s, &k, "#1").contains("not received"));
    s.write()
        .execute(
            "UPDATE mutation_ledger SET outcome='turn_start other-turn' WHERE session_uid=?1",
            [&k.uid],
        )
        .unwrap();
    assert!(evidence(&s, &k, "#1").is_empty());
    let k = run(&s, AgentKind::Claude);
    s.append_event(&crate::claude_host::person_row(
        &k.uid,
        "delivered",
        "first message",
        None,
        None,
    ))
    .unwrap();
    assert!(
        crate::store_rewind::bind_delivered_claude_uuid_in_tx(&s.write(), &k.uid, "delivered")
            .unwrap()
    );
    let row = PendingEvent::new(
        &k,
        K::Notification,
        json!({"notification_type":"send_not_sent","reason":"stopped"}),
        S::Daemon,
    )
    .with_source_event_id("not_sent:delivered");
    s.append_event(&row).unwrap();
    assert!(evidence(&s, &k, "#1").is_empty());
}

#[test]
fn original_references_are_cut_scoped_and_never_reinsert_an_edited_brief() {
    let s = Store::open_temp("handoff-lineage");
    let a = run(&s, AgentKind::Codex);
    let b = run(&s, AgentKind::Codex);
    let user = |k: &SessionKey, t: &str| {
        event(
            &s,
            k,
            K::UserMessage,
            S::Codex,
            json!({"text":t,"interrupted":false}),
        )
    };
    user(&a, "old calibration");
    user(&a, "future of source");
    user(&b, "user edited generated brief");
    user(&b, "new direction");
    s.write().execute("INSERT INTO provider_handoffs(session_uid,target_uid,source_through_seq,source_epoch,confirmation_hash) VALUES(?1,?2,1,0,'h')",params![a.uid,b.uid]).unwrap();
    assert!(read(&s, &b.uid, Some("#1")).is_err());
    s.write()
        .execute(
            "UPDATE provider_handoffs SET accepted=1 WHERE target_uid=?1",
            [&b.uid],
        )
        .unwrap();
    let preview = read(&s, &b.uid, None).unwrap();
    assert!(preview.brief.contains(&a.uid) && preview.brief.contains("new direction"));
    assert!(
        !preview.brief.contains("old calibration") && !preview.brief.contains("generated brief")
    );
    assert!(evidence(&s, &b, &format!("{}#1", a.uid)).contains("old calibration"));
    assert!(evidence(&s, &b, &format!("{}#2", a.uid)).is_empty());
    assert!(evidence(&s, &b, "#1").is_empty());
    user(&b, &"long pasted conversation ".repeat(4000));
    assert!(evidence(&s, &b, &format!("{}#1", a.uid)).contains("old calibration"));
    assert!(evidence(&s, &b, "#2").contains("new direction"));
    let stranger = run(&s, AgentKind::Codex);
    user(&stranger, "unrelated");
    assert!(evidence(&s, &b, &format!("{}#1", stranger.uid)).is_empty());
    event(
        &s,
        &b,
        K::Notification,
        S::Sdk,
        json!({"notification_type":"conversation_cleared"}),
    );
    user(&b, "after reset");
    assert!(evidence(&s, &b, &format!("{}#1", a.uid)).is_empty());
    assert!(evidence(&s, &b, "#2").is_empty());
    s.write()
        .execute(
            "INSERT INTO session_rewind_cuts VALUES(?1,'rewind',4,5,1,'now')",
            [&b.uid],
        )
        .unwrap();
    let after = read(&s, &b.uid, None).unwrap();
    assert!(after.epoch == 1 && after.through_seq == 5 && after.fingerprint != preview.fingerprint);
    for q in ["#2", "#5", "calibration"] {
        assert!(evidence(&s, &b, q).is_empty());
    }
    s.write()
        .execute(
            "DELETE FROM provider_handoffs WHERE target_uid=?1",
            [&b.uid],
        )
        .unwrap();
    s.write()
        .execute(
            "INSERT INTO handoff_aborted(session_uid) VALUES(?1)",
            [&b.uid],
        )
        .unwrap();
    assert!(read(&s, &b.uid, None).is_err() && read(&s, &b.uid, Some("#1")).is_err());
}

#[test]
fn compaction_keeps_user_constraints_amid_verbose_unicode_and_skips_oversize_rows() {
    let s = Store::open_temp("handoff-bounds");
    let k = run(&s, AgentKind::Codex);
    let say = |kind, text: String| {
        event(
            &s,
            &k,
            kind,
            S::Codex,
            json!({"text":text,"interrupted":false}),
        )
    };
    say(K::UserMessage, "Keep the old API; لا تغيّر".into());
    say(K::AgentMessage, "one small reply".into());
    assert!(!read(&s, &k.uid, None).unwrap().omitted);
    for i in 0..40 {
        say(K::AgentMessage, format!("reply {i}: {}", "👍🏼".repeat(1000)));
    }
    say(
        K::AgentMessage,
        format!("oversize-only marker{}", "字".repeat(ROW_BYTES)),
    );
    let brief = read(&s, &k.uid, None).unwrap();
    assert!(
        brief.omitted
            && brief.brief.len() <= BRIEF_BYTES
            && brief.brief.contains("لا تغيّر")
            && brief.brief.contains("reply 39:")
    );
    assert_eq!(
        brief.fingerprint,
        read(&s, &k.uid, None).unwrap().fingerprint
    );
    assert!(evidence(&s, &k, "#43").is_empty());
    assert!(evidence(&s, &k, "reply").len() <= BRIEF_BYTES);
    say(K::UserMessage, "My API_KEY=omitted-canary".into());
    assert!(!read(&s, &k.uid, None)
        .unwrap()
        .brief
        .contains("omitted-canary"));
}

#[test]
fn admission_checks_original_visibility_without_counting_the_source_end_as_new_dialogue() {
    let store = Store::open_temp("handoff-visibility");
    let source = run(&store, AgentKind::Claude);
    let active = run(&store, AgentKind::Codex);
    event(
        &store,
        &source,
        K::AgentMessage,
        S::Sdk,
        json!({"message":{"content":[{"type":"text","text":"original"}]}}),
    );
    event(
        &store,
        &active,
        K::UserMessage,
        S::Codex,
        json!({"interrupted": false, "text":"handoff seed"}),
    );
    store.write().execute("INSERT INTO provider_handoffs(session_uid,target_uid,source_through_seq,source_epoch,confirmation_hash,accepted)
        VALUES(?1,?2,1,0,'h',1)",params![source.uid,active.uid]).unwrap();
    let at = read(&store, &active.uid, None).unwrap();
    let check =
        || matches_review(&store.read(), &active.uid, at.through_seq, &at.fingerprint).unwrap();
    assert!(check());
    event(&store, &active, K::SessionEnd, S::Daemon, json!({}));
    assert!(check());
    event(
        &store,
        &source,
        K::Notification,
        S::Sdk,
        json!({"notification_type":"conversation_cleared"}),
    );
    assert!(!check());
    assert!(evidence(&store, &active, &format!("{}#1", source.uid)).is_empty());
}
