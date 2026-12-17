/// Decides whether an error thrown by a ``Worker`` should be retried or should fail the work.
///
/// ```swift
/// let classifier = ErrorClassifier { error in
///     (error as? URLError)?.code == .badURL ? .fail : .retry
/// }
/// ```
public struct ErrorClassifier: Sendable {
    /// What to do with an error.
    public enum Disposition: Sendable, Hashable {
        /// Run again under the request's ``BackoffPolicy``.
        case retry
        /// Fail the work permanently.
        case fail
    }

    private let classify: @Sendable (any Error) -> Disposition

    /// Creates a classifier from a function.
    public init(_ classify: @escaping @Sendable (any Error) -> Disposition) {
        self.classify = classify
    }

    /// The disposition for `error`.
    public func disposition(for error: any Error) -> Disposition {
        classify(error)
    }

    /// Fails on `DecodingError` and `EncodingError` (bad data won't fix itself) and retries everything else.
    public static let `default` = ErrorClassifier { error in
        error is DecodingError || error is EncodingError ? .fail : .retry
    }
}
