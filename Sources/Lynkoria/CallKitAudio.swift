import LiveKit

/**
 CallKit owns audio session activation for calls it reports. If LiveKit starts its audio engine
 before CallKit activates the session (for example when a call is answered from the lock screen),
 the call connects with no audio. The engine therefore stays unavailable from the answer action
 until `provider(_:didActivate:)`.

 Kept outside the iOS-only CallKit file so every platform build type-checks the LiveKit calls.
 */
enum CallKitAudio {
    /// Before joining a call answered through CallKit.
    static func holdUntilActivated() {
        try? AudioManager.shared.setEngineAvailability(.none)
    }

    /// From `provider(_:didActivate:)`: the session is active, LiveKit may start the engine.
    static func activated() {
        try? AudioManager.shared.setEngineAvailability(.default)
    }

    /// From `provider(_:didDeactivate:)` and resets: allow the engine again for later calls.
    static func released() {
        try? AudioManager.shared.setEngineAvailability(.default)
    }
}
