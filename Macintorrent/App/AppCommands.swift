import SwiftUI

struct AppCommands: Commands {
    let store: TorrentStore

    private var ids: Set<Torrent.ID> { store.selectedIDs }
    private var none: Bool { store.selectedIDs.isEmpty }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Open Torrent File…", systemImage: "doc.badge.plus") { OpenPanel.chooseTorrents(store) }
                .keyboardShortcut("o")
            Button("Open Magnet Link…", systemImage: "link.badge.plus") {
                MainWindow.show()
                store.showMagnetPrompt = true
            }
            .keyboardShortcut("u")
            Divider()
            Button("Create Torrent…", systemImage: "document.badge.gearshape") {
                MainWindow.show()
                store.showCreator = true
            }
            .keyboardShortcut("n")
        }
        SidebarCommands()
        CommandGroup(before: .toolbar) {
            Button(store.showInspector ? "Hide Inspector" : "Show Inspector", systemImage: "sidebar.trailing") { store.showInspector.toggle() }
                .keyboardShortcut("i", modifiers: [.command, .option])
        }
        CommandMenu("Torrent") {
            Button("Resume", systemImage: "play") { store.resume(ids) }
                .keyboardShortcut("r").disabled(none)
            Button("Pause", systemImage: "pause") { store.pause(ids) }
                .keyboardShortcut(".").disabled(none)
            Button("Start Now, Ignoring Queue", systemImage: "forward") { store.forceStart(ids) }.disabled(none)
            Divider()
            Button("Resume All", systemImage: "play.circle") { store.resumeAll() }
                .keyboardShortcut("r", modifiers: [.command, .option])
            Button("Pause All", systemImage: "pause.circle") { store.pauseAll() }
                .keyboardShortcut(".", modifiers: [.command, .option])
            Toggle("Alternate Speed Limits", systemImage: "tortoise", isOn: Binding(
                get: { store.settings.preferences.alternateEnabled },
                set: { store.settings.preferences.alternateEnabled = $0 }
            ))
            .keyboardShortcut("l", modifiers: [.command, .shift])
            Divider()
            Button("Show in Finder", systemImage: "finder") { store.reveal(ids) }
                .keyboardShortcut("r", modifiers: [.command, .shift]).disabled(none)
            Button("Copy Magnet Link", systemImage: "link") { store.copyMagnetLinks(ids) }
                .keyboardShortcut("c", modifiers: [.command, .shift]).disabled(none)
            Button("Move Data…", systemImage: "folder") { store.chooseMoveDestination(ids) }.disabled(none)
            Divider()
            Button("Ask Trackers for More Peers", systemImage: "antenna.radiowaves.left.and.right") { store.reannounce(ids) }.disabled(none)
            Button("Verify Local Data", systemImage: "checkmark.shield") { store.recheck(ids) }.disabled(none)
            Divider()
            Button("Remove…", systemImage: "trash", role: .destructive) { store.requestRemoval() }
                .keyboardShortcut(.delete).disabled(none)
        }
        CommandGroup(replacing: .help) {
            Link("Macintorrent on GitHub", destination: URL(string: "https://github.com/richstokes/Macintorrent")!)
            Button("Acknowledgements") {
                if let url = Bundle.main.url(forResource: "Acknowledgements", withExtension: "txt") { NSWorkspace.shared.open(url) }
            }
            Link("BitTorrent Protocol Specifications", destination: URL(string: "https://www.bittorrent.org/beps/bep_0000.html")!)
        }
    }
}

enum OpenPanel {
    static func chooseTorrents(_ store: TorrentStore) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.torrent]
        panel.allowsMultipleSelection = true
        panel.message = "Choose torrent files to open"
        if panel.runModal() == .OK { store.open(panel.urls) }
    }

    static func chooseFile(message: String) -> URL? {
        let panel = NSOpenPanel()
        panel.message = message
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func chooseFolder(prompt: String = "Choose") -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = prompt
        return panel.runModal() == .OK ? panel.url : nil
    }
}

struct MenuBarContent: View {
    @Environment(TorrentStore.self) private var store
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text("↓ \(Format.rate(store.network.downloadRate))   ↑ \(Format.rate(store.network.uploadRate))")
        Divider()
        Button("Show Macintorrent") {
            openWindow(id: MainWindow.id)
            NSApp.activate()
        }
        Button("Open Torrent File…") {
            NSApp.activate()
            OpenPanel.chooseTorrents(store)
        }
        Divider()
        Button("Resume All") { store.resumeAll() }
        Button("Pause All") { store.pauseAll() }
        Toggle("Alternate Speed Limits", isOn: Binding(
            get: { store.settings.preferences.alternateEnabled },
            set: { store.settings.preferences.alternateEnabled = $0 }
        ))
        Divider()
        SettingsLink()
        Button("Quit Macintorrent") { NSApp.terminate(nil) }
    }
}
