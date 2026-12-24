// Output chooser: the button in the player bar (this Mac / a Home Assistant speaker), its
// menu, the volume slider that follows the current output, and the wiring of Home
// Assistant and the shared settings sync into the app.

import AppKit

extension SettingsSync {
    /// the app's instance: Config as the store, `python3 - --sync` over ssh to the music server
    static let shared: SettingsSync = {
        let s = SettingsSync(
            store: ConfigSettingsStore(),
            transport: { input in
                guard let host = Config.shared.libraryDirs.compactMap({ parseSftp($0)?.host }).first else {
                    throw CastError("немає сервера з музикою")
                }
                return try await Ssh.run(host: host, command: "python3 - --sync", timeout: 30, input: input)
            },
            script: { try Player.bundledScript("settings") })
        return s
    }()
}

extension AppDelegate {

    /// at launch, before the session is restored
    func setupOutputs() {
        player.restoreOutput(Config.shared.outputId)
        player.configureHA()
        outputChanged()
        SettingsSync.shared.onApplied = { [weak self] keys in
            guard let self else { return }
            if keys.contains("ha_url") || keys.contains("ha_token") { self.player.configureHA() }
            if keys.contains("fm_server") || keys.contains("fm_token") {
                self.updateFmStatus()
                Task { await FmServer.shared.flush() }
            }
            SettingsWindow.shared.refreshShared()
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { await self.player.ha.resume() }
                Task { await SettingsSync.shared.syncIfDue(minInterval: 60) }
            }
        }
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await SettingsSync.shared.syncIfDue(minInterval: 0)
        }
    }

    /// where a track lives on the music server, for casting; nil = only on this Mac
    func speakerTrack(for t: Track) -> SpeakerTrack? {
        guard let rp = t.remotePath else { return nil }
        var best: (host: String, root: String)?
        for d in Config.shared.libraryDirs {
            guard let s = parseSftp(d) else { continue }
            var root = s.path
            while root.count > 1, root.hasSuffix("/") { root.removeLast() }
            guard rp == root || rp.hasPrefix(root == "/" ? "/" : root + "/") else { continue }
            if best == nil || root.count > best!.root.count { best = (s.host, root) }
        }
        guard let b = best else { return nil }
        return SpeakerTrack(path: rp, host: b.host, root: b.root,
                            title: t.title.isEmpty ? (rp as NSString).lastPathComponent : t.title,
                            artist: t.artist, album: t.album, duration: t.duration > 0 ? t.duration : nil)
    }

    // MARK: button + slider

    func outputChanged() {
        let local = player.isLocal
        outputButton.image = UI.symbol(local ? "laptopcomputer" : "hifispeaker.fill", 15)
        outputButton.contentTintColor = local ? .labelColor : .controlAccentColor
        var tip = local ? "Де грає: цей Mac" : "Де грає: \(player.outputName)"
        if !local {
            let st = player.ha.status
            switch st.phase {
            case .off: tip += " (Home Assistant не налаштовано)"
            case .unreachable, .authFailed: tip += " (\(st.text ?? "немає зв'язку з Home Assistant"))"
            case .connecting, .online: break
            }
        }
        outputButton.toolTip = tip + "\nКлік — вибрати, де грати"
        syncVolumeSlider()
    }

    /// the slider shows (and sets) the volume of the current output; not while it is dragged
    func syncVolumeSlider() {
        volSlider.isEnabled = player.volumeAvailable
        if volSlider.cell?.isHighlighted == true { return }
        volSlider.doubleValue = Double(player.volume)
    }

    // MARK: menu

    @objc func outputClicked(_ sender: NSButton) {
        Task { await SettingsSync.shared.syncIfDue(minInterval: 10) }
        Task { await player.ha.refreshPlayers() }
        let menu = NSMenu()
        let mac = NSMenuItem(title: "Цей Mac", action: #selector(outputPicked(_:)), keyEquivalent: "")
        mac.target = self
        mac.representedObject = Player.macID
        mac.image = UI.symbol("laptopcomputer", 13)
        mac.state = player.isLocal ? .on : .off
        menu.addItem(mac)

        let ha = player.ha
        let st = ha.status
        menu.addItem(.separator())
        var listed = Set<String>()
        for e in player.speakers {
            listed.insert(e.id)
            let item = NSMenuItem(title: speakerTitle(e), action: #selector(outputPicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = e.id
            item.image = UI.symbol("hifispeaker", 13)
            item.state = player.outputID == e.id ? .on : .off
            item.isEnabled = e.isAvailable
            menu.addItem(item)
        }
        if !player.isLocal, !listed.contains(player.outputID) {   // chosen, but not known right now
            let item = NSMenuItem(title: player.outputName, action: nil, keyEquivalent: "")
            item.image = UI.symbol("hifispeaker", 13)
            item.state = .on
            item.isEnabled = false
            menu.addItem(item)
        }
        switch st.phase {
        case .off:
            let item = NSMenuItem(title: "Налаштувати Home Assistant…", action: #selector(openHomeAssistantSettings),
                                  keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        case .authFailed, .unreachable:
            let info = NSMenuItem(title: st.text ?? "Немає зв'язку з Home Assistant", action: nil, keyEquivalent: "")
            info.isEnabled = false
            menu.addItem(info)
            let item = NSMenuItem(title: "Налаштування Home Assistant…", action: #selector(openHomeAssistantSettings),
                                  keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        case .connecting:
            let info = NSMenuItem(title: "З'єднання з Home Assistant…", action: nil, keyEquivalent: "")
            info.isEnabled = false
            menu.addItem(info)
        case .online:
            if listed.isEmpty {
                let info = NSMenuItem(title: "Колонок у Home Assistant не знайдено", action: nil, keyEquivalent: "")
                info.isEnabled = false
                menu.addItem(info)
            }
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    private func speakerTitle(_ e: HaEntity) -> String {
        switch e.state {
        case "playing", "buffering": return "\(e.name) — грає"
        case "paused": return "\(e.name) — пауза"
        case "unavailable", "unknown": return "\(e.name) — недоступна"
        default: return e.name
        }
    }

    @objc func openHomeAssistantSettings() { SettingsWindow.shared.show(tab: 4) }

    @objc func outputPicked(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        let failed = playbackFailedAt
        player.selectOutput(id, name: id == Player.macID ? nil : player.ha.mediaPlayers[id]?.name,
                            at: failed, playing: failed == nil ? nil : false)
        // a duration learnt on the old output is not the new one's
        if var np = nowPlaying, let d = player.durationLookup?(np), np.duration != d {
            np.duration = d
            nowPlaying = np
        }
        if failed != nil, let t = nowPlaying {
            playbackFailedAt = nil
            showNowPlaying(t)
        }
        outputChanged()
        updatePlayButton()
        updateNowPlayingInfo()
    }
}
