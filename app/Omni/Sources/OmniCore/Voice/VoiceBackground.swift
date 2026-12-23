import Foundation

/// Voice when the owner leaves the app, locks the device, or the system takes the audio.
///
/// The rule this replaces ended voice whenever the scene was not active, and the privacy lock ended it too. What that
/// protected is kept: a session is never STARTED in the background or behind the lock (the shortcut and Resume on
/// screen still need an active, unlocked scene; only a session he started may continue), the lock still hides every
/// transcript, caption and approval, and an open microphone always ends: on Pause, End, a system interruption, the
/// headphones being removed, or `idleLimitSeconds` with no speech from him and nothing playing.
public enum VoiceBackground {
    /// No speech from him and nothing playing for this long, while the app is in the background or locked: voice ends.
    public static let idleLimitSeconds: Double = 600

    /// A session he started keeps going (in the background, behind the lock). Off, or no session: the old rule.
    public static func continues(keepsInBackground: Bool, sessionActive: Bool) -> Bool {
        keepsInBackground && sessionActive
    }
    /// Voice may act now (send a turn, listen again, save a draft): the scene is active and unlocked, or a session he
    /// started continues.
    public static func mayAct(active: Bool, locked: Bool, keepsInBackground: Bool, sessionActive: Bool) -> Bool {
        (active && !locked) || continues(keepsInBackground: keepsInBackground, sessionActive: sessionActive)
    }
    /// Whether the privacy lock stops voice: always, except for a session that continues behind it.
    public static func privacyBlocksVoice(locked: Bool, keepsInBackground: Bool, sessionActive: Bool) -> Bool {
        locked && !continues(keepsInBackground: keepsInBackground, sessionActive: sessionActive)
    }

    public enum SceneLeft: Equatable { case keepRunning, end, nothing }
    /// The scene stopped being active (another app, the lock screen, Control Center, the app switcher).
    public static func sceneLeft(keepsInBackground: Bool, sessionActive: Bool) -> SceneLeft {
        guard sessionActive else { return .nothing }
        return keepsInBackground ? .keepRunning : .end
    }
}

/// A phone call, Siri or another app took the audio session.
public struct VoiceAudioInterruptions: Equatable, Sendable {
    /// He was listening when it began: the only case resumed without a tap.
    public private(set) var interruptedWhileListening = false
    public init() {}
    public enum Began: Equatable { case pause, end, nothing }
    /// The interruption began. The microphone is released either way. With background voice on the session pauses
    /// (Resume from the lock screen or the app); off, it ends, as before.
    public mutating func began(state: VoiceConversation.State, keepsInBackground: Bool) -> Began {
        switch state {
        case .off: interruptedWhileListening = false; return .nothing
        case .paused: interruptedWhileListening = false; return keepsInBackground ? .nothing : .end
        default:
            interruptedWhileListening = state == .listening || state == .preparing
            return keepsInBackground ? .pause : .end
        }
    }
    /// The interruption ended. Listening starts again by itself only when the system says to resume (a call that
    /// ended, not another app that kept the audio) AND he was listening, AND the session is still paused. A reply
    /// that was playing is not replayed: he taps Resume.
    public mutating func ended(shouldResume: Bool, state: VoiceConversation.State) -> Bool {
        defer { interruptedWhileListening = false }
        return shouldResume && interruptedWhileListening && state == .paused
    }
}

/// The silence that ends a background session. Activity is his speech or Omni's reply playing.
public struct VoiceIdleWatch: Equatable, Sendable {
    public let limit: Double
    public private(set) var lastActivity: Double
    public init(now: Double, limit: Double = VoiceBackground.idleLimitSeconds) { lastActivity = now; self.limit = limit }
    public mutating func noteActivity(at time: Double) { lastActivity = max(lastActivity, time) }
    /// One check. `heardAt` is when his speech was last heard (any clock reading on the same uptime clock).
    /// True: the limit passed with no speech from him and nothing playing; end the session.
    public mutating func expired(now: Double, state: VoiceConversation.State, heardAt: Double?) -> Bool {
        if state == .speaking { noteActivity(at: now) }
        if let heardAt { noteActivity(at: heardAt) }
        guard state != .off else { return false }
        return now - lastActivity >= limit
    }
}

/// What the lock screen, Control Center and headphone buttons show and do. Never any conversation text.
public enum VoiceRemote {
    public enum Command: Equatable, Sendable { case pause, play, toggle, stop }
    public enum Action: Equatable, Sendable { case pause, resume, end, nothing }
    public static func action(for command: Command, state: VoiceConversation.State) -> Action {
        let live = state != .off && state != .paused
        switch command {
        case .pause: return live ? .pause : .nothing
        case .play: return state == .paused ? .resume : .nothing
        case .toggle: return live ? .pause : (state == .paused ? .resume : .nothing)
        case .stop: return state == .off ? .nothing : .end
        }
    }
    /// The state line under "Omni"; nil clears the Now Playing entry.
    public static func status(_ state: VoiceConversation.State, muted: Bool) -> String? {
        switch state {
        case .off: nil
        case .paused: muted ? "Microphone muted" : "Paused"
        case .listening: muted ? "Microphone muted" : "Listening"
        case .preparing, .transcribing, .answering: "Thinking"
        case .speaking: "Speaking"
        }
    }
    /// Whether the lock screen shows a playing (pause button) or paused (play button) session.
    public static func isPlaying(_ state: VoiceConversation.State) -> Bool { state != .off && state != .paused }
}
