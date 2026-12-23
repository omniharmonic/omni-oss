import Foundation

/// Renders narration passages ahead of playback. Passages render in enqueue
/// order with at most `1 + lookahead` renders in flight or finished-but-unplayed
/// (the passage currently playing counts). Playback is strictly in order.
/// `cancel()` cancels every render task, so a provider's cancellation handler
/// (for example the server DELETE) runs, and an epoch guard ensures a render
/// that completes after a cancel is never played.
///
/// `play` contract: `play` runs inside the pipeline's play task, which
/// `cancel()` cancels; implementations must stop audio and return promptly when
/// cancelled. A new loop never starts playing until the cancelled play has
/// returned, so two `play` calls never overlap. Renders may start immediately.
///
/// An entry may carry its own `render` (for example cached audio) and a
/// `shouldPlay` check that runs immediately before it would play; when it
/// returns false the entry is skipped (its turn in the order is kept) and its
/// render failure, if any, never reaches `fallback`. An entry enqueued with
/// `fallbackOnFailure: false` is skipped when its render fails. Plain passages
/// enqueued with `mergingUpTo:` join the last queued passage that has not
/// started rendering, while the joined text stays within the limit.
@MainActor public final class NarrationPipeline {
    public typealias Render = @Sendable (String) async throws -> ReplySpeechRendering
    private struct Item {
        let passage: String
        let render: Render?
        let shouldPlay: (@MainActor () -> Bool)?
        let fallbackOnFailure: Bool
        let mergeLimit: Int?
    }
    private struct Entry {
        let passage: String
        let task: Task<ReplySpeechRendering, Error>
        let shouldPlay: (@MainActor () -> Bool)?
        let fallbackOnFailure: Bool
    }
    private let lookahead: Int
    private let render: @Sendable (String) async throws -> ReplySpeechRendering
    private let play: @MainActor (String, ReplySpeechRendering) async -> Void
    private let fallback: @MainActor (String, Error) -> ReplySpeechRendering

    private var epoch = 0
    private var pending: [Item] = []
    private var entries: [Entry] = []
    private var playLoop: Task<Void, Never>?
    private var currentPlay: Task<Void, Never>?
    private var lingeringPlay: Task<Void, Never>?   // cancelled play that may not have returned yet
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []

    public var isBusy: Bool { playLoop != nil || !entries.isEmpty || !pending.isEmpty }

    public convenience init(lookahead: Int = 1,
                            render: @escaping Render,
                            play: @escaping @MainActor (ReplySpeechRendering) async -> Void,
                            fallback: @escaping @MainActor (String, Error) -> ReplySpeechRendering) {
        self.init(lookahead: lookahead, render: render, playPassage: { _, rendering in await play(rendering) }, fallback: fallback)
    }

    /// `playPassage` also receives the passage text, for a local fallback when
    /// encoded audio cannot start.
    public init(lookahead: Int = 1,
                render: @escaping Render,
                playPassage: @escaping @MainActor (String, ReplySpeechRendering) async -> Void,
                fallback: @escaping @MainActor (String, Error) -> ReplySpeechRendering) {
        self.lookahead = max(0, lookahead)
        self.render = render; self.play = playPassage; self.fallback = fallback
    }

    public func enqueue(_ passage: String, render: Render? = nil, shouldPlay: (@MainActor () -> Bool)? = nil, fallbackOnFailure: Bool = true) {
        append(Item(passage: passage, render: render, shouldPlay: shouldPlay, fallbackOnFailure: fallbackOnFailure, mergeLimit: nil))
    }

    /// Packs short streamed sentences: joins `passage` to the last queued plain
    /// passage that has not started rendering when the result fits in `limit`.
    public func enqueue(_ passage: String, mergingUpTo limit: Int) {
        if let last = pending.last, let lastLimit = last.mergeLimit,
           last.passage.utf16.count + 1 + passage.utf16.count <= min(limit, lastLimit) {
            pending[pending.count - 1] = Item(passage: last.passage + " " + passage, render: nil, shouldPlay: nil, fallbackOnFailure: true, mergeLimit: lastLimit)
            return
        }
        append(Item(passage: passage, render: nil, shouldPlay: nil, fallbackOnFailure: true, mergeLimit: limit))
    }

    private func append(_ item: Item) {
        pending.append(item)
        startRenders()
        if playLoop == nil { startPlayLoop() }
    }

    public func cancel() {
        epoch += 1
        entries.forEach { entry in
            entry.task.cancel()
            // A render that already finished may hold a live stream nobody will play.
            Task { (try? await entry.task.value)?.discard() }
        }
        entries = []; pending = []
        playLoop?.cancel(); playLoop = nil
        if let play = currentPlay { play.cancel(); lingeringPlay = play; currentPlay = nil }
        resumeDrainWaiters()
    }

    public func drain() async {
        guard isBusy else { return }
        await withCheckedContinuation { drainWaiters.append($0) }
    }

    private func startRenders() {
        while !pending.isEmpty, entries.count < 1 + lookahead {
            let item = pending.removeFirst()
            let render = item.render ?? self.render
            let passage = item.passage
            entries.append(Entry(passage: passage, task: Task { try await render(passage) }, shouldPlay: item.shouldPlay, fallbackOnFailure: item.fallbackOnFailure))
        }
    }

    private func startPlayLoop() {
        let mine = epoch
        playLoop = Task { [weak self] in
            while let self, self.epoch == mine, let head = self.entries.first {
                let result: Result<ReplySpeechRendering, Error>
                do { result = .success(try await head.task.value) } catch { result = .failure(error) }
                guard self.epoch == mine, !Task.isCancelled else { return }
                await self.lingeringPlay?.value
                guard self.epoch == mine, !Task.isCancelled else { return }
                self.lingeringPlay = nil
                // Skip before fallback: a skipped entry never triggers fallback.
                let skip: Bool
                if let shouldPlay = head.shouldPlay, !shouldPlay() { skip = true }
                else if case .failure = result, !head.fallbackOnFailure { skip = true }
                else { skip = false }
                if skip {
                    if case .success(let rendering) = result { rendering.discard() }
                    self.entries.removeFirst()
                    self.startRenders()
                    continue
                }
                let rendering: ReplySpeechRendering
                switch result {
                case .success(let value): rendering = value
                case .failure(let error): rendering = self.fallback(head.passage, error)
                }
                let play = self.play
                let passage = head.passage
                let playTask = Task { @MainActor in await play(passage, rendering) }
                self.currentPlay = playTask
                await playTask.value
                guard self.epoch == mine, !Task.isCancelled else { return }
                self.currentPlay = nil
                self.entries.removeFirst()
                self.startRenders()
            }
            guard let self, self.epoch == mine else { return }
            self.playLoop = nil
            self.resumeDrainWaiters()
        }
    }

    private func resumeDrainWaiters() {
        let waiters = drainWaiters; drainWaiters = []
        waiters.forEach { $0.resume() }
    }
}
