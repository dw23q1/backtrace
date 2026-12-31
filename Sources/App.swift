import AppKit
import SwiftUI
import Carbon.HIToolbox
import ServiceManagement
import QuickLookThumbnailing

/// The only way a link or file gets opened. The self-test swaps in a recorder.
nonisolated(unsafe) var launch: (URL) -> Void = { NSWorkspace.shared.open($0) }
/// Whether an app on this Mac opens such links.
nonisolated(unsafe) var opens: (URL) -> Bool = { NSWorkspace.shared.urlForApplication(toOpen: $0) != nil }

/// The conversation in its own desktop app. Nil if that app is not installed or cannot show it.
func appLink(_ t: Talk) -> URL? {
    guard t.isPlain else { return nil }
    let s: String
    switch t.agent {
    // The Claude app reads only the usual settings folder, so a second account's conversations stay in the terminal
    case "claude" where t.home.isEmpty: s = "claude://resume?session=" + t.sid
    case "codex": s = "codex://threads/" + t.sid
    case "opencode": s = "opencode://session?id=" + t.sid
    default: return nil
    }
    return URL(string: s).flatMap { opens($0) ? $0 : nil }
}


enum Item: Identifiable {
    case made(Made), talk(Talk), opened(Made), found(Made) // found: by name. An opened file can also be listed under Files, so it needs its own id
    var id: String { switch self { case .made(let m): return "f" + m.path; case .opened(let m): return "o" + m.path; case .found(let m): return "f" + m.path; case .talk(let t): return "t\(t.id)" } }
}

/// A heading and its rows. `kind` says what it holds, so nothing depends on the words or the language of the title.
struct Section {
    enum Kind { case running, waiting, recent, removed, talks, files, folders, similar, mentioned, day, account }
    let kind: Kind, title: String; var items: [Item]
    init(_ kind: Kind, _ items: [Item], title: String? = nil) { self.kind = kind; self.items = items; self.title = title ?? Section.name(kind) }
    private static func name(_ k: Kind) -> String {
        switch k {
        case .running: L("Running", "运行中"); case .waiting: L("Waiting for you", "等你回复"); case .recent: L("Recent", "最近"); case .removed: L("Removed", "已移除"); case .talks: L("Conversations", "对话")
        case .files: L("Files", "文件"); case .folders: L("Folders", "文件夹"); case .similar: L("Similar names", "名字相近"); case .mentioned: L("Mentioned inside", "内容里提到"); case .day, .account: ""
        }
    }
}

/// A read-only connection of its own for one queue, opened when first needed.
final class Reader: @unchecked Sendable {
    private var s: Search?
    var search: Search? { if s == nil { s = DB(Paths.support + "/index.sqlite", readonly: true).map(Search.init) }; return s }
}

enum Scope: String, CaseIterable, Identifiable { case all = "All", artifacts = "AI Artifacts", talks = "Conversations", running = "Running", files = "Files"; var id: String { rawValue }
    var title: String { switch self { case .all: L("All", "全部"); case .artifacts: L("AI Artifacts", "AI 产出"); case .talks: L("Conversations", "对话"); case .running: L("Running", "运行中"); case .files: L("Files", "文件") } } }

/// The number of the newest search, readable from any queue.
final class Turn: @unchecked Sendable { private let l = NSLock(); private var n = 0; var v: Int { get { l.lock(); defer { l.unlock() }; return n } set { l.lock(); n = newValue; l.unlock() } } }

@MainActor final class Model: ObservableObject {
    @Published var text = "" { didSet { if text != oldValue { if text.isEmpty { quietUntil = Date().addingTimeInterval(1) }; ask() } } }
    @Published var scope = Scope.all { didSet { if scope != oldValue { ask() } } }
    @Published var kind = Kind.all { didSet { if kind != oldValue { ask() } } }
    @Published var groups: [Section] = []
    @Published var sel = 0 { didSet { preview() } }
    @Published var lines: [Line] = []
    @Published var outputs: [String] = []
    @Published var chips: [String] = []
    @Published var toast = ""
    @Published var busy = false
    @Published var names = 0 // how many files and folders the Files view knows
    @Published var lifted: String? // the row being dragged out of the window
    @Published var recording: String? // not nil while waiting for a new shortcut; says what was wrong with the last try
    var stopRecording: () -> Void = {}
    var hide: () -> Void = {}, settings: () -> Void = {}
    var items: [Item] { groups.flatMap { $0.items } }
    var current: Item? { items.indices.contains(sel) ? items[sel] : nil }

    var file: Made? { switch current { case .made(let m), .opened(let m), .found(let m): return m; default: return nil } }

    var isWaiting: Bool { if text.isEmpty, case .talk(let t) = current { return !t.need.isEmpty && !t.dismissed }; return false }
    var isDismissed: Bool { if text.isEmpty, case .talk(let t) = current { return t.dismissed }; return false }
    @Published var order = TabOrder.load() { didSet { if order != oldValue { TabOrder.save(order); if !text.isEmpty { ask(keep: true) } } } }
    /// Shortcuts follow the position of a tab, as in a browser.
    private func key(_ s: Scope) -> String? { visible.firstIndex(of: s).map { "⌘\($0 + 1)" } }
    /// How the window looks each time it opens.
    func reset() { text = ""; scope = first; kind = .all }
    var first: Scope { let s = TabOrder.start; return visible.contains(s) ? s : visible[0] }
    func pick(_ i: Int) { if visible.indices.contains(i) { scope = visible[i] } }
    @Published var hidden = TabOrder.loadHidden() { didSet { if hidden != oldValue { TabOrder.saveHidden(hidden); if !text.isEmpty { ask(keep: true) } } } }
    var visible: [Scope] { order.filter { !hidden.contains($0) } }
    func toggle(_ s: Scope) {
        if hidden.contains(s) { hidden.remove(s); return }
        let v = visible
        guard v.count > 1, let i = v.firstIndex(of: s) else { return }
        if scope == s { scope = v[i == 0 ? 1 : i - 1] }
        hidden.insert(s)
    }
    /// Takes a new order for the visible tabs. Hidden ones keep their places.
    func arrange(_ v: [Scope]) { var next = v.makeIterator(); order = order.map { hidden.contains($0) ? $0 : next.next() ?? $0 } }
    func resetTabs() { order = Scope.allCases; hidden = [] }
    func cycle(_ d: Int) { let a = visible; scope = a[((a.firstIndex(of: scope) ?? 0) + d + a.count) % a.count] }

    private let q = DispatchQueue(label: "backtrace.engine", qos: .userInitiated)
    private nonisolated(unsafe) var engine: (DB, Search, Ingest)?
    private var turn = 0
    private nonisolated let latest = Turn()
    private var ready = false
    func start() {
        ask()
        DispatchQueue.global(qos: .userInitiated).async { Ingest.preflight(); DispatchQueue.main.async { self.ready = true; self.refresh(); self.readNames() } }
    }
    /// File names have their own queue, so finding one never waits for a conversation search or an update.
    private let dq = DispatchQueue(label: "backtrace.disk", qos: .userInitiated)
    private nonisolated let disk = Disk()
    private nonisolated let onDisk = Reader(), onContents = Reader() // for dq and mq
    private let onMain = Reader()
    func readNames() {
        let disk = disk
        dq.async { [self] in
            disk.changed = { let n = disk.count; DispatchQueue.main.async { self.names = n; if self.scope == .files, !self.text.isEmpty { self.ask(keep: true) } } }
            disk.start(on: dq)
            DispatchQueue.global(qos: .utility).async { _ = Loose.sounds }
            let n = disk.count; DispatchQueue.main.async { self.names = n; if !self.text.isEmpty { self.ask(keep: true) } }
        }
    }
    private var found: (turn: Int, items: [Made], total: Int, strong: Bool, similar: [Made], folders: Int) = (0, [], 0, false, [], 0)
    private var inside: (turn: Int, items: [Made], text: String) = (0, [], "") // files that mention the words
    private let mq = DispatchQueue(label: "backtrace.contents", qos: .userInitiated)
    private var rest: (turn: Int, groups: [Section], typed: Bool) = (0, [], false)
    /// Shows a likely file straight away, and the slower conversation search when it is done.
    private func show(_ my: Int, held: String?) {
        guard my == turn else { return }
        let both = found.turn == my && rest.turn == my
        if scope == .files { if found.turn != my { return } }
        else if !both && !(found.turn == my && found.strong) { return }
        let keep = held ?? (sel > 0 && shownFor == my ? current?.id : nil)
        let f = found.items
        var g = scope != .files && (rest.turn == my || rest.typed) ? rest.groups : [] // the last results stay until new ones arrive, but the first view does not
        if scope == .files {
            var seen = Set(f.map { $0.path })
            let similar = found.similar.filter { seen.insert($0.path).inserted }, mention = inside.turn == my ? inside.items.filter { seen.insert($0.path).inserted } : []
            if f.isEmpty, similar.isEmpty, mention.isEmpty, inside.turn != my { return } // don't say there is nothing before every place has been searched
            // Folders get their own place, or a few of them would be lost among many files
            let files = f.filter { !$0.isFolder }, dirs = f.filter { $0.isFolder }, few = files.isEmpty ? dirs : Array(dirs.prefix(5)), n = found.total - found.folders
            if !few.isEmpty { g.append(Section(.folders, few.map { .found($0) }, title: found.folders > few.count ? L("Folders · \(found.folders.formatted()) matches", "文件夹 · 共 \(found.folders.formatted()) 个") + (files.isEmpty ? "" : L(", end with / for all", "，末尾加 / 看全部")) : nil)) }
            if !files.isEmpty { g.append(Section(.files, files.map { .found($0) }, title: n > files.count ? L("Files · \(n.formatted()) matches", "文件 · 共 \(n.formatted()) 个") : nil)) }
            if !similar.isEmpty { g.append(Section(.similar, similar.map { .found($0) })) }
            if !mention.isEmpty { g.append(Section(.mentioned, mention.map { .found($0) })) }
        }
        if scope == .all, !f.isEmpty || !found.similar.isEmpty {
            // Files found by name and files found by what is in them are one list, with one row per file
            let at = g.firstIndex { $0.kind == .files }, known = at.map { g[$0].items } ?? [], names = Set(f.map { Item.found($0).id }), byID = Dictionary(known.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let close = found.similar.map { Item.found($0) }.filter { byID[$0.id] == nil && !names.contains($0.id) }
            let named = f.map { byID[Item.found($0).id] ?? .found($0) }
            let list = found.strong ? named + known.filter { !names.contains($0.id) } : known + f.map { .found($0) }.filter { byID[$0.id] == nil }
            let group = Section(.files, list + close, title: found.total > f.count ? key(.files).map { L("Files · \($0) for more", "文件 · \($0) 看更多") } : nil)
            if let at { g[at] = group } else { g.append(group) }
        }
        // A long list of conversations would push the files out of sight
        if scope == .all, !text.isEmpty, let i = g.firstIndex(where: { $0.kind == .talks }), i < g.count - 1, g[i].items.count > 3, let k = key(.talks) {
            g[i] = Section(.talks, Array(g[i].items.prefix(3)), title: L("Conversations · \(k) for all", "对话 · \(k) 看全部"))
        }
        groups = g; shownFor = my
        sel = keep.flatMap { h in items.firstIndex { $0.id == h } } ?? min(stay ?? (scope == .files ? f.first.flatMap { b in items.firstIndex { $0.id == Item.found(b).id } } : nil) ?? 0, max(items.count - 1, 0)); stay = nil
    }
    private var shownFor = 0
    /// Puts the folder in the search field, ready for the rest of the name.
    func searchInside(_ f: Made) {
        scope = .files; text = f.name + "/"
        DispatchQueue.main.async { if let e = NSApp.keyWindow?.firstResponder as? NSTextView { e.setSelectedRange(NSRange(location: (e.string as NSString).length, length: 0)) } }
    }

    private nonisolated func work(_ f: @escaping (Search, Ingest) -> Void) {
        q.async { [self] in
            if engine == nil { let d = openStore(); let s = Search(d); s.tidy = true; engine = (d, s, Ingest(d)) }
            f(engine!.1, engine!.2)
        }
    }
    func refresh() {
        busy = !updated
        ask()
        guard ready else { return }
        update { n in
            self.busy = false; self.updated = true
            if n > 0 { self.ask(keep: true) }
            // Reading documents can take a while the first time
            self.reading.async { Ingest(openStore()).bodies() }
        }
    }
    private var updated = false // the index has been brought up to date at least once
    private let uq = DispatchQueue(label: "backtrace.update", qos: .userInitiated), reading = DispatchQueue(label: "backtrace.reading", qos: .utility)
    private nonisolated(unsafe) var updater: Ingest? // used on uq only
    /// Reads what the agents wrote since last time, on its own queue and connection so that a search never waits for it.
    private func update(_ then: @escaping @MainActor (Int) -> Void) {
        uq.async { [self] in
            if updater == nil { updater = Ingest(openStore()) }
            updater!.all(); let n = updater!.added
            DispatchQueue.main.async { then(n) }
        }
    }
    private var typed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    func ask(keep: Bool = false) {
        turn += 1; latest.v = turn
        let my = turn, raw = typed, held = keep ? current?.id : nil, scope = scope, kind = kind
        if (scope == .files || scope == .all) && !raw.isEmpty {
            let disk = disk, limit = scope == .files ? 200 : 5
            if scope == .files { chips = [] }
            dq.async { [self] in
                guard my == self.latest.v else { return } // more has been typed since
                var r = disk.find(raw, limit: limit)
                var close: [Made] = r.total < (limit > 5 ? 10 : 3) ? disk.similar(raw, limit: limit > 5 ? 20 : 5, except: Set(r.found.map { $0.path })) : []
                if let m = self.onDisk.search { r.found = r.found.map(m.origin); close = close.map(m.origin) }
                DispatchQueue.main.async { if my == self.turn { self.found = (my, r.found, r.total, r.strong, close, r.folders); self.show(my, held: held) } }
            }
            if scope == .files {
                // Some file on the Mac changes nearly all the time. That is no reason to look inside every document again.
                if keep, inside.text == raw { inside.turn = my; return }
                mq.async { [self] in
                    guard my == self.latest.v else { return }
                    var l = Contents.find(raw, limit: 20)
                    if let m = self.onContents.search { l = l.map(m.origin) }
                    DispatchQueue.main.async { if self.scope == .files, raw == self.typed { self.inside = (self.turn, l, raw); self.show(self.turn, held: held) } }
                }
                return
            }
        } else {
            found = (my, [], 0, false, [], 0)
            if scope == .files { groups = []; chips = []; sel = 0; return }
        }
        work { s, _ in
            guard my == self.latest.v else { return } // more has been typed since
            var g: [Section] = [], chips: [String] = []
            if scope == .running { g = Model.byAccount(s.running(), raw) }
            else if raw.isEmpty {
                if scope != .artifacts {
                    let live = scope == .all ? Array(s.running().filter { $0.live!.state != .open }.prefix(5)) : [], busy = Set(live.map { $0.id })
                    if !live.isEmpty { g.append(Section(.running, live.map { .talk($0) })) }
                    let w = s.waiting(limit: scope == .all ? 4 + busy.count : 12).filter { !busy.contains($0.id) }.prefix(scope == .all ? 4 : 12), n = scope == .all ? 4 : 20
                    if !w.isEmpty { g.append(Section(.waiting, w.map { .talk($0) })) }
                    let put = scope == .talks ? s.latest(limit: 30, dismissed: true) : []
                    let r = s.latest(limit: n + w.count + put.count + busy.count).filter { t in !busy.contains(t.id) && !(w + put).contains { $0.id == t.id } }.prefix(n)
                    var mix = r.map { (Item.talk($0), $0.updated) }
                    // Files get their own places, so opening many of them never pushes the conversations out
                    if scope == .all { mix += s.opened(limit: 3).map { (Item.opened($0), $0.opened) }; mix.sort { $0.1 > $1.1 } }
                    if !mix.isEmpty { g.append(Section(.recent, mix.map { $0.0 })) }
                    if !put.isEmpty { g.append(Section(.removed, put.map { .talk($0) })) }
                    if scope == .all { let f = s.recent(limit: 6); if !f.isEmpty { g.append(Section(.files, f.map { .made($0) })) } }
                } else {
                    for m in s.recent(kind: kind, limit: 80, opened: false) { // group by date
                        let h = bucket(m.when)
                        if g.last?.title == h { g[g.count - 1].items.append(.made(m)) } else { g.append(Section(.day, [.made(m)], title: h)) }
                    }
                }
            } else {
                let r = s.run(raw, limit: scope == .all ? 8 : 20, artifacts: scope == .artifacts ? 40 : scope == .all ? 6 : 0, kind: scope == .artifacts ? kind : .all, madeOnly: scope == .artifacts)
                chips = [r.q.timeLabel, r.q.typeLabel].filter { !$0.isEmpty }
                // The order never changes: what is running, then conversations, then files. Naming a file type asks for a file, so then files come before conversations.
                var talks = scope == .artifacts ? [] : r.talks
                if scope == .all {
                    let words = raw.lowercased().split(separator: " "), hits = Dictionary(talks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                    let live = s.running().filter { $0.live!.state != .open && (hits[$0.id] != nil || Model.mentions($0, words)) }
                    // Keep the words that matched, if the search found them
                    if !live.isEmpty { g.append(Section(.running, live.map { l in var t = hits[l.id] ?? l; t.live = l.live; return .talk(t) })) }
                    let ids = Set(live.map { $0.id }); talks.removeAll { ids.contains($0.id) }
                }
                if !talks.isEmpty { g.append(Section(.talks, talks.map { .talk($0) })) }
                if !r.made.isEmpty { g.insert(Section(.files, r.made.map { .made($0) }), at: r.q.exts.isEmpty || talks.isEmpty ? g.count : g.count - 1) }
            }
            DispatchQueue.main.async {
                guard my == self.turn else { return }
                self.rest = (my, g, !raw.isEmpty && scope == .all); self.chips = chips
                self.show(my, held: held)
            }
        }
    }
    private nonisolated static func mentions(_ t: Talk, _ words: [Substring]) -> Bool {
        let all = (t.title + " " + t.cwd + " " + t.account + " " + label(t.agent) + " " + t.quote).lowercased()
        return words.allSatisfy { all.contains($0) }
    }
    /// One group per Claude account, including OpenCode when it runs through that account, then the other agents.
    private nonisolated static func byAccount(_ live: [Talk], _ filter: String) -> [Section] {
        let words = filter.lowercased().split(separator: " ")
        let shown = live.filter { mentions($0, words) }
        let key = { (t: Talk) in t.account.isEmpty ? label(t.agent) : t.account }
        var names = Accounts.all.count > 1 ? Accounts.all.map { $0.name } : []
        for t in shown where !names.contains(key(t)) { names.append(key(t)) }
        if shown.isEmpty { return [] }
        return names.compactMap { n in
            let l = shown.filter { key($0) == n }
            return l.isEmpty && !words.isEmpty ? nil : Section(.account, l.map { .talk($0) }, title: l.isEmpty ? n + L(" · nothing open", " · 没有打开的对话") : n)
        }
    }
    private var last = (state: "", text: "")
    /// While the window is open: notices when an agent starts or stops, and keeps the minutes right.
    func poll() {
        guard scope == .running || scope == .all else { return }
        let idleToo = scope == .running
        work { s, _ in
            let now = s.running().filter { idleToo || $0.live!.state != .open }
            let state = now.map { "\($0.sid)\($0.live!.state)" }.sorted().joined(), text = now.map { $0.live!.text }.joined()
            DispatchQueue.main.async {
                if (state, text) == self.last { return }
                let changed = state != self.last.state
                self.last = (state, text)
                // Read what the agent just said before showing the conversation under its new heading
                if changed, self.ready { self.update { _ in self.ask(keep: true) } } else { self.ask(keep: true) }
            }
        }
    }
    @Published var previewed: String? // the row that `lines` and `outputs` belong to
    private func preview() {
        if previewed != current?.id { previewed = nil; lines = []; outputs = [] }
        guard let c = current else { return }
        let id = c.id
        work { s, _ in
            var l: [Line] = [], o: [String] = []
            switch c {
            case .talk(let t): l = s.around(t); o = s.files(t.id, limit: 4)
            case .made(let m), .opened(let m): if let a = s.ask(m) { l = [a] }
            case .found(let m): if m.sess != 0, let a = s.ask(m) { l = [a] }
            }
            DispatchQueue.main.async { if self.current?.id == id { self.lines = l; self.outputs = o; self.previewed = id } }
        }
    }
    func move(_ d: Int) { let n = items.count; if n > 0 { sel = min(max(sel + d, 0), n - 1) } }

    func open() {
        switch current {
        case .made(let m), .opened(let m), .found(let m): openFile(m.path)
        case .talk(let t): resume(t)
        case nil: break
        }
    }
    func openInTerminal() { if case .talk(let t) = current { resume(t, terminal: true) } else { open() } }
    func openFile(_ p: String) {
        guard let u = p.hasPrefix("http") ? URL(string: p) : URL(fileURLWithPath: p), !u.isFileURL || FileManager.default.fileExists(atPath: p) else { flash(L("This file is no longer there", "这个文件已经不在原来的位置了"), 4); return }
        launch(u); hide()
        let now = Date().timeIntervalSince1970
        work { _, i in i.opened(p, now) }
    }
    /// Goes back to the conversation in the app it belongs to, or in the terminal if there is no such app.
    func resume(_ t: Talk, terminal: Bool = false) {
        if !terminal, let u = appLink(t) { launch(u); hide(); return }
        guard let c = resumeCommand(t) else { return }
        let p = Paths.support + "/resume.command"
        try? "#!/bin/zsh -l\nclear\n\(c)\n".write(toFile: p, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: p)
        launch(URL(fileURLWithPath: p)); hide()
    }
    func source() {
        guard let m = file, m.sess != 0 else { return }
        work { s, _ in if let t = s.talk(m.sess) { DispatchQueue.main.async { self.resume(t) } } }
    }
    func reveal() {
        if let m = file, !m.isWeb { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: m.path)]); hide() }
    }
    func copy() {
        guard let c = current else { return }
        work { s, _ in
            var out = "", say = ""
            switch c {
            case .talk(let t): out = s.handoff(t); say = L("Handoff copied", "已复制交接摘要")
            case .made(let m), .opened(let m), .found(let m): out = m.path; say = m.isWeb ? L("Link copied", "已复制链接") : L("Path copied", "已复制路径")
            }
            DispatchQueue.main.async {
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(out, forType: .string)
                self.flash(say)
            }
        }
    }
    /// What dragging this row out of the window carries.
    func dropped(_ it: Item, _ other: Bool) -> Dropped {
        switch it {
        case .made(let f), .opened(let f), .found(let f): return Dropped.from(f, other)
        case .talk(let t):
            return .text(onMain.search?.handoff(t) ?? t.title)
        }
    }
    /// Whether ⌘⌫ can take the selected row out of the list. Something running, or found by a search, stays.
    var canRemove: Bool {
        guard text.isEmpty, scope != .files else { return false }
        switch current { case .talk(let t): return !t.dismissed && t.live == nil; case .made, .opened: return true; default: return false }
    }
    /// Only leaves the list. The file or conversation itself is never touched.
    func dismiss() {
        guard canRemove, let c = current else { return }
        undoable.append(c); stay = sel
        work { s, _ in switch c { case .talk(let t): s.dismiss(t); case .made(let m), .opened(let m), .found(let m): s.remove(m) } }
        flash(L("Removed from this list, not deleted. ⌘Z to undo", "已从列表移除，文件没有删除。按 ⌘Z 撤销"), 5); ask()
    }
    func putBackFiles() { undoable = []; work { s, _ in s.putBackFiles() }; flash(L("Removed files are listed again", "移除的文件已重新列出")); ask() }
    private var stay: Int? // the next row takes the place of a removed one, so several can be removed in a row
    private var undoable: [Item] = []
    private var quietUntil = Date.distantPast
    /// ⌘⌫ clears the search field, and dismisses when the field is already empty. Holding it down, or pressing once more
    /// right after clearing, does nothing: that is how conversations used to be dismissed by accident.
    /// Returns false when the search field should handle the key.
    func deleteKey(held: Bool) -> Bool {
        guard text.isEmpty else { return false }
        if held || Date() < quietUntil { quietUntil = Date().addingTimeInterval(1) } else { dismiss() }
        return true
    }
    /// One key for both directions, so putting something back is as easy as putting it aside.
    func toggleDismiss() {
        if isDismissed, let c = current { putBack(c) } else { dismiss() }
    }
    /// False when there is nothing to undo, so ⌘Z can go to the search field instead.
    func undoDismiss() -> Bool {
        guard text.isEmpty, let c = undoable.popLast() else { return false }
        putBack(c); return true
    }
    private func putBack(_ c: Item) {
        undoable.removeAll { $0.id == c.id }
        work { s, _ in switch c { case .talk(let t): s.restore(t); case .made(let m), .opened(let m), .found(let m): s.putBack(m) } }
        flash(L("Back in the list", "已放回列表")); ask()
    }
    func flash(_ s: String, _ seconds: Double = 2) {
        toast = s
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { if self.toast == s { self.toast = "" } }
    }
}

// MARK: Search field. AppKit, so Return and arrow keys still work inside an input method.
struct Field: NSViewRepresentable {
    @ObservedObject var m: Model
    func makeCoordinator() -> C { C(m) }
    func makeNSView(context: Context) -> NSTextField {
        let f = NSTextField()
        f.isBordered = false; f.drawsBackground = false; f.focusRingType = .none
        f.font = .systemFont(ofSize: 24, weight: .regular)
        f.delegate = context.coordinator
        return f
    }
    func updateNSView(_ f: NSTextField, context: Context) {
        f.placeholderString = L("Search conversations and files", "搜索对话和文件"); f.setAccessibilityLabel(L("Search your work with AI agents", "搜索你和 AI 做过的事"))
        // Results arrive while pinyin is still being typed; writing to the field then would throw it away
        if f.stringValue != m.text, (f.currentEditor() as? NSTextView)?.hasMarkedText() != true { f.stringValue = m.text }
    }
    final class C: NSObject, NSTextFieldDelegate {
        let m: Model
        init(_ m: Model) { self.m = m }
        func controlTextDidChange(_ n: Notification) {
            guard let f = n.object as? NSTextField else { return }
            if (f.currentEditor() as? NSTextView)?.hasMarkedText() == true { return }
            m.text = f.stringValue
        }
        func control(_ c: NSControl, textView: NSTextView, doCommandBy s: Selector) -> Bool {
            switch s {
            case #selector(NSResponder.moveDown(_:)): m.move(1)
            case #selector(NSResponder.moveUp(_:)): m.move(-1)
            case #selector(NSResponder.insertNewline(_:)): m.open()
            case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)): m.openInTerminal() // ⌥↩
            case #selector(NSResponder.insertTab(_:)): m.cycle(1)
            case #selector(NSResponder.insertBacktab(_:)): m.cycle(-1)
            case #selector(NSResponder.cancelOperation(_:)): if m.text.isEmpty { m.hide() } else { m.text = "" }
            default: return false
            }
            return true
        }
    }
}

struct Root: View {
    @ObservedObject var m: Model
    var flat = false
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").font(.system(size: 20, weight: .medium)).foregroundStyle(.secondary)
                Field(m: m).frame(height: 30)
                ForEach(m.chips, id: \.self) { Text($0).font(.callout).foregroundStyle(.secondary).padding(.horizontal, 9).padding(.vertical, 3).background(.quaternary, in: Capsule()) }
            }
            .padding(.horizontal, 20).frame(height: 60)
            HStack(spacing: 12) {
                Tabs(m: m).frame(width: Tabs.size(m.visible.count).width, height: 24)
                Spacer()
                if m.scope == .artifacts {
                    Picker(L("Type", "类型"), selection: $m.kind) { ForEach(Kind.allCases) { Label($0.title, systemImage: $0.symbol).tag($0) } }
                        .pickerStyle(.menu).labelsHidden().fixedSize()
                }
            }.padding(.horizontal, 16).padding(.bottom, 12)
            Divider()
            if let why = m.recording { recorder(why) } else if m.items.isEmpty { empty } else {
                HStack(spacing: 0) {
                    list.frame(width: 360)
                    Divider()
                    Preview(m: m).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            Divider()
            bar
        }
        .frame(width: 900, height: 580)
        .modifier(Shell(flat: flat))
    }
    func recorder(_ why: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "keyboard").font(.system(size: 40)).foregroundStyle(.secondary)
            Text(L("Press the new shortcut", "请按下新的快捷键")).font(.title2.weight(.semibold))
            Text(why.isEmpty ? L("For example ⌥Space or ⌃⌥F. It will open Backtrace from any app.", "比如 ⌥Space 或 ⌃⌥F。在任何软件里按它都能打开 Backtrace。") : why).foregroundStyle(why.isEmpty ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
            Key(L("Cancel", "取消"), "esc", m.stopRecording)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    @ViewBuilder var empty: some View {
        Group {
            if m.busy { VStack(spacing: 12) { ProgressView(); Text(L("Building the index…", "正在建立索引…")).foregroundStyle(.secondary) } }
            else if m.scope == .files, m.names == 0 { VStack(spacing: 12) { ProgressView(); Text(L("Reading file names…", "正在读取文件名…")).foregroundStyle(.secondary) } }
            else if m.scope == .files, m.text.isEmpty { ContentUnavailableView(L("Type part of a name", "输入名字的一部分"), systemImage: "folder", description: Text(L("\(m.names.formatted()) files and folders on this Mac.", "这台 Mac 上有 \(m.names.formatted()) 个文件和文件夹。"))) }
            else if m.text.isEmpty { ContentUnavailableView(m.scope == .artifacts ? L("No files of this type", "没有这类文件") : m.scope == .running ? L("Nothing is running", "没有正在运行的对话") : L("Nothing here yet", "这里还没有内容"), systemImage: m.scope == .running ? "moon.zzz" : "tray") }
            else { ContentUnavailableView(L("No results for “\(m.text)”", "没有找到“\(m.text)”"), systemImage: "magnifyingglass", description: Text(L("Try another detail you remember, such as a name, a day or a file type.", "换一个你记得的细节试试，比如名字、日期或文件类型。"))) }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    var list: some View {
        ScrollViewReader { p in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(m.groups.enumerated()), id: \.offset) { gi, g in
                        Text(g.title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.top, gi == 0 ? 12 : 16).padding(.bottom, 4)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(g.items) { ListRow(m: m, it: $0).id($0.id) }
                    }
                }.padding(.horizontal, 10).padding(.bottom, 12)
            }
            .onChange(of: m.sel) { if let c = m.current { p.scrollTo(c.id) } }
        }
    }
    var bar: some View {
        HStack(spacing: 4) {
            if m.toast.isEmpty {
                Button(action: m.settings) { Image(systemName: "gearshape").font(.system(size: 14, weight: .medium)).foregroundStyle(.secondary).frame(width: 28, height: 28).contentShape(Rectangle()) }
                    .buttonStyle(.plain).help(L("Settings (⌘,)", "设置（⌘,）")).accessibilityLabel(L("Settings", "设置"))
            }
            else { Label(m.toast, systemImage: "checkmark.circle.fill").font(.callout).foregroundStyle(.secondary) }
            Spacer()
            switch m.current {
            case .talk(let t):
                if m.canRemove { Key(L("Remove", "移除"), "⌘⌫", m.dismiss) } else if m.isDismissed { Key(L("Restore", "恢复"), "⌘D", m.toggleDismiss) }
                Key(L("Copy Handoff", "复制交接摘要"), "⌘C", m.copy); Key(appLink(t) == nil ? L("Resume in Terminal", "在终端继续") : L("Open in \(label(t.agent))", "在 \(label(t.agent)) 中打开"), "↩", m.open)
            case .made, .opened, .found:
                let f = m.file!
                if m.canRemove { Key(L("Remove", "移除"), "⌘⌫", m.dismiss) }
                if f.sess != 0 { Key(L("Source", "来源对话"), "⌘↩", m.source) }
                if !f.isWeb { Key(L("Show in Finder", "在访达中显示"), "⌘R", m.reveal) }
                Key(f.isWeb ? L("Copy Link", "复制链接") : L("Copy Path", "复制路径"), "⌘C", m.copy); Key(L("Open", "打开"), "↩", m.open)
            case nil: EmptyView()
            }
        }.padding(.leading, m.toast.isEmpty ? 14 : 20).padding(.trailing, 10).frame(height: 40)
    }
}

/// The command line tools lack the @State macro plugin, so this small box stands in for it.
final class Box<T>: ObservableObject { @Published var v: T; init(_ v: T) { self.v = v } }

struct Key: View {
    let t: String, k: String, f: () -> Void
    @StateObject private var over = Box(false)
    init(_ t: String, _ k: String, _ f: @escaping () -> Void) { self.t = t; self.k = k; self.f = f }
    var body: some View {
        Button(action: f) {
            HStack(spacing: 6) {
                Text(t)
                Text(k).font(.caption.weight(.medium)).foregroundStyle(.secondary).padding(.horizontal, 5).padding(.vertical, 2).background(.quaternary, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            }.font(.callout).padding(.horizontal, 8).padding(.vertical, 5)
                .background(over.v ? AnyShapeStyle(.quinary) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { over.v = $0 }
    }
}

struct Shell: ViewModifier {
    let flat: Bool
    func body(content: Content) -> some View {
        let r = RoundedRectangle(cornerRadius: 26, style: .continuous)
        if flat { content.background(Color(nsColor: .windowBackgroundColor)).clipShape(r) }
        else if #available(macOS 26, *) { content.clipShape(r).glassEffect(.regular.tint(Color(nsColor: .windowBackgroundColor).opacity(0.6)), in: r) }
        else { content.background(.regularMaterial).clipShape(r) }
    }
}

/// Knows its item, never its position: results arrive in steps, and a remembered position would soon belong to another row.
struct ListRow: View {
    @ObservedObject var m: Model
    let it: Item
    private func pick() { if let n = m.items.firstIndex(where: { $0.id == it.id }) { m.sel = n } }
    var body: some View {
        Row(it: it, on: m.current?.id == it.id, badge: m.scope != .running && m.scope != .files)
            .opacity(m.lifted == it.id ? 0.35 : 1).animation(.easeOut(duration: 0.15), value: m.lifted)
            .accessibilityAction { pick(); m.open() }
            .overlay { RowMouse(m: m, it: it) }
    }
}
struct Row: View {
    let it: Item, on: Bool, badge: Bool // off in Running, which already groups by account, and in Files, which always says where a file is
    var body: some View {
        HStack(spacing: 11) {
            icon.frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 2) {
                switch it {
                case .made(let m), .opened(let m):
                    Text(m.name).font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    line("\(m.whenText) · \(m.talk.isEmpty ? L("Local file", "本地文件") : m.talk)")
                case .found(let m):
                    Text(m.name).font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    if m.talk.isEmpty || !badge { line(place(m.path)).truncationMode(.middle) } else { line("\(m.whenText) · \(m.talk)") }
                case .talk(let t):
                    HStack(spacing: 6) {
                        Text(t.title).font(.body.weight(.medium)).lineLimit(1); Spacer(minLength: 0)
                        if let l = t.live { Status(live: l, on: on).layoutPriority(1) } else { line(ago(t.updated)).layoutPriority(1) }
                    }
                    HStack(spacing: 6) {
                        if badge, !t.account.isEmpty { Badge(text: t.account, on: on) }
                        line(t.quote.isEmpty ? tilde(t.cwd) : t.quote)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .foregroundStyle(on ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .background(on ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine).accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }
    func line(_ s: String) -> some View { Text(s).font(.subheadline).foregroundStyle(on ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary)).lineLimit(1) }
    @ViewBuilder var icon: some View {
        switch it {
        case .made(let m), .opened(let m), .found(let m):
            if m.isWeb { Tile(symbol: "globe", color: .blue) } else { Image(nsImage: NSWorkspace.shared.icon(forFile: m.path)).resizable() }
        case .talk(let t): AgentIcon(agent: t.agent)
        }
    }
}

struct FolderIcon: View {
    let path: String
    var body: some View { Image(nsImage: NSWorkspace.shared.icon(forFile: path)).resizable().frame(width: 64, height: 64) }
}
@MainActor final class FolderState: ObservableObject { @Published var got: (path: String, top: [Made], count: Int) = ("", [], 0) }
/// What is in a folder, newest first. Click one to open it.
struct FolderList: View {
    let f: Made, m: Model
    @StateObject private var state = FolderState()
    var body: some View {
        let got = state.got
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(got.path != f.path ? L("Reading…", "正在读取…") : got.count == 1 ? L("1 item", "1 项") : L("\(got.count.formatted()) items", "\(got.count.formatted()) 项")).font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Button(L("Search Inside", "在里面搜索")) { m.searchInside(f) }.controlSize(.small)
            }
            if got.path == f.path {
                ForEach(got.top, id: \.path) { i in
                    Button { m.openFile(i.path) } label: {
                        HStack(spacing: 7) { Image(nsImage: NSWorkspace.shared.icon(forFile: i.path)).resizable().frame(width: 16, height: 16); Text(i.name).lineLimit(1).truncationMode(.middle); Spacer(); Text(stamp(i.ts)).foregroundStyle(.secondary) }.font(.callout).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                if got.count > got.top.count { Text(L("and \((got.count - got.top.count).formatted()) more", "还有 \((got.count - got.top.count).formatted()) 项")).font(.callout).foregroundStyle(.secondary) }
            }
        }.task(id: f.path) { let p = f.path; let r = await Task.detached { FolderList.read(p) }.value; if !Task.isCancelled { state.got = (p, r.0, r.1) } }
    }
    nonisolated static func read(_ p: String) -> ([Made], Int) {
        let l = ((try? FileManager.default.contentsOfDirectory(atPath: p)) ?? []).filter { !$0.hasPrefix(".") }.map { Made(path: p + "/" + $0, name: $0, ts: modified(p + "/" + $0)) }
        return (Array(l.sorted { $0.ts > $1.ts }.prefix(12)), l.count)
    }
}

struct Status: View {
    let live: Live, on: Bool
    var color: Color { switch live.state { case .working: .green; case .needsYou: .orange; case .open: .gray } }
    var body: some View {
        HStack(spacing: 5) { Circle().fill(color).frame(width: 7, height: 7); Text(live.text).font(.subheadline).monospacedDigit().foregroundStyle(on ? AnyShapeStyle(.white.opacity(0.9)) : AnyShapeStyle(.secondary)).lineLimit(1) }
            .accessibilityElement(children: .combine)
    }
}
/// Which Claude account a conversation ran on. Shown only when there is more than one.
struct Badge: View {
    let text: String, on: Bool
    var body: some View {
        Text(text).font(.caption.weight(.medium)).lineLimit(1).truncationMode(.tail).frame(maxWidth: 110).fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .foregroundStyle(on ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
            .background(on ? AnyShapeStyle(.white.opacity(0.22)) : AnyShapeStyle(.quaternary), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .accessibilityLabel(L("Account: ", "账号：") + text)
    }
}

struct Tile: View {
    let symbol: String, color: Color
    var body: some View {
        Image(systemName: symbol).font(.system(size: 14, weight: .semibold)).foregroundStyle(.white).frame(width: 27, height: 27)
            .background(color.gradient, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

/// Uses each agent's own app icon when that app is installed.
struct AgentIcon: View {
    let agent: String
    static let icons: [String: NSImage] = {
        var r: [String: NSImage] = [:]
        for (a, p) in ["claude": "Claude", "codex": "ChatGPT", "opencode": "OpenCode", "hermes": "Hermes"] {
            let f = "/Applications/\(p).app"
            if FileManager.default.fileExists(atPath: f) { r[a] = NSWorkspace.shared.icon(forFile: f) }
        }
        return r
    }()
    var body: some View {
        Group {
            if let i = AgentIcon.icons[agent] { Image(nsImage: i).resizable() } else { Tile(symbol: "bubble.left.fill", color: .gray) }
        }.accessibilityLabel(label(agent)).help(label(agent))
    }
}

func modified(_ path: String) -> Double { var s = stat(); return lstat(path, &s) == 0 ? Double(s.st_mtimespec.tv_sec) : 0 }

/// Quick Look thumbnail.
struct Thumb: View {
    let path: String
    @StateObject private var img = Box<NSImage?>(nil)
    var body: some View {
        Group {
            if let i = img.v { Image(nsImage: i).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous)).shadow(color: .black.opacity(0.16), radius: 8, y: 3) }
            else { Image(nsImage: NSWorkspace.shared.icon(forFile: path)).resizable().scaledToFit().frame(height: 96) }
        }
        .frame(maxWidth: .infinity).frame(height: 190).accessibilityHidden(true)
        .task(id: path) {
            img.v = nil
            // Leave files that are still in iCloud alone; a thumbnail is not worth a download
            let u = URL(fileURLWithPath: path)
            if let v = try? u.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]), let s = v.ubiquitousItemDownloadingStatus, s == .notDownloaded { return }
            let q = QLThumbnailGenerator.Request(fileAt: u, size: CGSize(width: 460, height: 190), scale: 2, representationTypes: .thumbnail)
            if let r = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: q), !Task.isCancelled { img.v = r.nsImage }
        }
    }
}

struct Preview: View {
    @ObservedObject var m: Model
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                switch m.current {
                case .made, .opened, .found: file(m.file!)
                case .talk(let t): talk(t)
                case nil: EmptyView()
                }
            }.padding(22).frame(maxWidth: .infinity, alignment: .topLeading)
        }.id(m.current?.id)
        .environment(\.openURL, OpenURLAction { u in
            if u.scheme == "https" || u.scheme == "http" { return .systemAction }
            if let p = Files.locate(u.path) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)]); m.hide() }
            return .handled
        })
    }
    @ViewBuilder func file(_ f: Made) -> some View {
        if f.isFolder { FolderIcon(path: f.path) } else if !f.isWeb { Thumb(path: f.path) }
        VStack(alignment: .leading, spacing: 4) {
            Text(f.name).font(.title2.weight(.semibold)).textSelection(.enabled)
            Text(f.isWeb ? f.path : tilde(f.path)).font(.subheadline).foregroundStyle(.secondary).textSelection(.enabled)
        }
        if f.isFolder { card { FolderList(f: f, m: m) } }
        if !f.quote.isEmpty {
            card { Label(L("In this file", "文件里的内容"), systemImage: "text.magnifyingglass").font(.callout.weight(.semibold)).foregroundStyle(.secondary); Text(f.quote).lineSpacing(3).textSelection(.enabled) }
        }
        if let l = m.lines.first {
            card {
                HStack(spacing: 7) { AgentIcon(agent: f.agent).frame(width: 18, height: 18); Text(f.talk.isEmpty ? label(f.agent) : f.talk).fontWeight(.medium).lineLimit(1); Spacer(); Text(stamp(l.ts)).foregroundStyle(.secondary) }.font(.callout)
                Text(rich(l.text, 900)).lineSpacing(3).textSelection(.enabled)
            }
        } else if case .found = m.current { Text((f.isDir ? f.name.hasSuffix(".app") ? L("App", "应用") : L("Folder", "文件夹") : L("File", "文件")) + L(" · changed ", " · 修改于 ") + stamp(modified(f.path))).font(.callout).foregroundStyle(.secondary) }
        else if m.previewed != nil { Text(L("No conversation found for this file.", "没有找到和这个文件有关的对话。")).font(.callout).foregroundStyle(.secondary) }
    }
    @ViewBuilder func talk(_ t: Talk) -> some View {
        HStack(spacing: 12) {
            AgentIcon(agent: t.agent).frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(t.title).font(.title2.weight(.semibold)).lineLimit(2).textSelection(.enabled)
                Text(([label(t.agent), t.account, tilde(t.cwd)].filter { !$0.isEmpty }).joined(separator: " · ")).font(.subheadline).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
        }
        if let l = t.live { Status(live: l, on: false) }
        if m.isWaiting {
            card { Label(L("Waiting for you", "等你回复"), systemImage: "bubble.left.and.exclamationmark.bubble.right.fill").font(.callout.weight(.semibold)).foregroundStyle(.orange); Text(rich(t.need, 500)).lineSpacing(3).textSelection(.enabled) }
        }
        ForEach(Array(m.lines.enumerated()), id: \.offset) { _, l in
            VStack(alignment: .leading, spacing: 4) {
                HStack { Text(l.role == "user" ? L("You", "你") : label(t.agent)).fontWeight(.semibold); Text(stamp(l.ts)).foregroundStyle(.secondary) }.font(.subheadline).foregroundStyle(l.hit ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                Text(rich(l.text, l.hit ? 1400 : 260)).lineSpacing(3).textSelection(.enabled).foregroundStyle(l.hit ? .primary : .secondary)
            }
        }
        if !m.outputs.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(L("Files", "文件")).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(m.outputs, id: \.self) { p in
                    let web = p.hasPrefix("http")
                    Button { m.openFile(p) } label: {
                        HStack(spacing: 8) {
                            if web { Image(systemName: "globe").frame(width: 18) } else { Image(nsImage: NSWorkspace.shared.icon(forFile: p)).resizable().frame(width: 18, height: 18) }
                            Text(web ? p : (p as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
        }
    }
    func card<V: View>(@ViewBuilder _ c: () -> V) -> some View {
        VStack(alignment: .leading, spacing: 8) { c() }.padding(14).frame(maxWidth: .infinity, alignment: .leading).background(.quinary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
    func rich(_ s: String, _ n: Int) -> AttributedString {
        let cut = (s.count > n ? String(s.prefix(n)) + "…" : s)
            .replacingOccurrences(of: #"(?m)^#{1,6} +(.+?)\**$"#, with: "**$1**", options: .regularExpression)
            .replacingOccurrences(of: #"(?m)^\*{4,}"#, with: "**", options: .regularExpression)
        return (try? AttributedString(markdown: cut, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(cut)
    }
}

// MARK: Window, hotkey, settings
final class Panel: NSPanel {
    override var canBecomeKey: Bool { true }
}


@MainActor final class App: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    let m = Model()
    let menu = NSMenu()
    var panel: Panel!, ref: EventHotKeyRef?, hotOK = true, showNow = false, menuOpened = false
    static var shared: App!

    func applicationDidFinishLaunching(_ n: Notification) {
        App.shared = self
        panel = Panel(contentRect: NSRect(x: 0, y: 0, width: 900, height: 580), styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView], backing: .buffered, defer: false)
        panel.level = .floating; panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = true; panel.hidesOnDeactivate = false; panel.delegate = self
        panel.contentView = NSHostingView(rootView: Root(m: m))
        m.hide = { [weak self] in self?.panel.orderOut(nil) }

        m.settings = { [weak self] in self?.settings() }
        menu.delegate = self

        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in DispatchQueue.main.async { App.shared.toggle() }; return noErr }, 1, &spec, nil, nil)
        m.stopRecording = { [weak self] in self?.stopRecording() }
        bind()
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in MainActor.assumeIsolated { self.key(e) } ? nil : e }
        m.start()
        Timer.scheduledTimer(withTimeInterval: 90, repeats: true) { _ in Task { @MainActor in if !self.panel.isVisible { self.m.refresh() } } }
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in Task { @MainActor in if self.panel.isVisible { self.m.poll() } } }
        if showNow || !hotOK { show(); warn() } // without a working shortcut there would be no sign of the app
    }
    func applicationShouldHandleReopen(_ a: NSApplication, hasVisibleWindows: Bool) -> Bool { show(); return false }

    private var hot: Hot { let i = UserDefaults.standard.integer(forKey: "hot"); return Shortcut.load() ?? hots[hots.indices.contains(i) ? i : 0] }
    func bind() {
        unbind()
        hotOK = RegisterEventHotKey(UInt32(hot.code), UInt32(hot.mods), EventHotKeyID(signature: 0x4254524B, id: 1), GetApplicationEventTarget(), 0, &ref) == noErr
    }
    private func unbind() { if let ref { UnregisterEventHotKey(ref) }; ref = nil }
    /// Waits for the next key combination and makes it the shortcut. The old one is off meanwhile, so it can be pressed too.
    @objc func record() { unbind(); m.recording = "" }
    func stopRecording() { if m.recording != nil { m.recording = nil; bind() } }
    private func recorded(_ e: NSEvent) {
        let code = Int(e.keyCode), mods = Shortcut.mods(e.modifierFlags)
        if code == kVK_Escape && mods == 0 { stopRecording(); return }
        if let p = Shortcut.problem(code, mods, system: Shortcut.system()) { m.recording = p; return }
        let old = Shortcut.load(), new = Hot(name: Shortcut.name(code, mods), code: code, mods: mods)
        Shortcut.save(new); bind()
        if hotOK { m.recording = nil; m.flash(L("Shortcut is now \(new.name)", "快捷键已改为 \(new.name)"), 4) } else { Shortcut.save(old); unbind(); m.recording = L("Another app already uses \(new.name)", "\(new.name) 已被其他软件占用") }
    }
    func warn() { if !hotOK { m.flash(L("Shortcut is used by another app", "快捷键已被其他软件占用")) } }
    /// The app has no menu bar icon, so its options live in the search window.
    func settings() {
        guard panel.isVisible else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: panel.frame.minX + 14, y: panel.frame.minY + 4), in: nil)
    }
    func menuWillOpen(_ menu: NSMenu) { menuOpened = true }
    func toggle() { panel.isVisible ? panel.orderOut(nil) : show() }
    func show() {
        let s = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main!
        let v = s.visibleFrame
        panel.setFrameOrigin(NSPoint(x: v.midX - 450, y: v.midY - 280 + v.height * 0.06))
        panel.makeFirstResponder(nil) // ends anything left half typed
        m.reset(); m.refresh()
        panel.makeKeyAndOrderFront(nil)
        func find(_ v: NSView) -> NSTextField? { (v as? NSTextField).flatMap { $0.isEditable ? $0 : nil } ?? v.subviews.lazy.compactMap(find).first }
        DispatchQueue.main.async { if let f = find(self.panel.contentView!) { self.panel.makeFirstResponder(f) } }
    }
    func windowDidResignKey(_ n: Notification) { if Dragging.shared.on { return }; stopRecording(); panel.orderOut(nil) }

    func key(_ e: NSEvent) -> Bool {
        if m.recording != nil { if !e.isARepeat { recorded(e) }; return true }
        guard panel.isKeyWindow, e.modifierFlags.contains(.command) else { return false }
        let ed = panel.firstResponder as? NSTextView
        switch Int(e.keyCode) {
        case kVK_Return: m.source()
        case kVK_Delete: return ed?.hasMarkedText() == true ? false : m.deleteKey(held: e.isARepeat)
        case kVK_ANSI_D: if !e.isARepeat { m.toggleDismiss() }
        case kVK_ANSI_R: m.reveal()
        case kVK_ANSI_C: if let ed, ed.selectedRange().length > 0 { ed.copy(nil) } else { m.copy() }
        case kVK_ANSI_V: ed?.paste(nil)
        case kVK_ANSI_X: ed?.cut(nil)
        case kVK_ANSI_A: ed?.selectAll(nil)
        case kVK_ANSI_Z: if !m.undoDismiss() { ed?.undoManager?.undo() }
        case kVK_ANSI_1: m.pick(0)
        case kVK_ANSI_2: m.pick(1)
        case kVK_ANSI_3: m.pick(2)
        case kVK_ANSI_4: m.pick(3)
        case kVK_ANSI_5: m.pick(4)
        case kVK_ANSI_W: panel.orderOut(nil)
        case kVK_ANSI_Comma: settings()
        default: return false
        }
        return true
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ t: String, _ a: Selector?, on: Bool = false, tag: Int = 0) { let i = NSMenuItem(title: t, action: a, keyEquivalent: ""); i.target = self; i.state = on ? .on : .off; i.tag = tag; menu.addItem(i) }
        let own = Shortcut.load(), cur = own == nil ? UserDefaults.standard.integer(forKey: "hot") : -1
        for (i, h) in hots.enumerated() { add(L("Shortcut ", "快捷键 ") + h.name + (i == cur && !hotOK ? L(" (used by another app)", "（已被其他软件占用）") : ""), #selector(menuHot(_:)), on: i == cur, tag: i) }
        add(own.map { L("Shortcut ", "快捷键 ") + $0.name + (hotOK ? "" : L(" (used by another app)", "（已被其他软件占用）")) } ?? L("Record Shortcut…", "录制快捷键…"), #selector(record), on: own != nil)
        if own != nil { add(L("Record Another Shortcut…", "重新录制快捷键…"), #selector(record)) }
        menu.addItem(.separator())
        let start = NSMenuItem(title: L("Open Window On", "打开时显示"), action: nil, keyEquivalent: ""), tabs = NSMenu()
        for s in m.visible { let i = NSMenuItem(title: s.title, action: #selector(menuStart(_:)), keyEquivalent: ""); i.target = self; i.representedObject = s.rawValue; i.state = s == m.first ? .on : .off; tabs.addItem(i) }
        start.submenu = tabs; menu.addItem(start)
        let show = NSMenuItem(title: L("Tabs", "标签"), action: nil, keyEquivalent: ""); show.submenu = tabMenu(m); menu.addItem(show)
        let lang = NSMenuItem(title: Lang.now == "en" ? "Language" : "语言 (Language)", action: nil, keyEquivalent: ""), langs = NSMenu()
        for (c, t) in Lang.choices { langs.addItem(Act(c.isEmpty ? L("Same as System", "跟随系统") : t, on: c == Lang.chosen) { [m] in Lang.choose(c); m.objectWillChange.send(); m.ask(keep: true) }) }
        lang.submenu = langs; menu.addItem(lang)
        add(L("List Removed Files Again", "重新列出移除的文件"), #selector(menuFiles))
        add(L("Open at Login", "登录时打开"), #selector(menuLogin), on: SMAppService.mainApp.status == .enabled)
        add(L("Quit Backtrace", "退出 Backtrace"), #selector(menuQuit))
    }
    @objc func menuHot(_ i: NSMenuItem) { Shortcut.save(nil); UserDefaults.standard.set(i.tag, forKey: "hot"); bind(); warn() }
    @objc func menuStart(_ i: NSMenuItem) { if let s = (i.representedObject as? String).flatMap(Scope.init(rawValue:)) { TabOrder.start = s } }
    @objc func menuFiles() { m.putBackFiles() }
    @objc func menuQuit() { NSApp.terminate(nil) }
    @objc func menuLogin() {
        do { if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() } }
        catch { let a = NSAlert(); a.messageText = L("Couldn’t change the login item", "无法更改登录项"); a.informativeText = error.localizedDescription; a.runModal() }
    }
}

@MainActor func runApp(_ args: [String]) {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    if args.first == "--snapshot", args.count >= 3 { snapshot(args[1], Array(args[2...])); return }
    if args.first == "--tabtest" { tabtest(args.dropFirst().first); return }
    if args.first == "--selftest" { selftest(); return }
    let d = App(); d.showNow = args.first == "--show" || !UserDefaults.standard.bool(forKey: "opened")
    UserDefaults.standard.set(true, forKey: "opened")
    app.delegate = d
    withExtendedLifetime(d) { app.run() }
}

/// For checks: renders the interface to an image. --snapshot out.png light|dark [All|"AI Artifacts"|Conversations|Running|Files] [query]
@MainActor func snapshot(_ out: String, _ rest: [String]) {
    let m = Model(), w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 580), styleMask: [.borderless], backing: .buffered, defer: false)
    w.appearance = NSAppearance(named: rest[0] == "dark" ? .darkAqua : .aqua)
    let v = NSHostingView(rootView: Root(m: m, flat: true)); w.contentView = v
    var rest = rest
    if rest.count > 1, let s = Scope(rawValue: rest[1]) { m.scope = s; rest.remove(at: 1) }
    m.readNames(); m.text = rest.dropFirst().joined(separator: " "); m.ask()
    RunLoop.main.run(until: Date().addingTimeInterval(2.5))
    for g in m.groups { print("\(g.title): " + g.items.map { i in switch i { case .talk(let t): t.title + (t.live.map { " (\($0.text))" } ?? ""); case .found(let f): f.path; case .made(let f), .opened(let f): f.name + " (\(f.whenText))" } }.joined(separator: " | ")) }
    let r = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
    v.cacheDisplay(in: v.bounds, to: r)
    try? r.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
}

/// For tests: the real panel and real key events. Records what would open instead of opening it. Needs BACKTRACE_HOME.
@MainActor func selftest() {
    guard ProcessInfo.processInfo.environment["BACKTRACE_HOME"] != nil else { print("BACKTRACE_HOME is required"); return }
    var opened: [String] = []; launch = { opened.append($0.absoluteString.removingPercentEncoding ?? "") }
    let app = NSApplication.shared, d = App(), pb = NSPasteboard.general, old = pb.string(forType: .string)
    app.delegate = d; app.finishLaunching()
    func spin(_ t: Double) {
        let end = Date().addingTimeInterval(t)
        while Date() < end { if let e = app.nextEvent(matching: .any, until: Date().addingTimeInterval(0.02), inMode: .default, dequeue: true) { app.sendEvent(e) } }
    }
    func press(_ code: Int, _ ch: String, _ f: NSEvent.ModifierFlags = []) {
        if !d.panel.isKeyWindow { print("focus-lost before key \(code): another window has the keyboard") }
        app.postEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: f, timestamp: 0, windowNumber: d.panel.windowNumber, context: nil, characters: ch, charactersIgnoringModifiers: ch, isARepeat: false, keyCode: UInt16(code))!, atStart: false); spin(0.25)
    }
    func hot() {
        var e: EventRef?; CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), 0, 0, &e)
        SendEventToEventTarget(e, GetApplicationEventTarget()); spin(0.8)
    }
    func check(_ n: String, _ ok: Bool) { print((ok ? "ok " : "FAIL ") + n) }
    spin(1); if d.panel.isVisible { hot() }
    hot(); check("hotkey-shows", d.panel.isVisible)
    check("field-focused", d.panel.firstResponder is NSTextView)
    let w = d.m.items.count; check("waiting-listed", d.m.groups.first?.title.hasPrefix("Waiting for you") == true)
    d.m.text = "x"; d.m.text = ""; spin(0.3); press(kVK_Delete, "\u{7f}", .command); check("clear-key-does-not-dismiss", d.m.items.count == w)
    spin(1.2); press(kVK_Delete, "\u{7f}", .command); check("delete-dismisses", d.m.items.count < w || d.m.groups.first?.title.hasPrefix("Waiting for you") != true)
    press(kVK_ANSI_Z, "z", .command); check("undo-delete", d.m.groups.first?.title.hasPrefix("Waiting for you") == true && d.m.items.count == w)
    press(kVK_ANSI_D, "d", .command); check("dismiss", d.m.items.count < w || d.m.groups.first?.title.hasPrefix("Waiting for you") != true)
    press(kVK_ANSI_Z, "z", .command); check("undo-dismiss", d.m.groups.first?.title.hasPrefix("Waiting for you") == true && d.m.items.count == w)
    for _ in 0..<12 where d.m.isWaiting { d.m.dismiss(); spin(0.3) }
    let seen = d.m.groups.map { $0.title }; if seen != ["Recent", "Files"] { print("saw \(seen), scope \(d.m.scope), text '\(d.m.text)', visible \(d.panel.isVisible)") }
    check("recent-without-waiting", seen == ["Recent", "Files"] && Set(d.m.items.map { $0.id }).count == d.m.items.count)
    press(kVK_Tab, "\t"); check("tab-artifacts", d.m.scope == .artifacts && d.m.items.contains { if case .made = $0 { return true }; return false } && !d.m.items.contains { if case .talk = $0 { return true }; return false })
    d.m.kind = .sheet; spin(0.3); check("kind-filter", d.m.items.isEmpty); d.m.kind = .all
    press(kVK_ANSI_3, "3", .command); check("cmd3-talks", d.m.scope == .talks && d.m.groups.contains { $0.kind == .recent }); press(kVK_ANSI_1, "1", .command)
    for c in "orets" { press(0, String(c)) }
    spin(0.3); check("typed", d.m.text == "orets"); check("found", d.m.items.contains { if case .talk = $0 { return true }; return false })
    pb.clearContents(); press(kVK_ANSI_C, "c", .command); spin(0.3); check("handoff-copied", pb.string(forType: .string)?.hasPrefix("# Handoff: ") == true)
    let s0 = d.m.sel; press(kVK_DownArrow, "\u{F701}", [.function, .numericPad]); check("arrow", d.m.sel == min(s0 + 1, d.m.items.count - 1))
    d.m.sel = d.m.items.firstIndex { if case .talk = $0 { return true }; return false } ?? 0
    press(kVK_Return, "\r"); check("enter-resumes", opened.last?.hasSuffix("resume.command") == true || ["claude://", "codex://", "opencode://"].contains { opened.last?.hasPrefix($0) == true }); check("hides-after-open", !d.panel.isVisible)
    hot(); d.m.text = "课程精华 网页"; spin(0.6); press(kVK_Return, "\r"); check("enter-opens-file", opened.last?.hasSuffix(".html") == true)
    hot()
    RunLoop.main.add(Timer(timeInterval: 0.6, repeats: false) { _ in MainActor.assumeIsolated { d.menu.cancelTracking() } }, forMode: .eventTracking)
    press(kVK_ANSI_Comma, ",", .command); check("settings-menu", d.menuOpened && d.menu.items.last?.title == "Quit Backtrace" && d.panel.isVisible)
    press(kVK_Escape, "\u{1b}"); check("escape-hides", !d.panel.isVisible)
    pb.clearContents(); if let old { pb.setString(old, forType: .string) }
}
