import Foundation
import UniformTypeIdentifiers

/// A torrent's files as a folder tree.
nonisolated struct FileNode: Identifiable, Sendable {
    let id: String
    let name: String
    let size: Int64
    /// nil for a file, which is what List(children:) expects.
    let children: [FileNode]?
    /// Raw indexes of every file at or below this node.
    let fileIndexes: [Int]

    var type: UTType {
        children != nil ? .folder : (UTType(filenameExtension: (name as NSString).pathExtension) ?? .data)
    }

    static func tree(_ files: [EngineFile]) -> [FileNode] {
        build(files.map { ($0, $0.path.split(separator: "/").map(String.init)) }, depth: 0, prefix: "")
    }

    private static func build(_ files: [(file: EngineFile, parts: [String])], depth: Int, prefix: String) -> [FileNode] {
        var leaves: [FileNode] = []
        var folders: [String: [(file: EngineFile, parts: [String])]] = [:]
        for entry in files {
            if entry.parts.count <= depth + 1 {
                leaves.append(FileNode(
                    id: "\(entry.file.index)", name: entry.parts.last ?? entry.file.path,
                    size: entry.file.size, children: nil, fileIndexes: [entry.file.index]
                ))
            } else {
                folders[entry.parts[depth], default: []].append(entry)
            }
        }
        let nodes = folders.map { name, contents in
            let path = prefix + name + "/"
            return FileNode(
                id: path, name: name, size: contents.reduce(0) { $0 + $1.file.size },
                children: build(contents, depth: depth + 1, prefix: path),
                fileIndexes: contents.map(\.file.index)
            )
        }
        return (nodes + leaves).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
