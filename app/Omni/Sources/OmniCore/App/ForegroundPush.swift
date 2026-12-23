import Foundation

/// What a push that arrives while the app is open does (`userNotificationCenter(_:willPresent:)`).
///
/// Only "Confirm speakers" (`OMNI_SPEAKERS`) is shown as a banner in the foreground: it is the one
/// push whose item lives nowhere the owner is likely looking (not in a thread, only at the top of
/// Needs you), and on 2026-12-08 it arrived while he was in the app and went unseen. Every other
/// kind keeps what it did before this existed: nothing is shown in the foreground.
public enum ForegroundPush: Equatable, Sendable {
    /// Show it (banner, list, sound) and refresh the reviews; a tap opens it as usual.
    case banner
    /// Needs you or that very review is already on screen: refresh it, show nothing.
    case refreshOnly
    /// Not shown, as before.
    case unchanged

    public static let speakersCategory = "OMNI_SPEAKERS"

    /// - Parameters:
    ///   - category: the push's `category` (from its payload).
    ///   - id: the review id the push names.
    ///   - needsYouOnScreen: the Needs you screen is the one showing.
    ///   - presentedSpeakerID: the speaker review open in its sheet, if any.
    public static func decide(category: String?, id: String?, needsYouOnScreen: Bool, presentedSpeakerID: String?) -> ForegroundPush {
        guard category == speakersCategory else { return .unchanged }
        if needsYouOnScreen { return .refreshOnly }
        if let id, id == presentedSpeakerID { return .refreshOnly }
        return .banner
    }
}

public extension SessionModel {
    /// Decide what a push arriving in the foreground does, and refresh the speaker reviews for a
    /// "Confirm speakers" push either way (the Needs you badge and Today's row count them).
    func foregroundPush(category: String?, id: String?) -> ForegroundPush {
        let decision = ForegroundPush.decide(category: category, id: id, needsYouOnScreen: needsYouOnScreen,
                                             presentedSpeakerID: speakers?.presentedID)
        if decision != .unchanged, let speakers { Task { await speakers.refresh() } }
        return decision
    }
}
