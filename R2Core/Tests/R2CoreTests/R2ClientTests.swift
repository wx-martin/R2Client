import XCTest
@testable import R2Core

final class R2ClientTests: XCTestCase {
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

    func testListObjectsWithPrefixAndDelimiter() async throws {
        let mock = MockR2Server()
        mock.seedObject(key: "a/1.txt", data: Data("1".utf8))
        mock.seedObject(key: "a/2.txt", data: Data("2".utf8))
        mock.seedObject(key: "b/3.txt", data: Data("3".utf8))

        let listing = try await makeClient(mock).listObjectsV2(prefix: "a/", delimiter: "/")
        XCTAssertEqual(listing.objects.map(\.key).sorted(), ["a/1.txt", "a/2.txt"])
        XCTAssertFalse(listing.isTruncated)
    }

    func testHeadObjectReportsMetadata() async throws {
        let mock = MockR2Server()
        mock.seedObject(key: "meta.bin", data: Data(repeating: 0x01, count: 1234), contentType: "image/png")

        let head = try await makeClient(mock).headObject(key: "meta.bin")
        XCTAssertEqual(head.size, 1234)
        XCTAssertEqual(head.contentType, "image/png")
        XCTAssertTrue(head.acceptsRanges)
        XCTAssertNotNil(head.etag)
    }

    func testRangeReadReturnsExactWindow() async throws {
        let mock = MockR2Server()
        let payload = Data((0..<1000).map { UInt8($0 % 256) })
        mock.seedObject(key: "range.bin", data: payload)

        let slice = try await makeClient(mock).getObjectRange(key: "range.bin", offset: 100, length: 50)
        XCTAssertEqual(slice, payload.subdata(in: 100..<150))
    }

    func testDeleteRemovesObject() async throws {
        let mock = MockR2Server()
        mock.seedObject(key: "gone.txt", data: Data("x".utf8))
        try await makeClient(mock).deleteObject(key: "gone.txt")
        XCTAssertNil(mock.storedData(for: "gone.txt"))
    }

    func testPutObjectReturnsETag() async throws {
        let mock = MockR2Server()
        let etag = try await makeClient(mock).putObject(
            key: "put.txt",
            data: Data("hello".utf8),
            contentType: "text/plain"
        )
        XCTAssertEqual(etag, MockR2Server.etag(for: Data("hello".utf8)))
        XCTAssertEqual(mock.storedData(for: "put.txt"), Data("hello".utf8))
    }

    func testRequestCarriesSignatureHeaders() async throws {
        let mock = MockR2Server()
        mock.seedObject(key: "signed.txt", data: Data("x".utf8))
        _ = try await makeClient(mock).headObject(key: "signed.txt")

        let request = try XCTUnwrap(mock.requests.first)
        let names = request.headers.keys.map { $0.lowercased() }
        XCTAssertTrue(names.contains("authorization"))
        XCTAssertTrue(names.contains("x-amz-date"))
        XCTAssertTrue(names.contains("x-amz-content-sha256"))

        let authorization = request.headers.first { $0.key.lowercased() == "authorization" }?.value ?? ""
        XCTAssertTrue(authorization.hasPrefix("AWS4-HMAC-SHA256 Credential="))
        XCTAssertTrue(authorization.contains("/auto/s3/aws4_request"))
        XCTAssertFalse(names.contains("host"), "host comes from the URL, not the header map")
    }

    func testValidationRejectsEmptyBucket() {
        let config = R2Config(
            accountID: "acc",
            bucket: "",
            accessKeyID: "AK",
            secretAccessKey: "SK"
        )
        XCTAssertThrowsError(try config.validate())
    }

    func testValidationAcceptsCompleteConfig() throws {
        let config = R2Config(
            accountID: "acc",
            bucket: "bucket",
            accessKeyID: "AK",
            secretAccessKey: "SK"
        )
        XCTAssertNoThrow(try config.validate())
        XCTAssertEqual(config.host, "acc.r2.cloudflarestorage.com")
    }
}
