import AppKit

setvbuf(stdout, nil, _IOLBF, 0)
let args = Array(CommandLine.arguments.dropFirst()).filter { !$0.hasPrefix("-psn") && !$0.hasPrefix("-NS") }

/// Files and folders by name. With "-", stays open and answers one search per line, the way the window does.
func find(_ q: String) -> Int32 {
    let queue = DispatchQueue(label: "backtrace.disk", qos: .userInitiated), d = Disk()
    func answer(_ q: String) -> Int {
        let r = d.find(q, limit: 40)
        for m in r.found { print(m.path + (m.isDir ? "/" : "")) }
        return r.total
    }
    if q.isEmpty { print("Usage: backtrace --find <part of a name>"); return 2 }
    if q != "-" {
        d.start(); let r = d.find(q, limit: 40); var seen = Set(r.found.map { $0.path }), any = !r.found.isEmpty
        func list(_ l: [Made], _ title: String) { let l = l.filter { seen.insert($0.path).inserted }; if !l.isEmpty { any = true; print(title); l.forEach { print($0.path + ($0.isDir ? "/" : "")) } } }
        for m in r.found { print(m.path + (m.isDir ? "/" : "")) }
        if r.total < 10 { list(d.similar(q, limit: 20, except: seen), "Similar names:"); list(Contents.find(q, limit: 20), "Mentioned inside:") }
        if !any { print("Nothing found") }
        return any ? 0 : 1
    }
    queue.sync { let t = Date(); d.start(on: queue); print("\(d.count) names in \(Int(Date().timeIntervalSince(t) * 1000)) ms") }
    while let l = readLine() { if l.hasPrefix("~") { queue.sync { let t = Date(), n = d.similar(String(l.dropFirst()), limit: 20, except: []); n.forEach { print($0.path) }; print("= \(n.count) in \(String(format: "%.1f", Date().timeIntervalSince(t) * 1000)) ms") }; continue }
        queue.sync { let t = Date(), n = answer(l); print("= \(n) in \(String(format: "%.1f", Date().timeIntervalSince(t) * 1000)) ms") } }
    return 0
}

func cli(_ a: [String]) -> Int32 {
    if a[0] == "--find" { return find(a.dropFirst().joined(separator: " ")) }
    let db = openStore(), s = Search(db)
    if a[0] == "--index" {
        let t = Date(), i = Ingest(db); i.all(); i.bodies()
        print("Added \(i.added) messages in \(String(format: "%.1f", Date().timeIntervalSince(t))) s. Total: \(db.one("SELECT count(*) FROM sess WHERE updated>0")) conversations, \(db.one("SELECT count(*) FROM doc")) messages, \(db.one("SELECT count(*) FROM file")) files, \(db.one("SELECT count(*) FROM body")) read")
        return 0
    }
    let i = Ingest(db); i.all(); i.bodies(budget: 1.5)
    if a[0] == "--waiting" {
        for t in s.waiting() { print("\(ago(t.updated))\t\(label(t.agent))\t\(t.title)\n\t\(Lex.oneLine(t.need, 160))") }
        return 0
    }
    if a[0] == "--running" {
        let l = s.running()
        if l.isEmpty { print("Nothing is running") }
        for t in l { print("\(t.live!.text)\t\(label(t.agent))\(t.account.isEmpty ? "" : " (\(t.account))")\t\(t.title)\t\(t.cwd)") }
        return 0
    }
    if a[0] == "--artifacts" {
        let w = a.dropFirst().joined(separator: " ")
        for m in w.isEmpty ? s.recent(kind: .all, limit: 40) : s.run(w, artifacts: 40).made { print("\(m.whenText)\t\(label(m.agent))\t\(m.name)\t\(m.path)") }
        return 0
    }
    let handoff = a[0] == "--handoff"
    let q = a.dropFirst(a[0].hasPrefix("--") ? 1 : 0).joined(separator: " ")
    if a[0].hasPrefix("--") && !handoff || q.isEmpty { print("Usage: backtrace <what you remember> | --handoff <what you remember> | --artifacts [what you remember] | --find <part of a name> | --waiting | --running | --index"); return a[0] == "--help" ? 0 : 2 }
    let r = s.run(q)
    if handoff { guard let t = r.talks.first else { print("Nothing found"); return 1 }; print(s.handoff(t)); return 0 }
    if r.talks.isEmpty && r.made.isEmpty { print("Nothing found"); return 1 }
    if !r.made.isEmpty { print("Artifacts") }
    for m in r.made { print("  \(m.name)  [\(m.whenText) · \(label(m.agent)) · \(m.talk)]\n    \(m.path)" + (m.quote.isEmpty ? "" : "\n    “\(m.quote)”")) }
    if !r.talks.isEmpty { print("Conversations") }
    for t in r.talks { print("  \(t.title)  [\(ago(t.updated)) · \(label(t.agent))\(t.account.isEmpty ? "" : " · " + t.account)]\n    \(t.quote)\n    \(resumeCommand(t) ?? "")") }
    return 0
}

if let f = args.first, !["--show", "--snapshot", "--selftest", "--tabtest"].contains(f) { Lang.now = "en"; exit(cli(args)) }
MainActor.assumeIsolated { runApp(args) }
