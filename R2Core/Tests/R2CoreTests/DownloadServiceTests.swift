import XCTest
@testable import R2Core

final class DownloadServiceTests: XCTestCase {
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

    private func makePayload(_ segments: [(UInt8, Int64)]) -> Data {
        var data = Data()
        for segment in segments {
            data.append(Data(repeating: segment.0, count: Int(segment.1)))
        }
        return data
    }

    private func destination(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("r2-download-\(UUID().uuidString)-\(name)")
    }

    private func settings(chunkSize: Int64, concurrency: Int = 2) -> TransferSettings {
        TransferSettings(
            partSize: chunkSize,
            downloadChunkSize: chunkSize,
            concurrency: concurrency,
            multipartThreshold: 1 * 1024 * 1024
        )
    }

    func testChunkedDownloadWritesExactBytes() async throws {
        let mock = MockR2Server()
        let payload = makePayload([(0xA1, 5 * mb), (0xB2, 5 * mb), (0xC3, 2 * mb)])
        mock.seedObject(key: "dir/file.bin", data: payload)

        let store = MemoryTransferStore()
        let service = DownloadService(
            client: makeClient(mock),
            store: store,
            configuration: .init(settings: settings(chunkSize: 5 * mb))
        )

        let target = destination("chunked.bin")
        defer { try? FileManager.default.removeItem(at: target) }

        let job = TransferJob(
            kind: .download,
            bucket: "test-bucket",
            objectKey: "dir/file.bin",
            localPath: target.path
        )
        let recorder = ProgressRecorder()
        let result = try await service.run(job) { recorder.append($0.progress) }

        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(result.totalBytes, Int64(payload.count))
        XCTAssertEqual(try Data(contentsOf: target), payload)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: DownloadService.partialURL(for: target).path),
            "temporary file must be published away"
        )
        XCTAssertEqual(recorder.snapshot().last ?? -1, 1.0)
    }

    func testSingleChunkDownloadUsesWholeObjectPath() async throws {
        let mock = MockR2Server()
        let payload = makePayload([(0x5A, 2 * mb)])
        mock.seedObject(key: "small.bin", data: payload)

        let service = DownloadService(
            client: makeClient(mock),
            store: MemoryTransferStore(),
            configuration: .init(settings: settings(chunkSize: 8 * mb))
        )

        let target = destination("small.bin")
        defer { try? FileManager.default.removeItem(at: target) }

        let job = TransferJob(
            kind: .download,
            bucket: "test-bucket",
            objectKey: "small.bin",
            localPath: target.path
        )
        _ = try await service.run(job) { _ in }

        XCTAssertEqual(try Data(contentsOf: target), payload)
        let rangeRequests = mock.requests(withMethod: "GET").filter { request in
            request.headers.contains { $0.key.lowercased() == "range" }
        }
        XCTAssertTrue(rangeRequests.isEmpty)
    }

    func testResumeContinuesFromPartialChunks() async throws {
        let mock = MockR2Server()
        let payload = makePayload([(0x10, 4 * mb), (0x20, 4 * mb), (0x30, 4 * mb)])
        mock.seedObject(key: "resume.bin", data: payload)

        let store = MemoryTransferStore()
        let configuration = DownloadService.Configuration(
            settings: settings(chunkSize: 4 * mb, concurrency: 1),
            retry: RetryPolicy(maxAttempts: 1, baseDelay: 0, maxDelay: 0, multiplier: 1)
        )
        let service = DownloadService(client: makeClient(mock), store: store, configuration: configuration)

        let target = destination("resume.bin")
        defer { try? FileManager.default.removeItem(at: target) }

        var job = TransferJob(
            kind: .download,
            bucket: "test-bucket",
            objectKey: "resume.bin",
            localPath: target.path
        )

        // head + chunk 0 succeed, then chunk 1 fails.
        mock.injectFailures(count: 1, skipFirst: 2)
        do {
            _ = try await service.run(job) { _ in }
            XCTFail("expected failure")
        } catch {
            // expected
        }

        let loaded = try store.load(id: job.id)
        let partial = try XCTUnwrap(loaded)
        XCTAssertFalse(partial.chunks.isEmpty)
        XCTAssertGreaterThanOrEqual(partial.transferredBytes, 4 * mb)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: DownloadService.partialURL(for: target).path)
        )

        job = partial
        let result = try await service.run(job) { _ in }

        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(try Data(contentsOf: target), payload)
    }

    func testRemoteChangeDiscardsStaleProgress() async throws {
        let mock = MockR2Server()
        let service = DownloadService(
            client: makeClient(mock),
            store: MemoryTransferStore(),
            configuration: .init(settings: settings(chunkSize: 4 * mb, concurrency: 1))
        )

        let target = destination("changed.bin")
        defer { try? FileManager.default.removeItem(at: target) }

        // Seed a stale record claiming progress against an old ETag.
        var job = TransferJob(
            kind: .download,
            bucket: "test-bucket",
            objectKey: "changed.bin",
            localPath: target.path
        )
        job.remoteETag = "old-etag"
        job.chunks = [
            ChunkRecord(index: 0, offset: 0, length: 8 * mb, received: 8 * mb)
        ]

        // Create a stale partial file of the old layout.
        let partial = DownloadService.partialURL(for: target)
        try DownloadService.resetFile(at: partial, size: 8 * mb)

        let payload = makePayload([(0xEE, 3 * mb)])
        mock.seedObject(key: "changed.bin", data: payload)

        let result = try await service.run(job) { _ in }

        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(try Data(contentsOf: target), payload)
        XCTAssertEqual(result.totalBytes, Int64(payload.count))
    }

    func testMissingRemoteObjectFails() async throws {
        let mock = MockR2Server()
        let service = DownloadService(client: makeClient(mock), store: MemoryTransferStore())

        let target = destination("missing.bin")
        let job = TransferJob(
            kind: .download,
            bucket: "test-bucket",
            objectKey: "nope.bin",
            localPath: target.path
        )

        do {
            _ = try await service.run(job) { _ in }
            XCTFail("expected http error")
        } catch let error as R2Error {
            guard case .http(let status, _, _) = error else {
                return XCTFail("unexpected \(error)")
            }
            XCTAssertEqual(status, 404)
        }
    }
}
