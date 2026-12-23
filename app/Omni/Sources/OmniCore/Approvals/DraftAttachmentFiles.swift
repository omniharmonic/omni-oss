import Foundation
import OmniClient

/// Where a draft's file is put so the system viewer (Quick Look) can open it: a folder of its
/// own per file, inside the app's temporary directory, named by the file's sha256. The viewer
/// shows the file's name, so the file keeps a safe form of it.
public enum DraftAttachmentFiles {
    static var root: URL { FileManager.default.temporaryDirectory.appendingPathComponent("omni-draft-attachments", isDirectory: true) }

    /// The name on disk: the draft's name without anything that could leave the folder.
    public static func fileName(for attachment: DraftAttachment) -> String {
        let cleaned = String(attachment.name.unicodeScalars.map { scalar -> Character in
            scalar == "/" || scalar == ":" || scalar == "\\" || scalar.value < 0x20 || scalar.value == 0x7F ? "_" : Character(scalar)
        })
        let trimmed = cleaned.trimmingCharacters(in: .whitespaces)
        let name = trimmed.hasPrefix(".") ? "_" + trimmed.dropFirst() : trimmed
        return name.isEmpty ? "attachment" : String(name.prefix(150))
    }

    /// Write `data` (already checked against `attachment.sha256`) and answer where it is.
    public static func save(_ data: Data, for attachment: DraftAttachment) throws -> URL {
        let folder = root.appendingPathComponent(attachment.sha256, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(fileName(for: attachment), isDirectory: false)
        try data.write(to: url, options: [.atomic])
        return url
    }

    /// "PDF", "Word document", "Picture": the type in a word, from what the server read in the content.
    public static func kindLabel(_ attachment: DraftAttachment) -> String {
        switch attachment.mime {
        case "application/pdf": return "PDF"
        case "application/vnd.openxmlformats-officedocument.wordprocessingml.document": return "Word document"
        case "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet": return "Excel workbook"
        case "application/vnd.openxmlformats-officedocument.presentationml.presentation": return "PowerPoint"
        case "text/csv": return "CSV"
        case "text/markdown": return "Markdown"
        case "application/json": return "JSON"
        case "text/plain": return "Text"
        default: return attachment.isImage ? "Picture" : attachment.mime
        }
    }

    /// "PDF · 48 KB"
    public static func detail(_ attachment: DraftAttachment) -> String {
        "\(kindLabel(attachment)) · \(AttachmentText.size(attachment.size))"
    }

    /// "1 attachment" / "3 attachments"
    public static func count(_ n: Int) -> String { n == 1 ? "1 attachment" : "\(n) attachments" }

    /// Remove every file opened so far (on launch and when the person signs out).
    public static func clear() {
        try? FileManager.default.removeItem(at: root)
    }
}
