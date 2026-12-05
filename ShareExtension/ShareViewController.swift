import UIKit
import UniformTypeIdentifiers

/// Share Extension: copies incoming files into the App Group inbox, then exits.
/// The main app drains the inbox on next launch (`AppModel.drainShareInbox`).
///
/// Not compiled by default — enabling it requires the App Group entitlement,
/// which needs a paid signing certificate. See project.yml for the exact block.
final class ShareViewController: UIViewController {
    private let appGroupID = "group.com.example.r2client"

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        collect()
    }

    private func collect() {
        let providers = (extensionContext?.inputItems as? [NSExtensionItem])?
            .flatMap { $0.attachments ?? [] } ?? []

        guard !providers.isEmpty,
              let container = FileManager.default.containerURL(
                  forSecurityApplicationGroupIdentifier: appGroupID
              ) else {
            finish()
            return
        }

        let inbox = container.appendingPathComponent("Inbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)

        let group = DispatchGroup()
        for provider in providers {
            group.enter()
            load(provider: provider, into: inbox) { group.leave() }
        }
        group.notify(queue: .main) { [weak self] in
            self?.finish()
        }
    }

    private func load(provider: NSItemProvider, into inbox: URL, completion: @escaping () -> Void) {
        let identifier = provider.registeredTypeIdentifiers.first ?? UTType.data.identifier
        provider.loadFileRepresentation(forTypeIdentifier: identifier) { url, _ in
            defer { completion() }
            guard let url else { return }
            let destination = inbox.appendingPathComponent(
                UUID().uuidString + "-" + url.lastPathComponent
            )
            try? FileManager.default.copyItem(at: url, to: destination)
        }
    }

    private func finish() {
        extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
    }
}
