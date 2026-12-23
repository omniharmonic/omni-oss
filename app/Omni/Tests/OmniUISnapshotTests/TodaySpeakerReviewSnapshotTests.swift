#if os(macOS)
import AppKit
import OmniClient
@testable import OmniCore
@testable import OmniUI
import PrismModels
import PrismTransport
import SwiftUI
import XCTest

/// The sample gateway with the speaker-review routes.
private final class SpeakingSampleService: SampleService, SpeakerReviewService, @unchecked Sendable {
    var reviews: [SpeakerReview] = []
    func speakerReviews() async throws -> SpeakerReviewList { SpeakerReviewList(reviews: reviews) }
    func speakerReview(_ id: String) async throws -> SpeakerReview {
        guard let r = reviews.first(where: { $0.id == id }) else { throw PrismError.unreachable("sample") }
        return r
    }
    func speakerClip(_ id: String, rowID: String) async throws -> Data { Data() }
    func answerSpeaker(_ id: String, rowID: String, choice: SpeakerReview.Choice, name: String?, email: String?) async throws -> SpeakerReview {
        let i = reviews.firstIndex { $0.id == id }!
        reviews[i] = reviews[i].with(answer: .init(choice: choice, name: name, email: email), for: rowID)
        return reviews[i]
    }
}

/// Today draws a "Confirm speakers" review that still asks something, loading it by itself (the
/// model behaviour is in OmniCoreTests/TodaySpeakerReviewTests). Made-up sample data only.
@MainActor
final class TodaySpeakerReviewSnapshotTests: XCTestCase {
    /// The shape of that night's review: two rows to check without a guess, one named automatically.
    static let asking = SpeakerReview(id: "sr_today", title: "Ops sync", status: "open", createdAt: Date(timeIntervalSince1970: 1_700_000_000), rows: [
        .init(id: "c1", label: "Speaker 1", seconds: 29, kind: .ask, confidence: "low", guess: nil, reasons: ["No captions or voice match for this speaker"], quote: "I can take that one.", hasClip: true),
        .init(id: "c2", label: "Speaker 2", seconds: 14, kind: .auto, confidence: "high", guess: .init(name: "Sam Rivera", email: "sam@example.com")),
        .init(id: "c3", label: "Speaker 3", seconds: 10, kind: .ask, confidence: "low", guess: nil, hasClip: true),
    ], candidates: [.init(name: "Sam Rivera", email: "sam@example.com")])

    func testTodayDrawsTheRow() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let env = ProcessInfo.processInfo.environment["OMNI_SNAPSHOT_DIR"]
        let root = env.map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory.appendingPathComponent("omni-today-speakers-snapshots")
        let service = SpeakingSampleService()
        service.reviews = [Self.asking]
        let session = SessionModel(service: service) {}
        var walk = Walk(variant: .init(folder: "today-speakers/light", size: CGSize(width: 420, height: 760), dark: false), root: root)
        try await walk.draw("today", settle: .milliseconds(900), NavigationStack { TodayView(session: session) })
        XCTAssertEqual(walk.count, 1)
        XCTAssertEqual(session.todayNeedsYou.speakerReviews.map(\.id), ["sr_today"], "the screen's own .task read them")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("today-speakers/light/01-today.png").path))
    }
}
#endif
