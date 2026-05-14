import XCTest
import NIOCore
@testable import SSHClient

/// Wire-format round-trip tests for `SFTPCodec` and the SFTP-specific
/// `ByteBuffer` helpers. Doesn't talk to a real server — that's covered by
/// the integration tests.
final class SFTPCodecTests: XCTestCase {
    // MARK: - String helpers

    func testWriteAndReadSFTPString() {
        var buffer = ByteBuffer()
        buffer.writeSFTPString("hello world")

        // Wire layout: u32 length (11) + bytes.
        XCTAssertEqual(buffer.readableBytes, 4 + 11)
        XCTAssertEqual(buffer.readSFTPString(), "hello world")
    }

    func testEmptySFTPString() {
        var buffer = ByteBuffer()
        buffer.writeSFTPString("")
        XCTAssertEqual(buffer.readableBytes, 4)
        XCTAssertEqual(buffer.readSFTPString(), "")
    }

    func testSFTPStringRoundTripUTF8() {
        // Non-ASCII paths matter: a remote dir like "résumé" should survive.
        var buffer = ByteBuffer()
        buffer.writeSFTPString("résumé/プロジェクト")
        XCTAssertEqual(buffer.readSFTPString(), "résumé/プロジェクト")
    }

    func testReadSFTPStringFailsOnTruncatedLength() {
        var buffer = ByteBuffer()
        buffer.writeBytes([0x00, 0x00])  // only 2 bytes of the u32 length
        XCTAssertNil(buffer.readSFTPString())
    }

    func testReadSFTPStringFailsWhenBodyShorterThanLength() {
        var buffer = ByteBuffer()
        buffer.writeInteger(UInt32(10))  // claims 10 bytes
        buffer.writeBytes([0x41, 0x42, 0x43])  // only 3 bytes follow
        XCTAssertNil(buffer.readSFTPString())
    }

    // MARK: - Attributes

    /// Minimal attrs: flags=0 means "nothing further". Should consume only
    /// the u32 flags word.
    func testReadAttrsWithNoFlags() {
        var buffer = ByteBuffer()
        buffer.writeInteger(UInt32(0))
        let attrs = SFTPCodec.readAttrs(&buffer)
        XCTAssertNotNil(attrs)
        XCTAssertNil(attrs?.size)
        XCTAssertNil(attrs?.permissions)
        XCTAssertEqual(buffer.readableBytes, 0)
    }

    /// Size-only attrs: flags=ATTR_SIZE, then a u64.
    func testReadAttrsWithSize() {
        var buffer = ByteBuffer()
        buffer.writeInteger(SFTPCodec.SSH_FILEXFER_ATTR_SIZE)
        buffer.writeInteger(UInt64(12_345))
        let attrs = SFTPCodec.readAttrs(&buffer)
        XCTAssertEqual(attrs?.size, 12_345)
    }

    /// All four standard fields packed in spec order: size, uid/gid,
    /// permissions, atime/mtime. Verifies we walk past UID/GID and times
    /// even when we only care about size + permissions.
    func testReadAttrsFullPosixSet() {
        var buffer = ByteBuffer()
        let flags = SFTPCodec.SSH_FILEXFER_ATTR_SIZE
            | SFTPCodec.SSH_FILEXFER_ATTR_UIDGID
            | SFTPCodec.SSH_FILEXFER_ATTR_PERMISSIONS
            | SFTPCodec.SSH_FILEXFER_ATTR_ACMODTIME
        buffer.writeInteger(flags)
        buffer.writeInteger(UInt64(99))                          // size
        buffer.writeInteger(UInt32(1000))                        // uid
        buffer.writeInteger(UInt32(1000))                        // gid
        buffer.writeInteger(UInt32(0o040755))                    // permissions = dir
        buffer.writeInteger(UInt32(1_700_000_000))               // atime
        buffer.writeInteger(UInt32(1_700_000_000))               // mtime
        // Marker so we can confirm the reader stopped at the right place.
        buffer.writeBytes([0xDE, 0xAD])

        let attrs = SFTPCodec.readAttrs(&buffer)
        XCTAssertEqual(attrs?.size, 99)
        XCTAssertEqual(attrs?.permissions, 0o040755)
        XCTAssertTrue(attrs?.isDirectory ?? false)
        XCTAssertFalse(attrs?.isSymlink ?? true)
        XCTAssertEqual(buffer.readBytes(length: 2), [0xDE, 0xAD])
    }

    func testReadAttrsRecognizesSymlink() {
        var buffer = ByteBuffer()
        buffer.writeInteger(SFTPCodec.SSH_FILEXFER_ATTR_PERMISSIONS)
        buffer.writeInteger(UInt32(0o120777))  // S_IFLNK
        let attrs = SFTPCodec.readAttrs(&buffer)
        XCTAssertTrue(attrs?.isSymlink ?? false)
        XCTAssertFalse(attrs?.isDirectory ?? true)
    }

    /// Extended attrs come last and carry a (count, [(name,value), ...])
    /// trailer. Reader must skip them cleanly even though we don't surface
    /// the values.
    func testReadAttrsSkipsExtendedAttributes() {
        var buffer = ByteBuffer()
        buffer.writeInteger(
            SFTPCodec.SSH_FILEXFER_ATTR_SIZE | SFTPCodec.SSH_FILEXFER_ATTR_EXTENDED
        )
        buffer.writeInteger(UInt64(7))
        buffer.writeInteger(UInt32(2))                  // 2 extended pairs
        buffer.writeSFTPString("user.something")
        buffer.writeSFTPString("value-1")
        buffer.writeSFTPString("user.other")
        buffer.writeSFTPString("value-2")
        buffer.writeBytes([0xCA, 0xFE])                 // trailing marker

        let attrs = SFTPCodec.readAttrs(&buffer)
        XCTAssertEqual(attrs?.size, 7)
        XCTAssertEqual(buffer.readBytes(length: 2), [0xCA, 0xFE])
    }

    func testReadAttrsFailsOnTruncatedSize() {
        var buffer = ByteBuffer()
        buffer.writeInteger(SFTPCodec.SSH_FILEXFER_ATTR_SIZE)
        buffer.writeBytes([0x00])  // size requires 8 bytes; we have 1
        XCTAssertNil(SFTPCodec.readAttrs(&buffer))
    }

    // MARK: - STATUS payload

    func testParseStatusOk() {
        var buffer = ByteBuffer()
        buffer.writeInteger(SFTPCodec.SSH_FX_OK)
        buffer.writeSFTPString("")
        buffer.writeSFTPString("")  // language tag
        let parsed = SFTPCodec.parseStatus(buffer)
        XCTAssertEqual(parsed?.code, SFTPCodec.SSH_FX_OK)
        XCTAssertEqual(parsed?.message, "")
    }

    func testParseStatusEOF() {
        var buffer = ByteBuffer()
        buffer.writeInteger(SFTPCodec.SSH_FX_EOF)
        buffer.writeSFTPString("End of file")
        buffer.writeSFTPString("en")
        let parsed = SFTPCodec.parseStatus(buffer)
        XCTAssertEqual(parsed?.code, SFTPCodec.SSH_FX_EOF)
        XCTAssertEqual(parsed?.message, "End of file")
    }

    func testParseStatusPermissionDenied() {
        var buffer = ByteBuffer()
        buffer.writeInteger(SFTPCodec.SSH_FX_PERMISSION_DENIED)
        buffer.writeSFTPString("Permission denied")
        buffer.writeSFTPString("")
        let parsed = SFTPCodec.parseStatus(buffer)
        XCTAssertEqual(parsed?.code, SFTPCodec.SSH_FX_PERMISSION_DENIED)
        XCTAssertEqual(parsed?.message, "Permission denied")
    }

    func testParseStatusFailsOnTruncated() {
        var buffer = ByteBuffer()
        buffer.writeInteger(SFTPCodec.SSH_FX_OK)
        // Missing message + language tag entirely.
        XCTAssertNil(SFTPCodec.parseStatus(buffer))
    }

    // MARK: - PacketType

    func testPacketTypeFromKnownByte() {
        XCTAssertEqual(SFTPPacketType(rawValue: SFTPCodec.SSH_FXP_VERSION), .version)
        XCTAssertEqual(SFTPPacketType(rawValue: SFTPCodec.SSH_FXP_STATUS), .status)
        XCTAssertEqual(SFTPPacketType(rawValue: SFTPCodec.SSH_FXP_HANDLE), .handle)
        XCTAssertEqual(SFTPPacketType(rawValue: SFTPCodec.SSH_FXP_DATA), .data)
        XCTAssertEqual(SFTPPacketType(rawValue: SFTPCodec.SSH_FXP_NAME), .name)
        XCTAssertEqual(SFTPPacketType(rawValue: SFTPCodec.SSH_FXP_ATTRS), .attrs)
    }

    func testPacketTypeFromUnknownByte() {
        XCTAssertEqual(SFTPPacketType(rawValue: 99), .unknown(99))
    }
}
