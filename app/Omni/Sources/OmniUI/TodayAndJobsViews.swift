import OmniClient
import OmniCore
import SwiftUI

/// Today: what is next, what needs a decision, what Omni is working on, today's tasks.
/// A short read-only list (product-spec.md § 8a).
struct TodayView: View {
    let session: SessionModel
    @Environment(\.openURL) private var openURL
    @State private var showingTasks = false
    @Environment(\.dynamicTypeSize) private var typeSize
    /// Room for "12:00 PM", so every title starts at the same place.
    #if os(iOS)
    @ScaledMetric(relativeTo: .callout) private var timeColumn: CGFloat = 76
    #else
    @ScaledMetric(relativeTo: .callout) private var timeColumn: CGFloat = 64
    #endif
    @Environment(\.navigator) private var navigator

    var body: some View {
        let model = session.today
        List {
            if let failure = model.phase.failure {
                Section {
                    Label(failure, systemImage: "wifi.exclamationmark").foregroundStyle(Color.quietText)
                    Button("Try Again") { Task { await model.refresh() } }
                        .disabled(model.isRefreshing)
                }
            }
            if model.phase == .loading {
                // The first read can take a few seconds (the server reads the calendar and tasks): the
                // sections it fills hold their place meanwhile.
                Section("Next") { PlaceholderRows(label: "Loading your calendar", count: 2).padding(.vertical, 6) }
                Section("Needs you") { PlaceholderRows(label: "Loading what needs you", count: 2, symbols: true).padding(.vertical, 6) }
            }
            if let notice = model.partialNotice {
                Section {
                    Label(notice, systemImage: "exclamationmark.triangle").foregroundStyle(Color.quietText)
                    Button(model.isRefreshing ? "Trying…" : "Try Again") { Task { await model.refresh() } }
                        .disabled(model.isRefreshing)
                        .accessibilityHint("Reads Today again")
                }
            }
            if model.hasContent {
            Section("Next") {
                if let problem = model.sectionProblems["agenda"] {
                    Text(problem).foregroundStyle(Color.quietText)
                } else if model.agenda.isEmpty {
                    Text("Nothing on the calendar today.").foregroundStyle(Color.quietText)
                }
                ForEach(model.agenda, id: \.noteId) { item in
                    // The time beside the title; above it at the accessibility text sizes, where
                    // a column for the time would break "9:30 AM" in two.
                    let large = typeSize.isAccessibilitySize
                    let row = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 10))
                    row {
                        Text(TodayModel.timeText(item.start) ?? "All day")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(Color.quietText)
                            .fixedSize()
                            .frame(minWidth: large ? nil : timeColumn, alignment: .leading)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                            if let location = item.location, !location.isEmpty {
                                Text(location).font(.caption).foregroundStyle(Color.quietText).lineLimit(large ? 3 : 1)
                            }
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            Section("Needs you") {
                let needs = session.todayNeedsYou
                let ids = needs.approvalIDs
                if needs.isClear {
                    Text("Nothing needs a decision.").foregroundStyle(Color.quietText)
                        .accessibilityIdentifier("today.needsYou.clear")
                }
                // "Confirm speakers" waits in Needs you; Today names it so it is not missed.
                ForEach(needs.speakerReviews) { review in
                    Button {
                        navigator.open(.needsYou)
                        session.speakers?.presentedID = review.id
                    } label: {
                        Label("\(SpeakerText.cardTitle(review)) · \(SpeakerText.cardLine(review))", systemImage: "person.2.wave.2")
                    }
                    .buttonStyle(.pressable)
                    .accessibilityHint("Opens the speakers to confirm")
                    .accessibilityIdentifier("today.speakers.\(review.id)")
                }
                ForEach(ids, id: \.self) { id in
                    if let card = session.approvals.card(for: id) {
                        Button {
                            navigator.open(.needsYou)
                        } label: {
                            Label("Approve: \(card.content.headline)", systemImage: "hand.raised")
                        }
                        .buttonStyle(.pressable)
                        .accessibilityHint("Opens Needs you")
                    }
                }
            }
            Section("Omni is working on") {
                if model.inFlight.isEmpty {
                    Text("Nothing in flight.").foregroundStyle(Color.quietText)
                }
                ForEach(model.inFlight, id: \.id) { item in
                    Button {
                        navigator.open(.thread(item.id))
                    } label: {
                        HStack {
                            Label(item.title ?? "Untitled thread", systemImage: StateStyle.symbol(item.state ?? .working))
                            Spacer()
                            if let state = item.state {
                                Text(ThreadGrouping.title(for: state)).font(.caption).foregroundStyle(Color.quietText)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.pressable)
                    .accessibilityHint("Opens the thread")
                }
            }
            Section("Tasks in this vault") {
                if let problem = session.threads.createError { Text(problem).foregroundStyle(Color.failureText) }
                if let problem = model.sectionProblems["tasks"] {
                    Text(problem).foregroundStyle(Color.quietText)
                } else if model.tasks.isEmpty {
                    Text("No open tasks.").foregroundStyle(Color.quietText)
                }
                ForEach(Array(model.tasks.prefix(5)), id: \.noteId) { task in
                    taskRow(task)
                }
                Button("Show All Tasks", systemImage: "list.bullet") { showingTasks = true }
                    .accessibilityHint("Opens the task list. More tasks can be loaded in pages.")

            }
            }
        }
        .sheet(isPresented: $showingTasks) {
            NavigationStack {
                List {
                    if let notice = model.tasksNotice { Text(notice).font(.caption).foregroundStyle(Color.quietText) }
                    if let problem = model.tasksPhase.failure {
                        Text(problem).foregroundStyle(Color.failureText)
                        Button("Try Again") { Task { await model.retryTasks() } }.disabled(model.isLoadingTasks)
                    }
                    if let problem = session.threads.createError { Text(problem).foregroundStyle(Color.failureText) }
                    ForEach(model.expandedTasks, id: \.noteId) { task in taskRow(task) }
                    if model.isLoadingTasks {
                        if model.expandedTasks.isEmpty { PlaceholderRows(label: "Loading tasks", count: 4).padding(.vertical, 6) }
                        else { ProgressView().controlSize(.small).frame(maxWidth: .infinity).accessibilityLabel("Loading more tasks") }
                    }
                    else if model.tasksPhase == .loaded, model.tasksNext != nil {
                        Button("Load More Tasks") { Task { await model.loadTasks() } }
                    } else if model.tasksPhase == .loaded, model.expandedTasks.isEmpty {
                        Text("No open tasks.").foregroundStyle(Color.quietText)
                    }
                }
                .navigationTitle("Tasks in this vault")
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showingTasks = false } } }
                .refreshable { await model.loadTasks(reset: true) }
                .task { await model.loadTasks(reset: true) }
            }
        }
        .navigationTitle(Date.now.formatted(.dateTime.weekday(.wide).month().day()))
        .refreshable { await session.refreshToday() }
        #if os(macOS)
        // iPhone and iPad pull the list down to refresh.
        .toolbar { MacRefreshButton(refreshing: model.isRefreshing && model.hasContent) { Task { await session.refreshToday() } } }
        #endif
        .task { await session.refreshToday() }
    }
    @ViewBuilder private func taskRow(_ task: OmniToday.TaskItem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            // No circle before the title: it reads as a check box, and nothing here completes a task.
            HStack(alignment: .firstTextBaseline) {
                Text(task.title)
                Spacer()
                if let due = TodayModel.dueText(task.due) ?? task.due.flatMap({ $0.isEmpty ? nil : String($0.prefix(10)) }) { Text(due).font(.caption).foregroundStyle(Color.quietText) }
            }
            let actions = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
            actions {
                Button(session.taskThreadID(task) != nil ? "Open Conversation" : "Run with Omni", systemImage: session.taskThreadID(task) != nil ? "bubble.left" : "play.fill") {
                    Task {
                        if await session.startTask(task), case .thread(let id) = session.destination {
                            showingTasks = false
                            navigator.open(.thread(id))
                        }
                    }
                }
                .accessibilityLabel("\(session.taskThreadID(task) != nil ? "Open conversation for" : "Run with Omni:") \(task.title)")
                .disabled(session.threads.isCreating)
                .buttonStyle(.borderless)
                .accessibilityHint(session.taskThreadID(task) != nil ? "Opens the conversation already linked to this task" : "Starts a conversation with this task as context")
                if let link = PrismSourceLink(web: task.link, noteID: task.noteId) {
                    Button("Open Task") {
                        SourceLinkOpener.open(link, with: openURL)
                    }
                    .buttonStyle(.borderless)
                    .contextMenu { Button("Open in Browser") { openURL(link.web) } }
                }
            }.font(.callout)
        }
        .padding(.vertical, 4)
    }

}

/// Recurring jobs: what runs on a schedule, with pause and resume.
struct JobsView: View {
    let model: JobsModel
    @State private var adding = false
    @State private var editing: OmniJob?

    var body: some View {
        List {
            if let failure = model.phase.failure {
                Section {
                    Label(failure, systemImage: "wifi.exclamationmark").foregroundStyle(Color.quietText)
                    Button("Try Again") { Task { await model.refresh() } }
                }
            }
            if let problem = model.actionProblem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(Color.quietText)
            }
            if model.phase == .loading, model.jobs.isEmpty {
                PlaceholderRows(label: "Loading recurring jobs", count: 3, symbols: true).padding(.vertical, 6)
            }
            if model.phase == .loaded, model.jobs.isEmpty {
                Text("No recurring jobs.").foregroundStyle(Color.quietText)
            }
            ForEach(model.jobs) { job in
                VStack(alignment: .leading, spacing: 8) {
                    JobRow(job: job, busy: model.busyJobID == job.id) {
                        Task { await model.toggle(job) }
                    }
                    if model.canManage {
                        Button(job.noAgent == true || job.script != nil || job.monitorScript != nil || (job.monitor != nil && job.monitor?.isNull != true) ? (job.canEdit == true ? "Edit Script Schedule" : "View Script Schedule") : "Edit Job") { editing = job }
                            .accessibilityHint(JobPresentation.name(job))
                    }
                }
            }
        }
        .navigationTitle("Recurring")
        .sheet(isPresented: $adding) { JobEditor(model: model, job: nil) }
        .sheet(item: $editing) { JobEditor(model: model, job: $0) }
        .toolbar { if model.canManage { Button("Add Job", systemImage: "plus") { adding = true } } }
        .refreshable { await model.refresh() }
        #if os(macOS)
        .toolbar { MacRefreshButton(refreshing: false) { Task { await model.refresh() } } }
        #endif
        .task { await model.refresh() }
    }
}

struct JobRow: View {
    let job: OmniJob
    let busy: Bool
    let toggle: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let paused = JobPresentation.isPaused(job)
        // The button beside the text; under it at the accessibility text sizes, where side by
        // side leaves the name a column one syllable wide.
        let row = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(alignment: .center, spacing: 10))
        row {
            Image(systemName: paused ? "pause.circle" : "arrow.triangle.2.circlepath")
                .foregroundStyle(Color.quietText)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(JobPresentation.name(job)).foregroundStyle(paused ? Color.quietText : Color.primary)
                Text(details(paused)).font(.caption).foregroundStyle(Color.quietText).fixedSize(horizontal: false, vertical: true)
                if let error = job.lastError, !error.isEmpty {
                    Text(error).font(.caption).foregroundStyle(Color.warningText).fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            if !typeSize.isAccessibilitySize { Spacer(minLength: 8) }
            if busy {
                ProgressView().controlSize(.small).accessibilityLabel("Working")
            } else {
                Button(paused ? "Resume" : "Pause", action: toggle)
                    .disabled(paused && job.canResume == false)
                    #if os(iOS)
                    .buttonStyle(.bordered) // its own target: a tap on the row's text pauses nothing
                    #else
                    .controlSize(.small)
                    #endif
                    .fixedSize()
                    .accessibilityLabel("\(paused ? "Resume" : "Pause") \(JobPresentation.name(job))")
            }
        }
    }

    private func details(_ paused: Bool) -> String {
        var parts: [String] = []
        if paused { parts.append("Paused") }
        if let schedule = JobPresentation.scheduleWithZone(job) { parts.append(schedule) }
        if !paused, let next = JobPresentation.date(job.nextRunAt) {
            parts.append("next \(next.formatted(date: .abbreviated, time: .shortened))")
        }
        if let last = JobPresentation.lastRun(job) { parts.append(last) }
        return parts.joined(separator: " · ")
    }
}
