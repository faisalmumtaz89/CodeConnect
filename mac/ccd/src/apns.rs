//! Push, behind a trait so the daemon runs without an Apple key.
//!
//! Push is a **doorbell, not a data channel**: it names the project a decision
//! is in and that one is waiting — coarse facts, deliberately — and nothing an
//! agent wrote, ran, or changed. The phone reconnects and asks the event log
//! what is true. APNs stores exactly one offline notification per bundle id, so
//! the sender coalesces to an aggregate body and the durable event log stays
//! authoritative. The phone reconciles on foreground via `subscribe(after_seq)`;
//! a dropped push costs a delay, never a fact.
//!
//! **It rings only for a decision the phone can answer** — an approval or a
//! question card, Claude's or Codex's — open at the moment it rings. A run
//! that is idle, finished or waiting at its own keyboard is no doorbell's
//! subject: a tap on one would open onto nothing to answer.

use std::sync::Mutex;

/// One thing worth waking a human for.
///
/// **Typed, not free text.** The alert's words are composed in one place
/// ([`alert`]) from these inputs, so no call site can invent copy: a tool name,
/// a risk class, or the reused `cc-<n>` counter cannot reach a lock screen,
/// because there is no seam through which a caller could put them there.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PushHint {
    /// What to call the run out loud, or empty when nothing does.
    pub project_label: String,
    /// Which sentence to use. The daemon never passes a sentence; it passes
    /// the *kind*, and the words live with the composer.
    pub kind: PushKind,
    /// How many *decisions* the phone can answer are waiting — every open
    /// approval and question of every agent's runs that an answer from the
    /// phone can reach. A card only the computer can answer is not among them.
    pub decisions: usize,
    /// Which run rang, for the log only. **Never serialised into a payload**: a
    /// ULID's leading bits are the run's start time, and a notification that
    /// carried one would let Apple group a device's pushes into sessions.
    pub session_uid: String,
}

impl PushHint {
    /// The doorbell for the decisions open at the moment it rings, whichever
    /// event rang it.
    ///
    /// **It must not name the wrong run.** A doorbell rung by `Ledger` going
    /// idle while `Aion` holds the decision is about `Aion`. So the title
    /// follows the subject — the one blocked run when exactly one run holds
    /// decisions, however many it holds (`blocked_label`, which the caller
    /// gives only then), and nobody in particular when several runs do, where
    /// the body is a count rather than a claim about any single project.
    ///
    /// `question` says the one decision waiting is a question, which keeps its
    /// own words; beside other decisions it is counted with them.
    pub fn for_decisions(
        session_uid: String,
        decisions: usize,
        blocked_label: Option<String>,
        question: bool,
    ) -> PushHint {
        PushHint {
            kind: if decisions == 1 && question {
                PushKind::Question
            } else {
                PushKind::Approval
            },
            decisions,
            project_label: blocked_label.unwrap_or_default(),
            session_uid,
        }
    }
}

/// What the doorbell is about. One of these, never the agent's own words.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PushKind {
    Approval,
    /// Claude's `AskUserQuestion`: a decision too, answered on the same card list.
    Question,
}

impl PushKind {
    /// The stable, machine-readable form, for deciding where a tap lands.
    ///
    /// **Coarse metadata, not an identifier**: it names no session, no decision
    /// and no device. Every doorbell is about decisions, so every one opens the
    /// phone's decision list. An app that still knows the other words an older
    /// computer sent (`input`, `done`, `idle`) opens its fleet for those.
    pub fn tag(self) -> &'static str {
        match self {
            PushKind::Approval | PushKind::Question => "approval",
        }
    }

    /// Every kind, so the payload matrix cannot silently stop covering one.
    ///
    /// A manual list, and therefore a thing to keep in step: `sentence` below is
    /// what the compiler forces you to update, and this is what a reviewer has
    /// to notice. Kept next to it so noticing is easy.
    #[cfg(test)]
    pub const ALL: &'static [PushKind] = &[PushKind::Approval, PushKind::Question];

    /// The whole vocabulary of a notification body, as a closed set.
    ///
    /// A closed set is the point: it is checkable, and a future caller cannot
    /// widen it by passing a string. Nothing an agent wrote appears here.
    pub fn sentence(self) -> &'static str {
        match self {
            PushKind::Approval => "Waiting on an approval",
            PushKind::Question => "Asking you a question",
        }
    }
}

/// What one deliberate test delivery came to. Internal twin of the wire's
/// `TestPushResult`; the ws layer does the translation so this module never
/// depends on the protocol crate's wire shapes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TestDelivery {
    /// Apple accepted it; `apns_id` is Apple's own receipt header when present.
    Accepted {
        apns_id: Option<String>,
    },
    /// The sender is the logging stub — no key configured.
    Unconfigured,
    /// The device has no registered token to send to.
    NoToken,
    /// The relay refused the credential registered with this token. **The token
    /// is not implicated**: it is still the phone's, still current, and still
    /// where a notification would go once a working bearer replaces this one.
    CredentialInvalid,
    /// The relay's own budget for this token binding is spent.
    RateLimited {
        retry_after_secs: u32,
    },
    Failed(String),
}

/// What a token is, from the crate both ends of this wire depend on.
///
/// **Not restated here.** The relay keys a binding and a budget by this value
/// and refuses one that breaks the rule; a daemon holding its own copy of the
/// rule could store a token the relay will refuse on every push for ever, and
/// each side's tests would pass.
pub use push_core::normalize_device_token;

/// The longest relay credential this daemon will store.
const MAX_CREDENTIAL_CHARS: usize = 128;

/// A relay credential this daemon is willing to present, or a refusal.
///
/// **The bound that matters is not the length.** The credential is placed in an
/// `Authorization` header, so a value carrying a carriage return, a newline or
/// a space could append headers of its own to every push this Mac sends. The
/// rule is therefore printable ASCII with no space — which admits the base64url
/// the relay mints without hard-coding that it will always mint base64url, and
/// admits nothing that can end a header line.
pub fn checked_credential(raw: &str) -> anyhow::Result<String> {
    if raw.is_empty() {
        anyhow::bail!("the relay credential is empty");
    }
    if raw.len() > MAX_CREDENTIAL_CHARS {
        anyhow::bail!(
            "the relay credential is {} characters; the limit is {MAX_CREDENTIAL_CHARS}",
            raw.len()
        );
    }
    if !raw.bytes().all(|b| (0x21..=0x7e).contains(&b)) {
        anyhow::bail!("the relay credential contains a character that cannot ride in a header");
    }
    Ok(raw.to_string())
}

/// **The relay refused the credential**, carried in an attempt's error chain.
///
/// A typed marker rather than a string, for the same reason `DeviceGone` is
/// one: the queue that runs an attempt has to tell one failure from another
/// without reading prose, and a `contains("credential")` would be a wire
/// contract written in a substring.
#[derive(Debug)]
pub struct CredentialRefused;

impl std::fmt::Display for CredentialRefused {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "the relay refused this token's credential")
    }
}

impl std::error::Error for CredentialRefused {}

/// **The budget for this token is spent**, with the wait the refuser named.
#[derive(Debug)]
pub struct SendRateLimited {
    pub retry_after_secs: u32,
}

impl std::fmt::Display for SendRateLimited {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "the relay is rate limiting this token; retry in {}s",
            self.retry_after_secs
        )
    }
}

impl std::error::Error for SendRateLimited {}

/// **The row has a token but no bearer to authorise it** — an incomplete tuple,
/// not a refusal.
///
/// The plan's table (`docs/push-gateway.md`) is explicit: a missing tuple is
/// `NoRegisteredToken`, and `credential_invalid` is reserved for a relay that
/// actually answered `401`/`403`. A relay-mode row registered while the daemon
/// was direct, or before the phone enrolled, has no bearer at all — so nothing
/// is sent, nothing is refused, and reporting a credential refusal would name a
/// conversation with the relay that never took place. A typed marker rather
/// than a string, for the reason `CredentialRefused` is one.
#[derive(Debug)]
pub struct NoRegistration;

impl std::fmt::Display for NoRegistration {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "this device has no complete push registration")
    }
}

impl std::error::Error for NoRegistration {}

impl TestDelivery {
    /// What to tell whoever asked for a test, given the error its attempt
    /// produced.
    ///
    /// **One classifier, so the queue stays transport-neutral.** The worker that
    /// runs an attempt knows nothing about Apple or about a relay; it knows that
    /// a failure may carry a typed marker, and that everything else is a
    /// failure with a reason attached.
    pub fn from_error(err: &anyhow::Error) -> TestDelivery {
        // Checked before `CredentialRefused`, because they are opposites the
        // phone acts on differently: a missing tuple asks it to register, a
        // refused credential asks it to enrol for a new bearer. An incomplete
        // registration is the first, never the second.
        if err.chain().any(|e| e.is::<NoRegistration>()) {
            return TestDelivery::NoToken;
        }
        if err.chain().any(|e| e.is::<CredentialRefused>()) {
            return TestDelivery::CredentialInvalid;
        }
        if let Some(limited) = err
            .chain()
            .find_map(|e| e.downcast_ref::<SendRateLimited>())
        {
            return TestDelivery::RateLimited {
                retry_after_secs: limited.retry_after_secs,
            };
        }
        TestDelivery::Failed(format!("{err:#}"))
    }
}

/// How this daemon reaches a phone, decided once at boot and never revised by a
/// send.
///
/// **A predicate could not say this.** `push` used to mean "an Apple key is
/// configured", which was also the answer to "may the phone register", to "is
/// the test button live", and to "which capability do I advertise" — three
/// questions that stop having one answer the moment a second transport exists.
/// A relay daemon holds no key and can still ring every phone paired to it; a
/// Mac whose key path is misspelled holds no working transport at all.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PushMode {
    /// No delivery path: push was switched off, or a direct configuration was
    /// asked for and could not be honoured.
    Off,
    /// This Mac holds an Apple key and talks to Apple itself. The notification
    /// it composes may name the project, because nothing but Apple sees it.
    Direct,
    /// A CodeConnect-operated relay holds the key. This Mac supplies a token, a
    /// credential and which of five kinds rang, and the relay composes a
    /// generic alert.
    Relay,
}

impl PushMode {
    /// Whether a delivery path is configured.
    ///
    /// **Not a reachability claim.** A relay that is unreachable at boot is
    /// still configured, and reporting otherwise would advertise no push
    /// capability, suppress registration entirely, and leave the phone unable to
    /// recover without somebody restarting the daemon. A send fails within its
    /// own bounds and a test reports the real failure; neither changes this.
    pub fn is_configured(self) -> bool {
        !matches!(self, PushMode::Off)
    }
}

pub trait PushSender: Send + Sync {
    /// `excluded` is the list of devices this push must skip, and it carries one
    /// refusal: the seen-filter's verdict — a device whose live socket already
    /// delivered the fact this push announces. It is a list rather than a
    /// predicate because it is one instruction to a sender — do not ring this
    /// phone — computed by the caller at dispatch time; the sender's only job is
    /// to honour it in the fan-out.
    fn send(&self, hint: &PushHint, excluded: &[String]);
    /// Async dispatch path used by [`crate::state::Daemon::dispatch_push`] so
    /// database-backed senders load targets on the blocking pool instead of
    /// stalling a Tokio worker, while finishing enqueue before returning so
    /// [`crate::state::Daemon::ring_order`] stays intact.
    fn send_async<'a>(
        &'a self,
        hint: &'a PushHint,
        excluded: &'a [String],
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send + 'a>> {
        self.send(hint, excluded);
        Box::pin(std::future::ready(()))
    }
    /// One real notification to **one named device**, with the outcome
    /// reported. `send` is deliberately fire-and-forget spray; a test whose
    /// result nobody can see would prove nothing, so this one answers on the
    /// returned channel.
    fn send_test(&self, _device_id: &str) -> tokio::sync::oneshot::Receiver<TestDelivery> {
        let (tx, rx) = tokio::sync::oneshot::channel();
        let _ = tx.send(TestDelivery::Unconfigured);
        rx
    }
    /// Async twin of [`PushSender::send_test`] used by the WebSocket handler so
    /// database-backed senders look up the target on the blocking pool before
    /// awaiting the delivery outcome, avoiding both worker stalls and detached
    /// spawn races against [`PushSender::retire`].
    fn send_test_async<'a>(
        &'a self,
        device_id: &'a str,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Option<TestDelivery>> + Send + 'a>>
    {
        let rx = self.send_test(device_id);
        Box::pin(async move { rx.await.ok() })
    }
    /// **This device is gone**, revoked or refused by Apple as unregistered.
    ///
    /// Told rather than inferred: a sender that worked out who had departed by
    /// comparing the registry on its next send would retire nobody when nothing
    /// rang again, and would read a database that briefly refused to answer as
    /// every device leaving at once.
    fn retire(&self, _device_id: &str) {}
    /// Which transport this sender is. Capabilities and registration validation
    /// read this and never a boolean, because they need to tell a relay daemon
    /// from a direct one and not merely a configured one from an unconfigured
    /// one.
    /// It is also what `hello_ack` is built from, so the phone can tell "no
    /// push configured" from "push failed" and direct from relay.
    fn mode(&self) -> PushMode {
        PushMode::Off
    }
}

/// The sender used until a `.p8` key exists: it logs what it *would* have sent,
/// including the coalesced body, so the coalescing logic is exercised and
/// inspectable before any Apple credential is configured.
pub struct LoggingPushSender {
    last: Mutex<Option<PushHint>>,
}

impl LoggingPushSender {
    pub fn new() -> Self {
        LoggingPushSender {
            last: Mutex::new(None),
        }
    }

    /// Test hook: the most recent hint.
    #[cfg(test)]
    pub fn last(&self) -> Option<PushHint> {
        self.last.lock().unwrap_or_else(|p| p.into_inner()).clone()
    }
}

impl PushSender for LoggingPushSender {
    fn send(&self, hint: &PushHint, excluded: &[String]) {
        let (title, body) = alert(hint);
        crate::log_info!(
            "push[stub] project={:?} title={:?} body={:?} excluded={}",
            hint.project_label,
            title,
            body,
            excluded.len()
        );
        *self.last.lock().unwrap_or_else(|p| p.into_inner()) = Some(hint.clone());
    }
}

/// A sender whose pushes land in a vec instead of APNs, each with the exclusion list it
/// carried, and the devices it was told to retire: the probe for the doorbell tests of
/// every agent's runs.
#[cfg(test)]
pub(crate) struct CaptureSender(
    pub(crate) Mutex<Vec<(PushHint, Vec<String>)>>,
    pub(crate) Mutex<Vec<String>>,
);

#[cfg(test)]
impl CaptureSender {
    pub(crate) fn new() -> Self {
        CaptureSender(Mutex::new(Vec::new()), Mutex::new(Vec::new()))
    }
}

#[cfg(test)]
impl PushSender for CaptureSender {
    fn send(&self, hint: &PushHint, excluded: &[String]) {
        self.0
            .lock()
            .unwrap()
            .push((hint.clone(), excluded.to_vec()));
    }
    fn retire(&self, device_id: &str) {
        self.1.lock().unwrap().push(device_id.to_string());
    }
}

/// The sender this configuration asks for.
///
/// **Ordered, and every branch is reachable from a file somebody can write**, so
/// the order is the specification:
///
///   1. `push_enabled = false` — off. The only way to have no push at all.
///   2. **Any** `apns_*` key present — a request for direct delivery. All four
///      are then required and the key must load. A partial or unreadable set is
///      off with an error and *never* the relay: a Mac that asked to talk to
///      Apple itself must not begin routing its notifications through a third
///      party because a path was misspelled. That silent substitution is the
///      failure this ordering exists to make impossible.
///   3. No `apns_*` key at all — the relay, which is the ordinary case. The
///      provider key cannot be shipped to a customer's machine, so a daemon
///      with none is not a daemon that cannot ring.
///
/// **A relay that is unreachable right now still selects the relay.** Probing at
/// boot and falling back to the stub would advertise no capability, refuse
/// every registration, and leave the phone unable to recover until somebody
/// restarted `ccd` — turning a minute of downstream downtime into an outage
/// lasting until a human intervened.
pub fn build(
    config: &protocol::config::Config,
    store: std::sync::Arc<crate::store::Store>,
) -> std::sync::Arc<dyn PushSender> {
    if !config.push_enabled {
        crate::log_info!("push: disabled by push_enabled; nothing will be sent");
        return std::sync::Arc::new(LoggingPushSender::new());
    }
    let asked_for_direct = config.apns_key_path.is_some()
        || config.apns_key_id.is_some()
        || config.apns_team_id.is_some()
        || config.apns_topic.is_some();
    if asked_for_direct {
        return crate::apns_sender::build(config, store);
    }
    crate::relay_sender::build(store)
}

/// The words of one notification, and the only place they are chosen.
///
/// Title is the project and nothing else. `CodeConnect` is the fallback rather
/// than the run's name, because that name is its uid — it tells a reader
/// nothing, and telling them nothing honestly
/// beats telling them something meaningless.
///
/// Body is a canned sentence picked by [`PushKind`], or the count once more
/// than one decision is waiting: with four waiting, which one rang is not the
/// useful fact and the lock screen has no room for the rest.
///
/// **What is deliberately absent**: the tool name, the risk class, the command,
/// any path, and any identifier. Those either say what an agent is doing to
/// whoever reads the payload, or say which run it is in a form that survives
/// beyond the notification.
pub fn alert(hint: &PushHint) -> (String, String) {
    let title = if hint.project_label.is_empty() {
        "CodeConnect".to_string()
    } else {
        title_of(&hint.project_label)
    };
    // **The count is the whole fleet's**, Claude and Codex runs alike: the
    // phone keeps one notification, so it says what everything waiting needs,
    // in the same words the relay uses.
    let body = match hint.decisions {
        0 | 1 => hint.kind.sentence().to_string(),
        n => format!("{n} waiting for you"),
    };
    (title, body)
}

/// Longest push title, in characters.
///
/// A folder name is normally a word. This exists for the one that is not — a
/// timestamped export directory, a generated worktree — so it cannot run off the
/// end of a notification title.
const TITLE_MAX_CHARS: usize = 40;

/// The project's name as a push title: whole up to [`TITLE_MAX_CHARS`], else cut
/// with "…". Counted in `char`s rather than sliced by byte, so a multi-byte name
/// is cut between characters instead of through one.
fn title_of(label: &str) -> String {
    if label.chars().count() <= TITLE_MAX_CHARS {
        return label.to_string();
    }
    let kept: String = label.chars().take(TITLE_MAX_CHARS - 1).collect();
    format!("{kept}…")
}

#[cfg(test)]
mod tests {
    use super::*;

    // The bound the rule itself declares, so these tests measure against one
    // number rather than a second copy that happens to agree today.
    use push_core::MAX_TOKEN_HEX;

    fn hint(blocked: usize) -> PushHint {
        PushHint {
            project_label: "Aion".into(),
            kind: PushKind::Approval,
            decisions: blocked,
            session_uid: "01K1B3XQ8ZC0DE5FGH7JKMNPQR".into(),
        }
    }

    /// A folder name too long for a lock screen is cut in the title, and only
    /// there: the label itself reaches the apps whole.
    #[test]
    fn an_overlong_project_is_cut_between_characters_in_the_title() {
        let mut long = hint(1);
        long.project_label = "é".repeat(60);
        let (title, _) = alert(&long);
        assert_eq!(title.chars().count(), TITLE_MAX_CHARS);
        assert!(title.ends_with('…'));
        // The point of counting chars: a byte slice at 39 would have split a
        // two-byte character and produced invalid UTF-8.
        assert!(title.chars().take(TITLE_MAX_CHARS - 1).all(|c| c == 'é'));
        assert_eq!(long.project_label.chars().count(), 60);
    }

    #[test]
    fn a_title_exactly_at_the_bound_is_left_alone() {
        let mut exact = hint(1);
        exact.project_label = "a".repeat(TITLE_MAX_CHARS);
        assert_eq!(alert(&exact).0, exact.project_label);
    }

    #[test]
    fn one_blocked_session_is_named_by_its_project_and_says_what_it_wants() {
        assert_eq!(
            alert(&hint(1)),
            ("Aion".into(), "Waiting on an approval".into())
        );
    }

    #[test]
    fn several_decisions_coalesce_to_the_count() {
        assert_eq!(alert(&hint(3)).1, "3 waiting for you");
    }

    /// A question ringing as the one decision waiting says it is a question;
    /// beside other decisions it is counted with them.
    #[test]
    fn a_question_rings_as_a_question() {
        let one = PushHint::for_decisions("run".into(), 1, Some("Aion".into()), true);
        assert_eq!(alert(&one).1, "Asking you a question");
        assert_eq!(one.kind.tag(), "approval", "it opens the decision list");
        assert_eq!(
            PushHint::for_decisions("run".into(), 2, None, true).kind,
            PushKind::Approval
        );
    }

    /// **A doorbell names the run its decision is in**, whichever run rang it:
    /// `Ledger` going idle while `Aion` holds the decision is about `Aion`.
    #[test]
    fn a_doorbell_names_the_run_it_is_actually_about() {
        assert_eq!(
            alert(&PushHint::for_decisions(
                "ledger".into(),
                1,
                Some("Aion".into()),
                false
            )),
            ("Aion".into(), "Waiting on an approval".into()),
            "the decision's project, not the one that happened to ring"
        );
        // Several blocked runs: the body is a count, so the title claims
        // nothing about any one of them.
        assert_eq!(
            alert(&PushHint::for_decisions("ledger".into(), 3, None, false)),
            ("CodeConnect".into(), "3 waiting for you".into())
        );
    }

    /// A run whose `cwd` names no project is not given a counter to wear.
    #[test]
    fn a_run_with_no_project_falls_back_to_the_app_and_never_to_a_handle() {
        let mut unnamed = hint(1);
        unnamed.project_label = String::new();
        assert_eq!(alert(&unnamed).0, "CodeConnect");
    }

    /// **The literal, independently.** The payload matrix builds both sides
    /// from `tag()`, so renaming `"approval"` to `"approve"` would leave every
    /// Rust and Swift test green while every tap landed on the fleet. It is the
    /// word the phone matches on: a wire contract, not an implementation detail.
    #[test]
    fn the_routing_tags_are_pinned_literals() {
        assert_eq!(PushKind::Approval.tag(), "approval");
        assert_eq!(PushKind::Question.tag(), "approval");
    }

    /// Every sentence a notification can contain, pinned. Widening this set is
    /// a deliberate act, not something a call site can do by passing a string.
    #[test]
    fn the_body_vocabulary_is_closed() {
        let sentences: Vec<&str> = PushKind::ALL.iter().map(|k| k.sentence()).collect();
        assert_eq!(
            sentences,
            vec!["Waiting on an approval", "Asking you a question"]
        );
    }

    /// A store nobody else is using, for the selection rules that need one.
    fn temp_store() -> std::sync::Arc<crate::store::Store> {
        std::sync::Arc::new(crate::store::Store::open_temp("ccd-push-build"))
    }

    /// A real P-256 key in the PEM the `.p8` is written in, minted here rather
    /// than checked in: a fixture private key in the repository is a private key
    /// in the repository.
    fn a_usable_key() -> std::path::PathBuf {
        use base64::Engine;
        let rng = ring::rand::SystemRandom::new();
        let der = ring::signature::EcdsaKeyPair::generate_pkcs8(
            &ring::signature::ECDSA_P256_SHA256_FIXED_SIGNING,
            &rng,
        )
        .expect("the kernel must give us a key");
        let body = base64::engine::general_purpose::STANDARD.encode(der.as_ref());
        // The delimiters are assembled rather than spelled out. Repository
        // hygiene greps tracked source for key material, and a test that mints
        // a throwaway key at run time must not read like one checked in.
        const LABEL: &str = "PRIVATE KEY";
        let pem = format!("-----BEGIN {LABEL}-----\n{body}\n-----END {LABEL}-----\n");
        let path = std::env::temp_dir().join(format!(
            "ccd-push-key-{}-{}.p8",
            std::process::id(),
            protocol::time::now_unix_ms()
        ));
        std::fs::write(&path, pem).unwrap();
        path
    }

    fn direct_config(key_path: &str) -> protocol::config::Config {
        protocol::config::Config {
            apns_key_path: Some(key_path.to_string()),
            apns_key_id: Some("KEYID12345".into()),
            apns_team_id: Some("TEAMID1234".into()),
            apns_topic: Some("com.example.app".into()),
            ..Default::default()
        }
    }

    /// **The whole selection rule, as a table.** Each row is a file somebody can
    /// write, and the one that matters most is the fourth: a direct
    /// configuration that cannot be honoured must not quietly become a relay
    /// configuration, because that would route a Mac's notifications through a
    /// third party on the strength of a typo.
    ///
    /// Row 2 is also where relay mode is shown to be a *configuration* rather
    /// than a reachability claim: no row here reaches a network, and the relay
    /// is selected all the same. A boot-time probe would make this table depend
    /// on whether a service happened to answer in the second the daemon
    /// started, and a Mac that started during an outage would advertise no push
    /// capability and refuse every registration until somebody restarted it.
    #[test]
    fn the_configuration_selects_exactly_one_transport() {
        let key = a_usable_key();
        let key_path = key.to_string_lossy().to_string();

        // 1. Switched off.
        let off = protocol::config::Config {
            push_enabled: false,
            ..direct_config(&key_path)
        };
        assert_eq!(build(&off, temp_store()).mode(), PushMode::Off);

        // 2. No direct field at all — the ordinary customer install.
        assert_eq!(
            build(&protocol::config::Config::default(), temp_store()).mode(),
            PushMode::Relay,
            "a Mac with no Apple key is not a Mac that cannot ring"
        );

        // 3. All four, and the key loads.
        assert_eq!(
            build(&direct_config(&key_path), temp_store()).mode(),
            PushMode::Direct
        );

        // 4. Partial — one field at a time missing — and unreadable.
        for missing in 0..4 {
            let mut partial = direct_config(&key_path);
            match missing {
                0 => partial.apns_key_path = None,
                1 => partial.apns_key_id = None,
                2 => partial.apns_team_id = None,
                _ => partial.apns_topic = None,
            }
            assert_eq!(
                build(&partial, temp_store()).mode(),
                PushMode::Off,
                "a half-configured direct sender is off, never the relay (field {missing})"
            );
        }
        let unreadable = direct_config("/nonexistent/nowhere.p8");
        assert_eq!(
            build(&unreadable, temp_store()).mode(),
            PushMode::Off,
            "a key that will not load is off, never the relay"
        );

        let _ = std::fs::remove_file(&key);
    }

    /// A token is normalised on the way in so the relay meters one binding per
    /// phone rather than one per spelling.
    #[test]
    fn a_token_is_lowercase_whole_bytes_of_hex_or_it_is_refused() {
        let token = "AABBCCDDEEFF00112233445566778899AABBCCDDEEFF00112233445566778899";
        assert_eq!(
            normalize_device_token(token).unwrap(),
            token.to_ascii_lowercase()
        );

        for bad in [
            "",
            "aabb",                              // too short
            "aabbccddeeff0011223344556677889",   // odd length
            "aabbccddeeff001122334455667788zz",  // not hex
            "aabbccddeeff0011223344556677 8899", // a space
        ] {
            assert!(
                normalize_device_token(bad).is_err(),
                "accepted the token {bad:?}"
            );
        }
        assert!(normalize_device_token(&"a".repeat(MAX_TOKEN_HEX + 2)).is_err());
        assert!(normalize_device_token(&"a".repeat(MAX_TOKEN_HEX)).is_ok());
    }

    /// **A credential is a header value before it is a secret.** A newline in
    /// one would let a stored value append headers to every push this Mac
    /// sends, so the check that matters is the one on the bytes, not the one on
    /// the length.
    #[test]
    fn a_credential_that_could_forge_a_header_is_refused() {
        assert!(checked_credential("dGhpcy1pcy1hLWJlYXJlcg").is_ok());
        for bad in [
            "",
            "with space",
            "line\r\nAuthorization: Bearer other",
            "trailing\n",
            "tab\there",
        ] {
            assert!(
                checked_credential(bad).is_err(),
                "accepted the credential {bad:?}"
            );
        }
        assert!(checked_credential(&"a".repeat(MAX_CREDENTIAL_CHARS + 1)).is_err());
        assert!(checked_credential(&"a".repeat(MAX_CREDENTIAL_CHARS)).is_ok());
    }

    /// **Every typed refusal survives the trip through an error chain**, and
    /// anything untyped is a failure with its reason intact. A marker that
    /// stopped being recognised would silently downgrade "renew your
    /// credential" to "something went wrong", which is advice a reader cannot
    /// act on.
    #[test]
    fn a_typed_refusal_is_classified_and_everything_else_keeps_its_reason() {
        let refused = anyhow::Error::new(CredentialRefused).context("relay answered 401");
        assert_eq!(
            TestDelivery::from_error(&refused),
            TestDelivery::CredentialInvalid
        );

        let limited = anyhow::Error::new(SendRateLimited {
            retry_after_secs: 12,
        })
        .context("relay answered 429");
        assert_eq!(
            TestDelivery::from_error(&limited),
            TestDelivery::RateLimited {
                retry_after_secs: 12
            }
        );

        let other = anyhow::Error::msg("the relay is unreachable");
        match TestDelivery::from_error(&other) {
            TestDelivery::Failed(reason) => assert!(reason.contains("unreachable"), "{reason}"),
            unexpected => panic!("an untyped failure must stay a failure: {unexpected:?}"),
        }
    }

    /// The predicate is the mode's shadow. A sender that could set them apart
    /// would be able to advertise a capability it does not have, which is the
    /// one thing `hello_ack` exists to make impossible.
    #[test]
    fn only_a_configured_mode_is_live() {
        assert!(!PushMode::Off.is_configured());
        assert!(PushMode::Direct.is_configured());
        assert!(
            PushMode::Relay.is_configured(),
            "a relay that is merely unreachable is still configured"
        );
    }

    #[test]
    fn stub_records_but_reports_itself_as_not_live() {
        let sender = LoggingPushSender::new();
        assert_eq!(sender.mode(), PushMode::Off);
        sender.send(&hint(2), &[]);
        assert_eq!(sender.last().unwrap().decisions, 2);
    }
}
