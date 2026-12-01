@testable import CodeConnectKit
import XCTest

final class SkillsTests: XCTestCase {
    func testSlugValidationRejectsReservedAndInvalidNames() {
        XCTAssertNil(SkillSlug.validationError(for: "review"))
        XCTAssertNil(SkillSlug.validationError(for: "db-migrate-2"))
        XCTAssertNil(SkillSlug.validationError(for: String(repeating: "a", count: 64)))
        XCTAssertNotNil(SkillSlug.validationError(for: String(repeating: "a", count: 65)))
        XCTAssertNotNil(SkillSlug.validationError(for: ""))
        XCTAssertNotNil(SkillSlug.validationError(for: "-leading"))
        XCTAssertNotNil(SkillSlug.validationError(for: "Upper"))
        XCTAssertNotNil(SkillSlug.validationError(for: "../escape"))
        XCTAssertNotNil(SkillSlug.validationError(for: "skill"))
        XCTAssertNotNil(SkillSlug.validationError(for: "skills"))
        XCTAssertNotNil(SkillSlug.validationError(for: "compact"))
        XCTAssertNotNil(SkillSlug.validationError(for: "clear"))
        XCTAssertNotNil(SkillSlug.validationError(for: "reset"))
        XCTAssertNotNil(SkillSlug.validationError(for: "new"))
        XCTAssertNotNil(SkillSlug.validationError(for: "rewind"))
    }

    func testSkillCommandMatchesOnlyBareSlashSkill() {
        XCTAssertEqual(SkillCommand.nativeAction(for: "/skill"), .nativeSkill)
        XCTAssertEqual(SkillCommand.nativeAction(for: "  /skills  "), .nativeSkill)
        XCTAssertEqual(SkillCommand.nativeAction(for: "/SKILL"), .nativeSkill)
        XCTAssertEqual(SkillCommand.nativeAction(for: "/Skills"), .nativeSkill)
        XCTAssertNil(SkillCommand.nativeAction(for: "/skill review src/"))
        XCTAssertNil(SkillCommand.nativeAction(for: "/review"))
        XCTAssertNil(SkillCommand.nativeAction(for: "run /skill"))
    }

    func testSlashPaletteOffersSkillsAcrossAllAgentsWithoutPollutingCodex() {
        let review = SkillSummary(
            id: "personal:agents:review",
            name: "review",
            description: "Audit diffs",
            argumentHint: "[path]",
            scope: .personal,
            editable: true)
        let release = SkillSummary(
            id: "project:agents:release",
            name: "release",
            description: "Prepare release notes",
            scope: .project,
            editable: true)

        // Codex gets ONLY /skill and discovered skills — never /compact or /clear.
        let codex = SlashPalette.content(for: "/", agent: .codex, skillsEnabled: true, skills: [review, review])
        XCTAssertEqual(codex?.rows.map(\.command), ["skill", "review"])
        XCTAssertEqual(codex?.rows.last?.scope, .personal)
        XCTAssertEqual(codex?.rows.last?.action, .insertSkill(name: "review"))

        // When skills are disabled, Codex shows nothing and Claude keeps only its 5 native commands.
        XCTAssertNil(SlashPalette.content(for: "/", agent: .codex, skillsEnabled: false, skills: [review]))
        let claudeDisabled = SlashPalette.content(for: "/", agent: .claude, skillsEnabled: false, skills: [review])
        XCTAssertEqual(claudeDisabled?.rows.map(\.command), ["model", "effort", "compact", "clear", "diff"])

        // Unsupported agents receive no rows even when skills are enabled.
        XCTAssertNil(SlashPalette.content(for: "/", agent: .unsupported("other"), skillsEnabled: true, skills: [review]))

        // Claude gets native commands + /skill + discovered skills.
        let claude = SlashPalette.content(for: "/", agent: .claude, skillsEnabled: true, skills: [review])
        XCTAssertEqual(claude?.rows.map(\.command), ["model", "effort", "compact", "clear", "diff", "skill", "review"])

        // Antigravity gets its 4 native commands + /skill + discovered skills.
        let agy = SlashPalette.content(for: "/", agent: .antigravity, skillsEnabled: true, skills: [review])
        XCTAssertEqual(agy?.rows.map(\.command), ["model", "effort", "compact", "diff", "skill", "review"])

        // `/skills` matches the native `/skill` manager row.
        let plural = SlashPalette.content(for: "/skills", agent: .codex, skillsEnabled: true, skills: [review, release])
        XCTAssertEqual(plural?.rows.map(\.command), ["skill"])

        // `/skill ` and `/skill <prefix>` filter discovered skills directly.
        let allViaSub = SlashPalette.content(for: "/skill ", agent: .codex, skillsEnabled: true, skills: [review, release])
        XCTAssertEqual(allViaSub?.rows.map(\.command), ["review", "release"])

        let filteredViaSub = SlashPalette.content(for: "/skill rev", agent: .claude, skillsEnabled: true, skills: [review, release])
        XCTAssertEqual(filteredViaSub?.rows.map(\.command), ["review"])

        // Direct prefix filtering works on skills across agents.
        let filtered = SlashPalette.content(for: "/rev", agent: .codex, skillsEnabled: true, skills: [review, release])
        XCTAssertEqual(filtered?.rows.map(\.command), ["review"])
    }

    func testSkillScopeUnknownDecodesForwardCompatiblyAndForcesReadOnly() throws {
        let json = """
            {
              "id": "org:shared:deploy",
              "name": "deploy",
              "description": "Shared org workflow",
              "scope": "org",
              "editable": true
            }
            """
        let summary = try JSONDecoder().decode(SkillSummary.self, from: Data(json.utf8))
        XCTAssertEqual(summary.scope, .unknown("org"))
        XCTAssertEqual(summary.scope.rawValue, "org")
        XCTAssertEqual(summary.scope.label, "Built-in")
        XCTAssertFalse(summary.editable)
    }

    func testSkillWireEncodingAndDecoding() throws {
        let listReq = ClientMessage.listSkills(requestID: "sk-0", sessionUID: "u1", projectPath: nil)
        let listJSON = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(listReq)) as? [String: Any])
        XCTAssertEqual(listJSON["type"] as? String, "list_skills")
        XCTAssertEqual(listJSON["request_id"] as? String, "sk-0")
        XCTAssertEqual(listJSON["session_uid"] as? String, "u1")

        let getReq = ClientMessage.getSkill(
            requestID: "sk-get", id: "personal:agents:review", sessionUID: nil, projectPath: "/repo")
        let getJSON = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(getReq)) as? [String: Any])
        XCTAssertEqual(getJSON["type"] as? String, "get_skill")
        XCTAssertEqual(getJSON["id"] as? String, "personal:agents:review")
        XCTAssertEqual(getJSON["project_path"] as? String, "/repo")

        let delReq = ClientMessage.deleteSkill(
            requestID: "sk-del", id: "personal:agents:review", expectedSHA256: "abc123",
            sessionUID: "u1", projectPath: nil)
        let delJSON = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(delReq)) as? [String: Any])
        XCTAssertEqual(delJSON["type"] as? String, "delete_skill")
        XCTAssertEqual(delJSON["expected_sha256"] as? String, "abc123")

        let req = ClientMessage.saveSkill(
            requestID: "sk-1",
            id: nil,
            scope: .personal,
            name: "review",
            description: "Review diffs",
            argumentHint: "[path]",
            instructions: "Check invariants.",
            expectedSHA256: nil,
            sessionUID: "u1",
            projectPath: nil)
        let data = try JSONEncoder().encode(req)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["type"] as? String, "save_skill")
        XCTAssertEqual(json["scope"] as? String, "personal")
        XCTAssertEqual(json["name"] as? String, "review")
        XCTAssertEqual(json["argument_hint"] as? String, "[path]")
        XCTAssertEqual(json["session_uid"] as? String, "u1")

        let replyJSON = """
            {
              "type": "skills_list",
              "request_id": "sk-1",
              "skills": [
                {
                  "id": "personal:agents:review",
                  "name": "review",
                  "description": "Review diffs",
                  "argument_hint": "[path]",
                  "scope": "personal",
                  "editable": true,
                  "has_companions": true,
                  "privileged_fields": ["allowed-tools"]
                }
              ],
              "project_trusted": true,
              "project_path": "/repo",
              "scanned_at": "2026-11-30T00:00:00Z",
              "truncated": true
            }
            """
        let decoded = try JSONDecoder().decode(ServerMessage.self, from: Data(replyJSON.utf8))
        guard case .skillsList(let requestID, let catalog) = decoded else {
            return XCTFail("expected skillsList, got \(decoded)")
        }
        XCTAssertEqual(requestID, "sk-1")
        XCTAssertTrue(catalog.projectTrusted)
        XCTAssertTrue(catalog.truncated)
        XCTAssertEqual(catalog.skills.count, 1)
        XCTAssertEqual(catalog.skills[0].privilegedFields, ["allowed-tools"])
        XCTAssertTrue(catalog.skills[0].hasCompanions)

        let detailJSON = """
            {
              "type": "skill_detail",
              "request_id": "sk-get",
              "skill": {
                "summary": {
                  "id": "project:claude:locked",
                  "name": "locked",
                  "description": "Privileged skill",
                  "scope": "project",
                  "editable": false,
                  "has_companions": true,
                  "privileged_fields": ["allowed-tools", "hooks"]
                },
                "instructions": "Inspect repository.",
                "sha256": "deadbeef",
                "companion_files": ["scripts/check.sh"],
                "read_only_reason": "Skills with privileged frontmatter must be edited locally on the computer."
              }
            }
            """
        let detailMsg = try JSONDecoder().decode(ServerMessage.self, from: Data(detailJSON.utf8))
        guard case .skillDetail(let detailID, let doc) = detailMsg else {
            return XCTFail("expected skillDetail, got \(detailMsg)")
        }
        XCTAssertEqual(detailID, "sk-get")
        XCTAssertFalse(doc.summary.editable)
        XCTAssertEqual(doc.summary.privilegedFields, ["allowed-tools", "hooks"])
        XCTAssertEqual(doc.companionFiles, ["scripts/check.sh"])
        XCTAssertEqual(
            doc.readOnlyReason,
            "Skills with privileged frontmatter must be edited locally on the computer.")

        let refusedJSON = """
            {
              "type": "skill_refused",
              "request_id": "sk-2",
              "code": "conflict",
              "message": "Changed on disk.",
              "current": {
                "summary": {
                  "id": "personal:agents:review",
                  "name": "review",
                  "description": "Latest",
                  "scope": "personal",
                  "editable": true
                },
                "instructions": "Latest body.",
                "sha256": "abc123",
                "companion_files": ["scripts/run.sh"]
              }
            }
            """
        let refused = try JSONDecoder().decode(ServerMessage.self, from: Data(refusedJSON.utf8))
        guard case .skillRefused(let rid, let code, let message, let current) = refused else {
            return XCTFail("expected skillRefused, got \(refused)")
        }
        let err = SkillRefusal(code: code, message: message, current: current)
        XCTAssertEqual(rid, "sk-2")
        XCTAssertTrue(err.isConflict)
        XCTAssertEqual(err.message, "Changed on disk.")
        XCTAssertEqual(err.current?.sha256, "abc123")
        XCTAssertEqual(err.current?.companionFiles, ["scripts/run.sh"])

        let olderCaps = try JSONDecoder().decode(Capabilities.self, from: Data("{}".utf8))
        XCTAssertFalse(olderCaps.skills)
    }

    @MainActor
    func testAppModelSkillCatalogCachingIsScopeAware() {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("skills-cache-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(cache: EventCache(root: root))

        let s1 = SkillCatalog(
            skills: [
                SkillSummary(id: "project:agents:a", name: "a", description: "A", scope: .project, editable: true)
            ],
            projectTrusted: true,
            projectPath: "/repo-a",
            scannedAt: "2026-12-01T00:00:00Z",
            truncated: false)
        let s2 = SkillCatalog(
            skills: [
                SkillSummary(id: "project:agents:b", name: "b", description: "B", scope: .project, editable: true)
            ],
            projectTrusted: true,
            projectPath: "/repo-b",
            scannedAt: "2026-12-01T00:00:00Z",
            truncated: false)
        let personal = SkillCatalog(
            skills: [
                SkillSummary(id: "personal:agents:p", name: "p", description: "P", scope: .personal, editable: true)
            ],
            projectTrusted: false,
            projectPath: nil,
            scannedAt: "2026-12-01T00:00:00Z",
            truncated: false)

        // Read-only caching keeps all open session catalogs intact.
        model.cacheSkillCatalog(s1, for: "run-1")
        model.cacheSkillCatalog(s2, for: "run-2")
        XCTAssertEqual(model.skills(for: "run-1").map(\.name), ["a"])
        XCTAssertEqual(model.skills(for: "run-2").map(\.name), ["b"])

        // Project-scoped writes update only the target session slot.
        let s1Updated = SkillCatalog(
            skills: [
                SkillSummary(id: "project:agents:a2", name: "a2", description: "A2", scope: .project, editable: true)
            ],
            projectTrusted: true,
            projectPath: "/repo-a",
            scannedAt: "2026-12-01T00:01:00Z",
            truncated: false)
        model.storeSkillCatalog(s1Updated, for: "run-1", scope: .project)
        XCTAssertEqual(model.skills(for: "run-1").map(\.name), ["a2"])
        XCTAssertEqual(model.skills(for: "run-2").map(\.name), ["b"])

        // Personal writes invalidate sibling session caches while keeping the fresh catalog.
        model.storeSkillCatalog(personal, for: nil, scope: .personal)
        XCTAssertEqual(model.skillCatalogs.keys.sorted(), [""])
        XCTAssertEqual(model.skills(for: "run-2").map(\.name), ["p"])
    }

    @MainActor
    func testSubmissionRespectsCapabilitiesAndUnsupportedAgents() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("skills-sub-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(cache: EventCache(root: root))
        model.connection.simulateConnectedForTesting()
        model.connection.simulateCapabilitiesForTesting(
            Capabilities(extra: ["skills": .bool(true)]), minor: 75)

        let sessionsJSON = """
            {
              "type": "sessions",
              "sessions": [
                {
                  "session_uid": "u-codex",
                  "session_id": "s-codex",
                  "cwd": "/repo",
                  "lifecycle": "live",
                  "link": "attached",
                  "last_seq": 0,
                  "agent": "codex",
                  "created_at": "2026-12-01T00:00:00Z",
                  "updated_at": "2026-12-01T00:00:00Z"
                },
                {
                  "session_uid": "u-other",
                  "session_id": "s-other",
                  "cwd": "/repo",
                  "lifecycle": "live",
                  "link": "attached",
                  "last_seq": 0,
                  "agent": "future-agent",
                  "created_at": "2026-12-01T00:00:00Z",
                  "updated_at": "2026-12-01T00:00:00Z"
                }
              ]
            }
            """
        let listMsg = try JSONDecoder().decode(ServerMessage.self, from: Data(sessionsJSON.utf8))
        model.connection.ingest(listMsg)

        XCTAssertEqual(model.submission(of: "/skill", to: "u-codex"), .command(.nativeSkill))
        XCTAssertEqual(model.submission(of: "/skills", to: "u-codex"), .command(.nativeSkill))
        XCTAssertEqual(model.submission(of: "/review src/", to: "u-codex"), .codex)
        // Unsupported agents never intercept `/skill`.
        XCTAssertNotEqual(model.submission(of: "/skill", to: "u-other"), .command(.nativeSkill))
    }

    func testSkillLimitsMatchDaemonCeilings() {
        XCTAssertEqual(SkillLimits.maxDescriptionBytes, 1024)
        XCTAssertEqual(SkillLimits.maxArgumentHintBytes, 256)
        XCTAssertEqual(SkillLimits.maxSkillBytes, 64 * 1024)
    }
}
