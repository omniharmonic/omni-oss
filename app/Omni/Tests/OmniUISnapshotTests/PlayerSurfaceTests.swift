#if os(macOS)
import AVKit
@testable import OmniUI
import SwiftUI
import XCTest

/// A video in a thread draws on the Mac with AppKit's player. (The crash this guards against
/// only shows in a Release app that lacks AVKit; `Scripts/check-release.sh` checks that.)
@MainActor
final class PlayerSurfaceTests: XCTestCase {
    func testAVideoDrawsOnTheMacWithAnAppKitPlayer() {
        let player = AVPlayer()
        let host = NSHostingView(rootView: PlayerSurface(player: player).frame(width: 320, height: 180))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 180), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        host.display()

        let playerView = Self.find(AVPlayerView.self, in: host)
        XCTAssertNotNil(playerView, "the video is drawn by AppKit's AVPlayerView")
        XCTAssertTrue(playerView?.player === player)
    }

    private static func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for sub in view.subviews { if let match = find(type, in: sub) { return match } }
        return nil
    }
}
#endif
