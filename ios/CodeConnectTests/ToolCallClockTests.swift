import SwiftUI
import UIKit
import XCTest

@testable import CodeConnect
@testable import CodeConnectKit

/// One clock keeps the live timers, and only the running line's timer text reads it: on a list of 3,000 mixed items
/// with one live group, a tick folds nothing again, replaces no cell and draws no row but the timers' own digits.
@MainActor
final class ToolCallClockTests: XCTestCase {
    /// How often the host below folded its items, which is what a tick must not cause.
    private static var folds = 0

    /// 2,915 items (prose, and groups and single calls of every kind), then eight calls with the last running.
    private func workload(now: Date) -> [TimelineItem] {
        var items: [TimelineItem] = []
        var seq: UInt64 = 1
        func add(_ id: String, _ content: TimelineItem.Content) {
            items.append(TimelineItem(id: id, seq: seq, date: now.addingTimeInterval(Double(seq) - 4000), content: content))
            seq += 1
        }
        func read(_ id: String) -> ToolItem {
            ToolItem(
                toolUseID: id, name: "Read", argument: "Sources/File\(id).swift", status: .succeeded, durationMS: nil,
                input: .object(["file_path": .string("Sources/File\(id).swift")]), output: "ok", isTruncated: false,
                category: .read)
        }
        var turn = 0
        while items.count < 2_915 {
            add("u\(turn)", .userMessage("Question \(turn)"))
            for call in 0..<5 { add("r\(turn)-\(call)", .tool(read("\(turn)-\(call)"))) }
            add("a\(turn)", .agentMessage("Answer \(turn)"))
            turn += 1
        }
        for call in ToolCallBoards.eightCalls(now: now, live: true) {
            add(call.id, call.content)
        }
        return items
    }

    private struct Host: View {
        let items: [TimelineItem]

        var body: some View {
            let _ = { ToolCallClockTests.folds += 1 }()
            var folding = ConversationRows.Folding()
            let rows = folding.fold(
                items, places: TimelineItem.places(items), turnRunning: true, latest: PhoneRows.latestCalls
            ).rows
            List {
                ForEach(Array(rows.enumerated()), id: \.element.place) { _, row in
                    switch row {
                    case .run(let run): GroupLine(group: run) {}
                    case .window(let window): WindowLine(window: window) {}
                    case .item(let item, _):
                        if case .tool(let tool) = item.content {
                            CallLine(tool: tool, id: item.id)
                        } else {
                            Text("row").frame(height: 20)
                        }
                    }
                }
                .listRowInsets(EdgeInsets())
            }
            .listStyle(.plain)
        }
    }

    private func cells(in view: UIView) -> [UICollectionViewCell] {
        var found: [UICollectionViewCell] = []
        func walk(_ view: UIView) {
            if let cell = view as? UICollectionViewCell { found.append(cell) }
            view.subviews.forEach(walk)
        }
        walk(view)
        return found
    }

    private func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ value: timeval) -> Double { Double(value.tv_sec) + Double(value.tv_usec) / 1e6 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    func testATickFoldsNothingAgainAndReplacesNoCell() throws {
        let now = Date()
        let items = workload(now: now)
        XCTAssertGreaterThanOrEqual(items.count, 2_900)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let controller = UIHostingController(rootView: Host(items: items))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        Self.folds = 0
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        // The last row, where the live group is.
        let list = try XCTUnwrap(cells(in: controller.view).first?.superview as? UICollectionView)
        list.setContentOffset(CGPoint(x: 0, y: max(0, list.contentSize.height - list.bounds.height)), animated: false)
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        let before = cells(in: controller.view).map(ObjectIdentifier.init)
        let foldsBefore = Self.folds
        let cpu = cpuSeconds()
        RunLoop.main.run(until: Date().addingTimeInterval(4.2))
        let used = cpuSeconds() - cpu
        let after = cells(in: controller.view).map(ObjectIdentifier.init)
        XCTAssertFalse(before.isEmpty)
        XCTAssertEqual(Set(before), Set(after), "no cell was replaced by a tick")
        XCTAssertEqual(Self.folds, foldsBefore, "no tick folded the items again")
        print("3,000 items (\(items.count)), one live group: 4.2 s of clock cost \(Int(used * 1000)) ms of CPU, folds \(Self.folds - foldsBefore), cells replaced \(Set(after).subtracting(before).count)")
    }
}
