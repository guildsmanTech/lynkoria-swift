import Foundation
import Lynkoria

/// A call this device is in. `peer` is the other user of a one-to-one call; `viewer` is true when
/// watching someone else's livestream (the join token cannot publish).
struct ActiveCall {
    /// Lynkoria's call id (what pushes and CallKit name).
    let callId: String
    let key: String
    let title: String
    let workspace: String
    let peer: String?
    let call: LynkoriaCall
    var viewer = false
}

/// Hands the sign-in token to the client once, so the first connection skips a second request.
private actor PendingToken {
    private var value: TokenResult?
    init(_ value: TokenResult) { self.value = value }
    func take() -> TokenResult? {
        defer { value = nil }
        return value
    }
}

/// Everything one signed-in user has open: the Lynkoria client, presence of the other users, their
/// conversation list, incoming calls and the current call. Created at sign-in (and on a workspace
/// switch), closed at sign-out. Mirrors `Session.kt` in the Android sample.
@MainActor
final class Session: ObservableObject {
    let user: String
    let workspace: String
    let backend: DemoBackend
    let client: LynkoriaClient

    @Published private(set) var connection: ConnectionState = .idle
    @Published private(set) var presence: [String: Presence] = [:]
    @Published private(set) var conversations: [Conversation] = []
    @Published private(set) var incoming: CallSignal?
    @Published private(set) var call: ActiveCall?
    @Published private(set) var status = "available"
    /// One-line notices (call declined, errors), shown as a banner.
    @Published var notice: String?

    var peers: [String] { Demo.users.filter { $0 != user } }

    /// PushKit and CallKit in push-enabled builds; nil shows the in-app banner instead.
    private let push: PushController?
    private var tasks: [Task<Void, Never>] = []
    private var unbindLifecycle: (@MainActor () -> Void)?
    private var refreshing = false
    private var refreshAgain = false

    private init(user: String, workspace: String, backend: DemoBackend, client: LynkoriaClient, push: PushController?) {
        self.push = push
        self.user = user
        self.workspace = workspace
        self.backend = backend
        self.client = client
    }

    /// Checks the backend with a first token, then opens the client against the API it names.
    static func open(backendURL: URL, user: String, workspace: String, push: PushController? = nil) async throws -> Session {
        let backend = DemoBackend(baseURL: backendURL, user: user, workspace: workspace)
        let first = try await backend.messagingToken()
        let pending = PendingToken(first.token)
        let client = LynkoriaClient(baseURL: first.apiUrl ?? URL(string: "https://api.lynkoria.com")!) {
            if let token = await pending.take() { return token }
            return try await backend.messagingToken().token
        }
        let session = Session(user: user, workspace: workspace, backend: backend, client: client, push: push)
        session.start()
        return session
    }

    private func start() {
        // Subscribe before connecting so no state change or event is missed.
        let states = client.stateChanges()
        let presenceEvents = client.presenceEvents()
        let messages = client.messageEvents()
        let reads = client.readEvents()
        let signals = client.callSignals()
        tasks = [
            Task { for await state in states { connection = state; if state == .connected { await onConnected() } } },
            Task { for await p in presenceEvents { presence[p.userId] = p } },
            Task { for await e in messages where e.type == "message.created" { refresh() } },
            Task { for await r in reads where r.userId == user { refresh() } },
            Task { for await s in signals { onSignal(s) } },
        ]
        // Connected in the foreground, disconnected in the background (push takes over).
        unbindLifecycle = client.bindToAppLifecycle()
    }

    private func onConnected() async {
        // The client re-subscribes after every reconnect; this returns the current presence.
        if let current = try? await client.subscribePresence(peers) {
            for p in current { presence[p.userId] = p }
        }
        // `offline` is ambiguous (invisible, or not connected yet), so it keeps the default.
        if let own = try? await client.presence(of: user).status,
           let mapped = ["online": "available", "away": "away", "busy": "busy", "dnd": "dnd"][own] {
            status = mapped
        }
        refresh()
    }

    /// Reloads the conversation list, at most twice a second while messages stream in.
    func refresh() {
        guard !refreshing else { refreshAgain = true; return }
        refreshing = true
        Task {
            repeat {
                refreshAgain = false
                if let list = try? await client.conversations() { conversations = list.items }
                try? await Task.sleep(nanoseconds: 500_000_000)
            } while refreshAgain
            refreshing = false
        }
    }

    /// The conversation behind a slug, once the list has loaded (for unread badges).
    func conversation(forSlug slug: String) -> Conversation? {
        conversations.first { Demo.slug(for: $0.productConversationId, user: user) == slug }
    }

    func setStatus(_ value: String) {
        status = value
        Task {
            do { try await client.setStatus(value) } catch { notice = "Could not set status: \(error.localizedDescription)" }
        }
    }

    // MARK: Calls

    private func onSignal(_ signal: CallSignal) {
        guard let from = signal.fromUserId else { return }
        switch signal.type {
        case "invited":
            guard call == nil else { break }
            // With CallKit the system rings (the VoIP push may have arrived first; it is reported once).
            // A livestream invite is not a phone call: it stays an in-app banner.
            let live = signal.data["key"]?.stringValue.map(Demo.isLive) == true
            if let push, !live { push.ring(signal) } else { incoming = signal }
        case "declined": notice = "\(from) declined the call"
        case "ended":
            push?.cancelled(callId: signal.callId)
            if incoming?.callId == signal.callId {
                incoming = nil
                notice = "Missed call from \(from)"
            }
        default: break
        }
    }

    private func workspace(of signal: CallSignal) -> String { signal.data["workspace"]?.stringValue ?? workspace }

    /// Joins the call of a conversation; a direct message also rings the other user.
    func startCall(slug: String, video: Bool) {
        let peer = slug.hasPrefix("dm-") ? String(slug.dropFirst(3)) : nil
        let title = peer.map { "Call with \($0)" } ?? "\(Demo.title(for: slug)) call"
        join(key: Demo.callKey(slug: slug, user: user), title: title, workspace: workspace, peer: peer, video: video) { [backend] key in
            if let peer { try await backend.signal(key, type: "invited", to: [peer]) }
        }
    }

    /// Starts this user's livestream (`live-<user>`) and invites everyone else to watch.
    func goLive() {
        join(key: Demo.liveKey(host: user), title: "Your livestream", workspace: workspace, peer: nil, video: true) { [backend, peers] key in
            try await backend.signal(key, type: "invited", to: peers)
        }
    }

    func accept(video: Bool) {
        guard let signal = incoming else { return }
        incoming = nil
        guard let key = signal.data["key"]?.stringValue else { return }
        let from = signal.fromUserId
        let workspace = workspace(of: signal)
        // A livestream invite: watch without publishing and without an `accepted` signal.
        if Demo.isLive(key) {
            join(key: key, title: "\(from ?? "Someone")'s livestream", workspace: workspace, peer: nil, video: false, viewer: true) { _ in }
            return
        }
        join(key: key, title: "Call with \(from ?? "unknown")", workspace: workspace, peer: from, video: video) { [backend] key in
            if let from { try await backend.signal(key, type: "accepted", to: [from], workspace: workspace) }
        }
    }

    func decline() {
        guard let signal = incoming else { return }
        incoming = nil
        guard let key = signal.data["key"]?.stringValue, !Demo.isLive(key), let from = signal.fromUserId else { return }
        let workspace = workspace(of: signal)
        Task { [backend] in try? await backend.signal(key, type: "declined", to: [from], workspace: workspace) }
    }

    /// Answered on the system call screen (CallKit): join with the Lynkoria call id the push named.
    func answer(callId: String) async {
        guard call == nil else { return }
        incoming = nil
        do {
            let answered = try await backend.answer(callId: callId)
            let peer = answered.key.hasPrefix("dm-")
                ? answered.key.dropFirst(3).split(separator: ".").map(String.init).first { $0 != user }
                : nil
            let title = peer.map { "Call with \($0)" } ?? "\(Demo.title(for: answered.key)) call"
            // Audio only: the camera cannot start while the phone is locked; turn it on in the call.
            join(key: answered.key, title: title, workspace: answered.workspace, peer: peer, video: false, answered: answered.join) { [backend] key in
                if let peer { try await backend.signal(key, type: "accepted", to: [peer], workspace: answered.workspace) }
            }
        } catch {
            push?.cancelled(callId: callId)
            notice = "Could not answer the call: \(error.localizedDescription)"
        }
    }

    /// Declined on the system call screen.
    func decline(callId: String) async {
        if incoming?.callId == callId { incoming = nil }
        do { try await backend.decline(callId: callId) } catch { notice = "Could not decline: \(error.localizedDescription)" }
    }

    private func join(key: String, title: String, workspace: String, peer: String?, video: Bool, answered: JoinInfo? = nil, viewer: Bool = false, after: @escaping @Sendable (String) async throws -> Void) {
        guard call == nil else { return }
        Task {
            // Watching publishes nothing, so it needs no microphone or camera permission.
            let allowed = viewer ? true : await LynkoriaPermissions.requestForCall(video: video)
            guard allowed else {
                notice = "Allow the microphone\(video ? " and camera" : "") in Settings to call"
                if let answered { push?.cancelled(callId: answered.callId) }
                return
            }
            do {
                let info = if let answered { answered } else { try await backend.joinCall(key, workspace: workspace) }
                let session = try await LynkoriaCall.join(info.credentials)
                call = ActiveCall(callId: info.callId, key: key, title: title, workspace: workspace, peer: peer, call: session, viewer: viewer)
                // Ring (or accept) as soon as the room is joined: starting the microphone can take a
                // while (audio session activation), and the other side should not wait for it.
                try await after(key)
                if !viewer {
                    do { try await session.setMicrophoneEnabled(true) } catch { notice = "Microphone unavailable: \(error.localizedDescription)" }
                }
                if video, !viewer {
                    do { try await session.setCameraEnabled(true) } catch { notice = "Camera unavailable: \(error.localizedDescription)" }
                }
                // The call can also end from the other side or the network: forget it then.
                for await state in session.$state.values where state == .disconnected { break }
                push?.ended(callId: info.callId)
                if call?.call === session {
                    call = nil
                    notice = switch session.endReason {
                    case .removed: "You were removed from the call"
                    case .replaced: "You joined this call on another device"
                    case .connectionLost: "Call disconnected: connection lost"
                    default: "Call ended"
                    }
                }
            } catch {
                if let answered { push?.cancelled(callId: answered.callId) }
                notice = "Could not join the call: \(error.localizedDescription)"
            }
        }
    }

    func leave() {
        guard let active = call else { return }
        call = nil
        push?.ended(callId: active.callId)
        let hosting = active.key == Demo.liveKey(host: user)
        Task { [backend, peers] in
            await active.call.leave()
            // Ending your livestream takes the invite off everyone's screen.
            if hosting { try? await backend.signal(active.key, type: "ended", to: peers, workspace: active.workspace) }
            // Stops the other phone ringing if they had not answered yet.
            if let peer = active.peer { try? await backend.signal(active.key, type: "ended", to: [peer], workspace: active.workspace) }
        }
    }

    func close() {
        leave()
        unbindLifecycle?()
        tasks.forEach { $0.cancel() }
        Task { [client] in await client.close() } // ends the event streams too
    }
}
