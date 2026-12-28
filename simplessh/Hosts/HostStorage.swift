//
//  HostStorage.swift
//  simplessh
//
//  A host is two records: its details in SwiftData and its private key in the
//  key store. These operations change both and write to disk before they
//  return. Relying on SwiftData's autosave left a window in which the app
//  could be killed with the key stored and the host lost.
//

import Foundation
import SwiftData

enum HostStorageError: LocalizedError {
    /// The key store refused the private key. Nothing was changed.
    case keyNotStored
    /// The host's details could not be written to disk.
    case hostNotSaved(any Error)

    var errorDescription: String? {
        switch self {
        case .keyNotStored:
            return "Failed to store SSH key securely. Please try again."
        case .hostNotSaved(let error):
            return "The host could not be saved: \(error.localizedDescription)"
        }
    }
}

extension ModelContext {
    /// Saves a new host and its private key: both, or neither.
    func addHost(_ connection: SSHConnection, key: StoredSSHKey, keyStore: any KeyStore) throws {
        let identifier = connection.id.uuidString
        guard keyStore.storeSSHKey(key, for: identifier, requireBiometric: connection.requiresBiometric) else {
            throw HostStorageError.keyNotStored
        }
        insert(connection)
        do {
            try save()
        } catch {
            undoChanges()
            keyStore.deleteSSHKey(for: identifier)
            throw HostStorageError.hostNotSaved(error)
        }
    }

    /// Applies `changes` to a saved host and writes them. A nil `key` keeps the
    /// stored one. If the write fails the details are put back, but a key that
    /// was replaced stays replaced: the old one is gone.
    func updateHost(
        _ connection: SSHConnection, key: StoredSSHKey?, keyStore: any KeyStore, changes: (SSHConnection) -> Void
    ) throws {
        changes(connection)
        if let key {
            guard
                keyStore.storeSSHKey(
                    key, for: connection.id.uuidString, requireBiometric: connection.requiresBiometric)
            else {
                undoChanges()
                throw HostStorageError.keyNotStored
            }
        }
        do {
            try save()
        } catch {
            undoChanges()
            throw HostStorageError.hostNotSaved(error)
        }
    }

    /// Deletes a host, then its private key. If the host cannot be deleted it
    /// stays, with its key.
    func deleteHost(_ connection: SSHConnection, keyStore: any KeyStore) throws {
        let identifier = connection.id.uuidString
        delete(connection)
        do {
            try save()
        } catch {
            undoChanges()
            throw HostStorageError.hostNotSaved(error)
        }
        keyStore.deleteSSHKey(for: identifier)
    }

    /// Drops every unsaved change. On iOS 26 `rollback()` alone leaves the
    /// changed values in place, and the next fetch still returns a host that was
    /// not added or misses one that was not deleted. Only that fetch brings the
    /// context back to what is on disk, so it is made here. iOS 27 does not need it.
    private func undoChanges() {
        rollback()
        _ = try? fetch(FetchDescriptor<SSHConnection>())
    }
}
