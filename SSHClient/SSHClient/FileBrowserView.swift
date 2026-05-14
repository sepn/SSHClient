import SwiftUI
import UIKit
import NIOCore

/// Read-only SFTP browser. Connects fresh on appear; tears the SFTP
/// session down on disappear. Each subdirectory pushes a child instance,
/// so going deep makes one connection per visible level — fine for an MVP
/// (each connection is ~100ms).
///
/// Tap a file → action sheet → "Save to Files" hands the bytes to the
/// system document picker so the user can drop the download into iCloud
/// Drive, On My iPhone, etc. Upload / delete / rename are deliberately
/// out of scope for this slice.
struct FileBrowserView: View {
    let server: Server
    /// nil means "use realpath('.')" — this is how the root view enters
    /// from the navigator. Subdirectories pass an absolute path.
    let path: String?

    @StateObject private var model = FileBrowserModel()
    @State private var saveData: SaveDocument?
    @State private var hostKeyAlert: HostKeyAlert?

    var body: some View {
        Group {
            switch model.state {
            case .loading:
                ProgressView("Connecting…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .ready(let resolvedPath, let entries):
                List {
                    if let parent = parent(of: resolvedPath) {
                        parentRow(parent: parent)
                    }
                    if entries.isEmpty {
                        Text("Empty directory").foregroundStyle(.secondary)
                    } else {
                        ForEach(entries) { entry in
                            row(entry: entry, parentPath: resolvedPath)
                        }
                    }
                }
                .listStyle(.plain)
            case .failed(let message):
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 36))
                        .foregroundStyle(.secondary)
                    Text("Couldn't browse files").font(.headline)
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(navigationTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if case .ready = model.state {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { model.reload(server: server, path: path) } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
        }
        .task {
            // .task auto-cancels on disappear, but the SFTPClient lifecycle
            // is event-loop-based, not Task-cancellation-based. Drive both:
            // start in .task, tear down in .onDisappear.
            model.start(server: server, path: path) { prompt, decide in
                hostKeyAlert = HostKeyAlert(prompt: prompt, decide: decide)
            }
        }
        .onDisappear { model.disconnect() }
        .sheet(item: $saveData) { doc in
            DocumentSaver(data: doc.data, suggestedName: doc.name)
        }
        .alert(item: $hostKeyAlert) { alert in
            hostKeyDecisionAlert(alert)
        }
    }

    private var navigationTitle: String {
        switch model.state {
        case .ready(let resolvedPath, _):
            return resolvedPath
        default:
            return path ?? server.name
        }
    }

    private func parentRow(parent: String) -> some View {
        // Push as Route.files so the value matches the navigationDestination
        // registered up at ServerListView. A bare FileBrowserPath has no
        // registered destination, so the link would highlight but never
        // navigate — same gotcha as the subdirectory rows below.
        NavigationLink(value: Route.files(FileBrowserPath(server: server, path: parent))) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.up.left.circle")
                    .frame(width: 22)
                    .foregroundStyle(Color.accentColor)
                Text("..")
                    .font(.body.monospaced())
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
    }

    /// Returns the parent of an absolute path, or nil when already at "/".
    private func parent(of path: String) -> String? {
        guard path != "/" else { return nil }
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        guard let slash = trimmed.lastIndex(of: "/") else { return nil }
        if slash == trimmed.startIndex { return "/" }
        return String(trimmed[..<slash])
    }

    @ViewBuilder
    private func row(entry: SFTPClient.File, parentPath: String) -> some View {
        if entry.isDirectory {
            NavigationLink(value: Route.files(FileBrowserPath(server: server, path: join(parentPath, entry.name)))) {
                cell(entry: entry)
            }
        } else {
            Button {
                model.download(entry: entry, parentPath: parentPath) { result in
                    switch result {
                    case .success(let data):
                        saveData = SaveDocument(name: entry.name, data: data)
                    case .failure(let error):
                        model.surfaceDownloadError(error)
                    }
                }
            } label: {
                cell(entry: entry)
            }
            .buttonStyle(.plain)
        }
    }

    private func cell(entry: SFTPClient.File) -> some View {
        HStack(spacing: 12) {
            Image(systemName: glyph(for: entry))
                .frame(width: 22)
                .foregroundStyle(entry.isDirectory ? Color.accentColor : Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name).font(.body)
                if let size = entry.size, !entry.isDirectory {
                    Text(formattedSize(size))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if entry.isDirectory {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .contentShape(Rectangle())
    }

    private func glyph(for entry: SFTPClient.File) -> String {
        if entry.isDirectory { return "folder" }
        if entry.isSymlink { return "arrow.triangle.branch" }
        return "doc"
    }

    private func formattedSize(_ size: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }

    private func join(_ parent: String, _ child: String) -> String {
        if parent.hasSuffix("/") { return parent + child }
        return parent + "/" + child
    }

    private func hostKeyDecisionAlert(_ alert: HostKeyAlert) -> Alert {
        switch alert.prompt {
        case .unknown(let host, let port, let fingerprint):
            return Alert(
                title: Text("Unknown host"),
                message: Text("First time connecting to \(host):\(port).\n\nFingerprint:\n\(fingerprint)\n\nTrust this key?"),
                primaryButton: .default(Text("Trust")) { alert.decide(true) },
                secondaryButton: .cancel(Text("Reject")) { alert.decide(false) }
            )
        case .changed(let host, let port, let stored, let current):
            return Alert(
                title: Text("⚠️ HOST KEY CHANGED"),
                message: Text("\(host):\(port) presented a different key.\n\nStored:\n\(stored)\n\nReceived:\n\(current)"),
                primaryButton: .destructive(Text("Trust new key")) { alert.decide(true) },
                secondaryButton: .cancel(Text("Reject")) { alert.decide(false) }
            )
        }
    }
}

/// Navigation-stack value for pushing into a subdirectory. Hashable so the
/// stack can identify it; otherwise just a (server, path) pair.
/// `path == nil` means "use realpath('.')" — the entry from a server card.
struct FileBrowserPath: Hashable {
    let server: Server
    let path: String?
}

private struct SaveDocument: Identifiable {
    let id = UUID()
    let name: String
    let data: Data
}

private struct HostKeyAlert: Identifiable {
    let id = UUID()
    let prompt: HostKeyPrompt
    let decide: (Bool) -> Void
}

// MARK: - Model

@MainActor
final class FileBrowserModel: ObservableObject {
    enum State {
        case loading
        case ready(path: String, entries: [SFTPClient.File])
        case failed(message: String)
    }

    @Published var state: State = .loading

    private var client: SFTPClient?

    func start(server: Server, path: String?, hostKeyPrompt: @escaping HostKeyPromptHandler) {
        guard client == nil else { return }
        let client = SFTPClient()
        self.client = client
        state = .loading

        let bridgedPrompt: HostKeyPromptHandler = { prompt, decide in
            DispatchQueue.main.async { hostKeyPrompt(prompt, decide) }
        }

        client.connect(to: server, hostKeyPrompt: bridgedPrompt).flatMap {
            // Resolve the target path. nil => realpath(".").
            if let path { return client.eventLoop.makeSucceededFuture(path) }
            return client.realpath(".")
        }.flatMap { resolvedPath -> EventLoopFuture<(String, [SFTPClient.File])> in
            client.listDirectory(resolvedPath).map { (resolvedPath, $0) }
        }.whenComplete { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .success(let (resolvedPath, entries)):
                    self.state = .ready(path: resolvedPath, entries: entries.sorted(by: Self.sortOrder))
                case .failure(let error):
                    self.state = .failed(message: FriendlyError.describe(error))
                }
            }
        }
    }

    func reload(server: Server, path: String?) {
        disconnect()
        start(server: server, path: path) { _, decide in decide(false) }
    }

    func disconnect() {
        client?.disconnect()
        client = nil
    }

    /// Closure-style download — keeps view code's call site flat. The
    /// caller is responsible for routing the bytes to the system save
    /// sheet or surfacing the error.
    func download(
        entry: SFTPClient.File,
        parentPath: String,
        completion: @escaping (Result<Data, Error>) -> Void
    ) {
        guard let client else {
            completion(.failure(SFTPClient.SFTPError.notConnected))
            return
        }
        let path = parentPath.hasSuffix("/") ? parentPath + entry.name : parentPath + "/" + entry.name
        client.readFile(path).whenComplete { result in
            DispatchQueue.main.async { completion(result) }
        }
    }

    func surfaceDownloadError(_ error: Error) {
        // Update the state to .failed so the user sees the message; they
        // can hit reload to come back. Could become a transient toast in
        // the future.
        state = .failed(message: FriendlyError.describe(error))
    }

    /// Directories first, then files; alphabetical within each group.
    private static func sortOrder(_ a: SFTPClient.File, _ b: SFTPClient.File) -> Bool {
        if a.isDirectory != b.isDirectory { return a.isDirectory }
        return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
    }
}

// MARK: - System "Save to Files" picker

/// Presents a `UIDocumentPickerViewController` in export mode so the user
/// can choose where in iCloud / On My iPhone to write the downloaded
/// bytes. We stage the data to a temporary file because the picker takes
/// file URLs, not raw `Data`.
private struct DocumentSaver: UIViewControllerRepresentable {
    let data: Data
    let suggestedName: String

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(suggestedName)
        try? data.write(to: tmp)
        let picker = UIDocumentPickerViewController(forExporting: [tmp], asCopy: false)
        return picker
    }

    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}
}

