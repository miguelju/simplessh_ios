//
//  HostKeyVerificationTests.swift
//  simplesshTests
//
//  Trust on first use, end to end: SSHManager connects to a real SSH server on
//  localhost, so the validator runs where it runs in the app, inside key
//  exchange on the connection's event loop.
//

import CryptoKit
import Foundation
import NIOSSH
import SwiftUI
import Testing

@testable import simplessh

@Suite(.timeLimit(.minutes(1)))
struct HostKeyVerificationTests {

    private let manager = SSHManager(
        renderTheme: TerminalRenderTheme(
            foreground: .white, background: .black,
            font: .system(size: 12), boldFont: .system(size: 12).bold()))
    private let store = InMemoryKeyStore()

    private func newHostKey() -> NIOSSHPrivateKey { NIOSSHPrivateKey(ed25519Key: .init()) }

    private func host(port: Int) -> SSHConnection {
        let connection = SSHConnection(
            name: "test", serverIP: "127.0.0.1", username: "nobody", port: port, requiresBiometric: false)
        store.storeSSHKey(
            .init(TestKeys.opensshEd25519(Curve25519.Signing.PrivateKey())),
            for: connection.id.uuidString, requireBiometric: false)
        return connection
    }

    /// Runs `connect` and returns the error it threw, or nil if it connected.
    private func connect(_ connection: SSHConnection) async -> SSHManager.SSHError? {
        do {
            try await manager.connect(to: connection, keyStore: store)
            return nil
        } catch {
            return error as? SSHManager.SSHError
        }
    }

    /// Waits for the manager to publish a first-use prompt.
    private func prompt() async throws -> HostKeyPrompt {
        while manager.hostKeyPrompt == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        return try #require(manager.hostKeyPrompt)
    }

    // MARK: - First use

    @Test func trustingAFirstUseKeySavesItAndConnects() async throws {
        let hostKey = newHostKey()
        let server = try await TestSSHServer(hostKey: hostKey)
        let connection = host(port: server.port)

        async let result = connect(connection)
        let prompt = try await prompt()
        #expect(prompt.offered == HostKey(hostKey.publicKey))
        #expect(prompt.saved == nil)
        #expect(prompt.endpoint == "127.0.0.1:\(server.port)")
        // While the user is deciding: nothing saved, no credentials offered.
        try await Task.sleep(for: .milliseconds(200))
        #expect(connection.trustedHostKey == nil)
        #expect(server.authenticationRequests == 0)
        #expect(!manager.isConnected)

        manager.answerHostKeyPrompt(trust: true)
        #expect(await result == nil)
        #expect(manager.hostKeyPrompt == nil)
        #expect(connection.trustedHostKey == HostKey(hostKey.publicKey).blob)
        #expect(server.authenticationRequests > 0)
        manager.disconnect()
        try await server.close()
    }

    @Test func decliningAFirstUseKeySavesNothingAndOffersNoCredentials() async throws {
        let server = try await TestSSHServer(hostKey: newHostKey())
        let connection = host(port: server.port)

        async let result = connect(connection)
        _ = try await prompt()
        manager.answerHostKeyPrompt(trust: false)
        guard case .hostKeyNotTrusted? = await result else {
            Issue.record("expected hostKeyNotTrusted, got \(String(describing: manager.lastError))")
            return
        }
        #expect(connection.trustedHostKey == nil)
        #expect(server.authenticationRequests == 0)
        #expect(!manager.isConnected)
        try await server.close()
    }

    // MARK: - Saved key

    @Test func aSavedKeyConnectsWithoutAsking() async throws {
        let hostKey = newHostKey()
        let server = try await TestSSHServer(hostKey: hostKey)
        let connection = host(port: server.port)
        connection.trust(HostKey(hostKey.publicKey))

        // An unexpected prompt would leave this waiting until the time limit.
        #expect(await connect(connection) == nil)
        #expect(server.authenticationRequests > 0)
        manager.disconnect()
        try await server.close()
    }

    @Test func aChangedKeyIsRefusedWithoutAskingOrOfferingCredentials() async throws {
        let saved = HostKey(newHostKey().publicKey)
        let hostKey = newHostKey()
        let server = try await TestSSHServer(hostKey: hostKey)
        let connection = host(port: server.port)
        connection.trust(saved)

        guard case .hostKeyChanged(let reportedSaved, let offered)? = await connect(connection) else {
            Issue.record("expected hostKeyChanged, got \(String(describing: manager.lastError))")
            return
        }
        #expect(reportedSaved == saved)
        #expect(offered == HostKey(hostKey.publicKey))
        #expect(connection.trustedHostKey == saved.blob)
        #expect(server.authenticationRequests == 0)
        #expect(manager.hostKeyPrompt == nil)
        #expect(!manager.isConnected)

        // "Replace saved key": the new key, and only it, is accepted.
        connection.trust(offered)
        #expect(await connect(connection) == nil)
        manager.disconnect()
        try await server.close()

        let impostor = try await TestSSHServer(hostKey: newHostKey(), port: server.port)
        guard case .hostKeyChanged? = await connect(connection) else {
            Issue.record("expected hostKeyChanged, got \(String(describing: manager.lastError))")
            return
        }
        try await impostor.close()
    }

    @Test func aKeyOfAnotherTypeIsAChangedKey() async throws {
        let server = try await TestSSHServer(hostKey: NIOSSHPrivateKey(p256Key: .init()))
        let connection = host(port: server.port)
        connection.trust(HostKey(newHostKey().publicKey))
        guard case .hostKeyChanged(let saved, let offered)? = await connect(connection) else {
            Issue.record("expected hostKeyChanged, got \(String(describing: manager.lastError))")
            return
        }
        #expect(saved.typeName == "ED25519")
        #expect(offered.typeName == "ECDSA P-256")
        try await server.close()
    }

    @Test func aDamagedSavedKeyIsRefusedNotReplaced() async throws {
        let server = try await TestSSHServer(hostKey: newHostKey())
        let connection = host(port: server.port)
        connection.trust(HostKey(blob: Data()))
        guard case .hostKeyChanged? = await connect(connection) else {
            Issue.record("expected hostKeyChanged, got \(String(describing: manager.lastError))")
            return
        }
        #expect(connection.trustedHostKey == Data())
        try await server.close()
    }

    // MARK: - The attempt ends while the prompt is open

    @Test func disconnectingWithdrawsThePromptAndEndsTheAttempt() async throws {
        let server = try await TestSSHServer(hostKey: newHostKey())
        let connection = host(port: server.port)
        async let result = connect(connection)
        _ = try await prompt()
        manager.disconnect()
        #expect(manager.hostKeyPrompt == nil)
        #expect(await result != nil)
        // An answer arriving late is ignored.
        manager.answerHostKeyPrompt(trust: true)
        #expect(connection.trustedHostKey == nil)
        #expect(!manager.isConnected)
        try await server.close()
    }

    @Test func theServerHangingUpWithdrawsThePromptAndReportsIt() async throws {
        let relay = try await HangUpRelay(to: TestSSHServer(hostKey: newHostKey()))
        let connection = host(port: relay.port)
        async let result = connect(connection)
        _ = try await prompt()
        try await relay.hangUp()
        guard case .connectionFailed(let reason)? = await result else {
            Issue.record("expected connectionFailed, got \(String(describing: manager.lastError))")
            return
        }
        #expect(reason.contains("closed before login"))
        while manager.hostKeyPrompt != nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(connection.trustedHostKey == nil)
        try await relay.server.close()
    }

    // MARK: - Re-keying

    /// NIOSSH validates the key again on every re-key of a live session.
    @Test func anAcceptedKeyIsNotAskedAboutAgainAndCannotChangeMidSession() async throws {
        let first = HostKey(blob: Data([1]))
        let second = HostKey(blob: Data([2]))
        var asked = 0
        let verifier = HostKeyVerifier(saved: nil, transport: TransportMonitor { _ in }) { _ in
            asked += 1
            return true
        }
        try await verifier.verify(first)
        try await verifier.verify(first)
        #expect(asked == 1)
        await #expect(throws: HostKeyVerifier.Refusal.changed(saved: first, offered: second)) {
            try await verifier.verify(second)
        }
        #expect(asked == 1)
    }
}
