import Foundation

/// Version metadata read from the bundle, surfaced in Settings so a sideloaded
/// build can be identified without opening Xcode.
enum AppInfo {
    static var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    }

    static var build: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
    }

    static var display: String {
        "\(version) (\(build))"
    }
}
