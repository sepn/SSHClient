import SwiftUI

/// About / settings screen. Lives behind the info icon on the Servers
/// navigator. Static content for now (version, deps, license, links);
/// once we add real settings (font size, theme) the entry point flips
/// to a gear and they slot in here.
struct AboutView: View {
    var body: some View {
        List {
            Section {
                LabeledContent("Version", value: appVersion)
                LabeledContent("Build", value: appBuild)
            }

            Section("Source") {
                Link(destination: gitHubURL) {
                    HStack {
                        Image(systemName: "chevron.left.forwardslash.chevron.right")
                        Text("GitHub")
                        Spacer()
                        Image(systemName: "arrow.up.right.square")
                            .foregroundStyle(.secondary)
                    }
                }
                Link(destination: privacyURL) {
                    HStack {
                        Image(systemName: "lock.shield")
                        Text("Privacy policy")
                        Spacer()
                        Image(systemName: "arrow.up.right.square")
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("Open source") {
                Text("SSHClient is licensed under Apache-2.0. It uses the following third-party libraries:")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                ForEach(dependencies, id: \.name) { dep in
                    Link(destination: dep.url) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(dep.name).font(.body)
                                Spacer()
                                Image(systemName: "arrow.up.right.square")
                                    .foregroundStyle(.secondary)
                            }
                            Text(dep.license)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section {
                Text("This app collects nothing about you and contains no analytics, telemetry, or third-party SDKs. All data stays on device or goes directly to the SSH servers you configure.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    }

    private var appBuild: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
    }

    private struct Dependency {
        let name: String
        let license: String
        let url: URL
    }

    private let dependencies: [Dependency] = [
        Dependency(name: "xterm.js", license: "MIT",
                   url: URL(string: "https://github.com/xtermjs/xterm.js")!),
        Dependency(name: "swift-nio-ssh", license: "Apache 2.0",
                   url: URL(string: "https://github.com/apple/swift-nio-ssh")!),
        Dependency(name: "swift-nio", license: "Apache 2.0",
                   url: URL(string: "https://github.com/apple/swift-nio")!),
        Dependency(name: "swift-crypto", license: "Apache 2.0",
                   url: URL(string: "https://github.com/apple/swift-crypto")!),
    ]
}

// Source-of-truth for the project's external URLs. Update if the repo
// moves; AboutView and any future deep-links pull from here.
private let gitHubURL = URL(string: "https://github.com/sepn/SSHClient")!
private let privacyURL = URL(string: "https://github.com/sepn/SSHClient/blob/main/PRIVACY.md")!
