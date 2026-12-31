import Testing
@testable import Macintorrent

/// Runs the policy against simulated swarms. Rates are in KB/s.
struct SlowPeerPolicyTests {
    struct Swarm {
        var policy = SlowPeerPolicy()
        var rates: [String: Double]
        var conditions = SlowPeerPolicy.Conditions(connections: 100, connectionLimit: 100, sparePeers: 200, isRateLimited: false, secondsLeft: 3600)
        var choked: Set<String> = []
        var exempt: Set<String> = []
        var emptyQueue: Set<String> = []
        var bytes: [String: Int64] = [:]
        var clock = 0.0
        var dropped: [(address: String, at: Double)] = []

        init(_ rates: [String: Double]) { self.rates = rates }

        mutating func run(_ seconds: Double, threshold: Double = 250) {
            let end = clock + seconds
            while clock < end {
                let peers = rates.keys.sorted().map {
                    SlowPeerPolicy.Peer(address: $0, downloaded: bytes[$0, default: 0], isChokingUs: choked.contains($0), hasRequests: !choked.contains($0) && !emptyQueue.contains($0), isExempt: exempt.contains($0))
                }
                for address in policy.update(peers, conditions: conditions, threshold: threshold * 1000, now: clock) {
                    dropped.append((address, clock))
                    rates[address] = nil
                }
                clock += SlowPeerPolicy.interval
                for (address, rate) in rates where !choked.contains(address) { bytes[address, default: 0] += Int64(rate * 1000 * SlowPeerPolicy.interval) }
            }
        }
        var names: Set<String> { Set(dropped.map(\.address)) }
    }

    private func mixed() -> Swarm {
        Swarm(Dictionary(uniqueKeysWithValues: (0..<10).map { ("fast\($0)", 1000.0) } + (0..<4).map { ("slow\($0)", 20.0) }))
    }

    @Test func dropsSlowPeersOnlyAfterAFairMeasurement() {
        var swarm = mixed()
        swarm.run(75)
        #expect(swarm.dropped.isEmpty)
        swarm.run(60)
        #expect(swarm.names == ["slow0", "slow1", "slow2", "slow3"])
    }

    @Test func leavesEveryoneAloneWithoutAReasonToDrop() {
        for change: (inout SlowPeerPolicy.Conditions) -> Void in [
            { $0.connections = 60 },       // free slots, so a slow peer costs nothing
            { $0.sparePeers = 5 },         // nobody to take over
            { $0.isRateLimited = true },   // our limit is what makes them slow
            { $0.secondsLeft = 20 },       // nearly done
        ] {
            var swarm = mixed()
            change(&swarm.conditions)
            swarm.run(600)
            #expect(swarm.dropped.isEmpty)
        }
    }

    @Test func aFullLineSharedEquallyDropsNobody() {
        var swarm = Swarm(Dictionary(uniqueKeysWithValues: (0..<100).map { ("p\($0)", 100.0 + Double($0 % 7) * 5) }))
        swarm.run(1200)
        #expect(swarm.dropped.isEmpty)
    }

    @Test func aStalledLineDropsNobody() {
        var swarm = Swarm(Dictionary(uniqueKeysWithValues: (0..<50).map { ("p\($0)", 0.0) }))
        swarm.run(600)
        #expect(swarm.dropped.isEmpty)
    }

    @Test func peersAboveTheThresholdStayHoweverFastTheOthersAre() {
        var swarm = Swarm(["huge": 20_000, "fine": 300, "slow": 200])
        swarm.run(300)
        #expect(swarm.names == ["slow"])
    }

    @Test func timeSpentChokedDoesNotCount() {
        var swarm = mixed()
        swarm.exempt = ["slow1"]
        // Takes turns, a minute open and a minute closed, and is fast when open.
        for _ in 0..<5 {
            swarm.choked = ["fast0"]
            swarm.run(60)
            swarm.choked = []
            swarm.run(60)
        }
        #expect(swarm.names == ["slow0", "slow2", "slow3"])
    }

    @Test func dropsPeersThatNeverSendAnything() {
        var swarm = mixed()
        swarm.choked = ["fast0", "fast1"]
        swarm.exempt = ["fast1"]
        swarm.run(170)
        #expect(!swarm.names.contains("fast0"))
        swarm.run(120)
        #expect(swarm.names == ["fast0", "slow0", "slow1", "slow2", "slow3"])
    }

    @Test func measuresFastPeersWhoseQueueLooksEmpty() {
        var swarm = mixed()
        swarm.emptyQueue = Set(swarm.rates.keys)
        swarm.run(100)
        #expect(swarm.policy.measuredPeers >= 10)
    }

    @Test func noticesPeersThatSlowDownLater() {
        var swarm = mixed()
        swarm.run(300)
        swarm.rates["fast3"] = 5
        swarm.run(120)
        #expect(swarm.names.contains("fast3"))
    }

    @Test func keepsMeasuringWhileConnectionsComeAndGo() {
        var swarm = mixed()
        for _ in 0..<12 {
            swarm.conditions.connections = 100
            swarm.run(10)
            swarm.conditions.connections = 80
            swarm.run(5)
        }
        #expect(swarm.names == ["slow0", "slow1", "slow2", "slow3"])
    }

    @Test func startsOverAfterASpeedLimit() {
        var swarm = mixed()
        swarm.run(75)
        swarm.conditions.isRateLimited = true
        swarm.run(10)
        swarm.conditions.isRateLimited = false
        swarm.run(75)
        #expect(swarm.dropped.isEmpty)
        swarm.run(60)
        #expect(swarm.names.count == 4)
    }

    @Test func aPeerThatIsBothSlowAndSilentIsDroppedOnce() {
        var swarm = mixed()
        swarm.conditions.sparePeers = 0 // measured, but nothing may be dropped yet
        swarm.run(120)
        swarm.choked = ["slow0", "slow1"]
        swarm.run(200)
        swarm.conditions.sparePeers = 200
        swarm.run(5)
        #expect(swarm.dropped.count == 4)
        #expect(swarm.names.count == 4)
    }

    @Test func dropsGradually() {
        var swarm = Swarm(Dictionary(uniqueKeysWithValues: (0..<50).map { ("fast\($0)", 1000.0) } + (0..<50).map { ("slow\($0)", 10.0) }))
        swarm.run(400)
        for (_, round) in Dictionary(grouping: swarm.dropped, by: \.at) { #expect(round.count <= 5) }
        let times = Set(swarm.dropped.map(\.at)).sorted()
        for (a, b) in zip(times, times.dropFirst()) { #expect(b - a >= SlowPeerPolicy.roundInterval) }
        #expect(swarm.names.count == 50)
    }

    @Test func onByDefault() {
        #expect(Preferences().replaceSlowPeers)
        #expect(Preferences().slowPeerThreshold == 250)
    }
}
