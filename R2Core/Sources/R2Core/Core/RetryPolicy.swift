import Foundation

/// Exponential backoff with full jitter, capped. Deterministic when a random
/// source is injected, which is what the tests rely on.
public struct RetryPolicy: Sendable, Equatable {
    public var maxAttempts: Int
    public var baseDelay: TimeInterval
    public var maxDelay: TimeInterval
    public var multiplier: Double

    public init(
        maxAttempts: Int = 4,
        baseDelay: TimeInterval = 0.5,
        maxDelay: TimeInterval = 8,
        multiplier: Double = 2
    ) {
        self.maxAttempts = max(1, maxAttempts)
        self.baseDelay = max(0, baseDelay)
        self.maxDelay = max(self.baseDelay, maxDelay)
        self.multiplier = max(1, multiplier)
    }

    public static let `default` = RetryPolicy()

    /// Delay before `attempt` (1-based). Uses full jitter: random in [0, cap].
    public func delay(forAttempt attempt: Int, random: Double) -> TimeInterval {
        guard attempt > 1 else { return 0 }
        let exponent = Double(attempt - 1)
        let raw = baseDelay * pow(multiplier, exponent)
        let capped = min(raw, maxDelay)
        return capped * min(max(random, 0), 1)
    }

    public func shouldRetry(attempt: Int, error: Error) -> Bool {
        guard attempt < maxAttempts else { return false }
        if let r2 = error as? R2Error {
            return r2.isRetryable
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled:
                return false
            case .timedOut, .networkConnectionLost, .notConnectedToInternet,
                 .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
                 .resourceUnavailable, .internationalRoamingOff,
                 .callIsActive, .dataNotAllowed:
                return true
            default:
                return false
            }
        }
        return true
    }
}

/// Executes an async operation with retries according to a policy.
public struct Retrier: Sendable {
    public var policy: RetryPolicy
    private let sleeper: @Sendable (TimeInterval) async throws -> Void
    private let random: @Sendable () -> Double
    private let onRetry: (@Sendable (Int, Error, TimeInterval) -> Void)?

    public init(
        policy: RetryPolicy = .default,
        sleeper: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        },
        random: @escaping @Sendable () -> Double = { Double.random(in: 0...1) },
        onRetry: (@Sendable (Int, Error, TimeInterval) -> Void)? = nil
    ) {
        self.policy = policy
        self.sleeper = sleeper
        self.random = random
        self.onRetry = onRetry
    }

    @discardableResult
    public func run<T>(_ operation: @Sendable (Int) async throws -> T) async throws -> T {
        var attempt = 1
        while true {
            do {
                return try await operation(attempt)
            } catch is CancellationError {
                throw R2Error.cancelled
            } catch {
                if Task.isCancelled { throw R2Error.cancelled }
                let retryable = policy.shouldRetry(attempt: attempt, error: error)
                guard retryable else { throw error }
                let delay = policy.delay(forAttempt: attempt + 1, random: random())
                onRetry?(attempt, error, delay)
                try await sleeper(delay)
                attempt += 1
            }
        }
    }
}
