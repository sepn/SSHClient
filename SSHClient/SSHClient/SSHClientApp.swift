import SwiftUI

@main
struct SSHClientApp: App {
    @StateObject private var sessionManager = SessionManager.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ServerListView()
                .environmentObject(sessionManager)
        }
        .onChange(of: scenePhase) { phase in
            // tmux auto-reattach: iOS kills SSH sockets shortly after we
            // hit .background. We tear them down proactively (silent — no
            // on-terminal banner) and reconnect on .active. Plain-shell
            // connections are excluded: their remote state dies with the
            // socket, so reattach is pointless and would mask the
            // disconnection from the user.
            //
            // Don't suspend on .inactive — iOS passes through .inactive
            // for transient events (Control Center, app-switcher peek,
            // notifications, even initial launch). Tearing down for any
            // of those causes a needless reconnect cycle that locks the
            // terminal until the new -CC handshake finishes.
            switch phase {
            case .active:
                sessionManager.appDidBecomeActive()
            case .background:
                sessionManager.appWillResignActive()
            case .inactive:
                break
            @unknown default:
                break
            }
        }
    }
}
