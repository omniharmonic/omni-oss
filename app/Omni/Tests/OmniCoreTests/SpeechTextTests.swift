import XCTest
@testable import OmniCore

final class SpeechTextTests: XCTestCase {
    func testProjectsMarkdownWithoutChangingMeaningfulNumbersAndNames() {
        let original = "# Hello, **Alex**\n- Ask [Omni](https://example.com) about `Prism`.\n1. Cost is $3.14; meet at 10:30.\n- [x] Ready?"
        XCTAssertEqual(SpeechText.narration(from: original), "Hello, Alex\nAsk Omni about Prism.\nCost is $3.14; meet at 10:30.\nReady?")
        XCTAssertTrue(original.contains("**Alex**"))
    }
    func testSuppressesFencedCodeImagesTablesAndExplicitToolBlocks() {
        let markdown = "Answer.\n```swift\nprint(1)\n```\n![chart](image.png)\n| log | value |\n<tool_result>\nsecret log\n</tool_result>\nContinue."
        XCTAssertEqual(SpeechText.narration(from: markdown), "Answer.\nContinue.")
    }
    func testUnclosedFenceCannotLeakCodeIntoNarration() {
        XCTAssertEqual(SpeechText.narration(from: "Answer.\n~~~python\nprint('hidden')"), "Answer.")
    }
    func testOrdinaryProseMathAndIdentifiersRemain() {
        let text = "Is 2 * 3 equal to 6? Use snake_case. Dr. Smith said yes... Take your time."
        XCTAssertEqual(SpeechText.narration(from: text), text)
    }
    func testNoInventedSummaryForCodeOnlyAnswer() {
        XCTAssertEqual(SpeechText.narration(from: "```\ncode\n```"), "")
    }
    func testReferenceLinksQuotesAndDividers() {
        XCTAssertEqual(SpeechText.narration(from: "> *Read* [the note][n].\n[n]: https://example.com\n---"), "Read the note.")
    }
    func testHermesAudioAttachmentAndCachePlumbingIsNotNarratedAgain() {
        let markdown = "The answer is ready.\nMEDIA:/tmp/hermes/audio_cache/tts_123.mp3\nAudio path: `/Users/owner/.hermes/audio_cache/reply.wav`\n[Listen](file:///tmp/reply.mp3)\n{\"audio_path\":\"/tmp/reply.ogg\"}\nWe can continue."
        XCTAssertEqual(SpeechText.narration(from: markdown), "The answer is ready.\nWe can continue.")
        XCTAssertTrue(markdown.contains("audio_cache"), "Chat content remains untouched")
    }
    func testAudioFilenameDiscussionIsStillReadable() {
        XCTAssertEqual(SpeechText.narration(from: "Use an MP3 file named answer.mp3. The notes are in Prism."), "Use an MP3 file named answer.mp3. The notes are in Prism.")
    }

    func testAttachmentLinksNotSpoken() {
        let text = SpeechText.narration(from: "Here it is: [▶ Fox video](/api/attachments/a_abcdefghijklmnopqrstuv) enjoy.")
        XCTAssertFalse(text.contains("Fox video"))
        XCTAssertFalse(text.contains("▶"))
        XCTAssertEqual(text, "Here it is: enjoy.")
        XCTAssertEqual(SpeechText.narration(from: "Look ![Fox in snow](/api/attachments/a_abcdefghijklmnopqrstuv) here."), "Look here.")
        XCTAssertEqual(SpeechText.narration(from: "See [the docs](https://example.com/a) too."), "See the docs too.")
    }
    func testHtmlLinesStillSkipped() {
        XCTAssertEqual(SpeechText.narration(from: "<summary>Click me</summary>"), "")
        XCTAssertEqual(SpeechText.narration(from: "Before <b>bold</b> after."), "Before bold after.")
    }
    func testInlineStageTagsDroppedAnywhereInLine() {
        XCTAssertEqual(SpeechText.narration(from: "That's funny <laugh> really."), "That's funny really.")
        XCTAssertEqual(SpeechText.narration(from: "Is 2 < 3 and 5 > 4?"), "Is 2 < 3 and 5 > 4?")
    }

}
