import CoreFoundation
import Darwin
import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public enum SearchIndexError: Error, LocalizedError {
    case openFailed(String)
    case prepareFailed(String)
    case stepFailed(String)
    case invalidInput(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let msg): return "SQLite open failed: \(msg)"
        case .prepareFailed(let msg): return "SQLite prepare failed: \(msg)"
        case .stepFailed(let msg): return "SQLite step failed: \(msg)"
        case .invalidInput(let msg): return "Invalid input: \(msg)"
        }
    }
}

public struct AnalysisProgressSummary: Equatable, Sendable {
    public let totalFiles: Int
    public let totalAudioFiles: Int
    public let metadataIndexedCount: Int
    public let embeddingsReadyCount: Int
    public let metadataEligibleCount: Int
    public let embeddingsFailedCount: Int
    public let embeddingsNotApplicableCount: Int
    public let musicalFailedCount: Int

    public var embeddingsPendingCount: Int {
        totalAudioFiles - embeddingsReadyCount - embeddingsFailedCount - embeddingsNotApplicableCount
    }
    public let musicalAnalyzedCount: Int
    public let musicalNotApplicableCount: Int
    public let musicalPendingCount: Int
    public fileprivate(set) var databaseSizeBytes: Int64

    public var hasPendingWork: Bool {
        metadataIndexedCount < metadataEligibleCount || embeddingsPendingCount > 0 || musicalPendingCount > 0
    }

    public init(
        totalFiles: Int = 0,
        totalAudioFiles: Int = 0,
        metadataIndexedCount: Int = 0,
        embeddingsReadyCount: Int = 0,
        musicalAnalyzedCount: Int = 0,
        musicalNotApplicableCount: Int = 0,
        musicalPendingCount: Int = 0,
        databaseSizeBytes: Int64 = 0,
        metadataEligibleCount: Int = 0,
        embeddingsFailedCount: Int = 0,
        embeddingsNotApplicableCount: Int = 0,
        musicalFailedCount: Int = 0
    ) {
        self.totalFiles = totalFiles
        self.totalAudioFiles = totalAudioFiles
        self.metadataIndexedCount = metadataIndexedCount
        self.embeddingsReadyCount = embeddingsReadyCount
        self.musicalAnalyzedCount = musicalAnalyzedCount
        self.musicalNotApplicableCount = musicalNotApplicableCount
        self.musicalPendingCount = musicalPendingCount
        self.databaseSizeBytes = databaseSizeBytes
        self.metadataEligibleCount = metadataEligibleCount
        self.embeddingsFailedCount = embeddingsFailedCount
        self.embeddingsNotApplicableCount = embeddingsNotApplicableCount
        self.musicalFailedCount = musicalFailedCount
    }
}

public struct EmbeddingWriteRecord: Sendable {
    public let path: String
    public let fileSize: Int64
    public let mtime: TimeInterval
    public let modelVersion: Int
    public let dimensions: Int
    public let vectorFloat16Data: Data
    public let status: AnalysisStatus
    public let updatedAt: TimeInterval

    public init(
        path: String,
        fileSize: Int64,
        mtime: TimeInterval,
        modelVersion: Int,
        dimensions: Int,
        vectorFloat16Data: Data,
        status: AnalysisStatus,
        updatedAt: TimeInterval = Date().timeIntervalSince1970
    ) {
        self.path = path
        self.fileSize = fileSize
        self.mtime = mtime
        self.modelVersion = modelVersion
        self.dimensions = dimensions
        self.vectorFloat16Data = vectorFloat16Data
        self.status = status
        self.updatedAt = updatedAt
    }
}

public struct MusicalAnalysisCommitRecord: Sendable {
    public let path: String
    public let bpm: Double?
    public let bpmConfidence: Double?
    public let musicalKey: MusicalKey?
    public let keyConfidence: Double?
    public let rootNote: RootNote?
    public let rootNoteConfidence: Double?
    public let bpmConflictNote: String?
    let rejectsAnalyzedBPM: Bool
    public let status: AnalysisStatus
    public let updatedAt: TimeInterval
    let source: FileCacheKey?

    public init(
        path: String,
        bpm: Double?,
        bpmConfidence: Double?,
        musicalKey: MusicalKey?,
        keyConfidence: Double? = nil,
        rootNote: RootNote?,
        rootNoteConfidence: Double? = nil,
        bpmConflictNote: String? = nil,
        rejectsAnalyzedBPM: Bool = false,
        status: AnalysisStatus,
        updatedAt: TimeInterval = Date().timeIntervalSince1970,
        source: FileCacheKey? = nil
    ) {
        self.path = path
        self.bpm = bpm
        self.bpmConfidence = bpmConfidence
        self.musicalKey = musicalKey
        self.keyConfidence = keyConfidence
        self.rootNote = rootNote
        self.rootNoteConfidence = rootNoteConfidence
        self.bpmConflictNote = bpmConflictNote
        self.rejectsAnalyzedBPM = rejectsAnalyzedBPM
        self.status = status
        self.source = source
        self.updatedAt = updatedAt
    }
}

/// Zero-allocation positional SQLite parameter binder.
internal struct SQLBinder {
    let stmt: OpaquePointer
    var idx: Int32 = 1

    @inline(__always) mutating func text(_ value: String?) {
        if let value { sqlite3_bind_text(stmt, idx, value, -1, SQLITE_TRANSIENT) }
        else { sqlite3_bind_null(stmt, idx) }
        idx += 1
    }

    @inline(__always) mutating func int64(_ value: Int64?) {
        if let value { sqlite3_bind_int64(stmt, idx, value) }
        else { sqlite3_bind_null(stmt, idx) }
        idx += 1
    }

    @inline(__always) mutating func int(_ value: Int?) {
        int64(value.map(Int64.init))
    }

    @inline(__always) mutating func int32(_ value: Int32) {
        sqlite3_bind_int(stmt, idx, value)
        idx += 1
    }

    @inline(__always) mutating func double(_ value: Double?) {
        if let value { sqlite3_bind_double(stmt, idx, value) }
        else { sqlite3_bind_null(stmt, idx) }
        idx += 1
    }

    @inline(__always) mutating func blob(_ data: Data) {
        if data.isEmpty {
            sqlite3_bind_zeroblob(stmt, idx, 0)
        } else {
            _ = data.withUnsafeBytes { sqlite3_bind_blob(stmt, idx, $0.baseAddress, Int32($0.count), SQLITE_TRANSIENT) }
        }
        idx += 1
    }
}

/// Sequential zero-magic-offset SQLite row decoder. Columns are read strictly in SELECT projection order.
private struct SQLRow {
    let stmt: OpaquePointer
    var col: Int32 = 0

    @inline(__always) mutating func skip(_ n: Int32 = 1) { col += n }
    @inline(__always) func isNull() -> Bool { sqlite3_column_type(stmt, col) == SQLITE_NULL }

    @inline(__always) mutating func text() -> String? {
        defer { col += 1 }
        guard sqlite3_column_type(stmt, col) != SQLITE_NULL, let c = sqlite3_column_text(stmt, col) else { return nil }
        return String(cString: c)
    }

    @inline(__always) mutating func requiredText() -> String { text() ?? "" }

    @inline(__always) mutating func int64() -> Int64 {
        defer { col += 1 }
        return sqlite3_column_int64(stmt, col)
    }

    @inline(__always) mutating func int32() -> Int32 {
        defer { col += 1 }
        return sqlite3_column_int(stmt, col)
    }

    @inline(__always) mutating func int() -> Int { Int(int64()) }

    @inline(__always) mutating func optInt() -> Int? {
        defer { col += 1 }
        return sqlite3_column_type(stmt, col) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, col))
    }

    @inline(__always) mutating func double() -> Double {
        defer { col += 1 }
        return sqlite3_column_double(stmt, col)
    }

    @inline(__always) mutating func optDouble() -> Double? {
        defer { col += 1 }
        return sqlite3_column_type(stmt, col) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, col)
    }

    @inline(__always) mutating func category() -> MusicFileCategory {
        defer { col += 1 }
        guard let c = sqlite3_column_text(stmt, col) else { return .other }
        switch c.pointee {
        case UInt8(ascii: "a"): return .audio
        case UInt8(ascii: "m"): return .midi
        case UInt8(ascii: "i"): return .impulseResponse
        case UInt8(ascii: "s"): return .sampler
        case UInt8(ascii: "p"): return .preset
        default: return .other
        }
    }

    @inline(__always) mutating func metadataSource() -> MetadataSource {
        defer { col += 1 }
        guard let c = sqlite3_column_text(stmt, col) else { return .none }
        switch c.pointee {
        case UInt8(ascii: "e"): return .embedded
        case UInt8(ascii: "m"): return .midi
        case UInt8(ascii: "f"): return .filename
        case UInt8(ascii: "a"): return .analyzed
        case UInt8(ascii: "u"): return .user
        default: return .none
        }
    }

    @inline(__always) mutating func musicalMode() -> MusicalMode? {
        defer { col += 1 }
        guard let c = sqlite3_column_text(stmt, col), sqlite3_column_bytes(stmt, col) >= 2 else { return nil }
        if c[0] == UInt8(ascii: "m") {
            if c[1] == UInt8(ascii: "a") { return .major }
            if c[1] == UInt8(ascii: "i") { return .minor }
        }
        return nil
    }

    @inline(__always) mutating func analysisStatus() -> AnalysisStatus {
        defer { col += 1 }
        guard let c = sqlite3_column_text(stmt, col) else { return .pending }
        switch c.pointee {
        case UInt8(ascii: "d"): return .done
        case UInt8(ascii: "n"): return .notApplicable
        case UInt8(ascii: "f"): return .failed
        default: return .pending
        }
    }
}

/// Persistent SQLite + FTS5 trigram index backing sub-millisecond substring, exclusion, and metadata search,
/// persistent audio metadata/BPM/key caches, Float16 acoustic embeddings, and D&D usage history.
public actor SQLiteSearchIndex {
    /// Bump when the persisted search projection, cache schema or analysis output changes.
    /// `file_usage` and `file_metadata_overrides` are user data and are not versioned with these derived tables.
    public static let currentSchemaVersion: Int32 = 10

    private var db: OpaquePointer?
    private let databasePath: String
    private var stmtCache: [String: OpaquePointer] = [:]

    // Monotonic local generation bumped only when `files` or `audio_embeddings` changes, paired with
    // `PRAGMA data_version` for cross-connection visibility so unrelated writes (usage/metadata) never evict similarity snapshots.
    private var similarityGeneration: UInt64 = 0
    private var cachedSummary: (external: Int64, local: Int64, libraries: Set<UUID>, counts: AnalysisProgressSummary)?
    private var cachedUsage: (external: Int64, local: Int64, rows: [(id: Int64, stats: FileUsageStats)])?

    public init(databaseURL: URL? = nil) throws {
        let url = databaseURL ?? AppStorageDirectory.fileURL(named: "search_index.sqlite")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        self.databasePath = url.path
        self.db = try Self.openDatabase(path: url.path)
    }

    public init(inMemory: Bool) throws {
        self.databasePath = ":memory:"
        self.db = try Self.openDatabase(path: ":memory:")
    }

    private static func openDatabase(path: String) throws -> OpaquePointer {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard rc == SQLITE_OK, let handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            if let handle { sqlite3_close(handle) }
            throw SearchIndexError.openFailed(msg)
        }
        do {
            try bootstrapSchema(db: handle)
            return handle
        } catch {
            sqlite3_close(handle)
            throw error
        }
    }

    isolated deinit {
        for stmt in stmtCache.values { sqlite3_finalize(stmt) }
        stmtCache.removeAll()
        if let db { sqlite3_close(db) }
    }

    // MARK: - Low-Level SQLite Primitives & Statement Cache

    private static func execSQL(_ sql: String, db: OpaquePointer) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "SQLite error \(rc)"
            sqlite3_free(errMsg)
            throw SearchIndexError.stepFailed(msg)
        }
    }

    private static func withStatement<R>(_ sql: String, db: OpaquePointer, _ body: (OpaquePointer) throws -> R) throws -> R {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw SearchIndexError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        return try body(stmt)
    }

    /// Reuses a prepared statement cached on the actor connection, resetting & clearing bindings on exit.
    private func withCachedStatement<R>(_ sql: String, _ body: (OpaquePointer) throws -> R) throws -> R {
        guard let db else { throw SearchIndexError.openFailed("Database closed") }
        let stmt: OpaquePointer
        if let cached = stmtCache[sql] {
            stmt = cached
        } else {
            var prepared: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &prepared, nil) == SQLITE_OK, let prepared else {
                throw SearchIndexError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            stmtCache[sql] = prepared
            stmt = prepared
        }
        defer {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }
        return try body(stmt)
    }

    private static func withTransaction<R>(db: OpaquePointer, mode: String = "IMMEDIATE", readOnly: Bool = false, _ body: () throws -> R) throws -> R {
        try execSQL("BEGIN \(mode);", db: db)
        do {
            let result = try body()
            try execSQL(readOnly ? "ROLLBACK;" : "COMMIT;", db: db)
            return result
        } catch {
            try? execSQL("ROLLBACK;", db: db)
            throw error
        }
    }

    private static func queryInt64(_ sql: String, db: OpaquePointer, bind: ((inout SQLBinder) -> Void)? = nil) -> Int64? {
        try? withStatement(sql, db: db) { stmt in
            if let bind {
                var b = SQLBinder(stmt: stmt)
                bind(&b)
            }
            return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int64(stmt, 0) : nil
        }
    }

    private static func stepDone(_ stmt: OpaquePointer, db: OpaquePointer) throws {
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SearchIndexError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    private static func stepRows(_ stmt: OpaquePointer, db: OpaquePointer, _ onRow: (OpaquePointer) throws -> Void) throws {
        var rc = sqlite3_step(stmt)
        while rc == SQLITE_ROW {
            try onRow(stmt)
            rc = sqlite3_step(stmt)
        }
        guard rc == SQLITE_DONE else {
            throw SearchIndexError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    private static func placeholders(_ count: Int) -> String {
        Array(repeating: "?", count: count).joined(separator: ",")
    }

    private static func prefixRange(for folder: String) -> (dir: String, low: String, high: String) {
        let dir = (folder as NSString).standardizingPath
        let low = dir.hasSuffix("/") ? dir : dir + "/"
        return (dir, low, String(low.dropLast()) + "0")
    }

    private static func forEachChunk<T>(_ items: [T], size: Int = 2000, _ body: (ArraySlice<T>) throws -> Void) rethrows {
        var start = 0
        while start < items.count {
            let end = min(items.count, start + size)
            try body(items[start..<end])
            start = end
        }
    }

    public func schemaVersion() -> Int32 {
        guard let db else { return 0 }
        return Int32(Self.queryInt64("PRAGMA user_version;", db: db) ?? 0)
    }

    // MARK: - Rebuildable Index Schema

    private static func cacheSchemaVersion(db: OpaquePointer) throws -> Int32 {
        try withStatement("PRAGMA user_version;", db: db) { stmt in
            guard sqlite3_step(stmt) == SQLITE_ROW else {
                throw SearchIndexError.stepFailed(String(cString: sqlite3_errmsg(db)))
            }
            let version = sqlite3_column_int(stmt, 0)
            guard version <= currentSchemaVersion else {
                throw SearchIndexError.openFailed("Index was created by a newer app version")
            }
            return version
        }
    }

    private static func bootstrapSchema(db: OpaquePointer) throws {
        // Version/read errors must not turn into an empty index. Inspect before changing the journal mode.
        try execSQL("PRAGMA busy_timeout = 5000;", db: db)
        let existingVersion = try cacheSchemaVersion(db: db)
        for sql in [
            "PRAGMA journal_mode = WAL;",
            "PRAGMA synchronous = NORMAL;",
            "PRAGMA temp_store = MEMORY;",
            "PRAGMA cache_size = -16000;",
            "PRAGMA mmap_size = 268435456;",
            "PRAGMA journal_size_limit = 67108864;"
        ] {
            try execSQL(sql, db: db)
        }

        guard existingVersion != currentSchemaVersion else { return }

        // Do not migrate old search rows or delete the database file: file_usage is irreplaceable.
        // Recreate only the named derived tables. SQLite also removes their attached triggers/indexes.
        let rebuildStatements = [
            "DROP TABLE IF EXISTS files_fts;",
            "DROP TABLE IF EXISTS files;",
            "DROP TABLE IF EXISTS file_metadata;",
            "DROP TABLE IF EXISTS audio_embeddings;",
            """
            CREATE TABLE files (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                library_id TEXT NOT NULL,
                library_name TEXT NOT NULL,
                path TEXT NOT NULL UNIQUE,
                name TEXT NOT NULL,
                parent_path TEXT NOT NULL,
                display_parent_path TEXT NOT NULL,
                search_text TEXT NOT NULL,
                category TEXT NOT NULL,
                file_size INTEGER NOT NULL,
                mtime REAL NOT NULL,
                meta_ok INTEGER NOT NULL DEFAULT 0,
                feat_state INTEGER NOT NULL DEFAULT 0,
                mus_state INTEGER NOT NULL DEFAULT 0
            );
            """,
            """
            CREATE VIRTUAL TABLE files_fts USING fts5(
                search_text,
                content='files',
                content_rowid='id',
                tokenize='trigram'
            );
            """,
            """
            CREATE TRIGGER files_ai AFTER INSERT ON files BEGIN
                INSERT INTO files_fts(rowid, search_text) VALUES (new.id, new.search_text);
            END;
            """,
            """
            CREATE TRIGGER files_ad AFTER DELETE ON files BEGIN
                INSERT INTO files_fts(files_fts, rowid, search_text) VALUES ('delete', old.id, old.search_text);
            END;
            """,
            """
            CREATE TRIGGER files_au AFTER UPDATE ON files
            WHEN new.id IS NOT old.id OR new.search_text IS NOT old.search_text BEGIN
                INSERT INTO files_fts(files_fts, rowid, search_text) VALUES ('delete', old.id, old.search_text);
                INSERT INTO files_fts(rowid, search_text) VALUES (new.id, new.search_text);
            END;
            """,
            """
            CREATE TABLE file_metadata (
                path TEXT PRIMARY KEY,
                file_size INTEGER NOT NULL,
                mtime REAL NOT NULL,
                duration REAL,
                sample_rate REAL,
                bit_depth INTEGER,
                channels INTEGER,
                format_label TEXT,
                bit_rate INTEGER,
                note_count INTEGER,
                track_count INTEGER,
                time_signature TEXT,
                title TEXT,
                artist TEXT,
                album TEXT,
                genre TEXT,
                comment TEXT,
                bpm REAL,
                bpm_source TEXT NOT NULL DEFAULT 'none',
                bpm_confidence REAL,
                bpm_conflict_note TEXT,
                key_tonic INTEGER,
                key_mode TEXT,
                key_source TEXT NOT NULL DEFAULT 'none',
                key_confidence REAL,
                root_note_pc INTEGER,
                root_note_octave INTEGER,
                root_note_midi INTEGER,
                root_note_source TEXT NOT NULL DEFAULT 'none',
                root_note_confidence REAL,
                musical_analysis_status TEXT NOT NULL DEFAULT 'pending',
                updated_at REAL NOT NULL DEFAULT 0,
                midi_preview_bpm REAL,
                eff_bpm REAL,
                eff_bpm_source TEXT NOT NULL DEFAULT 'none',
                eff_bpm_confidence REAL,
                eff_bpm_conflict_note TEXT,
                eff_key_tonic INTEGER,
                eff_key_mode TEXT,
                eff_key_source TEXT NOT NULL DEFAULT 'none',
                eff_key_confidence REAL,
                eff_root_note_pc INTEGER,
                eff_root_note_octave INTEGER,
                eff_root_note_midi INTEGER,
                eff_root_note_source TEXT NOT NULL DEFAULT 'none',
                eff_root_note_confidence REAL
            );
            """,
            """
            CREATE TABLE audio_embeddings (
                path TEXT PRIMARY KEY,
                file_size INTEGER NOT NULL,
                mtime REAL NOT NULL,
                model_version INTEGER NOT NULL,
                dimensions INTEGER NOT NULL,
                vector BLOB NOT NULL,
                status TEXT NOT NULL DEFAULT 'done',
                updated_at REAL NOT NULL DEFAULT 0
            );
            """,
            """
            CREATE TABLE IF NOT EXISTS file_usage (
                path TEXT PRIMARY KEY,
                use_count INTEGER NOT NULL DEFAULT 0,
                last_used_at REAL NOT NULL,
                first_used_at REAL NOT NULL,
                file_name TEXT NOT NULL,
                display_parent_path TEXT NOT NULL,
                library_id TEXT,
                library_name TEXT,
                category TEXT NOT NULL,
                file_size INTEGER NOT NULL DEFAULT 0,
                mtime REAL NOT NULL DEFAULT 0
            );
            """,
            "CREATE INDEX IF NOT EXISTS idx_usage_last_used ON file_usage(last_used_at DESC);",
            """
            CREATE TABLE IF NOT EXISTS file_metadata_overrides (
                path TEXT PRIMARY KEY,
                file_size INTEGER NOT NULL DEFAULT 0,
                mtime REAL NOT NULL DEFAULT 0,
                bpm_state INTEGER NOT NULL DEFAULT 0,
                bpm REAL,
                key_state INTEGER NOT NULL DEFAULT 0,
                key_tonic INTEGER,
                key_mode TEXT,
                root_state INTEGER NOT NULL DEFAULT 0,
                root_note_pc INTEGER,
                root_note_octave INTEGER,
                root_note_midi INTEGER,
                updated_at REAL NOT NULL DEFAULT 0
            );
            """,
            "CREATE INDEX idx_files_progress ON files(library_id, category, mus_state, feat_state, meta_ok);",
            "CREATE INDEX idx_files_meta_pending ON files(library_id, id) WHERE category IN ('audio', 'midi', 'impulseResponse') AND meta_ok = 0;",
            "CREATE INDEX idx_files_audio_pending ON files(library_id, id) WHERE category IN ('audio', 'impulseResponse') AND (feat_state = 0 OR (category = 'audio' AND meta_ok = 1 AND mus_state = 0));",
            "CREATE INDEX idx_meta_bpm ON file_metadata(eff_bpm) WHERE eff_bpm IS NOT NULL;",
            "CREATE INDEX idx_meta_key ON file_metadata(eff_key_tonic, eff_key_mode) WHERE eff_key_tonic IS NOT NULL AND eff_key_mode IS NOT NULL;",
            "CREATE INDEX idx_meta_root_note ON file_metadata(eff_root_note_pc) WHERE eff_root_note_pc IS NOT NULL;",
            "CREATE INDEX idx_meta_duration ON file_metadata(duration) WHERE duration IS NOT NULL;"
        ]
        try withTransaction(db: db) {
            // Another instance may have rebuilt while we waited for the write lock.
            guard try cacheSchemaVersion(db: db) != currentSchemaVersion else { return }
            for sql in rebuildStatements { try execSQL(sql, db: db) }
            try execSQL("PRAGMA user_version = \(currentSchemaVersion);", db: db)
        }
    }

    // MARK: - Materialized Analysis State Sync (Single Source of Truth in Swift `AnalysisAuthority`)

    // Only queue status and file identity are needed here, not decoded tags or a waveform/feature blob.
    private static let selectFlagsSQL = """
        SELECT f.category, f.file_size, f.mtime, f.meta_ok, f.feat_state, f.mus_state,
            m.musical_analysis_status,
            e.file_size, e.mtime, e.model_version, e.dimensions, length(e.vector), e.status, e.updated_at
        FROM files f
        \(fileMetadataJoin)
        LEFT JOIN audio_embeddings e ON e.path = f.path
        WHERE f.path = ?;
        """

    private static let updateFlagsSQL = "UPDATE files SET meta_ok = ?, feat_state = ?, mus_state = ? WHERE path = ?;"

    private static func decodeAndComputeFlags(stmt: OpaquePointer) -> (cur: AnalysisFlags, next: AnalysisFlags) {
        var r = SQLRow(stmt: stmt)
        let category = r.category()
        let fileSize = r.int64()
        let mtime = r.double()
        let cur = AnalysisFlags(metaOK: r.int32(), featState: r.int32(), musState: r.int32())
        let hasMetadata = !r.isNull()
        let status = r.analysisStatus()
        let emb: ExistingEmbeddingMeta? = r.isNull() ? nil : ExistingEmbeddingMeta(
            fileSize: r.int64(), mtime: r.double(), modelVersion: r.int(),
            dimensions: r.int(), vectorByteLength: r.int(), status: r.analysisStatus(), updatedAt: r.double())
        let next = AnalysisAuthority.computeFlags(category: category, fileSize: fileSize, mtime: mtime,
                                                  metadataStatus: hasMetadata ? status : nil, embedding: emb)
        return (cur, next)
    }

    private func refreshAnalysisFlags(paths: [String], db: OpaquePointer) throws {
        guard !paths.isEmpty else { return }
        try withCachedStatement(Self.selectFlagsSQL) { readStmt in
            try withCachedStatement(Self.updateFlagsSQL) { writeStmt in
                for p in paths {
                    sqlite3_reset(readStmt)
                    var rb = SQLBinder(stmt: readStmt); rb.text(p)
                    switch sqlite3_step(readStmt) {
                    case SQLITE_ROW: break
                    case SQLITE_DONE: continue
                    default: throw SearchIndexError.stepFailed(String(cString: sqlite3_errmsg(db)))
                    }
                    let d = Self.decodeAndComputeFlags(stmt: readStmt)
                    guard d.next != d.cur else { continue }
                    sqlite3_reset(writeStmt)
                    var wb = SQLBinder(stmt: writeStmt)
                    wb.int32(d.next.metaOK); wb.int32(d.next.featState); wb.int32(d.next.musState); wb.text(p)
                    try Self.stepDone(writeStmt, db: db)
                }
            }
        }
    }

    private static func hasAnyDerivedRows(db: OpaquePointer) -> Bool {
        queryInt64("SELECT 1 FROM file_metadata LIMIT 1;", db: db) != nil
            || queryInt64("SELECT 1 FROM audio_embeddings LIMIT 1;", db: db) != nil
    }

    private func hasConflictingFileSignature(path: String, fileSize: Int64, mtime: TimeInterval) throws -> Bool {
        try withCachedStatement("SELECT file_size, mtime FROM files WHERE path = ?;") { stmt in
            var b = SQLBinder(stmt: stmt); b.text(path)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return false }
            return !AnalysisAuthority.signaturesMatch(sqlite3_column_int64(stmt, 0), sqlite3_column_double(stmt, 1), fileSize, mtime)
        }
    }

    // MARK: - Library File Index CRUD & Point-Level Deltas

    private struct ExistingFileSignature {
        let libraryName: String
        let name: String
        let displayParentPath: String
        let category: String
        let fileSize: Int64
        let mtime: TimeInterval
    }

    /// Call only with a complete observation. An incomplete walk is not evidence of removal.
    @discardableResult
    public func syncLibrary(libraryID: UUID, entries: [FileEntry]) throws -> Bool {
        try sync(libraryID: libraryID, directory: nil, entries: entries, retainingCachesUnder: [])
    }

    @discardableResult
    public func syncSubtree(libraryID: UUID, directoryPath: String, entries: [FileEntry]) throws -> Bool {
        try sync(libraryID: libraryID, directory: directoryPath, entries: entries, retainingCachesUnder: [])
    }

    func sync(libraryID: UUID, directory: String?, entries: [FileEntry], retainingCachesUnder roots: [String]) throws -> Bool {
        guard let db else { return false }
        try Task.checkCancellation()
        var existing = try existingSignatures(libraryID: libraryID, directory: directory, db: db)
        var upserts: [FileEntry] = []
        for entry in entries where entry.isSupportedMusicFile && entry.libraryID == libraryID {
            if let old = existing.removeValue(forKey: entry.path),
               AnalysisAuthority.signaturesMatch(old.fileSize, old.mtime, entry.fileSize, entry.modificationTime),
               old.name == entry.name, old.displayParentPath == entry.displayParentPath,
               old.libraryName == (entry.libraryName ?? ""),
               old.category == entry.category.rawValue { continue }
            upserts.append(entry)
        }
        guard !upserts.isEmpty || !existing.isEmpty else { return false }
        let removed = Array(existing.keys)
        try applyFileMutations(upserts: upserts, removed: removed, retainingCachesUnder: roots, db: db)
        return true
    }

    /// Point-level FSEvents delta reconciliation without scanning untouched sibling files.
    @discardableResult
    func applyFileDeltas(
        libraryID: UUID,
        upserts: [FileEntry],
        deletes: [String],
        retainingCachesUnder roots: [String]
    ) throws -> Bool {
        guard let db, !upserts.isEmpty || !deletes.isEmpty else { return false }
        try Task.checkCancellation()
        let owner = libraryID.uuidString
        var actualUpserts: [FileEntry] = []
        var actualDeletes: [String] = []

        if !upserts.isEmpty {
            let checkSQL = "SELECT library_id, library_name, name, display_parent_path, category, file_size, mtime FROM files WHERE path = ?;"
            try withCachedStatement(checkSQL) { stmt in
                for entry in upserts where entry.isSupportedMusicFile && entry.libraryID == libraryID {
                    sqlite3_reset(stmt)
                    var b = SQLBinder(stmt: stmt); b.text(entry.path)
                    if sqlite3_step(stmt) == SQLITE_ROW {
                        var r = SQLRow(stmt: stmt)
                        let lib = r.requiredText(), libName = r.requiredText(), name = r.requiredText()
                        let disp = r.requiredText(), cat = r.requiredText()
                        let size = r.int64(), mtime = r.double()
                        if lib == owner && libName == (entry.libraryName ?? "") && name == entry.name
                            && disp == entry.displayParentPath && cat == entry.category.rawValue
                            && AnalysisAuthority.signaturesMatch(size, mtime, entry.fileSize, entry.modificationTime) {
                            continue
                        }
                    }
                    actualUpserts.append(entry)
                }
            }
        }
        if !deletes.isEmpty {
            try withCachedStatement("SELECT 1 FROM files WHERE path = ? AND library_id = ?;") { stmt in
                for p in deletes {
                    sqlite3_reset(stmt)
                    var b = SQLBinder(stmt: stmt); b.text(p); b.text(owner)
                    if sqlite3_step(stmt) == SQLITE_ROW { actualDeletes.append(p) }
                }
            }
        }
        guard !actualUpserts.isEmpty || !actualDeletes.isEmpty else { return false }
        try applyFileMutations(upserts: actualUpserts, removed: actualDeletes, retainingCachesUnder: roots, db: db)
        return true
    }

    private func applyFileMutations(upserts: [FileEntry], removed: [String], retainingCachesUnder roots: [String], db: OpaquePointer) throws {
        try Self.withTransaction(db: db) {
            try deleteFileRows(paths: removed, db: db)
            try pruneAnalysisCaches(paths: removed.filter { path in !roots.contains { LibraryFolder.contains(path, under: $0) } }, db: db)
            try insertEntries(upserts, db: db)
            if !upserts.isEmpty && Self.hasAnyDerivedRows(db: db) {
                try refreshAnalysisFlags(paths: upserts.map(\.path), db: db)
            }
            if upserts.count >= 256 || removed.count >= 256 {
                try Self.execSQL("ANALYZE files;", db: db)
            }
            try Task.checkCancellation()
        }
        similarityGeneration &+= 1
    }

    /// `nil` requests reconciliation: a content-only event did not describe an indexed file.
    func updateKnownFiles(libraryID: UUID, files: [FileCacheKey]) throws -> Bool? {
        guard let db else { return nil }
        try Task.checkCancellation()
        var changes: [FileCacheKey] = []
        let owner = libraryID.uuidString
        let missing = try withCachedStatement("SELECT file_size, mtime FROM files WHERE path = ? AND library_id = ?;") { read -> Bool in
            for file in files {
                sqlite3_reset(read)
                var b = SQLBinder(stmt: read); b.text(file.path); b.text(owner)
                switch sqlite3_step(read) {
                case SQLITE_DONE: return true
                case SQLITE_ROW:
                    if !AnalysisAuthority.signaturesMatch(sqlite3_column_int64(read, 0), sqlite3_column_double(read, 1), file.fileSize, file.mtime) {
                        changes.append(file)
                    }
                default: throw SearchIndexError.stepFailed(String(cString: sqlite3_errmsg(db)))
                }
            }
            return false
        }
        if missing { return nil }
        guard !changes.isEmpty else { return false }

        try Self.withTransaction(db: db) {
            try withCachedStatement("UPDATE files SET file_size = ?, mtime = ?, meta_ok = 0, feat_state = 0, mus_state = 0 WHERE path = ? AND library_id = ?;") { write in
                for file in changes {
                    sqlite3_reset(write)
                    var b = SQLBinder(stmt: write)
                    b.int64(file.fileSize); b.double(file.mtime); b.text(file.path); b.text(owner)
                    try Self.stepDone(write, db: db)
                }
            }
            if Self.hasAnyDerivedRows(db: db) {
                try refreshAnalysisFlags(paths: changes.map(\.path), db: db)
            }
            try Task.checkCancellation()
        }
        similarityGeneration &+= 1
        return true
    }

    public func removeLibrary(libraryID: UUID, retainingCachesUnder roots: [String] = []) throws {
        guard let db else { return }
        let libStr = libraryID.uuidString
        try Self.withTransaction(db: db) {
            var oldPaths: [String] = []
            try withCachedStatement("SELECT path FROM files WHERE library_id = ?;") { stmt in
                var b = SQLBinder(stmt: stmt); b.text(libStr)
                try Self.stepRows(stmt, db: db) { row in
                    var r = SQLRow(stmt: row)
                    if let path = r.text() { oldPaths.append(path) }
                }
            }
            try withCachedStatement("DELETE FROM files WHERE library_id = ?;") { stmt in
                var b = SQLBinder(stmt: stmt); b.text(libStr)
                try Self.stepDone(stmt, db: db)
            }
            try pruneAnalysisCaches(paths: oldPaths.filter { path in !roots.contains { LibraryFolder.contains(path, under: $0) } }, db: db)
        }
        similarityGeneration &+= 1
    }

    private func existingSignatures(libraryID: UUID, directory: String?, db: OpaquePointer) throws -> [String: ExistingFileSignature] {
        var sql = "SELECT path, library_name, name, display_parent_path, category, file_size, mtime FROM files WHERE library_id = ?"
        if directory != nil { sql += " AND (path = ? OR (path >= ? AND path < ?))" }
        return try withCachedStatement(sql) { stmt in
            var b = SQLBinder(stmt: stmt); b.text(libraryID.uuidString)
            if let directory {
                let range = Self.prefixRange(for: directory)
                b.text(range.dir); b.text(range.low); b.text(range.high)
            }
            var out: [String: ExistingFileSignature] = [:]
            try Self.stepRows(stmt, db: db) { raw in
                var r = SQLRow(stmt: raw)
                if let path = r.text() {
                    out[path] = ExistingFileSignature(
                        libraryName: r.requiredText(), name: r.requiredText(),
                        displayParentPath: r.requiredText(), category: r.text() ?? "other",
                        fileSize: r.int64(), mtime: r.double()
                    )
                }
            }
            return out
        }
    }

    private func deleteFileRows(paths: [String], db: OpaquePointer) throws {
        guard !paths.isEmpty else { return }
        try withCachedStatement("DELETE FROM files WHERE path = ?;") { stmt in
            for p in paths {
                sqlite3_reset(stmt)
                var b = SQLBinder(stmt: stmt); b.text(p)
                try Self.stepDone(stmt, db: db)
            }
        }
    }

    private func pruneAnalysisCaches(paths: [String], db: OpaquePointer) throws {
        guard !paths.isEmpty else { return }
        try withCachedStatement("DELETE FROM file_metadata WHERE path = ?;") { mStmt in
            try withCachedStatement("DELETE FROM audio_embeddings WHERE path = ?;") { eStmt in
                for p in paths {
                    sqlite3_reset(mStmt)
                    var mb = SQLBinder(stmt: mStmt); mb.text(p)
                    try Self.stepDone(mStmt, db: db)

                    sqlite3_reset(eStmt)
                    var eb = SQLBinder(stmt: eStmt); eb.text(p)
                    try Self.stepDone(eStmt, db: db)
                }
            }
        }
    }

    private func insertEntries(_ entries: [FileEntry], db: OpaquePointer) throws {
        guard !entries.isEmpty else { return }
        let sql = """
        INSERT INTO files (
            library_id, library_name, path, name, parent_path,
            display_parent_path, search_text, category, file_size, mtime,
            meta_ok, feat_state, mus_state
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, 0, 0)
        ON CONFLICT(path) DO UPDATE SET
            library_id = excluded.library_id, library_name = excluded.library_name,
            name = excluded.name, parent_path = excluded.parent_path,
            display_parent_path = excluded.display_parent_path, search_text = excluded.search_text,
            category = excluded.category, file_size = excluded.file_size, mtime = excluded.mtime,
            meta_ok = 0, feat_state = 0, mus_state = 0;
        """
        try withCachedStatement(sql) { stmt in
            for entry in entries {
                guard entry.isSupportedMusicFile, let libID = entry.libraryID else { continue }
                sqlite3_reset(stmt)
                var b = SQLBinder(stmt: stmt)
                b.text(libID.uuidString); b.text(entry.libraryName ?? ""); b.text(entry.path)
                b.text(entry.name); b.text(entry.parentPath); b.text(entry.displayParentPath)
                b.text(SearchQuery.makeSearchText(displayParentPath: entry.displayParentPath, name: entry.name))
                b.text(entry.category.rawValue); b.int64(entry.fileSize); b.double(entry.modificationTime)
                try Self.stepDone(stmt, db: db)
            }
        }
    }

    public func fileCount(libraryID: UUID? = nil) -> Int {
        guard let db else { return 0 }
        let sql = libraryID == nil ? "SELECT COUNT(*) FROM files;" : "SELECT COUNT(*) FROM files WHERE library_id = ?;"
        return Int(Self.queryInt64(sql, db: db, bind: libraryID.map { id in { $0.text(id.uuidString) } }) ?? 0)
    }

    // MARK: - Search (FTS5 + Colocated Filter SQL + Zero-Alloc Top-K Ranking)

    public func search(
        query: SearchQuery,
        activeLibraryIDs: Set<UUID>,
        folderPrefix: String? = nil,
        limit: Int = 1500,
        now: TimeInterval = Date().timeIntervalSince1970
    ) throws -> [FileEntry] {
        guard let db, !query.isEmpty, !activeLibraryIDs.isEmpty, limit > 0 else { return [] }

        let trigramTokens = query.positiveTokens.filter { $0.count >= 3 }
        var whereClauses: [String] = []
        var bindActions: [(inout SQLBinder) -> Void] = []

        if !trigramTokens.isEmpty {
            let fts = trigramTokens.map { "\"\($0.replacingOccurrences(of: "\"", with: "\"\""))\"" }.joined(separator: " AND ")
            bindActions.append { $0.text(fts) }
        }

        let sortedLibIDs = activeLibraryIDs.map(\.uuidString)
        whereClauses.append("f.library_id IN (\(Self.placeholders(sortedLibIDs.count)))")
        bindActions.append { b in for id in sortedLibIDs { b.text(id) } }

        if let folderPrefix {
            let range = Self.prefixRange(for: folderPrefix)
            whereClauses.append("(f.path >= ? AND f.path < ?)")
            bindActions.append { $0.text(range.low); $0.text(range.high) }
        }

        for token in query.positiveTokens {
            let coveredByFTS = token.utf8.count >= 3 && token.utf8.allSatisfy { $0 < 128 }
            if !coveredByFTS {
                whereClauses.append("instr(f.search_text, ?) > 0")
                bindActions.append { $0.text(token) }
            }
        }
        for excluded in query.excludedTokens {
            whereClauses.append("instr(f.search_text, ?) = 0")
            bindActions.append { $0.text(excluded) }
        }
        for tf in query.typeFilters {
            switch tf.target {
            case .category(let cat):
                whereClauses.append(tf.isNegated ? "f.category != ?" : "f.category = ?")
                bindActions.append { $0.text(cat.rawValue) }
            case .fileExtension:
                let suffixes = (tf.target.matchingExtensions ?? []).map { ".\($0)" }
                let parts = suffixes.map { suffix -> String in
                    bindActions.append { $0.int64(Int64(-suffix.count)); $0.text(suffix) }
                    return "substr(lower(f.name), ?) = ?"
                }
                let combined = "(" + parts.joined(separator: " OR ") + ")"
                whereClauses.append(tf.isNegated ? "NOT \(combined)" : combined)
            }
        }
        for (column, filters) in [
            (Self.effectiveBPMColumn, query.bpmFilters),
            ("m.duration", query.durationFilters),
            ("m.sample_rate", query.sampleRateFilters),
            ("m.bit_depth", query.bitDepthFilters)
        ] {
            for f in filters {
                var doubles: [Double] = []
                whereClauses.append(f.sqlPredicate(column: column) { doubles.append($0) })
                bindActions.append { b in for d in doubles { b.double(d) } }
            }
        }
        for kf in query.keyFilters {
            whereClauses.append(kf.sqlPredicate(tonicColumn: Self.effectiveKeyTonicColumn, modeColumn: Self.effectiveKeyModeColumn))
            bindActions.append { $0.int64(Int64(kf.key.tonic)); $0.text(kf.key.mode.rawValue) }
        }
        for rf in query.rootNoteFilters {
            whereClauses.append(rf.sqlPredicate(pitchClassColumn: Self.effectiveRootPCColumn, octaveColumn: Self.effectiveRootOctaveColumn))
            bindActions.append { b in
                b.int64(Int64(rf.rootNote.pitchClass))
                if let oct = rf.rootNote.octave { b.int64(Int64(oct)) }
            }
        }
        for cf in query.channelFilters { whereClauses.append(cf.sqlPredicate) }

        let from = trigramTokens.isEmpty ? "files f" : "files_fts JOIN files f ON f.id = files_fts.rowid"
        let match = trigramTokens.isEmpty ? "" : "files_fts MATCH ? AND "
        let bpmColumns = query.bpmFilters.isEmpty ? "NULL, NULL" : "\(Self.effectiveBPMColumn), \(Self.effectiveBPMSourceColumn)"
        let keySource = query.keyFilters.isEmpty ? "NULL" : Self.effectiveKeySourceColumn
        let sql = """
        SELECT f.id, f.name, f.category, \(bpmColumns), \(keySource), f.path
        FROM \(from)
        \(query.requiresFileMetadata ? Self.fileMetadataJoin : "")
        WHERE \(match)\(whereClauses.joined(separator: " AND "));
        """

        return try Self.withTransaction(db: db, mode: "DEFERRED", readOnly: true) {
            let (usageBoostByID, usageStatsByID) = try loadUsageBoostMap(now: now, db: db)
            let ids = try Self.rankedSearchIDs(
                db: db, sql: sql, bind: { b in for fn in bindActions { fn(&b) } },
                query: query, usageBoostByID: usageBoostByID, limit: limit
            )
            let entries = try hydrateFileIDs(ids, preloadedUsageByID: usageStatsByID)
            return ids.compactMap { entries[$0] }
        }
    }

    private func loadUsageBoostMap(now: TimeInterval, db: OpaquePointer) throws -> ([Int64: Double], [Int64: FileUsageStats]) {
        let dataVer = Self.queryInt64("PRAGMA data_version;", db: db)
        let changes = sqlite3_total_changes64(db)
        let rows: [(id: Int64, stats: FileUsageStats)]
        if let cached = cachedUsage, cached.external == dataVer, cached.local == changes {
            rows = cached.rows
        } else {
            let sql = "SELECT f.id, u.path, u.use_count, u.last_used_at, u.first_used_at FROM file_usage u CROSS JOIN files f ON f.path = u.path;"
            rows = try withCachedStatement(sql) { stmt in
                var out: [(id: Int64, stats: FileUsageStats)] = []
                try Self.stepRows(stmt, db: db) { raw in
                    var r = SQLRow(stmt: raw)
                    let id = r.int64()
                    let path = r.requiredText()
                    let count = r.int(), last = r.double(), first = r.double()
                    out.append((id, FileUsageStats(preStandardizedPath: path, useCount: count, lastUsedAt: last, firstUsedAt: first)))
                }
                return out
            }
            if let dataVer { cachedUsage = (dataVer, changes, rows) }
        }
        guard !rows.isEmpty else { return ([:], [:]) }
        var boosts: [Int64: Double] = [:]
        var stats: [Int64: FileUsageStats] = [:]
        boosts.reserveCapacity(rows.count)
        stats.reserveCapacity(rows.count)
        for item in rows {
            boosts[item.id] = SearchQuery.usageBoost(count: item.stats.useCount, lastUsedAt: item.stats.lastUsedAt, now: now)
            stats[item.id] = item.stats
        }
        return (boosts, stats)
    }

    private struct RankedCandidate {
        let rank: SearchQuery.Rank
        let cfName: CFString
        let id: Int64
    }

    /// Zero-allocation C-pointer scoring + `TopKHeap` + zero-copy `CFString` natural tie-breaking.
    private static func rankedSearchIDs(
        db: OpaquePointer, sql: String, bind: (inout SQLBinder) -> Void,
        query: SearchQuery, usageBoostByID: [Int64: Double], limit: Int
    ) throws -> [Int64] {
        let scorer = SearchQuery.CompiledScorer(query: query)
        let comparator = NaturalSortComparator()
        let hasUsage = !usageBoostByID.isEmpty
        let hasBPM = scorer.hasBPMFilters
        let hasKey = scorer.hasKeyFilters
        var heap = TopKHeap<RankedCandidate>(limit: limit)

        @inline(__always)
        func precedes(_ a: RankedCandidate, _ b: RankedCandidate) -> Bool {
            a.rank.precedes(b.rank, cfNameA: a.cfName, cfNameB: b.cfName, comparator: comparator)
        }

        try Self.withStatement(sql, db: db) { stmt in
            var binder = SQLBinder(stmt: stmt)
            bind(&binder)
            var rowIdx = 0
            try Self.stepRows(stmt, db: db) { row in
                if rowIdx & 511 == 0 { try Task.checkCancellation() }
                rowIdx += 1

                let id = sqlite3_column_int64(row, 0)
                let usageBoost = hasUsage ? (usageBoostByID[id] ?? 0.0) : 0.0
                let bpm: Double? = (hasBPM && sqlite3_column_type(row, 3) != SQLITE_NULL) ? sqlite3_column_double(row, 3) : nil

                let catBonus = sqlite3_column_text(row, 2).map { SearchQuery.CompiledScorer.categoryBonus(firstByte: $0.pointee) } ?? 0
                let bpmSourceBonus = (hasBPM && bpm != nil)
                    ? (sqlite3_column_text(row, 4).map { SearchQuery.CompiledScorer.bpmSourceBonus(firstByte: $0.pointee) } ?? 0) : 0
                let keySourceBonus = hasKey
                    ? (sqlite3_column_text(row, 5).map { SearchQuery.CompiledScorer.keySourceBonus(firstByte: $0.pointee) } ?? 0) : 0

                let namePtr = sqlite3_column_text(row, 1)
                let nameBytes = namePtr != nil ? Int(sqlite3_column_bytes(row, 1)) : 0
                let score: Double
                let nameCount: Int
                var decodedName: String?

                if let namePtr,
                   let fast = scorer.scoreRawName(
                       ptr: namePtr, length: nameBytes,
                       categoryBonus: catBonus, bpm: bpm,
                       bpmSourceBonus: bpmSourceBonus, keySourceBonus: keySourceBonus,
                       usageBoost: usageBoost
                   ) {
                    score = fast.score
                    nameCount = fast.nameCount
                } else {
                    var r = SQLRow(stmt: row, col: 1)
                    let name = r.requiredText()
                    decodedName = name
                    nameCount = name.count
                    let cat = r.category()
                    r.skip(1) // bpm
                    let bSrc = hasBPM ? r.metadataSource() : nil
                    let kSrc = hasKey ? r.metadataSource() : nil
                    score = query.rankScore(name: name, category: cat, bpm: bpm, bpmSource: bSrc, keySource: kSrc, usageBoost: usageBoost)
                }

                let bucket = SearchQuery.Rank.bucket(for: score)
                if heap.isFull, let worst = heap.worst(precedes: precedes) {
                    if bucket < worst.rank.bucket { return }
                    if bucket == worst.rank.bucket && nameCount > worst.rank.nameCount { return }

                    if bucket == worst.rank.bucket && nameCount == worst.rank.nameCount {
                        // Zero-copy UTF-8 natural compare before allocating any Swift String for rejected rows.
                        let order: CFComparisonResult
                        if let name = decodedName {
                            order = name == worst.rank.name ? .compareEqualTo : comparator.compare(name as CFString, worst.cfName)
                        } else if let namePtr {
                            order = comparator.compareUTF8(namePtr, length: nameBytes, to: worst.cfName)
                        } else {
                            order = comparator.compare("" as CFString, worst.cfName)
                        }
                        if order == .compareGreaterThan { return }
                        if order == .compareEqualTo {
                            guard let pPtr = sqlite3_column_text(row, 6) else { return }
                            let pLen = Int(sqlite3_column_bytes(row, 6))
                            var wPath = worst.rank.path
                            let betterPath: Bool = wPath.withUTF8 { wBuf in
                                let minLen = min(pLen, wBuf.count)
                                let cmp = minLen > 0 ? memcmp(pPtr, wBuf.baseAddress!, minLen) : 0
                                return cmp != 0 ? cmp < 0 : pLen < wBuf.count
                            }
                            guard betterPath else { return }
                        }
                    }

                    let name = decodedName ?? (namePtr.map { String(cString: $0) } ?? "")
                    let path = sqlite3_column_text(row, 6).map { String(cString: $0) } ?? ""
                    let cand = RankedCandidate(
                        rank: SearchQuery.Rank(bucket: bucket, nameCount: nameCount, name: name, path: path),
                        cfName: name as CFString, id: id
                    )
                    heap.replaceWorst(with: cand, precedes: precedes)
                } else {
                    let name = decodedName ?? (namePtr.map { String(cString: $0) } ?? "")
                    let path = sqlite3_column_text(row, 6).map { String(cString: $0) } ?? ""
                    heap.appendUnchecked(RankedCandidate(
                        rank: SearchQuery.Rank(bucket: bucket, nameCount: nameCount, name: name, path: path),
                        cfName: name as CFString, id: id
                    ))
                }
            }
        }

        try Task.checkCancellation()
        return heap.drainSorted(precedes: precedes).map(\.id)
    }

    func hydrateFileIDs(_ ids: [Int64], preloadedUsageByID: [Int64: FileUsageStats]? = nil) throws -> [Int64: FileEntry] {
        guard let db, !ids.isEmpty else { return [:] }
        var entries: [Int64: FileEntry] = [:]
        entries.reserveCapacity(ids.count)
        var uuidCache: [String: UUID] = [:]
        var libNameCache: [String: String] = [:]
        let joinUsage = (preloadedUsageByID == nil)

        try Self.forEachChunk(ids, size: 2000) { slice in
            try Task.checkCancellation()
            let ph = Self.placeholders(slice.count)
            let cols = joinUsage ? Self.entryWithMetadataAndUsageColumns : Self.entryWithMetadataColumns
            let usageJoin = joinUsage ? "LEFT JOIN file_usage u ON u.path = f.path" : ""
            let sql = "SELECT \(cols), f.id FROM files f \(Self.fileMetadataJoin) \(usageJoin) WHERE f.id IN (\(ph));"
            try Self.withStatement(sql, db: db) { stmt in
                var b = SQLBinder(stmt: stmt)
                for id in slice { b.int64(id) }
                try Self.stepRows(stmt, db: db) { raw in
                    var r = SQLRow(stmt: raw)
                    var entry = Self.decodeBaseEntry(&r, uuidCache: &uuidCache, libNameCache: &libNameCache)
                    entry.metadata = Self.decodeMetadata(&r, path: entry.path)
                    if joinUsage {
                        entry.usageStats = Self.decodeUsage(&r, path: entry.path)
                    }
                    let fileID = r.int64()
                    if !joinUsage { entry.usageStats = preloadedUsageByID?[fileID] }
                    entries[fileID] = entry
                }
            }
        }
        return entries
    }

    // MARK: - Metadata & Audio Analysis Cache Operations (Swift `AnalysisAuthority` Single Source of Truth)

    private static let upsertMetadataSQL = """
    INSERT OR REPLACE INTO file_metadata (
        path, file_size, mtime,
        duration, sample_rate, bit_depth, channels, format_label, bit_rate,
        note_count, track_count, time_signature,
        title, artist, album, genre, comment,
        bpm, bpm_source, bpm_confidence, bpm_conflict_note,
        key_tonic, key_mode, key_source, key_confidence,
        root_note_pc, root_note_octave, root_note_midi, root_note_source, root_note_confidence,
        musical_analysis_status, updated_at, midi_preview_bpm,
        eff_bpm, eff_bpm_source, eff_bpm_confidence, eff_bpm_conflict_note,
        eff_key_tonic, eff_key_mode, eff_key_source, eff_key_confidence,
        eff_root_note_pc, eff_root_note_octave, eff_root_note_midi, eff_root_note_source, eff_root_note_confidence
    ) VALUES (\(placeholders(Int(metadataColumnCount + effectiveMetadataColumnCount) + 1)));
    """

    private static func bindMetadataRecord(_ r: FileMetadataRecord, effective: FileMetadataRecord, to stmt: OpaquePointer) {
        var b = SQLBinder(stmt: stmt)
        b.text(r.path); b.int64(r.fileSize); b.double(r.mtime)
        b.double(r.duration); b.double(r.sampleRate); b.int(r.bitDepth); b.int(r.channels)
        b.text(r.formatLabel); b.int(r.bitRate); b.int(r.noteCount); b.int(r.trackCount)
        b.text(r.timeSignature); b.text(r.title); b.text(r.artist); b.text(r.album)
        b.text(r.genre); b.text(r.comment)
        b.double(r.bpm); b.text(r.bpmSource.rawValue); b.double(r.bpmConfidence); b.text(r.bpmConflictNote)
        b.int(r.musicalKey?.tonic); b.text(r.musicalKey?.mode.rawValue); b.text(r.keySource.rawValue); b.double(r.keyConfidence)
        b.int(r.rootNote?.pitchClass); b.int(r.rootNote?.octave); b.int(r.rootNote?.midiNote)
        b.text(r.rootNoteSource.rawValue); b.double(r.rootNoteConfidence)
        b.text(r.musicalAnalysisStatus.rawValue); b.double(r.updatedAt); b.double(r.midiPreviewBPM)
        bindEffectiveMetadataColumns(effective, binder: &b)
    }

    private static func bindEffectiveMetadataColumns(_ r: FileMetadataRecord, binder b: inout SQLBinder) {
        b.double(r.bpm); b.text(r.bpmSource.rawValue); b.double(r.bpmConfidence); b.text(r.bpmConflictNote)
        b.int(r.musicalKey?.tonic); b.text(r.musicalKey?.mode.rawValue); b.text(r.keySource.rawValue); b.double(r.keyConfidence)
        b.int(r.rootNote?.pitchClass); b.int(r.rootNote?.octave); b.int(r.rootNote?.midiNote)
        b.text(r.rootNoteSource.rawValue); b.double(r.rootNoteConfidence)
    }

    private func effectiveMetadataApplyingOverride(to record: FileMetadataRecord) -> FileMetadataRecord {
        if let row = userMetadataOverrideRow(forPath: record.path) {
            return row.override.applying(to: record)
        }
        return record.removingUserMetadataOverrides()
    }

    private func updateEffectiveMetadataColumns(_ effective: FileMetadataRecord, path: String, db: OpaquePointer) throws {
        let sql = """
        UPDATE file_metadata SET
            eff_bpm = ?, eff_bpm_source = ?, eff_bpm_confidence = ?, eff_bpm_conflict_note = ?,
            eff_key_tonic = ?, eff_key_mode = ?, eff_key_source = ?, eff_key_confidence = ?,
            eff_root_note_pc = ?, eff_root_note_octave = ?, eff_root_note_midi = ?, eff_root_note_source = ?, eff_root_note_confidence = ?
        WHERE path = ?;
        """
        try withCachedStatement(sql) { stmt in
            var b = SQLBinder(stmt: stmt)
            Self.bindEffectiveMetadataColumns(effective, binder: &b)
            b.text(path)
            try Self.stepDone(stmt, db: db)
        }
    }

    public func upsertMetadata(_ records: [FileMetadataRecord]) throws {
        guard let db, !records.isEmpty else { return }
        try Self.withTransaction(db: db) {
            try upsertMetadataRecords(records, db: db)
        }
    }

    private func upsertMetadataRecords(_ records: [FileMetadataRecord], db: OpaquePointer) throws {
        let readMetaSQL = "SELECT \(Self.rawMetadataColumnsOnly) FROM file_metadata m WHERE m.path = ? LIMIT 1;"
        var writtenPaths: [String] = []
        writtenPaths.reserveCapacity(records.count)

        try withCachedStatement(readMetaSQL) { readStmt in
            try withCachedStatement(Self.upsertMetadataSQL) { writeStmt in
                for incoming in records {
                    if try hasConflictingFileSignature(path: incoming.path, fileSize: incoming.fileSize, mtime: incoming.mtime) {
                        continue
                    }
                    sqlite3_reset(readStmt)
                    var rb = SQLBinder(stmt: readStmt); rb.text(incoming.path)
                    let existing: FileMetadataRecord?
                    if sqlite3_step(readStmt) == SQLITE_ROW {
                        var row = SQLRow(stmt: readStmt)
                        existing = Self.decodeMetadata(&row, path: incoming.path)
                    } else {
                        existing = nil
                    }
                    let merged = AnalysisAuthority.mergeMetadata(incoming: incoming, existing: existing)
                    let effective = effectiveMetadataApplyingOverride(to: merged)
                    sqlite3_reset(writeStmt)
                    sqlite3_clear_bindings(writeStmt)
                    Self.bindMetadataRecord(merged, effective: effective, to: writeStmt)
                    try Self.stepDone(writeStmt, db: db)
                    try withCachedStatement("UPDATE file_metadata_overrides SET file_size = ?, mtime = ? WHERE path = ?;") { overrideStmt in
                        var ob = SQLBinder(stmt: overrideStmt)
                        ob.int64(incoming.fileSize); ob.double(incoming.mtime); ob.text(incoming.path)
                        try Self.stepDone(overrideStmt, db: db)
                    }
                    writtenPaths.append(incoming.path)
                }
            }
        }
        try refreshAnalysisFlags(paths: writtenPaths, db: db)
        if records.count >= 256 {
            try Self.execSQL("ANALYZE file_metadata;", db: db)
        }
    }

    public func commitMusicalAnalyses(_ records: [MusicalAnalysisCommitRecord]) throws {
        try commitAudioAnalysis(embeddings: [], musical: records)
    }

    func commitAudioAnalysis(embeddings: [EmbeddingWriteRecord], musical: [MusicalAnalysisCommitRecord]) throws {
        guard let db, !embeddings.isEmpty || !musical.isEmpty else { return }
        var embeddingsChanged = false
        try Self.withTransaction(db: db) {
            embeddingsChanged = try writeEmbeddings(embeddings, db: db)
            try writeMusicalAnalyses(musical, db: db)
            var touched = Set<String>()
            touched.reserveCapacity(embeddings.count + musical.count)
            for e in embeddings { touched.insert((e.path as NSString).standardizingPath) }
            for m in musical { touched.insert(m.source?.path ?? (m.path as NSString).standardizingPath) }
            try refreshAnalysisFlags(paths: Array(touched), db: db)
        }
        if embeddingsChanged { similarityGeneration &+= 1 }
    }

    private func writeMusicalAnalyses(_ records: [MusicalAnalysisCommitRecord], db: OpaquePointer) throws {
        guard !records.isEmpty else { return }
        let readMetaSQL = "SELECT \(Self.rawMetadataColumnsOnly) FROM file_metadata m WHERE m.path = ? LIMIT 1;"
        let updateSQL = """
        UPDATE file_metadata SET
            bpm = ?, bpm_source = ?, bpm_confidence = ?, bpm_conflict_note = ?,
            key_tonic = ?, key_mode = ?, key_source = ?, key_confidence = ?,
            root_note_pc = ?, root_note_octave = ?, root_note_midi = ?, root_note_source = ?, root_note_confidence = ?,
            eff_bpm = ?, eff_bpm_source = ?, eff_bpm_confidence = ?, eff_bpm_conflict_note = ?,
            eff_key_tonic = ?, eff_key_mode = ?, eff_key_source = ?, eff_key_confidence = ?,
            eff_root_note_pc = ?, eff_root_note_octave = ?, eff_root_note_midi = ?, eff_root_note_source = ?, eff_root_note_confidence = ?,
            musical_analysis_status = ?, updated_at = ?
        WHERE path = ?;
        """
        try withCachedStatement(readMetaSQL) { readStmt in
            try withCachedStatement(updateSQL) { writeStmt in
                for r in records {
                    let stdPath = r.source?.path ?? (r.path as NSString).standardizingPath
                    sqlite3_reset(readStmt)
                    var rb = SQLBinder(stmt: readStmt); rb.text(stdPath)
                    guard sqlite3_step(readStmt) == SQLITE_ROW else { continue }
                    var row = SQLRow(stmt: readStmt)
                    guard let existing = Self.decodeMetadata(&row, path: stdPath),
                          let merged = AnalysisAuthority.mergeMusicalCommit(r, into: existing) else { continue }
                    sqlite3_reset(writeStmt)
                    sqlite3_clear_bindings(writeStmt)
                    var wb = SQLBinder(stmt: writeStmt)
                    wb.double(merged.bpm); wb.text(merged.bpmSource.rawValue); wb.double(merged.bpmConfidence); wb.text(merged.bpmConflictNote)
                    wb.int(merged.musicalKey?.tonic); wb.text(merged.musicalKey?.mode.rawValue); wb.text(merged.keySource.rawValue); wb.double(merged.keyConfidence)
                    wb.int(merged.rootNote?.pitchClass); wb.int(merged.rootNote?.octave); wb.int(merged.rootNote?.midiNote)
                    wb.text(merged.rootNoteSource.rawValue); wb.double(merged.rootNoteConfidence)
                    Self.bindEffectiveMetadataColumns(effectiveMetadataApplyingOverride(to: merged), binder: &wb)
                    wb.text(merged.musicalAnalysisStatus.rawValue); wb.double(merged.updatedAt)
                    wb.text(stdPath)
                    try Self.stepDone(writeStmt, db: db)
                }
            }
        }
    }

    public func metadata(forPath path: String) -> FileMetadataRecord? {
        guard db != nil else { return nil }
        let std = (path as NSString).standardizingPath
        let queried: FileMetadataRecord? = try? withCachedStatement("SELECT \(Self.metadataColumnsOnly) FROM file_metadata m WHERE m.path = ? LIMIT 1;") { stmt -> FileMetadataRecord? in
            var b = SQLBinder(stmt: stmt); b.text(std)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            var r = SQLRow(stmt: stmt)
            return Self.decodeMetadata(&r, path: std)
        }
        if let queried { return queried }
        guard let row = userMetadataOverrideRow(forPath: std) else { return nil }
        let base = FileMetadataRecord(path: std, fileSize: row.fileSize, mtime: row.mtime, updatedAt: row.override.updatedAt)
        return row.override.applying(to: base)
    }

    private func fetchChunkedMap<Key, Value>(
        keys: [Key],
        buildSQL: (String) -> String,
        bindKey: (inout SQLBinder, Key) -> Void,
        decodeRow: (inout SQLRow) -> (Key, Value)?
    ) -> [Key: Value] where Key: Hashable {
        guard let db, !keys.isEmpty else { return [:] }
        var out: [Key: Value] = [:]
        out.reserveCapacity(keys.count)
        Self.forEachChunk(keys, size: 2000) { slice in
            _ = try? Self.withStatement(buildSQL(Self.placeholders(slice.count)), db: db) { stmt in
                var b = SQLBinder(stmt: stmt)
                for k in slice { bindKey(&b, k) }
                try Self.stepRows(stmt, db: db) { raw in
                    var r = SQLRow(stmt: raw)
                    if let (k, v) = decodeRow(&r) { out[k] = v }
                }
            }
        }
        return out
    }

    public func metadataByPaths(_ paths: [String]) -> [String: FileMetadataRecord] {
        var result = fetchChunkedMap(
            keys: paths,
            buildSQL: { "SELECT m.path, \(Self.metadataColumnsOnly) FROM file_metadata m WHERE m.path IN (\($0));" },
            bindKey: { $0.text($1) },
            decodeRow: { r in r.text().flatMap { p in Self.decodeMetadata(&r, path: p).map { (p, $0) } } }
        )
        for path in paths {
            let std = (path as NSString).standardizingPath
            guard result[std] == nil, let row = userMetadataOverrideRow(forPath: std) else { continue }
            let base = FileMetadataRecord(path: std, fileSize: row.fileSize, mtime: row.mtime, updatedAt: row.override.updatedAt)
            result[std] = row.override.applying(to: base)
        }
        return result
    }

    // MARK: - User-Owned Musical Metadata Overrides

    private static func overrideState<Value>(_ value: MetadataOverrideValue<Value>) -> Int32 {
        switch value {
        case .automatic: return 0
        case .cleared: return 1
        case .set: return 2
        }
    }

    private static func bpmOverride(state: Int32, value: Double?) -> MetadataOverrideValue<Double> {
        switch state {
        case 1: return .cleared
        case 2: return value.map { .set($0) } ?? .automatic
        default: return .automatic
        }
    }

    private static func keyOverride(state: Int32, tonic: Int?, mode: MusicalMode?) -> MetadataOverrideValue<MusicalKey> {
        switch state {
        case 1: return .cleared
        case 2:
            guard let tonic, let mode else { return .automatic }
            return .set(MusicalKey(tonic: tonic, mode: mode))
        default: return .automatic
        }
    }

    private static func rootOverride(state: Int32, pitchClass: Int?, octave: Int?, midiNote: Int?) -> MetadataOverrideValue<RootNote> {
        switch state {
        case 1: return .cleared
        case 2:
            guard let pitchClass else { return .automatic }
            return .set(RootNote(pitchClass: pitchClass, octave: octave, midiNote: midiNote))
        default: return .automatic
        }
    }

    private struct UserMetadataOverrideRow {
        let override: UserMetadataOverride
        let fileSize: Int64
        let mtime: TimeInterval
    }

    private static func decodeUserMetadataOverride(_ r: inout SQLRow) -> UserMetadataOverrideRow {
        let fileSize = r.int64()
        let mtime = r.double()
        let bpmState = r.int32()
        let bpmValue = r.optDouble()
        let keyState = r.int32()
        let keyTonic = r.optInt()
        let keyMode = r.musicalMode()
        let rootState = r.int32()
        let rootPC = r.optInt()
        let rootOctave = r.optInt()
        let rootMIDI = r.optInt()
        let updatedAt = r.double()
        return UserMetadataOverrideRow(
            override: UserMetadataOverride(
                bpm: bpmOverride(state: bpmState, value: bpmValue),
                key: keyOverride(state: keyState, tonic: keyTonic, mode: keyMode),
                rootNote: rootOverride(state: rootState, pitchClass: rootPC, octave: rootOctave, midiNote: rootMIDI),
                updatedAt: updatedAt
            ),
            fileSize: fileSize,
            mtime: mtime
        )
    }

    private func userMetadataOverrideRow(forPath path: String) -> UserMetadataOverrideRow? {
        guard db != nil else { return nil }
        let std = (path as NSString).standardizingPath
        let sql = """
        SELECT file_size, mtime, bpm_state, bpm, key_state, key_tonic, key_mode,
               root_state, root_note_pc, root_note_octave, root_note_midi, updated_at
        FROM file_metadata_overrides WHERE path = ? LIMIT 1;
        """
        return try? withCachedStatement(sql) { stmt in
            var b = SQLBinder(stmt: stmt); b.text(std)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            var r = SQLRow(stmt: stmt)
            let row = Self.decodeUserMetadataOverride(&r)
            return row.override.isEmpty ? nil : row
        }
    }

    public func userMetadataOverride(forPath path: String) -> UserMetadataOverride? {
        userMetadataOverrideRow(forPath: path)?.override
    }

    func rawMetadata(forPath path: String) -> FileMetadataRecord? {
        guard db != nil else { return nil }
        let std = (path as NSString).standardizingPath
        return try? withCachedStatement("SELECT \(Self.rawMetadataColumnsOnly) FROM file_metadata m WHERE m.path = ? LIMIT 1;") { stmt in
            var b = SQLBinder(stmt: stmt); b.text(std)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            var r = SQLRow(stmt: stmt)
            return Self.decodeMetadata(&r, path: std)
        }
    }

    /// Writes user-owned corrections without contaminating the reproducible automatic metadata row.
    /// If no current automatic row exists (notably for unregistered folders), `baseMetadata` is stored
    /// first so subsequent folder/search hydration can apply the overlay consistently.
    @discardableResult
    public func setUserMetadataOverride(
        _ override: UserMetadataOverride?,
        for entry: FileEntry,
        baseMetadata: FileMetadataRecord? = nil
    ) throws -> FileMetadataRecord? {
        guard let db else { return nil }
        if let override {
            if case .set(let bpm) = override.bpm {
                guard bpm.isFinite, bpm >= 30.0, bpm <= 300.0 else {
                    throw SearchIndexError.invalidInput("user BPM correction must be finite and in [30, 300]")
                }
            }
            if case .set(let root) = override.rootNote {
                if let octave = root.octave, !(-1...8).contains(octave) {
                    throw SearchIndexError.invalidInput("user root-note octave must be in [-1, 8]")
                }
                if let midi = root.midiNote {
                    guard (0...127).contains(midi) else {
                        throw SearchIndexError.invalidInput("user root-note MIDI value must be in [0, 127]")
                    }
                    let expectedOctave = (midi / 12) - 1
                    guard root.octave == expectedOctave, midi == (expectedOctave + 1) * 12 + root.pitchClass else {
                        throw SearchIndexError.invalidInput("user root-note octave and MIDI value are inconsistent")
                    }
                }
            }
            guard override.updatedAt.isFinite else {
                throw SearchIndexError.invalidInput("override timestamp must be finite")
            }
        }
        let std = (entry.path as NSString).standardizingPath
        let upsertSQL = """
        INSERT OR REPLACE INTO file_metadata_overrides (
            path, file_size, mtime,
            bpm_state, bpm,
            key_state, key_tonic, key_mode,
            root_state, root_note_pc, root_note_octave, root_note_midi,
            updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """

        try Self.withTransaction(db: db) {
            if let override, !override.isEmpty {
                try withCachedStatement(upsertSQL) { stmt in
                    var b = SQLBinder(stmt: stmt)
                    b.text(std); b.int64(entry.fileSize); b.double(entry.modificationTime)
                    b.int32(Self.overrideState(override.bpm))
                    if case .set(let value) = override.bpm { b.double(value) } else { b.double(nil) }
                    b.int32(Self.overrideState(override.key))
                    if case .set(let key) = override.key {
                        b.int(key.tonic); b.text(key.mode.rawValue)
                    } else {
                        b.int(nil); b.text(nil)
                    }
                    b.int32(Self.overrideState(override.rootNote))
                    if case .set(let root) = override.rootNote {
                        b.int(root.pitchClass); b.int(root.octave); b.int(root.midiNote)
                    } else {
                        b.int(nil); b.int(nil); b.int(nil)
                    }
                    b.double(override.updatedAt)
                    try Self.stepDone(stmt, db: db)
                }
            } else {
                try withCachedStatement("DELETE FROM file_metadata_overrides WHERE path = ?;") { stmt in
                    var b = SQLBinder(stmt: stmt); b.text(std)
                    try Self.stepDone(stmt, db: db)
                }
            }

            let existing = rawMetadata(forPath: std)
            var effectiveAlreadyWritten = false
            if let override, !override.isEmpty, let baseMetadata {
                var base = baseMetadata.removingUserMetadataOverrides()
                base.path = std
                base.fileSize = entry.fileSize
                base.mtime = entry.modificationTime
                let existingIsSparse = existing.map {
                    $0.duration == nil && $0.sampleRate == nil && $0.formatLabel == nil
                        && $0.noteCount == nil && $0.trackCount == nil
                } ?? false
                let needsBase = existing == nil || existingIsSparse || !AnalysisAuthority.signaturesMatch(
                    existing?.fileSize ?? -1, existing?.mtime ?? -1, entry.fileSize, entry.modificationTime
                )
                if needsBase {
                    try upsertMetadataRecords([base], db: db)
                    effectiveAlreadyWritten = true
                }
            }
            if !effectiveAlreadyWritten, let existing {
                let effective: FileMetadataRecord
                if let override, !override.isEmpty {
                    effective = override.applying(to: existing)
                } else {
                    effective = existing.removingUserMetadataOverrides()
                }
                try updateEffectiveMetadataColumns(effective, path: std, db: db)
            }
        }

        return metadata(forPath: std)
    }

    // MARK: - Pending Background Work Queries (Backed by Partial Queue Indexes)

    private static let fileMetadataJoin = """
    LEFT JOIN file_metadata m ON m.path = f.path AND m.file_size = f.file_size
        AND abs(m.mtime - f.mtime) < 0.001
    """

    // Background analysis consumes reproducible automatic metadata only; user overlays are applied
    // again when the committed results are read by folder/search/inspector projections.
    private static let rawFileMetadataJoin = """
    LEFT JOIN file_metadata m ON m.path = f.path AND m.file_size = f.file_size
        AND abs(m.mtime - f.mtime) < 0.001
    """

    struct AnalysisJob: Sendable {
        let id: Int64
        let entry: FileEntry
        var needsEmbedding = false
        var needsMusical = false
    }

    func metadataJobs(activeLibraryIDs: Set<UUID>, after id: Int64, limit: Int) throws -> [AnalysisJob] {
        try analysisJobs(activeLibraryIDs: activeLibraryIDs, after: id, limit: limit, metadataOnly: true)
    }

    func audioJobs(
        activeLibraryIDs: Set<UUID>, after id: Int64, limit: Int, embeddings: Bool, musical: Bool
    ) throws -> [AnalysisJob] {
        guard embeddings || musical else { return [] }
        return try analysisJobs(activeLibraryIDs: activeLibraryIDs, after: id, limit: limit,
                                metadataOnly: false, embeddings: embeddings, musical: musical)
    }

    private func analysisJobs(
        activeLibraryIDs: Set<UUID>, after id: Int64, limit: Int, metadataOnly: Bool,
        embeddings: Bool = false, musical: Bool = false
    ) throws -> [AnalysisJob] {
        guard let db, !activeLibraryIDs.isEmpty else { return [] }
        let ph = Self.placeholders(activeLibraryIDs.count)
        let sql: String
        if metadataOnly {
            sql = """
            SELECT f.library_id, f.library_name, f.path, f.name, f.parent_path,
                   f.display_parent_path, f.category, f.file_size, f.mtime, f.id
            FROM files f
            WHERE f.library_id IN (\(ph)) AND f.id > ?
              AND f.category IN ('audio', 'midi', 'impulseResponse') AND f.meta_ok = 0
            ORDER BY f.id LIMIT ?;
            """
        } else {
            let needsEmbExpr = embeddings ? "(f.feat_state = 0)" : "0"
            let needsMusExpr = musical ? "(f.category = 'audio' AND f.meta_ok = 1 AND f.mus_state = 0)" : "0"
            let filterExtra = (embeddings && musical) ? "" : (embeddings ? " AND f.feat_state = 0" : " AND f.category = 'audio' AND f.meta_ok = 1 AND f.mus_state = 0")
            sql = """
            SELECT f.library_id, f.library_name, f.path, f.name, f.parent_path,
                   f.display_parent_path, f.category, f.file_size, f.mtime, f.id,
                   \(Self.rawMetadataColumnsOnly), (\(needsEmbExpr)), (\(needsMusExpr))
            FROM files f
            \(Self.rawFileMetadataJoin)
            WHERE f.library_id IN (\(ph)) AND f.id > ?
              AND f.category IN ('audio', 'impulseResponse')
              AND (f.feat_state = 0 OR (f.category = 'audio' AND f.meta_ok = 1 AND f.mus_state = 0))\(filterExtra)
            ORDER BY f.id LIMIT ?;
            """
        }

        var uuidCache: [String: UUID] = [:]
        var libNameCache: [String: String] = [:]
        return try Self.withStatement(sql, db: db) { stmt in
            var b = SQLBinder(stmt: stmt)
            for lib in activeLibraryIDs { b.text(lib.uuidString) }
            b.int64(id); b.int64(Int64(limit))
            var out: [AnalysisJob] = []
            try Self.stepRows(stmt, db: db) { raw in
                var r = SQLRow(stmt: raw)
                var entry = Self.decodeBaseEntry(&r, uuidCache: &uuidCache, libNameCache: &libNameCache)
                let jobID = r.int64()
                var needsEmb = false, needsMus = false
                if !metadataOnly {
                    entry.metadata = Self.decodeMetadata(&r, path: entry.path)
                    needsEmb = r.int32() != 0
                    needsMus = r.int32() != 0
                }
                out.append(AnalysisJob(id: jobID, entry: entry, needsEmbedding: needsEmb, needsMusical: needsMus))
            }
            return out
        }
    }

    func pendingEmbeddingEntries(activeLibraryIDs: Set<UUID>, limit: Int = 100) -> [FileEntry] {
        (try? audioJobs(activeLibraryIDs: activeLibraryIDs, after: 0, limit: limit, embeddings: true, musical: false))?.map(\.entry) ?? []
    }

    func pendingMusicalAnalysisEntries(activeLibraryIDs: Set<UUID>, limit: Int = 50) -> [FileEntry] {
        (try? audioJobs(activeLibraryIDs: activeLibraryIDs, after: 0, limit: limit, embeddings: false, musical: true))?.map(\.entry) ?? []
    }

    // MARK: - Acoustic Embedding Store & Compact Float16 Snapshot IO

    public func upsertEmbedding(
        path: String, fileSize: Int64, mtime: TimeInterval,
        modelVersion: Int, dimensions: Int, vectorFloat16Data: Data,
        status: AnalysisStatus, updatedAt: TimeInterval = Date().timeIntervalSince1970
    ) throws {
        try upsertEmbeddings([
            EmbeddingWriteRecord(
                path: path, fileSize: fileSize, mtime: mtime,
                modelVersion: modelVersion, dimensions: dimensions,
                vectorFloat16Data: vectorFloat16Data, status: status, updatedAt: updatedAt
            )
        ])
    }

    public func upsertEmbeddings(_ records: [EmbeddingWriteRecord]) throws {
        try commitAudioAnalysis(embeddings: records, musical: [])
    }

    private func writeEmbeddings(_ records: [EmbeddingWriteRecord], db: OpaquePointer) throws -> Bool {
        guard !records.isEmpty else { return false }
        let readEmbSQL = "SELECT file_size, mtime, model_version, dimensions, length(vector), status, updated_at FROM audio_embeddings WHERE path = ?;"
        let writeEmbSQL = """
        INSERT OR REPLACE INTO audio_embeddings (
            path, file_size, mtime, model_version, dimensions, vector, status, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?);
        """
        var changed = false
        try withCachedStatement(readEmbSQL) { readStmt in
            try withCachedStatement(writeEmbSQL) { writeStmt in
                for r in records {
                    guard r.modelVersion == FileMetadataRecord.currentEmbeddingModelVersion else { continue }
                    let stdPath = (r.path as NSString).standardizingPath
                    if try hasConflictingFileSignature(path: stdPath, fileSize: r.fileSize, mtime: r.mtime) { continue }
                    sqlite3_reset(readStmt)
                    var rb = SQLBinder(stmt: readStmt); rb.text(stdPath)
                    let existing: ExistingEmbeddingMeta?
                    if sqlite3_step(readStmt) == SQLITE_ROW {
                        var row = SQLRow(stmt: readStmt)
                        existing = ExistingEmbeddingMeta(
                            fileSize: row.int64(), mtime: row.double(), modelVersion: row.int(),
                            dimensions: row.int(), vectorByteLength: row.int(), status: row.analysisStatus(), updatedAt: row.double()
                        )
                    } else {
                        existing = nil
                    }
                    guard AnalysisAuthority.shouldAcceptEmbedding(incoming: r, existing: existing) else { continue }
                    sqlite3_reset(writeStmt)
                    sqlite3_clear_bindings(writeStmt)
                    var wb = SQLBinder(stmt: writeStmt)
                    wb.text(stdPath); wb.int64(r.fileSize); wb.double(r.mtime)
                    wb.int(r.modelVersion); wb.int(r.dimensions); wb.blob(r.vectorFloat16Data)
                    wb.text(r.status.rawValue); wb.double(r.updatedAt)
                    try Self.stepDone(writeStmt, db: db)
                    changed = true
                }
            }
        }
        return changed
    }

    public func embeddingVectorRecord(forPath path: String) -> (data: Data, dimensions: Int, fileSize: Int64, mtime: TimeInterval, modelVersion: Int)? {
        guard db != nil else { return nil }
        let std = (path as NSString).standardizingPath
        let sql = "SELECT vector, dimensions, file_size, mtime, model_version FROM audio_embeddings WHERE path = ? AND model_version = ? AND status = 'done' LIMIT 1;"
        return try? withCachedStatement(sql) { stmt in
            var b = SQLBinder(stmt: stmt); b.text(std); b.int(FileMetadataRecord.currentEmbeddingModelVersion)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            let byteLen = Int(sqlite3_column_bytes(stmt, 0))
            guard byteLen > 0, let rawPtr = sqlite3_column_blob(stmt, 0) else { return nil }
            var r = SQLRow(stmt: stmt, col: 1)
            return (Data(bytes: rawPtr, count: byteLen), r.int(), r.int64(), r.double(), r.int())
        }
    }

    public func embeddingStatus(forPath path: String) -> AnalysisStatus {
        embeddingStatus(path: (path as NSString).standardizingPath)
    }

    func embeddingStatus(for entry: FileEntry) -> AnalysisStatus {
        embeddingStatus(path: entry.path, entry: entry)
    }

    private func embeddingStatus(path: String, entry: FileEntry? = nil) -> AnalysisStatus {
        guard db != nil else { return .pending }
        let sql = "SELECT file_size, mtime, model_version, dimensions, length(vector), status, updated_at FROM audio_embeddings WHERE path = ? AND model_version = ?;"
        let status: AnalysisStatus? = try? withCachedStatement(sql) { stmt -> AnalysisStatus in
            var b = SQLBinder(stmt: stmt); b.text(path); b.int(FileMetadataRecord.currentEmbeddingModelVersion)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return .pending }
            var r = SQLRow(stmt: stmt)
            let meta = ExistingEmbeddingMeta(
                fileSize: r.int64(), mtime: r.double(), modelVersion: r.int(),
                dimensions: r.int(), vectorByteLength: r.int(), status: r.analysisStatus(), updatedAt: r.double()
            )
            if let entry, !AnalysisAuthority.signaturesMatch(meta.fileSize, meta.mtime, entry.fileSize, entry.modificationTime) {
                return .pending
            }
            return meta.effectiveStatus
        }
        return status ?? .pending
    }

    internal struct SimilarityGeneration: Equatable, Sendable {
        let external: Int64
        let local: UInt64
    }

    internal struct SimilaritySeedLookup: Sendable {
        let seedRowID: Int64?
        let vector: [Float]?
        let generation: SimilarityGeneration
    }

    internal func currentSimilarityGeneration() -> SimilarityGeneration {
        let ext = db.flatMap { Self.queryInt64("PRAGMA data_version;", db: $0) } ?? 0
        return SimilarityGeneration(external: ext, local: similarityGeneration)
    }

    internal func lookupSimilaritySeed(path: String, fileSize: Int64, mtime: TimeInterval) -> SimilaritySeedLookup {
        let gen = currentSimilarityGeneration()
        let rowID = fileID(forPath: path)
        guard let stored = embeddingVectorRecord(forPath: path),
              AnalysisAuthority.signaturesMatch(stored.fileSize, stored.mtime, fileSize, mtime),
              let vector = AudioFeatureExtractor.decodeFloat16Vector(stored.data, dimensions: stored.dimensions) else {
            return SimilaritySeedLookup(seedRowID: rowID, vector: nil, generation: gen)
        }
        return SimilaritySeedLookup(seedRowID: rowID, vector: vector, generation: gen)
    }

    func fileID(forPath path: String) -> Int64? {
        guard db != nil else { return nil }
        return try? withCachedStatement("SELECT id FROM files WHERE path = ?;") { stmt in
            var b = SQLBinder(stmt: stmt); b.text(path)
            return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int64(stmt, 0) : nil
        }
    }

    internal func fileNamesByIDs(_ ids: [Int64]) -> [Int64: String] {
        fetchChunkedMap(
            keys: ids,
            buildSQL: { "SELECT id, name FROM files WHERE id IN (\($0));" },
            bindKey: { $0.int64($1) },
            decodeRow: { r in let id = r.int64(); return r.text().map { (id, $0) } }
        )
    }

    /// Covering-index ID scan for folder-scoped similarity subsumption when an all-libraries snapshot is already warm.
    internal func audioFileIDs(activeLibraryIDs: Set<UUID>, folderPrefix: String) throws -> (ids: Set<Int64>, totalAudio: Int) {
        guard let db, !activeLibraryIDs.isEmpty else { return ([], 0) }
        let range = Self.prefixRange(for: folderPrefix)
        let ph = Self.placeholders(activeLibraryIDs.count)
        let sql = "SELECT id, feat_state FROM files WHERE library_id IN (\(ph)) AND category IN ('audio', 'impulseResponse') AND path >= ? AND path < ?;"
        var ids = Set<Int64>()
        var total = 0
        try Self.withStatement(sql, db: db) { stmt in
            var b = SQLBinder(stmt: stmt)
            for id in activeLibraryIDs { b.text(id.uuidString) }
            b.text(range.low); b.text(range.high)
            try Self.stepRows(stmt, db: db) { raw in
                total += 1
                if sqlite3_column_int(raw, 1) == 1 { ids.insert(sqlite3_column_int64(raw, 0)) }
            }
        }
        return (ids, total)
    }

    private static func embeddingScanSQL(libraryCount: Int, folderPrefix: String?) -> String {
        let ph = placeholders(libraryCount)
        var whereClauses = ["f.library_id IN (\(ph))", "e.model_version = ?", "e.status = 'done'", "e.dimensions = ?"]
        if folderPrefix != nil { whereClauses.append("(f.path >= ? AND f.path < ?)") }
        let fromClause = folderPrefix == nil
            ? "FROM audio_embeddings e CROSS JOIN files f ON f.path = e.path AND f.file_size = e.file_size AND abs(f.mtime - e.mtime) < 0.001"
            : "FROM files f CROSS JOIN audio_embeddings e ON e.path = f.path AND e.file_size = f.file_size AND abs(e.mtime - f.mtime) < 0.001"
        return "SELECT f.id, e.vector \(fromClause) WHERE \(whereClauses.joined(separator: " AND "));"
    }

    private static func bindEmbeddingScan(
        _ b: inout SQLBinder, libraryIDs: Set<UUID>, dimensions: Int, folderPrefix: String?
    ) {
        for id in libraryIDs { b.text(id.uuidString) }
        b.int(FileMetadataRecord.currentEmbeddingModelVersion); b.int(dimensions)
        if let folderPrefix {
            let range = prefixRange(for: folderPrefix)
            b.text(range.low); b.text(range.high)
        }
    }

    /// Loads compact Float16 (`[UInt16]`) embedding vectors directly via `memcpy` — half the memory footprint of Float32
    /// and zero `vImage` work during SQLite I/O. Also tracks `maxRowNorm` in L1 while copying so exact FP16 screening
    /// has an unconditional mathematical error bound even for arbitrary non-unit vectors.
    internal func loadCompactSimilaritySnapshot(
        scope: SimilarityScope
    ) throws -> (snapshot: CompactSimilaritySnapshot, generation: SimilarityGeneration) {
        guard let db, scope.dimensions > 0, !scope.libraryIDs.isEmpty else {
            return (CompactSimilaritySnapshot(scope: scope, fileIDs: [], float16Matrix: [], dimensions: scope.dimensions, totalAudio: 0, maxRowNorm: 0), currentSimilarityGeneration())
        }
        let gen = currentSimilarityGeneration()
        let totalAudio = audioFileCount(activeLibraryIDs: scope.libraryIDs, folderPrefix: scope.folder)
        let expectedRows = countAudioFiles(activeLibraryIDs: scope.libraryIDs, folderPrefix: scope.folder, extraWhere: " AND feat_state = 1")
        let sql = Self.embeddingScanSQL(libraryCount: scope.libraryIDs.count, folderPrefix: scope.folder)
        let dims = scope.dimensions
        let expectedByteLen = dims * MemoryLayout<UInt16>.stride

        var ids: [Int64] = []
        ids.reserveCapacity(expectedRows)
        var capacityRows = max(expectedRows, 16)
        var flat = [UInt16](unsafeUninitializedCapacity: capacityRows * dims) { _, c in c = capacityRows * dims }
        var rowCount = 0
        var maxNormSq: Float = 0

        try Self.withStatement(sql, db: db) { stmt in
            var b = SQLBinder(stmt: stmt)
            Self.bindEmbeddingScan(&b, libraryIDs: scope.libraryIDs, dimensions: dims, folderPrefix: scope.folder)
            try Self.stepRows(stmt, db: db) { row in
                if rowCount & 1023 == 0 { try Task.checkCancellation() }
                let byteLen = Int(sqlite3_column_bytes(row, 1))
                guard byteLen == expectedByteLen, let rawPtr = sqlite3_column_blob(row, 1) else { return }
                if rowCount == capacityRows {
                    let nextCapacity = capacityRows + max(256, capacityRows >> 1)
                    flat.append(contentsOf: repeatElement(0, count: (nextCapacity - capacityRows) * dims))
                    capacityRows = nextCapacity
                }
                ids.append(sqlite3_column_int64(row, 0))
                _ = flat.withUnsafeMutableBufferPointer { dstBuf in
                    memcpy(dstBuf.baseAddress!.advanced(by: rowCount * dims), rawPtr, expectedByteLen)
                }
                let normSq = SimilaritySearchEngine.approxFloat16RowNormSq(rawPtr: rawPtr, dimensions: dims)
                if !normSq.isFinite { maxNormSq = .infinity }
                else if normSq > maxNormSq { maxNormSq = normSq }
                rowCount += 1
            }
        }
        if flat.count > rowCount * dims { flat.removeLast(flat.count - rowCount * dims) }
        // Inflate norm bound slightly (+5%) to cover binary16 accumulation rounding during normSq.
        let maxRowNorm: Float = maxNormSq.isFinite ? sqrt(maxNormSq * 1.05) : .infinity
        return (CompactSimilaritySnapshot(scope: scope, fileIDs: ids, float16Matrix: flat, dimensions: dims, totalAudio: totalAudio, maxRowNorm: maxRowNorm), gen)
    }

    public func entriesWithMetadataByPaths(_ paths: [String]) -> [String: FileEntry] {
        var uuidCache: [String: UUID] = [:]
        var libNameCache: [String: String] = [:]
        return fetchChunkedMap(
            keys: paths,
            buildSQL: { "SELECT \(Self.entryWithMetadataAndUsageColumns) FROM files f \(Self.fileMetadataJoin) LEFT JOIN file_usage u ON u.path = f.path WHERE f.path IN (\($0));" },
            bindKey: { $0.text($1) },
            decodeRow: { r in
                var entry = Self.decodeBaseEntry(&r, uuidCache: &uuidCache, libNameCache: &libNameCache)
                entry.metadata = Self.decodeMetadata(&r, path: entry.path)
                entry.usageStats = Self.decodeUsage(&r, path: entry.path)
                return (entry.path, entry)
            }
        )
    }

    public func audioFileCount(activeLibraryIDs: Set<UUID>, folderPrefix: String? = nil) -> Int {
        countAudioFiles(activeLibraryIDs: activeLibraryIDs, folderPrefix: folderPrefix, extraWhere: "")
    }

    private func countAudioFiles(activeLibraryIDs: Set<UUID>, folderPrefix: String?, extraWhere: String) -> Int {
        guard let db, !activeLibraryIDs.isEmpty else { return 0 }
        let ph = Self.placeholders(activeLibraryIDs.count)
        var sql = "SELECT COUNT(*) FROM files WHERE library_id IN (\(ph)) AND category IN ('audio', 'impulseResponse')\(extraWhere)"
        if folderPrefix != nil { sql += " AND path >= ? AND path < ?" }
        return Int(Self.queryInt64(sql, db: db) { b in
            for id in activeLibraryIDs { b.text(id.uuidString) }
            if let folderPrefix {
                let range = Self.prefixRange(for: folderPrefix)
                b.text(range.low); b.text(range.high)
            }
        } ?? 0)
    }

    // MARK: - Usage History Store (Recorded strictly on accepted D&D completions)

    public func recordDropUsage(
        entries: [FileEntry],
        at timestamp: TimeInterval = Date().timeIntervalSince1970
    ) throws {
        guard let db, !entries.isEmpty else { return }
        let sql = """
        INSERT INTO file_usage (
            path, use_count, last_used_at, first_used_at,
            file_name, display_parent_path, library_id, library_name,
            category, file_size, mtime
        ) VALUES (?, 1, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(path) DO UPDATE SET
            use_count = file_usage.use_count + 1,
            last_used_at = MAX(file_usage.last_used_at, excluded.last_used_at),
            file_name = excluded.file_name,
            display_parent_path = excluded.display_parent_path,
            library_id = COALESCE(excluded.library_id, file_usage.library_id),
            library_name = COALESCE(excluded.library_name, file_usage.library_name),
            category = excluded.category,
            file_size = excluded.file_size,
            mtime = excluded.mtime;
        """
        try Self.withTransaction(db: db) {
            try withCachedStatement(sql) { stmt in
                var seen = Set<String>()
                for entry in entries where !entry.isDirectory {
                    guard seen.insert(entry.path).inserted else { continue }
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    var b = SQLBinder(stmt: stmt)
                    b.text(entry.path); b.double(timestamp); b.double(timestamp)
                    b.text(entry.name); b.text(entry.displayParentPath)
                    b.text(entry.libraryID?.uuidString); b.text(entry.libraryName)
                    b.text(entry.category.rawValue); b.int64(entry.fileSize); b.double(entry.modificationTime)
                    try Self.stepDone(stmt, db: db)
                }
            }
        }
    }

    public func usageStats(forPath path: String) -> FileUsageStats? {
        guard db != nil else { return nil }
        let std = (path as NSString).standardizingPath
        return try? withCachedStatement("SELECT use_count, last_used_at, first_used_at FROM file_usage WHERE path = ? LIMIT 1;") { stmt in
            var b = SQLBinder(stmt: stmt); b.text(std)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            var r = SQLRow(stmt: stmt)
            return Self.decodeUsage(&r, path: std)
        }
    }

    public func usageStatsByPaths(_ paths: [String]) -> [String: FileUsageStats] {
        fetchChunkedMap(
            keys: paths,
            buildSQL: { "SELECT path, use_count, last_used_at, first_used_at FROM file_usage WHERE path IN (\($0));" },
            bindKey: { $0.text($1) },
            decodeRow: { r in r.text().flatMap { p in Self.decodeUsage(&r, path: p).map { (p, $0) } } }
        )
    }

    /// Fetches usage rows inside the SQLite actor, then probes disk availability (`access(2)`) off the actor
    /// so sleeping external volumes never stall database queries.
    nonisolated public func recentlyUsedEntries(limit: Int = 120) async -> [RecentlyUsedEntry] {
        let raw = await fetchRecentlyUsedRows(limit: limit)
        return raw.map { item in
            RecentlyUsedEntry(entry: item.entry, stats: item.stats, isAvailableOnDisk: access(item.entry.path, F_OK) == 0)
        }
    }

    private func fetchRecentlyUsedRows(limit: Int) -> [(entry: FileEntry, stats: FileUsageStats)] {
        guard let db else { return [] }
        let sql = """
        SELECT u.path, u.use_count, u.last_used_at, u.first_used_at,
               u.file_name, u.display_parent_path, u.library_id, u.library_name,
               u.category, u.file_size, u.mtime,
               \(Self.metadataColumnsOnly)
        FROM file_usage u
        LEFT JOIN file_metadata m ON m.path = u.path
        ORDER BY u.last_used_at DESC, u.use_count DESC
        LIMIT ?;
        """
        return (try? withCachedStatement(sql) { stmt in
            var b = SQLBinder(stmt: stmt); b.int32(Int32(limit))
            var results: [(entry: FileEntry, stats: FileUsageStats)] = []
            try Self.stepRows(stmt, db: db) { raw in
                var r = SQLRow(stmt: raw)
                let path = r.requiredText()
                let stats = FileUsageStats(preStandardizedPath: path, useCount: r.int(), lastUsedAt: r.double(), firstUsedAt: r.double())
                let fileName = r.text() ?? URL(fileURLWithPath: path).lastPathComponent
                let displayParent = r.requiredText()
                let libID = r.text().flatMap(UUID.init(uuidString:))
                let libName = r.text()
                let category = r.category()
                let fileSize = r.int64()
                let mtime = r.double()
                let meta = Self.decodeMetadata(&r, path: path)
                let parentPath = (path as NSString).deletingLastPathComponent
                let entry = FileEntry(
                    preStandardizedPath: path, name: fileName, parentPath: parentPath,
                    displayParentPath: displayParent.isEmpty ? parentPath : displayParent,
                    libraryID: libID, libraryName: libName, category: category,
                    fileSize: fileSize, modificationTime: mtime, isDirectory: false,
                    metadata: meta, usageStats: stats
                )
                results.append((entry, stats))
            }
            return results
        }) ?? []
    }

    public func usageHistoryCount() -> Int {
        guard let db else { return 0 }
        return Int(Self.queryInt64("SELECT COUNT(*) FROM file_usage;", db: db) ?? 0)
    }

    public func removeUsageHistory(path: String) throws {
        guard let db else { return }
        let std = (path as NSString).standardizingPath
        try withCachedStatement("DELETE FROM file_usage WHERE path = ?;") { stmt in
            var b = SQLBinder(stmt: stmt); b.text(std)
            try Self.stepDone(stmt, db: db)
        }
    }

    public func clearUsageHistory() throws {
        guard let db else { return }
        try Self.execSQL("DELETE FROM file_usage;", db: db)
    }

    // MARK: - Diagnostics & Cache Management (Covering Index O(groups) + Cache)

    public func resetAnalysisCaches() throws {
        guard let db else { return }
        try Self.withTransaction(db: db) {
            // Metadata rows for corrected unregistered files are the base needed to reapply user data;
            // unlike registered rows, background indexing cannot recreate them after a cache reset.
            try Self.execSQL("""
            DELETE FROM file_metadata
            WHERE path NOT IN (
                SELECT o.path
                FROM file_metadata_overrides o
                LEFT JOIN files f ON f.path = o.path
                WHERE f.path IS NULL
            );
            """, db: db)
            try Self.execSQL("DELETE FROM audio_embeddings;", db: db)
            try Self.execSQL("UPDATE files SET meta_ok = 0, feat_state = 0, mus_state = 0;", db: db)
        }
        similarityGeneration &+= 1
    }

    public func musicalPendingCount(activeLibraryIDs: Set<UUID>) -> Int {
        guard let db, !activeLibraryIDs.isEmpty, !Task.isCancelled else { return 0 }
        let sql = "SELECT COUNT(*) FROM files WHERE library_id IN (\(Self.placeholders(activeLibraryIDs.count))) AND category = 'audio' AND mus_state = 0;"
        return Int(Self.queryInt64(sql, db: db) { b in for id in activeLibraryIDs { b.text(id.uuidString) } } ?? 0)
    }

    public func analysisProgressSummary(activeLibraryIDs: Set<UUID>) -> AnalysisProgressSummary {
        guard let db else { return AnalysisProgressSummary() }
        let dbBytes = Self.databaseFileSizeBytes(path: databasePath)
        guard !activeLibraryIDs.isEmpty else { return AnalysisProgressSummary(databaseSizeBytes: dbBytes) }
        let dataVer = Self.queryInt64("PRAGMA data_version;", db: db)
        let changes = sqlite3_total_changes64(db)
        if let cached = cachedSummary, cached.external == dataVer, cached.local == changes,
           cached.libraries == activeLibraryIDs {
            var summary = cached.counts
            summary.databaseSizeBytes = dbBytes
            return summary
        }

        let sql = """
        SELECT category, meta_ok, feat_state, mus_state, COUNT(*)
        FROM files
        WHERE library_id IN (\(Self.placeholders(activeLibraryIDs.count)))
        GROUP BY library_id, category, mus_state, feat_state, meta_ok;
        """
        var totalFiles = 0, metaEligible = 0, totalAudio = 0, metaIndexed = 0
        var embReady = 0, embFailed = 0, embNA = 0
        var musDone = 0, musNA = 0, musPending = 0, musFailed = 0

        let completed: Void? = try? Self.withStatement(sql, db: db) { stmt in
            var b = SQLBinder(stmt: stmt)
            for id in activeLibraryIDs { b.text(id.uuidString) }
            try Self.stepRows(stmt, db: db) { raw in
                var r = SQLRow(stmt: raw)
                let cat = r.category()
                let metaOK = r.int32() != 0
                let feat = r.int32()
                let mus = r.int32()
                let cnt = r.int()

                totalFiles += cnt
                if cat == .audio || cat == .impulseResponse || cat == .midi {
                    metaEligible += cnt
                    if metaOK { metaIndexed += cnt }
                }
                if cat == .audio || cat == .impulseResponse {
                    totalAudio += cnt
                    switch feat {
                    case 1: embReady += cnt
                    case 2: embFailed += cnt
                    case 3: embNA += cnt
                    default: break
                    }
                }
                if cat == .audio {
                    switch mus {
                    case 0: musPending += cnt
                    case 1: musDone += cnt
                    case 2: musFailed += cnt
                    case 3: musNA += cnt
                    default: break
                    }
                }
            }
        }

        let summary = AnalysisProgressSummary(
            totalFiles: totalFiles, totalAudioFiles: totalAudio, metadataIndexedCount: metaIndexed,
            embeddingsReadyCount: embReady, musicalAnalyzedCount: musDone,
            musicalNotApplicableCount: musNA, musicalPendingCount: musPending,
            databaseSizeBytes: dbBytes, metadataEligibleCount: metaEligible,
            embeddingsFailedCount: embFailed, embeddingsNotApplicableCount: embNA,
            musicalFailedCount: musFailed
        )
        if completed != nil, let dataVer { cachedSummary = (dataVer, changes, activeLibraryIDs, summary) }
        return summary
    }

    private static func databaseFileSizeBytes(path: String) -> Int64 {
        guard path != ":memory:" else { return 0 }
        var total: Int64 = 0
        for suffix in ["", "-wal", "-shm"] {
            var info = stat()
            if stat(path + suffix, &info) == 0 { total += info.st_size }
        }
        return total
    }

    // MARK: - Sequential Column Projections & Decoders

    private static let metadataColumnCount: Int32 = 32

    // Materialized read/search projection. Automatic columns remain reproducible evidence;
    // these mirrored columns apply the user override overlay without a per-row override join.
    private static let effectiveMetadataColumnCount: Int32 = 13
    private static let effectiveBPMColumn = "m.eff_bpm"
    private static let effectiveBPMSourceColumn = "m.eff_bpm_source"
    private static let effectiveBPMConfidenceColumn = "m.eff_bpm_confidence"
    private static let effectiveBPMConflictColumn = "m.eff_bpm_conflict_note"
    private static let effectiveKeyTonicColumn = "m.eff_key_tonic"
    private static let effectiveKeyModeColumn = "m.eff_key_mode"
    private static let effectiveKeySourceColumn = "m.eff_key_source"
    private static let effectiveKeyConfidenceColumn = "m.eff_key_confidence"
    private static let effectiveRootPCColumn = "m.eff_root_note_pc"
    private static let effectiveRootOctaveColumn = "m.eff_root_note_octave"
    private static let effectiveRootMIDIColumn = "m.eff_root_note_midi"
    private static let effectiveRootSourceColumn = "m.eff_root_note_source"
    private static let effectiveRootConfidenceColumn = "m.eff_root_note_confidence"

    private static let rawMetadataColumnsOnly = """
    m.file_size, m.mtime,
    m.duration, m.sample_rate, m.bit_depth, m.channels, m.format_label, m.bit_rate,
    m.note_count, m.track_count, m.time_signature,
    m.title, m.artist, m.album, m.genre, m.comment,
    m.bpm, m.bpm_source, m.bpm_confidence, m.bpm_conflict_note,
    m.key_tonic, m.key_mode, m.key_source, m.key_confidence,
    m.root_note_pc, m.root_note_octave, m.root_note_midi, m.root_note_source, m.root_note_confidence,
    m.musical_analysis_status, m.updated_at, m.midi_preview_bpm
    """

    private static let metadataColumnsOnly = """
    m.file_size, m.mtime,
    m.duration, m.sample_rate, m.bit_depth, m.channels, m.format_label, m.bit_rate,
    m.note_count, m.track_count, m.time_signature,
    m.title, m.artist, m.album, m.genre, m.comment,
    \(effectiveBPMColumn), \(effectiveBPMSourceColumn), \(effectiveBPMConfidenceColumn), \(effectiveBPMConflictColumn),
    \(effectiveKeyTonicColumn), \(effectiveKeyModeColumn), \(effectiveKeySourceColumn), \(effectiveKeyConfidenceColumn),
    \(effectiveRootPCColumn), \(effectiveRootOctaveColumn), \(effectiveRootMIDIColumn), \(effectiveRootSourceColumn), \(effectiveRootConfidenceColumn),
    m.musical_analysis_status, m.updated_at, m.midi_preview_bpm
    """

    private static let entryWithMetadataColumns = """
    f.library_id, f.library_name, f.path, f.name, f.parent_path,
    f.display_parent_path, f.category, f.file_size, f.mtime,
    \(metadataColumnsOnly)
    """

    private static let entryWithMetadataAndUsageColumns = """
    \(entryWithMetadataColumns),
    u.use_count, u.last_used_at, u.first_used_at
    """

    private static func decodeBaseEntry(
        _ r: inout SQLRow,
        uuidCache: inout [String: UUID],
        libNameCache: inout [String: String]
    ) -> FileEntry {
        let libIDStr = r.requiredText()
        let libID: UUID?
        if let cached = uuidCache[libIDStr] {
            libID = cached
        } else if let parsed = UUID(uuidString: libIDStr) {
            uuidCache[libIDStr] = parsed
            libID = parsed
        } else {
            libID = nil
        }

        let rawLibName = r.requiredText()
        let libName: String?
        if rawLibName.isEmpty {
            libName = nil
        } else if let cached = libNameCache[rawLibName] {
            libName = cached
        } else {
            libNameCache[rawLibName] = rawLibName
            libName = rawLibName
        }

        return FileEntry(
            preStandardizedPath: r.requiredText(),
            name: r.requiredText(),
            parentPath: r.requiredText(),
            displayParentPath: r.requiredText(),
            libraryID: libID,
            libraryName: libName,
            category: r.category(),
            fileSize: r.int64(),
            modificationTime: r.double(),
            isDirectory: false
        )
    }

    private static func decodeMetadata(_ r: inout SQLRow, path: String) -> FileMetadataRecord? {
        if r.isNull() {
            r.skip(metadataColumnCount)
            return nil
        }
        let fileSize = r.int64(), mtime = r.double()
        let duration = r.optDouble(), sampleRate = r.optDouble(), bitDepth = r.optInt()
        let channels = r.optInt(), formatLabel = r.text(), bitRate = r.optInt()
        let noteCount = r.optInt(), trackCount = r.optInt(), timeSignature = r.text()
        let title = r.text(), artist = r.text(), album = r.text(), genre = r.text(), comment = r.text()
        let bpm = r.optDouble(), bpmSource = r.metadataSource(), bpmConfidence = r.optDouble(), bpmConflictNote = r.text()
        let keyTonic = r.optInt(), keyMode = r.musicalMode(), keySource = r.metadataSource(), keyConfidence = r.optDouble()
        let musicalKey: MusicalKey? = (keyTonic != nil && keyMode != nil) ? MusicalKey(tonic: keyTonic!, mode: keyMode!) : nil
        let rootPC = r.optInt(), rootOct = r.optInt(), rootMIDI = r.optInt()
        let rootNote: RootNote? = rootPC.map { RootNote(pitchClass: $0, octave: rootOct, midiNote: rootMIDI) }
        let rootNoteSource = r.metadataSource(), rootNoteConfidence = r.optDouble()
        let musicalStatus = r.analysisStatus(), updatedAt = r.double(), midiPreviewBPM = r.optDouble()

        return FileMetadataRecord(payload: FileMetadataRecord.Payload(
            path: path, fileSize: fileSize, mtime: mtime,
            duration: duration, sampleRate: sampleRate, bitDepth: bitDepth, channels: channels,
            formatLabel: formatLabel, bitRate: bitRate, noteCount: noteCount, trackCount: trackCount,
            timeSignature: timeSignature, title: title, artist: artist, album: album, genre: genre,
            comment: comment, bpm: bpm, bpmSource: bpmSource, bpmConfidence: bpmConfidence,
            bpmConflictNote: bpmConflictNote, midiPreviewBPM: midiPreviewBPM, musicalKey: musicalKey,
            keySource: keySource, keyConfidence: keyConfidence, rootNote: rootNote,
            rootNoteSource: rootNoteSource, rootNoteConfidence: rootNoteConfidence,
            musicalAnalysisStatus: musicalStatus, updatedAt: updatedAt
        ))
    }

    private static func decodeUsage(_ r: inout SQLRow, path: String) -> FileUsageStats? {
        if r.isNull() {
            r.skip(3)
            return nil
        }
        return FileUsageStats(preStandardizedPath: path, useCount: r.int(), lastUsedAt: r.double(), firstUsedAt: r.double())
    }
}
