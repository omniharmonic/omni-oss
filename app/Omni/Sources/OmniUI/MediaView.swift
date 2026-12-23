import AVKit
import CoreTransferable
import ImageIO
import OmniCore
import SwiftUI
import UniformTypeIdentifiers

extension EnvironmentValues {
    /// Loads `/api/attachments/:id` with the device bearer (the session's service). Nil in
    /// previews and samples: media then says it can't be loaded.
    @Entry var attachmentService: (any AttachmentService)? = nil
}

/// A picture, video or sound Omni saved into the vault, drawn in its answer. The markdown's form is a
/// hint; what is drawn follows the type the server sends: a picture (tap for full size, with
/// Share), a video (plays inline), a sound (an inline player row), or a plain row with the title and Share. Bytes come only
/// through ``AttachmentService`` (bearer, configured origin, no redirects) — never `AsyncImage`.
struct MediaView: View {
    let attachmentID: String
    let alt: String
    let kind: MediaKind
    @Environment(\.attachmentService) private var service
    @State private var loader: MediaLoader

    init(attachmentID: String, alt: String, kind: MediaKind) {
        self.attachmentID = attachmentID
        self.alt = alt
        self.kind = kind
        // Reads the in-memory cache, so a picture seen before is drawn at once while scrolling.
        _loader = State(initialValue: MediaLoader(attachmentID: attachmentID, alt: alt, kind: kind, service: nil))
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .task(id: attachmentID) {
                // Belt and braces with `.id(attachmentID)` at the call site.
                loader = MediaLoader.matching(loader, attachmentID: attachmentID, alt: alt, kind: kind, service: service)
                loader.service = service
                await loader.load()
            }
    }

    @ViewBuilder private var content: some View {
        switch loader.state {
        case .loading:
            RoundedRectangle(cornerRadius: 10)
                .fill(.quaternary.opacity(0.5))
                .frame(maxWidth: Self.maxWidth)
                .frame(height: kind == .audio ? InlineAudio.height : 180)
                .overlay { ProgressView() }
                .accessibilityElement()
                .accessibilityLabel(loadingLabel)
        case .image(let data):
            InlinePicture(data: data, loader: loader)
        case .video(let data, let mime):
            InlineVideo(data: data, fileName: loader.fileName(mime: mime), alt: alt)
        case .audio(let data, let mime):
            InlineAudio(data: data, fileName: loader.fileName(mime: mime), alt: alt)
        case .other(let data, let mime):
            AttachmentRow(file: MediaFile(data: data, name: loader.fileName(mime: mime)), alt: alt)
        case .missing:
            Label(loader.missingMessage, systemImage: missingSymbol)
                .foregroundStyle(Color.quietText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("media.missing")
        case .failed(let message):
            VStack(alignment: .leading, spacing: 6) {
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(Color.quietText)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Try Again") { Task { await loader.load() } }
            }
        }
    }

    static let maxWidth: CGFloat = 420

    private var loadingLabel: String {
        switch kind {
        case .image: "Loading picture: \(alt)"
        case .video: "Loading video: \(alt)"
        case .audio: "Loading audio: \(alt)"
        }
    }

    private var missingSymbol: String {
        switch kind {
        case .image: "photo.badge.exclamationmark"
        case .video: "video.slash"
        case .audio: "speaker.slash"
        }
    }
}

/// The bytes as a file to share (and, on the Mac, save) under the answer's title.
struct MediaFile: Transferable {
    let data: Data
    let name: String

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .data) { $0.data }
            .suggestedFileName { $0.name }
    }
}

/// Decodes off the main thread, downsampled to `maxPixels` on the long side (EXIF rotation
/// applied). Nil when the bytes are not a picture ImageIO can read.
private func decodeImage(_ data: Data, maxPixels: Int) async -> CGImage? {
    await Task.detached(priority: .userInitiated) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }.value
}

private struct InlinePicture: View {
    let data: Data
    let loader: MediaLoader
    @State private var image: CGImage?
    @State private var mime = "application/octet-stream"
    @State private var undecodable = false
    @State private var showingFull = false

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: MediaView.maxWidth, maxHeight: MediaView.maxWidth, alignment: .leading)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .contentShape(Rectangle())
                    .onTapGesture { showingFull = true }
                    .accessibilityElement()
                    .accessibilityLabel(loader.alt)
                    .accessibilityAddTraits([.isImage, .isButton])
                    .accessibilityHint("Opens full size")
                    .accessibilityAction { showingFull = true }
                    .contextMenu {
                        ShareLink(item: file, preview: SharePreview(loader.alt))
                    }
            } else if undecodable {
                AttachmentRow(file: file, alt: loader.alt)
            } else {
                RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.5))
                    .frame(maxWidth: MediaView.maxWidth).frame(height: 180)
                    .accessibilityHidden(true)
            }
        }
        .task(id: data) {
            let bytes = data
            mime = await Task.detached { sniffMime(bytes) }.value
            image = await decodeImage(data, maxPixels: 1600)
            undecodable = image == nil
        }
        #if os(iOS)
        .fullScreenCover(isPresented: $showingFull) { FullPicture(data: data, file: file, alt: loader.alt) }
        #else
        .sheet(isPresented: $showingFull) { FullPicture(data: data, file: file, alt: loader.alt).frame(minWidth: 560, minHeight: 420) }
        #endif
    }

    private var file: MediaFile { MediaFile(data: data, name: loader.fileName(mime: mime)) }
}

/// The cache keeps the server's type; the picture views only have the bytes, so read it back. Called once per
/// load from the decode task, never from `body`.
private func sniffMime(_ data: Data) -> String {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil), let type = CGImageSourceGetType(source),
          let mime = UTType(type as String)?.preferredMIMEType else { return "application/octet-stream" }
    return mime
}

/// Full size, with Share. Pinch (iOS) or the window (Mac) to look closer.
private struct FullPicture: View {
    let data: Data
    let file: MediaFile
    let alt: String
    @Environment(\.dismiss) private var dismiss
    @State private var image: CGImage?

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFit()
                        .accessibilityLabel(alt)
                } else {
                    ProgressView().tint(.white)
                }
            }
            .navigationTitle(alt)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.visible, for: .navigationBar)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    ShareLink(item: file, preview: SharePreview(alt)) { Label("Share", systemImage: "square.and.arrow.up") }
                }
            }
        }
        .task { image = await decodeImage(data, maxPixels: 4096) }
    }
}

/// Plays from a temporary file (AVPlayer needs a URL; the server's URL needs the bearer). The
/// file belongs to this view's state (`TemporaryMediaFile` deletes it when let go), not to
/// `onDisappear`, which also fires when the player goes full screen on iOS. It pauses when
/// scrolled out of view or when its thread closes (`PlaybackGate`).
private struct InlineVideo: View {
    let data: Data
    let fileName: String
    let alt: String
    @State private var playback: Playback?

    /// The player, its file and its pause gate, released together.
    @MainActor final class Playback {
        let file: TemporaryMediaFile
        let player: AVPlayer
        let gate: PlaybackGate
        init(file: TemporaryMediaFile) {
            self.file = file
            let player = AVPlayer(url: file.url)
            self.player = player
            self.gate = PlaybackGate { [weak player] in player?.pause() }
        }
        isolated deinit { player.pause() }
    }

    var body: some View {
        ZStack {
            if let playback {
                PlayerSurface(player: playback.player)
            } else {
                Color.black.overlay { ProgressView().tint(.white) }
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .frame(maxWidth: MediaView.maxWidth)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .accessibilityLabel("Video: \(alt)")
        .contextMenu { ShareLink(item: MediaFile(data: data, name: fileName), preview: SharePreview(alt)) }
        // Scrolled out of the thread: pause (not on `onDisappear`, which also fires for the
        // player's own full-screen presentation on iOS). Closing the thread pauses through
        // `ThreadModel.close` → `PlaybackGate.pauseAll`.
        .onScrollVisibilityChange(threshold: 0.2) { visible in playback?.gate.visibilityChanged(visible) }
        .task(id: data) {
            playback = nil
            guard let file = await TemporaryMediaFile.write(data, fileExtension: (fileName as NSString).pathExtension) else { return }
            guard !Task.isCancelled else { return }  // `file` is let go here and removes itself
            playback = Playback(file: file)
        }
    }
}

/// The video surface. On macOS this wraps AppKit's `AVPlayerView` directly. SwiftUI's
/// `VideoPlayer` lives in `_AVKit_SwiftUI`, whose classes are built on AVKit's: when the app
/// did not link AVKit itself, opening a thread with a video aborted (2026-11-29). Naming
/// `AVPlayerView` here, and `linkedFramework("AVKit")` in Package.swift, keep AVKit linked;
/// `Scripts/check-release.sh` checks the Release binary. iOS keeps `VideoPlayer`, whose
/// full-screen presentation the pause rules above rely on.
struct PlayerSurface: View {
    let player: AVPlayer

    var body: some View {
        #if os(macOS)
        MacPlayerView(player: player)
        #else
        VideoPlayer(player: player)
        #endif
    }
}

#if os(macOS)
private struct MacPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.allowsPictureInPicturePlayback = false
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player = nil
    }
}
#endif

/// Music or speech Omni saved: play/pause, the title, a scrubber and the times. Plays from a
/// temporary file like ``InlineVideo`` (the server's URL needs the bearer) and pauses on the same
/// rules: scrolled out of view, or its thread closed (`PlaybackGate`). Share is in the context menu.
struct InlineAudio: View {
    let data: Data
    let fileName: String
    let alt: String
    @State private var playback: Playback?
    @State private var scrubbing: Double?

    static let height: CGFloat = 64

    /// The player, its file, its pause gate and what the row shows, released together.
    @MainActor @Observable final class Playback {
        @ObservationIgnored let file: TemporaryMediaFile
        @ObservationIgnored let player: AVPlayer
        @ObservationIgnored let gate: PlaybackGate
        @ObservationIgnored private var timeObserver: Any?
        @ObservationIgnored private var endObserver: NSObjectProtocol?
        private(set) var isPlaying = false
        private(set) var elapsed: Double = 0
        private(set) var duration: Double = 0

        init(file: TemporaryMediaFile) {
            self.file = file
            let player = AVPlayer(url: file.url)
            self.player = player
            self.gate = PlaybackGate { [weak player] in player?.pause() }
            timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) { [weak self] time in
                MainActor.assumeIsolated { self?.tick(time) }
            }
            endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: player.currentItem, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.finished() }
            }
        }

        isolated deinit {
            player.pause()
            if let timeObserver { player.removeTimeObserver(timeObserver) }
            if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        }

        func loadDuration() async {
            guard let asset = player.currentItem?.asset, let time = try? await asset.load(.duration), time.isNumeric else { return }
            duration = max(0, time.seconds)
        }

        func toggle() {
            if player.timeControlStatus == .paused {
                if duration > 0, elapsed >= duration - 0.05 { seek(to: 0) }
                #if os(iOS)
                // Heard with the ring switch on silent, like any player the user starts. Voice
                // conversations set their own category when they start.
                try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
                try? AVAudioSession.sharedInstance().setActive(true)
                #endif
                player.play()
            } else {
                player.pause()
            }
            isPlaying = player.timeControlStatus != .paused
        }

        func seek(to seconds: Double) {
            elapsed = seconds
            player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }

        private func tick(_ time: CMTime) {
            if time.isNumeric { elapsed = time.seconds }
            isPlaying = player.timeControlStatus != .paused
        }

        private func finished() {
            isPlaying = false
            if duration > 0 { elapsed = duration }
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Button {
                playback?.toggle()
            } label: {
                Image(systemName: playback?.isPlaying == true ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 34))
                    .symbolRenderingMode(.hierarchical)
            }
            .buttonStyle(.pressable)
            .disabled(playback == nil)
            .accessibilityLabel(playback?.isPlaying == true ? "Pause \(alt)" : "Play \(alt)")
            .accessibilityIdentifier("media.audio.toggle")

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Image(systemName: "waveform").foregroundStyle(Color.quietText).accessibilityHidden(true)
                    Text(alt).lineLimit(1).truncationMode(.tail)
                }
                if let playback, playback.duration > 0 {
                    HStack(spacing: 8) {
                        Slider(value: Binding(get: { scrubbing ?? playback.elapsed },
                                              set: { scrubbing = $0 }),
                               in: 0...playback.duration) { editing in
                            if !editing, let target = scrubbing { playback.seek(to: target); scrubbing = nil }
                        }
                        .controlSize(.mini)
                        .accessibilityLabel("Position")
                        Text("\(Self.clock(scrubbing ?? playback.elapsed)) / \(Self.clock(playback.duration))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Color.quietText)
                            .fixedSize()
                    }
                } else {
                    ProgressView().controlSize(.small)
                }
            }
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: MediaView.maxWidth, minHeight: Self.height, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Audio: \(alt)")
        .contextMenu { ShareLink(item: MediaFile(data: data, name: fileName), preview: SharePreview(alt)) }
        .onScrollVisibilityChange(threshold: 0.2) { visible in playback?.gate.visibilityChanged(visible) }
        .task(id: data) {
            playback = nil
            guard let file = await TemporaryMediaFile.write(data, fileExtension: (fileName as NSString).pathExtension) else { return }
            guard !Task.isCancelled else { return }
            let next = Playback(file: file)
            playback = next
            await next.loadDuration()
        }
    }

    /// `m:ss`.
    static func clock(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// A type that is neither a picture nor a playable video or sound: its title and Share.
private struct AttachmentRow: View {
    let file: MediaFile
    let alt: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc").foregroundStyle(Color.quietText).accessibilityHidden(true)
            Text(alt).lineLimit(2)
            Spacer(minLength: 8)
            ShareLink(item: file, preview: SharePreview(alt)) { Text("Open") }
        }
        .padding(10)
        .frame(maxWidth: MediaView.maxWidth, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }
}
