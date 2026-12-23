import XCTest
@testable import OmniCore

@MainActor final class VoiceEndpointTests: XCTestCase {
    struct Evidence {
        var time = 0.0
        mutating func frame(speech: Bool) -> VoiceActivityFrame {
            time += 0.256
            return VoiceActivityFrame(audioTime: time, capturedAt: 100 + time, duration: 0.256, isSpeech: speech)
        }
        mutating func accept(_ policy: inout VoiceEndpointPolicy, speech: Bool) -> VoiceEndpointPolicy.Decision {
            let next = frame(speech: speech)
            return policy.accept(next, now: next.capturedAt)
        }
    }
    func testInitialSilenceAndBriefNoiseNeverFinish() {
        var policy = VoiceEndpointPolicy(); var evidence = Evidence()
        for _ in 0..<100 { XCTAssertEqual(evidence.accept(&policy, speech: false), .none) }
        XCTAssertEqual(evidence.accept(&policy, speech: true), .none)
        for _ in 0..<100 { XCTAssertEqual(evidence.accept(&policy, speech: false), .none) }
    }
    func testGenerousFloorThenVisibleGraceAndOnlyOneCommit() {
        for pause in VoiceTurnPreferences.pauseChoices where pause >= 2 {
            var policy = VoiceEndpointPolicy(pauseSeconds: pause); var evidence = Evidence()
            _ = evidence.accept(&policy, speech: true); _ = evidence.accept(&policy, speech: true)
            let lastSpeech = evidence.time
            var countdown: [Int] = []; var sends = 0
            for _ in 0..<Int((pause + 5) / 0.256) {
                let decision = evidence.accept(&policy, speech: false)
                if evidence.time - lastSpeech < pause { XCTAssertEqual(decision, .none) }
                if case .countdown(let seconds) = decision { countdown.append(seconds) }
                if decision == .send { XCTAssertGreaterThanOrEqual(evidence.time - lastSpeech, pause + 3); sends += 1 }
            }
            XCTAssertTrue(countdown.contains(3)); XCTAssertTrue(countdown.contains(2)); XCTAssertTrue(countdown.contains(1))
            XCTAssertEqual(sends, 1)
        }
    }
    /// Bernardo, 2026-12-08: "shorten the wait after speech to one second, and be able to turn that off entirely".
    /// One second sends after one second of silence; Off sends at the detector's end of speech. Neither counts down.
    func testOneSecondAndOffSendPromptlyWithNoCountdown() {
        for (pause, floor) in [(1.0, 1.0), (0.0, VoiceEndpointPolicy.endOfSpeechSeconds)] {
            var policy = VoiceEndpointPolicy(pauseSeconds: pause); var evidence = Evidence()
            XCTAssertEqual(policy.graceSeconds, 0)
            _ = evidence.accept(&policy, speech: true); _ = evidence.accept(&policy, speech: true)
            let lastSpeech = evidence.time
            var sentAfter: Double?; var sends = 0
            for _ in 0..<40 {
                let decision = evidence.accept(&policy, speech: false)
                if case .countdown = decision { XCTFail("pause \(pause) never counts down") }
                if decision == .send { sends += 1; if sentAfter == nil { sentAfter = evidence.time - lastSpeech } }
            }
            XCTAssertEqual(sends, 1)
            let after = try! XCTUnwrap(sentAfter)
            XCTAssertGreaterThanOrEqual(after, floor, "pause \(pause)")
            XCTAssertLessThan(after, floor + 0.256 + 0.001, "sent on the first detector frame past \(floor) s")
        }
        // The gap between two words (one silent frame) never ends a turn, even with Off.
        var policy = VoiceEndpointPolicy(pauseSeconds: 0); var evidence = Evidence()
        _ = evidence.accept(&policy, speech: true); _ = evidence.accept(&policy, speech: true)
        XCTAssertEqual(evidence.accept(&policy, speech: false), .none)
        XCTAssertEqual(evidence.accept(&policy, speech: true), .none)
        XCTAssertEqual(evidence.accept(&policy, speech: false), .none)
    }
    func testTheCountdownIsOptionalForLongerPauses() {
        var policy = VoiceEndpointPolicy(pauseSeconds: 2, countdown: false); var evidence = Evidence()
        XCTAssertEqual(policy.graceSeconds, 0)
        _ = evidence.accept(&policy, speech: true); _ = evidence.accept(&policy, speech: true)
        let lastSpeech = evidence.time
        var decisions: [VoiceEndpointPolicy.Decision] = []
        while decisions.last != .send { decisions.append(evidence.accept(&policy, speech: false)) }
        XCTAssertFalse(decisions.contains { if case .countdown = $0 { return true }; return false })
        XCTAssertGreaterThanOrEqual(evidence.time - lastSpeech, 2); XCTAssertLessThan(evidence.time - lastSpeech, 2.3)
        XCTAssertTrue(VoiceEndpointPolicy.countsDown(pauseSeconds: 2, countdown: true))
        XCTAssertFalse(VoiceEndpointPolicy.countsDown(pauseSeconds: 1, countdown: true))
        XCTAssertFalse(VoiceEndpointPolicy.countsDown(pauseSeconds: 0, countdown: true))
    }
    func testResumedSpeechCancelsGraceAndRequiresNewFullPause() {
        var policy = VoiceEndpointPolicy(pauseSeconds: 8); var evidence = Evidence()
        _ = evidence.accept(&policy, speech: true); _ = evidence.accept(&policy, speech: true)
        var decision = VoiceEndpointPolicy.Decision.none
        for _ in 0..<50 {
            decision = evidence.accept(&policy, speech: false)
            if decision == .countdown(2) { break }
        }
        XCTAssertEqual(decision, .countdown(2))
        XCTAssertEqual(evidence.accept(&policy, speech: true), .none)
        let resumed = evidence.time
        for _ in 0..<30 { XCTAssertEqual(evidence.accept(&policy, speech: false), .none) }
        XCTAssertLessThan(evidence.time - resumed, 8)
        policy.keepListening()
        for _ in 0..<30 { XCTAssertEqual(evidence.accept(&policy, speech: false), .none) }
    }
    func testStaleOrDiscontinuousDetectorEvidenceDisablesAutomaticCompletion() {
        for stale in [false, true] {
            var policy = VoiceEndpointPolicy(); var evidence = Evidence()
            _ = evidence.accept(&policy, speech: true); _ = evidence.accept(&policy, speech: true)
            let good = evidence.frame(speech: false)
            let frame = VoiceActivityFrame(audioTime: stale ? good.audioTime : good.audioTime + 2, capturedAt: good.capturedAt, duration: good.duration, isSpeech: false)
            XCTAssertEqual(policy.accept(frame, now: frame.capturedAt + (stale ? 2 : 0)), .unavailable)
            XCTAssertFalse(policy.healthy)
            XCTAssertEqual(evidence.accept(&policy, speech: false), .unavailable)
        }
    }
    func testVoiceOpensAsAHandsFreeConversationUnlessThisDeviceChoseOtherwise() {
        func fresh(_ set: (UserDefaults) -> Void = { _ in }) -> VoiceTurnPreferences {
            let key = "VoiceEndpointTests.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: key)!
            addTeardownBlock { defaults.removePersistentDomain(forName: key) }
            set(defaults)
            return VoiceTurnPreferences(defaults: defaults)
        }
        // Nothing chosen: the conversation view, Omni answers after a 1-second pause, no countdown.
        let new = fresh()
        XCTAssertTrue(new.conversationView); XCTAssertEqual(new.mode, .automatic); XCTAssertEqual(new.pauseSeconds, 1)
        XCTAssertTrue(new.countdownBeforeSending); XCTAssertFalse(new.showsCountdown, "a 1-second pause never counts down")
        XCTAssertTrue(new.talkWhileSpeaking, "you cut in by talking")
        XCTAssertEqual(new.interruptionResponsiveness, .sustained)
        let quiet = fresh { $0.set(false, forKey: "omni.voice.talkWhileSpeaking") }
        XCTAssertFalse(quiet.talkWhileSpeaking, "a device that turned talking over Omni off keeps it off")
        XCTAssertTrue(quiet.conversationView)
        let quick = fresh { $0.set("quick", forKey: "omni.voice.interruptionResponsiveness") }
        XCTAssertEqual(quick.interruptionResponsiveness, .quick)
        XCTAssertFalse(new.acousticInterruption); XCTAssertFalse(new.narratesWork)
        // Every explicit choice is kept exactly.
        let manual = fresh { $0.set("thinkAloud", forKey: "omni.voice.turnMode") }
        XCTAssertEqual(manual.mode, .thinkAloud); XCTAssertTrue(manual.conversationView)
        let panel = fresh { $0.set(false, forKey: "omni.voice.conversationView") }
        XCTAssertFalse(panel.conversationView, "a device that turned the conversation view off keeps the panel"); XCTAssertEqual(panel.mode, .automatic)
        let automatic = fresh { $0.set("automatic", forKey: "omni.voice.turnMode") }
        XCTAssertEqual(automatic.pauseSeconds, 12, "a device already on Automatic keeps the pause it has been using")
        let slow = fresh { $0.set(20.0, forKey: "omni.voice.pauseSeconds") }
        XCTAssertEqual(slow.pauseSeconds, 20); XCTAssertEqual(slow.mode, .automatic)
        let mac = fresh { $0.set(2.0, forKey: "omni.voice.pauseSeconds") }
        XCTAssertEqual(mac.pauseSeconds, 2, "a device that chose 2 seconds keeps it"); XCTAssertTrue(mac.showsCountdown)
        let off = fresh { $0.set(0.0, forKey: "omni.voice.pauseSeconds") }
        XCTAssertEqual(off.pauseSeconds, VoiceTurnPreferences.pauseOff, "Off (0) is a choice, not a missing value")
        let noCountdown = fresh { $0.set(4.0, forKey: "omni.voice.pauseSeconds"); $0.set(false, forKey: "omni.voice.countdownBeforeSending") }
        XCTAssertFalse(noCountdown.countdownBeforeSending); XCTAssertFalse(noCountdown.showsCountdown)
        // Turning the view off, and choosing Think aloud, are remembered.
        new.conversationView = false; new.mode = .thinkAloud
        XCTAssertFalse(new.conversationView); XCTAssertEqual(new.mode, .thinkAloud)
    }
    func testPreferencesPersistExplicitChoices() {
        let key = "VoiceEndpointTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: key)!
        defer { defaults.removePersistentDomain(forName: key) }
        let preferences = VoiceTurnPreferences(defaults: defaults)
        preferences.mode = .thinkAloud; preferences.pauseSeconds = 20
        let restored = VoiceTurnPreferences(defaults: defaults)
        XCTAssertEqual(restored.mode, .thinkAloud); XCTAssertEqual(restored.pauseSeconds, 20)
        preferences.pauseSeconds = 2
        XCTAssertEqual(preferences.pauseSeconds, 2)
        preferences.pauseSeconds = 4
        XCTAssertEqual(preferences.pauseSeconds, 4)
        preferences.pauseSeconds = 1
        XCTAssertEqual(preferences.pauseSeconds, 1)
        preferences.pauseSeconds = 0
        XCTAssertEqual(VoiceTurnPreferences(defaults: defaults).pauseSeconds, 0, "Off is remembered")
        preferences.countdownBeforeSending = false
        XCTAssertFalse(VoiceTurnPreferences(defaults: defaults).countdownBeforeSending)
        preferences.pauseSeconds = 3
        XCTAssertEqual(preferences.pauseSeconds, 12)
    }
    func testManualModeDoesNotInstallDetectorOrAutoFinish() async {
        let audio = VoiceConversationTests.Audio(); let voice = VoiceConversation(audio: audio)
        var finished = 0; voice.automaticFinish = { finished += 1 }
        await voice.start()
        XCTAssertNil(audio.activity)
        XCTAssertEqual(finished, 0); XCTAssertNil(voice.endpointCountdown)
        voice.cancel()
    }
    func testPauseEndAndRestartRejectStaleActivityCallbacks() async {
        for end in [false, true] {
            let audio = VoiceConversationTests.Audio(); let voice = VoiceConversation(audio: audio)
            voice.configureEndpoint(mode: .automatic, pauseSeconds: 8)
            var finished = 0; voice.automaticFinish = { finished += 1 }
            await voice.start()
            let old = audio.activity!
            if end { voice.cancel() } else { voice.pause() }
            old(.unavailable("Late detector failure"))
            XCTAssertNil(voice.activityNotice)
            await voice.start()
            old(.frame(VoiceActivityFrame(audioTime: 20, capturedAt: ProcessInfo.processInfo.systemUptime, duration: 0.256, isSpeech: false)))
            XCTAssertNil(voice.endpointCountdown); XCTAssertEqual(finished, 0)
            audio.activity?(.unavailable("Detector unavailable. Use Send turn."))
            XCTAssertEqual(voice.state, .listening)
            XCTAssertNotNil(voice.activityNotice)
            voice.cancel()
        }
    }
    func testModeAndPauseStaySnapshotAcrossListeningAndAutomaticRelisten() async {
        let audio = VoiceConversationTests.Audio(); let voice = VoiceConversation(audio: audio)
        voice.configureEndpoint(mode: .automatic, pauseSeconds: 20)
        await voice.start()
        voice.configureEndpoint(mode: .thinkAloud, pauseSeconds: 8)
        XCTAssertEqual(voice.endpointMode, .automatic); XCTAssertEqual(voice.endpointPause, 20)
        voice.pause()
        voice.configureEndpoint(mode: .thinkAloud, pauseSeconds: 8)
        await voice.start()
        XCTAssertEqual(voice.endpointMode, .thinkAloud); XCTAssertEqual(voice.endpointPause, 8)
        XCTAssertNil(audio.activity)
        voice.cancel()
    }
    func testNarratesWorkDefaultsOffAndPersists() {
        let name = "VoiceEndpointTests.narratesWork"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = VoiceTurnPreferences(defaults: defaults)
        XCTAssertFalse(preferences.narratesWork)
        preferences.narratesWork = true
        XCTAssertTrue(defaults.bool(forKey: "omni.voice.narratesWork"))
        XCTAssertTrue(VoiceTurnPreferences(defaults: defaults).narratesWork)
    }
    func testConversationViewSettingsPersist() {
        let name = "VoiceEndpointTests.conversationView"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = VoiceTurnPreferences(defaults: defaults)
        XCTAssertTrue(preferences.conversationView)
        XCTAssertTrue(preferences.talkWhileSpeaking)
        preferences.talkWhileSpeaking = false
        XCTAssertFalse(VoiceTurnPreferences(defaults: defaults).talkWhileSpeaking, "turning it off is remembered")
        preferences.conversationView = false
        XCTAssertFalse(VoiceTurnPreferences(defaults: defaults).conversationView)
        preferences.conversationView = true
        preferences.talkWhileSpeaking = true
        let reread = VoiceTurnPreferences(defaults: defaults)
        XCTAssertTrue(reread.conversationView)
        XCTAssertTrue(reread.talkWhileSpeaking)
        XCTAssertTrue(defaults.bool(forKey: "omni.voice.conversationView"))
        XCTAssertTrue(defaults.bool(forKey: "omni.voice.talkWhileSpeaking"))
    }
}
