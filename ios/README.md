# CodeConnect — iPhone app

SwiftUI, iOS 17+. Talks to the Mac daemon (`ccd`) over the tailnet WebSocket
protocol defined in `mac/protocol/src/ws.rs`.

## Session identity

A run's `session_uid` is a ULID minted once when the run starts and never reused,
and its `session_id` carries the same value (see "Session identity" in
`mac/README.md`).

This app keys **everything** by `SessionSummary.sessionKey` / `Event.sessionKey`,
which is that uid: the event stores, the subscriptions, the on-disk cache, the
diff cache, the review marks, the fleet rows, the navigation routes, and the run
an answer is scoped to. A row is called by its project, never by the uid.

Two consequences worth stating:

* **Two runs of one project are two sessions.** They get two rows, two timelines
  and two rails. The uid keys them; it never names them. A row is called by the
  **project** the daemon resolved (`RunLabel`), and where two runs share one
  project each row adds the time it started — but never when two runs started
  in the same minute, because a discriminator that ties is worse than none.
* **An answer names its run** (`answer.session_id`). The daemon refuses an
  unscoped answer when one `request_id` is open in two runs rather than guessing;
  sending the uid means that path is never reached. In-flight answer state is
  keyed by `(run, request_id)` for the same reason.

`DaemonProfile.scopesSessionsByUID` is the gate: every connected computer mints
uids, so its runs are keyed by uid. Only while nothing is known of the computer
does the app keep a run's name as its identity.

The local cache records which of the two regimes wrote it. On the first connect
to a uid-minting daemon the name-keyed files are **dropped**, not remapped: a
file called `cc-1` holds whatever runs have held that name, spliced, and nothing
in it says which parts belong to the run now offering that uid. The sessions that
lost history say so (`GapNotice.cacheDiscarded`); a cold re-sync costs one
bounded backfill.

No third-party package: the one package the app depends on is
`../CodeConnectKit`, which depends on none.

The icons are [Phosphor](https://phosphoricons.com)'s (MIT), copied rather than
depended on: only the SVGs the app draws, from `@phosphor-icons/core` 2.1.1, in
`CodeConnect/Assets.xcassets/Phosphor` (regular, bold and light for a line icon,
fill for a filled one), with Phosphor's licence shipped in the app as
`CodeConnect/Resources/Phosphor-LICENSE.txt`. `CCIcon` draws them.

## Open and run

Sources live in Xcode **synchronized file groups**, so adding a Swift file
requires no project edit.

```sh
open ios/CodeConnect.xcodeproj          # or:
cd ios
xcodebuild -project CodeConnect.xcodeproj -scheme CodeConnect \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' build
```

Pair by scanning the QR that `codeconnect pair` prints on the Mac. Manual entry
takes either the eight-character code from the same output or the static
`codeconnect token`. The QR holds a link, `https://codeconnect.sh/p#…`; the
iPhone's camera opens it in the app (Associated Domains, `applinks:codeconnect.sh`),
on a sheet that names the computer and pairs only when Pair is tapped
(`PairingLinkSheet`).

With nothing paired, the Settings tab offers "New here? Look around with
sample data", for someone without a computer to pair with. It opens a **sample
fleet**: recorded frames replayed through the real decoders, labelled "Sample fleet"
where they appear, and connected to nothing. It takes an explicit tap, creates no
pairing and opens no socket, and nothing in it reports a link
(`AppModel.startSampleFleet`). Its approval cards say their text matches the sample
data, not a computer.

## Layout

| Path | What it is |
|---|---|
| `../CodeConnectKit/` | The shared Swift package (iOS and macOS) the app depends on: the `Codable` mirror of the Rust wire types, a `serde_json`-compatible canonical serialiser, typed reads over raw hook/transcript payloads, the session-start model, `DaemonConnection` (one supervised `URLSessionWebSocketTask`), Keychain pairing, this device's identity, the relay credential and its enrollment, the unified-diff parser, and the models: every paired computer (`Machines`, one `AppModel` each), event ingest with gap detection, the timeline builder, fleet ordering, link health, payload-hash verification, risk reconciliation, the Deck queue, preferences, the on-disk event cache, the start-up purge of credentials earlier releases stored, and the `PushRegistrar` seam with `PushWire`. |
| `CodeConnect/Net/` | `PushRegistration`, which asks iOS for notifications and an APNs token, and the hand-off to Tailscale. |
| `CodeConnect/Model/` | `Dictation`, speech to text for the compose bar. |
| `CodeConnect/Views/` | Fleet, Deck, session detail (the timeline), decision card, diff, pairing and settings. |
| `CodeConnectTests/` | Unit tests. Wire types are tested against JSON written by hand from `mac/protocol/src`. |
| `CodeConnectUITests/` | End-to-end. `ApprovalFlowUITests` and `LiveDaemonUITests` need a **real** daemon; `DeckUITests` replays contract-shaped frames. |
| `CodeConnectRenderHarness/` | The render catalog. Its own target, in its own scheme, **excluded from the product scheme's TestAction** — nothing here changes the product's test counts. See *The render harness*. |
| `scripts/render-screens.sh` | Drives it. |

## Tests

```sh
cd ios
# Unit tests — no daemon needed. 110 of them.
xcodebuild test -project CodeConnect.xcodeproj -scheme CodeConnect \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -only-testing:CodeConnectTests

# The Deck, driven by replayed daemon frames — no daemon needed. 22 of them.
xcodebuild test … -only-testing:CodeConnectUITests/DeckUITests
```

Both suites are green from any starting state: **`DeckUITests` pins its own
Dynamic Type size on every launch** (`-UIPreferredContentSizeCategoryName`), so
the old footgun — leave the simulator at AX5 after a render pass and four tests
fail because `Come back to this` is below the fold — no longer applies. Do the
same in any new UI test rather than reading the simulator's ambient size.

**A test that measures time or counts body passes has a class of its own**, named `<Class>SerialUITests`: one
that asserts an elapsed time, drives a long press into a drag, or reads `-CC_ROW_RENDER_PROBE`'s counts. Those are
the tests a loaded or parallel run can make wrong. It shares its class's helpers through `<Class>UITestsBase`. No
fixture rests on a clock: a held fixture waits for its test's signal (`FixtureSignals`). CI runs no UI tests: the
whole suite runs on a Mac through `ios/scripts/ui-suite-gate.sh` before every release (RELEASING.md, step 1).

Against a live `ccd`, the environment has to reach the **test runner**, not
`xcodebuild`:

```sh
TEST_RUNNER_CC_HOST=100.x.y.z TEST_RUNNER_CC_TOKEN="$(codeconnect token)" \
xcodebuild test … -only-testing:CodeConnectUITests/LiveDaemonUITests

# Pairing needs a fresh code — they are single-use and expire in five minutes.
CODE=$(codeconnect pair | awk '$1 == "code" {print $2}')
TEST_RUNNER_CC_PAIR_CODE=$CODE TEST_RUNNER_CC_PAIR_HOST=100.x.y.z \
xcodebuild test … -only-testing:CodeConnectUITests/PairingLiveUITests
```

`TEST_RUNNER_`-prefixed variables in the *shell* environment are the documented
path and they work for `xcodebuild test`. They do **not** survive a
`build-for-testing` / `test-without-building` split, which is what a screenshot
or CI pass usually wants. There, the values live in the generated `.xctestrun`
and the working method is to edit it:

```sh
xcodebuild build-for-testing … -derivedDataPath dd
python3 - "$(ls dd/Build/Products/*.xctestrun)" <<'PY'
import plistlib, sys
path = sys.argv[1]
plan = plistlib.load(open(path, "rb"))
for cfg in plan.get("TestConfigurations", []):
    for target in cfg.get("TestTargets", []):
        target.setdefault("EnvironmentVariables", {})["CC_HOST"] = "100.x.y.z"
plistlib.dump(plan, open(path, "wb"))
PY
xcodebuild test-without-building -xctestrun dd/Build/Products/*.xctestrun …
```

Passing `CC_HOST=… xcodebuild test …` sets the variable for `xcodebuild` and
nothing else; the runner never sees it.

Tests that need a pending approval skip rather than fail when the fleet is clear.

### Test seams

All `#if DEBUG`, all driven from the launch command line, none present in a
release build:

| Argument | What it does |
|---|---|
| `-CC_HOST -CC_TOKEN` | pairs without typing, with that machine alone |
| `-CC_PAIR_HOST -CC_PAIR_CODE` | runs the real pairing-code exchange without a camera, adding a machine as a scan does (`-CC_PAIR_PORT` for a port other than 8787) |
| `-CC_FIXTURE deck` | replays daemon frames for three blocked agents at three risk classes |
| `-CC_FIXTURE stacked` | the same fleet plus a **second decision on one agent** and a fifth agent **running a tool**. The Needs you section counts sessions, and the Deck counts pending cards. |
| `-CC_FIXTURE longOutput` | the `deck` fleet plus `fx-5`'s turn ending in a finished command with **60 lines of output** and one more call after it. The only fixture with a tool output past its 40-line "Show all", which at the tail is the geometry where the timeline once carried the reader to the last line |
| `-CC_FIXTURE wideTool` | the `stacked` fleet with the running agent one call further on, an MCP tool (`mcp__filesystem__list_directory_with_sizes`) whose name alone is **wider than a phone row**. A row that wide must not move the screen's edge: the fleet's stack once sized itself to it and pushed every band header off the left of the screen |
| `-CC_FIXTURE mcpApproval` | the `stacked` fleet with `fx-5`'s turn held on an **MCP tool's approval** (`mcp__filesystem__list_directory_with_sizes`, after its last call). The only fixture with an MCP name on the chat's approval row, whose width once left that row and every tool row above it showing no command |
| `-CC_FIXTURE_LONG_REPLY YES` | with `-CC_FIXTURE hostedSettings`, a question and a reply in eight numbered sections on `fx-2` (Claude in Full Access), longer than the screen at every size, so a render can scroll the reply's text to where the settings line stands |
| `-CC_FIXTURE_NOW <rfc3339>` | debug builds: the fixtures stamp their events against this clock instead of the device's, so a render's clock times read before its status bar's; ages are still drawn against the device's clock, so only a scene with no age on screen takes it (`session-showcase`) |
| `-CC_FIXTURE_PLAIN_CONVERSATION YES` | debug builds, with `-CC_FIXTURE timeline`: `fx-7` ends on its last finished turn, without the follow-up a Stop cancelled, and its run is a hosted Claude run (Sonnet 5.5, High, asking mode) whose settings line draws; the website's conversation (`session-showcase`) |
| `-CC_FIXTURE_APPROVALS YES\|LONG\|TWO\|LONGCMD` | debug builds, with `-CC_FIXTURE deck`: `fx-2`'s chat holds the ask, a Write and a command answered from a Mac, a read answered from an iPhone, and an Edit still pending (`approvalsConversationJSON`); `LONG` gives the Edit a path of ninety characters; `TWO` adds a second waiting approval, a `git push`, behind it; `LONGCMD` answers the command under a tool name that is its own long command line |
| `-CC_FIXTURE_HANDOFF short\|long\|refused\|uncertain\|slow\|running\|done` | debug builds, with `-CC_FIXTURE picker`: the computer's answers to a request to continue `fx-1`'s conversation with another agent. `short` and `long` make a summary of a few lines or of eight kilobytes and take it; `refused` refuses the preview ("Answer the card that is waiting first."); `uncertain` takes the summary and reports the new session unanswered; `slow` waits for the test's `handoff` signal before it answers; `running` has the conversation's reply running, so the page says so and the confirmation waits for it with Cancel offered: the test's `handoff` signal ends the reply and takes the summary; `done` stages the conversation after the switch: `fx-1` and the Codex run `fx-10`, each with its line |
| `-CC_FIXTURE_REAL_NAMES YES` | the fixture fleet's first seven projects as `storefront-api`, `ios-app`, `docs-site`, `query-parser`, `web-dashboard`, `auth-service` and `search-indexer` in `/Users/jordan/code`, the folders the start-a-session fixture lists, so a card and its project are one folder |
| `-CC_FIXTURE_SITE YES` | debug builds: the website's sample, as the design team's Mac pictures hold it: the computer is "Mac Studio", runs 1–7 are in storefront-api, data-pipeline, docs-site, web-dashboard, query-parser, docs-site and query-parser, `fx-7` is titled "Parse ISO dates with offsets", and `stacked` holds five decisions (its four and the MCP card on `fx-5`) |
| `-CC_FIXTURE_USAGE YES\|limits` | debug builds, on the active fixture: each run uses the added account selected for its agent in `-CC_ACCOUNTS_WIRE` and displays that account's reported limits; with `YES` each run also reports its context (390k of 1M), so the settings line draws the run's usage and its sheet the Usage section |
| `-CC_FIXTURE_LIMIT <which>` | debug builds, with `-CC_FIXTURE_USAGE` and `-CC_OPEN <session>`: that run's summary carries `limit`, stopped at that usage limit (a `LimitKind` wire name: `five_hour`, `weekly`, `weekly_opus`, `weekly_sonnet`, `extra_usage`, `credits` or `workspace`) |
| `-CC_OPEN <session>` | debug builds: the session key `-CC_FIXTURE_LIMIT` and `-CC_FIXTURE_FAILED` mark. The iPhone opens nothing by it; the Mac app opens that run beside its list |
| `-CC_FIXTURE_FAILED <failed>` | debug builds, on the active fixture: the run `-CC_OPEN` names ends a last turn that failed (run state 04), a `turn_complete` carrying `<failed>` as ccd files it (`{"status":529,"message":"API Error: …"}`) after its events |
| `-CC_START_OUTCOME pending\|instant\|folder_missing\|agent_missing\|launch_failed` | a fixture start stays starting, or ends in that failure, in the detail the computer sends; `instant` succeeds and lists the session at once, before the starting screen appears; without it a fixture start succeeds and its session arrives listed with its first events |
| `-CC_START_AGENTS claude` | the fixture computer has Claude Code and no Codex |
| `-CC_START_AGENTS_WIRE <agents>\|picker` | the fixture computer's agents as a recorded frame's `agents` JSON gives them; `picker` gives all nine, available, seven signed in and Grok Build and Qwen Code signed out, each with its whole model list as recorded on 0.19.62 (172 models, `PickerFixture.agentsJSON`) |
| `-CC_FIXTURE picker` | debug builds: nine live runs `fx-1`…`fx-9`, one per agent (Claude Code, Codex, Antigravity, OpenCode, Hermes, GitHub Copilot, Grok Build, Qwen Code, Oh My Pi), each titled, in its own folder under `/Users/jordan/code`, on a model of its agent's list and carrying that list as its menus. `fx-1` (Claude Code, ios-app) holds a whole finished turn: a failing test run, a read, two edits, the passing run, `git diff --stat` and the reply; the fixture's diff is that turn's change |
| `-CC_FIXTURE_SECOND_LIVE YES` | with `-CC_FIXTURE_SECOND_MACHINE`, the second machine is online with its own two sessions and five projects, so a start can choose between two computers |
| `-CC_FIXTURE_SANDBOXES YES` | Settings › Integrations › Sandboxes keeps its keys, caps and Default in memory: Daytona and E2B added, E2B the Default, Vercel not; a key that reads `refused` is refused, and no provider is ever asked |
| `-CC_FILTER <name>` | narrows the home to the computer of that name once the fleet has it, as the header's menu does; `FleetFilterUITests` uses it |
| `-CC_FIXTURE spoofedCommand` | one blocked agent whose command carries a **right-to-left override** (`git push origin <U+202E>niam ecrof--`, drawn as it arrives as `git push origin --force main`) and whose description carries a NUL. The only fixture whose command reads as a different command; every surface draws the override as U+FFFD |
| `-CC_FIXTURE single` | the `deck` fleet with **one card**, the force-push on `fx-1` |
| `-CC_FIXTURE empty` | paired and connected with **no session at all**: the first screen after pairing. The only fixture that reaches the empty fleet: “Start an agent”, “Agents you start with CodeConnect appear here.”, and a Start an agent button when the computer can start one |
| `-CC_QUESTION <state>` | one Claude session holding a four-question `AskUserQuestion` card from a minor-21 daemon — `held`, `at-mac`, `ended`, `answered`, or `old-mac` (minor 20, no `question_card`). See *Claude's questions* |
| `-CC_FIXTURE_LATE_EVENTS <n>` | holds back the fixture's last `n` frames and delivers them in stream order, the `i`th on the test's `late-<i>` signal: events that arrive while the reader is on screen, so a test can act first and then see whether each is followed or counted as "N new" |
| `-CC_FIXTURE_LATE_APPROVALS YES` | holds back the fixture's stream from its first approval on, and delivers it on the test's `late-approvals` signal: a socket still catching up when a tapped notification's link is consumed |
| `-CC_FIXTURE_ANSWER_HELD YES` | holds a fixture's answer until the test's `answer` signal, so a test can see a card while its answer is on its way |
| `-CC_FIXTURE_LINK stale` | withholds the fixture's keep-alive `pong`, so `LinkHealth` crosses its 30-second `staleAfter` on its own and every action disables itself **with its reason**. Pairs with either fixture; without it, `stale` is unreachable under a fixture and therefore never rendered or tested |
| `-CC_FIXTURE_LINK_DROP YES` | drops the link once, on the test's `link-drop` signal, through the connection's own `stop()` (waiters failed, the handshake and the Mac's capabilities forgotten), and brings it back on `link-return` with the handshake the fixture ended up with. How a fixture run takes the Mac's removal capability away and gives it back with the rows on screen; `SwipeToRemoveUITests` uses it to prove a row comes back shut and forgets its refusal. Narrower than a real drop: no socket closes, no backoff, no redial |
| `-CC_FIXTURE_REMOVE_HELD YES` | holds a removal's answer until the test's `remove` signal, then refuses it with no answer, as every fixture removal is refused. Without it a fixture refuses at once, so a removal still on its way ("Removing", and whatever happens around it, such as the link dropping) could not be shown |
| `-CC_FIXTURE_CACHED <seconds>` | restages the fixture's fleet as one read off **disk** that many seconds ago, so the cached banner draws its age. Without it the cached fleet — the state where every wait clock ticks off data that arrived before launch, and a reader cannot tell a `5m40s` read off disk from a live one — could not be rendered or tested at all. Compose with `-CC_FIXTURE_LINK stale` for the **compound** banner the ladder was rebuilt for: the link's classification carrying the cache's age, one banner, both facts |
| `-CC_RENDER_PROBE YES` | adds a 1pt invisible element carrying the content-size category this process actually resolved to (`cc-render-probe`). The render harness reads it before it photographs anything — see *The render harness* below. Off by default so it cannot appear in a tree a product test is counting |
| `CC_TOOL_BOARD=<lines\|opened\|groups\|sheet\|settled\|live>-<dark\|light>`, `CC_TOOL_BOARD_PAGE=<n>` | (environment) boots into one approved tool-call board, drawn by the product's own call, group and window views from the Kit's `ToolCallBoards`, showing its n-th screenful from the top (`ToolCallBoardScreen`). The render catalogue photographs each board's screenfuls, dark and light |
| `-CC_FIXTURE_READ_LINES <n>` | with `-CC_FIXTURE_READS`, makes each Read's result n numbered lines long (Claude's `N<tab>text` shape) instead of "ok": an opened call with more than 40 lines, for the "Show N more lines" sheet |
| `-CC_REDUCE_MOTION` | the tool-call views stand still, as under Reduce Motion: the spinner a still half ring, no shimmer, the running verb in the first text colour. Lets a render show the Reduce Motion state the simulator cannot be set to |
| `-CC_ROW_RENDER_PROBE YES` | adds a 1pt invisible element (`cc-row-render-probe`) listing, per fleet row, how many times it has drawn other than on its own clock's tick, and how many times it has been made anew. `FleetRowRenderSerialUITests` reads it to prove one session's event redraws that session's row and no other |
| `-CC_DEEPLINK codeconnect://…` | delivers a deep link at launch, the same way a tapped notification does. `…/deck/<request-id>` opens a **named** card — a URL can name one; a notification cannot, and does not try — which is the only way to assert the read gate on one card without three drags and a postpone standing between the test and the assertion |
| `-CC_OPEN_LINK https://codeconnect.sh/p#…` | opens a link at launch through the handler `onOpenURL` calls. A pairing link, the one a `codeconnect pair` QR code holds, arrives on iOS as a universal link only once codeconnect.sh vouches for the build, which a simulator run cannot arrange; this is how `PairingLinkUITests` and the render harness reach its sheet |
| `-cc.debug.diff sample` | renders a diff shaped to exercise every part of the diff grid at once — all three syntax roles, word-level tints, a wrapped line, a hunk header — without a daemon or a dirty worktree |
| `-cc.debug.diff truncated` | a capture the daemon cut short, longer than the grid draws in one pass — the truncation banner, the per-hunk `N more lines` marker, `Draw more`, and the terminal `Cut short by your computer` marker. Reaching this state for real took a generated 13,000-line file and a live Mac, which is why it shipped as a blank black rectangle |
| `-cc.debug.diffRows <n>` | lowers the grid's per-hunk row budget from 400, so the held-back marker is on screen without dragging through 400 rows |
| `-cc.debug.sendText <mode>` | resolves typed sends locally, the way `-CC_FIXTURE` resolves decisions, so a send's outcomes can be photographed: `sent` and `duplicate` (`Fixtures.sendTextResult`) |

`-CC_FIXTURE` also resolves answers locally, because the Deck's advance
behaviour cannot be exercised otherwise. The real answer path — daemon, ledger,
duplicate detection — is covered by `ApprovalFlowUITests` against a live `ccd`.

### The render harness

```sh
ios/scripts/render-screens.sh --device "iPhone 17 Pro"
```

Every catalogued screen, at **`L` and AX5**, into
`ios/.artifacts/ui-renders/<timestamp>/{L,ax5}/<scenario>.png` with a
`report.txt` beside them. Gitignored. `--size L` or `--size ax5`
renders one; `--keep-simulator` leaves the throwaway device behind for poking at.
The status bar is pinned (9:41, full battery, full signal), so two passes draw
the same status bar over an unchanged screen.

It is an **inspection instrument, not an assertion test**. It makes no pixel
assertions. It reaches a state, proves the process is at the size the pass
claims, and photographs it — and it **exits nonzero if any scenario cannot be
reached or captured**, because a state nobody can reach is a state nobody has
looked at. Seven Deck states went a long time being exactly that, and the two
worst diff-sheet bugs — a blank black rectangle, and the app's own words
attributed to the daemon — were states no render could reach.

Three things about how it is built, each of which is a bug that has already been
paid for:

* **It runs its own simulator and deletes it.** A pass that leaves your working
  device parked at AX5 costs four `DeckUITests` failures the next morning.
* **The type size comes from `xcrun simctl ui <device> content_size`, once per
  invocation, and the harness never calls `XCUIApplication.launch()`** — it
  `terminate()`s and `activate()`s. `xcodebuild test` plus `launch()` resets the
  simulator's content-size category, and `TEST_RUNNER_*` never reaches the
  runner, so an "AX5 pass" that silently ran at `L` is indistinguishable from one
  that worked. Some earlier AX5 measurements were exactly that.
* **It carries a calibration mark.** `-CC_RENDER_PROBE` puts the category the app
  *actually resolved to* in the accessibility tree, and the harness checks it
  before every capture. A render that cannot state its own conditions is not
  evidence.

**The catalog is part of the screen inventory.** Adding or removing a
user-visible screen, or a safety- or honesty-relevant state of one, requires
updating `CodeConnectRenderHarness/RenderCatalog.swift` in the same change. A
scenario is a name, a purpose, the launch seams that reach it, and the assertions
that prove it arrived — about fifteen lines, and the reason the next look at a
screen can start from pictures instead of guesses.

Nothing in that target runs under `-scheme CodeConnect`: it lives in
`CodeConnect Renders`, so the product suites' counts are untouched.

### Driving the UI from a test

Two idioms, both found the hard way:

* **`app.swipeUp()` scrolls nothing in this app.** Measured on the Deck at AX5:
  five consecutive calls moved the card's scroll view exactly zero points. The
  flick's end point lands in the navigation bar and the gesture is never
  delivered to the scroll view. Use
  `press(forDuration: 0.05, thenDragTo:)` between two coordinates that are
  **both** inside the document — `(0.5, 0.45)` to `(0.5, 0.15)` works every
  time.
* **`firstMatch` on the action bar.** SwiftUI's `safeAreaInset` renders it into
  the hierarchy more than once, so an exact query is ambiguous even when only
  one is on screen.

## The honesty rules, and where they live in the code

"Never lie about state" is not a coat of paint; these are the specific places it
is enforced.

* **Freshness is measured, not assumed.** `LinkHealth.evaluate` derives from
  `lastContactAt` — when a frame last *arrived* — not from whether a socket is
  open. A 10-second app-level ping keeps that number meaningful on an idle link.
* **Stale links disable actions with a reason.** `LinkHealth.disabledReason`
  feeds `blockedReason` on the decision card and `sendBlockedReason` on the
  compose bar. There are no dead buttons without an explanation.
* **Gaps are surfaced, never smoothed over.** `SessionState.ingest` raises a
  `GapNotice` on a daemon `resync`, on a `seq` that does not follow the previous
  one, and when the daemon's log is *shorter* than the local cache.
* **…and withdrawn when they stop being true.** A sequence-gap banner records
  which `seq` numbers are missing and is restated — or removed — as a replay
  fills them. A warning left up after its reason is gone teaches people to
  ignore warnings.
* **A catch-up changes the screen once.** Every new link (the launch's first
  included) and every return to the foreground opens a catch-up: the phone
  replays what the Mac did while it was away, and what is on screen stays as it
  was until the replay has caught up, then changes in one publication per
  session and one of the list — never a row stepping through old events. Caught
  up means every session the catch-up's own list names holds that list's
  `last_seq` on a subscription this link settled, has something to show or
  nothing earlier to page back to, has no page or card fetch in flight, and
  holds every open card the list names (`AppModel.advanceCatchUp`). The own list
  is matched by position: `sessions` requests are written one at a time and
  counted, the Mac answers them in order, a `sessions_unavailable` error takes
  its request's place, and on a link that stayed up only replies from the
  catch-up's own request on count — an older one in flight neither resets the
  window nor releases. The screen is held from the moment the app leaves (once
  there is a screen: not behind the launch's loader before any link), since a
  resuming app reads its socket before it is active; nothing is released while
  it is away, and the return re-aims the catch-up as it begins (the first
  `inactive` or `active` after the background), as do a redial and a second
  return. Away, no stall is looked for. A catch-up that gets no list and
  advances nothing it is owed — a list repeating what is owed is not progress —
  for fifteen seconds on a link that is up redials; it never releases part of
  the replay, and a link that fails keeps the old screen under its banner until
  the redial has caught up. An open chat takes the change in one step without
  animating it (`PageAnchor.catchUpWillLand`): a reader at the latest lands at
  the latest, one whose place survives keeps it with "N new" set once to the
  rows below it, and one whose rows fell below the new window is at the newest
  rows with no count. A too-short chat may page back as a second change after
  it. A Deck opened from a notification during a catch-up shows "Catching up"
  and then the cards, opened as of that moment (`AppModel.deckAwaitsCatchUp`),
  with the link's own sentence under the ring while it cannot catch up; one
  opened from the bar shows the cards on screen, and one left open does not
  count the cards a catch-up brings as arrivals. The clock every age reads
  (`AppModel.now`) is set on the change to active or inactive, so no age is a
  second stale on the way back.
* **A cold open waits to be caught up, under the splash.** The system's launch
  screen is the app's ground alone; the mark's slice (`LaunchMark`, the Mac's
  too) assembles from it, then breathes until the first link's catch-up ends,
  and leaves the moment that wait is over, with the fleet already laid out under
  it. Nothing fades. Past a second the line under the mark says
  "Connecting to <computer>". The Mac is dialled once the saved fleet is loaded, so the saved
  fleet is what the splash leaves to. A Mac that has not answered gets three
  seconds, then the saved fleet under the link banner; one that has answered
  gets until it has caught up, fifteen seconds at most, after which the saved
  fleet shows and the catch-up, still open, updates it once. A refused token
  ends the wait at once, so its banner shows (`AppModel.waitOutLaunch`). With
  no computer set up the intro plays and onboarding is cut to; with Reduce
  Motion the mark stands still and is cut away. Only a cold launch plays it.
  After a first pairing the loader ("Connecting to your computer") covers the
  same wait.
* **Cold opens are stamped.** Anything read from disk carries its age until live
  data replaces it, on the fleet and per session.
* **No optimistic approvals.** A tap shows a spinner; the card only changes when
  `answer_result` comes back.
* **The card proves its own text.** `ApprovalCard.verification` re-hashes
  `display_text` against `payload_hash`.
* **An inferred outcome is never stated as fact.** A record an earlier daemon kept
  with `inferred: true` — it saw the prompt leave, it did not see the answer —
  says "Closed", never "Allowed" or "answered" (`AnswerOutcome.decisionLabel`). Where an answer came from is said as far as the
  record proves it (`AnswerOutcome.provenance(on:)`): `phone` names the kind of
  paired device the record says sent it (`answeredOn`), "from a Mac" or, read on a
  Mac, "from an iPhone", and "from a phone" where an iPhone or an unknown device
  answered and the phone reads it; read on a Mac, a record that names no device is
  "from a paired device"; never "this app". A resolver this build does not name is
  "by an answerer this app does not recognise", never one of the others.
* **A diff carries its capture time and its truncation.** An empty diff renders
  the daemon's `note`, which is the only thing that tells a clean tree from a
  directory that was never a git repository.
* **Capability badges are reported, not guessed.** Each row on the trust screen
  is what the computer said about itself; before it has said anything, the screen
  says it doesn't know.

## Correctness invariants worth not breaking

* **What is on screen is published; everything else reads the truth.**
  `SessionState` holds the truth and publishes `SessionState.Shown` — the
  timeline, cards, window, facts, freshness, Stop's running turn and the review
  mark — at the end of each entry point; `AppModel` publishes the list, the
  sessions screens draw and the fleet's freshness the same way
  (`publishList`). Views read only the published side (`shown(for:)`,
  `shownSummary(for:)`, `shownApproval(sessionKey:id:)`, `fleet`, `deck`, …).
  Send gates, validation and requests read the truth: Stop and compose
  (`stopBlocked`, `composeBlocked`), bulk removal, an answer — which rebuilds
  its session and sends nothing for a card the truth has resolved — the command
  sheets' receipts and their `eventHighWater` fence, and deep-link names. The
  reader's own acts publish what they change at once, catch-up or not: a
  removal takes its row and cards, a review mark is the seq on screen, and a
  dismissed gap notice goes.

* **Ingest is coalesced, and the buffer is settled before anything reads it.**
  A replay arrives one frame per turn of the main actor, so events at or below
  the tail are held and merged in one pass per 16ms window instead of one
  whole-array insert and one full timeline build each. `settlePendingEvents()`
  drains that buffer before the cache is written, so a snapshot taken mid-window
  can never persist a log with a hole in it, and `rebuildNow()` draws every
  timeline before the fleet is first shown, so the reveal is not followed a beat
  later by its rows filling in.
* **A chat holds the newest 500 events, with no hole down to its tail**, on a
  Mac that serves pages (the `history_pages` capability, `DaemonProfile.pagesHistory`). At launch and
  on return to the foreground `SessionState.applyWindow` keeps what is held only
  if it covers those 500 contiguously, and otherwise drops it and subscribes
  from there; a reconnect while open keeps earlier pages unless it missed more
  than 500. Earlier pages come one `history` request at a time and are merged
  and drawn once, on their `history_end`; any other event below `windowStart` is
  dropped. A window that starts past everything held skips events the Mac never
  sends, so a Codex turn a compose reported running is forgotten then; one still
  running names itself again in the window, and keeps Stop. A window with
  nothing the fleet counts as activity pages back by itself until it has
  something or reaches seq 1, and a failed page stops that. The cache keeps the
  newest 500. An older Mac keeps the 400-event backfill and "Load all".
* **Reaching the top of a chat loads the page above it, in place.** The head row
  is a spinner while a page loads and blank otherwise; its probe
  (`HeadObserver`, the top-edge twin of `TailObserver`) asks when a hand scrolls
  within a screen of the top, or once an upward move of the offset that no
  change of size explains reaches the top (the status bar, VoiceOver); on the
  way there the move may be the list's own as rows above change. Never on the
  first layout. A window shorter than its screen asks on its own, and a hand on
  it is the reader asking, which retries a failed page. When the chat becomes
  ready to page with nothing on screen moving (`AppModel.isReadyToPage`: the
  link back, no catch-up holding the screen, the window drawn through what the
  Mac listed, `SessionState.drawnThrough`), a
  reader whose ask went out and who has not left the top since, or a chat still
  short, gets the page, judged by `PageAnchor` once the list shows the rows
  published with it; a chat opened at its latest with the top within a screen
  does not. An ask that comes due while `PageAnchor` holds a row in place is
  dropped, and the probe reads again once the row is let go. During a catch-up
  the reader's asks wait for its end; the fill and card fetches run on the
  truth. `PageAnchor` is told as the rows above the reader are replaced on
  screen (`SessionState.onWindowChange`, at publication, with the strongest
  change since the last): a page committing, or the window set afresh on a
  return. It notes the first row on screen the change leaves standing (or,
  where a tool result folds into the call the page brought, that call), and once
  the list shows the published timeline puts that row back where it was, from a
  view inside the collection view, then gives back what the rows above grow by
  as they settle, during a fling as at rest, until the main actor turns. The row
  is never left above the screen. Putting the row back stops any motion of the
  offset but a hand's on a page: the list's own animated correction of an offset
  a reset's shorter content no longer reaches, or a scroll to the top the status
  bar started, would otherwise carry on from the row put back to the new top. A
  reset stops a fling under way too; a finger still on the list keeps moving it.
  It leaves a reader at the latest to the tail's follow, and one that leaves
  nothing on screen standing goes to the latest. Whether the next page follows
  is decided in that same pass, once the page is drawn: a reader still at the
  top, or a chat still short. "N new" counts the rows from events after the last
  one drawn before (`TimelineEnd`), so a page adds nothing, even a row it gives
  an older event the context to show.
* **Open cards and the run's facts outlive the window.** The Mac lists each open
  card in `SessionSummary.pending` by its request's seq. A card whose request is
  below `windowStart` is fetched alone (`history` with `limit` 1) and kept as a
  pin: never drawn in the chat, but built with the window's events, so a
  resolution in the window closes it and the window's rows know it is there. It
  feeds the Deck, the fleet, links and sheets. Only a list the current link sent
  pins anything; a pin shares the one request in flight with pages, never shows
  the head row's spinner, and a reader's ask behind it is woken when it ends
  (`AppModel.isReadyToPage`). Pins are checked against a list once the window
  holds everything it counts: a card the Mac stops listing is dropped unless the
  phone holds its answer, which an open sheet shows and which stays with the
  card when the window moves past it; one a page reaches is the window's again,
  one a trim takes stays pinned without a fetch, and a fetch that brings nothing
  is not repeated until a new link or window. The fill asks for open cards
  before any page. A pinned question's hold is the newest held for it, else the
  Mac's. The permission mode and the model shown are the newer, by seq, of what
  the window says and the Mac's own account (`AppModel.permissionMode(for:)`,
  `confirmedModel(for:)`), a model's tie being the Mac's: it is one receipt read
  twice, and the Mac's reading names the model id; an older Mac sends neither
  and nothing changes.
* **One live request per correlation key** (`DaemonConnection.request`).
  `send_text_result` and `diff` carry only a `session_id`, so
  replies can only be matched by position; two concurrent requests for one key
  could have their *results swapped*.
* **Abandoned requests leave a tombstone**, so a late reply is consumed and
  discarded rather than handed to the next request for the same key.
* **Answer-in-flight state lives on `AppModel`, keyed by `request_id`** — not in
  the decision card, which gets fresh `@State` when re-presented.
* **Subscriptions are generation-stamped** (`AppModel.subscribeIfNeeded`).
* **Sockets are closed by identity** (`DaemonConnection.close(socket:session:)`).
* **A pairing code is never persisted.** It is single-use with a five-minute
  life; storing one would produce a pairing that looks valid and can never
  connect. The device token from `hello_ack` is what reaches the Keychain — and
  a pairing hello omits `token` entirely, because the daemon *prefers* a token
  when both are present, so even an empty string would be checked as the
  credential and the code would never be read.
* **One phone keeps several machines** (`PairingStore.machines`), all in one
  Keychain item. A machine is its host and port, compared without case: scanning
  a new one adds it, re-scanning one already paired replaces only its credential,
  and removing one removes only its record and its cache folder
  (`EventCache.machine(_:)`, under `cache/machines/<id>/`). The same computer paired
  once by address and once by name is one machine once its daemon has said which
  daemon it is (`hello_ack.machine_id`, minor 26, kept as `PairedMachine.daemonID`):
  the machine paired first keeps its record, its cache and its name and takes the
  later pairing's address, credential and place, and the later record and its
  folder go (`Machines.identified`, `PairingStore.merge`). A record whose address
  never answers is never identified, so it stays until removed; a daemon older
  than minor 26 is told apart by address alone. The single pairing an earlier
  build kept becomes the first machine on first launch, with its cached history
  moved into that machine's folder.
* **Every machine has its own connection, and one fleet shows them all**
  (`Machines`). Each paired machine has an `AppModel` of its own — its link, its
  cache folder, its catch-up, its sessions — so nothing one Mac says reaches
  another's state, and the screens under a session (approve, answer, stop,
  compose, diff) are handed the model of the machine the session is
  on. The home groups sessions by status across computers. The computer filter
  narrows the list to one machine, and each row uses its own machine's link
  (`Machines.model(for:)`, `AppModel.linkHealth`). The Deck brings together
  pending decisions across machines. The offline banner appears when none of the
  computers can be reached (`Machines.linkModel`).
  Adding a machine dials it on its own link without touching the others';
  removing one closes its link and deletes its cache. A notification tap opens
  the merged Deck, which waits for the machines still catching up on a live
  link.
* **Risk is reconciled by taking the stricter reading** (`RiskAssessment`). The
  daemon sees the repo and can tighten a gate; it can never loosen one below
  what this build's own reading of the command justifies. `git push --force`
  is never shown as routine because a rule file said `low`.
* **Nothing in the Deck is a swipe.** Advancing is a button and answering is a
  button.
* **A fleet row opens its session, whatever its status.** A Done row's turn
  may have been watched at the Mac or changed nothing, so its diff is one tap
  away on the session screen, never where the tap lands.
* **A HIGH-risk approval is one tap, like any other,** once its command has
  been on screen. The card shows the class as its tag and no line of reasons.

## Transport

A pairing made with `wss://` or `https://`, or one that has received a hello
acknowledgement over TLS, keeps using TLS on every retry and after relaunch: it
never goes back to `ws://`, so its credential is never sent in plaintext. A
computer that used TLS and now accepts only plaintext stays disconnected until
TLS is restored or the computer is paired again.

A pairing that neither asked for TLS (`wss://` or `https://`) nor received a
hello acknowledgement over TLS starts on `ws://`. When the computer then says it
holds a certificate, the app tries `wss://`, and the scheme is kept only once a
hello acknowledgement has come back over it. Until then, two consecutive
failures that a change of scheme could fix try the other (a name that does not
resolve, or a refusal from the computer, does not count), which is how a daemon
that has just turned TLS on is found: it stops speaking `ws://` on that port, so
nothing arrives to announce it.

A pairing made against an IP literal stays on `ws://` unless `wss://` or
`https://` was typed: a `tailscale cert` certificate carries a DNS SAN and can
never validate against `100.x.y.z`. Settings says so and points at re-pairing
from a fresh QR, which carries the MagicDNS name when the computer has one.

`capabilities.tls` ("the daemon holds a certificate") and `capabilities.tls_active`
("this connection is encrypted") are different facts and are shown separately.

## Relay-backed push (App Attest)

When the paired daemon advertises `push_relay` (protocol minor 14), the phone
earns a relay credential before it can be rung by a Mac that holds no Apple push
key of its own. `RelayEnrollment` does it lazily — only after a relay-capable
handshake and an APNs token, single-flight per `(token hash, environment)`. It
attests to the relay with App Attest, receives an opaque bearer, and stores the
bearer and the App Attest key ID in the iOS Keychain, `ThisDeviceOnly`
(`CodeConnectKit/Sources/CodeConnectKit/RelayCredential.swift`). The credential then rides `register_push`'s
`relay_credential` to the daemon over the same paired socket; the phone never
sends the attestation to the daemon and the daemon never mints a credential.

`PushMode` (`none` / `direct` / `relay`) is normalized from the capabilities with
**direct precedence**, and every push UI and flow check reads that mode rather
than raw `capabilities.push`. A **direct**-key daemon makes no relay request at
all. On foreground, debounced, the app rechecks the credential and acts on the
relay's status: `active` keeps the bearer; `reissue` asks the relay to mint a
replacement after an App Attest assertion; `reenroll` — including a bearer below
the generation floor — performs fresh App Attest enrollment with a new key;
`token_invalid` drops the cached tuple and registers with APNs again. A device
whose App Attest is unsupported keeps every other app feature and simply receives
no relay push. `hello_ack.push_environment` is the daemon's authoritative APNs
environment for the registered token; the app persists a correction rather than
resending its cached value.

## Codex sessions

A Codex session is a second agent, not a second app. It arrives on the same socket,
through the same event log, and every screen that names a run names it the same way.
Three surfaces differ, and each is gated rather than assumed.
[`docs/codex.md`](../docs/codex.md) is the operator page for the Mac side.

**Every Codex card asks what Claude's asks.** Which answer surface a card gets is decided
by the *session's agent* and the options the request carried, read from
`tool_input.options[]` (`CodeConnectKit/Sources/CodeConnectKit/CodexWire.swift`): a card offering
`accept` and Codex's "No" (`decline` on an MCP tool call, else `cancel`) gets Deny, Allow,
and Allow for This Session where it offers `acceptForSession` (a file change, a message card,
never a command), and each is sent as the option it stands for (`DecisionCard.codexAllowDeny`,
`AppModel.wire`); the permanent "don't ask again for commands that start with…" is never sent.
A card offering neither keeps its own numbered options under **Choose one**, an option whose
label the daemon did not supply falling back to its id, and a card whose options this build
cannot read is rendered **unanswerable**. A
`fileChange` card draws its patch **inline**, between the command and the consequence,
because what would be written is part of the question — bounded by a row budget, folded
past the fourth file, and always headed with the whole file count so a fold cannot hide
one. A Codex card shows no raw wire: the `tool_input` / `request_id` / `payload_hash`
disclosure is Claude-only.

**Stop and the composer are gated by one rule, computed in one place.**
`CodexLinkState.canActuate(_:)` in `CodeConnectKit/Sources/CodeConnectKit/WireTypes.swift` is the single gate and
nothing else in the app re-derives it; `CodexProse.stopUnavailable` and
`CodexProse.composeUnavailable` turn a refusal into the sentence shown under the
control. Both verbs require the daemon to have advertised the capability
(`codex_interrupt`, `codex_compose`) **and** `agent == codex` **and** an actuatable
`codex_link`. Where they differ:

| | Advertised as | Link states that actuate | Also requires |
|---|---|---|---|
| Stop | `codex_interrupt` | `subscribed` | a known running turn — there is nothing honest to stop without one |
| Composer | `codex_compose` | `subscribed`, `bound_not_started` | — |

`bound_not_started` is compose-only on purpose: the daemon has proved that thread has
never run a turn, so a first turn cannot collide with one, and there is correspondingly
no turn to stop. The three words the app knows are `subscribed`,
`bound_not_started` and `none`; a word it does not know is **kept verbatim
and actuates nothing**, because the only safe reading of a value this build cannot
interpret is "not offered". An absent field decodes as `none`. The capability is
checked again in front of `send` rather than only on the button, so a control that
should not have been drawn still cannot write.

**Every outcome is named, and none is collapsed.** A compose answers with `started`,
`steered`, `duplicate`, `rejected` or `indeterminate` — plus an arm for a status this
build does not know. A message that landed (`started`, `steered`, or a `duplicate`
replay of one) draws no line: the message appearing in the conversation is the news. Stop
answers with `aborted`, `duplicate`, `rejected` or `indeterminate`, and the same unknown
arm. A `rejected` or `indeterminate` message is the daemon's own sentence, rendered
verbatim and attributed to the Mac rather than paraphrased. The two enums are
decode-only: nothing in the app constructs one. `CodeConnectKit/Sources/CodeConnectKit/CodexControls.swift` holds what
follows from each — an `indeterminate` spends its material so the same words can never
be sent twice, and an unknown status deliberately spends nothing and keeps the request
id open.

**A hosted Claude run can be stopped too, by its own rule.** `CodexProse.stopUnavailable`
switches on the agent: a Codex run keeps the gate above, while a hosted Claude run — `claude_interrupt`
advertised, `lifecycle == live`, and a running turn — is offered Stop with
**no `codex_link` check**, because a hosted run has no Codex link. For every agent, a confirmed stop appears once in the timeline as **Stopped**.
A refused or unconfirmed stop shows its explanation above the composer until the next send. When a Stop cancels a send, the daemon's `send_not_sent {reason: "stopped"}` marks the
person's row **"Not sent: stopped"**. On a computer that supports `settle_not_sent`, the message has a
card above the reply box where it can be sent again, edited or deleted. Returning to the foreground
keeps known unresolved cards when the app trims history it already saw. If a reconnect skipped events
that could have settled an older card, load earlier history to see whether it is still available.
A send the app refuses before it reaches the send path — a native
slash-command refusal, or one declined early — does not retire the stop note, so an earlier stop warning can
briefly shadow that refusal until the next action.

### The fixtures it decodes

Three Codex fixtures are **emitted by `ccd` and byte-pinned by a gate on the Mac side**,
which is why the app is allowed to decode against them: a hand-written fixture agrees
with its reader and neither agrees with the wire. That was not a hypothetical — the
app's earlier Codex fixtures were written in *Claude's* payload shape, and a real phone
drew a whole turn as a lone "Turn complete".

| Fixture | Where it runs | What it pins |
|---|---|---|
| `fixtures/codex/phone-turn-stream-0.153.4.json` | app bundle, via `CodeConnectKit/Sources/CodeConnectKit/Fixtures.swift` | The `ServerMessage` frames a subscribed phone is actually sent for a Codex turn, replayed in seq order. |
| `fixtures/codex/refusal-sentences.json` | app bundle, via `CodeConnectKit/Sources/CodeConnectKit/CodexRefusals.swift` | Every sentence the daemon can send when a Stop or a compose did not happen, with what the phone may conclude from each. `Rejected` carries a bare reason and no code, so the classifier matches on the sentence — and the file is what keeps that match honest. |
| `fixtures/codex/minor-19-wire.json` | **test bundle only** | That the three fields minor 19 adds decode whole, against bytes the daemon emitted. |

The rule is per-file and worth stating narrowly: those three are emitted, not written.
The remaining Codex render states in the catalogue are constructed by the app's own
fixture layer.

### Render scenarios

26 scenarios named `codex-*` in `CodeConnectRenderHarness/RenderCatalog.swift`, covering
the card families (command, two options, a wide file change, the ceiling, the minimal
case), every resolution the wire can carry (accepted, declined, answered at the Mac,
cleared by a turn abort or completion, retired, timed out, written-outcome-unknown),
each Stop state (offered, aborted, link down, refused late, indeterminate), each compose
outcome (started, steered, duplicate, rejected, indeterminate), the replayed turn
stream, and two older-daemon states that prove the controls hide rather than fail.

## The session timeline

`TimelineBuilder` (`CodeConnectKit/Sources/CodeConnectKit/Timeline.swift`) turns the event log into rows, a pure
function of the events:

* an agent reply is drawn without the blank lines Claude puts around a text block
  (`Event.agentText`); a block that is only blank lines draws no row;
* between the blocks of a reply (`Prose`: words, headings, lists, code, tables) stand 12
  points, and 20 above a heading; the blank lines written around a block add nothing, and two
  paragraphs keep the blank line between them;
* a session's own start (its first start, in a history that begins at seq 1, with
  only link, error and notification events before it; the daemon numbers each run
  from 1 with no gaps), and the link attaching before it was ever down, draw no row;
  a later start, one after any other event, a start at the top of a window
  whose older events are not loaded, a link going down, and its coming back after
  that, do. None of them counts as activity. A start says what Claude
  Code reports started it, with its model: "Run started", "Run resumed" or
  "Conversation compacted"; one from `/clear` draws no row, as "Conversation
  cleared." already says it (for `/clear` with or without a name, and for `/new` and
  `/reset`, which Claude Code records as `/clear`). In a session started from an app,
  whose agent host files a start at every turn, one that says nothing of why it started
  draws none, a clear's "Conversation cleared." and a compaction's "Conversation compacted"
  are ccd's own notices, and an effort set from the app is drawn in the effort menu's words
  ("Effort set to Extra high"); a Codex start
  never says, and draws "Run started";
* a turn's end stays in the timeline for the fleet's status and preview, but draws no
  "Turn complete" row when the screen already shows the turn ended: on Claude's reply,
  on "Stopped" (an Esc, a Stop, a refused or denied call; for every agent, a turn its end says the person
  stopped draws that one row and never "Turn complete"), and at a command's own end (`/clear`, `/compact`, `/effort low`). A command an app sends
  draws as a command row, and the run reads Running until the command's own turn ends;
  a `/clear` draws only "Conversation cleared.";
* a Codex plan in Plan mode (ccd's `codex_plan` fact, its payload Codex's `plan` item) is
  drawn as the agent's reply, where it happened; a plan with no visible text draws no row;
* Claude's `AskUserQuestion` is one entry, its card: the call's own tool row is not
  drawn, as the card states the question and how it ended. Every other tool keeps its
  row beside its card.

## Claude's approvals

A Claude approval is answered only through the agent host of the run that asked,
never by typing into the prompt on screen, which can be another agent's.
The card is answerable only from a daemon that advertises `hook_only_approvals`
(protocol minor 22, `DaemonProfile.answersApprovalsByHook`) and only while its
`question_hold` is `held` (`DecisionCard.answerSurface`); the send path refuses
the same cases (`AppModel.decisionMismatch`). Otherwise the card is read-only and
says why (`DecisionCard.claudeUnanswerableReason`): the Mac's CodeConnect is too
old, the link to it is down, or the phone can no longer answer it.

On the session screen the oldest waiting call that Allow and Deny answer (`ApprovalDockRule.dockable`) is answered in the
reply box's place, as on the Mac (`Views/ApprovalDock.swift`): what Claude asks, the whole call, and **Deny** and **Allow**,
with **Allow for This Session** across the width above them where the card offers it (under the rule it grants), and
"N more waiting" on its heading while others queue behind it. Allow and Allow for This Session are offered only for a
call of at most 400 characters and 6 lines that fits its room (`ApprovalDockRule.offersAllow`, the read gate: the call
was on screen before an answer that says yes); a longer one says **Review**, which opens the decision card. A file change
(an Edit, a Write, a Codex file change: `ApprovalCard.isFileChange`) always says **Review**, with no Allow for This
Session, in the dock and on the conversation's card: its call is a path or a count of files, and the decision card shows
the change. The conversation holds a line
"Waiting for you below" for each such call and one quiet line for each answered one (`DecisionCard.record`); a question,
a message step, an ask to start sessions and a Codex card that names its own options keep their own cards.

A held card offers **Allow**, **Deny** and **Deny with a reason**. Deny with a
reason is one answer, `{"type":"text","text":…}`, which the daemon returns to the
agent that asked as its denial. A run has no dialog at the Mac: the daemon marks a
card whose request suggests an allow rule
(`allow_for_session`, protocol minor 36), and the phone then offers **Allow for This
Session** beside Allow and Deny, under a one-line caption naming the rule it would
grant as Claude writes it (e.g. `Bash(touch m1.txt)`) — the rule can be broader than
the one command on the card, so a person reads what they grant before granting it.
Its answer is `option_id: "acceptForSession"`, which gives Claude that rule for this
session only.

The agent host says when an answer reached Claude, so the answer is recorded as
applied.

`CodeConnectTests/HookOnlyApprovalTests.swift` reads `minor-22-wire.json`, which
an earlier ccd's test emitted (frozen, never regenerated).

## Claude's questions

Claude Code asks every `AskUserQuestion` through a `PermissionRequest`, so the
question arrives as an approval card — and an Allow on it typed keys that picked
options nobody chose. This build never offers Allow or an option on such a card,
under any daemon (`DecisionCard.answerSurface`), and refuses to send either on
the send path as well (`AppModel.decisionMismatch`).

**Protocol minor 21 answers it as a question.** A daemon at minor 21 that
advertises `question_card` (`DaemonProfile.answersQuestions`) gets
`Views/QuestionCardView.swift` instead of the approval layout, for any
`AskUserQuestion` card whose questions reproduce the hashed text (anything less
falls back to the approval layout, read-only):

* the sheet is titled "Question" (or "4 questions") and the card names the run
  (`RunLabel.inline`), with a HIGH card's risk tag;
* one step per question — header chip, question, options — then a **Review** step
  listing every answer; with one question, Submit sits on the question itself;
* single choice: radio rows plus **Other**, which opens a text field; several
  choices: checkboxes plus Other, sent in the order they were tapped; a question
  whose options carry a `preview` draws the chosen option's preview in a
  monospace block under it and offers **Notes** — no other question does — and,
  as the Mac's preview layout has no "Type something", no Other;
* **Submit** (live only when every question has an answer, which a neutral line under
  the buttons says; it keeps its place once met, so the bar does not move) and **Decline** (the
  main conversation's turn stops, as Escape at the Mac does; a background agent's
  question is denied).

The answer is option **indices**, never labels: `{"type":"answers","answers":
[{"selected":[…],"other"?,"notes"?}, …]}` or `{"type":"decline"}`
(`AnswerDecision`, `CodeConnectKit/Sources/CodeConnectKit/QuestionCard.swift`). The daemon builds Claude's answer
from the question it stored and returns it through the run's agent host; nothing
is typed.

Whether the phone may answer is the card's `question_hold` (`ApprovalItem.questionHold`).
Only `held` is answerable. Every other state shows the questions read-only and says
why (`QuestionCardStatus`): *Answer at the Mac* (the hold is missing or unknown),
*too old* (no `question_card`), *Answered* with what was sent from a paired device
(Claude ran with exactly those answers; the kind of device that sent them is named
when the record says, which one is not recorded, and the same answers chosen at the
Mac would read the same), *Answered at the Mac*,
*Declined* (a decline from a phone recorded as taken: an older Mac records it so,
and so does a current Mac for a session started from an app, whose agent host
confirms it), *Unconfirmed*, and
*Closed* when the question left the Mac (Escape, the session or turn ending)
without anyone being seen to answer it. Neither age nor a newer prompt closes a
question card.

On the timeline a question is a `QuestionRow` (`Views/TimelineRows.swift`), not an
approval row: "Question" (or "4 questions") and the first question's words in prose,
two lines at most, and the same status as the card (`QuestionCardStatus.recorded`):
**Answer** while the phone can answer it, otherwise the status's own words — *Answer at
the Mac*, *Closed*, an answer from the phone as what was chosen —
with **View**, and once it has ended how long ago. It carries no risk tag unless the class
is HIGH.

| Fixture | Where it runs | What it pins |
|---|---|---|
| `fixtures/claude/minor-21-wire.json` | test bundle and app bundle (`CodeConnectTests/Resources/`, `CodeConnect/Resources/`, byte-identical copies) | The five minor-21 events an earlier ccd emitted (frozen) — a held card, the phone's answer, a hold ended, a card at the Mac, an answer at the Mac — decoded through the app's types; the phone's encoded answer equals the fixture's `decision` (`QuestionCardTests`). The `-CC_QUESTION` staging replays these events. |

`-CC_QUESTION held|answered|old-mac` stages one session holding the
live 2.1.286 four-question card from the daemon's own events, its words lengthened
to the worst case (`CodeConnectKit/Sources/CodeConnectKit/QuestionFixtures.swift`, DEBUG only); answers resolve
locally as under `-CC_FIXTURE`, so `QuestionCardUITests` drives the phone's half —
every step, Review and Submit — not the daemon's. Seven `question-*` render scenarios
photograph each step, Review, and the card answered on the phone and read-only on a
minor-20 Mac.

## Not built yet

Live Activities are not implemented.
Push notifications ring; an approval opens the Deck and every other kind opens
the fleet. The deep-link routes
(`codeconnect://deck`, `codeconnect://session/<id>`, `…/diff`) can name a
particular target; a notification cannot — its payload carries no identifier at
all, only which *kind* of doorbell rang — so a tapped approval opens the Deck and every other kind opens the fleet — the
kind is the only thing a notification says about itself.

---

# Design system

Dark-only — no light variant and no `@Environment(\.colorScheme)` branching
anywhere. Tokens live in `../CodeConnectKit/Sources/CodeConnectKit/DesignTokens.swift`, in the
shared package; the modifiers that apply them live in `CodeConnect/Views/DesignKit.swift`, and
components in `CodeConnect/Views/DesignSystem/`.

Four principles the rest of this section is downstream of: colour appears only to
carry state, never decoration; separation comes from hairlines and spacing rather
than fills; identifiers, commands, diffs and durations are monospace and prose
never is; and motion is confirmation, not decoration.

**Raw hex appears exactly once**, in the private `Hex` enum in `DesignTokens.swift`, apart
from the three logo-band colours in `CodeConnect/Views/DesignSystem/CCMark.swift`. Every colour
elsewhere is a semantic token. If you type a hex value or `.blue` outside those two files, it
is a bug.

## Force-dark

Three layers, all required:

| Layer | Mechanism |
|---|---|
| UIKit (keyboard, camera preview, alerts, selection menus) | `UIUserInterfaceStyle = Dark` in `Support/Info.plist` |
| SwiftUI | `.ccAppearance()` on `RootView` in `CodeConnectApp.swift` |
| Tokens | absolute `Color(.sRGB, …)` values — never a `UIColor` dynamic provider, never `Color(.systemBackground)` |

## Tokens

```
CC.color   bg surface surfaceRaised surfaceOverlay
           border borderStrong borderFocus
           accent accentPressed onAccent
           success info warning danger
           muted(_ tone:)                       // 12% semantic wash
           successMuted dangerMuted             // diff row tints, 12%
           successWord dangerWord               // diff word tints, 22%
           syntaxKeyword syntaxString syntaxComment   // three roles, only three

CC.text    primary secondary tertiary disabled onAccent

CC.space   xxs 4 · xs 8 · sm 12 · md 16 · lg 20 · xl 24 · xxl 32 · xxxl 48
CC.radius  sm 6 · md 8 · lg 12 · xl 16 · pill
CC.stroke  hairline 1 · emphasis 1.5 · focus 2
CC.size    hitTarget 44 · controlSm 36 · controlMd 44 · controlLg 52
           rowMin 64 · rowRoomy 76 · factRow 48 · badge 20 · icon 16
           chip 32 · chipMaxScale 1.75
           dot 8 · dotSm 6 · dotMaxScale 1.75
           glyph 28 · glyphSm 24 · emptyGlyph 32 · emptyGlyphCircle 64 · …
CC.opacity muted .12 · press .08 · disabled .45 · pulse .45

CC.duration micro .12 · small .18 · medium .22 · exit .24 · draw .30
            toast 1.4 · reduced .12
CC.motion   micro small medium exit physical draw reduced standard linear(_:)

CC.type    display title headline rowTitle body callout footnote
           reading readingHeading readingMono
           micro badgeLabel fieldLabel mono monoSmall
```

**Type is applied with `.ccType(_:)`**, never `.font(...)`. The modifier scales
size, tracking *and* leading together against Dynamic Type, so the scale keeps
its proportions from `xSmall` to `AX5`. `display` and `title` stop growing at
`.accessibility1`; everything carrying information is uncapped, including an
empty state's title, which is its screen's whole instruction. Mono tokens use
`monospacedDigit()` so ticking ages do not reflow the row.

**The conversation reads at one size.** `reading` (13.5, uncapped, on the Body
ramp) sets Claude's reply and every row's own words: what you said, a notice, an
approval's or a question's title. `readingMono` (12.5) sets the commands beside
them, so they read at the same size. A row's glyph is 12 and sits on the first line
with `.ccMark(beside: CC.type.reading)`. Metadata (`YOU`, times, durations) stays
smaller.

**Tool calls have their own lines** (`ToolCalls.swift`, from the Kit's `ToolLine`
and `ConversationRows`, in `ToolCallTokens`' colours): a call is one 44-point
control (verb, target and cost; two lines at the accessibility sizes), a run of
calls folds into one group row with its sentence, and an open group lists its
latest five under a "Show all" row. A call opens in place to the Kit's `ToolDetail`
(`ToolCallDetail.swift`, built once when it opens): the diff with new line numbers,
the lines it created, the command and its output, what was read, the matches, the
results, the request and result, a subagent's answer, a plan's steps or the error;
then its footer and "Raw input ›" last. Code lines fade at the end instead of
wrapping, and past 40 lines "Show N more lines ›" opens them all in a full-screen
sheet that scrolls both ways (`session.detail.*` ids); "Raw input ›" draws the
input the same way, its first 40 lines, then the same control. A call that has
only just begun fades in over 120 ms. `ToolCallBoardScreen` draws the approved
boards from `ToolCallBoards` for the render catalogue
(`CC_TOOL_BOARD=<lines|opened|groups|sheet|settled|live>-<dark|light>`, `CC_TOOL_BOARD_PAGE=<n>`).

`.ccType` deliberately does **not** set colour — components apply the
documented colour explicitly, so a call site's own `.foregroundStyle` is never
in a precedence fight with the type token.

**A face is a property of the token, not a modifier on the view.**
`CCTextStyle.monospaced()` returns the style at the monospaced design with
tabular figures and no tracking — for the one shape the scale has no token for, a
number that is the *headline* (`CCStatStrip`'s value at `title`, where `mono` 14
and `monoSmall` 12 both render smaller than the 11pt label above them).
`.ccType(CC.type.title).monospaced()` is what shipped and it does nothing:
`.ccType` sets `.font(…)` inside its own body, closer to the `Text` than the
outer transform, so the environment change is discarded before it is read.
`THIS PASS`'s `26s` measured two advances **inside one number** — 17.67 then
19.33 — while `waiting 1m03s` two screens earlier was set in SF Mono. It also
left the leading wrong, because `.ccType` derives that from the style's own face,
and the dead modifier left the style proportional.

**Words are set in Inter, code in Menlo.** Inter is Inter 4.1's variable file
(`Resources/Fonts/InterVariable.ttf`, the bytes the Mac ships, OFL text in
`Resources/Inter-OFL.txt`), registered by `UIAppFonts` and named by its instances
`InterVariable`, `InterVariable-Medium` and `InterVariable-SemiBold`, with its
italic file (`InterVariable-Italic.ttf`) beside it so a reply's markdown italic
and bold italic find a slanted instance instead of being set upright; Menlo is a
system face, `Menlo-Regular` and, for a heavier run of code (it has no semibold),
`Menlo-Bold`. `CCTextStyle.faceName` (`DesignKit.swift`) is the one mapping:
`.ccType` and `CCProse` set `Font.custom(face, fixedSize:)` at the size their own
`@ScaledMetric` has already scaled and capped, and measure leading and cap height
from the same face. The diff grid draws `Menlo-Regular` at its pinch-set size and
counts its columns in Menlo's advance. `FontFacesTests` holds each face to its
weight on the device. A bar title is drawn by the app (`ccNavigationTitle`):
iOS sets a `.navigationTitle` in its own face. What iOS draws itself keeps the
system face: the system menus, switches and the SF Symbols beside text.

**Three 11pt roles, not one token doing seven jobs.** `micro` shipped carrying
section headers, row statuses, badge labels, card statuses, chips, field labels
and capability pills, in four colours — so `BLOCKED`, `MEDIUM` and
`HELD FOR YOU` measured as the same 11pt uppercase `#828282` on one screen and
the reader's parser had nothing to grip. Each role now has one token and one
colour rule:

| Token | Job | Colour |
|---|---|---|
| `micro` 11/14 +0.06em | **section labels only** — the word that names a group of rows | `textTertiary`, always |
| `badgeLabel` 11/14 **semibold** +0.04em | badge and chip labels, count chips, a `CCBanner`'s classification, a gap marker's pill | its variant's tint, set by the component |
| `fieldLabel` 11/14 +0.02em | the label that *names a value* — a form field, a stat column, a numbered step | `textSecondary`, dimming to `textTertiary` once the thing it labels is done |

**`CCTone`** (`neutral · success · info · warning · danger`) is the semantic
axis. Domain enums map onto it in `CCDomain.swift` and nowhere else:
`FleetStatus.ccTone` / `.ccDotColor` / `.ccDotPulses`,
`LinkHealth.Level.ccTone`, `CapabilityBadge.ccTone`.

**Motion honours Reduce Motion.** Use `.ccAnimation(_:value:)` rather than
`.animation(_:value:)` — it collapses every motion class to a 120ms cross-fade,
and `.ccScaleEffect` / `.ccPressScale` become no-ops. Haptics are unaffected: a
haptic is not motion, and removing it removes information.

**Haptics** are the closed set in `CCHaptic`: `rowPress` (silent),
`openHeavy`, `light`, `decision`, `success`, `warning`, `failure`. There are
no others.

## Components

| Component | API sketch |
|---|---|
| `CCButton` | `CCButton("Allow", icon:, variant: .primary/.secondary/.ghost/.destructive, size: .sm/.md/.lg, fullWidth:, isLoading:, disabledReason:) { }` |
| `CCCard` | `CCCard { }` · `CCCard(header:content:)` · `CCCard(header:content:footer:)` — `padding:`, `contentColumn:`, `radius:`, `border:`. Its default puts content on the 52pt column; `contentColumn: false` gives a **centred** card four even edges |
| `CCRow` | `CCRow(title, titleStyle:, subtitle:, meta:, titleTruncation:, subtitleLineLimit:, showsChevron:, separator:, density:, isDimmed:, disabledReason:, accessibilityLabelText:, action:) { leading } trailing: { } meta: { }` — 64pt min, full-row target. **`meta` spans the whole row**, under the trailing accessory rather than beside it |
| `CCFactRow` | `CCFactRow(label, value:, labelStyle: .prose/.identifier/.key, tone:, isUnmeasured:, age:, separator:)` · `CCFactRow(label) { value }` · `CCFactRow(label, detail: { })` — 48pt. Lands its own text on the 52pt column; no call site adds anything |
| `CCBadge` | `CCBadge(text, icon:, tone:, count:, isSelected:, action:)` · `CCBadge(status:count:)` · `CCBadge(capability:)` — **one construction**, and no `style:` to pick another: tint@12 fill, tint@40 border, full-strength label, radius 6. A badge is **20pt**; the same construction **with an `action`** is a control and is `CC.size.chip` 32 with a wider inset, because a chip is a thing you press. `danger` takes a 1.5pt edge; nothing takes a saturated fill |
| `CCTag` | `CCTag(text, accessibilityText:)` · `CCTag(agent:)` — which agent a session is (`Claude Code`, `Codex`, or an unsupported agent's own word), on an ended fleet row; a run in a project card is titled with the same word instead. No fill, 1pt `borderStrong`, 9pt semibold uppercase `textTertiary`, **15pt** tall, radius 4; wraps at accessibility sizes like `CCBadge` |
| `CCRiskTag` | `CCRiskTag(risk)` — `CCTag`'s construction for risk, **without colour**: HIGH is a solid `text` chip with a bold `onAccent` label, MEDIUM an outline with a `textSecondary` label, LOW draws nothing. VoiceOver: `Risk HIGH` |
| `CCCountChip` | `CCCountChip(3)` — the same construction with a number in it. Used by `CCSectionHeader`; never hand-rolled |
| `CCStatusDot` | `CCStatusDot(color:size:isHollow:pulses:)` · `CCStatusDot(tone:…)` · `CCStatusDot(status:size:isCached:)` — scales with Dynamic Type to `CC.size.dotMaxScale` (8 → 14 at AX5) |
| `CCMachineLabel` | `CCMachineLabel(name:level:word:lineLimit:)` — a computer and whether it answers: a dot, the name, and a word only while the link is not live: `Stale`, `Connecting`, `Offline` or `Blocked`, and for a refused link its cause's own word, `Different version` or `Pair again`. The home screen's project cards wrap it. The dot and the level's word are `LinkHealth.Level.machineMark`; `word` takes the link's own, `LinkHealth.machineWord`, where the caller has the link |
| `CCField` | `CCField(label:text:placeholder:hint:error:axis:lineLimit:isSecure:keyboardType:…:isMono:labelOnContentColumn:onSubmit:)` — 52pt. `label` is **optional**: an empty string still reserves ~22pt of its line, `nil` draws no row. The label steps out to the content column unless `labelOnContentColumn: false`, for a document with no gutter (the question sheet), where it sits on the field's edge |
| `CCSectionHeader` | `CCSectionHeader("Blocked", count:, dotColor:, dotPulses:, note:, noteAction:, actionTitle:, action:)` — **place it flush**: it puts its own label on the 52pt column and takes no column parameter. The dot hangs itself into the 32pt gutter, takes no layout width, and stays centred on that axis as it scales |
| `CCEmptyState` | `CCEmptyState(glyph:title:message:tone:actionTitle:action:actionDisabledReason:secondaryActionTitle:secondaryAction:)` — the primary action is `.primary`, because an empty state has exactly one action worth taking, and `actionDisabledReason:` *draws* why the only way out is shut |
| `CCScreenMark` | `CCScreenMark(glyph:tone:)` — a 32pt glyph in a 64pt bordered circle. **A component, not a modifier, because the Dynamic Type ramp is welded to the token**: `ccGlyphContainer`'s free `relativeTo:` let two marks meaning "here is the thing this screen is about" ride `.title2` and `.largeTitle`, which measured 150.33 against 108.67 at AX5 and 0.00 apart at the default `L`. Use it for any such mark |
| `CCSheetChrome` | `CCSheetChrome("Decision", subtitle:, onClose:) { content }` (+ `trailing:` slot); pairs with `CCActionBar`. The **subtitle** resolves backtick markup, so a sheet's anchor sets its path in mono; the **title** is verbatim and bounded to two lines, because it carries a project name — arbitrary text from a filesystem, which a markup renderer would eat |
| `CCActionPair` | `CCActionPair { deny } allow: { allow }` — **40 : 60, 12pt gap**, and no ratio parameter. A `Layout`, not a measurement: exact on the first frame, no `@State`, no `PreferenceKey`. Stacks at accessibility sizes |
| `CCMonoBlock` | `CCMonoBlock(text, lineLimit:, tone:, showsCopy:, wraps:, truncation:, isSmall:)` — **wraps at the measured column with a `↳`; never fades, never ellipsises, never runs under the copy button.** `lineLimit` collapses with a `SHOW ALL n LINES` disclosure rather than truncating. `wraps:` soft-wraps prose-shaped output and marks only the breaks that cut a token. `truncation:` is `CCMonoTruncation.head`/`.middle` and is for **unbounded identifiers only** — there is no `.tail`, because tail truncation cuts a command's arguments. `CCMonoBlock(inline:truncation:lines:)` is the same run with **no container**: no raised surface, no copy button, no extra height, for the three places a command appears inside something else |
| `CCGapMarker` | `CCGapMarker(label:actionLabel:action:)` — inline, at its position in time |
| `CCBanner` / `CCBannerSlot` | `CCBannerSlot([CCBannerItem(.rejected, title:…), …])` renders **exactly one**, by the ladder `rejected > offline > stale > cached > gap > truncated` |
| `CCHunkHeader` | `CCHunkHeader(header:fontSize:actions: CCHunkActions(comment:copyHunk:copyPath:))` — the kit draws the glyph, owns the menu and **is** the 44pt target. Pass actions as values, not a built control; the `menu:` closure form is legacy and cannot carry the gesture |
| Primitives | `CCHairline`, `CCIcon`, `CCProse`, `CCProgressRing` (the only spinner), `CCAdaptiveStack`, `CCAdaptiveSpacer`, `CCPasteboard`, `CCMeasured`, `CCInlineCode`, `.ccSurface`, `.ccHitTarget`, `.ccDisabled`, `.ccFocusRing`, `.ccGlyphContainer`, `.ccColumnInset` |

### Global chrome

Three modifiers live in `DesignKit.swift` beside `.ccAppearance()`, because they
are the app's chrome and not any screen's business:

| Modifier | What it does |
|---|---|
| `.ccAppearance()` | dark, tint, window background. Once, at the root |
| `.ccNavigationChrome()` | **both** halves of the flat bar: an opaque `bg` toolbar background *and* `scrollEdgeEffectStyle(.hard, for: .top)`. iOS 26 draws the scroll-edge blur independently of the toolbar background, so the colour alone leaves a lighter slab at the top of a black screen and the hard edge alone leaves the bar translucent. They are welded into one modifier because every screen that took one and not the other shipped a different wrong bar |
| `.ccPlainToolbarItem()` | on each `ToolbarItem`: hides iOS 26's shared Liquid Glass capsule, leaving the item's self-drawn 36pt circle. A bare `ToolbarItem` is a bug |

### A glyph and its container scale together

`.ccGlyphContainer(diameter:radius:level:border:relativeTo:)` is the one
implementation of "a circle around a symbol". `CCIcon` scales with Dynamic Type
and a `.frame(width: 28)` does not, so at `accessibility-extra-large` the sheet's
close cross measured 34pt inside its 28pt ring. Pass the **same** `relativeTo`
the glyph was built with. Used by `CCSheetChrome`, `CCMonoBlock`, `CCEmptyState`,
`CCStepRow`, and the three screens with a bordered-circle toolbar button.

### The drawn control and the finger are two different objects

**44pt of target, whatever the drawn chrome measures — and the 44 is always
real layout, never a `contentShape` reaching outside a frame.** An expanded
content shape is *reported* to the accessibility tree without being hit-tested:
it measures as a pass and fails under a thumb.

A `CCBadge` that carries an `action` is
not a badge: file chips and toggles are `CC.size.chip`
32, not the label's 20, so a row of things to press stops reading as a strip of
captions.

### A separator has one inset, and it is none

`CCHairline` runs the full width of whatever contains it. Two insets shipped —
full card width on Fleet and Link Health, left-inset 16 with a flush right edge
in Settings — which measured as one asymmetric, unique rule. If you want a
narrower rule, inset the container. `CCHairline(leadingInset:)` and
`CCRow(separatorInset:)` are **gone**, along with `CCBadge(style:)` and
`CCCard(level:)`: all four survived a release as ignored arguments so the screens
could drop them in their own commit, and every call site now has.

### Two left edges, and the kit owns both

`CCColumn` is where the two vertical edges are written down, measured from a
**card's own** leading edge: `gutter` 16 (32 on screen — dots, glyphs and index
badges, and **nothing written**) and `content` 36 (52 on screen — every text run
there is). `gap` is the 20 between them, which is what a component adds to step
from one to the other. `markCentre` 20 (36 on screen) is the one axis every mark
is centred on — fleet and session dots, a card's status dot, the timeline's glyphs
(`ccGutterMark()`) and the YOU bar — so marks of different widths share a line.

**One row leaves the gutter empty on purpose:** a Fleet row with no dot — a
blocked or failed run — drops the column and starts its title at the card's own
content edge (32 on screen) instead of holding an 8pt gutter nothing is drawn
in.

**A section-header label is text**, so it starts on 52 like everything else, and
`CCSectionHeader` now places its own label there. It
takes no column parameter, and **a call site must place it flush** — no leading
inset, no `.padding(.horizontal, CC.space.md)`. It owns 36 on the leading edge
and `CC.space.md` on the trailing one, which is what lands a header's note on 370
rather than 386. Eleven headers measured off the column before this — ten at
x=32.00 and one at x=16.00, against the 52.00 every row they named was already
holding — across three different ways of being wrong.

Two containers therefore both know a number, which is exactly how a label ends up
on 72. `CCCard` publishes its own inset with `.ccColumnInset(_:)` and
`CCSectionHeader` / `CCFactRow` ask `CCColumn.step(from:)` for the **remainder**:
free-standing they add the whole 36, inside a card's header slot they add nothing,
and neither call site is told which case it is in. The gallery walked into the
72pt collision the day the column moved — that is the argument for the component
owning the number, not against it.

### The column governs text, not chrome

A **nested surface** — a `CCMonoBlock`, a tinted band, an alarm panel — keeps its
*text* on the content column and hangs its own border 12pt left into the gutter
to do so: **block text at 52, block border at 40**. Monospace is never set hard
against a border, and a container never pushes what is inside it onto a third
text edge. A border is not a mark and not a text run; it is free to sit where the
type requires.

`CCColumn.hang(from:)` is the one implementation, and `CCMonoBlock` is the one
caller. Three cases, and the component is told which it is in rather than the
call site being asked: inside a container that declares its column (`CCCard`,
`CCStepRow`, `CCFactRow`'s detail slot) it hangs the 12 its
own padding will add; free-standing on a page it finds the content column itself,
exactly as `CCSectionHeader` does, and hangs back from there; and inside a
**centred** container — `CCEmptyState`, `CCCard(contentColumn: false)`, both of
which declare themselves with `.ccCentredContent()` — nothing moves, because
there is no gutter and a 12pt step on one side of a centred 280pt block is a 6pt
error in the middle of it.

Measured at AX5 before the rule existed: every string on the card at 32.00 and
the command at **44.00** — one leftover text edge. In a card it was 64.00
against 52.00.

`CCBanner` lands on the same two edges by the same construction as a row: the
glyph takes the 8pt gutter slot and bleeds symmetrically, the words start on 52.
It measured glyph ink at 30.33 and text at 62.33, agreeing with neither of the
cards it usually sits between.

`CCRow`, `CCStepRow` and `CCFactRow` land on both by themselves. A row's leading
slot reserves `CC.size.dot` and lets a wider mark **bleed symmetrically** about
the gutter axis, so the title is on 52 whether the row is led by a dot, a glyph
or an index badge — before this, a dot row put its title on 52.00 and a `CCIcon`
row put its title on 65.33 inside one Settings card. `CCCard`'s default padding
lands its content on 52 as well, so a paragraph in a card starts where the title
of a row in the card beside it does — pass `contentColumn: false` only for a card
whose content is *centred*, where a 20pt step on one side is a 10pt error in the
middle. Nothing outside the kit should be adding a number to reach a column; two
screens carried a private 20pt constant at every call site, and that is what this
replaced.

### Identifiers are monospace, in prose too

Backticks are **markup**, and markup never renders. `CCProse(_:style:color:)`
draws a `CCTextStyle` exactly as `.ccType` does — same scaled size, tracking and
leading — except that a backtick-delimited span is set at the monospaced design
and the backticks are consumed. Colour is inherited, never changed: the rule
being enforced is "identifiers are monospace", and repainting the span would
invent a second rule that fights every toned surface a message can land on. An
**odd** number of backticks is not markup and renders literally, so a lone
backtick in a value is never silently eaten.

`CCSheetChrome`'s title and subtitle, `CCButton`'s label, `CCBanner`'s message,
`CCEmptyState`'s message, `CCField`'s hint and error, `ccDisabled`'s reason and
the gallery's own captions all resolve it. Strings that already carry backticks
— the comment sheet's ``In `…/Sender.swift` lines 12–28``, `codeconnect pair`, `cc
token` — became correct without their call sites being touched.

### A value nobody measured

`CCMeasured` is the only implementation of that rule, and both components that
print a value ask it. An unmeasured value renders `CCMeasured.mark` (`—`, never
`0` — `0` is a measurement) in `textDisabled`, and **unmeasured outranks tone**:
a number nobody took cannot also be news. A value that *is* already the em dash
is recognised without the flag, which is what stops the two components drifting
apart again — `CCStat` had no notion of the state at all and drew `MISSED
DECISIONS`'s `—` at #EDEDED / 16.91:1, indistinguishable from the two real
measurements beside it, while `CCFactRow` eleven rows below drew the identical
state at #525252 / 2.53:1. Prefer `CCStat.unmeasured(_:)`, which sets the mark
and the state together.

### Tall content is capped, not spilled

`.ccScrollCap(_ fraction: CGFloat = 0.45, minimum: CGFloat = 120)` bounds a
block at a fraction of the viewport and scrolls the overflow. Use it on anything
that grows without limit at accessibility sizes — a bar list, a stat column, an
action bar. Rendering a HIGH card at AX5 shows the alternative: the bar
grew until it owned the bottom 45% of the screen and then kept going, and **zero
characters of the command were visible while its Allow was fully armed**.

A `ScrollView` takes every point it is offered, so the cap is a measured height,
not a `maxHeight`: below the cap the block is exactly as tall as its content and
does not scroll at all. Tell it the truth about its container with
`.ccViewport(height:)` where a sheet or card knows its own bounds; otherwise it
asks the key window — and a deck card is not the window, so the decision card's
pinned footer capped itself at 874 × 0.45 = 393.3 and took **56.1% of a 699.33pt
card**.

**Measure it from outside the thing it bounds.** `DeckView` publishes the height,
not `DecisionCardView`: the first attempt measured the card's own scroll view and
fed the number into the environment its own pinned footer lays out in, which
closed the feedback loop `DecisionCardView.probe` describes. Three AX5
`DeckUITests` went from 6s to 177s and failed with `Failed to get matching
snapshots` — the app never once reporting itself idle. The deck's `ZStack` is
sized by the navigation stack and by nothing inside it, so the value cannot chase
what it is bounding.

**Do not cap a command block.** `CCMonoBlock` deliberately does not use this: an
internally-scrolling command would put its bottom marker on screen while most of
the command was not, which is exactly what the decision card's read gate
measures.

### Rules for screen implementers

- **Never** `ProgressView`, `.pickerStyle(.segmented)`, `ContentUnavailableView`,
  `DisclosureGroup`, `.textFieldStyle(.roundedBorder)`, `.background(.bar)`, or
  `.listStyle(.insetGrouped)`. Each has a CC replacement above.
- **Disabling requires a reason.** `.ccDisabled(CCDisabledReason("…"))` *draws*
  the reason in `footnote` `warning` next to the control — it is not only an
  accessibility hint, and the control is never dimmed with `.opacity`.
- **One banner per screen.** Hand `CCBannerSlot` every candidate and let it pick.
- **Status is one dot plus one band word.** Never a pill *and* a rail *and* a
  glyph. `running` renders white, not blue. Hollow dot = from cache.
- Two left edges only: **32pt** (gutter — dots, glyphs and index badges, and
  nothing written) and **52pt** (every text run, section-header labels
  included), and they are `CCColumn.gutter` / `CCColumn.content`. The one
  exception is a dotless Fleet row, whose title starts on 32 (see *Two left
  edges, and the kit owns both*). `CCRow`,
  `CCStepRow`, `CCFactRow`, `CCSectionHeader` and `CCCard`'s own padding land on
  them automatically. **If you are writing a number to reach a column, you are
  about to double it** — place the component flush and let it do this.
- **Identifiers and commands are monospace in prose too.** Write them in
  backticks and the kit's text slots set them in mono and eat the markup; never
  hand-build a mixed run, and never ship a literal grave accent.
- **A control is 44pt.** If a component becomes tappable, its band grows to
  `CC.size.hitTarget` — an expanded `contentShape` is *reported* to the
  accessibility tree without being hit-tested, which measures as a pass and
  fails under a thumb (verified by coordinate tap on `CCHunkHeader`).

## Accessibility verification

Text contrast on the iPhone surfaces, measured with WCAG relative luminance.

| | `bg` #000000 | `surface` #0B0B0C | `surfaceRaised` #1C1C1E | `surfaceOverlay` #1C1C1E |
|---|---|---|---|---|
| `text` #EDEDF0 | 17.97 | 16.84 | 14.56 | 14.56 |
| `textSecondary` #A1A1A6 | 8.16 | 7.65 | 6.61 | 6.61 |
| `textTertiary` #7C7C82 | 5.06 | 4.74 | 4.10 | 4.10 |
| `textDisabled` #545458 | 2.79 | 2.61 | 2.26 | 2.26 |
| `textPlaceholder` #5E5E5E | 3.24 | 3.03 | 2.62 | 2.62 |

- The iPhone’s tertiary text clears 4.5:1 on the window and tab bar. On a raised surface or sheet it falls below 4.5:1.
- The Mac and iPhone share the semantic colors. Each platform has its own surfaces and text palette.
- `textDisabled` is intentionally below AA and is exempt under WCAG 1.4.3
  ("inactive user interface component"). Permitted uses only: diff gutter line
  numbers, the cwd breadcrumb, the `·` between a project and its start time, disabled-button
  labels — each of which sits beside a full-contrast explanation.
- `textPlaceholder` is below AA by choice and has one use: the session
  composer's empty-field prompt, which recedes behind the chat. The field's
  accessibility label names it, so VoiceOver does not depend on the prompt.

**Semantic colors.** The lowest contrast on a raised surface is info at 4.63:1. Primary buttons use black on #EDEDF0 (17.97:1) and on #D4D4D4 when pressed (14.17:1).

**Syntax** — measured against every background a diff line can have. The
deciding one is not `bg`, it is the 22% word-diff tint `successWord` #11281D:
keyword #C792EA 8.73 / 6.49, string #C3E88D 15.25 / 11.34, comment #909090
6.58 / 4.89. Comments are deliberately **not** set in `textDisabled`, for the
same reason `textTertiary` was corrected: `textDisabled` is reserved for
genuinely inactive text, and a code comment — at 2.79:1 — is something you have
to read.

**Borders are not AA-rated and do not need to be.** `border` uses 14% white and measures 1.35:1 on `bg`. `borderStrong` #3A3A3C measures 1.85:1. They are *separation*,
never the sole identifier of a control: every CC control is identified by its
label (≥ 4.5:1) and, when focused, by a 2pt `borderFocus` ring at **17.94:1**.
WCAG 1.4.11 and 2.4.11 are met through the label and the focus ring. The one
exception is the session composer: it keeps its lit rim when focused, and the
caret and the keyboard show the focus.

**Dynamic Type** — verified by screenshot at `medium`, `xxxLarge`, and
`AX5` (`accessibility-extra-extra-extra-large`) on iPhone 17 Pro. Nothing clips
and nothing truncates. Six layout switches make that true: `CCRow` moves its
trailing accessory below the text block at accessibility sizes; `CCSheetChrome`
does the same with its two buttons, so the title keeps the sheet's width; `CCBadge` stops being `fixedSize`
horizontally so it wraps instead of starving the row; `CCMonoBlock` moves its
copy button out of the text's line and into a labelled row underneath, giving
the command the block's full width; `CCStatStrip` becomes a vertical stack; and
`CCAdaptiveStack` does the same for button groups, banners and section headers, with
`CCAdaptiveSpacer` as its spacer, which is absent once the stack is vertical.

**Chrome is not content, and at AX5 the diff sheet is the proof.** Measured on an
874pt screen, the code started ~700pt down: the reader opened a diff and could
see six lines of it. Four accommodations, each giving the same information in
less height rather than giving up a fact:

* the stamp's counts become **one wrapping `monoSmall` run** instead of three
  stacked `mono` lines (side by side they clipped to `+2,… −2,… 1 fi…`, which was
  the reason they were stacked);
* the stamp is one line, `+6 −3 · 2 files · 0s ago`, without `git diff HEAD`,
  the same command on every diff this product draws; the *age* is the whole
  point. Where the line does not fit, the age takes the next line;
* the sticky file header drops its `+n −n` (restated on the chip directly above)
  and draws the **basename**, so the band that answers *which file am I in* stops
  head-truncating to `….swift`;
* chip floors stop at `CC.size.chipMaxScale`; a 32pt chip was reserving ~115pt
  for a ~40pt line;
* and the stamp band uses **`ccScrollCap`** instead of a hand-rolled
  `ScrollView` + `.frame(maxHeight:)`, which is exactly the mistake that modifier
  exists to prevent — a `ScrollView` takes every point it is offered, so the band
  claimed 45% of the sheet whether or not it had anything to put there:
  **253.33pt of band around 115pt of content**. Its ceiling is a third rather
  than the usual 45%, because 45% is the figure for a block where the decision is
  made and this one is provenance standing above the thing the reader opened.

Measured on the render harness, `diff-sample` at AX5: the first line of code
moved from **707pt to 574pt** down an 874pt screen, so the grid went from 167pt
to 300pt — 80% more code, nothing dropped.

A sheet's buttons no longer grow with type: they are the session header's 36pt
pills in 44pt targets at every size, the glyph stopping at `xxxLarge` with the
large content viewer past it, where they were ~94pt circles at AX5.

**A command never breaks where the layout engine wants to.** Handed
`git push --force origin main` at AX5, the engine breaks after the `--`, which
reads as a bare `--` separator followed by a file called `force`.
`CCMonoBlock` — block *and* `inline:` form — wraps at the measured column
instead and marks every break with a `↳`, so a break inside a
token is always visible as one.

**Nothing round is a fixed size.** `CCStatusDot`, every badge and chip, and every
glyph container ride `@ScaledMetric`. Dots stop at `CC.size.dotMaxScale` (8 → 14)
so a growing disc cannot burst the 32–40pt gutter column the spine is built on;
chips scale their padding as well as their height, or a two-letter badge renders
as a tall portrait box with a word wedged into it.

**VoiceOver** — every interactive component carries a label, the right traits
(`.isButton`, `.isSelected`, `.isHeader`), and a value where state exists
(`"Busy"` while loading).

## Reviewing the system

`CCGallery` (DEBUG only) renders every component in every state across seven
pages. Open `CodeConnect/Views/DesignSystem/CCGallery.swift` and run any
`#Preview` — `Gallery · AX5 (worst case)` is the one that matters. Pressed
states are live, not mocked.

**Every component under `Views/DesignSystem/` has a page**, and the gallery's own
header says so, which makes it a claim that can fail. The `diff` page exists
for the components whose only other render is a screen needing a real diff —
the diff strip — and `CCSkeleton`, `CCSkeletonRow`, `CCWaitingNotice`,
`CCProgressRing`, `CCScannerFrame` and `CCDisclosure` have their pages too,
because "a control is 44pt" written about a component nobody can photograph is a
claim nobody has checked. `render-screens.sh` photographs all seven at `L` and
AX5.

To drive it on a simulator, launch with `SIMCTL_CHILD_CC_GALLERY_PAGE=buttons`
(or `rows`, `indicators`, `controls`, `feedback`, `diff`) — the app
boots into the gallery whenever `CC_GALLERY_PAGE` is set (DEBUG only,
`CodeConnectApp.swift`), rather than needing the app root edited by hand before
every render. A page is long enough that "scroll to the component"
is not an instruction anyone follows to the end, so
`SIMCTL_CHILD_CC_GALLERY_SECTION=CCFactRow` opens directly on a section — the
string is the section's own heading. Set the type size with
`xcrun simctl ui <dev> content_size accessibility-extra-extra-extra-large`, and
**set it back to `large`, not `medium`.**

`large` is iOS's default — `UICTContentSizeCategoryL`. `medium` is one step
below it and renders about 7% small, and the error does not stop at fonts:
`@ScaledMetric` sizes badges, dots, chips, skeleton bars and glyph containers, so
five independent tokens read 1–4pt short at `medium` and are exact at `large`.
**Eight earlier measurements had to be thrown out because of this**, and one real
defect hid behind it — two glyph circles that measured 2.99pt apart at `medium`, 0.00 at `large`
and **41.66pt at AX5**, because `medium` is not where the two ramps cross.
Measure at `large` and AX5; never "fix" a token to match a `medium` reading.

Note also that a `contentShape` larger than a view's frame is **reported** to the
accessibility tree without being hit-tested: `element.frame` will read a perfect
`44.0` while a coordinate tap inside it does nothing. Verify any touch-target
change by coordinate tap, never by frame measurement.

Reduce Motion has no writable environment key and must be checked in
Settings → Accessibility → Motion.
