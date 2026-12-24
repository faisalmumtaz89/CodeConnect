import SwiftUI
import XCTest

@testable import CodeConnect
@testable import CodeConnectKit

/// Render the same sheet body the two apps present, driven by the real request stream.
@MainActor
final class AccountSignInRenderTests: XCTestCase {
    func testSheetAtBothWidthsAndAppearances() async throws {
        #if os(macOS)
        NSApplication.shared.setActivationPolicy(.prohibited)
        #endif
        let service = Keychain.service
        Keychain.service = nil
        defer { Keychain.service = service }
        for dark in [false, true] {
            #if os(macOS)
            NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            AppearanceStore.shared.configure(defaults: nil, systemIsDark: dark)
            AppearanceStore.shared.setMode(dark ? .dark : .light)
            #endif
            for narrow in [true, false] {
                for large in [false, true] {
                    enlarged = large
                    #if os(macOS)
                    AppearanceStore.shared.setInterfaceScale(large ? 1.25 : 1)
                    #endif
                    for state in ["omp-provider", "opencode-starting", "starting", "callback", "callback-waiting",
                                  "device", "device-waiting", "chatgpt-handoff", "paste", "paste-filled", "paste-retry",
                                  "paste-edited", "paste-multiline", "paste-too-long", "claude-paste",
                                  "browser-unavailable", "verifying", "reconciling", "reconnect",
                                  "refused", "reconnect-refused", "expired", "sandboxes", "sandboxes-refused"] {
                        try await render(state, narrow: narrow, dark: dark)
                    }
                    try await renderFinished(narrow: narrow, dark: dark)
                }
            }
        }
    }

    private var enlarged = false

    private func render(_ state: String, narrow: Bool, dark: Bool) async throws {
        let agent: StartAgent = switch state {
        case "omp-provider": .omp
        case "opencode-starting", "chatgpt-handoff": .opencode
        case "device", "device-waiting": .copilot
        case "callback", "callback-waiting": .codex
        case "reconnect", "reconnect-refused", "claude-paste", "sandboxes", "sandboxes-refused": .claude
        default: .antigravity
        }
        let model = AppModel()
        model.connection.simulateCapabilitiesForTesting(Capabilities(), minor: 84)
        var request: String?
        var listing: String?
        model.connection.sendStub = { message in
            switch message {
            case .addAccount(let id, _, _, true, _), .signInAccount(let id, _, true, _): request = id
            case .listAccounts(let id): listing = id
            default: break
            }
        }
        var row: AgentAccount?
        let forSandboxes = state.hasPrefix("sandboxes")
        if state == "reconnect" || state == "reconnect-refused" || forSandboxes {
            row = try JSONDecoder().decode(AgentAccount.self, from: Data(
                #"{"id":"existing","agent":"claude","label":"","email":"person@example.test","signed_in":false}"#.utf8))
        }
        let form = AccountSignIn(model: model, agent: agent, row: row, forSandboxes: forSandboxes)
        defer {
            form.cancel()
            if let listing { model.connection.injectForTesting(.accounts(requestID: listing, book: AccountBook(accounts: [], active: []))) }
        }
        if !state.hasSuffix("-provider") {
            form.begin { _ in XCTFail("Unexpected finish while rendering") }
            let id = try XCTUnwrap(request)
            let page = URL(string: "https://example.test/sign-in")!
            switch state {
            case "reconciling":
                model.connection.simulateConnectedForTesting()
                model.connection.simulateCapabilitiesForTesting(Capabilities(extra: ["accounts": .bool(true)]), minor: 84)
                let account = try JSONDecoder().decode(AgentAccount.self, from: Data(
                    #"{"id":"new","agent":"antigravity","label":"","provider_id":"subject","email":"person@example.test","signed_in":true}"#.utf8))
                let book = AccountBook(accounts: [account], active: [], signedInAccountID: account.id)
                model.connection.injectForTesting(.accounts(requestID: id, book: book))
            case "chatgpt-handoff":
                #if os(macOS)
                model.connection.injectForTesting(.accountLoginStarted(requestID: id, link: page, needsCode: false,
                                                                      hint: "Finish signing in on the website.", userCode: nil))
                #else
                model.connection.injectForTesting(.accountLoginStarted(requestID: id, link: page, needsCode: false,
                                                                      hint: "Enter this code on the website.", userCode: "ABCD-EFGH"))
                #endif
            case "callback", "callback-waiting":
                model.connection.injectForTesting(.accountLoginStarted(requestID: id, link: page, needsCode: false,
                                                                      hint: "Finish signing in on the website.", userCode: nil))
            case "device", "device-waiting":
                model.connection.injectForTesting(.accountLoginStarted(requestID: id, link: page, needsCode: false,
                                                                      hint: "Enter this code on the website.", userCode: "ABCD-EFGH"))
            case "paste", "paste-filled", "paste-retry", "paste-edited", "paste-multiline", "paste-too-long", "claude-paste", "reconnect", "browser-unavailable", "verifying", "sandboxes":
                model.connection.injectForTesting(.accountLoginStarted(requestID: id, link: page, needsCode: true,
                                                                      hint: agent == .claude ? "Paste the code from Claude here." : "After signing in, copy the final page address.", userCode: nil))
            case "expired":
                model.connection.injectForTesting(.accountsRefused(requestID: id, code: "login_expired",
                                                                  message: "Sign-in timed out. Try again."))
            case "refused", "reconnect-refused", "sandboxes-refused":
                model.connection.injectForTesting(.accountsRefused(requestID: id, code: "identity_unavailable",
                                                                  message: "The provider did not return a verified email address."))
            default: break
            }
            if state != "starting" && state != "opencode-starting" {
                let initial = AccountSignIn.Phase.starting
                for _ in 0..<100 where form.phase == initial { try await Task.sleep(for: .milliseconds(5)) }
                XCTAssertNotEqual(form.phase, initial)
            }
            if state.hasSuffix("-waiting") { form.recordOpen(true, link: page) }
            #if os(macOS)
            if state == "chatgpt-handoff" { form.recordOpen(true, link: page) }
            #endif
            if state == "browser-unavailable" { form.recordOpen(false, link: page) }
            if state == "paste-filled" { form.input = "example" }
            if state == "paste-multiline" { form.input = "example\nline" }
            if state == "paste-too-long" { form.input = String(repeating: "x", count: 8193) }
            if state == "reconciling" { XCTAssertEqual(form.phase, .verifying) }
            if ["verifying", "paste-retry", "paste-edited"].contains(state) {
                form.input = "example"
                form.submitCode()
                XCTAssertTrue(form.submitted)
                if state != "verifying" {
                    let message = "This URL belongs to another sign-in."
                    model.connection.injectForTesting(.accountLoginStarted(requestID: id, link: page, needsCode: true,
                                                                          hint: message, userCode: nil))
                    for _ in 0..<100 where form.submitted { try await Task.sleep(for: .milliseconds(5)) }
                    XCTAssertEqual(form.phase, .browser(link: page, needsCode: true, hint: message, userCode: nil))
                    XCTAssertEqual(form.input, "example")
                    XCTAssertFalse(form.canSubmit)
                    if state == "paste-edited" { form.input = "updated" }
                }
            }
        }

        let content = AccountSignInContent(signIn: form, begin: {}, cancel: {})
        try await capture(content, state: state, narrow: narrow, dark: dark)
    }

    private func renderFinished(narrow: Bool, dark: Bool) async throws {
        let model = AppModel()
        model.connection.simulateCapabilitiesForTesting(Capabilities(), minor: 84)
        let row = try JSONDecoder().decode(AgentAccount.self, from: Data(
            #"{"id":"new","agent":"claude","label":"","email":"person@example.test","provider_id":"subject","signed_in":true}"#.utf8))
        let book = AccountBook(accounts: [row], active: [], signedInAccountID: row.id)
        model.connection.sendStub = { [weak model] message in
            guard case .addAccount(let id, _, _, true, _) = message else { return }
            model?.connection.injectForTesting(.accounts(requestID: nil, book: book))
            model?.connection.injectForTesting(.accounts(requestID: id, book: book))
        }
        var finished: AgentAccount?
        let form = AccountSignIn(model: model, agent: .claude, row: nil)
        form.begin { finished = $0 }
        for _ in 0..<100 where finished == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(finished, row)
        #if os(macOS)
        let page = AccountsPage(model: model, book: try XCTUnwrap(model.accountBook))
            .mainCard().confirmationHost().environment(RowMenu())
        #else
        let page = CCSheetChrome("Account for new sessions", subtitle: "Claude", onClose: {}) {
            StartAccounts(model: model, agent: .claude, signIn: { _ in }, allowInSandboxes: { _ in }, selected: {})
        }
        .ccConfirmationHost().background(CC.color.bg)
        #endif
        try await capture(page, state: "finished", narrow: narrow, dark: dark)
    }

    private func capture(_ content: some View, state: String, narrow: Bool, dark: Bool) async throws {
        let scheme: ColorScheme = dark ? .dark : .light
        let name = "\(enlarged ? state + "-large" : state)-\(dark ? "dark" : "light")-\(narrow ? "narrow" : "default")"
        #if os(macOS)
        let bounds = CGRect(x: 0, y: 0, width: narrow ? 704 : 1080, height: narrow ? 620 : 700)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: true)
        let host = NSHostingView(rootView: content
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.hairline))
            .frame(width: bounds.width, height: bounds.height).background(Theme.window)
            .environment(\.colorScheme, scheme))
        window.contentView = host
        host.frame = bounds
        try await Task.sleep(for: .milliseconds(70))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: bounds))
        host.cacheDisplay(in: bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertFalse(window.isVisible)
        if let directory = ProcessInfo.processInfo.environment["CC_SIGNIN_RENDERS_DIR"] {
            try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent("mac-\(name).png"))
        }
        #else
        let size = CGSize(width: narrow ? 375 : 402, height: narrow ? 440 : 460)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let host = Host(content.background(CC.color.bg)
            .tint(CC.color.accent)
            .environment(\.dynamicTypeSize, enlarged ? .accessibility5 : .large)
            .environment(\.colorScheme, scheme), scene: scene, size: size)
        defer { host.dismantle() }
        let window = try XCTUnwrap(host.view.window)
        window.overrideUserInterfaceStyle = dark ? .dark : .light
        try await Task.sleep(for: .milliseconds(70))
        window.layoutIfNeeded()
        let bounds = CGRect(origin: .zero, size: size)
        func attach(_ name: String) throws {
            let image = UIGraphicsImageRenderer(bounds: bounds).image { _ in
                XCTAssertTrue(host.view.drawHierarchy(in: bounds, afterScreenUpdates: true))
            }
            let shot = XCTAttachment(data: try XCTUnwrap(image.pngData()), uniformTypeIdentifier: "public.png")
            shot.name = "iphone-\(name)"
            shot.lifetime = .keepAlways
            add(shot)
        }
        try attach(name)
        if enlarged && narrow && state == "reconnect-refused" {
            func overflowingScroll(in view: UIView) -> UIScrollView? {
                if let scroll = view as? UIScrollView, scroll.contentSize.height > scroll.bounds.height + 1 {
                    return scroll
                }
                return view.subviews.lazy.compactMap { overflowingScroll(in: $0) }.first
            }
            let scroll = try XCTUnwrap(overflowingScroll(in: host.view), "The acknowledgement must remain reachable at AX5.")
            let bottom = scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height
            scroll.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
            window.layoutIfNeeded()
            XCTAssertEqual(scroll.contentOffset.y, bottom, accuracy: 1)
            try attach("scrolled-" + name)
        }
        #endif
    }
}
