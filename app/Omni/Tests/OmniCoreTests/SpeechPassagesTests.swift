import XCTest
@testable import OmniCore

/// How replies are cut for speech (`ReplySpeechPassages`). Bernardo, 2026-12-08: "the speech is so cut
/// up that the cadence of a sentence is often broken." Before this, Orpheus (`clauseChars` 60) spoke
/// every sentence over 60 characters as separate clause chunks that never joined a neighbour, and a
/// long first sentence with no comma was sliced at a word near 80 characters.
final class SpeechPassagesTests: XCTestCase {
    /// Orpheus as the Mini declares it: maxCharacters 300, packChars 120, clauseChars 60.
    private func orpheus(_ text: String, first: Int = ReplySpeechPassages.firstPassageCharacters) -> [String] {
        ReplySpeechPassages.passages(text, maxCharacters: 300, firstMaxCharacters: first, packCharacters: 120, clauseCharacters: 60).map(\.text)
    }

    private let lead = "Thanks, Bernardo."
    private let long = "I looked at your calendars for Thursday afternoon, and you have a free hour after the long design review ends."

    // MARK: cadence

    func testASentenceThatFitsIsNeverCutInTwo() {
        XCTAssertEqual(long.utf16.count, 110)
        // Build 43 spoke this as three passages: the lead, then two clause chunks of the 110-character sentence.
        XCTAssertEqual(orpheus(lead + " " + long), [lead, long])
        let three = "Your Thursday is open after two. The design review moved to Friday at ten. Ana confirmed the lunch."
        let passages = orpheus("Okay. " + three)
        XCTAssertEqual(passages.first, "Okay. Your Thursday is open after two. The design review moved to Friday at ten.", "short sentences share the first passage, up to 100 characters")
        XCTAssertTrue(passages.allSatisfy { $0.last.map { ".!?".contains($0) } ?? false }, "\(passages)")
    }

    func testALongFirstSentenceStartsWithItsFirstCompleteClause() {
        let text = long + " That is all for today."
        let passages = orpheus(text)
        XCTAssertEqual(passages.first, "I looked at your calendars for Thursday afternoon,")
        XCTAssertEqual(passages.dropFirst().first, "and you have a free hour after the long design review ends. That is all for today.",
                       "the rest of the sentence carries on with the next one")
    }

    func testAFirstSentenceWithNoCommaBreaksBeforeAClauseWordNotAtAWord() {
        let sentence = "I moved your dentist appointment to the first slot next Friday morning because the clinic had a gap in the schedule."
        XCTAssertGreaterThan(sentence.utf16.count, 100)
        let passages = orpheus(sentence)
        XCTAssertEqual(passages, ["I moved your dentist appointment to the first slot next Friday morning", "because the clinic had a gap in the schedule."])
    }

    func testAFirstSentenceWithNowhereToPauseIsSpokenWhole() {
        let sentence = "I moved the dentist appointment to next Friday morning after the clinic had a gap in the schedule."
        XCTAssertGreaterThan(sentence.utf16.count, 80)
        XCTAssertEqual(orpheus(sentence + " Okay."), [sentence, "Okay."])
    }

    func testOnlyASentenceLongerThanThePackLimitIsCutAndIntoEvenPieces() {
        let sentence = "I checked the three venues you shortlisted last week, and the community hall is free on both Saturdays, the library annex only has the second one, and the church basement wants a deposit by Friday."
        XCTAssertGreaterThan(sentence.utf16.count, 120)
        let passages = orpheus("Okay. " + sentence)
        XCTAssertEqual(passages.first, "Okay.")
        let pieces = Array(passages.dropFirst())
        XCTAssertGreaterThan(pieces.count, 1)
        XCTAssertTrue(pieces.allSatisfy { $0.utf16.count <= 120 }, "\(pieces.map(\.utf16.count))")
        XCTAssertTrue(pieces.dropLast().allSatisfy { $0.hasSuffix(",") }, "cut at clause commas: \(pieces)")
        let sizes = pieces.map(\.utf16.count)
        XCTAssertLessThan(sizes.max()! - sizes.min()!, 60, "even pieces, not one long and one scrap: \(sizes)")
    }

    // MARK: never inside a number, time, abbreviation, URL, quote or parentheses

    func testNumbersDatesTimesAndRangesStayWhole() {
        let sentence = "Your balance moved from 1,250.75 to 3,400 on March 5, 2026 at 3:30 p.m., and the fee for the 9 – 5 shift is 1, 2 or 3 dollars depending on the day you pick."
        XCTAssertGreaterThan(sentence.utf16.count, 120)
        let pieces = ReplySpeechPassages.clauses(sentence, maxCharacters: 120)
        XCTAssertEqual(pieces, ["Your balance moved from 1,250.75 to 3,400 on March 5, 2026 at 3:30 p.m.,",
                                "and the fee for the 9 – 5 shift is 1, 2 or 3 dollars depending on the day you pick."])
        // A decimal, a time and an abbreviation never end a sentence either.
        let text = "It costs $3.50 at 10:30 a.m. on the dot. Dr. Smith agreed, e.g. for Tuesday. Done."
        XCTAssertEqual(ReplySpeechPassages.sentences(text, maxCharacters: 300, firstMaxCharacters: 40, packCharacters: 300),
                       ["It costs $3.50 at 10:30 a.m. on the dot.", "Dr. Smith agreed, e.g. for Tuesday. Done."])
    }

    func testAbbreviationsURLsQuotesAndParenthesesAreNeverCut() {
        let abbreviation = "There are a few good options for dinner nearby, e.g., the Thai place on Main Street, the noodle bar by the station or the new taqueria."
        XCTAssertFalse(ReplySpeechPassages.clauses(abbreviation, maxCharacters: 80).contains { $0.hasSuffix("e.g.,") })
        let url = "The full write-up lives at https://example.com/notes/a—b,c/plan-for-the-week and covers the whole week ahead in a lot of detail for you."
        XCTAssertEqual(ReplySpeechPassages.clauses(url, maxCharacters: 60), [url], "no cut inside a URL")
        let email = "Send it to ana.lopez@example.org, she said, and copy the shared planning address too so everyone sees it."
        XCTAssertTrue(ReplySpeechPassages.clauses(email, maxCharacters: 60).first!.contains("ana.lopez@example.org,"))
        let quoted = "She wrote \"come early, bring snacks, and wear something warm for the walk\" in her last message to you."
        XCTAssertEqual(ReplySpeechPassages.clauses(quoted, maxCharacters: 60), [quoted], "no cut inside a quotation")
        let parenthetical = "The plan (for Friday, Saturday, and maybe Sunday if it holds) is to walk the ridge trail early before the heat sets in."
        XCTAssertEqual(ReplySpeechPassages.clauses(parenthetical, maxCharacters: 60), [parenthetical], "no cut inside parentheses")
    }

    func testListsAreSpokenItemByItemWithinThePackLimit() {
        let text = "Here is today. 1. Call Ana about the venue. 2. Send Kevin the Pump spec. 3. Book the Thursday train at 7:45."
        let passages = orpheus(text)
        XCTAssertEqual(passages.first, "Here is today. 1. Call Ana about the venue. 2. Send Kevin the Pump spec.", "each number stays with its item")
        XCTAssertTrue(passages.allSatisfy { !$0.hasSuffix("1.") && !$0.hasSuffix("2.") && !$0.hasSuffix("3.") }, "never ends on a list number: \(passages)")
        XCTAssertTrue(passages.allSatisfy { $0.utf16.count <= 120 })
    }

    // MARK: exact text

    func testSegmentsRejoinToTheOriginalTextExactly() {
        let samples = [
            lead + " " + long,
            "Okay.  Two spaces.\n\nA new paragraph, with a clause; and another: here — and there. Done",
            "Your balance moved from 1,250.75 to 3,400 on March 5, 2026 at 3:30 p.m., which is what I expected, and the fee for the 9 – 5 shift is 1, 2 or 3 dollars.",
            "She wrote \"come early, bring snacks\" (and more, later) at https://example.com/a,b — e.g., today. 👨‍👩‍👧‍👦 Emoji too, with a comma!",
            "  Leading and trailing whitespace.  ",
            String(repeating: "word ", count: 90) + "end.",
            "",
        ]
        for text in samples {
            for (first, pack, max) in [(80, 120, 300), (60, 120, 300), (80, 240, 450), (80, 160, 160), (20, 40, 60)] {
                let segments = ReplySpeechPassages.segments(text, maxCharacters: max, firstMaxCharacters: first, packCharacters: pack)
                XCTAssertEqual(segments.joined(), text, "first \(first) pack \(pack) max \(max)")
                let spoken = ReplySpeechPassages.sentences(text, maxCharacters: max, firstMaxCharacters: first, packCharacters: pack)
                XCTAssertEqual(spoken, segments.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
                XCTAssertTrue(spoken.allSatisfy { !$0.isEmpty && $0.utf16.count <= max }, "\(spoken.map(\.utf16.count))")
            }
        }
        // Single-spaced prose comes back with single spaces.
        let prose = lead + " " + long + " That is all for today."
        XCTAssertEqual(orpheus(prose).joined(separator: " "), prose)
    }

    // MARK: streaming

    func testALongFirstSentenceStartsSpeakingAtItsFirstClauseWhileStillBeingWritten() {
        var stream = SentenceStream()
        XCTAssertEqual(stream.feed("I looked at your calendars for Thursday afternoon, and you"), [], "not yet long: wait for the sentence")
        let partial = "I looked at your calendars for Thursday afternoon, and you have a free hour after the long design review"
        XCTAssertEqual(stream.feed(partial), ["I looked at your calendars for Thursday afternoon,"])
        let full = long + " Next sentence. Tail"
        XCTAssertEqual(stream.feed(full), ["and you have a free hour after the long design review ends.", "Next sentence."])
        XCTAssertEqual(stream.finish(full), ["Tail"])
        // Short sentences are never cut early, and Markdown is left to the sentence rule.
        var short = SentenceStream()
        XCTAssertEqual(short.feed("Sure, I can do that"), [])
        var markdown = SentenceStream()
        XCTAssertEqual(markdown.feed("I looked at **your calendars** for Thursday afternoon, and you have a free hour after the long"), [])
        var off = SentenceStream(firstClauseCharacters: nil)
        XCTAssertEqual(off.feed(partial), [])
    }
}
