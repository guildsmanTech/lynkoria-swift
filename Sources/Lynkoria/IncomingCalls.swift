#if os(iOS)
import AVFoundation
import CallKit
import Foundation
import PushKit
import LynkoriaCore

/// Delegate for the app's call flow: join on answer, tell your backend on decline/end.
/// Called on the main actor; CallKit's action completes when each method returns.
@MainActor
public protocol LynkoriaCallKitDelegate: AnyObject {
    func callKit(didAnswer callId: String, uuid: UUID) async
    /// `declined` is true for an incoming call ended before it was answered.
    func callKit(didEnd callId: String, uuid: UUID, declined: Bool) async
    /// The user toggled mute in the system call UI: apply it with `LynkoriaCall.setMicrophoneEnabled(!muted)`.
    func callKit(didSetMuted muted: Bool, callId: String) async
}

public extension LynkoriaCallKitDelegate {
    func callKit(didSetMuted muted: Bool, callId: String) async {}
}

/**
 Incoming calls through PushKit + CallKit.

 Apple requires every VoIP push to be reported to CallKit immediately, so Lynkoria sends VoIP pushes
 only for `call_incoming`; cancellations arrive as regular APNs pushes (forward them to
 `handleRemoteNotification`). Register the PushKit token with `provider: "apns_voip"` and the
 regular token with `provider: "apns"`.
 */
@MainActor
public final class LynkoriaCallKit: NSObject {
    public weak var delegate: LynkoriaCallKitDelegate?
    private let provider: CXProvider
    private let controller = CXCallController()
    private let registry = PKPushRegistry(queue: .main)
    private var calls: [UUID: String] = [:]
    /// Calls that were answered here or started here: ending them is a hang-up, not a decline.
    private var connected = Set<UUID>()
    private let onVoipToken: @MainActor (String) -> Void

    /// - Parameter onVoipToken: called with the hex PushKit token; register it with `registerPushToken(provider: "apns_voip", …)`.
    public init(appName: String, iconTemplate: Data? = nil, onVoipToken: @escaping @MainActor (String) -> Void) {
        let config = CXProviderConfiguration()
        config.supportsVideo = true
        config.maximumCallsPerCallGroup = 1
        config.supportedHandleTypes = [.generic]
        config.iconTemplateImageData = iconTemplate
        provider = CXProvider(configuration: config)
        self.onVoipToken = onVoipToken
        super.init()
        _ = appName // the app's display name comes from the bundle (CFBundleDisplayName)
        // Main-queue delivery keeps CallKit and PushKit callbacks in order with the main-actor state.
        provider.setDelegate(self, queue: .main)
        registry.delegate = self
        registry.desiredPushTypes = [.voIP]
    }

    public func uuid(for callId: String) -> UUID? { calls.first { $0.value == callId }?.key }

    /// Reports an incoming call to CallKit (also used for in-app `call:invited` socket signals).
    public func reportIncoming(callId: String, callerName: String?, hasVideo: Bool) async {
        await withCheckedContinuation { continuation in
            reportIncomingNow(callId: callId, callerName: callerName, hasVideo: hasVideo) { continuation.resume() }
        }
    }

    /// Reports synchronously (PushKit requires the report before its callback returns) and calls
    /// `done` once CallKit has accepted or rejected the call.
    private func reportIncomingNow(callId: String, callerName: String?, hasVideo: Bool, done: @escaping @MainActor () -> Void) {
        guard uuid(for: callId) == nil else { return done() }
        let uuid = UUID()
        calls[uuid] = callId
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: callerName ?? "Incoming call")
        update.localizedCallerName = callerName
        update.hasVideo = hasVideo
        provider.reportNewIncomingCall(with: uuid, update: update) { error in
            // CallKit calls back on the provider's delegate queue (main).
            MainActor.assumeIsolated {
                // Do not-disturb, blocked caller or the call limit: forget the call.
                if error != nil { self.calls[uuid] = nil }
                done()
            }
        }
    }

    /// Ends ringing for a cancelled call (caller hung up or another device answered).
    public func reportEnded(callId: String, reason: CXCallEndedReason = .remoteEnded) {
        guard let uuid = uuid(for: callId) else { return }
        provider.reportCall(with: uuid, endedAt: Date(), reason: reason)
        calls[uuid] = nil
        connected.remove(uuid)
    }

    /// Forward regular APNs pushes here (`application(_:didReceiveRemoteNotification:)`). Returns true if handled.
    @discardableResult
    public func handleRemoteNotification(_ userInfo: [AnyHashable: Any]) -> Bool {
        if case .callCancelled(let callId) = LynkoriaPush.parse(userInfo: userInfo) {
            reportEnded(callId: callId, reason: .remoteEnded)
            return true
        }
        return false
    }

    /// Reports a call the user started in your UI, so iOS treats it as a call: lock screen, Recents,
    /// background audio and interruptions. Call `reportOutgoingConnected` once the callee joins.
    public func startOutgoing(callId: String, calleeName: String, hasVideo: Bool) async throws {
        guard uuid(for: callId) == nil else { return }
        let uuid = UUID()
        calls[uuid] = callId
        connected.insert(uuid)
        let action = CXStartCallAction(call: uuid, handle: CXHandle(type: .generic, value: calleeName))
        action.isVideo = hasVideo
        do { try await controller.request(CXTransaction(action: action)) } catch {
            calls[uuid] = nil
            connected.remove(uuid)
            throw error
        }
    }

    /// The callee answered (a `call:accepted` signal): iOS starts the call timer.
    public func reportOutgoingConnected(callId: String) {
        guard let uuid = uuid(for: callId) else { return }
        provider.reportOutgoingCall(with: uuid, connectedAt: Date())
    }

    /// Ends a call the user hung up in your UI.
    public func endCall(callId: String) async throws {
        guard let uuid = uuid(for: callId) else { return }
        try await controller.request(CXTransaction(action: CXEndCallAction(call: uuid)))
    }
}

extension LynkoriaCallKit: PKPushRegistryDelegate {
    nonisolated public func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {
        let token = apnsTokenString(pushCredentials.token)
        Task { @MainActor in self.onVoipToken(token) }
    }

    nonisolated public func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload, for type: PKPushType, completion: @escaping () -> Void) {
        // iOS terminates an app that does not report a VoIP push to CallKit before this returns, so
        // report synchronously. The registry delivers on the main queue (`PKPushRegistry(queue: .main)`).
        let parsed = LynkoriaPush.parse(userInfo: payload.dictionaryPayload)
        let completion = Unchecked(completion)
        MainActor.assumeIsolated {
            if case .incomingCall(let callId, let callType, _, let callerName, _) = parsed {
                self.reportIncomingNow(callId: callId, callerName: callerName, hasVideo: callType != "audio") { completion.value() }
            } else {
                // Not a Lynkoria call: still satisfy the CallKit requirement, then end immediately.
                let uuid = UUID()
                let update = CXCallUpdate()
                update.remoteHandle = CXHandle(type: .generic, value: "Call")
                self.provider.reportNewIncomingCall(with: uuid, update: update) { _ in
                    MainActor.assumeIsolated {
                        self.provider.reportCall(with: uuid, endedAt: Date(), reason: .failed)
                        completion.value()
                    }
                }
            }
        }
    }
}

// The provider delivers on the main queue (`setDelegate(self, queue: .main)`), so state changes run
// synchronously and in order; only the app delegate's async work is deferred to a task.
extension LynkoriaCallKit: CXProviderDelegate {
    nonisolated public func providerDidReset(_ provider: CXProvider) {
        CallKitAudio.released()
        MainActor.assumeIsolated {
            self.calls.removeAll()
            self.connected.removeAll()
        }
    }

    nonisolated public func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        let action = Unchecked(action)
        MainActor.assumeIsolated {
            let uuid = action.value.callUUID
            guard let callId = self.calls[uuid] else { return action.value.fail() }
            // The delegate joins the room; audio waits for CallKit's session activation.
            CallKitAudio.holdUntilActivated()
            self.connected.insert(uuid)
            Task {
                await self.delegate?.callKit(didAnswer: callId, uuid: uuid)
                action.value.fulfill()
            }
        }
    }

    nonisolated public func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        let action = Unchecked(action)
        MainActor.assumeIsolated {
            let uuid = action.value.callUUID
            let wasConnected = self.connected.remove(uuid) != nil
            guard let callId = self.calls.removeValue(forKey: uuid) else { return action.value.fulfill() }
            Task {
                await self.delegate?.callKit(didEnd: callId, uuid: uuid, declined: !wasConnected)
                action.value.fulfill()
            }
        }
    }

    nonisolated public func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        provider.reportOutgoingCall(with: action.callUUID, startedConnectingAt: Date())
        action.fulfill()
    }

    nonisolated public func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        let action = Unchecked(action)
        MainActor.assumeIsolated {
            guard let callId = self.calls[action.value.callUUID] else { return action.value.fulfill() }
            let muted = action.value.isMuted
            Task {
                await self.delegate?.callKit(didSetMuted: muted, callId: callId)
                action.value.fulfill()
            }
        }
    }

    nonisolated public func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        CallKitAudio.activated()
    }

    nonisolated public func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        CallKitAudio.released()
    }
}

/// CallKit actions and PushKit completions may be completed from any thread, but are not marked
/// Sendable. This carries them into the main-actor task that completes them.
private struct Unchecked<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
#endif
