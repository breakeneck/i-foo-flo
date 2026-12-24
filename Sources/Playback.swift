// Playback: what is in the player (`nowPlaying`), transport, play order,
// FM server calls tied to a track, and the system Now Playing info.

import AppKit
import AVFoundation
import MediaPlayer

extension AppDelegate {

    func wirePlayer() {
        player.onTime = { [weak self] cur, dur in
            guard let self else { return }
            let total = dur > 0 ? dur : (self.nowPlaying?.duration ?? 0)
            if !self.scrubbing {
                if total > 0 { self.seekSlider.doubleValue = cur / total }
                self.timeLabel.stringValue = "\(fmt(cur)) / \(fmt(total))"
            }
            self.lyricsTick(cur)
            // remote tracks often lack TLEN in tags — adopt the real duration
            // from the stream so scrobble thresholds work
            if var np = self.nowPlaying, np.duration <= 0, dur > 0 {
                np.duration = dur
                self.nowPlaying = np
                self.updateNowPlayingInfo()
            }
            if self.player.isPlaying { self.playedSeconds += 0.25 }
            let now = Date()
            if self.sessionReady, self.player.isPlaying, now.timeIntervalSince(self.lastPosSave) > 2 {
                self.lastPosSave = now
                Config.shared.lastTrackPos = cur
            }
            if let t = self.nowPlaying, t.duration > 0, self.playedSeconds >= t.duration * 0.5 {
                self.scrobbleIfNeeded()
            }
        }
        player.onItemEnd = { [weak self] in
            guard let self else { return }
            self.scrobbleIfNeeded()
            let mode = Config.shared.stopAfterMode
            if mode == "once" || mode == "always" {
                if mode == "once" {
                    Config.shared.stopAfterMode = "off"   // auto-release
                    self.syncModeButtons()
                }
                self.stopAtStart()
                return
            }
            if !self.playRelative(1) { self.stopAtStart() }   // end of the list
        }
        player.onPlayingChanged = { [weak self] playing in
            guard let self else { return }
            self.updatePlayButton()
            self.updateNowPlayingInfo()
            if self.sessionReady, !self.terminating { Config.shared.wasPlaying = playing }
            guard playing, let t = self.nowPlaying else { return }
            if self.playStartTime == nil { self.playStartTime = Date() }
            if !self.nowAnnounced, FmServer.shared.isEnabled, !t.artist.isEmpty {
                self.nowAnnounced = true
                FmServer.shared.updateNowPlaying(artist: t.artist, title: t.title,
                                                 album: t.album, duration: Int(t.duration))
            }
        }
        player.onFailed = { [weak self] msg in
            guard let self, self.nowPlaying != nil else { return }
            self.playbackFailedAt = Config.shared.lastTrackPos
            self.nowArtistLink.isHidden = true; self.nowAlbumLink.isHidden = true; self.nowDash.isHidden = true
            self.nowSub.stringValue = "⚠︎ \(msg)"
            self.nowSub.textColor = .systemRed
            self.updatePlayButton()
            SshMonitor.shared.checkNow()   // a dead link shows up in the status right away
        }
        player.onNotice = { [weak self] msg in
            guard let self, let t = self.nowPlaying, self.playbackFailedAt == nil else { return }
            if let msg {
                self.nowArtistLink.isHidden = true; self.nowAlbumLink.isHidden = true; self.nowDash.isHidden = true
                self.nowSub.stringValue = msg
                self.nowSub.textColor = .systemOrange
            } else {
                self.showNowPlaying(t)
            }
        }
        player.onVolume = { [weak self] in self?.syncVolumeSlider() }
        player.onOutputChanged = { [weak self] in self?.outputChanged() }
        player.onAdopted = { [weak self] t, pos, playing in
            self?.startTrack(t, at: pos, autoplay: playing, adopting: true)
        }
        player.speakerResolver = { [weak self] t in self?.speakerTrack(for: t) }
        player.trackFinder = { [weak self] path in self?.lib.tracks.first { $0.remotePath == path } }
        player.durationLookup = { [weak self] t in
            guard let self else { return nil }
            let key = self.trackKey(t)
            return self.lib.tracks.first { self.trackKey($0) == key }?.duration
        }
    }

    /// the finished track stays loaded, paused at 0:00 (a new play = a new listen)
    func stopAtStart() {
        player.pause()
        player.seek(0)
        seekSlider.doubleValue = 0
        playedSeconds = 0
        playStartTime = nil
        lastScrobbledPath = nil
        Config.shared.lastTrackPos = 0
        updatePlayButton()
        updateNowPlayingInfo()
    }

    func currentTrack() -> Track? { nowPlaying }

    func trackKey(_ t: Track) -> String { t.remotePath ?? t.url.path }

    func updatePlayButton() {
        let playing = player.isPlaying && playbackFailedAt == nil
        playButton.image = UI.symbol(playing ? "pause.fill" : "play.fill", 20)
    }

    func updateLoveButton(_ loved: Bool) {
        loveButton.image = UI.symbol(loved ? "heart.fill" : "heart", 15)
        loveButton.contentTintColor = loved ? .systemPink : .labelColor
    }

    /// Click on the now-playing title: clear anything that could hide the current
    /// track, select its folder in the tree, then select + scroll to its row.
    @objc func revealNowPlaying() {
        guard let key = currentPlayingKey else { return }
        // already visible in the current view: just select + scroll
        if let fi = filtered.firstIndex(where: { trackKey($0) == key }),
           let row = row(forFilteredIndex: fi) {
            selectAndRevealRow(row)
            return
        }
        if !search.stringValue.isEmpty {
            search.stringValue = ""
            applyFilter()
            if let fi = filtered.firstIndex(where: { trackKey($0) == key }),
               let row = row(forFilteredIndex: fi) {
                selectAndRevealRow(row)
                return
            }
        }
        locateCurrentFolder()   // selects the tree node → folderFilter → applyFilter
        guard let fi = filtered.firstIndex(where: { trackKey($0) == key }) else { return }
        if let row = row(forFilteredIndex: fi) { selectAndRevealRow(row) }
    }

    func row(forFilteredIndex fi: Int) -> Int? {
        rows.firstIndex { item in
            if case .track(let i) = item, i == fi { return true }
            return false
        }
    }

    func selectAndRevealRow(_ row: Int) {
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.25
            ctx.allowsImplicitAnimation = true
            table.scrollRowToVisible(row)
        }
        window.makeFirstResponder(table)
    }

    /// put a track into the player. `pos` > 0 resumes mid-track; `autoplay`
    /// false leaves it paused there (session restore)
    /// `adopting`: the speaker already plays this track (found after a restart): the player is
    /// not touched and nothing is counted as listened yet.
    func startTrack(_ track: Track, at pos: TimeInterval = 0, autoplay: Bool = true, adopting: Bool = false) {
        scrobbleIfNeeded()
        var t = track
        if t.isRemote, let rp = t.remotePath, let host = remoteHost(for: rp) {
            t.url = StreamProxy.shared.url(for: host, path: rp)
        }
        let key = trackKey(t)
        nowPlaying = t
        nowArtwork = nil
        nowAnnounced = false
        playbackFailedAt = nil
        currentPlayingPath = t.dirPath
        currentPlayingKey = key
        queueIndex = filtered.firstIndex { trackKey($0) == key } ?? -1
        playStartTime = autoplay && !adopting ? Date() : nil
        playedSeconds = 0
        lastScrobbledPath = adopting ? key : nil   // what played before the restart is not counted again
        Config.shared.lastTrackKey = key
        Config.shared.lastTrackPos = pos
        if !adopting { player.play(t, startAt: pos, autoplay: autoplay) }
        seekSlider.doubleValue = t.duration > 0 ? min(1, pos / t.duration) : 0
        timeLabel.stringValue = "\(fmt(pos)) / \(fmt(t.duration))"
        showNowPlaying(t)
        loadArtwork(for: t)
        updatePlayButton()
        reloadTableKeepingSelection()   // the now-playing marker moves
        startLyrics(for: t)
        refreshFmInfo(for: t)
    }

    func playRow(_ row: Int) {
        guard row >= 0, row < filtered.count else { return }
        startTrack(filtered[row])
    }

    func remoteHost(for path: String) -> String? {
        for dir in Config.shared.libraryDirs {
            if let s = parseSftp(dir), path.hasPrefix(s.path) { return s.host }
        }
        return nil
    }

    @objc func rowDoubleClicked() {
        if let fi = filteredIndex(forRow: table.clickedRow) { playRow(fi) }
    }

    @objc func togglePlay() {
        if !player.hasItem {
            if let fi = filteredIndex(forRow: table.selectedRow) ?? (filtered.isEmpty ? nil : 0) { playRow(fi) }
            return
        }
        // the stream died earlier → reopen it where it stopped
        if let pos = playbackFailedAt, let t = nowPlaying { startTrack(t, at: pos); return }
        player.toggle()
        updatePlayButton()
        if !player.isPlaying {
            scrobbleIfNeeded()
            Config.shared.lastTrackPos = player.position
        }
    }

    @objc func nextTrack() { playRelative(1) }
    @objc func prevTrack() { playRelative(-1) }

    /// the three mode toggles (shuffle, stop once, stop always) mirror Config
    func syncModeButtons() {
        let c = Config.shared
        shuffleButton.state = c.shuffle ? .on : .off
        stopOnceButton.state = c.stopAfterMode == "once" ? .on : .off
        stopAlwaysButton.state = c.stopAfterMode == "always" ? .on : .off
        stopAlwaysButton.image = UI.symbol(c.stopAfterMode == "always" ? "pin.fill" : "pin", 14)
        [shuffleButton, stopOnceButton, stopAlwaysButton].forEach { tintToggle($0) }
    }

    @objc func shuffleToggled() {
        Config.shared.shuffle = shuffleButton.state == .on
        syncModeButtons()
    }

    /// "once" and "always" exclude each other: turning one on replaces the other
    @objc func stopOnceToggled() {
        Config.shared.stopAfterMode = stopOnceButton.state == .on ? "once" : "off"
        syncModeButtons()
    }

    @objc func stopAlwaysToggled() {
        Config.shared.stopAfterMode = stopAlwaysButton.state == .on ? "always" : "off"
        syncModeButtons()
    }

    @objc func jumpToRandom() {
        guard !filtered.isEmpty else { return }
        playRow(Int.random(in: 0..<filtered.count))
    }

    /// false = nothing to play in that direction (end of the list)
    @discardableResult
    func playRelative(_ delta: Int) -> Bool {
        if delta > 0, let q = queue.pop() { playQueued(q); return true }
        guard !filtered.isEmpty else { return false }
        if delta < 0, player.position > 3 { player.seek(0); updateNowPlayingInfo(); return true }
        var i: Int
        if Config.shared.shuffle && delta > 0 {
            i = Int.random(in: 0..<filtered.count)
            if filtered.count > 1, i == queueIndex { i = (i + 1) % filtered.count }
        } else {
            i = queueIndex + delta
            if i >= filtered.count { return false }
            i = max(i, 0)
        }
        playRow(i)
        return true
    }

    @objc func seeked() {
        let dur = player.knownDuration > 0 ? player.knownDuration : (nowPlaying?.duration ?? 0)
        guard dur > 0, player.hasItem else { return }
        let target = seekSlider.doubleValue * dur
        // while the knob is being dragged only the clock moves; seek on release
        let ev = NSApp.currentEvent?.type
        if ev == .leftMouseDragged {
            scrubbing = true
            timeLabel.stringValue = "\(fmt(target)) / \(fmt(dur))"
            return
        }
        scrubbing = false
        player.seek(target)
        Config.shared.lastTrackPos = target
        lyricsUserScrollUntil = .distantPast   // jump the lyrics to the new place
        updateNowPlayingInfo(elapsed: target)
    }

    @objc func volChanged() {
        player.volume = Float(volSlider.doubleValue)
        if player.isLocal { Config.shared.volume = player.macVolume }   // a speaker's volume is not the Mac's
    }

    // MARK: FM stats for the track in the player

    /// every start shows the playcount / love state (local cache, server when unknown)
    func refreshFmInfo(for t: Track) {
        updateLoveButton(t.loved == true)
        loveButton.isEnabled = FmServer.shared.isEnabled && !t.artist.isEmpty
        guard FmServer.shared.isEnabled, !t.artist.isEmpty else { return }
        let key = trackKey(t)
        Task {
            if let info = await FmServer.shared.info(for: t) {
                self.applyFmStats(key: key, playcount: info.playcount, loved: info.loved)
            }
        }
    }

    @objc func toggleLove() {
        guard let t = nowPlaying else { return }
        loveTrack(t)
    }

    func loveTrack(_ t: Track) {
        let target = !(t.loved ?? false)
        let key = trackKey(t)
        FmServer.shared.setLoved(t, loved: target) { [weak self] ok in
            guard let self else { return }
            guard ok else {
                self.aiStatus.stringValue = "✗ лайк не збережено: вимкнено статистику або немає токена"
                return
            }
            let pc = self.lib.tracks.first { self.trackKey($0) == key }?.playcount ?? t.playcount
            self.applyFmStats(key: key, playcount: pc, loved: target)
        }
    }

    // MARK: now playing (bar + system)

    func showNowPlaying(_ t: Track) {
        nowLabel.title = t.title.isEmpty ? "—" : t.title
        if playbackFailedAt == nil {
            nowArtistLink.text = t.artist
            nowAlbumLink.text = t.album
            nowArtistLink.isEnabled = !t.artist.isEmpty
            nowAlbumLink.isEnabled = !t.artist.isEmpty
            nowDash.isHidden = t.artist.isEmpty || t.album.isEmpty
            var tail = ""
            if let pc = t.playcount, pc > 0 { tail = (t.artist.isEmpty && t.album.isEmpty ? "" : "  ·  ") + "\(pc) прослух." }
            nowSub.stringValue = tail
            nowSub.textColor = .secondaryLabelColor
        }
        window.title = t.title.isEmpty ? "FooFlo Desktop" : t.title
        window.subtitle = t.artist
        updateLoveButton(t.loved == true)
        var info: [String: Any] = [MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0]
        if t.duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = t.duration }
        if !t.title.isEmpty { info[MPMediaItemPropertyTitle] = t.title }
        if !t.artist.isEmpty { info[MPMediaItemPropertyArtist] = t.artist }
        if !t.album.isEmpty { info[MPMediaItemPropertyAlbumTitle] = t.album }
        if let img = nowArtwork { info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: img.size) { _ in img } }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        updateNowPlayingInfo()
    }

    /// keep the system's clock / play state in step (pause, seek, resume)
    func updateNowPlayingInfo(elapsed: TimeInterval? = nil) {
        guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed ?? player.position
        info[MPNowPlayingInfoPropertyPlaybackRate] = player.isPlaying ? 1.0 : 0.0
        if let d = nowPlaying?.duration, d > 0 { info[MPMediaItemPropertyPlaybackDuration] = d }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = player.isPlaying ? .playing : .paused
    }

    /// album art: async extract (AVAsset reads ID3 locally and over the loopback
    /// proxy), shown only if this track is still the current one
    func loadArtwork(for t: Track) {
        artView.image = UI.symbol("music.note", 18, .regular)
        let url = t.url
        // no embedded cover (yet): the artist photo from the FM server stands in for the note
        ArtworkCache.shared.artistPhoto(t.artist) { [weak self] img in
            guard let self, let img, self.nowPlaying?.url == url, self.nowArtwork == nil else { return }
            self.artView.image = img
        }
        ArtworkCache.shared.image(for: url) { [weak self] img in
            guard let self, let img, self.nowPlaying?.url == url else { return }
            self.nowArtwork = img
            self.artView.image = img
            if var info = MPNowPlayingInfoCenter.default().nowPlayingInfo {
                info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
                MPNowPlayingInfoCenter.default().nowPlayingInfo = info
            }
        }
    }

    func wireMediaKeys() {
        let cc = MPRemoteCommandCenter.shared()
        cc.playCommand.addTarget { _ in
            Task { @MainActor in if !self.player.isPlaying { self.togglePlay() } }; return .success
        }
        cc.pauseCommand.addTarget { _ in
            Task { @MainActor in if self.player.isPlaying { self.togglePlay() } }; return .success
        }
        cc.togglePlayPauseCommand.addTarget { _ in Task { @MainActor in self.togglePlay() }; return .success }
        cc.nextTrackCommand.addTarget { _ in Task { @MainActor in self.nextTrack() }; return .success }
        cc.previousTrackCommand.addTarget { _ in Task { @MainActor in self.prevTrack() }; return .success }
        cc.changePlaybackPositionCommand.addTarget { ev in
            let p = (ev as? MPChangePlaybackPositionCommandEvent)?.positionTime ?? 0
            Task { @MainActor in
                self.player.seek(p)
                Config.shared.lastTrackPos = p
                self.updateNowPlayingInfo(elapsed: p)
            }
            return .success
        }
    }
}
