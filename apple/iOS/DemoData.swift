import Foundation
import KnifeKit

// Screenshot/demo mode: launched with -knifeDemo the store skips CloudKit and
// shows rich realistic sessions exercising Markdown blocks, tool ledgers,
// interactive AskQuestion cards, permission prompts, terminal mode, and Duo split view.
enum DemoData {
    static var enabled: Bool { ProcessInfo.processInfo.arguments.contains("-knifeDemo") }
    static var openFirstTab: Bool { ProcessInfo.processInfo.arguments.contains("-knifeDemoOpen") }
    static var openTabIndex: Int {
        if ProcessInfo.processInfo.arguments.contains("-knifeDemoTab2") { return 1 }
        if ProcessInfo.processInfo.arguments.contains("-knifeDemoTab3") { return 2 }
        if ProcessInfo.processInfo.arguments.contains("-knifeDemoTab4") { return 3 }
        return -1
    }
    static var showTerminal: Bool { ProcessInfo.processInfo.arguments.contains("-knifeDemoTerminal") }
    static var altScreen: Bool { ProcessInfo.processInfo.arguments.contains("-knifeDemoAltScreen") }
    static var showUsage: Bool { ProcessInfo.processInfo.arguments.contains("-knifeDemoUsage") }
    static var showNewRequest: Bool { ProcessInfo.processInfo.arguments.contains("-knifeDemoNewRequest") }
    static var showSettings: Bool { ProcessInfo.processInfo.arguments.contains("-knifeDemoSettings") }

    static let projects: [ProjectRef] = [
        ProjectRef(
            name: "spoon-email",
            path: "/Users/me/GitHub/spoon-email",
            remote: "git@github.com:me/spoon-email.git",
            description: "Local-first fast email client with keyboard triage"
        ),
        ProjectRef(
            name: "polar-pairs",
            path: "/Users/me/GitHub/polar-pairs",
            remote: "git@github.com:me/polar-pairs.git",
            description: "Spatial matching puzzle game for iPhone Duo",
            runOn: "Mac Studio"
        ),
        ProjectRef(
            name: "cwandt.com",
            path: "/Users/me/GitHub/cwandt.com",
            remote: "git@github.com:me/cwandt.com.git",
            description: "Product catalog and storefront",
            runOn: "cloud"
        ),
    ]

    static let tabs: [MirroredTab] = [
        // Active — input needed (green)
        MirroredTab(
            id: "demo-1", tabId: 1,
            title: "im-creative-library | Creative library iPhone installation",
            emoji: "🍜",
            cwd: "/Users/me/Code/active/im-creative-library",
            order: 0, cols: 120, rows: 34,
            working: false, attention: true,
            styled: terminalScreen.encoded(),
            chat: ChatTranscript.encode(attentionChat) ?? Data(),
            updatedAt: Date().addingTimeInterval(-35)
        ),
        MirroredTab(
            id: "demo-2", tabId: 2,
            title: "im-creative-library | Reviewing Screenshot Image Error",
            emoji: "🍜",
            cwd: "/Users/me/Code/active/im-creative-library",
            order: 1, cols: 120, rows: 34,
            working: false, attention: false,
            styled: terminalScreen.encoded(),
            chat: ChatTranscript.encode(chat) ?? Data(),
            updatedAt: Date().addingTimeInterval(-180)
        ),
        // Active — working (blue pulsing)
        MirroredTab(
            id: "demo-3", tabId: 3,
            title: "job: Download this skill https://x.com/ibelic",
            emoji: "❄️",
            cwd: "/Users/me/.knife/jobs",
            order: 2, cols: 120, rows: 34,
            working: true, attention: false,
            styled: terminalScreen.encoded(),
            chat: ChatTranscript.encode(chat) ?? Data(),
            updatedAt: Date().addingTimeInterval(-12)
        ),
        MirroredTab(
            id: "demo-4", tabId: 4,
            title: "job: Install the creative library on my iPhone",
            emoji: "❄️",
            cwd: "/Users/me/.knife/jobs",
            order: 3, cols: 120, rows: 34,
            working: true, attention: false,
            styled: permissionTerminalScreen.encoded(),
            chat: ChatTranscript.encode(permissionChat) ?? Data(),
            updatedAt: Date().addingTimeInterval(-48)
        ),
        // Active — idle (gray)
        MirroredTab(
            id: "demo-5", tabId: 5,
            title: "knife-terminal | iOS App Redesign Improvement",
            emoji: "🔪",
            cwd: "/Users/me/Code/experiments/knife-terminal",
            order: 4, cols: 120, rows: 34,
            working: false, attention: false,
            styled: terminalScreen.encoded(),
            chat: ChatTranscript.encode(chat) ?? Data(),
            updatedAt: Date().addingTimeInterval(-90)
        ),
        MirroredTab(
            id: "demo-6", tabId: 6,
            title: "infinite-machine-crm | Chatbox UI Redesign Analysis",
            emoji: "∞",
            cwd: "/Users/me/Code/active/infinite-machine-crm",
            order: 5, cols: 120, rows: 34,
            working: false, attention: false,
            styled: terminalScreen.encoded(),
            chat: Data(),
            updatedAt: Date().addingTimeInterval(-1200)
        ),
        MirroredTab(
            id: "demo-7", tabId: 7,
            title: "can-you-start-a-claude-code | EPUB Reader App Development",
            emoji: "🤖",
            cwd: "/Users/me/Documents/Codex/can-you-start-a-claude-code",
            order: 6, cols: 120, rows: 34,
            working: false, attention: false,
            styled: terminalScreen.encoded(),
            chat: Data(),
            updatedAt: Date().addingTimeInterval(-2400)
        ),
        MirroredTab(
            id: "demo-8", tabId: 8,
            title: "can-you-start-a-claude-code | Shopify Wholesale Portal Development",
            emoji: "🤖",
            cwd: "/Users/me/Documents/Codex/can-you-start-a-claude-code",
            order: 7, cols: 120, rows: 34,
            working: false, attention: false,
            styled: terminalScreen.encoded(),
            chat: Data(),
            updatedAt: Date().addingTimeInterval(-5400)
        ),
        MirroredTab(
            id: "demo-9", tabId: 9,
            title: "ec-pad | Modern Software Design Guidelines Review",
            emoji: "🌲",
            cwd: "/Users/me/Code/active/ec-pad",
            order: 8, cols: 120, rows: 34,
            working: false, attention: false,
            styled: terminalScreen.encoded(),
            chat: Data(),
            updatedAt: Date().addingTimeInterval(-9200)
        ),
        // Dormant (>= 24h idle — hollow gray rings with 1d/2d/3d age)
        MirroredTab(
            id: "demo-10", tabId: 10,
            title: "can-you-start-a-claude-code | Spotify MCP Setup Guide",
            emoji: "🤖",
            cwd: "/Users/me/Documents/Codex/can-you-start-a-claude-code",
            order: 9, cols: 120, rows: 34,
            working: false, attention: false,
            styled: terminalScreen.encoded(),
            chat: Data(),
            updatedAt: Date().addingTimeInterval(-36 * 3600)
        ),
        MirroredTab(
            id: "demo-11", tabId: 11,
            title: "can-you-start-a-claude-code | Subscription monthly tracker run",
            emoji: "🤖",
            cwd: "/Users/me/Documents/Codex/can-you-start-a-claude-code",
            order: 10, cols: 120, rows: 34,
            working: false, attention: false,
            styled: terminalScreen.encoded(),
            chat: Data(),
            updatedAt: Date().addingTimeInterval(-54 * 3600)
        ),
        MirroredTab(
            id: "demo-12", tabId: 12,
            title: "can-you-start-a-claude-code | Infinite Machine Tools Database Design",
            emoji: "🤖",
            cwd: "/Users/me/Documents/Codex/can-you-start-a-claude-code",
            order: 11, cols: 120, rows: 34,
            working: false, attention: false,
            styled: terminalScreen.encoded(),
            chat: Data(),
            updatedAt: Date().addingTimeInterval(-78 * 3600)
        ),
    ]

    static let chat: [ChatMessage] = [
        ChatMessage(
            id: "m1", kind: .user,
            text: "The terminator line looks too sharp — soften the day/night edge and keep GPU cost flat."
        ),
        ChatMessage(
            id: "m2", kind: .tool,
            text: "Read · EarthView.swift",
            detail: "Lines 1–148 of Sources/EarthView.swift"
        ),
        ChatMessage(
            id: "m3", kind: .tool,
            text: "Edit · Shaders/Terminator.metal",
            detail: "Replaced hard step(0.0, ndl) with smoothstep(-0.052, 0.052, ndl)"
        ),
        ChatMessage(
            id: "m4", kind: .tool,
            text: "Bash · make install-mac",
            detail: "xcodebuild -scheme EarthClock -configuration Release\n** BUILD SUCCEEDED ** (4.2s)"
        ),
        ChatMessage(
            id: "m5", kind: .assistant,
            text: """
            ## Twilight Band Updated

            The edge was harsh because the fragment shader stepped at a single longitude (`step(0.0, ndl)`). I blended across a **3° smoothstep band** so dusk rolls in gradually without extra texture reads:

            ```metal
            float twilight = smoothstep(-0.052, 0.052, dot(normal, sunDir));
            half3 surface = mix(nightColor, dayColor, half(twilight));
            ```

            - Preserved exact noon luminance and ocean specular highlights
            - Kept frame time identical on M4 and A20 GPUs

            | Pass | Before | After |
            |---|---|---|
            | Fragment GPU | 0.84 ms | 0.85 ms |
            | Draw Calls | 12 | 12 |
            """,
            model: "opus-5 · high"
        ),
        ChatMessage(
            id: "m6", kind: .user,
            text: "Looks much better. Now fade city lights gently inside the twilight band."
        ),
        ChatMessage(
            id: "m7", kind: .tool,
            text: "Edit · Shaders/CityLights.metal",
            detail: "Applying inverse smoothstep weight across dusk transition"
        ),
    ]

    static let attentionChat: [ChatMessage] = [
        ChatMessage(id: "a1", kind: .user, text: "Add a usage sheet to the iOS app"),
        ChatMessage(id: "a2", kind: .tool, text: "Read · SessionDetailView.swift"),
        ChatMessage(id: "a3", kind: .tool, text: "Edit · SessionDetailView.swift"),
        ChatMessage(
            id: "a4", kind: .assistant,
            text: "Added a Usage Limits sheet in the toolbar — it parses the statusline bars out of the mirrored screen and renders native progress meters with tabular percentages.",
            model: "opus-5 · medium"
        ),
        ChatMessage(
            id: "a5", kind: .assistant,
            text: "**Release** · How should we ship this update?",
            model: "opus-5 · medium",
            ask: demoQuestions
        ),
    ]

    private static let demoQuestions: [AskQuestion]? = {
        let json = """
        [
          {
            "question": "How should we ship the Usage Limits sheet?",
            "header": "Release Target",
            "multiSelect": false,
            "options": [
              { "label": "Install to iPhone now", "description": "Build signed Debug and deploy straight to EC PRO" },
              { "label": "Fold into next release", "description": "Commit to knife-2 and bundle with the Duo update" }
            ]
          }
        ]
        """
        return try? JSONDecoder().decode([AskQuestion].self, from: Data(json.utf8))
    }()

    static let permissionChat: [ChatMessage] = [
        ChatMessage(id: "p1", kind: .user, text: "Verify the pending migration against staging before we merge."),
        ChatMessage(id: "p2", kind: .tool, text: "Read · migrations/0042_session_index.sql"),
        ChatMessage(
            id: "p3", kind: .assistant,
            text: "I reviewed `0042_session_index.sql` — it adds a concurrent index on `sessions(updated_at)`. Ready to run a dry-run check against staging.",
            model: "opus-5 · high"
        ),
    ]

    static var terminalScreen: StyledScreen {
        let dim = StyledScreen.styleDim
        var lines: [[TermRun]] = []
        func plain(_ t: String) { lines.append([TermRun(t: t)]) }
        plain("✻ earth clock — soften the day/night terminator")
        plain("")
        lines.append([TermRun(t: "● ", f: 2), TermRun(t: "Read", s: StyledScreen.styleBold), TermRun(t: " EarthView.swift", s: dim)])
        lines.append([TermRun(t: "● ", f: 2), TermRun(t: "Edit", s: StyledScreen.styleBold), TermRun(t: " Shaders/Terminator.metal", s: dim)])
        plain("")
        plain("  The edge is hard because the shader steps at a single")
        plain("  longitude. Blending across ~3° with a smoothstep so")
        plain("  dusk fades naturally.")
        plain("")
        lines.append([TermRun(t: "● ", f: 2), TermRun(t: "Bash", s: StyledScreen.styleBold), TermRun(t: " make install-mac", s: dim)])
        lines.append([TermRun(t: "  ⎿  BUILD SUCCEEDED — installed", s: dim)])
        plain("")
        lines.append([TermRun(t: "✳ Simmering… ", f: 5), TermRun(t: "(34s · ↑ 2.1k tokens · esc to interrupt)", s: dim)])
        plain("")
        lines.append([TermRun(t: "╭──────────────────────────────────────────────╮", s: dim)])
        lines.append([TermRun(t: "│ > ", s: dim), TermRun(t: "fade city lights gently inside the twilight band")])
        lines.append([TermRun(t: "╰──────────────────────────────────────────────╯", s: dim)])
        lines.append([
            TermRun(t: "~/GitHub/earth-clock ", s: dim), TermRun(t: "│ ", s: dim), TermRun(t: "Fable 5 ", s: dim), TermRun(t: "│ ", s: dim),
            TermRun(t: "5h ", s: dim), TermRun(t: "███░░░░░░░ 32% "), TermRun(t: "(2h10m) ", s: dim),
            TermRun(t: "wk ", s: dim), TermRun(t: "█████████░ 88% "), TermRun(t: "(3d) ", s: dim),
            TermRun(t: "Fable ", s: dim), TermRun(t: "██████░░░░ 61% "), TermRun(t: "(4d16h)", s: dim),
        ])
        var scrollback: [[TermRun]] = []
        if !altScreen {
            scrollback.append([TermRun(t: "eddie@EC-MBP earth-clock % git status -sb", s: dim)])
            scrollback.append([TermRun(t: "## main...origin/main")])
            scrollback.append([TermRun(t: " M Sources/EarthView.swift")])
            scrollback.append([TermRun(t: " M Shaders/Terminator.metal")])
            scrollback.append([])
            for i in 1...24 {
                scrollback.append([
                    TermRun(t: "  [\(String(format: "%02d", i))] ", s: dim),
                    TermRun(t: "Compiled shader pass \(i) — 0 warnings, 0.84 ms GPU"),
                ])
            }
            scrollback.append([])
        }
        return StyledScreen(
            lines: lines,
            scrollback: scrollback.isEmpty ? nil : scrollback,
            altScreen: altScreen ? true : nil
        )
    }

    static var permissionTerminalScreen: StyledScreen {
        var lines: [[TermRun]] = []
        func plain(_ t: String) { lines.append([TermRun(t: t)]) }
        plain("──────────────────────────────────────────────────")
        plain("Bash command")
        plain("  psql \"$STAGING_DB_URL\" -f migrations/0042_session_index.sql --single-transaction")
        plain("Do you want to proceed?")
        plain("❯ 1. Yes, run this command")
        plain("  2. Yes, allow psql dry-runs for this session")
        plain("  3. No, tell Claude what to do differently")
        plain("Esc to cancel")
        return StyledScreen(lines: lines)
    }
}
