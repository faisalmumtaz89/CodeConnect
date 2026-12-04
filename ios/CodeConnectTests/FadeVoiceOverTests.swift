import SwiftUI
import XCTest

@testable import CodeConnect

/// A wrapped path cut at its start, between two lines of text: VoiceOver frames it where it is drawn, under the
/// line above it and over the line below, and reads all of it.
@MainActor
final class FadeVoiceOverTests: XCTestCase {

    private typealias SetAccessibilityEnabled = @convention(c) (Int32) -> Void

    private func setAccessibility(_ enabled: Bool) throws {
        let library = try XCTUnwrap(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW))
        let symbol = try XCTUnwrap(dlsym(library, "_AXSApplicationAccessibilitySetEnabled"))
        unsafeBitCast(symbol, to: SetAccessibilityEnabled.self)(enabled ? 1 : 0)
    }

    private func elements(in object: NSObject) -> [NSObject] {
        if object.accessibilityElementsHidden { return [] }
        if object.isAccessibilityElement { return [object] }
        let count = object.accessibilityElementCount()
        let children: [NSObject]
        if let elements = object.accessibilityElements as? [NSObject], !elements.isEmpty {
            children = elements
        } else if count > 0, count != NSNotFound {
            children = (0..<count).compactMap { object.accessibilityElement(at: $0) as? NSObject }
        } else if let view = object as? UIView {
            children = view.subviews.filter { !$0.isHidden }
        } else {
            children = []
        }
        return children.flatMap { elements(in: $0) }
    }

    func testACutPathIsFramedWhereItIsDrawn() throws {
        try setAccessibility(true)
        defer { try? setAccessibility(false) }
        let path = "/Users/dev/projects/codeconnect/ios/CodeConnect/Views/DesignSystem/CCPrimitives/Fadings/LineEdges.swift"
        XCTAssertEqual(path.count, 103)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(
            rootView: VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: "HEADER")
                Text(verbatim: path).ccFade(lines: 2, .start)
                Text(verbatim: "FOOTER")
            }
            .frame(width: 220))
        window.isHidden = false
        window.rootViewController?.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        let found = elements(in: window).map { ($0.accessibilityLabel ?? "", $0.accessibilityFrame) }
        window.isHidden = true

        let header = try XCTUnwrap(found.first { $0.0 == "HEADER" }, "\(found)")
        let footer = try XCTUnwrap(found.first { $0.0 == "FOOTER" }, "\(found)")
        let cut = try XCTUnwrap(found.first { $0.0.contains("LineEdges.swift") }, "\(found)")
        XCTAssertEqual(cut.0, path, "VoiceOver reads the whole path")
        XCTAssertGreaterThanOrEqual(cut.1.minY, header.1.maxY - 0.5, "the path's frame starts under the header: \(found)")
        XCTAssertLessThanOrEqual(cut.1.maxY, footer.1.minY + 0.5, "the path's frame ends over the footer: \(found)")
    }
}
