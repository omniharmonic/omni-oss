@preconcurrency import AVFoundation
import Observation
import OmniClient
import OmniCore
import OmniVoiceKit

@MainActor protocol ConversationSpeechOutput: AnyObject {
    func speak(_ text: String, identifier: String?, rate: Float, completion: @escaping @MainActor () -> Void)
    func playAudio(_ data: Data, completion: @escaping @MainActor () -> Void) throws
    /// Plays live PCM as it arrives. Exactly one callback runs: `completion` once the
    /// last buffer was heard, or `failedBeforeAudio` when the stream failed or ended
    /// before any sample (a failure of that passage only, never of the session).
    func playStream(_ stream: PCMVoiceStream, failedBeforeAudio: @escaping @MainActor () -> Void, completion: @escaping @MainActor () -> Void) throws
    func stop()
    func configureDuplex(_ audio: AudioIO?)
    func configureDiagnostic(_ receive: @escaping @Sendable (VoiceDiagnosticEvent) -> Void)
    func configureFailure(_ receive: @escaping @MainActor (String) -> Void)
    /// Seconds of the current passage actually played, when the output can tell.
    var playedSeconds: Double? { get }
    /// The current passage's length in seconds, when known.
    var passageDuration: Double? { get }
    /// Starts the played position over for the next passage.
    func resetPlaybackPosition()
    /// Numbers for the streamed passage that ended last (no text), when the output keeps them.
    var lastStreamSummary: StreamPassageSummary? { get }
}

@MainActor extension ConversationSpeechOutput {
    var lastStreamSummary: StreamPassageSummary? { nil }
    func playAudio(_ data: Data, completion: @escaping @MainActor () -> Void) throws {
        throw VoiceFailure.unavailable("Encoded speech playback is unavailable.")
    }
    func playStream(_ stream: PCMVoiceStream, failedBeforeAudio: @escaping @MainActor () -> Void, completion: @escaping @MainActor () -> Void) throws {
        throw VoiceFailure.unavailable("Streamed speech playback is unavailable.")
    }
    func configureDuplex(_ audio: AudioIO?) {}
    func configureFailure(_ receive: @escaping @MainActor (String) -> Void) {}
    func configureDiagnostic(_ receive: @escaping @Sendable (VoiceDiagnosticEvent) -> Void) {}
    var playedSeconds: Double? { nil }
    var passageDuration: Double? { nil }
    func resetPlaybackPosition() {}
}

/// One playback owner for all voice panels; previews cannot overlap capture or replies.
@MainActor @Observable final class ConversationSpeech {
    static let shared = ConversationSpeech(output: AppleSpeechOutput())
    static let preferences = SpeechPreferences(defaultLanguage: deviceLanguage())
    /// The person's own language and region ("en-US"). Read from the locale: asking the speech service
    /// (`AVSpeechSynthesisVoice.currentLanguageCode()`) makes the main thread wait for another process
    /// just as the first conversation opens.
    nonisolated static func deviceLanguage(preferred: String? = Locale.preferredLanguages.first, region: String? = Locale.current.region?.identifier) -> String {
        let language = Locale.Language(identifier: preferred ?? "en-US")
        guard let code = language.languageCode?.identifier else { return "en-US" }
        // The language's own region when it names one; else the device's.
        let named = language.region?.identifier
        guard let region = named ?? region else { return code }
        return "\(code)-\(region)"
    }
    private(set) var isPreviewing = false
    private let output: any ConversationSpeechOutput
    private let diagnostic: @Sendable (VoiceDiagnosticEvent) -> Void
    private var duplexOwner: UUID?
    private var recordingOwner: UUID?
    private var playbackOwner: UUID?
    private var previewLease: UUID?
    private var cancelPreview: (@MainActor () -> Void)?
    private var replyPreparations: [UUID: UUID] = [:]
    private var generation = 0
    private var pending = 0
    private var drainWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    init(output: any ConversationSpeechOutput, diagnostic: @escaping @Sendable (VoiceDiagnosticEvent) -> Void = VoiceDiagnostics.record) {
        self.output = output; self.diagnostic = diagnostic
        output.configureDiagnostic(diagnostic)
    }
    func configurePlaybackFailure(owner: UUID, receive: @escaping @MainActor (String) -> Void) {
        output.configureFailure { [weak self] reason in
            guard let self, self.playbackOwner == owner || self.duplexOwner == owner else { return }
            // Release failed ownership before invoking session callbacks. They
            // may synchronously start replacement playback or capture.
            self.diagnostic(.playbackFailed)
            self.stopAll()
            receive(reason)
        }
    }
    func configureDuplex(_ audio: AudioIO?, owner: UUID) {
        if audio == nil {
            guard duplexOwner == owner else { return }
            duplexOwner = nil
        } else {
            guard playbackOwner == nil || playbackOwner == owner else { return }
            duplexOwner = owner
        }
        output.configureDuplex(audio)
    }
    func beginRecording(owner: UUID) { stopAll(); output.configureDuplex(nil); duplexOwner = nil; recordingOwner = owner }
    func endRecording(owner: UUID) { if recordingOwner == owner { recordingOwner = nil } }
    func reserveReplyPreparation(owner: UUID) -> UUID? {
        guard recordingOwner == nil else { return nil }
        if isPreviewing { stopAll() }
        let token = UUID(); replyPreparations[token] = owner; return token
    }
    func releaseReplyPreparation(_ token: UUID) { replyPreparations.removeValue(forKey: token) }
    func reservePreview(owner: UUID, cancel: @escaping @MainActor () -> Void) -> UUID? {
        guard recordingOwner == nil, pending == 0, replyPreparations.isEmpty else { return nil }
        stopAll(); output.configureDuplex(nil); duplexOwner = nil
        let token = UUID(); previewLease = token; cancelPreview = cancel
        playbackOwner = owner; isPreviewing = true; return token
    }
    func ownsPreview(_ token: UUID, owner: UUID) -> Bool {
        previewLease == token && playbackOwner == owner && recordingOwner == nil
    }
    func playPreviewAudio(_ data: Data, owner: UUID, lease: UUID) throws {
        guard ownsPreview(lease, owner: owner), pending == 0 else {
            throw VoiceFailure.unavailable("Voice preview is no longer available.")
        }
        try enqueueAudio(data, owner: owner)
    }
    func preview(owner: UUID, identifier: String?, rate: Float) {
        guard recordingOwner == nil, replyPreparations.isEmpty, pending == 0 || isPreviewing else { return }
        stopAll(); output.configureDuplex(nil); duplexOwner = nil; playbackOwner = owner; isPreviewing = true
        enqueue("Hello, I'm Omni. Take your time. When you're ready, we can think this through together.", identifier: identifier, rate: rate)
    }
    func speak(_ text: String, owner: UUID, identifier: String?, rate: Float) {
        guard recordingOwner == nil else { return }
        if isPreviewing || playbackOwner != owner { stopAll() }
        if duplexOwner != owner { output.configureDuplex(nil); duplexOwner = nil }
        playbackOwner = owner
        let segments = duplexOwner == owner ? SpeechUtteranceSegments.split(text) : [text]
        for segment in segments { enqueue(segment, identifier: identifier, rate: rate) }
    }
    func playAudio(_ data: Data, owner: UUID) throws {
        try claimPlayback(owner: owner)
        try enqueueAudio(data, owner: owner)
    }
    /// Streamed PCM: the same guards, ownership and drain accounting as `playAudio`.
    /// `failedBeforeAudio` runs (before the drain resolves) when the stream produced no
    /// sound; the caller then falls back for that passage. Playback is not failed.
    func playStream(_ stream: PCMVoiceStream, owner: UUID, failedBeforeAudio: @escaping @MainActor () -> Void = {}) throws {
        try claimPlayback(owner: owner)
        let request = generation
        try enqueuePlayback(owner: owner) { done in
            try output.playStream(stream, failedBeforeAudio: { [weak self] in
                guard let self, self.generation == request else { return }
                failedBeforeAudio(); done()
            }, completion: done)
        }
    }
    private func claimPlayback(owner: UUID) throws {
        guard recordingOwner == nil else { throw VoiceFailure.unavailable("Microphone capture is still active.") }
        guard pending == 0 || isPreviewing else { throw VoiceFailure.unavailable("Reply playback is still active.") }
        if isPreviewing || playbackOwner != owner { stopAll() }
        if duplexOwner != owner { output.configureDuplex(nil); duplexOwner = nil }
        playbackOwner = owner
    }
    private func enqueueAudio(_ data: Data, owner: UUID) throws {
        try enqueuePlayback(owner: owner) { try output.playAudio(data, completion: $0) }
    }
    /// One pending/generation/drain path for every generated-audio start.
    private func enqueuePlayback(owner: UUID, start: (@escaping @MainActor () -> Void) throws -> Void) throws {
        pending += 1
        let request = generation
        do {
            try start { [weak self] in
                guard let self, self.generation == request else { return }
                self.pending -= 1
                if self.pending == 0 {
                    self.diagnostic(.playbackFinished)
                    self.isPreviewing = false; self.previewLease = nil; self.cancelPreview = nil
                    self.playbackOwner = nil; self.resolveDrain(owner: owner)
                }
            }
            diagnostic(.playbackStarted)
        } catch {
            diagnostic(.playbackFailed)
            pending -= 1
            if pending == 0 { isPreviewing = false; previewLease = nil; cancelPreview = nil; playbackOwner = nil; resolveDrain(owner: owner) }
            throw error
        }
    }
    func isPlaying(owner: UUID) -> Bool { playbackOwner == owner && pending > 0 }
    func playedSeconds(owner: UUID) -> Double? { playbackOwner == owner ? output.playedSeconds : nil }
    func passageDuration(owner: UUID) -> Double? { playbackOwner == owner ? output.passageDuration : nil }
    /// Numbers for the streamed passage that ended last (no text).
    var lastStreamSummary: StreamPassageSummary? { output.lastStreamSummary }
    /// Never resets another owner's playing passage.
    func resetPlaybackPosition(owner: UUID) {
        guard playbackOwner == nil || playbackOwner == owner else { return }
        output.resetPlaybackPosition()
    }
    func waitForPlayback(owner: UUID) async {
        guard playbackOwner == owner, pending > 0 else { return }
        await withCheckedContinuation { continuation in
            drainWaiters[owner, default: []].append(continuation)
        }
    }
    private func resolveDrain(owner: UUID) {
        drainWaiters.removeValue(forKey: owner)?.forEach { $0.resume() }
    }
    func stopPreview(owner: UUID) { if isPreviewing, playbackOwner == owner { stopAll() } }
    func silence(owner: UUID) { if playbackOwner == owner { stopAll() } }
    private func stopAll() {
        let cancel = cancelPreview; cancelPreview = nil; previewLease = nil
        generation += 1; pending = 0; isPreviewing = false
        cancel?()
        let owner = playbackOwner
        playbackOwner = nil; output.stop()
        if let owner { resolveDrain(owner: owner) }
    }
    private func enqueue(_ text: String, identifier: String?, rate: Float) {
        pending += 1
        if pending == 1 { diagnostic(.playbackStarted) }
        let request = generation
        output.speak(text, identifier: identifier, rate: rate) { [weak self] in
            guard let self, self.generation == request else { return }
            self.pending -= 1
            if self.pending == 0 {
                let owner = self.playbackOwner
                self.diagnostic(.playbackFinished)
                self.isPreviewing = false; self.playbackOwner = nil
                if let owner { self.resolveDrain(owner: owner) }
            }
        }
    }
}

/// Where a passage's played position comes from, chosen when it starts: the buffered player, the
/// played-buffer counter, or nothing (non-duplex system speech). Counting played audio for a passage
/// with no source adopts the counter, so a streamed player only has to count what it plays.
struct PlaybackPosition: Equatable {
    enum Source: Equatable { case none, player, counter }
    private(set) var source = Source.none
    private(set) var counted = 0.0
    private(set) var duration: Double?
    mutating func start(_ source: Source, duration: Double?) { self.source = source; self.duration = duration }
    mutating func count(_ seconds: Double) {
        if source == .none { source = .counter }
        counted += seconds
    }
    mutating func reset() { self = PlaybackPosition() }
    func playedSeconds(playerTime: Double?) -> Double? {
        switch source {
        case .none: nil
        case .player: playerTime
        case .counter: counted
        }
    }
}

@MainActor final class AppleSpeechOutput: NSObject, ConversationSpeechOutput, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    private let speaker = AVSpeechSynthesizer()
    private var duplex: AudioIO?
    private var encodedPlayer: AVAudioPlayer?
    private var encodedCompletion: (@MainActor () -> Void)?
    private var encodedTask: Task<Void, Never>?
    private var encodedGeneration = 0
    private var playbackGeneration = 0
    private var pcmDrainTask: Task<Void, Never>?
    private var pcmTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var diagnostic: @Sendable (VoiceDiagnosticEvent) -> Void = VoiceDiagnostics.record
    private var receiveFailure: (@MainActor (String) -> Void)?
    private var pcmPending: [ObjectIdentifier: Int] = [:]
    private var pcmEnded = Set<ObjectIdentifier>()
    private var completions: [ObjectIdentifier: @MainActor () -> Void] = [:]
    private var streamPlayer: StreamedSpeechPlayer?
    private var streamPlaybacks: [ObjectIdentifier: StreamedPassagePlayback] = [:]
    private(set) var lastStreamSummary: StreamPassageSummary?
    private var duplexSinks: [ObjectIdentifier: DuplexStreamSink] = [:]
    private var streamFailures: [ObjectIdentifier: @MainActor () -> Void] = [:]
    private var position = PlaybackPosition()
    var playedSeconds: Double? { position.playedSeconds(playerTime: encodedPlayer?.currentTime) }
    var passageDuration: Double? { position.duration }
    func resetPlaybackPosition() { position.reset() }
    /// The counting entry point for every played buffer (duplex `accept`, and any streamed player).
    func countPlayed(_ seconds: Double) { position.count(seconds) }
    override init() {
        super.init(); speaker.delegate = self
        #if os(iOS)
        // System speech owns playback after capture releases the microphone.
        speaker.usesApplicationAudioSession = false
        #endif
    }
    func speak(_ text: String, identifier: String?, rate: Float, completion: @escaping @MainActor () -> Void) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = identifier.flatMap { AVSpeechSynthesisVoice(identifier: $0) }
        utterance.rate = rate
        completions[ObjectIdentifier(utterance)] = completion
        if duplex != nil {
            #if os(iOS)
            speaker.usesApplicationAudioSession = true
            #endif
            position.start(.counter, duration: nil) // system speech has no known length
            let bridge = SpeechPCMStream()
            let id = ObjectIdentifier(utterance)
            let previous = pcmDrainTask
            let drain = Task { [weak self, utterance] in
                await previous?.value
                guard !Task.isCancelled, self?.completions[id] != nil else { return }
                self?.speaker.write(utterance, toBufferCallback: Self.pcmCallback(for: bridge))
                do {
                    for try await owned in bridge.stream {
                        bridge.release(owned)
                        guard !Task.isCancelled else { return }
                        await self?.accept(owned.buffer, id: id)
                    }
                    guard !Task.isCancelled else { return }
                    self?.pcmEnded.insert(ObjectIdentifier(utterance)); self?.completePCM(id)
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.receiveFailure?(error.localizedDescription)
                }
                self?.pcmTasks.removeValue(forKey: id)
            }
            pcmTasks[id] = drain; pcmDrainTask = drain
        } else {
            #if os(iOS)
            speaker.usesApplicationAudioSession = false
            #endif
            position.start(.none, duration: nil)
            speaker.speak(utterance)
        }
    }
    func playAudio(_ data: Data, completion: @escaping @MainActor () -> Void) throws {
        guard !data.isEmpty, data.count <= 10 * 1024 * 1024 else { throw VoiceFailure.unavailable("Speech audio exceeded its size limit.") }
        encodedGeneration += 1
        let request = encodedGeneration
        if duplex != nil {
            // Decode in bounded frames and use the same voice-processing output
            // reference as Apple PCM. Never leave downloaded speech in a cache.
            let url = FileManager.default.temporaryDirectory.appending(path: "omni-reply-\(UUID().uuidString).audio")
            guard FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                throw VoiceFailure.unavailable("Speech audio could not be prepared.")
            }
            let file: EncodedSpeechFile
            do { file = try EncodedSpeechFile(url: url) }
            catch { try? FileManager.default.removeItem(at: url); throw error }
            let token = NSObject()
            let id = ObjectIdentifier(token)
            completions[id] = completion
            position.start(.counter, duration: file.durationSeconds)
            encodedTask = Task { [weak self, token] in
                await EncodedSpeechRead.withTemporaryFile(url) {
                    guard let self else { return }
                    do {
                        while true {
                            try Task.checkCancellation()
                            guard self.encodedGeneration == request, self.completions[id] != nil else { return }
                            guard let buffer = try file.read() else { break }
                            await self.accept(buffer, id: id)
                        }
                        guard !Task.isCancelled, self.encodedGeneration == request else { return }
                        self.pcmEnded.insert(ObjectIdentifier(token)); self.completePCM(id)
                        self.encodedTask = nil
                    } catch {
                        guard !Task.isCancelled, self.encodedGeneration == request else { return }
                        self.diagnostic(.playbackDecodeFailed)
                        self.receiveFailure?("The generated reply could not be played.")
                    }
                }
            }
        } else {
            #if os(iOS)
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
            try AVAudioSession.sharedInstance().setActive(true)
            #endif
            let player = try AVAudioPlayer(data: data)
            guard player.duration <= 600 else { throw VoiceFailure.unavailable("Speech audio exceeded its playback limits.") }
            encodedPlayer = player; encodedCompletion = completion; player.delegate = self
            guard player.prepareToPlay(), player.play() else {
                encodedPlayer = nil; encodedCompletion = nil
                throw VoiceFailure.unavailable("The generated reply could not start playback.")
            }
            position.start(.player, duration: player.duration)
        }
    }
    func playStream(_ stream: PCMVoiceStream, failedBeforeAudio: @escaping @MainActor () -> Void, completion: @escaping @MainActor () -> Void) throws {
        guard stream.sampleRate == OmniVoiceStream.sampleRate else { throw VoiceFailure.unavailable("Streamed speech used an unsupported sample rate.") }
        // One player for both paths: the passage is fed a little at a time and watched, so audio that arrives in
        // one burst (an engine far faster than real time) cannot be stranded, and a stopped engine is restarted.
        let sink: any StreamedSpeechSink
        let ahead: Double
        var duplexSink: DuplexStreamSink?
        if let duplex {
            // The echo-cancelled engine (talking over Omni): its queue admits 2 s, so hand it less than that.
            let made = DuplexStreamSink(audio: duplex)
            duplexSink = made; sink = made; ahead = 1.5
        } else {
            let player = streamPlayer ?? StreamedSpeechPlayer()
            streamPlayer = player
            try player.start()
            sink = player; ahead = 4
        }
        let token = NSObject()
        let id = ObjectIdentifier(token)
        completions[id] = completion; streamFailures[id] = failedBeforeAudio
        if let duplexSink { duplexSinks[id] = duplexSink }
        let request = playbackGeneration
        position.start(.counter, duration: nil)
        let playback = StreamedPassagePlayback(sink: sink, stream: stream, aheadSeconds: ahead, diagnostic: diagnostic, heard: { [weak self] seconds in
            guard let self, self.playbackGeneration == request, self.completions[id] != nil else { return }
            self.countPlayed(seconds)
        }, finished: { [weak self, token] summary in
            _ = token // keeps the identifier unique while the passage plays
            guard let self, self.playbackGeneration == request else { return }
            self.streamPlaybacks.removeValue(forKey: id)
            self.duplexSinks.removeValue(forKey: id)?.invalidate()
            self.lastStreamSummary = summary
            switch summary.outcome {
            case .failedBeforeAudio: self.failBeforeAudio(id)
            case .stalled:
                // Could not be recovered: end the playback visibly, never in silence.
                guard self.completions[id] != nil else { return }
                self.receiveFailure?("The reply's audio stopped and could not be restarted.")
            case .played, .truncated, .cancelled: self.finishStream(id)?()
            }
        })
        streamPlaybacks[id] = playback
        playback.start()
    }
    /// Forgets a stream and returns its completion, if it had not completed yet.
    @discardableResult private func finishStream(_ id: ObjectIdentifier) -> (@MainActor () -> Void)? {
        streamFailures.removeValue(forKey: id)
        return completions.removeValue(forKey: id)
    }
    private func failBeforeAudio(_ id: ObjectIdentifier) {
        let failed = streamFailures[id]
        guard finishStream(id) != nil else { return }
        failed?()
    }
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let retained = RetainedPlayer(player: player)
        Task { @MainActor [weak self] in
            guard let self, self.encodedPlayer === retained.player else { return }
            self.encodedPlayer = nil
            let completed = self.encodedCompletion; self.encodedCompletion = nil
            if flag { completed?() } else { self.receiveFailure?("The generated reply stopped before completion.") }
        }
    }
    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        let retained = RetainedPlayer(player: player)
        Task { @MainActor [weak self] in
            guard let self, self.encodedPlayer === retained.player else { return }
            self.receiveFailure?("The generated reply could not be decoded.")
        }
    }
    private struct RetainedPlayer: @unchecked Sendable { let player: AVAudioPlayer }
    nonisolated private static func pcmCallback(for bridge: SpeechPCMStream) -> @Sendable (AVAudioBuffer) -> Void {
        { buffer in bridge.accept(buffer) }
    }
    func configureDuplex(_ audio: AudioIO?) { duplex = audio }
    func configureFailure(_ receive: @escaping @MainActor (String) -> Void) { receiveFailure = receive }
    func configureDiagnostic(_ receive: @escaping @Sendable (VoiceDiagnosticEvent) -> Void) { diagnostic = receive }
    func stop() {
        playbackGeneration += 1
        encodedGeneration += 1; encodedTask?.cancel(); encodedTask = nil
        encodedPlayer?.stop(); encodedPlayer = nil; encodedCompletion = nil
        pcmTasks.values.forEach { $0.cancel() }; pcmTasks = [:]; pcmDrainTask = nil
        streamFailures = [:]
        streamPlaybacks.values.forEach { $0.cancel() }; streamPlaybacks = [:]
        duplexSinks.values.forEach { $0.invalidate() }; duplexSinks = [:]
        streamPlayer?.stop()
        completions.removeAll(); pcmPending = [:]; pcmEnded = []
        resetPlaybackPosition()
        duplex?.silencePlayback(); speaker.stopSpeaking(at: .immediate)
    }
    private func accept(_ buffer: AVAudioPCMBuffer, id: ObjectIdentifier) async {
        guard completions[id] != nil else { return }
        pcmPending[id, default: 0] += 1
        let playbackRequest = playbackGeneration
        let seconds = buffer.format.sampleRate > 0 ? Double(buffer.frameLength) / buffer.format.sampleRate : 0
        do {
            guard let duplex else { throw SpeechPlaybackFailure.routeLost }
            try await duplex.play(buffer) { [weak self] in
                Task { @MainActor in
                    guard let self, self.playbackGeneration == playbackRequest, self.completions[id] != nil else { return }
                    // Counted for every played buffer, before any per-path handling.
                    self.countPlayed(seconds)
                    self.pcmPending[id, default: 0] -= 1; self.completePCM(id)
                }
            }
        } catch {
            guard completions[id] != nil, !Task.isCancelled else { return }
            pcmPending[id, default: 0] -= 1
            diagnostic(SpeechPlaybackDiagnostic.event(for: error))
            receiveFailure?("The generated reply could not be played.")
        }
    }
    private func completePCM(_ id: ObjectIdentifier) {
        guard pcmEnded.contains(id), pcmPending[id, default: 0] == 0 else { return }
        pcmEnded.remove(id); pcmPending.removeValue(forKey: id)
        completions.removeValue(forKey: id)?()
    }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        complete(utterance)
    }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        complete(utterance)
    }
    nonisolated private func complete(_ utterance: AVSpeechUtterance) {
        // Retain the utterance until the actor handles it. Its identity cannot be
        // reused by a new preview while a cancelled delegate callback is queued.
        let retained = RetainedUtterance(utterance: utterance)
        Task { @MainActor [weak self] in
            guard self?.duplex == nil else { return }
            self?.completions.removeValue(forKey: ObjectIdentifier(retained.utterance))?()
        }
    }
    // Only identity is read across the actor hop; speech state stays on MainActor.
    private struct RetainedUtterance: @unchecked Sendable { let utterance: AVSpeechUtterance }
}

@MainActor enum AppleVoiceCatalog {
    static func installed() -> [SpeechVoice] {
        AVSpeechSynthesisVoice.speechVoices().map {
            SpeechVoice(id: $0.identifier, name: $0.name, language: $0.language,
                        quality: SpeechVoice.Quality(rawValue: $0.quality.rawValue) ?? .standard)
        }
    }
    static func resolve(_ preferences: SpeechPreferences, voices: [SpeechVoice]) -> SpeechVoice? {
        SpeechVoiceSelection.resolve(voices: voices, identifier: preferences.identifier, language: preferences.language,
                                     systemIdentifier: AVSpeechSynthesisVoice(language: preferences.language)?.identifier)
    }
}
