import SwiftUI

@main
struct MacintorrentApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        @Bindable var settings = delegate.settings

        Window("Macintorrent", id: MainWindow.id) {
            MainView()
                .environment(delegate.store)
                .environment(delegate.settings)
        }
        .defaultSize(width: 1280, height: 760)
        .commands { AppCommands(store: delegate.store) }

        Settings {
            SettingsView()
                .environment(delegate.store)
                .environment(delegate.settings)
        }

        MenuBarExtra("Macintorrent", systemImage: "arrow.up.arrow.down.circle", isInserted: $settings.preferences.showMenuBarExtra) {
            MenuBarContent().environment(delegate.store)
        }
    }
}

enum MainWindow {
    static let id = "main"
    /// SwiftUI only hands out openWindow inside a view, so the first view to appear stores it.
    static var open: (() -> Void)?

    static func show() {
        open?()
        NSApp.activate()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let settings = SettingsStore()
    lazy var store = TorrentStore(settings: settings)
    private(set) static var shared: AppDelegate?

    private var isTesting: Bool { ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil }

    override init() {
        super.init()
        Self.shared = self
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !isTesting { store.start() }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        store.open(urls)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Resume data has to reach the disk before exit, or finished work gets rechecked next time.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTesting else { return .terminateNow }
        settings.save()
        Task {
            await store.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
