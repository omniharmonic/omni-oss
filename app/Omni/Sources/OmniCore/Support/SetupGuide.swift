import Foundation

/// The server answered, but Omni cannot be used with it yet.
public enum ServerProblem: Equatable, Sendable {
    case notPrism
    case tooOld
    case omniOff
}

/// How the signed-in server's agent is doing (`GET /api/omni/health`).
public enum AgentState: Equatable, Sendable {
    case ready
    /// Omni was switched off on the server.
    case omniOff
    /// The server has no agent to talk to.
    case notSetUp
    /// The agent refused the server.
    case refused
    /// The agent does not answer (it may be restarting).
    case unreachable
    /// This account is not the server's owner. Nothing about the server is said.
    case notOwner

    /// The health answer's `hermes` word. One this version does not know never stops anyone.
    public init(hermes: String) {
        switch hermes {
        case "hermes_not_configured": self = .notSetUp
        case "hermes_auth": self = .refused
        case "hermes_unavailable", "hermes_timeout": self = .unreachable
        default: self = .ready
        }
    }

    /// Nothing in the app can work: a whole screen. The others only get a banner.
    public var stopsEverything: Bool { self == .omniOff || self == .notSetUp || self == .notOwner }
}

/// What a person is told when something is missing, and what to do about it.
public struct SetupGuide: Equatable, Sendable {
    /// Where Prism Server is downloaded.
    public static let downloadURL = URL(string: "https://prism.pub/download/")!
    /// The first server release Omni was made for.
    public static let minimumServerVersion = "0.9.5"
    /// What to ask Claude Code on the Mac.
    public static let setUpOmni = "set up Omni"

    public let symbol: String
    public let title: String
    public let message: String
    /// Words to type or say on the Mac, shown on their own so they can be read across and copied.
    public var phrase: String?
    public var offersDownload = false

    public init(_ problem: ServerProblem) {
        switch problem {
        case .notPrism:
            symbol = "questionmark.circle"
            title = "Not a Prism Server"
            message = "Something answered at this address, but it isn't a Prism Server. Check the address."
        case .tooOld:
            symbol = "arrow.down.circle"
            title = "Update Prism Server"
            message = "This Prism Server is too old for Omni. On the Mac that runs it, open Terminal and paste the install line from the download page again. It updates what is there and keeps your data."
            offersDownload = true
        case .omniOff:
            self = SetupGuide.omniOff
        }
    }

    /// nil when there is nothing to say.
    public init?(_ state: AgentState) {
        switch state {
        case .ready: return nil
        case .omniOff: self = SetupGuide.omniOff
        case .notSetUp:
            self.init(symbol: "sparkles", title: "Set up your agent", message: "Prism Server is running, but no agent is connected to it yet. On your Mac, ask Claude Code to:", phrase: Self.setUpOmni)
        case .refused:
            self.init(symbol: "exclamationmark.triangle", title: "Your agent isn't connected", message: "On your Mac, ask Claude Code to:", phrase: Self.setUpOmni)
        case .unreachable:
            self.init(symbol: "exclamationmark.triangle", title: "Your agent isn't answering", message: "It may be restarting. If this stays, on your Mac ask Claude Code to:", phrase: Self.setUpOmni)
        case .notOwner:
            self.init(symbol: "person.crop.circle.badge.xmark", title: "This account can't use Omni", message: "Omni is for the server's owner. Sign out, then sign in with the owner's account.", phrase: nil)
        }
    }

    private static let omniOff = SetupGuide(symbol: "sparkles", title: "Set up Omni", message: "This Prism Server is running, but Omni isn't set up on it yet. On your Mac, ask Claude Code to:", phrase: setUpOmni)

    private init(symbol: String, title: String, message: String, phrase: String?) {
        self.symbol = symbol
        self.title = title
        self.message = message
        self.phrase = phrase
    }
}
