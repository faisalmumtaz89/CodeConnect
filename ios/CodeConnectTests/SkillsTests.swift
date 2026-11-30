import CodeConnectKit
import XCTest

final class SkillsTests: XCTestCase {
    func testSlugValidationRejectsReservedAndInvalidNames() {
        XCTAssertNil(SkillSlug.validationError(for: "review"))
        XCTAssertNil(SkillSlug.validationError(for: "db-migrate-2"))
        XCTAssertNotNil(SkillSlug.validationError(for: ""))
        XCTAssertNotNil(SkillSlug.validationError(for: "-leading"))
        XCTAssertNotNil(SkillSlug.validationError(for: "Upper"))
        XCTAssertNotNil(SkillSlug.validationError(for: "../escape"))
        XCTAssertNotNil(SkillSlug.validationError(for: "skill"))
        XCTAssertNotNil(SkillSlug.validationError(for: "compact"))
        XCTAssertNotNil(SkillSlug.validationError(for: "clear"))
        XCTAssertNotNil(SkillSlug.validationError(for: "reset"))
        XCTAssertNotNil(SkillSlug.validationError(for: "new"))
        XCTAssertNotNil(SkillSlug.validationError(for: "rewind"))
    }

    func testSkillCommandMatchesOnlyBareSlashSkill() {
        XCTAssertEqual(SkillCommand.nativeAction(for: "/skill"), .nativeSkill)
        XCTAssertEqual(SkillCommand.nativeAction(for: "  /skills  "), .nativeSkill)
        XCTAssertNil(SkillCommand.nativeAction(for: "/skill review src/"))
        XCTAssertNil(SkillCommand.nativeAction(for: "/review"))
        XCTAssertNil(SkillCommand.nativeAction(for: "run /skill"))
    }

    func testSlashPaletteOffersSkillsAcrossAllAgentsWithoutPollutingCodex() {
        let skill = SkillSummary(
            id: "personal:agents:review",
            name: "review",
            description: "Audit diffs",
            argumentHint: "[path]",
            scope: .personal,
            editable: true)

        // Codex gets ONLY /skill and discovered skills — never /compact or /clear.
        let codex = SlashPalette.content(for: "/", agent: .codex, skillsEnabled: true, skills: [skill, skill])
        XCTAssertEqual(codex?.rows.map(\.command), ["skill", "review"])
        XCTAssertEqual(codex?.rows.last?.scope, .personal)
        XCTAssertEqual(codex?.rows.last?.action, .insertSkill(name: "review"))

        // Unsupported agents receive no rows even when skills are enabled.
        XCTAssertNil(SlashPalette.content(for: "/", agent: .unsupported("other"), skillsEnabled: true, skills: [skill]))

        // Claude gets native commands + /skill + discovered skills.
        let claude = SlashPalette.content(for: "/", agent: .claude, skillsEnabled: true, skills: [skill])
        XCTAssertEqual(claude?.rows.map(\.command), ["model", "effort", "compact", "clear", "diff", "skill", "review"])

        // Antigravity gets its 4 native commands + /skill + discovered skills.
        let agy = SlashPalette.content(for: "/", agent: .antigravity, skillsEnabled: true, skills: [skill])
        XCTAssertEqual(agy?.rows.map(\.command), ["model", "effort", "compact", "diff", "skill", "review"])

        // Prefix filtering works on skills across agents.
        let filtered = SlashPalette.content(for: "/rev", agent: .codex, skillsEnabled: true, skills: [skill])
        XCTAssertEqual(filtered?.rows.map(\.command), ["review"])
    }

    func testSkillWireEncodingAndDecoding() throws {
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
}
