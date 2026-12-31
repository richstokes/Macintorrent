import Foundation

/// Decides which peers of one torrent are wasting a connection slot.
///
/// A slow peer only costs something when a better one is waiting for its slot, and a peer
/// can look slow for reasons that aren't its fault. So a peer is dropped only when all of
/// this holds:
///
/// 1. The torrent is short of slots and has plenty of untried peers to replace it with.
/// 2. Our own speed limit isn't what is holding the peers back.
/// 3. The peer had a fair chance: we were unchoked and asking for data for a full measuring
///    window, not counting the time it takes to ramp up. Time spent choked doesn't count
///    towards its rate, since taking turns is how the protocol works.
/// 4. Its average is below the user's threshold and below half the average of all measured
///    peers. The second part matters when everyone is slow or our line is full: equal
///    peers are left alone, and only the ones trailing behind are cycled out.
///
/// A peer that has what we want but keeps us choked and sends nothing for minutes is dropped
/// under the first two conditions, because it uses a slot without ever giving it a rate.
///
/// Only a few go per round, so replacements get measured before more are dropped.
nonisolated struct SlowPeerPolicy: Sendable {
    static let rampUp = 20.0
    static let window = 60.0
    static let interval = 5.0
    static let idleLimit = 180.0
    static let roundInterval = 15.0
    static let fullness = 0.9
    static let minimumSpare = 20
    static let shareOfAverage = 0.5
    /// Close to the end requests dry up and everyone looks slow.
    static let minimumTimeLeft = 60.0

    struct Peer: Sendable {
        var address: String
        /// Total payload bytes received over this connection.
        var downloaded: Int64
        /// It has pieces we want.
        var isInteresting = true
        /// It isn't letting us download right now.
        var isChokingUs = false
        /// We are waiting for blocks we asked for.
        var hasRequests = true
        /// Web seeds and peers on the local network are never dropped.
        var isExempt = false
    }

    struct Conditions: Sendable {
        var connections: Int
        var connectionLimit: Int
        /// Known peers we aren't connected to and haven't ignored.
        var sparePeers: Int
        var isRateLimited: Bool
        var secondsLeft: Double?

        var allowsDropping: Bool {
            Double(connections) >= Double(connectionLimit) * SlowPeerPolicy.fullness
                && sparePeers >= SlowPeerPolicy.minimumSpare
                && !isRateLimited
                && (secondsLeft ?? .infinity) >= SlowPeerPolicy.minimumTimeLeft
        }
    }

    private struct Track {
        var downloaded: Int64
        var wasOpen = false
        var hadRequests = false
        var idle = 0.0
        var rampUpLeft = SlowPeerPolicy.rampUp
        var samples: [(seconds: Double, bytes: Int64)] = []

        /// Bytes per second over the window, or nil until the window is full.
        var average: Double? {
            let seconds = samples.reduce(0) { $0 + $1.seconds }
            guard seconds >= SlowPeerPolicy.window * 0.95 else { return nil }
            return Double(samples.reduce(0) { $0 + $1.bytes }) / seconds
        }
    }

    private var tracks: [String: Track] = [:]
    /// For logging.
    private(set) var measuredPeers = 0
    private(set) var idlePeers = 0
    private(set) var averageRate = 0.0
    private var lastSample: Double?
    private var lastRound = -Double.infinity

    /// Feed this every `interval` seconds. Returns the addresses to drop, slowest first.
    mutating func update(_ peers: [Peer], conditions: Conditions, threshold: Double, now: Double) -> [String] {
        // Rates measured while our own limit held them down would be misleading later. The other
        // conditions only gate the dropping: they come and go as peers do, and starting over
        // each time would mean never finishing a measurement.
        guard !conditions.isRateLimited else {
            self = SlowPeerPolicy()
            return []
        }
        let elapsed = lastSample.map { now - $0 } ?? 0
        lastSample = now

        var next: [String: Track] = [:]
        for peer in peers where !peer.isExempt {
            var track = tracks[peer.address] ?? Track(downloaded: peer.downloaded)
            if peer.downloaded < track.downloaded {
                // Same address, new connection.
                track = Track(downloaded: peer.downloaded)
            }
            let received = peer.downloaded - track.downloaded
            let isOpen = peer.isInteresting && !peer.isChokingUs
            // A fast peer's queue is often empty at the moment of sampling, so data that
            // arrived counts as proof that we were asking.
            let wasAsked = received > 0 || peer.hasRequests || track.hadRequests
            if received > 0 || isOpen || !peer.isInteresting { track.idle = 0 } else { track.idle += elapsed }
            if track.wasOpen && isOpen && wasAsked && elapsed > 0 {
                if track.rampUpLeft > 0 {
                    track.rampUpLeft -= elapsed
                } else {
                    track.samples.append((elapsed, received))
                    while track.samples.dropFirst().reduce(0, { $0 + $1.seconds }) >= Self.window { track.samples.removeFirst() }
                }
            }
            track.downloaded = peer.downloaded
            track.wasOpen = isOpen
            track.hadRequests = peer.hasRequests
            next[peer.address] = track
        }
        tracks = next

        let measured = tracks.compactMap { address, track in track.average.map { (address: address, rate: $0) } }
        let idle = tracks.filter { $0.value.idle >= Self.idleLimit }.map(\.key).sorted()
        let isIdle = Set(idle)
        measuredPeers = measured.count
        idlePeers = idle.count
        // Nothing measured, or nothing coming in at all, says more about us than about them.
        guard !measured.isEmpty else { return [] }
        let average = measured.reduce(0) { $0 + $1.rate } / Double(measured.count)
        averageRate = average
        guard average > 0, conditions.allowsDropping, now - lastRound >= Self.roundInterval else { return [] }
        let cutoff = min(threshold, average * Self.shareOfAverage)
        let slow = measured.filter { $0.rate < cutoff && !isIdle.contains($0.address) }.sorted { ($0.rate, $0.address) < ($1.rate, $1.address) }.map(\.address)
        let candidates = idle + slow
        guard !candidates.isEmpty else { return [] }
        lastRound = now
        let dropped = Array(candidates.prefix(max(1, conditions.connections / 20)))
        for address in dropped { tracks[address] = nil }
        return dropped
    }
}
