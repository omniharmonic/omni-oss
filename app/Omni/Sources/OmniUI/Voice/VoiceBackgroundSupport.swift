@preconcurrency import AVFoundation
import MediaPlayer
import Observation
import OmniCore
import UserNotifications
#if os(macOS)
import AppKit
import CoreAudio
#endif

/// The lock screen, Control Center and headphone controls for a live voice session: "Omni" and its state
/// (Listening, Thinking, Speaking, Paused), pause/resume and end. Never any conversation text, so nothing said is
/// readable on a locked device. One voice control owns it at a time.
@MainActor final class VoiceRemoteControls {
    struct Handlers {
        var pause: @MainActor () -> Void
        var resume: @MainActor () -> Void
        var end: @MainActor () -> Void
    }
    static let shared = VoiceRemoteControls()
    /// What the system shows. Tests replace it; nil info clears the entry.
    var publish: @MainActor (_ info: [String: Any]?, _ playing: Bool) -> Void = VoiceRemoteControls.systemPublish
    /// Installs or removes the system command targets. Tests replace it.
    var setCommandsEnabled: @MainActor (_ enabled: Bool) -> Void = { _ in }
    private(set) var owner: UUID?
    private var handlers: Handlers?
    private var state: VoiceConversation.State = .off
    private var commandsInstalled = false

    init(system: Bool = true) {
        if system { setCommandsEnabled = { [weak self] in self?.installSystemCommands($0) } }
    }

    /// The owning control reports its session. `.off` releases the controls.
    func update(owner: UUID, state: VoiceConversation.State, muted: Bool, handlers: Handlers) {
        guard let status = VoiceRemote.status(state, muted: muted) else { release(owner); return }
        self.owner = owner; self.handlers = handlers; self.state = state
        if !commandsInstalled { commandsInstalled = true; setCommandsEnabled(true) }
        publish([MPMediaItemPropertyTitle: "Omni", MPMediaItemPropertyArtist: status,
                 MPNowPlayingInfoPropertyPlaybackRate: VoiceRemote.isPlaying(state) ? 1.0 : 0.0,
                 MPNowPlayingInfoPropertyIsLiveStream: true], VoiceRemote.isPlaying(state))
    }
    func release(_ owner: UUID) {
        guard self.owner == owner else { return }
        self.owner = nil; handlers = nil; state = .off
        if commandsInstalled { commandsInstalled = false; setCommandsEnabled(false) }
        publish(nil, false)
    }
    /// A system command. Returns whether it did something (the system shows a failure otherwise).
    @discardableResult func handle(_ command: VoiceRemote.Command) -> Bool {
        guard let handlers else { return false }
        switch VoiceRemote.action(for: command, state: state) {
        case .pause: handlers.pause()
        case .resume: handlers.resume()
        case .end: handlers.end()
        case .nothing: return false
        }
        return true
    }

    private static func systemPublish(_ info: [String: Any]?, _ playing: Bool) {
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = info
        #if os(macOS)
        center.playbackState = info == nil ? .stopped : (playing ? .playing : .paused)
        #endif
    }
    private var targets: [(MPRemoteCommand, Any)] = []
    private func installSystemCommands(_ enabled: Bool) {
        let center = MPRemoteCommandCenter.shared()
        targets.forEach { $0.0.removeTarget($0.1) }; targets = []
        let commands: [(MPRemoteCommand, VoiceRemote.Command)] = [
            (center.pauseCommand, .pause), (center.playCommand, .play),
            (center.togglePlayPauseCommand, .toggle), (center.stopCommand, .stop),
        ]
        for (command, mapped) in commands {
            command.isEnabled = enabled
            guard enabled else { continue }
            let target = command.addTarget { _ in
                MainActor.assumeIsolated { VoiceRemoteControls.shared.handle(mapped) ? .success : .commandFailed }
            }
            targets.append((command, target))
        }
    }
}

/// iOS keeps an app with the audio background mode running only while its audio is active. Between his turn and
/// Omni's reply nothing may be playing or recording (the small panel turns the microphone off while Omni works), so
/// while voice continues in the background and nothing else holds audio, a silent output engine keeps the app
/// running so the reply arrives and is spoken. It never touches the microphone.
@MainActor final class VoiceBackgroundKeepAlive {
    static let shared = VoiceBackgroundKeepAlive()
    private var engine: AVAudioEngine?
    var isRunning: Bool { engine?.isRunning ?? false }
    /// Whether it should run: background voice continues, Omni is working, and no other audio holds the session.
    nonisolated static func needed(continuing: Bool, inForeground: Bool, state: VoiceConversation.State, holdsAudio: Bool) -> Bool {
        #if os(iOS)
        guard continuing, !inForeground, !holdsAudio else { return false }
        return state == .transcribing || state == .answering
        #else
        return false // a Mac app is not suspended in the background
        #endif
    }
    func set(_ on: Bool) {
        if on { start() } else { stop() }
    }
    private func start() {
        guard engine == nil else { return }
        #if os(iOS)
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
            try AVAudioSession.sharedInstance().setActive(true)
            let engine = AVAudioEngine()
            _ = engine.mainMixerNode // output only: the input node is never touched
            engine.prepare(); try engine.start()
            self.engine = engine
            VoiceDiagnostics.record(.backgroundKeepAlive)
        } catch {
            VoiceDiagnostics.record(.backgroundKeepAliveFailed)
        }
        #endif
    }
    private func stop() {
        engine?.stop(); engine = nil
    }
}

/// "Voice session ended" after the background silence limit: a short tone, and a local notification with no
/// content beyond that sentence.
@MainActor enum VoiceSessionEndedNotice {
    static func post() {
        #if os(iOS)
        AudioServicesPlaySystemSound(1114) // the system's end-of-recording tone
        #else
        NSSound(named: "Submarine")?.play()
        #endif
        let content = UNMutableNotificationContent()
        content.title = "Omni"
        content.body = "Voice session ended"
        let request = UNNotificationRequest(identifier: "omni.voice.sessionEnded", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in }
    }
}

/// Runs `changed` whenever what `read` touches changes, without relying on view updates (which may not run while
/// the app is in the background). Stopped when the app returns.
@MainActor final class VoiceObservationLoop {
    private var generation = 0
    private(set) var isRunning = false
    func start(read: @escaping @MainActor () -> Void, changed: @escaping @MainActor () -> Void) {
        generation += 1; isRunning = true
        observe(generation, read: read, changed: changed)
    }
    func stop() { generation += 1; isRunning = false }
    private func observe(_ request: Int, read: @escaping @MainActor () -> Void, changed: @escaping @MainActor () -> Void) {
        guard request == generation else { return }
        withObservationTracking { read() } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, request == self.generation else { return }
                changed()
                self.observe(request, read: read, changed: changed)
            }
        }
    }
}

#if os(macOS)
/// The Mac's default output device changed (headphones, a display, AirPlay): runs `changed` on the main actor.
@MainActor final class MacOutputRouteObserver {
    private var block: AudioObjectPropertyListenerBlock?
    private var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                     mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    func start(_ changed: @escaping @MainActor () -> Void) {
        stop()
        let block: AudioObjectPropertyListenerBlock = { _, _ in Task { @MainActor in changed() } }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, block) == noErr { self.block = block }
    }
    func stop() {
        guard let block else { return }
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, block)
        self.block = nil
    }
}
#endif
