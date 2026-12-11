import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import LynkoriaCore
@testable import DemoSupport

final class DemoSupportTests: XCTestCase {
    func testDirectoryMatchesTheWebAndAndroidExamples() {
        XCTAssertEqual(Demo.callKey(slug: "dm-bob", user: "ada"), "dm-ada.bob")
        XCTAssertEqual(Demo.callKey(slug: "dm-ada", user: "bob"), "dm-ada.bob")
        XCTAssertEqual(Demo.callKey(slug: "lobby", user: "ada"), "lobby")
        XCTAssertEqual(Demo.slug(for: "dm-ada.bob", user: "ada"), "dm-bob")
        XCTAssertEqual(Demo.slug(for: "room-lobby", user: "ada"), "lobby")
        XCTAssertEqual(Demo.slug(for: "g-1234abcd", user: "ada"), "g-1234abcd")
        XCTAssertNil(Demo.slug(for: "other", user: "ada"))
        XCTAssertEqual(Demo.title(for: "dm-bob"), "bob")
        XCTAssertEqual(Demo.title(for: "lobby"), "#lobby")
        XCTAssertEqual(Demo.mentions(in: "hi @bob and @zed, @bob again @cleo"), ["bob", "cleo"])
        XCTAssertTrue(Demo.isValidSlug("g-12ab"))
        XCTAssertFalse(Demo.isValidSlug("Bad Slug"))
        XCTAssertEqual(Demo.formatBytes(512), "512 B")
        XCTAssertEqual(Demo.formatBytes(2048), "2.0 KB")
    }

    private func message(_ id: String, seq: Int, from: String = "ada", parent: String? = nil, deleted: Bool = false) throws -> Message {
        let json: [String: Any?] = [
            "id": id, "conversationId": "c", "seq": seq, "senderId": from, "clientMessageId": id, "kind": "text",
            "body": id, "attachments": [], "reactions": [], "parentMessageId": parent, "createdAt": "t",
            "editedAt": nil, "deletedAt": deleted ? "t" : nil,
        ]
        return try JSONDecoder().decode(Message.self, from: JSONSerialization.data(withJSONObject: json.compactMapValues { $0 }))
    }

    private func event(_ m: Message, type: String = "message.created", seq: Int? = nil) throws -> ConversationEvent {
        let message = try JSONSerialization.jsonObject(with: JSONEncoder().encode(m))
        let json: [String: Any] = ["conversationId": "c", "seq": seq ?? m.seq, "type": type, "message": message, "createdAt": "t", "actorId": m.senderId]
        return try JSONDecoder().decode(ConversationEvent.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func testTimelineMergesPagesAppliesEventsAndKeepsThreadsApart() throws {
        var timeline = Timeline()
        timeline.merge([try message("m3", seq: 3), try message("m1", seq: 1)], lastSeq: 4)
        timeline.merge([try message("m1", seq: 1), try message("r1", seq: 2, parent: "m1")])
        XCTAssertEqual(timeline.messages.map(\.id), ["m1", "m3"])
        XCTAssertEqual(timeline.lastSeq, 4)
        XCTAssertEqual(timeline.oldestSeq, 1)

        let reply = try message("r2", seq: 5, from: "bob", parent: "m1")
        XCTAssertEqual(timeline.apply(try event(reply)), "m1") // refetch the root's thread summary
        XCTAssertEqual(timeline.messages.map(\.id), ["m1", "m3"])
        XCTAssertNil(timeline.apply(try event(try message("m6", seq: 6, from: "bob"))))
        XCTAssertNil(timeline.apply(try event(try message("m3", seq: 3, deleted: true), type: "message.deleted", seq: 7)))
        XCTAssertNotNil(timeline.messages.first { $0.id == "m3" }?.deletedAt)
        XCTAssertEqual(timeline.lastSeq, 7)

        var thread = Timeline(threadId: "m1")
        thread.apply(try event(reply))
        thread.apply(try event(try message("m8", seq: 8)))
        XCTAssertEqual(thread.messages.map(\.id), ["r2"])
    }

    func testSeenByUsesTheNewestOwnMessageThatOthersRead() throws {
        var timeline = Timeline()
        timeline.merge([try message("m1", seq: 1), try message("m2", seq: 2, from: "bob"), try message("m3", seq: 3)])
        XCTAssertNil(timeline.seenBy(me: "ada"))
        timeline.read("bob", upTo: 2)
        XCTAssertNil(timeline.seenBy(me: "ada"))
        timeline.read("cleo", upTo: 3)
        timeline.read("bob", upTo: 1) // reads never go backwards
        timeline.read("ada", upTo: 3)
        timeline.read("bob", upTo: 3)
        XCTAssertEqual(timeline.seenBy(me: "ada")?.messageId, "m3")
        XCTAssertEqual(timeline.seenBy(me: "ada")?.users, ["bob", "cleo"])
    }

    /// Runs against the Next.js example backend (examples/nextjs) when LYNKORIA_EXAMPLE_BACKEND is
    /// set, the same backend the web, Android and React Native examples use.
    func testBackendTokensConversationsAndCalls() async throws {
        guard let base = ProcessInfo.processInfo.environment["LYNKORIA_EXAMPLE_BACKEND"].flatMap(URL.init(string:)) else {
            throw XCTSkip("LYNKORIA_EXAMPLE_BACKEND not set")
        }
        let ada = DemoBackend(baseURL: base, user: "ada", workspace: "acme")
        let token = try await ada.messagingToken()
        XCTAssertNotNil(token.token.expiresAt)
        let lobby = try await ada.openConversation("lobby")
        let again = try await ada.openConversation("lobby")
        XCTAssertEqual(lobby, again)
        let dm = try await ada.openConversation("dm-bob")
        let dmFromBob = try await DemoBackend(baseURL: base, user: "bob", workspace: "acme").openConversation("dm-ada")
        XCTAssertEqual(dm, dmFromBob)
        let group = try await ada.createGroup(title: "iOS test", memberIds: ["bob"])
        XCTAssertTrue(group.hasPrefix("g-"))
        let join = try await ada.joinCall(Demo.callKey(slug: "dm-bob", user: "ada"))
        XCTAssertEqual(parseIdentity(join.identity).userId, "ada")
        XCTAssertFalse(join.credentials.token.isEmpty)
        // Answering from a push knows only the Lynkoria call id.
        let bob = DemoBackend(baseURL: base, user: "bob", workspace: "globex")
        let answered = try await bob.answer(callId: join.callId)
        XCTAssertEqual(answered.key, "dm-ada.bob")
        XCTAssertEqual(answered.workspace, "acme") // the call's workspace, not the one bob has open
        XCTAssertEqual(parseIdentity(answered.join.identity).userId, "bob")
        try await bob.decline(callId: join.callId)
        do {
            _ = try await DemoBackend(baseURL: base, user: "cleo", workspace: "acme").answer(callId: join.callId)
            XCTFail("a third user answered a one-to-one call")
        } catch is BackendError {}
        try await ada.signal(Demo.callKey(slug: "dm-bob", user: "ada"), type: "ended", to: ["bob"])
        do {
            _ = try await DemoBackend(baseURL: base, user: "ada", workspace: "acme").openConversation("Bad Slug!")
            XCTFail("invalid slug accepted")
        } catch is BackendError {}
    }
}
