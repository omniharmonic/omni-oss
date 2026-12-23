#if os(macOS)
import AVFoundation
@testable import OmniCore
@testable import OmniUI
import SwiftUI
import XCTest

/// Music and speech Omni saved play inline: the row loads the sound's length and draws a
/// play button, the title and the times (2026-12-20: `[♪ …]` links opened Finder's "-50").
@MainActor
final class InlineAudioTests: XCTestCase {
    /// One second of a 440 Hz tone as 16-bit mono WAV.
    static func tone(seconds: Double = 1, rate: Int = 8000) -> Data {
        let count = Int(Double(rate) * seconds)
        var pcm = Data(capacity: count * 2)
        for i in 0..<count {
            var sample = Int16(sin(Double(i) * 2 * .pi * 440 / Double(rate)) * 8000).littleEndian
            withUnsafeBytes(of: &sample) { pcm.append(contentsOf: $0) }
        }
        func le32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        func le16(_ v: UInt16) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        var wav = Data("RIFF".utf8) + le32(UInt32(36 + pcm.count)) + Data("WAVEfmt ".utf8)
        wav += le32(16) + le16(1) + le16(1) + le32(UInt32(rate)) + le32(UInt32(rate * 2)) + le16(2) + le16(16)
        wav += Data("data".utf8) + le32(UInt32(pcm.count)) + pcm
        return wav
    }

    func testPlaybackReadsTheLengthAndStartsPaused() async throws {
        let written = await TemporaryMediaFile.write(Self.tone(), fileExtension: "wav")
        let file = try XCTUnwrap(written)
        let playback = InlineAudio.Playback(file: file)
        await playback.loadDuration()
        XCTAssertEqual(playback.duration, 1, accuracy: 0.05)
        XCTAssertFalse(playback.isPlaying)
        XCTAssertEqual(InlineAudio.clock(0), "0:00")
        XCTAssertEqual(InlineAudio.clock(75.9), "1:15")
    }

    /// Drawn the way `MacSnapshotTests.draw` does it (a real, transparent window behind
    /// everything), in light and dark. `OMNI_AUDIO_ROW_PNG=<path>` writes the pictures.
    func testTheRowDraws() async throws {
        for dark in [false, true] {
            let view = InlineAudio(data: Self.tone(), fileName: "Guitar clip.wav", alt: "Guitar clip — gentle acoustic (MiniMax Music 3)")
                .padding(12).frame(width: 460, height: 100, alignment: .topLeading)
            let window = NSWindow(contentRect: CGRect(x: -20000, y: -20000, width: 460, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let host = NSHostingController(rootView: view)
            host.sizingOptions = []
            window.contentViewController = host
            window.setContentSize(CGSize(width: 460, height: 100))
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.orderBack(nil)
            try await Task.sleep(for: .milliseconds(900))
            let target = try XCTUnwrap(window.contentView?.superview ?? window.contentView)
            target.layoutSubtreeIfNeeded()
            XCTAssertGreaterThanOrEqual(target.bounds.height, 100)
            if let out = ProcessInfo.processInfo.environment["OMNI_AUDIO_ROW_PNG"] {
                let bounds = target.bounds
                let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * 2), pixelsHigh: Int(bounds.height * 2), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                bitmap.size = bounds.size
                target.cacheDisplay(in: bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out.replacingOccurrences(of: ".png", with: dark ? "-dark.png" : "-light.png")))
            }
            window.contentViewController = nil
            window.close()
        }
    }
}
#endif
