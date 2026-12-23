import Foundation
import XCTest
@testable import OmniCore

final class VoiceBackgroundPolicyTests: XCTestCase {
    @MainActor private func fresh(_ configure: (UserDefaults) -> Void = { _ in }) -> VoiceTurnPreferences {
        let defaults = UserDefaults(suiteName: "background-\(UUID().uuidString)")!
        configure(defaults)
        return VoiceTurnPreferences(defaults: defaults)
    }

    @MainActor func testKeepVoiceOnInTheBackgroundIsOnUnlessThisDeviceTurnedItOff() {
        XCTAssertTrue(fresh().keepsVoiceInBackground, "he asked for it: on by default")
        XCTAssertFalse(fresh { $0.set(false, forKey: "omni.voice.keepsVoiceInBackground") }.keepsVoiceInBackground, "an explicit off is kept")
        let suite = "background-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertNil(defaults.object(forKey: "omni.voice.keepsVoiceInBackground"), "nothing is written until he chooses")
        let prefs = VoiceTurnPreferences(defaults: defaults)
        _ = prefs.keepsVoiceInBackground
        XCTAssertNil(defaults.object(forKey: "omni.voice.keepsVoiceInBackground"))
        prefs.keepsVoiceInBackground = false
        XCTAssertFalse(VoiceTurnPreferences(defaults: defaults).keepsVoiceInBackground)
    }

    func testLeavingTheAppKeepsALiveSessionOnlyWhenTheSettingIsOn() {
        XCTAssertEqual(VoiceBackground.sceneLeft(keepsInBackground: true, sessionActive: true), .keepRunning)
        XCTAssertEqual(VoiceBackground.sceneLeft(keepsInBackground: false, sessionActive: true), .end, "off: today's rule")
        XCTAssertEqual(VoiceBackground.sceneLeft(keepsInBackground: true, sessionActive: false), .nothing)
        // Only a session he started may act from the background or behind the lock; nothing new starts there.
        XCTAssertTrue(VoiceBackground.mayAct(active: true, locked: false, keepsInBackground: false, sessionActive: false))
        XCTAssertTrue(VoiceBackground.mayAct(active: false, locked: true, keepsInBackground: true, sessionActive: true))
        XCTAssertFalse(VoiceBackground.mayAct(active: false, locked: false, keepsInBackground: true, sessionActive: false))
        XCTAssertFalse(VoiceBackground.mayAct(active: false, locked: false, keepsInBackground: false, sessionActive: true))
        XCTAssertFalse(VoiceBackground.mayAct(active: true, locked: true, keepsInBackground: true, sessionActive: false), "locked: no new session")
        XCTAssertTrue(VoiceBackground.privacyBlocksVoice(locked: true, keepsInBackground: false, sessionActive: true))
        XCTAssertTrue(VoiceBackground.privacyBlocksVoice(locked: true, keepsInBackground: true, sessionActive: false))
        XCTAssertFalse(VoiceBackground.privacyBlocksVoice(locked: true, keepsInBackground: true, sessionActive: true))
        XCTAssertFalse(VoiceBackground.privacyBlocksVoice(locked: false, keepsInBackground: false, sessionActive: true))
    }

    func testAnInterruptionPausesAndOnlyACallHeWasListeningThroughResumesByItself() {
        var memory = VoiceAudioInterruptions()
        XCTAssertEqual(memory.began(state: .listening, keepsInBackground: true), .pause)
        XCTAssertTrue(memory.ended(shouldResume: true, state: .paused), "a call ended and he was listening")
        XCTAssertEqual(memory.began(state: .listening, keepsInBackground: true), .pause)
        XCTAssertFalse(memory.ended(shouldResume: false, state: .paused), "another app kept the audio: he taps Resume")
        XCTAssertEqual(memory.began(state: .speaking, keepsInBackground: true), .pause)
        XCTAssertFalse(memory.ended(shouldResume: true, state: .paused), "a reply is never replayed by itself")
        XCTAssertEqual(memory.began(state: .listening, keepsInBackground: true), .pause)
        XCTAssertFalse(memory.ended(shouldResume: true, state: .off), "ended meanwhile: nothing starts")
        XCTAssertEqual(memory.began(state: .answering, keepsInBackground: false), .end, "setting off: voice ends, as before")
        XCTAssertEqual(memory.began(state: .off, keepsInBackground: true), .nothing)
        XCTAssertEqual(memory.began(state: .paused, keepsInBackground: true), .nothing)
        XCTAssertFalse(memory.ended(shouldResume: true, state: .paused))
    }

    func testTheBackgroundSessionEndsAfterTenMinutesWithNoSpeechAndNothingPlaying() {
        XCTAssertEqual(VoiceBackground.idleLimitSeconds, 600)
        var watch = VoiceIdleWatch(now: 1000)
        XCTAssertFalse(watch.expired(now: 1599, state: .listening, heardAt: nil))
        XCTAssertTrue(watch.expired(now: 1600, state: .listening, heardAt: nil), "ten silent minutes: the microphone is not left open")
        // His speech, or Omni speaking, restarts the ten minutes.
        watch = VoiceIdleWatch(now: 1000)
        XCTAssertFalse(watch.expired(now: 1500, state: .listening, heardAt: 1400))
        XCTAssertFalse(watch.expired(now: 1999, state: .listening, heardAt: 1400))
        XCTAssertTrue(watch.expired(now: 2000, state: .listening, heardAt: 1400))
        watch = VoiceIdleWatch(now: 0)
        XCTAssertFalse(watch.expired(now: 900, state: .speaking, heardAt: nil), "a long reply is not silence")
        XCTAssertFalse(watch.expired(now: 1400, state: .answering, heardAt: nil))
        XCTAssertTrue(watch.expired(now: 1500, state: .answering, heardAt: nil))
        var paused = VoiceIdleWatch(now: 0)
        XCTAssertTrue(paused.expired(now: 600, state: .paused, heardAt: nil), "a paused session ends too")
        var off = VoiceIdleWatch(now: 0)
        XCTAssertFalse(off.expired(now: 6000, state: .off, heardAt: nil))
    }

    func testTheLockScreenShowsOnlyOmniAndItsStateAndItsButtonsFollowTheSession() {
        let states: [VoiceConversation.State] = [.off, .preparing, .listening, .transcribing, .answering, .speaking, .paused]
        let allowed: Set<String> = ["Listening", "Thinking", "Speaking", "Paused", "Microphone muted"]
        for state in states {
            for muted in [false, true] {
                if let status = VoiceRemote.status(state, muted: muted) { XCTAssertTrue(allowed.contains(status), "\(state): \(status)") }
                else { XCTAssertEqual(state, .off) }
            }
        }
        XCTAssertEqual(VoiceRemote.status(.answering, muted: false), "Thinking")
        XCTAssertEqual(VoiceRemote.action(for: .pause, state: .speaking), .pause)
        XCTAssertEqual(VoiceRemote.action(for: .pause, state: .paused), .nothing)
        XCTAssertEqual(VoiceRemote.action(for: .play, state: .paused), .resume)
        XCTAssertEqual(VoiceRemote.action(for: .play, state: .listening), .nothing)
        XCTAssertEqual(VoiceRemote.action(for: .toggle, state: .listening), .pause, "an AirPods press while listening")
        XCTAssertEqual(VoiceRemote.action(for: .toggle, state: .paused), .resume)
        XCTAssertEqual(VoiceRemote.action(for: .toggle, state: .off), .nothing)
        XCTAssertEqual(VoiceRemote.action(for: .stop, state: .answering), .end)
        XCTAssertEqual(VoiceRemote.action(for: .stop, state: .off), .nothing)
        XCTAssertTrue(VoiceRemote.isPlaying(.answering)); XCTAssertFalse(VoiceRemote.isPlaying(.paused))
    }
}

/// The conversation as the voice control drives it when the app leaves the foreground or locks.
@MainActor final class VoiceBackgroundConversationTests: XCTestCase {
    final class Audio: ConversationAudio {
        var capturing = false, monitoring = false, talkOverAllowed = true, listens = 0
        var holdsMicrophone: Bool { capturing || monitoring }
        func start() async throws { capturing = true }
        func finish() async throws -> String { capturing = false; return "What does Thursday look like" }
        func cancel() { capturing = false; monitoring = false }
        func speak(_ text: String) {}
        func waitForPlayback() async { monitoring = false }
        func silence() {}
        func listenWhileAnswering() { listens += 1; monitoring = true }
        func setTalkOverAllowed(_ allowed: Bool) { talkOverAllowed = allowed; if !allowed { monitoring = false } }
    }
    /// What `ConversationVoiceControl.privacyChanged` does.
    private func lock(_ voice: VoiceConversation, keeps: Bool) {
        voice.setPrivacyLocked(VoiceBackground.privacyBlocksVoice(locked: true, keepsInBackground: keeps, sessionActive: voice.isSessionActive))
    }

    func testWithTheSettingOnTheSessionKeepsListeningBehindTheLockAndOffItEndsAsBefore() async {
        let audio = Audio(); let voice = VoiceConversation(audio: audio)
        await voice.start(); XCTAssertEqual(voice.state, .listening)
        // He locks the phone (the app backgrounds and the privacy lock engages).
        XCTAssertEqual(VoiceBackground.sceneLeft(keepsInBackground: true, sessionActive: voice.isSessionActive), .keepRunning)
        lock(voice, keeps: true)
        XCTAssertEqual(voice.state, .listening, "voice continues behind the lock"); XCTAssertTrue(audio.capturing)
        await voice.finish { _ in true }
        XCTAssertEqual(voice.state, .answering, "his turn was sent from the lock screen")
        voice.cancel()
        // Setting off: the lock ends it, and the microphone is released.
        let quiet = Audio(); let ended = VoiceConversation(audio: quiet)
        await ended.start()
        XCTAssertEqual(VoiceBackground.sceneLeft(keepsInBackground: false, sessionActive: ended.isSessionActive), .end)
        lock(ended, keeps: false)
        XCTAssertEqual(ended.state, .off); XCTAssertFalse(quiet.holdsMicrophone)
    }

    func testNothingStartsBehindTheLockOnceTheSessionHasEnded() async {
        let audio = Audio(); let voice = VoiceConversation(audio: audio)
        await voice.start()
        lock(voice, keeps: true)
        voice.cancel()   // ended from the lock screen, or by the silence limit
        lock(voice, keeps: true)   // what the control does once the state is off
        XCTAssertFalse(voice.canStart, "a new session needs him to unlock")
        await voice.start()
        XCTAssertEqual(voice.state, .off); XCTAssertFalse(audio.holdsMicrophone)
        voice.setPrivacyLocked(false)
        XCTAssertTrue(voice.canStart)
    }

    func testPausedBehindTheLockResumesFromTheLockScreenAndPauseReleasesTheMicrophone() async {
        let audio = Audio(); let voice = VoiceConversation(audio: audio)
        await voice.start()
        lock(voice, keeps: true)
        voice.pause()   // the lock screen's pause, an interruption, or the headphones removed
        XCTAssertEqual(voice.state, .paused); XCTAssertFalse(audio.holdsMicrophone)
        XCTAssertEqual(VoiceRemote.action(for: .play, state: voice.state), .resume)
        XCTAssertTrue(voice.canStart, "a session he started may resume behind the lock")
        await voice.start()
        XCTAssertEqual(voice.state, .listening)
        voice.cancel()
    }

    func testARouteChangeMidSessionTurnsListeningOverOmniOffAndOnAgain() async {
        let audio = Audio(); let voice = VoiceConversation(audio: audio)
        voice.configureConversation(view: true, talkWhileSpeaking: true)
        await voice.start()
        await voice.finish { _ in true }
        XCTAssertEqual(voice.state, .answering); XCTAssertTrue(voice.liveMicrophone); XCTAssertTrue(audio.monitoring)
        // AirPlay picked mid-reply.
        voice.updateTalkOverRoute(unavailable: VoiceOutputRoute.talkOverUnavailable(on: .airPlay))
        XCTAssertFalse(voice.liveMicrophone); XCTAssertFalse(audio.talkOverAllowed); XCTAssertFalse(audio.monitoring)
        XCTAssertEqual(voice.liveMicrophoneNote, "Omni can't hear you over AirPlay.")
        // Back to the built-in speaker: listening over Omni again, at once.
        let before = audio.listens
        voice.updateTalkOverRoute(unavailable: nil)
        XCTAssertTrue(voice.liveMicrophone); XCTAssertTrue(audio.talkOverAllowed); XCTAssertNil(voice.liveMicrophoneNote)
        XCTAssertEqual(audio.listens, before + 1)
        voice.cancel()
        voice.updateTalkOverRoute(unavailable: "ignored")
        XCTAssertNil(voice.liveMicrophoneNote, "no session: the next one reads the route itself")
    }

    func testHisSpeechIsTimedForTheSilenceLimit() async {
        final class Sink: ConversationAudio {
            var receive: (@MainActor (VoiceActivityEvent) -> Void)?
            func configureActivity(enabled: Bool, receive: @escaping @MainActor (VoiceActivityEvent) -> Void) { self.receive = receive }
            func start() async throws {}
            func finish() async throws -> String { "" }
            func cancel() {}
            func speak(_ text: String) {}
            func waitForPlayback() async {}
            func silence() {}
        }
        let sink = Sink(); let listened = VoiceConversation(audio: sink)
        listened.configureEndpoint(mode: .automatic, pauseSeconds: 2)
        await listened.start()
        let activity = sink.receive
        XCTAssertNil(listened.lastHeardSpeechAt)
        let now = ProcessInfo.processInfo.systemUptime
        activity?(.frame(VoiceActivityFrame(audioTime: 1, capturedAt: now, duration: 0.256, isSpeech: true)))
        XCTAssertNotNil(listened.lastHeardSpeechAt)
        var watch = VoiceIdleWatch(now: now - 700)
        XCTAssertFalse(watch.expired(now: now + 1, state: listened.state, heardAt: listened.lastHeardSpeechAt), "he just spoke")
        listened.cancel()
    }
}
