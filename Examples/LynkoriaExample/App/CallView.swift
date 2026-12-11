import LiveKit
import Lynkoria
import SwiftUI

/// The call screen: a tile per participant (camera or avatar), screen shares first, and controls
/// for the microphone, camera, camera switch, screen share and audio route. Mirrors `CallScreen.kt`.
struct CallView: View {
    @EnvironmentObject private var session: Session
    let active: ActiveCall
    /// Observed directly so tiles redraw on every participant and track change.
    @ObservedObject var call: LynkoriaCall
    @State private var busy = false

    private var local: LocalParticipant { call.room.localParticipant }

    private var sharing: [Participant] { call.participants.filter { $0.isScreenShareEnabled() } }

    var body: some View {
        VStack(spacing: 12) {
            header
            ScrollView {
                // Screen shares full width on top, then a camera tile per participant. Identify
                // participants by object, never by `\.self`: LiveKit's Participant hashes its mutable
                // state, so its hash changes on every mute or track change.
                ForEach(sharing, id: \.objectID) { p in tile(p, source: .screenShareVideo) }
                    .padding(.horizontal)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 8)], spacing: 8) {
                    ForEach(call.participants, id: \.objectID) { p in tile(p, source: .camera) }
                }
                .padding(.horizontal)
            }
            controls
        }
        .padding(.vertical)
        // Errors (no camera, permission denied, network) would otherwise sit behind the full-screen call.
        .overlay(alignment: .top) {
            if let notice = session.notice {
                NoticeBanner(text: notice) { session.notice = nil }.padding(.horizontal).foregroundStyle(.primary)
            }
        }
        .background(Color.black.ignoresSafeArea())
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
    }

    private var header: some View {
        VStack(spacing: 4) {
            Text(active.title).font(.headline)
            Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private var subtitle: String {
        switch call.state {
        case .connecting: "Connecting…"
        case .reconnecting: "Reconnecting…"
        case .disconnected: "Call ended"
        case .connected:
            if let peer = active.peer, call.participants.count < 2 { "Ringing \(peer)…" }
            else { "\(call.participants.count) in the call" }
        }
    }

    private func label(_ p: Participant, source: Track.Source) -> String {
        let name = parseIdentity(p.identity?.stringValue ?? "").userId
        let you = p is LocalParticipant ? " (you)" : ""
        return source == .screenShareVideo ? "\(name)\(you) · screen" : "\(name)\(you)"
    }

    private func tile(_ p: Participant, source: Track.Source) -> some View {
        let identity = p.identity?.stringValue ?? ""
        return LynkoriaVideoView(call: call, identity: identity, source: source, layoutMode: source == .camera ? .fill : .fit) {
            ZStack {
                Color(white: 0.15)
                Avatar(userId: parseIdentity(identity).userId, size: 64, showPresence: false)
            }
        }
        .aspectRatio(source == .camera ? 3 / 4 : 16 / 9, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(p.isSpeaking ? Color.green : .clear, lineWidth: 3))
        .overlay(alignment: .bottomLeading) {
            HStack(spacing: 4) {
                if source == .camera && !p.isMicrophoneEnabled() { Image(systemName: "mic.slash.fill").foregroundStyle(.red) }
                Text(label(p, source: source)).lineLimit(1)
            }
            .font(.caption)
            .padding(6)
            .background(.black.opacity(0.55), in: Capsule())
            .padding(6)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label(p, source: source) + (p.isMicrophoneEnabled() ? "" : ", muted"))
    }

    @ViewBuilder private var controls: some View {
        if active.viewer {
            // Watching a livestream: the join token cannot publish, so only listening controls.
            HStack(spacing: 14) {
                Text("Watching").foregroundStyle(.secondary).accessibilityIdentifier("watching")
                audioMenu
                leaveButton
            }
        } else {
            publishingControls
        }
    }

    private var leaveButton: some View {
        Button { session.leave() } label: {
            Image(systemName: "phone.down.fill").font(.title2).frame(width: 56, height: 56).background(Circle().fill(.red))
        }
        .accessibilityLabel("Leave")
    }

    private var publishingControls: some View {
        HStack(spacing: 14) {
            control(local.isMicrophoneEnabled() ? "mic.fill" : "mic.slash.fill", local.isMicrophoneEnabled() ? "Mute" : "Unmute", on: local.isMicrophoneEnabled()) {
                try await call.setMicrophoneEnabled(!local.isMicrophoneEnabled())
            }
            control(local.isCameraEnabled() ? "video.fill" : "video.slash.fill", local.isCameraEnabled() ? "Turn camera off" : "Turn camera on", on: local.isCameraEnabled()) {
                let enable = !local.isCameraEnabled()
                // An audio call never asked for the camera: ask now, the first time it is turned on.
                if enable, await !LynkoriaPermissions.requestForCall(video: true) {
                    throw LynkoriaError(code: ErrorCodes.forbidden, message: "Allow the camera in Settings")
                }
                try await call.setCameraEnabled(enable)
                if enable, !local.isCameraEnabled() {
                    throw LynkoriaError(code: ErrorCodes.unavailable, message: "No camera is available")
                }
            }
            if call.cameraPosition != nil {
                control("arrow.triangle.2.circlepath.camera", "Switch camera", on: true) { try await call.switchCamera() }
            }
            control("rectangle.on.rectangle", local.isScreenShareEnabled() ? "Stop sharing" : "Share screen", on: local.isScreenShareEnabled()) {
                try await call.setScreenShareEnabled(!local.isScreenShareEnabled())
            }
            audioMenu
            leaveButton
        }
    }

    private func control(_ icon: String, _ label: String, on: Bool, _ action: @escaping @MainActor () async throws -> Void) -> some View {
        Button {
            busy = true
            Task {
                do { try await action() } catch { session.notice = "\(label) failed: \(error.localizedDescription)" }
                busy = false
            }
        } label: {
            Image(systemName: icon).font(.title3).frame(width: 48, height: 48)
                .background(Circle().fill(on ? Color.white.opacity(0.2) : Color.white.opacity(0.08)))
        }
        .disabled(busy)
        .accessibilityLabel(label)
    }

    /// Bluetooth, wired headset or built-in microphone, and speaker or receiver output.
    private var audioMenu: some View {
        Menu {
            let current = call.currentAudioRoute?.id
            ForEach(call.audioRoutes()) { route in
                Button {
                    do { try call.selectAudioRoute(route) } catch { session.notice = error.localizedDescription }
                } label: {
                    if route.id == current { Label(route.name, systemImage: "checkmark") } else { Text(route.name) }
                }
            }
            Divider()
            Toggle("Speaker", isOn: Binding(get: { call.isSpeakerOutputPreferred }, set: { call.isSpeakerOutputPreferred = $0 }))
        } label: {
            Image(systemName: call.isSpeakerOutputPreferred ? "speaker.wave.2.fill" : "ear").font(.title3).frame(width: 48, height: 48)
                .background(Circle().fill(Color.white.opacity(0.08)))
        }
        .accessibilityLabel("Audio output")
    }
}

private extension Participant {
    /// Stable for the participant's lifetime, unlike `hashValue` (LiveKit hashes the mutable state).
    var objectID: ObjectIdentifier { ObjectIdentifier(self) }
}
