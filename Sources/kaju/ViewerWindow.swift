// Copyright 2026 Sagar Pandey. Licensed under the Apache License 2.0; see LICENSE and NOTICE.
import AppKit
import KajuCore
import WebKit

/// A selection in the viewer, ready for the comment input.
struct DocSelection {
    var text: String
    var lines: LineRange
    var before: String
    var after: String
    /// Where the selection ends, in screen coordinates.
    var anchor: NSPoint
}

/// How a highlight fared after a render: found (with its current lines) or not.
struct HighlightResult {
    var id: UUID
    var found: Bool
    var lines: LineRange?
}

/// One markdown file, rendered with the bundled markdown-it in a web view that
/// cannot load anything from the network. It is bound to one pane (`sessionKey`)
/// and shown docked over that pane, or unbound and shown in its own window.
/// The host window is fixed when the viewer opens.
final class ViewerController: NSObject, WKNavigationDelegate {
    let file: String
    let sessionKey: String?
    let web: WKWebView
    /// The window showing the viewer: a `DockedViewerPanel` when bound, else a `ViewerWindow`.
    private(set) var window: NSWindow!
    var docked: DockedViewerPanel? { window as? DockedViewerPanel }
    private let pageURL: URL
    private var ready = false
    private var scroll: (line: Int?, heading: String?)
    private var stamp: (Date?, Int?) = (nil, nil)
    private var watcher: DispatchSourceFileSystemObject?
    private var fileWatcher: DispatchSourceFileSystemObject?
    private var pendingReload: DispatchWorkItem?
    /// Counts renders, so a slow read that finishes after a newer one is dropped.
    private var generation = 0
    /// The file's modification time at the last render.
    private(set) var mtime: Double?

    var onSelection: ((ViewerController, DocSelection) -> Void)?
    var onNote: ((ViewerController, String, String) -> Void)?
    var onHighlightClick: ((UUID) -> Void)?
    /// Highlight results, with the modification time of the file they were found in.
    var onRendered: ((ViewerController, [HighlightResult], Double?) -> Void)?
    var onClosed: ((ViewerController) -> Void)?
    var onKey: ((ViewerController) -> Void)?
    /// The comments to highlight: those of the bound pane's review on this file.
    var highlights: () -> [Annotation] = { [] }

    static let maxBytes = 5 * 1024 * 1024

    init?(file: String, sessionKey: String?, label: String?, line: Int?, heading: String?) {
        guard let dir = AppDelegate.viewerPage().map({ URL(fileURLWithPath: $0) }),
              FileManager.default.fileExists(atPath: dir.path) else {
            Log.info("viewer page missing from the app bundle")
            return nil
        }
        self.file = file
        self.sessionKey = sessionKey
        pageURL = dir
        scroll = (line, heading)
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        cfg.preferences.isFraudulentWebsiteWarningEnabled = false   // Safe Browsing would use the network
        cfg.preferences.javaScriptCanOpenWindowsAutomatically = false
        web = ViewerWebView(frame: .zero, configuration: cfg)
        web.allowsLinkPreview = false   // a preview would fetch the page
        super.init()
        window = sessionKey == nil ? ViewerWindow(self) : DockedViewerPanel(self, label: label)
        web.navigationDelegate = self
        web.setValue(false, forKey: "drawsBackground")
        cfg.userContentController.add(MessageRelay(self), name: "kaju")
        lockDown(cfg) { [weak self] ok in
            guard let self else { return }
            if ok { self.web.loadFileURL(self.pageURL, allowingReadAccessTo: self.pageURL.deletingLastPathComponent()) }
            else { Log.info("viewer: could not compile the content rules; not loading") }
        }
        watch()
    }

    /// Block every load outside the bundled viewer folder, before the first load.
    private func lockDown(_ cfg: WKWebViewConfiguration, then: @escaping (Bool) -> Void) {
        let folder = pageURL.deletingLastPathComponent().absoluteString
        let escaped = NSRegularExpression.escapedPattern(for: folder)
        let rules: [[String: Any]] = [
            ["trigger": ["url-filter": ".*"], "action": ["type": "block"]],
            ["trigger": ["url-filter": "^" + escaped], "action": ["type": "ignore-previous-rules"]],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: rules), let json = String(data: data, encoding: .utf8) else {
            then(false); return
        }
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "kaju-viewer", encodedContentRuleList: json) { list, error in
            DispatchQueue.main.async {
                guard let list, error == nil else { then(false); return }
                cfg.userContentController.add(list)
                then(true)
            }
        }
    }

    /// Scroll, for a second open of the same file.
    func scroll(line: Int?, heading: String?) {
        guard line != nil || heading != nil else { return }
        scroll = (line, heading)
        render(keepScroll: false)
    }

    // MARK: navigation: only the bundled page

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.request.url == pageURL ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        ready = true
        render(keepScroll: false)
    }

    /// The page's process crashed: load it again rather than leave a blank window.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        ready = false
        web.loadFileURL(pageURL, allowingReadAccessTo: pageURL.deletingLastPathComponent())
    }

    // MARK: rendering

    func reload() { render(keepScroll: true) }

    /// Re-apply highlights after the review changed.
    func refreshHighlights() {
        guard ready else { return }
        let mtime = self.mtime   // the page shows the last rendered file; scripts run in order
        web.callAsyncJavaScript("return kajuHighlights(list)", arguments: ["list": highlightList()], in: nil, in: .page) { [weak self] r in
            self?.reportRender(r, mtime: mtime)
        }
    }

    func focus(_ id: UUID) {
        guard ready else { return }
        web.callAsyncJavaScript("kajuFocus(id)", arguments: ["id": id.uuidString], in: nil, in: .page)
    }

    /// Ask the page for its selection (⌃⌥K while the viewer is in front).
    func requestSelection() {
        guard ready else { return }
        web.callAsyncJavaScript("return kajuSelection()", arguments: [:], in: nil, in: .page) { [weak self] r in
            if case .success(let v) = r, let d = v as? [String: Any] { self?.selection(d) }
        }
    }

    private func highlightList() -> [[String: Any]] {
        highlights().map { a in
            ["id": a.id.uuidString, "quote": a.quote, "first": a.lines?.first ?? 0, "last": a.lines?.last ?? 0,
             "before": a.before, "after": a.after]
        }
    }

    private func render(keepScroll: Bool) {
        guard ready else { return }
        let path = file
        generation += 1
        let gen = generation
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let attrs = try? FileManager.default.attributesOfItem(atPath: path)
            let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
            let date = attrs?[.modificationDate] as? Date
            let text: String? = size <= Self.maxBytes && DocPath.isRegularFile(path)
                ? (try? String(contentsOfFile: path, encoding: .utf8)) : nil
            let resolvable = text.map { NoteResolver.shared.resolvableTargets(in: $0, file: path) } ?? []
            DispatchQueue.main.async {
                guard let self, gen == self.generation else { return }
                guard let text else {
                    let why = size > Self.maxBytes ? "This file is too large to show (over 5 MB)."
                                                   : "This file was deleted, moved or cannot be read. Showing the last version."
                    self.web.callAsyncJavaScript("kajuBanner(t)", arguments: ["t": why], in: nil, in: .page)
                    return
                }
                self.stamp = (date, size)
                let mtime = date?.timeIntervalSince1970
                self.mtime = mtime
                // The list is read now, not before the file read, so a review change made meanwhile is kept.
                var opts: [String: Any] = ["resolvable": resolvable, "highlights": self.highlightList(), "keepScroll": keepScroll]
                if !keepScroll {
                    if let h = self.scroll.heading { opts["heading"] = h }
                    if let l = self.scroll.line { opts["line"] = l }
                }
                self.web.callAsyncJavaScript("kajuBanner(''); return kajuRender(source, opts)",
                                             arguments: ["source": text, "opts": opts], in: nil, in: .page) { [weak self] r in
                    self?.reportRender(r, mtime: mtime)
                }
            }
        }
    }

    private func reportRender(_ r: Result<Any, Error>, mtime: Double?) {
        guard case .success(let v) = r, let rows = v as? [[String: Any]] else { return }
        let results: [HighlightResult] = rows.compactMap { d in
            guard let s = d["id"] as? String, let id = UUID(uuidString: s) else { return nil }
            let found = d["found"] as? Bool ?? false
            let first = (d["first"] as? NSNumber)?.intValue ?? 0, last = (d["last"] as? NSNumber)?.intValue ?? 0
            return HighlightResult(id: id, found: found, lines: found && first > 0 ? LineRange(first, max(first, last)) : nil)
        }
        onRendered?(self, results, mtime)
    }

    // MARK: messages from the page

    fileprivate func receive(_ body: Any) {
        guard let d = body as? [String: Any], let type = d["type"] as? String else { return }
        switch type {
        case "selection":
            selection(d)
        case "link":
            if let s = d["url"] as? String, let url = URL(string: s), ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                NSWorkspace.shared.open(url)
            }
        case "note":
            if let t = d["target"] as? String { onNote?(self, t, d["heading"] as? String ?? "") }
        case "highlight":
            if let s = d["id"] as? String, let id = UUID(uuidString: s) { onHighlightClick?(id) }
        default:
            break
        }
    }

    private func selection(_ d: [String: Any]) {
        guard let text = d["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let first = (d["first"] as? NSNumber)?.intValue, let last = (d["last"] as? NSNumber)?.intValue, first > 0 else { return }
        guard sessionKey != nil else {
            web.callAsyncJavaScript("kajuBanner(t)", arguments: [
                "t": "This viewer is not linked to a Claude Code session. Select the path in that session's terminal and press ⌃⌥O to comment.",
            ], in: nil, in: .page)
            return
        }
        let num = { (k: String) in CGFloat((d[k] as? NSNumber)?.doubleValue ?? 0) }
        let inView = NSRect(x: num("x"), y: num("y"), width: num("w"), height: num("h"))   // web view is flipped
        let onScreen = window.convertToScreen(web.convert(inView, to: nil))
        var anchor = NSPoint(x: onScreen.minX, y: onScreen.minY)
        // An empty or off-screen rectangle (selection scrolled away): open at the mouse pointer.
        if inView.isEmpty || !NSScreen.screens.contains(where: { $0.frame.contains(anchor) }) { anchor = NSEvent.mouseLocation }
        onSelection?(self, DocSelection(text: text, lines: LineRange(first, max(first, last)),
                                        before: d["before"] as? String ?? "", after: d["after"] as? String ?? "",
                                        anchor: anchor))
    }

    // MARK: reload when the file changes

    /// Watch the folder, since saving often replaces the file, which would end a watch on the file itself.
    private func watch() {
        let dir = (file as NSString).deletingLastPathComponent
        let fd = Darwin.open(dir, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete, .extend],
                                                            queue: .main)
        src.setEventHandler { [weak self] in self?.fileMayHaveChanged() }
        src.setCancelHandler { Darwin.close(fd) }
        src.resume()
        watcher = src
        watchFile()
    }

    /// Also watch the file, since an editor that writes in place changes nothing in the folder.
    /// Attached again when the file is replaced, moved or deleted.
    private func watchFile() {
        fileWatcher?.cancel()
        fileWatcher = nil
        let fd = Darwin.open(file, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .rename, .delete],
                                                            queue: .main)
        src.setEventHandler { [weak self, weak src] in
            guard let self else { return }
            if let e = src?.data, !e.intersection([.rename, .delete]).isEmpty { self.watchFile() }
            self.fileMayHaveChanged()
        }
        src.setCancelHandler { Darwin.close(fd) }
        src.resume()
        fileWatcher = src
    }

    private func fileMayHaveChanged() {
        pendingReload?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.fileWatcher == nil { self.watchFile() }   // the file came back after a replace
            let attrs = try? FileManager.default.attributesOfItem(atPath: self.file)
            let now = (attrs?[.modificationDate] as? Date, (attrs?[.size] as? NSNumber)?.intValue)
            if now.0 != self.stamp.0 || now.1 != self.stamp.1 { self.render(keepScroll: true) }
        }
        pendingReload = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    /// Called by the host window.
    func becameKey() { onKey?(self) }

    /// Called by the host window as it closes.
    func closed() {
        watcher?.cancel()
        watcher = nil
        fileWatcher?.cancel()
        fileWatcher = nil
        pendingReload?.cancel()
        web.configuration.userContentController.removeScriptMessageHandler(forName: "kaju")
        onClosed?(self)
    }
}

/// The window of an unbound viewer: a normal titled window.
final class ViewerWindow: NSWindow, NSWindowDelegate {
    private weak var viewer: ViewerController?

    init(_ viewer: ViewerController) {
        self.viewer = viewer
        super.init(contentRect: NSRect(x: 0, y: 0, width: 860, height: 900),
                   styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        delegate = self
        let name = (viewer.file as NSString).lastPathComponent
        title = "\(name) · not linked to a Claude Code session"
        representedURL = URL(fileURLWithPath: viewer.file)
        contentView = viewer.web
        backgroundColor = Theme.viewerBackground
    }

    func show(cascadeFrom other: NSWindow?) {
        if let other { setFrameTopLeftPoint(other.cascadeTopLeft(from: NSPoint(x: other.frame.minX, y: other.frame.maxY))) }
        else { center() }
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
    }

    func bringForward() {
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
    }

    @objc func reloadDocument(_ sender: Any?) { viewer?.reload() }
    func windowDidBecomeKey(_ notification: Notification) { viewer?.becameKey() }
    func windowWillClose(_ notification: Notification) { viewer?.closed() }
}

/// The viewer's web view: its right-click menu offers only Copy and Look Up, so no
/// "Open Link" or "Download Linked File" can load anything outside the click handler.
private final class ViewerWebView: WKWebView {
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        let keep: Set<String> = ["WKMenuItemIdentifierCopy", "WKMenuItemIdentifierLookUp"]
        for item in menu.items where !keep.contains(item.identifier?.rawValue ?? "") { menu.removeItem(item) }
        super.willOpenMenu(menu, with: event)
    }
}

/// Keeps the web view's reference to the window weak.
private final class MessageRelay: NSObject, WKScriptMessageHandler {
    weak var viewer: ViewerController?
    init(_ v: ViewerController) { viewer = v }
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) { viewer?.receive(m.body) }
}

/// Resolves `[[links]]` against the vault's note index, built off the main thread.
final class NoteResolver {
    static let shared = NoteResolver()
    private let lock = NSLock()
    private var cache: [String: NoteIndex] = [:]

    private func isDirectory(_ p: String) -> Bool {
        var d: ObjCBool = false
        return FileManager.default.fileExists(atPath: p, isDirectory: &d) && d.boolValue
    }

    /// Lower-cased targets in `text` that name a note in the file's vault. Rebuilds the vault's index.
    func resolvableTargets(in text: String, file: String) -> [String] {
        let root = NoteIndex.vaultRoot(forFile: file, isDirectory: isDirectory)
        let targets = Self.targets(in: text)
        guard !targets.isEmpty else { return [] }
        let index = NoteIndex.build(root: root)
        lock.lock(); cache[root] = index; lock.unlock()
        let from = Self.relative(DocPath.realPath(file), root: root)
        return targets.filter { NoteLink.resolve($0, from: from, index: index.paths) != nil }.map { $0.lowercased() }
    }

    /// The real path of the note a `[[link]]` names, from the file's vault; checked again on disk.
    func open(_ target: String, from file: String) -> String? {
        let root = NoteIndex.vaultRoot(forFile: file, isDirectory: isDirectory)
        lock.lock(); var index = cache[root]; lock.unlock()
        if index == nil {
            index = NoteIndex.build(root: root)
            lock.lock(); cache[root] = index; lock.unlock()
        }
        guard let rel = NoteLink.resolve(target, from: Self.relative(DocPath.realPath(file), root: root), index: index!.paths) else {
            return nil
        }
        return NoteIndex.open(rel, root: root)
    }

    static func targets(in text: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: #"(?<!!)\[\[([^\[\]\n]+)\]\]"#) else { return [] }
        let ns = text as NSString
        let found = re.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap {
            NoteLink(ns.substring(with: $0.range(at: 1)))?.target
        }
        return Array(Set(found))
    }

    static func relative(_ real: String, root: String) -> String {
        real.hasPrefix(root + "/") ? String(real.dropFirst(root.count + 1)) : (real as NSString).lastPathComponent
    }
}
