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
        .defaultLaunchBehavior(AppDelegate.isTesting ? .suppressed : .automatic)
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

    private var testActivity: NSObjectProtocol?
    static let isTesting = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    override init() {
        super.init()
        Self.shared = self
    }

    /// Tests run inside the app. Keep that copy out of sight: it looks like the real one, and
    /// Xcode starts it again if someone quits it.
    func applicationWillFinishLaunching(_ notification: Notification) {
        guard Self.isTesting else { return }
        NSApp.setActivationPolicy(.prohibited)
        // Hidden apps get their timers slowed down, which the transfer tests would notice.
        testActivity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Running tests")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !Self.isTesting { store.start() }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        store.open(urls)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Resume data has to reach the disk before exit, or finished work gets rechecked next time.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !Self.isTesting else { return .terminateNow }
        settings.save()
        Task {
            await store.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
