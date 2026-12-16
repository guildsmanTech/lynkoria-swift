import Foundation

/// Where a queued message stands. Accepted messages leave the queue, so none is ever "sent".
public enum OutboxStatus: String, Codable, Sendable {
    /// Waits for a connection or its next retry.
    case pending
    /// In flight.
    case sending
    /// Refused for a reason a retry will not fix; waits for `retry` or `cancel`.
    case failed
}

public struct OutboxError: Codable, Sendable, Equatable {
    public let code: String
    public let message: String
}

/// A message the app asked to send that Lynkoria has not accepted yet. `retryAt` is the earliest
/// next automatic attempt after a transient failure.
public struct QueuedMessage: Codable, Sendable, Equatable {
    public let clientMessageId: String
    public let conversationId: String
    public let text: String
    public let attachmentIds: [String]
    public let parentMessageId: String?
    public let mentions: [String]
    public internal(set) var status: OutboxStatus
    public internal(set) var attempts: Int
    public let queuedAt: Date
    public internal(set) var retryAt: Date?
    public internal(set) var lastError: OutboxError?
    public internal(set) var gif: GifReference?
}

/// A queued message that Lynkoria accepted, with the stored message.
public struct OutboxDelivery: Sendable {
    public let queued: QueuedMessage
    public let message: Message
}

/// Where queued messages survive restarts. The outbox saves the whole (small, capped) list after
/// every change. Use one storage per signed-in user and clear it on sign-out.
public protocol OutboxStorage: Sendable {
    func load() async throws -> [QueuedMessage]
    func save(_ items: [QueuedMessage]) async throws
}

/// Keeps messages in memory only: they survive reconnects, not app termination. The default.
public actor MemoryOutboxStorage: OutboxStorage {
    private var items: [QueuedMessage] = []
    public init() {}
    public func load() async throws -> [QueuedMessage] { items }
    public func save(_ items: [QueuedMessage]) async throws { self.items = items }
}

/// A JSON file, replaced atomically on every change. Use a per-user file in Application Support
/// (for example `lynkoria-outbox-<userId>.json`) and delete it on sign-out.
public struct FileOutboxStorage: OutboxStorage {
    public let url: URL
    public init(url: URL) { self.url = url }

    public func load() async throws -> [QueuedMessage] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode([QueuedMessage].self, from: Data(contentsOf: url))
    }

    public func save(_ items: [QueuedMessage]) async throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(items).write(to: url, options: .atomic)
    }
}

/// Durable, ordered delivery of messages written offline or during an outage. Mirrors
/// `client.outbox` in `@lynkoria/client`: each message keeps its `clientMessageId`, so one that
/// reached Lynkoria before a crash is never posted twice, and messages of one conversation are
/// delivered in the order they were queued. Network, server, rate-limit and authentication
/// failures retry with backoff; other refusals mark the message `failed`.
public actor LynkoriaOutbox {
    public static let limit = 1_000
    static let retryBase: TimeInterval = 2
    static let retryMax: TimeInterval = 60
    private static let transient: Set<String> = [
        ErrorCodes.unavailable, ErrorCodes.internalError, ErrorCodes.rateLimited, ErrorCodes.quotaExceeded, ErrorCodes.unauthorized,
    ]

    private let storage: any OutboxStorage
    private let send: @Sendable (QueuedMessage) async throws -> Message
    private let clock: @Sendable () -> Date
    private let random: @Sendable () -> Double
    private var items: [QueuedMessage] = []
    private var loading: Task<Void, Never>?
    private var flushing: Task<Void, Never>?
    private var again = false
    private var timer: Task<Void, Never>?
    private var lastSave: Task<Void, Error> = Task {}
    private let changesOut = Broadcaster<[QueuedMessage]>()
    private let sentOut = Broadcaster<OutboxDelivery>()

    init(
        storage: any OutboxStorage,
        clock: @escaping @Sendable () -> Date = Date.init,
        random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) },
        send: @escaping @Sendable (QueuedMessage) async throws -> Message
    ) {
        self.storage = storage
        self.clock = clock
        self.random = random
        self.send = send
    }

    /// Queued messages, oldest first.
    public var queued: [QueuedMessage] { items }

    public func list(conversationId: String? = nil) -> [QueuedMessage] {
        items.filter { conversationId == nil || $0.conversationId == conversationId }
    }

    /// The queue after every change.
    public nonisolated func changes() -> AsyncStream<[QueuedMessage]> { changesOut.stream() }

    /// Messages Lynkoria accepted; each then leaves the queue.
    public nonisolated func deliveries() -> AsyncStream<OutboxDelivery> { sentOut.stream() }

    /// Waits until messages saved by an earlier run are loaded. Delivery of restored messages
    /// starts with the next connect (`resume`) or `flush`.
    public func ready() async {
        if let loading { return await loading.value }
        let task = Task {
            // A crash mid-send leaves `sending`; trying again with the same id is safe.
            let restored = ((try? await storage.load()) ?? []).map { item -> QueuedMessage in
                var i = item
                if i.status == .sending { i.status = .pending }
                return i
            }
            self.restore(restored)
        }
        loading = task
        await task.value
    }

    private func restore(_ restored: [QueuedMessage]) {
        items = restored + items.filter { q in !restored.contains { $0.clientMessageId == q.clientMessageId } }
        changesOut.yield(items)
    }

    /// Queues a message and starts delivering it. Queuing the same `clientMessageId` again returns
    /// the existing entry.
    @discardableResult
    public func enqueue(
        _ conversationId: String,
        text: String,
        attachmentIds: [String] = [],
        parentMessageId: String? = nil,
        mentions: [String] = [],
        clientMessageId: String = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
        gif: GifReference? = nil
    ) async throws -> QueuedMessage {
        await ready()
        if let existing = items.first(where: { $0.clientMessageId == clientMessageId }) { return existing }
        guard items.count < Self.limit else {
            throw LynkoriaError(code: ErrorCodes.quotaExceeded, message: "The outbox holds at most \(Self.limit) messages")
        }
        let item = QueuedMessage(
            clientMessageId: clientMessageId, conversationId: conversationId, text: text, attachmentIds: attachmentIds,
            parentMessageId: parentMessageId, mentions: mentions, status: .pending, attempts: 0, queuedAt: clock(),
            retryAt: nil, lastError: nil, gif: gif
        )
        apply(items + [item])
        do { try await persist(items) } catch {
            // Not durable: take it back out so the app can retry with the same id.
            apply(items.filter { $0.clientMessageId != clientMessageId })
            throw error
        }
        flushSoon()
        return item
    }

    /// Puts a failed (or waiting) message back in line now.
    public func retry(_ clientMessageId: String) async {
        await ready()
        update(clientMessageId) { item in
            guard item.status != .sending else { return nil }
            var i = item; i.status = .pending; i.retryAt = nil; return i
        }
        await saveQuietly()
        flushSoon()
    }

    /// Removes a message Lynkoria has not accepted. False when it is in flight or already gone.
    @discardableResult
    public func cancel(_ clientMessageId: String) async -> Bool {
        await ready()
        guard items.contains(where: { $0.clientMessageId == clientMessageId && $0.status != .sending }) else { return false }
        apply(items.filter { $0.clientMessageId != clientMessageId })
        await saveQuietly()
        return true
    }

    /// Connectivity is back: pending messages stop waiting out their backoff. Failed ones still
    /// wait for the app.
    public func resume() async {
        await ready()
        if items.contains(where: { $0.status == .pending && $0.retryAt != nil }) {
            apply(items.map { var i = $0; if i.status == .pending { i.retryAt = nil }; return i })
            await saveQuietly()
        }
        await flush()
    }

    /// Delivers every due message, conversation by conversation in queue order. One flush runs at
    /// a time; a call during a flush makes it run another pass and waits for it.
    public func flush() async {
        await ready()
        if let running = flushing {
            again = true
            return await running.value
        }
        let task = Task {
            repeat {
                self.again = false
                while await self.pass() {}
            } while self.again
            self.flushing = nil
            self.schedule()
        }
        flushing = task
        await task.value
    }

    /// Stops the retry timer; queued messages stay in storage.
    public func dispose() {
        timer?.cancel()
        timer = nil
    }

    private func flushSoon() { Task { await self.flush() } }

    private func pass() async -> Bool {
        var attempted = false
        var blocked = Set<String>()
        for item in items {
            if item.status != .pending || blocked.contains(item.conversationId) { continue }
            if let retryAt = item.retryAt, retryAt > clock() { blocked.insert(item.conversationId); continue }
            guard let claimed = update(item.clientMessageId, {
                guard $0.status == .pending else { return nil }
                var i = $0; i.status = .sending; i.attempts += 1; return i
            }) else { continue }
            await saveQuietly()
            attempted = true
            do {
                let message = try await send(claimed)
                apply(items.filter { $0.clientMessageId != claimed.clientMessageId })
                await saveQuietly()
                sentOut.yield(OutboxDelivery(queued: claimed, message: message))
            } catch {
                let lynkoria = error as? LynkoriaError
                let failure = OutboxError(code: lynkoria?.code ?? ErrorCodes.unavailable, message: lynkoria?.message ?? error.localizedDescription)
                if lynkoria == nil || Self.transient.contains(lynkoria!.code) {
                    blocked.insert(item.conversationId)
                    let wait = backoff(claimed.attempts)
                    let now = clock()
                    update(claimed.clientMessageId) { var i = $0; i.status = .pending; i.lastError = failure; i.retryAt = now.addingTimeInterval(wait); return i }
                } else {
                    update(claimed.clientMessageId) { var i = $0; i.status = .failed; i.lastError = failure; return i }
                }
                await saveQuietly()
            }
        }
        return attempted
    }

    private func schedule() {
        timer?.cancel()
        timer = nil
        // Only the first pending message of each conversation can be due: the ones behind it wait
        // for it, so timing them as due now would re-run empty passes in a loop during a backoff.
        var heads: [String: QueuedMessage] = [:]
        for i in items where i.status == .pending && heads[i.conversationId] == nil { heads[i.conversationId] = i }
        let now = clock()
        guard let next = heads.values.map({ $0.retryAt ?? now }).min() else { return }
        let wait = max(0, next.timeIntervalSince(now))
        timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.flush()
        }
    }

    func backoff(_ attempts: Int) -> TimeInterval {
        min(Self.retryMax, Self.retryBase * pow(2, Double(max(0, attempts - 1)))) * (0.8 + random() * 0.4)
    }

    @discardableResult
    private func update(_ clientMessageId: String, _ change: (QueuedMessage) -> QueuedMessage?) -> QueuedMessage? {
        guard let index = items.firstIndex(where: { $0.clientMessageId == clientMessageId }),
              let next = change(items[index]) else { return nil }
        var all = items
        all[index] = next
        apply(all)
        return next
    }

    private func apply(_ next: [QueuedMessage]) {
        items = next
        changesOut.yield(next)
    }

    /// Saves are chained, so storage always ends with the latest queue even when saves overlap.
    private func persist(_ snapshot: [QueuedMessage]) async throws {
        let previous = lastSave
        let storage = self.storage
        let task = Task { _ = await previous.result; try await storage.save(snapshot) }
        lastSave = task
        try await task.value
    }

    /// A failed save keeps the in-memory queue; the next change saves it again.
    private func saveQuietly() async { try? await persist(items) }
}
