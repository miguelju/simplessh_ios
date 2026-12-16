//
//  StoredSSHKey.swift
//  simplessh
//
//  What the key store holds for a host.
//

import Foundation

/// A private key as the user pasted it, and its passphrase if it has one.
/// Both are secret: never log or display a value of this type.
nonisolated struct StoredSSHKey: Equatable, Sendable {
    var text: String
    var passphrase: String?

    init(_ text: String, passphrase: String? = nil) {
        self.text = text
        self.passphrase = passphrase
    }
}

/// One Keychain item holds both, so reading them asks for Face ID once. A key
/// without a passphrase is stored as its bare text, as in earlier versions.
nonisolated extension StoredSSHKey {
    private struct Protected: Codable {
        let key: String
        let passphrase: String
    }

    var encoded: Data {
        get throws {
            guard let passphrase else { return Data(text.utf8) }
            return try JSONEncoder().encode(Protected(key: text, passphrase: passphrase))
        }
    }

    init?(encoded data: Data) {
        if let protected = try? JSONDecoder().decode(Protected.self, from: data) {
            self.init(protected.key, passphrase: protected.passphrase)
        } else if let text = String(data: data, encoding: .utf8) {
            self.init(text)
        } else {
            return nil
        }
    }
}
