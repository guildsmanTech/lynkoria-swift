import Foundation

/// Error codes shared with every Lynkoria SDK (`@lynkoria/contracts` ErrorCode), for comparing
/// with `LynkoriaError.code`.
public enum ErrorCodes {
    public static let badRequest = "bad_request"
    public static let unauthorized = "unauthorized"
    public static let forbidden = "forbidden"
    public static let notFound = "not_found"
    public static let conflict = "conflict"
    public static let payloadTooLarge = "payload_too_large"
    public static let rateLimited = "rate_limited"
    public static let quotaExceeded = "quota_exceeded"
    public static let featureDisabled = "feature_disabled"
    public static let internalError = "internal_error"
    public static let unavailable = "service_unavailable"
}

/// Typed error for non-2xx responses, socket acknowledgements and transport failures.
/// `code` matches `@lynkoria/contracts` ErrorCode (e.g. `unauthorized`, `not_found`).
public struct LynkoriaError: Error, Equatable, Sendable {
    public let code: String
    public let message: String
    public let status: Int
    public let requestId: String?

    public init(code: String, message: String, status: Int = 0, requestId: String? = nil) {
        self.code = code
        self.message = message
        self.status = status
        self.requestId = requestId
    }

    static func unavailable(_ message: String) -> LynkoriaError {
        LynkoriaError(code: "service_unavailable", message: message)
    }
}

extension LynkoriaError: LocalizedError {
    /// The server's message, so `error.localizedDescription` is readable in UI and logs.
    public var errorDescription: String? { message }
}

/// A messaging token from your product backend, with an optional expiry.
public struct TokenResult: Sendable {
    public let token: String
    public let expiresAt: Date?
    public init(token: String, expiresAt: Date? = nil) {
        self.token = token
        self.expiresAt = expiresAt
    }
}

/// Reads `exp` from a JWT without verifying it; the server verifies.
public func jwtExpiry(_ token: String) -> Date? {
    let parts = token.split(separator: ".")
    guard parts.count >= 2 else { return nil }
    var b64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    while b64.count % 4 != 0 { b64 += "=" }
    guard let data = Data(base64Encoded: b64),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let exp = obj["exp"] as? Double else { return nil }
    return Date(timeIntervalSince1970: exp)
}

/// Caches the token and refreshes it within `refreshMargin` of expiry; concurrent callers share one fetch.
public actor TokenSource {
    private let fetch: @Sendable () async throws -> TokenResult
    private let now: @Sendable () -> Date
    private let refreshMargin: TimeInterval
    private var cached: (token: String, expiresAt: Date)?
    private var inflight: Task<String, Error>?

    public init(
        refreshMargin: TimeInterval = 60,
        now: @escaping @Sendable () -> Date = { Date() },
        fetch: @escaping @Sendable () async throws -> TokenResult
    ) {
        self.fetch = fetch
        self.now = now
        self.refreshMargin = refreshMargin
    }

    public func token() async throws -> String {
        if let c = cached, c.expiresAt.timeIntervalSince(now()) > refreshMargin { return c.token }
        if let task = inflight { return try await task.value }
        let task = Task { () throws -> String in
            let r = try await fetch()
            let exp = r.expiresAt ?? jwtExpiry(r.token) ?? now().addingTimeInterval(300)
            cached = (r.token, exp)
            return r.token
        }
        inflight = task
        defer { inflight = nil }
        return try await task.value
    }

    public func invalidate() { cached = nil }
}

public enum SequenceDecision: Sendable { case apply, duplicate, gap }

/// Same rules as every Lynkoria SDK: `last + 1` applies, `<= last` is a duplicate, more is a gap
/// to fill with `GET /v1/conversations/{id}/messages?after_seq=last`.
public struct SequenceTracker: Sendable {
    private var last: [String: Int] = [:]
    public init() {}

    public func get(_ conversationId: String) -> Int? { last[conversationId] }
    public var conversations: [String] { Array(last.keys) }

    public mutating func set(_ conversationId: String, _ seq: Int) {
        if let cur = last[conversationId], cur >= seq { return }
        last[conversationId] = seq
    }

    public mutating func decide(_ conversationId: String, _ seq: Int) -> SequenceDecision {
        guard let cur = last[conversationId] else { last[conversationId] = seq; return .apply }
        if seq <= cur { return .duplicate }
        if seq == cur + 1 { last[conversationId] = seq; return .apply }
        return .gap
    }
}

/// Exponential reconnect backoff with ±20% jitter, capped at 30 s.
public func backoff(attempt: Int, base: TimeInterval = 1, cap: TimeInterval = 30, random: Double = Double.random(in: 0...1)) -> TimeInterval {
    let raw = min(cap, base * pow(2, Double(max(0, min(attempt - 1, 20)))))
    return raw * (0.8 + random * 0.4)
}

/// A Lynkoria push from the APNs `lynkoria` dictionary (or FCM data; same keys on every platform).
public enum LynkoriaPush: Equatable, Sendable {
    case incomingCall(callId: String, callType: String, fromUserId: String?, callerName: String?, tenantId: String?)
    /// The caller hung up or another device answered: end the CallKit call / show a missed call.
    case callCancelled(callId: String)
    case message([String: String])
    case custom([String: String])

    public static func parse(_ data: [String: String]) -> LynkoriaPush? {
        switch data["lynkoria_kind"] {
        case "call_incoming":
            guard let id = data["lynkoria_call_id"] else { return nil }
            return .incomingCall(
                callId: id,
                callType: data["lynkoria_call_type"] ?? "one_to_one",
                fromUserId: data["lynkoria_from_user_id"],
                callerName: data["lynkoria_caller_name"],
                tenantId: data["lynkoria_tenant_id"]
            )
        case "call_cancelled":
            guard let id = data["lynkoria_call_id"] else { return nil }
            return .callCancelled(callId: id)
        case "message": return .message(data)
        case "custom": return .custom(data)
        default: return nil
        }
    }

    /// Convenience for `userInfo` / PushKit `dictionaryPayload`.
    public static func parse(userInfo: [AnyHashable: Any]) -> LynkoriaPush? {
        guard let dict = userInfo["lynkoria"] as? [String: Any] else { return nil }
        return parse(dict.compactMapValues { $0 as? String })
    }
}

/// Resumes a continuation at most once, from any thread.
final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) { self.continuation = continuation }

    func resume(_ result: Result<T, Error>) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(with: result)
    }
}

/// The product user and device behind a call participant identity.
public struct ParticipantIdentity: Sendable, Equatable {
    public let userId: String
    /// Empty when the identity names no device.
    public let deviceId: String
}

/// Splits a call participant identity, `project:user:device` (product IDs never contain `:`), as
/// `parseIdentity` in `@lynkoria/client` does. An identity without `:` is returned as the user ID.
public func parseIdentity(_ identity: String) -> ParticipantIdentity {
    let parts = identity.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
    return ParticipantIdentity(userId: parts.count > 1 ? parts[1] : identity, deviceId: parts.count > 2 ? parts[2] : "")
}
