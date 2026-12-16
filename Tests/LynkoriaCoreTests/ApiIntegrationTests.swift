import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import LynkoriaCore

/// Runs against a real Lynkoria API when LYNKORIA_IT_BASE_URL and LYNKORIA_IT_SERVICE_KEY are set;
/// otherwise it is skipped (never reported as passed). The service key plays the product backend.
final class ApiIntegrationTests: XCTestCase {
    let env = ProcessInfo.processInfo.environment

    private func backend(_ method: String, _ path: String, _ body: [String: Any]) async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: env["LYNKORIA_IT_BASE_URL"]! + path)!)
        req.httpMethod = method
        req.setValue("Bearer \(env["LYNKORIA_IT_SERVICE_KEY"]!)", forHTTPHeaderField: "authorization")
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, _) = try await URLSession.shared.data(for: req)
        return try JSONSerialization.jsonObject(with: data) as! [String: Any]
    }

    private func client(_ user: String, extra: [String: Any] = [:]) -> LynkoriaClient {
        let base = env["LYNKORIA_IT_BASE_URL"]!
        let key = env["LYNKORIA_IT_SERVICE_KEY"]!
        let body = try! JSONSerialization.data(withJSONObject: ["userId": user, "deviceId": "swift-it"].merging(extra) { a, _ in a })
        return LynkoriaClient(baseURL: URL(string: base)!) {
            var req = URLRequest(url: URL(string: base + "/v1/sessions/messaging-token")!)
            req.httpMethod = "POST"
            req.setValue("Bearer \(key)", forHTTPHeaderField: "authorization")
            req.setValue("application/json", forHTTPHeaderField: "content-type")
            req.httpBody = body
            let (data, _) = try await URLSession.shared.data(for: req)
            return TokenResult(token: (try JSONSerialization.jsonObject(with: data) as! [String: Any])["token"] as! String)
        }
    }

    func testEncryptedTransport() async throws {
        try XCTSkipIf(env["LYNKORIA_IT_BASE_URL"] == nil || env["LYNKORIA_IT_SERVICE_KEY"] == nil, "LYNKORIA_IT_* not set")
        let conv = try await backend("POST", "/v1/conversations", [
            "type": "group", "memberIds": ["sa", "sb"],
            "metadata": ["messagePolicy": "opaque-v1", "encryptionDelivery": "mls-v1"]
        ])["id"] as! String
        let a = client("sa"), b = client("sb")
        let device = UUID().uuidString.lowercased(), peer = UUID().uuidString.lowercased()
        let bytes = String(repeating: "A", count: 48), other = String(repeating: "B", count: 48)
        _ = try await a.syncEncryption(conv, deviceId: device, keyPackage: bytes, after: 0)
        _ = try await b.syncEncryption(conv, deviceId: peer, keyPackage: other, after: 0)
        let ref = UUID().uuidString.lowercased()
        try await a.appendEncrypted(conv, event: EncryptedEnvelope(id: ref, deviceId: device, sequence: 1,
            roster: [device, peer], commit: bytes, welcome: nil, ciphertext: bytes))
        let page = try await b.syncEncryption(conv, deviceId: peer, keyPackage: other, after: 0)
        XCTAssertEqual(page.events.first?.id, ref)
        try await a.revokeEncryptionDevice(conv, deviceId: device)
    }

    private func waitConnected(_ c: LynkoriaClient) async throws {
        for _ in 0..<100 {
            if await c.connectionState == .connected { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTFail("did not connect: \(await c.connectionState)")
        throw LynkoriaError.unavailable("did not connect")
    }

    /// REST paths and gap recovery: runs on every platform, including Linux CI.
    func testGifReferenceAndFallbackRoundTrip() async throws {
        try XCTSkipIf(env["LYNKORIA_IT_BASE_URL"] == nil || env["LYNKORIA_IT_SERVICE_KEY"] == nil ||
                      env["LYNKORIA_IT_GIFS"] != "1", "Requires GIF-enabled integration environment")
        let conv = try await backend("POST", "/v1/conversations", [
            "type": "group", "memberIds": ["gif-sa", "gif-sb"]
        ])["id"] as! String
        let sender = client("gif-sa"), reader = client("gif-sb")
        let gif = GifReference(slug: "hello-hi-662")
        let nonce = UUID().uuidString
        let sent = try await sender.send(conv, text: "", clientMessageId: nonce, gif: gif)
        let retry = try await sender.send(conv, text: "", clientMessageId: nonce, gif: gif)
        let page = try await reader.history(conv)
        XCTAssertEqual(sent.id, retry.id)
        XCTAssertEqual(sent.body, "Sent a GIF")
        XCTAssertEqual(page.items.first?.message.gif, gif)
        await sender.close()
        await reader.close()
    }

    func testRestMessagingIdempotencyAndResync() async throws {
        try XCTSkipIf(env["LYNKORIA_IT_BASE_URL"] == nil || env["LYNKORIA_IT_SERVICE_KEY"] == nil, "LYNKORIA_IT_* not set")
        let suffix = String(UUID().uuidString.prefix(6))
        let ana = "sw-ana-\(suffix)", bo = "sw-bo-\(suffix)"
        let conv = try await backend("POST", "/v1/conversations", ["type": "group", "memberIds": [ana, bo]])["id"] as! String
        let a = client(ana), b = client(bo)
        _ = try await b.history(conv) // baseline (lastSeq 0)
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let first = try await a.send(conv, text: "rest 1", clientMessageId: id) // not connected: REST
        let retry = try await a.send(conv, text: "rest 1", clientMessageId: id)
        XCTAssertEqual(first.id, retry.id)
        _ = try await a.send(conv, text: "rest 2")
        let stream = b.messageEvents()
        let collected = Task { await nextBodies(stream, count: 2, conversation: conv) }
        try await b.resync(conv)
        let replayed = await collected.value
        XCTAssertEqual(replayed, ["rest 1", "rest 2"])
        do {
            _ = try await client("sw-mallory-\(suffix)").history(conv)
            XCTFail("non-member read succeeded")
        } catch let e as LynkoriaError {
            XCTAssertTrue(e.status == 403 || e.status == 404)
        }
    }

    /// Conversation lookups, threads, pins, search and the presigned attachment upload (REST only,
    /// so it also runs on Linux). Download URLs need the scanner worker (`WORKERS_ENABLED=true`).
    func testConversationsThreadsPinsSearchAndAttachments() async throws {
        try XCTSkipIf(env["LYNKORIA_IT_BASE_URL"] == nil || env["LYNKORIA_IT_SERVICE_KEY"] == nil, "LYNKORIA_IT_* not set")
        let suffix = String(UUID().uuidString.prefix(6)).lowercased()
        let ana = "sw-ana-\(suffix)", bo = "sw-bo-\(suffix)"
        let conv = try await backend("POST", "/v1/conversations", ["type": "group", "memberIds": [ana, bo], "title": "Swift \(suffix)"])["id"] as! String
        let a = client(ana), b = client(bo)

        let fetched = try await b.conversation(conv)
        XCTAssertEqual(fetched.title, "Swift \(suffix)")
        let mine = try await a.listConversations(limit: 100)
        XCTAssertTrue(mine.items.contains { $0.id == conv })
        let members = try await a.members(conv)
        XCTAssertEqual(Set(members.items.map(\.userId)), [ana, bo])

        let root = try await a.send(conv, text: "root swiftneedle\(suffix)")
        _ = try await b.send(conv, text: "reply one", parentMessageId: root.id)
        let thread = try await a.history(conv, options: HistoryOptions(threadId: root.id))
        XCTAssertEqual(thread.items.map(\.message.body), ["reply one"])
        let timeline = try await a.history(conv, options: HistoryOptions(topLevel: true))
        XCTAssertFalse(timeline.items.contains { $0.message.parentMessageId != nil })
        let looked = try await b.message(root.id)
        XCTAssertEqual(looked.thread?.replyCount, 1)

        try await a.pin(root.id)
        let pins = try await b.pins(conv)
        XCTAssertEqual(pins.map(\.id), [root.id])

        let found = try await b.searchMessages("swiftneedle\(suffix)", conversationId: conv)
        XCTAssertEqual(found.items.map(\.id), [root.id])

        let attachment = try await a.uploadAttachment(conv, fileName: "note.txt", mediaType: "text/plain", data: Data("hello from swift".utf8))
        XCTAssertEqual(attachment.size, 16)
        let withFile = try await a.send(conv, text: "file", attachmentIds: [attachment.id])
        XCTAssertEqual(withFile.attachments.map(\.id), [attachment.id])
        var url: DownloadUrl?
        for _ in 0..<50 where url == nil { // the scan finishes asynchronously
            url = try? await b.attachmentUrl(attachment.id)
            if url == nil { try await Task.sleep(nanoseconds: 200_000_000) }
        }
        let download = try XCTUnwrap(url, "attachment never became ready")
        let (bytes, _) = try await URLSession.shared.data(from: URL(string: download.url)!)
        XCTAssertEqual(String(decoding: bytes, as: UTF8.self), "hello from swift")
        let files = try await b.history(conv, options: HistoryOptions(withAttachments: true))
        XCTAssertEqual(files.items.map(\.message.id), [withFile.id])

        do {
            _ = try await client("sw-mallory-\(suffix)").attachmentUrl(attachment.id)
            XCTFail("non-member got a download URL")
        } catch let e as LynkoriaError {
            XCTAssertTrue(e.status == 403 || e.status == 404)
        }
    }

    func testRealtimeMessagingAndGapRecovery() async throws {
        try XCTSkipIf(env["LYNKORIA_IT_BASE_URL"] == nil || env["LYNKORIA_IT_SERVICE_KEY"] == nil, "LYNKORIA_IT_* not set")
        #if os(Linux)
        try XCTSkipIf(env["LYNKORIA_IT_LINUX_WEBSOCKET"] == nil, "Set LYNKORIA_IT_LINUX_WEBSOCKET=1 to try URLSessionWebSocketTask on Linux; it needs libcurl WebSocket support")
        #endif
        let suffix = String(UUID().uuidString.prefix(6))
        let ana = "sw-ana-\(suffix)", bo = "sw-bo-\(suffix)"
        let conv = try await backend("POST", "/v1/conversations", ["type": "group", "memberIds": [ana, bo]])["id"] as! String
        let a = client(ana), b = client(bo)
        await a.connect(); await b.connect()
        try await waitConnected(a); try await waitConnected(b)
        _ = try await b.history(conv)

        let stream = b.messageEvents()
        let received = Task { await nextBodies(stream, count: 1, conversation: conv) }
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let sent = try await a.send(conv, text: "hello from swift", clientMessageId: id)
        let got = await received.value
        XCTAssertEqual(got, ["hello from swift"])
        let retried = try await a.send(conv, text: "hello from swift", clientMessageId: id)
        XCTAssertEqual(retried.id, sent.id)

        await b.disconnect()
        _ = try await a.send(conv, text: "missed 1")
        _ = try await a.send(conv, text: "missed 2")
        let replayStream = b.messageEvents()
        let replay = Task { await nextBodies(replayStream, count: 2, conversation: conv) }
        await b.connect()
        let replayed = await replay.value
        XCTAssertEqual(replayed, ["missed 1", "missed 2"])

        do {
            _ = try await client("sw-mallory-\(suffix)").history(conv)
            XCTFail("non-member read succeeded")
        } catch let e as LynkoriaError {
            XCTAssertTrue(e.status == 403 || e.status == 404)
        }
        await a.disconnect(); await b.disconnect()
    }
}

extension ApiIntegrationTests {
    /// Presence: subscribing emits current presence on the stream, a peer coming online and setting
    /// a manual status is delivered live, and going offline is seen after disconnect.
    func testPresenceSubscriptionLiveUpdatesAndStatus() async throws {
        try XCTSkipIf(env["LYNKORIA_IT_BASE_URL"] == nil || env["LYNKORIA_IT_SERVICE_KEY"] == nil, "LYNKORIA_IT_* not set")
        #if os(Linux)
        try XCTSkipIf(env["LYNKORIA_IT_LINUX_WEBSOCKET"] == nil, "needs libcurl WebSocket support on Linux")
        #endif
        let suffix = String(UUID().uuidString.prefix(6))
        let ana = "sw-ana-\(suffix)", bo = "sw-bo-\(suffix)"
        _ = try await backend("POST", "/v1/conversations", ["type": "group", "memberIds": [ana, bo]])
        let a = client(ana), b = client(bo)
        await a.connect()
        try await waitConnected(a)

        let presence = a.presenceEvents()
        let watch = Task { () -> [String] in
            var seen: [String] = []
            for await p in presence where p.userId == bo {
                seen.append(p.status)
                if seen.last == "dnd" { break }
            }
            return seen
        }
        let initial = try await a.subscribePresence([bo])
        XCTAssertEqual(initial.first?.status, "offline")

        await b.connect()
        try await waitConnected(b)
        try await b.setStatus("dnd")
        let seen = await withTaskGroup(of: [String].self) { group in
            group.addTask { await watch.value }
            group.addTask { try? await Task.sleep(nanoseconds: 10_000_000_000); watch.cancel(); return ["<timeout>"] }
            let first = await group.next()!
            group.cancelAll()
            return first
        }
        XCTAssertEqual(seen.first, "offline", "initial presence is emitted on the stream: \(seen)")
        XCTAssertTrue(seen.contains("online"), "peer came online: \(seen)")
        XCTAssertEqual(seen.last, "dnd", "manual status delivered: \(seen)")
        let fetched = try await a.presence(of: bo)
        XCTAssertEqual(fetched.status, "dnd")
        XCTAssertNil(fetched.preferredStatus)
        let own = try await b.presence(of: bo)
        XCTAssertEqual(own.preferredStatus, "dnd")
        XCTAssertEqual(own.effectiveStatus, "dnd")
        await b.setIdle(true)
        try await b.setStatus("invisible")
        let invisible = try await a.presence(of: bo)
        XCTAssertEqual(invisible.effectiveStatus, "offline")
        XCTAssertNil(invisible.lastSeenAt)
        let saved = try await b.presence(of: bo)
        XCTAssertEqual(saved.preferredStatus, "invisible")
        XCTAssertEqual(saved.connected, true)
        await a.close(); await b.close()
    }
}

extension ApiIntegrationTests {
    /// Parity with `@lynkoria/client`: conversation updates, one member, the outbox, push devices
    /// and public conversations.
    func testConversationUpdatesMemberOutboxPushDevicesAndPublicConversations() async throws {
        try XCTSkipIf(env["LYNKORIA_IT_BASE_URL"] == nil || env["LYNKORIA_IT_SERVICE_KEY"] == nil, "LYNKORIA_IT_* not set")
        #if os(Linux)
        try XCTSkipIf(env["LYNKORIA_IT_LINUX_WEBSOCKET"] == nil, "needs libcurl WebSocket support on Linux")
        #endif
        let suffix = String(UUID().uuidString.prefix(6))
        let ana = "sw-ana-\(suffix)", bo = "sw-bo-\(suffix)", tenant = "sw-tenant-\(suffix)"
        let conv = try await backend("POST", "/v1/conversations", ["tenantId": tenant, "type": "group", "memberIds": [ana]])["id"] as! String
        let a = client(ana, extra: ["tenantId": tenant])
        let guest = client("sw-guest-\(suffix)", extra: ["tenantId": tenant, "scopes": ["public_conversations"]])
        await a.connect()
        try await waitConnected(a)

        let updates = a.conversationUpdates()
        let changed = Task { () -> String? in
            for await u in updates where u.conversationId == conv { return u.reason }
            return nil
        }
        _ = try? await backend("POST", "/v1/conversations/\(conv)/members", ["userIds": [bo], "role": "viewer"])
        let reason = await withTaskGroup(of: String?.self) { group in
            group.addTask { await changed.value }
            group.addTask { try? await Task.sleep(nanoseconds: 10_000_000_000); changed.cancel(); return "<timeout>" }
            let first = await group.next()!
            group.cancelAll()
            return first
        }
        XCTAssertEqual(reason, "members_changed")
        let member = try await a.member(conv, userId: bo)
        XCTAssertEqual(member.role, "viewer")
        do {
            _ = try await a.member(conv, userId: "nobody-\(suffix)")
            XCTFail("non-member lookup succeeded")
        } catch let e as LynkoriaError {
            XCTAssertEqual(e.status, 404)
        }

        _ = try await a.history(conv)
        let deliveries = a.outbox.deliveries()
        let delivered = Task { () -> String? in
            for await d in deliveries { return d.message.clientMessageId }
            return nil
        }
        let queued = try await a.outbox.enqueue(conv, text: "queued from swift")
        let sentId = await withTaskGroup(of: String?.self) { group in
            group.addTask { await delivered.value }
            group.addTask { try? await Task.sleep(nanoseconds: 10_000_000_000); delivered.cancel(); return "<timeout>" }
            let first = await group.next()!
            group.cancelAll()
            return first
        }
        XCTAssertEqual(sentId, queued.clientMessageId)
        let awaited1 = await a.outbox.queued.isEmpty
        XCTAssertTrue(awaited1)

        do {
            _ = try await a.registerPushToken(provider: "apns", token: String(repeating: "ab", count: 32), appId: "com.lynkoria.it", apnsEnvironment: "sandbox")
            let awaited2 = try await a.pushDevices().map(\.provider)
            XCTAssertEqual(awaited2, ["apns"])
            try await a.unregisterPush(provider: "apns")
            let awaited3 = try await a.pushDevices().isEmpty
            XCTAssertTrue(awaited3)
        } catch let e as LynkoriaError where e.code == ErrorCodes.featureDisabled {
            // Push is off in this environment; the request paths are covered by ClientRequestTests.
        }

        let lobby = try await backend("POST", "/v1/conversations", [
            "tenantId": tenant, "type": "group", "visibility": "public", "title": "Lobby \(suffix)", "memberIds": [ana],
        ])["id"] as! String
        let listed = try await guest.listConversations(scope: "public")
        XCTAssertTrue(listed.items.contains { $0.id == lobby })
        let awaited4 = try await guest.conversation(lobby).id
        XCTAssertEqual(awaited4, lobby)
        do {
            _ = try await guest.conversation(conv)
            XCTFail("guest read a private conversation")
        } catch let e as LynkoriaError {
            XCTAssertTrue(e.status == 403 || e.status == 404)
        }
        await a.close(); await guest.close()
    }
}

/// Collects `count` message bodies, giving up after 10 s so a failure never hangs the suite.
private func nextBodies(_ stream: AsyncStream<ConversationEvent>, count: Int, conversation: String) async -> [String?] {
    await withTaskGroup(of: [String?].self) { group in
        group.addTask {
            var out: [String?] = []
            for await e in stream where e.conversationId == conversation {
                out.append(e.message.body)
                if out.count == count { break }
            }
            return out
        }
        group.addTask {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            return ["<timeout>"]
        }
        let first = await group.next()!
        group.cancelAll()
        return first
    }
}
