// Copyright 2026 Sagar Pandey. Licensed under the Apache License 2.0; see LICENSE and NOTICE.
import AppKit
import KajuCore

/// The documents of one Claude Code pane, in a small panel at the top right of the pane.
/// Click one to open it docked; × removes it until it is next edited. It never takes the keyboard.
final class DocTrayPanel: NSPanel, PaneOverlay {
    struct Row: Equatable {
        var path: String
        var name: String
        var folder: String
        var edited: Bool
    }

    /// The pane's content area, in screen coordinates; nil until known.
    var area: NSRect? { didSet { if area != oldValue { place() } } }
    var tabShown = true
    var appShown = true
    var onScreen = true
    /// Hidden while the pane has a docked viewer: its Docs menu lists the same documents.
    var hasViewer = false { didSet { if hasViewer != oldValue { applyVisibility() } } }
    var rows: [Row] = [] { didSet { if rows != oldValue { rebuild() } } }
    var onOpen: ((String) -> Void)?
    var onDismiss: ((String) -> Void)?
    var onClear: (() -> Void)?

    static let minWidth: CGFloat = 200
    static let maxWidth: CGFloat = 720
    static let chipWidth: CGFloat = 96
    static let headerHeight: CGFloat = 24
    static let rowHeight: CGFloat = 36
    static let maxListHeight: CGFloat = 36 * 9

    private static let offsetKey = "docTrayOffset"
    private static let collapsedKey = "docTrayCollapsed"
    private static let widthKey = "docTrayWidth"
    /// Width of the open tray, set by dragging its left edge; shared by all trays.
    static var width: CGFloat {
        get { min(maxWidth, max(minWidth, CGFloat(UserDefaults.standard.object(forKey: widthKey) as? Double ?? 300))) }
        set { UserDefaults.standard.set(Double(min(maxWidth, max(minWidth, newValue))), forKey: widthKey) }
    }
    /// Offset of the tray's top-right corner from the content area's top-right corner, shared by all trays.
    static var offset: NSPoint {
        get {
            let a = UserDefaults.standard.array(forKey: offsetKey) as? [Double] ?? []
            return a.count == 2 && a.allSatisfy(\.isFinite) ? NSPoint(x: a[0], y: a[1]) : NSPoint(x: -12, y: -8)
        }
        set { UserDefaults.standard.set([Double(newValue.x), Double(newValue.y)], forKey: offsetKey) }
    }
    static var collapsed: Bool {
        get { UserDefaults.standard.bool(forKey: collapsedKey) }
        set { UserDefaults.standard.set(newValue, forKey: collapsedKey) }
    }

    private let root = FlippedView()

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: Self.headerHeight),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        level = Levels.tray
        collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        isMovable = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        root.wantsLayer = true
        root.layer?.backgroundColor = Theme.background.cgColor
        root.layer?.cornerRadius = 8
        root.layer?.borderColor = Theme.ginger.cgColor
        root.layer?.borderWidth = 1
        root.layer?.masksToBounds = true
        contentView = root
        rebuild()
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    // MARK: contents

    /// The size the tray wants (saved width, rows); place() caps it to the screen.
    private var preferred = NSSize.zero
    private weak var scroll: NSScrollView?
    private weak var edge: EdgeHandle?

    private func rebuild() {
        root.subviews.forEach { $0.removeFromSuperview() }
        let collapsed = Self.collapsed
        let width = collapsed ? Self.chipWidth : Self.width
        let listHeight = collapsed ? 0 : min(CGFloat(rows.count) * Self.rowHeight, Self.maxListHeight)
        // Size the window before adding views, so their resizing rules do not shrink them again.
        let top = frame.maxY, right = frame.maxX
        preferred = NSSize(width: width, height: Self.headerHeight + listHeight)
        setFrame(NSRect(x: right - width, y: top - Self.headerHeight - listHeight,
                        width: width, height: Self.headerHeight + listHeight), display: false)
        let header = TrayHeader(frame: NSRect(x: 0, y: 0, width: width, height: Self.headerHeight))
        header.title = collapsed ? "\(rows.count) doc\(rows.count == 1 ? "" : "s")" : "Documents · \(rows.count)"
        header.toggleTitle = collapsed ? "+" : "−"
        header.onToggle = { [weak self] in
            Self.collapsed.toggle()
            self?.rebuild()
        }
        header.showsClear = !collapsed
        header.onClear = { [weak self] in self?.onClear?() }
        header.onDrag = { [weak self] d in self?.drag(by: d) }
        header.onDragEnd = { [weak self] in self?.saveOffset() }
        header.autoresizingMask = [.width]
        root.addSubview(header)
        var height = Self.headerHeight
        if !collapsed {
            let scroll = NSScrollView(frame: NSRect(x: 0, y: height, width: width, height: listHeight))
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = CGFloat(rows.count) * Self.rowHeight > Self.maxListHeight
            scroll.scrollerStyle = .overlay
            scroll.autoresizingMask = [.width]
            let list = FlippedView(frame: NSRect(x: 0, y: 0, width: width, height: CGFloat(rows.count) * Self.rowHeight))
            for (i, r) in rows.enumerated() {
                let v = DocRowView(frame: NSRect(x: 0, y: CGFloat(i) * Self.rowHeight, width: width, height: Self.rowHeight), row: r)
                v.autoresizingMask = [.width]
                v.onOpen = { [weak self] in self?.onOpen?(r.path) }
                v.onDismiss = { [weak self] in self?.onDismiss?(r.path) }
                list.addSubview(v)
            }
            list.autoresizingMask = [.width]
            scroll.documentView = list
            root.addSubview(scroll)
            self.scroll = scroll
            height += listHeight
            // The left edge: drag to change the width; the right edge stays put.
            let edge = EdgeHandle(frame: NSRect(x: 0, y: 0, width: 5, height: height))
            edge.onDrag = { [weak self] x in self?.resize(toLeftEdge: x) }
            root.addSubview(edge)
            self.edge = edge
        }
        root.needsDisplay = true
        place()
        applyVisibility()
    }

    // MARK: placement

    private func place() {
        guard let area else { return }
        let off = Self.offset
        // Anywhere on the pane's screen, so it can be moved off the pane (over another split, say).
        let screen = NSScreen.mostOf(area)?.visibleFrame ?? area
        // Never larger than the screen, so the clamps below keep it whole on it.
        // From the preferred size, so it grows back when the pane moves to a larger screen.
        let want = preferred == .zero ? frame.size : preferred   // not built yet
        let size = NSSize(width: min(want.width, screen.width), height: min(want.height, screen.height))
        var x = area.maxX + off.x - size.width
        var y = area.maxY + off.y - size.height
        x = min(max(x, screen.minX), screen.maxX - size.width)
        y = min(max(y, screen.minY), screen.maxY - size.height)
        let f = NSRect(x: x, y: y, width: size.width, height: size.height)
        if f != frame { setFrame(f, display: true) }
        // The list gets what is left under the header, and scrolls if its rows need more.
        if let scroll, let list = scroll.documentView {
            scroll.frame.size.height = max(0, size.height - Self.headerHeight)
            scroll.hasVerticalScroller = list.frame.height > scroll.frame.height
        }
        edge?.frame.size.height = size.height
    }

    private func resize(toLeftEdge x: CGFloat) {
        var w = min(Self.maxWidth, max(Self.minWidth, (frame.maxX - x).rounded()))
        // The right edge stays put, so the left edge must stay on the tray's screen.
        if let screen = (area.flatMap { NSScreen.mostOf($0) } ?? self.screen)?.visibleFrame {
            w = max(Self.minWidth, min(w, frame.maxX - screen.minX))
        }
        guard w != frame.width else { return }   // this tray's width: another tray may have saved this one
        Self.width = w
        preferred.width = w
        setFrame(NSRect(x: frame.maxX - w, y: frame.minY, width: w, height: frame.height), display: true)
    }

    private func drag(by d: NSPoint) {
        setFrameOrigin(NSPoint(x: frame.minX + d.x, y: frame.minY + d.y))
    }

    private func saveOffset() {
        guard let area else { return }
        Self.offset = NSPoint(x: frame.maxX - area.maxX, y: frame.maxY - area.maxY)
        place()
    }

    func applyVisibility() {
        if !rows.isEmpty && !hasViewer && tabShown && appShown && onScreen && area != nil { orderFrontRegardless() } else { orderOut(nil) }
    }
}

/// The tray's title row: drag to move the tray, − or + to collapse or expand it.
private final class TrayHeader: NSView {
    var title = "" { didSet { needsDisplay = true } }
    var toggleTitle = "−"
    var onToggle: (() -> Void)?
    var showsClear = false
    var onClear: (() -> Void)?
    var onDrag: ((NSPoint) -> Void)?
    var onDragEnd: (() -> Void)?
    private var last: NSPoint?
    private var dragged = false

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }
    private var toggleRect: NSRect { NSRect(x: bounds.maxX - 26, y: 0, width: 26, height: bounds.height) }
    private var clearRect: NSRect { NSRect(x: bounds.maxX - 26 - 48, y: 0, width: 48, height: bounds.height) }

    override func draw(_ dirtyRect: NSRect) {
        Theme.card.setFill()
        bounds.fill()
        if showsClear {
            let c = "Clear" as NSString
            let cf = Theme.mono(10.5)
            let cs = c.size(withAttributes: [.font: cf])
            c.draw(at: NSPoint(x: clearRect.maxX - cs.width - 4, y: (bounds.height - cs.height) / 2),
                   withAttributes: [.font: cf, .foregroundColor: Theme.dim])
        }
        let font = Theme.mono(11, .bold)
        (title as NSString).draw(at: NSPoint(x: 10, y: 5), withAttributes: [.font: font, .foregroundColor: Theme.ginger])
        let t = toggleTitle as NSString
        let tf = NSFont.systemFont(ofSize: 13, weight: .medium)
        let size = t.size(withAttributes: [.font: tf])
        t.draw(at: NSPoint(x: toggleRect.midX - size.width / 2, y: (bounds.height - size.height) / 2),
               withAttributes: [.font: tf, .foregroundColor: Theme.ginger])
    }

    override func mouseDown(with e: NSEvent) {
        last = NSEvent.mouseLocation
        dragged = false
    }

    override func mouseDragged(with e: NSEvent) {
        let now = NSEvent.mouseLocation
        if let last { onDrag?(NSPoint(x: now.x - last.x, y: now.y - last.y)) }
        last = now
        dragged = true
    }

    override func mouseUp(with e: NSEvent) {
        if dragged { onDragEnd?() }
        else {
            let p = convert(e.locationInWindow, from: nil)
            if toggleRect.contains(p) { onToggle?() }
            else if showsClear && clearRect.contains(p) { onClear?() }
        }
        last = nil
    }
}

/// One document: name, folder and how kaju found it. Click to open; × to remove.
private final class DocRowView: NSView {
    var onOpen: (() -> Void)?
    var onDismiss: (() -> Void)?
    private let row: DocTrayPanel.Row
    private var hover = false { didSet { needsDisplay = true } }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }

    init(frame: NSRect, row: DocTrayPanel.Row) {
        self.row = row
        super.init(frame: frame)
        toolTip = row.path
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    private var closeRect: NSRect { NSRect(x: bounds.maxX - 26, y: 0, width: 26, height: bounds.height) }

    override func mouseEntered(with e: NSEvent) { hover = true }
    override func mouseExited(with e: NSEvent) { hover = false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func draw(_ dirtyRect: NSRect) {
        if hover {
            Theme.ginger.withAlphaComponent(0.12).setFill()
            bounds.fill()
        }
        let textWidth = bounds.width - 10 - 26 - 64
        let name = NSFont.systemFont(ofSize: 12, weight: .medium)
        let small = NSFont.systemFont(ofSize: 10.5)   // the monospaced system font crashes CoreText when truncated
        let clip = NSMutableParagraphStyle()
        clip.lineBreakMode = .byTruncatingMiddle
        (row.name as NSString).draw(in: NSRect(x: 10, y: 3, width: textWidth, height: 16),
                                    withAttributes: [.font: name, .foregroundColor: Theme.text, .paragraphStyle: clip])
        (row.folder as NSString).draw(in: NSRect(x: 10, y: 19, width: textWidth + 64, height: 14),
                                      withAttributes: [.font: small, .foregroundColor: Theme.faint, .paragraphStyle: clip])
        let mark = row.edited ? "edited" : "mentioned"
        let right = NSMutableParagraphStyle()
        right.alignment = .right
        (mark as NSString).draw(in: NSRect(x: bounds.maxX - 26 - 64, y: 5, width: 60, height: 14),
                                withAttributes: [.font: small, .foregroundColor: row.edited ? Theme.ginger : Theme.dim, .paragraphStyle: right])
        if hover {
            let x = "×" as NSString
            let f = NSFont.systemFont(ofSize: 13, weight: .medium)
            let size = x.size(withAttributes: [.font: f])
            x.draw(at: NSPoint(x: closeRect.midX - size.width / 2, y: (bounds.height - size.height) / 2),
                   withAttributes: [.font: f, .foregroundColor: Theme.dim])
        }
    }

    override func mouseUp(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        guard bounds.contains(p) else { return }
        if closeRect.contains(p) { onDismiss?() } else { onOpen?() }
    }

    // Needed so mouseUp arrives here, not at the window.
    override func mouseDown(with e: NSEvent) {}
}
