import XCTest
@testable import OmniCore

/// Captions timed against played audio. Every time is an explicit `now`; nothing reads the wall clock.
final class ReplyCaptionTests: XCTestCase {
    private let passage = "One two three four."

    private func begun(duration: Double?, at now: Double = 10) -> ReplyCaption {
        var caption = ReplyCaption()
        caption.queue(passage)
        caption.begin(passage, duration: duration, at: now)
        return caption
    }

    func testKnownDurationRevealsWordsByPlayedTime() {
        let shown = begun(duration: 2).advanced(playedSeconds: 1, now: 11)
        XCTAssertEqual(shown.spoken, "One two")
        XCTAssertEqual(shown.upcoming, "three four.")
    }

    func testNeverPassesThePlayingPassageBeforeItEnds() {
        var caption = begun(duration: 2)
        XCTAssertEqual(caption.advanced(playedSeconds: 5, now: 15).spokenCount, 3)
        caption.finish(at: 12)
        XCTAssertEqual(caption.spokenCount, 4)
    }

    func testUnknownDurationUsesCharacterRate() {
        // D = 0.065 × 20 = 1.3, so 0.65 s reveals half the characters: "One two".
        let shown = begun(duration: nil).advanced(playedSeconds: nil, now: 10.65)
        XCTAssertEqual(shown.spokenCount, 2)
    }

    func testFinishCalibratesTheRate() {
        var caption = begun(duration: nil)
        caption.finish(at: 12)
        XCTAssertEqual(caption.secondsPerCharacter, 0.0755, accuracy: 1e-9)

        var slow = begun(duration: nil)
        slow.finish(at: 110)
        XCTAssertEqual(slow.secondsPerCharacter, 0.0905, accuracy: 1e-9)
    }

    func testCaptionOnlyMovesForward() {
        let first = begun(duration: 2).advanced(playedSeconds: 1, now: 11)
        XCTAssertEqual(first.spokenCount, 2)
        XCTAssertEqual(first.advanced(playedSeconds: 0.2, now: 11.1).spokenCount, 2)
    }

    /// C10: the device recomputes from the stored caption on every tick. A smaller position (the source
    /// falling back to elapsed time) must not move the shown caption backwards.
    func testRecomputingWithASmallerPositionDoesNotRegress() {
        let stored = begun(duration: 2)
        let shown = stored.advanced(playedSeconds: 1, now: 11)
        XCTAssertEqual(shown.spokenCount, 2)

        let recomputed = stored.advanced(playedSeconds: nil, now: 10.2)
        XCTAssertEqual(recomputed.spokenCount, 0)
        let held = recomputed.keepingProgress(of: shown)
        XCTAssertEqual(held.spokenCount, 2)
        XCTAssertEqual(held.spoken, "One two")

        // A later, larger position still moves it on.
        XCTAssertEqual(stored.advanced(playedSeconds: 1.5, now: 11.5).keepingProgress(of: held).spokenCount, 3)
    }

    func testKeptProgressSurvivesWordsQueuedMidPassage() {
        var stored = begun(duration: 2)
        let shown = stored.advanced(playedSeconds: 1, now: 11)
        stored.queue("Five six.")
        let held = stored.advanced(playedSeconds: nil, now: 10.1).keepingProgress(of: shown)
        XCTAssertEqual(held.spoken, "One two")
        XCTAssertEqual(held.upcoming, "three four. Five six.")
    }

    func testKeptProgressDoesNotCarryIntoANewSpan() {
        var stored = begun(duration: 2)
        let shown = stored.advanced(playedSeconds: 1, now: 11)
        stored.clear()
        stored.queue(passage)
        stored.begin(passage, duration: 2, at: 10)
        XCTAssertEqual(stored.advanced(playedSeconds: 0, now: 10).keepingProgress(of: shown).spokenCount, 0)
    }

    func testQueuedButUnplayedSentencesAreUpcoming() {
        var caption = ReplyCaption()
        caption.queue("First one.")
        caption.queue("Second one.")
        caption.begin("First one.", duration: 1, at: 0)
        caption.finish(at: 1)
        XCTAssertEqual(caption.spoken, "First one.")
        XCTAssertEqual(caption.upcoming, "Second one.")
    }

    func testPassageNotInTheQueueIsAppended() {
        var caption = ReplyCaption()
        caption.begin("Extra words here", duration: nil, at: 0)
        caption.finish(at: 1)
        XCTAssertEqual(caption.words, ["Extra", "words", "here"])
        XCTAssertEqual(caption.spokenCount, 3)
    }

    func testClearKeepsTheRate() {
        var caption = begun(duration: nil)
        caption.finish(at: 12)
        let rate = caption.secondsPerCharacter
        XCTAssertNotEqual(rate, ReplyCaption.initialSecondsPerCharacter)
        caption.clear()
        XCTAssertEqual(caption.words, [])
        XCTAssertEqual(caption.spokenCount, 0)
        XCTAssertEqual(caption.secondsPerCharacter, rate)
    }

    func testAdvanceWithoutASpanIsInert() {
        var caption = ReplyCaption()
        caption.queue("a b")
        XCTAssertEqual(caption.advanced(playedSeconds: 9, now: 9), caption)
    }
}
