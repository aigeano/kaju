// Copyright 2026 Sagar Pandey. Licensed under the Apache License 2.0; see LICENSE and NOTICE.
import Darwin
import Foundation
import KajuCore

/// The socket `kaju open` talks to. Only the same user can connect. A request
/// names a file to open, nothing else; kaju finds the caller's pane itself from
/// the caller's process, and replies `ok`, `unbound` or `error: ...`.
final class OpenServer {
    static var socketPath: String {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("kaju/kaju.sock").path
    }

    /// Bind the request to a pane (called on kaju's work queue) and open the viewer.
    var handle: ((OpenRequest, ProcessWalk.Hit?, uid_t) -> String)?

    private var listener: Int32 = -1
    private let queue = DispatchQueue(label: "kaju.open-server")

    func start() {
        let path = Self.socketPath
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        chmod(dir, 0o700)
        if FileManager.default.fileExists(atPath: path) {
            let other = Self.connect(path)
            if other >= 0 {   // another kaju answers there: leave it alone
                Darwin.close(other)
                Log.info("open socket in use by another kaju; kaju open goes to that one")
                return
            }
            unlink(path)
        }
        guard var addr = Self.address(path) else { return }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        let old = umask(0o077)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        umask(old)
        guard bound == 0, listen(fd, 8) == 0 else {
            Log.info("open socket: could not listen (errno \(errno))")
            Darwin.close(fd)
            return
        }
        listener = fd
        Thread.detachNewThread { [weak self] in self?.acceptLoop(fd) }
        Log.info("open socket ready")
    }

    private func acceptLoop(_ fd: Int32) {
        while true {
            let c = accept(fd, nil, nil)
            if c < 0 {   // keep serving; out of descriptors: wait a little for some to free up
                if errno == EMFILE || errno == ENFILE { usleep(200_000) }
                continue
            }
            queue.async { [weak self] in
                self?.serve(c)
                Darwin.close(c)
            }
        }
    }

    private func serve(_ c: Int32) {
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(c, &uid, &gid) == 0, uid == getuid() else { return }
        var pid: pid_t = 0
        var len = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(c, SOL_LOCAL, LOCAL_PEERPID, &pid, &len) == 0, pid > 0 else { return }
        let reply: String
        if let line = Self.readLine(c, max: OpenRequest.maxBytes + 1, within: 2) {
            switch OpenRequest.parse(line, isRegularFile: DocPath.isRegularFile) {
            case .success(let req) where req.op == .track:
                reply = "error: bad request"   // the document tray is not built yet
            case .success(let req):
                // Walk the caller's processes before replying, while the caller is still alive.
                let hit = ProcessWalk.firstTTY(from: pid, parent: Self.parent, tty: Self.tty)
                reply = handle?(req, hit, uid) ?? "error: kaju is not ready"
            case .failure(.tooLong): reply = "error: request too long"
            case .failure(.notMarkdown): reply = "error: not a markdown file (.md or .markdown)"
            case .failure(.notFound): reply = "error: file not found"
            case .failure(.badRequest): reply = "error: bad request"
            }
        } else {
            reply = "error: no request"
        }
        _ = (reply + "\n").withCString { send(c, $0, strlen($0), 0) }
    }

    // MARK: helpers shared with the command

    static func address(_ path: String) -> sockaddr_un? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { b in bytes.withUnsafeBytes { b.copyMemory(from: $0) } }
        return addr
    }

    /// A connected socket, or -1 with `errno` set.
    static func connect(_ path: String) -> Int32 {
        guard var addr = address(path) else { errno = ENAMETOOLONG; return -1 }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        if ok != 0 { let e = errno; Darwin.close(fd); errno = e; return -1 }
        return fd
    }

    /// One line (without the newline), at most `max` bytes, read within `seconds` in all, or nil if nothing came.
    static func readLine(_ fd: Int32, max: Int, within seconds: Double) -> String? {
        let deadline = Date().addingTimeInterval(seconds)
        var data = Data()
        var byte: UInt8 = 0
        while data.count < max {
            let left = deadline.timeIntervalSinceNow
            if left <= 0 { break }
            var tv = timeval(tv_sec: Int(left), tv_usec: Int32((left - Double(Int(left))) * 1_000_000))
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            if recv(fd, &byte, 1, 0) <= 0 || byte == 0x0A { break }
            data.append(byte)
        }
        return data.isEmpty ? nil : String(decoding: data, as: UTF8.self)
    }

    private static func info(_ pid: pid_t) -> kinfo_proc? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info
    }

    static func parent(_ pid: pid_t) -> pid_t? { info(pid).map { $0.kp_eproc.e_ppid } }

    static func executable(_ pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)
        return proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : nil
    }

    static func tty(_ pid: pid_t) -> String? {
        guard let dev = info(pid)?.kp_eproc.e_tdev, dev != -1, let name = devname(dev, S_IFCHR) else { return nil }
        let s = String(cString: name)
        return s == "??" ? nil : s
    }
}

/// `kaju open <file> [--line N]`: ask the running kaju to open a markdown file
/// in its viewer, bound to the Claude Code session this command runs in.
enum OpenCommand {
    static func run(_ args: [String]) -> Int32 {
        var file: String?
        var line: Int?
        var i = 0
        while i < args.count {
            if args[i] == "--line", i + 1 < args.count, let n = Int(args[i + 1]), n > 0 { line = n; i += 2; continue }
            if args[i] == "-h" || args[i] == "--help" { file = nil; break }
            if file == nil { file = args[i] } else { file = nil; break }
            i += 1
        }
        guard let file else {
            FileHandle.standardError.write(Data("usage: kaju open <file.md> [--line N]\n".utf8))
            return 2
        }
        let abs = file.hasPrefix("/") ? file : FileManager.default.currentDirectoryPath + "/" + file
        var req: [String: Any] = ["op": "open", "path": URL(fileURLWithPath: abs).standardized.path]
        if let line { req["line"] = line }
        if let t = ProcessInfo.processInfo.environment["TMUX"], !t.isEmpty { req["tmux"] = t }
        guard let json = try? JSONSerialization.data(withJSONObject: req) else { return 1 }
        let fd = OpenServer.connect(OpenServer.socketPath)
        guard fd >= 0 else {
            let why = errno == EPERM || errno == EACCES
                ? "kaju open is not allowed to reach kaju's socket. In Claude Code, allow it in the sandbox settings (see kaju's README).\n"
                : "kaju is not running.\n"
            FileHandle.standardError.write(Data(why.utf8))
            return 1
        }
        defer { Darwin.close(fd) }
        let out = json + Data([0x0A])
        _ = out.withUnsafeBytes { send(fd, $0.baseAddress, out.count, 0) }
        // Up to 30 seconds: the first open from a terminal may wait on a macOS permission prompt.
        guard let reply = OpenServer.readLine(fd, max: 1024, within: 30), !reply.isEmpty else {
            FileHandle.standardError.write(Data("kaju did not answer.\n".utf8))
            return 1
        }
        switch reply {
        case "ok":
            print("Opened in kaju.")
            return 0
        case "unbound":
            print("Opened in kaju, but not linked to this Claude Code session, so comments cannot be sent from it.")
            return 0
        default:
            FileHandle.standardError.write(Data("kaju: \(reply.hasPrefix("error: ") ? String(reply.dropFirst(7)) : reply)\n".utf8))
            return 1
        }
    }
}
