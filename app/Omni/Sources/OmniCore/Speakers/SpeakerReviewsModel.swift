import Foundation
import Observation
import OmniClient
import PrismModels

/// The speaker-review routes the app calls ("Confirm speakers"). `LiveOmniService` is the real one;
/// tests and the sample gallery use fakes.
public protocol SpeakerReviewService: Sendable {
    func speakerReviews() async throws -> SpeakerReviewList
    func speakerReview(_ id: String) async throws -> SpeakerReview
    func speakerClip(_ id: String, rowID: String) async throws -> Data
    func answerSpeaker(_ id: String, rowID: String, choice: SpeakerReview.Choice, name: String?, email: String?) async throws -> SpeakerReview
}

extension LiveOmniService: SpeakerReviewService {
    public func speakerReviews() async throws -> SpeakerReviewList { try await client.speakerReviews() }
    public func speakerReview(_ id: String) async throws -> SpeakerReview { try await client.speakerReview(id) }
    public func speakerClip(_ id: String, rowID: String) async throws -> Data { try await client.speakerClip(id, rowID: rowID) }
    public func answerSpeaker(_ id: String, rowID: String, choice: SpeakerReview.Choice, name: String?, email: String?) async throws -> SpeakerReview {
        try await client.answerSpeaker(id, rowID: rowID, choice: choice, name: name, email: email)
    }
}

/// What Today's "Needs you" section lists (`SessionModel.todayNeedsYou`).
public struct TodayNeedsYou: Equatable, Sendable {
    /// Pending drafts, as Today read them.
    public let approvalIDs: [String]
    /// Speaker reviews with a row still to answer, newest first.
    public let speakerReviews: [SpeakerReview]
    public init(approvalIDs: [String], speakerReviews: [SpeakerReview]) {
        self.approvalIDs = approvalIDs; self.speakerReviews = speakerReviews
    }
    /// Only then may Today say "Nothing needs a decision."
    public var isClear: Bool { approvalIDs.isEmpty && speakerReviews.isEmpty }
}

/// Open speaker reviews (and done ones from the last day) for the top of Needs you, plus the one
/// the owner has open. An answer shows at once and is put back if the server refuses it.
@MainActor @Observable
public final class SpeakerReviewsModel {
    public private(set) var reviews: [SpeakerReview] = []
    public private(set) var phase: LoadPhase = .idle
    /// Rows with an answer on its way, as "<review>/<row>".
    public private(set) var busy: Set<String> = []
    /// A failed answer or clip, per review id.
    public private(set) var notices: [String: String] = [:]
    /// The review on screen (a card tap or `omni://speakers/<id>`).
    public var presentedID: String?

    private let service: any SpeakerReviewService
    private let sink: ErrorSink
    @ObservationIgnored private var clips: [String: Data] = [:]
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private var dirty = false

    public init(service: any SpeakerReviewService, sink: ErrorSink) {
        self.service = service
        self.sink = sink
    }

    /// What goes at the top of Needs you: the reviews that still ask something, newest first. A
    /// review whose every asked speaker has an answer goes at once (2026-12-08: the owner filled in
    /// the speakers and the card stayed, because done reviews were listed for a day). It stays
    /// reachable for corrections through its `omni://speakers/<id>` link (`present`).
    public var cards: [SpeakerReview] {
        reviews.filter(\.isAsking).sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
    }
    /// How many reviews still ask something (the Needs you badge counts these).
    public var askingCount: Int { cards.count }
    public func review(_ id: String) -> SpeakerReview? { reviews.first { $0.id == id } }
    public func isBusy(_ reviewID: String, _ rowID: String) -> Bool { busy.contains("\(reviewID)/\(rowID)") }
    public func notice(for reviewID: String) -> String? { notices[reviewID] }

    public func refresh() async {
        if refreshing { dirty = true; return }
        refreshing = true
        defer { refreshing = false }
        repeat {
            dirty = false
            if phase != .loaded { phase = .loading }
            do {
                let list = try await service.speakerReviews()
                // A row being answered right now keeps the tap's copy until the answer comes back.
                reviews = list.reviews.map { fresh in
                    if busy.contains(where: { $0.hasPrefix("\(fresh.id)/") }), let current = review(fresh.id) { return current }
                    return fresh
                }
                if let id = presentedID, review(id) == nil { await load(id) }
                phase = .loaded
            } catch {
                phase = .failed(sink.describe(error, reading: true) ?? "Couldn’t load speaker reviews")
            }
        } while dirty
    }

    /// Open a review (a notification tap names one that may not be listed yet).
    public func present(_ id: String) async {
        presentedID = id
        if review(id) == nil { await load(id) }
    }

    private func load(_ id: String) async {
        do { put(try await service.speakerReview(id)) } catch { notices[id] = sink.describe(error, reading: true) }
    }

    private func put(_ review: SpeakerReview) {
        if let i = reviews.firstIndex(where: { $0.id == review.id }) { reviews[i] = review } else { reviews.insert(review, at: 0) }
    }

    /// One answer. `other` needs a name (1–120 characters); the email is optional.
    @discardableResult
    public func answer(_ reviewID: String, rowID: String, choice: SpeakerReview.Choice, name: String? = nil, email: String? = nil) async -> Bool {
        guard let original = review(reviewID), let row = original.rows.first(where: { $0.id == rowID }) else { return false }
        let key = "\(reviewID)/\(rowID)"
        guard !busy.contains(key) else { return false }
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedEmail = email?.trimmingCharacters(in: .whitespacesAndNewlines)
        let optimistic: SpeakerReview.Answer
        switch choice {
        case .confirm:
            guard let guess = row.guess else { return false }
            optimistic = .init(choice: .confirm, name: guess.name, email: guess.email)
        case .other:
            guard let n = trimmedName, !n.isEmpty, n.count <= 120 else { return false }
            optimistic = .init(choice: .other, name: n, email: trimmedEmail?.isEmpty == false ? trimmedEmail : nil)
        case .skip:
            optimistic = .init(choice: .skip)
        }
        busy.insert(key)
        notices[reviewID] = nil
        put(original.with(answer: optimistic, for: rowID))
        defer { busy.remove(key) }
        do {
            put(try await service.answerSpeaker(reviewID, rowID: rowID, choice: choice, name: optimistic.name.flatMap { choice == .other ? $0 : nil }, email: choice == .other ? optimistic.email : nil))
            return true
        } catch {
            // Put the row back as it was, unless something newer replaced the tap's copy.
            if let now = review(reviewID), now.answers[rowID] == optimistic { put(original) }
            notices[reviewID] = sink.describe(error) ?? "Couldn’t save that answer"
            return false
        }
    }

    /// The row's clip, fetched once per session.
    public func clip(_ reviewID: String, rowID: String) async -> Data? {
        let key = "\(reviewID)/\(rowID)"
        if let data = clips[key] { return data }
        do {
            let data = try await service.speakerClip(reviewID, rowID: rowID)
            clips[key] = data
            return data
        } catch {
            notices[reviewID] = sink.describe(error, reading: true) ?? "Couldn’t play that clip"
            return nil
        }
    }
}
