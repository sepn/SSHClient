import XCTest
import Crypto
@testable import SSHClient

final class KnownHostsStoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var store: KnownHostsStore!

    override func setUp() {
        super.setUp()
        // Isolated UserDefaults so tests don't pollute the shared standard
        // suite (or the user's actual app state when run on a device).
        suiteName = "KnownHostsStoreTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        store = KnownHostsStore(defaults: defaults)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testStoreAndRetrieveRoundTrip() {
        XCTAssertNil(store.storedKey(host: "h", port: 22))
        store.remember(host: "h", port: 22, openSSHPublicKey: "ssh-rsa AAAA...")
        XCTAssertEqual(store.storedKey(host: "h", port: 22), "ssh-rsa AAAA...")
    }

    func testForgetRemovesEntry() {
        store.remember(host: "h", port: 22, openSSHPublicKey: "ssh-rsa AAAA...")
        store.forget(host: "h", port: 22)
        XCTAssertNil(store.storedKey(host: "h", port: 22))
    }

    func testEntriesAreScopedByHostPort() {
        store.remember(host: "h", port: 22, openSSHPublicKey: "key-22")
        store.remember(host: "h", port: 2222, openSSHPublicKey: "key-2222")
        XCTAssertEqual(store.storedKey(host: "h", port: 22), "key-22")
        XCTAssertEqual(store.storedKey(host: "h", port: 2222), "key-2222")
    }

    func testFingerprintMatchesSSHKeygenFormat() {
        // Known vector: SHA256 digest of the bytes "hello", base64 with
        // trailing '=' stripped — same shape ssh-keygen -lf produces.
        let dummyKey = "ssh-fake \(Data("hello".utf8).base64EncodedString())"
        let expected = "SHA256:" + Data(SHA256.hash(data: Data("hello".utf8)))
            .base64EncodedString()
            .trimmingCharacters(in: CharacterSet(charactersIn: "="))
        XCTAssertEqual(KnownHostsStore.fingerprint(openSSHPublicKey: dummyKey), expected)
    }

    func testFingerprintHandlesUnparseableKey() {
        XCTAssertEqual(
            KnownHostsStore.fingerprint(openSSHPublicKey: "not-a-key"),
            "SHA256:<unparseable>"
        )
    }
}
