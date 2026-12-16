# Lynkoria Swift SDK changelog

## 0.1.0

### Release Overview

The first Swift Package Manager release provides messaging, presence and native calling for Lynkoria integrations.

### Messaging and presence

- Use `LynkoriaClient` to connect with short-lived tokens from your backend, send and receive messages, browse history, and work with channels, direct messages and groups.
- Build richer conversations with replies, reactions, pins, attachments, search, typing indicators and read receipts. Use the outbox to queue outgoing messages and conversation updates to refresh local views.
- Subscribe to account presence and call signals, and parse Lynkoria push payloads to route users to the relevant conversation or call.

### Calls and media

- Use `LynkoriaCall` to join audio and video rooms or livestreams, control the microphone and camera, and attach participant video to SwiftUI. iOS apps can share their screen during a call.
- Handle disconnects using typed end reasons and show connection quality in participant views. Live rooms can exchange data when the join token grants that permission.
- Integrate incoming calls with CallKit and PushKit. The SwiftUI example demonstrates messaging and calls with ringing.

### Known Issues and Limitations

- Linux builds support the Foundation-based `LynkoriaCore` target with `LYNKORIA_CORE_ONLY=1`. The full LiveKit media target requires an Apple platform. CallKit and PushKit integration for incoming calls is iOS-specific.
- The tagged SDK records simulator coverage and iPhone media checks. Physical-device delivery of a VoIP push into CallKit was still awaiting verification for this release.
