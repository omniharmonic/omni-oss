import Foundation

/// Where reply audio comes out, as far as it matters for listening while Omni speaks.
///
/// Talking over Omni depends on echo cancellation: the system removes Omni's own voice from the
/// microphone using the audio it is about to play as the reference. That works when the device
/// plays the sound itself (its speaker, wired or Bluetooth headphones, a USB interface). It does not
/// when the sound is sent on to a far speaker with a long or unknown delay (AirPlay, a television
/// over HDMI or DisplayPort, a car, a line out to an amplifier): the microphone then hears Omni late,
/// uncancelled, and Omni would interrupt itself. For those routes, and for an output this app cannot
/// name (a virtual or aggregate device, whose delay is unknown), voice falls back to tapping the
/// circle to cut in, and says so.
public enum VoiceOutputRoute: String, Sendable, CaseIterable {
    case builtIn, headphones, bluetooth, usb, airPlay, display, car, lineOut, unknown

    /// Whether the microphone may stay live while Omni speaks through this route.
    public var allowsTalkingOver: Bool {
        switch self {
        case .builtIn, .headphones, .bluetooth, .usb: true
        case .airPlay, .display, .car, .lineOut, .unknown: false
        }
    }
    /// What the screen says when talking over Omni is not used on this route.
    public var talkOverNote: String? {
        switch self {
        case .airPlay: "Omni can't hear you over AirPlay."
        case .display: "Omni can't hear you over a TV or monitor speaker."
        case .car: "Omni can't hear you over the car's speakers."
        case .lineOut: "Omni can't hear you over an external speaker."
        case .unknown: "Omni can't hear you over this speaker."
        case .builtIn, .headphones, .bluetooth, .usb: nil
        }
    }
    /// The note for this route when the setting is on; nil when talking over Omni can be used.
    public static func talkOverUnavailable(on route: VoiceOutputRoute) -> String? {
        route.allowsTalkingOver ? nil : route.talkOverNote
    }
}
