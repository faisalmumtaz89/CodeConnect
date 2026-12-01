import UniformTypeIdentifiers
import XCTest

@testable import CodeConnectKit

/// Which links in an agent's words stay links (`AgentProse.inline(_:fileLinks:)`), what each stands for
/// (`AgentLink.target`), and what a click on a file does (`AgentLink.click`).
final class AgentLinkTests: XCTestCase {

    private func links(_ words: String, fileLinks: Bool = false) -> [String] {
        let string = AgentProse.inline(words, fileLinks: fileLinks)
        return string.runs.compactMap { $0.link?.absoluteString }
    }

    /// Without file links, only the web's links are links: a file name, mail, a phone number or a script reads as
    /// its words.
    func testOnlyWebLinksStayLinksByDefault() {
        let words = "[site](https://example.com/docs), [plain](http://example.com), [plan](PLAN.md), "
            + "[mail](mailto:a@example.com), [call](tel:+15550100), [run](javascript:alert(1)), [file](file:///x/a.md)"
        XCTAssertEqual(links(words), ["https://example.com/docs", "http://example.com"])
        XCTAssertEqual(
            String(AgentProse.inline(words).characters), "site, plain, plan, mail, call, run, file",
            "a dropped link keeps its words")
    }

    /// With file links, a path with no scheme or the `file` scheme stays a link too; other schemes never do.
    func testFileLinksKeepPathsAndTheFileScheme() {
        let words = "[plan](PLAN.md), [line](/abs/x.md#L3), [spaced](file:///x/a%20b.md), [site](https://example.com), "
            + "[mail](mailto:a@example.com), [call](tel:+15550100), [run](javascript:alert(1))"
        XCTAssertEqual(
            links(words, fileLinks: true),
            ["PLAN.md", "/abs/x.md#L3", "file:///x/a%20b.md", "https://example.com"])
    }

    func testATargetIsTheWebOrAFilesPath() throws {
        let web = try XCTUnwrap(URL(string: "https://example.com/docs"))
        XCTAssertEqual(AgentLink.target(web, fileLinks: false), .web(web))
        XCTAssertEqual(AgentLink.target(web, fileLinks: true), .web(web))
        let plan = try XCTUnwrap(URL(string: "PLAN.md"))
        XCTAssertNil(AgentLink.target(plan, fileLinks: false), "no file links off this Mac")
        XCTAssertEqual(AgentLink.target(plan, fileLinks: true), .file("PLAN.md"))
        XCTAssertEqual(AgentLink.target(try XCTUnwrap(URL(string: "/abs/x.md#L3")), fileLinks: true), .file("/abs/x.md"))
        XCTAssertEqual(
            AgentLink.target(try XCTUnwrap(URL(string: "file:///x/a%20b.md")), fileLinks: true), .file("/x/a b.md"))
        XCTAssertEqual(
            AgentLink.target(try XCTUnwrap(URL(string: "linux/configuration.nix")), fileLinks: true),
            .file("linux/configuration.nix"))
        XCTAssertNil(AgentLink.target(try XCTUnwrap(URL(string: "mailto:a@example.com")), fileLinks: true))
    }

    /// A click opens text, a PDF, an image or a folder; reveals anything else, so nothing it reaches is run; and says
    /// so when the file is gone.
    func testAClickOpensReadableFilesAndFoldersAndRevealsTheRest() {
        func click(_ ext: String, executable: Bool = false) -> AgentLink.Click {
            AgentLink.click(
                exists: true, isDirectory: false, isPackage: false, isExecutable: executable,
                type: UTType(filenameExtension: ext))
        }
        for ext in ["md", "txt", "swift", "json", "yaml", "pdf", "png"] {
            XCTAssertEqual(click(ext), .open, ext)
        }
        for ext in ["html", "xhtml", "command", "py", "sh", "terminal", "webloc", "pkg", "dmg", "nix"] {
            XCTAssertEqual(click(ext), .reveal, ext)
        }
        XCTAssertEqual(click("md", executable: true), .reveal, "text marked executable")
        XCTAssertEqual(
            AgentLink.click(exists: true, isDirectory: true, isPackage: false, isExecutable: true, type: .folder), .open,
            "a folder")
        XCTAssertEqual(
            AgentLink.click(exists: true, isDirectory: true, isPackage: true, isExecutable: true, type: .applicationBundle),
            .reveal, "an app")
        XCTAssertEqual(
            AgentLink.click(exists: false, isDirectory: false, isPackage: false, isExecutable: false, type: nil), .missing)
    }
}
