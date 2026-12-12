import SwiftUI

// The colours of the tool-call lines, groups, windows and opened details on the Mac and the iPhone: the approved
// boards' own, and the only ones those views draw. A line is drawn in these whatever theme the app wears; only its
// dark or light follows the appearance.

/// One colour as the boards give it: an sRGB value and the opacity it is drawn at.
public struct ToolCallInk: Equatable, Sendable {
    public let hex: UInt32
    public let opacity: Double

    public var color: Color {
        Color(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: opacity
        )
    }
}

/// A token's dark and light inks.
public struct ToolCallToken: Equatable, Sendable {
    public let dark: ToolCallInk
    public let light: ToolCallInk

    public func ink(isDark: Bool) -> ToolCallInk { isDark ? dark : light }
    public func color(isDark: Bool) -> Color { ink(isDark: isDark).color }

    fileprivate init(_ dark: UInt32, _ light: UInt32) {
        self.dark = ToolCallInk(hex: dark, opacity: 1)
        self.light = ToolCallInk(hex: light, opacity: 1)
    }

    fileprivate init(dark: (UInt32, Double), light: (UInt32, Double)) {
        self.dark = ToolCallInk(hex: dark.0, opacity: dark.1)
        self.light = ToolCallInk(hex: light.0, opacity: light.1)
    }
}

public enum ToolCallTokens {
    public static let macText1 = ToolCallToken(0xD8D8DC, 0x1D1D1F)
    public static let macText2 = ToolCallToken(0x9C9CA3, 0x55555C)
    public static let macText3 = ToolCallToken(0x83838A, 0x6E6E75)

    /// On black in dark and white in light.
    public static let iphoneText1 = ToolCallToken(0xEDEDF0, 0x111111)
    public static let iphoneText2 = ToolCallToken(0xA1A1A6, 0x4F4F55)
    public static let iphoneText3 = ToolCallToken(0x7C7C82, 0x6C6C72)

    /// File names, addresses and search results.
    public static let link = ToolCallToken(0x86A8F0, 0x2160D6)
    public static let red = ToolCallToken(0xE5636A, 0xC4313A)
    public static let green = ToolCallToken(0x4CB782, 0x1A7F4E)

    public static let addFill = ToolCallToken(dark: (0x4CB782, 0.13), light: (0x1A7F4E, 0.11))
    public static let deleteFill = ToolCallToken(dark: (0xE5636A, 0.13), light: (0xC4313A, 0.10))

    /// The ground of an opened detail, and the 1 pt hair around it; the hair also draws a run's guide.
    public static let detailGround = ToolCallToken(dark: (0xFFFFFF, 0.045), light: (0x000000, 0.035))
    public static let detailHair = ToolCallToken(dark: (0xFFFFFF, 0.08), light: (0x000000, 0.09))

    public static let hover = ToolCallToken(dark: (0xFFFFFF, 0.045), light: (0x000000, 0.04))
    public static let pressed = ToolCallToken(dark: (0xFFFFFF, 0.11), light: (0x000000, 0.10))

    /// The keyboard focus ring: this wide, in `link`.
    public static let focusRingWidth = 2.0

    /// Every token by name.
    public static let all: [String: ToolCallToken] = [
        "macText1": macText1, "macText2": macText2, "macText3": macText3,
        "iphoneText1": iphoneText1, "iphoneText2": iphoneText2, "iphoneText3": iphoneText3,
        "link": link, "red": red, "green": green, "addFill": addFill, "deleteFill": deleteFill,
        "detailGround": detailGround, "detailHair": detailHair, "hover": hover, "pressed": pressed,
    ]
}
