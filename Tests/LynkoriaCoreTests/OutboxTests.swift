import Foundation
import XCTest
@testable import LynkoriaCore

/// A clock the test moves by hand, so backoff is checked without waiting.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.lock(); defer { lock.unlock() }; return current }
    func advance(_ seconds: TimeInterval) { lock.lock(); current += seconds; lock.unlock() }
}

/// Records sends and fails them on demand.
actor Sender {
    var texts: [String] = []
    var failing: Set<String> = []
    var refuse = false
    func setFailing(_ conversations: Set<String>) { failing = conversations }
    func setRefuse(_ value: Bool) { refuse = value }

    func send(_ q: QueuedMessage) throws -> Message {
        if refuse { throw LynkoriaError(code: ErrorCodes.forbidden, message: "not a member", status: 403) }
        if failing.contains(q.conversationId) { throw LynkoriaError(code: ErrorCodes.unavailable, message: "offline") }
        texts.append(q.text)
        let json = #"{"id":"m-\#(q.clientMessageId)","conversationId":"\#(q.conversationId)","seq":1,"senderId":"u","clientMessageId":"\#(q.clientMessageId)","kind":"text","body":"\#(q.text)","attachments":[],"reactions":[],"createdAt":"t"}"#
        return try JSONDecoder().decode(Message.self, from: Data(json.utf8))
    }
}

final class OutboxTests: XCTestCase {
    private func outbox(_ sender: Sender, _ clock: TestClock, storage: any OutboxStorage = MemoryOutboxStorage()) -> LynkoriaOutbox {
        LynkoriaOutbox(storage: storage, clock: { clock.now }, random: { 0.5 }) { try await sender.send($0) }
    }

    func testDeliversInOrderPerConversationAndLeavesTheQueue() async throws {
        let sender = Sender()
        let box = outbox(sender, TestClock())
        await box.dispose()
        try await box.enqueue("c1", text: "one", clientMessageId: "a")
        try await box.enqueue("c1", text: "two", clientMessageId: "b")
        try await box.enqueue("c2", text: "three", clientMessageId: "c")
        await box.flush()
        let texts = await sender.texts
        XCTAssertEqual(texts, ["one", "two", "three"])
        let queued = await box.queued
        XCTAssertTrue(queued.isEmpty)
    }

    func testTransientFailuresBackOffAndKeepLaterMessagesWaiting() async throws {
        let sender = Sender()
        let clock = TestClock()
        await sender.setFailing(["c1"])
        let box = outbox(sender, clock)
        try await box.enqueue("c1", text: "first", clientMessageId: "a")
        try await box.enqueue("c1", text: "second", clientMessageId: "b")
        try await box.enqueue("c2", text: "other", clientMessageId: "c")
        await box.flush()
        var texts = await sender.texts
        XCTAssertEqual(texts, ["other"])
        let c1 = await box.list(conversationId: "c1")
        XCTAssertEqual(c1[0].status, .pending)
        XCTAssertEqual(c1[0].attempts, 1)
        XCTAssertEqual(c1[0].lastError?.code, ErrorCodes.unavailable)
        XCTAssertEqual(c1[0].retryAt?.timeIntervalSince(clock.now), LynkoriaOutbox.retryBase)
        XCTAssertEqual(c1[1].attempts, 0) // waits behind the first, never tried
        // Not due yet: a flush does nothing.
        await box.flush()
        let awaited1 = await box.list(conversationId: "c1")[0].attempts
        XCTAssertEqual(awaited1, 1)
        await sender.setFailing([])
        clock.advance(LynkoriaOutbox.retryBase + 0.1)
        await box.flush()
        texts = await sender.texts
        XCTAssertEqual(texts, ["other", "first", "second"])
        await box.dispose()
    }

    func testPermanentRefusalsFailUntilRetriedOrCancelled() async throws {
        let sender = Sender()
        await sender.setRefuse(true)
        let box = outbox(sender, TestClock())
        try await box.enqueue("c1", text: "x", clientMessageId: "a")
        await box.flush()
        let awaited2 = await box.queued.first?.status
        XCTAssertEqual(awaited2, .failed)
        await sender.setRefuse(false)
        await box.retry("a")
        await box.flush()
        let awaited3 = await box.queued.isEmpty
        XCTAssertTrue(awaited3)
        await sender.setRefuse(true)
        try await box.enqueue("c1", text: "y", clientMessageId: "b")
        await box.flush()
        let cancelled = await box.cancel("b")
        let again = await box.cancel("b")
        XCTAssertTrue(cancelled)
        XCTAssertFalse(again)
    }

    func testResumeSkipsTheBackoffAndEnqueueIsIdempotent() async throws {
        let sender = Sender()
        await sender.setFailing(["c1"])
        let box = outbox(sender, TestClock())
        try await box.enqueue("c1", text: "x", clientMessageId: "a")
        try await box.enqueue("c1", text: "x again", clientMessageId: "a")
        await box.flush()
        let awaited4 = await box.queued.count
        XCTAssertEqual(awaited4, 1)
        await sender.setFailing([])
        await box.resume()
        let awaited5 = await box.queued.isEmpty
        XCTAssertTrue(awaited5)
        let awaited6 = await sender.texts
        XCTAssertEqual(awaited6, ["x"])
        await box.dispose()
    }

    func testFileStorageSurvivesARestartAndRetriesAnInterruptedSend() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("outbox-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        // Storage as a crash left it: one message was in flight.
        let interrupted = QueuedMessage(
            clientMessageId: "a", conversationId: "c1", text: "kept", attachmentIds: [], parentMessageId: nil, mentions: [],
            status: .sending, attempts: 1, queuedAt: Date(), retryAt: nil, lastError: nil
        )
        try await FileOutboxStorage(url: url).save([interrupted])
        let sender = Sender()
        let box = outbox(sender, TestClock(), storage: FileOutboxStorage(url: url))
        await box.ready()
        let awaited7 = await box.queued.first?.status
        XCTAssertEqual(awaited7, .pending)
        await box.flush()
        let awaited8 = await sender.texts
        XCTAssertEqual(awaited8, ["kept"])
        let awaited9 = try await FileOutboxStorage(url: url).load()
        XCTAssertEqual(awaited9, [])
    }
}
