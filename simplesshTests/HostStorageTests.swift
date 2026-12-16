//
//  HostStorageTests.swift
//  simplesshTests
//
//  Adding, changing and deleting a host reach the disk before the call
//  returns. Each test reads the store back through a second container on the
//  same file, which sees only what was written: the app being killed at that
//  moment would leave exactly this.
//

import Foundation
import SwiftData
import Testing

@testable import simplessh

final class HostStorageTests {

    private let directory: URL
    private let store = InMemoryKeyStore()

    /// SwiftData traps when a context or a model outlives its container.
    private var containers: [ModelContainer] = []

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "HostStorageTests-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    private func open(allowsSave: Bool = true) throws -> ModelContainer {
        let configuration = ModelConfiguration(url: directory.appending(path: "hosts.store"), allowsSave: allowsSave)
        let container = try ModelContainer(for: SSHConnection.self, configurations: configuration)
        containers.append(container)
        return container
    }

    private func hostsOnDisk() throws -> [SSHConnection] {
        try open(allowsSave: false).mainContext.fetch(FetchDescriptor<SSHConnection>())
    }

    private func host(_ name: String = "test") -> SSHConnection {
        SSHConnection(name: name, serverIP: "192.0.2.1", username: "nobody")
    }

    // MARK: - On disk when the call returns

    @Test func addingAHostWritesItAndItsKey() throws {
        let container = try open()
        let connection = host()
        try container.mainContext.addHost(connection, key: .init("key"), keyStore: store)
        #expect(try hostsOnDisk().map(\.id) == [connection.id])
        #expect(store.keys == [connection.id.uuidString: .init("key")])
        #expect(store.biometricFlags == [connection.id.uuidString: true])
    }

    @Test func changingAHostWritesItAndKeepsTheKey() throws {
        let container = try open()
        let connection = host()
        try container.mainContext.addHost(connection, key: .init("key"), keyStore: store)
        try container.mainContext.updateHost(connection, key: nil, keyStore: store) { $0.name = "renamed" }
        #expect(try hostsOnDisk().map(\.name) == ["renamed"])
        #expect(store.keys == [connection.id.uuidString: .init("key")])
    }

    @Test func changingAHostCanReplaceTheKey() throws {
        let container = try open()
        let connection = host()
        try container.mainContext.addHost(connection, key: .init("key"), keyStore: store)
        try container.mainContext.updateHost(connection, key: .init("new"), keyStore: store) {
            $0.requiresBiometric = false
        }
        #expect(store.keys == [connection.id.uuidString: .init("new")])
        #expect(store.biometricFlags == [connection.id.uuidString: false])
    }

    @Test func deletingAHostRemovesItAndItsKey() throws {
        let container = try open()
        let (kept, deleted) = (host("kept"), host("deleted"))
        try container.mainContext.addHost(kept, key: .init("a"), keyStore: store)
        try container.mainContext.addHost(deleted, key: .init("b"), keyStore: store)
        try container.mainContext.deleteHost(deleted, keyStore: store)
        #expect(try hostsOnDisk().map(\.name) == ["kept"])
        #expect(store.keys == [kept.id.uuidString: .init("a")])
    }

    // MARK: - Failures

    @Test func aHostThatCannotBeSavedLeavesNoKey() throws {
        _ = try open()  // a read-only store has to exist already
        let readOnly = try open(allowsSave: false)
        #expect(throws: HostStorageError.self) {
            try readOnly.mainContext.addHost(host(), key: .init("key"), keyStore: store)
        }
        #expect(store.keys.isEmpty)
        #expect(try readOnly.mainContext.fetch(FetchDescriptor<SSHConnection>()).isEmpty)
    }

    @Test func aHostWhoseKeyCannotBeStoredIsNotAdded() throws {
        let container = try open()
        store.refusesKeys = true
        #expect(throws: HostStorageError.self) {
            try container.mainContext.addHost(host(), key: .init("key"), keyStore: store)
        }
        #expect(try container.mainContext.fetch(FetchDescriptor<SSHConnection>()).isEmpty)
    }

    @Test func aHostWhoseNewKeyCannotBeStoredIsNotChanged() throws {
        let container = try open()
        let connection = host()
        try container.mainContext.addHost(connection, key: .init("key"), keyStore: store)
        store.refusesKeys = true
        #expect(throws: HostStorageError.self) {
            try container.mainContext.updateHost(connection, key: .init("new"), keyStore: store) { $0.name = "renamed" }
        }
        #expect(connection.name == "test")
        #expect(store.keys == [connection.id.uuidString: .init("key")])
    }

    @Test func aHostThatCannotBeDeletedKeepsItsKey() throws {
        let connection = host()
        let identifier = connection.id.uuidString
        try open().mainContext.addHost(connection, key: .init("key"), keyStore: store)
        let readOnly = try open(allowsSave: false)
        let stored = try #require(try readOnly.mainContext.fetch(FetchDescriptor<SSHConnection>()).first)
        #expect(throws: HostStorageError.self) {
            try readOnly.mainContext.deleteHost(stored, keyStore: store)
        }
        #expect(store.keys == [identifier: .init("key")])
        #expect(try readOnly.mainContext.fetch(FetchDescriptor<SSHConnection>()).map(\.name) == ["test"])
    }
}
