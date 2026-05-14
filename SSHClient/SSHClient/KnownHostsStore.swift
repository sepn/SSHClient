import Foundation
import Crypto

/// Persists accepted SSH host keys keyed by `host:port`.
///
/// Stored value is the OpenSSH public-key string (e.g. `"ecdsa-sha2-nistp256 AAAA..."`),
/// which is what `String(openSSHPublicKey:)` produces in swift-nio-ssh.
final class KnownHostsStore {
    static let shared = KnownHostsStore()

    private let defaults: UserDefaults
    private let key = "knownHosts.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func storedKey(host: String, port: Int) -> String? {
        all()[Self.identifier(host: host, port: port)]
    }

    func remember(host: String, port: Int, openSSHPublicKey: String) {
        var map = all()
        map[Self.identifier(host: host, port: port)] = openSSHPublicKey
        defaults.set(map, forKey: key)
    }

    func forget(host: String, port: Int) {
        var map = all()
        map.removeValue(forKey: Self.identifier(host: host, port: port))
        defaults.set(map, forKey: key)
    }

    private func all() -> [String: String] {
        defaults.dictionary(forKey: key) as? [String: String] ?? [:]
    }

    private static func identifier(host: String, port: Int) -> String {
        "\(host):\(port)"
    }

    /// Returns the OpenSSH-style `SHA256:<base64-no-padding>` fingerprint for an
    /// OpenSSH-format key string (the second whitespace-separated component is the
    /// base64-encoded wire bytes we hash).
    static func fingerprint(openSSHPublicKey: String) -> String {
        let parts = openSSHPublicKey.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2, let keyBytes = Data(base64Encoded: String(parts[1])) else {
            return "SHA256:<unparseable>"
        }
        let digest = SHA256.hash(data: keyBytes)
        let b64 = Data(digest).base64EncodedString()
        return "SHA256:" + b64.trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }
}
