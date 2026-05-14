import Foundation

/// Test-only keypairs from `test-servers/keys/`. These keys ONLY authorize
/// `testuser` against the local docker sshds — never reuse them anywhere real.
/// If you regenerate the keys (see `test-servers/README.md`), update these
/// literals to match.
enum TestKeys {
    static let ed25519OpenSSH = """
    -----BEGIN OPENSSH PRIVATE KEY-----
    b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
    QyNTUxOQAAACCIynY1vil1RXdMXdoZf/ro3sMjj8tdYXDLWuU2hsM1agAAAKBrQtz9a0Lc
    /QAAAAtzc2gtZWQyNTUxOQAAACCIynY1vil1RXdMXdoZf/ro3sMjj8tdYXDLWuU2hsM1ag
    AAAEDC2KNPbQZcWmy8H3LdKW/L5v3T1YqdVGRf1NxbB9l6l4jKdjW+KXVFd0xd2hl/+uje
    wyOPy11hcMta5TaGwzVqAAAAG2lvcy1zc2gtY2xpZW50LWVkMjU1MTktdGVzdAEC
    -----END OPENSSH PRIVATE KEY-----
    """
}
