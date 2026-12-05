import XCTest
@testable import R2Core

final class SigV4Tests: XCTestCase {
    private let credentials = SigV4.Credentials(
        accessKeyID: "AKIAIOSFODNN7EXAMPLE",
        secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
    )

    private func utcDate(_ string: String) -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        guard let date = formatter.date(from: string) else {
            fatalError("bad test date \(string)")
        }
        return date
    }

    /// AWS published example: GET Object with a Range header.
    /// Signature is fixed by the AWS documentation and reproduced by
    /// scripts/verify_vectors.py.
    func testOfficialGetWithRangeSignature() {
        let request = SigV4.SignableRequest(
            method: "GET",
            host: "examplebucket.s3.amazonaws.com",
            path: "/test.txt",
            query: [],
            headers: ["range": "bytes=0-9"],
            payloadHash: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )

        let headers = SigV4.signedHeaders(
            request: request,
            credentials: credentials,
            region: "us-east-1",
            service: "s3",
            date: utcDate("2013-05-24T00:00:00Z")
        )

        XCTAssertEqual(headers["x-amz-date"], "20130524T000000Z")
        XCTAssertEqual(
            headers["x-amz-content-sha256"],
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )
        let authorization = headers["Authorization"] ?? ""
        XCTAssertTrue(
            authorization.contains("SignedHeaders=host;range;x-amz-content-sha256;x-amz-date"),
            authorization
        )
        XCTAssertTrue(
            authorization.contains("Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41"),
            authorization
        )
    }

    /// AWS published example: PUT Object with storage class and Date header.
    func testOfficialPutObjectSignature() {
        let request = SigV4.SignableRequest(
            method: "PUT",
            host: "examplebucket.s3.amazonaws.com",
            path: "/test%24file.text",
            query: [],
            headers: [
                "date": "Fri, 24 May 2013 00:00:00 GMT",
                "x-amz-storage-class": "REDUCED_REDUNDANCY"
            ],
            payloadHash: "44ce7dd67c959e0d3524ffac1771dfbba87d2b6b4b4e99e42034a8b803f8b072"
        )

        let headers = SigV4.signedHeaders(
            request: request,
            credentials: credentials,
            region: "us-east-1",
            service: "s3",
            date: utcDate("2013-05-24T00:00:00Z")
        )

        let authorization = headers["Authorization"] ?? ""
        XCTAssertTrue(
            authorization.contains("Signature=98ad721746da40c64f1a55b78f14c238d841ea1380cd77a1b5971af0ece108bd"),
            authorization
        )
        XCTAssertTrue(
            authorization.contains("SignedHeaders=date;host;x-amz-content-sha256;x-amz-date;x-amz-storage-class"),
            authorization
        )
    }

    func testSessionTokenIsSigned() {
        let withToken = SigV4.Credentials(
            accessKeyID: "AK",
            secretAccessKey: "SK",
            sessionToken: "TOKEN123"
        )
        let request = SigV4.SignableRequest(
            method: "GET",
            host: "acc.r2.cloudflarestorage.com",
            path: "/bucket/key",
            payloadHash: SigV4.unsignedPayload
        )
        let headers = SigV4.signedHeaders(
            request: request,
            credentials: withToken,
            region: "auto",
            service: "s3",
            date: utcDate("2024-01-01T00:00:00Z")
        )
        XCTAssertEqual(headers["x-amz-security-token"], "TOKEN123")
        XCTAssertTrue(headers["Authorization"]?.contains("x-amz-security-token") == true)
    }

    func testURIPercentEncodingOfObjectKeys() {
        XCTAssertEqual(SigV4.uriEncode("/bucket/a b.txt"), "%2Fbucket%2Fa%20b.txt")
        XCTAssertEqual(
            SigV4.canonicalPath(forObjectKey: "uploads/中文 名.jpg"),
            "/uploads/%E4%B8%AD%E6%96%87%20%E5%90%8D.jpg"
        )
        XCTAssertEqual(SigV4.canonicalPath(forObjectKey: "a/b/c.txt"), "/a/b/c.txt")
        XCTAssertEqual(SigV4.uriEncode("a+b=c"), "a%2Bb%3Dc")
    }

    func testCanonicalQueryIsSortedAndEncoded() {
        let canonical = SigV4.canonicalQueryString([
            ("partNumber", "2"),
            ("uploadId", "abc/def+ghi"),
            ("partNumber", "1")
        ])
        XCTAssertEqual(canonical, "partNumber=1&partNumber=2&uploadId=abc%2Fdef%2Bghi")
    }

    func testTimestampFormat() {
        let stamp = SigV4.timestamp(utcDate("2024-03-09T07:05:03Z"))
        XCTAssertEqual(stamp.amzDate, "20240309T070503Z")
        XCTAssertEqual(stamp.dateStamp, "20240309")
    }
}
