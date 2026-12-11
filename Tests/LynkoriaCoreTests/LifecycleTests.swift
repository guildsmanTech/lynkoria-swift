import Foundation
import XCTest
#if canImport(Network)
import Network
#endif
@testable import LynkoriaCore

/// Connection lifecycle behavior that needs no server.
final class LifecycleTests: XCTestCase {
    func testPingDeadlineComesFromTheOpenPacket() {
        let open = #"0{"sid":"abc","upgrades":[],"pingInterval":25000,"pingTimeout":20000,"maxPayload":1000000}"#
        XCTAssertEqual(SocketIOConnection.pingDeadline(openPacket: open), 45)
        XCTAssertNil(SocketIOConnection.pingDeadline(openPacket: "0{}"))
        XCTAssertNil(SocketIOConnection.pingDeadline(openPacket: "0not json"))
    }

    #if canImport(Network)
    /// The actor is reentrant across the token fetch: two connects at once (app lifecycle plus an
    /// explicit call) must open one socket. Counts TCP connections on a local listener.
    func testConcurrentConnectsOpenOneSocket() async throws {
        final class Counter: @unchecked Sendable {
            let lock = NSLock()
            var accepted = 0
            var connections: [NWConnection] = []
            func add(_ c: NWConnection) { lock.withLock { accepted += 1; connections.append(c) } }
            var count: Int { lock.withLock { accepted } }
        }
        let counter = Counter()
        let listener = try NWListener(using: .tcp, on: .any)
        let ready = expectation(description: "listening")
        listener.newConnectionHandler = { connection in
            counter.add(connection)
            connection.start(queue: .global()) // accept, never answer the WebSocket upgrade
        }
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.start(queue: .global())
        await fulfillment(of: [ready], timeout: 5)
        let port = listener.port!.rawValue
        let client = LynkoriaClient(baseURL: URL(string: "http://127.0.0.1:\(port)")!) {
            try await Task.sleep(nanoseconds: 200_000_000)
            return TokenResult(token: "t", expiresAt: Date().addingTimeInterval(3600))
        }
        async let first: Void = client.connect()
        async let second: Void = client.connect()
        _ = await (first, second)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(counter.count, 1)
        await client.close()
        listener.cancel()
    }

    /// Leaving on purpose (background, sign-out) must look different from a network drop to the
    /// server: the client sends Socket.IO's namespace disconnect ("41") before closing.
    func testDisconnectSendsANamespaceDisconnect() async throws {
        final class Received: @unchecked Sendable {
            let lock = NSLock()
            var texts: [String] = []
            var connection: NWConnection?
            func add(_ t: String) { lock.withLock { texts.append(t) } }
            var all: [String] { lock.withLock { texts } }
        }
        let received = Received()
        let ws = NWProtocolWebSocket.Options()
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        let listener = try NWListener(using: parameters, on: .any)
        let ready = expectation(description: "listening")
        let gotDisconnect = expectation(description: "namespace disconnect")
        @Sendable func send(_ text: String, on c: NWConnection) {
            let meta = NWProtocolWebSocket.Metadata(opcode: .text)
            c.send(content: text.data(using: .utf8), contentContext: .init(identifier: "t", metadata: [meta]), completion: .idempotent)
        }
        @Sendable func receive(_ c: NWConnection) {
            c.receiveMessage { data, _, _, error in
                guard error == nil, let data, let text = String(data: data, encoding: .utf8) else { return }
                received.add(text)
                if text.hasPrefix("40") { send(#"40{"sid":"n"}"#, on: c) }
                if text == "41" { gotDisconnect.fulfill() }
                receive(c)
            }
        }
        listener.newConnectionHandler = { c in
            received.connection = c
            c.stateUpdateHandler = { state in
                if case .ready = state {
                    send(#"0{"sid":"s","upgrades":[],"pingInterval":25000,"pingTimeout":20000,"maxPayload":1000}"#, on: c)
                    receive(c)
                }
            }
            c.start(queue: .global())
        }
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.start(queue: .global())
        await fulfillment(of: [ready], timeout: 5)
        let client = LynkoriaClient(baseURL: URL(string: "http://127.0.0.1:\(listener.port!.rawValue)")!) {
            TokenResult(token: "t", expiresAt: Date().addingTimeInterval(3600))
        }
        let states = client.stateChanges()
        await client.connect()
        for await state in states where state == .connected { break }
        await client.disconnect()
        await fulfillment(of: [gotDisconnect], timeout: 5)
        XCTAssertEqual(received.all.last, "41")
        await client.close()
        received.connection?.cancel()
        listener.cancel()
    }
    #endif

    /// disconnect() during the token fetch wins: no socket is opened afterwards.
    func testDisconnectDuringTokenFetchStaysDisconnected() async throws {
        let client = LynkoriaClient(baseURL: URL(string: "http://127.0.0.1:9")!) {
            try await Task.sleep(nanoseconds: 200_000_000)
            return TokenResult(token: "t", expiresAt: Date().addingTimeInterval(3600))
        }
        let connecting = Task { await client.connect() }
        try await Task.sleep(nanoseconds: 50_000_000)
        await client.disconnect()
        await connecting.value
        let state = await client.connectionState
        XCTAssertEqual(state, .disconnected)
        await client.close()
    }

    func testCloseEndsEveryStream() async throws {
        let client = LynkoriaClient(baseURL: URL(string: "http://127.0.0.1:9")!) {
            TokenResult(token: "t", expiresAt: Date().addingTimeInterval(3600))
        }
        let messages = client.messageEvents()
        let states = client.stateChanges()
        let updates = client.conversationUpdates()
        let ended = Task {
            for await _ in messages {}
            for await _ in states {}
            for await _ in updates {}
            return true
        }
        await client.close()
        let finished = await ended.value
        XCTAssertTrue(finished)
        // Streams requested after close end immediately.
        var count = 0
        for await _ in client.presenceEvents() { count += 1 }
        XCTAssertEqual(count, 0)
    }
}
