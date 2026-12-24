use super::*;
use crate::store::Store;
use protocol::ws::{ClientMessage, ServerMessage};
use std::os::unix::fs::PermissionsExt;
use std::time::Duration;

struct Login {
    dir: PathBuf,
    store: Store,
    signs: Arc<SignIns>,
    env: HashMap<OsString, OsString>,
    claude: PathBuf,
}

impl Login {
    fn new() -> Self {
        let dir = std::env::temp_dir().join(protocol::uid::new().unwrap());
        std::fs::create_dir(&dir).unwrap();
        let claude = dir.join("stand-in-claude");
        // Each synthetic keychain item is keyed by the complete storage path.
        std::fs::write(&claude, r#"#!/bin/sh
here=$(dirname "$0")
slot=${CLAUDE_SECURESTORAGE_CONFIG_DIR:-/default}
item=$here/keychain$slot
case "$2" in
  login)
    echo "$slot" >> "$here/logins"
    [ -f "$here/cancel" ] && exit 1
    [ -f "$here/hang" ] && sleep 60
    read -r id email < "$here/browser"
    mkdir -p "$(dirname "$item")"
    echo "$id $email" > "$item"
    printf '{"oauthAccount":{"accountUuid":"%s","emailAddress":"%s"}}' "$id" "$email" > "$CLAUDE_CONFIG_DIR/.claude.json"
    ;;
  status)
    if [ -f "$item" ]; then
      read -r id email < "$item"
      if [ -n "$CLAUDE_CONFIG_DIR" ] && [ ! -e "$CLAUDE_CONFIG_DIR/.claude.json" ]; then
        printf '{"oauthAccount":{"accountUuid":"%s","emailAddress":"%s"}}' "$id" "$email" > "$CLAUDE_CONFIG_DIR/.claude.json"
      fi
      printf '{"loggedIn":true,"email":"%s"}\n' "$email"
    else echo '{"loggedIn":false}'; exit 1; fi
    ;;
  logout) rm -f "$item" ;;
esac
"#).unwrap();
        std::fs::set_permissions(&claude, std::fs::Permissions::from_mode(0o700)).unwrap();
        let env = HashMap::from([
            ("HOME".into(), dir.as_os_str().into()),
            ("SHELL".into(), "/bin/sh".into()),
            ("PATH".into(), "/usr/bin:/bin".into()),
        ]);
        Self {
            dir,
            store: Store::open_temp("ccd-bound"),
            signs: Arc::default(),
            env,
            claude,
        }
    }
    fn browser(&self, id: &str, email: &str) {
        std::fs::write(self.dir.join("browser"), format!("{id} {email}\n")).unwrap();
    }
    fn agents(&self) -> Agents<'_> {
        Agents {
            claude: Some(&self.claude),
            ..Agents::default()
        }
    }
    fn slots(&self) -> Vec<PathBuf> {
        std::fs::read_to_string(self.dir.join("logins"))
            .unwrap_or_default()
            .lines()
            .map(PathBuf::from)
            .collect()
    }
    async fn login(&self, id: Option<&str>, wait: Duration) -> ServerMessage {
        let message = match id {
            Some(id) => ClientMessage::SignInAccount {
                in_app: true,
                method: None,
                request_id: "r".into(),
                account_id: id.into(),
            },
            None => ClientMessage::AddAccount {
                in_app: true,
                method: None,
                request_id: "r".into(),
                agent: AgentKind::Claude,
                label: String::new(),
            },
        };
        staged_login(
            &self.store,
            &self.signs,
            &self.env,
            self.agents(),
            message,
            wait,
            None,
        )
        .await
    }
    async fn add(&self) -> Account {
        self.browser("one", "one@example.test");
        let reply = self.login(None, SIGN_IN_WAIT).await;
        assert!(matches!(reply, ServerMessage::Accounts { .. }), "{reply:?}");
        self.store.accounts().unwrap().pop().unwrap()
    }
    async fn status(&self, row: &Account) -> Option<String> {
        let home = AccountEnv::for_account(&protocol::root_dir(), row)
            .unwrap()
            .unwrap();
        read_claude_facts(&self.env, &home, &self.claude)
            .await
            .and_then(|f| f.email)
    }
}
impl Drop for Login {
    fn drop(&mut self) {
        for slot in self.slots() {
            let _ = std::fs::remove_dir_all(slot);
        }
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

#[tokio::test]
async fn wrong_person_leaves_the_original_keychain_item_working() {
    let _env = crate::ProcessEnvRead::take();
    let test = Login::new();
    let original = test.add().await;
    test.browser("two", "two@example.test");
    let reply = test.login(Some(&original.id), SIGN_IN_WAIT).await;
    assert_eq!(
        test.status(&original).await.as_deref(),
        Some("one@example.test")
    );
    assert_eq!(test.store.accounts().unwrap(), [original]);
    assert!(
        matches!(reply, ServerMessage::AccountsRefused {message,..} if message == "Your browser signed in as two@example.test, not one@example.test. Switch accounts in your browser and try again.")
    );
    assert!(!test.slots()[1].exists());
}

#[tokio::test]
async fn matching_person_keeps_the_new_keychain_path_and_changes_email() {
    let _env = crate::ProcessEnvRead::take();
    let test = Login::new();
    let original = test.add().await;
    test.browser("one", "new@example.test");
    let reply = test.login(Some(&original.id), SIGN_IN_WAIT).await;
    assert!(matches!(reply, ServerMessage::Accounts { .. }), "{reply:?}");
    let slots = test.slots();
    assert_ne!(slots[0], slots[1]);
    let current = test.store.accounts().unwrap().pop().unwrap();
    assert_eq!(current.id, original.id);
    assert_eq!(test.status(&original).await, None);
    assert_eq!(
        test.status(&current).await.as_deref(),
        Some("new@example.test")
    );
    assert_eq!(
        AccountEnv::for_account(&protocol::root_dir(), &current)
            .unwrap()
            .unwrap()
            .folder(),
        slots[1]
    );
}

#[tokio::test]
async fn adding_the_same_person_twice_keeps_only_the_first_row() {
    let _env = crate::ProcessEnvRead::take();
    let test = Login::new();
    let first = test.add().await;
    let reply = test.login(None, SIGN_IN_WAIT).await;
    assert_eq!(test.store.accounts().unwrap(), [first]);
    assert!(
        matches!(reply,ServerMessage::AccountsRefused {message,..} if message == "one@example.test is already here. Switch accounts in your browser, then Add Account.")
    );
    assert!(!test.slots()[1].exists());
}

#[tokio::test]
async fn cancelled_and_timed_out_adds_leave_no_row_or_home() {
    let _env = crate::ProcessEnvRead::take();
    let test = Login::new();
    for file in ["cancel", "hang"] {
        std::fs::write(test.dir.join(file), "").unwrap();
        let reply = test.login(None, Duration::from_secs(2)).await;
        assert!(test.store.accounts().unwrap().is_empty(), "{file}");
        assert!(matches!(reply, ServerMessage::AccountsRefused { .. }));
        assert!(!test.slots().last().unwrap().exists());
        std::fs::remove_file(test.dir.join(file)).unwrap();
    }
}

#[tokio::test]
async fn a_discarded_slot_takes_its_agent_folder_only_when_it_was_the_last() {
    let root = std::env::temp_dir().join(protocol::uid::new().unwrap());
    let store = Store::open_temp("ccd-discard");
    let slot = || {
        let slot = protocol::uid::new().unwrap();
        AccountEnv::for_slot(&root, "opencode", &slot, &slot)
            .unwrap()
            .unwrap();
        slot
    };
    let (kept, discarded) = (slot(), slot());
    let agent = root.join("accounts").join("opencode");
    store.stage_slot("opencode", &discarded).unwrap();
    login::clear(&store, &root, &HashMap::new(), Agents::default())
        .await
        .unwrap();
    assert!(!agent.join(&discarded).exists());
    assert!(agent.join(&kept).is_dir());

    store.stage_slot("opencode", &kept).unwrap();
    login::clear(&store, &root, &HashMap::new(), Agents::default())
        .await
        .unwrap();
    assert!(!agent.exists());
    assert!(root.join("accounts").is_dir());
    std::fs::remove_dir_all(&root).unwrap();
}

#[tokio::test]
async fn overlapping_adds_cannot_commit_each_others_sign_in() {
    let _env = crate::ProcessEnvRead::take();
    let test = Login::new();
    std::fs::write(test.dir.join("hang"), "").unwrap();
    let (first, second) = tokio::join!(test.login(None, Duration::from_secs(1)), async {
        while test.slots().is_empty() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        let reopened = Store::open(test.store.temp_db().path()).unwrap();
        assert!(reopened.accounts().unwrap().is_empty());
        test.login(None, Duration::from_millis(100)).await
    });
    assert!(test.store.accounts().unwrap().is_empty());
    assert!(matches!(first, ServerMessage::AccountsRefused { .. }));
    assert!(matches!(second, ServerMessage::AccountsRefused { .. }));
    assert_eq!(test.slots().len(), 1);
}

#[tokio::test]
async fn cached_claude_identity_alone_cannot_bind_an_old_row() {
    let _env = crate::ProcessEnvRead::take();
    let test = Login::new();
    let original = test.store.add_account("claude", "Work").unwrap();
    let home = AccountEnv::for_account(&protocol::root_dir(), &original)
        .unwrap()
        .unwrap();
    std::fs::write(
        home.folder().join(".claude.json"),
        r#"{"oauthAccount":{"emailAddress":"one@example.test","accountUuid":"one"}}"#,
    )
    .unwrap();
    test.browser("two", "two@example.test");
    std::fs::write(test.dir.join("cancel"), "").unwrap();
    assert!(matches!(
        test.login(Some(&original.id), SIGN_IN_WAIT).await,
        ServerMessage::AccountsRefused { .. }
    ));
    assert_eq!(
        test.store.accounts().unwrap(),
        std::slice::from_ref(&original)
    );
    std::fs::remove_file(test.dir.join("cancel")).unwrap();
    assert!(matches!(
        test.login(Some(&original.id), SIGN_IN_WAIT).await,
        ServerMessage::Accounts { .. }
    ));
    let row = test.store.accounts().unwrap().pop().unwrap();
    assert_eq!(row.id, original.id);
    assert_ne!(row.slot_id, original.slot_id);
    assert_eq!(row.provider_id.as_deref(), Some("two"));
    assert_eq!(row.email.as_deref(), Some("two@example.test"));
}

#[tokio::test]
async fn adding_an_account_leaves_the_external_login_alone() {
    let _env = crate::ProcessEnvRead::take();
    let test = Login::new();
    std::fs::create_dir(test.dir.join("keychain")).unwrap();
    std::fs::write(
        test.dir.join("keychain/default"),
        "one default@example.test",
    )
    .unwrap();
    std::fs::write(
        test.dir.join(".claude.json"),
        r#"{"oauthAccount":{"emailAddress":"default@example.test","accountUuid":"one"}}"#,
    )
    .unwrap();
    test.browser("one", "renamed@example.test");
    let reply = test.login(None, SIGN_IN_WAIT).await;
    assert!(matches!(reply, ServerMessage::Accounts { .. }));
    assert_eq!(test.store.accounts().unwrap().len(), 1);
    assert!(test.dir.join("keychain/default").exists());
}

#[tokio::test]
async fn an_interrupted_sign_in_is_discarded_on_reopen() {
    let _env = crate::ProcessEnvRead::take();
    let test = Login::new();
    let original = test.add().await;
    let candidate = Account {
        slot_id: protocol::uid::new().unwrap(),
        ..original.clone()
    };
    test.store
        .stage_slot(&candidate.agent, &candidate.slot_id)
        .unwrap();
    let home = AccountEnv::for_account(&protocol::root_dir(), &candidate)
        .unwrap()
        .unwrap();
    test.browser("other", "other@example.test");
    let login = super::tests::start_login(
        &test.store,
        &test.signs,
        &test.env,
        test.agents(),
        &candidate,
        "r".into(),
        SIGN_IN_WAIT,
    )
    .await;
    login.await.unwrap().unwrap();
    assert_eq!(
        test.status(&candidate).await.as_deref(),
        Some("other@example.test")
    );
    let reopened = Store::open(test.store.temp_db().path()).unwrap();
    clean_slots(&reopened, &SignIns::default(), &test.env, test.agents()).await;
    assert!(!home.folder().exists());
    assert!(reopened.slots_to_clean().unwrap().is_empty());
    assert_eq!(
        test.status(&original).await.as_deref(),
        Some("one@example.test")
    );
    assert_eq!(reopened.accounts().unwrap(), [original]);
}

#[tokio::test]
async fn an_existing_account_binds_from_its_verified_home_before_reconnect() {
    let _env = crate::ProcessEnvRead::take();
    let test = Login::new();
    let original = test.store.add_account("claude", "Work").unwrap();
    test.browser("one", "one@example.test");
    let login = super::tests::start_login(
        &test.store,
        &test.signs,
        &test.env,
        test.agents(),
        &original,
        "r".into(),
        SIGN_IN_WAIT,
    )
    .await;
    login.await.unwrap().unwrap();
    test.browser("one", "renamed@example.test");
    let reply = test.login(Some(&original.id), SIGN_IN_WAIT).await;
    assert!(matches!(reply, ServerMessage::Accounts { .. }), "{reply:?}");
    let bound = test.store.accounts().unwrap().pop().unwrap();
    assert_eq!(bound.provider_id.as_deref(), Some("one"));
    assert_eq!(bound.email.as_deref(), Some("renamed@example.test"));
    assert_eq!(bound.label, "Work");
    assert_ne!(bound.slot_id, original.slot_id);
}

#[tokio::test]
async fn a_label_bound_account_keeps_its_history_and_signs_in_in_a_new_home() {
    let _env = crate::ProcessEnvRead::take();
    let test = Login::new();
    test.browser("one", "work@example.test");
    let reply = test.login(None, SIGN_IN_WAIT).await;
    assert!(matches!(reply, ServerMessage::Accounts { .. }), "{reply:?}");
    let old = test.store.accounts().unwrap().pop().unwrap();
    let home = AccountEnv::for_account(&protocol::root_dir(), &old)
        .unwrap()
        .unwrap();
    std::fs::write(home.folder().join("conversation"), "both turns").unwrap();
    let reply = test.login(Some(&old.id), SIGN_IN_WAIT).await;
    assert!(matches!(reply, ServerMessage::Accounts { .. }), "{reply:?}");
    let new = test.store.accounts().unwrap().pop().unwrap();
    assert_eq!(old.id, new.id);
    assert_eq!(old.label, new.label);
    assert_eq!(new.provider_id.as_deref(), Some("one"));
    assert_ne!(old.slot_id, new.slot_id);
    assert!(!home.folder().join("signed").exists());
    assert_eq!(
        std::fs::read_to_string(home.folder().join("conversation")).unwrap(),
        "both turns"
    );
    let current = AccountEnv::for_account(&protocol::root_dir(), &new)
        .unwrap()
        .unwrap();
    assert_eq!(
        test.status(&new).await.as_deref(),
        Some("work@example.test")
    );
    for folder in [home, current] {
        std::fs::remove_dir_all(folder.folder()).unwrap();
    }
}

#[tokio::test]
async fn restart_ends_a_candidate_still_waiting_for_the_browser() {
    let _env = crate::ProcessEnvRead::take();
    let test = Login::new();
    let original = test.add().await;
    let candidate = Account {
        slot_id: protocol::uid::new().unwrap(),
        ..original.clone()
    };
    test.store
        .stage_slot(&candidate.agent, &candidate.slot_id)
        .unwrap();
    std::fs::write(test.dir.join("hang"), "").unwrap();
    let task = super::tests::start_login(
        &test.store,
        &test.signs,
        &test.env,
        test.agents(),
        &candidate,
        "r".into(),
        SIGN_IN_WAIT,
    )
    .await;
    tokio::time::timeout(Duration::from_secs(5), async {
        while test.slots().len() < 2 {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    let reopened = Store::open(test.store.temp_db().path()).unwrap();
    assert_eq!(
        reopened.accounts().unwrap().as_slice(),
        std::slice::from_ref(&original)
    );
    clean_slots(&reopened, &SignIns::default(), &test.env, test.agents()).await;
    let _ = tokio::time::timeout(Duration::from_secs(3), task)
        .await
        .unwrap()
        .unwrap();
    assert!(!test.slots()[1].exists());
    assert_eq!(
        test.status(&original).await.as_deref(),
        Some("one@example.test")
    );
}

#[tokio::test]
async fn reconnect_keeps_the_running_sessions_credential_until_it_ends() {
    use protocol::event::Lifecycle;
    let _env = crate::ProcessEnvRead::take();
    let test = Login::new();
    let old = test.add().await;
    let uid = protocol::uid::new().unwrap();
    let now = protocol::time::now_rfc3339();
    let row = crate::store::SessionRow {
        session_uid: uid.clone(),
        session_id: "cc-1".into(),
        cwd: test.dir.display().to_string(),
        claude_session_id: None,
        transcript_path: None,
        lifecycle: Lifecycle::Starting,
        created_at: now.clone(),
        updated_at: now,
        agent: AgentKind::Claude,
        codex_thread_id: None,
    };
    test.store
        .begin_run(&row, &uid, None, Some((&old.id, &old.slot_id)))
        .unwrap();
    test.browser("one", "renamed@example.test");
    let reply = test.login(Some(&old.id), SIGN_IN_WAIT).await;
    assert!(matches!(reply, ServerMessage::Accounts { .. }), "{reply:?}");
    test.store.set_lifecycle(&uid, Lifecycle::Live).unwrap();
    test.store.set_run_account(&uid, Some(&old.id)).unwrap();
    assert_eq!(
        test.store.run_slot(&uid).unwrap().as_deref(),
        Some(old.slot_id.as_str())
    );
    clean_slots(&test.store, &test.signs, &test.env, test.agents()).await;
    assert_eq!(test.status(&old).await.as_deref(), Some("one@example.test"));
    test.store.set_lifecycle(&uid, Lifecycle::Exited).unwrap();
    clean_slots(&test.store, &test.signs, &test.env, test.agents()).await;
    assert_eq!(test.status(&old).await, None);
    let current = test.store.accounts().unwrap().pop().unwrap();
    assert_eq!(
        test.status(&current).await.as_deref(),
        Some("renamed@example.test")
    );
}

#[tokio::test]
async fn codex_verifies_the_local_sign_in_when_limits_are_unavailable() {
    let _env = crate::ProcessEnvRead::take();
    let test = Login::new();
    let program = test.dir.join("stand-in-codex");
    std::fs::write(
        &program,
        r#"#!/bin/sh
here=$(dirname "$0")
case "$1" in
login|logout)
    [ "$2" = -c ] && [ "$3" = 'cli_auth_credentials_store="file"' ] || exit 2
    if [ "$1" = login ]; then
        email=$(cat "$here/browser")
        claims=$(printf '{"sub":"person-%s","email":"%s"}' "$email" "$email" | /usr/bin/base64 | tr -d '=\n' | tr '+/' '-_')
        printf '{"tokens":{"access_token":"fixture","id_token":"fixture.%s.fixture"}}' "$claims" > "$CODEX_HOME/auth.json"
        echo "$email" > "$CODEX_HOME/person"
    else rm -f "$CODEX_HOME/auth.json"; fi ;;
app-server)
    if [ -n "$CODEX_HOME" ]; then
        [ "$2" = -c ] && [ "$3" = 'cli_auth_credentials_store="file"' ] || exit 2
        email=$(cat "$CODEX_HOME/person") || exit 1
    else email=default@example.test; fi
    echo '{"id":3,"error":{"message":"usage unavailable"}}'
    printf '{"id":2,"result":{"account":{"email":"%s"}}}\n' "$email" ;;
esac
"#,
    )
    .unwrap();
    std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o700)).unwrap();
    let agents = Agents {
        codex: Some(&program),
        ..Agents::default()
    };
    let add = ClientMessage::AddAccount {
        in_app: true,
        method: None,
        request_id: "c".into(),
        agent: AgentKind::Codex,
        label: String::new(),
    };
    std::fs::write(test.dir.join("browser"), "work@example.test").unwrap();
    let reply = staged_login(
        &test.store,
        &test.signs,
        &test.env,
        agents,
        add,
        SIGN_IN_WAIT,
        None,
    )
    .await;
    assert!(matches!(reply, ServerMessage::Accounts { .. }), "{reply:?}");
    let row = test.store.accounts().unwrap().pop().unwrap();
    assert_eq!(row.provider_id.as_deref(), Some("person-work@example.test"));
    std::fs::write(test.dir.join("browser"), "other@example.test").unwrap();
    let reconnect = ClientMessage::SignInAccount {
        in_app: true,
        method: None,
        request_id: "r".into(),
        account_id: row.id.clone(),
    };
    let reply = staged_login(
        &test.store,
        &test.signs,
        &test.env,
        agents,
        reconnect,
        SIGN_IN_WAIT,
        None,
    )
    .await;
    assert!(
        matches!(reply, ServerMessage::AccountsRefused { .. }),
        "{reply:?}"
    );
    let home = AccountEnv::for_account(&protocol::root_dir(), &row)
        .unwrap()
        .unwrap();
    assert_eq!(
        std::fs::read_to_string(home.folder().join("person"))
            .unwrap()
            .trim(),
        "work@example.test"
    );
    assert_eq!(test.store.accounts().unwrap(), [row]);
    std::fs::remove_dir_all(home.folder()).unwrap();
}

#[tokio::test]
async fn a_new_default_config_cannot_leave_a_slot_using_the_previous_settings() {
    let mut t = Login::new();
    let row = t.store.add_account("claude", "Work").unwrap();
    let home = AccountEnv::for_account(&t.dir, &row).unwrap().unwrap();
    for name in ["first", "second"] {
        let source = t.dir.join(name);
        std::fs::create_dir(&source).unwrap();
        std::fs::write(source.join("settings.json"), name).unwrap();
        t.env
            .insert("CLAUDE_CONFIG_DIR".into(), source.into_os_string());
        home.prepare_claude(&t.env).await.unwrap();
        assert_eq!(
            std::fs::read_to_string(home.folder().join("settings.json")).unwrap(),
            name
        );
    }
    let source = t.dir.join("second/.claude.json");
    std::fs::write(&source, "{}").unwrap();
    std::os::unix::fs::symlink(&source, home.folder().join(".claude.json")).unwrap();
    assert!(home.prepare_claude(&t.env).await.is_err());
    assert_eq!(std::fs::read_to_string(source).unwrap(), "{}");
}

#[tokio::test]
async fn settings_created_in_a_slot_before_default_are_kept_when_sharing_starts() {
    let t = Login::new();
    let row = t.store.add_account("claude", "Work").unwrap();
    let home = AccountEnv::for_account(&t.dir, &row).unwrap().unwrap();
    let entry = home.folder().join("settings.json");
    std::fs::write(&entry, "earlier slot settings").unwrap();
    home.prepare_claude(&t.env).await.unwrap();
    assert_eq!(
        std::fs::read_to_string(&entry).unwrap(),
        "earlier slot settings"
    );
    let dir = t.dir.join(".claude");
    std::fs::create_dir(&dir).unwrap();
    std::fs::write(dir.join("settings.json"), "shared settings").unwrap();
    home.prepare_claude(&t.env).await.unwrap();
    assert_eq!(
        std::fs::read_link(&entry).unwrap(),
        dir.join("settings.json")
    );
    assert_eq!(
        std::fs::read_to_string(home.folder().join(".codeconnect-local/settings.json")).unwrap(),
        "earlier slot settings"
    );
}

#[tokio::test]
async fn named_claude_shares_only_portable_settings_and_project_decisions() {
    let t = Login::new();
    let root = &t.dir;
    let own = root.join(".claude");
    std::fs::create_dir(&own).unwrap();
    for file in [
        "settings.json",
        "settings.local.json",
        "CLAUDE.md",
        "history.jsonl",
        ".credentials.json",
    ] {
        std::fs::write(own.join(file), "fixture").unwrap();
    }
    for name in [
        "agents",
        "commands",
        "skills",
        "output-styles",
        "plugins",
        "hooks",
        "projects",
        "file-history",
    ] {
        std::fs::create_dir(own.join(name)).unwrap();
    }
    let row = t.store.add_account("claude", "Work").unwrap();
    let home = AccountEnv::for_account(root, &row).unwrap().unwrap();
    let target = home.folder().join(".claude.json");
    let source = root.join(".claude.json");
    let settings = serde_json::json!({"oauthAccount":{"accountUuid":"D"},"mcpServers":{"global":{}},"projects":{"/work":{"hasTrustDialogAccepted":true,"mcpServers":{"local":{}},"disabledMcpjsonServers":["x"],"unrelated":42}}});
    std::fs::write(&source, settings.to_string()).unwrap();
    std::fs::write(
        &target,
        r#"{"oauthAccount":{"accountUuid":"X"},"projects":{"/work":{"visits":7}}}"#,
    )
    .unwrap();
    home.prepare_claude(&t.env).await.unwrap();
    for name in [
        "settings.json",
        "settings.local.json",
        "CLAUDE.md",
        "agents",
        "commands",
        "skills",
        "output-styles",
        "plugins",
    ] {
        assert_eq!(
            std::fs::read_link(home.folder().join(name)).unwrap(),
            own.join(name)
        );
    }
    for name in ["history.jsonl", "hooks", "projects", "file-history"] {
        assert!(missing_file(&home.folder().join(name)));
    }
    assert!(!home.folder().join(".credentials.json").exists());
    let read =
        || serde_json::from_slice::<serde_json::Value>(&std::fs::read(&target).unwrap()).unwrap();
    let v = read();
    assert_eq!(v["oauthAccount"]["accountUuid"], "X");
    assert_eq!(v["mcpServers"], settings["mcpServers"]);
    assert_eq!(
        v["projects"]["/work"],
        serde_json::json!({"visits":7,"mcpServers":{"local":{}},"hasTrustDialogAccepted":true,"disabledMcpjsonServers":["x"]})
    );
    let stat = || std::fs::metadata(&target).unwrap();
    assert_eq!(stat().permissions().mode() & 0o777, 0o600);
    let modified = stat().modified().unwrap();
    home.prepare_claude(&t.env).await.unwrap();
    assert_eq!(stat().modified().unwrap(), modified);
    std::fs::write(source, "{}").unwrap();
    home.prepare_claude(&t.env).await.unwrap();
    assert!(read().get("mcpServers").is_none());
    assert_eq!(read()["projects"]["/work"], serde_json::json!({"visits":7}));
}

#[test]
fn existing_claude_duplicates_stay_visible_and_legacy_rows_do_not_bind_twice() {
    let test = Login::new();
    let first = test.store.add_account("claude", "First").unwrap();
    let second = test.store.add_account("claude", "Second").unwrap();
    for row in [&first, &second] {
        test.store
            .bind_account(row, "person", "person@example.test")
            .unwrap();
    }
    assert_eq!(
        test.store
            .accounts()
            .unwrap()
            .iter()
            .filter(|r| r.provider_id.is_some())
            .count(),
        1
    );
    let facts = Facts::default();
    let live = serde_json::json!({"provider_id":"person","email":"current@example.test","read_at":"today"});
    for key in [&first.id, &second.id] {
        facts.read(key, Some(serde_json::from_value(live.clone()).unwrap()));
    }
    let listing = serde_json::to_value(facts.told(listing(&test.store, None))).unwrap();
    assert_eq!(listing["accounts"].as_array().unwrap().len(), 2);
    assert_eq!(
        listing["accounts"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|row| row["same_as"].is_string())
            .count(),
        1
    );
}

#[tokio::test]
async fn claude_waits_for_the_identity_written_during_initialize() {
    let _env = crate::ProcessEnvRead::take();
    let test = Login::new();
    let row = test.store.add_account("claude", "Personal").unwrap();
    let home = AccountEnv::for_account(&test.dir, &row).unwrap().unwrap();
    std::fs::write(&test.claude, r#"#!/bin/sh
if [ "$1" = auth ]; then
    if [ -f "$CLAUDE_CONFIG_DIR/.claude.json" ]; then echo '{"loggedIn":true,"email":"late@example.test"}'; else echo '{"loggedIn":true}'; fi
    exit
fi
read -r request || exit 1
sleep 0.05
echo '{"oauthAccount":{"accountUuid":"fixture","emailAddress":"late@example.test"}}' > "$CLAUDE_CONFIG_DIR/.claude.json"
exec sleep 8
"#).unwrap();
    let facts = read_claude_facts(&test.env, &home, &test.claude)
        .await
        .unwrap();
    assert_eq!(facts.provider_id.as_deref(), Some("fixture"));
    assert_eq!(facts.email.as_deref(), Some("late@example.test"));
}

#[test]
fn reopening_a_legacy_slot_detaches_its_external_links_at_the_slot() {
    let t = Login::new();
    let external = t.dir.join("outside");
    std::fs::write(&external, "untouched").unwrap();
    for (agent, credential) in [
        ("qwen-code", "subscription_credentials.json"),
        ("opencode", "opencode/auth.json"),
        ("claude", ".claude.json"),
        ("codex", "auth.json"),
        ("grok", "auth.json"),
    ] {
        let row = t.store.add_account(agent, "Personal").unwrap();
        let home = AccountEnv::for_account(&t.dir, &row).unwrap().unwrap();
        let path = home.folder().join(credential);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::os::unix::fs::symlink(&external, &path).unwrap();
        AccountEnv::for_account(&t.dir, &row).unwrap().unwrap();
        assert!(missing_file(&path), "{agent}");
        assert_eq!(std::fs::read_to_string(&external).unwrap(), "untouched");
    }
}

#[test]
fn agy_usage_refuses_a_home_pointing_outside_the_slot() {
    let t = Login::new();
    let folder = t.dir.join("slot");
    let home = folder.join(".home");
    std::fs::create_dir_all(&home).unwrap();
    std::os::unix::fs::symlink(&t.dir, home.join(".gemini")).unwrap();
    assert!(agy_print_home(&folder).is_err());
}

/// Grok Build 2 saves its Cursor sign-in with no email (`"email": null`, 2.0.15): the account is added, kept by its
/// Cursor user id, with no email.
#[tokio::test]
async fn a_grok_build_2_cursor_account_is_kept_by_its_user_id() {
    let t = Login::new();
    let grok = t.dir.join("stand-in-grok");
    std::fs::write(
        &grok,
        r#"#!/bin/sh
case "$1" in
  --version) echo 'grok 2.0.15 (f5c6f2a85b5a, public 1.0.106) [unified]' ;;
  login) printf '%s' '{"cursor::session":{"auth_mode":"oidc","email":null,"expires_at":"2999-01-01T00:00:00Z","key":"k","refresh_token":"r","user_id":"user_01"}}' > "$GROK_HOME/auth.json" ;;
esac
"#,
    )
    .unwrap();
    std::fs::set_permissions(&grok, std::fs::Permissions::from_mode(0o700)).unwrap();
    let acp = [(protocol::acp::AcpProvider::Grok, grok)];
    let reply = staged_login(
        &t.store,
        &t.signs,
        &t.env,
        Agents {
            acp: &acp,
            ..Agents::default()
        },
        ClientMessage::AddAccount {
            in_app: true,
            method: None,
            request_id: "r".into(),
            agent: AgentKind::Acp(protocol::acp::AcpProvider::Grok),
            label: String::new(),
        },
        SIGN_IN_WAIT,
        None,
    )
    .await;
    let rows = t.store.accounts().unwrap();
    for row in &rows {
        if let Some(home) = AccountEnv::for_account(&protocol::root_dir(), row).unwrap() {
            let _ = std::fs::remove_dir_all(home.folder());
        }
    }
    assert!(matches!(reply, ServerMessage::Accounts { .. }), "{reply:?}");
    assert_eq!(
        rows.iter()
            .map(|row| (row.provider_id.as_deref(), row.email.as_deref()))
            .collect::<Vec<_>>(),
        [(Some("user_01"), None)]
    );
}

/// The Cursor sign-in names no email, so the account's is the one Grok Build 2 itself reports in `grok about --json`
/// (`userEmail`, 2.0.15), taken at sign-in.
#[tokio::test]
async fn a_grok_build_2_cursor_account_takes_its_email_from_grok_about() {
    let t = Login::new();
    let grok = t.dir.join("stand-in-grok-about");
    std::fs::write(
        &grok,
        r#"#!/bin/sh
case "$1" in
  --version) echo 'grok 2.0.15 (f5c6f2a85b5a, public 1.0.106) [unified]' ;;
  login) printf '%s' '{"cursor::session":{"auth_mode":"oidc","email":null,"expires_at":"2999-01-01T00:00:00Z","key":"k","refresh_token":"r","user_id":"user_02"}}' > "$GROK_HOME/auth.json" ;;
  about) [ "$2" = "--json" ] && printf '%s' '{"cliVersion":"2.0.15","latestStatus":"unavailable","latestVersion":null,"agentHost":null,"model":"Auto","subscriptionTier":"Pro","osPlatform":"darwin","osArch":"arm64","userEmail":"person@example.test","terminalProgram":"unknown","shell":"zsh","lastRequestId":null}' ;;
esac
"#,
    )
    .unwrap();
    std::fs::set_permissions(&grok, std::fs::Permissions::from_mode(0o700)).unwrap();
    let acp = [(protocol::acp::AcpProvider::Grok, grok)];
    let reply = staged_login(
        &t.store,
        &t.signs,
        &t.env,
        Agents {
            acp: &acp,
            ..Agents::default()
        },
        ClientMessage::AddAccount {
            in_app: true,
            method: None,
            request_id: "r".into(),
            agent: AgentKind::Acp(protocol::acp::AcpProvider::Grok),
            label: String::new(),
        },
        SIGN_IN_WAIT,
        None,
    )
    .await;
    let rows = t.store.accounts().unwrap();
    for row in &rows {
        if let Some(home) = AccountEnv::for_account(&protocol::root_dir(), row).unwrap() {
            let _ = std::fs::remove_dir_all(home.folder());
        }
    }
    assert!(matches!(reply, ServerMessage::Accounts { .. }), "{reply:?}");
    assert_eq!(
        rows.iter()
            .map(|row| (row.provider_id.as_deref(), row.email.as_deref()))
            .collect::<Vec<_>>(),
        [(Some("user_02"), Some("person@example.test"))]
    );
}

/// A Grok Build 2 session lives in `agent-host/sessions/<id>/`, and another account's Grok Build 2 reopens it from its
/// conversation and the record that names it (2.0.15): those two follow an account switch, its locks and the other
/// sessions do not.
#[tokio::test]
async fn a_grok_build_2_session_follows_an_account_switch() {
    let t = Login::new();
    let kind = AgentKind::from_str_lossy("grok");
    let slot = |name| {
        let row = t.store.add_account("grok", name).unwrap();
        AccountEnv::for_account(&t.dir, &row).unwrap().unwrap()
    };
    let from = slot("A");
    let to = slot("B");
    let id = "54ceaa3d-14d9-4316-882b-4996e9fbb172";
    let dir = Path::new("agent-host/sessions").join(id);
    let source = from.folder().join(&dir);
    std::fs::create_dir_all(&source).unwrap();
    for (name, body) in [
        ("session.sqlite", "conversation"),
        ("meta.json", "{}"),
        ("usage.json.lock", ""),
    ] {
        std::fs::write(source.join(name), body).unwrap();
    }
    let other = from.folder().join("agent-host/sessions/other");
    std::fs::create_dir_all(&other).unwrap();
    std::fs::write(other.join("session.sqlite"), "other conversation").unwrap();
    carry_transcript(
        Some(&from),
        Some(&to),
        Transcript {
            agent: &kind,
            id,
            program: &t.claude,
            cwd: Path::new("/tmp"),
        },
        &t.env,
    )
    .await
    .unwrap();
    let carried = to.folder().join(&dir);
    assert_eq!(
        std::fs::read_to_string(carried.join("session.sqlite"))
            .ok()
            .as_deref(),
        Some("conversation")
    );
    assert_eq!(
        std::fs::read_to_string(carried.join("meta.json")).unwrap(),
        "{}"
    );
    assert!(!carried.join("usage.json.lock").exists());
    assert!(!to.folder().join("agent-host/sessions/other").exists());
}

#[tokio::test]
async fn only_the_requested_conversation_follows_an_account_switch() {
    let t = Login::new();
    for (codex, dir, name) in [
        (true, "sessions/2026/12/06", "rollout-stamp-thread.jsonl"),
        (false, "projects/project", "thread.jsonl"),
    ] {
        let agent = if codex {
            AgentKind::Codex
        } else {
            AgentKind::Claude
        };
        let slot = |name| {
            let row = t.store.add_account(agent.as_str(), name).unwrap();
            AccountEnv::for_account(&t.dir, &row).unwrap().unwrap()
        };
        let from = slot("A");
        let to = slot("B");
        let transfer = || {
            carry_transcript(
                Some(&from),
                Some(&to),
                Transcript {
                    agent: &agent,
                    id: "thread",
                    program: &t.claude,
                    cwd: Path::new("/tmp"),
                },
                &t.env,
            )
        };
        let source = from.folder().join(dir);
        std::fs::create_dir_all(&source).unwrap();
        std::fs::write(source.join(name), b"first message").unwrap();
        std::fs::write(source.join("other.jsonl"), b"other conversation").unwrap();
        transfer().await.unwrap();
        assert_eq!(
            std::fs::read(to.folder().join(dir).join(name)).unwrap(),
            b"first message"
        );
        assert!(!to.folder().join(dir).join("other.jsonl").exists());
        std::fs::write(source.join(name), b"latest message").unwrap();
        transfer().await.unwrap();
        assert_eq!(
            std::fs::read(to.folder().join(dir).join(name)).unwrap(),
            b"latest message"
        );
        std::fs::remove_file(source.join(name)).unwrap();
        std::os::unix::fs::symlink(source.join("other.jsonl"), source.join(name)).unwrap();
        assert!(transfer().await.is_err());
        assert_eq!(
            std::fs::read(to.folder().join(dir).join(name)).unwrap(),
            b"latest message"
        );
    }
}

#[tokio::test]
async fn upgraded_runs_find_their_own_conversation_after_the_history_link_is_gone() {
    let t = Login::new();
    let mut missing = Vec::new();
    for (agent, home, folder, file) in [
        (
            "codex",
            ".codex",
            "sessions",
            "2026/12/01/rollout-stamp-old.jsonl",
        ),
        ("claude", ".claude", "projects", "work/old.jsonl"),
        (
            "antigravity",
            ".gemini",
            "antigravity-cli",
            "conversations/old.db",
        ),
        ("grok", ".grok", "sessions", "work/old/chat_history.jsonl"),
        (
            "omp",
            ".omp/agent",
            "sessions",
            "work/2026-12-01T01-00-00_legacy.jsonl",
        ),
        ("qwen-code", ".qwen", "projects", "work/chats/old.jsonl"),
    ] {
        let sid = if agent == "omp" { "legacy" } else { "old" };
        let source = t.dir.join(home).join(folder);
        let transcript = source.join(file);
        std::fs::create_dir_all(transcript.parent().unwrap()).unwrap();
        std::fs::write(&transcript, "first message").unwrap();
        std::fs::write(source.join("auth.json"), "untouched").unwrap();
        for linked in [true, false] {
            let row = t
                .store
                .add_account(agent, if linked { "A" } else { "B" })
                .unwrap();
            let slot = AccountEnv::for_account(&t.dir, &row).unwrap().unwrap();
            let key = protocol::uid::new().unwrap();
            let kind = AgentKind::from_str_lossy(agent);
            let run = crate::store::SessionRow {
                session_uid: key.clone(),
                session_id: key.clone(),
                cwd: t.dir.display().to_string(),
                claude_session_id: Some(sid.into()),
                transcript_path: None,
                lifecycle: protocol::event::Lifecycle::Starting,
                created_at: "then".into(),
                updated_at: "then".into(),
                agent: kind.clone(),
                codex_thread_id: None,
            };
            t.store
                .begin_run(
                    &run,
                    &key,
                    None,
                    linked.then_some((&*row.id, &*row.slot_id)),
                )
                .unwrap();
            if linked {
                std::os::unix::fs::symlink(&source, slot.folder().join(folder)).unwrap();
            }
            let next = AccountEnv::for_account(&t.dir, &row).unwrap().unwrap();
            let previous = AccountEnv::for_session(&t.store, &t.dir, &kind, &key).unwrap();
            carry_transcript(
                previous.as_ref(),
                Some(&next),
                Transcript {
                    agent: &kind,
                    id: sid,
                    program: &t.claude,
                    cwd: Path::new("/tmp"),
                },
                &t.env,
            )
            .await
            .unwrap();
            let dst = next.folder().join(folder).join(file);
            if std::fs::read_to_string(&dst).as_deref().ok() != Some("first message") {
                missing.push(format!(
                    "{agent}/{}",
                    if linked { "linked" } else { "unassigned" }
                ));
                continue;
            }
            std::fs::write(&dst, "later turn").unwrap();
            carry_transcript(
                previous.as_ref(),
                Some(&next),
                Transcript {
                    agent: &kind,
                    id: sid,
                    program: &t.claude,
                    cwd: Path::new("/tmp"),
                },
                &t.env,
            )
            .await
            .unwrap();
            assert_eq!(std::fs::read_to_string(dst).unwrap(), "later turn");
            assert!(!next.folder().join(folder).join("auth.json").exists());
            assert_eq!(
                std::fs::read_to_string(&transcript).unwrap(),
                "first message"
            );
        }
    }
    assert!(
        missing.is_empty(),
        "missing transcripts: {}",
        missing.join(", ")
    );
}

#[tokio::test]
async fn remove_without_the_agent_clears_only_that_slots_credentials() {
    let _env = crate::ProcessEnvRead::take();
    let t = Login::new();
    let mut refused = Vec::new();
    for (agent, names) in [
        ("codex", &["auth.json"][..]),
        ("grok", &["auth.json", "mcp_credentials.json"]),
        ("antigravity", &["antigravity-cli/antigravity-oauth-token"]),
    ] {
        let row = t.store.add_account(agent, "A").unwrap();
        let home = AccountEnv::for_account(&protocol::root_dir(), &row)
            .unwrap()
            .unwrap();
        for name in names {
            let f = home.folder().join(name);
            std::fs::create_dir_all(f.parent().unwrap()).unwrap();
            std::fs::write(f, "synthetic").unwrap();
        }
        let history = home.folder().join("history.jsonl");
        std::fs::write(&history, "history").unwrap();
        let reply = remove_with(
            &t.store,
            &t.signs,
            &t.env,
            Agents::default(),
            "remove".into(),
            row.id.clone(),
        )
        .await;
        if !matches!(reply, ServerMessage::Accounts { .. }) {
            refused.push(agent);
            continue;
        }
        assert!(names.iter().all(|n| missing_file(&home.folder().join(n))));
        assert!(t.store.accounts().unwrap().iter().all(|a| a.id != row.id));
        assert_eq!(std::fs::read_to_string(history).unwrap(), "history");
    }
    assert!(
        refused.is_empty(),
        "removal refused: {}",
        refused.join(", ")
    );
}

/// OpenCode 1.x moves a session with `export` and `import`; 2.x with `session export` and `session import`, each run on
/// a server of its own (`--standalone` after the command's words), the import in the session's own directory, and
/// refuses the 1.x commands.
#[tokio::test]
async fn an_opencode_relaunch_imports_only_the_requested_database_session() {
    for (version, export, import) in [
        ("1.19.6", "export ses_old", "import /dev/stdin"),
        (
            "opencode v2.4.6",
            "session export --standalone ses_old",
            "session import --standalone --directory /tmp /dev/stdin",
        ),
    ] {
        let t = Login::new();
        let agent = AgentKind::from_str_lossy("opencode");
        let id = "ses_old";
        let row = t.store.add_account("opencode", "Work").unwrap();
        let next = AccountEnv::for_account(&t.dir, &row).unwrap().unwrap();
        let external = t.dir.join(".local/share/opencode");
        std::fs::create_dir_all(&external).unwrap();
        let db = rusqlite::Connection::open(external.join("opencode.db")).unwrap();
        db.execute_batch(
            "CREATE TABLE session(id TEXT); INSERT INTO session VALUES ('ses_old'),('ses_other');",
        )
        .unwrap();
        let fixture = t.dir.join("selected.db");
        rusqlite::Connection::open(&fixture)
            .unwrap()
            .execute_batch("CREATE TABLE session(id TEXT); INSERT INTO session VALUES ('ses_old');")
            .unwrap();
        let program = t.dir.join("opencode");
        std::fs::write(
            &program,
            format!(
                r#"#!/bin/sh
set -eu
printf '%s\n' "$*" >> "$0.argv"
case "$*" in
 --version) echo '{version}' ;;
 '{export}') test "$OPENCODE_DB" = "$HOME/.local/share/opencode/opencode.db"
         printf '%s\n' '{{"info":{{"id":"ses_old"}},"messages":[]}}' ;;
 '{import}') /usr/bin/grep -Fq '{{"info":{{"id":"ses_old"}},"messages":[]}}' /dev/stdin
         mkdir -p "$XDG_DATA_HOME/opencode"
         cp "$HOME/selected.db" "$XDG_DATA_HOME/opencode/opencode.db" ;;
 *) exit 2 ;;
esac
"#
            ),
        )
        .unwrap();
        std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o700)).unwrap();
        let moved = carry_transcript(
            None,
            Some(&next),
            Transcript {
                agent: &agent,
                id,
                program: &program,
                cwd: Path::new("/tmp"),
            },
            &t.env,
        )
        .await;
        let asked = std::fs::read_to_string(program.with_extension("argv")).unwrap_or_default();
        assert!(
            asked.lines().any(|line| line == export) && asked.lines().any(|line| line == import),
            "{version}: {asked:?}"
        );
        moved.unwrap();
        let target = next.folder().join("opencode/opencode.db");
        assert!(
            target.is_file(),
            "selected OpenCode session missing from target"
        );
        let target = rusqlite::Connection::open(target).unwrap();
        assert_eq!(
            target
                .query_row("SELECT id FROM session", [], |r| r.get::<_, String>(0))
                .unwrap(),
            id
        );
        assert_eq!(
            target
                .query_row("SELECT count(*) FROM session", [], |r| r.get::<_, i32>(0))
                .unwrap(),
            1
        );
        assert_eq!(
            db.query_row("SELECT count(*) FROM session", [], |r| r.get::<_, i32>(0))
                .unwrap(),
            2
        );
    }
}

#[test]
fn antigravity_history_never_copies_a_linked_credential() {
    let t = Login::new();
    let source = t.dir.join("source");
    let target = t.dir.join("target");
    let conversations = source.join("antigravity-cli/conversations");
    let brain = source.join("antigravity-cli/brain");
    let other = t.dir.join("external");
    for p in [&conversations, &brain, &other, &target] {
        std::fs::create_dir_all(p).unwrap();
    }
    std::fs::write(conversations.join("old.db"), "conversation").unwrap();
    let secret = t.dir.join("auth.json");
    std::fs::write(&secret, "private").unwrap();
    std::fs::hard_link(&secret, brain.join("old.pbtxt")).unwrap();
    let _ = carry_agy_session(&source, &target, "old");
    assert!(
        !target.join("antigravity-cli/brain/old.pbtxt").exists(),
        "linked credential was copied"
    );
    std::fs::remove_file(brain.join("old.pbtxt")).unwrap();
    std::fs::write(other.join("old.db"), "untouched").unwrap();
    let conversations = target.join("antigravity-cli/conversations");
    if conversations.exists() {
        std::fs::remove_dir_all(&conversations).unwrap();
    }
    std::os::unix::fs::symlink(&other, target.join("antigravity-cli/conversations")).unwrap();
    assert!(carry_agy_session(&source, &target, "old").is_err());
    assert_eq!(
        std::fs::read_to_string(other.join("old.db")).unwrap(),
        "untouched"
    );
}

#[tokio::test]
async fn antigravity_waits_for_the_browser_even_when_models_are_available() {
    let _env = crate::ProcessEnvRead::take();
    let test = Login::new();
    let agy = test.dir.join("agy");
    std::fs::write(&agy, r#"#!/bin/sh
if [ "$1 $2" = "acp --login" ]; then
    [ "$4" = "$GEMINI_HOME" ] && [ "$AGY_CLI_FORCE_FILE_TOKEN_STORAGE" = 1 ] && [ -n "$SSH_CONNECTION" ] || exit 1
    [ "$HOME/.gemini" -ef "$4" ] || exit 1
    echo 'https://accounts.google.com/o/oauth2/auth?response_type=code&state=test&redirect_uri=https%3A%2F%2Fantigravity.google%2Foauth-callback'
    read -r answer && [ "$answer" = "fixture-code" ] || exit 1
    exit 0
fi
echo '{"models":[{"id":"available"}]}'
"#).unwrap();
    std::fs::set_permissions(&agy, std::fs::Permissions::from_mode(0o700)).unwrap();
    let (replies, mut events) = tokio::sync::mpsc::unbounded_channel();
    let (mut input, flow) = LoginInput::new("a".into(), replies, false);
    let login = staged_login(
        &test.store,
        &test.signs,
        &test.env,
        Agents {
            agy: Some(&agy),
            ..Agents::default()
        },
        ClientMessage::AddAccount {
            request_id: "a".into(),
            agent: AgentKind::ANTIGRAVITY,
            label: String::new(),
            method: None,
            in_app: true,
        },
        Duration::from_secs(8),
        Some(flow),
    );
    let answer = async {
        let frame = events.recv().await.expect("browser prompt");
        assert!(matches!(
            frame,
            ServerMessage::AccountLoginStarted {
                needs_code: true,
                ..
            }
        ));
        assert!(test.store.accounts().unwrap().is_empty());
        input.submit("https://antigravity.google/oauth-callback?code=x&state=WRONG".into());
        let retry = events.recv().await.expect("correctable paste");
        assert!(matches!(
            retry,
            ServerMessage::AccountLoginStarted { request_id, needs_code: true, hint, .. }
                if request_id == "a" && hint == "This URL belongs to another sign-in."
        ));
        assert!(test.store.accounts().unwrap().is_empty());
        input.submit("fixture-code".into());
        // Retain the connection until the login ends.
    };
    let (result, ()) = tokio::join!(login, answer);
    assert!(
        matches!(result, ServerMessage::AccountsRefused { message, .. } if message.contains("did not save"))
    );
    assert!(test.store.accounts().unwrap().is_empty());
    assert!(test.store.slots_to_clean().unwrap().is_empty());
}

#[tokio::test]
async fn a_minor_83_codex_binding_reconnects_in_place_and_blocks_a_duplicate_add() {
    let _env = crate::ProcessEnvRead::take();
    let test = Login::new();
    let codex = super::tests::stand_in_codex(&test.dir);
    let agents = Agents {
        codex: Some(&codex),
        ..Agents::default()
    };
    let original = test.store.add_account("codex", "Personal").unwrap();
    let email = "same@example.test";
    test.store.bind_account(&original, email, email).unwrap();
    let home = AccountEnv::for_account(&protocol::root_dir(), &original)
        .unwrap()
        .unwrap();
    std::fs::write(home.folder().join("auth.json"), "{}").unwrap();
    std::fs::write(test.dir.join("same"), "").unwrap();
    let add = ClientMessage::AddAccount {
        request_id: "add".into(),
        agent: AgentKind::Codex,
        label: String::new(),
        method: None,
        in_app: true,
    };
    let refused = staged_login(
        &test.store,
        &test.signs,
        &test.env,
        agents,
        add,
        SIGN_IN_WAIT,
        None,
    )
    .await;
    assert!(matches!(refused, ServerMessage::AccountsRefused { .. }));
    assert!(home.folder().join("auth.json").is_file());
    assert_eq!(test.store.accounts().unwrap().len(), 1);
    let reconnect = ClientMessage::SignInAccount {
        request_id: "reconnect".into(),
        account_id: original.id.clone(),
        method: None,
        in_app: true,
    };
    let reply = staged_login(
        &test.store,
        &test.signs,
        &test.env,
        agents,
        reconnect,
        SIGN_IN_WAIT,
        None,
    )
    .await;
    assert!(
        matches!(reply, ServerMessage::Accounts { signed_in_account_id: Some(ref id), .. } if id == &original.id),
        "{reply:?}"
    );
    let current = test.store.accounts().unwrap().pop().unwrap();
    assert_eq!(current.email.as_deref(), Some(email));
    assert_eq!(current.provider_id.as_deref(), Some("subject-same"));
    assert_ne!(current.slot_id, original.slot_id);
    for row in [&original, &current] {
        let dir = AccountEnv::for_account(&protocol::root_dir(), row)
            .unwrap()
            .unwrap();
        let _ = std::fs::remove_dir_all(dir.folder());
    }
}

#[tokio::test(flavor = "current_thread")]
async fn an_exited_login_delivers_the_link_still_in_its_pipe() {
    let _env = crate::ProcessEnvRead::take();
    let test = Login::new();
    let row = test.store.add_account("codex", "Work").unwrap();
    let home = AccountEnv::for_account(&test.dir, &row).unwrap().unwrap();
    let cli = test.dir.join("device-login");
    std::fs::write(&cli, "#!/bin/sh\necho $$ > child.pid\nprintf 'https://auth.openai.com/codex/device\\nTEST-CODE\\n'\n").unwrap();
    std::fs::set_permissions(&cli, std::fs::Permissions::from_mode(0o700)).unwrap();
    let (replies, mut frames) = tokio::sync::mpsc::unbounded_channel();
    let (_input, flow) = LoginInput::new("fast".into(), replies, false);
    let task = login_in_slot(
        &test.store,
        &test.signs,
        &test.env,
        &cli,
        "fast".into(),
        &row,
        &home,
        Duration::from_secs(5),
        Some(flow.prompt),
        &[],
    )
    .await
    .unwrap();

    // Keep this single runtime thread busy until the child is waitable. Its output is
    // already in the OS pipe when the supervisor first polls the exit and read futures.
    let deadline = std::time::Instant::now() + Duration::from_secs(3);
    loop {
        let pid = std::fs::read_to_string(home.folder().join("child.pid"))
            .ok()
            .and_then(|s| s.trim().parse().ok());
        if pid.is_some_and(|p| protocol::proc_identity::is_zombie(p) == Some(true)) {
            break;
        }
        assert!(std::time::Instant::now() < deadline, "fixture did not exit");
        std::thread::sleep(Duration::from_millis(1));
    }
    task.await.unwrap().unwrap();
    assert!(
        matches!(frames.try_recv(), Ok(ServerMessage::AccountLoginStarted { request_id, .. }) if request_id == "fast")
    );
}

/// OpenCode 1's Copilot sign-in asks the GitHub deployment type, GitHub.com chosen already: a return answers it.
#[tokio::test]
async fn opencode_answers_the_github_deployment_type_with_a_return() {
    let _env = crate::ProcessEnvRead::take();
    let test = Login::new();
    let row = test.store.add_account("opencode", "Work").unwrap();
    let home = AccountEnv::for_account(&test.dir, &row).unwrap().unwrap();
    let cli = test.dir.join("opencode");
    std::fs::write(
        &cli,
        "#!/bin/sh\nprintf '◆  Select GitHub deployment type\\n│  ● GitHub.com (Public)\\n'\n\
         [ \"$(/usr/bin/head -c 1)\" = \"$(printf '\\r')\" ] || exit 3\n\
         printf '●  Go to: https://github.com/login/device\\n│\\n●  Enter code: D934-77DC\\n'\n",
    )
    .unwrap();
    std::fs::set_permissions(&cli, std::fs::Permissions::from_mode(0o700)).unwrap();
    let (replies, mut frames) = tokio::sync::mpsc::unbounded_channel();
    let (_input, flow) = LoginInput::new("r".into(), replies, false);
    let task = login_in_slot(
        &test.store,
        &test.signs,
        &test.env,
        &cli,
        "r".into(),
        &row,
        &home,
        Duration::from_secs(5),
        Some(flow.prompt),
        &[],
    )
    .await
    .unwrap();
    task.await.unwrap().unwrap();
    assert!(matches!(
        frames.try_recv(),
        Ok(ServerMessage::AccountLoginStarted { link, user_code: Some(code), .. })
            if link.expose() == "https://github.com/login/device" && code.expose() == "D934-77DC"
    ));
}

/// An OpenCode account (2.x) is named by what OpenCode keeps of it, with no request; signing in again keeps the
/// account's subscription whatever the client asks; 1.x refuses an OpenCode account before running anything.
#[tokio::test]
async fn opencode_signs_in_to_the_chosen_subscription_and_again_to_the_accounts_own() {
    let _env = crate::ProcessEnvRead::take();
    let test = Login::new();
    rusqlite::Connection::open(test.dir.join("credential.db"))
        .unwrap()
        .execute_batch(
            r#"CREATE TABLE credential(id TEXT PRIMARY KEY, integration_id TEXT, label TEXT, value TEXT,
                connector_id TEXT, method_id TEXT, active INTEGER, time_created INTEGER, time_updated INTEGER);
               INSERT INTO credential VALUES ('c1', 'opencode', 'OpenCode', '{"type":"oauth","access":"a","refresh":"r",
                "expires":1,"metadata":{"server":"https://opencode.ai","accountID":"acc1","email":"person@example.test",
                "orgID":"o1","orgName":"Org"}}', NULL, 'device', 1, 1, 1);"#,
        )
        .unwrap();
    let path = test.dir.join("opencode");
    std::fs::write(
        &path,
        r#"#!/bin/sh
printf '%s\n' "$*" >> "$0.argv"
case "$*" in
 *--version*) cat "$0.version" ;;
 'auth login opencode --method device --standalone')
    printf '●  Enter code: GBTB-QTFM\n│\n●  https://opencode.ai/console/device?user_code=GBTB-QTFM&client_id=opencode-cli\n'
    mkdir -p "$XDG_DATA_HOME/opencode"
    cp "$HOME/credential.db" "$XDG_DATA_HOME/opencode/opencode.db" ;;
 *) exit 2 ;;
esac
"#,
    )
    .unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
    let programs = [(protocol::acp::AcpProvider::OpenCode, path.clone())];
    let agents = Agents {
        acp: &programs,
        ..Agents::default()
    };
    let (store, signs, env) = (&test.store, &test.signs, &test.env);
    let sign_in = |message: ClientMessage| async move {
        let (send, _frames) = tokio::sync::mpsc::unbounded_channel();
        let (_input, flow) = LoginInput::new("r".into(), send, true);
        staged_login(
            store,
            signs,
            env,
            agents,
            message,
            Duration::from_secs(10),
            Some(flow),
        )
        .await
    };
    let add = |method: &str| ClientMessage::AddAccount {
        request_id: "r".into(),
        in_app: true,
        method: Some(method.into()),
        agent: AgentKind::Acp(protocol::acp::AcpProvider::OpenCode),
        label: String::new(),
    };
    let again = |account_id: &str| ClientMessage::SignInAccount {
        request_id: "r".into(),
        in_app: true,
        method: Some("openai-codex".into()),
        account_id: account_id.into(),
    };
    let asked = || std::fs::read_to_string(path.with_extension("argv")).unwrap_or_default();

    std::fs::write(path.with_extension("version"), "1.19.6\n").unwrap();
    let reply = sign_in(add("opencode")).await;
    assert!(
        matches!(&reply, ServerMessage::AccountsRefused { message, .. }
            if message == "OpenCode account needs OpenCode 2. Update OpenCode, then try again."),
        "{reply:?}"
    );
    assert!(!asked().contains("auth"), "{}", asked());

    std::fs::write(path.with_extension("version"), "opencode v2.4.6\n").unwrap();
    let reply = sign_in(add("opencode")).await;
    assert!(matches!(reply, ServerMessage::Accounts { .. }), "{reply:?}");
    let row = test.store.accounts().unwrap().pop().unwrap();
    assert_eq!(
        (row.provider_id.as_deref(), row.email.as_deref()),
        (Some("opencode:acc1"), Some("person@example.test"))
    );
    let reply = sign_in(again(&row.id)).await;
    assert!(matches!(reply, ServerMessage::Accounts { .. }), "{reply:?}");

    let copilot = test.store.add_account("opencode", "Copilot").unwrap();
    test.store
        .bind_account(&copilot, "github-copilot:1", "person@example.test")
        .unwrap();
    let reply = sign_in(again(&copilot.id)).await;
    assert!(
        matches!(reply, ServerMessage::AccountsRefused { .. }),
        "{reply:?}"
    );
    assert!(
        asked()
            .lines()
            .any(|line| line == "auth login github-copilot --method device --answer deploymentType=github.com --standalone"),
        "{}",
        asked()
    );
    for account in test.store.accounts().unwrap() {
        let home = AccountEnv::for_account(&protocol::root_dir(), &account)
            .unwrap()
            .unwrap();
        let _ = std::fs::remove_dir_all(home.folder());
    }
}

#[tokio::test]
async fn copilot_runs_device_login_on_a_private_terminal() {
    let _env = crate::ProcessEnvRead::take();
    let test = Login::new();
    let path = test.dir.join("copilot");
    std::fs::write(
        &path,
        r#"#!/bin/sh
[ "$*" = "login --device-code --host https://github.com" ] && [ -t 0 ] && [ -t 2 ] || exit 2
[ "$COPILOT_DISABLE_KEYTAR" = 1 ] && [ "$GH_CONFIG_DIR" = "$COPILOT_HOME/gh" ] || exit 3
[ -z "${GH_TOKEN+x}${GITHUB_TOKEN+x}${COPILOT_GITHUB_TOKEN+x}" ] || exit 4
/usr/bin/grep -q '"storeTokenPlaintext":true' "$COPILOT_HOME/settings.json" || exit 5
echo 'https://github.com/login/device ABCD-EFGH' >&2
exit 0
"#,
    )
    .unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
    let mut env = test.env.clone();
    for name in ["GH_TOKEN", "GITHUB_TOKEN", "COPILOT_GITHUB_TOKEN"] {
        env.insert(name.into(), "ambient".into());
    }
    let programs = [(protocol::acp::AcpProvider::Copilot, path)];
    let (send, mut recv) = tokio::sync::mpsc::unbounded_channel();
    let (_input, flow) = LoginInput::new("c".into(), send, true);
    let reply = staged_login(
        &test.store,
        &test.signs,
        &env,
        Agents {
            acp: &programs,
            ..Agents::default()
        },
        ClientMessage::AddAccount {
            agent: AgentKind::Acp(protocol::acp::AcpProvider::Copilot),
            request_id: "c".into(),
            label: String::new(),
            method: None,
            in_app: true,
        },
        Duration::from_secs(5),
        Some(flow),
    )
    .await;
    assert!(
        matches!(recv.try_recv(), Ok(ServerMessage::AccountLoginStarted { user_code:Some(code), needs_code:false,.. }) if code.expose()=="ABCD-EFGH")
    );
    assert!(matches!(reply, ServerMessage::AccountsRefused { .. }));
    assert!(test.store.accounts().unwrap().is_empty());
}

/// **Allowing Claude Code in sandboxes keeps a token beside the account and leaves its sign-in as it is.** The stand-in
/// says and does what `claude setup-token` 2.1.358 did against a stand-in sign-in service: it needs a terminal, takes the
/// pasted code with a Return, prints the token once and ends; after a refused code it says why, moves the cursor
/// down and waits. Of 63 characters or more that come at once without a terminal's paste marks it drops the Return, and
/// a real code has 92. The login shell's files ask a question when they find a terminal, as oh-my-zsh does when an update
/// is due: it is not on the one Claude Code is given, so nothing waits there unseen. They may send their errors elsewhere.
#[tokio::test]
async fn allowing_claude_in_sandboxes_keeps_a_token_beside_the_account() {
    let _env = crate::ProcessEnvRead::take();
    let mut test = Login::new();
    let account = test.add().await;
    let setup = test.dir.join("setup-claude");
    let good = format!("{}#{}", "g".repeat(48), "s".repeat(43));
    std::fs::write(
        &setup,
        r#"#!/bin/bash
[ "$*" = setup-token ] && [ -t 0 ] && [ -t 1 ] || exit 2
stty raw -echo
echo "$CLAUDE_CONFIG_DIR" >> "$(dirname "$0")/setups"
printf 'https://claude.ai/oauth/authorize?abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQ\r\n\r\nPaste code here if prompted > '
code=$(/usr/bin/perl -e 'while (sysread STDIN, $_, 4096) {
  s/\r//g if length >= 63 && !/\e\[200~/; s/\e\[20[01]~//g; $c .= $_; if ($c =~ s/\r.*//s) { print $c; last }
}')
if [ "$code" != 'GOOD' ]; then
  printf "\r\nOAuth error: That code wasn't accepted. Sign in again to get a new code.\r\033[2BPress Enter to retry"
  sleep 30
fi
printf '\r\nYour OAuth token (valid for 1 year):\r\n\r\nsk-ant-oat01-fixture_token-value\r\n\r\nStore this token securely.\r\n'
"#
        .replace("GOOD", &good),
    )
    .unwrap();
    std::fs::set_permissions(&setup, std::fs::Permissions::from_mode(0o700)).unwrap();
    test.claude = setup;
    test.env.insert("SHELL".into(), "/bin/bash".into());
    std::fs::write(
        test.dir.join(".bash_profile"),
        "if [ -t 0 ] || [ -t 1 ] || (: </dev/tty) 2>/dev/null; then read -r answer; fi\nexec 2>/dev/null\n",
    )
    .unwrap();
    let listed = |reply: &ServerMessage| match reply {
        ServerMessage::Accounts { accounts, .. } => accounts[0].sandboxes,
        other => panic!("{other:?}"),
    };
    assert!(sandboxes::token(&account.id).is_none());
    for (code, allowed) in [(good.replace('g', "b"), false), (good.clone(), true)] {
        let (send, mut recv) = tokio::sync::mpsc::unbounded_channel();
        let (mut input, flow) = LoginInput::new("r".into(), send, false);
        let ask = ClientMessage::SignInAccount {
            request_id: "r".into(),
            account_id: account.id.clone(),
            method: Some(protocol::ws::SANDBOXES.into()),
            in_app: true,
        };
        let login = staged_login(
            &test.store,
            &test.signs,
            &test.env,
            test.agents(),
            ask,
            Duration::from_secs(20),
            Some(flow),
        );
        let person = async {
            let shown = recv.recv().await;
            assert!(
                matches!(&shown, Some(ServerMessage::AccountLoginStarted { needs_code: true, link, .. })
                    if link.expose().ends_with("KLMNOPQ")),
                "{shown:?}"
            );
            input.submit(code.into());
        };
        let (reply, ()) = tokio::join!(login, person);
        if allowed {
            assert!(listed(&reply), "{reply:?}");
        } else {
            let ServerMessage::AccountsRefused { message, .. } = &reply else {
                panic!("{reply:?}");
            };
            assert_eq!(
                message,
                "That code wasn't accepted. Sign in again to get a new code."
            );
        }
        let kept = sandboxes::token(&account.id).map(|token| token.expose().to_owned());
        assert_eq!(
            kept.as_deref(),
            allowed.then_some("sk-ant-oat01-fixture_token-value")
        );
    }
    let path = protocol::root_dir()
        .join("sandbox-tokens")
        .join(&account.id);
    assert_eq!(protocol::fsperm::mode_of(&path).unwrap(), 0o600);
    let folders = std::fs::read_to_string(test.dir.join("setups")).unwrap();
    assert_eq!(folders.lines().count(), 2);
    for folder in folders.lines() {
        assert!(
            !Path::new(folder).exists(),
            "its own home is gone: {folder}"
        );
    }
    assert_eq!(
        test.store.accounts().unwrap(),
        std::slice::from_ref(&account)
    );
    test.claude = test.dir.join("stand-in-claude");
    assert_eq!(
        test.status(&account).await.as_deref(),
        Some("one@example.test")
    );
    // A year on, it is asked again.
    let year = std::time::SystemTime::now() - Duration::from_secs(366 * 24 * 60 * 60);
    std::fs::File::options()
        .write(true)
        .open(&path)
        .unwrap()
        .set_modified(year)
        .unwrap();
    assert!(sandboxes::token(&account.id).is_none());
    let gone = remove_row(&test.store, &account, "r".into());
    assert!(matches!(gone, ServerMessage::Accounts { .. }), "{gone:?}");
    assert!(!path.exists(), "it goes with the account");
}

#[tokio::test]
async fn a_failed_usage_read_logs_only_the_suffix_and_reason() {
    const ID: &str = "01ARZ3NDEKTSV4RRFFQ69G5FAV";
    if std::env::var_os("CC_TEST_USAGE_LOG").is_none() {
        let out = std::process::Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "accounts::login_tests::a_failed_usage_read_logs_only_the_suffix_and_reason",
                "--nocapture",
            ])
            .env("CC_TEST_USAGE_LOG", "1")
            .output()
            .unwrap();
        assert!(out.status.success());
        let log = String::from_utf8(out.stderr).unwrap();
        let messages: Vec<_> = log
            .lines()
            .filter_map(|line| {
                line.split_once("usage read failed ")
                    .map(|(_, message)| message)
            })
            .collect();
        assert_eq!(
            messages,
            [
                "provider=claude account=5FAV reason=exit-37",
                "provider=claude account=5FAV reason=invalid-json"
            ]
        );
        assert!(!log.contains(ID) && !log.contains("private-fixture"));
        return;
    }
    let test = Login::new();
    let home = AccountEnv::for_slot(&test.dir, "claude", ID, ID)
        .unwrap()
        .unwrap();
    for (script, success) in [
        ("echo private-fixture >&2; exit 37", false),
        ("echo private-fixture", false),
        (r#"echo '{"available":false,"windows":[]}'"#, true),
    ] {
        std::fs::write(&test.claude, format!("#!/bin/sh\n{script}\n")).unwrap();
        let read = read_claude_usage(&test.env, &home, &test.claude, &test.claude).await;
        assert_eq!(read.is_some(), success);
    }
}

#[tokio::test]
async fn failed_login_logs_the_exit_code_once() {
    const NAME: &str = "accounts::login_tests::failed_login_logs_the_exit_code_once";
    if std::env::var_os("CC_TEST_LOGIN_EXIT").is_none() {
        let out = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", NAME, "--nocapture"])
            .env("CC_TEST_LOGIN_EXIT", "1")
            .output()
            .unwrap();
        assert!(out.status.success());
        let lines = String::from_utf8(out.stderr).unwrap();
        assert_eq!(
            lines
                .matches("sign-in failed provider=codex stage=login reason=exit-37")
                .count(),
            1
        );
        assert!(!lines.contains("private-fixture"));
        return;
    }
    let test = Login::new();
    let path = test.dir.join("codex");
    std::fs::write(&path, "#!/bin/sh\necho private-fixture >&2\nexit 37\n").unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
    let reply = staged_login(
        &test.store,
        &test.signs,
        &test.env,
        Agents {
            codex: Some(&path),
            ..Agents::default()
        },
        ClientMessage::AddAccount {
            agent: AgentKind::Codex,
            label: "private-fixture".into(),
            request_id: "private-fixture".into(),
            in_app: true,
            method: None,
        },
        Duration::from_secs(5),
        None,
    )
    .await;
    assert!(matches!(reply, ServerMessage::AccountsRefused { .. }));
}

#[tokio::test]
async fn stale_claude_profile_lock_recovers_while_fresh_lock_fails_safe() {
    const NAME: &str =
        "accounts::login_tests::stale_claude_profile_lock_recovers_while_fresh_lock_fails_safe";
    const ID: &str = "01ARZ3NDEKTSV4RRFFQ69G5FAV";
    if std::env::var_os("CC_TEST_STALE_LOCK").is_none() {
        let out = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", NAME, "--nocapture"])
            .env("CC_TEST_STALE_LOCK", "1")
            .output()
            .unwrap();
        let stderr = String::from_utf8_lossy(&out.stderr);
        let stdout = String::from_utf8_lossy(&out.stdout);
        assert!(
            out.status.success()
                && !stderr.contains("could not prepare the Claude account")
                && !stderr.contains("usage read failed"),
            "child failed (status={:?}):\nstdout:\n{stdout}\nstderr:\n{stderr}",
            out.status.code()
        );
        return;
    }

    let test = Login::new();
    let home = AccountEnv::for_slot(&test.dir, "claude", ID, ID)
        .unwrap()
        .unwrap();
    let own = test.dir.join(".claude");
    std::fs::create_dir(&own).unwrap();
    std::fs::write(own.join("settings.json"), "shared").unwrap();
    let empty_profile = test.dir.join("empty.claude.json");
    std::fs::write(&empty_profile, "{}").unwrap();
    let profile = test.dir.join(".claude.json");
    std::fs::write(&profile, r#"{"mcpServers":{"first":{}}}"#).unwrap();
    std::fs::write(
        &test.claude,
        "#!/bin/sh\necho '{\"available\":true,\"plan\":\"max\",\"windows\":[{\"name\":\"seven_day\",\"utilization\":12,\"resets_at\":1797134400}]}'\n",
    )
    .unwrap();

    let lock = home.folder().join(".claude.json.lock");
    let age_lock = |age: Duration| {
        if !lock.exists() {
            std::fs::create_dir(&lock).unwrap();
        }
        std::fs::File::open(&lock)
            .unwrap()
            .set_modified(std::time::SystemTime::now() - age)
            .unwrap();
    };

    // Fresh lock (< 10 s) fails safe at both `keep_local` and `share`.
    std::fs::write(home.folder().join("settings.json"), "local").unwrap();
    age_lock(Duration::from_secs(1));
    assert_eq!(
        profile::share(home.folder(), &own, &empty_profile)
            .unwrap_err()
            .kind(),
        std::io::ErrorKind::AlreadyExists
    );
    assert!(lock.is_dir());
    std::fs::remove_file(home.folder().join("settings.json")).unwrap();
    assert_eq!(
        profile::share(home.folder(), &own, &profile)
            .unwrap_err()
            .kind(),
        std::io::ErrorKind::AlreadyExists
    );
    assert!(lock.is_dir());

    // Stale lock (> 10 s) at `keep_local`, `share`, and end-to-end `read_claude_usage`.
    let _ = std::fs::remove_file(home.folder().join("settings.json"));
    std::fs::write(home.folder().join("settings.json"), "local").unwrap();
    age_lock(Duration::from_secs(11));
    let keep_res = profile::share(home.folder(), &own, &empty_profile);
    if keep_res.is_err() {
        std::fs::remove_file(home.folder().join("settings.json")).unwrap();
    }

    age_lock(Duration::from_secs(11));
    let share_res = profile::share(home.folder(), &own, &profile);

    std::fs::write(&profile, r#"{"mcpServers":{"second":{}}}"#).unwrap();
    age_lock(Duration::from_secs(11));
    let usage = read_claude_usage(&test.env, &home, &test.claude, &test.claude).await;

    keep_res.expect("stale lock in keep_local should be replaced");
    share_res.expect("stale lock in share should be replaced");
    let (available, plan, windows) = usage.expect("stale lock should not fail usage read");
    assert!(available);
    assert_eq!(plan.as_deref(), Some("max"));
    assert_eq!(windows.len(), 1);
    assert_eq!(windows[0].used_percent, 12);
    assert!(!lock.exists());
    assert_eq!(
        std::fs::read_link(home.folder().join("settings.json")).unwrap(),
        own.join("settings.json")
    );
    assert_eq!(
        std::fs::read_to_string(home.folder().join(".codeconnect-local/settings.json")).unwrap(),
        "local"
    );
}

#[tokio::test]
async fn qwen_reconnect_finishes_when_the_chat_editor_omits_the_shortcuts_hint() {
    let _env = crate::ProcessEnvRead::take();
    let test = Login::new();
    let original = test.store.add_account("qwen-code", "Personal").unwrap();
    test.store
        .bind_account(&original, "qwen-person", "qwen@example.test")
        .unwrap();
    let old_home = AccountEnv::for_account(&protocol::root_dir(), &original)
        .unwrap()
        .unwrap();
    std::fs::write(
        old_home.folder().join("subscription_credentials.json"),
        r#"{"revision":"expired","baseUrl":"https://auth.qwen.ai","clientId":"qwen-code-cli"}"#,
    )
    .unwrap();
    let qwen = test.dir.join("qwen");
    std::fs::write(
        &qwen,
        r#"#!/bin/sh
set -eu
if [ "${1:-}" = serve ]; then
    exec /usr/bin/python3 - "$@" <<'PY'
import json, os, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
assert sys.argv[1:] == ['serve', '--hostname', '127.0.0.1', '--port', '0', '--require-auth', '--no-open', '--no-local-control']
class Profile(BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def do_POST(self):
        assert self.path == '/auth/subscription/userinfo'
        assert self.headers['Authorization'] == 'Bearer ' + os.environ['QWEN_SERVER_TOKEN']
        assert json.loads(self.rfile.read(int(self.headers['Content-Length']))) == {}
        body = json.dumps({'sub': 'qwen-person', 'name': 'Test', 'email': 'qwen@example.test', 'member_type': 'plus'}).encode()
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)
server = HTTPServer(('127.0.0.1', 0), Profile)
print('qwen serve listening on http://127.0.0.1:%d (mode=local)' % server.server_port, flush=True)
server.serve_forever()
PY
fi
[ $# -eq 0 ] && [ -t 0 ] && [ -t 1 ] || exit 2
stty -echo
printf 'Connect a Provider\r\nQwen Account with Subscription\r\n'
IFS= read -r _
printf 'https://chat.qwen.ai/authorize?user_code=ABCD-EFGH&client=cli&entry=qwen_code&paywallScene=cli\r\n'
sleep 0.05
umask 077
printf '%s' '{"revision":"rev-1","baseUrl":"https://auth.qwen.ai","clientId":"qwen-code-cli","tokens":{"access_token":"fixture-access","refresh_token":"fixture-refresh","token_type":"Bearer","scope":"model:invoke profile:read","expires_in":3600,"expiresAt":1999999999000}}' > "$QWEN_HOME/subscription_credentials.json"
stty echo
printf '✓ Signed in successfully · qwen@example.test\r\n> Type your request, or /usage\r\nAuto mode (shift + tab to cycle)\r\n'
IFS= read -r cmd
[ "$(printf '%s' "$cmd" | tr -d '\r')" = "/quit" ]
"#,
    )
    .unwrap();
    std::fs::set_permissions(&qwen, std::fs::Permissions::from_mode(0o700)).unwrap();
    let programs = [(protocol::acp::AcpProvider::QwenCode, qwen)];
    let agents = Agents {
        acp: &programs,
        ..Agents::default()
    };
    let before = with_signed_in(
        &test.store.accounts().unwrap(),
        &test.env,
        agents,
        listing(&test.store, None),
    )
    .await;
    assert!(matches!(
        before,
        ServerMessage::Accounts { ref accounts, .. }
            if accounts.iter().any(|a| a.id == original.id && a.signed_in == Some(false))
    ));
    let (send, mut recv) = tokio::sync::mpsc::unbounded_channel();
    let (_input, flow) = LoginInput::new("qwen-reconnect".into(), send, true);
    let reply = staged_login(
        &test.store,
        &test.signs,
        &test.env,
        agents,
        ClientMessage::SignInAccount {
            request_id: "qwen-reconnect".into(),
            account_id: original.id.clone(),
            method: None,
            in_app: true,
        },
        Duration::from_secs(5),
        Some(flow),
    )
    .await;
    let started = recv.try_recv().expect("browser handoff frame");
    let current = test.store.accounts().unwrap().pop().unwrap();
    let after = with_signed_in(
        std::slice::from_ref(&current),
        &test.env,
        agents,
        listing(&test.store, None),
    )
    .await;
    for row in [&original, &current] {
        let dir = AccountEnv::for_account(&protocol::root_dir(), row)
            .unwrap()
            .unwrap();
        let _ = std::fs::remove_dir_all(dir.folder());
    }
    assert!(
        matches!(
            reply,
            ServerMessage::Accounts {
                signed_in_account_id: Some(ref id),
                ..
            } if id == &original.id
        ),
        "sign-in did not complete: {reply:?}"
    );
    assert!(
        matches!(
            started,
            ServerMessage::AccountLoginStarted {
                ref user_code,
                needs_code: false,
                ref hint,
                ..
            } if user_code.is_none() && hint == "Finish signing in on the provider’s website."
        ),
        "unexpected handoff prompt: {started:?}"
    );
    assert!(matches!(
        after,
        ServerMessage::Accounts { ref accounts, .. }
            if accounts.iter().any(|a| a.id == original.id && a.signed_in == Some(true))
    ));
}

/// **Qwen signs in with its self-update off in the account's folder**: its sign-in terminal would otherwise install
/// Qwen's newest release into that folder as it exits, and the account would then run the download instead of the
/// installed Qwen.
#[tokio::test]
async fn qwen_signs_in_with_its_self_update_off() {
    let _env = crate::ProcessEnvRead::take();
    let test = Login::new();
    let row = test.store.add_account("qwen-code", "Personal").unwrap();
    let seen = test.dir.join("settings-at-start");
    let qwen = test.dir.join("qwen");
    std::fs::write(
        &qwen,
        format!(
            "#!/bin/sh\ncat \"$QWEN_HOME/settings.json\" > '{seen}' || printf '{{}}' > '{seen}'\nexit 2\n",
            seen = seen.display()
        ),
    )
    .unwrap();
    std::fs::set_permissions(&qwen, std::fs::Permissions::from_mode(0o700)).unwrap();
    let programs = [(protocol::acp::AcpProvider::QwenCode, qwen)];
    let agents = Agents {
        acp: &programs,
        ..Agents::default()
    };
    let (send, _recv) = tokio::sync::mpsc::unbounded_channel();
    let (_input, flow) = LoginInput::new("qwen-update".into(), send, true);
    staged_login(
        &test.store,
        &test.signs,
        &test.env,
        agents,
        ClientMessage::SignInAccount {
            request_id: "qwen-update".into(),
            account_id: row.id.clone(),
            method: None,
            in_app: true,
        },
        Duration::from_secs(5),
        Some(flow),
    )
    .await;
    for row in test.store.accounts().unwrap() {
        let dir = AccountEnv::for_account(&protocol::root_dir(), &row)
            .unwrap()
            .unwrap();
        let _ = std::fs::remove_dir_all(dir.folder());
    }
    let settings: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&seen).expect("Qwen did not start")).unwrap();
    assert_eq!(
        settings["general"]["enableAutoUpdate"],
        serde_json::Value::Bool(false)
    );
}

#[test]
fn a_reconnect_whose_profile_names_no_address_keeps_the_rows_address() {
    let bound = |held: Option<&str>, named: Option<&str>| {
        let (mut id, mut email) = (Some("person".to_owned()), held.map(str::to_owned));
        login::bind_person(
            &mut id,
            &mut email,
            "person".into(),
            named.map(str::to_owned),
        );
        email
    };
    assert_eq!(
        bound(Some("work@example.test"), None).as_deref(),
        Some("work@example.test")
    );
    assert_eq!(
        bound(Some("work@example.test"), Some("new@example.test")).as_deref(),
        Some("new@example.test")
    );
    assert_eq!(bound(None, None), None);
}
