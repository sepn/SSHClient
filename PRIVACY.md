# Privacy policy

Last updated: 2026-05-08

## TL;DR

This app collects nothing about you, sends nothing to us, and contains no
analytics, telemetry, advertising, or third-party SDKs. Everything stays on
your device or goes directly to the SSH servers you configure.

## What we store on your device

- **Server entries** (name, host, port, username, auth method, tmux flag) —
  stored in the app's `UserDefaults`.
- **Passwords and private keys** — stored in the iOS Keychain. They never
  leave your device except as part of the SSH handshake to the server you
  chose.
- **Known SSH host-key fingerprints** — stored in `UserDefaults` so we can
  warn you if a server's identity changes between connections.

That's it.

## What we send over the network

- **SSH traffic** — to the servers *you* configure, on the ports you
  specify. The server's operator can see the same things any SSH server
  would: your username, the source IP your device has at connect time, the
  client version string `SSH-2.0-NIOSSHClient`, and the contents of your
  session.
- **No telemetry, crash reporting, ad networks, analytics, or background
  beacons.** The app does not initiate network traffic to anywhere except
  the SSH servers you point it at.

## What Apple sees

We use Apple's Keychain for credential storage and Apple's iCloud-Drive /
Files-app document picker when you choose to save a downloaded file. Apple's
own privacy policies cover those interactions. We don't access iCloud
accounts directly, and the file save/open dialog runs in Apple's sandboxed
process — we only see the bytes you explicitly hand to it.

## Third-party libraries

The app links the following open-source libraries. None of them phone home
in our build:

- [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) — terminal emulator
- [swift-nio-ssh](https://github.com/apple/swift-nio-ssh) — SSH protocol
- [swift-nio](https://github.com/apple/swift-nio) — async I/O
- [swift-crypto](https://github.com/apple/swift-crypto) — cryptography

See `NOTICE` for license attributions.

## Your control

- **Delete a server entry** — long-press the server card → Delete. This
  removes the `UserDefaults` entry and the matching Keychain item.
- **Delete the app** — uninstall it. iOS removes the app's `UserDefaults`
  store and Keychain items along with the app.
- **Inspect what's stored** — the source is published at the project's
  GitHub repo; the storage code lives in `KeychainStore.swift`,
  `KnownHostsStore.swift`, and `ServerListViewModel.swift`.

## Changes

If we ever start collecting anything we'll update this file and call it out
clearly in the app's About screen.

## Contact

Questions or concerns: file an issue on the GitHub repo.
