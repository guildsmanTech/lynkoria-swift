import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Socket.IO v4 packet codec (text packets, default namespace) — the subset Lynkoria uses.
public enum SocketIOCodec {
    public struct Packet {
        public let type: Int
        public let ackId: Int?
        public let data: Any?
    }

    /// Decodes the Socket.IO packet inside an Engine.IO `4` (message) frame.
    public static func decode(_ payload: String) -> Packet? {
        let chars = Array(payload)
        guard let first = chars.first, let type = first.wholeNumberValue else { return nil }
        var i = 1
        if i < chars.count, chars[i] == "/" { // namespace: skip "<nsp>,"
            while i < chars.count, chars[i] != "," { i += 1 }
            i = min(i + 1, chars.count)
        }
        let idStart = i
        while i < chars.count, chars[i].isNumber { i += 1 }
        let ackId = i > idStart ? Int(String(chars[idStart..<i])) : nil
        var data: Any?
        if i < chars.count, let bytes = String(chars[i...]).data(using: .utf8) {
            data = try? JSONSerialization.jsonObject(with: bytes, options: [.fragmentsAllowed])
        }
        return Packet(type: type, ackId: ackId, data: data)
    }

    /// CONNECT packet with auth (the Engine.IO frame adds a leading `4`).
    public static func connect(auth: [String: Any]) -> String { "0" + json(auth) }

    /// EVENT packet, optionally requesting an acknowledgement.
    public static func event(_ name: String, _ args: [Any], ackId: Int? = nil) -> String {
        "2" + (ackId.map(String.init) ?? "") + json([name] + args)
    }

    static func json(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys]) else { return "null" }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Engine.IO 4 / Socket.IO 4 client over `URLSessionWebSocketTask`.
final class SocketIOConnection: @unchecked Sendable {
    /// Event payloads travel as JSON bytes so events can cross into the client actor safely.
    enum Event: Sendable {
        case connected
        case connectError(String)
        case event(String, Data?)
        case disconnected(String)
    }

    private let task: URLSessionWebSocketTask
    private let onEvent: @Sendable (Event) -> Void
    private let lock = NSLock()
    private var nextAck = 0
    private var acks: [Int: (Any?) -> Void] = [:]
    private var closedByUser = false
    private var finished = false
    /// Engine.IO liveness: the server pings every `pingInterval`; without a ping for
    /// `pingInterval + pingTimeout` the link is dead (for example after a network switch) even if
    /// the socket has not reported an error yet. Values come from the open packet.
    private var pingDeadline: TimeInterval = 45
    private var watchdog: DispatchWorkItem?
    private static let timers = DispatchQueue(label: "com.lynkoria.socketio.watchdog")

    init(session: URLSession, baseURL: URL, auth: [String: Any], onEvent: @escaping @Sendable (Event) -> Void) {
        // Engine.IO requires the trailing slash in "/socket.io/".
        var base = baseURL.absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        if base.hasPrefix("http") { base = "ws" + base.dropFirst(4) }
        task = session.webSocketTask(with: URL(string: base + "/socket.io/?EIO=4&transport=websocket")!)
        self.onEvent = onEvent
        let authPacket = "4" + SocketIOCodec.connect(auth: auth)
        task.resume()
        receive(authPacket: authPacket)
        armWatchdog() // also bounds the time to the open packet
    }

    /// Restarts the liveness timer; called on open and on every server ping.
    private func armWatchdog() {
        let item = DispatchWorkItem { [weak self] in self?.finish("ping timeout") }
        lock.lock()
        let previous = watchdog
        watchdog = finished ? nil : item
        let deadline = pingDeadline
        let live = !finished
        lock.unlock()
        previous?.cancel()
        if live { Self.timers.asyncAfter(deadline: .now() + deadline, execute: item) }
    }

    /// Reads `pingInterval` and `pingTimeout` (milliseconds) from the Engine.IO open packet.
    static func pingDeadline(openPacket: String) -> TimeInterval? {
        guard let data = openPacket.dropFirst().data(using: .utf8),
              let open = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let interval = (open["pingInterval"] as? NSNumber)?.doubleValue,
              let timeout = (open["pingTimeout"] as? NSNumber)?.doubleValue else { return nil }
        return (interval + timeout) / 1000
    }

    private func receive(authPacket: String) {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                self.finish(error.localizedDescription)
            case .success(.string(let text)):
                // After close() the task stays open until "41" is written: ignore late frames.
                if self.lock.withLock({ self.finished }) { return }
                self.handle(frame: text, authPacket: authPacket)
                self.receive(authPacket: authPacket)
            case .success:
                self.receive(authPacket: authPacket) // binary frames are not used by Lynkoria
            }
        }
    }

    private static let debug = ProcessInfo.processInfo.environment["LYNKORIA_DEBUG"] != nil

    private func handle(frame: String, authPacket: String) {
        if Self.debug { print("[lynkoria] <- \(frame.prefix(120))") }
        guard let kind = frame.first else { return }
        switch kind {
        case "0": // engine open → namespace connect with auth
            if let deadline = Self.pingDeadline(openPacket: frame) {
                lock.lock(); pingDeadline = deadline; lock.unlock()
            }
            armWatchdog()
            send(authPacket)
        case "2": // ping → pong
            armWatchdog()
            send("3")
        case "1": finish("transport close")
        case "4":
            guard let p = SocketIOCodec.decode(String(frame.dropFirst())) else { return }
            switch p.type {
            case 0: onEvent(.connected)
            case 1: finish("io server disconnect")
            case 2:
                guard let arr = p.data as? [Any], let name = arr.first as? String else { return }
                let payload = arr.count > 1 ? arr[1] : nil
                onEvent(.event(name, payload.flatMap { try? JSONSerialization.data(withJSONObject: $0, options: .fragmentsAllowed) }))
            case 3:
                guard let id = p.ackId else { return }
                lock.lock(); let cb = acks.removeValue(forKey: id); lock.unlock()
                cb?((p.data as? [Any])?.first)
            case 4:
                onEvent(.connectError(SocketIOCodec.json(p.data ?? "connect error")))
            default: break
            }
        default: break
        }
    }

    private func send(_ text: String) {
        task.send(.string(text)) { [weak self] error in if let error { self?.finish(error.localizedDescription) } }
    }

    func emit(_ name: String, _ arg: Any? = nil) {
        send("4" + SocketIOCodec.event(name, arg.map { [$0] } ?? []))
    }

    func emitWithAck(_ name: String, _ arg: Any, onAck: @escaping (Any?) -> Void) {
        lock.lock()
        let id = nextAck
        nextAck += 1
        acks[id] = onAck
        lock.unlock()
        send("4" + SocketIOCodec.event(name, [arg], ackId: id))
    }

    private func finish(_ reason: String, cancelTask: Bool = true) {
        lock.lock()
        if finished { lock.unlock(); return }
        finished = true
        let pending = Array(acks.values)
        acks.removeAll()
        let byUser = closedByUser
        let timer = watchdog
        watchdog = nil
        lock.unlock()
        timer?.cancel()
        pending.forEach { $0(nil) }
        if cancelTask { task.cancel(with: .normalClosure, reason: nil) }
        if Self.debug { print("[lynkoria] disconnected: \(reason)") }
        onEvent(.disconnected(byUser ? "io client disconnect" : reason))
    }

    /// Ends the connection as a failure (reported as `.disconnected(reason)`, so the client reconnects).
    func abort(_ reason: String) { finish(reason) }

    func close() {
        lock.lock(); closedByUser = true; lock.unlock()
        // Socket.IO's namespace disconnect tells the server this client left on purpose, so its
        // presence ends after a short grace. A bare transport close looks like a network drop, and
        // the server keeps the user online through the reconnect window (about 45 seconds). The
        // client learns of the disconnect now; the task closes once "41" is written, or after a
        // second if the connection is already gone.
        let task = self.task
        let cancel: @Sendable (Error?) -> Void = { _ in task.cancel(with: .normalClosure, reason: nil) }
        task.send(.string("41"), completionHandler: cancel)
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { cancel(nil) }
        finish("io client disconnect", cancelTask: false)
    }
}
