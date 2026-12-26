import OmniVoiceKit
import OmniCore
import SwiftUI

/// Settings (⌘, on the Mac): the server, and sign out.
public struct SettingsView: View {
    private let app: AppModel
    @State private var confirmingSignOut = false
    @State private var showingSpeechBench = false
    @State private var voiceSettingsPresentation: VoiceSettingsPresentation?

    private struct VoiceSettingsPresentation: Identifiable {
        let id = UUID()
        let device: ConversationDevice
    }

    public init(app: AppModel) {
        self.app = app
    }

    public var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    Image("OmniLogo").resizable().frame(width: 48, height: 48).clipShape(RoundedRectangle(cornerRadius: 12)).accessibilityHidden(true)
                    Text("Omni").font(.title2.weight(.semibold))
                }
            }
            Section("Server") {
                LabeledContent("Address") {
                    Text(app.origin?.value ?? "Not set").textSelection(.enabled)
                }
                LabeledContent("Status") {
                    Text(status)
                }
                Button("Change Server…") { Task { await app.changeServer() } }
                    .accessibilityHint(app.phase == .signedIn ? "Signs out first" : "Goes back to the server screen")
            }
            Section("Account") {
                Button("Sign Out", role: .destructive) { confirmingSignOut = true }
                    .disabled(app.phase != .signedIn)
                    .accessibilityHint("Revokes this device on the server and forgets its sign-in")
                    // On the button, so the question appears beside it (an iPad shows it as a
                    // bubble pointing at what was pressed, not at the top of the sheet).
                    .confirmationDialog("Sign out of Omni on this device?", isPresented: $confirmingSignOut, titleVisibility: .visible) {
                        Button("Sign Out", role: .destructive) { Task { await app.signOut() } }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("The device is revoked on the server. The server address is kept.")
                    }
            }
            if let session = app.session {
                Section("Agent") {
                    NavigationLink("Default Model") { DefaultModelView(model: session.defaultModel).modifier(SettingsPage()) }
                        .accessibilityIdentifier("settings.default-model")
                    if let skills = session.skills {
                        NavigationLink("Skills") { SkillsView(model: skills).modifier(SettingsPage()) }
                            .accessibilityIdentifier("settings.skills")
                    }
                }
            }
            if let nudges = app.session?.nudges {
                Section("Attention") {
                    NavigationLink("Proactivity, audit and snoozed items") { AttentionSettingsView(center: nudges).modifier(SettingsPage()) }
                        .accessibilityIdentifier("settings.attention")
                }
            }
            Section("Voice & Playback") {
                Button("Voice & Playback Settings") {
                    let device = (app.session?.conversationAudio as? ConversationDevice) ?? ConversationDevice()
                    device.configureReplySpeech(service: app.session?.replySpeechService)
                    voiceSettingsPresentation = VoiceSettingsPresentation(device: device)
                }
                    .accessibilityIdentifier("settings.voice")
            }
            #if os(macOS)
            Section("Hey Omni on this Mac") {
                MacWakeControls()
                Text("While Omni is running and signed in, say Hey Omni to open voice, then wait for Listening before speaking your request. Works in the background with the window closed; pauses when locked, asleep, or in a voice conversation.")
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Wake recognition runs on this Mac. It keeps the microphone active and uses more energy while enabled. Ambient wake audio is not sent to the agent.")
                    .font(.footnote)
                    .foregroundStyle(Color.quietText)
                    .fixedSize(horizontal: false, vertical: true)
                Text(MacVoiceShortcut.shared.available ? "Global shortcut: ⌃⌥⌘Space" : "Global shortcut unavailable — use Talk to Omni in the menu bar")
                    .font(.footnote)
            }
            #endif
            Section("Speech Benchmark") {
                Button("Open Local Speech Benchmark") { showingSpeechBench = true }
                Text("Record, correct and compare on-device engines. Nothing is sent to the agent.").font(.footnote)
            }
            Section("Privacy") {
                Toggle("Require Unlock", isOn: Binding(get: { PrivacyLock.shared.enabled }, set: { value in
                    Task { await PrivacyLock.shared.setEnabled(value) }
                }))
                .disabled(PrivacyLock.shared.busy || !PrivacyLock.shared.available)
                .accessibilityHint("Uses biometrics or your device passcode whenever Omni returns from the background")
                Text(PrivacyLock.shared.message ?? "The lock protects this device's screen. It does not sign you out.")
                    .foregroundStyle(Color.quietText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section("Notifications") {
                Picker("Notification Preview", selection: Binding(get: { NativeNotifications.shared.preview }, set: { value in
                    Task { await NativeNotifications.shared.setPreview(value) }
                })) {
                    ForEach(NativeNotifications.Preview.allCases) { value in
                        Text(value.label).tag(value)
                    }
                }
                .accessibilityIdentifier("settings.notification-preview")
                Text("Title and preview is the default. Titles and reply previews are sent through Apple notifications and may appear on this device’s lock screen. Choose Generic update to keep message content private.")
                    .font(.footnote)
                    .foregroundStyle(Color.quietText)
                    .fixedSize(horizontal: false, vertical: true)
                Text(NativeNotifications.shared.status)
                    .foregroundStyle(Color.quietText)
                    .fixedSize(horizontal: false, vertical: true)
                if NativeNotifications.shared.enabled {
                    Button("Reconnect Notifications") { Task { await NativeNotifications.shared.reconnect() } }
                    Button("Turn Off Notifications") { Task { await NativeNotifications.shared.disable() } }
                } else {
                    Button("Enable Notifications") { Task { await NativeNotifications.shared.enable() } }
                        .accessibilityHint("Asks permission for updates using the selected preview")
                }
            }
            .disabled(app.phase != .signedIn || NativeNotifications.shared.busy)
            if let log = app.diagnostics {
                DiagnosticsSection(log: log)
            }
            Section {
                Text("Omni \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev") (build \(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "dev")). The agent’s default model is under Agent, Default Model; one conversation’s model is under its message box.")
                    .font(.footnote)
                    .foregroundStyle(Color.quietText)
            }
        }
        .sheet(item: $voiceSettingsPresentation) { presentation in
            ConversationVoiceSettings(device: presentation.device)
                .modifier(PrivacyLockCover())
        }
        .sheet(isPresented: $showingSpeechBench) {
            NavigationStack {
                STTBench().toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { showingSpeechBench = false } }
                }
            }
            #if os(macOS)
            // List has no intrinsic size; give the sheet room for its scrollable content.
            .frame(minWidth: 560, idealWidth: 640, minHeight: 480, idealHeight: 640)
            #endif
            .modifier(PrivacyLockCover())
        }
        .formStyle(.grouped)
        .tint(Color.omniAccent)
        #if os(macOS)
        .frame(width: app.diagnostics == nil ? 460 : 620)
        .fixedSize(horizontal: false, vertical: true)
        #endif
    }

    private var status: String {
        switch app.phase {
        case .signedIn: return "Signed in"
        case .signingIn: return "Signing in…"
        case .signedOut: return "Signed out"
        case .connecting: return "Connecting…"
        case .unreachable: return "Can't connect"
        case .serverProblem: return "Needs setup"
        case .needsServer: return "No server yet"
        }
    }
}

#if os(macOS)
/// The Mac's Settings window (⌘,). Settings' Agent and Attention rows are NavigationLinks,
/// and SwiftUI draws a NavigationLink with no navigation stack around it greyed out and does
/// nothing when it is clicked: without this stack Default Model, Skills and Proactivity could
/// not be opened on the Mac at all (2026-12-09). The iPhone and iPad sheet has its own stack
/// (`SettingsSheet`).
public struct SettingsWindow: View {
    private let app: AppModel

    public init(app: AppModel) {
        self.app = app
    }

    public var body: some View {
        NavigationStack {
            SettingsView(app: app)
        }
    }
}
#endif

/// A page opened from Settings. On the Mac the Settings window takes the size of what it
/// shows, and a pushed Form has no height of its own: give it the Settings width and room.
struct SettingsPage: ViewModifier {
    func body(content: Content) -> some View {
        #if os(macOS)
        content.frame(width: 460).frame(minHeight: 480)
        #else
        content
        #endif
    }
}

/// Development builds only: the app's last requests — method, path, status and the server's
/// error code; never a token or a body — to copy and paste when something fails.
struct DiagnosticsSection: View {
    let log: DiagnosticsLog
    @State private var copied = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Section {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        if log.entries.isEmpty {
                            Text("No requests yet.").foregroundStyle(Color.quietText)
                        }
                        ForEach(log.entries) { entry in
                            // Wrapped where it does not fit, never cut; it grows with the text size.
                            Text(entry.line)
                            .foregroundStyle(entry.isFailure ? AnyShapeStyle(Color.failureText) : AnyShapeStyle(.primary))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(entry.id)
                        }
                    }
                    .font(.system(Self.lineStyle, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(.vertical, 4)
                }
                .frame(height: 200)
                .onAppear { if let last = log.entries.last { proxy.scrollTo(last.id, anchor: .bottom) } }
                .onChange(of: log.entries.count) { if let last = log.entries.last { proxy.scrollTo(last.id, anchor: .bottom) } }
            }
            .accessibilityLabel("Recent requests")
            let row = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10)) : AnyLayout(HStackLayout())
            row {
                Button(copied ? "Copied" : "Copy All") {
                    Pasteboard.copy(log.text)
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(2))
                        copied = false
                    }
                }
                .accessibilityHint("Copies the list so you can paste it")
                Button("Clear") { log.clear() }
                    .disabled(log.entries.isEmpty)
                if !typeSize.isAccessibilitySize { Spacer() }
                Text(log.failureCount == 0 ? "\(log.entries.count) lines" : "\(log.entries.count) lines, \(log.failureCount) failed")
                    .font(.footnote)
                    .foregroundStyle(Color.quietText)
                    .accessibilityIdentifier("diagnostics.count")
            }
            #if os(iOS)
            // Two buttons share this row: without their own style a tap anywhere in an iOS
            // list row presses every button in it — Copy All also cleared the list.
            .buttonStyle(.borderless)
            #endif
        } header: {
            Text("Diagnostics")
        } footer: {
            Text("Development builds only. The last \(log.capacity) requests this app made: time, method, path, status and the server's error code. No sign-in tokens and no message text. Kept in memory until the app quits.")
        }
    }

    private static var lineStyle: Font.TextStyle {
        #if os(iOS)
        .caption2
        #else
        .caption
        #endif
    }
}

/// The Mac menu commands (and an iPad keyboard's): ⌘N new chat, ⇧⌘N talk, ⌘1–3 the places in the
/// sidebar, ⌘F search, ⌘. stop, ⌘R refresh. (⌘, is the Settings scene's own.) An item that cannot
/// run now stays in its place, dimmed.
public struct OmniCommands: Commands {
    private let app: AppModel

    public init(app: AppModel) {
        self.app = app
    }

    private var unavailable: Bool { app.session == nil || PrivacyLock.shared.locked }

    public var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Chat") { app.session?.requestNewThread() }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(unavailable)
            Button("New Voice Chat") { app.session?.requestNewVoice() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(unavailable)
        }
        CommandGroup(after: .textEditing) {
            Button("Search Threads") { app.session?.requestSearch() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(unavailable)
        }
        CommandMenu("Go") {
            Button("Today") { app.session?.openExternal(.today) }
                .keyboardShortcut("1", modifiers: .command)
                .disabled(unavailable)
            Button("Needs You") { app.session?.openExternal(.needsYou) }
                .keyboardShortcut("2", modifiers: .command)
                .disabled(unavailable)
            Button("Recurring") { app.session?.openExternal(.recurring) }
                .keyboardShortcut("3", modifiers: .command)
                .disabled(unavailable)
        }
        CommandMenu("Thread") {
            Button("Stop") { Task { await app.session?.stopCurrentTurn() } }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(PrivacyLock.shared.locked || !(app.session?.canStopCurrentTurn ?? false))
            Button("Refresh") {
                Task { await app.session?.refreshVisible() }
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(unavailable)
        }
    }
}
