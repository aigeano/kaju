// Copyright 2026 Sagar Pandey. Licensed under the Apache License 2.0; see LICENSE and NOTICE.
import AppKit
import KajuCore

/// cmux, through its `cmux` CLI. The pane is the focused terminal surface; cmux
/// reports its tty, so delivery submits only after the liveness check passed.
/// Pasting goes over cmux's socket, so no Accessibility permission is needed.
final class CmuxAdapter: TerminalAdapter {
    let name = "cmux"
    let bundleIDs: Set<String> = [Cmux.bundleID]
    let cmux: Cmux

    init(cmux: Cmux) { self.cmux = cmux }

    func target(app: NSRunningApplication) -> Target? {
        guard let s = cmux.snapshot()?.active else { return nil }
        return target(s, app: app)
    }

    /// A target for a known surface (used when restoring a review).
    func target(surfaceRef ref: String, app: NSRunningApplication) -> Target? {
        cmux.surface(ref).map { target($0, app: app) }
    }

    private func target(_ s: Cmux.Surface, app: NSRunningApplication) -> Target {
        let label = [s.workspaceTitle, s.title].filter { !$0.isEmpty }.joined(separator: " · ")
        return Target(key: "cmux:\(s.ref)", label: label.isEmpty ? "cmux" : label, bundleID: Cmux.bundleID,
                      pid: app.processIdentifier, tty: s.tty,
                      windowID: System.frontWindow(pid: app.processIdentifier)?.0,
                      ref: ["cmuxSurface": s.ref])
    }

    private func surface(_ t: Target) -> Cmux.Surface? { t.ref["cmuxSurface"].flatMap(cmux.surface) }

    func selectionAnchor(_ t: Target, clipboard: String) -> NSPoint? { nil }
    func visibleText(_ t: Target) -> String? { t.ref["cmuxSurface"].flatMap(cmux.visibleText) }
    func windowFrame(_ t: Target) -> NSRect? { t.windowID.flatMap(System.frame(ofWindow:)) }
    func isTabSelected(_ t: Target) -> Bool { surface(t)?.shown ?? false }

    func isClaudeRunning(_ t: Target) -> Bool? {
        // Re-read the tty: the surface may be gone, or its tty reused by another tab.
        guard let s = surface(t) else { return false }
        return Liveness.claudeInForeground(tty: s.tty)
    }

    func activate(_ t: Target) {
        if let s = surface(t) { cmux.focus(s) }
        System.activate(pid: t.pid)
    }

    func deliver(_ text: String, to t: Target, mode: DeliveryMode) -> DeliveryResult {
        guard let ref = t.ref["cmuxSurface"] else { return .failed("cmux surface unknown.") }
        // Without bracketed paste cmux sends each newline as Enter, so multi-line text
        // goes only to a confirmed Claude Code; anything else gets one safe line.
        let body = mode == .submit ? text : Message.singleLine(text)
        // Multi-line text must not reach a shell if Claude Code exited since the coordinator's check.
        if mode == .submit, isClaudeRunning(t) != true {
            return .refused("Claude Code is not running in “\(t.label)”, so nothing was typed.")
        }
        guard cmux.paste(body, surface: ref) else {
            return .failed("cmux did not paste into “\(t.label)”. Its prompt may hold a draft, or a dialog is open.")
        }
        guard mode == .submit else { return .pasted }
        Thread.sleep(forTimeInterval: 0.2)
        // Check again right before Return: Claude Code still in the foreground.
        guard isClaudeRunning(t) == true else { return .pasted }
        return cmux.pressEnter(surface: ref) ? .sent : .pasted
    }
}
