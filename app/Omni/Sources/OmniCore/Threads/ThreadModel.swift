import Foundation
import Observation
import OmniClient
import PrismTransport

/// One open thread: its stored history, the turn that is streaming, the composer.
///
/// Stream rules (PrismKit README § Streams):
/// - Events are applied once, by sequence number; live text deltas are replaced by the
///   block's final text (`TurnTranscript`).
/// - A stream that ends without the turn's `result` proves nothing: the thread is read
///   again and, while it still names an active turn, the stream is attached again from
///   the last event seen.
/// - One `Idempotency-Key` per press of Send. A retry after an unclear outcome resends the
///   SAME key, so the server answers the turn it already started.
@MainActor
@Observable
public final class ThreadModel {
    public enum Connection: Equatable, Sendable {
        case idle
        case live
        /// The connection dropped; PrismKit is reconnecting.
        case reconnecting
    }

    public enum SendState: Equatable, Sendable {
        case idle
        case sending
        /// The message is kept (``pendingText``). `retry` resends it with the same key.
        case failed(message: String)
    }

    public let threadID: String
    public private(set) var thread: OmniThread?
    public private(set) var phase: LoadPhase = .idle
    public private(set) var activeTurnID: String?
    public private(set) var connection: Connection = .idle
    public private(set) var sendState: SendState = .idle
    /// The message being delivered, or kept after a failed delivery.
    public private(set) var pendingText: String? {
        didSet { if pendingText == nil { pendingAttachments = [] } }
    }
    /// The pictures that message carries (with it from the press of Send until the server lists it).
    public private(set) var pendingAttachments: [ComposerAttachment] = []
    /// The pictures waiting in the composer.
    public let attachments: AttachmentTray
    /// Uploaded pictures already read for a thumbnail, by upload id.
    private var thumbnails: [String: Data] = [:]
    /// Why the last turn did not finish (plain words); nil after a turn that worked.
    public private(set) var turnEnded: String?
    /// A problem with the live connection that reconnecting did not fix.
    public private(set) var streamProblem: String?
    public private(set) var isStopping = false
    /// The agent no longer has this conversation (the server answered 404, or the list
    /// already said so). Nothing is retried: the view offers to remove it or to check again.
    public private(set) var isUnavailable = false
    /// The view is on screen (set by ``open()`` / ``close()``).
    public private(set) var isOpen = false
    private var sceneActive = false
    private var acknowledgedSequence: Int?
    /// The thread's `lastSeq` when its stored events were last read for a failed turn's reason.
    private var outcomeReadAtSeq: Int?
    /// The composer's text.
    public var draft = "" { didSet { keepDraft() } }
    /// The models this conversation may be switched to; nil until read (or when the server has none).
    public private(set) var modelMenu: ModelMenu?
    /// Why the last model change did not happen (plain words); nil after one that worked.
    public private(set) var modelProblem: String?

    private let service: any OmniService
    private let approvals: ApprovalCenter
    private let cards: CardsModel?
    private let sink: ErrorSink
    private let sleep: @Sendable (Duration) async throws -> Void
    private var detail: ThreadDetail?
    private var transcript = TurnTranscript()
    /// The last persisted event applied or skipped: where a re-attach resumes.
    private var cursor = 0
    private var pendingKey: IdempotencyKey?
    private let drafts: DraftStore?
    /// An attempt to send the pending message ended without an answer, so it may have arrived —
    /// whatever a later attempt says.
    private var mayHaveArrived = false
    /// The pending message definitely never reached the server.
    private var undelivered = false { didSet { if undelivered != oldValue { keepDraft() } } }
    /// Whether the pending message is a voice turn; kept so a retry resends it as one.
    private var pendingSpoken = false
    private var followTask: Task<Void, Never>?
    private var followGeneration = 0
    /// Told when the server says the thread is gone, so the list can show it too.
    private let onUnavailable: @MainActor (String) -> Void
    private var isLoading = false
    private var createdVoiceTurn: String?
    private var createdPrompt: String?
    private var replayedVoiceTurn: String?
    public private(set) var completedVoiceTurnID: String?
    private var lastSendAccepted = false
    public private(set) var completedVoiceTimeline: [TimelineItem] = []

    /// Replay only the exact first turn created by this voice composer.
    public func rememberCreatedVoiceTurn(_ turn: String) { createdVoiceTurn = turn }
    /// Creation accepts the first prompt before the new chat can read its history.
    /// Keep that accepted message visible until the server lists it, even if the
    /// first completed snapshot has only the reply.
    public func rememberCreatedPrompt(_ prompt: String) { createdPrompt = prompt }
    public func takeCompletedVoiceTimeline() -> [TimelineItem] {
        let result = completedVoiceTimeline
        completedVoiceTimeline = []
        completedVoiceTurnID = nil
        return result
    }

    private let onRead: @MainActor (String, Int) -> Void
    init(threadID: String, service: any OmniService, approvals: ApprovalCenter, cards: CardsModel? = nil, sink: ErrorSink, sleep: @escaping @Sendable (Duration) async throws -> Void, drafts: DraftStore? = nil, onRead: @escaping @MainActor (String, Int) -> Void = { _, _ in }, onUnavailable: @escaping @MainActor (String) -> Void = { _ in }) {
        self.onRead = onRead
        self.threadID = threadID
        self.service = service
        self.attachments = AttachmentTray(service: service, describe: { sink.describe($0) })
        self.approvals = approvals
        self.cards = cards
        self.sink = sink
        self.sleep = sleep
        self.onUnavailable = onUnavailable
        self.drafts = drafts
        self.draft = drafts?.text(for: threadID) ?? ""
    }

    /// Keep the unsent words for the next launch: the box's text, joined to a message the server
    /// certainly did not take. One that MAY have arrived is not kept: finding it in the box again
    /// would invite sending it twice.
    private func keepDraft() {
        guard let drafts else { return }
        if undelivered, let pendingText {
            drafts.set(draft.isEmpty || pendingText.isEmpty ? pendingText + draft : pendingText + "\n" + draft, for: threadID)
        } else {
            drafts.set(draft, for: threadID)
        }
    }

    public var isRunning: Bool { activeTurnID != nil }

    // MARK: Model (this conversation only)

    /// The server offers a choice of model.
    public var offersModelChoice: Bool { modelMenu?.enabled == true && !(modelMenu?.models.isEmpty ?? true) }

    /// What this conversation uses: its chosen model, else the agent's default.
    public var modelLabel: String {
        if let choice = thread?.modelChoice {
            if let used = autoUsed { return "\(choice.model), last answer by \(used)" }
            return modelMenu?.models.first(where: { $0.choice == choice })?.displayName ?? choice.model
        }
        return modelMenu?.hermesDefault.map { "Default (\($0.model))" } ?? "Default"
    }

    /// On Auto, the model its last turn ran on, by its short name ("qwen4-35b", not "maker/qwen4-35b").
    private var autoUsed: String? {
        guard thread?.modelChoice?.provider == "auto", let used = thread?.autoDecision?.model else { return nil }
        return used.split(separator: "/").last.map(String.init) ?? used
    }

    /// The chip under the message box: the chosen model's own name, else the default's wording.
    /// On Auto also the model of the last turn: "Auto (claude-opus-5-6)".
    public var modelChipName: String {
        guard let choice = thread?.modelChoice else { return modelLabel }
        return autoUsed.map { "\(choice.model) (\($0))" } ?? choice.model
    }

    /// Read the picker's list: when the thread opens, and again when the app comes back to the
    /// front. A server without it (or an error on the first read) simply offers no picker; an
    /// error on a later read keeps the list already shown.
    public func loadModels() async {
        if let menu = try? await service.models() { modelMenu = menu }
    }

    /// Switch THIS conversation to a model (nil = the agent's default) from a tap. The next turn
    /// uses it; other conversations and the agent's default are untouched. Not retried.
    public func chooseModel(_ choice: ModelChoice?) async {
        if let choice, modelMenu?.models.first(where: { $0.choice == choice })?.available != true { return }
        modelProblem = nil
        do {
            thread = try await service.setThreadModel(threadID, choice)
        } catch {
            modelProblem = sink.describe(error) ?? nil
        }
    }
    /// A message needs words or a picture; it waits for uploads to finish, and is held back while
    /// the conversation's model cannot read the pictures attached.
    public var canSend: Bool {
        guard !isUnavailable, !isRunning, sendState != .sending, pendingText == nil, !attachments.isUploading else { return false }
        if attachments.ready.isEmpty { return !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        // Only a picture needs a model that sees; a document is read by the agent on any model.
        return attachmentBlock == nil || !attachments.hasReadyImage
    }

    // MARK: Attachments

    /// Why a PICTURE cannot be attached in this conversation right now (its model reads text
    /// only); nil when it can, or when the server has not said either way. Documents always can.
    public var attachmentBlock: String? {
        if let choice = thread?.modelChoice {
            guard modelMenu?.models.first(where: { $0.choice == choice })?.vision == false else { return nil }
            return "\(choice.model) can’t read pictures. Choose another model to attach one."
        }
        guard modelMenu?.hermesDefaultVision == false else { return nil }
        return "The default model can’t read pictures. Choose another model to attach one."
    }

    /// The pictures a stored message was sent with (`itemID`: its timeline row's id).
    public func attachments(forMessage itemID: String) -> [OmniUpload] {
        guard let detail else { return [] }
        for (index, message) in detail.messages.enumerated() where !message.attachments.isEmpty {
            if ThreadTimeline.messageID(index: index, message: message) == itemID { return message.attachments }
        }
        return []
    }

    /// An uploaded picture's bytes for a thumbnail (read once, then kept while the thread is open).
    /// Nil when it cannot be read: removed, expired, or the server is unreachable.
    public func thumbnail(for upload: OmniUpload) async -> Data? {
        if let known = thumbnails[upload.id] { return known }
        if let mine = pendingAttachments.first(where: { $0.upload?.id == upload.id }) { return mine.preview }
        guard !upload.expired, let data = try? await service.uploadData(upload.id) else { return nil }
        thumbnails[upload.id] = data
        return data
    }
    public var title: String { thread.map(ThreadGrouping.displayTitle) ?? "Thread" }

    /// Everything the transcript shows, top to bottom.
    public var timeline: [TimelineItem] {
        // A draft shows once: while its card is draft-ready and shown inline, the card carries it.
        var owned = Set<String>()
        for card in (detail?.itemCards ?? []) + transcript.itemCards {
            let current = cards?.card(for: card.id) ?? card
            if current.state == .draftReady, let id = current.latestApprovalID { owned.insert(id) }
        }
        let liveItems = ThreadTimeline.live(transcript, turnRunning: isRunning).filter {
            if case .approval(let id) = $0 { return !owned.contains(id) }
            return true
        }
        var liveApprovals = Set<String>()
        var liveCards = Set<String>()
        for item in liveItems {
            if case .approval(let id) = item { liveApprovals.insert(id) }
            if case .card(let id, _) = item { liveCards.insert(id) }
        }
        var items = detail.map { ThreadTimeline.history($0, excludingApprovals: liveApprovals.union(owned), excludingCards: liveCards) } ?? []
        if let createdPrompt {
            items.insert(.message(id: "created", role: .user, text: ThreadTimeline.userText(createdPrompt), at: nil), at: 0)
        }
        if let pendingText {
            if case .failed = sendState {
                items.append(.pendingMessage(text: pendingText, failed: true))
            } else {
                items.append(.pendingMessage(text: pendingText, failed: false))
            }
        }
        items.append(contentsOf: liveItems)
        // Cards first seen on the stream (not yet in the stored detail) join at the end.
        let stored = Set(detail?.itemCards.map(\.id) ?? [])
        items.append(contentsOf: transcript.itemCards.filter { !stored.contains($0.id) }.map { .itemCard(id: $0.id) })
        if let turnEnded, !isRunning { items.append(.turnEnded(text: turnEnded)) }
        return items
    }

    // MARK: Lifecycle

    /// The thread came on screen: read it and follow a running turn.
    ///
    /// - Parameter knownGone: the thread list already says the agent no longer has it —
    ///   nothing is asked of the server; the unavailable state is shown at once.
    public func open(knownGone: Bool = false) async {
        isOpen = true
        if knownGone, detail == nil { markUnavailable() }
        // Unavailable is not retried by coming back to the thread; "Check Again" asks.
        guard !isUnavailable else { return }
        await reload(showLoading: detail == nil)
    }

    /// The person asked to look again (the unavailable state's "Check Again", or Try Again).
    public func checkAgain() async {
        isUnavailable = false
        await reload(showLoading: true)
    }

    private func markUnavailable() {
        stopFollowing()
        isUnavailable = true
        activeTurnID = nil
        streamProblem = nil
        phase = .failed(PlainLanguage.threadUnavailable)
        onUnavailable(threadID)
    }

    /// The thread left the screen: drop the live connection. A running turn keeps running
    /// on the server; ``open()`` attaches to it again.
    public func close() {
        isOpen = false
        stopFollowing()
        // Its rows stay alive in an eager stack; a video in them must not keep playing.
        PlaybackGate.pauseAll()
    }

    /// A notice named this thread (an agent-initiated message, a decision, a new card).
    public func changedOnServer() async {
        // While a turn streams, its own events carry the news. A thread that is gone, or
        // whose first read has not answered yet, is not asked again by a notice.
        guard isOpen, followTask == nil, !isUnavailable, !isLoading else { return }
        await reload(showLoading: false)
    }

    public func reload() async {
        guard !isUnavailable else { return }
        await reload(showLoading: false)
    }

    private func reload(showLoading: Bool) async {
        // One read at a time: opening a thread while a notice arrives must not ask twice.
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        if showLoading { phase = .loading }
        do {
            let fresh = try await service.thread(threadID)
            apply(fresh)
            isUnavailable = false
            phase = .loaded
            await acknowledgeVisibleSnapshot(fresh.thread)
            if let turn = createdVoiceTurn, followTask == nil {
                createdVoiceTurn = nil
                replayedVoiceTurn = turn
                startFollowing(turn: turn, replayTurn: true)
            } else if let turn = fresh.activeTurnId {
                if followTask == nil { startFollowing(turn: turn, replayTurn: true) }
            } else if followTask == nil {
                activeTurnID = nil
                await readWhyTheLastTurnFailed(fresh)
            }
        } catch {
            if PlainLanguage.isNotFound(error) {
                markUnavailable()
                return
            }
            guard let message = sink.describe(error, reading: true) else {
                // Signed out or cancelled: never leave the spinner up.
                if detail == nil, phase == .loading { phase = .idle }
                return
            }
            if detail == nil { phase = .failed(message) } else { streamProblem = message }
        }
    }

    /// Read receipts require both a displayed conversation and a foreground app.
    public func setSceneActive(_ active: Bool) {
        sceneActive = active
        if active, isOpen, let snapshot = thread {
            Task { await acknowledgeVisibleSnapshot(snapshot) }
        }
    }

    private func acknowledgeVisibleSnapshot(_ snapshot: OmniThread) async {
        await Task.yield()
        guard isOpen, sceneActive, snapshot.unread > 0 else { return }
        guard (try? await service.acknowledgeThreadRead(threadID, through: snapshot.lastSeq)) == true else { return }
        acknowledgedSequence = snapshot.lastSeq
        guard isOpen, sceneActive else { return }
        onRead(threadID, snapshot.lastSeq)
        if thread?.lastSeq == snapshot.lastSeq { thread?.unread = 0 }
    }

    private func apply(_ fresh: ThreadDetail) {
        // It is the thread's first message: any stored message of the owner's is that one.
        if createdPrompt != nil, fresh.messages.contains(where: { $0.role == .user }) {
            self.createdPrompt = nil
        }
        detail = fresh
        thread = fresh.thread
        if fresh.thread.lastSeq == acknowledgedSequence { thread?.unread = 0 }
        approvals.ingest(fresh.approvals)
        cards?.ingest(fresh.itemCards)
        if followTask == nil { cursor = max(cursor, fresh.thread.lastSeq) }
        // The server now lists the message that was pending.
        if let pendingText, sendState == .idle, fresh.messages.last(where: { $0.role == .user })?.text == pendingText {
            self.pendingText = nil
            pendingKey = nil
        }
    }

    // MARK: Sending

    /// Send the composer's text. One new `Idempotency-Key` per press.
    @discardableResult public func send(spoken: Bool = false) async -> Bool {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSend else { return false }
        let pictures = attachments.takeReady()
        guard !text.isEmpty || !pictures.isEmpty else { return false }
        draft = ""
        return await begin(text, spoken: spoken, attachments: pictures)
    }

    /// Send `text` as a spoken turn. A running turn leaves the words with the voice layer (it holds
    /// them again); any other refusal, here or from the server, keeps them in the composer.
    @discardableResult public func sendSpoken(_ text: String) async -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isRunning else { return false }
        guard !isUnavailable, sendState != .sending, pendingText == nil else {
            keepSpokenWords(text)
            return false
        }
        return await begin(text, spoken: true)
    }

    private func begin(_ text: String, spoken: Bool, attachments pictures: [ComposerAttachment] = []) async -> Bool {
        completedVoiceTimeline = []; completedVoiceTurnID = nil
        lastSendAccepted = false
        pendingText = text
        pendingAttachments = pictures
        // What was just uploaded is what the thumbnail shows: no need to read it back.
        for picture in pictures { if let id = picture.upload?.id { thumbnails[id] = picture.preview } }
        pendingKey = .random()
        mayHaveArrived = false
        pendingSpoken = spoken
        await deliver()
        return lastSendAccepted
    }

    /// Hand a message the server did not take back to the composer: typed text only.
    private func returnToDraft(_ text: String, keepSpoken: Bool = true) {
        if !pendingSpoken { draft = text } else if keepSpoken { keepSpokenWords(text) }
        // Its pictures go back to the composer too (they are still on the server, unsent).
        attachments.restore(pendingAttachments)
    }

    /// Spoken words the turn did not take: join them after anything already typed.
    private func keepSpokenWords(_ text: String) {
        draft = draft.isEmpty ? text : draft + " " + text
    }

    /// Try the kept message again — with the key of the press that made it.
    public func retrySend() async {
        guard case .failed = sendState, pendingText != nil, pendingKey != nil else { return }
        await deliver()
    }

    /// Give the kept message back to the composer instead of sending it.
    public func discardPending() {
        guard case .failed = sendState, let text = pendingText else { return }
        draft = draft.isEmpty || text.isEmpty ? text + draft : text + "\n" + draft
        attachments.restore(pendingAttachments)
        pendingText = nil
        pendingKey = nil
        undelivered = false
        sendState = .idle
    }

    private func deliver() async {
        guard let text = pendingText, let key = pendingKey else { return }
        let spoken = pendingSpoken
        undelivered = false
        sendState = .sending
        turnEnded = nil
        streamProblem = nil
        do {
            let start = try await service.startTurn(threadID: threadID, text: text, spoken: spoken, attachmentIDs: pendingAttachments.compactMap { $0.upload?.id }, idempotencyKey: key)
            sendState = .idle
            switch start {
            case .started(let turnId):
                lastSendAccepted = true
                startFollowing(turn: turnId, replayTurn: false)
            case .replayed(let turnId, let status):
                lastSendAccepted = true
                // The server had already started this turn (an earlier attempt got through).
                if status == "running" {
                    startFollowing(turn: turnId, replayTurn: true)
                } else {
                    pendingText = nil
                    pendingKey = nil
                    await reload(showLoading: false)
                }
            case .alreadyRunning(let turnId):
                // Another turn is running: nothing was sent. Hand typed text back and attach;
                // spoken words stay with the voice layer.
                returnToDraft(text, keepSpoken: false)
                pendingText = nil
                pendingKey = nil
                if followTask == nil { startFollowing(turn: turnId, replayTurn: true) }
            }
        } catch {
            guard let message = sink.describe(error) else {
                sendState = .idle
                return
            }
            if let e = error as? PrismError, case .rejected = e {
                // A definite refusal: nothing to retry.
                returnToDraft(text)
                pendingText = nil
                pendingKey = nil
                sendState = .idle
                streamProblem = message
            } else if PlainLanguage.outcomeIsUnknown(error) {
                mayHaveArrived = true
                sendState = .failed(message: "It isn't clear whether your message arrived. Try again — it can't be sent twice.")
            } else {
                sendState = .failed(message: message)
                undelivered = !mayHaveArrived
            }
        }
    }

    // MARK: Stop

    /// Stop the running turn (⌘.). The stream then delivers the turn's `cancelled` result.
    public func stop() async {
        guard let turn = activeTurnID, !isStopping else { return }
        isStopping = true
        defer { isStopping = false }
        do {
            let answer = try await service.cancelTurn(turn)
            if answer.status != "cancelling" {
                // The turn had already ended.
                await reload(showLoading: false)
            }
        } catch {
            if let message = sink.describe(error) { streamProblem = "Couldn't stop it. \(message)" }
        }
    }

    // MARK: Following a turn

    private func stopFollowing() {
        followGeneration += 1
        followTask?.cancel()
        followTask = nil
        connection = .idle
    }

    /// - Parameter replayTurn: the turn started before this stream (the thread was opened
    ///   mid-turn, or a retried send was already running): read the stored events from the
    ///   start and show only this turn's.
    private func startFollowing(turn: String, replayTurn: Bool) {
        stopFollowing()
        activeTurnID = turn
        transcript = TurnTranscript()
        if replayTurn { cursor = 0 }
        let generation = followGeneration
        followTask = Task { [weak self] in
            await self?.follow(generation: generation)
        }
    }

    private func follow(generation: Int) async {
        var idleAttaches = 0
        attach: while !Task.isCancelled, generation == followGeneration {
            var sawResult = false
            var progressed = false
            do {
                for try await update in service.threadStream(threadID: threadID, after: cursor) {
                    guard generation == followGeneration else { return }
                    switch update {
                    case .connected:
                        connection = .live
                        streamProblem = nil
                    case .reconnecting:
                        connection = .reconnecting
                    case .event(let envelope):
                        if let seq = envelope.seq {
                            guard seq > cursor else { continue }
                            cursor = seq
                            progressed = true
                        }
                        if case .approval(let approval) = envelope.event { approvals.ingest([approval]) }
                        if case .itemCard(let card) = envelope.event { cards?.ingest([card]) }
                        // Stored events of earlier turns are history, not this turn.
                        if replayedVoiceTurn != nil {
                            guard envelope.turnId == activeTurnID else { continue }
                        } else {
                            guard envelope.turnId == nil || envelope.turnId == activeTurnID else { continue }
                        }
                        // The server re-sends an approval, with no turn, each time its status changes
                        // (approved, sent, done). One the stored thread already holds is updated in place
                        // through the ApprovalCenter above; taken into this turn it would jump to the
                        // bottom of the chat on every change (owner report 2026-11-17).
                        if envelope.turnId == nil, case .approval(let approval) = envelope.event,
                           detail?.approvals.contains(where: { $0.id == approval.id }) == true,
                           !transcript.containsApproval(approval.id) {
                            transcript.passOver(envelope)
                            continue
                        }
                        transcript.apply(envelope)
                        if case .result = envelope.event { sawResult = true }
                    }
                }
            } catch {
                guard generation == followGeneration else { return }
                if error is CancellationError { return }
                if PlainLanguage.isNotFound(error) {
                    // The stream itself is a 404: read the thread once to learn whether it is gone.
                    followTask = nil
                    connection = .idle
                    activeTurnID = nil
                    await reload(showLoading: false)
                    return
                }
                if let message = sink.describe(error) { streamProblem = message }
                break attach
            }
            guard !Task.isCancelled, generation == followGeneration else { return }

            // The stream ended. Whether the turn did is the server's to say.
            let fresh: ThreadDetail
            do {
                fresh = try await service.thread(threadID)
            } catch {
                guard generation == followGeneration else { return }
                if PlainLanguage.isNotFound(error) {
                    followTask = nil
                    markUnavailable()
                    return
                }
                if let message = sink.describe(error) { streamProblem = message }
                break attach
            }
            guard generation == followGeneration else { return }
            await acknowledgeVisibleSnapshot(fresh.thread)
            guard generation == followGeneration else { return }

            if sawResult {
                finishTurn(with: fresh)
                guard let next = fresh.activeTurnId else { break attach }
                // Another turn started meanwhile (a revise, a queued message): follow it.
                activeTurnID = next
                idleAttaches = 0
                continue attach
            }
            guard let stillActive = fresh.activeTurnId else {
                // No result seen, and nothing runs any more: the stored thread is the truth.
                finishTurn(with: fresh)
                break attach
            }
            if stillActive != activeTurnID {
                activeTurnID = stillActive
                transcript = TurnTranscript()
            }
            apply(fresh)
            // Re-attach from the last event seen. Back off when an attach brought nothing.
            idleAttaches = progressed ? 0 : idleAttaches + 1
            if idleAttaches > 0 {
                connection = .reconnecting
                let delay = Duration.milliseconds(min(10_000, 500 * (1 << min(idleAttaches - 1, 5))))
                do { try await sleep(delay) } catch { return }
            }
        }
        guard generation == followGeneration else { return }
        followTask = nil
        connection = .idle
    }

    /// A thread opened after its last turn failed shows only the person's message: the reason
    /// was said on the stream, while it ran. The stored events still hold it, so read the last
    /// few once and say it again ("The connection to the agent was lost before it finished.").
    /// Only for a thread the server marks as needing the person with no draft waiting — the
    /// mark a failed turn leaves — and once per state of the thread.
    private func readWhyTheLastTurnFailed(_ fresh: ThreadDetail) async {
        let lastSeq = fresh.thread.lastSeq
        guard turnEnded == nil, fresh.thread.state == .needsYou, lastSeq > 0, outcomeReadAtSeq != lastSeq,
              !fresh.approvals.contains(where: \.isPending) else { return }
        outcomeReadAtSeq = lastSeq
        var last: (ok: Bool, code: String?)?
        do {
            for try await update in service.threadStream(threadID: threadID, after: max(0, lastSeq - 12)) {
                if case .reconnecting = update { break }
                if case .event(let envelope) = update, case .result(let ok, _, let code) = envelope.event { last = (ok, code) }
            }
        } catch {
            return // Not worth a message of its own: the thread itself loaded.
        }
        // Something started meanwhile: its own stream says what happens.
        guard followTask == nil, activeTurnID == nil, turnEnded == nil, let last, !last.ok, last.code != "cancelled" else { return }
        turnEnded = PlainLanguage.turnFailure(last.code)
    }

    private func finishTurn(with fresh: ThreadDetail) {
        if let result = transcript.result, !result.ok {
            turnEnded = PlainLanguage.turnFailure(result.errorCode)
        } else {
            turnEnded = nil
        }
        if let turn = activeTurnID {
            completedVoiceTurnID = turn
            completedVoiceTimeline = timeline.filter { if case .streamingText = $0 { return true }; return false }
            replayedVoiceTurn = nil
        }
        // History now holds what the stream showed; keeping both would show it twice.
        transcript = TurnTranscript()
        activeTurnID = nil
        pendingText = nil
        pendingKey = nil
        sendState = .idle
        apply(fresh)
        cursor = max(cursor, fresh.thread.lastSeq)
    }
}

public extension ModelMenuEntry {
    /// The second line of a menu entry: the provider, and for a model that cannot be chosen, why.
    var menuDetail: String {
        if available { return providerName }
        let why = switch reason {
        case "provider_not_signed_in": "not signed in"
        case "model_not_listed": "not offered by the provider right now"
        case "provider_unknown": "provider not set up"
        default: "not available"
        }
        return "\(providerName) — \(why)"
    }
}
