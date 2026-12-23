import Foundation
import OmniClient
@testable import OmniCore
import PrismTransport
import XCTest

/// Unsent words survive leaving a conversation and quitting the app — and nothing else does.
@MainActor
final class DraftStoreTests: XCTestCase {
    private let server = "https://prism.example.com"
    private var folder: URL!
    private var file: URL { folder.appendingPathComponent("drafts.json") }

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("omni-drafts-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func store(_ server: String? = nil, delay: Duration = .seconds(60)) -> DraftStore {
        let store = DraftStore(file: file, delay: delay)
        store.bind(to: server ?? self.server)
        return store
    }

    func testDraftsComeBackAfterARelaunchEachInItsOwnThread() throws {
        let first = store()
        first.set("half a thought", for: "t1")
        first.set("another", for: "t2")
        first.set("a new chat", for: DraftStore.newChat)
        first.flush()

        let second = store()
        XCTAssertEqual(second.text(for: "t1"), "half a thought")
        XCTAssertEqual(second.text(for: "t2"), "another")
        XCTAssertEqual(second.text(for: DraftStore.newChat), "a new chat")
        XCTAssertEqual(second.text(for: "t3"), "")
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600, "only this user can read unsent words")
    }

    func testTypingIsWrittenAfterAPauseWithoutAFlush() async {
        let first = store(delay: .milliseconds(5))
        first.set("typed", for: "t1")
        await eventually("written") { FileManager.default.fileExists(atPath: self.file.path) }
        XCTAssertEqual(store().text(for: "t1"), "typed")
    }

    func testAnEmptyBoxLeavesNoFileBehind() {
        let first = store()
        first.set("typed", for: "t1")
        first.flush()
        first.set("  \n", for: "t1")
        first.flush()
        XCTAssertEqual(first.text(for: "t1"), "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testAnotherServerNeverSeesTheDrafts() {
        let first = store()
        first.set("for the first server", for: "t1")
        first.flush()
        XCTAssertEqual(store("https://other.example.com").text(for: "t1"), "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testADamagedFileIsAnEmptyStore() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: file)
        XCTAssertEqual(store().text(for: "t1"), "")
    }

    // MARK: In a conversation

    private func thread(_ service: FakeService, _ drafts: DraftStore) -> ThreadModel {
        let sink = ErrorSink {}
        return ThreadModel(threadID: "t1", service: service, approvals: ApprovalCenter(service: service, sink: sink), sink: sink, sleep: noSleep, drafts: drafts)
    }

    func testAThreadOpensWithItsDraftAndASentOneIsForgotten() async {
        let drafts = store()
        let service = FakeService()
        service.starts(.success(.replayed(turnId: "turn1", status: "done")))
        service.details(.success(Fixture.detail(lastSeq: 1, messages: [])))
        thread(service, drafts).draft = "unsent"

        let model = thread(service, drafts)
        XCTAssertEqual(model.draft, "unsent")
        await model.send()
        XCTAssertEqual(service.startTexts, ["unsent"])
        XCTAssertEqual(drafts.text(for: "t1"), "")
    }

    func testAMessageThatNeverLeftIsKeptButOneThatMayHaveArrivedIsNot() async {
        let drafts = store()
        let service = FakeService()
        service.starts(.failure(PrismError.unreachable("offline")))
        let model = thread(service, drafts)
        model.draft = "send the spec"
        await model.send()
        XCTAssertEqual(drafts.text(for: "t1"), "send the spec", "it definitely was not sent: quitting now must not lose it")
        model.draft = "and this"
        XCTAssertEqual(drafts.text(for: "t1"), "send the spec\nand this")
        model.discardPending()
        XCTAssertEqual(model.draft, "send the spec\nand this")
        XCTAssertEqual(drafts.text(for: "t1"), "send the spec\nand this")

        // Unclear, then offline: the first attempt may have arrived, so it is never offered again.
        let unclear = FakeService()
        unclear.starts(.failure(Fixture.unknownOutcome), .failure(PrismError.unreachable("offline")))
        let other = store("https://second.example.com")
        let second = thread(unclear, other)
        second.draft = "pay the invoice"
        await second.send()
        XCTAssertEqual(other.text(for: "t1"), "")
        await second.retrySend()
        XCTAssertEqual(other.text(for: "t1"), "")
    }

    // MARK: In the app

    private func app(_ drafts: DraftStore, _ service: FakeService) -> AppModel {
        service.lists(.success(Fixture.list([])))
        service.pending(.success([]))
        return AppModel(settings: FakeSettings(server), probe: FakeProbe(.ready), deviceLabel: "Test", sleep: noSleep, drafts: drafts) { _, _ in
            ServerEnvironment(service: service, auth: FakeAuth(hasToken: true))
        }
    }

    func testARememberedServerIsLookedForFromTheFirstFrame() {
        XCTAssertEqual(app(DraftStore(), FakeService()).phase, .connecting, "no flash of the first-run screen")
    }

    func testNewChatKeepsItsDraftAndSigningOutForgetsEverything() async {
        let first = app(DraftStore(file: file, delay: .seconds(60)), FakeService())
        await first.start()
        first.session?.newChatDraft = "plan the week"
        first.session?.threadModel(for: "t1").draft = "unsent"
        first.saveDrafts()

        let second = app(DraftStore(file: file, delay: .seconds(60)), FakeService())
        await second.start()
        XCTAssertEqual(second.session?.newChatDraft, "plan the week")
        XCTAssertEqual(second.session?.threadModel(for: "t1").draft, "unsent")
        await second.signOut()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}
