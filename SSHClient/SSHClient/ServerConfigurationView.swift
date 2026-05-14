import SwiftUI
import UIKit

struct ServerConfigurationView: View {
    @Environment(\.dismiss) private var dismiss
    var onSave: (Server) -> Void

    @State private var name = ""
    @State private var ipAddress = ""
    @State private var port = ""
    @State private var username = ""
    @State private var password = ""
    @State private var useSSHKey = false
    @State private var keyName = ""
    @State private var keyContents = ""
    @State private var showingFilePicker = false
    @State private var errorMessage: String?
    @State private var useTmux = false
    @State private var tmuxPath = ""

    private var canSave: Bool {
        !name.isEmpty && !ipAddress.isEmpty && !username.isEmpty &&
            (useSSHKey ? !keyContents.isEmpty : !password.isEmpty) &&
            (port.isEmpty || Int(port) != nil)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Server") {
                    TextField("Name", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Host", text: $ipAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("22", text: $port).keyboardType(.numberPad)
                    TextField("Username", text: $username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section("Authentication") {
                    Toggle("Use SSH Key", isOn: $useSSHKey)
                    if useSSHKey {
                        Button("Select Private Key File") { showingFilePicker = true }
                        Button("Paste from Clipboard") { pasteKeyFromClipboard() }
                        Text(keyName.isEmpty ? "No key selected" : "\(keyName) (\(keyContents.count) bytes)")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        SecureField("Password", text: $password)
                    }
                }

                Section {
                    Toggle("Use tmux integration", isOn: $useTmux)
                    if useTmux {
                        TextField("tmux path (optional)", text: $tmuxPath)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(.body, design: .monospaced))
                    }
                } footer: {
                    if useTmux {
                        Text("On connect, browse and attach to tmux sessions on this server. Leave the path blank to use whatever's on the remote PATH; set it (e.g. `/opt/homebrew/bin/tmux`) when sshd's non-interactive exec can't find tmux.")
                    } else {
                        Text("On connect, browse and attach to tmux sessions on this server (requires tmux installed remotely).")
                    }
                }

                if let errorMessage {
                    Section { Text(errorMessage).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Add Server")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save).disabled(!canSave)
                }
            }
            .sheet(isPresented: $showingFilePicker) {
                DocumentPicker(
                    onSelect: { name, contents in
                        keyName = name
                        keyContents = contents
                    },
                    onError: { err in
                        errorMessage = "Failed to read key: \(err.localizedDescription)"
                    }
                )
            }
        }
    }

    /// Pulls a private key out of the system clipboard. Validates loosely
    /// (BEGIN/END framing) so we don't quietly accept arbitrary text. Doesn't
    /// auto-clear the clipboard — user said they prefer to manage that
    /// themselves.
    private func pasteKeyFromClipboard() {
        guard let raw = UIPasteboard.general.string?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            errorMessage = "Clipboard is empty."
            return
        }
        guard raw.contains("-----BEGIN") && raw.contains("-----END") else {
            errorMessage = "Clipboard doesn't look like a private key (missing -----BEGIN…-----END framing)."
            return
        }
        keyContents = raw
        if keyName.isEmpty { keyName = "Pasted key" }
        errorMessage = nil
    }

    private func save() {
        let id = UUID()
        let auth: Server.AuthMethod
        if useSSHKey {
            KeychainStore.shared.set(keyContents, for: id.uuidString)
            auth = .sshKey(keyName: keyName)
        } else {
            KeychainStore.shared.set(password, for: id.uuidString)
            auth = .password
        }
        let trimmedTmuxPath = tmuxPath.trimmingCharacters(in: .whitespaces)
        let server = Server(
            id: id,
            name: name,
            ipAddress: ipAddress,
            port: Int(port) ?? 22,
            username: username,
            authMethod: auth,
            useTmux: useTmux,
            tmuxPath: useTmux && !trimmedTmuxPath.isEmpty ? trimmedTmuxPath : nil
        )
        onSave(server)
        dismiss()
    }
}
