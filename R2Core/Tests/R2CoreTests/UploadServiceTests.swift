import XCTest
@testable import R2Core

final class UploadServiceTests: XCTestCase {
    private let mb: Int64 = 1024 * 1024

    // MARK: - Fixtures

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

    private func makeFile(_ segments: [(UInt8, Int64)]) throws -> (URL, Data) {
        var data = Data()
        for segment in segments {
            data.append(Data(repeating: segment.0, count: Int(segment.1)))
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("r2-upload-\(UUID().uuidString).bin")
        try data.write(to: url)
        return (url, data)
    }

    private func makeSettings(
        partSize: Int64,
        concurrency: Int = 2,
        threshold: Int64 = 1 * 1024 * 1024
    ) -> TransferSettings {
        TransferSettings(
            partSize: partSize,
            downloadChunkSize: partSize,
            concurrency: concurrency,
            multipartThreshold: threshold
        )
    }

    private func partRequests(_ mock: MockR2Server) -> [HTTPRequest] {
        mock.requests(withMethod: "PUT").filter { request in
            guard let components = URLComponents(url: request.url, resolvingAgainstBaseURL: false) else {
                return false
            }
            return (components.queryItems ?? []).contains { $0.name == "partNumber" }
        }
    }

    // MARK: - Tests

    func testMultipartUploadReassemblesContentInOrder() async throws {
        let mock = MockR2Server()
        let store = MemoryTransferStore()
        let service = UploadService(
            client: makeClient(mock),
            store: store,
            configuration: .init(settings: makeSettings(partSize: 5 * mb))
        )

        let (url, data) = try makeFile([(0x01, 5 * mb), (0x02, 5 * mb), (0x03, 2 * mb)])
        defer { try? FileManager.default.removeItem(at: url) }

        let job = TransferJob(
            kind: .upload,
            bucket: "test-bucket",
            objectKey: "dir/big.bin",
            localPath: url.path
        )
        let recorder = ProgressRecorder()
        let result = try await service.run(job) { recorder.append($0.progress) }

        print("""
        [diag multipart] state=\(result.state) \
        parts=\(result.parts.count) \
        transferred=\(result.transferredBytes) \
        total=\(result.totalBytes) \
        uploadID=\(result.uploadID ?? "-") \
        error=\(result.errorMessage ?? "-") \
        requests=\(mock.requestCountSnapshot()) \
        put=\(mock.requests(withMethod: "PUT").count) \
        post=\(mock.requests(withMethod: "POST").count)
        """)

        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(result.transferredBytes, Int64(data.count))
        XCTAssertEqual(result.parts.count, 3)
        XCTAssertEqual(mock.storedData(for: "dir/big.bin"), data)

        let samples = recorder.snapshot()
        XCTAssertEqual(samples.last ?? -1, 1.0, "final progress must reach 100%")
        XCTAssertEqual(samples, samples.sorted(), "progress must be monotonic")
    }

    func testSmallFileUsesSinglePut() async throws {
        let mock = MockR2Server()
        let store = MemoryTransferStore()
        let service = UploadService(
            client: makeClient(mock),
            store: store,
            configuration: .init(settings: makeSettings(partSize: 5 * mb, threshold: 16 * mb))
        )

        let (url, data) = try makeFile([(0x7F, Int64(512 * 1024))])
        defer { try? FileManager.default.removeItem(at: url) }

        let job = TransferJob(
            kind: .upload,
            bucket: "test-bucket",
            objectKey: "small.bin",
            localPath: url.path
        )
        let result = try await service.run(job) { _ in }

        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(mock.storedData(for: "small.bin"), data)
        XCTAssertTrue(partRequests(mock).isEmpty, "single PUT must not use multipart")
        XCTAssertEqual(mock.uploadSessionCount(), 0)
    }

    func testResumeSkipsAlreadyUploadedParts() async throws {
        let mock = MockR2Server()
        let store = MemoryTransferStore()
        let settings = makeSettings(partSize: 5 * mb, concurrency: 1)
        let configuration = UploadService.Configuration(
            settings: settings,
            retry: RetryPolicy(maxAttempts: 1, baseDelay: 0, maxDelay: 0, multiplier: 1)
        )
        let service = UploadService(client: makeClient(mock), store: store, configuration: configuration)

        let (url, data) = try makeFile([(0x11, 5 * mb), (0x22, 5 * mb), (0x33, 2 * mb)])
        defer { try? FileManager.default.removeItem(at: url) }

        var job = TransferJob(
            kind: .upload,
            bucket: "test-bucket",
            objectKey: "resume.bin",
            localPath: url.path
        )

        // Part 2 fails permanently on the first pass; part 1 must survive.
        mock.failUploadParts([2], attempts: 1)
        do {
            _ = try await service.run(job) { _ in }
            XCTFail("expected failure")
        } catch {
            // expected
        }

        let loaded = try store.load(id: job.id)
        let partial = try XCTUnwrap(loaded)
        XCTAssertEqual(partial.parts.map(\.partNumber), [1], "part 1 should be persisted")
        XCTAssertNotNil(partial.uploadID)

        mock.clearPartFailures()
        job = partial
        let result = try await service.run(job) { _ in }

        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(mock.storedData(for: "resume.bin"), data)

        // 2 part uploads on the first pass (1 ok, 1 failed) + 2 on resume.
        let requests = partRequests(mock)
        XCTAssertEqual(requests.count, 4, "completed parts must not be re-uploaded")

        let counts = Dictionary(grouping: requests) { request -> String in
            let components = URLComponents(url: request.url, resolvingAgainstBaseURL: false)
            return (components?.queryItems ?? []).first { $0.name == "partNumber" }?.value ?? "?"
        }.mapValues(\.count)
        XCTAssertEqual(counts["1"], 1, "part 1 uploaded exactly once")
        XCTAssertEqual(counts["2"], 2, "part 2 retried once after resume")
    }

    func testMissingLocalFileFailsFast() async throws {
        let mock = MockR2Server()
        let store = MemoryTransferStore()
        let service = UploadService(client: makeClient(mock), store: store)

        let job = TransferJob(
            kind: .upload,
            bucket: "test-bucket",
            objectKey: "ghost.bin",
            localPath: "/definitely/not/here.bin"
        )

        do {
            _ = try await service.run(job) { _ in }
            XCTFail("expected fileMissing")
        } catch let error as R2Error {
            guard case .fileMissing = error else {
                return XCTFail("unexpected \(error)")
            }
        }
    }

    func testTransientFailureIsRetried() async throws {
        let mock = MockR2Server()
        let store = MemoryTransferStore()
        let configuration = UploadService.Configuration(
            settings: makeSettings(partSize: 5 * mb, concurrency: 1),
            retry: RetryPolicy(maxAttempts: 3, baseDelay: 0, maxDelay: 0, multiplier: 1)
        )
        let service = UploadService(client: makeClient(mock), store: store, configuration: configuration)

        let (url, data) = try makeFile([(0x44, 6 * mb)])
        defer { try? FileManager.default.removeItem(at: url) }

        // Fail the first two calls (create + part 1), then succeed.
        mock.injectFailures(count: 2)

        let job = TransferJob(
            kind: .upload,
            bucket: "test-bucket",
            objectKey: "retry.bin",
            localPath: url.path
        )
        let result = try await service.run(job) { _ in }

        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(mock.storedData(for: "retry.bin"), data)
    }

    func testEmptyFileIsRejected() async throws {
        let mock = MockR2Server()
        let store = MemoryTransferStore()
        let service = UploadService(client: makeClient(mock), store: store)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("empty-\(UUID().uuidString).bin")
        FileManager.default.createFile(atPath: url.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: url) }

        let job = TransferJob(
            kind: .upload,
            bucket: "test-bucket",
            objectKey: "empty.bin",
            localPath: url.path
        )

        do {
            _ = try await service.run(job) { _ in }
            XCTFail("expected io error")
        } catch let error as R2Error {
            guard case .io = error else { return XCTFail("unexpected \(error)") }
        }
    }

    func testProgressCapturedPerPart() async throws {
        let mock = MockR2Server()
        let store = MemoryTransferStore()
        let service = UploadService(
            client: makeClient(mock),
            store: store,
            configuration: .init(settings: makeSettings(partSize: 5 * mb, concurrency: 2))
        )

        let (url, _) = try makeFile([(0x01, 5 * mb), (0x02, 5 * mb), (0x03, 1 * mb)])
        defer { try? FileManager.default.removeItem(at: url) }

        let recorder = ProgressRecorder()
        let job = TransferJob(
            kind: .upload,
            bucket: "test-bucket",
            objectKey: "progress.bin",
            localPath: url.path
        )
        _ = try await service.run(job) { recorder.append($0.progress) }

        let samples = recorder.snapshot()
        XCTAssertGreaterThanOrEqual(samples.count, 4)
        XCTAssertEqual(samples.last ?? -1, 1.0)
        XCTAssertTrue(samples.allSatisfy { $0 >= 0 && $0 <= 1 })
    }
}

// MARK: - Shared test helper

final class ProgressRecorder: @unchecked Sendable {
    private var storage: [Double] = []
    private let lock = NSLock()

    func append(_ value: Double) {
        lock.lock(); defer { lock.unlock() }
        storage.append(value)
    }

    func snapshot() -> [Double] {
        lock.lock(); defer { lock.unlock() }
        return storage
    }
}
