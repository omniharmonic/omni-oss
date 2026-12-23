import Foundation
@testable import OmniCore
import PrismTransport
import XCTest

/// Vault pictures and videos in Omni's answers: `![title](/api/attachments/a_…)` and
/// `[▶ title](/api/attachments/a_…)` on a paragraph of their own become a media block; every
/// other image or link stays text, as before.
final class MarkdownBlocksMediaTests: XCTestCase {
    let id = "a_0123456789abcdefABCD_-"

    // parses_attachment_image
    func testParsesAttachmentImage() {
        let blocks = MarkdownBlocks.parse("Here it is.\n\n![Fox in snow](/api/attachments/\(id))\n\nWant another?")
        XCTAssertEqual(blocks.map(\.kind), [.paragraph, .media(attachmentID: id, alt: "Fox in snow", kind: .image), .paragraph])
        // VoiceOver and copying read the title.
        XCTAssertEqual(blocks[1].plainText, "Fox in snow")
        // A lone image answer, and surrounding blank space, too.
        XCTAssertEqual(MarkdownBlocks.parse("  ![Fox](/api/attachments/\(id))  \n").map(\.kind), [.media(attachmentID: id, alt: "Fox", kind: .image)])
    }

    func testTitleMayHoldUnbalancedParentheses() {
        // Titles are sanitized server-side (no brackets, backslashes, control chars) but may
        // hold a lone `(` or `)`.
        XCTAssertEqual(MarkdownBlocks.parse("![Fox (in snow](/api/attachments/\(id))").map(\.kind), [.media(attachmentID: id, alt: "Fox (in snow", kind: .image)])
        XCTAssertEqual(MarkdownBlocks.parse("![Fox) in snow](/api/attachments/\(id))").map(\.kind), [.media(attachmentID: id, alt: "Fox) in snow", kind: .image)])
        XCTAssertEqual(MarkdownBlocks.parse("[▶ Fox (clip](/api/attachments/\(id))").map(\.kind), [.media(attachmentID: id, alt: "Fox (clip", kind: .video)])
    }

    // parses_video_link
    func testParsesVideoLink() {
        let blocks = MarkdownBlocks.parse("Done:\n\n[▶ Fox clip](/api/attachments/\(id))")
        XCTAssertEqual(blocks.map(\.kind), [.paragraph, .media(attachmentID: id, alt: "Fox clip", kind: .video)])
        // A plain link to an attachment (no ▶) stays a link.
        XCTAssertEqual(MarkdownBlocks.parse("[Fox clip](/api/attachments/\(id))").map(\.kind), [.paragraph])
    }

    // parses_audio_link: Omni saves music and speech as `[♪ title](/api/attachments/a_…)`.
    func testParsesAudioLink() {
        let blocks = MarkdownBlocks.parse("Saved:\n\n[♪ Guitar clip](/api/attachments/\(id))")
        XCTAssertEqual(blocks.map(\.kind), [.paragraph, .media(attachmentID: id, alt: "Guitar clip", kind: .audio)])
        XCTAssertEqual(blocks[1].plainText, "Guitar clip")
        // The glyph may carry a variation selector; the title may hold a lone parenthesis.
        XCTAssertEqual(MarkdownBlocks.parse("[\u{266A}\u{FE0F} Phonon (check](/api/attachments/\(id))").map(\.kind),
                       [.media(attachmentID: id, alt: "Phonon (check", kind: .audio)])
        // No space after the glyph, or no title: stays a link.
        XCTAssertEqual(MarkdownBlocks.parse("[♪Guitar](/api/attachments/\(id))").map(\.kind), [.paragraph])
        XCTAssertEqual(MarkdownBlocks.parse("[♪ ](/api/attachments/\(id))").map(\.kind), [.paragraph])
    }

    // ignores_remote_image
    func testIgnoresRemoteImage() {
        for markdown in [
            "![Fox](https://example.com/fox.png)",
            "![Fox](https://evil.example.net/api/attachments/\(id))",
            "![Fox](//evil.example.net/api/attachments/\(id))",
            "[▶ Fox](https://example.com/api/attachments/\(id))",
        ] {
            let blocks = MarkdownBlocks.parse(markdown)
            XCTAssertEqual(blocks.map(\.kind), [.paragraph], markdown)
        }
        // As today: the alt text, nothing loaded.
        XCTAssertEqual(MarkdownBlocks.parse("![Fox](https://example.com/fox.png)").first?.plainText, "Fox")
    }

    // ignores_code_block
    func testIgnoresCodeBlockAndTable() {
        let fenced = MarkdownBlocks.parse("```\n![Fox](/api/attachments/\(id))\n```")
        XCTAssertEqual(fenced.map(\.kind), [.code(language: nil)])
        XCTAssertEqual(MarkdownBlocks.parse("`![Fox](/api/attachments/\(id))`").map(\.kind), [.paragraph])
        XCTAssertEqual(MarkdownBlocks.parse("    ![Fox](/api/attachments/\(id))").map(\.kind), [.code(language: nil)])
        let table = MarkdownBlocks.parse("| A | B |\n|---|---|\n| ![Fox](/api/attachments/\(id)) | x |")
        XCTAssertEqual(table.map(\.kind), [.table])
        // Inside a sentence, a list or a quote it stays text too.
        XCTAssertEqual(MarkdownBlocks.parse("Look: ![Fox](/api/attachments/\(id))").map(\.kind), [.paragraph])
        XCTAssertEqual(MarkdownBlocks.parse("- ![Fox](/api/attachments/\(id))").map(\.kind), [.paragraph])
        XCTAssertEqual(MarkdownBlocks.parse("> ![Fox](/api/attachments/\(id))").map(\.kind), [.paragraph])
        // Two pictures in one paragraph: not one media block.
        XCTAssertEqual(MarkdownBlocks.parse("![A](/api/attachments/\(id)) ![B](/api/attachments/\(id))").map(\.kind), [.paragraph])
    }

    // ignores_bad_id
    func testIgnoresBadID() {
        for url in [
            "/api/attachments/a_short",
            "/api/attachments/a_0123456789abcdefABCD_-X",
            "/api/attachments/b_0123456789abcdefABCD_-",
            "/api/attachments/a_0123456789abcdefABC%2F",
            "/api/attachments/\(id)?download=1",
            "/api/attachments/\(id)#x",
            "/api/attachments/\(id)/../../omni/threads",
            "/api/notes/\(id)",
            "api/attachments/\(id)",
        ] {
            XCTAssertEqual(MarkdownBlocks.parse("![Fox](\(url))").map(\.kind), [.paragraph], url)
        }
    }

    func testStreamingPartialStaysText() {
        XCTAssertEqual(MarkdownBlocks.parse("![Fox in snow](/api/attachments/a_0123456789ab").map(\.kind), [.paragraph])
    }
}

/// The view model behind an inline picture or video.
@MainActor
final class MediaLoaderTests: XCTestCase {
    let id = "a_0123456789abcdefABCD_-"

    final class FakeAttachments: AttachmentService, @unchecked Sendable {
        var answer: Result<(Data, String), any Error>
        private(set) var calls: [String] = []
        init(_ answer: Result<(Data, String), any Error>) { self.answer = answer }
        func attachment(id: String) async throws -> (Data, String) {
            calls.append(id)
            return try answer.get()
        }
    }

    private func notFound() -> PrismError {
        .rejected(ServerFailure(status: 404, code: "not_found", detail: nil, body: Data()))
    }

    // missing_media_message
    func testMissingMediaMessage() async {
        let service = FakeAttachments(.failure(notFound()))
        let loader = MediaLoader(attachmentID: id, alt: "Fox", kind: .image, service: service, cache: MediaCache(limit: 1 << 20))
        await loader.load()
        XCTAssertEqual(loader.state, .missing)
        XCTAssertEqual(loader.missingMessage, "This picture is no longer in your vault.")
        let video = MediaLoader(attachmentID: id, alt: "Clip", kind: .video, service: service, cache: MediaCache(limit: 1 << 20))
        await video.load()
        XCTAssertEqual(video.state, .missing)
        XCTAssertEqual(video.missingMessage, "This video is no longer in your vault.")
        let audio = MediaLoader(attachmentID: id, alt: "Song", kind: .audio, service: service, cache: MediaCache(limit: 1 << 20))
        await audio.load()
        XCTAssertEqual(audio.missingMessage, "This audio is no longer in your vault.")
    }

    func testDecidesByLoadedTypeNotTheGlyph() async {
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        // A ▶ link that turns out to be a picture is drawn as a picture…
        let a = MediaLoader(attachmentID: id, alt: "x", kind: .video, service: FakeAttachments(.success((png, "image/png"))), cache: MediaCache(limit: 1 << 20))
        await a.load()
        XCTAssertEqual(a.state, .image(png))
        // …and an image that turns out to be a video plays.
        let b = MediaLoader(attachmentID: id, alt: "x", kind: .image, service: FakeAttachments(.success((Data([1]), "video/mp4; codecs=avc1"))), cache: MediaCache(limit: 1 << 20))
        await b.load()
        XCTAssertEqual(b.state, .video(Data([1]), mime: "video/mp4"))
        // Anything else: a plain row with the title.
        let c = MediaLoader(attachmentID: id, alt: "x", kind: .image, service: FakeAttachments(.success((Data([1]), "application/pdf"))), cache: MediaCache(limit: 1 << 20))
        await c.load()
        XCTAssertEqual(c.state, .other(Data([1]), mime: "application/pdf"))
    }

    func testAudioTypesPlayInline() async {
        for (mime, base) in [("audio/mpeg", "audio/mpeg"), ("audio/flac", "audio/flac"), ("audio/wav", "audio/wav"),
                             ("audio/x-wav", "audio/x-wav"), ("audio/mp4; codecs=mp4a", "audio/mp4"), ("audio/x-m4a", "audio/x-m4a")] {
            let loader = MediaLoader(attachmentID: id, alt: "x", kind: .audio, service: FakeAttachments(.success((Data([1]), mime))), cache: MediaCache(limit: 1 << 20))
            await loader.load()
            XCTAssertEqual(loader.state, .audio(Data([1]), mime: base), mime)
        }
        // A ♪ link that turns out to be something AVFoundation can't play is a plain row.
        let ogg = MediaLoader(attachmentID: id, alt: "x", kind: .audio, service: FakeAttachments(.success((Data([1]), "audio/ogg"))), cache: MediaCache(limit: 1 << 20))
        await ogg.load()
        XCTAssertEqual(ogg.state, .other(Data([1]), mime: "audio/ogg"))
        XCTAssertEqual(MediaLoader(attachmentID: id, alt: "Guitar clip", kind: .audio, service: nil).fileName(mime: "audio/mpeg"), "Guitar clip.mp3")
        XCTAssertEqual(MediaLoader.fileExtension(for: "audio/flac"), "flac")
        XCTAssertEqual(MediaLoader.fileExtension(for: "audio/wav"), "wav")
    }

    func testOtherFailuresCanBeRetriedAndImagesAreCached() async {
        let cache = MediaCache(limit: 1 << 20)
        let service = FakeAttachments(.failure(PrismError.unreachable("offline")))
        let loader = MediaLoader(attachmentID: id, alt: "Fox", kind: .image, service: service, cache: cache)
        await loader.load()
        guard case .failed(let message) = loader.state else { return XCTFail("\(loader.state)") }
        XCTAssertFalse(message.isEmpty)
        service.answer = .success((Data([9]), "image/jpeg"))
        await loader.load()
        XCTAssertEqual(loader.state, .image(Data([9])))
        // Scrolling back: a new loader for the same id is drawn from memory, no refetch.
        let again = MediaLoader(attachmentID: id, alt: "Fox", kind: .image, service: service, cache: cache)
        XCTAssertEqual(again.state, .image(Data([9])))
        await again.load()
        XCTAssertEqual(service.calls.count, 2)
    }

    func testNoServiceIsAFailureNotASpinner() async {
        let loader = MediaLoader(attachmentID: id, alt: "Fox", kind: .image, service: nil, cache: MediaCache(limit: 1 << 20))
        await loader.load()
        guard case .failed = loader.state else { return XCTFail("\(loader.state)") }
    }

    func testAChangedIDGetsAFreshLoaderAndReloads() async {
        let cache = MediaCache(limit: 1 << 20)
        let other = "a_ZYXWVUTSRQPONMLKJIHGFE_-"
        let service = FakeAttachments(.success((Data([1]), "image/png")))
        let first = MediaLoader.matching(nil, attachmentID: id, alt: "Fox", kind: .image, service: service, cache: cache)
        await first.load()
        XCTAssertEqual(first.state, .image(Data([1])))
        // Same id (a redraw): the same loader, nothing fetched again.
        XCTAssertTrue(MediaLoader.matching(first, attachmentID: id, alt: "Fox", kind: .image, service: service, cache: cache) === first)
        // A recycled row now naming another attachment: a new loader that loads the new one,
        // never the old picture.
        service.answer = .success((Data([2]), "image/png"))
        let second = MediaLoader.matching(first, attachmentID: other, alt: "Owl", kind: .image, service: service, cache: cache)
        XCTAssertFalse(second === first)
        XCTAssertEqual(second.state, .loading)
        await second.load()
        XCTAssertEqual(second.state, .image(Data([2])))
        XCTAssertEqual(service.calls, [id, other])
    }

    func testCacheCanBeEmptied() async {
        let cache = MediaCache(limit: 1 << 20)
        let loader = MediaLoader(attachmentID: id, alt: "Fox", kind: .image, service: FakeAttachments(.success((Data([1]), "image/png"))), cache: cache)
        await loader.load()
        XCTAssertTrue(cache.contains(id))
        cache.removeAll()
        XCTAssertFalse(cache.contains(id))
    }
}

/// A video's temporary copy lives as long as its owner, not as long as the row is on screen.
final class TemporaryMediaFileTests: XCTestCase {
    func testFileIsDeletedWhenLetGo() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("omni-media-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var file = await TemporaryMediaFile.write(Data([1, 2, 3]), fileExtension: "mp4", directory: directory)
        let url = try XCTUnwrap(file?.url)
        XCTAssertEqual(try Data(contentsOf: url), Data([1, 2, 3]))
        XCTAssertEqual(url.pathExtension, "mp4")
        file = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testCancelledWriteLeavesNoFile() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("omni-media-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let task = Task { () -> TemporaryMediaFile? in
            withUnsafeCurrentTask { $0?.cancel() }
            return await TemporaryMediaFile.write(Data([1]), fileExtension: "mov", directory: directory)
        }
        let result = await task.value
        XCTAssertNil(result)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }
}

/// Inline videos stop when scrolled away or when their thread closes.
@MainActor
final class PlaybackGateTests: XCTestCase {
    func testOutOfViewPausesAndBackInViewDoesNotResume() {
        var pauses = 0
        let gate = PlaybackGate { pauses += 1 }
        gate.visibilityChanged(true)
        XCTAssertEqual(pauses, 0)
        gate.visibilityChanged(false)
        XCTAssertEqual(pauses, 1)
        gate.visibilityChanged(true)
        XCTAssertEqual(pauses, 1, "coming back into view does not play or pause")
    }

    func testClosingAThreadPausesEveryLiveVideoAndForgetsReleasedOnes() {
        var a = 0, b = 0
        let first = PlaybackGate { a += 1 }
        var second: PlaybackGate? = PlaybackGate { b += 1 }
        _ = second
        let service = FakeService()
        let sink = ErrorSink {}
        let model = ThreadModel(threadID: "t1", service: service, approvals: ApprovalCenter(service: service, sink: sink), sink: sink, sleep: { _ in })
        model.close()
        XCTAssertEqual(a, 1)
        XCTAssertEqual(b, 1)
        second = nil
        PlaybackGate.pauseAll()
        XCTAssertEqual(a, 2)
        XCTAssertEqual(b, 1, "a released row's gate is gone")
        withExtendedLifetime(first) {}
    }
}
