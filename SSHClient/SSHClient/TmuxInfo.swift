import Foundation

/// One tmux session as reported by `tmux list-sessions`.
struct TmuxSessionInfo: Identifiable, Equatable {
    let name: String
    let windows: [TmuxWindowInfo]
    let attached: Bool
    var id: String { name }
}

/// One tmux window inside a session.
struct TmuxWindowInfo: Identifiable, Equatable {
    /// `@<n>` form, used as a stable id by tmux.
    let id: String
    let index: Int
    let name: String
    let active: Bool
    let sessionName: String
}

/// Snapshot of a server's tmux state plus the fetch lifecycle around it.
enum ServerTreeState: Equatable {
    case notFetched
    case fetching
    case loaded(sessions: [TmuxSessionInfo])
    case error(message: String)
}

/// Field-format strings sent to tmux. Combined into one shell command so the
/// whole thing rides on a single SSH exec channel.
enum TmuxQuery {
    private static let sessionFmt = "#{session_name}|#{?session_attached,1,0}"
    private static let windowFmt = "#{session_name}|#{window_id}|#{window_index}|#{window_name}|#{?window_active,1,0}"

    static func listCommand(tmuxBinary: String) -> String {
        // 2>/dev/null swallows "no server running on /tmp/tmux-…" — we want to
        // treat that as "no sessions" rather than error out.
        // `echo '==='` — the quotes matter. With unquoted `===`, zsh's
        // `=word` filename expansion treats `==` as a request to resolve a
        // command named `=`, errors with "== not found", and our separator
        // never reaches stdout. Bash and POSIX sh don't have this, so the
        // bug only surfaces against zsh-default hosts (macOS, Arch, …).
        return "\(tmuxBinary) list-sessions -F '\(sessionFmt)' 2>/dev/null; "
            + "echo '==='; "
            + "\(tmuxBinary) list-windows -a -F '\(windowFmt)' 2>/dev/null"
    }

    /// Parse the combined output. Returns the sessions in declaration order.
    static func parse(_ output: String) -> [TmuxSessionInfo] {
        let parts = output.components(separatedBy: "===")
        guard parts.count == 2 else { return [] }
        let sessionLines = parts[0].split(whereSeparator: \.isNewline).map(String.init).filter { !$0.isEmpty }
        let windowLines = parts[1].split(whereSeparator: \.isNewline).map(String.init).filter { !$0.isEmpty }

        var windowsBySession: [String: [TmuxWindowInfo]] = [:]
        for line in windowLines {
            let f = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 5,
                  let idx = Int(f[2]) else { continue }
            let info = TmuxWindowInfo(
                id: f[1],
                index: idx,
                name: f[3],
                active: f[4] == "1",
                sessionName: f[0]
            )
            windowsBySession[f[0], default: []].append(info)
        }

        var sessions: [TmuxSessionInfo] = []
        for line in sessionLines {
            let f = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 2 else { continue }
            let name = f[0]
            let windows = (windowsBySession[name] ?? []).sorted { $0.index < $1.index }
            sessions.append(TmuxSessionInfo(name: name, windows: windows, attached: f[1] == "1"))
        }
        return sessions
    }
}
