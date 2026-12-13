//
//  SSHManager.swift
//  simplessh
//
//  Created by Miguel Jackson on 3/18/26.
//

import CCryptoBoringSSL
import Citadel
import Combine
import Crypto
import Foundation
import NIOCore
import NIOSSH
import SwiftUI

/// Manager class for handling SSH connections with Citadel (SwiftNIO SSH)
/// Provides thread-safe SSH session management with real-time output streaming
@MainActor
class SSHManager: ObservableObject {
    // MARK: - Published Properties (MainActor-isolated, for UI)

    /// Connection status
    @Published private(set) var isConnected: Bool = false

    /// Connection status message
    @Published private(set) var statusMessage: String = ""

    /// Bumped once per coalesced render so the view can react (e.g. auto-scroll).
    @Published private(set) var outputVersion: Int = 0

    /// The fully rendered terminal screen, published for the view to display
    /// directly. Rendering is coalesced (see `scheduleRender`) so it happens at
    /// most once per run-loop hop — driving SwiftUI state from a high-frequency
    /// `onChange` updated multiple times per frame, which made SwiftUI drop
    /// renders (the prompt sometimes not appearing until the next keystroke).
    @Published private(set) var renderedScreen: AttributedString = AttributedString()

    /// Last error encountered
    @Published private(set) var lastError: SSHError?

    /// A first-use host key waiting for the user's answer. The connection
    /// attempt is paused until `answerHostKeyPrompt(trust:)` is called.
    @Published private(set) var hostKeyPrompt: HostKeyPrompt?

    /// The terminal screen emulator. Owns the screen grid, cursor, scrollback,
    /// and alternate-screen buffer; fed raw PTY bytes as they arrive.
    let terminal = TerminalEmulator()

    /// Whether a coalesced render is already queued for this run-loop hop.
    private var renderScheduled = false

    /// Colours and fonts used when rendering. The owning view sets it from the
    /// settings it observes; a change re-renders the current screen. The
    /// manager never reads the settings store itself.
    var renderTheme: TerminalRenderTheme {
        didSet { if renderTheme != oldValue { scheduleRender() } }
    }

    init(renderTheme: TerminalRenderTheme) {
        self.renderTheme = renderTheme
    }

    /// Coalesces rendering: many `feed` calls within one hop collapse into a
    /// single screen render plus one `outputVersion` bump. This is what prevents
    /// the "onChange tried to update multiple times per frame" dropped-render bug
    /// that left the prompt invisible until a keystroke.
    private func scheduleRender() {
        guard !renderScheduled else { return }
        renderScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.renderScheduled = false
            let theme = self.renderTheme
            self.renderedScreen = self.terminal.render(
                defaultForeground: theme.foreground,
                defaultBackground: theme.background,
                defaultFont: theme.font,
                boldFont: theme.boldFont,
                showsCursor: self.isConnected
            )
            self.outputVersion &+= 1
        }
    }

    // MARK: - Private Properties

    /// Citadel SSH client
    private var client: SSHClient?

    /// Input waiting to be written to the current session's shell. One queue
    /// with one reader: a task per key press let fast keys overtake each other.
    private var shellInput: AsyncStream<Data>.Continuation?

    /// Background task running the interactive shell session
    private var shellTask: Task<Void, Never>?

    /// Current connection configuration
    private var currentConnection: SSHConnection?

    /// The TCP connection of the attempt in progress; nil once it has
    /// succeeded, failed or been abandoned. Also identifies the attempt.
    private var pendingTransport: TransportMonitor?

    /// Resumed with the user's answer to `hostKeyPrompt`.
    private var hostKeyAnswer: CheckedContinuation<Bool, Never>?

    // MARK: - SSH Error Types

    /// Enumeration of possible SSH errors
    enum SSHError: LocalizedError, Sendable {
        case connectionFailed(String)
        case authenticationFailed(String)
        case channelCreationFailed
        case shellStartFailed(String)
        case keyParsingFailed(String)
        case networkError(String)
        /// The user did not trust the key of a host seen for the first time.
        case hostKeyNotTrusted
        /// The server presented a key other than the saved one.
        case hostKeyChanged(saved: HostKey, offered: HostKey)

        var errorDescription: String? {
            switch self {
            case .connectionFailed(let reason):
                return "Connection failed: \(reason)"
            case .authenticationFailed(let reason):
                return "Authentication failed: \(reason)"
            case .channelCreationFailed:
                return "Failed to create SSH channel"
            case .shellStartFailed(let reason):
                return "Failed to start shell: \(reason)"
            case .keyParsingFailed(let reason):
                return "Failed to parse SSH private key: \(reason)"
            case .networkError(let reason):
                return "Network error: \(reason)"
            case .hostKeyNotTrusted:
                return "The server's host key was not trusted"
            case .hostKeyChanged:
                return "The server's host key has changed. The connection was refused."
            }
        }
    }

    // MARK: - Connection Management

    /// Connects to an SSH server using the provided connection details
    /// - Parameters:
    ///   - connection: SSH connection configuration
    ///   - keyStore: Where the host's private key is read from
    /// - Throws: SSHError if connection fails
    ///
    /// The server's host key must match the one saved in `connection`. If none
    /// is saved, the call publishes `hostKeyPrompt` and waits for the answer.
    func connect(to connection: SSHConnection, keyStore: any KeyStore) async throws {
        abandonPendingAttempt()
        currentConnection = connection
        statusMessage = "Connecting to \(connection.serverIP)..."
        lastError = nil
        terminal.reset()
        scheduleRender()

        // Retrieve the private key
        guard let privateKeyString = keyStore.retrieveSSHKey(for: connection.id.uuidString) else {
            let error = SSHError.keyParsingFailed("No key found for this host")
            self.lastError = error
            self.statusMessage = "Failed to retrieve SSH key"
            throw error
        }

        // Parse the private key and build the authentication method
        let authMethod: SSHAuthenticationMethod
        do {
            authMethod = try Self.parsePrivateKey(from: privateKeyString, username: connection.username)
        } catch {
            let sshError = (error as? SSHError) ?? SSHError.keyParsingFailed(error.localizedDescription)
            self.lastError = sshError
            self.statusMessage = "Invalid SSH key format"
            throw sshError
        }

        // Connect to the SSH server
        statusMessage = "Establishing SSH session..."
        let transport = TransportMonitor { [weak self] closed in
            Task { @MainActor [weak self] in self?.transportDidClose(closed) }
        }
        pendingTransport = transport
        let verifier = HostKeyVerifier(
            saved: connection.trustedHostKey.map { HostKey(blob: $0) },
            transport: transport
        ) { [weak self] key in
            guard let self, self.pendingTransport === transport else { return false }
            return await self.askToTrust(key, for: connection)
        }

        let sshClient: SSHClient
        do {
            sshClient = try await SSHClient.connect(
                host: connection.serverIP,
                port: connection.port,
                authenticationMethod: authMethod,
                hostKeyValidator: .custom(verifier),
                reconnect: .never,
                channelHandlers: [transport]
            )
        } catch {
            transport.close()
            let sshError: SSHError
            switch error {
            case HostKeyVerifier.Refusal.notTrusted:
                sshError = .hostKeyNotTrusted
            case HostKeyVerifier.Refusal.changed(let saved, let offered):
                sshError = .hostKeyChanged(saved: saved, offered: offered)
            default:
                sshError = .connectionFailed(error.localizedDescription)
            }
            if pendingTransport === transport { pendingTransport = nil }
            self.lastError = sshError
            self.statusMessage = "Connection failed"
            throw sshError
        }

        // `disconnect()` was called while the handshake was finishing.
        guard pendingTransport === transport else {
            transport.close()
            throw SSHError.connectionFailed("The connection was cancelled")
        }
        pendingTransport = nil

        let (input, inputQueue) = AsyncStream.makeStream(of: Data.self)
        self.shellInput = inputQueue
        self.client = sshClient
        self.isConnected = true
        self.statusMessage = "Connected to \(connection.serverIP)"

        // Monitor disconnection. After `disconnect()` there is nothing left to
        // do, and the manager may already be on its next session.
        sshClient.onDisconnect { [weak self, weak sshClient] in
            Task { @MainActor [weak self, weak sshClient] in
                guard let self, let sshClient, self.client === sshClient else { return }
                self.isConnected = false
                self.statusMessage = "Disconnected"
                self.processTerminalOutput("\r\n\r\n[Connection closed]\r\n")
                self.endShellInput()
            }
        }

        // Start interactive shell with PTY in background
        shellTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await sshClient.withPTY(
                    .init(
                        wantReply: true,
                        term: "xterm-256color",
                        terminalCharacterWidth: 80,
                        terminalRowHeight: 24,
                        terminalPixelWidth: 0,
                        terminalPixelHeight: 0,
                        terminalModes: .init([:])
                    )
                ) { output, writer in
                    // The only writer, so input reaches the server in order
                    let writing = Task {
                        for await data in input {
                            try await writer.write(ByteBuffer(bytes: data))
                        }
                    }
                    defer { writing.cancel() }

                    // Read output and forward to UI
                    for try await event in output {
                        let text: String
                        switch event {
                        case .stdout(let buffer):
                            text = String(buffer: buffer)
                        case .stderr(let buffer):
                            text = String(buffer: buffer)
                        }
                        await MainActor.run {
                            self.processTerminalOutput(text)
                        }
                    }
                }
            } catch is CancellationError {
                // Normal disconnection
            } catch {
                await MainActor.run {
                    guard self.client === sshClient else { return }
                    self.endShellInput()
                    self.processTerminalOutput("\r\n[Shell error: \(error.localizedDescription)]\r\n")
                    self.isConnected = false
                    self.statusMessage = "Shell closed"
                }
            }
        }
    }

    // MARK: - Host Key Verification

    /// Publishes a prompt for a key seen for the first time, waits for the
    /// answer, and saves the key with the host if it is trusted.
    private func askToTrust(_ key: HostKey, for connection: SSHConnection) async -> Bool {
        statusMessage = "Waiting for host key approval"
        let trusted = await withCheckedContinuation { continuation in
            hostKeyAnswer = continuation
            hostKeyPrompt = HostKeyPrompt(connection: connection, offered: key)
        }
        if trusted {
            connection.trust(key)
            statusMessage = "Establishing SSH session..."
        }
        return trusted
    }

    /// Answers the pending `hostKeyPrompt`. Does nothing if there is none.
    func answerHostKeyPrompt(trust: Bool) {
        hostKeyPrompt = nil
        let answer = hostKeyAnswer
        hostKeyAnswer = nil
        answer?.resume(returning: trust)
    }

    /// The server hung up: a prompt still open for that connection is moot.
    private func transportDidClose(_ transport: TransportMonitor) {
        guard pendingTransport === transport else { return }
        answerHostKeyPrompt(trust: false)
    }

    /// Ends an attempt that has not finished, including one waiting on a prompt.
    private func abandonPendingAttempt() {
        pendingTransport?.close()
        pendingTransport = nil
        answerHostKeyPrompt(trust: false)
    }

    /// Disconnects from the current SSH session
    func disconnect() {
        abandonPendingAttempt()
        shellTask?.cancel()
        shellTask = nil
        endShellInput()

        let client = self.client
        self.client = nil
        isConnected = false
        statusMessage = "Disconnected"
        processTerminalOutput("\r\n\r\n[Connection closed]\r\n")

        Task {
            try? await client?.close()
        }
    }

    // MARK: - Terminal Input

    /// Stops accepting input for the current session.
    private func endShellInput() {
        shellInput?.finish()
        shellInput = nil
    }

    /// Queues bytes for the shell: typed text, control keys, query replies.
    /// They are written in the order of the calls. Does nothing while
    /// disconnected; input typed before the shell is up is delivered to it.
    func send(_ data: Data) {
        shellInput?.yield(data)
    }

    // MARK: - Terminal Output Processing

    /// Feeds raw PTY output to the terminal emulator and signals the UI to
    /// re-render. The emulator handles all control characters (backspace,
    /// carriage return, cursor moves, erase, scrolling, alternate screen, …).
    private func processTerminalOutput(_ text: String) {
        terminal.feed(text)
        // Answer any terminal queries (DSR/DA/OSC color) the emulator generated.
        // Some prompts probe the terminal and block until they get these replies.
        if let reply = terminal.drainReply() {
            send(Data(reply.utf8))
        }
        scheduleRender()
    }

    // MARK: - Key Parsing

    /// A private key decoded from its text form. Internal rather than private
    /// so the unit tests can assert on the decoded key material.
    enum ParsedPrivateKey {
        case ed25519(Curve25519.Signing.PrivateKey)
        case rsa(Insecure.RSA.PrivateKey)
    }

    /// Builds the Citadel authentication method for a private key string.
    private static func parsePrivateKey(from keyString: String, username: String) throws -> SSHAuthenticationMethod {
        switch try parsePrivateKey(keyString) {
        case .ed25519(let key): return .ed25519(username: username, privateKey: key)
        case .rsa(let key): return .rsa(username: username, privateKey: key)
        }
    }

    /// Parses a private key string. Supports:
    /// - OpenSSH Ed25519: -----BEGIN OPENSSH PRIVATE KEY----- (ssh-ed25519)
    /// - OpenSSH RSA: -----BEGIN OPENSSH PRIVATE KEY----- (ssh-rsa)
    /// - PEM RSA (PKCS#1): -----BEGIN RSA PRIVATE KEY-----
    static func parsePrivateKey(_ keyString: String) throws -> ParsedPrivateKey {
        let trimmed = keyString.trimmingCharacters(in: .whitespacesAndNewlines)

        // OpenSSH format — detect key type from the binary content
        if trimmed.hasPrefix("-----BEGIN OPENSSH PRIVATE KEY-----") {
            let keyData = try pemToDER(trimmed)
            let keyType = try detectOpenSSHKeyType(keyData)

            switch keyType {
            case .ed25519:
                return .ed25519(try parseOpenSSHEd25519(keyData))
            case .rsa:
                return .rsa(try Insecure.RSA.PrivateKey(sshRsa: trimmed))
            case .unknown(let name):
                throw SSHError.keyParsingFailed("Unsupported key type: \(name)")
            }
        }

        // PEM PKCS#1 RSA format
        if trimmed.hasPrefix("-----BEGIN RSA PRIVATE KEY-----") {
            let derData = try pemToDER(trimmed)
            return .rsa(try parseRSAPKCS1DER(derData))
        }

        throw SSHError.keyParsingFailed("Unsupported key format. Use OpenSSH or PEM RSA format.")
    }

    /// Key types found in OpenSSH private key files
    private enum OpenSSHKeyType {
        case ed25519
        case rsa
        case unknown(String)
    }

    /// Reads the algorithm name from the public-key blob of an openssh-key-v1
    /// container. Walks the structure with bounds checks rather than scanning
    /// the bytes for a marker, so short or malformed input throws instead of
    /// crashing, and an unsupported algorithm is reported by name.
    private static func detectOpenSSHKeyType(_ data: Data) throws -> OpenSSHKeyType {
        let bytes = Array(data)
        let magic = Array("openssh-key-v1\0".utf8)
        guard bytes.count > magic.count, bytes[0..<magic.count].elementsEqual(magic) else {
            throw SSHError.keyParsingFailed("Invalid OpenSSH key magic")
        }
        var offset = magic.count
        _ = try readOpenSSHString(bytes: bytes, offset: &offset)  // ciphername
        _ = try readOpenSSHString(bytes: bytes, offset: &offset)  // kdfname
        _ = try readOpenSSHString(bytes: bytes, offset: &offset)  // kdfoptions
        guard offset + 4 <= bytes.count else {
            throw SSHError.keyParsingFailed("Truncated key data")
        }
        offset += 4  // number of keys
        let publicBlob = try readOpenSSHString(bytes: bytes, offset: &offset)
        var blobOffset = 0
        let name = try readOpenSSHString(bytes: publicBlob, offset: &blobOffset)
        switch String(decoding: name, as: UTF8.self) {
        case "ssh-ed25519": return .ed25519
        case "ssh-rsa": return .rsa
        case let other: return .unknown(other)
        }
    }

    /// Parses an OpenSSH Ed25519 private key and returns a Curve25519.Signing.PrivateKey.
    /// OpenSSH format: "openssh-key-v1\0" + cipher + kdf + keys...
    private static func parseOpenSSHEd25519(_ data: Data) throws -> Curve25519.Signing.PrivateKey {
        let bytes = Array(data)
        var offset = 0

        // Verify magic: "openssh-key-v1\0"
        let magic = "openssh-key-v1\0"
        let magicBytes = Array(magic.utf8)
        guard bytes.count > magicBytes.count,
            Array(bytes[0..<magicBytes.count]) == magicBytes
        else {
            throw SSHError.keyParsingFailed("Invalid OpenSSH key magic")
        }
        offset = magicBytes.count

        // Skip ciphername (string)
        _ = try readOpenSSHString(bytes: bytes, offset: &offset)
        // Skip kdfname (string)
        _ = try readOpenSSHString(bytes: bytes, offset: &offset)
        // Skip kdfoptions (string)
        _ = try readOpenSSHString(bytes: bytes, offset: &offset)

        // Number of keys (uint32)
        guard offset + 4 <= bytes.count else {
            throw SSHError.keyParsingFailed("Truncated key data")
        }
        offset += 4  // skip number of keys

        // Skip public key blob (string)
        _ = try readOpenSSHString(bytes: bytes, offset: &offset)

        // Private key section (string containing the actual key data)
        let privateSection = try readOpenSSHString(bytes: bytes, offset: &offset)
        var privOffset = 0

        // Two uint32 check integers (must match)
        guard privateSection.count >= 8 else {
            throw SSHError.keyParsingFailed("Private section too short")
        }
        let check1 = readUInt32(privateSection, offset: &privOffset)
        let check2 = readUInt32(privateSection, offset: &privOffset)
        guard check1 == check2 else {
            throw SSHError.keyParsingFailed(
                "Check integers mismatch — key may be encrypted. Encrypted keys are not supported.")
        }

        // Key type string (e.g. "ssh-ed25519")
        _ = try readOpenSSHString(bytes: privateSection, offset: &privOffset)

        // Ed25519 public key (32 bytes, as a string)
        _ = try readOpenSSHString(bytes: privateSection, offset: &privOffset)

        // Ed25519 private key (64 bytes: 32-byte seed + 32-byte public key)
        let privKeyData = try readOpenSSHString(bytes: privateSection, offset: &privOffset)
        guard privKeyData.count == 64 else {
            throw SSHError.keyParsingFailed("Ed25519 private key should be 64 bytes, got \(privKeyData.count)")
        }

        // The first 32 bytes are the seed (actual private key)
        let seed = Array(privKeyData[0..<32])
        return try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
    }

    /// Reads an OpenSSH "string" (uint32 length + data)
    private static func readOpenSSHString(bytes: [UInt8], offset: inout Int) throws -> [UInt8] {
        guard offset + 4 <= bytes.count else {
            throw SSHError.keyParsingFailed("Truncated string length")
        }
        var lenOffset = offset
        let length = Int(readUInt32(bytes, offset: &lenOffset))
        offset = lenOffset
        guard offset + length <= bytes.count else {
            throw SSHError.keyParsingFailed("String data exceeds buffer (length=\(length))")
        }
        let data = Array(bytes[offset..<(offset + length)])
        offset += length
        return data
    }

    /// Reads a big-endian uint32
    private static func readUInt32(_ bytes: [UInt8], offset: inout Int) -> UInt32 {
        let value =
            UInt32(bytes[offset]) << 24
            | UInt32(bytes[offset + 1]) << 16
            | UInt32(bytes[offset + 2]) << 8
            | UInt32(bytes[offset + 3])
        offset += 4
        return value
    }

    /// Strips PEM headers/footers and base64-decodes to raw DER bytes
    private static func pemToDER(_ pem: String) throws -> Data {
        let lines = pem.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.hasPrefix("-----") && !$0.isEmpty }
        let base64 = lines.joined()
        guard let data = Data(base64Encoded: base64) else {
            throw SSHError.keyParsingFailed("Invalid base64 encoding in PEM key")
        }
        return data
    }

    /// Parses a PKCS#1 DER-encoded RSA private key and extracts modulus, publicExponent, privateExponent.
    /// PKCS#1 RSAPrivateKey ::= SEQUENCE { version, modulus, publicExponent, privateExponent, ... }
    private static func parseRSAPKCS1DER(_ data: Data) throws -> Insecure.RSA.PrivateKey {
        let bytes = Array(data)
        var offset = 0

        // Parse outer SEQUENCE
        guard offset < bytes.count, bytes[offset] == 0x30 else {
            throw SSHError.keyParsingFailed("Expected SEQUENCE tag")
        }
        offset += 1
        _ = try readDERLength(bytes: bytes, offset: &offset)

        // Skip version INTEGER (should be 0)
        let _ = try readDERInteger(bytes: bytes, offset: &offset)

        // Read modulus (n)
        let modulusBytes = try readDERInteger(bytes: bytes, offset: &offset)

        // Read publicExponent (e)
        let pubExpBytes = try readDERInteger(bytes: bytes, offset: &offset)

        // Read privateExponent (d)
        let privExpBytes = try readDERInteger(bytes: bytes, offset: &offset)

        // Create BIGNUMs from raw bytes
        let modulus = CCryptoBoringSSL_BN_bin2bn(modulusBytes, modulusBytes.count, nil)!
        let publicExponent = CCryptoBoringSSL_BN_bin2bn(pubExpBytes, pubExpBytes.count, nil)!
        let privateExponent = CCryptoBoringSSL_BN_bin2bn(privExpBytes, privExpBytes.count, nil)!

        return Insecure.RSA.PrivateKey(
            privateExponent: privateExponent,
            publicExponent: publicExponent,
            modulus: modulus
        )
    }

    /// Reads a DER length field
    private static func readDERLength(bytes: [UInt8], offset: inout Int) throws -> Int {
        guard offset < bytes.count else {
            throw SSHError.keyParsingFailed("Unexpected end of DER data")
        }
        let first = bytes[offset]
        offset += 1

        if first < 0x80 {
            return Int(first)
        }

        let numLengthBytes = Int(first & 0x7F)
        guard numLengthBytes > 0, offset + numLengthBytes <= bytes.count else {
            throw SSHError.keyParsingFailed("Invalid DER length encoding")
        }

        var length = 0
        for i in 0..<numLengthBytes {
            length = (length << 8) | Int(bytes[offset + i])
        }
        offset += numLengthBytes
        return length
    }

    /// Reads a DER INTEGER and returns the raw unsigned bytes (leading zero stripped)
    private static func readDERInteger(bytes: [UInt8], offset: inout Int) throws -> [UInt8] {
        guard offset < bytes.count, bytes[offset] == 0x02 else {
            throw SSHError.keyParsingFailed("Expected INTEGER tag")
        }
        offset += 1

        let length = try readDERLength(bytes: bytes, offset: &offset)
        guard offset + length <= bytes.count else {
            throw SSHError.keyParsingFailed("INTEGER exceeds available data")
        }

        var intBytes = Array(bytes[offset..<(offset + length)])
        offset += length

        // Strip leading zero byte used for positive sign in ASN.1
        if intBytes.first == 0x00 && intBytes.count > 1 {
            intBytes.removeFirst()
        }

        return intBytes
    }

    // MARK: - Cleanup

    deinit {
        shellTask?.cancel()
    }
}
