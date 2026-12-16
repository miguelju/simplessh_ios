//
//  SSHPrivateKey.swift
//  simplessh
//
//  Reads the private key files ssh-keygen writes, with or without a
//  passphrase.
//
//  Citadel has readers for OpenSSH Ed25519 and RSA keys, but they refuse a
//  passphrase-protected key with more than 17 KDF rounds (31 in later
//  versions), fewer than current ssh-keygen uses by default, and there is none
//  for ECDSA. So the container is read here, once for every type.
//

import CCitadelBcrypt
import CCryptoBoringSSL
import Citadel
import CommonCrypto
import Crypto
import Foundation
import NIOCore

/// A private key decoded from its text form.
nonisolated enum SSHPrivateKey: @unchecked Sendable {
    case ed25519(Curve25519.Signing.PrivateKey)
    case rsa(Insecure.RSA.PrivateKey)  // immutable, but not marked Sendable
    case p256(P256.Signing.PrivateKey)
    case p384(P384.Signing.PrivateKey)
    case p521(P521.Signing.PrivateKey)

    enum ParsingError: LocalizedError, Equatable {
        case unsupportedFormat
        case unsupportedKeyType(String)
        case unsupportedEncryption(String)
        case malformed(String)
        case passphraseRequired
        case wrongPassphrase

        var errorDescription: String? {
            switch self {
            case .unsupportedFormat:
                return "Unsupported key format. Use an OpenSSH private key or a PEM RSA private key."
            case .unsupportedKeyType(let name):
                return "Unsupported key type: \(name)"
            case .unsupportedEncryption(let name):
                return "Unsupported key encryption: \(name)"
            case .malformed(let reason):
                return "The key is damaged or incomplete: \(reason)"
            case .passphraseRequired:
                return
                    "The key is protected by a passphrase. Edit the host and paste the key again with its passphrase."
            case .wrongPassphrase:
                return "Wrong passphrase for this key."
            }
        }
    }

    /// The Citadel authentication method that signs in with this key.
    func authentication(username: String) -> SSHAuthenticationMethod {
        switch self {
        case .ed25519(let key): return .ed25519(username: username, privateKey: key)
        case .rsa(let key): return .rsa(username: username, privateKey: key)
        case .p256(let key): return .p256(username: username, privateKey: key)
        case .p384(let key): return .p384(username: username, privateKey: key)
        case .p521(let key): return .p521(username: username, privateKey: key)
        }
    }

    // MARK: - Reading

    private static let opensshHeader = "-----BEGIN OPENSSH PRIVATE KEY-----"
    private static let pkcs1Header = "-----BEGIN RSA PRIVATE KEY-----"

    /// Reads a key off the main actor: turning a passphrase into a key is slow
    /// on purpose.
    @concurrent
    static func read(_ key: StoredSSHKey) async throws -> SSHPrivateKey {
        try SSHPrivateKey(text: key.text, passphrase: key.passphrase)
    }

    /// Reads an OpenSSH private key (Ed25519, RSA or ECDSA) or a PEM PKCS#1 RSA
    /// key. `passphrase` is ignored when the key is not encrypted.
    init(text: String, passphrase: String? = nil) throws {
        let text = Self.normalized(text)
        let passphrase = passphrase.flatMap { $0.isEmpty ? nil : $0 }
        if text.hasPrefix(Self.opensshHeader) {
            self = try OpenSSHContainer(armoured: text).privateKey(passphrase: passphrase)
        } else if text.hasPrefix(Self.pkcs1Header) {
            self = .rsa(try Self.readPKCS1(text, passphrase: passphrase))
        } else {
            throw ParsingError.unsupportedFormat
        }
    }

    /// Whether `text` is a key that needs a passphrase. False for anything that
    /// cannot be read at all.
    static func isEncrypted(_ text: String) -> Bool {
        let text = normalized(text)
        if text.hasPrefix(opensshHeader) {
            return (try? OpenSSHContainer(armoured: text))?.isEncrypted ?? false
        }
        return text.hasPrefix(pkcs1Header) && isEncryptedPEM(text)
    }

    /// Pasted text with the whitespace around each line removed.
    private static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: "\n")
    }

    // MARK: - PEM RSA

    private static func isEncryptedPEM(_ text: String) -> Bool {
        text.contains("\nProc-Type: 4,ENCRYPTED")
    }

    private static func readPKCS1(_ text: String, passphrase: String?) throws -> Insecure.RSA.PrivateKey {
        let encrypted = isEncryptedPEM(text)
        if encrypted, passphrase == nil { throw ParsingError.passphraseRequired }

        let bytes = Array(text.utf8) + [UInt8(ascii: "\n")]
        // Without a callback, BoringSSL takes the last argument as the passphrase
        let parsed = bytes.withUnsafeBytes { pem in
            (passphrase ?? "").withCString { passphrase in
                let bio = CCryptoBoringSSL_BIO_new_mem_buf(pem.baseAddress, .init(pem.count))
                defer { CCryptoBoringSSL_BIO_free(bio) }
                return CCryptoBoringSSL_PEM_read_bio_RSAPrivateKey(
                    bio, nil, nil, UnsafeMutableRawPointer(mutating: passphrase))
            }
        }
        guard let parsed else {
            CCryptoBoringSSL_ERR_clear_error()
            throw encrypted ? ParsingError.wrongPassphrase : .malformed("not an RSA private key")
        }
        defer { CCryptoBoringSSL_RSA_free(parsed) }
        guard
            let d = CCryptoBoringSSL_BN_dup(CCryptoBoringSSL_RSA_get0_d(parsed)),
            let e = CCryptoBoringSSL_BN_dup(CCryptoBoringSSL_RSA_get0_e(parsed)),
            let n = CCryptoBoringSSL_BN_dup(CCryptoBoringSSL_RSA_get0_n(parsed))
        else { throw ParsingError.malformed("not an RSA private key") }
        return Insecure.RSA.PrivateKey(privateExponent: d, publicExponent: e, modulus: n)
    }
}

// MARK: - OpenSSH container

/// The `openssh-key-v1` format (PROTOCOL.key in the OpenSSH sources). Every
/// length is checked against the data, so damaged input throws.
private nonisolated struct OpenSSHContainer {
    private typealias ParsingError = SSHPrivateKey.ParsingError

    /// Far more than anyone uses; keeps a damaged file from running for hours.
    private static let maximumRounds: UInt32 = 1000

    private static let supportedTypes = [
        "ssh-ed25519", "ssh-rsa", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521",
    ]

    private let cipher: String
    private let kdf: String
    private let kdfOptions: ByteBuffer
    private let publicKey: ByteBuffer
    private let privateSection: ByteBuffer

    var isEncrypted: Bool { cipher != "none" }

    init(armoured text: String) throws {
        let base64 = text.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
        guard let data = Data(base64Encoded: base64) else {
            throw ParsingError.malformed("invalid base64")
        }
        var buffer = ByteBuffer(bytes: data)
        guard buffer.readString(length: 15) == "openssh-key-v1\0" else {
            throw ParsingError.malformed("wrong magic")
        }
        guard
            let cipher = buffer.readName(), let kdf = buffer.readName(), let kdfOptions = buffer.readField(),
            let count = buffer.readInteger(as: UInt32.self)
        else { throw ParsingError.malformed("truncated header") }
        guard count == 1 else { throw ParsingError.malformed("expected one key, found \(count)") }
        guard let publicKey = buffer.readField(), let privateSection = buffer.readField() else {
            throw ParsingError.malformed("truncated key data")
        }
        self.cipher = cipher
        self.kdf = kdf
        self.kdfOptions = kdfOptions
        self.publicKey = publicKey
        self.privateSection = privateSection
    }

    func privateKey(passphrase: String?) throws -> SSHPrivateKey {
        // The type is readable without the passphrase: report it first
        var publicKey = publicKey
        guard let type = publicKey.readName() else { throw ParsingError.malformed("no key type") }
        guard Self.supportedTypes.contains(type) else {
            throw ParsingError.unsupportedKeyType(type)
        }

        var section = try decrypted(passphrase: passphrase)
        guard let check = section.readInteger(as: UInt32.self), check == section.readInteger(as: UInt32.self) else {
            throw isEncrypted ? ParsingError.wrongPassphrase : .malformed("check values differ")
        }
        guard section.readName() == type else { throw ParsingError.malformed("the key types differ") }

        switch type {
        case "ssh-ed25519":
            guard
                let point = section.readField(), let secret = section.readField(), secret.readableBytes == 64,
                let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: secret.readableBytesView.prefix(32)),
                key.publicKey.rawRepresentation.elementsEqual(point.readableBytesView)
            else { throw ParsingError.malformed("invalid Ed25519 key") }
            return .ed25519(key)
        case "ssh-rsa":
            guard
                let n = section.readField(), let e = section.readField(), let d = section.readField(),
                publicKey.readField() == e, publicKey.readField() == n,
                let modulus = Self.number(n), let publicExponent = Self.number(e), let privateExponent = Self.number(d)
            else { throw ParsingError.malformed("invalid RSA key") }
            return .rsa(
                .init(privateExponent: privateExponent, publicExponent: publicExponent, modulus: modulus))
        default:
            guard section.readField() != nil, let point = section.readField(), let secret = section.readField() else {
                throw ParsingError.malformed("invalid ECDSA key")
            }
            return try Self.ecdsa(type, point: point, secret: secret)
        }
    }

    private static func ecdsa(_ type: String, point: ByteBuffer, secret: ByteBuffer) throws -> SSHPrivateKey {
        /// The number as exactly `size` bytes, which is what CryptoKit takes.
        func scalar(_ size: Int) -> [UInt8] {
            let digits = secret.readableBytesView.drop(while: { $0 == 0 })
            return [UInt8](repeating: 0, count: max(0, size - digits.count)) + digits
        }
        let key: SSHPrivateKey
        let derivedPoint: Data
        do {
            switch type {
            case "ecdsa-sha2-nistp256":
                let p256 = try P256.Signing.PrivateKey(rawRepresentation: scalar(32))
                (key, derivedPoint) = (.p256(p256), p256.publicKey.x963Representation)
            case "ecdsa-sha2-nistp384":
                let p384 = try P384.Signing.PrivateKey(rawRepresentation: scalar(48))
                (key, derivedPoint) = (.p384(p384), p384.publicKey.x963Representation)
            case "ecdsa-sha2-nistp521":
                let p521 = try P521.Signing.PrivateKey(rawRepresentation: scalar(66))
                (key, derivedPoint) = (.p521(p521), p521.publicKey.x963Representation)
            default:
                throw ParsingError.unsupportedKeyType(type)
            }
        } catch let error as ParsingError {
            throw error
        } catch {
            throw ParsingError.malformed("invalid ECDSA key")
        }
        guard derivedPoint.elementsEqual(point.readableBytesView) else {
            throw ParsingError.malformed("invalid ECDSA key")
        }
        return key
    }

    /// A BoringSSL number owned by the caller; nil for zero.
    private static func number(_ field: ByteBuffer) -> UnsafeMutablePointer<BIGNUM>? {
        let bytes = Array(field.readableBytesView)
        guard bytes.contains(where: { $0 != 0 }) else { return nil }
        return CCryptoBoringSSL_BN_bin2bn(bytes, bytes.count, nil)
    }

    // MARK: Encryption

    private func decrypted(passphrase: String?) throws -> ByteBuffer {
        guard isEncrypted else { return privateSection }
        let keyLengths = ["aes128-ctr": 16, "aes192-ctr": 24, "aes256-ctr": 32]
        guard let keyLength = keyLengths[cipher] else { throw ParsingError.unsupportedEncryption(cipher) }
        guard kdf == "bcrypt" else { throw ParsingError.unsupportedEncryption(kdf) }
        guard let passphrase else { throw ParsingError.passphraseRequired }

        var options = kdfOptions
        guard
            let salt = options.readField(), let rounds = options.readInteger(as: UInt32.self),
            (1...Self.maximumRounds).contains(rounds),
            let secret = Self.bcryptPBKDF(
                passphrase: Array(passphrase.utf8), salt: Array(salt.readableBytesView), rounds: rounds,
                count: keyLength + kCCBlockSizeAES128),
            let plain = Self.aesCTR(
                Array(privateSection.readableBytesView), key: Array(secret.prefix(keyLength)),
                counter: Array(secret.suffix(kCCBlockSizeAES128)))
        else { throw ParsingError.malformed("invalid encryption parameters") }
        return ByteBuffer(bytes: plain)
    }

    /// bcrypt needs SHA-512 supplied. Citadel supplies it too, but only once
    /// its own key reader has run.
    private static let sha512Installed: Void = citadel_set_crypto_hash_sha512 { output, input, count in
        _ = CCryptoBoringSSL_EVP_Digest(input, Int(count), output, nil, CCryptoBoringSSL_EVP_sha512(), nil)
    }

    private static func bcryptPBKDF(passphrase: [UInt8], salt: [UInt8], rounds: UInt32, count: Int) -> [UInt8]? {
        _ = sha512Installed
        var key = [UInt8](repeating: 0, count: count)
        let status = citadel_bcrypt_pbkdf(passphrase, passphrase.count, salt, salt.count, &key, count, rounds)
        return status == 0 ? key : nil
    }

    private static func aesCTR(_ input: [UInt8], key: [UInt8], counter: [UInt8]) -> [UInt8]? {
        var cryptor: CCCryptorRef?
        guard
            CCCryptorCreateWithMode(
                CCOperation(kCCDecrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding),
                counter, key, key.count, nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &cryptor)
                == kCCSuccess
        else { return nil }
        defer { CCCryptorRelease(cryptor) }
        var output = [UInt8](repeating: 0, count: input.count)
        var moved = 0
        guard
            CCCryptorUpdate(cryptor, input, input.count, &output, output.count, &moved) == kCCSuccess,
            moved == input.count
        else { return nil }
        return output
    }
}

nonisolated extension ByteBuffer {
    /// An SSH `string`: a 32-bit length and that many bytes. Nil if truncated.
    fileprivate mutating func readField() -> ByteBuffer? {
        guard let length = readInteger(as: UInt32.self) else { return nil }
        return readSlice(length: Int(length))
    }

    fileprivate mutating func readName() -> String? {
        readField().map { String(buffer: $0) }
    }
}
