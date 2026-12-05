import XCTest
@testable import R2Core

final class RetryPolicyTests: XCTestCase {
    private let policy = RetryPolicy(maxAttempts: 4, baseDelay: 0.5, maxDelay: 8, multiplier: 2)

    func testFirstAttemptHasNoDelay() {
        XCTAssertEqual(policy.delay(forAttempt: 1, random: 1), 0)
    }

    func testExponentialSchedule() {
        XCTAssertEqual(policy.delay(forAttempt: 2, random: 1), 1, accuracy: 0.0001)
        XCTAssertEqual(policy.delay(forAttempt: 3, random: 1), 2, accuracy: 0.0001)
        XCTAssertEqual(policy.delay(forAttempt: 4, random: 1), 4, accuracy: 0.0001)
        XCTAssertEqual(policy.delay(forAttempt: 6, random: 1), 8, accuracy: 0.0001, "capped")
    }

    func testJitterScalesDown() {
        XCTAssertEqual(policy.delay(forAttempt: 3, random: 0), 0, accuracy: 0.0001)
        XCTAssertEqual(policy.delay(forAttempt: 3, random: 0.5), 1, accuracy: 0.0001)
    }

    func testRetryabilityMatrix() {
        XCTAssertTrue(policy.shouldRetry(attempt: 1, error: R2Error.http(status: 500, code: nil, message: "")))
        XCTAssertTrue(policy.shouldRetry(attempt: 1, error: R2Error.http(status: 503, code: nil, message: "")))
        XCTAssertTrue(policy.shouldRetry(attempt: 1, error: R2Error.http(status: 429, code: nil, message: "")))
        XCTAssertTrue(policy.shouldRetry(attempt: 1, error: R2Error.http(status: 408, code: nil, message: "")))
        XCTAssertFalse(policy.shouldRetry(attempt: 1, error: R2Error.http(status: 404, code: nil, message: "")))
        XCTAssertFalse(policy.shouldRetry(attempt: 1, error: R2Error.http(status: 403, code: nil, message: "")))
        XCTAssertFalse(policy.shouldRetry(attempt: 1, error: R2Error.checksumMismatch(expected: "a", actual: "b")))
    }

    func testStopsAtMaxAttempts() {
        XCTAssertFalse(policy.shouldRetry(attempt: 4, error: R2Error.http(status: 500, code: nil, message: "")))
        XCTAssertTrue(policy.shouldRetry(attempt: 3, error: R2Error.http(status: 500, code: nil, message: "")))
    }

    func testCancellationIsNeverRetried() {
        XCTAssertFalse(policy.shouldRetry(attempt: 1, error: R2Error.cancelled))
    }

    func testRetrierSucceedsAfterTransientFailures() async throws {
        let counter = Counter()
        let retrier = Retrier(
            policy: RetryPolicy(maxAttempts: 4, baseDelay: 0, maxDelay: 0, multiplier: 1),
            sleeper: { _ in },
            random: { 1 }
        )

        let value = try await retrier.run { attempt in
            let current = counter.increment()
            if current < 3 {
                throw R2Error.http(status: 500, code: nil, message: "transient")
            }
            return attempt
        }
        XCTAssertEqual(value, 3)
        XCTAssertEqual(counter.value, 3)
    }

    func testRetrierGivesUpOnPermanentError() async {
        let retrier = Retrier(
            policy: RetryPolicy(maxAttempts: 5, baseDelay: 0, maxDelay: 0, multiplier: 1),
            sleeper: { _ in },
            random: { 1 }
        )
        do {
            try await retrier.run { _ async throws -> Void in
                throw R2Error.http(status: 403, code: "AccessDenied", message: "no")
            }
            XCTFail("expected throw")
        } catch let error as R2Error {
            XCTAssertTrue(error.isAuthFailure)
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }
}

final class Counter: @unchecked Sendable {
    private var storage = 0
    private let lock = NSLock()

    var value: Int {
        lock.lock(); defer { lock.unlock() }
        return storage
    }

    @discardableResult
    func increment() -> Int {
        lock.lock(); defer { lock.unlock() }
        storage += 1
        return storage
    }
}
