import OmniClient
import OmniCore
import PrismTransport
import SwiftUI

struct JobEditor: View {
    let model: JobsModel
    let job: OmniJob?
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var schedule: String
    @State private var prompt: String
    @State private var key = IdempotencyKey.random()
    @State private var lastAttempt: NewJob?
    @State private var confirmDelete = false
    @State private var askingToDiscard = false
    private let original: [String]
    private var unsaved: Bool { editable && [name, schedule, prompt] != original }
    private var scriptJob: Bool { job?.noAgent == true || job?.script != nil || job?.monitorScript != nil || (job?.monitor != nil && job?.monitor?.isNull != true) }
    private var editable: Bool { job == nil || job?.canEdit == true || (!scriptJob && job?.canEdit == nil) }
    init(model: JobsModel, job: OmniJob?) {
        self.model = model; self.job = job
        let raw = job?.schedule
        let values = [
            job.map(JobPresentation.name) ?? "",
            raw?.stringValue ?? raw?["expr"]?.stringValue ?? raw?["value"]?.stringValue ?? "0 8 * * *",
            job?.prompt ?? "",
        ]
        original = values
        _name = State(initialValue: values[0])
        _schedule = State(initialValue: values[1])
        _prompt = State(initialValue: values[2])
    }
    var body: some View {
        NavigationStack {
            Form {
                if scriptJob {
                    Section {
                        Text("Script job").font(.headline)
                        if job?.reviewedScript == true {
                            Text("Verified local nudge runner. You can change its name and schedule; instructions, script and delivery stay unchanged.").foregroundStyle(Color.quietText)
                            TextField("Name", text: $name)
                            LabeledContent("Schedule") { TextField("Schedule", text: $schedule, prompt: Text("Cron or interval")).labelsHidden().multilineTextAlignment(.trailing) }
                        } else {
                            Text("This existing runner is read-only. You can pause or delete its schedule from Recurring. Running and resuming require a reviewed migration.").foregroundStyle(Color.quietText)
                            Text(name)
                            Text(JobPresentation.schedule(job!) ?? "Schedule unavailable")
                        }
                    }
                } else {
                    Section("Agent job") {
                        TextField("Name", text: $name)
                        LabeledContent("Schedule") { TextField("Schedule", text: $schedule, prompt: Text("Cron or interval")).labelsHidden().multilineTextAlignment(.trailing) }
                        TextField("Instructions", text: $prompt, axis: .vertical).lineLimit(5...12)
                    }
                    Section {
                        if let job {
                            Text("Delivery: \(job.deliver?.stringValue ?? job.deliver?.canonicalJSON ?? "not reported")")
                            Text("Editing these fields preserves delivery, skills and other runner settings.").foregroundStyle(Color.quietText)
                        } else {
                            Text("Runs locally. Outward actions become drafts for your approval.").foregroundStyle(Color.quietText)
                        }
                    }
                }
                if let problem = model.actionProblem { Text(problem).foregroundStyle(Color.warningText) }
                if let job {
                    Section {
                        if job.canRun == true || (!scriptJob && job.canRun == nil) {
                            Button { Task { await model.run(job) } } label: {
                                HStack(spacing: 8) {
                                    Text(model.busyJobID == job.id ? "Starting…" : "Run Now")
                                    if model.busyJobID == job.id { ProgressView().controlSize(.small).accessibilityHidden(true) }
                                }
                            }
                            .disabled(model.busyJobID != nil)
                            if let started = model.started, started.jobID == job.id {
                                Label("Started at \(started.at.formatted(date: .omitted, time: .shortened)). It runs in the background.", systemImage: "checkmark.circle")
                                    .font(.callout)
                                    .accessibilityIdentifier("job.started")
                            } else {
                                Text("Starts a run in the background now, as well as on schedule.").font(.caption).foregroundStyle(Color.quietText)
                            }
                        }
                        Button("Delete Schedule", role: .destructive) { confirmDelete = true }
                    }
                }
            }
            .formStyle(.grouped)
            .confirmsDiscard(unsaved: unsaved, asking: $askingToDiscard) { dismiss() }
            .navigationTitle(job == nil ? "New Recurring Job" : "Recurring Job")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(editable ? "Cancel" : "Close") { if unsaved { askingToDiscard = true } else { dismiss() } } }
                if editable {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            Task {
                                let new = NewJob(name: name, schedule: schedule, prompt: prompt, deliver: job == nil ? "local" : nil)
                                if job == nil, model.creationDefinitelyRejected, let lastAttempt, lastAttempt != new { key = .random() }
                                lastAttempt = new
                                if await model.save(new: new, key: key, editing: job) { dismiss() }
                            }
                        }
                        .disabled(model.busyJobID != nil || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || schedule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (job == nil && prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                    }
                }
            }
            .confirmationDialog("Delete this recurring schedule? Its conversation and history will remain.", isPresented: $confirmDelete, titleVisibility: .visible) {
                if let job { Button("Delete Schedule", role: .destructive) { Task { if await model.remove(job) { dismiss() } } } }
                Button("Cancel", role: .cancel) {}
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 420)
        #endif
    }
}
