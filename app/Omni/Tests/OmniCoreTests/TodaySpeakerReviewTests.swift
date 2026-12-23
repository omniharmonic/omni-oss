import Foundation
@testable import OmniCore
import PrismModels
import PrismTransport
import XCTest

/// The scripted gateway with the speaker-review routes.
final class SpeakingFakeService: FakeService, SpeakerReviewService, @unchecked Sendable {
    private let speakerLock = NSLock()
    private var _reviews: [SpeakerReview] = []
    private var _failure: (any Error)?
    var reviews: [SpeakerReview] {
        get { speakerLock.withLock { _reviews } }
        set { speakerLock.withLock { _reviews = newValue } }
    }
    /// When set, listing the reviews fails with it.
    var listFailure: (any Error)? {
        get { speakerLock.withLock { _failure } }
        set { speakerLock.withLock { _failure = newValue } }
    }
    func speakerReviews() async throws -> SpeakerReviewList {
        if let listFailure { throw listFailure }
        return SpeakerReviewList(reviews: reviews)
    }
    func speakerReview(_ id: String) async throws -> SpeakerReview {
        guard let r = reviews.first(where: { $0.id == id }) else { throw PrismError.invalidRequest("no such review") }
        return r
    }
    func speakerClip(_ id: String, rowID: String) async throws -> Data { Data() }
    func answerSpeaker(_ id: String, rowID: String, choice: SpeakerReview.Choice, name: String?, email: String?) async throws -> SpeakerReview {
        speakerLock.withLock {
            let i = _reviews.firstIndex { $0.id == id }!
            _reviews[i] = _reviews[i].with(answer: .init(choice: choice, name: name, email: email), for: rowID)
            return _reviews[i]
        }
    }
}

/// Today's "Needs you" section names a "Confirm speakers" review that still asks something, and
/// Needs you says when the reviews could not be read. Before this, Today said "Nothing needs a
/// decision." while a review waited, and a failed read left the card silently absent (2026-12-08:
/// the owner did not find the card after a recorded meeting). Made-up sample data only.
@MainActor
final class TodaySpeakerReviewTests: XCTestCase {
    /// The shape of that night's review: two rows to check without a guess, one named automatically.
    static let asking = SpeakerReview(id: "sr_today", title: "Ops sync", status: "open", createdAt: Date(timeIntervalSince1970: 1_700_000_000), rows: [
        .init(id: "c1", label: "Speaker 1", seconds: 29, kind: .ask, confidence: "low", guess: nil, reasons: ["No captions or voice match for this speaker"], quote: "I can take that one.", hasClip: true),
        .init(id: "c2", label: "Speaker 2", seconds: 14, kind: .auto, confidence: "high", guess: .init(name: "Sam Rivera", email: "sam@example.com")),
        .init(id: "c3", label: "Speaker 3", seconds: 10, kind: .ask, confidence: "low", guess: nil, hasClip: true),
    ], candidates: [.init(name: "Sam Rivera", email: "sam@example.com")])

    private func make(_ reviews: [SpeakerReview] = []) -> (SessionModel, SpeakingFakeService) {
        let service = SpeakingFakeService()
        service.todays(.success(Fixture.today()))
        service.pending(.success([]))
        service.reviews = reviews
        return (SessionModel(service: service, sleep: noSleep) {}, service)
    }

    func testTodayListsAReviewThatStillAsksAndIsNotClear() async throws {
        let (session, _) = make([Self.asking])
        XCTAssertTrue(session.todayNeedsYou.isClear, "nothing is read yet")
        await session.refreshToday()
        XCTAssertTrue(session.today.hasContent)
        XCTAssertEqual(session.todayNeedsYou.approvalIDs, [])
        XCTAssertEqual(session.todayNeedsYou.speakerReviews.map(\.id), ["sr_today"], "Today reads the speaker reviews itself")
        XCTAssertFalse(session.todayNeedsYou.isClear, "Today must not say \"Nothing needs a decision.\" while a review asks")
        XCTAssertEqual(session.todayNeedsYou.speakerReviews.count, session.speakers?.askingCount, "the same reviews the Needs you badge counts")
    }

    func testAnAnsweredReviewLeavesTodayClear() async throws {
        let (session, _) = make([Self.asking])
        await session.refreshToday()
        let speakers = try XCTUnwrap(session.speakers)
        let first = await speakers.answer("sr_today", rowID: "c1", choice: .skip)
        XCTAssertTrue(first)
        XCTAssertFalse(session.todayNeedsYou.isClear, "one row is still unanswered")
        let second = await speakers.answer("sr_today", rowID: "c3", choice: .other, name: "Jo Park")
        XCTAssertTrue(second)
        XCTAssertTrue(session.todayNeedsYou.isClear, "every asked row has an answer")
        XCTAssertEqual(speakers.cards.count, 0, "and it leaves Needs you too (2026-12-08)")
        XCTAssertEqual(speakers.askingCount, 0)
    }

    func testTheVisibleRefreshOnTodayReadsSpeakerReviews() async throws {
        let (session, service) = make()
        await session.refreshToday()
        XCTAssertTrue(session.todayNeedsYou.isClear)
        service.reviews = [Self.asking]        // posted while Today is on screen, the change notice missed
        session.destination = .today
        await session.refreshVisible()
        XCTAssertEqual(session.todayNeedsYou.speakerReviews.map(\.id), ["sr_today"])
    }

    func testAServerWithoutTheRoutesShowsOnlyDrafts() async throws {
        let service = FakeService()
        service.todays(.success(Fixture.today()))
        let session = SessionModel(service: service, sleep: noSleep) {}
        XCTAssertNil(session.speakers)
        await session.refreshToday()
        XCTAssertTrue(session.todayNeedsYou.isClear)
    }

    func testAFailedReadOfTheReviewsIsSaidInNeedsYou() async throws {
        let (session, service) = make()
        service.listFailure = PrismError.unreachable("offline")
        await session.approvals.refresh()
        await session.speakers?.refresh()
        XCTAssertNotNil(session.speakers?.phase.failure)
        XCTAssertNotNil(session.needsYouFailure, "Needs you shows the failure instead of silently leaving the card out")
        service.listFailure = nil
        await session.speakers?.refresh()
        XCTAssertEqual(session.speakers?.cards.map(\.id), [])
        XCTAssertNil(session.speakers?.phase.failure)
    }
}
