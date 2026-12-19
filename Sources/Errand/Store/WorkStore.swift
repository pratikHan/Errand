import Foundation

/// An error from ``WorkStore``.
package enum WorkStoreError: Error, Sendable, Hashable {
    /// No record has this identifier.
    case notFound(WorkID)
    /// The database was written by a newer version of Errand.
    case unsupportedSchemaVersion(found: Int, supported: Int)
    /// A stored row can't be decoded.
    case corruptRecord(id: String, reason: String)
}

/// Durable storage for work, backed by SQLite.
///
/// Every method commits to disk before it returns, so anything the store has acknowledged
/// survives a crash, a kill or a power loss (WAL journal, `synchronous=FULL`).
/// Multi-row changes run in one transaction: they happen completely or not at all.
///
/// The store is clock-agnostic: callers pass the current time in, which keeps it easy to test.
package actor WorkStore {
    /// The schema version this build of Errand reads and writes.
    package static let schemaVersion = 1

    private let db: SQLiteConnection

    /// Ticks after every write, so observers can read again. Ticks a reader hasn't seen yet are merged into one.
    package nonisolated let changes = Broadcaster<Void>()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    /// Opens the store at `url`, creating the file and its directory if needed.
    ///
    /// - Throws: ``WorkStoreError/unsupportedSchemaVersion(found:supported:)`` if a newer Errand wrote the file,
    ///   or ``SQLiteError`` if it can't be opened (for example, it isn't a database).
    package init(url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        Self.allowAccessWhileLocked(directory)
        let db = try SQLiteConnection(path: url.path(percentEncoded: false))
        try Self.configure(db)
        Self.allowAccessWhileLocked(url)
        self.db = db
    }

    /// Opens a private, in-memory store. Its contents are lost when it's deallocated.
    package init() throws {
        let db = try SQLiteConnection(path: ":memory:")
        try Self.configure(db)
        self.db = db
    }

    // MARK: Writing

    /// Saves a new record.
    ///
    /// - Throws: ``SQLiteError`` if a record with the same ID already exists.
    package func insert(_ record: WorkRecord) throws {
        try insert([record])
    }

    /// Saves new records, and the dependencies between them, in one transaction.
    /// If any insert fails, none are saved.
    ///
    /// Insert prerequisites in the same call as, or before, the work that depends on them.
    package func insert(_ records: [WorkRecord], dependencies: [WorkDependency] = []) throws {
        defer { changes.send(()) }
        try db.transaction {
            try insertRows(records, dependencies: dependencies)
        }
    }

    /// Saves new work under a unique name, in one transaction, applying `policy` if unfinished
    /// work already has the name.
    ///
    /// - `keep`: nothing is saved.
    /// - `replace`: the existing unfinished work is cancelled (with everything that depends on it), then the new work is saved.
    /// - `append`: the new work's first stage is blocked until the existing unfinished leaves finish.
    ///
    /// - Returns: What happened, and the IDs this call cancelled directly. Any of those that are
    ///   running must also be stopped by the caller.
    /// - Throws: ``ErrandError/cannotAppendToPeriodicWork(_:)`` when appending after periodic work, which never finishes.
    package func insertUnique(
        _ records: [WorkRecord],
        dependencies: [WorkDependency],
        name: String,
        policy: ExistingWorkPolicy,
        at now: Date
    ) throws -> (outcome: UniqueWorkOutcome, cancelled: [WorkID]) {
        defer { changes.send(()) }
        return try db.transaction {
            let existing = try unfinishedRecords(uniqueName: name)
            guard !existing.isEmpty else {
                try insertRows(records, dependencies: dependencies)
                return (.enqueued, [])
            }
            switch policy {
            case .keep:
                return (.kept, [])
            case .replace:
                var cancelled: [WorkID] = []
                for record in existing {
                    // An earlier cancel in this loop may already have cascaded to it.
                    guard let current = try fetch(record.id), !current.state.isFinished else { continue }
                    try applyTransition(record.id, on: .cancel, at: now)
                    try resolveDependents(of: record.id, at: now)
                    cancelled.append(record.id)
                }
                try insertRows(records, dependencies: dependencies)
                return (.replaced, cancelled)
            case .append:
                let leaves = try unfinishedLeaves(uniqueName: name)
                if leaves.contains(where: \.request.isPeriodic) { throw ErrandError.cannotAppendToPeriodicWork(name) }
                let dependents = Set(dependencies.map(\.work))
                var records = records
                var dependencies = dependencies
                for index in records.indices where !dependents.contains(records[index].id) {
                    records[index].state = .blocked
                    records[index].nextRunAt = nil
                    for (position, leaf) in leaves.enumerated() {
                        dependencies.append(WorkDependency(work: records[index].id, prerequisite: leaf.id, position: position))
                    }
                }
                try insertRows(records, dependencies: dependencies)
                return (.appended, [])
            }
        }
    }

    private func insertRows(_ records: [WorkRecord], dependencies: [WorkDependency]) throws {
        let insertWork = try db.prepare("""
            INSERT INTO work (id, state, unique_name, request, run_attempt_count, progress, output,
                              enqueued_at, next_run_at, updated_at, finished_at, retry_count,
                              requires_network, requires_power, input, failure_policy)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """)
        let insertTag = try db.prepare("INSERT INTO work_tag (work_id, tag) VALUES (?, ?)")
        let insertDependency = try db.prepare(
            "INSERT INTO work_dependency (work_id, prerequisite_id, position) VALUES (?, ?, ?)"
        )
        for record in records {
            try insertWork.run(
                .text(record.id.description),
                .text(record.state.rawValue),
                .optionalText(record.uniqueName),
                .blob(try encoder.encode(record.request)),
                .integer(Int64(record.runAttemptCount)),
                .optionalBlob(record.progress?.bytes),
                .optionalBlob(record.output?.bytes),
                .date(record.enqueuedAt),
                .optionalDate(record.nextRunAt),
                .date(record.updatedAt),
                .optionalDate(record.finishedAt),
                .integer(Int64(record.retryCount)),
                .bool(record.request.constraints.requiresNetworkConnectivity),
                .bool(record.request.constraints.requiresExternalPower),
                .blob(record.input.bytes),
                .text(record.failurePolicy.rawValue)
            )
            for tag in record.request.tags {
                try insertTag.run(.text(record.id.description), .text(tag))
            }
        }
        for dependency in dependencies {
            try insertDependency.run(
                .text(dependency.work.description),
                .text(dependency.prerequisite.description),
                .integer(Int64(dependency.position))
            )
        }
    }

    /// Applies `event` to a record's state and saves it, together with any changes `update` makes.
    ///
    /// The new state comes from ``WorkState/next(on:)``, so invalid transitions are rejected
    /// and nothing is saved. `update` runs after the state changes; it can't change the state itself.
    /// The store keeps these rules, whatever `update` does:
    /// - `enqueued` work always has a `nextRunAt` (defaulting to `now`); other states never do.
    /// - Finished work gets `finishedAt = now`.
    ///
    /// Every transition is also appended to the record's ``history(for:)``.
    ///
    /// When work finishes, the work that depends on it is resolved in the same transaction:
    /// - a cancelled prerequisite cancels it;
    /// - a failed prerequisite fails it, unless its ``ChainFailurePolicy`` is `runDependents`;
    /// - once every prerequisite has finished, it's unblocked with its merged input (see ``WorkChain``),
    ///   due after its initial delay.
    /// Cancelling or failing work this way cascades down the chain.
    ///
    /// - Throws: ``WorkStoreError/notFound(_:)`` or ``WorkStateError/invalidTransition(from:event:)``.
    @discardableResult
    package func transition(
        _ id: WorkID,
        on event: WorkEvent,
        at now: Date,
        update: @Sendable (inout WorkRecord) -> Void = { _ in }
    ) throws -> WorkRecord {
        defer { changes.send(()) }
        return try db.transaction {
            let record = try applyTransition(id, on: event, at: now, update: update)
            if record.state.isFinished {
                try resolveDependents(of: id, at: now)
            }
            return record
        }
    }

    /// Changes one record's state, without resolving dependents. Call inside a transaction.
    @discardableResult
    private func applyTransition(
        _ id: WorkID,
        on event: WorkEvent,
        at now: Date,
        update: (inout WorkRecord) -> Void = { _ in }
    ) throws -> WorkRecord {
        guard var record = try fetch(id) else { throw WorkStoreError.notFound(id) }
        let from = record.state
        let to = try from.next(on: event)
        record.state = to
        update(&record)
        record.state = to
        record.updatedAt = now
        record.nextRunAt = to == .enqueued ? (record.nextRunAt ?? now) : nil
        if to.isFinished { record.finishedAt = now }
        try save(record)
        try appendTransition(id: id, event: event, from: from, to: to, at: now)
        return record
    }

    /// Resolves the blocked work that depends on `id`, which has just finished, and so on down the chain.
    private func resolveDependents(of id: WorkID, at now: Date) throws {
        var finished = [id]
        while let prerequisite = finished.popLast() {
            for dependent in try blockedDependents(of: prerequisite) {
                let prerequisites = try prerequisiteStates(of: dependent.id)
                if prerequisites.contains(where: { $0.state == .cancelled }) {
                    try applyTransition(dependent.id, on: .cancel, at: now)
                    finished.append(dependent.id)
                } else if prerequisites.contains(where: { $0.state == .failed }), dependent.failurePolicy == .failDependents {
                    try applyTransition(dependent.id, on: .fail, at: now)
                    finished.append(dependent.id)
                } else if prerequisites.allSatisfy({ $0.state.isFinished }) {
                    let input = WorkChain.mergedInput(own: dependent.request.input, prerequisiteOutputs: prerequisites.map(\.output))
                    let nextRunAt = now.addingTimeInterval(dependent.request.initialDelay.seconds)
                    try applyTransition(dependent.id, on: .unblock, at: now) {
                        $0.input = input
                        $0.nextRunAt = nextRunAt
                    }
                }
            }
        }
    }

    /// Saves a checkpoint for a record without changing its state.
    ///
    /// - Throws: ``WorkStoreError/notFound(_:)``.
    package func saveProgress(_ progress: WorkData, for id: WorkID, at now: Date) throws {
        defer { changes.send(()) }
        let updated = try db.prepare("UPDATE work SET progress = ?, updated_at = ? WHERE id = ? RETURNING id")
            .query(.blob(progress.bytes), .date(now), .text(id.description)) { _ in true }
        guard updated.first == true else { throw WorkStoreError.notFound(id) }
    }

    /// Moves every `running` record back to `enqueued`, due at `now`. Call once on launch.
    ///
    /// Work is only `running` on disk while a worker runs it. Finding it at launch means the
    /// app crashed or was killed mid-run, so the work must be picked up again.
    ///
    /// - Returns: The recovered records' IDs.
    @discardableResult
    package func recoverInterruptedWork(at now: Date) throws -> [WorkID] {
        defer { changes.send(()) }
        let to = try WorkState.running.next(on: .recover)
        return try db.transaction {
            let ids = try db.prepare("""
                UPDATE work SET state = ?, next_run_at = ?, updated_at = ?
                WHERE state = ? RETURNING id
                """)
                .query(.text(to.rawValue), .date(now), .date(now), .text(WorkState.running.rawValue)) { row in
                    try Self.workID(row.text(0))
                }
            for id in ids {
                try appendTransition(id: id, event: .recover, from: .running, to: to, at: now)
            }
            return ids
        }
    }

    /// Deletes finished records (and their tags and history) that finished before `cutoff`.
    ///
    /// - Returns: How many records were deleted.
    @discardableResult
    package func prune(finishedBefore cutoff: Date) throws -> Int {
        defer { changes.send(()) }
        // Keep finished prerequisites of unfinished work: their outputs become its input.
        return try db.prepare("""
            DELETE FROM work WHERE finished_at IS NOT NULL AND finished_at < ?
            AND NOT EXISTS (
                SELECT 1 FROM work_dependency JOIN work AS dependent ON dependent.id = work_dependency.work_id
                WHERE work_dependency.prerequisite_id = work.id AND dependent.finished_at IS NULL
            )
            RETURNING id
            """)
            .query(.date(cutoff)) { _ in () }
            .count
    }

    // MARK: Reading

    /// The record with `id`, or `nil` if there isn't one.
    package func record(_ id: WorkID) throws -> WorkRecord? {
        try fetch(id)
    }

    /// All records, in the order they were inserted.
    package func allRecords() throws -> [WorkRecord] {
        try db.prepare("SELECT \(Self.columns) FROM work ORDER BY work.rowid").query(row: decodeRecord)
    }

    /// The records in `state`, in the order they were inserted.
    package func records(in state: WorkState) throws -> [WorkRecord] {
        try db.prepare("SELECT \(Self.columns) FROM work WHERE state = ? ORDER BY work.rowid")
            .query(.text(state.rawValue), row: decodeRecord)
    }

    /// The records tagged with `tag`, in the order they were inserted.
    package func records(taggedWith tag: String) throws -> [WorkRecord] {
        try db.prepare("""
            SELECT \(Self.columns) FROM work JOIN work_tag ON work_tag.work_id = work.id
            WHERE work_tag.tag = ? ORDER BY work.rowid
            """)
            .query(.text(tag), row: decodeRecord)
    }

    /// The records enqueued under `uniqueName`, in the order they were inserted.
    package func records(uniqueName: String) throws -> [WorkRecord] {
        try db.prepare("SELECT \(Self.columns) FROM work WHERE unique_name = ? ORDER BY work.rowid")
            .query(.text(uniqueName), row: decodeRecord)
    }

    /// The IDs of the work `id` waits for, in input order.
    package func prerequisites(of id: WorkID) throws -> [WorkID] {
        try db.prepare("SELECT prerequisite_id FROM work_dependency WHERE work_id = ? ORDER BY position")
            .query(.text(id.description)) { try Self.workID($0.text(0)) }
    }

    /// The IDs of the work that waits for `id`, in insertion order.
    package func dependents(of id: WorkID) throws -> [WorkID] {
        try db.prepare("""
            SELECT work_dependency.work_id FROM work_dependency JOIN work ON work.id = work_dependency.work_id
            WHERE work_dependency.prerequisite_id = ? ORDER BY work.rowid
            """)
            .query(.text(id.description)) { try Self.workID($0.text(0)) }
    }

    /// `enqueued` records whose `nextRunAt` is at or before `now`, soonest first.
    package func dueRecords(at now: Date, limit: Int = .max) throws -> [WorkRecord] {
        try db.prepare("""
            SELECT \(Self.columns) FROM work
            WHERE state = ? AND next_run_at <= ?
            ORDER BY next_run_at, work.rowid LIMIT ?
            """)
            .query(.text(WorkState.enqueued.rawValue), .date(now), .integer(Int64(max(limit, 0))), row: decodeRecord)
    }

    /// The earliest `nextRunAt` of any `enqueued` record, or `nil` if nothing is waiting.
    /// The scheduler uses it to decide when to ask iOS for background time.
    package func earliestNextRunAt() throws -> Date? {
        try db.prepare("SELECT MIN(next_run_at) FROM work WHERE state = ?")
            .query(.text(WorkState.enqueued.rawValue)) { row in
                row.isNull(0) ? nil : Date(timeIntervalSinceReferenceDate: row.real(0))
            }
            .first ?? nil
    }

    /// A summary of the `enqueued` records for planning background requests,
    /// or `nil` if nothing is waiting.
    package func pendingWorkSummary() throws -> PendingWorkSummary? {
        try db.prepare("""
            SELECT MIN(next_run_at), MIN(requires_network), MIN(requires_power) FROM work WHERE state = ?
            """)
            .query(.text(WorkState.enqueued.rawValue)) { row in
                row.isNull(0) ? nil : PendingWorkSummary(
                    earliestNextRunAt: Date(timeIntervalSinceReferenceDate: row.real(0)),
                    allRequireNetwork: row.integer(1) != 0,
                    allRequireExternalPower: row.integer(2) != 0
                )
            }
            .first ?? nil
    }

    /// The earliest `nextRunAt` of any `enqueued` record that is later than `now`, or `nil` if there's none.
    /// Foreground execution sleeps until then.
    package func earliestNextRunAt(after now: Date) throws -> Date? {
        try db.prepare("SELECT MIN(next_run_at) FROM work WHERE state = ? AND next_run_at > ?")
            .query(.text(WorkState.enqueued.rawValue), .date(now)) { row in
                row.isNull(0) ? nil : Date(timeIntervalSinceReferenceDate: row.real(0))
            }
            .first ?? nil
    }

    /// How many records there are, optionally only those in `state`.
    package func count(in state: WorkState? = nil) throws -> Int {
        let counts = if let state {
            try db.prepare("SELECT COUNT(*) FROM work WHERE state = ?").query(.text(state.rawValue)) { $0.integer(0) }
        } else {
            try db.prepare("SELECT COUNT(*) FROM work").query { $0.integer(0) }
        }
        return Int(counts.first ?? 0)
    }

    /// A record's state changes, oldest first.
    package func history(for id: WorkID) throws -> [WorkTransition] {
        try db.prepare("SELECT event, from_state, to_state, at FROM work_transition WHERE work_id = ? ORDER BY seq")
            .query(.text(id.description)) { row in
                guard let event = WorkEvent(rawValue: row.text(0)),
                      let from = WorkState(rawValue: row.text(1)),
                      let to = WorkState(rawValue: row.text(2))
                else { throw WorkStoreError.corruptRecord(id: id.description, reason: "unknown event or state in history") }
                return WorkTransition(event: event, from: from, to: to, at: Date(timeIntervalSinceReferenceDate: row.real(3)))
            }
    }

    /// Makes enqueued work due at `now` if it was due later, for "run now".
    ///
    /// - Returns: `false` if the work isn't enqueued or is already due.
    @discardableResult
    package func makeDue(_ id: WorkID, at now: Date) throws -> Bool {
        defer { changes.send(()) }
        return try db.prepare("""
            UPDATE work SET next_run_at = ?, updated_at = ? WHERE id = ? AND state = ? AND next_run_at > ? RETURNING id
            """)
            .query(.date(now), .date(now), .text(id.description), .text(WorkState.enqueued.rawValue), .date(now)) { _ in true }
            .first ?? false
    }

    /// Closes the database, as if the app had been killed. Every later call throws.
    package func close() {
        db.close()
        changes.finish()
    }

    // MARK: Private

    private static let columns = """
        work.id, work.state, work.unique_name, work.request, work.run_attempt_count, work.progress, work.output, \
        work.enqueued_at, work.next_run_at, work.updated_at, work.finished_at, work.retry_count, \
        work.input, work.failure_policy
        """

    private func unfinishedRecords(uniqueName: String) throws -> [WorkRecord] {
        try db.prepare("""
            SELECT \(Self.columns) FROM work WHERE unique_name = ? AND finished_at IS NULL ORDER BY work.rowid
            """)
            .query(.text(uniqueName), row: decodeRecord)
    }

    /// Unfinished work under `uniqueName` that no other unfinished work under the name waits for.
    private func unfinishedLeaves(uniqueName: String) throws -> [WorkRecord] {
        try db.prepare("""
            SELECT \(Self.columns) FROM work WHERE unique_name = ? AND finished_at IS NULL
            AND NOT EXISTS (
                SELECT 1 FROM work_dependency JOIN work AS dependent ON dependent.id = work_dependency.work_id
                WHERE work_dependency.prerequisite_id = work.id
                AND dependent.unique_name = work.unique_name AND dependent.finished_at IS NULL
            )
            ORDER BY work.rowid
            """)
            .query(.text(uniqueName), row: decodeRecord)
    }

    private func blockedDependents(of id: WorkID) throws -> [WorkRecord] {
        try db.prepare("""
            SELECT \(Self.columns) FROM work JOIN work_dependency ON work_dependency.work_id = work.id
            WHERE work_dependency.prerequisite_id = ? AND work.state = ? ORDER BY work.rowid
            """)
            .query(.text(id.description), .text(WorkState.blocked.rawValue), row: decodeRecord)
    }

    private func prerequisiteStates(of id: WorkID) throws -> [(state: WorkState, output: WorkData?)] {
        try db.prepare("""
            SELECT work.state, work.output FROM work_dependency JOIN work ON work.id = work_dependency.prerequisite_id
            WHERE work_dependency.work_id = ? ORDER BY work_dependency.position
            """)
            .query(.text(id.description)) { row in
                guard let state = WorkState(rawValue: row.text(0)) else {
                    throw WorkStoreError.corruptRecord(id: id.description, reason: "prerequisite has unknown state \(row.text(0))")
                }
                return (state, row.isNull(1) ? nil : WorkData(bytes: row.blob(1)))
            }
    }

    private func fetch(_ id: WorkID) throws -> WorkRecord? {
        try db.prepare("SELECT \(Self.columns) FROM work WHERE id = ?")
            .query(.text(id.description), row: decodeRecord)
            .first
    }

    /// Saves the mutable fields of an existing record.
    private func save(_ record: WorkRecord) throws {
        try db.prepare("""
            UPDATE work SET state = ?, run_attempt_count = ?, progress = ?, output = ?,
                            next_run_at = ?, updated_at = ?, finished_at = ?, retry_count = ?, input = ?
            WHERE id = ?
            """)
            .run(
                .text(record.state.rawValue),
                .integer(Int64(record.runAttemptCount)),
                .optionalBlob(record.progress?.bytes),
                .optionalBlob(record.output?.bytes),
                .optionalDate(record.nextRunAt),
                .date(record.updatedAt),
                .optionalDate(record.finishedAt),
                .integer(Int64(record.retryCount)),
                .blob(record.input.bytes),
                .text(record.id.description)
            )
    }

    private func appendTransition(id: WorkID, event: WorkEvent, from: WorkState, to: WorkState, at now: Date) throws {
        try db.prepare("INSERT INTO work_transition (work_id, event, from_state, to_state, at) VALUES (?, ?, ?, ?, ?)")
            .run(.text(id.description), .text(event.rawValue), .text(from.rawValue), .text(to.rawValue), .date(now))
    }

    private func decodeRecord(_ row: SQLiteRow) throws -> WorkRecord {
        let id = row.text(0)
        guard let state = WorkState(rawValue: row.text(1)) else {
            throw WorkStoreError.corruptRecord(id: id, reason: "unknown state \(row.text(1))")
        }
        guard let failurePolicy = ChainFailurePolicy(rawValue: row.text(13)) else {
            throw WorkStoreError.corruptRecord(id: id, reason: "unknown failure policy \(row.text(13))")
        }
        let request: WorkRequest
        do {
            request = try decoder.decode(WorkRequest.self, from: row.blob(3))
        } catch {
            throw WorkStoreError.corruptRecord(id: id, reason: "undecodable request: \(error)")
        }
        guard request.id.description == id else {
            throw WorkStoreError.corruptRecord(id: id, reason: "request ID \(request.id) doesn't match row")
        }
        return WorkRecord(
            request: request,
            state: state,
            uniqueName: row.isNull(2) ? nil : row.text(2),
            input: WorkData(bytes: row.blob(12)),
            failurePolicy: failurePolicy,
            runAttemptCount: Int(row.integer(4)),
            retryCount: Int(row.integer(11)),
            progress: row.isNull(5) ? nil : WorkData(bytes: row.blob(5)),
            output: row.isNull(6) ? nil : WorkData(bytes: row.blob(6)),
            enqueuedAt: Date(timeIntervalSinceReferenceDate: row.real(7)),
            nextRunAt: row.isNull(8) ? nil : Date(timeIntervalSinceReferenceDate: row.real(8)),
            updatedAt: Date(timeIntervalSinceReferenceDate: row.real(9)),
            finishedAt: row.isNull(10) ? nil : Date(timeIntervalSinceReferenceDate: row.real(10))
        )
    }

    private static func workID(_ text: String) throws -> WorkID {
        guard let uuid = UUID(uuidString: text) else {
            throw WorkStoreError.corruptRecord(id: text, reason: "not a UUID")
        }
        return WorkID(uuid)
    }

    private static func configure(_ db: SQLiteConnection) throws {
        // WAL: a crash mid-write can't corrupt the file. FULL: a commit is on disk before it returns.
        try db.execute("""
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = FULL;
            PRAGMA foreign_keys = ON;
            PRAGMA busy_timeout = 5000;
            """)
        let version = try db.prepare("PRAGMA user_version").query { Int($0.integer(0)) }.first ?? 0
        guard version <= schemaVersion else {
            throw WorkStoreError.unsupportedSchemaVersion(found: version, supported: schemaVersion)
        }
        try db.transaction {
            for (index, migration) in migrations.enumerated() where index + 1 > version {
                try db.execute(migration)
            }
            try db.execute("PRAGMA user_version = \(schemaVersion)")
        }
    }

    /// Schema migrations; `migrations[n]` upgrades version `n` to `n + 1`. Only ever append.
    private static let migrations = [
        """
        CREATE TABLE work (
            id                TEXT PRIMARY KEY NOT NULL,
            state             TEXT NOT NULL,
            unique_name       TEXT,
            request           BLOB NOT NULL,
            run_attempt_count INTEGER NOT NULL,
            progress          BLOB,
            output            BLOB,
            enqueued_at       REAL NOT NULL,
            next_run_at       REAL,
            updated_at        REAL NOT NULL,
            finished_at       REAL,
            retry_count       INTEGER NOT NULL,
            requires_network  INTEGER NOT NULL,
            requires_power    INTEGER NOT NULL,
            input             BLOB NOT NULL,
            failure_policy    TEXT NOT NULL
        );
        CREATE INDEX work_state_next_run ON work (state, next_run_at);
        CREATE INDEX work_unique_name ON work (unique_name) WHERE unique_name IS NOT NULL;
        CREATE INDEX work_finished_at ON work (finished_at) WHERE finished_at IS NOT NULL;

        CREATE TABLE work_tag (
            work_id TEXT NOT NULL REFERENCES work (id) ON DELETE CASCADE,
            tag     TEXT NOT NULL,
            PRIMARY KEY (tag, work_id)
        ) WITHOUT ROWID;
        CREATE INDEX work_tag_work_id ON work_tag (work_id);

        CREATE TABLE work_transition (
            seq        INTEGER PRIMARY KEY AUTOINCREMENT,
            work_id    TEXT NOT NULL REFERENCES work (id) ON DELETE CASCADE,
            event      TEXT NOT NULL,
            from_state TEXT NOT NULL,
            to_state   TEXT NOT NULL,
            at         REAL NOT NULL
        );
        CREATE INDEX work_transition_work_id ON work_transition (work_id, seq);

        CREATE TABLE work_dependency (
            work_id         TEXT NOT NULL REFERENCES work (id) ON DELETE CASCADE,
            prerequisite_id TEXT NOT NULL REFERENCES work (id) ON DELETE CASCADE,
            position        INTEGER NOT NULL,
            PRIMARY KEY (work_id, prerequisite_id)
        ) WITHOUT ROWID;
        CREATE INDEX work_dependency_prerequisite_id ON work_dependency (prerequisite_id);
        """,
    ]

    /// Background tasks often run while the device is locked. Under the stricter `.complete`
    /// data protection the database would be unreadable then, so relax it to
    /// "readable after the first unlock since boot". New files in the directory inherit it.
    private static func allowAccessWhileLocked(_ url: URL) {
        #if os(iOS) || os(visionOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path(percentEncoded: false)
        )
        #endif
    }
}

private extension SQLiteValue {
    static func date(_ date: Date) -> SQLiteValue {
        // Reference-date seconds round-trip exactly through a Double; 1970-based ones may not.
        .real(date.timeIntervalSinceReferenceDate)
    }

    static func optionalDate(_ date: Date?) -> SQLiteValue {
        date.map(SQLiteValue.date) ?? .null
    }

    static func bool(_ value: Bool) -> SQLiteValue {
        .integer(value ? 1 : 0)
    }

    static func optionalText(_ text: String?) -> SQLiteValue {
        text.map(SQLiteValue.text) ?? .null
    }

    static func optionalBlob(_ data: Data?) -> SQLiteValue {
        data.map(SQLiteValue.blob) ?? .null
    }
}
