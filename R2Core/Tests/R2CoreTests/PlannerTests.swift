import XCTest
@testable import R2Core

final class PlannerTests: XCTestCase {
    private let mb: Int64 = 1024 * 1024

    func testEmptyInputProducesNoParts() {
        let plan = Planner.plan(totalBytes: 0, preferredPartSize: 8 * mb)
        XCTAssertTrue(plan.parts.isEmpty)
        XCTAssertEqual(plan.totalBytes, 0)
    }

    func testPartSizeIsClampedToS3Minimum() {
        XCTAssertEqual(Planner.clampPartSize(1 * mb), 5 * mb)
        XCTAssertEqual(Planner.clampPartSize(8 * mb), 8 * mb)
        XCTAssertEqual(Planner.clampPartSize(2048 * mb), 512 * mb)
    }

    func testPlanCoversFileExactlyWithRemainder() {
        let plan = Planner.plan(totalBytes: 25 * mb, preferredPartSize: 8 * mb)
        XCTAssertEqual(plan.parts.count, 4)
        XCTAssertEqual(plan.parts.map(\.offset), [0, 8 * mb, 16 * mb, 24 * mb])
        XCTAssertEqual(plan.parts.map(\.length), [8 * mb, 8 * mb, 8 * mb, 1 * mb])
        XCTAssertEqual(plan.parts.map(\.index), [1, 2, 3, 4])
        XCTAssertEqual(plan.parts.reduce(Int64(0)) { $0 + $1.length }, 25 * mb)
    }

    func testSinglePartWhenFileSmallerThanPartSize() {
        let plan = Planner.plan(totalBytes: 3 * mb, preferredPartSize: 8 * mb)
        XCTAssertEqual(plan.parts.count, 1)
        XCTAssertEqual(plan.parts[0].length, 3 * mb)
    }

    func testPartSizeGrowsToRespectMaximumPartCount() {
        // 10001 parts at 5 MiB would exceed the S3 limit, so the effective size
        // must be raised.
        let total = Int64(PlanerLimitProbe.partCount) * 5 * mb
        let plan = Planner.plan(totalBytes: total, preferredPartSize: 5 * mb)
        XCTAssertLessThanOrEqual(plan.parts.count, Planner.maxPartCount)
        XCTAssertGreaterThan(plan.partSize, 5 * mb)
    }

    func testMultipartThresholdBoundary() {
        XCTAssertFalse(Planner.shouldUseMultipart(totalBytes: 16 * mb, threshold: 16 * mb))
        XCTAssertTrue(Planner.shouldUseMultipart(totalBytes: 16 * mb + 1, threshold: 16 * mb))
    }

    func testDownloadChunksCoverFile() {
        let chunks = Planner.downloadChunks(totalBytes: 25 * mb, chunkSize: 8 * mb, existing: [])
        XCTAssertEqual(chunks.count, 4)
        XCTAssertEqual(chunks.map(\.offset), [0, 8 * mb, 16 * mb, 24 * mb])
        XCTAssertEqual(chunks.map(\.length), [8 * mb, 8 * mb, 8 * mb, 1 * mb])
        XCTAssertEqual(chunks.reduce(Int64(0)) { $0 + $1.length }, 25 * mb)
    }

    func testDownloadChunksPreservePartialProgress() {
        let existing = [
            ChunkRecord(index: 0, offset: 0, length: 8 * mb, received: 8 * mb),
            ChunkRecord(index: 1, offset: 8 * mb, length: 8 * mb, received: 3 * mb),
            ChunkRecord(index: 2, offset: 16 * mb, length: 8 * mb, received: 0)
        ]
        let chunks = Planner.downloadChunks(totalBytes: 24 * mb, chunkSize: 8 * mb, existing: existing)
        XCTAssertEqual(chunks.count, 3)
        XCTAssertEqual(chunks[0].received, 8 * mb)
        XCTAssertEqual(chunks[1].received, 3 * mb)
        XCTAssertEqual(Planner.completedBytes(chunks: chunks), 11 * mb)
    }

    func testDownloadChunksDropStaleLayoutWhenFileShrinks() {
        let existing = [
            ChunkRecord(index: 0, offset: 0, length: 8 * mb, received: 8 * mb),
            ChunkRecord(index: 1, offset: 8 * mb, length: 8 * mb, received: 4 * mb)
        ]
        // Remote file is now only 6 MiB; the old 8 MiB layout is invalid.
        let chunks = Planner.downloadChunks(totalBytes: 6 * mb, chunkSize: 4 * mb, existing: existing)
        XCTAssertEqual(chunks.reduce(Int64(0)) { $0 + $1.length }, 6 * mb)
        XCTAssertTrue(chunks.allSatisfy { $0.received == 0 })
    }

    func testCompletedBytesIgnoresOverflow() {
        let chunks = [ChunkRecord(index: 0, offset: 0, length: 10, received: 99)]
        XCTAssertEqual(Planner.completedBytes(chunks: chunks), 10)
    }

    func testNextMissingPart() {
        let plan = Planner.plan(totalBytes: 25 * mb, preferredPartSize: 8 * mb)
        XCTAssertEqual(Planner.nextMissingPart(planned: plan.parts, completedPartNumbers: [1])?.index, 2)
        XCTAssertNil(Planner.nextMissingPart(planned: plan.parts, completedPartNumbers: [1, 2, 3, 4]))
    }
}

private enum PlanerLimitProbe {
    static let partCount = Planner.maxPartCount + 1
}
