# Plain SSH — iPhone SSH Terminal Client

[![CI](https://github.com/miguelju/simplessh_ios/actions/workflows/ci.yml/badge.svg)](https://github.com/miguelju/simplessh_ios/actions/workflows/ci.yml)

Plain SSH (project name `simplessh`) is a key-based SSH client for iPhone, built
with SwiftUI, SwiftData and [Citadel](https://github.com/orlandos-nl/Citadel)
(pure-Swift SSH on SwiftNIO).
Save hosts, keep the private keys in the Keychain behind Face ID, and work in a
live VT100/xterm terminal.

Developed with Xcode's Claude agent as an example of AI-assisted iOS work. The
current plan of record is [`ROADMAP.md`](ROADMAP.md); how the app is built is in
[`ARCHITECTURE.md`](ARCHITECTURE.md); changes are in [`CHANGELOG.md`](CHANGELOG.md).

## Features

**Hosts**
- Save any number of hosts (name, hostname or IP, username, port).
- Edit via the toolbar ⋯ menu → Edit, or long-press → Edit. Swipe to delete.
- Private keys live only in the iOS Keychain (device-only, hardware-encrypted),
  never in SwiftData. Optional Face ID / Touch ID gate per host, with passcode
  fallback.
- The server's host key is checked on every connection. The first time, the app
  shows its SHA256 fingerprint and asks; after that only the saved key is
  accepted. If it changes, the connection is refused before any login attempt
  and a warning shows both fingerprints, with an explicit "Replace saved key".
- Keys are auto-detected: OpenSSH Ed25519, OpenSSH RSA, PEM PKCS#1 RSA. Keys
  must not have a passphrase (see roadmap item C2).

**Terminal**
- Interactive PTY shell (`xterm-256color`) with a stateful VT100/xterm emulator:
  cursor control, erase/insert/delete, scroll regions, bounded scrollback, and
  an alternate screen so `vim`, `htop`, `less` and `clear` behave.
- 16 / 256 / 24-bit colour; bold, dim, italic, underline, reverse, strikethrough.
- Oh My Zsh / Powerlevel10k prompts render, including Nerd Font glyphs (the
  MesloLGS NF font is bundled). Terminal queries (DSR, DA, XTWINOPS) are answered
  so prompts that probe the terminal draw immediately.
- A block cursor shows where you are typing; programs can hide it.
- Every keystroke goes straight to the PTY. A toolbar above the keyboard adds
  esc, tab, ctrl, arrows and common shell characters; hardware keyboards get
  arrows, function keys and ctrl-combinations.
- Typing `exit` closes the session and returns to the host list.

**Appearance**
- System / Light / Dark mode for the app chrome.
- Seven terminal themes (Classic Green, Amber, Cyan, White, Solarized, Dracula,
  Oh My Zsh) plus a Custom theme with your own font, size and colours. Live
  preview in Settings. All preferences persist.

## Screenshots

| Host list (empty) | Host list | Add host |
|:-:|:-:|:-:|
| ![Empty](simplessh/screenshots/connection_list_empty.png) | ![Populated](simplessh/screenshots/connection_list_populated.png) | ![Add](simplessh/screenshots/add_connection.png) |

| Settings | Terminal | Host list (dark) | Settings (dark) |
|:-:|:-:|:-:|:-:|
| ![Settings](simplessh/screenshots/settings_view.png) | ![Terminal](simplessh/screenshots/terminal_view.png) | ![Dark](simplessh/screenshots/connection_list_dark.png) | ![Settings dark](simplessh/screenshots/settings_view_dark.png) |

## Requirements

| | |
|---|---|
| Xcode | 26.x (the UI uses the iOS 26 `glassEffect` APIs) |
| Deployment target | iOS 26.2, iPhone only |
| Language | Swift 5 language mode with approachable concurrency; the module defaults to `MainActor` isolation |
| Device | A physical iPhone for anything real: Keychain, Face ID and SSH connectivity are limited or absent in the simulator |
| Account | A free Apple Developer account is enough for device builds |

## Quick start

```bash
git clone https://github.com/miguelju/simplessh_ios.git
cd simplessh_ios
open simplessh.xcodeproj
```

1. Xcode resolves the Swift packages on first open (pinned by the committed
   `Package.resolved`). If it does not: **File ▸ Packages ▸ Resolve Package Versions**.
2. Set your team under **Signing & Capabilities** for the `simplessh` target.
3. Select your iPhone and press **⌘R**.
4. Tap **+**, fill in the host, paste a private key, choose whether to require
   Face ID, and save.
5. Tap the host and authenticate if asked. On the first connection, compare the
   fingerprint shown with the server's
   (`ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` on the server) and tap
   **Trust and connect**. The shell appears.

Command line:

```bash
# Device build
xcodebuild -project simplessh.xcodeproj -scheme simplessh -sdk iphoneos build

# Simulator build
xcodebuild -project simplessh.xcodeproj -scheme simplessh -sdk iphonesimulator \
  -destination 'platform=iOS Simulator,name=iPhone 17' build

# Tests (terminal emulator, key parsing, host validation, host-key checks)
xcodebuild -project simplessh.xcodeproj -scheme simplessh -sdk iphonesimulator \
  -destination 'platform=iOS Simulator,name=iPhone 17' test
```

After cloning, point git at the repository's hooks so the private-data gate
runs before every push (it blocks a pasted private key or an API token;
`hooks/pre-push --self-test` exercises it without pushing):

```bash
git config core.hooksPath hooks
```

Continuous integration runs that same test command on GitHub's hosted
`macos-26` image (Xcode 26.6) for every pull request and push to `main`
(`.github/workflows/ci.yml`). Changes that touch only Markdown, the licence or
screenshots skip it.

Formatting is checked there too: a second job runs `swift format lint` from the
Xcode toolchain against `.swift-format` (4-space indentation, 120 columns) and
fails on any file the formatter would change. Format before pushing with:

```bash
xcrun swift format format --in-place --recursive simplessh simplesshTests
```

The one-time reformat commit is listed in `.git-blame-ignore-revs`; GitHub's
blame skips it automatically, and locally
`git config blame.ignoreRevsFile .git-blame-ignore-revs` does the same.

### Common issues

| Symptom | Cause / fix |
|---|---|
| `No such module 'Citadel'` | Packages still resolving. **File ▸ Packages ▸ Resolve Package Versions**, or Reset Package Caches, then clean build. |
| Face ID never prompts | Simulator, or Face ID not enrolled. Use a device. |
| Connection timeout | Server not reachable from the phone's network, sshd not running, or firewall. Try `ssh user@host` from a laptop on the same network first. |
| Authentication failed | Public key not in the server's `authorized_keys`, wrong username, or a passphrase-protected key (not supported yet, roadmap C2). |
| "First connection to…" for a host you already use | Expected once after updating from a version that did not save host keys, and after changing a host's address or port. |
| "Host key changed for…" | The server presented a key other than the saved one: it was reinstalled, its key was replaced or a key of another type was added, or something is intercepting the connection. Check the fingerprint on the server before tapping **Replace saved key**. |

## SSH key authentication

The app supports **public-key authentication only**; password login is
deliberately unsupported. Password auth is exposed to brute force and
credential stuffing, and most hardened servers disable it. See
[RFC 4252 §7](https://datatracker.ietf.org/doc/html/rfc4252#section-7) and the
[OpenSSH manual](https://man.openbsd.org/ssh-keygen.1).

Generate a pair on your computer (Ed25519 is recommended; RSA ≥ 4096 bits if you
must):

```bash
ssh-keygen -t ed25519 -C "you@example.com"        # ~/.ssh/id_ed25519 + .pub
ssh-keygen -t rsa -b 4096 -C "you@example.com"    # RSA alternative
```

Install the **public** key on the server, then paste the **private** key file,
header and footer included, into the app:

```bash
ssh-copy-id -i ~/.ssh/id_ed25519.pub user@server
# or
cat ~/.ssh/id_ed25519.pub | ssh user@server 'mkdir -p ~/.ssh && cat >> ~/.ssh/authorized_keys'
```

| Format | Header | Algorithm |
|---|---|---|
| OpenSSH Ed25519 | `-----BEGIN OPENSSH PRIVATE KEY-----` | ssh-ed25519 |
| OpenSSH RSA | `-----BEGIN OPENSSH PRIVATE KEY-----` | ssh-rsa |
| PEM PKCS#1 RSA | `-----BEGIN RSA PRIVATE KEY-----` | RSA |

The format is detected from the content. Passphrase-protected keys are rejected
for now.

Further reading: [RFC 4251](https://datatracker.ietf.org/doc/html/rfc4251)
(protocol architecture), [GitHub's SSH guide](https://docs.github.com/en/authentication/connecting-to-github-with-ssh),
[DigitalOcean's key setup tutorial](https://www.digitalocean.com/community/tutorials/how-to-set-up-ssh-keys-on-ubuntu-20-04).

## Repository rules

`main` and `v*` tags accept only commits with verified signatures (no bypass
for anyone), and `main` additionally requires linear history and a pull
request, with an Admin bypass for signed fast-forward merges. GitHub Actions
may run only GitHub-owned actions, pinned to commit SHAs.

## Permissions and entitlements

- `NSFaceIDUsageDescription` and `NSLocalNetworkUsageDescription` are set through
  `INFOPLIST_KEY_` build settings (the Info.plist is generated).
- `NSBonjourServices` lists `_ssh._tcp.` for local-network discovery permission.
- `simplessh/simplessh.entitlements`: App Sandbox and `network.client` (outgoing TCP).

## Dependencies

Managed by Swift Package Manager and pinned by `Package.resolved`.

| Library | Version | License | Role |
|---|---|---|---|
| [Citadel](https://github.com/orlandos-nl/Citadel) | 0.9.2 | MIT | SSH client (direct dependency) |
| [swift-nio-ssh](https://github.com/Joannis/swift-nio-ssh) | 0.3.5 | Apache 2.0 | SSH protocol (Citadel's fork) |
| [swift-nio](https://github.com/apple/swift-nio) | 2.101.2 | Apache 2.0 | Event-driven networking |
| [swift-crypto](https://github.com/apple/swift-crypto) | 2.0.5 | Apache 2.0 | Cryptography |
| [BigInt](https://github.com/attaswift/BigInt) | 5.7.0 | MIT | RSA arithmetic |
| [swift-log](https://github.com/apple/swift-log) | 1.14.0 | Apache 2.0 | Logging |
| [swift-atomics](https://github.com/apple/swift-atomics) | 1.3.1 | Apache 2.0 | Atomics |
| [swift-collections](https://github.com/apple/swift-collections) | 1.6.0 | Apache 2.0 | Data structures |
| [swift-system](https://github.com/apple/swift-system) | 1.7.2 | Apache 2.0 | System interfaces |
| [ColorizeSwift](https://github.com/mtynior/ColorizeSwift) | 1.7.0 | MIT | Terminal string colouring |

## License

[MIT](LICENSE).
