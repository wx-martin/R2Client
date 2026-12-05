import Foundation

#if canImport(SQLite3)
import SQLite3

/// SQLite-backed persistence for credentials and transfer resume state.
///
/// Design notes:
/// - WAL + `synchronous=NORMAL` gives durable-enough writes with far better
///   concurrency than the rollback journal.
/// - Every call is serialized by a single lock; the write rate is one row per
///   completed part, so contention is a non-issue and correctness is trivial.
/// - The database file is marked `completeUntilFirstUserAuthentication` so iOS
///   encrypts it at rest while still allowing background uploads.
public final class SQLiteStore: TransferStore, CredentialsStore, @unchecked Sendable {
    private var db: OpaquePointer?
    private let lock = NSLock()
    private let path: String

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public init(path: String) throws {
        self.path = path
        try open()
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    // MARK: - Schema

    private func open() throws {
        let directory = (path as NSString).deletingLastPathComponent
        if !directory.isEmpty {
            try? FileManager.default.createDirectory(
                atPath: directory,
                withIntermediateDirectories: true
            )
        }

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            if let handle { sqlite3_close(handle) }
            throw StoreError.open(message)
        }
        db = handle

        try execute("PRAGMA journal_mode=WAL;")
        try execute("PRAGMA synchronous=NORMAL;")
        try execute("PRAGMA foreign_keys=ON;")

        try execute("""
        CREATE TABLE IF NOT EXISTS transfers (
            id TEXT PRIMARY KEY NOT NULL,
            kind TEXT NOT NULL,
            object_key TEXT NOT NULL,
            state TEXT NOT NULL,
            updated_at REAL NOT NULL,
            payload BLOB NOT NULL
        );
        """)
        try execute("CREATE INDEX IF NOT EXISTS idx_transfers_state ON transfers(state);")
        try execute("CREATE INDEX IF NOT EXISTS idx_transfers_kind_key ON transfers(kind, object_key);")

        try execute("""
        CREATE TABLE IF NOT EXISTS credentials (
            id INTEGER PRIMARY KEY CHECK (id = 1),
            payload BLOB NOT NULL,
            updated_at REAL NOT NULL
        );
        """)

        // Encrypt at rest while remaining readable after first unlock (needed
        // for background transfers).
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: path
        )
    }

    // MARK: - Transfers

    public func save(_ job: TransferJob) throws {
        let encoder = JSONEncoder()
        guard let payload = try? encoder.encode(job) else {
            throw StoreError.encode("TransferJob 编码失败")
        }

        lock.lock(); defer { lock.unlock() }
        let sql = """
        INSERT INTO transfers (id, kind, object_key, state, updated_at, payload)
        VALUES (?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            kind = excluded.kind,
            object_key = excluded.object_key,
            state = excluded.state,
            updated_at = excluded.updated_at,
            payload = excluded.payload;
        """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw StoreError.query(errorMessage())
        }
        bindText(statement, 1, job.id.uuidString)
        bindText(statement, 2, job.kind.rawValue)
        bindText(statement, 3, job.objectKey)
        bindText(statement, 4, job.state.rawValue)
        sqlite3_bind_double(statement, 5, job.updatedAt.timeIntervalSince1970)
        bindData(statement, 6, payload)

        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw StoreError.query(errorMessage())
        }
    }

    public func load(id: UUID) throws -> TransferJob? {
        lock.lock(); defer { lock.unlock() }
        let sql = "SELECT payload FROM transfers WHERE id = ? LIMIT 1;"
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw StoreError.query(errorMessage())
        }
        bindText(statement, 1, id.uuidString)
        guard sqlite3_step(statement) == SQLITE_ROW,
              let payload = columnData(statement, 0) else { return nil }
        return try? JSONDecoder().decode(TransferJob.self, from: payload)
    }

    public func allJobs() throws -> [TransferJob] {
        lock.lock(); defer { lock.unlock() }
        let sql = "SELECT payload FROM transfers ORDER BY updated_at DESC;"
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw StoreError.query(errorMessage())
        }
        var result: [TransferJob] = []
        let decoder = JSONDecoder()
        while sqlite3_step(statement) == SQLITE_ROW {
            if let payload = columnData(statement, 0),
               let job = try? decoder.decode(TransferJob.self, from: payload) {
                result.append(job)
            }
        }
        return result
    }

    public func delete(id: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        let sql = "DELETE FROM transfers WHERE id = ?;"
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw StoreError.query(errorMessage())
        }
        bindText(statement, 1, id.uuidString)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw StoreError.query(errorMessage())
        }
    }

    public func deleteCompleted() throws {
        lock.lock(); defer { lock.unlock() }
        let sql = "DELETE FROM transfers WHERE state IN ('completed', 'cancelled');"
        try executeLocked(sql)
    }

    public func findResumable(kind: TransferKind, objectKey: String) throws -> TransferJob? {
        lock.lock(); defer { lock.unlock() }
        let sql = """
        SELECT payload FROM transfers
        WHERE kind = ? AND object_key = ? AND state NOT IN ('completed', 'cancelled')
        ORDER BY updated_at DESC LIMIT 1;
        """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw StoreError.query(errorMessage())
        }
        bindText(statement, 1, kind.rawValue)
        bindText(statement, 2, objectKey)
        guard sqlite3_step(statement) == SQLITE_ROW,
              let payload = columnData(statement, 0) else { return nil }
        return try? JSONDecoder().decode(TransferJob.self, from: payload)
    }

    // MARK: - Credentials

    public func loadCredentials() throws -> StoredCredentials? {
        lock.lock(); defer { lock.unlock() }
        let sql = "SELECT payload FROM credentials WHERE id = 1 LIMIT 1;"
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw StoreError.query(errorMessage())
        }
        guard sqlite3_step(statement) == SQLITE_ROW,
              let payload = columnData(statement, 0) else { return nil }
        return try? JSONDecoder().decode(StoredCredentials.self, from: payload)
    }

    public func saveCredentials(_ credentials: StoredCredentials) throws {
        let encoder = JSONEncoder()
        guard let payload = try? encoder.encode(credentials) else {
            throw StoreError.encode("凭据编码失败")
        }
        lock.lock(); defer { lock.unlock() }
        let sql = """
        INSERT INTO credentials (id, payload, updated_at) VALUES (1, ?, ?)
        ON CONFLICT(id) DO UPDATE SET payload = excluded.payload, updated_at = excluded.updated_at;
        """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw StoreError.query(errorMessage())
        }
        bindData(statement, 1, payload)
        sqlite3_bind_double(statement, 2, credentials.updatedAt.timeIntervalSince1970)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw StoreError.query(errorMessage())
        }
    }

    public func clearCredentials() throws {
        lock.lock(); defer { lock.unlock() }
        try executeLocked("DELETE FROM credentials;")
    }

    // MARK: - Helpers

    public func databaseSize() -> Int64 {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attributes[.size] as? NSNumber else { return 0 }
        return size.int64Value
    }

    private func execute(_ sql: String) throws {
        var errorPointer: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &errorPointer) == SQLITE_OK else {
            let message = errorPointer.map { String(cString: $0) } ?? errorMessage()
            sqlite3_free(errorPointer)
            throw StoreError.query(message)
        }
    }

    private func executeLocked(_ sql: String) throws {
        try execute(sql)
    }

    private func bindText(_ statement: OpaquePointer?, _ index: Int32, _ value: String) {
        _ = sqlite3_bind_text(statement, index, value, -1, SQLiteStore.transient)
    }

    private func bindData(_ statement: OpaquePointer?, _ index: Int32, _ value: Data) {
        value.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Void in
            guard let base = buffer.baseAddress else {
                sqlite3_bind_null(statement, index)
                return
            }
            _ = sqlite3_bind_blob(statement, index, base, Int32(value.count), SQLiteStore.transient)
        }
    }

    private func columnData(_ statement: OpaquePointer?, _ index: Int32) -> Data? {
        guard sqlite3_column_type(statement, index) == SQLITE_BLOB,
              let bytes = sqlite3_column_blob(statement, index) else { return nil }
        let count = Int(sqlite3_column_bytes(statement, index))
        return Data(bytes: bytes, count: count)
    }

    private func errorMessage() -> String {
        guard let db else { return "database closed" }
        return String(cString: sqlite3_errmsg(db))
    }
}
#endif
