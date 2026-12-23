import Foundation
import Observation
import OmniClient
import PrismTransport

/// Settings → Default Model: the model the agent uses EVERYWHERE nothing else is chosen
/// (Telegram, scheduled jobs, meetings, and every conversation without its own model).
///
/// What is shown is always what the agent itself reports (`GET /api/omni/models`), read again
/// after every attempt; nothing is remembered on the device. A failed change leaves the old
/// default in place and says why.
@MainActor @Observable
public final class DefaultModelSettings {
    /// The server's menu: its allowlist, each model marked reachable or not, and the default.
    public private(set) var menu: ModelMenu?
    public private(set) var phase: LoadPhase = .idle
    /// The model a change is running for; nil when none is.
    public private(set) var changing: ModelChoice?
    /// Why the last change did not happen.
    public private(set) var problem: String?
    /// What the last change did, in one line.
    public private(set) var outcome: String?

    private let service: any OmniService
    private let sink: ErrorSink

    public init(service: any OmniService, sink: ErrorSink) {
        self.service = service
        self.sink = sink
    }

    /// The agent's default as it reports it; nil when it names none or the menu is off.
    public var current: ModelChoice? { menu?.hermesDefault }

    /// The server offers the menu and can change the default.
    public var canChange: Bool { menu?.enabled == true && menu?.defaultEditable == true }

    /// The models to list. A server without a menu lists none. "Auto" (provider `auto`) chooses a model
    /// per message in ONE conversation; it can never be the agent's default, so it is not listed here.
    public var models: [ModelMenuEntry] { menu?.enabled == true ? (menu?.models ?? []).filter { $0.provider != "auto" } : [] }

    /// May this row be tapped now?
    public func canChoose(_ entry: ModelMenuEntry) -> Bool {
        canChange && changing == nil && entry.available && entry.choice != current
    }

    public func refresh() async {
        if menu == nil { phase = .loading }
        do {
            menu = try await service.models()
            phase = .loaded
        } catch {
            // A list already on screen stays; only a first read shows the failure in its place.
            if let message = sink.describe(error, reading: true), menu == nil { phase = .failed(message) }
        }
    }

    /// Make `entry` the agent's default everywhere. Not retried: the person taps again.
    public func choose(_ entry: ModelMenuEntry) async {
        guard canChoose(entry) else { return }
        changing = entry.choice
        problem = nil
        outcome = nil
        defer { changing = nil }
        do {
            let change = try await service.setDefaultModel(entry.choice)
            menu = ModelMenu(enabled: true, models: change.models, hermesDefault: change.hermesDefault,
                             hermesDefaultVision: change.models.first(where: { $0.choice == change.hermesDefault })?.vision,
                             defaultEditable: true)
            outcome = change.changed
                ? "Omni now uses \(change.hermesDefault.model) by default, everywhere."
                : "\(change.hermesDefault.model) already was the default."
        } catch {
            problem = Self.message(for: error) ?? sink.describe(error)
            // Show what the agent says its default is now, whatever happened.
            if let fresh = try? await service.models() { menu = fresh }
        }
    }

    /// Why the default is shown but cannot be changed; nil while it can be (or nothing is loaded).
    public var readOnlyNote: String? {
        guard let menu, menu.enabled, !menu.defaultEditable else { return nil }
        return Self.readOnlyText(menu.defaultReadOnlyReason)
    }

    static func readOnlyText(_ reason: String?) -> String {
        switch reason {
        case "hermes_unreachable":
            return "The agent can’t be reached right now, so its default model can’t be changed."
        default:
            // `hermes_route_missing`, and a server that gives no reason.
            return "The agent on this server can’t change its default model yet. It needs the updated Omni plugin and a restart of the agent."
        }
    }

    /// This route's own failures, in plain words; nil = the general wording applies.
    static func message(for error: any Error) -> String? {
        guard let e = error as? PrismError else { return nil }
        switch e.serverCode {
        case "hermes_refused", "hermes_failed", "default_model_not_applied":
            let why: String
            if case .conflict(let f) = e, let detail = f.detail, !detail.isEmpty { why = " " + detail } else { why = "" }
            return "The default model was not changed." + why
        case "default_model_busy":
            return "Another change of the default model is still running. Try again in a moment."
        case "default_model_off":
            return readOnlyText(nil)
        case "model_not_allowed":
            return "That model is no longer on the server’s list."
        case "default_model_inconsistent":
            return "The change failed part-way and the previous default could not be put back. Check the agent’s model settings on the server."
        default:
            return nil
        }
    }
}
