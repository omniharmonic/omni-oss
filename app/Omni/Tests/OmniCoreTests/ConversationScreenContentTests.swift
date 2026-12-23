import XCTest
@testable import OmniCore

final class ConversationScreenContentTests: XCTestCase {
    private func inputs(
        state: VoiceConversation.State,
        isMuted: Bool = false,
        held: Bool = false,
        canCutIn: Bool = true,
        problem: String? = nil,
        captureNotice: String? = nil,
        liveMicrophone: Bool = false,
        endpointMode: VoiceTurnMode = .thinkAloud,
        hypothesis: String = "",
        lastOwnerText: String = "",
        caption: ReplyCaption = ReplyCaption(),
        timeline: [TimelineItem] = []
    ) -> ConversationScreenContent.Inputs {
        ConversationScreenContent.Inputs(
            state: state, isMuted: isMuted, held: held, canCutIn: canCutIn, problem: problem,
            captureNotice: captureNotice, liveMicrophone: liveMicrophone, endpointMode: endpointMode,
            hypothesis: hypothesis, lastOwnerText: lastOwnerText, caption: caption, timeline: timeline,
            title: "Thursday")
    }

    func testListeningShowsLivePartialAndSendOrb() {
        let content = ConversationScreenContent(inputs(state: .listening, hypothesis: "What does Thursday look like",
                                                       lastOwnerText: "earlier words"))
        XCTAssertEqual(content.phase, .listening)
        XCTAssertEqual(content.ownerText, "What does Thursday look like")
        XCTAssertTrue(content.ownerIsLive)
        XCTAssertEqual(content.orb, .send)
        XCTAssertEqual(content.markers, [])
        XCTAssertEqual(content.hint, "Tap the circle when you're done.")
        XCTAssertEqual(content.title, "Thursday")

        let automatic = ConversationScreenContent(inputs(state: .listening, endpointMode: .automatic))
        XCTAssertEqual(automatic.hint, "Pause when you're done. Or tap the circle to send now.", "hands-free listening says how the turn ends")
        XCTAssertEqual(automatic.orb, .send)
        var counting = inputs(state: .listening, endpointMode: .automatic); counting.countdown = 2
        XCTAssertEqual(ConversationScreenContent(counting).hint, "Sending in 2… Keep talking to add more.", "the countdown is visible before a hands-free turn is sent")
        var undetected = inputs(state: .listening, endpointMode: .automatic); undetected.activityNotice = "Automatic speech detection is unavailable. Use Send turn."
        XCTAssertEqual(ConversationScreenContent(undetected).hint, "Tap the circle when you're done.", "without speech detection the turn is sent by hand, and the screen says so")
        XCTAssertNil(automatic.ownerText, "an empty partial shows no owner text")
        let noticed = ConversationScreenContent(inputs(state: .listening, captureNotice: "Didn't catch that. Still listening."))
        XCTAssertEqual(noticed.hint, "Didn't catch that. Still listening.")
    }

    func testWorkingShowsThisTurnsMarkersOnly() {
        let timeline: [TimelineItem] = [
            .message(id: "m1", role: .user, text: "old", at: nil),
            // A different label from this turn's: it shows only if the stored-message boundary is ignored.
            .tool(id: "t0", name: "web_fetch", ok: true, summary: "old summary", running: false),
            .message(id: "m2", role: .user, text: "new", at: nil),
            .tool(id: "t1", name: "gcal_list_events", ok: nil, summary: "args here", running: true),
            .tool(id: "t2", name: "prism_query_notes", ok: true, summary: "result here", running: false),
            .tool(id: "t3", name: "gcal_get_event", ok: true, summary: nil, running: false),
        ]
        let content = ConversationScreenContent(inputs(state: .answering, lastOwnerText: "new", timeline: timeline))
        XCTAssertEqual(content.phase, .working)
        XCTAssertEqual(content.markers, [
            VoiceActivityMarker(label: "Calendar", running: true),
            VoiceActivityMarker(label: "Notes", running: false),
        ])
        XCTAssertEqual(content.markers.map(\.id), ["Calendar", "Notes"])
        XCTAssertFalse(content.markers.contains { $0.label == "Web" }, "the previous turn's tool is not this turn's")
        XCTAssertEqual(content.hint, "Tap the circle to cut in.")
        XCTAssertEqual(content.orb, .cutIn)
        XCTAssertEqual(content.ownerText, "new")
        XCTAssertFalse(content.ownerIsLive)

        let live = ConversationScreenContent(inputs(state: .answering, liveMicrophone: true, timeline: timeline))
        XCTAssertEqual(live.hint, "Talk anytime. Omni stops and listens.")
    }

    func testMarkersFollowPendingMessageAndCapAtFour() {
        let timeline: [TimelineItem] = [
            .tool(id: "t0", name: "web_fetch", ok: true, summary: nil, running: false),
            .pendingMessage(text: "new", failed: false),
            .tool(id: "t1", name: "gcal_list_events", ok: true, summary: nil, running: false),
            .tool(id: "t2", name: "gmail_search", ok: true, summary: nil, running: false),
            .tool(id: "t3", name: "web_search", ok: true, summary: nil, running: false),
            .tool(id: "t4", name: "list_tasks", ok: true, summary: nil, running: false),
            .tool(id: "t5", name: "terminal", ok: nil, summary: nil, running: true),
        ]
        XCTAssertEqual(VoiceActivityMarker.markers(from: timeline).map(\.label), ["Calendar", "Messages", "Web", "Tasks"])
        XCTAssertEqual(VoiceActivityMarker.markers(from: []), [])
    }

    /// The same names that never get a tool cue (placeholders, `_`-private, housekeeping) never get a marker.
    func testMarkersSkipToolsThatGetNoCue() {
        let timeline: [TimelineItem] = [
            .pendingMessage(text: "new", failed: false),
            .tool(id: "t1", name: "tool", ok: nil, summary: nil, running: true),
            .tool(id: "t2", name: "_internal", ok: true, summary: nil, running: false),
            .tool(id: "t3", name: "memory", ok: true, summary: nil, running: false),
            .tool(id: "t4", name: "todo", ok: true, summary: nil, running: false),
            .tool(id: "t5", name: "gcal_list_events", ok: nil, summary: nil, running: true),
        ]
        XCTAssertEqual(VoiceActivityMarker.markers(from: timeline), [VoiceActivityMarker(label: "Calendar", running: true)])
    }

    func testSpeakingSplitsSpokenAndUpcoming() {
        var caption = ReplyCaption()
        caption.queue("One two three four.")
        caption.begin("One two three four.", duration: 20, at: 0)
        caption = caption.advanced(playedSeconds: 8, now: 8)
        XCTAssertEqual(caption.spokenCount, 2)
        let content = ConversationScreenContent(inputs(state: .answering, caption: caption))
        XCTAssertEqual(content.phase, .speaking)
        XCTAssertEqual(content.omniSpoken, "One two")
        XCTAssertEqual(content.omniUpcoming, "three four.")
        XCTAssertEqual(ConversationScreenContent(inputs(state: .speaking)).phase, .speaking)
    }

    func testHeldShowsNoticeAndNoOrb() {
        let content = ConversationScreenContent(inputs(state: .answering, held: true, canCutIn: false))
        XCTAssertEqual(content.hint, "I'll get to that next.")
        XCTAssertEqual(content.orb, ConversationScreenContent.OrbAction.none)
    }

    func testMutedAndPaused() {
        let muted = ConversationScreenContent(inputs(state: .answering, isMuted: true, canCutIn: false))
        XCTAssertEqual(muted.hint, "Mic muted. Omni can still speak.")
        XCTAssertTrue(muted.isMuted)

        let paused = ConversationScreenContent(inputs(state: .paused))
        XCTAssertEqual(paused.phase, .paused)
        XCTAssertEqual(paused.orb, .resume)
        XCTAssertEqual(paused.hint, "Tap the circle to resume.")
        XCTAssertEqual(ConversationScreenContent(inputs(state: .off)).phase, .paused)

        let pausedMuted = ConversationScreenContent(inputs(state: .paused, isMuted: true))
        XCTAssertEqual(pausedMuted.orb, ConversationScreenContent.OrbAction.none)
    }

    func testProblemOutranksLiveHint() {
        let content = ConversationScreenContent(inputs(state: .answering, problem: "x", liveMicrophone: true))
        XCTAssertEqual(content.phase, .working)
        XCTAssertEqual(content.hint, "x")
    }

    func testOtherPhasesHaveNoOrbOrMarkers() {
        let timeline: [TimelineItem] = [.tool(id: "t1", name: "gcal_list_events", ok: nil, summary: nil, running: true)]
        for state in [VoiceConversation.State.preparing, .transcribing] {
            let content = ConversationScreenContent(inputs(state: state, hypothesis: "partial", timeline: timeline))
            XCTAssertEqual(content.orb, ConversationScreenContent.OrbAction.none)
            XCTAssertEqual(content.markers, [])
            XCTAssertNil(content.hint)
        }
        let transcribing = ConversationScreenContent(inputs(state: .transcribing, hypothesis: "partial"))
        XCTAssertEqual(transcribing.phase, .transcribing)
        XCTAssertEqual(transcribing.ownerText, "partial")
        XCTAssertTrue(transcribing.ownerIsLive)
        XCTAssertEqual(ConversationScreenContent(inputs(state: .preparing)).phase, .preparing)
        let noCutIn = ConversationScreenContent(inputs(state: .answering, canCutIn: false, timeline: timeline))
        XCTAssertEqual(noCutIn.orb, ConversationScreenContent.OrbAction.none)
    }

    func testTheScreenNeverPromisesTalkAnytimeWhenTheMicrophoneIsNotListeningOverOmni() {
        var speaking = inputs(state: .speaking, canCutIn: true, liveMicrophone: true)
        XCTAssertEqual(ConversationScreenContent(speaking).hint, "Talk anytime. Omni stops and listens.")
        // The monitor could not start, or stopped working, for this reply.
        speaking.interruptionNotice = "Acoustic interruption could not start."
        XCTAssertEqual(ConversationScreenContent(speaking).hint, "Tap the circle to cut in.")
        // The output cannot be echo-cancelled: talking over Omni was not used for this session, and the screen says why.
        var airplay = inputs(state: .speaking, canCutIn: true, liveMicrophone: false)
        airplay.liveMicrophoneNote = VoiceOutputRoute.talkOverUnavailable(on: .airPlay)
        XCTAssertEqual(ConversationScreenContent(airplay).hint, "Omni can't hear you over AirPlay. Tap the circle to cut in.")
        XCTAssertEqual(ConversationScreenContent(airplay).orb, .cutIn)
    }

    func testTalkingOverOmniIsUsedOnlyWhereItsVoiceCanBeCancelledFromTheMicrophone() {
        for route in [VoiceOutputRoute.builtIn, .headphones, .bluetooth, .usb] {
            XCTAssertTrue(route.allowsTalkingOver, route.rawValue); XCTAssertNil(VoiceOutputRoute.talkOverUnavailable(on: route))
        }
        // An output that cannot be named has an unknown delay: the safe default is the circle, not self-interruption.
        for route in [VoiceOutputRoute.airPlay, .display, .car, .lineOut, .unknown] {
            XCTAssertFalse(route.allowsTalkingOver, route.rawValue)
            XCTAssertNotNil(VoiceOutputRoute.talkOverUnavailable(on: route), "says why: \(route.rawValue)")
        }
        XCTAssertEqual(Set(VoiceOutputRoute.allCases.map(\.allowsTalkingOver)).count, 2)
    }

    @MainActor func testARouteThatCannotBeCancelledTurnsTheLiveMicrophoneOffForTheSessionAndKeepsTheReason() {
        final class Audio: ConversationAudio {
            var live: Bool?
            func start() async throws {}
            func finish() async throws -> String { "" }
            func cancel() {}
            func speak(_ text: String) {}
            func waitForPlayback() async {}
            func silence() {}
            func configureConversation(view: Bool, liveMicrophone: Bool) { live = liveMicrophone }
        }
        let audio = Audio(); let voice = VoiceConversation(audio: audio)
        voice.configureConversation(view: true, talkWhileSpeaking: true)
        XCTAssertTrue(voice.liveMicrophone); XCTAssertNil(voice.liveMicrophoneNote); XCTAssertEqual(audio.live, true)
        voice.configureConversation(view: true, talkWhileSpeaking: true, unavailable: VoiceOutputRoute.talkOverUnavailable(on: .display))
        XCTAssertFalse(voice.liveMicrophone, "no barge-in on a TV speaker"); XCTAssertEqual(audio.live, false)
        XCTAssertEqual(voice.liveMicrophoneNote, "Omni can't hear you over a TV or monitor speaker.")
        voice.configureConversation(view: true, talkWhileSpeaking: false)
        XCTAssertNil(voice.liveMicrophoneNote, "switched off by the owner needs no explanation")
        // Interrupt by speaking on, Talk while Omni speaks off: the route still stops listening over Omni, and says so.
        voice.configureConversation(view: true, talkWhileSpeaking: false, unavailable: VoiceOutputRoute.talkOverUnavailable(on: .airPlay))
        XCTAssertFalse(voice.liveMicrophone); XCTAssertEqual(voice.liveMicrophoneNote, "Omni can't hear you over AirPlay.")
        voice.configureConversation(view: true, talkWhileSpeaking: true, unavailable: VoiceOutputRoute.talkOverUnavailable(on: .unknown))
        XCTAssertFalse(voice.liveMicrophone); XCTAssertEqual(voice.liveMicrophoneNote, "Omni can't hear you over this speaker.")
        voice.configureConversation(view: false, talkWhileSpeaking: true)
        XCTAssertFalse(voice.liveMicrophone, "the small panel is unchanged")
    }
}
