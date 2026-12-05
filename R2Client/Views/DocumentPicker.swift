import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Document picker in explicit copy mode.
///
/// SwiftUI's `fileImporter` opens documents in place: the returned URL is only
/// reachable through a security-scoped bookmark that the system grants to apps
/// with the matching capabilities. A self-signed build without iCloud or
/// ubiquity entitlements gets no such grant, so the picker greys out files in
/// most providers — the picker opens but nothing is selectable.
///
/// `asCopy: true` asks the system to copy the file into our container first,
/// which needs no entitlement and yields a plain readable URL.
struct DocumentPicker: UIViewControllerRepresentable {
    let contentTypes: [UTType]
    let onPick: (URL) -> Void
    let onCancel: () -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: contentTypes,
            asCopy: true
        )
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {
        // No state to push down.
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onPick: (URL) -> Void
        private let onCancel: () -> Void

        init(onPick: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(
            _ controller: UIDocumentPickerViewController,
            didPickDocumentsAt urls: [URL]
        ) {
            guard let url = urls.first else {
                onCancel()
                return
            }
            onPick(url)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}

extension UTType {
    /// Concrete types covering everything the app can upload. Listing them
    /// explicitly (instead of only the abstract `UTType.item`) keeps providers
    /// that match on concrete identifiers happy.
    static let uploadable: [UTType] = [
        .data,
        .image,
        .movie,
        .audio,
        .text,
        .pdf,
        .zip
    ]
}
