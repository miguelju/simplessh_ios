//
//  PrivateKeyParsingTests.swift
//  simplesshTests
//
//  Exercises SSHPrivateKey with keys generated at test time (see TestKeys). No
//  private-key material is committed.
//

import Citadel
import CryptoKit
import Foundation
import Testing

@testable import simplessh

struct PrivateKeyParsingTests {

    /// The error reading `text` throws, or nil when it is read.
    private func failure(_ text: String, passphrase: String? = nil) -> SSHPrivateKey.ParsingError? {
        do {
            _ = try SSHPrivateKey(text: text, passphrase: passphrase)
            return nil
        } catch {
            if !(error is SSHPrivateKey.ParsingError) { Issue.record("unexpected error: \(error)") }
            return error as? SSHPrivateKey.ParsingError
        }
    }

    private func isMalformed(_ text: String) -> Bool {
        if case .malformed? = failure(text) { return true }
        return false
    }

    /// The raw bytes of a key that is not RSA.
    private func secret(_ key: SSHPrivateKey) -> Data? {
        switch key {
        case .ed25519(let key): return key.rawRepresentation
        case .p256(let key): return key.rawRepresentation
        case .p384(let key): return key.rawRepresentation
        case .p521(let key): return key.rawRepresentation
        case .rsa: return nil
        }
    }

    private static let protections: [TestKeys.Encryption?] = [nil, .init()]

    // MARK: - Accepted formats

    @Test(arguments: protections)
    func readsOpenSSHEd25519(_ encryption: TestKeys.Encryption?) throws {
        let key = Curve25519.Signing.PrivateKey()
        let text = TestKeys.opensshEd25519(key, encryption: encryption)
        #expect(SSHPrivateKey.isEncrypted(text) == (encryption != nil))
        let read = try SSHPrivateKey(text: text, passphrase: encryption?.passphrase)
        guard case .ed25519 = read else {
            Issue.record("expected an Ed25519 key")
            return
        }
        #expect(secret(read) == key.rawRepresentation)
    }

    @Test(arguments: protections)
    func readsOpenSSHECDSA(_ encryption: TestKeys.Encryption?) throws {
        let p256 = P256.Signing.PrivateKey()
        let p384 = P384.Signing.PrivateKey()
        let p521 = P521.Signing.PrivateKey()
        let passphrase = encryption?.passphrase
        guard
            case .p256(let read256) = try SSHPrivateKey(
                text: TestKeys.opensshECDSA(p256, encryption: encryption), passphrase: passphrase),
            case .p384(let read384) = try SSHPrivateKey(
                text: TestKeys.opensshECDSA(p384, encryption: encryption), passphrase: passphrase),
            case .p521(let read521) = try SSHPrivateKey(
                text: TestKeys.opensshECDSA(p521, encryption: encryption), passphrase: passphrase)
        else {
            Issue.record("a key was read as another type")
            return
        }
        #expect(read256.rawRepresentation == p256.rawRepresentation)
        #expect(read384.rawRepresentation == p384.rawRepresentation)
        #expect(read521.rawRepresentation == p521.rawRepresentation)
    }

    /// One key in 256 has a secret that is a byte shorter once written as an
    /// SSH number; it has to be padded back.
    @Test func readsAnECDSAKeyWithAShortSecret() throws {
        let short = Data([UInt8](repeating: 0, count: 12) + (1...20))
        let key = try P256.Signing.PrivateKey(rawRepresentation: short)
        #expect(try secret(SSHPrivateKey(text: TestKeys.opensshECDSA(key))) == short)
    }

    @Test func readsRSA() throws {
        let rsa = try TestKeys.generateRSA()
        let encryption = TestKeys.Encryption()
        let texts = [
            TestKeys.opensshRSA(rsa), TestKeys.opensshRSA(rsa, encryption: encryption),
            TestKeys.pkcs1RSA(rsa), TestKeys.encryptedPKCS1RSA(rsa, passphrase: encryption.passphrase),
        ]
        #expect(texts.map(SSHPrivateKey.isEncrypted) == [false, true, false, true])
        for text in texts {
            guard case .rsa(let key) = try SSHPrivateKey(text: text, passphrase: encryption.passphrase) else {
                Issue.record("expected an RSA key")
                return
            }
            let publicKey = try #require(key.publicKey as? Insecure.RSA.PublicKey)
            #expect(Array(publicKey.rawRepresentation) == TestKeys.mpint(rsa.e) + TestKeys.mpint(rsa.n))
            // Only the right private exponent makes a valid signature
            let message = Data("simplessh".utf8)
            let signature: Insecure.RSA.Signature = try key.signature(for: message)
            #expect(publicKey.isValidSignature(signature, for: message))
            #expect(!publicKey.isValidSignature(signature, for: Data("tampered".utf8)))
        }
    }

    @Test func toleratesSurroundingWhitespaceAndCRLF() throws {
        let key = Curve25519.Signing.PrivateKey()
        let text = "\n  " + TestKeys.opensshEd25519(key, lineEnding: "\r\n") + "\n\n"
        #expect(try secret(SSHPrivateKey(text: text)) == key.rawRepresentation)

        let rsa = try TestKeys.encryptedPKCS1RSA(TestKeys.generateRSA(), passphrase: "x")
        let pasted = rsa.replacingOccurrences(of: "\n", with: " \r\n")
        #expect(SSHPrivateKey.isEncrypted(pasted))
        #expect(failure(pasted, passphrase: "x") == nil)
    }

    // MARK: - Passphrases

    /// 16, 24 and 32 rounds have each been ssh-keygen's default.
    @Test(
        arguments: [
            ("aes128-ctr", 16), ("aes192-ctr", 16), ("aes256-ctr", 16), ("aes256-ctr", 24), ("aes256-ctr", 32),
            ("aes256-ctr", 100),
        ] as [(String, UInt32)])
    func readsEveryCipherAndDefaultRounds(_ cipher: String, _ rounds: UInt32) async throws {
        let key = Curve25519.Signing.PrivateKey()
        let encryption = TestKeys.Encryption(passphrase: " pässwörd ", cipher: cipher, rounds: rounds)
        let stored = StoredSSHKey(
            TestKeys.opensshEd25519(key, encryption: encryption), passphrase: encryption.passphrase)
        #expect(try await secret(SSHPrivateKey.read(stored)) == key.rawRepresentation)
    }

    @Test func asksForAPassphraseAndRefusesAWrongOne() throws {
        let texts = [
            TestKeys.opensshEd25519(.init(), encryption: .init()),
            try TestKeys.encryptedPKCS1RSA(TestKeys.generateRSA(), passphrase: "correct horse"),
        ]
        for text in texts {
            #expect(failure(text) == .passphraseRequired)
            #expect(failure(text, passphrase: "") == .passphraseRequired)
            #expect(failure(text, passphrase: "correct horse ") == .wrongPassphrase)
            #expect(failure(text, passphrase: "correct horse") == nil)
        }
    }

    @Test func aPassphraseForAnUnprotectedKeyIsIgnored() {
        #expect(failure(TestKeys.opensshEd25519(.init()), passphrase: "unused") == nil)
    }

    @Test func rejectsAnUnsupportedCipherByName() {
        let text = TestKeys.opensshEd25519(.init(), encryption: .init(cipher: "aes256-gcm@openssh.com"))
        #expect(failure(text, passphrase: "correct horse") == .unsupportedEncryption("aes256-gcm@openssh.com"))
    }

    @Test(arguments: [0, 1_000_000] as [UInt32])
    func rejectsAnAbsurdNumberOfRounds(_ rounds: UInt32) {
        var bytes = TestKeys.payload(of: TestKeys.opensshEd25519(.init(), encryption: .init(rounds: 2)))
        let options = 15 + (4 + 10) + (4 + 6) + 4  // magic, cipher, kdf, length of the options
        bytes.replaceSubrange((options + 20)..<(options + 24), with: TestKeys.uint32(rounds))
        let text = TestKeys.armour(bytes, label: TestKeys.opensshLabel)
        #expect(failure(text, passphrase: "correct horse") == .malformed("invalid encryption parameters"))
    }

    // MARK: - Rejections

    @Test(arguments: ["sk-ssh-ed25519@openssh.com", "ssh-dss", "ecdsa-sha2-nistp999"])
    func rejectsUnsupportedKeyTypeByName(_ type: String) {
        #expect(failure(TestKeys.opensshUnsupportedType(type)) == .unsupportedKeyType(type))
    }

    /// Cut anywhere before the comment, a key must throw: not crash, and not
    /// come back as a key.
    @Test func rejectsTruncatedKeys() throws {
        for text in [
            TestKeys.opensshEd25519(.init()), TestKeys.opensshECDSA(P256.Signing.PrivateKey()),
            TestKeys.opensshEd25519(.init(), encryption: .init(rounds: 1)),
        ] {
            let whole = TestKeys.payload(of: text)
            for count in 0..<whole.count {
                let cut = TestKeys.armour(Array(whole.prefix(count)), label: TestKeys.opensshLabel)
                #expect(failure(cut, passphrase: "correct horse") != nil, "kept \(count) of \(whole.count) bytes")
            }
        }
    }

    @Test func rejectsAPublicKeyThatDoesNotMatch() {
        let (key, other) = (P256.Signing.PrivateKey(), P256.Signing.PrivateKey())
        let text = TestKeys.opensshECDSA(
            curve: "nistp256", point: other.publicKey.x963Representation, secret: key.rawRepresentation)
        #expect(failure(text) == .malformed("invalid ECDSA key"))
    }

    @Test func rejectsDamagedInput() {
        let long = Array("not-an-openssh-key-at-all-but-long-enough".utf8)
        #expect(isMalformed(TestKeys.armour([0, 0, 0], label: TestKeys.opensshLabel)))
        #expect(isMalformed(TestKeys.armour(long, label: TestKeys.opensshLabel)))
        #expect(isMalformed(TestKeys.armourRaw(body: "@@@@", label: TestKeys.opensshLabel)))
        #expect(isMalformed(TestKeys.armour([0, 0, 0], label: TestKeys.pkcs1Label)))
        #expect(isMalformed(TestKeys.armourRaw(body: "@@@@", label: TestKeys.pkcs1Label)))
        #expect(!SSHPrivateKey.isEncrypted(TestKeys.armour([0, 0, 0], label: TestKeys.opensshLabel)))
    }

    @Test(arguments: [
        "",
        "not a key",
        "ssh-ed25519 " + Data([0, 0, 0, 11] + Array("ssh-ed25519".utf8)).base64EncodedString() + " user@host",
        TestKeys.armour([0, 0, 0], label: "EC PRIVATE KEY"),  // PEM SEC1
        TestKeys.armour([0, 0, 0], label: "PRIVATE KEY"),  // PEM PKCS#8
    ])
    func rejectsUnsupportedFormats(_ text: String) {
        #expect(failure(text) == .unsupportedFormat)
        #expect(!SSHPrivateKey.isEncrypted(text))
    }

    // MARK: - Stored form

    @Test func aKeyWithoutAPassphraseIsStoredAsItsText() throws {
        let text = TestKeys.opensshEd25519(.init())
        #expect(try StoredSSHKey(text).encoded == Data(text.utf8))
        // What versions before passphrases wrote
        #expect(StoredSSHKey(encoded: Data(text.utf8)) == StoredSSHKey(text))
    }

    @Test func aPassphraseIsStoredWithItsKey() throws {
        let key = StoredSSHKey("line 1\nline 2\n", passphrase: " \"quoted\" pässwörd ")
        #expect(try StoredSSHKey(encoded: key.encoded) == key)
    }
}
