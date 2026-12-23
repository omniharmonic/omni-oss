import Foundation

/// How a reply is cut into passages for speech. The same rules as Omni's voice in Google Meet
/// (agent `docs/omni/meetings.md`, "How a spoken answer is cut"), because they are about
/// how speech sounds, not about where it plays:
///
/// 1. Cut only where a speaker would pause: at the end of a sentence, or at a clause boundary
///    (`, ; :`, a dash, or before a clause word such as "because" or "which"). Never inside a number,
///    a time, a date ("March 5, 2026"), an abbreviation ("e.g.,"), a URL or address, a quotation or
///    parentheses.
/// 2. The first passage is short so audio starts fast, and complete: the first sentence when it is at
///    most `firstPassageCharacters` (100; with more short sentences when they fit), otherwise the last
///    clause break within 100 characters (else the first one after). Never a fixed-length slice.
/// 3. Later passages are whole sentences packed up to the engine's `packChars`. Each passage boundary
///    is a pause and a fresh intonation for the engine, so a sentence that fits is never split; only a
///    sentence longer than the pack limit is cut, at clause boundaries, into even pieces.
/// 4. A word boundary is used only when a piece is longer than the engine accepts (`maxCharacters`).
///
/// Lengths are UTF-16 code units (the server's character budget). `segments` tiles the text exactly:
/// joined, the segments are the input, character for character. The spoken passages are those
/// segments trimmed of surrounding whitespace.
public enum ReplySpeechPassages {
    /// The first passage's size, shared with the meeting voice so the two sound alike.
    public static let firstPassageCharacters = 100
    /// No clause piece is shorter than this; a break that would leave one is not taken.
    public static let minimumClause = 12
    /// A first clause shorter than this ("Sure,", "Well,") is joined to what follows.
    public static let minimumFirstClause = 16

    /// Bounded exact-text partitions for the server's UTF-16 character budget.
    /// Prefer sentence/word boundaries; never summarize or discard a remainder.
    public static func split(_ text: String, maxCharacters: Int = 4000) -> [String] {
        guard maxCharacters > 0 else { return [] }
        var result: [String] = []
        var start = text.startIndex
        while start < text.endIndex {
            var end = start; var count = 0
            while end < text.endIndex {
                let next = text.index(after: end)
                let width = text[end..<next].utf16.count
                if count + width > maxCharacters { break }
                count += width; end = next
            }
            // An extremely long grapheme must not stall the loop. Ordinary prose
            // never reaches this case; report it rather than silently losing text.
            guard end > start else { return [] }
            if end < text.endIndex, let boundary = text[start..<end].lastIndex(where: { $0.isWhitespace }) {
                let after = text.index(after: boundary)
                if after > start { end = after }
            }
            result.append(String(text[start..<end])); start = end
        }
        return result
    }

    /// The spoken passages (rules above), trimmed and in order.
    public static func sentences(_ text: String, maxCharacters: Int, firstMaxCharacters: Int = firstPassageCharacters, packCharacters: Int? = nil) -> [String] {
        segments(text, maxCharacters: maxCharacters, firstMaxCharacters: firstMaxCharacters, packCharacters: packCharacters)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// `sentences(...)` as passages. `clauseCharacters` (the engine's `clauseChars`) no longer changes
    /// the cut: speaking a sentence that fits as separate clause chunks is what broke its cadence in
    /// build 43. It is accepted so older callers compile.
    public static func passages(_ text: String, maxCharacters: Int, firstMaxCharacters: Int = firstPassageCharacters, packCharacters: Int? = nil,
                                clauseCharacters: Int? = nil) -> [ReplySpeechPassage] {
        sentences(text, maxCharacters: maxCharacters, firstMaxCharacters: firstMaxCharacters, packCharacters: packCharacters)
            .map { ReplySpeechPassage(text: $0, joins: true) }
    }

    /// The passages as untrimmed slices of `text` that join back to it exactly.
    public static func segments(_ text: String, maxCharacters: Int, firstMaxCharacters: Int = firstPassageCharacters, packCharacters: Int? = nil) -> [String] {
        guard maxCharacters > 0 else { return [] }
        let u = Array(text.utf16)
        let starts = SpeechCutter(u).passageStarts(maxCharacters: maxCharacters,
                                                   firstLimit: max(1, min(firstMaxCharacters, maxCharacters)),
                                                   packLimit: max(1, min(packCharacters ?? maxCharacters, maxCharacters)))
        guard !starts.isEmpty else { return [] }
        var out: [String] = []
        for (i, start) in starts.enumerated() {
            let end = i + 1 < starts.count ? starts[i + 1] : u.count
            out.append(String(decoding: u[start..<end], as: UTF16.self))
        }
        return out
    }

    /// One sentence longer than `maxCharacters` cut at clause boundaries into even pieces of at most
    /// `maxCharacters` where it can; a sentence with no usable break stays whole. The pieces joined
    /// with single spaces give back a single-spaced sentence.
    public static func clauses(_ sentence: String, maxCharacters: Int) -> [String] {
        let u = Array(sentence.utf16)
        let cutter = SpeechCutter(u)
        let cuts = cutter.evenCuts(0, u.count, limit: maxCharacters)
        var out: [String] = []
        var start = 0
        for end in cuts + [u.count] {
            let piece = cutter.text(start, end)
            if !piece.isEmpty { out.append(piece) }
            start = end
        }
        return out
    }

    /// The last clause break at the start of `text` with a head of `minimumFirstClause` to
    /// `maxCharacters`: the UTF-16 offset just past it (before the whitespace), or nil. Used to start
    /// speaking a long first sentence before it ends (`text` is already longer than `maxCharacters`).
    public static func firstClauseEnd(of text: String, maxCharacters: Int) -> Int? {
        let u = Array(text.utf16)
        return SpeechCutter(u).firstClause(0, u.count, limit: maxCharacters, needsTail: false)
    }
}

/// One speech passage. `joins` is kept for older callers; every passage may now be packed with its
/// neighbours (a clause piece is no longer spoken on its own).
public struct ReplySpeechPassage: Equatable, Sendable {
    public let text: String
    public let joins: Bool
    public init(text: String, joins: Bool) { self.text = text; self.joins = joins }
}

/// The cutting itself, over UTF-16 offsets.
struct SpeechCutter {
    let u: [UInt16]
    init(_ u: [UInt16]) { self.u = u }

    /// Words that open a clause; a break may go before one only when a long sentence has no punctuation
    /// to break at (the meeting voice's list).
    static let clauseWords: Set<String> = ["and", "but", "or", "so", "because", "which", "while", "whereas", "although", "though",
                                          "then", "unless", "until", "since", "when", "where", "if"]

    func text(_ a: Int, _ b: Int) -> String {
        String(decoding: u[a..<b], as: UTF16.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    /// Length of `[a, b)` without its surrounding whitespace.
    func length(_ a: Int, _ b: Int) -> Int {
        var s = a, e = b
        while s < e, Self.isSpace(u[s]) { s += 1 }
        while e > s, Self.isSpace(u[e - 1]) { e -= 1 }
        return e - s
    }
    static func isSpace(_ c: UInt16) -> Bool { c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0xA0 || c == 0x2028 || c == 0x2029 }
    static func isDigit(_ c: UInt16) -> Bool { c >= 0x30 && c <= 0x39 }
    static func isLetter(_ c: UInt16) -> Bool { Unicode.Scalar(c).map { $0.properties.isAlphabetic } ?? false }

    // MARK: passages

    func passageStarts(maxCharacters: Int, firstLimit: Int, packLimit: Int) -> [Int] {
        let n = u.count
        var ends = SentenceScanner.boundaries(in: u).filter { $0 > 0 && $0 < n }
        ends.append(n)
        var sentences: [(Int, Int)] = []
        var start = 0
        for end in ends where end > start {
            if length(start, end) > 0 { sentences.append((start, end)) } else if var last = sentences.popLast() { last.1 = end; sentences.append(last) }
            start = end
        }
        guard !sentences.isEmpty else { return [] }
        // Units: whole sentences, or the pieces of one that must be cut. `whole` marks a whole sentence.
        var units: [(start: Int, end: Int, whole: Bool)] = []
        func addSentence(_ a: Int, _ b: Int, whole: Bool) {
            guard length(a, b) > packLimit else { units.append((a, b, whole)); return }
            var s = a
            for cut in evenCuts(a, b, limit: packLimit) + [b] {
                for piece in bounded(s, cut, maxCharacters: maxCharacters) { units.append((piece.0, piece.1, false)) }
                s = cut
            }
        }
        // The first passage: a short first sentence (plus more that fit), else its first clause.
        var index = 0
        var starts: [Int] = [0]
        let (a0, b0) = sentences[0]
        if length(a0, b0) <= firstLimit {
            var end = b0
            index = 1
            while index < sentences.count, length(a0, sentences[index].1) <= firstLimit { end = sentences[index].1; index += 1 }
            units.append((a0, end, true))
        } else if let cut = firstClause(a0, b0, limit: firstLimit, needsTail: true)
                    ?? firstClauseAfter(a0, b0, limit: packLimit) {
            units.append((a0, cut, false))
            addSentence(cut, b0, whole: false)
            index = 1
        } else {
            addSentence(a0, b0, whole: true)
            index = 1
        }
        let firstUnits = units.count
        for (a, b) in sentences[index...] { addSentence(a, b, whole: true) }
        // The first passage is the first unit alone: nothing is packed into it.
        guard firstUnits > 0 else { return [] }
        var passageStart = units[0].start
        var packing = false   // true once a later passage is open
        for (i, unit) in units.enumerated() where i > 0 {
            if packing, length(passageStart, unit.end) <= packLimit { continue }
            passageStart = unit.start; starts.append(unit.start); packing = true
        }
        return starts
    }

    /// `[a, b)` as pieces no longer than `maxCharacters`, cut at words only when it is longer.
    func bounded(_ a: Int, _ b: Int, maxCharacters: Int) -> [(Int, Int)] {
        guard length(a, b) > maxCharacters else { return [(a, b)] }
        let pieces = ReplySpeechPassages.split(String(decoding: u[a..<b], as: UTF16.self), maxCharacters: maxCharacters)
        guard !pieces.isEmpty else { return [(a, b)] }
        var out: [(Int, Int)] = []
        var s = a
        for piece in pieces { let e = s + piece.utf16.count; out.append((s, e)); s = e }
        return out
    }

    // MARK: clause breaks

    struct Break { let at: Int; let punctuation: Bool }

    /// Clause breaks inside `[a, b)`. A punctuation break sits just after the mark (before the space); a
    /// clause-word break sits just before the space ahead of the word.
    func breaks(_ a: Int, _ b: Int) -> [Break] {
        // Whitespace-delimited tokens that look like a URL, address or path are opaque.
        var opaque = [Bool](repeating: false, count: b - a)
        var t = a
        while t < b {
            if Self.isSpace(u[t]) { t += 1; continue }
            var e = t
            while e < b, !Self.isSpace(u[e]) { e += 1 }
            let token = String(decoding: u[t..<e], as: UTF16.self).lowercased()
            if token.contains("://") || token.hasPrefix("www.") || token.contains("@") || token.dropLast().contains("/") {
                for k in t..<e { opaque[k - a] = true }
            }
            t = e
        }
        func previousWord(_ i: Int) -> String {
            var s = i
            while s > a, !Self.isSpace(u[s - 1]) { s -= 1 }
            return String(decoding: u[s..<i], as: UTF16.self).lowercased()
        }
        func nextNonSpace(_ i: Int) -> UInt16? {
            var k = i
            while k < b, Self.isSpace(u[k]) { k += 1 }
            return k < b ? u[k] : nil
        }
        var out: [Break] = []
        var quoted = false
        var depth = 0
        var i = a
        while i < b {
            let c = u[i]
            defer { i += 1 }
            switch c {
            case 0x22: quoted.toggle(); continue                      // "
            case 0x201C: quoted = true; continue                      // “
            case 0x201D: quoted = false; continue                     // ”
            case 0x28, 0x5B: depth += 1; continue                     // ( [
            case 0x29, 0x5D: depth = max(0, depth - 1); continue      // ) ]
            default: break
            }
            guard !quoted, depth == 0, !opaque[i - a] else { continue }
            let next: UInt16? = i + 1 < b ? u[i + 1] : nil
            let before: UInt16? = i > a ? u[i - 1] : nil
            switch c {
            case 0x2C, 0x3B, 0x3A: // , ; :
                guard let next, Self.isSpace(next) else { continue }
                // "March 5, 2026", "1, 2 and 3", "3: 2".
                if let before, Self.isDigit(before), let after = nextNonSpace(i + 1), Self.isDigit(after) { continue }
                if c == 0x2C, ["e.g.", "i.e.", "eg.", "ie.", "etc."].contains(previousWord(i)) { continue }
                out.append(Break(at: i + 1, punctuation: true))
            case 0x2014: // —
                if let before, Self.isDigit(before), let next, Self.isDigit(next) { continue }
                out.append(Break(at: i + 1, punctuation: true))
            case 0x2D, 0x2013: // a spaced - or –, never between numbers ("9 – 5")
                guard let before, Self.isSpace(before), let next, Self.isSpace(next) else { continue }
                if i - 2 >= a, Self.isDigit(u[i - 2]), let after = nextNonSpace(i + 1), Self.isDigit(after) { continue }
                out.append(Break(at: i + 1, punctuation: true))
            case 0x20:
                // Before a clause word, after a letter (a comma before it is already a break).
                guard let before, Self.isLetter(before) else { continue }
                var e = i + 1
                while e < b, Self.isLetter(u[e]) { e += 1 }
                guard e > i + 1, e < b, Self.isSpace(u[e]) else { continue }
                if Self.clauseWords.contains(String(decoding: u[(i + 1)..<e], as: UTF16.self).lowercased()) {
                    out.append(Break(at: i, punctuation: false))
                }
            default: continue
            }
        }
        return out
    }

    /// The last clause break in `[a, b)` within `limit`, whose head is a complete clause of a sensible
    /// size. Punctuation is preferred; a clause word is used when there is no punctuation to break at.
    func firstClause(_ a: Int, _ b: Int, limit: Int, needsTail: Bool) -> Int? {
        let fits = breaks(a, b).filter {
            let head = length(a, $0.at)
            return head >= ReplySpeechPassages.minimumFirstClause && head <= limit &&
                (!needsTail || length($0.at, b) >= ReplySpeechPassages.minimumClause)
        }
        return (fits.last(where: \.punctuation) ?? fits.last)?.at
    }
    /// No break within the first-passage size: the first one after it (still within `limit`).
    func firstClauseAfter(_ a: Int, _ b: Int, limit: Int) -> Int? {
        let fits = breaks(a, b).filter {
            let head = length(a, $0.at)
            return head >= ReplySpeechPassages.minimumFirstClause && head <= limit && length($0.at, b) >= ReplySpeechPassages.minimumClause
        }
        return (fits.first(where: \.punctuation) ?? fits.first)?.at
    }

    /// Cuts that split `[a, b)` into the fewest even pieces of at most `limit`, at clause breaks. Stops
    /// (leaving the rest whole) where no break fits.
    func evenCuts(_ a: Int, _ b: Int, limit: Int) -> [Int] {
        let all = breaks(a, b)
        var cuts: [Int] = []
        var start = a
        while length(start, b) > limit {
            let remaining = length(start, b)
            let pieces = (remaining + limit - 1) / limit
            let target = Double(remaining) / Double(pieces)
            let usable = all.filter {
                $0.at > start && length(start, $0.at) >= ReplySpeechPassages.minimumClause &&
                    length($0.at, b) >= ReplySpeechPassages.minimumClause && length(start, $0.at) <= limit
            }
            let preferred = usable.contains(where: \.punctuation) ? usable.filter(\.punctuation) : usable
            guard let best = preferred.min(by: { abs(Double(length(start, $0.at)) - target) < abs(Double(length(start, $1.at)) - target) }) else { break }
            cuts.append(best.at); start = best.at
        }
        return cuts
    }
}
