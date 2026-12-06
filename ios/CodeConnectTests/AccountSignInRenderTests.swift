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
                for state in ["omp-provider", "starting", "callback", "callback-waiting", "device", "device-waiting", "paste", "paste-retry",
                              "browser-unavailable", "verifying", "token", "token-refused", "refused", "reconnect-refused"] {
                    try await render(state, narrow: narrow, dark: dark)
                }
                try await renderFinished(narrow: narrow, dark: dark)
            }
        }
    }

    private func render(_ state: String, narrow: Bool, dark: Bool) async throws {
        let agent: StartAgent = switch state {
        case "omp-provider": .omp
        case "token", "token-refused": .copilot
        case "device", "device-waiting": .codex
        case "callback", "callback-waiting", "reconnect-refused": .claude
        default: .antigravity
        }
        let model = AppModel()
        model.connection.simulateCapabilitiesForTesting(Capabilities(), minor: 84)
        var request: String?
        model.connection.sendStub = { message in
            switch message {
            case .addAccount(let id, _, _, _, true, _), .signInAccount(let id, _, _, true, _): request = id
            default: break
            }
        }
        var row: AgentAccount?
        if state == "reconnect-refused" {
            row = try JSONDecoder().decode(AgentAccount.self, from: Data(
                #"{"id":"existing","agent":"claude","label":"","email":"person@example.test","signed_in":false}"#.utf8))
        }
        let form = AccountSignIn(model: model, agent: agent, row: row)
        defer { form.cancel() }
        if state != "token", state != "omp-provider" {
            if state == "token-refused" { form.input = "example" }
            form.begin { _ in XCTFail("Unexpected finish while rendering") }
            let id = try XCTUnwrap(request)
            let page = URL(string: "https://example.test/sign-in")!
            switch state {
            case "callback", "callback-waiting":
                model.connection.injectForTesting(.accountLoginStarted(requestID: id, link: page, needsCode: false,
                                                                      hint: "Finish signing in on the website.", userCode: nil))
            case "device", "device-waiting":
                model.connection.injectForTesting(.accountLoginStarted(requestID: id, link: page, needsCode: false,
                                                                      hint: "Enter this code on the website.", userCode: "ABCD-EFGH"))
            case "paste", "paste-retry", "browser-unavailable", "verifying":
                model.connection.injectForTesting(.accountLoginStarted(requestID: id, link: page, needsCode: true,
                                                                      hint: "After signing in, copy the final page address.", userCode: nil))
            case "token-refused":
                model.connection.injectForTesting(.accountsRefused(requestID: id, code: "bad_request",
                                                                  message: "This token does not have Copilot access."))
            case "refused", "reconnect-refused":
                model.connection.injectForTesting(.accountsRefused(requestID: id, code: "identity_unavailable",
                                                                  message: "The provider did not return a verified email address."))
            default: break
            }
            if state != "starting" {
                let initial: AccountSignIn.Phase = state == "token-refused" ? .verifying : .starting
                for _ in 0..<100 where form.phase == initial { try await Task.sleep(for: .milliseconds(5)) }
                XCTAssertNotEqual(form.phase, initial)
            }
            if state.hasSuffix("-waiting") { form.pageOpened = true }
            if state == "browser-unavailable" { form.pageOpened = false }
            if state == "verifying" || state == "paste-retry" {
                form.input = "example"
                form.submitCode()
                XCTAssertEqual(form.phase, .verifying)
                if state == "paste-retry" {
                    let message = "This URL belongs to another sign-in."
                    model.connection.injectForTesting(.accountLoginStarted(requestID: id, link: page, needsCode: true,
                                                                          hint: message, userCode: nil))
                    for _ in 0..<100 where form.phase == .verifying { try await Task.sleep(for: .milliseconds(5)) }
                    XCTAssertEqual(form.phase, .browser(link: page, needsCode: true, hint: message, userCode: nil))
                    XCTAssertEqual(form.input, "")
                    XCTAssertFalse(form.canSubmit)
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
            guard case .addAccount(let id, _, _, _, true, _) = message else { return }
            model?.connection.injectForTesting(.accounts(requestID: nil, book: book))
            model?.connection.injectForTesting(.accounts(requestID: id, book: book))
        }
        var finished: AgentAccount?
        let form = AccountSignIn(model: model, agent: .claude, row: nil)
        form.begin { finished = $0 }
        for _ in 0..<100 where finished == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(finished, row)
        #if os(macOS)
        let page = AccountInspectorPage(model: model, book: try XCTUnwrap(model.accountBook))
            .mainCard().confirmationHost().environment(RowMenu())
        #else
        let page = CCSheetChrome("Account for new sessions", subtitle: "Claude", onClose: {}) {
            StartAccounts(model: model, agent: .claude, signIn: { _ in }, selected: {})
        }
        .ccConfirmationHost().background(CC.color.bg)
        #endif
        try await capture(page, state: "finished", narrow: narrow, dark: dark)
    }

    private func capture(_ content: some View, state: String, narrow: Bool, dark: Bool) async throws {
        let scheme: ColorScheme = dark ? .dark : .light
        let name = "\(state)-\(dark ? "dark" : "light")-\(narrow ? "narrow" : "default")"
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
        let host = Host(content.background(Color(uiColor: .systemBackground))
            .environment(\.colorScheme, scheme), scene: scene, size: size)
        defer { host.dismantle() }
        let window = try XCTUnwrap(host.view.window)
        window.overrideUserInterfaceStyle = dark ? .dark : .light
        try await Task.sleep(for: .milliseconds(70))
        window.layoutIfNeeded()
        let bounds = CGRect(origin: .zero, size: size)
        let image = UIGraphicsImageRenderer(bounds: bounds).image { _ in
            XCTAssertTrue(host.view.drawHierarchy(in: bounds, afterScreenUpdates: true))
        }
        let shot = XCTAttachment(data: try XCTUnwrap(image.pngData()), uniformTypeIdentifier: "public.png")
        shot.name = "iphone-\(name)"
        shot.lifetime = .keepAlways
        add(shot)
        #endif
    }
}
