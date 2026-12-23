import AVFoundation
import Combine
import OmniCore
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// A persistent local voice session with explicit or opted-in automatic turn completion.
struct ConversationVoiceControl: View {
    let session: SessionModel
    let model: ThreadModel?
    let draft: Binding<String>?
    let maximumHeight: CGFloat
    @Binding var expanded: Bool
    /// The conversation screen is showing in place of the panel (conversation view on). Only `ThreadView` binds it.
    @Binding var conversationShown: Bool
    @State private var awakeHolder = UUID()
    /// The height the screen fills: the thread's whole area.
    let screenHeight: CGFloat
    let title: String
    /// Whether the panel offers "Open conversation view". Only `ThreadView` can show the screen, so only it sets this.
    let offersConversationScreen: Bool
    /// Type: the voice pauses, the screen closes and the thread focuses its composer.
    let onType: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.scenePhase) private var phase
    @Environment(\.voiceActivationSceneID) private var voiceSceneID
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var binding: VoiceControlBinding
    @State private var device: ConversationDevice
    private var voice: VoiceConversation { binding.voice }
    @State private var selected = ConversationDevice.Engine.apple
    @State private var showingVoiceSettings = false
    @State private var showingTranscript = false
    @State private var panelContentHeight: CGFloat = 280
    @State private var mounted = false
    @State private var startTracker = VoiceStartTracker()
    @State private var action: Task<Void, Never>?
    @State private var heldTask: Task<Void, Never>?
    // Background voice (see `VoiceBackground`): the silence watch, the system interruption memory, the observation
    // that drives the reply while views may not update, and the route last judged for listening over Omni.
    @State private var idleWatch: VoiceIdleWatch?
    @State private var idleTask: Task<Void, Never>?
    @State private var lastHypothesis = ""
    @State private var interruptions = VoiceAudioInterruptions()
    @State private var observation = VoiceObservationLoop()
    @State private var routeVerdict: String?
    #if os(macOS)
    @State private var outputObserver = MacOutputRouteObserver()
    #endif
    init(session: SessionModel, model: ThreadModel? = nil, draft: Binding<String>? = nil, expanded: Binding<Bool>, maximumHeight: CGFloat = 280,
         conversationShown: Binding<Bool> = .constant(false), screenHeight: CGFloat = 0, title: String = "",
         offersConversationScreen: Bool = false, onType: @escaping () -> Void = {}) {
        self.session = session; self.model = model; self.draft = draft; self.maximumHeight = maximumHeight; _expanded = expanded
        _conversationShown = conversationShown; self.screenHeight = screenHeight; self.title = title
        self.offersConversationScreen = offersConversationScreen; self.onType = onType
        let sameContext = model.map { session.voiceThreadID == $0.threadID } ?? (session.newThreadUsesVoice && session.voiceThreadID == nil)
        let device = (sameContext ? session.conversationAudio as? ConversationDevice : nil) ?? ConversationDevice()
        device.configureReplySpeech(service: session.replySpeechService)
        // Read the thread at call time: a new-thread voice session gets its ID later.
        let hasPendingApproval: @MainActor () -> Bool = { [weak session, weak model] in
            guard let session else { return false }
            let threadID = model?.threadID ?? session.voiceThreadID
            return session.approvals.pending.contains(where: { $0.approval.threadId == threadID })
        }
        device.hasPendingApproval = hasPendingApproval
        let existingVoice = sameContext ? session.conversationVoice : nil
        #if DEBUG
        let voice = existingVoice ?? UITestLaunch.voiceLayoutFixture() ?? VoiceConversation(audio: device, hasPendingApproval: hasPendingApproval)
        #else
        let voice = existingVoice ?? VoiceConversation(audio: device, hasPendingApproval: hasPendingApproval)
        #endif
        _binding = State(initialValue: VoiceControlBinding(audio: device, voice: voice)); _device = State(initialValue: device)
        _selected = State(initialValue: device.selected)
    }
    var body: some View {
        // Keep lifecycle observation mounted even when the panel has no visible content.
        // A retained destination must be able to adopt a newly handed-off session.
        VStack(spacing: 0) { observedPanel }
            .onChange(of: phase, scenePhaseChanged)
            .onChange(of: PrivacyLock.shared.locked, privacyChanged)
            .onAppear(perform: appeared)
            .onDisappear(perform: disappeared)
            #if os(iOS)
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification).receive(on: RunLoop.main), perform: interrupted)
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification).receive(on: RunLoop.main), perform: routeChanged)
            #else
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification), perform: systemWillSleep)
            #endif
    }
    private var observedPanel: some View {
        panel
            .sheet(isPresented: $showingVoiceSettings, onDismiss: device.stopPreview) {
                ConversationVoiceSettings(device: device)
            }
            .onChange(of: model?.threadID, ownerChanged)
            .onChange(of: session.voiceThreadID, ownerChanged)
            .onChange(of: session.conversationVoice.map { ObjectIdentifier($0) }, ownerChanged)
            .onChange(of: model?.completedVoiceTurnID, consume)
            .onChange(of: model?.timeline, consume)
            .onChange(of: model?.isRunning, consume)
            .onChange(of: voice.state, voiceStateChanged)
            .onChange(of: expanded, voicePanelOpened)
            .onChange(of: currentDraft, draftChanged)
            .onChange(of: session.pendingVoiceActivationID, consumeShortcutActivation)
            .onChange(of: device.turnPreferences.mode, endpointPreferencesChanged)
            .onChange(of: device.turnPreferences.pauseSeconds, endpointPreferencesChanged)
            .onChange(of: device.turnPreferences.countdownBeforeSending, endpointPreferencesChanged)
            .onChange(of: device.turnPreferences.acousticInterruption, endpointPreferencesChanged)
            .onChange(of: device.turnPreferences.narratesWork, endpointPreferencesChanged)
            .onChange(of: device.turnPreferences.conversationView, endpointPreferencesChanged)
            .onChange(of: device.turnPreferences.talkWhileSpeaking, endpointPreferencesChanged)
            .onChange(of: conversationShown, reconcileConversationShown)
    }
    private var currentDraft: String { model?.draft ?? draft?.wrappedValue ?? "" }
    private func voicePanelOpened() {
        if expanded && voice.state == .off { start() }
    }
    private func voiceStateChanged() {
        // No touches in a hands-free conversation: keep the device from auto-locking (and so ending voice) mid-reply.
        VoiceScreenAwake.shared.update(awakeHolder, state: voice.state)
        updateRemoteControls()
        if voice.state == .off {
            leaveBackground()
            // A session that continued behind the lock has ended: nothing may start again until he unlocks.
            if PrivacyLock.shared.locked, !startTracker.isPending { voice.setPrivacyLocked(true) }
        } else {
            updateKeepAlive()
        }
        if voice.state != .off { expanded = true; showingVoiceSettings = false; device.stopPreview() }
        // The session ended. (A start passes through off on its way to listening; it keeps the screen.)
        if Self.closesConversationScreen(state: voice.state, startPending: startTracker.isPending) { conversationShown = false }
        consume()
    }
    /// The screen is drawn only for a session in conversation view. A session that began on the panel stays on it,
    /// so the thread never hides its transcript and composer behind a panel.
    private func reconcileConversationShown() {
        let elsewhere = session.conversationVoice === voice && !session.ownsVoice(voice, threadID: model?.threadID)
        if conversationShown, !Self.keepsConversationShown(shown: conversationShown, sessionInConversationView: voice.conversationView,
                                                            state: voice.state, ownedElsewhere: elsewhere) {
            conversationShown = false
        }
    }
    private func draftChanged() {
        if currentDraft != voice.continuingDraft, voice.state == .listening || voice.state == .preparing { pause() }
    }
    private func scenePhaseChanged() {
        guard phase != .active else {
            if !PrivacyLock.shared.locked { leaveBackground() }
            consumeShortcutActivation()
            return
        }
        switch VoiceBackground.sceneLeft(keepsInBackground: keepsInBackground, sessionActive: voice.isSessionActive) {
        case .keepRunning:
            // A session he started keeps going. Nothing new can start from here (`start` needs an active scene).
            guard controlsCurrentVoice else { VoiceDiagnostics.record(.staleCallback); return }
            VoiceDiagnostics.record(.backgroundContinued)
            enterBackground()
        case .end, .nothing: cancel()
        }
    }
    private func privacyChanged() {
        guard controlsCurrentVoice else { VoiceDiagnostics.record(.staleCallback); return }
        let locked = PrivacyLock.shared.locked
        let blocks = VoiceBackground.privacyBlocksVoice(locked: locked, keepsInBackground: keepsInBackground, sessionActive: voice.isSessionActive)
        voice.setPrivacyLocked(blocks)
        if blocks { cancel() }
        else if locked { enterBackground() } // the lock still covers every scene: no transcript, caption or approval shows
        else {
            if phase == .active { leaveBackground() }
            consumeShortcutActivation()
        }
    }

    // MARK: Background voice

    private var keepsInBackground: Bool { device.turnPreferences.keepsVoiceInBackground }
    private var foregroundUnlocked: Bool { phase == .active && !PrivacyLock.shared.locked }
    /// A session he started continues in the background or behind the lock.
    private var continuesInBackground: Bool {
        VoiceBackground.continues(keepsInBackground: keepsInBackground, sessionActive: voice.isSessionActive)
    }
    /// Voice may act now: an active unlocked scene, or a session that continues.
    private var mayAct: Bool { mounted && (foregroundUnlocked || continuesInBackground) }
    private func enterBackground() {
        guard voice.isSessionActive else { return }
        if idleWatch == nil { idleWatch = VoiceIdleWatch(now: ProcessInfo.processInfo.systemUptime); lastHypothesis = device.hypothesis }
        if idleTask == nil {
            idleTask = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(15))
                    if Task.isCancelled { return }
                    checkIdle()
                }
            }
        }
        if !observation.isRunning {
            // Views may not update while the app is in the background: drive the reply from the model itself.
            observation.start(read: { [weak model] in
                _ = model?.timeline; _ = model?.isRunning; _ = model?.completedVoiceTurnID
                _ = voice.state; _ = voice.isMicrophoneMuted
            }, changed: { voiceStateChanged() })
        }
        updateKeepAlive()
    }
    private func leaveBackground() {
        idleTask?.cancel(); idleTask = nil; idleWatch = nil
        observation.stop()
        VoiceBackgroundKeepAlive.shared.set(false)
    }
    /// Ends a background session after `VoiceBackground.idleLimitSeconds` with no speech from him and nothing playing,
    /// so a microphone is never left open indefinitely.
    private func checkIdle() {
        guard var watch = idleWatch else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if device.hypothesis != lastHypothesis { lastHypothesis = device.hypothesis; watch.noteActivity(at: now) }
        let expired = watch.expired(now: now, state: voice.state, heardAt: voice.lastHeardSpeechAt)
        idleWatch = watch
        guard expired else { return }
        VoiceDiagnostics.record(.backgroundIdleEnded)
        VoiceSessionEndedNotice.post()
        cancel(); leaveBackground()
    }
    private func updateKeepAlive() {
        VoiceBackgroundKeepAlive.shared.set(VoiceBackgroundKeepAlive.needed(
            continuing: continuesInBackground, inForeground: phase == .active, state: voice.state, holdsAudio: device.holdsMicrophone))
    }
    private func updateRemoteControls() {
        guard controlsCurrentVoice else { return }
        if voice.state == .off { VoiceRemoteControls.shared.release(awakeHolder); return }
        VoiceRemoteControls.shared.update(owner: awakeHolder, state: voice.state, muted: voice.isMicrophoneMuted, handlers: .init(
            pause: { VoiceDiagnostics.record(.remoteCommand); pause() },
            resume: { VoiceDiagnostics.record(.remoteCommand); start() },
            end: { VoiceDiagnostics.record(.remoteCommand); cancel() }))
    }
    /// The output route changed during a session: listening over Omni follows it now.
    private func reevaluateRoute() {
        guard voice.isSessionActive, controlsCurrentVoice else { return }
        let prefs = device.turnPreferences
        let listens = Self.effectiveAcousticInterruption(acoustic: prefs.acousticInterruption, conversationView: prefs.conversationView, talkWhileSpeaking: prefs.talkWhileSpeaking)
        let blocked = Self.talkOverBlocked(listens: listens, route: outputRoute())
        guard blocked != routeVerdict else { return }
        routeVerdict = blocked
        VoiceDiagnostics.record(.routeChangedMidSession)
        voice.updateTalkOverRoute(unavailable: blocked)
    }
    #if os(iOS)
    /// A call, Siri or another app took audio. Off: voice ends, as before. On: it pauses (the microphone is released),
    /// and listening starts again by itself only after a call the system says to resume from, if he was listening.
    private func interrupted(_ notification: Notification) {
        guard keepsInBackground, let info = notification.userInfo, let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { cancel(); return }
        switch type {
        case .began:
            switch interruptions.began(state: voice.state, keepsInBackground: keepsInBackground) {
            case .pause: VoiceDiagnostics.record(.audioInterruptionPaused); pause()
            case .end: cancel()
            case .nothing: break
            }
        case .ended:
            let options = AVAudioSession.InterruptionOptions(rawValue: info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            if interruptions.ended(shouldResume: options.contains(.shouldResume), state: voice.state) {
                VoiceDiagnostics.record(.audioInterruptionResumed); start()
            }
        @unknown default: cancel()
        }
    }
    /// Headphones or AirPods removed: pause rather than carry on through the loudspeaker. Any change re-judges
    /// whether listening over Omni is safe on the new route.
    private func routeChanged(_ notification: Notification) {
        guard voice.isSessionActive, controlsCurrentVoice else { return }
        let reason = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
        if keepsInBackground, reason == .oldDeviceUnavailable, voice.state != .paused {
            VoiceDiagnostics.record(.routeLostPaused); pause()
        }
        reevaluateRoute()
    }
    #else
    /// The Mac is going to sleep: the system takes the microphone, so the session ends. (A locked screen alone does not.)
    private func systemWillSleep(_ notification: Notification) {
        guard voice.isSessionActive, controlsCurrentVoice else { return }
        VoiceDiagnostics.record(.systemSleepEnded)
        cancel()
    }
    #endif
    // MARK: Conversation view

    /// The screen replaces the panel only when the session is in conversation view and the thread shows it.
    nonisolated static func showsConversationScreen(enabled: Bool, shown: Bool) -> Bool { enabled && shown }
    /// Starting (Resume, Interrupt and speak) stops a running turn only on the panel. Conversation view holds the words.
    nonisolated static func stopsRunningTurnOnStart(conversationView: Bool) -> Bool { !conversationView }
    /// "Talk while Omni speaks" listens through the same acoustic interruption as "Interrupt by speaking".
    nonisolated static func effectiveAcousticInterruption(acoustic: Bool, conversationView: Bool, talkWhileSpeaking: Bool) -> Bool {
        acoustic || (conversationView && talkWhileSpeaking)
    }
    /// In conversation view a turn may finish while Omni works: the words are held until the turn ends.
    nonisolated static func finishesWhileRunning(conversationView: Bool) -> Bool { conversationView }
    /// Whether a voice state change closes the screen: the session ended. `start()` passes through off on its way to
    /// listening (Resume, unmute) with its start already pending, and keeps the screen.
    nonisolated static func closesConversationScreen(state: VoiceConversation.State, startPending: Bool) -> Bool {
        state == .off && !startPending
    }
    /// Whether the screen stays shown. Only a session in conversation view draws it (one begun on the panel stays on
    /// the panel, even if the setting was turned on elsewhere meanwhile), and only while the voice is this thread's.
    nonisolated static func keepsConversationShown(shown: Bool, sessionInConversationView: Bool, state: VoiceConversation.State,
                                                   ownedElsewhere: Bool) -> Bool {
        shown && !ownedElsewhere && (sessionInConversationView || state == .off)
    }
    /// What on the thread needs the owner while the screen hides it (banners and approval cards live in the thread).
    nonisolated static func attention(pendingApproval: Bool, sendFailed: Bool, streamProblem: Bool) -> String? {
        if pendingApproval { return "Omni needs your approval. Review it in the thread." }
        if sendFailed { return "Your message wasn't sent. Review it in the thread." }
        if streamProblem { return "Connection problem. Review it in the thread." }
        return nil
    }
    /// Why the screen's Resume cannot start, in the panel's own words, so the orb never does nothing silently.
    nonisolated static func resumeBlockedReason(unavailable: Bool, sending: Bool, pendingText: Bool, draftWaiting: Bool) -> String? {
        if unavailable { return "This conversation is unavailable." }
        if sending { return "Sending your message…" }
        if pendingText { return "Review the unsent message in the thread." }
        if draftWaiting { return "There's a typed draft. Tap the keyboard to send or clear it, then resume." }
        return nil
    }
    /// The panel's interruption notice. In a conversation-view session the device's notice names no control, so the
    /// panel names its own. With the setting off the notice is shown as it comes.
    nonisolated static func panelInterruptionNotice(_ notice: String, conversationView: Bool) -> String {
        conversationView ? notice + " Tap Interrupt and speak to cut in." : notice
    }
    /// The panel's copy while Omni responds. With the live mic on the mic is listening, so it reads the screen's hint.
    nonisolated static func answeringStatus(liveMicrophone: Bool) -> String {
        liveMicrophone ? ConversationScreenContent.liveMicrophoneHint : "Mic off while Omni responds."
    }

    @ViewBuilder private var conversationScreen: some View {
        // The caption follows the audio, so it is re-read ten times a second while Omni works or speaks.
        if voice.state == .answering || voice.state == .speaking {
            TimelineView(.periodic(from: .now, by: 0.1)) { _ in screen }
        } else {
            screen
        }
    }
    private var screen: some View {
        ConversationScreen(content: screenContent, actions: screenActions,
                           attention: Self.attention(pendingApproval: hasPendingApproval, sendFailed: sendFailed,
                                                     streamProblem: model?.streamProblem != nil))
        .frame(height: screenHeight)
    }
    /// Reads the caption (`captionSnapshot()` keeps a monotonic high-water mark, so reading it again is harmless).
    private var screenContent: ConversationScreenContent {
        var inputs = ConversationScreenContent.Inputs(voice: voice, hypothesis: device.hypothesis, caption: device.captionSnapshot(),
                                                      timeline: model?.timeline ?? [], title: title)
        if (voice.state == .off || voice.state == .paused) && !startTracker.isPending && !canSpeak, inputs.problem == nil,
           let reason = Self.resumeBlockedReason(unavailable: model?.isUnavailable == true,
                                                 sending: model?.sendState == .sending || session.threads.isCreating,
                                                 pendingText: !running && model?.pendingText != nil,
                                                 draftWaiting: !voice.canStart(withDraft: currentDraft) && voice.canStart(withDraft: "")) {
            inputs.problem = reason
        }
        return ConversationScreenContent(inputs)
    }
    private var hasPendingApproval: Bool {
        session.approvals.pending.contains(where: { $0.approval.threadId == model?.threadID })
    }
    private var sendFailed: Bool {
        if case .failed = model?.sendState { return true }
        return false
    }
    private var screenActions: ConversationScreenActions {
        ConversationScreenActions(
            back: { conversationShown = false },
            orb: {
                // Rebuilt at the tap, so the action matches what the orb shows now.
                switch screenContent.orb {
                case .send: finish()
                case .cutIn: action = Task { await voice.cutIn() }
                case .resume: start()
                case .none: break
                }
            },
            mute: { toggleMicrophoneMute() },
            type: { pause(); conversationShown = false; onType() },
            end: { cancel(); expanded = false; conversationShown = false })
    }

    private var panel: some View {
        Group {
            if (expanded || voice.state != .off) && (session.conversationVoice !== voice || session.ownsVoice(voice, threadID: model?.threadID)) {
                if Self.showsConversationScreen(enabled: voice.conversationView, shown: conversationShown) {
                    conversationScreen
                } else {
                    voicePanel
                }
            }
        }
    }
    private var voicePanel: some View {
        ScrollView(.vertical) {
            panelContent.fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { panelContentHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.never)
        .scrollDisabled(panelContentHeight <= maximumHeight)
        .frame(height: min(maximumHeight, panelContentHeight))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: panelContentHeight)
        .frame(maxWidth: 440)
        .modifier(VoicePanelMaterial(solid: reduceTransparency))
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("voice.panel")
    }
    private var panelContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "waveform").font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Color.omniAccent).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(stateTitle).font(.subheadline.weight(.semibold))
                        .accessibilityIdentifier("voice.state")
                    Text(status).font(.caption).foregroundStyle(Color.quietText)
                        .accessibilityIdentifier("voice.status")
                }.fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                Menu {
                    Picker("Speech recognition", selection: $selected) {
                        ForEach(ConversationDevice.Engine.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Button("Voice settings", systemImage: "speaker.wave.2") { showingVoiceSettings = true }
                } label: { Image(systemName: "slider.horizontal.3").frame(width: headerControlSize, height: headerControlSize) }
                .modifier(VoiceHeaderButtonStyle(solid: reduceTransparency))
                .accessibilityLabel("Voice options").disabled(voice.state != .off && voice.state != .paused)
                Button { cancel(); expanded = false } label: {
                    Image(systemName: "xmark").frame(width: headerControlSize, height: headerControlSize)
                }
                .modifier(VoiceHeaderButtonStyle(solid: reduceTransparency))
                .accessibilityLabel(voice.isSessionActive ? "End voice session" : "Close Voice")
                .accessibilityIdentifier(voice.isSessionActive ? "voice.end" : "voice.close")
                .accessibilityHint("Ends microphone capture and narration. Omni’s task continues in chat.")
            }
            if offersConversationScreen && voice.conversationView && voice.isSessionActive && !conversationShown {
                Button("Open conversation view", systemImage: "rectangle.portrait.and.arrow.forward") { conversationShown = true }
                    .font(.callout)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("voice.openConversation")
            }
            if let problem = voice.problem {
                Text(problem).font(.caption).foregroundStyle(Color.failureText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("voice.problem")
            }
            if let notice = voice.captureNotice {
                Text(notice).font(.caption).foregroundStyle(Color.quietText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("voice.captureNotice")
            }
            if let notice = device.replySpeechNotice {
                Text(notice).font(.caption).foregroundStyle(Color.quietText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("voice.replySpeechNotice")
            }
            if let notice = voice.activityNotice {
                Text(notice).font(.caption).foregroundStyle(Color.quietText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let notice = voice.interruptionNotice {
                Text(Self.panelInterruptionNotice(notice, conversationView: voice.conversationView)).font(.caption).foregroundStyle(Color.quietText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            controls.fixedSize(horizontal: false, vertical: true)
            if (voice.state == .paused && !voice.transcript.isEmpty) || (voice.state == .transcribing && !device.hypothesis.isEmpty) {
                DisclosureGroup("Transcript", isExpanded: $showingTranscript) {
                    Text(voice.state == .transcribing ? device.hypothesis : voice.transcript)
                        .font(.callout).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }.font(.caption)
            }
        }
        .padding(.horizontal, panelHorizontalPadding).padding(.vertical, panelVerticalPadding)
    }
    // macOS button styles already provide their own insets; keep the label compact.
    private var headerControlSize: CGFloat {
        #if os(macOS)
        32
        #else
        44
        #endif
    }
    private var actionLabelHeight: CGFloat {
        #if os(macOS)
        24
        #else
        32
        #endif
    }
    private var panelHorizontalPadding: CGFloat {
        #if os(macOS)
        16
        #else
        12
        #endif
    }
    private var panelVerticalPadding: CGFloat {
        #if os(macOS)
        14
        #else
        10
        #endif
    }
    private func appeared() {
        mounted = true
        reconcileOwner()
        device.configureReplySpeech(service: session.replySpeechService)
        installAutomaticListeningGuard()
        endpointPreferencesChanged()
        voice.setPrivacyLocked(VoiceBackground.privacyBlocksVoice(locked: PrivacyLock.shared.locked, keepsInBackground: keepsInBackground, sessionActive: voice.isSessionActive))
        #if os(macOS)
        outputObserver.start { reevaluateRoute() }
        #endif
        consume(); consumeShortcutActivation()
        VoiceScreenAwake.shared.update(awakeHolder, state: voice.state)
        voicePanelOpened()
        #if DEBUG
        if model != nil { Task { await UITestLaunch.prepareVoiceLayoutFixture(voice) } }
        #endif
    }
    private func disappeared() {
        mounted = false
        VoiceScreenAwake.shared.release(awakeHolder)
        VoiceRemoteControls.shared.release(awakeHolder)
        leaveBackground()
        #if os(macOS)
        outputObserver.stop()
        #endif
        // The first send retains the session while its new thread mounts.
        if isHandingOffToCreatedThread {
            return
        }
        cancel()
    }
    private var isHandingOffToCreatedThread: Bool {
        guard model == nil, let threadID = session.voiceThreadID else { return false }
        return session.destination == .thread(threadID)
    }

    private var running: Bool { model?.isRunning ?? false }
    private var stateTitle: String {
        if voice.isMicrophoneMuted && voice.state == .paused { return "Microphone muted" }
        return switch voice.state {
        case .off: voice.endpointMode == .thinkAloud ? "Ready to think aloud" : "Ready to talk"
        case .paused: "Session paused"
        case .speaking: "Omni is speaking"
        case .preparing: "Preparing voice"
        case .listening: "Listening"
        case .transcribing: voice.isSubmitting ? "Sending your turn" : "Transcribing"
        case .answering: "Omni is responding"
        }
    }
    private var status: String {
        if voice.isMicrophoneMuted {
            return "Mic input muted · unmute to speak. Replies can still play."
        }
        return switch voice.state {
        case .off: voice.endpointMode == .thinkAloud ? "Think aloud · manual send" : "Automatic · \(Int(voice.endpointPause))s pause"
        case .paused:
            if !currentDraft.isEmpty { "Resume to keep adding to your unsent draft." }
            else if session.approvals.pending.contains(where: { $0.approval.threadId == model?.threadID }) { "Review the approval in chat." }
            else if model?.isUnavailable == true { "This conversation is unavailable." }
            else if model?.pendingText != nil { "Review the unsent message in chat." }
            else if model?.sendState == .sending || session.threads.isCreating { "Sending your message…" }
            else if model?.streamProblem != nil { "Check the connection issue in chat." }
            else if model?.turnEnded != nil { "Review the interrupted turn in chat." }
            else if running { "Mic off · Omni’s task continues." }
            else { "Mic off · resume when ready." }
        case .speaking: voice.acousticInterruptionEnabled && voice.interruptionNotice == nil ? "Speak to interrupt · reply playing" : "Mic off · reply playing"
        case .preparing: "Preparing speech on this device…"
        case .listening:
            if running { "Listening · Omni’s task is still running." }
            else if let countdown = voice.endpointCountdown { "Sending in \(countdown)…" }
            else if voice.activityNotice != nil || voice.endpointMode == .thinkAloud { "Send when you’re ready." }
            else { "Automatic · \(Int(voice.endpointPause))s pause" }
        case .transcribing: voice.isSubmitting ? (model == nil ? "Creating your conversation…" : "Sending your message…") : "Recognizing your words…"
        case .answering: Self.answeringStatus(liveMicrophone: voice.liveMicrophone)
        }
    }
    @ViewBuilder private var controls: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 10))
        layout {
            if voice.state == .listening {
                Button { finish() } label: {
                    Label("Send turn", systemImage: "arrow.up").frame(maxWidth: .infinity, minHeight: actionLabelHeight)
                }
                .modifier(VoiceActionButtonStyle(prominent: true, solid: reduceTransparency))
                .disabled(running)
                .accessibilityIdentifier("voice.send")
                .accessibilityHint("Silence never sends in Think aloud. Long recordings are kept as an unsent draft if recording reaches its limit.")
            } else if voice.state == .preparing || voice.state == .transcribing {
                ProgressView().frame(maxWidth: .infinity, minHeight: 44).accessibilityLabel(stateTitle)
            } else {
                Button { start() } label: {
                    Label(voice.state == .paused ? "Resume" : voice.isSessionActive ? "Interrupt and speak" : "Start session", systemImage: "mic.fill")
                        .frame(minHeight: actionLabelHeight)
                        #if os(macOS)
                        .frame(maxWidth: .infinity)
                        #endif
                }
                .modifier(VoiceActionButtonStyle(prominent: false, solid: reduceTransparency)).disabled(!canSpeak)
                .accessibilityIdentifier("voice.start")
            }
            if voice.isSessionActive {
                Button { toggleMicrophoneMute() } label: {
                    Image(systemName: voice.isMicrophoneMuted ? "mic.slash.fill" : "mic.fill").frame(minWidth: actionLabelHeight, minHeight: actionLabelHeight)
                }
                .modifier(VoiceActionButtonStyle(prominent: false, solid: reduceTransparency))
                .disabled(voice.state == .preparing || voice.state == .transcribing)
                .accessibilityLabel(voice.isMicrophoneMuted ? "Unmute microphone" : "Mute microphone")
                .accessibilityValue(voice.isMicrophoneMuted ? "Muted" : "Unmuted")
                .accessibilityHint("Stops microphone input and speech interruption while replies continue. Captured words stay as an unsent draft. The audio engine may remain active for echo cancellation.")
                .accessibilityIdentifier("voice.mute")
            }
            if voice.endpointCountdown != nil {
                Button("Keep listening") { voice.keepListening() }
                    .frame(minHeight: 44)
                    .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: true)
                    .accessibilityIdentifier("voice.keepListening")
            } else if voice.isSessionActive && voice.state != .paused {
                Button { pause() } label: {
                    Image(systemName: "pause.fill").frame(minWidth: actionLabelHeight, minHeight: actionLabelHeight)
                }
                    .modifier(VoiceActionButtonStyle(prominent: false, solid: reduceTransparency))
                    .accessibilityLabel("Pause voice session")
                    .accessibilityIdentifier("voice.pause")
                    .accessibilityHint(voice.state == .listening ? "Keeps your words as an unsent draft" : "Turns off the microphone and stops narration. Omni’s task continues in chat.")
            }
        }
        .font(.callout).controlSize(.regular).buttonBorderShape(.capsule)
        .frame(maxWidth: .infinity, minHeight: 44)
    }
    private func reconcileOwner() {
        if binding.reconcile(session: session, threadID: model?.threadID),
           let sharedDevice = session.conversationAudio as? ConversationDevice {
            device = sharedDevice; selected = sharedDevice.selected
            device.configureReplySpeech(service: session.replySpeechService)
        }
    }
    private func ownerChanged() {
        guard mounted else { return }
        reconcileOwner()
        reconcileConversationShown()
        // A session adopted while it is already speaking changes no state here: report it now.
        VoiceScreenAwake.shared.update(awakeHolder, state: voice.state)
        guard session.ownsVoice(voice, threadID: model?.threadID) else { return }
        installAutomaticListeningGuard()
        consume()
    }
    private func consume() {
        guard mounted, let model else { return }
        reconcileOwner()
        guard session.ownsVoice(voice, threadID: model.threadID) else { return }
        installAutomaticListeningGuard()
        binding.consume(session: session, model: model)
        // Words held during a running turn go out once it ends; the turn is never steered.
        if voice.heldUtterance != nil, !model.isRunning, heldTask == nil {
            heldTask = Task {
                await binding.releaseHeldUtterance(model: model)
                heldTask = nil
            }
        }
    }
    private func consumeShortcutActivation() {
        guard session.pendingVoiceActivationID != nil, model == nil, mounted, phase == .active, !PrivacyLock.shared.locked else { return }
        // Never overwrite or dispatch a typed draft, or retry automatically after a failure.
        guard canSpeak else { session.cancelPendingVoiceActivation(); return }
        if VoiceActivationCoordinator.shared.consume(session: session, sceneID: voiceSceneID, threadID: model?.threadID) { start() }
    }
    private var canSpeak: Bool {
        voice.canStart(withDraft: currentDraft) && model?.isUnavailable != true && model?.sendState != .sending &&
        (running || model?.pendingText == nil) && !session.threads.isCreating
    }
    private func start() {
        // A new session needs an active, unlocked scene. Resume (on screen, the lock screen, headphones, after a call)
        // may continue a session he started while the app is in the background or locked.
        let continuing = continuesInBackground
        guard !startTracker.isPending, canSpeak, mounted, foregroundUnlocked || continuing else { return }
        let continuingDraft = voice.state == .paused && voice.isSessionActive ? currentDraft : ""
        var stopsTurn = false
        guard let requestID = startTracker.begin(cancel: { cancel() }, claim: {
            // Off now, so the settings apply; conversation view decides whether a running turn is stopped.
            configureEndpoint()
            stopsTurn = Self.stopsRunningTurnOnStart(conversationView: voice.conversationView)
            _ = model?.takeCompletedVoiceTimeline()
            return session.claimVoice(audio: device, voice: voice, threadID: model?.threadID)
        }) else { return }
        let stopsRunningTurn = stopsTurn
        let lease = session.voiceLease
        installAutomaticListeningGuard()
        session.beginVoiceStart()
        action = Task {
            defer {
                startTracker.end(requestID)
                session.endVoiceStart(lease: lease)
            }
            // In conversation view a running turn keeps going: Resume listens, and the words are held until it ends.
            if stopsRunningTurn {
                if let model, model.isRunning { await model.stop() }
                for _ in 0..<40 where running {
                    if Task.isCancelled || !mounted || !(foregroundUnlocked || continuing) { return }
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
            guard !Task.isCancelled, mounted, foregroundUnlocked || continuing, !stopsRunningTurn || !running, lease == session.voiceLease, session.ownsVoice(voice, threadID: model?.threadID) else { return }
            device.selected = selected
            await voice.start(continuingDraft: continuingDraft)
        }
    }
    private func endpointPreferencesChanged() {
        guard voice.state == .off || voice.state == .paused else { return }
        configureEndpoint()
    }
    private func configureEndpoint() {
        let prefs = device.turnPreferences
        voice.configureEndpoint(mode: prefs.mode, pauseSeconds: prefs.pauseSeconds, countdown: prefs.countdownBeforeSending)
        voice.configureNarration(enabled: prefs.narratesWork)
        let listens = Self.effectiveAcousticInterruption(
            acoustic: prefs.acousticInterruption, conversationView: prefs.conversationView, talkWhileSpeaking: prefs.talkWhileSpeaking)
        // Listening while Omni speaks needs an output the system can echo-cancel. On one it cannot (AirPlay, a TV, a
        // car, an unknown device), this session does not listen over Omni at all and the screen says why. The stored
        // settings are unchanged; the next session reads the route again.
        let blocked = Self.talkOverBlocked(listens: listens, route: outputRoute())
        if blocked != nil { VoiceDiagnostics.record(.liveMicrophoneRouteBlocked) }
        routeVerdict = blocked
        voice.acousticInterruptionEnabled = listens && blocked == nil
        voice.configureConversation(view: prefs.conversationView, talkWhileSpeaking: prefs.talkWhileSpeaking, unavailable: blocked)
    }
    /// Why listening over Omni is not used this session, or nil. Only asked when the settings would listen.
    nonisolated static func talkOverBlocked(listens: Bool, route: VoiceOutputRoute) -> String? {
        listens ? VoiceOutputRoute.talkOverUnavailable(on: route) : nil
    }
    /// Where audio comes out now (tests replace it).
    var outputRoute: @MainActor () -> VoiceOutputRoute = { VoiceOutputRouteReader.current() }
    private func installAutomaticListeningGuard() {
        let lease = session.voiceLease
        voice.isTurnRunning = { [weak model] in model?.isRunning == true }
        voice.recordingLimitReached = {
            guard mayAct,
                  lease == session.voiceLease, session.ownsVoice(voice, threadID: model?.threadID),
                  voice.state == .listening else { return }
            finish(submit: false)
        }
        voice.saveRecoveredDraft = { _ in
            guard mayAct,
                  lease == session.voiceLease, session.ownsVoice(voice, threadID: model?.threadID),
                  voice.state == .transcribing else { return }
            let preserved = voice.draftAfterCapture(preserving: currentDraft)
            if let model { model.draft = preserved } else { draft?.wrappedValue = preserved }
        }
        voice.saveHeldDraft = { words in
            guard mayAct,
                  lease == session.voiceLease, session.ownsVoice(voice, threadID: model?.threadID) else { return }
            let joined = currentDraft.isEmpty ? words : currentDraft + " " + words
            if let model { model.draft = joined } else { draft?.wrappedValue = joined }
        }
        voice.automaticFinish = {
            guard mayAct,
                  lease == session.voiceLease, session.ownsVoice(voice, threadID: model?.threadID),
                  voice.state == .listening, currentDraft == voice.continuingDraft else { return }
            guard !running || Self.finishesWhileRunning(conversationView: voice.conversationView) else { voice.keepListening(); return }
            finish()
        }
        voice.canAutomaticallyListen = {
            mayAct && !running &&
            lease == session.voiceLease && session.ownsVoice(voice, threadID: model?.threadID) &&
            model?.isUnavailable != true && model?.sendState != .sending && model?.pendingText == nil &&
            model?.turnEnded == nil && model?.streamProblem == nil &&
            !session.approvals.pending.contains(where: { $0.approval.threadId == model?.threadID }) &&
            (model?.draft ?? draft?.wrappedValue ?? "").isEmpty && !session.threads.isCreating
        }
    }
    private func toggleMicrophoneMute() {
        let muted = !voice.isMicrophoneMuted
        voice.setMicrophoneMuted(muted)
        if muted && voice.state == .listening {
            finish(submit: false, draftReason: .microphoneMute)
        } else if !muted && voice.state == .paused {
            start()
        }
    }
    private func pause() {
        VoiceDiagnostics.record(.pauseRequested)
        if voice.state == .listening {
            finish(submit: false, draftReason: .pause)
            return
        }
        action?.cancel(); action = nil
        device.stopPreview(); voice.pause()
    }
    private var controlsCurrentVoice: Bool {
        session.conversationVoice !== voice || session.ownsVoice(voice, threadID: model?.threadID)
    }
    private func cancel() {
        // The departed new-thread view can still receive scene and privacy callbacks.
        // Its finish task belongs to the transferred session until the send returns.
        guard controlsCurrentVoice else { VoiceDiagnostics.record(.staleCallback); return }
        if model == nil { session.cancelPendingVoiceActivation() }
        showingVoiceSettings = false; device.stopPreview()
        action?.cancel(); action = nil; startTracker.cancel()
        heldTask?.cancel(); heldTask = nil
        if session.conversationVoice !== voice { voice.cancel() }
        else { session.cancelVoice(voice, threadID: model?.threadID) }
    }
    private func finish(submit: Bool = true, draftReason: VoiceConversation.DraftReason = .recordingLimit) {
        let lease = session.voiceLease
        action = Task {
            await voice.finish(submit: submit, draftReason: draftReason) { _ in
                guard !Task.isCancelled, lease == session.voiceLease, mayAct, (!submit || !running), (!submit || currentDraft == voice.continuingDraft) else { return false }
                let preserved = voice.draftAfterCapture(preserving: currentDraft)
                if let model { model.draft = preserved } else { draft?.wrappedValue = preserved }
                if !submit { return true }
                if let model { return await model.send(spoken: voice.narratesWork) }
                let sent = await session.startVoiceThread(prompt: preserved, voice: voice, spoken: voice.narratesWork)
                if sent { draft?.wrappedValue = "" }
                return sent
            }
            consume()
        }
    }
}

/// Glass is confined to this floating control layer. Accessibility can request an opaque surface.
private struct VoicePanelMaterial: ViewModifier {
    let solid: Bool
    func body(content: Content) -> some View {
        if solid {
            content.background(.background, in: RoundedRectangle(cornerRadius: 24))
                .overlay(RoundedRectangle(cornerRadius: 24).stroke(.primary.opacity(0.15)))
        } else {
            content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24))
        }
    }
}

/// Use native Liquid Glass for the desktop's floating controls, with opaque accessibility fallbacks.
private struct VoiceHeaderButtonStyle: ViewModifier {
    let solid: Bool
    func body(content: Content) -> some View {
        #if os(macOS)
        if solid {
            content.buttonStyle(.plain).menuStyle(.borderlessButton).menuIndicator(.hidden)
                .background(.background, in: Circle())
                .overlay(Circle().stroke(.primary.opacity(0.15)))
        } else {
            content.buttonStyle(.plain).menuStyle(.borderlessButton).menuIndicator(.hidden)
                .frame(width: 32, height: 32)
                .background {
                    Circle().fill(.clear).glassEffect(.regular.interactive(), in: Circle())
                }
        }
        #else
        content
        #endif
    }
}

private struct VoiceActionButtonStyle: ViewModifier {
    let prominent: Bool
    let solid: Bool
    func body(content: Content) -> some View {
        #if os(macOS)
        if solid {
            if prominent { content.prominentButton() }
            else { content.buttonStyle(.bordered) }
        } else {
            if prominent { content.buttonStyle(.glassProminent) }
            else { content.buttonStyle(.glass) }
        }
        #else
        if prominent { content.prominentButton() }
        else { content.buttonStyle(.bordered) }
        #endif
    }
}

/// The voice start in progress, if any (`ConversationVoiceControl.start()`).
@MainActor @Observable final class VoiceStartTracker {
    private(set) var requestID: UUID?
    var isPending: Bool { requestID != nil }
    private var beginning = false
    /// Starts a request, or returns nil while one is pending. The request exists before `cancel` runs and survives
    /// it, so the `.off` a Resume passes through never closes the screen, in whatever order SwiftUI delivers the
    /// change. A start that cannot claim the voice ends its request, so it never blocks the next start.
    func begin(cancel: () -> Void, claim: () -> Bool) -> UUID? {
        guard requestID == nil else { return nil }
        let request = UUID(); requestID = request
        beginning = true; cancel(); beginning = false
        guard claim() else { end(request); return nil }
        return request
    }
    /// `cancel()`: ends any start except the one `begin` is running.
    func cancel() { if !beginning { requestID = nil } }
    func end(_ request: UUID) { if requestID == request { requestID = nil } }
}
