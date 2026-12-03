import XCTest

@testable import CodeConnectKit

/// The Mac app's installed copies (Installer.swift): one is current only while it holds its bundled file's bytes, so a
/// stale `ccd` beside a current `codeconnect` of the same version, or a notice gone missing, is installed again.
final class InstalledCopyTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("installed-copy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    private func file(_ name: String, _ text: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    func testTheSameBytesMatch() throws {
        let bundled = try file("bundled", "#!/bin/sh\necho 0.19.44 ccd build 2\n")
        let installed = try file("installed", "#!/bin/sh\necho 0.19.44 ccd build 2\n")
        XCTAssertTrue(InstalledCopy.matches(installed, bundled: bundled))
        XCTAssertTrue(InstalledCopy.matches(try file("empty", ""), bundled: try file("bundled-empty", "")))
    }

    /// The same length and the same version string, one byte apart: what `codeconnect --version` can't see.
    func testAStaleCopyOfTheSameLengthDoesNotMatch() throws {
        let bundled = try file("bundled", "#!/bin/sh\necho 0.19.44 ccd build 2\n")
        let installed = try file("installed", "#!/bin/sh\necho 0.19.44 ccd build 1\n")
        XCTAssertFalse(InstalledCopy.matches(installed, bundled: bundled))
    }

    /// A helper's size, one byte apart at its very end.
    func testALargeCopyDifferingInItsLastByteDoesNotMatch() throws {
        var bytes = Data(repeating: 0x5A, count: 1 << 20)
        let bundled = folder.appendingPathComponent("bundled")
        try bytes.write(to: bundled)
        bytes[bytes.count - 1] = 0x5B
        let installed = folder.appendingPathComponent("installed")
        try bytes.write(to: installed)
        XCTAssertFalse(InstalledCopy.matches(installed, bundled: bundled))
    }

    func testACopyOfAnotherLengthDoesNotMatch() throws {
        let bundled = try file("bundled", "LICENSE\n")
        XCTAssertFalse(InstalledCopy.matches(try file("installed", "LICENSE\nmore\n"), bundled: bundled))
        XCTAssertFalse(InstalledCopy.matches(try file("installed-empty", ""), bundled: bundled))
    }

    func testAMissingFileMatchesNothing() throws {
        let present = try file("present", "AGENT_HOST_NOTICES\n")
        let missing = folder.appendingPathComponent("missing")
        XCTAssertFalse(InstalledCopy.matches(missing, bundled: present))
        XCTAssertFalse(InstalledCopy.matches(present, bundled: missing))
        XCTAssertFalse(InstalledCopy.matches(missing, bundled: folder.appendingPathComponent("also-missing")))
    }

    func testAFolderMatchesNothing() throws {
        XCTAssertFalse(InstalledCopy.matches(folder, bundled: try file("bundled", "ccd\n")))
        XCTAssertFalse(InstalledCopy.matches(folder, bundled: try file("empty", "")))
    }
}
