import Foundation
import Observation
import OmniClient
import PrismTransport

/// Optional authenticated synthesis capability. No microphone audio is sent.
public protocol HermesSpeechService: Sendable {
    var speechServiceIdentity: ObjectIdentifier { get }
    func voiceProviders() async throws -> VoiceProviderCatalog
    func synthesizeVoice(_ request: VoiceSynthesisRequest) async throws -> Data
    func cancelVoiceSynthesis(sessionID: String, requestID: String) async throws
    /// Streamed synthesis, for an engine whose catalog entry says it streams. Adapters without it
    /// inherit the default, which throws `SpeechStreamUnsupported` so callers use `synthesizeVoice`.
    func streamVoice(_ request: VoiceSynthesisRequest) async throws -> VoiceAudio
    /// Choose the engine and voice that power the Omni voice on every device (nil = the server's default).
    func setOmniVoice(engineID: String?, voiceID: String?) async throws -> OmniVoiceSetting
}
/// Thrown by services that cannot change the Omni voice (fakes, older adapters).
public struct OmniVoiceSettingUnsupported: Error, Sendable { public init() {} }
/// Thrown by services that cannot stream; the provider falls back to buffered speech.
public struct SpeechStreamUnsupported: Error, Sendable { public init() {} }
public extension HermesSpeechService {
    func streamVoice(_ request: VoiceSynthesisRequest) async throws -> VoiceAudio { throw SpeechStreamUnsupported() }
    func setOmniVoice(engineID: String?, voiceID: String?) async throws -> OmniVoiceSetting { throw OmniVoiceSettingUnsupported() }
    /// Reference adapters retain their identity; value adapters should expose
    /// the identity of their stable authenticated transport.
    var speechServiceIdentity: ObjectIdentifier { ObjectIdentifier(self as AnyObject) }
}
extension LiveOmniService: HermesSpeechService {
    public var speechServiceIdentity: ObjectIdentifier { ObjectIdentifier(client.transport) }
    public func voiceProviders() async throws -> VoiceProviderCatalog { try await client.voiceProviders() }
    public func synthesizeVoice(_ request: VoiceSynthesisRequest) async throws -> Data { try await client.synthesizeVoice(request) }
    public func cancelVoiceSynthesis(sessionID: String, requestID: String) async throws { try await client.cancelVoiceSynthesis(sessionID: sessionID, requestID: requestID) }
    public func streamVoice(_ request: VoiceSynthesisRequest) async throws -> VoiceAudio { try await client.streamVoice(request) }
    public func setOmniVoice(engineID: String?, voiceID: String?) async throws -> OmniVoiceSetting { try await client.setOmniVoice(engineID: engineID, voiceID: voiceID) }
}

public enum ReplySpeechRendering: Sendable {
    case systemVoice(String)
    case encodedAudio(Data)
    /// Live mono s16le PCM from the Studio. Whoever drops it unplayed calls `discard()`.
    case streamedPCM(PCMVoiceStream)
    /// Releases a stream that will not be played. No effect on other renderings.
    public func discard() {
        if case .streamedPCM(let stream) = self { stream.cancel() }
    }
}
/// A new local model adapter can implement this seam without changing sessions or playback.
/// Local Apple and authenticated paired-server adapters share playback ownership.
public protocol ReplySpeechProvider: Sendable {
    func render(_ text: String) async throws -> ReplySpeechRendering
}
public struct AppleReplySpeechProvider: ReplySpeechProvider {
    public init() {}
    public func render(_ text: String) async throws -> ReplySpeechRendering { try Task.checkCancellation(); return .systemVoice(text) }
}
public struct HermesReplySpeechProvider: ReplySpeechProvider {
    private let providerID: String
    private let format: VoiceEngineFormat
    private let service: any HermesSpeechService
    private let sessionID: String
    private let voiceID: String
    private let diagnostic: @Sendable (VoiceDiagnosticEvent) -> Void
    private let streams: Bool
    /// `format` is the engine's catalog entry: its audio type, limits and whether it streams.
    /// `streams` asks for streamed PCM; it applies only when the engine streams audio this
    /// device's player accepts. Off, rendering is buffered.
    public init(service: any HermesSpeechService, sessionID: String, voiceID: String, providerID: String, format: VoiceEngineFormat, diagnostic: @escaping @Sendable (VoiceDiagnosticEvent) -> Void = VoiceDiagnostics.record, streams: Bool = false) {
        self.providerID = providerID; self.format = format; self.service = service; self.sessionID = sessionID; self.voiceID = voiceID; self.diagnostic = diagnostic
        self.streams = streams && Self.playsStream(of: format)
    }
    /// Whether this device's player can play the engine's stream (it plays one sample rate).
    public static func playsStream(of format: VoiceEngineFormat) -> Bool {
        format.streams && format.sampleRate == OmniVoiceStream.sampleRate && format.maxStreamBytes <= OmniVoiceStream.maxBytes
    }
    public func render(_ text: String) async throws -> ReplySpeechRendering {
        let requestID = UUID().uuidString
        let request = VoiceSynthesisRequest(sessionID: sessionID, requestID: requestID, providerID: providerID, voiceID: voiceID, text: text, format: format)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            diagnostic(.synthesisStarted)
            do {
                if streams, let rendering = try await stream(request) { return rendering }
                let data = try await service.synthesizeVoice(request)
                try Task.checkCancellation()
                diagnostic(.synthesisFinished)
                return .encodedAudio(data)
            } catch {
                if !Task.isCancelled, !(error is CancellationError) {
                    diagnostic(.synthesisFailed)
                    diagnostic(SynthesisFailureDiagnostic.event(for: error))
                }
                throw error
            }
        } onCancel: {
            Task { try? await service.cancelVoiceSynthesis(sessionID: sessionID, requestID: requestID) }
        }
    }
    /// The streamed attempt. Nil means "use the buffered route with the same
    /// request": an old server (404/405) or a service that cannot stream. Any
    /// other error is rethrown, so busy/hard/transient handling is unchanged.
    private func stream(_ request: VoiceSynthesisRequest) async throws -> ReplySpeechRendering? {
        let audio: VoiceAudio
        do { audio = try await service.streamVoice(request) }
        catch where Self.streamUnavailable(error) && !Task.isCancelled {
            diagnostic(.streamFellBackToBuffered)
            return nil
        }
        switch audio {
        case .pcm(let stream):
            if Task.isCancelled { stream.cancel(); throw CancellationError() }
            diagnostic(.streamStarted)
            return .streamedPCM(stream)
        case .encoded(let data):
            try Task.checkCancellation()
            diagnostic(.streamFellBackToBuffered)
            diagnostic(.synthesisFinished)
            return .encodedAudio(data)
        }
    }
    private static func streamUnavailable(_ error: Error) -> Bool {
        if error is SpeechStreamUnsupported { return true }
        if let error = error as? PrismError, let status = error.httpStatus { return status == 404 || status == 405 }
        return false
    }
}
/// Only fixed categories reach the event trace. Server details, raw errors and
/// response bodies are never recorded. A remote cancellation remains a failure
/// when this task is still active, allowing the caller to deliver its fallback.
enum SynthesisFailureDiagnostic {
    static func event(for error: Error) -> VoiceDiagnosticEvent {
        if let error = error as? PrismError {
            if error.httpStatus == 409, error.serverCode == "voice_cancelled" { return .synthesisRemoteCancelled }
            if error.httpStatus == 408 || error.httpStatus == 504 { return .synthesisTimeout }
            if error.httpStatus == 429 || error.httpStatus == 503 { return .synthesisUnavailable }
            switch error {
            case .notSignedIn, .signedOut, .unauthorized, .forbidden: return .synthesisUnauthorized
            case .decoding: return .synthesisInvalidAudio
            case .invalidRequest, .rejected: return .synthesisInvalidRequest
            case .unreachable: return .synthesisTransportFailed
            case .outcomeUnknown(let outcome): return outcome.status == nil ? .synthesisTransportFailed : .synthesisOtherFailure
            default: return .synthesisOtherFailure
            }
        }
        if let error = error as? URLError {
            return error.code == .timedOut ? .synthesisTimeout : .synthesisTransportFailed
        }
        return .synthesisOtherFailure
    }
}
/// How narration reacts to a failed synthesis. `busy` (429 `voice_busy`, the
/// per-device in-flight limit) is retried once. `hard` means the voice is gone
/// for now (503 `voice_unavailable`, unauthorized, unreachable, invalid audio), so
/// the rest of the turn uses Apple. Anything else falls back for that passage only.
public enum SynthesisFailureKind: Sendable, Equatable {
    case busy, hard, transient
    public static func of(_ error: Error) -> SynthesisFailureKind {
        if let error = error as? PrismError {
            if error.httpStatus == 429 { return error.serverCode == "voice_busy" ? .busy : .transient }
            if error.httpStatus == 503, error.serverCode == "voice_unavailable" { return .hard }
            switch error {
            case .notSignedIn, .signedOut, .unauthorized, .forbidden, .unreachable, .decoding: return .hard
            default: return .transient
            }
        }
        if let error = error as? URLError {
            switch error.code {
            case .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed: return .hard
            default: return .transient
            }
        }
        return .transient
    }
}

/// What this DEVICE decides about reply speech. Which engine and voice speak is one server
/// setting for every device ("Omni voice is powered by…"), not kept here.
@MainActor @Observable public final class ReplySpeechPreferences {
    /// Speak with this device's Apple voice only; no reply text is sent for speech.
    public var appleOnly: Bool { didSet { defaults.set(appleOnly, forKey: "omni.replySpeech.appleOnly") } }
    /// Experimental streamed speech, for an engine that streams. Off by default; off, the stream route is never called.
    public var streamsAudio: Bool { didSet { defaults.set(streamsAudio, forKey: "omni.voice.streamsAudio") } }
    private let defaults: UserDefaults
    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // Before the server setting, each device saved its own provider. A device that was set to
        // Apple keeps speaking with Apple; any other saved pick now follows the server's Omni voice.
        if defaults.object(forKey: "omni.replySpeech.appleOnly") == nil, defaults.string(forKey: "omni.replySpeech.provider") == "apple" {
            defaults.set(true, forKey: "omni.replySpeech.appleOnly")
        }
        appleOnly = defaults.bool(forKey: "omni.replySpeech.appleOnly")
        streamsAudio = defaults.bool(forKey: "omni.voice.streamsAudio")
    }
}
/// One engine of the fallback chain with the voice it would speak in.
public struct VoiceChainEngine: Sendable {
    public let engine: VoiceProvider
    public let voiceID: String
    public let format: VoiceEngineFormat
    public init(engine: VoiceProvider, voiceID: String, format: VoiceEngineFormat) { self.engine = engine; self.voiceID = voiceID; self.format = format }
}
public enum OmniVoiceChain {
    /// The engines to try, in order, before Apple on this device: the server's chain, keeping
    /// only engines that are available now and whose audio this app can play. With an older
    /// server (no chain) the catalog's own order and each engine's default voice are used.
    /// A cloud engine is never used, whatever a server says.
    public static func engines(_ catalog: [VoiceProvider], setting: OmniVoiceSetting?) -> [VoiceChainEngine] {
        let steps: [VoiceChainStep] = setting?.chain ?? catalog.map { .engine($0.id, voice: $0.defaultVoiceID) }
        var seen = Set<String>()
        return steps.compactMap { step in
            guard step.kind == "engine", let id = step.engineID, seen.insert(id).inserted,
                  let engine = catalog.first(where: { $0.id == id }), engine.available, !engine.cloud, let format = engine.format else { return nil }
            let voice = engine.voices.first { $0.id == step.voiceID }?.id ?? engine.defaultVoiceID
            return VoiceChainEngine(engine: engine, voiceID: voice, format: format)
        }
    }
    /// Why an engine cannot be used, in plain words.
    public static func reasonText(_ engine: VoiceProvider) -> String {
        if engine.cloud { return "Not offered: it would send text to a cloud service." }
        if engine.contentType == nil { return "Your server needs an update to use this voice." }
        if engine.format == nil { return "This app cannot play this voice's audio." }
        switch engine.reason {
        case "not_configured": return "Not set up on your server."
        case "not_installed": return "Not installed on your server."
        case "starting": return "Starting up. Try again in a moment."
        case "timeout": return "Busy or slow to answer right now."
        case "unreachable": return "Cannot be reached right now."
        case "unauthorized": return "Your server is not allowed to use it (check its token)."
        default: return "Not working right now."
        }
    }
    public static func locationText(_ engine: VoiceProvider) -> String {
        engine.location == "studio" ? "your Mac Studio" : "your paired server"
    }
}
