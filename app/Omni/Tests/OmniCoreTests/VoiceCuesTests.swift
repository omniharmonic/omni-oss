import XCTest
@testable import OmniCore

/// A sleeper the test fires by hand, so the 700 ms acknowledgement never needs a real wait.
@MainActor final class ManualCueSleeper {
    private(set) var requested: [Double] = []
    private var pending: [CheckedContinuation<Void, Never>] = []
    func sleep(_ seconds: Double) async {
        requested.append(seconds)
        await withCheckedContinuation { pending.append($0) }
    }
    func waitForRequest() async {
        for _ in 0..<100 where pending.isEmpty { await Task.yield() }
    }
    func fireAll() async {
        let waiting = pending; pending = []
        waiting.forEach { $0.resume() }
        for _ in 0..<20 { await Task.yield() }
    }
}

@MainActor final class CueClock { var now = 100.0 }

@MainActor final class VoiceCuesTests: XCTestCase {
    private typealias Audio = VoiceConversationTests.Audio

    private func answering(_ audio: Audio, pendingApproval: @escaping @MainActor () -> Bool = { false })
    async -> (VoiceConversation, ManualCueSleeper, CueClock) {
        let voice = VoiceConversation(audio: audio, hasPendingApproval: pendingApproval)
        let sleeper = ManualCueSleeper(); let clock = CueClock()
        voice.sleep = { await sleeper.sleep($0) }
        voice.uptime = { clock.now }
        await voice.start(); await voice.finish { _ in true }
        XCTAssertEqual(voice.state, .answering)
        await sleeper.waitForRequest()
        return (voice, sleeper, clock)
    }
    private func tool(_ id: String, _ name: String) -> TimelineItem {
        .tool(id: id, name: name, ok: nil, summary: nil, running: true)
    }

    func testCuesForToolRejectsPlaceholderPrivateAndHousekeepingNames() {
        for name in ["", "  ", "tool", "Tool", "UNKNOWN", "dynamic", " dynamic ", "_thinking", "_", "memory", "Memory",
                     "todo", "skill_view", "skills_list", "skill_manage", "tool_search", "clarify", " clarify\n"] {
            XCTAssertFalse(VoiceCuePhrases.cuesForTool(named: name), "\"\(name)\" must not cue")
        }
        for name in ["web_search", "gcal_list_events", "prism_semantic_search", "memory_search", "todo_add", "terminal"] {
            XCTAssertTrue(VoiceCuePhrases.cuesForTool(named: name), "\(name) must cue")
        }
    }

    func testToolPhraseMapping() {
        let expected: [(String, String)] = [
            ("gcal_list_events", "Checking your calendar."),
            ("Calendar.Lookup", "Checking your calendar."),
            ("create_event", "Checking your calendar."),
            ("prism_semantic_search", "Looking through your notes."),
            ("web_search", "Looking that up."),
            ("gmail_search", "Checking your messages."),
            ("email_search", "Checking your messages."),
            ("search_messages", "Checking your messages."),
            ("read_inbox", "Checking your messages."),
            ("http_get", "Looking that up."),
            ("open_url", "Looking that up."),
            ("prism_get", "Looking through your notes."),
            ("search", "Looking through your notes."),
            ("doc_lookup", "Looking through your notes."),
            ("delegate_task", "Working on it."),
            ("vault_query", "Looking through your notes."),
            ("get_note", "Looking through your notes."),
            ("browse_page", "Looking that up."),
            ("web_fetch", "Looking that up."),
            ("send_email", "Checking your messages."),
            ("comms_inbox", "Checking your messages."),
            ("list_tasks", "Checking your tasks."),
            ("todo_add", "Checking your tasks."),
            ("terminal", "Working on it."),
        ]
        for (name, phrase) in expected {
            XCTAssertEqual(VoiceCuePhrases.phrase(for: .toolProgress(name), variant: 0), phrase, name)
            XCTAssertEqual(VoiceCuePhrases.phrase(for: .toolProgress(name), variant: 2), phrase, name)
        }
        let acks = (0..<3).map { VoiceCuePhrases.phrase(for: .acknowledgement, variant: $0) }
        XCTAssertEqual(acks, ["Mm-hm.", "Okay, one sec.", "Sure, let me look."])
        XCTAssertEqual(VoiceCuePhrases.phrase(for: .acknowledgement, variant: 4), "Okay, one sec.")
        XCTAssertEqual(VoiceCuePhrases.phrase(for: .acknowledgement, variant: -1), "Sure, let me look.")
    }

    func testCuePlaybackRule() {
        // Approval pending: never.
        for narrates in [false, true] { for answer in [false, true] { for text in [false, true] {
            XCTAssertFalse(VoiceCuePlayback.shouldPlay(pendingApproval: true, narrates: narrates, answerStarted: answer, textQueuedSinceCue: text))
        } } }
        // Narration off: answerStarted decides, textQueuedSinceCue is ignored.
        for text in [false, true] {
            XCTAssertTrue(VoiceCuePlayback.shouldPlay(pendingApproval: false, narrates: false, answerStarted: false, textQueuedSinceCue: text))
            XCTAssertFalse(VoiceCuePlayback.shouldPlay(pendingApproval: false, narrates: false, answerStarted: true, textQueuedSinceCue: text))
        }
        // Narration on: textQueuedSinceCue decides, answerStarted is ignored.
        for answer in [false, true] {
            XCTAssertTrue(VoiceCuePlayback.shouldPlay(pendingApproval: false, narrates: true, answerStarted: answer, textQueuedSinceCue: false))
            XCTAssertFalse(VoiceCuePlayback.shouldPlay(pendingApproval: false, narrates: true, answerStarted: answer, textQueuedSinceCue: true))
        }
    }

    func testToolFirstSeenFinishedGetsNoCue() async {
        let audio = Audio(); let (voice, _, _) = await answering(audio)
        voice.consume([.tool(id: "t1", name: "gcal_list_events", ok: true, summary: nil, running: false)], running: true)
        XCTAssertEqual(audio.cues, [])
    }

    func testMarkerLabelsAreNameOnly() {
        let expected: [(String, String)] = [
            ("gcal_list_events", "Calendar"),
            ("mcp__gcal__list_events_thursday_ana", "Calendar"),
            ("gmail_search", "Messages"),
            ("web_search", "Web"),
            ("prism_query_notes", "Notes"),
            ("delegate_task", "Working"),
            ("unknown_tool", "Working"),
        ]
        for (name, label) in expected {
            XCTAssertEqual(VoiceCuePhrases.markerLabel(forTool: name), label, name)
        }
    }

    func testToolPhraseSetCoversEveryToolPhrase() {
        let mapped = ["gcal_list_events", "prism_semantic_search", "web_search", "gmail_search", "list_tasks", "terminal"]
            .map { VoiceCuePhrases.phrase(for: .toolProgress($0), variant: 0) }
        XCTAssertEqual(Set(VoiceCuePhrases.toolPhraseSet), Set([
            "Checking your calendar.", "Looking through your notes.", "Looking that up.",
            "Checking your messages.", "Checking your tasks.", "Working on it.",
        ]))
        XCTAssertEqual(Set(mapped), Set(VoiceCuePhrases.toolPhraseSet))
        XCTAssertEqual(VoiceCuePhrases.toolPhraseSet.count, Set(VoiceCuePhrases.toolPhraseSet).count)
        XCTAssertTrue(VoiceCuePhrases.toolPhraseSet.contains(VoiceCuePhrases.defaultToolPhrase))
    }

    func testAcknowledgementVariantRotates() async {
        let audio = Audio(); let (voice, sleeper, clock) = await answering(audio)
        await sleeper.fireAll()
        for _ in 0..<3 {
            voice.agentDidComplete([])
            for _ in 0..<10 { await Task.yield() }
            clock.now += 10
            await voice.start(); await voice.finish { _ in true }
            await sleeper.waitForRequest(); await sleeper.fireAll()
        }
        XCTAssertEqual(audio.cues, Array(repeating: .acknowledgement, count: 4))
        XCTAssertEqual(audio.cuePhrases, ["Mm-hm.", "Okay, one sec.", "Sure, let me look.", "Mm-hm."])
        voice.consume([tool("t1", "terminal")], running: true)
        clock.now += 10
        voice.consume([tool("t2", "gcal_list_events")], running: true)
        XCTAssertEqual(audio.cuePhrases.suffix(1), ["Checking your calendar."], "Tool cues use variant 0")
        voice.cancel()
    }

    func testCueRateLimit() async {
        let audio = Audio(); let (voice, sleeper, clock) = await answering(audio)
        voice.consume([tool("t1", "gcal_list_events")], running: true)
        clock.now += 1
        voice.consume([tool("t1", "gcal_list_events"), tool("t2", "send_email")], running: true)
        XCTAssertEqual(audio.cues, [.toolProgress("gcal_list_events")], "Two tools 1 s apart give one cue")
        clock.now += 3.5
        voice.consume([tool("t1", "gcal_list_events"), tool("t2", "send_email"), tool("t3", "list_tasks")], running: true)
        XCTAssertEqual(audio.cues, [.toolProgress("gcal_list_events"), .toolProgress("list_tasks")],
                       "After 4 s a new tool may cue; a suppressed tool id is never cued late")
        voice.consume([tool("t3", "list_tasks")], running: true)
        XCTAssertEqual(audio.cues.count, 2, "At most once per tool id")
        await sleeper.fireAll()
        XCTAssertEqual(audio.cues.count, 2, "A tool event cancels the pending acknowledgement")
        voice.cancel()
    }

    func testNoCueAfterProseStarted() async {
        let audio = Audio(); let (voice, sleeper, clock) = await answering(audio)
        voice.consume([.streamingText(id: "a", text: "Here is what I found. ", isFinal: false)], running: true)
        clock.now += 10
        voice.consume([.streamingText(id: "a", text: "Here is what I found. ", isFinal: false), tool("t1", "gcal_list_events")], running: true)
        await sleeper.fireAll()
        XCTAssertEqual(audio.cues, [])
        XCTAssertEqual(audio.speech, ["Here is what I found."])
        voice.cancel()
    }

    func testNoCueWhilePendingApproval() async {
        let audio = Audio(); var pending = true
        let (voice, sleeper, clock) = await answering(audio, pendingApproval: { pending })
        voice.consume([tool("t1", "gcal_list_events")], running: true)
        await sleeper.fireAll()
        XCTAssertEqual(audio.cues, [])
        pending = false; clock.now += 5
        voice.consume([tool("t1", "gcal_list_events"), tool("t2", "web_fetch")], running: true)
        XCTAssertEqual(audio.cues, [.toolProgress("web_fetch")])
        voice.cancel()
    }

    func testAcknowledgementAfter700ms() async {
        let audio = Audio(); let (voice, sleeper, _) = await answering(audio)
        XCTAssertEqual(sleeper.requested, [0.7])
        XCTAssertEqual(audio.cues, [])
        await sleeper.fireAll()
        XCTAssertEqual(audio.cues, [.acknowledgement])
        XCTAssertTrue(audio.speech.isEmpty, "A cue is not answer speech")
        voice.cancel()
    }

    func testAcknowledgementSkippedWhenAnswerFast() async {
        for first in [TimelineItem.streamingText(id: "a", text: "Sure thing. ", isFinal: false), tool("t1", "gcal_list_events")] {
            let audio = Audio(); let (voice, sleeper, _) = await answering(audio)
            voice.consume([first], running: true)
            await sleeper.fireAll()
            XCTAssertFalse(audio.cues.contains(.acknowledgement))
            voice.cancel()
        }
        // A completion that arrives while the send is still being accepted also counts.
        let audio = Audio()
        let voice = VoiceConversation(audio: audio)
        let sleeper = ManualCueSleeper(); voice.sleep = { await sleeper.sleep($0) }
        await voice.start()
        await voice.finish { _ in
            voice.agentDidComplete([.streamingText(id: "fast", text: "Done.", isFinal: true)])
            return true
        }
        await sleeper.waitForRequest()
        await sleeper.fireAll()
        XCTAssertEqual(audio.cues, [])
        XCTAssertEqual(audio.speech, ["Done."])
        voice.cancel()
    }

    func testEndCancelsPendingAcknowledgement() async {
        for action in 0..<2 {
            let audio = Audio(); let (voice, sleeper, _) = await answering(audio)
            if action == 0 { voice.cancel() } else { voice.pause() }
            await sleeper.fireAll()
            XCTAssertEqual(audio.cues, [])
            XCTAssertEqual(voice.state, action == 0 ? .off : .paused)
        }
    }
}
