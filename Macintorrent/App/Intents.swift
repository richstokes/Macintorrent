import AppIntents

struct AddTorrentIntent: AppIntent {
    static let title: LocalizedStringResource = "Add Torrent"
    static let description = IntentDescription("Adds a magnet link or the web address of a torrent file.")
    static let openAppWhenRun = true

    @Parameter(title: "Link") var link: String

    @MainActor func perform() async throws -> some IntentResult {
        guard AppDelegate.shared?.store.open(text: link) == true else {
            throw $link.needsValueError("Enter a magnet link or a web address.")
        }
        return .result()
    }
}

struct PauseAllIntent: AppIntent {
    static let title: LocalizedStringResource = "Pause All Torrents"
    static let openAppWhenRun = true
    @MainActor func perform() async throws -> some IntentResult {
        await AppDelegate.shared?.store.waitUntilLoaded()
        AppDelegate.shared?.store.pauseAll()
        return .result()
    }
}

struct ResumeAllIntent: AppIntent {
    static let title: LocalizedStringResource = "Resume All Torrents"
    static let openAppWhenRun = true
    @MainActor func perform() async throws -> some IntentResult {
        await AppDelegate.shared?.store.waitUntilLoaded()
        AppDelegate.shared?.store.resumeAll()
        return .result()
    }
}

struct AlternateLimitsIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Alternate Speed Limits"
    static let openAppWhenRun = true
    @Parameter(title: "Enabled") var enabled: Bool
    @MainActor func perform() async throws -> some IntentResult {
        AppDelegate.shared?.settings.preferences.alternateEnabled = enabled
        return .result()
    }
}

struct MacintorrentShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: PauseAllIntent(), phrases: ["Pause all torrents in \(.applicationName)"], shortTitle: "Pause All", systemImageName: "pause.circle")
        AppShortcut(intent: ResumeAllIntent(), phrases: ["Resume all torrents in \(.applicationName)"], shortTitle: "Resume All", systemImageName: "play.circle")
    }
}
