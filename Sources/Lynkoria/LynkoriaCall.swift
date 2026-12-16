import AVFoundation
import Combine
import Foundation
import LiveKit
@_exported import LynkoriaCore

/// Same states as `CallConnectionState` in `@lynkoria/client`.
public enum CallState: Sendable { case connecting, connected, reconnecting, disconnected }

/// Which camera a call publishes.
public enum CameraPosition: Sendable { case front, back }

/// Why this device left the call, as `CallEndReason` in `@lynkoria/client`. `left`: `leave()` was
/// called. `removed`: the product removed the participant. `ended`: the call ended for everyone.
/// `replaced`: the same identity joined elsewhere. `connectionLost`: network or server failure
/// after reconnect attempts.
public enum CallEndReason: String, Sendable {
    case left, removed, ended, replaced
    case connectionLost = "connection_lost"

    /// LiveKit reports the server's disconnect reason as the error type; none means we left.
    nonisolated static func of(_ error: LiveKitError?) -> CallEndReason {
        guard let error else { return .left }
        return switch error.type {
        case .cancelled: .left
        case .duplicateIdentity: .replaced
        case .participantRemoved: .removed
        case .roomDeleted: .ended
        default: .connectionLost
        }
    }
}

/// Ephemeral room data from another participant (`participantIdentity` nil when the server sent
/// it). Calls deliver it only when the product backend's join token allowed data publishing.
public struct CallData: Sendable {
    public let data: Data
    public let participantIdentity: String?
    public let topic: String?
}

/// An audio input the user can pick: the built-in microphone, a wired headset or a Bluetooth
/// headset. On iOS, audio output follows a headset or Bluetooth input; with neither, output is
/// the speaker or the receiver (`isSpeakerOutputPreferred`).
public struct AudioRoute: Sendable, Hashable, Identifiable {
    public let id: String
    public let name: String
    /// The `AVAudioSession.Port` raw value, for example `MicrophoneBuiltIn` or `BluetoothHFP`.
    public let kind: String
}

/// A native call, group call or livestream on LiveKit. Your backend authorizes the user and returns
/// `JoinCredentials` from `POST /v1/calls/{id}/join-token`; roles (viewers cannot publish) are
/// enforced by the token, never by the client.
@MainActor
public final class LynkoriaCall: NSObject, ObservableObject {
    /// The LiveKit room, for anything this class does not wrap.
    public let room: Room
    @Published public private(set) var state: CallState = .connecting
    @Published public private(set) var participants: [Participant] = []
    /// Changes whenever a track is published, subscribed, muted, switched or removed, or the active
    /// speakers change. `participants` keeps the same objects through those changes, so observe this
    /// too to redraw mute, camera and speaking indicators (SwiftUI views observing the call do).
    @Published public private(set) var trackRevision = 0
    /// Why this device left the call; nil until `state` is `.disconnected`.
    @Published public private(set) var endReason: CallEndReason?
    /// Ephemeral data other participants sent with `sendData` (or LiveKit `publish(data:)`).
    public let dataReceived = PassthroughSubject<CallData, Never>()

    private init(room: Room) {
        self.room = room
        super.init()
        room.add(delegate: self)
    }

    /// Connects with credentials from your backend. Request microphone/camera permission first
    /// (`LynkoriaPermissions.requestForCall`; Info.plist NSMicrophoneUsageDescription and
    /// NSCameraUsageDescription).
    public static func join(_ credentials: JoinCredentials, roomOptions: RoomOptions = RoomOptions(adaptiveStream: true, dynacast: true)) async throws -> LynkoriaCall {
        let call = LynkoriaCall(room: Room(roomOptions: roomOptions))
        do {
            try await call.room.connect(url: credentials.url, token: credentials.token)
        } catch {
            await call.room.disconnect()
            throw LynkoriaError(code: ErrorCodes.unavailable, message: "Could not join the call: \(error.localizedDescription)")
        }
        call.state = .connected
        call.refresh()
        #if os(iOS)
        call.observeAudioRoutes()
        #endif
        return call
    }

    fileprivate func refresh() {
        participants = [room.localParticipant] + Array(room.remoteParticipants.values)
    }

    fileprivate func tracksChanged() {
        refresh()
        trackRevision &+= 1
    }

    // MARK: Microphone, camera, screen

    public func setMicrophoneEnabled(_ enabled: Bool) async throws {
        try await room.localParticipant.setMicrophone(enabled: enabled)
        tracksChanged()
    }

    public func setCameraEnabled(_ enabled: Bool) async throws {
        try await room.localParticipant.setCamera(enabled: enabled)
        tracksChanged()
    }

    /// ScreenCaptureKit on supported iOS 27 devices, ReplayKit otherwise. See docs/ios-sdk.md.
    public func setScreenShareEnabled(_ enabled: Bool) async throws {
        try await room.localParticipant.setScreenShare(enabled: enabled)
        tracksChanged()
    }

    private var cameraCapturer: CameraCapturer? {
        guard let publication = room.localParticipant.firstCameraPublication, !publication.isMuted else { return nil }
        return (publication.track as? LocalVideoTrack)?.capturer as? CameraCapturer
    }

    /// The camera currently in use, or nil while the camera is off.
    public var cameraPosition: CameraPosition? {
        cameraCapturer.map { $0.position == .back ? .back : .front }
    }

    /// Switches the published camera between front and back (or to `position`). Does nothing while
    /// the camera is off.
    public func switchCamera(to position: CameraPosition? = nil) async throws {
        guard let capturer = cameraCapturer else { return }
        let next: AVCaptureDevice.Position = switch position {
        case .front: .front
        case .back: .back
        case nil: capturer.position == .back ? .front : .back
        }
        _ = try await capturer.set(cameraPosition: next)
        tracksChanged()
    }

    // MARK: Room data

    /// Sends ephemeral data to everyone in the call, or to `destinationIdentities`. Reliable data is
    /// ordered and retransmitted; unreliable data is dropped under loss (for cursors, levels). Needs
    /// a join token that allows data publishing; it is not stored or delivered to later joiners.
    public func sendData(_ data: Data, reliable: Bool = true, topic: String? = nil, destinationIdentities: [String] = []) async throws {
        do {
            try await room.localParticipant.publish(data: data, options: DataPublishOptions(
                destinationIdentities: destinationIdentities.map { Participant.Identity(from: $0) },
                topic: topic,
                reliable: reliable
            ))
        } catch {
            throw LynkoriaError(code: ErrorCodes.forbidden, message: "Could not send call data: \(error.localizedDescription)")
        }
    }

    // MARK: Device audio

    /// LiveKit Swift 2.19 routes app audio through the shared microphone mixer.
    public var canShareDeviceAudio: Bool { false }

    /// Observe trackRevision for mute, subscription and publication changes.
    public func deviceAudio(for identity: String) -> RemoteTrackPublication? {
        participant(identity)?.trackPublications.values.first { $0.source == .screenShareAudio } as? RemoteTrackPublication
    }

    public func setDeviceAudioSubscribed(_ subscribed: Bool, for identity: String) async throws {
        try await deviceAudio(for: identity)?.set(subscribed: subscribed)
    }

    /// Applies to the current subscription. One is unity gain.
    public func setDeviceAudioVolume(_ volume: Double, for identity: String) throws {
        guard (0.0...1.0).contains(volume) else {
            throw LynkoriaError(code: ErrorCodes.badRequest, message: "Volume must be between 0 and 1")
        }
        (deviceAudio(for: identity)?.track as? RemoteAudioTrack)?.volume = volume
    }

    // MARK: Video

    /// The participant with this identity (local or remote), if they are in the call.
    public func participant(_ identity: String) -> Participant? {
        if room.localParticipant.identity?.stringValue == identity { return room.localParticipant }
        return room.remoteParticipants.values.first { $0.identity?.stringValue == identity }
    }

    /// The video to show for a participant's camera (`.camera`) or screen share
    /// (`.screenShareVideo`), or nil while there is none (off, muted or not subscribed yet).
    public func videoTrack(for identity: String, source: Track.Source = .camera) -> VideoTrack? {
        guard let p = participant(identity) else { return nil }
        let publication = source == .screenShareVideo ? p.firstScreenSharePublication : p.firstCameraPublication
        guard let publication, !publication.isMuted else { return nil }
        return publication.track as? VideoTrack
    }

    /// Shows a participant's camera or screen share in a LiveKit `VideoView` (UIKit/AppKit) and keeps
    /// it current as the track is published, muted, switched or removed. The local front camera is
    /// mirrored (`mirrorMode = .auto`). Returns a function that detaches the view. In SwiftUI use
    /// `LynkoriaVideoView` instead.
    public func attach(_ view: VideoView, identity: String, source: Track.Source = .camera) -> @MainActor () -> Void {
        view.mirrorMode = .auto
        view.track = videoTrack(for: identity, source: source)
        // @Published publishes before the value is stored; read the call on the next main-actor turn.
        let subscription = $trackRevision.sink { [weak self, weak view] _ in
            guard let self, let view else { return }
            Task { @MainActor in view.track = self.videoTrack(for: identity, source: source) }
        }
        return { [weak view] in
            subscription.cancel()
            view?.track = nil
        }
    }

    // MARK: Audio

    #if os(iOS)
    // Audio state is cached here and refreshed off the main actor: AVAudioSession and LiveKit's
    // AudioManager can block for as long as the audio daemon takes to activate the session (seconds
    // with some Bluetooth devices), and SwiftUI reads these from `body` on the main thread.

    private var cachedRoutes: [AudioRoute] = []
    private var cachedCurrentRoute: AudioRoute?
    private var speakerPreferred = true // LiveKit's default
    private var routeObserver: NSObjectProtocol?

    /// Audio inputs available now (built-in microphone, wired or Bluetooth headset). Updated when the
    /// audio route changes; never blocks.
    public func audioRoutes() -> [AudioRoute] { cachedRoutes }

    /// The input in use, or nil before the audio session starts. Never blocks.
    public var currentAudioRoute: AudioRoute? { cachedCurrentRoute }

    /// Uses this input (and, for a headset or Bluetooth device, its output). For a system picker,
    /// show `AVRoutePickerView`.
    public func selectAudioRoute(_ route: AudioRoute) throws {
        guard cachedRoutes.contains(where: { $0.id == route.id }) else {
            throw LynkoriaError(code: ErrorCodes.notFound, message: "\(route.name) is no longer available")
        }
        cachedCurrentRoute = route
        trackRevision &+= 1
        let id = route.id
        Task.detached { [weak self] in
            let session = AVAudioSession.sharedInstance()
            if let port = session.availableInputs?.first(where: { $0.uid == id }) { try? session.setPreferredInput(port) }
            await self?.refreshAudioRoutes()
        }
    }

    /// Speaker (true, the default) or receiver (false) when no headset or Bluetooth device is in use.
    /// Reads never block; the change is applied to the audio session in the background.
    public var isSpeakerOutputPreferred: Bool {
        get { speakerPreferred }
        set {
            speakerPreferred = newValue
            trackRevision &+= 1
            Task.detached { AudioManager.shared.isSpeakerOutputPreferred = newValue }
        }
    }

    private func observeAudioRoutes() {
        routeObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] _ in
            Task { await self?.refreshAudioRoutes() }
        }
        Task { await refreshAudioRoutes() }
    }

    private func refreshAudioRoutes() async {
        let (routes, current) = await Task.detached { () -> ([AudioRoute], AudioRoute?) in
            let session = AVAudioSession.sharedInstance()
            return ((session.availableInputs ?? []).map(Self.route), session.currentRoute.inputs.first.map(Self.route))
        }.value
        guard routes != cachedRoutes || current != cachedCurrentRoute else { return }
        cachedRoutes = routes
        cachedCurrentRoute = current
        trackRevision &+= 1
    }

    private nonisolated static func route(_ port: AVAudioSessionPortDescription) -> AudioRoute {
        AudioRoute(id: port.uid, name: port.portName, kind: port.portType.rawValue)
    }
    #endif

    /// Leaves the room. The call cannot be reused; join again for a new one.
    public func leave() async {
        #if os(iOS)
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeObserver = nil
        #endif
        if endReason == nil { endReason = .left }
        await room.disconnect()
        state = .disconnected
    }
}

extension LynkoriaCall: RoomDelegate {
    nonisolated public func room(_ room: Room, didUpdateConnectionState connectionState: LiveKit.ConnectionState, from oldConnectionState: LiveKit.ConnectionState) {
        let mapped: CallState = switch connectionState {
        case .connected: .connected
        case .reconnecting: .reconnecting
        case .connecting: .connecting
        default: .disconnected
        }
        // The reason is known when the state changes (LiveKit stores it first); set it in the same
        // update so observers of `state` never read a nil reason after a disconnect.
        let reason = mapped == .disconnected ? CallEndReason.of(room.disconnectError) : nil
        Task { @MainActor in
            if let reason, self.endReason == nil { self.endReason = reason }
            self.state = mapped
        }
    }

    nonisolated public func room(_ room: Room, didDisconnectWithError error: LiveKitError?) {
        let reason = CallEndReason.of(error)
        Task { @MainActor in if self.endReason == nil { self.endReason = reason } }
    }

    nonisolated public func room(_ room: Room, participant: RemoteParticipant?, didReceiveData data: Data, forTopic topic: String, encryptionType: EncryptionType) {
        let received = CallData(data: data, participantIdentity: participant?.identity?.stringValue, topic: topic.isEmpty ? nil : topic)
        Task { @MainActor in self.dataReceived.send(received) }
    }

    nonisolated public func room(_ room: Room, participant: Participant, didUpdateConnectionQuality quality: ConnectionQuality) {
        Task { @MainActor in self.tracksChanged() }
    }

    nonisolated public func room(_ room: Room, participantDidConnect participant: RemoteParticipant) {
        Task { @MainActor in self.tracksChanged() }
    }

    nonisolated public func room(_ room: Room, participantDidDisconnect participant: RemoteParticipant) {
        Task { @MainActor in self.tracksChanged() }
    }

    nonisolated public func room(_ room: Room, participant: LocalParticipant, didPublishTrack publication: LocalTrackPublication) {
        Task { @MainActor in self.tracksChanged() }
    }

    nonisolated public func room(_ room: Room, participant: LocalParticipant, didUnpublishTrack publication: LocalTrackPublication) {
        Task { @MainActor in self.tracksChanged() }
    }

    nonisolated public func room(_ room: Room, participant: RemoteParticipant, didPublishTrack publication: RemoteTrackPublication) {
        Task { @MainActor in self.tracksChanged() }
    }

    nonisolated public func room(_ room: Room, participant: RemoteParticipant, didUnpublishTrack publication: RemoteTrackPublication) {
        Task { @MainActor in self.tracksChanged() }
    }

    nonisolated public func room(_ room: Room, participant: RemoteParticipant, didSubscribeTrack publication: RemoteTrackPublication) {
        Task { @MainActor in self.tracksChanged() }
    }

    nonisolated public func room(_ room: Room, participant: RemoteParticipant, didUnsubscribeTrack publication: RemoteTrackPublication) {
        Task { @MainActor in self.tracksChanged() }
    }

    nonisolated public func room(_ room: Room, participant: Participant, trackPublication: TrackPublication, didUpdateIsMuted isMuted: Bool) {
        Task { @MainActor in self.tracksChanged() }
    }

    nonisolated public func room(_ room: Room, didUpdateSpeakingParticipants participants: [Participant]) {
        Task { @MainActor in self.tracksChanged() }
    }
}
