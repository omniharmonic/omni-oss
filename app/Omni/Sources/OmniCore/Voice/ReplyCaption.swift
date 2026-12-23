import Foundation

/// The reply caption: the words Omni has queued to say, split into what has been heard and what is still to come.
///
/// Timing follows the audio actually played, one passage at a time. `begin` opens a span over the passage that
/// starts playing, `advanced` reveals its words in proportion to the played position (weighted by characters), and
/// `finish` reveals the whole passage and calibrates the speaking rate used when a passage's duration is unknown.
/// The caption only moves forward: `advanced` never lowers `spokenCount`, and `keepingProgress(of:)` lets a caller
/// that recomputes from the stored caption on every tick hold on to the furthest point it has already shown.
public struct ReplyCaption: Equatable, Sendable {
    public static let initialSecondsPerCharacter = 0.065
    public static let rateRange = 0.03...0.15

    public private(set) var words: [String] = []
    public private(set) var spokenCount = 0
    public private(set) var secondsPerCharacter = ReplyCaption.initialSecondsPerCharacter

    /// The passage that is playing now.
    private struct Span: Equatable, Sendable {
        let serial: Int
        let start: Int
        let weights: [Int]
        let chars: Int
        let duration: Double?
        let beganAt: Double
        var count: Int { weights.count }
    }

    private var span: Span?
    /// Counts spans ever opened, so two spans with identical values are still told apart. `clear` keeps it.
    private var spanSerial = 0

    public init() {}

    public var spoken: String { words.prefix(spokenCount).joined(separator: " ") }
    public var upcoming: String { words.dropFirst(spokenCount).joined(separator: " ") }

    /// Appends the text's whitespace-separated words to the caption.
    public mutating func queue(_ text: String) {
        words.append(contentsOf: Self.split(text))
    }

    /// Opens a span over `passage`, which starts playing at `now`. `duration` is the passage's length in seconds when known.
    public mutating func begin(_ passage: String, duration: Double?, at now: Double) {
        let passageWords = Self.split(passage)
        let start = spokenCount
        let remaining = words.count - start
        if remaining < passageWords.count {
            words.append(contentsOf: passageWords[max(remaining, 0)...])
        }
        let weights = passageWords.map { $0.count + 1 }
        spanSerial += 1
        span = Span(serial: spanSerial, start: start, weights: weights,
                    chars: weights.reduce(0, +), duration: duration, beganAt: now)
    }

    /// A copy revealed up to the played position. `playedSeconds` is the passage's played time when known;
    /// otherwise the time since `begin` stands in. Never reveals the passage's last word before `finish`.
    public func advanced(playedSeconds: Double?, now: Double) -> ReplyCaption {
        guard let span, span.count > 0 else { return self }
        let chars = Double(span.chars)
        let duration = span.duration ?? secondsPerCharacter * chars
        let position = max(playedSeconds ?? (now - span.beganAt), 0)
        let fraction = duration > 0 ? min(position / duration, 1) : 1
        let budget = fraction * chars
        var revealed = 0
        var total = 0
        for weight in span.weights {
            guard Double(total + weight) <= budget else { break }
            total += weight
            revealed += 1
        }
        revealed = min(revealed, span.count - 1)
        var copy = self
        copy.spokenCount = max(spokenCount, span.start + revealed)
        return copy
    }

    /// This caption, but never behind `earlier` when both show the same open span. A caller that recomputes
    /// `advanced` from the stored caption on every tick passes its last shown result here, so a lower position
    /// (for example a position source that falls back to elapsed time) never moves the caption backwards.
    public func keepingProgress(of earlier: ReplyCaption) -> ReplyCaption {
        guard let span, earlier.span == span, earlier.spokenCount > spokenCount else { return self }
        var copy = self
        copy.spokenCount = min(earlier.spokenCount, words.count)
        return copy
    }

    /// The passage finished playing at `now`: reveal all of it, calibrate the speaking rate, and close the span.
    public mutating func finish(at now: Double) {
        guard let span else { return }
        spokenCount = span.start + span.count
        if span.chars > 0 {
            let elapsed = span.duration ?? (now - span.beganAt)
            let sample = min(max(elapsed / Double(span.chars), Self.rateRange.lowerBound), Self.rateRange.upperBound)
            secondsPerCharacter = 0.7 * secondsPerCharacter + 0.3 * sample
        }
        self.span = nil
    }

    /// Empties the words, the count and the span. The calibrated rate is kept.
    public mutating func clear() {
        words = []
        spokenCount = 0
        span = nil
    }

    private static func split(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }
}
