import Foundation
import Crypto
import NIOCore
import NIOPosix
import NIOSSH

enum SSHClientError: LocalizedError {
    case notConnected
    case unsupportedKeyFormat
    case authenticationFailed
    case unexpectedChannelType
    case hostKeyRejected

    var errorDescription: String? {
        switch self {
        case .notConnected: return "Not connected"
        case .unsupportedKeyFormat: return "Unsupported private key format. Use a PEM-encoded ECDSA (P-256/384/521) key."
        case .authenticationFailed: return "Authentication failed"
        case .unexpectedChannelType: return "Server returned an unexpected channel type"
        case .hostKeyRejected: return "Host key rejected"
        }
    }
}

/// What the host-key validator is asking the user about.
enum HostKeyPrompt {
    /// First time we've seen this host:port. The fingerprint is `SHA256:...`.
    case unknown(host: String, port: Int, fingerprint: String)
    /// We have a stored key for this host:port and it doesn't match.
    case changed(host: String, port: Int, storedFingerprint: String, currentFingerprint: String)
}

/// Called on the main queue. Invoke `decide(true)` to trust (and remember) the key,
/// `decide(false)` to reject the connection.
typealias HostKeyPromptHandler = (HostKeyPrompt, @escaping (Bool) -> Void) -> Void

/// Wraps an SSH connection and a single shell session.
///
/// Lifecycle: `connect(server:)` opens the TCP+SSH transport. `startShell(...)`
/// opens a child channel, requests a PTY and a shell, and wires inbound data to
/// `onData`. `send(_:)` writes user input. `resize(cols:rows:)` sends a window
/// change request. `disconnect()` tears everything down.
final class SSHService {
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private var parentChannel: Channel?
    private var childChannel: Channel?
    private var didShutDown = false

    func connect(to server: Server, hostKeyPrompt: @escaping HostKeyPromptHandler) -> EventLoopFuture<Void> {
        // Pre-flight credential check. Without this, a server with no stored
        // secret would still open the TCP connection, then hang for sshd's
        // 120s LoginGraceTime before EOFing — surfacing as a generic
        // "Connection closed". NIOSSH's auth delegate has no path to
        // proactively tear down the connection when there's nothing to
        // offer, so we have to short-circuit here.
        guard let secret = KeychainStore.shared.get(server.id.uuidString) else {
            NSLog("[connect] no credential for server \(server.id) — failing fast")
            return group.next().makeFailedFuture(SSHClientError.authenticationFailed)
        }
        if case .sshKey = server.authMethod {
            do {
                _ = try SSHClientAuthDelegate.parsePrivateKey(secret)
            } catch {
                NSLog("[connect] stored key won't parse: \(error)")
                return group.next().makeFailedFuture(error)
            }
        }

        // Resolved when NIOSSH fires UserAuthSuccessEvent on the parent
        // pipeline (auth complete) or when auth aborts / the channel drops.
        // Without this the future used to resolve on TCP+transport up,
        // before userauth had even started — so a wrong-password connect
        // looked successful until the next operation tried to use the
        // parent channel.
        let connectPromise = group.next().makePromise(of: Void.self)

        let auth = SSHClientAuthDelegate(server: server, onAuthAborted: { [weak self] in
            // Server rejected our offer (or we ran out of methods). NIOSSH
            // won't close the parent channel on a nil offer — it just sits
            // idle. Fail the connect future and close ourselves.
            connectPromise.fail(SSHClientError.authenticationFailed)
            self?.parentChannel?.close(promise: nil)
        })
        let hostKey = HostKeyValidator(
            host: server.ipAddress,
            port: server.port,
            store: KnownHostsStore.shared,
            prompt: hostKeyPrompt
        )
        let bootstrap = ClientBootstrap(group: group)
            .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .channelInitializer { channel in
                let sshHandler = NIOSSHHandler(
                    role: .client(.init(
                        userAuthDelegate: auth,
                        serverAuthDelegate: hostKey
                    )),
                    allocator: channel.allocator,
                    inboundChildChannelInitializer: nil
                )
                let authWaiter = AuthCompletionHandler(promise: connectPromise)
                return channel.pipeline.addHandlers([sshHandler, authWaiter])
            }

        bootstrap.connect(host: server.ipAddress, port: server.port).whenComplete { result in
            switch result {
            case .success(let channel):
                self.parentChannel = channel
                // connectPromise resolves later — when AuthCompletionHandler
                // sees UserAuthSuccessEvent, or when auth aborts / channel drops.
            case .failure(let error):
                connectPromise.fail(error)
            }
        }

        return connectPromise.futureResult
    }

    func startShell(
        cols: Int,
        rows: Int,
        onData: @escaping (Data) -> Void,
        onExit: @escaping (Int) -> Void,
        onClose: @escaping () -> Void
    ) -> EventLoopFuture<Void> {
        guard let parentChannel else {
            return group.next().makeFailedFuture(SSHClientError.notConnected)
        }
        let promise = parentChannel.eventLoop.makePromise(of: Channel.self)

        parentChannel.pipeline.handler(type: NIOSSHHandler.self).whenComplete { result in
            switch result {
            case .failure(let error):
                promise.fail(error)
            case .success(let sshHandler):
                sshHandler.createChannel(promise, channelType: .session) { childChannel, channelType in
                    guard channelType == .session else {
                        return childChannel.eventLoop.makeFailedFuture(SSHClientError.unexpectedChannelType)
                    }
                    let handler = ShellChannelHandler(onData: onData, onExit: onExit, onClose: onClose)
                    return childChannel.pipeline.addHandler(handler)
                }
            }
        }

        return promise.futureResult.flatMap { childChannel -> EventLoopFuture<Void> in
            self.childChannel = childChannel
            let pty = SSHChannelRequestEvent.PseudoTerminalRequest(
                wantReply: true,
                term: "xterm-256color",
                terminalCharacterWidth: cols,
                terminalRowHeight: rows,
                terminalPixelWidth: 0,
                terminalPixelHeight: 0,
                terminalModes: SSHTerminalModes([:])
            )
            let shell = SSHChannelRequestEvent.ShellRequest(wantReply: true)
            return childChannel.triggerUserOutboundEvent(pty).flatMap {
                childChannel.triggerUserOutboundEvent(shell)
            }
        }
    }

    /// Like `startShell`, but issues an `exec` request running the given
    /// `tmux -CC ...` command so the channel speaks the tmux control-mode
    /// protocol from the first byte.
    func startTmuxControlMode(
        exec command: String,
        cols: Int,
        rows: Int,
        onData: @escaping (Data) -> Void,
        onExit: @escaping (Int) -> Void,
        onClose: @escaping () -> Void
    ) -> EventLoopFuture<Void> {
        guard let parentChannel else {
            return group.next().makeFailedFuture(SSHClientError.notConnected)
        }
        let promise = parentChannel.eventLoop.makePromise(of: Channel.self)

        parentChannel.pipeline.handler(type: NIOSSHHandler.self).whenComplete { result in
            switch result {
            case .failure(let error):
                promise.fail(error)
            case .success(let sshHandler):
                sshHandler.createChannel(promise, channelType: .session) { childChannel, channelType in
                    guard channelType == .session else {
                        return childChannel.eventLoop.makeFailedFuture(SSHClientError.unexpectedChannelType)
                    }
                    let handler = ShellChannelHandler(onData: onData, onExit: onExit, onClose: onClose)
                    return childChannel.pipeline.addHandler(handler)
                }
            }
        }

        return promise.futureResult.flatMap { childChannel -> EventLoopFuture<Void> in
            self.childChannel = childChannel
            let pty = SSHChannelRequestEvent.PseudoTerminalRequest(
                wantReply: true,
                term: "xterm-256color",
                terminalCharacterWidth: cols,
                terminalRowHeight: rows,
                terminalPixelWidth: 0,
                terminalPixelHeight: 0,
                terminalModes: SSHTerminalModes([:])
            )
            let exec = SSHChannelRequestEvent.ExecRequest(
                command: command,
                wantReply: true
            )
            return childChannel.triggerUserOutboundEvent(pty).flatMap {
                childChannel.triggerUserOutboundEvent(exec)
            }
        }
    }

    /// Open a fresh child channel running the `sftp` subsystem and return
    /// the installed `SFTPChannelHandler` once the subsystem has been
    /// accepted. Doesn't touch `self.childChannel` — SFTP coexists with the
    /// terminal session, so we don't want to clobber the shell's handle.
    func openSFTPSubsystem() -> EventLoopFuture<SFTPChannelHandler> {
        guard let parentChannel else {
            return group.next().makeFailedFuture(SSHClientError.notConnected)
        }
        let promise = parentChannel.eventLoop.makePromise(of: Channel.self)
        parentChannel.pipeline.handler(type: NIOSSHHandler.self).whenComplete { result in
            switch result {
            case .failure(let error):
                promise.fail(error)
            case .success(let sshHandler):
                sshHandler.createChannel(promise, channelType: .session) { childChannel, channelType in
                    guard channelType == .session else {
                        return childChannel.eventLoop.makeFailedFuture(SSHClientError.unexpectedChannelType)
                    }
                    return childChannel.pipeline.addHandler(SFTPChannelHandler())
                }
            }
        }
        return promise.futureResult.flatMap { childChannel -> EventLoopFuture<SFTPChannelHandler> in
            let request = SSHChannelRequestEvent.SubsystemRequest(subsystem: "sftp", wantReply: true)
            return childChannel.triggerUserOutboundEvent(request).flatMap {
                childChannel.pipeline.handler(type: SFTPChannelHandler.self)
            }
        }
    }

    func send(_ bytes: ArraySlice<UInt8>) {
        guard let childChannel else { return }
        var buffer = childChannel.allocator.buffer(capacity: bytes.count)
        buffer.writeBytes(bytes)
        let data = SSHChannelData(type: .channel, data: .byteBuffer(buffer))
        childChannel.writeAndFlush(data, promise: nil)
    }

    func resize(cols: Int, rows: Int) {
        guard let childChannel else { return }
        let event = SSHChannelRequestEvent.WindowChangeRequest(
            terminalCharacterWidth: cols,
            terminalRowHeight: rows,
            terminalPixelWidth: 0,
            terminalPixelHeight: 0
        )
        childChannel.triggerUserOutboundEvent(event, promise: nil)
    }

    func disconnect() {
        // Idempotent: a second call (e.g. reconnect() → teardown() after the
        // suspend path already disconnected us) used to hit close() on a
        // channel whose EventLoop had already shut down, creating a promise
        // that could never be scheduled — NIO flags that as a leaking promise
        // and crashes.
        guard !didShutDown else { return }
        didShutDown = true
        let parent = parentChannel
        let child = childChannel
        parentChannel = nil
        childChannel = nil
        let group = self.group

        // Chain group shutdown onto the parent-close future. Running them in
        // parallel races: if syncShutdownGracefully wins, the close promise
        // leaks. Closing the parent cascades to the child.
        let closed = parent?.close().recover { _ in () }
            ?? child?.close().recover { _ in () }
            ?? group.next().makeSucceededVoidFuture()
        closed.whenComplete { _ in
            // syncShutdownGracefully traps when called from inside the event
            // loop (e.g. inside a Future callback). Defer to a background queue.
            DispatchQueue.global(qos: .utility).async {
                try? group.syncShutdownGracefully()
            }
        }
    }

    /// Open a child channel, run `command` via exec, capture stdout+stderr until
    /// the channel closes, and resolve with the captured output. The whole
    /// SSH connection (including the parent channel and the event-loop group)
    /// is torn down before the future fires — this is intended for one-shot
    /// queries like `tmux list-sessions`.
    static func runCaptured(
        on server: Server,
        command: String,
        hostKeyPrompt: @escaping HostKeyPromptHandler
    ) -> EventLoopFuture<String> {
        let service = SSHService()
        return service.connect(to: server, hostKeyPrompt: hostKeyPrompt).flatMap { _ -> EventLoopFuture<String> in
            service.execCapture(command: command)
        }.always { _ in
            service.disconnect()
        }
    }

    private func execCapture(command: String) -> EventLoopFuture<String> {
        guard let parentChannel else {
            return group.next().makeFailedFuture(SSHClientError.notConnected)
        }
        let promise = parentChannel.eventLoop.makePromise(of: Channel.self)
        let resultPromise = parentChannel.eventLoop.makePromise(of: String.self)

        parentChannel.pipeline.handler(type: NIOSSHHandler.self).whenComplete { result in
            switch result {
            case .failure(let error):
                promise.fail(error)
            case .success(let sshHandler):
                sshHandler.createChannel(promise, channelType: .session) { childChannel, channelType in
                    guard channelType == .session else {
                        return childChannel.eventLoop.makeFailedFuture(SSHClientError.unexpectedChannelType)
                    }
                    let handler = CaptureChannelHandler(promise: resultPromise)
                    return childChannel.pipeline.addHandler(handler)
                }
            }
        }

        promise.futureResult.whenComplete { result in
            switch result {
            case .failure(let error):
                resultPromise.fail(error)
            case .success(let childChannel):
                self.childChannel = childChannel
                let exec = SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true)
                childChannel.triggerUserOutboundEvent(exec, promise: nil)
            }
        }

        return resultPromise.futureResult
    }
}

private final class HostKeyValidator: NIOSSHClientServerAuthenticationDelegate {
    private let host: String
    private let port: Int
    private let store: KnownHostsStore
    private let prompt: HostKeyPromptHandler

    init(host: String, port: Int, store: KnownHostsStore, prompt: @escaping HostKeyPromptHandler) {
        self.host = host
        self.port = port
        self.store = store
        self.prompt = prompt
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let openSSH = String(openSSHPublicKey: hostKey)
        let currentFingerprint = KnownHostsStore.fingerprint(openSSHPublicKey: openSSH)

        let host = self.host
        let port = self.port
        let store = self.store

        let resolve: (Bool) -> Void = { trust in
            if trust {
                store.remember(host: host, port: port, openSSHPublicKey: openSSH)
                validationCompletePromise.succeed(())
            } else {
                validationCompletePromise.fail(SSHClientError.hostKeyRejected)
            }
        }

        if let stored = store.storedKey(host: host, port: port) {
            if stored == openSSH {
                validationCompletePromise.succeed(())
                return
            }
            let storedFingerprint = KnownHostsStore.fingerprint(openSSHPublicKey: stored)
            DispatchQueue.main.async {
                self.prompt(
                    .changed(host: host, port: port, storedFingerprint: storedFingerprint, currentFingerprint: currentFingerprint),
                    resolve
                )
            }
        } else {
            DispatchQueue.main.async {
                self.prompt(
                    .unknown(host: host, port: port, fingerprint: currentFingerprint),
                    resolve
                )
            }
        }
    }
}

private final class SSHClientAuthDelegate: NIOSSHClientUserAuthenticationDelegate {
    private let server: Server
    private let onAuthAborted: () -> Void
    private var attempts = 0

    init(server: Server, onAuthAborted: @escaping () -> Void) {
        self.server = server
        self.onAuthAborted = onAuthAborted
    }

    /// Surface "no more credentials to try" both to NIOSSH (via succeed(nil),
    /// the spec-correct "exhausted" signal) AND to the SSHService (via the
    /// abort callback, so it can close the parent channel — NIOSSH won't).
    private func abort(_ promise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>, reason: String) {
        NSLog("[auth] abort: \(reason)")
        promise.succeed(nil)
        onAuthAborted()
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        attempts += 1
        guard attempts == 1 else {
            // Server rejected our first (and only) offer. We don't retry the
            // same credential — surface the auth failure instead of hanging.
            abort(nextChallengePromise, reason: "credentials rejected by server")
            return
        }

        // We pre-flighted the keychain in SSHService.connect, so this should
        // never be nil here. Belt-and-suspenders.
        guard let secret = KeychainStore.shared.get(server.id.uuidString) else {
            abort(nextChallengePromise, reason: "no keychain secret"); return
        }

        switch server.authMethod {
        case .password:
            guard availableMethods.contains(.password) else {
                abort(nextChallengePromise, reason: "server doesn't advertise password"); return
            }
            nextChallengePromise.succeed(.init(
                username: server.username,
                serviceName: "",
                offer: .password(.init(password: secret))
            ))

        case .sshKey:
            guard availableMethods.contains(.publicKey) else {
                abort(nextChallengePromise, reason: "server doesn't advertise publicKey"); return
            }
            do {
                let nioKey = try Self.parsePrivateKey(secret)
                nextChallengePromise.succeed(.init(
                    username: server.username,
                    serviceName: "",
                    offer: .privateKey(.init(privateKey: nioKey))
                ))
            } catch {
                abort(nextChallengePromise, reason: "private key parse failed: \(error)")
            }
        }
    }

    /// Parses a private key into an `NIOSSHPrivateKey`. Supports:
    /// - OpenSSH format (`-----BEGIN OPENSSH PRIVATE KEY-----`): ed25519, ECDSA P-256/384/521.
    /// - PEM ECDSA (`-----BEGIN PRIVATE KEY-----` / `-----BEGIN EC PRIVATE KEY-----`): P-256/384/521.
    static func parsePrivateKey(_ pem: String) throws -> NIOSSHPrivateKey {
        let trimmed = pem.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("BEGIN OPENSSH PRIVATE KEY") {
            return try OpenSSHKeyParser.parse(trimmed)
        }
        if let key = try? P256.Signing.PrivateKey(pemRepresentation: trimmed) {
            return NIOSSHPrivateKey(p256Key: key)
        }
        if let key = try? P384.Signing.PrivateKey(pemRepresentation: trimmed) {
            return NIOSSHPrivateKey(p384Key: key)
        }
        if let key = try? P521.Signing.PrivateKey(pemRepresentation: trimmed) {
            return NIOSSHPrivateKey(p521Key: key)
        }
        throw SSHClientError.unsupportedKeyFormat
    }
}

/// Sits on the parent SSH channel pipeline and resolves the `connect()`
/// promise when NIOSSH fires `UserAuthSuccessEvent`. Also fails the
/// promise if the channel goes inactive or errors before auth completes
/// (covers e.g. server dropping the connection mid-handshake).
private final class AuthCompletionHandler: ChannelInboundHandler {
    typealias InboundIn = Never

    private let promise: EventLoopPromise<Void>
    private var resolved = false

    init(promise: EventLoopPromise<Void>) {
        self.promise = promise
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is UserAuthSuccessEvent, !resolved {
            resolved = true
            promise.succeed(())
        }
        context.fireUserInboundEventTriggered(event)
    }

    func channelInactive(context: ChannelHandlerContext) {
        if !resolved {
            resolved = true
            promise.fail(SSHClientError.authenticationFailed)
        }
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if !resolved {
            resolved = true
            promise.fail(error)
        }
        context.fireErrorCaught(error)
    }
}

private final class ShellChannelHandler: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData
    typealias OutboundOut = SSHChannelData

    private let onData: (Data) -> Void
    private let onExit: (Int) -> Void
    private let onClose: () -> Void
    private var didFireClose = false

    init(onData: @escaping (Data) -> Void, onExit: @escaping (Int) -> Void, onClose: @escaping () -> Void) {
        self.onData = onData
        self.onExit = onExit
        self.onClose = onClose
    }

    func channelInactive(context: ChannelHandlerContext) {
        fireCloseOnce()
        context.fireChannelInactive()
    }

    private func fireCloseOnce() {
        guard !didFireClose else { return }
        didFireClose = true
        onClose()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let channelData = unwrapInboundIn(data)
        guard case .byteBuffer(var buffer) = channelData.data else { return }
        switch channelData.type {
        case .channel, .stdErr:
            if let bytes = buffer.readBytes(length: buffer.readableBytes) {
                onData(Data(bytes))
            }
        default:
            break
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let exit = event as? SSHChannelRequestEvent.ExitStatus {
            onExit(exit.exitStatus)
        }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}

/// Collects all bytes from an exec'd command and resolves a promise on close.
private final class CaptureChannelHandler: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData

    private let promise: EventLoopPromise<String>
    private var buffer = Data()
    private var didFulfill = false

    init(promise: EventLoopPromise<String>) {
        self.promise = promise
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let channelData = unwrapInboundIn(data)
        guard case .byteBuffer(var buf) = channelData.data else { return }
        switch channelData.type {
        case .channel, .stdErr:
            if let bytes = buf.readBytes(length: buf.readableBytes) {
                buffer.append(contentsOf: bytes)
            }
        default:
            break
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        fulfill()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if !didFulfill {
            didFulfill = true
            promise.fail(error)
        }
        context.close(promise: nil)
    }

    private func fulfill() {
        guard !didFulfill else { return }
        didFulfill = true
        promise.succeed(String(decoding: buffer, as: UTF8.self))
    }
}
