import Foundation
import Testing
@testable import Macintorrent

/// Real transfers between two engines over loopback. No outside network is involved.
struct EngineTests {
    final class Node {
        let engine = TorrentEngine()
        let root: URL
        let port = Int.random(in: 20000...60000)
        private(set) var statuses: [String: EngineStatus] = [:]
        private(set) var events: [EngineEvent] = []

        init(root: URL? = nil) throws {
            self.root = root ?? URL.temporaryDirectory.appending(path: "MacintorrentTests-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        }

        var files: URL { root.appending(path: "files", directoryHint: .isDirectory) }

        private func preferences(_ encryption: EncryptionMode) -> Preferences {
            var p = Preferences()
            p.encryption = encryption
            p.enableDHT = false
            p.enableLSD = false
            p.portMapping = false
            p.networkInterface = "127.0.0.1"
            return p
        }

        func apply(_ encryption: EncryptionMode) async {
            await engine.apply(preferences(encryption), alternate: false, port: port, proxyPassword: "")
        }

        func start(_ encryption: EncryptionMode) async -> Int {
            await engine.start(directory: root.appending(path: "data"), preferences: preferences(encryption), alternate: false, port: port, proxyPassword: "")
        }

        func poll() async {
            guard let snapshot = await engine.poll() else { return }
            for s in snapshot.changed { statuses[s.torrentID] = s }
            events += snapshot.events
        }
    }

    private func wait(_ seconds: Double = 25, _ nodes: Node..., until done: () async -> Bool) async -> Bool {
        let end = Date.now.addingTimeInterval(seconds)
        while Date.now < end {
            for node in nodes { await node.poll() }
            if await done() { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    private func seeded(_ format: TorrentFormat, _ encryption: EncryptionMode) async throws -> (Node, String, Data) {
        let node = try Node()
        let folder = node.files.appending(path: "Sample")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, size) in [("one.bin", 3_000_001), ("two.bin", 700_000)] {
            try Data((0..<size).map { _ in UInt8.random(in: 0...255) }).write(to: folder.appending(path: name))
        }
        _ = await node.start(encryption)
        let torrent = try await TorrentCreation(source: folder, format: format).run()
        let id = try await node.engine.add(file: torrent, options: AddOptions(savePath: node.files.path(percentEncoded: false), skipHashCheck: true))
        #expect(await wait(10, node) { node.statuses[id]?.state == .seeding && node.statuses[id]?.paused == false })
        return (node, id, torrent)
    }

    private func same(_ a: Node, _ b: Node, _ file: String) throws -> Bool {
        try Data(contentsOf: a.files.appending(path: file)) == Data(contentsOf: b.files.appending(path: file))
    }

    @Test(arguments: [TorrentFormat.hybrid, .v1, .v2])
    func magnetDownloadWithForcedEncryption(format: TorrentFormat) async throws {
        let (seed, seedID, data) = try await seeded(format, .require)
        let info = try Metainfo(data: data)
        #expect((info.infoHashV1 != nil) == (format != .v2))
        #expect((info.infoHashV2 != nil) == (format != .v1))

        let peer = try Node()
        defer { for n in [seed, peer] { try? FileManager.default.removeItem(at: n.root) } }
        _ = await peer.start(.require)
        let magnet = try #require(await seed.engine.magnetLink(seedID))
        let preview = try await peer.engine.beginPreview(magnet: magnet)
        #expect(await peer.engine.addPeer("127.0.0.1", port: seed.port, preview))
        #expect(await wait(25, seed, peer) { peer.events.contains { $0.kind == .metadataReceived && $0.torrentID == preview } })
        #expect(await peer.engine.metainfo(preview)?.files.count == 2)

        let id = try await peer.engine.commitPreview(preview, options: AddOptions(savePath: peer.files.path(percentEncoded: false)))
        // Slow enough that the connection is there to look at between two polls.
        await peer.engine.setLimits(down: 2_000_000, up: 0, id)
        var sawEncrypted = false, sawPlain = false
        _ = await peer.engine.addPeer("127.0.0.1", port: seed.port, id)
        #expect(await wait(25, seed, peer) {
            for p in await peer.engine.peers(id) { if p.encrypted { sawEncrypted = true } else { sawPlain = true } }
            return peer.events.contains { $0.kind == .finished && $0.torrentID == id }
        })
        #expect(sawEncrypted && !sawPlain)
        #expect(try same(seed, peer, "Sample/one.bin"))
        #expect(try same(seed, peer, "Sample/two.bin"))
        #expect(await peer.engine.pieceMap(id).allSatisfy { $0 == 2 })
        await seed.engine.shutdown()
        await peer.engine.shutdown()
    }

    /// "Prefer" must try encryption first, and still reach peers that refuse it.
    @Test(arguments: [(EncryptionMode.prefer, true), (.disable, false)])
    func preferringEncryption(remote: EncryptionMode, expectEncrypted: Bool) async throws {
        let (seed, _, data) = try await seeded(.v1, remote)
        let peer = try Node()
        defer { for n in [seed, peer] { try? FileManager.default.removeItem(at: n.root) } }
        _ = await peer.start(.prefer)
        let id = try await peer.engine.add(file: data, options: AddOptions(savePath: peer.files.path(percentEncoded: false)))
        await peer.engine.setLimits(down: 2_000_000, up: 0, id)
        _ = await peer.engine.addPeer("127.0.0.1", port: seed.port, id)
        var seen: Set<Bool> = []
        #expect(await wait(25, seed, peer) {
            seen.formUnion(await peer.engine.peers(id).map(\.encrypted))
            return peer.events.contains { $0.kind == .finished }
        })
        #expect(seen == [expectEncrypted])
        await seed.engine.shutdown()
        await peer.engine.shutdown()
    }

    @Test func requiringEncryptionDropsPlaintextPeers() async throws {
        let (seed, _, data) = try await seeded(.v1, .disable)
        let peer = try Node()
        defer { for n in [seed, peer] { try? FileManager.default.removeItem(at: n.root) } }
        _ = await peer.start(.prefer)
        let id = try await peer.engine.add(file: data, options: AddOptions(savePath: peer.files.path(percentEncoded: false)))
        // Slow enough that the transfer is still going when the setting changes.
        await peer.engine.setLimits(down: 50_000, up: 0, id)
        _ = await peer.engine.addPeer("127.0.0.1", port: seed.port, id)
        #expect(await wait(15, seed, peer) { await peer.engine.peers(id).contains { !$0.encrypted } })

        await peer.apply(.require)
        #expect(await wait(5, seed, peer) { await peer.engine.peers(id).isEmpty })
        #expect(await !wait(6, seed, peer) { await !peer.engine.peers(id).isEmpty })
        #expect(peer.statuses[id]?.paused == false)
        await seed.engine.shutdown()
        await peer.engine.shutdown()
    }

    @Test func ignoredPeersAreDroppedAndStayAway() async throws {
        let (seed, _, data) = try await seeded(.v1, .prefer)
        let peer = try Node()
        defer { for n in [seed, peer] { try? FileManager.default.removeItem(at: n.root) } }
        _ = await peer.start(.prefer)
        let id = try await peer.engine.add(file: data, options: AddOptions(savePath: peer.files.path(percentEncoded: false)))
        await peer.engine.setLimits(down: 50_000, up: 0, id)
        let address = "127.0.0.1:\(seed.port)"
        _ = await peer.engine.addPeer("127.0.0.1", port: seed.port, id)
        #expect(await wait(15, seed, peer) { await peer.engine.peers(id).contains { $0.address == address && $0.hasRequests && !$0.chokingUs && $0.local } })

        await peer.engine.ignorePeers([address], id)
        #expect(await peer.engine.ignoredPeerCount(id) == 1)
        #expect(await wait(5, seed, peer) { await peer.engine.peers(id).isEmpty })
        // One failure so far, so libtorrent still means to try it again.
        #expect(await peer.engine.ignoredCandidateCount(id) == 1)
        _ = await peer.engine.addPeer("127.0.0.1", port: seed.port, id)
        #expect(await !wait(4, seed, peer) { await peer.engine.peers(id).contains(where: \.hasRequests) })

        // Allowed again. libtorrent waits a minute before redialling, so let the other side connect.
        await peer.engine.allowIgnoredPeers(id)
        #expect(await peer.engine.ignoredPeerCount(id) == 0)
        await peer.engine.setLimits(down: 0, up: 0, id)
        await seed.engine.shutdown()
        let again = try Node(root: seed.root)
        #expect(await again.start(.prefer) == 1)
        #expect(await wait(10, again) { again.statuses.values.first?.state == .seeding })
        let seedID = try #require(again.statuses.keys.first)
        _ = await again.engine.addPeer("127.0.0.1", port: peer.port, seedID)
        #expect(await wait(25, again, peer) { peer.events.contains { $0.kind == .finished } })
        await again.engine.shutdown()
        await peer.engine.shutdown()
    }

    @Test func slowPeersAreAllowedBackWhenSeeding() async throws {
        let (node, id, _) = try await seeded(.v1, .prefer)
        defer { try? FileManager.default.removeItem(at: node.root) }
        await node.engine.ignorePeers(["127.0.0.1:9"], id)
        #expect(await node.engine.ignoredPeerCount(id) == 1)
        #expect(await wait(12, node) { await node.engine.ignoredPeerCount(id) == 0 })
        await node.engine.shutdown()
    }

    @Test func engineRefusesWorkAfterShutdown() throws {
        let node = try Node()
        defer { try? FileManager.default.removeItem(at: node.root) }
        var preferences = Preferences()
        preferences.enableDHT = false
        preferences.enableLSD = false
        preferences.portMapping = false
        preferences.networkInterface = "127.0.0.1"
        let engine = BTEngine(dataDirectory: node.root, settings: preferences.engineSettings(alternate: false, port: node.port, proxyPassword: ""))
        engine.shutdown()
        #expect(throws: (any Error).self) { try engine.beginMagnetPreview("magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567", enablePEX: true) }
    }

    @Test func movingSeveralInTheQueueKeepsTheirOrder() async throws {
        let node = try Node()
        defer { try? FileManager.default.removeItem(at: node.root) }
        _ = await node.start(.prefer)
        var ids: [String: String] = [:]
        for name in ["A", "B", "C", "D"] {
            let file = node.root.appending(path: name)
            try Data(name.utf8).write(to: file)
            let id = try await node.engine.add(file: try await TorrentCreation(source: file).run(), options: AddOptions(savePath: node.files.path(percentEncoded: false), paused: true))
            ids[id] = name
        }
        func order(after move: [String], by direction: Int) async -> String {
            let chosen = move.compactMap { name in ids.first { $0.value == name }?.key }
            await node.engine.moveInQueue(chosen, by: direction)
            for _ in 0..<4 {
                await node.poll()
                try? await Task.sleep(for: .milliseconds(150))
            }
            return node.statuses.values.sorted { $0.queuePosition < $1.queuePosition }.compactMap { ids[$0.torrentID] }.joined()
        }
        #expect(await order(after: ["A", "B"], by: -1) == "ABCD")
        #expect(await order(after: ["C", "D"], by: 1) == "ABCD")
        #expect(await order(after: ["B", "D"], by: -1) == "BADC")
        #expect(await order(after: ["B", "A"], by: 1) == "DBAC")
        #expect(await order(after: ["B", "C"], by: -2) == "BCDA")
        #expect(await order(after: ["B", "D"], by: 2) == "CABD")
        await node.engine.shutdown()
    }

    @Test func magnetPreviewsFollowThePEXSetting() async throws {
        let node = try Node()
        defer { try? FileManager.default.removeItem(at: node.root) }
        var preferences = Preferences()
        preferences.enableDHT = false
        preferences.enableLSD = false
        preferences.portMapping = false
        preferences.networkInterface = "127.0.0.1"
        preferences.enablePEX = false
        await node.engine.start(directory: node.root, preferences: preferences, alternate: false, port: node.port, proxyPassword: "")
        let id = try await node.engine.beginPreview(magnet: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567")
        #expect(await !node.engine.isPEXEnabled(id))
        preferences.enablePEX = true
        await node.engine.apply(preferences, alternate: false, port: node.port, proxyPassword: "")
        #expect(await node.engine.isPEXEnabled(id))
        preferences.enablePEX = false
        await node.engine.apply(preferences, alternate: false, port: node.port, proxyPassword: "")
        #expect(await !node.engine.isPEXEnabled(id))
        await node.engine.shutdown()
    }

    @Test func quickPriorityChangesAllStick() async throws {
        let node = try Node()
        defer { try? FileManager.default.removeItem(at: node.root) }
        let folder = node.root.appending(path: "Many")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for i in 0..<40 { try Data(repeating: UInt8(i), count: 20_000).write(to: folder.appending(path: "\(i).bin")) }
        _ = await node.start(.prefer)
        let id = try await node.engine.add(file: try await TorrentCreation(source: folder).run(), options: AddOptions(savePath: node.files.path(percentEncoded: false)))
        #expect(await wait(10, node) { node.statuses[id]?.state == .downloading })
        let indexes = await node.engine.files(id).map(\.index)
        #expect(indexes.count == 40)
        for index in indexes { await node.engine.setPriority(index % 2 == 0 ? 0 : 7, files: [index], torrent: id) }
        #expect(await wait(5, node) { await node.engine.files(id).allSatisfy { $0.priority == ($0.index % 2 == 0 ? 0 : 7) } })
        await node.engine.shutdown()
    }

    /// Resuming must win over the pause that follows checking a stopped torrent.
    @Test(arguments: [false, true])
    func resumingDuringACheckSticks(force: Bool) async throws {
        let (node, id, _) = try await seeded(.v1, .prefer)
        defer { try? FileManager.default.removeItem(at: node.root) }
        await node.engine.pause([id])
        #expect(await wait(5, node) { node.statuses[id]?.paused == true && node.statuses[id]?.autoManaged == false })
        await node.engine.recheck([id])
        if force { await node.engine.forceStart([id]) } else { await node.engine.resume([id]) }
        try await Task.sleep(for: .seconds(1))
        #expect(await wait(5, node) { node.statuses[id]?.state == .seeding && node.statuses[id]?.paused == false })
        // Without that it still pauses again.
        await node.engine.pause([id])
        await node.engine.recheck([id])
        try await Task.sleep(for: .seconds(1))
        #expect(await wait(5, node) { node.statuses[id]?.state == .seeding && node.statuses[id]?.paused == true })
        await node.engine.shutdown()
    }

    @Test func hugeSpeedLimitsStayLimits() async throws {
        let (node, id, _) = try await seeded(.v1, .prefer)
        defer { try? FileManager.default.removeItem(at: node.root) }
        await node.engine.setLimits(down: 3_000_000_000, up: 5_000_000_000, id)
        #expect(await wait(5, node) { (node.statuses[id]?.downloadLimit ?? 0) == 2_000_000_000 && (node.statuses[id]?.uploadLimit ?? 0) == 2_000_000_000 })
        await node.engine.shutdown()
    }

    @Test func movingToTheSameFolderIsNotAnError() async throws {
        let (node, id, _) = try await seeded(.v1, .prefer)
        defer { try? FileManager.default.removeItem(at: node.root) }
        var path = node.files.path(percentEncoded: false)
        await node.engine.move(id, to: path)
        while path.hasSuffix("/") { path.removeLast() }
        await node.engine.move(id, to: path)
        #expect(await !wait(3, node) { node.events.contains { $0.kind == .error } })
        await node.engine.shutdown()
    }

    @Test func encryptionIsActuallyRequired() async throws {
        let (seed, _, data) = try await seeded(.hybrid, .require)
        let peer = try Node()
        defer { for n in [seed, peer] { try? FileManager.default.removeItem(at: n.root) } }
        _ = await peer.start(.disable)
        let id = try await peer.engine.add(file: data, options: AddOptions(savePath: peer.files.path(percentEncoded: false)))
        _ = await peer.engine.addPeer("127.0.0.1", port: seed.port, id)
        #expect(await !wait(6, seed, peer) { (peer.statuses[id]?.downloaded ?? 0) > 0 })
        await seed.engine.shutdown()
        await peer.engine.shutdown()
    }

    @Test func skippedFilesStaySkippedAndStateSurvivesRestart() async throws {
        let (seed, _, data) = try await seeded(.v1, .prefer)
        let peer = try Node()
        defer { for n in [seed, peer] { try? FileManager.default.removeItem(at: n.root) } }
        _ = await peer.start(.prefer)
        let files = try Metainfo(data: data).files
        let two = try #require(files.first { $0.path.hasSuffix("two.bin") })
        let priorities = (0..<(try Metainfo(data: data).rawFileCount)).map { $0 == two.index ? 0 : 4 }
        let id = try await peer.engine.add(file: data, options: AddOptions(savePath: peer.files.path(percentEncoded: false), filePriorities: priorities))
        _ = await peer.engine.addPeer("127.0.0.1", port: seed.port, id)
        #expect(await wait(25, seed, peer) { peer.events.contains { $0.kind == .finished } })
        #expect(try same(seed, peer, "Sample/one.bin"))
        #expect(!FileManager.default.fileExists(atPath: peer.files.appending(path: "Sample/two.bin").path(percentEncoded: false)))
        #expect(throws: (any Error).self) { try Metainfo(data: Data("nonsense".utf8)) }
        await #expect(throws: (any Error).self) { try await peer.engine.add(file: data, options: AddOptions(savePath: "/tmp")) }
        await peer.engine.shutdown()
        await seed.engine.shutdown()

        let again = try Node(root: peer.root)
        #expect(await again.start(.prefer) == 1)
        #expect(await wait(10, again) { again.statuses[id]?.state == .finished })
        #expect(await again.engine.files(id).first { $0.index == two.index }?.priority == 0)
        await again.engine.remove([id])
        await again.engine.shutdown()
        #expect(try FileManager.default.contentsOfDirectory(atPath: peer.root.appending(path: "data/Resume").path(percentEncoded: false)).isEmpty)
    }

    @Test func blocklistNeverStopsLocalPeers() async throws {
        let (seed, _, data) = try await seeded(.v1, .prefer)
        let peer = try Node()
        defer { for n in [seed, peer] { try? FileManager.default.removeItem(at: n.root) } }
        _ = await peer.start(.prefer)
        await peer.engine.setBlocklist(IPBlocklist(data: Data("Everything:0.0.0.0-255.255.255.255".utf8)))
        let id = try await peer.engine.add(file: data, options: AddOptions(savePath: peer.files.path(percentEncoded: false)))
        // Loopback is exempt, so a list that blocks everything still allows local peers.
        _ = await peer.engine.addPeer("127.0.0.1", port: seed.port, id)
        #expect(await wait(25, seed, peer) { peer.events.contains { $0.kind == .finished } })
        await seed.engine.shutdown()
        await peer.engine.shutdown()
    }
}
