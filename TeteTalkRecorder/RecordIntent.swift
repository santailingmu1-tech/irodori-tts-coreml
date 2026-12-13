import AppIntents
import Foundation

/// "録音開始" intent for Shortcuts / Siri / Action Button.
/// openAppWhenRun brings the app to the foreground first, so the intent runs
/// in the app process and can start the shared recorder engine directly.
struct StartRecordingIntent: AppIntent {
    static var title: LocalizedStringResource = "録音開始"
    static var description = IntentDescription("録音を開始します。話し終わると自動で止まって送信されます。")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        RecorderEngine.shared.start()
        return .result()
    }
}

struct TeteTalkRecorderShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartRecordingIntent(),
            phrases: [
                "\(.applicationName)で録音",
                "\(.applicationName)を開始",
                "\(.applicationName)で話す",
            ],
            shortTitle: "録音開始",
            systemImageName: "mic.fill"
        )
    }
}
