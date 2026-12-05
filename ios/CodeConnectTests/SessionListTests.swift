import XCTest

@testable import CodeConnectKit

/// The Mac's session list (Release 8, S14a–h): grouping, order, up to three rows and "N more", Pinned, the computer
/// filter, Hide, sub-sessions, the open session held in place, search and Archive N Ended Sessions.
final class SessionListTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    /// A session in `status`, in `cwd` on `machine`, last active `minutes` after t0 and created `created` minutes after.
    private func row(
        _ id: String, _ status: FleetStatus, cwd: String = "/work/web", on machine: String = "m1", minutes: Double = 0,
        created: Double = 0, lifecycle: String = "running", archived: Bool = false, worktree: Bool = false,
        name: String? = nil, repo: String? = nil, title: String? = nil, startedBy: String? = nil
    ) -> FleetRow {
        let createdAt = t0.addingTimeInterval(created * 60).formatted(Date.ISO8601FormatStyle())
        let archive: String = archived ? #","archived":true"# : ""
        let inWorktree: String = worktree ? #","in_worktree":true"# : ""
        let titleJSON: String = title.map { #","title":""# + $0 + #"""# } ?? ""
        let startedByJSON: String = startedBy.map { #","started_by":{"session_uid":""# + $0 + #""}"# } ?? ""
        let repoJSON: String = repo.map { #","repo":"# + $0 } ?? ""
        let extra = archive + inWorktree + repoJSON + titleJSON + startedByJSON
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

    func testHomeCountsTheStatusRowsAndKeepsBothChildrenUnderTheirParent() {
        let family = [row("Settings", .running), row("Folders", .blocked, startedBy: "Settings"),
                      row("Devices", .running, startedBy: "Settings")]
        let others = (1...4).map { row("ask-\($0)", .blocked) } + (1...3).map { row("run-\($0)", .running) }
        for opened: Set<String> in [[], ["Settings"]] {
            let list = SessionList(family + others, grouping: .status, opened: opened, homeStatus: true)
            let needs = list.groups.first { $0.bucket == .needsYou }
            let running = list.groups.first { $0.bucket == .running }
            XCTAssertEqual(needs?.count, 5)
            XCTAssertEqual(running?.count, 4)
            XCTAssertTrue(needs?.entries.contains { $0.id == "Folders" } == true)
            let parent = running?.entries.first { $0.id == "Settings" }
            XCTAssertEqual(parent?.markOf.id, "Settings")
            XCTAssertEqual(Set(parent?.children.map(\.id) ?? []), ["Folders", "Devices"])
            XCTAssertEqual(parent?.open, opened.contains("Settings"))
        }
    }

    // MARK: Projects and their names

    /// A session in a worktree of its own (the worktree its folder's last component) belongs to the folder that
    /// holds the worktree; a folder under the worktree is a project of its own.
    func testAWorktreeSessionJoinsItsFolder() {
        let rows = [
            row("wt", .running, cwd: "/work/web/.claude/worktrees/fix-login/", minutes: 1),
            row("main", .done, cwd: "/work/web"),
            row("deep", .done, cwd: "/work/web/.claude/worktrees/fix-login/src"),
        ]
        XCTAssertEqual(SessionList.home(rows[0]), "/work/web")
        let list = SessionList(rows)
        XCTAssertEqual(list.groups.map(\.name), ["web", "src"])
        XCTAssertEqual(ids(list), [["wt", "main"], ["deep"]])
    }

    /// With the daemon's repository fact a project is its repository: one GitHub remote is one project on every
    /// computer, whatever its folders; without a remote, its main checkout on its computer, an outside worktree too; a
    /// session without the fact joins the project whose main checkout is its folder on its computer.
    func testAProjectIsItsRepository() {
        let web = #"{"name":"web","remote":"github.com/o/web","main_path":"/src/web"}"#
        let copy = #"{"name":"web-copy","remote":"github.com/o/web","main_path":"/home/f/web-copy"}"#
        let rows = [
            row("m1", .running, cwd: "/src/web/.claude/worktrees/a", on: "m1", minutes: 3, repo: web),
            row("m2", .done, cwd: "/home/f/web-copy", on: "m2", minutes: 2, repo: copy),
            row("old", .done, cwd: "/src/web", on: "m1", minutes: 1),
            row("other", .done, cwd: "/src/web", on: "m3"),
            row("ext", .done, cwd: "/wt/feature", on: "m1", repo: #"{"name":"api","main_path":"/src/api"}"#),
            row("api", .done, cwd: "/src/api", on: "m1", minutes: -1),
        ]
        let list = SessionList(rows)
        XCTAssertEqual(ids(list), [["m1", "m2", "old"], ["ext", "api"], ["other"]])
        XCTAssertEqual(list.groups.map(\.count), [3, 2, 1])
        XCTAssertEqual(list.groups[1].name, "api")
        XCTAssertEqual(SessionList.home(rows[4]), "/src/api")
    }

    /// Two projects with one name say their computers when no other of that name is on it, else the folder each is
    /// in; a name that still repeats (computers of one name, one folder on two computers) is numbered in the order of
    /// the projects' keys, whatever order the sessions come in; a hidden project lends no one a suffix; suffixes are
    /// drawn on one line.
    func testTwoProjectsWithOneNameSayWhatTellsThemApart() {
        let names = { (list: SessionList) in list.groups.map(\.name) }
        let twins = [row("a", .done, on: "m1", name: "Studio"), row("b", .done, on: "m2", minutes: 1, name: "Studio")]
        XCTAssertEqual(names(SessionList(twins)), ["web · Studio · 2", "web · Studio · 1"])
        XCTAssertEqual(names(SessionList(twins.reversed())), ["web · Studio · 2", "web · Studio · 1"])
        let mirrored = SessionList([
            row("m1src", .done, cwd: "/src/web", on: "m1", minutes: 4),
            row("m1work", .done, cwd: "/work/web", on: "m1", minutes: 3),
            row("m2src", .done, cwd: "/src/web", on: "m2", minutes: 2),
            row("m2work", .done, cwd: "/work/web", on: "m2", minutes: 1),
        ])
        XCTAssertEqual(names(mirrored), ["web · /src · 1", "web · /work · 1", "web · /src · 2", "web · /work · 2"])
        let computers = SessionList([row("a", .done, on: "m1"), row("b", .done, on: "m2", minutes: 1)])
        XCTAssertEqual(names(computers), ["web · m2 name", "web · m1 name"])
        let folders = SessionList([row("a", .done, cwd: "/a/web"), row("b", .done, cwd: "/b/web", minutes: 1)])
        XCTAssertEqual(names(folders), ["web · /b", "web · /a"])
        let three = SessionList([
            row("m1src", .done, cwd: "/src/web", on: "m1", minutes: 3),
            row("m2src", .done, cwd: "/src/web", on: "m2", minutes: 2),
            row("m1tmp", .done, cwd: "/tmp/web", on: "m1", minutes: 1),
        ])
        XCTAssertEqual(names(three), ["web · /src", "web · m2 name", "web · /tmp"])
        let hiddenOld = [row("new", .done, cwd: "/work/web"), row("old", .done, cwd: "/old/web")]
        XCTAssertEqual(names(SessionList(hiddenOld, hidden: [SessionList.key(hiddenOld[1])])), ["web"])
        let odd = SessionList([
            row("a", .done, on: "m1", name: "Mac\u{2028}\u{202E}Studio"), row("b", .done, on: "m2", minutes: 1),
        ])
        XCTAssertFalse(names(odd).contains { $0.contains("\u{2028}") || $0.contains("\u{202E}") })
        let repo = #"{"name":"web","remote":"github.com/o/web","main_path":"/src/web"}"#
        let spread = [
            row("here", .done, cwd: "/src/web", on: "m1", minutes: 1, repo: repo),
            row("there", .done, cwd: "/src/web", on: "m2", minutes: 2, repo: repo),
            row("local", .done, cwd: "/work/web", on: "m1"),
        ]
        XCTAssertEqual(SessionList(spread), SessionList(spread.reversed()), "the rows' order names nothing")
    }

    // MARK: Everyday names

    func testAComputersEverydayNameDropsItsOwner() {
        XCTAssertEqual(SessionList.everydayName("Jordan's Mac Studio"), "Mac Studio")
        XCTAssertEqual(SessionList.everydayName("Jordan’s MacBook Air"), "MacBook Air")
        XCTAssertEqual(SessionList.everydayName("Mac Studio"), "Mac Studio")
        XCTAssertEqual(SessionList.everydayName("lumen5090"), "lumen5090")
        XCTAssertEqual(SessionList.everydayName("Jordan's"), "Jordan's", "nothing after the owner: the name stays")
        XCTAssertEqual(SessionList.everydayName("'s Mac"), "'s Mac", "no owner before the 's")
        XCTAssertEqual(SessionList.everydayName("Studio of Jordan's"), "Studio of Jordan's", "only a leading owner")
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
                row("a", .running, cwd: "/work/api", on: "studio", minutes: 1, name: "Jordan's Mac Studio"),
                row("b", .running, cwd: "/work/web", on: "studio", minutes: 2, name: "Jordan's Mac Studio"),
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
            let rows = (0..<12).map { (index: Int) -> FleetRow in
                let state: FleetStatus = states[(seed * 7 + index * 3) % states.count]
                let minutes: Double = Double((seed + index * 5) % 11)
                let parent: String? = index > 2 && (seed + index) % 3 == 0 ? "s\((seed + index) % index)" : nil
                return row("s\(index)", state, cwd: "/work/p\(index % 4)", minutes: minutes, startedBy: parent)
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

    /// A pinned sub-session is a row of its own in Pinned; its parent stays in its group without it.
    func testAPinnedSubSessionShowsInPinned() {
        let rows = [row("main", .running, minutes: 1), row("child", .running, minutes: 2, startedBy: "main")]
        let list = SessionList(rows, pinned: ["child"])
        XCTAssertEqual(list.pinned.map(\.id), ["child"])
        XCTAssertEqual(ids(list), [["main"]])
        XCTAssertEqual(list.groups[0].entries[0].children, [])
    }

    // MARK: The open session

    /// An open sub-session keeps its place among its parent's, whatever it does.
    func testAnOpenSubSessionKeepsItsPlace() {
        let before = [
            row("main", .running), row("a", .running, minutes: 2, startedBy: "main"),
            row("b", .running, minutes: 1, startedBy: "main"),
        ]
        let shown = SessionList(before, opened: ["main"])
        XCTAssertEqual(shown.groups[0].entries[0].children.map(\.id), ["a", "b"])
        let held = shown.hold("b", grouping: .project)
        XCTAssertEqual(held.childIndex, 1)
        let after = [
            row("main", .running), row("a", .running, minutes: 2, startedBy: "main"),
            row("b", .running, minutes: 9, startedBy: "main"),
        ]
        XCTAssertEqual(SessionList(after, opened: ["main"], held: held).groups[0].entries[0].children.map(\.id), ["a", "b"])
        XCTAssertEqual(SessionList(after, opened: ["main"]).groups[0].entries[0].children.map(\.id), ["b", "a"])
    }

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
        XCTAssertEqual(ids(SessionList(after)), [["other", "open"], ["web"]], "not held: live first, its group newest")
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

    /// Opened before the list has its sessions (a relaunch reopening it): held without a place, it stands where its order
    /// puts it once they arrive; held on a list whose activity has not arrived yet, it keeps that early place.
    func testASessionOpenedBeforeTheListArrivesTakesItsOrder() {
        let early = SessionList([]).hold("a", grouping: .project)
        XCTAssertEqual(early.group, "")
        let rows = [row("a", .running, minutes: 1), row("b", .running, minutes: 5), row("c", .running, minutes: 9)]
        let arrived = SessionList(rows, held: early)
        XCTAssertEqual(ids(arrived), [["c", "b", "a"]])
        XCTAssertEqual(arrived.hold("a", grouping: .project).index, 2)
        let quiet = rows.map { row($0.id, .running) }
        let tooSoon = SessionList(quiet).hold("a", grouping: .project)
        XCTAssertEqual(tooSoon.index, 0, "with no activity yet, ids decide")
        XCTAssertEqual(ids(SessionList(rows, held: tooSoon)), [["a", "c", "b"]], "a place taken too soon is kept")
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

    /// A sub-session that matches shows under its parent, greyed when the parent does not match; results have no
    /// Show fewer, whatever the list had revealed.
    func testSearchShowsTheSubSessionsItFound() {
        let rows = [
            row("main", .running, title: "Build"), row("child", .running, minutes: 1, title: "Login fix", startedBy: "main"),
        ]
        let found = SessionList(rows, search: "login")
        XCTAssertEqual(found.found, 1)
        let entry = found.groups[0].entries[0]
        XCTAssertTrue(entry.greyed)
        XCTAssertTrue(entry.open, "what search found is drawn")
        XCTAssertEqual(entry.children.map(\.id), ["child"])
        let many = (0..<6).map { row("d\($0)", .done, minutes: Double($0), title: "Doc \($0)") }
        XCTAssertTrue(SessionList(many, revealed: [SessionList.key(many[0]): 1]).groups[0].showsFewer)
        let docs = SessionList(many, revealed: [SessionList.key(many[0]): 1], search: "doc")
        XCTAssertEqual(docs.found, 6)
        XCTAssertFalse(docs.groups[0].showsFewer)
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
        XCTAssertEqual([true, false].map(RunListWords.subSessions), ["Hide Sub-sessions", "Show Sub-sessions"])
    }
}
