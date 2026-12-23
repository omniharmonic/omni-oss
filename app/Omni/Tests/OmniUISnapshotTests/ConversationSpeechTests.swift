import XCTest
import os
import AVFoundation
import OmniCore
import OmniClient
import OmniVoiceKit
import PrismTransport
@testable import OmniUI

@MainActor final class ConversationSpeechTests: XCTestCase {
    func testTheReplyLanguageComesFromTheLocaleNotTheSpeechService() {
        XCTAssertEqual(ConversationSpeech.deviceLanguage(preferred: "en-US", region: "DE"), "en-US")
        XCTAssertEqual(ConversationSpeech.deviceLanguage(preferred: "fr", region: "CA"), "fr-CA")
        XCTAssertEqual(ConversationSpeech.deviceLanguage(preferred: "pt-BR", region: nil), "pt-BR")
        XCTAssertEqual(ConversationSpeech.deviceLanguage(preferred: nil, region: "US"), "en-US")
    }

    func testPlaybackFailureCategoriesNeverInspectPrivateErrorDetails() {
        XCTAssertEqual(SpeechPlaybackDiagnostic.event(for: SpeechPlaybackFailure.routeLost), .playbackRouteLost)
        XCTAssertEqual(SpeechPlaybackDiagnostic.event(for: SpeechPlaybackFailure.engineInactive), .playbackEngineInactive)
        XCTAssertEqual(SpeechPlaybackDiagnostic.event(for: SpeechPlaybackFailure.engineInactiveAfterReconnect), .playbackEngineInactiveAfterReconnect)
        XCTAssertEqual(SpeechPlaybackDiagnostic.event(for: SpeechPlaybackFailure.engineInactiveWhileQueued), .playbackEngineInactiveWhileQueued)
        XCTAssertEqual(SpeechPlaybackDiagnostic.event(for: SpeechPlaybackFailure.captureMissing), .playbackCaptureMissing)
        XCTAssertEqual(SpeechPlaybackDiagnostic.event(for: SpeechPlaybackFailure.bufferBudget), .playbackBufferBudget)
        XCTAssertEqual(SpeechPlaybackDiagnostic.event(for: NSError(domain: "private fixture", code: 99, userInfo: [NSLocalizedDescriptionKey: "private text"])), .playbackOtherFailure)
    }
    func testDecodedEOFDoesNotReachPlaybackQueue() throws {
        var total: Int64 = 0
        var queued: [UInt32] = []
        for frames: UInt32 in [4096, 128, 0, 4096] {
            guard try EncodedSpeechRead.read(total: &total, maximum: 4800, decode: { frames }) else { break }
            queued.append(frames)
        }
        XCTAssertEqual(queued, [4096, 128])
        XCTAssertEqual(total, 4224)
        enum Malformed: Error { case fixture }
        XCTAssertThrowsError(try EncodedSpeechRead.read(total: &total, maximum: 4800) { throw Malformed.fixture }) { XCTAssertTrue($0 is Malformed) }
        XCTAssertEqual(total, 4224)
        var empty: Int64 = 0
        XCTAssertThrowsError(try EncodedSpeechRead.continueReading(0, total: &empty, maximum: 4800))
        XCTAssertThrowsError(try EncodedSpeechRead.continueReading(4096, total: &total, maximum: 4800))
    }
    private func temporaryEncodedFixture() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("encoded-cleanup-\(UUID().uuidString).mp3")
        try Data([1, 2, 3]).write(to: url)
        return url
    }
    func testTemporaryEncodedFileRemovedAfterEOFAndMalformedDecode() async throws {
        let normal = try temporaryEncodedFixture()
        try await EncodedSpeechRead.withTemporaryFile(normal) {
            var total: Int64 = 0
            XCTAssertTrue(try EncodedSpeechRead.read(total: &total, maximum: 4096) { 128 })
            XCTAssertFalse(try EncodedSpeechRead.read(total: &total, maximum: 4096) { 0 })
            XCTAssertTrue(FileManager.default.fileExists(atPath: normal.path))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: normal.path))
        let malformed = try temporaryEncodedFixture()
        enum DecodeError: Error { case malformed }
        do {
            try await EncodedSpeechRead.withTemporaryFile(malformed) {
                var total: Int64 = 0
                _ = try EncodedSpeechRead.read(total: &total, maximum: 4096) { throw DecodeError.malformed }
            }
            XCTFail("Malformed decode must fail")
        } catch { XCTAssertTrue(error is DecodeError) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: malformed.path))
    }
    func testTemporaryEncodedFileRemovedWhenCancelledBeforeRead() async throws {
        let url = try temporaryEncodedFixture()
        var reads = 0
        let task = Task { @MainActor in
            try await EncodedSpeechRead.withTemporaryFile(url) {
                try Task.checkCancellation()
                reads += 1
            }
        }
        task.cancel()
        do { try await task.value; XCTFail("Expected cancellation") } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(reads, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
    func testTemporaryEncodedFileRemovedWhenCancelledDuringHardwareBackpressure() async throws {
        let url = try temporaryEncodedFixture()
        let queue = SpeechPlaybackQueue(maximumSeconds: 1)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000))
        buffer.frameLength = 16000
        try await queue.schedule(buffer) { _, _ in } // hardware has not drained
        let waiting = expectation(description: "decoder reaches backpressure")
        let task = Task { @MainActor in
            try await EncodedSpeechRead.withTemporaryFile(url) {
                waiting.fulfill()
                try await queue.schedule(buffer) { _, _ in XCTFail("Full hardware queue must not schedule") }
            }
        }
        await fulfillment(of: [waiting], timeout: 1)
        task.cancel()
        do { try await task.value; XCTFail("Expected cancellation") } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        queue.cancel()
    }
    final class Output: ConversationSpeechOutput {
        var texts: [String] = []
        var identifiers: [String?] = []
        var rates: [Float] = []
        var completions: [@MainActor () -> Void] = []
        var audio: [Data] = []
        /// Everything started, in order: "remote:<text>" for encoded audio, "apple:<text>" for system speech.
        var heard: [String] = []
        var failAudio = false
        /// The played position and passage length the device reads; tests set them by hand.
        var playedSeconds: Double?
        var passageDuration: Double?
        var positionResets = 0
        func resetPlaybackPosition() { positionResets += 1 }
        func playAudio(_ data: Data, completion: @escaping @MainActor () -> Void) throws {
            if failAudio { throw NSError(domain: "fixture", code: 1) }
            audio.append(data); completions.append(completion); heard.append("remote:" + String(decoding: data, as: UTF8.self))
        }
        /// Streams handed to `playStream`, in order. Each also adds "stream" to `heard`.
        var streams: [PCMVoiceStream] = []
        /// The next this-many `playStream` calls throw (a setup failure).
        var failStreams = 0
        /// The next this-many accepted streams produce no sound: their `failedBeforeAudio`
        /// is kept in `streamFailures` (never in `completions`) for the test to fire.
        var silentStreams = 0
        var streamFailures: [@MainActor () -> Void] = []
        func playStream(_ stream: PCMVoiceStream, failedBeforeAudio: @escaping @MainActor () -> Void, completion: @escaping @MainActor () -> Void) throws {
            if failStreams > 0 { failStreams -= 1; throw NSError(domain: "fixture", code: 2) }
            streams.append(stream)
            if silentStreams > 0 { silentStreams -= 1; streamFailures.append(failedBeforeAudio); heard.append("silent-stream"); return }
            completions.append(completion); heard.append("stream")
        }
        var stops = 0
        var failure: (@MainActor (String) -> Void)?
        func configureFailure(_ receive: @escaping @MainActor (String) -> Void) { failure = receive }
        func speak(_ text: String, identifier: String?, rate: Float, completion: @escaping @MainActor () -> Void) {
            texts.append(text); identifiers.append(identifier); rates.append(rate); completions.append(completion); heard.append("apple:" + text)
        }
        func stop() { stops += 1 }
    }
    func testRecordingStopsPreviewAndRejectsPlaybackUntilOwnerReleases() {
        let output = Output(); let speech = ConversationSpeech(output: output, diagnostic: { _ in }); let playbackOwner = UUID()
        speech.preview(owner: playbackOwner, identifier: "chosen", rate: 0.6)
        speech.stopPreview(owner: UUID()); speech.silence(owner: UUID())
        XCTAssertTrue(speech.isPreviewing)
        XCTAssertEqual(output.identifiers, ["chosen"]); XCTAssertEqual(output.rates, [0.6])
        let owner = UUID(); speech.beginRecording(owner: owner)
        speech.silence(owner: UUID())
        XCTAssertFalse(speech.isPreviewing)
        speech.preview(owner: playbackOwner, identifier: nil, rate: 0.5); speech.speak("No capture overlap.", owner: playbackOwner, identifier: nil, rate: 0.5)
        XCTAssertEqual(output.texts.count, 1)
        speech.endRecording(owner: UUID()) // stale device cannot release another microphone owner
        speech.preview(owner: playbackOwner, identifier: nil, rate: 0.5)
        XCTAssertEqual(output.texts.count, 1)
        speech.endRecording(owner: owner)
        speech.preview(owner: playbackOwner, identifier: nil, rate: 0.5)
        output.completions[0]() // late cancelled preview cannot clear the new preview
        XCTAssertTrue(speech.isPreviewing)
        output.completions[1]()
        XCTAssertFalse(speech.isPreviewing)
    }
    func testReplyPreemptsPreviewAndPreviewNeverPreemptsQueuedReplies() {
        let output = Output(); let speech = ConversationSpeech(output: output, diagnostic: { _ in }); let playbackOwner = UUID()
        speech.preview(owner: playbackOwner, identifier: nil, rate: 0.5)
        speech.speak("First sentence.", owner: playbackOwner, identifier: nil, rate: 0.5)
        speech.speak("Second sentence.", owner: playbackOwner, identifier: nil, rate: 0.5)
        XCTAssertFalse(speech.isPreviewing)
        let stops = output.stops
        speech.silence(owner: UUID())
        XCTAssertEqual(output.stops, stops)
        speech.preview(owner: playbackOwner, identifier: nil, rate: 0.5)
        speech.stopPreview(owner: playbackOwner) // dismissal must not silence a reply that replaced the preview
        XCTAssertEqual(output.texts.count, 3)
        output.completions[0](); output.completions[1]()
        speech.preview(owner: playbackOwner, identifier: nil, rate: 0.5)
        XCTAssertEqual(output.texts.count, 3)
        output.completions[2]()
        speech.preview(owner: playbackOwner, identifier: nil, rate: 0.5)
        XCTAssertEqual(output.texts.count, 4)
        speech.stopPreview(owner: playbackOwner); XCTAssertFalse(speech.isPreviewing)
    }
    func testPlaybackDrainWaitsForEveryQueuedSentence() async {
        let output = Output(); let speech = ConversationSpeech(output: output, diagnostic: { _ in }); let owner = UUID()
        speech.speak("First.", owner: owner, identifier: nil, rate: 0.5)
        speech.speak("Second.", owner: owner, identifier: nil, rate: 0.5)
        var drained = false
        let waiter = Task { await speech.waitForPlayback(owner: owner); drained = true }
        await Task.yield()
        output.completions[0]()
        await Task.yield()
        XCTAssertFalse(drained)
        output.completions[1]()
        await waiter.value
        XCTAssertTrue(drained)
    }
    func testSilenceReleasesDrainAndLateCallbackCannotFinishNewPlayback() async {
        let output = Output(); let speech = ConversationSpeech(output: output, diagnostic: { _ in }); let owner = UUID()
        speech.speak("Cancelled.", owner: owner, identifier: nil, rate: 0.5)
        let waiter = Task { await speech.waitForPlayback(owner: owner) }
        await Task.yield()
        speech.silence(owner: owner)
        await waiter.value
        speech.speak("Current.", owner: owner, identifier: nil, rate: 0.5)
        var drained = false
        let current = Task { await speech.waitForPlayback(owner: owner); drained = true }
        await Task.yield()
        output.completions[0]()
        await Task.yield()
        XCTAssertFalse(drained)
        output.completions[1]()
        await current.value
        XCTAssertTrue(drained)
    }
    func testPlaybackFailureReportsBeforeDrainAndIgnoresStaleOwner() async {
        let output = Output(); let speech = ConversationSpeech(output: output, diagnostic: { _ in }); let owner = UUID()
        var failure = ""
        speech.configurePlaybackFailure(owner: owner) { failure = $0 }
        let oldFailure = output.failure
        speech.speak("Reply.", owner: owner, identifier: nil, rate: 0.5)
        var drained = false
        let waiter = Task { await speech.waitForPlayback(owner: owner); drained = true }
        await Task.yield()
        output.failure?("Output route failed")
        await waiter.value
        XCTAssertEqual(failure, "Output route failed")
        XCTAssertTrue(drained)
        failure = ""
        speech.speak("Different session.", owner: UUID(), identifier: nil, rate: 0.5)
        oldFailure?("Stale error")
        XCTAssertTrue(failure.isEmpty)
    }

    func testGeneratedAudioUsesSameOwnedDrainAndCancelledCompletionCannotReleaseNewReply() async throws {
        let output = Output(); let speech = ConversationSpeech(output: output, diagnostic: { _ in }); let owner = UUID()
        try speech.playAudio(Data([1]), owner: owner)
        var drained = false
        let waiting = Task { await speech.waitForPlayback(owner: owner); drained = true }
        await Task.yield(); XCTAssertFalse(drained)
        speech.silence(owner: owner); await waiting.value
        XCTAssertTrue(drained)
        try speech.playAudio(Data([2]), owner: owner)
        var nextDrained = false
        let next = Task { await speech.waitForPlayback(owner: owner); nextDrained = true }
        await Task.yield()
        output.completions[0](); await Task.yield()
        XCTAssertFalse(nextDrained)
        output.completions[1](); await next.value
        XCTAssertTrue(nextDrained); XCTAssertEqual(output.audio, [Data([1]), Data([2])])
    }
    func testStreamedPassageSharesOwnedDrainWithEncodedAudio() async throws {
        let output = Output(); let speech = ConversationSpeech(output: output, diagnostic: { _ in }); let owner = UUID()
        let log = StreamLog()
        func stream(_ name: String) -> PCMVoiceStream {
            PCMVoiceStream(sampleRate: 24_000, chunks: AsyncThrowingStream { $0.finish() }, cancel: { log.cancel(name) })
        }
        try speech.playStream(stream("first"), owner: owner)
        var drained = false
        let waiting = Task { await speech.waitForPlayback(owner: owner); drained = true }
        await Task.yield(); XCTAssertFalse(drained)
        // Pending is shared with encoded audio: a second play is refused while one is active.
        XCTAssertThrowsError(try speech.playAudio(Data([1]), owner: owner))
        XCTAssertThrowsError(try speech.playStream(stream("refused"), owner: owner))
        speech.silence(owner: owner); await waiting.value
        XCTAssertTrue(drained)
        try speech.playStream(stream("second"), owner: owner)
        var nextDrained = false
        let next = Task { await speech.waitForPlayback(owner: owner); nextDrained = true }
        await Task.yield()
        output.completions[0](); await Task.yield() // stale completion from the silenced stream
        XCTAssertFalse(nextDrained)
        output.completions[1](); await next.value
        XCTAssertTrue(nextDrained); XCTAssertEqual(output.streams.count, 2)
        output.failStreams = 1
        XCTAssertThrowsError(try speech.playStream(stream("failed"), owner: owner))
        await speech.waitForPlayback(owner: owner) // a setup failure never strands the drain
    }
    func testPlaybackReportsAStreamWithNoSoundAsAPassageFailureNotASessionFailure() async throws {
        // The real output with a duplex route: a stream that errors (or ends) before its
        // first sample never reaches the engine and never fails session playback.
        let output = AppleSpeechOutput(); output.configureDuplex(AudioIO())
        var sessionFailures: [String] = []
        output.configureFailure { sessionFailures.append($0) }
        enum Dropped: Error { case connection }
        for ending in [Dropped.connection as Error?, nil] {
            let (chunks, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
            continuation.yield(Data([0x01])) // one odd byte: no whole sample
            continuation.finish(throwing: ending)
            let log = StreamLog()
            let stream = PCMVoiceStream(sampleRate: 24_000, chunks: chunks, cancel: { log.cancel("stream") })
            await withCheckedContinuation { (resumed: CheckedContinuation<Void, Never>) in
                do {
                    try output.playStream(stream, failedBeforeAudio: { resumed.resume() },
                                          completion: { XCTFail("A stream with no sound must not complete as played"); resumed.resume() })
                } catch { XCTFail("Setup with a duplex route must not throw: \(error)"); resumed.resume() }
            }
        }
        XCTAssertTrue(sessionFailures.isEmpty, "Session playback failure is never raised for a silent stream")
        output.stop()
    }
    func testGeneratedAudioSetupFailureDoesNotStrandDrain() async {
        let output = Output(); output.failAudio = true
        let speech = ConversationSpeech(output: output, diagnostic: { _ in }); let owner = UUID()
        XCTAssertThrowsError(try speech.playAudio(Data([1]), owner: owner))
        await speech.waitForPlayback(owner: owner)
        XCTAssertTrue(output.audio.isEmpty)
    }

    func testRemotePreviewReservationBlocksCaptureReplyPreparationAndPendingAudio() throws {
        let output = Output(); let speech = ConversationSpeech(output: output, diagnostic: { _ in }); let owner = UUID()
        speech.beginRecording(owner: owner)
        XCTAssertNil(speech.reservePreview(owner: UUID(), cancel: {}))
        speech.endRecording(owner: owner)
        let preparation = try XCTUnwrap(speech.reserveReplyPreparation(owner: owner))
        XCTAssertNil(speech.reservePreview(owner: owner, cancel: {}))
        speech.releaseReplyPreparation(preparation)
        try speech.playAudio(Data([1]), owner: owner)
        XCTAssertNil(speech.reservePreview(owner: owner, cancel: {}))
        XCTAssertThrowsError(try speech.playAudio(Data([2]), owner: owner))
        XCTAssertEqual(output.audio, [Data([1])])
        output.completions[0]()
        XCTAssertNotNil(speech.reservePreview(owner: UUID(), cancel: {}))
    }
    func testPreviewLeaseCancelledByCaptureRejectsLateGeneratedAudio() throws {
        let output = Output(); let speech = ConversationSpeech(output: output, diagnostic: { _ in }); let previewOwner = UUID()
        var cancelled = false
        let lease = try XCTUnwrap(speech.reservePreview(owner: previewOwner, cancel: { cancelled = true }))
        speech.beginRecording(owner: UUID())
        XCTAssertTrue(cancelled)
        XCTAssertThrowsError(try speech.playPreviewAudio(Data([1]), owner: previewOwner, lease: lease))
        XCTAssertTrue(output.audio.isEmpty)
    }
    func testEncodedPreviewUsesLeaseAndDrains() async throws {
        let output = Output(); let speech = ConversationSpeech(output: output, diagnostic: { _ in }); let owner = UUID()
        let lease = try XCTUnwrap(speech.reservePreview(owner: owner, cancel: {}))
        try speech.playPreviewAudio(Data([1]), owner: owner, lease: lease)
        var drained = false
        let task = Task { await speech.waitForPlayback(owner: owner); drained = true }
        await Task.yield(); XCTAssertFalse(drained)
        output.completions[0](); await task.value
        XCTAssertFalse(speech.isPreviewing); XCTAssertFalse(speech.ownsPreview(lease, owner: owner))
    }

    actor CatalogService: HermesSpeechService {
        var synthesisCount = 0
        var gate: CheckedContinuation<VoiceProviderCatalog, Never>?
        func voiceProviders() async throws -> VoiceProviderCatalog {
            await withCheckedContinuation { gate = $0 }
        }
        func waiting() -> Bool { gate != nil }
        func finish(available: Bool = true) throws {
            let source = Data("{\"providers\":[{\"id\":\"an-engine\",\"name\":\"Engine\",\"available\":true,\"cloud\":false,\"disclosure\":\"\",\"defaultVoiceID\":\"aria\",\"voices\":[{\"id\":\"aria\",\"name\":\"Aria\",\"language\":\"en-US\"}],\"maxCharacters\":4000,\"maxAudioBytes\":10485760,\"contentType\":\"audio/mpeg\"}]}".utf8)
            let catalog = try JSONDecoder().decode(VoiceProviderCatalog.self, from: source)
            let updated = try JSONDecoder().decode(VoiceProviderCatalog.self, from: Data(String(decoding: source, as: UTF8.self).replacingOccurrences(of: "\"available\":true", with: "\"available\":false").utf8))
            gate?.resume(returning: available ? catalog : updated); gate = nil
        }
        func synthesizeVoice(_ request: VoiceSynthesisRequest) async throws -> Data { synthesisCount += 1; return Data([1]) }
        func cancelVoiceSynthesis(sessionID: String, requestID: String) async throws {}
        var streamCount = 0
        func streamVoice(_ request: VoiceSynthesisRequest) async throws -> VoiceAudio { streamCount += 1; throw SpeechStreamUnsupported() }
    }
    func testProviderCatalogCannotRepopulateAfterCancellationOrServiceReplacement() async throws {
        let device = ConversationDevice(diagnostic: { _ in }); let service = CatalogService()
        device.configureReplySpeech(service: service)
        let task = Task { await device.refreshReplyProviders() }
        while !(await service.waiting()) { await Task.yield() }
        XCTAssertTrue(device.replyProvidersLoading)
        device.configureReplySpeech(service: service) // repeated SwiftUI adoption keeps in-flight metadata valid
        try await service.finish(); await task.value
        XCTAssertEqual(device.replyProviders.first?.available, true)
        XCTAssertFalse(device.replyProvidersLoading)
        device.configureReplySpeech(service: nil)
        device.configureReplySpeech(service: service)
        let cancelled = Task { await device.refreshReplyProviders() }
        while !(await service.waiting()) { await Task.yield() }
        device.cancel(); try await service.finish(); await cancelled.value
        XCTAssertTrue(device.replyProviders.isEmpty)
        let replacement = CatalogService()
        device.configureReplySpeech(service: replacement)
        let stale = Task { await device.refreshReplyProviders() }
        while !(await replacement.waiting()) { await Task.yield() }
        device.configureReplySpeech(service: nil)
        try await replacement.finish(); await stale.value
        XCTAssertTrue(device.replyProviders.isEmpty)
    }

    func testNextReplySessionRefreshesUnavailableCatalogAndRejectsPriorSessionResult() async throws {
        let device = ConversationDevice(diagnostic: { _ in }); let service = CatalogService()
        device.configureReplySpeech(service: service)
        let initial = Task { await device.refreshReplyProviders() }
        while !(await service.waiting()) { await Task.yield() }
        try await service.finish(available: false); await initial.value
        XCTAssertEqual(device.replyProviders.first?.available, false)
        let stale = Task { await device.refreshReplyProviders() }
        while !(await service.waiting()) { await Task.yield() }
        device.beginReplySpeechSession()
        try await service.finish(); await stale.value
        XCTAssertEqual(device.replyProviders.first?.available, false)
        let fresh = Task { await device.refreshReplyProviders() }
        while !(await service.waiting()) { await Task.yield() }
        try await service.finish(); await fresh.value
        XCTAssertEqual(device.replyProviders.first?.id, "an-engine")
    }

    func testDeviceSilenceCancelsLongReplyAndQueuedReplyWithoutStartingAnotherCloudPassage() async throws {
        let output = Output(); let speech = ConversationSpeech(output: output, diagnostic: { _ in })
        let name = "NarrationCancellation." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = ReplySpeechPreferences(defaults: defaults)
        let device = ConversationDevice(speech: speech, replyPreferences: preferences, diagnostic: { _ in })
        let service = CatalogService(); device.configureReplySpeech(service: service)
        device.speak(String(repeating: "passage ", count: 1000))
        device.speak("Queued second reply.")
        while !(await service.waiting()) { await Task.yield() }
        try await service.finish()
        while output.audio.isEmpty { await Task.yield() }
        device.silence()
        // Render-ahead may already have requested the next passage (lookahead one).
        let atSilence = await service.synthesisCount
        XCTAssertLessThanOrEqual(atSilence, 2)
        output.completions[0]() // hardware callback from the cancelled passage
        await boundedPlayback(device)
        for _ in 0..<10 { await Task.yield() }
        let count = await service.synthesisCount
        XCTAssertEqual(count, atSilence); XCTAssertEqual(output.audio.count, 1)
    }

    func testEncodedPreviewFailureClearsLeaseAndReleasesDrain() async throws {
        let output = Output(); let speech = ConversationSpeech(output: output, diagnostic: { _ in }); let owner = UUID()
        var failure = ""
        let lease = try XCTUnwrap(speech.reservePreview(owner: owner, cancel: {}))
        speech.configurePlaybackFailure(owner: owner) { failure = $0 }
        try speech.playPreviewAudio(Data([1]), owner: owner, lease: lease)
        let drain = Task { await speech.waitForPlayback(owner: owner) }
        await Task.yield()
        output.failure?("Preview route failed")
        await drain.value
        XCTAssertEqual(failure, "Preview route failed")
        XCTAssertFalse(speech.isPreviewing); XCTAssertFalse(speech.ownsPreview(lease, owner: owner))
    }

    func testFailureCleanupCannotStopReplacementReplyStartedByCallback() async throws {
        let output = Output(); let speech = ConversationSpeech(output: output, diagnostic: { _ in }); let owner = UUID()
        speech.configurePlaybackFailure(owner: owner) { _ in
            speech.speak("Replacement reply.", owner: owner, identifier: nil, rate: 0.5)
        }
        try speech.playAudio(Data([1]), owner: owner)
        output.failure?("The previous generated reply failed")
        XCTAssertEqual(output.texts, ["Replacement reply."])
        var drained = false
        let waiter = Task { await speech.waitForPlayback(owner: owner); drained = true }
        await Task.yield()
        XCTAssertFalse(drained, "Old failure cleanup must not release the replacement reply")
        output.completions[0]() // late callback from the failed MP3
        await Task.yield(); XCTAssertFalse(drained)
        output.completions[1](); await waiter.value
        XCTAssertTrue(drained)
    }

    func testEncodedPlaybackDiagnosticBoundariesContainOnlyAllowedMetadata() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "events.json")
        let log = VoiceEventLog(url: url)
        let output = Output(); let speech = ConversationSpeech(output: output, diagnostic: log.record)
        let owner = UUID()
        try speech.playAudio(Data([1]), owner: owner)
        output.completions[0]()
        output.failAudio = true
        XCTAssertThrowsError(try speech.playAudio(Data([2]), owner: owner))
        await log.flush()
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["event"] as? String }, ["playbackStarted", "playbackFinished", "playbackFailed"])
        XCTAssertTrue(rows.allSatisfy { Set($0.keys) == ["at", "event"] })
    }

    // MARK: Narration pacing (render-ahead, cues, Omni voice provider)

    /// Records every synthesis request in arrival order. When `onlyRenders` is set,
    /// any other text suspends until cancelled; others return the text as audio.
    actor PacingService: HermesSpeechService {
        private(set) var requests: [VoiceSynthesisRequest] = []
        private(set) var cancelled: [String] = []
        private(set) var catalogLoads = 0
        let omniAvailable: Bool
        let kokoroAvailable: Bool
        let onlyRenders: String?
        let failing: [String: PrismError]
        let failAll: PrismError?
        /// When set, `failAll` applies only to requests for this engine.
        let failingEngine: String?
        /// Fails only the first buffered request for each text, then renders it.
        private var failingOnce: [String: PrismError]
        /// The engine the server's Omni voice setting names (set by `pacingDevice`).
        private let chosen = OSAllocatedUnfairLock(initialState: "omni-voice")
        nonisolated func choose(_ engine: String) { chosen.withLock { $0 = engine } }
        init(omniAvailable: Bool = true, kokoroAvailable: Bool = true, onlyRenders: String? = nil, failing: [String: PrismError] = [:], failingEngine: String? = nil, failAll: PrismError? = nil, failingOnce: [String: PrismError] = [:]) {
            self.failingEngine = failingEngine; self.omniAvailable = omniAvailable; self.kokoroAvailable = kokoroAvailable; self.onlyRenders = onlyRenders; self.failing = failing; self.failAll = failAll; self.failingOnce = failingOnce
        }
        var texts: [String] { requests.map(\.text) }
        func voiceProviders() async throws -> VoiceProviderCatalog {
            catalogLoads += 1
            let first = chosen.withLock { $0 }
            let second = first == "omni-voice" ? "kokoro-local" : "omni-voice"
            let source = """
            {"providers":[
            {"id":"omni-voice","name":"Orpheus","location":"studio","available":\(omniAvailable),"cloud":false,"disclosure":"Studio","defaultVoiceID":"tara","voices":[{"id":"tara","name":"Tara","language":"en-US"}],"maxCharacters":300,"maxAudioBytes":10485760,"contentType":"audio/mpeg","streams":true,"sampleRate":24000,"maxStreamBytes":1728000,"packChars":120,"clauseChars":60},
            {"id":"kokoro-local","name":"Kokoro","location":"server","available":\(kokoroAvailable),"cloud":false,"disclosure":"Server","defaultVoiceID":"af_heart","voices":[{"id":"af_heart","name":"Heart","language":"en-US"}],"maxCharacters":160,"maxAudioBytes":10485760,"contentType":"audio/wav","streams":false,"packChars":160,"clauseChars":null}
            ],
            "omniVoice":{"engineID":"\(first)","voiceID":"\(first == "omni-voice" ? "tara" : "af_heart")","chosen":true,"updatedAt":null,"chain":[
              {"kind":"engine","engineID":"\(first)","voiceID":"\(first == "omni-voice" ? "tara" : "af_heart")"},
              {"kind":"engine","engineID":"\(second)","voiceID":"\(second == "omni-voice" ? "tara" : "af_heart")"},
              {"kind":"apple"}]}}
            """
            return try JSONDecoder().decode(VoiceProviderCatalog.self, from: Data(source.utf8))
        }
        /// Buffered renders of these texts wait until `release` (a slow Studio render).
        private var gated: Set<String> = []
        private var gateWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
        func gate(_ text: String) { gated.insert(text) }
        func release(_ text: String) { gated.remove(text); gateWaiters.removeValue(forKey: text)?.forEach { $0.resume() } }
        func synthesizeVoice(_ request: VoiceSynthesisRequest) async throws -> Data {
            requests.append(request)
            if gated.contains(request.text) { await withCheckedContinuation { gateWaiters[request.text, default: []].append($0) } }
            if let error = (failingEngine == nil || failingEngine == request.providerID ? failAll : nil) ?? failing[request.text] { throw error }
            if let error = failingOnce.removeValue(forKey: request.text) { throw error }
            if let onlyRenders, request.text != onlyRenders { try await Task.sleep(for: .seconds(30)) }
            return Data(request.text.utf8)
        }
        func cancelVoiceSynthesis(sessionID: String, requestID: String) async throws { cancelled.append(requestID) }
        private(set) var settingChanges: [String?] = []
        func setOmniVoice(engineID: String?, voiceID: String?) async throws -> OmniVoiceSetting {
            settingChanges.append(engineID)
            choose(engineID ?? "omni-voice")
            return try await voiceProviders().omniVoice!
        }
        /// Streamed requests, in arrival order. Each answers a live PCM stream whose
        /// `cancel` is recorded in `streamLog` by passage text.
        private(set) var streamRequests: [VoiceSynthesisRequest] = []
        var streamTexts: [String] { streamRequests.map(\.text) }
        let streamLog = StreamLog()
        func streamVoice(_ request: VoiceSynthesisRequest) async throws -> VoiceAudio {
            streamRequests.append(request)
            let (chunks, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
            continuation.yield(Data([0, 0])); continuation.finish()
            let log = streamLog, text = request.text
            return .pcm(PCMVoiceStream(sampleRate: 24_000, chunks: chunks, cancel: { log.cancel(text) }))
        }
    }
    final class StreamLog: @unchecked Sendable {
        private let lock = NSLock(); private var items: [String] = []
        func cancel(_ text: String) { lock.lock(); items.append(text); lock.unlock() }
        var cancelled: [String] { lock.lock(); defer { lock.unlock() }; return items }
    }
    private func eventually(timeout: Duration = .seconds(3), _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return await condition()
    }
    private final class EventBox: @unchecked Sendable {
        private let lock = NSLock(); private var items: [VoiceDiagnosticEvent] = []
        func add(_ event: VoiceDiagnosticEvent) { lock.lock(); items.append(event); lock.unlock() }
        var all: [VoiceDiagnosticEvent] { lock.lock(); defer { lock.unlock() }; return items }
        var pacing: [VoiceDiagnosticEvent] { all.filter { $0 == .cuePlayed || $0 == .firstAnswerAudio } }
    }
    /// Which voice a fixture device speaks with: the engine the server's Omni voice names, or Apple only on the device.
    enum TestVoice { case omniVoice, kokoro, apple }
    private func pacingDevice(_ provider: TestVoice?, service: PacingService, output: Output, events: EventBox? = nil) throws -> (ConversationDevice, ReplySpeechPreferences, UserDefaults, String) {
        let name = "NarrationPacing." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let preferences = ReplySpeechPreferences(defaults: defaults)
        switch provider {
        case .apple: preferences.appleOnly = true
        case .kokoro: service.choose("kokoro-local")
        case .omniVoice, nil: service.choose("omni-voice")
        }
        let device = ConversationDevice(speech: ConversationSpeech(output: output, diagnostic: { _ in }), replyPreferences: preferences, diagnostic: { events?.add($0) })
        device.configureReplySpeech(service: service)
        return (device, preferences, defaults, name)
    }
    /// Request *arrival* order at the fake service. The first two passages render
    /// concurrently (lookahead 1), so they may arrive in either order; later ones
    /// arrive in order. Playback order is asserted separately, on `Output.heard`.
    private func assertStreamedInRenderOrder(_ streamed: [String], _ passages: [String], _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(streamed.count, passages.count, message, file: file, line: line)
        XCTAssertEqual(streamed.prefix(2).sorted(), passages.prefix(2).sorted(), message, file: file, line: line)
        XCTAssertEqual(Array(streamed.dropFirst(2)), Array(passages.dropFirst(2)), message, file: file, line: line)
    }
    /// Three passages at Omni voice's 300-character budget: a short opener and two long sentences.
    private var threePassageReply: (text: String, passages: [String]) {
        let opener = "Hello there, this is the opening sentence of the reply."
        let long = String(repeating: "word ", count: 50) + "end."
        return (opener + " " + long + " " + long, [opener, long, long])
    }

    func testPassagesRenderAheadOfPlayback() async throws {
        let output = Output(); let service = PacingService()
        let (device, _, defaults, name) = try pacingDevice(.omniVoice, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        let reply = threePassageReply
        device.speak(reply.text)
        let firstPlaying = await eventually { output.audio.count == 1 }
        XCTAssertTrue(firstPlaying)
        // The second passage renders while the first is still playing.
        let renderedAhead = await eventually { await service.requests.count == 2 }
        XCTAssertTrue(renderedAhead, "The next passage must be requested before the current one finishes playing")
        XCTAssertEqual(output.audio.count, 1)
        try? await Task.sleep(for: .milliseconds(50))
        let bounded = await service.requests.count
        XCTAssertEqual(bounded, 2, "Lookahead is one passage")
        output.completions[0]()
        let secondPlaying = await eventually { output.audio.count == 2 }
        XCTAssertTrue(secondPlaying)
        let thirdRequested = await eventually { await service.requests.count == 3 }
        XCTAssertTrue(thirdRequested)
        // The first two render concurrently, so they may arrive in either order.
        let texts = await service.texts
        XCTAssertEqual(texts.prefix(2).sorted(), reply.passages.prefix(2).sorted())
        XCTAssertEqual(texts.last, reply.passages.last)
        let providers = await service.requests.map(\.providerID)
        XCTAssertEqual(Set(providers), ["omni-voice"])
        output.completions[1]()
        let thirdPlaying = await eventually { output.audio.count == 3 }
        XCTAssertTrue(thirdPlaying)
        output.completions[2]()
        await boundedPlayback(device)
        XCTAssertEqual(output.audio.map { String(decoding: $0, as: UTF8.self) }, reply.passages)
        XCTAssertNil(device.replySpeechNotice)
    }

    func testSilenceCancelsRenderAhead() async throws {
        let output = Output(); let service = PacingService(onlyRenders: threePassageReply.passages[0])
        let (device, _, defaults, name) = try pacingDevice(.omniVoice, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        device.speak(threePassageReply.text)
        let firstPlaying = await eventually { output.audio.count == 1 }
        XCTAssertTrue(firstPlaying)
        let lookahead = await eventually { await service.requests.count == 2 }
        XCTAssertTrue(lookahead)
        guard lookahead else { device.silence(); return }
        let opener = threePassageReply.passages[0]
        let requests = await service.requests
        let inFlight = try XCTUnwrap(requests.first { $0.text != opener }).requestID
        device.silence()
        let deleted = await eventually { await service.cancelled.contains(inFlight) }
        XCTAssertTrue(deleted, "Silence must cancel (DELETE) the in-flight lookahead render")
        await boundedPlayback(device)
        try? await Task.sleep(for: .milliseconds(50))
        let count = await service.requests.count
        XCTAssertEqual(count, 2); XCTAssertEqual(output.audio.count, 1)
        XCTAssertTrue(output.texts.isEmpty, "A cancelled render must not fall back to Apple speech")
    }

    func testCueUsesCacheWithoutNetwork() async throws {
        let output = Output(); let service = PacingService()
        let (device, _, defaults, name) = try pacingDevice(.omniVoice, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        await device.prepareCues()
        let warmed = await service.texts
        let expectedWarm = VoiceCuePhrases.acknowledgements + VoiceCuePhrases.toolPhraseSet
        XCTAssertEqual(warmed, expectedWarm, "Acknowledgements first, then the tool phrases")
        let loads = await service.catalogLoads
        device.speakCue(.acknowledgement, phrase: "Okay, one sec.")
        let played = await eventually { output.audio.count == 1 }
        XCTAssertTrue(played)
        guard played else { return }
        XCTAssertEqual(output.audio.first, Data("Okay, one sec.".utf8))
        output.completions[0]()
        await boundedPlayback(device)
        let afterCue = await service.requests.count
        let afterLoads = await service.catalogLoads
        XCTAssertEqual(afterCue, expectedWarm.count, "A cached cue makes no synthesis request")
        XCTAssertEqual(afterLoads, loads, "A cached cue makes no catalog request")
        // Tool phrases were prewarmed, so they play from the cache with no new request.
        device.speakCue(.toolProgress("calendar_list"), phrase: "Checking your calendar.")
        let lazy = await eventually { output.audio.count == 2 }
        XCTAssertTrue(lazy)
        guard lazy else { return }
        output.completions[1]()
        await boundedPlayback(device)
        device.speakCue(.toolProgress("calendar_list"), phrase: "Checking your calendar.")
        let cached = await eventually { output.audio.count == 3 }
        XCTAssertTrue(cached)
        guard cached else { return }
        output.completions[2]()
        await boundedPlayback(device)
        let total = await service.texts
        XCTAssertEqual(total, expectedWarm, "Tool cues add no synthesis after the prewarm")
        let totalRequests = await service.requests.count
        XCTAssertEqual(totalRequests, expectedWarm.count)
    }

    func testCueSkippedWhenApprovalBecomesPending() async throws {
        let output = Output(); let service = PacingService()
        let (device, _, defaults, name) = try pacingDevice(.omniVoice, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        final class Flag { var value = false }
        let pending = Flag()
        device.hasPendingApproval = { pending.value }
        await device.prepareCues()
        device.speak("A short reply sentence.")
        let playing = await eventually { output.audio.count == 1 }
        XCTAssertTrue(playing)
        guard playing else { return }
        device.speakCue(.acknowledgement, phrase: "Mm-hm.") // queued behind the reply
        pending.value = true
        output.completions[0]()
        let cuePlayed = await eventually(timeout: .milliseconds(300)) { output.audio.count > 1 || !output.texts.isEmpty }
        XCTAssertFalse(cuePlayed, "A queued cue is skipped once an approval is pending")
        for index in 1..<max(1, output.completions.count) { output.completions[index]() } // never strand the drain
        await boundedPlayback(device)
        XCTAssertEqual(output.audio.count, 1)
        XCTAssertTrue(output.texts.isEmpty)
    }

    func testEveryEngineUnavailableFallsBackToApple() async throws {
        let output = Output(); let service = PacingService(omniAvailable: false, kokoroAvailable: false)
        let (device, _, defaults, name) = try pacingDevice(.omniVoice, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        let text = "Hello there. This is the reply."
        device.speak(text)
        let spoke = await eventually { !output.texts.isEmpty }
        XCTAssertTrue(spoke)
        guard spoke else { return }
        XCTAssertEqual(device.replySpeechNotice, "Orpheus is not available right now. Using the Apple voice on this device.")
        // Finish each Apple utterance as it is queued until the whole reply has been spoken.
        var finished = 0
        while finished < output.completions.count || output.texts.joined(separator: " ") != text {
            if finished < output.completions.count { output.completions[finished](); finished += 1 }
            else if !(await eventually { finished < output.completions.count }) { break }
        }
        await boundedPlayback(device)
        XCTAssertEqual(output.texts.joined(separator: " "), text)
        XCTAssertTrue(output.audio.isEmpty)
        let requests = await service.requests.count
        XCTAssertEqual(requests, 0)
        XCTAssertTrue(device.voiceChain.isEmpty)
        XCTAssertTrue(device.replyProviders.allSatisfy { !ConversationVoiceSettings.isUsable($0) }, "an engine that is off is listed, greyed out, and cannot be chosen")
        XCTAssertEqual(ConversationVoiceSettings.chainText(device.replyProviders, setting: device.omniVoice, appleOnly: false),
                       "If a voice is busy or off, the next one speaks: Orpheus (off now), then Kokoro (off now), then Apple on this device.")
    }

    func testTheServersChoiceOfKokoroIsWhatSpeaks() async throws {
        let output = Output(); let service = PacingService()
        let (device, _, kokoroDefaults, kokoroName) = try pacingDevice(.kokoro, service: service, output: output)
        defer { kokoroDefaults.removePersistentDomain(forName: kokoroName) }
        device.speak("Kokoro stays selected.")
        let played = await eventually { output.audio.count == 1 }
        XCTAssertTrue(played)
        guard played else { return }
        let request = await service.requests.first
        XCTAssertEqual(request?.providerID, "kokoro-local"); XCTAssertEqual(request?.voiceID, "af_heart")
        output.completions[0]()
        await boundedPlayback(device)
        XCTAssertEqual(device.voiceChain.map(\.engine.id), ["kokoro-local", "omni-voice"], "the chosen engine first, then the next local one")
        XCTAssertEqual(device.omniVoice?.engineID, "kokoro-local")
        XCTAssertEqual(ConversationVoiceSettings.chainText(device.replyProviders, setting: device.omniVoice, appleOnly: false),
                       "If a voice is busy or off, the next one speaks: Kokoro, then Orpheus, then Apple on this device.")
        XCTAssertEqual(ConversationVoiceSettings.voiceTitle(engine: device.replyProviders[0], voice: device.replyProviders[0].voices[0]), "Orpheus · Tara")
    }

    // MARK: Fix round 1: first-passage shortening, packing, per-passage fallback

    static let voiceBusy = PrismError.rejected(ServerFailure(status: 429, code: "voice_busy", detail: nil, body: Data()))
    static let voiceUnavailable = PrismError.outcomeUnknown(OutcomeUnknown(status: 503, code: "voice_unavailable", reason: "fixture"))
    @MainActor private final class Flag { var value = false }
    /// `device.waitForPlayback()` with an iteration bound: a passage nobody completes
    /// (for example a passage-count mismatch) fails the test instead of hanging the suite.
    private func boundedPlayback(_ device: ConversationDevice, file: StaticString = #filePath, line: UInt = #line) async {
        let drained = Flag()
        let wait = Task { @MainActor in await device.waitForPlayback(); drained.value = true }
        for _ in 0..<1500 where !drained.value { try? await Task.sleep(for: .milliseconds(2)) }
        guard !drained.value else { return }
        XCTFail("Playback never drained: a started passage was not completed (passage count mismatch?)", file: file, line: line)
        device.silence(); wait.cancel()
        for _ in 0..<200 where !drained.value { await Task.yield() }
    }

    /// Completes each started playback in turn until `until` holds or nothing more starts.
    private func playThrough(_ output: Output, until: @escaping () -> Bool) async {
        var finished = 0
        while !until() {
            if finished < output.completions.count { output.completions[finished](); finished += 1; continue }
            if !(await eventually { finished < output.completions.count || until() }) { break }
        }
        while finished < output.completions.count { output.completions[finished](); finished += 1 }
    }

    /// Kokoro: Omni voice also splits the later sentence at its comma (clause chunks,
    /// `testStreamingOffAlsoSpeaksALongSentenceAsClauseChunks`), which would hide this rule.
    func testOnlyFirstPassageOfNarrationIsShortened() async throws {
        let output = Output(); let service = PacingService()
        let (device, _, defaults, name) = try pacingDevice(.kokoro, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        let sentence = "I checked your calendar for tomorrow, and you have three meetings before lunch today and two more after it."
        XCTAssertGreaterThan(sentence.utf16.count, 100)
        device.speak(sentence)
        let split = await eventually { await service.requests.count >= 2 }
        XCTAssertTrue(split)
        device.speak(sentence) // a later streamed sentence in the same turn
        await playThrough(output) { output.heard.count >= 3 }
        await boundedPlayback(device)
        // The first two render concurrently and may arrive in either order.
        let texts = await service.texts
        XCTAssertEqual(texts.prefix(2).sorted(), ["I checked your calendar for tomorrow,", "and you have three meetings before lunch today and two more after it."].sorted())
        XCTAssertEqual(texts.dropFirst(2), [sentence], "A later sentence in the turn is not shortened")
        XCTAssertEqual(output.heard.last, "remote:" + sentence)
    }

    /// Omni voice twin of the test above: the first sentence still splits at its comma (fast first
    /// audio), and a later one that fits the pack limit is spoken whole, so its cadence is kept.
    func testOmniVoiceFirstSentenceSplitsAtItsCommaAndALaterOneStaysWhole() async throws {
        let output = Output(); let service = PacingService()
        let (device, _, defaults, name) = try pacingDevice(.omniVoice, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        let sentence = "I checked your calendar for tomorrow, and you have three meetings before lunch today and two more after it."
        let chunks = ["I checked your calendar for tomorrow,", "and you have three meetings before lunch today and two more after it."]
        device.speak(sentence)
        let split = await eventually { await service.requests.count >= 2 }
        XCTAssertTrue(split)
        device.speak(sentence) // a later streamed sentence in the same turn
        await playThrough(output) { output.heard.count >= 3 }
        await boundedPlayback(device)
        XCTAssertEqual(output.heard, (chunks + [sentence]).map { "remote:" + $0 })
        XCTAssertEqual(output.heard.map { $0.dropFirst("remote:".count).utf16.count }, [37, 69, 107], "Only the first sentence is cut")
        let texts = await service.texts
        XCTAssertEqual(texts.prefix(2).sorted(), chunks.sorted()) // the first two render concurrently
        XCTAssertEqual(Array(texts.dropFirst(2)), [sentence])
    }

    /// Omni voice: a long first sentence whose only clause break is past the first-passage size is cut
    /// at that clause, never in the middle of a phrase ("…tomorrow afternoon | and next week,").
    func testOmniVoiceLongLeadIsCutAtItsClauseNotAtAWord() async throws {
        let output = Output(); let service = PacingService()
        let (device, _, defaults, name) = try pacingDevice(.omniVoice, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        let sentence = "I checked every shared calendar for the whole team across tomorrow afternoon and next week, and you are free then."
        device.speak(sentence)
        device.speak("See you then.")
        await playThrough(output) { output.heard.count >= 3 }
        await boundedPlayback(device)
        XCTAssertEqual(output.heard.first, "remote:I checked every shared calendar for the whole team across tomorrow afternoon and next week,")
        XCTAssertEqual(output.heard.map { $0.dropFirst("remote:".count) }.joined(separator: " "), sentence + " See you then.")
        XCTAssertLessThanOrEqual(output.heard.map { $0.dropFirst("remote:".count).utf16.count }.max() ?? 0, 120)
    }

    func testQueuedSentencesPackUpToProviderLimit() async throws {
        let output = Output(); let service = PacingService()
        let (device, _, defaults, name) = try pacingDevice(.omniVoice, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        let items = ["First, milk.", "Second, eggs.", "Third, bread.", "Fourth, apples.", "Fifth, coffee."]
        device.speak(items[0])
        let first = await eventually { output.audio.count == 1 }
        XCTAssertTrue(first)
        items.dropFirst().forEach(device.speak)
        await playThrough(output) { output.heard.joined(separator: " ").contains("coffee") }
        await boundedPlayback(device)
        let texts = await service.texts
        XCTAssertLessThan(texts.count, items.count, "Queued short sentences share a request")
        XCTAssertEqual(texts.joined(separator: " "), items.joined(separator: " "))
        XCTAssertTrue(texts.allSatisfy { $0.utf16.count <= 300 })
    }

    func testBusyLookaheadRetriesThenFallsBackForThatPassageOnly() async throws {
        let a = "Hello there, this is the opening sentence of the reply."
        let b = "Second " + String(repeating: "word ", count: 50) + "end."
        let c = "Third " + String(repeating: "word ", count: 50) + "end."
        let output = Output(); let service = PacingService(failing: [b: Self.voiceBusy])
        let (device, _, defaults, name) = try pacingDevice(.omniVoice, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        device.synthesisRetryDelay = .milliseconds(5)
        device.speak([a, b, c].joined(separator: " "))
        await playThrough(output) { output.heard.count >= 3 }
        await boundedPlayback(device)
        XCTAssertEqual(output.heard, ["remote:" + a, "apple:" + b, "remote:" + c], "Only the busy passage falls back")
        let texts = await service.texts
        XCTAssertEqual(texts.filter { $0 == b }.count, 2, "A busy passage is retried once")
        XCTAssertEqual(texts.filter { $0 == c }.count, 1)
    }

    func testUnavailableSwitchesRestOfReplyToApple() async throws {
        let reply = threePassageReply
        let output = Output(); let service = PacingService(failAll: Self.voiceUnavailable)
        let (device, _, defaults, name) = try pacingDevice(.omniVoice, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        device.speak(reply.text)
        await playThrough(output) { output.heard.count >= 3 }
        await boundedPlayback(device)
        XCTAssertEqual(output.heard, reply.passages.map { "apple:" + $0 })
        let requests = await service.requests
        XCTAssertLessThanOrEqual(requests.count, 4, "Each engine of the chain is tried (at most a passage and its lookahead), then the rest of the reply makes no request")
        XCTAssertEqual(Set(requests.map(\.providerID)), ["omni-voice", "kokoro-local"], "the next engine was tried before Apple")
        XCTAssertEqual(device.replySpeechNotice, "Kokoro speech could not be generated. Using the Apple voice on this device.")
    }

    func testChangingTheOmniVoiceIsSavedOnTheServerAndTheNextReplyFollows() async throws {
        let output = Output(); let service = PacingService()
        let (device, _, defaults, name) = try pacingDevice(.omniVoice, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        await device.refreshReplyProviders()
        XCTAssertEqual(device.omniVoice?.engineID, "omni-voice")
        await device.setOmniVoice(engineID: "kokoro-local", voiceID: "af_heart")
        XCTAssertEqual(device.omniVoice?.engineID, "kokoro-local"); XCTAssertNil(device.omniVoiceError); XCTAssertFalse(device.omniVoiceSaving)
        let changes = await service.settingChanges
        XCTAssertEqual(changes, ["kokoro-local"])
        device.speak("Now Kokoro speaks.")
        await playThrough(output) { !output.heard.isEmpty }
        await boundedPlayback(device)
        let request = await service.requests.last
        XCTAssertEqual(request?.providerID, "kokoro-local"); XCTAssertEqual(request?.voiceID, "af_heart")
        XCTAssertNil(defaults.string(forKey: "omni.replySpeech.provider"), "the choice lives on the server, not on this device")
    }

    func testAFailedChangeLeavesTheOmniVoiceAsItWasAndSaysSo() async throws {
        let output = Output()
        let device = ConversationDevice(speech: ConversationSpeech(output: output, diagnostic: { _ in }), replyPreferences: ReplySpeechPreferences(defaults: try XCTUnwrap(UserDefaults(suiteName: "VoiceSettingFailure." + UUID().uuidString))), diagnostic: { _ in })
        // This service cannot change the setting (as when the server is unreachable or refuses).
        device.configureReplySpeech(service: CatalogService())
        await device.setOmniVoice(engineID: "kokoro-local", voiceID: "af_heart")
        XCTAssertNil(device.omniVoice)
        XCTAssertEqual(device.omniVoiceError, "The Omni voice could not be changed. Check your connection to your server and try again.")
    }

    func testEachVoiceIsPreviewedWithTheFixedSentenceInThatEngineAndVoice() async throws {
        let output = Output(); let service = PacingService()
        let (device, _, defaults, name) = try pacingDevice(.omniVoice, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        device.previewVoice(engineID: "kokoro-local", voiceID: "af_heart")
        let asked = await eventually { await !service.requests.isEmpty }
        XCTAssertTrue(asked)
        let request = await service.requests.first
        XCTAssertEqual(request?.providerID, "kokoro-local"); XCTAssertEqual(request?.voiceID, "af_heart")
        XCTAssertEqual(request?.text, ConversationDevice.previewSentence)
        XCTAssertEqual(request?.format?.contentType, "audio/wav", "checked against that engine's own catalog entry")
        device.stopPreview()
        XCTAssertNil(device.previewingVoice)
        // A voice the engine does not have is never requested.
        device.previewVoice(engineID: "kokoro-local", voiceID: "not-a-voice")
        let noticed = await eventually { device.replySpeechNotice != nil }
        XCTAssertTrue(noticed)
        let count = await service.requests.count
        XCTAssertEqual(count, 1)
        device.stopPreview()
    }

    func testAnEngineThatStopsAnsweringHandsTheReplyToTheNextEngine() async throws {
        let reply = threePassageReply
        let events = EventBox()
        let output = Output(); let service = PacingService(failingEngine: "omni-voice", failAll: Self.voiceUnavailable)
        let (device, _, defaults, name) = try pacingDevice(.omniVoice, service: service, output: output, events: events)
        defer { defaults.removePersistentDomain(forName: name) }
        device.speak(reply.text)
        await playThrough(output) { output.heard.count >= 3 }
        await boundedPlayback(device)
        XCTAssertEqual(output.heard, reply.passages.map { "remote:" + $0 }, "Kokoro speaks every passage, the failed one included; Apple is not needed")
        let requests = await service.requests
        XCTAssertEqual(requests.last?.providerID, "kokoro-local"); XCTAssertEqual(requests.last?.voiceID, "af_heart")
        XCTAssertLessThanOrEqual(requests.filter { $0.providerID == "omni-voice" }.count, 2, "once it has failed, the Studio is not asked again this turn")
        XCTAssertEqual(device.replySpeechNotice, "Orpheus stopped answering. Using Kokoro.")
        XCTAssertTrue(events.all.contains(.engineFallback)); XCTAssertFalse(events.all.contains(.appleFallback))
    }

    func testFailedCueIsSkippedWithoutNotice() async throws {
        let output = Output(); let service = PacingService(failing: ["Checking your calendar.": Self.voiceUnavailable])
        let (device, _, defaults, name) = try pacingDevice(.omniVoice, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        device.speakCue(.toolProgress("calendar_list"), phrase: "Checking your calendar.")
        let requested = await eventually { await service.requests.count == 1 }
        XCTAssertTrue(requested)
        device.speak("Here is the reply.")
        await playThrough(output) { !output.heard.isEmpty }
        await boundedPlayback(device)
        XCTAssertEqual(output.heard, ["remote:Here is the reply."], "A failed cue is skipped and never switches the reply to Apple")
        XCTAssertNil(device.replySpeechNotice)
    }

    func testCueRecordsCuePlayedNotFirstAnswer() async throws {
        let output = Output(); let service = PacingService(); let events = EventBox()
        let (device, _, defaults, name) = try pacingDevice(.omniVoice, service: service, output: output, events: events)
        defer { defaults.removePersistentDomain(forName: name) }
        device.speakCue(.acknowledgement, phrase: "Mm-hm.")
        let played = await eventually { output.audio.count == 1 }
        XCTAssertTrue(played)
        guard played else { return }
        output.completions[0]()
        await boundedPlayback(device)
        XCTAssertEqual(events.pacing, [.cuePlayed], "A cue never counts as the first answer audio")
        device.speak("Here is the reply.")
        await playThrough(output) { output.heard.count >= 2 }
        await boundedPlayback(device)
        XCTAssertEqual(events.pacing, [.cuePlayed, .firstAnswerAudio])
    }

    func testFirstAnswerAudioRecordedOnceAfterPlaybackStarts() async throws {
        let output = Output(); let service = PacingService(); let events = EventBox()
        let (device, _, defaults, name) = try pacingDevice(.omniVoice, service: service, output: output, events: events)
        defer { defaults.removePersistentDomain(forName: name) }
        let reply = threePassageReply
        device.speak(reply.text)
        let first = await eventually { output.audio.count == 1 }
        XCTAssertTrue(first)
        guard first else { return }
        XCTAssertEqual(events.pacing, [.firstAnswerAudio], "Recorded once the first passage is playing")
        await playThrough(output) { output.heard.count >= 3 }
        await boundedPlayback(device)
        XCTAssertEqual(events.pacing, [.firstAnswerAudio], "Later passages do not record it again")
    }

    func testFailedPlaybackDoesNotRecordFirstAnswerEarly() async throws {
        let output = Output(); let service = PacingService(); let events = EventBox()
        output.failAudio = true
        let (device, _, defaults, name) = try pacingDevice(.omniVoice, service: service, output: output, events: events)
        defer { defaults.removePersistentDomain(forName: name) }
        device.speak("Here is the reply.")
        let fellBack = await eventually { output.texts.count == 1 }
        XCTAssertTrue(fellBack)
        guard fellBack else { return }
        let all = events.all
        let fallback = try XCTUnwrap(all.firstIndex(of: .appleFallback))
        let answer = try XCTUnwrap(all.firstIndex(of: .firstAnswerAudio))
        XCTAssertLessThan(fallback, answer, "Recorded only after the Apple voice actually started")
        XCTAssertEqual(all.filter { $0 == .firstAnswerAudio }.count, 1)
        output.completions[0]()
        await boundedPlayback(device)
    }

    // MARK: Final review fixes: provider-aware packing, automatic voice, cue tidy

    /// Forty-character sentences, so packing limits are easy to observe.
    private func fortyCharSentences(_ count: Int) -> [String] {
        (0..<count).map { "Sentence number \(String(format: "%02d", $0)) is about forty chars." }
    }

    func testOmniVoicePassagesPackToOneHundredTwentyCharacters() async throws {
        let output = Output(); let service = PacingService()
        let (device, _, defaults, name) = try pacingDevice(.omniVoice, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        let sentences = fortyCharSentences(12)
        XCTAssertTrue(sentences.allSatisfy { $0.utf16.count == 40 })
        device.speak("Okay.")
        let first = await eventually { output.audio.count == 1 }
        XCTAssertTrue(first)
        device.speak(sentences.prefix(6).joined(separator: " "))   // packed by sentences(...)
        sentences.dropFirst(6).forEach(device.speak)               // packed by the pipeline merge
        await playThrough(output) { output.heard.joined(separator: " ").contains("number 11") }
        await boundedPlayback(device)
        let texts = await service.texts
        XCTAssertEqual(texts.joined(separator: " "), (["Okay."] + sentences).joined(separator: " "))
        XCTAssertTrue(texts.allSatisfy { $0.utf16.count <= 120 }, "Omni voice passages pack to 120: \(texts.map(\.utf16.count))")
        XCTAssertTrue(texts.dropFirst().contains { $0.utf16.count > 80 }, "Later passages still pack several sentences")
    }

    func testFirstPassageNeverRegrowsByMerge() async throws {
        let output = Output(); let service = PacingService()
        let (device, _, defaults, name) = try pacingDevice(.omniVoice, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        // Two uncached cues occupy both render slots (one playing, one rendered).
        device.speakCue(.toolProgress("calendar_list"), phrase: "Checking your calendar.")
        device.speakCue(.toolProgress("mail_search"), phrase: "Looking through your mail.")
        let cuePlaying = await eventually { output.audio.count == 1 }
        XCTAssertTrue(cuePlaying)
        let bothRendered = await eventually { await service.requests.count == 2 }
        XCTAssertTrue(bothRendered)
        // The first answer passage now waits in the queue while more sentences arrive.
        device.speak("Short first.")
        fortyCharSentences(4).forEach(device.speak)
        await playThrough(output) { output.heard.joined(separator: " ").contains("number 03") }
        await boundedPlayback(device)
        let answers = await service.texts.dropFirst(2)
        // `texts` is request ARRIVAL order: a passage and its lookahead render concurrently and may arrive
        // in either order (this assumed arrival order and failed now and then).
        // What was spoken, in order, is `output.heard`.
        let firstAnswer = try XCTUnwrap(answers.first { $0.hasPrefix("Short first.") })
        XCTAssertLessThanOrEqual(firstAnswer.utf16.count, ReplySpeechPassages.firstPassageCharacters, "The first passage never grows back past 100 by merging")
        XCTAssertTrue(answers.allSatisfy { $0.utf16.count <= 120 })
        let expected = (["Short first."] + fortyCharSentences(4)).joined(separator: " ")
        XCTAssertEqual(answers.joined(separator: " ").split(separator: " ").sorted(), expected.split(separator: " ").sorted(), "every word was rendered exactly once")
        let spoken = output.heard.filter { $0.hasPrefix("remote:Short") || $0.hasPrefix("remote:Sentence") }.map { String($0.dropFirst("remote:".count)) }
        XCTAssertEqual(spoken.joined(separator: " "), expected, "and heard in order")
    }

    func testKokoroStillPacksToItsLimit() async throws {
        let output = Output(); let service = PacingService()
        let (device, _, defaults, name) = try pacingDevice(.kokoro, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        let sentences = fortyCharSentences(9)
        device.speak("Okay.")
        let first = await eventually { output.audio.count == 1 }
        XCTAssertTrue(first)
        device.speak(sentences.joined(separator: " "))
        await playThrough(output) { output.heard.joined(separator: " ").contains("number 08") }
        await boundedPlayback(device)
        let texts = await service.texts
        XCTAssertEqual(texts.joined(separator: " "), (["Okay."] + sentences).joined(separator: " "))
        XCTAssertTrue(texts.allSatisfy { $0.utf16.count <= 160 })
        XCTAssertTrue(texts.contains { $0.utf16.count > 120 }, "Kokoro keeps packing to its own 160-character budget")
    }

    func testUnsetPreferenceUsesOmniVoiceWhenAvailable() async throws {
        let output = Output(); let service = PacingService()
        let (device, preferences, defaults, name) = try pacingDevice(nil, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertFalse(preferences.appleOnly)
        device.speak("Automatic picks the Studio voice.")
        await playThrough(output) { !output.heard.isEmpty }
        await boundedPlayback(device)
        XCTAssertEqual(output.heard, ["remote:Automatic picks the Studio voice."])
        let providers = await service.requests.map(\.providerID)
        XCTAssertEqual(providers, ["omni-voice"])
        XCTAssertNil(device.replySpeechNotice)
        XCTAssertNil(defaults.string(forKey: "omni.replySpeech.provider"), "which engine speaks is never kept on the device")
    }

    func testUnsetPreferenceFallsToKokoroWithoutNotice() async throws {
        let output = Output(); let service = PacingService(omniAvailable: false)
        let (device, _, defaults, name) = try pacingDevice(nil, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        device.speak("Kokoro when the Studio is away.")
        await playThrough(output) { !output.heard.isEmpty }
        await boundedPlayback(device)
        XCTAssertEqual(output.heard, ["remote:Kokoro when the Studio is away."])
        let request = await service.requests.first
        XCTAssertEqual(request?.providerID, "kokoro-local"); XCTAssertEqual(request?.voiceID, "af_heart")
        XCTAssertEqual(device.replySpeechNotice, "Orpheus is not available right now. Using Kokoro.")
    }

    func testUnsetPreferenceFallsToAppleWhenNothingRemote() async throws {
        let output = Output(); let service = PacingService(omniAvailable: false, kokoroAvailable: false)
        let (device, _, defaults, name) = try pacingDevice(nil, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        device.speak("Apple when nothing remote is ready.")
        await playThrough(output) { !output.heard.isEmpty }
        await boundedPlayback(device)
        XCTAssertEqual(output.heard, ["apple:Apple when nothing remote is ready."])
        let requests = await service.requests.count
        XCTAssertEqual(requests, 0)
        XCTAssertEqual(device.replySpeechNotice, "Orpheus is not available right now. Using the Apple voice on this device.")
    }

    // MARK: Streamed Omni voice (Phase B)

    private func streamingDevice(_ on: Bool, service: PacingService, output: Output, events: EventBox? = nil) throws -> (ConversationDevice, UserDefaults, String) {
        let (device, preferences, defaults, name) = try pacingDevice(.omniVoice, service: service, output: output, events: events)
        preferences.streamsAudio = on
        return (device, defaults, name)
    }

    func testEveryAnswerPassageLeavesAContentFreeRecord() async throws {
        let output = Output(); let service = PacingService()
        let (device, defaults, name) = try streamingDevice(true, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        var records: [VoicePassageRecord] = []
        device.passageLog = { records.append($0) }
        let secret = "Private words that must never reach a log."
        device.speak(secret)
        device.speak("A second private sentence follows it.")
        await playThrough(output) { output.streams.count == 2 }
        await boundedPlayback(device)
        XCTAssertEqual(records.map(\.index), [0, 1]); XCTAssertEqual(records.map(\.mode), ["stream", "stream"])
        XCTAssertEqual(records.map(\.engine), ["omni-voice", "omni-voice"]); XCTAssertEqual(records.map(\.outcome), ["played", "played"])
        let encoded = String(decoding: try JSONEncoder().encode(records), as: UTF8.self)
        XCTAssertFalse(encoded.contains("Private") || encoded.contains("tara") || encoded.contains("sentence"), "numbers and the engine id only")
    }

    func testStreamingOffRepliesUseSynthesizeOnly() async throws {
        let output = Output(); let service = PacingService()
        let (device, defaults, name) = try streamingDevice(false, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        device.speak("A buffered reply.")
        await playThrough(output) { !output.heard.isEmpty }
        await boundedPlayback(device)
        XCTAssertEqual(output.heard, ["remote:A buffered reply."])
        let streamed = await service.streamRequests.count
        let synthesized = await service.texts
        XCTAssertEqual(streamed, 0, "With the setting off the stream route is never called")
        XCTAssertEqual(synthesized, ["A buffered reply."])
    }

    func testStreamingOnRepliesStreamAndCuesStayBuffered() async throws {
        let output = Output(); let service = PacingService()
        let (device, defaults, name) = try streamingDevice(true, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        await device.prepareCues()
        let warm = VoiceCuePhrases.acknowledgements + VoiceCuePhrases.toolPhraseSet
        let afterWarm = await service.texts
        XCTAssertEqual(afterWarm, warm, "Cue warm-up stays buffered")
        device.speakCue(.toolProgress("custom_tool"), phrase: "Working on something new.") // not in the cache
        let cuePlaying = await eventually { output.audio.count == 1 }
        XCTAssertTrue(cuePlaying)
        guard cuePlaying else { return }
        output.completions[0]()
        await boundedPlayback(device)
        device.speak("The streamed answer.")
        let streaming = await eventually { output.streams.count == 1 }
        XCTAssertTrue(streaming)
        guard streaming else { return }
        output.completions[1]()
        await boundedPlayback(device)
        XCTAssertEqual(output.heard, ["remote:Working on something new.", "stream"])
        let synthesized = await service.texts
        let streamed = await service.streamTexts
        XCTAssertEqual(synthesized, warm + ["Working on something new."], "Cues use the buffered route only")
        XCTAssertEqual(streamed, ["The streamed answer."], "Reply passages use the stream route")
    }

    func testStreamPlaybackSetupFailureFallsBackToAppleForThatPassage() async throws {
        let output = Output(); output.failStreams = 1
        let service = PacingService(); let events = EventBox()
        let (device, defaults, name) = try streamingDevice(true, service: service, output: output, events: events)
        defer { defaults.removePersistentDomain(forName: name) }
        let reply = threePassageReply
        device.speak(reply.text)
        await playThrough(output) { output.heard.count >= 3 }
        await boundedPlayback(device)
        XCTAssertEqual(output.heard, ["apple:" + reply.passages[0], "stream", "stream"], "Only the failed passage falls back")
        XCTAssertEqual(output.texts, [reply.passages[0]])
        let cancelled = await eventually { service.streamLog.cancelled.contains(reply.passages[0]) }
        XCTAssertTrue(cancelled, "The stream that could not start is cancelled")
        let streamed = await service.streamTexts
        assertStreamedInRenderOrder(streamed, reply.passages)
        XCTAssertEqual(device.replySpeechNotice, "Generated speech could not start. Using the Apple voice on this device.")
        XCTAssertTrue(events.all.contains(.appleFallback))
    }

    private final class InterruptionBox { var events: [String] = [] }
    func testStreamFailingBeforeAudioReplaysThatPassageBufferedAndTheReplyContinues() async throws {
        let output = Output(); output.silentStreams = 1
        let service = PacingService(); let events = EventBox(); let interruptions = InterruptionBox()
        let (device, defaults, name) = try streamingDevice(true, service: service, output: output, events: events)
        defer { defaults.removePersistentDomain(forName: name) }
        device.configureInterruption(enabled: false) { interruptions.events.append(String(describing: $0)) }
        let reply = threePassageReply
        device.speak(reply.text)
        let opened = await eventually { output.streamFailures.count == 1 }
        XCTAssertTrue(opened)
        guard opened else { device.silence(); return }
        output.streamFailures[0]() // the stream errored before its first sample
        await playThrough(output) { output.heard.count >= 4 }
        await boundedPlayback(device)
        XCTAssertEqual(output.heard, ["silent-stream", "remote:" + reply.passages[0], "stream", "stream"],
                       "Only the silent passage is replayed buffered; the rest still stream")
        let synthesized = await service.texts
        XCTAssertEqual(synthesized, [reply.passages[0]])
        XCTAssertTrue(events.all.contains(.streamFellBackToBuffered))
        XCTAssertFalse(events.all.contains(.playbackFailed))
        XCTAssertTrue(interruptions.events.isEmpty, "A silent stream never fails playback or pauses the conversation")
        XCTAssertNil(device.replySpeechNotice)
    }

    /// A passage's fallback keeps its place: while passage 1's buffered replay is still
    /// rendering, passage 2 (already rendered, lookahead) must not play.
    func testSlowBufferedReplayKeepsItsPlaceInTheQueue() async throws {
        let reply = threePassageReply
        let output = Output(); output.silentStreams = 1
        let service = PacingService()
        await service.gate(reply.passages[0])
        let (device, defaults, name) = try streamingDevice(true, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        device.speak(reply.text)
        let opened = await eventually { output.streamFailures.count == 1 }
        XCTAssertTrue(opened)
        guard opened else { device.silence(); return }
        output.streamFailures[0]()
        // The replay is in flight and the lookahead stream for passage 2 has been rendered.
        let replaying = await eventually { await service.texts == [reply.passages[0]] }
        let lookahead = await eventually { await service.streamRequests.count == 2 }
        XCTAssertTrue(replaying); XCTAssertTrue(lookahead)
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(output.heard, ["silent-stream"], "Nothing later plays while passage 1's fallback renders")
        await service.release(reply.passages[0])
        await playThrough(output) { output.heard.count >= 4 }
        await boundedPlayback(device)
        XCTAssertEqual(output.heard, ["silent-stream", "remote:" + reply.passages[0], "stream", "stream"])
    }

    func testStreamFailingBeforeAudioFallsBackToAppleWhenBufferedAlsoFails() async throws {
        let reply = threePassageReply
        let output = Output(); output.silentStreams = 1
        let service = PacingService(failing: [reply.passages[0]: Self.voiceBusy]); let interruptions = InterruptionBox()
        let (device, defaults, name) = try streamingDevice(true, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        device.synthesisRetryDelay = .milliseconds(5)
        device.configureInterruption(enabled: false) { interruptions.events.append(String(describing: $0)) }
        device.speak(reply.text)
        let opened = await eventually { output.streamFailures.count == 1 }
        XCTAssertTrue(opened)
        guard opened else { device.silence(); return }
        output.streamFailures[0]()
        await playThrough(output) { output.heard.count >= 4 }
        await boundedPlayback(device)
        XCTAssertEqual(output.heard, ["silent-stream", "apple:" + reply.passages[0], "stream", "stream"])
        XCTAssertTrue(interruptions.events.isEmpty)
        let streamed = await service.streamTexts
        assertStreamedInRenderOrder(streamed, reply.passages, "The rest of the reply keeps streaming")
        let synthesized = await service.texts
        XCTAssertEqual(synthesized, [reply.passages[0], reply.passages[0]], "A busy replay is retried once, then Apple")
    }

    func testStreamFailingBeforeAudioRetriesABusyReplayOnce() async throws {
        let reply = threePassageReply
        let output = Output(); output.silentStreams = 1
        let service = PacingService(failingOnce: [reply.passages[0]: Self.voiceBusy]); let interruptions = InterruptionBox()
        let (device, defaults, name) = try streamingDevice(true, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        device.synthesisRetryDelay = .milliseconds(5)
        device.configureInterruption(enabled: false) { interruptions.events.append(String(describing: $0)) }
        device.speak(reply.text)
        let opened = await eventually { output.streamFailures.count == 1 }
        XCTAssertTrue(opened)
        guard opened else { device.silence(); return }
        output.streamFailures[0]()
        await playThrough(output) { output.heard.count >= 4 }
        await boundedPlayback(device)
        XCTAssertEqual(output.heard, ["silent-stream", "remote:" + reply.passages[0], "stream", "stream"],
                       "The busy replay is retried once and plays the Omni voice")
        let synthesized = await service.texts
        XCTAssertEqual(synthesized, [reply.passages[0], reply.passages[0]])
        XCTAssertTrue(interruptions.events.isEmpty)
        XCTAssertNil(device.replySpeechNotice)
    }

    /// Device test, build 35: "Thanks, Bernardo." played in 1.2 s, then a 110-character sentence took
    /// 7.4 s to render. Build 43 answered that by speaking it as two clause chunks, which broke its cadence
    /// (Bernardo, 2026-12-08). It fits the pack limit, so it is now spoken whole: rendered while the lead plays.
    private let clauseLead = "Thanks, Bernardo."
    private let clauseLong = "I looked at your calendars for Thursday afternoon, and you have a free hour after the long design review ends."

    func testStreamingOnKeepsASentenceThatFitsWhole() async throws {
        let output = Output(); let service = PacingService()
        let (device, defaults, name) = try streamingDevice(true, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        device.speak(clauseLead)
        let playing = await eventually { output.streams.count == 1 }
        XCTAssertTrue(playing)
        device.speak(clauseLong)
        device.speak("See you then.")
        await playThrough(output) { output.streams.count == 3 }
        await boundedPlayback(device)
        let streamed = await service.streamTexts
        XCTAssertEqual(streamed, [clauseLead, clauseLong, "See you then."], "Whole sentences; the lead is never regrown")
        XCTAssertTrue(streamed.allSatisfy { $0.utf16.count <= 120 })
    }

    /// The Studio MP3 path (streaming off) follows the same rules.
    func testStreamingOffAlsoKeepsASentenceThatFitsWhole() async throws {
        let output = Output(); let service = PacingService()
        let (device, defaults, name) = try streamingDevice(false, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        device.speak(clauseLead)
        let playing = await eventually { output.audio.count == 1 }
        XCTAssertTrue(playing)
        device.speak(clauseLong)
        device.speak("See you then.")
        await playThrough(output) { output.audio.count == 3 }
        await boundedPlayback(device)
        let synthesized = await service.texts
        let streamed = await service.streamTexts
        XCTAssertEqual(streamed, [], "Streaming off never calls the stream route")
        XCTAssertEqual(synthesized, [clauseLead, clauseLong, "See you then."], "Whole sentences; the lead is never regrown")
    }

    func testOtherProvidersKeepTheLongSentenceWhole() async throws {
        let output = Output(); let service = PacingService()
        let (device, _, defaults, name) = try pacingDevice(.kokoro, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        device.speak(clauseLead)
        let playing = await eventually { output.audio.count == 1 }
        XCTAssertTrue(playing)
        device.speak(clauseLong)
        device.speak("See you then.")
        await playThrough(output) { output.audio.count == 3 }
        await boundedPlayback(device)
        let synthesized = await service.texts
        XCTAssertEqual(synthesized, [clauseLead, clauseLong, "See you then."], "Kokoro passages are today's")
    }

    func testAppleSpeechKeepsTheLongSentenceWhole() async throws {
        let output = Output(); let service = PacingService()
        let (device, _, defaults, name) = try pacingDevice(.apple, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        device.speak(clauseLead + " " + clauseLong)
        await playThrough(output) { output.heard.count == 1 }
        await boundedPlayback(device)
        XCTAssertEqual(output.heard, ["apple:" + clauseLead + " " + clauseLong], "Apple speech is today's")
    }

    func testSilenceDiscardsAnUnplayedStream() async throws {
        let output = Output(); let service = PacingService()
        let (device, defaults, name) = try streamingDevice(true, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        let reply = threePassageReply
        device.speak(reply.text)
        let playing = await eventually { output.streams.count == 1 }
        XCTAssertTrue(playing)
        let lookahead = await eventually { await service.streamRequests.count == 2 }
        XCTAssertTrue(lookahead)
        guard playing, lookahead else { device.silence(); return }
        let streamed = await service.streamTexts
        let unplayed = try XCTUnwrap(streamed.first { $0 != reply.passages[0] })
        device.silence()
        let released = await eventually { service.streamLog.cancelled.contains(unplayed) }
        XCTAssertTrue(released, "A rendered lookahead stream is cancelled when the reply is silenced")
        await boundedPlayback(device)
        XCTAssertEqual(output.streams.count, 1)
    }

    func testCueSkippedOnceAnswerTextStarted() async throws {
        let output = Output(); let service = PacingService()
        let (device, _, defaults, name) = try pacingDevice(.omniVoice, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        // An uncached tool cue and the answer arrive together: the answer wins.
        device.speakCue(.toolProgress("calendar_list"), phrase: "Checking your calendar.")
        device.speak("Here is the answer.")
        await playThrough(output) { output.heard.contains("remote:Here is the answer.") }
        await boundedPlayback(device)
        XCTAssertEqual(output.heard, ["remote:Here is the answer."], "A cue never plays once answer text has started")
    }

    // MARK: Reply caption feed (conversation view only)

    func testCaptionsFollowPassagesWhenConversationViewOn() async throws {
        let output = Output(); let service = PacingService()
        let (device, _, defaults, name) = try pacingDevice(.omniVoice, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        var clock = 100.0
        device.configureConversation(view: true, liveMicrophone: false)
        device.uptime = { clock }
        output.passageDuration = 2
        device.speak("Hello there, this is the opening sentence of the reply.")
        let playing = await eventually { output.audio.count == 1 }
        XCTAssertTrue(playing)
        guard playing else { return }
        XCTAssertEqual(output.positionResets, 1, "The position is reset before the passage starts")
        output.playedSeconds = 1
        let half = device.captionSnapshot()
        XCTAssertFalse(half.spoken.isEmpty)
        XCTAssertFalse(half.upcoming.isEmpty)
        clock += 2
        output.completions[0]()
        let finished = await eventually { device.caption.spokenCount == device.caption.words.count }
        XCTAssertTrue(finished)
        XCTAssertEqual(device.caption.words.count, 10)
    }
    func testCaptionNeverMovesBackWhenPlayedPositionDrops() async throws {
        let output = Output(); let service = PacingService()
        let (device, _, defaults, name) = try pacingDevice(.omniVoice, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        let clock = 100.0
        device.configureConversation(view: true, liveMicrophone: false)
        device.uptime = { clock }
        output.passageDuration = 2
        device.speak("Hello there, this is the opening sentence of the reply.")
        let playing = await eventually { output.audio.count == 1 }
        XCTAssertTrue(playing)
        guard playing else { return }
        output.playedSeconds = 0.5
        let early = device.captionSnapshot().spokenCount
        output.playedSeconds = 1.5
        let far = device.captionSnapshot().spokenCount
        XCTAssertGreaterThan(far, early)
        // A smaller position partway through, then no position at all (the player released;
        // elapsed time since begin is zero on this clock). Recomputed alone, both are behind.
        XCTAssertLessThan(device.caption.advanced(playedSeconds: 0.2, now: clock).spokenCount, far)
        XCTAssertLessThan(device.caption.advanced(playedSeconds: nil, now: clock).spokenCount, far)
        var shown: [Int] = []
        for position in [0.2, nil, 0.4, nil] as [Double?] {
            output.playedSeconds = position
            shown.append(device.captionSnapshot().spokenCount)
        }
        XCTAssertEqual(shown, [far, far, far, far], "The device keeps the furthest point it has shown")
        output.playedSeconds = 1.9
        XCTAssertGreaterThanOrEqual(device.captionSnapshot().spokenCount, far)
        output.completions[0]()
        await device.waitForPlayback()
    }
    func testCaptionsNotTrackedWhenConversationViewOff() async throws {
        let output = Output(); let service = PacingService()
        let (device, _, defaults, name) = try pacingDevice(.omniVoice, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        output.passageDuration = 2
        device.speak("Hello there, this is the opening sentence of the reply.")
        let playing = await eventually { output.audio.count == 1 }
        XCTAssertTrue(playing)
        guard playing else { return }
        output.playedSeconds = 1
        XCTAssertEqual(device.captionSnapshot().words, [])
        output.completions[0]()
        await device.waitForPlayback()
        XCTAssertEqual(device.caption.words, [])
        XCTAssertEqual(output.positionResets, 0)
    }
    func testCuesAreNotCaptioned() async throws {
        let output = Output(); let service = PacingService()
        let (device, _, defaults, name) = try pacingDevice(.omniVoice, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        device.configureConversation(view: true, liveMicrophone: false)
        device.uptime = { 100 }
        device.speakCue(.acknowledgement, phrase: "Mm-hm.")
        let played = await eventually { output.audio.count == 1 }
        XCTAssertTrue(played)
        guard played else { return }
        XCTAssertEqual(output.audio.first, Data("Mm-hm.".utf8))
        XCTAssertEqual(device.caption.words, [])
        output.completions[0]()
        await device.waitForPlayback()
        XCTAssertEqual(device.caption.words, [])
        XCTAssertEqual(output.positionResets, 0)
    }
    func testSilenceClearsCaption() async throws {
        let output = Output(); let service = PacingService()
        let (device, _, defaults, name) = try pacingDevice(.omniVoice, service: service, output: output)
        defer { defaults.removePersistentDomain(forName: name) }
        device.configureConversation(view: true, liveMicrophone: false)
        device.uptime = { 100 }
        output.passageDuration = 2
        device.speak("Hello there, this is the opening sentence of the reply.")
        let playing = await eventually { output.audio.count == 1 }
        XCTAssertTrue(playing)
        guard playing else { return }
        output.playedSeconds = 1
        XCTAssertFalse(device.captionSnapshot().spoken.isEmpty)
        device.silence()
        XCTAssertEqual(device.caption.words, [])
        XCTAssertEqual(device.captionSnapshot().words, [])
        await device.waitForPlayback()
        XCTAssertEqual(device.caption.words, [], "A silenced passage never snaps the caption back")
    }
    func testIsPlayingFollowsOwnedPlayback() throws {
        let output = Output(); let speech = ConversationSpeech(output: output, diagnostic: { _ in })
        let a = UUID(); let b = UUID()
        output.playedSeconds = 0.5; output.passageDuration = 2
        XCTAssertFalse(speech.isPlaying(owner: a))
        try speech.playAudio(Data("passage".utf8), owner: a)
        XCTAssertTrue(speech.isPlaying(owner: a))
        XCTAssertFalse(speech.isPlaying(owner: b))
        XCTAssertEqual(speech.playedSeconds(owner: a), 0.5)
        XCTAssertNil(speech.playedSeconds(owner: b))
        XCTAssertEqual(speech.passageDuration(owner: a), 2)
        XCTAssertNil(speech.passageDuration(owner: b))
        speech.resetPlaybackPosition(owner: b)
        XCTAssertEqual(output.positionResets, 0, "Another owner cannot reset the playing position")
        speech.resetPlaybackPosition(owner: a)
        XCTAssertEqual(output.positionResets, 1)
        output.completions[0]()
        XCTAssertFalse(speech.isPlaying(owner: a))
        speech.resetPlaybackPosition(owner: b)
        XCTAssertEqual(output.positionResets, 2, "With nothing playing, any owner may reset")
    }
    /// A stream-style output: starting a passage sets no position source; played audio is only counted.
    final class CountingOutput: ConversationSpeechOutput {
        var completions: [@MainActor () -> Void] = []
        var audio: [Data] = []
        var position = PlaybackPosition()
        func playAudio(_ data: Data, completion: @escaping @MainActor () -> Void) throws {
            audio.append(data); completions.append(completion)
        }
        func speak(_ text: String, identifier: String?, rate: Float, completion: @escaping @MainActor () -> Void) { completions.append(completion) }
        func stop() { position.reset() }
        var playedSeconds: Double? { position.playedSeconds(playerTime: nil) }
        var passageDuration: Double? { position.duration }
        func resetPlaybackPosition() { position.reset() }
        func played(_ seconds: Double) { position.count(seconds) }
    }
    func testCountingPlayedAudioAdoptsTheCounter() {
        var position = PlaybackPosition()
        XCTAssertNil(position.playedSeconds(playerTime: 3))
        position.count(0.25); position.count(0.5)
        XCTAssertEqual(position.source, .counter)
        XCTAssertEqual(position.playedSeconds(playerTime: 3), 0.75)
        position.reset()
        XCTAssertNil(position.playedSeconds(playerTime: 3))
        position.start(.player, duration: 2)
        position.count(0.5) // a counted buffer never overrides an explicit source
        XCTAssertEqual(position.playedSeconds(playerTime: 1.5), 1.5)
        XCTAssertEqual(position.duration, 2)
    }
    func testCaptionFollowsCountedStreamAudioNotElapsedTime() async throws {
        let output = CountingOutput(); let service = PacingService()
        let name = "NarrationPacing." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = ReplySpeechPreferences(defaults: defaults)
        let device = ConversationDevice(speech: ConversationSpeech(output: output, diagnostic: { _ in }), replyPreferences: preferences, diagnostic: { _ in })
        device.configureReplySpeech(service: service)
        device.configureConversation(view: true, liveMicrophone: false)
        device.uptime = { 100 } // elapsed time stays zero: only the counter can move the caption
        device.speak("Hello there, this is the opening sentence of the reply.")
        let playing = await eventually { output.audio.count == 1 }
        XCTAssertTrue(playing)
        guard playing else { return }
        XCTAssertEqual(output.position.source, .none, "A stream-style start sets no source")
        XCTAssertEqual(device.captionSnapshot().spokenCount, 0)
        output.played(1); output.played(1)
        XCTAssertEqual(output.position.source, .counter)
        // 2 s of 0.065 s/char over 56 weighted characters: 30.8 characters, five words.
        XCTAssertEqual(device.captionSnapshot().spokenCount, 5)
        output.completions[0]()
        await device.waitForPlayback()
        XCTAssertEqual(device.caption.spokenCount, device.caption.words.count)
    }
}
