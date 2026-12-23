import OmniClient
import OmniCore
import PrismModels
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// One approval, wherever it appears. Shows exactly what would be sent — every field, the
/// whole body — and offers Send only when that content matches the server's digest.
/// Every button here is a person's tap; nothing in the app presses them.
struct ApprovalCardView: View {
    let center: ApprovalCenter
    let id: String
    /// Said above the draft (a card's "Something new arrived since this draft"). The draft stays decidable.
    var warning: String? = nil
    /// Drawn inside an item card: a panel's corner, which sits inside the card's.
    var inCard = false
    @State private var editing: ApprovalDraft?
    @State private var revising = false
    @State private var feedback = ""
    @State private var confirmingCancel = false
    /// The file open in the system viewer (Quick Look), and the one being fetched for it.
    @State private var previewing: URL?
    @State private var openingAttachment: String?

    var body: some View {
        if let card = center.card(for: id) {
            content(card)
        }
    }

    @ViewBuilder private func content(_ card: ApprovalCard) -> some View {
        let standing = card.standing()
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(header(standing, card), systemImage: symbol(standing))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tint(standing))
                Spacer()
                if card.isBusy { ProgressView().controlSize(.small).accessibilityLabel("Working") }
            }
            if standing == .pending, let warning {
                Label(warning, systemImage: "envelope.badge")
                    .font(.callout.weight(.semibold)).foregroundStyle(Color.warningText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("approval.\(card.id).warning")
            }
            if standing == .revised {
                // A replaced draft is history: one line is enough.
                EmptyView()
            } else {
                if !card.content.newRecipients.isEmpty {
                    // Someone the original item did not include: a person must notice before Send.
                    Label("\(CardText.newRecipient): \(card.content.newRecipients.joined(separator: ", ")) — not on the original thread", systemImage: "person.crop.circle.badge.exclamationmark")
                        .font(.callout.weight(.semibold)).foregroundStyle(Color.warningText)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("approval.\(card.id).newRecipient")
                }
                if let line = card.replacesLine {
                    Label(line, systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption).foregroundStyle(Color.quietText)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("approval.\(card.id).replaces")
                }
                conversation(card)
                draft(card.content)
                if card.newConversationHandle != nil, let note = card.approval.serviceNote, !note.isEmpty {
                    // What the service will actually do with a first message, in the server's words.
                    Label(note, systemImage: "info.circle")
                        .font(.callout).foregroundStyle(Color.quietText)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("approval.\(card.id).serviceNote")
                }
                attachments(card)
            }
            if let line = card.statusLine() {
                Text(line).font(.callout).foregroundStyle(standing == .mismatch || standing == .unknown ? AnyShapeStyle(Color.warningText) : AnyShapeStyle(Color.quietText))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if standing == .pending, let off = card.sendingSwitchedOff {
                Label(off, systemImage: "powerplug").font(.caption).foregroundStyle(Color.quietText)
            }
            if let notice = card.notice {
                Label(notice.text, systemImage: noticeSymbol(notice.tone))
                    .font(.callout)
                    .foregroundStyle(noticeStyle(notice.tone))
                    .fixedSize(horizontal: false, vertical: true)
            }
            buttons(card, standing)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: corner))
        .overlay(RoundedRectangle(cornerRadius: corner).strokeBorder(standing == .pending ? AnyShapeStyle(.tint.opacity(0.5)) : AnyShapeStyle(.separator)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Approval: \(card.content.headline)")
        .sheet(item: $editing) { draft in
            ApprovalEditSheet(draft: draft, kindLabel: card.content.kindLabel, makeTray: draft.takesAttachments ? { center.makeDraftTray() } : nil) { edited in
                await center.saveEdit(card.id, draft: edited)
            }
        }
        .sheet(isPresented: $revising) {
            ReviseSheet(feedback: $feedback) {
                let text = feedback
                feedback = ""
                Task { await center.revise(card.id, feedback: text) }
            }
        }
        .quickLookPreview($previewing)
        .sensoryFeedback(trigger: Outcome(card)) { old, new in new == old ? nil : new.feedback }
    }

    private var corner: CGFloat { inCard ? Metrics.cornerInset : Metrics.cornerCard }

    /// What a decision came to, for the touch that goes with the words on the card. Read from what the
    /// card already shows; it decides nothing.
    enum Outcome: Equatable {
        case none, done, unclear, failed

        init(_ card: ApprovalCard) {
            switch card.standing() {
            case .sent: self = .done
            case .failed: self = .failed
            case .unknown, .mismatch: self = .unclear
            default:
                switch card.notice?.tone {
                case .failure: self = .failed
                case .warning: self = .unclear
                default: self = .none
                }
            }
        }

        var feedback: SensoryFeedback? {
            switch self {
            case .none: return nil
            case .done: return .success
            case .unclear: return .warning
            case .failed: return .error
            }
        }
    }

    /// Where a Comms reply draft lands, above its text: the person, the service (iMessage, SMS, …),
    /// a masked number, and the last messages of that conversation, so the reply is read in context
    /// before Send (what Comms shows around its own draft).
    @ViewBuilder private func conversation(_ card: ApprovalCard) -> some View {
        if card.commsDraft != nil, card.approval.isPending, let c = card.approval.conversation {
            let head = [c.title, c.serviceName.map { "on \($0)" }].compactMap { $0 }.joined(separator: " ")
            let detail = [c.kind == "group" ? "Group" : nil, c.topic.map { "Topic: \($0)" }, c.handle].compactMap { $0 }.joined(separator: " · ")
            VStack(alignment: .leading, spacing: 6) {
                Label(head.isEmpty ? "Conversation" : "To \(head)", systemImage: "bubble.left.and.bubble.right")
                    .font(.callout.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("approval.\(card.id).conversation")
                if !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(Color.quietText)
                }
                if c.recent.isEmpty {
                    Text("No recent messages to show.").font(.caption).foregroundStyle(Color.quietText)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(c.recent.enumerated()), id: \.offset) { _, line in
                            (Text(line.who + ": ").fontWeight(.semibold) + Text(line.text))
                                .font(.callout)
                                .foregroundStyle(line.isSelf ? AnyShapeStyle(Color.quietText) : AnyShapeStyle(.primary))
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityLabel("\(line.who) said: \(line.text)")
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: Metrics.cornerSmall))
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Latest messages in this conversation")
                }
                Text("Your reply:").font(.caption).foregroundStyle(Color.quietText)
            }
        }
    }

    /// The files an email draft carries: each one named, with its type and size, and opened from
    /// the server's own copy (the bytes that would be sent) in the system viewer.
    @ViewBuilder private func attachments(_ card: ApprovalCard) -> some View {
        let files = card.content.attachments
        if !files.isEmpty {
            let status = card.approval.status
            // The server's copies exist while the draft can still be sent, and for a while after a
            // send that failed. Once it is sent (or discarded) they are deleted: the list stays, as
            // the record of what went out, and no longer opens.
            let openable = status == .pending || status == .approved || status == .failed || status == .unknown
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Label(status == .pending ? "\(DraftAttachmentFiles.count(files.count)) — open to read before sending"
                      : status == .sent ? "\(DraftAttachmentFiles.count(files.count)) sent with this email"
                      : DraftAttachmentFiles.count(files.count), systemImage: "paperclip")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(Color.quietText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("approval.attachments.header")
                ForEach(files) { file in
                    if openable {
                        Button {
                            guard openingAttachment == nil else { return }
                            openingAttachment = file.id
                            Task {
                                let url = await center.attachmentFile(card.id, attachment: file)
                                openingAttachment = nil
                                if let url { previewing = url }
                            }
                        } label: { attachmentRow(file, trailing: openingAttachment == file.id ? .loading : .open) }
                        .buttonStyle(.pressable)
                        .accessibilityIdentifier("approval.attachment.\(file.id)")
                        .accessibilityLabel("Attachment: \(file.name), \(DraftAttachmentFiles.detail(file))")
                        .accessibilityHint("Opens the file that would be sent")
                    } else {
                        attachmentRow(file, trailing: status == .sent ? .sent : .none)
                            .accessibilityElement(children: .ignore)
                            .accessibilityIdentifier("approval.attachment.\(file.id)")
                            .accessibilityLabel("Attachment\(status == .sent ? ", sent" : ""): \(file.name), \(DraftAttachmentFiles.detail(file))")
                    }
                }
            }
        }
    }

    private enum AttachmentRowEnd { case open, loading, sent, none }

    private func attachmentRow(_ file: DraftAttachment, trailing: AttachmentRowEnd) -> some View {
        HStack(spacing: 10) {
            Image(systemName: DocumentChip.symbol(for: file.name))
                .font(.title2).foregroundStyle(.tint).frame(width: 30).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(file.name).font(.callout).lineLimit(2).truncationMode(.middle).multilineTextAlignment(.leading)
                Text(DraftAttachmentFiles.detail(file)).font(.caption).foregroundStyle(Color.quietText)
            }
            Spacer(minLength: 8)
            switch trailing {
            case .loading: ProgressView().controlSize(.small)
            case .open: Image(systemName: "eye").foregroundStyle(Color.quietText).accessibilityHidden(true)
            case .sent: Label("Sent", systemImage: "checkmark").font(.caption).foregroundStyle(Color.quietText)
            case .none: EmptyView()
            }
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: Metrics.cornerSmall))
        .contentShape(Rectangle())
    }

    /// A device sign-in's matching code, large and first: the owner compares it with the code
    /// on the sign-in page before he approves. Without a code, a warning instead.
    @ViewBuilder private func matchCode(_ content: ApprovalContent) -> some View {
        if let notice = content.matchCodeNotice {
            VStack(alignment: .leading, spacing: 4) {
                if let code = content.matchCode {
                    Text(ApprovalContent.matchCodeCaption).font(.callout).foregroundStyle(Color.quietText)
                    Text(code)
                        .font(.system(.largeTitle, design: .monospaced).weight(.semibold))
                        .textSelection(.enabled)
                        .accessibilityIdentifier("approval.matchCode")
                    Text(notice).font(.callout).fixedSize(horizontal: false, vertical: true)
                } else {
                    Label(notice, systemImage: "exclamationmark.triangle")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(Color.warningText)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("approval.matchCodeMissing")
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(content.matchCode.map { "\(ApprovalContent.matchCodeCaption): \($0.map { String($0) }.joined(separator: " ")). \(notice)" } ?? notice)
            Divider()
        }
    }

    @ViewBuilder private func draft(_ content: ApprovalContent) -> some View {
        matchCode(content)
        if typeSize.isAccessibilitySize {
            // Each label above its value: beside it, a long address gets a column five characters wide.
            VStack(alignment: .leading, spacing: 8) {
                ForEach(content.fields) { field in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(field.label).font(.callout).foregroundStyle(Color.quietText)
                        Text(field.value).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(field.label): \(field.value)")
                }
            }
        } else {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 4) {
            ForEach(content.fields) { field in
                GridRow {
                    Text(field.label).font(.callout).foregroundStyle(Color.quietText).gridColumnAlignment(.trailing)
                    Text(field.value).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(field.label): \(field.value)")
            }
        }
        }
        if !content.details.isEmpty {
            // Part of what is approved, kept one tap away: an iMessage/SMS chat id spells out the
            // whole number, which the header above shows masked.
            DisclosureGroup("Show details") {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(content.details) { field in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(field.label).font(.caption).foregroundStyle(Color.quietText)
                            Text(field.value).font(.caption.monospaced()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("\(field.label): \(field.value)")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
            }
            .font(.caption)
            .foregroundStyle(Color.quietText)
            .accessibilityIdentifier("approval.details")
        }
        if let body = content.body {
            Divider()
            // The whole text, never shortened, and verbatim (not rendered as
            // markdown): what is approved is exactly what will be sent.
            Text(body).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("Text: \(body)")
        }
    }

    /// Side by side where the whole row fits; one under another where it does not (large
    /// text, a narrow column, a long label) — never squeezed onto two lines or cut.
    @ViewBuilder private func buttons(_ card: ApprovalCard, _ standing: ApprovalCard.Standing) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { actions(card, standing) }
                VStack(alignment: .leading, spacing: 8) { actions(card, standing) }
            }
            #if os(iOS)
            .buttonStyle(.bordered)
            #endif
            .controlSize(.regular)
            .fixedSize(horizontal: false, vertical: true)
            if standing == .pending, let link = card.commsThreadLink {
                if CommsApp.canOpen(link) {
                    // Opens that conversation in Comms with this draft in front (ApprovalCard.commsThreadLink). The link only opens: it carries no text and decides nothing.
                    Button { openURL(link) } label: {
                        Label("Open in Comms", systemImage: "arrow.up.forward.app").frame(minHeight: Metrics.control).contentShape(Rectangle())
                    }
                    .buttonStyle(.pressable)
                    .font(.callout)
                    .foregroundStyle(.tint)
                    .accessibilityIdentifier("approval.open-in-comms")
                    .accessibilityHint("Opens this conversation and its draft in the Comms app; nothing is sent")
                } else if card.commsDraftApprovableHere {
                    Label("Also waiting in Comms, in this conversation", systemImage: "message")
                        .font(.caption).foregroundStyle(Color.quietText)
                        .accessibilityIdentifier("approval.also-in-comms")
                }
            }
            if card.canOfferCancel(), !card.isCommand, !card.isDeviceSignIn {
                Button { confirmingCancel = true } label: {
                    Text("Cancel Draft").frame(minHeight: Metrics.control).contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .foregroundStyle(Color.quietText)
                .accessibilityIdentifier("approval.cancel")
                .accessibilityHint("Discards this draft; nothing is sent")
                .confirmationDialog("Cancel this draft?", isPresented: $confirmingCancel, titleVisibility: .visible) {
                    Button("Cancel Draft", role: .destructive) { Task { await center.cancel(card.id) } }
                    Button("Keep", role: .cancel) {}
                } message: {
                    Text("Nothing is sent. Omni can write a new one if you ask.")
                }
            }
        }
        .disabled(card.isBusy)
    }

    @ViewBuilder private func actions(_ card: ApprovalCard, _ standing: ApprovalCard.Standing) -> some View {
        Group {
            if let retry = card.retry, standing == .pending {
                Button { Task { await center.retry(card.id) } } label: { actionLabel("Try Again") }
                    .prominentButton()
                    .accessibilityHint("Repeats the \(retry.rawValue) decision; the server will not act on it twice")
            } else if card.commsDraft != nil, !card.commsDraftApprovableHere, standing == .pending {
                // A picture draft, or a server that does not send the conversation: approved only in
                // Comms, which shows the whole of it first; the server refuses it from here (approve_in_comms).
                Label("Review in Comms", systemImage: "message")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.quietText)
                    .frame(minHeight: Metrics.control)
                    .accessibilityIdentifier("approval.review-in-comms")
                    .accessibilityHint("Open Comms to read the whole reply and approve it there")
            } else if card.canOfferSend() {
                Button { Task { await center.send(card.id) } } label: { actionLabel(card.isDeviceSignIn || card.isAction ? "Approve" : card.isCommand ? "Approve Once" : "Send") }
                    .prominentButton()
                    .accessibilityIdentifier("approval.send")
                    .accessibilityHint(card.isDeviceSignIn ? "Lets the device shown sign in as you, after you confirm on this device" : card.isCommand ? "Lets Omni run exactly what is shown, once, after you confirm on this device" : card.isAction ? "Lets Omni do exactly the steps shown, after you confirm on this device" : "Sends exactly what is shown, after you confirm on this device")
            }
            if card.canOfferEdit() {
                Button { editing = ApprovalDraft(card.approval) } label: { actionLabel("Edit") }
                    .accessibilityIdentifier("approval.edit")
                    .accessibilityHint("Change the wording yourself")
            }
            if card.canOfferCancel() && card.isDeviceSignIn {
                Button(role: .destructive) { Task { await center.cancel(card.id) } } label: { actionLabel("Deny") }
                    .accessibilityIdentifier("approval.deny")
                    .accessibilityHint("The device is not signed in")
            } else if card.canOfferCancel() && card.isCommand {
                Button(role: .destructive) { Task { await center.cancel(card.id) } } label: { actionLabel("Deny") }
                    .accessibilityHint("Omni does not run it")
            } else if card.canOfferRevise() {
                Button { revising = true } label: { actionLabel("Revise…") }
                    .accessibilityIdentifier("approval.revise")
                    .accessibilityHint("Ask Omni for a new draft")

            }
            if standing == .mismatch {
                Button { Task { await center.reload(card.id) } } label: { actionLabel("Reload") }
                    .accessibilityHint("Reads the draft from the server again")
            }
        }
        .fixedSize()
    }

    private func actionLabel(_ title: String) -> some View {
        Text(title).frame(minHeight: Metrics.buttonLabel)
    }

    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.openURL) private var openURL

    private func header(_ standing: ApprovalCard.Standing, _ card: ApprovalCard) -> String {
        let kind = card.content.kindLabel
        if card.isDeviceSignIn {
            switch standing {
            case .pending: return "SIGN IN A NEW DEVICE · APPROVE?"
            case .sending: return "SIGN IN A NEW DEVICE · APPROVING"
            case .sent: return "SIGN IN A NEW DEVICE · APPROVED"
            case .cancelled, .revised: return "SIGN IN A NEW DEVICE · DENIED"
            case .expired: return "SIGN IN A NEW DEVICE · EXPIRED"
            default: break
            }
        }
        if card.isCommand {
            switch standing {
            case .pending: return "OMNI IS WAITING · APPROVE?"
            case .sending: return "APPROVED · RUNNING"
            case .sent: return "APPROVED · RAN"
            case .failed: return "APPROVED · RAN AND FAILED"
            case .unknown: return "APPROVED · NO WORD BACK"
            case .cancelled, .revised: return "NOT RUN"
            case .expired: return "NOT RUN · NO ANSWER IN TIME"
            default: break
            }
        }
        switch standing {
        case .pending: return "APPROVE · \(kind)".uppercased()
        case .mismatch: return "CAN'T VERIFY · \(kind)".uppercased()
        case .sent: return "SENT · \(kind)".uppercased()
        case .failed: return "NOT SENT · \(kind)".uppercased()
        case .unknown: return "MAY HAVE BEEN SENT · \(kind)".uppercased()
        case .cancelled: return "CANCELLED · \(kind)".uppercased()
        case .expired: return "EXPIRED · \(kind)".uppercased()
        case .revised: return "REVISED · \(kind)".uppercased()
        case .sending: return "SENDING · \(kind)".uppercased()
        case .other(let status): return "\(status) · \(kind)".uppercased()
        }
    }

    private func symbol(_ standing: ApprovalCard.Standing) -> String {
        switch standing {
        case .pending: return "hand.raised"
        case .mismatch, .unknown: return "exclamationmark.triangle"
        case .sent: return "paperplane"
        case .failed: return "xmark.circle"
        default: return "tray"
        }
    }

    private func tint(_ standing: ApprovalCard.Standing) -> AnyShapeStyle {
        switch standing {
        case .pending: return AnyShapeStyle(.tint)
        case .mismatch, .unknown: return AnyShapeStyle(Color.warningText)
        default: return AnyShapeStyle(Color.quietText)
        }
    }

    private func noticeSymbol(_ tone: ApprovalCard.Tone) -> String {
        switch tone {
        case .info: return "info.circle"
        case .success: return "checkmark.circle"
        case .warning: return "exclamationmark.triangle"
        case .failure: return "xmark.octagon"
        }
    }

    private func noticeStyle(_ tone: ApprovalCard.Tone) -> AnyShapeStyle {
        switch tone {
        case .warning: return AnyShapeStyle(Color.warningText)
        case .failure: return AnyShapeStyle(Color.failureText)
        default: return AnyShapeStyle(Color.quietText)
        }
    }
}

struct ApprovalEditSheet: View {
    @State var draft: ApprovalDraft
    let kindLabel: String
    /// An email draft: makes the tray files are added with (the conversation composer's own, counted
    /// against this draft). Nil for every other kind, which carries no files.
    var makeTray: (@MainActor () -> AttachmentTray)? = nil
    let save: (ApprovalDraft) async -> Bool
    @State private var tray: AttachmentTray?
    @State private var saving = false
    @State private var askingToDiscard = false
    @Environment(\.dismiss) private var dismiss
    /// The body's box grows with the text size.
    @ScaledMetric private var editorHeight: CGFloat = 160
    #if os(iOS)
    static let addHint = "Add a photo or a file"
    #else
    static let addHint = "Add a file (or drop or paste one here)"
    #endif

    var body: some View {
        NavigationStack {
            Form {
                ForEach($draft.fields) { $field in
                    Section(field.label) {
                        if field.multiline {
                            TextEditor(text: $field.text).frame(minHeight: editorHeight).accessibilityLabel(field.label)
                        } else {
                            // The section already names it: no second label beside the field.
                            TextField(field.label, text: $field.text).labelsHidden().accessibilityLabel(field.label)
                        }
                    }
                }
                if !draft.attachments.isEmpty || tray != nil {
                    Section("Attachments") {
                        ForEach(draft.attachments) { file in
                            HStack(spacing: 10) {
                                Image(systemName: DocumentChip.symbol(for: file.name)).foregroundStyle(.tint).frame(width: 24).accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(file.name).lineLimit(2).truncationMode(.middle)
                                    Text(DraftAttachmentFiles.detail(file)).font(.caption).foregroundStyle(Color.quietText)
                                }
                                Spacer(minLength: 8)
                                Button(role: .destructive) { draft.removeAttachment(file.id) } label: {
                                    Label("Remove", systemImage: "trash").labelStyle(.iconOnly).frame(minWidth: Metrics.control, minHeight: Metrics.control).contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Remove \(file.name)")
                                .accessibilityIdentifier("approval.edit.removeAttachment.\(file.id)")
                            }
                        }
                        if let tray {
                            // The composer's own chips and picker: a new file uploads at once, with its progress.
                            AttachmentChips(tray: tray)
                            HStack(spacing: 6) {
                                AttachButton(tray: tray)
                                    .disabled(!tray.canAddFile)
                                Text(Self.addHint).font(.callout).foregroundStyle(Color.quietText)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .accessibilityIdentifier("approval.edit.addAttachment")
                            Text("Up to \(OmniClient.draftAttachmentMaxCount) files, \(AttachmentText.size(OmniClient.draftAttachmentMaxBytes)) together. A removed file is not sent. You review the new draft, with its files, before sending.")
                                .font(.footnote)
                                .foregroundStyle(Color.quietText)
                        } else {
                            Text("A removed file is not sent.")
                                .font(.footnote)
                                .foregroundStyle(Color.quietText)
                        }
                    }
                }
                Section {
                    Text("Saving makes a new draft to review. Recipients and times can't be changed here — ask Omni to revise instead.")
                        .font(.footnote)
                        .foregroundStyle(Color.quietText)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Edit \(kindLabel)")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // Nothing the owner picked stays on the server: uploads stop, finished ones are deleted.
                    Button("Cancel") { if unsaved { askingToDiscard = true } else { discard() } }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "Saving…" : "Save") {
                        saving = true
                        Task {
                            // The files that finished uploading go with the edit, named by their upload ids.
                            var edited = draft
                            edited.added = tray?.ready.compactMap(\.upload) ?? []
                            let saved = await save(edited)
                            saving = false
                            // Saved: the server copied the uploads into the draft and removed them; the
                            // tray only forgets them. Not saved: they are deleted here, and the failure
                            // is explained on the card underneath.
                            if saved { _ = tray?.takeReady() } else { tray?.removeAll() }
                            dismiss()
                        }
                    }
                    // Every picked file must have finished uploading (a failed one is retried or removed first),
                    // so what is saved is exactly what the chips show.
                    .disabled(saving || tray?.items.contains { $0.upload == nil } == true || !(draft.hasChanges || tray?.ready.isEmpty == false))
                }
            }
            // A file (or a picture from another app) dropped anywhere on the sheet is added.
            .onDrop(of: [.image, .fileURL], isTargeted: nil) { providers in
                guard let tray else { return false }
                return AttachmentIntake.addDropped(providers, to: tray)
            }
            #if os(macOS)
            .onPasteCommand(of: [.image, .fileURL]) { providers in
                if let tray { _ = AttachmentIntake.addDropped(providers, to: tray) }
            }
            #endif
            .onAppear {
                guard tray == nil, let makeTray else { return }
                let made = makeTray()
                made.draftRoom = draft.room
                tray = made
            }
            // Removing a file the draft had frees room for another.
            .onChange(of: draft.attachments) { _, _ in tray?.draftRoom = draft.room }
            // With files picked, the sheet closes by Cancel or Save only (each cleans up); a swipe would leave uploads behind.
            // Words that were changed are asked about too.
            .confirmsDiscard(unsaved: unsaved, asking: $askingToDiscard, discard: discard)
        }
        .frame(minWidth: 420, minHeight: 380)
    }

    private var unsaved: Bool { draft.hasChanges || tray?.isEmpty == false }

    private func discard() {
        tray?.removeAll()
        dismiss()
    }
}

struct ReviseSheet: View {
    @Binding var feedback: String
    let submit: () -> Void
    @State private var askingToDiscard = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("What should change?") {
                    // The example is a prompt inside the field, not a label beside it.
                    TextField("What should change", text: $feedback, prompt: Text("Make it shorter, mention Friday…"), axis: .vertical)
                        .labelsHidden()
                        .lineLimit(3...8)
                        .accessibilityLabel("What should change")
                }
                Section {
                    Text("This draft is set aside and Omni writes a new one for you to review. Nothing is sent.")
                        .font(.footnote)
                        .foregroundStyle(Color.quietText)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Revise")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { if feedback.isEmpty { dismiss() } else { askingToDiscard = true } }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Ask Omni") {
                        submit()
                        dismiss()
                    }
                    .disabled(feedback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .confirmsDiscard(unsaved: !feedback.isEmpty, asking: $askingToDiscard) { dismiss() }
        }
        .frame(minWidth: 380, minHeight: 240)
    }
}

enum NeedsYouText {
    static func clear(inMotion: Int) -> String {
        switch inMotion {
        case 0: return "You're clear."
        case 1: return "You're clear. 1 thing is in motion."
        default: return "You're clear. \(inMotion) things are in motion."
        }
    }
}

/// A fixed clock for pictures; nil (the default) means the real time.
private struct CardsClockKey: EnvironmentKey { static let defaultValue: Date? = nil }
extension EnvironmentValues {
    var cardsNow: Date? {
        get { self[CardsClockKey.self] }
        set { self[CardsClockKey.self] = newValue }
    }
}

extension NeedsYouText {
    /// The empty state's description: only what is in motion; nothing when nothing is.
    static func inMotion(_ count: Int) -> String {
        switch count {
        case 0: return ""
        case 1: return "1 thing is in motion."
        default: return "\(count) things are in motion."
        }
    }
}

struct NeedsYouSectionHeader: View {
    let title: String
    let count: Int
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).font(.title3.weight(.semibold))
            Text("\(count)").font(.callout).foregroundStyle(Color.quietText)
            Spacer()
        }
        .frame(minHeight: CardMetrics.minTouch)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("needsYou.section.\(title.lowercased().replacingOccurrences(of: " ", with: "-"))")
    }
}

/// The review a "Confirm speakers" sheet shows.
struct SpeakerSheetID: Identifiable, Hashable { let id: String }

/// Needs you: Decide (choose how to handle it), Approve (drafts ready to send) and In motion (Omni
/// working or waiting). Nothing else at the top level: the proactivity dial, errors of the nudge
/// sweep and the weekly audit are in Settings -> Attention.
struct NeedsYouView: View {
    let session: SessionModel
    @Environment(\.navigator) private var navigator
    @Environment(\.cardsNow) private var now
    @State private var showsMotion = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var focusTask: Task<Void, Never>?

    private struct FocusProbe: Equatable { var id: String?; var shown: Bool; var approvalID: String?; var approvalShown: Bool }
    private var focusProbe: FocusProbe {
        let id = session.cards?.focusedCardID
        let approval = session.approvals.focusedApprovalID
        return FocusProbe(id: id, shown: id.map { session.cards?.isShown($0) ?? false } ?? false,
                          approvalID: approval,
                          approvalShown: approval.map { a in session.approvals.pending.contains { $0.id == a } } ?? false)
    }

    /// Scroll to the tapped draft, keep it in view for about two seconds, then let go.
    private func revealApproval(_ id: String, _ proxy: ScrollViewProxy) async {
        try? await Task.sleep(for: .milliseconds(80))
        guard !Task.isCancelled else { return }
        withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo(id, anchor: .top) }
        try? await Task.sleep(for: .seconds(2))
        guard !Task.isCancelled else { return }
        if session.approvals.focusedApprovalID == id { session.approvals.focus(nil) }
    }

    /// Scroll to the focused card (opening In motion first when it is in there), keep its outline
    /// for about two seconds, then let go so the same card can be focused again.
    private func reveal(_ id: String, _ proxy: ScrollViewProxy) async {
        if session.cards?.inMotion.contains(where: { $0.id == id }) == true { showsMotion = true }
        try? await Task.sleep(for: .milliseconds(80))
        guard !Task.isCancelled else { return }
        withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo(id, anchor: .top) }
        try? await Task.sleep(for: .seconds(2))
        guard !Task.isCancelled else { return }
        if session.cards?.focusedCardID == id { session.cards?.focus(nil) }
    }

    private func refresh() async {
        await session.approvals.refresh()
        await session.speakers?.refresh()
        await session.cards?.refresh()
        await session.nudges?.refresh()
    }

    /// "Confirm speakers" cards: always at the top of the feed.
    @ViewBuilder private var speakerCards: some View {
        if let speakers = session.speakers {
            ForEach(speakers.cards) { review in SpeakerReviewCard(model: speakers, review: review).id(review.id) }
        }
    }

    private var presentedSpeakers: Binding<SpeakerSheetID?> {
        Binding(get: { session.speakers?.presentedID.map(SpeakerSheetID.init) },
                set: { session.speakers?.presentedID = $0?.id })
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if let failure = session.needsYouFailure {
                        Label(failure, systemImage: "wifi.exclamationmark").foregroundStyle(Color.quietText)
                        Button("Try Again") { Task { await refresh() } }.frame(minHeight: CardMetrics.minTouch)
                    }
                    speakerCards
                    if let cards = session.cards { sections(cards) } else { draftsOnly }
                }
                .padding()
                .frame(maxWidth: Metrics.column, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: focusProbe, initial: true) { _, probe in
                if let id = probe.approvalID, probe.approvalShown {
                    focusTask?.cancel()
                    focusTask = Task { await revealApproval(id, proxy) }
                    return
                }
                guard let id = probe.id, probe.shown else { return }   // not loaded yet: wait for the next cards change
                focusTask?.cancel()
                focusTask = Task { await reveal(id, proxy) }
            }
        }
        .navigationTitle("Needs you")
        .sheet(item: presentedSpeakers) { sheet in
            if let speakers = session.speakers { SpeakerReviewView(model: speakers, id: sheet.id) }
        }
        .refreshable { await refresh() }
        #if os(macOS)
        .toolbar { MacRefreshButton(refreshing: false) { Task { await refresh() } } }
        #endif
        .task { await refresh() }
        // A "Confirm speakers" push while this is showing refreshes it instead of a banner.
        .onAppear { session.needsYouOnScreen = true }
        .onDisappear { session.needsYouOnScreen = false }
    }

    @ViewBuilder private func sections(_ cards: CardsModel) -> some View {
        let decide = cards.decide
        let approve = cards.approve
        let motion = cards.inMotion
        let drafts = session.approvals.pending.filter { !cards.linkedApprovalIDs.contains($0.id) }
        let speakersEmpty = session.speakers?.cards.isEmpty ?? true
        switch NeedsYouState.of(cards: cards.phase, approvals: session.approvals.phase, isEmpty: decide.isEmpty && approve.isEmpty && drafts.isEmpty && speakersEmpty) {
        case .clear:
            ContentUnavailableView {
                Label("You're clear", systemImage: "checkmark.circle")
            } description: {
                if !motion.isEmpty { Text(NeedsYouText.inMotion(motion.count)) }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 40)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(NeedsYouText.clear(inMotion: motion.count))
            .accessibilityIdentifier("needsYou.clear")
        case .loading:
            PlaceholderRows(label: "Checking what needs you", count: 3)
                .accessibilityIdentifier("needsYou.loading")
        case .items: EmptyView()
        }
        ForEach(NeedsYouLayout.sections(drafts: drafts.count, decide: decide.count, approve: approve.count, motion: motion.count), id: \.self) { section in
            switch section {
            case .drafts:
                NeedsYouSectionHeader(title: "Drafts", count: drafts.count)
                ForEach(drafts) { draft in loneDraft(draft).id(draft.id) }
            case .decide:
                NeedsYouSectionHeader(title: "Decide", count: decide.count)
                ForEach(decide) { card in CardView(cards: cards, approvals: session.approvals, id: card.id, now: now).id(card.id) }
            case .approve:
                NeedsYouSectionHeader(title: "Approve", count: approve.count)
                ForEach(approve) { card in CardView(cards: cards, approvals: session.approvals, id: card.id, now: now).id(card.id) }
            case .motion:
                DisclosureGroup(isExpanded: $showsMotion) {
                    ForEach(motion) { CardMotionRow(card: $0).id($0.id) }
                } label: {
                    NeedsYouSectionHeader(title: "In motion", count: motion.count)
                }
            }
        }
    }

    /// Without the card routes (an older server): the drafts, as before.
    @ViewBuilder private var draftsOnly: some View {
        let pending = session.approvals.pending
        if pending.isEmpty, session.approvals.phase == .loading || session.approvals.phase == .idle {
            PlaceholderRows(label: "Checking what needs you", count: 3)
        } else if pending.isEmpty, session.approvals.phase.failure == nil {
            ContentUnavailableView("Nothing needs you", systemImage: "checkmark.circle", description: Text("Drafts waiting for your decision appear here. Nothing goes out without your tap."))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 40)
        }
        ForEach(pending) { loneDraft($0).id($0.id) }
    }

    private func loneDraft(_ draft: ApprovalCard) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ApprovalCardView(center: session.approvals, id: draft.id)
                .overlay(RoundedRectangle(cornerRadius: Metrics.cornerCard).stroke(Color.omniAccent, lineWidth: session.approvals.focusedApprovalID == draft.id ? 2 : 0))
            if let threadID = draft.approval.threadId {
                Button { navigator.open(.thread(threadID)) } label: { Text("Open thread").frame(minHeight: CardMetrics.minTouch).contentShape(Rectangle()) }
                    .buttonStyle(.borderless).font(.callout)
            }
        }
    }
}

/// Settings -> Attention: what used to sit at the top of Needs you.
struct AttentionSettingsView: View {
    let center: NudgeCenter

    var body: some View {
        Form {
            Section("Proactivity") {
                Picker("Attention level", selection: Binding(get: { center.settings.dial }, set: { dial in
                    Task { await center.save(NudgeSettings(dial: dial, killed: center.settings.killed)) }
                })) {
                    ForEach(ProactivityDial.allCases, id: \.self) { dial in Text(dial.rawValue.capitalized).tag(dial) }
                }
                Toggle("Pause nudges", isOn: Binding(get: { center.settings.killed }, set: { killed in
                    Task { await center.save(NudgeSettings(dial: center.settings.dial, killed: killed)) }
                }))
                Text("Off and Pause keep Needs you available. Apple\u{2019}s notification settings and Focus control delivery; Omni does not read your current Focus. Drafts always need your review.")
                    .font(.caption).foregroundStyle(Color.quietText)
            }
            .disabled(center.busy.contains("settings") || center.phase != .loaded)
            if let failure = center.phase.failure ?? center.failure {
                Section {
                    Label(failure, systemImage: "wifi.exclamationmark").foregroundStyle(Color.quietText)
                    Button("Try Again") { Task { await center.refresh() } }.frame(minHeight: CardMetrics.minTouch)
                }
            }
            if let audit = center.audit {
                Section("Weekly reply audit") {
                    Text("Caught \(audit.caught) \u{B7} Missed \(audit.missed) \u{B7} Not important \(audit.noise) \u{B7} Unknown chat \(audit.unknownChat)")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                    Text("Caught means viewed or delivered before your reply. Missed means no such evidence. Verified email and Matrix replies are included. Chat sources without trusted identity and reply timing remain unknown.")
                        .font(.caption).foregroundStyle(Color.quietText)
                }
            }
            if !center.later.isEmpty {
                Section("Snoozed and hidden") { ForEach(center.later) { NudgeCardView(center: center, item: $0) } }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Attention")
        .task { await center.refresh() }
    }
}

struct NudgeCardView: View {
    let center: NudgeCenter
    let item: OmniNudge
    @Environment(\.navigator) private var navigator
    @Environment(\.openURL) private var openURL
    @State private var showHealth = false
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(NudgeKind.label(item.candidate.kind))
                .font(.caption.weight(.semibold))
                .textCase(.uppercase)
                .foregroundStyle(Color.quietText)
                .accessibilityLabel("Kind: \(NudgeKind.label(item.candidate.kind))")
            Text(item.candidate.title).font(.headline)
            MarkdownText(markdown: item.candidate.summary).textSelection(.enabled)
            Text(item.candidate.reasons.joined(separator: " · ")).font(.callout).foregroundStyle(Color.quietText)
            ViewThatFits(in: .horizontal) {
                HStack { primaryActions }
                VStack(alignment: .leading) { primaryActions }
            }.controlSize(.regular).fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack { openThreadAction; sourceAction; Spacer(minLength: 8); moreActions }
                VStack(alignment: .leading) { openThreadAction; sourceAction; moreActions }
            }.buttonStyle(.borderless).font(.callout)

        }
        .padding(CardMetrics.padding)
        .background(.background, in: RoundedRectangle(cornerRadius: Metrics.cornerCard))
        .overlay(RoundedRectangle(cornerRadius: Metrics.cornerCard).strokeBorder(.separator))
        .disabled(center.busy.contains(item.id))
        .sheet(isPresented: $showHealth) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Pipeline status").font(.title2)
                Text(item.candidate.operationalSource?.subsystem ?? "Pipeline").font(.headline)
                Text(item.candidate.summary)
                if let last = item.candidate.operationalSource?.lastSeen, last > 0 {
                    Text("Last source update: \(Date(timeIntervalSince1970: last / 1000).formatted())").font(.callout)
                } else { Text("No source update found in the complete inventory.").font(.callout) }
                Text("Checked: \(Date(timeIntervalSince1970: item.updatedAt / 1000).formatted())").font(.caption).foregroundStyle(Color.quietText)
                Button("Done") { showHealth = false }.frame(minHeight: Metrics.control)
            }.padding().frame(minWidth: 280, idealWidth: 400)
        }
        .task(id: item.updatedAt) { await center.markSeen(item.id, updatedAt: item.updatedAt) }
    }
    /// The conversation this nudge already has (as an approval card's "Open thread").
    @ViewBuilder private var openThreadAction: some View {
        if let threadID = item.threadId {
            Button { navigator.open(.thread(threadID)) } label: { Text("Open").frame(minHeight: Metrics.control).contentShape(Rectangle()) }
                .accessibilityLabel("Open conversation")
                .accessibilityHint("Opens the conversation for this item")
                .accessibilityIdentifier("nudge.open")
        }
    }
    @ViewBuilder private var sourceAction: some View {
        if let source = item.candidate.operationalSource {
            if source.kind == "job" {
                Button { navigator.open(.recurring) } label: { Text("Open Recurring").frame(minHeight: Metrics.control).contentShape(Rectangle()) }
            } else {
                Button { showHealth = true } label: { Text("Open Status").frame(minHeight: Metrics.control).contentShape(Rectangle()) }
            }
        } else if let link = PrismSourceLink(web: item.sourceLink, noteID: item.candidate.sourceId) {
            Button {
                SourceLinkOpener.open(link, with: openURL)
            } label: { Text("Open Source").frame(minHeight: Metrics.control).contentShape(Rectangle()) }
            .contextMenu { Button("Open in Browser") { openURL(link.web) } }
        }
    }
    private var moreActions: some View {
        Menu {
            Button("Snooze one day") { Task { await center.act(item.id, .snooze, until: Date().addingTimeInterval(86400)) } }
            Button("Not important") { Task { await center.act(item.id, .noise) } }
            Button("Relevant") { Task { await center.act(item.id, .relevant) } }
            Button("Hide") { Task { await center.act(item.id, .dismiss) } }
        } label: { Label("More", systemImage: "ellipsis").frame(minWidth: Metrics.control, minHeight: Metrics.control).contentShape(Rectangle()) }
        .accessibilityLabel("More nudge actions")
    }
    @ViewBuilder private var primaryActions: some View {
        if ["reply-owed", "unprocessed"].contains(item.candidate.kind) && item.candidate.operationalSource == nil {
            Button { start(.draftReply) } label: { Text("Draft reply").frame(minHeight: Metrics.buttonLabel).contentShape(Rectangle()) }.buttonStyle(.bordered)
        }
        Button { start(.startWorking) } label: { Text("Start working").frame(minHeight: Metrics.buttonLabel).contentShape(Rectangle()) }.prominentButton()
    }
    private func start(_ action: NudgeStart) {
        Task { if let thread = await center.start(item.id, action) { navigator.open(.thread(thread)) } }
    }
}
