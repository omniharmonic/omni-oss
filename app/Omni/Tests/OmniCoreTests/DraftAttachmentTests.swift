import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import OmniClient
@testable import OmniCore
import PrismTransport
import UniformTypeIdentifiers
import XCTest

/// Files on an email draft: listed by name and size, opened only from bytes that hash to the
/// sha256 the draft's digest covers, removable in the edit sheet (a new payload, a new digest).
@MainActor
final class DraftAttachmentTests: XCTestCase {
    static let invoice = Data("%PDF-1.7\nthe invoice\n%%EOF\n".utf8)
    static let terms = Data("%PDF-1.7\nthe terms\n%%EOF\n".utf8)

    static func sha(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func fact(_ letter: Character, _ name: String, _ data: Data) -> DraftAttachment {
        DraftAttachment(id: "da_" + String(repeating: letter, count: 22), name: name, mime: "application/pdf", size: data.count, sha256: sha(data))
    }

    static let a = fact("A", "Invoice 2026-12.pdf", invoice)
    static let b = fact("B", "Terms.pdf", terms)

    static func any(_ f: DraftAttachment) -> [String: Any] {
        ["id": f.id, "name": f.name, "mime": f.mime, "size": f.size, "sha256": f.sha256]
    }

    func email(_ files: [DraftAttachment], id: String = "apr_att", attachments raw: Any? = nil) -> Approval {
        var payload: [String: Any] = ["to": ["kevin@example.com"], "subject": "Invoice", "body": "Attached."]
        if !files.isEmpty { payload["attachments"] = files.map(Self.any) }
        if let raw { payload["attachments"] = raw }
        return Fixture.approval(id, kind: "email", payload: payload)
    }

    func testAttachmentsAreParsedStrictlyAndKeepTheDigest() {
        let approval = email([Self.a, Self.b])
        XCTAssertEqual(approval.emailAttachments, [Self.a, Self.b])
        XCTAssertTrue(approval.digestMatchesPayload, "the facts round-trip through JSON without changing the digest")
        // The size is an integer in the canonical JSON the digest is computed from.
        XCTAssertTrue(ApprovalDigest.canonicalJSON(kind: "email", payload: approval.payload).contains("\"size\":\(Self.invoice.count)}"))

        // Anything that is not a complete fact is not an attachment this build will offer to open…
        let fact = Self.any(Self.a)
        let bads: [Any] = [
            [fact.filter { $0.key != "sha256" }],
            [fact.merging(["path": "/etc/passwd"]) { _, new in new }],
            [fact.merging(["sha256": "XYZ"]) { _, new in new }],
            [fact.merging(["id": "../../x"]) { _, new in new }],
            [fact.merging(["size": 0]) { _, new in new }],
            [fact, fact],
            [Self.a.id],
            "invoice.pdf",
            [Any](),
        ]
        for bad in bads {
            let odd = email([], attachments: bad)
            XCTAssertEqual(odd.emailAttachments, [])
            // …and it is still on the card, raw: nothing rides along unseen.
            let content = ApprovalContent(odd)
            XCTAssertEqual(content.attachments, [])
            XCTAssertTrue(content.fields.contains { $0.key == "attachments" }, "\(bad)")
        }
        // Another kind never has email attachments.
        XCTAssertEqual(Fixture.approval("apr_msg", kind: "message", payload: ["roomId": "!r:x", "body": "b", "attachments": [fact]]).emailAttachments, [])
    }

    func testTheCardListsEachFileOnceAndNotAsARawField() {
        let content = ApprovalContent(email([Self.a, Self.b]))
        XCTAssertEqual(content.attachments.map(\.name), ["Invoice 2026-12.pdf", "Terms.pdf"])
        XCTAssertFalse(content.fields.contains { $0.key == "attachments" })
        XCTAssertEqual(content.body, "Attached.")
        XCTAssertEqual(DraftAttachmentFiles.kindLabel(Self.a), "PDF")
        XCTAssertTrue(DraftAttachmentFiles.detail(Self.a).hasPrefix("PDF · "))
        XCTAssertEqual(DraftAttachmentFiles.count(1), "1 attachment")
        XCTAssertEqual(DraftAttachmentFiles.count(2), "2 attachments")
        XCTAssertEqual(ApprovalContent(email([])).attachments, [])
    }

    func testEditingCanOnlyRemoveAndThatChangesThePayload() throws {
        let approval = email([Self.a, Self.b])
        var draft = try XCTUnwrap(ApprovalDraft(approval))
        XCTAssertEqual(draft.attachments, [Self.a, Self.b])
        XCTAssertFalse(draft.hasChanges)
        XCTAssertEqual(draft.payload, approval.payload, "an untouched draft sends back exactly what was shown")

        draft.removeAttachment(Self.b.id)
        XCTAssertTrue(draft.hasChanges)
        XCTAssertEqual(DraftAttachment.list(in: draft.payload), [Self.a])
        XCTAssertNotEqual(ApprovalDigest.digest(kind: "email", payload: draft.payload), approval.digest)
        draft.removeAttachment(Self.a.id)
        XCTAssertNil(draft.payload["attachments"], "the last file removed leaves a plain email")
        XCTAssertEqual(draft.payload["body"]?.stringValue, "Attached.")
        draft.removeAttachment("da_unknown")
        XCTAssertEqual(draft.attachments, [])

        // A list this build could not read is passed back untouched (the server decides).
        var odd = try XCTUnwrap(ApprovalDraft(email([], attachments: [Self.a.id])))
        odd.fields[0].text = "New subject"
        XCTAssertEqual(odd.payload["attachments"], .array([.string(Self.a.id)]))
    }

    func testAFileIsOpenedOnlyFromTheCopyTheDraftNames() async throws {
        let service = FakeService()
        let approval = email([Self.a, Self.b])
        let center = ApprovalCenter(service: service, sink: ErrorSink {})
        center.ingest([approval])

        service.attachmentData[Self.a.id] = Self.invoice
        let opened = await center.attachmentFile(approval.id, attachment: Self.a)
        let url = try XCTUnwrap(opened)
        XCTAssertEqual(try Data(contentsOf: url), Self.invoice)
        XCTAssertEqual(url.lastPathComponent, "Invoice 2026-12.pdf")
        XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, Self.a.sha256)
        XCTAssertNil(center.card(for: approval.id)?.notice)

        // The service says the bytes are not the approved ones: nothing is written, and the card says so.
        service.attachmentError[Self.b.id] = OmniError.localDigestMismatch(approvalId: approval.id)
        let refused = await center.attachmentFile(approval.id, attachment: Self.b)
        XCTAssertNil(refused)
        XCTAssertEqual(center.card(for: approval.id)?.notice?.tone, .failure)
        XCTAssertTrue(center.card(for: approval.id)?.notice?.text.contains("not the one this draft names") ?? false)

        // A file that is not on this draft is never asked for.
        let foreign = Self.fact("C", "Other.pdf", Data("%PDF-other".utf8))
        let before = service.attachmentCalls.count
        let nothing = await center.attachmentFile(approval.id, attachment: foreign)
        XCTAssertNil(nothing)
        XCTAssertEqual(service.attachmentCalls.count, before)
        DraftAttachmentFiles.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testTheNameOnDiskCannotLeaveItsFolder() {
        for (name, expected) in [
            ("../../etc/passwd.pdf", "_._.._etc_passwd.pdf"),
            ("a:b\\c.pdf", "a_b_c.pdf"),
            (".hidden.pdf", "_hidden.pdf"),
            ("line\nbreak.pdf", "line_break.pdf"),
            ("Rechnung Müller №7.pdf", "Rechnung Müller №7.pdf"),
        ] {
            let file = DraftAttachment(id: Self.a.id, name: name, mime: "application/pdf", size: 1, sha256: Self.a.sha256)
            XCTAssertEqual(DraftAttachmentFiles.fileName(for: file), expected)
            XCTAssertFalse(DraftAttachmentFiles.fileName(for: file).contains("/"))
        }
    }

    // MARK: Adding files from the card (the edit sheet's tray)

    private static func folder() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("omni-draft-add-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func file(_ name: String, bytes: Int, in folder: URL) -> URL {
        let url = folder.appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: Data(repeating: 0x41, count: bytes))
        return url
    }

    private func settle(_ tray: AttachmentTray) async {
        for _ in 0..<200 where tray.isUploading { try? await Task.sleep(for: .milliseconds(10)) }
    }

    func testAddedUploadsAreNamedByIdAfterTheFilesTheDraftHas() throws {
        let approval = email([Self.a])
        var draft = try XCTUnwrap(ApprovalDraft(approval))
        XCTAssertTrue(draft.takesAttachments)
        XCTAssertEqual(draft.room, .init(count: 4, bytes: 18_000_000 - Self.invoice.count))
        draft.added = [OmniUpload(id: FakeService.uploadID(1), name: "Terms.pdf", mime: "application/pdf", size: 9, kind: "file")]
        XCTAssertTrue(draft.hasChanges)
        // The file it had goes back whole; the new one is only an upload id (the server reads the rest from the bytes).
        XCTAssertEqual(draft.payload["attachments"], .array([Self.a.json, .object(["id": .string(FakeService.uploadID(1))])]))
        XCTAssertNotEqual(ApprovalDigest.digest(kind: "email", payload: draft.payload), approval.digest)
        // Removing what it had frees room, and the added one alone is still sent.
        draft.removeAttachment(Self.a.id)
        XCTAssertEqual(draft.room, .init(count: 5, bytes: 18_000_000))
        XCTAssertEqual(draft.payload["attachments"], .array([.object(["id": .string(FakeService.uploadID(1))])]))

        // A plain email takes its first file; other kinds, and a list this build cannot read, take none.
        var plain = try XCTUnwrap(ApprovalDraft(email([])))
        XCTAssertTrue(plain.takesAttachments)
        plain.added = draft.added
        XCTAssertEqual(plain.payload["attachments"], .array([.object(["id": .string(FakeService.uploadID(1))])]))
        var message = try XCTUnwrap(ApprovalDraft(Fixture.approval("apr_msg", kind: "message", payload: ["roomId": "!r:x", "body": "b"])))
        XCTAssertFalse(message.takesAttachments)
        message.added = draft.added
        XCTAssertNil(message.payload["attachments"], "a message draft never gains a file")
        var odd = try XCTUnwrap(ApprovalDraft(email([], attachments: [Self.a.id])))
        XCTAssertFalse(odd.takesAttachments)
        odd.added = draft.added
        XCTAssertEqual(odd.payload["attachments"], .array([.string(Self.a.id)]))
    }

    func testTheTrayCountsAgainstTheDraftAndSaysTheNumbers() async throws {
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = FakeService()
        let center = ApprovalCenter(service: service, sink: ErrorSink {})
        let tray = center.makeDraftTray()
        // The draft already carries 10 MB in two files: three more files, 8 MB.
        tray.draftRoom = .init(count: 3, bytes: 8_000_000)

        // A very large PDF is refused when it is picked, before anything is copied or uploaded, with the numbers.
        await tray.addFile(at: Self.file("Annual report.pdf", bytes: 9_000_000, in: folder))
        XCTAssertTrue(tray.isEmpty)
        let problem = try XCTUnwrap(tray.problem)
        XCTAssertTrue(problem.hasPrefix("Annual report.pdf is 9 MB. An email’s attachments can be at most 18 MB together, and 10 MB is already attached."), problem)
        XCTAssertEqual(service.uploadNames, [])

        // One that fits uploads through the same call a message's document uses.
        await tray.addFile(at: Self.file("Invoice.pdf", bytes: 5_000_000, in: folder))
        await settle(tray)
        XCTAssertNil(tray.problem)
        XCTAssertEqual(tray.ready.map(\.name), ["Invoice.pdf"])
        XCTAssertEqual(service.uploadNames, ["Invoice.pdf"])
        // What is in the tray counts too: 5 MB of the 8 are used.
        await tray.addFile(at: Self.file("Second.pdf", bytes: 4_000_000, in: folder))
        XCTAssertEqual(tray.items.count, 1)
        XCTAssertTrue(tray.problem?.contains("and 15 MB is already attached") ?? false, tray.problem ?? "")
        // A file larger than the whole limit on an empty draft: no "already attached".
        tray.draftRoom = .init(count: 5, bytes: 18_000_000 - 5_000_000)
        await tray.addFile(at: Self.file("Huge.pdf", bytes: 19_000_000, in: folder))
        XCTAssertTrue(tray.problem?.hasPrefix("Huge.pdf is 19 MB. An email’s attachments can be at most 18 MB together") ?? false, tray.problem ?? "")

        // The count: a draft with room for two files takes two (a message's own limits do not apply here).
        tray.draftRoom = .init(count: 2, bytes: 8_000_000)
        await tray.addFile(at: Self.file("b.txt", bytes: 10, in: folder))
        await tray.addFile(at: Self.file("c.txt", bytes: 10, in: folder))
        XCTAssertEqual(tray.items.count, 2)
        XCTAssertEqual(tray.problem, AttachmentTray.tooManyForEmail)
        XCTAssertFalse(tray.canAddFile)
        XCTAssertFalse(tray.canAddImage)
        // Types are refused as in a conversation.
        tray.draftRoom = .init(count: 5, bytes: 8_000_000)
        await tray.addFile(at: Self.file("setup.exe", bytes: 10, in: folder))
        XCTAssertEqual(tray.problem, AttachmentTray.unsupportedFile)

        // Cancel: everything picked is taken back, and the finished uploads are deleted on the server.
        await settle(tray)
        let uploaded = tray.ready.compactMap { $0.upload?.id }
        XCTAssertEqual(uploaded.count, 2)
        tray.removeAll()
        XCTAssertTrue(tray.isEmpty)
        XCTAssertNil(tray.problem)
        for _ in 0..<100 where service.deletedUploads.count < uploaded.count { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(Set(service.deletedUploads), Set(uploaded))
    }

    func testAPictureChosenAsAFileGoesAsItIsAndAPickedPhotoIsMadeSmaller() async throws {
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = FakeService()
        let tray = ApprovalCenter(service: service, sink: ErrorSink {}).makeDraftTray()
        // A model that reads text only does not matter for an email's attachment.
        tray.imageBlock = "This model can’t read pictures."
        tray.draftRoom = .init(count: 5, bytes: 18_000_000)

        // Choose File on a PNG: the original bytes, uploaded as a file under its own name.
        let original = Self.file("Signed scan.png", bytes: 1_234, in: folder)
        await tray.addFile(at: original)
        await settle(tray)
        XCTAssertNil(tray.problem)
        XCTAssertEqual(tray.items.map(\.kind), [.file])
        XCTAssertEqual(service.uploadNames, ["Signed scan.png"])
        XCTAssertEqual(service.uploadSizes, [1_234], "not re-encoded")

        // A photo from the library or the camera: made a smaller JPEG, as in a conversation, and the
        // text-only model does not block it here.
        let context = CGContext(data: nil, width: 3000, height: 2000, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.3, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 3000, height: 2000))
        let out = NSMutableData()
        let destination = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        await tray.add(out as Data, name: "Photo")
        await settle(tray)
        XCTAssertNil(tray.problem)
        XCTAssertEqual(tray.items.map(\.kind), [.file, .image])
        XCTAssertEqual(service.uploadNames.last, "Photo.jpg")
        let sent = try XCTUnwrap(tray.items.last?.preview)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(sent as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.jpeg.identifier)
        let width = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])?[kCGImagePropertyPixelWidth] as? Int
        XCTAssertLessThanOrEqual(width ?? .max, 2048)

        // The same tray in a conversation (no draft) sends a picture the picture's way, and here the bytes are not a picture.
        let chat = ApprovalCenter(service: service, sink: ErrorSink {}).makeDraftTray()
        await chat.addFile(at: original)
        XCTAssertEqual(chat.problem, "That isn’t a picture this device can read.")
        // Without a draft, the text-only model still blocks a picture.
        chat.imageBlock = "This model can’t read pictures."
        await chat.add(Data([1, 2, 3]), name: "Photo")
        XCTAssertEqual(chat.problem, "This model can’t read pictures.")
    }
}
