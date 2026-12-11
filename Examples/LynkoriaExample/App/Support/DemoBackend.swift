import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import LynkoriaCore

public struct BackendError: Error, LocalizedError, Sendable {
    public let message: String
    public var errorDescription: String? { message }
}

/// What the backend returns for a messaging token: the token and the Lynkoria API to use it with.
public struct SessionToken: Sendable {
    public let token: TokenResult
    public let apiUrl: URL?
}

public struct JoinInfo: Sendable {
    public let credentials: JoinCredentials
    public let callId: String
    public let identity: String
}

/// The product backend of the web examples (`/api/lynkoria/...`, see `examples/shared/src/server.ts`).
/// It holds the Lynkoria service key; the app never does. The demo identifies the user with
/// `x-demo-user`: a real app sends its own session instead.
public struct DemoBackend: Sendable {
    public let baseURL: URL
    public let user: String
    public let workspace: String
    private let session: URLSession

    public init(baseURL: URL, user: String, workspace: String, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.user = user
        self.workspace = workspace
        self.session = session
    }

    private func post(_ path: String, _ body: [String: Any] = [:], workspace: String? = nil) async throws -> [String: Any] {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/lynkoria/\(path)"))
        req.httpMethod = "POST"
        req.setValue(user, forHTTPHeaderField: "x-demo-user")
        req.setValue(workspace ?? self.workspace, forHTTPHeaderField: "x-demo-workspace")
        req.setValue("native", forHTTPHeaderField: "x-demo-device")
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data: Data, res: URLResponse
        do { (data, res) = try await session.data(for: req) } catch {
            throw BackendError(message: "Cannot reach the backend at \(baseURL.absoluteString) (\(error.localizedDescription))")
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let status = (res as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw BackendError(message: json["message"] as? String ?? json["error"] as? String ?? "HTTP \(status)")
        }
        return json
    }

    private func string(_ json: [String: Any], _ key: String) throws -> String {
        guard let value = json[key] as? String else { throw BackendError(message: "The backend response has no \(key)") }
        return value
    }

    public func messagingToken() async throws -> SessionToken {
        let res = try await post("messaging-token")
        let token = try string(res, "token")
        return SessionToken(token: TokenResult(token: token, expiresAt: jwtExpiry(token)), apiUrl: (res["apiUrl"] as? String).flatMap(URL.init(string:)))
    }

    /// Opens (creating on first use) the conversation behind a slug; returns its Lynkoria id.
    public func openConversation(_ slug: String) async throws -> String {
        try string(try await post("conversations", ["slug": slug]), "conversationId")
    }

    /// Creates a private group; returns its slug.
    public func createGroup(title: String, memberIds: [String]) async throws -> String {
        try string(try await post("conversations", ["title": title, "memberIds": memberIds]), "slug")
    }

    public func joinCall(_ key: String, workspace: String? = nil) async throws -> JoinInfo {
        let res = try await post("calls/\(key)/join", workspace: workspace)
        return JoinInfo(
            credentials: JoinCredentials(url: try string(res, "url"), token: try string(res, "token")),
            callId: try string(res, "callId"),
            identity: try string(res, "identity")
        )
    }

    /// Joins a ringing call by its Lynkoria id (from a push or the system call screen): the backend maps
    /// it to the product call and returns the call key and workspace with the credentials.
    public func answer(callId: String) async throws -> (join: JoinInfo, key: String, workspace: String) {
        let res = try await post("calls/\(callId)/answer")
        let join = JoinInfo(
            credentials: JoinCredentials(url: try string(res, "url"), token: try string(res, "token")),
            callId: try string(res, "callId"),
            identity: try string(res, "identity")
        )
        return (join, try string(res, "key"), try string(res, "workspace"))
    }

    /// Declines a ringing call by its Lynkoria id; the backend tells the caller.
    public func decline(callId: String) async throws {
        _ = try await post("calls/\(callId)/decline")
    }

    /// invited | ringing | accepted | declined | ended, delivered to `to` as a call signal.
    public func signal(_ key: String, type: String, to: [String], slug: String? = nil, workspace: String? = nil) async throws {
        var body: [String: Any] = ["type": type, "to": to]
        if let slug { body["slug"] = slug }
        _ = try await post("calls/\(key)/signal", body, workspace: workspace)
    }
}
