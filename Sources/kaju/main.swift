// Copyright 2026 Sagar Pandey. Licensed under the Apache License 2.0; see LICENSE and NOTICE.
import AppKit

// Writing to a helper or tool that has exited must not kill kaju.
signal(SIGPIPE, SIG_IGN)

// `kaju open <file>`: a command for the running kaju, not a second copy of the app.
if CommandLine.arguments.count > 1 && CommandLine.arguments[1] == "open" {
    exit(OpenCommand.run(Array(CommandLine.arguments.dropFirst(2))))
}
// `kaju track`: a Claude Code hook (see the README).
if CommandLine.arguments.count > 1 && CommandLine.arguments[1] == "track" {
    exit(TrackCommand.run())
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
