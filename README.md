# Agents

A native iPhone, iPad and Apple Watch client for a [Craft Agents](https://github.com/lukilabs/craft-agents-oss) server.
Chat with your agents, start sessions, share things into them from any app, and keep an eye on them from a widget.

> **Unofficial.** This is a personal project, not affiliated with or endorsed by Craft. It's shared as-is,
> with no support. Issues and PRs are welcome but may not get a response.

<p align="center">
  <img src="docs/screenshots/iphone-sessions.png" width="180" alt="Sessions">
  <img src="docs/screenshots/iphone-chat.png" width="180" alt="Chat">
  <img src="docs/screenshots/iphone-table.png" width="180" alt="Tables">
  <img src="docs/screenshots/iphone-dark-theme.png" width="180" alt="Dark theme">
</p>
<p align="center">
  <img src="docs/screenshots/iphone-settings.png" width="180" alt="Settings">
  <img src="docs/screenshots/iphone-themes.png" width="180" alt="Themes">
  <img src="docs/screenshots/duo-sessions.png" width="250" alt="Foldable (iPhone Duo)">
  <img src="docs/screenshots/watch.png" width="160" alt="Apple Watch">
</p>
<p align="center">
  <img src="docs/screenshots/ipad.png" width="560" alt="iPad: sidebar, sessions and chat side by side">
</p>

<sub>Screenshots use a demo server with sample conversations.</sub>

## Features
- Sessions list with projects, statuses, flags, search, and unread state
- Streaming chat with tool activity, attachments (photos, files, pasted images) and skill mentions
- Share extension: send text, links, images and files into a new or existing session
- Voice input (on-device speech recognition) and hover-to-write handwriting with Apple Pencil (on-device Vision)
- Home-screen widgets (Working / Recent / New replies / Flagged), App Shortcuts, Pages, in-app browser pane
- Apple Watch app that follows the phone's active server
- Multiple servers, QR or link pairing, themes

## Requirements
- Xcode 26 or later, iOS 18+ (the widget target needs iOS 26), watchOS 11+
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- An Apple developer account. A free account works, but free-signed apps expire after 7 days.
- **A Craft Agents server your phone can reach**: the desktop app's remote server or the headless server,
  reachable over your LAN, Tailscale, or a tunnel with a real certificate.

## Build
1. Clone this repo.
2. In `project.yml`, set `DEVELOPMENT_TEAM` to your team ID, and replace every `com.example` with your own
   reverse-DNS prefix (also in the `.entitlements` files and `AgentsWatch/Info.plist`).
3. `xcodegen generate`
4. Open `Agents.xcodeproj`, pick the **Agents** scheme and your device, and run.

## Connect to your server
In the app: **Add Server**, then any of:
- **Scan a QR code** or **paste a link** in this form:
  `craftagents://add?name=Home&url=wss%3A%2F%2Fhost%3A9100&token=<token>&ws=<workspaceId>&selfSigned=1`
  (`tools/qr.swift <link> <out.png>` turns a link into a QR code)
- **Paste the `remoteServer` entry** from a Craft Agents desktop workspace `config.json`
- **Type it in**: `wss://host:port`, the server token, and optionally the workspace ID

Turn on **Self-signed certificate** for servers addressed by IP with their own certificate.
The token is stored in the Keychain on your device and sent only to that server.

## Not included
- **Push notifications.** The app can register for APNs, but sending notifications needs your own sender
  with your own APNs key. Nothing in this repo sends them.
- **Home-server extras.** `Home` in `Agents/Core/Profiles.swift` is empty, so these are off: a dictation relay,
  AI handwriting, fast history, session triage, server updates, and an "Executive Assistant" widget.
  They depend on a separate companion dashboard that isn't part of Craft Agents or this repo.
  With `Home` empty, the app never contacts anything except the servers you add.

## License
MIT. See [LICENSE](LICENSE). Craft Agents itself is Apache 2.0.
