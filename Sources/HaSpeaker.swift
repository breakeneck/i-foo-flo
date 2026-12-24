// HaSpeaker: plays one track at a time on a Home Assistant media_player. The speaker
// fetches the track from the music server (signed URL), we only send commands and
// follow the entity's state. Foundation only. Port of mobile/lib/src/playback/ha_output.dart.

import Foundation

/// What a speaker needs to know about a track: where it lives on the music server.
struct SpeakerTrack: Equatable {
    /// absolute path on the music server (what the cast URL signs)
    var path: String
    /// ssh host alias and library root that holds the file
    var host: String
    var root: String
    var title: String
    var artist: String
    var album: String
    /// nil = unknown
    var duration: TimeInterval?
}

/// A URL the speaker can fetch a track from.
@MainActor
protocol CastUrls: AnyObject {
    func url(for track: SpeakerTrack) async throws -> URL
    /// the last URL did not work: start the server again next time
    func invalidate()
}

enum SpeakerPhase { case idle, loading, playing, paused, error }

/// Snapshot of what the speaker is doing. `position` was true at `at`.
struct SpeakerState: Equatable {
    var phase: SpeakerPhase
    var position: TimeInterval
    var at: Date
    /// nil while unknown
    var duration: TimeInterval?
    /// readable (Ukrainian) text: for errors and when the speaker was taken over
    var message: String?

    func positionNow(_ now: Date = Date()) -> TimeInterval {
        var p = position
        if phase == .playing { p += now.timeIntervalSince(at) }
        if let d = duration, p > d { p = d }
        return max(0, p)
    }
}

@MainActor
final class HaSpeaker {
    let ha: HaApi
    let cast: CastUrls
    let entityId: String
    /// this installation's id: only cast URLs with `by=<deviceId>` are ours to adopt
    let deviceId: String
    private let fallbackName: String?

    /// The speaker must report our track as playing within this time; one automatic retry
    /// with a fresh server follows before an error is shown.
    let loadTimeout: TimeInterval
    let volumeInterval: TimeInterval
    /// incoming volume is ignored this long after a local change
    let echoWindow: TimeInterval
    let endTolerance: TimeInterval
    /// a track that should have ended longer ago than this is not "ended"
    let staleEnd: TimeInterval

    private(set) var state = SpeakerState(phase: .idle, position: 0, at: Date())
    private(set) var volume: Double?
    var onState: (() -> Void)?
    /// the loaded track played to its end (not on stop/seek)
    var onEnded: (() -> Void)?
    var onVolume: (() -> Void)?

    private var token = 0

    init(ha: HaApi, cast: CastUrls, entityId: String, deviceId: String, name: String? = nil,
         loadTimeout: TimeInterval = 10, volumeInterval: TimeInterval = 0.15, echoWindow: TimeInterval = 1,
         endTolerance: TimeInterval = 5, staleEnd: TimeInterval = 120) {
        self.ha = ha
        self.cast = cast
        self.entityId = entityId
        self.deviceId = deviceId
        self.fallbackName = name
        self.loadTimeout = loadTimeout
        self.volumeInterval = volumeInterval
        self.echoWindow = echoWindow
        self.endTolerance = endTolerance
        self.staleEnd = staleEnd
        volume = ha.mediaPlayers[entityId]?.volume
        token = ha.observe { [weak self] in self?.onEntities() }
    }

    var name: String { ha.mediaPlayers[entityId]?.name ?? fallbackName ?? entityId }

    private var track: SpeakerTrack?
    private var gen = 0
    // The URL we asked the speaker to play and that has not shown up yet.
    private var requested: URL?
    // Our URL that the speaker was seen holding (playing, paused, buffering).
    // Commands go to the speaker only while it holds one of these.
    private var held: URL?
    // A URL that was cancelled (stop) after it was already sent: stop it if it starts anyway.
    private var doomed: URL?
    private var inFlight = false
    private var finished = false
    private var retried = false
    private var wantStart: TimeInterval?
    private var pauseOnStart = false
    private var loadTimer: Timer?
    private var ignorePositionUntil: Date?

    // MARK: media identity

    private static func by(_ u: URL) -> String? {
        URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "by" }?.value
    }

    /// Same cast URL: the same text, or the same signed path and the same `by`.
    static func sameMedia(_ contentId: String?, _ u: URL?) -> Bool {
        guard let u, let contentId else { return false }
        if contentId == u.absoluteString { return true }
        guard let c = URL(string: contentId) else { return false }
        return c.path == u.path && by(c) == by(u)
    }

    private func holdsOurs(_ e: HaEntity?) -> Bool {
        guard let e else { return false }
        return Self.sameMedia(e.contentId, held) || Self.sameMedia(e.contentId, requested)
    }

    private static func active(_ s: String) -> Bool { s == "playing" || s == "paused" || s == "buffering" }

    // MARK: state helpers

    private func publish(_ s: SpeakerState) {
        state = s
        onState?()
    }

    private func set(_ phase: SpeakerPhase, position: TimeInterval? = nil, duration: TimeInterval? = nil,
                     message: String? = nil) {
        let old = state
        let now = Date()
        let pos = position ?? old.positionNow(now)
        let dur = duration ?? old.duration ?? durationOf(track)
        let moved = abs(pos - old.positionNow(now)) > 1
        if phase == old.phase && !moved && dur == old.duration && message == old.message { return }
        publish(SpeakerState(phase: phase, position: pos, at: now, duration: dur, message: message))
    }

    private func durationOf(_ t: SpeakerTrack?) -> TimeInterval? {
        guard let d = t?.duration, d > 0 else { return nil }
        return d
    }

    // MARK: adopt

    /// After an app restart: when the speaker is already playing (or paused in) one of our
    /// tracks (cast URL with our own `by`), takes control of it without touching the sound.
    /// `find` looks a track up by its server path.
    func adopt(_ find: (String) -> SpeakerTrack?) -> SpeakerTrack? {
        guard let e = ha.mediaPlayers[entityId], Self.active(e.state),
              let id = e.contentId, let u = URL(string: id),
              Self.by(u) == deviceId else { return nil }
        let parts = u.path.split(separator: "/").map(String.init)
        guard parts.count == 3 else { return nil }
        var name = parts[2]
        if let dot = name.lastIndex(of: ".") { name = String(name[..<dot]) }
        guard let path = Self.decodePath(name), let t = find(path) else { return nil }
        gen += 1
        loadTimer?.invalidate()
        track = t
        held = u
        requested = nil
        inFlight = false
        doomed = nil
        finished = false
        wantStart = nil
        pauseOnStart = false
        let phase: SpeakerPhase = e.state == "playing" ? .playing : e.state == "paused" ? .paused : .loading
        publish(SpeakerState(phase: phase, position: e.positionAt(Date()) ?? 0, at: Date(),
                             duration: e.duration ?? durationOf(t)))
        return t
    }

    static func decodePath(_ b64url: String) -> String? {
        var s = b64url.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        s += String(repeating: "=", count: (4 - s.count % 4) % 4)
        guard let d = Data(base64Encoded: s) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    // MARK: load / transport

    func load(_ t: SpeakerTrack, start: TimeInterval = 0, autoplay: Bool = true) async {
        await load(t, start: start, autoplay: autoplay, retried: false)
    }

    private func load(_ t: SpeakerTrack, start: TimeInterval, autoplay: Bool, retried: Bool) async {
        gen += 1
        let g = gen
        loadTimer?.invalidate()
        track = t
        requested = nil
        inFlight = true
        doomed = nil
        finished = false
        self.retried = retried
        wantStart = start > 0 ? start : nil
        pauseOnStart = !autoplay
        ignorePositionUntil = nil
        publish(SpeakerState(phase: .loading, position: start, at: Date(), duration: durationOf(t)))
        let url: URL
        do {
            url = try await cast.url(for: t)
        } catch {
            if g == gen {
                inFlight = false
                fail("Не вдалося підготувати посилання для колонки: \(error.localizedDescription)")
            }
            return
        }
        if g != gen { return }
        inFlight = false
        requested = url
        var extra: [String: Any] = [
            "title": t.title,
            "metadata": ["metadataType": 3, "title": t.title, "artist": t.artist, "albumName": t.album],
        ]
        if start > 0 { extra["current_time"] = Int(start) }
        do {
            try await ha.callService(domain: "media_player", service: "play_media", entityId: entityId,
                                     data: ["media_content_id": url.absoluteString,
                                            "media_content_type": "music", "extra": extra])
        } catch {
            if g == gen {
                requested = nil
                fail("Home Assistant не зміг запустити трек: \(error.localizedDescription)")
            }
            return
        }
        if g != gen { return }
        armLoadTimer(g, t, start)
        onEntities() // the speaker may have answered already
    }

    private func armLoadTimer(_ g: Int, _ t: SpeakerTrack, _ start: TimeInterval) {
        loadTimer?.invalidate()
        loadTimer = Timer.scheduledTimer(withTimeInterval: loadTimeout, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, g == self.gen, self.requested != nil else { return }
                if !self.ha.status.isOnline {
                    self.armLoadTimer(g, t, start) // not the speaker's fault
                    return
                }
                self.cast.invalidate() // maybe the server restarted: start a fresh one
                if !self.retried {
                    let again = !self.pauseOnStart
                    Task { @MainActor in await self.load(t, start: start, autoplay: again, retried: true) }
                    return
                }
                // `requested` stays: if the speaker starts it late and nothing newer was asked
                // for, it is accepted.
                self.fail("Колонка не почала грати. Перевірте, що вона бачить сервер з музикою.")
            }
        }
    }

    private func fail(_ message: String) {
        loadTimer?.invalidate()
        let old = state
        publish(SpeakerState(phase: .error, position: old.positionNow(), at: Date(),
                             duration: old.duration, message: message))
    }

    // A load is running (link being made, or sent and not started yet).
    private var awaiting: Bool { inFlight || requested != nil }

    /// The state changes at once; the command goes to the speaker in the background.
    func play() {
        pauseOnStart = false
        if awaiting {
            set(.loading, position: state.positionNow())
            return
        }
        if held != nil, holdsOurs(ha.mediaPlayers[entityId]) {
            set(.playing, position: state.positionNow())
            send("media_play")
            return
        }
        if let t = track {
            var from = state.positionNow()
            if let d = state.duration, from >= d - endTolerance { from = 0 }
            Task { @MainActor in await self.load(t, start: from) }
        }
    }

    func pause() {
        set(.paused, position: state.positionNow())
        if awaiting {
            pauseOnStart = true // pause as soon as our track starts
            return
        }
        if holdsOurs(ha.mediaPlayers[entityId]) { send("media_pause") }
    }

    func stop() {
        gen += 1 // a load still running must not start anything
        loadTimer?.invalidate()
        let e = ha.mediaPlayers[entityId]
        let req = requested
        let holds = holdsOurs(e) && e != nil && Self.active(e!.state)
        requested = nil
        inFlight = false
        held = nil
        pauseOnStart = false
        publish(SpeakerState(phase: .idle, position: 0, at: Date()))
        if holds { send("media_stop") }
        // sent already but not started yet: stop it when it shows up
        if let req, !(holds && Self.sameMedia(e?.contentId, req)) { doomed = req }
    }

    func seek(_ position: TimeInterval) {
        ignorePositionUntil = Date().addingTimeInterval(echoWindow)
        let old = state
        publish(SpeakerState(phase: old.phase == .idle ? .paused : old.phase, position: position, at: Date(),
                             duration: old.duration, message: old.message))
        if awaiting {
            wantStart = position
            return
        }
        if holdsOurs(ha.mediaPlayers[entityId]) {
            send("media_seek", ["seek_position": Int(position)])
        }
    }

    private func send(_ service: String, _ data: [String: Any]? = nil) {
        Task { @MainActor in await self.call(service, data) }
    }

    private func call(_ service: String, _ data: [String: Any]? = nil) async {
        do {
            try await ha.callService(domain: "media_player", service: service, entityId: entityId, data: data)
        } catch {
            let old = state
            publish(SpeakerState(phase: old.phase, position: old.position, at: old.at, duration: old.duration,
                                 message: "Колонка не виконала команду: \(error.localizedDescription)"))
        }
    }

    // MARK: volume

    private var lastVolumeChange: Date?
    private var lastVolumeSent: Date?
    private var pendingVolume: Double?
    private var volumeTimer: Timer?

    func setVolume(_ v: Double) {
        let value = min(1, max(0, v))
        lastVolumeChange = Date()
        volume = value
        pendingVolume = value
        scheduleVolume()
    }

    private func scheduleVolume() {
        if volumeTimer != nil { return } // the timer sends the latest value
        let wait = lastVolumeSent.map { volumeInterval - Date().timeIntervalSince($0) } ?? 0
        if wait <= 0 {
            sendVolume()
        } else {
            volumeTimer = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.volumeTimer = nil
                    self?.sendVolume()
                }
            }
        }
    }

    private func sendVolume() {
        guard let v = pendingVolume else { return }
        pendingVolume = nil
        lastVolumeSent = Date()
        Task { @MainActor in
            try? await self.ha.callService(domain: "media_player", service: "volume_set", entityId: self.entityId,
                                           data: ["volume_level": v])
        }
    }

    private func updateVolume() {
        let v = ha.mediaPlayers[entityId]?.volume
        if let at = lastVolumeChange, Date().timeIntervalSince(at) < echoWindow { return }
        if pendingVolume != nil { return }
        if volume != v { volume = v; onVolume?() }
    }

    // MARK: following the entity

    func onEntities() {
        updateVolume()
        let e = ha.mediaPlayers[entityId]
        if let d = doomed, let e, Self.sameMedia(e.contentId, d), Self.active(e.state) {
            doomed = nil
            send("media_stop")
            return
        }
        if requested == nil && held == nil { return }
        guard let e, e.isAvailable else {
            if held != nil && requested == nil {
                set(.paused, message: e == nil ? "Колонка зникла з Home Assistant" : "Колонка недоступна")
            }
            return
        }
        if let req = requested {
            // Until our new URL shows up the entity still shows the previous content.
            if !(Self.sameMedia(e.contentId, req) && Self.active(e.state)) { return }
            held = req
            requested = nil
            loadTimer?.invalidate()
        }
        guard let h = held else { return }
        let ours = Self.sameMedia(e.contentId, h)
        let isActive = Self.active(e.state)

        if isActive && !ours && !(e.contentId ?? "").isEmpty {
            takenOver("Колонку перехопили: там грає інше. Натисніть ▶, щоб повернути.")
            return
        }

        switch e.state {
        case "playing":
            if pauseOnStart {
                pauseOnStart = false
                set(.paused, position: e.positionAt(Date()) ?? state.positionNow(), duration: e.duration)
                send("media_pause")
            } else {
                follow(e, .playing)
            }
            fixStartPosition(e)
        case "paused":
            pauseOnStart = false
            follow(e, .paused)
            fixStartPosition(e)
        case "buffering":
            follow(e, .loading)
        default: // idle, off, standby
            stoppedOnSpeaker(e)
        }
    }

    private func follow(_ e: HaEntity, _ phase: SpeakerPhase) {
        let skip = ignorePositionUntil.map { Date() < $0 } ?? false
        let p = skip ? nil : e.positionAt(Date())
        set(phase, position: p ?? state.positionNow(), duration: e.duration ?? state.duration ?? durationOf(track),
            message: nil)
    }

    // The speaker started from 0 although we asked for a later position.
    private func fixStartPosition(_ e: HaEntity) {
        guard let want = wantStart else { return }
        wantStart = nil
        if let p = e.positionAt(Date()), p < want - 3 {
            seek(want)
        }
    }

    private func stoppedOnSpeaker(_ e: HaEntity) {
        let old = state
        let dur = old.duration
        let now = Date()
        let pos = old.positionNow(now)
        let atEnd = dur == nil || dur == 0 || pos >= dur! - endTolerance
        let wasPlaying = old.phase == .playing || old.phase == .loading
        // When it should have ended, by what we knew last. Long ago means we were away (no
        // link) and the music stopped by itself: do not advance now.
        let due: Date = (dur == nil || old.phase != .playing) ? now : old.at.addingTimeInterval(dur! - old.position)
        let stale = now.timeIntervalSince(due) > staleEnd
        held = nil
        if atEnd && wasPlaying && !finished {
            if stale {
                publish(SpeakerState(phase: .paused, position: 0, at: now, duration: dur,
                                     message: "Трек закінчився, поки не було зв'язку з колонкою."))
                return
            }
            finished = true
            publish(SpeakerState(phase: .paused, position: dur ?? pos, at: now, duration: dur))
            onEnded?()
        } else if !finished {
            takenOver("Відтворення на колонці зупинили ззовні.")
        }
    }

    private func takenOver(_ message: String) {
        held = nil
        set(.paused, position: state.positionNow(), message: message)
    }

    func dispose() {
        gen += 1
        loadTimer?.invalidate()
        volumeTimer?.invalidate()
        ha.unobserve(token)
        onState = nil; onEnded = nil; onVolume = nil
    }
}
