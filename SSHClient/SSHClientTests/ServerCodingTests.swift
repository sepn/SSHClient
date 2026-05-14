import XCTest
@testable import SSHClient

final class ServerCodingTests: XCTestCase {
    func testRoundTripPasswordAuth() throws {
        let s = Server(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
            name: "prod",
            ipAddress: "10.0.0.1",
            port: 22,
            username: "root",
            authMethod: .password,
            useTmux: true
        )
        let data = try JSONEncoder().encode(s)
        let decoded = try JSONDecoder().decode(Server.self, from: data)
        XCTAssertEqual(decoded, s)
    }

    func testRoundTripSSHKeyAuth() throws {
        let s = Server(
            id: UUID(),
            name: "key-server",
            ipAddress: "192.168.1.5",
            port: 2222,
            username: "deploy",
            authMethod: .sshKey(keyName: "laptop"),
            useTmux: false
        )
        let data = try JSONEncoder().encode(s)
        let decoded = try JSONDecoder().decode(Server.self, from: data)
        XCTAssertEqual(decoded, s)
    }

    func testLegacyJSONWithoutUseTmuxDefaultsToFalse() throws {
        // Pre-tmux servers persisted before `useTmux` was added must still
        // decode — `useTmux` should default to `false`. We get a guaranteed-
        // accurate "legacy" payload by encoding a current Server and stripping
        // the `useTmux` key, sidestepping any guesses about the synthesized
        // shape of `Server.AuthMethod`.
        let original = Server(
            id: UUID(),
            name: "legacy",
            ipAddress: "1.2.3.4",
            port: 22,
            username: "root",
            authMethod: .password,
            useTmux: true
        )
        let data = try JSONEncoder().encode(original)
        var dict = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        dict.removeValue(forKey: "useTmux")
        let stripped = try JSONSerialization.data(withJSONObject: dict)

        let decoded = try JSONDecoder().decode(Server.self, from: stripped)
        XCTAssertEqual(decoded.name, "legacy")
        XCTAssertFalse(decoded.useTmux)
    }
}
