import Foundation
import Darwin

/// The Claude accounts on this Mac. Each lives in its own settings folder: ~/.claude, and any other that CLAUDE_CONFIG_DIR has pointed to.
enum Accounts {
    struct Account { let dir: String, org: String, name: String }
    static let main = Paths.home + "/.claude"
    nonisolated(unsafe) private static var known: [Account] = []
    private static let lock = NSLock() // the index is updated on one queue and searched on another
    static var all: [Account] { lock.lock(); defer { lock.unlock() }; return known }

    static func load() {
        let fm = FileManager.default
        let dirs = [main] + ((try? fm.contentsOfDirectory(atPath: Paths.home)) ?? []).filter { $0.hasPrefix(".claude-") }.sorted().map { Paths.home + "/" + $0 }
            .filter { fm.fileExists(atPath: $0 + "/projects") || fm.fileExists(atPath: $0 + "/.claude.json") }
        var out: [Account] = []
        for d in dirs {
            // Only the plan and organisation are used. Sign-in tokens are kept elsewhere and never read.
            let o = object(d == main ? Paths.home + "/.claude.json" : d + "/.claude.json")?["oauthAccount"] as? [String: Any] ?? [:]
            let type = o["organizationType"] as? String ?? "", org = o["organizationName"] as? String ?? ""
            let shared = type.contains("team") || type.contains("enterprise")
            var name = Config.accounts[d] ?? (shared && !org.isEmpty ? org : d == main || !type.isEmpty ? "Personal" : String((d as NSString).lastPathComponent.dropFirst(8)))
            if out.contains(where: { $0.name == name }) { name += " (" + (d as NSString).lastPathComponent + ")" }
            out.append(Account(dir: d, org: o["organizationUuid"] as? String ?? "", name: name))
        }
        lock.lock(); known = out; lock.unlock()
    }
    /// Empty when there is only one account, because then the name says nothing.
    static func name(_ dir: String) -> String { let all = all; return all.count < 2 ? "" : all.first { $0.dir == dir }?.name ?? "" }
    /// The settings folder OpenCode uses when it runs through Claude.
    static func forOpenCode() -> String {
        for f in ["opencode.json", "opencode.jsonc"] {
            guard let s = try? String(contentsOfFile: Paths.home + "/.config/opencode/" + f, encoding: .utf8), let r = s.range(of: #""configDir"\s*:\s*"[^"]+""#, options: .regularExpression) else { continue }
            let p = String(s[r].dropLast().split(separator: "\"").last ?? "")
            return p.hasPrefix("~/") ? Paths.home + p.dropFirst(1) : p
        }
        return main
    }
    static func object(_ path: String) -> [String: Any]? { FileManager.default.contents(atPath: path).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any] }
}

/// A conversation that an agent has open right now.
struct Live {
    enum State: Int { case working, needsYou, open }
    var agent = "", sid = "", state = State.open, since = 0.0, title = "", cwd = "", pid = 0
    var text: String {
        let m = since > 0 ? Int(max(0, Date().timeIntervalSince1970 - since) / 60) : 0, t = m < 60 ? L("\(m) min", "\(m) 分钟") : m < 1440 ? L("\(m / 60) h", "\(m / 60) 小时") : L("\(m / 1440) d", "\(m / 1440) 天")
        switch state { case .working: return L("Working", "进行中") + (m < 1 ? "" : " · " + t); case .needsYou: return L("Needs you", "等你处理"); case .open: return L("Idle", "空闲") + (m < 1 ? "" : " · " + t) }
    }
}

/// Looks at what the agents are doing now. Reads their files and the process list; asks the agents nothing.
enum Running {
    static func now(_ db: DB) -> [Live] { claude() + codex(db) + opencode() }

    // MARK: Claude Code notes each open session, and whether it is busy, in a file named after the process
    private static let started: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC"); f.dateFormat = "EEE MMM d HH:mm:ss yyyy"; return f }()
    private static func claude() -> [Live] {
        var out: [Live] = []
        for a in Accounts.all {
            let d = a.dir + "/sessions"
            for f in (try? FileManager.default.contentsOfDirectory(atPath: d)) ?? [] where f.hasSuffix(".json") {
                guard let o = Accounts.object(d + "/" + f), let pid = o["pid"] as? Int, let sid = o["sessionId"] as? String, o["entrypoint"] as? String != "opencode", let born = start(pid) else { continue }
                // The file outlives a crash, and its number can then belong to another program
                if let s = (o["procStart"] as? String)?.split(separator: " ").joined(separator: " "), let t = started.date(from: s)?.timeIntervalSince1970, abs(t - born) > 2 { continue }
                let st = o["status"] as? String ?? ""
                let ms = (st == "busy" ? o["promptedAt"] : nil) ?? o["statusUpdatedAt"] ?? o["startedAt"]
                out.append(Live(agent: "claude", sid: sid, state: st == "busy" ? .working : st == "waiting" ? .needsYou : .open, since: (ms as? Double ?? 0) / 1000,
                                title: o["nameSource"] as? String == "derived" ? "" : o["name"] as? String ?? "", cwd: o["cwd"] as? String ?? "", pid: pid))
            }
        }
        return out
    }

    // MARK: Codex holds a lock on each open conversation; the log says whether its last turn has ended
    nonisolated(unsafe) private static var turns: [String: (UInt64, Bool, Double)] = [:]
    private static func codex(_ db: DB) -> [Live] {
        let d = Paths.home + "/.codex/thread-writer-locks"
        let locks = ((try? FileManager.default.contentsOfDirectory(atPath: d)) ?? []).filter { $0.hasSuffix(".lock") }
        guard !locks.isEmpty else { return [] }
        let t = Process(), out = Pipe()
        t.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof"); t.arguments = ["-w", "-n", "-P", "-F", "n", "--"] + locks.map { d + "/" + $0 }
        t.standardOutput = out; t.standardError = FileHandle.nullDevice
        guard (try? t.run()) != nil else { return [] }
        let held = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self); t.waitUntilExit()
        var r: [Live] = []
        for sid in Set(held.split(separator: "\n").filter { $0.hasPrefix("n") && $0.hasSuffix(".lock") }.map { String(($0 as NSString).lastPathComponent.dropLast(5)) }) {
            var log = "", sub = false
            db.run("SELECT src FROM mark WHERE src LIKE '%'||?||'%.jsonl' ORDER BY src DESC LIMIT 1", [sid]) { log = $0.str(0) }
            db.run("SELECT auto FROM sess WHERE agent='codex' AND sid=?", [sid]) { sub = $0.int(0) == 1 }
            if sub || log.isEmpty { continue }
            let (busy, since) = lastTurn(log)
            if since == 0 { continue } // opened, but nothing was ever asked in it
            r.append(Live(agent: "codex", sid: sid, state: busy ? .working : .open, since: since))
        }
        return r
    }
    /// Searches backwards for the last start or end of a turn.
    private static func lastTurn(_ path: String) -> (Bool, Double) {
        guard let fh = FileHandle(forReadingAtPath: path), let size = try? fh.seekToEnd() else { return (false, 0) }
        defer { try? fh.close() }
        if let c = turns[path], c.0 == size { return (c.1, c.2) }
        let step: UInt64 = 1 << 20, marks = [("task_started", true), ("task_complete", false), ("turn_aborted", false)].map { (Data("\"type\":\"\($0.0)\"".utf8), $0.1) }
        var end = size, found = (false, 0.0)
        for _ in 0..<64 where end > 0 {
            let from = end > step ? end - step : 0
            try? fh.seek(toOffset: from)
            guard let b = try? fh.read(upToCount: Int(end - from)) else { break }
            // Text inside a message has its quotes escaped, so these only match real events
            if let hit = marks.compactMap({ m in b.range(of: m.0, options: .backwards).map { ($0.lowerBound, m.1) } }).max(by: { $0.0 < $1.0 }) {
                let head = String(decoding: b[max(b.startIndex, hit.0 - 300)..<hit.0], as: UTF8.self)
                let line = head.split(separator: "\n", omittingEmptySubsequences: false).last.map(String.init) ?? ""
                let ts = line.range(of: #"\d{4}-\d\d-\d\dT[0-9:.]+Z"#, options: .regularExpression).map { Ingest.time(String(line[$0])) } ?? 0
                found = (hit.1, ts); break
            }
            end = from == 0 ? 0 : from + 40
        }
        turns[path] = (size, found.0, found.1)
        return found
    }

    // MARK: OpenCode writes an "idle" entry when a turn ends
    private static func opencode() -> [Live] {
        let path = Paths.home + "/.local/share/opencode/opencode.db"
        guard FileManager.default.fileExists(atPath: path) else { return [] }
        let alive = programs("opencode")
        guard !alive.isEmpty, let o = DB(path, readonly: true) else { return [] }
        var busy: [String: Double] = [:], subs = Set<String>()
        o.run("SELECT session_id,type,time_created FROM session_message WHERE time_created>? AND type IN('user','assistant','idle') ORDER BY time_created,rowid", [(Date().timeIntervalSince1970 - 43200) * 1000]) { r in
            if r.str(1) == "idle" { busy[r.str(0)] = nil } else if busy[r.str(0)] == nil { busy[r.str(0)] = r.dbl(2) / 1000 }
        }
        o.run("SELECT id FROM session_v2 WHERE coalesce(parent_id,'')<>''") { subs.insert($0.str(0)) }
        // A turn from before the program started, or with nothing written for an hour, was cut off and is not still running
        let recent = (Date().timeIntervalSince1970 - 3600) * 1000
        func active(_ s: String) -> Bool {
            o.one("SELECT EXISTS(SELECT 1 FROM session_message WHERE session_id=?1 AND time_updated>?2) OR EXISTS(SELECT 1 FROM session_part WHERE session_id=?1 AND time_updated>?2)", [s, recent]) == 1
        }
        return busy.filter { b in !subs.contains(b.key) && alive.contains { $0 <= b.value } && active(b.key) }.map { Live(agent: "opencode", sid: $0.key, state: .working, since: $0.value) }
    }

    // MARK: Processes
    /// When a process started, or nil if it is gone.
    private static func start(_ pid: Int) -> Double? {
        var k = kinfo_proc(), n = MemoryLayout<kinfo_proc>.stride, mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, Int32(truncatingIfNeeded: pid)]
        guard sysctl(&mib, 4, &k, &n, nil, 0) == 0, n > 0 else { return nil }
        return Double(k.kp_proc.p_un.__p_starttime.tv_sec)
    }
    /// Start times of the running programs whose file name begins with this.
    private static func programs(_ prefix: String) -> [Double] {
        var pids = [pid_t](repeating: 0, count: 8192)
        let n = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        var buf = [CChar](repeating: 0, count: 4096)
        return pids.prefix(max(0, n)).compactMap { p in
            guard p > 0, proc_pidpath(p, &buf, UInt32(buf.count)) > 0 else { return nil }
            let name = (String(cString: buf) as NSString).lastPathComponent
            return name.hasPrefix(prefix) && !name.hasSuffix("-pty") ? start(Int(p)) : nil
        }
    }
}
