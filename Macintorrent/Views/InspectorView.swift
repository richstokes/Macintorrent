import Charts
import SwiftUI

struct InspectorView: View {
    @Environment(TorrentStore.self) private var store
    @AppStorage("inspectorTab") private var tab = Tab.info

    enum Tab: String, CaseIterable, Identifiable {
        case info, files, peers, trackers, activity
        var id: Self { self }
        var title: String { rawValue.capitalized }
        var symbol: String {
            switch self {
            case .info: "info.circle"
            case .files: "doc.on.doc"
            case .peers: "person.2"
            case .trackers: "antenna.radiowaves.left.and.right"
            case .activity: "chart.xyaxis.line"
            }
        }
    }

    var body: some View {
        let selected = store.selectedTorrents
        if selected.count == 1 {
            let torrent = selected[0]
            VStack(spacing: 0) {
                Picker("Inspector", selection: $tab) {
                    ForEach(Tab.allCases) { tab in
                        Label(tab.title, systemImage: tab.symbol).labelStyle(.iconOnly).help(tab.title).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

                Group {
                    switch tab {
                    case .info: InfoTab(torrent: torrent)
                    case .files: FilesTab(torrent: torrent)
                    case .peers: PeersTab(torrent: torrent)
                    case .trackers: TrackersTab(torrent: torrent)
                    case .activity: ActivityTab(torrent: torrent)
                    }
                }
                .id(torrent.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            ContentUnavailableView(
                selected.isEmpty ? "No Selection" : "\(selected.count) Torrents Selected",
                systemImage: "sidebar.trailing",
                description: Text(selected.isEmpty ? "Select a torrent to see its details." : Format.bytes(selected.reduce(0) { $0 + $1.size }))
            )
        }
    }
}

/// Repeats `action` once a second for as long as the view is on screen.
private extension View {
    func refreshing(_ action: @escaping () async -> Void) -> some View {
        task {
            while !Task.isCancelled {
                await action()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}

// MARK: - Info

private struct InfoTab: View {
    @Environment(TorrentStore.self) private var store
    let torrent: Torrent
    @State private var info: Metainfo?
    @State private var label = ""
    @State private var downLimit = 0
    @State private var upLimit = 0

    var body: some View {
        let s = torrent.status
        Form {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(torrent.name).font(.headline).textSelection(.enabled)
                    ProgressView(value: min(max(torrent.progress, 0), 1)).tint(torrent.phase.tint)
                    Label("\(torrent.phase.title), \(Format.percent(torrent.progress))", systemImage: torrent.phase.symbol)
                        .foregroundStyle(.secondary)
                    if let error = s.errorMessage { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                }
            }
            Section("Transfer") {
                row("Have", "\(Format.bytes(s.wantedDone)) of \(Format.bytes(s.wantedSize))")
                row("Downloaded", Format.bytes(s.downloaded))
                row("Uploaded", "\(Format.bytes(s.uploaded)) (ratio \(Format.ratio(torrent.ratio)))")
                if s.wasted > 0 { row("Discarded", Format.bytes(s.wasted)) }
                if let eta = torrent.eta { row("Time left", Format.duration(eta)) }
                row("Seeds", swarm(s.connectedSeeds, s.swarmSeeds))
                row("Peers", swarm(s.connectedPeers, s.swarmPeers))
                if !torrent.isFinished { row("Copies available", Format.ratio(s.availability)) }
                if s.seedingDuration > 0 { row("Seeding for", Format.duration(s.seedingDuration)) }
            }
            Section("Options") {
                TextField("Label", text: $label, prompt: Text("None")).onSubmit { store.setLabel(label, for: [torrent.id]) }
                limitField("Download limit", $downLimit)
                limitField("Upload limit", $upLimit)
                Picker("Stop seeding", selection: Binding(
                    get: { torrent.meta.ratioLimit ?? -1 },
                    set: { value in store.updateMeta([torrent.id]) { $0.ratioLimit = value < 0 ? nil : value; $0.seedLimitHandled = false } }
                )) {
                    Text("Use global setting").tag(-1.0)
                    Text("Never").tag(0.0)
                    ForEach([1.0, 1.5, 2, 3, 5, 10], id: \.self) { Text("At ratio \(Format.ratio($0))").tag($0) }
                }
                Toggle("Download in order", isOn: Binding(get: { s.sequential }, set: { store.setSequential($0, [torrent.id]) }))
                if torrent.isFinished {
                    Toggle(isOn: Binding(get: { s.superSeeding }, set: { store.setSuperSeeding($0, [torrent.id]) })) {
                        Text("Super seeding")
                        Text("Sends each piece once. Best when you are the only seed.")
                    }
                }
            }
            Section("Torrent") {
                LabeledContent("Location") {
                    Button((s.savePath as NSString).abbreviatingWithTildeInPath) { store.reveal([torrent.id]) }
                        .buttonStyle(.link).lineLimit(2)
                }
                row("Added", s.addedDate.formatted(date: .abbreviated, time: .shortened))
                if let done = s.completedDate { row("Completed", done.formatted(date: .abbreviated, time: .shortened)) }
                row("Protocol", s.infoHashV1 != nil && s.infoHashV2 != nil ? "Hybrid (v1 and v2)" : s.infoHashV2 != nil ? "v2" : "v1")
                if let info {
                    row("Pieces", "\(info.pieceCount.formatted()) of \(Int64(info.pieceLength).formatted(.byteCount(style: .memory)))")
                    if info.isPrivate { row("Private", "Yes") }
                    if !info.creator.isEmpty { row("Created with", info.creator) }
                    if let date = info.creationDate { row("Created", date.formatted(date: .abbreviated, time: .omitted)) }
                    if !info.comment.isEmpty { row("Comment", info.comment) }
                }
                if let hash = s.infoHashV1 { hashRow("Info hash v1", hash) }
                if let hash = s.infoHashV2 { hashRow("Info hash v2", hash) }
            }
        }
        .formStyle(.grouped)
        .monospacedDigit()
        .task(id: s.hasMetadata) { info = await store.engine.metainfo(torrent.id) }
        .onAppear {
            label = torrent.label
            downLimit = s.downloadLimit / 1000
            upLimit = s.uploadLimit / 1000
        }
        .onChange(of: torrent.label) { label = torrent.label }
    }

    private func row(_ title: String, _ value: String) -> some View {
        LabeledContent(title) { Text(value).textSelection(.enabled).multilineTextAlignment(.trailing) }
    }

    private func hashRow(_ title: String, _ hash: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(hash).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    private func swarm(_ connected: Int, _ total: Int) -> String {
        total > connected ? "\(connected) connected of \(total)" : "\(connected) connected"
    }

    private func limitField(_ title: String, _ value: Binding<Int>) -> some View {
        LabeledContent(title) {
            HStack(spacing: 4) {
                TextField(title, value: value, format: .number.grouping(.never))
                    .labelsHidden().multilineTextAlignment(.trailing).frame(width: 70)
                    .onSubmit {
                        // The same ceiling as in Settings.
                        downLimit = min(max(0, downLimit), 2_000_000)
                        upLimit = min(max(0, upLimit), 2_000_000)
                        store.setLimits(down: downLimit * 1000, up: upLimit * 1000, for: torrent.id)
                    }
                Text("KB/s").foregroundStyle(.secondary)
            }
        }
        .help("0 means no limit. Press Return to apply.")
    }
}

// MARK: - Files

private struct FilesTab: View {
    @Environment(TorrentStore.self) private var store
    let torrent: Torrent
    @State private var tree: [FileNode] = []
    @State private var files: [Int: EngineFile] = [:]

    var body: some View {
        List(tree, children: \.children) { node in
            row(node)
        }
        .overlay {
            if tree.isEmpty { ContentUnavailableView("No Files Yet", systemImage: "doc", description: Text("The file list arrives with the torrent’s metadata.")) }
        }
        .refreshing {
            let latest = await store.engine.files(torrent.id)
            files = Dictionary(latest.map { ($0.index, $0) }) { a, _ in a }
            if tree.isEmpty { tree = FileNode.tree(latest) }
        }
    }

    private func row(_ node: FileNode) -> some View {
        let members = node.fileIndexes.compactMap { files[$0] }
        let done = members.reduce(0) { $0 + $1.done }
        let priorities = Set(members.map(\.priority))
        return HStack(spacing: 6) {
            FileToggle(indexes: node.fileIndexes, selected: Binding(
                get: { Set(members.filter { $0.priority > 0 }.map(\.index)) },
                set: { wanted in
                    let on = members.filter { $0.priority == 0 && wanted.contains($0.index) }.map(\.index)
                    let off = members.filter { $0.priority > 0 && !wanted.contains($0.index) }.map(\.index)
                    setPriority(4, on)
                    setPriority(0, off)
                }
            ))
            VStack(alignment: .leading, spacing: 2) {
                FileLabel(node: node)
                Text("\(Format.percent(node.size > 0 ? Double(done) / Double(node.size) : 1)) of \(Format.bytes(node.size))\(priorityNote(priorities))")
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .contextMenu {
            if node.children == nil, let file = members.first {
                Button("Open", systemImage: "arrow.up.forward.app") { store.openFile(file.path, of: torrent) }
                    .disabled(file.done < file.size)
                Divider()
            }
            Picker("Priority", selection: Binding(get: { priorities.count == 1 ? priorities.first! : -1 }, set: { setPriority($0, node.fileIndexes) })) {
                Text("High").tag(7)
                Text("Normal").tag(4)
                Text("Low").tag(1)
                Text("Don’t Download").tag(0)
            }
        }
    }

    private func priorityNote(_ priorities: Set<Int>) -> String {
        switch priorities {
        case [7]: ", high priority"
        case [1]: ", low priority"
        case [0]: ", skipped"
        default: ""
        }
    }

    private func setPriority(_ priority: Int, _ indexes: [Int]) {
        guard !indexes.isEmpty else { return }
        Task { await store.engine.setPriority(priority, files: indexes, torrent: torrent.id) }
    }
}

// MARK: - Peers

private struct PeersTab: View {
    @Environment(TorrentStore.self) private var store
    let torrent: Torrent
    @State private var peers: [PeerRow] = []
    @State private var ignored = 0
    @State private var adding = false
    @State private var address = ""

    struct PeerRow: Identifiable {
        let id: String
        let peer: EnginePeer
    }

    var body: some View {
        List(peers) { row in PeerView(peer: row.peer) }
            .overlay {
                if peers.isEmpty { ContentUnavailableView("No Peers", systemImage: "person.2.slash", description: Text(torrent.status.paused ? "The torrent isn’t running." : "Still looking for peers.")) }
            }
            .safeAreaInset(edge: .bottom) {
                HStack {
                    Text("\(peers.count) connected" + (ignored > 0 ? ", \(ignored) dropped as slow" : "")).foregroundStyle(.secondary)
                    Spacer()
                    Button("Add Peer…") { adding = true }
                }
                .controlSize(.small)
                .padding(10)
                .background(.bar)
            }
            .refreshing {
                ignored = await store.engine.ignoredPeerCount(torrent.id)
                var seen: [String: Int] = [:]
                peers = await store.engine.peers(torrent.id)
                    .sorted { ($0.downloadRate + $0.uploadRate, $0.address) > ($1.downloadRate + $1.uploadRate, $1.address) }
                    .map { peer in
                        // An address can appear twice, and rows need distinct ids.
                        let count = seen[peer.address, default: 0]
                        seen[peer.address] = count + 1
                        return PeerRow(id: "\(peer.address)#\(count)", peer: peer)
                    }
            }
            .alert("Add Peer", isPresented: $adding) {
                TextField("Address and port", text: $address, prompt: Text(verbatim: "192.0.2.1:6881"))
                Button("Add", action: add)
                Button("Cancel", role: .cancel) {}
            }
    }

    private func add() {
        let text = address.trimmingCharacters(in: .whitespaces)
        address = ""
        Task {
            guard let colon = text.lastIndex(of: ":"), let port = Int(text[text.index(after: colon)...]),
                  await store.engine.addPeer(text[..<colon].trimmingCharacters(in: ["[", "]"]), port: port, torrent.id)
            else {
                store.alert = UserAlert(title: "That isn’t a valid address", message: "Enter an IP address and a port, like 192.0.2.1:6881.")
                return
            }
        }
    }
}

private struct PeerView: View {
    let peer: EnginePeer

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Text(peer.address).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                if peer.encrypted {
                    Image(systemName: "lock.fill").foregroundStyle(.green).help(peer.rc4 ? "Encrypted (RC4)" : "Encrypted handshake")
                        .accessibilityLabel("Encrypted")
                }
                Spacer()
                Text(Format.percent(peer.progress)).foregroundStyle(.secondary)
            }
            HStack(spacing: 5) {
                Text(details).lineLimit(1)
                Spacer()
                if peer.downloadRate > 0 { Text("↓ \(Format.rate(peer.downloadRate))") }
                if peer.uploadRate > 0 { Text("↑ \(Format.rate(peer.uploadRate))") }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .monospacedDigit()
        .padding(.vertical, 2)
        .help("Found via \(peer.sources.isEmpty ? "unknown" : peer.sources). Received \(Format.bytes(peer.downloaded)), sent \(Format.bytes(peer.uploaded)).")
    }

    private var details: String {
        var parts = [peer.client.isEmpty ? "Unknown client" : peer.client]
        parts.append(peer.webSeed ? "Web seed" : peer.utp ? "µTP" : "TCP")
        if peer.holepunched { parts.append("Hole punched") }
        if peer.incoming { parts.append("Incoming") }
        return parts.joined(separator: ", ")
    }
}

// MARK: - Trackers

private struct TrackersTab: View {
    @Environment(TorrentStore.self) private var store
    let torrent: Torrent
    @State private var trackers: [EngineTracker] = []
    @State private var adding = false
    @State private var url = ""

    var body: some View {
        List(trackers, id: \.url) { tracker in
            VStack(alignment: .leading, spacing: 3) {
                Text(tracker.url).lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(tracker.url)
                HStack(spacing: 4) {
                    Image(systemName: symbol(tracker)).foregroundStyle(tint(tracker)).accessibilityHidden(true)
                    Text(status(tracker)).lineLimit(2)
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
            .contextMenu {
                Button("Copy", systemImage: "document.on.document") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(tracker.url, forType: .string)
                }
                Button("Remove", systemImage: "trash", role: .destructive) {
                    Task { await store.engine.removeTracker(tracker.url, torrent.id) }
                }
            }
        }
        .overlay {
            if trackers.isEmpty { ContentUnavailableView("No Trackers", systemImage: "antenna.radiowaves.left.and.right.slash", description: Text("Peers come from DHT, peer exchange and the local network.")) }
        }
        .safeAreaInset(edge: .bottom) {
            HStack {
                Button("Update Now") { store.reannounce([torrent.id]) }.disabled(torrent.status.paused)
                Spacer()
                Button("Add Tracker…") { adding = true }
            }
            .controlSize(.small)
            .padding(10)
            .background(.bar)
        }
        .refreshing { trackers = await store.engine.trackers(torrent.id) }
        .alert("Add Tracker", isPresented: $adding) {
            TextField("Announce URL", text: $url, prompt: Text(verbatim: "https://tracker.example/announce"))
            Button("Add") {
                let value = url.trimmingCharacters(in: .whitespaces)
                url = ""
                guard ["http", "https", "udp", "ws", "wss"].contains(URL(string: value)?.scheme?.lowercased()) else {
                    store.alert = UserAlert(title: "That isn’t a valid tracker", message: "Trackers start with http, https, udp, ws or wss.")
                    return
                }
                Task { await store.engine.addTracker(value, torrent.id) }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func symbol(_ t: EngineTracker) -> String {
        t.updating ? "arrow.trianglehead.2.clockwise" : t.failures > 0 ? "exclamationmark.triangle.fill" : t.verified ? "checkmark.circle.fill" : "circle.dotted"
    }

    private func tint(_ t: EngineTracker) -> Color {
        t.updating ? .blue : t.failures > 0 ? .orange : t.verified ? .green : .secondary
    }

    private func status(_ t: EngineTracker) -> String {
        if t.updating { return "Updating" }
        if t.failures > 0 { return t.message.isEmpty ? "Failed \(t.failures) times" : t.message }
        guard t.verified else { return "Not contacted yet" }
        var parts = ["Working"]
        if t.seeds >= 0 { parts.append("\(t.seeds) seeds") }
        if t.peers >= 0 { parts.append("\(t.peers) peers") }
        if let next = t.nextAnnounce { parts.append("next in \(Format.duration(next.timeIntervalSinceNow.rounded()))") }
        return parts.joined(separator: ", ")
    }
}

// MARK: - Activity

private struct ActivityTab: View {
    @Environment(TorrentStore.self) private var store
    let torrent: Torrent
    @State private var pieces = Data()

    var body: some View {
        Form {
            Section("Speed") { SpeedChart(samples: store.speedHistory(for: torrent.id)) }
            Section("Pieces") {
                if pieces.isEmpty {
                    Text("Available once the metadata arrives.").foregroundStyle(.secondary)
                } else {
                    PieceMap(pieces: pieces)
                    LabeledContent("Complete", value: "\(pieces.count(where: { $0 == 2 }).formatted()) of \(pieces.count.formatted())")
                }
            }
        }
        .formStyle(.grouped)
        .monospacedDigit()
        .refreshing { pieces = await store.engine.pieceMap(torrent.id) }
    }
}

extension Color {
    /// The first two slots of a palette checked for color-blind separation in both appearances.
    static let download = dynamic(light: 0x257DE0, dark: 0x338CED)
    static let upload = dynamic(light: 0xF47230, dark: 0xE76624)

    private static func dynamic(light: Int, dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
        })
    }
}

struct SpeedChart: View {
    let samples: [SpeedSample]
    @State private var hovered: Date?

    private var current: SpeedSample? {
        guard let hovered else { return samples.last }
        return samples.min { abs($0.date.timeIntervalSince(hovered)) < abs($1.date.timeIntervalSince(hovered)) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Doubles as the legend and the readout for the crosshair.
            HStack(spacing: 14) {
                legend("Download", current?.down ?? 0, .download)
                legend("Upload", current?.up ?? 0, .upload)
                Spacer()
                if hovered != nil, let current { Text(current.date, format: .dateTime.hour().minute().second()).foregroundStyle(.secondary) }
            }
            .font(.caption)

            Chart {
                ForEach(samples) { sample in
                    LineMark(x: .value("Time", sample.date), y: .value("Speed", sample.down), series: .value("Direction", "Download"))
                        .foregroundStyle(Color.download)
                    LineMark(x: .value("Time", sample.date), y: .value("Speed", sample.up), series: .value("Direction", "Upload"))
                        .foregroundStyle(Color.upload)
                }
                .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                if hovered != nil, let current {
                    RuleMark(x: .value("Time", current.date)).foregroundStyle(.secondary.opacity(0.5)).lineStyle(StrokeStyle(lineWidth: 1))
                }
            }
            .chartXSelection(value: $hovered)
            .chartYScale(domain: 0...max(10_000, Double(samples.map { max($0.down, $0.up) }.max() ?? 0) * 1.1))
            .chartYAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) { value in
                    AxisGridLine().foregroundStyle(.secondary.opacity(0.2))
                    AxisValueLabel { if let n = value.as(Int64.self) { Text(Format.rate(n)) } }
                }
            }
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 3)) { AxisValueLabel(format: .dateTime.hour(.defaultDigits(amPM: .omitted)).minute().second()) }
            }
            .frame(height: 170)
            .accessibilityLabel("Transfer speed over the last three minutes")
        }
    }

    private func legend(_ name: String, _ value: Int64, _ color: Color) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 1).fill(color).frame(width: 12, height: 3)
            Text(name).foregroundStyle(.secondary)
            Text(Format.rate(value))
        }
    }
}

struct PieceMap: View {
    let pieces: Data

    var body: some View {
        Canvas { context, size in
            let cell: CGFloat = 7, gap: CGFloat = 1
            let columns = max(1, Int(size.width / (cell + gap)))
            let rows = max(1, Int(size.height / (cell + gap)))
            // Large torrents have more pieces than cells, so each cell averages a run of them.
            let cells = min(pieces.count, columns * rows)
            let bytes = [UInt8](pieces)
            for i in 0..<cells {
                let run = bytes[(i * bytes.count / cells)..<max(i * bytes.count / cells + 1, (i + 1) * bytes.count / cells)]
                let have = Double(run.count(where: { $0 == 2 })) / Double(run.count)
                let rect = CGRect(x: CGFloat(i % columns) * (cell + gap), y: CGFloat(i / columns) * (cell + gap), width: cell, height: cell)
                let shape = Path(roundedRect: rect, cornerRadius: 1.5)
                context.fill(shape, with: .color(.secondary.opacity(0.18)))
                if have > 0 { context.fill(shape, with: .color(.download.opacity(0.25 + 0.75 * have))) }
                if have < 1, run.contains(1) { context.stroke(shape, with: .color(.download), lineWidth: 1) }
            }
        }
        .frame(height: 160)
        .accessibilityLabel("Piece map")
        .accessibilityValue("\(pieces.count(where: { $0 == 2 })) of \(pieces.count) pieces complete")
    }
}
