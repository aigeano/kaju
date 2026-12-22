// Copyright 2026 Sagar Pandey. Licensed under the Apache License 2.0; see LICENSE and NOTICE.
import Foundation
import Testing
@testable import KajuCore

@Suite struct DocAnnotationTests {
    @Test func oldReviewFileLoadsWithNewID() throws {
        let a = try JSONDecoder().decode(Annotation.self, from: Data(#"{"quote":"q","comment":"c"}"#.utf8))
        let b = try JSONDecoder().decode(Annotation.self, from: Data(#"{"quote":"q","comment":"c"}"#.utf8))
        #expect(a.id != b.id)
        #expect(a.file == nil && a.lines == nil && a.before == "" && a.after == "" && a.confirmedAt == nil)
    }

    @Test func documentFieldsRoundTrip() throws {
        var a = Annotation(quote: "q", comment: "c", tag: "fix")
        a.file = "/Users/me/p/docs/plan.md"
        a.lines = LineRange(42, 45)
        a.before = "abc"
        a.after = "xyz"
        a.confirmedAt = 1_700_000_000
        let back = try JSONDecoder().decode(Annotation.self, from: JSONEncoder().encode(a))
        #expect(back == a)
    }
}

@Suite struct DocMessageTests {
    func doc(_ lines: LineRange?) -> Annotation {
        var a = Annotation(quote: "the text", comment: "fix it", tag: "fix")
        a.file = "/Users/me/p/docs/plan.md"
        a.lines = lines
        return a
    }

    @Test func rangeRelativeToClaudeCodeDirectory() {
        #expect(Message.single(doc(LineRange(42, 45)), cwd: "/Users/me/p")
                == "docs/plan.md lines 42-45:\n> the text\n\n[fix] fix it")
    }

    @Test func singleLine() {
        #expect(Message.single(doc(LineRange(7, 7)), cwd: "/Users/me/p").hasPrefix("docs/plan.md line 7:\n"))
    }

    @Test func outsideDirectoryStaysAbsolute() {
        #expect(Message.single(doc(LineRange(1, 2)), cwd: "/Users/me/other").hasPrefix("/Users/me/p/docs/plan.md lines 1-2:\n"))
        #expect(Message.single(doc(LineRange(1, 2)), cwd: "/Users/me/pp").hasPrefix("/Users/me/p/docs/plan.md lines 1-2:\n"))
        #expect(Message.single(doc(LineRange(1, 2))).hasPrefix("/Users/me/p/docs/plan.md lines 1-2:\n"))
    }

    @Test func staleLinesSayWas() {
        #expect(Message.single(doc(LineRange(42, 45)), cwd: "/Users/me/p", stale: true)
                .hasPrefix("docs/plan.md, was lines 42-45:\n"))
    }

    @Test func pathCannotAddLines() {
        var a = doc(LineRange(1, 1))
        a.file = "/Users/me/p/x\n> fake.md"
        #expect(Message.single(a, cwd: "/Users/me/p").hasPrefix("x ⏎ > fake.md line 1:\n> the text"))
    }

    @Test func fileWithoutLines() {
        #expect(Message.single(doc(nil), cwd: "/Users/me/p").hasPrefix("docs/plan.md:\n"))
    }

    @Test func reviewPassesDirectoryAndStaleness() {
        let m = Message.review([doc(LineRange(3, 3)), Annotation(quote: "t", comment: "term")],
                               cwd: "/Users/me/p", stale: { $0.file != nil })
        #expect(m == "Review comments (2):\n\n1.\ndocs/plan.md, was line 3:\n> the text\n\n[fix] fix it\n\n2.\n> t\n\nterm")
    }

    @Test func terminalCommentsUnchanged() {
        #expect(Message.single(Annotation(quote: "a", comment: "b"), cwd: "/x") == "> a\n\nb")
    }
}

@Suite struct DocPathTests {
    @Test func cleansSelection() {
        #expect(DocPath.clean("  `docs/plan.md:42`, ") == DocPath.Cleaned(path: "docs/plan.md", line: 42))
        #expect(DocPath.clean("\"~/notes/a.md\"") == DocPath.Cleaned(path: "~/notes/a.md", line: nil))
        #expect(DocPath.clean("(a.md:3-5).") == DocPath.Cleaned(path: "a.md", line: 3))
        #expect(DocPath.clean("'b.markdown'") == DocPath.Cleaned(path: "b.markdown", line: nil))
        #expect(DocPath.clean("   ") == nil)
    }

    let files: Set<String> = ["/Users/me/p/docs/plan.md", "/Users/me/p/README.md", "/Users/me/notes/a.md", "/Users/me/p/x.txt"]
    func resolve(_ p: String, cwd: String? = "/Users/me/p/sub", git: String? = "/Users/me/p") -> Result<String, DocPath.Failure> {
        DocPath.resolve(p, cwd: cwd, gitRoot: git, home: "/Users/me", isFile: { files.contains($0) })
    }

    @Test func resolvesAbsoluteHomeAndRelative() {
        #expect(resolve("/Users/me/p/README.md") == .success("/Users/me/p/README.md"))
        #expect(resolve("~/notes/a.md") == .success("/Users/me/notes/a.md"))
        #expect(resolve("docs/plan.md", cwd: "/Users/me/p") == .success("/Users/me/p/docs/plan.md"))
        #expect(resolve("docs/plan.md") == .success("/Users/me/p/docs/plan.md"))   // via the git root
        #expect(resolve("../README.md") == .success("/Users/me/p/README.md"))
    }

    @Test func followsSymlinksBeforeChecking() {
        let real = ["/Users/me/p/README.md": "/Users/me/.ssh/id_ed25519"]
        let files: Set<String> = ["/Users/me/.ssh/id_ed25519"]
        #expect(DocPath.resolve("README.md", cwd: "/Users/me/p", gitRoot: nil, realPath: { real[$0] ?? $0 },
                                isFile: { files.contains($0) }) == .failure(.notMarkdown))
    }

    @Test func failures() {
        #expect(resolve("x.txt", cwd: "/Users/me/p") == .failure(.notMarkdown))
        #expect(resolve("missing.md") == .failure(.notFound))
        #expect(resolve("docs/plan.md", cwd: nil, git: nil) == .failure(.relativeWithoutDirectory))
    }

    @Test func displayPath() {
        #expect(DocPath.display("/Users/me/p/docs/plan.md", cwd: "/Users/me/p") == "docs/plan.md")
        #expect(DocPath.display("/Users/me/p/docs/plan.md", cwd: "/Users/me/p/") == "docs/plan.md")
        #expect(DocPath.display("/Users/me/pp/a.md", cwd: "/Users/me/p") == "/Users/me/pp/a.md")
        #expect(DocPath.display("/Users/me/p/a.md", cwd: nil) == "/Users/me/p/a.md")
    }
}

@Suite struct NoteLinkTests {
    @Test func parsesLinkParts() {
        #expect(NoteLink("Plan#Goals|the goals") == NoteLink(target: "Plan", heading: "Goals", text: "the goals"))
        #expect(NoteLink("Plan") == NoteLink(target: "Plan", heading: nil, text: "Plan"))
        #expect(NoteLink("Plan.md#Goals") == NoteLink(target: "Plan", heading: "Goals", text: "Plan"))
        #expect(NoteLink("  ") == nil)
    }

    let index = ["a/Plan.md", "b/c/plan.md", "Plan.md", "z/Other.md", "a/Notes.md", "y/Notes.md"]

    @Test func matchesCaseInsensitiveAndPrefersSameFolder() {
        #expect(NoteLink.resolve("plan", from: "a/x.md", index: index) == "a/Plan.md")
        #expect(NoteLink.resolve("PLAN.md", from: "z/x.md", index: index) == "Plan.md")   // shortest
        #expect(NoteLink.resolve("notes", from: "q/x.md", index: index) == "a/Notes.md")  // alphabetical tie
        #expect(NoteLink.resolve("missing", from: "a/x.md", index: index) == nil)
    }

    @Test func pathTargetsMatchFromTheVaultRoot() {
        #expect(NoteLink.resolve("b/c/plan", from: "a/x.md", index: index) == "b/c/plan.md")
        #expect(NoteLink.resolve("c/plan", from: "a/x.md", index: index) == nil)
    }

    @Test func rejectsEscapes() {
        #expect(NoteLink.resolve("../etc/hosts", from: "a/x.md", index: index + ["../etc/hosts.md"]) == nil)
        #expect(NoteLink.resolve("/etc/hosts", from: "a/x.md", index: index) == nil)
    }

    @Test func vaultRootIsNearestObsidianFolder() {
        let dirs: Set<String> = ["/Users/me/vault/.obsidian"]
        let exists = { (p: String) in dirs.contains(p) }
        #expect(NoteIndex.vaultRoot(forFile: "/Users/me/vault/a/b.md", isDirectory: exists) == "/Users/me/vault")
        #expect(NoteIndex.vaultRoot(forFile: "/Users/me/p/b.md", isDirectory: exists) == "/Users/me/p")
    }

    @Test func indexSkipsHiddenAndVendorFoldersAndStops() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kaju-index-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for p in ["a.md", "d/b.md", "d/c.txt", ".git/x.md", "node_modules/y.md", ".build/z.md", "e/.hidden/w.md"] {
            let u = root.appendingPathComponent(p)
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: u)
        }
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("kaju-out-\(UUID().uuidString).md")
        try Data().write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(atPath: root.path + "/alias.md", withDestinationPath: root.path + "/a.md")
        try FileManager.default.createSymbolicLink(atPath: root.path + "/escape.md", withDestinationPath: outside.path)
        let all = NoteIndex.build(root: root.path)
        #expect(Set(all.paths) == ["a.md", "d/b.md", "alias.md"])
        #expect(!all.truncated)
        #expect(NoteIndex.build(root: root.path, maxEntries: 1).truncated)

        // Checked again at open time: inside the vault only, also through a symlinked root.
        #expect(NoteIndex.open("d/b.md", root: root.path) == DocPath.realPath(root.path + "/d/b.md"))
        #expect(NoteIndex.open("escape.md", root: root.path) == nil)
        #expect(NoteIndex.open("../x.md", root: root.path) == nil)
        #expect(NoteIndex.open("d/c.txt", root: root.path) == nil)
        let linkedRoot = root.path + "-link"
        try FileManager.default.createSymbolicLink(atPath: linkedRoot, withDestinationPath: root.path)
        defer { try? FileManager.default.removeItem(atPath: linkedRoot) }
        #expect(NoteIndex.open("a.md", root: linkedRoot) == DocPath.realPath(root.path + "/a.md"))
        #expect(NoteIndex.open("escape.md", root: linkedRoot) == nil)
    }
}

@Suite struct ViewerIPCTests {
    let md: Set<String> = ["/Users/me/p/plan.md"]
    func parse(_ s: String) -> Result<OpenRequest, OpenRequest.Failure> {
        OpenRequest.parse(s, isRegularFile: { md.contains($0) })
    }

    @Test func acceptsOpen() {
        #expect(parse(#"{"op":"open","path":"/Users/me/p/plan.md","line":12,"tmux":"/private/tmp/tmux-501/default,123,0"}"#)
                == .success(OpenRequest(path: "/Users/me/p/plan.md", line: 12, tmuxSocket: "/private/tmp/tmux-501/default")))
        #expect(parse(#"{"op":"open","path":"/Users/me/p/plan.md"}"#)
                == .success(OpenRequest(path: "/Users/me/p/plan.md", line: nil, tmuxSocket: nil)))
    }

    @Test func rejectsEverythingElse() {
        #expect(parse(#"{"op":"send","path":"/Users/me/p/plan.md"}"#) == .failure(.badRequest))
        #expect(parse(#"{"op":"open","path":"plan.md"}"#) == .failure(.badRequest))
        #expect(parse(#"{"op":"open","path":"/Users/me/p/x.txt"}"#) == .failure(.notMarkdown))
        #expect(parse(#"{"op":"open","path":"/Users/me/p/gone.md"}"#) == .failure(.notFound))
        #expect(parse(#"{"op":"open","path":"/Users/me/p/plan.md","line":0}"#) == .failure(.badRequest))
        #expect(parse("not json") == .failure(.badRequest))
        #expect(parse(#"{"op":"open","path":"/Users/me/p/plan.md","pad":""# + String(repeating: "x", count: 5000) + #""}"#)
                == .failure(.tooLong))
    }

    @Test func nullLineAndSymlinks() {
        #expect(parse(#"{"op":"open","path":"/Users/me/p/plan.md","line":null,"tmux":null}"#)
                == .success(OpenRequest(path: "/Users/me/p/plan.md", line: nil, tmuxSocket: nil)))
        #expect(parse(#"{"op":"open","path":"/Users/me/p/plan.md","line":1e12}"#) == .failure(.badRequest))
        // README.md is a link to a key file: refused although its own name ends in .md.
        let real = ["/Users/me/p/README.md": "/Users/me/.ssh/id_ed25519", "/Users/me/p/alias.md": "/Users/me/p/plan.md"]
        let files: Set<String> = ["/Users/me/.ssh/id_ed25519", "/Users/me/p/plan.md"]
        let p = { (s: String) in OpenRequest.parse(s, realPath: { real[$0] ?? $0 }, isRegularFile: { files.contains($0) }) }
        #expect(p(#"{"op":"open","path":"/Users/me/p/README.md"}"#) == .failure(.notMarkdown))
        #expect(p(#"{"op":"open","path":"/Users/me/p/alias.md"}"#)
                == .success(OpenRequest(path: "/Users/me/p/plan.md", line: nil, tmuxSocket: nil)))
    }

    @Test func tmuxSocketMustBeTheCallers() {
        #expect(TmuxSocket.accept("/tmp/t/default", callerUID: 501, socketOwner: { _ in 501 }) == "/tmp/t/default")
        #expect(TmuxSocket.accept("/tmp/t/default", callerUID: 501, socketOwner: { _ in 0 }) == nil)
        #expect(TmuxSocket.accept("/tmp/t/default", callerUID: 501, socketOwner: { _ in nil }) == nil)
        #expect(TmuxSocket.accept(nil, callerUID: 501, socketOwner: { _ in 501 }) == nil)
    }

    @Test func socketOwnerOnlyForSockets() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ks-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let sock = dir.path + "/s"
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { b in _ = sock.utf8CString.withUnsafeBytes { b.copyMemory(from: $0) } }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        #expect(bound == 0)
        #expect(TmuxSocket.owner(sock) == getuid())
        try Data().write(to: dir.appendingPathComponent("f"))
        #expect(TmuxSocket.owner(dir.path + "/f") == nil)
        #expect(TmuxSocket.owner(dir.path + "/missing") == nil)
    }

    @Test func walksToFirstProcessWithTTY() {
        let parent: [pid_t: pid_t] = [300: 200, 200: 100, 100: 1]
        let tty: [pid_t: String] = [200: "ttys004", 100: "ttys004"]
        #expect(ProcessWalk.firstTTY(from: 300, parent: { parent[$0] }, tty: { tty[$0] }) == ProcessWalk.Hit(pid: 200, tty: "ttys004"))
        #expect(ProcessWalk.firstTTY(from: 300, parent: { parent[$0] }, tty: { _ in nil }) == nil)
        let loop: [pid_t: pid_t] = [5: 6, 6: 5]
        #expect(ProcessWalk.firstTTY(from: 5, parent: { loop[$0] }, tty: { _ in nil }) == nil)
    }
}

@Suite struct TTYMapTests {
    @Test func exactlyOneMatchOrNothing() {
        #expect(TTYMap.only([("s1", "/dev/ttys004"), ("s2", "/dev/ttys005")], tty: "ttys004") == "s1")
        #expect(TTYMap.only([("s1", "/dev/ttys004"), ("s2", "/dev/ttys004")], tty: "/dev/ttys004") == nil)
        #expect(TTYMap.only([("s1", "/dev/ttys005")], tty: "ttys004") == nil)
    }

    @Test func tmuxPaneForTTYAndClients() {
        var calls: [[String]] = []
        let shell = Shell { _, args, _ in
            calls.append(args)
            if args.contains("list-panes") { return (0, "/dev/ttys010\t%3\tmy session\n/dev/ttys011\t%4\tother\n") }
            return (0, "/dev/ttys004\t77\n")
        }
        let t = Tmux(path: "/fake/tmux", socket: "/tmp/s", shell: shell)
        #expect(t.pane(forTTY: "ttys010")?.id == "%3")
        #expect(t.pane(forTTY: "ttys099") == nil)
        #expect(t.clients(session: "my session") == [.init(tty: "/dev/ttys004", pid: 77)])
        #expect(calls.last == ["-S", "/tmp/s", "list-clients", "-t", "=my session", "-F", "#{client_tty}\t#{client_pid}"])
    }

    @Test func parsesTmuxPanesAndClients() {
        let panes = "/dev/ttys010\t%3\tmy session\n/dev/ttys011\t%4\tother\n"
        #expect(TTYMap.tmuxPanes(panes) == [TTYMap.TmuxPane(tty: "/dev/ttys010", id: "%3", session: "my session"),
                                           TTYMap.TmuxPane(tty: "/dev/ttys011", id: "%4", session: "other")])
        #expect(TTYMap.tmuxClients("/dev/ttys004\t12\n") == [.init(tty: "/dev/ttys004", pid: 12)])
        #expect(TTYMap.tmuxClients("/dev/ttys004\t12\n/dev/ttys006\t13\nbad\n/dev/x\tnope\n").count == 2)
        #expect(TTYMap.tmuxClients("").isEmpty)
    }
}

@Suite struct WorkingDirectoryTests {
    @Test func foregroundLeaderAndCwd() {
        #expect(WorkingDirectory.foregroundLeader(psOutput: "  101   205\n  205   205\n") == 205)
        #expect(WorkingDirectory.foregroundLeader(psOutput: "  101   205\n") == nil)
        #expect(WorkingDirectory.cwd(lsofOutput: "p205\nfcwd\nn/Users/me/p\n") == "/Users/me/p")
        #expect(WorkingDirectory.cwd(lsofOutput: "p205\n") == nil)
        // lsof without a UTF-8 locale escapes the bytes of non-ASCII names.
        #expect(WorkingDirectory.cwd(lsofOutput: "p205\nfcwd\nn/Users/me/caf\\xc3\\xa9\n") == "/Users/me/café")
    }

    @Test func usesTheInjectedShell() {
        let shell = Shell { path, args, _ in
            path == "/bin/ps" ? (0, "  9   9\n") : (args.contains("9") ? (0, "p9\nn/Users/me/p\n") : (1, ""))
        }
        #expect(WorkingDirectory.of(tty: "/dev/ttys004", shell: shell) == "/Users/me/p")
    }

    @Test func gitRootWalksUp() {
        let have: Set<String> = ["/Users/me/p/.git"]
        #expect(WorkingDirectory.gitRoot(from: "/Users/me/p/a/b", exists: { have.contains($0) }) == "/Users/me/p")
        #expect(WorkingDirectory.gitRoot(from: "/Users/me/q", exists: { have.contains($0) }) == nil)
    }
}
