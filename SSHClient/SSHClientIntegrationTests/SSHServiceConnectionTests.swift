import XCTest
import NIOCore
@testable import SSHClient

/// End-to-end auth/connect tests against the local docker sshds in
/// `test-servers/`. These are real SSH sessions, so they're slower than
/// unit tests (~tens-of-ms each) and depend on docker being up.
final class SSHServiceConnectionTests: XCTestCase {
    /// Auto-trust host-key prompt — we're connecting to throwaway local
    /// containers; the prompt is purely user-interaction plumbing here.
    private let autoTrust: HostKeyPromptHandler = { _, decide in decide(true) }

    /// Track keychain accounts written by individual tests so tearDown can
    /// drop them and not leak entries into the simulator's keychain.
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

    // MARK: - happy paths

    func testConnectsWithPasswordAuth() throws {
        let server = makeServer(port: IntegrationTestEnvironment.passwordPort, authMethod: .password)
        seedKeychain(server.id.uuidString, value: IntegrationTestEnvironment.password)

        let service = SSHService()
        defer { service.disconnect() }

        try awaitFuture(
            service.connect(to: server, hostKeyPrompt: autoTrust),
            timeout: 5,
            description: "password auth"
        )
    }

    func testConnectsWithEd25519OpenSSHKey() throws {
        let server = makeServer(port: IntegrationTestEnvironment.keyPort,
                                authMethod: .sshKey(keyName: "ed25519"))
        seedKeychain(server.id.uuidString, value: IntegrationTestKeys.ed25519OpenSSH)

        let service = SSHService()
        defer { service.disconnect() }

        try awaitFuture(
            service.connect(to: server, hostKeyPrompt: autoTrust),
            timeout: 5,
            description: "ed25519 OpenSSH key auth"
        )
    }

    func testConnectsWithECDSAP256PKCS8Key() throws {
        let server = makeServer(port: IntegrationTestEnvironment.keyPort,
                                authMethod: .sshKey(keyName: "ecdsa-p256"))
        seedKeychain(server.id.uuidString, value: IntegrationTestKeys.ecdsaP256PKCS8)

        let service = SSHService()
        defer { service.disconnect() }

        try awaitFuture(
            service.connect(to: server, hostKeyPrompt: autoTrust),
            timeout: 5,
            description: "ECDSA P-256 PKCS8 key auth"
        )
    }

    /// Full end-to-end smoke: opens an SSH session, exec'es `echo`, captures
    /// stdout, tears down. Same path the navigator's session-list fetch
    /// uses, so a regression here = the navigator is broken.
    func testRunCapturedReturnsCommandOutput() throws {
        let server = makeServer(port: IntegrationTestEnvironment.passwordPort, authMethod: .password)
        seedKeychain(server.id.uuidString, value: IntegrationTestEnvironment.password)

        let exp = expectation(description: "runCaptured echo")
        var captured: Result<String, Error>?
        SSHService.runCaptured(
            on: server,
            command: "echo hello-from-test",
            hostKeyPrompt: autoTrust
        ).whenComplete { result in
            captured = result
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5)

        switch captured {
        case .success(let output):
            XCTAssertTrue(output.contains("hello-from-test"),
                          "expected 'hello-from-test' in output, got: \(output)")
        case .failure(let error):
            XCTFail("runCaptured failed: \(error)")
        case nil:
            XCTFail("no result captured")
        }
    }

    // MARK: - regressions

    /// Regression for the auth-hang bug fixed last session. Connecting
    /// without a stored credential used to sit for sshd's 120s
    /// `LoginGraceTime` before failing with "Connection closed". We now
    /// pre-flight the keychain and fail before the TCP connect.
    func testFailsFastWhenNoStoredCredential() throws {
        // Deliberately do NOT seed the keychain.
        let server = makeServer(port: IntegrationTestEnvironment.passwordPort, authMethod: .password)

        let service = SSHService()
        defer { service.disconnect() }

        let started = Date()
        do {
            try awaitFuture(
                service.connect(to: server, hostKeyPrompt: autoTrust),
                timeout: 2,
                description: "missing-credential fast-fail"
            )
            XCTFail("expected connect to fail when no credential is stored")
        } catch {
            // Expected. We just need to confirm we didn't hang.
        }
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 1.0, "connect should fail fast (took \(elapsed)s)")
    }

    /// `connect()` itself must surface auth failure — a wrong-password
    /// connect used to resolve successfully (TCP+transport up) and only
    /// fail later when something tried to open a child channel. After
    /// chaining `connect()`'s future on `UserAuthSuccessEvent` it now
    /// fails directly with `authenticationFailed`.
    func testConnectFailsPromptlyOnWrongPassword() throws {
        let server = makeServer(port: IntegrationTestEnvironment.passwordPort, authMethod: .password)
        seedKeychain(server.id.uuidString, value: "definitely-not-the-password")

        let service = SSHService()
        defer { service.disconnect() }

        let started = Date()
        do {
            try awaitFuture(
                service.connect(to: server, hostKeyPrompt: autoTrust),
                timeout: 10,
                description: "wrong-password connect fail"
            )
            XCTFail("expected connect to fail with wrong password")
        } catch {
            // Expected.
        }
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 5.0, "wrong-password should fail well under LoginGraceTime (took \(elapsed)s)")
    }

    /// Same scenario through `runCaptured` — kept as a regression for the
    /// channel-close fallback path (the navigator's session-list fetch
    /// originally hung here for sshd's 120s LoginGraceTime).
    func testRunCapturedFailsPromptlyOnWrongPassword() throws {
        let server = makeServer(port: IntegrationTestEnvironment.passwordPort, authMethod: .password)
        seedKeychain(server.id.uuidString, value: "definitely-not-the-password")

        let started = Date()
        do {
            try awaitFuture(
                SSHService.runCaptured(
                    on: server,
                    command: "echo unreachable",
                    hostKeyPrompt: autoTrust
                ),
                timeout: 10,
                description: "wrong-password runCaptured fail"
            )
            XCTFail("expected runCaptured to fail with wrong password")
        } catch {
            // Expected.
        }
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 10.0, "wrong-password should fail well under LoginGraceTime (took \(elapsed)s)")
    }

    func testFailsFastWhenStoredKeyIsUnparseable() throws {
        let server = makeServer(port: IntegrationTestEnvironment.keyPort,
                                authMethod: .sshKey(keyName: "junk"))
        seedKeychain(server.id.uuidString, value: "this is not a private key")

        let service = SSHService()
        defer { service.disconnect() }

        let started = Date()
        do {
            try awaitFuture(
                service.connect(to: server, hostKeyPrompt: autoTrust),
                timeout: 2,
                description: "bad-key fast-fail"
            )
            XCTFail("expected connect to fail with unparseable key")
        } catch {
            // Expected.
        }
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 1.0, "unparseable key should fail before TCP open (took \(elapsed)s)")
    }

    // MARK: - helpers

    private func makeServer(port: Int, authMethod: Server.AuthMethod) -> Server {
        Server(
            id: UUID(),
            name: "integration-test",
            ipAddress: IntegrationTestEnvironment.host,
            port: port,
            username: IntegrationTestEnvironment.username,
            authMethod: authMethod,
            useTmux: false
        )
    }

    private func seedKeychain(_ account: String, value: String) {
        KeychainStore.shared.set(value, for: account)
        keychainAccounts.append(account)
    }

    /// Bridge an EventLoopFuture to synchronous test code with a deadline.
    /// Throws on failure or timeout.
    private func awaitFuture<T>(
        _ future: EventLoopFuture<T>,
        timeout: TimeInterval,
        description: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let exp = expectation(description: description)
        var captured: Result<T, Error>?
        future.whenComplete { result in
            captured = result
            exp.fulfill()
        }
        let waited = XCTWaiter().wait(for: [exp], timeout: timeout)
        guard waited == .completed else {
            throw NSError(
                domain: "awaitFuture",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "\(description): timed out after \(timeout)s"]
            )
        }
        switch captured {
        case .success: return
        case .failure(let error): throw error
        case nil:
            throw NSError(domain: "awaitFuture", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "no result captured"])
        }
    }
}
