import Foundation

/// Bounded, device-local event trace. The API cannot accept speech, paths, IDs,
/// credentials or raw errors. Coarse lifecycle events only; never per audio frame.
public enum VoiceDiagnosticEvent: String, Codable, Sendable {
    case sessionStart, captureReady, transcribing, emptyCapture, emptyRetry, sending
    case sendAccepted, sendFailed, paused, resumed, cancelled, staleCallback
    case captureStartupRetry, captureFailed, playbackStarted, playbackFinished, playbackFailed
    case acousticInterruption, synthesisStarted, synthesisFinished, synthesisFailed
    case synthesisRemoteCancelled, synthesisTimeout, synthesisUnavailable, synthesisUnauthorized
    case synthesisInvalidAudio, synthesisInvalidRequest, synthesisTransportFailed, synthesisOtherFailure
    case appleFallback, playbackDrain, listeningAgain
    case activityFirstFrame, activityUnavailable, activityWatchdog, microphoneFirstTap
    case replyCompletionReceived, replyTextQueued, pauseRequested
    case audioEngineConfigurationChanged, audioEngineStoppedByConfiguration
    case playbackMonitorNotReady, playbackMonitorReady, playbackEngineInactiveAfterReconnect, playbackEngineInactiveWhileQueued
    case playbackRouteLost, playbackEngineInactive, playbackCaptureMissing, playbackBufferBudget
    case playbackDecodeFailed, playbackOtherFailure
    case wakeStarted, wakeDetected, wakeRetry, wakeCooldown, wakePaused, wakeRollover, wakePermissionDenied
    // Self-echo defenses. An automatic turn that began during or within
    // VoiceSelfEcho.windowSeconds of playback ends in exactly one of these three;
    // a turn with fresh owner speech is only sendAccepted.
    case echoDiscarded, playbackAdjacentTurnAccepted, selfHearingPause
    // A run of detector speech in the echo canceller's settling period after
    // playback started, which did not interrupt. Recorded at most once per reply.
    case interruptionSettlingIgnored
    // Voice pacing: a spoken cue began playing; the first answer passage of a reply began playing.
    case cuePlayed, firstAnswerAudio
    // Cue lifecycle, one per occurrence: why a cue did or did not play.
    case cueRequested, cueSuppressedInterval, cueSuppressedAnswer, cueSuppressedApproval
    case cueToolSeenFinished, cueDroppedNoPreparation, cueSkippedNotPlayable, cueRenderFailed
    // Narrated turns: an interim line was queued while work ran; the canned tool cue fired as fallback.
    case interimLineQueued, cueFallbackFired
    // Cut-ins while a narrated turn runs: words held, sent when the turn ended, or kept as a draft by Pause.
    case utteranceHeld, heldUtteranceSent, heldUtteranceSaved
    // Streamed Omni voice: PCM began, the buffered MP3 route was used instead,
    // the stream ended early, playback ran dry, an unplayed stream was released.
    case streamStarted, streamFellBackToBuffered, streamTruncated, streamUnderrun, streamDiscarded
    // The fallback chain: an engine stopped answering mid-turn and the next engine took over.
    case engineFallback
    // The stream player stopped reporting audio heard: it was restarted and the unheard audio played again; or it could not be recovered.
    case streamStalled, streamPlayerRestarted, streamStallUnrecovered
    // The microphone's audio session would not start: the first refusal (tried again), then why it finally failed.
    case captureActivationRetry
    // A paused or ended session still held the microphone (it was released again). Should never appear.
    case microphoneHeldWhileIdle
    // Talking over Omni was not used for this session: the output route cannot be echo-cancelled.
    case liveMicrophoneRouteBlocked
    // Background voice: kept going on leaving the app or behind the lock; the silent keep-alive while Omni works;
    // ended after the background silence limit; paused by a system interruption or a lost route, and resumed after one;
    // a lock-screen or headphone command; the route changed mid-session; the Mac went to sleep.
    case backgroundContinued, backgroundKeepAlive, backgroundKeepAliveFailed, backgroundIdleEnded
    case audioInterruptionPaused, audioInterruptionResumed, routeLostPaused, remoteCommand, routeChangedMidSession, systemSleepEnded
    case captureActivationInsufficientPriority, captureActivationCannotStartRecording, captureActivationCannotStartPlaying
    case captureActivationBusy, captureActivationNotForeground, captureActivationOther
    // Conversation view: the live mic listened while Omni answered; a tap cut-in; a voice cut-in while nothing played.
    case liveMicrophoneListening, cutInTapped, cutInWhileWorking

}
public enum VoiceDiagnostics {
    // Package tests and command-line tools must not pollute the installed app's
    // trace. Explicit VoiceEventLog instances still support temporary test files.
    private static let sink = VoiceEventLog(url: Bundle.main.bundleIdentifier == "com.example.omni"
        ? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appending(path: "OmniVoiceDiagnostics/events.json") : nil)
    public static func record(_ event: VoiceDiagnosticEvent) { sink.record(event) }
    /// The device's voice log as JSON, for "Copy voice diagnostics": event names with times, and the passage
    /// records (engine id and numbers). There is no text of anything said in either, by construction.
    public static func export(app: String, now: Date = Date()) async -> String {
        await VoiceDiagnosticsExport.json(events: sink, passages: VoicePassages.sink, app: app, now: now)
    }
}
public enum VoiceDiagnosticsExport {
    public static func json(events: VoiceEventLog, passages: VoicePassageLog, app: String, now: Date = Date()) async -> String {
        struct Event: Encodable { let at: Date; let event: String }
        struct Export: Encodable { let exportedAt: Date; let app: String; let events: [Event]; let passages: [VoicePassageRecord] }
        let export = Export(exportedAt: now, app: String(app.prefix(80)),
                            events: await events.snapshot().map { Event(at: $0.at, event: $0.event.rawValue) }, passages: await passages.snapshot())
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(export)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}

/// All mutable state and disk access are confined to queue, off the audio/UI thread.
public final class VoiceEventLog: @unchecked Sendable {
    private struct Entry: Codable { let at: Date; let event: VoiceDiagnosticEvent }
    private let queue = DispatchQueue(label: "com.example.omni.voice-diagnostics", qos: .utility)
    private let url: URL?
    private let capacity: Int
    private var entries: [Entry] = []
    private var loaded = false
    public init(url: URL?, capacity: Int = 256) { self.url = url; self.capacity = min(256, max(1, capacity)) }
    public func record(_ event: VoiceDiagnosticEvent) {
        let at = Date()
        queue.async { [self] in
            guard let url else { return }
            if !loaded {
                loaded = true
                if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 65536,
                   let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode([Entry].self, from: data) {
                    entries = Array(saved.filter { at.timeIntervalSince($0.at) < 86400 }.suffix(capacity))
                }
            }
            entries.removeAll { at.timeIntervalSince($0.at) >= 86400 }
            entries.append(Entry(at: at, event: event))
            if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let data = try JSONEncoder().encode(entries)
                guard data.count <= 65536 else { return }
                try data.write(to: url, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            } catch { /* Diagnostics never change the conversation's behavior. */ }
        }
    }
    public func flush() async { await withCheckedContinuation { continuation in queue.async { continuation.resume() } } }
    /// What is logged now (the saved file is read first if nothing was recorded yet in this run).
    public func snapshot() async -> [(at: Date, event: VoiceDiagnosticEvent)] {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                if !loaded, let url, let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode([Entry].self, from: data) {
                    continuation.resume(returning: saved.suffix(capacity).map { ($0.at, $0.event) }); return
                }
                continuation.resume(returning: entries.map { ($0.at, $0.event) })
            }
        }
    }
}

/// One spoken passage of a reply, in numbers only: which engine, which passage of the turn, how
/// it was played, how much audio arrived and was heard, and how it ended. Never text, voice ids,
/// thread or request ids. Kept on the device (the newest 200, a day at most) beside the event trace.
public struct VoicePassageRecord: Codable, Sendable, Equatable {
    public var at = Date()
    /// The server's engine id (`apple` for the device voice).
    public var engine: String
    /// 0 for the first passage of a turn's speech.
    public var index: Int
    /// `stream`, `buffered` or `apple`.
    public var mode: String
    public var bytes: Int
    public var receivedMs: Int
    public var heardMs: Int
    /// Wall-clock time from the start of playback to its end.
    public var wallMs: Int
    public var restarts: Int
    public var underruns: Int
    /// `played`, `truncated`, `failedBeforeAudio`, `stalled`, `cancelled`, `startFailed`.
    public var outcome: String
    public init(engine: String, index: Int, mode: String, bytes: Int = 0, receivedMs: Int = 0, heardMs: Int = 0, wallMs: Int, restarts: Int = 0, underruns: Int = 0, outcome: String) {
        self.engine = String(engine.prefix(40)); self.index = index; self.mode = mode; self.bytes = bytes
        self.receivedMs = receivedMs; self.heardMs = heardMs; self.wallMs = wallMs; self.restarts = restarts; self.underruns = underruns; self.outcome = outcome
    }
}
public enum VoicePassages {
    static let sink = VoicePassageLog(url: Bundle.main.bundleIdentifier == "com.example.omni"
        ? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appending(path: "OmniVoiceDiagnostics/passages.json") : nil)
    public static func record(_ record: VoicePassageRecord) { sink.record(record) }
}
/// Same confinement as `VoiceEventLog`: one queue, off the audio and UI threads; failures are ignored.
public final class VoicePassageLog: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.example.omni.voice-passages", qos: .utility)
    private let url: URL?
    private let capacity: Int
    private var entries: [VoicePassageRecord] = []
    private var loaded = false
    public init(url: URL?, capacity: Int = 200) { self.url = url; self.capacity = min(200, max(1, capacity)) }
    public func record(_ record: VoicePassageRecord) {
        queue.async { [self] in
            guard let url else { return }
            let now = record.at
            if !loaded {
                loaded = true
                if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 131_072,
                   let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode([VoicePassageRecord].self, from: data) {
                    entries = Array(saved.suffix(capacity))
                }
            }
            entries.removeAll { now.timeIntervalSince($0.at) >= 86400 }
            entries.append(record)
            if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let data = try JSONEncoder().encode(entries)
                guard data.count <= 131_072 else { return }
                try data.write(to: url, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            } catch { /* Diagnostics never change the conversation's behavior. */ }
        }
    }
    public func flush() async { await withCheckedContinuation { continuation in queue.async { continuation.resume() } } }
    public func snapshot() async -> [VoicePassageRecord] {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                if !loaded, let url, let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode([VoicePassageRecord].self, from: data) {
                    continuation.resume(returning: Array(saved.suffix(capacity))); return
                }
                continuation.resume(returning: entries)
            }
        }
    }
}
