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
    let onPick: ([URL]) -> Void
    let onCancel: () -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: contentTypes,
            asCopy: true
        )
        picker.allowsMultipleSelection = true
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
        private let onPick: ([URL]) -> Void
        private let onCancel: () -> Void

        init(onPick: @escaping ([URL]) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(
            _ controller: UIDocumentPickerViewController,
            didPickDocumentsAt urls: [URL]
        ) {
            guard !urls.isEmpty else {
                onCancel()
                return
            }

            // Copy while the picker is still on screen: an `asCopy` URL lives
            // in the system's temporary area and can be reaped once the picker
            // dismisses. Each file gets its own directory so the original
            // filename survives as the last path component.
            var copied: [URL] = []
            copied.reserveCapacity(urls.count)
            for url in urls {
                let directory = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString, isDirectory: true)
                do {
                    try FileManager.default.createDirectory(
                        at: directory,
                        withIntermediateDirectories: true
                    )
                    let destination = directory.appendingPathComponent(url.lastPathComponent)
                    try FileManager.default.copyItem(at: url, to: destination)
                    copied.append(destination)
                } catch {
                    copied.append(url)
                }
            }
            onPick(copied)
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
