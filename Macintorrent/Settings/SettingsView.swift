import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") { GeneralPane() }
            Tab("Downloads", systemImage: "arrow.down.circle") { DownloadsPane() }
            Tab("Queue", systemImage: "list.number") { QueuePane() }
            Tab("Bandwidth", systemImage: "speedometer") { BandwidthPane() }
            Tab("Connections", systemImage: "network") { ConnectionsPane() }
            Tab("Privacy", systemImage: "lock.shield") { PrivacyPane() }
            Tab("Proxy", systemImage: "arrow.triangle.branch") { ProxyPane() }
            Tab("Advanced", systemImage: "gearshape.2") { AdvancedPane() }
        }
        .formStyle(.grouped)
        .frame(width: 620, height: 560)
    }
}

/// A number field with a stepper and unit, kept within range.
struct NumberRow: View {
    let title: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    var step = 1
    var unit = ""

    init(_ title: String, _ value: Binding<Int>, in range: ClosedRange<Int>, step: Int = 1, unit: String = "") {
        self.title = title
        _value = Binding { value.wrappedValue } set: { value.wrappedValue = min(max($0, range.lowerBound), range.upperBound) }
        self.range = range
        self.step = step
        self.unit = unit
    }

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 6) {
                TextField(title, value: $value, format: .number.grouping(.never))
                    .labelsHidden().multilineTextAlignment(.trailing).frame(width: 74)
                Stepper(title, value: $value, in: range, step: step).labelsHidden()
                if !unit.isEmpty { Text(unit).foregroundStyle(.secondary).frame(width: 52, alignment: .leading) }
            }
        }
    }
}

private struct GeneralPane: View {
    @Environment(SettingsStore.self) private var settings
    @State private var loginItem = LoginItem.isEnabled
    @State private var message: String?

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section("Adding and removing") {
                Toggle("Show options when adding a torrent", isOn: $settings.preferences.showAddSheet)
                Toggle("Ask before removing torrents", isOn: $settings.preferences.confirmRemoval)
                Toggle("Move torrent files to the Trash after adding them", isOn: $settings.preferences.trashTorrentFileAfterAdding)
            }
            Section("Notifications") {
                Toggle("When a download finishes", isOn: $settings.preferences.notifyOnCompletion)
                Toggle("When something goes wrong", isOn: $settings.preferences.notifyOnError)
            }
            Section("System") {
                Toggle("Show in the menu bar", isOn: $settings.preferences.showMenuBarExtra)
                Toggle("Show download speed on the Dock icon", isOn: $settings.preferences.showDockBadge)
                Toggle("Keep the Mac awake while downloading", isOn: $settings.preferences.preventSleep)
                Toggle("Open at login", isOn: Binding(get: { loginItem }, set: { on in
                    do { try LoginItem.set(on) } catch { message = error.localizedDescription }
                    loginItem = LoginItem.isEnabled
                }))
                LabeledContent("Default app for torrents and magnet links") { Button("Make Default", action: makeDefault) }
                if let message { Text(message).foregroundStyle(.secondary) }
            }
        }
    }

    private func makeDefault() {
        Task {
            do {
                let app = Bundle.main.bundleURL
                try await NSWorkspace.shared.setDefaultApplication(at: app, toOpen: .torrent)
                try await NSWorkspace.shared.setDefaultApplication(at: app, toOpenURLsWithScheme: "magnet")
                message = "Macintorrent now opens torrents and magnet links."
            } catch {
                message = error.localizedDescription
            }
        }
    }
}

private struct DownloadsPane: View {
    @Environment(SettingsStore.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section("Location") {
                FolderRow(title: "Save downloads to", path: $settings.preferences.downloadFolder)
                Toggle("Keep unfinished downloads somewhere else", isOn: $settings.preferences.useIncompleteFolder)
                if settings.preferences.useIncompleteFolder {
                    FolderRow(title: "Unfinished downloads", path: $settings.preferences.incompleteFolder)
                }
            }
            Section("Behavior") {
                Toggle("Start torrents when they’re added", isOn: $settings.preferences.startAutomatically)
                Toggle(isOn: $settings.preferences.preallocate) {
                    Text("Reserve disk space up front")
                    Text("Applies to torrents added from now on.")
                }
            }
            Section("Watched folder") {
                Toggle(isOn: $settings.preferences.useWatchFolder) {
                    Text("Add torrent files from a folder automatically")
                    Text("Files are renamed with “.added” once they’ve been picked up.")
                }
                if settings.preferences.useWatchFolder {
                    FolderRow(title: "Folder", path: $settings.preferences.watchFolder)
                }
            }
        }
    }
}

private struct QueuePane: View {
    @Environment(SettingsStore.self) private var settings

    /// Zero would quietly turn the limit off.
    private var ratio: Binding<Double> {
        Binding { settings.preferences.ratioLimit } set: { settings.preferences.ratioLimit = min(max($0, 0.1), 100) }
    }

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section("Queue") {
                NumberRow("Active downloads", $settings.preferences.maxActiveDownloads, in: 1...500)
                NumberRow("Active seeds", $settings.preferences.maxActiveSeeds, in: 1...500)
                NumberRow("Active torrents in total", $settings.preferences.maxActiveTorrents, in: 1...1000)
                Toggle("Don’t count stalled torrents", isOn: $settings.preferences.ignoreSlowTorrents)
            }
            Section("Stop seeding") {
                Toggle("At a share ratio", isOn: $settings.preferences.limitRatio)
                if settings.preferences.limitRatio {
                    LabeledContent("Ratio") {
                        HStack(spacing: 6) {
                            TextField("Ratio", value: ratio, format: .number.precision(.fractionLength(1...2)))
                                .labelsHidden().multilineTextAlignment(.trailing).frame(width: 74)
                            Stepper("Ratio", value: ratio, in: 0.1...100, step: 0.5).labelsHidden()
                        }
                    }
                }
                Toggle("After a set time", isOn: $settings.preferences.limitSeedTime)
                if settings.preferences.limitSeedTime {
                    NumberRow("Time", $settings.preferences.seedTimeLimitMinutes, in: 1...525_600, step: 30, unit: "minutes")
                }
                Picker("Then", selection: $settings.preferences.seedLimitAction) {
                    ForEach(SeedLimitAction.allCases) { Text($0.title).tag($0) }
                }
                .disabled(!settings.preferences.limitRatio && !settings.preferences.limitSeedTime)
            }
        }
    }
}

private struct BandwidthPane: View {
    @Environment(SettingsStore.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section("Speed limits") {
                Toggle("Limit download speed", isOn: $settings.preferences.limitDownload)
                if settings.preferences.limitDownload {
                    NumberRow("Download", $settings.preferences.downloadLimit, in: 1...2_000_000, step: 100, unit: "KB/s")
                }
                Toggle("Limit upload speed", isOn: $settings.preferences.limitUpload)
                if settings.preferences.limitUpload {
                    NumberRow("Upload", $settings.preferences.uploadLimit, in: 1...2_000_000, step: 100, unit: "KB/s")
                }
                Toggle("Include protocol overhead", isOn: $settings.preferences.countOverhead)
            }
            Section("Alternate limits") {
                Toggle("Use alternate limits now", isOn: $settings.preferences.alternateEnabled)
                NumberRow("Download", $settings.preferences.alternateDownloadLimit, in: 1...2_000_000, step: 50, unit: "KB/s")
                NumberRow("Upload", $settings.preferences.alternateUploadLimit, in: 1...2_000_000, step: 50, unit: "KB/s")
                Toggle("Turn on automatically", isOn: $settings.preferences.alternateScheduled)
                if settings.preferences.alternateScheduled {
                    DatePicker("From", selection: time($settings.preferences.alternateStartMinute), displayedComponents: .hourAndMinute)
                    DatePicker("To", selection: time($settings.preferences.alternateEndMinute), displayedComponents: .hourAndMinute)
                    LabeledContent("Days") {
                        HStack(spacing: 4) {
                            ForEach(orderedDays, id: \.self) { day in
                                Toggle(Calendar.current.veryShortStandaloneWeekdaySymbols[day - 1], isOn: Binding(
                                    get: { settings.preferences.alternateDays.contains(day) },
                                    set: { if $0 { settings.preferences.alternateDays.insert(day) } else { settings.preferences.alternateDays.remove(day) } }
                                ))
                                .toggleStyle(.button)
                                .accessibilityLabel(Calendar.current.standaloneWeekdaySymbols[day - 1])
                            }
                        }
                    }
                }
            }
        }
    }

    private var orderedDays: [Int] {
        let first = Calendar.current.firstWeekday
        return (0..<7).map { (first - 1 + $0) % 7 + 1 }
    }

    private func time(_ minutes: Binding<Int>) -> Binding<Date> {
        Binding {
            Calendar.current.date(bySettingHour: minutes.wrappedValue / 60, minute: minutes.wrappedValue % 60, second: 0, of: .now) ?? .now
        } set: {
            let parts = Calendar.current.dateComponents([.hour, .minute], from: $0)
            minutes.wrappedValue = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        }
    }
}

private struct ConnectionsPane: View {
    @Environment(SettingsStore.self) private var settings
    @State private var interfaces: [NetworkInterface] = []

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section("Peer limits") {
                NumberRow("Maximum connections", $settings.preferences.maxConnections, in: 2...10_000, step: 10)
                NumberRow("Maximum connections per torrent", $settings.preferences.maxConnectionsPerTorrent, in: 2...5_000, step: 10)
                NumberRow("Upload slots", $settings.preferences.maxUploadSlots, in: 1...1_000)
                NumberRow("Upload slots per torrent", $settings.preferences.maxUploadSlotsPerTorrent, in: 2...500)
                NumberRow("New connections per second", $settings.preferences.connectionsPerSecond, in: 1...500)
            }
            Section("Slow peers") {
                Toggle(isOn: $settings.preferences.replaceSlowPeers) {
                    Text("Replace slow peers")
                    Text("When a torrent runs out of connections and other peers are waiting, drops the ones that send too little and ignores them until it has finished or Macintorrent is next opened.")
                }
                if settings.preferences.replaceSlowPeers {
                    NumberRow("Slower than", $settings.preferences.slowPeerThreshold, in: 1...100_000, step: 50, unit: "KB/s")
                }
            }
            Section("Incoming connections") {
                Toggle("Use a random port each time Macintorrent opens", isOn: $settings.preferences.randomPort)
                NumberRow("Port", $settings.preferences.listenPort, in: 1024...65535).disabled(settings.preferences.randomPort)
                Toggle("Forward the port automatically (UPnP and NAT-PMP)", isOn: $settings.preferences.portMapping)
            }
            Section("Transport") {
                Toggle("TCP", isOn: $settings.preferences.enableTCP).disabled(!settings.preferences.enableUTP)
                Toggle(isOn: $settings.preferences.enableUTP) {
                    Text("µTP")
                    Text("Backs off when other apps need the connection.")
                }
                .disabled(!settings.preferences.enableTCP)
                Picker(selection: $settings.preferences.networkInterface) {
                    Text("Any").tag("")
                    ForEach(interfaces) { Text($0.title).tag($0.name) }
                    if !settings.preferences.networkInterface.isEmpty, !interfaces.contains(where: { $0.name == settings.preferences.networkInterface }) {
                        Text("\(settings.preferences.networkInterface) (not connected)").tag(settings.preferences.networkInterface)
                    }
                } label: {
                    Text("Network interface")
                    Text("Pick your VPN’s interface to stop transfers when it disconnects.")
                }
            }
        }
        .onAppear { interfaces = NetworkInterface.all() }
    }
}

private struct PrivacyPane: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(TorrentStore.self) private var store

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section("Encryption") {
                Toggle(isOn: Binding(
                    get: { settings.preferences.encryption == .require },
                    set: { settings.preferences.encryption = $0 ? .require : .prefer }
                )) {
                    Text("Only connect to encrypted peers")
                    Text("Refuses peers that don’t support encryption. Turn this off if a torrent can’t find enough peers. Web seeds aren’t affected.")
                }
                if settings.preferences.encryption != .require {
                    Picker("Other peers", selection: $settings.preferences.encryption) {
                        ForEach([EncryptionMode.prefer, .disable]) { Text($0.title).tag($0) }
                    }
                }
                Picker("Method", selection: $settings.preferences.encryptionLevel) {
                    ForEach([EncryptionLevel.both, .rc4, .handshake]) { Text($0.title).tag($0) }
                }
                .disabled(settings.preferences.encryption == .disable)
            }
            Section {
                Toggle("Distributed hash table (DHT)", isOn: $settings.preferences.enableDHT)
                Toggle("Peer exchange (PEX)", isOn: $settings.preferences.enablePEX)
                Toggle("Local peer discovery", isOn: $settings.preferences.enableLSD)
            } header: {
                Text("Finding peers")
            } footer: {
                Text("Private torrents never use these.").foregroundStyle(.secondary)
            }
            Section("Identity") {
                Toggle(isOn: $settings.preferences.anonymousMode) {
                    Text("Anonymous mode")
                    Text("Hides the client name and version from peers and trackers. It doesn’t hide your IP address.")
                }
                Toggle("Verify certificates of HTTPS trackers", isOn: $settings.preferences.validateHTTPSTrackers)
            }
            Section("Blocklist") {
                Toggle(isOn: $settings.preferences.useBlocklist) {
                    Text("Block peers on a blocklist")
                    Text("Updated in the background each time Macintorrent opens. Trackers and local peers are never blocked.")
                }
                if settings.preferences.useBlocklist {
                    BlocklistSourceField(source: $settings.preferences.blocklistSource)
                    LabeledContent {
                        Button("Update Now") { Task { await store.reloadBlocklist(force: true) } }
                    } label: {
                        Text(store.blocklistStatus ?? "Not loaded yet")
                    }
                }
            }
        }
    }
}

/// The address gets a row of its own, since most are too long to sit next to a label. Edits are
/// applied on Return or when the field loses focus, so a half-typed address is never fetched.
private struct BlocklistSourceField: View {
    @Binding var source: String
    @State private var draft = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("List address")
            TextField("List address", text: $draft, prompt: Text("Web address or file path"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.leading)
                .autocorrectionDisabled()
                .focused($isFocused)
                .onSubmit(commit)
                .help(draft)
            HStack {
                Text("P2P, DAT or CIDR format, gzipped or plain").font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                if source != Preferences.defaultBlocklist {
                    Button("Use Default") { source = Preferences.defaultBlocklist }
                }
                Button("Choose File…") {
                    if let url = OpenPanel.chooseFile(message: "Choose a blocklist") { source = url.path(percentEncoded: false) }
                }
            }
        }
        .onAppear { draft = source }
        .onDisappear(perform: commit)
        .onChange(of: source) { draft = source }
        .onChange(of: isFocused) { if !isFocused { commit() } }
    }

    private func commit() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        // Turning the list off is what the switch is for.
        if trimmed.isEmpty { draft = source } else if trimmed != source { source = trimmed }
    }
}

private struct ProxyPane: View {
    @Environment(SettingsStore.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        let off = settings.preferences.proxyKind == .none
        Form {
            Section("Server") {
                Picker("Type", selection: $settings.preferences.proxyKind) {
                    ForEach(ProxyKind.allCases) { Text($0.title).tag($0) }
                }
                Group {
                    TextField("Host", text: $settings.preferences.proxyHost, prompt: Text(verbatim: "proxy.example.com"))
                    NumberRow("Port", $settings.preferences.proxyPort, in: 1...65535)
                }
                .disabled(off)
            }
            Section("Sign in") {
                Toggle("Requires a password", isOn: $settings.preferences.proxyAuthenticates)
                if settings.preferences.proxyAuthenticates {
                    TextField("User name", text: $settings.preferences.proxyUsername)
                    SecureField("Password", text: $settings.proxyPassword)
                }
            }
            .disabled(off || settings.preferences.proxyKind == .socks4)
            Section {
                Toggle("Peer connections", isOn: $settings.preferences.proxyPeers)
                Toggle("Tracker connections", isOn: $settings.preferences.proxyTrackers)
                Toggle("Host name lookups", isOn: $settings.preferences.proxyHostnames)
            } header: {
                Text("Use the proxy for")
            } footer: {
                Text("µTP and DHT only work through SOCKS5 proxies that support UDP.").foregroundStyle(.secondary)
            }
            .disabled(off)
        }
    }
}

private struct AdvancedPane: View {
    @Environment(SettingsStore.self) private var settings
    @State private var confirmingReset = false

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section("Disk") {
                NumberRow("Disk threads", $settings.preferences.diskThreads, in: 1...64)
                NumberRow("Hashing threads", $settings.preferences.hashThreads, in: 1...32)
                NumberRow("Open files", $settings.preferences.openFiles, in: 10...5_000, step: 10)
                NumberRow("Write queue", $settings.preferences.diskQueueMB, in: 1...1_024, unit: "MB")
            }
            Section("Trackers") {
                Toggle("Announce to every tracker at once", isOn: $settings.preferences.announceToAllTrackers)
            }
            Section {
                LabeledContent("Engine", value: "libtorrent \(BTEngine.libraryVersion)")
                Button("Restore Defaults…") { confirmingReset = true }
            }
        }
        .confirmationDialog("Restore all settings to their defaults?", isPresented: $confirmingReset) {
            Button("Restore Defaults", role: .destructive) { settings.resetToDefaults() }
        } message: {
            Text("Your torrents aren’t affected.")
        }
    }
}
