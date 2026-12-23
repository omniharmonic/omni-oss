#if os(macOS)
import AppKit
import OmniCore
@testable import OmniUI
import SwiftUI
import XCTest

/// The conversation screen in five states, four ways each: phone light and dark, phone at an
/// accessibility text size, and the Mac window. Pure content, so no audio and no voice session.
@MainActor final class ConversationScreenSnapshotTests: XCTestCase {
    private static let owner = "What does Thursday look like"

    private static func inputs(state: VoiceConversation.State, isMuted: Bool = false, held: Bool = false,
                               liveMicrophone: Bool = false, hypothesis: String = "", lastOwnerText: String = "",
                               caption: ReplyCaption = ReplyCaption(), timeline: [TimelineItem] = []) -> ConversationScreenContent.Inputs {
        ConversationScreenContent.Inputs(
            state: state, isMuted: isMuted, held: held, canCutIn: !held, problem: nil, captureNotice: nil,
            liveMicrophone: liveMicrophone, endpointMode: .thinkAloud, hypothesis: hypothesis,
            lastOwnerText: lastOwnerText, caption: caption, timeline: timeline, title: "Plan Thursday with Dana")
    }

    /// (file name, content, identifiers it must expose, how many markers)
    static func states() -> [(name: String, content: ConversationScreenContent, expects: [String], markers: Int)] {
        let timeline: [TimelineItem] = [
            .message(id: "m1", role: .user, text: owner + "?", at: nil),
            .tool(id: "t1", name: "gcal_list_events", ok: nil, summary: nil, running: true),
            .tool(id: "t2", name: "prism_query_notes", ok: true, summary: nil, running: false),
        ]
        var speaking = ReplyCaption()
        let reply = "You have two meetings on Thursday, and the afternoon is free after three."
        speaking.queue(reply)
        speaking.begin(reply, duration: 4, at: 0)
        speaking = speaking.advanced(playedSeconds: 2, now: 2)
        return [
            ("listening", ConversationScreenContent(inputs(state: .listening, hypothesis: owner)),
             ["conversation.ownerCaption", "conversation.hint"], 0),
            ("working", ConversationScreenContent(inputs(state: .answering, liveMicrophone: true, lastOwnerText: owner + "?", timeline: timeline)),
             ["conversation.ownerCaption", "conversation.hint"], 2),
            ("speaking", ConversationScreenContent(inputs(state: .answering, liveMicrophone: true, lastOwnerText: owner + "?", caption: speaking, timeline: timeline)),
             ["conversation.ownerCaption", "conversation.omniCaption", "conversation.hint"], 2),
            ("held", ConversationScreenContent(inputs(state: .answering, held: true, lastOwnerText: "Also move the dentist to Friday", timeline: timeline)),
             ["conversation.ownerCaption", "conversation.hint"], 2),
            ("paused", ConversationScreenContent(inputs(state: .paused, lastOwnerText: owner + "?")),
             ["conversation.ownerCaption", "conversation.hint"], 0),
            ("paused-muted", ConversationScreenContent(inputs(state: .paused, isMuted: true, lastOwnerText: owner + "?")),
             ["conversation.ownerCaption", "conversation.hint"], 0),
        ]
    }

    private static let actions = ConversationScreenActions(back: {}, orb: {}, mute: {}, type: {}, end: {})

    func testConversationScreenStates() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let states = Self.states()
        XCTAssertEqual(states.map(\.content.phase), [.listening, .working, .speaking, .working, .paused, .paused])
        XCTAssertEqual(states[2].content.omniSpoken.isEmpty, false)
        XCTAssertEqual(states[2].content.omniUpcoming.isEmpty, false)
        let variants: [(String, CGSize, Bool, DynamicTypeSize)] = [
            ("conversation-phone", CGSize(width: 390, height: 844), false, .large),
            ("conversation-phone-dark", CGSize(width: 390, height: 844), true, .large),
            // The Mac does not scale text for Dynamic Type: this variant covers only the orb's smaller size.
            // The real large-text check is Task 9's, on iOS.
            ("conversation-accessibility", CGSize(width: 390, height: 844), false, .accessibility3),
            ("conversation-mac", CGSize(width: 1040, height: 700), false, .large),
        ]
        for (folder, size, dark, typeSize) in variants {
            var walk = Walk(variant: .init(folder: folder, size: size, dark: dark), root: MacSnapshotTests.outputRoot)
            for state in states {
                try await walk.draw(state.name, settle: .milliseconds(300),
                                    ConversationScreen(content: state.content, actions: Self.actions).dynamicTypeSize(typeSize)
                                        .environment(\.conversationOrbMotion, false))
            }
            XCTAssertEqual(walk.count, states.count, "bookkeeping only: the test's own draws")
            var pictures: [Data] = []
            for (index, state) in states.enumerated() {
                let url = MacSnapshotTests.outputRoot.appendingPathComponent(String(format: "%@/%02d-%@.png", folder, index + 1, state.name))
                let data = try Data(contentsOf: url)
                pictures.append(data)
                let image = try XCTUnwrap(NSBitmapImageRep(data: data))
                var colors = Set<String>()
                for y in stride(from: 0, to: image.pixelsHigh, by: 20) {
                    for x in stride(from: 0, to: image.pixelsWide, by: 20) {
                        if let color = image.colorAt(x: x, y: y) { colors.insert(color.description) }
                    }
                }
                XCTAssertGreaterThan(colors.count, 20, "\(folder)/\(state.name) must contain rendered content")
            }
            XCTAssertEqual(Set(pictures).count, pictures.count, "\(folder): every state draws a different picture")
        }
    }

    /// With the orb frozen, the same state draws the same picture twice, so "every state draws a different picture"
    /// above is a real comparison of content, not of animation frames.
    func testFrozenOrbPicturesRepeat() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let states = Self.states()
        let folder = "conversation-repeat"
        var walk = Walk(variant: .init(folder: folder, size: CGSize(width: 390, height: 844), dark: false), root: MacSnapshotTests.outputRoot)
        let order = [(1, "working"), (1, "working"), (0, "listening"), (0, "listening"), (2, "speaking"), (2, "speaking")]
        for (index, name) in order {
            try await walk.draw(name, settle: .milliseconds(300),
                                ConversationScreen(content: states[index].content, actions: Self.actions)
                                    .environment(\.conversationOrbMotion, false))
        }
        let pictures = try order.enumerated().map { number, entry in
            try Data(contentsOf: MacSnapshotTests.outputRoot.appendingPathComponent(String(format: "%@/%02d-%@.png", folder, number + 1, entry.1)))
        }
        XCTAssertEqual(pictures[0], pictures[1], "working twice: identical")
        XCTAssertEqual(pictures[2], pictures[3], "listening twice: identical")
        XCTAssertEqual(pictures[4], pictures[5], "speaking twice: identical")
        XCTAssertNotEqual(pictures[0], pictures[2], "working and listening differ")
        XCTAssertNotEqual(pictures[0], pictures[4], "working and speaking differ")
    }

    /// What was drawn, read from the accessibility tree rather than from the test's own count.
    func testConversationScreenAccessibility() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        for state in Self.states() {
            let elements = try await Self.elements(of: ConversationScreen(content: state.content, actions: Self.actions))
            let ids = elements.map(\.id)
            for id in ["conversation.back", "conversation.orb", "conversation.mute", "conversation.type", "conversation.end"] + state.expects {
                XCTAssertTrue(ids.contains(id), "\(state.name): \(id) is missing from \(ids)")
            }
            XCTAssertEqual(ids.filter { $0 == "conversation.marker" }.count, state.markers, "\(state.name) markers")
            let words = elements.flatMap { [$0.label, $0.value] }
            for stale in ["Use Interrupt and speak.", "Mic off while Omni responds", "Mic off while Omni responds."] {
                XCTAssertFalse(words.contains { $0.contains(stale) }, "\(state.name) shows the panel's copy")
            }
            func label(_ id: String) -> String? { elements.first { $0.id == id }?.label }
            XCTAssertEqual(label("conversation.back"), "Back to the thread")
            XCTAssertEqual(label("conversation.type"), "Type instead")
            XCTAssertEqual(label("conversation.end"), "End voice session")
            XCTAssertEqual(label("conversation.mute"), state.content.isMuted ? "Unmute microphone" : "Mute microphone")
        }
        let states = Self.states()
        var orbs: [(label: String, value: String, enabled: Bool)?] = []
        for state in states {
            orbs.append(try await Self.elements(of: ConversationScreen(content: state.content, actions: Self.actions))
                .first { $0.id == "conversation.orb" }.map { ($0.label, $0.value, $0.enabled) })
        }
        XCTAssertEqual(orbs[0]?.label, "Send")
        XCTAssertEqual(orbs[1]?.label, "Stop and listen")
        XCTAssertEqual(orbs[2]?.label, "Stop and listen")
        XCTAssertEqual(orbs[3]?.label, "Working", "held words: no cut-in, so the orb names the phase")
        XCTAssertEqual(orbs[3]?.enabled, false)
        XCTAssertEqual(orbs[4]?.label, "Resume")
        XCTAssertEqual(orbs[4]?.enabled, true)
        XCTAssertEqual(orbs[5]?.label, "Paused")
        XCTAssertEqual(orbs[5]?.enabled, false)
        XCTAssertEqual(orbs.map { $0?.value }, ["Listening", "Working", "Speaking", "", "Paused", ""],
                       "an enabled orb also reads the phase; a disabled one already names it")
        XCTAssertEqual(orbs[0]?.enabled, true)
        let working = try await Self.elements(of: ConversationScreen(content: states[1].content, actions: Self.actions))
        XCTAssertEqual(working.first { $0.id == "conversation.hint" }?.label, ConversationScreenContent.liveMicrophoneHint)
        XCTAssertEqual(working.filter { $0.id == "conversation.marker" }.map(\.label), ["Calendar", "Notes"])
    }

    typealias Element = ConversationScreenElement
    private final class ElementBox: @unchecked Sendable { var elements: [Element] = [] }

    /// Every element the screen laid out, as it reports them (`ConversationScreenElementsKey`).
    static func elements<V: View>(of view: V, size: CGSize = CGSize(width: 390, height: 844)) async throws -> [Element] {
        let box = ElementBox()
        let host = NSHostingView(rootView: view.environment(\.conversationOrbMotion, false).frame(width: size.width, height: size.height)
            .onPreferenceChange(ConversationScreenElementsKey.self) { box.elements = $0 })
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -20000, y: -20000), size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        // As `Walk` hosts a view: in the window list so SwiftUI lays it out, but transparent, behind everything and never key.
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        window.contentView = nil
        window.close()
        return box.elements
    }
}
#endif
