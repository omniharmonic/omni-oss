import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// The app's shared measures. A corner, a control height or a hit area is named here once, so two
/// screens cannot drift apart. Colours are in `Colors.swift`; card measures in `CardMetrics`.
///
/// Sizes follow Apple's Human Interface Guidelines: a control is at least 44 × 44 pt under a finger
/// and 28 pt (20 at the least) under a pointer.
enum Metrics {
    /// The hit area of a control that is only a symbol, and the least height of a row that is tapped.
    #if os(iOS)
    static let control: CGFloat = 44
    #else
    static let control: CGFloat = 28
    #endif
    /// The label inside a bordered button, which adds its own padding: 44 pt in all on iPhone and
    /// iPad, the Mac's own large button height on the Mac.
    #if os(iOS)
    static let buttonLabel: CGFloat = 32
    #else
    static let buttonLabel: CGFloat = 20
    #endif
    /// Small things inside something else: code, a file chip, a thumbnail.
    static let cornerSmall: CGFloat = 8
    /// A panel inside a card.
    static let cornerInset: CGFloat = 10
    /// A card on the page.
    static let cornerCard: CGFloat = 14
    /// The message box and a message in it.
    static let cornerBubble: CGFloat = 18
    /// The reading column of a conversation and of Needs you.
    static let column: CGFloat = 820
}

/// A plain button that answers the press. `.plain` shows nothing under a finger, so a tap that is
/// slow to act looks like a tap that missed.
struct PressableButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Pressed(configuration: configuration) }

    private struct Pressed: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            configuration.label
                .opacity(configuration.isPressed && enabled ? 0.55 : 1)
                .animation(configuration.isPressed ? nil : .easeOut(duration: 0.18), value: configuration.isPressed)
        }
    }
}

extension ButtonStyle where Self == PressableButtonStyle {
    /// `.plain`, with a pressed state.
    static var pressable: PressableButtonStyle { PressableButtonStyle() }
}

/// Quiet rows where content is about to be: the page keeps its shape while it loads, instead of a
/// spinner in an empty window. Nothing shows for the first moment, so a quick answer never flashes.
struct PlaceholderRows: View {
    /// What is loading, for VoiceOver.
    let label: String
    var count = 3
    /// Each row led by a dot, as a list with symbols is.
    var symbols = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false
    @State private var dimmed = false
    @ScaledMetric(relativeTo: .body) private var line: CGFloat = 10

    private static let widths: [(CGFloat, CGFloat)] = [(0.62, 0.40), (0.48, 0.55), (0.70, 0.34), (0.40, 0.46)]

    var body: some View {
        VStack(alignment: .leading, spacing: line * 2) {
            ForEach(0..<count, id: \.self) { index in
                let width = Self.widths[index % Self.widths.count]
                HStack(alignment: .top, spacing: 10) {
                    if symbols { Circle().frame(width: line * 1.4, height: line * 1.4) }
                    VStack(alignment: .leading, spacing: line * 0.8) {
                        bar(width.0, line)
                        bar(width.1, line * 0.75)
                    }
                }
            }
        }
        .foregroundStyle(.quaternary)
        .opacity(shown ? (dimmed ? 0.55 : 1) : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { shown = true }
            // The pulse says "still working". It is a fade, not a movement; Reduce Motion gets a slower one.
            withAnimation(.easeInOut(duration: reduceMotion ? 1.8 : 0.9).repeatForever(autoreverses: true)) { dimmed = true }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityAddTraits(.updatesFrequently)
    }

    private func bar(_ fraction: CGFloat, _ height: CGFloat) -> some View {
        Capsule().frame(maxWidth: .infinity).frame(height: height)
            .scaleEffect(x: fraction, anchor: .leading)
    }
}

/// Copies text and says so: the symbol becomes a check mark for a moment.
struct CopyButton: View {
    /// What VoiceOver calls it: "Copy answer", "Copy code".
    let label: String
    let text: () -> String
    @State private var copied = 0
    @State private var confirmed = false

    var body: some View {
        Button {
            Pasteboard.copy(text())
            copied += 1
        } label: {
            Image(systemName: confirmed ? "checkmark" : "doc.on.doc")
                .contentTransition(.symbolEffect(.replace))
                .font(.callout)
                .foregroundStyle(Color.quietText)
                .frame(width: Metrics.control, height: Metrics.control)
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .help(label)
        .accessibilityLabel(confirmed ? "Copied" : label)
        .sensoryFeedback(.success, trigger: copied)
        .task(id: copied) {
            guard copied > 0 else { return }
            confirmed = true
            try? await Task.sleep(for: .seconds(1.6))
            if !Task.isCancelled { confirmed = false }
        }
    }
}

enum Pasteboard {
    @MainActor static func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }
}

extension View {
    /// Asks before work that was not saved is thrown away. While `unsaved`, a swipe cannot close the
    /// sheet; its Cancel button sets `asking`, and `discard` runs only once the person has said so.
    func confirmsDiscard(unsaved: Bool, asking: Binding<Bool>, discard: @escaping () -> Void) -> some View {
        interactiveDismissDisabled(unsaved)
            .confirmationDialog("Discard your changes?", isPresented: asking, titleVisibility: .visible) {
                Button("Discard Changes", role: .destructive, action: discard)
                Button("Keep Editing", role: .cancel) {}
            }
    }
}
