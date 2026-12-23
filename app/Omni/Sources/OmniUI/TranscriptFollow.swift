import SwiftUI

/// Where a scroll view stands, in the numbers that decide whether it is at its end.
struct ScrollSpot: Equatable {
    /// The bottom edge of what is on screen, in content coordinates.
    var bottom: CGFloat
    /// The end of the content, in the same coordinates.
    var end: CGFloat
    var height: CGFloat

    init(bottom: CGFloat, end: CGFloat, height: CGFloat) {
        self.bottom = bottom; self.end = end; self.height = height
    }

    init(_ geometry: ScrollGeometry) {
        self.init(bottom: geometry.bounds.maxY.rounded(), end: (geometry.contentSize.height + geometry.contentInsets.bottom).rounded(), height: geometry.bounds.height.rounded())
    }

    var distance: CGFloat { end - bottom }
}

/// Whether a conversation keeps its end in view as it grows.
///
/// It does until the reader scrolls up, and again once they are back at the end. Only the reader's
/// own scrolling counts: an answer growing, the keyboard taking room, or a page still laying itself
/// out moves the end away from the screen without anybody having asked to leave it.
struct TranscriptFollow: Equatable {
    private(set) var following = true
    /// Close enough to the end to count as there (about two lines).
    static let slack: CGFloat = 40

    /// - Parameter byReader: a finger or a trackpad is scrolling (or its scroll is still running out).
    mutating func moved(from old: ScrollSpot, to new: ScrollSpot, byReader: Bool) {
        if new.distance <= Self.slack {
            following = true
        } else if new.height == old.height, new.bottom < old.bottom, new.end == old.end || (byReader && new.end > old.end) {
            // Up, and the page did not change (a mouse wheel, a key, VoiceOver) — or it grew under a
            // reader who is scrolling, mid-answer.
            following = false
        }
    }

    /// Go to the end and stay there (a message was sent, or the button was pressed).
    mutating func resume() { following = true }
}
