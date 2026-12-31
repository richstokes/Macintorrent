import SwiftUI
import UniformTypeIdentifiers

struct MagnetPrompt: View {
    @Environment(TorrentStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @FocusState private var focused: Bool

    private var isValid: Bool {
        text.split(whereSeparator: \.isWhitespace).contains { TorrentStore.torrentURL(String($0)) != nil }
    }

    var body: some View {
        Form {
            Section {
                TextField("Link", text: $text, prompt: Text(verbatim: "magnet:?xt=…"), axis: .vertical)
                    .labelsHidden()
                    .lineLimit(3...8)
                    .font(.body.monospaced())
                    .focused($focused)
            } header: {
                Text("Open Magnet Link")
            } footer: {
                Text("Paste magnet links, info hashes or web addresses of torrent files, one per line.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Open") {
                    dismiss()
                    store.open(text: text)
                }
                .disabled(!isValid)
            }
        }
        .onAppear {
            focused = true
            if let clip = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
               clip.count < 10_000, clip.lowercased().hasPrefix("magnet:?") { text = clip }
        }
    }
}

struct AddTorrentSheet: View {
    @Environment(TorrentStore.self) private var store
    @Bindable var request: AddRequest

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    LabeledContent("Name") { Text(request.name).lineLimit(2).textSelection(.enabled) }
                    if request.hasMetadata {
                        LabeledContent("Size") {
                            Text(request.selected.count == request.metainfo.files.count
                                ? Format.bytes(request.metainfo.totalSize)
                                : "\(Format.bytes(request.selectedSize)) of \(Format.bytes(request.metainfo.totalSize))")
                        }
                    }
                    if !request.metainfo.comment.isEmpty {
                        LabeledContent("Comment") { Text(request.metainfo.comment).lineLimit(3).textSelection(.enabled) }
                    }
                    FolderRow(title: "Save to", path: Binding(
                        get: { request.destination.path(percentEncoded: false) },
                        set: { request.destination = URL(filePath: $0, directoryHint: .isDirectory) }
                    ))
                    TextField("Label", text: $request.label, prompt: Text("Optional"))
                    Toggle("Start immediately", isOn: $request.startImmediately)
                    Toggle("Download in order", isOn: $request.sequential)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)

            files
                .frame(minHeight: 180, maxHeight: .infinity)
                .clipShape(.rect(cornerRadius: 10))
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
        }
        .frame(width: 560, height: 620)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { store.cancel(request) } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Add") { Task { await store.commit(request) } }
                    .disabled(request.hasMetadata && request.selected.isEmpty)
            }
        }
        .interactiveDismissDisabled()
    }

    @ViewBuilder
    private var files: some View {
        if request.hasMetadata {
            VStack(spacing: 0) {
                HStack {
                    Text(request.metainfo.files.count == 1 ? "1 file" : "\(request.selected.count) of \(request.metainfo.files.count) files selected").foregroundStyle(.secondary)
                    Spacer()
                    Button("All") { request.selected = Set(request.metainfo.files.map(\.index)) }
                    Button("None") { request.selected = [] }
                }
                .controlSize(.small)
                .padding(.vertical, 6)
                List(request.tree, children: \.children) { node in
                    HStack {
                        FileToggle(indexes: node.fileIndexes, selected: $request.selected)
                        FileLabel(node: node)
                        Spacer()
                        Text(Format.bytes(node.size)).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
            }
        } else {
            ContentUnavailableView {
                ProgressView()
            } description: {
                Text("Getting the file list from peers. You can add it now and everything will be downloaded.")
            }
        }
    }
}

struct FileToggle: View {
    let indexes: [Int]
    @Binding var selected: Set<Int>

    /// `sources` is what makes a folder's checkbox show the mixed state.
    var body: some View {
        Toggle(sources: indexes.count == 1 ? [binding(indexes)] : split, isOn: \.self) { EmptyView() }
            .toggleStyle(.checkbox)
            .labelsHidden()
    }

    /// Two bindings are enough to tell on, off and mixed apart, however many files there are.
    private var split: [Binding<Bool>] {
        let on = indexes.filter(selected.contains)
        if on.isEmpty || on.count == indexes.count { return [binding(indexes)] }
        return [binding(on), binding(indexes.filter { !selected.contains($0) })]
    }

    private func binding(_ group: [Int]) -> Binding<Bool> {
        Binding { group.allSatisfy(selected.contains) } set: { on in
            if on { selected.formUnion(group) } else { selected.subtract(group) }
        }
    }
}

struct FileLabel: View {
    let node: FileNode
    var body: some View {
        Label {
            Text(node.name).lineLimit(1).truncationMode(.middle)
        } icon: {
            Image(nsImage: NSWorkspace.shared.icon(for: node.type)).resizable().frame(width: 16, height: 16)
        }
        .help(node.name)
    }
}

struct FolderRow: View {
    let title: String
    @Binding var path: String

    var body: some View {
        LabeledContent(title) {
            HStack {
                Text((path as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                Button("Choose…") {
                    if let url = OpenPanel.chooseFolder() { path = url.path(percentEncoded: false) }
                }
            }
        }
    }
}

/// Lets the hashing thread see that the user pressed Cancel.
nonisolated final class CancelFlag: Sendable {
    private let state = Mutex(false)
    func cancel() { state.withLock { $0 = true } }
    var isCancelled: Bool { state.withLock { $0 } }
}

struct CreateTorrentSheet: View {
    @Environment(TorrentStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var source: URL?
    @State private var format = TorrentFormat.hybrid
    @State private var pieceSize = 0
    @State private var trackers = ""
    @State private var webSeeds = ""
    @State private var comment = ""
    @State private var isPrivate = false
    @State private var startSeeding = true
    @State private var progress: Double?
    @State private var failure: String?
    @State private var cancelFlag = CancelFlag()

    var body: some View {
        Form {
            Section("Create Torrent") {
                LabeledContent("Source") {
                    HStack {
                        Text(source?.lastPathComponent ?? "None").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        Button("Choose…", action: chooseSource)
                    }
                }
                Picker("Format", selection: $format) {
                    Text("Hybrid (v1 and v2)").tag(TorrentFormat.hybrid)
                    Text("v2 only").tag(TorrentFormat.v2)
                    Text("v1 only").tag(TorrentFormat.v1)
                }
                Picker("Piece size", selection: $pieceSize) {
                    Text("Automatic").tag(0)
                    ForEach(14..<25, id: \.self) { power in
                        Text((Int64(1) << power).formatted(.byteCount(style: .memory))).tag(1 << power)
                    }
                }
            }
            Section {
                TextField("Trackers", text: $trackers, prompt: Text("One per line, blank line between tiers"), axis: .vertical).lineLimit(3...6)
                TextField("Web seeds", text: $webSeeds, prompt: Text("Optional"), axis: .vertical).lineLimit(1...4)
                TextField("Comment", text: $comment, prompt: Text("Optional"))
            }
            Section {
                Toggle(isOn: $isPrivate) {
                    Text("Private")
                    Text("Peers come only from the trackers above, never from DHT or peer exchange.")
                }
                Toggle("Start seeding when done", isOn: $startSeeding)
            }
            if let progress { Section { ProgressView("Hashing…", value: progress) } }
            if let failure { Section { Label(failure, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red) } }
        }
        .formStyle(.grouped)
        .disabled(progress != nil)
        .frame(width: 520, height: 600)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") {
                    cancelFlag.cancel()
                    dismiss()
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Create…", action: create).disabled(source == nil || progress != nil)
            }
        }
        .interactiveDismissDisabled(progress != nil)
    }

    private func chooseSource() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.message = "Choose a file or folder to share"
        if panel.runModal() == .OK { source = panel.url }
    }

    private func create() {
        guard let source else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.torrent]
        panel.nameFieldStringValue = source.lastPathComponent + ".torrent"
        guard panel.runModal() == .OK, let target = panel.url else { return }

        let request = TorrentCreation(
            source: source, format: format, pieceSize: pieceSize,
            trackerTiers: TorrentCreation.tiers(trackers),
            webSeeds: webSeeds.split(whereSeparator: \.isWhitespace).map(String.init),
            comment: comment, isPrivate: isPrivate
        )
        let flag = CancelFlag()
        cancelFlag = flag
        progress = 0
        failure = nil
        Task {
            do {
                let data = try await request.run(cancel: flag) { value in
                    Task { @MainActor in if progress != nil { progress = value } }
                }
                // Cancel may have come after the last piece was hashed.
                guard !flag.isCancelled else { return }
                try data.write(to: target, options: .atomic)
                if startSeeding { try await store.seed(created: data, source: source) }
                dismiss()
            } catch {
                if !flag.isCancelled { failure = error.localizedDescription }
            }
            progress = nil
        }
    }
}
