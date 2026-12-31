import AppKit
import SwiftUI

/// What a row becomes when it is dropped in another app.
enum Dropped: Equatable {
    case text(String), file(String)
    /// Chat apps take files but ignore folders, so a folder goes in as its path. ⌥ swaps the two.
    static func from(_ f: Made, _ other: Bool) -> Dropped { !f.isWeb && f.isFolder == other ? .file(f.path) : .text(f.path) }
    var writer: NSPasteboardWriting { switch self { case .text(let s): s as NSString; case .file(let p): URL(fileURLWithPath: p) as NSURL } }
    /// In words, for whoever is holding it.
    func says(_ it: Item) -> String {
        switch it {
        case .talk: return L("Handoff brief", "交接摘要")
        case .made(let f), .opened(let f), .found(let f):
            if f.isWeb { return L("Link", "链接") }
            if case .file = self { return f.isFolder ? L("Folder", "文件夹") : L("File", "文件") }
            return f.isFolder ? L("Folder path", "文件夹路径") : L("File path", "文件路径")
        }
    }
}

/// What you hold while dragging a row: its icon, its name and what the other app will get. It comes off the list as wide as the row, and shrinks to fit once it leaves the window.
/// Drawn from scratch, because a picture of the real window comes out empty: macOS leaves out whatever sits on glass.
@MainActor struct Cargo {
    private static let text: CGFloat = 51, around: CGFloat = 24 // where the words start, as in the row; room for the shadow
    let id: String
    private let icon: NSImage, words: NSImage, height: CGFloat, look: (dark: Bool, scale: CGFloat)
    init(_ it: Item, _ what: String, height: CGFloat, in w: NSWindow?) {
        id = it.id; self.height = height
        look = (w?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua, w?.backingScaleFactor ?? 2)
        let name: String, cut: Text.TruncationMode
        switch it { case .talk(let t): (name, cut) = (t.title, .tail); case .made(let f), .opened(let f), .found(let f): (name, cut) = (f.name, .middle) }
        icon = Cargo.draw(Row(it: it, on: false, badge: false).icon.frame(width: 30, height: 30), look)
        words = Cargo.draw(VStack(alignment: .leading, spacing: 2) {
            Text(name).font(.body.weight(.medium)).lineLimit(1).truncationMode(cut)
            Text(what).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
        }, look, width: 240)
    }
    private static func draw(_ v: some View, _ look: (dark: Bool, scale: CGFloat), width: CGFloat? = nil) -> NSImage {
        let r = ImageRenderer(content: v.environment(\.colorScheme, look.dark ? .dark : .light)); r.scale = look.scale; r.proposedSize.width = width
        return r.nsImage ?? NSImage()
    }
    /// The smallest it can be, beside the pointer: the arrow and its + stay clear of the words.
    func small(at p: NSPoint) -> NSRect { NSRect(x: p.x - 4, y: p.y - 18, width: Cargo.text + words.size.width + 16, height: height) }
    /// macOS moves and resizes each part by itself when the width changes.
    func parts(_ width: CGFloat) -> [NSDraggingImageComponent] {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        let card = Cargo.draw(shape.fill(Color(white: look.dark ? 0.25 : 1)).overlay { shape.strokeBorder(.primary.opacity(look.dark ? 0.22 : 0.12)) }.frame(width: width, height: height).shadow(color: .black.opacity(0.3), radius: 9, y: 4).padding(Cargo.around), look)
        return [(NSDraggingItem.ImageComponentKey("card"), card, -Cargo.around), (.icon, icon, 10), (.label, words, Cargo.text)].map { key, image, x in
            let c = NSDraggingImageComponent(key: key); c.contents = image
            c.frame = NSRect(x: x, y: (height - image.size.height) / 2, width: image.size.width, height: image.size.height); return c
        }
    }
}

/// Lies over a row and takes the mouse. AppKit, because a drag that starts in SwiftUI would move the window.
struct RowMouse: NSViewRepresentable {
    let m: Model, it: Item
    func makeNSView(context: Context) -> RowView { RowView() }
    func updateNSView(_ v: RowView, context: Context) { v.m = m; v.it = it }
}
final class RowView: NSView {
    weak var m: Model?
    var it: Item?
    /// Looked up each time, because rows above may have come or gone since this one was drawn.
    var n: Int? { it.flatMap { i in m?.items.firstIndex { $0.id == i.id } } }
    private var down: NSEvent?
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
    override func isAccessibilityElement() -> Bool { false }

    override func mouseDown(with e: NSEvent) { down = e }
    override func mouseUp(with e: NSEvent) {
        guard down != nil, let m, let n else { return }
        down = nil; m.sel = n
        if e.clickCount == 2 { m.open() }
    }
    override func mouseDragged(with e: NSEvent) {
        guard let d = down, let it, let m, hypot(e.locationInWindow.x - d.locationInWindow.x, e.locationInWindow.y - d.locationInWindow.y) > 4 else { return }
        down = nil
        if let n { m.sel = n } // so the highlight and the preview are those of the row you hold
        let drop = m.dropped(it, d.modifierFlags.contains(.option)), c = Cargo(it, drop.says(it), height: bounds.height, in: window), parts = c.parts(bounds.width)
        let i = NSDraggingItem(pasteboardWriter: drop.writer)
        i.draggingFrame = bounds; i.imageComponentsProvider = { parts }
        (Dragging.shared.window, Dragging.shared.m, Dragging.shared.cargo) = (window, m, c)
        RowView.begin(self, [i], d)
    }
    /// Tests replace this, because a real drag would take over the mouse.
    static var begin: (RowView, [NSDraggingItem], NSEvent) -> Void = { v, i, e in v.beginDraggingSession(with: i, event: e, source: Dragging.shared) }
    override func menu(for e: NSEvent) -> NSMenu? { if let m, let it, n != nil { rowMenu(m, it) } else { nil } }
}

/// Outlives the row, which may be redrawn while it is being dragged.
@MainActor final class Dragging: NSObject, NSDraggingSource {
    static let shared = Dragging()
    weak var window: NSWindow?
    weak var m: Model?
    var cargo: Cargo?
    private(set) var on = false
    func draggingSession(_ s: NSDraggingSession, sourceOperationMaskFor c: NSDraggingContext) -> NSDragOperation { c == .outsideApplication ? .copy : [] }
    func ignoreModifierKeys(for s: NSDraggingSession) -> Bool { true }
    func draggingSession(_ s: NSDraggingSession, willBeginAt p: NSPoint) { began() }
    func draggingSession(_ s: NSDraggingSession, movedTo p: NSPoint) {
        guard moved(p), let c = cargo else { return }
        let f = c.small(at: s.draggingLocation), parts = c.parts(f.width)
        s.enumerateDraggingItems(options: [], for: nil, classes: [NSPasteboardItem.self], searchOptions: [:]) { i, _, _ in i.draggingFrame = f; i.imageComponentsProvider = { parts } }
    }
    func draggingSession(_ s: NSDraggingSession, endedAt p: NSPoint, operation: NSDragOperation) { ended(operation != []) }
    func began() { on = true; m?.lifted = cargo?.id }
    /// The window floats above everything, so it gets out of the way once the drag has left it. True at that moment.
    @discardableResult func moved(_ p: NSPoint) -> Bool {
        guard let w = window, w.alphaValue > 0, !w.frame.contains(p) else { return false }
        w.alphaValue = 0; w.ignoresMouseEvents = true; return true
    }
    func ended(_ taken: Bool) {
        on = false; m?.lifted = nil; cargo = nil
        guard let w = window else { return }
        if taken { w.orderOut(nil) }
        w.alphaValue = 1; w.ignoresMouseEvents = false
        if !taken { w.makeKeyAndOrderFront(nil) }
    }
}

/// Right-click on a row.
@MainActor func rowMenu(_ m: Model, _ it: Item) -> NSMenu {
    let menu = NSMenu()
    // The list can change while the menu is open, so the row is looked up again
    func add(_ t: String, _ f: @escaping () -> Void) { menu.addItem(Act(t) { if let n = m.items.firstIndex(where: { $0.id == it.id }) { m.sel = n; f() } }) }
    add(L("Open", "打开"), m.open)
    if case .talk(let t) = it {
        add(L("Copy Handoff", "复制交接摘要"), m.copy)
        if t.dismissed { add(L("Restore to List", "放回列表"), m.toggleDismiss) } else if t.live == nil, m.text.isEmpty { menu.addItem(.separator()); add(L("Remove from List", "从列表移除"), m.dismiss) }
    } else {
        if case .found(let f) = it, f.isFolder { add(L("Search Inside", "在里面搜索")) { m.searchInside(f) } }
        let web = switch it { case .made(let f), .opened(let f), .found(let f): f.isWeb; case .talk: false }
        if web { add(L("Copy Link", "复制链接"), m.copy) } else { add(L("Show in Finder", "在访达中显示"), m.reveal); add(L("Copy Path", "复制路径"), m.copy) }
        if m.text.isEmpty { menu.addItem(.separator()); add(L("Remove from List", "从列表移除"), m.dismiss) }
    }
    return menu
}
