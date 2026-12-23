import Foundation
import OmniCore
#if os(iOS)
import UIKit
#endif

/// Keeps the iPhone or iPad from auto-locking, and the Mac from idle-sleeping, while a voice session is
/// listening, working or speaking. A hands-free conversation has no touches, so the system's idle timer would lock the
/// device mid-reply; the app then leaves the foreground and voice is (deliberately) cancelled,
/// which sounds like Omni just stopped talking. Off and paused sessions release it, so the
/// device locks as usual. Nothing here keeps capture alive in the background.
@MainActor final class VoiceScreenAwake {
    static let shared = VoiceScreenAwake { on in
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = on
        #else
        MacAwake.set(on)
        #endif
    }
    private var holders = Set<UUID>()
    private let apply: @MainActor (Bool) -> Void
    init(apply: @escaping @MainActor (Bool) -> Void) { self.apply = apply }

    /// Whether a session in this state needs the screen kept on.
    nonisolated static func keepsAwake(_ state: VoiceConversation.State) -> Bool {
        switch state {
        case .off, .paused: false
        case .preparing, .listening, .transcribing, .answering, .speaking: true
        }
    }
    /// One voice control reports its session's state. The screen stays on while any control needs it.
    func update(_ holder: UUID, state: VoiceConversation.State) { set(holder, Self.keepsAwake(state)) }
    func release(_ holder: UUID) { set(holder, false) }
    private func set(_ holder: UUID, _ on: Bool) {
        let before = !holders.isEmpty
        if on { holders.insert(holder) } else { holders.remove(holder) }
        let after = !holders.isEmpty
        if before != after { apply(after) }
    }
}

#if os(macOS)
/// The Mac's version: a power assertion that keeps the display (and so the Mac) from idle-sleeping while a voice
/// conversation is live, held at most once and released when the last session pauses or ends. `ProcessInfo`
/// activities need no entitlement (the Mac app is not sandboxed, and a sandboxed app would not need one either).
/// Closing the lid or choosing Sleep still sleeps the Mac.
@MainActor final class MacAwake {
    static let shared = MacAwake()
    static func set(_ on: Bool) { shared.set(on) }
    private let begin: @MainActor () -> any NSObjectProtocol
    private let end: @MainActor (any NSObjectProtocol) -> Void
    private var activity: (any NSObjectProtocol)?
    var isHeld: Bool { activity != nil }
    init(begin: @escaping @MainActor () -> any NSObjectProtocol = {
            ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .idleSystemSleepDisabled], reason: "Omni voice conversation")
         },
         end: @escaping @MainActor (any NSObjectProtocol) -> Void = { ProcessInfo.processInfo.endActivity($0) }) {
        self.begin = begin; self.end = end
    }
    func set(_ on: Bool) {
        if on {
            guard activity == nil else { return }
            activity = begin()
        } else if let held = activity {
            end(held); activity = nil
        }
    }
}
#endif
