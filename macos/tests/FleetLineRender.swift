import AppKit
import CoreText
import SwiftUI
@testable import CodeConnect
@testable import CodeConnectKit

@main
struct FleetLineRender {
    @MainActor static func main() throws {
        let products = URL(fileURLWithPath: CommandLine.arguments[1])
        let out = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        let font = products.appendingPathComponent("CodeConnect.app/Contents/Resources/InterVariable.ttf")
        CTFontManagerRegisterFontsForURL(font as CFURL, .process, nil)
        precondition(NSFont(name: "InterVariable", size: 13) != nil)
        AppearanceStore.shared.configure(defaults: nil, systemIsDark: true)
        var failures: [String] = []
        for (name, agent, project, host, title, seconds, dot) in [
            ("codex", "codex", "local-ai", "lumen5090", "Retry the router on 5xx", 65, false),
            ("claude", "claude", "CodeConnect", "Mac Studio", "Batch remove ended runs", 125, true),
            ("selected", "codex", "NixOS", "Mac Studio", "Evaluate project and give clear overview", 65, false)
        ] {
            let json: [String: Any] = ["session_uid": name, "session_id": name, "cwd": "/work/" + project,
                "lifecycle": "running", "link": "attached", "last_seq": 3, "agent": agent, "title": title,
                "created_at": "2026-01-01T00:00:00Z", "updated_at": "2026-01-01T00:00:00Z"]
            let summary = try JSONDecoder().decode(SessionSummary.self, from: JSONSerialization.data(withJSONObject: json))
            let row = FleetRow(summary: summary, status: dot ? .blocked : .done, subtitle: "", activity: nil,
                label: RunLabel(project: project, qualifier: nil), capability: .control, blockedCount: dot ? 1 : 0,
                lastActivityAt: .now.addingTimeInterval(-Double(seconds)), cachedAt: nil, machineID: nil, machineName: host)
            let view = FleetLine(row: row, project: project, selected: name == "selected", bright: dot, mark: row,
                                 roomForMore: false, os: host == "Mac Studio" ? "macos" : "linux")
                .padding(.horizontal, 8).frame(width: FleetList.width).background(Theme.sidebar)
                .padding(.trailing, 1).background(Theme.sidebar)
                .overlay(alignment: .trailing) { Theme.hairline.frame(width: 1) }
                .environment(\.colorScheme, .dark).environment(\.displayScale, 2)
            let render = ImageRenderer(content: view)
            render.scale = 2
            guard let image = render.cgImage else { throw CocoaError(.fileWriteUnknown) }
            let rep = NSBitmapImageRep(cgImage: image)
            guard let png = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
            try png.write(to: out.appendingPathComponent(name + ".png"))

            // At 2× the marks end at x=470 (exclusive). The dot is centred in a 20 px slot
            // after a 12 px gap. Use visible ink so an empty accessibility frame cannot pass.
            func columns(_ ys: Range<Int>) -> [Int] {
                (392..<480).filter { x in
                    ys.contains { y in
                        guard let rgb = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                        return rgb.redComponent > 0.32
                    }
                }
            }
            let marks = columns(52..<81)
            let expected = dot ? Array(414..<438) + Array(453..<467) : Array(446..<470)
            if marks != expected { failures.append("\(name): mark columns \(marks)") }
            // Inter leaves a small side bearing after the last digit or letter.
            let right = columns(10..<40).last ?? -1
            if !(467..<470).contains(right) {
                failures.append("\(name): age ends at pixel \(right)")
            }
        }
        // The text roles: in the default dark look a name at rest in the brightest ink, the list's disclosures and
        // chevrons in the middle one at 13 and 10 pt, a place line's reached computer in the quiet one; elsewhere (with
        // Increase Contrast, or in the light look, where the faint ink is not the quiet one) the middle, quiet and faint
        // inks at 12 and 8.
        for (mode, contrast) in [(AppearanceMode.dark, false), (.dark, true), (.light, false)] {
            AppearanceStore.shared.configure(
                defaults: nil, override: AppearancePreferences(mode: mode), systemIncreasedContrast: contrast)
            let legacy = mode == .dark && !contrast
            let inks = [Theme.restingTitle(), Theme.disclosure, Theme.chevron, Theme.liveComputer]
            let sizes = [Theme.disclosureSize, Theme.chevronSize]
            if inks != (legacy ? [Theme.text, Theme.text2, Theme.text2, Theme.text3]
                               : [Theme.text2, Theme.text3, Theme.faint, Theme.text2])
                || sizes != (legacy ? [13, 10] : [12, 8]) || Theme.disclosuresFade != legacy {
                failures.append("text roles, \(mode) with Increase Contrast \(contrast ? "on" : "off")")
            }
        }
        if !failures.isEmpty {
            for failure in failures { print(failure) }
            exit(EXIT_FAILURE)
        }
        print("Session row renders passed")
    }
}
