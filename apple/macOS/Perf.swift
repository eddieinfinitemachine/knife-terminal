import Foundation

/// Counters for what makes the app redraw, off unless `defaults write <bundle id> perfLog -bool true` (read once
/// at launch). When on, the 15 s timer writes one SessionLog line with the counts since the last one. When off,
/// nothing is logged and nothing watches the models; the bumps at the counting sites are the only cost.
/// Every bump is a plain integer add on the main thread: no lock, no allocation.
enum Perf {
    static let on = UserDefaults.standard.bool(forKey: "perfLog")

    static var hooks = 0          // agent hook events received on the socket
    static var tabChanges = 0     // TabModel.objectWillChange (watched only when on)
    static var windowChanges = 0  // KnifeWindowController.objectWillChange (watched only when on)
    static var sidebarBodies = 0  // SidebarView.body evaluated
    static var tabRowBodies = 0   // TabRow / ZachTabRow body evaluated
    static var projectRowBodies = 0 // ProjectRow.body evaluated
    static var outputChunks = 0   // terminal output chunks (KnifeTermView.dataReceived, counted on main)

    /// For a `let _ =` line at the top of a view body.
    static func sidebarBody() { sidebarBodies &+= 1 }
    static func tabRowBody() { tabRowBodies &+= 1 }
    static func projectRowBody() { projectRowBodies &+= 1 }

    /// The 15 s timer: one line with the counts since the last, then zero them.
    static func flush() {
        guard on else { return }
        SessionLog.log("perf 15s: hooks \(hooks), tab changes \(tabChanges), window changes \(windowChanges), "
            + "sidebar bodies \(sidebarBodies), tab rows \(tabRowBodies), project rows \(projectRowBodies), output chunks \(outputChunks)")
        hooks = 0; tabChanges = 0; windowChanges = 0; sidebarBodies = 0; tabRowBodies = 0; projectRowBodies = 0; outputChunks = 0
    }
}
