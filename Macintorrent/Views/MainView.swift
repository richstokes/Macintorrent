import SwiftUI
import UniformTypeIdentifiers

struct MainView: View {
    @Environment(TorrentStore.self) private var store
    @Environment(\.openWindow) private var openWindow
    @State private var dropTargeted = false

    private var selected: [Torrent] { store.selectedTorrents }

    var body: some View {
        @Bindable var store = store

        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 180, ideal: 210, max: 300)
        } detail: {
            TorrentTable()
                .navigationTitle(store.filter?.title ?? "All")
                .navigationSubtitle("↓ \(Format.rate(store.network.downloadRate))  ↑ \(Format.rate(store.network.uploadRate))")
                .searchable(text: $store.search, prompt: "Search torrents")
                .toolbar { toolbar }
        }
        .inspector(isPresented: $store.showInspector) {
            InspectorView()
                .inspectorColumnWidth(min: 300, ideal: 340, max: 520)
        }
        .frame(minWidth: 860, minHeight: 440)
        .dropDestination(for: URL.self) { urls, _ in
            store.open(urls)
            return !urls.isEmpty
        } isTargeted: { dropTargeted = $0 }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(.tint, lineWidth: 3)
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        .onPasteCommand(of: [.url, .plainText]) { _ in
            if let text = NSPasteboard.general.string(forType: .string) { store.open(text: text) }
        }
        .sheet(item: Binding(get: { store.pendingAdds.first }, set: { _ in })) { AddTorrentSheet(request: $0) }
        .sheet(isPresented: $store.showMagnetPrompt) { MagnetPrompt() }
        .sheet(isPresented: $store.showCreator) { CreateTorrentSheet() }
        .alert(store.alert?.title ?? "", isPresented: Binding(get: { store.alert != nil }, set: { if !$0 { store.alert = nil } })) {
            Button("OK") {}
        } message: {
            Text(store.alert?.message ?? "")
        }
        .confirmationDialog(removalTitle, isPresented: $store.showRemoveConfirmation) {
            Button("Remove from List") { store.remove(store.removalTargets, trashData: false) }
                .keyboardShortcut(.defaultAction)
            Button("Remove and Move Data to Trash", role: .destructive) { store.remove(store.removalTargets, trashData: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removing from the list leaves the downloaded files where they are. Files you chose to skip are never moved to the Trash.")
        }
        .onAppear { MainWindow.open = { openWindow(id: MainWindow.id) } }
    }

    private var removalTitle: String {
        let doomed = store.torrents.filter { store.removalTargets.contains($0.id) }
        return doomed.count == 1 ? "Remove “\(doomed[0].name)”?" : "Remove \(doomed.count) torrents?"
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem {
            Menu {
                Button("Open Torrent File…", systemImage: "doc.badge.plus") { OpenPanel.chooseTorrents(store) }
                Button("Open Magnet Link…", systemImage: "link.badge.plus") { store.showMagnetPrompt = true }
                Divider()
                Button("Create Torrent…", systemImage: "document.badge.gearshape") { store.showCreator = true }
            } label: {
                Label("Add", systemImage: "plus")
            }
            .menuIndicator(.hidden)
            .help("Add a torrent")
        }
        ToolbarSpacer(.fixed)
        ToolbarItemGroup {
            Button("Resume", systemImage: "play.fill") { store.resume(store.selectedIDs) }
                .disabled(!selected.contains { $0.isStopped || $0.phase == .error })
                .help("Resume the selected torrents")
            Button("Pause", systemImage: "pause.fill") { store.pause(store.selectedIDs) }
                .disabled(!selected.contains { !$0.isStopped })
                .help("Pause the selected torrents")
            Button("Remove", systemImage: "trash") { store.requestRemoval() }
                .disabled(selected.isEmpty)
                .help("Remove the selected torrents")
        }
        ToolbarSpacer(.fixed)
        ToolbarItem {
            Button("Inspector", systemImage: "sidebar.trailing") { store.showInspector.toggle() }
                .help("Show or hide the inspector")
        }
    }
}

struct SidebarView: View {
    @Environment(TorrentStore.self) private var store

    var body: some View {
        @Bindable var store = store
        List(selection: $store.filter) {
            Section("Library") {
                ForEach(SidebarFilter.library, id: \.self, content: row)
            }
            if !store.labels.isEmpty {
                Section("Labels") {
                    ForEach(store.labels.map(SidebarFilter.label), id: \.self, content: row)
                }
            }
        }
        .safeAreaInset(edge: .bottom) { NetworkStatusView() }
    }

    private func row(_ filter: SidebarFilter) -> some View {
        Label(filter.title, systemImage: filter.symbol)
            .badge(store.torrents.count(where: filter.matches))
            .tag(filter)
    }
}

struct NetworkStatusView: View {
    @Environment(TorrentStore.self) private var store

    private var portStatus: (text: String, symbol: String, tint: Color) {
        let n = store.network
        if let error = n.listenError { return ("Can’t listen: \(error)", "xmark.circle.fill", .red) }
        if n.hasIncoming { return ("Reachable on port \(n.listenPort)", "checkmark.circle.fill", .green) }
        if let port = n.mappedPort {
            let text = port == n.listenPort ? "Port \(port) forwarded" : "Port \(port) forwarded to \(n.listenPort)"
            return (text, "checkmark.circle.fill", .green)
        }
        return ("No incoming peers yet", "circle.dotted", .secondary)
    }

    var body: some View {
        let n = store.network
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(
                get: { store.alternateActive },
                set: { _ in store.toggleAlternate() }
            )) {
                Label("Alternate limits", systemImage: "tortoise.fill")
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .disabled(store.alternateActive && !store.settings.preferences.alternateEnabled)
            .help("Switch to the alternate speed limits set in Settings")

            Label {
                Text(portStatus.text).lineLimit(2)
            } icon: {
                Image(systemName: portStatus.symbol).foregroundStyle(portStatus.tint)
            }
            Label("\(n.peers) peers, \(n.dhtNodes) DHT nodes", systemImage: "point.3.connected.trianglepath.dotted")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .help("This session: \(Format.bytes(n.sessionDownloaded)) down, \(Format.bytes(n.sessionUploaded)) up")
    }
}
