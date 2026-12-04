import Foundation

private func pathID(_ bytes: Data) -> String {
    if bytes.allSatisfy({ $0 < 128 }), !bytes.starts(with: "//".utf8) {
        return String(decoding: bytes, as: UTF8.self)
    }
    return "//bytes/" + bytes.base64EncodedString()
}

extension SessionDiff {
    public var parsed: UnifiedDiff { parsed(legacyPaths: true) }

    public func parsed(legacyPaths: Bool) -> UnifiedDiff {
        var result = UnifiedDiff.parse(unified)
        var nextLine = result.files.reduce(0) { $0 + $1.hunks.reduce(0) { $0 + $1.lines.count } }
        let untracked = (files ?? []).filter { $0.status == .untracked && $0.bytePath != nil }
        if !untracked.isEmpty {
            result.trailing.append("# \(untracked.count) untracked file(s), not shown as a diff:")
            result.trailing += untracked.map { "#   " + $0.path }
        }
        for row in files ?? [] {
            guard let bytePath = row.bytePath, let patch = bytePath.patch else { continue }
            let parsed = UnifiedDiff.parse(patch, startingLineID: nextLine)
            guard var block = parsed.files.first else { continue }
            if row.status == .typeChanged && parsed.files.count == 2 {
                block.status = .modified
                block.notes += parsed.files[1].notes
                block.hunks += parsed.files[1].hunks
            } else if parsed.files.count != 1 {
                continue
            }
            nextLine += block.hunks.reduce(0) { $0 + $1.lines.count }
            block.byteKey = bytePath.key
            block.oldPath = row.status == .added ? nil : row.oldPath ?? row.path
            block.newPath = row.status == .deleted ? nil : row.path
            result.files.append(block)
        }
        let blocks = Dictionary(grouping: result.files, by: \.pathKey)
        let rows = Dictionary(grouping: files ?? [], by: \.pathKey)
        for i in result.files.indices {
            let key = result.files[i].pathKey
            let partialLossyName = legacyPaths && (truncated || filesTruncated) && result.files[i].byteKey == nil
                && key.range(of: Data("�".utf8)) != nil
            let ambiguous = partialLossyName || (blocks[key]?.count ?? 0) > 1 || (rows[key]?.count ?? 0) > 1
            result.files[i].pathIsAmbiguous = ambiguous
            let id = ambiguous ? "//ambiguous/\(i)" : pathID(key)
            guard !result.files[i].id.utf8.elementsEqual(id.utf8) else { continue }
            if result.files[i].newPath == nil && result.files[i].oldPath == nil {
                result.files[i].oldPath = result.files[i].id
            }
            result.files[i].id = id
            for j in result.files[i].hunks.indices {
                let hunk = result.files[i].hunks[j]
                result.files[i].hunks[j].id = "\(id)#\(hunk.oldStart)-\(hunk.newStart)-\(j)"
            }
        }
        return result
    }
}

extension DiffFile {
    var pathKey: Data { bytePath?.key ?? Data(path.utf8) }
}

/// One of a run's changed files as its Changes panel lists it: the path in its folder and name, its lines, and its
/// part of the captured diff when the capture holds one (an untracked file, a binary one, or one past the daemon's
/// cut has none).
public struct ChangedFile: Identifiable, Hashable, Sendable {
    /// Its path from the repository's top folder (a renamed file's new one).
    public let path: String
    /// The folder part of `path`, with its trailing slash; empty at the top.
    public let folder: String
    /// The file's own name.
    public let name: String
    /// Lines added and removed; nil when the computer could not count them (a binary file, one past its budget).
    public let added: UInt64?
    public let removed: UInt64?
    public let diff: UnifiedDiff.FileDiff?

    public let id: String

    init(path: String, added: UInt64?, removed: UInt64?, diff: UnifiedDiff.FileDiff?, id: String? = nil) {
        self.path = path
        self.id = id ?? pathID(Data(path.utf8))
        let slash = path.lastIndex(of: "/")
        folder = slash.map { String(path[...$0]) } ?? ""
        name = slash.map { String(path[path.index(after: $0)...]) } ?? path
        self.added = added
        self.removed = removed
        self.diff = diff
    }

    /// A run's changed files, by folder and then name: the computer's own list (`SessionDiff.files`, minor 53), each
    /// with its part of `parsed` when the capture holds one; from an older computer, or when git could not list them,
    /// the files `parsed` holds.
    public static func rows(_ raw: SessionDiff, _ parsed: UnifiedDiff) -> [ChangedFile] {
        let rows: [ChangedFile]
        if let files = raw.files {
            let blocks = Dictionary(grouping: parsed.files, by: \.pathKey)
            let groups = Dictionary(grouping: files, by: \.pathKey)
            rows = files.enumerated().map { index, file in
                let key = file.pathKey
                let unique = groups[key]?.count == 1
                let matches = blocks[key] ?? []
                let selectable = file.status != .untracked && unique && matches.count == 1 && !matches[0].pathIsAmbiguous
                return ChangedFile(
                    path: file.path, added: file.added, removed: file.removed,
                    diff: selectable ? matches[0] : nil, id: unique ? pathID(key) : "//ambiguous/\(index)")
            }
        } else {
            return blocks(parsed)
        }
        return rows.sorted { ($0.folder, $0.name) < ($1.folder, $1.name) }
    }

    /// Every file `parsed` holds, in the same order: what the panel draws a diff for, whether or not the computer's
    /// own list names it (a path git quoted, or printed relative to a subfolder, still shows its diff).
    public static func blocks(_ parsed: UnifiedDiff) -> [ChangedFile] {
        parsed.files.map { file in
            ChangedFile(
                path: file.newPath ?? file.oldPath ?? file.id, added: UInt64(file.additions),
                removed: UInt64(file.deletions), diff: file, id: file.id)
        }
        .sorted { ($0.folder, $0.name) < ($1.folder, $1.name) }
    }
}
