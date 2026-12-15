# Release checklist

Cutting a release is what `codeconnect update` installs on other machines,
so the steps below are a contract, not a convention: `codeconnect update`
compares GitHub's **latest published Release tag** against each binary's
built-in version, and every step exists to keep that comparison truthful. A
test (`the_workspace_version_is_parseable` in
`mac/codeconnect/src/update_check.rs`) fails CI if the workspace version
ever stops being a plain `X.Y.Z`.

The iPhone app ships through the App Store, on a track of its own
([The iPhone app](#the-iphone-app)). Within a protocol major, the app
tolerates an older daemon per surface — newer features hide or say what to
update; a protocol-*major* mismatch is refused outright, on both sides, so a
release that changes `PROTOCOL_VERSION` goes live together with the iPhone
app that speaks it.

## The contract

* The tag names the exact commit whose workspace version it matches:
  `vX.Y.Z` tags a commit where `mac/Cargo.toml` says `version = "X.Y.Z"`.
* Publish releases from ever-newer commits, with strictly increasing
  versions. The workflow claims "latest" explicitly at publication
  (`make_latest`), and GitHub defaults new releases to that claim anyway —
  so whatever publishes last is what every checker sees, whoever published
  it. That is exactly why the workflow refuses to publish a version that is
  not strictly newer, twice: once before building and again at the moment
  of publication — and why a release must never be published by hand.
* A published release is never deleted or retagged. Machines have already
  compared against it; rewriting it rewrites their history.
* **Every release's version is strictly above the last published one.**
  Between releases `PROTOCOL_MINOR`, and `PROTOCOL_VERSION` with it, may move
  while the workspace version stands still; the commit that opens the next
  version (step 8) raises the workspace version right after a release, so no
  two published releases share one.
  Between releases the binaries stay tellable-apart anyway: every build
  embeds its git commit — `codeconnect --version` prints
  `codeconnect X.Y.Z (<12-hex commit>)`, `-dirty` when built from an edited
  tree, `(build unknown)` outside a checkout — so two builds that share a
  version number are still tellable apart by the commit they name.
* Plain `X.Y.Z` only — no suffixes. The checker's validator rejects
  anything else outright, so a `v0.3.0-rc1` tag would simply never reach a
  user, and publishing it as "latest" would mask the release before it.

## Steps

Each block starts from the repository root.

1. **Gates.** Everything CI runs, and the whole iPhone UI suite on a Mac.
   CI runs no UI tests: a GitHub runner has no computer for the live classes,
   and the serial ones' measurements hold on a Mac, not on a runner. The
   suite's gate is `ios/scripts/ui-suite-gate.sh <commit>`: in a clean
   checkout of exactly that commit it runs the whole suite on a fresh
   iPhone 17 Pro with no computer given, so the live classes skip: split by
   class across three clones of it at once, then the serial classes alone, and posts the verdict on the commit as its status
   `iphone-ui (this Mac)`: success only when nothing failed and the skipped
   classes are exactly the live ones. Run before the push, it waits for the
   push and then posts. The release's pin job refuses a commit whose status is
   not success. The status is posted only by the script, by the session that
   ran it on this Mac, for a commit on `main` or about to be; never by hand.
   The unit target runs beside the suite's gate, each on its own simulator:
   the suite takes as long as alone and its status comes about nine minutes
   sooner, while both builds load the Mac heavily for their first minutes.
   The live classes run against a computer given by `TEST_RUNNER_CC_HOST` and
   `TEST_RUNNER_CC_TOKEN`, outside the gate:

   ```sh
   (cd mac && cargo fmt --all --check && cargo clippy --workspace --all-targets -- -D warnings && cargo test --workspace)
   (cd ios && xcodebuild test -project CodeConnect.xcodeproj -scheme CodeConnect \
     -destination "platform=iOS Simulator,name=iPhone 17 Pro" \
     -only-testing:CodeConnectTests \
     CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER=)
   ios/scripts/ui-suite-gate.sh "$(git rev-parse HEAD)"
   ```

   CI builds the Mac app (`mac-app`: Debug, and again without the `DEBUG`
   condition) and runs no tests of it, since it has none; build it here as
   Debug, and the release builds it again for Release and checks the `.dmg`
   (step 4):

   ```sh
   xcodebuild -project macos/CodeConnect.xcodeproj -scheme CodeConnect -configuration Debug \
     -destination 'platform=macOS' build
   ```

   CI's hygiene job runs on push; do not tag a commit until it is green there
   too.

2. **Notes, with each merge.** A merge
   that changes what a user sees adds its line to `CHANGELOG.md` under the
   open version's heading (the first such merge after a release writes it,
   `## CodeConnect X.Y.Z, with the iPhone app A.B.C`, from `mac/Cargo.toml`
   and the iPhone project's `MARKETING_VERSION`; the iPhone part only when an
   iPhone build ships with it), and rewrites
   `macos/release-notes.txt`, the notes in the Mac app's update feed, as one plain
   paragraph on everything since the last release. The release's pin job
   refuses notes that are still the last release's.

   **The release's page is the one note written at release time, not with a merge.** The GitHub
   release's body is `docs/releases/vX.Y.Z.md`, written once from the
   release's `CHANGELOG.md` section and merged to `main` before the tag
   (step 3). `CHANGELOG.md` stays the ledger the merges write;
   `macos/release-notes.txt` stays the update feed's paragraph; the page is
   the only text GitHub shows. The draft run writes the page into the draft
   and the publish run promotes it unchanged, so what is published is the file
   at the tagged commit. The pin job refuses a tag with no page, or a page
   whose last line is not this repository's compare link from an older
   version to this tag. The shape, plain words and no
   emoji, as in `docs/releases/v0.19.66.md`:

   * `## Headline` naming the release's main changes, then one intro paragraph.
     A release that follows another the same day links it and says what it
     adds ("This release brings everything from [vX](link), plus ...").
   * `### New in this release` (`### New since vPREVIOUS` after a same-day
     release) and `### Bug fixes`, each item
     `- **Bold title:** one or two sentences. (#PR)`; a release of fixes only
     has just `### Bug fixes`.
   * `### Recent releases`: the previous two or three releases, each a linked
     bold tag over three short lines taken from its page.
   * Last line, `**Full Changelog**: <repository>/compare/vPREVIOUS...vX.Y.Z`.

3. **Choose the commit.** On the hour, the tag goes on `main`'s newest
   commit that every gate of step 1 has passed, the one with the release's
   page (step 2). No other commit is made for the release: the version was
   opened right after the last release (step 8). Read it back from the shipped
   binary; it must be the one you are about to tag:

   ```sh
   (cd mac && cargo build --release --bin codeconnect && ./target/release/codeconnect --version)
   ```

   Both shipped binaries (`codeconnect`, `ccd`) inherit the workspace
   version. The release's pin job refuses a commit whose newest CI run has not
   passed; a tag pushed too early is built by running the Release workflow
   for it once CI is green.

   Every commit pushed to `main` gets a CI run of its own, and none is
   cancelled by a later push (ci.yml's `concurrency`), so the newest green
   commit can always be tagged.

   If `mac/push-relay` changed since the last release
   (`git diff --stat vPREVIOUS HEAD -- mac/push-relay`), deploy the relay from
   this commit first ([`ops/push-relay/README.md`](ops/push-relay/README.md#deploy-and-rollback))
   and confirm its `/readyz` reports this commit's SHA before tagging. A Mac
   ahead of the relay still works — it rings a kind the relay refuses as one
   it accepts — but says less than it should until the relay catches up.

4. **Tag. The push builds and verifies a draft — it never publishes.**

   Pushing the tag starts `.github/workflows/release.yml`, which pins the
   tag to one commit, builds both architectures from that commit — the
   binaries, and the agent host from `mac/cc-agent-host`, each slice run and tested
   (`mac/agent-host/test.sh`) on its own runner under the hardened runtime
   with no entitlements — signs
   and notarizes them, attaches the
   two archives (binaries, and the agent host beside them) to a
   **draft** whose body is the release's page (step 2), downloads those exact
   assets back and re-verifies them with `.github/workflows/release-verify.sh`
   — the check step 5 repeats before publishing — and stops there. A draft is
   visible only to people who can see the repository's drafts, so nothing a
   user can reach has changed yet. Do not create the release yourself: a
   version that is not strictly newer than the current `releases/latest` is
   refused before anything is built, and a tag that already carries a
   published release is refused at the draft step — after signing, but
   before any live release is touched. `codeconnect update` independently
   refuses to install a release older than what is running — the producer
   checks stop a bad release being made, the updater's stops one that
   already exists from being installed.

   The same run builds the Linux archives (`linux-build.yml`: static x86_64
   and aarch64 binaries, and the agent host, built static the same way, run
   and tested on each runner). Job `linux-sign` — the only job given the
   secret `LINUX_RELEASE_SIGNING_KEY` — refuses unless that key's public half
   is `RELEASE_KEY` in the tagged source
   (`mac/codeconnect/src/update_install.rs`), checks each archive against its
   `.sha256`, signs each `.sha256`, and verifies every signature against the
   pinned half before handing the files on. The draft then holds the seven
   macOS assets (the two archives and their checksums, and the app's `.dmg`,
   its checksum and the update feed `appcast.xml`) and twelve Linux ones, each downloaded
   back and checked, and publication requires exactly those nineteen: a Linux
   build that fails stops the release. The key's private half lives only in that secret and the
   owner's offline backup. Losing it means a new key and a new `RELEASE_KEY`,
   and every installed Linux updater refuses releases signed with the new key
   until the installer — one that pins the new key — is run again with
   `--reinstall` (`curl -fsSL https://codeconnect.sh | sh -s -- --reinstall`):
   a plain rerun on an existing install finishes its setup and downloads nothing.

   The same job builds the Mac app (`macos/`) from the pinned commit, with the
   binaries it has just signed and notarized inside it, on GitHub's `xcode-27`
   image with Xcode 27.1 pinned by path — the Xcode the app is built and
   tested with. The app is exported for Developer ID, with the Developer ID
   provisioning profile from the secret `MAC_PROVISIONING_PROFILE` that allows
   the keychain group it shares with the iPhone app, and packed as
   `CodeConnect-X.Y.Z.dmg` with dmgbuild (the drag-to-install window is
   `macos/dmg/settings.py` and the artwork beside it); the .dmg is notarized,
   stapled, and signed for Sparkle
   with the secret `SPARKLE_ED_PRIVATE_KEY`. That signature goes into the
   update feed, `appcast.xml`, which `.github/workflows/appcast.sh` writes
   whole from the release's own values: one item, this release's (older ones
   are not kept), with the notes from `macos/release-notes.txt` and the
   `.dmg`'s versioned URL, and no link but that and the feed's own address.
   `release-verify.sh` writes it again from the pinned source and requires
   the same bytes.
   `.github/workflows/mac-app-verify.sh` checks the `.dmg`
   the way Sparkle and Gatekeeper will — the public key baked into the app must
   verify its signature, Gatekeeper must accept the app as notarized
   Developer ID, every library the app loads must be found inside it, and the
   app must claim the shared keychain group, carry its profile and run —
   once before attaching and again on the bytes downloaded back. The key's
   private half lives only in that secret and the owner's offline backup.
   Installed apps accept only updates signed with it, so losing
   it means their next version is a manual download. After publishing,
   codeconnect.sh copies the release's `appcast.xml`, unchanged, to
   `/mac/appcast.xml` — the address every copy of the app asks — and points
   `/mac` at the release's `.dmg`, in one deploy (codeconnect-web's
   `scripts/release-day.sh`).

   ```sh
   git tag vX.Y.Z && git push origin vX.Y.Z
   gh run watch                                   # ends at "verified draft"
   ```

5. **Publish, as its own deliberate act: the draft is promoted unchanged.**
   Run the same workflow with publishing enabled. Its `promote` job builds,
   signs and notarizes nothing and reads no repository secret. It refuses
   outright if step 4's draft does not exist — a publish run never quietly
   becomes a create-and-publish run. It downloads the draft's nineteen assets
   by id and checks them with the same `release-verify.sh` step 4 ran.
   Every asset is bound to the tag: each checksum is its own file's, the Linux
   ones signed with `RELEASE_KEY`; each Mac binary, in the archives and inside
   the app, is signed by the pinned team's Developer ID with a secure timestamp
   and carries both architectures; CodeConnect's own binaries carry the tag's
   commit in every slice, and the agent host the hardened runtime and no
   entitlements; the Mac archives' binaries are notarized (asked of
   Apple online); every archive holds only regular files and is within the
   size its downloaders accept, and each core archive holds the pinned
   licence; the app carries the tag's version and the project's Sparkle key;
   and the `.dmg` is checked as Sparkle and Gatekeeper will check it. Then, only after rechecking that the draft is still a draft
   holding exactly those assets, that the version is still newer than the
   published latest, and that the tag still names the pinned commit, it flips
   the draft live: the bytes people download are the bytes step 4 built and
   anyone tested. This is the moment `codeconnect update` on every machine can
   see it. `--ref` runs the workflow as it is at the tag; without it, `main`'s
   copy runs, and an older workflow checks an older set of assets.

   ```sh
   gh workflow run release.yml --ref vX.Y.Z -f tag=vX.Y.Z -f publish=true
   gh run watch
   ```

   The first time the signing secrets are exercised, do step 4 alone and
   inspect the draft before running this — what you inspect is what step 5
   publishes, and that is the whole rehearsal procedure. A rehearsal draft
   that should be discarded:
   `gh release delete vX.Y.Z --yes` (the tag itself stays).

   To prove the update on the very files people will get before anyone is
   offered them, publish the verified draft as a **pre-release** first.
   `releases/latest`, the only release `codeconnect update` and the website
   installer read, skips a pre-release, and the Mac app's update feed is the
   site's, unchanged until it is deployed:

   ```sh
   gh api -X PATCH 'repos/{owner}/{repo}/releases/<draft id>' \
     -F draft=false -F prerelease=true -f make_latest=false
   gh api 'repos/{owner}/{repo}/releases/latest' --jq .tag_name   # still the previous version
   ```

   Then move clean machines from the previous release to it, with no
   credential on them (a copy of the website installer whose one release
   lookup names `tags/vX.Y.Z` instead of `latest`). The publish run above
   promotes that pre-release exactly as it would the draft. One that fails is
   deleted with `gh release delete vX.Y.Z --yes`; it was never latest.

6. **Verify the claim on the server, not just locally** — this is what the
   checkers will actually read:

   ```sh
   gh release view vX.Y.Z --json tagName,isDraft,isPrerelease
   gh api 'repos/{owner}/{repo}/releases/latest' --jq .tag_name   # must print vX.Y.Z
   ```

7. **Every computer moves by itself; watch two of them do it.** A computer's
   daemon runs `codeconnect update` once a day and as soon as a newer
   CodeConnect speaks to it, then restarts onto the release once no terminal
   is open and no session is starting; a Mac with CodeConnect.app also gets
   the app from its update feed (Sparkle). Nothing is run by hand. On this
   machine, after the app's Restart:

   ```sh
   codeconnect --version          # prints X.Y.Z
   codeconnect daemon status      # "daemon   pid … · version X.Y.Z · build …"
   ```

   **The release gate on the release after the first one that carries
   self-updating, and on every release since:** one Linux computer and one
   second Mac whose app stays closed, both on the previous release, each with
   a session streaming and a terminal open, are seen to reach X.Y.Z: within
   minutes of this Mac's updated app connecting to them, or within a day on
   their own. Each session is still running after it, with its history
   unbroken, and the terminal held the restart back until it closed. Until
   both are seen, the release is not done.

   A computer on a release from before self-updating moves once by hand,
   with `codeconnect update` (the app, on a Mac with CodeConnect.app), and by
   itself after that. One on 0.18.0 or earlier cannot take 0.19.0 or later
   that way: its updater asks for the archives the earlier releases carried.
   Move it once with the website installer:

   ```sh
   curl -fsSL https://codeconnect.sh | sh -s -- --reinstall
   ```

8. **Open the next version**, right after step 6 shows the release as
   latest: one commit to `main` that raises `mac/Cargo.toml`'s version (and
   its workspace entries in `mac/Cargo.lock`), `MARKETING_VERSION` in
   `macos/CodeConnect.xcodeproj/project.pbxproj` (two settings) and in
   `ios/CodeConnect.xcodeproj/project.pbxproj` (eight), `SandboxRelease.version` in
   `CodeConnectKit/Sources/CodeConnectKit/Sandboxes/Sandboxes.swift` (the release both apps
   install in a sandbox; a Kit test fails when it differs from the workspace version), and sets
   `site/support.md`'s version line to the release just published. The
   changelog and `macos/release-notes.txt` stay as they are: they describe
   the published release until a merge writes the next one's (step 2).

## The iPhone app

* **Xcode Cloud archives `main`** (its workflow lives in App Store Connect).
  `ios/ci_scripts/ci_post_clone.sh` gives each archive the build number
  `CI_BUILD_NUMBER` and leaves `MARKETING_VERSION` alone. Once an App Store
  version is approved its train is closed, and every later archive's upload
  is refused until `MARKETING_VERSION` — eight settings in
  `ios/CodeConnect.xcodeproj/project.pbxproj` — is raised. Step 8 raises it
  right after each release, so `main` is always on a train no approval has
  closed; the version submitted is the archive of the tagged commit.
* **App Review pairs with the demo daemon** (`mac/demo-daemon`, a scripted
  fleet deployed on Render), so it must speak the protocol the submitted app
  speaks: after a change to `PROTOCOL_VERSION`, redeploy it from the commit the
  app was archived from before submitting the app.
