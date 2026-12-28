//
//  SSHManagerTests.swift
//  simplesshTests
//
//  SSHManager with an injected key store and render theme. No real server:
//  the connect tests stop at key retrieval, key parsing, or a refused TCP
//  connection to localhost.
//

import CryptoKit
import Foundation
import SwiftUI
import Testing

@testable import simplessh

struct SSHManagerTests {

    private let theme = TerminalRenderTheme(
        foreground: .white, background: .black,
        font: .system(size: 12), boldFont: .system(size: 12).bold())

    private func host(port: Int = 22, requiresBiometric: Bool = false) -> SSHConnection {
        SSHConnection(
            name: "test", serverIP: "127.0.0.1", username: "nobody", port: port,
            requiresBiometric: requiresBiometric)
    }

    private func connectError(
        _ manager: SSHManager, _ connection: SSHConnection,
        _ store: KeyStore
    ) async -> SSHManager.SSHError? {
        do {
            try await manager.connect(to: connection, keyStore: store)
            return nil
        } catch let error as SSHManager.SSHError {
            return error
        } catch {
            Issue.record("unexpected error type: \(error)")
            return nil
        }
    }

    // MARK: - Key store seam

    @Test func connectFailsWhenTheStoreHasNoKey() async {
        let manager = SSHManager(renderTheme: theme)
        let store = InMemoryKeyStore()
        let error = await connectError(manager, host(), store)
        guard case .keyUnavailable(let reason)? = error else {
            Issue.record("expected keyUnavailable, got \(String(describing: error))")
            return
        }
        #expect(reason.contains("No key found"))
        #expect(manager.statusMessage == "Failed to retrieve SSH key")
        #expect(!manager.isConnected)
        #expect(manager.lastError != nil)
    }

    @Test func connectFailsWhenTheStoredKeyIsInvalid() async {
        let manager = SSHManager(renderTheme: theme)
        let store = InMemoryKeyStore()
        let connection = host()
        store.storeSSHKey(.init("not a key"), for: connection.id.uuidString, requireBiometric: false)
        let error = await connectError(manager, connection, store)
        guard case .keyParsingFailed(let reason)? = error else {
            Issue.record("expected keyParsingFailed, got \(String(describing: error))")
            return
        }
        #expect(reason.contains("Unsupported key format"))
        #expect(manager.statusMessage == "The SSH key could not be read")
    }

    @Test func connectReadsTheKeyFromTheInjectedStoreAndReachesTheTransport() async {
        // Port 1 on localhost has no listener, so a valid key gets the manager
        // past retrieval and parsing to a refused TCP connection.
        let manager = SSHManager(renderTheme: theme)
        let store = InMemoryKeyStore()
        let connection = host(port: 1)
        store.storeSSHKey(
            .init(TestKeys.opensshEd25519(Curve25519.Signing.PrivateKey())),
            for: connection.id.uuidString, requireBiometric: false)
        let error = await connectError(manager, connection, store)
        guard case .connectionFailed? = error else {
            Issue.record("expected connectionFailed, got \(String(describing: error))")
            return
        }
        #expect(manager.statusMessage == "Connection failed")
        #expect(!manager.isConnected)
    }

    // MARK: - Face ID

    /// Port 1 has no listener: the attempt gets past the key and no further.
    @Test(arguments: [true, false])
    func connectAsksOnceAndOnlyIfTheHostRequiresIt(requiresBiometric: Bool) async {
        let store = InMemoryKeyStore()
        let connection = host(port: 1, requiresBiometric: requiresBiometric)
        // Stored without protection, as for a host whose switch was turned on later
        store.storeSSHKey(
            .init(TestKeys.opensshEd25519(Curve25519.Signing.PrivateKey())),
            for: connection.id.uuidString, requireBiometric: false)
        _ = await connectError(SSHManager(renderTheme: theme), connection, store)
        #expect(store.retrievals == [requiresBiometric ? "Authenticate to access SSH key for test" : nil])
    }

    @Test func cancellingFaceIDEndsTheAttemptWithAReason() async {
        let manager = SSHManager(renderTheme: theme)
        let store = InMemoryKeyStore()
        let connection = host(port: 1, requiresBiometric: true)
        store.storeSSHKey(.init("key"), for: connection.id.uuidString, requireBiometric: true)
        store.refusesAuthentication = true
        let error = await connectError(manager, connection, store)
        #expect(error?.localizedDescription == "Authentication required to access SSH key")
        #expect(manager.statusMessage == "Failed to retrieve SSH key")
        #expect(!manager.isConnected)
    }

    @Test func disconnectingDuringFaceIDEndsTheAttempt() async {
        let manager = SSHManager(renderTheme: theme)
        let store = InMemoryKeyStore()
        let connection = host(port: 1, requiresBiometric: true)
        store.storeSSHKey(
            .init(TestKeys.opensshEd25519(Curve25519.Signing.PrivateKey())),
            for: connection.id.uuidString, requireBiometric: true)
        store.whileAuthenticating = { manager.disconnect() }
        let error = await connectError(manager, connection, store)
        #expect(error?.localizedDescription.contains("cancelled") == true)
        #expect(manager.statusMessage == "Disconnected")
    }

    // MARK: - Render theme seam

    @Test func changingTheRenderThemeReRendersWithTheNewFonts() async throws {
        let manager = SSHManager(renderTheme: theme)
        manager.terminal.feed("prompt$ ")
        var bigger = theme
        bigger.font = .system(size: 20)
        bigger.boldFont = .system(size: 20).bold()
        let before = manager.outputVersion
        manager.renderTheme = bigger
        try await Task.sleep(for: .milliseconds(50))  // one coalesced render hop
        #expect(manager.outputVersion == before + 1)
        #expect(manager.renderedScreen.runs.first?.font == bigger.font)
        #expect(String(manager.renderedScreen.characters) == "prompt$")
    }

    @Test func settingAnEqualThemeDoesNotRender() async throws {
        let manager = SSHManager(renderTheme: theme)
        let before = manager.outputVersion
        manager.renderTheme = theme
        try await Task.sleep(for: .milliseconds(50))
        #expect(manager.outputVersion == before)
    }
}
