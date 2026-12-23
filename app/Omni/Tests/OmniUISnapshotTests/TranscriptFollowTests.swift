@testable import OmniUI
import XCTest

final class TranscriptFollowTests: XCTestCase {
    private func spot(_ bottom: CGFloat, of end: CGFloat, height: CGFloat = 600) -> ScrollSpot {
        ScrollSpot(bottom: bottom, end: end, height: height)
    }

    func testAGrowingAnswerIsFollowed() {
        var follow = TranscriptFollow()
        follow.moved(from: spot(1000, of: 1000), to: spot(1000, of: 1300), byReader: false)
        XCTAssertTrue(follow.following, "the end moved away; nobody scrolled")
    }

    func testScrollingUpStopsFollowingEvenWhileTheAnswerGrows() {
        var follow = TranscriptFollow()
        follow.moved(from: spot(1000, of: 1000), to: spot(900, of: 1020), byReader: true)
        XCTAssertFalse(follow.following)
        follow.moved(from: spot(900, of: 1020), to: spot(900, of: 1400), byReader: false)
        XCTAssertFalse(follow.following, "what is being read stays still")
        follow.moved(from: spot(900, of: 1400), to: spot(1390, of: 1400), byReader: true)
        XCTAssertTrue(follow.following, "back at the end")
    }

    func testTheKeyboardAndAShrinkingPageAreNotTheReader() {
        var follow = TranscriptFollow()
        follow.moved(from: spot(1000, of: 1000, height: 600), to: spot(700, of: 1000, height: 300), byReader: false)
        XCTAssertTrue(follow.following)
        follow.moved(from: spot(1000, of: 1000), to: spot(800, of: 900), byReader: false)
        XCTAssertTrue(follow.following)
    }

    func testAPageLayingItselfOutIsNotTheReader() {
        // As an iPhone reports a long conversation opening: the text wraps, and the spot jumps with it.
        var follow = TranscriptFollow()
        follow.moved(from: spot(1938, of: 1938, height: 549), to: spot(1837, of: 2132, height: 549), byReader: false)
        XCTAssertTrue(follow.following)
    }

    func testSendingGoesBackToTheEnd() {
        var follow = TranscriptFollow()
        follow.moved(from: spot(1000, of: 1000), to: spot(400, of: 1000), byReader: false)
        follow.resume()
        XCTAssertTrue(follow.following)
    }
}
