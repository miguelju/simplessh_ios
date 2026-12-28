//
//  SSHManager.swift
//  simplessh
//
//  Created by Miguel Jackson on 3/18/26.
//

import Citadel
import Combine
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
        /// The key store did not hand over the key.
        case keyUnavailable(String)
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
                return "The SSH private key could not be used: \(reason)"
            case .keyUnavailable(let reason):
                return reason
            case .networkError(let reason):
                return "Network error: \(reason)"
            case .hostKeyNotTrusted:
                return "The server's host key was not trusted"
            case .hostKeyChanged:
                return "The server's host key has changed. The connection was refused."
            }
        }
    }

    /// Thrown by an attempt that `disconnect()` or a newer attempt ended.
    private static let cancelled = SSHError.connectionFailed("The connection was cancelled")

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

        // Identifies this attempt from here on: `disconnect()` can be called
        // while the user is asked for Face ID or the key is being read.
        let transport = TransportMonitor { [weak self] closed in
            Task { @MainActor [weak self] in self?.transportDidClose(closed) }
        }
        pendingTransport = transport

        // Retrieve the private key, asking for Face ID or the passcode if the
        // host requires it
        let storedKey: StoredSSHKey
        do {
            storedKey = try await keyStore.retrieveSSHKey(
                for: connection.id.uuidString,
                authenticating: connection.requiresBiometric
                    ? "Authenticate to access SSH key for \(connection.name)" : nil)
        } catch {
            guard pendingTransport === transport else { throw Self.cancelled }
            pendingTransport = nil
            let sshError = SSHError.keyUnavailable(error.localizedDescription)
            self.lastError = sshError
            self.statusMessage = "Failed to retrieve SSH key"
            throw sshError
        }
        guard pendingTransport === transport else { throw Self.cancelled }

        // Read the private key
        let privateKey: SSHPrivateKey
        do {
            privateKey = try await SSHPrivateKey.read(storedKey)
        } catch {
            guard pendingTransport === transport else { throw Self.cancelled }
            pendingTransport = nil
            let sshError = SSHError.keyParsingFailed(error.localizedDescription)
            self.lastError = sshError
            self.statusMessage = "The SSH key could not be read"
            throw sshError
        }
        guard pendingTransport === transport else { throw Self.cancelled }

        // Connect to the SSH server
        statusMessage = "Establishing SSH session..."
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
                authenticationMethod: privateKey.authentication(username: connection.username),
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
            case SSHClientError.allAuthenticationOptionsFailed:
                sshError = .authenticationFailed(Self.keyRefused(privateKey))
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
            throw Self.cancelled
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

    /// Why a server may have turned the user's key down.
    private static func keyRefused(_ key: SSHPrivateKey) -> String {
        let reason = "the server did not accept this key for this username."
        guard case .rsa = key else { return reason }
        // Citadel signs RSA logins with SHA-1 (`ssh-rsa`) only
        return reason + " Servers with OpenSSH 8.8 or later refuse RSA keys from this app; use an Ed25519 or ECDSA key."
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

    // MARK: - Cleanup

    deinit {
        shellTask?.cancel()
    }
}
