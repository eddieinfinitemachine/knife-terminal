import AppKit

// `--qa board|rows|recap …` (QAModes.swift): runs and exits before the app delegate exists, so no
// window, socket, session.json or activation; for checking the board and the recap call by hand.
if CommandLine.arguments.contains("--qa") {
    MainActor.assumeIsolated { QAModes.run(CommandLine.arguments) }
}

// Process entry runs on the main thread; hop onto the main actor explicitly.
// NSApplication.delegate is unowned — the top-level `delegate` keeps it alive.
let delegate = MainActor.assumeIsolated { () -> AppDelegate in
    let d = AppDelegate()
    let app = NSApplication.shared
    app.delegate = d
    app.setActivationPolicy(.regular)
    return d
}
_ = NSApplicationMain(CommandLine.argc, CommandLine.unsafeArgv)
