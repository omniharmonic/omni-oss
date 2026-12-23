import CoreGraphics
import Foundation
import ImageIO
import OmniClient
@testable import OmniCore
import PrismTransport
import UniformTypeIdentifiers
import XCTest

/// Attaching pictures to a message: the downsizer, the composer's tray, and what the thread sends.
@MainActor
final class AttachmentTests: XCTestCase {
    private let service = FakeService()

    private func make() -> ThreadModel {
        let sink = ErrorSink {}
        return ThreadModel(threadID: "t1", service: service, approvals: ApprovalCenter(service: service, sink: sink), sink: sink, sleep: { _ in })
    }

    /// A solid PNG of the given size.
    private static func png(_ width: Int, _ height: Int) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(red: 1, green: 0.5, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let out = NSMutableData()
        let destination = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return out as Data
    }

    private static func pixelSize(_ data: Data) -> (Int, Int, String?) {
        let source = CGImageSourceCreateWithData(data as CFData, nil)!
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as! [CFString: Any]
        return (properties[kCGImagePropertyPixelWidth] as! Int, properties[kCGImagePropertyPixelHeight] as! Int, CGImageSourceGetType(source) as String?)
    }

    private static func folder() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("omni-attach-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func write(_ name: String, _ data: Data, in folder: URL) -> URL {
        let url = folder.appendingPathComponent(name)
        try? data.write(to: url)
        return url
    }

    func testDocumentsAreCopiedUploadedFromDiskAndSentWithTheMessage() async {
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        service.details(.success(Fixture.detail(lastSeq: 1)))
        service.starts(.success(.started(turnId: "turn1")))
        service.streams([.success(Fixture.event(2, turn: "turn1", .result(ok: true, durationMs: 1, errorCode: nil)))])
        let model = make()
        await model.open()
        let tray = model.attachments
        let pdf = Self.write("Q3 report.pdf", Data("%PDF-1.7 body".utf8), in: folder)
        await tray.addFile(at: pdf)
        // The original can go away: the app uploads (and retries) from its own copy.
        try? FileManager.default.removeItem(at: pdf)
        await settle { tray.ready.count == 1 }
        let chip = tray.items[0]
        XCTAssertEqual(chip.kind, .file)
        XCTAssertEqual(chip.name, "Q3 report.pdf")
        XCTAssertEqual(chip.size, 13)
        XCTAssertEqual(service.uploadNames, ["Q3 report.pdf"])
        XCTAssertEqual(service.uploadSizes, [13])
        let copy = chip.file!
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))

        // A picture chosen as a file goes the picture's way (a JPEG, shown to the model).
        await tray.addFile(at: Self.write("shot.png", Self.png(30, 30), in: folder))
        await settle { tray.ready.count == 2 }
        XCTAssertEqual(tray.items[1].kind, .image)
        XCTAssertEqual(service.uploadNames.last, "shot.jpg")

        // Refused before anything is read or sent.
        for name in ["page.html", "logo.svg", "run.sh", "bundle.zip", "setup.exe", "macro.docm", "noextension"] {
            await tray.addFile(at: Self.write(name, Data("x".utf8), in: folder))
            XCTAssertEqual(tray.problem, AttachmentText.unsupported, name)
        }
        await tray.addFile(at: Self.write("empty.txt", Data(), in: folder))
        XCTAssertEqual(tray.problem, "That file is empty or can’t be read.")
        XCTAssertEqual(tray.items.count, 2)
        XCTAssertEqual(service.uploadNames.count, 2)

        XCTAssertTrue(model.canSend)
        let sent = await model.send()
        XCTAssertTrue(sent)
        XCTAssertEqual(service.startAttachments, [[FakeService.uploadID(1), FakeService.uploadID(2)]])
        XCTAssertEqual(model.pendingAttachments.compactMap(\.upload).map(\.isImage), [false, true])
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path), "the local copy is deleted once the file is on the server")
        await settle("turn end") { !model.isRunning }
    }

    func testFiveDocumentsAtMostAndRemovingOneDeletesItsCopyAndTheUpload() async {
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let tray = make().attachments
        for n in 1...6 { await tray.addFile(at: Self.write("n\(n).md", Data("# \(n)".utf8), in: folder)) }
        XCTAssertEqual(tray.items.count, 5)
        XCTAssertEqual(tray.problem, "A message can carry at most 5 files.")
        XCTAssertFalse(tray.canAddFile)
        XCTAssertTrue(tray.canAddImage)
        await settle { tray.ready.count == 5 }
        let first = tray.items[0]
        tray.remove(first.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.file!.path))
        await settle("delete") { self.service.deletedUploads == [first.upload!.id] }
        // Over 25 MB: refused without copying.
        let big = folder.appendingPathComponent("big.csv")
        FileManager.default.createFile(atPath: big.path, contents: nil)
        let handle = try! FileHandle(forWritingTo: big)
        try! handle.truncate(atOffset: UInt64(AttachmentTray.maxFileBytes + 1))
        try! handle.close()
        await tray.addFile(at: big)
        XCTAssertEqual(tray.problem, "That file is larger than 25 MB.")
        XCTAssertEqual(tray.items.count, 4)
    }

    private func settle(_ what: String = "uploads", _ condition: @escaping @MainActor () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), "timed out waiting for \(what)")
    }

    func testDownsizerMakesAJPEGOfAtMost2048AndRefusesWhatIsNotAPicture() {
        let large = ImageDownsizer.jpeg(from: Self.png(3000, 1500))!
        let (w, h, type) = Self.pixelSize(large)
        XCTAssertEqual([w, h], [2048, 1024])
        XCTAssertEqual(type, UTType.jpeg.identifier)
        let small = Self.pixelSize(ImageDownsizer.jpeg(from: Self.png(40, 30))!)
        XCTAssertEqual([small.0, small.1], [40, 30], "a small picture is not enlarged")
        XCTAssertNil(ImageDownsizer.jpeg(from: Data("<html>not a picture</html>".utf8)))
        XCTAssertNil(ImageDownsizer.jpeg(from: Data()))
        XCTAssertEqual(ImageDownsizer.jpegName("IMG_0042.HEIC"), "IMG_0042.jpg")
        XCTAssertEqual(ImageDownsizer.jpegName("Screenshot 2026-12-07 at 4.01.22 PM.png"), "Screenshot 2026-12-07 at 4.01.22 PM.jpg")
        XCTAssertEqual(ImageDownsizer.jpegName(nil), "image.jpg")
        XCTAssertEqual(ImageDownsizer.jpegName("noextension"), "noextension.jpg")
    }

    func testTrayUploadsAtOnceHoldsFourAndRemovingDeletesTheUnsentFile() async {
        let model = make()
        let tray = model.attachments
        for n in 1...5 { await tray.add(Self.png(20, 20), name: "p\(n).png") }
        XCTAssertEqual(tray.items.count, 4)
        XCTAssertEqual(tray.problem, "A message can carry at most 4 pictures.")
        await settle { !tray.isUploading }
        XCTAssertEqual(Set(service.uploadNames), ["p1.jpg", "p2.jpg", "p3.jpg", "p4.jpg"])
        XCTAssertEqual(tray.ready.count, 4)
        XCTAssertFalse(tray.canAddImage)
        XCTAssertTrue(tray.canAddFile, "documents have their own count")

        let first = tray.items[0]
        tray.remove(first.id)
        await settle("delete") { self.service.deletedUploads == [first.upload!.id] }
        XCTAssertEqual(tray.items.count, 3)

        await tray.add(Data("nope".utf8), name: "a.txt")
        XCTAssertEqual(tray.problem, "That isn’t a picture this device can read.")
        XCTAssertEqual(tray.items.count, 3)
    }

    func testAFailedUploadSaysWhyAndCanBeTriedAgain() async {
        let model = make()
        service.failUploads(PrismError.rejected(Fixture.failure(415, "unsupported_type")))
        await model.attachments.add(Self.png(20, 20), name: "a.png")
        await settle { !model.attachments.isUploading }
        XCTAssertEqual(model.attachments.items[0].state, .failed(AttachmentText.unsupported))
        XCTAssertFalse(model.canSend, "nothing to send: no words, no uploaded picture")
        service.failUploads(nil)
        model.attachments.retry(model.attachments.items[0].id)
        await settle { model.attachments.ready.count == 1 }
        XCTAssertTrue(model.canSend)
    }

    func testAMessageMayBePicturesAloneAndCarriesTheirIDs() async {
        let hello = Fixture.message("user", "hello", at: "2026-10-08T15:00:00.000Z", id: 1)
        var mine = Fixture.message("user", "", at: "2026-10-08T15:01:00.000Z", id: 2)
        mine["attachments"] = [["id": FakeService.uploadID(1), "name": "a.jpg", "mime": "image/jpeg", "size": 10, "kind": "image"]]
        service.details(.success(Fixture.detail(lastSeq: 1, messages: [hello])), .success(Fixture.detail(lastSeq: 2, messages: [hello, mine])))
        service.starts(.success(.started(turnId: "turn1")))
        service.streams([.success(Fixture.event(2, turn: "turn1", .result(ok: true, durationMs: 1, errorCode: nil)))])
        let model = make()
        await model.open()
        XCTAssertFalse(model.canSend)
        await model.attachments.add(Self.png(20, 20), name: "a.png")
        XCTAssertFalse(model.canSend, "Send waits for the upload")
        await settle { model.attachments.ready.count == 1 }
        XCTAssertTrue(model.canSend)
        let sent = await model.send()
        XCTAssertTrue(sent)
        XCTAssertTrue(model.attachments.isEmpty, "the chips leave the composer with the message")
        XCTAssertEqual(service.startTexts, [""])
        XCTAssertEqual(service.startAttachments, [[FakeService.uploadID(1)]])
        await settle("turn end") { !model.isRunning && model.pendingText == nil }
        XCTAssertTrue(model.pendingAttachments.isEmpty)
        // History: the row exists though it has no words, and its pictures are found by its id.
        let rows = model.timeline.compactMap { item -> String? in
            if case .message(let id, .user, _, _) = item { return id }
            return nil
        }
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(model.attachments(forMessage: rows[1]).map(\.id), [FakeService.uploadID(1)])
        XCTAssertEqual(model.attachments(forMessage: rows[0]), [])
        // The thumbnail of what was just sent is the picture already in hand: nothing is read back.
        let thumb = await model.thumbnail(for: model.attachments(forMessage: rows[1])[0])
        XCTAssertNotNil(thumb)
        XCTAssertEqual(service.uploadReads, [])
        // Another device's picture is read from the server once; an expired one is never asked for.
        let other = OmniUpload(id: FakeService.uploadID(7), name: "b.jpg")
        _ = await model.thumbnail(for: other)
        _ = await model.thumbnail(for: other)
        XCTAssertEqual(service.uploadReads, [FakeService.uploadID(7)])
        let gone = await model.thumbnail(for: OmniUpload(id: FakeService.uploadID(8), expired: true))
        XCTAssertNil(gone)
        XCTAssertEqual(service.uploadReads.count, 1)
    }

    func testARefusedOrDiscardedMessageGivesItsPicturesBack() async {
        service.details(.success(Fixture.detail(lastSeq: 1)))
        var noVision = Fixture.failure(422, "model_no_vision")
        noVision = ServerFailure(status: 422, code: "model_no_vision", detail: "qwen3-14b cannot read pictures. Choose another model for this conversation, or remove the attachment.", body: Data())
        service.starts(.failure(PrismError.rejected(noVision)), .failure(PrismError.unreachable("offline")))
        let model = make()
        await model.open()
        await model.attachments.add(Self.png(20, 20), name: "a.png")
        await settle { model.attachments.ready.count == 1 }
        model.draft = "what is this"
        let sent = await model.send()
        XCTAssertFalse(sent)
        XCTAssertEqual(model.streamProblem, "qwen3-14b cannot read pictures. Choose another model for this conversation, or remove the attachment.")
        XCTAssertEqual(model.draft, "what is this")
        XCTAssertEqual(model.attachments.ready.count, 1, "the picture is back in the composer")
        XCTAssertNil(model.pendingText)

        // A delivery failure keeps message and pictures together; giving up returns both.
        _ = await model.send()
        XCTAssertEqual(model.pendingAttachments.count, 1)
        XCTAssertTrue(model.attachments.isEmpty)
        model.discardPending()
        XCTAssertEqual(model.draft, "what is this")
        XCTAssertEqual(model.attachments.ready.count, 1)
        XCTAssertTrue(model.pendingAttachments.isEmpty)
        XCTAssertEqual(service.deletedUploads, [], "nothing was deleted on the server along the way")
    }

    func testAModelThatCannotReadPicturesBlocksAttaching() async {
        let qwen = ModelChoice(provider: "lmstudio", model: "qwen3-14b")
        service.menu = .success(ModelMenu(enabled: true, models: [
            ModelMenuEntry(provider: "openai-codex", providerName: "OpenAI Codex", model: "gpt-6.2-sol", available: true, isHermesDefault: true, vision: true),
            ModelMenuEntry(provider: "lmstudio", providerName: "LM Studio", model: "qwen3-14b", available: true, isHermesDefault: false, vision: false),
        ], hermesDefault: ModelChoice(provider: "openai-codex", model: "gpt-6.2-sol"), hermesDefaultVision: true))
        let model = make()
        await model.loadModels()
        XCTAssertNil(model.attachmentBlock)
        await model.attachments.add(Self.png(20, 20), name: "a.png")
        await settle { model.attachments.ready.count == 1 }
        XCTAssertTrue(model.canSend)
        await model.chooseModel(qwen)
        XCTAssertEqual(model.attachmentBlock, "qwen3-14b can’t read pictures. Choose another model to attach one.")
        XCTAssertFalse(model.canSend, "held back until the model changes or the picture is removed")
        // A document is not held back: the agent reads it with its file tool on any model.
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        await model.attachments.addFile(at: Self.write("notes.txt", Data("hello".utf8), in: folder))
        await settle { model.attachments.ready.count == 2 }
        XCTAssertFalse(model.canSend, "the picture still blocks")
        model.attachments.remove(model.attachments.items.first { $0.kind == .image }!.id)
        XCTAssertTrue(model.canSend, "a document alone goes on a text-only model")
        model.attachments.remove(model.attachments.items[0].id)
        // While the model cannot read one, a new picture is refused before it is uploaded.
        model.attachments.imageBlock = model.attachmentBlock
        let uploadsBefore = service.uploadNames.count
        await model.attachments.add(Self.png(20, 20), name: "b.png")
        XCTAssertEqual(model.attachments.problem, "qwen3-14b can’t read pictures. Choose another model to attach one.")
        XCTAssertEqual(service.uploadNames.count, uploadsBefore)
        model.attachments.imageBlock = nil
        await model.attachments.add(Self.png(20, 20), name: "a.png")
        await settle { model.attachments.ready.count == 1 }
        model.attachments.remove(model.attachments.items[0].id)
        model.draft = "words only"
        XCTAssertTrue(model.canSend)
        await model.chooseModel(nil)
        XCTAssertNil(model.attachmentBlock)

        // The default model itself may be text-only; an older server says nothing and nothing is blocked.
        service.menu = .success(ModelMenu(enabled: true, models: [], hermesDefault: qwen, hermesDefaultVision: false))
        await model.loadModels()
        XCTAssertEqual(model.attachmentBlock, "The default model can’t read pictures. Choose another model to attach one.")
        service.menu = .success(ModelMenu(enabled: true, models: [], hermesDefault: qwen))
        await model.loadModels()
        XCTAssertNil(model.attachmentBlock)
    }
}
