import SwiftUI
import XCTest

@testable import CodeConnect
@testable import CodeConnectKit

/// A report box's header keeps its short title whole: when "From “T”" and how the turn ended and when don't fit one
/// line, the ending goes under the title, so the box grows a line instead of cutting the title a second time.
@MainActor
final class MessageBoxHeaderTests: XCTestCase {

    /// A box's width in an iPhone 17 Pro's conversation (the real run's report box, 0.19.38).
    private let width: CGFloat = 369
    private let time = Date(timeIntervalSince1970: 1_780_000_000)

    private func height(_ header: String) -> CGFloat {
        let box = MessageBox(
            header: header, opens: "s", place: nil, text: "Done.", id: "m", time: time, outcome: "finished")
            .environment(\.dynamicTypeSize, .large)
        return UIHostingController(rootView: box)
            .sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
    }

    func testAHeaderThatCantShareItsLineMovesTheEndingUnderIt() {
        let short = height("From “alpha”")
        let long = height("From “Claude: parse the dates”")
        XCTAssertGreaterThan(long, short + 10, "the ending goes under a title that can't share its line")
    }

    func testAHeaderThatFitsKeepsOneLine() {
        XCTAssertEqual(height("From “Devices pane”"), height("From “alpha”"), accuracy: 0.5)
    }

    func testBriefAndCardBoxesDrawEquivalentMarkdownAlike() throws {
        let model = AppModel(pairing: PairingStore(ephemeral: true))
        let machines = Machines(holding: model)
        func pictures(_ text: String) throws -> [Data] {
            let brief = BriefBox(text: text, mainUID: "main", date: time, id: "brief")
            let box = MessageBox(header: "To a session", opens: nil, place: nil, text: text, id: "card", folds: false)
            return try [AnyView(brief), AnyView(box)].map { view in
                try XCTUnwrap(ImageRenderer(content: view.environment(machines).frame(width: width)).uiImage?.pngData())
            }
        }
        let bold = try pictures("**Checkpoint**")
        let equivalent = try pictures("__Checkpoint__")
        let plain = try pictures("Checkpoint")
        for index in bold.indices {
            XCTAssertEqual(bold[index], equivalent[index])
            XCTAssertNotEqual(bold[index], plain[index])
        }
    }

    func testReportDrawsEquivalentMarkdownAlike() throws {
        let machines = Machines(holding: AppModel(pairing: PairingStore(ephemeral: true)))
        func image(_ text: String) throws -> Data {
            let report = NoticeItem.Report(fromUID: "child", outcome: "finished", at: time, text: text)
            let view = ReportBox(report: report).environment(machines).frame(width: 230)
            return try XCTUnwrap(ImageRenderer(content: view).uiImage?.pngData())
        }

        let first = try image("### Evidence boundary\n- **Ran locally:** `linux/configuration.nix:183–194`")
        let equivalent = try image("## Evidence boundary\n* __Ran locally:__ ``linux/configuration.nix:183–194``")
        XCTAssertEqual(first, equivalent)
        XCTAssertNotEqual(first, try image("### Evidence boundary\n- **Ran locally:** linux/configuration.nix:183–194"))
    }
}
