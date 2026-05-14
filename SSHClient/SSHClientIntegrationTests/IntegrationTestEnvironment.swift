import XCTest
import Foundation
import Network

/// Shared setup for tests that require the local docker sshds in
/// `test-servers/` (`docker compose up -d`). If the containers aren't
/// reachable we `XCTSkip` rather than fail — these tests are environment-
/// dependent and shouldn't break a green run for someone without docker.
enum IntegrationTestEnvironment {
    static let host = "192.168.64.1"
    static let passwordPort = 2222
    static let keyPort = 2223
    static let username = "testuser"
    static let password = "testpass"

    /// Probes both sshd ports with a short TCP connect. Returns the first
    /// missing port for a useful skip message, or nil when both are up.
    static func unreachableMessage(timeout: TimeInterval = 2) -> String? {
        for port in [passwordPort, keyPort] {
            if !canConnect(host: host, port: port, timeout: timeout) {
                return """
                Test sshd not reachable on \(host):\(port). \
                Start the containers with: \
                `cd test-servers && docker compose up -d`
                """
            }
        }
        return nil
    }

    /// Synchronous TCP probe. Uses Network.framework so we can apply a real
    /// per-attempt timeout (BSD `connect(2)` has none on the simulator).
    private static func canConnect(host: String, port: Int, timeout: TimeInterval) -> Bool {
        let conn = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(integerLiteral: UInt16(port)),
            using: .tcp
        )
        let queue = DispatchQueue(label: "probe.\(host).\(port)")
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                ok = true; sem.signal()
            case .failed, .cancelled:
                sem.signal()
            default:
                break
            }
        }
        conn.start(queue: queue)
        _ = sem.wait(timeout: .now() + timeout)
        conn.cancel()
        return ok
    }
}

/// Test-only keypairs. Same content as `test-servers/keys/`; embedded here
/// to keep the test bundle self-contained. If the keys are regenerated,
/// update both places (see `test-servers/README.md`).
enum IntegrationTestKeys {
    static let ed25519OpenSSH = """
    -----BEGIN OPENSSH PRIVATE KEY-----
    b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
    QyNTUxOQAAACCIynY1vil1RXdMXdoZf/ro3sMjj8tdYXDLWuU2hsM1agAAAKBrQtz9a0Lc
    /QAAAAtzc2gtZWQyNTUxOQAAACCIynY1vil1RXdMXdoZf/ro3sMjj8tdYXDLWuU2hsM1ag
    AAAEDC2KNPbQZcWmy8H3LdKW/L5v3T1YqdVGRf1NxbB9l6l4jKdjW+KXVFd0xd2hl/+uje
    wyOPy11hcMta5TaGwzVqAAAAG2lvcy1zc2gtY2xpZW50LWVkMjU1MTktdGVzdAEC
    -----END OPENSSH PRIVATE KEY-----
    """

    static let ecdsaP256PKCS8 = """
    -----BEGIN PRIVATE KEY-----
    MIIBeQIBADCCAQMGByqGSM49AgEwgfcCAQEwLAYHKoZIzj0BAQIhAP////8AAAAB
    AAAAAAAAAAAAAAAA////////////////MFsEIP////8AAAABAAAAAAAAAAAAAAAA
    ///////////////8BCBaxjXYqjqT57PrvVV2mIa8ZR0GsMxTsPY7zjw+J9JgSwMV
    AMSdNgiG5wSTamZ44ROdJreBn36QBEEEaxfR8uEsQkf4vOblY6RA8ncDfYEt6zOg
    9KE5RdiYwpZP40Li/hp/m47n60p8D54WK84zV2sxXs7LtkBoN79R9QIhAP////8A
    AAAA//////////+85vqtpxeehPO5ysL8YyVRAgEBBG0wawIBAQQgWK99odWHtW4Q
    bRoLbYaIqvzIVSErsyJmgtfp3+llxh+hRANCAASXUe2zfaKpR4AYg3hSeuIqjUzw
    2q/N3H35xMNAlyxr366IZPNKYrhmXyhcVAJUv+uWsJ+Y8WbUyh76TnFQBbHS
    -----END PRIVATE KEY-----
    """
}
