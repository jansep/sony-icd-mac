import SwiftUI

/// View-local state (Command Line Tools lack the SwiftUI macro plugin that @State needs).
final class ViewState: ObservableObject {
    @Published var selection = Set<String>()
    @Published var scrub: Double?
}

/// Single-window utility: closing the window quits, so the app is never left running windowless.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct ICRecorderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        Window("IC Recorder", id: "main") {
            ContentView()
                .environmentObject(model)
                .environmentObject(model.player)
                .frame(minWidth: 860, minHeight: 500)
        }
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Recorder") {
                Button("Reload") { model.reload() }.keyboardShortcut("r")
                Button("Download All") { model.download(model.recordings) }
                    .keyboardShortcut("d", modifiers: [.command, .shift])
                    .disabled(model.phase != .ready)
                Divider()
                Button("Choose Download Folder…") { model.chooseDestination() }
                Button("Open Download Folder") { model.openDestination() }
            }
        }
    }
}

func formatDuration(_ s: Double) -> String {
    let t = Int(s.rounded(.down))
    return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
                     : String(format: "%d:%02d", t / 60, t % 60)
}

private let dateFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateStyle = .medium
    f.timeStyle = .short
    return f
}()

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var player: Player
    @StateObject private var ui = ViewState()

    private var visible: [Recording] {
        model.recordings.filter { $0.folder == model.selectedFolder }
    }

    private var selectedRecordings: [Recording] {
        model.recordings.filter { ui.selection.contains($0.id) }
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $model.selectedFolder) {
                Section(model.deviceName.isEmpty ? "Recorder" : model.deviceName) {
                    ForEach(model.folders) { f in
                        Label("Folder \(f.name)", systemImage: f.count > 0 ? "folder.fill" : "folder")
                            .badge(f.count)
                            .tag(f.number as Int?)
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 200)
            .overlay {
                if model.folders.isEmpty {
                    Text("No recorder").foregroundStyle(.secondary)
                }
            }
        } detail: {
            VStack(spacing: 0) {
                StatusBanner()
                Divider()
                Group {
                    if model.phase == .ready {
                        if visible.isEmpty {
                            ContentUnavailableView("No Recordings", systemImage: "waveform",
                                                   description: Text("This folder on the recorder is empty."))
                        } else {
                            recordingTable
                        }
                    } else {
                        ConnectPlaceholder()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                PlayerBar()
            }
            .toolbar { toolbar }
        }
        .onChange(of: model.selectedFolder) { _, _ in ui.selection = [] }
    }

    private var recordingTable: some View {
        Table(visible, selection: $ui.selection) {
            TableColumn("") { r in
                Button { player.current?.id == r.id ? player.toggle() : player.play(r) } label: {
                    Image(systemName: player.current?.id == r.id && player.isPlaying ? "pause.circle.fill" : "play.circle")
                        .font(.title3)
                }
                .buttonStyle(.borderless)
                .help("Preview")
            }
            .width(28)
            TableColumn("Title") { r in
                Text(r.title).fontWeight(player.current?.id == r.id ? .semibold : .regular)
            }
            .width(min: 140, ideal: 200)
            TableColumn("Recorded") { r in
                Text(r.date.map { dateFormatter.string(from: $0) } ?? "—")
            }
            .width(min: 140, ideal: 170)
            TableColumn("Length") { r in
                Text(r.duration.map(formatDuration) ?? "—").monospacedDigit()
            }
            .width(min: 60, ideal: 80)
            TableColumn("Size") { r in
                Text(ByteCountFormatter.string(fromByteCount: Int64(r.size), countStyle: .file)).monospacedDigit()
            }
            .width(min: 60, ideal: 80)
            TableColumn("On this Mac") { r in DownloadCell(recording: r) }
                .width(min: 170, ideal: 200)
        }
        .contextMenu(forSelectionType: String.self) { ids in
            let recs = model.recordings.filter { ids.contains($0.id) }
            Button("Preview") { if let r = recs.first { player.play(r) } }.disabled(recs.count != 1)
            Button("Download") { model.download(recs) }.disabled(recs.allSatisfy(model.isLocal))
            Button("Show in Finder") { if let r = recs.first { model.reveal(r) } }
                .disabled(!(recs.count == 1 && model.isLocal(recs[0])))
        } primaryAction: { ids in
            if let r = model.recordings.first(where: { ids.contains($0.id) }) { player.play(r) }
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if model.activeDownload != nil {
                Button { model.cancelDownloads() } label: { Label("Cancel Downloads", systemImage: "xmark.circle") }
                    .help("Cancel downloads")
            }
            Button { model.download(selectedRecordings) } label: {
                Label("Download Selected", systemImage: "arrow.down.circle")
            }
            .help("Download the selected recordings")
            .disabled(selectedRecordings.isEmpty || selectedRecordings.allSatisfy(model.isLocal))
            Button { model.download(model.recordings) } label: {
                Label("Download All", systemImage: "square.and.arrow.down.on.square")
            }
            .help("Download every recording not yet on this Mac")
            .disabled(model.phase != .ready || model.recordings.allSatisfy(model.isLocal))
            Menu {
                Button("Open Download Folder") { model.openDestination() }
                Button("Choose Download Folder…") { model.chooseDestination() }
            } label: {
                Label("Download Folder", systemImage: "folder")
            }
            .help(model.destination.path)
            Button { model.reload() } label: { Label("Reload", systemImage: "arrow.clockwise") }
                .help("Reload the list from the recorder")
                .disabled(model.phase != .ready)
        }
    }
}

struct DownloadCell: View {
    @EnvironmentObject var model: AppModel
    let recording: Recording

    var body: some View {
        if let p = model.progress[recording.id] {
            HStack(spacing: 6) {
                if model.activeDownload == recording.id {
                    ProgressView(value: p).frame(width: 110)
                    Text("\(Int(p * 100))%").monospacedDigit().foregroundStyle(.secondary)
                } else {
                    Text("Waiting…").foregroundStyle(.secondary)
                }
            }
        } else if model.isLocal(recording) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("Downloaded")
                Button { model.reveal(recording) } label: { Image(systemName: "magnifyingglass") }
                    .buttonStyle(.borderless)
                    .help("Show in Finder")
            }
        } else {
            Button { model.download([recording]) } label: {
                Label("Download", systemImage: "arrow.down.circle")
            }
            .buttonStyle(.borderless)
        }
    }
}

struct StatusBanner: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 8) {
            switch model.phase {
            case .ready:
                Circle().fill(.green).frame(width: 8, height: 8)
                Text("\(model.deviceName) connected")
                Text("· \(model.recordings.count) recording\(model.recordings.count == 1 ? "" : "s")")
                    .foregroundStyle(.secondary)
            case .searching:
                Circle().fill(.secondary).frame(width: 8, height: 8)
                Text("Waiting for recorder").foregroundStyle(.secondary)
            case .connecting, .loading:
                ProgressView().controlSize(.small)
                Text(model.phase == .loading ? "Reading recordings…" : "Connecting…")
            case .busy:
                ProgressView().controlSize(.small)
                Text("Background auto-sync is using the recorder, waiting…")
            case .failed(let msg):
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(msg).lineLimit(1)
            }
            Spacer()
            if let e = model.lastError {
                Label(e, systemImage: "exclamationmark.circle").foregroundStyle(.red).lineLimit(1)
                Button { model.lastError = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless)
            }
            Button { model.openDestination() } label: {
                Label(model.destination.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"),
                      systemImage: "folder")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help("Downloads go here. Click to open.")
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }
}

struct ConnectPlaceholder: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "mic.and.signal.meter")
                .font(.system(size: 52, weight: .light))
                .foregroundStyle(.secondary)
            switch model.phase {
            case .connecting, .loading, .busy:
                Text("Connecting to the recorder…").font(.title3)
                ProgressView()
            case .failed(let msg):
                Text("Couldn’t read the recorder").font(.title3)
                Text(msg).foregroundStyle(.secondary)
                Text("Retrying automatically. Unplugging and re-plugging the recorder usually helps.")
                    .font(.callout).foregroundStyle(.secondary)
            default:
                Text("Connect your Sony IC Recorder").font(.title3)
                Text("Plug it into a USB port. It shows PC LINK on its display and appears here automatically.")
                    .foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .padding(40)
    }
}

struct PlayerBar: View {
    @EnvironmentObject var player: Player
    @StateObject private var ui = ViewState()
    private var scrub: Double? { ui.scrub }

    var body: some View {
        HStack(spacing: 12) {
            Button { player.skip(-15) } label: { Image(systemName: "gobackward.15") }
                .disabled(player.current == nil)
            Button { player.toggle() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").frame(width: 18)
            }
            .keyboardShortcut(.space, modifiers: [])
            .disabled(player.current == nil)
            Button { player.skip(30) } label: { Image(systemName: "goforward.30") }
                .disabled(player.current == nil)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(player.current?.title ?? "Nothing playing").fontWeight(.medium).lineLimit(1)
                    if player.current != nil {
                        Text(player.isStreaming ? "Preview from recorder" : "From this Mac")
                            .font(.caption)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(.quaternary, in: Capsule())
                        if player.isBuffering { ProgressView().controlSize(.mini) }
                    }
                }
                HStack(spacing: 8) {
                    Text(formatDuration(scrub ?? player.time)).monospacedDigit().font(.caption)
                    Slider(value: Binding(get: { scrub ?? player.time }, set: { ui.scrub = $0 }),
                           in: 0...max(player.duration, 1)) { editing in
                        if !editing, let s = scrub { player.seek(to: s); ui.scrub = nil }
                    }
                    .controlSize(.small)
                    .disabled(player.current == nil)
                    Text(formatDuration(player.duration)).monospacedDigit().font(.caption)
                }
            }
        }
        .buttonStyle(.borderless)
        .font(.title3)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}
