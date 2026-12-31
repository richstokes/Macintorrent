import Foundation
@_exported import Synchronization

nonisolated struct TorrentCreation: Sendable {
    var source: URL
    var format = TorrentFormat.hybrid
    var pieceSize = 0
    var trackerTiers: [[String]] = []
    var webSeeds: [String] = []
    var comment = ""
    var isPrivate = false

    /// Blank lines separate tiers, the convention every client uses.
    static func tiers(_ text: String) -> [[String]] {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .split(separator: "")
            .map(Array.init)
    }

    func run(cancel: CancelFlag = CancelFlag(), progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> Data {
        // Hashing blocks for as long as the disk takes, so keep it off the concurrency pool.
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let options = TorrentCreationOptions()
                options.sourcePath = source.path(percentEncoded: false)
                options.format = format
                options.pieceSize = pieceSize
                options.trackerTiers = trackerTiers
                options.webSeeds = webSeeds
                options.comment = comment
                options.isPrivate = isPrivate
                var reported = 0.0
                continuation.resume(with: Result {
                    try BTEngine.createTorrent(with: options) { value in
                        if value - reported >= 0.01 || value >= 1 {
                            reported = value
                            progress(value)
                        }
                        return !cancel.isCancelled
                    }
                })
            }
        }
    }
}
