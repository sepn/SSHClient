import SwiftUI
import UIKit

/// Cache of terminal view controllers keyed by `Connection.ID`.
///
/// The cache lets us preserve the terminal view's state (scrollback, scroll
/// position, cursor) across navigation. Without it, every pop+re-enter of a
/// terminal would build a fresh view and the connection's running output would
/// start over from the top.
///
/// Eviction is owned by `SessionManager.disconnect`, which is the only path
/// that should destroy a terminal VC — view-tree pop alone never does.
@MainActor
final class TerminalViewControllerCache {
    static let shared = TerminalViewControllerCache()

    private var vcs: [Connection.ID: WebTerminalViewController] = [:]

    private init() {}

    func vc(for connection: Connection) -> WebTerminalViewController {
        if let existing = vcs[connection.id] { return existing }
        let vc = WebTerminalViewController(connection: connection)
        vcs[connection.id] = vc
        return vc
    }

    func evict(_ id: Connection.ID) {
        guard let vc = vcs.removeValue(forKey: id) else { return }
        vc.willMove(toParent: nil)
        vc.view.removeFromSuperview()
        vc.removeFromParent()
    }
}

/// Hosts a cached UIKit terminal for one connection.
struct SSHTerminalView: View {
    @EnvironmentObject private var manager: SessionManager
    @Environment(\.openInSidebar) private var openInSidebar
    @ObservedObject var connection: Connection
    @State private var sidebarPresented = false
    @State private var findShown = false
    @State private var findQuery = ""

    private var terminalVC: WebTerminalViewController {
        TerminalViewControllerCache.shared.vc(for: connection)
    }

    var body: some View {
        ZStack(alignment: .top) {
            ConnectionViewControllerRepresentable(connection: connection)
            if findShown {
                FindBar(
                    query: $findQuery,
                    onNext: { terminalVC.findNext(query: findQuery) },
                    onPrev: { terminalVC.findPrevious(query: findQuery) },
                    onChange: { q in terminalVC.findNext(query: q, incremental: true) },
                    onClose: {
                        findShown = false
                        findQuery = ""
                        terminalVC.clearFind()
                    }
                )
            }
        }
            .navigationTitle(connection.server.name)
            .navigationBarTitleDisplayMode(.inline)
            .ignoresSafeArea(.container, edges: .bottom)
            .toolbar {
                // On phone, back/edge-swipe is the navigator already — the
                // sidebar button is redundant. Kept on iPad for now; will
                // be replaced when the iPad NavigationSplitView lands.
                if UIDevice.current.userInterfaceIdiom != .phone {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button { sidebarPresented = true } label: {
                            Image(systemName: "list.bullet")
                        }
                    }
                }
                if connection.canReconnect {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button { connection.reconnect() } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button {
                            terminalVC.copySelection()
                        } label: {
                            Label("Copy Selection", systemImage: "doc.on.doc")
                        }
                        .disabled(connection.selectionText.isEmpty)
                        Button {
                            if let text = UIPasteboard.general.string, !text.isEmpty {
                                connection.send(ArraySlice(Array(text.utf8)))
                            }
                        } label: {
                            Label("Paste", systemImage: "doc.on.clipboard")
                        }
                        Button {
                            findShown = true
                        } label: {
                            Label("Find…", systemImage: "magnifyingglass")
                        }
                        // NavigationLink inside the menu pushes onto the
                        // outer NavigationStack, hitting the registered
                        // navigationDestination(for: Route.self) handler.
                        NavigationLink(value: Route.files(FileBrowserPath(server: connection.server, path: nil))) {
                            Label("Files…", systemImage: "folder")
                        }
                        Button(role: .destructive) {
                            manager.disconnect(server: connection.server)
                        } label: {
                            Label("Disconnect", systemImage: "powerplug")
                        }
                    } label: {
                        Image(systemName: "ellipsis").rotationEffect(.degrees(90))
                    }
                }
            }
            .sheet(isPresented: $sidebarPresented) {
                NavigationStack {
                    ServerNavigator(showsAddButton: false) { server, target in
                        sidebarPresented = false
                        openInSidebar?(server, target)
                    }
                    .navigationTitle("Servers")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .navigationBarTrailing) {
                            Button("Done") { sidebarPresented = false }
                        }
                    }
                }
            }
            // Connection lifetime is owned by SessionManager, not by this view.
            // Going back to the navigator just hides the terminal; the SSH/tmux
            // session keeps running so re-tapping a window (or another window
            // in the same session) is a near-instant context switch.
    }
}

/// Always returns the same cached terminal VC for a given connection — so
/// navigating back and forward preserves the terminal's scrollback, scroll
/// position, and cursor.
private struct ConnectionViewControllerRepresentable: UIViewControllerRepresentable {
    let connection: Connection

    func makeUIViewController(context: Context) -> ContainerController {
        ContainerController(connection: connection)
    }

    func updateUIViewController(_ uiViewController: ContainerController, context: Context) {
        uiViewController.show(connection: connection)
    }
}

/// Container that adopts the cached terminal VC as a child. Using a container
/// (rather than returning the cached VC directly to SwiftUI) avoids fights
/// when the VC is asked to be a child of a *different* SwiftUI host on
/// successive navigations — the cached VC is always our child, never SwiftUI's.
final class ContainerController: UIViewController {
    private var current: WebTerminalViewController?

    init(connection: Connection) {
        super.init(nibName: nil, bundle: nil)
        show(connection: connection)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        if let current { embed(current) }
    }

    func show(connection: Connection) {
        let vc = TerminalViewControllerCache.shared.vc(for: connection)
        if vc === current { return }
        if let current {
            current.willMove(toParent: nil)
            current.view.removeFromSuperview()
            current.removeFromParent()
        }
        current = vc
        if isViewLoaded { embed(vc) }
    }

    private func embed(_ vc: WebTerminalViewController) {
        // If the cached VC was previously embedded somewhere, detach.
        if vc.parent != nil {
            vc.willMove(toParent: nil)
            vc.view.removeFromSuperview()
            vc.removeFromParent()
        }
        addChild(vc)
        vc.view.frame = view.bounds
        vc.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(vc.view)
        vc.didMove(toParent: self)
    }
}

/// Inline find-in-scrollback bar overlaid at the top of the terminal. Stays
/// docked above the xterm.js viewport so users can keep typing into the
/// terminal under it; the system keyboard focus belongs to this text field
/// while the bar is visible.
private struct FindBar: View {
    @Binding var query: String
    var onNext: () -> Void
    var onPrev: () -> Void
    var onChange: (String) -> Void
    var onClose: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Find in scrollback", text: $query)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .submitLabel(.search)
                .focused($focused)
                .onSubmit(onNext)
                .onChange(of: query) { new in onChange(new) }
            Button(action: onPrev) {
                Image(systemName: "chevron.up")
            }
            .disabled(query.isEmpty)
            Button(action: onNext) {
                Image(systemName: "chevron.down")
            }
            .disabled(query.isEmpty)
            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.regularMaterial)
        .onAppear { focused = true }
    }
}
