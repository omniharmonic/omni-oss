import OmniCore
import SwiftUI

/// What the conversation screen's controls do. The screen itself holds no state: everything it shows comes from
/// `ConversationScreenContent`, and every tap goes out through one of these.
struct ConversationScreenActions {
    var back: @MainActor () -> Void
    var orb: @MainActor () -> Void
    var mute: @MainActor () -> Void
    var type: @MainActor () -> Void
    var end: @MainActor () -> Void
}

/// The full-screen voice view ("Conversation view (new)"): the thread's title and a way back, the orb, live
/// captions for the owner and for Omni, this turn's activity markers and a hint, then mute, type and end.
/// The captions scroll inside their own area, so at large text sizes the orb and the buttons stay on screen.
struct ConversationScreen: View {
    let content: ConversationScreenContent
    let actions: ConversationScreenActions
    /// Something in the thread needs the owner (an approval, a failed send, a connection problem). The thread's banners
    /// and approval cards are hidden behind the screen, so it says so here, and Review goes back to the thread.
    var attention: String? = nil
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(spacing: 0) {
            topBar
            if let attention { attentionBanner(attention) }
            Button { actions.orb() } label: {
                ConversationOrb(phase: content.phase, diameter: typeSize.isAccessibilitySize ? 112 : 168)
            }
                .buttonStyle(.pressable)
                .conversationElement("conversation.orb", label: orbLabel,
                                     value: content.orb == .none ? nil : Self.phaseName(content.phase))
                .disabled(content.orb == .none)
                .padding(.vertical, typeSize.isAccessibilitySize ? 8 : 24)
            ScrollView(.vertical) {
                captions
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 8)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: .infinity)
            bottomRow
                .padding(.top, 12)
                .padding(.bottom, 20)
        }
        .frame(maxWidth: 640)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("conversation.screen")
    }

    // MARK: Top bar

    private var topBar: some View {
        HStack(spacing: 4) {
            Button { actions.back() } label: {
                Image(systemName: "chevron.backward")
                    .font(.system(size: 20, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .foregroundStyle(Color.omniAccent)
            .conversationElement("conversation.back", label: "Back to the thread")
            Text(content.title)
                .font(.headline)
                .lineLimit(1)
                .foregroundStyle(Color.quietText)
                .accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 8)
        .frame(minHeight: 44)
    }

    private func attentionBanner(_ text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.bubble")
                .foregroundStyle(Color.omniAccent)
                .accessibilityHidden(true)
            Text(text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .conversationElement("conversation.attention", text: text)
            Button("Review") { actions.back() }
                .prominentButton()
                .conversationElement("conversation.attention.review", label: "Review in the thread")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.omniAccent.opacity(0.1)))
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .accessibilityElement(children: .contain)
    }

    // MARK: The orb

    private var orbLabel: String {
        switch content.orb {
        case .send: "Send"
        case .cutIn: "Stop and listen"
        case .resume: "Resume"
        case .none: Self.phaseName(content.phase)
        }
    }

    static func phaseName(_ phase: ConversationScreenContent.Phase) -> String {
        switch phase {
        case .preparing: "Preparing"
        case .listening: "Listening"
        case .transcribing: "Transcribing"
        case .working: "Working"
        case .speaking: "Speaking"
        case .paused: "Paused"
        }
    }

    // MARK: Captions

    @ViewBuilder private var captions: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let owner = content.ownerText {
                Text(content.ownerIsLive ? owner + "…" : owner)
                    .font(content.ownerIsLive ? .title2.weight(.medium) : .callout)
                    .foregroundStyle(content.ownerIsLive ? Color.primary : Color.quietText)
                    .fixedSize(horizontal: false, vertical: true)
                    .conversationElement("conversation.ownerCaption", text: owner)
            }
            if !content.omniSpoken.isEmpty || !content.omniUpcoming.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Omni")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.omniAccent)
                    Text("\(content.omniSpoken)\(Text(" " + content.omniUpcoming).foregroundStyle(Color.quietText))")
                        .font(.title3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                .conversationElement("conversation.omniCaption", text: content.omniSpoken + " " + content.omniUpcoming)
            }
            if !content.markers.isEmpty {
                FlowLayout(spacing: 8) {
                    ForEach(content.markers) { MarkerChip(marker: $0) }
                }
            }
            if let hint = content.hint {
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(Color.quietText)
                    .fixedSize(horizontal: false, vertical: true)
                    .conversationElement("conversation.hint", text: hint)
            }
        }
    }

    // MARK: Bottom row

    private var bottomRow: some View {
        HStack(spacing: 36) {
            RoundControl(systemImage: content.isMuted ? "mic.slash.fill" : "mic.fill", tint: content.isMuted ? Color.omniAccent : Color.primary,
                         fill: content.isMuted ? Color.omniAccent.opacity(0.16) : Color.quietText.opacity(0.16)) { actions.mute() }
                .conversationElement("conversation.mute", label: content.isMuted ? "Unmute microphone" : "Mute microphone",
                                     value: content.isMuted ? "Muted" : "Unmuted")
            RoundControl(systemImage: "keyboard", tint: Color.primary, fill: Color.quietText.opacity(0.16)) { actions.type() }
                .conversationElement("conversation.type", label: "Type instead")
            RoundControl(systemImage: "xmark", tint: Color.failureText, fill: Color.failureText.opacity(0.14), role: .destructive) { actions.end() }
                .conversationElement("conversation.end", label: "End voice session")
        }
        .frame(maxWidth: .infinity)
    }
}

/// One activity marker: a pill with a check when the tool is done and a progress symbol while it runs. The label only.
private struct MarkerChip: View {
    let marker: VoiceActivityMarker

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: marker.running ? "progress.indicator" : "checkmark")
                .foregroundStyle(marker.running ? Color.omniAccent : Color.quietText)
                .accessibilityHidden(true)
            Text(marker.label)
        }
        .font(.footnote.weight(.medium))
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Capsule().fill(Color.quietText.opacity(0.12)))
        .accessibilityElement(children: .ignore)
        .conversationElement("conversation.marker", label: marker.label, value: marker.running ? "Running" : "Done")
    }
}

/// A 56 pt round button. Its symbol keeps a fixed size so the row never grows off the screen at large text sizes.
private struct RoundControl: View {
    let systemImage: String
    let tint: Color
    let fill: Color
    var role: ButtonRole?
    let action: @MainActor () -> Void

    var body: some View {
        Button(role: role) { action() } label: {
            Image(systemName: systemImage)
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 56, height: 56)
                .background(Circle().fill(fill))
                .contentShape(Circle())
        }
        .buttonStyle(.pressable)
    }
}

/// The orb: rings while listening, a turning arc while working, bars while speaking, a quiet still core when paused.
/// Static under Reduce Motion.
private struct ConversationOrb: View {
    let phase: ConversationScreenContent.Phase
    let diameter: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.conversationOrbMotion) private var motion
    /// Drawn still, at t = 0: under Reduce Motion, or when motion is switched off (snapshot tests).
    private var still: Bool { reduceMotion || !motion }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: still || phase == .paused)) { timeline in
            drawing(at: still ? 0 : timeline.date.timeIntervalSinceReferenceDate)
        }
        .frame(width: diameter, height: diameter)
        .contentShape(Circle())
    }

    private var active: Bool { phase != .paused }

    @ViewBuilder private func drawing(at time: Double) -> some View {
        let core = diameter * 0.56
        ZStack {
            Circle().fill((active ? Color.omniAccent : Color.quietText).opacity(0.12))
            switch phase {
            case .listening:
                ForEach(0..<3, id: \.self) { ring in
                    let wave = still ? 0 : (sin(time * 2.4 - Double(ring) * 0.9) + 1) / 2
                    Circle()
                        .stroke(Color.omniAccent.opacity(0.45 - Double(ring) * 0.12), lineWidth: 2)
                        .frame(width: core + CGFloat(ring + 1) * diameter * 0.12 + CGFloat(wave) * 6)
                }
            case .preparing, .transcribing, .working:
                Circle()
                    .trim(from: 0, to: 0.28)
                    .stroke(Color.omniAccent, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                    .frame(width: diameter * 0.86)
                    .rotationEffect(.degrees(still ? -90 : (time * 220).truncatingRemainder(dividingBy: 360)))
            case .speaking, .paused:
                EmptyView()
            }
            Circle().fill(active ? Color.omniAccent : Color.quietText.opacity(0.35)).frame(width: core)
            if phase == .speaking {
                HStack(spacing: core * 0.07) {
                    ForEach(0..<5, id: \.self) { bar in
                        let rest = [0.45, 0.75, 1.0, 0.7, 0.4][bar]
                        let level = still ? rest : 0.35 + 0.65 * (sin(time * 6 + Double(bar) * 1.3) + 1) / 2
                        Capsule().fill(.background).frame(width: core * 0.08, height: core * 0.6 * level)
                    }
                }
            } else if phase == .paused {
                Image(systemName: "pause.fill")
                    .font(.system(size: core * 0.3, weight: .semibold))
                    .foregroundStyle(.background)
            }
        }
    }
}

extension EnvironmentValues {
    /// Whether the conversation orb animates. On in the app; snapshot tests switch it off so the orb draws its still
    /// Reduce Motion frame and the pictures repeat exactly (`accessibilityReduceMotion` cannot be set from a test).
    @Entry var conversationOrbMotion = true
}

/// One labelled element of the conversation screen, as drawn: its accessibility identifier, the label (or text) it
/// reads, its value and whether it is enabled. The screen reports every one it lays out, so a test can check what was
/// actually drawn without an assistive-technology client (an off-screen window has no accessibility tree).
struct ConversationScreenElement: Equatable, Sendable {
    let id: String
    let label: String
    let value: String
    let enabled: Bool
}

struct ConversationScreenElementsKey: PreferenceKey {
    static let defaultValue: [ConversationScreenElement] = []
    static func reduce(value: inout [ConversationScreenElement], nextValue: () -> [ConversationScreenElement]) {
        value.append(contentsOf: nextValue())
    }
}

private struct ConversationElementModifier: ViewModifier {
    let id: String
    let label: String?
    let value: String?
    let text: String?
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        content
            .modifier(OptionalAccessibility(label: label, value: value))
            .accessibilityIdentifier(id)
            .preference(key: ConversationScreenElementsKey.self,
                        value: [ConversationScreenElement(id: id, label: label ?? text ?? "", value: value ?? "", enabled: isEnabled)])
    }
}

private struct OptionalAccessibility: ViewModifier {
    let label: String?
    let value: String?

    func body(content: Content) -> some View {
        switch (label, value) {
        case let (label?, value?): content.accessibilityLabel(label).accessibilityValue(value)
        case let (label?, nil): content.accessibilityLabel(label)
        case let (nil, value?): content.accessibilityValue(value)
        case (nil, nil): content
        }
    }
}

private extension View {
    /// Sets the element's accessibility identifier (and label and value, when given) and reports it to
    /// `ConversationScreenElementsKey`. `text` is what a caption reads, for the report only.
    func conversationElement(_ id: String, label: String? = nil, value: String? = nil, text: String? = nil) -> some View {
        modifier(ConversationElementModifier(id: id, label: label, value: value, text: text))
    }
}
