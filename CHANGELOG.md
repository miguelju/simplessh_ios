# Changelog

Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/). Roadmap
item ids (A1, B3, …) refer to [`ROADMAP.md`](ROADMAP.md).

## [Unreleased]

### Added
- C2 — Private keys with a passphrase, and ECDSA keys (P-256, P-384, P-521). The
  host form asks for the passphrase when the pasted key has one and checks it
  before saving; it is kept in the Keychain in the same item as the key.
- D2 — The terminal shows its cursor: a block at the current position while
  connected, hidden when a program asks for it (`?25l`).
- Apple privacy manifest (`PrivacyInfo.xcprivacy`): the app does not track or
  collect data, and uses `UserDefaults` only for its own settings.
- C1 — Host-key verification (trust on first use). The first connection to a
  host shows its key type and SHA256 fingerprint and asks before logging in; the
  accepted key is saved with the host and is the only one accepted from then
  on. A changed key is refused before any login attempt, with a warning that
  shows both fingerprints and offers "Replace saved key". Hosts saved by
  earlier versions are asked about once. Changing a host's address or port
  forgets its key. Tests run against a real SSH server in the test process.
- B5 — `.swift-format` configuration (4-space indentation, 120-column lines,
  swift-format defaults otherwise) and a CI `format` job that runs
  `swift format lint --strict` from the Xcode toolchain, so an unformatted
  file turns the check red. One-time reformat of every Swift source in its
  own commit; the app struct is now `SimplesshApp` (file name unchanged).
- B4 — Repository hardening: rulesets requiring verified signatures on
  `main` and `v*` tags (no bypass) plus PR / linear-history / no-force-push
  protection (Admin bypass); `hooks/pre-push` private-data gate with a
  `--self-test`; Actions restricted to GitHub-owned, SHA-pinned actions.
- B3 — GitHub Actions workflow: build and test on the hosted `macos-26` image
  (Xcode 26.6, iPhone 17 simulator) for every PR and push to `main`,
  path-filtered so docs-only changes skip it, actions SHA-pinned, log and
  result bundle uploaded on failure. CI badge in the README.
- B2 — `KeyStore` protocol with a `\.keyStore` SwiftUI environment entry
  (default: the Keychain) and `SSHManagerTests`, which drive `connect` with an
  in-memory store: missing key, invalid key, valid key reaching a refused
  localhost connection, and render-theme changes.
- B1 — `simplesshTests` Swift Testing bundle: terminal emulator (grid, cursor,
  scrollback, alternate screen, DECSTBM, SGR, erase/insert/delete, DSR/DA/OSC
  replies, sequences split across feeds), private-key parsing (OpenSSH Ed25519,
  OpenSSH RSA, PEM PKCS#1 RSA, and the encrypted / unsupported-type / truncated
  / tiny-payload / wrong-format rejections) and `isValidHost`. Test keys are
  generated at test time; none are committed. Shared `simplessh` scheme runs
  the tests; `README.md` documents the command.

### Fixed
- Tests: the C4 test that checks the main actor stays free failed on a slow CI
  machine, because its stand-in for the Keychain gave up after 5 seconds. It now
  waits 60.
- The Face ID switch in the host form looked on when it was off, and its track
  vanished when it was on, because it was blue on a blue row. It is now green
  when on and grey when off, with "On" or "Off" written beside it.
- On iOS 26, a change that could not be saved still showed in the app: a host that
  was not added stayed in the list, one that was not deleted disappeared, and an
  edited host kept its new details.
- A host saved just before the app was killed could be lost while its private
  key stayed in the Keychain. Adding, editing and deleting a host are now written
  to disk straight away. If a new host cannot be saved, its key is removed and
  the form says so; a host that cannot be deleted keeps its key.
- Keys typed quickly in the terminal could reach the server out of order
  (`view /etc/shells` arrived as `viw e/ec/tehlsls`). Typed text, control keys
  and the replies to terminal queries now go through one ordered queue. Input
  typed before the shell is up is delivered to it instead of being dropped.
- Reconnecting right after a disconnect: the old connection's close callback
  could mark the new session as disconnected.
- The text cursor is visible in the host form. It was drawn in the default blue
  on fields that are solid blue in dark mode; it now uses the text colour.
- The 1024-pixel app icon no longer has an alpha channel, which App Store
  Connect can reject. Its pixels are unchanged.
- C1 — Connecting no longer hangs at "Establishing SSH session…" when the
  server closes the connection before login completes; it reports an error.
- B1 — A short or truncated OpenSSH key body crashed the key-type detector
  (negative range in the marker scan); it now throws a parse error. An
  unsupported OpenSSH algorithm is reported by name (for example
  `ecdsa-sha2-nistp256`) instead of "unknown".

### Changed
- C4 — The key is read from the Keychain in the background. The app no longer
  freezes while the Keychain waits for Face ID or the passcode, as it does for a
  host whose Face ID switch was turned off after it was saved.
- C3 — Connecting to a host that requires Face ID asks once instead of twice. After
  a cancelled prompt the message says that authentication is required, also where it
  used to say that no key was found.
- C2 — A key is read when the host is saved, so one the app cannot use is reported
  in the form instead of at the first connection. Damaged keys are refused, with
  the reason.
- When a server does not accept the key, the message says so instead of showing an
  internal error code. For an RSA key it adds that servers with OpenSSH 8.8 or
  later refuse RSA keys from this app. That was already the case; the README
  wrongly listed RSA without this limit.
- The app is now called **Plain SSH** on the Home Screen and in system prompts.
  The project and bundle identifier stay `simplessh`, so saved hosts and keys
  are kept.
- B2 — `SSHManager` takes its key store as a `connect(to:keyStore:)` parameter
  and its colours/fonts as a `renderTheme` value; it no longer reads
  `KeychainManager.shared` or `TerminalSettingsStore.shared`. The terminal
  now re-renders on Custom-theme font/colour edits, not only on theme name.
  Views store and delete keys through the environment's key store instead of
  wrappers on `SSHConnection`.
- B1 — `SSHManager.parsePrivateKey(_:)` returns a `ParsedPrivateKey` so tests
  can assert on the decoded key; `TerminalEmulator` gained read-only inspection
  accessors (cursor, scroll region, alternate-screen flag, line text).
- A1 — Sources reorganised into `App/`, `Hosts/`, `Terminal/`, `Security/`,
  `Settings/`; the stray root-level keyboard file moved inside the app folder.
- A3 — `Package.resolved` is committed; README dependency table synced to it.
- A4 — Six overlapping docs merged into `README.md`, `ARCHITECTURE.md` and this
  file; stale claims fixed (iOS 26.2 not 17, Swift 5 language mode, `ANSIParser`
  gone, no test sources yet, list sorted by creation date).
- A5 — Project builds for iPhone only (was iPhone, iPad and visionOS).

### Removed
- B2 — `SSHConnection.storeSSHKey/retrieveSSHKey/deleteSSHKey/hasSSHKey`,
  `KeychainManager.retrieveSSHKeyWithoutAuth` and `SSHManager.requestRender`.
- B1 — The `simplesshUITests` target (pointed at a folder that no longer
  existed; no UI tests are planned).
- A2 — Dead code: `MigrationHelper`, `SSHManager.sendCommand`,
  `KeychainManager.updateSSHKey`, the biometrics-only `authenticateUser`, an
  unused scroll proxy, the empty bridging header, `Info-plist-additions.xml`
  and `icons.code`.

## 2026-06-28

### Fixed
- Tapping any host row (not only the first) opens the terminal: value-based
  navigation with a single stack-level destination.

### Changed
- Terminal rendering rewritten as a stateful VT100/xterm emulator
  (`TerminalEmulator`) replacing the one-shot ANSI parser: live grid, cursor,
  scroll regions, scrollback, alternate screen, terminal-query replies,
  coalesced rendering. Fixes stray `%` marks and the prompt not appearing until
  the first keystroke.

## 2026-03-29

### Added
- Edit existing hosts (edit mode and long-press menu).
- System / Light / Dark appearance with an adaptive palette.

## 2026-03-22 — 2026-03-23

### Added
- Initial app: host list, add-host form, Keychain key storage with Face ID,
  Citadel SSH with PTY shell, ANSI colour rendering, seven terminal themes plus
  Custom, bundled MesloLGS NF, README and documentation set.
