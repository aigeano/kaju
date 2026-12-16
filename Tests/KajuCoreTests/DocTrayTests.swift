// Copyright 2026 Sagar Pandey. Licensed under the Apache License 2.0; see LICENSE and NOTICE.
import Foundation
import Testing
@testable import KajuCore

@Suite struct HookInputTests {
    private func json(_ o: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: o) }

    @Test func writeWithLargeContent() {
        let big = String(repeating: "# heading\nsome text\n", count: 15_000)   // about 300 KB
        let d = json(["session_id": "s", "cwd": "/x", "tool_name": "Write",
                      "tool_input": ["file_path": "/Users/me/p/plan.md", "content": big],
                      "tool_response": ["filePath": "/Users/me/p/plan.md", "type": "create"]])
        #expect(d.count > 300_000)
        #expect(HookInput.filePath(d) == "/Users/me/p/plan.md")
    }

    @Test func editAndRejects() {
        #expect(HookInput.filePath(json(["tool_name": "Edit", "tool_input": ["file_path": "/a.md", "old_string": "a", "new_string": "b"]])) == "/a.md")
        #expect(HookInput.filePath(json(["tool_name": "Write", "tool_input": ["content": "x"]])) == nil)
        #expect(HookInput.filePath(json(["tool_name": "Write", "tool_input": ["file_path": 3]])) == nil)
        #expect(HookInput.filePath(json(["tool_name": "Write", "tool_input": ["file_path": ""]])) == nil)
        #expect(HookInput.filePath(json(["tool_name": "NotebookEdit", "tool_input": ["notebook_path": "/n.ipynb"]])) == nil)
        #expect(HookInput.filePath(Data("{not json".utf8)) == nil)
    }
}

@Suite struct DocMentionsTests {
    private func paths(_ s: String) -> [String] { DocMentions.find(in: s).map(\.path) }

    @Test func nulCellsSeparateWords() {
        // As iTerm2 reports a Claude Code list line: skipped cells come back as NUL.
        let line = "\u{0}\u{0}-\u{0}docs/a-plan.md:\u{0}the\u{0}latest\n\u{0}\u{0}-\u{0}diker/docs/b.md"
        #expect(paths(line) == ["docs/a-plan.md", "diker/docs/b.md"])
    }

    @Test func findsPathsInClaudeOutput() {
        let text = """
        ⏺ Wrote docs/plan.md and updated `README.md`.
        │ See [the plan](docs/design/viewer.md) and ~/vault/Daily.markdown:12 │
        ● Read src/main.swift, CHANGELOG.md:3-9.
        ⏺ Write(docs/new.md)
        ⏺ Update(a.md) and see @notes/todo.md
        """
        #expect(paths(text) == ["docs/plan.md", "README.md", "docs/design/viewer.md", "~/vault/Daily.markdown", "CHANGELOG.md",
                                "docs/new.md", "a.md", "notes/todo.md"])
        let lines = DocMentions.find(in: text).map(\.line)
        #expect(lines[3] == 12 && lines[4] == 3)
        // Paths with spaces are not found; only the last fragment comes through (a known false candidate).
        #expect(!paths("Updated \"notes/a b.md\"").contains("notes/a b.md"))
        // Brackets inside a path are kept; only a tool header's are stripped.
        #expect(paths("See /work/spec(v2)/plan.md") == ["/work/spec(v2)/plan.md"])
    }

    @Test func dedupesAndCaps() {
        #expect(paths("a.md a.md 'a.md'") == ["a.md"])
        let many = (0..<80).map { "f\($0).md" }.joined(separator: " ")
        #expect(DocMentions.find(in: many).count == DocMentions.maxPerRead)
        #expect(paths("main.swift notes.txt md") == [])
    }
}

@Suite struct DocListTests {
    @Test func orderingAndDedupe() {
        var l = DocList()
        let r1 = l.add("/a.md", .mentioned, at: 1)
        #expect(r1)
        let r2 = l.add("/b.md", .mentioned, at: 2)
        #expect(r2)
        let r3 = l.add("/a.md", .mentioned, at: 3)
        #expect(!r3)          // a mention does not move it
        #expect(l.items.map(\.path) == ["/b.md", "/a.md"])
        let r4 = l.add("/a.md", .edited, at: 4)
        #expect(r4)               // an edit moves it to the top
        #expect(l.items.map(\.path) == ["/a.md", "/b.md"])
        #expect(l.items[0].source == .edited)
    }

    @Test func capAndDismiss() {
        var l = DocList()
        for i in 0..<25 { l.add("/\(i).md", .mentioned, at: Double(i)) }
        #expect(l.items.count == DocList.cap)
        #expect(l.items.first?.path == "/24.md")
        #expect(l.items.last?.path == "/5.md")   // newest first, the oldest five dropped
        l.dismiss("/24.md", at: 29)
        let r5 = l.add("/24.md", .mentioned, at: 30)
        #expect(!r5)         // stays gone on mentions
        let r6 = l.add("/24.md", .edited, at: 31)
        #expect(r6)             // back when edited
        #expect(l.dismissed.isEmpty)
        l.dismiss("/23.md")
        l.clear()
        #expect(l.items.isEmpty && l.dismissed.isEmpty)
    }

    @Test func dismissAllKeepsThemOutUntilEdited() {
        var l = DocList()
        l.add("/a.md", .mentioned, at: 1)
        l.add("/b.md", .edited, at: 2)
        l.dismissAll(at: 2.5)
        #expect(l.items.isEmpty)
        let again = l.add("/a.md", .mentioned, at: 3)
        #expect(!again)
        let fresh = l.add("/c.md", .mentioned, at: 4)
        #expect(fresh)
        let edited = l.add("/b.md", .edited, at: 5)
        #expect(edited && l.items.map(\.path) == ["/b.md", "/c.md"])
        // An edit received before the dismissal but added after it stays out.
        l.dismiss("/c.md", at: 10)
        let late = l.add("/c.md", .edited, at: 9)
        #expect(!late && l.items.map(\.path) == ["/b.md"])
    }
}

@Suite struct TrackQueueTests {
    @Test func burstKeepsEveryPath() {
        var q = TrackQueue()
        let r7 = q.add("/p/plan.md", tty: "ttys1")
        #expect(r7)            // starts a lookup
        let r8 = q.add("/p/notes.md", tty: "ttys1")
        #expect(!r8)          // joins it
        let r9 = q.add("/p/plan.md", tty: "ttys1")
        #expect(!r9)
        let r10 = q.add("/q/x.md", tty: "ttys2")
        #expect(r10)
        #expect(q.take(tty: "ttys1").map(\.path) == ["/p/notes.md", "/p/plan.md"])   // a repeat moves to the end
        #expect(q.take(tty: "ttys1").isEmpty)
        for i in 0..<30 { _ = q.add("/\(i).md", tty: "t") }
        let all = q.take(tty: "t")
        #expect(all.count == TrackQueue.capPerTTY && all.last?.path == "/29.md")
    }
}

@Suite struct ResolveCacheTests {
    @Test func hitsMissesAndCap() {
        var c = ResolveCache()
        c.store("a.md", "/r/a.md", now: 0)
        c.store("b.md", nil, now: 0)
        #expect(c.lookup("a.md", now: 100) == .hit("/r/a.md"))
        #expect(c.lookup("b.md", now: 5) == .miss)
        #expect(c.lookup("b.md", now: 11) == .unknown)       // misses expire
        c.store("x.md", "/r/x.md", now: 0)
        c.store("x.md", nil, now: 1)                          // a later miss replaces a hit
        #expect(c.lookup("x.md", now: 2) == .miss)
        for i in 0..<ResolveCache.cap { c.store("k\(i)", "/k\(i)", now: 1) }
        #expect(c.lookup("a.md", now: 1) == .unknown)          // oldest dropped
        #expect(c.lookup("k499", now: 1) == .hit("/k499"))
        // Recent misses past the cap: the newest are kept.
        for i in 0...ResolveCache.cap { c.store("m\(i)", nil, now: 20 + Double(i) / 1000) }
        #expect(c.lookup("m0", now: 21) == .unknown)
        #expect(c.lookup("m\(ResolveCache.cap)", now: 21) == .miss)
    }
}

@Suite struct DockLayoutTests {
    @Test func rightPartClamped() {
        let area = CGRect(x: 100, y: 50, width: 1000, height: 600)
        #expect(DockLayout.frame(area: area, fraction: 0.5) == CGRect(x: 600, y: 50, width: 500, height: 600))
        #expect(DockLayout.frame(area: area, fraction: 0.1).width == 320)       // min fraction 0.3 is 300, min width 320
        #expect(DockLayout.frame(area: area, fraction: 2).width == 1000)
        #expect(DockLayout.frame(area: area, fraction: .nan).width == 500)
        #expect(DockLayout.frame(area: CGRect(x: 0, y: 0, width: 200, height: 100), fraction: 0.5).width == 200)
        let screen = CGRect(x: 0, y: 0, width: 900, height: 2000)
        #expect(DockLayout.frame(area: area, fraction: 0.5, screen: screen) == CGRect(x: 500, y: 50, width: 400, height: 600))
        #expect(DockLayout.frame(area: area, fraction: 0.5, screen: CGRect(x: 5000, y: 0, width: 10, height: 10)) == .zero)
    }
}

@Suite struct TrackRequestTests {
    @Test func trackOpAndTerminalKind() {
        let r = OpenRequest.parse(#"{"op":"track","path":"/Users/me/p/plan.md","line":"junk"}"#, realPath: { $0 }, isRegularFile: { _ in true })
        #expect(r == .success(OpenRequest(op: .track, path: "/Users/me/p/plan.md", line: nil, tmuxSocket: nil)))
        #expect(OpenRequest.parse(#"{"op":"close","path":"/a.md"}"#, realPath: { $0 }, isRegularFile: { _ in true }) == .failure(.badRequest))

        let exe: [pid_t: String] = [10: "/bin/zsh", 9: "/usr/bin/login", 8: "/Users/me/Library/Application Support/iTerm2/iTermServer-3.6.8",
                                    7: "/Applications/iTerm.app/Contents/MacOS/iTerm2", 20: "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal"]
        let parent: [pid_t: pid_t] = [10: 9, 9: 8, 8: 1, 30: 20, 40: 1]
        #expect(TerminalKind.of(10, parent: { parent[$0] }, executable: { exe[$0] }) == .iTerm2)    // via iTermServer
        #expect(TerminalKind.of(30, parent: { parent[$0] }, executable: { exe[$0] }) == .terminalApp)
        #expect(TerminalKind.of(40, parent: { parent[$0] }, executable: { exe[$0] }) == .unknown)
    }
}
