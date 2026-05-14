import Foundation
import NIOCore
import NIOPosix
import NIOSSH
#if canImport(Darwin)
import Darwin
#endif

/// Translates raw `Error` values from the SSH/NIO stack into messages a
/// non-engineer would understand. Falls back to `String(reflecting:)` for
/// anything we don't recognize, so we never lose debugging info — we just
/// upgrade the common cases.
///
/// Wired into the two places the user actually sees errors today:
///   - `Connection.markDisconnected` (terminal screen)
///   - `SessionManager.refreshTree` (navigator card error row)
enum FriendlyError {
    static func describe(_ error: Error) -> String {
        if let nce = error as? NIOConnectionError {
            return describeConnection(nce)
        }
        if let sshErr = error as? NIOSSHError {
            return describeSSH(sshErr)
        }
        if let chErr = error as? ChannelError {
            switch chErr {
            case .eof, .ioOnClosedChannel, .alreadyClosed:
                return "Connection closed."
            default:
                break
            }
        }
        if let io = error as? IOError {
            return describeErrno(io.errnoCode) ?? "I/O error: \(io)"
        }
        // Our own SSHClientError, OpenSSHKeyError, etc. all conform.
        if let local = error as? LocalizedError, let desc = local.errorDescription {
            return desc
        }
        return String(reflecting: error)
    }

    // MARK: - NIOConnectionError

    private static func describeConnection(_ e: NIOConnectionError) -> String {
        if let dns = e.dnsAError ?? e.dnsAAAAError {
            return "Couldn't resolve \(e.host): \(shortDescription(dns))"
        }
        // Pick the most informative underlying error from the per-address
        // attempts. Prefer the first one that has a recognizable errno.
        let underlyingWithErrno = e.connectionErrors.lazy.compactMap { failure -> Int32? in
            if let io = failure.error as? IOError { return io.errnoCode }
            return nil
        }.first
        if let code = underlyingWithErrno, let msg = describeErrno(code, host: e.host, port: e.port) {
            return msg
        }
        if let first = e.connectionErrors.first?.error {
            return "Couldn't connect to \(e.host):\(e.port): \(shortDescription(first))"
        }
        return "Couldn't connect to \(e.host):\(e.port)."
    }

    // MARK: - errno

    private static func describeErrno(_ code: Int32, host: String? = nil, port: Int? = nil) -> String? {
        let target = (host.map { h in port.map { "\(h):\($0)" } ?? h }) ?? "the server"
        switch code {
        case ECONNREFUSED:
            return "Connection refused. Is sshd listening on \(target)?"
        case ETIMEDOUT:
            return "Connection to \(target) timed out."
        case EHOSTUNREACH:
            return "\(host ?? "Host") is unreachable. Check your network."
        case ENETUNREACH:
            return "Network unreachable. Check Wi-Fi or cellular."
        case EHOSTDOWN:
            return "\(host ?? "Host") appears to be down."
        case ECONNRESET:
            return "Connection reset by \(target)."
        case EPIPE:
            return "Connection closed by \(target)."
        case ENOTCONN:
            return "Not connected to \(target)."
        default:
            return nil
        }
    }

    // MARK: - NIOSSHError

    private static func describeSSH(_ e: NIOSSHError) -> String {
        switch e.type {
        case .keyExchangeNegotiationFailure:
            return "No shared key-exchange algorithm with the server."
        case .tcpShutdown:
            return "Server closed the connection unexpectedly."
        case .invalidUserAuthSignature:
            return "Authentication failed: server rejected the signature."
        case .channelSetupRejected:
            return "Server refused to open a session."
        case .invalidHostKeyForKeyExchange:
            return "Server presented an unexpected host key during key exchange."
        case .unsupportedVersion:
            return "Server uses an SSH version we don't support."
        case .protocolViolation:
            return "Server violated the SSH protocol."
        case .creatingChannelAfterClosure:
            return "Connection already closed."
        default:
            // Falling back to .description gives us "NIOSSHError.foo: detail"
            // which is at least readable.
            return String(describing: e)
        }
    }

    // MARK: - Helpers

    private static func shortDescription(_ error: Error) -> String {
        if let local = error as? LocalizedError, let desc = local.errorDescription {
            return desc
        }
        return String(describing: error)
    }
}
