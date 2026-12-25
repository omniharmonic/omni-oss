import OmniClient
import OmniCore
import SwiftUI

struct TimelineRow: View {
    let item: TimelineItem
    let model: ThreadModel
    let approvals: ApprovalCenter
    var cards: CardsModel? = nil

    var body: some View {
        switch item {
        case .message(let id, let role, let text, _):
            if role == .user {
                UserBubble(text: SentText.shown(text), attachments: model.attachments(forMessage: id), model: model)
            } else if role == .notice {
                Label(text, systemImage: "arrow.triangle.branch")
                    .font(.callout)
                    .foregroundStyle(Color.quietText)
                    .frame(maxWidth: .infinity)
            } else {
                AgentText(text: text, streaming: false)
            }
        case .streamingText(_, let text, let isFinal):
            AgentText(text: text, streaming: !isFinal)
        case .pendingMessage(let text, let failed):
            // Once the server has taken it (the answer is on its way) it is simply the message.
            let sending = !failed && model.sendState == .sending
            UserBubble(text: text, caption: failed ? "Not delivered" : sending ? "Sending…" : nil, attachments: model.pendingAttachments.compactMap(\.upload), model: model)
                .opacity(sending ? 0.6 : 1)
        case .tool(_, let name, let ok, let summary, let running):
            ToolChip(name: name, ok: ok, summary: summary, running: running)
        case .card(_, let card):
            RecordCardView(card: card)
        case .approval(let id):
            ApprovalCardView(center: approvals, id: id)
        case .itemCard(let id):
            if let cards { CardView(cards: cards, approvals: approvals, id: id, inThread: true) }
        case .turnEnded(let text):
            Label(text, systemImage: "stop.circle")
                .font(.callout)
                .foregroundStyle(Color.quietText)
                .frame(maxWidth: .infinity)
        }
    }
}

struct UserBubble: View {
    let text: String
    var caption: String?
    /// Pictures and files sent with the message (drawn above the words; a message may be pictures alone).
    var attachments: [OmniUpload] = []
    var model: ThreadModel?

    @Environment(\.colorScheme) private var scheme
    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            if !attachments.isEmpty, let model { MessageAttachments(uploads: attachments, model: model) }
            // As typed: inline markdown (bold, code, links) is drawn; `#` and `-` stay as written.
            if let task = TaskPrompt.title(in: text) {
                TaskBubble(title: task, message: text)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.omniAccent.opacity(scheme == .dark ? 0.28 : 0.16), in: RoundedRectangle(cornerRadius: Metrics.cornerBubble))
                    .copyMenu(text)
            } else if !text.isEmpty || attachments.isEmpty {
                Text(MarkdownBlocks.inline(text))
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.omniAccent.opacity(scheme == .dark ? 0.28 : 0.16), in: RoundedRectangle(cornerRadius: Metrics.cornerBubble))
                    .copyMenu(text)
            }
            if let caption {
                Text(caption).font(.caption).foregroundStyle(Color.quietText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 48)
        .accessibilityElement(children: TaskPrompt.title(in: text) == nil ? .combine : .contain)
        .accessibilityLabel(TaskPrompt.title(in: text).map { "You: work on the task \($0)" } ?? "You: \(String(MarkdownBlocks.inline(text).characters))\(attachments.isEmpty ? "" : " \(attachments.count == 1 ? "1 attachment" : "\(attachments.count) attachments")")\(caption.map { ". \($0)" } ?? "")")
    }
}

/// "Run with Omni" on a task: the task by name; the exact message sent is under it, closed.
struct TaskBubble: View {
    let title: String
    let message: String
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Work on this task").font(.caption).foregroundStyle(Color.quietText)
            Text(title).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Button(open ? "Hide Instructions" : "Show Instructions") { open.toggle() }
                .buttonStyle(.pressable)
                .font(.caption)
                .foregroundStyle(.tint)
                .frame(minHeight: Metrics.control)
                .contentShape(Rectangle())
                .accessibilityIdentifier("task.instructions")
            if open {
                Text(message).font(.caption).foregroundStyle(Color.quietText).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// An answer, its markdown drawn as blocks (`MarkdownText`) — also while it streams in.
struct AgentText: View {
    let text: String
    let streaming: Bool

    var body: some View {
        // Whether Omni is still at work shows once, under the last row (`TranscriptFooter`).
        MarkdownText(markdown: text, streaming: streaming)
        .textSelection(.enabled)
        .copyMenu(text)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Omni: \(streaming ? MarkdownBlocks.parse(text).map(\.plainText).filter { !$0.isEmpty }.joined(separator: "\n") : MarkdownBlocks.plainText(text))")
    }
}

private extension View {
    /// Mac: Copy on a right-click takes the whole message, as written. (On iPhone and iPad a long press
    /// belongs to text selection, whose own menu copies.)
    @ViewBuilder func copyMenu(_ text: String) -> some View {
        #if os(macOS)
        contextMenu { Button("Copy Message") { Pasteboard.copy(text) } }
        #else
        self
        #endif
    }
}

/// A tool the agent used. Only its name and a short outcome: a tool's raw output never
/// reaches the app.
struct ToolChip: View {
    let name: String
    let ok: Bool?
    let summary: String?
    let running: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: 6) {
            if running {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: ok == false ? "xmark.circle" : Self.symbol(name))
                    .font(.callout)
                    .foregroundStyle(ok == false ? AnyShapeStyle(Color.failureText) : AnyShapeStyle(Color.quietText))
            }
            Text(ThreadTimeline.toolLabel(name)).font(.callout)
            if let summary, !summary.isEmpty {
                Text(summary).font(.caption).foregroundStyle(Color.quietText).lineLimit(typeSize.isAccessibilitySize ? 4 : 1)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: Metrics.cornerCard))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Tool: \(ThreadTimeline.toolLabel(name)), \(running ? "running" : ok == false ? "failed" : "finished")\(summary.map { ". \($0)" } ?? "")")
    }
}

extension ToolChip {
    /// What kind of work it was, at a glance; the wrench for anything not recognised.
    static func symbol(_ name: String) -> String {
        let words = Set(name.lowercased().split { !$0.isLetter }.map(String.init))
        func has(_ any: String...) -> Bool { !words.isDisjoint(with: any) }
        if has("web", "browser", "url", "extract", "fetch") { return "globe" }
        if has("search", "query", "find", "grep") { return "magnifyingglass" }
        if has("propose") { return "hand.raised" }
        if has("calendar", "event", "events") { return "calendar" }
        if has("terminal", "shell", "execute", "code", "bash") { return "terminal" }
        if has("create", "update", "edit", "write", "patch") { return "square.and.pencil" }
        if has("read", "get", "list", "note", "notes") { return "doc.text" }
        return "wrench.and.screwdriver"
    }
}

/// A record the agent changed. Tapping it opens the note in Prism; Omni never edits it.
struct RecordCardView: View {
    let card: RecordCard
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button {
            if let link {
                SourceLinkOpener.open(link, with: openURL)
            }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: symbol).font(.title3).foregroundStyle(Color.quietText).frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(card.title ?? card.path ?? "Untitled note").fontWeight(.medium).lineLimit(typeSize.isAccessibilitySize ? 6 : 2)
                        .multilineTextAlignment(.leading)
                    Text(detail).font(.caption).foregroundStyle(Color.quietText).lineLimit(typeSize.isAccessibilitySize ? 6 : 2)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 8)
                if link != nil {
                    Label("Open in Prism", systemImage: "arrow.up.right").labelStyle(.iconOnly).foregroundStyle(Color.quietText)
                }
            }
            .padding(CardMetrics.padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background, in: RoundedRectangle(cornerRadius: Metrics.cornerCard))
            .overlay(RoundedRectangle(cornerRadius: Metrics.cornerCard).strokeBorder(.separator))
            .contentShape(RoundedRectangle(cornerRadius: Metrics.cornerCard))
        }
        .buttonStyle(.pressable)
        .contextMenu {
            if let link { Button("Open in Browser") { openURL(link.web) } }
        }
        .disabled(link == nil)
        .accessibilityLabel("\(opLabel) \(card.type ?? "note"): \(card.title ?? "untitled")")
        .accessibilityHint(link == nil ? "" : "Opens the note in Prism")
    }

    private var opLabel: String {
        switch card.op {
        case .created: return "Created"
        case .updated: return "Updated"
        case .deleted: return "Deleted"
        case .commented: return "Commented on"
        case .suggested: return "Suggested an edit to"
        default: return "Changed"
        }
    }

    private var detail: String {
        var parts = ["\(opLabel) \(card.type ?? "note")"]
        if let summary = card.summary, !summary.isEmpty { parts.append(summary) }
        if card.private == true { parts.append("private") }
        return parts.joined(separator: " · ")
    }

    private var symbol: String {
        switch card.type {
        case "task": return "checkmark.square"
        case "person": return "person.crop.square"
        case "meeting": return "calendar"
        case "project": return "folder"
        default: return "doc.text"
        }
    }

    private var link: PrismSourceLink? {
        guard card.op != .deleted else { return nil }
        return PrismSourceLink(web: card.links?.prism, noteID: card.noteId)
    }
}
