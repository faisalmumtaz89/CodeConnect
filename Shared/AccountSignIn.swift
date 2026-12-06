import CodeConnectKit
import Foundation
import Observation

@MainActor @Observable
final class AccountSignIn {
    enum Phase: Equatable {
        case starting, verifying, ompProvider
        case token(problem: String?)
        case browser(link: URL, needsCode: Bool, hint: String, userCode: String?)
        case refused(String)
    }

    enum OmpMethod: String, CaseIterable {
        case codexDevice = "openai-codex-device"
        case anthropic

        var title: String {
            switch self {
            case .codexDevice: "ChatGPT Plus/Pro (Codex, headless/device)"
            case .anthropic: "Anthropic (Claude Pro/Max)"
            }
        }
    }

    private var ompMethod: OmpMethod?
    let agent: StartAgent
    let row: AgentAccount?
    private let model: AppModel
    private var requestID: String?
    private var waiter: Task<Void, Never>?
    private(set) var phase: Phase
    var input = ""
    var pageOpened: Bool?

    init(model: AppModel, agent: StartAgent, row: AgentAccount?) {
        self.model = model
        self.agent = agent
        self.row = row
        phase = agent == .copilot ? .token(problem: nil) : .starting
        if agent == .omp, model.connection.profile.protocolMinor >= 84 {
            switch row?.providerID?.split(separator: ":", maxSplits: 1).first {
            case "openai-codex": ompMethod = .codexDevice
            case "anthropic": ompMethod = .anthropic
            default: phase = .ompProvider
            }
        }
    }

    func chooseOmpMethod(_ method: OmpMethod) {
        guard phase == .ompProvider else { return }
        ompMethod = method
        phase = .starting
    }

    var canSubmit: Bool {
        switch phase {
        case .token, .browser(_, true, _, _):
            return !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && input.utf8.count <= 8192 && !input.contains(where: \.isNewline)
        default: return false
        }
    }

    func begin(finished: @escaping (AgentAccount?) -> Void) {
        guard requestID == nil, waiter == nil else { return }
        let token: String?
        switch phase {
        case .starting: token = nil
        case .token where canSubmit:
            token = input.trimmingCharacters(in: .whitespaces)
            input = ""
            phase = .verifying
        default: return
        }

        let connection = model.connection
        if let token, connection.profile.protocolMinor == 83 {
            // This daemon's token request replies with the whole book and has no cancel message.
            waiter = Task {
                let ok: Bool
                if let row {
                    ok = await model.signInAccount(accountID: row.id, token: token)
                } else {
                    ok = await model.addAccount(agent: agent, label: "", token: token)
                }
                guard !Task.isCancelled else { return }
                waiter = nil
                if ok { finished(row) }
                else { refuse(model.accountsProblem ?? "Sign-in could not finish.") }
            }
            return
        }

        let login = row.map { connection.reconnectAccountLogin(accountID: $0.id, method: ompMethod?.rawValue, token: token) }
            ?? connection.startAccountLogin(agent: agent, label: "", method: ompMethod?.rawValue, token: token)
        requestID = login.requestID
        waiter = Task {
            do {
                for try await event in login.events {
                    guard requestID == login.requestID else { return }
                    switch event {
                    case .started(let link, let needsCode, let hint, let userCode):
                        guard phase == .starting || (phase == .verifying && needsCode) else { continue }
                        phase = .browser(link: link, needsCode: needsCode, hint: hint, userCode: userCode)
                    case .finished(let id, let book):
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
                refuse(error.localizedDescription)
            }
        }
    }

    private func refuse(_ message: String) {
        phase = agent == .copilot ? .token(problem: message) : .refused(message)
    }

    func submitCode() {
        guard case .browser(_, true, _, _) = phase, canSubmit, let requestID else { return }
        let code = input
        input = ""
        phase = .verifying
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
