import XCTest
@testable import OmniCore

final class SentenceStreamTests: XCTestCase {
    func testEmitsCompletedSentencesOnly() {
        var stream = SentenceStream()
        XCTAssertEqual(stream.feed("Sure. I can"), ["Sure."])
        XCTAssertEqual(stream.feed("Sure. I can do that. Next"), ["I can do that."])
        XCTAssertEqual(stream.feed("Sure. I can do that. Next"), [])
    }
    func testDecimalNotSplit() {
        var stream = SentenceStream()
        XCTAssertEqual(stream.feed("It costs $3.50 today. Ok"), ["It costs $3.50 today."])
    }
    func testAbbreviationNotSplit() {
        var stream = SentenceStream()
        XCTAssertEqual(stream.feed("Use e.g. this one. Then"), ["Use e.g. this one."])
        var other = SentenceStream()
        XCTAssertEqual(other.feed("Ask Dr. Smith at 9 a.m. today. Then"), ["Ask Dr. Smith at 9 a.m. today."])
    }
    func testNumberedListMarkerNotSplit() {
        var stream = SentenceStream()
        XCTAssertEqual(stream.feed("1. First thing. Then"), ["First thing."])
    }
    func testOpenFenceHoldsBack() {
        var stream = SentenceStream()
        XCTAssertEqual(stream.feed("Here:\n```\nx = 1. y\n"), [])
        XCTAssertEqual(stream.finish("Here:\n```\nx = 1. y\n"), ["Here:"])
    }
    func testLinkNotSplit() {
        var stream = SentenceStream()
        let out = stream.feed("See [the doc](https://p.x/a. b) now. Ok")
        XCTAssertEqual(out.count, 1)
        XCTAssertTrue(out[0].contains("the doc"))
        XCTAssertFalse(out[0].contains("https"))
    }
    func testUnbalancedBoldAndBacktickHoldBack() {
        var stream = SentenceStream()
        XCTAssertEqual(stream.feed("This is **very. Ok"), [])
        XCTAssertEqual(stream.feed("This is **very.** Ok. Next"), ["This is very.", "Ok."])
        var ticks = SentenceStream()
        XCTAssertEqual(ticks.feed("Run `a. b` now. Next"), ["Run a. b now."])
    }
    func testBlankLineEndsSentenceAndClosersAreKept() {
        var stream = SentenceStream()
        XCTAssertEqual(stream.feed("A heading\n\nHe said \"go.\" Then"), ["A heading", "He said \"go.\""])
    }
    func testRewrittenSnapshotStopsEmitting() {
        var stream = SentenceStream()
        XCTAssertEqual(stream.feed("Sure. I can"), ["Sure."])
        XCTAssertEqual(stream.feed("Certainly. I can do that. Next"), [])
        XCTAssertEqual(stream.feed("Sure. I can do that. Next"), [], "stays stopped once rewritten")
        XCTAssertEqual(stream.finish("Certainly. I can do that."), [])
    }
    func testRewriteNeverRepeatsSpokenText() {
        var stream = SentenceStream()
        XCTAssertEqual(stream.feed("OK. x"), ["OK."])
        XCTAssertEqual(stream.finish("Hi. OK. More."), [])
        XCTAssertTrue(stream.skippedRewrite)
    }
    func testRewriteIsReported() {
        var stream = SentenceStream()
        XCTAssertFalse(stream.skippedRewrite)
        XCTAssertEqual(stream.feed("Sure. I can"), ["Sure."])
        XCTAssertEqual(stream.finish("Sure. I can do that."), ["I can do that."])
        XCTAssertFalse(stream.skippedRewrite)
        var other = SentenceStream()
        XCTAssertEqual(other.feed("Sure. I can"), ["Sure."])
        XCTAssertEqual(other.finish("Sorry, actually the answer is no. Here is why."), [])
        XCTAssertTrue(other.skippedRewrite)
        var mid = SentenceStream()
        XCTAssertEqual(mid.feed("Sure. I can"), ["Sure."])
        _ = mid.feed("Nope. I can")
        XCTAssertTrue(mid.skippedRewrite)
    }
    func testHiddenToolBlockNeverSpokenWhileStreaming() {
        let text = "<tool>\nRunning ls.\nDone listing.\n</tool>\nOk. "
        var stream = SentenceStream()
        var spoken: [String] = []
        var grown = ""
        for ch in text { grown.append(ch); spoken += stream.feed(grown) }
        spoken += stream.finish(text)
        XCTAssertEqual(spoken, ["Ok."])
        var blank = SentenceStream()
        let withBlank = "<tool_result>\nline one.\n\nline two.\n</tool_result>\nAfter. "
        XCTAssertEqual(blank.feed(withBlank), ["After."])
        var inline = SentenceStream()
        XCTAssertEqual(inline.feed("<tool>Ran ls. Done.</tool>\nAfter. "), ["After."])
    }
    func testMidLineSliceKeepsPipesAndHashes() {
        var a = SentenceStream()
        XCTAssertEqual(a.feed("Yes. |x| is abs. Ok"), ["Yes.", "|x| is abs."])
        var b = SentenceStream()
        XCTAssertEqual(b.feed("Count. # of items: 5. Ok"), ["Count.", "# of items: 5."])
        var c = SentenceStream()
        XCTAssertEqual(c.feed("Intro.\n# Heading\nBody. Ok"), ["Intro.", "Heading\nBody."])
    }
    func testFinishFlushesRemainder() {
        var stream = SentenceStream()
        XCTAssertEqual(stream.feed("Sure. I can"), ["Sure."])
        XCTAssertEqual(stream.finish("Sure. I can do that"), ["I can do that"])
        XCTAssertEqual(stream.finish("Sure. I can do that"), [])
    }
    func testFinishSplitsRemainderIntoSentences() {
        var stream = SentenceStream()
        XCTAssertEqual(stream.finish("One. Two! Three"), ["One.", "Two!", "Three"])
    }
    func testIncrementalGrowthNeverRepeats() {
        let full = "Hello there. It costs $3.50 today! Really? Yes… Done"
        var stream = SentenceStream()
        var spoken: [String] = []
        var text = ""
        for ch in full { text.append(ch); spoken += stream.feed(text) }
        spoken += stream.finish(full)
        XCTAssertEqual(spoken, ["Hello there.", "It costs $3.50 today!", "Really?", "Yes…", "Done"])
    }
    func testStageTagsRemoved() {
        var stream = SentenceStream()
        let out = stream.feed("That's funny <laugh> really. Ok")
        XCTAssertEqual(out.count, 1)
        XCTAssertFalse(out[0].contains("<"))
        XCTAssertFalse(out[0].contains("laugh"))
    }
    func testEmojiAndSurrogatesKeepOffsetsConsistent() {
        var stream = SentenceStream()
        XCTAssertEqual(stream.feed("Hi 👨‍👩‍👧‍👦 there. Next one. Last"), ["Hi 👨‍👩‍👧‍👦 there.", "Next one."])
        XCTAssertEqual(stream.finish("Hi 👨‍👩‍👧‍👦 there. Next one. Last"), ["Last"])
    }
    func testSentencesFirstPassageShort() {
        let first = "Well, " + String(repeating: "x", count: 27) + ", " + String(repeating: "word ", count: 30) + "end."
        XCTAssertGreaterThan(first.utf16.count, 150)
        let passages = ReplySpeechPassages.sentences(first + " Second sentence.", maxCharacters: 160)
        XCTAssertGreaterThan(passages.count, 1)
        XCTAssertTrue(passages[0].hasSuffix(","))
        XCTAssertGreaterThanOrEqual(passages[0].utf16.count, 20)
        XCTAssertLessThanOrEqual(passages[0].utf16.count, 80)
    }
    func testSentencesFirstPassageCommaAt34() {
        // First comma at or after 20 chars sits at offset 33 (34th character).
        let first = String(repeating: "a", count: 33) + ", " + String(repeating: "word ", count: 36) + "end."
        XCTAssertGreaterThanOrEqual(first.count, 200)
        let passages = ReplySpeechPassages.sentences(first, maxCharacters: 160)
        XCTAssertEqual(passages[0], String(repeating: "a", count: 33) + ",")
    }
    func testSentencesWithNoClauseAtAllAreCutAtWordsOnlyAboveTheEngineLimit() {
        // No punctuation and no clause word: there is nowhere a speaker would pause, so the text is
        // cut at words only where the engine requires it, never into an 80-character slice.
        let text = String(repeating: "word ", count: 60)
        let passages = ReplySpeechPassages.sentences(text, maxCharacters: 160)
        XCTAssertTrue(passages.allSatisfy { $0.utf16.count <= 160 })
        XCTAssertEqual(passages.joined(separator: " "), text.trimmingCharacters(in: .whitespaces))
    }
    func testSentencesPackWholeSentences() {
        let text = String(repeating: "This is a fairly short sentence. ", count: 12)
        let passages = ReplySpeechPassages.sentences(text, maxCharacters: 100)
        XCTAssertTrue(passages.allSatisfy { $0.utf16.count <= 100 })
        XCTAssertTrue(passages.dropFirst().allSatisfy { $0.hasSuffix(".") })
        XCTAssertTrue(passages.dropFirst().allSatisfy { $0.hasPrefix("This") })
    }
    func testSentencesRoundTrip() {
        let texts = [
            "Hello. This is Dr. Smith, who costs $3.50, e.g. today! Is that fine? Yes… " + String(repeating: "Long run on text without any stops ", count: 12) + "Done.",
            "One sentence only",
            "A, b; c: d — e. " + String(repeating: "Another one here, with a comma. ", count: 20),
            "Emoji 👨‍👩‍👧‍👦 sentence one. Second 🎉 sentence, with a comma in it that runs a good while longer than eighty characters total."
        ]
        for text in texts {
            for max in [60, 160, 4000] {
                let passages = ReplySpeechPassages.sentences(text, maxCharacters: max)
                XCTAssertEqual(strip(passages.joined()), strip(text), "max \(max)")
                XCTAssertTrue(passages.allSatisfy { !$0.isEmpty && $0.utf16.count <= max }, "max \(max)")
            }
        }
        XCTAssertEqual(ReplySpeechPassages.sentences("", maxCharacters: 160), [String]())
    }
    func testSentencesPackToPackLimitAndSplitOnlyAboveMax() {
        let short = "This sentence is about forty characters."
        XCTAssertEqual(short.utf16.count, 40)
        let long = String(repeating: "word ", count: 40) + "end."  // 204: above the pack limit, below max
        let huge = String(repeating: "word ", count: 80) + "end."  // 404: above max
        let text = "Hi. " + Array(repeating: short, count: 6).joined(separator: " ") + " " + long + " " + huge
        let passages = ReplySpeechPassages.sentences(text, maxCharacters: 300, firstMaxCharacters: 80, packCharacters: 120)
        XCTAssertEqual(strip(passages.joined()), strip(text))
        XCTAssertEqual(passages.first, "Hi. " + short, "the first passage still uses the first-passage limit")
        let packed = passages.dropFirst().filter { !$0.hasPrefix("word") }
        XCTAssertFalse(packed.isEmpty)
        XCTAssertTrue(packed.allSatisfy { $0.utf16.count <= 120 }, "\(packed.map(\.utf16.count))")
        XCTAssertTrue(passages.contains(long), "a sentence above the pack limit but within max stays whole")
        XCTAssertTrue(passages.allSatisfy { $0.utf16.count <= 300 })
        // Without a pack limit, packing still uses maxCharacters.
        let unpacked = ReplySpeechPassages.sentences(text, maxCharacters: 160)
        XCTAssertTrue(unpacked.contains { $0.utf16.count > 120 })
    }
    private func strip(_ s: String) -> String { s.filter { !$0.isWhitespace } }
}
