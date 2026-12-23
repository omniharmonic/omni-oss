import Foundation

/// Why the system refused to start the microphone's audio session. A fixed word for the
/// device-local voice log; the system's own error text and codes never leave this type.
public enum CaptureActivationReason: String, Sendable, Equatable {
    /// Something with priority holds audio: a phone or FaceTime call, Siri, dictation, another app recording.
    case insufficientPriority
    case cannotStartRecording
    case cannotStartPlaying
    /// The session was still being activated or released (a start right after a stop).
    case busy
    /// The app was not in the foreground when it asked.
    case notForeground
    case other
}

/// The microphone could not be started. Capture is fully torn down before this is thrown.
public struct CaptureActivationError: Error, LocalizedError, Sendable, Equatable {
    public let reason: CaptureActivationReason
    public init(reason: CaptureActivationReason) { self.reason = reason }
    /// What the owner reads in the voice panel: what is wrong and what to do.
    public var errorDescription: String? {
        switch reason {
        case .insufficientPriority:
            "The microphone is being used by something else (a call, Siri, dictation or another app). End that, then tap Resume."
        case .cannotStartRecording, .cannotStartPlaying, .busy, .other:
            "The microphone could not be started. Tap Resume to try again."
        case .notForeground:
            "Omni was not on screen when voice tried to start. Tap Resume."
        }
    }
}

/// Starts the capture audio session: tries, waits a moment and tries once more (the usual
/// failure is transient: the previous session is still being released, or a system sound holds
/// audio for an instant), and on a second failure releases the session before throwing, so a
/// failed start never leaves the microphone or its indicator on.
public enum CaptureSessionActivation {
    @MainActor public static func run(activate: () throws -> Void,
                                      release: () -> Void,
                                      retryDelay: Duration = .milliseconds(400),
                                      sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                                      retried: (@Sendable (CaptureActivationReason) -> Void)? = nil) async throws {
        do { try activate(); return }
        catch { retried?(classify(error)) }
        // The first attempt may have half-configured the session: release it before trying again.
        release()
        do { try await sleep(retryDelay) } catch { throw CancellationError() }
        do { try activate() }
        catch {
            release()
            throw CaptureActivationError(reason: classify(error))
        }
    }

    /// AVAudioSession's error codes (four-character codes), by value so this compiles and is tested on the Mac too.
    public static func classify(_ error: any Error) -> CaptureActivationReason {
        switch (error as NSError).code {
        case 561_017_449: .insufficientPriority   // '!pri'
        case 561_145_187: .cannotStartRecording   // '!rec'
        case 561_015_905: .cannotStartPlaying     // '!pla'
        case 560_030_580: .busy                   // '!act'
        case 560_557_684: .notForeground          // '!int' cannotInterruptOthers: asked from the background
        default: .other
        }
    }
}
