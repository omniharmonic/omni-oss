import XCTest
import MediaPlayer
import Observation
import OmniCore
@testable import OmniUI

/// Lock screen, Control Center and headphone controls; the background reply driver; the iOS keep-alive rule.
/// The system surfaces themselves (the lock screen, AirPods presses, a real call) are checked on a device.
@MainActor final class VoiceBackgroundControlsTests: XCTestCase {
    private func controls() -> (VoiceRemoteControls, () -> [([String: Any]?, Bool)], () -> [Bool]) {
        let remote = VoiceRemoteControls(system: false)
        var published: [([String: Any]?, Bool)] = []
        var enabled: [Bool] = []
        remote.publish = { published.append(($0, $1)) }
        remote.setCommandsEnabled = { enabled.append($0) }
        return (remote, { published }, { enabled })
    }

    func testTheLockScreenShowsOmniAndItsStateNeverWhatWasSaid() {
        let (remote, published, enabled) = controls()
        let owner = UUID()
        let handlers = VoiceRemoteControls.Handlers(pause: {}, resume: {}, end: {})
        for state in [VoiceConversation.State.listening, .answering, .speaking, .paused] {
            remote.update(owner: owner, state: state, muted: false, handlers: handlers)
        }
        XCTAssertEqual(enabled(), [true], "commands installed once")
        let shown = published().compactMap { $0.0 }
        XCTAssertEqual(shown.map { $0[MPMediaItemPropertyArtist] as? String }, ["Listening", "Thinking", "Speaking", "Paused"])
        for info in shown {
            XCTAssertEqual(info[MPMediaItemPropertyTitle] as? String, "Omni")
            XCTAssertEqual(Set(info.keys), [MPMediaItemPropertyTitle, MPMediaItemPropertyArtist, MPNowPlayingInfoPropertyPlaybackRate, MPNowPlayingInfoPropertyIsLiveStream],
                           "no transcript, caption, thread title or approval")
        }
        XCTAssertEqual(published().map(\.1), [true, true, true, false])
        remote.update(owner: owner, state: .off, muted: false, handlers: handlers)
        XCTAssertNil(published().last?.0, "ended: the entry is cleared"); XCTAssertEqual(enabled(), [true, false])
    }

    func testLockScreenAndHeadphoneCommandsPauseResumeAndEndTheSession() {
        let (remote, _, _) = controls()
        let owner = UUID()
        var calls: [String] = []
        let handlers = VoiceRemoteControls.Handlers(pause: { calls.append("pause") }, resume: { calls.append("resume") }, end: { calls.append("end") })
        XCTAssertFalse(remote.handle(.toggle), "no session: nothing to do")
        remote.update(owner: owner, state: .speaking, muted: false, handlers: handlers)
        XCTAssertTrue(remote.handle(.toggle)); XCTAssertFalse(remote.handle(.play))
        remote.update(owner: owner, state: .paused, muted: false, handlers: handlers)
        XCTAssertTrue(remote.handle(.play)); XCTAssertTrue(remote.handle(.toggle)); XCTAssertFalse(remote.handle(.pause))
        XCTAssertTrue(remote.handle(.stop))
        XCTAssertEqual(calls, ["pause", "resume", "resume", "end"])
        // Another control releasing does not take the commands from the owner.
        remote.release(UUID()); XCTAssertTrue(remote.handle(.stop))
        remote.release(owner); XCTAssertFalse(remote.handle(.stop))
    }

    func testTheReplyIsDrivenFromTheModelWhileViewsMayNotUpdate() async {
        let source = ObservedSource()
        let loop = VoiceObservationLoop()
        var changes = 0
        loop.start(read: { _ = source.timeline }, changed: { changes += 1 })
        source.timeline = 1
        await settle()
        source.timeline = 2
        await settle()
        XCTAssertEqual(changes, 2, "every change, re-armed each time")
        loop.stop()
        source.timeline = 3
        await settle()
        XCTAssertEqual(changes, 2, "stopped when the app returns")
    }

    func testTheSilentKeepAliveRunsOnlyWhileOmniWorksInTheBackgroundOnIOS() {
        let needed = VoiceBackgroundKeepAlive.needed
        #if os(iOS)
        XCTAssertTrue(needed(true, false, .answering, false))
        XCTAssertTrue(needed(true, false, .transcribing, false))
        #endif
        XCTAssertFalse(needed(true, false, .answering, true), "the microphone already keeps audio running")
        XCTAssertFalse(needed(true, true, .answering, false), "in the foreground nothing is suspended")
        XCTAssertFalse(needed(false, false, .answering, false), "setting off or no session")
        XCTAssertFalse(needed(true, false, .speaking, false)); XCTAssertFalse(needed(true, false, .listening, false))
        XCTAssertFalse(needed(true, false, .paused, false), "paused holds nothing open")
    }

    private func settle() async { for _ in 0..<20 { await Task.yield() }; try? await Task.sleep(for: .milliseconds(20)) }
}

@Observable final class ObservedSource { var timeline = 0 }
