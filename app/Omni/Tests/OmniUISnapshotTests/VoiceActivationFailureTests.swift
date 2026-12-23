import OmniClient
import OmniCore
@testable import OmniUI
import OmniVoiceKit
import XCTest

/// The microphone would not start (the iPhone's "Session activation failed"), a start during a stop, and
/// closing then reopening voice at once: what the owner sees, what is logged, and that Resume works.
@MainActor final class VoiceActivationFailureTests: XCTestCase {
    private final class Events: @unchecked Sendable {
        private let lock = NSLock(); private var items: [VoiceDiagnosticEvent] = []
        func add(_ event: VoiceDiagnosticEvent) { lock.withLock { items.append(event) } }
        var all: [VoiceDiagnosticEvent] { lock.withLock { items } }
    }
    private func device(_ events: Events) -> ConversationDevice {
        let preferences = ReplySpeechPreferences(defaults: UserDefaults(suiteName: "VoiceActivation." + UUID().uuidString)!)
        preferences.appleOnly = true
        return ConversationDevice(speech: ConversationSpeech(output: ConversationSpeechTests.Output(), diagnostic: { _ in }), replyPreferences: preferences, diagnostic: { events.add($0) })
    }

    func testARefusedMicrophoneIsExplainedLoggedAndResumeStartsListening() async {
        let events = Events(); let device = device(events)
        var refused = true; var attempts = 0
        device.captureStartOverride = {
            attempts += 1
            if refused { throw CaptureActivationError(reason: .insufficientPriority) }
        }
        let voice = VoiceConversation(audio: device)
        await voice.start()
        XCTAssertEqual(voice.state, .paused, "paused, with the microphone released")
        XCTAssertEqual(voice.problem, "The microphone is being used by something else (a call, Siri, dictation or another app). End that, then tap Resume.")
        XCTAssertEqual(events.all.filter { $0.rawValue.hasPrefix("captureActivation") }, [.captureActivationInsufficientPriority], "the reason is in the voice log")
        XCTAssertTrue(voice.canStart(withDraft: ""), "Resume is offered")
        // The owner ends the call and taps Resume.
        refused = false
        await voice.start()
        XCTAssertEqual(voice.state, .listening); XCTAssertNil(voice.problem); XCTAssertEqual(attempts, 2)
        voice.cancel()
    }

    func testEveryReasonHasItsOwnLogEvent() {
        let all: [CaptureActivationReason] = [.insufficientPriority, .cannotStartRecording, .cannotStartPlaying, .busy, .notForeground, .other]
        XCTAssertEqual(Set(all.map { ConversationDevice.activationEvent($0) }).count, all.count)
        XCTAssertTrue(all.allSatisfy { ConversationDevice.activationEvent($0).rawValue.hasPrefix("captureActivation") })
    }

    func testAStopWhileTheMicrophoneIsStillStartingCancelsThatStartAndTheNextOneWorks() async {
        let events = Events(); let device = device(events)
        var gate: CheckedContinuation<Void, Never>?
        var slow = true
        device.captureStartOverride = { if slow { await withCheckedContinuation { gate = $0 } } }
        let voice = VoiceConversation(audio: device)
        let starting = Task { await voice.start() }
        for _ in 0..<2000 where gate == nil { await Task.yield() }
        XCTAssertNotNil(gate); XCTAssertEqual(voice.state, .preparing)
        voice.cancel()                      // the panel was closed while the microphone was still starting
        XCTAssertEqual(voice.state, .off)
        gate?.resume(); await starting.value
        XCTAssertEqual(voice.state, .off, "the stale start cannot bring a closed session back to listening")
        XCTAssertNil(voice.problem, "a start that was cancelled is not a failure")
        // Reopened at once (close, toggle a setting, open again).
        slow = false
        await voice.start()
        XCTAssertEqual(voice.state, .listening); XCTAssertNil(voice.problem)
        XCTAssertTrue(events.all.filter { $0.rawValue.hasPrefix("captureActivation") }.isEmpty)
        voice.cancel()
    }

    func testClosingAndReopeningRepeatedlyNeverLeavesAStartRunning() async {
        let events = Events(); let device = device(events)
        var running = 0, maxRunning = 0
        device.captureStartOverride = {
            running += 1; maxRunning = max(maxRunning, running)
            await Task.yield()
            running -= 1
        }
        let voice = VoiceConversation(audio: device)
        for _ in 0..<5 {
            let start = Task { await voice.start() }
            await Task.yield()
            voice.cancel()
            await start.value
            XCTAssertEqual(voice.state, .off)
        }
        await voice.start()
        XCTAssertEqual(voice.state, .listening)
        XCTAssertEqual(maxRunning, 1, "starts never overlap")
        voice.cancel()
    }
}
