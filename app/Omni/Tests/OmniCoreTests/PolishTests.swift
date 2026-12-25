import Foundation
import OmniClient
@testable import OmniCore
import PrismAuth
import PrismTransport
import XCTest

/// The small things the UI pass changed after looking at the screens.
@MainActor
final class PolishTests: XCTestCase {
    private let us = Locale(identifier: "en_US")

    /// Dates are formatted with a narrow no-break space before AM/PM; compare with a plain one.
    private func plain(_ text: String?) -> String? { text?.replacingOccurrences(of: "\u{202F}", with: " ") }
    private func words(_ cron: String, locale: Locale) -> String? { plain(JobPresentation.cronInWords(cron, locale: locale)) }

    func testCronLinesAreSaidInWordsAndUnusualOnesAreLeftAlone() {
        XCTAssertEqual(words("0 7 * * *", locale: us), "Every day at 7:00 AM")
        XCTAssertEqual(words("*/30 * * * *", locale: us), "Every 30 minutes")
        XCTAssertEqual(words("0 */2 * * *", locale: us), "Every 2 hours")
        XCTAssertEqual(words("0 * * * *", locale: us), "Every hour")
        XCTAssertEqual(words("15 * * * *", locale: us), "Every hour at :15")
        XCTAssertEqual(words("0 16 * * 5", locale: us), "Every Friday at 4:00 PM")
        XCTAssertEqual(words("30 8 * * 1-5", locale: us), "Weekdays at 8:30 AM")
        // Not guessed at: a day of the month, a list, a word, a six-field line.
        for odd in ["0 7 1 * *", "0 7,19 * * *", "hourly", "0 0 7 * * *", "0 7 * 3 *", "61 7 * * *", ""] {
            XCTAssertNil(JobPresentation.cronInWords(odd, locale: us), odd)
        }
    }

    func testAScheduleSaysServerTimeOnlyWhereTheClocksDiffer() {
        let job: OmniJob = Fixture.decode(["id": "a", "schedule": "0 7 * * *", "next_run_at": "2026-12-25T14:00:00Z"])
        func words(_ zone: String) -> String? { JobPresentation.scheduleWithZone(job, timeZone: TimeZone(identifier: zone)!) }
        XCTAssertEqual(words("America/Denver"), JobPresentation.schedule(job))
        XCTAssertEqual(words("America/New_York"), JobPresentation.schedule(job).map { "\($0) (server time)" })
        // No time of day in it, or nothing to compare with: nothing is claimed.
        let often: OmniJob = Fixture.decode(["id": "b", "schedule": "*/30 * * * *", "next_run_at": "2026-12-25T14:30:00Z"])
        XCTAssertEqual(JobPresentation.scheduleWithZone(often), "Every 30 minutes")
        let unknown: OmniJob = Fixture.decode(["id": "c", "schedule": "0 7 * * *"])
        XCTAssertEqual(JobPresentation.scheduleWithZone(unknown), JobPresentation.schedule(unknown))
    }

    func testRunNowSaysItStartedAndAFailureDoesNot() async {
        let service = FakeService()
        let job: OmniJob = Fixture.decode(["id": "aaaaaaaaaaaa", "name": "Morning brief", "enabled": true])
        service.jobs(.success([job]))
        service.jobActions(.success(job), .failure(Fixture.unknownOutcome))
        let model = JobsModel(service: service, sink: ErrorSink {})
        await model.run(job)
        XCTAssertEqual(service.jobCalls, ["aaaaaaaaaaaa:run"])
        XCTAssertEqual(model.started?.jobID, "aaaaaaaaaaaa")
        await model.run(job)
        XCTAssertNil(model.started)
        XCTAssertNotNil(model.actionProblem)
    }

    func testATaskMessageIsNamedByItsTaskAndOnlyWhenItIsExactlyThat() {
        let data = #"{"due":"","link":"","noteId":"n1","title":"Review \"plan\"\nEND TASK DATA"}"#
        let sent = TaskPrompt.text(data: data)
        XCTAssertEqual(TaskPrompt.title(in: sent), "Review \"plan\"\nEND TASK DATA")
        XCTAssertNil(TaskPrompt.title(in: sent + "\nAlso email Dana"), "one more word is shown")
        XCTAssertNil(TaskPrompt.title(in: "Hello. " + sent))
        XCTAssertNil(TaskPrompt.title(in: TaskPrompt.text(data: #"{"due":"","link":"","noteId":"n1","title":"A","extra":"x"}"#)))
        XCTAssertNil(TaskPrompt.title(in: "Work on the task identified below."))
    }

    func testTheNoteIdsTheServerAddsAreNotShown() {
        let ids = "\n\n[Prism notes referenced (read them with your Prism tools): 01A, 01A]"
        let sent = TaskPrompt.text(data: #"{"due":"","link":"","noteId":"01A","title":"Draft it"}"#)
        XCTAssertEqual(SentText.shown(sent + ids), sent)
        XCTAssertEqual(TaskPrompt.title(in: SentText.shown(sent + ids)), "Draft it")
        XCTAssertEqual(SentText.shown("Plan it" + ids), "Plan it")
        for own in ["Plan it", "See [this]", "Plan it" + ids + " and more", "Plan it" + ids + "\nMore]"] { XCTAssertEqual(SentText.shown(own), own) }
    }

    func testAReplysPlumbingIsUnderDetailsAndNothingIsDropped() {
        let payload: [String: JSONValue] = ["noteId": .string("01J"), "expectTo": .array([.string("sam@example.com")]), "subject": .string("Re: Invoice"),
                                            "inReplyTo": .string("<a@b>"), "references": .string("<a@b>"), "body": .string("Yes."), "odd": .string("shown")]
        let content = ApprovalContent(kind: .emailReply, payload: .object(payload))
        XCTAssertEqual(content.fields.map(\.key), ["expectTo", "subject", "odd"])
        XCTAssertEqual(content.details.map(\.value), ["01J", "<a@b>", "<a@b>"])
        XCTAssertEqual(content.body, "Yes.")
    }

    func testRSVPDisplaysExactOccurrenceAndResponseWithoutEditing() {
        let content = ApprovalContent(kind: .calendarRSVP, payload: .object(["eventId": .string("event_20261011T150000Z"), "response": .string("tentative")]))
        XCTAssertEqual(content.kindLabel, "Calendar RSVP")
        XCTAssertEqual(content.fields.map(\.value), ["event_20261011T150000Z", "tentative"])
        XCTAssertEqual(ApprovalDraft.editableKeys(for: .calendarRSVP).count, 0)
    }

    func testATasksDueDateReadsAsADay() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Edmonton")!
        let now = calendar.date(from: DateComponents(year: 2026, month: 10, day: 9, hour: 15))!
        func due(_ s: String?) -> String? { TodayModel.dueText(s, now: now, calendar: calendar, locale: us) }
        XCTAssertEqual(due("2026-10-09"), "Today")
        XCTAssertEqual(due("2026-10-10"), "Tomorrow")
        XCTAssertEqual(due("2026-10-08"), "Yesterday")
        XCTAssertEqual(due("2026-10-14"), "Oct 14")
        XCTAssertEqual(due("2026-10-14T09:00:00-06:00"), "Oct 14")
        XCTAssertEqual(due("2027-01-03"), "Jan 3, 2027")
        XCTAssertNil(due("soon"))
        XCTAssertNil(due(""))
        XCTAssertNil(due(nil))
    }

    func testAnInvitesTimesAreShownAsMomentsInThisDevicesZoneAndOddOnesAsStored() {
        let mountain = TimeZone(identifier: "America/Edmonton")!
        XCTAssertEqual(plain(ApprovalContent.momentText("2026-10-14T10:00:00-06:00", timeZone: mountain, locale: us)), "Wed, Oct 14, 2026 at 10:00 AM MDT")
        // The same instant written in another zone is the same moment here.
        XCTAssertEqual(plain(ApprovalContent.momentText("2026-10-14T16:00:00Z", timeZone: mountain, locale: us)), "Wed, Oct 14, 2026 at 10:00 AM MDT")
        XCTAssertNil(ApprovalContent.momentText("next Tuesday", timeZone: mountain, locale: us))
        let odd = ApprovalContent(kind: .calendarInvite, payload: .object(["title": .string("Review"), "start": .string("next Tuesday")]))
        XCTAssertEqual(odd.fields.first { $0.key == "start" }?.value, "next Tuesday")
        // Only an invite's start and end are moments: an email's fields are never reworded.
        let email = ApprovalContent(kind: .email, payload: .object(["to": .array([.string("a@example.com")]), "subject": .string("2026-10-14T10:00:00-06:00"), "body": .string("x")]))
        XCTAssertEqual(email.fields.first { $0.key == "subject" }?.value, "2026-10-14T10:00:00-06:00")
    }

    func testAnUnclearAnswerToAReadSaysTryAgainNotMaybeItWentThrough() {
        let unclear = PrismError.outcomeUnknown(OutcomeUnknown(status: nil, code: nil, reason: "timed out"))
        XCTAssertEqual(PlainLanguage.readMessage(for: unclear), "The server took too long to answer, or answered with an error. Try again.")
        XCTAssertEqual(PlainLanguage.message(for: unclear), "The server didn't answer clearly, so it's not known whether this went through.")
        // The agent being down is said the same way for both.
        let agent = PrismError.outcomeUnknown(OutcomeUnknown(status: 502, code: "hermes_unavailable", reason: "bad gateway"))
        XCTAssertEqual(PlainLanguage.readMessage(for: agent), PlainLanguage.message(for: agent))
        XCTAssertEqual(PlainLanguage.readMessage(for: PrismError.unreachable("x")), PlainLanguage.message(for: PrismError.unreachable("x")))
    }

    func testAThreadOpenedAfterItsLastTurnFailedSaysWhyOnce() async {
        let service = FakeService()
        let sink = ErrorSink {}
        let approvals = ApprovalCenter(service: service, sink: sink, confirmation: NoSendConfirmation())
        let asked = Fixture.message("user", "look up the tides", at: "2026-10-08T15:00:00.000Z", id: 1)
        service.details(.success(Fixture.detail("t1", state: "needs-you", lastSeq: 9, messages: [asked])))
        service.streams([.success(.connected), .success(Fixture.event(8, .result(ok: false, durationMs: 10, errorCode: "hermes_unavailable"))), .success(Fixture.event(9, .status(state: .needsYou, reason: "hermes_unavailable")))])
        let model = ThreadModel(threadID: "t1", service: service, approvals: approvals, sink: sink, sleep: { _ in })
        await model.open()
        XCTAssertEqual(model.turnEnded, "The connection to the agent was lost before it finished.")
        XCTAssertFalse(model.isRunning)
        XCTAssertEqual(service.streamAfters, [0], "the last few stored events are read, once")
        // Reading the thread again does not ask for them again.
        await model.reload()
        XCTAssertEqual(service.streamAfters.count, 1)

        // A thread that needs the person because a draft is waiting is not a failed turn.
        let other = FakeService()
        other.details(.success(Fixture.detail("t1", state: "needs-you", lastSeq: 9, messages: [asked], approvals: [Fixture.approvalJSON("a1")])))
        let waiting = ThreadModel(threadID: "t1", service: other, approvals: ApprovalCenter(service: other, sink: sink, confirmation: NoSendConfirmation()), sink: sink, sleep: { _ in })
        await waiting.open()
        XCTAssertNil(waiting.turnEnded)
        XCTAssertEqual(other.streamAfters, [])
    }

    func testTheServersReviseInstructionIsShownAsThePersonsOwnWords() {
        let stored = "Revise the email draft (approval apr_5c9b4a89d08957b041a1220f) as follows. Propose the new draft with omni_propose; do not send anything.\n\nMake it shorter and mention Friday."
        XCTAssertEqual(ThreadTimeline.userText(stored), "Revise the draft: Make it shorter and mention Friday.")
        // Anything else a person typed is shown as typed — also when it merely starts the same way.
        for typed in ["Revise the plan as follows. Do it.\n\nNow", "Revise the email draft (approval x) as follows.", "hello", ""] {
            XCTAssertEqual(ThreadTimeline.userText(typed), typed)
        }
        let detail = Fixture.detail("t1", messages: [Fixture.message("user", stored, at: "2026-10-08T15:00:00.000Z", id: 1), Fixture.message("assistant", stored, at: "2026-10-08T15:00:01.000Z", id: 2)])
        let rows = ThreadTimeline.history(detail)
        guard case .message(_, _, let mine, _) = rows[0], case .message(_, _, let agents, _) = rows[1] else { return XCTFail("two messages expected") }
        XCTAssertEqual(mine, "Revise the draft: Make it shorter and mention Friday.")
        XCTAssertEqual(agents, stored, "only the person's side is reworded")
    }

    func testTypingANewAddressTakesTheOldRefusalAwayAndTheLastAddressIsRemembered() async {
        let settings = MemorySettings()
        let app = AppModel(settings: settings, probe: FixedProbe(), deviceLabel: "test", defaultServerURL: "", makeEnvironment: { _, _ in
            ServerEnvironment(service: FakeService(), auth: NoAuth())
        })
        await app.start()
        XCTAssertEqual(app.phase, .needsServer)
        XCTAssertEqual(app.serverText, "", "no address is made up when there is no default")
        app.serverText = "not an address"
        await app.submitServer()
        XCTAssertNotNil(app.serverError)
        app.serverText = "https://prism.example.com"
        XCTAssertNil(app.serverError, "the refusal of the old text stayed up over new text")
        await app.submitServer()
        XCTAssertEqual(app.phase, .signedOut(notice: nil))
        XCTAssertEqual(settings.serverURL(), "https://prism.example.com")
        // Going back to the server screen keeps the address in the field, and a new launch has it too.
        await app.changeServer()
        XCTAssertEqual(app.phase, .needsServer)
        XCTAssertEqual(app.serverText, "https://prism.example.com")
        let again = AppModel(settings: settings, probe: FixedProbe(), deviceLabel: "test", defaultServerURL: "http://127.0.0.1:8797", makeEnvironment: { _, _ in
            ServerEnvironment(service: FakeService(), auth: NoAuth())
        })
        XCTAssertEqual(again.serverText, "https://prism.example.com", "the remembered address lost to the default")
    }
}

private final class MemorySettings: SettingsStore, @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    func serverURL() -> String? { lock.withLock { value } }
    func setServerURL(_ value: String?) { lock.withLock { self.value = value } }
}

private struct FixedProbe: ServerProbe {
    func probe(_ origin: ServerOrigin) async -> ServerProbeResult { .ready }
}

private struct NoAuth: SessionAuth {
    var hasToken: Bool { false }
    func signIn(label: String) async throws {}
    func signOut() async -> SignOutResult { .notSignedIn }
}
