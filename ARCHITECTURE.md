# Architecture

How Plain SSH (project name `simplessh`) is put together. Read this before
changing data flow, the terminal, or key handling. Feature status and planned work are in
[`ROADMAP.md`](ROADMAP.md).

## Layers

```
SwiftUI views  →  managers (SSHManager, TerminalSettingsStore)
               →  data (SSHConnection in SwiftData; private keys behind KeyStore → KeychainManager)
               →  Citadel (SwiftNIO SSH)  →  remote sshd
```

## Source map

```
simplessh/
├── App/
│   ├── simplesshApp.swift        @main; builds the SwiftData ModelContainer, registers fonts,
│   │                             applies the chosen colour scheme
│   └── FontRegistrar.swift       Registers bundled MesloLGS NF (Regular/Bold) via Core Text
├── Hosts/
│   ├── SSHConnection.swift       @Model: name, serverIP, username, port, createdAt, lastUsedAt,
│   │                             requiresBiometric, trustedHostKey (the server's public key). The private
│   │                             key is not here; it lives in a KeyStore under id
│   ├── HostStorage.swift         Add, update and delete a host together with its key, written to disk
│   ├── ContentView.swift         Host list (List + value-based NavigationLink), edit mode,
│   │                             context menu, swipe-to-delete
│   └── AddConnectionView.swift   Add/edit form, validation, isValidHost(), InputFieldView
├── Terminal/
│   ├── SSHManager.swift          @MainActor ObservableObject: connect, PTY shell task, stdin writer,
│   │                             coalesced rendering
│   ├── TerminalEmulator.swift    Stateful VT100/xterm emulator → AttributedString
│   ├── SSHTerminalView.swift     Terminal screen: output, hidden keyboard capture, status pill
│   ├── HostKeySheet.swift        First-use and changed-key sheets (HostKeyPrompt is their content)
│   └── TerminalKeyboardView.swift TerminalTextField (UITextField subclass) + TerminalKeyboardCapture
│                                 (UIViewRepresentable); accessory toolbar; hardware-key mapping
├── Security/
│   ├── KeyStore.swift            KeyStore protocol (store/retrieve/delete by id) + the
│   │                             `\.keyStore` environment entry, defaulting to KeychainManager.shared
│   ├── KeychainManager.swift     Keychain CRUD with SecAccessControl (conforms to KeyStore);
│   │                             LocalAuthentication helpers
│   ├── SSHPrivateKey.swift       Reads private key files: OpenSSH and PEM RSA, with or without a passphrase
│   ├── StoredSSHKey.swift        A key and its passphrase as one Keychain item
│   ├── HostKey.swift             A server's public host key: wire blob, type, SHA256 fingerprint
│   └── HostKeyVerifier.swift     Trust-on-first-use decision (NIOSSH delegate) + TransportMonitor
├── Settings/
│   ├── TerminalSettings.swift    AppAppearance, TerminalFont, TerminalTheme, TerminalSettingsStore
│   └── SettingsView.swift        Appearance + theme pickers with live preview
├── Assets.xcassets/              App icon, accent colour
├── Fonts/                        MesloLGS-NF-Regular.ttf, MesloLGS-NF-Bold.ttf
├── screenshots/                  Images used by README.md
├── PrivacyInfo.xcprivacy         Apple privacy manifest: no tracking or data collection; UserDefaults
└── simplessh.entitlements        App Sandbox + network.client
```

```
simplesshTests/                   Unit-test bundle (Swift Testing), hosted by the app
├── TerminalEmulatorTests.swift   Grid, cursor, scrollback, alt screen, query replies, split feeds
├── PrivateKeyParsingTests.swift  Accepted formats, passphrases and every rejection path of SSHPrivateKey
├── KeyAuthenticationTests.swift  connect() signs in to a real SSH server with each key type
├── HostValidationTests.swift     isValidHost accept/reject tables
├── HostStorageTests.swift       Hosts and keys on disk when the call returns; what a failed write leaves
├── SSHManagerTests.swift         connect() against an in-memory KeyStore; render-theme changes
├── HostKeyTests.swift            Fingerprints against ssh-keygen output; when a saved key is forgotten
├── HostKeyVerificationTests.swift connect() against a real SSH server: accept, store, mismatch, hang-up
├── TerminalInputTests.swift      Typed input reaches a real shell complete and in order
└── Support/
    ├── TestSSHServer.swift       In-process Citadel server on 127.0.0.1: counts login attempts, records shell input
    ├── TestKeys.swift            Generates Ed25519 (CryptoKit) and RSA (Security) keys at test
    │                             time and serialises them as OpenSSH / PKCS#1 text
    └── InMemoryKeyStore.swift    Dictionary-backed KeyStore
```

Xcode uses synchronized root groups for `simplessh/` and `simplesshTests/`, so
new files under either are picked up without editing the project. The shared
scheme `simplessh` builds the app and runs the test bundle. There is no bridging
header; Citadel is pure Swift.

## Screens and flows

### Startup

`SimplesshApp` (in `simplesshApp.swift`) creates a `ModelContainer` for `SSHConnection`, calls
`FontRegistrar.registerBundledFonts()` (runtime Core Text registration, because
the generated Info.plist makes `UIAppFonts` awkward), observes
`TerminalSettingsStore.shared`, and shows `ContentView` with
`.preferredColorScheme(settings.appearance.colorScheme)` (`nil` = follow system).

### Host list (`ContentView`)

- `@Query` sorted by `createdAt` descending. (Roadmap E2 changes this to last use.)
- Rows are `ConnectionRowView`. The `NavigationLink(value:)` sits in the row
  background so the List does not draw a second chevron; the single
  `.navigationDestination(for: SSHConnection.self)` on the stack resolves it.
  Value-based navigation is what makes tapping *any* row work reliably.
- The view is a `List` (not a `ScrollView`) because `.swipeActions` only work
  inside a List; list chrome is hidden so the glass cards show.
- Edit mode (toolbar ⋯ → Edit) turns rows into buttons that open the edit sheet.
  Long-press offers Edit and Delete without entering edit mode.
- Delete (swipe or long-press) calls `ModelContext.deleteHost`, see Saving hosts.

### Add / edit host (`AddConnectionView`)

Same view for both modes; `connectionToEdit == nil` means create. Fields are
pre-filled in `.onAppear` when editing, and the key field stays empty (leave it
empty to keep the existing key).

Save order: validate name → trim and validate host (`isValidHost`: IPv4 with four
0–255 octets, IPv6 via `IPv6Address`, or DNS labels; rejects `..`, leading or
trailing dots, whitespace) → username → key (required only when creating) →
port 1–65535 → passphrase, if the key needs one. The key is then read once, off the
main actor, so an unusable key or a wrong passphrase is reported in the form.
Closing the form cancels this. Then `addHost` or `updateHost` writes the result.

### Saving hosts (`HostStorage`)

A host is two records, its details in SwiftData and its key in the `KeyStore`.
`ModelContext.addHost`, `updateHost` and `deleteHost` change both and call
`save()` before returning. Do not go back to a bare `insert` or `delete`: those
wait for SwiftData's autosave, and an app killed in between lost the host and
left its key in the Keychain.

- **Add** stores the key, then the host. If the host cannot be written, the key is
  removed again.
- **Update** puts the details back if either write fails. A key that was already
  replaced stays replaced.
- Every failure path undoes its change with `undoChanges()`, not `rollback()`: on
  iOS 26 a rollback only shows after the next fetch, which `undoChanges()` makes.
- **Delete** removes the host first and the key only once the host is gone from
  disk, so a failure leaves a host that still works.

### Terminal (`SSHTerminalView`)

Layout is a `ZStack`: the rendered screen in a `ScrollView`, plus a 1×1,
invisible `TerminalKeyboardCapture` that holds first responder while connected.
`.task` runs `connectToServer()`; `.onDisappear` disconnects (roadmap D5 changes
this so sessions survive navigation).

Connect flow:

```
connectToServer()
 ├─ sshManager.connect(to:keyStore:)          ← keyStore comes from the view's environment
 │   ├─ terminal.reset(); render
 │   ├─ await keyStore.retrieveSSHKey(id, authenticating: reason if requiresBiometric)   ← see Keychain
 │   │     LAContext.evaluatePolicy(.deviceOwnerAuthentication)   ← Face ID / passcode, only with a reason
 │   │     SecItemCopyMatching with the same LAContext, on a dispatch queue
 │   ├─ await SSHPrivateKey.read() → SSHAuthenticationMethod (see Key parsing; `disconnect()` can end the attempt here)
 │   ├─ SSHClient.connect(host, port, authenticationMethod, hostKeyValidator: .custom(verifier), reconnect: .never,
 │   │                    channelHandlers: [transport])          ← see Host-key verification
 │   ├─ client.onDisconnect → isConnected = false, "[Connection closed]" (ignored if not the current client)
 │   └─ shellTask = Task { client.withPTY(term: "xterm-256color", 80×24) { output, writer in
 │          writing task: for await data in shellInput { writer.write(data) }
 │          for try await event in output { processTerminalOutput(text) }   // stdout and stderr
 │      } }
 └─ connection.lastUsedAt = Date(); modelContext.save()
```

The PTY size is fixed at 80×24 (roadmap D1).

Output path: `processTerminalOutput` feeds the bytes to `TerminalEmulator`,
writes back any query reply the emulator queued (`drainReply()`), then calls
`scheduleRender()`. **Rendering is coalesced**: the first call in a run-loop hop
schedules one `Task` that renders the screen into `renderedScreen` and bumps
`outputVersion` once. Driving SwiftUI from a high-frequency `onChange` made it
drop renders, which is why the prompt used to appear only after a keystroke.
The view shows `renderedScreen` directly and scrolls to the bottom on
`outputVersion`.

Input path:

```
key press → TerminalTextField / Coordinator.textField(_:shouldChangeCharactersIn:)
  printable → UTF-8 bytes          return → 0x0D          backspace → 0x7F
  ctrl toggle + letter → 0x01–0x1A  hardware arrows/F-keys/ctrl → pressesBegan → escape sequences
  accessory toolbar: esc tab ctrl ↑ ↓ ← → | ~ - /
→ onInput(Data) → SSHManager.send → shellInput (AsyncStream) → one writing task → TTYStdinWriter.write
```

**One queue, one writer per session.** `send` is synchronous and on the main
actor, so bytes are queued in the order of the calls; query replies use it too.
Never write to the PTY from a `Task` per key press: the writes are `async`, so
fast keys overtook each other (`TerminalInputTests`). The queue is created when
the connection succeeds, so input typed before the shell opens waits for it, and
ended on disconnect, so nothing leaks into the next session.

The field always holds a single space and rejects every change (`return false`)
so iOS keeps firing delete events and no text accumulates. A `UITextField` is
used rather than bare `UIKeyInput` because it handles the predictive bar, smart
punctuation and double-character edge cases.

Disconnect: the toolbar button or `onDisappear` cancels `shellTask`, ends
the input queue, flags disconnected and closes the client. When the remote shell exits,
`onDisconnect` fires; the view then waits 500 ms and dismisses (roadmap C6
replaces this with a "session ended" bar).

### Settings (`SettingsView`)

Appearance (System/Light/Dark) and theme pickers bound to
`TerminalSettingsStore`. Every preset uses MesloLGS NF at 14 pt (Oh My Zsh at
13 pt) so Powerline glyphs render; Custom exposes font family, size slider and
two `ColorPicker`s. `TerminalSettingsStore.renderTheme` snapshots the active
colours and fonts as an `Equatable` `TerminalRenderTheme`; `SSHTerminalView`
observes the store and assigns the snapshot to `sshManager.renderTheme`
whenever it changes (including Custom font/colour edits), which triggers one
coalesced render. `SSHManager` never reads the settings store.

## Terminal emulator

`TerminalEmulator` is a `final class` with an 80×24 grid of `Cell` (character +
`Style`), a cursor, a scroll region, a 2,000-line scrollback and an alternate
screen. `feed(_:)` iterates **Unicode scalars, not Characters** (Swift merges
`\r\n` into one grapheme, which would break CR/LF handling) through a persistent
state machine (`ground / esc / csi / osc / charset`), so escape sequences split
across network reads are handled.

Supported: CR, LF/VT/FF, BS, TAB, BEL; DECSC/DECRC, RI, IND, NEL, RIS; CSI
cursor moves (CUU/CUD/CUF/CUB/CNL/CPL/CHA/VPA/CUP), ED/EL/ECH, IL/DL/ICH/DCH,
DECSTBM, SCOSC/SCORC; SGR 0–4, 7, 9, 21–24, 27, 29, 30–37/39, 40–47/49, 90–97, 100–107,
38;5/48;5 (256-colour), 38;2/48;2 (true colour); private modes 7 (autowrap),
25 (cursor visibility) and 47/1047/1049 (alternate screen); OSC 10/11/12 colour queries. Replies queued for
DSR 5/6, DA, XTWINOPS 14/16/18 and XTVERSION are returned by `drainReply()`.

`render(...)` produces an `AttributedString` from scrollback + screen (or just
the alternate screen), trimming trailing blank lines and trailing blank cells,
merging runs of identical style, resolving reverse video and dim against the
theme defaults. With `showsCursor` (set by `SSHManager` while connected) the
cursor's cell is drawn in reverse video, and its line and column are kept from
trimming. A blank cursor cell is an ordinary space, so it is squeezed when it
falls just past the screen edge; a non-breaking space would show there but would
end up in copied text. The whole scrollback is re-rendered on every batch
(roadmap D3).

Read-only inspection accessors (`cursorRow`/`cursorCol`, `isCursorVisible`,
`isAlternateScreenActive`, `scrollbackLineCount`, `scrollTop`/`scrollBottom`, `cell(row:col:)`, `lineText`,
`screenText`, `scrollbackLineText`) expose state for the tests. Nothing else reads them.

## Key parsing (`SSHPrivateKey`)

`SSHPrivateKey(text:passphrase:)` turns a key file into Ed25519, ECDSA or RSA key
material, and `authentication(username:)` wraps that in a Citadel
`SSHAuthenticationMethod`. Callers use the async `read(_:)`, which runs off the main
actor: a protected key takes a few hundred milliseconds by design.
`isEncrypted(_:)` tells the host form whether to ask for a passphrase.

| Input | Path |
|---|---|
| `-----BEGIN OPENSSH PRIVATE KEY-----` | `OpenSSHContainer`: every length is checked; the key type is read from the public blob, so an unsupported type is reported by name; the private section is decrypted if needed (bcrypt KDF, then AES-CTR); the private key must match the public one in the file |
| `-----BEGIN RSA PRIVATE KEY-----` | BoringSSL's PEM reader, which also handles the older `DEK-Info` encryption |

Two equal check integers start the private section. If they differ after
decryption, the passphrase was wrong.

Citadel's own readers (`init(sshEd25519:decryptionKey:)`, `init(sshRsa:…)`) are not
used. Version 0.9.2 refuses a protected key with 18 or more KDF rounds and 0.12.1
one with 32 or more, while `ssh-keygen` uses 24 (OpenSSH 10.5 on macOS) or 32
(10.6) by default, and neither reads ECDSA. The bcrypt KDF itself comes from
Citadel's package (`CCitadelBcrypt`).

Citadel signs RSA logins with SHA-1 (`ssh-rsa`) only. OpenSSH 8.8 and later refuse
that by default, so `SSHManager` says so when a server turns an RSA key down
(roadmap C7).

## Host-key verification

Trust on first use. `SSHConnection.trustedHostKey` holds the server's public key
as its SSH wire blob, and `HostKeyVerifier`, a NIOSSH server-authentication
delegate, compares it byte for byte with the one presented:

| Saved key | Presented key | Result |
|---|---|---|
| none | any | `SSHManager.hostKeyPrompt` is published and the handshake waits. Trust saves the key and continues; anything else throws `.hostKeyNotTrusted` |
| present | the same | Accepted silently |
| present | different, of any type | Refused without asking: `.hostKeyChanged(saved:offered:)` |

NIOSSH verifies the server's signature before it calls the delegate, and sends no
login request until the delegate approves, so a refused server never sees the
username or a signature made with the user's key. NIOSSH calls the delegate again
on every re-key; the verifier remembers an accepted key, so it does not ask twice
and the key cannot change mid-session.

`SSHTerminalView` shows both cases with `HostKeySheet`. Dismissing the first-use
sheet in any way other than "Trust and connect" declines. "Replace saved key"
stores the presented key and connects again, so the new connection goes through
the normal check. Changing a host's address or port (`setEndpoint`) forgets its
key. Hosts saved before this existed have no key and are asked about once.

`TransportMonitor` sits ahead of NIOSSH in the channel pipeline to cover two gaps
in Citadel: it does not close a connection whose key was refused, and its
handshake waits forever if the server hangs up. The monitor lets the manager
close the socket, and turns a hang-up into an error that also withdraws an open
prompt (sshd hangs up after `LoginGraceTime`, two minutes by default).

NIOSSH negotiates Ed25519 first, then ECDSA P-384, P-256 and P-521. It has no RSA
host keys, so a server with only an RSA host key cannot be reached. A server that
gains a key of a type earlier in that list shows up as a changed key.

## Key storage

Views and `SSHManager` reach private keys only through the `KeyStore` protocol
(`storeSSHKey(_:for:requireBiometric:)`, `retrieveSSHKey(for:authenticating:)`,
`deleteSSHKey(for:)`, keyed by the host's UUID string). Views take it from the
`\.keyStore` environment entry, whose default is `KeychainManager.shared`;
`SSHTerminalView` passes it into `connect(to:keyStore:)`. Tests inject
`InMemoryKeyStore`. A failed read throws `KeyStoreError`, which tells a missing key
from a cancelled Face ID prompt. `biometricType` and
`isBiometricAuthenticationAvailable`, which the host form uses for its switch, are
called on `KeychainManager` directly.

The store holds a `StoredSSHKey`: the key text as pasted and its passphrase, if any.
Both go into one Keychain item, so reading them asks for Face ID once. Without a
passphrase the item is the bare key text, as in earlier versions; with one it is
JSON.

### Keychain

`KeychainManager` stores each key as a `kSecClassGenericPassword` item, service
`com.simplessh.sshkeys`, account = the host's UUID. With biometrics on, the
item carries `SecAccessControl(kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
[.biometryCurrentSet, .or, .devicePasscode])`; otherwise plain
`WhenUnlockedThisDeviceOnly`. Items are device-only (no iCloud sync). Storing
deletes any existing item first.

`retrieveSSHKey` asks for Face ID or the passcode when the host requires it, then
reads the item with the same `LAContext`, so a protected item accepts that
authentication instead of prompting again. Do not drop the first step and leave the
prompt to the item: changing a host's Face ID switch does not rewrite the stored
item (roadmap C8), so for a host whose switch was turned on later it is the only
check. The simulator hands out protected items without asking, so only a device
shows how many prompts there are.

The read itself runs on a dispatch queue. A protected item can still put up its own
prompt, for a host whose switch was turned off later, and `SecItemCopyMatching`
returns only when the user has answered it. On the main actor the app would freeze
meanwhile.

## Tests

`simplesshTests` is a Swift Testing bundle hosted by the app (`@testable import
simplessh`), with the same `MainActor` default isolation as the app so
`TerminalEmulator` and the parser can be called directly. Everything runs on the
simulator; nothing touches the Keychain, Face ID or any host but `127.0.0.1`.

- **TerminalEmulator** — small grids (for example 10×4) fed byte strings, asserted
  through the inspection accessors and `render(...)`.
- **Key parsing** — `TestKeys` generates Ed25519 and ECDSA keys with CryptoKit and an
  RSA key with `SecKeyCreateRandomKey`, then serialises and encrypts them itself
  (openssh-key-v1 container, PKCS#1 PEM). The RSA tests sign and verify with the decoded key to
  prove the private exponent was read. Rejection fixtures are built the same
  way: an encrypted-looking container, an unsupported algorithm, truncated
  payloads, a three-byte payload. **No private-key material is committed**; the
  pre-push gate (roadmap B4) rejects PEM blocks.
- **Host validation** — parameterised accept/reject tables for `isValidHost`.
- **SSHManager** — `connect(to:keyStore:)` with an `InMemoryKeyStore`: missing
  key, invalid key, and a valid key that reaches a refused TCP connection on
  `127.0.0.1:1` (no server involved). Render-theme changes are asserted through
  `outputVersion` and the fonts in `renderedScreen`.
- **KeychainManager** — `retrieveSSHKey` with a stand-in for `SecItemCopyMatching`:
  the main actor stays free while the call blocks, and each failure gives its
  message.
- **Host keys** — fingerprints are compared with recorded `ssh-keygen -lf`
  output. `HostKeyVerificationTests` runs `SSHManager.connect` against
  `TestSSHServer`, a Citadel server in the test process, for first use (trust
  and decline), a saved key, a changed key, a key of another type, a damaged
  saved key, disconnecting or losing the server while the prompt is open, and a
  re-key. The server counts login attempts, so the tests assert that a refused
  host received none.

Run: `xcodebuild … -scheme simplessh -sdk iphonesimulator -destination … test`
(see `README.md`).

## Concurrency

The module defaults to `MainActor` isolation (`SWIFT_DEFAULT_ACTOR_ISOLATION`).
`SSHManager` is `@MainActor`; the PTY loop runs in a `Task` and hands every output
chunk to the main actor with `MainActor.run`. Input reaches the PTY through one
`AsyncStream` with one writer. Citadel's own work runs on SwiftNIO event loops.
Reading a key from the Keychain runs on a dispatch queue, because it can wait for
the user. Storing and deleting keys never prompt and stay on the main actor.

## Configuration

- The name shown on the phone is `INFOPLIST_KEY_CFBundleDisplayName` ("Plain SSH");
  the target, bundle id and Keychain service keep `simplessh`.
- Info.plist is generated; `NSFaceIDUsageDescription`,
  `NSLocalNetworkUsageDescription` and `NSBonjourServices` are `INFOPLIST_KEY_`
  build settings.
- Entitlements: App Sandbox, `network.client`.
- `TARGETED_DEVICE_FAMILY = 1`, `SUPPORTED_PLATFORMS = iphoneos iphonesimulator`,
  deployment target iOS 26.2.
- Dependencies are pinned in `simplessh.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`.
- CI: `.github/workflows/ci.yml` builds and tests on the hosted `macos-26`
  image (Xcode 26.6 selected via `DEVELOPER_DIR`, iPhone 17 simulator,
  `-onlyUsePackageVersionsFromResolvedFile`, no code signing). Path-filtered so
  docs-only changes skip it; the workflow file is in its own trigger paths;
  actions are pinned to commit SHAs; the log and `.xcresult` are uploaded on
  failure. Repository settings require SHA pinning and allow only
  GitHub-owned actions.
- Rulesets: `require-signed-commits` / `require-signed-tags` (verified
  signatures on `main` and `refs/tags/v*`, no bypass) and `protect-main` /
  `protect-version-tags` (deletion, non-fast-forward, PR + linear history on
  `main`; Admin bypass).
- `hooks/pre-push` is the private-data gate; each clone opts in with
  `git config core.hooksPath hooks`.
- Formatting: `.swift-format` at the repository root (4-space indentation,
  120-column lines, swift-format defaults otherwise). CI's `format` job runs
  `xcrun swift format lint --strict` over `simplessh/` and `simplesshTests/`
  with the toolchain's swift-format, so an unformatted file fails the check;
  `README.md` has the command that fixes it.
