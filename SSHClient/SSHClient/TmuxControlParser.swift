import Foundation

/// Events emitted by `TmuxControlParser` as it consumes the byte stream from
/// `tmux -CC`. See the `CONTROL MODE` section of `tmux(1)` for the protocol.
enum TmuxControlEvent {
    /// `%output %<pane-id> <data>` — pane bytes intended for the terminal.
    case paneOutput(paneID: String, bytes: Data)
    /// `%begin <ts> <num> <flags>` — start of a synchronous command response.
    case beginResponse(commandID: String)
    /// `%end <ts> <num> <flags>` — successful end of a command response.
    case endResponse(commandID: String, body: String)
    /// `%error <ts> <num> <flags>` — failed end of a command response.
    case errorResponse(commandID: String, body: String)
    /// `%exit [reason]` — tmux is detaching/exiting.
    case exit(reason: String?)
    /// Any other `%notification` line (window-add, layout-change, etc.).
    /// Stored verbatim for now; we'll grow case-specific events as we need them.
    case notification(String)
}

/// Streaming parser for the tmux control-mode protocol. Stateful: feed it
/// arbitrary chunks of bytes from the SSH channel as they arrive; it buffers
/// partial lines and emits whole events.
final class TmuxControlParser {
    private var buffer = Data()
    private var pendingResponse: PendingResponse?

    private struct PendingResponse {
        let commandID: String
        /// The flags field on the originating `%begin`. tmux sets bit 0 when
        /// the command was issued by the client; internal/server-initiated
        /// commands report `0`. Callers use this to skip dequeuing FIFO
        /// callbacks for responses that aren't ours.
        let clientIssued: Bool
        var lines: [String] = []
    }

    func feed(_ chunk: Data) -> [TmuxControlEvent] {
        buffer.append(chunk)
        var events: [TmuxControlEvent] = []
        while let nl = buffer.firstIndex(of: 0x0A) {
            var lineBytes = buffer.prefix(upTo: nl)
            if lineBytes.last == 0x0D { lineBytes = lineBytes.dropLast() }
            // subdata to a fresh, zero-indexed Data so String init works cleanly.
            var line = String(decoding: Data(lineBytes), as: UTF8.self)
            buffer.removeSubrange(buffer.startIndex...nl)
            line = Self.stripDCSEnvelope(line)
            if line.isEmpty { continue }
            if let event = handleLine(line) {
                events.append(event)
            }
        }
        return events
    }

    /// tmux -CC wraps its control stream in a DCS passthrough envelope:
    /// `\eP1000p` ... `\e\` (ST). Strip a leading `\eP<digits>p` and a
    /// trailing `\e\` (or bare `\e`) so the line-oriented parser sees clean
    /// `%begin`/`%end`/`%output` lines.
    static func stripDCSEnvelope(_ s: String) -> String {
        var out = s
        if out.hasPrefix("\u{1B}P") {
            // Drop \eP, then any digit run, then a 'p'.
            var idx = out.index(out.startIndex, offsetBy: 2)
            while idx < out.endIndex, let scalar = out[idx].unicodeScalars.first,
                  scalar.value >= 0x30 && scalar.value <= 0x39 {
                idx = out.index(after: idx)
            }
            if idx < out.endIndex, out[idx] == "p" {
                out = String(out[out.index(after: idx)...])
            }
        }
        if out.hasSuffix("\u{1B}\\") {
            out = String(out.dropLast(2))
        } else if out.hasSuffix("\u{1B}") {
            out = String(out.dropLast())
        }
        return out
    }

    private func handleLine(_ line: String) -> TmuxControlEvent? {
        // Lines arriving while we're inside a %begin/%end block are the body
        // of the synchronous response. Accumulate them; they may also include
        // %output and other notifications, but in practice tmux only sends
        // command output here.
        if var pending = pendingResponse {
            if line.hasPrefix("%end ") || line.hasPrefix("%error ") {
                let isError = line.hasPrefix("%error ")
                let body = pending.lines.joined(separator: "\n")
                let wasClientIssued = pending.clientIssued
                pendingResponse = nil
                // Tmux interleaves its own internal commands (flag=0) with
                // our client-issued ones (flag=1). Drop server-initiated
                // responses so the caller's FIFO of callbacks only sees its
                // own commands' results.
                guard wasClientIssued else { return nil }
                return isError
                    ? .errorResponse(commandID: pending.commandID, body: body)
                    : .endResponse(commandID: pending.commandID, body: body)
            }
            pending.lines.append(line)
            pendingResponse = pending
            return nil
        }

        guard line.hasPrefix("%") else {
            // Stray non-protocol line — surface as a notification so callers can log.
            return .notification(line)
        }

        if line.hasPrefix("%output ") {
            // %output %<pane-id> <data>
            let rest = line.dropFirst("%output ".count)
            guard let space = rest.firstIndex(of: " ") else { return .notification(line) }
            let paneID = String(rest[rest.startIndex..<space])
            let dataStr = String(rest[rest.index(after: space)...])
            return .paneOutput(paneID: paneID, bytes: Self.decodeEscapes(dataStr))
        }

        if line.hasPrefix("%begin ") {
            // %begin <ts> <num> <flags>
            // The flags field is a small integer; bit 0 set (i.e. an odd
            // value, typically 1) means the command was issued by the
            // client. tmux uses 0 for its own internal commands during
            // attach handshake and elsewhere; we suppress those at %end
            // so the caller's FIFO doesn't get out of sync.
            let parts = line.split(separator: " ")
            let id = parts.count >= 3 ? String(parts[2]) : ""
            let flags = parts.count >= 4 ? (Int(parts[3]) ?? 0) : 0
            pendingResponse = PendingResponse(commandID: id, clientIssued: (flags & 1) != 0)
            return .beginResponse(commandID: id)
        }

        if line.hasPrefix("%exit") {
            let reason = line.dropFirst("%exit".count).trimmingCharacters(in: .whitespaces)
            return .exit(reason: reason.isEmpty ? nil : reason)
        }

        return .notification(line)
    }

    /// Decode tmux's pane-output escape format: `\\` → `\`, `\NNN` (octal) → byte.
    /// All other characters pass through as their UTF-8 bytes.
    static func decodeEscapes(_ s: String) -> Data {
        var out = Data()
        out.reserveCapacity(s.utf8.count)
        let bytes = Array(s.utf8)
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if b == 0x5C { // backslash
                if i + 1 < bytes.count, bytes[i + 1] == 0x5C {
                    out.append(0x5C)
                    i += 2
                    continue
                }
                if i + 3 < bytes.count,
                   let d0 = octalDigit(bytes[i + 1]),
                   let d1 = octalDigit(bytes[i + 2]),
                   let d2 = octalDigit(bytes[i + 3]) {
                    out.append(UInt8(d0 << 6 | d1 << 3 | d2))
                    i += 4
                    continue
                }
                // Malformed — preserve the literal backslash.
                out.append(0x5C)
                i += 1
            } else {
                out.append(b)
                i += 1
            }
        }
        return out
    }

    private static func octalDigit(_ b: UInt8) -> UInt8? {
        guard b >= 0x30, b <= 0x37 else { return nil }
        return b - 0x30
    }
}
