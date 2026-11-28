// Copyright 2026 Sagar Pandey. Licensed under the Apache License 2.0; see LICENSE and NOTICE.
import Foundation

/// cmux support, through the `cmux` command-line tool (which talks to the app over its socket).
/// cmux reports each terminal surface's tty, so the liveness check works as in Terminal.app.
public struct Cmux {
    public var path: String
    public var shell: Shell

    public init(path: String, shell: Shell = .system) {
        self.path = path
        self.shell = shell
    }

    public static let bundleID = "com.cmuxterm.app"

    /// Find the CLI inside the app bundle (it is not always on PATH).
    public static func locate(fileExists: (String) -> Bool = FileManager.default.isExecutableFile(atPath:)) -> String? {
        let home = NSHomeDirectory()
        let candidates = ["/Applications/cmux.app/Contents/Resources/bin/cmux",
                          "\(home)/Applications/cmux.app/Contents/Resources/bin/cmux",
                          "/opt/homebrew/bin/cmux", "/usr/local/bin/cmux"]
        return candidates.first(where: fileExists)
    }

    /// A terminal surface (a tab in a pane) as kaju sees it.
    public struct Surface: Equatable {
        public var ref: String        // "surface:12"
        public var tty: String        // "ttys007"
        public var title: String
        public var workspaceRef: String
        public var workspaceTitle: String
        public var paneRef: String
        public var windowRef: String
        /// Window visible, workspace selected in it, and surface selected in its pane.
        public var shown: Bool
    }

    public struct Snapshot: Equatable {
        /// The surface with keyboard focus, if it is a terminal.
        public var activeRef: String?
        public var surfaces: [String: Surface]
        public var active: Surface? { activeRef.flatMap { surfaces[$0] } }
    }

    /// Parse `cmux tree --all --json`.
    public static func parseTree(_ json: String) -> Snapshot? {
        guard let data = json.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        var surfaces: [String: Surface] = [:]
        for w in root["windows"] as? [[String: Any]] ?? [] {
            let windowRef = w["ref"] as? String ?? ""
            let windowVisible = w["visible"] as? Bool ?? false
            for ws in w["workspaces"] as? [[String: Any]] ?? [] {
                let wsSelected = ws["selected"] as? Bool ?? false
                for p in ws["panes"] as? [[String: Any]] ?? [] {
                    for s in p["surfaces"] as? [[String: Any]] ?? [] {
                        guard s["type"] as? String == "terminal", let ref = s["ref"] as? String,
                              let tty = s["tty"] as? String, !tty.isEmpty else { continue }
                        surfaces[ref] = Surface(
                            ref: ref, tty: tty, title: s["title"] as? String ?? "",
                            workspaceRef: ws["ref"] as? String ?? "", workspaceTitle: ws["title"] as? String ?? "",
                            paneRef: p["ref"] as? String ?? "", windowRef: windowRef,
                            shown: windowVisible && wsSelected && (s["selected_in_pane"] as? Bool ?? false))
                    }
                }
            }
        }
        let active = root["active"] as? [String: Any]
        let activeRef = active?["surface_type"] as? String == "terminal" ? active?["surface_ref"] as? String : nil
        return Snapshot(activeRef: activeRef, surfaces: surfaces)
    }

    public func snapshot() -> Snapshot? {
        shell.run(path, ["tree", "--all", "--json"]).flatMap(Cmux.parseTree)
    }

    public func surface(_ ref: String) -> Surface? { snapshot()?.surfaces[ref] }

    public func visibleText(_ ref: String) -> String? {
        shell.run(path, ["read-screen", "--surface", ref])
    }

    /// Bring a surface's window, workspace and pane to the front inside cmux.
    public func focus(_ s: Surface) {
        _ = shell.run(path, ["focus-window", "--window", s.windowRef])
        _ = shell.run(path, ["select-workspace", "--workspace", s.workspaceRef])
        _ = shell.run(path, ["focus-pane", "--pane", s.paneRef, "--workspace", s.workspaceRef])
    }

    /// Paste through cmux's ⌘V path (bracketed when the program asked for it). cmux refuses
    /// when the agent prompt holds a draft or a dialog is open; that comes back as false.
    public func paste(_ text: String, surface ref: String) -> Bool {
        shell.run(path, ["paste", "--surface", ref, "-"], input: text) != nil
    }

    public func pressEnter(surface ref: String) -> Bool {
        shell.run(path, ["send-key", "--surface", ref, "enter"]) != nil
    }
}
