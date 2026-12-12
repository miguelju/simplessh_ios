//
//  HostKey.swift
//  simplessh
//
//  A server's public host key, as shown to the user and saved with a host.
//

import Crypto
import Foundation
import NIOCore
import NIOSSH

/// A server's public host key in SSH wire format (RFC 4253 §6.6): the
/// algorithm name followed by the key data. This is the same blob OpenSSH
/// hashes for its fingerprints and base64-encodes in `known_hosts`.
///
/// Two host keys are the same key exactly when their blobs are equal. Nothing
/// here rejects a malformed blob: one read back from storage simply never
/// equals a real key, so a damaged record is refused instead of trusted.
nonisolated struct HostKey: Hashable, Sendable {
    let blob: Data

    init(blob: Data) {
        self.blob = blob
    }

    init(_ publicKey: NIOSSHPublicKey) {
        var buffer = ByteBuffer()
        publicKey.write(to: &buffer)
        self.blob = Data(buffer.readableBytesView)
    }

    /// The fingerprint as `ssh-keygen -l` prints it: `SHA256:` and unpadded base64.
    var fingerprint: String {
        let digest = Data(SHA256.hash(data: blob))
        return "SHA256:" + digest.base64EncodedString().replacingOccurrences(of: "=", with: "")
    }

    /// The algorithm name at the start of the blob, e.g. `ssh-ed25519`.
    var algorithm: String? {
        let bytes = [UInt8](blob.prefix(4))
        guard bytes.count == 4 else { return nil }
        let length = bytes.reduce(0) { $0 << 8 | Int($1) }
        let name = blob.dropFirst(4).prefix(length)
        guard length > 0, name.count == length else { return nil }
        return String(bytes: name, encoding: .utf8)
    }

    /// A short name for the key type, for display.
    var typeName: String {
        switch algorithm {
        case "ssh-ed25519": return "ED25519"
        case "ecdsa-sha2-nistp256": return "ECDSA P-256"
        case "ecdsa-sha2-nistp384": return "ECDSA P-384"
        case "ecdsa-sha2-nistp521": return "ECDSA P-521"
        case let other?: return other
        case nil: return "Unknown"
        }
    }

    /// The command that prints this key's fingerprint on a server using
    /// OpenSSH's default file names; nil for types without one.
    var serverFingerprintCommand: String? {
        guard let algorithm else { return nil }
        let name: String
        if algorithm == "ssh-ed25519" {
            name = "ed25519"
        } else if algorithm.hasPrefix("ecdsa-sha2-") {
            name = "ecdsa"
        } else {
            return nil
        }
        return "ssh-keygen -lf /etc/ssh/ssh_host_\(name)_key.pub"
    }
}
