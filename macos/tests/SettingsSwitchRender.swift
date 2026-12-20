// Run against a Debug build of the Mac app: the settings switch in the default dark and light themes is the board's, 30×18.
import AppKit
import SwiftUI
@testable import CodeConnect
@testable import CodeConnectKit

@main struct SettingsSwitchRender {
    @MainActor static func pixels(_ isOn: Bool, _ scheme: ColorScheme) -> (track: [Int], knob: [Int]) {
        let host = NSHostingView(
            rootView: SettingsSwitch(label: "Switch", id: "switch", isOn: .constant(isOn))
                .frame(width: 60, height: 40).background(Theme.window).environment(\.colorScheme, scheme))
        host.frame = NSRect(x: 0, y: 0, width: 60, height: 40)
        host.layoutSubtreeIfNeeded()
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 60, pixelsHigh: 40, bitsPerSample: 8,
                                      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                      bytesPerRow: 0, bitsPerPixel: 0)!
        host.cacheDisplay(in: host.bounds, to: bitmap)
        func rgb(_ x: Int) -> [Int] {
            let c = bitmap.colorAt(x: x, y: 20)!
            return [c.redComponent, c.greenComponent, c.blueComponent].map { Int(($0 * 255).rounded()) }
        }
        // The switch is 30 wide from x 15; its knob is 14 wide, 2 in from the end it sits at.
        return isOn ? (rgb(19), rgb(36)) : (rgb(40), rgb(24))
    }

    @MainActor static func main() {
        Keychain.service = nil
        NSApplication.shared.setActivationPolicy(.prohibited)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        AppearanceStore.shared.configure(defaults: nil, systemIsDark: true)
        let off = pixels(false, .dark)
        let on = pixels(true, .dark)
        // Off: white at 14% over the window (#111113) with a #EDEDED knob at the left; on: #EDEDED with a #111113 knob at the right.
        let white14 = [17 + (255 - 17) * 14 / 100, 17 + (255 - 17) * 14 / 100, 19 + (255 - 19) * 14 / 100]
        var results: [(String, [Int], [Int])] = [
            ("off track", off.track, white14), ("off knob", off.knob, [0xED, 0xED, 0xED]),
            ("on track", on.track, [0xED, 0xED, 0xED]), ("on knob", on.knob, [0x11, 0x11, 0x13]),
        ]
        NSApp.appearance = NSAppearance(named: .aqua)
        AppearanceStore.shared.configure(defaults: nil, override: AppearancePreferences(mode: .light))
        let lightOff = pixels(false, .light)
        let lightOn = pixels(true, .light)
        // Light: off, the chrome ink (#121218) at 14% over the window (#F8F8FA); on, the accent (#18181B); a white knob on both.
        let ink14 = [248 + (18 - 248) * 14 / 100, 248 + (18 - 248) * 14 / 100, 250 + (24 - 250) * 14 / 100]
        results += [
            ("light off track", lightOff.track, ink14), ("light off knob", lightOff.knob, [0xFF, 0xFF, 0xFF]),
            ("light on track", lightOn.track, [0x18, 0x18, 0x1B]), ("light on knob", lightOn.knob, [0xFF, 0xFF, 0xFF]),
        ]
        var failed = false
        for (name, found, expected) in results where zip(found, expected).contains(where: { abs($0 - $1) > 2 }) {
            print("\(name): expected \(expected), found \(found)")
            failed = true
        }
        if failed { exit(EXIT_FAILURE) }
        print("The switch matches the board: dark off \(off), on \(on); light off \(lightOff), on \(lightOn)")
    }
}
