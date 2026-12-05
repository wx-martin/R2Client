import Foundation

/// Downloads an R2 object into a local file.
///
/// Uses HTTP Range requests so a transfer can be split across workers and can
/// resume after the app is killed: each chunk records how many bytes reached
/// disk, and a resume continues every chunk from its own offset. Bytes are
/// written straight into a sibling `.parting` file at the final offsets, then
/// the file is renamed on success — no concatenation pass, no double write.
public actor DownloadService {
    public struct Configuration: Sendable, Equatable {
        public var settings: TransferSettings
        public var retry: RetryPolicy

        public init(settings: TransferSettings = .default, retry: RetryPolicy = .default) {
            self.settings = settings.normalized
            self.retry = retry
        }
    }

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

    public static func partialURL(for destination: URL) -> URL {
        destination.deletingLastPathComponent()
            .appendingPathComponent(destination.lastPathComponent + ".parting")
    }

    // MARK: - Entry

    public func run(
        _ input: TransferJob,
        onProgress: @escaping @Sendable (TransferJob) -> Void
    ) async throws -> TransferJob {
        var job = input
        job.state = .running
        job.errorMessage = nil
        job.updatedAt = Date()
        current = job
        try? store.save(job)
        onProgress(job)

        // 1. Ask the server for authoritative size + ETag.
        let objectKey = input.objectKey
        let head = try await withRetry {
            try await self.client.headObject(key: objectKey)
        }
        guard head.size > 0 else {
            throw R2Error.malformedResponse("对象大小为 0 或不存在")
        }
        job.remoteSize = head.size
        job.totalBytes = head.size
        job.remoteETag = head.etag

        let destination = URL(fileURLWithPath: job.localPath)
        let partial = Self.partialURL(for: destination)
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        // 2. If the remote object changed, previous progress is meaningless.
        let etagChanged = input.remoteETag != nil
            && input.remoteETag != head.etag
            && input.chunks.contains { $0.received > 0 }

        if etagChanged || !FileManager.default.fileExists(atPath: partial.path) {
            try Self.resetFile(at: partial, size: head.size)
            job.chunks = []
        }

        // 3. Build the chunk layout, preserving partial progress when valid.
        let chunks = Planner.downloadChunks(
            totalBytes: head.size,
            chunkSize: configuration.settings.downloadChunkSize,
            existing: job.chunks
        )
        job.chunks = chunks
        job.transferredBytes = Planner.completedBytes(chunks: chunks)
        current = job
        try? store.save(job)
        onProgress(job)

        if !head.acceptsRanges || chunks.count == 1 {
            return try await runWholeObject(
                job: job,
                destination: destination,
                partial: partial,
                size: head.size,
                onProgress: onProgress
            )
        }

        // 4. Fetch the missing ranges with a bounded worker pool.
        let pending = job.chunks.filter { !$0.isComplete }
        if !pending.isEmpty {
            try await downloadPending(
                jobID: job.id,
                key: job.objectKey,
                pending: pending,
                partial: partial,
                onProgress: onProgress
            )
        }

        // 5. Verify and publish.
        guard let refreshed = self.current,
              refreshed.chunks.allSatisfy({ $0.isComplete }) else {
            let missing = self.current?.chunks.filter { !$0.isComplete }.count ?? -1
            throw R2Error.multipartIncomplete(
                expected: chunks.count,
                received: chunks.count - missing
            )
        }

        job = refreshed
        job.state = .completed
        job.transferredBytes = head.size
        job.errorMessage = nil
        job.updatedAt = Date()
        try? store.save(job)
        onProgress(job)

        try Self.publish(partial: partial, destination: destination)
        current = nil
        return job
    }

    // MARK: - Whole object (no range support / single chunk)

    private func runWholeObject(
        job input: TransferJob,
        destination: URL,
        partial: URL,
        size: Int64,
        onProgress: @escaping @Sendable (TransferJob) -> Void
    ) async throws -> TransferJob {
        var job = input
        let objectKey = input.objectKey
        let data = try await withRetry {
            try await self.client.getObject(key: objectKey)
        }
        guard data.count == Int(size) else {
            throw R2Error.checksumMismatch(expected: "\(size)", actual: "\(data.count)")
        }

        try Self.resetFile(at: partial, size: 0)
        try Self.write(data, to: partial, at: 0)

        job.chunks = [ChunkRecord(index: 0, offset: 0, length: size, received: size)]
        job.transferredBytes = size
        job.state = .completed
        job.errorMessage = nil
        job.updatedAt = Date()
        try? store.save(job)
        onProgress(job)

        try Self.publish(partial: partial, destination: destination)
        current = nil
        return job
    }

    // MARK: - Chunked

    private func downloadPending(
        jobID: UUID,
        key: String,
        pending: [ChunkRecord],
        partial: URL,
        onProgress: @escaping @Sendable (TransferJob) -> Void
    ) async throws {
        let limit = min(configuration.settings.concurrency, max(1, pending.count))
        var iterator = pending.makeIterator()

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<limit {
                guard let chunk = iterator.next() else { break }
                group.addTask {
                    try await self.performChunk(
                        jobID: jobID,
                        key: key,
                        chunk: chunk,
                        partial: partial,
                        onProgress: onProgress
                    )
                }
            }

            while let _ = try await group.next() {
                if Task.isCancelled { group.cancelAll(); break }
                if let chunk = iterator.next() {
                    group.addTask {
                        try await self.performChunk(
                            jobID: jobID,
                            key: key,
                            chunk: chunk,
                            partial: partial,
                            onProgress: onProgress
                        )
                    }
                }
            }
        }
    }

    private func performChunk(
        jobID: UUID,
        key: String,
        chunk: ChunkRecord,
        partial: URL,
        onProgress: @escaping @Sendable (TransferJob) -> Void
    ) async throws {
        guard chunk.remaining > 0 else { return }

        var attempt = 1
        while true {
            try Task.checkCancellation()

            let local = currentChunk(jobID: jobID, index: chunk.index) ?? chunk
            guard local.remaining > 0 else { return }

            do {
                let data = try await client.getObjectRange(
                    key: key,
                    offset: local.nextOffset,
                    length: local.remaining
                )
                guard !data.isEmpty else {
                    throw R2Error.io("分片 \(local.index) 返回空数据")
                }
                let accepted = min(Int64(data.count), local.remaining)
                try Self.write(Data(data.prefix(Int(accepted))), to: partial, at: local.nextOffset)
                updateChunk(jobID: jobID, index: local.index, receivedDelta: accepted, onProgress: onProgress)

                if accepted < local.remaining {
                    // Short read: keep going for the rest of this chunk.
                    continue
                }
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

    private func currentChunk(jobID: UUID, index: Int) -> ChunkRecord? {
        guard let job = current, job.id == jobID else { return nil }
        return job.chunks.first { $0.index == index }
    }

    private func updateChunk(
        jobID: UUID,
        index: Int,
        receivedDelta: Int64,
        onProgress: @Sendable (TransferJob) -> Void
    ) {
        guard var job = current, job.id == jobID,
              let position = job.chunks.firstIndex(where: { $0.index == index }) else { return }

        let clamped = min(receivedDelta, job.chunks[position].remaining)
        job.chunks[position].received += clamped
        job.transferredBytes = Planner.completedBytes(chunks: job.chunks)
        job.state = .running
        job.errorMessage = nil
        job.updatedAt = Date()
        try? store.save(job)
        current = job
        onProgress(job)
    }

    // MARK: - File helpers

    static func resetFile(at url: URL, size: Int64) throws {
        let manager = FileManager.default
        try? manager.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if manager.fileExists(atPath: url.path) {
            try manager.removeItem(at: url)
        }
        guard manager.createFile(atPath: url.path, contents: nil) else {
            throw R2Error.io("无法创建文件：\(url.path)")
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        if size > 0 {
            try handle.truncate(atOffset: UInt64(size))
        }
    }

    static func write(_ data: Data, to url: URL, at offset: Int64) throws {
        do {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(offset))
            try handle.write(contentsOf: data)
        } catch {
            throw R2Error.io("写入失败 offset=\(offset): \(error.localizedDescription)")
        }
    }

    static func publish(partial: URL, destination: URL) throws {
        let manager = FileManager.default
        if manager.fileExists(atPath: destination.path) {
            try? manager.removeItem(at: destination)
        }
        do {
            try manager.moveItem(at: partial, to: destination)
        } catch {
            throw R2Error.io("保存文件失败：\(error.localizedDescription)")
        }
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
