import AppKit
import Network
import Observation
import OSLog

nonisolated struct SpeedSample: Identifiable, Sendable {
    let date: Date
    let down: Int64
    let up: Int64
    var id: Date { date }
}

nonisolated struct NetworkState: Equatable, Sendable {
    var downloadRate: Int64 = 0
    var uploadRate: Int64 = 0
    var dhtNodes = 0
    var peers = 0
    var sessionDownloaded: Int64 = 0
    var sessionUploaded: Int64 = 0
    var listenPort = 0
    var hasIncoming = false
    var mappedPort: Int?
    var listenError: String?
    var externalAddress: String?
}

struct UserAlert: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

/// App state. Mirrors the engine once a second and turns user intent into engine calls.
@Observable
final class TorrentStore {
    static let historyLength = 180

    let engine = TorrentEngine()
    let settings: SettingsStore

    private(set) var torrents: [Torrent] = []
    private(set) var network = NetworkState()
    private(set) var history: [SpeedSample] = []
    private(set) var isReady = false
    private(set) var blocklistCount = 0
    private(set) var blocklistStatus: String?

    var selection: Set<Torrent.ID> = []
    var filter: SidebarFilter? = .all
    var search = ""
    var showInspector = true
    var pendingAdds: [AddRequest] = []
    var alert: UserAlert?
    var showMagnetPrompt = false
    var showCreator = false
    var showRemoveConfirmation = false
    /// What the confirmation is about, even if the selection changes behind it.
    private(set) var removalTargets: Set<Torrent.ID> = []

    @ObservationIgnored private var statuses: [Torrent.ID: EngineStatus] = [:]
    @ObservationIgnored private var library = Library()
    @ObservationIgnored private var libraryDirty = false
    @ObservationIgnored private var torrentHistory: [Torrent.ID: [SpeedSample]] = [:]
    @ObservationIgnored private var tickCount = 0
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var queuedURLs: [URL] = []
    @ObservationIgnored private var appliedAlternate = false
    @ObservationIgnored private var loadedBlocklist: String?
    @ObservationIgnored private var watchBusy = false
    /// Watched files that couldn't be added, and when to try them again.
    @ObservationIgnored private var watchRetries: [URL: Date] = [:]
    /// Watched files that aren't torrents, by when they were last changed.
    @ObservationIgnored private var watchInvalid: [URL: Date] = [:]
    /// Moves under way. True for one the user asked for, false for the one after completion.
    @ObservationIgnored private var moves: [Torrent.ID: Bool] = [:]
    /// Torrents whose failed writes the user knows about. The engine keeps retrying, and one alert is enough.
    @ObservationIgnored private var writeFailuresTold: Set<Torrent.ID> = []
    /// Of those, the ones resumed since, which makes another failure news.
    @ObservationIgnored private var writesRetried: Set<Torrent.ID> = []
    @ObservationIgnored private var removals: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var blocklistSave: Task<Void, Never>?
    @ObservationIgnored private var restoredCount = 0
    @ObservationIgnored private var networkTask: Task<Void, Never>?
    @ObservationIgnored private(set) var isLoaded = false
    /// A poll that was already in flight must not bring a removed torrent back.
    @ObservationIgnored private var removed: Set<Torrent.ID> = []
    /// Chosen once so that toggling other settings does not move a random port.
    @ObservationIgnored private let randomPort = Int.random(in: 49152...65000)
    @ObservationIgnored private let system = SystemIntegration()
    /// Tests replace this so that they stay out of the real Trash.
    @ObservationIgnored var trashItem: @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    @ObservationIgnored private let log = Logger(subsystem: "com.richstokes.macintorrent", category: "store")

    private struct Library: Codable {
        var torrents: [Torrent.ID: TorrentMeta] = [:]
    }

    init(settings: SettingsStore) {
        self.settings = settings
    }

    private var prefs: Preferences { settings.preferences }
    private var port: Int { prefs.randomPort ? randomPort : prefs.listenPort }
    var alternateActive: Bool { prefs.alternateActive() }

    // MARK: - Lifecycle

    func start() {
        guard pollTask == nil else { return }
        if let data = try? Data(contentsOf: AppEnvironment.libraryFile),
           !data.isEmpty {
            do {
                library = try JSONDecoder().decode(Library.self, from: data)
            } catch {
                // The next save would overwrite it, so keep a copy that can be repaired.
                log.error("Could not read the library: \(error.localizedDescription, privacy: .public)")
                try? data.write(to: AppEnvironment.libraryFile.appendingPathExtension("unreadable"), options: .atomic)
            }
        }
        settings.onChange = { [weak self] in self?.preferencesChanged() }
        appliedAlternate = alternateActive
        pollTask = Task { [weak self] in
            guard let self else { return }
            let blocklist = prefs.useBlocklist ? await Blocklist.cached() : nil
            blocklistCount = blocklist?.ruleCount ?? 0
            log.notice("Starting with \(self.blocklistCount) saved blocklist rules")
            restoredCount = await engine.start(
                directory: AppEnvironment.dataDirectory, preferences: prefs, alternate: appliedAlternate,
                port: port, proxyPassword: settings.proxyPassword, blocklist: blocklist
            )
            isReady = true
            networkTask = Task { [weak self] in await self?.followNetworkChanges() }
            // Fetches a fresh copy without holding anything up. The saved one is in force until then.
            Task { await self.reloadBlocklist() }
            let waiting = queuedURLs
            queuedURLs = []
            open(waiting)
            while !Task.isCancelled {
                await tick()
                if torrents.count >= restoredCount { isLoaded = true }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Returns once the saved torrents are in the list. Shortcuts can run while the app is still
    /// opening. Gives up after a while in case one never turns up.
    func waitUntilLoaded() async {
        for _ in 0..<200 where !isLoaded { try? await Task.sleep(for: .milliseconds(100)) }
    }

    func shutdown() async {
        pollTask?.cancel()
        networkTask?.cancel()
        saveLibrary()
        // Removed torrents would come back otherwise, with their data half cleared.
        for task in removals.values { await task.value }
        await engine.shutdown()
    }

    /// libtorrent notices network changes itself, but macOS can announce one before the routes are
    /// in place. Looking again a little later makes sure a VPN that just connected gets used.
    private func followNetworkChanges() async {
        var refresh: Task<Void, Never>?
        var isFirst = true
        for await path in NWPathMonitor() {
            log.info("Network changed: \(path.availableInterfaces.map(\.name).joined(separator: ", "), privacy: .public)")
            refresh?.cancel()
            // The first one only describes the network as it is.
            let mapPorts = !isFirst
            isFirst = false
            refresh = Task {
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled { await engine.refreshNetwork(mapPorts: mapPorts) }
            }
        }
        refresh?.cancel()
    }

    private func tick() async {
        guard let snapshot = await engine.poll() else { return }
        tickCount += 1
        for status in snapshot.changed where !removed.contains(status.torrentID) { statuses[status.torrentID] = status }
        snapshot.events.forEach(handle)
        publish(snapshot)
        snapshot.changed.forEach(checkWrites)
        enforceSeedLimits()

        if alternateActive != appliedAlternate { preferencesChanged() }
        if tickCount % 5 == 0 { await scanWatchFolder() }
        if tickCount % 60 == 0 { await engine.saveModified() }
        if libraryDirty { saveLibrary() }
    }

    private func publish(_ snapshot: EngineSnapshot? = nil) {
        let next = statuses.values
            .map { Torrent(status: $0, meta: library.torrents[$0.torrentID] ?? TorrentMeta()) }
            .sorted { ($0.queueOrder, $1.added, $0.id) < ($1.queueOrder, $0.added, $1.id) }
        if next != torrents { torrents = next }

        guard let snapshot else { return }
        var state = network
        state.downloadRate = next.reduce(0) { $0 + $1.downloadRate }
        state.uploadRate = next.reduce(0) { $0 + $1.uploadRate }
        state.dhtNodes = snapshot.dhtNodes
        state.peers = snapshot.peerCount
        state.sessionDownloaded = snapshot.sessionDownloaded
        state.sessionUploaded = snapshot.sessionUploaded
        state.listenPort = snapshot.listenPort
        state.mappedPort = snapshot.mappedPort > 0 ? snapshot.mappedPort : nil
        state.hasIncoming = snapshot.hasIncoming
        if snapshot.listenPort > 0 { state.listenError = nil }
        if state != network { network = state }

        let now = Date.now
        history.append(SpeedSample(date: now, down: state.downloadRate, up: state.uploadRate))
        if history.count > Self.historyLength { history.removeFirst(history.count - Self.historyLength) }
        for t in next {
            var samples = torrentHistory[t.id] ?? []
            samples.append(SpeedSample(date: now, down: t.downloadRate, up: t.uploadRate))
            if samples.count > Self.historyLength { samples.removeFirst(samples.count - Self.historyLength) }
            torrentHistory[t.id] = samples
        }

        system.update(
            network: state,
            downloading: next.contains { $0.phase == .downloading },
            busy: next.contains { !$0.status.paused },
            preferences: prefs
        )
    }

    /// Reading `history` as well makes views refresh every second.
    func speedHistory(for id: Torrent.ID) -> [SpeedSample] {
        _ = history.count
        return torrentHistory[id] ?? []
    }

    private func handle(_ event: EngineEvent) {
        let torrent = event.torrentID.flatMap { id in statuses[id].map { Torrent(status: $0, meta: meta(id)) } }
        switch event.kind {
        case .metadataReceived:
            if let id = event.torrentID, let request = pendingAdds.first(where: { $0.previewID == id }) {
                Task { request.metadataArrived(await engine.metainfo(id)) }
            }
        case .finished:
            guard let id = event.torrentID else { return }
            finished(id, name: torrent?.name)
        case .storageMoved:
            guard let id = event.torrentID else { return }
            moves[id] = nil
            forgetDestination(id)
        case .storageMoveFailed:
            guard let id = event.torrentID else { return }
            moveFailed(id, name: torrent?.name, reason: event.message)
        case .error:
            log.error("\(event.message, privacy: .public)")
            if prefs.notifyOnError { system.notify(title: torrent?.name ?? "Macintorrent", body: event.message) }
        case .listenFailed:
            // Only shown when nothing is listening at all, see publish. One address failing is common.
            log.error("Listening failed: \(event.message, privacy: .public)")
            network.listenError = event.message
        case .portMapFailed:
            log.info("Port mapping failed: \(event.message, privacy: .public)")
        case .externalAddress:
            network.externalAddress = event.message
        @unknown default:
            break
        }
    }

    private func finished(_ id: Torrent.ID, name: String?) {
        var meta = meta(id)
        // The engine also reports this after restarts and rechecks, which is when a move that
        // failed before gets another chance.
        if let final = meta.finalPath, moves[id] == nil { move(id, to: final, byUser: false) }
        guard !meta.completionHandled else { return }
        meta.completionHandled = true
        setMeta(meta, for: id)
        if prefs.notifyOnCompletion { system.notify(title: "Download complete", body: name ?? "") }
    }

    /// The destination is only forgotten once the data has arrived somewhere.
    private func move(_ id: Torrent.ID, to path: String, byUser: Bool) {
        moves[id] = byUser
        Task {
            guard await !engine.move(id, to: path) else { return }
            moves[id] = nil
            forgetDestination(id)
        }
    }

    private func forgetDestination(_ id: Torrent.ID) {
        guard library.torrents[id]?.finalPath != nil else { return }
        updateMeta([id]) { $0.finalPath = nil }
    }

    private func moveFailed(_ id: Torrent.ID, name: String?, reason: String) {
        let byUser = moves.removeValue(forKey: id) ?? false
        log.error("Moving failed: \(reason, privacy: .public)")
        let name = name ?? "the torrent"
        alert = UserAlert(
            title: "Couldn’t move “\(name)”",
            message: "\(reason). The data is still in its old place."
                + (byUser ? "" : " Macintorrent tries again the next time it opens, or you can choose another folder with Move Data.")
        )
        if prefs.notifyOnError { system.notify(title: name, body: "Could not move the data: \(reason)") }
        // It may have finished while the user's own move was in the way.
        if byUser, meta(id).completionHandled, let final = meta(id).finalPath { move(id, to: final, byUser: false) }
    }

    private func checkWrites(_ status: EngineStatus) {
        let id = status.torrentID
        guard status.writeFailed, statuses[id] != nil else {
            if writesRetried.remove(id) != nil { writeFailuresTold.remove(id) }
            return
        }
        guard writeFailuresTold.insert(id).inserted else { return }
        let torrent = Torrent(status: status, meta: meta(id))
        let reason = status.errorMessage ?? "Can’t save the download"
        log.error("\(reason, privacy: .public)")
        alert = UserAlert(
            title: "“\(torrent.name)” has stopped downloading",
            message: "\(reason). Once that’s fixed, choose Resume to carry on."
                + (status.autoManaged ? " Macintorrent also tries again every 10 minutes." : "")
        )
        if prefs.notifyOnError { system.notify(title: torrent.name, body: reason) }
    }

    private func enforceSeedLimits() {
        // There is more to download after all, so the limit counts again once that's done.
        let restarted = torrents.filter { $0.meta.seedLimitHandled && $0.phase == .downloading && $0.status.wantedDone < $0.status.wantedSize }
        if !restarted.isEmpty { updateMeta(Set(restarted.map(\.id))) { $0.seedLimitHandled = false } }

        for t in torrents where t.phase == .seeding && !t.meta.seedLimitHandled {
            let ratioLimit = t.meta.ratioLimit ?? (prefs.limitRatio ? prefs.ratioLimit : 0)
            let ratioReached = ratioLimit > 0 && t.ratio >= ratioLimit
            // A torrent's own setting replaces the global ones, the time limit included.
            let timeReached = prefs.limitSeedTime && t.meta.ratioLimit == nil
                && t.status.seedingDuration >= Double(prefs.seedTimeLimitMinutes) * 60
            guard ratioReached || timeReached else { continue }
            // Acting only once lets the user resume it by hand afterwards.
            updateMeta([t.id]) { $0.seedLimitHandled = true }
            switch prefs.seedLimitAction {
            case .pause: pause([t.id])
            case .remove: remove([t.id], trashData: false)
            }
        }
    }

    // MARK: - Preferences

    private func preferencesChanged() {
        appliedAlternate = alternateActive
        let (prefs, alternate, port, password) = (prefs, appliedAlternate, port, settings.proxyPassword)
        Task {
            await engine.apply(prefs, alternate: alternate, port: port, proxyPassword: password)
            await reloadBlocklist()
        }
    }

    func toggleAlternate() {
        settings.preferences.alternateEnabled.toggle()
    }

    func reloadBlocklist(force: Bool = false) async {
        let source = prefs.useBlocklist ? prefs.blocklistSource.trimmingCharacters(in: .whitespaces) : ""
        guard force || source != loadedBlocklist else { return }
        loadedBlocklist = source
        guard !source.isEmpty else {
            await engine.setBlocklist(nil)
            blocklistCount = 0
            blocklistStatus = nil
            return
        }
        blocklistStatus = "Updating…"
        do {
            let (list, data) = try await Blocklist.refresh(source)
            // The setting may have changed while this was downloading.
            guard loadedBlocklist == source else { return }
            // One after the other, so the newest list is the one that stays.
            blocklistSave = Task { [previous = blocklistSave] in
                await previous?.value
                await Blocklist.save(data)
            }
            await engine.setBlocklist(list)
            blocklistCount = list.ruleCount
            log.notice("Blocklist updated, \(list.ruleCount) rules")
            blocklistStatus = "\(list.ruleCount.formatted()) rules, updated \(Date.now.formatted(date: .omitted, time: .shortened))"
        } catch {
            if blocklistCount == 0, let saved = await Blocklist.cached() {
                guard loadedBlocklist == source else { return }
                await engine.setBlocklist(saved)
                blocklistCount = saved.ruleCount
            }
            guard loadedBlocklist == source else { return }
            log.error("Blocklist update failed: \(error.localizedDescription, privacy: .public)")
            blocklistStatus = "Couldn’t update: \(error.localizedDescription) "
                + (blocklistCount > 0 ? "Using the saved list (\(blocklistCount.formatted()) rules)." : "Nothing is being blocked.")
        }
    }

    // MARK: - Adding

    /// Entry point for Finder, URL clicks, drag and drop, the open panel and paste.
    func open(_ urls: [URL]) {
        guard isReady else {
            queuedURLs += urls
            return
        }
        for url in urls {
            switch url.scheme?.lowercased() {
            case "magnet": openMagnet(url.absoluteString)
            case "http", "https": Task { await openRemote(url) }
            default: if url.isFileURL { openFile(url) }
            }
        }
    }

    /// Returns false if the text is nothing we can open.
    @discardableResult
    func open(text: String) -> Bool {
        let urls = text.split(whereSeparator: \.isWhitespace).compactMap { Self.torrentURL(String($0)) }
        open(urls)
        return !urls.isEmpty
    }

    static func torrentURL(_ text: String) -> URL? {
        if text.lowercased().hasPrefix("magnet:?") { return URL(string: text) }
        // A bare info hash: 40 hex or 32 base32 characters for v1, 64 hex for v2.
        if text.wholeMatch(of: /[0-9a-fA-F]{40}|[A-Za-z2-7]{32}/) != nil { return URL(string: "magnet:?xt=urn:btih:\(text)") }
        if text.wholeMatch(of: /[0-9a-fA-F]{64}/) != nil { return URL(string: "magnet:?xt=urn:btmh:1220\(text)") }
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased()), url.host() != nil else { return nil }
        return url
    }

    private func openFile(_ url: URL) {
        do {
            openData(try Data(contentsOf: url), file: url)
        } catch {
            alert = UserAlert(title: "Couldn’t open “\(url.lastPathComponent)”", message: error.localizedDescription)
        }
    }

    private func openRemote(_ url: URL) async {
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 { throw URLError(.badServerResponse) }
            openData(data, file: nil, displayName: url.lastPathComponent)
        } catch {
            alert = UserAlert(title: "Couldn’t download the torrent", message: error.localizedDescription)
        }
    }

    private func openData(_ data: Data, file: URL?, displayName: String? = nil) {
        do {
            let info = try Metainfo(data: data)
            present(AddRequest(source: .file(data, url: file), metainfo: info, preferences: prefs))
        } catch {
            let name = file?.lastPathComponent ?? displayName ?? "the torrent"
            alert = UserAlert(title: "“\(name)” isn’t a valid torrent", message: error.localizedDescription)
        }
    }

    private func openMagnet(_ link: String) {
        do {
            let info = try Metainfo(magnet: link)
            let request = AddRequest(source: .magnet(link), metainfo: info, preferences: prefs)
            guard prefs.showAddSheet else { return present(request) }
            Task {
                do {
                    request.previewID = try await engine.beginPreview(magnet: link)
                    present(request)
                } catch {
                    alert = UserAlert(title: "Couldn’t add the magnet link", message: error.localizedDescription)
                }
            }
        } catch {
            alert = UserAlert(title: "That isn’t a valid magnet link", message: error.localizedDescription)
        }
    }

    private func present(_ request: AddRequest) {
        if prefs.showAddSheet {
            request.destination = URL(filePath: prefs.suggestedFolder, directoryHint: .isDirectory)
            pendingAdds.append(request)
            MainWindow.show()
        } else {
            Task { await commit(request) }
        }
    }

    func cancel(_ request: AddRequest) {
        guard !request.isSettled else { return }
        request.isSettled = true
        pendingAdds.removeAll { $0.id == request.id }
        if let id = request.previewID { Task { await engine.cancelPreview(id) } }
    }

    /// Starts the next add sheet in this one's folder, including sheets already waiting their turn.
    private func rememberFolder(of request: AddRequest) {
        let previous = URL(filePath: prefs.suggestedFolder, directoryHint: .isDirectory)
        settings.preferences.rememberFolder(request.destination.path(percentEncoded: false))
        for other in pendingAdds where other.destination == previous { other.destination = request.destination }
    }

    func commit(_ request: AddRequest) async {
        guard !request.isSettled else { return }
        request.isSettled = true
        do {
            selection = [try await add(request)]
        } catch {
            showAddFailure(request, error)
        }
    }

    private func showAddFailure(_ request: AddRequest, _ error: any Error) {
        alert = UserAlert(title: "Couldn’t add “\(request.name)”", message: error.localizedDescription)
    }

    @discardableResult
    private func add(_ request: AddRequest) async throws -> Torrent.ID {
        // Watched files and adds without the sheet always use the folder from Settings.
        if pendingAdds.contains(where: { $0.id == request.id }) { rememberFolder(of: request) }
        pendingAdds.removeAll { $0.id == request.id }
        let final = request.destination.path(percentEncoded: false)
        let useIncomplete = prefs.useIncompleteFolder && !prefs.incompleteFolder.isEmpty
            && !DataTrasher.isSameFolder(prefs.incompleteFolder, final)
        let path = useIncomplete ? prefs.incompleteFolder : final
        let options = AddOptions(
            savePath: path, filePriorities: request.filePriorities,
            paused: !request.startImmediately, sequential: request.sequential
        )
        do {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            let id = switch request.source {
            case .file(let data, _): try await engine.add(file: data, options: options)
            case .magnet(let link):
                if let preview = request.previewID {
                    try await engine.commitPreview(preview, options: options)
                } else {
                    try await engine.add(magnet: link, options: options)
                }
            }
            var meta = TorrentMeta()
            meta.label = request.label.trimmingCharacters(in: .whitespaces)
            meta.finalPath = useIncomplete ? final : nil
            setMeta(meta, for: id)
            system.requestNotificationPermission()
            if prefs.trashTorrentFileAfterAdding, case .file(_, let url?) = request.source {
                try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
            }
            return id
        } catch {
            if let preview = request.previewID { await engine.cancelPreview(preview) }
            throw error
        }
    }

    /// Starts seeding a torrent that was just created from local data.
    func seed(created data: Data, source: URL) async throws {
        let id = try await engine.add(file: data, options: AddOptions(
            savePath: source.deletingLastPathComponent().path(percentEncoded: false), skipHashCheck: true
        ))
        setMeta(TorrentMeta(completionHandled: true), for: id)
        selection = [id]
    }

    private func scanWatchFolder() async {
        guard prefs.useWatchFolder, !prefs.watchFolder.isEmpty, !watchBusy else { return }
        watchBusy = true
        defer { watchBusy = false }
        // A file that can't be marked as handled would be added over and over.
        guard FileManager.default.isWritableFile(atPath: prefs.watchFolder) else { return }
        for (url, modified, data) in await WatchFolder.scan(prefs.watchFolder, skipping: watchInvalid) {
            guard watchRetries[url].map({ $0 <= .now }) ?? true else { continue }
            guard let info = try? Metainfo(data: data) else {
                watchInvalid[url] = modified
                alert = UserAlert(title: "“\(url.lastPathComponent)” isn’t a valid torrent", message: "It was left in the watched folder. Replace it with a working copy or remove it.")
                continue
            }
            let request = AddRequest(source: .file(data, url: nil), metainfo: info, preferences: prefs)
            do {
                try await add(request)
            } catch {
                let isDuplicate = (error as NSError).domain == BTErrorDomain && (error as NSError).code == BTErrorDuplicate
                if watchRetries[url] == nil { showAddFailure(request, error) }
                // The download folder may be on a disk that comes back, so leave the file for later.
                if !isDuplicate {
                    watchRetries[url] = .now + 10
                    continue
                }
            }
            // If even this fails, don't come back to it before the next launch.
            watchRetries[url] = WatchFolder.markHandled(url, trash: prefs.trashTorrentFileAfterAdding) ? nil : .distantFuture
        }
    }

    // MARK: - Actions

    /// What the sidebar filter and the search field leave over.
    var visibleTorrents: [Torrent] {
        let filter = filter ?? .all
        return torrents.filter { filter.matches($0) && (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search)) }
    }

    /// Commands only ever apply to what the user can see. `selection` can hold more than that.
    var selectedTorrents: [Torrent] { visibleTorrents.filter { selection.contains($0.id) } }
    var selectedIDs: Set<Torrent.ID> { Set(selectedTorrents.map(\.id)) }

    func pause(_ ids: Set<Torrent.ID>) { run { await $0.pause(Array(ids)) } }
    func resume(_ ids: Set<Torrent.ID>) { writesRetried.formUnion(writeFailuresTold.intersection(ids)); run { await $0.resume(Array(ids)) } }
    func forceStart(_ ids: Set<Torrent.ID>) { writesRetried.formUnion(writeFailuresTold.intersection(ids)); run { await $0.forceStart(Array(ids)) } }
    func recheck(_ ids: Set<Torrent.ID>) { run { await $0.recheck(Array(ids)) } }
    func reannounce(_ ids: Set<Torrent.ID>) { run { await $0.reannounce(Array(ids)) } }
    func setSequential(_ on: Bool, _ ids: Set<Torrent.ID>) { run { await $0.setSequential(on, Array(ids)) } }
    func setSuperSeeding(_ on: Bool, _ ids: Set<Torrent.ID>) { run { await $0.setSuperSeeding(on, Array(ids)) } }
    func setLimits(down: Int, up: Int, for id: Torrent.ID) { run { await $0.setLimits(down: down, up: up, id) } }
    func pauseAll() { pause(Set(torrents.map(\.id))) }
    func resumeAll() { resume(Set(torrents.filter(\.canResume).map(\.id))) }

    func moveInQueue(_ ids: Set<Torrent.ID>, by direction: Int) {
        let ordered = torrents.filter { ids.contains($0.id) }.map(\.id)
        run { await $0.moveInQueue(ordered, by: direction) }
    }

    private func run(_ action: @escaping @Sendable (TorrentEngine) async -> Void) {
        Task { await action(engine) }
    }

    func requestRemoval(_ ids: Set<Torrent.ID>? = nil) {
        let targets = ids ?? selectedIDs
        guard !targets.isEmpty else { return }
        removalTargets = targets
        if prefs.confirmRemoval { showRemoveConfirmation = true } else { remove(targets, trashData: false) }
    }

    func remove(_ ids: Set<Torrent.ID>, trashData: Bool) {
        let doomed = torrents.filter { ids.contains($0.id) }
        selection.subtract(ids)
        removed.formUnion(ids)
        for t in doomed {
            statuses[t.id] = nil
            library.torrents[t.id] = nil
            torrentHistory[t.id] = nil
            moves[t.id] = nil
            writeFailuresTold.remove(t.id)
            writesRetried.remove(t.id)
        }
        libraryDirty = true
        publish()
        leaveMissingLabel()
        // Quitting waits for this, see shutdown.
        let key = UUID()
        removals[key] = Task {
            defer { removals[key] = nil }
            let owned = await engine.remove(doomed.map(\.id))
            guard trashData, !doomed.isEmpty else { return }
            // Let the engine close its files first.
            try? await Task.sleep(for: .milliseconds(500))
            for t in doomed {
                guard let files = owned[t.id], !files.isEmpty else { continue }
                if let failure = await DataTrasher.trash(files: files, in: t.status.savePath, using: trashItem) {
                    alert = UserAlert(title: "Couldn’t move everything to the Trash", message: failure)
                }
            }
        }
    }

    func moveData(_ ids: Set<Torrent.ID>, to folder: URL) {
        let path = folder.path(percentEncoded: false)
        for id in ids { move(id, to: path, byUser: true) }
    }

    func chooseMoveDestination(_ ids: Set<Torrent.ID>) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Move Here"
        panel.message = "Choose where to move the downloaded data"
        if panel.runModal() == .OK, let url = panel.url { moveData(ids, to: url) }
    }

    func copyMagnetLinks(_ ids: Set<Torrent.ID>) {
        Task {
            var links: [String] = []
            for id in ids { if let link = await engine.magnetLink(id) { links.append(link) } }
            guard !links.isEmpty else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(links.joined(separator: "\n"), forType: .string)
        }
    }

    func exportTorrentFile(_ torrent: Torrent) {
        Task {
            let data: Data
            do {
                data = try await engine.torrentFile(torrent.id)
            } catch {
                alert = UserAlert(title: "Couldn’t export the torrent file", message: error.localizedDescription)
                return
            }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = torrent.name + ".torrent"
            panel.allowedContentTypes = [.torrent]
            guard panel.runModal() == .OK, let url = panel.url else { return }
            do { try data.write(to: url, options: .atomic) } catch {
                alert = UserAlert(title: "Couldn’t save the torrent file", message: error.localizedDescription)
            }
        }
    }

    /// Selects the torrent's top-level file or folder in Finder.
    func reveal(_ ids: Set<Torrent.ID>) {
        Task {
            var urls: [URL] = []
            for t in torrents where ids.contains(t.id) {
                let root = URL(filePath: t.status.savePath, directoryHint: .isDirectory)
                let top = await engine.files(t.id).first?.path.split(separator: "/").first.map(String.init)
                let item = top.map { root.appending(path: $0) }
                urls.append(item.flatMap { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) ? $0 : nil } ?? root)
            }
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
    }

    /// Opens a finished single-file torrent, otherwise shows it in Finder.
    func openContent(_ ids: Set<Torrent.ID>) {
        guard ids.count == 1, let t = torrents.first(where: { ids.contains($0.id) }), t.progress >= 1 else { return reveal(ids) }
        Task {
            let files = await engine.files(t.id)
            guard files.count == 1 else { return reveal(ids) }
            openFile(files[0].path, of: t)
        }
    }

    func openFile(_ path: String, of torrent: Torrent) {
        let url = URL(filePath: torrent.status.savePath, directoryHint: .isDirectory).appending(path: path)
        // Downloads are untrusted, so never launch something executable from here.
        if let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType,
           type.conforms(to: .executable) || type.conforms(to: .application) || type.conforms(to: .script) || type.conforms(to: .diskImage) || type.conforms(to: .package) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else if !NSWorkspace.shared.open(url) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    // MARK: - Metadata

    var labels: [String] {
        Set(torrents.map(\.label)).subtracting([""]).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private func meta(_ id: Torrent.ID) -> TorrentMeta { library.torrents[id] ?? TorrentMeta() }

    private func setMeta(_ meta: TorrentMeta, for id: Torrent.ID) {
        library.torrents[id] = meta
        libraryDirty = true
    }

    func updateMeta(_ ids: Set<Torrent.ID>, _ change: (inout TorrentMeta) -> Void) {
        for id in ids {
            var value = meta(id)
            change(&value)
            setMeta(value, for: id)
        }
        publish()
    }

    func setLabel(_ label: String, for ids: Set<Torrent.ID>) {
        updateMeta(ids) { $0.label = label.trimmingCharacters(in: .whitespaces) }
        leaveMissingLabel()
    }

    /// The sidebar only lists labels in use, so don't stay on one that is gone.
    private func leaveMissingLabel() {
        if case .label(let name) = filter, !labels.contains(name) { filter = .all }
    }

    private func saveLibrary() {
        do {
            try JSONEncoder().encode(library).write(to: AppEnvironment.libraryFile, options: .atomic)
            libraryDirty = false
        } catch {
            log.error("Could not save the library: \(error.localizedDescription, privacy: .public)")
        }
    }
}
