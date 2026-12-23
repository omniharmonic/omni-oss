import XCTest
import OmniClient
@testable import OmniCore

/// Render fake: every passage blocks on a manually released gate. No sleeps.
actor RenderFake {
    private(set) var started: [String] = []
    private(set) var cancelled: [String] = []
    private var gates: [String: CheckedContinuation<ReplySpeechRendering, Error>] = [:]
    private var startWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var cancelWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private let honorsCancellation: Bool
    init(honorsCancellation: Bool = true) { self.honorsCancellation = honorsCancellation }

    func render(_ passage: String) async throws -> ReplySpeechRendering {
        started.append(passage)
        startWaiters = startWaiters.filter { count, waiter in
            if started.count >= count { waiter.resume(); return false }
            return true
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { gates[passage] = $0 }
        } onCancel: {
            Task { await self.noteCancelled(passage) }
        }
    }
    private func noteCancelled(_ passage: String) {
        cancelled.append(passage)
        if honorsCancellation { gates.removeValue(forKey: passage)?.resume(throwing: CancellationError()) }
        cancelWaiters = cancelWaiters.filter { count, waiter in
            if cancelled.count >= count { waiter.resume(); return false }
            return true
        }
    }
    func release(_ passage: String) { gates.removeValue(forKey: passage)?.resume(returning: .systemVoice(passage)) }
    func fail(_ passage: String) { gates.removeValue(forKey: passage)?.resume(throwing: URLError(.badServerResponse)) }
    func waitStarted(_ count: Int) async {
        if started.count >= count { return }
        await withCheckedContinuation { startWaiters.append((count, $0)) }
    }
    func waitCancelled(_ count: Int) async {
        if cancelled.count >= count { return }
        await withCheckedContinuation { cancelWaiters.append((count, $0)) }
    }
}

@MainActor final class PlayFake {
    private(set) var played: [String] = []
    private(set) var cancelledAtEnd: [Bool] = []
    private var gate: CheckedContinuation<Void, Never>?
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private let holds: Bool
    init(holds: Bool = true) { self.holds = holds }
    func play(_ rendering: ReplySpeechRendering) async {
        if case .systemVoice(let text) = rendering { played.append(text) }
        waiters = waiters.filter { count, waiter in
            if played.count >= count { waiter.resume(); return false }
            return true
        }
        if holds { await withCheckedContinuation { gate = $0 } }
        cancelledAtEnd.append(Task.isCancelled)
    }
    func finishCurrent() { gate?.resume(); gate = nil }
    func waitPlayed(_ count: Int) async {
        if played.count >= count { return }
        await withCheckedContinuation { waiters.append((count, $0)) }
    }
}

@MainActor final class NarrationPipelineTests: XCTestCase {
    private func makePipeline(lookahead: Int = 1, render: RenderFake, player: PlayFake) -> NarrationPipeline {
        NarrationPipeline(lookahead: lookahead,
                          render: { try await render.render($0) },
                          play: { await player.play($0) },
                          fallback: { passage, _ in .systemVoice("fallback:" + passage) })
    }

    func testSecondRenderStartsWhileFirstPlays() async {
        let render = RenderFake(), player = PlayFake()
        let pipeline = makePipeline(render: render, player: player)
        pipeline.enqueue("a"); pipeline.enqueue("b")
        await render.waitStarted(1)
        await render.release("a")
        await player.waitPlayed(1)
        await render.waitStarted(2)   // b rendering while a is still playing
        let played = player.played
        XCTAssertEqual(played, ["a"])
        await render.release("b"); player.finishCurrent()
        await player.waitPlayed(2); player.finishCurrent()
        await pipeline.drain()
        XCTAssertEqual(player.played, ["a", "b"]); XCTAssertFalse(pipeline.isBusy)
    }

    func testPlaysInOrderWhenSecondRenderFinishesFirst() async {
        let render = RenderFake(), player = PlayFake(holds: false)
        let pipeline = makePipeline(render: render, player: player)
        pipeline.enqueue("a"); pipeline.enqueue("b")
        await render.waitStarted(2)
        await render.release("b")
        await Task.yield(); await Task.yield()
        XCTAssertEqual(player.played, [])
        await render.release("a")
        await pipeline.drain()
        XCTAssertEqual(player.played, ["a", "b"])
    }

    func testLookaheadBound() async {
        let render = RenderFake(), player = PlayFake()
        let pipeline = makePipeline(lookahead: 1, render: render, player: player)
        pipeline.enqueue("a"); pipeline.enqueue("b"); pipeline.enqueue("c")
        await render.waitStarted(2)
        await render.release("a"); await render.release("b")
        await player.waitPlayed(1)
        for _ in 0..<5 { await Task.yield() }
        let startedWhilePlayingFirst = await render.started
        XCTAssertEqual(startedWhilePlayingFirst, ["a", "b"])
        player.finishCurrent()
        await render.waitStarted(3)   // c starts only after a finished playing
        await render.release("c")
        await player.waitPlayed(2); player.finishCurrent()
        await player.waitPlayed(3); player.finishCurrent()
        await pipeline.drain()
        XCTAssertEqual(player.played, ["a", "b", "c"])
    }

    func testEntryRenderOverrideAndShouldPlaySkip() async {
        let render = RenderFake(), player = PlayFake(holds: false)
        let pipeline = makePipeline(render: render, player: player)
        var allowCue = true
        pipeline.enqueue("cached", render: { .systemVoice("cached:" + $0) })
        pipeline.enqueue("cue", render: { .systemVoice($0) }, shouldPlay: { allowCue })
        pipeline.enqueue("a")
        allowCue = false   // checked just before the cue would play
        await render.waitStarted(1)
        await render.release("a")
        await pipeline.drain()
        XCTAssertEqual(player.played, ["cached:cached", "a"])
        let started = await render.started
        XCTAssertEqual(started, ["a"], "Entries with their own render never reach the shared renderer")
    }

    func testQueuedSentencesPackUpToProviderLimit() async {
        let render = RenderFake(), player = PlayFake()
        let pipeline = makePipeline(render: render, player: player)
        pipeline.enqueue("a", mergingUpTo: 9); pipeline.enqueue("b", mergingUpTo: 9)   // both start rendering
        pipeline.enqueue("ccc", mergingUpTo: 9); pipeline.enqueue("ddd", mergingUpTo: 9) // queued: merged
        pipeline.enqueue("eee", mergingUpTo: 9)                                          // would exceed 9
        await render.waitStarted(2)
        await render.release("a"); await render.release("b")
        await player.waitPlayed(1); player.finishCurrent()
        await render.waitStarted(3); await render.release("ccc ddd")
        await player.waitPlayed(2); player.finishCurrent()
        await render.waitStarted(4); await render.release("eee")
        await player.waitPlayed(3); player.finishCurrent()
        await player.waitPlayed(4); player.finishCurrent()
        await pipeline.drain()
        let started = await render.started
        XCTAssertEqual(started, ["a", "b", "ccc ddd", "eee"])
        XCTAssertEqual(player.played, ["a", "b", "ccc ddd", "eee"])
    }

    func testSkippedCueNeverFallsBack() async {
        let player = PlayFake(holds: false)
        var fallbacks: [String] = []
        let pipeline = NarrationPipeline(render: { .systemVoice($0) }, play: { await player.play($0) },
                                         fallback: { passage, _ in fallbacks.append(passage); return .systemVoice("fallback:" + passage) })
        pipeline.enqueue("cue", render: { _ in throw URLError(.badServerResponse) }, shouldPlay: { false })
        pipeline.enqueue("failed cue", render: { _ in throw URLError(.badServerResponse) }, fallbackOnFailure: false)
        pipeline.enqueue("reply")
        await pipeline.drain()
        XCTAssertEqual(fallbacks, [], "A skipped or no-fallback entry never reaches fallback")
        XCTAssertEqual(player.played, ["reply"])
    }

    func testCancelCancelsInFlightRenders() async {
        let render = RenderFake(), player = PlayFake()
        let pipeline = makePipeline(render: render, player: player)
        pipeline.enqueue("a"); pipeline.enqueue("b")
        await render.waitStarted(2)
        pipeline.cancel()
        await render.waitCancelled(2)
        let cancelled = await render.cancelled
        XCTAssertEqual(Set(cancelled), ["a", "b"])
        await pipeline.drain()
        XCTAssertEqual(player.played, []); XCTAssertFalse(pipeline.isBusy)
    }

    func testFailureFallsBackForThatPassageOnly() async {
        let render = RenderFake(), player = PlayFake(holds: false)
        let pipeline = makePipeline(render: render, player: player)
        pipeline.enqueue("a"); pipeline.enqueue("b")
        await render.waitStarted(2)
        await render.release("a"); await render.fail("b")
        await pipeline.drain()
        XCTAssertEqual(player.played, ["a", "fallback:b"])
    }

    func testDrainAfterCancelReturns() async {
        let render = RenderFake(), player = PlayFake()
        let pipeline = makePipeline(render: render, player: player)
        pipeline.enqueue("a")
        await render.waitStarted(1)
        await render.release("a")
        await player.waitPlayed(1)  // a is mid-playback and held
        let drained = expectation(description: "drain returned")
        Task { await pipeline.drain(); drained.fulfill() }
        await Task.yield()
        pipeline.cancel()
        await fulfillment(of: [drained], timeout: 5)
        player.finishCurrent()
        XCTAssertFalse(pipeline.isBusy)
    }

    func testStaleRenderAfterCancelIsNeverPlayedAndPipelineIsReusable() async {
        let render = RenderFake(honorsCancellation: false), player = PlayFake(holds: false)
        let pipeline = makePipeline(render: render, player: player)
        pipeline.enqueue("old")
        await render.waitStarted(1)
        pipeline.cancel()
        await render.waitCancelled(1)
        pipeline.enqueue("new")
        await render.waitStarted(2)
        await render.release("old")   // stale completion after cancel
        await render.release("new")
        await pipeline.drain()
        XCTAssertEqual(player.played, ["new"])
    }

    func testPlayObservesCancellation() async {
        let render = RenderFake(), player = PlayFake()
        let pipeline = makePipeline(render: render, player: player)
        pipeline.enqueue("a")
        await render.waitStarted(1); await render.release("a")
        await player.waitPlayed(1)
        pipeline.cancel()
        player.finishCurrent()
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(player.cancelledAtEnd, [true])
    }

    func testNoOverlappingPlayAfterCancelAndReenqueue() async {
        let render = RenderFake(), player = PlayFake()
        let pipeline = makePipeline(render: render, player: player)
        pipeline.enqueue("a")
        await render.waitStarted(1); await render.release("a")
        await player.waitPlayed(1)           // a is playing and has not returned
        pipeline.cancel()
        pipeline.enqueue("b")
        await render.waitStarted(2); await render.release("b")
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(player.played, ["a"]) // b must wait for a's play to return
        player.finishCurrent()
        await player.waitPlayed(2)
        player.finishCurrent()
        await pipeline.drain()
        XCTAssertEqual(player.played, ["a", "b"])
    }

    func testCancelDiscardsRenderedButUnplayedStreams() async {
        let render = RenderFake(), player = PlayFake(), recorder = CancelRecorder()
        let pipeline = makePipeline(render: render, player: player)
        let stream = recorder.stream()
        let rendered = CancelRecorder()   // counts finished renders of passage 2
        pipeline.enqueue("a")
        pipeline.enqueue("b", render: { _ in rendered.record(); return .streamedPCM(stream) })
        await render.waitStarted(1); await render.release("a")
        await player.waitPlayed(1)        // a is playing; its play is gated
        await rendered.wait(1)            // b's render has returned a stream
        pipeline.cancel()
        await recorder.wait(1)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(recorder.count, 1, "An unplayed stream is cancelled exactly once")
        player.finishCurrent()
        await pipeline.drain()
        XCTAssertEqual(player.played, ["a"])
    }

    func testSkippedStreamIsDiscarded() async {
        let render = RenderFake(), player = PlayFake(holds: false), recorder = CancelRecorder()
        let pipeline = makePipeline(render: render, player: player)
        let stream = recorder.stream()
        pipeline.enqueue("cue", render: { _ in .streamedPCM(stream) }, shouldPlay: { false })
        pipeline.enqueue("a")
        await render.waitStarted(1); await render.release("a")
        await pipeline.drain()
        await recorder.wait(1)
        XCTAssertEqual(recorder.count, 1)
        XCTAssertEqual(player.played, ["a"])
    }
}
