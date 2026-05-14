# SSHClient

A free, open-source SSH client for iOS. No subscription, no account, no
cloud sync — just a clean SSH session in your pocket.

Built almost entirely with [Claude Code](https://claude.com/claude-code),
Anthropic's CLI for Claude — the Swift, the tests, most of the design
calls. I directed; Claude wrote.

## Why this exists

I wasn't happy with the iOS SSH clients I'd tried, so I built one that's
100% free and open source — no account, no cloud sync, no subscription.

## Status

Pre-release, TestFlight only.

**Working today:**
- Password and public-key auth (PEM ECDSA P-256/384/521, OpenSSH ed25519)
- Known-hosts verification with a first-connect trust prompt
- Multiple concurrent sessions
- tmux integration with auto-reattach across iOS background suspensions
- On-screen key bar with sticky Meta/Alt
- Touch selection with drag-adjustable handles, copy, paste,
  find-in-scrollback, tappable URLs
- SFTP file browser

**Known limitations:**
- SFTP is download-only — no upload, delete, or rename
- No port forwarding, agent forwarding, or X11 forwarding

## Build

Requirements: macOS, Xcode 16+, [xcodegen](https://github.com/yonaskolb/XcodeGen).

```sh
brew install xcodegen
cd SSHClient
xcodegen generate
open SSHClient.xcodeproj
```

The `.xcodeproj` is intentionally not committed — it's regenerated from
`SSHClient/project.yml`. Run `xcodegen generate` after pulling changes that
touch `project.yml`.

To build from the command line for the simulator:

```sh
xcodebuild -project SSHClient/SSHClient.xcodeproj \
  -scheme SSHClient \
  -sdk iphonesimulator \
  -destination 'platform=iOS Simulator,name=iPhone 16 Pro' \
  build
```

## Test against a local server

The `test-servers/` directory has two throwaway sshd containers (one
password, one key) plus a committed test keypair. See
[test-servers/README.md](test-servers/README.md).

```sh
cd test-servers && docker compose up -d
```

Then in the app, add a server pointing at `127.0.0.1:2222` (password) or
`127.0.0.1:2223` (key). The simulator shares localhost with the host Mac.

## Project layout

```
SSHClient/             iOS app
  project.yml          xcodegen spec — source of truth for the Xcode project
  SSHClient/           Swift sources
test-servers/          Docker test fixtures
  password/            sshd container, password auth, port 2222
  key/                 sshd container, key auth, port 2223
  keys/                Committed test keypair (PKCS8 ECDSA P-256)
```

## Dependencies

All the heavy lifting (cryptography, SSH wire protocol, terminal emulation,
async networking) is delegated to mature libraries. The app itself is
mostly glue — around 5K lines of Swift. See [NOTICE](NOTICE) for full
attribution.

- **[xterm.js](https://github.com/xtermjs/xterm.js)** — terminal emulation rendered in a `WKWebView`; vendored under `SSHClient/SSHClient/WebTerm/`
- **[swift-nio-ssh](https://github.com/apple/swift-nio-ssh)** — SSH client protocol
- **[swift-nio](https://github.com/apple/swift-nio)** — async I/O (transitive via swift-nio-ssh)
- **[swift-crypto](https://github.com/apple/swift-crypto)** — cryptography (transitive via swift-nio-ssh)

## Contributing

Issues and PRs welcome. Please discuss substantial changes in an issue
before opening a PR — this project deliberately leaves some things out
(cloud sync, IAP, plugin systems) and aligning early saves everyone time.

For **security issues**, see [SECURITY.md](SECURITY.md) — please don't
file them as public issues.

## License

Apache License 2.0 — see [LICENSE](LICENSE) and [NOTICE](NOTICE).
