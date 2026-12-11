import AVFoundation
import Foundation
import LynkoriaCore
#if canImport(UIKit)
import UIKit
#endif

/// Microphone and camera permission for calls. Add NSMicrophoneUsageDescription (and
/// NSCameraUsageDescription for video) to Info.plist, or iOS terminates the app on request.
public enum LynkoriaPermissions {
    /// Asks for whatever is not granted yet. Returns true when everything the call needs is granted.
    public static func requestForCall(video: Bool) async -> Bool {
        var media: [AVMediaType] = [.audio]
        if video { media.append(.video) }
        for type in media {
            guard await request(type) else { return false }
        }
        return true
    }

    /// The media types still missing for a call, without prompting.
    public static func missingForCall(video: Bool) -> [AVMediaType] {
        ([.audio] + (video ? [AVMediaType.video] : [])).filter { AVCaptureDevice.authorizationStatus(for: $0) != .authorized }
    }

    private static func request(_ type: AVMediaType) async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: type) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: type)
        default: return false // denied or restricted: only Settings can change it
        }
    }
}

#if canImport(UIKit) && !os(watchOS)
public extension LynkoriaClient {
    /// Keeps the realtime connection open while the app is in the foreground and closes it in the
    /// background (push takes over). On return the client reconnects and replays missed messages.
    /// Call once at launch; call the returned function to remove the binding.
    @MainActor
    func bindToAppLifecycle() -> @MainActor () -> Void {
        let center = NotificationCenter.default
        let observers = [
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                Task { await self?.connect() }
            },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                Task { await self?.disconnect() }
            },
        ]
        if UIApplication.shared.applicationState != .background { Task { await self.connect() } }
        return { observers.forEach { center.removeObserver($0) } }
    }
}
#endif
