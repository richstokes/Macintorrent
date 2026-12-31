import SwiftUI

struct TorrentTable: View {
    @Environment(TorrentStore.self) private var store
    let search: String

    @State private var sortOrder = [KeyPathComparator(\Torrent.queueOrder)]
    @AppStorage("columns") private var columns = TableColumnCustomization<Torrent>()
    @State private var labelTargets: Set<Torrent.ID> = []
    @State private var newLabel = ""
    @State private var askingForLabel = false

    private var rows: [Torrent] {
        let filter = store.filter ?? .all
        return store.torrents
            .filter { filter.matches($0) && (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search)) }
            .sorted(using: sortOrder)
    }

    var body: some View {
        @Bindable var store = store
        let rows = rows

        Table(rows, selection: $store.selection, sortOrder: $sortOrder, columnCustomization: $columns) {
            mainColumns
            rateColumns
            swarmColumns
        }
        .alternatingRowBackgrounds(rows.isEmpty ? .disabled : .enabled)
        .monospacedDigit()
        .contextMenu(forSelectionType: Torrent.ID.self) { ids in
            if !ids.isEmpty { menu(ids) }
        } primaryAction: { store.openContent($0) }
        .onDeleteCommand { store.requestRemoval() }
        .overlay {
            if store.torrents.isEmpty && store.isReady {
                ContentUnavailableView {
                    Label("No Torrents", systemImage: "arrow.down.circle.dotted")
                } description: {
                    Text("Drop a torrent file here, or paste a magnet link.")
                } actions: {
                    Button("Open Torrent File…") { OpenPanel.chooseTorrents(store) }
                    Button("Open Magnet Link…") { store.showMagnetPrompt = true }
                }
            } else if rows.isEmpty && !search.isEmpty {
                ContentUnavailableView.search(text: search)
            } else if rows.isEmpty && store.isReady {
                ContentUnavailableView("Nothing Here", systemImage: store.filter?.symbol ?? "tray", description: Text("No torrents match this filter."))
            }
        }
        .alert("New Label", isPresented: $askingForLabel) {
            TextField("Label", text: $newLabel)
            Button("Add") { store.setLabel(newLabel, for: labelTargets) }
            Button("Cancel", role: .cancel) {}
        }
    }

    // Split up because one builder with every column is too much for the type checker.
    @TableColumnBuilder<Torrent, KeyPathComparator<Torrent>>
    private var mainColumns: some TableColumnContent<Torrent, KeyPathComparator<Torrent>> {
        TableColumn("#", value: \.queueOrder) { t in
            Text(t.queueOrder == .max ? "" : "\(t.queueOrder + 1)").foregroundStyle(.secondary)
        }
        .width(28)
        .customizationID("queue")
        .defaultVisibility(.hidden)

        TableColumn("Name", value: \.name) { NameCell(torrent: $0) }
            .width(min: 160, ideal: 240)
            .customizationID("name")
            .disabledCustomizationBehavior(.visibility)

        TableColumn("Progress", value: \.progress) { ProgressCell(torrent: $0) }
        .width(min: 90, ideal: 120)
        .customizationID("progress")

        TableColumn("Size", value: \.size) { t in
            Text(t.size > 0 ? Format.bytes(t.size) : "").foregroundStyle(.secondary)
        }
        .width(min: 60, ideal: 76)
        .alignment(.trailing)
        .customizationID("size")
    }

    @TableColumnBuilder<Torrent, KeyPathComparator<Torrent>>
    private var rateColumns: some TableColumnContent<Torrent, KeyPathComparator<Torrent>> {
        TableColumn("Down", value: \.downloadRate) { Text(Format.rateOrBlank($0.downloadRate)) }
            .width(min: 66, ideal: 80)
            .alignment(.trailing)
            .customizationID("down")
        TableColumn("Up", value: \.uploadRate) { Text(Format.rateOrBlank($0.uploadRate)) }
            .width(min: 66, ideal: 80)
            .alignment(.trailing)
            .customizationID("up")
        TableColumn("Time Left", value: \.etaOrder) { t in
            Text(t.eta.map(Format.duration) ?? "")
        }
        .width(min: 56, ideal: 72)
        .alignment(.trailing)
        .customizationID("eta")
        TableColumn("Ratio", value: \.ratio) { Text(Format.ratio($0.ratio)) }
            .width(min: 40, ideal: 48)
            .alignment(.trailing)
            .customizationID("ratio")
    }

    @TableColumnBuilder<Torrent, KeyPathComparator<Torrent>>
    private var swarmColumns: some TableColumnContent<Torrent, KeyPathComparator<Torrent>> {
        TableColumn("Seeds", value: \.seeds) { t in swarm(t.seeds, t.status.swarmSeeds) }
            .width(min: 50, ideal: 64)
            .alignment(.trailing)
            .customizationID("seeds")
            .defaultVisibility(.hidden)
        TableColumn("Peers", value: \.peers) { t in swarm(t.peers, t.status.swarmPeers) }
            .width(min: 50, ideal: 64)
            .alignment(.trailing)
            .customizationID("peers")
            .defaultVisibility(.hidden)
        TableColumn("Label", value: \.label)
            .width(min: 50, ideal: 80)
            .customizationID("label")
            .defaultVisibility(.hidden)
        TableColumn("Added", value: \.added) { Text($0.added, format: .dateTime.day().month().hour().minute()) }
            .width(min: 80, ideal: 110)
            .customizationID("added")
            .defaultVisibility(.hidden)
    }

    private func swarm(_ connected: Int, _ total: Int) -> some View {
        Text(total > connected ? "\(connected) of \(total)" : "\(connected)").foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func menu(_ ids: Set<Torrent.ID>) -> some View {
        let chosen = store.torrents.filter { ids.contains($0.id) }
        if chosen.contains(where: { $0.isStopped || $0.phase == .error }) {
            Button("Resume", systemImage: "play") { store.resume(ids) }
        }
        if chosen.contains(where: { !$0.isStopped }) {
            Button("Pause", systemImage: "pause") { store.pause(ids) }
        }
        Button("Start Now, Ignoring Queue", systemImage: "forward") { store.forceStart(ids) }
        Divider()
        Button("Show in Finder", systemImage: "finder") { store.reveal(ids) }
        Button("Copy Magnet Link", systemImage: "link") { store.copyMagnetLinks(ids) }
        if chosen.count == 1 {
            Button("Export Torrent File…", systemImage: "square.and.arrow.up") { store.exportTorrentFile(chosen[0]) }
        }
        Button("Move Data…", systemImage: "folder") { store.chooseMoveDestination(ids) }
        Divider()
        Menu("Label", systemImage: "tag") {
            Button("None") { store.setLabel("", for: ids) }
            ForEach(store.labels, id: \.self) { label in
                Button(label) { store.setLabel(label, for: ids) }
            }
            Divider()
            Button("New Label…") {
                labelTargets = ids
                newLabel = ""
                askingForLabel = true
            }
        }
        Menu("Queue", systemImage: "list.number") {
            Button("Move to Top") { store.moveInQueue(ids, by: -2) }
            Button("Move Up") { store.moveInQueue(ids, by: -1) }
            Button("Move Down") { store.moveInQueue(ids, by: 1) }
            Button("Move to Bottom") { store.moveInQueue(ids, by: 2) }
        }
        Toggle("Download in Order", systemImage: "arrow.right.to.line", isOn: Binding(
            get: { chosen.allSatisfy(\.status.sequential) },
            set: { store.setSequential($0, ids) }
        ))
        Divider()
        Button("Ask Trackers for More Peers", systemImage: "antenna.radiowaves.left.and.right") { store.reannounce(ids) }
        Button("Verify Local Data", systemImage: "checkmark.shield") { store.recheck(ids) }
        Divider()
        Button("Remove…", systemImage: "trash", role: .destructive) {
            store.selection = ids
            store.requestRemoval()
        }
    }
}

struct ProgressCell: View {
    let torrent: Torrent

    var body: some View {
        HStack(spacing: 8) {
            ProgressView(value: min(max(torrent.progress, 0), 1)).tint(torrent.phase.tint)
            Text(Format.percent(torrent.progress)).frame(width: 46, alignment: .trailing)
        }
    }
}

struct NameCell: View {
    let torrent: Torrent

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: torrent.phase.symbol)
                .foregroundStyle(torrent.phase.tint)
                .frame(width: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(torrent.name).lineLimit(1).truncationMode(.middle)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(torrent.phase == .error ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 3)
        .help(torrent.name)
        .accessibilityElement(children: .combine)
    }

    private var detail: String {
        let s = torrent.status
        switch torrent.phase {
        case .error: return s.errorMessage ?? "Error"
        case .downloading, .seeding:
            let connected = s.connectedSeeds + s.connectedPeers
            if connected == 0 { return "\(torrent.phase.title), looking for peers" }
            return "\(torrent.phase.title), \(connected) \(connected == 1 ? "peer" : "peers")"
        default: return torrent.phase.title
        }
    }
}
