import Foundation

/// Thread-safe in-memory store. Used by unit tests and as a fallback when the
/// SQLite file cannot be opened (the app still runs, transfers just are not
/// persisted).
public final class MemoryTransferStore: TransferStore, CredentialsStore, @unchecked Sendable {
    private var jobs: [UUID: TransferJob] = [:]
    private var credentials: StoredCredentials?
    private let lock = NSLock()

    public init() {}

    public func save(_ job: TransferJob) throws {
        lock.lock(); defer { lock.unlock() }
        jobs[job.id] = job
    }

    public func load(id: UUID) throws -> TransferJob? {
        lock.lock(); defer { lock.unlock() }
        return jobs[id]
    }

    public func allJobs() throws -> [TransferJob] {
        lock.lock(); defer { lock.unlock() }
        return jobs.values.sorted { $0.updatedAt > $1.updatedAt }
    }

    public func delete(id: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        jobs.removeValue(forKey: id)
    }

    public func deleteCompleted() throws {
        lock.lock(); defer { lock.unlock() }
        jobs = jobs.filter { !$0.value.state.isTerminal }
    }

    public func findResumable(kind: TransferKind, objectKey: String) throws -> TransferJob? {
        lock.lock(); defer { lock.unlock() }
        return jobs.values
            .filter { $0.kind == kind && $0.objectKey == objectKey && !$0.state.isTerminal }
            .sorted { $0.updatedAt > $1.updatedAt }
            .first
    }

    public func loadCredentials() throws -> StoredCredentials? {
        lock.lock(); defer { lock.unlock() }
        return credentials
    }

    public func saveCredentials(_ credentials: StoredCredentials) throws {
        lock.lock(); defer { lock.unlock() }
        self.credentials = credentials
    }

    public func clearCredentials() throws {
        lock.lock(); defer { lock.unlock() }
        credentials = nil
    }
}
