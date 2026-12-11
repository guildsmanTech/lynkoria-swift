import LiveKit
import Lynkoria
import SwiftUI

@main
struct LynkoriaExampleApp: App {
    /// Owns the model, created at launch so a VoIP push that starts the app finds CallKit ready.
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        #if DEBUG
        // Media diagnostics: run with LIVEKIT_LOG=debug (Xcode scheme environment, or
        // SIMCTL_CHILD_LIVEKIT_LOG=debug with simctl launch); read with Console or `log stream`.
        if ProcessInfo.processInfo.environment["LIVEKIT_LOG"] == "debug" { LiveKitSDK.setLogLevel(.debug) }
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView().environmentObject(appDelegate.model)
        }
    }
}

/// Who is signed in, remembered between launches like the Android sample.
@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var session: Session?
    @Published var backendURL: String
    @Published var user: String
    @Published var workspace: String

    /// PushKit and CallKit, in push-enabled builds.
    private(set) var push: PushController?
    private let defaults = UserDefaults.standard
    private var restoring: Task<Session?, Never>?

    init() {
        // Info.plist LynkoriaBackendURL comes from project.yml; localhost reaches the Mac from the simulator.
        let fallback = Bundle.main.object(forInfoDictionaryKey: "LynkoriaBackendURL") as? String ?? "http://localhost:3100"
        backendURL = defaults.string(forKey: "backendURL") ?? fallback
        user = defaults.string(forKey: "user") ?? "ada"
        workspace = defaults.string(forKey: "workspace") ?? "acme"
        if PushController.enabled { push = PushController(model: self) }
        // Signed in last time: open the session again (also when a push started the app).
        if defaults.bool(forKey: "signedIn") { Task { _ = await currentSession() } }
    }

    /// The open session, or the remembered user signed in again; nil if nobody was signed in.
    func currentSession() async -> Session? {
        if let session { return session }
        if let restoring { return await restoring.value }
        guard defaults.bool(forKey: "signedIn") else { return nil }
        let task = Task { () -> Session? in
            try? await signIn()
            return session
        }
        restoring = task
        defer { restoring = nil }
        return await task.value
    }

    func signIn() async throws {
        guard let url = URL(string: backendURL.trimmingCharacters(in: .whitespaces)), url.scheme != nil else {
            throw BackendError(message: "Enter the backend address, for example http://localhost:3100")
        }
        session?.close()
        session = try await Session.open(backendURL: url, user: user, workspace: workspace, push: push)
        push?.register()
        defaults.set(true, forKey: "signedIn")
        defaults.set(backendURL, forKey: "backendURL")
        defaults.set(user, forKey: "user")
        defaults.set(workspace, forKey: "workspace")
    }

    func switchWorkspace(_ id: String) async {
        guard id != workspace else { return }
        workspace = id
        do { try await signIn() } catch { session?.notice = error.localizedDescription }
    }

    func signOut() {
        defaults.set(false, forKey: "signedIn")
        guard let closing = session else { return }
        session = nil
        // Stop pushes to this device for the user before closing the client.
        Task {
            if push != nil { try? await closing.client.unregisterPush() }
            closing.close()
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if let session = model.session {
            SignedInView(session: session)
                .id(ObjectIdentifier(session)) // a workspace switch starts fresh screens
        } else {
            SignInView()
        }
    }
}

/// Home, the incoming-call banner, notices and the full-screen call.
struct SignedInView: View {
    @ObservedObject var session: Session

    var body: some View {
        HomeView()
            .environmentObject(session)
            .safeAreaInset(edge: .top) {
                VStack(spacing: 8) {
                    if let incoming = session.incoming { IncomingCallBanner(signal: incoming) }
                    if let notice = session.notice { NoticeBanner(text: notice) { session.notice = nil } }
                }
                .padding(.horizontal)
                .environmentObject(session)
            }
            .fullScreenCover(isPresented: Binding(get: { session.call != nil }, set: { if !$0 { session.leave() } })) {
                if let active = session.call { CallView(active: active, call: active.call).environmentObject(session) }
            }
    }
}

struct IncomingCallBanner: View {
    @EnvironmentObject private var session: Session
    let signal: CallSignal
    private var live: Bool { signal.data["key"]?.stringValue.map(Demo.isLive) == true }

    var body: some View {
        HStack {
            Avatar(userId: signal.fromUserId ?? "?", size: 40)
            VStack(alignment: .leading) {
                Text(signal.fromUserId ?? "Someone").font(.headline)
                Text(live ? "is live" : "is calling you…").font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            Button { session.decline() } label: { Image(systemName: live ? "xmark" : "phone.down.fill") }
                .buttonStyle(.borderedProminent).tint(.red).accessibilityLabel(live ? "Dismiss" : "Decline")
            if live {
                Button("Watch") { session.accept(video: false) }.buttonStyle(.borderedProminent).tint(.green)
            } else {
                Button { session.accept(video: false) } label: { Image(systemName: "phone.fill") }
                    .buttonStyle(.borderedProminent).tint(.green).accessibilityLabel("Answer with audio")
                Button { session.accept(video: true) } label: { Image(systemName: "video.fill") }
                    .buttonStyle(.borderedProminent).tint(.green).accessibilityLabel("Answer with video")
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .contain)
    }
}

struct NoticeBanner: View {
    let text: String
    let onDismiss: () -> Void

    var body: some View {
        HStack {
            Text(text).font(.subheadline)
            Spacer()
            Button(action: onDismiss) { Image(systemName: "xmark") }.accessibilityLabel("Dismiss")
        }
        .padding(12)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
        .task(id: text) {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            onDismiss()
        }
    }
}

/// Initial in a circle, with a presence dot for other users.
struct Avatar: View {
    @EnvironmentObject private var session: Session
    let userId: String
    var size: CGFloat = 36
    var showPresence = true

    var body: some View {
        Text(userId.prefix(1).uppercased())
            .font(.system(size: size * 0.45, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Circle().fill(Color(hue: Double(userId.unicodeScalars.reduce(0) { $0 + Int($1.value) } * 47 % 360) / 360, saturation: 0.45, brightness: 0.75)))
            .overlay(alignment: .bottomTrailing) {
                if showPresence, userId != session.user {
                    Circle().fill(color(session.presence[userId]?.status)).frame(width: size * 0.3, height: size * 0.3)
                        .overlay(Circle().stroke(Color(uiColor: .systemBackground), lineWidth: 2))
                        .accessibilityLabel(session.presence[userId]?.status ?? "offline")
                }
            }
    }

    private func color(_ status: String?) -> Color {
        switch status {
        case "online": .green
        case "away": .yellow
        case "busy", "dnd": .red
        default: .gray
        }
    }
}
