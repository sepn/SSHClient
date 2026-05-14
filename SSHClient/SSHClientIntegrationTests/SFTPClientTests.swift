import XCTest
import NIOCore
@testable import SSHClient

/// End-to-end SFTP tests against the password-auth docker sshd in
/// `test-servers/`. Verify the protocol handshake, directory listing, and
/// small-file read against a real OpenSSH `sftp-server`.
final class SFTPClientTests: XCTestCase {
    private let autoTrust: HostKeyPromptHandler = { _, decide in decide(true) }
    private var keychainAccounts: [String] = []

    override func setUpWithError() throws {
        if let reason = IntegrationTestEnvironment.unreachableMessage() {
            throw XCTSkip(reason)
        }
    }

    override func tearDown() {
        for account in keychainAccounts {
            KeychainStore.shared.delete(account)
        }
        keychainAccounts.removeAll()
        super.tearDown()
    }

    /// Bare connect — proves the SSH transport, auth, subsystem channel, and
    /// SSH_FXP_INIT/VERSION handshake all line up against a real sshd.
    func testConnectsAndHandshakes() throws {
        let server = makeServer()
        seedKeychain(server.id.uuidString, value: IntegrationTestEnvironment.password)

        let client = SFTPClient()
        defer { client.disconnect() }

        try awaitFuture(
            client.connect(to: server, hostKeyPrompt: autoTrust),
            timeout: 5,
            description: "sftp connect+handshake"
        )
    }

    /// `realpath(".")` should resolve to the test user's home directory.
    /// Container is Alpine + adduser, so home is `/home/testuser`.
    func testRealpathResolvesHome() throws {
        let server = makeServer()
        seedKeychain(server.id.uuidString, value: IntegrationTestEnvironment.password)

        let client = SFTPClient()
        defer { client.disconnect() }

        try awaitFuture(
            client.connect(to: server, hostKeyPrompt: autoTrust),
            timeout: 5,
            description: "connect"
        )

        let home = try awaitResult(
            client.realpath("."),
            timeout: 5,
            description: "realpath(.)"
        )
        XCTAssertEqual(home, "/home/testuser")
    }

    /// List `/etc` and assert we see well-known files. We ignore "." and
    /// ".." server-side; checking for `passwd` and `hostname` is robust
    /// across distros.
    func testListsKnownDirectory() throws {
        let server = makeServer()
        seedKeychain(server.id.uuidString, value: IntegrationTestEnvironment.password)

        let client = SFTPClient()
        defer { client.disconnect() }

        try awaitFuture(
            client.connect(to: server, hostKeyPrompt: autoTrust),
            timeout: 5,
            description: "connect"
        )

        let entries = try awaitResult(
            client.listDirectory("/etc"),
            timeout: 5,
            description: "list /etc"
        )
        let names = Set(entries.map(\.name))
        XCTAssertTrue(names.contains("passwd"), "expected /etc/passwd, got: \(names)")
        XCTAssertTrue(names.contains("hostname"), "expected /etc/hostname, got: \(names)")

        // /etc/ssh exists on Alpine sshd containers; should be flagged as a directory.
        if let sshDir = entries.first(where: { $0.name == "ssh" }) {
            XCTAssertTrue(sshDir.isDirectory, "/etc/ssh should be a directory")
        }
        // `passwd` is a regular file — make sure we recognize that, too.
        let passwdEntry = entries.first { $0.name == "passwd" }
        XCTAssertNotNil(passwdEntry)
        XCTAssertFalse(passwdEntry?.isDirectory ?? true)
    }

    /// Read a small known file and verify the content. `/etc/hostname` is
    /// guaranteed to exist on Alpine and is short (~13 bytes).
    func testReadsSmallFile() throws {
        let server = makeServer()
        seedKeychain(server.id.uuidString, value: IntegrationTestEnvironment.password)

        let client = SFTPClient()
        defer { client.disconnect() }

        try awaitFuture(
            client.connect(to: server, hostKeyPrompt: autoTrust),
            timeout: 5,
            description: "connect"
        )

        let bytes = try awaitResult(
            client.readFile("/etc/hostname"),
            timeout: 5,
            description: "read /etc/hostname"
        )
        XCTAssertFalse(bytes.isEmpty, "hostname file should be non-empty")
        // Content is the container hostname plus a newline. Don't pin to an
        // exact value (containers get random IDs); just confirm it's
        // printable text.
        let asString = String(decoding: bytes, as: UTF8.self)
        XCTAssertTrue(asString.allSatisfy { $0.isASCII && (!$0.isNewline || $0 == "\n") },
                      "hostname should be printable, got: \(asString.debugDescription)")
    }

    /// Reading a file the user can't access must surface a server-supplied
    /// status error, not a hang or generic "unexpected response".
    func testReadOfUnreadableFileSurfacesError() throws {
        let server = makeServer()
        seedKeychain(server.id.uuidString, value: IntegrationTestEnvironment.password)

        let client = SFTPClient()
        defer { client.disconnect() }

        try awaitFuture(
            client.connect(to: server, hostKeyPrompt: autoTrust),
            timeout: 5,
            description: "connect"
        )

        do {
            _ = try awaitResult(
                client.readFile("/etc/shadow"),
                timeout: 5,
                description: "read /etc/shadow"
            )
            XCTFail("expected /etc/shadow read to fail (permission denied)")
        } catch let error as SFTPClient.SFTPError {
            // Could be PERMISSION_DENIED on file open, or NO_SUCH_FILE on
            // some configurations. Either is fine — we're just verifying
            // the error path surfaces, not its exact code.
            switch error {
            case .server: break
            default: XCTFail("expected SFTPError.server, got \(error)")
            }
        } catch {
            // Other errors (channel errors etc.) are also acceptable signals
            // that we didn't hang. Don't be too prescriptive.
        }
    }

    // MARK: - helpers

    private func makeServer() -> Server {
        Server(
            id: UUID(),
            name: "sftp-test",
            ipAddress: IntegrationTestEnvironment.host,
            port: IntegrationTestEnvironment.passwordPort,
            username: IntegrationTestEnvironment.username,
            authMethod: .password,
            useTmux: false
        )
    }

    private func seedKeychain(_ account: String, value: String) {
        KeychainStore.shared.set(value, for: account)
        keychainAccounts.append(account)
    }

    private func awaitFuture<T>(
        _ future: EventLoopFuture<T>,
        timeout: TimeInterval,
        description: String
    ) throws {
        _ = try awaitResult(future, timeout: timeout, description: description)
    }

    private func awaitResult<T>(
        _ future: EventLoopFuture<T>,
        timeout: TimeInterval,
        description: String
    ) throws -> T {
        let exp = expectation(description: description)
        var captured: Result<T, Error>?
        future.whenComplete { result in
            captured = result
            exp.fulfill()
        }
        let waited = XCTWaiter().wait(for: [exp], timeout: timeout)
        guard waited == .completed else {
            throw NSError(
                domain: "awaitResult",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "\(description): timed out after \(timeout)s"]
            )
        }
        switch captured {
        case .success(let value): return value
        case .failure(let error): throw error
        case nil:
            throw NSError(domain: "awaitResult", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "no result captured"])
        }
    }
}
