import SwiftUI

/// Per-torrent data the engine knows nothing about.
nonisolated struct TorrentMeta: Codable, Equatable, Sendable {
    var label = ""
    /// Where the data goes once complete, when downloading into the incomplete folder.
    var finalPath: String?
    var completionHandled = false
    var seedLimitHandled = false
    /// nil follows the global setting, 0 means seed forever.
    var ratioLimit: Double?
}

nonisolated extension TorrentMeta {
    /// Fields added in a later version are missing from older files. That must not cost the rest.
    init(from decoder: any Decoder) throws {
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        label = try saved.decodeIfPresent(String.self, forKey: .label) ?? label
        finalPath = try saved.decodeIfPresent(String.self, forKey: .finalPath)
        completionHandled = try saved.decodeIfPresent(Bool.self, forKey: .completionHandled) ?? completionHandled
        seedLimitHandled = try saved.decodeIfPresent(Bool.self, forKey: .seedLimitHandled) ?? seedLimitHandled
        ratioLimit = try saved.decodeIfPresent(Double.self, forKey: .ratioLimit)
    }
}

nonisolated enum TorrentPhase: Int, Sendable {
    case error, checking, fetchingMetadata, downloading, moving, seeding, queued, paused, completed

    var title: String {
        switch self {
        case .error: "Error"
        case .checking: "Checking"
        case .fetchingMetadata: "Fetching metadata"
        case .downloading: "Downloading"
        case .moving: "Moving"
        case .seeding: "Seeding"
        case .queued: "Queued"
        case .paused: "Paused"
        case .completed: "Completed"
        }
    }

    var symbol: String {
        switch self {
        case .error: "exclamationmark.triangle.fill"
        case .checking: "checkmark.arrow.trianglehead.counterclockwise"
        case .fetchingMetadata: "magnifyingglass"
        case .downloading: "arrow.down.circle.fill"
        case .moving: "folder.fill"
        case .seeding: "arrow.up.circle.fill"
        case .queued: "clock.fill"
        case .paused: "pause.circle.fill"
        case .completed: "checkmark.circle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .error: .red
        case .downloading: .blue
        case .seeding, .completed: .green
        case .checking, .fetchingMetadata, .moving: .orange
        case .queued, .paused: .secondary
        }
    }
}

nonisolated struct Torrent: Identifiable, Equatable, Sendable {
    let status: EngineStatus
    var meta: TorrentMeta

    var id: String { status.torrentID }
    var name: String { status.name.isEmpty ? (status.infoHashV1 ?? status.infoHashV2 ?? "Unknown") : status.name }
    var label: String { meta.label }

    var isFinished: Bool { status.state == .finished || status.state == .seeding }
    /// Stopped by the user, as opposed to waiting in the queue.
    var isStopped: Bool { status.paused && !status.autoManaged }

    /// Includes failed torrents, and stopped ones that are only running to be checked.
    var canResume: Bool { isStopped || phase == .error || status.stopsAfterCheck }

    var phase: TorrentPhase {
        if status.errorMessage != nil { return .error }
        if status.movingStorage { return .moving }
        if status.paused { return status.autoManaged ? .queued : (isFinished ? .completed : .paused) }
        switch status.state {
        case .checkingResume, .checking: return .checking
        case .fetchingMetadata: return .fetchingMetadata
        case .downloading: return .downloading
        case .finished, .seeding: return .seeding
        @unknown default: return .queued
        }
    }

    // Sort keys. Table comparators need plain comparable values.
    var phaseOrder: Int { phase.rawValue }
    var progress: Double { status.progress }
    var size: Int64 { status.wantedSize }
    var downloadRate: Int64 { status.downloadRate }
    var uploadRate: Int64 { status.uploadRate }
    var seeds: Int { status.connectedSeeds }
    var peers: Int { status.connectedPeers }
    var added: Date { status.addedDate }
    var queueOrder: Int { status.queuePosition < 0 ? .max : status.queuePosition }

    /// Falls back to the data on disk for torrents that were seeded without downloading.
    var ratio: Double {
        let base = max(status.downloaded, status.totalDone)
        return base > 0 ? Double(status.uploaded) / Double(base) : 0
    }

    /// Seconds left, or nil when it can't be estimated.
    var eta: Double? {
        guard phase == .downloading, status.downloadRate > 0 else { return nil }
        return Double(status.wantedSize - status.wantedDone) / Double(status.downloadRate)
    }
    var etaOrder: Double { eta ?? .infinity }
}

nonisolated enum SidebarFilter: Hashable, Sendable {
    case all, downloading, seeding, completed, active, paused, error
    case label(String)

    static let library: [SidebarFilter] = [.all, .downloading, .seeding, .completed, .active, .paused, .error]

    var title: String {
        switch self {
        case .all: "All"
        case .downloading: "Downloading"
        case .seeding: "Seeding"
        case .completed: "Completed"
        case .active: "Active"
        case .paused: "Paused"
        case .error: "Errors"
        case .label(let name): name
        }
    }

    var symbol: String {
        switch self {
        case .all: "tray.full"
        case .downloading: "arrow.down.circle"
        case .seeding: "arrow.up.circle"
        case .completed: "checkmark.circle"
        case .active: "bolt"
        case .paused: "pause.circle"
        case .error: "exclamationmark.triangle"
        case .label: "tag"
        }
    }

    func matches(_ t: Torrent) -> Bool {
        switch self {
        case .all: true
        case .downloading: !t.isFinished && !t.isStopped && t.phase != .error
        case .seeding: t.phase == .seeding
        case .completed: t.isFinished
        case .active: t.downloadRate > 0 || t.uploadRate > 0
        case .paused: t.isStopped
        case .error: t.phase == .error
        case .label(let name): t.label == name
        }
    }
}

nonisolated enum Format {
    static func bytes(_ n: Int64) -> String { max(0, n).formatted(.byteCount(style: .file, spellsOutZero: false)) }
    /// Never in single bytes, which nobody needs and which don't fit the table's columns.
    static func rate(_ n: Int64) -> String {
        // The formatter falls back to bytes below 1 kB, whatever units it is given.
        (n > 0 ? max(1000, n) : 0).formatted(.byteCount(style: .file, allowedUnits: [.kb, .mb, .gb], spellsOutZero: false)) + "/s"
    }
    /// Blank instead of a column full of zeros.
    static func rateOrBlank(_ n: Int64) -> String { n > 0 ? rate(n) : "" }
    static func percent(_ p: Double) -> String {
        // Never round up to 100% before it is really done.
        (p >= 1 ? 1 : min(p, 0.999)).formatted(.percent.precision(.fractionLength(p >= 1 ? 0 : 1)))
    }
    static func ratio(_ r: Double) -> String { r.formatted(.number.precision(.fractionLength(2))) }
    static func duration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < 86400 * 365 else { return "∞" }
        return Duration.seconds(Int(seconds)).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2))
    }
}
