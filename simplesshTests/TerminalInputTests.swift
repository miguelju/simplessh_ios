//
//  TerminalInputTests.swift
//  simplesshTests
//
//  What is typed must reach the shell complete and in order. SSHManager runs
//  against a real SSH server on localhost whose shell records its input.
//

import CryptoKit
import Foundation
import NIOSSH
import SwiftUI
import Testing

@testable import simplessh

@Suite(.timeLimit(.minutes(1)))
struct TerminalInputTests {

    private let manager = SSHManager(
        renderTheme: TerminalRenderTheme(
            foreground: .white, background: .black,
            font: .system(size: 12), boldFont: .system(size: 12).bold()))
    private let store = InMemoryKeyStore()

    /// A server and a host that already trusts its key.
    private func makeServer() async throws -> (TestSSHServer, SSHConnection) {
        let hostKey = NIOSSHPrivateKey(ed25519Key: .init())
        let server = try await TestSSHServer(hostKey: hostKey)
        let connection = SSHConnection(
            name: "test", serverIP: "127.0.0.1", username: "nobody", port: server.port, requiresBiometric: false)
        connection.trust(HostKey(hostKey.publicKey))
        store.storeSSHKey(
            .init(TestKeys.opensshEd25519(Curve25519.Signing.PrivateKey())),
            for: connection.id.uuidString, requireBiometric: false)
        return (server, connection)
    }

    private func connectAndWaitForShell(_ connection: SSHConnection) async throws {
        try await manager.connect(to: connection, keyStore: store)
        while !manager.terminal.lineText(0).contains(TestSSHServer.shellGreeting) {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Waits until a session has received `count` bytes, then returns them.
    private func input(_ server: TestSSHServer, session: Int = 0, count: Int) async throws -> [UInt8] {
        while server.shellInput.count <= session || server.shellInput[session].count < count {
            try await Task.sleep(for: .milliseconds(5))
        }
        return server.shellInput[session]
    }

    @Test func fastTypingArrivesInOrder() async throws {
        let (server, connection) = try await makeServer()
        try await connectAndWaitForShell(connection)

        let typed = (0..<1000).map { UInt8(ascii: "a") + UInt8($0 % 26) }
        for byte in typed { manager.send(Data([byte])) }

        #expect(try await input(server, count: typed.count) == typed)
        manager.disconnect()
        try await server.close()
    }

    @Test func inputTypedBeforeTheShellOpensIsDelivered() async throws {
        let (server, connection) = try await makeServer()
        try await manager.connect(to: connection, keyStore: store)
        manager.send(Data("early".utf8))

        #expect(try await input(server, count: 5) == Array("early".utf8))
        manager.disconnect()
        try await server.close()
    }

    @Test func queryRepliesKeepTheirPlaceAmongTheKeys() async throws {
        let (server, connection) = try await makeServer()
        try await connectAndWaitForShell(connection)

        manager.send(Data("a".utf8))
        server.print("\u{1B}[5n")  // device status query; the reply is ESC [ 0 n
        let reply = Array("\u{1B}[0n".utf8)
        #expect(try await input(server, count: 1 + reply.count) == Array("a".utf8) + reply)
        manager.send(Data("b".utf8))
        #expect(try await input(server, count: 2 + reply.count) == Array("a".utf8) + reply + Array("b".utf8))
        manager.disconnect()
        try await server.close()
    }

    @Test func inputWhileDisconnectedDoesNotReachTheNextSession() async throws {
        let (server, connection) = try await makeServer()
        try await connectAndWaitForShell(connection)
        manager.send(Data("1".utf8))
        #expect(try await input(server, count: 1) == Array("1".utf8))

        manager.disconnect()
        manager.send(Data("lost".utf8))
        try await connectAndWaitForShell(connection)
        manager.send(Data("2".utf8))

        #expect(try await input(server, session: 1, count: 1) == Array("2".utf8))
        #expect(server.shellInput[0] == Array("1".utf8))
        // The first session's disconnect callback must not end the second.
        try await Task.sleep(for: .milliseconds(200))
        #expect(manager.isConnected)
        manager.disconnect()
        try await server.close()
    }
}
