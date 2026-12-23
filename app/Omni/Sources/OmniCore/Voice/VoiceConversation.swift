import Foundation
import Observation

/// The microphone and speech engines are injected. No lifecycle callback can make a
/// pending permission request begin capture or submit a late transcript off screen.
@MainActor public protocol ConversationAudio: AnyObject {
    var recoveryNotice: String? { get }
    func configureInterruption(enabled: Bool, receive: @escaping @MainActor (VoiceInterruptionEvent) -> Void)
    func configureRecordingLimit(_ receive: @escaping @MainActor () -> Void)
    func start() async throws
    func finish() async throws -> String
    func cancel()
    func speak(_ text: String)
    /// A short filler phrase, already chosen by the conversation from `VoiceCuePhrases`
    /// (so self-echo can match it). It shares the reply's playback queue, so
    /// `waitForPlayback` also waits for it.
    func speakCue(_ cue: VoiceCue, phrase: String)
    func waitForPlayback() async
    func configureActivity(enabled: Bool, receive: @escaping @MainActor (VoiceActivityEvent) -> Void)
    /// Whether this turn's cues defer to interim lines (see `VoiceConversation.narratesWork`).
    func configureNarration(enabled: Bool)
    func recoverStartupDraft() async -> String?
    func setInputMuted(_ muted: Bool)
    func silence()
    /// Conversation view and its live mic apply to the next session (see `VoiceConversation.configureConversation`).
    func configureConversation(view: Bool, liveMicrophone: Bool)
    /// True while the device holds the microphone for this conversation (capturing, or listening while Omni speaks).
    var holdsMicrophone: Bool { get }
    /// The output route changed mid-session: whether listening over Omni is still safe on it.
    func setTalkOverAllowed(_ allowed: Bool)
    /// Live mic: listen for the owner while Omni works or speaks, through the interruption monitor.
    func listenWhileAnswering()
    /// Whether Omni's reply is audible now. Speech heard while it is not is the owner's cut-in.
    var isPlayingReply: Bool { get }
    /// When Omni's reply audio last went quiet (system uptime), or nil. Live mic: speech heard soon after is
    /// still checked as possible echo of Omni's own voice.
    var lastReplyAudioEndedAt: Double? { get }
    /// A tap cut-in: stop Omni's voice and start a capture, without touching the running turn.
    func cutIn() async throws
}

public enum VoiceInterruptionEvent: Sendable { case speech, speechEvidence(VoiceActivityFrame), unavailable(String), playbackFailed(String) }

public extension ConversationAudio {
    func recoverStartupDraft() async -> String? { nil }
    func speakCue(_ cue: VoiceCue, phrase: String) {}
    func configureNarration(enabled: Bool) {}
    func setInputMuted(_ muted: Bool) {}
    func configureInterruption(enabled: Bool, receive: @escaping @MainActor (VoiceInterruptionEvent) -> Void) {}
    var recoveryNotice: String? { nil }
    func configureRecordingLimit(_ receive: @escaping @MainActor () -> Void) {}
    func configureConversation(view: Bool, liveMicrophone: Bool) {}
    var holdsMicrophone: Bool { false }
    func setTalkOverAllowed(_ allowed: Bool) {}
    func listenWhileAnswering() {}
    /// Treats any speech as heard during playback: today's rule.
    var isPlayingReply: Bool { true }
    var lastReplyAudioEndedAt: Double? { nil }
    func cutIn() async throws { silence(); try await start() }
    func configureActivity(enabled: Bool, receive: @escaping @MainActor (VoiceActivityEvent) -> Void) {
        if enabled { receive(.unavailable("Automatic speech detection is unavailable. Use Send turn.")) }
    }
}

@MainActor @Observable public final class VoiceConversation {
    public enum DraftReason { case pause, recordingLimit, microphoneMute }
    public enum State: Equatable { case off, preparing, listening, transcribing, answering, speaking, paused }
    public private(set) var state: State = .off
    public private(set) var isMicrophoneMuted = false
    public func setMicrophoneMuted(_ muted: Bool) {
        guard isSessionActive else { return }
        isMicrophoneMuted = muted
        audio.setInputMuted(muted)
        if muted {
            activityWatchdog?.cancel(); activityWatchdog = nil; endpointCountdown = nil
        } else if liveMicrophone, heldUtterance == nil, state == .answering || state == .speaking {
            // Held words wait for the turn to end; listening again could replace them.
            audio.listenWhileAnswering()
        }
    }
    public private(set) var problem: String?
    public private(set) var transcript = ""
    public private(set) var continuingDraft = ""
    private var capturedText = ""
    public private(set) var captureNotice: String?
    private var emptyAutomaticAttempts = 0
    /// An explicit Resume may continue an unsent draft; a fresh voice launch must
    /// still leave unrelated composer text alone.
    public func canStart(withDraft draft: String) -> Bool {
        canStart && (draft.isEmpty || (state == .paused && isSessionActive))
    }
    public func draftAfterCapture(preserving currentDraft: String) -> String {
        currentDraft == continuingDraft ? transcript : Self.join(currentDraft, capturedText)
    }
    private static func join(_ prefix: String, _ suffix: String) -> String {
        [prefix, suffix].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: " ")
    }
    private let audio: any ConversationAudio
    public private(set) var isSessionActive = false
    public var canAutomaticallyListen: @MainActor () -> Bool = { false }
    public private(set) var endpointCountdown: Int?
    public private(set) var activityNotice: String?
    public var acousticInterruptionEnabled = false
    public private(set) var interruptionNotice: String?
    public var saveRecoveredDraft: @MainActor (String) -> Void = { _ in }
    /// Installed by the UI: keeps held words as an unsent draft when Pause arrives.
    public var saveHeldDraft: @MainActor (String) -> Void = { _ in }
    public var recordingLimitReached: @MainActor () -> Void = {}
    public var automaticFinish: @MainActor () -> Void = {}
    public private(set) var endpointMode: VoiceTurnMode = .thinkAloud
    public private(set) var endpointPause = 12.0
    /// The "Sending in 3…" grace for a pause of 2 seconds or more (see `VoiceEndpointPolicy`).
    public private(set) var endpointCountdownEnabled = true
    private var endpointPolicy = VoiceEndpointPolicy()
    private var activityWatchdog: Task<Void, Never>?
    private var lastActivityAt: Double?
    private var activityStartedAt: Double?
    private var pendingCompletion: [TimelineItem]?
    public private(set) var isSubmitting = false
    private var drainTask: Task<Void, Never>?
    private var generation = 0
    private var starting = false
    private var privacyLocked = false
    /// Installed by the UI: whether the thread's turn is still running. Narrated turns hold a
    /// cut-in's words while it is true.
    public var isTurnRunning: @MainActor () -> Bool = { false }
    /// The owner's words, held while Omni's turn runs; sent once it ends. Never cancels or steers the turn.
    public private(set) var heldUtterance: String?
    nonisolated public static let heldNotice = "I'll get to that next."
    /// Conversation view: cutting in holds the words and leaves the turn running.
    public private(set) var conversationView = false
    /// Conversation view with "Talk while Omni speaks": the mic listens while Omni works or speaks.
    public private(set) var liveMicrophone = false
    /// Why the microphone does not listen over Omni this session although a setting asks for it (the output
    /// cannot be echo-cancelled), in words for the screen. Nil when it listens, or when no setting asks.
    public private(set) var liveMicrophoneNote: String?
    /// Whether a cut-in while a turn runs holds the words instead of sending them.
    public var holdsCutIns: Bool { narratesWork || conversationView }
    /// A tap cut-in is possible: conversation view, a live unmuted session, Omni answering or speaking, nothing held.
    public var canCutIn: Bool {
        conversationView && isSessionActive && !privacyLocked && !isMicrophoneMuted && heldUtterance == nil
            && (state == .answering || state == .speaking)
    }
    public var canStart: Bool { !privacyLocked && !isMicrophoneMuted && !starting && heldUtterance == nil && (state == .off || state == .paused || state == .answering || state == .speaking) }
    /// Assistant blocks already narrated in full, by block id.
    private var spoken: [String: String] = [:]
    /// Sentence state for blocks still streaming, by block id.
    private var streams: [String: SentenceStream] = [:]
    private var hasQueuedReplySpeech = false
    // Spoken cues: an acknowledgement if no answer starts soon after sending (narration
    // off only), and tool-progress phrases while Hermes works.
    static let acknowledgementDelay = 0.7
    static let cueInterval = 4.0
    /// With narration on, a tool cue waits this long for an interim line first.
    static let narrationFallbackDelay = 1.5
    private let hasPendingApproval: @MainActor () -> Bool
    /// Waits before the acknowledgement; injected so tests fire it by hand.
    var sleep: @MainActor (Double) async -> Void = { try? await Task.sleep(for: .seconds($0)) }
    private var acknowledgementTask: Task<Void, Never>?
    /// Answer prose was spoken in this turn; tool cues stop from then on.
    private var answerStarted = false
    private var cuedTools: Set<String> = []
    private var lastCueAt: Double?
    /// Narrated turns: Omni's interim lines are spoken; the canned cue is only a fallback.
    public private(set) var narratesWork = false
    private var lastLineAt: Double?
    /// Answer sentences handed to speech this turn (a counter, so same-tick lines still count).
    private var linesSpoken = 0
    /// Blocks that spoke a sentence while still streaming.
    private var blocksSpokenWhileStreaming: Set<String> = []
    /// Blocks that finalized while work ran after speaking a line; one per block. Content-free.
    public private(set) var interimLinesQueued = 0
    private var toolStartedAt: [String: Double] = [:]
    private var runningToolIDs: Set<String> = []
    private var fallbackTasks: [String: Task<Void, Never>] = [:]
    /// Round-robin acknowledgement variant for this conversation.
    private var acknowledgementVariant = 0
    // Self-echo defenses. Omni can hear its own reply (acoustic interruption during
    // playback, or output latency right after it) and must not send that as the owner.
    /// Clock for playback end; frames carry the same system-uptime clock.
    var uptime: @MainActor () -> Double = { ProcessInfo.processInfo.systemUptime }
    /// What Omni spoke or queued for the current or most recent reply.
    private var replyNarration = ""
    private var lastPlaybackEndedAt: Double?
    private var captureSpeechOnset: Double?
    private var captureBeganDuringPlayback = false
    private var automaticSubmitPending = false
    private var selfHearing = VoiceSelfHearingBreaker()
    private var echoRetries = 0
    /// Automatic sending stopped because Omni seemed to answer itself. Cleared by an owner tap.
    public private(set) var isPausedForSelfHearing = false
    public static let selfHearingNotice = "Voice paused: Omni may be hearing itself. Your words are saved as an unsent draft. Tap Resume to keep talking."
    public init(audio: any ConversationAudio, hasPendingApproval: @escaping @MainActor () -> Bool = { false }) {
        self.audio = audio
        self.hasPendingApproval = hasPendingApproval
    }

    /// Preferences apply to the next capture. Changing modes requires pausing first.
    public func configureEndpoint(mode: VoiceTurnMode, pauseSeconds: Double, countdown: Bool = true) {
        guard state == .off || state == .paused else { return }
        endpointMode = mode
        endpointPause = VoiceTurnPreferences.pauseChoices.contains(pauseSeconds) ? pauseSeconds : 12
        endpointCountdownEnabled = countdown
    }
    /// Applies to the next turn; ignored while a session is working, like `configureEndpoint`.
    public func configureNarration(enabled: Bool) {
        guard state == .off || state == .paused else { return }
        narratesWork = enabled
        audio.configureNarration(enabled: enabled)
    }
    /// Applies to the next session; ignored while one is working, like `configureNarration`.
    public func configureConversation(view: Bool, talkWhileSpeaking: Bool, unavailable: String? = nil) {
        guard state == .off || state == .paused else { return }
        liveMicrophoneRequested = view && talkWhileSpeaking
        conversationView = view
        liveMicrophone = view && talkWhileSpeaking && unavailable == nil
        liveMicrophoneNote = view ? unavailable : nil
        audio.configureConversation(view: view, liveMicrophone: liveMicrophone)
    }
    /// The conversation view asked for the live microphone (before the route was considered).
    private var liveMicrophoneRequested = false
    /// The output route changed during a session (headphones in or out, AirPlay picked): listening over Omni follows
    /// it now rather than at the next session. `unavailable` is the route's reason, or nil when it is safe.
    public func updateTalkOverRoute(unavailable: String?) {
        guard isSessionActive else { return }
        audio.setTalkOverAllowed(unavailable == nil)
        let wasLive = liveMicrophone
        liveMicrophone = liveMicrophoneRequested && unavailable == nil
        liveMicrophoneNote = conversationView ? unavailable : nil
        if liveMicrophone && !wasLive, !isMicrophoneMuted, heldUtterance == nil, state == .answering || state == .speaking {
            audio.listenWhileAnswering()
        }
    }
    /// When his speech was last heard in this session (system uptime): detector frames while listening, or a cut-in.
    public private(set) var lastHeardSpeechAt: Double?
    public func keepListening() {
        guard state == .listening else { return }
        automaticSubmitPending = false
        endpointPolicy.keepListening()
        endpointCountdown = nil
    }
    private func receiveActivity(_ event: VoiceActivityEvent, request: Int) {
        guard request == generation, isSessionActive, !isMicrophoneMuted, endpointMode == .automatic else { return }
        switch event {
        case .unavailable(let reason): disableEndpoint(reason)
        case .frame(let frame):
            guard state == .listening, activityNotice == nil else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let decision = endpointPolicy.accept(frame, now: now)
            if decision != .unavailable {
                if frame.isSpeech {
                    lastHeardSpeechAt = now
                    if captureSpeechOnset == nil { captureSpeechOnset = frame.capturedAt }
                    automaticSubmitPending = false
                }
                if lastActivityAt == nil { VoiceDiagnostics.record(.activityFirstFrame) }
                // Delivery liveness and source freshness are different checks.
                // The endpoint policy above still rejects old or discontinuous audio.
                lastActivityAt = now
            }
            switch decision {
            case .none: endpointCountdown = nil
            case .countdown(let seconds): endpointCountdown = seconds
            case .send:
                endpointCountdown = nil
                guard !privacyLocked else { return }
                automaticSubmitPending = true
                automaticFinish()
            case .unavailable: disableEndpoint("Automatic detection fell behind. Use Send turn.")
            }
        }
    }
    private func disableEndpoint(_ reason: String) {
        guard activityNotice == nil else { return }
        VoiceDiagnostics.record(.activityUnavailable)
        endpointPolicy.disable(); endpointCountdown = nil; activityNotice = reason
        activityWatchdog?.cancel(); activityWatchdog = nil
    }
    private func watchActivity(request: Int) {
        guard endpointMode == .automatic, activityNotice == nil else { return }
        activityWatchdog?.cancel()
        lastActivityAt = nil
        activityStartedAt = ProcessInfo.processInfo.systemUptime
        activityWatchdog = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                guard let self, self.generation == request, self.state == .listening else { return }
                let now = ProcessInfo.processInfo.systemUptime
                if let last = self.lastActivityAt {
                    if now - last > 0.75 {
                        VoiceDiagnostics.record(.activityWatchdog)
                        self.disableEndpoint("Automatic detection stopped receiving audio. Use Send turn.")
                        return
                    }
                } else if let started = self.activityStartedAt, now - started > 2 {
                    VoiceDiagnostics.record(.activityWatchdog)
                    self.disableEndpoint("Automatic detection did not start receiving audio. Use Send turn.")
                    return
                }
            }
        }
    }

    public func setPrivacyLocked(_ locked: Bool) {
        privacyLocked = locked
        if locked { cancel() }
    }

    /// An owner action. Clears the self-hearing pause; automatic relistening uses `relisten`.
    public func start(continuingDraft draft: String = "") async {
        selfHearing.ownerActed(); isPausedForSelfHearing = false; echoRetries = 0
        VoiceDiagnostics.record(state == .paused ? .resumed : .sessionStart)
        await startCapture(continuingDraft: draft, resetEmptyAttempts: true)
    }
    private func relisten() async {
        VoiceDiagnostics.record(state == .paused ? .resumed : .sessionStart)
        await startCapture(continuingDraft: "", resetEmptyAttempts: true)
    }
    private func startCapture(continuingDraft draft: String, resetEmptyAttempts: Bool) async {
        guard canStart else { return }
        if resetEmptyAttempts { emptyAutomaticAttempts = 0 }
        starting = true
        defer { starting = false }
        resetSession(recordEvent: false)
        isSessionActive = true
        let request = generation
        continuingDraft = draft; capturedText = ""
        captureSpeechOnset = nil; captureBeganDuringPlayback = false; automaticSubmitPending = false
        state = .preparing; problem = nil; transcript = draft
        activityNotice = nil; interruptionNotice = nil; endpointCountdown = nil
        audio.configureInterruption(enabled: acousticInterruptionEnabled) { [weak self] event in
            guard let self, self.generation == request, self.isSessionActive, !self.privacyLocked else { return }
            switch event {
            case .unavailable(let reason): self.interruptionNotice = reason
            case .playbackFailed(let reason):
                self.pause(); self.problem = "Speech playback stopped: \(reason). Resume or review the reply in chat."
            case .speech, .speechEvidence:
                guard !self.isMicrophoneMuted, self.heldUtterance == nil else { return }
                guard self.state == .answering || self.state == .speaking else { return }
                // Onset is during playback: possibly Omni's own voice until the transcript says otherwise.
                // With the live mic and nothing playing, the speech is the owner's cut-in while Omni works.
                let playing = !self.liveMicrophone || self.audio.isPlayingReply
                let now = self.uptime()
                self.lastHeardSpeechAt = now
                if playing { self.lastPlaybackEndedAt = now } else {
                    VoiceDiagnostics.record(.cutInWhileWorking)
                    // Reply audio that just went quiet (between passages, or before the drain runs) keeps the
                    // capture playback-adjacent within `VoiceSelfEcho.windowSeconds`, so the self-echo check runs.
                    if let ended = self.audio.lastReplyAudioEndedAt, ended > (self.lastPlaybackEndedAt ?? -.infinity) {
                        self.lastPlaybackEndedAt = ended
                    }
                }
                self.captureSpeechOnset = now
                self.captureBeganDuringPlayback = playing
                self.stopReplyForCapture()
                if case .speechEvidence(let evidence) = event {
                    _ = self.endpointPolicy.accept(evidence, now: ProcessInfo.processInfo.systemUptime)
                }
                self.state = .listening
                self.watchActivity(request: request)
            }
        }
        endpointPolicy = VoiceEndpointPolicy(pauseSeconds: endpointPause, countdown: endpointCountdownEnabled)
        audio.configureRecordingLimit { [weak self] in
            guard let self, self.generation == request, self.state == .listening else { return }
            self.recordingLimitReached()
        }
        audio.configureActivity(enabled: endpointMode == .automatic) { [weak self] event in
            self?.receiveActivity(event, request: request)
        }
        do {
            try await audio.start()
            guard generation == request, !Task.isCancelled else { VoiceDiagnostics.record(.staleCallback); return }
            state = .listening
            VoiceDiagnostics.record(.captureReady)
            watchActivity(request: request)
        } catch {
            guard generation == request else { return }
            if !(error is CancellationError), !Task.isCancelled,
               let recovered = await audio.recoverStartupDraft(), !recovered.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard generation == request, !Task.isCancelled else { return }
                capturedText = recovered
                transcript = Self.join(continuingDraft, recovered)
                state = .transcribing
                saveRecoveredDraft(transcript)
                audio.cancel(); state = .paused
                problem = "Microphone startup stopped. Recognized words are saved as an unsent draft; some audio may not have been recognized."
            } else {
                guard generation == request else { return }
                audio.cancel(); state = .paused
                if !(error is CancellationError) { problem = error.localizedDescription }
            }
            VoiceDiagnostics.record(.captureFailed)
        }
    }

    /// Stops Omni's reply and readies a fresh capture. Shared by a voice interruption and a tap cut-in;
    /// the turn itself keeps running.
    private func stopReplyForCapture() {
        automaticSubmitPending = false
        drainTask?.cancel(); drainTask = nil
        audio.silence(); resetReplySpeech(); pendingCompletion = nil
        cancelAcknowledgement()
        endpointPolicy = VoiceEndpointPolicy(pauseSeconds: endpointPause, countdown: endpointCountdownEnabled)
        // The resumed prefix belonged to the accepted previous turn.
        // Retained microphone lead-in starts a new turn, never that draft again.
        continuingDraft = ""; capturedText = ""; captureNotice = nil
        emptyAutomaticAttempts = 0
        transcript = ""
    }

    /// A tap cut-in in conversation view: Omni stops speaking and listens. The turn is never
    /// cancelled; words spoken while it runs are held. `generation` is kept, so the session's
    /// interruption and activity callbacks stay valid.
    public func cutIn() async {
        guard canCutIn else { return }
        VoiceDiagnostics.record(.cutInTapped)
        selfHearing.ownerActed()
        let request = generation
        captureSpeechOnset = nil; captureBeganDuringPlayback = false
        stopReplyForCapture()
        state = .preparing
        do {
            try await audio.cutIn()
            guard generation == request, !Task.isCancelled else { VoiceDiagnostics.record(.staleCallback); return }
            state = .listening
            watchActivity(request: request)
        } catch {
            guard generation == request else { return }
            audio.cancel(); state = .paused
            if !(error is CancellationError) { problem = error.localizedDescription }
        }
    }

    public func finish(submit: Bool = true, draftReason: DraftReason = .recordingLimit, send: @MainActor (String) async -> Bool) async {
        guard !privacyLocked, (!submit || !isMicrophoneMuted), state == .listening else { return }
        let request = generation
        // Only the endpoint may auto-submit; any other submit is an owner tap.
        let automatic = submit && automaticSubmitPending
        automaticSubmitPending = false
        if submit && !automatic { selfHearing.ownerActed() }
        activityWatchdog?.cancel(); activityWatchdog = nil; endpointCountdown = nil
        state = .transcribing; captureNotice = nil
        VoiceDiagnostics.record(.transcribing)
        do {
            let captured = try await audio.finish().trimmingCharacters(in: .whitespacesAndNewlines)
            guard generation == request, !Task.isCancelled else { VoiceDiagnostics.record(.staleCallback); return }
            capturedText = captured
            let text = Self.join(continuingDraft, captured)
            guard !text.isEmpty else {
                VoiceDiagnostics.record(.emptyCapture)
                state = .paused
                if let recovery = audio.recoveryNotice {
                    problem = recovery
                } else if submit, !isMicrophoneMuted, endpointMode == .automatic, continuingDraft.isEmpty,
                          canAutomaticallyListen(), emptyAutomaticAttempts < 2 {
                    emptyAutomaticAttempts += 1
                    VoiceDiagnostics.record(.emptyRetry)
                    await startCapture(continuingDraft: "", resetEmptyAttempts: false)
                    if state == .listening { captureNotice = "Didn't catch that. Still listening." }
                } else {
                    problem = !submit && draftReason != .recordingLimit ? nil : "No speech was recognized. Resume when you're ready to try again."
                }
                return
            }
            if !captured.isEmpty { emptyAutomaticAttempts = 0 }
            let recovery = audio.recoveryNotice
            transcript = text; resetReplySpeech(); pendingCompletion = nil
            answerStarted = false; cuedTools = []; resetNarration()
            if let recovery {
                saveRecoveredDraft(text)
                state = .paused; problem = recovery
                return
            }
            if automatic {
                let adjacent = isPlaybackAdjacentCapture
                if adjacent, VoiceSelfEcho.isLikelyEcho(captured, of: replyNarration) {
                    VoiceDiagnostics.record(.echoDiscarded)
                    await discardEcho()
                    return
                }
                if selfHearing.automaticTurn(playbackAdjacent: adjacent) {
                    VoiceDiagnostics.record(.selfHearingPause)
                    isPausedForSelfHearing = true
                    saveRecoveredDraft(text)
                    state = .paused; problem = Self.selfHearingNotice
                    return
                }
                if adjacent { VoiceDiagnostics.record(.playbackAdjacentTurnAccepted) }
            }
            if submit, holdsCutIns, isTurnRunning() { hold(text); return }
            await self.submit(text, request: request, submitting: submit, draftReason: draftReason, send: send)
        } catch {
            guard generation == request else { return }
            audio.cancel(); state = .paused
            VoiceDiagnostics.record(.captureFailed)
            if !(error is CancellationError) { problem = error.localizedDescription }
        }
    }

    /// Holds the owner's words until the running turn ends. The turn is never cancelled.
    private func hold(_ text: String) {
        heldUtterance = text
        pendingCompletion = nil
        state = .answering; captureNotice = Self.heldNotice
        VoiceDiagnostics.record(.utteranceHeld)
    }

    /// Sends the held words once the turn has ended. Does nothing while it still runs.
    public func sendHeldUtterance(send: @MainActor (String) async -> Bool) async {
        guard let text = heldUtterance, isSessionActive, !isTurnRunning() else { return }
        heldUtterance = nil; captureNotice = nil
        VoiceDiagnostics.record(.heldUtteranceSent)
        state = .transcribing
        await submit(text, request: generation, send: send)
    }

    /// The shared tail of a spoken turn: send, then move to answering (or hold on a 409).
    private func submit(_ text: String, request: Int, submitting submit: Bool = true,
                        draftReason: DraftReason = .recordingLimit, send: @MainActor (String) async -> Bool) async {
        isSubmitting = submit
        if submit { VoiceDiagnostics.record(.sending) }
        let sent = await send(text)
        guard generation == request, !Task.isCancelled else { VoiceDiagnostics.record(.staleCallback); return }
        isSubmitting = false
        if sent {
            if submit { replyNarration = ""; echoRetries = 0 }
            VoiceDiagnostics.record(submit ? .sendAccepted : .paused)
            state = submit ? .answering : .paused
            if !submit {
                if draftReason == .microphoneMute {
                    problem = nil; captureNotice = "Your words are saved as an unsent draft."
                } else {
                    problem = draftReason == .pause ? "Your words are saved as an unsent draft." : "Recording limit reached. Your words are saved as a draft."
                }
            }
            // Narrated, the only canned cue is the tool fallback: Omni's own line covers latency.
            if submit, !narratesWork { scheduleAcknowledgement() }
            if submit, liveMicrophone, !isMicrophoneMuted { audio.listenWhileAnswering() }
            if submit, let completed = pendingCompletion {
                pendingCompletion = nil
                agentDidComplete(completed)
            }
        }
        else if submit, holdsCutIns, isTurnRunning() { hold(text) }
        else { VoiceDiagnostics.record(.sendFailed); state = .paused; problem = "The voice message could not be sent. Review it and retry in this conversation." }
    }

    /// Speech that began during playback or within `VoiceSelfEcho.windowSeconds` of its end.
    private var isPlaybackAdjacentCapture: Bool {
        if captureBeganDuringPlayback { return true }
        guard let end = lastPlaybackEndedAt, let onset = captureSpeechOnset else { return false }
        return onset - end <= VoiceSelfEcho.windowSeconds
    }

    /// The echo is not the owner's turn: nothing is sent or kept as a draft. Listen
    /// again (playback has stopped, so there is nothing left to echo) or wait for a tap.
    private func discardEcho() async {
        transcript = continuingDraft; capturedText = ""
        state = .paused
        if endpointMode == .automatic, !isMicrophoneMuted, continuingDraft.isEmpty, canAutomaticallyListen(), echoRetries < 2 {
            echoRetries += 1
            await startCapture(continuingDraft: "", resetEmptyAttempts: false)
            if state == .listening { captureNotice = "Ignored audio that matched Omni's reply. Still listening." }
        } else {
            captureNotice = "Ignored audio that matched Omni's reply. Resume when you're ready."
        }
    }

    /// Narrate assistant streaming blocks. While a block streams, each finished
    /// sentence is spoken as soon as `SentenceStream` emits it (it holds back open
    /// Markdown structures); the final snapshot speaks only the remainder. A block
    /// whose spoken opening was rewritten stops narrating, so nothing repeats.
    /// The complete original stays in chat while narration omits artifacts.
    public func consume(_ timeline: [TimelineItem], running: Bool) {
        guard isSessionActive, heldUtterance == nil, state == .answering || state == .speaking else { return }
        if running {
            drainTask?.cancel(); drainTask = nil
            state = .answering
        }
        for item in timeline {
            switch item {
            case .streamingText(let id, let text, let final):
                guard spoken[id] == nil else { continue }
                if running && !final {
                    var stream = streams[id] ?? SentenceStream()
                    let sentences = stream.feed(text)
                    streams[id] = stream
                    sentences.forEach(speakAnswer)
                    if narratesWork, !sentences.isEmpty { blocksSpokenWhileStreaming.insert(id) }
                } else {
                    spoken[id] = text
                    let before = linesSpoken
                    if var stream = streams.removeValue(forKey: id) {
                        // Empty after a rewrite: the final text would repeat the opening.
                        stream.finish(text).forEach(speakAnswer)
                    } else {
                        speakAnswer(SpeechText.narration(from: text))
                    }
                    let streamed = blocksSpokenWhileStreaming.remove(id) != nil
                    if narratesWork, running, streamed || linesSpoken != before {
                        interimLinesQueued += 1
                        VoiceDiagnostics.record(.interimLineQueued)
                    }
                }
            case .tool(let id, let name, _, _, true) where running:
                guard !cuedTools.contains(id) else { continue }
                cuedTools.insert(id)
                cancelAcknowledgement()
                if narratesWork {
                    guard VoiceCuePhrases.cuesForTool(named: name) else { continue }
                    toolStartedAt[id] = uptime(); scheduleFallback(id: id, name: name); continue
                }
                guard !answerStarted else { VoiceDiagnostics.record(.cueSuppressedAnswer); continue }
                guard !hasPendingApproval() else { VoiceDiagnostics.record(.cueSuppressedApproval); continue }
                playCue(.toolProgress(name))
            case .tool(let id, _, _, _, false) where running:
                // First sight of a tool that has already finished: no cue (nothing is running to narrate).
                if !cuedTools.contains(id) { cuedTools.insert(id); VoiceDiagnostics.record(.cueToolSeenFinished) }
            default: continue
            }
        }
        if narratesWork {
            runningToolIDs = running ? Set(timeline.compactMap { item in
                if case .tool(let id, _, _, _, true) = item { id } else { nil }
            }) : []
        }
    }

    /// Narrated turns: the canned tool cue plays only if no line covered the tool start.
    private func scheduleFallback(id: String, name: String) {
        let request = generation
        let wait = sleep
        fallbackTasks[id]?.cancel()
        // The set is refreshed after the loop; this tool is running by definition.
        runningToolIDs.insert(id)
        fallbackTasks[id] = Task { [weak self] in
            await wait(Self.narrationFallbackDelay)
            guard let self, !Task.isCancelled, self.generation == request else { return }
            self.fallbackTasks[id] = nil
            guard self.isSessionActive, self.heldUtterance == nil, self.state == .answering, self.runningToolIDs.contains(id) else { return }
            let started = self.toolStartedAt[id] ?? 0
            if let line = self.lastLineAt, line >= started - Self.narrationFallbackDelay { return }
            guard VoiceCuePhrases.cuesForTool(named: name) else { return }
            guard !self.hasPendingApproval() else { VoiceDiagnostics.record(.cueSuppressedApproval); return }
            VoiceDiagnostics.record(.cueFallbackFired)
            self.playCue(.toolProgress(name))
        }
    }

    private func resetNarration() {
        lastLineAt = nil; toolStartedAt = [:]; runningToolIDs = []
        blocksSpokenWhileStreaming = []; linesSpoken = 0; interimLinesQueued = 0
        fallbackTasks.values.forEach { $0.cancel() }; fallbackTasks = [:]
    }

    private func speakAnswer(_ narration: String) {
        let words = narration.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return }
        linesSpoken += 1
        if narratesWork { lastLineAt = uptime() } else { answerStarted = true }
        cancelAcknowledgement()
        appendReplyNarration(words)
        if !hasQueuedReplySpeech {
            VoiceDiagnostics.record(.replyTextQueued)
            hasQueuedReplySpeech = true
        }
        audio.speak(words)
    }

    /// At most one cue per `cueInterval`, across acknowledgements and tool cues.
    /// The phrase joins `replyNarration` so the self-echo check can recognise it.
    private func playCue(_ cue: VoiceCue) {
        VoiceDiagnostics.record(.cueRequested)
        let now = uptime()
        if let last = lastCueAt, now - last < Self.cueInterval { VoiceDiagnostics.record(.cueSuppressedInterval); return }
        lastCueAt = now
        var variant = 0
        if cue == .acknowledgement {
            variant = acknowledgementVariant
            acknowledgementVariant = (acknowledgementVariant + 1) % VoiceCuePhrases.acknowledgements.count
        }
        let phrase = VoiceCuePhrases.phrase(for: cue, variant: variant)
        appendReplyNarration(phrase)
        audio.speakCue(cue, phrase: phrase)
    }

    private func appendReplyNarration(_ words: String) {
        replyNarration = String(Self.join(replyNarration, words).suffix(8000))
    }

    private func scheduleAcknowledgement() {
        acknowledgementTask?.cancel()
        let request = generation
        let wait = sleep
        acknowledgementTask = Task { [weak self] in
            await wait(Self.acknowledgementDelay)
            guard let self, !Task.isCancelled, self.generation == request else { return }
            self.acknowledgementTask = nil
            guard self.isSessionActive, self.heldUtterance == nil, self.state == .answering else { return }
            guard !self.answerStarted else { VoiceDiagnostics.record(.cueSuppressedAnswer); return }
            guard !self.hasPendingApproval() else { VoiceDiagnostics.record(.cueSuppressedApproval); return }
            self.playCue(.acknowledgement)
        }
    }

    private func cancelAcknowledgement() {
        acknowledgementTask?.cancel(); acknowledgementTask = nil
    }

    private func resetReplySpeech() {
        spoken = [:]; streams = [:]; hasQueuedReplySpeech = false
    }

    /// Call only for the completed voice run, including replies completed before
    /// the UI observed running=true. The supplied timeline is its final snapshot.
    public func agentDidComplete(_ timeline: [TimelineItem]) {
        guard isSessionActive, heldUtterance == nil else { return }
        if state == .transcribing, isSubmitting { pendingCompletion = timeline; return }
        guard state == .answering || state == .speaking else { return }
        consume(timeline, running: false)
        beginPlaybackDrain()
    }

    private func beginPlaybackDrain() {
        if drainTask == nil {
            VoiceDiagnostics.record(.playbackDrain)
            state = .speaking
            let request = generation
            drainTask = Task { [weak self] in
                guard let self else { return }
                await self.audio.waitForPlayback()
                guard !Task.isCancelled, self.generation == request, self.isSessionActive, !self.privacyLocked, self.state == .speaking else { return }
                self.lastPlaybackEndedAt = self.uptime()
                self.drainTask = nil
                self.state = .paused
                guard !self.isMicrophoneMuted, self.canAutomaticallyListen() else {
                    self.problem = self.isMicrophoneMuted ? nil : "Session paused. Review the conversation, then resume when ready."
                    return
                }
                VoiceDiagnostics.record(.listeningAgain)
                await self.relisten()
            }
        }
    }

    /// Pause suspends this session; only an explicit start resumes it.
    public func pause() {
        guard isSessionActive else { return }
        stopAudio()
        VoiceDiagnostics.record(.paused)
        state = .paused
        releaseMicrophoneIfHeld()
        if let words = heldUtterance {
            // Held words are never dropped on Pause: keep them as an unsent draft.
            heldUtterance = nil; captureNotice = nil
            saveHeldDraft(words)
            VoiceDiagnostics.record(.heldUtteranceSaved)
            problem = "Your words are saved as an unsent draft."
        }
    }

    /// "Session paused · Mic off" and an ended session must mean the microphone is released. `stopAudio()` does
    /// that; this checks it and, if a capture is somehow still held, logs it and releases it again.
    private func releaseMicrophoneIfHeld() {
        guard audio.holdsMicrophone else { return }
        VoiceDiagnostics.record(.microphoneHeldWhileIdle)
        audio.cancel()
    }
    private func stopAudio() {
        generation += 1
        activityWatchdog?.cancel(); activityWatchdog = nil; endpointCountdown = nil; lastActivityAt = nil; activityStartedAt = nil
        drainTask?.cancel(); drainTask = nil
        cancelAcknowledgement(); resetNarration()
        audio.cancel(); audio.silence(); resetReplySpeech(); isSubmitting = false; pendingCompletion = nil
    }

    public func cancel() { resetSession(recordEvent: true) }
    private func resetSession(recordEvent: Bool) {
        if recordEvent, isSessionActive { VoiceDiagnostics.record(.cancelled) }
        stopAudio(); isMicrophoneMuted = false; audio.setInputMuted(false); isSessionActive = false; state = .off
        releaseMicrophoneIfHeld()
        continuingDraft = ""; capturedText = ""; captureNotice = nil; heldUtterance = nil
    }
}
