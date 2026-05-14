import Foundation

struct Server: Identifiable, Codable, Hashable {
    let id: UUID
    var name: String
    var ipAddress: String
    var port: Int
    var username: String
    var authMethod: AuthMethod
    var useTmux: Bool
    /// Optional explicit path to the remote `tmux` binary. Used when sshd's
    /// non-interactive exec PATH doesn't include the install directory (e.g.
    /// macOS Homebrew at `/opt/homebrew/bin`, which sshd's minimal exec env
    /// doesn't see). nil → fall back to bare `tmux`.
    var tmuxPath: String?

    init(
        id: UUID,
        name: String,
        ipAddress: String,
        port: Int,
        username: String,
        authMethod: AuthMethod,
        useTmux: Bool = false,
        tmuxPath: String? = nil
    ) {
        self.id = id
        self.name = name
        self.ipAddress = ipAddress
        self.port = port
        self.username = username
        self.authMethod = authMethod
        self.useTmux = useTmux
        self.tmuxPath = tmuxPath
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        ipAddress = try c.decode(String.self, forKey: .ipAddress)
        port = try c.decode(Int.self, forKey: .port)
        username = try c.decode(String.self, forKey: .username)
        authMethod = try c.decode(AuthMethod.self, forKey: .authMethod)
        useTmux = try c.decodeIfPresent(Bool.self, forKey: .useTmux) ?? false
        tmuxPath = try c.decodeIfPresent(String.self, forKey: .tmuxPath)
    }

    /// The remote command to invoke for tmux. Honors `tmuxPath` when set,
    /// otherwise falls back to bare `tmux` (resolved via PATH). Single-quoted
    /// to survive spaces in custom install paths.
    var tmuxBinary: String {
        guard let p = tmuxPath, !p.isEmpty else { return "tmux" }
        return "'" + p.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Auth method metadata only — the secret (password or PEM key) lives in the
    /// Keychain under `id.uuidString`. `keyName` is kept for display purposes
    /// ("my-laptop-key").
    enum AuthMethod: Codable, Hashable {
        case password
        case sshKey(keyName: String)
    }
}
