import XCTest
@testable import OmniCore

@MainActor final class VoiceNarrationTests: XCTestCase {
    private typealias Audio = VoiceConversationTests.Audio

    private func answering(_ audio: Audio, narrates: Bool = true, pendingApproval: @escaping @MainActor () -> Bool = { false })
    async -> (VoiceConversation, ManualCueSleeper, CueClock) {
        let voice = VoiceConversation(audio: audio, hasPendingApproval: pendingApproval)
        let sleeper = ManualCueSleeper(); let clock = CueClock()
        voice.sleep = { await sleeper.sleep($0) }
        voice.uptime = { clock.now }
        voice.configureNarration(enabled: narrates)
        await voice.start(); await voice.finish { _ in true }
        XCTAssertEqual(voice.state, .answering)
        await sleeper.waitForRequest()
        return (voice, sleeper, clock)
    }
    private func tool(_ id: String, _ name: String = "gcal_list_events", running: Bool = true) -> TimelineItem {
        .tool(id: id, name: name, ok: running ? nil : true, summary: nil, running: running)
    }
    private func text(_ s: String, final: Bool = false) -> TimelineItem { .streamingText(id: "a", text: s, isFinal: final) }
    /// Lets scheduled fallback tasks register their sleep before the test fires them.
    private func fire(_ sleeper: ManualCueSleeper) async {
        for _ in 0..<5 { await Task.yield() }
        await sleeper.fireAll()
    }
    private func toolCues(_ audio: Audio) -> [VoiceCue] { audio.cues.filter { if case .toolProgress = $0 { true } else { false } } }

    func testInterimLineSpokenAndNoFallbackRightAfterIt() async {
        let audio = Audio(); let (voice, sleeper, _) = await answering(audio)
        voice.consume([text("Let me look at Thursday. ")], running: true)
        voice.consume([text("Let me look at Thursday. ", final: true), tool("t1")], running: true)
        XCTAssertEqual(audio.speech, ["Let me look at Thursday."])
        XCTAssertEqual(voice.interimLinesQueued, 1, "One interim line for the block, spoken while it streamed")
        await fire(sleeper)
        XCTAssertEqual(toolCues(audio), [])
        voice.cancel()
    }

    func testFallbackCueAfterQuietToolStart() async {
        let audio = Audio(); let (voice, sleeper, clock) = await answering(audio)
        voice.consume([tool("t1")], running: true)
        clock.now = 101.5
        await fire(sleeper)
        XCTAssertEqual(audio.cues.last, .toolProgress("gcal_list_events"))
        XCTAssertTrue(sleeper.requested.contains(1.5))
        voice.cancel()
    }

    /// Device test, build 35: a canned cue played before replies that made no tool
    /// calls. Narrated, a canned cue waits for a tool start; reply latency alone is not one.
    func testSlowReplyWithNoToolPlaysNoCue() async {
        let audio = Audio(); let (voice, sleeper, clock) = await answering(audio)
        clock.now = 110 // a 10 s wait with no tool event and no text
        await fire(sleeper)
        XCTAssertEqual(audio.cues, [], "No cue without a tool start")
        voice.consume([text("Thanks, Bernardo. ", final: true)], running: true)
        voice.agentDidComplete([text("Thanks, Bernardo. ", final: true)])
        await fire(sleeper)
        XCTAssertEqual(audio.cues, [])
        XCTAssertEqual(audio.speech, ["Thanks, Bernardo."])
        voice.cancel()
    }

    func testFallbackSkippedWhenLineArrivesFirst() async {
        let audio = Audio(); let (voice, sleeper, clock) = await answering(audio)
        voice.consume([tool("t1")], running: true)
        clock.now = 100.8
        voice.consume([tool("t1"), text("Checking now. ")], running: true)
        clock.now = 101.5
        await fire(sleeper)
        XCTAssertEqual(toolCues(audio), [])
        voice.cancel()
    }

    func testFallbackSkippedWhenToolFinished() async {
        let audio = Audio(); let (voice, sleeper, clock) = await answering(audio)
        voice.consume([tool("t1")], running: true)
        voice.consume([tool("t1", running: false)], running: true)
        clock.now = 101.5
        await fire(sleeper)
        XCTAssertEqual(toolCues(audio), [])
        voice.cancel()
    }

    func testCueAfterEarlierInterimLine() async {
        let audio = Audio(); let (voice, sleeper, clock) = await answering(audio)
        voice.consume([text("Looking into it. ")], running: true)
        clock.now = 110
        voice.consume([text("Looking into it. "), tool("t1")], running: true)
        clock.now = 111.5
        await fire(sleeper)
        XCTAssertEqual(toolCues(audio), [.toolProgress("gcal_list_events")])
        voice.cancel()
    }

    func testFallbackRespectsIntervalAndApproval() async {
        let audio = Audio(); var pending = false
        let (voice, sleeper, clock) = await answering(audio, pendingApproval: { pending })
        voice.consume([tool("t1")], running: true)
        clock.now = 101
        voice.consume([tool("t1"), tool("t2", "send_email")], running: true)
        clock.now = 102.5
        await fire(sleeper)
        XCTAssertEqual(toolCues(audio).count, 1, "Two tools 1 s apart give one cue")
        pending = true; clock.now = 120
        voice.consume([tool("t1"), tool("t2", "send_email"), tool("t3", "web_fetch")], running: true)
        clock.now = 121.5
        await fire(sleeper)
        XCTAssertEqual(toolCues(audio).count, 1, "No cue over a pending approval")
        voice.cancel()
    }

    func testNarrationOffIsToday() async {
        let audio = Audio(); let (voice, sleeper, clock) = await answering(audio, narrates: false)
        XCTAssertFalse(voice.narratesWork)
        voice.consume([text("Here is what I found. ")], running: true)
        clock.now += 10
        voice.consume([text("Here is what I found. "), tool("t1")], running: true)
        await fire(sleeper)
        XCTAssertEqual(audio.cues, [])
        XCTAssertEqual(audio.speech, ["Here is what I found."])
        voice.cancel()
        // And a tool cue is immediate with no 1.5 s sleep.
        let audio2 = Audio(); let (voice2, sleeper2, _) = await answering(audio2, narrates: false)
        voice2.consume([tool("t1")], running: true)
        XCTAssertEqual(audio2.cues, [.toolProgress("gcal_list_events")])
        XCTAssertFalse(sleeper2.requested.contains(1.5))
        voice2.cancel()
    }

    func testNarratedNonUserVisibleToolsPlayNoCue() async {
        for name in ["_thinking", "memory"] {
            let audio = Audio(); let (voice, sleeper, clock) = await answering(audio)
            voice.consume([tool("t1", name)], running: true)
            clock.now = 105
            await fire(sleeper)
            XCTAssertEqual(audio.cues, [], "\(name) must not cue with narration on")
            voice.cancel()
        }
    }

    func testNarratedRealToolStillCuesAfterFallbackWindow() async {
        let audio = Audio(); let (voice, sleeper, clock) = await answering(audio)
        voice.consume([tool("t1", "web_search")], running: true)
        clock.now = 101.5
        await fire(sleeper)
        XCTAssertEqual(audio.cues.last, .toolProgress("web_search"))
        voice.cancel()
    }

    func testNarrationOffStillCuesHousekeepingTool() async {
        let audio = Audio(); let (voice, _, _) = await answering(audio, narrates: false)
        voice.consume([tool("t1", "memory")], running: true)
        XCTAssertEqual(audio.cues, [.toolProgress("memory")])
        voice.cancel()
    }

    func testNarrationChangeWaitsForPause() async {
        let audio = Audio(); let (voice, _, _) = await answering(audio, narrates: false)
        voice.configureNarration(enabled: true)
        XCTAssertFalse(voice.narratesWork)
        voice.pause()
        voice.configureNarration(enabled: true)
        XCTAssertTrue(voice.narratesWork)
        voice.cancel()
    }

    // MARK: Cutting in while a turn runs

    private final class Flag { var running = true }

    private func held(_ audio: Audio, narrates: Bool = true, flag: Flag, saved: (@MainActor (String) -> Void)? = nil)
    async -> (VoiceConversation, ManualCueSleeper, CueClock, SentBox) {
        let voice = VoiceConversation(audio: audio)
        let sleeper = ManualCueSleeper(); let clock = CueClock()
        voice.sleep = { await sleeper.sleep($0) }
        voice.uptime = { clock.now }
        voice.configureNarration(enabled: narrates)
        voice.isTurnRunning = { flag.running }
        if let saved { voice.saveRecoveredDraft = saved }
        let box = SentBox()
        await voice.start()
        await voice.finish { box.sent.append($0); return true }
        return (voice, sleeper, clock, box)
    }
    private final class SentBox { var sent: [String] = [] }

    func testUtteranceHeldWhileTurnRuns() async {
        let flag = Flag(); let (voice, _, _, box) = await held(Audio(), flag: flag)
        XCTAssertEqual(box.sent, [])
        XCTAssertEqual(voice.heldUtterance, "What is next?")
        XCTAssertEqual(voice.state, .answering)
        XCTAssertEqual(voice.captureNotice, VoiceConversation.heldNotice)
        voice.cancel()
    }

    func testHeldUtteranceSentOnceWhenTurnEnds() async {
        let flag = Flag(); let (voice, _, _, box) = await held(Audio(), flag: flag)
        await voice.sendHeldUtterance { box.sent.append($0); return true }
        XCTAssertEqual(box.sent, [])
        XCTAssertEqual(voice.heldUtterance, "What is next?")
        flag.running = false
        await voice.sendHeldUtterance { box.sent.append($0); return true }
        XCTAssertEqual(box.sent, ["What is next?"])
        XCTAssertNil(voice.heldUtterance); XCTAssertNil(voice.captureNotice)
        XCTAssertEqual(voice.state, .answering)
        await voice.sendHeldUtterance { box.sent.append($0); return true }
        XCTAssertEqual(box.sent, ["What is next?"])
        voice.cancel()
    }

    func testNothingOfTheInterruptedTurnIsSpokenWhileHeld() async {
        let audio = Audio(); let flag = Flag(); let (voice, sleeper, clock, _) = await held(audio, flag: flag)
        voice.consume([.streamingText(id: "x", text: "Old answer. ", isFinal: false),
                       .tool(id: "t1", name: "gcal_list_events", ok: nil, summary: nil, running: true)], running: true)
        clock.now += 10
        voice.agentDidComplete([.streamingText(id: "x", text: "Old answer. ", isFinal: true)])
        for _ in 0..<5 { await Task.yield() }
        await sleeper.fireAll()
        XCTAssertEqual(audio.speech, [])
        XCTAssertEqual(audio.cues, [])
        XCTAssertEqual(voice.state, .answering)
        voice.cancel()
    }

    func testBusyAnswerHolds() async {
        let audio = Audio(); let flag = Flag(); flag.running = false
        let voice = VoiceConversation(audio: audio)
        voice.configureNarration(enabled: true)
        voice.isTurnRunning = { flag.running }
        await voice.start()
        await voice.finish { _ in flag.running = true; return false }
        XCTAssertEqual(voice.heldUtterance, "What is next?")
        XCTAssertNil(voice.problem)
        XCTAssertEqual(voice.state, .answering)
        XCTAssertEqual(voice.captureNotice, VoiceConversation.heldNotice)
        voice.cancel()
    }

    func testPauseSavesHeldWordsAsDraft() async {
        let draft = SentBox(); let recovered = SentBox()
        let flag = Flag(); let (voice, _, _, _) = await held(Audio(), flag: flag, saved: { recovered.sent.append($0) })
        voice.saveHeldDraft = { draft.sent.append($0) }
        voice.pause()
        XCTAssertEqual(draft.sent, ["What is next?"])
        XCTAssertEqual(recovered.sent, [], "the transcription-recovery closure is not used for held words")
        XCTAssertNil(voice.heldUtterance)
        XCTAssertEqual(voice.problem, "Your words are saved as an unsent draft.")
        XCTAssertEqual(voice.state, .paused)
        voice.cancel()
    }

    func testCancelDiscardsHeldWords() async {
        let draft = SentBox()
        let flag = Flag(); let (voice, _, _, _) = await held(Audio(), flag: flag, saved: { draft.sent.append($0) })
        voice.cancel()
        XCTAssertNil(voice.heldUtterance); XCTAssertEqual(draft.sent, [])
    }

    func testHeldBlocksMicButton() async {
        let flag = Flag(); let (voice, _, _, _) = await held(Audio(), flag: flag)
        XCTAssertFalse(voice.canStart)
        voice.cancel()
    }

    func testNarrationOffRunningTurnSendsAsToday() async {
        let flag = Flag(); let (voice, _, _, box) = await held(Audio(), narrates: false, flag: flag)
        XCTAssertEqual(box.sent, ["What is next?"])
        XCTAssertNil(voice.heldUtterance)
        voice.cancel()
    }
}
