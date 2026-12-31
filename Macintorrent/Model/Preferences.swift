import Foundation

nonisolated enum EncryptionMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case prefer, require, disable
    var id: Self { self }
    var title: String {
        switch self {
        case .prefer: "Prefer encrypted peers"
        case .require: "Only encrypted peers"
        case .disable: "Don’t use encryption"
        }
    }
}

nonisolated enum EncryptionLevel: Int, Codable, CaseIterable, Identifiable, Sendable {
    // Raw values match libtorrent's enc_level.
    case handshake = 1, rc4 = 2, both = 3
    var id: Self { self }
    var title: String {
        switch self {
        case .both: "Header or full stream"
        case .rc4: "Full stream only (RC4)"
        case .handshake: "Header only"
        }
    }
}

nonisolated enum ProxyKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case none, socks4, socks5, http
    var id: Self { self }
    var title: String {
        switch self {
        case .none: "None"
        case .socks4: "SOCKS4"
        case .socks5: "SOCKS5"
        case .http: "HTTP"
        }
    }
}

nonisolated enum SeedLimitAction: String, Codable, CaseIterable, Identifiable, Sendable {
    case pause, remove
    var id: Self { self }
    var title: String { self == .pause ? "Pause the torrent" : "Remove from the list" }
}

/// Everything the user can configure. Rates are in KB/s.
nonisolated struct Preferences: Codable, Equatable, Sendable {
    // General
    var showAddSheet = true
    var confirmRemoval = true
    var trashTorrentFileAfterAdding = false
    var showMenuBarExtra = true
    var showDockBadge = true
    var notifyOnCompletion = true
    var notifyOnError = true
    var preventSleep = true

    // Downloads
    var downloadFolder = URL.downloadsDirectory.path(percentEncoded: false) {
        didSet { if downloadFolder != oldValue { lastFolder = "" } }
    }
    /// The folder last used in the add sheet. Empty when that's `downloadFolder`.
    var lastFolder = ""
    var useIncompleteFolder = false
    var incompleteFolder = URL.downloadsDirectory.appending(path: "Incomplete").path(percentEncoded: false)
    var useWatchFolder = false
    var watchFolder = URL.downloadsDirectory.path(percentEncoded: false)
    var startAutomatically = true
    var preallocate = false

    // Queue and seeding
    var maxActiveDownloads = 5
    var maxActiveSeeds = 5
    var maxActiveTorrents = 15
    var ignoreSlowTorrents = true
    var limitRatio = false
    var ratioLimit = 2.0
    var limitSeedTime = false
    var seedTimeLimitMinutes = 1440
    var seedLimitAction = SeedLimitAction.pause

    // Bandwidth
    var limitDownload = false
    var downloadLimit = 5000
    var limitUpload = false
    var uploadLimit = 1000
    var alternateEnabled = false
    var alternateDownloadLimit = 500
    var alternateUploadLimit = 100
    var alternateScheduled = false
    var alternateStartMinute = 9 * 60
    var alternateEndMinute = 17 * 60
    /// Calendar weekday numbers, 1 is Sunday.
    var alternateDays: Set<Int> = [2, 3, 4, 5, 6]
    var countOverhead = true

    // Connections
    // Sized for ~100 Mbps over Wi-Fi. 60 peers fill that at ~200 KB/s each, and more mostly
    // adds overhead and entries in the router's connection table.
    var maxConnections = 200
    var maxConnectionsPerTorrent = 60
    var maxUploadSlots = 20
    var maxUploadSlotsPerTorrent = 8
    var connectionsPerSecond = 30
    var replaceSlowPeers = true
    var slowPeerThreshold = 250
    var listenPort = 51413
    var randomPort = false
    var portMapping = true
    var enableTCP = true
    var enableUTP = true
    var networkInterface = ""

    // Privacy and protocol
    var encryption = EncryptionMode.require
    var encryptionLevel = EncryptionLevel.both
    var enableDHT = true
    var enablePEX = true
    var enableLSD = true
    var anonymousMode = false
    var validateHTTPSTrackers = true
    var useBlocklist = true
    var blocklistSource = Preferences.defaultBlocklist

    static let defaultBlocklist = "https://raw.githubusercontent.com/Naunter/BT_BlockLists/master/bt_blocklists.gz"

    // Proxy. The password lives in the keychain.
    var proxyKind = ProxyKind.none
    var proxyHost = ""
    var proxyPort = 1080
    var proxyAuthenticates = false
    var proxyUsername = ""
    var proxyPeers = true
    var proxyTrackers = true
    var proxyHostnames = true

    // Advanced
    var diskThreads = 10
    /// Only used to check existing files. Good for SSDs; 1 is better for a hard disk.
    var hashThreads = 4
    var openFiles = 200
    /// About 5 seconds of a 100 Mbps download, enough to ride out a busy disk.
    var diskQueueMB = 64
    var announceToAllTrackers = false
}

nonisolated extension Preferences {
    /// Where the add sheet starts. Skips a remembered folder that's gone, such as on an ejected disk.
    var suggestedFolder: String {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: lastFolder, isDirectory: &isDirectory)
        return exists && isDirectory.boolValue ? lastFolder : downloadFolder
    }

    mutating func rememberFolder(_ path: String) {
        lastFolder = path == downloadFolder ? "" : path
    }

    /// True when the alternate limits should apply right now.
    func alternateActive(at date: Date = .now, calendar: Calendar = .current) -> Bool {
        if alternateEnabled { return true }
        guard alternateScheduled else { return false }
        let parts = calendar.dateComponents([.weekday, .hour, .minute], from: date)
        guard let weekday = parts.weekday, let hour = parts.hour, let minute = parts.minute else { return false }
        let now = hour * 60 + minute
        if alternateStartMinute <= alternateEndMinute {
            return alternateDays.contains(weekday) && now >= alternateStartMinute && now < alternateEndMinute
        }
        // Overnight window: the part after midnight belongs to the previous day.
        if now >= alternateStartMinute { return alternateDays.contains(weekday) }
        let yesterday = weekday == 1 ? 7 : weekday - 1
        return now < alternateEndMinute && alternateDays.contains(yesterday)
    }

    /// Translates to libtorrent setting names. `port` is resolved by the caller so a random port stays put.
    func engineSettings(alternate: Bool, port: Int, proxyPassword: String) -> [String: any Sendable] {
        let down = alternate ? alternateDownloadLimit : (limitDownload ? downloadLimit : 0)
        let up = alternate ? alternateUploadLimit : (limitUpload ? uploadLimit : 0)
        // enc_policy: 0 forced, 1 enabled, 2 disabled.
        let policy = switch encryption {
        case .require: 0
        case .prefer: 1
        case .disable: 2
        }
        // proxy_type_t: 0 none, 1 socks4, 2 socks5, 3 socks5 + password, 4 http, 5 http + password.
        let proxy = switch proxyKind {
        case .none: 0
        case .socks4: 1
        case .socks5: proxyAuthenticates ? 3 : 2
        case .http: proxyAuthenticates ? 5 : 4
        }
        let listen = networkInterface.isEmpty ? "0.0.0.0:\(port),[::]:\(port)" : "\(networkInterface):\(port)"

        return [
            "download_rate_limit": down * 1000,
            "upload_rate_limit": up * 1000,
            "rate_limit_ip_overhead": countOverhead,

            "active_downloads": maxActiveDownloads,
            "active_seeds": maxActiveSeeds,
            "active_limit": maxActiveTorrents,
            "dont_count_slow_torrents": ignoreSlowTorrents,

            "connections_limit": maxConnections,
            "unchoke_slots_limit": maxUploadSlots,
            "connection_speed": connectionsPerSecond,
            "listen_interfaces": listen,
            // Binding outgoing sockets too means nothing leaks if a VPN interface goes down.
            "outgoing_interfaces": networkInterface,
            "enable_upnp": portMapping,
            "enable_natpmp": portMapping,
            "enable_incoming_tcp": enableTCP,
            "enable_outgoing_tcp": enableTCP,
            "enable_incoming_utp": enableUTP,
            "enable_outgoing_utp": enableUTP,

            "out_enc_policy": policy,
            "in_enc_policy": policy,
            "allowed_enc_level": encryptionLevel.rawValue,
            "prefer_rc4": encryption != .disable && encryptionLevel != .handshake,
            "enable_dht": enableDHT,
            "enable_lsd": enableLSD,
            // The blocklist is for peers. Popular lists also cover well-known trackers and most
            // DHT bootstrap nodes, and blocking those stops torrents from finding anyone.
            "apply_ip_filter_to_trackers": false,
            "apply_filter_to_dht": false,
            "anonymous_mode": anonymousMode,
            "validate_https_trackers": validateHTTPSTrackers,
            "dht_bootstrap_nodes": "dht.libtorrent.org:25401,router.bittorrent.com:6881,dht.transmissionbt.com:6881,router.utorrent.com:6881",

            "proxy_type": proxy,
            "proxy_hostname": proxyKind == .none ? "" : proxyHost,
            "proxy_port": proxyPort,
            "proxy_username": proxyAuthenticates ? proxyUsername : "",
            "proxy_password": proxyAuthenticates ? proxyPassword : "",
            "proxy_peer_connections": proxyPeers,
            "proxy_tracker_connections": proxyTrackers,
            "proxy_hostnames": proxyHostnames,

            "aio_threads": diskThreads,
            "hashing_threads": hashThreads,
            "file_pool_size": openFiles,
            "max_queued_disk_bytes": diskQueueMB * 1024 * 1024,
            "announce_to_all_trackers": announceToAllTrackers,
            "announce_to_all_tiers": announceToAllTrackers,
        ]
    }

    // MARK: Persistence

    /// Defaults that have since changed. Files without a version have every value written out, so
    /// these can't be told apart from a choice and are taken to be the old default.
    private static let retiredDefaults = [
        "maxConnections": 500, "maxConnectionsPerTorrent": 100, "maxUploadSlots": 50, "hashThreads": 2, "diskQueueMB": 16,
    ]
    private static let versionKey = "formatVersion"

    /// Only what differs from the defaults, so better defaults in a later version take effect.
    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        let defaults = try JSONSerialization.jsonObject(with: encoder.encode(Preferences())) as? [String: Any] ?? [:]
        var values = try JSONSerialization.jsonObject(with: encoder.encode(self)) as? [String: Any] ?? [:]
        // Sets are written in no particular order, so they may be kept without need. That's harmless.
        values = values.filter { key, value in !(value as AnyObject).isEqual(defaults[key]) }
        values[Self.versionKey] = 2
        return try JSONSerialization.data(withJSONObject: values, options: [.prettyPrinted, .sortedKeys])
    }

    /// Overlays saved values on the defaults, so settings added in a later version decode cleanly.
    static func decode(_ data: Data) -> Preferences {
        let defaults = Preferences()
        guard let base = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(defaults)) as? [String: Any],
              var saved = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return defaults }
        if saved[versionKey] == nil {
            for (key, old) in retiredDefaults where saved[key] as? Int == old { saved[key] = nil }
        }
        guard let merged = try? JSONSerialization.data(withJSONObject: base.merging(saved) { $1 }) else { return defaults }
        return (try? JSONDecoder().decode(Preferences.self, from: merged)) ?? defaults
    }
}
