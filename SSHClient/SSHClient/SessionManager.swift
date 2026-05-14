import Foundation
import Combine
import NIOCore

/// Owns the set of live `Connection`s, the cached tmux trees per server, and
/// which connection (if any) is foregrounded.
///
/// - One `Connection` per `Server`. Tapping a window for a server with an
///   already-open connection reuses it (live `select-window` over the
///   existing -CC channel) rather than reconnecting.
/// - Tree state per server is cached in `trees` so the navigator can render
///   instantly; refreshes happen explicitly (first expand, pull-to-refresh).
/// - `current` is just the foreground pointer; it can be flipped by the
///   sidebar to switch which connection's terminal is on screen.
@MainActor
final class SessionManager: ObservableObject {
    static let shared = SessionManager()

    @Published private(set) var connections: [Connection.ID: Connection] = [:]
    @Published private(set) var current: Connection.ID?
    @Published private(set) var trees: [Server.ID: ServerTreeState] = [:]

    /// Host-key prompt forwarded to background fetches. Set once at app startup
    /// by the root view; the navigator's session-list refresh uses this so that
    /// the user sees the unknown/changed-key alert if a fresh exec connection
    /// trips it.
    var hostKeyPresenter: ((HostKeyPrompt, @escaping (Bool) -> Void) -> Void)?

    private var statusObservers: [Connection.ID: AnyCancellable] = [:]

    private init() {}

    /// Subscribe the manager's `objectWillChange` to a connection's status so
    /// rows watching the manager re-render when that connection transitions
    /// (idle → connecting → connected → disconnected).
    private func observe(_ conn: Connection) {
        statusObservers[conn.id] = conn.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    // MARK: Convenience

    var currentConnection: Connection? {
        guard let id = current else { return nil }
        return connections[id]
    }

    func connection(for server: Server) -> Connection? {
        connections.values.first { $0.server.id == server.id }
    }

    // MARK: Mutation — connections

    /// Open a connection for `server` if one doesn't already exist, and set it
    /// as current. If a connection already exists, just activate it (and
    /// optionally retarget it via `switchToTmux` if a window is supplied).
    @discardableResult
    func connect(to server: Server, target: Connection.Target = .shell) -> Connection {
        if let existing = connection(for: server) {
            current = existing.id
            switch target {
            case .shell:
                break
            case .tmuxNewOrAttach(let name):
                // Connection is already open against this server's tmux server;
                // reuse the live -CC channel to create+switch instead of opening
                // a second SSH transport (which would silently no-op).
                existing.createTmuxSessionAndSwitch(name: name)
                scheduleTreeRefresh(for: server)
            case .tmuxAttach(let session, .some(let win)):
                existing.switchToTmux(session: session, windowID: win)
                // Refresh so the navigator's "active window" indicator
                // tracks the switch we just made.
                scheduleTreeRefresh(for: server)
            case .tmuxAttach:
                break
            }
            return existing
        }
        let conn = Connection(server: server)
        conn.target = target
        connections[conn.id] = conn
        observe(conn)
        current = conn.id
        if case .tmuxNewOrAttach = target {
            // First time opening this server: refresh after the SSH+tmux
            // handshake has had time to complete so the new session shows
            // up in the navigator without a manual collapse/expand.
            scheduleTreeRefresh(for: server, delay: 1.2)
        }
        return conn
    }

    /// Schedule a tree refresh slightly in the future so any in-flight tmux
    /// command (issued over -CC, or the initial -CC handshake) has had time
    /// to roundtrip before we list the new state.
    private func scheduleTreeRefresh(for server: Server, delay: TimeInterval = 0.4) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.refreshTree(for: server)
        }
    }

    /// Tear down a connection and remove it from the manager.
    func disconnect(_ id: Connection.ID) {
        guard let conn = connections.removeValue(forKey: id) else { return }
        statusObservers.removeValue(forKey: id)
        conn.teardown()
        TerminalViewControllerCache.shared.evict(id)
        if current == id {
            current = connections.keys.first
        }
    }

    func disconnect(server: Server) {
        if let conn = connection(for: server) {
            disconnect(conn.id)
        }
    }

    /// Make `id` the foreground connection (no-op if not present).
    func select(_ id: Connection.ID) {
        guard connections[id] != nil else { return }
        current = id
    }

    // MARK: Mutation — tmux tree cache

    /// Fetch (or refetch) the session/window tree for `server` over a fresh
    /// short-lived exec. Result is stored in `trees`.
    func refreshTree(for server: Server) {
        // Don't double-fetch.
        if case .fetching = trees[server.id] { return }
        trees[server.id] = .fetching

        let presenter = hostKeyPresenter ?? { _, decide in decide(false) }
        SSHService.runCaptured(
            on: server,
            command: TmuxQuery.listCommand(tmuxBinary: server.tmuxBinary),
            hostKeyPrompt: { prompt, decide in
                DispatchQueue.main.async { presenter(prompt, decide) }
            }
        ).whenComplete { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .success(let output):
                    let sessions = TmuxQuery.parse(output)
                    self.trees[server.id] = .loaded(sessions: sessions)
                case .failure(let error):
                    self.trees[server.id] = .error(message: FriendlyError.describe(error))
                }
            }
        }
    }

    /// Drop a server's tree (e.g. after delete, or to force a fresh fetch on
    /// next expand).
    func clearTree(for server: Server) {
        trees[server.id] = .notFetched
    }

    /// Run a tmux command over a fresh exec, then refresh the tree on success.
    /// Used by the navigator's add/kill window affordances. We use exec rather
    /// than the live -CC channel so the operation works whether or not the
    /// server has an open foreground connection.
    private func runTmuxAndRefresh(server: Server, command: String) {
        let presenter = hostKeyPresenter ?? { _, decide in decide(false) }
        SSHService.runCaptured(
            on: server,
            command: command,
            hostKeyPrompt: { prompt, decide in
                DispatchQueue.main.async { presenter(prompt, decide) }
            }
        ).whenComplete { [weak self] _ in
            Task { @MainActor in
                self?.refreshTree(for: server)
            }
        }
    }

    /// `tmux new-window -t <session>` (optionally named) over a fresh exec.
    func addTmuxWindow(server: Server, session: String, name: String?) {
        var cmd = "\(server.tmuxBinary) new-window -t \(shellQuote(session))"
        if let name, !name.isEmpty {
            cmd += " -n \(shellQuote(name))"
        }
        runTmuxAndRefresh(server: server, command: cmd)
    }

    /// `tmux kill-window -t <id>` over a fresh exec.
    func killTmuxWindow(server: Server, windowID: String) {
        runTmuxAndRefresh(server: server, command: "\(server.tmuxBinary) kill-window -t \(windowID)")
    }

    /// Quote a string for the tmux/sh command-line. Wrap in single quotes; an
    /// embedded `'` becomes `'\''`.
    private func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: App lifecycle

    /// Called on `scenePhase` → `.background`/`.inactive`. iOS will kill our
    /// SSH sockets within seconds in the background; we proactively tear down
    /// any tmux connection so the resume path can reattach cleanly.
    func appWillResignActive() {
        for conn in connections.values {
            conn.suspendForBackground()
        }
    }

    /// Called on `scenePhase` → `.active`. Walks the suspended tmux
    /// connections and reconnects them to the same session/window.
    func appDidBecomeActive() {
        for conn in connections.values {
            conn.resumeFromBackground()
        }
    }
}


