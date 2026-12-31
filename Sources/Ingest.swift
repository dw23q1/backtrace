import Foundation
import CoreServices

/// Reads each agent's history and adds what is new to our own index. Never changes the sources.
final class Ingest {
    let db: DB
    let fm = FileManager.default
    private(set) var added = 0
    init(_ db: DB) { self.db = db }

    static let deliver: Set<String> = ["html", "htm", "pdf", "docx", "doc", "xlsx", "xls", "csv", "pptx", "ppt", "key", "md", "txt",
        "png", "jpg", "jpeg", "svg", "gif", "mp3", "m4a", "wav", "mp4", "mov", "zip", "ipynb", "epub"]
    static let code: Set<String> = ["py", "js", "ts", "tsx", "swift", "sh", "json", "yaml", "yml", "toml", "sql", "css", "plist", "command"]

    private static let iso: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f }()
    private static let iso2 = ISO8601DateFormatter()
    static func time(_ s: Any?) -> Double {
        guard let s = s as? String else { return 0 }
        return (iso.date(from: s) ?? iso2.date(from: s))?.timeIntervalSince1970 ?? 0
    }
    private func json(_ s: String) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] }

    /// Touch the protected folders first. The permission prompt blocks its caller, so this must run before the write lock and off the engine queue.
    static func preflight() {
        for p in [Paths.drop, Paths.home + "/Documents", Paths.icloud] { _ = try? FileManager.default.contentsOfDirectory(atPath: p) }
    }

    func all() {
        added = 0
        let seen = Ingest.lastOpened()
        // If another process is already updating, use the index as it is
        guard db.begin() else { return }
        Accounts.load()
        reclean()
        Accounts.all.forEach(claude); codex(); opencode(); hermes(); desktop(); dropFolder(); roots()
        let gone = Config.keepDeleted ? 0 : forget()
        for (p, t) in seen where opened(p, t) { added += 1 }
        db.exec("COMMIT")
        // Deleted words would otherwise linger in the search index and the write-ahead log
        if gone > 0 { db.exec("INSERT INTO fts(fts) VALUES('optimize'); PRAGMA wal_checkpoint(TRUNCATE);") }
    }

    // MARK: Forgetting
    /// Session ids each agent still has. An agent is missing here when its history could not be read, so nothing is dropped by mistake.
    private var alive: [String: Set<String>] = [:]
    private func forget() -> Int {
        var gone: [Int] = []
        // Claude Code clears out old conversations by itself. Those were not deleted by the user, and finding old things is the point, so they stay.
        var kept: [String: Double] = [:]
        for a in Accounts.all { kept[a.dir] = Date().timeIntervalSince1970 - ((Accounts.object(a.dir + "/settings.json")?["cleanupPeriodDays"] as? Double ?? 30) - 1) * 86400 }
        db.run("SELECT id,agent,sid,updated,home FROM sess") { r in
            let dir = r.str(4).isEmpty ? Accounts.main : r.str(4), claude = r.str(1) == "claude"
            if let a = self.alive[claude ? dir : r.str(1)], !a.contains(r.str(2)), !claude || r.dbl(3) > kept[dir] ?? .infinity { gone.append(r.int(0)) }
        }
        for s in gone {
            var docs: [Int] = []
            db.run("SELECT id FROM doc WHERE sess=?", [s]) { docs.append($0.int(0)) }
            docs.forEach(drop)
            // The files it made are the user's own and may still be there; only the link to the conversation goes
            db.run("INSERT OR IGNORE INTO used SELECT file,0,ts,made FROM used WHERE sess=? AND made=1", [s])
            db.run("DELETE FROM used WHERE sess=?", [s])
            db.run("DELETE FROM dismissed WHERE root=(SELECT root FROM sess WHERE id=?1) AND NOT EXISTS(SELECT 1 FROM sess o WHERE o.root=dismissed.root AND o.id<>?1)", [s])
            db.run("DELETE FROM mark WHERE instr(src,(SELECT sid FROM sess WHERE id=?))>0", [s])
            db.run("DELETE FROM sess WHERE id=?", [s])
        }
        if !gone.isEmpty { db.run("DELETE FROM file WHERE NOT EXISTS(SELECT 1 FROM used WHERE file=file.id)"); added += 1 }
        return gone.count
    }
    private func drop(_ doc: Int) {
        var text = ""
        db.run("SELECT text FROM doc WHERE id=?", [doc]) { text = $0.str(0) }
        let k = Lex.tokenize(text) // the search index keeps no copy of the text, so removal needs exactly what went in
        db.run("INSERT INTO fts(fts,rowid,t,p) VALUES('delete',?,?,?)", [doc, (k.words + k.grams).joined(separator: " "), k.pys.joined(separator: " ")])
        db.run("DELETE FROM doc WHERE id=?", [doc])
    }
    /// Applies the current cleaning rules to messages stored under older ones.
    private func reclean() {
        // Saved output of an agent's own tools, listed by earlier versions
        db.run("DELETE FROM used WHERE file IN(SELECT id FROM file WHERE path LIKE '%/tool-results/%')")
        db.run("DELETE FROM file WHERE path LIKE '%/tool-results/%'")
        guard db.one("PRAGMA user_version") < 3 else { return }
        var bad: [Int] = [], changed: [(Int, String)] = [], touched = Set<Int>()
        db.run("SELECT id,sess,text FROM doc") { r in
            let c = Lex.clean(r.str(2))
            if c == nil { bad.append(r.int(0)); touched.insert(r.int(1)) } else if c != r.str(2) { changed.append((r.int(0), c!)) }
        }
        bad.forEach(drop)
        for (id, t) in changed {
            var row: (Int, String, Double, String) = (0, "", 0, "")
            db.run("SELECT sess,role,ts,uid FROM doc WHERE id=?", [id]) { row = ($0.int(0), $0.str(1), $0.dbl(2), $0.str(3)) }
            drop(id); add(row.0, row.1, row.2, t, uid: row.3); touched.insert(row.0)
        }
        for s in touched { db.run("UPDATE sess SET updated=coalesce((SELECT max(ts) FROM doc WHERE sess=sess.id),0), root='' WHERE id=?", [s]) }
        db.exec("PRAGMA user_version=3")
        added += bad.count
    }

    // MARK: Writing
    func session(_ agent: String, _ sid: String, cwd: String = "", title: String = "", auto: Bool = false) -> Int {
        db.run("INSERT OR IGNORE INTO sess(agent,sid,auto) VALUES(?,?,?)", [agent, sid, auto ? 1 : 0])
        if !cwd.isEmpty { db.run("UPDATE sess SET cwd=? WHERE agent=? AND sid=? AND cwd=''", [cwd, agent, sid]) }
        if !title.isEmpty { db.run("UPDATE sess SET title=? WHERE agent=? AND sid=? AND title<>?", [Lex.redact(title), agent, sid, title]) }
        return db.one("SELECT id FROM sess WHERE agent=? AND sid=?", [agent, sid])
    }
    func add(_ s: Int, _ role: String, _ ts: Double, _ raw: String, uid: String) {
        guard let text = Lex.clean(raw) else { return }
        // A session that changed folders logs the same line twice under different ids
        guard db.one("SELECT count(*) FROM doc WHERE sess=? AND ts=? AND role=? AND text=?", [s, ts, role, text]) == 0 else { return }
        guard db.run("INSERT OR IGNORE INTO doc(sess,role,ts,text,uid) VALUES(?,?,?,?,?)", [s, role, ts, text, uid]) else { return }
        let id = db.lastID
        let k = Lex.tokenize(text)
        db.run("INSERT INTO fts(rowid,t,p) VALUES(?,?,?)", [id, (k.words + k.grams).joined(separator: " "), k.pys.joined(separator: " ")])
        db.run("UPDATE sess SET updated=max(updated,?), started=CASE WHEN started=0 THEN ? ELSE min(started,?) END WHERE id=?", [ts, ts, ts, s])
        added += 1
    }
    func file(_ path: String, _ s: Int, _ ts: Double, made: Bool, name: String? = nil) {
        let n = name ?? (path as NSString).lastPathComponent
        let ext = path.hasPrefix("http") ? "html" : (path as NSString).pathExtension.lowercased()
        guard Ingest.deliver.contains(ext) || Ingest.code.contains(ext), !n.hasPrefix("."), !path.contains("/node_modules/"), !path.contains("/scratchpad/"), !path.contains("/tool-results/"),
              !path.hasPrefix("/private/"), !path.hasPrefix("/tmp/"), !path.contains("/.git/") else { return }
        db.run("INSERT OR IGNORE INTO file(path,name,ext) VALUES(?,?,?)", [path, n, ext])
        if name != nil { db.run("UPDATE file SET name=? WHERE path=?", [n, path]) }
        let f = db.one("SELECT id FROM file WHERE path=?", [path])
        db.run("INSERT INTO used VALUES(?,?,?,?) ON CONFLICT DO UPDATE SET ts=max(ts,excluded.ts), made=max(made,excluded.made)", [f, s, ts, made ? 1 : 0])
    }

    // MARK: Files you opened
    /// macOS already notes when a document was last opened, in any app. Reads that from Spotlight: paths and times only.
    static func lastOpened(days: Double = 30) -> [(String, Double)] {
        guard let q = MDQueryCreate(nil, "kMDItemLastUsedDate >= $time.now(-\(Int(days * 86400)))" as CFString, nil, nil) else { return [] }
        MDQuerySetSearchScope(q, [Paths.home] as CFArray, 0)
        guard MDQueryExecute(q, CFOptionFlags(kMDQuerySynchronous.rawValue)) else { return [] }
        return (0..<MDQueryGetResultCount(q)).compactMap { i in
            guard let raw = MDQueryGetResultAtIndex(q, i) else { return nil }
            let item = Unmanaged<MDItem>.fromOpaque(raw).takeUnretainedValue()
            guard let p = MDItemCopyAttribute(item, kMDItemPath) as? String, let d = MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date else { return nil }
            return (p, d.timeIntervalSince1970)
        }
    }
    /// Returns whether this is news.
    @discardableResult func opened(_ path: String, _ at: Double) -> Bool {
        let web = path.hasPrefix("http"), ext = web ? "html" : (path as NSString).pathExtension.lowercased()
        var name = (path as NSString).lastPathComponent
        guard Kind.all.exts.contains(ext), !name.hasPrefix("."), !isHousekeeping(path, name) else { return false }
        if !web {
            // Hidden folders, app data and packages are not things a person files away
            let inside = path.replacingOccurrences(of: Paths.home + "/Library/Mobile Documents/", with: "/")
            if inside.contains("/.") || inside.contains("/node_modules/") || inside.contains("/scratchpad/") || inside.hasPrefix(Paths.home + "/Library/") || inside.contains(".app/") { return false }
        }
        db.run("SELECT name FROM file WHERE path=?", [path]) { name = $0.str(0) }
        // Spotlight can lag behind an open that was recorded here, so never go back in time
        return db.run("INSERT INTO opened VALUES(?,?,?,?) ON CONFLICT DO UPDATE SET at=excluded.at WHERE excluded.at>at+1", [path, name, ext, at])
    }

    // MARK: Finding files in text
    private static let exts = deliver.sorted { $0.count > $1.count }.joined(separator: "|")
    private static let absPath = try! NSRegularExpression(pattern: "/Users/[^\\n\"'`<>|*()（）“”，。；]*?\\.(\(exts))(?![A-Za-z0-9])", options: .caseInsensitive)
    private static let link = try! NSRegularExpression(pattern: "\\]\\(<?([^)>\\n]+\\.(\(exts)))(:\\d+)?>?\\)", options: .caseInsensitive)
    private static let ticked = try! NSRegularExpression(pattern: "`([^`\\n]+\\.(\(exts)))`", options: .caseInsensitive)

    func mentions(_ text: String, _ s: Int, _ ts: Double, cwd: String, made: Bool) {
        guard text.contains(".") else { return }
        let ns = text as NSString, all = NSRange(location: 0, length: ns.length)
        var found = Set<String>()
        for m in Ingest.absPath.matches(in: text, range: all) {
            var p = ns.substring(with: m.range)
            if let r = p.range(of: "/Users/", options: .backwards) { p = String(p[r.lowerBound...]) }
            found.insert(p.replacingOccurrences(of: "\\ ", with: " ").replacingOccurrences(of: "\\~", with: "~"))
        }
        for re in [Ingest.link, Ingest.ticked] {
            for m in re.matches(in: text, range: all) {
                let raw = ns.substring(with: m.range(at: 1))
                let p = raw.removingPercentEncoding ?? raw
                if p.hasPrefix("http") { continue }
                if p.hasPrefix("/") { found.insert(p) }
                else if p.hasPrefix("~/") { found.insert(Paths.home + p.dropFirst(1)) }
                else {
                    for base in [cwd, Paths.drop] where !base.isEmpty { found.insert(((base + "/" + p) as NSString).standardizingPath) }
                }
            }
        }
        for p in found {
            if let r = Files.locate(p) { file(r, s, ts, made: made) }
            // Keep files that are gone from their old place too; search looks up where they went by name
            else if text.contains(p), !p.contains("..."), !p.contains("…"), !p.contains("$"), !p.contains("{") { file(p, s, ts, made: made) }
        }
    }

    // MARK: Claude Code
    /// Codex compresses older logs. macOS cannot read that format itself, so this needs the zstd tool.
    static let zstd = ["/opt/homebrew/bin/zstd", "/usr/local/bin/zstd"].first { FileManager.default.isExecutableFile(atPath: $0) }
    private func lines(_ path: String, _ each: ([String: Any], String) -> Void) {
        guard let at = try? fm.attributesOfItem(atPath: path), let size = (at[.size] as? NSNumber)?.doubleValue else { return }
        var pos = 0.0, old = -1.0
        db.run("SELECT pos,size FROM mark WHERE src=?", [path]) { pos = $0.dbl(0); old = $0.dbl(1) }
        if size == old { return }
        let packed = path.hasSuffix(".zst"), unpack = Process(), fh: FileHandle
        if packed {
            guard let tool = Ingest.zstd else { return }
            let out = Pipe()
            unpack.executableURL = URL(fileURLWithPath: tool); unpack.arguments = ["-dcq", "--", path]
            unpack.standardInput = FileHandle.nullDevice; unpack.standardOutput = out; unpack.standardError = FileHandle.nullDevice
            guard (try? unpack.run()) != nil else { return }
            fh = out.fileHandleForReading; pos = 0
        } else {
            guard let f = FileHandle(forReadingAtPath: path) else { return }
            fh = f; if size < pos { pos = 0 }
            try? fh.seek(toOffset: UInt64(pos))
        }
        defer { try? fh.close() }
        var buf = Data()
        while let chunk = try? fh.read(upToCount: 4 << 20), !chunk.isEmpty {
            buf.append(chunk)
            var start = buf.startIndex
            while let nl = buf[start...].firstIndex(of: 10) {
                let slice = buf[start..<nl]
                let at = pos + Double(start - buf.startIndex)
                autoreleasepool {
                    if let o = (try? JSONSerialization.jsonObject(with: slice)) as? [String: Any] { each(o, "\(Int(at))") }
                }
                start = buf.index(after: nl)
            }
            pos += Double(start - buf.startIndex)
            buf = Data(buf[start...])
        }
        if packed { unpack.waitUntilExit(); if unpack.terminationStatus != 0 { return } } // try again next time
        db.run("INSERT OR REPLACE INTO mark VALUES(?,?,?)", [path, pos, size])
    }

    func claude(_ account: Accounts.Account) {
        let root = account.dir + "/projects"
        guard let dirs = try? fm.contentsOfDirectory(atPath: root) else { return }
        var ids = Set<String>(), whole = true
        defer { if whole { alive[account.dir] = ids } }
        for dir in dirs {
            if dir.contains("-var-folders-") || Config.ignored(dir) { continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: root + "/" + dir, isDirectory: &isDir), isDir.boolValue else { continue }
            guard let names = try? fm.contentsOfDirectory(atPath: root + "/" + dir) else { whole = false; continue }
            for f in names where f.hasSuffix(".jsonl") {
                let sid = String(f.dropLast(6)); ids.insert(sid)
                var s = 0, cwd = "", placed = false, pub: [String: String] = [:]
                lines(root + "/" + dir + "/" + f) { o, _ in
                    let type = o["type"] as? String ?? ""
                    if type == "custom-title" || type == "ai-title" {
                        let t = (o["customTitle"] ?? o["aiTitle"] ?? o["title"]) as? String ?? ""
                        if !t.isEmpty { s = self.session("claude", sid, title: t) }
                        return
                    }
                    guard type == "user" || type == "assistant", let m = o["message"] as? [String: Any] else { return }
                    if o["entrypoint"] as? String == "opencode" { return } // a mirror left by OpenCode running through Claude; the original is in its own database
                    if o["isSidechain"] as? Bool == true || o["isMeta"] as? Bool == true || o["isCompactSummary"] as? Bool == true { return }
                    if let c = o["cwd"] as? String { cwd = c }
                    if s == 0 || !placed && !cwd.isEmpty { s = self.session("claude", sid, cwd: cwd); placed = !cwd.isEmpty } // a title line may have created the session without a folder
                    let ts = Ingest.time(o["timestamp"]), uid = "c:" + sid + ":" + (o["uuid"] as? String ?? "")
                    if let t = m["content"] as? String { self.add(s, type, ts, t, uid: uid); return }
                    for (i, b) in ((m["content"] as? [[String: Any]]) ?? []).enumerated() {
                        switch b["type"] as? String {
                        case "text":
                            let t = b["text"] as? String ?? ""
                            self.add(s, type, ts, t, uid: uid + "#\(i)")
                            if type == "assistant" { self.mentions(t, s, ts, cwd: cwd, made: false) }
                        case "tool_use":
                            let name = b["name"] as? String ?? "", inp = b["input"] as? [String: Any] ?? [:]
                            if ["Write", "Edit", "NotebookEdit"].contains(name), let p = (inp["file_path"] ?? inp["notebook_path"]) as? String { self.file(p, s, ts, made: true) }
                            else if name == "SendUserFile" { for p in inp["files"] as? [String] ?? [] { self.file(p.hasPrefix("/") ? p : cwd + "/" + p, s, ts, made: true) } }
                            else if name == "Bash" { self.mentions(inp["command"] as? String ?? "", s, ts, cwd: cwd, made: true) }
                            else if name.contains("artifact"), name.contains("publish"), let id = b["id"] as? String {
                                pub[id] = inp["title"] as? String ?? ""
                            }
                        case "tool_result":
                            guard let id = b["tool_use_id"] as? String, let title = pub[id], !title.isEmpty else { continue }
                            let body = (b["content"] as? String) ?? ((b["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: " ") ?? "")
                            if let r = body.range(of: #"https://claude\.ai/[^\s"\\)]*artifact[^\s"\\)<]*"#, options: .regularExpression) {
                                self.file(String(body[r]), s, ts, made: true, name: title)
                            }
                        default: break
                        }
                    }
                }
                if s != 0 { db.run("UPDATE sess SET home=?,acct=? WHERE id=? AND acct=''", [account.dir == Accounts.main ? "" : account.dir, account.dir, s]) }
            }
        }
        // Conversations stored before accounts were told apart
        if account.dir == Accounts.main { db.run("UPDATE sess SET acct=? WHERE agent='claude' AND acct=''", [account.dir]) }
    }

    // MARK: Codex
    func codex() {
        // Archiving a conversation moves its file, which is not the same as deleting it
        let base = Paths.home + "/.codex", roots = ["sessions", "archived_sessions"].filter { fm.fileExists(atPath: base + "/" + $0) }
        guard roots.contains("sessions"), roots.allSatisfy({ (try? fm.contentsOfDirectory(atPath: base + "/" + $0)) != nil }) else { return }
        var ids = Set<String>()
        defer { alive["codex"] = ids }
        var titles: [String: String] = [:]
        if let t = try? String(contentsOfFile: Paths.home + "/.codex/session_index.jsonl", encoding: .utf8) {
            for l in t.split(separator: "\n") { if let o = json(String(l)), let i = o["id"] as? String { titles[i] = o["thread_name"] as? String } }
        }
        for r in roots { for case let f as String in fm.enumerator(atPath: base + "/" + r) ?? .init() {
            let name = (f as NSString).lastPathComponent
            guard let end = name.range(of: ".jsonl"), ["", ".zst"].contains(name[end.upperBound...]) else { continue }
            // A long conversation is stored in parts: rollout-<time>-<conversation>_<part>.jsonl
            let stem = name[..<end.lowerBound], sid = String((stem.split(separator: "_").first ?? stem).suffix(36)), part = String(stem.suffix(stem.contains("_") ? 73 : 36)); ids.insert(sid)
            var s = 0, cwd = ""
            lines(base + "/" + r + "/" + f) { o, off in
                let p = o["payload"] as? [String: Any] ?? [:], ts = Ingest.time(o["timestamp"])
                if o["type"] as? String == "session_meta" {
                    cwd = p["cwd"] as? String ?? ""
                    let sub = (p["source"] as? [String: Any])?["subagent"] != nil
                    s = self.session("codex", sid, cwd: cwd, title: titles[sid] ?? "", auto: sub); return
                }
                if s == 0 { s = self.session("codex", sid, title: titles[sid] ?? "") ; self.db.run("SELECT cwd FROM sess WHERE id=?", [s]) { cwd = $0.str(0) } }
                switch p["type"] as? String {
                case "message":
                    guard let role = p["role"] as? String, role == "user" || role == "assistant" else { return }
                    for (i, b) in ((p["content"] as? [[String: Any]]) ?? []).enumerated() {
                        guard let t = b["text"] as? String else { continue }
                        self.add(s, role, ts, t, uid: "x:\(part):\(off)#\(i)")
                        if role == "assistant" { self.mentions(t, s, ts, cwd: cwd, made: false) }
                    }
                case "custom_tool_call", "function_call", "local_shell_call":
                    self.mentions((p["input"] ?? p["arguments"]) as? String ?? "", s, ts, cwd: cwd, made: true)
                default: break
                }
            }
        } }
        // One can be renamed without anything being said in it
        for (i, t) in titles where ids.contains(i) && !t.isEmpty { let t = Lex.redact(t); db.run("UPDATE sess SET title=? WHERE agent='codex' AND sid=? AND title<>?", [t, i, t]) }
    }

    // MARK: OpenCode
    func opencode() {
        let path = Paths.home + "/.local/share/opencode/opencode.db"
        guard fm.fileExists(atPath: path), let o = DB(path, readonly: true) else { return }
        var since = 0.0
        db.run("SELECT pos FROM mark WHERE src=?", [path]) { since = $0.dbl(0) }
        var ids: [String: (Int, String)] = [:], newest = since
        o.run("SELECT id,coalesce(title,''),directory,coalesce(parent_id,''),coalesce(agent,'') FROM session_v2") { r in
            let dir = r.str(2)
            if Config.ignored(dir) { return }
            let auto = !r.str(3).isEmpty || Config.background.contains { dir.hasPrefix($0) }
            ids[r.str(0)] = (0, dir)
            let s = self.session("opencode", r.str(0), cwd: dir, title: r.str(1), auto: auto)
            ids[r.str(0)] = (s, dir)
        }
        if !ids.isEmpty { alive["opencode"] = Set(ids.keys) } // an empty table more likely means a new database layout than a clean sweep
        // Look back ten minutes for messages that were half written; uid removes duplicates
        let from = since - 600_000
        o.run("SELECT id,session_id,time_created,data FROM session_message WHERE type='user' AND time_updated>?", [from]) { r in
            guard let (s, _) = ids[r.str(1)], let d = self.json(r.str(3)) else { return }
            newest = max(newest, r.dbl(2))
            self.add(s, "user", r.dbl(2) / 1000, d["text"] as? String ?? "", uid: "o:" + r.str(0))
        }
        // OpenCode can run through a Claude account. The last answer decides which one a conversation belongs to.
        let known = db.one("SELECT count(*) FROM mark WHERE src='accounts'") > 0, dir = Accounts.forOpenCode()
        o.run("SELECT session_id,coalesce(json_extract(data,'$.model.providerID'),'') FROM session_message WHERE type='assistant' AND time_updated>? ORDER BY time_created", [known ? from : 0]) { r in
            if let (s, _) = ids[r.str(0)] { let a = r.str(1).hasPrefix("claude") ? dir : ""; self.db.run("UPDATE sess SET acct=? WHERE id=? AND acct<>?", [a, s, a]) }
        }
        db.run("INSERT OR IGNORE INTO mark VALUES('accounts',1,0)")
        let settled = Date().timeIntervalSince1970 * 1000 - 20_000
        o.run("SELECT message_id,ordinal,session_id,time_created,time_updated,type,data FROM session_part WHERE type IN('text','tool') AND time_updated>? AND time_updated<?", [from, settled]) { r in
            guard let (s, cwd) = ids[r.str(2)], let d = self.json(r.str(6)) else { return }
            newest = max(newest, r.dbl(4))
            let ts = r.dbl(3) / 1000
            if r.str(5) == "text" {
                let t = d["text"] as? String ?? ""
                self.add(s, "assistant", ts, t, uid: "o:" + r.str(0) + "#\(r.int(1))")
                self.mentions(t, s, ts, cwd: cwd, made: false)
            } else {
                let inp = (d["state"] as? [String: Any])?["input"] as? [String: Any] ?? [:]
                switch d["name"] as? String {
                case "write", "edit":
                    if let p = inp["path"] as? String { self.file(p.hasPrefix("/") ? p : cwd + "/" + p, s, ts, made: true) }
                case "shell": self.mentions(inp["command"] as? String ?? "", s, ts, cwd: inp["workdir"] as? String ?? cwd, made: true)
                default: break
                }
            }
        }
        db.run("INSERT OR REPLACE INTO mark VALUES(?,?,0)", [path, newest])
    }

    // MARK: Hermes
    func hermes() {
        let path = Paths.home + "/.hermes/state.db"
        guard fm.fileExists(atPath: path), let o = DB(path, readonly: true) else { return }
        var last = 0.0
        db.run("SELECT pos FROM mark WHERE src=?", [path]) { last = $0.dbl(0) }
        var ids: [String: (Int, String)] = [:]
        o.run("SELECT id,coalesce(title,''),source,coalesce(cwd,'') FROM sessions") { r in
            let auto = !["cli", "tui", "gui", "local", "telegram", "weixin", "discord"].contains(r.str(2))
            ids[r.str(0)] = (self.session("hermes", r.str(0), cwd: r.str(3), title: r.str(1), auto: auto), r.str(3))
        }
        if !ids.isEmpty { alive["hermes"] = Set(ids.keys) }
        o.run("SELECT id,session_id,role,coalesce(content,''),coalesce(tool_calls,''),timestamp FROM messages WHERE id>? AND role IN('user','assistant') ORDER BY id", [Int(last)]) { r in
            last = max(last, r.dbl(0))
            guard let (s, cwd) = ids[r.str(1)] else { return }
            self.add(s, r.str(2), r.dbl(5), r.str(3), uid: "h:\(r.int(0))")
            if r.str(2) == "assistant" { self.mentions(r.str(3), s, r.dbl(5), cwd: cwd, made: false) }
            guard !r.str(4).isEmpty, let calls = (try? JSONSerialization.jsonObject(with: Data(r.str(4).utf8))) as? [[String: Any]] else { return }
            for c in calls {
                guard let f = c["function"] as? [String: Any], let a = self.json(f["arguments"] as? String ?? "") else { continue }
                if ["write_file", "patch"].contains(f["name"] as? String ?? ""), let p = a["path"] as? String { self.file(p.hasPrefix("/") ? p : cwd + "/" + p, s, r.dbl(5), made: true) }
                if f["name"] as? String == "terminal" { self.mentions(a["command"] as? String ?? "", s, r.dbl(5), cwd: cwd, made: true) }
            }
        }
        db.run("INSERT OR REPLACE INTO mark VALUES(?,?,0)", [path, last])
    }

    // MARK: Claude desktop app: titles, and what each session is waiting for
    func desktop() {
        let root = Paths.home + "/Library/Application Support/Claude/claude-code-sessions"
        guard let e = fm.enumerator(atPath: root) else { return }
        for case let f as String in e where (f as NSString).lastPathComponent.hasPrefix("local_") && f.hasSuffix(".json") {
            guard let d = fm.contents(atPath: root + "/" + f), let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                  let sid = o["cliSessionId"] as? String, db.one("SELECT count(*) FROM sess WHERE agent='claude' AND sid=?", [sid]) > 0 else { continue }
            let s = session("claude", sid, title: o["title"] as? String ?? "")
            // The desktop app keeps each account's sessions in a folder named after its organisation
            if let a = Accounts.all.first(where: { !$0.org.isEmpty && f.contains("/" + $0.org + "/") }) { db.run("UPDATE sess SET acct=? WHERE id=? AND acct<>?", [a.dir, s, a.dir]) }
            let p = o["postTurnSummary"] as? [String: Any] ?? [:]
            let blocked = p["status_category"] as? String == "blocked" && o["isArchived"] as? Bool != true
            let need = blocked ? Lex.redact((p["needs_action"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? p["status_detail"] as? String ?? "") : "-"
            let did = o["sessionId"] as? String ?? ""
            db.run("UPDATE sess SET desktop=?, need=? WHERE id=? AND (need<>? OR desktop<>?)", [did, need, s, need, did])
        }
    }

    func dropFolder() {
        guard !Paths.drop.isEmpty else { return }
        for n in (try? fm.contentsOfDirectory(atPath: Paths.drop)) ?? [] {
            let p = Paths.drop + "/" + n
            guard Ingest.deliver.contains((n as NSString).pathExtension.lowercased()) else { continue }
            let m = ((try? fm.attributesOfItem(atPath: p))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            file(p, 0, m, made: true)
        }
    }

    /// Forked sessions start with the same message, so that message groups them and results show only the newest.
    func roots() {
        var todo: [Int] = []
        db.run("SELECT id FROM sess WHERE root='' AND updated>0") { todo.append($0.int(0)) }
        for s in todo {
            var r = "s\(s)"
            db.run("SELECT cast(ts as int),substr(text,1,80) FROM doc WHERE sess=? AND role='user' ORDER BY ts LIMIT 1", [s]) { r = "\($0.int(0))|" + $0.str(1) }
            db.run("UPDATE sess SET root=? WHERE id=?", [r, s])
        }
    }
}

enum Files {
    /// A path may come from an old computer or a folder that has since moved. Tries the known moves to find where it is now.
    static func locate(_ p: String) -> String? {
        if p.hasPrefix("http") { return p }
        let fm = FileManager.default
        var c = [p]
        var q = p
        // One move can lead to the next, in any order. The most specific one goes first, and a loop in the settings must not hang.
        for _ in 0..<4 { guard let (old, new) = Config.moved.first(where: { q.hasPrefix($0.0) }) else { break }; q = new + q.dropFirst(old.count); if fm.fileExists(atPath: q) { break } }
        c.append(q)
        for old in [Paths.icloud, Paths.home + "/Documents"] where q.hasPrefix(old + "/") {
            let tail = q.dropFirst(old.count)
            c.append(Paths.home + "/Documents" + tail); c.append(Paths.icloud + tail)
        }
        return c.first { fm.fileExists(atPath: $0) }
    }

    private static var movedCache: [String: String] = [:]
    /// When a file is gone, ask Spotlight for its exact name.
    static func moved(_ p: String) -> String? {
        let name = (p as NSString).lastPathComponent
        if let c = movedCache[name] { return c.isEmpty ? nil : c }
        if name.contains("\"") || name.contains("\\") || name.contains("*") || ["index.html", "report.html", "report.md", "readme.md"].contains(name.lowercased()) { return nil }
        let t = Process(), out = Pipe()
        t.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        t.arguments = ["kMDItemFSName == \"\(name)\""]
        t.standardOutput = out; t.standardError = FileHandle.nullDevice
        guard (try? t.run()) != nil else { return nil }
        let d = out.fileHandleForReading.readDataToEndOfFile(); t.waitUntilExit()
        let hit = String(decoding: d, as: UTF8.self).split(separator: "\n").map(String.init).first { !$0.contains("/.Trash/") && FileManager.default.fileExists(atPath: $0) }
        movedCache[name] = hit ?? ""
        return hit
    }
}
