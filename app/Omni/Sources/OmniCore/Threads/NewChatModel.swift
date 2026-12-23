import Foundation
import Observation
import OmniClient

/// The model chip of the New Chat box: the model the conversation being written will START on.
///
/// Nothing is sent until the chat is created; the choice then rides on the create request, so the
/// first turn already runs on it. Every new chat begins on Default: like the chip inside a
/// conversation, a choice belongs to one conversation and is not remembered for the next.
@MainActor
@Observable
public final class NewChatModel {
    /// The models a conversation may use; nil until read (or when the server has none).
    public private(set) var menu: ModelMenu?
    /// The model chosen for this new chat; nil = the agent's default.
    public private(set) var choice: ModelChoice?

    private let service: any OmniService

    public init(service: any OmniService) {
        self.service = service
    }

    /// The server offers a choice of model.
    public var offersModelChoice: Bool { menu?.enabled == true && !(menu?.models.isEmpty ?? true) }

    /// "Default (gpt-6.2-sol)", or the chosen model with its provider.
    public var label: String {
        if let choice { return menu?.models.first(where: { $0.choice == choice })?.displayName ?? choice.model }
        return menu?.hermesDefault.map { "Default (\($0.model))" } ?? "Default"
    }

    /// The chip: the chosen model's own name, else the default's wording.
    public var chipName: String { choice?.model ?? label }

    /// Read the list (when the box appears). An error keeps what is shown. A model chosen earlier that
    /// the server no longer offers as available goes back to Default, so it is never sent.
    public func load() async {
        guard let fresh = try? await service.models() else { return }
        menu = fresh
        if let choice, fresh.models.first(where: { $0.choice == choice })?.available != true { self.choice = nil }
    }

    /// Choose from a tap: an available entry of the list, or nil for the default.
    public func choose(_ choice: ModelChoice?) {
        if let choice, menu?.models.first(where: { $0.choice == choice })?.available != true { return }
        self.choice = choice
    }

    /// The chat was started: the next one begins on Default again.
    public func reset() { choice = nil }

    /// Why a PICTURE cannot be attached to this new chat (the model it would start on reads text
    /// only); nil when it can, or when the server has not said either way. Follows the chip.
    public var imageBlock: String? {
        if let choice {
            guard menu?.models.first(where: { $0.choice == choice })?.vision == false else { return nil }
            return "\(choice.model) can’t read pictures. Choose another model to attach one."
        }
        guard menu?.hermesDefaultVision == false else { return nil }
        return offersModelChoice
            ? "The default model can’t read pictures. Choose another model to attach one."
            : "The default model can’t read pictures. Start the chat with words or a file."
    }
}
