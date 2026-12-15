// Run against a Debug build of the Mac app: Settings › Integrations › Sandboxes, drawn offstage as the boards I1, C1
// and C2 draw it, to PNGs (2 pixels to the point) that are compared with the boards, and checked for what a render
// can prove: the group's rows, the open ⋯ menu, and the sheets' 520 pt width.
import AppKit
import CoreText
import SwiftUI
@testable import CodeConnect
@testable import CodeConnectKit

@main
struct SandboxSettingsRender {
    /// The view drawn in a window nobody sees, `size` wide and tall (as tall as it is when 0), after `wait` seconds.
    @MainActor static func snapshot<V: View>(_ view: V, size: CGSize, wait: Double) -> NSBitmapImageRep {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, .dark))
        let size = size.height == 0 ? CGSize(width: size.width, height: host.fittingSize.height.rounded(.up)) : size
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: wait))
        host.layoutSubtreeIfNeeded()
        let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }

    @MainActor static func write(_ bitmap: NSBitmapImageRep, _ name: String, in out: URL) throws {
        try bitmap.representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent(name + ".png"))
    }

    /// The group in the column of the Integrations page: 720 pt wide, 320 pt tall (the board's crop of it).
    @MainActor static func group(held: Int) -> some View {
        let menu = RowMenu()
        return SandboxesGroup(providers: .fixture(held: held), raisingCap: .constant(nil))
            .frame(width: Theme.size(720), height: Theme.size(320), alignment: .topLeading)
            .background(Theme.window)
            .rowMenuHost(menu)
            .confirmationHost()
    }

    @MainActor static func sheet(_ mode: KeySheet.Mode) -> some View {
        KeySheetView(sheet: KeySheet(provider: .e2b, mode: mode), providers: .fixture())
    }

    @MainActor static func main() throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let products = URL(fileURLWithPath: CommandLine.arguments[1])
        let out = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        CTFontManagerRegisterFontsForURL(
            products.appendingPathComponent("CodeConnect.app/Contents/Resources/InterVariable.ttf") as CFURL, .process, nil)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        AppearanceStore.shared.configure(defaults: nil, systemIsDark: true)
        var failures: [String] = []

        let size = CGSize(width: 720, height: 320)
        let rows = snapshot(group(held: 0), size: size, wait: 0.5)
        try write(rows, "sandboxes-rows", in: out)

        UserDefaults.standard.set("settings.sandboxes.e2b.more", forKey: "CC_SANDBOX_ROW_MENU")
        let open = snapshot(group(held: 0), size: size, wait: 2.5)
        try write(open, "sandboxes-menu", in: out)
        UserDefaults.standard.removeObject(forKey: "CC_SANDBOX_ROW_MENU")
        // The menu card stands under E2B's ⋯ and is drawn over the card; below the card's bottom, at the menu's left
        // edge, the page's ground was before it.
        func differs(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep, x: Int, y: Int) -> Bool {
            a.colorAt(x: x, y: y) != b.colorAt(x: x, y: y)
        }
        if !differs(rows, open, x: 2 * 600, y: 2 * 280) { failures.append("the ⋯ menu is not drawn") }

        for (name, mode) in [("add", KeySheet.Mode.add), ("replace-key", .replaceKey), ("change-cap", .changeCap)] {
            let shot = snapshot(sheet(mode), size: CGSize(width: 520, height: 0), wait: 0.5)
            try write(shot, "sandboxes-sheet-" + name, in: out)
            if shot.pixelsWide != 1040 { failures.append("\(name): \(shot.pixelsWide) pixels wide") }
        }
        if !failures.isEmpty {
            for failure in failures { print(failure) }
            exit(EXIT_FAILURE)
        }
        print("Sandboxes settings renders written")
    }
}
