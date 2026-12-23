@preconcurrency import AVFoundation
import OmniClient
import OmniCore
@testable import OmniUI
import OmniVoiceKit
import XCTest

/// The output-only stream player with a fake audio sink: passages that arrive in one burst (an
/// engine far faster than real time), back to back, and a sink that stops reporting audio heard.
@MainActor final class StreamedPassagePlaybackTests: XCTestCase {
    /// Plays each scheduled buffer on a later main-actor hop, in order, unless told to go silent.
    @MainActor final class FakeSink: StreamedSpeechSink {
        var engineChanged: (@MainActor () -> Void)?
        private var held: [(frames: Int, completion: @Sendable () -> Void)] = []
        private var draining = false
        private(set) var restarts = 0
        private(set) var heardFrames = 0
        private(set) var maxHeldFrames = 0
        private(set) var scheduledBuffers = 0
        /// While true nothing is played and nothing completes (a stopped audio engine).
        var silent = false
        var failsRestart = false
        /// Go silent after this many more buffers were heard.
        var goSilentAfter: Int?
        func restart() throws {
            if failsRestart { throw CancellationError() }
            held = []; restarts += 1; silent = false
        }
        func schedule(_ buffer: AVAudioPCMBuffer, completion: @escaping @Sendable () -> Void) {
            held.append((Int(buffer.frameLength), completion)); scheduledBuffers += 1
            maxHeldFrames = max(maxHeldFrames, held.reduce(0) { $0 + $1.frames })
            drain()
        }
        /// The engine stopped under the player: what it held is gone, and it says so.
        func loseEverything() { held = []; silent = true; engineChanged?() }
        private func drain() {
            guard !draining else { return }
            draining = true
            Task { @MainActor in
                defer { self.draining = false }
                while !self.silent, !self.held.isEmpty {
                    // Hearing a buffer takes time; reading a burst from the network does not.
                    try? await Task.sleep(for: .microseconds(500))
                    guard !self.silent, !self.held.isEmpty else { break }
                    let next = self.held.removeFirst()
                    self.heardFrames += next.frames
                    next.completion()
                    if let left = self.goSilentAfter { self.goSilentAfter = left - 1; if left - 1 <= 0 { self.goSilentAfter = nil; self.silent = true } }
                }
            }
        }
    }
    final class Events: @unchecked Sendable {
        private let lock = NSLock(); private var items: [VoiceDiagnosticEvent] = []
        func add(_ event: VoiceDiagnosticEvent) { lock.withLock { items.append(event) } }
        var all: [VoiceDiagnosticEvent] { lock.withLock { items } }
    }
    /// `seconds` of 24 kHz mono s16le, cut in the transport's 4,800-byte chunks, all available at once.
    private func burst(seconds: Double, fails: Bool = false) -> (PCMVoiceStream, cancelled: () -> Int) {
        let (chunks, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
        var left = Int(seconds * 48_000)
        while left > 0 { let size = min(4800, left); continuation.yield(Data(repeating: 0, count: size)); left -= size }
        if fails { continuation.finish(throwing: URLError(.networkConnectionLost)) } else { continuation.finish() }
        let cancels = OSAllocatedUnfairLockBox()
        return (PCMVoiceStream(sampleRate: 24_000, chunks: chunks, cancel: { cancels.increment() }), { cancels.value })
    }
    final class OSAllocatedUnfairLockBox: @unchecked Sendable {
        private let lock = NSLock(); private var count = 0
        func increment() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }
    private func eventually(timeout: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline { if condition() { return true }; try? await Task.sleep(for: .milliseconds(2)) }
        return condition()
    }
    private func play(_ stream: PCMVoiceStream, into sink: FakeSink, events: Events = Events(), stallMargin: Double = 30, firstAudioMargin: Double = 30,
                      heard: @escaping @MainActor (Double) -> Void = { _ in }) async -> (StreamPassageSummary?, Int) {
        var summaries: [StreamPassageSummary] = []
        let playback = StreamedPassagePlayback(sink: sink, stream: stream, stallMargin: stallMargin, firstAudioMargin: firstAudioMargin,
                                               diagnostic: { events.add($0) }, heard: heard, finished: { summaries.append($0) })
        playback.start()
        _ = await eventually { !summaries.isEmpty }
        // A second callback would be a second completion of one passage.
        try? await Task.sleep(for: .milliseconds(30))
        return (summaries.first, summaries.count)
    }

    func testALongPassageDeliveredInOneBurstIsHeardToTheEnd() async {
        // 30 s of audio, all of it available before playback starts (about what a 500-character passage is).
        let sink = FakeSink(); let events = Events()
        var counted = 0.0
        let (stream, _) = burst(seconds: 30)
        let (summary, calls) = await play(stream, into: sink, events: events, heard: { counted += $0 })
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(summary?.outcome, .played)
        XCTAssertEqual(summary?.bytes, 1_440_000)
        XCTAssertEqual(summary?.receivedSeconds ?? 0, 30, accuracy: 0.001); XCTAssertEqual(summary?.heardSeconds ?? 0, 30, accuracy: 0.001)
        XCTAssertEqual(counted, 30, accuracy: 0.001, "the played position advances buffer by buffer")
        XCTAssertEqual(sink.heardFrames, 720_000)
        XCTAssertLessThanOrEqual(sink.maxHeldFrames, Int(4.2 * 24_000), "the player holds a few seconds, never the whole burst")
        XCTAssertEqual(summary?.restarts, 0); XCTAssertEqual(summary?.underruns, 0)
        XCTAssertTrue(events.all.isEmpty, "a burst is not an underrun, a stall or a truncation")
    }

    func testSeveralBurstPassagesBackToBackEachFinishExactlyOnceOnTheSameSink() async {
        let sink = FakeSink(); let events = Events()
        for seconds in [1.7, 16.0, 0.3, 22.0, 7.6] {
            let (stream, _) = burst(seconds: seconds)
            let (summary, calls) = await play(stream, into: sink, events: events)
            XCTAssertEqual(calls, 1, "\(seconds) s")
            XCTAssertEqual(summary?.outcome, .played, "\(seconds) s")
            XCTAssertEqual(summary?.heardSeconds ?? 0, seconds, accuracy: 0.001)
        }
        XCTAssertEqual(sink.restarts, 0); XCTAssertTrue(events.all.isEmpty)
        XCTAssertNil(sink.engineChanged, "a finished passage leaves no handler behind for the next one")
    }

    func testAPlayerThatStopsReportingMidPassageIsRestartedAndTheUnheardAudioPlays() async {
        // The defect: audio queued in a player whose engine stopped was never heard and never
        // completed, so the reply went silent and stayed silent until the session was restarted.
        let sink = FakeSink(); let events = Events()
        sink.goSilentAfter = 25
        let (stream, cancelled) = burst(seconds: 12)
        let (summary, calls) = await play(stream, into: sink, events: events, stallMargin: 0.3, firstAudioMargin: 0.3)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(summary?.outcome, .played, "the passage ends heard, not hanging")
        XCTAssertEqual(summary?.restarts, 1)
        XCTAssertEqual(summary?.heardSeconds ?? 0, 12, accuracy: 0.001, "everything that arrived was heard")
        XCTAssertEqual(sink.restarts, 1)
        XCTAssertEqual(events.all, [.streamStalled, .streamPlayerRestarted])
        XCTAssertEqual(cancelled(), 0)
    }

    func testAnEngineChangeUnderThePlayerRestartsAtOnceWithoutWaitingForTheWatchdog() async {
        let sink = FakeSink(); let events = Events()
        let (stream, _) = burst(seconds: 8)
        var summaries: [StreamPassageSummary] = []
        // A watchdog far too slow to help: only the engine-change path can save this passage in time.
        let playback = StreamedPassagePlayback(sink: sink, stream: stream, stallMargin: 600, firstAudioMargin: 600, diagnostic: { events.add($0) }, heard: { _ in }, finished: { summaries.append($0) })
        sink.silent = true
        playback.start()
        let holding = await eventually { sink.scheduledBuffers >= 40 }
        XCTAssertTrue(holding)
        sink.loseEverything() // a route change: the engine stopped with four seconds queued
        let finished = await eventually { !summaries.isEmpty }
        XCTAssertTrue(finished)
        XCTAssertEqual(summaries.first?.outcome, .played); XCTAssertEqual(summaries.first?.restarts, 1)
        XCTAssertEqual(summaries.first?.heardSeconds ?? 0, 8, accuracy: 0.001)
        XCTAssertEqual(events.all, [.streamPlayerRestarted])
    }

    func testAPlayerThatCannotBeRecoveredEndsThePassageAsStalledInsteadOfSilence() async {
        for failsRestart in [false, true] {
            let sink = FakeSink(); let events = Events()
            sink.silent = true; sink.failsRestart = failsRestart
            if !failsRestart { sink.goSilentAfter = nil }
            // Stays silent after every restart.
            let (stream, cancelled) = burst(seconds: 5)
            var summaries: [StreamPassageSummary] = []
            let playback = StreamedPassagePlayback(sink: sink, stream: stream, stallMargin: 0.03, firstAudioMargin: 0.03, diagnostic: { events.add($0) }, heard: { _ in }, finished: { summaries.append($0) })
            playback.start()
            // Each restart clears `silent` in the fake; keep it silent to model a route that never comes back.
            let silencer = Task { @MainActor in while !Task.isCancelled { sink.silent = true; try? await Task.sleep(for: .milliseconds(1)) } }
            let finished = await eventually { !summaries.isEmpty }
            silencer.cancel()
            XCTAssertTrue(finished, "a passage always ends")
            XCTAssertEqual(summaries.count, 1)
            XCTAssertEqual(summaries.first?.outcome, .stalled)
            XCTAssertEqual(events.all.last, .streamStallUnrecovered)
            XCTAssertLessThanOrEqual(sink.restarts, 2, "tried twice, then said so")
            XCTAssertEqual(cancelled(), 1, "the abandoned stream is released")
        }
    }

    func testATruncatedStreamPlaysWhatArrivedAndAnEmptyOneFailsBeforeAudio() async {
        let sink = FakeSink(); let events = Events()
        let (cut, _) = burst(seconds: 3, fails: true)
        let (summary, _) = await play(cut, into: sink, events: events)
        XCTAssertEqual(summary?.outcome, .truncated); XCTAssertEqual(summary?.heardSeconds ?? 0, 3, accuracy: 0.001)
        XCTAssertEqual(events.all, [.streamTruncated])
        let (empty, _) = burst(seconds: 0)
        let (none, calls) = await play(empty, into: sink)
        XCTAssertEqual(none?.outcome, .failedBeforeAudio); XCTAssertEqual(calls, 1)
        let (failed, _) = burst(seconds: 0, fails: true)
        let (nothing, _) = await play(failed, into: sink)
        XCTAssertEqual(nothing?.outcome, .failedBeforeAudio)
    }

    func testCancelStopsWithoutACallbackAndReleasesTheStream() async {
        let sink = FakeSink(); sink.silent = true
        let (stream, cancelled) = burst(seconds: 10)
        var summaries: [StreamPassageSummary] = []
        let playback = StreamedPassagePlayback(sink: sink, stream: stream, stallMargin: 0.02, firstAudioMargin: 0.02, diagnostic: { _ in }, heard: { _ in }, finished: { summaries.append($0) })
        playback.start()
        _ = await eventually { sink.scheduledBuffers > 0 }
        playback.cancel()
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertTrue(summaries.isEmpty, "silencing a reply is not a finished or stalled passage")
        XCTAssertEqual(cancelled(), 1); XCTAssertEqual(sink.restarts, 0, "a cancelled passage's watchdog never fires")
    }
}

@MainActor final class VoiceScreenAwakeTests: XCTestCase {
    func testTheScreenStaysOnWhileAnyVoiceSessionIsLiveAndIsReleasedWhenPausedOrOff() {
        var applied: [Bool] = []
        let awake = VoiceScreenAwake { applied.append($0) }
        let thread = UUID(), composer = UUID()
        awake.update(thread, state: .off); XCTAssertEqual(applied, [], "an idle control changes nothing")
        awake.update(thread, state: .preparing); awake.update(thread, state: .listening); awake.update(thread, state: .answering); awake.update(thread, state: .speaking)
        XCTAssertEqual(applied, [true], "set once for the whole hands-free turn: listening, working and speaking")
        awake.update(composer, state: .listening)
        awake.update(thread, state: .paused)
        XCTAssertEqual(applied, [true], "another live session still needs it")
        awake.release(composer)
        XCTAssertEqual(applied, [true, false], "paused or ended: the device may lock again")
        awake.update(thread, state: .transcribing); awake.release(thread)
        XCTAssertEqual(applied, [true, false, true, false])
        for state in [VoiceConversation.State.off, .paused] { XCTAssertFalse(VoiceScreenAwake.keepsAwake(state)) }
    }
    #if os(macOS)
    /// The Mac holds one idle-sleep assertion while a session is live and releases it on pause or end.
    func testTheMacHoldsOneSleepAssertionOnlyWhileASessionIsLive() {
        var begun = 0, ended = 0
        let mac = MacAwake(begin: { begun += 1; return NSObject() }, end: { _ in ended += 1 })
        let awake = VoiceScreenAwake { mac.set($0) }
        let thread = UUID(), composer = UUID()
        awake.update(thread, state: .listening); awake.update(thread, state: .answering); awake.update(composer, state: .speaking)
        XCTAssertTrue(mac.isHeld); XCTAssertEqual(begun, 1, "one assertion for every live session")
        awake.update(thread, state: .paused); XCTAssertTrue(mac.isHeld, "another session is still live")
        awake.update(composer, state: .off)
        XCTAssertFalse(mac.isHeld); XCTAssertEqual(ended, 1, "released when the last one pauses or ends")
        mac.set(false); XCTAssertEqual(ended, 1, "releasing twice ends nothing twice")
    }
    /// The real assertion: ProcessInfo accepts it without any entitlement and ends it again.
    func testTheRealMacAssertionBeginsAndEnds() {
        let mac = MacAwake()
        mac.set(true); XCTAssertTrue(mac.isHeld)
        mac.set(true); XCTAssertTrue(mac.isHeld)
        mac.set(false); XCTAssertFalse(mac.isHeld)
    }
    #endif
}


/// Streamed passages on the echo-cancelled engine (the microphone is live so the owner can talk over Omni).
@MainActor final class DuplexStreamSinkTests: XCTestCase {
    /// The engine's playback as `AudioIO` offers it: a bounded queue (2 s admitted), buffers heard in order.
    @MainActor final class FakeDuplex: DuplexSpeechPlayback {
        private var held: [(seconds: Double, completion: @Sendable () -> Void)] = []
        private var waiters: [CheckedContinuation<Void, Error>] = []
        private var draining = false
        private(set) var order: [Int] = []
        private(set) var maxHeldSeconds = 0.0
        private(set) var restarts = 0
        var refusesAfter: Int?          // the engine stops after this many more buffers were accepted
        var stopped = false
        var failsRestart = false
        func play(_ buffer: AVAudioPCMBuffer, completion: @escaping @Sendable () -> Void) async throws {
            if stopped { throw SpeechPlaybackFailure.engineInactive }
            let seconds = Double(buffer.frameLength) / buffer.format.sampleRate
            while heldSeconds + seconds > 2.0001 {
                try await withCheckedThrowingContinuation { waiters.append($0) }
                if stopped { throw SpeechPlaybackFailure.engineInactiveWhileQueued }
            }
            if let left = refusesAfter { refusesAfter = left - 1; if left <= 0 { refusesAfter = nil; stopped = true; held = []; throw SpeechPlaybackFailure.engineInactive } }
            // The first sample carries the buffer's place in the stream.
            order.append(Int((buffer.floatChannelData?[0][0] ?? 0) * 32768))
            held.append((seconds, completion)); maxHeldSeconds = max(maxHeldSeconds, heldSeconds)
            drain()
        }
        func restartPlayback() throws {
            if failsRestart { throw SpeechPlaybackFailure.captureMissing }
            restarts += 1; stopped = false; held = []
            let pending = waiters; waiters = []; pending.forEach { $0.resume(throwing: CancellationError()) }
        }
        private var heldSeconds: Double { held.reduce(0) { $0 + $1.seconds } }
        private func drain() {
            guard !draining else { return }
            draining = true
            Task { @MainActor in
                defer { self.draining = false }
                while !self.stopped, !self.held.isEmpty {
                    try? await Task.sleep(for: .microseconds(300))
                    guard !self.stopped, !self.held.isEmpty else { break }
                    self.held.removeFirst().completion()
                    let ready = self.waiters; self.waiters = []; ready.forEach { $0.resume() }
                }
            }
        }
    }
    /// A burst: `count` chunks of 0.1 s, all available at once; chunk n starts with sample value n.
    private func burst(_ count: Int) -> PCMVoiceStream {
        let (chunks, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
        for index in 0..<count {
            var data = Data(repeating: 0, count: 4800)
            data[0] = UInt8(index & 0xff); data[1] = UInt8(index >> 8)
            continuation.yield(data)
        }
        continuation.finish()
        return PCMVoiceStream(sampleRate: 24_000, chunks: chunks, cancel: {})
    }
    private func eventually(timeout: Duration = .seconds(8), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline { if condition() { return true }; try? await Task.sleep(for: .milliseconds(2)) }
        return condition()
    }
    private func play(_ stream: PCMVoiceStream, on duplex: FakeDuplex, events: StreamedPassagePlaybackTests.Events = .init()) async -> StreamPassageSummary? {
        var summaries: [StreamPassageSummary] = []
        let playback = StreamedPassagePlayback(sink: DuplexStreamSink(audio: duplex), stream: stream, aheadSeconds: 1.5, stallMargin: 30, firstAudioMargin: 30,
                                               diagnostic: { events.add($0) }, heard: { _ in }, finished: { summaries.append($0) })
        playback.start()
        _ = await eventually { !summaries.isEmpty }
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(summaries.count, 1)
        return summaries.first
    }

    func testABurstPassageOnTheEchoCancelledEngineIsHeardInOrderWithinItsQueue() async {
        let duplex = FakeDuplex(); let events = StreamedPassagePlaybackTests.Events()
        let summary = await play(burst(200), on: duplex, events: events)   // 20 s delivered at once
        XCTAssertEqual(summary?.outcome, .played)
        XCTAssertEqual(summary?.heardSeconds ?? 0, 20, accuracy: 0.001)
        XCTAssertEqual(duplex.order, Array(0..<200), "strictly in order")
        XCTAssertLessThanOrEqual(duplex.maxHeldSeconds, 2.0001, "never more than the engine's queue admits")
        XCTAssertEqual(duplex.restarts, 0); XCTAssertTrue(events.all.isEmpty)
    }

    func testAnEngineThatStopsUnderTheReplyIsRestartedAndTheUnheardAudioIsPlayedOnce() async {
        let duplex = FakeDuplex(); let events = StreamedPassagePlaybackTests.Events()
        duplex.refusesAfter = 60
        let summary = await play(burst(120), on: duplex, events: events)
        XCTAssertEqual(summary?.outcome, .played, "the reply does not go silent")
        XCTAssertEqual(summary?.restarts, 1); XCTAssertEqual(duplex.restarts, 1)
        XCTAssertEqual(summary?.heardSeconds ?? 0, 12, accuracy: 0.001)
        XCTAssertEqual(Set(duplex.order), Set(0..<120), "nothing is skipped")
        XCTAssertEqual(duplex.order.last, 119)
        XCTAssertEqual(events.all, [.streamPlayerRestarted])
    }

    func testAnEngineThatCannotBeRestartedEndsThePassageAsStalled() async {
        let duplex = FakeDuplex(); let events = StreamedPassagePlaybackTests.Events()
        duplex.stopped = true; duplex.failsRestart = true   // capture ended: there is nothing to restart
        let summary = await play(burst(30), on: duplex, events: events)
        XCTAssertEqual(summary?.outcome, .stalled)
        XCTAssertEqual(events.all, [.streamStallUnrecovered])
    }

    func testNothingReachesTheEngineAfterTheSinkIsInvalidated() async {
        let duplex = FakeDuplex()
        let sink = DuplexStreamSink(audio: duplex)
        for index in 0..<40 {
            var samples = [Float](repeating: 0, count: 2400); samples[0] = Float(index) / 32768
            sink.schedule(StreamedSpeechPlayer.buffer(samples)!) {}
        }
        sink.invalidate()   // an interruption or Stop: the reply is silenced
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertLessThanOrEqual(duplex.order.count, 1, "what was queued here is dropped, not played after the stop")
    }
}
