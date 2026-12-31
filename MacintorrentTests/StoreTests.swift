import Foundation
import Testing
@testable import Macintorrent

/// These use the app's data folder, so they only run when it has been pointed somewhere else,
/// which build-and-run.sh --test does.
@Suite(.serialized, .enabled(if: AppEnvironment.override != nil))
struct StoreTests {
    @Test func proxyPasswordFollowsTheKeychain() {
        defer { Keychain.set("", account: "proxy") }
        Keychain.set("hunter2", account: "proxy")
        let settings = SettingsStore()
        #expect(settings.proxyPassword.isEmpty)
        settings.preferences.proxyAuthenticates = true
        #expect(settings.proxyPassword == "hunter2")
        settings.resetToDefaults()
        #expect(settings.proxyPassword.isEmpty)
        #expect(Keychain.get(account: "proxy").isEmpty)
    }

    @Test func resettingForgetsAPasswordThatWasNeverRead() {
        Keychain.set("hunter2", account: "proxy")
        SettingsStore().resetToDefaults()
        #expect(Keychain.get(account: "proxy").isEmpty)
    }

    @Test func pausingRightAfterLaunchReachesSavedTorrents() async throws {
        let files = AppEnvironment.dataDirectory.appending(path: "files", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        let settings = SettingsStore()
        settings.preferences = Preferences()
        settings.preferences.useBlocklist = false
        settings.preferences.enableDHT = false
        settings.preferences.enableLSD = false
        settings.preferences.portMapping = false
        settings.preferences.networkInterface = "127.0.0.1"
        settings.preferences.listenPort = Int.random(in: 20000...60000)

        // Leave two torrents behind, as a previous run of the app would.
        let earlier = TorrentEngine()
        await earlier.start(directory: AppEnvironment.dataDirectory, preferences: settings.preferences, alternate: false, port: settings.preferences.listenPort, proxyPassword: "")
        for name in ["one", "two"] {
            let file = files.appending(path: name)
            try Data(name.utf8).write(to: file)
            let data = try await TorrentCreation(source: file).run()
            _ = try await earlier.add(file: data, options: AddOptions(savePath: files.path(percentEncoded: false), skipHashCheck: true))
        }
        await earlier.shutdown()

        let store = TorrentStore(settings: settings)
        store.start()
        #expect(store.torrents.isEmpty)
        await store.waitUntilLoaded()
        #expect(store.torrents.count == 2)
        store.pauseAll()
        for _ in 0..<50 where !store.torrents.allSatisfy(\.isStopped) { try await Task.sleep(for: .milliseconds(100)) }
        let stopped = store.torrents.filter(\.isStopped).count
        #expect(stopped == 2)

        // The sidebar must not stay on a label that went with its last torrent.
        let first = try #require(store.torrents.first?.id)
        store.setLabel("Linux", for: [first])
        store.filter = .label("Linux")
        store.remove([first], trashData: false)
        #expect(store.filter == .all)
        await store.shutdown()
    }

    @Test func sameFolderHoweverItIsWritten() {
        #expect(DataTrasher.isSameFolder("/Users/x/Downloads", "/Users/x/Downloads/"))
        #expect(!DataTrasher.isSameFolder("/Users/x/Downloads", "/Users/x/Downloads2"))
    }
}
