//
//  TestKeys.swift
//  simplesshTests
//
//  Builds private-key text in the formats the app accepts.
//
//  Every key is generated while the test runs and discarded afterwards. Nothing
//  in this file is, or may ever become, stored key material: the repository's
//  pre-push gate rejects committed PEM blocks, and these helpers exist so the
//  tests never need one.
//

import CCitadelBcrypt
import CommonCrypto
import CryptoKit
import Foundation
import Security

enum TestKeys {

    // MARK: - SSH wire encoding (RFC 4251)

    static func uint32(_ value: UInt32) -> [UInt8] {
        [UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
    }

    /// `string`: uint32 length followed by the bytes.
    static func sshString(_ bytes: [UInt8]) -> [UInt8] { uint32(UInt32(bytes.count)) + bytes }
    static func sshString(_ text: String) -> [UInt8] { sshString(Array(text.utf8)) }

    /// `mpint` of a positive magnitude: leading zeros dropped, a 0x00 byte
    /// prepended when the top bit is set so the value stays positive.
    static func mpint(_ magnitude: [UInt8]) -> [UInt8] {
        var m = Array(magnitude.drop(while: { $0 == 0 }))
        if let first = m.first, first & 0x80 != 0 { m.insert(0, at: 0) }
        return sshString(m)
    }

    // MARK: - PEM armour

    static func armour(_ der: [UInt8], label: String, lineEnding: String = "\n") -> String {
        let body = Data(der)
            .base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
            .replacingOccurrences(of: "\n", with: lineEnding)
        return "-----BEGIN \(label)-----\(lineEnding)\(body)\(lineEnding)-----END \(label)-----\(lineEnding)"
    }

    /// Armour with a verbatim body (for fixtures that are not valid base64).
    static func armourRaw(body: String, label: String) -> String {
        "-----BEGIN \(label)-----\n\(body)\n-----END \(label)-----\n"
    }

    static let opensshLabel = "OPENSSH PRIVATE KEY"
    static let pkcs1Label = "RSA PRIVATE KEY"

    /// Decodes the base64 body of an armoured key back to bytes.
    static func payload(of armoured: String) -> [UInt8] {
        let body =
            armoured
            .components(separatedBy: .newlines)
            .filter { !$0.hasPrefix("-----") && !$0.isEmpty }
            .joined()
        return Array(Data(base64Encoded: body)!)
    }

    // MARK: - openssh-key-v1 container

    /// How `ssh-keygen` would protect a key: `-N passphrase -Z cipher -a rounds`.
    struct Encryption {
        var passphrase = "correct horse"
        var cipher = "aes256-ctr"
        var rounds: UInt32 = 2  // few, to keep the tests fast
    }

    /// Wraps a public blob and the private-section fields in an openssh-key-v1
    /// container: matching check integers, comment, and 1..n padding to the
    /// cipher's block size.
    static func opensshContainer(
        publicBlob: [UInt8],
        privateFields: [UInt8],
        comment: String = "simplessh-test",
        encryption: Encryption? = nil
    ) -> [UInt8] {
        let check = uint32(0x5F5F_5F5F)
        var privateSection = check + check + privateFields + sshString(comment)
        var pad: UInt8 = 1
        while privateSection.count % (encryption == nil ? 8 : 16) != 0 {
            privateSection.append(pad)
            pad += 1
        }
        var header = sshString("none") + sshString("none") + sshString([])
        if let encryption {
            let salt = (0..<16).map { _ in UInt8.random(in: 0...255) }
            header =
                sshString(encryption.cipher) + sshString("bcrypt")
                + sshString(sshString(salt) + uint32(encryption.rounds))
            privateSection = encrypt(privateSection, encryption, salt: salt)
        }
        return Array("openssh-key-v1\0".utf8)
            + header
            + uint32(1)
            + sshString(publicBlob)
            + sshString(privateSection)
    }

    private static func encrypt(_ section: [UInt8], _ encryption: Encryption, salt: [UInt8]) -> [UInt8] {
        citadel_set_crypto_hash_sha512 { output, input, count in _ = CC_SHA512(input, CC_LONG(count), output) }
        let keyLength = ["aes128-ctr": 16, "aes192-ctr": 24][encryption.cipher] ?? 32
        var secret = [UInt8](repeating: 0, count: keyLength + 16)
        let passphrase = Array(encryption.passphrase.utf8)
        citadel_bcrypt_pbkdf(
            passphrase, passphrase.count, salt, salt.count, &secret, secret.count, encryption.rounds)

        // CTR from its definition: the block cipher over a counter, xor the data
        var counter = Array(secret.suffix(16))
        var output: [UInt8] = []
        for start in stride(from: 0, to: section.count, by: 16) {
            var keystream = [UInt8](repeating: 0, count: 16)
            var moved = 0
            CCCrypt(
                CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                Array(secret.prefix(keyLength)), keyLength, nil, counter, 16, &keystream, 16, &moved)
            output += zip(section[start..<min(start + 16, section.count)], keystream).map { $0 ^ $1 }
            for index in counter.indices.reversed() {
                counter[index] &+= 1
                if counter[index] != 0 { break }
            }
        }
        return output
    }

    /// An OpenSSH Ed25519 private key for `key`.
    static func opensshEd25519(
        _ key: Curve25519.Signing.PrivateKey,
        comment: String = "simplessh-test",
        lineEnding: String = "\n",
        encryption: Encryption? = nil
    ) -> String {
        let pub = Array(key.publicKey.rawRepresentation)
        let seed = Array(key.rawRepresentation)
        let publicBlob = sshString("ssh-ed25519") + sshString(pub)
        let fields = sshString("ssh-ed25519") + sshString(pub) + sshString(seed + pub)
        let container = opensshContainer(
            publicBlob: publicBlob, privateFields: fields, comment: comment, encryption: encryption)
        return armour(container, label: opensshLabel, lineEnding: lineEnding)
    }

    /// An OpenSSH RSA private key for `rsa`.
    static func opensshRSA(_ rsa: RSAComponents, encryption: Encryption? = nil) -> String {
        let publicBlob = sshString("ssh-rsa") + mpint(rsa.e) + mpint(rsa.n)
        let fields =
            sshString("ssh-rsa")
            + mpint(rsa.n) + mpint(rsa.e) + mpint(rsa.d)
            + mpint(rsa.qinv) + mpint(rsa.p) + mpint(rsa.q)
        let container = opensshContainer(publicBlob: publicBlob, privateFields: fields, encryption: encryption)
        return armour(container, label: opensshLabel)
    }

    /// A PEM PKCS#1 `RSA PRIVATE KEY` for `rsa`.
    static func pkcs1RSA(_ rsa: RSAComponents) -> String {
        armour(rsa.der, label: pkcs1Label)
    }

    /// The same, encrypted the way `ssh-keygen -m PEM` and OpenSSL do it:
    /// AES-128-CBC with an MD5-derived key and a `DEK-Info` header.
    static func encryptedPKCS1RSA(_ rsa: RSAComponents, passphrase: String) -> String {
        let iv = (0..<16).map { _ in UInt8.random(in: 0...255) }
        let key = Array(Insecure.MD5.hash(data: Array(passphrase.utf8) + iv.prefix(8)))
        var output = [UInt8](repeating: 0, count: rsa.der.count + 16)
        var moved = 0
        CCCrypt(
            CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
            key, key.count, iv, rsa.der, rsa.der.count, &output, output.count, &moved)
        let headers =
            "Proc-Type: 4,ENCRYPTED\nDEK-Info: AES-128-CBC,"
            + iv.map { String(format: "%02X", $0) }.joined() + "\n\n"
        let body = Data(output.prefix(moved))
            .base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return armourRaw(body: headers + body, label: pkcs1Label)
    }

    /// An OpenSSH ECDSA private key on `curve` ("nistp256", …) from its
    /// uncompressed public point and its secret number.
    static func opensshECDSA(
        curve: String, point: Data, secret: Data, encryption: Encryption? = nil
    ) -> String {
        let publicBlob = sshString("ecdsa-sha2-\(curve)") + sshString(curve) + sshString(Array(point))
        let container = opensshContainer(
            publicBlob: publicBlob, privateFields: publicBlob + mpint(Array(secret)), encryption: encryption)
        return armour(container, label: opensshLabel)
    }

    static func opensshECDSA(_ key: P256.Signing.PrivateKey, encryption: Encryption? = nil) -> String {
        opensshECDSA(
            curve: "nistp256", point: key.publicKey.x963Representation, secret: key.rawRepresentation,
            encryption: encryption)
    }

    static func opensshECDSA(_ key: P384.Signing.PrivateKey, encryption: Encryption? = nil) -> String {
        opensshECDSA(
            curve: "nistp384", point: key.publicKey.x963Representation, secret: key.rawRepresentation,
            encryption: encryption)
    }

    static func opensshECDSA(_ key: P521.Signing.PrivateKey, encryption: Encryption? = nil) -> String {
        opensshECDSA(
            curve: "nistp521", point: key.publicKey.x963Representation, secret: key.rawRepresentation,
            encryption: encryption)
    }

    /// A well-formed container whose public blob names an algorithm the app
    /// does not support. The key bytes are placeholders; only the name matters.
    static func opensshUnsupportedType(_ name: String) -> String {
        let blob = sshString(name) + sshString([UInt8](repeating: 0x04, count: 32))
        return armour(opensshContainer(publicBlob: blob, privateFields: blob), label: opensshLabel)
    }

    // MARK: - RSA generation

    /// The integers of a PKCS#1 `RSAPrivateKey`, plus its DER encoding.
    struct RSAComponents {
        let der: [UInt8]
        let n: [UInt8], e: [UInt8], d: [UInt8]
        let p: [UInt8], q: [UInt8]
        let dp: [UInt8], dq: [UInt8], qinv: [UInt8]
    }

    enum GenerationFailure: Error {
        case keygen(String)
        case export, der
    }

    /// Generates an RSA key with the Security framework and reads its PKCS#1
    /// components with an independent DER walker (not the app's).
    static func generateRSA(bits: Int = 2048) throws -> RSAComponents {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: bits,
            kSecPrivateKeyAttrs as String: [kSecAttrIsPermanent as String: false],
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw GenerationFailure.keygen(String(describing: error?.takeRetainedValue()))
        }
        guard let data = SecKeyCopyExternalRepresentation(key, &error) as Data? else {
            throw GenerationFailure.export
        }
        let der = Array(data)
        var reader = DERReader(der)
        try reader.enterSequence()
        var ints: [[UInt8]] = []
        for _ in 0..<9 { ints.append(try reader.integer()) }  // version, n, e, d, p, q, dp, dq, qinv
        return RSAComponents(
            der: der,
            n: ints[1], e: ints[2], d: ints[3],
            p: ints[4], q: ints[5],
            dp: ints[6], dq: ints[7], qinv: ints[8])
    }

    private struct DERReader {
        let bytes: [UInt8]
        var offset = 0
        init(_ bytes: [UInt8]) { self.bytes = bytes }

        mutating func byte() throws -> UInt8 {
            guard offset < bytes.count else { throw GenerationFailure.der }
            defer { offset += 1 }
            return bytes[offset]
        }

        mutating func length() throws -> Int {
            let first = try byte()
            if first < 0x80 { return Int(first) }
            var value = 0
            for _ in 0..<Int(first & 0x7F) { value = (value << 8) | Int(try byte()) }
            return value
        }

        mutating func enterSequence() throws {
            guard try byte() == 0x30 else { throw GenerationFailure.der }
            _ = try length()
        }

        /// Unsigned magnitude of the next INTEGER, leading zeros stripped.
        mutating func integer() throws -> [UInt8] {
            guard try byte() == 0x02 else { throw GenerationFailure.der }
            let count = try length()
            guard offset + count <= bytes.count else { throw GenerationFailure.der }
            let value = Array(bytes[offset..<(offset + count)])
            offset += count
            return Array(value.drop(while: { $0 == 0 }))
        }
    }
}
