import SwiftUI

struct ServerListView: View {
    @State private var navigationPath: [Route] = []
    @State private var hostKeyAlert: HostKeyAlert?
    @EnvironmentObject private var manager: SessionManager

    var body: some View {
        NavigationStack(path: $navigationPath) {
            ServerNavigator(
                showsAddButton: true,
                onAttach: { server, target in navigate(to: server, target: target) },
                onBrowseFiles: { server in navigationPath.append(.files(FileBrowserPath(server: server, path: nil))) }
            )
            .navigationTitle("Servers")
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .terminal(let target):
                    SSHTerminalDestination(target: target)
                        .environment(\.openInSidebar) { server, target in
                            navigate(to: server, target: target)
                        }
                case .files(let path):
                    FileBrowserView(server: path.server, path: path.path)
                }
            }
            .onAppear { wireHostKeyPresenter() }
            .alert(item: $hostKeyAlert) { alert in
                hostKeyAlertContent(alert)
            }
        }
    }

    private func navigate(to server: Server, target: Connection.Target) {
        let conn = manager.connect(to: server, target: target)
        let nt = NavigationTarget(connectionID: conn.id)
        // If the same connection is already on the stack, don't push a duplicate.
        if case .terminal(let last) = navigationPath.last, last == nt { return }
        navigationPath.append(.terminal(nt))
    }

    private func hostKeyAlertContent(_ alert: HostKeyAlert) -> Alert {
        switch alert.prompt {
        case .unknown(let host, let port, let fingerprint):
            return Alert(
                title: Text("Unknown host"),
                message: Text("First time connecting to \(host):\(port).\n\nFingerprint:\n\(fingerprint)"),
                primaryButton: .default(Text("Trust")) { alert.decide(true) },
                secondaryButton: .cancel(Text("Reject")) { alert.decide(false) }
            )
        case .changed(let host, let port, let stored, let current):
            return Alert(
                title: Text("⚠️ HOST KEY CHANGED"),
                message: Text("\(host):\(port).\n\nStored:\n\(stored)\n\nReceived:\n\(current)"),
                primaryButton: .destructive(Text("Trust new key")) { alert.decide(true) },
                secondaryButton: .cancel(Text("Reject")) { alert.decide(false) }
            )
        }
    }

    private func wireHostKeyPresenter() {
        manager.hostKeyPresenter = { [self] prompt, decide in
            hostKeyAlert = HostKeyAlert(prompt: prompt, decide: decide)
        }
    }
}

/// Reusable navigator body. Used both as the root view's content and inside the
/// in-terminal sidebar sheet. The caller decides what happens when a server or
/// window is "attached" — the root pushes onto the NavigationStack, the
/// sidebar dismisses itself and then does the same.
struct ServerNavigator: View {
    @StateObject private var viewModel = ServerListViewModel()
    @EnvironmentObject private var manager: SessionManager
    @State private var isAddingServer = false
    @State private var isShowingAbout = false
    @State private var expandedServers: Set<Server.ID> = []
    @State private var expandedSessions: Set<String> = []
    @State private var newSessionPromptServer: Server?
    @State private var newSessionName: String = ""
    @State private var newWindowPrompt: NewWindowPrompt?
    @State private var newWindowName: String = ""

    let showsAddButton: Bool
    /// Called when the user wants to attach to something. The caller is
    /// responsible for actually opening/foregrounding the connection.
    let onAttach: (Server, Connection.Target) -> Void
    /// Called when the user picks "Files…" on a server card. nil disables
    /// the affordance (used for the in-terminal sidebar sheet, where SFTP
    /// pushes from the root navigator instead).
    var onBrowseFiles: ((Server) -> Void)? = nil

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                ForEach(viewModel.servers) { server in
                    ServerCard(
                        server: server,
                        isExpanded: expandedServers.contains(server.id),
                        expandedSessions: $expandedSessions,
                        onTapServer: { handleServerTap(server) },
                        onTapWindow: { session, window in
                            onAttach(server, .tmuxAttach(sessionName: session.name, windowID: window.id))
                        },
                        onNewSession: {
                            newSessionPromptServer = server
                            newSessionName = ""
                        },
                        onNewWindow: { session in
                            newWindowPrompt = NewWindowPrompt(server: server, session: session.name)
                            newWindowName = ""
                        },
                        onKillWindow: { _, window in
                            manager.killTmuxWindow(server: server, windowID: window.id)
                        },
                        onDelete: { viewModel.delete(server) },
                        onDisconnect: { manager.disconnect(server: server) },
                        onBrowseFiles: onBrowseFiles.map { handler in { handler(server) } }
                    )
                }
            }
            .padding(.horizontal)
            .padding(.top, 8)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .toolbar {
            if showsAddButton {
                // The in-terminal sidebar reuses ServerNavigator without
                // showsAddButton; suppress About there to avoid pushing
                // a sheet from inside another sheet.
                ToolbarItem(placement: .navigationBarLeading) {
                    Button { isShowingAbout = true } label: { Image(systemName: "info.circle") }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { isAddingServer = true } label: { Image(systemName: "plus") }
                }
            }
        }
        .sheet(isPresented: $isAddingServer) {
            ServerConfigurationView { server in
                viewModel.addServer(server)
            }
        }
        .sheet(isPresented: $isShowingAbout) {
            NavigationStack {
                AboutView()
                    .toolbar {
                        ToolbarItem(placement: .navigationBarTrailing) {
                            Button("Done") { isShowingAbout = false }
                        }
                    }
            }
        }
        .alert("New tmux session", isPresented: Binding(
            get: { newSessionPromptServer != nil },
            set: { if !$0 { newSessionPromptServer = nil } }
        )) {
            TextField("session name", text: $newSessionName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Cancel", role: .cancel) { newSessionPromptServer = nil }
            Button("Create") {
                if let server = newSessionPromptServer, !newSessionName.isEmpty {
                    onAttach(server, .tmuxNewOrAttach(sessionName: newSessionName))
                }
                newSessionPromptServer = nil
            }
        }
        .alert("New tmux window", isPresented: Binding(
            get: { newWindowPrompt != nil },
            set: { if !$0 { newWindowPrompt = nil } }
        )) {
            TextField("window name (optional)", text: $newWindowName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Cancel", role: .cancel) { newWindowPrompt = nil }
            Button("Create") {
                if let p = newWindowPrompt {
                    manager.addTmuxWindow(
                        server: p.server,
                        session: p.session,
                        name: newWindowName.isEmpty ? nil : newWindowName
                    )
                }
                newWindowPrompt = nil
            }
        }
    }

    private func handleServerTap(_ server: Server) {
        if !server.useTmux {
            onAttach(server, .shell)
            return
        }
        let wasExpanded = expandedServers.contains(server.id)
        toggle(serverID: server.id)
        // Refresh on every expand so sessions created elsewhere become visible.
        if !wasExpanded {
            manager.refreshTree(for: server)
        }
    }

    private func toggle(serverID: Server.ID) {
        if expandedServers.contains(serverID) {
            expandedServers.remove(serverID)
        } else {
            expandedServers.insert(serverID)
        }
    }
}

/// Path value for the NavigationStack. We route by Connection id rather than
/// by Server, because the manager owns the connection lifecycle.
struct NavigationTarget: Hashable {
    let connectionID: Connection.ID
}

/// Heterogeneous navigation route. Terminals push by connection id; the
/// SFTP file browser pushes by `(server, path)` and manages its own
/// connection lifecycle internally.
enum Route: Hashable {
    case terminal(NavigationTarget)
    case files(FileBrowserPath)
}


private struct HostKeyAlert: Identifiable {
    let id = UUID()
    let prompt: HostKeyPrompt
    let decide: (Bool) -> Void
}

private struct NewWindowPrompt: Identifiable {
    let id = UUID()
    let server: Server
    let session: String
}

/// Resolves a `NavigationTarget` to the live Connection on the manager and
/// hosts the terminal view for it.
private struct SSHTerminalDestination: View {
    @EnvironmentObject private var manager: SessionManager
    let target: NavigationTarget

    var body: some View {
        if let connection = manager.connections[target.connectionID] {
            SSHTerminalView(connection: connection)
        } else {
            Color.black.ignoresSafeArea()
        }
    }
}

// MARK: - Card

private struct ServerCard: View {
    let server: Server
    let isExpanded: Bool
    @Binding var expandedSessions: Set<String>
    let onTapServer: () -> Void
    let onTapWindow: (TmuxSessionInfo, TmuxWindowInfo) -> Void
    let onNewSession: () -> Void
    let onNewWindow: (TmuxSessionInfo) -> Void
    let onKillWindow: (TmuxSessionInfo, TmuxWindowInfo) -> Void
    let onDelete: () -> Void
    let onDisconnect: () -> Void
    /// nil hides the "Files…" affordance — used when the card is rendered
    /// inside the in-terminal sidebar sheet, where pushing a new
    /// destination would land in the wrong navigation stack.
    let onBrowseFiles: (() -> Void)?

    @EnvironmentObject private var manager: SessionManager

    private var connection: Connection? { manager.connection(for: server) }

    var body: some View {
        VStack(spacing: 0) {
            // White card header. Row tap toggles expand; the kebab on the
            // right opens the per-server overflow menu (Files / Disconnect /
            // Delete). Replaces a long-press context menu — discoverability
            // matters more than the bit of horizontal space the icon costs.
            HStack(spacing: 0) {
                Button(action: onTapServer) {
                    HStack(spacing: 12) {
                        statusDot
                        VStack(alignment: .leading, spacing: 2) {
                            Text(server.name).font(.headline)
                            Text("\(server.username)@\(server.ipAddress):\(String(server.port))")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if server.useTmux {
                            Image(systemName: "chevron.right")
                                .foregroundStyle(.secondary)
                                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                                .animation(.easeInOut(duration: 0.15), value: isExpanded)
                        }
                    }
                    .padding(.leading, 12)
                    .padding(.vertical, 12)
                    .padding(.trailing, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Menu {
                    if let onBrowseFiles {
                        Button { onBrowseFiles() } label: {
                            Label("Files…", systemImage: "folder")
                        }
                    }
                    if connection != nil {
                        Button(role: .destructive) { onDisconnect() } label: {
                            Label("Disconnect", systemImage: "powerplug")
                        }
                    }
                    Button(role: .destructive) { onDelete() } label: {
                        Label("Delete", systemImage: "trash")
                    }
                } label: {
                    // Kebab (vertical ellipsis). SF Symbols ships horizontal
                    // ellipsis only — rotate 90° for the kebab look.
                    Image(systemName: "ellipsis")
                        .rotationEffect(.degrees(90))
                        .foregroundStyle(.secondary)
                        .frame(width: 36, height: 44)
                        .contentShape(Rectangle())
                }
                .padding(.trailing, 4)
            }
            .background(Color(uiColor: .secondarySystemGroupedBackground))

            // Gray tree band
            if isExpanded && server.useTmux {
                ServerTreeBand(
                    server: server,
                    expandedSessions: $expandedSessions,
                    onTapWindow: onTapWindow,
                    onNewSession: onNewSession,
                    onNewWindow: onNewWindow,
                    onKillWindow: onKillWindow
                )
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private var statusDot: some View {
        switch connection?.status {
        case .connected:
            Circle().fill(.green).frame(width: 8, height: 8)
        case .connecting:
            Circle().fill(.yellow).frame(width: 8, height: 8)
        case .disconnected:
            Circle().fill(.red).frame(width: 8, height: 8)
        default:
            Circle().fill(.clear).frame(width: 8, height: 8)
        }
    }
}

private struct ServerTreeBand: View {
    let server: Server
    @Binding var expandedSessions: Set<String>
    let onTapWindow: (TmuxSessionInfo, TmuxWindowInfo) -> Void
    let onNewSession: () -> Void
    let onNewWindow: (TmuxSessionInfo) -> Void
    let onKillWindow: (TmuxSessionInfo, TmuxWindowInfo) -> Void

    @EnvironmentObject private var manager: SessionManager

    var body: some View {
        VStack(spacing: 0) {
            switch manager.trees[server.id] ?? .notFetched {
            case .notFetched, .fetching:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading sessions…").foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(12)
            case .loaded(let sessions):
                if sessions.isEmpty {
                    Text("No tmux sessions running").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                } else {
                    ForEach(sessions) { session in
                        SessionRow(
                            server: server,
                            session: session,
                            isExpanded: expandedSessions.contains(key(server: server, session: session.name)),
                            onToggle: { toggle(server: server, session: session.name) },
                            onTapWindow: { onTapWindow(session, $0) },
                            onNewWindow: { onNewWindow(session) },
                            onKillWindow: { onKillWindow(session, $0) }
                        )
                    }
                }
                Button(action: onNewSession) {
                    HStack(spacing: 8) {
                        Image(systemName: "plus.circle.fill").foregroundStyle(.secondary)
                        Text("New session").foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 12).padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            case .error(let message):
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.red)
                    VStack(alignment: .leading) {
                        Text("Couldn't list sessions").font(.subheadline)
                        Text(message).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(3)
                    }
                    Spacer()
                    Button("Retry") { manager.refreshTree(for: server) }
                        .buttonStyle(.bordered)
                }
                .padding(12)
            }
        }
        .background(Color(uiColor: .tertiarySystemFill))
    }

    private func key(server: Server, session: String) -> String {
        "\(server.id.uuidString)|\(session)"
    }

    private func toggle(server: Server, session: String) {
        let k = key(server: server, session: session)
        if expandedSessions.contains(k) {
            expandedSessions.remove(k)
        } else {
            expandedSessions.insert(k)
        }
    }
}

private struct SessionRow: View {
    let server: Server
    let session: TmuxSessionInfo
    let isExpanded: Bool
    let onToggle: () -> Void
    let onTapWindow: (TmuxWindowInfo) -> Void
    let onNewWindow: () -> Void
    let onKillWindow: (TmuxWindowInfo) -> Void

    var body: some View {
        VStack(spacing: 0) {
            Button(action: onToggle) {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .animation(.easeInOut(duration: 0.15), value: isExpanded)
                    Text(session.name).font(.subheadline).bold()
                    if session.attached {
                        Text("attached").font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("\(session.windows.count) window\(session.windows.count == 1 ? "" : "s")")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                ForEach(session.windows) { win in
                    Button { onTapWindow(win) } label: {
                        HStack(spacing: 8) {
                            Text("\(win.index):").font(.caption).foregroundStyle(.secondary)
                            Text(win.name).font(.subheadline)
                            if win.active {
                                Image(systemName: "circle.fill").font(.system(size: 6))
                                    .foregroundStyle(.tint)
                            }
                            Spacer()
                        }
                        .padding(.leading, 36).padding(.trailing, 12).padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button(role: .destructive) { onKillWindow(win) } label: {
                            Label("Kill window", systemImage: "trash")
                        }
                    }
                }
                Button(action: onNewWindow) {
                    HStack(spacing: 8) {
                        Image(systemName: "plus.circle").font(.caption).foregroundStyle(.secondary)
                        Text("New window").font(.subheadline).foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.leading, 36).padding(.trailing, 12).padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

// MARK: - Sidebar bridging

/// Lets a deep child (the terminal screen) request "open this thing" against
/// the navigation path owned by the root view, without smuggling the path
/// binding through every intermediate view.
private struct OpenInSidebarKey: EnvironmentKey {
    static let defaultValue: ((Server, Connection.Target) -> Void)? = nil
}

extension EnvironmentValues {
    var openInSidebar: ((Server, Connection.Target) -> Void)? {
        get { self[OpenInSidebarKey.self] }
        set { self[OpenInSidebarKey.self] = newValue }
    }
}
