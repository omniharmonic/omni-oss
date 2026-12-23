import XCTest
@testable import OmniVoiceKit

/// Starting the microphone's audio session with a fake session that throws.
@MainActor final class CaptureSessionActivationTests: XCTestCase {
    private final class Session {
        var failures: [Int] = []          // error codes for the next attempts; empty = succeed
        private(set) var log: [String] = []
        var active = false
        func activate() throws {
            log.append("activate")
            if !failures.isEmpty { throw NSError(domain: NSOSStatusErrorDomain, code: failures.removeFirst(), userInfo: [NSLocalizedDescriptionKey: "Session activation failed"]) }
            active = true
        }
        func release() { log.append("release"); active = false }
    }
    private final class Box: @unchecked Sendable {
        private let lock = NSLock(); private var items: [String] = []
        func add(_ item: String) { lock.withLock { items.append(item) } }
        var all: [String] { lock.withLock { items } }
    }

    func testAFirstSuccessTouchesNothingElse() async throws {
        let session = Session(); let notes = Box()
        try await CaptureSessionActivation.run(activate: session.activate, release: session.release, sleep: { _ in notes.add("sleep") }, retried: { notes.add($0.rawValue) })
        XCTAssertEqual(session.log, ["activate"]); XCTAssertTrue(session.active); XCTAssertEqual(notes.all, [])
    }

    func testATransientRefusalIsReleasedWaitedOutAndTriedOnce() async throws {
        // A start right after a stop: the session is still being released ('!act').
        let session = Session(); session.failures = [560_030_580]; let notes = Box()
        try await CaptureSessionActivation.run(activate: session.activate, release: session.release, sleep: { notes.add("sleep \($0)") }, retried: { notes.add($0.rawValue) })
        XCTAssertEqual(session.log, ["activate", "release", "activate"])
        XCTAssertTrue(session.active)
        XCTAssertEqual(notes.all, ["busy", "sleep 0.4 seconds"])
    }

    func testASecondRefusalLeavesTheSessionReleasedAndSaysWhatToDo() async {
        // Something with priority holds audio ('!pri'): the system's text is "Session activation failed".
        let session = Session(); session.failures = [561_017_449, 561_017_449]
        do {
            try await CaptureSessionActivation.run(activate: session.activate, release: session.release, sleep: { _ in })
            XCTFail("must throw")
        } catch let error as CaptureActivationError {
            XCTAssertEqual(error.reason, .insufficientPriority)
            XCTAssertEqual(error.localizedDescription, "The microphone is being used by something else (a call, Siri, dictation or another app). End that, then tap Resume.")
            XCTAssertFalse(error.localizedDescription.contains("Session activation failed"), "the owner reads what to do, not the system's phrase")
        } catch { XCTFail("\(error)") }
        XCTAssertEqual(session.log, ["activate", "release", "activate", "release"], "never more than two attempts, and released last")
        XCTAssertFalse(session.active, "a failed start never leaves the microphone's session on")
    }

    func testBeingStoppedWhileWaitingToRetryEndsAsACancellationWithTheSessionReleased() async {
        let session = Session(); session.failures = [560_030_580]
        do {
            try await CaptureSessionActivation.run(activate: session.activate, release: session.release, sleep: { _ in throw CancellationError() })
            XCTFail("must throw")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(session.log, ["activate", "release"]); XCTAssertFalse(session.active)
    }

    func testReasonsAreFixedWordsFromTheSystemsCodes() {
        func reason(_ code: Int) -> CaptureActivationReason { CaptureSessionActivation.classify(NSError(domain: NSOSStatusErrorDomain, code: code)) }
        XCTAssertEqual(reason(561_017_449), .insufficientPriority)
        XCTAssertEqual(reason(561_145_187), .cannotStartRecording)
        XCTAssertEqual(reason(561_015_905), .cannotStartPlaying)
        XCTAssertEqual(reason(560_030_580), .busy)
        XCTAssertEqual(reason(560_557_684), .notForeground)
        XCTAssertEqual(reason(-50), .other)
        XCTAssertEqual(CaptureSessionActivation.classify(CancellationError()), .other)
        for reason in [CaptureActivationReason.cannotStartRecording, .cannotStartPlaying, .busy, .other, .notForeground, .insufficientPriority] {
            XCTAssertTrue(CaptureActivationError(reason: reason).localizedDescription.contains("Resume"), "every message says how to go on")
        }
    }
}
