//
//  HostKeyTests.swift
//  simplesshTests
//
//  The host key value type and the per-host saved key.
//

import Foundation
import NIOSSH
import SwiftData
import Testing

@testable import simplessh

struct HostKeyTests {

    /// Public keys and the fingerprints `ssh-keygen -lf` printed for them. The
    /// private halves were deleted when these were generated.
    nonisolated struct Vector: Sendable {
        let line: String
        let fingerprint: String
        let algorithm: String
        let typeName: String
    }

    nonisolated static let vectors = [
        Vector(
            line: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOcJlB9GL1oH8NmlkykdpUOXdSK8yCYrdDYu9AtE5jMZ",
            fingerprint: "SHA256:nOQT+bzbhbkfqX79gb2Cg4r6g33+bfQ5gj6R59AlkKY",
            algorithm: "ssh-ed25519", typeName: "ED25519"),
        Vector(
            line:
                "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBMHnsY1n49z8Hv+YJxZ5XKVUhIT+nWsjVE/qVuwru1oEFyrwlXqFQBJukFC5qniHf/SKnq4q8t4yvAdi+LJxbH4=",
            fingerprint: "SHA256:LerLwE4DjMfRnttYxPhDjp28zQqnBzD1mTeB4LVsnGU",
            algorithm: "ecdsa-sha2-nistp256", typeName: "ECDSA P-256"),
        Vector(
            line:
                "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBMHa4OR36I3cJfn5dTv2/M+xtqAFOogMonOl4GyuWHkYPkrfgYlq21qZZxfxJQFvMZxhOmE0Ucb1oDIyoKw/RTdcOBCnzrWQGY3uuBoSExUXyOpDQiL8GNbbXKGsphgZ2A==",
            fingerprint: "SHA256:nLm6fQm/PwCGE+fXPtQGbZwUVDnTSFWAJYhb2N3RCd4",
            algorithm: "ecdsa-sha2-nistp384", typeName: "ECDSA P-384"),
        Vector(
            line:
                "ecdsa-sha2-nistp521 AAAAE2VjZHNhLXNoYTItbmlzdHA1MjEAAAAIbmlzdHA1MjEAAACFBAD464sV0SxK0Ha0iXMhvRABQ+tQ89hpCF3av9fsq9yR4jPwvfktRaqwKJv4WxGFjE0NWgJc5s5Xc75XwMC33FnkaQHA6XIiqa+L+H0n1PAmWIuWPVcijn6dNJLZ9/cVcLfW3a2FX04UR8eV0eROlcVd7kW377SPGS6McVpGRCjTF98zLQ==",
            fingerprint: "SHA256:Y42kze12U7JnB86N/yXL81WhpElguQ5RG46W5dfJV08",
            algorithm: "ecdsa-sha2-nistp521", typeName: "ECDSA P-521"),
    ]

    @Test(arguments: vectors) func fingerprintMatchesSSHKeygen(_ vector: Vector) throws {
        let key = HostKey(try NIOSSHPublicKey(openSSHPublicKey: vector.line))
        #expect(key.fingerprint == vector.fingerprint)
        #expect(key.algorithm == vector.algorithm)
        #expect(key.typeName == vector.typeName)
        // The blob is what OpenSSH base64-encodes, byte for byte.
        #expect(key.blob.base64EncodedString() == vector.line.split(separator: " ")[1])
    }

    @Test func theServerCommandNamesTheDefaultKeyFile() throws {
        let commands = try Self.vectors.map {
            HostKey(try NIOSSHPublicKey(openSSHPublicKey: $0.line)).serverFingerprintCommand
        }
        #expect(commands.first == "ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub")
        #expect(commands.dropFirst().allSatisfy { $0 == "ssh-keygen -lf /etc/ssh/ssh_host_ecdsa_key.pub" })
    }

    @Test(arguments: [Data(), Data([0, 0]), Data([0, 0, 0, 0]), Data([0xFF, 0xFF, 0xFF, 0xFF, 0x61])])
    func aDamagedBlobHasNoTypeAndDoesNotCrash(_ blob: Data) {
        let key = HostKey(blob: blob)
        #expect(key.algorithm == nil)
        #expect(key.typeName == "Unknown")
        #expect(key.serverFingerprintCommand == nil)
        #expect(key.fingerprint.hasPrefix("SHA256:"))
    }

    // MARK: - Saved with the host

    private let key = HostKey(blob: Data([1, 2, 3]))

    private func host() -> SSHConnection {
        SSHConnection(name: "test", serverIP: "192.0.2.1", username: "nobody")
    }

    @Test func aNewHostHasNoTrustedKey() {
        #expect(host().trustedHostKey == nil)
    }

    @Test func trustIsWrittenToTheStore() throws {
        let container = try ModelContainer(
            for: SSHConnection.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let connection = host()
        container.mainContext.insert(connection)
        connection.trust(key)
        // A second context reads the store, not the object just changed.
        let stored = try ModelContext(container).fetch(FetchDescriptor<SSHConnection>())
        #expect(stored.map(\.trustedHostKey) == [key.blob])
    }

    @Test func changingTheAddressOrPortForgetsTheKey() {
        let moved = host()
        moved.trust(key)
        moved.setEndpoint(serverIP: "192.0.2.2", port: 22)
        #expect(moved.trustedHostKey == nil)
        #expect(moved.serverIP == "192.0.2.2")

        let newPort = host()
        newPort.trust(key)
        newPort.setEndpoint(serverIP: "192.0.2.1", port: 2222)
        #expect(newPort.trustedHostKey == nil)
        #expect(newPort.port == 2222)
    }

    @Test func savingTheSameAddressKeepsTheKey() {
        let connection = host()
        connection.trust(key)
        connection.setEndpoint(serverIP: "192.0.2.1", port: 22)
        #expect(connection.trustedHostKey == key.blob)
    }

    @Test func endpointBracketsIPv6() {
        #expect(host().endpoint == "192.0.2.1:22")
        #expect(SSHConnection(name: "v6", serverIP: "2001:db8::1", username: "u").endpoint == "[2001:db8::1]:22")
    }
}
