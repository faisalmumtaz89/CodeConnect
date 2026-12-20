import SwiftUI
import XCTest
@testable import CodeConnectKit

/// The tool-call boards' spec: every colour of the lines, in dark and in light, as (hex, opacity).
final class ToolCallTokensTests: XCTestCase {
    private typealias Spec = (dark: (UInt32, Double), light: (UInt32, Double))

    private let spec: [String: Spec] = [
        "macText1": ((0xEDEDED, 1), (0x1D1D1F, 1)),
        "macText2": ((0xB4B4BA, 1), (0x55555C, 1)),
        "macText3": ((0xA0A0A6, 1), (0x6E6E75, 1)),
        "iphoneText1": ((0xEDEDF0, 1), (0x111111, 1)),
        "iphoneText2": ((0xA1A1A6, 1), (0x4F4F55, 1)),
        "iphoneText3": ((0x7C7C82, 1), (0x6C6C72, 1)),
        "link": ((0x86A8F0, 1), (0x2160D6, 1)),
        "red": ((0xE5636A, 1), (0xC4313A, 1)),
        "green": ((0x4CB782, 1), (0x1A7F4E, 1)),
        "addFill": ((0x4CB782, 0.13), (0x1A7F4E, 0.11)),
        "deleteFill": ((0xE5636A, 0.13), (0xC4313A, 0.10)),
        "detailGround": ((0xFFFFFF, 0.045), (0x000000, 0.035)),
        "detailHair": ((0xFFFFFF, 0.08), (0x000000, 0.09)),
        "iphoneCardGround": ((0x1C1C1E, 1), (0xF2F2F7, 1)),
        "iphoneAnswerGround": ((0xEDEDED, 1), (0x1D1D1F, 1)),
        "iphoneAnswerText": ((0x111111, 1), (0xFFFFFF, 1)),
        "hover": ((0xFFFFFF, 0.045), (0x000000, 0.04)),
        "pressed": ((0xFFFFFF, 0.11), (0x000000, 0.10)),
    ]

    private let tokens: [String: ToolCallToken] = [
        "macText1": ToolCallTokens.macText1, "macText2": ToolCallTokens.macText2, "macText3": ToolCallTokens.macText3,
        "iphoneText1": ToolCallTokens.iphoneText1, "iphoneText2": ToolCallTokens.iphoneText2,
        "iphoneText3": ToolCallTokens.iphoneText3, "link": ToolCallTokens.link, "red": ToolCallTokens.red,
        "green": ToolCallTokens.green, "addFill": ToolCallTokens.addFill, "deleteFill": ToolCallTokens.deleteFill,
        "detailGround": ToolCallTokens.detailGround, "detailHair": ToolCallTokens.detailHair,
        "iphoneCardGround": ToolCallTokens.iphoneCardGround, "iphoneAnswerGround": ToolCallTokens.iphoneAnswerGround,
        "iphoneAnswerText": ToolCallTokens.iphoneAnswerText,
        "hover": ToolCallTokens.hover, "pressed": ToolCallTokens.pressed,
    ]

    func testEveryTokenEqualsTheSpecInDarkAndLight() {
        for (name, want) in spec {
            guard let token = tokens[name] else { XCTFail("\(name) is missing"); continue }
            XCTAssertEqual(token.ink(isDark: true), ToolCallInk(hex: want.dark.0, opacity: want.dark.1), "\(name) dark")
            XCTAssertEqual(token.ink(isDark: false), ToolCallInk(hex: want.light.0, opacity: want.light.1), "\(name) light")
        }
    }

    func testTheFocusRingIsTwoPoints() {
        XCTAssertEqual(ToolCallTokens.focusRingWidth, 2)
    }

    func testAnInkIsDrawnAsItsSRGBValue() throws {
        let resolved = ToolCallTokens.link.color(isDark: true).resolve(in: EnvironmentValues())
        XCTAssertEqual(Double(resolved.red), Double(0x86) / 255, accuracy: 0.002)
        XCTAssertEqual(Double(resolved.opacity), 1)
    }
}
