//
//  KeychainManager.swift
//  simplessh
//
//  Created by Miguel Jackson on 3/18/26.
//

import Foundation
import LocalAuthentication
import Security

/// Manager for securely storing and retrieving SSH keys using iOS Keychain
/// Implements biometric authentication for accessing sensitive credentials.
/// The app reaches it through the `KeyStore` protocol (see KeyStore.swift).
class KeychainManager {
    /// Shared singleton instance
    static let shared = KeychainManager()

    /// Private initializer to enforce singleton pattern
    private init() {}

    // MARK: - Keychain Constants

    /// Service identifier for keychain items
    private let service = "com.simplessh.sshkeys"

    /// Access group for keychain sharing (optional)
    private let accessGroup: String? = nil

    // MARK: - SSH Key Storage

    /// Stores an SSH private key securely in the Keychain with biometric protection
    /// - Parameters:
    ///   - key: The private key, with its passphrase if it has one
    ///   - identifier: Unique identifier for this key (typically connection ID)
    ///   - requireBiometric: Whether to require biometric authentication to access the key
    /// - Returns: True if successful, false otherwise
    @discardableResult
    func storeSSHKey(_ key: StoredSSHKey, for identifier: String, requireBiometric: Bool = true) -> Bool {
        guard let keyData = try? key.encoded else {
            return false
        }

        // Create access control for biometric authentication
        var accessControl: SecAccessControl?
        if requireBiometric {
            var error: Unmanaged<CFError>?
            accessControl = SecAccessControlCreateWithFlags(
                kCFAllocatorDefault,
                kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                [.biometryCurrentSet, .or, .devicePasscode],  // Biometry or passcode
                &error
            )

            if let error = error {
                print("Failed to create access control: \(error.takeRetainedValue())")
                return false
            }
        }

        // Delete any existing key first
        deleteSSHKey(for: identifier)

        // Build query dictionary
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: identifier,
            kSecValueData as String: keyData,
            kSecAttrLabel as String: "SSH Private Key",
            kSecAttrDescription as String: "SSH authentication key",
        ]

        // Add access control if biometric is required
        if let accessControl = accessControl {
            query[kSecAttrAccessControl as String] = accessControl
        } else {
            query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        }

        // Add access group if specified
        if let accessGroup = accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }

        // Add to keychain
        let status = SecItemAdd(query as CFDictionary, nil)

        if status == errSecSuccess {
            print("Successfully stored SSH key in Keychain")
            return true
        } else {
            print("Failed to store SSH key: \(status)")
            return false
        }
    }

    /// Retrieves an SSH private key from the Keychain.
    ///
    /// `reason` asks for Face ID or the passcode before the Keychain is read. The
    /// stored item cannot be relied on for that: it keeps the protection it was
    /// stored with, so it has none if the host's switch was turned on later. An
    /// item that is protected accepts the same `LAContext`, so it does not prompt
    /// again. Without a `reason` a protected item still prompts by itself.
    /// - Parameters:
    ///   - identifier: Unique identifier for the key
    ///   - reason: Text for the prompt, or nil not to ask
    func retrieveSSHKey(for identifier: String, authenticating reason: String?) async throws -> StoredSSHKey {
        let context = LAContext()
        context.localizedReason = "Authenticate to access SSH key"
        if let reason {
            context.localizedFallbackTitle = "Use Passcode"
            do {
                // Face ID / Touch ID, with the passcode as fallback
                try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            } catch {
                print("Authentication failed: \(error.localizedDescription)")
                throw KeyStoreError.notAuthenticated
            }
        }

        // Build query dictionary
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: identifier,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationContext as String: context,
        ]

        // Add access group if specified
        if let accessGroup = accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }

        // Retrieve from keychain
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        switch status {
        case errSecSuccess:
            guard let data = result as? Data, let key = StoredSSHKey(encoded: data) else {
                throw KeyStoreError.unreadable(errSecDecode)
            }
            return key
        case errSecItemNotFound:
            throw KeyStoreError.notFound
        case errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed:
            throw KeyStoreError.notAuthenticated
        default:
            print("Failed to retrieve SSH key: \(status)")
            throw KeyStoreError.unreadable(status)
        }
    }

    /// Deletes an SSH private key from the Keychain
    /// - Parameter identifier: Unique identifier for the key
    /// - Returns: True if successful or key doesn't exist, false on error
    @discardableResult
    func deleteSSHKey(for identifier: String) -> Bool {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: identifier,
        ]

        if let accessGroup = accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }

        let status = SecItemDelete(query as CFDictionary)

        // errSecItemNotFound means it didn't exist, which is fine
        if status == errSecSuccess || status == errSecItemNotFound {
            return true
        } else {
            print("Failed to delete SSH key: \(status)")
            return false
        }
    }

    // MARK: - Biometric Authentication

    /// Checks if biometric authentication is available on this device
    /// - Returns: True if Face ID or Touch ID is available and enrolled
    func isBiometricAuthenticationAvailable() -> Bool {
        let context = LAContext()
        var error: NSError?

        return context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
    }

    /// Gets the type of biometric authentication available
    /// - Returns: String describing the biometric type ("Face ID", "Touch ID", or "None")
    func biometricType() -> String {
        let context = LAContext()
        var error: NSError?

        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) else {
            return "None"
        }

        switch context.biometryType {
        case .faceID:
            return "Face ID"
        case .touchID:
            return "Touch ID"
        case .opticID:
            return "Optic ID"
        case .none:
            return "None"
        @unknown default:
            return "Unknown"
        }
    }
}
