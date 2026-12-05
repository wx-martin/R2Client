import Foundation

public enum TransferKind: String, Codable, Sendable, CaseIterable {
    case upload
    case download
}

public enum TransferState: String, Codable, Sendable, CaseIterable {
    case queued
    case running
    case paused
    case failed
    case completed
    case cancelled

    public var isActive: Bool {
        self == .queued || self == .running
    }

    public var isTerminal: Bool {
        self == .completed || self == .cancelled
    }
}

/// One completed multipart part. `etag` keeps the server value including quotes.
public struct PartRecord: Codable, Sendable, Equatable, Hashable {
    public var partNumber: Int
    public var etag: String
    public var size: Int64

    public init(partNumber: Int, etag: String, size: Int64) {
        self.partNumber = partNumber
        self.etag = etag
        self.size = size
    }
}

/// One download range. `received` is how many bytes of it are already on disk.
public struct ChunkRecord: Codable, Sendable, Equatable, Hashable {
    public var index: Int
    public var offset: Int64
    public var length: Int64
    public var received: Int64

    public init(index: Int, offset: Int64, length: Int64, received: Int64 = 0) {
        self.index = index
        self.offset = offset
        self.length = length
        self.received = received
    }

    public var remaining: Int64 { max(0, length - received) }
    public var isComplete: Bool { received >= length }
    public var nextOffset: Int64 { offset + received }
}

/// Persisted transfer row. One model drives uploads and downloads so the UI
/// and the store stay simple.
public struct TransferJob: Identifiable, Codable, Sendable, Equatable, Hashable {
    public var id: UUID
    public var kind: TransferKind
    public var bucket: String
    public var objectKey: String
    public var localPath: String
    public var contentType: String
    public var totalBytes: Int64
    public var transferredBytes: Int64
    public var state: TransferState
    public var createdAt: Date
    public var updatedAt: Date
    public var errorMessage: String?
    public var displayName: String

    // Upload-only multipart resume state.
    public var uploadID: String?
    public var partSize: Int64
    public var parts: [PartRecord]

    // Download-only resume state.
    public var chunks: [ChunkRecord]
    public var remoteETag: String?
    public var remoteSize: Int64

    public init(
        id: UUID = UUID(),
        kind: TransferKind,
        bucket: String,
        objectKey: String,
        localPath: String,
        contentType: String = "application/octet-stream",
        totalBytes: Int64 = 0,
        transferredBytes: Int64 = 0,
        state: TransferState = .queued,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        errorMessage: String? = nil,
        displayName: String? = nil,
        uploadID: String? = nil,
        partSize: Int64 = 8 * 1024 * 1024,
        parts: [PartRecord] = [],
        chunks: [ChunkRecord] = [],
        remoteETag: String? = nil,
        remoteSize: Int64 = 0
    ) {
        self.id = id
        self.kind = kind
        self.bucket = bucket
        self.objectKey = objectKey
        self.localPath = localPath
        self.contentType = contentType
        self.totalBytes = totalBytes
        self.transferredBytes = transferredBytes
        self.state = state
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.errorMessage = errorMessage
        self.displayName = displayName ?? (objectKey as NSString).lastPathComponent
        self.uploadID = uploadID
        self.partSize = partSize
        self.parts = parts
        self.chunks = chunks
        self.remoteETag = remoteETag
        self.remoteSize = remoteSize
    }

    public var progress: Double {
        guard totalBytes > 0 else { return state == .completed ? 1 : 0 }
        return min(1, max(0, Double(transferredBytes) / Double(totalBytes)))
    }

    public var isResumable: Bool {
        kind == .upload ? uploadID != nil : !chunks.isEmpty
    }
}

/// Result of a `listObjectsV2` page.
public struct RemoteObject: Identifiable, Codable, Sendable, Equatable, Hashable {
    public var key: String
    public var size: Int64
    public var lastModified: Date?
    public var etag: String?
    public var isPrefix: Bool

    public var id: String { key }

    public init(
        key: String,
        size: Int64 = 0,
        lastModified: Date? = nil,
        etag: String? = nil,
        isPrefix: Bool = false
    ) {
        self.key = key
        self.size = size
        self.lastModified = lastModified
        self.etag = etag
        self.isPrefix = isPrefix
    }
}

public struct ObjectListing: Sendable, Equatable {
    public var objects: [RemoteObject]
    public var prefixes: [String]
    public var nextContinuationToken: String?
    public var isTruncated: Bool

    public init(
        objects: [RemoteObject] = [],
        prefixes: [String] = [],
        nextContinuationToken: String? = nil,
        isTruncated: Bool = false
    ) {
        self.objects = objects
        self.prefixes = prefixes
        self.nextContinuationToken = nextContinuationToken
        self.isTruncated = isTruncated
    }
}

public struct ObjectHead: Sendable, Equatable {
    public var key: String
    public var size: Int64
    public var etag: String?
    public var contentType: String?
    public var lastModified: Date?
    public var acceptsRanges: Bool

    public init(
        key: String,
        size: Int64,
        etag: String? = nil,
        contentType: String? = nil,
        lastModified: Date? = nil,
        acceptsRanges: Bool = true
    ) {
        self.key = key
        self.size = size
        self.etag = etag
        self.contentType = contentType
        self.lastModified = lastModified
        self.acceptsRanges = acceptsRanges
    }
}
