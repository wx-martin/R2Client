import Foundation
@testable import R2Core

/// In-memory S3/R2 stand-in. Implements exactly the subset the client speaks,
/// including multipart accounting, Range reads and fault injection, so the
/// services can be exercised end to end without a network.
final class MockR2Server: HTTPTransport, @unchecked Sendable {
    struct StoredObject {
        var data: Data
        var etag: String
        var contentType: String
    }

    struct UploadSession {
        var key: String
        var contentType: String
        var parts: [Int: PartRecord]
    }

    private var objects: [String: StoredObject] = [:]
    private var sessions: [String: UploadSession] = [:]
    private var requestCount = 0
    private var remainingFailures = 0
    private var failureStatus = 500
    private var skipBeforeFailure = 0
    private var failPartNumbers: Set<Int> = []
    private var partFailureBudget = 0
    private let lock = NSLock()

    let basePath: String
    private(set) var requests: [HTTPRequest] = []

    init(basePath: String = "/test-bucket") {
        self.basePath = basePath
    }

    // MARK: - Test controls

    func injectFailures(count: Int, status: Int = 500, skipFirst: Int = 0) {
        lock.lock(); defer { lock.unlock() }
        remainingFailures = count
        failureStatus = status
        skipBeforeFailure = skipFirst
    }

    /// Fails the first `attempts` uploads of the given part numbers. Used to
    /// build a genuine partial-progress state for resume tests.
    func failUploadParts(_ numbers: Set<Int>, attempts: Int) {
        lock.lock(); defer { lock.unlock() }
        failPartNumbers = numbers
        partFailureBudget = attempts
    }

    func clearPartFailures() {
        lock.lock(); defer { lock.unlock() }
        failPartNumbers = []
        partFailureBudget = 0
    }

    func objectCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        return objects.count
    }

    func storedData(for key: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return objects[key]?.data
    }

    func uploadSessionCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        return sessions.count
    }

    func requestCountSnapshot() -> Int {
        lock.lock(); defer { lock.unlock() }
        return requestCount
    }

    func requests(withMethod method: String) -> [HTTPRequest] {
        lock.lock(); defer { lock.unlock() }
        return requests.filter { $0.method == method }
    }

    func seedObject(key: String, data: Data, contentType: String = "application/octet-stream") {
        lock.lock(); defer { lock.unlock() }
        objects[key] = StoredObject(data: data, etag: Self.etag(for: data), contentType: contentType)
    }

    // MARK: - HTTPTransport

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        lock.lock()
        requestCount += 1
        requests.append(request)
        var shouldFail = remainingFailures > 0
        if shouldFail {
            if skipBeforeFailure > 0 {
                skipBeforeFailure -= 1
                shouldFail = false
            } else {
                remainingFailures -= 1
            }
        }
        let status = failureStatus
        lock.unlock()

        if shouldFail {
            throw R2Error.http(status: status, code: "InternalError", message: "injected failure")
        }

        guard let components = URLComponents(url: request.url, resolvingAgainstBaseURL: false) else {
            return textResponse(400, "<Error><Code>BadRequest</Code></Error>")
        }

        let items = components.queryItems ?? []
        let query = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        let path = components.percentEncodedPath
        let decodedPath = path.removingPercentEncoding ?? path

        guard decodedPath.hasPrefix(basePath) else {
            return textResponse(404, "<Error><Code>NoSuchBucket</Code></Error>")
        }
        var key = String(decodedPath.dropFirst(basePath.count))
        if key.hasPrefix("/") { key = String(key.dropFirst()) }

        switch (request.method, query["uploads"], query["uploadId"], query["partNumber"]) {
        case ("POST", .some(_), _, _):
            return createMultipart(key: key, request: request)

        case ("PUT", _, .some(_), .some(_)):
            return try uploadPart(key: key, request: request, query: query)

        case ("GET", _, .some(_), _):
            return listParts(key: key, query: query)

        case ("POST", _, .some(_), _):
            return completeMultipart(key: key, request: request, query: query)

        case ("DELETE", _, .some(_), _):
            return abortMultipart(query: query)

        default:
            break
        }

        if request.method == "GET", query["list-type"] == "2" {
            return listObjects(prefix: query["prefix"] ?? "", delimiter: query["delimiter"])
        }

        switch request.method {
        case "PUT":
            return putObject(key: key, request: request)
        case "HEAD":
            return headObject(key: key)
        case "GET":
            return getObject(key: key, request: request)
        case "DELETE":
            lock.lock(); objects.removeValue(forKey: key); lock.unlock()
            return textResponse(204)
        default:
            return textResponse(400, "<Error><Code>Unsupported</Code></Error>")
        }
    }

    // MARK: - Handlers

    private func putObject(key: String, request: HTTPRequest) -> HTTPResponse {
        let data = request.body ?? Data()
        let etag = Self.etag(for: data)
        lock.lock()
        objects[key] = StoredObject(
            data: data,
            etag: etag,
            contentType: request.headers.first { $0.key.lowercased() == "content-type" }?.value
                ?? "application/octet-stream"
        )
        lock.unlock()
        return HTTPResponse(statusCode: 200, headers: ["ETag": "\"\(etag)\""])
    }

    private func createMultipart(key: String, request: HTTPRequest) -> HTTPResponse {
        let uploadID = "upload-\(UUID().uuidString)"
        let contentType = request.headers.first { $0.key.lowercased() == "content-type" }?.value
            ?? "application/octet-stream"
        lock.lock()
        sessions[uploadID] = UploadSession(key: key, contentType: contentType, parts: [:])
        lock.unlock()
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <InitiateMultipartUploadResult><Bucket>test-bucket</Bucket><Key>\(key)</Key><UploadId>\(uploadID)</UploadId></InitiateMultipartUploadResult>
        """
        return textResponse(200, xml)
    }

    private func uploadPart(key: String, request: HTTPRequest, query: [String: String]) throws -> HTTPResponse {
        guard let uploadID = query["uploadId"],
              let partNumber = Int(query["partNumber"] ?? "") else {
            return textResponse(400, "<Error><Code>InvalidArgument</Code></Error>")
        }
        // S3/R2 part numbers are 1-based; 0 is rejected by the real service.
        guard partNumber >= 1 else {
            return textResponse(400, "<Error><Code>InvalidArgument</Code></Error>")
        }
        let data = request.body ?? Data()
        let etag = Self.etag(for: data)

        lock.lock()
        let shouldFailPart = failPartNumbers.contains(partNumber) && partFailureBudget > 0
        if shouldFailPart { partFailureBudget -= 1 }
        lock.unlock()
        if shouldFailPart {
            throw R2Error.http(status: 500, code: "Injected", message: "part \(partNumber) failure")
        }

        lock.lock()
        guard var session = sessions[uploadID], session.key == key else {
            lock.unlock()
            return textResponse(404, "<Error><Code>NoSuchUpload</Code></Error>")
        }
        session.parts[partNumber] = PartRecord(partNumber: partNumber, etag: etag, size: Int64(data.count))
        sessions[uploadID] = session
        partPayloads[uploadID, default: [:]][partNumber] = data
        lock.unlock()

        return HTTPResponse(statusCode: 200, headers: ["ETag": "\"\(etag)\""])
    }

    private func listParts(key: String, query: [String: String]) -> HTTPResponse {
        guard let uploadID = query["uploadId"] else {
            return textResponse(400, "<Error><Code>InvalidArgument</Code></Error>")
        }
        lock.lock()
        guard let session = sessions[uploadID], session.key == key else {
            lock.unlock()
            return textResponse(404, "<Error><Code>NoSuchUpload</Code></Error>")
        }
        let parts = session.parts.values.sorted { $0.partNumber < $1.partNumber }
        lock.unlock()

        let body = parts.map {
            "<Part><PartNumber>\($0.partNumber)</PartNumber><ETag>\"\($0.etag)\"</ETag><Size>\($0.size)</Size></Part>"
        }.joined()
        let xml = "<ListPartsResult><IsTruncated>false</IsTruncated>\(body)</ListPartsResult>"
        return textResponse(200, xml)
    }

    private func completeMultipart(key: String, request: HTTPRequest, query: [String: String]) -> HTTPResponse {
        guard let uploadID = query["uploadId"] else {
            return textResponse(400, "<Error><Code>InvalidArgument</Code></Error>")
        }
        let xml = String(data: request.body ?? Data(), encoding: .utf8) ?? ""
        let requested = parseCompleteParts(xml)

        lock.lock()
        guard let session = sessions[uploadID], session.key == key else {
            lock.unlock()
            return textResponse(404, "<Error><Code>NoSuchUpload</Code></Error>")
        }
        lock.unlock()

        guard !requested.isEmpty else {
            return textResponse(400, "<Error><Code>InvalidPart</Code></Error>")
        }
        for part in requested {
            guard let stored = session.parts[part.number],
                  stored.etag == part.etag else {
                return textResponse(400, "<Error><Code>InvalidPart</Code></Error>")
            }
        }

        // Parts are required to be contiguous from 1.
        let numbers = requested.map(\.number).sorted()
        guard numbers == Array(1...numbers.count) else {
            return textResponse(400, "<Error><Code>InvalidPartOrder</Code></Error>")
        }

        var merged = Data()
        lock.lock()
        let payloads = partPayloads[uploadID] ?? [:]
        lock.unlock()
        for number in numbers {
            guard let payload = payloads[number] else {
                return textResponse(400, "<Error><Code>InvalidPart</Code></Error>")
            }
            merged.append(payload)
        }

        let etag = Self.etag(for: merged) + "-\(numbers.count)"
        lock.lock()
        objects[key] = StoredObject(
            data: merged,
            etag: etag,
            contentType: session.contentType
        )
        sessions.removeValue(forKey: uploadID)
        partPayloads.removeValue(forKey: uploadID)
        lock.unlock()

        let responseXML = "<CompleteMultipartUploadResult><Key>\(key)</Key><ETag>\"\(etag)\"</ETag></CompleteMultipartUploadResult>"
        return textResponse(200, responseXML)
    }

    private func abortMultipart(query: [String: String]) -> HTTPResponse {
        guard let uploadID = query["uploadId"] else {
            return textResponse(400, "<Error><Code>InvalidArgument</Code></Error>")
        }
        lock.lock()
        sessions.removeValue(forKey: uploadID)
        partPayloads.removeValue(forKey: uploadID)
        lock.unlock()
        return textResponse(204)
    }

    private func headObject(key: String) -> HTTPResponse {
        lock.lock()
        let object = objects[key]
        lock.unlock()
        guard let object else {
            return HTTPResponse(statusCode: 404)
        }
        return HTTPResponse(
            statusCode: 200,
            headers: [
                "Content-Length": "\(object.data.count)",
                "ETag": "\"\(object.etag)\"",
                "Content-Type": object.contentType,
                "Accept-Ranges": "bytes"
            ]
        )
    }

    private func getObject(key: String, request: HTTPRequest) -> HTTPResponse {
        lock.lock()
        let object = objects[key]
        lock.unlock()
        guard let object else {
            return textResponse(404, "<Error><Code>NoSuchKey</Code></Error>")
        }

        if let rangeHeader = request.headers.first(where: { $0.key.lowercased() == "range" })?.value,
           rangeHeader.hasPrefix("bytes=") {
            let spec = rangeHeader.dropFirst("bytes=".count)
            let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
            if bounds.count == 2,
               let start = Int(bounds[0]),
               let end = Int(bounds[1]),
               start >= 0, start < object.data.count {
                let clampedEnd = min(end, object.data.count - 1)
                let slice = object.data.subdata(in: start..<(clampedEnd + 1))
                return HTTPResponse(
                    statusCode: 206,
                    headers: [
                        "Content-Length": "\(slice.count)",
                        "Content-Range": "bytes \(start)-\(clampedEnd)/\(object.data.count)",
                        "ETag": "\"\(object.etag)\""
                    ],
                    body: slice
                )
            }
        }

        return HTTPResponse(
            statusCode: 200,
            headers: ["Content-Length": "\(object.data.count)", "ETag": "\"\(object.etag)\""],
            body: object.data
        )
    }

    private func listObjects(prefix: String, delimiter: String?) -> HTTPResponse {
        lock.lock()
        let snapshot: [(key: String, size: Int, etag: String)] = objects
            .filter { $0.key.hasPrefix(prefix) }
            .map { ($0.key, $0.value.data.count, $0.value.etag) }
            .sorted { $0.0 < $1.0 }
        lock.unlock()

        let contents = snapshot.map { entry -> String in
            "<Contents><Key>\(entry.key)</Key><Size>\(entry.size)</Size><ETag>\"\(entry.etag)\"</ETag></Contents>"
        }.joined()

        var prefixXML = ""
        if let delimiter, !delimiter.isEmpty {
            var seen = Set<String>()
            for entry in snapshot {
                let remainder = String(entry.key.dropFirst(prefix.count))
                if let range = remainder.range(of: delimiter) {
                    let common = prefix + remainder[..<range.upperBound]
                    seen.insert(String(common))
                }
            }
            prefixXML = seen.sorted().map { "<CommonPrefixes><Prefix>\($0)</Prefix></CommonPrefixes>" }.joined()
        }

        let xml = """
        <ListBucketResult><IsTruncated>false</IsTruncated>\(contents)\(prefixXML)</ListBucketResult>
        """
        return textResponse(200, xml)
    }

    // MARK: - Part payload storage

    private var partPayloads: [String: [Int: Data]] = [:]

    // MARK: - Helpers

    private func parseCompleteParts(_ xml: String) -> [(number: Int, etag: String)] {
        let blocks = SimpleXML.blocks(xml, tag: "Part")
        return blocks.compactMap { block in
            guard let numberText = SimpleXML.firstValue(block, tag: "PartNumber"),
                  let number = Int(numberText),
                  let etag = SimpleXML.firstValue(block, tag: "ETag") else { return nil }
            return (number, SimpleXML.unquotedETag(etag) ?? etag)
        }
    }

    private func textResponse(_ status: Int, _ body: String = "") -> HTTPResponse {
        HTTPResponse(
            statusCode: status,
            headers: ["Content-Type": "application/xml"],
            body: Data(body.utf8)
        )
    }

    static func etag(for data: Data) -> String {
        Hex.encode(SHA256.hash(data))
    }
}
