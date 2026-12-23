import XCTest
import OmniClient
import PrismTransport
@testable import OmniCore

@MainActor final class ReplySpeechProviderTests: XCTestCase {
    /// What a server catalog would say about each fixture engine.
    static let mp3 = VoiceEngineFormat(contentType: "audio/mpeg", maxCharacters: 4000, maxAudioBytes: 10 * 1024 * 1024)!
    static let wav = VoiceEngineFormat(contentType: "audio/wav", maxCharacters: 160, maxAudioBytes: 1_440_044)!
    static let streaming = VoiceEngineFormat(contentType: "audio/mpeg", maxCharacters: 300, maxAudioBytes: 1_048_576, streams: true, sampleRate: 24_000, maxStreamBytes: 1_728_000)!
    actor Service: HermesSpeechService {
        var requests: [VoiceSynthesisRequest] = []
        var cancelled: [(String, String)] = []
        var gate: CheckedContinuation<Data, Error>?
        var hold = false
        var failure: PrismError?
        func voiceProviders() async throws -> VoiceProviderCatalog { throw CancellationError() }
        func synthesizeVoice(_ request: VoiceSynthesisRequest) async throws -> Data {
            requests.append(request)
            if let failure { throw failure }
            if hold { return try await withCheckedThrowingContinuation { gate = $0 } }
            return Data([1, 2, 3])
        }
        func cancelVoiceSynthesis(sessionID: String, requestID: String) async throws {
            cancelled.append((sessionID, requestID)); gate?.resume(throwing: CancellationError()); gate = nil
        }
        func setHold() { hold = true }
        func setFailure(_ error: PrismError) { failure = error }
        func waiting() -> Bool { gate != nil }
    }
    func testProviderUsesExactTextAndSessionWithoutPrivateFilePaths() async throws {
        let service = Service(); let sessionID = UUID().uuidString
        let provider = HermesReplySpeechProvider(service: service, sessionID: sessionID, voiceID: "a-voice", providerID: "an-engine", format: Self.mp3, diagnostic: { _ in })
        let result = try await provider.render("Hello, Alex. The estimate is $3.14.")
        if case .encodedAudio(let data) = result { XCTAssertEqual(data, Data([1, 2, 3])) } else { XCTFail("Expected generated audio") }
        let request = await service.requests.first!
        XCTAssertEqual(request.text, "Hello, Alex. The estimate is $3.14.")
        XCTAssertEqual(request.sessionID, sessionID); XCTAssertNotNil(UUID(uuidString: request.requestID))
        XCTAssertEqual(request.providerID, "an-engine"); XCTAssertEqual(request.voiceID, "a-voice"); XCTAssertEqual(request.format, Self.mp3)
    }
    func testKokoroUsesCatalogProviderAndHeartVoice() async throws {
        let service = Service()
        let provider = HermesReplySpeechProvider(service: service, sessionID: "session", voiceID: "af_heart", providerID: "kokoro-local", format: Self.wav, diagnostic: { _ in })
        _ = try await provider.render("Take your time.")
        let request = await service.requests.first!
        XCTAssertEqual(request.providerID, "kokoro-local")
        XCTAssertEqual(request.voiceID, "af_heart")
        XCTAssertEqual(request.text, "Take your time.")
    }
    func testADeviceThatWasSetToAppleStaysOnAppleAndOtherOldPicksFollowTheServer() {
        for (old, appleOnly) in [("apple", true), ("hermes-edge", false), ("kokoro-local", false), ("omni-voice", false)] {
            let name = "ReplySpeechPreferencesTests.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: name)!
            defer { defaults.removePersistentDomain(forName: name) }
            defaults.set(old, forKey: "omni.replySpeech.provider")
            XCTAssertEqual(ReplySpeechPreferences(defaults: defaults).appleOnly, appleOnly, old)
        }
    }
    func testCancellationCancelsExactRemoteRequestAndCannotDeliverAudio() async {
        let service = Service(); await service.setHold()
        let sessionID = UUID().uuidString
        let provider = HermesReplySpeechProvider(service: service, sessionID: sessionID, voiceID: "a-voice", providerID: "an-engine", format: Self.mp3, diagnostic: { _ in })
        let task = Task { try await provider.render("A pending reply.") }
        for _ in 0..<1000 { if await service.waiting() { break }; await Task.yield() }
        let waiting = await service.waiting(); XCTAssertTrue(waiting)
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled speech must not return audio") } catch {}
        let requests = await service.requests; let cancelled = await service.cancelled
        XCTAssertEqual(cancelled.count, 1); XCTAssertEqual(cancelled.first?.0, sessionID)
        XCTAssertEqual(cancelled.first?.1, requests.first?.requestID)
    }
    func testBoundedPassagesPreserveAllUnicodeAndPunctuationExactly() {
        let text = String(repeating: "Alex, is $3.14 correct? 👨‍👩‍👧‍👦 Take your time.\n", count: 200)
        let chunks = ReplySpeechPassages.split(text)
        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertEqual(chunks.joined(), text)
        XCTAssertTrue(chunks.allSatisfy { !$0.isEmpty && $0.utf16.count <= 4000 })
        XCTAssertEqual(ReplySpeechPassages.split("short"), ["short"])
        let kokoroChunks = ReplySpeechPassages.split(text, maxCharacters: 160)
        XCTAssertEqual(kokoroChunks.joined(), text)
        XCTAssertTrue(kokoroChunks.allSatisfy { !$0.isEmpty && $0.utf16.count <= 160 })
    }
    func testNewInstallFollowsTheServerAndTheAppleOnlySwitchIsKeptOnTheDevice() {
        let name = "ReplySpeechPreferencesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("downloaded-premium", forKey: "omni.speech.voice")
        let preferences = ReplySpeechPreferences(defaults: defaults)
        XCTAssertFalse(preferences.appleOnly, "a new install speaks with the Omni voice")
        preferences.appleOnly = true
        XCTAssertTrue(ReplySpeechPreferences(defaults: defaults).appleOnly)
        XCTAssertEqual(defaults.string(forKey: "omni.speech.voice"), "downloaded-premium")
        preferences.appleOnly = false
        XCTAssertFalse(ReplySpeechPreferences(defaults: defaults).appleOnly, "turning it off is remembered, even with an old Apple pick saved")
        defaults.set("apple", forKey: "omni.replySpeech.provider")
        XCTAssertFalse(ReplySpeechPreferences(defaults: defaults).appleOnly)
    }
    private func engine(_ id: String, available: Bool = true, cloud: Bool = false, contentType: String? = "audio/mpeg", voices: [String] = ["one", "two"], reason: String? = nil) -> VoiceProvider {
        VoiceProvider(id: id, name: id.capitalized, available: available, reason: reason, cloud: cloud, defaultVoiceID: voices[0],
                      voices: voices.map { RemoteSpeechVoice(id: $0, name: $0.capitalized) }, maxCharacters: 300, maxAudioBytes: 1_048_576, contentType: contentType)
    }
    func testTheChainIsTheServersOrderKeepingEnginesThatAreUpAndPlayable() {
        let catalog = [engine("studio"), engine("kokoro"), engine("third", available: false, reason: "timeout")]
        let setting = OmniVoiceSetting(engineID: "kokoro", voiceID: "two", chosen: true, chain: [.engine("kokoro", voice: "two"), .engine("studio", voice: "one"), .engine("third", voice: "one"), .apple])
        let chain = OmniVoiceChain.engines(catalog, setting: setting)
        XCTAssertEqual(chain.map(\.engine.id), ["kokoro", "studio"], "the owner's choice first, then the next engine; one that is off is skipped")
        XCTAssertEqual(chain.map(\.voiceID), ["two", "one"])
        // The chosen engine is off: the next local engine speaks.
        let studioDown = [engine("studio", available: false, reason: "unreachable"), engine("kokoro")]
        let wantsStudio = OmniVoiceSetting(engineID: "studio", voiceID: "one", chain: [.engine("studio", voice: "one"), .engine("kokoro", voice: "one"), .apple])
        XCTAssertEqual(OmniVoiceChain.engines(studioDown, setting: wantsStudio).map(\.engine.id), ["kokoro"])
        // Everything off: no engine, so Apple on the device speaks.
        XCTAssertTrue(OmniVoiceChain.engines([engine("studio", available: false)], setting: wantsStudio).isEmpty)
        // A voice the engine no longer has falls back to its default; a step naming an unknown engine is dropped.
        let stale = OmniVoiceSetting(engineID: "studio", voiceID: "gone", chain: [.engine("studio", voice: "gone"), .engine("removed", voice: "x"), .apple])
        XCTAssertEqual(OmniVoiceChain.engines(catalog, setting: stale).map(\.voiceID), ["one"])
    }
    func testACloudEngineOrOneThisAppCannotPlayIsNeverUsed() {
        let catalog = [engine("cloud", cloud: true), engine("old-server", contentType: nil), engine("odd", contentType: "audio/ogg"), engine("kokoro")]
        XCTAssertEqual(OmniVoiceChain.engines(catalog, setting: nil).map(\.engine.id), ["kokoro"], "with an older server the catalog order is the chain")
        XCTAssertEqual(OmniVoiceChain.reasonText(catalog[0]), "Not offered: it would send text to a cloud service.")
        XCTAssertEqual(OmniVoiceChain.reasonText(catalog[1]), "Your server needs an update to use this voice.")
        XCTAssertEqual(OmniVoiceChain.reasonText(engine("x", available: false, reason: "not_installed")), "Not installed on your server.")
        XCTAssertEqual(OmniVoiceChain.reasonText(engine("x", available: false, reason: "something-new")), "Not working right now.")
    }
    func testNarrationCancellationStopsRemainingPassagesAndQueuedReplies() async {
        let work = ReplyNarrationWork()
        var gate: CheckedContinuation<Void, Never>?
        var rendered: [String] = []
        work.enqueue { current in
            rendered.append("first")
            await withCheckedContinuation { gate = $0 }
            guard current() else { return }
            rendered.append("second")
        }
        work.enqueue { _ in rendered.append("queued") }
        while gate == nil { await Task.yield() }
        work.cancel()
        gate?.resume(); gate = nil
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(rendered, ["first"])
        XCTAssertFalse(work.isBusy)
        work.enqueue { current in if current() { rendered.append("new turn") } }
        await work.wait()
        XCTAssertEqual(rendered, ["first", "new turn"])
    }

    func testSynthesisDiagnosticBoundariesDoNotContainNarrationOrIdentifiers() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "events.json")
        let log = VoiceEventLog(url: url)
        let provider = HermesReplySpeechProvider(service: Service(), sessionID: UUID().uuidString, voiceID: "aria", providerID: "an-engine", format: Self.mp3, diagnostic: log.record)
        _ = try await provider.render("Private narration fixture")
        await log.flush()
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["event"] as? String }, ["synthesisStarted", "synthesisFinished"])
        XCTAssertTrue(rows.allSatisfy { Set($0.keys) == ["at", "event"] })
    }

    func testRemoteCancellationIsClassifiedWithoutSuppressingFallbackOrLoggingDetails() async throws {
        let service = Service()
        let failure = PrismError.conflict(ServerFailure(status: 409, code: "voice_cancelled", detail: "Private detail", body: Data("Private response".utf8)))
        await service.setFailure(failure)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "events.json")
        let log = VoiceEventLog(url: url)
        let provider = HermesReplySpeechProvider(service: service, sessionID: "Private session", voiceID: "Private voice", providerID: "an-engine", format: Self.mp3, diagnostic: log.record)
        do { _ = try await provider.render("Private narration"); XCTFail("Remote failure must reach fallback caller") }
        catch { XCTAssertEqual(error as? PrismError, failure) }
        await log.flush()
        let data = try Data(contentsOf: url)
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["event"] as? String }, ["synthesisStarted", "synthesisFailed", "synthesisRemoteCancelled"])
        XCTAssertTrue(rows.allSatisfy { Set($0.keys) == ["at", "event"] })
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("Private"))
    }
    func testCoarseFailureCategoriesDoNotTreatEveryConflictAsCancellation() {
        let cases: [(Error, VoiceDiagnosticEvent)] = [
            (PrismError.conflict(ServerFailure(status: 409, code: "another_conflict", detail: nil, body: Data())), .synthesisOtherFailure),
            (PrismError.outcomeUnknown(OutcomeUnknown(status: 504, code: nil, reason: "private")), .synthesisTimeout),
            (PrismError.rejected(ServerFailure(status: 429, code: nil, detail: nil, body: Data())), .synthesisUnavailable),
            (PrismError.outcomeUnknown(OutcomeUnknown(status: 503, code: nil, reason: "private")), .synthesisUnavailable),
            (PrismError.unauthorized, .synthesisUnauthorized),
            (PrismError.decoding("private"), .synthesisInvalidAudio),
            (PrismError.invalidRequest("private"), .synthesisInvalidRequest),
            (PrismError.unreachable("private"), .synthesisTransportFailed),
            (URLError(.timedOut), .synthesisTimeout),
            (URLError(.networkConnectionLost), .synthesisTransportFailed)
        ]
        for (error, expected) in cases { XCTAssertEqual(SynthesisFailureDiagnostic.event(for: error), expected) }
    }
    func testLocalCancellationDoesNotEmitFailureDiagnostics() async throws {
        let service = Service(); await service.setHold()
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "events.json")
        let log = VoiceEventLog(url: url)
        let provider = HermesReplySpeechProvider(service: service, sessionID: UUID().uuidString, voiceID: "aria", providerID: "an-engine", format: Self.mp3, diagnostic: log.record)
        let task = Task { try await provider.render("Private pending narration") }
        for _ in 0..<1000 { if await service.waiting() { break }; await Task.yield() }
        let waiting = await service.waiting(); XCTAssertTrue(waiting)
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancellation must not return audio") } catch {}
        await log.flush()
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["event"] as? String }, ["synthesisStarted"])
    }


    // MARK: Streamed speech (Phase B)

    actor StreamService: HermesSpeechService {
        enum Answer { case pcm(PCMVoiceStream), encoded(Data), failure(Error) }
        var streamRequests: [VoiceSynthesisRequest] = []
        var synthesisRequests: [VoiceSynthesisRequest] = []
        let answer: Answer
        init(_ answer: Answer) { self.answer = answer }
        func voiceProviders() async throws -> VoiceProviderCatalog { throw CancellationError() }
        func streamVoice(_ request: VoiceSynthesisRequest) async throws -> VoiceAudio {
            streamRequests.append(request)
            switch answer {
            case .pcm(let stream): return .pcm(stream)
            case .encoded(let data): return .encoded(data)
            case .failure(let error): throw error
            }
        }
        func synthesizeVoice(_ request: VoiceSynthesisRequest) async throws -> Data {
            synthesisRequests.append(request); return Data([9, 9])
        }
        func cancelVoiceSynthesis(sessionID: String, requestID: String) async throws {}
    }
    final class Events: @unchecked Sendable {
        private let lock = NSLock(); private var list: [VoiceDiagnosticEvent] = []
        var all: [VoiceDiagnosticEvent] { lock.withLock { list } }
        func record(_ event: VoiceDiagnosticEvent) { lock.withLock { list.append(event) } }
    }
    private func streamingProvider(_ service: StreamService, _ events: Events, streams: Bool = true) -> HermesReplySpeechProvider {
        HermesReplySpeechProvider(service: service, sessionID: UUID().uuidString, voiceID: "omni", providerID: "omni-voice", format: Self.streaming, diagnostic: events.record, streams: streams)
    }

    func testStreamingProviderReturnsStreamedPCM() async throws {
        let recorder = CancelRecorder(), events = Events()
        let service = StreamService(.pcm(recorder.stream()))
        let result = try await streamingProvider(service, events).render("Hello.")
        guard case .streamedPCM(let stream) = result else { return XCTFail("Expected a streamed rendering") }
        XCTAssertEqual(stream.sampleRate, OmniVoiceStream.sampleRate)
        XCTAssertTrue(events.all.contains(.streamStarted))
        let streamed = await service.streamRequests, buffered = await service.synthesisRequests
        XCTAssertEqual(streamed.count, 1); XCTAssertEqual(streamed.first?.text, "Hello.")
        XCTAssertTrue(buffered.isEmpty, "synthesizeVoice is never called when the stream starts")
        XCTAssertEqual(recorder.count, 0)
    }

    func testStreamingProviderUsesEncodedAnswerWithoutSecondRequest() async throws {
        let events = Events()
        let service = StreamService(.encoded(Data([4, 5])))
        let result = try await streamingProvider(service, events).render("Hello.")
        guard case .encodedAudio(let data) = result else { return XCTFail("Expected encoded audio") }
        XCTAssertEqual(data, Data([4, 5]))
        XCTAssertTrue(events.all.contains(.streamFellBackToBuffered))
        let buffered = await service.synthesisRequests
        XCTAssertTrue(buffered.isEmpty)
    }

    func testStreamingProviderFallsBackOnOldServer() async throws {
        for failure in [PrismError.rejected(ServerFailure(status: 404, code: nil, detail: nil, body: Data())),
                        PrismError.rejected(ServerFailure(status: 405, code: nil, detail: nil, body: Data()))] as [Error] + [SpeechStreamUnsupported()] {
            let events = Events()
            let service = StreamService(.failure(failure))
            let result = try await streamingProvider(service, events).render("Hello.")
            guard case .encodedAudio(let data) = result else { return XCTFail("Expected buffered audio") }
            XCTAssertEqual(data, Data([9, 9]))
            let streamed = await service.streamRequests, buffered = await service.synthesisRequests
            XCTAssertEqual(buffered.count, 1)
            XCTAssertEqual(buffered.first?.requestID, streamed.first?.requestID, "The fallback keeps the requestID")
            XCTAssertEqual(events.all, [.synthesisStarted, .streamFellBackToBuffered, .synthesisFinished])
        }
    }

    func testStreamingProviderKeepsBusyAndHardErrors() async {
        let busy = PrismError.rejected(ServerFailure(status: 429, code: "voice_busy", detail: nil, body: Data()))
        let hard = PrismError.rejected(ServerFailure(status: 503, code: "voice_unavailable", detail: nil, body: Data()))
        for (failure, kind) in [(busy, SynthesisFailureKind.busy), (hard, .hard)] {
            let events = Events()
            let service = StreamService(.failure(failure))
            do { _ = try await streamingProvider(service, events).render("Hello."); XCTFail("The error must reach the caller") }
            catch {
                XCTAssertEqual(error as? PrismError, failure)
                XCTAssertEqual(SynthesisFailureKind.of(error), kind)
            }
            let buffered = await service.synthesisRequests
            XCTAssertTrue(buffered.isEmpty)
            XCTAssertEqual(events.all, [.synthesisStarted, .synthesisFailed, .synthesisUnavailable])
        }
    }

    func testStreamingOffNeverCallsStreamVoice() async throws {
        let events = Events()
        let service = StreamService(.encoded(Data([4, 5])))
        let result = try await streamingProvider(service, events, streams: false).render("Hello.")
        guard case .encodedAudio(let data) = result else { return XCTFail("Expected buffered audio") }
        XCTAssertEqual(data, Data([9, 9]))
        let streamed = await service.streamRequests, buffered = await service.synthesisRequests
        XCTAssertTrue(streamed.isEmpty); XCTAssertEqual(buffered.count, 1)
        XCTAssertEqual(events.all, [.synthesisStarted, .synthesisFinished])
    }

    func testStreamingAppliesOnlyToAnEngineWhoseStreamThisDevicePlays() async throws {
        // Decided by the catalog entry, never by the engine's id: any engine that streams at the player's rate streams.
        XCTAssertTrue(HermesReplySpeechProvider.playsStream(of: Self.streaming))
        XCTAssertFalse(HermesReplySpeechProvider.playsStream(of: Self.wav))
        XCTAssertFalse(HermesReplySpeechProvider.playsStream(of: VoiceEngineFormat(contentType: "audio/mpeg", maxCharacters: 300, maxAudioBytes: 1_048_576, streams: true, sampleRate: 16_000)!), "the player plays 24 kHz only: this engine is spoken from its buffered audio")
        let other = StreamService(.pcm(PCMVoiceStream(sampleRate: 24_000, chunks: AsyncThrowingStream { $0.finish() }, cancel: {})))
        let renamed = HermesReplySpeechProvider(service: other, sessionID: UUID().uuidString, voiceID: "v", providerID: "some-new-engine", format: Self.streaming, diagnostic: { _ in }, streams: true)
        if case .streamedPCM = try await renamed.render("Hello.") {} else { XCTFail("an engine with any id streams when its entry says so") }
        let service = StreamService(.encoded(Data([4, 5])))
        let provider = HermesReplySpeechProvider(service: service, sessionID: UUID().uuidString, voiceID: "af_heart", providerID: "kokoro-local", format: Self.wav, diagnostic: { _ in }, streams: true)
        _ = try await provider.render("Hello.")
        let streamed = await service.streamRequests
        XCTAssertTrue(streamed.isEmpty)
    }

    func testStreamsAudioDefaultsOffAndPersists() {
        let name = "ReplySpeechPreferencesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = ReplySpeechPreferences(defaults: defaults)
        XCTAssertFalse(preferences.streamsAudio)
        XCTAssertNil(defaults.object(forKey: "omni.voice.streamsAudio"), "The default is never written")
        preferences.streamsAudio = true
        XCTAssertTrue(defaults.bool(forKey: "omni.voice.streamsAudio"))
        XCTAssertTrue(ReplySpeechPreferences(defaults: defaults).streamsAudio)
        preferences.streamsAudio = false
        XCTAssertFalse(ReplySpeechPreferences(defaults: defaults).streamsAudio)
    }
}
