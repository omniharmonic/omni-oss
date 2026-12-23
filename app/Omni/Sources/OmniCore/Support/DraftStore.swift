import Foundation

/// Unsent composer text, kept across relaunches: one draft per thread and one for New Chat.
///
/// The words are the owner's own and unsent, so the file is treated as private: it lives in the
/// app's Application Support folder, readable by this user only, encrypted while an iPhone or iPad
/// is locked for the first time after a restart, and left out of backups. It belongs to ONE server
/// (``bind(to:)``), and ``removeAll()`` runs whenever that server's session ends for good (sign-out,
/// a dead sign-in, another server).
@MainActor
public final class DraftStore {
    /// The New Chat box. Not a possible thread id.
    static let newChat = "\u{0}new-chat"

    private struct Saved: Codable {
        var server: String
        var drafts: [String: String]
    }

    private let file: URL?
    private let delay: Duration
    private var server = ""
    private var drafts: [String: String] = [:]
    private var pendingWrite: Task<Void, Never>?

    /// - Parameter file: where to keep the drafts; nil keeps them in memory only (tests, samples).
    /// - Parameter delay: how long typing must pause before the file is written.
    public init(file: URL? = nil, delay: Duration = .milliseconds(400)) {
        self.file = file
        self.delay = delay
    }

    /// The app's own store.
    public static func standard() -> DraftStore {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        return DraftStore(file: folder?.appendingPathComponent("com.example.omni", isDirectory: true).appendingPathComponent("drafts.json"))
    }

    /// Use the drafts of `server`. Drafts written for another server are dropped.
    func bind(to server: String) {
        guard server != self.server else { return }
        pendingWrite?.cancel()
        pendingWrite = nil
        self.server = server
        drafts = [:]
        guard let file, let data = try? Data(contentsOf: file) else { return }
        guard let saved = try? JSONDecoder().decode(Saved.self, from: data), saved.server == server else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        drafts = saved.drafts
    }

    func text(for key: String) -> String { drafts[key] ?? "" }

    /// Remember `text`; blank text forgets the draft.
    func set(_ text: String, for key: String) {
        let kept = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        guard drafts[key] != kept else { return }
        drafts[key] = kept
        guard file != nil else { return }
        pendingWrite?.cancel()
        pendingWrite = Task { [delay] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self.write()
        }
    }

    /// Write now what is waiting to be written (the app is leaving the front).
    public func flush() {
        guard pendingWrite != nil else { return }
        write()
    }

    func removeAll() {
        pendingWrite?.cancel()
        pendingWrite = nil
        drafts = [:]
        if let file { try? FileManager.default.removeItem(at: file) }
    }

    private func write() {
        pendingWrite?.cancel()
        pendingWrite = nil
        guard var file else { return }
        guard !drafts.isEmpty else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        guard let data = try? JSONEncoder().encode(Saved(server: server, drafts: drafts)) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try? data.write(to: file, options: .atomic)
        #endif
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? file.setResourceValues(values)
    }
}
