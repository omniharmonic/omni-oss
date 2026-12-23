import Foundation
import Observation
import OmniClient
import PrismTransport

/// What the markdown said an attachment is: `![…](…)` is a picture, `[▶ …](…)` a video, `[♪ …](…)`
/// audio (music or speech). A hint
/// only — ``MediaLoader`` decides by the type the server sends.
public enum MediaKind: String, Equatable, Sendable {
    case image
    case video
    case audio
}

/// `GET /api/attachments/:id` with the device bearer. `LiveOmniService` is the real one.
public protocol AttachmentService: Sendable {
    /// The bytes and the `Content-Type`. A 404 means the attachment is gone from the vault.
    func attachment(id: String) async throws -> (Data, String)
}

extension LiveOmniService: AttachmentService {
    public func attachment(id: String) async throws -> (Data, String) { try await client.attachment(id: id) }
}

/// What an inline attachment shows.
public enum MediaState: Equatable, Sendable {
    case loading
    case image(Data)
    /// A type AVFoundation plays (MP4, QuickTime, M4V). `mime` without parameters.
    case video(Data, mime: String)
    /// A sound AVFoundation plays (MP3, FLAC, WAV, AAC/M4A). `mime` without parameters.
    case audio(Data, mime: String)
    /// Anything else (including WebM, which AVFoundation cannot play): a plain row with the title.
    case other(Data, mime: String)
    /// 404/410: the owning note was deleted or trashed.
    case missing
    case failed(String)
}

/// Pictures already loaded this app session, by attachment id, so scrolling back does not
/// fetch them again. Memory only (never disk), bounded; videos are not kept.
public final class MediaCache: @unchecked Sendable {
    public static let shared = MediaCache(limit: 50 * 1024 * 1024)

    private final class Entry {
        let data: Data
        let mime: String
        init(data: Data, mime: String) { self.data = data; self.mime = mime }
    }
    private let cache = NSCache<NSString, Entry>()

    public init(limit: Int) {
        cache.totalCostLimit = limit
    }

    func get(_ id: String) -> (Data, String)? {
        cache.object(forKey: id as NSString).map { ($0.data, $0.mime) }
    }

    func put(_ id: String, data: Data, mime: String) {
        cache.setObject(Entry(data: data, mime: mime), forKey: id as NSString, cost: data.count)
    }

    /// Forget everything: on sign-out and on a server change (another account's pictures
    /// must not be drawn from memory).
    public func removeAll() {
        cache.removeAllObjects()
    }

    public func contains(_ id: String) -> Bool { get(id) != nil }
}

/// A temporary copy of a video for AVPlayer (which needs a file URL; the server's URL needs the
/// bearer). The file lives exactly as long as this object: it is deleted in `deinit`, so it
/// survives the player going full screen and goes when the row's state (or a cancelled write)
/// is let go.
public final class TemporaryMediaFile: Sendable {
    public let url: URL

    /// Writes `data` off the main thread. Nil when the write failed or the task was cancelled
    /// (the partial file is removed either way).
    public static func write(_ data: Data, fileExtension: String, directory: URL = FileManager.default.temporaryDirectory) async -> TemporaryMediaFile? {
        let url = directory.appendingPathComponent("omni-media-\(UUID().uuidString).\(fileExtension)")
        let file = TemporaryMediaFile(url: url)
        #if os(iOS)
        let options: Data.WritingOptions = [.atomic, .completeFileProtection]
        #else
        let options: Data.WritingOptions = [.atomic]  // no data-protection classes on the Mac
        #endif
        let written = await Task.detached(priority: .userInitiated) { () -> Bool in
            (try? data.write(to: url, options: options)) != nil
        }.value
        guard written, !Task.isCancelled else { return nil }  // `file` deinit removes it
        return file
    }

    private init(url: URL) { self.url = url }

    deinit { try? FileManager.default.removeItem(at: url) }
}

/// Loads one inline picture or video for an answer.
@MainActor @Observable
public final class MediaLoader {
    public let attachmentID: String
    public let alt: String
    public let kind: MediaKind
    public private(set) var state: MediaState = .loading
    /// Set by the view from its environment before ``load()``.
    @ObservationIgnored public var service: (any AttachmentService)?
    @ObservationIgnored private let cache: MediaCache

    public init(attachmentID: String, alt: String, kind: MediaKind, service: (any AttachmentService)?, cache: MediaCache = .shared) {
        self.attachmentID = attachmentID
        self.alt = alt
        self.kind = kind
        self.service = service
        self.cache = cache
        if let (data, mime) = cache.get(attachmentID) { state = Self.state(data: data, mime: mime) }
    }

    /// The loader a view should use for `attachmentID`: `current` when it is for that id, else a
    /// fresh one. A recycled row whose block now names a different attachment must not keep
    /// showing the old picture.
    public static func matching(_ current: MediaLoader?, attachmentID: String, alt: String, kind: MediaKind, service: (any AttachmentService)?, cache: MediaCache = .shared) -> MediaLoader {
        if let current, current.attachmentID == attachmentID { return current }
        return MediaLoader(attachmentID: attachmentID, alt: alt, kind: kind, service: service, cache: cache)
    }

    /// What a gone attachment says instead of a spinner.
    public var missingMessage: String {
        switch kind {
        case .image: "This picture is no longer in your vault."
        case .video: "This video is no longer in your vault."
        case .audio: "This audio is no longer in your vault."
        }
    }

    /// Fetch, unless already shown. Safe to call again after a failure (Try Again).
    public func load() async {
        switch state {
        case .loading, .failed: break
        default: return
        }
        guard let service else {
            state = .failed("Pictures can't be loaded here.")
            return
        }
        state = .loading
        do {
            let (data, mime) = try await service.attachment(id: attachmentID)
            let next = Self.state(data: data, mime: mime)
            if case .image = next { cache.put(attachmentID, data: data, mime: mime) }
            state = next
        } catch is CancellationError {
            // The row scrolled away; the next appearance tries again.
        } catch {
            if let status = (error as? PrismError)?.httpStatus, status == 404 || status == 410 {
                state = .missing
            } else {
                state = .failed(PlainLanguage.readMessage(for: error))
            }
        }
    }

    /// A file name for sharing or playing: the title (path characters removed) + an extension
    /// for `mime`.
    public func fileName(mime: String) -> String {
        let cleaned = String(alt.unicodeScalars.filter { $0.value >= 0x20 && !"/\\:\"*?<>|".unicodeScalars.contains($0) && $0.value != 0x7F }.map(Character.init))
            .trimmingCharacters(in: .whitespaces)
        let stem = cleaned.isEmpty || cleaned.hasPrefix(".") ? "Omni media" : String(cleaned.prefix(80))
        return "\(stem).\(Self.fileExtension(for: mime))"
    }

    public static func fileExtension(for mime: String) -> String {
        switch mime {
        case "image/png": return "png"
        case "image/jpeg": return "jpg"
        case "image/webp": return "webp"
        case "image/gif": return "gif"
        case "image/avif": return "avif"
        case "image/heic": return "heic"
        case "video/mp4": return "mp4"
        case "video/quicktime": return "mov"
        case "video/x-m4v": return "m4v"
        case "video/webm": return "webm"
        case "audio/mpeg", "audio/mp3": return "mp3"
        case "audio/flac", "audio/x-flac": return "flac"
        case "audio/wav", "audio/x-wav", "audio/wave": return "wav"
        case "audio/mp4", "audio/x-m4a", "audio/aac": return "m4a"
        default: return "bin"
        }
    }

    /// Sound types AVFoundation plays on macOS and iOS. Ogg/Opus/WebM audio are not among them.
    static let playableAudio: Set<String> = [
        "audio/mpeg", "audio/mp3", "audio/flac", "audio/x-flac", "audio/wav", "audio/x-wav", "audio/wave",
        "audio/mp4", "audio/x-m4a", "audio/aac",
    ]

    /// Decide by the loaded type, not by the markdown's hint.
    static func state(data: Data, mime: String) -> MediaState {
        let base = mime.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        if base.hasPrefix("image/") { return .image(data) }
        if ["video/mp4", "video/quicktime", "video/x-m4v"].contains(base) { return .video(data, mime: base) }
        if playableAudio.contains(base) { return .audio(data, mime: base) }
        return .other(data, mime: base.isEmpty ? "application/octet-stream" : base)
    }
}

/// When an inline video must stop: scrolled out of view, or its thread closed. A thread's rows
/// are an eager stack (never released while the thread is open), so without this a video kept
/// playing, with sound, off screen. The player's own `pause` is passed in; gates are held
/// weakly, so a released row is simply forgotten.
@MainActor
public final class PlaybackGate {
    private let pause: @MainActor () -> Void

    public init(pause: @escaping @MainActor () -> Void) {
        self.pause = pause
        Self.live.removeAll { $0.gate == nil }
        Self.live.append(Weak(self))
    }

    /// Scroll visibility changed (`onScrollVisibilityChange`). Out of view pauses; coming back
    /// does not start it again (the person presses play).
    public func visibilityChanged(_ visible: Bool) {
        if !visible { pause() }
    }

    /// Pause every inline video (a thread was closed).
    public static func pauseAll() {
        live.removeAll { $0.gate == nil }
        for entry in live { entry.gate?.pause() }
    }

    private struct Weak {
        weak var gate: PlaybackGate?
        init(_ gate: PlaybackGate) { self.gate = gate }
    }
    private static var live: [Weak] = []
}
