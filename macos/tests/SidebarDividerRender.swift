import AppKit
import SwiftUI
@testable import CodeConnect
@testable import CodeConnectKit

@main
struct SidebarDividerRender {
    @MainActor static func main() throws {
        Keychain.service = nil
        NSApplication.shared.setActivationPolicy(.prohibited)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        AppearanceStore.shared.configure(defaults: nil, systemIsDark: true)
        let cache = URL(fileURLWithPath: CommandLine.arguments[1])
        let model = AppModel(pairing: PairingStore(ephemeral: true), cache: EventCache(root: cache),
                             relayEnrollment: RelayEnrollment(installID: "test"))
        model.applyFixtures()
        let machines = Machines(holding: model)
        precondition(machines.showsFleet)
        let pane = MainWindow(layout: .constant(ListLayout()), filter: .constant(nil), opened: .constant(nil),
                              pendingAdd: .constant(nil), settings: .constant(nil), startDraft: StartDraft())
        let root = ThemeRoot(content: pane.confirmationHost())
            .frame(width: 1918, height: 940)
            .environment(machines).environment(Setup(installer: nil, pairing: model.pairing))
            .environment(RowMenu()).environment(ConfirmationQueue()).environment(AppearanceStore.shared)
            .environment(\.colorScheme, .dark).environment(\.displayScale, 2)
        let host = NSHostingView(rootView: root)
        let rect = NSRect(x: 0, y: 0, width: 1918, height: 940)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 3836, pixelsHigh: 1880, bitsPerSample: 8,
                                      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                      bytesPerRow: 0, bitsPerPixel: 0)!
        bitmap.size = rect.size
        host.cacheDisplay(in: rect, to: bitmap)
        let divider = (500..<520).filter { x in
            let c = bitmap.colorAt(x: x, y: 400)!
            return [c.redComponent, c.greenComponent, c.blueComponent].map { Int(($0 * 255).rounded()) } == [26, 26, 27]
        }
        guard divider == [510, 511] else {
            print("Expected the sidebar divider at [510, 511], found \(divider)")
            exit(EXIT_FAILURE)
        }
        print("Sessions sidebar divider occupies pixels 510 and 511 at 2×")
    }
}
