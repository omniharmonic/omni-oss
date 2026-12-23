import Foundation
import Observation
import OmniClient
import UniformTypeIdentifiers

/// One attachment in the composer: being uploaded, ready to send, or failed.
public struct ComposerAttachment: Identifiable, Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case uploading
        case ready(OmniUpload)
        case failed(String)
    }

    public enum Kind: Equatable, Sendable {
        /// A picture: the model sees it.
        case image
        /// A document: the agent reads it from disk with its file tool.
        case file
    }

    public let id: UUID
    public let kind: Kind
    public let name: String
    /// A picture: the JPEG that is uploaded (2048 px at most); the chip draws it. Empty for a document.
    public let preview: Data
    /// Bytes that are uploaded.
    public let size: Int
    /// A document: the app's own copy, uploaded from disk and deleted when the chip leaves.
    public let file: URL?
    public var state: State

    public var upload: OmniUpload? {
        if case .ready(let upload) = state { return upload }
        return nil
    }
}

/// The attachments waiting in one composer.
///
/// A picture is downsized to a JPEG before it leaves the device; a document is copied into the
/// app's temporary folder and sent from there. Each is uploaded at once (two at a time, the rest
/// wait) so Send is quick. A message carries four pictures at most (6 MB together) and five
/// documents (25 MB each). Removing a chip cancels its upload, or asks the server to delete the
/// unsent file.
@MainActor
@Observable
public final class AttachmentTray {
    public static let maxCount = OmniClient.turnMaxAttachments
    public static let maxBytes = OmniClient.turnMaxAttachmentBytes
    public static let maxFiles = OmniClient.turnMaxFiles
    public static let maxFileBytes = OmniClient.fileMaxBytes
    private static let maxConcurrent = 2
    /// At most this much is read from a picture file; it is made smaller before it is sent.
    private static let maxPictureSourceBytes = 100 * 1024 * 1024

    public private(set) var items: [ComposerAttachment] = []
    /// Why the last attachment could not be added (plain words); cleared by the next that can.
    public private(set) var problem: String?
    /// Why a PICTURE cannot be attached here right now (the conversation's model reads text only).
    /// Documents are not affected: the agent reads them with its file tool on any model.
    public var imageBlock: String?
    /// Set by an email draft's edit sheet: the files here are being added to that draft, not to a
    /// message. Then the draft's limits apply instead of a message's (five files and 18 MB for the
    /// whole email, counting what the draft already carries), a picture needs no model that sees,
    /// and a picture chosen as a FILE is sent as it is (see ``addFile(at:)``).
    public var draftRoom: DraftRoom?

    /// What an email draft still has room for, besides what is already in this tray.
    public struct DraftRoom: Equatable, Sendable {
        /// Files the draft can still take.
        public var count: Int
        /// Bytes the draft can still take.
        public var bytes: Int
        public init(count: Int, bytes: Int) {
            self.count = count
            self.bytes = bytes
        }
    }

    private let service: any OmniService
    private let describe: @MainActor (any Error) -> String?
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var waiting: [UUID] = []
    private var running = 0

    public init(service: any OmniService, describe: @escaping @MainActor (any Error) -> String?) {
        self.service = service
        self.describe = describe
    }

    public var isEmpty: Bool { items.isEmpty }
    public var isUploading: Bool { items.contains { $0.state == .uploading } }
    /// The uploads a message would carry now.
    public var ready: [ComposerAttachment] { items.filter { $0.upload != nil } }
    public var hasReadyImage: Bool { ready.contains { $0.kind == .image } }
    private var imageCount: Int { items.count { $0.kind == .image } }
    private var fileCount: Int { items.count { $0.kind == .file } }
    public var canAddImage: Bool { draftRoom.map { items.count < $0.count } ?? (imageCount < Self.maxCount) }
    public var canAddFile: Bool { draftRoom.map { items.count < $0.count } ?? (fileCount < Self.maxFiles) }
    /// How many more pictures the photo picker may offer.
    public var imageRoom: Int { max(0, draftRoom.map { $0.count - items.count } ?? (Self.maxCount - imageCount)) }

    /// Pictures the server stores as they are; a draft sends such a file unchanged when it was chosen as a file.
    private static let originalPictureExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp"]
    public static let tooManyForEmail = "An email can carry at most \(OmniClient.draftAttachmentMaxCount) attachments."

    /// Why a file of `size` bytes does not fit the draft (with the numbers), or nil when it does.
    /// Nil too when this tray is not adding to a draft.
    func draftProblem(adding size: Int, name: String) -> String? {
        guard let room = draftRoom else { return nil }
        guard items.count < room.count else { return Self.tooManyForEmail }
        let mine = items.reduce(0) { $0 + $1.size }
        guard mine + size > room.bytes else { return nil }
        let limit = AttachmentText.size(OmniClient.draftAttachmentMaxBytes)
        let used = OmniClient.draftAttachmentMaxBytes - room.bytes + mine
        let already = used > 0 ? ", and \(AttachmentText.size(used)) is already attached" : ""
        return "\(name) is \(AttachmentText.size(size)). An email’s attachments can be at most \(limit) together\(already)."
    }

    /// Take every chip away (the edit was cancelled): uploads stop, and what the server holds is deleted.
    public func removeAll() {
        for id in items.map(\.id) { remove(id) }
        problem = nil
    }

    public func clearProblem() { problem = nil }

    private static let tooManyPictures = "A message can carry at most \(maxCount) pictures."
    private static let tooManyFiles = "A message can carry at most \(maxFiles) files."
    public static let unsupportedFile = AttachmentText.unsupported

    /// Add a picture from the photo library, the camera, the pasteboard or a drop. `data` is the
    /// original; it is downsized here, off the main actor.
    public func add(_ data: Data, name: String?) async {
        if draftRoom == nil, let imageBlock {
            problem = imageBlock
            return
        }
        guard canAddImage else {
            problem = draftRoom == nil ? Self.tooManyPictures : Self.tooManyForEmail
            return
        }
        guard let jpeg = await Task.detached(priority: .userInitiated, operation: { ImageDownsizer.jpeg(from: data) }).value else {
            problem = "That isn’t a picture this device can read."
            return
        }
        guard canAddImage else {
            problem = draftRoom == nil ? Self.tooManyPictures : Self.tooManyForEmail
            return
        }
        if draftRoom != nil {
            if let why = draftProblem(adding: jpeg.count, name: ImageDownsizer.jpegName(name)) {
                problem = why
                return
            }
        } else {
            guard jpeg.count <= OmniClient.uploadMaxBytes, items.filter({ $0.kind == .image }).reduce(jpeg.count, { $0 + $1.size }) <= Self.maxBytes else {
                problem = "That picture is too large to attach with the others."
                return
            }
        }
        problem = nil
        enqueue(ComposerAttachment(id: UUID(), kind: .image, name: ImageDownsizer.jpegName(name), preview: jpeg, size: jpeg.count, file: nil, state: .uploading))
    }

    /// Add a file the owner chose, dropped or pasted: a picture goes the picture's way (made
    /// smaller, shown to the model); a document on the server's list is copied and uploaded as it
    /// is; anything else is refused here, before anything is read. The caller holds whatever
    /// access the URL needs (a security scope) until this returns.
    public func addFile(at url: URL) async {
        let ext = url.pathExtension.lowercased()
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        // For an email draft a picture CHOSEN AS A FILE is sent as it is (the recipient gets the
        // original), when it is a kind the server stores unchanged and within its 5 MB a picture.
        // Any other picture (a larger one, HEIC, TIFF) is made a smaller JPEG, as from the photo library.
        let asOriginal = draftRoom != nil && Self.originalPictureExtensions.contains(ext) && size > 0 && size <= OmniClient.uploadMaxBytes
        if !OmniClient.documentExtensions.contains(ext) && !asOriginal {
            // A raster picture only: SVG is markup, not pixels.
            guard let type = UTType(filenameExtension: ext), type.conforms(to: .image), !type.conforms(to: .svg) else {
                problem = Self.unsupportedFile
                return
            }
            guard size <= Self.maxPictureSourceBytes, let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
                problem = "That picture can’t be read."
                return
            }
            await add(data, name: url.lastPathComponent)
            return
        }
        guard canAddFile else {
            problem = draftRoom == nil ? Self.tooManyFiles : Self.tooManyForEmail
            return
        }
        guard size > 0 else {
            problem = "That file is empty or can’t be read."
            return
        }
        // An email draft: said here, with the numbers, before anything is copied or uploaded.
        if let why = draftProblem(adding: size, name: url.lastPathComponent) {
            problem = why
            return
        }
        guard size <= Self.maxFileBytes else {
            problem = "That file is larger than 25 MB."
            return
        }
        // The app's own copy: the upload (and a retry) must not depend on access that ends with this call.
        let name = url.lastPathComponent
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("omni-attach-\(UUID().uuidString).\(ext)")
        let copied = await Task.detached(priority: .userInitiated) { (try? FileManager.default.copyItem(at: url, to: copy)) != nil }.value
        guard copied else {
            problem = "That file can’t be read."
            return
        }
        guard canAddFile, draftProblem(adding: size, name: name) == nil else {
            try? FileManager.default.removeItem(at: copy)
            problem = draftProblem(adding: size, name: name) ?? Self.tooManyFiles
            return
        }
        problem = nil
        enqueue(ComposerAttachment(id: UUID(), kind: .file, name: name, preview: Data(), size: size, file: copy, state: .uploading))
    }

    private func enqueue(_ item: ComposerAttachment) {
        items.append(item)
        waiting.append(item.id)
        pump()
    }

    /// Try a failed upload again.
    public func retry(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }), case .failed = items[index].state else { return }
        items[index].state = .uploading
        waiting.append(id)
        pump()
    }

    /// Take a chip away: stop its upload, or delete the file the server already holds.
    public func remove(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let item = items.remove(at: index)
        waiting.removeAll { $0 == id }
        tasks.removeValue(forKey: id)?.cancel()
        Self.discardCopy(item)
        if let upload = item.upload {
            let service = service
            Task { try? await service.deleteUpload(upload.id) }
        }
    }

    /// The message is being sent: hand over the ready uploads and clear the tray. Failed chips go
    /// with it (they were never part of the message).
    public func takeReady() -> [ComposerAttachment] {
        let taken = ready
        for item in items where item.upload == nil {
            tasks.removeValue(forKey: item.id)?.cancel()
            Self.discardCopy(item)
        }
        // What is on the server no longer needs the local copy.
        taken.forEach(Self.discardCopy)
        items = []
        waiting = []
        return taken
    }

    /// A message that was not sent gives its attachments back (they are still on the server).
    public func restore(_ attachments: [ComposerAttachment]) {
        let known = Set(items.map(\.id))
        items.insert(contentsOf: attachments.filter { !known.contains($0.id) }, at: 0)
    }

    private static func discardCopy(_ item: ComposerAttachment) {
        if let file = item.file { try? FileManager.default.removeItem(at: file) }
    }

    private func pump() {
        while running < Self.maxConcurrent, !waiting.isEmpty {
            let id = waiting.removeFirst()
            guard let item = items.first(where: { $0.id == id }) else { continue }
            running += 1
            tasks[id] = Task { [weak self, service] in
                let result: Result<OmniUpload, any Error>
                do {
                    if let file = item.file {
                        result = .success(try await service.uploadFile(file, filename: item.name))
                    } else {
                        result = .success(try await service.uploadImage(item.preview, filename: item.name))
                    }
                } catch { result = .failure(error) }
                self?.finished(id, result)
            }
        }
    }

    private func finished(_ id: UUID, _ result: Result<OmniUpload, any Error>) {
        running -= 1
        tasks.removeValue(forKey: id)
        if let index = items.firstIndex(where: { $0.id == id }) {
            switch result {
            case .success(let upload): items[index].state = .ready(upload)
            case .failure(let error): items[index].state = .failed(describe(error) ?? "The upload didn't finish.")
            }
        } else if case .success(let upload) = result {
            // Removed while it was uploading: the file is on the server with nobody to send it.
            let service = service
            Task { try? await service.deleteUpload(upload.id) }
        }
        pump()
    }
}
