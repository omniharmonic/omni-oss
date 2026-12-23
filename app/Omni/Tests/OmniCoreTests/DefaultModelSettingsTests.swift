import OmniClient
import PrismTransport
import XCTest
@testable import OmniCore

/// Settings → Default Model: the agent's default model, everywhere.
@MainActor
final class DefaultModelSettingsTests: XCTestCase {
    private let service = FakeService()
    private let codex = ModelChoice(provider: "openai-codex", model: "gpt-5.6-sol")
    private let claude = ModelChoice(provider: "anthropic", model: "claude-opus-5-5")

    private func make() -> DefaultModelSettings { DefaultModelSettings(service: service, sink: ErrorSink {}) }
    private func entries(default current: ModelChoice) -> [ModelMenuEntry] {
        [
            ModelMenuEntry(provider: "openai-codex", providerName: "OpenAI Codex", model: "gpt-5.6-sol", available: true, isHermesDefault: current == codex),
            ModelMenuEntry(provider: "anthropic", providerName: "Anthropic", model: "claude-opus-5-5", available: true, isHermesDefault: current == claude),
            ModelMenuEntry(provider: "lmstudio", providerName: "LM Studio", model: "qwen3-14b", available: false, isHermesDefault: false, reason: "provider_not_signed_in"),
        ]
    }
    private func menu(default current: ModelChoice, editable: Bool = true) -> ModelMenu {
        ModelMenu(enabled: true, models: entries(default: current), hermesDefault: current, defaultEditable: editable,
                  defaultReadOnlyReason: editable ? nil : "hermes_route_missing")
    }

    func testItShowsTheDefaultTheAgentReports() async {
        service.menu = .success(menu(default: codex))
        let model = make()
        XCTAssertNil(model.current)
        await model.refresh()
        XCTAssertEqual(model.phase, .loaded)
        XCTAssertEqual(model.current, codex)
        XCTAssertTrue(model.canChange)
        XCTAssertEqual(model.models.count, 3)
        // The current default and an unreachable model cannot be tapped; another reachable one can.
        XCTAssertEqual(model.models.map(model.canChoose), [false, true, false])
    }

    func testAutoIsNeverOfferedAsTheDefault() async {
        let auto = ModelMenuEntry(provider: "auto", providerName: "Picks local or frontier per message", model: "Auto", available: true, isHermesDefault: false)
        service.menu = .success(ModelMenu(enabled: true, models: [auto] + entries(default: codex), hermesDefault: codex, defaultEditable: true))
        let model = make()
        await model.refresh()
        XCTAssertEqual(model.models.map(\.provider), ["openai-codex", "anthropic", "lmstudio"])
    }

    func testChangingTheDefaultShowsWhatTheServerAnswered() async {
        service.menu = .success(menu(default: codex))
        service.defaultAnswer = .success(DefaultModelChange(changed: true, hermesDefault: claude, models: entries(default: claude)))
        let model = make()
        await model.refresh()
        await model.choose(model.models[1])
        XCTAssertEqual(service.defaultCalls, [claude])
        XCTAssertEqual(model.current, claude)
        XCTAssertEqual(model.outcome, "Omni now uses claude-opus-5-5 by default, everywhere.")
        XCTAssertNil(model.problem)
        XCTAssertNil(model.changing)
        XCTAssertEqual(model.models.map(\.isHermesDefault), [false, true, false])
    }

    func testAFailedChangeKeepsTheOldDefaultAndSaysWhy() async {
        service.menu = .success(menu(default: codex))
        service.defaultAnswer = .failure(PrismError.conflict(ServerFailure(status: 409, code: "hermes_refused", detail: "Hermes refused: Model 'claude-opus-5-5' is not available on anthropic.", body: Data())))
        let model = make()
        await model.refresh()
        await model.choose(model.models[1])
        XCTAssertEqual(model.current, codex, "the default shown is the one the agent still reports")
        XCTAssertEqual(model.problem, "The default model was not changed. Hermes refused: Model 'claude-opus-5-5' is not available on anthropic.")
        XCTAssertNil(model.outcome)
        XCTAssertNil(model.changing)
    }

    func testAfterAFailureTheListIsReadAgainFromTheServer() async {
        service.menu = .success(menu(default: codex))
        let model = make()
        await model.refresh()
        // The change failed part-way: the agent now reports something else. The screen shows that.
        let odd = ModelChoice(provider: "anthropic", model: "gpt-5.6-sol")
        service.menu = .success(ModelMenu(enabled: true, models: entries(default: odd), hermesDefault: odd, defaultEditable: true))
        service.defaultAnswer = .failure(PrismError.outcomeUnknown(OutcomeUnknown(status: 500, code: "default_model_inconsistent", reason: "server error")))
        await model.choose(model.models[1])
        XCTAssertEqual(model.current, odd)
        XCTAssertEqual(model.problem, "The change failed part-way and the previous default could not be put back. Check the agent’s model settings on the server.")
    }

    func testNothingIsSentForTheCurrentDefaultAnUnreachableModelOrAReadOnlyServer() async {
        service.menu = .success(menu(default: codex))
        let model = make()
        await model.refresh()
        await model.choose(model.models[0])
        await model.choose(model.models[2])
        XCTAssertEqual(service.defaultCalls, [])
        XCTAssertNil(model.readOnlyNote)
        service.menu = .success(menu(default: codex, editable: false))
        await model.refresh()
        XCTAssertFalse(model.canChange)
        XCTAssertEqual(model.readOnlyNote, "The agent on this server can’t change its default model yet. It needs the updated Omni plugin and a restart of the agent.")
        service.menu = .success(ModelMenu(enabled: true, models: entries(default: codex), hermesDefault: codex, defaultEditable: false, defaultReadOnlyReason: "hermes_unreachable"))
        await model.refresh()
        XCTAssertEqual(model.readOnlyNote, "The agent can’t be reached right now, so its default model can’t be changed.")
        service.menu = .success(menu(default: codex, editable: false))
        await model.refresh()
        await model.choose(model.models[1])
        XCTAssertEqual(service.defaultCalls, [])
    }

    func testAServerWithoutAMenuListsNothingAndAFailedFirstReadSaysSo() async {
        let model = make()
        await model.refresh()
        XCTAssertTrue(model.models.isEmpty)
        XCTAssertFalse(model.canChange)
        service.menu = .failure(PrismError.unreachable("offline"))
        let fresh = make()
        await fresh.refresh()
        XCTAssertNotNil(fresh.phase.failure)
        // A later failed read keeps what is on screen.
        service.menu = .success(menu(default: codex))
        await fresh.refresh()
        service.menu = .failure(PrismError.unreachable("offline"))
        await fresh.refresh()
        XCTAssertEqual(fresh.current, codex)
        XCTAssertEqual(fresh.phase, .loaded)
    }

    func testEachRefusalHasItsOwnWords() {
        func conflict(_ code: String) -> PrismError { .conflict(ServerFailure(status: 409, code: code, detail: nil, body: Data())) }
        XCTAssertEqual(DefaultModelSettings.message(for: conflict("default_model_not_applied")), "The default model was not changed.")
        XCTAssertEqual(DefaultModelSettings.message(for: conflict("default_model_busy")), "Another change of the default model is still running. Try again in a moment.")
        XCTAssertEqual(DefaultModelSettings.message(for: conflict("hermes_failed")), "The default model was not changed.")
        XCTAssertEqual(DefaultModelSettings.message(for: conflict("default_model_off")), "The agent on this server can’t change its default model yet. It needs the updated Omni plugin and a restart of the agent.")
        XCTAssertNil(DefaultModelSettings.message(for: conflict("model_unavailable")), "the general wording covers it")
        XCTAssertNil(DefaultModelSettings.message(for: PrismError.unreachable("offline")))
    }
}
