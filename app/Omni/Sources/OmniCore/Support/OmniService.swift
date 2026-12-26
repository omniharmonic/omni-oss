import Foundation
import OmniClient
import PrismAuth
import PrismTransport

/// The gateway calls the app makes. `OmniClient` is the live implementation; tests use a
/// fake, so every view model is exercised without a server.
public protocol OmniService: Sendable {
    func threads(states: [ThreadState], search: String?, includeArchived: Bool) async throws -> ThreadList
    func createThread(_ new: NewThread) async throws -> CreatedThread
    func thread(_ id: String) async throws -> ThreadDetail
    func acknowledgeThreadRead(_ id: String, through sequence: Int) async throws -> Bool
    func updateThread(_ id: String, _ patch: ThreadPatch) async throws -> OmniThread
    func startTurn(threadID: String, text: String, spoken: Bool, idempotencyKey: IdempotencyKey) async throws -> TurnStart
    func cancelTurn(_ turnID: String) async throws -> TurnCancellation
    func threadStream(threadID: String, after: Int) -> AsyncThrowingStream<ThreadStreamUpdate, any Error>
    func notices() -> AsyncThrowingStream<NoticeStreamUpdate, any Error>
    func approvals(status: ApprovalStatus?) async throws -> [Approval]
    func approval(_ id: String) async throws -> Approval
    func editApproval(shown: Approval, payload: JSONValue) async throws -> ApprovalEdit
    func decide(shown: Approval, _ decision: ApprovalDecisionKind, feedback: String?, idempotencyKey: IdempotencyKey) async throws -> ApprovalDecision
    func jobs() async throws -> [OmniJob]
    func job(_ id: String, _ action: JobAction) async throws -> OmniJob
    func tasks(cursor: String?) async throws -> OmniTasksPage
    func today(date: String) async throws -> OmniToday
    /// The models one conversation may be switched to (the server's allowlist).
    func models() async throws -> ModelMenu
    /// Choose one conversation's model; nil = the agent's default. Never changes that default.
    func setThreadModel(_ id: String, _ choice: ModelChoice?) async throws -> OmniThread
    /// Change the agent's default model everywhere (Settings → Default Model).
    func setDefaultModel(_ choice: ModelChoice) async throws -> DefaultModelChange
    /// Send a message with pictures (`attachmentIDs`: uploads from ``uploadImage(_:filename:)``).
    func startTurn(threadID: String, text: String, spoken: Bool, attachmentIDs: [String], idempotencyKey: IdempotencyKey) async throws -> TurnStart
    /// Upload one picture (already a JPEG of at most 2048 px) for a message.
    func uploadImage(_ data: Data, filename: String) async throws -> OmniUpload
    /// Upload one document (PDF, Office, text) from a local file for a message.
    func uploadFile(_ url: URL, filename: String) async throws -> OmniUpload
    /// The bytes of an uploaded picture, for a thumbnail.
    func uploadData(_ id: String) async throws -> Data
    /// Remove an upload that was not sent.
    func deleteUpload(_ id: String) async throws
    /// One file of an email draft: the server's copy, already checked against the sha256 the draft's digest covers.
    func approvalAttachment(approval: Approval, attachment: DraftAttachment) async throws -> Data
}

public extension OmniService {
    func acknowledgeThreadRead(_ id: String, through sequence: Int) async throws -> Bool { false }
    func tasks(cursor: String?) async throws -> OmniTasksPage {
        throw PrismError.invalidRequest("Task pagination is unavailable in this service.")
    }
    /// A service without attachments sends plain messages and refuses the rest.
    func startTurn(threadID: String, text: String, spoken: Bool, attachmentIDs: [String], idempotencyKey: IdempotencyKey) async throws -> TurnStart {
        guard attachmentIDs.isEmpty else { throw PrismError.invalidRequest("Attachments are unavailable in this service.") }
        return try await startTurn(threadID: threadID, text: text, spoken: spoken, idempotencyKey: idempotencyKey)
    }
    func uploadImage(_ data: Data, filename: String) async throws -> OmniUpload {
        throw PrismError.invalidRequest("Attachments are unavailable in this service.")
    }
    func uploadFile(_ url: URL, filename: String) async throws -> OmniUpload {
        throw PrismError.invalidRequest("Attachments are unavailable in this service.")
    }
    func uploadData(_ id: String) async throws -> Data {
        throw PrismError.invalidRequest("Attachments are unavailable in this service.")
    }
    func deleteUpload(_ id: String) async throws {}
    func approvalAttachment(approval: Approval, attachment: DraftAttachment) async throws -> Data {
        throw PrismError.invalidRequest("Attachments are unavailable in this service.")
    }
    /// A service without the picker offers none.
    func models() async throws -> ModelMenu { ModelMenu(enabled: false, models: [], hermesDefault: nil) }
    func setThreadModel(_ id: String, _ choice: ModelChoice?) async throws -> OmniThread {
        throw PrismError.invalidRequest("Choosing a model is unavailable in this service.")
    }
    func setDefaultModel(_ choice: ModelChoice) async throws -> DefaultModelChange {
        throw PrismError.invalidRequest("Changing the default model is unavailable in this service.")
    }
}

/// Optional native registration capability; sample services do not register with Apple.
public protocol NativePushService: Sendable {
    /// `preview` nil: not chosen on this device — the server's stored value or default applies.
    func registerPush(token: String, environment: String, preview: String?) async throws -> Bool
    func unregisterPush() async throws
}

/// `OmniClient` behind ``OmniService``.
public struct LiveOmniService: OmniService, NativePushService, AgentHealthService {
    public let client: OmniClient

    public init(client: OmniClient) {
        self.client = client
    }

    public func registerPush(token: String, environment: String, preview: String?) async throws -> Bool { try await client.registerPush(token: token, environment: environment, preview: preview) }
    public func unregisterPush() async throws { try await client.unregisterPush() }

    public func agentState() async throws -> AgentState {
        struct Health: Decodable { let hermes: String }
        do {
            let health: Health = try await client.transport.send(.get("/api/omni/health"))
            return AgentState(hermes: health.hermes)
        } catch let error as PrismError where error.httpStatus == 403 && error.serverCode == "forbidden" {
            return .notOwner
        } catch let error as PrismError where error.httpStatus == 404 {
            // Omni is off only when nothing of it answers, not when this one route is missing.
            do { _ = try await client.version() } catch let error as PrismError where error.httpStatus == 404 { return .omniOff }
            return .ready
        }
    }

    public func threads(states: [ThreadState], search: String?, includeArchived: Bool) async throws -> ThreadList {
        try await client.threads(states: states, search: search, includeArchived: includeArchived)
    }
    public func createThread(_ new: NewThread) async throws -> CreatedThread { try await client.createThread(new) }
    public func thread(_ id: String) async throws -> ThreadDetail { try await client.thread(id) }
    public func acknowledgeThreadRead(_ id: String, through sequence: Int) async throws -> Bool { try await client.acknowledgeThreadRead(id, through: sequence) }
    public func updateThread(_ id: String, _ patch: ThreadPatch) async throws -> OmniThread { try await client.updateThread(id, patch) }
    public func models() async throws -> ModelMenu { try await client.models() }
    public func setThreadModel(_ id: String, _ choice: ModelChoice?) async throws -> OmniThread { try await client.setThreadModel(id, choice) }
    public func setDefaultModel(_ choice: ModelChoice) async throws -> DefaultModelChange { try await client.setDefaultModel(choice) }
    public func startTurn(threadID: String, text: String, spoken: Bool, idempotencyKey: IdempotencyKey) async throws -> TurnStart {
        try await client.startTurn(threadID: threadID, text: text, spoken: spoken, idempotencyKey: idempotencyKey)
    }
    public func startTurn(threadID: String, text: String, spoken: Bool, attachmentIDs: [String], idempotencyKey: IdempotencyKey) async throws -> TurnStart {
        try await client.startTurn(threadID: threadID, text: text, spoken: spoken, attachmentIDs: attachmentIDs, idempotencyKey: idempotencyKey)
    }
    public func uploadImage(_ data: Data, filename: String) async throws -> OmniUpload { try await client.uploadImage(data, filename: filename) }
    public func uploadFile(_ url: URL, filename: String) async throws -> OmniUpload { try await client.uploadFile(at: url, filename: filename) }
    public func uploadData(_ id: String) async throws -> Data { try await client.upload(id: id) }
    public func deleteUpload(_ id: String) async throws { try await client.deleteUpload(id: id) }
    public func approvalAttachment(approval: Approval, attachment: DraftAttachment) async throws -> Data {
        try await client.approvalAttachment(approval: approval, attachment: attachment)
    }
    public func cancelTurn(_ turnID: String) async throws -> TurnCancellation { try await client.cancelTurn(turnID) }
    public func threadStream(threadID: String, after: Int) -> AsyncThrowingStream<ThreadStreamUpdate, any Error> {
        client.threadStream(threadID: threadID, after: after)
    }
    public func notices() -> AsyncThrowingStream<NoticeStreamUpdate, any Error> { client.notices() }
    public func approvals(status: ApprovalStatus?) async throws -> [Approval] { try await client.approvals(status: status) }
    public func approval(_ id: String) async throws -> Approval { try await client.approval(id) }
    public func editApproval(shown: Approval, payload: JSONValue) async throws -> ApprovalEdit {
        try await client.editApproval(shown: shown, payload: payload)
    }
    public func decide(shown: Approval, _ decision: ApprovalDecisionKind, feedback: String?, idempotencyKey: IdempotencyKey) async throws -> ApprovalDecision {
        try await client.decide(shown: shown, decision, feedback: feedback, idempotencyKey: idempotencyKey)
    }
    public func jobs() async throws -> [OmniJob] { try await client.jobs() }
    public func job(_ id: String, _ action: JobAction) async throws -> OmniJob { try await client.job(id, action) }
    public func tasks(cursor: String?) async throws -> OmniTasksPage { try await client.tasks(cursor: cursor) }
    public func today(date: String) async throws -> OmniToday { try await client.today(date: date) }
}

/// Sign-in and sign-out for one server. The live one is `DeviceSignIn` + the platform's
/// browser leg.
public protocol SessionAuth: Sendable {
    /// Is a token stored? (Says nothing about whether the server still accepts it.)
    var hasToken: Bool { get }
    /// Only ever called from a person's press: every run registers a device on the server.
    func signIn(label: String) async throws
    func signOut() async -> SignOutResult
}

/// What a first, credential-free look at a server address found.
public enum ServerProbeResult: Sendable, Equatable {
    /// A Prism Server with the Omni module on.
    case ready
    /// It answered, but Omni is off there (every `/api/omni/*` route is a 404).
    case omniOff
    /// A Prism Server from before Omni.
    case tooOld
    /// It answered something that is not a Prism Server's answer.
    case unexpected(status: Int)
    /// No answer at all.
    case unreachable(String)
}

public protocol ServerProbe: Sendable {
    func probe(_ origin: ServerOrigin) async -> ServerProbeResult
}

/// Where the server address is remembered between launches. Never a secret: the token
/// lives in the Keychain.
public protocol SettingsStore: Sendable {
    func serverURL() -> String?
    func setServerURL(_ value: String?)
}

/// Everything bound to one server origin.
public struct ServerEnvironment: Sendable {
    public let service: any OmniService
    public let auth: any SessionAuth

    public init(service: any OmniService, auth: any SessionAuth) {
        self.service = service
        self.auth = auth
    }
}

/// Builds the environment for an origin. `onSignedOut` must be called when the server has
/// confirmed the token dead.
public typealias EnvironmentFactory = @MainActor (ServerOrigin, _ onSignedOut: @escaping @Sendable () async -> Void) -> ServerEnvironment
