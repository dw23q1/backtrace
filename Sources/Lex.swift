import Foundation

/// Text handling: tokens, pinyin, sound-alikes, redaction. Fixed rules only, no model.
enum Lex {
    // MARK: Per-character caches (traditional to simplified, pinyin)
    private static var simp: [Character: Character] = [:]
    private static var py: [Character: String] = [:]
    private static let lock = NSLock() // searches, reading and the Files view run on separate queues

    static func isCJK(_ c: Character) -> Bool {
        guard let v = c.unicodeScalars.first?.value else { return false }
        return (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v)
    }
    static func simplify(_ c: Character) -> Character {
        lock.lock(); defer { lock.unlock() }
        if let s = simp[c] { return s }
        let r = String(c).applyingTransform(StringTransform("Hant-Hans"), reverse: false)?.first ?? c
        simp[c] = r
        return r
    }
    static func pinyin(_ c: Character) -> String {
        lock.lock(); defer { lock.unlock() }
        if let s = py[c] { return s }
        let m = String(c).applyingTransform(.mandarinToLatin, reverse: false) ?? ""
        let r = (m.applyingTransform(.stripDiacritics, reverse: false) ?? m).lowercased().filter { $0.isLetter }
        py[c] = r
        return r
    }

    struct Tokens { var words: [String] = []; var grams: [String] = []; var pys: [String] = [] }

    /// English by word, Chinese by adjacent character pairs.
    static func tokenize(_ s: String) -> Tokens {
        var t = Tokens()
        var word = "", run: [Character] = []
        func flushWord() {
            if word.count >= 2 && word.count <= 32 { t.words.append(word) }
            word = ""
        }
        func flushRun() {
            if run.count == 1 { t.grams.append(String(run[0])) }
            if run.count > 1 {
                for i in 0..<(run.count - 1) {
                    t.grams.append(String([run[i], run[i + 1]]))
                    t.pys.append("py" + pinyin(run[i]) + pinyin(run[i + 1]))
                }
            }
            run = []
        }
        for raw in s {
            if isCJK(raw) { flushWord(); run.append(simplify(raw)) }
            else if raw.isASCII && (raw.isLetter || raw.isNumber) { flushRun(); word += raw.lowercased() }
            else { flushWord(); flushRun() }
        }
        flushWord(); flushRun()
        return t
    }

    // MARK: Sound-alikes. Dictation often turns Orats into ORETS and Alpaca into alpeca.
    static func soundKey(_ w: String) -> String {
        var s = w.lowercased()
        for (a, b) in [("ph", "f"), ("ck", "k"), ("sch", "s"), ("tch", "c"), ("ch", "c"), ("sh", "s"), ("qu", "k"), ("x", "ks")] {
            s = s.replacingOccurrences(of: a, with: b)
        }
        var out = ""
        for (i, c) in s.enumerated() {
            let m: Character?
            switch c {
            case "a", "e", "i", "o", "u", "y": m = i == 0 ? "a" : nil
            case "h", "w": m = i == 0 ? c : nil
            case "c", "k", "q", "g": m = "k"
            case "d", "t": m = "t"
            case "z", "s", "j": m = "s"
            case "b", "p": m = "p"
            case "v", "f": m = "f"
            case "m", "n": m = "n"
            default: m = c.isNumber ? c : c
            }
            if let m, out.last != m { out.append(m) }
        }
        return out
    }

    static func distance(_ a: String, _ b: String, max limit: Int) -> Int {
        let x = Array(a.utf8), y = Array(b.utf8)
        if abs(x.count - y.count) > limit { return limit + 1 }
        var prev = Array(0...y.count)
        for i in 1...Swift.max(1, x.count) where i <= x.count {
            var cur = [i] + Array(repeating: 0, count: y.count)
            var best = i
            for j in 1...Swift.max(1, y.count) where j <= y.count {
                cur[j] = Swift.min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
                best = Swift.min(best, cur[j])
            }
            if best > limit { return limit + 1 }
            prev = cur
        }
        return prev[y.count]
    }

    // MARK: Redaction. People paste keys into chats, so known formats are removed before anything is stored.
    private static let secretPatterns: [NSRegularExpression] = [
        #"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?(-----END [A-Z ]*PRIVATE KEY-----|$)"#,
        #"\b(sk|pk|rk|ghp|gho|ghs|github_pat|xox[abprs]|glpat|hf|tvly|npg|vcp)[-_][A-Za-z0-9_\-]{12,}"#,
        #"\b(AKIA|ASIA|AIza|PK|CK|AK)[A-Z0-9][A-Za-z0-9_\-]{14,}\b"#,
        #"\beyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}(\.[A-Za-z0-9_\-]+)?"#,
        #"(?i)(?<=bearer )[A-Za-z0-9._\-]{16,}"#,
        #"://[^/\s:@]+:[^/\s@]+@"#,
        #"(?i)\b[a-z0-9_]*(password|passwd|secret|token|api[_ -]?key|access[_ -]?key|密码|密钥|口令|验证码)[a-z0-9_]*["']?\s*(=|:|：|是|为)\s*["'`]?[^\s"'`，。,;<>]{4,}"#,
        #"(?<![A-Za-z0-9/_\-])(?=[A-Za-z0-9]*[0-9])(?=[A-Za-z0-9]*[a-z])(?=[A-Za-z0-9]*[A-Z])[A-Za-z0-9]{32,}\b"#,
    ].map { try! NSRegularExpression(pattern: $0) }

    static func redact(_ s: String) -> String {
        var r = s
        for p in secretPatterns {
            r = p.stringByReplacingMatches(in: r, range: NSRange(r.startIndex..., in: r), withTemplate: "[redacted]")
        }
        return r
    }

    // MARK: Cleaning
    private static let tagBlocks = try! NSRegularExpression(
        pattern: #"<(system-reminder|command-message|command-args|local-command-stdout|local-command-caveat|task-notification|recommended_plugins|environment_context|user_instructions)[^>]*>[\s\S]*?</\1>"#)
    private static let looseTags = try! NSRegularExpression(pattern: #"</?(pasted_content|hc|command-name)[^>]*>"#)
    private static let junkPrefixes = ["# AGENTS.md instructions", "<skill>", "Base directory for this skill", "You are a subagent",
        "[Request interrupted", "Tool loaded.", "This session is being continued", "Caveat:", "<environment_context", "<turn_aborted", "<ci-monitor-event", "<side-sessions-event",
        "<bash-input>", "<bash-stdout>", "<artifact-view-context", "[IMPORTANT: ", "[ASYNC DELEGATION", "[Background process", "[INTERNAL NOTIFICATION", "[System: ", "[System note", "[CONTEXT COMPACTION", "[SILENT", "Side conversation boundary."]
    private static let comments = try! NSRegularExpression(pattern: #"<!--[\s\S]*?-->"#)
    private static let skillAsk = "The user has provided the following instruction alongside the skill invocation:"
    /// Codex automations report inside a <heartbeat> block. Only the message is worth keeping, and only if it was meant to be seen.
    private static func heartbeat(_ s: String) -> String {
        func part(_ t: String) -> String { s.range(of: "<\(t)>").flatMap { a in s.range(of: "</\(t)>", range: a.upperBound..<s.endIndex).map { String(s[a.upperBound..<$0.lowerBound]) } } ?? "" }
        return part("decision") == "NOTIFY" ? part("message") : ""
    }

    static func clean(_ s: String) -> String? {
        var r = tagBlocks.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
        r = looseTags.stringByReplacingMatches(in: r, range: NSRange(r.startIndex..., in: r), withTemplate: "")
        r = comments.stringByReplacingMatches(in: r, range: NSRange(r.startIndex..., in: r), withTemplate: "")
        r = r.trimmingCharacters(in: .whitespacesAndNewlines)
        if r.hasPrefix("<heartbeat>") { r = heartbeat(r).trimmingCharacters(in: .whitespacesAndNewlines) }
        // Hermes puts a whole skill in front of what the user typed
        if r.hasPrefix("[IMPORTANT: The user has invoked"), let a = r.range(of: skillAsk) { r = r[a.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines) }
        if r.isEmpty || junkPrefixes.contains(where: { r.hasPrefix($0) }) { return nil }
        if r.count > 8000 { r = String(r.prefix(8000)) + "…" }
        return redact(r)
    }

    /// "Anything else?" is politeness, not a question that blocks the work.
    private static let polite = try! NSRegularExpression(pattern: #"(?i)(anything else|something else|any (other |more )?questions|does (that|this) (help|make sense|work for you|look (good|right|ok))|how does (that|this) (look|sound)|(what else|how else) can i|sound good|还有(什么|其他|别的)[^。？?]{0,12}[？?]$|(有|需要)(其他|别的)[^。？?]{0,10}[？?]$|(这样|你觉得)(可以|行|如何|怎么样|好)[^。？?]{0,3}[？?]$)"#)
    static func isPolite(_ question: String) -> Bool {
        // Judge the last sentence only: a real question may come just before a polite one, but then the polite one is what was left open
        let q = question.split(whereSeparator: { "。！!.\n".contains($0) }).last.map { String($0).trimmingCharacters(in: .whitespaces) } ?? question
        return q.count < 60 && polite.firstMatch(in: q, range: NSRange(q.startIndex..., in: q)) != nil
    }

    static func oneLine(_ s: String, _ n: Int) -> String {
        let t = s.split(whereSeparator: { $0.isNewline || $0 == " " }).joined(separator: " ")
        return t.count > n ? String(t.prefix(n)) + "…" : t
    }
}
