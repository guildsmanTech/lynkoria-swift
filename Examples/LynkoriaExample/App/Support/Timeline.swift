import Foundation
import LynkoriaCore

/// The messages one conversation screen shows (a channel timeline, or one thread), kept in order
/// as history pages and live events arrive. Value type, so it is easy to test and to publish.
public struct Timeline: Sendable, Equatable {
    /// The thread root when this is a thread view; nil for the conversation timeline.
    public let threadId: String?
    public private(set) var messages: [Message] = []
    public private(set) var lastSeq = 0
    /// How far each member has read, for "Seen by".
    public var reads: [String: Int] = [:]

    public init(threadId: String? = nil) { self.threadId = threadId }

    /// Replies belong to their thread view; the timeline shows top-level messages only.
    public func includes(_ m: Message) -> Bool { m.parentMessageId == threadId }

    public var oldestSeq: Int? { messages.first?.seq }

    /// Adds a history page (newest or older), skipping messages already shown. `lastSeq` is the
    /// page's conversation sequence, which reactions and edits move past the newest message.
    public mutating func merge(_ page: [Message], lastSeq pageLastSeq: Int = 0) {
        let known = Set(messages.map(\.id))
        messages += page.filter { !known.contains($0.id) && includes($0) }
        messages.sort { $0.seq < $1.seq }
        lastSeq = max(lastSeq, pageLastSeq, messages.last?.seq ?? 0)
    }

    /// Applies a live event. Returns the parent message id to refetch when a reply changes a
    /// thread summary shown here.
    @discardableResult
    public mutating func apply(_ e: ConversationEvent) -> String? {
        lastSeq = max(lastSeq, e.seq)
        if let i = messages.firstIndex(where: { $0.id == e.message.id }) {
            messages[i] = e.message
        } else if includes(e.message) {
            messages.append(e.message)
            messages.sort { $0.seq < $1.seq }
        }
        guard let parent = e.message.parentMessageId, e.type == "message.created" || e.type == "message.deleted" else { return nil }
        return parent
    }

    public mutating func replace(_ m: Message) {
        if let i = messages.firstIndex(where: { $0.id == m.id }) { messages[i] = m }
    }

    public mutating func read(_ userId: String, upTo seq: Int) {
        reads[userId] = max(reads[userId] ?? 0, seq)
    }

    /// The newest own message that someone else has read, and who read it (for "✓✓ Seen by").
    public func seenBy(me: String) -> (messageId: String, users: [String])? {
        guard let own = messages.last(where: { $0.senderId == me && $0.deletedAt == nil }) else { return nil }
        let users = reads.filter { $0.key != me && $0.value >= own.seq }.keys.sorted()
        return users.isEmpty ? nil : (own.id, users)
    }
}
