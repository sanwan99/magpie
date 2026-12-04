import Foundation
import GRDB

/// Owns the on-disk SQLite database and migrations.
/// The database lives in `~/Library/Application Support/Magpie/clips.sqlite`.
final class Database: @unchecked Sendable {
    static let shared = Database()

    let dbQueue: DatabaseQueue

    private init() {
        do {
            let url = Self.databaseURL()
            self.dbQueue = try DatabaseQueue(path: url.path)
            try Self.migrate(dbQueue)
            NSLog("[storage] database ready at %@", url.path)
        } catch {
            // Bootstrap-time failure — surface immediately rather than degrading silently.
            fatalError("Magpie database init failed: \(error)")
        }
    }

    /// Test-only initializer that wires up an in-memory queue with the same
    /// migrations as production. Lets unit tests exercise repositories without
    /// touching the user's real database.
    private init(dbQueue: DatabaseQueue) throws {
        self.dbQueue = dbQueue
        try Self.migrate(dbQueue)
    }

    /// Returns a fresh in-memory Database — every call gets a new instance with
    /// its own data, fully migrated. For tests only.
    static func makeInMemoryForTests() -> Database {
        do {
            let queue = try DatabaseQueue()  // in-memory by default
            return try Database(dbQueue: queue)
        } catch {
            fatalError("makeInMemoryForTests failed: \(error)")
        }
    }

    static func openForTests(at url: URL) throws -> Database {
        try Database(dbQueue: DatabaseQueue(path: url.path))
    }

    private static func databaseURL() -> URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first!
        let dir = appSupport.appendingPathComponent("Magpie", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("clips.sqlite")
    }

    private static func migrate(_ queue: DatabaseQueue) throws {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1_initial") { db in
            try db.execute(sql: """
                CREATE TABLE clips (
                    id          TEXT PRIMARY KEY,
                    type        TEXT NOT NULL,
                    app         TEXT,
                    created_at  REAL NOT NULL,
                    pinned      INTEGER NOT NULL DEFAULT 0,
                    tags        TEXT NOT NULL DEFAULT '[]',
                    title       TEXT,
                    payload     BLOB NOT NULL
                );
            """)
            try db.execute(sql: "CREATE INDEX idx_clips_created_at ON clips(created_at DESC);")
            try db.execute(sql: "CREATE INDEX idx_clips_type        ON clips(type);")
            try db.execute(sql: "CREATE INDEX idx_clips_pinned      ON clips(pinned, created_at DESC);")

            // External-content FTS5 — body is denormalized at insert time.
            // Cleaner contentless / triggered design lands in v0.2 once UI demands tighter sync.
            try db.execute(sql: """
                CREATE VIRTUAL TABLE clips_fts USING fts5(
                    clip_id UNINDEXED,
                    title,
                    body,
                    tags,
                    tokenize='porter unicode61'
                );
            """)
        }
        // v0.3-b: snippets — user-defined templates (e.g. ;sig → signature).
        migrator.registerMigration("v2_snippets") { db in
            try db.execute(sql: """
                CREATE TABLE snippets (
                    id          TEXT PRIMARY KEY,
                    shortcut    TEXT NOT NULL UNIQUE,
                    title       TEXT NOT NULL,
                    body        TEXT NOT NULL,
                    created_at  REAL NOT NULL,
                    updated_at  REAL NOT NULL
                );
            """)
            try db.execute(sql: "CREATE INDEX idx_snippets_shortcut ON snippets(shortcut);")
        }
        // Pinned clip notes. Kept on the clip row so notes survive unpin/re-pin,
        // while UI still exposes editing only for pinned clips.
        migrator.registerMigration("v3_clip_notes") { db in
            try db.execute(sql: "ALTER TABLE clips ADD COLUMN note TEXT NOT NULL DEFAULT '';")
        }
        migrator.registerMigration("v4_favorite_groups") { db in
            try db.execute(sql: "ALTER TABLE clips ADD COLUMN favorite_order INTEGER;")
            try db.execute(sql: "ALTER TABLE clips ADD COLUMN group_parts BLOB;")
            try db.execute(sql: "CREATE INDEX idx_clips_favorite_order ON clips(pinned, favorite_order);")
        }
        try migrator.migrate(queue)
    }
}
