import Foundation
import NIOCore

/// One live binding between a `Server` and the SSH/terminal stack.
///
/// Owns the long-lived state for a single tab: the `SSHService`, the optional
/// tmux control-mode parser, the connection status, and the IO callbacks the
/// view controller hooks into. The view controller hands its bytes/resize
/// events to a `Connection` and registers callbacks for incoming bytes,
/// host-key prompts, and disconnect notifications.
///
/// In v1 a `SessionManager` holds at most one of these at a time. The class
/// is designed so multiple instances can coexist later without touching this
/// file (concurrent connections == multiple Connections in the manager).
@MainActor
final class Connection: ObservableObject, Identifiable {
    let id = UUID()
    let server: Server

    /// What to launch on the remote side once the SSH transport is up.
    enum Target: Equatable {
        /// Plain login shell. Only meaningful when `server.useTmux == false`.
        case shell
        /// `tmux -CC new-session -A -s <name>` — create or attach.
        case tmuxNewOrAttach(sessionName: String)
        /// `tmux -CC attach -t <name>`, optionally selecting a specific window.
        case tmuxAttach(sessionName: String, windowID: String?)
    }

    enum Status: Equatable {
        case idle
        case connecting
        case connected
        case disconnected(reason: String?)
    }

    @Published private(set) var status: Status = .idle

    /// One-shot Meta/Alt: when true, the next outbound keystroke is prefixed
    /// with ESC (xterm meta convention — `Alt-B` becomes `ESC b`) and then
    /// auto-disarms. Toggled by the "Alt" key on the accessory bar.
    @Published var metaArmed: Bool = false
    /// One-shot Ctrl: when true, the next outbound keystroke is mapped to its
    /// control-code form (`a`/`A` → 0x01, `c` → 0x03, etc.) and the flag
    /// disarms. Toggled by the "Ctrl" key on the accessory bar. Honored on
    /// every send path so it works whether the keystroke came from the bar,
    /// the soft keyboard, or a hardware keyboard.
    @Published var ctrlArmed: Bool = false
    /// Current xterm.js selection of the active window, mirrored up from the
    /// JS side so SwiftUI toolbars can disable "Copy" when nothing is
    /// selected. Empty string when no selection.
    @Published var selectionText: String = ""
    /// What this connection should run on start/reconnect. The manager sets
    /// this before calling `start`; reconnect replays it.
    var target: Target = .shell

    /// The view controller sets these to receive incoming events. They're
    /// optional because the connection may outlive any particular view
    /// (e.g. while swapping which connection is foregrounded).
    ///
    /// Per-window terminal model:
    ///   - onWindowAttach(id): the view should make window `id`'s xterm
    ///     instance the visible one (create it if it doesn't exist).
    ///   - onWindowFeed(id, data): write `data` to window `id`'s xterm.
    ///   - onWindowEvict(id): destroy window `id`'s xterm instance.
    /// `id` is `__shell` for non-tmux connections and during the brief
    /// bootstrap window before we've discovered the real tmux window id;
    /// otherwise it's a tmux window id like `@3`.
    var onWindowAttach: ((String) -> Void)?
    var onWindowFeed: ((String, Data) -> Void)?
    var onWindowEvict: ((String) -> Void)?
    /// Wipe screen + scrollback for the given window. Called before
    /// re-feeding a `capture-pane` snapshot so the absolute-positioning
    /// escapes in the snapshot don't pile onto stale content from a prior
    /// attach to the same window.
    var onWindowReset: ((String) -> Void)?
    var hostKeyPresenter: ((HostKeyPrompt, @escaping (Bool) -> Void) -> Void)?

    /// Sentinel window id used for non-tmux connections and as the bootstrap
    /// terminal where the "Connecting to…" banner appears before we know
    /// which real tmux window to attach.
    static let shellWindowID = "__shell"

    /// The window the view is currently displaying. Drives where status
    /// banners and unmapped pane output land.
    private(set) var currentWindowID: String = Connection.shellWindowID

    /// pane id → window id, populated by `list-panes -aF` after each
    /// tmux structural change so paneOutput can be routed to the right
    /// per-window xterm instance.
    private var paneToWindow: [String: String] = [:]

    /// What the view should attach when it first reports ready. Always the
    /// shell sentinel — the real tmux window id isn't known yet at that
    /// point, and we'd rather show "Connecting…" on a placeholder than
    /// block the bootstrap on the tmux handshake.
    var initialWindowID: String { Connection.shellWindowID }

    /// Outcome of a tmux -CC command. Body is the %end/%error payload as
    /// tmux emitted it (trim/parse at the call site as needed).
    enum TmuxResponse {
        case ok(String)
        case error(String)
    }

    private var sshService = SSHService()
    private var tmuxParser: TmuxControlParser?
    /// FIFO callbacks for tmux command responses. tmux processes -CC commands
    /// serially and emits one %begin/%end pair per command in order, so we
    /// can match responses to senders by dequeuing the head on %end.
    private var pendingResponses: [(TmuxResponse) -> Void] = []
    /// Cached terminal size for re-sending after reconnect.
    private var lastSize: (cols: Int, rows: Int) = (80, 24)

    init(server: Server) {
        self.server = server
    }

    // MARK: Lifecycle

    func start(cols: Int, rows: Int, target: Target? = nil) {
        guard status == .idle || isDisconnected else { return }
        if let target { self.target = target }
        lastSize = (cols, rows)
        status = .connecting
        emitMessage("Connecting to \(server.username)@\(server.ipAddress):\(String(server.port))...\r\n")

        sshService.connect(to: server, hostKeyPrompt: { [weak self] prompt, decide in
            Task { @MainActor in self?.hostKeyPresenter?(prompt, decide) }
        }).whenComplete { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .success:
                    self.openChannel(cols: cols, rows: rows)
                case .failure(let error):
                    self.markDisconnected(reason: FriendlyError.describe(error))
                }
            }
        }
    }

    private func openChannel(cols: Int, rows: Int) {
        let onData: (Data) -> Void = { [weak self] data in
            Task { @MainActor in self?.handleIncoming(data) }
        }
        let onExit: (Int) -> Void = { [weak self] code in
            Task { @MainActor in self?.emitMessage("\r\n[shell exited with status \(code)]\r\n") }
        }
        let onClose: () -> Void = { [weak self] in
            Task { @MainActor in self?.markDisconnected(reason: nil) }
        }

        let channelFuture: EventLoopFuture<Void>
        switch target {
        case .shell:
            channelFuture = sshService.startShell(
                cols: cols, rows: rows,
                onData: onData, onExit: onExit, onClose: onClose
            )
        case .tmuxNewOrAttach(let name):
            tmuxParser = TmuxControlParser()
            channelFuture = sshService.startTmuxControlMode(
                exec: "\(server.tmuxBinary) -CC new-session -A -s \(shellQuote(name))",
                cols: cols, rows: rows,
                onData: onData, onExit: onExit, onClose: onClose
            )
        case .tmuxAttach(let name, _):
            tmuxParser = TmuxControlParser()
            // Use `new-session -A -s` even when "attaching": -A attaches if the
            // session exists (which it must, since we listed it). `attach -t`
            // works too but doesn't reliably trigger an initial redraw of the
            // pane on this client — `new-session -A -s` does, matching the
            // behavior we already validated for tmuxNewOrAttach.
            channelFuture = sshService.startTmuxControlMode(
                exec: "\(server.tmuxBinary) -CC new-session -A -s \(shellQuote(name))",
                cols: cols, rows: rows,
                onData: onData, onExit: onExit, onClose: onClose
            )
        }

        channelFuture.whenComplete { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .success:
                    self.status = .connected
                    if self.tmuxParser != nil {
                        self.bootstrapTmux(cols: cols, rows: rows)
                    }
                case .failure(let error):
                    self.markDisconnected(reason: FriendlyError.describe(error))
                }
            }
        }
    }

    /// Drive the tmux -CC handshake. Note: -CC mode does **not** auto-push
    /// the initial pane state on attach — `refresh-client` only sets size
    /// and asks tmux to call any subsequent writes "dirty" for this client.
    /// To paint the current screen we have to `capture-pane` explicitly and
    /// feed its body to the per-window xterm. Live updates from running
    /// processes still flow as `%output` after this.
    ///
    /// Order:
    ///   1. `list-panes` — populate `paneToWindow` so subsequent `%output`
    ///      routes to the right window's xterm.
    ///   2. `select-window @target` (or discover via display-message) —
    ///      moves tmux's current window so future select-pane/send-keys
    ///      target what the user picked.
    ///   3. `refresh-client -C cols x rows` — tells tmux the client size.
    ///   4. `capture-pane -p -e -t @target` — pulls the visible screen and
    ///      any scrollback for the target window's active pane, and feeds
    ///      it to the window's xterm so vi/htop/etc. render immediately
    ///      instead of staying blank until the next keystroke.
    private func bootstrapTmux(cols: Int, rows: Int) {
        refreshPaneToWindow()
        if case .tmuxAttach(_, .some(let windowID)) = target {
            sendTmuxCommand("select-window -t \(windowID)")
            transitionToWindow(windowID)
            sendTmuxCommand("refresh-client -C \(cols)x\(rows)")
            captureAndFeed(windowID: windowID)
        } else {
            sendTmuxCommandWithResponse("display-message -p '#{window_id}'") { [weak self] result in
                guard let self, case .ok(let body) = result else { return }
                let id = body.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !id.isEmpty else { return }
                self.transitionToWindow(id)
                self.sendTmuxCommand("refresh-client -C \(cols)x\(rows)")
                self.captureAndFeed(windowID: id)
            }
        }
    }

    /// Ask tmux for the visible pane content of `windowID`'s active pane and
    /// write it into the window's xterm. Uses `capture-pane -p -e` so
    /// escape sequences (colors, cursor positioning) are preserved. Resets
    /// the xterm first so absolute-positioned escapes (vi, htop, etc.)
    /// don't paint on top of a previous snapshot.
    private func captureAndFeed(windowID: String) {
        onWindowReset?(windowID)
        sendTmuxCommandWithResponse("capture-pane -p -e -t \(windowID)") { [weak self] result in
            guard let self, case .ok(let body) = result else { return }
            // Body lines are joined with '\n' by the parser; tmux's
            // capture-pane output expects `\r\n` between rows so the xterm
            // doesn't run lines together.
            let normalized = body.replacingOccurrences(of: "\n", with: "\r\n")
            self.onWindowFeed?(windowID, Data(normalized.utf8))
        }
    }

    /// Replace `paneToWindow` with a fresh `tmux list-panes -aF` snapshot.
    /// Called on connect and after every structural change (window add/close,
    /// switch). Cheap — one tmux command, body is tiny.
    private func refreshPaneToWindow() {
        // `-s` scopes to the current session (which is what we're attached
        // to in -CC mode). Don't use `-a`: in -CC command mode tmux returns
        // an empty body for `list-panes -a` (works fine via shell exec, just
        // not over -CC). `-s` works reliably.
        sendTmuxCommandWithResponse("list-panes -s -F '#{pane_id}|#{window_id}'") { [weak self] result in
            guard let self, case .ok(let body) = result else { return }
            var map: [String: String] = [:]
            for line in body.split(whereSeparator: \.isNewline) {
                let parts = line.split(separator: "|", maxSplits: 1).map(String.init)
                if parts.count == 2 { map[parts[0]] = parts[1] }
            }
            self.paneToWindow = map
        }
    }

    /// Swap the visible terminal from the current window to `windowID`. If
    /// we're leaving the shell placeholder, evict it so it doesn't sit
    /// around in JS holding the boot banner forever.
    private func transitionToWindow(_ windowID: String) {
        guard windowID != currentWindowID else { return }
        let leaving = currentWindowID
        currentWindowID = windowID
        onWindowAttach?(windowID)
        if leaving == Connection.shellWindowID {
            onWindowEvict?(Connection.shellWindowID)
        }
    }

    func reconnect() {
        guard isDisconnected else { return }
        teardown()
        sshService = SSHService()
        tmuxParser = nil
        paneToWindow.removeAll()
        pendingResponses.removeAll()
        // Reattach the shell placeholder so the reconnect banner has a
        // surface to land on; discovery will switch us back to the real
        // window once tmux is up.
        let resumingWindow = currentWindowID
        currentWindowID = Connection.shellWindowID
        onWindowAttach?(Connection.shellWindowID)
        emitMessage("\r\n")
        status = .idle
        _ = resumingWindow  // intentionally unused — discovery re-derives the active window
        start(cols: lastSize.cols, rows: lastSize.rows)
    }

    func teardown() {
        sshService.disconnect()
    }

    /// True when this connection runs through tmux -CC. Reattach makes sense
    /// here because remote state (panes, scrollback, processes) survives the
    /// dropped SSH transport — we just point at the same tmux session again.
    var isTmux: Bool {
        switch target {
        case .shell: return false
        case .tmuxNewOrAttach, .tmuxAttach: return true
        }
    }

    /// Called when the app moves to background. iOS will likely kill the SSH
    /// socket within seconds; rather than let the user discover that on next
    /// launch with a stale terminal, we tear down proactively and silently.
    /// On `resumeFromBackground` we'll reconnect any tmux session in place.
    /// Plain-shell connections are left alone — their remote state is lost
    /// the moment the socket dies, so reattach has no value.
    func suspendForBackground() {
        guard isTmux else { return }
        guard !isDisconnected else { return }
        suspendedForBackground = true
        teardown()
        // Mark disconnected without printing the "[disconnected — tap ↻]"
        // banner: we'll either reconnect silently on foreground or, if the
        // user opens the screen mid-suspension, the empty terminal is the
        // honest state.
        status = .disconnected(reason: nil)
    }

    /// Companion to `suspendForBackground`. Reconnects iff this connection was
    /// the one we put to sleep — manual disconnects via the user staying in
    /// the foreground aren't auto-revived.
    func resumeFromBackground() {
        guard suspendedForBackground else { return }
        suspendedForBackground = false
        guard isDisconnected, isTmux else { return }
        reconnect()
    }

    /// Set by `suspendForBackground` so `resumeFromBackground` knows to act.
    /// Cleared on resume, on manual reconnect, and on teardown via the manager.
    private var suspendedForBackground = false

    // MARK: Outbound

    func send(_ bytes: ArraySlice<UInt8>) {
        // Apply armed modifiers in xterm convention:
        //   Ctrl-x => map first byte via byte & 0x1F (so 'a'/'A' → 0x01, 'c' → 0x03, etc.)
        //   Alt-x  => prefix the whole packet with ESC
        //   Both   => Ctrl maps the byte, then Alt wraps with ESC (i.e., ESC <Ctrl-byte>)
        // Each modifier disarms after it fires. Treats the chunk as one key,
        // since terminal input arrives one keystroke at a time in practice.
        var working: [UInt8] = Array(bytes)
        if ctrlArmed && !working.isEmpty {
            working[0] = working[0] & 0x1F
            ctrlArmed = false
        }
        let toSend: ArraySlice<UInt8>
        if metaArmed && !working.isEmpty {
            var prefixed = [UInt8]()
            prefixed.reserveCapacity(working.count + 1)
            prefixed.append(0x1B)
            prefixed.append(contentsOf: working)
            toSend = ArraySlice(prefixed)
            metaArmed = false
        } else {
            toSend = ArraySlice(working)
        }
        if tmuxParser != nil {
            // tmux control mode: keystrokes go through `send-keys -H <hex>`.
            // We target the *window* (not a tracked pane id) so tmux resolves
            // to whatever pane is currently active in that window. Targeting
            // a pane id we latched from a stray `%output` is racy — if the
            // old pane emits anything between switch-client and the new
            // pane's redraw, we'd end up sending keystrokes to the wrong
            // window. The window id we update synchronously on switch, so
            // it's always correct.
            //
            // During the bootstrap window (before we've discovered the real
            // tmux window id, currentWindowID == shellWindowID), drop the
            // keystrokes — there's no real target yet, the user is looking
            // at the "Connecting…" banner.
            guard currentWindowID != Connection.shellWindowID else { return }
            let hex = toSend.map { String(format: "%02x", $0) }.joined(separator: " ")
            sendTmuxCommand("send-keys -t \(currentWindowID) -H \(hex)")
        } else {
            sshService.send(toSend)
        }
    }

    func resize(cols: Int, rows: Int) {
        lastSize = (cols, rows)
        if tmuxParser != nil {
            sendTmuxCommand("refresh-client -C \(cols)x\(rows)")
        } else {
            sshService.resize(cols: cols, rows: rows)
        }
    }

    /// Switch the live tmux client to a different session/window over the
    /// existing -CC channel — no new SSH connection.
    func switchToTmux(session: String, windowID: String) {
        guard tmuxParser != nil else { return }
        transitionToWindow(windowID)
        sendTmuxCommand("switch-client -t \(shellQuote(session))")
        sendTmuxCommand("select-window -t \(windowID)")
        refreshPaneToWindow()
        captureAndFeed(windowID: windowID)
    }

    /// Create a new tmux session named `name` (idempotent — `new-session -d`
    /// fails harmlessly if the session already exists) and switch the live
    /// -CC client to it. Used when the user picks "New session" on a server
    /// whose connection is already open.
    func createTmuxSessionAndSwitch(name: String) {
        guard tmuxParser != nil else { return }
        sendTmuxCommand("new-session -d -s \(shellQuote(name))")
        sendTmuxCommand("switch-client -t \(shellQuote(name))")
        // Discover the new session's active window id and paint its current
        // pane via capture-pane. tmux's -CC mode doesn't auto-emit `%output`
        // for the now-active pane — without an explicit capture we'd see a
        // blank terminal until the user types.
        sendTmuxCommandWithResponse("display-message -p '#{window_id}'") { [weak self] result in
            guard let self, case .ok(let body) = result else { return }
            let id = body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { return }
            self.transitionToWindow(id)
            self.refreshPaneToWindow()
            self.captureAndFeed(windowID: id)
        }
    }

    // MARK: Inbound

    private func handleIncoming(_ data: Data) {
        guard let parser = tmuxParser else {
            emitBytes(ArraySlice(data))
            return
        }
        for event in parser.feed(data) {
            switch event {
            case .paneOutput(let pane, let bytes):
                let window = paneToWindow[pane] ?? currentWindowID
                onWindowFeed?(window, bytes)
            case .exit(let reason):
                emitMessage("\r\n[tmux exited\(reason.map { ": \($0)" } ?? "")]\r\n")
            case .endResponse(_, let body):
                if !pendingResponses.isEmpty {
                    let cb = pendingResponses.removeFirst()
                    cb(.ok(body))
                }
            case .errorResponse(_, let body):
                if !pendingResponses.isEmpty {
                    let cb = pendingResponses.removeFirst()
                    cb(.error(body))
                }
            case .beginResponse:
                break
            case .notification(let line):
                handleTmuxNotification(line)
            }
        }
    }

    /// Parse a `%notification` line for the structural events we care about:
    /// `%window-close @id` — evict the per-window xterm; `%window-add @id`
    /// or `%window-renamed-by-id` — refresh the pane→window map so future
    /// bytes route correctly. Everything else is logged for now.
    private func handleTmuxNotification(_ line: String) {
        if line.hasPrefix("%window-close ") {
            let id = String(line.dropFirst("%window-close ".count))
                .trimmingCharacters(in: .whitespaces)
            if !id.isEmpty {
                onWindowEvict?(id)
                paneToWindow = paneToWindow.filter { $0.value != id }
            }
            return
        }
        if line.hasPrefix("%window-add ") || line.hasPrefix("%window-renamed ") {
            refreshPaneToWindow()
            return
        }
        NSLog("[tmux] %@", line)
    }

    private func markDisconnected(reason: String?) {
        guard !isDisconnected else { return }
        status = .disconnected(reason: reason)
        // Don't write a banner if we're going to silently reconnect when the
        // app comes back to the foreground — the user shouldn't see "[tap ↻
        // to reconnect]" on a session we'll fix ourselves.
        if suspendedForBackground { return }
        if let reason {
            emitMessage("\r\n[connect failed: \(reason)]\r\n[tap ↻ to retry]\r\n")
        } else {
            emitMessage("\r\n[disconnected — tap ↻ to reconnect]\r\n")
        }
    }

    private func sendTmuxCommand(_ cmd: String) {
        // Even commands we don't care about responses for produce a
        // %begin/%end pair — drop a no-op callback into the FIFO so the
        // ordering stays correct for callbacks we *do* care about.
        pendingResponses.append({ _ in })
        let line = cmd + "\n"
        sshService.send(ArraySlice(Array(line.utf8)))
    }

    /// Like `sendTmuxCommand` but invokes `completion` when tmux emits the
    /// matching `%end`/`%error` block. tmux processes -CC commands serially,
    /// so order is guaranteed.
    private func sendTmuxCommandWithResponse(_ cmd: String, completion: @escaping (TmuxResponse) -> Void) {
        pendingResponses.append(completion)
        let line = cmd + "\n"
        sshService.send(ArraySlice(Array(line.utf8)))
    }

    /// Quote a string for the tmux command-line. Tmux uses sh-like quoting:
    /// wrap in single quotes; an embedded `'` becomes `'\''`.
    fileprivate func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func emitBytes(_ bytes: ArraySlice<UInt8>) {
        onWindowFeed?(currentWindowID, Data(bytes))
    }
    private func emitMessage(_ s: String) {
        onWindowFeed?(currentWindowID, Data(s.utf8))
    }

    private var isDisconnected: Bool {
        if case .disconnected = status { return true }
        return false
    }

    var canReconnect: Bool { isDisconnected }
}
