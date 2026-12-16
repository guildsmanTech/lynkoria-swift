import Foundation
import XCTest
@testable import LynkoriaCore

final class CoreTests: XCTestCase {
    func testEncryptedSync() throws {
        let page = try JSONDecoder().decode(EncryptedSync.self, from: Data(#"{"members":["a","b"],"devices":[],"events":[{"id":"ref","deviceId":"dev","sequence":2,"roster":["dev","peer"],"commit":"commit","welcome":null,"ciphertext":"ciphertext"}],"more":false}"#.utf8))
        XCTAssertNil(page.events.first?.welcome)
        XCTAssertEqual(page.events.first?.sequence, 2)
    }

    func testCallActivity() throws {
        let data = Data(#"{"userId":"ana","status":"dnd","inCall":true}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(Presence.self, from: data).inCall, true)
    }

    private func jwt(exp: Int) -> String {
        func b64(_ s: String) -> String {
            Data(s.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        }
        return [b64("{}"), b64("{\"exp\":\(exp)}"), "sig"].joined(separator: ".")
    }

    func testJwtExpiry() {
        XCTAssertEqual(jwtExpiry(jwt(exp: 1_800_000_000))?.timeIntervalSince1970, 1_800_000_000)
        XCTAssertNil(jwtExpiry("nope"))
    }

    func testTokenSourceCachesAndRefreshes() async throws {
        final class Box: @unchecked Sendable { var now = Date(timeIntervalSince1970: 0); var fetches = 0 }
        let box = Box()
        let source = TokenSource(now: { box.now }) {
            box.fetches += 1
            return TokenResult(token: "t\(box.fetches)", expiresAt: box.now.addingTimeInterval(120))
        }
        let first = try await source.token()
        let second = try await source.token()
        XCTAssertEqual(first, "t1")
        XCTAssertEqual(second, "t1")
        box.now = Date(timeIntervalSince1970: 61) // inside the 60 s refresh margin
        let refreshed = try await source.token()
        XCTAssertEqual(refreshed, "t2")
        await source.invalidate()
        let fresh = try await source.token()
        XCTAssertEqual(fresh, "t3")
    }

    func testSequenceTracker() {
        var t = SequenceTracker()
        XCTAssertEqual(t.decide("c", 5), .apply)
        XCTAssertEqual(t.decide("c", 6), .apply)
        XCTAssertEqual(t.decide("c", 6), .duplicate)
        XCTAssertEqual(t.decide("c", 9), .gap)
        t.set("c", 3)
        XCTAssertEqual(t.get("c"), 6)
    }

    func testBackoff() {
        XCTAssertEqual(backoff(attempt: 1, random: 0.5), 1)
        XCTAssertEqual(backoff(attempt: 3, random: 0.5), 4)
        XCTAssertEqual(backoff(attempt: 30, random: 0.5), 30)
    }

    func testSocketIOCodec() {
        XCTAssertEqual(SocketIOCodec.connect(auth: ["token": "x"]), "0{\"token\":\"x\"}")
        XCTAssertEqual(SocketIOCodec.event("message:send", [["a": 1]], ackId: 7), "27[\"message:send\",{\"a\":1}]")
        let ev = SocketIOCodec.decode("2[\"typing:start\",{\"conversationId\":\"c\"}]")!
        XCTAssertEqual(ev.type, 2)
        XCTAssertEqual((ev.data as? [Any])?.first as? String, "typing:start")
        let ack = SocketIOCodec.decode("312[{\"ok\":true}]")!
        XCTAssertEqual(ack.type, 3)
        XCTAssertEqual(ack.ackId, 12)
        XCTAssertEqual(SocketIOCodec.decode("4{\"message\":\"Unauthorized\"}")?.type, 4)
        XCTAssertEqual(SocketIOCodec.decode("2/admin,[\"x\"]")?.type, 2)
        XCTAssertNil(SocketIOCodec.decode(""))
    }

    func testPushParsing() {
        XCTAssertEqual(
            LynkoriaPush.parse(["lynkoria_kind": "call_incoming", "lynkoria_call_id": "c1", "lynkoria_caller_name": "Ana"]),
            .incomingCall(callId: "c1", callType: "one_to_one", fromUserId: nil, callerName: "Ana", tenantId: nil)
        )
        XCTAssertEqual(LynkoriaPush.parse(userInfo: ["lynkoria": ["lynkoria_kind": "call_cancelled", "lynkoria_call_id": "c1"]]), .callCancelled(callId: "c1"))
        XCTAssertNil(LynkoriaPush.parse(["lynkoria_kind": "call_incoming"]))
        XCTAssertNil(LynkoriaPush.parse(["other": "x"]))
        XCTAssertEqual(apnsTokenString(Data([0x0a, 0xff])), "0aff")
    }

    func testDecodesNewMessageAndConversationFieldsAndOldPayloads() throws {
        let decoder = JSONDecoder()
        let message = try decoder.decode(Message.self, from: Data("""
        {"id":"m1","conversationId":"c1","seq":3,"senderId":"ana","clientMessageId":"x1","kind":"text",
         "body":"hi","attachments":[],"reactions":[],"parentMessageId":null,"createdAt":"t","editedAt":null,
         "deletedAt":null,"mentions":["bo"],"pinnedBy":"bo","pinnedAt":"t2",
         "thread":{"replyCount":2,"lastReplyAt":null,"participantIds":["bo"]}}
        """.utf8))
        XCTAssertEqual(message.mentions, ["bo"])
        XCTAssertEqual(message.thread?.replyCount, 2)
        let old = try decoder.decode(Message.self, from: Data("""
        {"id":"m1","conversationId":"c1","seq":3,"senderId":"ana","clientMessageId":"x1","kind":"text",
         "body":"hi","attachments":[],"reactions":[],"parentMessageId":null,"createdAt":"t","editedAt":null,"deletedAt":null}
        """.utf8))
        XCTAssertNil(old.mentions)
        let conversation = try decoder.decode(Conversation.self, from: Data("""
        {"id":"c1","tenantId":"t","type":"dm","productConversationId":null,"title":null,"lastSeq":1,
         "lastMessageAt":null,"createdAt":"t","memberIds":["a","b"],"unreadCount":1,"mentionCount":0}
        """.utf8))
        XCTAssertEqual(conversation.memberIds, ["a", "b"])
        XCTAssertEqual(conversation.unreadCount, 1)
    }

    func testParseIdentity() {
        XCTAssertEqual(parseIdentity("p-acme:bob:ios-1"), ParticipantIdentity(userId: "bob", deviceId: "ios-1"))
        XCTAssertEqual(parseIdentity("p-acme:bob"), ParticipantIdentity(userId: "bob", deviceId: ""))
        XCTAssertEqual(parseIdentity("bob"), ParticipantIdentity(userId: "bob", deviceId: ""))
        XCTAssertEqual(ErrorCodes.notFound, "not_found")
    }

    func testErrorBodyDecoding() {
        let e = LynkoriaClient.error(404, Data(#"{"error":{"code":"not_found","message":"Conversation not found","requestId":"r1"}}"#.utf8))
        XCTAssertEqual(e, LynkoriaError(code: "not_found", message: "Conversation not found", status: 404, requestId: "r1"))
        XCTAssertEqual(LynkoriaClient.error(502, Data("<html>".utf8)).code, "internal_error")
        XCTAssertEqual((e as Error).localizedDescription, "Conversation not found")
    }
}
