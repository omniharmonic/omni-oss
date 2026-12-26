import Foundation
import OmniClient
@testable import OmniCore
import os
import PrismAuth
import PrismTransport
import XCTest

/// Answers by path, so each kind of address can be played without a network. One test at a time.
private final class AddressStub: URLProtocol, @unchecked Sendable {
    typealias Answer = (status: Int, body: String)
    static let answers = OSAllocatedUnfairLock<[String: Answer]>(initialState: [:])
    static let seen = OSAllocatedUnfairLock<[String]>(initialState: [])

    static func session(_ answers: [String: Answer]) -> URLSession {
        self.answers.withLock { $0 = answers }
        seen.withLock { $0 = [] }
        return PrismURLSession.make(requestTimeout: 5) { $0.protocolClasses = [AddressStub.self] }
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let path = request.url!.path
        Self.seen.withLock { $0.append(path) }
        guard let answer = Self.answers.withLock({ $0[path] ?? $0["*"] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(answer.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private func serverRelease(_ version: String) -> (status: Int, body: String) {
    (200, #"{"version":"\#(version)","api":3,"license":"AGPL-3.0-only","source":"https://example.com"}"#)
}

final class ServerProbeTests: XCTestCase {
    private func probe(_ answers: [String: (status: Int, body: String)]) async throws -> ServerProbeResult {
        await LiveServerProbe(session: AddressStub.session(answers)).probe(try ServerOrigin("https://prism.example.com"))
    }
    private let off = (status: 404, body: #"{"error":"not_found"}"#)

    func testAnOmniServerIsReadyWhateverItsVersionAndIsAskedOnce() async throws {
        let result = try await probe(["/api/omni/version": (401, #"{"error":"unauthorized"}"#), "/api/version": serverRelease("0.9.2")])
        XCTAssertEqual(result, .ready)
        XCTAssertEqual(AddressStub.seen.withLock { $0 }, ["/api/omni/version"])
    }

    func testAnOldServerIsTooOldWithOrWithoutTheRoutes() async throws {
        let beforeSetup = try await probe(["/api/omni/version": off, "/api/version": serverRelease("0.9.2")])
        XCTAssertEqual(beforeSetup, .tooOld)
        let noRoutes = try await probe(["/api/omni/version": (403, #"{"error":"forbidden"}"#), "/api/version": serverRelease("0.8.0")])
        XCTAssertEqual(noRoutes, .tooOld)
        let noVersion = try await probe(["/health": (200, #"{"ok":true,"vault":true}"#), "*": (403, #"{"error":"forbidden"}"#)])
        XCTAssertEqual(noVersion, .tooOld)
    }

    func testACurrentServerWithOmniOffIsNotCalledOld() async throws {
        for version in ["0.9.5", "0.9.10", "1.0.0", "a-build-of-my-own"] {
            let result = try await probe(["/api/omni/version": off, "/api/version": serverRelease(version)])
            XCTAssertEqual(result, .omniOff, version)
        }
    }

    func testAnotherWebsiteIsNotAPrismServer() async throws {
        for status in [200, 401, 403, 404] {
            let result = try await probe(["*": (status, "<html>Hello</html>")])
            XCTAssertEqual(result, .unexpected(status: status))
        }
    }

    func testNoAnswerOrAGatewayErrorIsUnreachable() async throws {
        let nothing = try await probe([:])
        XCTAssertEqual(nothing, .unreachable("connection refused"))
        let gateway = try await probe(["*": (502, "Bad gateway")])
        XCTAssertEqual(gateway, .unreachable("HTTP 502"))
    }
}

final class LiveAgentStateTests: XCTestCase {
    private func state(_ answers: [String: (status: Int, body: String)]) async throws -> AgentState {
        let origin = try ServerOrigin("https://prism.example.com")
        let tokens = InMemoryTokenStore()
        try tokens.setToken("pd_" + String(repeating: "A", count: 43), for: origin) // token-shaped, not a credential
        let client = PrismClient(origin: origin, tokenStore: tokens, session: AddressStub.session(answers), userAgent: "test")
        return try await LiveOmniService(client: OmniClient(transport: client)).agentState()
    }

    func testTheHealthAnswerIsRead() async throws {
        for (word, expected) in [("ok", AgentState.ready), ("hermes_not_configured", .notSetUp), ("hermes_auth", .refused), ("hermes_unavailable", .unreachable), ("hermes_timeout", .unreachable), ("internal_error", .ready), ("something_new", .ready)] {
            let result = try await state(["/api/omni/health": (200, #"{"api":1,"hermes":"\#(word)"}"#)])
            XCTAssertEqual(result, expected, word)
        }
    }

    func testOmniOffNeedsMoreThanOneMissingRoute() async throws {
        let off = try await state(["*": (404, #"{"error":"not_found"}"#)])
        XCTAssertEqual(off, .omniOff)
        let onlyHealth = try await state(["/api/omni/health": (404, #"{"error":"not_found"}"#), "/api/omni/version": (200, #"{"api":1,"minClient":"1.0"}"#)])
        XCTAssertEqual(onlyHealth, .ready)
    }

    func testSomeoneElsesAccountIsToldOnlyThat() async throws {
        let result = try await state(["*": (403, #"{"error":"forbidden"}"#)])
        XCTAssertEqual(result, .notOwner)
        let guide = try XCTUnwrap(SetupGuide(result))
        XCTAssertNil(guide.phrase)
        XCTAssertFalse((guide.title + guide.message).lowercased().contains("agent"))
    }
}

private final class FakeAgentHealth: AgentHealthService, @unchecked Sendable {
    private let lock = NSLock()
    private var results: [Result<AgentState, any Error>]
    init(_ results: Result<AgentState, any Error>...) { self.results = results }
    func agentState() async throws -> AgentState {
        try lock.withLock { results.count > 1 ? results.removeFirst() : results[0] }.get()
    }
}

@MainActor
final class AgentCheckTests: XCTestCase {
    func testOnlyTheServersOwnAnswerPutsUpANotice() async {
        let check = AgentCheck(service: FakeAgentHealth(.failure(PrismError.unreachable("timed out")), .success(.notSetUp), .failure(PrismError.unreachable("timed out")), .success(.ready)), sink: ErrorSink {})
        await check.check()
        XCTAssertNil(check.guide, "a check that failed never stops a server that may be healthy")
        await check.check()
        XCTAssertEqual(check.guide?.phrase, "set up Omni")
        await check.check()
        XCTAssertEqual(check.state, .notSetUp, "a failed retry does not pretend it is fixed")
        let cameBack = await check.check()
        XCTAssertTrue(cameBack)
        XCTAssertNil(check.guide)
    }

    func testASignInThatEndedGoesBackToSignIn() async {
        var signedOut = false
        let check = AgentCheck(service: FakeAgentHealth(.failure(PrismError.signedOut)), sink: ErrorSink { signedOut = true })
        await check.check()
        XCTAssertTrue(signedOut)
    }

    func testOnlyAnAgentThatMayComeBackLeavesTheAppUsable() {
        for state in [AgentState.omniOff, .notSetUp, .notOwner] { XCTAssertTrue(state.stopsEverything) }
        for state in [AgentState.ready, .refused, .unreachable] { XCTAssertFalse(state.stopsEverything) }
        XCTAssertNil(SetupGuide(.ready))
    }

    func testEachServerProblemSaysWhatToDo() {
        XCTAssertNil(SetupGuide(.tooOld).phrase)
        XCTAssertTrue(SetupGuide(.tooOld).message.contains("install line"))
        XCTAssertTrue(SetupGuide(.tooOld).offersDownload)
        XCTAssertEqual(SetupGuide(ServerProblem.omniOff).phrase, "set up Omni")
        XCTAssertNil(SetupGuide(.notPrism).phrase)
        XCTAssertEqual(SetupGuide.downloadURL.absoluteString, "https://prism.pub/download/")
    }
}
