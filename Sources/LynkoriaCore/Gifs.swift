import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct GifReference: Codable, Sendable, Equatable {
    public let slug: String
    public let provider: String
    public let version: Int

    public init(slug: String) {
        self.slug = slug
        self.provider = "klipy"
        self.version = 1
    }

    public var isSupported: Bool {
        version == 1 && provider == "klipy" && validGifIdentifier(slug, length: 1...256)
    }
}

private func validGifIdentifier(_ value: String, length: ClosedRange<Int>) -> Bool {
    let bytes = value.utf8
    return length.contains(bytes.count) && bytes.allSatisfy {
        (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
    }
}

public struct GifRendition: Decodable, Sendable {
    public let url: String
    public let width: Int
    public let height: Int

    public var mediaURL: URL? {
        guard let components = URLComponents(string: url), components.scheme == "https",
              ["static.klipy.com", "static1.klipy.com", "static2.klipy.com"].contains(components.host ?? ""),
              components.user == nil, components.password == nil, (components.port ?? 443) == 443,
              width > 0, height > 0 else { return nil }
        return URL(string: url)
    }
}

public struct GifItem: Decodable, Sendable {
    fileprivate let type: String
    fileprivate let slug: String?
    public let title: String?
    public let username: String?
    public let source: String?
    private let file: [String: [String: GifRendition]]?

    public var reference: GifReference { GifReference(slug: slug ?? "") }

    public func rendition(size: String, format: String) -> GifRendition? {
        guard let value = file?[size]?[format], value.mediaURL != nil else { return nil }
        return value
    }
}

public struct GifCategory: Decodable, Sendable {
    public let title: String
    public let query: String

    enum CodingKeys: String, CodingKey { case title = "category", query }
}

public struct GifPage: Sendable {
    public let items: [GifItem]
    public let nextPage: Int?
}

public enum GifReportReason: String, Sendable {
    case offensive, broken, hateSpeech = "hate_speech", harassment, spam, misinformation, copyright
    case illegal, lowQuality = "low_quality", notRelevant = "not_relevant", impersonation, other
}

public enum GifServiceError: Error, Sendable {
    case configuration, credentials, rateLimited(until: Date), unavailable, invalidResponse
}

private struct ProviderResponse<Value: Decodable>: Decodable {
    let result: Bool
    let data: Value?
}

private struct ProviderPage: Decodable {
    let data: [GifItem]
    let hasNext: Bool?
    enum CodingKeys: String, CodingKey { case data, hasNext = "has_next" }
}

private struct ProviderCategories: Decodable { let categories: [GifCategory] }
private struct ProviderAck: Decodable {}

private final class GifRequestPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Uses an ad-free KLIPY key approved for the calling app. Supply an app-issued opaque customer ID.
public actor KlipyClient {
    private let appKey: String
    private let customerId: String
    private let locale: String?
    private let session: URLSession
    private var retryAt = Date.distantPast

    public init(appKey: String, customerId: String, locale: String? = nil) throws {
        guard validGifIdentifier(appKey, length: 1...256), validGifIdentifier(customerId, length: 16...128)
        else { throw GifServiceError.configuration }
        self.appKey = appKey
        self.customerId = customerId
        self.locale = locale
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        self.session = URLSession(configuration: config, delegate: GifRequestPolicy(), delegateQueue: nil)
    }

    deinit { session.finishTasksAndInvalidate() }

    private var personal: [String: String] {
        var values = ["customer_id": customerId]
        values["locale"] = locale
        return values
    }

    private func request<Value: Decodable>(
        _ path: [String], query: [String: String] = [:], method: String = "GET", body: [String: String]? = nil
    ) async throws -> Value? {
        if retryAt > Date() { throw GifServiceError.rateLimited(until: retryAt) }
        var url = URLComponents()
        url.scheme = "https"
        url.host = "api.klipy.com"
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        url.percentEncodedPath = "/" + (["api", "v1", appKey] + path).map {
            $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        }.joined(separator: "/")
        if !query.isEmpty {
            url.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
            url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let endpoint = url.url else { throw GifServiceError.configuration }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = method
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        let result: (Data, URLResponse)
        do {
            result = try await session.data(for: request)
        } catch {
            try Task.checkCancellation()
            throw GifServiceError.unavailable
        }
        guard let response = result.1 as? HTTPURLResponse else { throw GifServiceError.unavailable }
        if response.statusCode == 429 {
            let seconds = response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 5
            retryAt = max(retryAt, Date().addingTimeInterval(max(1, min(86_400, seconds))))
            throw GifServiceError.rateLimited(until: retryAt)
        }
        if [401, 403].contains(response.statusCode) { throw GifServiceError.credentials }
        guard (200..<300).contains(response.statusCode) else { throw GifServiceError.unavailable }
        if response.statusCode == 204 { return nil }
        guard let decoded = try? JSONDecoder().decode(ProviderResponse<Value>.self, from: result.0),
              decoded.result else { throw GifServiceError.invalidResponse }
        return decoded.data
    }

    private func validate(_ items: [GifItem]) throws -> [GifItem] {
        if items.contains(where: { $0.type == "ad" }) { throw GifServiceError.configuration }
        guard items.allSatisfy({ $0.type == "gif" && $0.reference.isSupported }) else {
            throw GifServiceError.invalidResponse
        }
        return items
    }

    private func page(_ path: [String], _ query: [String: String], _ page: Int, _ pageSize: Int) async throws -> GifPage {
        guard (1..<Int.max).contains(page), (1...50).contains(pageSize) else { throw GifServiceError.configuration }
        var params = query
        params["page"] = String(page)
        params["per_page"] = String(pageSize)
        guard let result: ProviderPage = try await request(path, query: params) else {
            throw GifServiceError.invalidResponse
        }
        return GifPage(items: try validate(result.data), nextPage: result.hasNext == true ? page + 1 : nil)
    }

    public func trending(page: Int = 1, pageSize: Int = 24) async throws -> GifPage {
        try await self.page(["gifs", "trending"], personal, page, pageSize)
    }

    public func search(_ query: String, page: Int = 1, pageSize: Int = 24) async throws -> GifPage {
        var params = personal
        params["q"] = query
        return try await self.page(["gifs", "search"], params, page, pageSize)
    }

    public func recent(page: Int = 1, pageSize: Int = 24) async throws -> GifPage {
        try await self.page(["gifs", "recent", customerId], [:], page, pageSize)
    }

    public func categories() async throws -> [GifCategory] {
        guard let result: ProviderCategories = try await request(["gifs", "categories"], query: locale.map { ["locale": $0] } ?? [:])
        else { throw GifServiceError.invalidResponse }
        return result.categories
    }

    public func autocomplete(_ query: String) async throws -> [String] { try await terms("autocomplete", query) }
    public func suggestions(_ query: String) async throws -> [String] { try await terms("search-suggestions", query) }

    private func terms(_ endpoint: String, _ query: String) async throws -> [String] {
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [] }
        guard let result: [String] = try await request([endpoint, query], query: ["limit": "10"])
        else { throw GifServiceError.invalidResponse }
        return result
    }

    public func details(_ references: [GifReference]) async throws -> [GifItem] {
        if references.isEmpty { return [] }
        guard references.allSatisfy(\.isSupported) else { throw GifServiceError.configuration }
        var seen = Set<String>()
        let slugs = references.map(\.slug).filter { seen.insert($0).inserted }.joined(separator: ",")
        guard let page: ProviderPage = try await request(["gifs", "items"], query: ["slugs": slugs])
        else { throw GifServiceError.invalidResponse }
        return try validate(page.data)
    }

    public func resolve(_ reference: GifReference) async throws -> GifItem? {
        let items = try await details([reference])
        return items.count == 1 ? items.first : items.first { $0.reference.slug == reference.slug }
    }

    public func hideRecent(_ reference: GifReference) async throws {
        guard reference.isSupported else { throw GifServiceError.configuration }
        let _: ProviderAck? = try await request(["gifs", "recent", customerId], query: ["slug": reference.slug], method: "DELETE")
    }

    public func share(_ reference: GifReference, query: String = "") async throws {
        try await event("share", reference, "q", query)
    }

    public func report(_ reference: GifReference, reason: GifReportReason) async throws {
        try await event("report", reference, "reason", reason.rawValue)
    }

    private func event(_ endpoint: String, _ reference: GifReference, _ key: String, _ value: String) async throws {
        guard reference.isSupported else { throw GifServiceError.configuration }
        let _: ProviderAck? = try await request(["gifs", endpoint, reference.slug], method: "POST",
            body: ["customer_id": customerId, key: value])
    }
}
