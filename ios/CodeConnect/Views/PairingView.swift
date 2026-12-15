import CodeConnectKit
import SwiftUI
import UIKit

/// Pairing and settings — two screens in one file, split by purpose.
///
/// **Onboarding** is the first thing anyone sees: a full-screen flow with one
/// job. **Settings** is configuration: pairing, transport, unpair. What it
/// deliberately no longer is, is a second Link Health screen — the numbers live
/// in one place and this one links to it, rather than restating connection,
/// transport and capability rows in a second style.
///
/// Both ways in are kept: scanning the QR `codeconnect pair` prints is the fast path and
/// the one that can hand back a device token; typing an address and a `codeconnect token`
/// still works, because a camera that will not focus at 2am must never be the
/// only way to reach your own Mac.
struct PairingView: View {
    var isOnboarding = false

    private enum Entry: String, Identifiable {
        case scan, manual
        var id: Self { self }
    }

    /// The machine paired most recently (`Machines.current`), or the one model
    /// with nothing paired. A pairing goes through `Machines`, which adds a
    /// machine rather than repointing this one.
    @Environment(AppModel.self) private var model
    @Environment(Machines.self) private var machines
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var address = ""
    @State private var token = ""
    @State private var validationError: String?
    @State private var entry: Entry?
    @State private var scanError: String?
    @State private var showSettings = false
    @State private var openMachineID: String?
    @State private var pairingStartedAt: Date?
    @State private var showFolders = false
    @State private var showIntegrations = false

    var body: some View {
        Group {
            if isOnboarding { onboarding } else { settings }
        }
        .sheet(item: $entry) { method in
            switch method {
            case .scan:
                PairingScanSheet(
                    onScan: { payload in
                        entry = nil
                        handle(scanned: payload)
                    },
                    onManualEntry: { entry = .manual })
            case .manual:
                manualSheet
            }
        }
    }

    private var onboarding: some View {
        GeometryReader { viewport in
            ScrollView {
                VStack(spacing: 0) {
                    if machines.isPairing {
                        Spacer(minLength: CC.space.md)
                        pairingProgress.padding(.horizontal, CC.space.lg)
                        Spacer(minLength: CC.space.md)
                    } else {
                        HomeIntroduction(
                            glyph: "home-laptop", title: "Connect your computer",
                            message: "On your Mac, open CodeConnect, then Settings › Computers › Add, and choose iPhone."
                        )
                        .padding(.top, typeSize.isAccessibilitySize ? CC.space.md : viewport.size.height * 0.315)
                        Spacer(minLength: CC.space.md)
                        VStack(spacing: 6) {
                            scanFailure
                            if let error = machines.pairingError {
                                CCBanner("Pairing failed", message: error, tone: .danger)
                            }
                            if !typeSize.isAccessibilitySize { pairingActions }
                        }
                        .padding(.horizontal, CC.space.lg)
                    }
                }
                .padding(.bottom, 17)
                .frame(minHeight: viewport.size.height)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if typeSize.isAccessibilitySize, !machines.isPairing {
                    VStack(spacing: 6) { pairingActions }
                        .padding(.horizontal, CC.space.lg)
                        .padding(.vertical, CC.space.xs)
                }
                HomeTabBar(current: .sessions, dimmed: [.search, .newSession]) { tab in
                    if tab == .settings { showSettings = true }
                }
            }
            .background(CC.color.bg)
        }
        .background(CC.color.bg)
        .sheet(isPresented: $showSettings) { PairingView() }
    }

    @ViewBuilder
    private var pairingActions: some View {
        CCButton("Scan Code", icon: "scan", variant: .primary, size: .lg, fullWidth: true) {
            scanError = nil
            entry = .scan
        }
        .clipShape(Capsule())
        Button {
            CCHaptic.light.fire()
            entry = .manual
        } label: {
            HStack(spacing: CC.space.xs) {
                CCIcon("keyboard", size: 16, weight: .regular)
                Text("Enter Code").ccType(CC.type.headline.weight(.medium))
            }
            .foregroundStyle(CC.text.secondary)
            .frame(maxWidth: .infinity, minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var scanFailure: some View {
        if let scanError {
            CCBanner("Could not read that code", message: scanError, tone: .warning)
        }
    }

    /// The card is replaced in place rather than growing a spinner underneath
    /// it: what is happening is the only thing happening.
    private var pairingProgress: some View {
        VStack(alignment: .leading, spacing: CC.space.md) {
            // A failed exchange is over: a spinner and a running clock beside
            // its reason would say it is still going.
            if let error = machines.pairingError {
                CCBanner("Pairing failed", message: error, tone: .danger)
            } else {
                CCProgressRing(.lg)

                Text(PairingWords.connecting)
                    .ccType(CC.type.headline)
                    .foregroundStyle(CC.text.primary)
                    .fixedSize(horizontal: false, vertical: true)

                Text("The code is spent on this one connection and never stored.")
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.text.tertiary)
                    .fixedSize(horizontal: false, vertical: true)

                Text(Format.age(pairingElapsed))
                    .ccType(CC.type.monoSmall)
                    .foregroundStyle(CC.text.tertiary)
            }

            // `ghost`, which draws its own 1pt edge at rest now, so a recovery
            // control no longer has to be promoted to a louder variant just to
            // be visible. This is the only way out of a pairing exchange that
            // has stalled, and it stands alone in whitespace: borderless it was
            // a bare centred label, indistinguishable from the body copy above
            // it.
            CCButton(
                machines.pairingError == nil ? "Cancel pairing" : "Back", variant: .ghost, size: .md
            ) {
                machines.cancelPairing()
                pairingStartedAt = nil
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { pairingStartedAt = pairingStartedAt ?? Date() }
        .onDisappear { pairingStartedAt = nil }
    }

    private var pairingElapsed: TimeInterval {
        guard let pairingStartedAt else { return 0 }
        return max(0, model.now.timeIntervalSince(pairingStartedAt))
    }

    // MARK: - Manual entry

    /// The keyboard path. It never goes away, on any screen, for any reason.
    @ViewBuilder
    private var manualEntry: some View {
        VStack(alignment: .leading, spacing: CC.rhythm.textSurface) {
            CCCard {
                VStack(alignment: .leading, spacing: CC.space.md) {
                    CCField(
                        label: PairingWords.address,
                        text: $address,
                        placeholder: "Your computer’s address",
                        hint:
                            "Shown with the code on your computer.",
                        keyboardType: .URL,
                        autocapitalization: .never,
                        disableAutocorrection: true,
                        isMono: true)

                    CCField(
                        label: PairingWords.code,
                        text: $token,
                        placeholder: PairingWords.pairingCode,
                        hint: nil,
                        error: validationError,
                        autocapitalization: .characters,
                        disableAutocorrection: true,
                        isMono: true)

                    // A *confirmation*, not a warning: the app is telling you it
                    // read what you typed the way you meant it. It qualifies the
                    // field above it, so it lives with it.
                    if let credential = PairingCredentialInput.classify(token) {
                        HStack(alignment: .firstTextBaseline, spacing: CC.space.xxs + 1) {
                            CCIcon(
                                "check-circle-fill", size: 11, weight: .semibold,
                                relativeTo: .caption
                            )
                            .foregroundStyle(CC.color.success)
                            .ccMark(beside: CC.type.footnote)
                            Text(PairingCredentialInput.describe(credential))
                                .ccType(CC.type.footnote)
                                .foregroundStyle(CC.color.success)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }

            CCButton(
                PairingWords.connect, variant: .primary, size: .lg, fullWidth: true,
                isLoading: machines.isPairing,
                disabledReason: manualEntryBlockedReason
            ) {
                save()
            }
        }
    }

    private var manualEntryBlockedReason: CCDisabledReason? {
        PairingCredentialInput.blockedReason(address: address, code: token).map { CCDisabledReason($0) }
    }

    // MARK: - Settings

    /// Configuration only. The link's *numbers* live on Link Health and are not
    /// restated here — two screens showing the same facts with different styling
    /// was an IA bug, not just a visual one.
    private var settings: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: CC.rhythm.sections) {
                    machinesSection
                    onYourTailscaleSection
                    if !machines.showsFleet {
                        CCButton("New here? Look around with sample data", variant: .ghost, size: .md) {
                            model.startSampleFleet()
                        }
                        .accessibilityIdentifier("pairing-sample-mode")
                    } else {
                        integrationsSection
                        foldersSection
                    }
                    aboutSection
                }
                .padding(.horizontal, CC.space.md)
                .padding(.vertical, CC.space.lg)
            }
            .background(CC.color.bg)
            // On scroll, `bg` fades in over the first 24pt of travel, expressed
            // in the platform's own terms — see `ccNavigationChrome`.
            .ccNavigationChrome()
            .ccNavigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { doneItem }
            // The machine is fixed by its id when its row is tapped, so its
            // screen shows — and removes — that machine, whatever the others do.
            .navigationDestination(item: $openMachineID) { id in
                if let machine = machines.model(for: id) {
                    MachineScreen().environment(machine).ccBackButton(to: "Settings")
                }
            }
            .navigationDestination(isPresented: $showFolders) { FoldersView().ccBackButton(to: "Settings") }
            .navigationDestination(isPresented: $showIntegrations) { IntegrationsView().ccBackButton(to: "Settings") }
        }
    }

    /// The sheet's dismissal. Drawn by us, and — on the platform that offers it
    /// — stripped of the Liquid Glass capsule the toolbar wraps every item in,
    /// which is a second, differently-shaped surface on a screen whose whole
    /// argument is that surfaces differ by a few percent of luminance.
    ///
    /// The availability dance is `ccPlainToolbarItem`'s now, so this screen and
    /// every other toolbar in the app opt out the same way.
    private var doneItem: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) { doneButton }
            .ccPlainToolbarItem()
    }

    private var doneButton: some View {
        Button {
            dismiss()
        } label: {
            Text("Done")
                .ccType(CC.type.callout.weight(.semibold))
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .fixedSize()
                .foregroundStyle(CC.text.primary)
        }
        .buttonStyle(.plain)
        .ccHitTarget(minWidth: CC.size.hitTarget)
    }

    /// Every machine this iPhone keeps, oldest first, and the way to add one. A
    /// machine's link and encryption are on its own screen, behind its row.
    private var machinesSection: some View {
        VStack(alignment: .leading, spacing: CC.rhythm.textSurface) {
            // Flush: the header owns the content column itself. Anything added
            // here is added twice.
            CCSectionHeader("Computers")

            CCCard(padding: 0) {
                VStack(spacing: 0) {
                    // No computer listed (the sample fleet is none: `AppModel.listsAsComputer`), and the row says so.
                    if listedMachines.isEmpty {
                        CCRow(FleetWords.noComputersYet) {
                            CCStatusDot(
                                color: CC.text.tertiary, isHollow: true,
                                accessibilityText: FleetWords.noComputersYet)
                        }
                    }
                    ForEach(listedMachines, id: \.machineID) { machine in
                        machineRow(machine)
                    }
                    // The owner's other computers Tailscale lists that have not joined, each with why.
                    ForEach(machines.unjoinedComputers) { unjoined in
                        unjoinedRow(unjoined)
                    }

                    CCRow(
                        "Add a computer",
                        subtitle: "Scan the code that computer shows.",
                        showsChevron: false,
                        separator: false,
                        action: {
                            scanError = nil
                            entry = .scan
                        }
                    ) {
                        CCIcon("qr-code", size: CC.size.icon, weight: .medium)
                            .foregroundStyle(CC.text.tertiary)
                    }
                }
            }
            scanFailure
        }
    }

    /// The computers his Tailscale account lists that he removed from this iPhone: out of the list of computers, as
    /// he asked, and offered here, beside the way to add one, each added again by one tap, no code. Shown only
    /// while there is one.
    @ViewBuilder
    private var onYourTailscaleSection: some View {
        if !machines.removedComputers.isEmpty {
            VStack(alignment: .leading, spacing: CC.rhythm.textSurface) {
                CCSectionHeader(PeerWords.onYourTailscale)
                CCCard(padding: 0) {
                    VStack(spacing: 0) {
                        ForEach(Array(machines.removedComputers.enumerated()), id: \.element.host) { index, computer in
                            CCRow(
                                computer.name,
                                showsChevron: false,
                                separator: index < machines.removedComputers.count - 1,
                                action: { machines.addAgain(computer) }
                            ) {
                                CCIcon("desktop", size: CC.size.icon, weight: .medium)
                                    .foregroundStyle(CC.text.tertiary)
                            } trailing: {
                                Text(PeerWords.add)
                                    .ccType(CC.type.footnote)
                                    .foregroundStyle(CC.text.secondary)
                                    .fixedSize()
                            }
                            .accessibilityIdentifier("tailnet-add-\(computer.host)")
                        }
                    }
                }
            }
        }
    }

    /// The way to the services sessions use beyond their agents.
    private var integrationsSection: some View {
        CCCard(padding: 0) {
            CCRow("Integrations", separator: false, action: { showIntegrations = true })
        }
    }

    /// The way to the one pane that changes a folder's trust answer after it is
    /// given (decision 168). Behind its own row, so Settings stays a list of
    /// computers and the folders, kept per computer, are grouped there.
    private var foldersSection: some View {
        VStack(alignment: .leading, spacing: CC.rhythm.textSurface) {
            CCSectionHeader("Agents")
            CCCard(padding: 0) {
                CCRow(
                    "Folders",
                    subtitle: "Which folders agents may load scripts, tools and instructions from.",
                    separator: false,
                    action: { showFolders = true })
            }
        }
    }

    /// The machines Settings lists: every paired one and, in a fixture run, the
    /// fixture standing in for one.
    private var listedMachines: [AppModel] {
        machines.models.filter(\.listsAsComputer)
    }

    /// One machine: its link in the app's own words for that level, dimmed while
    /// it is offline.
    /// A computer the owner's tailnet lists that has not joined: its Tailscale name, why, and the one thing to do,
    /// which the row does when tapped.
    private func unjoinedRow(_ unjoined: Machines.UnjoinedComputer) -> some View {
        CCRow(
            unjoined.computer.name,
            subtitle: unjoined.reason,
            showsChevron: false,
            isDimmed: true,
            accessibilityLabelText: "\(unjoined.computer.name), \(unjoined.reason)",
            action: { machines.tryAgain(unjoined) }
        ) {
            CCStatusDot(color: CC.text.tertiary, isHollow: true, pulses: false, accessibilityText: unjoined.reason)
        } trailing: {
            Text(PeerWords.tryAgain)
                .ccType(CC.type.footnote)
                .foregroundStyle(CC.text.secondary)
                .fixedSize()
        }
        .accessibilityIdentifier("unjoined-\(unjoined.computer.host)")
    }

    private func machineRow(_ machine: AppModel) -> some View {
        let health = machine.linkHealth
        let offline = health.level == .offline
        let name = machine.machineName ?? "Not paired"
        return CCRow(
            name,
            subtitle: machine.machineSystem,
            isDimmed: offline,
            accessibilityLabelText: [name, machine.machineSystem, health.word]
                .compactMap { $0 }.joined(separator: ", "),
            action: machine.machineID.map { id in { openMachineID = id } }
        ) {
            CCStatusDot(
                color: health.level.ccTone.color,
                isHollow: offline,
                pulses: health.level == .connecting,
                accessibilityText: health.word)
        } trailing: {
            Text(health.word)
                .ccType(CC.type.footnote)
                .foregroundStyle(CC.text.tertiary)
                .fixedSize()
        }
    }

    /// What protects a connection, in plain words, said only as far as the
    /// daemon has vouched for it. The daemon says whether a paired phone's
    /// connection is private — TLS, its tailnet address or loopback — so that one
    /// answer separates "Tailscale encrypts it" from "not encrypted"; with no
    /// paired answer it claims neither.
    static func transport(
        encrypted: Bool, paired: Bool, capabilities: Capabilities?
    ) -> (value: String, note: String) {
        if encrypted {
            return ("Encrypted", "Your computer encrypts this connection itself.")
        }
        if paired, let capabilities {
            if capabilities.isPrivateTransport {
                return (
                    "Encrypted by Tailscale",
                    "This iPhone reaches your computer inside Tailscale, which encrypts the connection.")
            }
            if capabilities.saysNotPrivate {
                return (
                    "Not encrypted",
                    "Your computer allows unencrypted connections on this network.")
            }
        }
        return ("Unknown", "Private only on a network that encrypts it, such as Tailscale.")
    }

    /// The privacy policy has to be readable from inside the app, not only from
    /// the store page — and these are the same two URLs the listing carries, so
    /// there is exactly one copy of each claim to keep true.
    private var aboutSection: some View {
        VStack(alignment: .leading, spacing: CC.space.sm) {
            CCSectionHeader("About")

            CCButton("Privacy policy", variant: .ghost, size: .md, fullWidth: true) {
                openURL(URL(string: "https://codeconnect.sh/privacy")!)
            }
            CCButton("Support", variant: .ghost, size: .md, fullWidth: true) {
                openURL(URL(string: "https://codeconnect.sh/support")!)
            }
        }
    }

    private var manualSheet: some View {
        CCSheetChrome("Enter Code", onClose: { entry = nil }) {
            ScrollView {
                manualEntry
                    .padding(CC.space.md)
            }
        }
        .ccResizableSheet()
    }

    // MARK: - Actions

    private func handle(scanned payload: String) {
        switch PairingQRPayload.decode(payload) {
        case .success(let parsed):
            scanError = nil
            pairingStartedAt = Date()
            machines.pair(withQR: parsed)
        case .failure(let failure):
            scanError = failure.localizedDescription
        }
    }

    private func save() {
        switch PairingCredentialInput.submission(address: address, code: token) {
        case .refused(let reason):
            validationError = reason
        case .token(let endpoint):
            validationError = nil
            machines.pair(with: endpoint)
            entry = nil
        case .pairingCode(let payload):
            validationError = nil
            pairingStartedAt = Date()
            machines.pair(withQR: payload)
            entry = nil
        }
    }
}

// MARK: - Scan sheet

/// Full-screen camera with the one instruction that matters.
///
/// Apple's `DataScanner` guidance label and yellow highlight are switched off
/// and ours is drawn instead: a system chip reading "QR Code" hovering over this
/// palette is the most obviously borrowed pixel in the product.
struct PairingScanSheet: View {
    let onScan: (String) -> Void
    /// Every camera failure offers a keyboard path. No dead ends.
    var onManualEntry: () -> Void = {}

    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @State private var detected = false
    @State private var torchOn = false

    var body: some View {
        ZStack {
            CC.color.bg.ignoresSafeArea()

            if let error {
                unavailable(
                    glyph: "warning",
                    title: "The scanner stopped",
                    message: nil,
                    detail: error,
                    primaryTitle: "Try again",
                    primary: { self.error = nil })
            } else if !QRScannerView.isSupported {
                unavailable(
                    glyph: "camera-slash",
                    title: "No scanner on this device",
                    message:
                        "This device can’t scan codes. Close this and enter the address and code instead.",
                    detail: nil,
                    primaryTitle: "Pair by hand",
                    primary: onManualEntry,
                    secondaryTitle: nil)
            } else if !QRScannerView.isAvailable {
                unavailable(
                    glyph: "camera-slash",
                    title: "Camera access is off",
                    message:
                        "CodeConnect does not have camera access, so it cannot read the code. Grant it in Settings, or pair by hand.",
                    detail: nil,
                    primaryTitle: "Open Settings",
                    primary: openSystemSettings)
            } else {
                camera
            }
        }
        .overlay(alignment: .topLeading) { cancelButton }
        .background(CC.color.bg)
        .presentationBackground(CC.color.bg)
        #if DEBUG
            .onAppear {
                if let payload = UserDefaults.standard.string(forKey: "CC_SCANNED_CODE") { onScan(payload) }
            }
        #endif
    }

    private var camera: some View {
        QRScannerView(
            onScan: { payload in
                guard !detected else { return }
                detected = true
                CCHaptic.success.fire()
                // Held for 400ms before dismissing: an instant dismiss leaves
                // the user unsure whether it worked, and a pairing code is
                // single-use — the reassurance is worth 400ms.
                Task {
                    try? await Task.sleep(for: .milliseconds(400))
                    onScan(payload)
                }
            },
            onError: { error = $0 })
        .ignoresSafeArea()
        .overlay {
            CCScannerFrame(
                isDetected: detected,
                caption: "Point the camera at the QR code in your computer’s terminal.")
            .ignoresSafeArea()
        }
        .overlay(alignment: .bottom) { torchButton }
        .accessibilityLabel("Point the camera at the code your computer shows.")
    }

    private func unavailable(
        glyph: String, title: String, message: String?, detail: String?,
        primaryTitle: String?, primary: (() -> Void)?,
        secondaryTitle: String? = "Pair by hand"
    ) -> some View {
        ScrollView {
            CCEmptyState(
                glyph: glyph,
                title: title,
                message: message,
                tone: .warning,
                actionTitle: primaryTitle,
                action: primary,
                secondaryActionTitle: secondaryTitle,
                secondaryAction: secondaryTitle == nil ? nil : onManualEntry
            ) {
                if let detail {
                    // The raw error, verbatim, never paraphrased.
                    CCMonoBlock(detail, tone: .neutral, wraps: true, isSmall: true)
                        .padding(.horizontal, CC.space.md)
                }
            }
            .padding(.top, CC.space.xxxl)
        }
    }

    /// `secondary`, not `ghost`, and this one stays: it sits over a **live
    /// camera feed**, where `textSecondary` on whatever the lens happens to be
    /// pointing at has no measurable contrast. `secondary`'s full-strength label
    /// is the difference between a control and a smudge; the 1pt edge both
    /// variants now draw is not enough on its own here.
    private var cancelButton: some View {
        CCButton("Cancel", variant: .secondary, size: .md) { dismiss() }
            .padding(CC.space.md)
    }

    /// Small, real, and the thing people reach for in a dim office.
    @ViewBuilder
    private var torchButton: some View {
        if QRScannerView.hasTorch {
            CCButton(
                torchOn ? "Torch on" : "Torch", icon: torchOn ? "lightning-fill" : "lightning",
                variant: .secondary, size: .md
            ) {
                torchOn = QRScannerView.setTorch(!torchOn)
            }
            .padding(.bottom, CC.space.xxl)
        }
    }

    private func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}

// MARK: - One machine

/// One paired machine: its link, whether its connection is encrypted, and the
/// way to remove it, in plain words; what its daemon advertises is in Link
/// health, behind its row. Pushed from its row in Settings with that machine's
/// model, so it speaks for — and removes — that machine alone.
struct MachineScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(Machines.self) private var machines
    @Environment(\.dismiss) private var dismiss

    @State private var showLinkHealth = false
    @State private var confirmingRemove = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: CC.rhythm.sections) {
                computerSection
                transportSection
                removeSection
            }
            .padding(.horizontal, CC.space.md)
            .padding(.vertical, CC.space.lg)
        }
        .background(CC.color.bg)
        .ccNavigationChrome()
        .ccNavigationTitle(model.machineName ?? "Computer")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showLinkHealth) {
            LinkHealthSheet().environment(model)
        }
    }

    private var computerSection: some View {
        VStack(alignment: .leading, spacing: CC.rhythm.textSurface) {
            // Flush: the header owns the content column itself. Anything added
            // here is added twice.
            CCSectionHeader("Computer")

            CCCard(padding: 0) {
                CCRow(
                    model.machineName ?? "Not paired",
                    subtitle: model.machineSystem,
                    meta: model.endpoint?.displayAddress,
                    separator: false,
                    action: { showLinkHealth = true }
                ) {
                    CCStatusDot(
                        color: model.linkHealth.level.ccTone.color,
                        isHollow: model.linkHealth.level == .offline,
                        pulses: model.linkHealth.level == .connecting,
                        accessibilityText: "Link health")
                } trailing: {
                    Text(model.linkHealth.word)
                        .ccType(CC.type.footnote)
                        .foregroundStyle(CC.text.tertiary)
                        .fixedSize()
                }
            }
        }
    }

    /// Prefer the daemon's own report over what this end asked for.
    private var encrypted: Bool {
        model.daemonProfile.connectionEncrypted || model.connection.usingTLS
    }

    /// Amber means **something is degraded**, and the only degraded transport is
    /// a daemon that holds a certificate this socket is not using.
    ///
    /// The row shipped as `tone: encrypted ? .neutral : .warning`, which painted
    /// plain `ws` amber on a daemon reporting `Holds a certificate: no` — the
    /// designed configuration, inside the tailnet, with the footnote directly
    /// beneath the row explaining that Tailscale encrypts it.
    /// "If a colour isn't telling you something actionable, it's a bug", and a
    /// warning nobody can act on is also the one that gets ignored on the day it
    /// is real. Link Health computes this same fact this same way; two screens
    /// disagreeing about whether one socket is degraded is worse than either
    /// answer.
    private var transportTone: CCTone {
        guard !encrypted else { return .neutral }
        return model.connection.capabilities?.tls == true ? .warning : .neutral
    }

    /// Everything that qualifies the transport row, in prose, under it. Both can
    /// be true at once — a daemon that holds a certificate it is not serving on
    /// *this* socket, and a stated reason why — and neither is the other's
    /// paraphrase.
    private var transportNotes: [String] {
        var notes: [String] = []
        if let capabilities = model.connection.capabilities, capabilities.tls, !encrypted {
            notes.append(
                "Your computer can encrypt this connection itself, but this iPhone isn’t using that.")
        }
        if let reason = model.tlsUnavailableReason {
            notes.append(reason)
        }
        return notes
    }

    private var transport: (value: String, note: String) {
        PairingView.transport(
            encrypted: encrypted,
            paired: model.connection.helloAck?.deviceID != nil,
            capabilities: model.connection.capabilities)
    }

    private var transportSection: some View {
        VStack(alignment: .leading, spacing: CC.space.sm) {
            CCSectionHeader("Connection")

            CCCard(padding: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    // The daemon reports whether *this* connection is encrypted,
                    // separately from whether it holds a certificate at all.
                    // Both are shown, because "the server can do TLS" and "you
                    // are using it" are different facts and only one of them is
                    // about you. The value is a few plain words; what qualifies
                    // it is a sentence, in the slot below.
                    CCFactRow(
                        "Encryption",
                        value: transport.value,
                        tone: transportTone,
                        separator: false
                    )

                    ForEach(transportNotes, id: \.self) { note in
                        CCHairline()
                        Text(note)
                            .ccType(CC.type.footnote)
                            .foregroundStyle(CC.color.warning)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, CC.space.md)
                            .padding(.trailing, CC.space.md)
                            .padding(.vertical, CC.space.sm)
                    }
                }
            }

            CCProse(transport.note, style: CC.type.footnote, color: CC.text.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Removing a machine forgets it and nothing else: every other machine stays
    /// paired, connected and cached.
    private var removeSection: some View {
        VStack(alignment: .leading, spacing: CC.space.sm) {
            let held = ComputerRemoval.inSandboxes(machines.sessionsInSandboxes(of: model.machineID))
            CCButton("Remove this computer", variant: .destructive, size: .lg, fullWidth: true) {
                confirmingRemove = true
            }
            .disabled(held != nil)

            CCProse(
                held ?? "Removes this computer and its saved activity from this iPhone. Other computers stay paired.",
                style: CC.type.footnote, color: CC.text.tertiary
            )
            .fixedSize(horizontal: false, vertical: true)
        }
        .ccConfirmation(isPresented: $confirmingRemove) {
            let ask = ComputerRemoval.ask(name: model.machineName, system: model.machineSystem)
            return CCConfirmation(
                title: ask.title, message: ask.message,
                answers: [
                    .init(title: ask.cancel, kind: .cancel, id: "computer.remove.cancel"),
                    .init(title: ask.confirm, kind: .destructive, id: "computer.remove.confirm") {
                        machines.unpair(model)
                        dismiss()
                    },
                ])
        }
    }
}

// MARK: - Folders

/// Settings › Folders: the one place a folder's "trust this folder?" answer is
/// changed after it is given. Each computer keeps its own answers, so they are
/// grouped by the computer that keeps them; an answer is set, flipped or
/// forgotten here, and the computer's own list comes back with every change
/// (decision 168).
struct FoldersView: View {
    @Environment(Machines.self) private var machines

    /// Only computers whose link is actually up: a folder's answer is read from
    /// and written to its own computer, and a request to one still connecting is
    /// refused. A computer enters this list the moment its handshake lands, and
    /// its section loads then — so opening Folders mid-connect no longer sticks
    /// on a read failure the connection has since outgrown.
    private var connected: [AppModel] {
        machines.models.filter { $0.machineID != nil && $0.connection.phase.isConnected }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: CC.space.lg) {
                CCProse(
                    FolderWords.paneIntro,
                    style: CC.type.callout, color: CC.text.secondary
                )
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, CC.space.md)

                if connected.isEmpty {
                    Text("Connect to a computer to manage its folders.")
                        .ccType(CC.type.footnote)
                        .foregroundStyle(CC.text.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, CC.space.md)
                } else {
                    ForEach(connected, id: \.machineID) { machine in
                        FolderMachineSection(model: machine)
                    }
                }
            }
            .padding(.vertical, CC.space.md)
        }
        .background(CC.color.bg)
        .ccNavigationChrome()
        .ccNavigationTitle(FolderWords.paneTitle)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// One connected computer's remembered folders, loaded from and changed on that
/// computer. The answer the computer sends back after a change is the new truth,
/// so every list/set/forget replaces the rows outright.
private struct FolderMachineSection: View {
    let model: AppModel

    /// nil while the computer hasn't answered yet; `[]` once it has, with none.
    @State private var answers: [FolderAnswer]?
    @State private var failed = false
    /// The Kit's own words from a set/forget that came back an error, kept until
    /// the list is reopened or a change succeeds — the one source both apps show,
    /// so a person who taps Trust and sees the row unchanged learns why.
    @State private var changeError: String?
    /// Paths with a change in flight, so a row's buttons wait rather than firing
    /// a second change over the first.
    @State private var changing: Set<String> = []

    private var computerName: String { model.machineName ?? "This computer" }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            CCSectionHeader(computerName)
                .padding(.horizontal, CC.space.md)
                .padding(.bottom, CC.space.xs)
            content
        }
        .task(id: model.machineID) { await load() }
    }

    @ViewBuilder
    private var content: some View {
        if let answers {
            if answers.isEmpty {
                Text(FolderWords.empty)
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, CC.space.md)
            } else {
                CCCard(padding: 0) {
                    VStack(spacing: 0) {
                        ForEach(Array(answers.enumerated()), id: \.element.path) { index, folder in
                            folderRow(folder)
                            if index < answers.count - 1 {
                                CCHairline().padding(.leading, CC.space.md)
                            }
                        }
                    }
                }
                .padding(.horizontal, CC.space.md)
                // Once for the list, not once per row: Forget's help is the same
                // sentence on every folder.
                Text(FolderWords.forgetHelp)
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.text.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, CC.space.md)
                    .padding(.top, CC.space.xs)
            }
            if let changeError {
                Text(changeError)
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.color.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, CC.space.md)
                    .padding(.top, CC.space.xs)
            }
        } else if failed {
            Text(FolderWords.unreachable(computerName))
                .ccType(CC.type.footnote)
                .foregroundStyle(CC.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, CC.space.md)
        } else {
            HStack(spacing: CC.space.sm) {
                CCProgressRing()
                Text(FolderWords.reading(computerName))
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, CC.space.md)
        }
    }

    private func folderRow(_ folder: FolderAnswer) -> some View {
        let trusted = folder.trust == .trusted
        let name = (folder.path as NSString).lastPathComponent
        return VStack(alignment: .leading, spacing: CC.space.sm) {
            CCAdaptiveStack(horizontalSpacing: CC.space.sm, verticalSpacing: CC.space.xxs) {
                Text(verbatim: folder.path)
                    .ccType(CC.type.monoSmall)
                    .foregroundStyle(CC.text.primary)
                    .ccFade(.start)
                    .frame(maxWidth: .infinity, alignment: .leading)
                // A plain tone label, not a badge: it keeps the decided case
                // ("Not trusted") and wraps rather than truncating at the
                // accessibility sizes.
                Text(trusted ? FolderWords.trusted : FolderWords.notTrusted)
                    .ccType(CC.type.footnote.weight(.semibold))
                    .foregroundStyle(trusted ? CC.color.success : CC.color.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: CC.space.xs) {
                CCButton(
                    trusted ? "Don’t trust" : "Trust",
                    variant: .secondary, size: .sm,
                    action: { change(folder.path, to: trusted ? .notTrusted : .trusted) })
                    .accessibilityLabel(trusted ? "Don’t trust \(name)" : "Trust \(name)")
                    .accessibilityIdentifier("folder-trust-\(folder.path)")
                CCButton(FolderWords.forget, variant: .ghost, size: .sm, action: { forget(folder.path) })
                    .accessibilityLabel("Forget \(name)")
                    .accessibilityIdentifier("folder-forget-\(folder.path)")
                Spacer(minLength: 0)
            }
            .disabled(changing.contains(folder.path))
        }
        .padding(CC.space.md)
    }

    @MainActor
    private func load() async {
        failed = false
        changeError = nil
        do { answers = try await model.connection.listFolderTrust() }
        catch { failed = true }
    }

    @MainActor
    private func change(_ path: String, to trust: FolderTrust) {
        guard changing.insert(path).inserted else { return }
        Task {
            defer { changing.remove(path) }
            do {
                answers = try await model.connection.setFolderTrust(path: path, trust: trust)
                changeError = nil
            } catch {
                changeError = error.localizedDescription
            }
        }
    }

    @MainActor
    private func forget(_ path: String) {
        guard changing.insert(path).inserted else { return }
        Task {
            defer { changing.remove(path) }
            do {
                answers = try await model.connection.forgetFolderTrust(path: path)
                changeError = nil
            } catch {
                changeError = error.localizedDescription
            }
        }
    }
}
