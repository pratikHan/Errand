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

    /// Saves new records in one transaction. If any insert fails, none are saved.
    package func insert(_ records: [WorkRecord]) throws {
        let insertWork = try db.prepare("""
            INSERT INTO work (id, state, unique_name, request, run_attempt_count, progress, output,
                              enqueued_at, next_run_at, updated_at, finished_at, retry_count,
                              requires_network, requires_power)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """)
        let insertTag = try db.prepare("INSERT INTO work_tag (work_id, tag) VALUES (?, ?)")
        try db.transaction {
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
                    .bool(record.request.constraints.requiresExternalPower)
                )
                for tag in record.request.tags {
                    try insertTag.run(.text(record.id.description), .text(tag))
                }
            }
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
    /// - Throws: ``WorkStoreError/notFound(_:)`` or ``WorkStateError/invalidTransition(from:event:)``.
    @discardableResult
    package func transition(
        _ id: WorkID,
        on event: WorkEvent,
        at now: Date,
        update: @Sendable (inout WorkRecord) -> Void = { _ in }
    ) throws -> WorkRecord {
        try db.transaction {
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
    }

    /// Saves a checkpoint for a record without changing its state.
    ///
    /// - Throws: ``WorkStoreError/notFound(_:)``.
    package func saveProgress(_ progress: WorkData, for id: WorkID, at now: Date) throws {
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
        try db.prepare("DELETE FROM work WHERE finished_at IS NOT NULL AND finished_at < ? RETURNING id")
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

    /// Closes the database, as if the app had been killed. Every later call throws.
    package func close() {
        db.close()
    }

    // MARK: Private

    private static let columns = """
        work.id, work.state, work.unique_name, work.request, work.run_attempt_count, work.progress, work.output, \
        work.enqueued_at, work.next_run_at, work.updated_at, work.finished_at, work.retry_count
        """

    private func fetch(_ id: WorkID) throws -> WorkRecord? {
        try db.prepare("SELECT \(Self.columns) FROM work WHERE id = ?")
            .query(.text(id.description), row: decodeRecord)
            .first
    }

    /// Saves the mutable fields of an existing record.
    private func save(_ record: WorkRecord) throws {
        try db.prepare("""
            UPDATE work SET state = ?, run_attempt_count = ?, progress = ?, output = ?,
                            next_run_at = ?, updated_at = ?, finished_at = ?, retry_count = ?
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
            requires_power    INTEGER NOT NULL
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
