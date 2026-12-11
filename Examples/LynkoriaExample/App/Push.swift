import Lynkoria
import UIKit

/// Incoming calls while the app is closed or in the background: PushKit wakes the app, CallKit
/// rings, and answering joins through the backend with the Lynkoria call id. Only in builds with
/// `LYNKORIA_PUSH=YES` (a paid Apple team with the Push Notifications capability; see the README).
/// Without it the example shows its own in-app banner for calls that arrive over the socket.
@MainActor
final class PushController: NSObject, LynkoriaCallKitDelegate {
    static let enabled = (Bundle.main.object(forInfoDictionaryKey: "LynkoriaPush") as? String) == "YES"
    /// Development builds are signed with the sandbox APNs environment.
    #if DEBUG
    static let apnsEnvironment = "sandbox"
    #else
    static let apnsEnvironment = "production"
    #endif

    let callKit: LynkoriaCallKit
    private weak var model: AppModel?
    private var voipToken: String?
    private var apnsToken: String?

    init(model: AppModel) {
        self.model = model
        let box = WeakController()
        // Created at launch, so PushKit can deliver a VoIP push that started the app.
        callKit = LynkoriaCallKit(appName: "Lynkoria") { token in box.value?.voipTokenChanged(token) }
        super.init()
        box.value = self
        callKit.delegate = self
        UIApplication.shared.registerForRemoteNotifications()
    }

    func voipTokenChanged(_ token: String) {
        voipToken = token
        register()
    }

    func apnsTokenChanged(_ token: String) {
        apnsToken = token
        register()
    }

    /// Registers this device's tokens for the signed-in user (again after a workspace switch).
    func register() {
        guard let session = model?.session else { return }
        let appId = Bundle.main.bundleIdentifier ?? ""
        let tokens = [("apns_voip", voipToken), ("apns", apnsToken)].compactMap { provider, token in token.map { (provider, $0) } }
        Task {
            for (provider, token) in tokens {
                do {
                    _ = try await session.client.registerPushToken(provider: provider, token: token, appId: appId, apnsEnvironment: Self.apnsEnvironment)
                } catch {
                    session.notice = "Push registration failed: \(error.localizedDescription)"
                }
            }
        }
    }

    // MARK: Calls the app learns about over the socket while it is open

    func ring(_ signal: CallSignal) {
        Task { await callKit.reportIncoming(callId: signal.callId, callerName: signal.fromUserId, hasVideo: true) }
    }

    func cancelled(callId: String) { callKit.reportEnded(callId: callId) }

    /// The call ended in the app or from the other side: take it off the system call UI.
    func ended(callId: String) {
        guard callKit.uuid(for: callId) != nil else { return }
        Task { try? await callKit.endCall(callId: callId) }
    }

    // MARK: LynkoriaCallKitDelegate

    func callKit(didAnswer callId: String, uuid: UUID) async {
        // A push may have started the app: sign the remembered user in first.
        guard let session = await model?.currentSession() else {
            callKit.reportEnded(callId: callId, reason: .failed)
            return
        }
        await session.answer(callId: callId)
    }

    func callKit(didEnd callId: String, uuid: UUID, declined: Bool) async {
        guard let session = await model?.currentSession() else { return }
        if declined {
            await session.decline(callId: callId)
        } else if session.call?.callId == callId {
            session.leave()
        }
    }

    func callKit(didSetMuted muted: Bool, callId: String) async {
        guard let active = model?.session?.call, active.callId == callId else { return }
        try? await active.call.setMicrophoneEnabled(!muted)
    }
}

@MainActor
private final class WeakController {
    weak var value: PushController?
}

/// Creates the app model at launch and forwards APNs callbacks to it.
final class AppDelegate: NSObject, UIApplicationDelegate {
    let model = AppModel()

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        model.push?.apnsTokenChanged(apnsTokenString(deviceToken))
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        model.session?.notice = "APNs registration failed: \(error.localizedDescription)"
    }

    /// Regular APNs pushes: a cancelled call stops CallKit ringing.
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        model.push?.callKit.handleRemoteNotification(userInfo) == true ? .newData : .noData
    }
}
