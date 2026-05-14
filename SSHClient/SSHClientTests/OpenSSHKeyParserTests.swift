import XCTest
@testable import SSHClient

final class OpenSSHKeyParserTests: XCTestCase {
    func testParsesEd25519OpenSSHKey() throws {
        // Should not throw — the parser must produce a valid NIOSSHPrivateKey
        // for the committed ed25519 test key.
        _ = try OpenSSHKeyParser.parse(TestKeys.ed25519OpenSSH)
    }

    func testTolerantOfSurroundingWhitespace() throws {
        let padded = "\n\n  " + TestKeys.ed25519OpenSSH + "  \n"
        _ = try OpenSSHKeyParser.parse(padded)
    }

    func testRejectsMissingMarkers() {
        let body = TestKeys.ed25519OpenSSH
            .replacingOccurrences(of: "-----BEGIN OPENSSH PRIVATE KEY-----", with: "")
            .replacingOccurrences(of: "-----END OPENSSH PRIVATE KEY-----", with: "")
        XCTAssertThrowsError(try OpenSSHKeyParser.parse(body)) { error in
            assertMalformed(error)
        }
    }

    func testRejectsGarbage() {
        XCTAssertThrowsError(try OpenSSHKeyParser.parse("not a key at all"))
        XCTAssertThrowsError(try OpenSSHKeyParser.parse(""))
    }

    func testRejectsNonBase64Body() {
        let bad = """
        -----BEGIN OPENSSH PRIVATE KEY-----
        !!!not base64!!!
        -----END OPENSSH PRIVATE KEY-----
        """
        XCTAssertThrowsError(try OpenSSHKeyParser.parse(bad)) { error in
            assertMalformed(error)
        }
    }

    func testRejectsEncryptedKey() {
        // Forge a structurally-valid envelope whose `cipher` field is anything
        // other than "none". The parser should bail with `.encrypted` before
        // it tries to decrypt anything.
        var blob = Data("openssh-key-v1\0".utf8)
        blob.append(sshString("aes256-ctr"))   // cipher
        blob.append(sshString("bcrypt"))       // kdfname
        blob.append(sshString(""))             // kdfoptions
        blob.append(uint32(1))                  // numKeys
        blob.append(sshString(""))             // (skipped) public-key blob
        blob.append(sshString(""))             // (skipped) private blob
        let pem = wrap(blob)
        XCTAssertThrowsError(try OpenSSHKeyParser.parse(pem)) { error in
            guard case OpenSSHKeyError.encrypted = error else {
                XCTFail("expected .encrypted, got \(error)"); return
            }
        }
    }

    func testRejectsUnsupportedAlgorithm() {
        // Build a "none"-cipher envelope whose key type is something we don't
        // support (e.g. "ssh-rsa"). Parser should surface
        // `.unsupportedAlgorithm`.
        var priv = Data()
        priv.append(uint32(0xCAFEBABE))         // checkint1
        priv.append(uint32(0xCAFEBABE))         // checkint2 (must match)
        priv.append(sshString("ssh-rsa"))      // unsupported keytype

        var blob = Data("openssh-key-v1\0".utf8)
        blob.append(sshString("none"))         // cipher
        blob.append(sshString("none"))         // kdfname
        blob.append(sshString(""))             // kdfoptions
        blob.append(uint32(1))                  // numKeys
        blob.append(sshString(""))             // public-key blob (skipped)
        blob.append(sshString(priv))           // private blob

        let pem = wrap(blob)
        XCTAssertThrowsError(try OpenSSHKeyParser.parse(pem)) { error in
            guard case OpenSSHKeyError.unsupportedAlgorithm(let name) = error else {
                XCTFail("expected unsupportedAlgorithm, got \(error)"); return
            }
            XCTAssertEqual(name, "ssh-rsa")
        }
    }

    // MARK: - helpers

    private func assertMalformed(_ error: Error, file: StaticString = #filePath, line: UInt = #line) {
        guard case OpenSSHKeyError.malformed = error else {
            XCTFail("expected .malformed, got \(error)", file: file, line: line); return
        }
    }

    private func uint32(_ v: UInt32) -> Data {
        Data([UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
    }

    private func sshString(_ s: String) -> Data {
        sshString(Data(s.utf8))
    }

    private func sshString(_ d: Data) -> Data {
        uint32(UInt32(d.count)) + d
    }

    private func wrap(_ blob: Data) -> String {
        let b64 = blob.base64EncodedString()
        let chunked = stride(from: 0, to: b64.count, by: 70).map { i -> String in
            let start = b64.index(b64.startIndex, offsetBy: i)
            let end = b64.index(start, offsetBy: min(70, b64.count - i))
            return String(b64[start..<end])
        }.joined(separator: "\n")
        return """
        -----BEGIN OPENSSH PRIVATE KEY-----
        \(chunked)
        -----END OPENSSH PRIVATE KEY-----
        """
    }
}
