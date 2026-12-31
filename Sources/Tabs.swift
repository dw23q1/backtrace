import AppKit
import SwiftUI
import Carbon.HIToolbox

/// The order the tabs were dragged into. Kept next to the index.
enum TabOrder {
    private static func scopes(_ name: String) -> [Scope] { (Prefs.read(name).flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []).compactMap(Scope.init(rawValue:)) }
    private static func save(_ s: [String], _ name: String) { Prefs.write(try? JSONEncoder().encode(s), name) }
    static func load() -> [Scope] {
        var out: [Scope] = []
        for s in scopes("tabs.json") + Scope.allCases where !out.contains(s) { out.append(s) } // a tab added in a later version goes last
        return out
    }
    static func save(_ o: [Scope]) { save(o.map { $0.rawValue }, "tabs.json") }
    static func loadHidden() -> Set<Scope> { let h = Set(scopes("hidden-tabs.json")); return h.count < Scope.allCases.count ? h : [] } // never hide them all
    static func saveHidden(_ h: Set<Scope>) { save(h.map { $0.rawValue }.sorted(), "hidden-tabs.json") }
    /// The tab the window opens on.
    static var start: Scope {
        get { Scope(rawValue: Prefs.text("start-tab")) ?? .all }
        set { Prefs.write(Data(newValue.rawValue.utf8), "start-tab") }
    }
}

/// Looks like a segmented control, which macOS does not let people rearrange. AppKit, because a drag that starts in SwiftUI would move the window.
struct Tabs: NSViewRepresentable {
    @ObservedObject var m: Model
    static func size(_ n: Int) -> CGSize { CGSize(width: TabBar.width * CGFloat(n), height: 24) }
    func makeNSView(context: Context) -> TabBar { TabBar(m) }
    func updateNSView(_ v: TabBar, context: Context) { v.show(m.visible, m.scope) }
}

final class TabBar: NSView {
    static let width: CGFloat = 110.5
    private let m: Model
    private var order: [Scope] = [], tabs: [Scope: Tab] = [:]
    private var held: (tab: Tab, grab: CGFloat, start: CGFloat, moving: Bool)?

    init(_ m: Model) {
        self.m = m
        super.init(frame: NSRect(origin: .zero, size: Tabs.size(m.visible.count)))
        for s in Scope.allCases { let t = Tab(s, self); tabs[s] = t; addSubview(t) }
        setAccessibilityElement(true); setAccessibilityRole(.radioGroup); setAccessibilityLabel(L("Scope", "范围"))
        show(m.visible, m.scope)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
    override func hitTest(_ p: NSPoint) -> NSView? { super.hitTest(p) == nil ? nil : self }

    func show(_ o: [Scope], _ scope: Scope) {
        for (s, t) in tabs { t.isHidden = !o.contains(s); t.on = s == scope; t.setAccessibilityValue(s == scope ? 1 : 0); t.setAccessibilityLabel(s.title); t.needsDisplay = true }
        if held?.moving != true, o != order { order = o; place(animated: window?.isVisible == true) }
        for (i, s) in order.enumerated() { tabs[s]!.toolTip = L("\(s.title) (⌘\(i + 1)). Drag to rearrange, right-click to hide", "\(s.title)（⌘\(i + 1)）。拖动可以排序，点右键可以隐藏") }
        setAccessibilityChildren(order.map { tabs[$0]! })
        needsDisplay = true
    }
    private func place(animated: Bool) {
        NSAnimationContext.runAnimationGroup { c in
            c.duration = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.18 : 0
            c.timingFunction = CAMediaTimingFunction(name: .easeOut)
            for (i, s) in order.enumerated() where !(held?.moving == true && held?.tab.scope == s) {
                let f = NSRect(x: CGFloat(i) * TabBar.width, y: 0, width: TabBar.width, height: bounds.height)
                if c.duration > 0 { tabs[s]!.animator().frame = f } else { tabs[s]!.frame = f }
            }
        }
    }

    override func mouseDown(with e: NSEvent) {
        let x = convert(e.locationInWindow, from: nil).x, i = min(max(Int(x / TabBar.width), 0), order.count - 1)
        held = (tabs[order[i]]!, x - CGFloat(i) * TabBar.width, x, false)
    }
    override func mouseDragged(with e: NSEvent) {
        guard var h = held else { return }
        let x = convert(e.locationInWindow, from: nil).x
        if !h.moving {
            if abs(x - h.start) < 4 { return } // a click with a slightly unsteady hand
            h.moving = true; held = h
            h.tab.lifted = true; addSubview(h.tab) // in front of the others
        }
        let at = min(max(x - h.grab, 0), bounds.width - TabBar.width), to = Int((at / TabBar.width).rounded())
        h.tab.frame.origin.x = at
        if let from = order.firstIndex(of: h.tab.scope), from != to { order.remove(at: from); order.insert(h.tab.scope, at: to); place(animated: true) }
        needsDisplay = true
    }
    override func mouseUp(with e: NSEvent) {
        guard let h = held else { return }
        held = nil
        if h.moving { h.tab.lifted = false; place(animated: true); m.arrange(order); needsDisplay = true }
        else if bounds.contains(convert(e.locationInWindow, from: nil)) { m.scope = h.tab.scope }
    }
    fileprivate func choose(_ s: Scope) { m.scope = s }
    fileprivate func shift(_ s: Scope, _ d: Int) -> Bool {
        var v = m.visible
        guard let i = v.firstIndex(of: s), v.indices.contains(i + d) else { return false }
        v.swapAt(i, i + d); m.arrange(v); return true
    }
    override func menu(for e: NSEvent) -> NSMenu? {
        held = nil
        let i = min(max(Int(convert(e.locationInWindow, from: nil).x / TabBar.width), 0), order.count - 1)
        return tabMenu(m, hide: order[i])
    }

    static let track = NSColor.labelColor.withAlphaComponent(0.08), pill = NSColor.labelColor.withAlphaComponent(0.13)
    override func draw(_ r: NSRect) {
        TabBar.track.setFill(); NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        if held?.moving == true { return }
        NSColor.labelColor.withAlphaComponent(0.25).setFill()
        for i in 1..<order.count where !tabs[order[i]]!.on && !tabs[order[i - 1]]!.on { NSRect(x: (CGFloat(i) * TabBar.width).rounded(), y: 5, width: 1, height: bounds.height - 10).fill() }
    }

    final class Tab: NSView {
        let scope: Scope
        private weak var bar: TabBar?
        var on = false { didSet { needsDisplay = true } }
        var lifted = false { didSet { needsDisplay = true } }
        init(_ s: Scope, _ b: TabBar) {
            scope = s; bar = b; super.init(frame: .zero)
            setAccessibilityElement(true); setAccessibilityRole(.radioButton)
            setAccessibilityCustomActions([NSAccessibilityCustomAction(name: L("Move left", "左移")) { [weak b] in b?.shift(s, -1) ?? false }, NSAccessibilityCustomAction(name: L("Move right", "右移")) { [weak b] in b?.shift(s, 1) ?? false }])
        }
        required init?(coder: NSCoder) { fatalError() }
        override var mouseDownCanMoveWindow: Bool { false }
        override func accessibilityPerformPress() -> Bool { bar?.choose(scope); return true }
        override func draw(_ r: NSRect) {
            let shape = NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6)
            if lifted { NSColor.windowBackgroundColor.setFill(); shape.fill(); TabBar.track.setFill(); shape.fill() } // solid, so the names it passes don't show through
            if on || lifted { TabBar.pill.setFill(); shape.fill() }
            let t = NSAttributedString(string: scope.title, attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor]), s = t.size()
            t.draw(at: NSPoint(x: (bounds.width - s.width) / 2, y: (bounds.height - s.height) / 2))
        }
    }
}

/// A menu item that carries what it does.
final class Act: NSMenuItem {
    private let f: () -> Void
    init(_ t: String, on: Bool = false, enabled: Bool = true, _ f: @escaping () -> Void) {
        self.f = f; super.init(title: t, action: #selector(go), keyEquivalent: "")
        target = self; state = on ? .on : .off; isEnabled = enabled
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func go() { f() }
}
/// Every tab with a tick if it is shown, so a hidden one can always be brought back. The last one cannot be hidden.
@MainActor func tabMenu(_ m: Model, hide: Scope? = nil) -> NSMenu {
    let menu = NSMenu(); menu.autoenablesItems = false
    let last = m.visible.count == 1
    if let hide { menu.addItem(Act(L("Hide “\(hide.title)”", "隐藏“\(hide.title)”"), enabled: !last) { m.toggle(hide) }); menu.addItem(.separator()) }
    for s in m.order { let on = !m.hidden.contains(s); menu.addItem(Act(s.title, on: on, enabled: !(on && last)) { m.toggle(s) }) }
    if m.order != Scope.allCases || !m.hidden.isEmpty { menu.addItem(.separator()); menu.addItem(Act(L("Reset Tabs", "还原标签")) { m.resetTabs() }) }
    return menu
}

/// For tests: real mouse events in a transparent window beyond the edge of the screen, which never takes the keyboard. macOS ignores clicks in a window that is not on screen at all. Needs BACKTRACE_HOME. --tabtest [out.png]
@MainActor func tabtest(_ out: String?) {
    guard ProcessInfo.processInfo.environment["BACKTRACE_HOME"] != nil else { print("BACKTRACE_HOME is required"); return }
    let m = Model(), w = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 900, height: 580), styleMask: [.borderless], backing: .buffered, defer: false)
    w.isMovableByWindowBackground = true; w.appearance = NSAppearance(named: .aqua)
    let v = NSHostingView(rootView: Root(m: m, flat: true)); w.contentView = v; w.alphaValue = 0; w.orderBack(nil)
    func spin(_ t: Double = 0.4) { RunLoop.main.run(until: Date().addingTimeInterval(t)) }
    func find(_ v: NSView) -> TabBar? { v as? TabBar ?? v.subviews.lazy.compactMap(find).first }
    func names() -> String { m.order.map { $0.rawValue }.joined(separator: ", ") }
    spin(); let bar = find(v)!
    func mouse(_ t: NSEvent.EventType, _ x: CGFloat) {
        w.sendEvent(NSEvent.mouseEvent(with: t, location: bar.convert(NSPoint(x: x, y: 12), to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
    }
    let mid = { (i: Int) in (CGFloat(i) + 0.5) * TabBar.width }, at = w.frame
    print("start: " + names())
    m.text = "x"; m.reset(); print("opens: \(m.scope.rawValue) | \(m.text.isEmpty)")
    mouse(.leftMouseDown, mid(2)); mouse(.leftMouseDragged, mid(2) + 2); mouse(.leftMouseUp, mid(2) + 2); spin(); print("click: \(m.scope.rawValue) | \(names())")
    mouse(.leftMouseDown, mid(4)); for i in 1...10 { mouse(.leftMouseDragged, mid(4) - CGFloat(i) * 0.34 * TabBar.width) }
    spin(0.3)
    if let out { let r = v.bitmapImageRepForCachingDisplay(in: v.bounds)!; v.cacheDisplay(in: v.bounds, to: r); try? r.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out)) }
    mouse(.leftMouseUp, mid(4) - 3.4 * TabBar.width); spin(); print("drag: \(m.scope.rawValue) | \(names())")
    mouse(.leftMouseDown, mid(0)); mouse(.leftMouseDragged, 5000); mouse(.leftMouseUp, 5000); spin(); print("far: " + names())
    mouse(.leftMouseDown, mid(0)); mouse(.leftMouseUp, mid(0)); spin(); print("click-after: " + m.scope.rawValue)
    m.cycle(1); print("next: " + m.scope.rawValue)
    // Right-click: tabs are now Files, AI Artifacts, Conversations, Running, All
    func right(_ i: Int) -> NSMenu { bar.menu(for: NSEvent.mouseEvent(with: .rightMouseDown, location: bar.convert(NSPoint(x: mid(i), y: 12), to: nil), modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)! }
    func shown() -> String { spin(); return "\(m.scope.rawValue) | " + m.visible.map { $0.rawValue }.joined(separator: ", ") + " | \(Int(bar.frame.width / TabBar.width))" }
    let before = (m.hidden, m.order), menu = right(1); print("menu: " + menu.items.map { $0.isSeparatorItem ? "-" : ($0.state == .on ? "✓" : "") + $0.title }.joined(separator: ", "))
    menu.performActionForItem(at: 0); print("hide: " + shown())
    mouse(.leftMouseDown, mid(0)); mouse(.leftMouseDragged, mid(1)); mouse(.leftMouseDragged, mid(1) + 9); mouse(.leftMouseUp, mid(1) + 9); print("drag-hidden: " + shown() + " | " + names())
    m.pick(3); print("key-4: " + m.scope.rawValue)
    for _ in 0..<9 { right(0).performActionForItem(at: 0); spin(0.05) }
    print("last: " + shown() + " | \(right(0).items[0].isEnabled)")
    let back = right(0); back.performActionForItem(at: back.indexOfItem(withTitle: "Files")); print("back: " + shown())
    (m.hidden, m.order) = before; spin()
    // Where each conversation would open, with every app installed, then with none
    var went = ""; launch = { went = $0.isFileURL ? "terminal" : $0.absoluteString }
    m.start(); m.scope = .talks; spin(2)
    for has in [true, false] { opens = { _ in has }; for i in m.items { if case .talk(let t) = i { m.resume(t); print("\(has ? "app" : "no-app") \(t.sid): \(went)") } } }
    opens = { _ in true }; if case .talk(let t)? = m.items.first { m.resume(t, terminal: true); print("forced: \(went)") }
    // Removing: every row that can go, one after another, then all of them back
    func rows() -> String { spin(0.5); return m.groups.map { g in g.title + " " + g.items.map { switch $0 { case .talk(let t): t.sid; case .made(let f), .opened(let f), .found(let f): f.name } }.joined(separator: " ") }.joined(separator: "; ") }
    m.hidden = []; m.scope = .all; m.text = ""; let full = rows()
    if let i = m.items.lastIndex(where: { if case .made = $0 { return true }; return false }) { m.sel = i; m.dismiss(); print("removed-file: " + rows()); _ = m.undoDismiss(); print("undone: \(rows() == full)") }
    var gone = 0; while gone < 30, m.canRemove { m.dismiss(); spin(0.3); gone += 1 }
    print("removed-all: \(gone) | " + rows()); m.scope = .talks; print("removed-talks: " + rows()); m.scope = .all; spin()
    while m.undoDismiss() { spin(0.2) }
    print("all-back: \(rows() == full)")
    // Dragging rows out: real mouse events, but the drag itself is only recorded
    m.scope = .all; m.text = ""; spin(0.6)
    // SwiftUI keeps the views of rows that are gone, hidden, to use again
    func views(_ v: NSView) -> [RowView] { v.isHidden ? [] : (v as? RowView).map { [$0] } ?? v.subviews.flatMap(views) }
    func row(_ v: RowView, _ t: NSEvent.EventType, _ dx: CGFloat, _ f: NSEvent.ModifierFlags = [], clicks: Int = 1) {
        w.sendEvent(NSEvent.mouseEvent(with: t, location: v.convert(NSPoint(x: 60 + dx, y: 20), to: nil), modifierFlags: f, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!)
    }
    let pb = NSPasteboard(name: .init("backtrace.test")), real = RowView.begin; var begun = 0
    RowView.begin = { _, i, _ in begun += 1; pb.clearContents(); pb.writeObjects(i.compactMap { $0.item as? NSPasteboardWriting }) }
    func drag(_ v: RowView, _ f: NSEvent.ModifierFlags = []) -> String {
        row(v, .leftMouseDown, 0, f); row(v, .leftMouseDragged, 2, f); let early = begun; row(v, .leftMouseDragged, 30, f); row(v, .leftMouseUp, 30, f)
        return "\(begun - early) \(pb.types?.contains(.fileURL) == true ? "file" : "text") " + ((pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])?.first as? URL)?.path ?? String((pb.string(forType: .string) ?? "").prefix { $0 != "\n" }))
    }
    func report(_ when: String) { for v in views(v).sorted(by: { ($0.n ?? -1) < ($1.n ?? -1) }) { guard let it = v.it else { continue }
        let kind: String = switch it { case .talk: "talk"; case .made(let f), .opened(let f), .found(let f): f.isFolder ? "folder" : "file" }
        print("drag-\(when)-\(kind): " + drag(v)); print("drag-\(when)-\(kind)-option: " + drag(v, .option))
        print("held-\(when)-\(kind): \(m.dropped(it, false).says(it)), \(m.dropped(it, true).says(it))") } }
    report("list")
    // What you hold has to show in the real window as well. Everything there sits on glass, which pictures of the window leave out
    let glass = NSWindow(contentRect: w.frame, styleMask: [.borderless], backing: .buffered, defer: false), gv = NSHostingView(rootView: Root(m: m))
    glass.isReleasedWhenClosed = false; glass.appearance = w.appearance; glass.contentView = gv; glass.alphaValue = 0; glass.orderBack(nil); spin()
    func shows(_ parts: [NSDraggingImageComponent], _ width: CGFloat) -> Bool {
        let b = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width), pixelsHigh: 46, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: b); for p in parts { (p.contents as? NSImage)?.draw(in: p.frame) }; NSGraphicsContext.restoreGraphicsState()
        var solid = 0, ink = 0; for x in 51..<Int(width) { for y in 0..<46 { let c = b.colorAt(x: x, y: y)!; if c.alphaComponent > 0.9 { solid += 1; if c.redComponent < 0.6 { ink += 1 } } } }
        return solid > (Int(width) - 51) * 46 * 9 / 10 && ink > 40 // a solid card with words on it
    }
    let record = RowView.begin; var held: [NSDraggingImageComponent] = [], plain = 0, follows = 0, all = 0; RowView.begin = { _, i, _ in held = i[0].imageComponents ?? [] }
    for r in views(gv) { guard let it = r.it, r.n != nil else { continue }
        held = []; m.sel = r.n == 0 ? 1 : 0; all += 1
        for (t, x) in [(NSEvent.EventType.leftMouseDown, 60.0), (.leftMouseDragged, 90)] { let e = NSEvent.mouseEvent(with: t, location: r.convert(NSPoint(x: x, y: 20), to: nil), modifierFlags: [], timestamp: 0, windowNumber: glass.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!; if t == .leftMouseDown { r.mouseDown(with: e) } else { r.mouseDragged(with: e) } }
        if let c = Dragging.shared.cargo, case let s = c.small(at: .zero).width, s < r.bounds.width, shows(held, r.bounds.width), shows(c.parts(s), s) { plain += 1 }
        if m.current?.id == it.id { follows += 1 }
    }
    print("held-shows: \(all > 1 && plain == all)"); print("held-selected: \(all > 1 && follows == all)"); RowView.begin = record; glass.orderOut(nil)
    if let l = views(v).max(by: { ($0.n ?? -1) < ($1.n ?? -1) }) { m.sel = 0; row(l, .leftMouseDown, 0); row(l, .leftMouseUp, 0); print("row-click: \(m.sel == l.n && l.n != 0)"); print("row-menu: " + (l.menu(for: NSApp.currentEvent ?? NSEvent())?.items.map { $0.isSeparatorItem ? "-" : $0.title }.joined(separator: ", ") ?? "none")) }
    // The menu stays open while the list changes: it must still act on the row it was opened on
    m.scope = .all; m.text = ""; spin(0.6)
    if m.items.count > 1, let last = m.items.last { let menu = rowMenu(m, last); m.groups = [Section(.recent, [last] + m.items.dropLast())]; m.sel = 1; menu.performActionForItem(at: menu.items.count - 4); print("menu-row: \(m.current?.id == last.id)"); m.ask(); spin(0.6) }
    // Pinyin that is still being typed survives results arriving, and is not taken for an empty field
    func field(_ v: NSView) -> NSTextField? { (v as? NSTextField).flatMap { $0.isEditable ? $0 : nil } ?? v.subviews.lazy.compactMap(field).first }
    if let f = field(v), w.makeFirstResponder(f), let e = f.currentEditor() as? NSTextView {
        e.setMarkedText("ni hao", selectedRange: NSRange(location: 6, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        m.names += 1; spin(0.3); print("composing: \(e.string) | \(e.hasMarkedText()) | '\(m.text)'")
        e.insertText("你好", replacementRange: NSRange(location: NSNotFound, length: 0)); spin(0.3); print("composed: \(m.text) | \(f.stringValue)"); m.text = ""; spin(0.3); w.makeFirstResponder(nil)
    }
    // Results arrive in steps. Afterwards each row must still select, highlight and open itself.
    func lit(_ r: RowView) -> Bool {
        let b = v.bitmapImageRepForCachingDisplay(in: v.bounds)!; v.cacheDisplay(in: v.bounds, to: b)
        let p = v.convert(NSPoint(x: 5, y: r.bounds.midY), from: r), k = CGFloat(b.pixelsWide) / v.bounds.width
        return (b.colorAt(x: Int(p.x * k), y: Int((v.isFlipped ? p.y : v.bounds.height - p.y) * k))?.usingColorSpace(.deviceRGB)?.saturationComponent ?? 0) > 0.3
    }
    var right = 0, wrong = 0; let real2 = launch; launch = { went = $0.path }
    for q in ["w", "wo", "wombat", "", "wombat"] {
        m.text = q; spin(0.9)
        for r in views(v).filter({ $0.visibleRect.height > 40 && $0.convert(NSPoint(x: 60, y: 20), to: nil).y > 45 }).prefix(6) {
            row(r, .leftMouseDown, 0); row(r, .leftMouseUp, 0); spin(0.15)
            let good = m.current?.id == r.it?.id && lit(r) && views(v).filter(lit).count == 1
            if good { right += 1 } else { wrong += 1; print("row-wrong: '\(q)' clicked \(r.it?.id ?? "-"), selected \(m.current?.id ?? "-"), lit \(views(v).filter(lit).map { $0.it?.id ?? "-" }), list \(m.items.map { $0.id })") }
        }
    }
    if let r = views(v).first(where: { if case .talk? = $0.it { return false }; return true }), case let want = switch r.it { case .made(let f)?, .opened(let f)?, .found(let f)?: f.path; default: "" } {
        went = ""; row(r, .leftMouseDown, 0); row(r, .leftMouseUp, 0); row(r, .leftMouseDown, 0, clicks: 2); row(r, .leftMouseUp, 0, clicks: 2); print("double-click: \(went == want && !want.isEmpty)")
    }
    launch = real2; print("rows-right: \(right > 5) \(wrong)")
    m.scope = .files; m.text = "dragme/"; spin(1); report("files"); m.text = ""; m.scope = .all; spin()
    RowView.begin = real
    let d = Dragging.shared, p = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: 9, height: 9), styleMask: [.borderless], backing: .buffered, defer: false); p.isReleasedWhenClosed = false; d.window = p; p.orderBack(nil)
    d.m = m; d.began(); let faint = m.lifted != nil && m.lifted == d.cargo?.id
    let stays = !d.moved(NSPoint(x: p.frame.midX, y: p.frame.midY)), inside = p.alphaValue, leaves = d.moved(.zero), once = !d.moved(.zero), outside = (p.alphaValue, p.ignoresMouseEvents); d.ended(true)
    print("held-faint: \(faint && m.lifted == nil)"); print("held-shrinks-once: \(stays && leaves && once)")
    print("drag-window: \(inside == 1 && outside.0 == 0 && outside.1 && !p.isVisible && p.alphaValue == 1 && !p.ignoresMouseEvents)")
    // Recording a shortcut: refused, refused, taken, then cancelled
    let app = App(); app.m.stopRecording = { [weak app] in app?.stopRecording() }
    func press(_ c: Int, _ f: NSEvent.ModifierFlags) -> String { _ = app.key(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: f, timestamp: 0, windowNumber: 0, context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: UInt16(c))!); return (app.m.recording ?? "done") + " | " + (Shortcut.load()?.name ?? "none") }
    app.record(); print("bare: " + press(kVK_ANSI_G, [.shift])); print("cmd-only: " + press(kVK_ANSI_C, [.command]))
    print("good: " + press(kVK_F18, [.control, .option, .shift, .command]) + " | \(app.hotOK)")
    app.record(); print("cancel: " + press(kVK_Escape, []) + " | \(app.hotOK)")
    app.menuNeedsUpdate(app.menu); print("shortcut-menu: " + app.menu.items.filter { $0.title.contains("hortcut") }.map { ($0.state == .on ? "✓" : "") + $0.title }.joined(separator: ", "))
    print("taken-by-macOS: \(Shortcut.problem(kVK_Space, cmdKey, system: [(kVK_Space, cmdKey)]) ?? "-")")
    print("window-still: \(w.frame == at && !bar.mouseDownCanMoveWindow && !w.isKeyWindow)")
}
