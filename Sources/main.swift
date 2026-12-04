// FooBar Swift — native macOS music player.
// AppKit + AVPlayer + MediaPlayer; SFTP via ssh + loopback HTTP proxy.

import AppKit
import AVFoundation
import MediaPlayer

final class FolderNode {
    let name: String
    let path: String
    private(set) var children: [FolderNode] = []
    private var index: [String: FolderNode] = [:]
    var icon = "folder"
    init(name: String, path: String, icon: String = "folder") { self.name = name; self.path = path; self.icon = icon }
    func child(_ n: String, _ p: String) -> FolderNode {
        if let c = index[n] { return c }
        let c = FolderNode(name: n, path: p)
        index[n] = c
        children.append(c)
        return c
    }
    var sortedChildren: [FolderNode] {
        children.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSSearchFieldDelegate {
    static weak var shared: AppDelegate?

    let lib = Library()
    let player = Player()
    var filtered: [Track] = []
    var queueIndex = -1

    enum RowItem { case header(String); case track(Int) }   // Int = index in filtered
    var rows: [RowItem] = []
    var sortKey: String? = nil
    var sortAsc = true

    // UI
    var window: NSWindow!
    var table: NSTableView!
    var search: NSSearchField!
    var nowLabel: NSButton!
    var seekSlider: NSSlider!
    var volSlider: NSSlider!
    var timeLabel: NSTextField!
    var playButton: NSButton!
    var loveButton: NSButton!
    var orderPopup: NSPopUpButton!
    var stopOnceButton: NSButton!
    var randomButton: NSButton!
    var lyricsButton: NSButton!
    var sshButton: NSButton!
    var fmButton: NSButton!
    var nowSub: NSTextField!
    var artView: NSImageView!
    var treePane: NSView!
    var treeVisible = true
    var nowPlaying: Track?            // the track in the player (source of truth, not a row index)
    var aiSeg: NSSegmentedControl!
    var searchItem: NSSearchToolbarItem!
    var lyricsToolbarItem: NSToolbarItem?
    var treeToolbarItem: NSToolbarItem?
    var treeMenuItem: NSMenuItem?
    var lyricsActive: NSRange?        // highlighted line (temporary attributes → no reflow)
    var transActive: NSRange?
    var lyricsUserScrollUntil = Date.distantPast   // auto-follow pauses while the user scrolls
    var layoutApplying = false
    var sessionRestored = false
    var sessionReady = false          // restore finished → state may be saved again
    var sessionTimer: Timer?
    var lastPosSave = Date.distantPast
    var toolbarItems: [NSToolbarItem.Identifier: NSToolbarItem] = [:]
    var termSource: DispatchSourceSignal?
    var terminating = false
    var treeMinWidth: NSLayoutConstraint?
    var treeRestoring = false
    var playbackFailedAt: TimeInterval?   // the stream died at this position
    var nowAnnounced = false              // "now playing" sent to Last.fm for this track
    var nowArtwork: NSImage?
    var pillWidths: [ObjectIdentifier: NSLayoutConstraint] = [:]
    var lyricsText: NSTextView!
    var lyricsHeader: NSTextField!
    var lyricsScroll: NSScrollView!
    var playlistScroll: NSScrollView!
    var lyricsPane: NSView?
    let queue = QueueController()
    var lyricsMinWidth: NSLayoutConstraint?
    var aiInput: NSTextField!
    var aiAnswer: NSTextView!
    var aiAnswerScroll: NSScrollView!
    var aiStatus: NSTextField!
    var aiGenButton: NSButton!
    var aiClearButton: NSButton!
    var aiSplit: NSSplitView!
    var aiBox: NSStackView!
    var aiBoxMinHeight: NSLayoutConstraint?
    var aiBoxMinWidth: NSLayoutConstraint?
    var aiLyricsMinWidth: NSLayoutConstraint?
    var aiLayoutButton: NSButton!
    var aiTransLines = 0          // translation lines aligned 1:1 with the lyric lines
    var wordPopover: NSPopover?   // word click in the lyrics → its translation
    var wordPopLabel: NSTextField?
    var wordPopRange: NSRange?
    var wordPopWord = ""
    var wordsDict: (src: String, dict: [String: String]) = ("", [:])   // parsed glossary of aiSong
    var lyricsSplit: NSSplitView!
    var outline: NSOutlineView!
    var treeRoots: [FolderNode] = []
    var treeSearch: NSSearchField!
    var treeQuery = ""
    var treeDisplayRoots: [FolderNode] = []
    var displayRoots: [FolderNode] { treeQuery.isEmpty ? treeRoots : treeDisplayRoots }
    var folderFilter: String?   // dir path set by tree click; nil = all (tree itself shows which)
    var isReady = false
    var currentPlayingPath: String?
    var currentPlayingKey: String?
    var lyricsVisible = false
    var scrubbing = false

    // state
    var currentLyrics: LyricsResult?
    var lastLyricsIdx = -1
    var lyricsReqSeq = 0
    var lastScrobbledPath: String?
    var playStartTime: Date?
    var playedSeconds: TimeInterval = 0


    func applicationDidFinishLaunching(_ note: Notification) { launch() }

    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ n: Notification) { quitCleanup() }

    // MARK: menu

    func buildMenu() {
        let main = NSMenu()
        let appItem = main.addItem(withTitle: "FooBar Swift", action: nil, keyEquivalent: "")
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Налаштування…", action: #selector(openSettings),
                        keyEquivalent: ",")
        appMenu.addItem(withTitle: "Рескан бібліотеки", action: #selector(rescan), keyEquivalent: "r")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Вийти", action: #selector(NSApplication.terminate(_:)),
                        keyEquivalent: "q")
        appItem.submenu = appMenu

        // playlist/playback menu: ⌘E works from any focus (context-menu key
        // equivalents don't register globally; menu-bar ones do)
        let plItem = main.addItem(withTitle: "Плейлист", action: nil, keyEquivalent: "")
        let pl = NSMenu(title: "Плейлист")
        pl.addItem(withTitle: "Редагувати теги…", action: #selector(editTagsFromMenu), keyEquivalent: "e")
        pl.addItem(withTitle: "Додати в чергу", action: #selector(addToQueue), keyEquivalent: "q")
        pl.item(at: pl.items.count - 1)?.keyEquivalentModifierMask = [.control]
        pl.addItem(withTitle: "Властивості файлу", action: #selector(showProperties), keyEquivalent: "")
        pl.addItem(withTitle: "Лайкнути / зняти лайк", action: #selector(loveFromMenu), keyEquivalent: "")
        pl.addItem(.separator())
        pl.addItem(withTitle: "Наступний трек", action: #selector(nextTrack), keyEquivalent: "")
        pl.item(at: pl.items.count - 1)?.keyEquivalentModifierMask = [.control]
        pl.addItem(withTitle: "Попередній трек", action: #selector(prevTrack), keyEquivalent: "")
        pl.item(at: pl.items.count - 1)?.keyEquivalentModifierMask = [.control]
        plItem.submenu = pl

        let editItem = main.addItem(withTitle: "Правка", action: nil, keyEquivalent: "")
        let edit = NSMenu(title: "Правка")
        // standard text-editing items: without them ⌘V/⌘X/⌘Z never reach text fields
        edit.addItem(withTitle: "Скасувати", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Повторити", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        for (t, sel, k) in [("Вирізати", #selector(NSText.cut(_:)), "x"),
                            ("Копіювати", #selector(NSText.copy(_:)), "c"),
                            ("Вставити", #selector(NSText.paste(_:)), "v"),
                            ("Виділити все", #selector(NSResponder.selectAll(_:)), "a")] {
            edit.addItem(withTitle: t, action: sel, keyEquivalent: k)
        }
        editItem.submenu = edit

        let viewItem = main.addItem(withTitle: "Вигляд", action: nil, keyEquivalent: "")
        let view = NSMenu(title: "Вигляд")
        lyricsMenuItem = view.addItem(withTitle: "Тексти пісень", action: #selector(toggleLyrics), keyEquivalent: "l")
        treeMenuItem = view.addItem(withTitle: "Бібліотека (бічна панель)", action: #selector(toggleTree), keyEquivalent: "b")
        viewItem.submenu = view

        NSApp.mainMenu = main
    }

    @objc func openSettings() { SettingsWindow.shared.show(tab: 0) }
    @objc func rescan() { lib.scan() }

    var treeMenu: NSMenu?
    var treeRescanItem: NSMenuItem?
    var treeMenuNode: FolderNode?

    @objc func rescanTreeFolder() {
        if let n = treeMenuNode, !treeRoots.contains(where: { $0.path == n.path }) {
            lib.rescanFolder(path: n.path)
        } else {
            lib.scan()
        }
    }
    @objc func toggleLyrics() { setLyricsVisible(!lyricsVisible) }


    var lyricsMenuItem: NSMenuItem?



    // MARK: last.fm

    // background: fill playcount/loved for the whole library, 1 track per ~1.1s,
    // results live in the SQLite cache so this runs once a week per track
    // MARK: Last.fm import (playcounts + loved) — background, cancellable, progress
    static let fmImportProgress = Notification.Name("FmImportProgress")
    var importRunning = false
    var importCancel = false
    private var importSeq = 0

    func publishImport(done: Int, total: Int, finished: Bool) {
        NotificationCenter.default.post(name: Self.fmImportProgress, object: nil,
            userInfo: ["done": done, "total": total, "finished": finished,
                       "cancelled": importCancel])
    }

    func startFullImport() {
        importSeq += 1
        let seq = importSeq
        importCancel = false
        guard LastFM.shared.isEnabled else { return }
        importRunning = true
        publishImport(done: 0, total: 0, finished: false)
        Task { @MainActor in
            await LastFM.shared.login()
            await self.runImport(seq: seq, force: true)
        }
    }

    @MainActor
    func runImport(seq: Int, force: Bool) async {
        let targets = lib.tracks.indices.filter {
            !lib.tracks[$0].artist.isEmpty
                && (force || FmCache.shared.needsLookup(artist: lib.tracks[$0].artist,
                                                        title: lib.tracks[$0].title))
        }
        let total = targets.count
        var done = 0
        var fails = 0
        publishImport(done: 0, total: total, finished: false)
        for i in targets {
            guard seq == importSeq, !importCancel else { break }
            if let info = await LastFM.shared.info(for: lib.tracks[i], force: force) {
                lib.updateStats(at: i, playcount: info.playcount, loved: info.loved)
                fails = 0
            } else {
                fails += 1
            }
            done += 1
            if done % 15 == 0 {
                publishImport(done: done, total: total, finished: false)
                applyFilter()
            }
            // rate-limit / network trouble → back off instead of hammering
            // the key itself is refused → every further call fails; stop instead
            // of hammering (and never mark tracks "unknown" because of it)
            if let kp = LastFM.shared.keyProblem {
                print("fm backfill stopped: \(kp)")
                break
            }
            if fails >= 3 {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                fails = 0
            }
            try? await Task.sleep(nanoseconds: 1_100_000_000)
        }
        applyFilter()
        if seq == importSeq { importRunning = false }
        publishImport(done: done, total: total,
                      finished: seq == importSeq && !importCancel)
    }

    func startBackfill() {
        importSeq += 1
        let seq = importSeq
        importCancel = false
        guard LastFM.shared.isEnabled else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 5_000_000_000)   // let the scan settle
            guard seq == self.importSeq else { return }
            self.importRunning = true
            self.publishImport(done: 0, total: 0, finished: false)
            await LastFM.shared.login()
            await self.runImport(seq: seq, force: false)
        }
    }
    func scrobbleIfNeeded() {
        guard let t = currentTrack(), let start = playStartTime,
              t.duration > 0, playedSeconds >= min(t.duration * 0.5, 240),
              lastScrobbledPath != trackKey(t) else { return }
        lastScrobbledPath = trackKey(t)
        // local +1 immediately (server value catches up on next relookup) AND
        // reflect it in the visible table right away
        let newPc = (FmCache.shared.peek(artist: t.artist, title: t.title) ?? 0) + 1
        FmCache.shared.set(artist: t.artist, title: t.title, playcount: newPc, loved: nil)
        for i in lib.tracks.indices where trackKey(lib.tracks[i]) == trackKey(t) {
            lib.updateStats(at: i, playcount: newPc, loved: lib.tracks[i].loved)
        }
        for i in filtered.indices where trackKey(filtered[i]) == trackKey(t) {
            filtered[i].playcount = newPc
        }
        reloadTableKeepingSelection()
        LastFM.shared.scrobble(artist: t.artist, title: t.title, album: t.album, start: start)
    }


    // MARK: context menu / F2 — tags, properties, love

    var ctxEditItem: NSMenuItem?
    var ctxQueueItem: NSMenuItem?
    var ctxPropsItem: NSMenuItem?
    var ctxLoveItem: NSMenuItem?
    var ctxDeleteItem: NSMenuItem?
    var ctxRenameItem: NSMenuItem?
    var treeRenameItem: NSMenuItem?
    var treeDeleteItem: NSMenuItem?
    var headerMenu: NSMenu?
    var groupsHdrItem: NSMenuItem?

    /// single-quote a path for remote shell
    func shellq(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// host of a remote path (nil = local file)
    func host(for remotePath: String?) -> String? {
        guard let rp = remotePath else { return nil }
        for d in lib.dirs {
            if let r = parseSftp(d), rp == r.path || rp.hasPrefix(r.path + "/") { return r.host }
        }
        return nil
    }

    func confirmDelete(_ text: String) -> Bool {
        let a = NSAlert()
        a.messageText = "Видалити?"
        a.informativeText = text
        a.addButton(withTitle: "Видалити")
        a.addButton(withTitle: "Скасувати")
        a.alertStyle = .warning
        return a.runModal() == .alertFirstButtonReturn
    }

    func errorAlert(_ text: String) {
        let a = NSAlert()
        a.messageText = "Не вдалось видалити"
        a.informativeText = text
        a.runModal()
    }

    @objc func deleteFileFromMenu() {
        guard let t = ctxTrack() else { return }
        let path = t.fullPath
        let dir = t.dirPath
        guard confirmDelete("\(t.artist) — \(t.title)\n\(path)") else { return }
        // stop playback if we are about to delete what's playing
        if currentPlayingKey == trackKey(t), player.isPlaying { player.toggle() }
        let h = host(for: t.remotePath)
        Task {
            do {
                if let h { _ = try await Ssh.run(host: h, command: "rm -f -- \(shellq(path))") }
                else { try FileManager.default.removeItem(atPath: path) }
                lib.rescanFolder(path: dir)   // instant refresh of list + tree
            } catch { errorAlert("\(path)\n\(error.localizedDescription)") }
        }
    }

    @objc func deleteFolderFromTree() {
        guard let n = treeMenuNode, !treeRoots.contains(where: { $0.path == n.path }) else { return }
        let prefix = n.path + "/"
        let count = lib.tracks.filter { $0.dirPath == n.path || $0.dirPath.hasPrefix(prefix) }.count
        guard confirmDelete("папку «\(n.name)» і весь вміст (\(count) треків)\n\(n.path)") else { return }
        if let cur = currentTrack(), cur.dirPath == n.path || cur.dirPath.hasPrefix(prefix),
           player.isPlaying { player.toggle() }
        let h = host(for: lib.tracks.first(where: { $0.dirPath == n.path || $0.dirPath.hasPrefix(prefix) })?.remotePath)
            ?? lib.dirs.compactMap { parseSftp($0) }.first { n.path == $0.path || n.path.hasPrefix($0.path + "/") }?.host
        let parent = (n.path as NSString).deletingLastPathComponent
        Task {
            do {
                if let h { _ = try await Ssh.run(host: h, command: "rm -rf -- \(shellq(n.path))") }
                else { try FileManager.default.removeItem(atPath: n.path) }
                lib.rescanFolder(path: parent)   // instant refresh of list + tree
            } catch { errorAlert("\(n.path)\n\(error.localizedDescription)") }
        }
    }

    // MARK: rename file / folder

    /// ask for a new name (nil = cancelled or unchanged)
    func askName(title: String, current: String) -> String? {
        let a = NSAlert()
        a.messageText = title
        a.addButton(withTitle: "Перейменувати")
        a.addButton(withTitle: "Скасувати")
        let f = NSTextField(string: current)
        f.frame = NSRect(x: 0, y: 0, width: 420, height: 24)
        a.accessoryView = f
        a.window.initialFirstResponder = f
        guard a.runModal() == .alertFirstButtonReturn else { return nil }
        let n = f.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, n != current else { return nil }
        guard !n.contains("/"), n != ".", n != ".." else {
            renameError("Назва не може містити «/»."); return nil
        }
        return n
    }

    func renameError(_ text: String) {
        let a = NSAlert()
        a.messageText = "Не вдалось перейменувати"
        a.informativeText = text
        a.runModal()
    }

    /// move old → new on the server or locally; never overwrites an existing item
    func movePath(_ old: String, to new: String, host: String?) async throws {
        if let host {
            let out = try await Ssh.run(host: host,
                command: "if [ -e \(shellq(new)) ]; then echo EXISTS; else mv -- \(shellq(old)) \(shellq(new)) && echo OK; fi")
            if out.contains("EXISTS") { throw Ssh.SshError.failed("«\((new as NSString).lastPathComponent)» уже існує") }
            guard out.contains("OK") else { throw Ssh.SshError.failed("сервер не підтвердив перейменування") }
        } else {
            guard !FileManager.default.fileExists(atPath: new) else {
                throw Ssh.SshError.failed("«\((new as NSString).lastPathComponent)» уже існує")
            }
            try FileManager.default.moveItem(atPath: old, toPath: new)
        }
    }

    /// everything that remembers a path follows the rename (player, queue, session)
    func pathsRenamed(from old: String, to new: String) {
        func map(_ p: String) -> String {
            if p == old { return new }
            if p.hasPrefix(old + "/") { return new + p.dropFirst(old.count) }
            return p
        }
        func mapTrack(_ t: Track) -> Track {
            var t = t
            if let rp = t.remotePath { t.remotePath = map(rp) }
            else if t.url.isFileURL { t.url = URL(fileURLWithPath: map(t.url.path)) }
            return t
        }
        if let k = currentPlayingKey { currentPlayingKey = map(k) }
        if let p = currentPlayingPath { currentPlayingPath = map(p) }
        if let np = nowPlaying { nowPlaying = mapTrack(np) }   // remote: the open stream keeps playing
        if let ff = folderFilter { folderFilter = map(ff); Config.shared.folderFilterPath = map(ff) }
        let c = Config.shared
        c.lastTrackKey = map(c.lastTrackKey)
        c.selectedTrackKey = map(c.selectedTrackKey)
        c.treeExpanded = (treeQuery.isEmpty ? expandedTreePaths() : c.treeExpanded).map(map)
        if !queue.items.isEmpty {
            queue.set(queue.items.map(mapTrack))
            c.queueKeys = queue.items.map(trackKey)
        }
    }

    @objc func renameFileFromMenu() {
        guard let t = ctxTrack() else { return }
        let old = t.fullPath
        let dir = t.dirPath
        let oldName = (old as NSString).lastPathComponent
        let ext = (oldName as NSString).pathExtension
        guard var name = askName(title: "Нова назва файлу", current: oldName) else { return }
        // the extension stays even if it was left out
        if !ext.isEmpty, (name as NSString).pathExtension.lowercased() != ext.lowercased() { name += "." + ext }
        let new = dir + "/" + name
        let h = host(for: t.remotePath)
        Task {
            do {
                try await movePath(old, to: new, host: h)
                pathsRenamed(from: old, to: new)
                lib.rescanFolder(path: dir)
            } catch { renameError("\(old)\n\(error.localizedDescription)") }
        }
    }

    @objc func renameFolderFromTree() {
        guard let n = treeMenuNode, !treeRoots.contains(where: { $0.path == n.path }) else { return }
        let old = n.path
        let parent = (old as NSString).deletingLastPathComponent
        guard let name = askName(title: "Нова назва папки", current: (old as NSString).lastPathComponent) else { return }
        let new = parent + "/" + name
        let h = lib.dirs.compactMap { parseSftp($0) }.first { old.hasPrefix($0.path + "/") }?.host
        Task {
            do {
                try await movePath(old, to: new, host: h)
                pathsRenamed(from: old, to: new)
                lib.rescanFolder(path: parent)
            } catch { renameError("\(old)\n\(error.localizedDescription)") }
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === headerMenu { buildHeaderMenu(menu); return }
        if menu === treeMenu {
            let row = outline.clickedRow
            treeMenuNode = row >= 0 ? outline.item(atRow: row) as? FolderNode : nil
            if let n = treeMenuNode, !treeRoots.contains(where: { $0.path == n.path }) {
                treeRescanItem?.title = "Рескан папки: \(n.name)"
                treeDeleteItem?.isEnabled = true
                treeRenameItem?.isEnabled = true
            } else {
                treeRescanItem?.title = "Рескан бібліотеки"
                treeDeleteItem?.isEnabled = false   // library root: not deletable
                treeRenameItem?.isEnabled = false
            }
            return
        }
        let has = ctxTrack() != nil
        ctxEditItem?.isEnabled = has
        ctxQueueItem?.isEnabled = has
        ctxPropsItem?.isEnabled = has
        ctxLoveItem?.isEnabled = has && LastFM.shared.isEnabled
        ctxDeleteItem?.isEnabled = has
        ctxRenameItem?.isEnabled = has
    }

    func ctxTrack() -> Track? {
        let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
        guard let fi = filteredIndex(forRow: row) else { return nil }
        return filtered[fi]
    }

    func ctxTrackRow() -> Int? {
        let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
        return filteredIndex(forRow: row)
    }

    @objc func editTagsFromMenu() { editTagsSelected() }

    func editTagsSelected() {
        print("editTags: selectedRow=\(table.selectedRow) clickedRow=\(table.clickedRow)")
        guard let t = ctxTrack() else { print("editTags: no ctx track"); return }
        let ext = (t.remotePath ?? t.url.path).lowercased()
        guard ext.hasSuffix(".mp3") || ext.hasSuffix(".flac") else {
            let a = NSAlert()
            a.messageText = "Редагування тегів поки що лише для MP3/FLAC"
            a.informativeText = "Write-back підключено для .mp3 (ID3v2.3) та .flac (Vorbis comments); інші формати — в плані."
            a.runModal()
            return
        }
        TagEditorWindow.shared.edit(track: t)
    }

    /// After a successful tag write: reflect the new tags in the library, the
    /// table and the now-playing UI; keep the queue pointing at the same file
    /// even if the edit re-sorted the list. Returns the updated track.
    @discardableResult
    func tagsSaved(original t: Track, values v: TagValues) -> Track? {
        let key = trackKey(t)
        let playingKey = currentPlayingKey ?? currentTrack().map(trackKey)
        var updated: Track?
        for i in lib.tracks.indices where trackKey(lib.tracks[i]) == key {
            lib.updateTags(at: i, artist: v.artist, title: v.title, album: v.album,
                           lyrics: v.lyrics.isEmpty ? nil : v.lyrics)
            // stats belonged to the old name; show what the cache knows for the new one
            let c = FmCache.shared.get(artist: v.artist, title: v.title)
            lib.updateStats(at: i, playcount: c?.playcount, loved: c?.loved)
            updated = lib.tracks[i]
        }
        lib.saveSnapshot()
        if let u = updated { queue.update(key: key, keyOf: trackKey, with: u) }
        let selKey = filteredIndex(forRow: table.selectedRow).map { trackKey(filtered[$0]) }
        applyFilter()
        if let pk = playingKey, pk == key, let u = updated {
            var np = u
            if let old = nowPlaying { np.url = old.url; if np.duration <= 0 { np.duration = old.duration } }
            nowPlaying = np
            showNowPlaying(np)
        }
        if let sk = selKey, let fi = filtered.firstIndex(where: { trackKey($0) == sk }),
           let r = row(forFilteredIndex: fi) {
            table.selectRowIndexes(IndexSet(integer: r), byExtendingSelection: false)
        }
        return updated
    }

    /// push Last.fm stats for one file into library, table and now-playing UI
    func applyFmStats(key: String, playcount: Int?, loved: Bool?) {
        for i in lib.tracks.indices where trackKey(lib.tracks[i]) == key {
            lib.updateStats(at: i, playcount: playcount, loved: loved)
        }
        for i in filtered.indices where trackKey(filtered[i]) == key {
            filtered[i].playcount = playcount
            filtered[i].loved = loved
        }
        if key == currentPlayingKey, var np = nowPlaying {
            np.playcount = playcount; np.loved = loved
            nowPlaying = np
            showNowPlaying(np)
        }
        reloadTableKeepingSelection()
    }

    /// Force a Last.fm track.getInfo for the (renamed) track and push the
    /// playcount/love into the cache, library, table and now-playing state.
    func refreshFmStats(for t: Track, completion: @escaping @MainActor ((playcount: Int, loved: Bool)?) -> Void) {
        guard LastFM.shared.isEnabled, !t.artist.isEmpty else { completion(nil); return }
        let key = trackKey(t)
        Task { @MainActor in
            await LastFM.shared.login()
            let info = await LastFM.shared.info(for: t, force: true)
            if let info { applyFmStats(key: key, playcount: info.playcount, loved: info.loved) }
            // the playing track was renamed → tell Last.fm what's really playing
            if let cur = currentTrack(), trackKey(cur) == key, player.isPlaying {
                LastFM.shared.updateNowPlaying(artist: cur.artist, title: cur.title)
            }
            completion(info)
        }
    }

    // MARK: queue

    @objc func addToQueue() {
        // all selected rows; a right-clicked row outside the selection wins
        var picked: [Track] = []
        if table.clickedRow >= 0, !table.selectedRowIndexes.contains(table.clickedRow) {
            if let t = ctxTrack() { picked = [t] }
        } else {
            picked = table.selectedRowIndexes.compactMap { filteredIndex(forRow: $0) }.map { filtered[$0] }
        }
        guard !picked.isEmpty else { return }
        queue.add(picked, key: trackKey)
    }

    /// play a track taken from the queue; if the current filter hides it,
    /// widen the view so playback state (index, scrobble, lyrics) stays sane
    func playQueued(_ t: Track) {
        let key = trackKey(t)
        if filtered.firstIndex(where: { trackKey($0) == key }) == nil {
            search.stringValue = ""
            folderFilter = nil
            outline.deselectAll(nil)
            applyFilter()
        }
        guard let fi = filtered.firstIndex(where: { trackKey($0) == key }) else { return }
        playRow(fi)
        if let r = row(forFilteredIndex: fi) {
            table.selectRowIndexes(IndexSet(integer: r), byExtendingSelection: false)
            table.scrollRowToVisible(r)
        }
    }

    func wireQueue() {
        queue.onPlay = { [weak self] t in self?.playQueued(t) }
        queue.onChange = { [weak self] in
            guard let self else { return }
            Config.shared.queueKeys = self.queue.items.map(self.trackKey)
            self.reloadTableKeepingSelection()
        }
    }

    /// after the first real library load: bring back last session's queue
    func restoreQueue() {
        let keys = Config.shared.queueKeys
        guard !keys.isEmpty, queue.items.isEmpty else { return }
        var byKey: [String: Track] = [:]
        for t in lib.tracks { byKey[trackKey(t)] = t }
        queue.set(keys.compactMap { byKey[$0] })
    }

    @objc func showProperties() {
        guard let t = ctxTrack() else { return }
        let a = NSAlert()
        a.messageText = "\(t.artist) — \(t.title)"
        var info = "Файл: \(t.fullPath)\n"
        if t.duration > 0 { info += "Тривалість: \(fmt(t.duration))\n" }
        info += "Альбом: \(t.album.isEmpty ? "—" : t.album)\n"
        info += "Плейкаунт: \(t.playcount ?? 0)   Лайк: \(t.loved == true ? "♥" : "—")\n"
        if t.lyrics != nil { info += "Лірика вбудована в теги: так\n" }
        a.informativeText = info + "…\n"
        a.addButton(withTitle: "OK")
        if t.isRemote, let rp = t.remotePath, let host = remoteHost(for: rp) {
            Task { @MainActor in
                if let out = try? await Ssh.run(host: host,
                        command: "stat -c '%s' \(sqt(rp))"),
                   let size = Int(out.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    var extra = "Розмір: \(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))\n"
                    if t.duration > 0 {
                        extra += "Бітрейт: ~\(Int(Double(size) * 8 / t.duration / 1000)) kbps\n"
                    }
                    a.informativeText = info + extra
                    a.runModal()
                } else { a.runModal() }
            }
        } else {
            let size = (try? t.url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            if size > 0 {
                var extra = "Розмір: \(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))\n"
                if t.duration > 0 {
                    extra += "Бітрейт: ~\(Int(Double(size) * 8 / t.duration / 1000)) kbps\n"
                }
                info += extra
            }
            a.informativeText = info
            a.runModal()
        }
    }

    @objc func loveFromMenu() {
        guard let t = ctxTrack(), let row = ctxTrackRow() else { return }
        loveTrack(t)
    }

    // MARK: lyrics

    func startLyrics(for t: Track) {
        lyricsReqSeq += 1
        let seq = lyricsReqSeq
        currentLyrics = nil
        showLyricsPlaceholder("…")
        lyricsHeader.stringValue = t.artist.isEmpty ? t.title : "\(t.artist) — \(t.title)"
        aiSongChanged(artist: t.artist, title: t.title, track: t)
        flushAINotes()   // the previous track is free now → write its tags
        guard !t.artist.isEmpty else { return }
        let dur = t.duration > 0 ? t.duration : player.knownDuration
        Task {
            let r = await resolveLyrics(artist: t.artist, title: cleanQueryTitle(t.title),
                                        album: t.album, duration: dur, embedded: t.lyrics)
            guard seq == lyricsReqSeq else { return }
            currentLyrics = r
            print("lyrics: \(r?.source ?? "not found") for [\(t.artist)] / [\(t.title)]")
            renderLyrics(r)
        }
    }

    /// resolution chain: tag-embedded lyrics → local cache → network (then cached).
    /// Synced always wins over plain for display.
    func resolveLyrics(artist: String, title: String, album: String,
                       duration: TimeInterval, embedded: String? = nil) async -> LyricsResult? {
        if let e = embedded, !e.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let synced = Lyrics.parseLRC(e)
            if !synced.isEmpty { return LyricsResult(synced: synced, plain: nil, source: "тег файлу") }
            return LyricsResult(synced: [], plain: e, source: "тег файлу")
        }
        if let c = LyricsCache.shared.get(artist: artist, title: title) {
            let synced = Lyrics.parseLRC(c.synced)
            return LyricsResult(synced: synced,
                                plain: c.plain.isEmpty ? nil : c.plain,
                                source: c.source.isEmpty ? "кеш" : "\(c.source) (кеш)")
        }
        if let r = await Lyrics.fetch(artist: artist, title: title, album: album,
                                      duration: duration) {
            let lrc = r.synced.map { line -> String in
                let m = Int(line.time) / 60, s = line.time - Double(m * 60)
                return String(format: "[%02d:%04.1f] %@", m, s, line.text)
            }.joined(separator: "\n")
            LyricsCache.shared.set(artist: artist, title: title, synced: lrc,
                                   plain: r.plain ?? "", source: r.source)
            return r
        }
        return nil
    }

    // MARK: AI panel (💡 interpretation / 🌐 translation / 💬 questions)
    // Every result is saved (lyrics.db + the file's tag) and shown again from
    // there — Claude runs only when there's nothing saved for this song.

    struct AISong {
        var artist: String, title: String
        var path: String          // file to tag ("" = song typed into the header)
        var track: Track?
        var key: String { (artist + "|" + title).lowercased() }
    }
    var aiSong: AISong?
    var aiNotes: [LyricsAI.Kind: String] = [:]     // saved notes of aiSong
    var aiRunning: Set<String> = []                 // "kind|songkey" being generated
    var aiChatPending: String?                      // question waiting for its answer
    var aiTagTask: (key: String, task: Task<Void, Never>)?
    var aiFlushing = false
    var aiPlacing = false

    var aiMode: LyricsAI.Kind? {
        get { LyricsAI.Kind(rawValue: Config.shared.aiMode) }
        set { Config.shared.aiMode = newValue?.rawValue ?? "" }
    }

    func aiContext() -> LyricsAI.Context {
        var lyr = lyricsText.string
        if let r = lyr.range(of: "\n\n— ", options: .backwards) { lyr = String(lyr[..<r.lowerBound]) }
        if lyr == "— нічого не знайшов —" || lyr == "…" { lyr = "" }
        return LyricsAI.Context(key: aiSong?.key ?? "", artist: aiSong?.artist ?? "",
                                title: aiSong?.title ?? "", album: aiSong?.track?.album ?? "", lyrics: lyr)
    }

    /// the lyrics pane switched to another song: show only that song's notes
    func aiSongChanged(artist: String, title: String, track: Track?) {
        let song = AISong(artist: artist, title: title, path: track.map(trackKey) ?? "", track: track)
        guard song.key != aiSong?.key || song.path != aiSong?.path else { return }
        aiSong = song
        aiNotes = [:]
        wordPopover?.close()
        aiChatPending = nil
        for k in LyricsAI.Kind.allCases {
            if let n = LyricsCache.shared.note(k.rawValue, artist: artist, title: title) { aiNotes[k] = n }
        }
        LyricsAI.shared.reset()
        aiStatus.stringValue = ""
        renderAI()
        // panel open → pick up notes from the file's tag (never runs Claude by itself)
        if let m = aiMode { ensureNote(m, generate: false) }
        // a song with an AI translation but no word glossary → make the glossary now.
        // Translation in the DB, or a local file (cheap tag read); remote files are
        // checked when the panel reads their tag. No translation → nothing happens.
        let inDB = aiNotes[.translation]?.isEmpty == false
        if inDB || ((track.map { !$0.isRemote } ?? false) && TagWriter.supportsAINotes(song.path)) {
            if inDB, aiNotes[.words]?.isEmpty == false { return }
            Task { @MainActor in
                await loadTagNotes(song)
                ensureWords(song)
            }
        }
    }

    /// translation exists, glossary doesn't → generate the glossary (once)
    func ensureWords(_ song: AISong) {
        guard aiSong?.key == song.key, aiNotes[.translation]?.isEmpty == false,
              aiNotes[.words]?.isEmpty != false else { return }
        generateNote(.words)
    }


    /// saved note → else the file's tag → else (if asked) generate
    func ensureNote(_ kind: LyricsAI.Kind, generate: Bool) {
        guard let song = aiSong, !song.title.isEmpty else {
            aiStatus.stringValue = "спершу ввімкни трек"; return
        }
        if let n = aiNotes[kind], !n.isEmpty || kind == .chat { return }
        Task { @MainActor in
            await loadTagNotes(song)
            guard aiSong?.key == song.key else { return }
            ensureWords(song)
            if aiNotes[kind]?.isEmpty == false || kind == .chat { renderAI(); return }
            if generate, aiMode == kind { generateNote(kind) } else { renderAI() }
        }
    }

    /// one tag read per song; notes found there go into the DB too
    func loadTagNotes(_ song: AISong) async {
        if let t = aiTagTask, t.key == song.key + song.path { await t.task.value; return }
        guard let t = song.track, !song.path.isEmpty, TagWriter.supportsAINotes(song.path) else { return }
        let task = Task { @MainActor in
            var tags: [String: String] = [:]
            if t.isRemote, let rp = t.remotePath, let host = remoteHost(for: rp) {
                if aiSong?.key == song.key { aiStatus.stringValue = "читаю теги…" }
                tags = (try? await TagWriter.readAINotesRemote(host: host, path: rp)) ?? [:]
            } else if !t.isRemote {
                let url = t.url
                tags = (try? await Task.detached { try TagWriter.readAINotesLocal(url: url) }.value) ?? [:]
            }
            if aiSong?.key == song.key, aiStatus.stringValue == "читаю теги…" { aiStatus.stringValue = "" }
            for k in LyricsAI.Kind.allCases {
                let v = (tags[k.tagKey] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !v.isEmpty,
                      LyricsCache.shared.note(k.rawValue, artist: song.artist, title: song.title) == nil
                else { continue }
                LyricsCache.shared.setNote(k.rawValue, artist: song.artist, title: song.title,
                                           path: song.path, text: v, tagged: 1)
                if aiSong?.key == song.key { aiNotes[k] = v }
            }
        }
        aiTagTask = (song.key + song.path, task)
        await task.value
    }

    /// ⇆ / ⇅: this mode's panel goes next to / under the lyrics (remembered per mode)
    @objc func aiLayoutClicked() {
        guard let m = aiMode else { return }
        Config.shared.setAiSideBySide(m.rawValue, !Config.shared.aiSideBySide(m.rawValue))
        applyAIMode()
    }

    @objc func aiGenClicked() {
        if let m = aiMode, m != .chat { generateNote(m) }
    }

    func generateNote(_ kind: LyricsAI.Kind) {
        guard let song = aiSong, !song.title.isEmpty else { return }
        let rk = kind.rawValue + "|" + song.key
        guard !aiRunning.contains(rk) else { return }
        aiRunning.insert(rk)
        // the word-by-word glossary is generated together with the translation
        // (parallel call), both are saved to the DB + tags
        if kind == .translation { generateNote(.words) }
        renderAI()
        var ctx = aiContext()
        // translation of known lyrics: line by line, stored with the same
        // LRC timestamps when the lyrics are synced
        var prompt: String?
        let lines = kind == .translation ? currentLyricLines() : nil
        let times = currentLyrics?.synced.map(\.time)
        if let lines, lines.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            prompt = LyricsAI.alignedTranslatePrompt(lines)
            ctx.lyrics = "(the same lyrics are given as numbered lines below)"
        }
        Task { @MainActor in
            defer {
                aiRunning.remove(rk)
                if aiSong?.key == song.key { renderAI() }
            }
            do {
                var text = try await LyricsAI.shared.generate(kind, ctx: ctx, prompt: prompt) { [weak self] p in
                    guard let self, self.aiSong?.key == song.key, self.aiMode == kind || kind == .words
                    else { return }
                    self.aiStatus.stringValue = kind == .words ? "словник слів: " + p : p
                }.trimmingCharacters(in: .whitespacesAndNewlines)
                if prompt != nil, let lines, let aligned = Self.alignTranslation(text, lines: lines,
                        times: times?.count == lines.count ? times : nil) {
                    text = aligned
                }
                LyricsCache.shared.setNote(kind.rawValue, artist: song.artist, title: song.title,
                                           path: song.path, text: text, tagged: 0)
                if aiSong?.key == song.key { aiNotes[kind] = text; aiStatus.stringValue = savedNote(song) }
                if kind == .words, aiSong?.key == song.key { refreshWordPopup() }
                flushAINotes()
            } catch {
                if aiSong?.key == song.key {
                    aiStatus.stringValue = (kind == .words ? "✗ словник слів: " : "✗ ") + error.localizedDescription
                    if kind == .words { refreshWordPopup() }
                }
            }
        }
    }

    func savedNote(_ song: AISong) -> String {
        if song.path.isEmpty || !TagWriter.supportsAINotes(song.path) { return "💾 збережено" }
        return song.path == currentPlayingKey
            ? "💾 збережено; у тег файлу запишу, щойно трек зміниться" : "💾 збережено в тег"
    }

    @objc func aiAsk() {
        let q = aiInput.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, let song = aiSong, !song.title.isEmpty else { return }
        guard !LyricsAI.shared.busy else { aiStatus.stringValue = "зачекай, AI ще відповідає…"; return }
        aiInput.stringValue = ""
        let ctx = aiContext()
        let history = aiNotes[.chat] ?? ""
        aiChatPending = q
        renderAI()
        Task { @MainActor in
            defer { if aiSong?.key == song.key { aiChatPending = nil; renderAI() } }
            do {
                let a = try await LyricsAI.shared.ask(q, ctx: ctx, history: history) { [weak self] p in
                    guard let self, self.aiSong?.key == song.key else { return }
                    self.aiStatus.stringValue = p
                }
                let entry = "▸ \(q)\n\(a.trimmingCharacters(in: .whitespacesAndNewlines))\n"
                let prev = LyricsCache.shared.note(LyricsAI.Kind.chat.rawValue,
                                                   artist: song.artist, title: song.title) ?? ""
                let all = prev.isEmpty ? entry : prev + "\n" + entry
                LyricsCache.shared.setNote(LyricsAI.Kind.chat.rawValue, artist: song.artist,
                                           title: song.title, path: song.path, text: all, tagged: 0)
                if aiSong?.key == song.key { aiNotes[.chat] = all; aiStatus.stringValue = savedNote(song) }
                flushAINotes()
            } catch {
                if aiSong?.key == song.key { aiStatus.stringValue = "✗ \(error.localizedDescription)" }
            }
        }
    }

    @objc func aiClearChat() {
        guard let song = aiSong, !(aiNotes[.chat] ?? "").isEmpty else { return }
        LyricsCache.shared.setNote(LyricsAI.Kind.chat.rawValue, artist: song.artist, title: song.title,
                                   path: song.path, text: "", tagged: 0)
        aiNotes[.chat] = ""
        LyricsAI.shared.reset()
        aiStatus.stringValue = "історію питань стерто"
        renderAI()
        flushAINotes()
    }


    /// copy new notes into their files' tags — never the file that is
    /// playing right now (rewriting it mid-stream would break playback)
    func flushAINotes() {
        guard !aiFlushing, !lib.tracks.isEmpty else { return }
        let pending = LyricsCache.shared.untaggedNotes()
        guard !pending.isEmpty else { return }
        aiFlushing = true
        Task { @MainActor in
            defer { aiFlushing = false }
            for (path, notes) in Dictionary(grouping: pending, by: \.path) where path != currentPlayingKey {
                guard TagWriter.supportsAINotes(path) else {
                    for n in notes { LyricsCache.shared.markNote(n.kind, artist: n.artist, title: n.title, text: n.text, tagged: 2) }
                    continue
                }
                guard let t = lib.tracks.first(where: { trackKey($0) == path }) else { continue }
                var dict: [String: String] = [:]
                for n in notes { if let k = LyricsAI.Kind(rawValue: n.kind) { dict[k.tagKey] = n.text } }
                do {
                    if t.isRemote, let rp = t.remotePath, let host = remoteHost(for: rp) {
                        try await TagWriter.writeAINotesRemote(host: host, path: rp, notes: dict)
                    } else if !t.isRemote {
                        let url = t.url, d = dict
                        try await Task.detached { try TagWriter.writeAINotesLocal(url: url, notes: d) }.value
                    } else { continue }
                    for n in notes { LyricsCache.shared.markNote(n.kind, artist: n.artist, title: n.title, text: n.text, tagged: 1) }
                    print("ai notes → tag: \(path) \(dict.keys.sorted())")
                } catch {
                    print("ai notes tag write failed: \(path): \(error.localizedDescription)")
                }
            }
        }
    }

    func aiAppend(_ text: String, bold: Bool) {
        guard let ts = aiAnswer.textStorage else { return }
        let base: [NSAttributedString.Key: Any] = [
            .font: bold ? NSFont.systemFont(ofSize: 13, weight: .semibold) : NSFont.systemFont(ofSize: 13),
            .foregroundColor: bold ? NSColor.secondaryLabelColor : NSColor.labelColor,
        ]
        var piece = NSAttributedString(string: text, attributes: base)
        // light markdown (bold/italic/links) from the model, keeping line breaks
        if !bold, let md = try? NSAttributedString(
            markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            let m = NSMutableAttributedString(attributedString: md)
            m.enumerateAttributes(in: NSRange(location: 0, length: m.length)) { attrs, r, _ in
                var f = NSFont.systemFont(ofSize: 13)
                if let intent = attrs[.inlinePresentationIntent] as? Int {
                    let pi = InlinePresentationIntent(rawValue: UInt(intent))
                    if pi.contains(.stronglyEmphasized) { f = .systemFont(ofSize: 13, weight: .bold) }
                    if pi.contains(.emphasized) {
                        f = NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask)
                    }
                }
                m.addAttributes([.font: f, .foregroundColor: NSColor.labelColor], range: r)
            }
            piece = m
        }
        ts.append(piece)
    }

    @objc func lyricsQueryEdited() {
        let s = lyricsHeader.stringValue
        let parts = s.contains("—") ? s.components(separatedBy: "—")
                                    : s.components(separatedBy: " - ")
        let a = parts.first?.trimmingCharacters(in: .whitespaces) ?? ""
        let b = parts.count > 1
            ? parts.dropFirst().joined(separator: " - ").trimmingCharacters(in: .whitespaces) : ""
        guard !a.isEmpty, !b.isEmpty else { return }
        aiSongChanged(artist: a, title: b, track: nil)
        lyricsReqSeq += 1
        let seq = lyricsReqSeq
        currentLyrics = nil
        showLyricsPlaceholder("…")
        window.makeFirstResponder(lyricsText)
        Task {
            let r = await resolveLyrics(artist: a, title: b, album: "",
                                        duration: player.knownDuration)
            guard seq == lyricsReqSeq else { return }
            currentLyrics = r
            renderLyrics(r)
        }
    }


    /// word (letters/digits with inner ' ’ -) around character index i
    static func wordRange(_ ns: NSString, at i: Int) -> NSRange? {
        func isWord(_ k: Int) -> Bool {
            guard k >= 0, k < ns.length else { return false }
            let c = ns.substring(with: ns.rangeOfComposedCharacterSequence(at: k))
            return c.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) } || c == "'" || c == "’" || c == "-"
        }
        guard isWord(i) else { return nil }
        var a = i, b = i
        while isWord(a - 1) { a -= 1 }
        while isWord(b + 1) { b += 1 }
        var r = NSRange(location: a, length: b - a + 1)
        // no leading/trailing apostrophes or dashes
        while r.length > 0, "'’-".contains(ns.substring(with: NSRange(location: r.location, length: 1))) {
            r.location += 1; r.length -= 1
        }
        while r.length > 0, "'’-".contains(ns.substring(with: NSRange(location: NSMaxRange(r) - 1, length: 1))) {
            r.length -= 1
        }
        return r.length > 0 ? r : nil
    }

    /// glossary entry for a word; l'amour / peut-être fall back to their parts
    static func wordTranslation(_ word: String, in dict: [String: String]) -> String? {
        let w = LyricsAI.normWord(word)
        if let t = dict[w] { return t }
        let parts = w.components(separatedBy: CharacterSet(charactersIn: "'-")).filter { !$0.isEmpty }
        guard parts.count > 1 else { return nil }
        let found = parts.compactMap { p in (dict[p] ?? dict[p + "'"]).map { "\(p) — \($0)" } }
        return found.isEmpty ? nil : found.joined(separator: "\n")
    }


    // MARK: line sync (lyrics ↔ translation)

    /// range of the i-th "\n"-separated line
    static func lineRange(_ ns: NSString, line i: Int) -> NSRange? {
        var start = 0
        for _ in 0..<i {
            let r = ns.range(of: "\n", options: [], range: NSRange(location: start, length: ns.length - start))
            if r.location == NSNotFound { return nil }
            start = r.location + 1
        }
        guard start <= ns.length else { return nil }
        let r = ns.range(of: "\n", options: [], range: NSRange(location: start, length: ns.length - start))
        return NSRange(location: start, length: (r.location == NSNotFound ? ns.length : r.location) - start)
    }

    static func lineIndex(_ ns: NSString, at loc: Int) -> Int {
        var n = 0, p = 0
        while p < min(loc, ns.length) {
            let r = ns.range(of: "\n", options: [], range: NSRange(location: p, length: min(loc, ns.length) - p))
            if r.location == NSNotFound { break }
            n += 1; p = r.location + 1
        }
        return n
    }


    /// Claude's "N| line" answer → one translated line per lyric line
    /// (+ LRC stamps when the lyrics are synced), then "---" and the notes.
    /// nil = the answer didn't follow the format (kept as free text then)
    static func alignTranslation(_ out: String, lines: [String], times: [Double]?) -> String? {
        var tr = [String](repeating: "", count: lines.count)
        var notes: [String] = []
        var inNotes = false, hits = 0
        for raw in out.components(separatedBy: "\n") {
            let l = raw.trimmingCharacters(in: .whitespaces)
            if inNotes { notes.append(raw); continue }
            if l == "---" { inNotes = true; continue }
            guard let bar = l.firstIndex(of: "|"), let n = Int(l[..<bar].trimmingCharacters(in: .whitespaces)),
                  n >= 0, n < lines.count else { continue }
            tr[n] = l[l.index(after: bar)...].trimmingCharacters(in: .whitespaces)
            hits += 1
        }
        let want = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count
        guard want > 0, Double(hits) >= Double(want) * 0.6 else { return nil }
        let body = tr.enumerated().map { i, t -> String in
            guard let times else { return t }
            let m = Int(times[i]) / 60, sec = times[i] - Double(m * 60)
            return String(format: "[%02d:%05.2f]", m, sec) + t
        }.joined(separator: "\n")
        let n = notes.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return n.isEmpty ? body : body + "\n---\n" + n
    }

    /// stored translation → display lines (LRC stamps stripped) + notes
    static func splitTranslation(_ s: String) -> (lines: [String], notes: String) {
        var lines = s.components(separatedBy: "\n")
        var notes = ""
        if let sep = lines.firstIndex(of: "---") {
            notes = lines[(sep + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            lines = Array(lines[..<sep])
        }
        let stamp = try! NSRegularExpression(pattern: #"^\[\d+:\d+(?:[.:]\d+)?\]\s?"#)
        lines = lines.map { l in
            let ns = l as NSString
            return stamp.stringByReplacingMatches(in: l, range: NSRange(location: 0, length: ns.length), withTemplate: "")
        }
        while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeLast() }
        return (lines, notes)
    }


    // MARK: table

    @objc func filterChanged() {
        Config.shared.searchText = search.stringValue
        applyFilter()
    }




    /// folder groups make sense in file order; with a column sort they are
    /// shown only if the user asked to keep them
    var groupsShown: Bool {
        Config.shared.showGroups && (sortKey == nil || sortKey == "path" || Config.shared.keepGroupsWhenSorted)
    }

    /// group title = the folder's whole path inside the library
    /// ("Fatboy Slim › 1996 - Album › CD 1"), so nested discs say whose they are
    func groupTitle(forDir dir: String) -> String {
        for d in Config.shared.libraryDirs {
            let root = parseSftp(d)?.path ?? (d as NSString).expandingTildeInPath
            if dir.hasPrefix(root + "/") {
                return dir.dropFirst(root.count + 1).split(separator: "/").joined(separator: "  ›  ")
            }
        }
        return (dir as NSString).lastPathComponent
    }

    func rebuildRows() {
        rows = []
        guard groupsShown else {
            rows = filtered.indices.map { RowItem.track($0) }
            return
        }
        // groups go in path order (reversed with a descending path sort);
        // rows inside a group keep the active sort order
        var groups: [String: [Int]] = [:]
        for (i, t) in filtered.enumerated() { groups[t.dirPath, default: []].append(i) }
        var dirs = groups.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        if sortKey == "path", !sortAsc { dirs.reverse() }
        for dir in dirs {
            let idxs = groups[dir]!
            rows.append(.header(groupTitle(forDir: dir)))
            rows.append(contentsOf: idxs.map { RowItem.track($0) })
        }
    }

    func track(forRow row: Int) -> Track? {
        guard row >= 0, row < rows.count, case .track(let i) = rows[row] else { return nil }
        return filtered[i]
    }

    func filteredIndex(forRow row: Int) -> Int? {
        guard row >= 0, row < rows.count, case .track(let i) = rows[row] else { return nil }
        return i
    }

}

func fmt(_ s: TimeInterval) -> String {
    guard s.isFinite, s >= 0 else { return "0:00" }
    return String(format: "%d:%02d", Int(s) / 60, Int(s) % 60)
}

// MARK: folder tree
@MainActor
extension AppDelegate: NSOutlineViewDataSource, NSOutlineViewDelegate {

    func buildTree() {
        guard outline != nil else { return }
        var roots: [FolderNode] = []
        var rootNodeByDir: [String: FolderNode] = [:]
        var rootPathByDir: [String: String] = [:]
        for dir in Config.shared.libraryDirs {
            let isRemote = dir.hasPrefix("sftp://")
            let rootPath = isRemote ? (parseSftp(dir)?.path ?? dir)
                                    : (dir as NSString).expandingTildeInPath
            let label = (rootPath as NSString).lastPathComponent
            let node = FolderNode(name: label, path: rootPath, icon: isRemote ? "server.rack" : "internaldrive")
            rootNodeByDir[dir] = node
            rootPathByDir[dir] = rootPath
            roots.append(node)
        }
        for t in lib.tracks {
            for (dir, node) in rootNodeByDir {
                let rootPath = rootPathByDir[dir]!
                guard t.dirPath.hasPrefix(rootPath + "/") else { continue }
                let rel = String(t.dirPath.dropFirst(rootPath.count + 1))
                var cur = node
                var acc = rootPath
                for comp in rel.split(separator: "/") {
                    acc += "/" + comp
                    cur = cur.child(String(comp), acc)
                }
                break
            }
        }
        let expanded = sessionReady && treeQuery.isEmpty
            ? Array(Set(expandedTreePaths() + Config.shared.treeExpanded)) : Config.shared.treeExpanded
        treeRestoring = true
        treeRoots = roots
        outline.reloadData()
        for r in roots { outline.expandItem(r) }
        treeRestoring = false
        if sessionRestored { restoreTreeState(expanded: expanded) }
    }

    // MARK: tree filter input

    @objc func treeFilterChanged() {
        let q = treeSearch.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        treeQuery = q
        Config.shared.treeFilterText = treeSearch.stringValue
        if q.isEmpty {
            treeDisplayRoots = []
            outline.reloadData()
            for r in treeRoots { outline.expandItem(r) }
            if !treeRestoring { restoreTreeState(expanded: Config.shared.treeExpanded) }
            return
        }
        treeDisplayRoots = treeRoots.compactMap { filterTree($0, q) }
        outline.reloadData()
        outline.expandItem(nil, expandChildren: true)
    }

    /// keep node if its name matches (with full subtree) or any descendant matches (with the matching branches)
    func filterTree(_ n: FolderNode, _ q: String) -> FolderNode? {
        if n.name.lowercased().contains(q) {
            let c = FolderNode(name: n.name, path: n.path, icon: n.icon)
            fillClone(n, into: c)
            return c
        }
        let kept = n.children.compactMap { filterTree($0, q) }
        guard !kept.isEmpty else { return nil }
        let c = FolderNode(name: n.name, path: n.path, icon: n.icon)
        for k in kept { fillClone(k, into: c.child(k.name, k.path)) }
        return c
    }

    func fillClone(_ from: FolderNode, into to: FolderNode) {
        for ch in from.sortedChildren { fillClone(ch, into: to.child(ch.name, ch.path)) }
    }

    func outlineView(_ ov: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let n = item as? FolderNode else { return displayRoots.count }
        return n.sortedChildren.count
    }
    func outlineView(_ ov: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if let n = item as? FolderNode { return n.sortedChildren[index] }
        return displayRoots[index]
    }
    func outlineView(_ ov: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let n = item as? FolderNode else { return true }
        return !n.children.isEmpty
    }
    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard outline != nil, !treeRestoring, outline.selectedRow >= 0,
              let node = outline.item(atRow: outline.selectedRow) as? FolderNode else { return }
        guard folderFilter != node.path else { return }
        folderFilter = node.path
        Config.shared.folderFilterPath = node.path
        applyFilter()
    }

    func outlineView(_ ov: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let n = item as? FolderNode else { return nil }
        let id = NSUserInterfaceItemIdentifier("tnode")
        let cell = (ov.makeView(withIdentifier: id, owner: self) as? NSTableCellView) ?? {
            let c = NSTableCellView()
            c.identifier = id
            let iv = NSImageView()
            let tf = NSTextField(labelWithString: "")
            tf.font = .systemFont(ofSize: 13)
            tf.lineBreakMode = .byTruncatingMiddle
            for v in [iv, tf] as [NSView] {
                v.translatesAutoresizingMaskIntoConstraints = false
                c.addSubview(v)
            }
            NSLayoutConstraint.activate([
                iv.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 2),
                iv.centerYAnchor.constraint(equalTo: c.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 18),
                tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 5),
                tf.trailingAnchor.constraint(equalTo: c.trailingAnchor, constant: -4),
                tf.centerYAnchor.constraint(equalTo: c.centerYAnchor),
            ])
            c.imageView = iv
            c.textField = tf
            return c
        }()
        cell.textField?.stringValue = n.name
        cell.imageView?.image = UI.symbol(n.icon, 13, .regular)
        cell.toolTip = n.path
        return cell
    }

    @objc func clearFolderFilter() {
        folderFilter = nil
        Config.shared.folderFilterPath = ""
        outline?.deselectAll(nil)
        applyFilter()
    }

    /// find the node chain from a root down to the node with this path
    func treeChain(to path: String) -> [FolderNode] {
        var chain: [FolderNode] = []
        func walk(_ node: FolderNode, _ acc: [FolderNode]) -> Bool {
            let here = acc + [node]
            if node.path == path { chain = here; return true }
            for c in node.children where walk(c, here) { return true }
            return false
        }
        for r in treeRoots where walk(r, []) { break }
        return chain
    }

    /// expand + select the tree node of the currently playing track
    func locateCurrentFolder() {
        guard let path = currentPlayingPath else { return }
        if !treeQuery.isEmpty {
            treeSearch.stringValue = ""
            treeFilterChanged()
        }
        let chain = treeChain(to: path)
        guard !chain.isEmpty else { return }
        for n in chain.dropLast() { outline.expandItem(n) }
        if let last = chain.last {
            let row = outline.row(forItem: last)
            if row >= 0 {
                outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                outline.scrollRowToVisible(row)
            }
        }
    }
}

setbuf(stdout, nil)
let app = NSApplication.shared
MainActor.assumeIsolated {
    let delegate = AppDelegate()   // strong ref: NSApp.delegate is weak
    app.delegate = delegate
    app.run()
}

