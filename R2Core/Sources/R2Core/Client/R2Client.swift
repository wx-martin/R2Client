import Foundation

public enum PayloadHashMode: Sendable, Equatable {
    /// Sends `UNSIGNED-PAYLOAD`. Correct over TLS, and avoids reading the file
    /// twice before upload — this is the default and what R2 expects.
    case unsigned
    /// Hashes the body before signing. Slower but works with strict signing.
    case strict
}

/// Thin, typed S3/R2 client. Stateless apart from configuration so it can be
/// shared across concurrent transfers.
public final class R2Client: Sendable {
    public let config: R2Config
    private let transport: HTTPTransport
    private let clock: @Sendable () -> Date
    private let payloadMode: PayloadHashMode
    private let region: String
    private let service = "s3"

    /// SHA-256 of an empty body, required by R2 on bodiless requests.
    static let emptyPayloadHash = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

    /// Bodies above this size keep the `UNSIGNED-PAYLOAD` marker instead of
    /// being hashed, so a single huge PUT never has to be read twice.
    static let unsignedPayloadThreshold = 16 * 1024 * 1024

    public init(
        config: R2Config,
        transport: HTTPTransport,
        payloadMode: PayloadHashMode = .unsigned,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.config = config
        self.transport = transport
        self.payloadMode = payloadMode
        self.clock = clock
        self.region = config.region.isEmpty ? "auto" : config.region
    }

    // MARK: - Object operations

    @discardableResult
    public func putObject(key: String, data: Data, contentType: String) async throws -> String {
        let request = try makeSignedRequest(
            method: "PUT",
            path: objectPath(key),
            headers: ["content-type": contentType],
            body: data
        )
        let response = try await send(request)
        try ensureSuccess(response)
        return SimpleXML.unquotedETag(response.header("ETag")) ?? ""
    }

    public func headObject(key: String) async throws -> ObjectHead {
        let request = try makeSignedRequest(method: "HEAD", path: objectPath(key))
        let response = try await send(request)
        try ensureSuccess(response)
        let size = Int64(response.header("Content-Length") ?? "0") ?? 0
        return ObjectHead(
            key: key,
            size: size,
            etag: SimpleXML.unquotedETag(response.header("ETag")),
            contentType: response.header("Content-Type"),
            lastModified: HTTPDate.parse(response.header("Last-Modified")),
            acceptsRanges: (response.header("Accept-Ranges") ?? "bytes").contains("bytes")
        )
    }

    public func getObjectRange(key: String, offset: Int64, length: Int64) async throws -> Data {
        guard length > 0 else { return Data() }
        let range = "bytes=\(offset)-\(offset + length - 1)"
        let request = try makeSignedRequest(
            method: "GET",
            path: objectPath(key),
            headers: ["range": range]
        )
        let response = try await send(request)
        guard response.statusCode == 206 || response.statusCode == 200 else {
            throw mapError(response)
        }
        return response.body
    }

    public func getObject(key: String) async throws -> Data {
        let request = try makeSignedRequest(method: "GET", path: objectPath(key))
        let response = try await send(request)
        try ensureSuccess(response)
        return response.body
    }

    public func deleteObject(key: String) async throws {
        let request = try makeSignedRequest(method: "DELETE", path: objectPath(key))
        let response = try await send(request)
        if response.statusCode == 404 { return }
        try ensureSuccess(response)
    }

    /// Time-limited GET URL for sharing.
    ///
    /// Only meaningful with S3 credentials: the URL carries a SigV4 signature
    /// we can compute locally. In API key mode the proxy owns signing, so this
    /// returns nil and the caller should share the proxy path instead.
    public func presignedGetURL(key: String, expiresIn: Int = 3600) -> URL? {
        guard config.authMode == .s3Credentials,
              let endpoint = config.resolvedEndpoint,
              let host = hostHeader else { return nil }
        _ = endpoint

        let request = SigV4.SignableRequest(
            method: "GET",
            host: host,
            path: objectPath(key),
            query: [],
            headers: [:],
            payloadHash: Self.emptyPayloadHash
        )
        return SigV4.presignedURL(
            request: request,
            credentials: config.credentials,
            region: region,
            service: service,
            date: clock(),
            expiresIn: expiresIn
        )
    }

    // MARK: - Listing

    public func listObjectsV2(
        prefix: String = "",
        delimiter: String? = nil,
        continuationToken: String? = nil,
        maxKeys: Int = 1000
    ) async throws -> ObjectListing {
        var query: [(String, String)] = [
            ("list-type", "2"),
            ("max-keys", String(min(1000, max(1, maxKeys))))
        ]
        if !prefix.isEmpty { query.append(("prefix", prefix)) }
        if let delimiter, !delimiter.isEmpty { query.append(("delimiter", delimiter)) }
        if let continuationToken, !continuationToken.isEmpty {
            query.append(("continuation-token", continuationToken))
        }

        let request = try makeSignedRequest(
            method: "GET",
            path: bucketPath,
            query: query
        )
        let response = try await send(request)
        try ensureSuccess(response)
        let xml = response.text

        let objects = SimpleXML.blocks(xml, tag: "Contents").compactMap { block -> RemoteObject? in
            guard let key = SimpleXML.firstValue(block, tag: "Key") else { return nil }
            return RemoteObject(
                key: key,
                size: Int64(SimpleXML.firstValue(block, tag: "Size") ?? "0") ?? 0,
                lastModified: HTTPDate.parse(SimpleXML.firstValue(block, tag: "LastModified")),
                etag: SimpleXML.firstValue(block, tag: "ETag"),
                isPrefix: false
            )
        }

        let prefixes = SimpleXML.blocks(xml, tag: "CommonPrefixes").compactMap {
            SimpleXML.firstValue($0, tag: "Prefix")
        }

        let isTruncated = (SimpleXML.firstValue(xml, tag: "IsTruncated") ?? "false")
            .lowercased() == "true"

        return ObjectListing(
            objects: objects,
            prefixes: prefixes,
            nextContinuationToken: SimpleXML.firstValue(xml, tag: "NextContinuationToken"),
            isTruncated: isTruncated
        )
    }

    // MARK: - Multipart

    public func createMultipartUpload(key: String, contentType: String) async throws -> String {
        let request = try makeSignedRequest(
            method: "POST",
            path: objectPath(key),
            query: [("uploads", "")],
            headers: ["content-type": contentType]
        )
        let response = try await send(request)
        try ensureSuccess(response)
        guard let uploadID = SimpleXML.firstValue(response.text, tag: "UploadId"),
              !uploadID.isEmpty else {
            throw R2Error.malformedResponse("创建分片任务未返回 UploadId")
        }
        return uploadID
    }

    @discardableResult
    public func uploadPart(
        key: String,
        uploadID: String,
        partNumber: Int,
        data: Data
    ) async throws -> String {
        let request = try makeSignedRequest(
            method: "PUT",
            path: objectPath(key),
            query: [
                ("partNumber", String(partNumber)),
                ("uploadId", uploadID)
            ],
            body: data
        )
        let response = try await send(request)
        try ensureSuccess(response)
        guard let etag = response.header("ETag") else {
            throw R2Error.malformedResponse("分片 \(partNumber) 未返回 ETag")
        }
        return SimpleXML.quotedETag(etag)
    }

    /// Lists parts already stored server-side, so resuming never re-uploads.
    public func listParts(key: String, uploadID: String) async throws -> [PartRecord] {
        var results: [PartRecord] = []
        var marker: Int? = nil

        while true {
            var query: [(String, String)] = [
                ("uploadId", uploadID),
                ("max-parts", "1000")
            ]
            if let marker { query.append(("part-number-marker", String(marker))) }

            let request = try makeSignedRequest(
                method: "GET",
                path: objectPath(key),
                query: query
            )
            let response = try await send(request)
            try ensureSuccess(response)
            let xml = response.text

            let page = SimpleXML.blocks(xml, tag: "Part").compactMap { block -> PartRecord? in
                guard let numberText = SimpleXML.firstValue(block, tag: "PartNumber"),
                      let number = Int(numberText),
                      let etag = SimpleXML.firstValue(block, tag: "ETag") else { return nil }
                return PartRecord(
                    partNumber: number,
                    etag: SimpleXML.quotedETag(etag),
                    size: Int64(SimpleXML.firstValue(block, tag: "Size") ?? "0") ?? 0
                )
            }
            results.append(contentsOf: page)

            let truncated = (SimpleXML.firstValue(xml, tag: "IsTruncated") ?? "false")
                .lowercased() == "true"
            guard truncated, let last = page.last else { break }
            marker = last.partNumber
        }
        return results.sorted { $0.partNumber < $1.partNumber }
    }

    @discardableResult
    public func completeMultipartUpload(
        key: String,
        uploadID: String,
        parts: [PartRecord]
    ) async throws -> String? {
        let ordered = parts.sorted { $0.partNumber < $1.partNumber }
        let body = "<CompleteMultipartUpload>"
            + ordered.map {
                "<Part><PartNumber>\($0.partNumber)</PartNumber><ETag>\(SimpleXML.quotedETag($0.etag))</ETag></Part>"
            }.joined()
            + "</CompleteMultipartUpload>"

        let request = try makeSignedRequest(
            method: "POST",
            path: objectPath(key),
            query: [("uploadId", uploadID)],
            headers: ["content-type": "application/xml"],
            body: Data(body.utf8)
        )
        let response = try await send(request)
        try ensureSuccess(response)
        return SimpleXML.unquotedETag(SimpleXML.firstValue(response.text, tag: "ETag"))
    }

    public func abortMultipartUpload(key: String, uploadID: String) async throws {
        let request = try makeSignedRequest(
            method: "DELETE",
            path: objectPath(key),
            query: [("uploadId", uploadID)]
        )
        let response = try await send(request)
        if response.statusCode == 404 { return }
        try ensureSuccess(response)
    }

    // MARK: - Request construction

    private var bucketPath: String {
        let base = basePathPrefix
        return base + "/" + config.bucket
    }

    private func objectPath(_ key: String) -> String {
        bucketPath + SigV4.canonicalPath(forObjectKey: key)
    }

    private var basePathPrefix: String {
        guard let endpoint = config.resolvedEndpoint else { return "" }
        let path = endpoint.path
        guard !path.isEmpty, path != "/" else { return "" }
        return path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    private var hostHeader: String? {
        guard let endpoint = config.resolvedEndpoint, let host = endpoint.host else { return nil }
        if let port = endpoint.port {
            return "\(host):\(port)"
        }
        return host
    }

    private func makeSignedRequest(
        method: String,
        path: String,
        query: [(String, String)] = [],
        headers: [String: String] = [:],
        body: Data? = nil
    ) throws -> HTTPRequest {
        guard let endpoint = config.resolvedEndpoint, let host = hostHeader else {
            throw R2Error.invalidURL(config.endpoint ?? config.accountID)
        }

        var merged = headers

        switch config.authMode {
        case .s3Credentials:
            let payloadHash: String
            switch payloadMode {
            case .unsigned:
                // R2 validates the declared digest more strictly than S3 does:
                // bodiless verbs need the empty-body digest, and part uploads
                // need a real one. Only genuinely large bodies fall back to the
                // marker, and those never occur for parts (the planner caps
                // them well below the threshold).
                if let body, body.count > Self.unsignedPayloadThreshold {
                    payloadHash = SigV4.unsignedPayload
                } else {
                    payloadHash = SHA256.hashHex(body ?? Data())
                }
            case .strict:
                payloadHash = SHA256.hashHex(body ?? Data())
            }

            let signable = SigV4.SignableRequest(
                method: method,
                host: host,
                path: path,
                query: query,
                headers: headers,
                payloadHash: payloadHash
            )
            let signed = SigV4.signedHeaders(
                request: signable,
                credentials: config.credentials,
                region: region,
                service: service,
                date: clock()
            )
            for (name, value) in signed {
                merged[name] = value
            }
            // `host` is set by the session from the URL; keep the signed value
            // in the header map identical to what the server will observe.
            merged.removeValue(forKey: "host")

        case .apiKey:
            if let key = config.apiKey, !key.isEmpty {
                merged[config.apiKeyHeader.headerName] = config.apiKeyHeader.headerValue(key: key)
            }
        }

        var components = URLComponents()
        components.scheme = endpoint.scheme ?? "https"
        components.host = endpoint.host
        components.port = endpoint.port
        components.percentEncodedPath = path
        if !query.isEmpty {
            components.percentEncodedQuery = SigV4.canonicalQueryString(query)
        }
        guard let url = components.url else {
            throw R2Error.invalidURL(path)
        }

        return HTTPRequest(url: url, method: method, headers: merged, body: body)
    }

    private func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        do {
            return try await transport.send(request)
        } catch let error as R2Error {
            throw error
        } catch let error as URLError {
            throw error
        } catch is CancellationError {
            throw R2Error.cancelled
        } catch {
            throw R2Error.unknown(error.localizedDescription)
        }
    }

    private func ensureSuccess(_ response: HTTPResponse) throws {
        guard response.isSuccess else { throw mapError(response) }
    }

    private func mapError(_ response: HTTPResponse) -> R2Error {
        let text = response.text
        let code = SimpleXML.firstValue(text, tag: "Code")
        let message = SimpleXML.firstValue(text, tag: "Message")
        let trimmed = (message ?? text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(240)
        return .http(status: response.statusCode, code: code, message: String(trimmed))
    }
}

// MARK: - HTTP date

public enum HTTPDate {
    public static func parse(_ value: String?) -> Date? {
        guard let value, !value.isEmpty else { return nil }
        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'",
            "yyyy-MM-dd'T'HH:mm:ss'Z'"
        ]
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            if let date = formatter.date(from: value) { return date }
        }
        return nil
    }
}
