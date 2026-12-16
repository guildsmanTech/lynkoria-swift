import Foundation

// Wire models mirror @lynkoria/contracts. Decoding ignores unknown keys, so new server fields are safe.

public struct Attachment: Codable, Sendable, Equatable {
    public let id: String
    public let fileName: String
    public let mediaType: String
    public let size: Int
    public let status: String
    public let scanStatus: String?
}

public struct Reaction: Codable, Sendable, Equatable {
    public let userId: String
    public let emoji: String
}

/// Replies to a top-level message; `participantIds` are up to 5 recent repliers, newest first.
public struct ThreadSummary: Codable, Sendable, Equatable {
    public let replyCount: Int
    public let lastReplyAt: String?
    public let participantIds: [String]
}

public struct Message: Codable, Sendable, Equatable {
    public let id: String
    public let conversationId: String
    public let seq: Int
    public let senderId: String
    public let clientMessageId: String
    public let kind: String
    public let body: String?
    public let attachments: [Attachment]
    public let reactions: [Reaction]
    public let parentMessageId: String?
    public let createdAt: String
    public let editedAt: String?
    public let deletedAt: String?
    // Optional so payloads from servers that predate them still decode.
    public let mentions: [String]?
    public let thread: ThreadSummary?
    public let pinnedAt: String?
    public let pinnedBy: String?
    public let gif: GifReference?
}

/// `type`: message.created | message.updated | message.deleted | message.pinned | message.unpinned |
/// reaction.added | reaction.removed. `actorId` is who caused it (nil for imported history).
public struct ConversationEvent: Codable, Sendable, Equatable {
    public let conversationId: String
    public let seq: Int
    public let type: String
    public let message: Message
    public let reaction: Reaction?
    public let createdAt: String
    public let actorId: String?
}

public struct ConversationEventPage: Codable, Sendable {
    public let items: [ConversationEvent]
    public let lastSeq: Int
    public let hasMore: Bool
}

public struct Conversation: Codable, Sendable {
    public let id: String
    public let tenantId: String
    public let type: String
    public let productConversationId: String?
    public let title: String?
    public let lastSeq: Int
    public let lastMessageAt: String?
    public let createdAt: String
    public let readSeq: Int?
    public let description: String?
    /// `private` or `public`.
    public let visibility: String?
    public let archivedAt: String?
    public let memberCount: Int?
    /// Both members of a `dm`.
    public let memberIds: [String]?
    /// owner | admin | member | viewer; nil when reading a public conversation as a non-member.
    public let role: String?
    /// all | mentions | none
    public let notificationLevel: String?
    public let unreadCount: Int?
    public let mentionCount: Int?
}

public struct ConversationList: Codable, Sendable {
    public let items: [Conversation]
    public let nextCursor: String?
}

public struct SendMessageResponse: Codable, Sendable {
    public let message: Message
    /// False when the send was an idempotent retry of an already stored message.
    public let created: Bool
}

public struct Presence: Codable, Sendable, Equatable {
    public let userId: String
    public let status: String
    public let lastSeenAt: String?
    public let inCall: Bool?
    public let effectiveStatus: String?
    public let revision: Int64?
    public let activity: String?
    public let preferredStatus: String?
    public let connected: Bool?
}

/// Any JSON value, for payloads whose shape your product defines (call signal `data`).
public enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }

    public var stringValue: String? { if case .string(let v) = self { v } else { nil } }
    public var numberValue: Double? { if case .number(let v) = self { v } else { nil } }
    public var boolValue: Bool? { if case .bool(let v) = self { v } else { nil } }
    public subscript(key: String) -> JSONValue? { if case .object(let o) = self { o[key] } else { nil } }
}

/// `type`: invited | ringing | accepted | declined | ended. `data` is what the sender's backend
/// attached (for example which conversation to open); empty when none.
public struct CallSignal: Codable, Sendable, Equatable {
    public let callId: String
    public let type: String
    public let fromUserId: String?
    public let data: [String: JSONValue]
    public let sentAt: String

    public init(callId: String, type: String, fromUserId: String?, data: [String: JSONValue] = [:], sentAt: String) {
        self.callId = callId
        self.type = type
        self.fromUserId = fromUserId
        self.data = data
        self.sentAt = sentAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        callId = try c.decode(String.self, forKey: .callId)
        type = try c.decode(String.self, forKey: .type)
        fromUserId = try c.decodeIfPresent(String.self, forKey: .fromUserId)
        data = try c.decodeIfPresent([String: JSONValue].self, forKey: .data) ?? [:]
        sentAt = try c.decode(String.self, forKey: .sentAt)
    }
}

public struct TypingUpdate: Sendable, Equatable {
    public let conversationId: String
    public let userId: String
    public let typing: Bool
}

public struct ReadEvent: Codable, Sendable {
    public let conversationId: String
    public let userId: String
    public let seq: Int
}

/// A conversation changed for this user. `reason`: `members_changed` (members or roles changed),
/// `removed` (the user left or was removed: drop it from the UI), `updated` (title, description,
/// metadata, visibility or archive state: reload it) or `history_imported` (reload history).
public struct ConversationUpdate: Codable, Sendable, Equatable {
    public let conversationId: String
    public let reason: String
    public init(conversationId: String, reason: String) {
        self.conversationId = conversationId
        self.reason = reason
    }
}

public struct PushDevice: Codable, Sendable {
    public let id: String
    public let deviceId: String
    public let platform: String
    public let provider: String
    public let appId: String
    public let updatedAt: String
}

public struct NotificationPreferences: Codable, Sendable, Equatable {
    public var calls: Bool
    public var messages: Bool
    public init(calls: Bool, messages: Bool) {
        self.calls = calls
        self.messages = messages
    }
}

public struct ConversationMember: Codable, Sendable, Equatable {
    public let userId: String
    /// owner | admin | member | viewer
    public let role: String
    public let joinedAt: String
    public let readSeq: Int
}

public struct ConversationMemberPage: Codable, Sendable {
    public let items: [ConversationMember]
    public let nextCursor: String?
}

public struct MessageSearchResult: Codable, Sendable {
    public let items: [Message]
    public let nextCursor: String?
}

/// A short-lived signed download URL.
public struct DownloadUrl: Codable, Sendable, Equatable {
    public let url: String
    public let expiresAt: String
}

/// Which history page to load. `threadId` limits it to replies of that root message; `topLevel`
/// leaves replies out (what a channel timeline shows); `withAttachments` keeps only messages with files.
public struct HistoryOptions: Sendable, Equatable {
    public var beforeSeq: Int?
    public var limit: Int
    public var threadId: String?
    public var topLevel: Bool
    public var withAttachments: Bool

    public init(beforeSeq: Int? = nil, limit: Int = 50, threadId: String? = nil, topLevel: Bool = false, withAttachments: Bool = false) {
        self.beforeSeq = beforeSeq
        self.limit = limit
        self.threadId = threadId
        self.topLevel = topLevel
        self.withAttachments = withAttachments
    }
}

struct PinnedMessages: Decodable, Sendable { let items: [Message] }

struct UploadIntent: Decodable, Sendable {
    let attachment: Attachment
    let uploadUrl: String
    let headers: [String: String]?
}

/// Media credentials your backend obtained from `POST /v1/calls/{id}/join-token`.
public struct JoinCredentials: Codable, Sendable {
    public let url: String
    public let token: String
    public init(url: String, token: String) {
        self.url = url
        self.token = token
    }
}

/// Transport models for an external MLS engine. Ciphertext is opaque to this SDK.
public struct EncryptionDevice: Decodable, Sendable {
    public let id, userId, keyPackage: String
    public let revoked: Bool
}

public struct EncryptedEnvelope: Decodable, Sendable {
    public let id, deviceId: String
    public let sequence: Int
    public let roster: [String]
    public let commit, ciphertext: String
    public let welcome: String?

    public init(id: String, deviceId: String, sequence: Int, roster: [String], commit: String, welcome: String?, ciphertext: String) {
        self.id = id
        self.deviceId = deviceId
        self.sequence = sequence
        self.roster = roster
        self.commit = commit
        self.welcome = welcome
        self.ciphertext = ciphertext
    }
}

public struct EncryptedSync: Decodable, Sendable {
    public let members: [String]
    public let devices: [EncryptionDevice]
    public let events: [EncryptedEnvelope]
    public let more: Bool
}

public struct EncryptedObject: Decodable, Sendable {
    public let id, url: String
}
