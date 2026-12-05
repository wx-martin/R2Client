import XCTest
@testable import R2Core

final class TransferEngineTests: XCTestCase {
    private let mb: Int64 = 1024 * 1024

    private func makeClient(_ mock: MockR2Server) -> R2Client {
        R2Client(
            config: R2Config(
                accountID: "testaccount",
                bucket: "test-bucket",
                region: "auto",
                accessKeyID: "AKIAIOSFODNN7EXAMPLE",
                secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
            ),
            transport: mock
        )
    }

    private func makeSettings() -> TransferSettings {
        TransferSettings(
            partSize: 5 * mb,
            downloadChunkSize: 5 * mb,
            concurrency: 2,
            multipartThreshold: 1 * mb
        )
    }

    private func makeFile(_ byte: UInt8, size: Int64) throws -> (URL, Data) {
        let data = Data(repeating: byte, count: Int(size))
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("engine-\(UUID().uuidString).bin")
        try data.write(to: url)
        return (url, data)
    }

    private func waitUntil(
        timeout: TimeInterval = 10,
        _ condition: @escaping () async throws -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try await condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("condition not met within \(timeout)s")
        throw R2Error.unknown("timeout")
    }

    func testEnqueueUploadCompletes() async throws {
        let mock = MockR2Server()
        let store = MemoryTransferStore()
        let engine = TransferEngine(client: makeClient(mock), store: store, settings: makeSettings())

        let (url, data) = try makeFile(0x33, size: 6 * mb)
        defer { try? FileManager.default.removeItem(at: url) }

        let job = try await engine.enqueueUpload(
            fileURL: url,
            objectKey: "engine/upload.bin",
            contentType: "application/octet-stream"
        )

        try await waitUntil {
            let jobs = try await engine.allJobs()
            return jobs.first(where: { $0.id == job.id })?.state == .completed
        }

        XCTAssertEqual(mock.storedData(for: "engine/upload.bin"), data)
        let stored = try XCTUnwrap(try store.load(id: job.id))
        XCTAssertEqual(stored.state, .completed)
    }

    func testEnqueueDownloadCompletes() async throws {
        let mock = MockR2Server()
        let payload = Data(repeating: 0x77, count: Int(6 * mb))
        mock.seedObject(key: "engine/download.bin", data: payload)

        let store = MemoryTransferStore()
        let engine = TransferEngine(client: makeClient(mock), store: store, settings: makeSettings())

        let target = FileManager.default.temporaryDirectory
            .appendingPathComponent("engine-dl-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: target) }

        let job = try await engine.enqueueDownload(
            objectKey: "engine/download.bin",
            destination: target
        )

        try await waitUntil {
            let jobs = try await engine.allJobs()
            return jobs.first(where: { $0.id == job.id })?.state == .completed
        }

        XCTAssertEqual(try Data(contentsOf: target), payload)
    }

    func testRestoreAfterLaunchPausesInterruptedJobs() async throws {
        let mock = MockR2Server()
        let store = MemoryTransferStore()
        let engine = TransferEngine(client: makeClient(mock), store: store, settings: makeSettings())

        var job = TransferJob(
            kind: .upload,
            bucket: "test-bucket",
            objectKey: "interrupted.bin",
            localPath: "/tmp/interrupted.bin",
            state: .running
        )
        job.uploadID = "upload-x"
        try store.save(job)

        let restored = try await engine.restoreAfterLaunch()
        XCTAssertEqual(restored.count, 1)
        XCTAssertEqual(restored[0].state, .paused)
    }

    func testRestoreIgnoresCompletedJobs() async throws {
        let mock = MockR2Server()
        let store = MemoryTransferStore()
        let engine = TransferEngine(client: makeClient(mock), store: store)

        var job = TransferJob(
            kind: .upload,
            bucket: "test-bucket",
            objectKey: "done.bin",
            localPath: "/tmp/done.bin",
            state: .completed
        )
        job.totalBytes = 100
        try store.save(job)

        let restored = try await engine.restoreAfterLaunch()
        XCTAssertTrue(restored.isEmpty)
    }

    func testCancelMarksJobCancelled() async throws {
        let mock = MockR2Server()
        let store = MemoryTransferStore()
        let engine = TransferEngine(client: makeClient(mock), store: store, settings: makeSettings())

        // Persisted running job, no live task attached: cancel must still flip
        // the record and stay deterministic.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cancel-\(UUID().uuidString).bin")
        try Data(repeating: 0x55, count: 1024).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        var job = TransferJob(
            kind: .upload,
            bucket: "test-bucket",
            objectKey: "cancel.bin",
            localPath: url.path,
            state: .running
        )
        job.uploadID = "upload-cancel"
        try store.save(job)

        await engine.cancel(job.id)

        let stored = try store.load(id: job.id)
        XCTAssertEqual(stored?.state, .cancelled)
    }

    func testCancelDoesNotOverwriteCompletedJob() async throws {
        let mock = MockR2Server()
        let store = MemoryTransferStore()
        let engine = TransferEngine(client: makeClient(mock), store: store, settings: makeSettings())

        var job = TransferJob(
            kind: .upload,
            bucket: "test-bucket",
            objectKey: "done-cancel.bin",
            localPath: "/tmp/done-cancel.bin",
            state: .completed
        )
        job.totalBytes = 10
        job.transferredBytes = 10
        try store.save(job)

        await engine.cancel(job.id)

        let stored = try store.load(id: job.id)
        XCTAssertEqual(stored?.state, .completed)
    }

    func testDuplicateEnqueueReusesResumableJob() async throws {
        let mock = MockR2Server()
        let store = MemoryTransferStore()
        let engine = TransferEngine(client: makeClient(mock), store: store, settings: makeSettings())

        let (url, _) = try makeFile(0x66, size: 6 * mb)
        defer { try? FileManager.default.removeItem(at: url) }

        // Simulate a job that was interrupted in a previous session.
        var existing = TransferJob(
            kind: .upload,
            bucket: "test-bucket",
            objectKey: "dup.bin",
            localPath: url.path,
            state: .paused
        )
        existing.uploadID = "upload-from-last-run"
        try store.save(existing)

        let enqueued = try await engine.enqueueUpload(
            fileURL: url,
            objectKey: "dup.bin",
            contentType: "application/octet-stream"
        )
        XCTAssertEqual(enqueued.id, existing.id, "same key + same file must resume, not duplicate")

        // Let the (re)started transfer settle so the test leaves no task behind.
        try await waitUntil {
            let stored = try store.load(id: existing.id)
            return stored?.state.isTerminal == true
        }
    }
}
