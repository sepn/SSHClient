import Foundation
import Crypto
import NIOSSH

enum OpenSSHKeyError: LocalizedError {
    case malformed
    case encrypted
    case unsupportedAlgorithm(String)

    var errorDescription: String? {
        switch self {
        case .malformed: return "Malformed OpenSSH private key"
        case .encrypted: return "Encrypted OpenSSH keys aren't supported yet. Decrypt with `ssh-keygen -p -N \"\" -f <key>` first."
        case .unsupportedAlgorithm(let name): return "Unsupported OpenSSH key algorithm: \(name)"
        }
    }
}

/// Parses an unencrypted OpenSSH private key (`-----BEGIN OPENSSH PRIVATE KEY-----`)
/// into an `NIOSSHPrivateKey`. Supports ed25519 and ECDSA P-256 / P-384 / P-521.
///
/// Format reference: https://github.com/openssh/openssh-portable/blob/master/PROTOCOL.key
enum OpenSSHKeyParser {
    private static let beginMarker = "-----BEGIN OPENSSH PRIVATE KEY-----"
    private static let endMarker = "-----END OPENSSH PRIVATE KEY-----"
    private static let magic = Data("openssh-key-v1\0".utf8)

    static func parse(_ pem: String) throws -> NIOSSHPrivateKey {
        let trimmed = pem.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(beginMarker), trimmed.hasSuffix(endMarker) else {
            throw OpenSSHKeyError.malformed
        }
        let body = trimmed
            .replacingOccurrences(of: beginMarker, with: "")
            .replacingOccurrences(of: endMarker, with: "")
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
        guard let blob = Data(base64Encoded: body) else { throw OpenSSHKeyError.malformed }

        var reader = ByteReader(data: blob)

        guard let magicBytes = reader.read(magic.count), magicBytes == magic else {
            throw OpenSSHKeyError.malformed
        }

        let cipher = try reader.readSSHString()
        guard cipher == Data("none".utf8) else { throw OpenSSHKeyError.encrypted }
        _ = try reader.readSSHString() // kdfname (must be "none")
        _ = try reader.readSSHString() // kdfoptions (empty)

        guard let numKeys = reader.readUInt32(), numKeys >= 1 else {
            throw OpenSSHKeyError.malformed
        }
        // Skip the public key blob(s); we'll pull the key material from the private section.
        for _ in 0..<numKeys {
            _ = try reader.readSSHString()
        }

        let privateBlob = try reader.readSSHString()
        var priv = ByteReader(data: privateBlob)

        // Two checkints — must match (used to detect bad decryption; we verify even though
        // we only handle plaintext keys today).
        guard let c1 = priv.readUInt32(), let c2 = priv.readUInt32(), c1 == c2 else {
            throw OpenSSHKeyError.malformed
        }

        let keyType = try priv.readSSHString()
        guard let keyTypeStr = String(data: keyType, encoding: .utf8) else {
            throw OpenSSHKeyError.malformed
        }

        switch keyTypeStr {
        case "ssh-ed25519":
            // Public key (32 bytes) followed by private key (64 bytes = seed || pub).
            _ = try priv.readSSHString()
            let secret = try priv.readSSHString()
            guard secret.count >= 32 else { throw OpenSSHKeyError.malformed }
            let seed = secret.prefix(32)
            let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
            return NIOSSHPrivateKey(ed25519Key: key)

        case "ecdsa-sha2-nistp256":
            return NIOSSHPrivateKey(p256Key: try ecdsaScalar(reader: &priv, expectedSize: 32, init: P256.Signing.PrivateKey.init(rawRepresentation:)))

        case "ecdsa-sha2-nistp384":
            return NIOSSHPrivateKey(p384Key: try ecdsaScalar(reader: &priv, expectedSize: 48, init: P384.Signing.PrivateKey.init(rawRepresentation:)))

        case "ecdsa-sha2-nistp521":
            return NIOSSHPrivateKey(p521Key: try ecdsaScalar(reader: &priv, expectedSize: 66, init: P521.Signing.PrivateKey.init(rawRepresentation:)))

        default:
            throw OpenSSHKeyError.unsupportedAlgorithm(keyTypeStr)
        }
    }

    private static func ecdsaScalar<Key>(
        reader: inout ByteReader,
        expectedSize: Int,
        init initializer: (Data) throws -> Key
    ) throws -> Key {
        _ = try reader.readSSHString() // curve identifier
        _ = try reader.readSSHString() // Q (public point, uncompressed)
        let mpint = try reader.readSSHString()
        let scalar = normalizeMPInt(mpint, expectedSize: expectedSize)
        return try initializer(scalar)
    }

    /// SSH `mpint` may carry a leading 0x00 to indicate a positive value when the high
    /// bit is set, or be shorter than the field size. Normalize to a fixed-width
    /// big-endian unsigned scalar.
    private static func normalizeMPInt(_ data: Data, expectedSize: Int) -> Data {
        var d = data
        while d.count > expectedSize, d.first == 0 {
            d = d.dropFirst()
        }
        if d.count < expectedSize {
            return Data(repeating: 0, count: expectedSize - d.count) + d
        }
        return Data(d)
    }
}

private struct ByteReader {
    let data: Data
    var offset: Int = 0

    mutating func read(_ count: Int) -> Data? {
        guard offset + count <= data.count else { return nil }
        let result = data.subdata(in: offset..<(offset + count))
        offset += count
        return result
    }

    mutating func readUInt32() -> UInt32? {
        guard let bytes = read(4) else { return nil }
        return (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16) | (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
    }

    mutating func readSSHString() throws -> Data {
        guard let len = readUInt32(), let bytes = read(Int(len)) else {
            throw OpenSSHKeyError.malformed
        }
        return bytes
    }
}
