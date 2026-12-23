import Foundation
import OmniClient

/// The streamed PCM passed `OmniVoiceStream.maxBytes` (or the assembler's cap).
public struct PCMStreamOverflow: Error, Sendable {}

/// Turns streamed mono s16le chunks into Float samples. A sample split across
/// two chunks is joined: an odd trailing byte carries over to the next append.
public struct PCMFrameAssembler: Sendable {
    private let maxBytes: Int
    private var total = 0
    private var carry: UInt8?
    /// True when `finish()` found an odd byte left over (a truncated last sample).
    public private(set) var droppedTrailingByte = false

    public init(maxBytes: Int = OmniVoiceStream.maxBytes) { self.maxBytes = maxBytes }

    public mutating func append(_ data: Data) throws -> [Float] {
        total += data.count
        guard total <= maxBytes else { throw PCMStreamOverflow() }
        var bytes = [UInt8](); bytes.reserveCapacity(data.count + 1)
        if let carry { bytes.append(carry) }
        bytes.append(contentsOf: data)
        carry = bytes.count % 2 == 1 ? bytes.removeLast() : nil
        var samples = [Float](); samples.reserveCapacity(bytes.count / 2)
        var index = 0
        while index < bytes.count {
            let value = Int16(bitPattern: UInt16(bytes[index]) | UInt16(bytes[index + 1]) << 8)
            samples.append(Float(value) / 32768)
            index += 2
        }
        return samples
    }

    public mutating func finish() {
        droppedTrailingByte = carry != nil
        carry = nil
    }
}

/// Tracks scheduled-but-unplayed buffers for one streamed passage.
public struct StreamPlaybackLedger: Sendable {
    private var pending = 0
    private var hasEnded = false
    private var underrunReported = false
    public init() {}
    public mutating func scheduled() { pending += 1 }
    /// A buffer finished playing. Returns true exactly once per passage: the
    /// first time nothing is pending before the stream ended (an underrun).
    public mutating func played() -> Bool {
        pending = max(0, pending - 1)
        guard pending == 0, !hasEnded, !underrunReported else { return false }
        underrunReported = true
        return true
    }
    public mutating func ended() { hasEnded = true }
    public var isComplete: Bool { hasEnded && pending == 0 }
}

/// Feeds one streamed passage to an audio player and knows, buffer by buffer, what has been
/// heard. A fast engine delivers a whole passage in one burst; the feed hands the player a few
/// seconds at a time and keeps the rest, so when the player loses what it was holding (its audio
/// engine stopped: a route change, an interruption, the app coming back from the background) the
/// unheard buffers are put back and played again instead of the reply going silent.
public struct StreamPlaybackFeed<Buffer> {
    public struct Item {
        /// Unique per hand-off: a buffer handed out again after `requeueInFlight` gets a new id,
        /// so a late callback for the old hand-off is ignored.
        public let id: Int
        public let buffer: Buffer
        public let seconds: Double
    }
    private var queued: [(buffer: Buffer, seconds: Double)] = []
    private var inFlight: [Item] = []
    private var nextID = 0
    private var underrunReported = false
    public let aheadSeconds: Double
    public private(set) var hasEnded = false
    /// Seconds received from the stream, and seconds reported heard.
    public private(set) var receivedSeconds = 0.0
    public private(set) var heardSeconds = 0.0
    /// How many times the unheard buffers were put back.
    public private(set) var requeues = 0
    public private(set) var underruns = 0

    public init(aheadSeconds: Double = 4) { self.aheadSeconds = max(0.05, aheadSeconds) }

    public mutating func append(_ buffer: Buffer, seconds: Double) {
        guard seconds > 0, seconds.isFinite else { return }
        queued.append((buffer, seconds)); receivedSeconds += seconds
    }
    /// The stream has no more audio.
    public mutating func end() { hasEnded = true }
    public var inFlightSeconds: Double { inFlight.reduce(0) { $0 + $1.seconds } }
    public var hasInFlight: Bool { !inFlight.isEmpty }
    public var isComplete: Bool { hasEnded && queued.isEmpty && inFlight.isEmpty }
    /// The buffers to hand to the player now, in order: enough to keep `aheadSeconds` in it.
    public mutating func take() -> [Item] {
        var taken: [Item] = []
        var ahead = inFlightSeconds
        while !queued.isEmpty, ahead < aheadSeconds {
            let next = queued.removeFirst()
            let item = Item(id: nextID, buffer: next.buffer, seconds: next.seconds)
            nextID += 1; ahead += next.seconds
            inFlight.append(item); taken.append(item)
        }
        return taken
    }
    public enum Heard: Equatable, Sendable {
        /// A callback for a hand-off that is no longer current. Nothing changes.
        case stale
        case counted
        /// Counted, and the player has nothing left although the stream has not ended (reported once per passage).
        case underrun
    }
    /// The player reported the hand-off `id` heard.
    public mutating func heard(_ id: Int) -> Heard {
        guard let index = inFlight.firstIndex(where: { $0.id == id }) else { return .stale }
        heardSeconds += inFlight.remove(at: index).seconds
        guard inFlight.isEmpty, queued.isEmpty, !hasEnded, !underrunReported else { return .counted }
        underrunReported = true; underruns += 1
        return .underrun
    }
    /// The player lost what it was holding: every unheard buffer goes back to the front, in order.
    public mutating func requeueInFlight() {
        guard !inFlight.isEmpty else { return }
        queued.insert(contentsOf: inFlight.map { ($0.buffer, $0.seconds) }, at: 0)
        inFlight = []; requeues += 1
    }
    /// How long the player may go without reporting a buffer heard before it is taken as stalled:
    /// the buffer it should be playing, plus `margin`. Nil when it holds nothing.
    public func stallSeconds(margin: Double) -> Double? {
        inFlight.first.map { $0.seconds + margin }
    }
}

/// What happened to one streamed passage, in numbers only (no text).
public struct StreamPassageSummary: Sendable, Equatable {
    public enum Outcome: String, Sendable, Codable { case played, truncated, failedBeforeAudio, stalled, cancelled }
    public var bytes = 0
    public var receivedSeconds = 0.0
    public var heardSeconds = 0.0
    public var restarts = 0
    public var underruns = 0
    public var outcome = Outcome.cancelled
    public init() {}
}
