@preconcurrency import AVFoundation
import OmniClient

/// Output-only playback for streamed Omni voice when no duplex (echo-cancelled)
/// engine is active. Buffers are Float32 mono at the stream's 24 kHz.
/// What a streamed passage plays into. The app's player is `StreamedSpeechPlayer`; tests use a fake.
@MainActor protocol StreamedSpeechSink: AnyObject {
    /// Stops whatever it holds and starts fresh; buffers scheduled before are gone and their callbacks never count.
    func restart() throws
    /// `completion` runs (on any thread) once the buffer has been heard.
    func schedule(_ buffer: AVAudioPCMBuffer, completion: @escaping @Sendable () -> Void)
    /// Runs when the audio engine stopped or was reconfigured under the player (a route change,
    /// an interruption): what it held will not be heard.
    var engineChanged: (@MainActor () -> Void)? { get set }
}

@MainActor final class StreamedSpeechPlayer: StreamedSpeechSink {
    var engineChanged: (@MainActor () -> Void)?
    private var observer: (any NSObjectProtocol)?
    static let format = AVAudioFormat(standardFormatWithSampleRate: Double(OmniVoiceStream.sampleRate), channels: 1)!
    private var engine: AVAudioEngine?
    private var node: AVAudioPlayerNode?

    var isRunning: Bool { engine?.isRunning ?? false }

    /// Attaches a player node to its own engine and starts it. No effect when running.
    func start() throws {
        if isRunning { return }
        stop()
        #if os(iOS)
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try AVAudioSession.sharedInstance().setActive(true)
        #endif
        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: Self.format)
        engine.prepare()
        try engine.start()
        node.play()
        self.engine = engine; self.node = node
        // The system stops the engine when the output route or format changes. Nothing tells the
        // player node's queue, so say so: whoever is playing puts its unheard audio back.
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.engineChanged?() }
        }
    }
    func restart() throws { stop(); try start() }

    /// `completion` runs on an audio thread once the buffer has been heard.
    func schedule(_ buffer: AVAudioPCMBuffer, completion: @escaping @Sendable () -> Void) {
        guard let node else { return }
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack, completionHandler: Self.callback(completion))
        if !node.isPlaying { node.play() }
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer); self.observer = nil }
        node?.stop(); engine?.stop()
        if let node, let engine { engine.detach(node) }
        node = nil; engine = nil
    }

    nonisolated private static func callback(_ completion: @escaping @Sendable () -> Void) -> @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void {
        { _ in completion() }
    }

    /// Float32 mono buffer at the stream rate, or nil for no samples.
    static func buffer(_ samples: [Float]) -> AVAudioPCMBuffer? {
        guard !samples.isEmpty, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { return nil }
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        return buffer
    }
}
