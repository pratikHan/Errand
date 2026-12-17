/// Maps worker names to factories, so persisted work can find its ``Worker`` after a relaunch.
///
/// Closures can't be saved to disk, so work stores only its worker's ``Worker/name``.
/// Register every worker at launch, before any work runs.
///
/// ```swift
/// var registry = WorkerRegistry()
/// try registry.register { CompressPhoto() }
/// try registry.register { UploadPhoto(session: .shared) }   // inject dependencies
/// ```
public struct WorkerRegistry: Sendable {
    private var factories: [String: @Sendable () -> any Worker] = [:]

    /// Creates an empty registry.
    public init() {}

    /// Registers a factory that creates a `W` for each run.
    ///
    /// - Throws: ``WorkerRegistryError/duplicateName(_:)`` if a worker with the same name is already registered.
    public mutating func register<W: Worker>(_ factory: @escaping @Sendable () -> W) throws(WorkerRegistryError) {
        guard factories[W.name] == nil else { throw .duplicateName(W.name) }
        factories[W.name] = factory
    }

    /// The names of all registered workers.
    public var names: Set<String> { Set(factories.keys) }

    /// Creates a new worker for `name`, or returns `nil` if none is registered.
    public func makeWorker(named name: String) -> (any Worker)? {
        factories[name]?()
    }
}

/// An error from ``WorkerRegistry``.
public enum WorkerRegistryError: Error, Sendable, Hashable {
    /// Two worker types share this name.
    case duplicateName(String)
}
