// Copyright 2026 Sagar Pandey. Licensed under the Apache License 2.0; see LICENSE and NOTICE.
import AppKit
import KajuCore

/// Reads the front Claude Code pane's screen for markdown paths, for the document tray.
/// Only panes where Claude Code is in front are read; nothing read is logged or kept except
/// paths that resolve to real markdown files. It never asks for permissions.
final class ScreenWatcher {
    struct Found {
        var adapter: TerminalAdapter
        var target: Target
        var paths: [String]
        var cwd: String?
    }

    var onFound: ((Found) -> Void)?

    private let queue = DispatchQueue(label: "kaju.watch")
    private let iterm: () -> ITerm2Adapter?
    private let terminalApp: TerminalAppAdapter
    private let tmux: () -> Tmux?

    // Main thread.
    private var busy = false
    private var lastRead = Date.distantPast
    private var generation = 0

    // Watch queue only.
    private struct Live { var alive: Bool; var at: Date; var tty: String? }
    private var live: [String: Live] = [:]
    private var dirs: [String: (cwd: String?, git: String?, at: Date)] = [:]
    private var caches: [String: ResolveCache] = [:]
    private var wraps: [String: (pane: (TmuxAdapter, Target)?, at: Date)] = [:]
    private var lastTerminalKey: String?
    private var reads = 0
    private var countedSince = Date()

    init(iterm: @escaping () -> ITerm2Adapter?, terminalApp: TerminalAppAdapter, tmux: @escaping () -> Tmux?) {
        self.iterm = iterm
        self.terminalApp = terminalApp
        self.tmux = tmux
    }

    /// Called every second while watching is on. Reads iTerm2 (and tmux in it) every 2 s,
    /// Terminal.app every 3 s (each read costs an AppleScript); never two reads at once.
    func tick(front app: NSRunningApplication) {
        let bundle = app.bundleIdentifier ?? ""
        let interval: TimeInterval
        switch bundle {
        case ITerm2Adapter.bundleID: interval = 2
        case "com.apple.Terminal": interval = 3
        default: return
        }
        guard !busy, Date().timeIntervalSince(lastRead) >= interval - 0.1 else { return }
        busy = true
        lastRead = Date()
        let gen = generation
        queue.async { [self] in
            let found = bundle == ITerm2Adapter.bundleID ? readITerm2(app) : readTerminalApp(app)
            DispatchQueue.main.async {
                self.busy = false
                if let found, gen == self.generation { self.onFound?(found) }
            }
            countReads()
        }
    }

    /// Drop the results of reads still running (watching was turned off or on).
    func invalidate() { generation += 1 }

    /// Forget what is cached for a pane (its tray was cleared).
    func forget(_ key: String) {
        queue.async { [self] in drop(key) }
    }

    private func drop(_ key: String) {
        live[key] = nil
        dirs[key] = nil
        caches[key] = nil
        wraps[key] = nil
    }

    /// Panes not read for two minutes are forgotten, so the caches stay small.
    private func prune() {
        let old = { (d: Date) in Date().timeIntervalSince(d) > 120 }
        let keys = Set(live.filter { old($0.value.at) }.keys).union(dirs.filter { old($0.value.at) }.keys)
            .union(wraps.filter { old($0.value.at) }.keys)
        keys.forEach(drop)
        caches = caches.filter { dirs[$0.key] != nil }
    }

    // MARK: reading (watch queue)

    private func readITerm2(_ app: NSRunningApplication) -> Found? {
        guard let it = iterm(), it.available, let t = it.target(app: app) else { return nil }
        let pane: (TerminalAdapter, Target) = wrapped(it, t) ?? (it, t)
        guard alive(pane) else { return nil }
        reads += 1
        return pane.0.visibleText(pane.1).flatMap { mentions(in: $0, pane) }
    }

    private func readTerminalApp(_ app: NSRunningApplication) -> Found? {
        // Check the last front tab now, so its text is read in the same AppleScript only while
        // Claude Code is in front. A tab not checked yet is checked first and read next time.
        var readable = Set<String>()
        if let key = lastTerminalKey, let tty = live[key]?.tty, Self.validTTY(tty) {
            let a = Liveness.claudeInForeground(tty: tty)
            live[key] = Live(alive: a, at: Date(), tty: tty)
            if a { readable.insert(tty) }
        }
        guard let (t, text) = terminalApp.frontTab(app: app, readable: readable) else { return nil }
        lastTerminalKey = t.key
        if let w = wrapped(terminalApp, t) {   // tmux in Terminal.app: read the pane through tmux
            guard alive(w) else { return nil }
            reads += 1
            return w.0.visibleText(w.1).flatMap { mentions(in: $0, w) }
        }
        let pane: (TerminalAdapter, Target) = (terminalApp, t)
        guard let text else { _ = alive(pane); return nil }   // not known yet: check now, read next time
        reads += 1
        return mentions(in: text, pane)
    }

    private static func validTTY(_ tty: String) -> Bool { TerminalAppAdapter.validTTY(tty) }

    /// The tmux pane behind a host tab. Found again on each read, so a switch to another
    /// tmux pane is seen at once; only "no tmux client on this tab" is cached, for 10 s.
    private func wrapped(_ host: TerminalAdapter, _ t: Target) -> (TmuxAdapter, Target)? {
        guard let tmux = tmux() else { return nil }
        if let w = wraps[t.key], w.pane == nil, Date().timeIntervalSince(w.at) < 10 { return nil }
        let w = TmuxAdapter.wrap(host, t, tmux: tmux)
        wraps[t.key] = (w, Date())
        return w
    }

    /// Claude Code in front of the pane. Checked again before every read; only a "no" is
    /// cached (10 s), so a pane without Claude Code is not checked on every tick.
    private func alive(_ pane: (TerminalAdapter, Target)) -> Bool {
        let key = pane.1.key
        if let l = live[key], !l.alive, Date().timeIntervalSince(l.at) < 10 { return false }
        let a = pane.0.isClaudeRunning(pane.1) ?? false
        live[key] = Live(alive: a, at: Date(), tty: pane.1.tty)
        return a
    }

    /// Markdown paths in the text that resolve to real files, from Claude Code's folder or its git root.
    private func mentions(in text: String, _ pane: (TerminalAdapter, Target)) -> Found? {
        let candidates = DocMentions.find(in: text)
        guard !candidates.isEmpty else { return nil }
        let key = pane.1.key
        let now = Date()
        if dirs[key].map({ now.timeIntervalSince($0.at) >= 30 }) ?? true {
            let cwd = pane.1.tty.flatMap { WorkingDirectory.of(tty: $0) }
            dirs[key] = (cwd, cwd.flatMap { WorkingDirectory.gitRoot(from: $0) }, now)
        }
        let (cwd, git, _) = dirs[key]!
        var cache = caches[key] ?? ResolveCache()
        var paths: [String] = []
        let t = now.timeIntervalSince1970
        for c in candidates {
            let ck = (cwd ?? "") + "\u{0}" + c.path
            switch cache.lookup(ck, now: t) {
            case .hit(let p):
                if DocPath.isRegularFile(p) { paths.append(p) } else { cache.store(ck, nil, now: t) }
            case .miss:
                continue
            case .unknown:
                let r = try? DocPath.resolve(c.path, cwd: cwd, gitRoot: git, isFile: DocPath.isRegularFile).get()
                cache.store(ck, r, now: t)
                if let r { paths.append(r) }
            }
        }
        caches[key] = cache
        return paths.isEmpty ? nil : Found(adapter: pane.0, target: pane.1, paths: paths, cwd: cwd)
    }

    /// Counts only, never contents: how many screen reads happened, once a minute.
    private func countReads() {
        guard Date().timeIntervalSince(countedSince) >= 60 else { return }
        prune()
        if reads > 0 { Log.info("screen watch: \(reads) reads in the last minute") }
        reads = 0
        countedSince = Date()
    }
}
