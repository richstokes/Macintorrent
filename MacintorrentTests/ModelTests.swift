import Foundation
import Testing
@testable import Macintorrent

struct PreferencesTests {
    @Test func everyEngineSettingExists() {
        let settings = Preferences().engineSettings(alternate: false, port: 6881, proxyPassword: "")
        for name in settings.keys { #expect(BTEngine.isKnownSetting(name), "libtorrent has no setting called \(name)") }
    }

    @Test func onlyEncryptedPeersByDefault() {
        #expect(Preferences().engineSettings(alternate: false, port: 1, proxyPassword: "")["out_enc_policy"] as? Int == 0)
        #expect(Preferences().engineSettings(alternate: false, port: 1, proxyPassword: "")["in_enc_policy"] as? Int == 0)
    }

    @Test func encryptionPolicyMapping() {
        var p = Preferences()
        for (mode, policy) in [(EncryptionMode.require, 0), (.prefer, 1), (.disable, 2)] {
            p.encryption = mode
            #expect(p.engineSettings(alternate: false, port: 1, proxyPassword: "")["out_enc_policy"] as? Int == policy)
        }
    }

    @Test func ratesStayShort() {
        for n: Int64 in [0, 1, 390, 999, 1000, 45_600, 999_999, 12_100_000, 1_250_000_000] {
            let text = Format.rate(n)
            #expect((n == 0 || !text.contains("byte")) && text.count <= 11, "\(text)")
        }
    }

    @Test func savesOnlyWhatWasChanged() throws {
        var p = Preferences()
        p.maxConnections = 500
        p.ratioLimit = 1.5
        p.preventSleep = false
        p.alternateDays = [1]
        let data = try p.encoded()
        let saved = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(saved.keys).subtracting(["alternateDays"]) == ["maxConnections", "ratioLimit", "preventSleep", "formatVersion"])
        // 500 was once the default, but in this format it can only be a choice.
        #expect(Preferences.decode(data) == p)
        #expect(try Preferences.decode(Preferences().encoded()) == Preferences())
    }

    @Test func remembersTheLastFolder() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.path(percentEncoded: false)

        var p = Preferences()
        #expect(p.suggestedFolder == p.downloadFolder)
        p.rememberFolder(path)
        p = try Preferences.decode(p.encoded())
        #expect(p.suggestedFolder == path)
        #expect(p.downloadFolder == Preferences().downloadFolder)

        // Gone, for example on an ejected disk.
        try FileManager.default.removeItem(at: folder)
        #expect(p.suggestedFolder == p.downloadFolder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(p.suggestedFolder == path)

        // A new choice in Settings wins.
        p.downloadFolder = "/tmp/"
        #expect(p.suggestedFolder == "/tmp/")
    }

    @Test func oldDefaultsMoveToTheNewOnes() throws {
        let old = #"{"maxConnections":500,"maxConnectionsPerTorrent":100,"maxUploadSlots":50,"hashThreads":2,"diskQueueMB":16,"openFiles":300}"#
        var expected = Preferences()
        expected.openFiles = 300
        #expect(Preferences.decode(Data(old.utf8)) == expected)
        let custom = Preferences.decode(Data(#"{"maxConnections":500,"diskQueueMB":32}"#.utf8))
        #expect(custom.maxConnections == Preferences().maxConnections)
        #expect(custom.diskQueueMB == 32)
    }

    @Test func olderSavedFilesKeepTheirValues() {
        let p = Preferences.decode(Data(#"{"maxConnections": 42, "somethingRemoved": true}"#.utf8))
        #expect(p.maxConnections == 42)
        #expect(p.maxActiveDownloads == Preferences().maxActiveDownloads)
    }

    @Test(arguments: [
        // Friday 2 January 2026 and the Saturday after.
        (2, 23, 0, true), (3, 3, 0, true), (3, 6, 0, false), (3, 23, 0, false), (2, 12, 0, false),
    ])
    func overnightSchedule(day: Int, hour: Int, minute: Int, expected: Bool) throws {
        var p = Preferences()
        p.alternateScheduled = true
        p.alternateStartMinute = 22 * 60
        p.alternateEndMinute = 6 * 60
        p.alternateDays = [6]
        let calendar = Calendar(identifier: .gregorian)
        let date = try #require(calendar.date(from: DateComponents(year: 2026, month: 1, day: day, hour: hour, minute: minute)))
        #expect(p.alternateActive(at: date, calendar: calendar) == expected)
    }
}

@MainActor
struct LinkTests {
    @Test func recognisesLinks() {
        let v1 = String(repeating: "ab", count: 20), v2 = String(repeating: "cd", count: 32)
        #expect(TorrentStore.torrentURL("magnet:?xt=urn:btih:\(v1)") != nil)
        #expect(TorrentStore.torrentURL(v1)?.absoluteString == "magnet:?xt=urn:btih:\(v1)")
        #expect(TorrentStore.torrentURL(v2)?.absoluteString == "magnet:?xt=urn:btmh:1220\(v2)")
        #expect(TorrentStore.torrentURL("https://example.com/a.torrent") != nil)
        #expect(TorrentStore.torrentURL("hello") == nil)
        #expect(TorrentStore.torrentURL("file:///etc/passwd") == nil)
    }

    @Test func trackerTiers() {
        #expect(TorrentCreation.tiers("a\nb\n\nc\n\n\n") == [["a", "b"], ["c"]])
    }
}

struct FileTests {
    private func folder() throws -> URL {
        let url = URL.temporaryDirectory.appending(path: "MacintorrentTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url.appending(path: "Movies/sub"), withIntermediateDirectories: true)
        for name in ["Movies/a.bin", "Movies/sub/b.bin"] { try Data("x".utf8).write(to: url.appending(path: name)) }
        return url
    }

    private func names(_ url: URL) -> Set<String> { Set(FileManager.default.subpaths(atPath: url.path(percentEncoded: false)) ?? []) }

    @Test func trashesTheWholeFolderWhenItIsOnlyOurs() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let failure = await DataTrasher.trash(files: ["Movies/a.bin", "Movies/sub/b.bin"], in: root.path(percentEncoded: false)) { try FileManager.default.removeItem(at: $0) }
        #expect(failure == nil)
        #expect(names(root).isEmpty)
    }

    @Test func neverTouchesFilesTheTorrentDoesNotOwn() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("mine".utf8).write(to: root.appending(path: "Movies/holiday.mov"))
        try Data("mine".utf8).write(to: root.deletingLastPathComponent().appending(path: "outside-\(root.lastPathComponent)"))
        let outside = root.deletingLastPathComponent().appending(path: "outside-\(root.lastPathComponent)")
        defer { try? FileManager.default.removeItem(at: outside) }
        _ = await DataTrasher.trash(
            files: ["Movies/a.bin", "Movies/sub/b.bin", "../\(outside.lastPathComponent)"], in: root.path(percentEncoded: false)
        ) { try FileManager.default.removeItem(at: $0) }
        #expect(names(root).contains("Movies/holiday.mov"))
        #expect(!names(root).contains("Movies/a.bin"))
        #expect(FileManager.default.fileExists(atPath: outside.path(percentEncoded: false)))
    }

    @Test func keepsUnrelatedEmptyFolders() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appending(path: "Movies/My edits"), withIntermediateDirectories: true)
        let failure = await DataTrasher.trash(files: ["Movies/a.bin", "Movies/sub/b.bin"], in: root.path(percentEncoded: false)) { try FileManager.default.removeItem(at: $0) }
        #expect(failure == nil)
        // The torrent's own subfolder goes, the user's stays.
        #expect(names(root) == ["Movies", "Movies/My edits"])
    }

    @Test func neverLeavesTheSaveFolder() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let inner = root.appending(path: "Movies")
        for path in ["../a.bin", "..", ".", "", "/", "sub/../../x"] {
            _ = await DataTrasher.trash(files: [path], in: inner.path(percentEncoded: false)) { try FileManager.default.removeItem(at: $0) }
        }
        #expect(names(root) == ["Movies", "Movies/a.bin", "Movies/sub", "Movies/sub/b.bin"])
    }

    @Test func sharedFolderWorksWithAndWithoutATrailingSlash() async throws {
        for suffix in ["", "/"] {
            let root = try folder()
            defer { try? FileManager.default.removeItem(at: root) }
            try Data("mine".utf8).write(to: root.appending(path: "Movies/mine.txt"))
            var path = root.path(percentEncoded: false)
            while path.hasSuffix("/") { path.removeLast() }
            _ = await DataTrasher.trash(files: ["Movies/a.bin", "Movies/sub/b.bin"], in: path + suffix) { try FileManager.default.removeItem(at: $0) }
            #expect(names(root) == ["Movies", "Movies/mine.txt"])
        }
    }

    @Test func gunzip() throws {
        let raw = Data(repeating: 65, count: 5000)
        var gz = Data([0x1f, 0x8b, 8, 8, 0, 0, 0, 0, 0, 3]) + Data("list.txt\0".utf8)
        gz += try (raw as NSData).compressed(using: .zlib) as Data + Data(count: 8)
        #expect(try Blocklist.gunzip(gz) == raw)
        #expect(try Blocklist.gunzip(raw) == raw)
    }
}

struct BlocklistTests {
    @Test func datLinesCanAllow() {
        let list = IPBlocklist(data: Data("""
        001.000.000.000 - 001.000.000.255 , 126 , blocked
        002.000.000.000 - 002.000.000.255 , 127 , allowed
        003.000.000.000 - 003.000.000.255 , 200 , allowed: with a colon
        2001:db9:: - 2001:db9::ff , 200 , allowed
        4.0.0.0-4.0.0.255, 2019 abuse, no level
        Some, 200 , name:5.0.0.0-5.0.0.255
        """.utf8))
        #expect(list.ruleCount == 3)
        for address in ["1.0.0.1", "4.0.0.1", "5.0.0.1"] { #expect(list.blocksAddress(address), "\(address)") }
        for address in ["2.0.0.1", "3.0.0.1", "2001:db9::1"] { #expect(!list.blocksAddress(address), "\(address)") }
    }

    @Test func formats() {
        let list = IPBlocklist(data: Data("""
        # comment
        Some: Org-Name/x:1.2.3.0-1.2.3.255
        001.002.004.000 - 001.002.004.255 , 000 , Padded
        11.0.0.0/8
        2001:db8::/32
        v6_list:2001:41d0:1004:38::1-2001:41d0:1004:38::5
        5.6.7.8
        404: Not Found
        9.9.9.9-1.1.1.1
        """.utf8))
        #expect(list.ruleCount == 6)
        for address in ["1.2.3.4", "1.2.4.9", "11.200.0.1", "2001:db8::1", "2001:41d0:1004:38::3", "5.6.7.8"] {
            #expect(list.blocksAddress(address), "\(address) should be blocked")
        }
        for address in ["1.2.5.1", "2001:41d0:1004:38::6", "9.9.9.9", "5.6.7.9"] {
            #expect(!list.blocksAddress(address), "\(address) should be allowed")
        }
    }

    @Test func localAddressesAreNeverBlocked() {
        let list = IPBlocklist(data: Data("all:0.0.0.0-255.255.255.255\n::/0".utf8))
        for address in ["8.8.8.8", "2606:4700::1", "172.32.0.1"] { #expect(list.blocksAddress(address)) }
        for address in ["127.0.0.1", "10.1.2.3", "172.20.0.1", "192.168.1.9", "169.254.1.1", "::1", "fe80::1", "fd00::1"] {
            #expect(!list.blocksAddress(address), "\(address) should be allowed")
        }
    }

    @Test func aListWithoutRulesIsRejected() {
        #expect(throws: Blocklist.Failure.self) { try Blocklist.parse(Data("<html>Not a list</html>".utf8)) }
    }

    @Test func onByDefaultForPeersOnly() {
        let p = Preferences()
        #expect(p.useBlocklist && p.blocklistSource == Preferences.defaultBlocklist)
        let settings = p.engineSettings(alternate: false, port: 1, proxyPassword: "")
        #expect(settings["apply_ip_filter_to_trackers"] as? Bool == false)
        #expect(settings["apply_filter_to_dht"] as? Bool == false)
    }
}
