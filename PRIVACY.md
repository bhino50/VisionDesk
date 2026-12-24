# Privacy and security

## Data used during a session

The Mac companion captures the attached displays or optional extra desktops selected by the app's sharing flow. Live screen pixels, display names and geometry, pointer positions, and requested keyboard input are exchanged with the paired headset. Every shared display may show sensitive information present on that display, including other applications and notifications. Start sharing only the desktop content you intend the paired headset to see.

VisionDesk implements no cloud account, analytics uploader, advertising SDK, relay service, or automatic screen archive. The app does not read a credential store to populate login forms. Screen capture and Mac input use the operating system's Screen Recording and Accessibility permissions.

### Clipboard

Clipboard access is off by default. After the Mac owner enables **Allow clipboard copy & paste with Vision Pro**, the headset can ask for the Mac's current text or send its own. Each copy is a separate request that you start, needs active Mac control, is limited to 64 KB of text, and travels over the same encrypted connection. VisionDesk does not watch either clipboard, keep a clipboard history, or copy images and files.

### Saved workspaces

Workspaces saved on Vision Pro store the Mac's nearby name or address, the workspace name, display names and sizes, window sizes, and view options. They contain no screen images, pairing keys, or control permission, and VisionDesk does not send them anywhere.

## Pairing and control

On macOS, existing classic Keychain items are accepted only when their complete access
policy matches this application's own policy. Unexpected trusted applications or ACL
grants are refused before reading or rotating a pairing secret.

Stop Input decisions made by the Mac owner or headset persist across remote-host
restarts. Saved hosting resumes only within that consent and when the console session
is awake and unlocked. New remote configuration requires the in-app settings flow.

A securely generated 128-bit pairing secret authenticates the connection using TLS 1.2 PSK with AES-GCM. The protocol checks the negotiated suite and application protocol before accepting messages. This PSK suite does not provide forward secrecy: protect the pairing key and rotate it by forgetting the pairing if it may have been exposed.

Remembered pairing secrets use the operating system Keychain and are not synchronized to other devices by this app. Preferences retain connection names, routes, and availability/control decisions. The person configuring the Mac decides whether remembered sessions may control it. Stop, stale heartbeats, lost permissions, sleep, and disconnection release or suspend input through the app's session controls.

The nearby listener advertises a service name on the local network. Device names and discovery records are therefore visible to other devices on that network. Optional remote hosting binds to an existing, locally assigned private IPv4 or ULA IPv6 address. Use an existing private VPN, such as Tailscale or WireGuard, with a route between the Mac and headset. A private address alone does not establish VPN isolation; the network and VPN routing, firewall, and access policy remain the owner's responsibility. VisionDesk does not create port-forwarding rules or publish a remote access service on the internet.

## Diagnostics

Opt-in local diagnostic commands can write runtime status, display metadata, connection addresses, and performance reports alongside local build outputs. These reports are not automatically uploaded. Keep them private and review their contents before sharing them. Ordinary screen streaming does not save screenshots to a diagnostics archive.

## Distribution boundary

This distribution uses generic identifiers beginning with `org.visiondesk`. Saved pairings, preferences, signing credentials, device IDs, development profiles, historical diagnostics, local build caches, and personal filesystem paths are excluded from the repository and release archives.

`script/build_release.sh` builds in a temporary source directory, maps compiler source paths to neutral paths, removes debug/module artifacts and profiles from the packaged applications, signs the Mac app ad hoc, and verifies the release with `script/verify_release_privacy.py`. That inspection checks source and application/archive contents for credential signatures, personal user paths, the build user's name, forbidden files, and certificate-backed code signatures. It emits only categories and relative paths when reporting a problem; it does not print matched secret values.

The source inventory, build mode, platform, archive hashes, and privacy inspection report accompany each release. Automated inspection reduces publication mistakes; it does not establish the absence of every possible privacy or security defect. Physical device acceptance and any operational diagnostics remain separate from the distributable build.

## Publication checks

Network examples are synthetic fixtures. Maintainers should set `VISION_DESK_PRIVACY_DENYLIST` to a private JSON file containing identifiers that must never appear in a release. Keep that file outside this repository. The scanner checks these literals without printing their values, including binary UTF-16 strings. Run both repository and release scanners: history, metadata, and downloadable artifacts are separate surfaces. Pattern checks cannot prove absence of every private fact.
