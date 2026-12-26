import Foundation
import Observation

/// A service that can say whether the agent behind the server is set up and answering.
public protocol AgentHealthService: Sendable {
    func agentState() async throws -> AgentState
}

/// Asks after sign-in whether the agent is there, and again on Try Again, on return to the app,
/// and while a banner is up. A check that does not get through changes nothing: only the server's
/// own answer puts a notice on screen.
@MainActor
@Observable
public final class AgentCheck {
    public private(set) var state: AgentState = .ready
    public private(set) var isChecking = false

    private let service: any AgentHealthService
    private let sink: ErrorSink

    public init(service: any AgentHealthService, sink: ErrorSink) {
        self.service = service
        self.sink = sink
    }

    public var guide: SetupGuide? { SetupGuide(state) }

    /// True when the agent has just come back.
    @discardableResult
    public func check() async -> Bool {
        guard !isChecking else { return false }
        isChecking = true
        defer { isChecking = false }
        do {
            let old = state
            state = try await service.agentState()
            return old != .ready && state == .ready
        } catch {
            _ = sink.describe(error, reading: true) // a sign-in that ended goes back to sign-in
            return false
        }
    }
}
