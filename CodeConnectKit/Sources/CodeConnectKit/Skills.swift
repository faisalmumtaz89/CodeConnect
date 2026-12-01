import Foundation

/// Where a skill lives (minor 75). Unknown values from newer daemons decode into `.unknown` so
/// additive scope extensions never drop a whole `skills_list` frame.
public enum SkillScope: Codable, Sendable, Hashable {
    case personal
    case project
    case runtime
    case unknown(String)

    public var rawValue: String {
        switch self {
        case .personal: return "personal"
        case .project: return "project"
        case .runtime: return "runtime"
        case .unknown(let raw): return raw
        }
    }

    public var label: String {
        switch self {
        case .personal: return "Personal"
        case .project: return "Project"
        case .runtime, .unknown: return "Built-in"
        }
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "personal": self = .personal
        case "project": self = .project
        case "runtime": self = .runtime
        default: self = .unknown(raw)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }
}

/// Byte limits enforced by `ccd::skills` so editors validate UTF-8 lengths before submitting.
public enum SkillLimits {
    public static let maxDescriptionBytes = 1024
    public static let maxArgumentHintBytes = 256
    public static let maxSkillBytes = 64 * 1024
}

/// One skill in `skills_list` (minor 75).
public struct SkillSummary: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var description: String
    public var argumentHint: String?
    public var scope: SkillScope
    public var editable: Bool
    public var hasCompanions: Bool
    public var privilegedFields: [String]

    public init(
        id: String,
        name: String,
        description: String,
        argumentHint: String? = nil,
        scope: SkillScope,
        editable: Bool,
        hasCompanions: Bool = false,
        privilegedFields: [String] = []
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.argumentHint = argumentHint
        self.scope = scope
        self.editable = editable
        self.hasCompanions = hasCompanions
        self.privilegedFields = privilegedFields
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case description
        case argumentHint = "argument_hint"
        case scope
        case editable
        case hasCompanions = "has_companions"
        case privilegedFields = "privileged_fields"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        description = try c.decode(String.self, forKey: .description)
        argumentHint = try c.decodeIfPresent(String.self, forKey: .argumentHint)
        let decodedScope = try c.decode(SkillScope.self, forKey: .scope)
        scope = decodedScope
        let decodedEditable = try c.decode(Bool.self, forKey: .editable)
        if case .unknown = decodedScope {
            editable = false
        } else {
            editable = decodedEditable
        }
        hasCompanions = try c.decodeIfPresent(Bool.self, forKey: .hasCompanions) ?? false
        privilegedFields = try c.decodeIfPresent([String].self, forKey: .privilegedFields) ?? []
    }
}

/// Full instructions and metadata for one skill in `skill_detail` (minor 75).
public struct SkillDocument: Codable, Sendable, Hashable {
    public var summary: SkillSummary
    public var instructions: String
    public var sha256: String
    public var companionFiles: [String]
    public var readOnlyReason: String?

    public init(
        summary: SkillSummary,
        instructions: String,
        sha256: String,
        companionFiles: [String] = [],
        readOnlyReason: String? = nil
    ) {
        self.summary = summary
        self.instructions = instructions
        self.sha256 = sha256
        self.companionFiles = companionFiles
        self.readOnlyReason = readOnlyReason
    }

    private enum CodingKeys: String, CodingKey {
        case summary
        case instructions
        case sha256
        case companionFiles = "companion_files"
        case readOnlyReason = "read_only_reason"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        summary = try c.decode(SkillSummary.self, forKey: .summary)
        instructions = try c.decode(String.self, forKey: .instructions)
        sha256 = try c.decode(String.self, forKey: .sha256)
        companionFiles = try c.decodeIfPresent([String].self, forKey: .companionFiles) ?? []
        readOnlyReason = try c.decodeIfPresent(String.self, forKey: .readOnlyReason)
    }
}

/// The response payload of `skills_list` (minor 75).
public struct SkillCatalog: Sendable, Hashable {
    public var skills: [SkillSummary]
    public var projectTrusted: Bool
    public var projectPath: String?
    public var scannedAt: String
    public var truncated: Bool

    public init(
        skills: [SkillSummary],
        projectTrusted: Bool,
        projectPath: String?,
        scannedAt: String,
        truncated: Bool = false
    ) {
        self.skills = skills
        self.projectTrusted = projectTrusted
        self.projectPath = projectPath
        self.scannedAt = scannedAt
        self.truncated = truncated
    }
}

/// A refusal answered by `skill_refused` (minor 75). When `code == "conflict"`, `current` holds
/// the skill as it currently stands on disk.
public struct SkillRefusal: LocalizedError, Sendable, Equatable {
    public let code: String
    public let message: String
    public let current: SkillDocument?

    public init(code: String, message: String, current: SkillDocument? = nil) {
        self.code = code
        self.message = message
        self.current = current
    }

    public var isConflict: Bool { code == "conflict" }
    public var errorDescription: String? { message }
}

/// Client-side validation mirroring `ccd::skills::validate_slug`.
public enum SkillSlug {
    private static let reserved: Set<String> = [
        "skill", "skills", "model", "effort", "compact", "clear", "reset", "new", "diff", "status",
        "help", "rewind", "cost", "usage", "mcp", "config", "permissions", "init", "login",
        "logout", "doctor", "exit", "quit",
    ]

    /// Returns a human-readable validation error, or `nil` when `raw` is a valid skill slug.
    public static func validationError(for raw: String) -> String? {
        let slug = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !slug.isEmpty, slug.count <= 64 else {
            return "Skill names must be 1–64 lowercase letters, numbers, or hyphens."
        }
        guard let first = slug.unicodeScalars.first,
            (first >= "a" && first <= "z") || (first >= "0" && first <= "9")
        else {
            return "Skill names must start with a lowercase letter or number."
        }
        let validChars = slug.unicodeScalars.allSatisfy { s in
            (s >= "a" && s <= "z") || (s >= "0" && s <= "9") || s == "-"
        }
        guard validChars else {
            return "Use only lowercase letters, numbers, and hyphens."
        }
        if reserved.contains(slug) {
            return "/\(slug) is a built-in command and cannot be used as a skill name."
        }
        return nil
    }
}

/// Recognises bare `/skill` and `/skills` so any agent's composer opens the Skills sheet while
/// `/skill <name> [args]` and `/<name> [args]` pass through to the daemon for execution.
public enum SkillCommand {
    public static func nativeAction(for text: String) -> CommandAction? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return nil }
        let rest = trimmed.dropFirst()
        guard !rest.contains(where: \.isWhitespace) else { return nil }
        let token = rest.lowercased()
        if token == "skill" || token == "skills" {
            return .nativeSkill
        }
        return nil
    }
}

/// Copy for Skills across Settings and `/skill` sheets on both macOS and iOS.
public enum SkillWords {
    public static let paneTitle = "Skills"
    public static let paneIntro =
        "Reusable instructions that work across Claude Code, Codex, and Antigravity. Invoke any skill with /skill or /<name>."
    public static let slashSubtitle = "Browse, create, or tune a skill"
    public static let newSkill = "New skill"
    public static let runSkill = "Use"
    public static let save = "Save"
    public static let create = "Create"
    public static let delete = "Delete"
    public static let cancel = "Cancel"
    public static let empty = "No skills found yet. Create one to reuse across any agent."
    public static let untrustedProjectNote =
        "Project skills are hidden until you trust this folder in Settings › Folders."
    public static let truncatedNote = "Showing the first 200 skills."
    public static func reading(_ computer: String) -> String { "Reading \(computer)’s skills…" }
    public static func unreachable(_ computer: String) -> String {
        "\(computer)’s CodeConnect isn’t answering, so its skills can’t be shown."
    }
    public static func deleteTitle(_ name: String) -> String { "Delete /\(name)?" }
    public static func deleteBody(_ name: String, companionCount: Int) -> String {
        if companionCount > 0 {
            let noun = companionCount == 1 ? "companion file" : "companion files"
            return "This removes /\(name) and \(companionCount) \(noun) in its folder from disk."
        }
        return "This removes /\(name) and its SKILL.md file from disk."
    }
}
