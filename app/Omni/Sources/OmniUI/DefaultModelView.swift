import OmniClient
import OmniCore
import SwiftUI

/// Settings → Default Model: the model the agent uses everywhere nothing else is chosen. The
/// list is the server's allowlist; a model the agent cannot reach is greyed out with the reason.
/// Changing it asks first: it changes Telegram, scheduled jobs and meetings too.
struct DefaultModelView: View {
    let model: DefaultModelSettings
    @State private var asking: ModelMenuEntry?

    var body: some View {
        Form {
            Section {
                LabeledContent("Default") {
                    Text(model.current?.model ?? (model.phase == .loading ? "Loading…" : "Not reported"))
                        .textSelection(.enabled)
                }
                .accessibilityIdentifier("default-model.current")
                if let failure = model.phase.failure {
                    Text(failure).foregroundStyle(Color.warningText)
                    Button("Try Again") { Task { await model.refresh() } }
                }
            } footer: {
                Text("What the agent reports now. Used in Telegram, scheduled jobs, meetings and every conversation that has no model of its own. A conversation with its own model keeps it.")
            }
            if !model.models.isEmpty {
                Section {
                    ForEach(model.models) { entry in
                        row(entry)
                    }
                } header: {
                    Text("Change To")
                } footer: {
                    if let note = model.readOnlyNote {
                        Text(note).accessibilityIdentifier("default-model.read-only")
                    }
                }
            } else if model.phase == .loaded {
                Section {
                    Text("This server offers no list of models to choose from.").foregroundStyle(Color.quietText)
                }
            }
            if let problem = model.problem {
                Section {
                    Text(problem)
                        .foregroundStyle(Color.failureText)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("default-model.problem")
                }
            }
            if let outcome = model.outcome {
                Section {
                    Text(outcome)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("default-model.outcome")
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Default Model")
        .task { await model.refresh() }
        .refreshable { await model.refresh() }
        .confirmationDialog(
            asking.map { "Use \($0.model) by default?" } ?? "",
            isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }),
            titleVisibility: .visible,
            presenting: asking
        ) { entry in
            Button("Change Default") { Task { await model.choose(entry) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This changes Omni everywhere: Telegram, scheduled jobs, meetings and conversations without their own model. Conversations with their own model keep it.")
        }
    }

    private func row(_ entry: ModelMenuEntry) -> some View {
        Button {
            asking = entry
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.model).foregroundStyle(entry.available ? AnyShapeStyle(.primary) : AnyShapeStyle(Color.quietText))
                    Text(entry.menuDetail).font(.footnote).foregroundStyle(Color.quietText)
                }
                Spacer()
                if model.changing == entry.choice {
                    ProgressView().accessibilityLabel("Changing the default model")
                } else if entry.choice == model.current {
                    Image(systemName: "checkmark").foregroundStyle(Color.omniAccent).accessibilityLabel("Current default")
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .disabled(!model.canChoose(entry))
        .accessibilityIdentifier("default-model.\(entry.id)")
    }
}
