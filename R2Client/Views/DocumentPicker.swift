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
    let onFailure: (String) -> Void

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
        Coordinator(onPick: onPick, onCancel: onCancel, onFailure: onFailure)
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onPick: ([URL]) -> Void
        private let onCancel: () -> Void
        private let onFailure: (String) -> Void

        init(
            onPick: @escaping ([URL]) -> Void,
            onCancel: @escaping () -> Void,
            onFailure: @escaping (String) -> Void
        ) {
            self.onPick = onPick
            self.onCancel = onCancel
            self.onFailure = onFailure
        }

        func documentPicker(
            _ controller: UIDocumentPickerViewController,
            didPickDocumentsAt urls: [URL]
        ) {
            guard !urls.isEmpty else {
                onCancel()
                return
            }

            // Copy while the picker is still on screen. Even in `asCopy` mode a
            // provider may still gate the URL behind a security scope, and the
            // file can be reaped once the picker dismisses.
            var copied: [URL] = []
            copied.reserveCapacity(urls.count)
            var failures: [String] = []

            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }

                // `asCopy` already materialises the file inside our own
                // container, where it stays readable after the picker closes.
                // Copying it a second time would duplicate a multi-gigabyte
                // file and halve the free space, so reuse it directly.
                if url.path.hasPrefix(NSHomeDirectory()) {
                    copied.append(url)
                    continue
                }

                let name = url.lastPathComponent.isEmpty
                    ? "file-\(UUID().uuidString.prefix(8))"
                    : url.lastPathComponent
                let directory = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString, isDirectory: true)
                let destination = directory.appendingPathComponent(name)

                do {
                    try FileManager.default.createDirectory(
                        at: directory,
                        withIntermediateDirectories: true
                    )
                    try FileManager.default.copyItem(at: url, to: destination)
                    copied.append(destination)
                } catch {
                    failures.append("\(name)：\(error.localizedDescription)")
                }
            }

            if copied.isEmpty {
                onFailure(
                    failures.isEmpty
                        ? "没有读取到可上传的文件"
                        : "无法读取所选文件\n" + failures.joined(separator: "\n")
                )
                return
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
