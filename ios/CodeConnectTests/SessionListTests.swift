import XCTest

@testable import CodeConnectKit

/// The Mac's session list (Release 8, S14a–h): grouping, order, up to three rows and "N more", Pinned, the computer
/// filter, Hide, sub-sessions, the open session held in place, search and Archive N Ended Sessions….
final class SessionListTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    /// A session in `status`, in `cwd` on `machine`, last active `minutes` after t0 and created `created` minutes after.
    private func row(
        _ id: String, _ status: FleetStatus, cwd: String = "/work/web", on machine: String = "m1", minutes: Double = 0,
        created: Double = 0, lifecycle: String = "running", archived: Bool = false, worktree: Bool = false,
        name: String? = nil, title: String? = nil, startedBy: String? = nil
    ) -> FleetRow {
        let createdAt = t0.addingTimeInterval(created * 60).formatted(Date.ISO8601FormatStyle())
        let archive: String = archived ? #","archived":true"# : ""
        let inWorktree: String = worktree ? #","in_worktree":true"# : ""
        let titleJSON: String = title.map { #","title":""# + $0 + #"""# } ?? ""
        let startedByJSON: String = startedBy.map { #","started_by":{"session_uid":""# + $0 + #""}"# } ?? ""
        let extra = archive + inWorktree + titleJSON + startedByJSON
        let json = """
            {"session_uid":"\(id)","session_id":"\(id)","cwd":"\(cwd)","lifecycle":"\(lifecycle)","link":"attached",\
            "last_seq":3,"created_at":"\(createdAt)","updated_at":"2026-07-31T09:14:00.000Z"\(extra)}
            """
        // swiftlint:disable:next force_try
        let summary = try! JSONDecoder().decode(SessionSummary.self, from: Data(json.utf8))
        return FleetRow(
            summary: summary, status: status, subtitle: "", activity: nil,
            label: RunLabel(project: "web", qualifier: nil), capability: .control, blockedCount: 0,
            lastActivityAt: t0.addingTimeInterval(minutes * 60), cachedAt: nil, machineID: machine,
            machineName: name ?? "\(machine) name")
    }

    private func done(_ id: String, cwd: String = "/work/web", on machine: String = "m1", minutes: Double) -> FleetRow {
        row(id, .done, cwd: cwd, on: machine, minutes: minutes)
    }

    private func ids(_ group: SessionList.Group) -> [String] { group.entries.map(\.id) }
    private func ids(_ list: SessionList) -> [[String]] { list.groups.map(ids) }

    // MARK: Everyday names

    func testAComputersEverydayNameDropsItsOwner() {
        XCTAssertEqual(SessionList.everydayName("Faisal's Mac Studio"), "Mac Studio")
        XCTAssertEqual(SessionList.everydayName("Faisal’s MacBook Air"), "MacBook Air")
        XCTAssertEqual(SessionList.everydayName("Mac Studio"), "Mac Studio")
        XCTAssertEqual(SessionList.everydayName("lumen5090"), "lumen5090")
        XCTAssertEqual(SessionList.everydayName("Faisal's"), "Faisal's", "nothing after the owner: the name stays")
        XCTAssertEqual(SessionList.everydayName("'s Mac"), "'s Mac", "no owner before the 's")
        XCTAssertEqual(SessionList.everydayName("Studio of Faisal's"), "Studio of Faisal's", "only a leading owner")
    }

    // MARK: A group's rows

    /// Live rows first, then finished ones, each newest first, whatever needs the person: up to three rows, live ones
    /// never cut, the rest behind "N more".
    func testAGroupShowsItsLiveRowsThenItsLatestFinishedUpToThree() {
        let list = SessionList([
            row("asks", .blocked, minutes: 1), row("works", .running, minutes: 2),
            done("d1", minutes: 9), done("d2", minutes: 8), done("d3", minutes: 7),
        ])
        XCTAssertEqual(ids(list), [["works", "asks", "d1"]])
        XCTAssertEqual(list.groups[0].more, 2)
        XCTAssertFalse(list.groups[0].showsFewer)

        let busy = SessionList((1...4).map { row("r\($0)", .running, minutes: Double($0)) } + [done("d", minutes: 9)])
        XCTAssertEqual(ids(busy), [["r4", "r3", "r2", "r1"]], "live rows are never cut")
        XCTAssertEqual(busy.groups[0].more, 1)

        let single = SessionList([done("only", minutes: 1)])
        XCTAssertEqual(ids(single), [["only"]])
        XCTAssertEqual(single.groups[0].more, 0)
    }

    func testARevealAddsTwentyFiveAndShowFewerStays() {
        let rows = (0..<60).map { done("d\($0)", minutes: Double($0)) }
        let once = SessionList(rows, revealed: [SessionList.key(rows[0]): 1])
        XCTAssertEqual(once.groups[0].entries.count, 28)
        XCTAssertEqual(once.groups[0].more, 32)
        XCTAssertTrue(once.groups[0].showsFewer)
        let all = SessionList(rows, revealed: [SessionList.key(rows[0]): 3])
        XCTAssertEqual(all.groups[0].entries.count, 60)
        XCTAssertEqual(all.groups[0].more, 0)
        XCTAssertTrue(all.groups[0].showsFewer, "once opened, Show fewer stays")
    }

    /// Groups by their latest activity only: one that needs the person is not lifted above a newer one.
    func testGroupsAreOrderedByLatestActivityOnly() {
        let list = SessionList([
            row("asks", .blocked, cwd: "/work/api", minutes: 1),
            row("works", .running, cwd: "/work/web", minutes: 2),
            done("old", cwd: "/work/docs", minutes: 0),
        ])
        XCTAssertEqual(list.groups.map(\.name), ["web", "api", "docs"])
        let later = SessionList([
            row("asks", .blocked, cwd: "/work/api", minutes: 3),
            row("works", .running, cwd: "/work/web", minutes: 2),
        ])
        XCTAssertEqual(later.groups.map(\.name), ["api", "web"], "an ask is activity")
    }

    func testSortByCreatedOrdersByWhenEachWasFirstSeen() {
        let rows = [
            row("new", .running, cwd: "/work/api", minutes: 1, created: 9),
            row("busy", .running, cwd: "/work/web", minutes: 9, created: 1),
            row("older", .running, cwd: "/work/web", minutes: 8, created: 5),
        ]
        XCTAssertEqual(ids(SessionList(rows)), [["busy", "older"], ["new"]])
        XCTAssertEqual(ids(SessionList(rows, sort: .created)), [["new"], ["older", "busy"]])
    }

    // MARK: Grouping

    func testGroupByComputerUsesItsEverydayName() {
        let list = SessionList(
            [
                row("a", .running, cwd: "/work/api", on: "studio", minutes: 1, name: "Faisal's Mac Studio"),
                row("b", .running, cwd: "/work/web", on: "studio", minutes: 2, name: "Faisal's Mac Studio"),
                row("c", .running, cwd: "/work/web", on: "lumen", minutes: 3, name: "lumen5090"),
            ], grouping: .computer)
        XCTAssertEqual(list.groups.map(\.id), ["lumen", "studio"])
        XCTAssertEqual(list.groups.map(\.name), ["lumen5090", "Mac Studio"])
        XCTAssertEqual(ids(list), [["c"], ["b", "a"]])
    }

    /// Needs you, Running, Done in that order, with counts; a parent whose sub-session needs the person is in Needs you;
    /// Done shows its latest three.
    func testGroupByStatus() {
        let list = SessionList(
            [
                row("main", .running, minutes: 9), row("card", .blocked, minutes: 1, startedBy: "main"),
                row("works", .running, minutes: 5), row("stops", .stopping, minutes: 6),
                row("ended", .ended, minutes: 3.5, lifecycle: "exited"),
            ] + (0..<5).map { done("d\($0)", minutes: Double($0)) }, grouping: .status)
        XCTAssertEqual(list.groups.map(\.bucket), [.needsYou, .running, .done])
        XCTAssertEqual(list.groups.map(\.name), ["Needs you", "Running", "Done"])
        XCTAssertEqual(ids(list), [["main"], ["stops", "works"], ["d4", "ended", "d3"]])
        XCTAssertEqual(list.groups.map(\.count), [2, 2, 6])
        XCTAssertEqual(list.groups[2].more, 3)
        XCTAssertEqual(list.groups[0].entries[0].markOf.id, "card")
    }

    /// Each session in its own project lands in its own bucket, and a row's mark and brightness agree with its bucket,
    /// over every mix of states, sub-sessions and folds.
    func testEveryRowIsInTheBucketItsMarkSays() {
        let three = SessionList(
            [row("asks", .blocked, cwd: "/a/one"), row("works", .running, cwd: "/b/two"), done("did", cwd: "/c/three", minutes: 0)],
            grouping: .status)
        XCTAssertEqual(ids(three), [["asks"], ["works"], ["did"]])
        let states: [FleetStatus] = [.blocked, .idle, .failed, .running, .stopping, .done, .doneUnreviewed, .ended]
        for seed in 0..<200 {
            let rows = (0..<12).map { index in
                row(
                    "s\(index)", states[(seed * 7 + index * 3) % states.count], cwd: "/work/p\(index % 4)",
                    minutes: Double((seed + index * 5) % 11),
                    startedBy: index > 2 && (seed + index) % 3 == 0 ? "s\((seed + index) % index)" : nil)
            }
            let list = SessionList(rows, grouping: .status, opened: seed % 2 == 0 ? [] : ["s0", "s1", "s2"])
            for group in list.groups {
                for entry in group.entries {
                    XCTAssertEqual(entry.needsYou, group.bucket == .needsYou, "seed \(seed) \(entry.id)")
                    if !entry.open {
                        XCTAssertEqual(SessionList.needsYou(entry.markOf), entry.needsYou, "seed \(seed) \(entry.id)")
                    }
                    if !entry.needsYou {
                        XCTAssertFalse(([entry.row] + entry.children).contains(where: SessionList.needsYou), "seed \(seed)")
                    }
                }
            }
        }
    }

    func testGroupByNoneIsOneList() {
        let rows = [row("works", .running, cwd: "/work/api", minutes: 1)]
            + (0..<30).map { done("d\($0)", cwd: $0 % 2 == 0 ? "/work/web" : "/work/api", minutes: Double($0)) }
        let list = SessionList(rows, grouping: .none)
        XCTAssertEqual(list.groups.map(\.id), ["all"])
        XCTAssertEqual(list.groups[0].name, "")
        XCTAssertEqual(list.groups[0].entries.count, 26, "every live row, then 25 finished")
        XCTAssertEqual(list.groups[0].entries.first?.id, "works")
        XCTAssertEqual(list.groups[0].more, 5)
        XCTAssertEqual(SessionList(rows, grouping: .none, revealed: ["all": 1]).groups[0].more, 0)
    }

    // MARK: Pinned, the filter, Hide

    /// Pins are per session, in the order pinned; a pinned session shows only there; an archived one leaves, an ended
    /// one stays; another computer's is hidden under the filter unless it needs the person.
    func testPinnedSessions() {
        let rows = [
            row("a", .running, minutes: 1), row("b", .ended, minutes: 2, lifecycle: "exited"),
            row("gone", .ended, minutes: 3, lifecycle: "exited", archived: true),
            row("far", .running, on: "m2", minutes: 4), row("asks", .blocked, on: "m2", minutes: 5),
            row("free", .running, minutes: 6),
        ]
        let list = SessionList(rows, pinned: ["b", "gone", "a", "far", "asks", "b"])
        XCTAssertEqual(list.pinned.map(\.id), ["b", "a", "far", "asks"])
        XCTAssertEqual(ids(list), [["free"]])
        let narrowed = SessionList(rows, computer: "m1", pinned: ["b", "a", "far", "asks"])
        XCTAssertEqual(narrowed.pinned.map(\.id), ["b", "a", "asks"])
        XCTAssertEqual(ids(narrowed), [["free"]])
        XCTAssertEqual(SessionList(rows, grouping: .status, pinned: ["asks"]).groups.map(\.bucket), [.running, .done])
    }

    func testTheComputerFilterNeverHidesWhatNeedsYou() {
        let rows = [
            row("here", .running, minutes: 1), row("there", .running, on: "m2", minutes: 2),
            row("asks", .blocked, cwd: "/work/api", on: "m2", minutes: 3),
        ]
        XCTAssertEqual(ids(SessionList(rows, computer: "m1")), [["asks"], ["here"]])
    }

    func testAHiddenProjectShowsOnlyWhatNeedsYouOrIsOpen() {
        let rows = [
            row("works", .running, cwd: "/work/api", minutes: 3), row("asks", .blocked, cwd: "/work/api", minutes: 1),
            row("other", .running, minutes: 2),
        ]
        let hidden: Set = [SessionList.key(rows[0])]
        XCTAssertEqual(ids(SessionList(rows, hidden: hidden)), [["other"], ["asks"]])
        XCTAssertEqual(ids(SessionList(rows, grouping: .none, hidden: hidden)), [["other", "asks"]])
        // Opened from search: held without a place, it shows where an open session goes; its place is then kept.
        let unplaced = SessionList(rows, hidden: hidden).hold("works", grouping: .project)
        XCTAssertEqual(unplaced.group, "")
        let opened = SessionList(rows, hidden: hidden, held: unplaced)
        XCTAssertEqual(ids(opened), [["works", "asks"], ["other"]])
        let placed = opened.hold("works", grouping: .project)
        XCTAssertEqual(placed.group, SessionList.key(rows[0]))
        XCTAssertEqual(placed.groupIndex, 0)
    }

    // MARK: Sub-sessions

    /// A session another started sits under the one at the top of what started it, newest first: folded, its parent
    /// carries their count and the most urgent mark among them; a parent kept only for a sub-session is greyed.
    func testSubSessionsSitUnderTheirParent() {
        let rows = [
            row("main", .running, minutes: 1), row("works", .running, minutes: 2, startedBy: "main"),
            row("asks", .blocked, minutes: 3, startedBy: "main"), row("limit", .failed, minutes: 4, startedBy: "works"),
            row("other", .done, minutes: 5),
        ]
        let list = SessionList(rows)
        XCTAssertEqual(ids(list), [["main", "other"]])
        let main = list.groups[0].entries[0]
        XCTAssertEqual(main.children.map(\.id), ["limit", "asks", "works"])
        XCTAssertEqual(main.markOf.id, "asks", "waiting outranks a failure")
        XCTAssertTrue(main.needsYou)
        XCTAssertFalse(main.open)
        let unfolded = SessionList(rows, opened: ["main"]).groups[0].entries[0]
        XCTAssertTrue(unfolded.open)
        XCTAssertEqual(unfolded.markOf.id, "main", "open, each sub-session shows its own mark")
        let failedMain = SessionList([row("main", .failed), row("asks", .blocked, minutes: 1, startedBy: "main")])
        XCTAssertEqual(failedMain.groups[0].entries[0].markOf.id, "asks")
        let tie = SessionList([row("main", .blocked), row("asks", .blocked, minutes: 1, startedBy: "main")])
        XCTAssertEqual(tie.groups[0].entries[0].markOf.id, "main", "itself on a tie")
        XCTAssertEqual(SessionList([row("main", .running), row("w", .running, startedBy: "main")]).groups[0].entries[0].markOf.id, "main")
        let elsewhere = [row("main", .running, on: "m2"), row("asks", .blocked, on: "m2", minutes: 1, startedBy: "main")]
        let greyed = SessionList(elsewhere, computer: "m1").groups[0].entries[0]
        XCTAssertTrue(greyed.greyed)
        XCTAssertEqual(greyed.children.map(\.id), ["asks"])
    }

    // MARK: The open session

    /// It keeps its group, its place in it and its group's place, whatever its state becomes.
    func testTheOpenSessionNeverMoves() {
        let before = [
            row("open", .running, cwd: "/work/api", minutes: 2), row("other", .running, cwd: "/work/api", minutes: 1),
            row("web", .running, minutes: 3),
        ]
        let shown = SessionList(before, grouping: .status)
        XCTAssertEqual(ids(shown), [["web", "open", "other"]])
        let held = shown.hold("open", grouping: .status)
        XCTAssertEqual(held.index, 1)
        let after = [
            row("open", .done, cwd: "/work/api", minutes: 9), row("other", .running, cwd: "/work/api", minutes: 1),
            row("web", .running, minutes: 3),
        ]
        XCTAssertEqual(ids(SessionList(after, grouping: .status, held: held)), [["web", "open", "other"]])
        XCTAssertEqual(ids(SessionList(after, grouping: .status)), [["web", "other"], ["open"]])

        let project = SessionList(before).hold("open", grouping: .project)
        XCTAssertEqual(ids(SessionList(before)), [["web"], ["open", "other"]])
        XCTAssertEqual(project.groupIndex, 1)
        XCTAssertEqual(ids(SessionList(after, held: project)), [["web"], ["open", "other"]])
        XCTAssertEqual(ids(SessionList(after)), [["open", "other"], ["web"]])
        XCTAssertNil(
            SessionList(after, grouping: .computer, held: project).groups.first { $0.id == project.group },
            "a hold from another grouping holds nothing")
    }

    /// Held alone in its group, and in a list of one group, it stays where it is.
    func testAnOpenSessionAloneInItsGroupStays() {
        let rows = [row("open", .running, minutes: 1)]
        let held = SessionList(rows).hold("open", grouping: .project)
        XCTAssertEqual(ids(SessionList(rows, held: held)), [["open"]])
        let two = [row("open", .running, cwd: "/work/api", minutes: 1), row("web", .running, minutes: 2)]
        let late = SessionList(two).hold("open", grouping: .project)
        XCTAssertEqual(late.groupIndex, 1)
        XCTAssertEqual(ids(SessionList([two[0]], held: late)), [["open"]], "a place past the end is the end")
        for grouping in SessionList.Grouping.allCases {
            let alone = SessionList(rows, grouping: grouping).hold("open", grouping: grouping)
            XCTAssertEqual(ids(SessionList(rows, grouping: grouping, held: alone)), [["open"]], "\(grouping)")
        }
    }

    /// A session opened from an earlier page stays shown after what is revealed, and takes no place in "N more".
    func testAnOpenEarlierSessionStaysShown() {
        let rows = (0..<6).map { done("d\($0)", minutes: Double($0)) }
        let held = SessionList(rows).hold("d0", grouping: .project)
        let list = SessionList(rows, held: held)
        XCTAssertEqual(ids(list), [["d5", "d4", "d3", "d0"]])
        XCTAssertEqual(list.groups[0].more, 2)
    }

    // MARK: Search and archive

    /// Titles only, archived ones too, kept by project whatever the grouping, nothing pinned or hidden or cut.
    func testSearchKeepsResultsByProject() {
        let rows = [
            row("a", .done, minutes: 1, title: "Usage reset"), row("b", .done, minutes: 2, title: "usage graph"),
            row("c", .done, cwd: "/work/api", minutes: 3, archived: true, title: "Üsage"),
            row("d", .done, on: "m2", minutes: 4, title: "Usage"), row("e", .done, minutes: 5, title: "Other"),
            row("f", .done, minutes: 6, title: "usage"), row("g", .done, minutes: 7, title: "usage"),
        ]
        let found = SessionList(
            rows, grouping: .status, pinned: ["a"], hidden: [SessionList.key(rows[0])], search: " usage ")
        XCTAssertEqual(found.found, 6)
        XCTAssertTrue(found.pinned.isEmpty)
        XCTAssertEqual(found.groups.map(\.name), ["web · m1 name", "web · m2 name", "api"])
        XCTAssertEqual(ids(found)[0], ["g", "f", "b", "a"])
        XCTAssertEqual(SessionList(rows, computer: "m1", search: "usage").found, 5)
        XCTAssertNil(SessionList(rows, search: "  ").found)
    }

    /// Ended sessions in worktrees of their own that need nothing, under the computer filter: list-wide and by project.
    func testArchiveEndedCountsUnderTheFilter() {
        let rows = [
            row("a", .ended, lifecycle: "exited", worktree: true),
            row("b", .ended, cwd: "/work/api", lifecycle: "exited", worktree: true),
            row("c", .ended, on: "m2", lifecycle: "exited", worktree: true),
            row("d", .ended, lifecycle: "exited"),
            row("e", .ended, lifecycle: "exited", archived: true, worktree: true),
            row("f", .done, worktree: true),
        ]
        XCTAssertEqual(SessionList(rows).archivable.map(\.id), ["a", "b", "c"])
        let narrowed = SessionList(rows, computer: "m1")
        XCTAssertEqual(narrowed.archivable.map(\.id), ["a", "b"])
        XCTAssertEqual(narrowed.archivable(project: SessionList.key(rows[0])).map(\.id), ["a"])
    }

    // MARK: Words

    func testTheListsWords() {
        XCTAssertEqual(RunListWords.more(9, in: "CodeConnect"), "9 more in CodeConnect ›")
        XCTAssertEqual(RunListWords.more(3, on: "Mac Studio"), "3 more on Mac Studio ›")
        XCTAssertEqual(RunListWords.more(5), "5 more ›")
        XCTAssertEqual(SessionList.Grouping.allCases.map(RunListWords.grouping), ["Project", "Computer", "Status", "None"])
        XCTAssertEqual(SessionList.Sort.allCases.map(RunListWords.sort), ["Latest activity", "Created"])
        XCTAssertEqual(RunListWords.noneNote, "newest first")
        XCTAssertEqual(RunListWords.newSession(in: "local-ai"), "New Session in local-ai")
        XCTAssertEqual(RunListWords.hide(project: "local-ai"), "Hide local-ai")
    }
}
