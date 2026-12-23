import Foundation

/// Cuts a growing assistant text block into finished sentences so speech can
/// start before the block completes.
///
/// Feed the whole text of one streaming block each time (a snapshot, not a
/// delta). All offsets are UTF-16 so they stay valid across snapshots; Swift
/// `String.Index` values do not. Only text that has already been followed by
/// whitespace is ever emitted, and emitted text is never spoken twice: a
/// snapshot that rewrites it makes the stream stop emitting until `finish`.
///
/// A long first sentence need not wait for its full stop: once the unfinished opening of a block is
/// longer than `firstClauseCharacters` and is plain prose, its first complete clause is emitted on its
/// own (`ReplySpeechPassages.firstClauseEnd`, the same rule the passage packer uses), so speech can
/// start while the model is still writing the sentence. Nil turns this off.
public struct SentenceStream: Sendable {
    private var emitted: [UInt16] = []
    private var rewritten = false
    public private(set) var skippedRewrite = false
    private let firstClauseCharacters: Int?

    public init(firstClauseCharacters: Int? = ReplySpeechPassages.firstPassageCharacters) { self.firstClauseCharacters = firstClauseCharacters }

    /// Narration of the sentences completed since the previous call.
    public mutating func feed(_ snapshot: String) -> [String] {
        guard !rewritten else { return [] }
        let units = Array(snapshot.utf16)
        guard units.starts(with: emitted) else { rewritten = true; skippedRewrite = true; return [] }
        var out: [String] = []
        for end in SentenceScanner.boundaries(in: units) where end > emitted.count {
            let text = Self.narrate(units, emitted.count, end)
            emitted = Array(units[0..<end])
            if !text.isEmpty { out.append(text) }
        }
        if emitted.isEmpty, let cut = earlyFirstClause(units) {
            let text = Self.narrate(units, 0, cut)
            emitted = Array(units[0..<cut])
            if !text.isEmpty { out.append(text) }
        }
        return out
    }

    /// The end of the opening's first clause, when the opening is already long, has not ended, and is
    /// plain prose (no Markdown or markup whose narration a mid-sentence cut could break).
    private func earlyFirstClause(_ units: [UInt16]) -> Int? {
        guard let limit = firstClauseCharacters, units.count > limit else { return nil }
        let markup: Set<UInt16> = [0x60, 0x2A, 0x5B, 0x5D, 0x3C, 0x3E, 0x7C, 0x23, 0x5F, 0x7E, 0x0A] // ` * [ ] < > | # _ ~ newline
        guard !units.contains(where: { markup.contains($0) }) else { return nil }
        guard let cut = ReplySpeechPassages.firstClauseEnd(of: String(decoding: units, as: UTF16.self), maxCharacters: limit),
              cut < units.count, SentenceScanner.isSpace(units[cut]) else { return nil }
        return cut
    }

    /// Everything not yet emitted, including an unterminated last sentence.
    /// If already-spoken text was rewritten, nothing is emitted (the changed
    /// region is dropped rather than risk repeating speech) and
    /// `skippedRewrite` is set so the caller can tell.
    public mutating func finish(_ final: String) -> [String] {
        let units = Array(final.utf16)
        if rewritten || !units.starts(with: emitted) {
            rewritten = true; skippedRewrite = true
            return []
        }
        var start = emitted.count
        var out: [String] = []
        for end in SentenceScanner.boundaries(in: units) where end > start {
            let text = Self.narrate(units, start, end)
            start = end
            if !text.isEmpty { out.append(text) }
        }
        if start < units.count {
            let text = Self.narrate(units, start, units.count)
            if !text.isEmpty { out.append(text) }
        }
        emitted = units
        return out
    }

    /// A slice that begins mid-line gets inline rules only, since Markdown line
    /// rules (`|` rows, `#` headings, list markers) do not apply there.
    private static func narrate(_ units: [UInt16], _ start: Int, _ end: Int) -> String {
        let continuing = start > 0 && units[start - 1] != 0x0A
        return SpeechText.narration(from: String(decoding: units[start..<end], as: UTF16.self), continuingLine: continuing)
    }
}

/// Single forward scan with fence, backtick, bold and link state.
enum SentenceScanner {
    private static let terminators: Set<UInt16> = [0x2E, 0x21, 0x3F, 0x2026] // . ! ? …
    private static let closers: Set<UInt16> = [
        0x22, 0x27, 0x29, 0x5D, 0x7D, 0x2A, 0x5F, 0x60, // " ' ) ] } * _ `
        0x201D, 0x2019, 0x00BB, 0x203A,                 // ” ’ » ›
    ]
    private static let abbreviations: Set<String> = [
        "mr", "mrs", "ms", "dr", "st", "vs", "etc", "e.g", "i.e", "a.m", "p.m", "u.s",
        "jr", "sr", "prof", "inc", "ltd", "approx", "dept", "fig", "vol", "al",
        "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
    ]

    private static let hiddenTags = ["tool", "tool_result", "script", "style"]

    private struct State {
        var fence: UInt16?
        var fenceLength = 0
        var hidden: String? // open <tool>/<script>… block
        var backtick = false
        var bold = false
        var link = 0 // 0 none, 1 inside [text], 2 inside (url)
        var clear: Bool { fence == nil && hidden == nil && !backtick && !bold && link == 0 }
        mutating func resetInline() { backtick = false; bold = false; link = 0 }
    }

    /// UTF-16 offsets of each completed sentence's end. A boundary sits directly
    /// after the sentence's closers (before the whitespace), or after a blank line.
    static func boundaries(in u: [UInt16]) -> [Int] {
        var result: [Int] = []
        var state = State()
        var i = 0
        let n = u.count
        while i < n {
            let c = u[i]
            if isLineStart(u, i) {
                let le = lineEnd(u, i)
                // Hidden blocks run across lines and hold back every boundary.
                if let tag = state.hidden {
                    if contains(u, i, le, "</" + tag + ">") { state.hidden = nil }
                    if le > i { i = le; continue }
                } else if let (marker, count, fenceEnd) = fenceMarker(u, i) {
                    if state.fence == nil { state.fence = marker; state.fenceLength = count }
                    else if state.fence == marker && count >= state.fenceLength { state.fence = nil }
                    i = fenceEnd
                    continue
                } else if state.fence == nil, le > i {
                    // Lines SpeechText drops whole (HTML, tables) contribute no boundaries.
                    var k = i
                    while k < le, u[k] == 0x20 || u[k] == 0x09 { k += 1 }
                    if k < le, u[k] == 0x3C || u[k] == 0x7C {
                        for tag in hiddenTags where contains(u, k, k + tag.count + 2, "<" + tag + ">") {
                            if !contains(u, k, le, "</" + tag + ">") { state.hidden = tag }
                        }
                        i = le
                        continue
                    }
                }
            }
            if state.fence != nil || state.hidden != nil { i += 1; continue }
            if c == 0x0A, let end = blankLineEnd(u, i) {
                result.append(end)
                state.resetInline()
                i = end
                continue
            }
            if terminators.contains(c) {
                var j = i
                while j < n, terminators.contains(u[j]) { j += 1 }
                let terminatorEnd = j
                var trial = state
                while j < n, closers.contains(u[j]) { j = advance(u, j, &trial) }
                if j < n, isSpace(u[j]), trial.clear,
                   !isProtectedDot(u, at: i, runEnd: terminatorEnd) {
                    result.append(j)
                }
                state = trial
                i = max(j, i + 1)
                continue
            }
            i = advance(u, i, &state)
        }
        return result
    }

    /// Updates inline state for the character at `i`; returns the next index.
    private static func advance(_ u: [UInt16], _ i: Int, _ s: inout State) -> Int {
        let c = u[i]
        let next: UInt16? = i + 1 < u.count ? u[i + 1] : nil
        switch c {
        case 0x60: // `
            var j = i
            while j < u.count, u[j] == 0x60 { j += 1 }
            s.backtick.toggle()
            return j
        case 0x2A where next == 0x2A: // **
            s.bold.toggle()
            return i + 2
        case 0x5B where s.link == 0: // [
            s.link = 1
        case 0x5D where s.link == 1: // ]
            if next == 0x28 { s.link = 2; return i + 2 }
            if next != nil { s.link = 0 }
        case 0x29 where s.link == 2: // )
            s.link = 0
        default:
            break
        }
        return i + 1
    }

    private static func lineEnd(_ u: [UInt16], _ i: Int) -> Int {
        var j = i
        while j < u.count, u[j] != 0x0A { j += 1 }
        return j
    }

    private static func contains(_ u: [UInt16], _ from: Int, _ to: Int, _ needle: String) -> Bool {
        let n = Array(needle.utf16)
        let end = min(to, u.count)
        guard n.count <= end - from else { return false }
        for k in from...(end - n.count) where Array(u[k..<(k + n.count)]) == n { return true }
        return false
    }

    private static func isLineStart(_ u: [UInt16], _ i: Int) -> Bool { i == 0 || u[i - 1] == 0x0A }

    /// A ``` or ~~~ run (after optional indentation) opening this line.
    private static func fenceMarker(_ u: [UInt16], _ i: Int) -> (UInt16, Int, Int)? {
        var j = i
        while j < u.count, u[j] == 0x20 || u[j] == 0x09 { j += 1 }
        guard j < u.count, u[j] == 0x60 || u[j] == 0x7E else { return nil }
        let marker = u[j]
        var count = 0
        while j < u.count, u[j] == marker { j += 1; count += 1 }
        guard count >= 3 else { return nil }
        while j < u.count, u[j] != 0x0A { j += 1 }
        return (marker, count, min(j + 1, u.count))
    }

    /// For a newline at `i`, the offset past a following blank line, if there is one.
    private static func blankLineEnd(_ u: [UInt16], _ i: Int) -> Int? {
        var j = i + 1
        while j < u.count, u[j] == 0x20 || u[j] == 0x09 || u[j] == 0x0D { j += 1 }
        guard j < u.count, u[j] == 0x0A else { return nil }
        return j + 1
    }

    static func isSpace(_ c: UInt16) -> Bool {
        guard let scalar = Unicode.Scalar(c) else { return false }
        return scalar.properties.isWhitespace
    }

    private static func isDigit(_ c: UInt16) -> Bool { c >= 0x30 && c <= 0x39 }

    /// Dots that do not end a sentence: list numbering (`1.`), and the
    /// abbreviations `Mr Mrs Ms Dr St vs etc e.g i.e a.m p.m U.S`.
    private static func isProtectedDot(_ u: [UInt16], at i: Int, runEnd: Int) -> Bool {
        guard u[i] == 0x2E, runEnd == i + 1 else { return false }
        var start = i
        while start > 0, !isSpace(u[start - 1]) { start -= 1 }
        var token = Array(u[start..<i])
        while let first = token.first, !isAlnum(first) { token.removeFirst() }
        if !token.isEmpty, token.allSatisfy(isDigit) {
            // List numbering: at the start of a line, or a one- or two-digit number right after the end
            // of a sentence ("Here is today. 1. Call Ana."), where narration has joined a list into a line.
            var k = start
            while k > 0, u[k - 1] == 0x20 || u[k - 1] == 0x09 { k -= 1 }
            if k == 0 || u[k - 1] == 0x0A { return true }
            if token.count <= 2, k < start, terminators.contains(u[k - 1]) { return true }
        }
        // An initial ("J. R. Tolkien").
        if token.count == 1, let c = token.first, let scalar = Unicode.Scalar(c), scalar.properties.isUppercase { return true }
        return abbreviations.contains(String(decoding: token, as: UTF16.self).lowercased())
    }

    private static func isAlnum(_ c: UInt16) -> Bool {
        guard let scalar = Unicode.Scalar(c) else { return false }
        return scalar.properties.isAlphabetic || isDigit(c)
    }

    /// Whole sentences of already-narrated text, in order, whitespace intact.
    static func sentences(of text: String) -> [String] {
        let u = Array(text.utf16)
        var out: [String] = []
        var start = 0
        for end in boundaries(in: u) where end > start {
            out.append(String(decoding: u[start..<end], as: UTF16.self)); start = end
        }
        if start < u.count { out.append(String(decoding: u[start...], as: UTF16.self)) }
        return out
    }
}
