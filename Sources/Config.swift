// Config — imports the Python app's config.json on first run, then owns its
// own settings in UserDefaults.

import Foundation

@MainActor
final class Config {
    static let shared = Config()
    private let d = UserDefaults.standard
    private let pythonPath = ("~/dev/foobar-qt/config.json" as NSString).expandingTildeInPath

    private init() { bootstrap() }

    private func bootstrap() {
        guard d.object(forKey: "cfg.imported") == nil else { return }
        if let data = try? Data(contentsOf: URL(fileURLWithPath: pythonPath)),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for k in ["library_dirs", "volume",
                      "lyrics_genius_token", "rndOrder"] {
                if let v = obj[k] { d.set(v, forKey: "cfg.\(k)") }
            }
        }
        d.set(true, forKey: "cfg.imported")
    }

    var libraryDirs: [String] {
        get { d.stringArray(forKey: "cfg.library_dirs") ?? [] }
        set { d.set(newValue, forKey: "cfg.library_dirs") }
    }
    var volume: Float {
        get { d.object(forKey: "cfg.volume") as? Float ?? 1.0 }
        set { d.set(newValue, forKey: "cfg.volume") }
    }
    /// FM server (own scrobble/stats service)
    var fmServer: String {
        get { d.string(forKey: "cfg.fm_server") ?? FmServer.defaultBase }
        set { d.set(newValue, forKey: "cfg.fm_server") }
    }
    var fmToken: String {
        get { d.string(forKey: "cfg.fm_token") ?? "" }
        set { d.set(newValue, forKey: "cfg.fm_token") }
    }
    var fmEnabled: Bool {
        get { d.object(forKey: "cfg.fm_enabled") as? Bool ?? true }
        set { d.set(newValue, forKey: "cfg.fm_enabled") }
    }
    /// Home Assistant (speakers): address and long-lived token; shared with the phone
    var haURL: String {
        get { d.string(forKey: "cfg.ha_url") ?? "" }
        set { d.set(newValue, forKey: "cfg.ha_url") }
    }
    var haToken: String {
        get { d.string(forKey: "cfg.ha_token") ?? "" }
        set { d.set(newValue, forKey: "cfg.ha_token") }
    }
    /// where sound comes out: "mac" or a media_player entity id (remembered across restarts)
    var outputId: String {
        get { d.string(forKey: "cfg.output_id") ?? "mac" }
        set { d.set(newValue, forKey: "cfg.output_id") }
    }
    /// the speaker's name as last seen, to show before Home Assistant answers
    var outputName: String {
        get { d.string(forKey: "cfg.output_name") ?? "" }
        set { d.set(newValue, forKey: "cfg.output_name") }
    }
    /// random stable id of this installation (8 hex), put into cast URLs as `?by=`
    var deviceId: String {
        if let v = d.string(forKey: "cfg.device_id"), v.count == 8 { return v }
        let v = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8))
        d.set(v, forKey: "cfg.device_id")
        return v
    }

    // MARK: shared settings (see SettingsSync): values + the time the user last changed them
    func syncValue(_ key: String) -> String {
        switch key {
        case "ha_url": return haURL
        case "ha_token": return haToken
        case "fm_server": return d.string(forKey: "cfg.fm_server") ?? ""   // raw: no default
        case "fm_token": return fmToken
        case "genius_token": return geniusToken
        default: return ""
        }
    }
    func setSyncValue(_ key: String, _ v: String) {
        switch key {
        case "ha_url": haURL = v
        case "ha_token": haToken = v
        case "fm_server": if v.isEmpty { d.removeObject(forKey: "cfg.fm_server") } else { fmServer = v }
        case "fm_token": fmToken = v
        case "genius_token": geniusToken = v
        default: break
        }
    }
    func syncStamp(_ key: String) -> Double { d.object(forKey: "cfg.sync_t.\(key)") as? Double ?? 0 }
    func setSyncStamp(_ key: String, _ t: Double) { d.set(t, forKey: "cfg.sync_t.\(key)") }

    /// "Підключити телефон": SSH address/port/user/root as the phone sees them
    var phoneHost: String {
        get { d.string(forKey: "cfg.phone_host") ?? "" }
        set { d.set(newValue, forKey: "cfg.phone_host") }
    }
    var phonePort: Int {
        get { d.object(forKey: "cfg.phone_port") as? Int ?? 0 }
        set { d.set(newValue, forKey: "cfg.phone_port") }
    }
    var phoneUser: String {
        get { d.string(forKey: "cfg.phone_user") ?? "" }
        set { d.set(newValue, forKey: "cfg.phone_user") }
    }
    var phoneRoot: String {
        get { d.string(forKey: "cfg.phone_root") ?? "" }
        set { d.set(newValue, forKey: "cfg.phone_root") }
    }
    var geniusToken: String {
        get { d.string(forKey: "cfg.lyrics_genius_token") ?? "" }
        set { d.set(newValue, forKey: "cfg.lyrics_genius_token") }
    }
    /// path to the `claude` CLI for the lyrics assistant (empty = auto-detect)
    var aiClaudePath: String {
        get { d.string(forKey: "cfg.ai_claude_path") ?? "" }
        set { d.set(newValue, forKey: "cfg.ai_claude_path") }
    }
    /// model for `claude --model` (empty = sonnet)
    var aiModel: String {
        get { let m = d.string(forKey: "cfg.ai_model") ?? ""; return m.isEmpty ? "sonnet" : m }
        set { d.set(newValue, forKey: "cfg.ai_model") }
    }
    /// open AI panel under the lyrics: "interpretation" | "translation" | "chat" | "" (closed)
    var aiMode: String {
        get { d.string(forKey: "cfg.ai_mode") ?? "" }
        set { d.set(newValue, forKey: "cfg.ai_mode") }
    }
    /// AI panel next to the lyrics (true) or under them (false) — per mode
    func aiSideBySide(_ mode: String) -> Bool { d.bool(forKey: "cfg.ai_side_\(mode)") }
    func setAiSideBySide(_ mode: String, _ v: Bool) { d.set(v, forKey: "cfg.ai_side_\(mode)") }
    /// width of the AI panel when it sits next to the lyrics (0 = half)
    var aiPanelWidth: Double {
        get { d.object(forKey: "cfg.ai_panel_w") as? Double ?? 0 }
        set { d.set(newValue, forKey: "cfg.ai_panel_w") }
    }
    /// height of the AI panel (splitter under the lyrics)
    var aiPanelHeight: Double {
        get { d.object(forKey: "cfg.ai_panel_h") as? Double ?? 240 }
        set { d.set(newValue, forKey: "cfg.ai_panel_h") }
    }
    var lyricsEnabled: Bool {
        get { d.object(forKey: "cfg.lyrics_enabled") as? Bool ?? false }
        set { d.set(newValue, forKey: "cfg.lyrics_enabled") }
    }
    var shuffle: Bool {
        get { d.bool(forKey: "cfg.rndOrder") }
        set { d.set(newValue, forKey: "cfg.rndOrder") }
    }
    /// folder group headers in the playlist table (always shown regardless
    /// of column sort; groups themselves are ordered by full path)
    var showGroups: Bool {
        get { d.object(forKey: "cfg.show_groups") as? Bool ?? true }
        set { d.set(newValue, forKey: "cfg.show_groups") }
    }
    /// keep the folder groups even when the list is sorted by a column
    /// (default: groups only in file order, where they make sense)
    var keepGroupsWhenSorted: Bool {
        get { d.bool(forKey: "cfg.keep_groups_sorted") }
        set { d.set(newValue, forKey: "cfg.keep_groups_sorted") }
    }
    /// "off" | "once" (stop after current, then clear) | "always" (stop after every track)
    var stopAfterMode: String {
        get { d.string(forKey: "cfg.stop_after_mode") ?? "off" }
        set { d.set(newValue, forKey: "cfg.stop_after_mode") }
    }

    // MARK: session state (restored on next launch)
    var sortKey: String? {
        get { d.string(forKey: "cfg.sort_key") }
        set { d.set(newValue, forKey: "cfg.sort_key") }
    }
    var sortAsc: Bool {
        get { d.object(forKey: "cfg.sort_asc") as? Bool ?? true }
        set { d.set(newValue, forKey: "cfg.sort_asc") }
    }
    var splitPos0: Double {
        get { d.object(forKey: "cfg.split0") as? Double ?? 0 }
        set { d.set(newValue, forKey: "cfg.split0") }
    }
    var splitPos1: Double {
        get { d.object(forKey: "cfg.split1") as? Double ?? 0 }
        set { d.set(newValue, forKey: "cfg.split1") }
    }
    /// side pane widths (the playlist takes the rest) + sidebar visibility
    var treeWidth: Double {
        get { d.object(forKey: "cfg.tree_w") as? Double ?? (splitPos0 > 120 ? splitPos0 : 240) }
        set { d.set(newValue, forKey: "cfg.tree_w") }
    }
    var lyricsWidth: Double {
        get { d.object(forKey: "cfg.lyrics_w") as? Double ?? 460 }
        set { d.set(newValue, forKey: "cfg.lyrics_w") }
    }
    var treeVisible: Bool {
        get { d.object(forKey: "cfg.tree_visible") as? Bool ?? true }
        set { d.set(newValue, forKey: "cfg.tree_visible") }
    }
    /// was the player playing when the app went away (→ resume on launch)
    var wasPlaying: Bool {
        get { d.bool(forKey: "cfg.was_playing") }
        set { d.set(newValue, forKey: "cfg.was_playing") }
    }
    var searchText: String {
        get { d.string(forKey: "cfg.search_text") ?? "" }
        set { d.set(newValue, forKey: "cfg.search_text") }
    }
    var lastTrackKey: String {
        get { d.string(forKey: "cfg.last_track") ?? "" }
        set { d.set(newValue, forKey: "cfg.last_track") }
    }
    var lastTrackPos: Double {
        get { d.object(forKey: "cfg.last_pos") as? Double ?? 0 }
        set { d.set(newValue, forKey: "cfg.last_pos") }
    }
    var folderFilterPath: String {
        get { d.string(forKey: "cfg.folder_filter") ?? "" }
        set { d.set(newValue, forKey: "cfg.folder_filter") }
    }
    var treeFilterText: String {
        get { d.string(forKey: "cfg.tree_filter") ?? "" }
        set { d.set(newValue, forKey: "cfg.tree_filter") }
    }
    var treeExpanded: [String] {
        get { d.stringArray(forKey: "cfg.tree_expanded") ?? [] }
        set { d.set(newValue, forKey: "cfg.tree_expanded") }
    }
    var playlistScrollY: Double {
        get { d.object(forKey: "cfg.play_scroll_y") as? Double ?? 0 }
        set { d.set(newValue, forKey: "cfg.play_scroll_y") }
    }
    var selectedTrackKey: String {
        get { d.string(forKey: "cfg.selected_key") ?? "" }
        set { d.set(newValue, forKey: "cfg.selected_key") }
    }
    /// playback queue (track keys, in order) — survives restarts
    var queueKeys: [String] {
        get { d.stringArray(forKey: "cfg.queue_keys") ?? [] }
        set { d.set(newValue, forKey: "cfg.queue_keys") }
    }
}

/// SettingsSync's view of Config
@MainActor
final class ConfigSettingsStore: SettingsStore {
    func value(_ key: String) -> String { Config.shared.syncValue(key) }
    func setValue(_ key: String, _ v: String) { Config.shared.setSyncValue(key, v) }
    func stamp(_ key: String) -> Double { Config.shared.syncStamp(key) }
    func setStamp(_ key: String, _ t: Double) { Config.shared.setSyncStamp(key, t) }
}
