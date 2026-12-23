import Foundation

/// Holds a tap until authentication, privacy unlock and the destination view are ready.
public struct ExternalNavigationQueue: Sendable {
    private var pending: Destination?
    private var focusedCard: String?
    private var focusedApproval: String?
    private var focusedSpeakers: String?
    public init() {}
    @discardableResult public mutating func receive(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "omni", url.user == nil, url.password == nil,
              url.port == nil, url.query == nil, url.fragment == nil,
              let host = url.host, ["thread", "approval", "nudge", "card", "speakers"].contains(host),
              url.pathComponents.count == 2 else { return false }
        let id = url.pathComponents[1]
        guard !id.isEmpty, id.utf8.count <= 256,
              id.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil else { return false }
        pending = host == "thread" ? .thread(id) : .needsYou
        focusedCard = host == "card" ? id : nil
        focusedApproval = host == "approval" ? id : nil
        focusedSpeakers = host == "speakers" ? id : nil
        return true
    }
    public mutating func take(signedIn: Bool, unlocked: Bool, navigationReady: Bool) -> Destination? {
        guard signedIn, unlocked, navigationReady else { return nil }
        defer { pending = nil }
        return pending
    }
    /// The card a notification tap named (after `take` delivered Needs you). Consumed once.
    public mutating func takeFocusedCard() -> String? {
        defer { focusedCard = nil }
        return focusedCard
    }
    /// The speaker review a notification tap named (`omni://speakers/<id>`). Consumed once.
    public mutating func takeFocusedSpeakers() -> String? {
        defer { focusedSpeakers = nil }
        return focusedSpeakers
    }
    /// The approval a notification tap named (`omni://approval/<id>`). Consumed once.
    public mutating func takeFocusedApproval() -> String? {
        defer { focusedApproval = nil }
        return focusedApproval
    }
}

/// Contextual sources preserve the server and explicit primary vault at the receiver.
public struct PrismSourceLink: Equatable, Sendable {
    public let native: URL?
    public let web: URL
    public init?(web text: String?, noteID: String?) {
        guard let text, let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil, url.user == nil, url.password == nil else { return nil }
        if let noteID, noteID.utf8.count <= 128, url.scheme?.lowercased() == "https",
           url.query == nil, url.fragment == nil, url.pathComponents.count == 3,
           ["page", "collab"].contains(url.pathComponents[1]), url.pathComponents[2] == noteID,
           noteID.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil {
            var origin = URLComponents(url: url, resolvingAgainstBaseURL: false)!
            origin.path = ""; origin.query = nil; origin.fragment = nil
            var target = URLComponents()
            target.scheme = "prism"; target.host = "source"; target.path = "/\(noteID)"
            target.queryItems = [URLQueryItem(name: "server", value: origin.string), URLQueryItem(name: "vault", value: "primary")]
            native = target.url
            var browser = URLComponents(url: url, resolvingAgainstBaseURL: false)!
            browser.queryItems = [URLQueryItem(name: "vault", value: "primary")]
            web = browser.url!
        } else { native = nil; web = url }
    }
}
