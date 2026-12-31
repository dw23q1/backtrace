import Foundation
import SQLite3

private let TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

final class DB {
    private var h: OpaquePointer?
    private var cache: [String: OpaquePointer] = [:]
    let path: String

    init?(_ path: String, readonly: Bool = false) {
        self.path = path
        let flags = readonly ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        guard sqlite3_open_v2(path, &h, flags | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else { sqlite3_close(h); return nil }
        sqlite3_busy_timeout(h, readonly ? 3000 : 8000)
    }
    deinit { cache.values.forEach { sqlite3_finalize($0) }; sqlite3_close(h) }

    @discardableResult func exec(_ sql: String) -> Bool {
        var e: UnsafeMutablePointer<CChar>?
        let ok = sqlite3_exec(h, sql, nil, nil, &e) == SQLITE_OK
        if !ok, let e { FileHandle.standardError.write(Data("sqlite: \(String(cString: e))\n".utf8)); sqlite3_free(e) }
        return ok
    }

    /// Takes the write lock, waiting up to three seconds.
    func begin() -> Bool {
        for _ in 0..<60 {
            if sqlite3_exec(h, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK { return true }
            usleep(50_000)
        }
        return false
    }

    struct Row {
        let s: OpaquePointer
        func str(_ i: Int32) -> String { sqlite3_column_text(s, i).map { String(cString: $0) } ?? "" }
        func int(_ i: Int32) -> Int { Int(sqlite3_column_int64(s, i)) }
        func dbl(_ i: Int32) -> Double { sqlite3_column_double(s, i) }
    }

    /// Returns whether the statement changed any rows.
    @discardableResult func run(_ sql: String, _ args: [Any] = [], _ each: ((Row) -> Void)? = nil) -> Bool {
        var st = cache[sql]
        if st == nil {
            guard sqlite3_prepare_v2(h, sql, -1, &st, nil) == SQLITE_OK else {
                FileHandle.standardError.write(Data("sqlite: \(String(cString: sqlite3_errmsg(h))) :: \(sql)\n".utf8)); return false
            }
            cache[sql] = st
        }
        guard let st else { return false }
        defer { sqlite3_reset(st); sqlite3_clear_bindings(st) }
        for (i, a) in args.enumerated() {
            let n = Int32(i + 1)
            switch a {
            case let v as Int: sqlite3_bind_int64(st, n, Int64(v))
            case let v as Double: sqlite3_bind_double(st, n, v)
            case let v as String: sqlite3_bind_text(st, n, v, -1, TRANSIENT)
            default: sqlite3_bind_null(st, n)
            }
        }
        let before = sqlite3_total_changes(h)
        while true {
            let rc = sqlite3_step(st)
            if rc == SQLITE_ROW { each?(Row(s: st)); continue }
            return rc == SQLITE_DONE && sqlite3_total_changes(h) != before
        }
    }
    var lastID: Int { Int(sqlite3_last_insert_rowid(h)) }
    func one(_ sql: String, _ args: [Any] = []) -> Int { var r = 0; run(sql, args) { r = $0.int(0) }; return r }
}

enum Paths {
    static let home = ProcessInfo.processInfo.environment["BACKTRACE_HOME"] ?? NSHomeDirectory()
    static let support = home + "/Library/Application Support/Backtrace"
    static let icloud = home + "/Library/Mobile Documents/com~apple~CloudDocs/Documents"
    /// Optional folder where finished files are handed over. Its contents always count as artifacts.
    static let drop = Config.path("deliveryFolder")
}
func tilde(_ p: String) -> String { p == Paths.home || p.hasPrefix(Paths.home + "/") ? "~" + p.dropFirst(Paths.home.count) : p }

/// Optional personal settings in config.json, next to the index. See the README.
enum Config {
    private static let raw = (FileManager.default.contents(atPath: Paths.support + "/config.json").flatMap { try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any] ?? [:]
    private static func full(_ p: String) -> String { p.hasPrefix("~/") ? Paths.home + p.dropFirst(1) : p }
    static func path(_ k: String) -> String { full(raw[k] as? String ?? "") }
    static let moved = (raw["movedFolders"] as? [String: String] ?? [:]).map { (full($0.key), full($0.value)) }.sorted { $0.0.count > $1.0.count }
    /// Names for the Claude accounts, by settings folder.
    static let accounts = Dictionary((raw["claudeAccounts"] as? [String: String] ?? [:]).map { (full($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
    /// Conversations deleted in their own app are forgotten here too, unless this is set.
    static let keepDeleted = raw["keepDeleted"] as? Bool ?? false
    /// Search inside documents. Turning this off also removes what was read.
    static let readFiles = raw["searchInsideFiles"] as? Bool ?? true
    static let background = (raw["backgroundFolders"] as? [String] ?? []).map(full)
    /// Folders the Files view leaves out.
    static let skip = Set((raw["filesSkip"] as? [String] ?? []).map { full($0.count > 1 && $0.hasSuffix("/") ? String($0.dropLast()) : $0) })
    private static let ignore = (raw["ignoreFoldersContaining"] as? [String] ?? []).filter { !$0.isEmpty }
    static func ignored(_ dir: String) -> Bool { ignore.contains { dir.contains($0) } }
}

/// Small settings kept next to the index.
enum Prefs {
    static func read(_ name: String) -> Data? { FileManager.default.contents(atPath: Paths.support + "/" + name) }
    static func text(_ name: String) -> String { read(name).map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) } ?? "" }
    /// nil removes the setting.
    static func write(_ d: Data?, _ name: String) {
        let p = Paths.support + "/" + name
        guard let d else { try? FileManager.default.removeItem(atPath: p); return }
        try? FileManager.default.createDirectory(atPath: Paths.support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? d.write(to: URL(fileURLWithPath: p), options: .atomic)
    }
}

private let opening = NSLock() // the window opens it from more than one queue
func openStore() -> DB {
    opening.lock(); defer { opening.unlock() }
    let fm = FileManager.default
    try? fm.createDirectory(atPath: Paths.support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let p = Paths.support + "/index.sqlite"
    guard let db = DB(p) else { fatalError("Cannot open the index at \(p)") }
    try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: p)
    db.exec("""
    PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA secure_delete=ON;
    CREATE TABLE IF NOT EXISTS sess(id INTEGER PRIMARY KEY, agent TEXT, sid TEXT, title TEXT DEFAULT '', cwd TEXT DEFAULT '',
      started REAL DEFAULT 0, updated REAL DEFAULT 0, root TEXT DEFAULT '', auto INT DEFAULT 0, need TEXT DEFAULT '', desktop TEXT DEFAULT '', home TEXT DEFAULT '', acct TEXT DEFAULT '', UNIQUE(agent,sid));
    CREATE TABLE IF NOT EXISTS doc(id INTEGER PRIMARY KEY, sess INT, role TEXT, ts REAL, text TEXT, uid TEXT UNIQUE);
    CREATE INDEX IF NOT EXISTS doc_s ON doc(sess, ts);
    CREATE VIRTUAL TABLE IF NOT EXISTS fts USING fts5(t, p, content='', detail=column, tokenize='unicode61');
    CREATE VIRTUAL TABLE IF NOT EXISTS vocab USING fts5vocab(fts, col);
    CREATE TABLE IF NOT EXISTS file(id INTEGER PRIMARY KEY, path TEXT UNIQUE, name TEXT, ext TEXT);
    CREATE TABLE IF NOT EXISTS used(file INT, sess INT, ts REAL, made INT, PRIMARY KEY(file, sess));
    CREATE INDEX IF NOT EXISTS used_s ON used(sess);
    CREATE TABLE IF NOT EXISTS mark(src TEXT PRIMARY KEY, pos REAL, size REAL);
    CREATE TABLE IF NOT EXISTS opened(path TEXT PRIMARY KEY, name TEXT, ext TEXT, at REAL);
    CREATE TABLE IF NOT EXISTS body(id INTEGER PRIMARY KEY, path TEXT UNIQUE, at REAL, size REAL, n INT);
    CREATE TABLE IF NOT EXISTS part(id INTEGER PRIMARY KEY, body INT, n INT, text TEXT);
    CREATE INDEX IF NOT EXISTS part_b ON part(body);
    CREATE VIRTUAL TABLE IF NOT EXISTS pfts USING fts5(t, content='', detail=none, tokenize='unicode61');
    CREATE TABLE IF NOT EXISTS held(path TEXT PRIMARY KEY, real TEXT);
    CREATE TABLE IF NOT EXISTS dismissed(root TEXT PRIMARY KEY, at REAL);
    CREATE TABLE IF NOT EXISTS removed(name TEXT PRIMARY KEY, at REAL);
    """)
    // home: the Claude settings folder a conversation is stored in, when it is not the usual one. acct: the settings folder of the account it ran on.
    for c in ["home", "acct"] where db.one("SELECT count(*) FROM pragma_table_info('sess') WHERE name=?", [c]) == 0 { db.exec("ALTER TABLE sess ADD COLUMN \(c) TEXT DEFAULT ''") }
    if Accounts.all.isEmpty { Accounts.load() }
    return db
}
