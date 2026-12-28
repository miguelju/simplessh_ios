//
//  KeyStore.swift
//  simplessh
//
//  The seam between the app and wherever private keys live. Production uses
//  the Keychain (`KeychainManager`); the unit tests use an in-memory store.
//  Keys are addressed by the host's UUID string.
//

import Security
import SwiftUI

/// Why a stored key could not be read.
enum KeyStoreError: LocalizedError {
    case notFound
    /// Face ID or the passcode was cancelled, failed or is not available.
    case notAuthenticated
    /// Any other Keychain error.
    case unreadable(OSStatus)

    var errorDescription: String? {
        switch self {
        case .notFound:
            return "No key found for this host"
        case .notAuthenticated:
            return "Authentication required to access SSH key"
        case .unreadable(let status):
            let reason = SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
            return "The Keychain could not read the key: \(reason)"
        }
    }
}

protocol KeyStore: AnyObject {
    /// Stores `key` under `identifier`, replacing any existing key.
    @discardableResult
    func storeSSHKey(_ key: StoredSSHKey, for identifier: String, requireBiometric: Bool) -> Bool

    /// Returns the key stored under `identifier`. With a `reason`, the user is
    /// first asked for Face ID or the passcode, with that text, and the same
    /// authentication opens the stored key: one prompt for both.
    /// - Throws: `KeyStoreError`
    func retrieveSSHKey(for identifier: String, authenticating reason: String?) async throws -> StoredSSHKey

    /// Removes the key under `identifier`. Succeeds when there was none.
    @discardableResult
    func deleteSSHKey(for identifier: String) -> Bool
}

extension KeychainManager: KeyStore {}

extension EnvironmentValues {
    /// The key store views read and write. Defaults to the Keychain; previews
    /// and tests inject their own.
    @Entry var keyStore: any KeyStore = KeychainManager.shared
}
