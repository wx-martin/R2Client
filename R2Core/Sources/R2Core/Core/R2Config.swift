import Foundation

/// How requests authenticate against storage.
public enum AuthMode: String, Codable, Sendable, CaseIterable {
    /// Access Key + Secret, signed locally with SigV4, straight to R2.
    case s3Credentials
    /// A short-lived API key against your own proxy, which signs or forwards
    /// the request to R2. No S3 secret ever reaches the device.
    case apiKey

    public var displayName: String {
        switch self {
        case .s3Credentials: return "S3 密钥"
        case .apiKey: return "API Key"
        }
    }

    public var detail: String {
        switch self {
        case .s3Credentials: return "本机用 Access Key / Secret 生成 SigV4 签名，直连 R2。"
        case .apiKey: return "请求发往你的代理服务，由服务端签名转发。"
        }
    }
}

/// Where the API key travels. Different proxies expect different conventions.
public enum APIKeyHeaderStyle: String, Codable, Sendable, CaseIterable {
    case bearer
    case xApiKey
    case xOriginApiKey

    public var displayName: String {
        switch self {
        case .bearer: return "Authorization: Bearer"
        case .xApiKey: return "X-API-Key"
        case .xOriginApiKey: return "X-Origin-Api-Key"
        }
    }

    public var headerName: String {
        switch self {
        case .bearer: return "Authorization"
        case .xApiKey: return "X-API-Key"
        case .xOriginApiKey: return "X-Origin-Api-Key"
        }
    }

    public func headerValue(key: String) -> String {
        self == .bearer ? "Bearer \(key)" : key
    }
}

/// Connection settings plus credentials. The app persists these to SQLite;
/// nothing here is compiled into the binary.
public struct R2Config: Codable, Sendable, Equatable {
    public var accountID: String
    public var bucket: String
    public var region: String
    public var accessKeyID: String
    public var secretAccessKey: String
    public var sessionToken: String?
    /// Override endpoint. Required in API key mode (points at your proxy).
    public var endpoint: String?
    public var authMode: AuthMode
    public var apiKey: String?
    public var apiKeyHeader: APIKeyHeaderStyle

    public init(
        accountID: String = "",
        bucket: String,
        region: String = "auto",
        accessKeyID: String = "",
        secretAccessKey: String = "",
        sessionToken: String? = nil,
        endpoint: String? = nil,
        authMode: AuthMode = .s3Credentials,
        apiKey: String? = nil,
        apiKeyHeader: APIKeyHeaderStyle = .bearer
    ) {
        self.accountID = accountID
        self.bucket = bucket
        self.region = region
        self.accessKeyID = accessKeyID
        self.secretAccessKey = secretAccessKey
        self.sessionToken = sessionToken
        self.endpoint = endpoint
        self.authMode = authMode
        self.apiKey = apiKey
        self.apiKeyHeader = apiKeyHeader
    }

    // MARK: - Codable (tolerant of records written by older builds)

    enum CodingKeys: String, CodingKey {
        case accountID
        case bucket
        case region
        case accessKeyID
        case secretAccessKey
        case sessionToken
        case endpoint
        case authMode
        case apiKey
        case apiKeyHeader
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        accountID = try container.decodeIfPresent(String.self, forKey: .accountID) ?? ""
        bucket = try container.decodeIfPresent(String.self, forKey: .bucket) ?? ""
        region = try container.decodeIfPresent(String.self, forKey: .region) ?? "auto"
        accessKeyID = try container.decodeIfPresent(String.self, forKey: .accessKeyID) ?? ""
        secretAccessKey = try container.decodeIfPresent(String.self, forKey: .secretAccessKey) ?? ""
        sessionToken = try container.decodeIfPresent(String.self, forKey: .sessionToken)
        endpoint = try container.decodeIfPresent(String.self, forKey: .endpoint)
        authMode = try container.decodeIfPresent(AuthMode.self, forKey: .authMode) ?? .s3Credentials
        apiKey = try container.decodeIfPresent(String.self, forKey: .apiKey)
        apiKeyHeader = try container.decodeIfPresent(APIKeyHeaderStyle.self, forKey: .apiKeyHeader) ?? .bearer
    }

    // MARK: - Derived

    public var isAPIKeyMode: Bool { authMode == .apiKey }

    public var credentials: SigV4.Credentials {
        SigV4.Credentials(
            accessKeyID: accessKeyID,
            secretAccessKey: secretAccessKey,
            sessionToken: sessionToken
        )
    }

    /// Base endpoint without bucket path.
    ///
    /// In S3 mode R2 defaults to path-style addressing under the account host.
    /// In API key mode the endpoint must be set explicitly: it is your proxy,
    /// which is expected to speak the same S3-shaped paths.
    public var resolvedEndpoint: URL? {
        if let endpoint, !endpoint.isEmpty {
            let trimmed = endpoint.hasSuffix("/") ? String(endpoint.dropLast()) : endpoint
            return URL(string: trimmed)
        }
        guard authMode == .s3Credentials, !accountID.isEmpty else { return nil }
        return URL(string: "https://\(accountID).r2.cloudflarestorage.com")
    }

    public var host: String? {
        resolvedEndpoint?.host
    }

    public var bucketPathPrefix: String {
        "/" + bucket
    }

    public func validate() throws {
        guard !bucket.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw R2Error.invalidConfiguration("Bucket 不能为空")
        }

        switch authMode {
        case .s3Credentials:
            guard !accessKeyID.trimmingCharacters(in: .whitespaces).isEmpty else {
                throw R2Error.invalidConfiguration("Access Key ID 不能为空")
            }
            guard !secretAccessKey.isEmpty else {
                throw R2Error.invalidConfiguration("Secret Access Key 不能为空")
            }
            guard resolvedEndpoint != nil else {
                throw R2Error.invalidConfiguration("Account ID 或 Endpoint 无效")
            }
        case .apiKey:
            guard let apiKey, !apiKey.trimmingCharacters(in: .whitespaces).isEmpty else {
                throw R2Error.invalidConfiguration("API Key 不能为空")
            }
            guard resolvedEndpoint != nil else {
                throw R2Error.invalidConfiguration("API Key 模式必须填写代理服务地址")
            }
        }
    }
}

/// Tunables surfaced in Settings. Persisted with the credentials row.
public struct TransferSettings: Codable, Sendable, Equatable {
    public var partSize: Int64
    public var downloadChunkSize: Int64
    public var concurrency: Int
    public var multipartThreshold: Int64

    public init(
        partSize: Int64 = 8 * 1024 * 1024,
        downloadChunkSize: Int64 = 8 * 1024 * 1024,
        concurrency: Int = 4,
        multipartThreshold: Int64 = 16 * 1024 * 1024
    ) {
        self.partSize = partSize
        self.downloadChunkSize = downloadChunkSize
        self.concurrency = concurrency
        self.multipartThreshold = multipartThreshold
    }

    public static let `default` = TransferSettings()

    public var normalized: TransferSettings {
        var copy = self
        copy.partSize = Planner.clampPartSize(partSize)
        copy.downloadChunkSize = max(1 * 1024 * 1024, downloadChunkSize)
        copy.concurrency = min(8, max(1, concurrency))
        copy.multipartThreshold = max(Planner.minPartSize, multipartThreshold)
        return copy
    }
}
