import AppKit
import SwiftUI
import Carbon.HIToolbox
import ServiceManagement
import QuickLookThumbnailing

/// The only way a link or file gets opened. The self-test swaps in a recorder.
nonisolated(unsafe) var launch: (URL) -> Void = { NSWorkspace.shared.open($0) }


enum Item: Identifiable {
    case made(Made), talk(Talk), opened(Made), found(Made) // found: by name. An opened file can also be listed under Files, so it needs its own id
    var id: String { switch self { case .made(let m): return "f" + m.path; case .opened(let m): return "o" + m.path; case .found(let m): return "f" + m.path; case .talk(let t): return "t\(t.id)" } }
}

enum Scope: String, CaseIterable, Identifiable { case all = "All", artifacts = "AI Artifacts", talks = "Conversations", running = "Running", files = "Files"; var id: String { rawValue } }

/// The number of the newest search, readable from any queue.
final class Turn: @unchecked Sendable { private let l = NSLock(); private var n = 0; var v: Int { get { l.lock(); defer { l.unlock() }; return n } set { l.lock(); n = newValue; l.unlock() } } }

@MainActor final class Model: ObservableObject {
    @Published var text = "" { didSet { if text != oldValue { if text.isEmpty { quietUntil = Date().addingTimeInterval(1) }; ask() } } }
    @Published var scope = Scope.all { didSet { if scope != oldValue { ask() } } }
    @Published var kind = Kind.all { didSet { if kind != oldValue { ask() } } }
    @Published var groups: [(String, [Item])] = []
    @Published var sel = 0 { didSet { preview() } }
    @Published var lines: [Line] = []
    @Published var outputs: [String] = []
    @Published var chips: [String] = []
    @Published var toast = ""
    @Published var busy = false
    @Published var names = 0 // how many files and folders the Files view knows
    var hide: () -> Void = {}, settings: () -> Void = {}
    var items: [Item] { groups.flatMap { $0.1 } }
    var current: Item? { items.indices.contains(sel) ? items[sel] : nil }

    var file: Made? { switch current { case .made(let m), .opened(let m), .found(let m): return m; default: return nil } }

    var isWaiting: Bool { if text.isEmpty, case .talk(let t) = current { return !t.need.isEmpty && !t.dismissed }; return false }
    var isDismissed: Bool { if text.isEmpty, case .talk(let t) = current { return t.dismissed }; return false }
    func cycle(_ d: Int) { let a = Scope.allCases; scope = a[(a.firstIndex(of: scope)! + d + a.count) % a.count] }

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
    private nonisolated(unsafe) var makers: Search? // its own connection, used on dq only
    func readNames() {
        let disk = disk
        dq.async { [self] in
            disk.changed = { let n = disk.count; DispatchQueue.main.async { self.names = n; if self.scope == .files, !self.text.isEmpty { self.ask(keep: true) } } }
            disk.start(on: dq)
            let n = disk.count; DispatchQueue.main.async { self.names = n; if !self.text.isEmpty { self.ask(keep: true) } }
        }
    }
    private var found: (turn: Int, items: [Made], total: Int, strong: Bool) = (0, [], 0, false)
    private var rest: (turn: Int, groups: [(String, [Item])], typed: Bool) = (0, [], false)
    /// Shows a likely file straight away, and the slower conversation search when it is done.
    private func show(_ my: Int, held: String?) {
        guard my == turn else { return }
        let both = found.turn == my && rest.turn == my
        if scope == .files { if found.turn != my { return } }
        else if !both && !(found.turn == my && found.strong) { return }
        let keep = held ?? (sel > 0 ? shownFor == my ? current?.id : nil : nil)
        let f = found.items
        var g = scope != .files && (rest.turn == my || rest.typed) ? rest.groups : [] // the last results stay until new ones arrive, but the first view does not
        if scope == .files, !f.isEmpty { g = [(found.total > f.count ? "Files · \(found.total.formatted()) matches" : "Files", f.map { .found($0) })] }
        if scope == .all, !f.isEmpty {
            // Files found by name and files found by what is in them are one list, with one row per file
            let at = g.firstIndex { $0.0 == "Files" }, known = at.map { g[$0].1 } ?? [], names = Set(f.map { Item.found($0).id }), byID = Dictionary(known.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let named = f.map { byID[Item.found($0).id] ?? .found($0) }, list: [Item]
            if found.strong { list = named + known.filter { !names.contains($0.id) } } else { list = known + f.map { .found($0) }.filter { byID[$0.id] == nil } }
            let group = (found.total > f.count ? "Files · ⌘5 for more" : "Files", list)
            if let at { g[at] = group } else { g.append(group) }
        }
        // A long list of conversations would push the files out of sight
        if scope == .all, !text.isEmpty, let i = g.firstIndex(where: { $0.0 == "Conversations" }), i < g.count - 1, g[i].1.count > 3 {
            g[i] = ("Conversations · ⌘3 for all", Array(g[i].1.prefix(3)))
        }
        groups = g; shownFor = my
        sel = keep.flatMap { h in items.firstIndex { $0.id == h } } ?? 0
    }
    private var shownFor = 0

    private nonisolated func work(_ f: @escaping (Search, Ingest) -> Void) {
        q.async { [self] in
            if engine == nil { let d = openStore(); engine = (d, Search(d), Ingest(d)) }
            f(engine!.1, engine!.2)
        }
    }
    func refresh() {
        busy = groups.isEmpty
        ask()
        guard ready else { return }
        work { _, i in
            i.all(); let n = i.added
            DispatchQueue.main.async { self.busy = false; if n > 0 { self.ask(keep: true) } }
            // Reading documents can take a while the first time, so it gets its own queue and connection and never holds up a search
            self.reading.async { Ingest(openStore()).bodies() }
        }
    }
    private let reading = DispatchQueue(label: "backtrace.reading", qos: .utility)
    func ask(keep: Bool = false) {
        turn += 1; latest.v = turn
        let my = turn, raw = text.trimmingCharacters(in: .whitespacesAndNewlines), held = keep ? current?.id : nil, scope = scope, kind = kind
        if (scope == .files || scope == .all) && !raw.isEmpty {
            let disk = disk, limit = scope == .files ? 200 : 5
            if scope == .files { chips = [] }
            dq.async { [self] in
                guard my == self.latest.v else { return } // more has been typed since
                var r = disk.find(raw, limit: limit)
                if self.makers == nil { self.makers = DB(Paths.support + "/index.sqlite", readonly: true).map(Search.init) }
                if let m = self.makers { r.found = r.found.map(m.origin) }
                DispatchQueue.main.async { if my == self.turn { self.found = (my, r.found, r.total, r.strong); self.show(my, held: held) } }
            }
            if scope == .files { return }
        } else {
            found = (my, [], 0, false)
            if scope == .files { groups = []; chips = []; sel = 0; return }
        }
        work { s, _ in
            var g: [(String, [Item])] = [], chips: [String] = []
            if scope == .running { g = Model.byAccount(s.running(), raw) }
            else if raw.isEmpty {
                if scope != .artifacts {
                    let live = scope == .all ? Array(s.running().filter { $0.live!.state != .open }.prefix(5)) : [], busy = Set(live.map { $0.id })
                    if !live.isEmpty { g.append(("Running", live.map { .talk($0) })) }
                    let w = s.waiting(limit: scope == .all ? 4 + busy.count : 12).filter { !busy.contains($0.id) }.prefix(scope == .all ? 4 : 12), n = scope == .all ? 4 : 20
                    if !w.isEmpty { g.append(("Waiting for you", w.map { .talk($0) })) }
                    let put = scope == .talks ? s.waiting(dismissed: true) : []
                    let r = s.latest(limit: n + w.count + put.count + busy.count).filter { t in !busy.contains(t.id) && !(w + put).contains { $0.id == t.id } }.prefix(n)
                    var mix = r.map { (Item.talk($0), $0.updated) }
                    // Files get their own places, so opening many of them never pushes the conversations out
                    if scope == .all { mix += s.opened(limit: 3).map { (Item.opened($0), $0.opened) }; mix.sort { $0.1 > $1.1 } }
                    if !mix.isEmpty { g.append(("Recent", mix.map { $0.0 })) }
                    if !put.isEmpty { g.append(("Dismissed", put.map { .talk($0) })) }
                    if scope == .all { let f = s.recent(limit: 6); if !f.isEmpty { g.append(("Files", f.map { .made($0) })) } }
                } else {
                    for m in s.recent(kind: kind, limit: 80, opened: false) { // group by date
                        let h = bucket(m.when)
                        if g.last?.0 == h { g[g.count - 1].1.append(.made(m)) } else { g.append((h, [.made(m)])) }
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
                    if !live.isEmpty { g.append(("Running", live.map { l in var t = hits[l.id] ?? l; t.live = l.live; return .talk(t) })) }
                    let ids = Set(live.map { $0.id }); talks.removeAll { ids.contains($0.id) }
                }
                if !talks.isEmpty { g.append(("Conversations", talks.map { .talk($0) })) }
                if !r.made.isEmpty { g.insert(("Files", r.made.map { .made($0) }), at: r.q.exts.isEmpty || talks.isEmpty ? g.count : g.count - 1) }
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
    private nonisolated static func byAccount(_ live: [Talk], _ filter: String) -> [(String, [Item])] {
        let words = filter.lowercased().split(separator: " ")
        let shown = live.filter { mentions($0, words) }
        let key = { (t: Talk) in t.account.isEmpty ? label(t.agent) : t.account }
        var names = Accounts.all.count > 1 ? Accounts.all.map { $0.name } : []
        for t in shown where !names.contains(key(t)) { names.append(key(t)) }
        if shown.isEmpty { return [] }
        return names.compactMap { n in
            let l = shown.filter { key($0) == n }
            return l.isEmpty && !words.isEmpty ? nil : (l.isEmpty ? n + " · nothing open" : n, l.map { .talk($0) })
        }
    }
    private var last = ""
    /// While the window is open: notices when an agent starts or stops, and keeps the minutes right.
    func poll() {
        guard scope == .running || scope == .all else { return }
        let idleToo = scope == .running
        work { s, _ in
            let now = s.running().filter { idleToo || $0.live!.state != .open }
            let state = now.map { "\($0.sid)\($0.live!.state)" }.sorted().joined(), all = state + now.map { $0.live!.text }.joined()
            DispatchQueue.main.async {
                if all == self.last { return }
                let changed = !self.last.hasPrefix(state) || self.last.isEmpty
                self.last = all
                // Read what the agent just said before showing the conversation under its new heading
                if changed, self.ready { self.work { _, i in i.all(); DispatchQueue.main.async { self.ask(keep: true) } } } else { self.ask(keep: true) }
            }
        }
    }
    private func preview() {
        guard let c = current else { lines = []; outputs = []; return }
        let id = c.id
        work { s, _ in
            var l: [Line] = [], o: [String] = []
            switch c {
            case .talk(let t): l = s.around(t); o = s.files(t.id, limit: 4)
            case .made(let m), .opened(let m): if let a = s.ask(m) { l = [a] }
            case .found(let m): if m.sess != 0, let a = s.ask(m) { l = [a] }
            }
            DispatchQueue.main.async { if self.current?.id == id { self.lines = l; self.outputs = o } }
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
    func openFile(_ p: String) {
        launch(p.hasPrefix("http") ? URL(string: p)! : URL(fileURLWithPath: p)); hide()
        let now = Date().timeIntervalSince1970
        work { _, i in i.opened(p, now) }
    }
    func resume(_ t: Talk) {
        if t.agent == "claude", t.desktop.range(of: #"^local_[A-Za-z0-9\-]+$"#, options: .regularExpression) != nil, resumeCommand(t) != nil, let u = URL(string: "claude://resume?session=" + t.sid) {
            launch(u); hide(); return
        }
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
            case .talk(let t): out = s.handoff(t); say = "Handoff copied"
            case .made(let m), .opened(let m), .found(let m): out = m.path; say = m.isWeb ? "Link copied" : "Path copied"
            }
            DispatchQueue.main.async {
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(out, forType: .string)
                self.flash(say)
            }
        }
    }
    func dismiss() {
        guard isWaiting, case .talk(let t) = current else { return }
        undoable.append(t)
        work { s, _ in s.dismiss(t) }
        flash("Dismissed. ⌘Z to undo", 5); ask()
    }
    private var undoable: [Talk] = []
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
        if isDismissed, case .talk(let t) = current { putBack(t) } else { dismiss() }
    }
    /// False when there is nothing to undo, so ⌘Z can go to the search field instead.
    func undoDismiss() -> Bool {
        guard text.isEmpty, let t = undoable.popLast() else { return false }
        putBack(t); return true
    }
    private func putBack(_ t: Talk) {
        undoable.removeAll { $0.id == t.id }
        work { s, _ in s.restore(t) }
        flash("Back in Waiting for you"); ask()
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
        f.placeholderString = "Search conversations and files"
        f.setAccessibilityLabel("Search your work with AI agents")
        f.delegate = context.coordinator
        return f
    }
    func updateNSView(_ f: NSTextField, context: Context) { if f.stringValue != m.text { f.stringValue = m.text } }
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
                Picker("Scope", selection: $m.scope) { ForEach(Scope.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer()
                if m.scope == .artifacts {
                    Picker("Type", selection: $m.kind) { ForEach(Kind.allCases) { Label($0.rawValue, systemImage: $0.symbol).tag($0) } }
                        .pickerStyle(.menu).labelsHidden().fixedSize()
                }
            }.padding(.horizontal, 16).padding(.bottom, 12)
            Divider()
            if m.items.isEmpty { empty } else {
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
    @ViewBuilder var empty: some View {
        Group {
            if m.busy { VStack(spacing: 12) { ProgressView(); Text("Building the index…").foregroundStyle(.secondary) } }
            else if m.scope == .files, m.names == 0 { VStack(spacing: 12) { ProgressView(); Text("Reading file names…").foregroundStyle(.secondary) } }
            else if m.scope == .files, m.text.isEmpty { ContentUnavailableView("Type part of a name", systemImage: "folder", description: Text("\(m.names.formatted()) files and folders on this Mac.")) }
            else if m.text.isEmpty { ContentUnavailableView(m.scope == .artifacts ? "No files of this type" : m.scope == .running ? "Nothing is running" : "Nothing here yet", systemImage: m.scope == .running ? "moon.zzz" : "tray") }
            else { ContentUnavailableView("No results for “\(m.text)”", systemImage: "magnifyingglass", description: Text("Try another detail you remember, such as a name, a day or a file type.")) }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    var list: some View {
        ScrollViewReader { p in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(m.groups.enumerated()), id: \.offset) { gi, g in
                        Text(g.0).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.top, gi == 0 ? 12 : 16).padding(.bottom, 4)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(Array(g.1.enumerated()), id: \.element.id) { i, it in
                            let n = m.groups.prefix(gi).reduce(0) { $0 + $1.1.count } + i
                            Row(it: it, on: n == m.sel, badge: m.scope != .running && m.scope != .files).id(it.id)
                                .onTapGesture(count: 2) { m.sel = n; m.open() }
                                .simultaneousGesture(TapGesture().onEnded { m.sel = n })
                        }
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
                    .buttonStyle(.plain).help("Settings (⌘,)").accessibilityLabel("Settings")
            }
            else { Label(m.toast, systemImage: "checkmark.circle.fill").font(.callout).foregroundStyle(.secondary) }
            Spacer()
            switch m.current {
            case .talk:
                if m.isWaiting { Key("Dismiss", "⌘⌫", m.dismiss) } else if m.isDismissed { Key("Restore", "⌘D", m.toggleDismiss) }
                Key("Copy Handoff", "⌘C", m.copy); Key("Resume", "↩", m.open)
            case .made, .opened, .found:
                let f = m.file!
                if f.sess != 0 { Key("Source", "⌘↩", m.source) }
                if !f.isWeb { Key("Show in Finder", "⌘R", m.reveal) }
                Key(f.isWeb ? "Copy Link" : "Copy Path", "⌘C", m.copy); Key("Open", "↩", m.open)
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

struct Row: View {
    let it: Item, on: Bool, badge: Bool // off in Running, which already groups by account, and in Files, which always says where a file is
    var body: some View {
        HStack(spacing: 11) {
            icon.frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 2) {
                switch it {
                case .made(let m), .opened(let m):
                    Text(m.name).font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    line("\(m.whenText) · \(m.talk.isEmpty ? "Local file" : m.talk)")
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
            .accessibilityLabel("Account: " + text)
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

func changed(_ path: String) -> Double { var s = stat(); return lstat(path, &s) == 0 ? Double(s.st_mtimespec.tv_sec) : 0 }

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
        if !f.isWeb { Thumb(path: f.path) }
        VStack(alignment: .leading, spacing: 4) {
            Text(f.name).font(.title2.weight(.semibold)).textSelection(.enabled)
            Text(f.isWeb ? f.path : tilde(f.path)).font(.subheadline).foregroundStyle(.secondary).textSelection(.enabled)
        }
        if !f.quote.isEmpty {
            card { Label("In this file", systemImage: "text.magnifyingglass").font(.callout.weight(.semibold)).foregroundStyle(.secondary); Text(f.quote).lineSpacing(3).textSelection(.enabled) }
        }
        if let l = m.lines.first {
            card {
                HStack(spacing: 7) { AgentIcon(agent: f.agent).frame(width: 18, height: 18); Text(f.talk.isEmpty ? label(f.agent) : f.talk).fontWeight(.medium).lineLimit(1); Spacer(); Text(stamp(l.ts)).foregroundStyle(.secondary) }.font(.callout)
                Text(rich(l.text, 900)).lineSpacing(3).textSelection(.enabled)
            }
        } else if case .found = m.current { Text((f.isDir ? f.name.hasSuffix(".app") ? "App" : "Folder" : "File") + " · changed " + stamp(changed(f.path))).font(.callout).foregroundStyle(.secondary) }
        else { Text("No conversation found for this file.").font(.callout).foregroundStyle(.secondary) }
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
            card { Label("Waiting for you", systemImage: "bubble.left.and.exclamationmark.bubble.right.fill").font(.callout.weight(.semibold)).foregroundStyle(.orange); Text(rich(t.need, 500)).lineSpacing(3).textSelection(.enabled) }
        }
        ForEach(Array(m.lines.enumerated()), id: \.offset) { _, l in
            VStack(alignment: .leading, spacing: 4) {
                HStack { Text(l.role == "user" ? "You" : label(t.agent)).fontWeight(.semibold); Text(stamp(l.ts)).foregroundStyle(.secondary) }.font(.subheadline).foregroundStyle(l.hit ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                Text(rich(l.text, l.hit ? 1400 : 260)).lineSpacing(3).textSelection(.enabled).foregroundStyle(l.hit ? .primary : .secondary)
            }
        }
        if !m.outputs.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Files").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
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

struct Hot { let name: String, code: Int, mods: Int }
let hots = [Hot(name: "⌥N", code: kVK_ANSI_N, mods: optionKey), Hot(name: "⌃⌥N", code: kVK_ANSI_N, mods: optionKey | controlKey), Hot(name: "⌘⇧Space", code: kVK_Space, mods: cmdKey | shiftKey)]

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
        bind(UserDefaults.standard.integer(forKey: "hot"))
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in MainActor.assumeIsolated { self.key(e) } ? nil : e }
        m.start()
        Timer.scheduledTimer(withTimeInterval: 90, repeats: true) { _ in Task { @MainActor in if !self.panel.isVisible { self.m.refresh() } } }
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in Task { @MainActor in if self.panel.isVisible { self.m.poll() } } }
        if showNow || !hotOK { show(); warn() } // without a working shortcut there would be no sign of the app
    }
    func applicationShouldHandleReopen(_ a: NSApplication, hasVisibleWindows: Bool) -> Bool { show(); return false }

    func bind(_ i: Int) {
        if let ref { UnregisterEventHotKey(ref) }
        let h = hots[hots.indices.contains(i) ? i : 0]
        hotOK = RegisterEventHotKey(UInt32(h.code), UInt32(h.mods), EventHotKeyID(signature: 0x4254524B, id: 1), GetApplicationEventTarget(), 0, &ref) == noErr
        UserDefaults.standard.set(i, forKey: "hot")
    }
    func warn() { if !hotOK { m.flash("Shortcut is used by another app") } }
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
        m.text = ""; m.scope = .all; m.kind = .all; m.refresh()
        panel.makeKeyAndOrderFront(nil)
        func find(_ v: NSView) -> NSTextField? { (v as? NSTextField).flatMap { $0.isEditable ? $0 : nil } ?? v.subviews.lazy.compactMap(find).first }
        DispatchQueue.main.async { if let f = find(self.panel.contentView!) { self.panel.makeFirstResponder(f) } }
    }
    func windowDidResignKey(_ n: Notification) { panel.orderOut(nil) }

    func key(_ e: NSEvent) -> Bool {
        guard panel.isKeyWindow, e.modifierFlags.contains(.command) else { return false }
        let ed = panel.firstResponder as? NSTextView
        switch Int(e.keyCode) {
        case kVK_Return: m.source()
        case kVK_Delete: return m.deleteKey(held: e.isARepeat)
        case kVK_ANSI_D: if !e.isARepeat { m.toggleDismiss() }
        case kVK_ANSI_R: m.reveal()
        case kVK_ANSI_C: if let ed, ed.selectedRange().length > 0 { ed.copy(nil) } else { m.copy() }
        case kVK_ANSI_V: ed?.paste(nil)
        case kVK_ANSI_X: ed?.cut(nil)
        case kVK_ANSI_A: ed?.selectAll(nil)
        case kVK_ANSI_Z: if !m.undoDismiss() { ed?.undoManager?.undo() }
        case kVK_ANSI_1: m.scope = .all
        case kVK_ANSI_2: m.scope = .artifacts
        case kVK_ANSI_3: m.scope = .talks
        case kVK_ANSI_4: m.scope = .running
        case kVK_ANSI_5: m.scope = .files
        case kVK_ANSI_W: panel.orderOut(nil)
        case kVK_ANSI_Comma: settings()
        default: return false
        }
        return true
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ t: String, _ a: Selector?, on: Bool = false, tag: Int = 0) { let i = NSMenuItem(title: t, action: a, keyEquivalent: ""); i.target = self; i.state = on ? .on : .off; i.tag = tag; menu.addItem(i) }
        let cur = UserDefaults.standard.integer(forKey: "hot")
        for (i, h) in hots.enumerated() { add("Shortcut " + h.name + (i == cur && !hotOK ? " (used by another app)" : ""), #selector(menuHot(_:)), on: i == cur, tag: i) }
        menu.addItem(.separator())
        add("Open at Login", #selector(menuLogin), on: SMAppService.mainApp.status == .enabled)
        add("Quit Backtrace", #selector(menuQuit))
    }
    @objc func menuHot(_ i: NSMenuItem) { bind(i.tag); warn() }
    @objc func menuQuit() { NSApp.terminate(nil) }
    @objc func menuLogin() {
        do { if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() } }
        catch { let a = NSAlert(); a.messageText = "Couldn’t change the login item"; a.informativeText = error.localizedDescription; a.runModal() }
    }
}

@MainActor func runApp(_ args: [String]) {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    if args.first == "--snapshot", args.count >= 3 { snapshot(args[1], Array(args[2...])); return }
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
    for g in m.groups { print("\(g.0): " + g.1.map { i in switch i { case .talk(let t): t.title + (t.live.map { " (\($0.text))" } ?? ""); case .found(let f): f.path; case .made(let f), .opened(let f): f.name + " (\(f.whenText))" } }.joined(separator: " | ")) }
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
    let w = d.m.items.count; check("waiting-listed", d.m.groups.first?.0.hasPrefix("Waiting for you") == true)
    d.m.text = "x"; d.m.text = ""; spin(0.3); press(kVK_Delete, "\u{7f}", .command); check("clear-key-does-not-dismiss", d.m.items.count == w)
    spin(1.2); press(kVK_Delete, "\u{7f}", .command); check("delete-dismisses", d.m.items.count < w || d.m.groups.first?.0.hasPrefix("Waiting for you") != true)
    press(kVK_ANSI_Z, "z", .command); check("undo-delete", d.m.groups.first?.0.hasPrefix("Waiting for you") == true && d.m.items.count == w)
    press(kVK_ANSI_D, "d", .command); check("dismiss", d.m.items.count < w || d.m.groups.first?.0.hasPrefix("Waiting for you") != true)
    press(kVK_ANSI_Z, "z", .command); check("undo-dismiss", d.m.groups.first?.0.hasPrefix("Waiting for you") == true && d.m.items.count == w)
    for _ in 0..<12 where d.m.isWaiting { d.m.dismiss(); spin(0.3) }
    let seen = d.m.groups.map { $0.0 }; if seen != ["Recent", "Files"] { print("saw \(seen), scope \(d.m.scope), text '\(d.m.text)', visible \(d.panel.isVisible)") }
    check("recent-without-waiting", seen == ["Recent", "Files"] && Set(d.m.items.map { $0.id }).count == d.m.items.count)
    press(kVK_Tab, "\t"); check("tab-artifacts", d.m.scope == .artifacts && d.m.items.contains { if case .made = $0 { return true }; return false } && !d.m.items.contains { if case .talk = $0 { return true }; return false })
    d.m.kind = .sheet; spin(0.3); check("kind-filter", d.m.items.isEmpty); d.m.kind = .all
    press(kVK_ANSI_3, "3", .command); check("cmd3-talks", d.m.scope == .talks && d.m.groups.contains { $0.0 == "Recent" }); press(kVK_ANSI_1, "1", .command)
    for c in "orets" { press(0, String(c)) }
    spin(0.3); check("typed", d.m.text == "orets"); check("found", d.m.items.contains { if case .talk = $0 { return true }; return false })
    pb.clearContents(); press(kVK_ANSI_C, "c", .command); spin(0.3); check("handoff-copied", pb.string(forType: .string)?.hasPrefix("# Handoff: ") == true)
    let s0 = d.m.sel; press(kVK_DownArrow, "\u{F701}", [.function, .numericPad]); check("arrow", d.m.sel == min(s0 + 1, d.m.items.count - 1))
    d.m.sel = d.m.items.firstIndex { if case .talk = $0 { return true }; return false } ?? 0
    press(kVK_Return, "\r"); check("enter-resumes", opened.last?.hasSuffix("resume.command") == true || opened.last?.hasPrefix("claude://resume?session=") == true); check("hides-after-open", !d.panel.isVisible)
    hot(); d.m.text = "课程精华 网页"; spin(0.6); press(kVK_Return, "\r"); check("enter-opens-file", opened.last?.hasSuffix(".html") == true)
    hot()
    RunLoop.main.add(Timer(timeInterval: 0.6, repeats: false) { _ in MainActor.assumeIsolated { d.menu.cancelTracking() } }, forMode: .eventTracking)
    press(kVK_ANSI_Comma, ",", .command); check("settings-menu", d.menuOpened && d.menu.items.last?.title == "Quit Backtrace" && d.panel.isVisible)
    press(kVK_Escape, "\u{1b}"); check("escape-hides", !d.panel.isVisible)
    pb.clearContents(); if let old { pb.setString(old, forType: .string) }
}
