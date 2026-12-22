// Copyright 2026 Sagar Pandey. Licensed under the Apache License 2.0; see LICENSE and NOTICE.
import AppKit
import KajuCore
import Security

/// One pane kaju is working with: its open comment input and/or review panel.
final class PaneSession {
    var target: Target
    var adapter: TerminalAdapter
    var input: CommentInput?
    var panel: ReviewPanel?
    /// True while the review panel is being opened (its frame is fetched off the main thread).
    var panelPending = false
    /// The markdown viewer docked over this pane (one at most) and what keeps it on the terminal.
    var docked: ViewerController?
    var follower: DockFollower?
    /// A content-area fetch is running; the last full check of the area.
    var areaPending = false
    var areaDirty = false
    var areaCheckedAt = Date.distantPast
    /// The document the open comment input quotes from, if it came from a viewer.
    var inputDoc: DocContext?
    /// The pane's documents (from the hook and the screen) and their tray.
    var docs = DocList()
    var tray: DocTrayPanel?
    /// Claude Code's folder, for showing documents relative to it.
    var cwd: String?
    /// Last time Claude Code was seen in front of the pane, and the last check.
    var claudeSeenAt = Date()
    var liveCheckedAt = Date.distantPast
    var livePending = false

    init(target: Target, adapter: TerminalAdapter) {
        self.target = target
        self.adapter = adapter
    }
    var isEmpty: Bool { input == nil && panel == nil && !panelPending && docked == nil && docs.items.isEmpty && docs.dismissed.isEmpty }
    var overlays: [PaneOverlay] { [docked?.docked, tray].compactMap { $0 } }
}

/// Where a comment from the viewer points.
struct DocContext {
    var file: String
    var lines: LineRange
    var before: String
    var after: String
    var mtime: Double?
    weak var viewer: ViewerController?
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var config = Config.load()
    private let store = ReviewStore.standard
    private let clipboard = ClipboardMonitor()
    private var hotkey: HotkeyManager!
    private var hotkeyOK = false
    private var openHotkeyOK = false
    private var viewers: [ViewerController] = []
    /// The viewer last in front, so its pane's input and panel stay shown while you type a comment.
    private weak var lastViewer: ViewerController?
    private let openServer = OpenServer()
    private var watcher: ScreenWatcher!
    /// `kaju track` paths waiting for their pane lookup, and recent lookups per tty.
    private var trackQueue = TrackQueue()
    private var trackPanes: [String: (pane: (TerminalAdapter, Target), at: Date)] = [:]
    /// Pane lookups for `kaju track`, so they never wait behind the work queue's AppleScript.
    private let trackLookup = DispatchQueue(label: "kaju.track")
    private var statusItem: NSStatusItem!
    private var iterm: ITerm2Adapter?
    private var terminalApp: TerminalAppAdapter!
    private var generic: GenericAdapter!
    /// Resolved from the running cmux.app each time, so it follows where cmux lives and when it started.
    private var cmux: CmuxAdapter? {
        let app = NSRunningApplication.runningApplications(withBundleIdentifier: Cmux.bundleID).first
        return Cmux.locate(appURL: app?.bundleURL).map { CmuxAdapter(cmux: Cmux(path: $0)) }
    }
    private var tmux: Tmux?
    private var sessions: [String: PaneSession] = [:]
    private var visibilityTimer: Timer?
    private let work = DispatchQueue(label: "kaju.work")

    func applicationDidFinishLaunching(_ n: Notification) {
        resetPermissionsIfNewBuild()
        installEditMenu()
        terminalApp = TerminalAppAdapter(clipboard: clipboard)
        generic = GenericAdapter(clipboard: clipboard)
        if let path = Tmux.locate(configured: config.tmuxPath) {
            tmux = Tmux(path: path, socket: config.tmuxSocket)
        }
        if let script = Self.resource("kaju_iterm2_helper.py") {
            let it = ITerm2Adapter(python: Self.pythonPath(), script: script)
            it.onMenu = { [weak self] sid in self?.trigger(iTermSession: sid) }
            it.onReady = { [weak self] in self?.restoreReviews(onlyITerm: true) }
            iterm = it
        }
        hotkey = HotkeyManager()
        registerHotkey()
        Log.info("kaju started; hotkey \(hotkeyDisplay) \(hotkeyOK ? "registered" : "UNAVAILABLE"); tmux \(tmux?.path ?? "not found")")
        setUpStatusItem()
        openServer.handleOpen = { [weak self] req, caller in self?.openRequest(req, caller: caller) ?? "error: kaju is quitting" }
        openServer.handleTrack = { [weak self] req, caller in
            DispatchQueue.main.async { self?.trackRequest(req, caller: caller) }
        }
        openServer.start()
        watcher = ScreenWatcher(iterm: { [weak self] in self?.iterm }, terminalApp: terminalApp, tmux: { [weak self] in self?.tmux })
        watcher.onFound = { [weak self] f in self?.addDocs(f.paths, .mentioned, adapter: f.adapter, target: f.target, cwd: f.cwd) }
        visibilityTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in self?.updateVisibility() }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(appActivated(_:)),
                                                          name: NSWorkspace.didActivateApplicationNotification, object: nil)
        // Reopen saved reviews; iTerm2 ones are restored again when its helper is ready.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.restoreReviews(onlyITerm: false) }
    }

    // MARK: resources

    static func resource(_ name: String) -> String? {
        if let dir = ProcessInfo.processInfo.environment["KAJU_RESOURCES"] {
            return (dir as NSString).appendingPathComponent(name)
        }
        return Bundle.main.path(forResource: (name as NSString).deletingPathExtension,
                                ofType: (name as NSString).pathExtension)
    }

    /// The viewer's page, `viewer/index.html` in the resources.
    static func viewerPage() -> String? {
        if let dir = ProcessInfo.processInfo.environment["KAJU_RESOURCES"] {
            return (dir as NSString).appendingPathComponent("viewer/index.html")
        }
        return Bundle.main.path(forResource: "index", ofType: "html", inDirectory: "viewer")
    }

    /// Python with the `iterm2` package: $KAJU_PYTHON, the path written at build
    /// time (Resources/python-path), or kaju's own venv.
    static func pythonPath() -> String? {
        if let p = ProcessInfo.processInfo.environment["KAJU_PYTHON"] { return p }
        if let f = resource("python-path"), let p = try? String(contentsOfFile: f, encoding: .utf8) {
            return p.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let venv = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("kaju/venv/bin/python").path
        return FileManager.default.isExecutableFile(atPath: venv) ? venv : nil
    }

    // MARK: hotkey and menu

    /// Text fields get ⌘V, ⌘C, ⌘X, ⌘A and ⌘Z only through an Edit menu, so kaju
    /// installs one. It is shown only while a markdown viewer is open (kaju then
    /// has a Dock icon and a menu bar), along with ⌘R and ⌘W for the viewer.
    private func installEditMenu() {
        let appMenu = NSMenu(title: "kaju")
        appMenu.addItem(withTitle: "Hide kaju", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let file = NSMenu(title: "File")
        file.addItem(withTitle: "Reload", action: #selector(ViewerWindow.reloadDocument(_:)), keyEquivalent: "r")
        file.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let main = NSMenu()
        for sub in [appMenu, file, edit] {
            let item = NSMenuItem()
            item.submenu = sub
            main.addItem(item)
        }
        NSApp.mainMenu = main
    }

    private func registerHotkey() {
        hotkey.unregisterAll()
        hotkeyOK = Hotkey(config.hotkey).map { hotkey.register($0, id: 1) { [weak self] in self?.trigger() } } ?? false
        openHotkeyOK = Hotkey(config.openHotkey).map { hotkey.register($0, id: 2) { [weak self] in self?.triggerOpen() } } ?? false
    }

    private var hotkeyDisplay: String { Hotkey(config.hotkey)?.display ?? config.hotkey }
    private var openHotkeyDisplay: String { Hotkey(config.openHotkey)?.display ?? config.openHotkey }

    private func setUpStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = Theme.earsImage(size: NSSize(width: 18, height: 18), template: true)
        statusItem.button?.toolTip = "kaju"
        rebuildMenu()
    }

    private func rebuildMenu() {
        let m = NSMenu()
        m.delegate = self
        fill(m)
        statusItem.menu = m
    }

    /// Menu contents; rebuilt each time the menu opens so warnings are current.
    private func fill(_ m: NSMenu) {
        m.removeAllItems()
        let comment = NSMenuItem(title: "Comment on selection (\(hotkeyDisplay))", action: #selector(menuComment), keyEquivalent: "")
        comment.target = self
        m.addItem(comment)
        for w in warnings() {
            let item = NSMenuItem(title: "⚠︎ " + w, action: nil, keyEquivalent: "")
            item.isEnabled = false
            m.addItem(item)
        }
        let watch = item("Watch terminal for documents", #selector(toggleWatch))
        watch.state = config.watchScreen ? .on : .off
        m.addItem(watch)
        m.addItem(.separator())
        m.addItem(item("Open Accessibility settings…", #selector(openAccessibility)))
        m.addItem(item("Reset permissions (after an upgrade)", #selector(resetPermissions)))
        m.addItem(item("Open config file", #selector(openConfig)))
        m.addItem(item("Reload config", #selector(reloadConfig)))
        m.addItem(.separator())
        m.addItem(item("About kaju", #selector(about)))
        m.addItem(NSMenuItem(title: "Quit kaju", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
        i.target = self
        return i
    }

    private func warnings() -> [String] {
        var w: [String] = []
        if !hotkeyOK { w.append("Hotkey \(hotkeyDisplay) is unavailable (in use, or invalid in config)") }
        if !openHotkeyOK { w.append("Hotkey \(openHotkeyDisplay) is unavailable (in use, or invalid in config)") }
        if let p = iterm?.problem, ITerm2Adapter.iTermRunning { w.append(p) }
        return w
    }

    @objc private func toggleWatch() {
        config.watchScreen.toggle()
        watcher.invalidate()
        config.save()
        Log.info("screen watching \(config.watchScreen ? "on" : "off")")
    }

    @objc private func menuComment() {
        // The menu took focus from the terminal; give it back, then trigger.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.trigger() }
    }

    @objc private func openAccessibility() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    /// Clear kaju's own Accessibility and Automation entries. True if both were reset.
    private func resetOwnPermissions() -> Bool {
        let id = Bundle.main.bundleIdentifier ?? "io.github.aigeano.kaju"
        let a = Shell.system.run("/usr/bin/tccutil", ["reset", "Accessibility", id]) != nil
        let b = Shell.system.run("/usr/bin/tccutil", ["reset", "AppleEvents", id]) != nil
        return a && b
    }

    /// Each build is signed ad hoc, so an upgrade changes kaju's signature and macOS
    /// keeps approvals that no longer match it (shown as allowed, but not working).
    /// On the first launch of a new build, reset them once so macOS asks again.
    /// Homebrew cannot do this at install time: its sandbox blocks tccutil.
    private func resetPermissionsIfNewBuild() {
        // Only the app bundle: a bare `swift run` binary is signed ad hoc too, and
        // would otherwise reset the installed app's approvals on every dev build.
        guard Bundle.main.bundleURL.pathExtension == "app", Bundle.main.bundleIdentifier != nil,
              let build = Self.signatureHash() else { return }
        let key = "lastBuildSignature"
        guard UserDefaults.standard.string(forKey: key) != build else { return }
        // One attempt per build, whatever the result: retrying on later launches could
        // wipe approvals the user has just given. "Reset permissions" stays as the fallback.
        UserDefaults.standard.set(build, forKey: key)
        let ok = resetOwnPermissions()
        Log.info("new build: permissions reset \(ok ? "done" : "incomplete; use Reset permissions in the menu if kaju cannot type")")
    }

    /// The code directory hash of kaju's own signature, or nil if unsigned.
    private static func signatureHash() -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any],
              let hash = dict[kSecCodeInfoUnique as String] as? Data else { return nil }
        return hash.map { String(format: "%02x", $0) }.joined()
    }

    @objc private func resetPermissions() {
        let ok = resetOwnPermissions()
        alert(ok ? "Permissions reset" : "Could not reset every permission",
              "macOS will ask again the next time kaju needs Accessibility or Automation. After an upgrade, the old entries no longer match the new build, so this reset is needed once.")
    }

    @objc private func openConfig() {
        _ = Config.load()
        NSWorkspace.shared.open(Config.standardURL)
    }

    @objc private func reloadConfig() {
        config = Config.load()
        registerHotkey()
        if let path = Tmux.locate(configured: config.tmuxPath) { tmux = Tmux(path: path, socket: config.tmuxSocket) }
        rebuildMenu()
    }

    @objc private func about() {
        alert("kaju", """
        Annotate, comment and collaborate with Claude Code.

        Named after a ginger cat who appears to run on a single brain cell but is exceptionally good at one thing: eating. kaju is similar: it does not do much, but it is very good at commenting on Claude Code output.

        https://github.com/aigeano/kaju
        """)
    }

    private func alert(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.icon = NSApp.applicationIconImage
        a.runModal()
    }

    // MARK: trigger

    /// Hotkey or "Comment with kaju" in iTerm2: open the input for the front pane.
    func trigger(iTermSession: String? = nil) {
        guard let front = NSWorkspace.shared.frontmostApplication else { return }
        // kaju itself in front means its input already has the keyboard. An open input
        // that lost focus to the terminal is reached below (session exists → focus(quote:)).
        if front.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            // In a markdown viewer, comment on its selection.
            viewers.first { $0.window.isKeyWindow }?.requestSelection()
            return
        }
        // A docked viewer is key while the terminal stays the active app.
        if let v = viewers.first(where: { $0.docked?.isKeyWindow == true }) {
            v.requestSelection()
            return
        }
        let bundle = front.bundleIdentifier ?? ""
        work.async { [self] in
            guard let (adapter, target) = resolveTarget(app: front, bundle: bundle, iTermSession: iTermSession) else {
                DispatchQueue.main.async {
                    if !self.generic.bundleIDs.contains(bundle) {
                        self.alert("kaju works in terminal apps", "Select some Claude Code output in a terminal, then press \(self.hotkeyDisplay).")
                    }
                }
                return
            }
            let selection = captureSelection(adapter: adapter, target: target)
            Log.info("comment input for \(adapter.name) \(target.key); selection \(selection.isEmpty ? "none" : "\(selection.count) chars")")
            let anchor = selection.isEmpty ? nil : adapter.selectionAnchor(target, clipboard: selection)
            DispatchQueue.main.async { self.openInput(adapter: adapter, target: target, quote: selection, anchor: anchor) }
        }
    }

    /// The adapter for the front app, wrapped by tmux when a tmux client is attached on its tty.
    private func resolveTarget(app: NSRunningApplication, bundle: String, iTermSession: String?) -> (TerminalAdapter, Target)? {
        var host: (TerminalAdapter, Target)?
        if bundle == ITerm2Adapter.bundleID, let it = iterm, it.available {
            if let sid = iTermSession, let t = it.target(session: sid) { host = (it, t) }
            else if let t = it.target(app: app) { host = (it, t) }
        } else if terminalApp.bundleIDs.contains(bundle) {
            guard let t = terminalApp.target(app: app) else {
                // Never fall back silently to paste-only for Terminal: say what is missing.
                let why = terminalApp.problem ?? "Terminal did not answer."
                Log.info("Terminal.app target unavailable: \(why)")
                DispatchQueue.main.async { self.alert("kaju cannot reach Terminal", why) }
                return nil
            }
            host = (terminalApp, t)
        } else if bundle == Cmux.bundleID, let c = cmux, let t = c.target(app: app) {
            host = (c, t)  // falls back to the basic tier if the cmux CLI did not answer
        }
        if let (a, t) = host {
            if let wrapped = TmuxAdapter.wrap(a, t, tmux: tmux) { return wrapped }
            return host
        }
        // Basic tier for any other known terminal (and as a fallback for iTerm2 without its helper).
        guard generic.bundleIDs.contains(bundle), let t = generic.target(app: app) else { return nil }
        return (generic, t)
    }

    /// The selection, read from the clipboard (Claude Code copies on select),
    /// accepted only if it is fresh; empty means a general comment.
    private func captureSelection(adapter: TerminalAdapter, target: Target) -> String {
        let (text, concealed, count, last) = DispatchQueue.main.sync {
            (clipboard.text ?? "", clipboard.isConcealed, clipboard.changeCount, clipboard.lastChange)
        }
        if text.isEmpty || concealed { return "" }
        // A comment kaju itself copied (after a refusal) is never quoted back.
        if ClipboardPolicy.isOwnWrite(last: last, currentCount: count) { return "" }
        if let visible = adapter.visibleText(target) {
            return ClipboardPolicy.acceptVisible(clipboard: text, visibleText: visible, concealed: concealed) ? text : ""
        }
        let ok = ClipboardPolicy.acceptGeneric(last: last, currentCount: count, now: Date(),
                                               window: config.clipboardWindowSeconds, terminalBundles: generic.bundleIDs)
        return ok ? text : ""
    }

    // MARK: input and reviews

    private func session(for adapter: TerminalAdapter, _ target: Target) -> PaneSession {
        if let s = sessions[target.key] {
            s.target = target
            s.adapter = adapter  // e.g. a tmux pane reached from another host tab
            return s
        }
        let s = PaneSession(target: target, adapter: adapter)
        sessions[target.key] = s
        // A review saved earlier for this pane (for example before a restart) comes back here.
        if let saved = store.load(key: target.key), !saved.items.isEmpty { ensurePanel(s, items: saved.items) {} }
        return s
    }

    private func openInput(adapter: TerminalAdapter, target: Target, quote: String, anchor: NSPoint?, doc: DocContext? = nil) {
        let s = session(for: adapter, target)
        if let input = s.input {  // already open here: give it the new quote
            if !quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { s.inputDoc = doc }
            input.focus(quote: quote)
            return
        }
        s.inputDoc = doc
        let input = CommentInput(anchor: anchor, quote: quote, pending: s.panel?.items.count ?? 0, tags: config.tags) { [weak self, weak s] result in
            guard let self, let s else { return }
            s.input = nil
            self.finishInput(s, result)
        }
        s.input = input
        input.show()
    }

    private func finishInput(_ s: PaneSession, _ result: CommentInput.Result?) {
        defer { cleanUp(s) }
        let doc = s.inputDoc
        s.inputDoc = nil
        guard let r = result else { returnFocus(s, viewer: doc?.viewer); return }  // Esc
        var a = Annotation(quote: r.quote.trimmingCharacters(in: .whitespacesAndNewlines), comment: r.comment, tag: r.tag)
        if let d = doc, !a.quote.isEmpty {
            a.file = d.file
            a.lines = d.lines
            a.before = d.before
            a.after = d.after
            a.confirmedAt = d.mtime
        }
        switch r.action {
        case .send:
            let changed = s.panel?.changed.contains(a.id) == true
            deliver({ cwd in Message.single(a, cwd: cwd, stale: Self.isStale(a, changed: changed)) }, needsCwd: a.file != nil, to: s, keepOnFailure: nil)
        case .add:
            ensurePanel(s, items: []) { [weak self, weak s] in
                guard let self, let s else { return }
                s.panel?.add(a)
                self.returnFocus(s, viewer: doc?.viewer)
            }
        case .addAndSend:
            if s.panel == nil {  // no review yet: behaves like a plain send
                deliver({ cwd in Message.single(a, cwd: cwd, stale: Self.isStale(a, changed: false)) }, needsCwd: a.file != nil, to: s, keepOnFailure: nil)
            } else {
                if !a.comment.isEmpty { s.panel?.add(a) }
                sendReview(s)
            }
        }
    }

    /// Open the review panel if needed (the window frame is fetched off the main
    /// thread, since it can take an AppleScript or helper round trip), then run `then`.
    private func ensurePanel(_ s: PaneSession, items: [Annotation], then: @escaping () -> Void) {
        if s.panel != nil { then(); return }
        s.panelPending = true  // keeps the session registered until the panel exists
        let (a, t) = (s.adapter, s.target)
        work.async { [weak self] in
            let frame = a.windowFrame(t)
            DispatchQueue.main.async {
                guard let self else { return }
                s.panelPending = false
                if s.panel == nil { self.openPanel(s, items: items, host: frame) }
                then()
            }
        }
    }

    private func openPanel(_ s: PaneSession, items captured: [Annotation], host frame: NSRect?) {
        // The saved file is the source of truth: it may have gained comments (a merged
        // restore) between the request to open the panel and now.
        let items = store.load(key: s.target.key)?.items ?? captured
        let host = frame ?? NSScreen.main?.visibleFrame ?? .zero
        let cascade = sessions.values.filter { $0.panel != nil }.count
        let p = ReviewPanel(host: host, label: s.target.label, items: items, cascade: cascade)
        p.onChange = { [weak self, weak s] items in
            guard let self, let s else { return }
            try? self.store.save(ReviewFile(key: s.target.key, label: s.target.label, items: items))
            s.input?.setPending(items.count)
            s.docked?.refreshHighlights()
        }
        p.onReveal = { [weak s] id in s?.docked?.focus(id) }
        p.onSend = { [weak self, weak s] _ in if let self, let s { self.sendReview(s) } }
        p.onDiscard = { [weak self, weak s] in
            guard let self, let s else { return }
            self.store.delete(key: s.target.key)
            s.panel?.close()
            s.panel = nil
            s.input?.setPending(0)
            s.docked?.refreshHighlights()
            self.cleanUp(s)
        }
        p.onEditingEnded = { [weak self, weak s] in if let self, let s { self.returnFocus(s) } }
        s.panel = p
        try? store.save(ReviewFile(key: s.target.key, label: s.target.label, items: items))
        s.input?.setPending(items.count)
        s.docked?.refreshHighlights()
    }

    private func sendReview(_ s: PaneSession) {
        guard let p = s.panel, !p.items.isEmpty, !p.sending else { return }  // never twice
        let items = p.items
        let sent = Set(items.map(\.id))
        p.setSending(true)
        let changed = p.changed
        deliver({ cwd in Message.review(items, cwd: cwd, stale: { Self.isStale($0, changed: changed.contains($0.id)) }) }, needsCwd: items.contains { $0.file != nil }, to: s) { [weak self, weak s] ok in
            guard let self, let s, let p = s.panel else { return }
            p.setSending(false)
            guard ok else { return }  // on failure the review stays open
            p.removeSent(sent)   // comments added while sending stay in the panel
            if p.items.isEmpty {
                self.store.delete(key: s.target.key)
                p.close()
                s.panel = nil
                s.input?.setPending(0)
                s.docked?.refreshHighlights()
                self.cleanUp(s)
            }
        }
    }

    private func cleanUp(_ s: PaneSession) {
        if s.isEmpty { sessions[s.target.key] = nil }
    }

    private func returnFocus(_ s: PaneSession, viewer: ViewerController? = nil) {
        if let v = viewer, v.window.isVisible {
            if let w = v.window as? ViewerWindow { w.bringForward() } else { v.window.makeKey() }   // docked: no activation
            return
        }
        let (a, t) = (s.adapter, s.target)
        work.async { a.activate(t) }
    }

    // MARK: markdown viewer

    /// ⌃⌥O: open the markdown file whose path is selected in the front pane.
    func triggerOpen() {
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        let bundle = front.bundleIdentifier ?? ""
        work.async { [self] in
            guard let (adapter, target) = resolveTarget(app: front, bundle: bundle, iTermSession: nil) else {
                DispatchQueue.main.async {
                    self.alert("kaju works in terminal apps", "Select a markdown file path in Claude Code's output, then press \(self.openHotkeyDisplay).")
                }
                return
            }
            let selection = captureSelection(adapter: adapter, target: target)
            guard let c = DocPath.clean(selection) else {
                DispatchQueue.main.async {
                    self.alert("No path selected", "Select a markdown file path in Claude Code's output, then press \(self.openHotkeyDisplay).")
                }
                return
            }
            let cwd = target.tty.flatMap { WorkingDirectory.of(tty: $0) }
            let git = cwd.flatMap { WorkingDirectory.gitRoot(from: $0) }
            let result = DocPath.resolve(c.path, cwd: cwd, gitRoot: git, isFile: DocPath.isRegularFile)
            Log.info("open for \(adapter.name) \(target.key): \(result.map { _ in "found" })")
            DispatchQueue.main.async {
                switch result {
                case .success(let path):
                    self.openViewer(path, line: c.line, heading: nil, bind: (adapter, target))
                case .failure(.notMarkdown):
                    self.alert("kaju opens markdown files", "“\(c.path)” is not a .md or .markdown file.")
                case .failure(.notFound):
                    self.alert("File not found", "kaju could not find “\(c.path)” in Claude Code's folder or its git repository.")
                case .failure(.relativeWithoutDirectory):
                    self.alert("Use a full path here", "kaju cannot see this terminal's working folder, so only full paths (or ~/...) work in it.")
                }
            }
        }
    }

    /// Open (or bring back) a viewer for a file: docked over its pane when bound, else in its own window.
    func openViewer(_ path: String, line: Int?, heading: String?, bind: (TerminalAdapter, Target)?) {
        if let bind, let s = sessions[bind.1.key], let v = s.docked, v.file == path {
            v.scroll(line: line, heading: heading)
            v.docked?.applyVisibility()
            return
        }
        if bind == nil, let v = viewers.first(where: { $0.file == path && $0.sessionKey == nil }) {
            (v.window as? ViewerWindow)?.bringForward()
            v.scroll(line: line, heading: heading)
            return
        }
        guard let v = ViewerController(file: path, sessionKey: bind?.1.key, label: bind?.1.label, line: line, heading: heading) else {
            alert("kaju cannot show this file", "The viewer is missing from kaju's installation. Reinstall kaju.")
            return
        }
        v.onClosed = { [weak self] v in self?.viewerClosed(v) }
        v.onKey = { [weak self] v in
            self?.lastViewer = v
            self?.updateVisibility()
        }
        v.onNote = { [weak self] v, target, heading in self?.openNote(target, heading: heading, from: v) }
        viewers.append(v)
        guard let bind, let panel = v.docked else {
            let previous = viewers.last { $0 !== v && $0.docked == nil }?.window
            updateDockPolicy()
            (v.window as? ViewerWindow)?.show(cascadeFrom: previous)
            Log.info("viewer opened unbound")
            return
        }
        let s = session(for: bind.0, bind.1)
        if let old = s.docked {   // one docked viewer per pane: the new document replaces it
            s.docked = nil        // detached first, so closing it cannot end the session
            old.window.close()
        }
        v.highlights = { [weak s, weak v] in
            guard let s, let v else { return [] }
            return (s.panel?.items ?? []).filter { $0.file == v.file }
        }
        v.onSelection = { [weak self, weak s] v, sel in
            guard let self, let s else { return }
            let doc = DocContext(file: v.file, lines: sel.lines, before: sel.before, after: sel.after, mtime: v.mtime, viewer: v)
            self.openInput(adapter: s.adapter, target: s.target, quote: sel.text, anchor: sel.anchor, doc: doc)
        }
        v.onHighlightClick = { [weak s] id in s?.panel?.reveal(id) }
        v.onRendered = { [weak s] _, results, mtime in
            guard let s, let p = s.panel else { return }
            var found: [UUID: (LineRange, Double?)] = [:]
            var gone = p.changed
            for r in results {
                if r.found, let l = r.lines { found[r.id] = (l, mtime); gone.remove(r.id) } else { gone.insert(r.id) }
            }
            p.changed = gone
            p.updateLines(found)
        }
        let (adapter, target) = (s.adapter, s.target)   // kept: closing may end the session first
        panel.onEscape = { [weak self] in self?.work.async { adapter.activate(target) } }
        panel.docs = { [weak self, weak s] in
            guard let self, let s else { return [] }
            return s.docs.items.map { ("\(($0.path as NSString).lastPathComponent) · \(self.folderLabel($0.path, cwd: s.cwd))", $0.path) }
        }
        panel.onPickDoc = { [weak self, weak s] path in
            guard let self, let s else { return }
            self.openViewer(path, line: nil, heading: nil, bind: (s.adapter, s.target))
        }
        s.docked = v
        s.tray?.hasViewer = true
        ensureFollower(s)
        refreshDockArea(s)   // shows the viewer once the pane's area is known
        Log.info("viewer docked for \(s.target.key)")
    }

    /// Keep the pane's overlays on its terminal window while it has any; stop when it has none.
    private func ensureFollower(_ s: PaneSession) {
        if s.overlays.isEmpty {
            s.follower?.stop()
            s.follower = nil
            return
        }
        guard s.follower == nil else { return }
        let f = DockFollower(pid: s.target.pid, windowID: s.target.windowID,
                             overlays: { [weak s] in s?.overlays ?? [] },
                             refreshArea: { [weak self, weak s] in if let self, let s { self.refreshDockArea(s) } })
        s.follower = f
        f.start()
    }

    /// Fetch the pane's content area (off the main thread) and place its docked viewer and tray.
    /// At most one fetch at a time per pane, so a continuous resize does not pile them up.
    private func refreshDockArea(_ s: PaneSession) {
        guard !s.areaPending else { s.areaDirty = true; return }
        s.areaPending = true
        s.areaDirty = false
        let (a, t) = (s.adapter, s.target)
        work.async {
            let area = a.contentArea(t)
            DispatchQueue.main.async {
                s.areaPending = false
                if s.areaDirty { self.refreshDockArea(s) }   // the window changed again meanwhile
                for o in s.overlays {
                    if let area { o.area = area }
                    o.applyVisibility()
                }
            }
        }
    }

    /// `kaju open`: bind to the caller's pane if it maps to exactly one, else open unbound.
    /// Called on the socket's queue; the pane lookup runs on the work queue.
    private func openRequest(_ req: OpenRequest, caller: OpenServer.Caller) -> String {
        let bind = caller.hit.flatMap { hit in
            work.sync { pane(forTTY: hit.tty, kind: caller.kind, tmuxSocket: req.tmuxSocket, uid: caller.uid) }
        }
        Log.info("kaju open: caller tty \(caller.hit == nil ? "none" : "found"), \(bind.map { "bound to \($0.1.key)" } ?? "unbound")")
        DispatchQueue.main.async { self.openViewer(req.path, line: req.line, heading: nil, bind: bind) }
        return bind == nil ? "unbound" : "ok"
    }

    /// The one pane with this tty in tmux (attached to exactly one client), iTerm2 or Terminal.app.
    private func pane(forTTY tty: String, kind: TerminalKind, tmuxSocket: String?, uid: uid_t, ask: Bool = true) -> (TerminalAdapter, Target)? {
        let socket = TmuxSocket.accept(tmuxSocket, callerUID: uid, socketOwner: TmuxSocket.owner)
        let server = socket.flatMap { s in tmux.map { Tmux(path: $0.path, socket: s) } } ?? tmux
        if let server, let p = server.pane(forTTY: tty) {
            let clients = server.clients(session: p.session)
            guard clients.count == 1 else { return nil }
            let clientKind = TerminalKind.of(clients[0].pid, parent: OpenServer.parent, executable: OpenServer.executable)
            guard let host = hostPane(forTTY: clients[0].tty, kind: clientKind, ask: ask) else { return nil }
            return TmuxAdapter.wrap(host.0, host.1, tmux: server, paneID: p.id, client: clients[0].tty)
        }
        return hostPane(forTTY: tty, kind: kind, ask: ask)
    }

    /// The pane with this tty in the terminal app the caller runs under. Only that app is asked,
    /// so kaju never asks Terminal.app (and its Automation prompt) about an iTerm2 session.
    private func hostPane(forTTY tty: String, kind: TerminalKind, ask: Bool = true) -> (TerminalAdapter, Target)? {
        switch kind {
        case .iTerm2:
            guard let it = iterm, it.available, let t = it.target(tty: tty) else { return nil }
            return (it, t)
        case .terminalApp:
            return terminalApp.target(tty: tty, ask: ask).map { (terminalApp, $0) }
        case .unknown:
            return nil
        }
    }

    // MARK: document tray

    /// `kaju track`: queue the path for its tty; the first path of a burst starts one pane lookup,
    /// which then adds every path queued for that tty meanwhile.
    private func trackRequest(_ req: OpenRequest, caller: OpenServer.Caller) {
        guard let tty = caller.hit?.tty, trackQueue.add(req.path, tty: tty) else { return }
        trackPanes = trackPanes.filter { Date().timeIntervalSince($0.value.at) < 30 }
        if let c = trackPanes[tty] {
            finishTrack(tty, c.pane)
            return
        }
        trackLookup.async { [self] in
            // Never prompt from a hook: Terminal.app is asked only if kaju may already control it.
            let p = pane(forTTY: tty, kind: caller.kind, tmuxSocket: req.tmuxSocket, uid: caller.uid, ask: false)
            DispatchQueue.main.async {
                if let p { self.trackPanes[tty] = (p, Date()) }
                self.finishTrack(tty, p)
            }
        }
    }

    private func finishTrack(_ tty: String, _ pane: (TerminalAdapter, Target)?) {
        let items = trackQueue.take(tty: tty)
        guard let (a, t) = pane else { Log.info("kaju track: no Claude Code pane found for the caller"); return }
        addDocs(items.map(\.path), .edited, adapter: a, target: t, cwd: nil, at: items.map(\.at))
    }

    /// Add resolved document paths to a pane's tray.
    /// `at`: when each path was received (edits from the hook); now when nil.
    private func addDocs(_ paths: [String], _ source: DocList.Source, adapter: TerminalAdapter, target: Target, cwd: String?,
                         at times: [Double]? = nil) {
        let s = sessions[target.key] ?? session(for: adapter, target)
        let wasEmpty = s.docs.items.isEmpty
        if let cwd { s.cwd = cwd }
        var changed = false
        let now = Date().timeIntervalSince1970
        for (i, p) in paths.enumerated() where s.docs.add(p, source, at: times?[i] ?? now) { changed = true }
        guard changed else { return }
        if wasEmpty {
            s.claudeSeenAt = Date()
            s.liveCheckedAt = .distantPast   // fetch the cwd for folder labels soon
        }
        if source == .edited { Log.info("tray: \(paths.count) edited document(s) for \(target.key)") }
        docsChanged(s)
    }

    /// Show the pane's documents in its tray, creating or removing the tray as needed.
    private func docsChanged(_ s: PaneSession) {
        if s.docs.items.isEmpty {
            s.tray?.orderOut(nil)
            s.tray = nil
            ensureFollower(s)
            cleanUp(s)
            return
        }
        let tray = s.tray ?? {
            let t = DocTrayPanel()
            t.onOpen = { [weak self, weak s] path in
                guard let self, let s else { return }
                self.openViewer(path, line: nil, heading: nil, bind: (s.adapter, s.target))
            }
            t.onDismiss = { [weak self, weak s] path in
                guard let self, let s else { return }
                s.docs.dismiss(path)
                self.docsChanged(s)
            }
            t.onClear = { [weak self, weak s] in
                guard let self, let s else { return }
                s.docs.dismissAll()
                self.docsChanged(s)
            }
            s.tray = t
            return t
        }()
        tray.hasViewer = s.docked != nil
        tray.rows = s.docs.items.map {
            DocTrayPanel.Row(path: $0.path, name: ($0.path as NSString).lastPathComponent,
                             folder: folderLabel($0.path, cwd: s.cwd), edited: $0.source == .edited)
        }
        if tray.area == nil || s.follower == nil {
            ensureFollower(s)
            refreshDockArea(s)
        }
        tray.applyVisibility()
    }

    /// A document's folder, relative to Claude Code's folder when inside it.
    private func folderLabel(_ path: String, cwd: String?) -> String {
        let dir = (path as NSString).deletingLastPathComponent
        if let cwd, dir == cwd { return "./" }
        if let cwd, dir.hasPrefix(cwd + "/") { return String(dir.dropFirst(cwd.count + 1)) + "/" }
        return (dir as NSString).abbreviatingWithTildeInPath + "/"
    }

    /// Forget a pane's documents once Claude Code has not been in front for 30 s (or its tty is gone).
    /// Liveness is checked at most every 10 s per pane, on the work queue.
    private func checkDocsLifetime(_ s: PaneSession) {
        guard !s.docs.items.isEmpty || !s.docs.dismissed.isEmpty, !s.livePending, Date().timeIntervalSince(s.liveCheckedAt) >= 10 else { return }
        s.livePending = true
        s.liveCheckedAt = Date()
        let (a, t) = (s.adapter, s.target)
        work.async {
            let ttyExists = t.tty.map { FileManager.default.fileExists(atPath: $0) } ?? true
            let alive = ttyExists && (a.isClaudeRunning(t) ?? true)
            let cwd = alive ? t.tty.flatMap { WorkingDirectory.of(tty: $0) } : nil
            DispatchQueue.main.async {
                s.livePending = false
                if alive {
                    s.claudeSeenAt = Date()
                    if let cwd, cwd != s.cwd { s.cwd = cwd; self.docsChanged(s) }
                } else if Date().timeIntervalSince(s.claudeSeenAt) >= 30 || !ttyExists {
                    Log.info("tray cleared for \(t.key): Claude Code is gone")
                    s.docs.clear()
                    self.watcher.forget(t.key)
                    self.docsChanged(s)
                }
            }
        }
    }

    /// A [[link]] clicked in a viewer: open that note, bound to the same pane.
    private func openNote(_ target: String, heading: String, from v: ViewerController) {
        let file = v.file
        let s = v.sessionKey.flatMap { sessions[$0] }
        work.async { [self] in
            let path = NoteResolver.shared.open(target, from: file)
            DispatchQueue.main.async { [weak v] in
                // The viewer was closed, or another document replaced it in its pane: drop the result.
                guard let v, self.viewers.contains(where: { $0 === v }), s.map({ $0.docked === v }) ?? true else { return }
                guard let path else { self.alert("Note not found", "kaju could not find “\(target)” in this vault."); return }
                self.openViewer(path, line: nil, heading: heading.isEmpty ? nil : heading, bind: s.map { ($0.adapter, $0.target) })
            }
        }
    }

    private func viewerClosed(_ v: ViewerController) {
        viewers.removeAll { $0 === v }
        if let key = v.sessionKey, let s = sessions[key], s.docked === v {
            s.docked = nil
            s.tray?.hasViewer = false
            ensureFollower(s)
            cleanUp(s)
        }
        updateDockPolicy()
    }

    /// A Dock icon and menu bar while an unbound viewer is open, so it can be found with ⌘-Tab.
    /// Docked viewers sit on their terminal and need neither.
    private func updateDockPolicy() {
        let want: NSApplication.ActivationPolicy = viewers.contains { $0.docked == nil } ? .regular : .accessory
        if NSApp.activationPolicy() != want { NSApp.setActivationPolicy(want) }
    }

    /// Lines of a document comment may have moved: its text was not found again, or the
    /// file changed after its lines were last confirmed.
    /// Whether a comment's line label may be out of date. Called while the message is built,
    /// so a file changed after Send is still caught; `changed` is the review panel's mark.
    private static func isStale(_ a: Annotation, changed: Bool) -> Bool {
        guard let file = a.file else { return false }
        if changed { return true }
        let now = (try? FileManager.default.attributesOfItem(atPath: file)[.modificationDate] as? Date)?.timeIntervalSince1970
        return now != a.confirmedAt
    }

    // MARK: delivery

    /// Deliver text to a pane, with the safety rules: submit only when Claude
    /// Code is confirmed in the foreground, paste only when the adapter cannot
    /// tell, and type nothing when it is known not to be running.
    private func deliver(_ make: @escaping (String?) -> String, needsCwd: Bool, to s: PaneSession, keepOnFailure done: ((Bool) -> Void)?) {
        let (a, t) = (s.adapter, s.target)
        work.async { [self] in
            // Document comments show paths relative to Claude Code's working directory.
            let cwd = needsCwd ? t.tty.flatMap { WorkingDirectory.of(tty: $0) } : nil
            let text = make(cwd)
            let live = a.isClaudeRunning(t)
            let result: DeliveryResult
            if live == false {
                result = .refused("Claude Code is not running in “\(t.label)”, so nothing was typed.")
            } else {
                result = a.deliver(text, to: t, mode: live == true ? .submit : .pasteOnly)
            }
            Log.info("deliver to \(a.name) \(t.key): liveness \(live.map { String($0) } ?? "unknown") -> \(result.kind)")
            if case .sent = result { a.activate(t) }  // keyboard back to the terminal
            DispatchQueue.main.async {
                switch result {
                case .sent, .pasted:
                    done?(true)
                case .refused(let why), .failed(let why):
                    let isReview = done != nil
                    if !isReview { self.clipboard.writeOwn(text, hidden: false) }
                    self.alert("Not sent", why + (isReview ? " Your review is kept in its panel." : " Your comment was copied to the clipboard."))
                    done?(false)
                    self.returnFocus(s)
                }
            }
        }
    }

    // MARK: visibility

    @objc private func appActivated(_ n: Notification) { updateVisibility() }

    /// Show each input and panel only while its terminal app is in front and its tab is selected.
    private var visibilityBusy = false

    private func updateVisibility() {
        let frontApp = NSWorkspace.shared.frontmostApplication
        let front = frontApp?.processIdentifier
        let me = ProcessInfo.processInfo.processIdentifier
        if config.watchScreen, let frontApp, front != me { watcher.tick(front: frontApp) }
        let group = DispatchGroup()
        // While a viewer is in front, show only its own pane's input and panel.
        let key = NSApp.keyWindow
        // A key input or review panel belongs to its own pane: a terminal comment in pane B while
        // viewer A was last key must keep B shown, not A.
        let owner = sessions.values.first { $0.input?.panel === key || $0.panel?.panel === key }
        let viewerKey: String??
        if front != me {
            viewerKey = nil
        } else if let v = viewers.first(where: { $0.window === key }) {
            viewerKey = .some(v.sessionKey)
        } else if key is InputPanel || key is TrayPanel, let v = lastViewer {
            viewerKey = .some(owner?.target.key ?? v.sessionKey)
        } else {
            viewerKey = nil
        }
        for s in sessions.values {
            var appShown = front == s.target.pid || front == me
            if let vk = viewerKey {
                appShown = vk == s.target.key
                if appShown { s.input?.tabShown = true; s.panel?.tabShown = true; s.overlays.forEach { $0.tabShown = true } }
            }
            checkDocsLifetime(s)
            let overlays = s.overlays
            s.input?.appShown = appShown
            s.panel?.appShown = appShown
            for o in overlays { o.appShown = appShown }
            if !appShown || front == me {
                s.input?.applyVisibility()
                s.panel?.applyVisibility()
                overlays.forEach { $0.applyVisibility() }
                continue
            }
            // Skip the tab check while the previous one is still running, so slow
            // answers (a busy helper, AppleScript) never pile up ahead of hotkeys.
            if visibilityBusy { continue }
            let (a, t) = (s.adapter, s.target)
            let checkArea = !overlays.isEmpty && Date().timeIntervalSince(s.areaCheckedAt) >= 5
            if checkArea { s.areaCheckedAt = Date() }
            group.enter()
            work.async {
                let selected = a.isTabSelected(t)
                // The pane's area can change without the window moving (splits, tabs): check it
                // every few seconds (moves and resizes are caught at once by the follower).
                let area = selected && checkArea ? a.contentArea(t) : nil
                DispatchQueue.main.async {
                    s.input?.tabShown = selected
                    s.panel?.tabShown = selected
                    for o in overlays {
                        o.tabShown = selected
                        if let area { o.area = area }
                        o.applyVisibility()
                    }
                    s.input?.applyVisibility()
                    s.panel?.applyVisibility()
                    group.leave()
                }
            }
        }
        if !visibilityBusy {
            visibilityBusy = true
            group.notify(queue: .main) { [weak self] in self?.visibilityBusy = false }
        }
    }

    // MARK: restore

    /// Reopen saved reviews (plan: review keys and restore rules).
    /// - iTerm2: the same session if it still exists, else the current session.
    /// - Terminal.app: the same tab (tty in the same window) if Claude Code runs
    ///   there, else the front tab.
    /// - Generic: the front window of the same app.
    /// - tmux: when kaju is next used in that pane.
    /// A review that moves to another pane is saved under its new key.
    private func restoreReviews(onlyITerm: Bool) {
        let saved = store.all().filter { !$0.items.isEmpty && sessions[$0.key] == nil }
        work.async { [self] in
            for r in saved {
                if onlyITerm && !r.key.hasPrefix("iterm2:") { continue }
                guard let (a, found) = resolveSaved(r) else { continue }
                DispatchQueue.main.async {
                    var t = found
                    if t.key != r.key {
                        // Moved to another pane: say so in the panel, and never overwrite a
                        // review already there; merge into it instead.
                        t.label += " · review restored here"
                        self.store.delete(key: r.key)
                        if let open = self.sessions[t.key], let panel = open.panel {
                            r.items.forEach(panel.add)
                            return
                        }
                        let existing = self.store.load(key: t.key)?.items ?? []
                        try? self.store.save(ReviewFile(key: t.key, label: t.label, items: existing + r.items))
                    }
                    if self.sessions[t.key] == nil { _ = self.session(for: a, t) }
                }
            }
        }
    }

    private func resolveSaved(_ r: ReviewFile) -> (TerminalAdapter, Target)? {
        let parts = r.key.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        let rest = parts[1]
        switch parts[0] {
        case "iterm2":
            guard let it = iterm, it.available,
                  let app = NSRunningApplication.runningApplications(withBundleIdentifier: ITerm2Adapter.bundleID).first else { return nil }
            if let t = it.target(session: rest) { return (it, t) }
            return it.target(app: app).map { (it, $0) }
        case "terminal":
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Terminal").first else { return nil }
            let f = rest.split(separator: ":").map(String.init)  // tty, window id
            if f.count == 2, let wid = UInt32(f[1]), terminalApp.tabExists(tty: f[0], windowID: wid),
               Liveness.claudeInForeground(tty: f[0]) {
                return (terminalApp, Target(key: r.key, label: r.label, bundleID: "com.apple.Terminal",
                                            pid: app.processIdentifier, tty: f[0], windowID: wid))
            }
            return terminalApp.target(app: app).map { (terminalApp, $0) }
        case "cmux":
            guard let c = cmux, let app = NSRunningApplication.runningApplications(withBundleIdentifier: Cmux.bundleID).first else { return nil }
            if let t = c.target(surfaceRef: rest, app: app), c.isClaudeRunning(t) == true { return (c, t) }
            return c.target(app: app).map { (c, $0) }
        case "generic":
            let bundle = String(rest.split(separator: ":").first ?? "")
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first else { return nil }
            return generic.target(app: app).map { (generic, $0) }
        default:
            return nil  // tmux: restored when the pane is next used
        }
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) { fill(menu) }
}
