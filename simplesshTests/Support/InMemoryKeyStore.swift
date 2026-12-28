//
//  InMemoryKeyStore.swift
//  simplesshTests
//
//  A `KeyStore` that keeps keys in a dictionary for the duration of a test.
//

@testable import simplessh

final class InMemoryKeyStore: KeyStore {
    private(set) var keys: [String: StoredSSHKey] = [:]
    private(set) var biometricFlags: [String: Bool] = [:]

    /// Makes storing fail, as the Keychain can.
    var refusesKeys = false

    /// The reason given with each retrieval, nil where the user was not asked.
    private(set) var retrievals: [String?] = []

    /// Runs while the user would be looking at the Face ID prompt.
    var whileAuthenticating: (() async -> Void)?

    /// Answers the prompt as a user who cancels it.
    var refusesAuthentication = false

    @discardableResult
    func storeSSHKey(_ key: StoredSSHKey, for identifier: String, requireBiometric: Bool) -> Bool {
        guard !refusesKeys else { return false }
        keys[identifier] = key
        biometricFlags[identifier] = requireBiometric
        return true
    }

    func retrieveSSHKey(for identifier: String, authenticating reason: String?) async throws -> StoredSSHKey {
        retrievals.append(reason)
        await whileAuthenticating?()
        if refusesAuthentication { throw KeyStoreError.notAuthenticated }
        guard let key = keys[identifier] else { throw KeyStoreError.notFound }
        return key
    }

    @discardableResult
    func deleteSSHKey(for identifier: String) -> Bool {
        keys.removeValue(forKey: identifier)
        biometricFlags.removeValue(forKey: identifier)
        return true
    }
}
