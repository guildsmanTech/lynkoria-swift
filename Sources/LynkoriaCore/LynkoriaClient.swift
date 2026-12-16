import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum ConnectionState: String, Sendable { case idle, connecting, connected, reconnecting, disconnected }

/// Fan-out to any number of `AsyncStream` consumers.
final class Broadcaster<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<T>.Continuation] = [:]
    private var finished = false

    func stream() -> AsyncStream<T> {
        AsyncStream(bufferingPolicy: .bufferingNewest(256)) { cont in
            let id = UUID()
            lock.lock()
            if finished { lock.unlock(); cont.finish(); return }
            continuations[id] = cont
            lock.unlock()
            cont.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.lock(); self.continuations[id] = nil; self.lock.unlock()
            }
        }
    }

    func yield(_ value: T) {
        lock.lock(); let all = Array(continuations.values); lock.unlock()
        for c in all { c.yield(value) }
    }

    /// Ends every stream; later `stream()` calls return streams that end at once.
    func finish() {
        lock.lock()
        finished = true
        let all = Array(continuations.values)
        continuations.removeAll()
        lock.unlock()
        for c in all { c.finish() }
    }
}

/// Messaging, presence, typing, call signals and push registration, mirroring `@lynkoria/client`:
/// ordered events with gap recovery, idempotent sends, token refresh and reconnection.
/// Media is in the `Lynkoria` target (LiveKit).
public actor LynkoriaClient {
    private let baseURL: URL
    private let tokens: TokenSource
    private let session: URLSession
    private let heartbeat: TimeInterval
    private var tracker = SequenceTracker()
    private var socket: SocketIOConnection?
    private var wanted = false
    private var opening = false
    private var attempts = 0
    private var state: ConnectionState = .idle
    private var heartbeatTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var pumpTask: Task<Void, Never>?
    private var presenceIdle = false
    private var presenceSubs = Set<String>()
    private var presenceLatest = [String: Presence]()
    private let decoder = JSONDecoder()

    private let stateOut = Broadcaster<ConnectionState>()
    private let messagesOut = Broadcaster<ConversationEvent>()
    private let presenceOut = Broadcaster<Presence>()
    private let callsOut = Broadcaster<CallSignal>()
    private let typingOut = Broadcaster<TypingUpdate>()
    private let readsOut = Broadcaster<ReadEvent>()
    private let conversationsOut = Broadcaster<ConversationUpdate>()
    private let errorsOut = Broadcaster<LynkoriaError>()

    /// Durable send queue: `outbox.enqueue` keeps a message until Lynkoria accepts it, retrying
    /// with backoff and in order per conversation, across reconnects and, with a
    /// `FileOutboxStorage`, app restarts. Delivery resumes on every (re)connect.
    public nonisolated let outbox: LynkoriaOutbox

    /// - Parameter tokenProvider: calls your product backend, which mints a messaging token with its
    ///   service key. Never ship a service key in an app.
    /// - Parameter baseURL: the Lynkoria API; override only for local development and tests.
    /// - Parameter outboxStorage: where `outbox` keeps queued messages; memory by default.
    public init(
        baseURL: URL = URL(string: "https://api.lynkoria.com")!,
        session: URLSession = .shared,
        heartbeat: TimeInterval = 20,
        outboxStorage: any OutboxStorage = MemoryOutboxStorage(),
        tokenProvider: @escaping @Sendable () async throws -> TokenResult
    ) {
        self.baseURL = baseURL
        self.session = session
        self.heartbeat = heartbeat
        self.tokens = TokenSource(fetch: tokenProvider)
        let owner = WeakClient()
        self.outbox = LynkoriaOutbox(storage: outboxStorage) { q in
            guard let client = owner.client else { throw LynkoriaError.unavailable("The client was released") }
            return try await client.send(
                q.conversationId, text: q.text, attachmentIds: q.attachmentIds, parentMessageId: q.parentMessageId,
                clientMessageId: q.clientMessageId, mentions: q.mentions, gif: q.gif
            )
        }
        owner.client = self
    }

    public var connectionState: ConnectionState { state }
    public nonisolated func stateChanges() -> AsyncStream<ConnectionState> { stateOut.stream() }
    public nonisolated func messageEvents() -> AsyncStream<ConversationEvent> { messagesOut.stream() }
    public nonisolated func presenceEvents() -> AsyncStream<Presence> { presenceOut.stream() }
    public nonisolated func callSignals() -> AsyncStream<CallSignal> { callsOut.stream() }
    public nonisolated func typingEvents() -> AsyncStream<TypingUpdate> { typingOut.stream() }
    public nonisolated func readEvents() -> AsyncStream<ReadEvent> { readsOut.stream() }
    /// Membership, metadata, removal and history-import changes to the user's conversations.
    public nonisolated func conversationUpdates() -> AsyncStream<ConversationUpdate> { conversationsOut.stream() }
    public nonisolated func errors() -> AsyncStream<LynkoriaError> { errorsOut.stream() }

    private func setState(_ s: ConnectionState) {
        guard s != state else { return }
        state = s
        stateOut.yield(s)
    }

    // MARK: REST

    private func request<T: Decodable & Sendable>(_ method: String, _ path: String, body: Any? = nil, as: T.Type) async throws -> T? {
        // Serialized up front: `Data` is Sendable, the `Any` body is not (Swift 6.0/6.1 reject capturing it).
        let payload = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        func once() async throws -> (Data, HTTPURLResponse) {
            var req = URLRequest(url: URL(string: baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + path)!)
            req.httpMethod = method
            req.setValue("Bearer \(try await tokens.token())", forHTTPHeaderField: "authorization")
            if let payload {
                req.setValue("application/json", forHTTPHeaderField: "content-type")
                req.httpBody = payload
            }
            do {
                let (data, res) = try await session.data(for: req)
                return (data, res as! HTTPURLResponse)
            } catch {
                throw LynkoriaError.unavailable("Network error: \(error.localizedDescription)")
            }
        }
        var (data, res) = try await once()
        if res.statusCode == 401 { // token expired early or was revoked: refresh once
            await tokens.invalidate()
            (data, res) = try await once()
        }
        guard (200..<300).contains(res.statusCode) else { throw Self.error(res.statusCode, data) }
        if T.self == Empty.self || res.statusCode == 204 || data.isEmpty { return nil }
        do { return try decoder.decode(T.self, from: data) } catch {
            throw LynkoriaError(code: "internal_error", message: "Invalid response", status: res.statusCode)
        }
    }

    private struct Empty: Decodable {}

    static func error(_ status: Int, _ data: Data) -> LynkoriaError {
        struct Body: Decodable { struct E: Decodable { let code: String; let message: String; let requestId: String? }; let error: E }
        if let b = try? JSONDecoder().decode(Body.self, from: data) {
            return LynkoriaError(code: b.error.code, message: b.error.message, status: status, requestId: b.error.requestId)
        }
        return LynkoriaError(code: status >= 500 ? "internal_error" : "bad_request", message: "HTTP \(status)", status: status)
    }

    // MARK: Realtime

    /// Opens the realtime connection; reconnects automatically until `disconnect()`.
    public func connect() async {
        wanted = true
        // `opening` covers the token fetch: the actor is reentrant across that await, and a second
        // call (app lifecycle plus an explicit connect) must not open a second socket.
        guard socket == nil, !opening else { return }
        opening = true
        defer { opening = false }
        reconnectTask?.cancel()
        setState(attempts == 0 ? .connecting : .reconnecting)
        let token: String
        do { token = try await tokens.token() } catch {
            errorsOut.yield(.unavailable("Could not get a messaging token"))
            scheduleReconnect()
            return
        }
        guard wanted else { return } // disconnect() ran while the token was fetched
        // Socket callbacks arrive on URLSession threads; a single ordered stream feeds this actor.
        let (events, continuation) = AsyncStream<SocketIOConnection.Event>.makeStream()
        pumpTask?.cancel()
        pumpTask = Task { [weak self] in
            for await e in events { await self?.handle(e) }
        }
        socket = SocketIOConnection(session: session, baseURL: baseURL, auth: ["token": token]) { continuation.yield($0) }
    }

    public func disconnect() {
        wanted = false
        reconnectTask?.cancel()
        heartbeatTask?.cancel()
        socket?.close()
        socket = nil
        attempts = 0
        setState(.disconnected)
    }

    /// Disconnects and ends every event stream (`for await` loops return). The client cannot be
    /// reused afterwards; create a new one, for example after sign-out.
    public func close() {
        disconnect()
        pumpTask?.cancel()
        pumpTask = nil
        stateOut.finish()
        messagesOut.finish()
        presenceOut.finish()
        callsOut.finish()
        typingOut.finish()
        readsOut.finish()
        conversationsOut.finish()
        errorsOut.finish()
    }

    private func scheduleReconnect() {
        socket = nil
        heartbeatTask?.cancel()
        guard wanted else { setState(.disconnected); return }
        setState(.reconnecting)
        attempts += 1
        let wait = backoff(attempt: attempts)
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.connect()
        }
    }

    private func handle(_ event: SocketIOConnection.Event) async {
        switch event {
        case .connected:
            attempts = 0
            setState(.connected)
            heartbeatTask?.cancel()
            let interval = heartbeat
            heartbeatTask = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.sendPresenceHeartbeat()
                    try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                }
            }
            if !presenceSubs.isEmpty { _ = try? await subscribePresence(Array(presenceSubs)) }
            // Recover anything missed while disconnected; a no-op when nothing was missed.
            for c in tracker.conversations { try? await resync(c) }
            await outbox.resume()
        case .connectError(let message):
            await tokens.invalidate()
            errorsOut.yield(LynkoriaError(code: "unauthorized", message: "Realtime connection refused: \(message)"))
            // The server keeps the transport open after a refused handshake; drop it and retry with
            // a fresh token after the usual backoff instead of waiting for the server's timeout.
            socket?.abort("connect error")
        case .disconnected(let reason):
            if reason != "io client disconnect" { scheduleReconnect() }
        case .event(let name, let payload):
            guard let data = payload else { return }
            switch name {
            case "message:created", "message:updated", "message:deleted", "message:pinned", "message:unpinned",
                 "reaction:added", "reaction:removed":
                if let e = try? decoder.decode(ConversationEvent.self, from: data) { await onConversationEvent(e) }
            case "presence:changed":
                if let p = try? decoder.decode(Presence.self, from: data), presenceSubs.contains(p.userId) {
                    if let revision = p.revision, let latest = presenceLatest[p.userId]?.revision, revision <= latest { return }
                    presenceLatest[p.userId] = p
                    presenceOut.yield(p)
                }
            case "typing:start", "typing:stop":
                struct T: Decodable { let conversationId: String; let userId: String }
                if let t = try? decoder.decode(T.self, from: data) {
                    typingOut.yield(TypingUpdate(conversationId: t.conversationId, userId: t.userId, typing: name == "typing:start"))
                }
            case "conversation:read":
                if let r = try? decoder.decode(ReadEvent.self, from: data) { readsOut.yield(r) }
            case "conversation:updated":
                if let u = try? decoder.decode(ConversationUpdate.self, from: data) { conversationsOut.yield(u) }
            case "call:invited", "call:ringing", "call:accepted", "call:declined", "call:ended":
                if let c = try? decoder.decode(CallSignal.self, from: data) { callsOut.yield(c) }
            case "session:expiring":
                try? await refreshSession()
            default: break
            }
        }
    }

    private func onConversationEvent(_ e: ConversationEvent) async {
        switch tracker.decide(e.conversationId, e.seq) {
        case .apply: messagesOut.yield(e)
        case .duplicate: break
        case .gap: try? await resync(e.conversationId)
        }
    }

    /// Fetches and applies everything after the last applied sequence number, in order.
    public func resync(_ conversationId: String) async throws {
        while let after = tracker.get(conversationId) {
            let page = try await request("GET", "/v1/conversations/\(enc(conversationId))/messages?after_seq=\(after)&limit=100", as: ConversationEventPage.self)!
            for e in page.items.sorted(by: { $0.seq < $1.seq }) where tracker.decide(conversationId, e.seq) == .apply {
                messagesOut.yield(e)
            }
            if !page.hasMore || page.items.isEmpty { return }
        }
    }

    private func refreshSession() async throws {
        await tokens.invalidate()
        _ = try await ack("session:refresh", ["token": try await tokens.token()])
    }

    private func ack(_ event: String, _ arg: [String: Any], timeout: TimeInterval = 10) async throws -> Any? {
        guard let socket else { throw LynkoriaError.unavailable("Not connected") }
        // The reply crosses threads as JSON bytes (Sendable) and is decoded back here. Whichever of
        // the acknowledgement and the timeout comes first resumes the continuation; the other is a
        // no-op. (A task group would wait forever for an acknowledgement that never arrives.)
        let reply: Data? = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data?, Error>) in
            let once = ResumeOnce(cont)
            socket.emitWithAck(event, arg) { value in
                once.resume(.success(value.flatMap { try? JSONSerialization.data(withJSONObject: $0, options: .fragmentsAllowed) }))
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                once.resume(.failure(LynkoriaError.unavailable("Acknowledgement timed out")))
            }
        }
        let result = reply.flatMap { try? JSONSerialization.jsonObject(with: $0, options: .fragmentsAllowed) }
        guard let res = result as? [String: Any] else { throw LynkoriaError.unavailable("Connection lost before acknowledgement") }
        if res["ok"] as? Bool == true { return res["data"] }
        let err = res["error"] as? [String: Any]
        throw LynkoriaError(code: err?["code"] as? String ?? "internal_error", message: err?["message"] as? String ?? "Request failed")
    }

    // MARK: Messaging

    public func conversations(cursor: String? = nil) async throws -> ConversationList {
        try await request("GET", "/v1/conversations" + (cursor.map { "?cursor=\(enc($0))" } ?? ""), as: ConversationList.self)!
    }

    /// Latest page (or older, with `beforeSeq`); the latest page starts gap tracking.
    public func history(_ conversationId: String, beforeSeq: Int? = nil, limit: Int = 50) async throws -> ConversationEventPage {
        let page = try await request("GET", "/v1/conversations/\(enc(conversationId))/messages?limit=\(limit)&before_seq=\(beforeSeq ?? Self.maxSafeSeq)", as: ConversationEventPage.self)!
        if beforeSeq == nil { tracker.set(conversationId, page.lastSeq) }
        return page
    }

    /// One conversation the user can read (a member, or a public one with the public scope).
    public func conversation(_ conversationId: String) async throws -> Conversation {
        try await request("GET", "/v1/conversations/\(enc(conversationId))", as: Conversation.self)!
    }

    /// Conversations the user belongs to, or with `scope` `public` the public conversations of the
    /// tenant (needs the token's `public_conversations` scope). `query` filters by title.
    public func listConversations(scope: String = "member", query: String? = nil, cursor: String? = nil, limit: Int? = nil) async throws -> ConversationList {
        let q = Self.queryString([("scope", scope == "member" ? nil : scope), ("q", query), ("cursor", cursor), ("limit", limit.map(String.init))])
        return try await request("GET", "/v1/conversations" + q, as: ConversationList.self)!
    }

    public func members(_ conversationId: String, cursor: String? = nil, limit: Int? = nil) async throws -> ConversationMemberPage {
        let q = Self.queryString([("cursor", cursor), ("limit", limit.map(String.init))])
        return try await request("GET", "/v1/conversations/\(enc(conversationId))/members" + q, as: ConversationMemberPage.self)!
    }

    /// One active member with their role; throws `not_found` when the user is not a member.
    public func member(_ conversationId: String, userId: String) async throws -> ConversationMember {
        try await request("GET", "/v1/conversations/\(enc(conversationId))/members/\(enc(userId))", as: ConversationMember.self)!
    }

    /// A history page selected by `options`; loading the latest page starts gap tracking.
    public func history(_ conversationId: String, options: HistoryOptions) async throws -> ConversationEventPage {
        let q = Self.queryString([
            ("limit", String(options.limit)),
            ("before_seq", String(options.beforeSeq ?? Self.maxSafeSeq)),
            ("thread", options.threadId),
            ("top_level", options.topLevel ? "true" : nil),
            ("with_attachments", options.withAttachments ? "true" : nil),
        ])
        let page = try await request("GET", "/v1/conversations/\(enc(conversationId))/messages" + q, as: ConversationEventPage.self)!
        if options.beforeSeq == nil { tracker.set(conversationId, page.lastSeq) }
        return page
    }

    private func encryptionPath(_ id: String) -> String { "/v1/conversations/\(enc(id))/encryption" }

    public func syncEncryption(_ id: String, deviceId: String, keyPackage: String, after: Int) async throws -> EncryptedSync {
        try await request("POST", encryptionPath(id), body: [
            "action": "sync", "deviceId": deviceId, "keyPackage": keyPackage, "after": after
        ], as: EncryptedSync.self)!
    }

    public func appendEncrypted(_ id: String, event: EncryptedEnvelope) async throws {
        let wire: [String: Any] = [
            "id": event.id, "deviceId": event.deviceId, "sequence": event.sequence,
            "roster": event.roster, "commit": event.commit, "ciphertext": event.ciphertext,
            "welcome": event.welcome as Any? ?? NSNull()
        ]
        _ = try await request("POST", encryptionPath(id), body: ["action": "append", "event": wire], as: Empty.self)
    }

    public func revokeEncryptionDevice(_ id: String, deviceId: String) async throws {
        _ = try await request("POST", encryptionPath(id), body: ["action": "revoke", "deviceId": deviceId], as: Empty.self)
    }

    public func encryptedUpload(_ id: String, size: Int, checksum: String, backup: Bool = false) async throws -> EncryptedObject {
        try await request("POST", encryptionPath(id), body: [
            "action": "upload", "size": size, "checksum": checksum, "backup": backup
        ], as: EncryptedObject.self)!
    }

    public func encryptedDownload(_ id: String, objectId: String) async throws -> EncryptedObject {
        try await request("POST", encryptionPath(id), body: ["action": "download", "id": objectId], as: EncryptedObject.self)!
    }

    public func message(_ messageId: String) async throws -> Message {
        try await request("GET", "/v1/messages/\(enc(messageId))", as: Message.self)!
    }

    /// Pinned messages of a conversation, most recently pinned first.
    public func pins(_ conversationId: String) async throws -> [Message] {
        try await request("GET", "/v1/conversations/\(enc(conversationId))/pins", as: PinnedMessages.self)!.items
    }

    /// Full-text search across conversations the user can read (or one of them), newest first.
    public func searchMessages(_ query: String, conversationId: String? = nil, senderId: String? = nil, cursor: String? = nil, limit: Int? = nil) async throws -> MessageSearchResult {
        let q = Self.queryString([("q", query), ("conversation_id", conversationId), ("sender_id", senderId), ("cursor", cursor), ("limit", limit.map(String.init))])
        return try await request("GET", "/v1/messages/search" + q, as: MessageSearchResult.self)!
    }

    // MARK: Attachments

    /// Uploads a file straight to storage with a presigned URL, then returns the attachment to pass
    /// to `send` in `attachmentIds`. It may still be `scanning`; downloads open once it is `ready`.
    public func uploadAttachment(_ conversationId: String, fileName: String, mediaType: String, data: Data) async throws -> Attachment {
        guard !data.isEmpty else { throw LynkoriaError(code: ErrorCodes.badRequest, message: "The attachment is empty") }
        let intent = try await request("POST", "/v1/attachments/upload-intent", body: [
            "conversationId": conversationId, "fileName": fileName, "size": data.count, "mediaType": mediaType,
        ], as: UploadIntent.self)!
        guard let url = URL(string: intent.uploadUrl) else { throw LynkoriaError(code: ErrorCodes.internalError, message: "Invalid upload URL") }
        var put = URLRequest(url: url)
        put.httpMethod = "PUT"
        for (k, v) in intent.headers ?? [:] { put.setValue(v, forHTTPHeaderField: k) }
        put.httpBody = data
        let res: URLResponse
        do { (_, res) = try await session.data(for: put) } catch {
            throw LynkoriaError.unavailable("Upload failed: \(error.localizedDescription)")
        }
        let status = (res as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw LynkoriaError(code: ErrorCodes.badRequest, message: "Upload failed with HTTP \(status)", status: status) }
        return try await request("POST", "/v1/attachments/\(enc(intent.attachment.id))/complete", as: Attachment.self)!
    }

    /// A short-lived signed URL for a `ready` attachment of a conversation the user can read.
    public func attachmentUrl(_ attachmentId: String) async throws -> DownloadUrl {
        try await request("GET", "/v1/attachments/\(enc(attachmentId))/url", as: DownloadUrl.self)!
    }

    static let maxSafeSeq = 9_007_199_254_740_991

    /// `?a=1&b=2` from the pairs that have a value; empty when none do.
    static func queryString(_ pairs: [(String, String?)]) -> String {
        let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+?#"))
        let parts = pairs.compactMap { k, v in v.map { "\(k)=\($0.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0)" } }
        return parts.isEmpty ? "" : "?" + parts.joined(separator: "&")
    }

    /// Idempotent: retry with the same `clientMessageId` after a failure. Uses the socket when connected.
    @discardableResult
    public func send(
        _ conversationId: String,
        text: String,
        attachmentIds: [String] = [],
        parentMessageId: String? = nil,
        clientMessageId: String = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
        mentions: [String] = [],
        gif: GifReference? = nil
    ) async throws -> Message {
        var body: [String: Any] = ["clientMessageId": clientMessageId, "text": text, "attachmentIds": attachmentIds]
        if let parentMessageId { body["parentMessageId"] = parentMessageId }
        if let gif {
            guard gif.isSupported else { throw GifServiceError.configuration }
            body["gif"] = ["slug": gif.slug, "provider": gif.provider, "version": gif.version]
        }
        if !mentions.isEmpty { body["mentions"] = mentions }
        if state == .connected {
            do {
                var withConversation = body
                withConversation["conversationId"] = conversationId
                let data = try await ack("message:send", withConversation)
                let json = try JSONSerialization.data(withJSONObject: data ?? [:])
                return try decoder.decode(SendMessageResponse.self, from: json).message
            } catch let e as LynkoriaError where e.code != "service_unavailable" {
                throw e
            } catch {
                // fall back to REST
            }
        }
        return try await request("POST", "/v1/conversations/\(enc(conversationId))/messages", body: body, as: SendMessageResponse.self)!.message
    }

    /// Replaces the text; `mentions` replaces the mentions when given.
    @discardableResult
    public func edit(_ messageId: String, text: String, mentions: [String]? = nil) async throws -> Message {
        var body: [String: Any] = ["text": text]
        if let mentions { body["mentions"] = mentions }
        return try await request("PATCH", "/v1/messages/\(enc(messageId))", body: body, as: Message.self)!
    }

    public func pin(_ messageId: String) async throws {
        _ = try await request("POST", "/v1/messages/\(enc(messageId))/pin", as: Empty.self)
    }

    public func unpin(_ messageId: String) async throws {
        _ = try await request("DELETE", "/v1/messages/\(enc(messageId))/pin", as: Empty.self)
    }

    /// The user's own notification level: all, mentions or none.
    public func setNotificationLevel(_ conversationId: String, level: String) async throws {
        _ = try await request("PUT", "/v1/conversations/\(enc(conversationId))/notification-level", body: ["level": level], as: Empty.self)
    }

    public func delete(_ messageId: String) async throws {
        _ = try await request("DELETE", "/v1/messages/\(enc(messageId))", as: Empty.self)
    }

    public func react(_ messageId: String, emoji: String) async throws {
        _ = try await request("POST", "/v1/messages/\(enc(messageId))/reactions", body: ["emoji": emoji], as: Empty.self)
    }

    public func unreact(_ messageId: String, emoji: String) async throws {
        _ = try await request("DELETE", "/v1/messages/\(enc(messageId))/reactions/\(enc(emoji))", as: Empty.self)
    }

    public func markRead(_ conversationId: String, seq: Int) async throws {
        _ = try await request("POST", "/v1/conversations/\(enc(conversationId))/read", body: ["seq": seq], as: Empty.self)
    }

    public func startTyping(_ conversationId: String) { socket?.emit("typing:start", ["conversationId": conversationId]) }
    public func stopTyping(_ conversationId: String) { socket?.emit("typing:stop", ["conversationId": conversationId]) }

    // MARK: Presence

    /// Watches these users' presence. Returns their current presence and also emits it on
    /// `presenceEvents()`, as it does again after every reconnect, so consumers stay current.
    public func subscribePresence(_ userIds: [String]) async throws -> [Presence] {
        presenceSubs.formUnion(userIds)
        let before = presenceLatest
        let data = try await ack("presence:subscribe", ["userIds": userIds])
        let current = try decoder.decode([Presence].self, from: JSONSerialization.data(withJSONObject: data ?? []))
        return current.compactMap { presence in
            let id = presence.userId
            guard presenceSubs.contains(id) else { return nil }
            if let latest = presenceLatest[id], latest != before[id] { return latest }
            presenceOut.yield(presence)
            return presence
        }
    }

    public func unsubscribePresence(_ userIds: [String]) {
        presenceSubs.subtract(userIds)
        for id in userIds { presenceLatest.removeValue(forKey: id) }
        socket?.emit("presence:unsubscribe", ["userIds": userIds])
    }

    private func sendPresenceHeartbeat() {
        socket?.emit("presence:heartbeat", ["idle": presenceIdle])
    }

    /// Report inactivity for this device. Other active devices keep the account online.
    public func setIdle(_ idle: Bool) {
        guard presenceIdle != idle else { return }
        presenceIdle = idle
        if state == .connected { sendPresenceHeartbeat() }
    }

    /// available | away | dnd | busy | invisible
    public func setStatus(_ status: String) async throws { _ = try await ack("presence:set-status", ["status": status]) }

    public func presence(of userId: String) async throws -> Presence {
        try await request("GET", "/v1/presence/\(enc(userId))", as: Presence.self)!
    }

    // MARK: Push

    /// Register on every APNs/PushKit token change. `provider`: `apns` (alerts) or `apns_voip` (PushKit).
    public func registerPushToken(provider: String, token: String, appId: String, apnsEnvironment: String) async throws -> PushDevice {
        try await request("PUT", "/v1/push/devices", body: [
            "platform": provider == "fcm" ? "android" : "ios",
            "provider": provider,
            "token": token,
            "appId": appId,
            "apnsEnvironment": apnsEnvironment,
        ], as: PushDevice.self)!
    }

    /// Devices registered for the signed-in user.
    public func pushDevices() async throws -> [PushDevice] {
        struct List: Decodable, Sendable { let devices: [PushDevice] }
        return try await request("GET", "/v1/push/devices", as: List.self)!.devices
    }

    /// Call on sign-out so this device stops receiving the user's pushes.
    public func unregisterPush(provider: String? = nil) async throws {
        _ = try await request("DELETE", "/v1/push/devices" + (provider.map { "?provider=\($0)" } ?? ""), as: Empty.self)
    }

    public func notificationPreferences() async throws -> NotificationPreferences {
        try await request("GET", "/v1/push/preferences", as: NotificationPreferences.self)!
    }

    public func setNotificationPreferences(_ prefs: NotificationPreferences) async throws {
        _ = try await request("PUT", "/v1/push/preferences", body: ["calls": prefs.calls, "messages": prefs.messages], as: Empty.self)
    }

    private nonisolated func enc(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?&=#"))) ?? s
    }
}

/// Lets the outbox reach its client without a retain cycle (the client owns the outbox).
final class WeakClient: @unchecked Sendable {
    weak var client: LynkoriaClient?
}

/// APNs device tokens arrive as `Data`; Lynkoria expects lowercase hex.
public func apnsTokenString(_ token: Data) -> String { token.map { String(format: "%02x", $0) }.joined() }
