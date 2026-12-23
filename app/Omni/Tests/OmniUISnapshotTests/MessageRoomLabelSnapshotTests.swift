#if os(macOS)
import AppKit
import OmniClient
@testable import OmniCore
@testable import OmniUI
import SwiftUI
import XCTest

/// A message draft names its room ("Book Club on WhatsApp") with the room id still
/// listed. Sample data only; pictures go to a temporary folder (or `OMNI_SNAPSHOT_DIR`), never
/// into the committed gallery.
@MainActor
final class MessageRoomLabelSnapshotTests: XCTestCase {
    var root: URL {
        if let custom = ProcessInfo.processInfo.environment["OMNI_SNAPSHOT_DIR"], !custom.isEmpty { return URL(fileURLWithPath: custom) }
        return FileManager.default.temporaryDirectory.appendingPathComponent("omni-room-label-snapshots")
    }

    func testAMessageDraftShowsTheRoomByName() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        for (name, label) in [("message-room-label/labelled", true), ("message-room-label/unlabelled", false)] {
            let service = SampleService()
            var row = SampleService.draft("msg1", thread: "", kind: "message", payload: ["roomId": "!roomBookClubTest002:localhost", "body": "Running ten minutes late, see you at 7."])
            row["threadId"] = NSNull()
            row["summary"] = "Reply in the council chat"
            if label { row["roomLabel"] = ["title": "Book Club", "platform": "whatsapp", "label": "Book Club on WhatsApp"] }
            service.addApproval(row)
            let session = SessionModel(service: service) {}
            await session.approvals.refresh()
            let card = try XCTUnwrap(session.approvals.card(for: "msg1"))
            XCTAssertEqual(card.content.headline, label ? "Message to Book Club on WhatsApp" : "Message to !roomBookClubTest002:localhost")
            var walk = Walk(variant: .init(folder: name, size: CGSize(width: 420, height: 520), dark: false), root: root)
            try await walk.draw("card", settle: .milliseconds(300), ApprovalCardView(center: session.approvals, id: "msg1").padding(16).frame(maxHeight: .infinity, alignment: .top))
            XCTAssertEqual(walk.count, 1)
        }
    }
}
#endif
