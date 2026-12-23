import Foundation
import OmniClient
@testable import OmniCore
import PrismTransport
import XCTest

/// Choosing the model a NEW chat starts on (the chip in the New Chat box).
@MainActor
final class NewChatModelTests: XCTestCase {
    private let service = FakeService()
    private let claude = ModelChoice(provider: "anthropic", model: "claude-opus-5-5")
    private let qwen = ModelChoice(provider: "lmstudio", model: "qwen3-14b")
    private let offline = ModelChoice(provider: "ollama", model: "llama4")

    private func menu(defaultVision: Bool? = true) -> ModelMenu {
        ModelMenu(enabled: true, models: [
            ModelMenuEntry(provider: "openai-codex", providerName: "OpenAI Codex", model: "gpt-6.2-sol", available: true, isHermesDefault: true, vision: true),
            ModelMenuEntry(provider: "anthropic", providerName: "Anthropic", model: "claude-opus-5-5", available: true, isHermesDefault: false, vision: true),
            ModelMenuEntry(provider: "lmstudio", providerName: "LM Studio", model: "qwen3-14b", available: true, isHermesDefault: false, vision: false),
            ModelMenuEntry(provider: "ollama", providerName: "Ollama", model: "llama4", available: false, isHermesDefault: false, reason: "provider_not_signed_in", vision: false),
        ], hermesDefault: ModelChoice(provider: "openai-codex", model: "gpt-6.2-sol"), hermesDefaultVision: defaultVision)
    }

    func testEveryNewChatBeginsOnDefaultAndTheChipNamesTheChoice() async {
        let picker = NewChatModel(service: service)
        XCTAssertFalse(picker.offersModelChoice, "no chip until the server's list is read")
        service.menu = .success(menu())
        await picker.load()
        XCTAssertTrue(picker.offersModelChoice)
        XCTAssertNil(picker.choice)
        XCTAssertEqual(picker.chipName, "Default (gpt-6.2-sol)")
        picker.choose(claude)
        XCTAssertEqual(picker.choice, claude)
        XCTAssertEqual(picker.chipName, "claude-opus-5-5")
        XCTAssertEqual(picker.label, "claude-opus-5-5 · Anthropic")
        picker.choose(offline)
        XCTAssertEqual(picker.choice, claude, "a model the agent cannot reach cannot be chosen")
        picker.choose(ModelChoice(provider: "x", model: "not-on-the-list"))
        XCTAssertEqual(picker.choice, claude)
        picker.choose(nil)
        XCTAssertNil(picker.choice)
        picker.choose(claude)
        picker.reset()
        XCTAssertNil(picker.choice, "the next chat begins on Default: a choice is not remembered")
        XCTAssertEqual(service.modelCalls, [], "nothing is sent to the server when a model is picked here")
    }

    func testThePictureCheckFollowsTheChip() async {
        service.menu = .success(menu())
        let picker = NewChatModel(service: service)
        await picker.load()
        XCTAssertNil(picker.imageBlock)
        picker.choose(qwen)
        XCTAssertEqual(picker.imageBlock, "qwen3-14b can’t read pictures. Choose another model to attach one.")
        picker.choose(claude)
        XCTAssertNil(picker.imageBlock)
        // A text-only default: blocked on Default, open on a model that sees.
        service.menu = .success(menu(defaultVision: false))
        await picker.load()
        XCTAssertNil(picker.imageBlock, "the chosen model reads pictures, whatever the default does")
        picker.choose(nil)
        XCTAssertEqual(picker.imageBlock, "The default model can’t read pictures. Choose another model to attach one.")
        // An older server says nothing about the default: nothing is blocked.
        service.menu = .success(menu(defaultVision: nil))
        await picker.load()
        XCTAssertNil(picker.imageBlock)
        // No list at all, text-only default: there is no other model to point to.
        service.menu = .success(ModelMenu(enabled: false, models: [], hermesDefault: nil, hermesDefaultVision: false))
        await picker.load()
        XCTAssertEqual(picker.imageBlock, "The default model can’t read pictures. Start the chat with words or a file.")
    }

    func testAChoiceTheServerStopsOfferingGoesBackToDefaultAndAFailedReadKeepsTheList() async {
        service.menu = .success(menu())
        let picker = NewChatModel(service: service)
        await picker.load()
        picker.choose(claude)
        service.menu = .failure(PrismError.unreachable("offline"))
        await picker.load()
        XCTAssertTrue(picker.offersModelChoice)
        XCTAssertEqual(picker.choice, claude)
        service.menu = .success(ModelMenu(enabled: true, models: [
            ModelMenuEntry(provider: "anthropic", providerName: "Anthropic", model: "claude-opus-5-5", available: false, isHermesDefault: false, reason: "provider_not_signed_in", vision: true),
        ], hermesDefault: nil))
        await picker.load()
        XCTAssertNil(picker.choice, "never sent once it cannot be chosen")
    }

    func testTheChosenModelRidesOnTheCreateRequestAndDefaultSendsNone() async throws {
        let sink = ErrorSink {}
        let list = ThreadListModel(service: service, sink: sink)
        service.created(.success(Fixture.decode(["thread": Fixture.threadJSON("t9"), "turnId": "turn1"])))
        _ = await list.create(prompt: "plan the week", model: claude)
        _ = await list.create(prompt: "plan the week")
        let sent = service.createdRequests
        XCTAssertEqual(sent.map(\.modelProvider), ["anthropic", nil])
        XCTAssertEqual(sent.map(\.model), ["claude-opus-5-5", nil])
        let plain = try JSONSerialization.jsonObject(with: PrismJSON.encoder().encode(sent[1])) as! [String: Any]
        XCTAssertNil(plain["model"])
        XCTAssertNil(plain["modelProvider"], "a chat on the default sends exactly what it always did")
        let chosen = try JSONSerialization.jsonObject(with: PrismJSON.encoder().encode(sent[0])) as! [String: Any]
        XCTAssertEqual(chosen["modelProvider"] as? String, "anthropic")
        XCTAssertEqual(chosen["model"] as? String, "claude-opus-5-5")
    }
}
