import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import LynkoriaCore

/// Header names are recorded lowercased.
/// Answers requests from a per-test table and records what was sent, so request building
/// (paths, query strings, bodies, headers, the upload flow) is checked without a server.
final class StubProtocol: URLProtocol {
    struct Sent: Sendable { let method: String; let url: String; let headers: [String: String]; let body: Data? }
    nonisolated(unsafe) static var routes: [(match: String, status: Int, body: String)] = []
    nonisolated(unsafe) static var sent: [Sent] = []
    static let lock = NSLock()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var body = request.httpBody
        if body == nil, let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let n = stream.read(&buf, maxLength: buf.count); if n <= 0 { break }; data.append(buf, count: n) }
            stream.close()
            body = data
        }
        let method = request.httpMethod ?? "GET"
        let url = request.url!.absoluteString
        Self.lock.lock()
        let headers = Dictionary((request.allHTTPHeaderFields ?? [:]).map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { a, _ in a })
        Self.sent.append(Sent(method: method, url: url, headers: headers, body: body))
        let route = Self.routes.first { url.contains($0.match) || "\(method) \(url)".contains($0.match) }
        Self.lock.unlock()
        let status = route?.status ?? 404
        let res = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["content-type": "application/json"])!
        client?.urlProtocol(self, didReceive: res, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data((route?.body ?? #"{"error":{"code":"not_found","message":"no route"}}"#).utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class ClientRequestTests: XCTestCase {
    private let message = #"{"id":"m1","conversationId":"c 1","seq":3,"senderId":"ana","clientMessageId":"x","kind":"text","body":"hi","attachments":[],"reactions":[],"parentMessageId":null,"createdAt":"t","editedAt":null,"deletedAt":null}"#

    override func setUp() {
        StubProtocol.routes = []
        StubProtocol.sent = []
    }

    private func client() -> LynkoriaClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        return LynkoriaClient(baseURL: URL(string: "https://api.test/")!, session: URLSession(configuration: config)) {
            TokenResult(token: "tok", expiresAt: Date().addingTimeInterval(3600))
        }
    }

    private func json(_ data: Data?) -> [String: Any] {
        (data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
    }

    func testQueryStringSkipsNilsAndEncodesValues() {
        XCTAssertEqual(LynkoriaClient.queryString([("a", nil)]), "")
        XCTAssertEqual(LynkoriaClient.queryString([("q", "a&b=c d+"), ("x", nil), ("n", "2")]), "?q=a%26b%3Dc%20d%2B&n=2")
    }

    func testConversationListingAndMembers() async throws {
        StubProtocol.routes = [
            ("/members", 200, #"{"items":[{"userId":"ana","role":"owner","joinedAt":"t","readSeq":4}],"nextCursor":"n2"}"#),
            ("/v1/conversations?", 200, #"{"items":[],"nextCursor":null}"#),
            ("/v1/conversations/c%201", 200, #"{"id":"c 1","tenantId":"t","type":"group","productConversationId":null,"title":"T","lastSeq":1,"lastMessageAt":null,"createdAt":"t"}"#),
        ]
        let c = client()
        let conv = try await c.conversation("c 1")
        XCTAssertEqual(conv.title, "T")
        _ = try await c.listConversations(scope: "public", query: "gen", limit: 10)
        _ = try await c.listConversations(cursor: "abc")
        let members = try await c.members("c 1", cursor: "n1", limit: 5)
        XCTAssertEqual(members.items.first?.role, "owner")
        XCTAssertEqual(members.nextCursor, "n2")
        let urls = StubProtocol.sent.map(\.url)
        XCTAssertEqual(urls, [
            "https://api.test/v1/conversations/c%201",
            "https://api.test/v1/conversations?scope=public&q=gen&limit=10",
            "https://api.test/v1/conversations?cursor=abc",
            "https://api.test/v1/conversations/c%201/members?cursor=n1&limit=5",
        ])
        XCTAssertTrue(StubProtocol.sent.allSatisfy { $0.headers["authorization"] == "Bearer tok" })
    }

    func testHistoryOptionsAndMessageLookups() async throws {
        StubProtocol.routes = [
            ("/messages/search", 200, #"{"items":[\#(message)],"nextCursor":null}"#),
            ("/messages?", 200, #"{"items":[],"lastSeq":7,"hasMore":false}"#),
            ("/pins", 200, #"{"items":[\#(message)]}"#),
            ("/v1/messages/m1", 200, message),
        ]
        let c = client()
        _ = try await c.history("c1", options: HistoryOptions(threadId: "root", topLevel: true, withAttachments: true))
        _ = try await c.history("c1", options: HistoryOptions(beforeSeq: 20, limit: 10))
        let m = try await c.message("m1")
        XCTAssertEqual(m.body, "hi")
        let pins = try await c.pins("c1")
        XCTAssertEqual(pins.count, 1)
        let found = try await c.searchMessages("hello world", conversationId: "c1", senderId: "ana", limit: 3)
        XCTAssertEqual(found.items.first?.id, "m1")
        XCTAssertEqual(StubProtocol.sent.map(\.url), [
            "https://api.test/v1/conversations/c1/messages?limit=50&before_seq=9007199254740991&thread=root&top_level=true&with_attachments=true",
            "https://api.test/v1/conversations/c1/messages?limit=10&before_seq=20",
            "https://api.test/v1/messages/m1",
            "https://api.test/v1/conversations/c1/pins",
            "https://api.test/v1/messages/search?q=hello%20world&conversation_id=c1&sender_id=ana&limit=3",
        ])
    }

    func testUploadAttachmentFollowsIntentPutComplete() async throws {
        let attachment = #"{"id":"a1","fileName":"f.txt","mediaType":"text/plain","size":5,"status":"scanning","scanStatus":"pending"}"#
        StubProtocol.routes = [
            ("upload-intent", 200, #"{"attachment":\#(attachment),"uploadUrl":"https://storage.test/put/a1?sig=x","headers":{"content-type":"text/plain","x-amz-meta-k":"v"}}"#),
            ("PUT https://storage.test/put/a1", 200, ""),
            ("/v1/attachments/a1/complete", 200, attachment),
            ("/v1/attachments/a1/url", 200, #"{"url":"https://storage.test/get/a1","expiresAt":"t"}"#),
        ]
        let c = client()
        let a = try await c.uploadAttachment("c1", fileName: "f.txt", mediaType: "text/plain", data: Data("hello".utf8))
        XCTAssertEqual(a.id, "a1")
        let url = try await c.attachmentUrl("a1")
        XCTAssertEqual(url.url, "https://storage.test/get/a1")
        let sent = StubProtocol.sent
        XCTAssertEqual(sent.map(\.method), ["POST", "PUT", "POST", "GET"])
        let intent = json(sent[0].body)
        XCTAssertEqual(intent["conversationId"] as? String, "c1")
        XCTAssertEqual(intent["size"] as? Int, 5)
        XCTAssertEqual(intent["mediaType"] as? String, "text/plain")
        XCTAssertEqual(sent[1].url, "https://storage.test/put/a1?sig=x")
        XCTAssertEqual(sent[1].body, Data("hello".utf8))
        XCTAssertEqual(sent[1].headers["x-amz-meta-k"], "v")
        // The presigned PUT must not carry the user's Lynkoria token to storage.
        XCTAssertNil(sent[1].headers["authorization"])
    }

    func testUploadRejectsEmptyDataAndReportsStorageFailure() async throws {
        let c = client()
        do {
            _ = try await c.uploadAttachment("c1", fileName: "f", mediaType: "text/plain", data: Data())
            XCTFail("empty upload accepted")
        } catch let e as LynkoriaError { XCTAssertEqual(e.code, ErrorCodes.badRequest) }
        StubProtocol.routes = [
            ("upload-intent", 200, #"{"attachment":{"id":"a1","fileName":"f","mediaType":"text/plain","size":1,"status":"pending","scanStatus":null},"uploadUrl":"https://storage.test/put/a1"}"#),
            ("PUT https://storage.test", 403, "denied"),
        ]
        do {
            _ = try await c.uploadAttachment("c1", fileName: "f", mediaType: "text/plain", data: Data("x".utf8))
            XCTFail("storage failure ignored")
        } catch let e as LynkoriaError { XCTAssertEqual(e.status, 403) }
        XCTAssertFalse(StubProtocol.sent.contains { $0.url.contains("/complete") })
    }

    func testMemberAndPushDeviceLookups() async throws {
        StubProtocol.routes = [
            ("/members/u%202", 200, #"{"userId":"u 2","role":"viewer","joinedAt":"t","readSeq":4}"#),
            ("/v1/push/devices", 200, #"{"devices":[{"id":"d1","deviceId":"phone","platform":"ios","provider":"apns","appId":"com.example","updatedAt":"t"}]}"#),
        ]
        let c = client()
        let member = try await c.member("c 1", userId: "u 2")
        XCTAssertEqual(member.role, "viewer")
        let devices = try await c.pushDevices()
        XCTAssertEqual(devices.map(\.deviceId), ["phone"])
        XCTAssertEqual(StubProtocol.sent.map { "\($0.method) \($0.url)" }, [
            "GET https://api.test/v1/conversations/c%201/members/u%202",
            "GET https://api.test/v1/push/devices",
        ])
    }

    func testErrorsCarryServerCodeAndRequestId() async throws {
        StubProtocol.routes = [("/v1/messages/gone", 404, #"{"error":{"code":"not_found","message":"Message not found","requestId":"r9"}}"#)]
        do {
            _ = try await client().message("gone")
            XCTFail("expected not_found")
        } catch let e as LynkoriaError {
            XCTAssertEqual(e.code, ErrorCodes.notFound)
            XCTAssertEqual(e.requestId, "r9")
        }
    }

    func testCallSignalDataDecodes() throws {
        let decoder = JSONDecoder()
        let signal = try decoder.decode(CallSignal.self, from: Data(#"{"callId":"c","type":"invited","fromUserId":"ana","data":{"key":"dm-a.b","video":true,"n":2,"nested":{"x":[1,null]}},"sentAt":"t"}"#.utf8))
        XCTAssertEqual(signal.data["key"]?.stringValue, "dm-a.b")
        XCTAssertEqual(signal.data["video"]?.boolValue, true)
        XCTAssertEqual(signal.data["n"]?.numberValue, 2)
        XCTAssertEqual(signal.data["nested"]?["x"], .array([.number(1), .null]))
        let bare = try decoder.decode(CallSignal.self, from: Data(#"{"callId":"c","type":"ended","fromUserId":null,"sentAt":"t"}"#.utf8))
        XCTAssertEqual(bare.data, [:])
        let roundTrip = try decoder.decode(CallSignal.self, from: JSONEncoder().encode(signal))
        XCTAssertEqual(roundTrip, signal)
    }
}
