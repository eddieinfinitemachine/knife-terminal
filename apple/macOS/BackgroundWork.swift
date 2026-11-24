/// What a tab's agent left running after its own turn ended: sub-agents it started that haven't
/// finished, and shell commands it put in the background (a dev server, a watcher). AppModel's
/// hook handling sets `agents`; the process scan sets `commands`. Empty = nothing left running.
/// Styles that draw a background dot read it (see UserStyle); the house style ignores it.
struct BackgroundWork: Equatable {
    var agents = 0              // sub-agents still running after the main turn's Stop
    var commands: [String] = [] // what each background shell command runs, one line each, ≤80 chars
    var isEmpty: Bool { agents == 0 && commands.isEmpty }
}
