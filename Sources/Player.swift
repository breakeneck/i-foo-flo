// Player — the one facade the UI uses. Sound comes out of either this Mac (AVPlayer with
// periodic time observation) or a Home Assistant speaker (HaSpeaker: the speaker fetches
// the track from the music server, we only send commands and follow its state). Position,
// duration, seek, volume, toggle and the callbacks behave the same on both.

import AVFoundation

@MainActor
final class Player: NSObject {
    static let macID = "mac"

    private let av = AVPlayer()
    var onTime: ((TimeInterval, TimeInterval) -> Void)?
    var onItemEnd: (() -> Void)?
    /// play/pause intent changed (buffering counts as playing)
    var onPlayingChanged: ((Bool) -> Void)?
    /// the item could not be opened (dead stream, missing file, speaker error); a full sentence
    var onFailed: ((String) -> Void)?
    /// a message about the speaker (taken over, command failed); nil = gone
    var onNotice: ((String?) -> Void)?
    /// the volume of the current output changed by itself (the speaker's own buttons, voice)
    var onVolume: (() -> Void)?
    /// the output was switched (or its availability changed): refresh the button and slider
    var onOutputChanged: (() -> Void)?
    /// after a restart the speaker was found playing one of our tracks, and it was taken over
    /// without touching the sound: (track, position, playing)
    var onAdopted: ((Track, TimeInterval, Bool) -> Void)?

    /// a track's place on the music server, or nil when the file exists only on this Mac
    var speakerResolver: ((Track) -> SpeakerTrack?)?
    /// a library track by its server path (for adopting)
    var trackFinder: ((String) -> Track?)?
    /// the duration the library knows for a track (a duration learnt from one output is not
    /// carried to another)
    var durationLookup: ((Track) -> TimeInterval?)?

    let ha = HaClient()
    let cast: CastServer

    private(set) var outputID = Player.macID
    var isLocal: Bool { outputID == Player.macID }

    private var track: Track?
    private var speaker: HaSpeaker?
    /// the speaker has been given the track (false: only noted, loaded on the first play)
    private var loaded = false
    private var pendingPos: TimeInterval = 0
    private var adoptPending = false
    private var lastNotice: String?
    private var speakerTimer: Timer?
    private var activity: NSObjectProtocol?
    private var haToken = 0

    private var timeObs: Any?
    private var statusObs: NSKeyValueObservation?
    private var rateObs: NSKeyValueObservation?
    private var lastPlaying = false

    override init() {
        cast = CastServer(
            run: { host, command, input in try await Ssh.run(host: host, command: command, timeout: 60, input: input) },
            script: { try Player.bundledScript("cast_server") },
            deviceId: { Config.shared.deviceId })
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
            Task { @MainActor in self?.refreshPlaying() }
        }
        haToken = ha.observe { [weak self] in self?.haChanged() }
    }

    static func bundledScript(_ name: String) throws -> String {
        guard let url = Bundle.main.url(forResource: name, withExtension: "py"),
              let s = try? String(contentsOf: url, encoding: .utf8)
        else { throw CastError("\(name).py відсутній у складі застосунку") }
        return s
    }

    // MARK: Home Assistant

    /// (Re)connects with the saved address and token; empty = off.
    func configureHA() { ha.configure(Config.shared.haURL, Config.shared.haToken) }

    /// Media players, by name.
    var speakers: [HaEntity] {
        ha.mediaPlayers.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Name of the current output.
    var outputName: String {
        if isLocal { return "Цей Mac" }
        return speaker?.name ?? (Config.shared.outputName.isEmpty ? outputID : Config.shared.outputName)
    }

    private func haChanged() {
        tryAdopt()
        if !isLocal { onOutputChanged?() }
    }

    // MARK: output

    /// Remembered output at launch: only attaches it, nothing is started or stopped.
    func restoreOutput(_ id: String) {
        guard id != Player.macID, isLocal else { return }
        outputID = id
        speaker = makeSpeaker(id, name: Config.shared.outputName)
        onOutputChanged?()
    }

    private func makeSpeaker(_ id: String, name: String?) -> HaSpeaker {
        let s = HaSpeaker(ha: ha, cast: cast, entityId: id, deviceId: Config.shared.deviceId,
                          name: (name?.isEmpty ?? true) ? nil : name)
        s.onState = { [weak self] in self?.speakerChanged() }
        s.onEnded = { [weak self] in self?.onItemEnd?() }
        s.onVolume = { [weak self] in self?.onVolume?() }
        return s
    }

    private func retireSpeaker() {
        guard let s = speaker else { return }
        speaker = nil
        s.onState = nil; s.onEnded = nil; s.onVolume = nil
        speakerTimer?.invalidate(); speakerTimer = nil
        // stops what we started there (nothing when it only holds a paused, unloaded track)
        s.stop()
        s.dispose()
    }

    /// Moves playback to `id` ("mac" or an entity id), keeping track, position and play state.
    /// A paused track is only noted: nothing is loaded (no sound, no stream) until play.
    /// `at`: the position to carry, when the caller knows better than the output.
    func selectOutput(_ id: String, name: String? = nil, at: TimeInterval? = nil, playing: Bool? = nil) {
        guard id != outputID else { return }
        adoptPending = false
        let wasPlaying = playing ?? isPlaying
        let pos = at ?? position
        if isLocal { detachLocal() } else { retireSpeaker() }
        if let name, id != Player.macID { Config.shared.outputName = name }
        outputID = id
        Config.shared.outputId = id
        speaker = id == Player.macID ? nil : makeSpeaker(id, name: name)
        loaded = false
        pendingPos = pos
        lastNotice = nil
        if var t = track {
            if let d = durationLookup?(t) { t.duration = d }
            track = t
        }
        updateActivity()
        refreshPlaying()
        onOutputChanged?()
        if let t = track {
            if isLocal { playLocal(t, startAt: pos, autoplay: wasPlaying) }
            else if wasPlaying { playOnSpeaker(t, startAt: pos, autoplay: true) }
        }
        refreshPlaying()
    }

    // MARK: adopt

    /// Call once the library is there: when the remembered speaker is already playing (or
    /// paused in) a track of ours, takes it over without interrupting it.
    func beginAdopt() {
        guard !isLocal else { return }
        adoptPending = true
        tryAdopt()
    }

    private func tryAdopt() {
        guard adoptPending, let sp = speaker else { return }
        switch ha.status.phase {
        case .off, .authFailed: adoptPending = false; return
        case .connecting, .unreachable: return
        case .online: break
        }
        adoptPending = false
        guard ha.mediaPlayers[outputID] != nil else { return }
        var found: Track?
        let prev = loaded
        loaded = true
        let st = sp.adopt { [weak self] path in
            guard let self, let t = self.trackFinder?(path), let s = self.speakerResolver?(t) else { return nil }
            found = t
            return s
        }
        guard st != nil, let t = found else { loaded = prev; return }
        track = t
        lastNotice = nil
        let phase = sp.state.phase
        updateActivity()
        refreshPlaying()
        manageTimer()
        onAdopted?(t, sp.state.positionNow(), phase == .playing || phase == .loading)
    }

    // MARK: transport

    /// load a track; `startAt` > 0 resumes mid-track, `autoplay` false = stay paused there
    func play(_ t: Track, startAt: TimeInterval = 0, autoplay: Bool = true) {
        adoptPending = false
        track = t
        lastNotice = nil
        if isLocal { playLocal(t, startAt: startAt, autoplay: autoplay) }
        else { playOnSpeaker(t, startAt: startAt, autoplay: autoplay) }
    }

    private func playLocal(_ t: Track, startAt: TimeInterval, autoplay: Bool) {
        if let obs = timeObs { av.removeTimeObserver(obs); timeObs = nil }
        let item = AVPlayerItem(url: t.url)
        statusObs = item.observe(\.status, options: [.new]) { [weak self] it, _ in
            guard it.status == .failed else { return }
            let msg = it.error?.localizedDescription ?? "не вдалося відкрити"
            Task { @MainActor in
                guard let self, self.av.currentItem === it else { return }
                self.onFailed?("не вдалося відкрити: \(msg)")
            }
        }
        av.replaceCurrentItem(with: item)
        if startAt > 0 {
            av.seek(to: CMTime(seconds: startAt, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: CMTime(seconds: 1, preferredTimescale: 600))
        }
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObs = av.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self else { return }
                let cur = CMTimeGetSeconds(time)
                self.onTime?(cur.isFinite ? cur : 0, self.knownDuration)
            }
        }
        if autoplay { av.play() } else { av.pause() }
    }

    /// The local player is silent and holds no stream while a speaker is the output.
    private func detachLocal() {
        av.pause()
        if let obs = timeObs { av.removeTimeObserver(obs); timeObs = nil }
        statusObs = nil
        av.replaceCurrentItem(with: nil)
    }

    private func playOnSpeaker(_ t: Track, startAt: TimeInterval, autoplay: Bool) {
        detachLocal()
        pendingPos = startAt
        guard autoplay else { loaded = false; refreshPlaying(); return }
        loadOnSpeaker(t, at: startAt)
    }

    private func loadOnSpeaker(_ t: Track, at pos: TimeInterval) {
        guard let sp = speaker else { return }
        guard let st = speakerResolver?(t) else {
            loaded = false
            onFailed?("Цей файл є лише на Mac — його не можна відтворити на колонці. Оберіть «Цей Mac».")
            refreshPlaying()
            return
        }
        loaded = true
        lastNotice = nil
        Task { @MainActor in await sp.load(st, start: pos) }
    }

    func toggle() {
        adoptPending = false
        if isLocal {
            if av.timeControlStatus == .paused { av.play() } else { av.pause() }
            return
        }
        guard let sp = speaker, let t = track else { return }
        if !loaded { loadOnSpeaker(t, at: pendingPos); return }
        if isPlaying { sp.pause() } else { sp.play() }
    }

    func pause() {
        if isLocal { av.pause(); return }
        guard loaded, let sp = speaker else { return }
        sp.pause()
    }

    /// playing or buffering towards playing
    var isPlaying: Bool {
        if isLocal { return av.timeControlStatus != .paused }
        guard loaded, let s = speaker else { return false }
        return s.state.phase == .playing || s.state.phase == .loading
    }

    /// is anything loaded / noted
    var hasItem: Bool { track != nil }

    var position: TimeInterval {
        if isLocal {
            let s = CMTimeGetSeconds(av.currentTime())
            return s.isFinite && s > 0 ? s : 0
        }
        if loaded, let s = speaker { return s.state.positionNow() }
        return pendingPos
    }

    /// duration if the output already knows it — never blocks (asset.duration did,
    /// freezing the UI until the stream answered)
    var knownDuration: TimeInterval {
        if isLocal {
            let s = CMTimeGetSeconds(av.currentItem?.duration ?? .zero)
            return s.isFinite && s > 0 ? s : 0
        }
        if loaded, let d = speaker?.state.duration, d > 0 { return d }
        return 0
    }

    func seek(_ sec: TimeInterval) {
        adoptPending = false
        let s = max(0, sec)
        if isLocal {
            av.seek(to: CMTime(seconds: s, preferredTimescale: 600))
            return
        }
        pendingPos = s
        if loaded, let sp = speaker { sp.seek(s) }
    }

    // MARK: volume

    /// The Mac's own volume: this is what gets saved. A speaker's volume never touches it.
    var macVolume: Float {
        get { av.volume }
        set { av.volume = max(0, min(1, newValue)) }
    }

    /// Volume of the current output (a speaker's own, when one is the output).
    var volume: Float {
        get {
            if isLocal { return av.volume }
            return Float(speaker?.volume ?? 0)
        }
        set {
            let v = max(0, min(1, newValue))
            if isLocal { av.volume = v } else { speaker?.setVolume(Double(v)) }
        }
    }

    /// false while a speaker did not tell its volume (no volume support, unavailable)
    var volumeAvailable: Bool { isLocal || speaker?.volume != nil }

    // MARK: following

    private func refreshPlaying() {
        let p = isPlaying
        if p != lastPlaying { lastPlaying = p; onPlayingChanged?(p) }
    }

    private func speakerChanged() {
        guard loaded, let sp = speaker else { return }
        let st = sp.state
        updateActivity()
        refreshPlaying()
        if st.message != lastNotice {
            lastNotice = st.message
            if st.phase == .error, let m = st.message { onFailed?(m) } else { onNotice?(st.message) }
        }
        if st.phase != .playing { onTime?(st.positionNow(), knownDuration) }
        manageTimer()
    }

    private func manageTimer() {
        let want = !isLocal && loaded && speaker?.state.phase == .playing
        if want && speakerTimer == nil {
            speakerTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.loaded, let s = self.speaker, s.state.phase == .playing else { return }
                    self.onTime?(s.state.positionNow(), self.knownDuration)
                }
            }
        } else if !want, let t = speakerTimer {
            t.invalidate()
            speakerTimer = nil
        }
    }

    /// While a speaker plays this Mac must not fall asleep: it starts the next track.
    private func updateActivity() {
        let want = !isLocal && isPlaying
        if want && activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled], reason: "Відтворення на колонці")
        } else if !want, let a = activity {
            ProcessInfo.processInfo.endActivity(a)
            activity = nil
        }
    }
}
