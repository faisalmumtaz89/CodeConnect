import CodeConnectKit
import Foundation
import Observation

@MainActor @Observable
final class AccountSignIn {
    enum Phase: Equatable {
        case starting, verifying, provider
        case browser(link: URL, needsCode: Bool, hint: String, userCode: String?)
        case refused(String)
    }

    enum Method: String {
        case codexDevice = "openai-codex-device"
        case anthropic
        case openCode = "openai-codex"

        var title: String {
            switch self {
            case .codexDevice, .openCode: "ChatGPT Plus/Pro"
            case .anthropic: "Claude Pro/Max"
            }
        }
    }

    private var method: Method?
    var choices: [Method] {
        switch agent {
        case .omp where model.connection.profile.protocolMinor >= 84: [.codexDevice, .anthropic]
        case .opencode: [.openCode]
        default: []
        }
    }
    let agent: StartAgent
    let row: AgentAccount?
    private let model: AppModel
    private var requestID: String?
    private var waiter: Task<Void, Never>?
    private(set) var phase: Phase
    var input = "" { didSet { if input != oldValue { fieldError = nil } } }
    private(set) var fieldError: String?
    private(set) var canRetry = false
    private(set) var submitted = false
    private(set) var pageOpened: Bool?
    private(set) var correctingPaste = false

    func recordOpen(_ opened: Bool, link: URL) {
        guard case .browser(let current, _, _, _) = phase, current == link else { return }
        pageOpened = opened
    }

    init(model: AppModel, agent: StartAgent, row: AgentAccount?) {
        self.model = model
        self.agent = agent
        self.row = row
        phase = .starting
        if choices.count == 1 {
            method = choices.first
        } else if choices.count > 1 {
            switch row?.providerID?.split(separator: ":", maxSplits: 1).first {
            case "openai-codex": method = .codexDevice
            case "anthropic": method = .anthropic
            default: phase = .provider
            }
        }
    }

    func choose(_ choice: Method) {
        guard phase == .provider, choices.contains(choice) else { return }
        method = choice
        phase = .starting
    }

    var submitProblem: String? {
        if input.contains(where: \.isNewline) { return "Use a single line." }
        if input.utf8.count > 8192 { return "The response is too long." }
        if input.trimmingCharacters(in: .whitespaces).isEmpty { return "Paste the sign-in response first." }
        return nil
    }

    var canSubmit: Bool {
        guard case .browser(_, true, _, _) = phase else { return false }
        return !submitted && fieldError == nil && submitProblem == nil
    }

    var localBrowserLink: URL? {
        guard case .browser(let link, false, _, nil) = phase,
              agent == .codex || method == .openCode || method == .codexDevice else { return nil }
        return link
    }

    func retry() {
        guard canRetry else { return }
        canRetry = false
        correctingPaste = false
        pageOpened = nil
        fieldError = nil
        submitted = false
        phase = .starting
    }

    func begin(finished: @escaping (AgentAccount?) -> Void) {
        guard phase == .starting, requestID == nil, waiter == nil else { return }
        let connection = model.connection
        let login = row.map { connection.reconnectAccountLogin(accountID: $0.id, method: method?.rawValue) }
            ?? connection.startAccountLogin(agent: agent, label: "", method: method?.rawValue)
        requestID = login.requestID
        waiter = Task {
            do {
                for try await event in login.events {
                    guard requestID == login.requestID else { return }
                    switch event {
                    case .started(let link, let needsCode, let hint, let userCode):
                        guard phase == .starting || (submitted && needsCode) else { continue }
                        if submitted {
                            correctingPaste = true
                            fieldError = hint
                        }
                        submitted = false
                        phase = .browser(link: link, needsCode: needsCode, hint: hint, userCode: userCode)
                    case .finished(let id, let book):
                        submitted = false
                        input = ""
                        requestID = nil
                        guard let account = book.accounts(for: agent).first(where: { $0.id == id }),
                              let email = account.email, !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                              row == nil || row?.id == id else {
                            waiter = nil
                            refuse("The computer could not verify the account.")
                            return
                        }
                        if model.accountBook?.accounts.first(where: { $0.id == id }) != account {
                            phase = .verifying
                            await model.loadAccounts()
                        }
                        guard !Task.isCancelled else { return }
                        waiter = nil
                        finished(account)
                        return
                    }
                }
            } catch {
                guard requestID == login.requestID else { return }
                requestID = nil
                waiter = nil
                input = ""
                canRetry = (error as? AccountsRefusal)?.code == "login_expired"
                refuse(error.localizedDescription)
            }
        }
    }

    private func refuse(_ message: String) {
        phase = .refused(message)
    }

    func submitCode() {
        guard case .browser(_, true, _, _) = phase, canSubmit, let requestID else { return }
        let code = input
        submitted = true
        fieldError = nil
        Task {
            guard self.requestID == requestID else { return }
            do {
                try await model.connection.submitAccountLoginCode(code, requestID: requestID)
            } catch {
                guard self.requestID == requestID else { return }
                cancel()
                refuse(error.localizedDescription)
            }
        }
    }

    func cancel() {
        input = ""
        waiter?.cancel()
        waiter = nil
        guard let id = requestID else { return }
        requestID = nil
        let connection = model.connection
        Task { try? await connection.cancelAccountLogin(requestID: id) }
    }
}
