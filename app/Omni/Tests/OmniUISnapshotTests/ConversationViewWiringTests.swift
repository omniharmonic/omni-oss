#if os(macOS)
import AppKit
import OmniCore
@testable import OmniUI
import SwiftUI
import XCTest

/// "Conversation view (new)" and "Talk while Omni speaks" wired into the thread: the rules as statics, then the
/// thread drawn with the setting on (the screen) and off (today's panel).
@MainActor final class ConversationViewWiringTests: XCTestCase {
    private final class Audio: ConversationAudio {
        func start() async throws {}
        func finish() async throws -> String { "What does Thursday look like" }
        func cancel() {}
        func speak(_ text: String) {}
        func waitForPlayback() async {}
        func silence() {}
    }

    func testConversationScreenOnlyWhenEnabled() {
        XCTAssertFalse(ConversationVoiceControl.showsConversationScreen(enabled: false, shown: true))
        XCTAssertTrue(ConversationVoiceControl.showsConversationScreen(enabled: true, shown: true))
        XCTAssertFalse(ConversationVoiceControl.showsConversationScreen(enabled: true, shown: false))
        XCTAssertFalse(ConversationVoiceControl.showsConversationScreen(enabled: false, shown: false))
    }

    /// Review focus 2: Resume or Interrupt in conversation view never stops the turn; the panel still does.
    func testConversationViewNeverStopsTheRunningTurn() {
        XCTAssertFalse(ConversationVoiceControl.stopsRunningTurnOnStart(conversationView: true))
        XCTAssertTrue(ConversationVoiceControl.stopsRunningTurnOnStart(conversationView: false), "the panel's behaviour is unchanged")
    }

    func testEffectiveAcousticInterruptionTable() {
        for acoustic in [false, true] {
            for view in [false, true] {
                for talk in [false, true] {
                    XCTAssertEqual(ConversationVoiceControl.effectiveAcousticInterruption(acoustic: acoustic, conversationView: view, talkWhileSpeaking: talk),
                                   acoustic || (view && talk), "acoustic \(acoustic), view \(view), talk \(talk)")
                }
            }
        }
        XCTAssertFalse(ConversationVoiceControl.effectiveAcousticInterruption(acoustic: false, conversationView: false, talkWhileSpeaking: true),
                       "talk while speaking applies only in conversation view")
        XCTAssertFalse(ConversationVoiceControl.effectiveAcousticInterruption(acoustic: false, conversationView: true, talkWhileSpeaking: false))
        XCTAssertTrue(ConversationVoiceControl.effectiveAcousticInterruption(acoustic: false, conversationView: true, talkWhileSpeaking: true))
    }

    func testFinishesWhileRunningOnlyInConversationView() {
        XCTAssertTrue(ConversationVoiceControl.finishesWhileRunning(conversationView: true))
        XCTAssertFalse(ConversationVoiceControl.finishesWhileRunning(conversationView: false))
    }

    func testThreadOpensOnScreenOnlyForItsVoiceThreadWithSettingOn() {
        XCTAssertTrue(ThreadView.showsConversationOnOpen(conversationView: true, voiceThreadID: "t1", threadID: "t1"))
        XCTAssertFalse(ThreadView.showsConversationOnOpen(conversationView: false, voiceThreadID: "t1", threadID: "t1"))
        XCTAssertFalse(ThreadView.showsConversationOnOpen(conversationView: true, voiceThreadID: nil, threadID: "t1"))
        XCTAssertFalse(ThreadView.showsConversationOnOpen(conversationView: true, voiceThreadID: "t2", threadID: "t1"))
    }

    /// C11: with the live mic on, the panel's working copy is the screen's hint. Off, it is today's.
    func testPanelWorkingCopyFollowsTheLiveMic() {
        XCTAssertEqual(ConversationVoiceControl.answeringStatus(liveMicrophone: false), "Mic off while Omni responds.")
        XCTAssertEqual(ConversationVoiceControl.answeringStatus(liveMicrophone: true), ConversationScreenContent.liveMicrophoneHint)
    }

    /// C11 and fix round 1: off, the notice is today's, byte for byte. In conversation view the device names no control
    /// (it cannot tell the screen from the panel) and the panel names its own button; nothing mentions a circle.
    func testInterruptionFallbackCopy() {
        let base = "Acoustic interruption is unavailable."
        let off = base + ConversationDevice.interruptionFallback(conversationView: false)
        XCTAssertEqual(off, "Acoustic interruption is unavailable. Use Interrupt and speak.")
        XCTAssertEqual(ConversationVoiceControl.panelInterruptionNotice(off, conversationView: false), off, "setting off: unchanged")
        let on = base + ConversationDevice.interruptionFallback(conversationView: true)
        XCTAssertEqual(on, base)
        let panel = ConversationVoiceControl.panelInterruptionNotice(on, conversationView: true)
        XCTAssertEqual(panel, "Acoustic interruption is unavailable. Tap Interrupt and speak to cut in.")
        for copy in [on, panel] {
            XCTAssertFalse(copy.contains("Use Interrupt and speak."))
            XCTAssertFalse(copy.contains("circle"), "the panel has no circle")
        }
    }

    /// Guard 1: a voice state change closes the screen only when the session ended. Resume and unmute both run
    /// `start()`, which passes through off with its start already pending: the screen stays.
    func testScreenClosesOnlyWhenTheSessionEnds() {
        XCTAssertFalse(ConversationVoiceControl.closesConversationScreen(state: .off, startPending: true), "Resume or unmute from the screen")
        XCTAssertTrue(ConversationVoiceControl.closesConversationScreen(state: .off, startPending: false), "End, scene inactive, privacy lock")
        for state: VoiceConversation.State in [.paused, .preparing, .listening, .transcribing, .answering, .speaking] {
            XCTAssertFalse(ConversationVoiceControl.closesConversationScreen(state: state, startPending: false), "\(state)")
            XCTAssertFalse(ConversationVoiceControl.closesConversationScreen(state: state, startPending: true), "\(state)")
        }
    }

    /// M1: Resume from the screen runs `start()`, which cancels (the voice passes through off) before it claims the
    /// voice. Its request exists before that cancel and survives it, so the screen stays open even when SwiftUI
    /// delivers the `.off` change during the cancel.
    func testResumeKeepsTheScreenWhateverTheUpdateOrder() {
        typealias C = ConversationVoiceControl
        let tracker = VoiceStartTracker()
        var closedDuringCancel: Bool?
        let request = tracker.begin(cancel: {
            tracker.cancel() // what ConversationVoiceControl.cancel() does
            closedDuringCancel = C.closesConversationScreen(state: .off, startPending: tracker.isPending)
        }, claim: {
            XCTAssertFalse(C.closesConversationScreen(state: .off, startPending: tracker.isPending), "between cancel and claim")
            return true
        })
        XCTAssertNotNil(request)
        XCTAssertEqual(closedDuringCancel, false, "the .off a Resume passes through never closes the screen")
        XCTAssertFalse(C.closesConversationScreen(state: .off, startPending: tracker.isPending), "after start() returns")
        XCTAssertNil(tracker.begin(cancel: {}, claim: { true }), "one start at a time")
        tracker.end(request!)
        XCTAssertTrue(C.closesConversationScreen(state: .off, startPending: tracker.isPending), "a session that then ends closes it")
        // End, scene inactive, privacy lock: a cancel outside a start ends the pending one.
        let other = tracker.begin(cancel: {}, claim: { true })
        XCTAssertNotNil(other)
        tracker.cancel()
        XCTAssertFalse(tracker.isPending)
    }

    /// M1: a start that cannot claim the voice ends its request, so it never blocks the next start.
    func testFailedClaimNeverBlocksTheNextStart() {
        let tracker = VoiceStartTracker()
        XCTAssertNil(tracker.begin(cancel: { tracker.cancel() }, claim: { false }))
        XCTAssertFalse(tracker.isPending)
        XCTAssertTrue(ConversationVoiceControl.closesConversationScreen(state: .off, startPending: tracker.isPending))
        XCTAssertNotNil(tracker.begin(cancel: { tracker.cancel() }, claim: { true }), "the next start runs")
    }

    /// Guard 2: the screen is kept only for this thread's session in conversation view (or one not yet started,
    /// which takes the setting when it starts).
    func testScreenKeptOnlyForThisThreadsConversationViewSession() {
        typealias C = ConversationVoiceControl
        XCTAssertTrue(C.keepsConversationShown(shown: true, sessionInConversationView: true, state: .listening, ownedElsewhere: false))
        XCTAssertFalse(C.keepsConversationShown(shown: true, sessionInConversationView: false, state: .listening, ownedElsewhere: false),
                       "setting turned on from another window while a panel session runs: the panel stays, with the thread")
        XCTAssertFalse(C.keepsConversationShown(shown: true, sessionInConversationView: false, state: .answering, ownedElsewhere: false))
        XCTAssertTrue(C.keepsConversationShown(shown: true, sessionInConversationView: false, state: .off, ownedElsewhere: false),
                      "not started yet: the setting applies when it starts")
        XCTAssertFalse(C.keepsConversationShown(shown: true, sessionInConversationView: true, state: .listening, ownedElsewhere: true),
                       "the voice moved to another thread")
        XCTAssertFalse(C.keepsConversationShown(shown: false, sessionInConversationView: true, state: .listening, ownedElsewhere: false))
    }

    /// Fix round 1: what the hidden thread needs from the owner shows on the screen.
    func testAttentionCopy() {
        typealias C = ConversationVoiceControl
        XCTAssertNil(C.attention(pendingApproval: false, sendFailed: false, streamProblem: false))
        XCTAssertEqual(C.attention(pendingApproval: true, sendFailed: true, streamProblem: true), "Omni needs your approval. Review it in the thread.")
        XCTAssertEqual(C.attention(pendingApproval: false, sendFailed: true, streamProblem: true), "Your message wasn't sent. Review it in the thread.")
        XCTAssertEqual(C.attention(pendingApproval: false, sendFailed: false, streamProblem: true), "Connection problem. Review it in the thread.")
    }

    /// Fix round 1: Resume that cannot start says why.
    func testResumeBlockedReason() {
        typealias C = ConversationVoiceControl
        XCTAssertNil(C.resumeBlockedReason(unavailable: false, sending: false, pendingText: false, draftWaiting: false))
        XCTAssertEqual(C.resumeBlockedReason(unavailable: true, sending: true, pendingText: true, draftWaiting: true), "This conversation is unavailable.")
        XCTAssertEqual(C.resumeBlockedReason(unavailable: false, sending: true, pendingText: true, draftWaiting: true), "Sending your message…")
        XCTAssertEqual(C.resumeBlockedReason(unavailable: false, sending: false, pendingText: true, draftWaiting: true), "Review the unsent message in the thread.")
        XCTAssertEqual(C.resumeBlockedReason(unavailable: false, sending: false, pendingText: false, draftWaiting: true),
                       "There's a typed draft. Tap the keyboard to send or clear it, then resume.")
    }

    /// Fix round 1: a pending approval in this thread is visible on the screen, and Review leads to it.
    func testPendingApprovalShowsOnTheScreen() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let preferences = ConversationDevice.sharedTurnPreferences
        let saved = (preferences.conversationView, preferences.talkWhileSpeaking)
        defer { preferences.conversationView = saved.0; preferences.talkWhileSpeaking = saved.1 }
        preferences.conversationView = true; preferences.talkWhileSpeaking = false
        let service = SampleService()
        _ = service.addThread("t1", "Plan Thursday with Dana", state: "working", messages: [("user", "Reply to Dana")],
                              approvals: [SampleService.draft("apr-1", thread: "t1", kind: "email-reply", payload: ["body": "Yes"])])
        let session = SessionModel(service: service) {}
        await session.approvals.refresh()
        XCTAssertTrue(session.approvals.pending.contains { $0.approval.threadId == "t1" })
        let model = session.threadModel(for: "t1")
        let audio = Audio()
        let voice = VoiceConversation(audio: audio)
        XCTAssertTrue(session.claimVoice(audio: audio, voice: voice, threadID: "t1"))
        voice.configureConversation(view: true, talkWhileSpeaking: false)
        await voice.start()
        let elements = try await ConversationScreenSnapshotTests.elements(of: ThreadView(session: session, model: model))
        XCTAssertEqual(elements.first { $0.id == "conversation.attention" }?.label, "Omni needs your approval. Review it in the thread.")
        XCTAssertEqual(elements.first { $0.id == "conversation.attention.review" }?.label, "Review in the thread")
        voice.cancel(); session.stop()
    }

    /// Fix round 1: with a typed draft in the box, Voice opens the screen but cannot start; the hint says why.
    func testBlockedResumeExplainsWhy() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let preferences = ConversationDevice.sharedTurnPreferences
        let saved = (preferences.conversationView, preferences.talkWhileSpeaking)
        defer { preferences.conversationView = saved.0; preferences.talkWhileSpeaking = saved.1 }
        preferences.conversationView = true; preferences.talkWhileSpeaking = false
        let service = SampleService()
        _ = service.addThread("t1", "Plan Thursday with Dana", state: "done", messages: [("user", "Hello")])
        let session = SessionModel(service: service) {}
        let model = session.threadModel(for: "t1")
        model.draft = "A typed message"
        session.showVoice(in: "t1") // as the Voice button does; no session is claimed, so start() bails on the draft
        let elements = try await ConversationScreenSnapshotTests.elements(of: ThreadView(session: session, model: model))
        XCTAssertEqual(elements.first { $0.id == "conversation.orb" }?.label, "Resume")
        XCTAssertEqual(elements.first { $0.id == "conversation.hint" }?.label,
                       "There's a typed draft. Tap the keyboard to send or clear it, then resume.")
        XCTAssertNil(elements.first { $0.id == "conversation.attention" })
        session.stop()
    }

    /// Task 4's open point: the screen's content read from a real `VoiceConversation` through `init(voice:)`.
    func testContentFromARealVoiceConversation() async {
        let voice = VoiceConversation(audio: Audio())
        voice.configureConversation(view: true, talkWhileSpeaking: true)
        var content = ConversationScreenContent(.init(voice: voice, hypothesis: "", caption: ReplyCaption(), timeline: [], title: "Plan Thursday"))
        XCTAssertEqual(content.phase, .paused)
        XCTAssertEqual(content.orb, .resume)
        XCTAssertEqual(content.title, "Plan Thursday")
        await voice.start()
        XCTAssertEqual(voice.state, .listening)
        content = ConversationScreenContent(.init(voice: voice, hypothesis: "What does Thursday", caption: ReplyCaption(), timeline: [], title: "Plan Thursday"))
        XCTAssertEqual(content.phase, .listening)
        XCTAssertEqual(content.orb, .send)
        XCTAssertEqual(content.ownerText, "What does Thursday")
        XCTAssertTrue(content.ownerIsLive)
        voice.setMicrophoneMuted(true)
        content = ConversationScreenContent(.init(voice: voice, hypothesis: "", caption: ReplyCaption(), timeline: [], title: "Plan Thursday"))
        XCTAssertTrue(content.isMuted)
        XCTAssertEqual(content.hint, ConversationScreenContent.mutedHint)
        voice.cancel()
    }

    /// Build 42 opened the conversation view only from a thread's own Voice button. Every other way of starting
    /// voice (the Voice button on a list or toolbar, Talk to Omni from Shortcuts or the Action button, the Mac
    /// hotkey and menu bar, Hey Omni) starts a NEW voice conversation, whose view had no conversation screen.
    func testANewVoiceConversationOpensOnTheScreenWithTheSettingOn() {
        XCTAssertTrue(NewThreadView.showsConversationForNewVoice(conversationView: true, usesVoice: true))
        XCTAssertFalse(NewThreadView.showsConversationForNewVoice(conversationView: false, usesVoice: true), "setting off: the small panel")
        XCTAssertFalse(NewThreadView.showsConversationForNewVoice(conversationView: true, usesVoice: false), "a typed new chat is never covered")
        XCTAssertTrue(NewThreadView.hidesComposerForScreen(conversationShown: true, usesVoice: true))
        XCTAssertFalse(NewThreadView.hidesComposerForScreen(conversationShown: true, usesVoice: false), "voice ended: the message box is back")
        XCTAssertFalse(NewThreadView.hidesComposerForScreen(conversationShown: false, usesVoice: true), "Back or the keyboard button: panel and message box")
    }

    /// Each entry point routes to the new voice conversation (or back to the live one), which is what draws the screen.
    func testEveryEntryPointRoutesToAViewThatShowsTheScreen() {
        // The Voice button on a list or toolbar.
        let toolbar = SessionModel(service: SampleService()) {}
        toolbar.requestNewVoice()
        XCTAssertTrue(toolbar.newThreadUsesVoice); XCTAssertEqual(toolbar.destination, .newThread)
        XCTAssertTrue(NewThreadView.showsConversationForNewVoice(conversationView: true, usesVoice: toolbar.newThreadUsesVoice))
        // Talk to Omni (Shortcuts, Action button, Mac hotkey, menu bar, Hey Omni) with no voice running.
        let shortcut = SessionModel(service: SampleService()) {}
        XCTAssertTrue(shortcut.routeVoiceActivation(UUID()))
        XCTAssertTrue(shortcut.newThreadUsesVoice); XCTAssertEqual(shortcut.destination, .newThread)
        // The same press while a voice conversation is live in a thread: back to that thread, whose view opens on the screen.
        let live = SessionModel(service: SampleService()) {}
        let audio = Audio(); let voice = VoiceConversation(audio: audio)
        live.showVoice(in: "t1")
        XCTAssertTrue(live.claimVoice(audio: audio, voice: voice, threadID: "t1"))
        live.beginVoiceStart()
        XCTAssertFalse(live.routeVoiceActivation(UUID()), "a repeated press keeps the current conversation")
        XCTAssertEqual(live.voiceThreadID, "t1")
        XCTAssertTrue(ThreadView.showsConversationOnOpen(conversationView: true, voiceThreadID: live.voiceThreadID, threadID: "t1"))
        // After the first spoken turn creates the thread, the thread's view takes over on the screen.
        XCTAssertTrue(ThreadView.showsConversationOnOpen(conversationView: true, voiceThreadID: "created", threadID: "created"))
    }

    /// "Creating your conversation…": the first spoken turn creates the thread. The screen is shown by the New Chat
    /// view before, and by the new thread's view after; the session is the same one and stays in conversation view.
    func testTheScreenStaysAcrossTheMomentTheThreadIsCreated() async throws {
        let service = SampleService()
        _ = service.addThread("voice-new", "What does Thursday look like", state: "working", messages: [])
        service.createdVoiceThreadID = "voice-new"
        let session = SessionModel(service: service) {}
        session.requestNewVoice()
        let audio = Audio(); let voice = VoiceConversation(audio: audio)
        XCTAssertTrue(session.claimVoice(audio: audio, voice: voice, threadID: nil))
        voice.configureConversation(view: true, talkWhileSpeaking: false)
        await voice.start()
        // Before: no thread yet.
        XCTAssertNil(session.voiceThreadID)
        XCTAssertTrue(NewThreadView.showsConversationForNewVoice(conversationView: true, usesVoice: session.newThreadUsesVoice))
        XCTAssertTrue(ConversationVoiceControl.keepsConversationShown(shown: true, sessionInConversationView: voice.conversationView, state: voice.state, ownedElsewhere: false))
        // The first turn is sent.
        let created = await session.startVoiceThread(prompt: "What does Thursday look like", voice: voice, spoken: true)
        XCTAssertTrue(created)
        let id = try XCTUnwrap(session.voiceThreadID)
        XCTAssertEqual(session.destination, .thread(id)); XCTAssertFalse(session.newThreadUsesVoice)
        // After: the thread's own view opens on the screen, for the same live session.
        XCTAssertTrue(ThreadView.showsConversationOnOpen(conversationView: true, voiceThreadID: session.voiceThreadID, threadID: id))
        XCTAssertTrue(session.ownsVoice(voice, threadID: id)); XCTAssertTrue(voice.conversationView)
        XCTAssertFalse(ConversationVoiceControl.closesConversationScreen(state: voice.state, startPending: false), "creating the thread does not end the session")
        XCTAssertTrue(ConversationVoiceControl.keepsConversationShown(shown: true, sessionInConversationView: voice.conversationView, state: voice.state, ownedElsewhere: false))
        voice.cancel(); session.stop()
    }

    func testNewVoiceConversationDrawsTheScreenAndThePanelWithTheSettingOff() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let preferences = ConversationDevice.sharedTurnPreferences
        let saved = (preferences.conversationView, preferences.talkWhileSpeaking, preferences.mode)
        defer { preferences.conversationView = saved.0; preferences.talkWhileSpeaking = saved.1; preferences.mode = saved.2 }
        var walk = Walk(variant: .init(folder: "conversation-new-voice", size: CGSize(width: 390, height: 844), dark: false), root: MacSnapshotTests.outputRoot)
        var reported: [[ConversationScreenElement]] = []
        for (name, on) in [("screen", true), ("panel", false)] {
            preferences.conversationView = on; preferences.talkWhileSpeaking = false; preferences.mode = .automatic
            let session = SessionModel(service: SampleService()) {}
            session.requestNewVoice()
            let audio = Audio(); let voice = VoiceConversation(audio: audio)
            XCTAssertTrue(session.claimVoice(audio: audio, voice: voice, threadID: nil))
            voice.configureConversation(view: on, talkWhileSpeaking: false)
            voice.configureEndpoint(mode: .automatic, pauseSeconds: 4)
            await voice.start()
            XCTAssertEqual(voice.state, .listening)
            let view = NewThreadView(session: session).environment(\.conversationOrbMotion, false)
            try await walk.draw(name, settle: .milliseconds(400), view)
            await voice.start()
            reported.append(try await ConversationScreenSnapshotTests.elements(of: view))
            voice.cancel(); session.stop()
        }
        let screenIDs = reported[0].map(\.id), panelIDs = reported[1].map(\.id)
        for id in ["conversation.back", "conversation.orb", "conversation.mute", "conversation.type", "conversation.end"] {
            XCTAssertTrue(screenIDs.contains(id), "setting on: \(id) is missing from \(screenIDs)")
        }
        XCTAssertEqual(reported[0].first { $0.id == "conversation.orb" }?.label, "Send", "listening: the orb sends now")
        let words = reported[0].flatMap { [$0.label, $0.value] }
        XCTAssertTrue(words.contains { $0.contains("Pause when you're done") || $0.contains("Tap the circle when you're done") }, "the screen says how the turn ends: \(words)")
        XCTAssertTrue(panelIDs.isEmpty, "setting off: the small panel, no conversation screen (\(panelIDs))")
    }

    func testThreadWithConversationViewDraws() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let preferences = ConversationDevice.sharedTurnPreferences
        let saved = (preferences.conversationView, preferences.talkWhileSpeaking)
        defer { preferences.conversationView = saved.0; preferences.talkWhileSpeaking = saved.1 }
        let folder = "conversation-thread"
        var walk = Walk(variant: .init(folder: folder, size: CGSize(width: 390, height: 844), dark: false), root: MacSnapshotTests.outputRoot)
        var reported: [[ConversationScreenElement]] = []
        for (name, on) in [("screen", true), ("panel", false)] {
            preferences.conversationView = on
            preferences.talkWhileSpeaking = false
            let service = SampleService()
            _ = service.addThread("t1", "Plan Thursday with Dana", state: "done", messages: [("user", "What does Thursday look like?"), ("assistant", "Two meetings.")])
            let session = SessionModel(service: service) {}
            let model = session.threadModel(for: "t1")
            let audio = Audio()
            let voice = VoiceConversation(audio: audio)
            XCTAssertTrue(session.claimVoice(audio: audio, voice: voice, threadID: "t1"))
            // C8: configured before start (it is ignored once a session runs), so the screen is what gets drawn.
            voice.configureConversation(view: on, talkWhileSpeaking: false)
            await voice.start()
            XCTAssertEqual(voice.state, .listening)
            XCTAssertEqual(voice.conversationView, on)
            let view = ThreadView(session: session, model: model).environment(\.conversationOrbMotion, false)
            try await walk.draw(name, settle: .milliseconds(400), view)
            // Closing the drawn window ended the session (the control cancels when it leaves the screen): start it again.
            await voice.start()
            XCTAssertEqual(voice.state, .listening)
            reported.append(try await ConversationScreenSnapshotTests.elements(of: view))
            voice.cancel(); session.stop()
        }
        XCTAssertEqual(walk.count, 2, "bookkeeping only: the test's own draws")

        // What was drawn: the screen's own elements with the setting on, none of them with it off.
        let screenIDs = reported[0].map(\.id), panelIDs = reported[1].map(\.id)
        for id in ["conversation.back", "conversation.orb", "conversation.mute", "conversation.type", "conversation.end"] {
            XCTAssertTrue(screenIDs.contains(id), "setting on: \(id) is missing from \(screenIDs)")
        }
        XCTAssertEqual(reported[0].first { $0.id == "conversation.orb" }?.label, "Send", "listening: the orb sends")
        XCTAssertTrue(panelIDs.isEmpty, "setting off: today's panel, no conversation screen (\(panelIDs))")
        let words = reported[0].flatMap { [$0.label, $0.value] }
        XCTAssertFalse(words.contains { $0.contains("Use Interrupt and speak.") || $0.contains("Mic off while Omni responds") })

        var pictures: [Data] = []
        for (index, name) in ["screen", "panel"].enumerated() {
            let url = MacSnapshotTests.outputRoot.appendingPathComponent(String(format: "%@/%02d-%@.png", folder, index + 1, name))
            let data = try Data(contentsOf: url)
            pictures.append(data)
            let image = try XCTUnwrap(NSBitmapImageRep(data: data))
            var colors = Set<String>()
            for y in stride(from: 0, to: image.pixelsHigh, by: 20) {
                for x in stride(from: 0, to: image.pixelsWide, by: 20) {
                    if let color = image.colorAt(x: x, y: y) { colors.insert(color.description) }
                }
            }
            XCTAssertGreaterThan(colors.count, 20, "\(folder)/\(name) must contain rendered content")
        }
        XCTAssertNotEqual(pictures[0], pictures[1], "the screen and the panel draw different pictures")
    }
}
#endif
