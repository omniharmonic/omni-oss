import OmniClient
import OmniCore
import SwiftUI

/// Swappable reply speech providers; recognition stays independent.
struct ConversationVoiceSettings: View {
    let device: ConversationDevice
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var voices: [SpeechVoice] = []
    @State private var recognitionVocabulary = ""
    @State private var copiedDiagnostics = false
    private var preferences: SpeechPreferences { device.speechPreferences }
    private var chosen: SpeechVoice? { AppleVoiceCatalog.resolve(preferences, voices: voices) }
    private var languages: [String] {
        Array(Set(voices.map(\.language) + [preferences.language])).sorted { languageName($0) < languageName($1) }
    }
    private var available: [SpeechVoice] {
        voices.filter { $0.language == preferences.language }.sorted {
            if $0.quality != $1.quality { return $0.quality > $1.quality }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if device.replyProvidersLoading && device.replyProviders.isEmpty {
                        ProgressView("Checking your server's voices…")
                    } else if device.replyProviders.isEmpty {
                        Text("Your server offers no voices right now. Replies use the Apple voice on this device.").foregroundStyle(.secondary)
                    }
                    // One row per voice of every engine the server declares. An engine that is not
                    // working is listed with the reason and cannot be chosen.
                    ForEach(device.replyProviders) { engine in
                        let usable = Self.isUsable(engine)
                        ForEach(engine.voices) { voice in
                            let key = "\(engine.id)/\(voice.id)"
                            let selected = device.omniVoice?.engineID == engine.id && device.omniVoice?.voiceID == voice.id
                            HStack {
                                Button {
                                    device.stopPreview()
                                    Task { await device.setOmniVoice(engineID: engine.id, voiceID: voice.id) }
                                } label: {
                                    HStack {
                                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(Self.voiceTitle(engine: engine, voice: voice))
                                            Text(usable ? "Made on \(OmniVoiceChain.locationText(engine))" : OmniVoiceChain.reasonText(engine))
                                                .font(.caption).foregroundStyle(.secondary)
                                        }
                                        Spacer(minLength: 0)
                                    }.contentShape(Rectangle())
                                }
                                .buttonStyle(.pressable)
                                .disabled(!usable || device.omniVoiceSaving || device.omniVoice == nil)
                                .accessibilityIdentifier("voice.engine.\(key)")
                                .accessibilityAddTraits(selected ? .isSelected : [])
                                Button(device.previewingVoice == key ? "Stop" : "Preview", systemImage: device.previewingVoice == key ? "stop.fill" : "play.fill") {
                                    if device.previewingVoice == key { device.stopPreview() } else { device.previewVoice(engineID: engine.id, voiceID: voice.id) }
                                }
                                .labelStyle(.iconOnly).buttonStyle(.borderless)
                                .disabled(!usable)
                                .accessibilityLabel(device.previewingVoice == key ? "Stop preview" : "Preview \(voice.name)")
                                .accessibilityIdentifier("voice.preview.\(key)")
                            }
                            .opacity(usable ? 1 : 0.55)
                        }
                    }
                    if !device.replyProviders.isEmpty {
                        if device.omniVoice == nil {
                            Text("Your server needs an update before the Omni voice can be changed here.").foregroundStyle(.secondary)
                        } else if device.omniVoice?.chosen == true {
                            Button("Use your server's default") { device.stopPreview(); Task { await device.setOmniVoice(engineID: nil, voiceID: nil) } }
                                .disabled(device.omniVoiceSaving)
                        }
                        Button("Check voices again") { Task { await device.refreshReplyProviders() } }
                            .disabled(device.replyProvidersLoading)
                    }
                    if let error = device.omniVoiceError { Text(error).foregroundStyle(Color.failureText) }
                    if let notice = device.replySpeechNotice { Text(notice).foregroundStyle(.secondary) }
                } header: { Text("Omni voice is powered by") } footer: {
                    Text("One choice for all your devices, kept on your server. Every voice here is made on your own machines: spoken reply text goes to your paired server (and from there to your Mac Studio for a Studio voice), never to a cloud service. Microphone audio stays on this device.\n\n\(Self.chainText(device.replyProviders, setting: device.omniVoice, appleOnly: device.replyPreferences.appleOnly))")
                }
                Section {
                    Toggle("Use only this device's Apple voice", isOn: Binding(get: { device.replyPreferences.appleOnly }, set: {
                        device.stopPreview(); device.replyPreferences.appleOnly = $0
                    }))
                    if !device.replyPreferences.appleOnly, Self.offersStreaming(device.voiceChain) {
                        // Applies from the next reply: the provider is built per narration.
                        Toggle("Stream speech", isOn: Binding(get: { device.replyPreferences.streamsAudio }, set: {
                            device.stopPreview(); device.replyPreferences.streamsAudio = $0
                        }))
                    }
                } header: { Text("On this device") } footer: {
                    if device.replyPreferences.appleOnly {
                        Text("Replies on this device are spoken by Apple, on the device. No reply text is sent anywhere for speech. Your other devices keep the Omni voice.")
                    } else if Self.offersStreaming(device.voiceChain) {
                        Text(Self.streamingFootnote)
                    }
                }
                Section {
                    Picker("Turn taking", selection: Binding(get: { device.turnPreferences.mode }, set: { device.turnPreferences.mode = $0 })) {
                        Text("Think aloud").tag(VoiceTurnMode.thinkAloud)
                        Text("Automatic").tag(VoiceTurnMode.automatic)
                    }
                    if device.turnPreferences.mode == .automatic {
                        Picker("Wait after speech", selection: Binding(get: { device.turnPreferences.pauseSeconds }, set: { device.turnPreferences.pauseSeconds = $0 })) {
                            ForEach(VoiceTurnPreferences.pauseChoices, id: \.self) { Text(Self.pauseTitle($0)).tag($0) }
                        }
                        if device.turnPreferences.pauseSeconds >= VoiceEndpointPolicy.countdownMinimumPause {
                            Toggle("Countdown before sending", isOn: Binding(get: { device.turnPreferences.countdownBeforeSending }, set: { device.turnPreferences.countdownBeforeSending = $0 }))
                        }
                    }
                } header: { Text("Conversation") } footer: {
                    if device.turnPreferences.mode == .automatic {
                        Text(Self.automaticFootnote(pauseSeconds: device.turnPreferences.pauseSeconds, countdown: device.turnPreferences.showsCountdown))
                    } else {
                        Text("Tap Send turn when you're ready for Omni to respond. Pause keeps your words as an unsent draft. Long recordings are transcribed in sections on this device. At 15 minutes, or if transcription cannot keep up, Omni pauses and keeps recognized words as an unsent draft.")
                    }
                }
                Section {
                    TextField("Names and terms, separated by commas", text: $recognitionVocabulary, axis: .vertical)
                        .lineLimit(3...6)
                        .accessibilityIdentifier("voice.vocabulary")
                        .onChange(of: recognitionVocabulary) {
                            device.recognitionVocabulary = recognitionVocabulary
                                .split(whereSeparator: { $0 == "," || $0.isNewline })
                                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                                .filter { !$0.isEmpty }
                        }
                } header: { Text("Recognition vocabulary") } footer: {
                    Text("Optional names and terms to help speech recognition. Leave blank for no custom vocabulary. Changes apply the next time you start or resume voice.")
                }
                Section {
                    Toggle("Interrupt by speaking", isOn: Binding(get: { device.turnPreferences.acousticInterruption }, set: { device.turnPreferences.acousticInterruption = $0 }))
                    if device.turnPreferences.acousticInterruption {
                        Picker("Interruption responsiveness", selection: Binding(get: { device.turnPreferences.interruptionResponsiveness }, set: { device.turnPreferences.interruptionResponsiveness = $0 })) {
                            ForEach(VoiceInterruptionResponsiveness.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                    }
                    Toggle("Omni narrates its work", isOn: Binding(get: { device.turnPreferences.narratesWork }, set: { device.turnPreferences.narratesWork = $0 }))
                } header: { Text("Experimental") } footer: {
                    Text("Listen for your voice while Omni speaks, using on-device echo cancellation. Omni starts listening about a second into each reply, ignores captured speech that matches what it just said, and pauses automatic sending if it seems to be answering itself. Sustained requires longer speech to interrupt and may reduce interruptions from brief noises; continuous noise can still interrupt. Quick responds sooner. If playback still interrupts itself, turn this off and use Interrupt and speak. Responsiveness changes apply to the next reply.\n\nOmni says what it's about to do, works, then reports back. Experimental. Applies from the next session.")
                }
                Section {
                    Toggle("Conversation view", isOn: Binding(get: { device.turnPreferences.conversationView }, set: { device.turnPreferences.conversationView = $0 }))
                    if device.turnPreferences.conversationView {
                        Toggle("Talk while Omni speaks", isOn: Binding(get: { device.turnPreferences.talkWhileSpeaking }, set: { device.turnPreferences.talkWhileSpeaking = $0 }))
                        // The same setting as under Interrupt by speaking; shown here once, when that one is off.
                        if device.turnPreferences.talkWhileSpeaking && !device.turnPreferences.acousticInterruption {
                            Picker("Interruption responsiveness", selection: Binding(get: { device.turnPreferences.interruptionResponsiveness }, set: { device.turnPreferences.interruptionResponsiveness = $0 })) {
                                ForEach(VoiceInterruptionResponsiveness.allCases, id: \.self) { Text($0.title).tag($0) }
                            }
                        }
                    }
                } header: { Text("Conversation view") } footer: {
                    if device.turnPreferences.conversationView {
                        Text(Self.conversationViewFooter + "\n\n" + Self.talkWhileSpeakingFooter)
                    } else {
                        Text(Self.conversationViewFooter)
                    }
                }
                Section {
                    Toggle("Keep voice on in the background", isOn: Binding(get: { device.turnPreferences.keepsVoiceInBackground }, set: { device.turnPreferences.keepsVoiceInBackground = $0 }))
                        .accessibilityIdentifier("voice.keepsInBackground")
                } footer: {
                    Text(Self.backgroundFooter)
                }
                Section {
                    Picker("Language & region", selection: Binding(get: { preferences.language }, set: {
                        device.stopPreview(); preferences.selectLanguage($0)
                    })) {
                        ForEach(languages, id: \.self) { Text(languageName($0)).tag($0) }
                    }
                    Picker("Voice", selection: Binding(get: { preferences.identifier ?? "" }, set: { id in
                        device.stopPreview(); preferences.select(voices.first { $0.id == id })
                    })) {
                        Text("Automatic").tag("")
                        ForEach(available) { voice in Text("\(voice.name) · \(voice.quality.label)").tag(voice.id) }
                        if let id = preferences.identifier, !voices.contains(where: { $0.id == id }) {
                            Text("Saved voice unavailable").tag(id)
                        }
                    }
                    if let chosen { LabeledContent("Using", value: "\(chosen.name) · \(chosen.quality.label)") }
                    if let identifier = preferences.identifier, !voices.contains(where: { $0.id == identifier }) {
                        Text("Your saved voice is no longer installed. Using \(chosen?.name ?? "the system voice") until it returns or you choose another.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if available.isEmpty { Text("No installed voices for this region. Using the closest available system voice.").foregroundStyle(.secondary) }
                } header: { Text(device.replyPreferences.appleOnly ? "Apple reply voice" : "Apple fallback voice") } footer: {
                    Text("Apple voices installed on this device. Automatic prefers Premium, then Enhanced quality. This choice is remembered on this device.")
                }
                Section("Apple speaking rate") {
                    Slider(value: Binding(get: { preferences.rate }, set: { device.stopPreview(); preferences.rate = $0 }),
                           in: SpeechPreferences.rateRange) { Text("Speaking rate") }
                    HStack {
                        Text("Slower"); Spacer(); Text("Faster")
                    }.font(.caption).foregroundStyle(.secondary)
                    Button("Use default rate") { device.stopPreview(); preferences.rate = SpeechPreferences.defaultRate }
                        .disabled(preferences.rate == SpeechPreferences.defaultRate)
                    Button((device.speech.isPreviewing || device.replyIsPreviewing) ? "Stop preview" : "Preview how replies sound here", systemImage: (device.speech.isPreviewing || device.replyIsPreviewing) ? "stop.fill" : "play.fill") {
                        if device.speech.isPreviewing || device.replyIsPreviewing { device.stopPreview() }
                        else { device.previewVoice(identifier: chosen?.id) }
                    }.accessibilityIdentifier("voice.preview")
                }
                Section {
                    Button(copiedDiagnostics ? "Copied" : "Copy voice diagnostics", systemImage: copiedDiagnostics ? "checkmark" : "doc.on.doc") {
                        Task {
                            let json = await VoiceDiagnostics.export(app: Self.appDescription)
                            Self.copy(json)
                            copiedDiagnostics = true
                            try? await Task.sleep(for: .seconds(2))
                            copiedDiagnostics = false
                        }
                    }
                    .accessibilityIdentifier("voice.copyDiagnostics")
                } header: { Text("Troubleshooting") } footer: {
                    Text("Copies this device's voice log from the last day so you can paste it into a message: event names with times, and for each spoken passage the engine, sizes and timings. It holds nothing you or Omni said.")
                }
                Section("Open voice quickly") {
                    #if os(macOS)
                    Text("Press Control–Option–Command–Space while Omni is running, or choose Talk to Omni from the menu bar.")
                    Text("For experimental Hey Omni, enable it in the menu bar. Wait for Listening before speaking your request.")
                    #else
                    Text("On iPhone, open Settings → Action Button → Shortcut → Choose a Shortcut, then choose Talk to Omni.")
                    Text("On iPad, add Omni’s Talk to Omni action to a shortcut, then put it on your Home Screen or in a Shortcuts widget.")
                    #endif
                    Text("Unlock and sign in when asked. Repeated presses keep the current conversation.").font(.callout).foregroundStyle(.secondary)
                }
                Section("More voices") {
                    if !available.contains(where: { $0.quality > .standard }) {
                        Text("Only standard voices are installed for this region. Download an Enhanced or Premium voice in system settings to try a higher-quality option.")
                    }
                    #if os(macOS)
                    Text("System Settings → Accessibility → Read & Speak → System voice → Manage Voices.")
                    #else
                    Text("Settings → Accessibility → Read & Speak → Voices. Choose a language and tap a voice to download it.")
                    #endif
                    Text("Return here after downloading; the installed list refreshes automatically. Siri voices are not available to Omni through Apple's speech API.")
                        .font(.callout).foregroundStyle(.secondary)
                    Button("Refresh installed voices") { refresh() }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Voice & Playback")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            #if os(macOS)
            .frame(minWidth: 380, idealWidth: 460, minHeight: 480, idealHeight: 640)
            #endif
        }
        .onAppear {
            recognitionVocabulary = device.recognitionVocabulary.joined(separator: ", ")
            refresh()
        }
        .task { await device.refreshReplyProviders() }
        .onChange(of: phase) { if phase == .active { refresh() } else { device.stopPreview() } }
        .onDisappear { device.stopPreview() }
    }
    static let streamingFootnote = "Stream speech starts speaking while the voice is still being made. Experimental."
    static func pauseTitle(_ seconds: Double) -> String {
        seconds == VoiceTurnPreferences.pauseOff ? "Off" : seconds == 1 ? "1 second" : "\(Int(seconds)) seconds"
    }
    static func automaticFootnote(pauseSeconds: Double, countdown: Bool) -> String {
        let wait: String
        if pauseSeconds == VoiceTurnPreferences.pauseOff {
            wait = "Off: Omni answers as soon as this device hears you stop speaking, with no extra wait."
        } else if countdown {
            wait = "After you speak, Omni waits through the selected pause, then shows a 3-second countdown. Speak again or tap Keep listening to cancel it."
        } else {
            wait = "After you speak, Omni waits through the selected pause, then answers. Speak again before then to keep going."
        }
        return wait + " Tap Send turn to answer sooner. Speech detection runs on this device and may download a small model on first use. Changes apply when you next start or resume a session."
    }
    /// "Stream speech" is offered when the engine that would speak now streams audio this device plays.
    static func offersStreaming(_ chain: [VoiceChainEngine]) -> Bool {
        chain.first.map { HermesReplySpeechProvider.playsStream(of: $0.format) } ?? false
    }
    static let conversationViewFooter = "A full-screen voice view with live captions of what you say and what Omni says, and markers for what Omni is checking. Back returns to the thread; the session keeps going. Turn this off to use the small panel instead. Applies from the next session."
    static let talkWhileSpeakingFooter = "Talk while Omni speaks keeps the microphone on while Omni works and speaks, using on-device echo cancellation, so you can cut in by talking. When it's off, tap the circle to cut in. Over AirPlay, a TV or monitor speaker, a car's speakers or an output Omni can't identify, its voice cannot be cancelled from the microphone, so there the microphone stays off while Omni speaks, you tap the circle instead, and the screen says so. If Omni hears itself on this device, turn it off here. Microphone audio stays on this device."
    static let backgroundFooter = "A voice conversation you started keeps going when you switch apps or lock this device: Omni keeps listening, working and speaking. Pause, resume or end it from the lock screen, Control Center or your headphones. The app lock still hides the conversation until you unlock. A call or another app taking audio pauses it, and it ends by itself after 10 minutes with nothing said or playing. When this is off, leaving Omni ends voice."
    /// An engine can be chosen and previewed: it is up, local, and sends audio this app plays.
    static func isUsable(_ engine: VoiceProvider) -> Bool { engine.available && !engine.cloud && engine.format != nil }
    /// "Orpheus · Tara"; just the engine's name when it has one voice named like itself.
    static func voiceTitle(engine: VoiceProvider, voice: RemoteSpeechVoice) -> String {
        engine.voices.count == 1 && voice.name == engine.name ? engine.name : "\(engine.name) · \(voice.name)"
    }
    /// The fallback chain in plain words, as it stands now.
    static func chainText(_ catalog: [VoiceProvider], setting: OmniVoiceSetting?, appleOnly: Bool) -> String {
        if appleOnly { return "On this device: Apple only (set below)." }
        let steps: [VoiceChainStep] = setting?.chain ?? catalog.map { .engine($0.id, voice: $0.defaultVoiceID) }
        var names: [String] = []
        var seen = Set<String>()
        for step in steps where step.kind == "engine" {
            guard let engine = catalog.first(where: { $0.id == step.engineID }), seen.insert(engine.id).inserted else { continue }
            names.append(isUsable(engine) ? engine.name : "\(engine.name) (off now)")
        }
        names.append("Apple on this device")
        return names.count == 1 ? "Replies are spoken by Apple on this device." : "If a voice is busy or off, the next one speaks: " + names.joined(separator: ", then ") + "."
    }
    private func refresh() { voices = AppleVoiceCatalog.installed() }
    static var appDescription: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?", build = info?["CFBundleVersion"] as? String ?? "?"
        #if os(macOS)
        return "Omni \(version) (\(build)) macOS"
        #else
        return "Omni \(version) (\(build)) iOS"
        #endif
    }
    static func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }
    private func languageName(_ tag: String) -> String { Locale.current.localizedString(forIdentifier: tag) ?? tag }
}
