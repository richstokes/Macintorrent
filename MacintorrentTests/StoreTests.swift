import Foundation
import Synchronization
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

    // MARK: Whole-app scenarios

    /// An empty profile with folders to download into.
    private struct Profile {
        let settings = SettingsStore()
        let incomplete, final, other, watch: URL

        init() throws {
            for item in ["Resume", "library.json", "queue.plist", "session.state", "folders"] {
                try? FileManager.default.removeItem(at: AppEnvironment.dataDirectory.appending(path: item))
            }
            let root = AppEnvironment.dataDirectory.appending(path: "folders", directoryHint: .isDirectory)
            func folder(_ name: String) throws -> URL {
                let url = root.appending(path: name, directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                return url
            }
            (incomplete, final, other, watch) = (try folder("incomplete"), try folder("final"), try folder("other"), try folder("watch"))
            var p = Preferences()
            p.useBlocklist = false
            p.enableDHT = false
            p.enableLSD = false
            p.portMapping = false
            p.networkInterface = "127.0.0.1"
            p.listenPort = Int.random(in: 20000...60000)
            p.downloadFolder = final.path(percentEncoded: false)
            p.incompleteFolder = incomplete.path(percentEncoded: false)
            p.useIncompleteFolder = true
            settings.preferences = p
        }

        func launch() async -> TorrentStore {
            let store = TorrentStore(settings: settings)
            store.start()
            await store.waitUntilLoaded()
            return store
        }

        /// A torrent of one folder with the given files. The data is only in the returned folder.
        func torrent(_ name: String, _ files: [String: Data]) async throws -> (Data, URL) {
            let source = incomplete.deletingLastPathComponent().appending(path: "source").appending(path: name)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            for (file, data) in files { try data.write(to: source.appending(path: file)) }
            return (try await TorrentCreation(source: source).run(), source)
        }

        func request(_ data: Data) throws -> AddRequest {
            AddRequest(source: .file(data, url: nil), metainfo: try Metainfo(data: data), preferences: settings.preferences)
        }
    }

    private func wait(_ seconds: Double = 12, until done: () -> Bool) async -> Bool {
        let end = Date.now.addingTimeInterval(seconds)
        while Date.now < end {
            if done() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return done()
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }

    @Test func aFailedMoveAfterCompletionIsRetried() async throws {
        let profile = try Profile()
        let (data, source) = try await profile.torrent("Show", ["a.bin": Data(repeating: 7, count: 50_000)])
        try FileManager.default.copyItem(at: source, to: profile.incomplete.appending(path: "Show"))
        let conflict = profile.final.appending(path: "Show/a.bin")
        try FileManager.default.createDirectory(at: conflict.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: conflict)

        var store = await profile.launch()
        await store.commit(try profile.request(data))
        #expect(await wait { store.torrents.first?.meta.completionHandled == true })
        try await Task.sleep(for: .seconds(3))
        #expect(store.torrents.first?.meta.finalPath != nil)
        #expect(store.alert != nil)
        #expect(try Data(contentsOf: conflict) == Data("mine".utf8))
        await store.shutdown()

        // With the conflict gone, the next launch finishes the job.
        try FileManager.default.removeItem(at: conflict)
        store = await profile.launch()
        #expect(await wait { exists(conflict) && store.torrents.first?.meta.finalPath == nil })
        #expect(!exists(profile.incomplete.appending(path: "Show/a.bin")))
        await store.shutdown()
    }

    @Test func aFailedManualMoveKeepsTheDestination() async throws {
        let profile = try Profile()
        let (data, _) = try await profile.torrent("Show", ["a.bin": Data(repeating: 7, count: 50_000)])
        let conflict = profile.other.appending(path: "Show/a.bin")
        try FileManager.default.createDirectory(at: conflict.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: conflict)
        let store = await profile.launch()
        await store.commit(try profile.request(data))
        #expect(await wait { store.torrents.first?.phase == .downloading })
        let id = try #require(store.torrents.first?.id)
        store.moveData([id], to: profile.other)
        try await Task.sleep(for: .seconds(3))
        #expect(store.torrents.first?.meta.finalPath != nil)
        // One that works replaces it.
        try FileManager.default.removeItem(at: conflict)
        store.moveData([id], to: profile.other)
        #expect(await wait { store.torrents.first?.meta.finalPath == nil })
        await store.shutdown()
    }

    @Test func skippedFilesAreNotTrashed() async throws {
        let profile = try Profile()
        profile.settings.preferences.useIncompleteFolder = false
        let (data, source) = try await profile.torrent("Show", ["skipped.bin": Data(repeating: 1, count: 40_000), "wanted.bin": Data(repeating: 2, count: 40_000)])
        let folder = profile.final.appending(path: "Show")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source.appending(path: "wanted.bin"), to: folder.appending(path: "wanted.bin"))
        try Data("mine".utf8).write(to: folder.appending(path: "skipped.bin"))
        let store = await profile.launch()
        store.trashItem = { try FileManager.default.removeItem(at: $0) }
        let request = try profile.request(data)
        let wanted = try #require(request.metainfo.files.first { $0.path.hasSuffix("wanted.bin") })
        request.selected = [wanted.index]
        await store.commit(request)
        #expect(await wait { store.torrents.count == 1 })
        store.remove(Set(store.torrents.map(\.id)), trashData: true)
        #expect(await wait { !exists(folder.appending(path: "wanted.bin")) })
        #expect(try Data(contentsOf: folder.appending(path: "skipped.bin")) == Data("mine".utf8))
        await store.shutdown()
    }

    @Test func quittingDuringABulkRemovalFinishesIt() async throws {
        let profile = try Profile()
        profile.settings.preferences.useIncompleteFolder = false
        let store = await profile.launch()
        store.trashItem = { try FileManager.default.removeItem(at: $0) }
        for i in 0..<8 {
            let (data, source) = try await profile.torrent("Item \(i)", ["a.bin": Data(repeating: UInt8(i), count: 20_000)])
            try FileManager.default.copyItem(at: source, to: profile.final.appending(path: "Item \(i)"))
            await store.commit(try profile.request(data))
        }
        #expect(await wait { store.torrents.count == 8 })
        let resume = AppEnvironment.dataDirectory.appending(path: "Resume").path(percentEncoded: false)
        #expect(await wait { (try? FileManager.default.contentsOfDirectory(atPath: resume).count) == 8 })
        store.remove(Set(store.torrents.map(\.id)), trashData: true)
        await store.shutdown()
        #expect(try FileManager.default.contentsOfDirectory(atPath: resume).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: profile.final.path(percentEncoded: false)).isEmpty)
    }

    @Test func watchedFilesWaitForTheDestination() async throws {
        let profile = try Profile()
        let (data, _) = try await profile.torrent("Show", ["a.bin": Data(repeating: 7, count: 50_000)])
        let locked = profile.other.appending(path: "locked", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o500])
        profile.settings.preferences.useIncompleteFolder = false
        profile.settings.preferences.downloadFolder = locked.appending(path: "downloads").path(percentEncoded: false)
        profile.settings.preferences.useWatchFolder = true
        profile.settings.preferences.watchFolder = profile.watch.path(percentEncoded: false)
        let file = profile.watch.appending(path: "show.torrent")
        try data.write(to: file)
        let store = await profile.launch()
        #expect(await wait { store.alert != nil })
        #expect(exists(file))
        // Said once, not on every scan.
        store.alert = nil
        try await Task.sleep(for: .seconds(7))
        #expect(store.alert == nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path(percentEncoded: false))
        #expect(await wait(15) { store.torrents.count == 1 && !exists(file) })
        await store.shutdown()
    }

    @Test func aSlowOldBlocklistDoesNotReplaceTheNewOne() async throws {
        let profile = try Profile()
        URLProtocol.registerClass(ListServer.self)
        defer { URLProtocol.unregisterClass(ListServer.self) }
        let store = await profile.launch()
        profile.settings.preferences.blocklistSource = "http://lists.invalid/slow"
        profile.settings.preferences.useBlocklist = true
        #expect(await wait { ListServer.slowRequests.withLock { $0 } == 1 })
        profile.settings.preferences.blocklistSource = "http://lists.invalid/fast"
        #expect(await wait { store.blocklistCount == 2 })
        #expect(await wait { ListServer.slowAnswers.withLock { $0 } == 1 })
        try await Task.sleep(for: .milliseconds(500))
        #expect(store.blocklistCount == 2)
        #expect(await Blocklist.cached()?.ruleCount == 2)
        await store.shutdown()
    }

    @Test func sameFolderHoweverItIsWritten() {
        #expect(DataTrasher.isSameFolder("/Users/x/Downloads", "/Users/x/Downloads/"))
        #expect(!DataTrasher.isSameFolder("/Users/x/Downloads", "/Users/x/Downloads2"))
    }
}

/// Stands in for a web server with a list that takes three seconds and one that doesn't.
private nonisolated final class ListServer: URLProtocol, @unchecked Sendable {
    static let slowRequests = Mutex(0)
    static let slowAnswers = Mutex(0)

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "lists.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let isSlow = request.url?.lastPathComponent == "slow"
        if isSlow { Self.slowRequests.withLock { $0 += 1 } }
        DispatchQueue.global().asyncAfter(deadline: .now() + (isSlow ? 3 : 0)) { [self] in
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data((isSlow ? "1.2.3.0/24\n" : "8.8.8.0/24\n9.9.9.0/24\n").utf8))
            client?.urlProtocolDidFinishLoading(self)
            if isSlow { Self.slowAnswers.withLock { $0 += 1 } }
        }
    }
}
