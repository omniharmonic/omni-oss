#if os(macOS)
import AppKit
import OmniClient
@testable import OmniCore
@testable import OmniUI
import PrismModels
import SwiftUI
import XCTest

private actor SpeakerSamples: SpeakerReviewService {
    let reviews: [SpeakerReview]
    init(_ reviews: [SpeakerReview]) { self.reviews = reviews }
    func speakerReviews() async throws -> SpeakerReviewList { SpeakerReviewList(reviews: reviews) }
    func speakerReview(_ id: String) async throws -> SpeakerReview { reviews.first { $0.id == id }! }
    func speakerClip(_ id: String, rowID: String) async throws -> Data { Data() }
    func answerSpeaker(_ id: String, rowID: String, choice: SpeakerReview.Choice, name: String?, email: String?) async throws -> SpeakerReview { reviews[0] }
}

/// The "Confirm speakers" card and sheet, drawn off-screen from made-up sample data. Written to
/// `OMNI_SNAPSHOT_DIR` (or a temporary folder), never into the committed gallery.
@MainActor
final class SpeakerReviewSnapshotTests: XCTestCase {
    static let sample = SpeakerReview(id: "sr_sample", title: "Ops sync", status: "open", createdAt: Date(timeIntervalSince1970: 1_700_000_000), rows: [
        .init(id: "c1", label: "Speaker 1", seconds: 241, kind: .ask, confidence: "medium", guess: .init(name: "Alex Chen", email: "alex@example.com"),
              reasons: ["Captions name Alex for 55% of the time", "Alex was invited"], quote: "Thanks, everyone, let’s start with the budget.", hasClip: true,
              voice: .init(name: "Alex Chen", email: "alex@example.com", score: 0.71)),
        .init(id: "c2", label: "Speaker 2", seconds: 95, kind: .ask, confidence: "low", guess: nil, reasons: ["No captions overlap this voice"], quote: "I can take that one.", hasClip: true),
        .init(id: "c3", label: "Speaker 3", seconds: 610, kind: .auto, confidence: "high", guess: .init(name: "Sam Rivera")),
        .init(id: "c4", label: "Speaker 4", seconds: 420, kind: .auto, confidence: "high", guess: .init(name: "Bernardo")),
    ], candidates: [.init(name: "Alex Chen", email: "alex@example.com", source: "attendee"), .init(name: "Sam Rivera", source: "attendee"),
                    .init(name: "Jo Park", email: "jo@example.org", source: "attendee"), .init(name: "Lee", source: "caption")],
       answers: ["c2": .init(choice: .other, name: "Jo Park", email: "jo@example.org")])

    func testCardAndReview() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let env = ProcessInfo.processInfo.environment["OMNI_SNAPSHOT_DIR"]
        let root = env.map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory.appendingPathComponent("omni-speaker-snapshots")
        let model = SpeakerReviewsModel(service: SpeakerSamples([Self.sample]), sink: ErrorSink(onSignedOut: {}))
        await model.refresh()
        XCTAssertEqual(model.cards.count, 1)
        for variant in [MacSnapshotTests.Variant(folder: "speakers/light", size: CGSize(width: 640, height: 760), dark: false),
                        MacSnapshotTests.Variant(folder: "speakers/dark", size: CGSize(width: 640, height: 760), dark: true)] {
            var walk = Walk(variant: variant, root: root)
            try await walk.draw("card", size: CGSize(width: 640, height: 140), VStack { SpeakerReviewCard(model: model, review: Self.sample) }.padding())
            try await walk.draw("review", SpeakerReviewView(model: model, id: Self.sample.id))
            try await walk.draw("picker", size: CGSize(width: 420, height: 460), SpeakerPicker(review: Self.sample, row: Self.sample.rows[0], choose: { _, _ in }, cancel: {}))
            XCTAssertEqual(walk.count, 3)
            for name in ["01-card", "02-review", "03-picker"] {
                XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("\(variant.folder)/\(name).png").path))
            }
        }
    }

    func testCardWords() {
        XCTAssertEqual(SpeakerText.cardTitle(Self.sample), "Confirm speakers · Ops sync")
        XCTAssertEqual(SpeakerText.cardLine(Self.sample), "1 speaker to check")
        XCTAssertEqual(SpeakerText.minutes(Self.sample.rows[0]), "4 min spoken")
        let done = Self.sample.with(answer: .init(choice: .skip), for: "c1")
        XCTAssertEqual(SpeakerText.cardLine(done), "3 speakers named · tap to review")
    }
}
#endif
