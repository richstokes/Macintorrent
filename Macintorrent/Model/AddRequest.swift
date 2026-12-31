import Foundation
import Observation

/// A torrent the user is about to add, shown in the add sheet.
@Observable
final class AddRequest: Identifiable {
    enum Source {
        case file(Data, url: URL?)
        case magnet(String)
    }

    let id = UUID()
    let source: Source
    var metainfo: Metainfo
    var tree: [FileNode]
    /// Raw indexes of the files to download.
    var selected: Set<Int>
    var destination: URL
    var label = ""
    var startImmediately: Bool
    var sequential = false
    @ObservationIgnored var previewID: String?
    /// Added or cancelled. A second click can arrive before the sheet has gone.
    @ObservationIgnored var isSettled = false

    init(source: Source, metainfo: Metainfo, preferences: Preferences) {
        self.source = source
        self.metainfo = metainfo
        tree = FileNode.tree(metainfo.files)
        selected = Set(metainfo.files.map(\.index))
        destination = URL(filePath: preferences.downloadFolder, directoryHint: .isDirectory)
        startImmediately = preferences.startAutomatically
    }

    var hasMetadata: Bool { !metainfo.files.isEmpty }
    var name: String { metainfo.name.isEmpty ? (metainfo.infoHashV1 ?? metainfo.infoHashV2 ?? "Magnet link") : metainfo.name }
    var selectedSize: Int64 { metainfo.files.reduce(0) { selected.contains($1.index) ? $0 + $1.size : $0 } }

    /// Empty when everything is wanted, which leaves the engine's defaults alone.
    var filePriorities: [Int] {
        guard hasMetadata, selected.count < metainfo.files.count else { return [] }
        return (0..<metainfo.rawFileCount).map { selected.contains($0) ? 4 : 0 }
    }

    func metadataArrived(_ info: Metainfo?) {
        guard let info, !hasMetadata else { return }
        metainfo = info
        tree = FileNode.tree(info.files)
        selected = Set(info.files.map(\.index))
    }
}
