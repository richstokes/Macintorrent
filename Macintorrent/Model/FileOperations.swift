import Foundation
import UniformTypeIdentifiers

extension UTType {
    nonisolated static let torrent = UTType(importedAs: "org.bittorrent.torrent", conformingTo: .data)
}

nonisolated enum DataTrasher {
    /// Moves a torrent's data to the Trash. Returns a message if something was left behind.
    ///
    /// A torrent's folder can hold things that aren't part of it (say a torrent called
    /// "Movies" saved next to an existing Movies folder). A folder only goes as a whole when
    /// everything inside belongs to the torrent, empty folders included.
    @concurrent
    static func trash(
        files: [String], in savePath: String,
        using remove: @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    ) async -> String? {
        let fm = FileManager.default
        let root = URL(filePath: savePath, directoryHint: .isDirectory).standardizedFileURL
        var failures: [String] = []

        // Everything is relative to the save folder, without leading or trailing slashes.
        var owned: Set<String> = []
        var children: [String: Set<String>] = [:]
        for file in files {
            let parts = file.split(separator: "/").map(String.init)
            guard !parts.isEmpty, !parts.contains(".."), !parts.contains(".") else { continue }
            var parent = ""
            for part in parts {
                let path = parent.isEmpty ? part : parent + "/" + part
                children[parent, default: []].insert(path)
                parent = path
            }
            owned.insert(parent)
        }

        func diskPath(_ path: String) -> String { root.appending(path: path).path(percentEncoded: false) }

        func isAllOurs(_ folder: String) -> Bool {
            guard let walker = fm.enumerator(atPath: diskPath(folder)) else { return false }
            for case let relative as String in walker {
                let path = folder + "/" + relative
                let isFolder = walker.fileAttributes?[.type] as? FileAttributeType == .typeDirectory
                if isFolder ? children[path] != nil : owned.contains(path) || (relative as NSString).lastPathComponent == ".DS_Store" { continue }
                return false
            }
            return true
        }

        func visit(_ path: String) {
            guard let type = try? fm.attributesOfItem(atPath: diskPath(path))[.type] as? FileAttributeType else { return }
            let isWhole = type == .typeDirectory ? children[path] != nil && isAllOurs(path) : owned.contains(path)
            if isWhole {
                do { try remove(root.appending(path: path)) } catch { failures.append(error.localizedDescription) }
            } else {
                children[path, default: []].sorted().forEach(visit)
            }
        }

        children["", default: []].sorted().forEach(visit)
        return failures.first
    }

    /// Whether two paths name the same folder, however they are written.
    static func isSameFolder(_ a: String, _ b: String) -> Bool {
        (a as NSString).standardizingPath == (b as NSString).standardizingPath
    }
}

nonisolated enum WatchFolder {
    /// Leaves out files that haven't changed since the date given for them.
    @concurrent
    static func scan(_ path: String, skipping known: [URL: Date] = [:]) async -> [(url: URL, modified: Date, data: Data)] {
        let folder = URL(filePath: path, directoryHint: .isDirectory)
        let contents = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return contents.compactMap { url in
            guard url.pathExtension.lowercased() == "torrent" else { return nil }
            // Something may still be writing it.
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            guard modified.timeIntervalSinceNow < -2, known[url] != modified else { return nil }
            return (try? Data(contentsOf: url)).map { (url, modified, $0) }
        }
    }

    static func markHandled(_ url: URL, trash: Bool) -> Bool {
        do {
            if trash {
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            } else {
                var target = url.appendingPathExtension("added")
                if FileManager.default.fileExists(atPath: target.path(percentEncoded: false)) {
                    target = url.appendingPathExtension("\(Int(Date.now.timeIntervalSince1970)).added")
                }
                try FileManager.default.moveItem(at: url, to: target)
            }
            return true
        } catch {
            return false
        }
    }
}

nonisolated enum Blocklist {
    enum Failure: LocalizedError {
        case empty, server(Int)
        var errorDescription: String? {
            switch self {
            case .empty: "The list has no usable rules."
            case .server(let status): "The server answered with error \(status)."
            }
        }
    }

    /// The copy saved by the last successful download.
    @concurrent
    static func cached() async -> IPBlocklist? {
        guard let data = try? Data(contentsOf: AppEnvironment.blocklistCache) else { return nil }
        return try? parse(data)
    }

    /// Fetches and parses a list. One without rules throws, so a broken download never replaces a good list.
    @concurrent
    static func refresh(_ source: String) async throws -> (list: IPBlocklist, data: Data) {
        let data = try await load(source)
        return (try parse(data), data)
    }

    /// Keeps a list for the next launch.
    @concurrent
    static func save(_ data: Data) async {
        try? data.write(to: AppEnvironment.blocklistCache, options: .atomic)
    }

    static func parse(_ data: Data) throws -> IPBlocklist {
        let list = IPBlocklist(data: try gunzip(data))
        guard list.ruleCount > 0 else { throw Failure.empty }
        return list
    }

    /// Reads a list from a URL or file path as is, usually gzipped.
    private static func load(_ source: String) async throws -> Data {
        if let url = URL(string: source), ["http", "https"].contains(url.scheme?.lowercased()) {
            let (body, response) = try await URLSession.shared.data(from: url)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 { throw Failure.server(http.statusCode) }
            return body
        }
        return try Data(contentsOf: URL(filePath: (source as NSString).expandingTildeInPath))
    }

    static func gunzip(_ data: Data) throws -> Data {
        let bytes = [UInt8](data)
        guard bytes.count > 18, bytes[0] == 0x1f, bytes[1] == 0x8b, bytes[2] == 8 else { return data }
        // Foundation inflates raw deflate, so step over the gzip header and trailer.
        let flags = bytes[3]
        var offset = 10
        if flags & 4 != 0 { offset += 2 + Int(bytes[10]) + Int(bytes[11]) << 8 }
        for flag: UInt8 in [8, 16] where flags & flag != 0 {
            while offset < bytes.count, bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        if flags & 2 != 0 { offset += 2 }
        guard offset < bytes.count - 8 else { throw CocoaError(.fileReadCorruptFile) }
        return try (Data(bytes[offset..<(bytes.count - 8)]) as NSData).decompressed(using: .zlib) as Data
    }
}
