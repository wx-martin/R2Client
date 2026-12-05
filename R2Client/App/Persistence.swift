import Foundation
import R2Core

/// Single combined store used by the app. Keeps the UI layer from juggling two
/// protocols while still allowing an in-memory fallback.
protocol DataStore: TransferStore, CredentialsStore {}

#if canImport(SQLite3)
extension SQLiteStore: DataStore {}
#endif
extension MemoryTransferStore: DataStore {}

enum Persistence {
    /// Falls back to an in-memory store if the database cannot be opened, so a
    /// corrupt file degrades the app instead of crashing it.
    static func makeStore() -> any DataStore {
        #if canImport(SQLite3)
        do {
            let url = try databaseURL()
            return try SQLiteStore(path: url.path)
        } catch {
            return MemoryTransferStore()
        }
        #else
        return MemoryTransferStore()
        #endif
    }

    static func databaseURL() throws -> URL {
        let manager = FileManager.default
        let base = try manager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let directory = base.appendingPathComponent("R2Client", isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("r2client.sqlite")
    }

    static func downloadsDirectory() -> URL {
        let manager = FileManager.default
        let base = (try? manager.url(
            for: .documentDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? manager.temporaryDirectory
        let directory = base.appendingPathComponent("Downloads", isDirectory: true)
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Shared container used by the optional Share Extension. nil when the App
    /// Group entitlement is absent (free-signing builds), which callers treat
    /// as "feature off".
    static let appGroupID = "group.com.example.r2client"

    static func shareInboxDirectory() -> URL? {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID
        ) else { return nil }
        let inbox = container.appendingPathComponent("Inbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        return inbox
    }

    /// Stable, collision-free object key for a file arriving from outside.
    ///
    /// The filename is the last path component so the transfer list shows the
    /// original name; uniqueness comes from a per-file directory.
    static func uploadKey(for name: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        let day = formatter.string(from: Date())
        let safeName = (name as NSString).lastPathComponent
        let fallback = safeName.isEmpty ? "file-\(UUID().uuidString.prefix(8))" : safeName
        return "uploads/\(day)/\(UUID().uuidString)/\(fallback)"
    }
}
