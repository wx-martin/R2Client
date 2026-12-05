import Foundation

/// Uploads a local file to R2.
///
/// Two paths:
/// - small files: one signed PUT
/// - large files: S3 multipart with a bounded worker pool, resumable at part
///   granularity. Resume state lives in SQLite; on restart we reconcile with
///   the server via ListParts so a stale local record can never complete an
///   upload with parts that no longer exist.
public actor UploadService {
    public struct Configuration: Sendable, Equatable {
        public var settings: TransferSettings
        public var retry: RetryPolicy

        public init(settings: TransferSettings = .default, retry: RetryPolicy = .default) {
            self.settings = settings.normalized
            self.retry = retry
        }
    }

    /// Hard ceiling for the single-PUT path. Above this we always use multipart
    /// so a whole file never sits in memory.
    private static let singlePutLimit: Int64 = 64 * 1024 * 1024

    private let client: R2Client
    private let store: TransferStore
    private var configuration: Configuration
    private var current: TransferJob?

    public init(
        client: R2Client,
        store: TransferStore,
        configuration: Configuration = Configuration()
    ) {
        self.client = client
        self.store = store
        self.configuration = configuration
    }

    public func update(configuration: Configuration) {
        self.configuration = configuration
    }

    public func isIdle() -> Bool { current == nil }

    // MARK: - Entry point

    public func run(
        _ input: TransferJob,
        onProgress: @escaping @Sendable (TransferJob) -> Void
    ) async throws -> TransferJob {
        var job = input
        job.state = .running
        job.errorMessage = nil
        job.updatedAt = Date()

        let fileURL = URL(fileURLWithPath: job.localPath)
        guard FileManager.default.fileExists(atPath: job.localPath) else {
            throw R2Error.fileMissing(job.localPath)
        }
        let size = SHA256.fileSize(fileURL)
        guard size > 0 else {
            throw R2Error.io("文件为空：\(job.localPath)")
        }

        job.totalBytes = size
        job.remoteSize = size
        if job.displayName.isEmpty {
            job.displayName = job.objectKey
        }
        current = job
        try? store.save(job)
        onProgress(job)

        let threshold = min(configuration.settings.multipartThreshold, Self.singlePutLimit)
        if !Planner.shouldUseMultipart(totalBytes: size, threshold: threshold) {
            return try await runSinglePut(job: job, fileURL: fileURL, size: size, onProgress: onProgress)
        }
        return try await runMultipart(job: job, fileURL: fileURL, size: size, onProgress: onProgress)
    }

    // MARK: - Single PUT

    private func runSinglePut(
        job: TransferJob,
        fileURL: URL,
        size: Int64,
        onProgress: @escaping @Sendable (TransferJob) -> Void
    ) async throws -> TransferJob {
        var job = job
        let data = try Self.readSlice(fileURL, offset: 0, length: size)

        var attempt = 1
        while true {
            try Task.checkCancellation()
            do {
                let etag = try await client.putObject(
                    key: job.objectKey,
                    data: data,
                    contentType: job.contentType
                )
                job.state = .completed
                job.transferredBytes = size
                job.remoteETag = etag.isEmpty ? nil : etag
                job.errorMessage = nil
                job.updatedAt = Date()
                current = job
                try? store.save(job)
                onProgress(job)
                current = nil
                return job
            } catch {
                let normalized = Self.normalize(error)
                guard configuration.retry.shouldRetry(attempt: attempt, error: normalized) else {
                    throw normalized
                }
                try await Self.sleep(attempt: attempt, policy: configuration.retry)
                attempt += 1
            }
        }
    }

    // MARK: - Multipart

    private func runMultipart(
        job input: TransferJob,
        fileURL: URL,
        size: Int64,
        onProgress: @escaping @Sendable (TransferJob) -> Void
    ) async throws -> TransferJob {
        var job = input
        let preferred = configuration.settings.partSize
        let plan = Planner.plan(totalBytes: size, preferredPartSize: preferred)
        job.partSize = plan.partSize

        // Immutable captures: @Sendable closures below must not capture `job`.
        let objectKey = job.objectKey
        let contentType = job.contentType

        // 1. Establish or reuse the upload ID.
        if let uploadID = job.uploadID, !uploadID.isEmpty {
            do {
                let remote = try await withRetry {
                    try await self.client.listParts(key: objectKey, uploadID: uploadID)
                }
                let remoteByNumber = Dictionary(remote.map { ($0.partNumber, $0) }, uniquingKeysWith: { first, _ in first })
                let merged = job.parts.compactMap { local -> PartRecord? in
                    guard let match = remoteByNumber[local.partNumber],
                          match.size == local.size,
                          match.size == expectedSize(for: local.partNumber, plan: plan) else { return nil }
                    return match
                }
                job.parts = merged.sorted { $0.partNumber < $1.partNumber }
            } catch {
                // The upload session expired or was aborted server-side.
                job.uploadID = nil
                job.parts = []
            }
        }

        if job.uploadID == nil || job.uploadID?.isEmpty == true {
            let uploadID = try await withRetry {
                try await self.client.createMultipartUpload(
                    key: objectKey,
                    contentType: contentType
                )
            }
            job.uploadID = uploadID
            job.parts = []
            job.transferredBytes = 0
            job.updatedAt = Date()
            current = job
            try? store.save(job)
            onProgress(job)
        }

        guard let uploadID = job.uploadID else {
            throw R2Error.malformedResponse("缺少 UploadId")
        }

        // 2. Recompute progress from what is genuinely persisted.
        job.transferredBytes = job.parts.reduce(Int64(0)) { $0 + $1.size }
        current = job
        try? store.save(job)
        onProgress(job)

        let completedNumbers = Set(job.parts.map(\.partNumber))
        // Internal indices are 0-based; S3 part numbers are 1-based.
        let pending = plan.parts.filter { !completedNumbers.contains($0.index + 1) }

        // 3. Upload the rest with a bounded worker pool.
        if !pending.isEmpty {
            try await uploadPending(
                jobID: job.id,
                key: job.objectKey,
                uploadID: uploadID,
                pending: pending,
                fileURL: fileURL,
                plan: plan,
                onProgress: onProgress
            )
        }

        // 4. Verify and complete.
        guard let refreshed = self.current,
              refreshed.parts.count == plan.parts.count,
              Set(refreshed.parts.map(\.partNumber)) == Set(plan.parts.map { $0.index + 1 }) else {
            let received = self.current?.parts.count ?? 0
            throw R2Error.multipartIncomplete(expected: plan.parts.count, received: received)
        }

        let orderedParts = refreshed.parts.sorted { $0.partNumber < $1.partNumber }
        _ = try await withRetry {
            try await self.client.completeMultipartUpload(
                key: objectKey,
                uploadID: uploadID,
                parts: orderedParts
            )
        }

        // The worker pool records parts on `current`, not on this local copy,
        // so the returned job must be rebuilt from the actor state.
        var completed = refreshed
        completed.state = .completed
        completed.transferredBytes = size
        completed.errorMessage = nil
        completed.updatedAt = Date()
        try? store.save(completed)
        onProgress(completed)
        current = nil
        return completed
    }

    private func uploadPending(
        jobID: UUID,
        key: String,
        uploadID: String,
        pending: [PartSlice],
        fileURL: URL,
        plan: TransferPlan,
        onProgress: @escaping @Sendable (TransferJob) -> Void
    ) async throws {
        let limit = min(configuration.settings.concurrency, max(1, pending.count))
        var iterator = pending.makeIterator()

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<limit {
                guard let slice = iterator.next() else { break }
                group.addTask {
                    try await self.performPart(
                        jobID: jobID,
                        key: key,
                        uploadID: uploadID,
                        slice: slice,
                        fileURL: fileURL,
                        plan: plan,
                        onProgress: onProgress
                    )
                }
            }

            while let _ = try await group.next() {
                if Task.isCancelled { group.cancelAll(); break }
                if let slice = iterator.next() {
                    group.addTask {
                        try await self.performPart(
                            jobID: jobID,
                            key: key,
                            uploadID: uploadID,
                            slice: slice,
                            fileURL: fileURL,
                            plan: plan,
                            onProgress: onProgress
                        )
                    }
                }
            }
        }
    }

    private func performPart(
        jobID: UUID,
        key: String,
        uploadID: String,
        slice: PartSlice,
        fileURL: URL,
        plan: TransferPlan,
        onProgress: @escaping @Sendable (TransferJob) -> Void
    ) async throws {
        let data = try Self.readSlice(fileURL, offset: slice.offset, length: slice.length)

        var attempt = 1
        while true {
            try Task.checkCancellation()
            do {
                let partNumber = slice.index + 1
                let etag = try await client.uploadPart(
                    key: key,
                    uploadID: uploadID,
                    partNumber: partNumber,
                    data: data
                )
                let record = PartRecord(partNumber: partNumber, etag: etag, size: slice.length)
                recordPart(record, jobID: jobID, onProgress: onProgress)
                return
            } catch {
                let normalized = Self.normalize(error)
                guard configuration.retry.shouldRetry(attempt: attempt, error: normalized) else {
                    throw normalized
                }
                try await Self.sleep(attempt: attempt, policy: configuration.retry)
                attempt += 1
            }
        }
    }

    private func recordPart(
        _ part: PartRecord,
        jobID: UUID,
        onProgress: @Sendable (TransferJob) -> Void
    ) {
        guard var job = current, job.id == jobID else { return }
        job.parts.removeAll { $0.partNumber == part.partNumber }
        job.parts.append(part)
        job.parts.sort { $0.partNumber < $1.partNumber }
        job.transferredBytes = job.parts.reduce(Int64(0)) { $0 + $1.size }
        job.state = .running
        job.errorMessage = nil
        job.updatedAt = Date()
        // Persistence failure must not abort a healthy transfer; it only costs
        // resume granularity on the next launch.
        try? store.save(job)
        current = job
        onProgress(job)
    }

    // MARK: - Helpers

    private func expectedSize(for partNumber: Int, plan: TransferPlan) -> Int64 {
        plan.parts.first { $0.index + 1 == partNumber }?.length ?? -1
    }

    private func withRetry<T>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        var attempt = 1
        while true {
            try Task.checkCancellation()
            do {
                return try await operation()
            } catch {
                let normalized = Self.normalize(error)
                guard configuration.retry.shouldRetry(attempt: attempt, error: normalized) else {
                    throw normalized
                }
                try await Self.sleep(attempt: attempt, policy: configuration.retry)
                attempt += 1
            }
        }
    }

    private static func sleep(attempt: Int, policy: RetryPolicy) async throws {
        let delay = policy.delay(forAttempt: attempt + 1, random: Double.random(in: 0...1))
        guard delay > 0 else { return }
        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
    }

    static func readSlice(_ url: URL, offset: Int64, length: Int64) throws -> Data {
        guard length > 0 else { return Data() }
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw R2Error.fileMissing(url.path)
        }
        defer { try? handle.close() }

        do {
            try handle.seek(toOffset: UInt64(offset))
            guard let data = try handle.read(upToCount: Int(length)),
                  data.count == Int(length) else {
                throw R2Error.io("读取片段失败 offset=\(offset) length=\(length)")
            }
            return data
        } catch let error as R2Error {
            throw error
        } catch {
            throw R2Error.io(error.localizedDescription)
        }
    }

    static func normalize(_ error: Error) -> R2Error {
        if let r2 = error as? R2Error { return r2 }
        if error is CancellationError { return .cancelled }
        if let urlError = error as? URLError {
            if urlError.code == .cancelled { return .cancelled }
            return .unknown(urlError.localizedDescription)
        }
        return .unknown(error.localizedDescription)
    }
}
