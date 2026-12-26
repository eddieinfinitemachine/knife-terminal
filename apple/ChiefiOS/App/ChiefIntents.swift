import AppIntents

/// For the Action button and Siri: opens the app already listening. Pressing it again while listening sends.
struct TalkToChiefIntent: AppIntent {
    static let title: LocalizedStringResource = "Talk to Chief"
    static let description = IntentDescription("Opens Chief already recording. Run it again to finish and send.")
    static let supportedModes: IntentModes = .foreground(.immediate)

    @MainActor
    func perform() async throws -> some IntentResult {
        ChiefStore.shared.talkFromIntent()
        return .result()
    }
}

/// Sends words without opening the app. There is no undo window: Shortcuts shows what is sent.
struct SendToChiefIntent: AppIntent {
    static let title: LocalizedStringResource = "Send to Chief"
    static let description = IntentDescription("Starts a new thread with these words, without opening the app.")
    static let supportedModes: IntentModes = .background

    @Parameter(title: "Request", inputOptions: String.IntentInputOptions(multiline: true), requestValueDialog: "What should Chief do?")
    var request: String

    static var parameterSummary: some ParameterSummary { Summary("Send \(\.$request) to Chief") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw $request.needsValueError("What should Chief do?") }
        let sent = await ChiefStore.shared.sendNow(text)
        return .result(dialog: sent ? "Sent to Chief." : "Saved on this iPhone. It sends as soon as it can.")
    }
}

struct ChiefShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: TalkToChiefIntent(), phrases: ["Talk to \(.applicationName)"], shortTitle: "Talk to Chief", systemImageName: "mic")
        AppShortcut(intent: SendToChiefIntent(), phrases: ["Send to \(.applicationName)", "Tell \(.applicationName)"], shortTitle: "Send to Chief", systemImageName: "arrow.up.circle")
    }
}
