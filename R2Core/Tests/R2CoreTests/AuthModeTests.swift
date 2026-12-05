import XCTest
@testable import R2Core

final class AuthModeTests: XCTestCase {
    func testAPIKeyModeUsesConfiguredHeaderAndSkipsSigV4() async throws {
        let mock = MockR2Server()
        mock.seedObject(key: "a.txt", data: Data("hello".utf8))

        let config = R2Config(
            bucket: "test-bucket",
            endpoint: "https://proxy.example.com",
            authMode: .apiKey,
            apiKey: "sk_live_123",
            apiKeyHeader: .xOriginApiKey
        )
        let client = R2Client(config: config, transport: mock)
        let head = try await client.headObject(key: "a.txt")

        XCTAssertEqual(head.size, 5)
        let request = try XCTUnwrap(mock.requests.first)
        XCTAssertEqual(request.headers["X-Origin-Api-Key"], "sk_live_123")
        XCTAssertNil(request.headers.first { $0.key.lowercased() == "authorization" })
        XCTAssertNil(request.headers.first { $0.key.lowercased() == "x-amz-date" })
        XCTAssertTrue(
            request.url.absoluteString.hasPrefix("https://proxy.example.com/test-bucket/"),
            request.url.absoluteString
        )
    }

    func testBearerHeaderFormatting() async throws {
        let mock = MockR2Server()
        mock.seedObject(key: "b.txt", data: Data("x".utf8))

        let config = R2Config(
            bucket: "test-bucket",
            endpoint: "https://proxy.example.com",
            authMode: .apiKey,
            apiKey: "token",
            apiKeyHeader: .bearer
        )
        _ = try await R2Client(config: config, transport: mock).headObject(key: "b.txt")

        let request = try XCTUnwrap(mock.requests.first)
        XCTAssertEqual(request.headers["Authorization"], "Bearer token")
    }

    func testS3ModeDoesNotSendAPIKeyHeader() async throws {
        let mock = MockR2Server()
        mock.seedObject(key: "c.txt", data: Data("x".utf8))

        let config = R2Config(
            accountID: "acc",
            bucket: "test-bucket",
            accessKeyID: "ak",
            secretAccessKey: "sk",
            authMode: .s3Credentials
        )
        _ = try await R2Client(config: config, transport: mock).headObject(key: "c.txt")

        let request = try XCTUnwrap(mock.requests.first)
        XCTAssertNil(request.headers.first { $0.key.lowercased() == "x-origin-api-key" })
        XCTAssertNotNil(request.headers.first { $0.key.lowercased() == "authorization" })
    }

    func testLegacyConfigWithoutAuthModeDecodesAsS3() throws {
        let json = Data("""
        {"accountID":"acc","bucket":"b","region":"auto","accessKeyID":"ak","secretAccessKey":"sk"}
        """.utf8)

        let config = try JSONDecoder().decode(R2Config.self, from: json)
        XCTAssertEqual(config.authMode, .s3Credentials)
        XCTAssertNil(config.apiKey)
        XCTAssertEqual(config.apiKeyHeader, .bearer)
        XCTAssertEqual(config.accessKeyID, "ak")
    }

    func testAPIKeyModeRoundTripsThroughJSON() throws {
        let original = R2Config(
            bucket: "b",
            endpoint: "https://proxy.example.com",
            authMode: .apiKey,
            apiKey: "k",
            apiKeyHeader: .xApiKey
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(R2Config.self, from: data)
        XCTAssertEqual(decoded, original)
    }

    func testValidationRequiresAPIKeyInAPIKeyMode() {
        let config = R2Config(
            bucket: "b",
            endpoint: "https://proxy.example.com",
            authMode: .apiKey,
            apiKey: "   "
        )
        XCTAssertThrowsError(try config.validate())
    }

    func testValidationRequiresEndpointInAPIKeyMode() {
        let config = R2Config(
            bucket: "b",
            authMode: .apiKey,
            apiKey: "k"
        )
        XCTAssertThrowsError(try config.validate())
    }

    func testS3ModeStillRejectsEmptySecret() {
        let config = R2Config(accountID: "acc", bucket: "b", accessKeyID: "ak")
        XCTAssertThrowsError(try config.validate())
    }

    func testAPIKeyModeMultipartUsesSamePaths() async throws {
        let mock = MockR2Server()
        let payload = Data(repeating: 0x42, count: 6 * 1024 * 1024)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("apikey-\(UUID().uuidString).bin")
        try payload.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let config = R2Config(
            bucket: "test-bucket",
            endpoint: "https://proxy.example.com",
            authMode: .apiKey,
            apiKey: "k",
            apiKeyHeader: .bearer
        )
        let settings = TransferSettings(
            partSize: 5 * 1024 * 1024,
            downloadChunkSize: 5 * 1024 * 1024,
            concurrency: 1,
            multipartThreshold: 1 * 1024 * 1024
        )
        let service = UploadService(
            client: R2Client(config: config, transport: mock),
            store: MemoryTransferStore(),
            configuration: .init(settings: settings)
        )

        let job = TransferJob(
            kind: .upload,
            bucket: "test-bucket",
            objectKey: "api/multipart.bin",
            localPath: url.path
        )
        let result = try await service.run(job) { _ in }

        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(mock.storedData(for: "api/multipart.bin"), payload)
        XCTAssertTrue(
            mock.requests.allSatisfy { request in
                request.headers["Authorization"] == "Bearer k"
            },
            "every request in API key mode carries the key"
        )
    }
}
