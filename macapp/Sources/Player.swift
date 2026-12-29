import AVFoundation
import Foundation

/// Plays a recording: from the downloaded file when there is one, otherwise
/// streamed straight off the recorder through a custom resource loader.
final class Player: NSObject, ObservableObject {
    @Published private(set) var current: Recording?
    @Published private(set) var isPlaying = false
    @Published private(set) var isStreaming = false
    @Published private(set) var isBuffering = false
    @Published var time: Double = 0

    weak var model: AppModel?
    private let player = AVPlayer()
    private var loader: StreamLoader?
    private let loaderQueue = DispatchQueue(label: "icd.loader")
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var statusObs: NSKeyValueObservation?
    fileprivate var playhead: Double = 0   // written on main, read by the loader
    private(set) var isStreamingNow = false   // thread-readable copy of isStreaming

    var duration: Double { current?.duration ?? 0 }

    override init() {
        super.init()
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4),
                                                      queue: .main) { [weak self] t in
            guard let self else { return }
            if t.isNumeric { self.time = t.seconds; self.playhead = t.seconds }
            self.isPlaying = self.player.rate != 0
            self.isBuffering = self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime,
                                                             object: nil, queue: .main) { [weak self] _ in
            self?.isPlaying = false
        }
    }

    func play(_ r: Recording) {
        guard let model else { return }
        let item: AVPlayerItem
        if model.isLocal(r) {
            item = AVPlayerItem(url: model.localURL(r))
            loader = nil
            isStreaming = false
            isStreamingNow = false
        } else {
            let url = URL(string: "icdstream://recorder/\(r.folder)/\(r.number).mp3")!
            let asset = AVURLAsset(url: url)
            let l = StreamLoader(recording: r, model: model, player: self)
            asset.resourceLoader.setDelegate(l, queue: loaderQueue)
            loader = l
            item = AVPlayerItem(asset: asset)
            isStreaming = true
            isStreamingNow = true
        }
        item.preferredForwardBufferDuration = 15
        current = r
        time = 0
        playhead = 0
        player.replaceCurrentItem(with: item)
        player.play()
        isPlaying = true
    }

    func toggle() {
        if player.rate != 0 { player.pause(); isPlaying = false }
        else if current != nil {
            if duration > 0 && time >= duration - 0.5 { seek(to: 0) }
            player.play(); isPlaying = true
        }
    }

    func seek(to seconds: Double) {
        time = seconds
        playhead = seconds
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600))
    }

    func skip(_ delta: Double) { seek(to: min(max(0, time + delta), max(duration - 1, 0))) }

    func stop() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        current = nil
        loader = nil
        isPlaying = false
        isStreaming = false
        isStreamingNow = false
        time = 0
    }
}

private final class StreamLoader: NSObject, AVAssetResourceLoaderDelegate {
    let recording: Recording
    weak var model: AppModel?
    weak var player: Player?

    init(recording: Recording, model: AppModel, player: Player) {
        self.recording = recording
        self.model = model
        self.player = player
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource req: AVAssetResourceLoadingRequest) -> Bool {
        if let info = req.contentInformationRequest {
            info.contentType = "public.mp3"
            info.contentLength = Int64(recording.size)
            info.isByteRangeAccessSupported = true
        }
        guard let model else { return false }
        let r = recording
        let bytesPerSecond = Double((r.kbps ?? 128) * 125)
        model.serve(r, request: req) { [weak self] in
            let head = self?.player?.playhead ?? 0
            return UInt64(max(0, head + 45) * bytesPerSecond) + (1 << 20)
        }
        return true
    }
}
