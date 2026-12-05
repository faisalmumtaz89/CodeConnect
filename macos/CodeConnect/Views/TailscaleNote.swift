import AppKit
import CodeConnectKit
import SwiftUI

/// The Tailscale app on this Mac, by its bundle id: the App Store's, then the standalone one. A render is told by
/// `-CC_TAILSCALE_APP`, so this Mac's own install never decides a picture.
@MainActor
enum TailscaleApp {
    static var url: URL? {
        #if DEBUG
            if RenderWindow.isRendering { return RenderWindow.tailscaleApp }
        #endif
        return ["io.tailscale.ipn.macos", "io.tailscale.ipn.macsys"].lazy
            .compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }.first
    }
}

/// This Mac's Tailscale on the Computer and iPhone sides of the Add sheet, as this Mac's own daemon says it in
/// its `peers` frame (the app never runs `tailscale`): one line in plain words, the one thing to do about it,
/// and, once signed in, what signing in trusts. Nothing until that daemon has said.
struct TailscaleNote: View {
    @Environment(Machines.self) private var machines
    @Environment(Setup.self) private var setup
    /// Where this Mac's daemon answers devices now (`daemon_info`), asked every five seconds.
    @State private var address: LocalDaemon.Address?
    /// Told the status the note shows, each time it changes; nil while the daemon hasn't said.
    var reports: (Status?) -> Void = { _ in }

    /// What the frame puts this Mac in, with its words.
    enum Status: Equatable {
        case notInstalled, notConnected, moving, signedIn(String?), tagged

        /// A `tailnet` word this app doesn't know reads as not installed, never as signed in. Running, with the
        /// daemon still answering at loopback, is the daemon moving onto Tailscale: it started before Tailscale
        /// was up, and its own watch restarts it there.
        init(_ directory: PeerDirectory, onLoopback: Bool) {
            switch directory.tailnet {
            case "running": self = onLoopback ? .moving : directory.tagged ? .tagged : .signedIn(directory.login)
            case "not_running": self = .notConnected
            default: self = .notInstalled
            }
        }

        var isSignedIn: Bool {
            if case .signedIn = self { true } else { false }
        }

        var line: String {
            switch self {
            case .notInstalled:
                "Tailscale is one way your iPhone and other computers can reach this Mac, privately, from anywhere."
            case .notConnected: "Tailscale is on this Mac but isn’t connected. Sign in to Tailscale to connect."
            case .moving: "Tailscale is connected. CodeConnect is moving onto it, which can take up to a minute."
            case .signedIn(let login): login.map { "Tailscale is connected as \($0)" } ?? "Tailscale is connected."
            case .tagged: "This Mac is on Tailscale but not as you, so your iPhone and other computers need a code to reach it."
            }
        }
    }

    /// What signing in to Tailscale trusts, as the note says it under its line.
    static let trustedAsAWhole = "A computer signed in to your Tailscale is trusted as a whole."
    /// Tailscale's own download page: its steps are Tailscale's to keep current.
    private static let download = URL(string: "https://tailscale.com/download")!

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let status {
                card(status)
                    .padding(.horizontal, Theme.size(20))
                    .padding(.top, Theme.size(14))
            }
        }
        .onChange(of: status, initial: true) { _, status in reports(status) }
        .task {
            guard let root = setup.installer?.root else { return }
            while !Task.isCancelled {
                address = await Task.detached { LocalDaemon.address(root: root) }.value
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private var status: Status? { directory.map { Status($0, onLoopback: onLoopback) } }

    private var onLoopback: Bool { Self.onLoopback(address) }

    /// Whether this Mac's daemon answers devices only at loopback, where no iPhone or other computer reaches it.
    static func onLoopback(_ address: LocalDaemon.Address?) -> Bool {
        #if DEBUG
            if RenderWindow.onLoopback { return true }
        #endif
        return address.map { PairingQRPayload.unreachableHost($0.host) != nil } ?? false
    }

    /// What this Mac's daemon last said about its Tailscale.
    private var directory: PeerDirectory? {
        #if DEBUG
            if let peers = RenderWindow.peers { return peers }
        #endif
        guard let id = setup.thisMac(at: address) else { return nil }
        return machines.model(for: id)?.tailnet
    }

    private func card(_ status: Status) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.size(10)) {
            // Signed in, the line says it all: no mark.
            if !status.isSignedIn { mark(status) }
            VStack(alignment: .leading, spacing: Theme.size(2)) {
                Text(status.line).font(Theme.ui(12.5)).foregroundStyle(Theme.text)
                    .accessibilityIdentifier("tailscale.status")
                if status.isSignedIn {
                    Text(Self.trustedAsAWhole).font(Theme.ui(12)).foregroundStyle(Theme.text3)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Theme.size(8))
            if let action = Self.action(status) {
                ActionButton(title: action.title, key: nil, prominent: false, id: "tailscale.action") {
                    NSWorkspace.shared.open(action.url)
                }
            }
        }
        .padding(.vertical, Theme.size(11)).padding(.horizontal, Theme.size(13))
        .background(Theme.cardGround, in: RoundedRectangle(cornerRadius: Theme.size(9)))
        .overlay(RoundedRectangle(cornerRadius: Theme.size(9)).strokeBorder(Theme.hairline))
    }

    /// The one thing to do: get Tailscale, or open its app when this Mac has it (`TailscaleApp`).
    static func action(_ status: Status) -> (title: String, url: URL)? {
        switch status {
        case .notInstalled: ("Get Tailscale", Self.download)
        case .notConnected: TailscaleApp.url.map { (LinkNotice.openTailscale, $0) }
        default: nil
        }
    }

    /// Grey only: a check once it's done, dotted while it happens, an i for what's on offer. Never amber: Tailscale
    /// is one way to reach this Mac, not something it lacks.
    private func mark(_ status: Status) -> some View {
        Group {
            switch status {
            case .notInstalled, .notConnected:
                Image(systemName: "info.circle").foregroundStyle(Theme.text3)
            case .moving: Image(systemName: "circle.dotted").foregroundStyle(Theme.text3)
            case .signedIn, .tagged: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.text2)
            }
        }
        .font(.system(size: Theme.size(12)))
        .frame(width: Theme.size(14))
        // The sentence beside it says the same in words.
        .accessibilityHidden(true)
    }
}
