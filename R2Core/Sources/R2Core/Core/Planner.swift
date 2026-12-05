import Foundation

/// One byte range of a transfer.
public struct PartSlice: Sendable, Equatable, Hashable {
    /// 1-based for S3 multipart part numbers.
    public var index: Int
    public var offset: Int64
    public var length: Int64

    public init(index: Int, offset: Int64, length: Int64) {
        self.index = index
        self.offset = offset
        self.length = length
    }
}

public struct TransferPlan: Sendable, Equatable {
    public var totalBytes: Int64
    public var partSize: Int64
    public var parts: [PartSlice]

    public init(totalBytes: Int64, partSize: Int64, parts: [PartSlice]) {
        self.totalBytes = totalBytes
        self.partSize = partSize
        self.parts = parts
    }
}

public enum Planner {
    /// S3/R2 hard floor for every part except the last one.
    public static let minPartSize: Int64 = 5 * 1024 * 1024
    public static let maxPartCount = 10_000
    public static let maxObjectSize: Int64 = 5 * 1024 * 1024 * 1024 * 1024

    /// Coerces a requested part size into the legal range.
    public static func clampPartSize(_ requested: Int64) -> Int64 {
        let floor = minPartSize
        let ceiling: Int64 = 512 * 1024 * 1024
        return min(ceiling, max(floor, requested))
    }

    /// Part size that keeps the part count under the S3 limit for this object.
    public static func effectivePartSize(totalBytes: Int64, preferred: Int64) -> Int64 {
        let clamped = clampPartSize(preferred)
        guard totalBytes > clamped else { return clamped }
        let needed = (totalBytes + Int64(maxPartCount) - 1) / Int64(maxPartCount)
        return max(clamped, roundUpToMiB(needed))
    }

    public static func plan(totalBytes: Int64, preferredPartSize: Int64) -> TransferPlan {
        guard totalBytes > 0 else {
            return TransferPlan(totalBytes: 0, partSize: clampPartSize(preferredPartSize), parts: [])
        }
        let partSize = effectivePartSize(totalBytes: totalBytes, preferred: preferredPartSize)
        var parts: [PartSlice] = []
        parts.reserveCapacity(Int((totalBytes + partSize - 1) / partSize))

        var offset: Int64 = 0
        // S3 part numbers are 1-based, so `index` *is* the part number and is
        // sent to R2 unchanged. Do not add 1 when forwarding it.
        var index = 1
        while offset < totalBytes {
            let length = min(partSize, totalBytes - offset)
            parts.append(PartSlice(index: index, offset: offset, length: length))
            offset += length
            index += 1
        }
        return TransferPlan(totalBytes: totalBytes, partSize: partSize, parts: parts)
    }

    public static func shouldUseMultipart(totalBytes: Int64, threshold: Int64) -> Bool {
        totalBytes > threshold
    }

    /// Ranges for a resumable download, preserving already-received bytes.
    ///
    /// Existing progress is only reused when the old layout still covers the
    /// current object exactly: same total size and contiguous chunks. Anything
    /// else (the object shrank, grew, or the layout is incomplete) is rebuilt
    /// from scratch so stale offsets can never be applied to new bytes.
    public static func downloadChunks(
        totalBytes: Int64,
        chunkSize: Int64,
        existing: [ChunkRecord]
    ) -> [ChunkRecord] {
        guard totalBytes > 0 else { return [] }
        let size = max(1 * 1024 * 1024, chunkSize)

        if !existing.isEmpty {
            let ordered = existing.sorted { $0.offset < $1.offset }
            let covered = ordered.reduce(Int64(0)) { max($0, $1.offset + $1.length) }
            var contiguous = true
            if ordered.count > 1 {
                for index in 1..<ordered.count {
                    let previousEnd = ordered[index - 1].offset + ordered[index - 1].length
                    if previousEnd != ordered[index].offset {
                        contiguous = false
                        break
                    }
                }
            }
            if covered == totalBytes && contiguous {
                return ordered.map { chunk in
                    var copy = chunk
                    copy.received = min(chunk.received, chunk.length)
                    return copy
                }
            }
        }

        var chunks: [ChunkRecord] = []
        var offset: Int64 = 0
        var index = 0
        while offset < totalBytes {
            let length = min(size, totalBytes - offset)
            chunks.append(ChunkRecord(index: index, offset: offset, length: length))
            offset += length
            index += 1
        }
        return chunks
    }

    public static func nextMissingPart(
        planned: [PartSlice],
        completedPartNumbers: Set<Int>
    ) -> PartSlice? {
        planned.first { !completedPartNumbers.contains($0.index) }
    }

    public static func completedBytes(chunks: [ChunkRecord]) -> Int64 {
        chunks.reduce(0) { $0 + min($1.received, $1.length) }
    }

    private static func roundUpToMiB(_ value: Int64) -> Int64 {
        let mib: Int64 = 1024 * 1024
        return ((value + mib - 1) / mib) * mib
    }
}
