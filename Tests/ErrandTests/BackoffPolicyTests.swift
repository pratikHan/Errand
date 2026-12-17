import Testing
@testable import Errand

/// A deterministic generator (SplitMix64) so jitter tests are repeatable.
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Suite struct BackoffPolicyTests {
    @Test func linearGrowsByInitialDelay() {
        let policy = BackoffPolicy.linear(initialDelay: .seconds(10), jitter: 0)
        #expect((1...4).map(policy.baseDelay(forAttempt:)) == [.seconds(10), .seconds(20), .seconds(30), .seconds(40)])
    }

    @Test func exponentialDoubles() {
        let policy = BackoffPolicy.exponential(initialDelay: .seconds(30), jitter: 0)
        #expect((1...4).map(policy.baseDelay(forAttempt:)) == [.seconds(30), .seconds(60), .seconds(120), .seconds(240)])
    }

    @Test func attemptsBelowOneCountAsOne() {
        let policy = BackoffPolicy.exponential(initialDelay: .seconds(30))
        #expect(policy.baseDelay(forAttempt: 0) == .seconds(30))
        #expect(policy.baseDelay(forAttempt: -5) == .seconds(30))
    }

    @Test(arguments: [BackoffPolicy.Strategy.linear, .exponential])
    func cappedAtMaxDelayEvenForHugeAttempts(strategy: BackoffPolicy.Strategy) {
        let policy = BackoffPolicy(strategy: strategy, initialDelay: .seconds(30), maxDelay: .seconds(600))
        #expect(policy.baseDelay(forAttempt: 1_000) == .seconds(600))
        #expect(policy.baseDelay(forAttempt: .max) == .seconds(600))
    }

    @Test func jitterStaysWithinBoundsAndVaries() {
        let policy = BackoffPolicy.exponential(initialDelay: .seconds(100), jitter: 0.2)
        var generator = SeededGenerator(state: 42)
        let delays = (0..<500).map { _ in policy.delay(forAttempt: 1, using: &generator) }
        #expect(delays.allSatisfy { $0 >= .seconds(80) && $0 <= .seconds(120) })
        #expect(Set(delays).count > 1)
    }

    @Test func jitterNeverExceedsMaxDelay() {
        let policy = BackoffPolicy.exponential(initialDelay: .seconds(100), maxDelay: .seconds(100), jitter: 1)
        var generator = SeededGenerator(state: 7)
        for _ in 0..<500 {
            let delay = policy.delay(forAttempt: 5, using: &generator)
            #expect(delay >= .zero && delay <= .seconds(100))
        }
    }

    @Test func sameSeedSameDelays() {
        let policy = BackoffPolicy.default
        var a = SeededGenerator(state: 1), b = SeededGenerator(state: 1)
        #expect((1...10).map { policy.delay(forAttempt: $0, using: &a) } == (1...10).map { policy.delay(forAttempt: $0, using: &b) })
    }

    @Test func zeroJitterIsExact() {
        let policy = BackoffPolicy.linear(initialDelay: .seconds(5), jitter: 0)
        var generator = SeededGenerator(state: 3)
        #expect(policy.delay(forAttempt: 3, using: &generator) == .seconds(15))
    }

    @Test func clampsOutOfRangeValues() {
        let policy = BackoffPolicy(
            strategy: .linear, initialDelay: .seconds(-5), maxDelay: .seconds(-1),
            jitter: 7, maxAttempts: 0, maxAge: .seconds(-3)
        )
        #expect(policy.initialDelay == .zero)
        #expect(policy.maxDelay == .zero)
        #expect(policy.jitter == 1)
        #expect(policy.maxAttempts == 1)
        #expect(policy.maxAge == .zero)
        #expect(BackoffPolicy.linear(initialDelay: .seconds(1), jitter: .nan).jitter == 0)
    }

    @Test func maxAttemptsLimitsRetries() {
        let policy = BackoffPolicy.exponential(initialDelay: .seconds(1), maxAttempts: 3)
        #expect(policy.allowsRetry(afterAttempt: 1, age: .zero))
        #expect(policy.allowsRetry(afterAttempt: 2, age: .zero))
        #expect(!policy.allowsRetry(afterAttempt: 3, age: .zero))
    }

    @Test func maxAgeLimitsRetries() {
        let policy = BackoffPolicy.exponential(initialDelay: .seconds(1), maxAge: .seconds(3600))
        #expect(policy.allowsRetry(afterAttempt: 50, age: .seconds(3599)))
        #expect(!policy.allowsRetry(afterAttempt: 1, age: .seconds(3600)))
    }

    @Test func defaultPolicy() {
        let policy = BackoffPolicy.default
        #expect(policy.strategy == .exponential)
        #expect(policy.initialDelay == .seconds(30))
        #expect(policy.maxDelay == .seconds(5 * 60 * 60))
        #expect(policy.jitter == 0.1)
        #expect(policy.allowsRetry(afterAttempt: 10_000, age: .seconds(1_000_000)))
    }
}
