import Foundation
import PDFKit

/// Reads the text inside documents. Everything stays on this Mac.
enum Body {
    static let exts: Set<String> = ["md", "txt", "csv", "html", "htm", "docx", "xlsx", "pptx", "pdf"]
    static let partSize = 700, maxParts = 160

    /// nil when the file cannot be read right now; empty when it holds no text, such as a scan.
    static func text(_ path: String, _ ext: String) -> String? {
        switch ext {
        case "docx": return office(path, ["word/document.xml"])
        case "xlsx": return office(path, ["xl/workbook.xml", "xl/sharedStrings.xml", "xl/worksheets/*.xml"])
        case "pptx": return office(path, ["ppt/slides/*.xml"])
        case "pdf":
            guard let d = PDFDocument(url: URL(fileURLWithPath: path)) else { return FileManager.default.isReadableFile(atPath: path) ? "" : nil }
            return (0..<min(60, d.pageCount)).compactMap { i in autoreleasepool { d.page(at: i)?.string } }.joined(separator: "\n")
        default:
            guard let d = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else { return nil }
            if ext == "html" || ext == "htm" { return strip(d, inline: ["a", "b", "i", "em", "strong", "span", "code", "u", "mark", "small", "sub", "sup", "font"]) }
            // Rows of numbers say little; the headings and first rows say what a table is about
            return String(decoding: d.prefix(ext == "csv" ? 6000 : 600_000), as: UTF8.self)
        }
    }

    /// Office files are zip archives of XML.
    private static func office(_ path: String, _ inside: [String]) -> String? {
        guard FileManager.default.isReadableFile(atPath: path) else { return nil }
        let t = Process(), out = Pipe()
        t.executableURL = URL(fileURLWithPath: "/usr/bin/unzip"); t.arguments = ["-p", path] + inside
        t.standardOutput = out; t.standardError = FileHandle.nullDevice; t.standardInput = FileHandle.nullDevice
        guard (try? t.run()) != nil else { return nil }
        var d = Data()
        while let c = try? out.fileHandleForReading.read(upToCount: 1 << 20), !c.isEmpty { if d.count < 24 << 20 { d.append(c) } }
        t.waitUntilExit()
        // Sheet names are attributes, so lift them out before the tags go
        let names = String(decoding: d.prefix(20000), as: UTF8.self).components(separatedBy: "<sheet name=\"").dropFirst().compactMap { $0.split(separator: "\"").first.map(String.init) }
        return (names + [strip(d, inline: nil)]).joined(separator: " ")
    }

    /// Drops tags. A word can be split across tags, so only tags that end a block leave a space behind.
    /// inline: the tags that leave none. nil means Office XML, where only the ends of paragraphs and cells do.
    static func strip(_ d: Data, inline: Set<String>?) -> String {
        var out: [UInt8] = []; let limit = 600_000
        d.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
            let n = b.count; var i = 0
            func at(_ s: StaticString, _ p: Int) -> Bool {
                guard p + s.utf8CodeUnitCount <= n else { return false }
                for k in 0..<s.utf8CodeUnitCount where (b[p + k] >= 65 && b[p + k] <= 90 ? b[p + k] + 32 : b[p + k]) != s.utf8Start[k] { return false }
                return true
            }
            func skip(past s: StaticString) { while i < n && !at(s, i) { i += 1 }; i += s.utf8CodeUnitCount }
            while i < n && out.count < limit {
                guard b[i] == 60 else { out.append(b[i]); i += 1; continue }
                if at("<!--", i) { skip(past: "-->"); continue }
                if at("<script", i) { skip(past: "</script"); skip(past: ">"); continue }
                if at("<style", i) { skip(past: "</style"); skip(past: ">"); continue }
                if at("<svg", i) { skip(past: "</svg"); skip(past: ">"); continue }
                i += 1
                let closing = i < n && b[i] == 47; if closing { i += 1 }
                var name: [UInt8] = []
                while i < n, b[i] != 62, b[i] != 32, b[i] != 47, name.count < 24 { name.append(b[i]); i += 1 }
                while i < n && b[i] != 62 { i += 1 }
                i += 1
                let t = String(decoding: name, as: UTF8.self).lowercased()
                if let inline { if !inline.contains(t) { out.append(32) } }
                else if t == "w:tab" || t == "w:br" || closing && ["w:p", "a:p", "w:tc", "si", "is", "v", "c"].contains(t) { out.append(32) }
            }
        }
        var s = String(decoding: out, as: UTF8.self)
        for (a, r) in [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&amp;", "&")] { s = s.replacingOccurrences(of: a, with: r) }
        return s
    }

    static func parts(_ text: String) -> [String] {
        let flat = Array(text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").prefix(partSize * maxParts))
        return stride(from: 0, to: flat.count, by: partSize).map { String(flat[$0..<min(flat.count, $0 + partSize)]) }
    }

    // MARK: Dates in names
    private static let dated = try! NSRegularExpression(pattern: #"(?<![0-9])(20[0-9]{2})([-_.年]?)(1[0-2]|0?[1-9])([-_.月]?)(0[1-9]|[12][0-9]|3[01]|[1-9])(?![0-9])"#)
    /// The day a file is about, from its own name or else the folder it is in: 2026-12-16.pdf, 20261216_notes.md, 2026-12-16/report.md
    static func day(_ path: String) -> Double? {
        let p = path as NSString
        for s in [p.lastPathComponent, (p.deletingLastPathComponent as NSString).lastPathComponent] {
            let ns = s as NSString
            for m in dated.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
                let g = (1...5).map { ns.substring(with: m.range(at: $0)) }
                // Without separators only the full eight digits are a date
                if g[1].isEmpty != g[3].isEmpty || g[1].isEmpty && (g[2].count, g[4].count) != (2, 2) { continue }
                var c = DateComponents(); c.year = Int(g[0]); c.month = Int(g[2]); c.day = Int(g[4])
                let cal = Calendar(identifier: .gregorian)
                if let d = cal.date(from: c), cal.component(.day, from: d) == c.day { return d.timeIntervalSince1970 }
            }
        }
        return nil
    }
}

extension Ingest {
    /// Reads documents that are new or have changed. Only files an agent made or worked with; those you merely opened stay unread.
    /// Slow work happens outside the write lock. budget: seconds to spend, so a command line search does not wait for a first full read.
    func bodies(budget: Double = .infinity) {
        let start = Date()
        var known: [String: (Int, Double, Double)] = [:], want: [(String, String)] = []
        db.run("SELECT path,id,at,size FROM body") { known[$0.str(0)] = ($0.int(1), $0.dbl(2), $0.dbl(3)) }
        if Config.readFiles { db.run("SELECT path,ext FROM file") { r in if Body.exts.contains(r.str(1)), !r.str(0).hasPrefix("http") { want.append((r.str(0), r.str(1))) } } }
        var held: [String: String] = [:], live = Set<String>(), todo: [(String, String, Double, Double)] = []
        for (p, ext) in want {
            guard let real = Files.locate(p) else { continue }
            held[p] = real
            guard live.insert(real).inserted else { continue }
            var st = stat()
            // Reading a file that is only in iCloud would download it
            guard stat(real, &st) == 0, st.st_flags & 0x4000_0000 == 0, st.st_size < 80 << 20 else { continue }
            let at = Double(st.st_mtimespec.tv_sec), size = Double(st.st_size)
            if let k = known[real], k.1 == at, k.2 == size { continue }
            todo.append((real, ext, at, size))
        }
        let gone = known.keys.filter { !live.contains($0) && (!Config.readFiles || Body.isGone($0) || FileManager.default.fileExists(atPath: $0)) }
        if !gone.isEmpty, db.begin() { gone.forEach { forgetBody($0) }; db.exec("COMMIT") }
        todo.sort { $0.2 > $1.2 }
        var i = 0
        while i < todo.count, Date().timeIntervalSince(start) < budget {
            var ready: [(String, Double, Double, [(String, String)])] = []
            while i < todo.count, ready.count < 16, Date().timeIntervalSince(start) < budget {
                let (p, ext, at, size) = todo[i]; i += 1
                autoreleasepool {
                    guard let t = Body.text(p, ext) else { return }
                    ready.append((p, at, size, Body.parts(Lex.redact(t)).map { ($0, Body.tokens($0)) }))
                }
            }
            guard db.begin() else { return }
            for (p, at, size, parts) in ready {
                forgetBody(p)
                db.run("INSERT INTO body(path,at,size,n) VALUES(?,?,?,?)", [p, at, size, parts.count])
                let b = db.lastID
                for (n, x) in parts.enumerated() {
                    db.run("INSERT INTO part(body,n,text) VALUES(?,?,?)", [b, n, x.0])
                    db.run("INSERT INTO pfts(rowid,t) VALUES(?,?)", [db.lastID, x.1])
                }
            }
            db.exec("COMMIT")
        }
        var now: [String: String] = [:]
        db.run("SELECT path,real FROM held") { now[$0.str(0)] = $0.str(1) }
        if now != held, db.begin() {
            db.run("DELETE FROM held")
            for (p, r) in held { db.run("INSERT INTO held VALUES(?,?)", [p, r]) }
            db.exec("COMMIT")
        }
    }
    private func forgetBody(_ path: String) {
        var id = 0, ps: [(Int, String)] = []
        db.run("SELECT id FROM body WHERE path=?", [path]) { id = $0.int(0) }
        guard id > 0 else { return }
        db.run("SELECT id,text FROM part WHERE body=?", [id]) { ps.append(($0.int(0), $0.str(1))) }
        for (r, t) in ps { db.run("INSERT INTO pfts(pfts,rowid,t) VALUES('delete',?,?)", [r, Body.tokens(t)]) }
        db.run("DELETE FROM part WHERE body=?", [id]); db.run("DELETE FROM body WHERE id=?", [id])
    }
}
extension Body {
    static func tokens(_ s: String) -> String { let k = Lex.tokenize(s); return Set(k.words + k.grams).sorted().joined(separator: " ") }
    /// Really gone, as opposed to in a folder this process may not look into.
    static func isGone(_ p: String) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: p) { return false }
        var dir = (p as NSString).deletingLastPathComponent
        while dir.count > 1, !fm.fileExists(atPath: dir) { dir = (dir as NSString).deletingLastPathComponent }
        return (try? fm.contentsOfDirectory(atPath: dir)) != nil
    }
}
