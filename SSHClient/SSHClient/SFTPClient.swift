import Foundation
import NIOCore
import NIOPosix
import NIOSSH

/// Tiny SFTP-v3 client for browsing remote files.
///
/// Owns its own `SSHService` and a single subsystem channel running `sftp` —
/// kept isolated from the terminal session's channel so opening the file
/// browser doesn't disturb a live shell. One file browser session = one
/// SFTPClient instance = one SSH connection.
///
/// MVP scope: `connect`, `realpath`, `listDirectory`, `readFile`, `disconnect`.
/// Upload / delete / rename are deliberately out of scope on this slice.
final class SFTPClient {
    enum SFTPError: LocalizedError {
        case notConnected
        case unexpectedResponse
        case server(code: UInt32, message: String)
        case versionMismatch(server: UInt32)

        var errorDescription: String? {
            switch self {
            case .notConnected: return "SFTP not connected"
            case .unexpectedResponse: return "Unexpected SFTP response from server"
            case .server(_, let message): return message.isEmpty ? "SFTP server error" : message
            case .versionMismatch(let v): return "Server speaks SFTP v\(v); we only support v3"
            }
        }
    }

    /// One entry from a directory listing.
    struct File: Identifiable, Hashable {
        let name: String
        /// Server-supplied "long name" (ls -l style line). We don't parse it;
        /// it's useful for the UI as a fallback when attrs are sparse.
        let longname: String
        let size: UInt64?
        let isDirectory: Bool
        let isSymlink: Bool
        var id: String { name }
    }

    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private let sshService = SSHService()
    private var channelHandler: SFTPChannelHandler?

    /// The event loop the client's futures resolve on. Useful for callers
    /// that need to compose with `makeSucceededFuture` without spinning up
    /// their own NIO group.
    var eventLoop: EventLoop { group.next() }

    func connect(
        to server: Server,
        hostKeyPrompt: @escaping HostKeyPromptHandler
    ) -> EventLoopFuture<Void> {
        sshService.connect(to: server, hostKeyPrompt: hostKeyPrompt).flatMap { _ in
            self.sshService.openSFTPSubsystem().map { handler in
                self.channelHandler = handler
            }
        }.flatMap {
            self.handshake()
        }
    }

    func disconnect() {
        sshService.disconnect()
        let group = self.group
        DispatchQueue.global(qos: .utility).async {
            try? group.syncShutdownGracefully()
        }
    }

    /// Resolve a server-side path (e.g. `.`) to a canonical absolute path.
    /// `realpath(".")` is the standard way to ask for the home dir.
    func realpath(_ path: String) -> EventLoopFuture<String> {
        guard let handler = channelHandler else {
            return group.next().makeFailedFuture(SFTPError.notConnected)
        }
        var payload = ByteBuffer()
        payload.writeSFTPString(path)
        return handler.send(type: .realpath, payload: payload).flatMapThrowing { response in
            guard response.type == .name else {
                if response.type == .status, let parsed = SFTPCodec.parseStatus(response.payload) {
                    throw SFTPError.server(code: parsed.code, message: parsed.message)
                }
                throw SFTPError.unexpectedResponse
            }
            // SSH_FXP_NAME { count: u32, names: [{ filename, longname, attrs }] }
            // For realpath we expect exactly one entry.
            var p = response.payload
            guard let count = p.readInteger(as: UInt32.self), count >= 1,
                  let filename = p.readSFTPString() else {
                throw SFTPError.unexpectedResponse
            }
            return filename
        }
    }

    func listDirectory(_ path: String) -> EventLoopFuture<[File]> {
        guard let handler = channelHandler else {
            return group.next().makeFailedFuture(SFTPError.notConnected)
        }
        // OPENDIR → READDIR (loop until EOF) → CLOSE.
        var openPayload = ByteBuffer()
        openPayload.writeSFTPString(path)
        return handler.send(type: .opendir, payload: openPayload).flatMap { response -> EventLoopFuture<[File]> in
            guard response.type == .handle else {
                if response.type == .status, let parsed = SFTPCodec.parseStatus(response.payload) {
                    return handler.eventLoop.makeFailedFuture(SFTPError.server(code: parsed.code, message: parsed.message))
                }
                return handler.eventLoop.makeFailedFuture(SFTPError.unexpectedResponse)
            }
            var p = response.payload
            guard let handleBytes = p.readSFTPStringBytes() else {
                return handler.eventLoop.makeFailedFuture(SFTPError.unexpectedResponse)
            }
            return self.readAllDir(handler: handler, dirHandle: handleBytes)
        }
    }

    /// Read an entire file into memory. Suitable for small/medium files; we
    /// don't stream to disk yet. (Phase-2 SFTP work: stream + progress.)
    func readFile(_ path: String) -> EventLoopFuture<Data> {
        guard let handler = channelHandler else {
            return group.next().makeFailedFuture(SFTPError.notConnected)
        }
        var openPayload = ByteBuffer()
        openPayload.writeSFTPString(path)
        openPayload.writeInteger(UInt32(SFTPCodec.SSH_FXF_READ))
        // Empty attrs (flags = 0) — we're not setting anything on open.
        openPayload.writeInteger(UInt32(0))
        return handler.send(type: .open, payload: openPayload).flatMap { response -> EventLoopFuture<Data> in
            guard response.type == .handle else {
                if response.type == .status, let parsed = SFTPCodec.parseStatus(response.payload) {
                    return handler.eventLoop.makeFailedFuture(SFTPError.server(code: parsed.code, message: parsed.message))
                }
                return handler.eventLoop.makeFailedFuture(SFTPError.unexpectedResponse)
            }
            var p = response.payload
            guard let handleBytes = p.readSFTPStringBytes() else {
                return handler.eventLoop.makeFailedFuture(SFTPError.unexpectedResponse)
            }
            return self.readAllBytes(handler: handler, fileHandle: handleBytes)
        }
    }

    // MARK: - Internal

    private func handshake() -> EventLoopFuture<Void> {
        guard let handler = channelHandler else {
            return group.next().makeFailedFuture(SFTPError.notConnected)
        }
        return handler.sendInit().flatMapThrowing { serverVersion in
            // We negotiate only v3 — the broadly-compatible flavor every modern
            // OpenSSH speaks. Refuse anything else; later versions are
            // backwards-compatible at the wire level but introduce new field
            // semantics we'd have to test.
            guard serverVersion == 3 else {
                throw SFTPError.versionMismatch(server: serverVersion)
            }
        }
    }

    private func readAllDir(handler: SFTPChannelHandler, dirHandle: [UInt8]) -> EventLoopFuture<[File]> {
        var collected: [File] = []
        let promise = handler.eventLoop.makePromise(of: [File].self)

        func step() {
            var payload = ByteBuffer()
            payload.writeSFTPStringBytes(dirHandle)
            handler.send(type: .readdir, payload: payload).whenComplete { result in
                switch result {
                case .failure(let error):
                    self.closeHandle(handler: handler, handleBytes: dirHandle)
                    promise.fail(error)
                case .success(let response):
                    if response.type == .status {
                        // Either EOF (success terminator) or a real error.
                        let parsed = SFTPCodec.parseStatus(response.payload)
                        self.closeHandle(handler: handler, handleBytes: dirHandle)
                        if parsed?.code == SFTPCodec.SSH_FX_EOF {
                            promise.succeed(collected)
                        } else {
                            promise.fail(SFTPError.server(
                                code: parsed?.code ?? 0,
                                message: parsed?.message ?? ""
                            ))
                        }
                        return
                    }
                    guard response.type == .name else {
                        self.closeHandle(handler: handler, handleBytes: dirHandle)
                        promise.fail(SFTPError.unexpectedResponse)
                        return
                    }
                    var p = response.payload
                    guard let count = p.readInteger(as: UInt32.self) else {
                        self.closeHandle(handler: handler, handleBytes: dirHandle)
                        promise.fail(SFTPError.unexpectedResponse)
                        return
                    }
                    for _ in 0..<count {
                        guard let name = p.readSFTPString(),
                              let longname = p.readSFTPString(),
                              let attrs = SFTPCodec.readAttrs(&p) else {
                            self.closeHandle(handler: handler, handleBytes: dirHandle)
                            promise.fail(SFTPError.unexpectedResponse)
                            return
                        }
                        // Skip "." and ".." — UI doesn't need them; the navigator
                        // already knows how to go up.
                        if name == "." || name == ".." { continue }
                        collected.append(File(
                            name: name,
                            longname: longname,
                            size: attrs.size,
                            isDirectory: attrs.isDirectory,
                            isSymlink: attrs.isSymlink
                        ))
                    }
                    // Most servers return all entries in one batch but the spec
                    // permits chunking — keep asking until EOF.
                    step()
                }
            }
        }
        step()
        return promise.futureResult
    }

    private func readAllBytes(handler: SFTPChannelHandler, fileHandle: [UInt8]) -> EventLoopFuture<Data> {
        var data = Data()
        var offset: UInt64 = 0
        let chunkSize: UInt32 = 32_768
        let promise = handler.eventLoop.makePromise(of: Data.self)

        func step() {
            var payload = ByteBuffer()
            payload.writeSFTPStringBytes(fileHandle)
            payload.writeInteger(offset)
            payload.writeInteger(chunkSize)
            handler.send(type: .read, payload: payload).whenComplete { result in
                switch result {
                case .failure(let error):
                    self.closeHandle(handler: handler, handleBytes: fileHandle)
                    promise.fail(error)
                case .success(let response):
                    if response.type == .status {
                        // EOF is a STATUS with code SSH_FX_EOF.
                        let parsed = SFTPCodec.parseStatus(response.payload)
                        self.closeHandle(handler: handler, handleBytes: fileHandle)
                        if parsed?.code == SFTPCodec.SSH_FX_EOF {
                            promise.succeed(data)
                        } else {
                            promise.fail(SFTPError.server(
                                code: parsed?.code ?? 0,
                                message: parsed?.message ?? ""
                            ))
                        }
                        return
                    }
                    guard response.type == .data else {
                        self.closeHandle(handler: handler, handleBytes: fileHandle)
                        promise.fail(SFTPError.unexpectedResponse)
                        return
                    }
                    var p = response.payload
                    guard let chunkBytes = p.readSFTPStringBytes() else {
                        self.closeHandle(handler: handler, handleBytes: fileHandle)
                        promise.fail(SFTPError.unexpectedResponse)
                        return
                    }
                    data.append(contentsOf: chunkBytes)
                    offset += UInt64(chunkBytes.count)
                    // A short read doesn't necessarily mean EOF; the spec says
                    // to keep going until you get SSH_FX_EOF. Most servers
                    // return EOF promptly when the file ends, so this loop
                    // terminates naturally.
                    step()
                }
            }
        }
        step()
        return promise.futureResult
    }

    private func closeHandle(handler: SFTPChannelHandler, handleBytes: [UInt8]) {
        var payload = ByteBuffer()
        payload.writeSFTPStringBytes(handleBytes)
        // Fire-and-forget — we don't care about the close response.
        _ = handler.send(type: .close, payload: payload)
    }
}

// MARK: - Codec

enum SFTPCodec {
    // Packet types we care about.
    static let SSH_FXP_INIT: UInt8 = 1
    static let SSH_FXP_VERSION: UInt8 = 2
    static let SSH_FXP_OPEN: UInt8 = 3
    static let SSH_FXP_CLOSE: UInt8 = 4
    static let SSH_FXP_READ: UInt8 = 5
    static let SSH_FXP_OPENDIR: UInt8 = 11
    static let SSH_FXP_READDIR: UInt8 = 12
    static let SSH_FXP_REALPATH: UInt8 = 16
    static let SSH_FXP_STATUS: UInt8 = 101
    static let SSH_FXP_HANDLE: UInt8 = 102
    static let SSH_FXP_DATA: UInt8 = 103
    static let SSH_FXP_NAME: UInt8 = 104
    static let SSH_FXP_ATTRS: UInt8 = 105

    // File-open flags (SSH_FXF_*).
    static let SSH_FXF_READ: UInt32 = 0x00000001

    // Status codes.
    static let SSH_FX_OK: UInt32 = 0
    static let SSH_FX_EOF: UInt32 = 1
    static let SSH_FX_NO_SUCH_FILE: UInt32 = 2
    static let SSH_FX_PERMISSION_DENIED: UInt32 = 3

    // Attribute flag bits.
    static let SSH_FILEXFER_ATTR_SIZE: UInt32 = 0x00000001
    static let SSH_FILEXFER_ATTR_UIDGID: UInt32 = 0x00000002
    static let SSH_FILEXFER_ATTR_PERMISSIONS: UInt32 = 0x00000004
    static let SSH_FILEXFER_ATTR_ACMODTIME: UInt32 = 0x00000008
    static let SSH_FILEXFER_ATTR_EXTENDED: UInt32 = 0x80000000

    // POSIX file type bits in the permissions field.
    static let S_IFMT: UInt32 = 0o170000
    static let S_IFDIR: UInt32 = 0o040000
    static let S_IFLNK: UInt32 = 0o120000

    struct Attrs {
        let size: UInt64?
        let permissions: UInt32?
        var isDirectory: Bool {
            guard let p = permissions else { return false }
            return (p & S_IFMT) == S_IFDIR
        }
        var isSymlink: Bool {
            guard let p = permissions else { return false }
            return (p & S_IFMT) == S_IFLNK
        }
    }

    /// Parse SFTP-v3 attributes off the front of a buffer, advancing the
    /// reader index past them.
    static func readAttrs(_ buffer: inout ByteBuffer) -> Attrs? {
        guard let flags = buffer.readInteger(as: UInt32.self) else { return nil }
        var size: UInt64?
        var permissions: UInt32?
        if (flags & SSH_FILEXFER_ATTR_SIZE) != 0 {
            guard let s = buffer.readInteger(as: UInt64.self) else { return nil }
            size = s
        }
        if (flags & SSH_FILEXFER_ATTR_UIDGID) != 0 {
            guard buffer.readInteger(as: UInt32.self) != nil,
                  buffer.readInteger(as: UInt32.self) != nil else { return nil }
        }
        if (flags & SSH_FILEXFER_ATTR_PERMISSIONS) != 0 {
            guard let p = buffer.readInteger(as: UInt32.self) else { return nil }
            permissions = p
        }
        if (flags & SSH_FILEXFER_ATTR_ACMODTIME) != 0 {
            guard buffer.readInteger(as: UInt32.self) != nil,
                  buffer.readInteger(as: UInt32.self) != nil else { return nil }
        }
        if (flags & SSH_FILEXFER_ATTR_EXTENDED) != 0 {
            guard let count = buffer.readInteger(as: UInt32.self) else { return nil }
            for _ in 0..<count {
                guard buffer.readSFTPString() != nil,
                      buffer.readSFTPString() != nil else { return nil }
            }
        }
        return Attrs(size: size, permissions: permissions)
    }

    /// Parse a STATUS response payload (already past the type byte and
    /// request id — those are stripped before the payload reaches us).
    /// Returns (code, message) or nil if malformed.
    static func parseStatus(_ buffer: ByteBuffer) -> (code: UInt32, message: String)? {
        var b = buffer
        guard let code = b.readInteger(as: UInt32.self),
              let message = b.readSFTPString() else { return nil }
        // language tag follows; we don't care.
        return (code, message)
    }
}

// MARK: - Channel handler

/// One in-flight request keyed by the SFTP packet's u32 request id. Resolves
/// when we've stripped the type byte and request id and have just the body.
struct SFTPResponse {
    let type: SFTPPacketType
    /// Payload, with the type byte and request id already consumed.
    let payload: ByteBuffer
}

enum SFTPPacketType: Equatable {
    case version, status, handle, data, name, attrs, unknown(UInt8)

    var rawValue: UInt8 {
        switch self {
        case .version: return SFTPCodec.SSH_FXP_VERSION
        case .status: return SFTPCodec.SSH_FXP_STATUS
        case .handle: return SFTPCodec.SSH_FXP_HANDLE
        case .data: return SFTPCodec.SSH_FXP_DATA
        case .name: return SFTPCodec.SSH_FXP_NAME
        case .attrs: return SFTPCodec.SSH_FXP_ATTRS
        case .unknown(let v): return v
        }
    }

    init(rawValue: UInt8) {
        switch rawValue {
        case SFTPCodec.SSH_FXP_VERSION: self = .version
        case SFTPCodec.SSH_FXP_STATUS: self = .status
        case SFTPCodec.SSH_FXP_HANDLE: self = .handle
        case SFTPCodec.SSH_FXP_DATA: self = .data
        case SFTPCodec.SSH_FXP_NAME: self = .name
        case SFTPCodec.SSH_FXP_ATTRS: self = .attrs
        default: self = .unknown(rawValue)
        }
    }
}

/// Outbound packet types we send. Plain enums vs. the response side because
/// requests are open-coded on the call site.
enum SFTPRequestType: UInt8 {
    case open = 3       // SSH_FXP_OPEN
    case close = 4      // SSH_FXP_CLOSE
    case read = 5       // SSH_FXP_READ
    case opendir = 11   // SSH_FXP_OPENDIR
    case readdir = 12   // SSH_FXP_READDIR
    case realpath = 16  // SSH_FXP_REALPATH
}

/// Pipeline handler that:
///   1. Frames inbound bytes as length-prefixed SFTP packets,
///   2. Sends INIT and waits for VERSION,
///   3. Correlates ordinary requests with responses by u32 id.
///
/// Lives on the channel's event loop. Public methods are safe to call from
/// any queue — they hop to the loop internally.
final class SFTPChannelHandler: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData
    typealias OutboundOut = SSHChannelData

    private weak var context: ChannelHandlerContext?
    private var inboundBuffer = ByteBuffer()
    private var nextRequestID: UInt32 = 1
    private var pending: [UInt32: EventLoopPromise<SFTPResponse>] = [:]
    private var versionPromise: EventLoopPromise<UInt32>?

    var eventLoop: EventLoop { context!.eventLoop }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
        // Fail anything still outstanding — channel is gone.
        for (_, promise) in pending {
            promise.fail(ChannelError.eof)
        }
        pending.removeAll()
        versionPromise?.fail(ChannelError.eof)
        versionPromise = nil
    }

    func sendInit() -> EventLoopFuture<UInt32> {
        let promise = eventLoop.makePromise(of: UInt32.self)
        eventLoop.execute {
            self.versionPromise = promise
            // SSH_FXP_INIT { version: u32 = 3 }
            var body = ByteBuffer()
            body.writeInteger(UInt32(3))
            self.writeFramed(type: SFTPCodec.SSH_FXP_INIT, body: body, includeRequestID: false, requestID: 0)
        }
        return promise.futureResult
    }

    func send(type: SFTPRequestType, payload: ByteBuffer) -> EventLoopFuture<SFTPResponse> {
        let promise = eventLoop.makePromise(of: SFTPResponse.self)
        eventLoop.execute {
            let id = self.nextRequestID
            self.nextRequestID &+= 1
            self.pending[id] = promise
            self.writeFramed(type: type.rawValue, body: payload, includeRequestID: true, requestID: id)
        }
        return promise.futureResult
    }

    private func writeFramed(type: UInt8, body: ByteBuffer, includeRequestID: Bool, requestID: UInt32) {
        guard let context else { return }
        var packet = ByteBuffer()
        // Length prefix covers everything after itself: [type][reqid?][body].
        let headerLen = 1 + (includeRequestID ? 4 : 0)
        let totalLen = UInt32(headerLen + body.readableBytes)
        packet.writeInteger(totalLen)
        packet.writeInteger(type)
        if includeRequestID {
            packet.writeInteger(requestID)
        }
        var bodyCopy = body
        packet.writeBuffer(&bodyCopy)
        let data = SSHChannelData(type: .channel, data: .byteBuffer(packet))
        context.writeAndFlush(NIOAny(data), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let channelData = unwrapInboundIn(data)
        guard case .byteBuffer(var buf) = channelData.data else { return }
        switch channelData.type {
        case .channel:
            inboundBuffer.writeBuffer(&buf)
            drain()
        case .stdErr:
            // Server-side sftp diagnostics. Ignore — we surface failures via
            // STATUS responses instead.
            return
        default:
            return
        }
    }

    private func drain() {
        while let packet = takeOnePacket() {
            handle(packet)
        }
    }

    /// Try to peel one length-prefixed packet off the front of inboundBuffer.
    /// Returns the packet's body (type + requestID + payload, length-stripped).
    private func takeOnePacket() -> ByteBuffer? {
        let saved = inboundBuffer
        guard let length = inboundBuffer.readInteger(as: UInt32.self) else {
            inboundBuffer = saved
            return nil
        }
        guard let body = inboundBuffer.readSlice(length: Int(length)) else {
            // Length header read but body not yet here — rewind and wait.
            inboundBuffer = saved
            return nil
        }
        return body
    }

    private func handle(_ body: ByteBuffer) {
        var b = body
        guard let typeByte = b.readInteger(as: UInt8.self) else { return }
        let type = SFTPPacketType(rawValue: typeByte)
        if case .version = type {
            // VERSION { version: u32, [extensions] }. Extensions ignored.
            guard let version = b.readInteger(as: UInt32.self) else {
                versionPromise?.fail(SFTPClient.SFTPError.unexpectedResponse)
                versionPromise = nil
                return
            }
            versionPromise?.succeed(version)
            versionPromise = nil
            return
        }
        // Every other response begins with the u32 request id.
        guard let id = b.readInteger(as: UInt32.self) else { return }
        guard let promise = pending.removeValue(forKey: id) else {
            // Stray id — ignore.
            return
        }
        promise.succeed(SFTPResponse(type: type, payload: b))
    }
}

// MARK: - ByteBuffer SFTP helpers

extension ByteBuffer {
    mutating func writeSFTPString(_ s: String) {
        let bytes = Array(s.utf8)
        writeInteger(UInt32(bytes.count))
        writeBytes(bytes)
    }

    mutating func writeSFTPStringBytes(_ bytes: [UInt8]) {
        writeInteger(UInt32(bytes.count))
        writeBytes(bytes)
    }

    mutating func readSFTPString() -> String? {
        guard let length = readInteger(as: UInt32.self) else { return nil }
        guard let bytes = readBytes(length: Int(length)) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    mutating func readSFTPStringBytes() -> [UInt8]? {
        guard let length = readInteger(as: UInt32.self) else { return nil }
        return readBytes(length: Int(length))
    }
}
