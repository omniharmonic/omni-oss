@preconcurrency import AVFoundation
import OmniClient
import OmniCore
import OmniVoiceKit

/// Plays one streamed passage into a `StreamedSpeechSink` and guarantees it ends: heard to the
/// last buffer, or reported as failed. It never leaves a reply silent and waiting.
///
/// A fast engine sends a whole passage in one burst, long before it has been heard. The sink is
/// handed a few seconds at a time (`StreamPlaybackFeed`). If the sink stops reporting audio heard
/// (its engine was stopped under it), it is restarted and the unheard audio is played again, at
/// most `maxRestarts` times; after that the passage ends as `stalled`, which the caller shows.
@MainActor final class StreamedPassagePlayback {
    typealias Sleep = @Sendable (Double) async throws -> Void
    private let sink: any StreamedSpeechSink
    private let stream: PCMVoiceStream
    private let stallMargin: Double
    /// Before anything was heard the output may still be waking (a Bluetooth route takes a moment).
    private let firstAudioMargin: Double
    private let maxRestarts: Int
    private let sleep: Sleep
    private let diagnostic: @Sendable (VoiceDiagnosticEvent) -> Void
    private let heard: @MainActor (Double) -> Void
    private let finished: @MainActor (StreamPassageSummary) -> Void
    private var feed: StreamPlaybackFeed<AVAudioPCMBuffer>
    private var summary = StreamPassageSummary()
    private var pump: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    /// Changes whenever audio is heard or handed over, so a sleeping watchdog can tell progress from none.
    private var progress = 0
    private var truncated = false
    private var done = false

    /// `heard(seconds)` runs for every buffer heard; `finished` runs exactly once unless `cancel()` came first.
    init(sink: any StreamedSpeechSink, stream: PCMVoiceStream, aheadSeconds: Double = 4, stallMargin: Double = 2.5, firstAudioMargin: Double = 6, maxRestarts: Int = 2,
         sleep: @escaping Sleep = { try await Task.sleep(for: .seconds($0)) },
         diagnostic: @escaping @Sendable (VoiceDiagnosticEvent) -> Void,
         heard: @escaping @MainActor (Double) -> Void, finished: @escaping @MainActor (StreamPassageSummary) -> Void) {
        self.sink = sink; self.stream = stream; self.stallMargin = stallMargin; self.firstAudioMargin = max(stallMargin, firstAudioMargin); self.maxRestarts = maxRestarts; self.sleep = sleep
        self.diagnostic = diagnostic; self.heard = heard; self.finished = finished
        feed = StreamPlaybackFeed(aheadSeconds: aheadSeconds)
    }

    func start() {
        sink.engineChanged = { [weak self] in self?.recover() }
        pump = Task { [weak self, stream] in
            var assembler = PCMFrameAssembler()
            do {
                for try await chunk in stream.chunks {
                    guard let self, !Task.isCancelled, !self.done else { return }
                    self.summary.bytes += chunk.count
                    guard let buffer = StreamedSpeechPlayer.buffer(try assembler.append(chunk)) else { continue }
                    self.feed.append(buffer, seconds: Double(buffer.frameLength) / buffer.format.sampleRate)
                    self.drive()
                }
                assembler.finish()
            } catch {
                guard let self, !Task.isCancelled, !self.done else { return }
                // The rest of the passage is lost; what arrived still plays and the next passage follows.
                if self.feed.receivedSeconds > 0 { self.truncated = true; self.diagnostic(.streamTruncated) }
            }
            guard let self, !Task.isCancelled, !self.done else { return }
            self.feed.end()
            if self.feed.receivedSeconds == 0 { self.finish(.failedBeforeAudio) } // an empty stream is not a spoken passage
            else { self.finishIfComplete() }
        }
    }

    /// Stops without a callback: the caller is replacing or silencing playback.
    func cancel() {
        guard !done else { return }
        done = true
        pump?.cancel(); watchdog?.cancel(); stream.cancel()
        if sink.engineChanged != nil { sink.engineChanged = nil }
    }

    private func drive() {
        let items = feed.take()
        for item in items {
            sink.schedule(item.buffer) { [weak self] in
                Task { @MainActor in self?.bufferHeard(item.id, seconds: item.seconds) }
            }
        }
        if !items.isEmpty { progress += 1 }
        armWatchdog()
    }

    private func bufferHeard(_ id: Int, seconds: Double) {
        guard !done else { return }
        switch feed.heard(id) {
        case .stale: return
        case .underrun: diagnostic(.streamUnderrun)
        case .counted: break
        }
        progress += 1
        heard(seconds)
        drive()
        finishIfComplete()
    }

    private func finishIfComplete() {
        if feed.isComplete { finish(truncated ? .truncated : .played) }
    }

    /// Sleeps for as long as the buffer now playing may take, plus the margin. No progress by then: stalled.
    private func armWatchdog() {
        watchdog?.cancel(); watchdog = nil
        guard !done, let seconds = feed.stallSeconds(margin: feed.heardSeconds > 0 ? stallMargin : firstAudioMargin) else { return }
        let seen = progress
        let sleep = self.sleep
        watchdog = Task { [weak self] in
            do { try await sleep(seconds) } catch { return }
            guard let self, !Task.isCancelled, !self.done, self.progress == seen, self.feed.hasInFlight else { return }
            self.diagnostic(.streamStalled)
            self.recover()
        }
    }

    /// The sink lost what it held (its engine changed, or it stopped reporting): start it again
    /// and play the unheard audio. Past `maxRestarts`, give up and say so.
    private func recover() {
        guard !done, feed.hasInFlight || !feed.isComplete else { return }
        guard summary.restarts < maxRestarts else {
            diagnostic(.streamStallUnrecovered)
            finish(.stalled); return
        }
        summary.restarts += 1
        feed.requeueInFlight()
        do { try sink.restart() } catch {
            diagnostic(.streamStallUnrecovered)
            finish(.stalled); return
        }
        diagnostic(.streamPlayerRestarted)
        progress += 1
        drive()
        finishIfComplete()
    }

    private func finish(_ outcome: StreamPassageSummary.Outcome) {
        guard !done else { return }
        done = true
        pump?.cancel(); watchdog?.cancel()
        if outcome != .played { stream.cancel() }
        sink.engineChanged = nil
        summary.receivedSeconds = feed.receivedSeconds; summary.heardSeconds = feed.heardSeconds
        summary.underruns = feed.underruns; summary.outcome = outcome
        finished(summary)
    }
}

/// What the echo-cancelled engine offers a streamed passage. `AudioIO` is the app's; tests use a fake.
@MainActor protocol DuplexSpeechPlayback: AnyObject {
    /// Waits for room in the engine's bounded queue, then schedules. `completion` runs once the buffer was heard.
    func play(_ buffer: AVAudioPCMBuffer, completion: @escaping @Sendable () -> Void) async throws
    func restartPlayback() throws
}
extension AudioIO: DuplexSpeechPlayback {}

/// A streamed passage on the echo-cancelled engine (the microphone is live so the owner can talk over Omni).
/// Buffers are handed over strictly in order. When the engine refuses one (it stopped under the reply), the
/// passage is told, restarts the engine's playback and plays the unheard audio again.
@MainActor final class DuplexStreamSink: StreamedSpeechSink {
    var engineChanged: (@MainActor () -> Void)?
    private let audio: any DuplexSpeechPlayback
    private var tail: Task<Void, Never>?
    private var epoch = 0
    private struct Box: @unchecked Sendable { let buffer: AVAudioPCMBuffer }
    init(audio: any DuplexSpeechPlayback) { self.audio = audio }

    func schedule(_ buffer: AVAudioPCMBuffer, completion: @escaping @Sendable () -> Void) {
        let previous = tail, mine = epoch, box = Box(buffer: buffer)
        tail = Task { [weak self] in
            await previous?.value
            guard let self, self.epoch == mine, !Task.isCancelled else { return }
            do { try await self.audio.play(box.buffer, completion: completion) }
            catch {
                // Silenced or replaced: nothing to report. Otherwise the engine is not playing.
                guard self.epoch == mine, !Task.isCancelled, !(error is CancellationError) else { return }
                self.epoch += 1
                self.engineChanged?()
            }
        }
    }
    func restart() throws {
        invalidate()
        try audio.restartPlayback()
    }
    /// Nothing queued here is handed to the engine after this.
    func invalidate() { epoch += 1; tail?.cancel(); tail = nil }
}
