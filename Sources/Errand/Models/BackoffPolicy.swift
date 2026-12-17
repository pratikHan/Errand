/// How long to wait before retrying work, and when to give up.
///
/// Delays grow linearly (`initial × attempt`) or exponentially (`initial × 2^(attempt − 1)`),
/// are capped at ``maxDelay``, and get random jitter so many retries don't fire at once.
///
/// ```swift
/// let policy = BackoffPolicy.exponential(initialDelay: .seconds(30), maxAttempts: 5)
/// policy.baseDelay(forAttempt: 3) // 120 seconds
/// ```
public struct BackoffPolicy: Sendable, Hashable, Codable {
    /// How the delay grows with each attempt.
    public enum Strategy: String, Sendable, Hashable, Codable {
        /// `initialDelay × attempt`.
        case linear
        /// `initialDelay × 2^(attempt − 1)`.
        case exponential
    }

    /// How the delay grows.
    public let strategy: Strategy
    /// The delay after the first failed attempt. At least zero.
    public let initialDelay: Duration
    /// The longest delay. At least ``initialDelay``.
    public let maxDelay: Duration
    /// The random spread as a fraction of the delay, in `0...1`. `0.1` means ±10%.
    public let jitter: Double
    /// The most runs allowed in total, or `nil` for no limit. At least 1.
    public let maxAttempts: Int?
    /// The longest time since enqueue during which retries are allowed, or `nil` for no limit.
    public let maxAge: Duration?

    /// The policy used when a request doesn't specify one: exponential from 30 seconds, capped at 5 hours, ±10% jitter, no attempt or age limit.
    public static let `default` = BackoffPolicy.exponential(initialDelay: .seconds(30))

    /// Creates a policy. Out-of-range values are clamped to the documented ranges.
    public init(
        strategy: Strategy,
        initialDelay: Duration,
        maxDelay: Duration = .seconds(5 * 60 * 60),
        jitter: Double = 0.1,
        maxAttempts: Int? = nil,
        maxAge: Duration? = nil
    ) {
        self.strategy = strategy
        self.initialDelay = max(initialDelay, .zero)
        self.maxDelay = max(maxDelay, self.initialDelay)
        self.jitter = jitter.isNaN ? 0 : min(max(jitter, 0), 1)
        self.maxAttempts = maxAttempts.map { max($0, 1) }
        self.maxAge = maxAge.map { max($0, .zero) }
    }

    /// A policy whose delay grows linearly.
    public static func linear(
        initialDelay: Duration,
        maxDelay: Duration = .seconds(5 * 60 * 60),
        jitter: Double = 0.1,
        maxAttempts: Int? = nil,
        maxAge: Duration? = nil
    ) -> BackoffPolicy {
        BackoffPolicy(
            strategy: .linear, initialDelay: initialDelay, maxDelay: maxDelay,
            jitter: jitter, maxAttempts: maxAttempts, maxAge: maxAge
        )
    }

    /// A policy whose delay doubles each attempt.
    public static func exponential(
        initialDelay: Duration,
        maxDelay: Duration = .seconds(5 * 60 * 60),
        jitter: Double = 0.1,
        maxAttempts: Int? = nil,
        maxAge: Duration? = nil
    ) -> BackoffPolicy {
        BackoffPolicy(
            strategy: .exponential, initialDelay: initialDelay, maxDelay: maxDelay,
            jitter: jitter, maxAttempts: maxAttempts, maxAge: maxAge
        )
    }

    /// The delay before the next run after `attempt` failed runs, without jitter.
    ///
    /// - Parameter attempt: How many runs have failed so far, starting at 1. Smaller values count as 1.
    public func baseDelay(forAttempt attempt: Int) -> Duration {
        let attempt = max(attempt, 1)
        let initial = initialDelay.seconds
        let raw: Double = switch strategy {
        case .linear: initial * Double(attempt)
        // pow() reaches +infinity for huge attempts; min() below clamps it.
        case .exponential: initial * pow2(attempt - 1)
        }
        return .seconds(min(raw, maxDelay.seconds))
    }

    /// The delay before the next run after `attempt` failed runs, with jitter.
    ///
    /// The result stays within `0...maxDelay`.
    ///
    /// - Parameters:
    ///   - attempt: How many runs have failed so far, starting at 1.
    ///   - generator: The source of randomness. Pass a seeded generator in tests.
    public func delay(forAttempt attempt: Int, using generator: inout some RandomNumberGenerator) -> Duration {
        let base = baseDelay(forAttempt: attempt).seconds
        guard jitter > 0, base > 0 else { return .seconds(base) }
        let factor = 1 + Double.random(in: -jitter...jitter, using: &generator)
        return .seconds(min(max(base * factor, 0), maxDelay.seconds))
    }

    /// The delay before the next run after `attempt` failed runs, with system-random jitter.
    public func delay(forAttempt attempt: Int) -> Duration {
        var generator = SystemRandomNumberGenerator()
        return delay(forAttempt: attempt, using: &generator)
    }

    /// Whether another run is allowed.
    ///
    /// - Parameters:
    ///   - attempt: How many runs have happened so far.
    ///   - age: How long ago the work was first enqueued.
    public func allowsRetry(afterAttempt attempt: Int, age: Duration) -> Bool {
        if let maxAttempts, attempt >= maxAttempts { return false }
        if let maxAge, age >= maxAge { return false }
        return true
    }
}

private func pow2(_ exponent: Int) -> Double {
    // Beyond 2^1024 a Double is +infinity anyway.
    exponent >= 1024 ? .infinity : Double(sign: .plus, exponent: exponent, significand: 1)
}

extension Duration {
    /// The duration in seconds, as a `Double`.
    var seconds: Double {
        let (seconds, attoseconds) = components
        return Double(seconds) + Double(attoseconds) * 1e-18
    }
}
