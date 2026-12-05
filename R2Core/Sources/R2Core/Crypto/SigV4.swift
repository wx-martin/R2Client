import Foundation

/// AWS Signature Version 4 for S3-compatible endpoints (Cloudflare R2).
///
/// Implemented from the published algorithm with no external crypto
/// dependency. Produces both header-signed requests (normal API calls) and
/// query-signed URLs (time-limited shares).
public enum SigV4 {
    public static let algorithm = "AWS4-HMAC-SHA256"
    public static let unsignedPayload = "UNSIGNED-PAYLOAD"

    public struct Credentials: Sendable, Equatable {
        public var accessKeyID: String
        public var secretAccessKey: String
        public var sessionToken: String?

        public init(accessKeyID: String, secretAccessKey: String, sessionToken: String? = nil) {
            self.accessKeyID = accessKeyID
            self.secretAccessKey = secretAccessKey
            self.sessionToken = sessionToken
        }
    }

    /// Everything the signer needs. Path must already be percent-encoded.
    public struct SignableRequest: Sendable {
        public var method: String
        public var host: String
        public var path: String
        public var query: [(String, String)]
        public var headers: [String: String]
        public var payloadHash: String

        public init(
            method: String,
            host: String,
            path: String,
            query: [(String, String)] = [],
            headers: [String: String] = [:],
            payloadHash: String = SigV4.unsignedPayload
        ) {
            self.method = method
            self.host = host
            self.path = path
            self.query = query
            self.headers = headers
            self.payloadHash = payloadHash
        }
    }

    // MARK: - Timestamp

    private static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    public static func timestamp(_ date: Date) -> (amzDate: String, dateStamp: String) {
        let parts = utcCalendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: date
        )
        let year = parts.year ?? 1970
        let month = parts.month ?? 1
        let day = parts.day ?? 1
        let hour = parts.hour ?? 0
        let minute = parts.minute ?? 0
        let second = parts.second ?? 0

        let dateStamp = String(format: "%04d%02d%02d", year, month, day)
        let amzDate = dateStamp + String(format: "T%02d%02d%02dZ", hour, minute, second)
        return (amzDate, dateStamp)
    }

    // MARK: - Encoding

    /// RFC 3986 encoding. AWS keeps only unreserved characters literal.
    public static func uriEncode(_ value: String, encodeSlash: Bool = true) -> String {
        var allowed = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
        )
        if !encodeSlash {
            allowed.insert("/")
        }
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    /// Encodes an object key into an S3 canonical path, segment by segment.
    public static func canonicalPath(forObjectKey key: String) -> String {
        let trimmed = key.hasPrefix("/") ? String(key.dropFirst()) : key
        let segments = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        let encoded = segments.map { uriEncode(String($0)) }.joined(separator: "/")
        return "/" + encoded
    }

    public static func canonicalQueryString(_ query: [(String, String)]) -> String {
        // Written imperatively: the chained functional form made the type
        // checker give up on the unlabelled tuple element types.
        var pairs: [(key: String, value: String)] = []
        pairs.reserveCapacity(query.count)
        for item in query {
            pairs.append((key: uriEncode(item.0), value: uriEncode(item.1)))
        }
        pairs.sort { lhs, rhs in
            if lhs.key == rhs.key { return lhs.value < rhs.value }
            return lhs.key < rhs.key
        }

        var result = ""
        result.reserveCapacity(pairs.count * 16)
        for (index, pair) in pairs.enumerated() {
            if index > 0 { result.append("&") }
            result.append(pair.key)
            result.append("=")
            result.append(pair.value)
        }
        return result
    }

    public static func canonicalHeaders(_ headers: [String: String]) -> (canonical: String, signed: String) {
        let normalized = headers
            .map { (key: $0.key.lowercased(), value: normalizeHeaderValue($0.value)) }
            .sorted { $0.key < $1.key }

        let canonical = normalized.map { "\($0.key):\($0.value)\n" }.joined()
        let signed = normalized.map { $0.key }.joined(separator: ";")
        return (canonical, signed)
    }

    static func normalizeHeaderValue(_ value: String) -> String {
        value
            .split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" })
            .joined(separator: " ")
    }

    // MARK: - Signing

    public static func deriveSigningKey(
        secretAccessKey: String,
        dateStamp: String,
        region: String,
        service: String
    ) -> [UInt8] {
        let kDate = HMACSHA256.authenticate(
            key: Array(("AWS4" + secretAccessKey).utf8),
            data: Array(dateStamp.utf8)
        )
        let kRegion = HMACSHA256.authenticate(key: kDate, data: Array(region.utf8))
        let kService = HMACSHA256.authenticate(key: kRegion, data: Array(service.utf8))
        return HMACSHA256.authenticate(key: kService, data: Array("aws4_request".utf8))
    }

    public static func canonicalRequest(_ request: SignableRequest) -> String {
        let canonicalPathValue = request.path.isEmpty ? "/" : request.path
        let headerResult = canonicalHeaders(request.headers)
        return [
            request.method.uppercased(),
            canonicalPathValue,
            canonicalQueryString(request.query),
            headerResult.canonical,
            headerResult.signed,
            request.payloadHash
        ].joined(separator: "\n")
    }

    public static func stringToSign(
        canonicalRequest: String,
        amzDate: String,
        scope: String
    ) -> String {
        [
            algorithm,
            amzDate,
            scope,
            Hex.encode(SHA256.hash(Array(canonicalRequest.utf8)))
        ].joined(separator: "\n")
    }

    /// Returns the full header set to send. Merge into your request headers.
    public static func signedHeaders(
        request: SignableRequest,
        credentials: Credentials,
        region: String,
        service: String,
        date: Date
    ) -> [String: String] {
        let (amzDate, dateStamp) = timestamp(date)

        var headers = request.headers
        headers["host"] = request.host
        headers["x-amz-date"] = amzDate
        headers["x-amz-content-sha256"] = request.payloadHash
        if let token = credentials.sessionToken, !token.isEmpty {
            headers["x-amz-security-token"] = token
        }

        var effective = request
        effective.headers = headers

        let scope = "\(dateStamp)/\(region)/\(service)/aws4_request"
        let canonical = canonicalRequest(effective)
        let toSign = stringToSign(canonicalRequest: canonical, amzDate: amzDate, scope: scope)
        let signingKey = deriveSigningKey(
            secretAccessKey: credentials.secretAccessKey,
            dateStamp: dateStamp,
            region: region,
            service: service
        )
        let signature = Hex.encode(
            HMACSHA256.authenticate(key: signingKey, data: Array(toSign.utf8))
        )
        let signedHeaderNames = canonicalHeaders(headers).signed
        let credential = "\(credentials.accessKeyID)/\(scope)"

        headers["Authorization"] =
            "\(algorithm) Credential=\(credential), SignedHeaders=\(signedHeaderNames), Signature=\(signature)"
        return headers
    }

    /// Query-string signing for shareable, expiring URLs (`X-Amz-Signature`).
    public static func presignedURL(
        request: SignableRequest,
        credentials: Credentials,
        region: String,
        service: String,
        date: Date,
        expiresIn: Int
    ) -> URL? {
        precondition(expiresIn > 0 && expiresIn <= 604_800, "SigV4 expiry must be 1..604800 seconds")
        let (amzDate, dateStamp) = timestamp(date)
        let scope = "\(dateStamp)/\(region)/\(service)/aws4_request"

        var query = request.query
        query.append(("X-Amz-Algorithm", algorithm))
        query.append(("X-Amz-Credential", "\(credentials.accessKeyID)/\(scope)"))
        query.append(("X-Amz-Date", amzDate))
        query.append(("X-Amz-Expires", String(expiresIn)))
        query.append(("X-Amz-SignedHeaders", "host"))
        if let token = credentials.sessionToken, !token.isEmpty {
            query.append(("X-Amz-Security-Token", token))
        }

        // For presigned URLs the payload marker participates as a query param
        // on S3; R2 accepts UNSIGNED-PAYLOAD through the header form only, so
        // the canonical payload here stays UNSIGNED-PAYLOAD.
        var effective = request
        effective.headers = ["host": request.host]
        effective.query = query
        effective.payloadHash = unsignedPayload

        let canonical = canonicalRequest(effective)
        let toSign = stringToSign(canonicalRequest: canonical, amzDate: amzDate, scope: scope)
        let signingKey = deriveSigningKey(
            secretAccessKey: credentials.secretAccessKey,
            dateStamp: dateStamp,
            region: region,
            service: service
        )
        let signature = Hex.encode(
            HMACSHA256.authenticate(key: signingKey, data: Array(toSign.utf8))
        )

        let queryString = canonicalQueryString(query) + "&X-Amz-Signature=" + signature
        var components = URLComponents()
        components.scheme = "https"
        components.host = request.host
        components.percentEncodedPath = request.path.isEmpty ? "/" : request.path
        components.percentEncodedQuery = queryString
        return components.url
    }
}
