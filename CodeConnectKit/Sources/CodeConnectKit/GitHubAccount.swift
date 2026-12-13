import Foundation

/// The Integrations page's GitHub group, in the words both apps say it in.
public enum IntegrationsWords {
    public static let github = "GitHub"
    public static let githubLine =
        "Create PR and Merge use gh on the session’s home computer. CodeConnect never signs in to GitHub itself."
}

/// Who a computer's `gh` is signed in as on github.com, as `github_account` answers (minor 90), and the words the
/// Integrations page says it in.
public enum GitHubAccount: Sendable, Hashable {
    case signedIn(login: String)
    case signedOut
    /// No `gh` on the computer.
    case missing
    /// GitHub did not answer, or asked to wait.
    case unknown

    /// Who it is signed in as; nil when it is not.
    public var login: String? {
        if case .signedIn(let login) = self { login } else { nil }
    }

    /// The state, in the agents' sign-in words.
    public var words: String {
        switch self {
        case .signedIn: "Signed in"
        case .signedOut: "Not signed in"
        case .missing: "Not installed"
        case .unknown: "Not known"
        }
    }

    /// What to do about a state that is not signed in; nil when signed in.
    public var reason: [Phrase]? {
        switch self {
        case .signedIn: nil
        case .signedOut: [.words("Run "), .command("gh auth login"), .words(" there.")]
        case .missing: [.words("Install gh from cli.github.com.")]
        case .unknown: [.words("GitHub didn’t answer.")]
        }
    }

    /// The reason as one plain sentence, for a surface that cannot draw a command as code.
    public var reasonSentence: String? {
        reason?.map { phrase in
            switch phrase {
            case .words(let words), .command(let words): words
            }
        }.joined()
    }

    /// A piece of a reason: plain words, or a command to type, drawn as code.
    public enum Phrase: Sendable, Hashable {
        case words(String)
        case command(String)
    }

    /// An answer's state and login. A signed-in answer with no login, a state for a repository, and a state this build
    /// does not name are no answer: not known.
    init(gh: RunGit.GhState, login: String?) {
        switch (gh, login) {
        case (.signedIn, let login?): self = .signedIn(login: login)
        case (.signedOut, _): self = .signedOut
        case (.missing, _): self = .missing
        default: self = .unknown
        }
    }
}
