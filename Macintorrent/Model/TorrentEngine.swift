import Foundation
import OSLog

nonisolated struct AddOptions: Sendable {
    var savePath: String
    var filePriorities: [Int] = []
    var paused = false
    var sequential = false
    var skipHashCheck = false
}

/// Owns the libtorrent session. BTEngine is not thread safe and some of its calls block
/// for a few milliseconds, so everything runs on one dedicated queue instead of the
/// shared concurrency pool.
actor TorrentEngine {
    private let queue = DispatchSerialQueue(label: "com.richstokes.macintorrent.engine", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private var engine: BTEngine?
    private let log = Logger(subsystem: "com.richstokes.macintorrent", category: "engine")
    private var preferences = Preferences()
    private var alternate = false
    private var statuses: [String: EngineStatus] = [:]
    private var policies: [String: SlowPeerPolicy] = [:]
    private var lastPeerCheck = -Double.infinity

    @discardableResult
    func start(
        directory: URL, preferences: Preferences, alternate: Bool, port: Int, proxyPassword: String, blocklist: IPBlocklist? = nil
    ) -> Int {
        self.preferences = preferences
        self.alternate = alternate
        let engine = BTEngine(
            dataDirectory: directory,
            settings: preferences.engineSettings(alternate: alternate, port: port, proxyPassword: proxyPassword)
        )
        self.engine = engine
        // Before any torrent is loaded, so nothing connects unfiltered.
        engine.setBlocklist(blocklist)
        return engine.restoreTorrents(
            withMaxConnections: preferences.maxConnectionsPerTorrent,
            maxUploads: preferences.maxUploadSlotsPerTorrent,
            enablePEX: preferences.enablePEX
        )
    }

    func shutdown() {
        engine?.shutdown()
        engine = nil
    }

    func refreshNetwork(mapPorts: Bool) { engine?.refreshNetworkAndMapPorts(mapPorts) }

    func apply(_ preferences: Preferences, alternate: Bool, port: Int, proxyPassword: String) {
        let old = self.preferences
        self.preferences = preferences
        self.alternate = alternate
        if old.replaceSlowPeers && !preferences.replaceSlowPeers {
            policies = [:]
            statuses.keys.forEach { engine?.allowIgnoredPeers(forTorrent: $0) }
        }
        engine?.applySettings(preferences.engineSettings(alternate: alternate, port: port, proxyPassword: proxyPassword))
        // libtorrent only checks the encryption policy when a connection is made.
        let allowed = preferences.encryptionLevel.rawValue, wasAllowed = old.encryptionLevel.rawValue
        if preferences.encryption == .require && (old.encryption != .require || wasAllowed & ~allowed != 0) { engine?.reconnectPeers() }
        if old.maxConnectionsPerTorrent != preferences.maxConnectionsPerTorrent
            || old.maxUploadSlotsPerTorrent != preferences.maxUploadSlotsPerTorrent
            || old.enablePEX != preferences.enablePEX {
            engine?.applyPerTorrentMaxConnections(
                preferences.maxConnectionsPerTorrent,
                maxUploads: preferences.maxUploadSlotsPerTorrent,
                enablePEX: preferences.enablePEX
            )
        }
    }

    func setBlocklist(_ blocklist: IPBlocklist?) { engine?.setBlocklist(blocklist) }
    func poll() -> EngineSnapshot? {
        guard let snapshot = engine?.poll() else { return nil }
        for status in snapshot.changed { statuses[status.torrentID] = status }
        replaceSlowPeers(totalPeers: snapshot.peerCount)
        return snapshot
    }

    func saveModified() { engine?.saveModifiedTorrents() }

    // MARK: Slow peers

    /// See SlowPeerPolicy for when and why a peer is dropped.
    private func replaceSlowPeers(totalPeers: Int) {
        let now = ProcessInfo.processInfo.systemUptime
        guard preferences.replaceSlowPeers, let engine, now - lastPeerCheck >= SlowPeerPolicy.interval - 0.5 else { return }
        lastPeerCheck = now

        let totalRate = statuses.values.reduce(0) { $0 + $1.downloadRate }
        let globalLimit = 1000 * (alternate ? preferences.alternateDownloadLimit : preferences.limitDownload ? preferences.downloadLimit : 0)
        let globallyFull = Double(totalPeers) >= Double(preferences.maxConnections) * SlowPeerPolicy.fullness

        for (id, status) in statuses {
            guard status.state == .downloading, !status.paused else {
                policies[id] = nil
                // How fast they send stops mattering once we only upload.
                if status.state == .finished || status.state == .seeding, engine.ignoredPeerCount(forTorrent: id) > 0 {
                    engine.allowIgnoredPeers(forTorrent: id)
                }
                continue
            }
            let ignored = engine.ignoredPeerCount(forTorrent: id)
            let connections = status.connectionCount
            // Safety net: if the swarm has shrunk, slow peers beat no peers.
            if ignored > 0, connections < max(10, status.connectionLimit / 4) {
                engine.allowIgnoredPeers(forTorrent: id)
                policies[id] = nil
                continue
            }
            let conditions = SlowPeerPolicy.Conditions(
                connections: connections,
                connectionLimit: globallyFull ? connections : status.connectionLimit,
                sparePeers: status.connectCandidates - engine.ignoredCandidateCount(forTorrent: id),
                isRateLimited: Self.isNear(status.downloadRate, status.downloadLimit) || Self.isNear(totalRate, globalLimit),
                secondsLeft: status.downloadRate > 0 ? Double(status.wantedSize - status.wantedDone) / Double(status.downloadRate) : nil
            )
            let peers = conditions.isRateLimited ? [] : engine.peers(forTorrent: id).map {
                SlowPeerPolicy.Peer(
                    address: $0.address, downloaded: $0.downloaded, isInteresting: $0.interesting,
                    isChokingUs: $0.chokingUs, hasRequests: $0.hasRequests, isExempt: $0.webSeed || $0.local
                )
            }
            let slow = policies[id, default: SlowPeerPolicy()].update(
                peers, conditions: conditions, threshold: Double(preferences.slowPeerThreshold) * 1000, now: now
            )
            log.debug("Slow peer check: \(connections)/\(conditions.connectionLimit) connections, \(conditions.sparePeers) spare, limited \(conditions.isRateLimited), \(Int(conditions.secondsLeft ?? -1))s left, \(self.policies[id]?.measuredPeers ?? 0) measured averaging \(Int((self.policies[id]?.averageRate ?? 0) / 1000)) KB/s, \(self.policies[id]?.idlePeers ?? 0) idle")
            guard !slow.isEmpty else { continue }
            engine.ignorePeers(slow, torrent: id)
            log.notice("Dropped \(slow.count) slow peers, \(ignored + slow.count) ignored, \(connections) connections, \(conditions.sparePeers) spare")
        }
    }

    private static func isNear(_ rate: Int64, _ limit: Int) -> Bool { limit > 0 && Double(rate) >= Double(limit) * 0.85 }

    func ignorePeers(_ addresses: [String], _ id: String) { engine?.ignorePeers(addresses, torrent: id) }
    func allowIgnoredPeers(_ id: String) { engine?.allowIgnoredPeers(forTorrent: id) }
    func ignoredCandidateCount(_ id: String) -> Int { engine?.ignoredCandidateCount(forTorrent: id) ?? 0 }
    func ignoredPeerCount(_ id: String) -> Int { engine?.ignoredPeerCount(forTorrent: id) ?? 0 }

    // MARK: Adding

    private func running() throws -> BTEngine {
        guard let engine else { throw CocoaError(.featureUnsupported) }
        return engine
    }

    private func bridged(_ options: AddOptions) -> EngineAddOptions {
        let result = EngineAddOptions()
        result.savePath = options.savePath
        result.filePriorities = options.filePriorities.map { NSNumber(value: $0) }
        result.paused = options.paused
        result.sequential = options.sequential
        result.skipHashCheck = options.skipHashCheck
        result.preallocate = preferences.preallocate
        result.enablePEX = preferences.enablePEX
        result.maxConnections = preferences.maxConnectionsPerTorrent
        result.maxUploads = preferences.maxUploadSlotsPerTorrent
        return result
    }

    func add(file data: Data, options: AddOptions) throws -> String {
        try running().addTorrentData(data, options: bridged(options))
    }

    func add(magnet: String, options: AddOptions) throws -> String {
        try running().addMagnet(magnet, options: bridged(options))
    }

    func beginPreview(magnet: String) throws -> String { try running().beginMagnetPreview(magnet, enablePEX: preferences.enablePEX) }
    func isPEXEnabled(_ id: String) -> Bool { engine?.isPEXEnabled(forTorrent: id) ?? false }

    func commitPreview(_ id: String, options: AddOptions) throws -> String {
        try running().commitPreview(id, options: bridged(options))
    }

    func cancelPreview(_ id: String) { engine?.cancelPreview(id) }

    // MARK: Control

    /// Removes everything in one go and returns the files each torrent owns.
    @discardableResult
    func remove(_ ids: [String]) -> [String: [String]] {
        var owned: [String: [String]] = [:]
        for id in ids {
            // A skipped file was never written, so anything at its path is the user's own.
            owned[id] = files(id).filter { $0.priority > 0 }.map(\.path)
            engine?.removeTorrent(id)
            statuses[id] = nil
            policies[id] = nil
        }
        return owned
    }
    func pause(_ ids: [String]) { ids.forEach { engine?.pause($0) } }
    func resume(_ ids: [String]) { ids.forEach { engine?.resume($0) } }
    func forceStart(_ ids: [String]) { ids.forEach { engine?.forceStart($0) } }
    func recheck(_ ids: [String]) { ids.forEach { engine?.recheck($0) } }
    func reannounce(_ ids: [String]) { ids.forEach { engine?.reannounce($0) } }
    func setSequential(_ on: Bool, _ ids: [String]) { ids.forEach { engine?.setSequential(on, torrent: $0) } }
    func setSuperSeeding(_ on: Bool, _ ids: [String]) { ids.forEach { engine?.setSuperSeeding(on, torrent: $0) } }
    func setLimits(down: Int, up: Int, _ id: String) { engine?.setDownloadLimit(down, uploadLimit: up, torrent: id) }
    /// False if the data is already there. Otherwise an event tells how it went.
    @discardableResult
    func move(_ id: String, to path: String) -> Bool { engine?.moveStorage(id, toPath: path) ?? true }
    func moveInQueue(_ ids: [String], by direction: Int) {
        engine?.move(inQueue: ids, by: direction)
    }
    func setPriority(_ priority: Int, files: [Int], torrent id: String) {
        engine?.setPriority(priority, files: files.map { NSNumber(value: $0) }, torrent: id)
    }
    func addTracker(_ url: String, _ id: String) { engine?.addTracker(url, torrent: id) }
    func removeTracker(_ url: String, _ id: String) { engine?.removeTracker(url, torrent: id) }
    func addPeer(_ address: String, port: Int, _ id: String) -> Bool { engine?.addPeer(address, port: port, torrent: id) ?? false }

    // MARK: Details

    func metainfo(_ id: String) -> Metainfo? { engine?.metainfo(forTorrent: id) }
    func files(_ id: String) -> [EngineFile] { engine?.files(forTorrent: id) ?? [] }
    func peers(_ id: String) -> [EnginePeer] { engine?.peers(forTorrent: id) ?? [] }
    func trackers(_ id: String) -> [EngineTracker] { engine?.trackers(forTorrent: id) ?? [] }
    func pieceMap(_ id: String) -> Data { engine?.pieceMap(forTorrent: id) ?? Data() }
    func magnetLink(_ id: String) -> String? { engine?.magnetLink(forTorrent: id) }
    func torrentFile(_ id: String) throws -> Data { try running().torrentFile(forTorrent: id) }
}
