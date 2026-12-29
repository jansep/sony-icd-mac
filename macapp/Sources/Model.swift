import AVFoundation
import AppKit
import Foundation

final class AppModel: ObservableObject {
    enum Phase: Equatable {
        case searching, connecting, busy, loading, ready
        case failed(String)
    }

    @Published var phase: Phase = .searching
    @Published var deviceName = ""
    @Published var folders: [FolderInfo] = []
    @Published var recordings: [Recording] = []
    @Published var selectedFolder: Int? = 1
    @Published var progress: [String: Double] = [:]     // active + queued downloads
    @Published var activeDownload: String?
    @Published var localVersion = 0                     // bumped when files on disk change
    @Published var lastError: String?
    @Published var destination: URL {
        didSet {
            UserDefaults.standard.set(destination.path, forKey: "destination")
            localVersion += 1
        }
    }

    let player = Player()

    /// All USB traffic happens on this serial queue. Long jobs are split into
    /// short steps so a preview can be served while a download runs.
    let usb = DispatchQueue(label: "icd.usb", qos: .userInitiated)
    private var dev: ICDDevice?           // usb queue only
    private var lockFD: Int32 = -1        // usb queue only
    private var tickPending = false       // main only
    private var queue: [Recording] = []   // main only
    private let cancelLock = NSLock()
    private var cancelled = Set<String>()
    private var previewWaiting = 0        // guarded by cancelLock; preview reads jump the download

    init() {
        if let p = UserDefaults.standard.string(forKey: "destination") {
            destination = URL(fileURLWithPath: p, isDirectory: true)
        } else {
            destination = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Music/IC Recorder", isDirectory: true)
        }
        player.model = self
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.tick() }
        tick()
    }

    private func onMain(_ f: @escaping () -> Void) { DispatchQueue.main.async(execute: f) }

    // MARK: connection

    func tick() {
        guard !tickPending else { return }
        tickPending = true
        usb.async {
            let present = USB.recorderPresent()
            if self.dev != nil && !present {
                self.disconnect()
            } else if self.dev == nil && present {
                self.connect()
            } else if self.dev == nil {
                self.onMain { if self.phase != .searching { self.phase = .searching } }
            }
            self.onMain { self.tickPending = false }
        }
    }

    func reload() {
        usb.async {
            guard self.dev != nil else { return }
            self.disconnect(keepPhase: true)
            self.connect()
        }
    }

    private func connect() {   // usb queue
        guard acquireLock() else {
            onMain { self.phase = .busy }
            return
        }
        onMain { if self.phase != .loading { self.phase = .connecting } }
        do {
            usleep(300_000)
            let d = try ICDDevice()
            dev = d
            let name = try d.identify()
            onMain { self.deviceName = name; self.phase = .loading }
            let fs = try d.folders()
            var recs: [Recording] = []
            for f in fs { recs += try d.recordings(in: f) }
            onMain {
                self.folders = fs
                self.recordings = recs
                if self.selectedFolder == nil || !fs.contains(where: { $0.number == self.selectedFolder }) {
                    self.selectedFolder = fs.first(where: { $0.count > 0 })?.number ?? fs.first?.number
                }
                self.phase = .ready
                self.localVersion += 1
            }
        } catch {
            disconnect(keepPhase: true)
            onMain { self.phase = .failed(error.localizedDescription) }
        }
    }

    private func disconnect(keepPhase: Bool = false) {   // usb queue
        dev?.close()
        dev = nil
        releaseLock()
        onMain {
            if !keepPhase {
                self.phase = .searching
                self.folders = []
                self.recordings = []
            }
            if self.player.isStreaming { self.player.stop() }
            for r in self.queue { self.progress[r.id] = nil }
            self.queue = []
        }
    }

    /// Shared with the `sonyicd` background agent so only one program talks to the recorder.
    private func acquireLock() -> Bool {
        if lockFD >= 0 { return true }
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches")
        let fd = open(dir.appendingPathComponent("sonyicd.lock").path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return true }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            Darwin.close(fd)
            return false
        }
        lockFD = fd
        return true
    }

    private func releaseLock() {
        if lockFD >= 0 {
            flock(lockFD, LOCK_UN)
            Darwin.close(lockFD)
            lockFD = -1
        }
    }

    // MARK: files on this Mac

    func localURL(_ r: Recording) -> URL {
        destination.appendingPathComponent(r.folderName, isDirectory: true).appendingPathComponent(r.filename)
    }

    func isLocal(_ r: Recording) -> Bool {
        _ = localVersion
        let attrs = try? FileManager.default.attributesOfItem(atPath: localURL(r).path)
        return (attrs?[.size] as? NSNumber)?.uint64Value == r.size
    }

    func reveal(_ r: Recording) {
        NSWorkspace.shared.activateFileViewerSelecting([localURL(r)])
    }

    func openDestination() {
        try? FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        NSWorkspace.shared.open(destination)
    }

    func chooseDestination() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.prompt = "Use Folder"
        p.directoryURL = destination
        if p.runModal() == .OK, let u = p.url { destination = u }
    }

    // MARK: downloads

    func download(_ recs: [Recording]) {
        for r in recs where !isLocal(r) && progress[r.id] == nil {
            progress[r.id] = 0
            queue.append(r)
        }
        startNext()
    }

    func cancelDownloads() {
        cancelLock.lock()
        if let a = activeDownload { cancelled.insert(a) }
        cancelLock.unlock()
        for r in queue { progress[r.id] = nil }
        queue = []
    }

    private func isCancelled(_ id: String) -> Bool {
        cancelLock.lock(); defer { cancelLock.unlock() }
        return cancelled.contains(id)
    }

    private func previewIsWaiting() -> Bool {
        cancelLock.lock(); defer { cancelLock.unlock() }
        return previewWaiting > 0
    }

    private func previewQueued(_ delta: Int) {
        cancelLock.lock(); previewWaiting += delta; cancelLock.unlock()
    }

    private func startNext() {   // main
        guard activeDownload == nil, !queue.isEmpty else { return }
        let r = queue.removeFirst()
        activeDownload = r.id
        let final = localURL(r)
        let part = final.appendingPathExtension("part")
        let dest = destination
        usb.async {
            do {
                try FileManager.default.createDirectory(at: final.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: part.path, contents: nil)
                let fh = try FileHandle(forWritingTo: part)
                self.downloadStep(r, fh: fh, offset: 0, part: part, final: final, dest: dest)
            } catch {
                self.finishDownload(r, error: error, part: part)
            }
        }
    }

    private func downloadStep(_ r: Recording, fh: FileHandle, offset: UInt64, part: URL, final: URL, dest: URL) {
        usb.async {
            do {
                if self.isCancelled(r.id) { throw ICDError(message: "Cancelled") }
                guard let d = self.dev else { throw ICDError(message: "Recorder disconnected") }
                if self.previewIsWaiting() {   // let the preview read go first
                    self.usb.asyncAfter(deadline: .now() + 0.02) {
                        self.downloadStep(r, fh: fh, offset: offset, part: part, final: final, dest: dest)
                    }
                    return
                }
                let chunk = self.player.isStreamingNow ? 512 << 10 : 4 << 20
                let data = try d.read(r, offset: offset, length: chunk)
                try fh.write(contentsOf: data)
                let next = offset + UInt64(data.count)
                self.onMain { self.progress[r.id] = Double(next) / Double(max(r.size, 1)) }
                if next < r.size && !data.isEmpty {
                    self.downloadStep(r, fh: fh, offset: next, part: part, final: final, dest: dest)
                    return
                }
                try fh.close()
                if let date = r.date {
                    try? FileManager.default.setAttributes([.modificationDate: date, .creationDate: date],
                                                           ofItemAtPath: part.path)
                }
                try? FileManager.default.removeItem(at: final)
                try FileManager.default.moveItem(at: part, to: final)
                self.finishDownload(r, error: nil, part: part)
            } catch {
                try? fh.close()
                self.finishDownload(r, error: error, part: part)
            }
        }
    }

    private func finishDownload(_ r: Recording, error: Error?, part: URL) {
        if error != nil { try? FileManager.default.removeItem(at: part) }
        cancelLock.lock(); cancelled.remove(r.id); cancelLock.unlock()
        onMain {
            self.progress[r.id] = nil
            self.activeDownload = nil
            self.localVersion += 1
            if let e = error as? ICDError, e.message == "Cancelled" {
            } else if let error {
                self.lastError = "\(r.title): \(error.localizedDescription)"
            }
            self.startNext()
        }
    }

    // MARK: preview streaming (called by the player's resource loader)

    func serve(_ r: Recording, request: AVAssetResourceLoadingRequest, aheadLimit: @escaping () -> UInt64) {
        guard let dr = request.dataRequest else { request.finishLoading(); return }
        let start = UInt64(max(dr.requestedOffset, 0))
        let end = dr.requestsAllDataToEndOfResource
            ? r.size : min(r.size, start + UInt64(max(dr.requestedLength, 0)))
        func step(_ offset: UInt64) {
            previewQueued(1)
            usb.async {
                self.previewQueued(-1)
                if request.isCancelled || request.isFinished { return }
                guard let d = self.dev else {
                    request.finishLoading(with: ICDError(message: "Recorder disconnected"))
                    return
                }
                if offset >= end { request.finishLoading(); return }
                // Don't read far ahead of the playhead: the 44 h recording is ~1 GB.
                if offset > aheadLimit() {
                    self.usb.asyncAfter(deadline: .now() + 0.5) { step(offset) }
                    return
                }
                do {
                    let data = try d.read(r, offset: offset, length: Int(min(256 << 10, end - offset)))
                    if data.isEmpty { request.finishLoading(); return }
                    dr.respond(with: data)
                    step(offset + UInt64(data.count))
                } catch {
                    request.finishLoading(with: error)
                }
            }
        }
        step(start)
    }
}
