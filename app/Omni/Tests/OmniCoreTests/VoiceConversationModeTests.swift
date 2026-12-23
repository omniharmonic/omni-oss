import XCTest
@testable import OmniCore

/// Conversation view: the hold rule without narration, tap cut-in, and the live-mic hooks.
@MainActor final class VoiceConversationModeTests: XCTestCase {
    final class ModeAudio: ConversationAudio {
        var activity: (@MainActor (VoiceActivityEvent) -> Void)?
        var interruption: (@MainActor (VoiceInterruptionEvent) -> Void)?
        var recognized = "  What is next?  "
        var speech: [String] = []
        var cuePhrases: [String] = []
        var silences = 0
        var cutIns = 0
        var listenCalls = 0
        var configuredView: Bool?
        var configuredLiveMicrophone: Bool?
        var inputMuted = false
        var isPlayingReply = true
        var lastReplyAudioEndedAt: Double?
        var failCutIn = false
        func configureActivity(enabled: Bool, receive: @escaping @MainActor (VoiceActivityEvent) -> Void) { activity = enabled ? receive : nil }
        func configureInterruption(enabled: Bool, receive: @escaping @MainActor (VoiceInterruptionEvent) -> Void) { interruption = enabled ? receive : nil }
        func configureConversation(view: Bool, liveMicrophone: Bool) { configuredView = view; configuredLiveMicrophone = liveMicrophone }
        func listenWhileAnswering() { listenCalls += 1 }
        func cutIn() async throws {
            cutIns += 1
            if failCutIn { throw NSError(domain: "cut-in", code: 1, userInfo: [NSLocalizedDescriptionKey: "The microphone could not start."]) }
        }
        func setInputMuted(_ muted: Bool) { inputMuted = muted }
        func start() async throws {}
        func finish() async throws -> String { recognized }
        func cancel() {}
        func speak(_ text: String) { speech.append(text) }
        func speakCue(_ cue: VoiceCue, phrase: String) { cuePhrases.append(phrase) }
        func waitForPlayback() async {}
        func silence() { silences += 1 }
    }

    private var audioTime = 0.0
    private var running = false

    private func makeVoice(_ audio: ModeAudio, view: Bool? = nil, talk: Bool = false, automatic: Bool = false) -> (VoiceConversation, ManualCueSleeper) {
        let voice = VoiceConversation(audio: audio)
        let sleeper = ManualCueSleeper(); let clock = CueClock()
        voice.sleep = { await sleeper.sleep($0) }
        voice.uptime = { clock.now }
        voice.isTurnRunning = { [unowned self] in self.running }
        if let view { voice.configureConversation(view: view, talkWhileSpeaking: talk) }
        if automatic {
            voice.acousticInterruptionEnabled = true
            voice.configureEndpoint(mode: .automatic, pauseSeconds: 2)
            voice.canAutomaticallyListen = { true }
        }
        return (voice, sleeper)
    }
    /// The frame helper from `VoiceSelfEchoConversationTests`: fresh frames, then the 2 s pause and countdown.
    private func speakThenWait(_ audio: ModeAudio, speechFrames: Int) {
        for index in 0..<(speechFrames + 22) {
            audioTime += 0.256
            audio.activity?(.frame(VoiceActivityFrame(audioTime: audioTime, capturedAt: ProcessInfo.processInfo.systemUptime, duration: 0.256, isSpeech: index < speechFrames)))
        }
    }
    private func interrupt(_ audio: ModeAudio) {
        let now = ProcessInfo.processInfo.systemUptime
        audio.interruption?(.speechEvidence(VoiceActivityFrame(audioTime: audioTime, capturedAt: now, duration: 0.256, isSpeech: true)))
    }
    private func automaticTurn(_ voice: VoiceConversation, _ audio: ModeAudio, recognized: String, sent: inout [String]) async {
        var requested = 0
        voice.automaticFinish = { requested += 1 }
        speakThenWait(audio, speechFrames: 3)
        XCTAssertEqual(requested, 1, "The endpoint should request an automatic send")
        audio.recognized = recognized
        await voice.finish { sent.append($0); return true }
    }
    /// The owner's first turn is sent while nothing runs, then the turn starts working.
    private func sendFirstTurn(_ voice: VoiceConversation, _ audio: ModeAudio, sent: inout [String]) async {
        await voice.start()
        audio.recognized = "Draft the email to Sarah"
        await voice.finish { sent.append($0); return true }
        XCTAssertEqual(voice.state, .answering)
    }

    func testConversationViewOffIsToday() async {
        let audio = ModeAudio(); let (voice, _) = makeVoice(audio)
        running = true
        var sent: [String] = []
        await voice.start()
        await voice.finish { sent.append($0); return true }
        XCTAssertEqual(sent, ["What is next?"])
        XCTAssertNil(voice.heldUtterance)
        XCTAssertEqual(audio.listenCalls, 0)
        XCTAssertNil(audio.configuredView, "configureConversation is never called with the setting off")
        let before = voice.state
        await voice.cutIn()
        XCTAssertEqual(audio.cutIns, 0)
        XCTAssertEqual(voice.state, before)
        voice.cancel()
    }

    func testConversationViewHoldsWithoutNarration() async {
        let audio = ModeAudio(); let (voice, _) = makeVoice(audio, view: true)
        running = true
        var sent: [String] = []
        await voice.start()
        await voice.finish { sent.append($0); return true }
        XCTAssertEqual(sent, [])
        XCTAssertEqual(voice.heldUtterance, "What is next?")
        XCTAssertEqual(voice.captureNotice, VoiceConversation.heldNotice)
        XCTAssertEqual(voice.state, .answering)
        voice.cancel()
    }

    func testLiveMicListensAfterSendOnlyWhenOn() async {
        for talk in [true, false] {
            let audio = ModeAudio(); let (voice, _) = makeVoice(audio, view: true, talk: talk)
            running = false
            var sent: [String] = []
            await sendFirstTurn(voice, audio, sent: &sent)
            XCTAssertEqual(audio.listenCalls, talk ? 1 : 0)
            XCTAssertEqual(audio.configuredLiveMicrophone, talk)
            XCTAssertEqual(voice.liveMicrophone, talk)
            voice.cancel()
        }
    }

    func testUnmuteWhileAnsweringRestartsLiveMic() async {
        let audio = ModeAudio(); let (voice, _) = makeVoice(audio, view: true, talk: true)
        var sent: [String] = []
        await sendFirstTurn(voice, audio, sent: &sent)
        XCTAssertEqual(audio.listenCalls, 1)
        voice.setMicrophoneMuted(true)
        XCTAssertTrue(audio.inputMuted)
        voice.setMicrophoneMuted(false)
        XCTAssertEqual(audio.listenCalls, 2)
        voice.cancel()
    }

    func testVoiceCutInWhileWorkingIsNotPlaybackAdjacent() async {
        let audio = ModeAudio(); audio.isPlayingReply = false
        let (voice, _) = makeVoice(audio, view: true, talk: true, automatic: true)
        var sent: [String] = []
        await sendFirstTurn(voice, audio, sent: &sent)
        running = true
        interrupt(audio)
        XCTAssertEqual(voice.state, .listening)
        await automaticTurn(voice, audio, recognized: "check Friday too", sent: &sent)
        XCTAssertEqual(voice.heldUtterance, "check Friday too")
        XCTAssertEqual(sent, ["Draft the email to Sarah"])
        running = false
        await voice.sendHeldUtterance { sent.append($0); return true }
        XCTAssertEqual(sent.last, "check Friday too")
        running = true
        interrupt(audio)
        XCTAssertEqual(voice.state, .listening)
        await automaticTurn(voice, audio, recognized: "and Saturday", sent: &sent)
        XCTAssertEqual(voice.heldUtterance, "and Saturday")
        XCTAssertFalse(voice.isPausedForSelfHearing, "Cut-ins while nothing plays are the owner's, never self-hearing")
        voice.cancel()
    }

    func testEchoDuringLivePlaybackStillDiscarded() async {
        let audio = ModeAudio(); audio.isPlayingReply = true
        let (voice, _) = makeVoice(audio, view: true, talk: true, automatic: true)
        var sent: [String] = []
        await sendFirstTurn(voice, audio, sent: &sent)
        voice.consume([.streamingText(id: "r1", text: "I've drafted the email to Sarah about Thursday's budget review.", isFinal: true)], running: false)
        interrupt(audio)
        XCTAssertEqual(voice.state, .listening)
        await automaticTurn(voice, audio, recognized: "i drafted the email to sara about thursdays budget", sent: &sent)
        XCTAssertEqual(sent, ["Draft the email to Sarah"], "Omni's own words are never sent as the owner")
        XCTAssertNil(voice.heldUtterance)
        XCTAssertEqual(voice.captureNotice, "Ignored audio that matched Omni's reply. Still listening.")
        voice.cancel()
    }

    /// I3: reply audio that went quiet just before the speech (the gap between passages, or after the last one
    /// before the drain runs) is still Omni's possible echo. The clock reads 100.
    func testEchoJustAfterAPassageEndsStillDiscarded() async {
        let audio = ModeAudio(); audio.isPlayingReply = false; audio.lastReplyAudioEndedAt = 99.5
        let (voice, _) = makeVoice(audio, view: true, talk: true, automatic: true)
        var sent: [String] = []
        await sendFirstTurn(voice, audio, sent: &sent)
        running = true
        voice.consume([.streamingText(id: "r1", text: "I've drafted the email to Sarah about Thursday's budget review.", isFinal: true)], running: true)
        interrupt(audio)
        XCTAssertEqual(voice.state, .listening)
        await automaticTurn(voice, audio, recognized: "i drafted the email to sara about thursdays budget", sent: &sent)
        XCTAssertEqual(sent, ["Draft the email to Sarah"], "Omni's own words are never sent as the owner")
        XCTAssertNil(voice.heldUtterance, "Omni's own words are never held as the owner's")
        XCTAssertEqual(voice.captureNotice, "Ignored audio that matched Omni's reply. Still listening.")
        voice.cancel()
    }

    /// I3: outside the self-echo window the speech is the owner's cut-in while Omni works, as before.
    func testSpeechLongAfterAPassageEndsIsTheOwners() async {
        let audio = ModeAudio(); audio.isPlayingReply = false; audio.lastReplyAudioEndedAt = 98
        let (voice, _) = makeVoice(audio, view: true, talk: true, automatic: true)
        var sent: [String] = []
        await sendFirstTurn(voice, audio, sent: &sent)
        running = true
        voice.consume([.streamingText(id: "r1", text: "I've drafted the email to Sarah about Thursday's budget review.", isFinal: true)], running: true)
        interrupt(audio)
        XCTAssertEqual(voice.state, .listening)
        await automaticTurn(voice, audio, recognized: "i drafted the email to sara about thursdays budget", sent: &sent)
        XCTAssertEqual(voice.heldUtterance, "i drafted the email to sara about thursdays budget", "2 s after: not checked as echo")
        XCTAssertFalse(voice.isPausedForSelfHearing)
        voice.cancel()
    }

    func testTapCutInSilencesAndListensWithoutCancellingTurn() async {
        let audio = ModeAudio(); let (voice, _) = makeVoice(audio, view: true, talk: false)
        var sent: [String] = []
        await sendFirstTurn(voice, audio, sent: &sent)
        running = true
        voice.consume([.streamingText(id: "a", text: "Old answer. ", isFinal: false)], running: true)
        XCTAssertEqual(audio.speech, ["Old answer."])
        XCTAssertTrue(voice.canCutIn)
        await voice.cutIn()
        XCTAssertEqual(audio.cutIns, 1)
        XCTAssertGreaterThanOrEqual(audio.silences, 1)
        XCTAssertEqual(voice.state, .listening)
        XCTAssertEqual(voice.transcript, "")
        voice.consume([.streamingText(id: "a", text: "Old answer. More of it. ", isFinal: false)], running: true)
        XCTAssertEqual(audio.speech, ["Old answer."], "Nothing more of the interrupted turn is spoken")
        audio.recognized = "Also Friday"
        await voice.finish { sent.append($0); return true }
        XCTAssertEqual(voice.heldUtterance, "Also Friday")
        XCTAssertEqual(sent, ["Draft the email to Sarah"])
        voice.cancel()
    }

    func testCutInUnavailableWhenMutedHeldOrListening() async {
        // Muted during answering.
        do {
            let audio = ModeAudio(); let (voice, _) = makeVoice(audio, view: true)
            var sent: [String] = []
            await sendFirstTurn(voice, audio, sent: &sent)
            voice.setMicrophoneMuted(true)
            XCTAssertFalse(voice.canCutIn)
            await voice.cutIn()
            XCTAssertEqual(audio.cutIns, 0)
            voice.cancel()
        }
        // With words held.
        do {
            let audio = ModeAudio(); let (voice, _) = makeVoice(audio, view: true)
            running = true
            await voice.start()
            await voice.finish { _ in true }
            XCTAssertNotNil(voice.heldUtterance)
            XCTAssertEqual(voice.state, .answering)
            XCTAssertFalse(voice.canCutIn)
            await voice.cutIn()
            XCTAssertEqual(audio.cutIns, 0)
            voice.cancel()
        }
        // While listening.
        do {
            let audio = ModeAudio(); let (voice, _) = makeVoice(audio, view: true)
            await voice.start()
            XCTAssertEqual(voice.state, .listening)
            XCTAssertFalse(voice.canCutIn)
            await voice.cutIn()
            XCTAssertEqual(audio.cutIns, 0)
            voice.cancel()
        }
    }

    func testCutInFailurePausesWithProblem() async {
        let audio = ModeAudio(); audio.failCutIn = true
        let (voice, _) = makeVoice(audio, view: true)
        var sent: [String] = []
        await sendFirstTurn(voice, audio, sent: &sent)
        await voice.cutIn()
        XCTAssertEqual(audio.cutIns, 1)
        XCTAssertEqual(voice.state, .paused)
        XCTAssertNotNil(voice.problem)
        voice.cancel()
    }

    func testConversationChangeWaitsForPause() async {
        let audio = ModeAudio(); let (voice, _) = makeVoice(audio)
        var sent: [String] = []
        await sendFirstTurn(voice, audio, sent: &sent)
        voice.configureConversation(view: true, talkWhileSpeaking: true)
        XCTAssertFalse(voice.conversationView)
        XCTAssertFalse(voice.liveMicrophone)
        XCTAssertNil(audio.configuredView)
        voice.pause()
        voice.configureConversation(view: true, talkWhileSpeaking: true)
        XCTAssertTrue(voice.conversationView)
        XCTAssertTrue(voice.liveMicrophone)
        XCTAssertEqual(audio.configuredView, true)
        XCTAssertEqual(audio.configuredLiveMicrophone, true)
        voice.cancel()
    }

    func testHeldWordsNotReplacedByLaterVoiceCutIn() async {
        let audio = ModeAudio(); audio.isPlayingReply = false
        let (voice, _) = makeVoice(audio, view: true, talk: true, automatic: true)
        var sent: [String] = []
        await sendFirstTurn(voice, audio, sent: &sent)
        running = true
        interrupt(audio)
        await automaticTurn(voice, audio, recognized: "check Friday too", sent: &sent)
        XCTAssertEqual(voice.heldUtterance, "check Friday too")
        let listens = audio.listenCalls
        voice.setMicrophoneMuted(true)
        voice.setMicrophoneMuted(false)
        XCTAssertEqual(audio.listenCalls, listens, "No live-mic restart while words are held")
        interrupt(audio)
        XCTAssertEqual(voice.state, .answering, "Later speech is ignored while words are held")
        XCTAssertEqual(voice.heldUtterance, "check Friday too")
        XCTAssertEqual(voice.captureNotice, VoiceConversation.heldNotice)
        voice.cancel()
    }
}
