import Foundation
import CoreServices

/// Every file and folder name, held in memory so that a search takes a few milliseconds. Nothing is written to disk:
/// reading the names again takes about a second, and after that macOS says which folders changed.
/// Not thread-safe. Use it from one queue.
final class Disk: @unchecked Sendable {
    private struct Entry { var at: Int32, len: Int32, keyAt: Int32, keyLen: Int32, isDir: Bool }
    private final class Folder {
        let path: String, depth: Int, key: [UInt8]
        var names: [UInt8] = [], keys: [UInt8] = [], entries: [Entry] = [], inside: Set<String> = [], disk: dev_t?
        init(_ path: String, _ depth: Int, _ key: [UInt8], _ disk: dev_t?) { self.disk = disk; self.path = path; self.depth = depth; self.key = key }
        func name(_ e: Entry) -> String { String(decoding: names[Int(e.at)..<Int(e.at + e.len)], as: UTF8.self) }
    }
    private var folders: [String: Folder] = [:]
    private var list: [Folder]? // the same folders in an array, for searching
    private(set) var count = 0
    private var stream: FSEventStreamRef?
    /// macOS reports changes by real path, which can differ from the one we started from (/var is /private/var).
    private let real: String
    var changed: () -> Void = {}

    init() { real = realpath(Paths.home, nil).map { p in defer { free(p) }; return String(cString: p) } ?? Paths.home }

    // MARK: What is left out
    private static let cloud = Paths.home + "/Library/Mobile Documents"
    /// The folder is listed, what is in it is not: machine-made contents would bury everything else.
    private static let sealed: Set<String> = ["node_modules", "__pycache__", "site-packages", "DerivedData", "venv"]
    private static let packages: Set<String> = ["app", "photoslibrary", "musiclibrary", "tvlibrary", "imovielibrary", "fcpbundle", "framework", "xcframework", "bundle", "plugin", "kext", "xcodeproj", "xcworkspace",
        "playground", "epub", "pages", "numbers", "key", "rtfd", "logicx", "band", "sparsebundle", "pkg", "dsym", "lproj", "docset", "scriv"]
    private static let litter: Set<String> = [".", "..", ".DS_Store", ".localized", "Icon\r"]
    private func enters(_ path: String, _ name: String) -> Bool {
        if name.hasPrefix(".") || Disk.sealed.contains(name) || path == Paths.home + "/Library" { return false }
        if name.contains("."), Disk.packages.contains((name as NSString).pathExtension.lowercased()) { return false }
        return !Config.skip.contains(path)
    }
    private func roots() -> [String] {
        var r = [Paths.home, Disk.cloud + "/com~apple~CloudDocs", Paths.home + "/Library/CloudStorage"]
        // Other apps keep what they show in iCloud Drive in a folder called Documents; the rest is their own data
        for c in (try? FileManager.default.contentsOfDirectory(atPath: Disk.cloud)) ?? [] where c != "com~apple~CloudDocs" { r.append(Disk.cloud + "/" + c + "/Documents") }
        if Paths.home == NSHomeDirectory() { r += ["/Applications", "/System/Applications"] }
        return r.filter { access($0, F_OK) == 0 && !Config.skip.contains($0) }
    }

    // MARK: Reading folders
    /// Looking inside a folder that is only in iCloud would download it. This makes macOS refuse instead.
    private func gently<T>(_ f: () -> T) -> T {
        let old = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        defer { setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, old) }
        return f()
    }
    static func key(_ s: String) -> [UInt8] {
        if s.utf8.allSatisfy({ $0 < 128 }) { return s.utf8.map { $0 >= 65 && $0 <= 90 ? $0 + 32 : $0 } }
        // Mac names can hold é as e plus an accent; searches are typed as one letter
        return Array(String(s.precomposedStringWithCanonicalMapping.lowercased().map { Lex.isCJK($0) ? Lex.simplify($0) : $0 }).utf8)
    }
    /// Lists one folder. Returns the folders in it that should be read too, or nil if it cannot be read.
    private func read(_ f: Folder) -> [String]? {
        guard let d = opendir(f.path) else { return nil }
        defer { closedir(d) }
        // Something mounted inside a folder, such as a Linux container, is another computer's files
        var s = stat(); if fstat(dirfd(d), &s) == 0 { if let mine = f.disk, mine != s.st_dev { return [] }; f.disk = s.st_dev }
        var names: [UInt8] = [], keys: [UInt8] = [], entries: [Entry] = [], inside: [String] = []
        let off = MemoryLayout<dirent>.offset(of: \dirent.d_name)!
        while let e = readdir(d) {
            let raw = UnsafeRawBufferPointer(start: UnsafeRawPointer(e) + off, count: Int(e.pointee.d_namlen))
            let name = String(decoding: raw, as: UTF8.self)
            if Disk.litter.contains(name) { continue }
            let isDir = e.pointee.d_type == UInt8(DT_DIR), k = Disk.key(name)
            entries.append(Entry(at: Int32(names.count), len: Int32(raw.count), keyAt: Int32(keys.count), keyLen: Int32(k.count), isDir: isDir))
            names.append(contentsOf: raw); keys.append(contentsOf: k)
            if isDir { let p = f.path + "/" + name; if enters(p, name) { inside.append(p) } }
        }
        count += entries.count - f.entries.count
        f.names = names; f.keys = keys; f.entries = entries
        return inside
    }
    private func add(_ top: String, _ disk: dev_t? = nil) {
        var todo = [(top, disk)]
        while let (p, disk) = todo.popLast() {
            if folders[p] != nil { continue }
            let rel = p.hasPrefix(Paths.home) ? String(p.dropFirst(Paths.home.count)) : p
            let f = Folder(p, rel.utf8.reduce(0) { $0 + ($1 == 47 ? 1 : 0) }, Disk.key(rel), disk)
            folders[p] = f; list = nil
            let inside = read(f) ?? []
            f.inside = Set(inside); todo += inside.map { ($0, f.disk) }
        }
    }
    private func drop(_ p: String) {
        guard let f = folders.removeValue(forKey: p) else { return }
        list = nil; count -= f.entries.count
        f.inside.forEach(drop)
    }
    /// Brings one folder up to date. `deep` also re-reads everything below it.
    private func update(_ p: String, deep: Bool) {
        guard let f = folders[p] else { return }
        guard let now = read(f).map(Set.init) else { if access(p, F_OK) != 0 { drop(p) }; return }
        f.inside.subtracting(now).forEach(drop)
        let old = f.inside.intersection(now); f.inside = now
        now.subtracting(old).forEach { add($0, f.disk) }
        if deep { old.forEach { update($0, deep: true) } }
    }

    /// Reads all names. With `on`, keeps them up to date afterwards, on that queue.
    func start(on q: DispatchQueue? = nil) {
        let tops = roots()
        if let q { watch(q, tops) } // before reading, so nothing that changes meanwhile is missed
        gently { tops.forEach { add($0) } }
    }
    private func watch(_ q: DispatchQueue, _ tops: [String]) {
        var c = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let call: FSEventStreamCallback = { _, info, n, paths, flags, _ in
            let me = Unmanaged<Disk>.fromOpaque(info!).takeUnretainedValue(), p = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            me.heard((0..<n).map { (String(cString: p[$0]), Int(flags[$0])) })
        }
        let watched = [real] + tops.filter { !$0.hasPrefix(Paths.home) }
        guard let s = FSEventStreamCreate(nil, call, &c, watched as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3, FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer)) else { return }
        FSEventStreamSetDispatchQueue(s, q); FSEventStreamStart(s); stream = s
    }
    private func heard(_ events: [(String, Int)]) {
        var paths: [String: Bool] = [:]
        for (raw, flag) in events {
            var p = raw.hasSuffix("/") ? String(raw.dropLast()) : raw
            if p == real || p.hasPrefix(real + "/") { p = Paths.home + p.dropFirst(real.count) }
            let deep = flag & kFSEventStreamEventFlagMustScanSubDirs != 0
            if folders[p] != nil { paths[p] = paths[p] == true || deep }
            // Events were lost somewhere above the folders we hold
            else if deep { for r in roots() where r.hasPrefix(p + "/") || p.isEmpty { paths[r] = true } }
        }
        if paths.isEmpty { return }
        gently { for (p, deep) in paths { update(p, deep: deep) } }
        changed()
    }
    deinit { if let stream { FSEventStreamStop(stream); FSEventStreamInvalidate(stream); FSEventStreamRelease(stream) } }

    // MARK: Searching
    private struct Hit { var score: Int32, folder: Int32, entry: Int32 }
    /// "行业研究文件夹", "folder research" and "research/" ask for folders only. Nil when the search does not say so.
    static func folderSearch(_ raw: String) -> String? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines), l = s.lowercased()
        var r: Substring?
        if s.hasSuffix("/") { r = s.dropLast() }
        else if s.hasSuffix("文件夹") || s.hasSuffix("文件夾") { r = s.dropLast(3) } else if s.hasPrefix("文件夹") || s.hasPrefix("文件夾") { r = s.dropFirst(3) }
        else { for w in ["folders", "folder"] where r == nil { if l.hasSuffix(" " + w) { r = s.dropLast(w.count + 1) } else if l.hasPrefix(w + " ") { r = s.dropFirst(w.count + 1) } } }
        let t = r?.trimmingCharacters(in: .whitespaces) ?? ""
        return t.contains { $0 != "/" && $0 != "~" } ? t : nil
    }
    /// An app or a photo library is a folder on disk, but nobody thinks of it as one.
    static func isFolder(_ name: String) -> Bool { !name.contains(".") || !packages.contains((name as NSString).pathExtension.lowercased()) }

    /// Every word has to be in the name or in the folders above it, and at least one in the name.
    /// `strong` means the best match starts with what was typed, so it is very likely the one.
    func find(_ raw: String, limit: Int) -> (found: [Made], total: Int, strong: Bool, folders: Int) {
        if let f = Disk.folderSearch(raw) { let r = look(f, limit, onlyFolders: true); if r.total > 0 { return r } } // else the word may be part of a name
        return look(raw, limit, onlyFolders: false)
    }
    private func look(_ raw: String, _ limit: Int, onlyFolders: Bool) -> (found: [Made], total: Int, strong: Bool, folders: Int) {
        // A pasted path and *.pdf both work: slashes and stars separate words
        let words = (raw.hasPrefix(Paths.home + "/") ? String(raw.dropFirst(Paths.home.count)) : raw).split { $0.isWhitespace || $0 == "/" || $0 == "*" }.map(String.init).filter { $0 != "~" }
        let terms = words.map(Disk.key).filter { !$0.isEmpty }
        if terms.isEmpty { return ([], 0, false, 0) }
        // "back trace" also means backtrace, and a name with spaces should count as a whole
        let whole = terms.count == 1 ? [] : [Disk.key(words.joined(separator: " ")), Disk.key(words.joined())]
        let all = list ?? Array(folders.values); list = all
        let parts = min(all.count, 64); if parts == 0 { return ([], 0, false, 0) }
        var hits = [[Hit]](repeating: [], count: parts), totals = [(all: Int, folders: Int)](repeating: (0, 0), count: parts)
        let keep = max(limit, 60) * 2
        hits.withUnsafeMutableBufferPointer { hits in totals.withUnsafeMutableBufferPointer { totals in
            let hits = hits, totals = totals // each part writes only to its own place
            DispatchQueue.concurrentPerform(iterations: parts) { n in
                var mine: [Hit] = [], dirs = 0
                let terms = terms.map { $0.map { $0 } }, whole = whole.map { $0.map { $0 } } // own copies: sharing them makes the threads wait for each other
                for i in stride(from: n, to: all.count, by: parts) {
                    let f = all[i]
                    let above = terms.count == 1 ? [false] : terms.map { w in f.key.withUnsafeBytes { Disk.at(w, in: $0, 0, $0.count) != nil } }
                    f.keys.withUnsafeBytes { keys in f.entries.withUnsafeBufferPointer { entries in for j in entries.indices {
                        let e = entries[j]
                        if onlyFolders && !e.isDir { continue }
                        var sum = 0, named = false, ok = true
                        for (t, w) in terms.enumerated() {
                            let s = Disk.rate(w, keys, Int(e.keyAt), Int(e.keyLen))
                            if s > 0 { named = true; sum += s } else if above[t] { sum += 100 } else { ok = false; break }
                        }
                        if !ok || !named { continue }
                        if e.isDir { if Disk.isFolder(f.name(e)) { dirs += 1 } else if onlyFolders { continue } }
                        var score = sum / terms.count
                        for w in whole { score = max(score, Disk.rate(w, keys, Int(e.keyAt), Int(e.keyLen))) }
                        if score == 900, e.isDir { score = 1000 } // an app is known by its name without .app
                        score += (e.isDir ? 40 : 0) - min(Int(e.keyLen), 60) - 8 * min(f.depth, 12)
                        mine.append(Hit(score: Int32(score), folder: Int32(i), entry: Int32(j)))
                    } } }
                }
                totals[n] = (mine.count, dirs)
                mine.sort { $0.score > $1.score }
                hits[n] = Array(mine.prefix(keep))
            }
        } }
        // The date only settles close calls, so it is read for the best names alone
        let now = Date().timeIntervalSince1970
        var best: [(Made, Double)] = []
        for h in hits.joined().sorted(by: { $0.score > $1.score }).prefix(keep) {
            let f = all[Int(h.folder)], e = f.entries[Int(h.entry)], name = f.name(e), path = f.path + "/" + name
            var s = stat(); guard lstat(path, &s) == 0 else { continue }
            let at = Double(s.st_mtimespec.tv_sec)
            best.append((Made(path: path, name: name, ext: e.isDir ? "" : (name as NSString).pathExtension.lowercased(), ts: at, score: Double(h.score), isDir: e.isDir), Double(h.score) + 60 * exp(-max(0, now - at) / 2.6e6)))
        }
        best.sort { ($0.1, $1.0.path) > ($1.1, $0.0.path) }
        let top = best.first.map { Disk.key($0.0.name) } ?? []
        let typed = [terms[0]] + whole
        let strong = String(decoding: terms.joined(), as: UTF8.self).count > 1 && (whole.isEmpty ? typed : whole).contains { top.starts(with: $0) }
        return (best.prefix(limit).map { $0.0 }, totals.reduce(0) { $0 + $1.all }, strong, totals.reduce(0) { $0 + $1.folders })
    }
    /// Names that are close to what was typed, best first.
    func similar(_ raw: String, limit: Int, except: Set<String>) -> [Made] {
        if let f = Disk.folderSearch(raw) { let r = near(f, limit, except, onlyFolders: true); if !r.isEmpty || except.contains(where: { Disk.key(($0 as NSString).lastPathComponent).starts(with: Disk.key(f)) }) { return r } }
        return near(raw, limit, except, onlyFolders: false)
    }
    private func near(_ raw: String, _ limit: Int, _ except: Set<String>, onlyFolders: Bool) -> [Made] {
        guard let q = Loose(raw) else { return [] }
        let all = list ?? Array(folders.values), parts = min(all.count, 64); list = all
        if parts == 0 { return [] }
        struct Near { var folder: Int32, entry: Int32, exact: UInt32, same: UInt32, typo: UInt32, sound: UInt32, joined: UInt32, above: UInt32 }
        let total = q.units.count
        var near = [[Near]](repeating: [], count: parts), counts = [[Int]](repeating: [], count: parts)
        near.withUnsafeMutableBufferPointer { near in counts.withUnsafeMutableBufferPointer { counts in
            let near = near, counts = counts
            DispatchQueue.concurrentPerform(iterations: parts) { n in
                let q = Loose(copy: q)
                var mine: [Near] = [], df = [Int](repeating: 0, count: total), row = [Int](repeating: 0, count: 48)
                for i in stride(from: n, to: all.count, by: parts) {
                    let f = all[i]
                    let above = f.key.withUnsafeBytes { q.folder($0) }
                    f.keys.withUnsafeBytes { k in for (j, e) in f.entries.enumerated() {
                        if onlyFolders && !(e.isDir && Disk.isFolder(f.name(e))) { continue }
                        let m = q.match(k, Int(e.keyAt), Int(e.keyLen), &row), hit = m.exact | m.same | m.typo | m.sound
                        if hit == 0 { continue }
                        for u in 0..<total where m.exact >> UInt32(u) & 1 == 1 { df[u] += 1 }
                        let have = (hit | above).nonzeroBitCount
                        if have * 5 >= total * 2, have > 1 || total == 1 || q.units[hit.trailingZeroBitCount].isWord { mine.append(Near(folder: Int32(i), entry: Int32(j), exact: m.exact, same: m.same, typo: m.typo, sound: m.sound, joined: m.joined, above: above & ~hit)) }
                    } }
                }
                near[n] = mine; counts[n] = df
            }
        } }
        // Rare words say more
        let weight = (0..<total).map { u -> Double in let df = counts.reduce(0) { $0 + $1[u] }; return log(1 + Double(count) / Double(df + 1)) * (df == 0 ? 0.5 : 1) }
        let sum = max(0.001, weight.reduce(0, +))
        var best: [(Near, Double)] = []
        for n in near.joined() {
            var s = 0.0
            for u in 0..<total { let b = UInt32(1) << UInt32(u); s += weight[u] * (n.exact & b != 0 ? 1 : n.same & b != 0 ? 0.9 : n.typo & b != 0 ? 0.75 : n.sound & b != 0 ? 0.6 : n.above & b != 0 ? 0.5 : 0) }
            s = s / sum + 0.02 * Double(n.joined.nonzeroBitCount)
            if s >= 0.45 { best.append((n, s)) }
        }
        best.sort { $0.1 > $1.1 }
        let bar = (best.first?.1 ?? 0) * 0.65, now = Date().timeIntervalSince1970
        var out: [Made] = []
        for (n, score) in best.prefix(limit * 6) where score >= bar {
            let f = all[Int(n.folder)], e = f.entries[Int(n.entry)], name = f.name(e), path = f.path + "/" + name, ext = e.isDir ? "" : (name as NSString).pathExtension.lowercased()
            if except.contains(path) || !q.exts.isEmpty && !q.exts.contains(ext) { continue }
            let at = modified(path); if at == 0 { continue }
            out.append(Made(path: path, name: name, ext: ext, ts: at, score: score + 0.06 * exp(-max(0, now - at) / 2.6e6) - 0.004 * Double(min(f.depth, 12)) - (e.isDir || Kind.all.exts.contains(ext) ? 0 : 0.05), isDir: e.isDir))
        }
        return Array(out.sorted { ($0.score, $1.path) > ($1.score, $0.path) }.prefix(limit))
    }
    /// Whether the Files view would list something at this path.
    static func covers(_ p: String) -> Bool {
        if Config.skip.contains(where: { p == $0 || p.hasPrefix($0 + "/") }) { return false }
        guard p.hasPrefix(Paths.home + "/") else { return false }
        var parts = p.dropFirst(Paths.home.count + 1).split(separator: "/").map(String.init)
        if parts.first == "Library" {
            guard parts.count > 3, parts[1] == "Mobile Documents", parts[2] == "com~apple~CloudDocs" || parts[3] == "Documents" else { return false }
            parts.removeFirst(3)
        }
        return !parts.contains { $0.hasPrefix(".") } && !parts.dropLast().contains { sealed.contains($0) || $0.contains(".") && packages.contains(($0 as NSString).pathExtension.lowercased()) }
    }
    static func at(_ w: [UInt8], in a: UnsafeRawBufferPointer, _ from: Int, _ len: Int) -> Int? {
        if w.count > len { return nil }
        let start = a.baseAddress! + from
        return w.withUnsafeBytes { memmem(start, len, $0.baseAddress!, w.count) }.map { UnsafeRawPointer($0) - start }
    }
    /// The whole name, the name without its extension, the start, the start of a word, or somewhere inside. 0 if absent.
    private static func rate(_ w: [UInt8], _ keys: UnsafeRawBufferPointer, _ from: Int, _ len: Int) -> Int {
        guard var i = at(w, in: keys, from, len) else { return 0 }
        if i == 0 { return w.count == len ? 1000 : keys[from + w.count] == 46 && !keys[(from + w.count + 1)..<(from + len)].contains(46) ? 900 : 700 }
        while true {
            let c = keys[from + i - 1]
            if !(c >= 97 && c <= 122 || c >= 48 && c <= 57) { return c < 128 ? 500 : 350 }
            guard let next = at(w, in: keys, from + i + 1, len - i - 1) else { return 300 }
            i += 1 + next
        }
    }
}

/// Where something is, in the words Finder uses.
func place(_ path: String) -> String {
    let dir = (path as NSString).deletingLastPathComponent, cloud = Paths.home + "/Library/Mobile Documents/"
    if dir.hasPrefix(cloud + "com~apple~CloudDocs") { return "iCloud Drive" + dir.dropFirst((cloud + "com~apple~CloudDocs").count) }
    if dir.hasPrefix(cloud) { // iCloud~md~obsidian/Documents/Notes
        var p = dir.dropFirst(cloud.count).split(separator: "/").map(String.init)
        p[0] = p[0].split(separator: "~").last.map { $0.capitalized } ?? p[0]
        if p.count > 1, p[1] == "Documents" { p.remove(at: 1) }
        return "iCloud Drive/" + p.joined(separator: "/")
    }
    return tilde(dir)
}
