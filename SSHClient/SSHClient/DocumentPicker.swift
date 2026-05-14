import SwiftUI
import UniformTypeIdentifiers

struct DocumentPicker: UIViewControllerRepresentable {
    /// Called with (filename, contents) once the user has picked a file.
    /// The picker reads the file inside its security-scoped lifetime, so the
    /// caller never has to deal with stale URLs.
    var onSelect: (String, String) -> Void
    var onError: ((Error) -> Void)? = nil

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let types: [UTType] = [.text, .data, .item]
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: DocumentPicker
        init(_ parent: DocumentPicker) { self.parent = parent }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else { return }
            let needsScope = url.startAccessingSecurityScopedResource()
            defer { if needsScope { url.stopAccessingSecurityScopedResource() } }
            do {
                let contents = try String(contentsOf: url, encoding: .utf8)
                parent.onSelect(url.lastPathComponent, contents)
            } catch {
                parent.onError?(error)
            }
        }
    }
}
