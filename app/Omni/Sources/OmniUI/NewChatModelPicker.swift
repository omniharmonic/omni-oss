import OmniClient
import OmniCore
import SwiftUI

/// The model chip in the New Chat box. It looks and reads like the chip inside a conversation
/// (`ThreadModelPicker`), but nothing is sent when a model is picked: the choice goes with the
/// request that creates the chat.
struct NewChatModelPicker: View {
    let model: NewChatModel

    var body: some View {
        Menu {
            Section("Model for this conversation") {
                entry("Default", detail: model.menu?.hermesDefault?.model, choice: nil)
                ForEach(model.menu?.models ?? []) { item in
                    entry(item.model, detail: item.menuDetail, choice: item.choice)
                        .disabled(!item.available)
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(model.chipName).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").imageScale(.small).accessibilityHidden(true)
            }
            .font(.subheadline)
            .foregroundStyle(Color.quietText)
            .padding(.horizontal, 6)
            .frame(minHeight: Composer<EmptyView>.actionSize)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.pressable)
        .menuIndicator(.hidden)
        .help("Model: \(model.label)")
        .accessibilityLabel("Model: \(model.label)")
        .accessibilityHint("Chooses the model this new conversation starts on")
        .accessibilityIdentifier("newChat.model")
    }

    private func entry(_ name: String, detail: String?, choice: ModelChoice?) -> some View {
        Button {
            model.choose(choice)
        } label: {
            Text(name)
            if let detail { Text(detail) }
            if model.choice == choice { Image(systemName: "checkmark") }
        }
    }
}
