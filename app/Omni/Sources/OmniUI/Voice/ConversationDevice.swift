@preconcurrency import AVFoundation
import Foundation
import Observation
import OmniCore
import OmniClient
import OmniVoiceKit

@MainActor @Observable final class ConversationDevice: ConversationAudio {
    enum Engine: String, CaseIterable, Hashable { case apple = "Apple", parakeet = "Parakeet" }
    var hypothesis = ""
    var selected = Engine.apple
    private let apple = AppleTranscriber()
    private let parakeet = ParakeetTranscriber()
    private let audio = AudioIO()
    let speech: ConversationSpeech
    static let sharedTurnPreferences = VoiceTurnPreferences()
    let turnPreferences = ConversationDevice.sharedTurnPreferences
    private var inputMuted = false
    func setInputMuted(_ muted: Bool) {
        inputMuted = muted
        interruptionPolicy.reset()
        audio.setInputMuted(muted)
        // Gating samples leaves the microphone (and the OS indicator) on: close the monitor instead.
        if muted { closeMonitorWhileMuted() }
    }
    private var interruptionEnabled = false
    private var narratesWork = false
    func configureNarration(enabled: Bool) { narratesWork = enabled }
    /// Conversation view and its live mic, from the next session. With the view off, no caption is tracked.
    private(set) var conversationView = false
    private(set) var liveMicrophone = false
    func configureConversation(view: Bool, liveMicrophone: Bool) {
        conversationView = view; self.liveMicrophone = liveMicrophone; routeAllowsTalkOver = true
    }
    /// False after the route changed mid-session to one that cannot be echo-cancelled: nothing heard over Omni is
    /// acted on from then, and the monitor closes as soon as no reply plays (the next passage plays output-only).
    private(set) var routeAllowsTalkOver = true
    func setTalkOverAllowed(_ allowed: Bool) {
        routeAllowsTalkOver = allowed
        if allowed { return }
        interruptionPolicy.reset()
        closeMonitorWhileMuted()
    }
    /// What to do instead when acoustic interruption cannot run, appended to the notice. Off: today's words. In
    /// conversation view the device cannot tell the screen from the panel, so it names no control; the panel adds
    /// its own (`ConversationVoiceControl.panelInterruptionNotice`).
    nonisolated static func interruptionFallback(conversationView: Bool) -> String {
        conversationView ? "" : " Use Interrupt and speak."
    }
    /// The reply caption, fed per passage in conversation view only.
    private(set) var caption = ReplyCaption()
    var uptime: @MainActor () -> Double = { ProcessInfo.processInfo.systemUptime }
    /// The last caption shown, so a lower played position never moves the caption back within a passage.
    @ObservationIgnored private var shownCaption = ReplyCaption()
    /// The caption revealed up to the audio played now. Never behind what was last shown for the same passage.
    func captionSnapshot() -> ReplyCaption {
        let next = caption.advanced(playedSeconds: speech.playedSeconds(owner: recordingOwner), now: uptime())
            .keepingProgress(of: shownCaption)
        shownCaption = next
        return next
    }
    private var receiveInterruption: (@MainActor (VoiceInterruptionEvent) -> Void)?
    private var narration: Narration?
    /// Rendered cue audio by provider, voice and phrase. Acknowledgements are
    /// rendered at session start; tool phrases fill on first use.
    private var cueAudio: [CueKey: Data] = [:]
    private var cuePrewarm: Task<Void, Never>?
    private var activePlayID: UUID?
    /// Re-checked just before a queued cue plays: a cue never talks over an approval.
    var hasPendingApproval: @MainActor () -> Bool = { false }
    var synthesisRetryDelay: Duration = .milliseconds(300)
    /// Where the content-free passage records go (the device-local log; tests replace it).
    var passageLog: @MainActor (VoicePassageRecord) -> Void = { VoicePassages.record($0) }
    private var replySpeechService: (any HermesSpeechService)?
    static let sharedReplyPreferences = ReplySpeechPreferences()
    private let diagnostic: @Sendable (VoiceDiagnosticEvent) -> Void
    let replyPreferences: ReplySpeechPreferences
    init(speech: ConversationSpeech = .shared, replyPreferences: ReplySpeechPreferences = ConversationDevice.sharedReplyPreferences, diagnostic: @escaping @Sendable (VoiceDiagnosticEvent) -> Void = VoiceDiagnostics.record) {
        self.speech = speech; self.replyPreferences = replyPreferences; self.diagnostic = diagnostic
        audio.activationRetried = { _ in diagnostic(.captureActivationRetry) }
    }
    /// The server's voice engines, as last read.
    private(set) var replyProviders: [VoiceProvider] = []
    /// "Omni voice is powered by…" and its fallback chain, as last read. Nil from an older server.
    private(set) var omniVoice: OmniVoiceSetting?
    private(set) var omniVoiceSaving = false
    private(set) var omniVoiceError: String?
    /// The engine and voice being previewed in Settings (`engine/voice`), if any.
    private(set) var previewingVoice: String?
    private(set) var replyProvidersLoading = false
    private var replyCatalogLoadID = UUID()
    private(set) var replySpeechNotice: String?
    private var replySpeechSessionID = UUID().uuidString
    private let replyPreviewOwner = UUID()
    private var replyPreviewTask: Task<Void, Never>?
    private(set) var replyIsPreviewing = false
    private var replyServiceRevision = 0
    private var replyCatalogGeneration: Int?
    func configureReplySpeech(service: (any HermesSpeechService)?) {
        guard replySpeechService?.speechServiceIdentity != service?.speechServiceIdentity else { return }
        replyServiceRevision += 1; replySpeechService = service
        replyCatalogGeneration = nil; replyProviders = []; omniVoice = nil
    }
    /// Change which engine and voice power the Omni voice, for every device (nil = the server's default).
    func setOmniVoice(engineID: String?, voiceID: String?) async {
        guard let service = replySpeechService, !omniVoiceSaving else { return }
        omniVoiceSaving = true; omniVoiceError = nil
        defer { omniVoiceSaving = false }
        do {
            omniVoice = try await service.setOmniVoice(engineID: engineID, voiceID: voiceID)
            // Cached cue audio belongs to the previous voice; the next session renders its own.
            cueAudio.removeAll()
        } catch {
            omniVoiceError = "The Omni voice could not be changed. Check your connection to your server and try again."
        }
    }
    func refreshReplyProviders() async {
        let request = generation; let revision = replyServiceRevision
        let loadID = UUID(); replyCatalogLoadID = loadID
        guard let service = replySpeechService else { replyProviders = []; omniVoice = nil; replyProvidersLoading = false; return }
        replyProvidersLoading = true
        defer { if replyCatalogLoadID == loadID { replyProvidersLoading = false } }
        do {
            let catalog = try await service.voiceProviders()
            guard !Task.isCancelled, generation == request, replyServiceRevision == revision, replyCatalogLoadID == loadID else { return }
            replyProviders = catalog.providers; omniVoice = catalog.omniVoice; replyCatalogGeneration = request
        } catch {
            guard !Task.isCancelled, generation == request, replyServiceRevision == revision, replyCatalogLoadID == loadID else { return }
            replyProviders = []; replyCatalogGeneration = request
        }
    }
    // Capture opens a fresh provider availability checkpoint. Deployment of the
    // optional server voice is discovered at the next turn, without PCM polling.
    func beginReplySpeechSession() {
        replySpeechNotice = nil; replySpeechSessionID = UUID().uuidString
        replyCatalogGeneration = nil; replyServiceRevision += 1
    }
    /// The engines a reply may use, in order, before Apple on this device: the server's chain,
    /// keeping those that are up and playable here.
    var voiceChain: [VoiceChainEngine] { OmniVoiceChain.engines(replyProviders, setting: omniVoice) }
    private func makeReplyProvider(_ step: VoiceChainEngine, sessionID: String) -> RemoteReply? {
        guard let service = replySpeechService else { return nil }
        let engine = step.engine
        // Reply passages may stream (an engine that streams, setting on); cues, the cue cache
        // and previews always use buffered audio.
        let provider = HermesReplySpeechProvider(service: service, sessionID: sessionID, voiceID: step.voiceID, providerID: engine.id, format: step.format, diagnostic: diagnostic, streams: replyPreferences.streamsAudio)
        let cueProvider = HermesReplySpeechProvider(service: service, sessionID: sessionID, voiceID: step.voiceID, providerID: engine.id, format: step.format, diagnostic: diagnostic, streams: false)
        let maxCharacters = min(4000, max(1, step.format.maxCharacters))
        return RemoteReply(provider: provider, cueProvider: cueProvider, providerID: engine.id, name: engine.name, voiceID: step.voiceID, maxCharacters: maxCharacters,
                           packCharacters: min(maxCharacters, max(1, engine.packChars)), clauseCharacters: engine.clauseChars)
    }
    private var monitoringPlayback = false
    private var playbackMonitorReady = false
    private var interruptionPolicy = VoiceInterruptionPolicy()
    private var activityEnabled = false
    func configureInterruption(enabled: Bool, receive: @escaping @MainActor (VoiceInterruptionEvent) -> Void) {
        interruptionEnabled = enabled; receiveInterruption = receive
    }
    private var receiveActivity: (@MainActor (VoiceActivityEvent) -> Void)?
    let speechPreferences = ConversationSpeech.preferences
    private let recordingOwner = UUID()
    private var file: URL?
    private var generation = 0
    private let chunkWork = VoiceCaptureWorkQueue()
    private var captureDeadline: Task<Void, Never>?
    private var completedText = ""
    private var chunkPartial = ""
    private var queuedChunks: Int { chunkWork.pendingCount }
    private var enqueuedChunks = Set<URL>()
    private var chunkFailure = false
    private(set) var recoveryNotice: String?
    private var receiveLimit: (@MainActor () -> Void)?
    func configureRecordingLimit(_ receive: @escaping @MainActor () -> Void) { receiveLimit = receive }
    private var prepared: [Engine: [String]] = [:]
    var recognitionVocabulary: [String] {
        get { VoiceVocabularyStore().load() }
        set { try? VoiceVocabularyStore().save(newValue) }
    }
    private var engine: any ConversationSTTEngine { selected == .apple ? apple : parakeet }
    func configureActivity(enabled: Bool, receive: @escaping @MainActor (VoiceActivityEvent) -> Void) {
        activityEnabled = enabled; receiveActivity = receive
    }
    func start() async throws {
        speech.beginRecording(owner: recordingOwner)
        hypothesis = ""; completedText = ""; chunkWork.cancel(); enqueuedChunks = []; chunkFailure = false; recoveryNotice = nil
        beginReplySpeechSession()
        cancelNarration()
        cuePrewarm?.cancel()
        cuePrewarm = Task { [weak self] in await self?.prepareCues() }
        let request = generation
        let selected = self.selected
        let current = engine
        if captureStartOverride == nil {
            if let reason = await current.availability() { throw VoiceFailure.unavailable(reason) }
            let vocabulary = recognitionVocabulary
            if prepared[selected] != vocabulary {
                try await current.prepare(vocabulary: vocabulary)
                prepared[selected] = vocabulary
            }
        }
        // Conversation view: a monitor stopped just before (tap cut-in, drain then relisten) may still be starting,
        // and AudioIO refuses a second start until it returns. Once stopped, it returns promptly without a monitor.
        // Off, today's behaviour is kept.
        if conversationView { await waitForMonitorStarts() }
        guard request == generation, !Task.isCancelled else { throw CancellationError() }
        let url = FileManager.default.temporaryDirectory.appending(path: "omni-voice-\(UUID().uuidString).caf")
        file = url
        do {
            let callback: (@Sendable (SpeechActivityEvent) -> Void)? = activityEnabled ? Self.activityCallback(for: self, request: request) : nil
            if let captureStartOverride { try await captureStartOverride() } else {
                try await audio.startVerified(url: url, chunkSeconds: 60, chunkClosed: Self.chunkCallback(for: self, request: request), activity: callback, firstTap: Self.firstTapCallback(for: self, request: request), configurationChanged: Self.configurationCallback(for: self, request: request), retrying: { VoiceDiagnostics.record(.captureStartupRetry) })
            }
            captureDeadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(900)) } catch { return }
                guard let self, self.generation == request else { return }
                self.receiveLimit?()
            }
            guard request == generation, !Task.isCancelled else { throw CancellationError() }
        } catch {
            // Why the microphone would not start goes in the voice log (a fixed word, no system text).
            if let failure = error as? CaptureActivationError { diagnostic(Self.activationEvent(failure.reason)) }
            if request == generation, (Task.isCancelled || !audio.hasRecordedInput) { cancel() }
            throw error
        }
    }
    nonisolated static func activationEvent(_ reason: CaptureActivationReason) -> VoiceDiagnosticEvent {
        switch reason {
        case .insufficientPriority: .captureActivationInsufficientPriority
        case .cannotStartRecording: .captureActivationCannotStartRecording
        case .cannotStartPlaying: .captureActivationCannotStartPlaying
        case .busy: .captureActivationBusy
        case .notForeground: .captureActivationNotForeground
        case .other: .captureActivationOther
        }
    }
    nonisolated static func firstTapCallback(for device: ConversationDevice, request: Int) -> @Sendable () -> Void {
        { [weak device] in
            Task { @MainActor in
                guard let device, device.generation == request else { return }
                device.diagnostic(.microphoneFirstTap)
            }
        }
    }
    nonisolated private static func chunkCallback(for device: ConversationDevice, request: Int) -> @Sendable (URL) -> Void {
        { [weak device] url in
            Task { @MainActor in
                guard let device, device.generation == request else { return }
                if discardsClosedMonitorChunk(monitoring: device.monitoringPlayback, conversationView: device.conversationView) {
                    // A long tool step with the live mic: closed monitor chunks are never transcribed, so free the disk now.
                    try? FileManager.default.removeItem(at: url)
                } else if !device.monitoringPlayback && FileManager.default.fileExists(atPath: url.path) { device.enqueueChunk(url, request: request) }
            }
        }
    }
    private func enqueueChunk(_ url: URL, request: Int) {
        guard enqueuedChunks.insert(url).inserted else { return }
        let transcriber = engine
        chunkWork.enqueue { [weak self] in
            guard let self, self.generation == request, !Task.isCancelled else { return }
            let prefix = self.completedText
            self.chunkPartial = ""
            do {
                let text = try await transcriber.transcribeConversation(file: url) { event in
                    await MainActor.run {
                        guard self.generation == request else { return }
                        self.chunkPartial = [event.confirmed, event.volatile].filter { !$0.isEmpty }.joined(separator: " ")
                        self.hypothesis = ConversationTranscript.join(prefix, self.chunkPartial)
                    }
                }
                guard self.generation == request, !Task.isCancelled else { return }
                self.completedText = ConversationTranscript.join(self.completedText, text)
                self.hypothesis = self.completedText
                try? FileManager.default.removeItem(at: url)
            } catch {
                guard self.generation == request else { return }
                self.completedText = ConversationTranscript.join(self.completedText, self.chunkPartial)
                self.chunkFailure = true
                self.recoveryNotice = "Transcription stopped. Recognized words are saved as an unsent draft; some recorded words could not be recognized."
                self.receiveLimit?()
            }
        }
        // Stop capture before disk/backlog grows without bound when STT falls behind.
        let bytes = audio.recordings().reduce(Int64(0)) { total, file in
            total + ((try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0)
        }
        if queuedChunks >= 3 || bytes >= 128 * 1024 * 1024 { receiveLimit?() }
    }
    /// This factory has no actor executor. Only the explicit Task may access the
    /// main-actor device, whether the detector calls from its worker or audio tap.
    nonisolated static func activityCallback(for device: ConversationDevice, request: Int) -> @Sendable (SpeechActivityEvent) -> Void {
        { [weak device] event in
            Task { @MainActor in
                guard let device, device.generation == request else { return }
                guard !device.inputMuted else { return }
                if device.monitoringPlayback { device.receivePlaybackActivity(event); return }
                switch event {
                case .frame(let time, let captured, let duration, let speech):
                    device.receiveActivity?(.frame(VoiceActivityFrame(audioTime: time, capturedAt: captured, duration: duration, isSpeech: speech)))
                case .unavailable(let reason): device.receiveActivity?(.unavailable(reason))
                }
            }
        }
    }
    nonisolated private static func configurationCallback(for device: ConversationDevice, request: Int) -> @Sendable (Bool) -> Void {
        { [weak device] running in
            Task { @MainActor in
                guard let device, device.generation == request else { return }
                device.diagnostic(running ? .audioEngineConfigurationChanged : .audioEngineStoppedByConfiguration)
            }
        }
    }
    private func receivePlaybackActivity(_ event: SpeechActivityEvent) {
        let requestGeneration = generation
        guard !inputMuted, monitoringPlayback, playbackMonitorReady, routeAllowsTalkOver else { return }
        switch event {
        case .unavailable:
            interruptionPolicy.reset()
            receiveInterruption?(.unavailable("Acoustic interruption is unavailable." + Self.interruptionFallback(conversationView: conversationView)))
        case .frame(let audioTime, let captured, let duration, let isSpeech):
            let frame = VoiceActivityFrame(audioTime: audioTime, capturedAt: captured, duration: duration, isSpeech: isSpeech)
            let alreadyIgnored = interruptionPolicy.ignoredSpeechWhileSettling
            let interrupted = interruptionPolicy.accept(frame, now: ProcessInfo.processInfo.systemUptime)
            if !alreadyIgnored && interruptionPolicy.ignoredSpeechWhileSettling { diagnostic(.interruptionSettlingIgnored) }
            guard interrupted else { return }
            do {
                try audio.retainInterruptionLeadIn()
                diagnostic(.acousticInterruption)
                silence()
                speech.configureDuplex(nil, owner: recordingOwner)
                speech.beginRecording(owner: recordingOwner)
                let detectedDuration = interruptionPolicy.speechDuration
                monitoringPlayback = false; playbackMonitorReady = false; interruptionPolicy.reset()
                completedText = ""; hypothesis = ""; enqueuedChunks = []
                captureDeadline = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(900)) } catch { return }
                    guard let self, self.generation == requestGeneration else { return }
                    self.receiveLimit?()
                }
                receiveInterruption?(.speechEvidence(VoiceActivityFrame(audioTime: audioTime, capturedAt: captured, duration: min(0.4, detectedDuration), isSpeech: true)))
            } catch {
                receiveInterruption?(.unavailable("Interruption audio could not be retained." + Self.interruptionFallback(conversationView: conversationView)))
            }
        }
    }
    private func beginPlaybackMonitor(request: Int) async -> Bool {
        let url = FileManager.default.temporaryDirectory.appending(path: "omni-interruption-\(UUID().uuidString).caf")
        file = url; monitoringPlayback = true; playbackMonitorReady = false
        // The stored responsiveness is unchanged; every reply adds an echo-settling period.
        interruptionPolicy = VoiceInterruptionPolicy(responsiveness: turnPreferences.interruptionResponsiveness, settlingSeconds: VoiceInterruptionPolicy.echoSettlingSeconds)
        do {
            try await audio.start(url: url, chunkSeconds: 60, chunkClosed: Self.chunkCallback(for: self, request: request), activity: Self.activityCallback(for: self, request: request), firstTap: Self.firstTapCallback(for: self, request: request), configurationChanged: Self.configurationCallback(for: self, request: request))
            try await audio.waitForFirstTap()
            guard generation == request, file == url, monitoringPlayback, !Task.isCancelled else { throw CancellationError() }
            monitoringPlayback = true; playbackMonitorReady = true; interruptionPolicy.reset()
            speech.configureDuplex(audio, owner: recordingOwner)
            diagnostic(.playbackMonitorReady)
            return true
        } catch {
            guard generation == request, file == url else { return false }
            diagnostic(SpeechPlaybackDiagnostic.event(for: error))
            monitoringPlayback = false; playbackMonitorReady = false
            try? audio.stop(); audio.recordings().forEach { try? FileManager.default.removeItem(at: $0) }; file = nil
            speech.configureDuplex(nil, owner: recordingOwner)
            receiveInterruption?(.unavailable("Acoustic interruption could not start." + Self.interruptionFallback(conversationView: conversationView)))
            return false
        }
    }
    // MARK: Live mic ("Talk while Omni speaks")

    nonisolated static func shouldListenWhileAnswering(liveMicrophone: Bool, interruptionEnabled: Bool, monitoring: Bool, capturing: Bool, inputMuted: Bool) -> Bool {
        liveMicrophone && interruptionEnabled && !monitoring && !capturing && !inputMuted
    }
    nonisolated static func discardsClosedMonitorChunk(monitoring: Bool, conversationView: Bool) -> Bool {
        monitoring && conversationView
    }
    /// The policy a passage plays under. With the live mic the monitor already runs when a
    /// passage starts (it began at send), so its one settling window may be spent: each
    /// passage gets a fresh `echoSettlingSeconds`. Otherwise the policy is kept, as today.
    nonisolated static func passageInterruptionPolicy(_ current: VoiceInterruptionPolicy, liveMicrophone: Bool, monitoring: Bool, responsiveness: VoiceInterruptionResponsiveness) -> VoiceInterruptionPolicy {
        guard liveMicrophone && monitoring else { return current }
        return VoiceInterruptionPolicy(responsiveness: responsiveness, settlingSeconds: VoiceInterruptionPolicy.echoSettlingSeconds)
    }
    private var canListenWhileAnswering: Bool {
        Self.shouldListenWhileAnswering(liveMicrophone: liveMicrophone, interruptionEnabled: interruptionEnabled && routeAllowsTalkOver, monitoring: monitoringPlayback, capturing: file != nil, inputMuted: inputMuted)
    }
    /// Starts the voice-processing monitor while Omni works, so the owner can cut in by voice.
    /// Reply audio then plays through the duplex `AudioIO`, the echo-cancellation reference.
    func listenWhileAnswering() {
        guard canListenWhileAnswering else { return }
        let request = generation
        Task { [weak self] in
            // Re-checked first: `play()` may have started its own monitor before this Task ran.
            guard let self, self.generation == request, self.canListenWhileAnswering else { return }
            if await self.startPlaybackMonitor(request: request) { self.diagnostic(.liveMicrophoneListening) }
        }
    }
    var isPlayingReply: Bool { speech.isPlaying(owner: recordingOwner) }
    func cutIn() async throws {
        if monitoringPlayback { stopMonitor() }
        silence()
        try await start()
    }
    /// Releases the playback monitor: its microphone, its recordings and the duplex output. A start still pending
    /// for it ends without a monitor (`file` and `monitorEpoch` no longer match).
    private func stopMonitor() {
        monitorEpoch += 1
        monitoringPlayback = false; playbackMonitorReady = false; interruptionPolicy.reset()
        speech.configureDuplex(nil, owner: recordingOwner)
        try? audio.stop(); audio.recordings().forEach { try? FileManager.default.removeItem(at: $0) }; file = nil
    }
    var isMonitoring: Bool { monitoringPlayback }
    /// True while this device holds the microphone: a capture or a monitor is open, or the capture engine is
    /// running. A paused or ended session must read false. (A monitor start still pending after a stop is not
    /// counted: it ends without opening the microphone, as its generation no longer matches.)
    var holdsMicrophone: Bool { file != nil || monitoringPlayback || audio.isEngineRunning }
    /// Conversation view, muted: the monitor is closed whenever no reply audio is playing (at mute, and at the end
    /// of each passage), since a playing passage's duplex output is its route. Off, muting only gates samples.
    /// Also closes it once the route no longer allows listening over Omni.
    private func closeMonitorWhileMuted() {
        guard monitoringPlayback, !isPlayingReply, (conversationView && inputMuted) || !routeAllowsTalkOver else { return }
        stopMonitor()
    }
    nonisolated static func opensMonitorForPassage(interruptionEnabled: Bool, monitoring: Bool, capturing: Bool, conversationView: Bool, inputMuted: Bool) -> Bool {
        interruptionEnabled && !monitoring && !capturing && !(conversationView && inputMuted)
    }
    @ObservationIgnored private var monitorEpoch = 0
    @ObservationIgnored private var monitorStartsPending = 0
    @ObservationIgnored private var monitorStartWaiters: [CheckedContinuation<Void, Never>] = []
    private func waitForMonitorStarts() async {
        guard monitorStartsPending > 0 else { return }
        await withCheckedContinuation { monitorStartWaiters.append($0) }
    }
    /// Passage starts that re-armed echo settling (tests).
    @ObservationIgnored private(set) var settlingRearms = 0
    /// Tests replace the monitor's audio start (no microphone headless). Nil starts the real monitor.
    @ObservationIgnored var monitorStartOverride: (@MainActor (Int) async -> Bool)?
    /// Tests replace the capture's engine preparation and audio start (no microphone headless). Nil starts the real capture.
    @ObservationIgnored var captureStartOverride: (@MainActor () async throws -> Void)?
    /// When this owner's reply audio last went quiet (`uptime`). Not observed: read only when speech is heard.
    @ObservationIgnored private(set) var lastReplyAudioEndedAt: Double?
    /// Every monitor start, real or replaced, is counted while pending so a capture start can wait for it.
    /// In conversation view a new start first waits for one still pending (a quick mute then unmute), since
    /// AudioIO refuses a second start while one is starting; it then re-checks, as the wait may have changed things.
    private func startPlaybackMonitor(request: Int) async -> Bool {
        if conversationView && monitorStartsPending > 0 {
            await waitForMonitorStarts()
            guard generation == request, !monitoringPlayback, file == nil, !inputMuted else { return false }
        }
        monitorStartsPending += 1
        defer {
            monitorStartsPending -= 1
            if monitorStartsPending == 0 {
                let waiters = monitorStartWaiters; monitorStartWaiters = []
                waiters.forEach { $0.resume() }
            }
        }
        guard let monitorStartOverride else { return await beginPlaybackMonitor(request: request) }
        let epoch = monitorEpoch
        monitoringPlayback = true; playbackMonitorReady = false
        interruptionPolicy = VoiceInterruptionPolicy(responsiveness: turnPreferences.interruptionResponsiveness, settlingSeconds: VoiceInterruptionPolicy.echoSettlingSeconds)
        let started = await monitorStartOverride(request)
        guard generation == request, monitorEpoch == epoch else { return false }
        if started { playbackMonitorReady = true } else { monitoringPlayback = false }
        return started
    }
    func recoverStartupDraft() async -> String? {
        guard file != nil, audio.hasRecordedInput else { return nil }
        return try? await finish()
    }
    func finish() async throws -> String {
        guard let file else { throw VoiceFailure.unavailable("No voice recording is active.") }
        captureDeadline?.cancel(); captureDeadline = nil
        try audio.stop()
        speech.endRecording(owner: recordingOwner)
        let recordings = audio.recordings()
        defer {
            recordings.forEach { try? FileManager.default.removeItem(at: $0) }
            if self.file == file { self.file = nil }
        }
        let request = generation
        // A rotation callback may be queued on MainActor at the same instant Stop
        // removes the tap. Yield before taking the serial transcription tail.
        for recording in recordings.dropLast() { enqueueChunk(recording, request: request) }
        await Task.yield()
        await chunkWork.drain()
        guard request == generation, !Task.isCancelled else { throw CancellationError() }
        var result = completedText
        if !chunkFailure, let last = recordings.last, !Self.fileWasRemoved(last) {
            do {
                if try !Self.recordingIsEmpty(last) {
                    chunkPartial = ""
                    let prefix = result
                    let text = try await engine.transcribeConversation(file: last) { event in
                        await MainActor.run {
                            guard self.generation == request else { return }
                            self.chunkPartial = [event.confirmed, event.volatile].filter { !$0.isEmpty }.joined(separator: " ")
                            self.hypothesis = ConversationTranscript.join(prefix, self.chunkPartial)
                        }
                    }
                    result = ConversationTranscript.join(result, text)
                }
            } catch {
                result = ConversationTranscript.join(result, chunkPartial)
                if result.isEmpty { throw error }
                recoveryNotice = "The final audio chunk could not be recognized. Earlier words are saved as an unsent draft."
            }
        }
        guard request == generation, !Task.isCancelled else { throw CancellationError() }
        hypothesis = result
        return result
    }

    nonisolated private static func fileWasRemoved(_ url: URL) -> Bool { !FileManager.default.fileExists(atPath: url.path) }
    /// A freshly resumed capture can be paused before the first microphone tap.
    /// Frame count distinguishes that case without treating quiet PCM as silence.
    nonisolated static func recordingIsEmpty(_ file: URL) throws -> Bool {
        try AVAudioFile(forReading: file).length == 0
    }
    func cancel() {
        cancelNarration()
        cuePrewarm?.cancel(); cuePrewarm = nil
        monitoringPlayback = false; playbackMonitorReady = false; interruptionPolicy.reset()
        speech.configureDuplex(nil, owner: recordingOwner)
        captureDeadline?.cancel(); captureDeadline = nil
        chunkWork.cancel()
        generation += 1; monitorEpoch += 1; receiveActivity = nil; hypothesis = ""; try? audio.stop()
        speech.endRecording(owner: recordingOwner)
        stopPreview()
        audio.recordings().forEach { try? FileManager.default.removeItem(at: $0) }
        if let file { try? FileManager.default.removeItem(at: file) }
        file = nil
    }
    func speak(_ text: String) {
        stopPreview()
        narrate(.text(text))
    }
    func speakCue(_ cue: VoiceCue, phrase: String) {
        guard !hasPendingApproval() else { diagnostic(.cueSuppressedApproval); return }
        stopPreview()
        narrate(.cue(phrase))
    }
    /// Renders the acknowledgements for the chosen remote voice so the first cue
    /// of a turn plays without a network round trip. Never runs beside a reply.
    func prepareCues() async {
        guard !replyPreferences.appleOnly, replySpeechService != nil, narration == nil else { return }
        let request = generation
        if replyCatalogGeneration != request { await refreshReplyProviders() }
        guard generation == request, !Task.isCancelled, narration == nil,
              let first = voiceChain.first, let remote = makeReplyProvider(first, sessionID: replySpeechSessionID) else { return }
        // Acknowledgements first (needed within 0.7 s), then the tool phrases: a tool cue
        // rendered at cue time takes seconds on the Studio and would land after the answer.
        let phrases = VoiceCuePhrases.acknowledgements.indices.map { VoiceCuePhrases.phrase(for: .acknowledgement, variant: $0) }
            + VoiceCuePhrases.toolPhraseSet
        for phrase in phrases {
            let key = CueKey(providerID: remote.providerID, voiceID: remote.voiceID, phrase: phrase)
            guard cueAudio[key] == nil else { continue }
            guard generation == request, !Task.isCancelled, narration == nil else { return }
            guard case .encodedAudio(let data)? = try? await remote.cueProvider.render(phrase) else { continue }
            guard generation == request, !Task.isCancelled else { return }
            storeCue(data, for: key)
        }
    }
    private func storeCue(_ data: Data, for key: CueKey) {
        if cueAudio.count >= 64 { cueAudio.removeAll() } // the phrase set is small; this only bounds voice churn
        cueAudio[key] = data
    }
    /// Reply text and cues share one pipeline per narration, so cues queue behind
    /// reply audio and `waitForPlayback` waits for both.
    private func narrate(_ item: NarrationItem) {
        var token: UUID?
        if narration?.preparation == nil {
            guard let reserved = speech.reserveReplyPreparation(owner: recordingOwner) else {
                if case .cue = item { diagnostic(.cueDroppedNoPreparation) }
                return
            }
            token = reserved
        }
        let current = narration ?? makeNarration()
        if let token { current.preparation = token; releasePreparationWhenIdle(current) }
        if current.resolved { submit(item, to: current) } else { current.buffered.append(item) }
    }
    private func makeNarration() -> Narration {
        let current = Narration(request: generation, sessionID: replySpeechSessionID, appleOnly: replyPreferences.appleOnly)
        let retryDelay = synthesisRetryDelay
        current.pipeline = NarrationPipeline(lookahead: 1, render: { [weak self, weak current] passage in
            // One passage walks the fallback chain: when its engine is gone (a hard failure) the
            // next engine speaks it. Apple, the last step, is the pipeline's own fallback.
            while true {
                guard let (provider, engine) = await self?.renderProvider(for: current) else { throw CancellationError() }
                do {
                    do { return try await provider.render(passage) }
                    catch let error where SynthesisFailureKind.of(error) == .busy && !Task.isCancelled {
                        // The device's two-request budget was briefly taken (warm-up still
                        // finishing, a barge-in, another device). Retry this passage once.
                        try await Task.sleep(for: retryDelay)
                        guard let (again, _) = await self?.renderProvider(for: current) else { throw CancellationError() }
                        return try await again.render(passage)
                    }
                } catch {
                    guard let engine, !Task.isCancelled, !(error is CancellationError), SynthesisFailureKind.of(error) == .hard,
                          await self?.moveToNextEngine(current, past: engine) == true else { throw error }
                }
            }
        }, playPassage: { [weak self, weak current] passage, rendering in
            guard let self, let current else { return }
            await self.play(passage, rendering, in: current)
        }, fallback: { [weak self, weak current] passage, error in
            self?.renderFailed(error, in: current)
            return .systemVoice(passage)
        })
        narration = current
        if conversationView { caption.clear() }
        if current.appleOnly {
            current.resolved = true
        } else {
            // A reply owns the per-device synthesis budget; stop cue warm-up.
            cuePrewarm?.cancel(); cuePrewarm = nil
            current.resolving = Task { [weak self, weak current] in
                guard let self, let current else { return }
                await self.resolve(current)
            }
        }
        return current
    }
    private func resolve(_ current: Narration) async {
        if replyCatalogGeneration != current.request { await refreshReplyProviders() }
        guard narration === current, generation == current.request, !Task.isCancelled else { return }
        current.remotes = voiceChain.compactMap { makeReplyProvider($0, sessionID: current.sessionID) }
        // Say so when the Omni voice's own engine is not the one speaking.
        if let wanted = omniVoice?.engineID ?? replyProviders.first?.id, let engine = replyProviders.first(where: { $0.id == wanted }),
           current.remotes.first?.providerID != wanted {
            if let other = current.remotes.first {
                replySpeechNotice = "\(engine.name) is not available right now. Using \(other.name)."
            } else {
                diagnostic(.appleFallback)
                replySpeechNotice = "\(engine.name) is not available right now. Using the Apple voice on this device."
            }
        }
        // No engines at all (none configured, or the server could not be asked): Apple, no notice.
        current.resolved = true
        let items = current.buffered; current.buffered = []
        items.forEach { submit($0, to: current) }
    }
    private func submit(_ item: NarrationItem, to current: Narration) {
        guard let pipeline = current.pipeline else { return }
        let remote = current.remote
        switch item {
        case .text(let text):
            // How a reply is cut is `ReplySpeechPassages` (sentences and clauses, never a slice of words):
            // only the narration's first passage is kept short (fast first audio): a short first sentence,
            // (up to 100 characters, as in meetings), or a whole clause of a long one. It is
            // enqueued with that limit so a later merge cannot regrow it. Later sentences pack into queued
            // passages up to the engine's pack limit, so a sentence that fits is never cut in two.
            let limit = remote?.maxCharacters ?? 4000
            let pack = remote?.packCharacters ?? limit
            let isFirst = remote != nil && !current.startedText
            let firstLimit = isFirst ? ReplySpeechPassages.firstPassageCharacters : pack
            let passages = ReplySpeechPassages.sentences(text, maxCharacters: limit, firstMaxCharacters: firstLimit, packCharacters: pack)
            guard !passages.isEmpty else { replySpeechNotice = "This reply could not be prepared for speech. Read it in chat."; return }
            current.startedText = true
            current.textQueued += 1
            if conversationView { caption.queue(text) }
            let firstPassageLimit = min(firstLimit, limit)
            for (index, passage) in passages.enumerated() {
                pipeline.enqueue(passage, mergingUpTo: index == 0 && isFirst ? firstPassageLimit : pack)
            }
        case .cue(let phrase):
            current.cuePhrases.insert(phrase)
            let queuedAtCue = current.textQueued
            // A cue never talks over an approval, and never plays once the answer has started.
            let shouldPlay: @MainActor () -> Bool = { [weak self, weak current] in
                let play = VoiceCuePlayback.shouldPlay(
                    pendingApproval: self?.hasPendingApproval() ?? true, narrates: self?.narratesWork ?? false,
                    answerStarted: current?.startedText ?? true,
                    textQueuedSinceCue: (current?.textQueued ?? 0) != queuedAtCue)
                if !play { self?.diagnostic(.cueSkippedNotPlayable) }
                return play
            }
            guard let remote else {
                pipeline.enqueue(phrase, render: { .systemVoice($0) }, shouldPlay: shouldPlay); return
            }
            let key = CueKey(providerID: remote.providerID, voiceID: remote.voiceID, phrase: phrase)
            if let data = cueAudio[key] {
                pipeline.enqueue(phrase, render: { _ in .encodedAudio(data) }, shouldPlay: shouldPlay); return
            }
            let provider = remote.cueProvider
            // A cue that cannot be rendered is skipped: no notice, no Apple fallback.
            pipeline.enqueue(phrase, render: { [weak self] phrase in
                let rendering: ReplySpeechRendering
                do { rendering = try await provider.render(phrase) }
                catch { await self?.diagnostic(.cueRenderFailed); throw error }
                if case .encodedAudio(let data) = rendering { await self?.storeCue(data, for: key) }
                return rendering
            }, shouldPlay: shouldPlay, fallbackOnFailure: false)
        }
    }
    /// The provider for the narration's current engine and that engine's place in the chain
    /// (nil place = Apple on this device).
    private func renderProvider(for current: Narration?) -> (any ReplySpeechProvider, Int?)? {
        guard let current, narration === current else { return nil }
        guard let remote = current.remote else { return (AppleReplySpeechProvider(), nil) }
        return (remote.provider, current.engineIndex)
    }
    /// The engine at `index` is gone for now: the rest of the turn uses the next one. False when
    /// none is left (then Apple speaks).
    private func moveToNextEngine(_ current: Narration?, past index: Int) -> Bool {
        guard let current, narration === current else { return false }
        if current.engineIndex == index, let failed = current.remote {
            current.engineIndex += 1
            if let next = current.remote {
                diagnostic(.engineFallback)
                replySpeechNotice = "\(failed.name) stopped answering. Using \(next.name)."
            }
        }
        return current.remote != nil
    }
    /// The last step of the chain, per passage: only the failed passage is spoken by Apple, so a
    /// reply mixes voices only at that passage (A engine, B Apple, C engine). A hard failure
    /// (voice unavailable, unauthorized, unreachable, invalid audio) has already moved the rest
    /// of the turn to the next engine, or to Apple when none is left; a lookahead already
    /// rendered still plays.
    private func renderFailed(_ error: Error, in current: Narration?) {
        guard let current, narration === current, !(error is CancellationError) else { return }
        diagnostic(.appleFallback)
        let name = current.remote?.name ?? current.remotes.last?.name ?? "Generated"
        replySpeechNotice = "\(name) speech could not be generated. Using the Apple voice on this device."
        if SynthesisFailureKind.of(error) == .hard, current.remote != nil { current.engineIndex += 1 }
    }
    /// Pipeline `play`: starts one passage and waits for it. On cancellation it
    /// stops this owner's audio so the cancelled play returns promptly.
    private func play(_ passage: String, _ rendering: ReplySpeechRendering, in current: Narration) async {
        let request = current.request
        guard narration === current, generation == request, !Task.isCancelled else { return discard(rendering) }
        closeMonitorWhileMuted()
        if Self.opensMonitorForPassage(interruptionEnabled: interruptionEnabled && routeAllowsTalkOver, monitoring: monitoringPlayback, capturing: file != nil,
                                       conversationView: conversationView, inputMuted: inputMuted) {
            _ = await startPlaybackMonitor(request: request)
        } else if liveMicrophone && monitoringPlayback {
            interruptionPolicy = Self.passageInterruptionPolicy(interruptionPolicy, liveMicrophone: liveMicrophone, monitoring: monitoringPlayback, responsiveness: turnPreferences.interruptionResponsiveness)
            settlingRearms += 1
        }
        guard narration === current, generation == request, !Task.isCancelled else { return discard(rendering) }
        speech.configurePlaybackFailure(owner: recordingOwner) { [weak self] reason in
            guard let self, self.generation == request else { return }
            self.receiveInterruption?(.playbackFailed(reason))
        }
        let streamFailed = StreamFailureFlag()
        // A content-free record of this passage (engine, place in the turn, numbers), for a dropout nobody could explain.
        let isCue = current.cuePhrases.contains(passage)
        let engineID = current.remote?.providerID ?? "apple"
        let passageIndex = current.passagesPlayed
        if !isCue { current.passagesPlayed += 1 }
        let began = uptime()
        var mode = "apple", startOutcome: String?
        let captioned = conversationView && !current.cuePhrases.contains(passage)
        if captioned { speech.resetPlaybackPosition(owner: recordingOwner) }
        switch rendering {
        case .systemVoice(let words): speakApple(words)
        case .encodedAudio(let data):
            mode = "buffered"
            do { try speech.playAudio(data, owner: recordingOwner) }
            catch { startOutcome = "startFailed"; startFailed(passage) }
        case .streamedPCM(let stream):
            mode = "stream"
            do { try speech.playStream(stream, owner: recordingOwner) { streamFailed.value = true } }
            catch { startOutcome = "startFailed"; discard(rendering); startFailed(passage) }
        }
        // Playback has started (remote audio, or the Apple voice after a fallback).
        if captioned { caption.begin(passage, duration: speech.passageDuration(owner: recordingOwner), at: uptime()) }
        if current.cuePhrases.contains(passage) { diagnostic(.cuePlayed) }
        else if !current.answerAudioRecorded { current.answerAudioRecorded = true; diagnostic(.firstAnswerAudio) }
        await waitForOwnedPlayback()
        if !isCue {
            let live = narration === current && generation == request && !Task.isCancelled
            let summary = mode == "stream" && startOutcome == nil ? speech.lastStreamSummary : nil
            passageLog(VoicePassageRecord(
                engine: mode == "apple" ? "apple" : engineID, index: passageIndex, mode: mode, bytes: summary?.bytes ?? 0,
                receivedMs: Int(((summary?.receivedSeconds ?? 0) * 1000).rounded()), heardMs: Int(((summary?.heardSeconds ?? 0) * 1000).rounded()),
                wallMs: Int(((uptime() - began) * 1000).rounded()), restarts: summary?.restarts ?? 0, underruns: summary?.underruns ?? 0,
                outcome: startOutcome ?? (live ? (streamFailed.value ? "failedBeforeAudio" : summary?.outcome.rawValue ?? "played") : "cancelled")))
        }
        if streamFailed.value, narration === current, generation == request, !Task.isCancelled {
            await replayBuffered(passage, in: current)
        }
        // After any replay of this passage: snap its words in once it has been heard.
        if captioned, !Task.isCancelled, narration === current, generation == request { caption.finish(at: uptime()) }
    }
    /// A stream that produced no sound fails only its passage: it is rendered again on
    /// the buffered route (a busy answer is retried once, as on a first play), and spoken
    /// by Apple if that fails too. The turn continues.
    private func replayBuffered(_ passage: String, in current: Narration) async {
        diagnostic(.streamFellBackToBuffered)
        let request = current.request
        var data: Data?
        if let remote = current.remote {
            do {
                let rendering: ReplySpeechRendering
                do { rendering = try await remote.cueProvider.render(passage) }
                catch let error where SynthesisFailureKind.of(error) == .busy && !Task.isCancelled {
                    // Same rule as a first play: a busy passage is retried once.
                    try await Task.sleep(for: synthesisRetryDelay)
                    guard narration === current, generation == request else { return }
                    rendering = try await remote.cueProvider.render(passage)
                }
                if case .encodedAudio(let rendered) = rendering { data = rendered }
            } catch {
                guard narration === current, generation == request, !Task.isCancelled else { return }
                renderFailed(error, in: current)
                speakApple(passage)
                await waitForOwnedPlayback()
                return
            }
        }
        guard narration === current, generation == request, !Task.isCancelled else { return }
        if let data {
            do { try speech.playAudio(data, owner: recordingOwner) }
            catch { startFailed(passage) }
        } else {
            startFailed(passage)
        }
        await waitForOwnedPlayback()
    }
    /// Generated audio could not start: Apple speaks this passage only.
    private func startFailed(_ passage: String) {
        diagnostic(.appleFallback)
        replySpeechNotice = "Generated speech could not start. Using the Apple voice on this device."
        speakApple(passage)
    }
    private func waitForOwnedPlayback() async {
        let owner = recordingOwner
        let playID = UUID(); activePlayID = playID
        defer { if activePlayID == playID { activePlayID = nil } }
        await withTaskCancellationHandler {
            await speech.waitForPlayback(owner: owner)
        } onCancel: {
            // The device silences on its own cancel paths; this covers any other
            // canceller. The token keeps a late hop from stopping a newer play.
            Task { @MainActor [weak self] in
                guard let self, self.activePlayID == playID else { return }
                self.speech.silence(owner: owner)
            }
        }
        lastReplyAudioEndedAt = uptime()
        closeMonitorWhileMuted()
    }
    /// Releases a stream that will not be played; other renderings are unaffected.
    private func discard(_ rendering: ReplySpeechRendering) {
        guard case .streamedPCM = rendering else { return }
        rendering.discard(); diagnostic(.streamDiscarded)
    }
    private func releasePreparationWhenIdle(_ current: Narration) {
        Task { [weak self, weak current] in
            while let self, let current, self.narration === current, current.isBusy {
                if current.resolved { await current.pipeline?.drain(); continue }
                await current.resolving?.value
                if !current.resolved { break }
            }
            guard let self, let current, let token = current.preparation else { return }
            if self.narration === current, current.isBusy { return }
            self.speech.releaseReplyPreparation(token); current.preparation = nil
        }
    }
    private func cancelNarration() {
        guard let current = narration else { return }
        narration = nil
        current.resolving?.cancel(); current.pipeline?.cancel(); current.buffered = []
        speech.silence(owner: recordingOwner) // stop now, not one hop later
        if let token = current.preparation { speech.releaseReplyPreparation(token); current.preparation = nil }
    }
    private func speakApple(_ text: String) {
        let voice = AppleVoiceCatalog.resolve(speechPreferences, voices: AppleVoiceCatalog.installed())
        speech.speak(text, owner: recordingOwner, identifier: voice?.id, rate: speechPreferences.rate)
    }
    func waitForPlayback() async {
        while let current = narration, current.isBusy, !Task.isCancelled {
            if current.resolved { await current.pipeline?.drain(); continue }
            await current.resolving?.value
            if narration === current, !current.resolved { break }
        }
        await speech.waitForPlayback(owner: recordingOwner)
        // Normal drain releases monitor audio; acoustic interruption promotes it
        // into capture and must keep the retained lead-in and microphone running.
        if monitoringPlayback && !Task.isCancelled { stopMonitor() }
    }
    func silence() {
        cancelNarration()
        speech.silence(owner: recordingOwner)
        if conversationView { caption.clear() }
    }
    func stopPreview() {
        replyPreviewTask?.cancel(); replyPreviewTask = nil
        if replyIsPreviewing { speech.silence(owner: replyPreviewOwner); replyIsPreviewing = false }
        previewingVoice = nil
        speech.stopPreview(owner: replyPreviewOwner)
    }
    static let previewSentence = "Hello, I'm Omni. Take your time. We can think this through together."
    /// Previews what replies sound like on this device now: the first engine of the chain, or the
    /// Apple voice when this device is set to Apple only or no engine is up.
    func previewVoice(identifier: String?) {
        stopPreview()
        guard !(narration?.isBusy ?? false) else { return }
        guard !replyPreferences.appleOnly else {
            speech.preview(owner: replyPreviewOwner, identifier: identifier, rate: speechPreferences.rate); return
        }
        preview(appleIdentifier: identifier) { device in
            device.voiceChain.first.map { ($0, "\($0.engine.id)/\($0.voiceID)") }
        }
    }
    /// Previews one voice of one engine with a fixed sentence (Settings: a button per voice).
    func previewVoice(engineID: String, voiceID: String) {
        stopPreview()
        guard !(narration?.isBusy ?? false) else { return }
        preview(appleIdentifier: nil) { device in
            guard let engine = device.replyProviders.first(where: { $0.id == engineID }), engine.available, !engine.cloud,
                  let format = engine.format, engine.voices.contains(where: { $0.id == voiceID }) else { return nil }
            return (VoiceChainEngine(engine: engine, voiceID: voiceID, format: format), "\(engineID)/\(voiceID)")
        }
    }
    /// `pick` runs after the catalog is refreshed. Nil (nothing to preview with) or a failed
    /// render previews the Apple voice when `appleIdentifier` allows it, and says so.
    private func preview(appleIdentifier: String?, pick: @escaping @MainActor (ConversationDevice) -> (VoiceChainEngine, String)?) {
        let applePreviewAllowed = !replyPreferences.appleOnly
        guard let lease = speech.reservePreview(owner: replyPreviewOwner, cancel: { [weak self] in self?.replyPreviewTask?.cancel() }) else { return }
        let request = generation
        replyIsPreviewing = true
        replyPreviewTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.generation == request { self.replyIsPreviewing = false; self.previewingVoice = nil } }
            await self.refreshReplyProviders()
            guard !Task.isCancelled, self.generation == request, self.speech.ownsPreview(lease, owner: self.replyPreviewOwner) else { return }
            guard let (step, key) = pick(self), let provider = self.makeReplyProvider(step, sessionID: UUID().uuidString)?.cueProvider else {
                self.replySpeechNotice = "That voice is not available right now. Previewing the Apple voice on this device."
                if applePreviewAllowed { self.speech.preview(owner: self.replyPreviewOwner, identifier: appleIdentifier, rate: self.speechPreferences.rate) }
                return
            }
            self.previewingVoice = key
            do {
                let rendered = try await provider.render(Self.previewSentence)
                guard !Task.isCancelled, self.generation == request, self.speech.ownsPreview(lease, owner: self.replyPreviewOwner) else { return }
                if case .encodedAudio(let data) = rendered {
                    self.speech.configurePlaybackFailure(owner: self.replyPreviewOwner) { [weak self] reason in
                        self?.replySpeechNotice = reason
                    }
                    try self.speech.playPreviewAudio(data, owner: self.replyPreviewOwner, lease: lease)
                    await self.speech.waitForPlayback(owner: self.replyPreviewOwner)
                }
            } catch {
                guard !Task.isCancelled, !(error is CancellationError), self.generation == request else { return }
                self.replySpeechNotice = "\(step.engine.name) could not be previewed. Using the Apple voice on this device."
                self.speech.preview(owner: self.replyPreviewOwner, identifier: appleIdentifier, rate: self.speechPreferences.rate)
            }
        }
    }
}

/// Set by a stream's `failedBeforeAudio`, read after its playback drained.
@MainActor private final class StreamFailureFlag { var value = false }
struct CueKey: Hashable { let providerID: String; let voiceID: String; let phrase: String }
private struct RemoteReply {
    /// Reply passages: streamed when the setting is on and the engine streams.
    let provider: any ReplySpeechProvider
    /// Always buffered: cues, the cue cache, previews, and a passage whose stream
    /// produced no sound.
    let cueProvider: any ReplySpeechProvider
    let providerID: String
    /// The engine's name, for notices.
    let name: String
    let voiceID: String
    let maxCharacters: Int
    /// Packing limit for passages after the first (the engine's `packChars`).
    let packCharacters: Int
    /// The engine's `clauseChars`. Kept for diagnostics; it no longer cuts sentences (see `ReplySpeechPassages`).
    let clauseCharacters: Int?
}
private enum NarrationItem { case text(String), cue(String) }
/// The reply speech of one turn, with its cues, until it is silenced or the next
/// capture begins. The provider is resolved once (possibly refreshing the
/// catalog); items that arrive meanwhile are buffered in order.
@MainActor private final class Narration {
    let request: Int
    let sessionID: String
    /// This device speaks with its Apple voice only.
    let appleOnly: Bool
    var pipeline: NarrationPipeline?
    /// The fallback chain resolved for this narration, and the engine in use. Past the last
    /// engine, Apple speaks.
    var remotes: [RemoteReply] = []
    var engineIndex = 0
    var remote: RemoteReply? { engineIndex < remotes.count ? remotes[engineIndex] : nil }
    var resolved = false
    var resolving: Task<Void, Never>?
    var buffered: [NarrationItem] = []
    var preparation: UUID?
    var startedText = false
    /// Text items submitted so far; a narrated cue yields once this changes after it was queued.
    var textQueued = 0
    var cuePhrases: Set<String> = []
    var answerAudioRecorded = false
    /// Answer passages started so far (cues not counted): the index in the passage log.
    var passagesPlayed = 0
    var isBusy: Bool { !resolved || (pipeline?.isBusy ?? false) }
    init(request: Int, sessionID: String, appleOnly: Bool) {
        self.request = request; self.sessionID = sessionID; self.appleOnly = appleOnly
    }
}
