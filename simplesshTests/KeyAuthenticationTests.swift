//
//  KeyAuthenticationTests.swift
//  simplesshTests
//
//  Signs in to a real SSH server on localhost with each kind of key. The server
//  checks the signature before it accepts the login.
//

import CryptoKit
import Foundation
import NIOSSH
import SwiftUI
import Testing

@testable import simplessh

@Suite(.timeLimit(.minutes(1)))
struct KeyAuthenticationTests {

    private let manager = SSHManager(
        renderTheme: TerminalRenderTheme(
            foreground: .white, background: .black,
            font: .system(size: 12), boldFont: .system(size: 12).bold()))
    private let store = InMemoryKeyStore()
    private let hostKey = NIOSSHPrivateKey(ed25519Key: .init())

    /// A host that already trusts the server and signs in with `key`.
    private func host(port: Int, key: StoredSSHKey) -> SSHConnection {
        let connection = SSHConnection(
            name: "test", serverIP: "127.0.0.1", username: "nobody", port: port, requiresBiometric: false)
        connection.trust(HostKey(hostKey.publicKey))
        store.storeSSHKey(key, for: connection.id.uuidString, requireBiometric: false)
        return connection
    }

    private static let encryption = TestKeys.Encryption()

    @Test(arguments: [
        TestKeys.opensshEd25519(.init(), encryption: encryption),
        TestKeys.opensshECDSA(P256.Signing.PrivateKey()),
        TestKeys.opensshECDSA(P384.Signing.PrivateKey()),
        TestKeys.opensshECDSA(P521.Signing.PrivateKey()),
        TestKeys.opensshECDSA(P256.Signing.PrivateKey(), encryption: encryption),
    ])
    func signsIn(_ text: String) async throws {
        let server = try await TestSSHServer(hostKey: hostKey)
        let key = StoredSSHKey(text, passphrase: Self.encryption.passphrase)
        try await manager.connect(to: host(port: server.port, key: key), keyStore: store)
        #expect(manager.isConnected)
        #expect(server.authenticationRequests > 0)
        manager.disconnect()
        try await server.close()
    }

    @Test func aProtectedKeyStoredWithoutItsPassphraseIsExplained() async throws {
        // Earlier versions could save such a host
        let server = try await TestSSHServer(hostKey: hostKey)
        let key = StoredSSHKey(TestKeys.opensshEd25519(.init(), encryption: Self.encryption))
        do {
            try await manager.connect(to: host(port: server.port, key: key), keyStore: store)
            Issue.record("connected")
        } catch {
            #expect(error.localizedDescription.contains("protected by a passphrase"))
        }
        #expect(server.authenticationRequests == 0)
        try await server.close()
    }

    @Test func disconnectingWhileTheKeyIsReadEndsTheAttempt() async throws {
        let server = try await TestSSHServer(hostKey: hostKey)
        let slow = TestKeys.Encryption(rounds: 200)
        let key = StoredSSHKey(
            TestKeys.opensshEd25519(.init(), encryption: slow), passphrase: slow.passphrase)
        let connection = host(port: server.port, key: key)
        let attempt = Task { try await manager.connect(to: connection, keyStore: store) }
        try await Task.sleep(for: .milliseconds(20))
        manager.disconnect()
        await #expect(throws: SSHManager.SSHError.self) { try await attempt.value }
        #expect(!manager.isConnected)
        #expect(manager.statusMessage == "Disconnected")
        #expect(server.authenticationRequests == 0)
        try await server.close()
    }
}
