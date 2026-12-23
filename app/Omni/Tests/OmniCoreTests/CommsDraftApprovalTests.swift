import Foundation
import OmniClient
@testable import OmniCore
import PrismModels
import PrismTransport
import XCTest

/// A Comms reply draft (an iMessage, an SMS, a chat reply drafted from Comms) on the Omni card.
/// It is approved here only when the server sent its conversation, so the card shows who it
/// goes to, on which service, and the last messages; a picture draft, or an older server, is
/// still reviewed in Comms.
@MainActor
final class CommsDraftApprovalTests: XCTestCase {
    static let payload: [String: Any] = ["commsThreadId": "th_abc", "roomId": "any;-;+15555550142", "body": "Welcome back"]
    static let conversation: [String: Any] = [
        "title": "Dana Example", "network": "sms", "kind": "dm", "handle": "••• ••• 0142", "topic": NSNull(),
        "recent": [["at": "2026-12-06T09:00:00.000Z", "who": "Dana Example", "self": false, "text": "Landing Thursday"],
                   ["at": "2026-12-06T09:01:00.000Z", "who": "You", "self": true, "text": "Great"]],
    ]
    static func approval(_ id: String = "c1", payload: [String: Any] = payload, conversation: [String: Any]? = conversation) -> Approval {
        var json = Fixture.approvalJSON(id, kind: "message", payload: payload)
        if let conversation { json["conversation"] = conversation }
        return Fixture.decode(json)
    }

    private var service = FakeService()

    func testTheConversationDecodesAndIsNotPartOfTheDigest() {
        let a = Self.approval()
        XCTAssertEqual(a.conversation?.title, "Dana Example")
        XCTAssertEqual(a.conversation?.serviceName, "SMS")
        XCTAssertEqual(a.conversation?.handle, "••• ••• 0142")
        XCTAssertEqual(a.conversation?.recent.map(\.text), ["Landing Thursday", "Great"])
        XCTAssertEqual(a.conversation?.recent.map(\.isSelf), [false, true])
        XCTAssertTrue(a.digestMatchesPayload)
        XCTAssertEqual(a.digest, Self.approval(conversation: nil).digest)
        XCTAssertEqual(DraftConversation(network: "imessage").serviceName, "iMessage")
    }

    func testAShapeThisBuildDoesNotKnowNeverFailsTheApproval() {
        let odd = Self.approval(conversation: ["title": 7, "recent": [["who": "A"], "x", ["who": "B", "text": "ok"]]])
        XCTAssertNil(odd.conversation?.title)
        XCTAssertEqual(odd.conversation?.recent.map(\.who), ["B"])
    }

    func testApprovableHereOnlyWithItsConversationAndWithoutAPicture() {
        XCTAssertTrue(ApprovalCard(approval: Self.approval()).commsDraftApprovableHere)
        XCTAssertFalse(ApprovalCard(approval: Self.approval(conversation: nil)).commsDraftApprovableHere, "an older server: reviewed in Comms")
        var picture = Self.payload
        picture["media"] = ["attachmentId": "a_0123456789012345678901", "kind": "image"]
        XCTAssertFalse(ApprovalCard(approval: Self.approval(payload: picture)).commsDraftApprovableHere, "only Comms shows the picture")
        let matrix = ApprovalCard(approval: Fixture.approval("m1", kind: "message", payload: ["roomId": "!r:example.org", "body": "hi"]))
        XCTAssertNil(matrix.commsDraft)
        XCTAssertFalse(matrix.commsDraftApprovableHere)
        XCTAssertTrue(matrix.canOfferSend(), "a Matrix room draft is sent from here as before")
    }

    func testSendAsksForPresenceNamingTheServiceAndDecidesWithTheShownDigest() async {
        final class Asked: SendConfirmation, @unchecked Sendable {
            var reasons: [String] = []
            var answer = false
            func confirm(reason: String) async -> Bool { reasons.append(reason); return answer }
        }
        let asked = Asked()
        let center = ApprovalCenter(service: service, sink: ErrorSink {}, confirmation: asked)
        center.ingest([Self.approval()])
        await center.send("c1")
        XCTAssertEqual(asked.reasons, ["send this SMS as you"])
        XCTAssertEqual(center.card(for: "c1")?.approval.status, .pending, "not confirmed on the device: nothing decided")
        XCTAssertTrue(OmniClient.features.split(separator: ",").contains("comms-drafts"))
    }

    func testAReplacementSaysWhatItReplacedAndTheWithdrawnDraftSaysWhoWithdrewIt() {
        var json = Fixture.approvalJSON("c2", kind: "message", payload: Self.payload)
        json["replaces"] = [["id": "apr_old1", "kind": "message", "summary": "SMS to Dana", "reason": "wrong conversation"]]
        let new: Approval = Fixture.decode(json)
        XCTAssertEqual(ApprovalCard(approval: new).replacesLine, "Replaces an earlier draft Omni withdrew: “SMS to Dana” (wrong conversation)")
        XCTAssertNil(ApprovalCard(approval: Self.approval()).replacesLine)
        var old = Fixture.approvalJSON("apr_old1", kind: "message", payload: Self.payload, status: "cancelled")
        old["decidedVia"] = "agent-superseded"
        old["supersededBy"] = "c2"
        let withdrawn = ApprovalCard(approval: Fixture.decode(old))
        XCTAssertEqual(withdrawn.statusLine(), "Omni withdrew this draft and replaced it with a newer one. Nothing was sent.")
        XCTAssertFalse(withdrawn.canOfferSend(), "a withdrawn draft can never be sent")
        XCTAssertFalse(withdrawn.canOfferEdit())
    }

    // MARK: iMessage extras (2026-12-08)

    func testAnIMessageDraftKeepsItsChatIdUnderDetailsAndAMatrixDraftShowsItsRoom() {
        let c = ApprovalContent(Self.approval())
        XCTAssertFalse(c.fields.contains { $0.value.contains("5555550142") }, "the full number is not on the card's first view")
        XCTAssertEqual(c.details.map(\.key), ["roomId", "commsThreadId"])
        XCTAssertEqual(c.details.first?.value, "any;-;+15555550142", "nothing of what is approved is dropped: it is under Show details")
        XCTAssertEqual(c.body, "Welcome back")
        let matrix = ApprovalContent(Fixture.approval("m1", kind: "message", payload: ["roomId": "!r:example.org", "body": "hi"]))
        XCTAssertTrue(matrix.details.isEmpty)
        XCTAssertEqual(matrix.fields.map(\.key), ["roomId"])
        // A Comms draft in a Matrix-bridged chat (WhatsApp): its room id holds no number and stays.
        let bridged = ApprovalContent(Fixture.approval("w1", kind: "message", payload: ["commsThreadId": "th_w", "roomId": "!w:example.org", "body": "hi"]))
        XCTAssertTrue(bridged.details.isEmpty)
        XCTAssertTrue(ApprovalContent(Fixture.approval("e1")).details.isEmpty)
    }

    func testOpenInCommsLinkOnlyForADraftBoundToAConversation() {
        XCTAssertEqual(ApprovalCard(approval: Self.approval()).commsThreadLink?.absoluteString, "comms://thread/th_abc", "an id Comms would not take: the bare conversation")
        XCTAssertEqual(ApprovalCard(approval: Self.approval("apr_0123456789abcdef01234567")).commsThreadLink?.absoluteString,
                       "comms://thread/th_abc/draft/apr_0123456789abcdef01234567", "the conversation with this draft in front")
        for odd in ["apr_", "apr_a/b", "apr_a?x=1", "apr_a b", "apr_a.b", "apr_" + String(repeating: "a", count: 97)] {
            XCTAssertEqual(ApprovalCard(approval: Self.approval(odd)).commsThreadLink?.absoluteString, "comms://thread/th_abc", odd)
        }
        XCTAssertNil(ApprovalCard(approval: Fixture.approval("m1", kind: "message", payload: ["roomId": "!r:example.org", "body": "hi"])).commsThreadLink)
        for bad in ["abc", "th_", "th_a/b", "th_a?x=1", "th_a b", "th_" + String(repeating: "a", count: 300)] {
            var p = Self.payload
            p["commsThreadId"] = bad
            XCTAssertNil(ApprovalCard(approval: Self.approval(payload: p)).commsThreadLink, bad)
        }
        let new = ApprovalCard(approval: Fixture.approval("n1", kind: "message", payload: ["newConversation": ["handle": "+15555550177", "network": "imessage"], "body": "hi"]))
        XCTAssertNil(new.commsThreadLink, "a new conversation has no thread to open yet")
    }

    /// A draft proposed with only its Matrix room (a bridged WhatsApp/Telegram/Signal chat, e.g. from a
    /// Telegram or Hermes turn) is not a Comms draft, but the server names its Comms thread beside the
    /// room label: Open in Comms is offered for it too, and its raw room id goes under Show details.
    func testARoomOnlyDraftWhoseRoomCommsKnowsOpensInCommsAndTucksItsRoomId() {
        func draft(_ label: [String: Any]?, kind: String = "message") -> Approval {
            var json = Fixture.approvalJSON("t1", kind: kind, payload: ["roomId": "!tg:example.org", "body": "On my way"])
            if let label { json["roomLabel"] = label }
            return Fixture.decode(json)
        }
        let known = draft(["title": "Sam", "platform": "telegram", "label": "Sam on Telegram", "commsThreadId": "th_sam"])
        var withServerID = Fixture.approvalJSON("apr_7e1", kind: "message", payload: ["roomId": "!tg:example.org", "body": "On my way"])
        withServerID["roomLabel"] = ["title": "Sam", "platform": "telegram", "label": "Sam on Telegram", "commsThreadId": "th_sam"]
        XCTAssertEqual(ApprovalCard(approval: Fixture.decode(withServerID)).commsThreadLink?.absoluteString, "comms://thread/th_sam/draft/apr_7e1",
                       "a Telegram draft opens its conversation in Comms with the draft in front")
        XCTAssertEqual(known.roomLabel?.commsThreadId, "th_sam")
        XCTAssertNil(ApprovalCard(approval: known).commsDraft, "still a Matrix draft: sent as it was proposed")
        XCTAssertEqual(ApprovalCard(approval: known).commsThreadLink?.absoluteString, "comms://thread/th_sam")
        XCTAssertTrue(known.digestMatchesPayload, "the thread id is not part of what is approved")
        let c = ApprovalContent(known)
        XCTAssertEqual(c.fields.map(\.key), ["roomLabel"])
        XCTAssertEqual(c.details.map(\.key), ["roomId"])
        XCTAssertEqual(c.details.first?.label, "Room id")
        // An older server (label, no thread), an unknown room, an id Comms would not accept: no link.
        XCTAssertNil(ApprovalCard(approval: draft(["title": "Sam", "platform": "telegram", "label": "Sam on Telegram"])).commsThreadLink)
        XCTAssertNil(ApprovalCard(approval: draft(nil)).commsThreadLink)
        XCTAssertNil(ApprovalCard(approval: draft(["title": "Sam", "platform": "telegram", "label": "Sam on Telegram", "commsThreadId": "th_a/b"])).commsThreadLink)
        // A Comms draft's own thread wins over the label's.
        var p = Self.payload
        p["commsThreadId"] = "th_own"
        var json = Fixture.approvalJSON("c9", kind: "message", payload: p)
        json["roomLabel"] = ["title": "Dana", "platform": "sms", "label": "Dana on SMS", "commsThreadId": "th_other"]
        XCTAssertEqual(ApprovalCard(approval: Fixture.decode(json)).commsThreadLink?.absoluteString, "comms://thread/th_own")
    }

    func testANewConversationDraftShowsTheNameTheFullAddressAndTheService() async {
        let payload: [String: Any] = ["newConversation": ["handle": "+15555550177", "network": "imessage", "name": "Robin New"], "body": "Hello Robin"]
        var json = Fixture.approvalJSON("n1", kind: "message", payload: payload)
        json["serviceNote"] = "Sent as an iMessage. It cannot be checked beforehand whether this address uses iMessage."
        let a: Approval = Fixture.decode(json)
        XCTAssertEqual(a.serviceNote, "Sent as an iMessage. It cannot be checked beforehand whether this address uses iMessage.")
        XCTAssertTrue(a.digestMatchesPayload)
        let c = ApprovalContent(a)
        XCTAssertEqual(c.fields.map(\.key), ["newConversation.to", "newConversation.handle", "newConversation.network", "newConversation.kind"])
        XCTAssertEqual(c.fields.map(\.value), ["Robin New at +15555550177", "+15555550177", "iMessage", CardText.newConversation])
        XCTAssertEqual(c.headline, "Message to Robin New at +15555550177")
        XCTAssertTrue(c.details.isEmpty, "the address he approves is never tucked away")
        XCTAssertEqual(c.body, "Hello Robin")
        // An address nobody knows says so; SMS and an email address are labelled as what they are.
        let unknown = ApprovalContent(Fixture.approval("n2", kind: "message", payload: ["newConversation": ["handle": "robin@example.com", "network": "sms", "later": "x"], "body": "hi"]))
        XCTAssertEqual(unknown.fields[0].value, "robin@example.com (\(CardText.unknownAddress))")
        XCTAssertEqual(unknown.fields[1].label, "Address")
        XCTAssertEqual(unknown.fields[2].value, "SMS")
        XCTAssertTrue(unknown.fields.contains { $0.key == "newConversation.later" && $0.value == "x" }, "a key this build does not know is still shown")
        // The presence prompt names the exact address; the card is a normal Send card.
        final class Asked: SendConfirmation, @unchecked Sendable {
            var reasons: [String] = []
            func confirm(reason: String) async -> Bool { reasons.append(reason); return false }
        }
        let asked = Asked()
        let center = ApprovalCenter(service: service, sink: ErrorSink {}, confirmation: asked)
        center.ingest([a])
        XCTAssertEqual(center.card(for: "n1")?.newConversationHandle, "+15555550177")
        XCTAssertTrue(center.card(for: "n1")?.canOfferSend() ?? false)
        XCTAssertNil(center.card(for: "n1")?.commsDraft)
        await center.send("n1")
        XCTAssertEqual(asked.reasons, ["start a conversation with +15555550177 and send this message as you"])
        XCTAssertTrue(OmniClient.features.split(separator: ",").contains("new-conversation"))
    }
}
