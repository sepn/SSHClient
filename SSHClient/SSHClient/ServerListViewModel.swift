import Foundation

class ServerListViewModel: ObservableObject {
    @Published var servers: [Server] = []

    private let userDefaultsKey = "servers"

    init() {
        loadServers()
    }

    func addServer(_ server: Server) {
        servers.append(server)
        saveServers()
    }

    func deleteServer(at offsets: IndexSet) {
        for index in offsets {
            KeychainStore.shared.delete(servers[index].id.uuidString)
        }
        servers.remove(atOffsets: offsets)
        saveServers()
    }

    func delete(_ server: Server) {
        guard let idx = servers.firstIndex(where: { $0.id == server.id }) else { return }
        deleteServer(at: IndexSet(integer: idx))
    }

    private func saveServers() {
        if let encoded = try? JSONEncoder().encode(servers) {
            UserDefaults.standard.set(encoded, forKey: userDefaultsKey)
        }
    }

    private func loadServers() {
        guard let data = UserDefaults.standard.data(forKey: userDefaultsKey) else { return }
        if let decoded = try? JSONDecoder().decode([Server].self, from: data) {
            servers = decoded
            return
        }
        if let legacy = try? JSONDecoder().decode([LegacyServer].self, from: data) {
            servers = legacy.map { $0.migrated() }
            saveServers()
        }
    }
}

/// Pre-Keychain on-disk shape: secrets were stored inline in UserDefaults.
/// Decoded on first launch after the upgrade so we can move secrets into the
/// Keychain and rewrite the on-disk store with the new shape.
private struct LegacyServer: Codable {
    let id: UUID
    let name: String
    let ipAddress: String
    let port: Int
    let username: String
    let authMethod: LegacyAuthMethod

    enum LegacyAuthMethod: Codable {
        case password(String)
        case sshKey(privateKey: String)
    }

    func migrated() -> Server {
        let auth: Server.AuthMethod
        switch authMethod {
        case .password(let pw):
            KeychainStore.shared.set(pw, for: id.uuidString)
            auth = .password
        case .sshKey(let pem):
            KeychainStore.shared.set(pem, for: id.uuidString)
            auth = .sshKey(keyName: "imported")
        }
        return Server(id: id, name: name, ipAddress: ipAddress, port: port, username: username, authMethod: auth, useTmux: false, tmuxPath: nil)
    }
}
