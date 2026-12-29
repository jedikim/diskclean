import Foundation
import SQLite3

public enum MoveMethod: String, Codable, Sendable {
    case trash
    /// External storage. Records have called it "nas" since the first version.
    case storage = "nas"

    public var label: String { self == .trash ? String(localized: "Trash") : String(localized: "External storage") }
}

public enum DeletionState: String, Sendable {
    case pending, moved, restored, purged, failed

    public var label: String {
        switch self {
        case .pending: String(localized: "In progress")
        case .moved: String(localized: "Kept")
        case .restored: String(localized: "Restored")
        case .purged: String(localized: "Deleted")
        case .failed: String(localized: "Failed")
        }
    }
}

public struct ContentEntry: Equatable, Sendable {
    public let path: String
    public let size: UInt64
}

/// What to record before deleting
public struct DeletionDraft {
    public var path: String
    public var name: String
    public var isDirectory: Bool
    public var size: UInt64
    public var files: UInt64
    public var kinds = KindSizes()
    public var category: CleanCategory
    public var ruleID: String
    public var reason: String
    public var method: MoveMethod
    public var inode: UInt64
    public var isBundle = false
    public var contents: [ContentEntry] = []
    public var storage: StorageLocation?
}

public struct DeletionRecord: Identifiable, Equatable, Sendable {
    public let id: Int64
    public let path: String
    public let name: String
    public let isDirectory: Bool
    public let size: UInt64
    public let files: UInt64
    public let kinds: KindSizes
    public let category: CleanCategory
    public let ruleID: String
    public let reason: String
    public let method: MoveMethod
    public let state: DeletionState
    public let destination: String?
    public let sha256: String?
    public let inode: UInt64
    public let isBundle: Bool
    public let note: String?
    public let createdAt: Date
    /// Hidden place where the original waits during a move. Work resumes from here after an interruption.
    public let staging: String?
    let phase: MovePhase?
    /// Which storage it went to. nil for the Trash and for records of the first version.
    public let storage: StorageLocation?
}

/// How far a move, restore or deletion got
enum MovePhase: String, Sendable {
    /// The copy in storage is verified and the original is still intact
    case copied
    /// The last comparison is done and the original is being deleted
    case deleting
    /// Gathered temporary items are on their way to the Trash
    case trashing
    /// Being restored; `staging` holds the place it goes to
    case restoring
    /// Being deleted for good
    case purging
}

public struct FrequentDeletion: Identifiable, Equatable, Sendable {
    public let path: String
    public let count: Int
    public let bytes: UInt64
    public let last: Date
    public var id: String { path }
}

public struct ScanRecord: Identifiable, Equatable, Sendable {
    public let id: Int64
    public let finishedAt: Date
    public let seconds: Double
    public let files: UInt64
    public let bytes: UInt64
    public let recommended: UInt64
    public let diskFree: UInt64
    public let fullAccess: Bool
}

public struct StoreError: LocalizedError {
    let message: String
    public var errorDescription: String? { String(localized: "Record database error: \(message)") }
}

/// Records of scans and deletions. Safe to call from any thread.
public final class HistoryStore: @unchecked Sendable {
    public static var defaultDirectory: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/DiskClean")
    }

    private static let keptScans = 20
    private static let columns = "id,path,name,is_dir,size,files,kinds,category,rule_id,reason,method,state,destination,sha256,inode,is_bundle,note,created,staging,phase,storage"
    private static let sizeThreshold: UInt64 = 50_000_000
    private let lock = NSLock()
    private var db: OpaquePointer?
    private var instanceLock: Int32 = -1

    public init(directory: URL = HistoryStore.defaultDirectory) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Keeps two copies of the app from editing each other's records. Released when the app quits.
        instanceLock = open(directory.appendingPathComponent("lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard instanceLock >= 0, flock(instanceLock, LOCK_EX | LOCK_NB) == 0 else {
            throw StoreError(message: String(localized: "DiskClean is already open. Use the window that is open"))
        }
        let file = directory.appendingPathComponent("history.sqlite").path
        guard sqlite3_open_v2(file, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            throw StoreError(message: db.map { String(cString: sqlite3_errmsg($0)) } ?? String(localized: "cannot open"))
        }
        sqlite3_busy_timeout(db, 5_000)
        try execute("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA fullfsync=ON; PRAGMA foreign_keys=ON;")
        try execute("""
            CREATE TABLE IF NOT EXISTS scans(
              id INTEGER PRIMARY KEY, started REAL NOT NULL, finished REAL NOT NULL, files INTEGER NOT NULL,
              directories INTEGER NOT NULL, bytes INTEGER NOT NULL, denied INTEGER NOT NULL, full_access INTEGER NOT NULL,
              disk_total INTEGER NOT NULL, disk_free INTEGER NOT NULL, recommended INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS scan_sizes(
              scan_id INTEGER NOT NULL REFERENCES scans(id) ON DELETE CASCADE, path TEXT NOT NULL, size INTEGER NOT NULL,
              PRIMARY KEY(scan_id, path)) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS deletions(
              id INTEGER PRIMARY KEY, path TEXT NOT NULL, name TEXT NOT NULL, is_dir INTEGER NOT NULL, size INTEGER NOT NULL,
              files INTEGER NOT NULL, kinds TEXT NOT NULL, category TEXT NOT NULL, rule_id TEXT NOT NULL, reason TEXT NOT NULL,
              method TEXT NOT NULL, state TEXT NOT NULL, destination TEXT, sha256 TEXT, inode INTEGER NOT NULL,
              is_bundle INTEGER NOT NULL, note TEXT, created REAL NOT NULL, updated REAL NOT NULL);
            CREATE INDEX IF NOT EXISTS deletions_path ON deletions(path);
            CREATE INDEX IF NOT EXISTS deletions_created ON deletions(created);
            CREATE TABLE IF NOT EXISTS deletion_items(
              deletion_id INTEGER NOT NULL REFERENCES deletions(id) ON DELETE CASCADE, path TEXT NOT NULL, size INTEGER NOT NULL,
              PRIMARY KEY(deletion_id, path)) WITHOUT ROWID;
            """)
        // Adds new columns to a database from an earlier version.
        let existing = Set(try query("SELECT name FROM pragma_table_info('deletions')", []) { $0.text(0) })
        for column in ["staging", "phase", "storage"] where !existing.contains(column) {
            try execute("ALTER TABLE deletions ADD COLUMN \(column) TEXT")
        }
        try execute("CREATE TABLE IF NOT EXISTS settings(key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID; PRAGMA user_version=3;")
    }

    deinit {
        sqlite3_close_v2(db)
        if instanceLock >= 0 { close(instanceLock) }
    }

    // MARK: Deletions

    /// Call right before moving. Even if the app dies, the record says what it was doing.
    public func begin(_ draft: DeletionDraft) throws -> Int64 {
        try transaction {
            let kinds = Dictionary(uniqueKeysWithValues: FileKind.allCases
                .filter { draft.kinds[$0] > 0 }.map { (String($0.rawValue), draft.kinds[$0]) })
            let json = String(decoding: try JSONEncoder().encode(kinds), as: UTF8.self)
            let now = Date().timeIntervalSince1970
            try run("""
                INSERT INTO deletions(path,name,is_dir,size,files,kinds,category,rule_id,reason,method,state,inode,is_bundle,created,updated,storage)
                VALUES(?,?,?,?,?,?,?,?,?,?,'pending',?,?,?,?,?)
                """, [draft.path, draft.name, draft.isDirectory, draft.size, draft.files, json, draft.category.rawValue,
                      draft.ruleID, draft.reason, draft.method.rawValue, draft.inode, draft.isBundle, now, now, try Self.encoded(draft.storage)])
            let id = sqlite3_last_insert_rowid(db)
            for item in draft.contents {
                try run("INSERT OR IGNORE INTO deletion_items VALUES(?,?,?)", [id, item.path, item.size])
            }
            return id
        }
    }

    public func finish(_ id: Int64, destination: String, inode: UInt64, sha256: String? = nil, note: String? = nil) throws {
        try locked {
            try run("UPDATE deletions SET state='moved', destination=?, inode=?, sha256=COALESCE(?,sha256), note=?, staging=NULL, phase=NULL, updated=? WHERE id=?",
                    [destination, inode, sha256, note, Date().timeIntervalSince1970, id])
        }
    }

    /// Call before touching the original. Even if the app dies, the record says where the copy and the original are.
    func recordCopy(_ id: Int64, destination: String, sha256: String, staging: String) throws {
        try locked {
            try run("UPDATE deletions SET destination=?, sha256=?, staging=?, phase='copied', updated=? WHERE id=?",
                    [destination, sha256, staging, Date().timeIntervalSince1970, id])
        }
    }

    func setStaging(_ id: Int64, _ path: String?, inode: UInt64? = nil) throws {
        try locked { try run("UPDATE deletions SET staging=?, inode=COALESCE(?,inode) WHERE id=?", [path, inode, id]) }
    }

    func setPhase(_ id: Int64, _ phase: MovePhase?, staging: String? = nil) throws {
        try locked { try run("UPDATE deletions SET phase=?, staging=COALESCE(?,staging) WHERE id=?", [phase?.rawValue, staging, id]) }
    }

    /// Back to the state before a restore or a deletion started
    func clearPhase(_ id: Int64, note: String? = nil) throws {
        try locked { try run("UPDATE deletions SET phase=NULL, staging=NULL, note=COALESCE(?,note) WHERE id=?", [note, id]) }
    }

    /// For when the copy was discarded. A bundle of temporary items is still where it was gathered, so that place is kept.
    func forgetCopy(_ id: Int64) throws {
        try locked {
            try run("UPDATE deletions SET destination=NULL, sha256=NULL, phase=NULL, staging=CASE WHEN is_bundle THEN staging END WHERE id=?", [id])
        }
    }

    /// Unfinished work: moves, restores and deletions that were under way
    func unfinished() throws -> [DeletionRecord] {
        try locked {
            try query("SELECT \(Self.columns) FROM deletions WHERE state='pending' OR (state='moved' AND phase IS NOT NULL) ORDER BY id", [], Self.record)
        }
    }

    public func setState(_ id: Int64, _ state: DeletionState, note: String? = nil) throws {
        try locked {
            try run("UPDATE deletions SET state=?, note=?, phase=NULL, staging=NULL, updated=? WHERE id=?",
                    [state.rawValue, note, Date().timeIntervalSince1970, id])
        }
    }

    public func deletions(search: String = "", limit: Int = 2_000) throws -> [DeletionRecord] {
        try locked {
            let escaped = "%" + search.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_") + "%"
            // Korean file names are stored in two forms (NFC and NFD), so look for both.
            let nfc = escaped.precomposedStringWithCanonicalMapping, nfd = escaped.decomposedStringWithCanonicalMapping
            return try query("""
                SELECT \(Self.columns)
                FROM deletions d WHERE ?='' OR path LIKE ? ESCAPE '\\' OR path LIKE ? ESCAPE '\\'
                  OR EXISTS(SELECT 1 FROM deletion_items i WHERE i.deletion_id=d.id AND (i.path LIKE ? ESCAPE '\\' OR i.path LIKE ? ESCAPE '\\'))
                ORDER BY created DESC, id DESC LIMIT ?
                """, [search, nfc, nfd, nfc, nfd, limit], Self.record)
        }
    }

    /// Everything still kept in the Trash or in storage
    public func held(_ method: MoveMethod) throws -> [DeletionRecord] {
        try locked {
            try query("""
                SELECT \(Self.columns)
                FROM deletions WHERE state='moved' AND method=? ORDER BY created DESC, id DESC
                """, [method.rawValue], Self.record)
        }
    }

    public func deletion(_ id: Int64) throws -> DeletionRecord? {
        try locked {
            try query("""
                SELECT \(Self.columns)
                FROM deletions WHERE id=?
                """, [id], Self.record).first
        }
    }

    public func contents(of id: Int64) throws -> [ContentEntry] {
        try locked {
            try query("SELECT path,size FROM deletion_items WHERE deletion_id=? ORDER BY size DESC", [id]) {
                ContentEntry(path: $0.text(0), size: $0.uint(1))
            }
        }
    }

    /// How often each path was deleted. Restored and failed ones do not count.
    public func timesDeleted() throws -> [String: Int] {
        try locked {
            let rows = try query("SELECT path,COUNT(*) FROM deletions WHERE state IN('moved','purged') GROUP BY path", []) {
                ($0.text(0), Int($0.uint(1)))
            }
            return Dictionary(uniqueKeysWithValues: rows)
        }
    }

    public func frequent(limit: Int = 30) throws -> [FrequentDeletion] {
        try locked {
            try query("""
                SELECT path,COUNT(*) c,SUM(size),MAX(created) FROM deletions WHERE state IN('moved','purged')
                GROUP BY path HAVING c>1 ORDER BY c DESC, SUM(size) DESC LIMIT ?
                """, [limit]) {
                FrequentDeletion(path: $0.text(0), count: Int($0.uint(1)), bytes: $0.uint(2), last: $0.date(3))
            }
        }
    }

    // MARK: External storage

    /// The storage new archives go to
    public func storage() throws -> StorageLocation? {
        try locked { try query("SELECT value FROM settings WHERE key='storage'", []) { $0.text(0) }.first.flatMap(Self.decoded) }
    }

    func setStorage(_ location: StorageLocation?) throws {
        try locked {
            guard let text = try Self.encoded(location) else { return try run("DELETE FROM settings WHERE key='storage'", []) }
            try run("INSERT INTO settings VALUES('storage',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [text])
        }
    }

    /// Fills in where an archive is, for records of the first version, which had only one possible place.
    func setStorage(_ location: StorageLocation, of id: Int64) throws {
        try locked { try run("UPDATE deletions SET storage=? WHERE id=?", [try Self.encoded(location), id]) }
    }

    private static func encoded(_ location: StorageLocation?) throws -> String? {
        try location.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
    }

    private static func decoded(_ text: String) -> StorageLocation? { try? JSONDecoder().decode(StorageLocation.self, from: Data(text.utf8)) }

    // MARK: Scans

    public func saveScan(_ result: ScanResult, space: VolumeSpace, recommended: UInt64, fullAccess: Bool) throws {
        var sizes: [(String, UInt64)] = []
        result.root.walk { node in
            guard node.isDirectory, node.size >= Self.sizeThreshold else { return false }
            sizes.append((node.path, node.size))
            return true
        }
        try transaction {
            try run("INSERT INTO scans(started,finished,files,directories,bytes,denied,full_access,disk_total,disk_free,recommended) VALUES(?,?,?,?,?,?,?,?,?,?)",
                    [result.startedAt.timeIntervalSince1970, result.finishedAt.timeIntervalSince1970, result.files,
                     result.directories, result.root.size, result.deniedCount, fullAccess, space.total, space.free, recommended])
            let id = sqlite3_last_insert_rowid(db)
            for (path, size) in sizes { try run("INSERT OR REPLACE INTO scan_sizes VALUES(?,?,?)", [id, path, size]) }
            try run("DELETE FROM scan_sizes WHERE scan_id NOT IN(SELECT id FROM scans ORDER BY id DESC LIMIT ?)", [Self.keptScans])
        }
    }

    /// Folder sizes from the last saved scan
    public func previousSizes() throws -> [String: UInt64] {
        try locked {
            let rows = try query("SELECT path,size FROM scan_sizes WHERE scan_id=(SELECT MAX(id) FROM scans)", []) {
                ($0.text(0), $0.uint(1))
            }
            return Dictionary(rows, uniquingKeysWith: { a, _ in a })
        }
    }

    public func scans(limit: Int = 100) throws -> [ScanRecord] {
        try locked {
            try query("SELECT id,finished,finished-started,files,bytes,recommended,disk_free,full_access FROM scans ORDER BY id DESC LIMIT ?", [limit]) {
                ScanRecord(id: $0.int(0), finishedAt: $0.date(1), seconds: $0.double(2), files: $0.uint(3), bytes: $0.uint(4),
                           recommended: $0.uint(5), diskFree: $0.uint(6), fullAccess: $0.int(7) != 0)
            }
        }
    }

    // MARK: SQLite

    private struct Row {
        let statement: OpaquePointer
        func int(_ i: Int32) -> Int64 { sqlite3_column_int64(statement, i) }
        func uint(_ i: Int32) -> UInt64 { UInt64(bitPattern: int(i)) }
        func double(_ i: Int32) -> Double { sqlite3_column_double(statement, i) }
        func date(_ i: Int32) -> Date { Date(timeIntervalSince1970: double(i)) }
        func optionalText(_ i: Int32) -> String? { sqlite3_column_text(statement, i).map { String(cString: $0) } }
        func text(_ i: Int32) -> String { optionalText(i) ?? "" }
    }

    private static func record(_ row: Row) -> DeletionRecord {
        var kinds = KindSizes()
        let stored = (try? JSONDecoder().decode([String: UInt64].self, from: Data(row.text(6).utf8))) ?? [:]
        for (key, value) in stored { if let raw = Int(key), let kind = FileKind(rawValue: raw) { kinds[kind] = value } }
        return DeletionRecord(
            id: row.int(0), path: row.text(1), name: row.text(2), isDirectory: row.int(3) != 0, size: row.uint(4),
            files: row.uint(5), kinds: kinds, category: CleanCategory(rawValue: row.text(7)) ?? .review, ruleID: row.text(8),
            reason: row.text(9), method: MoveMethod(rawValue: row.text(10)) ?? .trash,
            state: DeletionState(rawValue: row.text(11)) ?? .failed, destination: row.optionalText(12),
            sha256: row.optionalText(13), inode: row.uint(14), isBundle: row.int(15) != 0, note: row.optionalText(16),
            createdAt: row.date(17), staging: row.optionalText(18), phase: row.optionalText(19).flatMap(MovePhase.init),
            storage: row.optionalText(20).flatMap(decoded))
    }

    private func locked<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func transaction<T>(_ body: () throws -> T) throws -> T {
        try locked {
            try execute("BEGIN IMMEDIATE")
            do {
                let value = try body()
                try execute("COMMIT")
                return value
            } catch {
                try? execute("ROLLBACK")
                throw error
            }
        }
    }

    private var lastError: StoreError { StoreError(message: String(cString: sqlite3_errmsg(db))) }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw lastError }
    }

    private func run(_ sql: String, _ values: [Any?]) throws { _ = try query(sql, values) { _ in () } }

    private func query<T>(_ sql: String, _ values: [Any?], _ map: (Row) -> T) throws -> [T] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw lastError }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in values.enumerated() {
            let i = Int32(offset + 1)
            let rc: Int32
            switch value {
            case let v as String: rc = sqlite3_bind_text(statement, i, v, -1, transient)
            case let v as Bool: rc = sqlite3_bind_int64(statement, i, v ? 1 : 0)
            case let v as Int: rc = sqlite3_bind_int64(statement, i, Int64(v))
            case let v as Int64: rc = sqlite3_bind_int64(statement, i, v)
            case let v as UInt64: rc = sqlite3_bind_int64(statement, i, Int64(bitPattern: v))
            case let v as Double: rc = sqlite3_bind_double(statement, i, v)
            case nil: rc = sqlite3_bind_null(statement, i)
            default: throw StoreError(message: String(localized: "unsupported value type"))
            }
            guard rc == SQLITE_OK else { throw lastError }
        }
        var rows: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: rows.append(map(Row(statement: statement)))
            case SQLITE_DONE: return rows
            default: throw lastError
            }
        }
    }
}
