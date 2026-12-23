import AVFoundation
import OmniCore
import PrismModels
import SwiftUI

enum SpeakerText {
    static func minutes(_ row: SpeakerReview.Row) -> String {
        row.minutes == 0 ? "Barely spoke" : row.minutes == 1 ? "1 min spoken" : "\(row.minutes) min spoken"
    }
    static func cardTitle(_ review: SpeakerReview) -> String { "Confirm speakers · \(review.title)" }
    /// "2 to check", or what was named when nothing is left to answer.
    static func cardLine(_ review: SpeakerReview) -> String {
        if review.pending > 0 { return review.pending == 1 ? "1 speaker to check" : "\(review.pending) speakers to check" }
        let named = review.autoRows.count + review.answers.values.filter { $0.choice != .skip }.count
        return named == 1 ? "1 speaker named · tap to review" : "\(named) speakers named · tap to review"
    }
    static func confidence(_ row: SpeakerReview.Row) -> String {
        switch row.confidence {
        case "high": return "Sure"
        case "medium": return "Fairly sure"
        default: return "Not sure"
        }
    }
}

/// The "Confirm speakers · <title>" card at the top of Needs you. A tap opens the review.
struct SpeakerReviewCard: View {
    let model: SpeakerReviewsModel
    let review: SpeakerReview

    var body: some View {
        Button { model.presentedID = review.id } label: {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "person.2.wave.2").font(.title3).foregroundStyle(Color.omniAccent).frame(width: 28).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(SpeakerText.cardTitle(review)).font(.headline).fixedSize(horizontal: false, vertical: true)
                    Text(SpeakerText.cardLine(review)).font(.callout).foregroundStyle(review.pending > 0 ? Color.primary : Color.quietText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(Color.quietText).accessibilityHidden(true)
            }
            .padding(CardMetrics.padding)
            .frame(maxWidth: .infinity, minHeight: CardMetrics.minTouch, alignment: .leading)
            .background(.background, in: RoundedRectangle(cornerRadius: CardMetrics.corner))
            .overlay(RoundedRectangle(cornerRadius: CardMetrics.corner).strokeBorder(review.pending > 0 ? AnyShapeStyle(Color.omniAccent) : AnyShapeStyle(.separator)))
            .contentShape(RoundedRectangle(cornerRadius: CardMetrics.corner))
        }
        .buttonStyle(.pressable)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(SpeakerText.cardTitle(review)). \(SpeakerText.cardLine(review))")
        .accessibilityHint("Opens the speakers to confirm")
        .accessibilityIdentifier("speakers.card.\(review.id)")
    }
}

/// Plays one row's clip; one clip at a time.
@MainActor @Observable
final class SpeakerClipPlayer: NSObject, AVAudioPlayerDelegate {
    private(set) var playing: String?
    private(set) var loading: String?
    @ObservationIgnored private var player: AVAudioPlayer?

    func toggle(_ key: String, load: @escaping @MainActor () async -> Data?) async {
        if playing == key { stop(); return }
        stop()
        loading = key
        defer { if loading == key { loading = nil } }
        guard let data = await load(), loading == key else { return }
        do {
            #if os(iOS)
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
            try AVAudioSession.sharedInstance().setActive(true)
            #endif
            let p = try AVAudioPlayer(data: data)
            guard p.duration <= 120 else { return }
            p.delegate = self
            player = p
            if p.prepareToPlay(), p.play() { playing = key } else { player = nil }
        } catch {
            player = nil
        }
    }

    func stop() {
        player?.stop()
        player = nil
        playing = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.stop() }
    }
}

/// One meeting's speakers: a section per row Omni is asking about, then the ones it named itself.
struct SpeakerReviewView: View {
    let model: SpeakerReviewsModel
    let id: String
    @Environment(\.dismiss) private var dismiss
    @State private var player = SpeakerClipPlayer()
    @State private var picking: SpeakerReview.Row?
    @State private var changing: Set<String> = []
    @State private var showsAuto = false

    var body: some View {
        NavigationStack {
            Group {
                if let review = model.review(id) { content(review) }
                else if let notice = model.notice(for: id) { ContentUnavailableView(notice, systemImage: "wifi.exclamationmark") }
                else { ProgressView("Loading speakers…") }
            }
            .navigationTitle(model.review(id)?.title ?? "Confirm speakers")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.accessibilityIdentifier("speakers.done")
                }
            }
        }
        .onDisappear { player.stop() }
        .sheet(item: $picking) { row in
            if let review = model.review(id) {
                SpeakerPicker(review: review, row: row) { name, email in
                    picking = nil
                    changing.remove(row.id)
                    Task { await model.answer(id, rowID: row.id, choice: .other, name: name, email: email) }
                } cancel: { picking = nil }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 560)
        #endif
    }

    private func content(_ review: SpeakerReview) -> some View {
        Form {
            Section {
                Text(review.pending > 0
                     ? "Omni isn’t sure who these speakers were. Listen to a clip if it helps, then confirm or name them."
                     : "Every speaker is named. Correct anything that isn’t right.")
                    .font(.callout).foregroundStyle(Color.quietText)
                    .fixedSize(horizontal: false, vertical: true)
                if let notice = model.notice(for: review.id) {
                    Label(notice, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(Color.warningText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            ForEach(review.askRows) { row in
                Section { askRow(review, row) } header: {
                    Text(row.label).accessibilityAddTraits(.isHeader)
                }
            }
            if !review.autoRows.isEmpty {
                Section {
                    DisclosureGroup(isExpanded: $showsAuto) {
                        ForEach(review.autoRows) { autoRow(review, $0) }
                    } label: {
                        Text("Named automatically (\(review.autoRows.count))").font(.headline)
                    }
                    .accessibilityIdentifier("speakers.auto")
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private func askRow(_ review: SpeakerReview, _ row: SpeakerReview.Row) -> some View {
        let busy = model.isBusy(review.id, row.id)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(row.guessLine).font(.headline)
                Spacer(minLength: 8)
                if busy { ProgressView().controlSize(.small).accessibilityLabel("Saving") }
            }
            Text(row.guess == nil ? SpeakerText.minutes(row) : "\(SpeakerText.minutes(row)) · \(SpeakerText.confidence(row))").font(.callout).foregroundStyle(Color.quietText)
            if let voice = row.voice {
                Label(voice.line, systemImage: "waveform").font(.callout).foregroundStyle(Color.quietText)
                    .accessibilityIdentifier("speakers.row.\(row.id).voice")
            }
            ForEach(Array(row.reasons.enumerated()), id: \.offset) { _, reason in
                Text(reason).font(.caption).foregroundStyle(Color.quietText).fixedSize(horizontal: false, vertical: true)
            }
            if let quote = row.quote {
                Text("“\(quote)”").font(.callout).italic().fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("They said: \(quote)")
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("speakers.row.\(row.id)")
        if row.hasClip { clipButton(review, row) }
        if let answer = review.answers[row.id], !changing.contains(row.id) {
            HStack {
                Label(answer.choice == .skip ? "Skipped" : "It was \(answer.summary)", systemImage: answer.choice == .skip ? "forward" : "checkmark.circle.fill")
                    .foregroundStyle(answer.choice == .skip ? Color.quietText : Color.omniAccent)
                Spacer()
                Button("Change") { changing.insert(row.id) }
                    .buttonStyle(.borderless).touchTarget()
                    .accessibilityLabel("Change the answer for \(row.label)")
            }
        } else {
            answerButtons(review, row).disabled(busy)
        }
    }

    /// Minutes-style answers: the guess (pre-selected, prominent), then the people on the invite as
    /// one-tap choices, then anyone else, or skip.
    @ViewBuilder private func answerButtons(_ review: SpeakerReview, _ row: SpeakerReview.Row) -> some View {
        let picks = review.quickPicks(for: row)
        let invited = picks.filter { pick in !(row.guess.map { pick.isSamePerson(as: $0) } ?? false) }
        if let guess = row.guess {
            Button("Yes, \(guess.name)") {
                changing.remove(row.id)
                Task { await model.answer(review.id, rowID: row.id, choice: .confirm) }
            }
            .prominentButton().touchTarget()
            .accessibilityIdentifier("speakers.row.\(row.id).confirm")
        }
        if !invited.isEmpty {
            Text(row.guess == nil ? "Who was it?" : "Or one of the invitees").font(.caption).foregroundStyle(Color.quietText)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { inviteeButtons(review, row, invited) }
                VStack(alignment: .leading, spacing: 8) { inviteeButtons(review, row, invited) }
            }
        }
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { buttons(review, row) }
            VStack(alignment: .leading, spacing: 8) { buttons(review, row) }
        }
    }

    @ViewBuilder private func inviteeButtons(_ review: SpeakerReview, _ row: SpeakerReview.Row, _ people: [SpeakerReview.Person]) -> some View {
        ForEach(people, id: \.self) { person in
            Button(person.name) {
                changing.remove(row.id)
                Task { await model.answer(review.id, rowID: row.id, choice: .other, name: person.name, email: person.email) }
            }
            .buttonStyle(.bordered).touchTarget()
            .accessibilityLabel("It was \(person.name)")
            .accessibilityIdentifier("speakers.row.\(row.id).pick")
        }
    }

    @ViewBuilder private func buttons(_ review: SpeakerReview, _ row: SpeakerReview.Row) -> some View {
        Button("Someone else…") { picking = row }
            .buttonStyle(.bordered).touchTarget()
            .accessibilityIdentifier("speakers.row.\(row.id).other")
        Button("Skip") {
            changing.remove(row.id)
            Task { await model.answer(review.id, rowID: row.id, choice: .skip) }
        }
        .buttonStyle(.bordered).touchTarget()
        .accessibilityIdentifier("speakers.row.\(row.id).skip")
    }

    private func clipButton(_ review: SpeakerReview, _ row: SpeakerReview.Row) -> some View {
        let key = "\(review.id)/\(row.id)"
        let playing = player.playing == key
        return Button {
            Task { await player.toggle(key) { await model.clip(review.id, rowID: row.id) } }
        } label: {
            HStack(spacing: 6) {
                if player.loading == key { ProgressView().controlSize(.small) }
                else { Image(systemName: playing ? "pause.fill" : "play.fill") }
                Text(playing ? "Pause" : "Play clip")
            }
        }
        .buttonStyle(.borderless).touchTarget()
        .accessibilityLabel(playing ? "Pause \(row.label)’s clip" : "Play \(row.label)’s clip")
        .accessibilityIdentifier("speakers.row.\(row.id).clip")
    }

    private func autoRow(_ review: SpeakerReview, _ row: SpeakerReview.Row) -> some View {
        let answer = review.answers[row.id]
        return ViewThatFits(in: .horizontal) {
            HStack { autoText(row, answer); Spacer(); notRight(row) }
            VStack(alignment: .leading, spacing: 6) { autoText(row, answer); notRight(row) }
        }
        .accessibilityIdentifier("speakers.auto.\(row.id)")
    }

    private func autoText(_ row: SpeakerReview.Row, _ answer: SpeakerReview.Answer?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(answer.map { $0.choice == .skip ? "\(row.guess?.name ?? row.label) (left as is)" : $0.summary } ?? row.guess?.name ?? row.label).font(.body)
            Text(answer == nil ? SpeakerText.minutes(row) : "\(SpeakerText.minutes(row)) · corrected").font(.caption).foregroundStyle(Color.quietText)
        }
        .accessibilityElement(children: .combine)
    }

    private func notRight(_ row: SpeakerReview.Row) -> some View {
        Button("Not right") { picking = row }
            .buttonStyle(.borderless).touchTarget()
            .accessibilityLabel("\(row.guess?.name ?? row.label) is not right")
            .accessibilityIdentifier("speakers.auto.\(row.id).notRight")
    }
}

/// "Someone else…": the meeting's people first, then any name (and an optional email).
struct SpeakerPicker: View {
    let review: SpeakerReview
    let row: SpeakerReview.Row
    let choose: (String, String?) -> Void
    let cancel: () -> Void
    @State private var name = ""
    @State private var email = ""

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedEmail: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var emailOK: Bool { trimmedEmail.isEmpty || trimmedEmail.range(of: #"^[^\s@]+@[^\s@]+\.[^\s@]+$"#, options: .regularExpression) != nil }
    private var canSave: Bool { !trimmedName.isEmpty && trimmedName.count <= 120 && emailOK }

    private func people(_ title: String, _ list: [SpeakerReview.Person]) -> some View {
        Section(title) {
            ForEach(list, id: \.self) { person in
                Button { choose(person.name, person.email) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(person.name).foregroundStyle(Color.primary)
                        if let email = person.email { Text(email).font(.caption).foregroundStyle(Color.quietText) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .touchTarget()
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("speakers.picker.candidate")
            }
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                let others = review.candidates.filter { $0.name != row.guess?.name }
                let invited = others.filter(\.isInvited)
                let heard = others.filter { !$0.isInvited }
                if !invited.isEmpty { people("Invited", invited) }
                if !heard.isEmpty { people(invited.isEmpty ? "People in this meeting" : "Also in this meeting", heard) }
                Section("Someone else") {
                    TextField("Name", text: $name)
                        .textContentType(.name)
                        .accessibilityIdentifier("speakers.picker.name")
                    TextField("Email (optional)", text: $email)
                        .textContentType(.emailAddress)
                        #if os(iOS)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("speakers.picker.email")
                    if !emailOK { Text("That email doesn’t look right.").font(.caption).foregroundStyle(Color.warningText) }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Who is \(row.label)?")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { choose(trimmedName, trimmedEmail.isEmpty ? nil : trimmedEmail) }
                        .disabled(!canSave)
                        .accessibilityIdentifier("speakers.picker.save")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 420)
        #endif
    }
}
