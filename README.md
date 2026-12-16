# Lynkoria Swift SDK

[API reference](https://lynkoria.com/docs/sdk-reference/ios/) · [Release compatibility](https://lynkoria.com/docs/install/#match-the-guide-to-your-release) · [Speaker highlighting](https://lynkoria.com/docs/active-speakers/)

[Device audio preview](https://lynkoria.com/docs/native-media/#device-audio-preview) covers receiving shared audio. Native publishing is unavailable.

See [GIF messaging](https://lynkoria.com/docs/gif-messaging) for direct-client KLIPY setup, availability and the message format.

Native Swift SDK for Lynkoria on iOS and macOS: messaging, presence, typing, calls, livestreams, CallKit,
PushKit and screen share. Your app never holds a service key: it gets short-lived tokens from **your**
backend, which uses [`@lynkoria/server`](https://www.npmjs.com/package/@lynkoria/server).

**[Documentation](https://lynkoria.com/docs/)** · [iOS SDK guide](https://lynkoria.com/docs/ios-sdk/) ·
[Native media](https://lynkoria.com/docs/native-media/) · [Push and incoming calls](https://lynkoria.com/docs/push-notifications/)

**Before you start:** your backend needs a Lynkoria project and service key from the
[Lynkoria Console](https://console.lynkoria.com). [Getting started](https://lynkoria.com/docs/getting-started/)
walks through the setup; native apps send no browser origin, so no allowed origin is needed.

**Published package.** SwiftPM 0.1.0 is available from the
[public Lynkoria Swift repository](https://github.com/guildsmanTech/lynkoria-swift/tree/0.1.0).

> **Runtime status:** preview. The package and example build with Xcode 27.2 and were tested on the iOS 27.2
> simulator with browser, Android and React Native users (messages, presence, calls, video), and on an iPhone 15 Pro
> Max (iOS 27.2.1): camera, flip, mute, Bluetooth and in-app screen share. CallKit with a VoIP push is still to verify
> on a device: see
> [what has been verified](https://lynkoria.com/docs/ios-sdk/#what-has-been-verified).

## Targets

| Target         | Platforms         | Contents                                                                                        |
| -------------- | ----------------- | ----------------------------------------------------------------------------------------------- |
| `LynkoriaCore` | iOS, macOS, Linux | Foundation only: messaging, presence, typing, receipts, attachments, search, call signals, push |
| `Lynkoria`     | iOS, macOS        | LiveKit calls, `LynkoriaVideoView`, camera and audio routes, CallKit, PushKit, screen share     |

Requirements: iOS 15+, macOS 12+, Swift 6.0 tools (Xcode 16 or later). `Lynkoria` depends on LiveKit Swift 2.19.0 or later.
Tested with Xcode 27.2 and Swift 6.4.2 on iOS 27.2; the minimum stays iOS 15.

## Install

See the [Swift SDK releases](https://github.com/guildsmanTech/lynkoria-swift/releases) for version-specific APIs, compatibility and upgrades.

```swift
.package(url: "https://github.com/guildsmanTech/lynkoria-swift.git", from: "0.1.0")
// then depend on "Lynkoria" (media, CallKit, PushKit) or "LynkoriaCore" (messaging only)
```

## Quick start

```swift
let client = LynkoriaClient {
    TokenResult(token: try await backend.lynkoriaMessagingToken()) // never a service key
}
await client.connect()
_ = try await client.history(conversationId) // also starts gap tracking
for await event in client.messageEvents() { render(event) }
_ = try await client.send(conversationId, text: "Hello")

let call = try await LynkoriaCall.join(try await backend.joinCall(callId)) // JoinCredentials
try await call.setMicrophoneEnabled(true)
// SwiftUI: LynkoriaVideoView(call: call, identity: participantIdentity) { placeholder }
await call.leave()
await client.close() // at sign-out: disconnects and ends every event stream
```

Add `NSMicrophoneUsageDescription` and `NSCameraUsageDescription` to Info.plist, and the `audio` and `voip`
background modes for calls. CallKit and PushKit setup is in the [iOS SDK guide](https://lynkoria.com/docs/ios-sdk/).

## Example

[`Examples/LynkoriaExample`](Examples/LynkoriaExample) is a SwiftUI app with the features of the Android sample
(channels, DMs, groups, threads, reactions, pins, search, attachments, presence, calls with ringing). It runs on the
iOS simulator against the Next.js example and talks to the web, Android and React Native examples.

## Develop

- Linux or CI, core only: `LYNKORIA_CORE_ONLY=1 swift test`. With a local API (`LYNKORIA_IT_BASE_URL`,
  `LYNKORIA_IT_SERVICE_KEY`) the integration tests run too; on Linux add `LYNKORIA_IT_LINUX_WEBSOCKET=1` for the
  realtime test (Swift 6.4 images have WebSocket support, 6.1 does not). `scripts/native-integration.sh` at the
  repository root does all of this in Docker.
- macOS: `scripts/verify-macos.sh` runs every check that needs a Mac (package tests, iOS builds, example), on a
  named simulator (`LYNKORIA_SIMULATOR=<udid>`) when you give one.
- The example logs LiveKit's debug output when launched with `LIVEKIT_LOG=debug` (Debug builds only).

## License

[Apache-2.0](./LICENSE)

## Hosted encryption transport

The core client exposes `syncEncryption`, `appendEncrypted`, `revokeEncryptionDevice`, `encryptedUpload` and `encryptedDownload` for the hosted MLS endpoint. Use the same tenant and stable session device ID across token refreshes. Upload and download return short-lived object leases.

These methods transport opaque bytes. They do not generate key packages, verify identities, maintain an MLS state, encrypt files or decrypt history. Keep hosted conversations unavailable on native clients until a compatible secure native provider and interoperability tests are in place. Never send a plaintext fallback. See [messaging](../../docs/messaging.md).

### Attachment interoperability

`EncryptedMedia.seal` and `EncryptedMedia.open` implement the browser v1 whole-file format using the system AES-GCM provider (CryptoKit on Apple systems). Provide the exact UTF-8 room path, up to 20 MiB of data and, for opening, the authenticated plaintext byte count. Ciphertext includes the trailing 16-byte tag. Use standard base64 for the 32-byte key and 12-byte IV inside the protected payload. Never send key material to the storage or delivery API. These low-level helpers require a verified MLS provider to protect file metadata before they can be used for messaging.

## Account presence

Read `effectiveStatus` for display and `preferredStatus` for the signed-in account. Save a choice with `setStatus` and report device inactivity with `setIdle`. [Presence integration](https://lynkoria.com/docs/presence/).
