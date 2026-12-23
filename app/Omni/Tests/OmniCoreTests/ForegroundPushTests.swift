import Foundation
@testable import OmniCore
import PrismModels
import XCTest

/// A "Confirm speakers" push that arrives while the app is open is shown as a banner unless Needs
/// you or that review is already on screen (then it only refreshes). Every other push kind keeps
/// its old foreground behaviour: not shown. (2026-12-08: the push arrived while the owner was in the
/// app and showed nothing.)
@MainActor
final class ForegroundPushTests: XCTestCase {
    func testOnlySpeakerPushesAreShownInTheForeground() {
        XCTAssertEqual(ForegroundPush.decide(category: "OMNI_SPEAKERS", id: "sr_1", needsYouOnScreen: false, presentedSpeakerID: nil), .banner)
        for other in ["OMNI_APPROVAL", "OMNI_THREAD", "OMNI_CARD", "SOMETHING_NEW", nil] as [String?] {
            XCTAssertEqual(ForegroundPush.decide(category: other, id: "x", needsYouOnScreen: false, presentedSpeakerID: nil), .unchanged, "\(other ?? "nil")")
            XCTAssertEqual(ForegroundPush.decide(category: other, id: "x", needsYouOnScreen: true, presentedSpeakerID: "x"), .unchanged, "\(other ?? "nil")")
        }
    }

    func testAlreadyOnScreenOnlyRefreshes() {
        XCTAssertEqual(ForegroundPush.decide(category: "OMNI_SPEAKERS", id: "sr_1", needsYouOnScreen: true, presentedSpeakerID: nil), .refreshOnly)
        XCTAssertEqual(ForegroundPush.decide(category: "OMNI_SPEAKERS", id: "sr_1", needsYouOnScreen: false, presentedSpeakerID: "sr_1"), .refreshOnly)
        XCTAssertEqual(ForegroundPush.decide(category: "OMNI_SPEAKERS", id: "sr_2", needsYouOnScreen: false, presentedSpeakerID: "sr_1"), .banner,
                       "another review open in its sheet is not this one")
    }

    func testTheSessionDecidesFromWhatIsOnScreenAndRefreshesTheReviews() async throws {
        let service = SpeakingFakeService()
        service.todays(.success(Fixture.today()))
        let session = SessionModel(service: service, sleep: noSleep) {}
        let speakers = try XCTUnwrap(session.speakers)
        session.destination = .today
        service.reviews = [TodaySpeakerReviewTests.asking]

        XCTAssertEqual(session.foregroundPush(category: "OMNI_SPEAKERS", id: "sr_today"), .banner)
        for _ in 0..<500 where speakers.cards.isEmpty { await Task.yield() }
        XCTAssertEqual(speakers.cards.map(\.id), ["sr_today"], "the push refreshes the reviews (badge, Today's row)")

        session.needsYouOnScreen = true
        XCTAssertEqual(session.foregroundPush(category: "OMNI_SPEAKERS", id: "sr_today"), .refreshOnly)
        session.needsYouOnScreen = false
        speakers.presentedID = "sr_today"
        XCTAssertEqual(session.foregroundPush(category: "OMNI_SPEAKERS", id: "sr_today"), .refreshOnly)
        XCTAssertEqual(session.foregroundPush(category: "OMNI_APPROVAL", id: "apr_1"), .unchanged)
    }

    func testAServerWithoutTheRoutesStillShowsTheBanner() {
        let session = SessionModel(service: FakeService(), sleep: noSleep) {}
        XCTAssertNil(session.speakers)
        XCTAssertEqual(session.foregroundPush(category: "OMNI_SPEAKERS", id: "sr_1"), .banner)
    }
}
