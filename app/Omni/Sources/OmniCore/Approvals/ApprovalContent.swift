import Foundation
import OmniClient

/// Exactly what an approval would send, laid out for reading. Every key of the payload is
/// shown: the ones this build knows get a label, anything else is listed as it is, so a
/// field can never ride along unseen.
public struct ApprovalContent: Equatable, Sendable {
    public struct Field: Equatable, Sendable, Identifiable {
        public let key: String
        public let label: String
        public let value: String
        public var id: String { key }
    }

    /// "Email", "Reply", "Message", …
    public let kindLabel: String
    /// Recipients, subject, times, amounts — the short fields, in reading order.
    public let fields: [Field]
    /// The long text (an email's body, a tweet's text), untruncated.
    public let body: String?
    /// The payload key ``body`` came from.
    public let bodyKey: String?
    /// The files an email draft carries, in order: each is shown by name, type and size, and opens
    /// from the server's copy. Empty when there are none, and when the payload's `attachments` is
    /// not a well-formed list (it is then listed in ``fields`` as it is, like any unknown key).
    public let attachments: [DraftAttachment]
    /// Payload rows kept out of the card's first view and shown under "Show details": an
    /// iMessage/SMS draft's chat id (it spells out the full number, which the header shows
    /// masked) and its thread id; a Matrix room id once the server has named the room ("Sam on
    /// WhatsApp" leads as To). Part of what is approved, so never dropped; empty otherwise.
    public let details: [Field]
    /// Draft recipients who were not on the item it answers, as written (sorted). Their entries in
    /// ``fields`` read "<address> (New recipient)".
    public let newRecipients: [String]
    /// A device sign-in's matching code (`matchCode`, e.g. "482 913"), shown on the sign-in
    /// page the request came from. The owner compares the two before approving: a card
    /// whose code differs from — or is missing on — his sign-in page is someone else's.
    public let matchCode: String?
    /// What to do with ``matchCode`` (device sign-ins only): the instruction when there is a
    /// code, a warning when there is none.
    public var matchCodeNotice: String? {
        guard kindLabel == Self.deviceSignInLabel else { return nil }
        return matchCode == nil ? Self.noMatchCodeWarning : Self.matchCodeInstruction
    }

    /// One line for a list row: "Email to kevin@example.com".
    public var headline: String {
        if let what = fields.first(where: { $0.key == "title" }), kindLabel == "Command" || kindLabel == "Action" { return what.value }
        if kindLabel == Self.deviceSignInLabel {
            return fields.first(where: { $0.key == "label" }).map { "\(kindLabel): \($0.value)" } ?? kindLabel
        }
        if let to = fields.first(where: { ["roomLabel", "newConversation.to", "to", "expectTo", "attendees", "roomId"].contains($0.key) }) {
            return "\(kindLabel) to \(to.value)"
        }
        return kindLabel
    }

    public init(_ approval: Approval) {
        self.init(kind: approval.kind, payload: approval.payload, newRecipients: approval.newRecipients, roomLabel: approval.roomLabel)
    }

    /// The payload keys that hold people a draft goes to.
    static let recipientKeys: Set<String> = ["to", "cc", "expectTo", "attendees"]

    /// `roomLabel`: the server's readable name for a message draft's room ("Sam on WhatsApp").
    /// It leads as "To"; the room id it stands for is still listed below it.
    public init(kind: ApprovalKind, payload: JSONValue, newRecipients: Set<String> = [], roomLabel: RoomLabel? = nil) {
        let spec = Self.spec(for: kind)
        kindLabel = spec.label
        let object = payload.objectValue ?? [:]
        var fields: [Field] = []
        var seen = Set<String>()
        if kind == .message, let label = roomLabel?.label.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            fields.append(Field(key: "roomLabel", label: "To", value: label))
        }
        if kind == .deviceSignIn, let code = object["matchCode"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty {
            // Shown on its own, at the top (not as one more row), and not repeated below.
            matchCode = code
            seen.insert("matchCode")
        } else {
            matchCode = nil
        }
        var details: [Field] = []
        if kind == .message, let n = object["newConversation"]?.objectValue, let handle = n["handle"]?.stringValue, !handle.isEmpty {
            // A draft that STARTS a conversation: he approves the exact address, so it is shown in
            // full, with the name the server knows for it (never the agent's) and the service.
            seen.insert("newConversation")
            let name = n["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            fields.append(Field(key: "newConversation.to", label: "To", value: name.isEmpty ? "\(handle) (\(CardText.unknownAddress))" : "\(name) at \(handle)"))
            fields.append(Field(key: "newConversation.handle", label: handle.contains("@") ? "Address" : "Number", value: handle))
            let network = n["network"]?.stringValue ?? ""
            fields.append(Field(key: "newConversation.network", label: "Service", value: network == "sms" ? "SMS" : network == "imessage" ? "iMessage" : network))
            fields.append(Field(key: "newConversation.kind", label: "Conversation", value: CardText.newConversation))
            // Any key of it this build does not know is still shown.
            for key in n.keys.sorted() where !["handle", "name", "network"].contains(key) {
                fields.append(Field(key: "newConversation.\(key)", label: key, value: Self.text(n[key] ?? .null)))
            }
        }
        // An iMessage/SMS reply draft (bound to a Comms thread, its room a chat id, not a Matrix room):
        // the raw ids go under "Show details".
        let roomID = object["roomId"]?.stringValue
        let hidesIds = kind == .message && object["commsThreadId"]?.stringValue?.isEmpty == false
            && roomID.map { !$0.hasPrefix("!") } == true
        // Any other message draft whose room the server named: the "To" row says who, so the raw
        // Matrix room id (or chat id) is one tap away too.
        let named = kind == .message && fields.contains(where: { $0.key == "roomLabel" })
        for (key, label) in spec.fields {
            seen.insert(key)
            if hidesIds || named, key == "roomId", let value = object[key], !value.isNull {
                let isMatrixRoom = roomID?.hasPrefix("!") == true
                details.append(Field(key: key, label: isMatrixRoom ? "Room id" : "Chat id", value: Self.text(value)))
                continue
            }
            guard let value = object[key], !value.isNull else { continue }
            let text = Self.text(value)
            let marked = Self.recipientKeys.contains(key) && kind != .walletProposal && !newRecipients.isEmpty
                ? value.stringArrayValue.map { list in list.map { newRecipients.contains($0) ? "\($0) (\(CardText.newRecipient))" : $0 }.joined(separator: ", ") }
                : nil
            let display = kind == .command && key == "origin" ? Self.askedBy(text)
                : Self.timeKeys.contains(key) ? Self.momentText(text) ?? text : marked ?? text
            fields.append(Field(key: key, label: label, value: display))
        }
        var body: String?
        if let key = spec.body {
            seen.insert(key)
            if let value = object[key], !value.isNull { body = Self.text(value) }
        }
        // An email's files get their own rows (name, type, size, open). A list this build cannot
        // read strictly stays an unknown key below: shown raw, never dropped.
        if kind == .email || kind == .emailReply, let files = DraftAttachment.list(in: payload), !files.isEmpty {
            attachments = files
            seen.insert("attachments")
        } else {
            attachments = []
        }
        // What ties a reply to its email (a note id, mail message ids): still part of what is approved,
        // one tap away under "Show details", never in the way of who and what.
        if kind == .emailReply {
            for (key, label) in [("noteId", "Email note"), ("inReplyTo", "In reply to (message id)"), ("references", "Thread (message ids)")] {
                seen.insert(key)
                if let value = object[key], !value.isNull { details.append(Field(key: key, label: label, value: Self.text(value))) }
            }
        }
        // Whatever else the payload carries is shown too.
        for key in object.keys.sorted() where !seen.contains(key) {
            let field = Field(key: key, label: key, value: Self.text(object[key] ?? .null))
            if hidesIds || named, key == "commsThreadId" { details.append(field) } else { fields.append(field) }
        }
        self.details = details
        if payload.objectValue == nil {
            fields.append(Field(key: "payload", label: "Content", value: Self.text(payload)))
        }
        self.fields = fields
        self.body = body
        self.bodyKey = body == nil ? nil : spec.body
        self.newRecipients = newRecipients.sorted()
    }

    struct Spec {
        let label: String
        let fields: [(key: String, label: String)]
        let body: String?
    }

    static func spec(for kind: ApprovalKind) -> Spec {
        switch kind {
        case .email:
            return Spec(label: "Email", fields: [("to", "To"), ("cc", "Cc"), ("subject", "Subject")], body: "body")
        case .emailReply:
            return Spec(label: "Reply", fields: [("expectTo", "To"), ("cc", "Cc"), ("subject", "Subject")], body: "body")
        case .message:
            return Spec(label: "Message", fields: [("roomId", "Room")], body: "body")
        case .calendarRSVP:
            return Spec(label: "Calendar RSVP", fields: [("eventId", "Event"), ("response", "Response")], body: nil)
        case .calendarInvite:
            return Spec(label: "Invite", fields: [("title", "Title"), ("start", "Starts"), ("end", "Ends"), ("attendees", "Attendees"), ("location", "Where")], body: "description")
        case .tweet:
            return Spec(label: "Tweet", fields: [], body: "text")
        case .walletProposal:
            return Spec(label: "Wallet proposal", fields: [("to", "To"), ("amount", "Amount"), ("token", "Token"), ("chain", "Chain")], body: "purpose")
        case .deviceSignIn:
            // Someone is signing a new device in as the owner. The name is what that device
            // says about ITSELF — labelled as a claim; where it returns to and when it asked
            // are facts the server recorded.
            return Spec(label: deviceSignInLabel, fields: [("label", "Device (its own name for itself)"), ("redirectUri", "Returns to"), ("requestedAt", "Requested"), ("ipHint", "From (approximate)"), ("userAgentHint", "App or browser"), ("clientId", "Client")], body: nil)
        case .action:
            // What will happen, whom it reaches, where, what it may do without asking again; then
            // the exact steps it will follow (the grant ids are listed below as they are).
            return Spec(label: "Action", fields: [("title", "What"), ("reaches", "Reaches"), ("url", "Where"), ("permissions", "May, without asking again")], body: "steps")
        case .command:
            // What was flagged and why, then the exact command (any other tool's whole input
            // is listed below as it is — nothing rides along unseen).
            return Spec(label: "Command", fields: [("title", "What"), ("reason", "Why"), ("tool", "Tool"), ("cwd", "In"), ("origin", "Asked by")], body: "command")
        default:
            let words = kind.rawValue.replacingOccurrences(of: "-", with: " ")
            return Spec(label: words.prefix(1).uppercased() + words.dropFirst(), fields: [], body: nil)
        }
    }

    /// Who is asking, in words: a paused command can come from the conversation itself (no
    /// `origin`), from a sub-agent it started, or from a scheduled job it created. An origin
    /// this build does not know is shown as it came.
    static func askedBy(_ origin: String) -> String {
        switch origin {
        case "subagent": return "A sub-agent this conversation started"
        case "cron": return "A scheduled job this conversation created"
        default: return origin
        }
    }

    /// The payload keys this build gives a label to, for a kind.
    public static func shownKeys(for kind: ApprovalKind) -> [String] {
        let spec = spec(for: kind)
        return spec.fields.map(\.key) + (spec.body.map { [$0] } ?? [])
    }

    /// The payload keys that hold a moment (RFC 3339) and are shown as a date and time.
    static let timeKeys: Set<String> = ["start", "end", "requestedAt"]

    /// The kind label of a device sign-in (also its card's header).
    public static let deviceSignInLabel = "Sign in a new device"
    /// The caption above a device sign-in's matching code.
    public static let matchCodeCaption = "Code on the sign-in page"
    public static let matchCodeInstruction = "Approve only if this code matches the one on the sign-in page"
    public static let noMatchCodeWarning = "No matching code — do not approve unless you are sure"

    /// "Wed, Oct 14, 2026 at 10:00 AM MDT" for a stored RFC 3339 moment: the same instant,
    /// in this device's zone, with the zone named. nil when the text is not a moment — it is
    /// then shown exactly as stored.
    public static func momentText(_ stored: String, timeZone: TimeZone = .current, locale: Locale = .current) -> String? {
        guard let date = PrismJSON.parseDate(stored) else { return nil }
        var style = Date.FormatStyle.dateTime.weekday(.abbreviated).month(.abbreviated).day().year().hour().minute().timeZone()
        style.timeZone = timeZone
        style.locale = locale
        return date.formatted(style)
    }

    /// A value as text: strings as they are, lists of strings joined, anything else as its
    /// canonical JSON (never dropped).
    static func text(_ value: JSONValue) -> String {
        if let s = value.stringValue { return s }
        if let list = value.stringArrayValue { return list.joined(separator: ", ") }
        return value.canonicalJSON
    }
}

/// Editing a pending draft. Only the text a person would reword is editable; recipients,
/// times and amounts are not (a changed recipient is a new request to the agent, made with
/// Revise). The gateway validates the result per kind.
public struct ApprovalDraft: Equatable, Sendable, Identifiable {
    /// Stable while one draft is being edited (a sheet's identity).
    public var id: String { fields.map(\.key).joined(separator: ",") }

    public struct TextField: Equatable, Sendable, Identifiable {
        public let key: String
        public let label: String
        public let multiline: Bool
        public var text: String
        public var id: String { key }
    }

    public var fields: [TextField]
    /// The files still on the draft (an email's), in order.
    public private(set) var attachments: [DraftAttachment]
    /// Files the owner uploaded from this device to add to the draft (an email's only). The server
    /// copies each into the draft when the edit is saved; they follow the files it already has.
    public var added: [OmniUpload] = []
    /// Can a file be added to this draft at all (it is an email or an email reply)?
    public let takesAttachments: Bool
    private let hadAttachments: Bool
    private let original: JSONValue

    public static func editableKeys(for kind: ApprovalKind) -> [(key: String, label: String, multiline: Bool)] {
        switch kind {
        case .email: return [("subject", "Subject", false), ("body", "Body", true)]
        case .emailReply, .message: return [("body", "Body", true)]
        case .calendarInvite: return [("title", "Title", false), ("location", "Where", false), ("description", "Description", true)]
        case .tweet: return [("text", "Text", true)]
        default: return []
        }
    }

    /// nil when this kind has nothing editable here.
    public init?(_ approval: Approval) {
        guard let object = approval.payload.objectValue else { return nil }
        let fields = Self.editableKeys(for: approval.kind).compactMap { spec -> TextField? in
            guard let text = object[spec.key]?.stringValue else { return nil }
            return TextField(key: spec.key, label: spec.label, multiline: spec.multiline, text: text)
        }
        guard !fields.isEmpty else { return nil }
        self.fields = fields
        self.original = approval.payload
        self.attachments = approval.emailAttachments
        self.hadAttachments = !approval.emailAttachments.isEmpty
        // A list this build could not read strictly is left alone: nothing is added to it here.
        self.takesAttachments = (approval.kind == .email || approval.kind == .emailReply) && DraftAttachment.list(in: approval.payload) != nil
    }

    /// What the draft can still take: five files and 18 MB for the whole email, less what it carries.
    public var room: AttachmentTray.DraftRoom {
        AttachmentTray.DraftRoom(count: max(0, OmniClient.draftAttachmentMaxCount - attachments.count),
                                 bytes: max(0, OmniClient.draftAttachmentMaxBytes - attachments.reduce(0) { $0 + $1.size }))
    }

    /// The payload with the edited text put back; every other key untouched.
    public var payload: JSONValue {
        guard var object = original.objectValue else { return original }
        for field in fields { object[field.key] = .string(field.text) }
        // Only a list this build read strictly is rewritten (shorter, or gone when the last file was removed).
        // An added file is named by its upload id alone; the server reads everything else from the bytes.
        let uploads: [JSONValue] = takesAttachments ? added.map { .object(["id": .string($0.id)]) } : []
        if hadAttachments || !uploads.isEmpty {
            let all = attachments.map(\.json) + uploads
            object["attachments"] = all.isEmpty ? nil : .array(all)
        }
        return .object(object)
    }

    public var hasChanges: Bool { payload != original }

    /// Take a file off the draft. Saving then makes a new draft (a new digest) without it; a file
    /// cannot be added here.
    public mutating func removeAttachment(_ id: String) {
        attachments.removeAll { $0.id == id }
    }
}
