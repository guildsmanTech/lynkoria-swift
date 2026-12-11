# Lynkoria iOS example

A SwiftUI app on the `Lynkoria` Swift package. It uses the same demo backend, users, workspaces and conversations as the [web examples](../../../../examples/shared) and the [Android sample](../../../android/sample), so an iPhone user, an Android user and a browser user can chat and call each other.

- Sign in as `ada`, `bob`, `cleo` or `dev` in the Acme or Globex workspace (each workspace is a Lynkoria tenant)
- Channels, direct messages and private groups, with unread and mention badges
- Messages with threads, reactions, edits, deletes, pins, `@mentions`, typing indicators and "Seen by" receipts
- File attachments (presigned upload, signed download), message search, members and notification levels
- Platform-wide presence with a manual status
- One-to-one calls that ring the other user (incoming-call banner with accept and decline) and channel calls: camera, microphone, front/back camera switch, screen sharing (in-app), audio route and speaker selection, reconnection state, and background audio

> **Verified on the iOS 27.2 simulator** (Xcode 27.2, 2026-12-10) against the Next.js example, with browser, Android and React Native users: sign-in, presence, messages, unread badges, "Seen by", ringing, accept, decline, remote video, mute, and background and return with missed messages replayed. The simulator has no camera; real camera, CallKit, locked-phone audio and screen share need an iPhone.

The demo signs users in with a header (`x-demo-user`). Replace that with your own authentication: your backend authorizes the user and mints the Lynkoria tokens with its service key, which never ships in the app.

## Run it on the simulator

1. Start the local API and storage, and the Next.js example (`examples/nextjs`), as in its README. The example is the product backend this app talks to. The simulator shares the Mac's network, so `localhost` works.
2. Generate the Xcode project and open it:

   ```sh
   brew install xcodegen
   cd sdks/ios/Examples/LynkoriaExample
   xcodegen generate
   open LynkoriaExample.xcodeproj
   ```

3. Run the `LynkoriaExample` scheme on an iPhone simulator. The simulator has no camera (turning it on shows "No camera is available"); use a device for your own video. Remote video works.

Local media needs LiveKit running natively on the Mac (`brew install livekit`, then `livekit-server --config infra/local/livekit.yaml --bind 0.0.0.0 --node-ip 127.0.0.1`). LiveKit in Docker on macOS advertises addresses the simulator cannot use, so remote video stays black. The Mac also needs a working sound input for the microphone (System Settings › Sound › Input).

For LiveKit's debug logs, run the scheme with the environment variable `LIVEKIT_LOG=debug` (Debug builds only) and read them in Console.

On a device, set your team in the target's Signing settings and change the backend address on the sign-in screen to the Mac's LAN address (for example `http://192.168.1.20:3100`). The token response names the API (`apiUrl`), and LiveKit and storage must be reachable at the addresses the backend returns.

Open the web example as another user to call the iOS user or message them.

## Tests

```sh
LYNKORIA_CORE_ONLY=1 swift test                                             # directory and timeline
LYNKORIA_EXAMPLE_BACKEND=http://127.0.0.1:3100 LYNKORIA_CORE_ONLY=1 swift test  # plus the backend client
```

## Layout

| Path                         | What                                                                       |
| ---------------------------- | -------------------------------------------------------------------------- |
| `App/Support`                | Foundation-only, tested on any platform: `Demo`, `DemoBackend`, `Timeline` |
| `App/Session.swift`          | The signed-in user's client, presence, conversation list and calls         |
| `App/HomeView.swift`         | Sign-in, home list, new group                                              |
| `App/ConversationView.swift` | Conversation and thread screens, sheets for pins, search, members          |
| `App/CallView.swift`         | Call screen                                                                |
| `project.yml`                | XcodeGen spec (Info.plist keys, background modes, package dependency)      |
