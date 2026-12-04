// Player — AVPlayer wrapper with periodic time observation.

import AVFoundation

@MainActor
final class Player: NSObject {
    let av = AVPlayer()
    var onTime: ((TimeInterval, TimeInterval) -> Void)?
    var onItemEnd: (() -> Void)?
    /// play/pause intent changed (buffering counts as playing)
    var onPlayingChanged: ((Bool) -> Void)?
    /// the item could not be opened (dead stream, missing file)
    var onFailed: ((String) -> Void)?
    private var timeObs: Any?
    private var statusObs: NSKeyValueObservation?
    private var rateObs: NSKeyValueObservation?
    private var lastPlaying = false

    override init() {
        super.init()
        av.actionAtItemEnd = .pause
        NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main
        ) { [weak self] n in
            Task { @MainActor in
                guard let self, (n.object as? AVPlayerItem) === self.av.currentItem else { return }
                self.onItemEnd?()
            }
        }
        rateObs = av.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                let p = self.isPlaying
                if p != self.lastPlaying { self.lastPlaying = p; self.onPlayingChanged?(p) }
            }
        }
    }

    /// load a track; `startAt` > 0 resumes mid-track, `autoplay` false = stay paused there
    func play(_ track: Track, startAt: TimeInterval = 0, autoplay: Bool = true) {
        if let obs = timeObs { av.removeTimeObserver(obs); timeObs = nil }
        let item = AVPlayerItem(url: track.url)
        statusObs = item.observe(\.status, options: [.new]) { [weak self] it, _ in
            guard it.status == .failed else { return }
            let msg = it.error?.localizedDescription ?? "не вдалося відкрити"
            Task { @MainActor in
                guard let self, self.av.currentItem === it else { return }
                self.onFailed?(msg)
            }
        }
        av.replaceCurrentItem(with: item)
        if startAt > 0 {
            av.seek(to: CMTime(seconds: startAt, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: CMTime(seconds: 1, preferredTimescale: 600))
        }
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObs = av.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self else { return }
                let cur = CMTimeGetSeconds(t)
                self.onTime?(cur.isFinite ? cur : 0, self.knownDuration)
            }
        }
        if autoplay { av.play() } else { av.pause() }
    }

    func toggle() {
        if av.timeControlStatus == .paused { av.play() } else { av.pause() }
    }

    /// playing or buffering towards playing
    var isPlaying: Bool { av.timeControlStatus != .paused }

    var position: TimeInterval {
        let s = CMTimeGetSeconds(av.currentTime())
        return s.isFinite && s > 0 ? s : 0
    }

    /// duration if the item already knows it — never blocks (asset.duration did,
    /// freezing the UI until the stream answered)
    var knownDuration: TimeInterval {
        let s = CMTimeGetSeconds(av.currentItem?.duration ?? .zero)
        return s.isFinite && s > 0 ? s : 0
    }

    func seek(_ sec: TimeInterval) {
        av.seek(to: CMTime(seconds: max(0, sec), preferredTimescale: 600))
    }

    var volume: Float {
        get { av.volume }
        set { av.volume = max(0, min(1, newValue)) }
    }
}
