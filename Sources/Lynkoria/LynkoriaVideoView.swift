import LiveKit
import SwiftUI

/// A participant's camera or screen share that follows the call: it switches when the track is
/// published, muted, switched or removed, and shows `placeholder` while there is no video.
/// The local front camera is mirrored. The SwiftUI counterpart of `LynkoriaCall.attach`.
public struct LynkoriaVideoView<Placeholder: View>: View {
    @ObservedObject private var call: LynkoriaCall
    private let identity: String
    private let source: Track.Source
    private let layoutMode: VideoView.LayoutMode
    private let placeholder: Placeholder

    public init(
        call: LynkoriaCall,
        identity: String,
        source: Track.Source = .camera,
        layoutMode: VideoView.LayoutMode = .fill,
        @ViewBuilder placeholder: () -> Placeholder
    ) {
        self.call = call
        self.identity = identity
        self.source = source
        self.layoutMode = layoutMode
        self.placeholder = placeholder()
    }

    public var body: some View {
        // Observing `call` re-evaluates this on every trackRevision change.
        if let track = call.videoTrack(for: identity, source: source) {
            SwiftUIVideoView(track, layoutMode: layoutMode, mirrorMode: .auto)
        } else {
            placeholder
        }
    }
}

public extension LynkoriaVideoView where Placeholder == Color {
    init(call: LynkoriaCall, identity: String, source: Track.Source = .camera, layoutMode: VideoView.LayoutMode = .fill) {
        self.init(call: call, identity: identity, source: source, layoutMode: layoutMode) { Color.black }
    }
}
