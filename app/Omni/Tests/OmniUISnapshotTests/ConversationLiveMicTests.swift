import XCTest
import OmniCore
@testable import OmniUI

/// The live mic's policy and state, headless: no microphone, no audio engine.
/// The voice-processing monitor start is replaced by `monitorStartOverride`;
/// echo cancellation itself is checked on a device (Task 9).
@MainActor final class ConversationLiveMicTests: XCTestCase {
    func testListenWhileAnsweringOnlyWhenEveryConditionHolds() {
        XCTAssertTrue(ConversationDevice.shouldListenWhileAnswering(liveMicrophone: true, interruptionEnabled: true, monitoring: false, capturing: false, inputMuted: false))
        XCTAssertFalse(ConversationDevice.shouldListenWhileAnswering(liveMicrophone: false, interruptionEnabled: true, monitoring: false, capturing: false, inputMuted: false))
        XCTAssertFalse(ConversationDevice.shouldListenWhileAnswering(liveMicrophone: true, interruptionEnabled: false, monitoring: false, capturing: false, inputMuted: false))
        XCTAssertFalse(ConversationDevice.shouldListenWhileAnswering(liveMicrophone: true, interruptionEnabled: true, monitoring: true, capturing: false, inputMuted: false))
        XCTAssertFalse(ConversationDevice.shouldListenWhileAnswering(liveMicrophone: true, interruptionEnabled: true, monitoring: false, capturing: true, inputMuted: false))
        XCTAssertFalse(ConversationDevice.shouldListenWhileAnswering(liveMicrophone: true, interruptionEnabled: true, monitoring: false, capturing: false, inputMuted: true))
    }

    func testMonitorChunksDiscardedOnlyInConversationView() {
        XCTAssertTrue(ConversationDevice.discardsClosedMonitorChunk(monitoring: true, conversationView: true))
        XCTAssertFalse(ConversationDevice.discardsClosedMonitorChunk(monitoring: true, conversationView: false))
        XCTAssertFalse(ConversationDevice.discardsClosedMonitorChunk(monitoring: false, conversationView: true))
        XCTAssertFalse(ConversationDevice.discardsClosedMonitorChunk(monitoring: false, conversationView: false))
    }

    func testLiveMicOffNeverConfiguredByDefault() async {
        let device = ConversationDevice(diagnostic: { _ in })
        XCTAssertFalse(device.isPlayingReply)
        device.configureConversation(view: false, liveMicrophone: false)
        device.configureInterruption(enabled: true) { _ in }
        var starts = 0
        device.monitorStartOverride = { _ in starts += 1; return true }
        device.listenWhileAnswering()
        await settle()
        XCTAssertFalse(device.isMonitoring)
        XCTAssertEqual(starts, 0)
    }

    // MARK: - C5: one monitor, whoever starts first

    func testListenWhileAnsweringStartsOneMonitorAndRecordsListening() async {
        let events = Events()
        let (device, _) = liveDevice(events: events)
        var starts = 0
        device.monitorStartOverride = { _ in starts += 1; return true }
        device.listenWhileAnswering()
        await settle()
        XCTAssertTrue(device.isMonitoring)
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(events.all.filter { $0 == .liveMicrophoneListening }.count, 1)
    }

    func testListenWhileAnsweringTwiceBeforeEitherTaskRunsStartsOneMonitor() async {
        let (device, _) = liveDevice()
        var starts = 0
        device.monitorStartOverride = { _ in starts += 1; return true }
        // Both calls pass the outer check; the second Task re-checks and finds the first monitor.
        device.listenWhileAnswering(); device.listenWhileAnswering()
        await settle()
        XCTAssertEqual(starts, 1)
    }

    func testListenWhileAnsweringRechecksWhenItsTaskRuns() async {
        let (device, _) = liveDevice()
        var starts = 0
        device.monitorStartOverride = { _ in starts += 1; return true }
        device.listenWhileAnswering()
        device.setInputMuted(true) // before the Task's first statement
        await settle()
        XCTAssertEqual(starts, 0)
        XCTAssertFalse(device.isMonitoring)
    }

    func testReplyPlaybackReusesTheLiveMonitor() async {
        let (device, output) = liveDevice()
        var starts = 0
        device.monitorStartOverride = { _ in starts += 1; return true }
        device.listenWhileAnswering()
        device.speak("Hello there.")
        do { let reached = await eventually { output.completions.count == 1 }; XCTAssertTrue(reached) }
        XCTAssertEqual(starts, 1, "play() never starts a second monitor beside the live one")
        output.completions.forEach { $0() }
    }

    // MARK: - Talking over Omni by default: Omni's own voice is not an interruption; the owner's is

    /// What the monitor's speech detector reports, fed as the real tap does. `speech` marks each 256 ms frame.
    private func feed(_ device: ConversationDevice, request: Int, from start: Double, _ speech: [Bool]) async -> Double {
        var time = start
        let receive = ConversationDevice.activityCallback(for: device, request: request)
        for isSpeech in speech {
            time += 0.256
            receive(.frame(audioTime: time, capturedAt: ProcessInfo.processInfo.systemUptime, duration: 0.256, isSpeech: isSpeech))
            await settle()
        }
        return time
    }
    private func monitoredReply(_ passages: [String], events: Events? = nil) async -> (ConversationDevice, ConversationSpeechTests.Output, Int, () -> [VoiceInterruptionEvent]) {
        let (device, output) = liveDevice(events: events)
        var request = 0
        device.monitorStartOverride = { request = $0; return true }
        var received: [VoiceInterruptionEvent] = []
        device.configureInterruption(enabled: true) { received.append($0) }
        passages.forEach(device.speak)
        let playing = await eventually { output.completions.count == 1 }
        XCTAssertTrue(playing)
        XCTAssertTrue(device.isMonitoring, "the microphone listens while Omni speaks")
        return (device, output, request, { received })
    }

    /// The playback signal reaching the microphone: the echo canceller leaks most while it adapts, at the start of
    /// each reply. Speech-like frames there are Omni itself and never count.
    func testOmnisOwnVoiceAtTheStartOfAReplyIsNotAnInterruption() async {
        let events = Events()
        let (device, output, request, received) = await monitoredReply(["The first passage of the reply."], events: events)
        // Echo residue through the settling second, in bursts shorter than the sustained minimum after it.
        let stopsBefore = output.stops
        _ = await feed(device, request: request, from: 100, [true, true, true, true, false, true, true, false, true, false, false])
        XCTAssertTrue(received().isEmpty, "Omni did not interrupt itself")
        XCTAssertEqual(output.stops, stopsBefore, "the reply keeps playing")
        XCTAssertTrue(device.isMonitoring)
        XCTAssertTrue(events.all.contains(.interruptionSettlingIgnored)); XCTAssertFalse(events.all.contains(.acousticInterruption))
        output.completions.forEach { $0() }
    }

    /// The owner talks over Omni: speech stops within the sustained minimum (three detector frames, under a
    /// second), the microphone becomes the capture, and nothing of the interrupted reply is spoken afterwards.
    func testTheOwnerTalkingStopsSpeechWithinABoundedTimeAndTheInterruptedReplyIsNotReplayed() async {
        let events = Events()
        let (device, output, request, received) = await monitoredReply(["The first passage of the reply.", "A second passage that must never be heard."], events: events)
        let stopsBefore = output.stops
        let settled = await feed(device, request: request, from: 200, [false, false, false, false, false])
        XCTAssertEqual(output.stops, stopsBefore)
        // Two frames of speech are not yet enough (0.512 s < 0.65 s)…
        var time = await feed(device, request: request, from: settled, [true, true])
        XCTAssertTrue(received().isEmpty)
        // …the third is: at most 0.768 s of the owner's speech before Omni is silent.
        time = await feed(device, request: request, from: time, [true])
        XCTAssertGreaterThan(output.stops, stopsBefore, "speech stopped at the third frame")
        XCTAssertEqual(received().count, 1)
        if case .speechEvidence = received().first {} else { XCTFail("the owner's speech is reported as a cut-in") }
        XCTAssertFalse(device.isMonitoring, "the monitor became the capture")
        XCTAssertTrue(events.all.contains(.acousticInterruption))
        // The interrupted reply is over: its second passage is never started, now or after more audio.
        output.completions.forEach { $0() }
        _ = await feed(device, request: request, from: time, [true, true, false, false])
        await settle()
        XCTAssertEqual(output.texts, ["The first passage of the reply."], "nothing of the interrupted reply plays again")
        device.cancel()
        XCTAssertFalse(device.holdsMicrophone)
    }

    func testAQuickDeviceStillStopsSoonerAndAMutedMicrophoneNeverInterrupts() async {
        XCTAssertEqual(VoiceInterruptionResponsiveness.sustained.minimumSpeechSeconds, 0.65)
        XCTAssertLessThan(VoiceInterruptionPolicy.echoSettlingSeconds + VoiceInterruptionResponsiveness.sustained.minimumSpeechSeconds + 0.256, 2,
                          "the owner can always cut in within two seconds of a reply starting")
        let (device, output, request, received) = await monitoredReply(["A reply."])
        device.setInputMuted(true)
        _ = await feed(device, request: request, from: 300, [false, false, false, false, false, true, true, true, true, true])
        XCTAssertTrue(received().isEmpty, "muted: nothing heard is acted on")
        output.completions.forEach { $0() }
    }

    // MARK: - The route changes mid-reply

    /// AirPlay picked while Omni speaks: what the microphone hears is no longer acted on, the monitor closes once the
    /// passage ends, and no new monitor opens for the next one.
    func testARouteThatCannotBeCancelledMidReplyStopsListeningOverOmni() async {
        let (device, output, request, received) = await monitoredReply(["The first passage.", "The second passage."])
        let settled = await feed(device, request: request, from: 400, [false, false, false, false, false])
        device.setTalkOverAllowed(false)
        XCTAssertTrue(device.isMonitoring, "the passage playing keeps its echo-cancelled output to the end")
        _ = await feed(device, request: request, from: settled, [true, true, true, true, true])
        XCTAssertTrue(received().isEmpty, "Omni's voice over AirPlay never interrupts it")
        var starts = 0
        device.monitorStartOverride = { _ in starts += 1; return true }
        output.completions.first?()
        let next = await eventually { output.completions.count == 2 }
        XCTAssertTrue(next)
        XCTAssertFalse(device.isMonitoring, "closed once the passage ended"); XCTAssertEqual(starts, 0, "no monitor for the next passage")
        device.listenWhileAnswering(); await settle()
        XCTAssertEqual(starts, 0, "nor while Omni works")
        output.completions.forEach { $0() }
        device.cancel()
        device.configureConversation(view: true, liveMicrophone: true)
        XCTAssertTrue(device.routeAllowsTalkOver, "the next session reads the route again")
    }

    // MARK: - "Mic off" means released

    func testAPausedOrEndedDeviceNeverHoldsTheMicrophone() async throws {
        let (device, output) = liveDevice()
        device.captureStartOverride = {}
        // Capturing, then stopped.
        try await device.start(); XCTAssertTrue(device.holdsMicrophone)
        device.cancel(); XCTAssertFalse(device.holdsMicrophone, "capture stopped")
        // Listening while Omni works, then stopped.
        device.monitorStartOverride = { _ in true }
        device.listenWhileAnswering(); await settle()
        XCTAssertTrue(device.holdsMicrophone)
        device.cancel(); XCTAssertFalse(device.holdsMicrophone, "monitor stopped")
        // Stopped while a monitor is still starting: once that start returns, nothing is held.
        var gate: CheckedContinuation<Bool, Never>?
        device.monitorStartOverride = { _ in await withCheckedContinuation { gate = $0 } }
        device.listenWhileAnswering()
        let pending = await eventually { gate != nil }
        XCTAssertTrue(pending)
        device.cancel()
        gate?.resume(returning: true); await settle()
        XCTAssertFalse(device.holdsMicrophone, "a start that finishes after the stop does not reopen the microphone")
        XCTAssertFalse(device.isMonitoring)
        _ = output
    }

    func testOutputRoutesAreReadFromThePlatformsOwnNames() {
        XCTAssertEqual(VoiceOutputRouteReader.route(forPort: "Speaker"), .builtIn)
        XCTAssertEqual(VoiceOutputRouteReader.route(forPort: "Receiver"), .builtIn)
        XCTAssertEqual(VoiceOutputRouteReader.route(forPort: "Headphones"), .headphones)
        XCTAssertEqual(VoiceOutputRouteReader.route(forPort: "BluetoothHFP"), .bluetooth)
        XCTAssertEqual(VoiceOutputRouteReader.route(forPort: "AirPlay"), .airPlay)
        XCTAssertEqual(VoiceOutputRouteReader.route(forPort: "HDMIOutput"), .display)
        XCTAssertEqual(VoiceOutputRouteReader.route(forPort: "CarAudio"), .car)
        XCTAssertEqual(VoiceOutputRouteReader.route(forPort: "LineOut"), .lineOut)
        XCTAssertEqual(VoiceOutputRouteReader.route(forPort: "SomethingNew"), .unknown)
        XCTAssertEqual(VoiceOutputRouteReader.route(forTransport: 0x626C_746E), .builtIn)
        XCTAssertEqual(VoiceOutputRouteReader.route(forTransport: 0x6169_7270), .airPlay)
        XCTAssertEqual(VoiceOutputRouteReader.route(forTransport: 0x6864_6D69), .display)
        XCTAssertEqual(VoiceOutputRouteReader.route(forTransport: 0x626C_7565), .bluetooth)
        XCTAssertEqual(VoiceOutputRouteReader.route(forPort: "Thunderbolt"), .usb, "a Thunderbolt audio interface, not a display")
        XCTAssertEqual(VoiceOutputRouteReader.route(forPort: "DisplayPort"), .display)
        XCTAssertEqual(VoiceOutputRouteReader.route(forTransport: 0x7468_756E), .usb, "'thun'")
        XCTAssertEqual(VoiceOutputRouteReader.route(forTransport: 0x6470_7274), .display, "'dprt'")
        XCTAssertEqual(VoiceOutputRouteReader.route(forTransport: 0x7669_7274), .unknown, "'virt': a virtual device")
        XCTAssertEqual(VoiceOutputRouteReader.route(forTransport: nil), .unknown)
        XCTAssertFalse(VoiceOutputRoute.unknown.allowsTalkingOver, "an output that cannot be named does not listen over Omni")
    }

    /// Talking over Omni is the default; on a route that cannot be echo-cancelled, the session does not listen over
    /// Omni at all, whichever setting asked for it, and nothing is blocked when no setting asks.
    func testTheRouteDecidesWhetherASessionListensOverOmni() {
        let blocked = ConversationVoiceControl.talkOverBlocked
        let defaults = UserDefaults(suiteName: "route-\(UUID().uuidString)")!
        let prefs = VoiceTurnPreferences(defaults: defaults)
        let listens = ConversationVoiceControl.effectiveAcousticInterruption(acoustic: prefs.acousticInterruption, conversationView: prefs.conversationView, talkWhileSpeaking: prefs.talkWhileSpeaking)
        XCTAssertTrue(listens, "a device that never chose: conversation view with talking over Omni")
        for route in [VoiceOutputRoute.builtIn, .headphones, .bluetooth, .usb] { XCTAssertNil(blocked(listens, route), route.rawValue) }
        for route in [VoiceOutputRoute.airPlay, .display, .car, .lineOut, .unknown] { XCTAssertNotNil(blocked(listens, route), route.rawValue) }
        XCTAssertNil(blocked(false, .airPlay), "nothing listens: nothing to explain")
        prefs.talkWhileSpeaking = false
        XCTAssertFalse(ConversationVoiceControl.effectiveAcousticInterruption(acoustic: prefs.acousticInterruption, conversationView: prefs.conversationView, talkWhileSpeaking: prefs.talkWhileSpeaking),
                       "an explicit off is kept")
    }

    // MARK: - C4: every passage gets its echo-settling window

    func testSecondPassageGetsFreshSettlingWindow() {
        var spent = VoiceInterruptionPolicy(responsiveness: .quick, settlingSeconds: VoiceInterruptionPolicy.echoSettlingSeconds)
        // 1.5 s of monitored silence (the tool step before the reply): settling is used up.
        var time = 0.0
        for _ in 0..<6 { time += 0.25; _ = spent.accept(frame(time, speech: false), now: time) }
        let rearmed = ConversationDevice.passageInterruptionPolicy(spent, liveMicrophone: true, monitoring: true, responsiveness: .quick)
        let kept = ConversationDevice.passageInterruptionPolicy(spent, liveMicrophone: false, monitoring: true, responsiveness: .quick)
        let fresh = ConversationDevice.passageInterruptionPolicy(spent, liveMicrophone: true, monitoring: false, responsiveness: .quick)
        XCTAssertEqual(rearmed.settlingSeconds, VoiceInterruptionPolicy.echoSettlingSeconds)
        XCTAssertEqual(rearmed.responsiveness, .quick)
        // The passage's own voice, heard from its first frame.
        var withWindow = rearmed, withoutWindow = kept, notMonitoring = fresh
        var interruptedWith = false, interruptedWithout = false, interruptedNotMonitoring = false
        for _ in 0..<3 {
            time += 0.25
            interruptedWith = withWindow.accept(frame(time, speech: true), now: time) || interruptedWith
            interruptedWithout = withoutWindow.accept(frame(time, speech: true), now: time) || interruptedWithout
            interruptedNotMonitoring = notMonitoring.accept(frame(time, speech: true), now: time) || interruptedNotMonitoring
        }
        XCTAssertFalse(interruptedWith, "Live mic: a passage's first second never interrupts")
        XCTAssertTrue(withWindow.ignoredSpeechWhileSettling)
        XCTAssertTrue(interruptedWithout, "Panel mode keeps today's one window per monitor")
        XCTAssertTrue(interruptedNotMonitoring, "Not monitoring: the policy is left as it is (beginPlaybackMonitor builds its own)")
    }

    func testEachPassageRearmsSettlingOnlyWithLiveMic() async {
        for live in [true, false] {
            let (device, output) = liveDevice(liveMicrophone: live)
            device.monitorStartOverride = { _ in true }
            if live { device.listenWhileAnswering() }
            // The Apple voice packs one text into one passage; a second text queues as its own passage.
            device.speak("First passage here.")
            do { let reached = await eventually { output.completions.count == 1 }; XCTAssertTrue(reached) }
            device.speak("Second passage follows.")
            output.completions[0]()
            do { let reached = await eventually { output.completions.count == 2 }; XCTAssertTrue(reached) }
            // Live: both passages rearm (the monitor ran from send). Panel: the first passage starts
            // the monitor with its own window and the second keeps it, as today.
            XCTAssertEqual(device.settlingRearms, live ? 2 : 0, "live: \(live)")
            output.completions.dropFirst().forEach { $0() }
        }
    }

    // MARK: - Stopping the monitor

    func testWaitForPlaybackStopsTheLiveMonitor() async {
        let (device, _) = liveDevice()
        device.monitorStartOverride = { _ in true }
        device.listenWhileAnswering()
        await settle()
        XCTAssertTrue(device.isMonitoring)
        await device.waitForPlayback()
        XCTAssertFalse(device.isMonitoring)
    }

    func testIsPlayingReplyFollowsReplyAudio() async {
        let (device, output) = liveDevice()
        device.monitorStartOverride = { _ in true }
        XCTAssertFalse(device.isPlayingReply)
        device.speak("Hello there.")
        do { let reached = await eventually { output.completions.count == 1 }; XCTAssertTrue(reached) }
        XCTAssertTrue(device.isPlayingReply)
        output.completions[0]()
        do { let reached = await eventually { !device.isPlayingReply }; XCTAssertTrue(reached) }
    }

    // MARK: - I1: a capture never starts over a monitor that is still starting

    /// A tap cut-in while the live monitor's audio start is still pending (permission check, detector load).
    func testTapCutInWaitsForAPendingMonitorStart() async throws {
        let (device, _) = liveDevice()
        let mic = FakeMicrophone()
        device.monitorStartOverride = { _ in await mic.startMonitor() }
        device.captureStartOverride = { try mic.startCapture() }
        device.listenWhileAnswering()
        await settle()
        XCTAssertTrue(mic.monitorStarting)
        let cut = Task { try await device.cutIn() }
        await settle()
        mic.finishMonitorStart() // stopped meanwhile, so the pending start returns without a monitor
        try await cut.value
        XCTAssertEqual(mic.captures, 1, "the capture starts once the monitor start has returned")
        XCTAssertFalse(device.isMonitoring)
        device.cancel()
    }

    /// The turn drains (stopping the monitor) while its start is pending, then the session listens again.
    func testDrainThenRelistenWaitsForAPendingMonitorStart() async throws {
        let (device, _) = liveDevice()
        let mic = FakeMicrophone()
        device.monitorStartOverride = { _ in await mic.startMonitor() }
        device.captureStartOverride = { try mic.startCapture() }
        device.listenWhileAnswering()
        await settle()
        XCTAssertTrue(mic.monitorStarting)
        await device.waitForPlayback()
        XCTAssertFalse(device.isMonitoring)
        device.cancel() // relisten → resetSession
        let relisten = Task { try await device.start() }
        await settle()
        mic.finishMonitorStart()
        try await relisten.value
        XCTAssertEqual(mic.captures, 1)
        XCTAssertFalse(device.isMonitoring)
        device.cancel()
    }

    // MARK: - I2: mute closes the microphone in conversation view

    func testMuteClosesTheLiveMonitorAndUnmuteRearmsIt() async {
        let (device, output) = liveDevice()
        var starts = 0
        device.monitorStartOverride = { _ in starts += 1; return true }
        device.listenWhileAnswering()
        await settle()
        XCTAssertTrue(device.isMonitoring)
        device.setInputMuted(true)
        XCTAssertFalse(device.isMonitoring, "the monitor's microphone closes, and the OS indicator with it")
        device.listenWhileAnswering()
        await settle()
        XCTAssertEqual(starts, 1, "never reopened while muted")
        // Unmute while answering: VoiceConversation.setMicrophoneMuted(false) asks to listen again.
        device.setInputMuted(false)
        device.listenWhileAnswering()
        await settle()
        XCTAssertTrue(device.isMonitoring)
        XCTAssertEqual(starts, 2)
        device.speak("Hello there.")
        do { let reached = await eventually { output.completions.count == 1 }; XCTAssertTrue(reached) }
        XCTAssertEqual(device.settlingRearms, 1, "the passage gets its own echo-settling window")
        output.completions.forEach { $0() }
    }

    /// A quick mute then unmute while the live monitor is still starting: the new start waits for the pending one
    /// instead of being refused ("already starting"), so the live mic is armed again.
    func testQuickMuteUnmuteWhileTheMonitorStartsRearmsTheLiveMic() async {
        let (device, _) = liveDevice()
        let mic = FakeMicrophone()
        var starts = 0, refused = 0
        device.monitorStartOverride = { _ in
            starts += 1
            if starts == 1 { return await mic.startMonitor() }
            if mic.monitorStarting { refused += 1; return false } // AudioIO: "already starting"
            return true
        }
        device.listenWhileAnswering()
        await settle()
        XCTAssertTrue(mic.monitorStarting)
        device.setInputMuted(true)
        XCTAssertFalse(device.isMonitoring)
        device.setInputMuted(false)
        device.listenWhileAnswering()
        await settle()
        XCTAssertEqual(starts, 1, "the second start waits for the pending one")
        mic.finishMonitorStart()
        do { let reached = await eventually { device.isMonitoring }; XCTAssertTrue(reached, "the live mic is armed again") }
        XCTAssertEqual(starts, 2)
        XCTAssertEqual(refused, 0)
        device.cancel()
    }

    /// Muted again while waiting for the pending start: nothing reopens.
    func testMutedAgainWhileWaitingForAPendingMonitorStartStaysClosed() async {
        let (device, _) = liveDevice()
        let mic = FakeMicrophone()
        var starts = 0
        device.monitorStartOverride = { _ in starts += 1; return starts == 1 ? await mic.startMonitor() : true }
        device.listenWhileAnswering()
        await settle()
        device.setInputMuted(true); device.setInputMuted(false)
        device.listenWhileAnswering()
        await settle()
        device.setInputMuted(true)
        mic.finishMonitorStart()
        await settle()
        XCTAssertEqual(starts, 1)
        XCTAssertFalse(device.isMonitoring)
        device.cancel()
    }

    func testPassageWhileMutedNeverOpensTheMonitorInConversationView() async {
        for live in [true, false] {
            let (device, output) = liveDevice(liveMicrophone: live)
            var starts = 0
            device.monitorStartOverride = { _ in starts += 1; return true }
            device.setInputMuted(true)
            device.speak("Hello there.")
            do { let reached = await eventually { output.completions.count == 1 }; XCTAssertTrue(reached) }
            XCTAssertEqual(starts, 0, "live: \(live)")
            XCTAssertFalse(device.isMonitoring)
            output.completions.forEach { $0() }
        }
    }

    /// Off means today: muted panel playback still opens the monitor (a known main quirk, kept).
    func testPanelPlaybackWhileMutedIsUnchanged() async {
        let (device, output) = liveDevice(view: false, liveMicrophone: false)
        var starts = 0
        device.monitorStartOverride = { _ in starts += 1; return true }
        device.setInputMuted(true)
        XCTAssertFalse(device.isMonitoring)
        device.speak("Hello there.")
        do { let reached = await eventually { output.completions.count == 1 }; XCTAssertTrue(reached) }
        XCTAssertEqual(starts, 1)
        XCTAssertTrue(device.isMonitoring)
        output.completions.forEach { $0() }
    }

    /// The duplex output is the passage's route: muting mid-passage closes the monitor once the passage ends.
    func testMuteDuringAPassageClosesTheMonitorWhenThePassageEnds() async {
        let (device, output) = liveDevice()
        device.monitorStartOverride = { _ in true }
        device.listenWhileAnswering()
        await settle()
        device.speak("Hello there.")
        do { let reached = await eventually { output.completions.count == 1 }; XCTAssertTrue(reached) }
        device.setInputMuted(true)
        XCTAssertTrue(device.isMonitoring, "the playing passage keeps its route")
        output.completions[0]()
        do { let reached = await eventually { !device.isMonitoring }; XCTAssertTrue(reached, "closed when the passage ends") }
    }

    // MARK: - I3: when reply audio went quiet

    func testReplyAudioEndIsRecorded() async {
        let (device, output) = liveDevice()
        device.monitorStartOverride = { _ in true }
        device.uptime = { 42 }
        XCTAssertNil(device.lastReplyAudioEndedAt)
        device.speak("Hello there.")
        do { let reached = await eventually { output.completions.count == 1 }; XCTAssertTrue(reached) }
        XCTAssertNil(device.lastReplyAudioEndedAt, "still playing")
        output.completions[0]()
        do { let reached = await eventually { device.lastReplyAudioEndedAt == 42 }; XCTAssertTrue(reached) }
    }

    // MARK: - Helpers

    /// AudioIO's rule, headless: a start is refused while another is still starting.
    @MainActor private final class FakeMicrophone {
        private(set) var monitorStarting = false
        private(set) var captures = 0
        private var pending: CheckedContinuation<Void, Never>?
        func startMonitor() async -> Bool {
            monitorStarting = true
            await withCheckedContinuation { pending = $0 }
            monitorStarting = false
            return false // AudioIO was stopped meanwhile: the start ends cancelled
        }
        func finishMonitorStart() { pending?.resume(); pending = nil }
        func startCapture() throws {
            if monitorStarting { throw NSError(domain: "AudioIO", code: 1, userInfo: [NSLocalizedDescriptionKey: "A recording is already starting or running."]) }
            captures += 1
        }
    }

    private final class Events: @unchecked Sendable {
        private let lock = NSLock(); private var items: [VoiceDiagnosticEvent] = []
        func add(_ event: VoiceDiagnosticEvent) { lock.lock(); items.append(event); lock.unlock() }
        var all: [VoiceDiagnosticEvent] { lock.lock(); defer { lock.unlock() }; return items }
    }
    private func liveDevice(view: Bool = true, liveMicrophone: Bool = true, events: Events? = nil) -> (ConversationDevice, ConversationSpeechTests.Output) {
        let defaults = UserDefaults(suiteName: "LiveMic." + UUID().uuidString)!
        let preferences = ReplySpeechPreferences(defaults: defaults)
        preferences.appleOnly = true
        let output = ConversationSpeechTests.Output()
        let device = ConversationDevice(speech: ConversationSpeech(output: output, diagnostic: { _ in }), replyPreferences: preferences, diagnostic: { events?.add($0) })
        device.configureConversation(view: view, liveMicrophone: liveMicrophone)
        device.configureInterruption(enabled: true) { _ in }
        return (device, output)
    }
    private func frame(_ end: Double, speech: Bool) -> VoiceActivityFrame {
        VoiceActivityFrame(audioTime: end, capturedAt: end, duration: 0.25, isSpeech: speech)
    }
    /// Lets queued main-actor Tasks run. A scheduling wait, not a timing assertion.
    private func settle() async { for _ in 0..<20 { await Task.yield() } }
    private func eventually(timeout: Duration = .seconds(3), _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return await condition()
    }
}
