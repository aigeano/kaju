// Copyright 2026 Sagar Pandey. Licensed under the Apache License 2.0; see LICENSE and NOTICE.
import AppKit
import KajuCore

/// Window levels, lowest first, so the comment input is never under the review panel,
/// the panel never under the tray, and nothing under a docked viewer.
enum Levels {
    static let viewer = NSWindow.Level.floating
    static let tray = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
    static let review = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)
    static let input = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 3)
}

/// A panel kept over a pane: the docked viewer and the document tray.
protocol PaneOverlay: AnyObject {
    var area: NSRect? { get set }
    var tabShown: Bool { get set }
    var appShown: Bool { get set }
    var onScreen: Bool { get set }
    func applyVisibility()
}

extension PaneOverlay {
    /// The terminal window moved without resizing: move along.
    func shift(by delta: NSPoint) {
        guard var a = area else { return }
        a.origin.x += delta.x
        a.origin.y += delta.y
        area = a
    }
}

/// A bound viewer, docked over the right part of its pane. It never activates kaju:
/// clicking it makes it the key window while the terminal stays the active app.
final class DockedViewerPanel: NSPanel, NSWindowDelegate, PaneOverlay {
    private weak var viewer: ViewerController?
    private let header = NSView()
    private let docsButton: NSButton
    static let headerHeight: CGFloat = 28

    /// The pane's content area, in screen coordinates; nil until known.
    var area: NSRect? { didSet { if area != oldValue { place() } } }
    var tabShown = true
    var appShown = true
    /// False while the terminal window is minimised, on another Space or gone.
    var onScreen = true

    /// The pane's documents, for the Docs menu: (title, path).
    var docs: () -> [(String, String)] = { [] }
    var onPickDoc: ((String) -> Void)?
    /// Esc: close and give the keyboard back to the pane.
    var onEscape: (() -> Void)?

    private static let fractionKey = "dockFraction"
    private static let lastFractionKey = "dockFractionLast"
    static var fraction: Double {
        get { DockLayout.clamp(UserDefaults.standard.object(forKey: fractionKey) as? Double ?? 0.5) }
        set { UserDefaults.standard.set(DockLayout.clamp(newValue), forKey: fractionKey) }
    }

    init(_ viewer: ViewerController, label: String?) {
        self.viewer = viewer
        docsButton = NSButton(title: "Docs ▾", target: nil, action: nil)
        super.init(contentRect: NSRect(x: 0, y: 0, width: 600, height: 600),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        delegate = self
        level = Levels.viewer
        collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        isMovable = false
        backgroundColor = Theme.viewerBackground
        hasShadow = true

        let root = NSView()
        root.wantsLayer = true
        root.layer?.backgroundColor = Theme.viewerBackground.cgColor
        root.layer?.borderColor = NSColor(white: 1, alpha: 0.08).cgColor
        root.layer?.borderWidth = 1
        contentView = root

        header.wantsLayer = true
        header.layer?.backgroundColor = Theme.card.cgColor
        let name = (viewer.file as NSString).lastPathComponent
        let title = NSTextField(labelWithString: label.map { "\(name) · \($0)" } ?? name)
        title.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        title.textColor = Theme.text
        title.lineBreakMode = .byTruncatingMiddle
        title.toolTip = viewer.file
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        docsButton.target = self
        docsButton.action = #selector(showDocs)
        let buttons = [docsButton, button("⟳", "Reload (⌘R)", #selector(reloadDocument(_:))),
                       button("⤢", "Full width", #selector(toggleWidth)), button("×", "Close (Esc)", #selector(closeViewer))]
        for b in buttons { style(b) }
        let row = NSStackView(views: [title] + buttons)
        row.spacing = 6
        row.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 8)
        row.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(row)

        let edge = EdgeHandle()
        edge.onDrag = { [weak self] x in self?.dragEdge(toScreenX: x) }
        let web = viewer.web
        for v in [header, web, edge] { v.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(v) }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: Self.headerHeight),
            row.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            row.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            web.topAnchor.constraint(equalTo: header.bottomAnchor),
            web.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            web.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            edge.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            edge.topAnchor.constraint(equalTo: root.topAnchor),
            edge.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            edge.widthAnchor.constraint(equalToConstant: 5),
        ])
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    private func button(_ t: String, _ tip: String, _ action: Selector) -> NSButton {
        let b = NSButton(title: t, target: self, action: action)
        b.toolTip = tip
        return b
    }

    private func style(_ b: NSButton) {
        b.isBordered = false
        b.attributedTitle = NSAttributedString(string: b.title, attributes: [
            .foregroundColor: Theme.dim, .font: NSFont.systemFont(ofSize: 13, weight: .medium)])
        b.setContentHuggingPriority(.required, for: .horizontal)
    }

    // MARK: placement

    /// False when the area leaves no room (then the viewer is hidden rather than left in the wrong place).
    private var placed = false

    private func place() {
        guard let area else { return }
        let f = DockLayout.frame(area: area, fraction: Self.fraction, screen: NSScreen.mostOf(area)?.visibleFrame)
        placed = f.width > 0 && f.height > 0
        if placed, f != frame { setFrame(f, display: true) }
        if !placed { applyVisibility() }
    }

    func applyVisibility() {
        if tabShown && appShown && onScreen && placed { orderFrontRegardless() } else { orderOut(nil) }
    }

    private func dragEdge(toScreenX x: CGFloat) {
        guard var a = area else { return }
        // The same bounds place() uses: the part of the pane on its screen.
        if let screen = NSScreen.mostOf(a)?.visibleFrame { a = a.intersection(screen) }
        guard !a.isNull, a.width > 0 else { return }
        Self.fraction = Double((a.maxX - x) / a.width)
        place()
    }

    @objc private func toggleWidth() {
        let d = UserDefaults.standard
        if Self.fraction >= DockLayout.maxFraction {
            Self.fraction = d.object(forKey: Self.lastFractionKey) as? Double ?? 0.5
        } else {
            d.set(Self.fraction, forKey: Self.lastFractionKey)
            Self.fraction = DockLayout.maxFraction
        }
        place()
    }

    // MARK: actions and keys

    @objc func reloadDocument(_ sender: Any?) { viewer?.reload() }
    @objc private func closeViewer() { close() }

    @objc private func showDocs() {
        let menu = NSMenu()
        let list = docs()
        if list.isEmpty {
            let none = NSMenuItem(title: "No documents yet", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        for (title, path) in list {
            let item = NSMenuItem(title: title, action: #selector(pickDoc(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = path
            item.toolTip = path
            if path == viewer?.file { item.state = .on }
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: docsButton.bounds.maxY + 4), in: docsButton)
    }

    @objc private func pickDoc(_ item: NSMenuItem) {
        if let p = item.representedObject as? String { onPickDoc?(p) }
    }

    /// kaju is usually not the active app here, so its menu never sees these keys.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard mods == .command, let key = event.charactersIgnoringModifiers?.lowercased() else {
            return super.performKeyEquivalent(with: event)
        }
        switch key {
        case "c": return NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: self)
        case "a": return NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: self)
        case "r": viewer?.reload(); return true
        case "w": close(); return true
        default: return super.performKeyEquivalent(with: event)
        }
    }

    override func cancelOperation(_ sender: Any?) { escape() }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { escape() } else { super.keyDown(with: event) }
    }

    private func escape() {
        let back = onEscape
        close()
        back?()
    }

    func windowDidBecomeKey(_ notification: Notification) { viewer?.becameKey() }
    func windowWillClose(_ notification: Notification) { viewer?.closed() }
}

/// The left edge of a docked viewer: drag to change its width.
final class EdgeHandle: NSView {
    var onDrag: ((CGFloat) -> Void)?
    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) {
        guard let w = window else { return }
        onDrag?(w.convertPoint(toScreen: event.locationInWindow).x)
    }
}

/// Keeps a pane's overlays (docked viewer, tray) on its terminal window. Reads the window's bounds in process
/// (CoreGraphics) every quarter second on its own queue, so it never waits behind
/// AppleScript or the iTerm2 helper on kaju's work queue.
final class DockFollower {
    private let queue = DispatchQueue(label: "kaju.dock")
    private var timer: DispatchSourceTimer?
    private var windowID: CGWindowID?
    /// Terminal.app (and tmux in it) knows its window id; iTerm2 is found by the pane's position.
    private var fixedID: CGWindowID?
    private var fixedSeen = false
    private var last: NSRect?
    /// The pane's overlays now; read on the main thread.
    private let overlays: () -> [PaneOverlay]
    private let pid: pid_t
    /// Fetch the content area again, after the window was resized. Called on the main thread.
    private let refreshArea: () -> Void

    init(pid: pid_t, windowID: CGWindowID?, overlays: @escaping () -> [PaneOverlay], refreshArea: @escaping () -> Void) {
        self.overlays = overlays
        self.pid = pid
        fixedID = windowID
        self.windowID = windowID
        self.refreshArea = refreshArea
    }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.25, repeating: 0.25, leeway: .milliseconds(50))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    deinit { timer?.cancel() }

    private func tick() {
        if windowID == nil, fixedID == nil {
            // The terminal window: the front-most one of its app that contains the pane's area.
            let center = DispatchQueue.main.sync { [self] in
                overlays().lazy.compactMap { $0.area }.first.map { NSPoint(x: $0.midX, y: $0.midY) }
            }
            guard let center, let id = System.window(of: pid, containing: center) else { return }
            windowID = id
            last = nil
        }
        guard let id = windowID, let st = System.windowState(id) else {
            // A Terminal.app id that never matched a window: find the window by position instead.
            if fixedID != nil, !fixedSeen { fixedID = nil }
            if fixedID == nil { windowID = nil }
            DispatchQueue.main.async { [weak self] in self?.setOnScreen(false) }
            return
        }
        if id == fixedID { fixedSeen = true }
        let prev = last
        last = st.frame
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let prev, prev != st.frame {
                if prev.size == st.frame.size {
                    let d = NSPoint(x: st.frame.minX - prev.minX, y: st.frame.minY - prev.minY)
                    for p in self.overlays() { p.shift(by: d) }
                } else {
                    self.refreshArea()
                }
            }
            self.setOnScreen(st.onScreen)
        }
    }

    private func setOnScreen(_ on: Bool) {
        for p in overlays() where p.onScreen != on {
            p.onScreen = on
            p.applyVisibility()
        }
    }
}

extension NSScreen {
    /// The screen showing most of a rectangle.
    static func mostOf(_ r: NSRect) -> NSScreen? {
        screens.max { a, b in
            let x = a.frame.intersection(r), y = b.frame.intersection(r)
            return (x.isNull ? 0 : x.width * x.height) < (y.isNull ? 0 : y.width * y.height)
        }
    }
}
