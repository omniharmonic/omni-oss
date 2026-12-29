@testable import OmniUI
import SwiftUI
import XCTest

final class TranscriptFollowTests: XCTestCase {
    private func spot(_ bottom: CGFloat, of end: CGFloat, height: CGFloat = 600) -> ScrollSpot {
        ScrollSpot(bottom: bottom, end: end, height: height)
    }

    func testAGrowingAnswerIsFollowed() {
        var follow = TranscriptFollow()
        follow.moved(from: spot(1000, of: 1000), to: spot(1000, of: 1300), byReader: false)
        XCTAssertTrue(follow.following, "the end moved away; nobody scrolled")
    }

    func testScrollingUpStopsFollowingEvenWhileTheAnswerGrows() {
        var follow = TranscriptFollow()
        follow.moved(from: spot(1000, of: 1000), to: spot(900, of: 1020), byReader: true)
        XCTAssertFalse(follow.following)
        follow.moved(from: spot(900, of: 1020), to: spot(900, of: 1400), byReader: false)
        XCTAssertFalse(follow.following, "what is being read stays still")
        follow.moved(from: spot(900, of: 1400), to: spot(1390, of: 1400), byReader: true)
        XCTAssertTrue(follow.following, "back at the end")
    }

    func testTheKeyboardAndAShrinkingPageAreNotTheReader() {
        var follow = TranscriptFollow()
        follow.moved(from: spot(1000, of: 1000, height: 600), to: spot(700, of: 1000, height: 300), byReader: false)
        XCTAssertTrue(follow.following)
        follow.moved(from: spot(1000, of: 1000), to: spot(800, of: 900), byReader: false)
        XCTAssertTrue(follow.following)
    }

    func testAPageLayingItselfOutIsNotTheReader() {
        // As an iPhone reports a long conversation opening: the text wraps, and the spot jumps with it.
        var follow = TranscriptFollow()
        follow.moved(from: spot(1938, of: 1938, height: 549), to: spot(1837, of: 2132, height: 549), byReader: false)
        XCTAssertTrue(follow.following)
    }

    func testSendingGoesBackToTheEnd() {
        var follow = TranscriptFollow()
        follow.moved(from: spot(1000, of: 1000), to: spot(400, of: 1000), byReader: false)
        follow.resume()
        XCTAssertTrue(follow.following)
    }

    #if os(macOS)
    /// Owner report 2026-12-27: scrolled to the end by hand, the arrow stayed. A real scroll view with a box over its
    /// end, as in a conversation: a `ScrollGeometry` made by hand does not leave the room under the bars out of `bounds`.
    @MainActor func testTheEndUnderAMessageBoxIsTheEnd() async throws {
        let spots = Spots()
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 400, height: 600), styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: LongList(spots: spots))
        window.orderBack(nil)
        defer { window.close() }
        func arrive(_ edge: Edge, _ there: () -> Bool) async throws {
            for _ in 0..<100 where (spots.last?.height ?? 0) < 300 { try await Task.sleep(for: .milliseconds(50)) }  // laid out
            try await Task.sleep(for: .milliseconds(300))
            spots.position.scrollTo(edge: edge)
            for _ in 0..<100 where !there() { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertTrue(there(), "\(edge): \(String(describing: spots.last))")
        }
        try await arrive(.top) { (spots.last?.distance ?? 0) > 1000 }
        XCTAssertFalse(spots.follow.following)
        try await arrive(.bottom) { spots.last?.distance == 0 }
        XCTAssertTrue(spots.follow.following, "back at the end: no arrow")
    }
    #endif
}

#if os(macOS)
@MainActor @Observable private final class Spots {
    var position = ScrollPosition(edge: .bottom)
    @ObservationIgnored var last: ScrollSpot?
    @ObservationIgnored var follow = TranscriptFollow()
}

private struct LongList: View {
    @Bindable var spots: Spots

    var body: some View {
        ScrollView {
            VStack { ForEach(0..<80, id: \.self) { Text("Row \($0)").frame(height: 30) } }.frame(maxWidth: .infinity)
        }
        .scrollPosition($spots.position)
        .onScrollGeometryChange(for: ScrollSpot.self, of: ScrollSpot.init) { old, new in
            spots.last = new
            spots.follow.moved(from: old, to: new, byReader: true)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { Color.gray.frame(height: 120) }
    }
}
#endif
