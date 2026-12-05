import Foundation

/// Persisted credentials + tunables. The App stores this in SQLite so secrets
/// never live in UserDefaults or the binary.
public struct StoredCredentials: Codable, Sendable, Equatable {
    public var config: R2Config
    public var settings: TransferSettings
    public var updatedAt: Date

    public init(
        config: R2Config,
        settings: TransferSettings = .default,
        updatedAt: Date = Date()
    ) {
        self.config = config
        self.settings = settings
        self.updatedAt = updatedAt
    }

    public var isConfigured: Bool {
        (try? config.validate()) != nil
    }
}

public protocol TransferStore: Sendable {
    func save(_ job: TransferJob) throws
    func load(id: UUID) throws -> TransferJob?
    func allJobs() throws -> [TransferJob]
    func delete(id: UUID) throws
    func deleteCompleted() throws
    func findResumable(kind: TransferKind, objectKey: String) throws -> TransferJob?
}

public protocol CredentialsStore: Sendable {
    func loadCredentials() throws -> StoredCredentials?
    func saveCredentials(_ credentials: StoredCredentials) throws
    func clearCredentials() throws
}

public enum StoreError: LocalizedError, Sendable, Equatable {
    case open(String)
    case query(String)
    case encode(String)

    public var errorDescription: String? {
        switch self {
        case .open(let detail): return "数据库打开失败：\(detail)"
        case .query(let detail): return "数据库操作失败：\(detail)"
        case .encode(let detail): return "数据编码失败：\(detail)"
        }
    }
}
