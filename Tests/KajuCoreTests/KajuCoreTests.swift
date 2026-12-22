// Copyright 2026 Sagar Pandey. Licensed under the Apache License 2.0; see LICENSE and NOTICE.
import Foundation
import Testing
@testable import KajuCore

@Suite struct MessageTests {
    @Test func singleQuotesSelectionAndTagsComment() {
        let m = Message.single(Annotation(quote: "line one\n  line two  \n", comment: "do X", tag: "fix"))
        #expect(m == "> line one\n>   line two\n\n[fix] do X")
    }

    @Test func generalCommentHasNoQuote() {
        #expect(Message.single(Annotation(quote: "  \n", comment: "general")) == "general")
    }

    @Test func reviewIsNumbered() {
        let m = Message.review([Annotation(quote: "a", comment: "one"), Annotation(quote: "", comment: "two", tag: "nit")])
        #expect(m == "Review comments (2):\n\n1.\n> a\n\none\n\n2.\n[nit] two")
    }

    @Test func singleLineHasNoControlCharacters() {
        let nasty = "> rm -rf x\r\n\tline\u{1B}[200~two\u{07}\n\n\u{9B}end\u{7F}"
        let flat = Message.singleLine(nasty)
        let controls = flat.unicodeScalars.filter { $0.value < 0x20 || $0.value == 0x7F || (0x80...0x9F).contains($0.value) }
        #expect(controls.isEmpty)
        #expect(!flat.contains("\n") && !flat.contains("\r"))
        #expect(flat.contains("⏎"))
    }

    @Test func singleLineOfWholeReviewIsSafe() {
        let flat = Message.singleLine(Message.review([Annotation(quote: "x\ny", comment: "z")]))
        #expect(flat.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7F })
    }

    @Test func decodesItemsWithoutTag() throws {
        let c = try JSONDecoder().decode(Annotation.self, from: Data(#"{"quote":"q","comment":"c"}"#.utf8))
        #expect(c.quote == "q" && c.comment == "c" && c.tag == "")
    }
}

@Suite struct LivenessTests {
    @Test func acceptsNativeBinaryAndNpmInstall() {
        #expect(Liveness.isClaude(argv: ["/Users/me/.local/bin/claude"]))
        #expect(Liveness.isClaude(argv: ["claude", "--resume"]))
        #expect(Liveness.isClaude(argv: ["node", "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/cli.js"]))
    }

    @Test func refusesShellsAndLookalikes() {
        #expect(!Liveness.isClaude(argv: ["-zsh"]))
        #expect(!Liveness.isClaude(argv: ["/bin/bash"]))
        #expect(!Liveness.isClaude(argv: ["node", "/Users/me/claude-notes/server.js"]))
        #expect(!Liveness.isClaude(argv: ["python3", "claude"]))
        #expect(!Liveness.isClaude(argv: []))
    }

    @Test func onlyTheForegroundGroupLeaderCounts() {
        // claude in the background (pid != tpgid), shell in front: refuse.
        let shellInFront = """
          501  777 -zsh
          600  777 claude
          777  777 vim notes.txt
        """
        #expect(!Liveness.claudeInForeground(psOutput: shellInFront))
        let claudeInFront = """
          501  600 -zsh
          600  600 /Users/me/.local/bin/claude
          650  600 python3 helper.py
        """
        #expect(Liveness.claudeInForeground(psOutput: claudeInFront))
    }

    @Test func usesPsThroughTheInjectedShell() {
        var called: [String] = []
        let fake = Shell { path, args, _ in
            called = [path] + args
            return (0, "  10 10 claude\n")
        }
        #expect(Liveness.claudeInForeground(tty: "/dev/ttys004", shell: fake))
        #expect(called == ["/bin/ps", "-t", "ttys004", "-o", "pid=,tpgid=,args="])
        let failing = Shell { _, _, _ in (1, "") }
        #expect(!Liveness.claudeInForeground(tty: "/dev/ttys004", shell: failing))
    }
}

@Suite struct ClipboardPolicyTests {
    let terminals: Set<String> = ["com.mitchellh.ghostty"]
    let now = Date(timeIntervalSince1970: 1000)

    @Test func visibleCheckNeedsTheTextOnScreen() {
        #expect(ClipboardPolicy.acceptVisible(clipboard: "hello   world", visibleText: "x hello world y", concealed: false))
        #expect(!ClipboardPolicy.acceptVisible(clipboard: "secret", visibleText: "nothing here", concealed: false))
        #expect(!ClipboardPolicy.acceptVisible(clipboard: "hello", visibleText: "hello", concealed: true))
    }

    @Test func visibleCheckIgnoresWhereLinesWrap() {
        // A word split across screen lines, as with long paths and URLs.
        #expect(ClipboardPolicy.acceptVisible(clipboard: "see /Users/me/projects/app/src/main.swift now",
                                              visibleText: "⏺ see /Users/me/projects/ap\n  p/src/main.swift now", concealed: false))
        // Wrapped lines joined without a space in the copy.
        #expect(ClipboardPolicy.acceptVisible(clipboard: "the end ofthe line and the next one goes on",
                                              visibleText: "the end of\n  the line and the next one goes on", concealed: false))
        // iTerm2 reports skipped cells as NUL instead of spaces.
        #expect(ClipboardPolicy.acceptVisible(clipboard: "Ask whether a test could use our library.",
                                              visibleText: "needs.\u{0}Ask\u{0}whether a test could\n  use our library.", concealed: false))
        #expect(!ClipboardPolicy.acceptVisible(clipboard: "not on screen at all", visibleText: "something else", concealed: false))
    }

    @Test func genericAcceptsRecentTerminalChange() {
        let c = ClipboardPolicy.Change(count: 5, time: now.addingTimeInterval(-10), frontmostBundle: "com.mitchellh.ghostty", concealed: false, ownWrite: false)
        #expect(ClipboardPolicy.acceptGeneric(last: c, currentCount: 5, now: now, window: 30, terminalBundles: terminals))
    }

    @Test func genericRejectsOldOwnConcealedOrOtherApp() {
        func change(_ t: TimeInterval = -10, app: String = "com.mitchellh.ghostty", concealed: Bool = false, own: Bool = false) -> ClipboardPolicy.Change {
            .init(count: 5, time: now.addingTimeInterval(t), frontmostBundle: app, concealed: concealed, ownWrite: own)
        }
        #expect(!ClipboardPolicy.acceptGeneric(last: change(-60), currentCount: 5, now: now, window: 30, terminalBundles: terminals))
        #expect(!ClipboardPolicy.acceptGeneric(last: change(own: true), currentCount: 5, now: now, window: 30, terminalBundles: terminals))
        #expect(!ClipboardPolicy.acceptGeneric(last: change(concealed: true), currentCount: 5, now: now, window: 30, terminalBundles: terminals))
        #expect(!ClipboardPolicy.acceptGeneric(last: change(app: "com.1password.1password"), currentCount: 5, now: now, window: 30, terminalBundles: terminals))
        #expect(!ClipboardPolicy.acceptGeneric(last: change(), currentCount: 6, now: now, window: 30, terminalBundles: terminals))
        #expect(!ClipboardPolicy.acceptGeneric(last: nil, currentCount: 5, now: now, window: 30, terminalBundles: terminals))
    }
}

@Suite struct ConfigTests {
    @Test func defaultsAndPartialFiles() throws {
        let c = try JSONDecoder().decode(Config.self, from: Data(#"{"hotkey":"cmd+shift+;"}"#.utf8))
        #expect(c.hotkey == "cmd+shift+;")
        #expect(c.tags == ["fix", "question", "nit"])
        #expect(c.clipboardWindowSeconds == 30)
        #expect(c.openHotkey == "ctrl+opt+o")
        #expect(c.watchScreen)
        let off = try JSONDecoder().decode(Config.self, from: Data(#"{"watchScreen":false}"#.utf8))
        #expect(!off.watchScreen)
    }

    @Test func saveRoundTrips() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kaju-config-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        var c = Config()
        c.watchScreen = false
        c.save(to: url)
        #expect(Config.load(from: url) == c)
    }

    @Test func hotkeyParsing() {
        let h = Hotkey("ctrl+opt+k")
        #expect(h?.key == "k" && h?.modifiers == [.ctrl, .opt])
        #expect(h?.display == "⌃⌥K")
        #expect(h?.keyCode == 40)
        #expect(Hotkey("k") == nil)           // needs a modifier
        #expect(Hotkey("ctrl+kk") == nil)     // one key only
        #expect(Hotkey("ctrl+k+j") == nil)
    }

    @Test func writesDefaultsOnFirstLoad() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = dir.appendingPathComponent("config.json")
        #expect(Config.load(from: url) == Config())
        #expect(FileManager.default.fileExists(atPath: url.path))
        try? FileManager.default.removeItem(at: dir)
    }
}

@Suite struct TmuxTests {
    @Test func parsesPaneLines() {
        let p = Tmux.parsePane("%3\t/dev/ttys009\twork:1.0\t1\t✳ Claude Code")
        #expect(p == Tmux.Pane(id: "%3", tty: "/dev/ttys009", address: "work:1.0", windowActive: true, title: "✳ Claude Code"))
        #expect(Tmux.parsePane("garbage") == nil)
        let a = Tmux.parsePane("%3\t/dev/ttys009\twork:0.0\t1\t/tmp/tmux-501/default\t0\t1\tt")
        let b = Tmux.parsePane("%3\t/dev/ttys010\twork:0.0\t1\t/tmp/tmux-501/other\t1\t0\tt")
        #expect(a?.server == "/tmp/tmux-501/default" && a?.title == "t" && a?.key != b?.key)
        #expect(a?.visible == true && b?.visible == false)   // b: another pane of its window is zoomed
        // The right pane of two side by side, 100 x 50 cells over 1000 x 500 points.
        let right = Tmux.parseLayout("50 0 50 50 100 50")!
        #expect(Tmux.area(of: right, in: CGRect(x: 0, y: 0, width: 1000, height: 500)) == CGRect(x: 500, y: 0, width: 500, height: 500))
        let bottom = Tmux.parseLayout("0 26 100 24 100 50")!
        #expect(Tmux.area(of: bottom, in: CGRect(x: 0, y: 0, width: 1000, height: 500)) == CGRect(x: 0, y: 0, width: 1000, height: 240))
        // A bottom status line: 51 client rows over 510 points, the pane's 24 rows sit above it.
        let withStatus = Tmux.parseLayout("0 26 100 24 100 50 51 bottom")!
        #expect(Tmux.area(of: withStatus, in: CGRect(x: 0, y: 0, width: 1000, height: 510)) == CGRect(x: 0, y: 10, width: 1000, height: 240))
        let statusTop = Tmux.parseLayout("0 0 100 50 100 50 51 top")!
        #expect(Tmux.area(of: statusTop, in: CGRect(x: 0, y: 0, width: 1000, height: 510)) == CGRect(x: 0, y: 0, width: 1000, height: 500))
        let whole = Tmux.parseLayout("0 0 100 50 100 50")!
        #expect(Tmux.area(of: whole, in: CGRect(x: 1, y: 2, width: 3, height: 4)) == CGRect(x: 1, y: 2, width: 3, height: 4))
    }

    @Test func findsClientOnHostTTYOnly() {
        let fake = Shell { _, args, _ in
            args.contains("list-clients") ? (0, "/dev/ttys004\n/dev/ttys008\n") : (1, "")
        }
        let t = Tmux(path: "/fake/tmux", shell: fake)
        #expect(t.client(onTTY: "/dev/ttys008") == "/dev/ttys008")
        #expect(t.client(onTTY: "/dev/ttys001") == nil)
    }

    @Test func deliversWithBracketedPasteThenEnter() {
        var calls: [[String]] = []
        var input: String?
        let fake = Shell { _, args, inp in
            calls.append(args)
            if inp != nil { input = inp }
            return (0, "")
        }
        let t = Tmux(path: "/fake/tmux", socket: "/tmp/s", shell: fake)
        #expect(t.deliver("> q\n\nc", paneID: "%3", submit: true))
        #expect(input == "> q\n\nc")
        #expect(calls[0] == ["-S", "/tmp/s", "load-buffer", "-b", "kaju", "-"])
        #expect(calls[1] == ["-S", "/tmp/s", "paste-buffer", "-p", "-d", "-b", "kaju", "-t", "%3"])
        #expect(calls[2] == ["-S", "/tmp/s", "send-keys", "-t", "%3", "Enter"])
    }

    @Test func locatePrefersConfiguredPath() {
        #expect(Tmux.locate(configured: "/x/tmux", fileExists: { $0 == "/x/tmux" || $0 == "/opt/homebrew/bin/tmux" }) == "/x/tmux")
        #expect(Tmux.locate(configured: nil, fileExists: { $0 == "/usr/local/bin/tmux" }) == "/usr/local/bin/tmux")
        #expect(Tmux.locate(configured: nil, fileExists: { _ in false }) == nil)
    }
}

@Suite struct ReviewStoreTests {
    func tempStore() -> ReviewStore {
        ReviewStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    }

    @Test func saveLoadDelete() throws {
        let s = tempStore()
        let r = ReviewFile(key: "tmux:work:1.0", label: "work", items: [Annotation(quote: "q", comment: "c", tag: "fix")])
        try s.save(r)
        #expect(s.load(key: "tmux:work:1.0") == r)
        #expect(s.all() == [r])
        s.delete(key: "tmux:work:1.0")
        #expect(s.load(key: "tmux:work:1.0") == nil)
    }
}

@Suite struct ReviewFixTests {
    @Test func messageStripsEscapesButKeepsLines() {
        let m = Message.single(Annotation(quote: "a\u{1B}[201~b\r\nc", comment: "x\u{07}y\tz"))
        #expect(!m.unicodeScalars.contains { $0.value == 0x1B || $0.value == 0x07 || $0 == "\r" })
        #expect(m == "> a[201~b\n> c\n\nxy\tz")
    }

    @Test func ownWriteIsNeverQuoted() {
        let own = ClipboardPolicy.Change(count: 9, time: Date(), frontmostBundle: nil, concealed: false, ownWrite: true)
        #expect(ClipboardPolicy.isOwnWrite(last: own, currentCount: 9))
        #expect(!ClipboardPolicy.isOwnWrite(last: own, currentCount: 10))  // changed since
    }

    @Test func shellTimesOut() {
        let start = Date()
        #expect(Shell.real(timeout: 0.5).run("/bin/sleep", ["5"]) == nil)
        #expect(Date().timeIntervalSince(start) < 3)
    }

    @Test func moreHotkeyKeys() {
        #expect(Hotkey("ctrl+opt+[")?.keyCode == 33)
        #expect(Hotkey("cmd+shift+-")?.keyCode == 27)
    }
}

@Suite struct CmuxTests {
    static let tree = """
    {"active": {"surface_ref": "surface:3", "surface_type": "terminal"},
     "windows": [{"ref": "window:1", "visible": true, "workspaces": [
       {"ref": "workspace:1", "title": "api", "selected": true, "panes": [
         {"ref": "pane:1", "surfaces": [
           {"ref": "surface:2", "type": "terminal", "tty": "ttys002", "title": "zsh", "selected_in_pane": false},
           {"ref": "surface:3", "type": "terminal", "tty": "ttys003", "title": "Claude Code", "selected_in_pane": true},
           {"ref": "surface:4", "type": "browser", "tty": null, "title": "docs", "selected_in_pane": false}]}]},
       {"ref": "workspace:2", "title": "web", "selected": false, "panes": [
         {"ref": "pane:2", "surfaces": [
           {"ref": "surface:5", "type": "terminal", "tty": "ttys005", "title": "", "selected_in_pane": true}]}]}]}]}
    """

    @Test func parsesTreeAndActiveSurface() throws {
        let snap = try #require(Cmux.parseTree(Self.tree))
        #expect(snap.surfaces.count == 3)  // the browser surface is skipped
        #expect(snap.active == Cmux.Surface(ref: "surface:3", tty: "ttys003", title: "Claude Code",
                                            workspaceRef: "workspace:1", workspaceTitle: "api",
                                            paneRef: "pane:1", windowRef: "window:1", shown: true))
        #expect(snap.surfaces["surface:2"]?.shown == false)  // not selected in its pane
        #expect(snap.surfaces["surface:5"]?.shown == false)  // workspace not selected
        #expect(Cmux.parseTree("not json") == nil)
    }

    @Test func browserFocusHasNoActiveTerminal() throws {
        let json = Self.tree.replacingOccurrences(of: #""surface_ref": "surface:3", "surface_type": "terminal""#,
                                                  with: #""surface_ref": "surface:4", "surface_type": "browser""#)
        #expect(try #require(Cmux.parseTree(json)).active == nil)
    }

    @Test func pastesFromStdinThenPressesEnter() {
        var calls: [[String]] = []
        var input: String?
        let fake = Shell { _, args, inp in
            calls.append(args)
            if inp != nil { input = inp }
            return (0, "")
        }
        let c = Cmux(path: "/fake/cmux", shell: fake)
        #expect(c.paste("> q\n\nc", surface: "surface:3"))
        #expect(c.pressEnter(surface: "surface:3"))
        #expect(input == "> q\n\nc")
        #expect(calls == [["paste", "--surface", "surface:3", "-"], ["send-key", "--surface", "surface:3", "enter"]])
    }

    @Test func locatesCLIInsideRunningApp() {
        let app = URL(fileURLWithPath: "/Somewhere/cmux.app")
        #expect(Cmux.locate(appURL: app, fileExists: { $0 == "/Somewhere/cmux.app/Contents/Resources/bin/cmux" })
                == "/Somewhere/cmux.app/Contents/Resources/bin/cmux")
        #expect(Cmux.locate(appURL: app, fileExists: { _ in false }) == nil)
        #expect(Cmux.locate(appURL: nil, fileExists: { _ in true }) == nil)
    }

    @Test func focusSelectsTheTabInItsPane() {
        var calls: [[String]] = []
        let c = Cmux(path: "/fake/cmux", shell: Shell { _, args, _ in calls.append(args); return (0, "") })
        c.focus(Cmux.Surface(ref: "surface:4", tty: "ttys001", title: "", workspaceRef: "workspace:2",
                             workspaceTitle: "", paneRef: "pane:3", windowRef: "window:1", shown: false))
        #expect(calls.last == ["focus-panel", "--panel", "surface:4", "--workspace", "workspace:2"])
    }

    @Test func refusedPasteIsFalse() {
        let c = Cmux(path: "/fake/cmux", shell: Shell { _, _, _ in (1, "") })
        #expect(!c.paste("x", surface: "surface:3"))
    }
}
