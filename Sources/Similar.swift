import Foundation
import CoreServices

/// For when the name is not quite what you typed: other words for the same thing, a wrong character that sounds right, a typo, or words left out.
struct Loose {
    /// The parts of a search. Chinese counts by character, other languages by word.
    struct Unit { var bytes: [UInt8] = [], same: [[UInt8]] = [], isWord = false, slack = 0 }
    let units: [Unit], chars: Int, pairs: [[UInt8]], exts: Set<String>
    /// By character: the low half says which part of the search it is, the high half which part it sounds like.
    let table: [UInt32]

    init?(_ raw: String) {
        let q = Query(raw)
        var seq: [Character] = [], u: [Unit] = [], same: [Int: [[UInt8]]] = [:]
        for g in q.grams { let c = Array(g); if seq.last == c[0] { seq += c.dropFirst() } else { seq += c } }
        seq = Array(seq.prefix(16))
        for g in q.grams where g.count == 2 {
            let c = Array(g), s = Words.same(g).map(Disk.key)
            for i in seq.indices.dropLast() where seq[i] == c[0] && seq[i + 1] == c[1] { same[i, default: []] += s; same[i + 1, default: []] += s }
        }
        for (i, c) in seq.enumerated() { u.append(Unit(bytes: Array(String(c).utf8), same: same[i] ?? [])) }
        for w in q.words.prefix(8) { u.append(Unit(bytes: Array(w.utf8), same: Words.same(w).map(Disk.key), isWord: true, slack: w.count >= 8 ? 2 : w.count >= 4 ? 1 : 0)) }
        if u.isEmpty { return nil }
        var t = [UInt32](repeating: 0, count: 65536)
        for (i, c) in seq.enumerated() {
            for h in Loose.sounds[Loose.sound(Lex.pinyin(c))] ?? [] { t[Int(h)] |= 1 << UInt32(16 + i) }
            if let v = c.unicodeScalars.first?.value, v < 65536 { t[Int(v)] |= 1 << UInt32(i) }
        }
        units = u; chars = seq.count; table = t; exts = q.exts
        pairs = seq.count < 2 ? [] : (0..<(seq.count - 1)).map { Array(String(seq[$0...($0 + 1)]).utf8) }
    }

    /// Its own copies of everything: sharing them makes the threads wait for each other.
    init(copy q: Loose) {
        units = q.units.map { Unit(bytes: $0.bytes.map { $0 }, same: $0.same.map { $0.map { $0 } }, isWord: $0.isWord, slack: $0.slack) }
        chars = q.chars; pairs = q.pairs.map { $0.map { $0 } }; exts = q.exts; table = q.table.map { $0 }
    }
    /// Parts found in the folders above a file. Chinese has to match two characters in a row there, because paths are long.
    func folder(_ k: UnsafeRawBufferPointer) -> UInt32 {
        var r: UInt32 = 0
        for (i, p) in pairs.enumerated() where Disk.at(p, in: k, 0, k.count) != nil { r |= 3 << UInt32(i) }
        for (i, u) in units.enumerated() where u.isWord && u.bytes.count > 2 && Disk.at(u.bytes, in: k, 0, k.count) != nil { r |= 1 << UInt32(i) }
        return r
    }

    /// zh and z, or ang and an, are often mixed up.
    private static func sound(_ p: String) -> String {
        var s = p
        for (a, b) in [("zh", "z"), ("ch", "c"), ("sh", "s")] where s.hasPrefix(a) { s = b + s.dropFirst(2) }
        return s.hasSuffix("ng") ? String(s.dropLast()) : s
    }
    /// Characters by how they sound. Takes a moment the first time, so the app asks for it early.
    static let sounds: [String: [UInt16]] = {
        let all = (0x4E00...0x9FA5).map { UInt16($0) }
        let s = all.map { String(UnicodeScalar($0)!) }.joined(separator: "\n") as NSString
        let latin = (s.applyingTransform(.mandarinToLatin, reverse: false) ?? "").applyingTransform(.stripDiacritics, reverse: false) ?? ""
        let lines = latin.lowercased().split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count == all.count else { return [:] }
        var r: [String: [UInt16]] = [:]
        for (c, l) in zip(all, lines) { r[sound(l.filter { $0.isLetter }), default: []].append(c) }
        return r
    }()

    /// Which parts are in a name, as bits: exactly, as another word, misspelt, or by sound.
    func match(_ k: UnsafeRawBufferPointer, _ from: Int, _ len: Int, _ row: inout [Int]) -> (exact: UInt32, same: UInt32, typo: UInt32, sound: UInt32, joined: UInt32) {
        var exact: UInt32 = 0, same: UInt32 = 0, typo: UInt32 = 0, sound: UInt32 = 0, joined: UInt32 = 0
        if chars > 0 {
            var i = from, before: UInt32 = 0
            let end = from + len
            while i < end {
                let b = k[i]
                if b >= 0xE0 && b < 0xF0 && i + 2 < end {
                    let v = table[(Int(b) & 15) << 12 | (Int(k[i + 1]) & 63) << 6 | Int(k[i + 2]) & 63], either = (v | v >> 16) & 0xFFFF
                    exact |= v & 0xFFFF
                    // One character that merely sounds the same means nothing. Two in a row do.
                    let pair = before << 1 & either
                    sound |= pair | pair >> 1; joined |= pair
                    before = either; i += 3
                } else { before = 0; i += 1 }
            }
        }
        for (n, u) in units.enumerated() {
            let bit = UInt32(1) << UInt32(n)
            if u.isWord { if Disk.at(u.bytes, in: k, from, len) != nil { exact |= bit; continue } } else if exact & bit != 0 { continue }
            if u.same.contains(where: { Loose.has($0, k, from, len) }) { same |= bit }
            else if u.slack > 0, Loose.near(u.bytes, u.slack, k, from, len, &row) { typo |= bit }
        }
        return (exact, same, typo, sound & ~exact & ~same, joined)
    }
    private static func letter(_ c: UInt8) -> Bool { c >= 97 && c <= 122 || c >= 48 && c <= 57 }
    /// Another word must start where a word starts, and a very short one must be the whole word.
    private static func has(_ w: [UInt8], _ k: UnsafeRawBufferPointer, _ from: Int, _ len: Int) -> Bool {
        var at = 0
        while let i = Disk.at(w, in: k, from + at, len - at) {
            let s = at + i, e = s + w.count
            if w[0] >= 128 || (s == 0 || !letter(k[from + s - 1])) && (w.count > 3 || e == len || !letter(k[from + e])) { return true }
            at = s + 1
        }
        return false
    }
    /// projcet for project
    private static func swapped(_ w: [UInt8], _ k: UnsafeRawBufferPointer, _ s: Int) -> Bool {
        guard let i = w.indices.first(where: { w[$0] != k[s + $0] }), i + 1 < w.count else { return false }
        return w[i] == k[s + i + 1] && w[i + 1] == k[s + i]
    }
    /// A word in the name that differs by a letter or two. The first letter has to be right, which it nearly always is.
    private static func near(_ w: [UInt8], _ slack: Int, _ k: UnsafeRawBufferPointer, _ from: Int, _ len: Int, _ row: inout [Int]) -> Bool {
        var s = from
        let end = from + len
        while s < end {
            if !letter(k[s]) { s += 1; continue }
            var e = s; while e < end, letter(k[e]) { e += 1 }
            let n = e - s
            if k[s] == w[0], abs(n - w.count) <= slack, n < 40 {
                for j in 0...n { row[j] = j }
                for i in 1...w.count {
                    var corner = row[0]; row[0] = i
                    for j in 1...n { let up = row[j]; row[j] = min(up + 1, row[j - 1] + 1, corner + (w[i - 1] == k[s + j - 1] ? 0 : 1)); corner = up }
                }
                if row[n] <= slack || n == w.count && row[n] == 2 && swapped(w, k, s) { return true }
            }
            s = e
        }
        return false
    }
}

/// Files that mention every word, from the text macOS has already indexed for Spotlight.
enum Contents {
    private static let longer = ["澳大": "澳大利亚", "马来": "马来西亚", "新加": "新加坡"]
    static func find(_ raw: String, limit: Int) -> [Made] {
        guard Config.readFiles, Disk.folderSearch(raw) == nil else { return [] }
        let q = Query(raw), words = (Words.split(q.grams.isEmpty ? "" : raw).filter { w in q.grams.contains { w.contains($0) } } + q.words.filter { $0.count > 2 }).prefix(6)
        if words.isEmpty { return [] }
        // Stay in the language of the search at first. English words are common enough to bring in files about something else.
        let chinese = !q.grams.isEmpty, first = ask(words, q, chinese ? { !$0.first!.isASCII } : { _ in true })
        let all = chinese && first.count < 3 ? first + ask(words, q, { _ in true }) : first
        // A file that also has one of the words in its path is more likely about it
        let near = words.flatMap { [$0] + Words.same($0) }.filter { !$0.first!.isASCII || $0.count > 3 }
        func rank(_ m: Made) -> Double { let p = m.path.lowercased(); return m.score + (near.contains { p.contains($0) } ? 2 : 0) }
        var seen = Set<String>() // one copy of each is enough here
        return Array(all.map { ($0, rank($0)) }.sorted { ($0.1, $0.0.ts) > ($1.1, $1.0.ts) }.map { $0.0 }.filter { seen.insert($0.name).inserted }.prefix(limit))
    }
    private static func ask(_ words: ArraySlice<String>, _ q: Query, _ use: (String) -> Bool) -> [Made] {
        let test = words.map { w in "(" + ([w] + Words.same(w).filter(use)).map { o in o.first!.isASCII ? "kMDItemTextContent == \"\(o)*\"cdw" : "kMDItemTextContent == \"\(longer[o] ?? o)\"cd" }.joined(separator: " || ") + ")" }.joined(separator: " && ")
        guard let m = MDQueryCreate(nil, test as CFString, nil, nil) else { return [] }
        MDQuerySetSearchScope(m, [Paths.home] as CFArray, 0); MDQuerySetMaxCount(m, 400)
        guard MDQueryExecute(m, CFOptionFlags(kMDQuerySynchronous.rawValue)) else { return [] }
        var out: [Made] = []
        for i in 0..<MDQueryGetResultCount(m) {
            guard let raw = MDQueryGetResultAtIndex(m, i), let p = MDItemCopyAttribute(Unmanaged<MDItem>.fromOpaque(raw).takeUnretainedValue(), kMDItemPath) as? String, Disk.covers(p) else { continue }
            let name = (p as NSString).lastPathComponent, ext = (name as NSString).pathExtension.lowercased()
            if !q.exts.isEmpty && !q.exts.contains(ext) || Ingest.code.contains(ext) { continue }
            out.append(Made(path: p, name: name, ext: ext, ts: modified(p), score: Kind.all.exts.contains(ext) ? 1 : 0))
        }
        return out
    }
}
