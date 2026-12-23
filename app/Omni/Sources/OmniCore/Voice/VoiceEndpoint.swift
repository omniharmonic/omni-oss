import Foundation
import Observation

public enum VoiceTurnMode: String, CaseIterable, Sendable {
    case thinkAloud, automatic
    public var title: String { self == .thinkAloud ? "Think aloud" : "Automatic" }
}

/// How voice opens on this device. With nothing chosen, voice starts as a hands-free conversation:
/// the conversation view, with Omni answering after you pause (`automatic`, a 1-second pause).
/// Every choice the owner has made here is kept as it is.
@MainActor @Observable public final class VoiceTurnPreferences {
    /// "Wait after speech". `0` is Off: Omni sends as soon as on-device speech detection hears you
    /// stop (`VoiceEndpointPolicy.endOfSpeechSeconds`), with no extra wait and no countdown.
    nonisolated public static let pauseChoices: [Double] = [0, 1, 2, 4, 8, 12, 20]
    nonisolated public static let pauseOff: Double = 0
    /// The pause for a device that has chosen neither a turn-taking mode nor a pause (builds 42-43: 4 s).
    nonisolated public static let conversationPause: Double = 1
    public var mode: VoiceTurnMode { didSet { defaults.set(mode.rawValue, forKey: "omni.voice.turnMode") } }
    public var interruptionResponsiveness: VoiceInterruptionResponsiveness { didSet { defaults.set(interruptionResponsiveness.rawValue, forKey: "omni.voice.interruptionResponsiveness") } }
    public var acousticInterruption: Bool { didSet { defaults.set(acousticInterruption, forKey: "omni.voice.acousticInterruption") } }
    /// Speak Omni's interim lines between tool calls (off by default).
    public var narratesWork: Bool { didSet { defaults.set(narratesWork, forKey: "omni.voice.narratesWork") } }
    /// Conversation view: the live conversation screen (on unless this device turned it off).
    public var conversationView: Bool { didSet { defaults.set(conversationView, forKey: "omni.voice.conversationView") } }
    /// Talk while Omni speaks. Shown and applied only when `conversationView` is on (on unless this device turned it off).
    public var talkWhileSpeaking: Bool { didSet { defaults.set(talkWhileSpeaking, forKey: "omni.voice.talkWhileSpeaking") } }
    /// Keep voice on in the background: a session he started keeps going when he leaves the app or locks the
    /// device (on unless this device turned it off). Off: leaving the app ends voice, as before.
    public var keepsVoiceInBackground: Bool { didSet { defaults.set(keepsVoiceInBackground, forKey: "omni.voice.keepsVoiceInBackground") } }
    public var pauseSeconds: Double {
        didSet {
            if !Self.pauseChoices.contains(pauseSeconds) { pauseSeconds = 12 }
            defaults.set(pauseSeconds, forKey: "omni.voice.pauseSeconds")
        }
    }
    /// The visible "Sending in 3…" grace after a pause of 2 seconds or more (on unless this device turned it
    /// off). A 1-second pause or Off never counts down: the point of a short wait is to answer promptly.
    public var countdownBeforeSending: Bool { didSet { defaults.set(countdownBeforeSending, forKey: "omni.voice.countdownBeforeSending") } }
    /// Whether the countdown runs with the current choices.
    public var showsCountdown: Bool { VoiceEndpointPolicy.countsDown(pauseSeconds: pauseSeconds, countdown: countdownBeforeSending) }
    private let defaults: UserDefaults
    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // Unset: Sustained. Talking over Omni is on by default, so the default asks for a little more speech
        // before it stops (0.65 s, not 0.3 s): a cough or Omni's own leaked voice is less likely to cut it off.
        interruptionResponsiveness = VoiceInterruptionResponsiveness(rawValue: defaults.string(forKey: "omni.voice.interruptionResponsiveness") ?? "") ?? .sustained
        acousticInterruption = defaults.bool(forKey: "omni.voice.acousticInterruption")
        narratesWork = defaults.bool(forKey: "omni.voice.narratesWork")
        conversationView = defaults.object(forKey: "omni.voice.conversationView") == nil ? true : defaults.bool(forKey: "omni.voice.conversationView")
        // On unless this device turned it off: in the conversation view you cut in by talking.
        talkWhileSpeaking = defaults.object(forKey: "omni.voice.talkWhileSpeaking") == nil ? true : defaults.bool(forKey: "omni.voice.talkWhileSpeaking")
        keepsVoiceInBackground = defaults.object(forKey: "omni.voice.keepsVoiceInBackground") == nil ? true : defaults.bool(forKey: "omni.voice.keepsVoiceInBackground")
        let chosenMode = VoiceTurnMode(rawValue: defaults.string(forKey: "omni.voice.turnMode") ?? "")
        mode = chosenMode ?? .automatic
        // `double(forKey:)` reads a missing key as 0, which is now a real choice (Off): ask for the object.
        let stored = (defaults.object(forKey: "omni.voice.pauseSeconds") as? NSNumber)?.doubleValue
        // A device that chose Automatic before, and never a pause, keeps the 12 seconds it has been using.
        pauseSeconds = stored.flatMap { Self.pauseChoices.contains($0) ? $0 : nil } ?? (chosenMode == nil ? Self.conversationPause : 12)
        countdownBeforeSending = defaults.object(forKey: "omni.voice.countdownBeforeSending") == nil ? true : defaults.bool(forKey: "omni.voice.countdownBeforeSending")
    }
}

/// Detector evidence refers to actual processed microphone audio, never wall silence.
public struct VoiceActivityFrame: Sendable {
    public let audioTime: Double
    public let capturedAt: Double
    public let duration: Double
    public let isSpeech: Bool
    public init(audioTime: Double, capturedAt: Double, duration: Double, isSpeech: Bool) {
        self.audioTime = audioTime; self.capturedAt = capturedAt; self.duration = duration; self.isSpeech = isSpeech
    }
}
public enum VoiceActivityEvent: Sendable {
    case frame(VoiceActivityFrame)
    case unavailable(String)
}

/// A pause heuristic, not a semantic claim that someone finished thinking.
/// Every countdown step needs fresh, continuous local detector evidence.
///
/// Omni sends once the detector has heard `pauseSeconds` of silence after speech (never less than
/// `endOfSpeechSeconds`, so Off still waits for the detector to say he stopped, not for the gap between
/// two words), then, for a pause of 2 seconds or more with the countdown on, after a visible 3-second grace.
public struct VoiceEndpointPolicy: Sendable {
    public enum Decision: Equatable { case none, countdown(Int), send, unavailable }
    /// End of speech as the on-device detector sees it: two silent 256 ms detector frames in a row.
    /// One silent frame is the gap between words; half a second is the end of a phrase.
    nonisolated public static let endOfSpeechSeconds = 0.5
    /// The grace countdown runs only for a pause of at least this long.
    nonisolated public static let countdownMinimumPause: Double = 2
    public static func countsDown(pauseSeconds: Double, countdown: Bool) -> Bool { countdown && pauseSeconds >= countdownMinimumPause }
    public let pauseSeconds: Double
    public let graceSeconds: Double
    /// The silence that ends a turn before any grace: the chosen pause, or the detector's end of speech for Off.
    private var silenceSeconds: Double { max(pauseSeconds, Self.endOfSpeechSeconds) }
    private var lastAudioTime: Double?
    private var lastSpeechTime: Double?
    private var speechDuration = 0.0
    private var hasSpeech = false
    private var committed = false
    public private(set) var healthy = true
    public init(pauseSeconds: Double = 12, countdown: Bool = true) {
        let pause = VoiceTurnPreferences.pauseChoices.contains(pauseSeconds) ? pauseSeconds : 12
        self.pauseSeconds = pause
        graceSeconds = Self.countsDown(pauseSeconds: pause, countdown: countdown) ? 3 : 0
    }
    public mutating func disable() { healthy = false }
    public mutating func keepListening() {
        lastSpeechTime = lastAudioTime
        committed = false
    }
    public mutating func accept(_ frame: VoiceActivityFrame, now: Double) -> Decision {
        guard healthy else { return .unavailable }
        guard frame.audioTime.isFinite, frame.capturedAt.isFinite, frame.duration.isFinite,
              frame.duration > 0, frame.duration <= 0.4,
              now - frame.capturedAt >= -0.05, now - frame.capturedAt <= 0.5,
              lastAudioTime.map({ frame.audioTime > $0 && frame.audioTime - $0 <= 0.4 }) ?? true else {
            healthy = false; return .unavailable
        }
        lastAudioTime = frame.audioTime
        if frame.isSpeech {
            speechDuration += frame.duration
            if speechDuration >= 0.3 { hasSpeech = true }
            lastSpeechTime = frame.audioTime
            committed = false
            return .none
        }
        if !hasSpeech { speechDuration = 0 }
        guard hasSpeech, !committed, let lastSpeechTime else { return .none }
        let silence = frame.audioTime - lastSpeechTime
        guard silence >= silenceSeconds else { return .none }
        if silence >= silenceSeconds + graceSeconds { committed = true; return .send }
        return .countdown(max(1, Int(ceil(silenceSeconds + graceSeconds - silence))))
    }
}
