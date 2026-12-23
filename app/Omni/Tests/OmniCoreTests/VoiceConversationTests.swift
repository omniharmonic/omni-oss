import XCTest
@testable import OmniCore

@MainActor final class VoiceConversationTests: XCTestCase {
    final class Audio: ConversationAudio {
        var activity: (@MainActor (VoiceActivityEvent) -> Void)?
        func configureActivity(enabled: Bool, receive: @escaping @MainActor (VoiceActivityEvent) -> Void) { activity = enabled ? receive : nil }
        var gate: CheckedContinuation<Void, Never>?
        var finishGate: CheckedContinuation<String, Never>?
        var wait = false
        var waitForTranscript = false
        var playbackGate: CheckedContinuation<Void, Never>?
        var holdPlayback = false
        var recognized = "  What is next?  "
        var failFinish = false
        var starts = 0
        var failStart = false
        var cancelled = 0
        var speech: [String] = []
        var cues: [VoiceCue] = []
        var cuePhrases: [String] = []
        /// Speech and cues in the order they reached the device.
        var events: [String] = []
        func start() async throws {
            starts += 1
            if wait { await withCheckedContinuation { gate = $0 } }
            if failStart { throw NSError(domain: "fixture", code: 1) }
        }
        func finish() async throws -> String {
            if waitForTranscript { return await withCheckedContinuation { finishGate = $0 } }
            if failFinish { throw NSError(domain: "transcription", code: 1) }
            return recognized
        }
        func cancel() { cancelled += 1 }
        func speak(_ text: String) { speech.append(text); events.append("speak:\(text)") }
        func speakCue(_ cue: VoiceCue, phrase: String) { cues.append(cue); cuePhrases.append(phrase); events.append("cue:\(phrase)") }
        func waitForPlayback() async {
            if holdPlayback { await withCheckedContinuation { playbackGate = $0 } }
        }
        func silence() {}
    }
    func testLifecycleCancelsPendingPermissionAndLateSuccessCannotListen() async {
        let audio = Audio(); audio.wait = true
        let voice = VoiceConversation(audio: audio)
        let pending = Task { await voice.start() }
        while audio.gate == nil { await Task.yield() }
        XCTAssertEqual(voice.state, .preparing)
        await voice.start()
        XCTAssertEqual(audio.starts, 1)
        voice.cancel()
        audio.gate?.resume(); await pending.value
        XCTAssertEqual(voice.state, .off)
        XCTAssertGreaterThanOrEqual(audio.cancelled, 2)
    }
    func testCancelThenRestartWaitsForOldSuccessOrFailureWithoutStaleCleanup() async {
        for fails in [false, true] {
            let audio = Audio(); audio.wait = true; audio.failStart = fails
            let voice = VoiceConversation(audio: audio)
            let old = Task { await voice.start() }
            while audio.gate == nil { await Task.yield() }
            voice.cancel()
            let cancelled = audio.cancelled
            XCTAssertFalse(voice.canStart)
            await voice.start() // restart is deliberately unavailable until preparation settles
            XCTAssertEqual(audio.starts, 1)
            audio.gate?.resume(); await old.value
            XCTAssertEqual(audio.cancelled, cancelled)
            XCTAssertTrue(voice.canStart)
            audio.wait = false; audio.failStart = false
            await voice.start()
            XCTAssertEqual(voice.state, .listening)
            XCTAssertEqual(audio.starts, 2)
        }
    }
    func testManualPrivacyLockStopsCaptureAndSpeechWithoutUnmounting() async {
        let audio = Audio(); let voice = VoiceConversation(audio: audio)
        await voice.start()
        XCTAssertEqual(voice.state, .listening)
        voice.setPrivacyLocked(true)
        XCTAssertEqual(voice.state, .off)
        XCTAssertFalse(voice.canStart)
        var submitted = false
        await voice.finish { _ in submitted = true; return true }
        await voice.start()
        XCTAssertFalse(submitted)
        XCTAssertEqual(audio.starts, 1)
        voice.setPrivacyLocked(false)
        XCTAssertEqual(voice.state, .off) // unlocking never resumes capture
        await voice.start()
        XCTAssertEqual(audio.starts, 2)
    }
    func testCaptureTimeoutCanTranscribeIntoDraftWithoutStartingSpokenAnswer() async {
        let audio = Audio(); let voice = VoiceConversation(audio: audio)
        await voice.start()
        var draft = ""
        await voice.finish(submit: false) { draft = $0; return true }
        XCTAssertEqual(draft, "What is next?")
        XCTAssertEqual(voice.state, .paused)
        voice.consume([.streamingText(id: "old", text: "Old answer.", isFinal: true)], running: false)
        XCTAssertTrue(audio.speech.isEmpty)
    }
    func testCancelledTranscriptionCannotSubmitLateRecognizedText() async {
        let audio = Audio(); audio.waitForTranscript = true
        let voice = VoiceConversation(audio: audio)
        await voice.start()
        var sent = false
        let pending = Task { await voice.finish { _ in sent = true; return true } }
        while audio.finishGate == nil { await Task.yield() }
        voice.cancel()
        audio.finishGate?.resume(returning: "Late text")
        await pending.value
        XCTAssertFalse(sent)
        XCTAssertEqual(voice.state, .off)
    }
    func testCompletedAssistantBlocksAreNotRepeatedOnReplay() async {
        let audio = Audio(); let voice = VoiceConversation(audio: audio)
        await voice.start()
        var submitted = ""
        await voice.finish { submitted = $0; return true }
        XCTAssertEqual(submitted, "What is next?")
        voice.consume([.streamingText(id: "b1", text: "First answer. More", isFinal: false)], running: true)
        voice.consume([.streamingText(id: "b1", text: "First answer. More", isFinal: false)], running: true)
        XCTAssertEqual(audio.speech, ["First answer."], "Only completed sentences are spoken while streaming, once")
        let completed: [TimelineItem] = [.streamingText(id: "b1", text: "First answer. More detail.", isFinal: true)]
        voice.consume(completed, running: false)
        voice.consume(completed, running: false)
        XCTAssertEqual(audio.speech, ["First answer.", "More detail."])
        voice.cancel()
        voice.consume([.streamingText(id: "b2", text: "Late answer.", isFinal: true)], running: false)
        XCTAssertEqual(audio.speech.count, 2)
    }
    func testPreviousAnswerBaselineIsNotReadAsNewVoiceResponse() async {
        let audio = Audio(); let voice = VoiceConversation(audio: audio)
        await voice.start()
        let previous: [TimelineItem] = [.streamingText(id: "old", text: "Old answer.", isFinal: true)]
        await voice.finish { _ in
            voice.consume(previous, running: false)
            return true
        }
        voice.consume([.streamingText(id: "old", text: "New answer.", isFinal: true)], running: false)
        XCTAssertEqual(audio.speech, ["New answer."])
    }
    func testThinkingPausesNeverFinishOrSubmit() async {
        let audio = Audio(); let voice = VoiceConversation(audio: audio)
        await voice.start()
        // Simulated idle observation at 2/5/10/20 seconds has no endpoint action.
        for _ in [2, 5, 10, 20] {
            voice.consume([], running: false)
            await Task.yield()
            XCTAssertEqual(voice.state, .listening)
            XCTAssertNil(audio.finishGate)
            XCTAssertEqual(voice.transcript, "")
        }
    }
    func testCompletedAgentWaitsForPlaybackThenListens() async {
        let audio = Audio(); audio.holdPlayback = true
        let voice = VoiceConversation(audio: audio)
        voice.canAutomaticallyListen = { true }
        await voice.start(); await voice.finish { _ in true }
        voice.consume([.streamingText(id: "a", text: "First sentence.", isFinal: false)], running: true)
        await Task.yield()
        XCTAssertEqual(audio.starts, 1, "Sentence gaps cannot resume capture")
        voice.agentDidComplete([.streamingText(id: "a", text: "First sentence. Final.", isFinal: true)])
        while audio.playbackGate == nil { await Task.yield() }
        XCTAssertEqual(voice.state, .speaking); XCTAssertEqual(audio.starts, 1)
        audio.playbackGate?.resume()
        while audio.starts == 1 { await Task.yield() }
        XCTAssertEqual(voice.state, .listening)
        XCTAssertEqual(audio.speech, ["First sentence.", "Final."])
    }
    func testEndMuteAndPrivacyPreventLatePlaybackRestart() async {
        for action in 0..<3 {
            let audio = Audio(); audio.holdPlayback = true
            let voice = VoiceConversation(audio: audio)
            voice.canAutomaticallyListen = { true }
            await voice.start(); await voice.finish { _ in true }
            voice.agentDidComplete([]) // Fast, empty completion still has a boundary.
            while audio.playbackGate == nil { await Task.yield() }
            if action == 0 { voice.cancel() }
            else if action == 1 { voice.pause() }
            else { voice.setPrivacyLocked(true) }
            audio.playbackGate?.resume()
            for _ in 0..<10 { await Task.yield() }
            XCTAssertEqual(audio.starts, 1)
            XCTAssertEqual(voice.state, action == 1 ? .paused : .off)
        }
    }
    func testEmptyOrFailedTranscriptPausesAndCanRecoverExplicitly() async {
        for fails in [false, true] {
            let audio = Audio(); audio.recognized = " "; audio.failFinish = fails
            let voice = VoiceConversation(audio: audio)
            await voice.start()
            var sent = false
            await voice.finish { _ in sent = true; return true }
            XCTAssertFalse(sent); XCTAssertEqual(voice.state, .paused)
            XCTAssertNotNil(voice.problem); XCTAssertTrue(voice.isSessionActive)
            audio.failFinish = false
            await voice.start()
            XCTAssertEqual(voice.state, .listening)
        }
    }
    func testAutomaticListenEligibilityPausesForDraftOrApproval() async {
        let audio = Audio(); let voice = VoiceConversation(audio: audio)
        voice.canAutomaticallyListen = { false }
        await voice.start(); await voice.finish { _ in true }
        voice.agentDidComplete([])
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(voice.state, .paused); XCTAssertEqual(audio.starts, 1)
    }

    func testFastCompletionDuringSendIsDrainedAfterAcceptance() async {
        let audio = Audio(); audio.holdPlayback = true
        let voice = VoiceConversation(audio: audio)
        voice.canAutomaticallyListen = { true }
        await voice.start()
        await voice.finish { _ in
            voice.agentDidComplete([.streamingText(id: "fast", text: "Done.", isFinal: true)])
            return true
        }
        while audio.playbackGate == nil { await Task.yield() }
        XCTAssertEqual(audio.speech, ["Done."])
        XCTAssertEqual(audio.starts, 1)
        voice.cancel(); audio.playbackGate?.resume()
    }
    func testLateSendAcceptanceCannotClearNewTurnCompletionBuffer() async {
        let audio = Audio(); let voice = VoiceConversation(audio: audio)
        await voice.start()
        var oldAcceptance: CheckedContinuation<Bool, Never>?
        let oldTurn = Task {
            await voice.finish { _ in await withCheckedContinuation { oldAcceptance = $0 } }
        }
        while oldAcceptance == nil { await Task.yield() }
        voice.pause()
        await voice.start()
        var newAcceptance: CheckedContinuation<Bool, Never>?
        let newTurn = Task {
            await voice.finish { _ in await withCheckedContinuation { newAcceptance = $0 } }
        }
        while newAcceptance == nil { await Task.yield() }
        oldAcceptance?.resume(returning: true)
        await oldTurn.value
        XCTAssertEqual(voice.state, .transcribing)
        voice.agentDidComplete([.streamingText(id: "new", text: "The current reply.", isFinal: true)])
        newAcceptance?.resume(returning: true)
        await newTurn.value
        XCTAssertEqual(audio.speech, ["The current reply."], "The older send must not disable buffering of the current turn’s fast completion")
        voice.cancel()
    }

    func testRunningFalseWithoutCompletionNeverRestarts() async {
        let audio = Audio(); let voice = VoiceConversation(audio: audio)
        voice.canAutomaticallyListen = { true }
        await voice.start(); await voice.finish { _ in true }
        voice.consume([], running: true)
        voice.consume([], running: false)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(audio.starts, 1); XCTAssertEqual(voice.state, .answering)
    }

    func testExplicitPauseKeepsTranscriptAsUnsentDraft() async {
        let audio = Audio(); let voice = VoiceConversation(audio: audio)
        await voice.start()
        var draft = ""
        await voice.finish(submit: false, draftReason: .pause) { draft = $0; return true }
        XCTAssertEqual(draft, "What is next?")
        XCTAssertEqual(voice.state, .paused)
        XCTAssertEqual(voice.problem, "Your words are saved as an unsent draft.")
        XCTAssertTrue(voice.isSessionActive)
    }

    func testEmptyManualPauseIsQuietButEmptySendStillReportsRecognitionFailure() async {
        for submit in [false, true] {
            let audio = Audio(); audio.recognized = "  "
            let voice = VoiceConversation(audio: audio)
            await voice.start()
            var sent = false
            await voice.finish(submit: submit, draftReason: .pause) { _ in sent = true; return true }
            XCTAssertFalse(sent); XCTAssertEqual(voice.state, .paused)
            if submit { XCTAssertNotNil(voice.problem) } else { XCTAssertNil(voice.problem) }
        }
    }


    // MARK: Sentence streaming (Task 5)

    func testSentenceSpokenWhileRunning() async {
        let audio = Audio(); let voice = VoiceConversation(audio: audio)
        await voice.start(); await voice.finish { _ in true }
        voice.consume([.streamingText(id: "a", text: "Sure. I can", isFinal: false)], running: true)
        XCTAssertEqual(audio.speech, ["Sure."])
        XCTAssertEqual(voice.state, .answering)
        voice.consume([.streamingText(id: "a", text: "Sure. I can do that. Next", isFinal: false)], running: true)
        XCTAssertEqual(audio.speech, ["Sure.", "I can do that."])
        // Only assistant streaming blocks are narrated.
        voice.consume([.message(id: "m", role: .assistant, text: "Stored text. More.", at: nil),
                       .tool(id: "t", name: "gcal", ok: true, summary: "Summary text. More.", running: false)], running: true)
        XCTAssertEqual(audio.speech, ["Sure.", "I can do that."])
        voice.cancel()
    }
    func testFinalBlockSpeaksOnlyRemainder() async {
        let audio = Audio(); let voice = VoiceConversation(audio: audio)
        await voice.start(); await voice.finish { _ in true }
        voice.consume([.streamingText(id: "a", text: "One. Two. Thr", isFinal: false)], running: true)
        XCTAssertEqual(audio.speech, ["One.", "Two."])
        voice.agentDidComplete([.streamingText(id: "a", text: "One. Two. Three.", isFinal: true)])
        voice.consume([.streamingText(id: "a", text: "One. Two. Three.", isFinal: true)], running: false)
        XCTAssertEqual(audio.speech, ["One.", "Two.", "Three."])
        voice.cancel()
    }
    func testRewrittenBlockStopsStreamingAndIsNotRepeated() async {
        let audio = Audio(); let voice = VoiceConversation(audio: audio)
        await voice.start(); await voice.finish { _ in true }
        voice.consume([.streamingText(id: "a", text: "Hello there. More", isFinal: false)], running: true)
        XCTAssertEqual(audio.speech, ["Hello there."])
        voice.consume([.streamingText(id: "a", text: "Hi again. Other text. More", isFinal: false)], running: true)
        voice.agentDidComplete([.streamingText(id: "a", text: "Hi again. Other text. Done.", isFinal: true)])
        XCTAssertEqual(audio.speech, ["Hello there."], "A rewritten block must not repeat its opening")
        voice.cancel()
    }
    func testSentenceToolSentenceOrder() async {
        let audio = Audio(); let voice = VoiceConversation(audio: audio)
        await voice.start(); await voice.finish { _ in true }
        var timeline: [TimelineItem] = [.streamingText(id: "a", text: "Let me check. ", isFinal: false)]
        voice.consume(timeline, running: true)
        timeline = [.streamingText(id: "a", text: "Let me check.", isFinal: true),
                    .tool(id: "t1", name: "gcal_list_events", ok: nil, summary: nil, running: true)]
        voice.consume(timeline, running: true)
        timeline[1] = .tool(id: "t1", name: "gcal_list_events", ok: true, summary: "3 events", running: false)
        timeline.append(.streamingText(id: "b", text: "You have three events. The first", isFinal: false))
        voice.consume(timeline, running: true)
        timeline[2] = .streamingText(id: "b", text: "You have three events. The first is at nine.", isFinal: true)
        voice.agentDidComplete(timeline)
        XCTAssertEqual(audio.events, ["speak:Let me check.", "speak:You have three events.", "speak:The first is at nine."],
                       "Sentences keep timeline order across a tool, with nothing repeated or skipped and no cue once prose started")
        voice.cancel()
    }
}
