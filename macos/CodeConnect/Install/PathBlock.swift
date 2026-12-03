import Foundation

/// The lines that put CodeConnect's `bin` on the PATH of every new login shell, in `~/.zprofile`.
enum PathBlock {
    static func file(home: URL) -> URL { home.appendingPathComponent(".zprofile") }

    static func line(home: URL, bin: URL) -> String {
        let path = bin.path.hasPrefix(home.path + "/") ? "$HOME" + bin.path.dropFirst(home.path.count) : bin.path
        return "export PATH=\"\(path):$PATH\""
    }

    /// Appends the block to the profile, creating the profile when there is none, unless the block already ends it:
    /// a block with lines after it may have its PATH replaced, so it is added again. The profile's own bytes are
    /// never rewritten. zsh reads them as bytes, so a profile in any encoding that keeps ASCII as ASCII takes the
    /// block as is, and one with a NUL byte, as UTF-16 has for ASCII text, is refused unchanged. An append that
    /// fails part way is undone.
    static func add(home: URL, bin: URL) throws {
        let profile = file(home: home)
        let block = Data("# Added by CodeConnect: its command line tools.\n\(line(home: home, bin: bin))\n".utf8)
        var existing = Data()
        do {
            existing = try Data(contentsOf: profile)
        } catch CocoaError.fileReadNoSuchFile {
            try existing.write(to: profile, options: .withoutOverwriting)
        }
        guard !existing.contains(0) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        guard existing.suffix(block.count) != block else { return }
        let handle = try FileHandle(forWritingTo: profile)
        defer { try? handle.close() }
        let end = try handle.seekToEnd()
        do {
            try handle.write(contentsOf: Data("\n".utf8) + block)
        } catch {
            try? handle.truncate(atOffset: end)
            throw error
        }
    }
}
