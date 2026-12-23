import XCTest
import OmniClient
@testable import OmniCore

/// Counts `PCMVoiceStream.cancel` calls; waiters resume on a count, no sleeps.
final class CancelRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []
    var count: Int { lock.withLock { calls } }
    func record() {
        let ready: [CheckedContinuation<Void, Never>] = lock.withLock {
            calls += 1
            let due = waiters.filter { calls >= $0.0 }.map(\.1)
            waiters.removeAll { calls >= $0.0 }
            return due
        }
        ready.forEach { $0.resume() }
    }
    func wait(_ target: Int) async {
        await withCheckedContinuation { continuation in
            let now: Bool = lock.withLock {
                if calls >= target { return true }
                waiters.append((target, continuation)); return false
            }
            if now { continuation.resume() }
        }
    }
    func stream() -> PCMVoiceStream {
        let (chunks, _) = AsyncThrowingStream<Data, any Error>.makeStream()
        return PCMVoiceStream(sampleRate: OmniVoiceStream.sampleRate, chunks: chunks, cancel: { self.record() })
    }
}

final class StreamedSpeechTests: XCTestCase {
    func testAssemblerJoinsSamplesSplitAcrossChunks() throws {
        var assembler = PCMFrameAssembler()
        XCTAssertEqual(try assembler.append(Data([0x00, 0x40, 0x00])), [0.5])
        XCTAssertEqual(try assembler.append(Data([0xC0, 0xFF, 0x7F])), [-0.5, Float(32767) / 32768])
        assembler.finish()
        XCTAssertFalse(assembler.droppedTrailingByte)
    }

    func testAssemblerDropsAFinalOddByte() throws {
        var assembler = PCMFrameAssembler()
        XCTAssertEqual(try assembler.append(Data([0x01])), [])
        XCTAssertFalse(assembler.droppedTrailingByte)
        assembler.finish()
        XCTAssertTrue(assembler.droppedTrailingByte)
    }

    func testAssemblerThrowsOverTheCap() {
        var assembler = PCMFrameAssembler(maxBytes: 4)
        XCTAssertThrowsError(try assembler.append(Data(count: 6))) { XCTAssertTrue($0 is PCMStreamOverflow) }
        var split = PCMFrameAssembler(maxBytes: 4)
        XCTAssertNoThrow(try split.append(Data(count: 4)))
        XCTAssertThrowsError(try split.append(Data(count: 2)), "The cap is cumulative")
    }

    func testLedgerCompletesOnlyAfterEndAndLastBuffer() {
        var ledger = StreamPlaybackLedger()
        ledger.scheduled(); ledger.scheduled()
        XCTAssertFalse(ledger.played())
        XCTAssertFalse(ledger.isComplete)
        XCTAssertTrue(ledger.played(), "Pending reached 0 before the end: an underrun")
        XCTAssertFalse(ledger.isComplete)
        ledger.scheduled()
        XCTAssertFalse(ledger.played(), "An underrun is reported once per passage")
        ledger.scheduled()
        ledger.ended()
        XCTAssertFalse(ledger.isComplete, "Ended with a buffer still pending")
        XCTAssertFalse(ledger.played())
        XCTAssertTrue(ledger.isComplete)

        var empty = StreamPlaybackLedger()
        empty.ended()
        XCTAssertTrue(empty.isComplete)
    }

    func testDiscardCancelsOnlyStreams() {
        let recorder = CancelRecorder()
        ReplySpeechRendering.systemVoice("a").discard()
        ReplySpeechRendering.encodedAudio(Data([1])).discard()
        XCTAssertEqual(recorder.count, 0)
        ReplySpeechRendering.streamedPCM(recorder.stream()).discard()
        XCTAssertEqual(recorder.count, 1)
    }
}

/// The feed behind the output-only stream player: a passage that arrives in one burst.
final class StreamPlaybackFeedTests: XCTestCase {
    private func burst(_ count: Int, seconds: Double = 0.1, ahead: Double = 4) -> StreamPlaybackFeed<Int> {
        var feed = StreamPlaybackFeed<Int>(aheadSeconds: ahead)
        for index in 0..<count { feed.append(index, seconds: seconds) }
        return feed
    }
    func testABurstIsHandedOverAFewSecondsAtATimeAndEveryBufferIsHeardInOrder() {
        // 30 s of audio delivered before any of it is heard (a fast engine).
        var feed = burst(300); feed.end()
        var order: [Int] = []
        var holding = feed.take()
        XCTAssertEqual(holding.count, 40, "the player is given 4 s, not the whole passage")
        XCTAssertNil(feed.take().first, "nothing more until some is heard")
        while let item = holding.first {
            holding.removeFirst(); order.append(item.buffer)
            XCTAssertEqual(feed.heard(item.id), .counted)
            holding += feed.take()
            XCTAssertLessThanOrEqual(feed.inFlightSeconds, 4.0001)
        }
        XCTAssertEqual(order, Array(0..<300))
        XCTAssertTrue(feed.isComplete)
        XCTAssertEqual(feed.heardSeconds, 30, accuracy: 0.0001); XCTAssertEqual(feed.receivedSeconds, 30, accuracy: 0.0001)
        XCTAssertEqual(feed.underruns, 0, "audio that all arrived early is never an underrun")
    }
    func testNotCompleteUntilTheLastBufferIsHeardEvenWhenTheStreamEndedLongBefore() {
        var feed = burst(3); feed.end()
        let items = feed.take()
        XCTAssertFalse(feed.isComplete, "the network side finishing is not the audio finishing")
        _ = feed.heard(items[0].id); _ = feed.heard(items[1].id)
        XCTAssertFalse(feed.isComplete)
        _ = feed.heard(items[2].id)
        XCTAssertTrue(feed.isComplete)
    }
    func testWhatThePlayerLostIsPlayedAgainAndLateCallbacksForItAreIgnored() {
        var feed = burst(60); feed.end()
        let first = feed.take()
        XCTAssertEqual(feed.heard(first[0].id), .counted)
        // The engine stopped with 39 buffers in the player: they go back, in order.
        feed.requeueInFlight()
        XCTAssertEqual(feed.requeues, 1); XCTAssertFalse(feed.hasInFlight)
        let again = feed.take()
        XCTAssertEqual(again.first?.buffer, 1, "replay starts at the first unheard buffer")
        XCTAssertEqual(again.map(\.buffer), Array(1...40))
        XCTAssertEqual(feed.heard(first[1].id), .stale, "a callback from before the restart counts nothing")
        XCTAssertEqual(feed.heardSeconds, 0.1, accuracy: 0.0001)
        var holding = again
        while let item = holding.first { holding.removeFirst(); _ = feed.heard(item.id); holding += feed.take() }
        XCTAssertTrue(feed.isComplete)
        XCTAssertEqual(feed.heardSeconds, 6, accuracy: 0.0001, "everything was heard once it was counted")
    }
    func testUnderrunIsReportedOnceOnlyWhenThePlayerRunsDryBeforeTheStreamEnds() {
        var feed = burst(1)
        let one = feed.take()
        XCTAssertEqual(feed.heard(one[0].id), .underrun, "a slow engine: the player ran dry mid-passage")
        feed.append(1, seconds: 0.1)
        let two = feed.take()
        XCTAssertEqual(feed.heard(two[0].id), .counted, "reported once per passage")
        XCTAssertEqual(feed.underruns, 1)
        feed.end(); XCTAssertTrue(feed.isComplete)
    }
    func testStallTimeIsTheBufferNowPlayingPlusTheMargin() {
        var feed = burst(2, seconds: 0.5)
        XCTAssertNil(feed.stallSeconds(margin: 2), "nothing handed over: nothing can stall")
        _ = feed.take()
        XCTAssertEqual(feed.stallSeconds(margin: 2) ?? 0, 2.5, accuracy: 0.0001)
        feed.append(9, seconds: -1); feed.append(9, seconds: .nan)
        XCTAssertEqual(feed.receivedSeconds, 1, accuracy: 0.0001, "an empty or invalid buffer is not audio")
    }
}

final class VoicePassageLogTests: XCTestCase {
    func testPassageRecordsHoldNumbersAndTheEngineOnlyAndTheLogIsBounded() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "passages.json")
        let log = VoicePassageLog(url: url, capacity: 3)
        for index in 0..<5 {
            log.record(VoicePassageRecord(engine: "studio-phonon", index: index, mode: "stream", bytes: 365_000, receivedMs: 7600, heardMs: 7600, wallMs: 7800, restarts: index == 4 ? 1 : 0, outcome: "played"))
        }
        await log.flush()
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        XCTAssertEqual(rows.count, 3, "bounded")
        XCTAssertEqual(rows.compactMap { $0["index"] as? Int }, [2, 3, 4])
        XCTAssertTrue(rows.allSatisfy { Set($0.keys) == ["at", "engine", "index", "mode", "bytes", "receivedMs", "heardMs", "wallMs", "restarts", "underruns", "outcome"] },
                      "no text, voice, thread or request field exists to fill")
        XCTAssertEqual(rows.last?["restarts"] as? Int, 1)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(VoicePassageRecord(engine: String(repeating: "x", count: 500), index: 0, mode: "apple", wallMs: 1, outcome: "played").engine.count, 40)
    }
}

/// "Session paused · Mic off" (and an ended session) can never coexist with a held microphone.
@MainActor final class VoiceMicrophoneReleaseTests: XCTestCase {
    /// Tracks the microphone as the device does: a capture, or the monitor that listens while Omni speaks.
    final class Audio: ConversationAudio {
        var capturing = false, monitoring = false
        var failsStart = false
        /// A device that does not release on `cancel()` the first time (the fault the check exists for).
        var stuck = false
        var cancels = 0
        var holdsMicrophone: Bool { capturing || monitoring }
        func start() async throws { if failsStart { throw CancellationError() }; capturing = true }
        func finish() async throws -> String { capturing = false; return "What does Thursday look like" }
        func cancel() { cancels += 1; if stuck { stuck = false; return }; capturing = false; monitoring = false }
        var interruptionEnabled = false
        func configureInterruption(enabled: Bool, receive: @escaping @MainActor (VoiceInterruptionEvent) -> Void) { interruptionEnabled = enabled }
        /// A reply plays with the microphone listening for a cut-in (the per-passage monitor).
        func speak(_ text: String) { if interruptionEnabled { monitoring = true } }
        func waitForPlayback() async { monitoring = false }
        func silence() {}
        func listenWhileAnswering() { monitoring = true }
        func cutIn() async throws { monitoring = false; capturing = true }
    }
    private func assertReleased(_ voice: VoiceConversation, _ audio: Audio, _ step: String, file: StaticString = #filePath, line: UInt = #line) {
        if voice.state == .paused || voice.state == .off {
            XCTAssertFalse(audio.holdsMicrophone, "\(step): \(voice.state) with the microphone held", file: file, line: line)
        }
    }
    func testEveryWayIntoPausedOrOffReleasesTheMicrophone() async {
        let audio = Audio(); let voice = VoiceConversation(audio: audio)
        voice.configureConversation(view: true, talkWhileSpeaking: true)
        // Listening, then Pause.
        await voice.start(); XCTAssertTrue(audio.holdsMicrophone)
        voice.pause(); assertReleased(voice, audio, "pause while listening"); XCTAssertEqual(voice.state, .paused)
        // Resume, send, Omni works with the live microphone, then Pause.
        await voice.start()
        await voice.finish { _ in true }
        XCTAssertTrue(audio.monitoring, "the live microphone listens while Omni works")
        voice.pause(); assertReleased(voice, audio, "pause while Omni works")
        // Resume, then the session is ended.
        await voice.start()
        voice.cancel(); assertReleased(voice, audio, "end while listening"); XCTAssertEqual(voice.state, .off)
        // A start that fails.
        audio.failsStart = true
        await voice.start(); assertReleased(voice, audio, "failed start")
        audio.failsStart = false
        // A cut-in (capture again), then Pause.
        await voice.start(); await voice.finish { _ in true }
        await voice.cutIn(); XCTAssertTrue(audio.capturing)
        voice.pause(); assertReleased(voice, audio, "pause after a cut-in")
        voice.cancel(); assertReleased(voice, audio, "end")
    }
    /// The small panel (conversation view off) with Interrupt by speaking: "Session paused · Mic off" while a reply
    /// was playing with the microphone listening, and every other way into paused or off.
    func testThePanelsPausedMicOffStateNeverCoexistsWithARunningCapture() async {
        let audio = Audio(); let voice = VoiceConversation(audio: audio)
        voice.configureConversation(view: false, talkWhileSpeaking: true)
        voice.acousticInterruptionEnabled = true
        XCTAssertFalse(voice.liveMicrophone, "the panel has no live microphone while Omni works")
        await voice.start(); XCTAssertTrue(audio.holdsMicrophone)
        voice.pause(); assertReleased(voice, audio, "panel: pause while listening")
        await voice.start()
        await voice.finish { _ in true }
        XCTAssertFalse(audio.holdsMicrophone, "panel: the microphone is off while Omni works")
        voice.consume([.streamingText(id: "r1", text: "Here is the plan for Thursday.", isFinal: true)], running: false)
        XCTAssertTrue(audio.monitoring, "panel: the microphone listens while the reply plays")
        voice.pause(); assertReleased(voice, audio, "panel: pause while the reply plays"); XCTAssertEqual(voice.state, .paused)
        await voice.start()
        voice.cancel(); assertReleased(voice, audio, "panel: end"); XCTAssertEqual(voice.state, .off)
    }
    func testAMicrophoneStillHeldAfterPauseIsReleasedAgainRatherThanLeftOn() async {
        let audio = Audio(); let voice = VoiceConversation(audio: audio)
        await voice.start()
        audio.stuck = true
        let before = audio.cancels
        voice.pause()
        XCTAssertEqual(voice.state, .paused)
        XCTAssertFalse(audio.holdsMicrophone, "the check released it")
        XCTAssertEqual(audio.cancels - before, 2, "one normal stop, one enforced")
    }
}

final class VoiceDiagnosticsExportTests: XCTestCase {
    func testTheCopiedDiagnosticsHoldEventNamesTimesAndPassageNumbersOnly() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let events = VoiceEventLog(url: directory.appending(path: "events.json"))
        let passages = VoicePassageLog(url: directory.appending(path: "passages.json"))
        events.record(.sessionStart); events.record(.streamStalled); events.record(.captureActivationInsufficientPriority)
        passages.record(VoicePassageRecord(engine: "studio-phonon", index: 0, mode: "stream", bytes: 365_000, receivedMs: 7600, heardMs: 3100, wallMs: 9000, restarts: 1, outcome: "stalled"))
        await events.flush(); await passages.flush()
        let json = await VoiceDiagnosticsExport.json(events: events, passages: passages, app: "Omni 1.0 (43) iOS", now: Date(timeIntervalSince1970: 1_800_000_000))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["app", "events", "exportedAt", "passages"])
        XCTAssertEqual(object["app"] as? String, "Omni 1.0 (43) iOS")
        let loggedEvents = try XCTUnwrap(object["events"] as? [[String: Any]])
        XCTAssertEqual(loggedEvents.compactMap { $0["event"] as? String }, ["sessionStart", "streamStalled", "captureActivationInsufficientPriority"])
        XCTAssertTrue(loggedEvents.allSatisfy { Set($0.keys) == ["at", "event"] })
        let loggedPassages = try XCTUnwrap(object["passages"] as? [[String: Any]])
        XCTAssertEqual(loggedPassages.first?["engine"] as? String, "studio-phonon"); XCTAssertEqual(loggedPassages.first?["heardMs"] as? Int, 3100)
        // A second process (a fresh log on the same files) exports what was saved.
        let again = await VoiceDiagnosticsExport.json(events: VoiceEventLog(url: directory.appending(path: "events.json")), passages: VoicePassageLog(url: directory.appending(path: "passages.json")), app: "x")
        XCTAssertTrue(again.contains("streamStalled") && again.contains("studio-phonon"))
        // Nothing logged: still valid JSON.
        let empty = await VoiceDiagnosticsExport.json(events: VoiceEventLog(url: nil), passages: VoicePassageLog(url: nil), app: "x")
        XCTAssertTrue(empty.contains("\"events\":[]"))
    }
}

