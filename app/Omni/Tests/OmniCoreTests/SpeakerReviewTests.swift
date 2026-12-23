import Foundation
import XCTest
import OmniClient
import PrismModels
@testable import OmniCore

private func review(_ id: String = "sr_1", created: TimeInterval = 1_000, answers: [String: SpeakerReview.Answer] = [:], status: String = "open") -> SpeakerReview {
    SpeakerReview(id: id, title: "Ops sync", status: status, createdAt: Date(timeIntervalSince1970: created), rows: [
        .init(id: "c1", label: "Speaker 1", seconds: 241, kind: .ask, confidence: "medium", guess: .init(name: "Alex Chen", email: "alex@example.com"), reasons: ["Captions"], quote: "Thanks", hasClip: true),
        .init(id: "c2", label: "Speaker 2", seconds: 20, kind: .ask, confidence: "low", guess: nil),
        .init(id: "c3", label: "Speaker 3", seconds: 600, kind: .auto, confidence: "high", guess: .init(name: "Sam Rivera")),
    ], candidates: [.init(name: "Alex Chen", email: "alex@example.com"), .init(name: "Sam Rivera")], answers: answers)
}

private struct Refused: Error {}

private actor SpeakerFake: SpeakerReviewService {
    var list: [SpeakerReview]
    var answers: [(String, SpeakerReview.Choice, String?, String?)] = []
    var failNext = false
    var clipCalls = 0
    init(_ list: [SpeakerReview]) { self.list = list }
    func failNextAnswer() { failNext = true }
    func speakerReviews() async throws -> SpeakerReviewList { SpeakerReviewList(reviews: list) }
    func speakerReview(_ id: String) async throws -> SpeakerReview {
        guard let r = list.first(where: { $0.id == id }) else { throw Refused() }
        return r
    }
    func speakerClip(_ id: String, rowID: String) async throws -> Data { clipCalls += 1; return Data([1, 2, 3]) }
    func answerSpeaker(_ id: String, rowID: String, choice: SpeakerReview.Choice, name: String?, email: String?) async throws -> SpeakerReview {
        answers.append((rowID, choice, name, email))
        if failNext { failNext = false; throw Refused() }
        let i = list.firstIndex { $0.id == id }!
        let row = list[i].rows.first { $0.id == rowID }!
        let answer = SpeakerReview.Answer(choice: choice, name: choice == .confirm ? row.guess?.name : name, email: choice == .confirm ? row.guess?.email : email, at: Date(timeIntervalSince1970: 5))
        list[i] = list[i].with(answer: answer, for: rowID)
        return list[i]
    }
}

@MainActor
final class SpeakerReviewTests: XCTestCase {
    private func make(_ reviews: [SpeakerReview]) -> (SpeakerReviewsModel, SpeakerFake) {
        let fake = SpeakerFake(reviews)
        return (SpeakerReviewsModel(service: fake, sink: ErrorSink(onSignedOut: {})), fake)
    }

    func testRowWordsAndPending() {
        let r = review()
        XCTAssertEqual(r.pending, 2)
        XCTAssertEqual(r.rows[0].guessLine, "Probably Alex Chen")
        XCTAssertEqual(r.rows[1].guessLine, "Not sure")
        XCTAssertEqual(r.rows[0].minutes, 4)
        XCTAssertEqual(r.rows[1].minutes, 1)
        XCTAssertEqual(r.askRows.map(\.id), ["c1", "c2"])
        XCTAssertEqual(r.autoRows.map(\.id), ["c3"])
    }

    func testRefreshOrdersAskingReviewsFirstAndCountsThem() async {
        let done = review("sr_done", created: 3_000, answers: ["c1": .init(choice: .skip), "c2": .init(choice: .skip)], status: "done")
        let (model, _) = make([done, review("sr_old", created: 1_000), review("sr_new", created: 2_000)])
        await model.refresh()
        XCTAssertEqual(model.phase, .loaded)
        XCTAssertEqual(model.cards.map(\.id), ["sr_new", "sr_old"], "a done review is not a card")
        XCTAssertEqual(model.askingCount, 2)
    }

    /// 2026-12-08: the owner filled in every speaker and the "Confirm speakers" card stayed. Answering
    /// the last asked row takes the card away at once, before omni-meet closes the review, and an
    /// open review with nothing left to ask (or a done one) never shows.
    func testTheCardGoesOnceEveryAskedSpeakerHasAnAnswer() async {
        let answeredOpen = review("sr_answered", answers: ["c1": .init(choice: .confirm, name: "Alex Chen"), "c2": .init(choice: .skip)])
        let (model, _) = make([review("sr_1", created: 2_000), answeredOpen])
        await model.refresh()
        XCTAssertEqual(model.cards.map(\.id), ["sr_1"], "an open review with every row answered is no card")
        let first = await model.answer("sr_1", rowID: "c1", choice: .confirm)
        XCTAssertTrue(first)
        XCTAssertEqual(model.cards.map(\.id), ["sr_1"], "one row still asks")
        let second = await model.answer("sr_1", rowID: "c2", choice: .other, name: "Jo Park")
        XCTAssertTrue(second)
        XCTAssertEqual(model.cards, [], "every asked row answered: the card is gone")
        XCTAssertEqual(model.askingCount, 0)
        await model.refresh()
        XCTAssertEqual(model.cards, [], "and it stays gone after the server is read again")
        await model.present("sr_1")
        XCTAssertNotNil(model.review("sr_1"), "still reachable for corrections through its link")
        XCTAssertEqual(model.cards, [])
    }

    func testQuickPicksOfferTheGuessThenTheInviteesLikeMinutes() {
        let r = SpeakerReview(id: "sr_q", title: "Ops sync", rows: [
            .init(id: "c1", label: "Speaker 1", seconds: 241, kind: .ask, confidence: "medium", guess: .init(name: "Alex Chen", email: "alex@example.com"),
                  voice: .init(name: "Alex Chen", email: "alex@example.com", score: 0.7)),
            .init(id: "c2", label: "Speaker 2", seconds: 20, kind: .ask, confidence: "low", guess: nil),
            .init(id: "c3", label: "Speaker 3", seconds: 600, kind: .auto, confidence: "high", guess: .init(name: "Sam Rivera", email: "sam@example.com")),
        ], candidates: [.init(name: "Bernardo", email: "owner@example.com", source: "owner"),
                        .init(name: "Sam Rivera", email: "sam@example.com", source: "attendee"),
                        .init(name: "Alex Chen", email: "alex@example.com", source: "attendee"),
                        .init(name: "Jo Park", email: "jo@example.org", source: "attendee"),
                        .init(name: "Caption Name", source: "caption")],
            answers: ["c1": .init(choice: .other, name: "Jo Park", email: "jo@example.org")])
        // c2 has no guess: invitees not yet named elsewhere first (Sam is auto-named on c3, Jo answered on c1).
        XCTAssertEqual(r.quickPicks(for: r.rows[1]).map(\.name), ["Bernardo", "Alex Chen", "Sam Rivera", "Jo Park"])
        // c1: its guess first, never twice; a caption-only name is not an invitee.
        XCTAssertEqual(r.quickPicks(for: r.rows[0]).map(\.name), ["Alex Chen", "Bernardo", "Jo Park", "Sam Rivera"])
        XCTAssertEqual(r.quickPicks(for: r.rows[1], limit: 2).count, 2)
        // A review from an older poster (no sources) offers its candidates in order.
        let old = SpeakerReview(id: "sr_o", title: "t", rows: [r.rows[1]], candidates: [.init(name: "A"), .init(name: "B")])
        XCTAssertEqual(old.quickPicks(for: old.rows[0]).map(\.name), ["A", "B"])
    }

    func testConfirmOtherSkipAndReanswer() async {
        let (model, fake) = make([review()])
        await model.refresh()
        let confirmed = await model.answer("sr_1", rowID: "c1", choice: .confirm)
        XCTAssertTrue(confirmed)
        XCTAssertEqual(model.review("sr_1")?.answers["c1"]?.name, "Alex Chen")
        XCTAssertEqual(model.review("sr_1")?.pending, 1)
        let refused = await model.answer("sr_1", rowID: "c2", choice: .confirm)
        XCTAssertFalse(refused, "no guess to confirm")
        let blank = await model.answer("sr_1", rowID: "c2", choice: .other, name: "   ")
        XCTAssertFalse(blank, "other needs a name")
        let other = await model.answer("sr_1", rowID: "c2", choice: .other, name: " Jo Park ", email: " ")
        XCTAssertTrue(other)
        XCTAssertEqual(model.review("sr_1")?.answers["c2"]?.name, "Jo Park")
        XCTAssertEqual(model.review("sr_1")?.pending, 0)
        _ = await model.answer("sr_1", rowID: "c1", choice: .skip)
        XCTAssertEqual(model.review("sr_1")?.answers["c1"]?.choice, .skip)
        let sent = await fake.answers
        XCTAssertEqual(sent.map(\.0), ["c1", "c2", "c1"])
        XCTAssertEqual(sent[1].2, "Jo Park")
        XCTAssertNil(sent[1].3, "an empty email is not sent")
        XCTAssertNil(sent[0].2, "confirm sends no name")
    }

    func testARefusedAnswerIsPutBackWithANotice() async {
        let (model, fake) = make([review()])
        await model.refresh()
        await fake.failNextAnswer()
        let ok = await model.answer("sr_1", rowID: "c1", choice: .confirm)
        XCTAssertFalse(ok)
        XCTAssertNil(model.review("sr_1")?.answers["c1"])
        XCTAssertEqual(model.review("sr_1")?.pending, 2)
        XCTAssertNotNil(model.notice(for: "sr_1"))
        XCTAssertFalse(model.isBusy("sr_1", "c1"))
    }

    func testNotRightOnAnAutoRowDoesNotChangePending() async {
        let (model, _) = make([review()])
        await model.refresh()
        _ = await model.answer("sr_1", rowID: "c3", choice: .other, name: "Jamie")
        XCTAssertEqual(model.review("sr_1")?.answers["c3"]?.name, "Jamie")
        XCTAssertEqual(model.review("sr_1")?.pending, 2)
    }

    func testPresentLoadsAReviewNotListedYetAndClipsAreCached() async {
        let (model, fake) = make([])
        await model.refresh()
        await fake.setList([review("sr_push")])
        await model.present("sr_push")
        XCTAssertEqual(model.presentedID, "sr_push")
        XCTAssertNotNil(model.review("sr_push"))
        _ = await model.clip("sr_push", rowID: "c1")
        let again = await model.clip("sr_push", rowID: "c1")
        XCTAssertEqual(again, Data([1, 2, 3]))
        let calls = await fake.clipCalls
        XCTAssertEqual(calls, 1)
    }

    func testSpeakersLinkOpensNeedsYouAndNamesTheReview() {
        var queue = ExternalNavigationQueue()
        XCTAssertTrue(queue.receive(URL(string: "omni://speakers/sr_0123456789abcdef01234567")!))
        XCTAssertEqual(queue.take(signedIn: true, unlocked: true, navigationReady: true), .needsYou)
        XCTAssertEqual(queue.takeFocusedSpeakers(), "sr_0123456789abcdef01234567")
        XCTAssertNil(queue.takeFocusedSpeakers())
        XCTAssertNil(queue.takeFocusedCard())
        XCTAssertFalse(queue.receive(URL(string: "omni://speakers/a/b")!))
        XCTAssertFalse(queue.receive(URL(string: "omni://speakers/x?y=1")!))
    }
}

extension SpeakerFake {
    func setList(_ reviews: [SpeakerReview]) { list = reviews }
}
